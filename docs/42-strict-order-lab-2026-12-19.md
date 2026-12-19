# 42. strict-order 慢主上游实验室 + S-hang 突发阈值下调（2026-12-19）

> [← 返回文档索引](README.md) · [← 41 上游 RTT 采样 / soak CPU 修正](41-rtt-soak-cpu-2026-12-19.md) · [← 40 S-hang 突发调查](40-shang-burst-2026-12-19.md)
>
> 版本 **1.89**（`versionCode=89`）。针对 docs/40 的假设（主 VPN DNS 慢 + `--strict-order` 让 dnsmasq 等待 → 1s 探针失败 /
> 重启循环），用**可控实验**验证机制，并核对 `--fast-dns-retry` / `--all-servers` 是否可作修复：
> **① lab 证实 strict-order + 慢主上游 → 2s 延迟、1s 探针失败、restart 不切上游；`--fast-dns-retry` 无效（仍重试慢主）；
> ② 但 strict-order 本身不产生 Recv-Q 堆积（24 并发仍 0B）→ 真实 S-hang 的 Recv-Q 1–17KB 仍需事件循环阻塞解释；
> ③ 1.89 把突发升级阈值 3→2 次/5min（真实突发首对 23:10:25/23:13:40 即会 force_fb，早 ~3.5 分钟）**。

---

## 0. 总览

| 实验 / 改动 | 结果 |
| :--- | :--- |
| **strict-order + 慢主 2s + 快备 0ms** | `dnsprobe --timeout 5s`：**2002/2001ms**，答 `10.0.0.1`（慢主）；`--timeout 1s`：**rc=1**（探针失败）；dnsmasq 只 forwarded 到慢主 |
| **strict-order + `--fast-dns-retry=500/1000`** | 仍 **2002–2003ms**、答慢主 `10.0.0.1`；日志 `forwarded ... to 127.0.0.1#15354` 重复 2–3 次（只重试慢主）；1s 探针仍 rc=1 → **不是修复** |
| **`--all-servers`** | **1ms / 0ms**、答快备 `10.0.0.2`；1s 探针 rc=0；日志同时 forwarded 慢+快，快回先到 → 有效但**会引入 223.5.5.5 抢先答的投毒面**（既有设计不做） |
| **默认（无 strict-order/all-servers）** | 2ms / 0ms、答 `10.0.0.2`；先问慢+快，第二问只问快 |
| **Recv-Q（24 并发 + strict-order 慢主）** | 0.3/0.8/1.3/1.8/2.3/2.8s 采样均 **0B** → strict-order 本身**不**产生内核队列堆积；真实突发 Recv-Q 1–17KB 另有原因（dnsmasq 事件循环阻塞 / I/O / 日志写） |
| **1.89 阈值 3→2** | `dnsWatchSHangBurstCount=2`：真实 23:10:25 + 23:13:40 两次 S-hang 即触发 force_fb（原 3 次要到 23:17:09）；Go 26/0，`test_netd` 142/0 |
| 自然观察 | 1.88 后至 15:08 无自然 S-hang；**15:08:24 出现一次自然 S-hang（RTT 正常，非慢主）** → 见 [docs/43](43-natural-shang-vip-churn-2026-12-19.md)；该单次事件未触发阈值 2；真机突发升级效果仍待自然突发 |

---

## 1. 实验方法（设备，可控本地上游；不影响生产 5353）

- 新 lab 辅助（**不随模块打包**）：`tests/lab/dnslab/main.go` —— 极简 UDP DNS 服务器：`-listen`、`-delay`、`-answer`；
  `go build -o dnslab ./tests/lab/dnslab`（交叉 `GOOS=linux GOARCH=arm64 CGO_ENABLED=0`）。
- 设备 `/data/local/tmp/dnslab/`：慢上游 `127.0.0.1:15354 delay=2s answer=10.0.0.1`；快上游 `127.0.0.1:15355 delay=0 answer=10.0.0.2`。
- 测试 dnsmasq（内置 2.93）监听 `127.0.0.1:15353`，参数与生产同源：
  `--conf-file=/dev/null --no-daemon --port=15353 --listen-address=127.0.0.1 --bind-interfaces --no-resolv --cache-size=0 --log-queries --user=`
  再按 case 加 `--strict-order` / `--fast-dns-retry=500|1000` / `--all-servers` / 默认，`--server=127.0.0.1#15354 --server=127.0.0.1#15355`。
- 用 `ah-netd dnsprobe --server 127.0.0.1 --port 15353 --name test.example --timeout 5s --rtt`（两次）与 `--timeout 1s` 测延迟/答案；
  日志看 `forwarded`；`/proc/net/udp` 看 15353（hex `3BF9`）Recv-Q。
- 实验结束：`pkill dnslab`/dnsmasq 测试实例；生产 `dns_probe=ok`、`dns_upstream=198.19.255.254`、`audit in sync`、`restarts_1h` 未变；
  `dnslab=0`、`dns15353=0`。`tests/lab` 不打包，manifest 不含。

## 2. 结果表（实测）

| case | q1/q2 (5s) | 1s probe | 答案 | dnsmasq forwarded |
| :--- | :--- | :--- | :--- | :--- |
| `--strict-order` | 2002ms / 2001ms | **rc=1, rtt=1000** | 10.0.0.1（慢主） | 15354 两次 |
| `--strict-order --fast-dns-retry=500` | 2003ms / 2003ms | rc=1, 1000 | 10.0.0.1 | 15354 重试 3 次后才 reply |
| `--strict-order --fast-dns-retry=1000` | 2002ms / 2003ms | rc=1, 1000 | 10.0.0.1 | 15354 重试 2 次 |
| `--all-servers` | 1ms / 1ms | rc=0 | 10.0.0.2（快备） | 15354 + 15355 |
| 默认 | 2ms / 0ms | rc=0 | 10.0.0.2 | 首问双发；次问只 15355 |

- 24 并发 `dnsprobe`（strict-order、慢主 2s）：0.3–2.8s 六次采样 Recv-Q 全 **0B**（dnsmasq 照常读 socket、把 pending 放内存）。
  因此 **strict-order 只能解释“1s 探针失败 / 重启循环”，不能解释真实 S-hang 的 Recv-Q 1–17KB**；
  真实突发还有 dnsmasq 事件循环阻塞因素（候选：`--log-queries` 写 `/data` 的 I/O 卡顿、系统冻结等；未证实）。
- 与真实 23:10–23:32 对照：probe fail/ok 交替、restart 后 1s 内 ok、无 force_fb、窗口内无 failopen/VPN 事件、负载/内存正常 →
  **“慢主上游 + strict-order”是吻合的触发机制**；Recv-Q 堆积是附加现象（也可能是同一 I/O 卡顿的另一面）。不声称已完全定根因。

## 3. 1.89：突发升级阈值 3 → 2 次/5min

- 依据：strict-order 慢主时，1s 探针失败 + 重启无法切上游；只有 `force_fb` 把主上游换成快的直连 223.5.5.5 才能跳出（lab：快上游 1ms）。
- 原 1.87 阈值 3 次/5min：真实突发 23:10:25、23:13:40、23:16:54、23:17:09… 第 3 次时 23:10:25 已滑出 300s 窗（差 389s）→ 只算 2 次，
  实际到第 4 次 23:17:09 才升级（首因后 **6m44s**，多 2 次重启）。
- 1.89：`dnsWatchSHangBurstCount=2`（窗口仍 300s、TTL 仍 120s）；真实首对 23:10:25 + 23:13:40 → 第 2 次即 force_fb（首因后 **3m15s**）。
  单次 S-hang 不触发（仍需同窗 ≥2）；已有有效 force_fb 不重写；TTL 后可再升级。
- 测试：`TestSHangBurstEscalation` 改 #2→force_fb（expiry 1228）、#3 TTL 内不重写、#4 过期重写 1478；日志 `(2 in 300s)`；
  Go **26/0**；`test_netd` 139→**142/0**（+1 阈值断言）。
- 权衡：两次无关 S-hang 若落在 5 分钟内也会切 120s fallback（投毒面同既有 force_fb）；S-hang 本身罕见（24h 18 次集中在 22 分钟突发），可接受。
- 仍需真机自然突发验证；若 Recv-Q 阻塞来自 I/O/日志写，force_fb 可能只缩短症状；下一步见 §5。

## 4. 当前状态 / 测试

- 全量 shell：**27 文件 / 27 通过 / 2066 断言**（一次通过）；`test_netd` 141→**142/0**（+1 阈值断言）；
  `test_soak` 44/0、`test_dns_rtt` 36/0 不变；Go `go test -count=1 -v ./...` **26/0**（`TestSHangBurstEscalation` 按 2 次阈值更新）；
  `go vet`、`actionlint`、`sh -n` rc0。
- `buildId=89-20261219T071500Z-nogit`、**files=138**（1.88 的 137 + docs/42；`tests/lab/dnslab` 不打包）；`manifest verify ok=1`
  （digest 以设备 `integrity.json` 为准）；witness 重建、guard rc=0、no alert；`manifest-check` 2/0；`smoke --live` 应为 166/0（见下）；
  `netctl audit in sync`。
- 设备：`module.prop=1.89`、`ah-netd 1.89`（sha `a52f2024…`）；netwatch 18708（阈值 2）；1.88 之后至 15:08 无自然 S-hang，
  15:08:24 出现一次自然 S-hang（RTT 正常；详见 docs/43；`dns_restarts_today 21→22`、`1h=1`、`dns_alert=0`）；`vpn=on`、`dns_probe=ok`、`dns_upstream=198.19.255.254`、`force_fb` 不存在、
  `config 113/0/0`、`proxy_keepalive` off；RTT 采样 + soak 继续；lab 进程 `dnslab=0`、`dns15353=0`，生产未受影响。
- 1.87 的 force_fb 突发升级在真实突发的效果仍待观察；本轮 lab 只证明机制与选型（force_fb 对慢主有效；fast-dns-retry 无效；all-servers 有投毒面）。

## 5. 仍未做 / 下一步

1. **Recv-Q 堆积根因**：下一次 S-hang 时抓 `/proc/<dns.pid>/wchan`、`stat` 状态、`dns.log` 写入时间、iostat/load；验证是否日志写/I/O 阻塞；
   可考虑 `--log-facility` 改写内存/降低日志量或 `--log-async` 等，但需对照实验。
2. 自然 S-hang 与 `dns-rtt.tsv` 对齐（RTT 采样运行中；lab 预测 slow primary RTT 从 ~19ms 升到 >1s）。
3. Go 阶段 2 剩余（探针状态机/主循环/wake、VPN/路径/VIP 探针、daemon）；native / `NETMON_DNS=0` / 热点 toggle；soak 自启未实际重启验证；
   VPN 假死/投毒；`clients.sh`/`diy.sh` 协议化、witness、CI Ubuntu、dnsmasq 缓存/TTL、Recv-Q=0 静默挂死。
