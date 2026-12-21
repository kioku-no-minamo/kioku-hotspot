# 67. 2.00：热点关闭时 teardown 死循环 / VIP 告警刷屏 / 调试进程 CPU 清理

> [← 返回文档索引](README.md) · [← 66 真机演练](66-daemon-clients-diy-live-drills-2026-12-20.md) · [← 64 过夜观察](64-overnight-vpn-absent-soak-rollover-2026-12-20.md) · [← 29 整改/自愈](29-rectification-2026-12-17.md)
>
> 2026-12-21 用户报：**hotspot 实际 off（daemon.json ap_up=0）但每 5–15s 报错**：`[vpn] · sharing off (teardown); netctl mode=off` 130 次/18min、
> `reconcile lock busy` 84 次、`⚠ vip probe: VIP DNAT rule missing` 237 次；开机 17.9h 累计 root CPU ~2250s（3.6% 单核），
> 电池 UID 0 1811mAh（占放电 24%）；还挂着 soak / dns-rtt / dns-rtt-direct / connlog / cpuwatch / manifest watch。
> 本轮定位为 **热点合法关闭（force 不存在 + 低电/定位失败/飞行模式）时的空转链**，不是某个进程死循环；同时清理调试采样进程、调低过频 reconcile。

## 1. 现场时间线（12-21，`auto_hotspot.log` 当前 100KB ≈ 10:22–12:12）

- `force` 文件 mtime **11:55:58**；日志 `[forceap] force mode enabled` 11:56:08、`· force mode (...)` **11:56:15** → 用户在 11:56 才重新打开 force（复现/恢复）。之前 force 不存在，daemon 走**正常条件**：
  - 09:15:55 `✗ location unavailable ... no cached fix within 1800s`；
  - 11:04:15、11:10:39 `✈ airplane mode on`（关闭热点/射频，之后恢复）；
  - 11:54:45 `✗ battery too low: charging but 31% <= 50%`。
  - → 条件失败累计 2 次后 daemon `disable_hotspot`；无共享接口（`share_ifaces` 空），随后进入**无共享空转**。这是“hotspot off”的直接原因（force 未开 + 电池低/定位失败/飞行模式），**不是 daemon 误关**；force 于 11:56 恢复后热点/网络恢复。
- 空转时每 30s 一次的正常循环仍做：
  1. `dhcp_dns_guard`（~0.2s）、`vip_guard` → `vipmap ensure`（~0.7s real / ~1.2s CPU）；
  2. 末尾 `else vpn_teardown` → `vpnshare.sh teardown` **每次 `VS_FORCE=1` 写意图 + `netctl reconcile --force` + `· sharing off (teardown)` 日志**；
  3. `netmon_tick` → 完整 `netmon.sh tick`（~2.9s real / ~1.3s CPU，即使无共享接口/无 DNS 代理）；
  4. `stats_tick`、`netmon_tick`、`notify`；`netctl` 期间与 stabilityd 4s 周期 reconcile 抢锁 → `reconcile lock busy`。
- stabilityd 每 1s 循环，但 `NETCTL_EVERY=4` → 后台约每 4s `netctl reconcile`；热点关闭时 `vip probe` 每 15s 仍探测 → `VIP DNAT rule missing` 每次告警（237 次/2h），并拉 `ah-netd vipprobe`。
- `dns_stop_watch_loop` 子进程每 0.25s 醒（4×/s），即使 Go 看门狗心跳新鲜 → 19h ~277s CPU；`ah-netd`（netwatch+dnswatch）19h ~739s；stabilityd 父+子 ~861s；`cpuwatch.sh` 2s 采样 ~252s；`tunshare` 170s；`daemon` 87s；`ip6tables-restore` 256s 是 **system netd 的 worker（ppid 2148，不是 netctl）**，由热点/飞行模式重配触发。
- 调试：`soak.sh run 60`（pid 12757）、`dns-rtt.sh run 30`（12769）、`dns-rtt-direct.sh run 30`（12775）、`connlog.sh`（supervisor slot 13145）、`cpuwatch.sh run`（slot 13181）、`manifest.sh watch`（11574，1800s 一次，保留）。

## 2. 2.00 修复

| # | 改动 | 位置 | 效果 |
| :-: | :--- | :--- | :--- |
| 1 | **vpnshare teardown 幂等**：`want=0` 且 `state∈{off,absent,disabled}` 且 `netctl mode∈{off,none,空}` → 直接 `exit 0`（不写意图/不 reconcile/不日志）；首次（want=1 / state on / netctl tun）仍 `VS_TEARDOWN=1, VS_FORCE=1` | `vpnshare.sh` `teardown)` | 空转循环中 teardown 日志与 force reconcile 归零；不再是“死循环” |
| 2 | `vpnshare ensure`：意图未变 `force=0` 时**跳过 reconcile**（仍写/回填 vpn.json）；意图变化/缺失仍 `--force` | `vpnshare.sh` `vs_ensure` | 每轮省 ~0.6s；修复后实测 ensure 1.0s→0.55s real |
| 3 | **VIP 不适用即跳过**：stabilityd 主循环 `IFACES=$(nl_share_ifaces)` 为空 → `VIP_OK=1; VIP_TARGET=""; VIP_LAST_OK=1`，不跑 `probe_vip`；有共享才按 15s 探 | `tools/stabilityd.sh` 主循环 VIP 段 | 热点关闭时 0 次 `VIP DNAT rule missing`、0 次 vipprobe |
| 4 | **VIP rule missing 只在转换时告警**（Go 路径 + shell 回落）：`VIP_LAST_OK != 0` 才 log/event；之后重复缺失静默、恢复仍 log recovered | `tools/stabilityd.sh` `probe_vip` | 热点关闭后最多 1 条告警（旧版每 15s 一条） |
| 5 | **vip_guard 空转跳过**：无共享接口、无 `/data/local/tmp/ah_vip.state`、`vip.json` 无 `want=1` → 不跑 `vipmap ensure`（用 `case` 判定，不新增 `grep -q`） | `daemon.sh` `vip_guard` | 省 ~0.7s/轮；有共享/有意图时仍原样 ensure |
| 6 | **netmon tick 无对象早退**：`share_ifaces` 空且 `dns_alive` 假 → `exit 0`（在 dns_lock/dns_start 之前） | `tools/netmon.sh` `tick)` | 热点关闭时整轮 ~3s/1.3s CPU 归零；有共享或 5353 仍在时照常（负责收尾） |
| 7 | **dns-watch shell 兜底降唤醒**：心跳 `_hb0` 新鲜（≤3s）→ `sleep 1`；过期/缺失 → 原 `sleep 0.25`（细粒度不变） | `tools/stabilityd.sh` `dns_stop_watch_loop` | 子进程 4×/s → 1×/s，心跳失效自动回原速 |
| 8 | **调优 `NETCTL_EVERY=4 → 30`**（设备 config；备份 `/data/local/tmp/ah_config_backups/config-netctl-*`；schema 1..86400；validate 113/0/0） | 设备 `config.conf` | 周期 reconcile 15/min→2/min；实测 75s 窗口 lockbusy **0**（之前 ~10/min）；防漂移最坏 30s（事件/wake 仍即时；回 4 可恢复 12s 内自愈） |
| 9 | **停调试/soak**：`soak stop`、`dns-rtt stop`、`dns-rtt-direct stop`；supervisor `stop connlog`、`stop cpuwatch`（slots enabled=0）；`manifest watch` 保留（安全复核，30min 一次） | 设备 | 去掉 252s cpuwatch、connlog、soak/rtt 采样；保留 daemon/stabilityd/netwatch/tunshare/supervisor/manifest |
| 10 | 真机演练后恢复 `force=1`（用户 11:55 的状态）、battery reset、hotspot/owned 正常 | 设备 | 见 §4 |

## 3. 验证

- **修复前**（用户现场 + 现场复测）：tail 1000 行（10:22–12:12）`teardown=174`、`VIP DNAT missing=324`、`lock busy=218`；`netmon tick` ~2.9s real / 1.3s CPU；`vpnshare ensure` ~1.0s / 1.7s CPU；`vipmap ensure` 0.7s；`portfwd apply` ~1.2s；`netctl reconcile` 无变化 0.6s/CPU；`NETCTL_EVERY=4`。
- **修复后**（2.00 部署，daemon 23670 / stabilityd 31683）：
  - **`NETCTL_EVERY=30`**：75s 窗口 `lockbusy=0 / applied=0 / lines=1`；修复后 40s on-state `lockbusy=1 / teardown=0 / vipmissing=0`（之前 ~10/min）。
  - **热点 off 受控演练**（12:45:10–12:48:26；force 已 0；`dumpsys battery set level 31` 让 check_charging 判 `battery too low`；**无 force**）：12:45:55 `hotspot disabled`；窗口 12:45:55→12:47:58（123s，含关闭过渡）：**`teardown=1`、`vipmissing=0`、`lockbusy=6`（全在 12:45:57 关闭瞬间的 netwatch 事件风暴）、`idleoff=1`、`lines=25`**；12:47:58 `dumpsys battery reset`（真实 67%，charging）→ 12:48:26 自动 re-enable（27s）；audit in sync；PC 12:48:59 恢复。
  - 对比用户现场：`teardown` 130 次/18min → 1 次/2min；`VIP DNAT missing` 237 次/2h → **0**；`lock busy` 84 次/18min → 关闭瞬间 6 次后归零。
  - 说明：前两次 off 演练未成立（第一次 battery≥50 条件满足 → keep-ours；第二次被上一轮 safety 在 12:26:41 提前 touch force 干扰）——不作证据。
  - 端点：12:49:10 恢复 `force=1`；daemon 23670、stabilityd 31683、hs=10、ap=1、PC ping、`vpn=on`、`probe/path/vip ok`、`audit in sync`；`manifest verify ok`、无 integrity alert；`config 113/0/0`；`soak/rtt/direct` stopped、`connlog/cpuwatch` slots enabled=0；`dns_restarts_today=7/1h=7 dns_alert=1`（演练重启；未清，1h 后回落）。
- 测试：新 `tests/test_cpu_loop_fixes.sh` **54/0**（vpnshare teardown 幂等状态机小运行时 + netmon 早退小运行时 + VIP/VIP 跳过/dns-watch/daemon 静态契约）；相关回归 `test_pathvip_probe` 278/0、`test_stability_logic` 142/0、`test_dns_single` 281/0、`test_daphase` 512/0、`test_hotpolicy` 430/0、`test_ownership` 69/0；全量见 README/CI（47 文件）。
- 真机：2.00 `ah-netd` sha `4e405793…`；`buildId=200-20261221T043000Z-nogit`。

## 4. 残留 / 后续（不掩盖）

- **导致 hotspot off 的 force 缺失**：日志只覆盖 10:22 后；force mtime 11:55:58 说明用户 11:56 才重新 forceap on，更早日志已轮转。当前证据只说明“force 不在 + 低电 31% + 定位失败 + 飞行模式 → 合法 off”；**谁在何时关了 force 无法确认**。若需“force 常驻”，可在 forceap/UI 上加强提示；本轮未改。
- **on-state 仍有每 30s helper 开销**：`netmon tick`（2.8s real / 1.1s CPU，热区在 dns 扫描/统计）、`portfwd apply`（1.2s real / 1.6s CPU，即使 portfwd.json want=0）、`vipmap ensure` 0.7s、`vpnshare ensure` 0.55s、`clients/dhcp` ~0.4s；合计仍显著（用户 3.6% 平均主要来自这些 + 调试进程）。下一步建议：portfwd 无规则快路径、netmon 按需/降频、vpnshare/vipmap 缓存。
- `ah-netd`（netwatch+dnswatch）19h 739s：dnswatch 250ms 每拍读 config + 写心跳；可节流（每 8 拍读 config、心跳 1s）；未在本轮改。
- stabilityd 主循环 1.5% + shell 看门狗子进程；`wakewait` 每循环 fork `timeout+ah-netd`；未改。
- `manifest watch` 保留（不是调试；1800s 一次）；如要彻底零后台可 `AH_INTEGRITY_RECHECK_S=0`，但会失去周期完整性复核。
- `NETCTL_EVERY=30` 是设备配置调优（备份可回滚）；若更看重 12s 内防漂移自愈，改回 4（CPU/锁忙会回来）。
- `ip6tables-restore` 234s 是 system netd 的 worker，不是模块直接消耗；热点/飞行模式反复重配时才会高。
