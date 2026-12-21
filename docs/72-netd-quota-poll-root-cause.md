# 72. netd 3s iptables-restore 根因：ColorOS 热点通知轮询 → NetworkStats → NetworkPolicy 配额重下发（2026-12-21 19:00–19:13）

> [← 返回文档索引](README.md) · [← 71 netd 系统侧初查](71-netd-system-side-audit.md) · [← 70 2.02](70-cpu-cache-netmon-watchdog.md)
>
> 起因：docs/71 已确认 `iptables-restore` / `ip6tables-restore` 是系统 netd 常驻 worker、不是模块写规则，但“为什么每 ~3s 重放一批等长规则”仍未落到具体调用者。本轮继续只读取证（netd dump、netstats、logcat、oplus-wifi-service.jar dex 反编译 + AOSP 源码对照），定位到可调参数 `softap.notify.freq`，**未改模块代码、未杀 netd、未改用户 VPN/流量限额**。

## 1. 结论（一句话）

**3s 节拍来自 ColorOS 的 `OplusTetheringNotification`（热点流量通知）：它每 `softap.notify.freq` 秒（属性未设置时默认 3s）调用 `OplusTetheringStatistician.getTotalTraffic()` → `NetworkStatsManager.forceUpdate()` + 每 SIM `querySummary()`；每次 stats poll 都会触发 AOSP `NetworkPolicyManagerService` 注册的 `UsageCallback`（`thresholdBytes=0`）→ `updateNetworkRulesNL()` → 对 `rmnet_data6` 和 `tun0` 先 `removeInterfaceQuota` 再 `setInterfaceQuota` → netd `BandwidthController` 重建 `bw_costly_*` 链并经 `IptablesRestoreController` 向 v4/v6 常驻 worker 各发一份规则 → `iptables-restore`/`ip6tables-restore` CPU 脉冲。**
这是 **ColorOS OEM 统计 + AOSP NetworkPolicy 机制** 的组合，不是 auto_hotspot 模块；可通过系统属性 `softap.notify.freq` 调大轮询周期显著降载（见 §4）。

## 2. 证据链

### 2.1 netd dump：每 3s 一次 remove/set 接口配额 + tether 统计

`dumpsys netd` 的调用日志（19:00–19:01 片段）：

```
19:00:59.712 tetherGetStats() -> {rmnet_data1, rmnet_data4, rmnet_data6 ...} <5.87ms>
19:00:59.719 bandwidthRemoveInterfaceQuota(rmnet_data6) <3.92ms>
19:00:59.723 bandwidthSetInterfaceQuota(rmnet_data6, 317194452779) <3.72ms>
19:00:59.729 bandwidthRemoveInterfaceQuota(tun0) <6.01ms>
19:00:59.735 bandwidthSetInterfaceQuota(tun0, 9223372036854775807) <5.86ms>
19:01:02.728 bandwidthRemoveInterfaceQuota(rmnet_data6) <10.66ms>
19:01:02.738 bandwidthSetInterfaceQuota(rmnet_data6, 317194438455) <9.84ms>
19:01:02.749 bandwidthRemoveInterfaceQuota(tun0) <10.54ms>
19:01:02.760 bandwidthSetInterfaceQuota(tun0, 9223372036854775807) <10.49ms>
```

- 完全按 ~3.02–3.1s 重复；单次 3–17ms，偶发一拍拍两次（两套 remove/set）。
- `rmnet_data6`（SIM1 联通，月限额 500GB 剩余约 317GB）与 `tun0`（VPN，Long.MAX）正是 iptables 中 `bw_costly_rmnet_data6` / `bw_costly_tun0` 对应接口。
- `tetherGetStats()` 是 Oplus netd `TetherController` 的同链路伴随调用（也是 `property_get sys.radio.data.modem_share_flag` 日志的来源）。

### 2.2 netstats：FORCE_UPDATE 每 3s + 4 个 OPEN_SESSION 成簇

`dumpsys netstats`（19:07 片段）：

```
19:07:35.681 Poll(FORCE_UPDATE)
19:07:36.651..36.696 Poll(OPEN_SESSION) x4
19:07:38.747 Poll(FORCE_UPDATE) + .760..784 OPEN_SESSION x4
19:07:41.765 Poll(FORCE_UPDATE) + .803..842 OPEN_SESSION x4
19:07:44.807 Poll(FORCE_UPDATE) + .847..912 OPEN_SESSION x4
```

- 开机累计 poll 计数：`FORCE_UPDATE=16023`、`OPEN_SESSION=78561`、`PERIODIC=53`；12s 差值：`FORCE_UPDATE +4`（精确每 3s）。说明这不是 Android 默认的周期性 stats 轮询，而是外部 `forceUpdate()` 驱动。
- `Stats Observers` 里 NPM 注册的 `DataUsageRequest`（requestId 1/2）是 **`thresholdInBytes=0`**（MOBILE/WIFI 各一条）。

### 2.3 dex 反编译（/system_ext/framework/oplus-wifi-service.jar）

- `OplusTetheringNotification.startTrafficStatisics()`：`mTetheringStatistician.start(...)` 后，把 `mNotifyTask`（`OplusTetheringNotification$1`）`postDelayed(1000ms)`。
- `OplusTetheringNotification$1.run()`：
  - 调 `OplusTetheringStatistician.getTotalTraffic()`；
  - 用 `Formatter.formatFileSize()` 更新通知里的已用流量；
  - 若 `mFreq != 0`，`mHandler.postDelayed(this, mFreq * 1000L)`；
  - 调 `showSoftApTrafficNotification()` 重发通知。
- `OplusTetheringNotification.handleHotspotClientChanged(int)`（由 `OplusSoftApManager$1.onConnectedClientsChanged()` 调用）：
  - 当 `mHotspotClientNums > 0` 且 `mNetworkDataType == 2`（移动数据热点）时，执行
    `mFreq = SystemProperties.getInt("softap.notify.freq", 3)`。
  - **`mFreq` 只在热点客户端数量变化（连上/断开）时读取并缓存**。
- `OplusTetheringStatistician.getTotalTraffic()`：先 `mNetworkStatsManager.forceUpdate()`，再对 slot 0/1 的 subscriberId 各 `querySummary(template, start, now)`，日志即 `get tethering traffic from mobile data, slotIndex: ...`。
- 全 dex 检索：`getTotalTraffic()` 的**唯一调用者**就是 `OplusTetheringNotification$1.run()`。

### 2.4 AOSP 对照：为什么会从“查流量”变成 netd 写 iptables

`frameworks/base/services/core/java/com/android/server/net/NetworkPolicyManagerService.java`（android16-release 抓取对照）：

- `mNetworkStats.registerUsageCallback(MATCH_MOBILE, thresholdBytes = 0, ...)` / `MATCH_WIFI` 同（注册时 threshold 就是 0）。
- `StatsCallback.onThresholdReached()`：

```java
synchronized (mNetworkPoliciesSecondLock) {
    updateNetworkRulesNL();
    updateNetworkEnabledNL();
    updateNotificationsNL();
}
```

  与 logcat 中每 3s 的 `NetworkPolicy: updateNetworkEnabledNL() return` + `updateNotificationsNL not process` 成对日志一致。

- `updateNetworkRulesNL()`：对匹配 `NetworkPolicy` 的计费接口计算 `limitBytes` / `warningBytes`，调用 `setInterfaceQuotasAsync(iface, warningBytes, limitBytes)`；最后对所有 metered 但无 policy 的接口也会 `setInterfaceQuotasAsync(iface, Long.MAX_VALUE, Long.MAX_VALUE)`（**所以关闭流量限额不会消除 remove/set**）。
- `MSG_UPDATE_INTERFACE_QUOTAS` handler：

```java
removeInterfaceLimit(val.iface);          // -> netd bandwidthRemoveInterfaceQuota
setInterfaceLimit(val.iface, val.limit);  // -> netd bandwidthSetInterfaceQuota
```

  即 netd dump 里每拍成对出现的 remove+set；netd `BandwidthController` 内部删除/重建 `bw_costly_<iface>`，通过 `IptablesRestoreController` 以 `iptables-restore --noflush -w -v` 同时下发 v4/v6 → 即 docs/71 观察到的 `rchar` 等长脉冲（实测 1452 / 2659 / 3866 B，v4 == v6）与偶发 `bw_costly_tun0` 链重建。

### 2.5 其他对照结论

- 模块侧：`daemon`/`stabilityd` 暂停 22s 后脉冲照旧（docs/71 §2.3）；`ah-netd`（netwatch）只走模块 `netctl` 的独立 `/system/bin/iptables`，不用 netd worker，也不是 3s 源。
- Astrill VPN（`com.astrill.astrillvpn:remote`，uid 10332 / pid 28040）：约每 5s 发一次 `requestNetwork(LISTEN_FOR_BEST)`，会额外带来 NetworkPolicy/NetworkStats 活动，但**不是 3s 主节拍**；`tun0` 作为 VPN 表现为 metered，使 NPM 额外对 `tun0` 做一轮 remove/set。
- ColorOS 流量提醒 `com.oplus.nas`（pid 5970，`MonthTrafficAlert`）约 1s 打日志并持续 open stats session，但未形成 3s netd 配额重下发节拍。

### 2.6 占用评估（20s ticks 实测，3000 ticks = 100% 单核）

- `netd` 2148：20s +5 ticks（≈0.25% 单核）；开机 19.5h 累计 user 65s + sys 137s ≈ **0.29% 单核均值**。
- `iptables-restore` 29160：20s +15 ticks（≈0.75%）；`ip6tables-restore` 5816：+14 ticks（≈0.70%）。
- 同窗口 `system_server` 4118：+280 ticks（≈14% 单核），且整机内存紧张（used ~14.8G/15.1G、swap ~5.3–6.0G、load 10+）；netd 侧是**每 3s 的短脉冲**，不是整机高载主因（docs/71 中 10–18% 快照是瞬时值）。
- 模块自身 `ah-netd`（pid 964）同窗口 +24 ticks（≈1.2% 单核），属模块侧另一独立观察项，不在 netd 归因内。

## 3. 复现 / 验证命令（只读）

```sh
# 1) netd 配额 remove/set 调用日志（3s 节拍）
dumpsys netd | grep -E 'bandwidth(Remove|Set)InterfaceQuota|tetherGetStats'

# 2) netstats FORCE_UPDATE / OPEN_SESSION 轮询事件
dumpsys netstats | sed -n '/Poll counts per reason:/,/Stats Providers:/p'

# 3) restore worker 字节流脉冲（v4 == v6）
awk '/^rchar/{print $2}' /proc/29160/io   # iptables-restore
awk '/^rchar/{print $2}' /proc/5816/io    # ip6tables-restore

# 4) 当前轮询周期属性（空 = 代码默认 3s）
getprop softap.notify.freq
```

## 4. 能否解决 / 可选方案

- **可调参数：`softap.notify.freq`**
  - 默认未设置 → 代码默认 **3 秒**；调大（如 30 / 60）后热点通知刷新变慢，但 `forceUpdate`/NetworkStats 轮询/NetworkPolicy 重算/`iptables-restore` 会同比降 ~10–20×。
  - 设 `0`：`$1.run()` 不再重排下一次，周期轮询停止（通知已用流量不再刷新，不推荐常态使用）。
- **生效条件**：`mFreq` 在 `handleHotspotClientChanged()` 时读取并缓存，所以仅 `setprop` 不会立刻改变当前运行中的周期；要等**下一次热点客户端连上/断开**或**重启一次热点**（客户端会短暂断连数秒）后才生效。
- **持久化建议**（若需要）：在模块 `service.sh` 顶部（开机、热点客户端连接前）加 `setprop softap.notify.freq 30`；root 下实测 `setprop` 可写（该属性未出现在 `property_contexts` 限制列表中），开机默认生效。
- **本轮实际操作**：排查中曾临时 `setprop softap.notify.freq 30` 验证属性可写（当时 client 未变化，mFreq 仍为 3，脉冲未变）；按用户决定**已恢复为空（默认 3s），未写入模块，未重启热点**。因此本方案是“已定位、未落地”的状态；后续若落地，复测点：`dumpsys netstats` 的 `FORCE_UPDATE` 周期应从 ~3s 变为 30/60s，`dumpsys netd` 的 `bandwidth(Remove|Set)InterfaceQuota` 与两个 worker 的 `rchar` 脉冲应同比例减少。
- **不建议**：`kill netd` / 杀 `iptables-restore` worker（网络/热点/VPN 核心，会被重新拉起）；关闭数据限额（无效果，见 §2.4）；禁用/冻结 `com.oplus.nas` 等系统组件（风险高且未针对本 3s 主链）；改系统分区。
- **模块侧**：本轮未改任何模块代码/配置；docs/71 的“系统侧、非模块”结论保持正确，本文件补齐精确调用链与可调旋钮。

## 5. 残留

- 未做“客户端重连/重启热点 → 30s 生效后”的真机降载对照（需短暂断开热点客户端，用户选择本轮不执行）。
- Astrill 5s `requestNetwork`、`com.oplus.nas` 每秒通知刷新、`com.oplus.metis` 的 5GB DataUsageRequest 等其余系统活动仍在；若把 3s 主链降下来后仍有可感知脉冲，应再按 §3 复测归因。
- `softap.notify.freq` 是 ColorOS 私有属性，系统更新后实现可能变化；文档记录基于本机 `OnePlus PLZ110 / Android 16` 现场反编译与运行状态。

## 6. 2.03 落地（2026-12-21）

- 作为 **WebUI 高级 → 通知 →「降低系统热点通知刷新频率」`SOFTAP_NOTIFY_OPT`（bool，默认开启）** 落地：`1`（默认/缺键）→ `softap.notify.freq=30`；`0/off/false/no` → `3`；见 [docs/73](73-softap-notify-adv-config.md)。
- 开机 `service.sh` 设置（热点/客户端连接前）、`daemon` 的 `netmon_tick` 每轮热更新、`api.sh do_save` 保存后立即 setprop；说明文字明确「需客户端重连/断开或重启热点才生效」（mFreq 缓存）。
- 真机：prop=30 但未触发 mFreq 重读时仍 3s 脉冲；`cmd wifi stop-softap` 重启热点后 3s 脉冲消失，FORCE_UPDATE +3/10s → +1/12s，rchar 脉冲 ~24–30s 一次；详见 73 §3。
