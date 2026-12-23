# 76. 2.05：DNS S-hang 根因——`--no-daemon` 让 dnsmasq 在主循环里同步处理 TCP DNS

> [← 返回文档索引](README.md) · [← 75 桌面组件品牌迁移](75-companion-rebrand-kioku-hotspot.md)
>
> 2026-12-24（版本 **2.05**，`versionCode=205`）。本文记录 2.04 遗留的 5353
> "DNS S-hang" 的在机取证与修复：根因是 **dnsmasq 用了 `--no-daemon`（debug 模式）**，
> 不是 2.93 的回归，也不是此前猜测的"慢 UDP 查询占住 worker"。

## 1. 现象与取证

- 真机 dns_watch 事件长期反复：`dns_stopped_watch recvq=.../4checks (S-hang?)`，
  上下文固定为 `state=S wchan=wait_woken dns_probe=ok`；看门狗每 ~2s 重启 dnsmasq，
  2 次/300s 后 `force_fb` 223.5.5.5 120s。重启能恢复，但根因未除。
- 2.05 调查时在手机只读采样（`/proc/<pid>/wchan stack syscall`、`ss -tinp`、fd 映射）：

  ```text
  dnsmasq 主进程 pid=29790（唯一 5353 实例，PPID=1）
  wchan: wait_woken
  syscall: 65 0xa ...        # arm64 readv，第 1 参数 fd=10
  stack:
    wait_woken
    sk_wait_data
    tcp_recvmsg_locked
    tcp_recvmsg
    inet_recvmsg
    sock_read_iter

  ss:
  fd 9  tcp ESTAB 192.168.1.1:5353            10.152.54.207:11604  (客户端 DNS/TCP)
  fd 10 tcp ESTAB 198.19.255.253:39138        198.19.255.254:53   (VPN 上游 DNS/TCP)
  ```

  同时 dns.log 停在 `query[A] play.google.com from 10.152.54.207` 之后，UDP 5353 的
  Recv-Q 随后堆到 4608B/11520B 等；上游 TCP 回包到达后同一进程继续 `forwarded`/`reply`。
  即：**主事件循环阻塞在等待上游 DNS/TCP 回包的 `readv`，UDP 查询在 socket 队列里堆积**
  ——看门狗看到 Recv-Q 连续 4 次 ≥512B，才把它命名成 S-hang 并重启。
- 12-23 的 22 个 `dns_watch_context` 中，多数最后一行是 `query[HTTPS] ...`（HTTPS/SVCB
  答案较大，客户端容易改用/回退 TCP DNS）；TCP 查询是触发面。
- 关联代码：`tools/netmon.sh` 的 `dns_build_args` 固定带 `--no-daemon`；`tools/stabilityd.sh`
  的 5354 fallback `start_cell_dns` 也带 `--no-daemon`。

## 2. 根因

dnsmasq（2.93 上游 man page 与源码）中 `--no-daemon` 并不只是"前台运行"，而是 **debug
模式**：`OPT_DEBUG` 下 `do_tcp_connection()` 跳过 fork，直接在主进程重置非阻塞标志并调用
`tcp_request()`；`tcp_talk()` 用阻塞的 `read_writev()` 等上游 TCP 回包（`TCP_TIMEOUT=5s`,
receive timeout 10s），`tcp_request()` 还会阻塞读同一客户端 TCP 连接的下一条查询。
所以任意一个 DNS/TCP 查询遇到上游慢/不回，唯一主循环就停摆，UDP 队列堆积 → S-hang。

正确的前台参数是 **`--keep-in-foreground`**（`OPT_NO_FORK`，非 debug）：不后台化，但 TCP
连接仍由 dnsmasq fork 子进程处理，主循环持续 poll UDP。该参数从 netmon 引入 5353 时
（`31bd86b`，12-04）就一直误用至今，不是 2.04 或内置 2.93 引入的。

## 3. 修复

- `tools/netmon.sh`
  - `dns_build_args`：`--no-daemon` → `--keep-in-foreground`；
  - 内置 2.93 加 `--log-facility=-`（keep-in-foreground 不再 echo stderr，必须显式保留
    dns.log 查询/应答日志；日志行前缀变为 `dnsmasq[pid]:`，现有各解析器均兼容）；
  - 显式 `--pid-file=$DIR/dnsmasq.pid`：Android 无 `/var/run`（默认 pid-file 会启动失败），
    且不能和 netmon 自己记录的 `dns.pid` 混用；
  - 正常模式 dnsmasq 会为每个 TCP 连接 fork 子进程（继承同一 cmdline 且带 `--port=5353`）：
    新增 `dns_procs_all` 供 `dns_stop`/`dns_restart`/`dns_start` 清理收尸（覆盖 TCP 子进程），
    `dns_procs` 只返回主实例（排除 PPID 是同一端口 dnsmasq 的子进程），避免 `dns_dedupe`
    把短命 TCP 子进程当"重复 5353 实例"而误杀主实例。
  - 回退系统 2.51：Android 2.51 不支持 `--log-facility`（`bad command line options: Android
    does not support log facilities`），故只在 bundled 2.93 加该参数；2.51 同样改用
    `--keep-in-foreground` + `--pid-file`，但回退模式 dns.log 为空（日志走 Android log）。
- `tools/stabilityd.sh` `start_cell_dns`（5354 应急 base）：同样 `--no-daemon` →
  `--keep-in-foreground --pid-file=$NETMON_DIR/dnsmasq-cell.pid`（系统 2.51，无
  `--log-facility`；`dns-cell.log` 在正常模式下不再有 stderr 内容，无其他消费者）。
- 版本：`module.prop` 2.05 / `versionCode=205`。

## 4. 离线回归

- `tests/test_dns_single.sh` 新增 15 条断言：内置/系统两分支的 `--keep-in-foreground`、
  无 `--no-daemon`、bundled 的 `--log-facility=-`、独立 `--pid-file`、5354 的同类参数；
  以及 `dns_procs` 排除 PPID=主 dnsmasq 的 TCP 子进程、`dns_procs_all` 覆盖主+子的运行时
  断言。
- 本机（WSL，Linux）在 `git archive HEAD` 临时副本叠加工作区改动后跑 `sh tests/run.sh`：
  **49 个测试文件 / 6667 通过 / 0 失败**；`test_dns_single` 281 → **296**（+15）/ 0 失败。
- 另在真机只读验证过 `--keep-in-foreground --log-facility=- --pid-file=... --user=` 的
  临时 15353 实例：UDP/TCP 探针均成功，日志仍写 `dnsmasq[pid]: ...`，SIGTERM 后 pidfile
  清理；系统 2.51 同参数（不带 log-facility）在临时 15354 也通过 UDP/TCP 探针。
