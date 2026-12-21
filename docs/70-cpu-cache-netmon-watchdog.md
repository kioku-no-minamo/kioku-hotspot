# 70. 2.02：state_get 快速路径 / netmon 非阻塞看门狗 / helper TTL 缓存 / force 去重

> [← 返回文档索引](README.md) · [← 66 演练](66-daemon-clients-diy-live-drills-2026-12-20.md) · [← 67 teardown](67-cpu-teardown-loop-fixes.md) · [← 68 2.01 helper](68-cpu-helper-optimizations.md) · [← 69 Go dnswatch](69-go-dnswatch-tick.md)
>
> 接 2.01 剩余点：`vpnshare ensure 0.5s`、`clients+dhcp ~0.4s`、`netmon tick 单次 2.7s real`、`stabilityd 1s + 子进程`、`supervisor 1s`。
> 2.02（2026-12-21 17:22–17:50 真机部署/验证）做了一轮全局读状态加速 + 看门狗非阻塞 + 稳定态 TTL + 去掉 force 分支重复 helper。

## 1. 2.02 改动与实测

| 项 | 旧 | 2.02 | 说明 |
| :--- | :--- | :--- | :--- |
| **`state_get`**（全局读 JSON） | 每次 fork awk；本机 100 次 **5044ms** | 纯 shell 快路径；100 次 **133ms**（本机）；设备 20 次 0.11s | `tools/state.sh`：`_state_get_awk` 保留原实现；`state_get` 读整文件（shell `read` 无 fork）后按 `"key":` 直接切片。带空格/转义/缺 key 自动回退 awk；`test_state` 26/0；vpnshare/clients/dhcp/netmon/stabilityd 全部受益（尤其 Windows/MSYS 测试环境） |
| **`netmon.sh tick` 总耗时** | 2.8s real（其中 `dns_watchdog` **sleep 2**；`dns_start` ~0.39s） | **0.76s real**（u 0.51 + sys 0.54） | `dns_watchdog` 改为**跨拍采样**：`$DIR/dns.cpu.sample` 记 `pid ts ticks`，≥2s 后比较，平均 >55 tick/s（原 60/s）才重启；**不再 sleep 2、不再持 dns 控制锁 2s、不阻塞 daemon 2s**。代价：空转检测从「2s 窗口」变「下一拍（≤60s）」；S-hang/重启仍由 stabilityd/Go 探针更快发现。tick 仍 `NETMON_TICK_MIN=60`，关闭态早退不变 |
| **force 分支重复 helper** | `is_hotspot_on` 分支后，`share_ifaces` 分支又调 `apply_alias` + `vpn_ensure` → 每 30s 调 **两次** `vpnshare ensure`（~0.5s 重复） | `_force_hs_on` 标记；第二处仅 USB-only/刚拉起时补 | 每 30s 省一次 vpnshare（~0.5s）+ apply_alias；`test_daphase`/`test_hotpolicy` 仍 512/430 |
| **`vpnshare ensure`** | 0.52–0.61s/轮；`vs_write_vpn` 2 次/轮（0.13s） | 0.36–0.52s/轮；force=0 时 **只写 1 次**（~0.07s） | force=0 跳过预写，回填后写一次；仍保留 `ts` 刷新；启动/probes 成本在 |
| **`vpn_ensure` TTL** | 每 30s 一次（0.5s） | **60s**（`VPN_ENSURE_EVERY`），指纹（`net.json vpn` / `tun.json phase,ready` / `dns.json proxy_alive,addr`）变化立即跑；`vpn.json` 不存在也立即 | 真机 `vpn.json ts`：17:43:47 → 17:44:48（**61s**）→ 确认一次/60s；VPN 断/连、DNS 代理切换仍下一轮（≤30s）接管；`enable_hotspot` 清零 |
| **`clients_apply` TTL** | 每 30s（0.12–0.24s） | **60s**（`CLIENTS_APPLY_EVERY`）；`enable_hotspot` 清零；白名单/踢人命令自身立即 apply | 稳定态省解析/扫描；真实 apply 失败不更新时间（下轮重试） |
| **`dhcp_dns_guard` TTL** | 每 30s（0.14–0.19s） | **60s**（`DHCP_DNS_ENSURE_EVERY`）；`enable_hotspot` 清零 | dns_tether 重生仍由 Go/shell ~2s guard 立即 ensure（stabilityd:1606-1613）；daemon 只是兜底 |
| **`dns_stop_watch_loop` 子进程** | 心跳新鲜 1s（2.01）；原 0.25s | 心跳新鲜 **2s**；过期/缺失仍 0.25s | 30s delta：子进程 **2 ticks=0.07%**（2.01 同法 5/20s=0.25%）；Go 死掉最坏 ~4–5s 接管 |
| **supervisor 主循环** | sleep 1s（~0.4–0.5%） | **sleep 2s**（文件已部署；`test_supervisor` 19/0） | 运行中的 supervisor 仍是旧 1s 循环：**18:02 已重启 supervisor 后生效**（新 pid 869；重启时 connlog/cpuwatch 曾按 config 重新启用，随即再次 stop；daemon 979 / stabilityd 955 / netwatch 964 / tunshare 949）；重启前旧循环 30s delta 9 ticks=0.30% |

### 2.02 现场 CPU delta（17:45–17:46，30s；3000 ticks=100% 单核；已清理测量事故进程，见 §3）

- supervisor 12787：**9**（0.30%，旧 1s 循环）；daemon 12800：**4**（0.13%）；stabilityd 父 14041：**21**（0.70%）；stabilityd dns-watch 子 14106：**2**（0.07%）；netwatch 21176（ah-netd 常驻）：**26**（0.87%）。
- helper（同窗口 `time sh`）：`vpnshare ensure` 0.37s real / 0.34u+0.21s；`clients apply` 0.12s；`dhcpdns ensure` 0.15s；`portfwd apply` 0.12s；`vipmap ensure` 0.23s；`netmon tick`（清 `.tick.last` 后整次）0.76s real / 0.51u+0.54s。
- 相比 2.01 的每轮（30s）：vpnshare 0.5s→0.18s 均摊；clients+dhcp 0.35s→0.14s 均摊；netmon 0.78s→0.38s 均摊；force 重复去除省 ~0.5s/轮；dns-watch 子 0.25%→0.07%。
- 17:32 重启后至 17:46：`lockbusy=0`、`teardown=0`、`vipmissing=0`、`[vpn]` 仅 0（TTL 稳定态不写日志）；audit in sync；hs=4/ap=1、force=1、VPN on、probe ok、无 alert；`dns_restarts_today=13 / 1h=0 / dns_alert=0`。

## 2. 第三条 netd/iptables 复核

17:46 `top` 仍见 `iptables-restore`（新 pid 29160，17.8%）/`ip6tables-restore` 5816（10.7%）/`system_server`（35.7%）；父进程仍是系统 netd 2148。同期模块 `netctl` 0 apply、0 lockbusy；系统侧活跃 app/防火墙策略更新继续（AFWall+ 等）。**不由模块控制**（详见 docs/68 §2），本轮不再尝试模块侧规避。

## 3. 测量事故与清理（诚实记录）

- 本轮自建的 `state_get` 性能基准脚本有一行 `while [ $i -lt 5 ]; do vs_dummy=1; done` **漏了 `i=$((i+1))`** → 自 17:25 起以 100% 单核空转 ~21min（pid 10330，父 9702），17:46 发现并 kill；已删 `/data/local/tmp/{nm_lib,vs_lib,x.sh,y.sh,ah_state_prof}`。
- 该进程是 lead 的一次性 benchmark，**不是模块/守护**；只影响 17:25–17:46 的整机 load/系统侧观测，不计入模块 CPU 归因。清理后 17:45–17:46 的 30s delta 与 helper 时间为干净读数（仍受整机活跃 app/system_server 影响，非隔离环境）。
- 未做长时间（1h+）曲线；只做 30s ticks + 单次 `time`。

## 4. 测试 / 部署

- `tests/test_cpu_loop_fixes.sh` 扩至 **101 通过 / 0 失败**（新增：state_get 快速=awk 运行时（数字/串/空串/空格/冒号=空格/缺 key/带空格 JSON 回退）；dns_watchdog 跨拍采样/无 sleep2/55×el；TTL 常量/指纹/force `_force_hs_on` 去重/enable 清零；supervisor sleep 2；dns-watch 2s）。
- 回归：`test_state` 26、`test_daphase` 512、`test_hotpolicy` 430、`test_features` 54、`test_vpnstate` 200、`test_vpn_absent` 29、`test_stability_logic` 142、`test_ownership` 69、`test_dns_single` 281、`test_supervisor` 19、`test_wakewait` 175 全 0 失败。
- 部署：2.02（`versionCode=202`、`buildId=202-20261221T095000Z-nogit`）；文件 `tools/state.sh`、`tools/netmon.sh`、`tools/stabilityd.sh`、`tools/supervisor.sh`、`daemon.sh`、`vpnshare.sh` 已上机；daemon 12800 / stabilityd 14041（含子 14106）/ netwatch 21176；docs/70 + 2.02 后 manifest 171。WSL/CI 全量见 README/HANDOFF。

## 5. 残留

- `vpnshare ensure` 单次仍 0.36–0.52s（TTL 60s 后均摊 ~0.2s/30s）；其启动、6 个 netlib 探测、`vs_write_vpn` 各占一部分，继续压需要把 vs_ensure 拆到常驻或缓存 nl 快照。
- `stabilityd` 主循环仍 1s（`DNS_PROBE_EVERY=1`）+ Go 探针/decide/wakewait 基础唤醒（父 0.70% + 子 0.07%）；本轮未合并 Go 子命令。
- `netmon tick` 单次 0.76s real / ~1.0s CPU（`dns_start` 扫描/上游解析为主），已 60s 一次；`dns_watchdog` 空转检测延迟变为下一拍（≤60s），S-hang 仍靠探针。
- `vipmap ensure` 0.23s/30s、`portfwd apply` 0.12s/30s；`supervisor` 2s 循环已于 18:02 重启后生效。
- 系统侧 netd iptables-restore/system_server 高占用见 §2。

## 3b. 2.02 部署过程中的 integrity alert（17:30:59，历史事件，未清）

- 2.02 热部署 17:22–17:23 先上了 `tools/state.sh` / `tools/netmon.sh`（当轮未立即重生成 manifest）→ `manifest.sh watch` 在 **17:30:59** 正确报告 `reason=files_changed`（expected=actual=2.01 旧 hash `9643e3f9…`，baseline=1）并写 `/data/adb/auto_hotspot.integrity.alert`。
- 17:47 生成 2.02 manifest（171 文件，buildId 202-…）、bootstrap、verify **ok=1**、guard rc0；`manifest.sh status`：`integrity: ok=1 expected=actual=05003c45… missing=0 changed=0 extra=0`。
- 按既定约定 **不手动清 alert/events**；该条是本次热部署过程记录，**不是篡改/完整性失败**，后续 verify/guard 均 ok。下次不要先热改文件再补 manifest：应一次部署 + 立刻 generate/bootstrap。
