# 71. netd 系统侧高占用排查（2026-12-21 17:54–18:03）

> [← 返回文档索引](README.md) · [← 68 2.01 netd 初查](68-cpu-helper-optimizations.md) · [← 70 2.02](70-cpu-cache-netmon-watchdog.md)
>
> 起因：2.01/2.02 之后，模块自身 CPU 已压到低位，但 `top` 仍偶见 `iptables-restore` / `ip6tables-restore` / `netd` / `system_server` 高占用。用户要求“顺便排查一下 netd 系统侧高占用”。本轮只做只读取证 + 一次 22s 模块暂停对照，**未改系统 netd、未杀 netd/iptables-restore、未改用户 VPN/Astrill**。

## 1. 结论（一句话）

**不是 auto_hotspot 模块在持续写规则**：`iptables-restore`(29160) / `ip6tables-restore`(5816) 是 **system netd(2148)** 的常驻 worker，约每 ~3s 同时收到一批等长命令（v4/v6 字节数完全相同：1452/2659/3866 B），即使 **daemon + stabilityd 全部暂停**仍照常发生；时间上与 `system_server` 的 `NetworkPolicy: updateNetworkEnabledNL()` / `TetherController` / `OplusTetheringStatistician` 3s 节拍、以及 **Astrill VPN（`com.astrill.astrillvpn:remote`，uid 10332 / pid 28040）反复 `requestNetwork`** 对齐。规则终态在稳定窗口里**没有变化**（normalized diff 为空），说明 netd 在**重复重放同一批防火墙/带宽/tether 链**（例如 `fw_*` / `bw_costly_tun0`）——这是 Android `NetworkPolicy`/Bandwidth/Tethering 与 OEM 统计 + 外部 VPN 的系统侧行为，不是模块 netctl 的问题。

## 2. 证据链

### 2.1 进程归属 / 模块侧无写入

- `2148 netd` 的子进程：`5816 ip6tables-restore --noflush -w -v`、`29160 iptables-restore --noflush -w -v`（另有少量短命 child，如 20338 ticks=1）。**父进程是 netd**；模块 `tools/netctl.sh` 使用独立 `/system/bin/iptables`/`ip`，不是这两个 worker。
- 17:47–18:02：模块 `netctl ✓ applied` **0 次**（仅 17:55:22 一次 lock busy，顺带跳过）；`audit in sync`；`ip -4 rule / route / addr` 20s diff 全 0；`[netd] trigger`（模块自己的 netlink watcher）无事件。18:02:52 的 `[netctl] ✓ applied: mode=tun ...` 是 18:02 supervisor 重启后的正常恢复，不是持续 churn。
- 17:55:25→45 归一化 ip6tables（去计数器/时间戳）只出现一行变化：`-:bw_costly_tun0 - [0:0]`（该链被删除/重建）；17:57:25→40 归一化 v4/v6 diff **0 行**；17:57:00→20 又有变化（含同名链重建）。`bw_costly_*` 是 Android BandwidthController 的 “costly network” 链；`tun0` 是 Astrill VPN 接口，被归为 costly。
- 2s 采样 17:56:05–17:56:27：`bw_costly_rmnet_data6,:bw_costly_shared,:bw_costly_tun0` 持续存在；`bw_costly_tun0` 不是持续增删，只是偶发重建。

### 2.2 约 3s 一次的 restore worker 命令流

逐秒读 `/proc/<worker>/io` 的 `rchar` 增量（无 `iptables-save` 干扰）：

```
18:00:58 r4=+0    r6=+0
18:00:59 r4=+0    r6=+0
18:01:00 r4=+1452 r6=+1452
18:01:01 r4=+0    r6=+0
18:01:02 r4=+0    r6=+0
18:01:03 r4=+3866 r6=+3866
18:01:04 r4=+0    r6=+0
18:01:05 r4=+0    r6=+0
18:01:06 r4=+2659 r6=+2659
18:01:07 r4=+0    r6=+0
18:01:08 r4=+0    r6=+0
18:01:09 r4=+2659 r6=+2659
18:01:10 r4=+0    r6=+0
18:01:11 r4=+98   r6=+147
```

- v4 与 v6 worker 的字节数**逐拍完全相同** → 是 netd 成对下发的同一批规则（典型 `IptablesRestoreController` 的 IPv4/IPv6 firewall/tether 重放）。
- 20s 内：29160 rchar +26,737、syscr +145、ticks +37（≈0.9% 单核）；5816 rchar +26,737、syscr +181、ticks +35（≈0.9%）。快照高载时 top 见到 10–18%。
- 一次 15s 归一化 diff 为空 → 这些命令**多数不改变终态**，只是重复解析/重放；因此不能用规则变化解释全部 CPU，主要是 netd 反复重放链。

### 2.3 对照：暂停模块 daemon + stabilityd 22s

18:01:25 `supervisor.sh stop daemon` / `stop stabilityd`（AH 热点仍在，force=1；模块 netctl/Go netwatch 无 apply）；期间 rchar 增量仍然每 ~3s 出现、v4/v6 等长：

```
18:01:36 +1452/+1452    18:01:39 +1452/+1452    18:01:42 +1452/+1452
18:01:46 +2659/+2659    18:01:49 +1452/+1452    18:01:52 +1501/+1501
paused 16s: netd_delta=4 ticks
```

→ **模块计时器/守护不是命令源**。18:02 为恢复模块重启 supervisor（顺带让 2s loop 生效），18:03:58 状态恢复：daemon 979 / stabilityd 955 / netwatch 964 / tunshare 949，connlog/cpuwatch 再次 stop，vpn on、probe/path/vip ok、audit sync。

### 2.4 时间对齐（logcat）

- `2148 TetherController: property_get sys.radio.data.modem_share_flag return 0, 1!`：约 **每 3s**（18:01:08.527、18:01:11.549…）。
- `4118 NetworkPolicy: updateNetworkEnabledNL() return` / `updateNotificationsNL not process`：与 3s 节拍成簇出现（18:01:08.561、.586…），有时每秒数次。
- `4118 ConnectivityService: requestNetwork for uid/pid:10332/28040 ...`：`28040 = com.astrill.astrillvpn:remote`（uid 10332，Astrill VPN）；Astrill 反复请求网络/网络策略，`tun0` 成本评估随之变化 → `bw_costly_tun0` 偶发重建。
- `4118 OplusTetheringStatistician: get tethering traffic ...` + `OplusTetheringNotification` 约每 3s（OEM 热点流量统计/通知）。
- 高载快照：`system_server` 7–36%（17:46 35.7%）、`installd` 37% D 状态（17:57，疑似应用安装/优化）、`com.astrill.astrillvpn:remote` 3.7%；AFWall+（`dev.ukanth.ufirewall`）13:29 曾见 pid 10909，但 17:54–17:57 进程列表未见（非当时主因）。
- 模块自己的直接 iptables：`ensure_firewall` 在 17:42–17:44 曾每 ~30–60s 重新 `iptables -I TERMUX_SSHD ... 8022`（说明该链被系统/其他方清掉后补回）；直接 `iptables` 与 netd restore worker 两条路径，不通过 netd。17:47 后未见重复。

## 3. 为什么是系统侧 & 可做什么

- **归属**：netd 的 `iptables-restore`/`ip6tables-restore` 常驻 worker、`BandwidthController` 的 `bw_costly_tun0`、`NetworkPolicy`/`ConnectivityService`/`OplusTetheringStatistician` 都是 Android/OEM 系统组件，受 **Astrill VPN 网络请求、网络策略/待机桶更新、热点统计**驱动；模块只是使用了 `tun0`（Astrill 的 VPN）共享给热点，无法控制 Astrill 的 requestNetwork 频率或 OEM 的 NetworkPolicy 更新。
- **不建议**：kill netd / iptables-restore worker（Android 网络/热点/VPN 核心，会被重新拉起且可能断网）；为降 CPU 关闭系统防火墙/流量统计；改系统分区。
- **可考虑（按侵入性由低到高）**：
  1. 观察 Astrill VPN（`com.astrill.astrillvpn`）是否处于“始终开启 VPN/网络重试/多路径”设置；升级/重装/切换协议可能减少反复 `requestNetwork`；只在不需要 VPN 时断开 Astrill 可验证（`tun0` 消失时 `bw_costly_tun0` 与相当部分 churn 会消失）。本轮未擅自停 VPN。
  2. OEM 设置里检查“智能网络/网络加速/流量节省/双卡智能切换/热点流量通知”等；`OplusTetheringStatistician` 3s 轮询是系统行为，可关通知但服务仍在。
  3. 检查 AFWall+ 是否启用/有规律地刷规则（系统自带防火墙 + AFWall+ 可能叠加）；如不用可禁用其后台。
  4. 减少后台安装/应用频繁启停（本轮 `installd` 37% / `system_server` 高时 netd 同伴升高；`ConnectivityService` 也见其他 app 请求）。
  5. 若要看是否 Astrill 直接导致：在方便时停 Astrill 30–60s 对比 `rchar` 3s 脉冲与 `bw_costly_tun0`（需短暂断 VPN，由用户决定）。
- **模块侧已做**：不持续写 iptables、不 3s 重放规则；`NETCTL_EVERY=30`、portfwd/vipmap/vpnshare 未变不 reconcile、teardown 幂等；本轮没有为 netd 系统侧改动模块代码（除 2.02 已交付的 helper 降载）。
- 注：2.02 的 supervisor 2s 主循环已在 18:02 重启后生效（新 pid 869）；supervisor 重启时 connlog/cpuwatch 曾按 config 重新启用，已再次 stop（enabled=0）；`dns_restarts_today=15 / 1h=2 / alert=0`（重启后 DNS 重建，正常恢复），`integrity ok=1`（17:30 那条 files_changed 为 2.02 热部署过程记录，未清）。
