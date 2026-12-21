# 68. 2.01：on-state helper 降载 / dns-watch & wakewait / netd-iptables-restore 核查

> [← 返回文档索引](README.md) · [← 67 teardown 空转修复](67-cpu-teardown-loop-fixes.md) · [← 69 Go dnswatch 节拍](69-go-dnswatch-tick.md)
>
> 接 2.00 的三条残留 CPU 点：① 热点开着时每 30s helper（portfwd/vipmap/netmon/vpnshare…）；② ah-netd 250ms dnswatch 每拍读 config/写心跳 + wakewait 每轮 fork `timeout+ah-netd`；③ `ip6tables-restore` 234s（system netd worker）。
> 本轮（2.01，设备 13:27 部署，`ah-netd` 2.01 / `buildId=201-20261221T053000Z-nogit`）做 ①② 的代码优化，并对 ③ 现场取证。

## 1. 优化前后（设备 12-21 13:27–13:29 实测；`time sh <cmd>`，均为同一设备同负载区间）

| helper（daemon 每轮调用） | 2.00 | 2.01 | 做法 |
| :--- | ---: | ---: | :--- |
| `tools/portfwd.sh apply` | 1.17s real / 0.78u+0.87s CPU | **0.17s real / 0.12u+0.13s CPU** | `write_reconcile`：`changed=0` 时**不再** `netctl reconcile`（旧版即使 `portfwd.json want=0` 也每轮 `sh netctl reconcile` ~0.6s + 解析 ~0.6s）；变化仍 `--force` |
| `tools/vipmap.sh ensure` | 0.68–0.74s real / ~1.2s CPU | **0.20s real / 0.13u+0.17s CPU** | 意图未变分支不再 `netctl reconcile`（地址仍 `add_addr` 幂等补挂；addr 缺失由 netwatch 事件对账；规则漂移由 stabilityd 周期对账）；映射变化仍 `--force` |
| `vpnshare.sh ensure` | 1.0s（2.00 跳 reconcile 后 0.55s） | **0.50s real / 0.47u+0.43s CPU** | 2.00 已跳过未变 reconcile；本轮未缓存（需保持 VPN 共享意图新鲜） |
| `tools/netmon.sh tick` | **2.8s real / ~1.1s CPU / 30s** | 首拍 2.71s real / 0.47u+0.53s CPU；**同 60s 内再调 0.03s 直接返回** | 新增 `NETMON_TICK_MIN`（默认 **60s**）：`.tick.last` 记上次真正 tick 时间；daemon 每 30s 调 → 实际 ~1 次/60s（减半）。无共享+无 DNS 的早退仍在节流之前（关闭态 0 成本）。DNS 探针/重启由 stabilityd 1s 探针 + netmon dns restart 保证；`NETMON_TICK_MIN=30` 可恢复原频率 |
| `clients.sh apply` | 0.14–0.17s | 0.14–0.17s | 已幂等；未改 |
| `dhcpdns.sh ensure` | 0.19–0.21s | 0.19–0.21s | 未改 |
| `stabilityd wakewait_go` | `timeout 10 ah-netd wakewait`（每轮 2 进程） | **直接 `ah-netd wakewait`**（1 进程） | Go 自带 `--timeout "$1"`（1–2s）+ `--poll-ms 250` 已兜底；去掉每轮 `timeout` 外壳（实测 direct 1.00s/0.00s CPU，timeout 1.01s/0.01s CPU，省一个 fork/轮） |

**dnswatch pacing（docs/69，Go 改动）**：250ms 拍不再每拍 `read config.conf` + 写心跳，改 **config 2s 重读 / 心跳 1s 写**（大 tick 时 1s housekeeping 保心跳；S-hang 时延不变）。
20s 窗口 CPU delta（`/proc/<pid>/stat` utime+stime，2000 ticks=100%）：
- `ah-netd`(netwatch+dnswatch) 21176：**1.0%**（2.00 同法 10s 测得 1.7%；19h 累计 ~739s → 预期明显下降）；
- stabilityd 父 20025：**1.0%**（旧 1.5%）；dns-watch 子 20280：**0.25%**（旧 0.7%）；
- daemon 19309：20s 内 0 tick（等 30s 拍）；supervisor 12787：**0.5%**（+10 ticks/20s；1s 主循环，未改）；
- `dns.watch_go` 实测 age=0（`hb=1797830894 now=1797830894`），启动日志 `dnswatch started tick=250ms q=512B/4 guard=8 netmon=true/true`。

## 2. 第三条：`ip6tables-restore` 234s 的核查（system netd，不是模块）

- 进程树：`2148 /system/bin/netd` → `5816 ip6tables-restore --noflush -w -v`、`21707 iptables-restore --noflush -w -v`（父进程是 **netd**；不是 `tools/netctl.sh` 的子进程）。`netctl` 用独立 `/system/bin/iptables`/`ip` 命令，不经过这两个 worker。
- 13:29 现场 `top -b -n1`: `ip6tables-restore` 5816 **10.0%**、`iptables-restore` 21707 **6.6%**、`netd` 2148 **6.6%**、`system_server` **30.0%**；同时 `netctl ✓ applied` 近 3 分钟 **0 次**；模块日志无 netctl 变更。设备安装有 `dev.ukanth.ufirewall`（AFWall+）进程；热点/活跃 app（deepseek.chat、rikkahub、system_server 等）在跑。
- 20s ticks：5816 +20（1.0%）、21707 +21（1.05%）——**当前仍有系统侧 netd/iptables 活动**（热点开着 + 用户活跃 app/系统防火墙/网络策略更新时 netd 通过这两 worker 重写规则）；`ip6tables-restore` 累计 308s、`iptables-restore` 73s，是 **system netd** 的累计，不归模块。
- 结论：该条不是模块 netctl 的消耗，也无法在模块内关闭（改系统 netd/AFWall/系统策略超出模块边界）；2.00 已消除模块侧多余 reconcile（NETCTL_EVERY=30、portfwd/vipmap/vpnshare 未变不再 reconcile、teardown 幂等），模块侧 `netctl` 近 3min 0 次 apply。继续观察：若 netd worker CPU 长期 >5%，应查 AFWall+/系统 tethering/网络策略，而不是 auto_hotspot。
- 说明：用户所列 234s 是 17.9h 累计（≈0.34% 单核），本轮现场因活跃使用/系统策略短时更高；不能归因为模块。

## 3. 未改/残留

- `vpnshare.sh ensure` 仍 0.50s/轮（30s）：需保持 VPN 共享意图新鲜，未做 TTL 缓存；可后续把 netlib 探测缓存/增量。
- `clients.sh apply` 0.15s、`dhcpdns.sh ensure` 0.2s、`daemon` 本身、`supervisor` 1s 循环（0.5%）未改。
- `stabilityd` 主循环仍 1s（`DNS_PROBE_EVERY=1` 用户配置）+ 多次 Go 子进程（dnsprobe/decide/vpnprobe/pathprobe/wakewait）；父进程 1.0% + 子 0.25% 已比 2.00 降低，但仍有基础唤醒。
- `netmon tick` 单次 2.7s real / 1.0s CPU 的内部成本未拆（DNS 扫描/conntrack/域名统计）；降频到 60s 后均摊 ~0.45s CPU/30s；可继续优化内部。
- `ip6tables-restore`/netd 系统侧高占用见 §2，不由模块控制。

## 4. 测试 / 部署

- 新/扩测试：`tests/test_cpu_loop_fixes.sh` 扩至 **76 通过 / 0 失败**（新增：portfwd write_reconcile 未变不调 netctl 运行时、变化 --force；vipmap changed=0 分支无 reconcile；netmon 早退→60s 节流→dns_start 顺序；wakewait 无 timeout 壳；dnswatch pacing 常量/字段/函数）。
- 回归：`test_features` 54、`test_dns_single` 281、`test_wakewait` 175、`test_stability_logic` 142、`test_pathvip_probe` 278、`test_observability` 269、`test_supervisor` 19、`test_ownership` 69 全 0 失败；Go `test` **124 PASS / 4 SKIP**（含 dnswatch pacing 新 5 顶层测试；Linux 128/0/0，见 docs/69）。
- 设备：2.01 `ah-netd` sha 见 build；manifest 168 → 补 docs 68/69 后 170；`supervisor restart daemon stabilityd netwatch` 后 daemon 19309 / stabilityd 20025 / netwatch 21176；`force=1`、hs=10、ap=1、`vpn=on`、`probe/path/vip ok`、audit sync、alert none。
- WSL/CI 全量计数见 README/HANDOFF；CI Ubuntu 47 文件。
