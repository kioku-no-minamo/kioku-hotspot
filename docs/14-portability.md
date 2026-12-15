# 跨 ROM / 跨设备兼容性

> [← 返回 README](../README.md) [← 版本控制与提交历史](13-git-history.md) [客户端管控 / 端口转发 / 统计 / 备份 →](15-advanced.md)

---

## 结论

核心能力（条件判定、自动开关热点、固定地址 `192.168.1.1`、SSH 放行）**依赖的是 AOSP 标准接口，不是某个 ROM 的定制**。但有两个硬前提：

| 前提 | 说明 | 缺失时 |
| :--- | :--- | :--- |
| Root 方案支持 `su <uid> -c` | KernelSU / APatch ✅，Magisk ❌ | 定位与 TetheringManager 启停不可用（会打一行 ⚠ 提示） |
| Android 13+ | `cmd wifi start-softap` 是 Android 13 才加入 | 回退路径失效，热点无法开启 |

有意思的是：**AOSP 上反而比 ColorOS 更省事**。本项目踩的坑（`rkstack` 私有热点栈、`cmd wifi` 不激活 tethering）都是 OEM 定制引入的，AOSP 的 `TetheringManager` 行为更规范。

## 能力探测（本版新增，能力齐全时完全走原路径）

| 探测 | 实现 | 缓存位置 |
| :--- | :--- | :--- |
| `su <uid>` 可用性 | 启动时执行一次 `su 1000 -c true` | 进程内变量 `AH_UID_SU` |
| `cmd wifi` 子命令 | 首次需要时执行 `cmd wifi help` 并缓存 | `/data/local/tmp/auto_hotspot.caps` |

两种情况下的降级都是**可观测**的：日志会明确写出原因，不会静默失败。

## 依赖分层

### 第 1 层：root 管理器（决定能否启动）

```bash
daemon.sh  uid_su_ok → su 1000 -c ...   # 定位、TetheringManager 启停
```

| 方案 | 结果 |
| :--- | :--- |
| KernelSU / KernelSU Next / APatch | ✅ |
| Magisk | ❌ 不支持 uid 参数 → 定位与热点启停不可用 |

### 第 2 层：AOSP 标准接口

| 依赖 | 说明 |
| :--- | :--- |
| `TetheringManager.startTethering(int, Executor, Callback)` | 反射遍历 `getMethods()` 找 3 参版本，签名变化可自适应 |
| `ip route ... table local_network` | Android 10+ 均有 |
| `dumpsys battery` 的 `AC/USB/Wireless powered` | 标准字段 |
| `dumpsys thermalservice` 的 `Current temperatures from HAL` | 标准小节，条目名随设备变化（见第 3 层） |
| `cmd wifi` 系列 | Android 13+；`force-softap-channel` 缺失时自动放弃固定信道 |
| `TERMUX_SSHD` 链 | 仅当存在才补规则，不存在时静默跳过 |

### 第 3 层：设备特征值（换机型需标定）

| 项 | 当前实现 | 换机型可能要改 |
| :--- | :--- | :--- |
| 机身温度 | `mName=skin` → `shell_skin` → **`mType=3`（TYPE_SKIN）取最大** | 大部分设备无需改 |
| SoC 温度 | 白名单 `cpu*/cpullc*/qmx*/gpu*/nsp*`，另加 `mtkts*/tsens*/soc_thermal*/ap_thermal*/exynos*/big*/little*/mid*/cluster*/npu*/s5e*` | MTK / Exynos 通常已覆盖 |
| 温度阈值 | 电池 45 / 机身 55 / 芯片 90（瞬时 95） | **必须按实测重标** |
| 信道 | `HOTSPOT_CHANNEL_FREQ=5745` 强制 ch149 | CN 区部分机型禁用 149~165，建议留空走 ACS |

> 温度白名单为什么不用 `soc*`？因为本机存在名为 `socd` 的热区，`soc*` 会把它算进 SoC 峰值，改变本机行为。所以新增项都写成更具体的名字（`soc_thermal*`、`soc-thermal*`）。

## 兼容性矩阵（经验判断）

| 环境 | 核心功能 | 温度判定 | WebUI / 桌面图标 |
| :--- | :--- | :--- | :--- |
| 纯 AOSP / Pixel（13+）+ KernelSU | ✅ | ⚠️ 看实际温度源 | ✅ |
| LineageOS 20/21 + KernelSU | ✅ | ⚠️ | ✅ |
| ColorOS / OxygenOS 14+（本机） | ✅ 已验证 | ✅ 已标定 | ✅ |
| HyperOS / MIUI 14+ | ⚠️ 大概率可用 | ⚠️ 需标定 | ✅ |
| OneUI 6+ | ⚠️ 可能可用 | ⚠️ 需标定 | ✅ |
| MTK 机型 | ⚠️ | ⚠️ 白名单已覆盖，仍需看实测 | ✅ |
| 任意 ROM + Magisk | ❌ | — | ❌ |

## 换到新设备的最小验证（5 条）

```bash
su 1000 -c id                                              # ① root 支持 uid 切换？
su -c 'cmd wifi help | grep -c start-softap'                # ② ≥ Android 13？
su -c 'dumpsys thermalservice | grep -m2 "mName=skin"'      # ③ 温度源叫什么
ip -4 addr show | grep -E 'wlan|ap'                         # ④ AP 接口名
su -c 'sh /data/adb/modules/auto_hotspot/tools/forceap.sh on'   # ⑤ 手动开一次
```

前 4 条正常、第 5 条能开热点 → 基本可跑；再用 `ah status` 看实际温度读数，据此调整 `MAX_BATTERY_TEMP_C` / `MAX_SKIN_TEMP_C` / `MAX_DIE_TEMP_C`。

## 手工软 AP 兜底（system_server 失效时）

framework 的两条开热点路径（`TetheringManager`、`cmd wifi start-softap`）最终都落在 `system_server` 里。`system_server` 挂掉时它们同时失效，但热点"活着"其实不需要它 —— `hostapd`、`dnsmasq`、内核转发都是独立进程，缺的只是"开"这个动作。

`tools/diy.sh`（`ah diy status|on|off`）用系统自带二进制补上这个动作：`iw` 建 `ap0` + `/vendor/bin/hw/hostapd` + 系统 `dnsmasq` + `iptables` 转发/NAT，零外部依赖。

- 接口刻意命名 `ap0`：`daemon.sh` / `clients.sh` / `portal.sh` 的 `ap_iface()` 匹配 `ap[0-9]+` 且要求 `state UP`，因此守护会认为热点已在跑、不再拉第二套，白名单、受限提示页、固定别名全部自动适用，`daemon.sh` 一行未改；
- 与框架热点互斥：框架 AP 在跑时 `on` 直接拒绝（两个 AP 会抢 `192.168.1.1` 别名和客户端列表），`--force` 为测试模式；
- 清理按特征而非按记忆：`off` 用 `while iptables -C ...; do -D; done` 逐条拆除，被 `kill -9` 打断或状态文件丢失也能自愈；
- **纯手动**：不参与温度/电量/位置判定，不设开机自启，不下发 IPv6（客户端仅 v4）。

已知限制：`--force` 测试模式下 `dnsmasq` 可能绑不上 `udp/67`（framework tethering 的 DHCP 仍占用该端口）；依赖 KernelSU/APatch 的 `su` 域为 permissive（实测 `avc denied { ioctl }` 但放行），策略收紧后 `hostapd` 可能起不来。

## 已知不可移植项

| 功能 | 依赖 | 说明 |
| :--- | :--- | :--- |
| `ah ui`（WebUI / 桌面图标） | KernelSU Next / 官方 KernelSU / APatch 的 `WebUIActivity` | 三者都没有时给出提示；核心功能不受影响 |
| 模块卡片多语言描述 | KernelSU 的 `override.description` | 无此特性时描述保持英文 |
| `ah vpn *` | `ip rule` / `iptables` + tun 接口探测 | AOSP 通用；不同 VPN 的表名可用 `VPN_SHARE_IFACE` 指定 |

## 兼容性探测（compat_init，2026-12-15）

daemon 每次启动都会读一遍环境并打印一行（`grep compat /data/local/tmp/auto_hotspot.log`）：

```
compat: Android 16 (API 36) · OnePlus PLZ110 · su-uid=ok cmd-wifi=ok iw=ok · thermal=skin,die,batt
```

同一份数据写到 `/data/local/tmp/auto_hotspot.compat`（`sdk= rel= brand= model= su_uid= cmd_wifi= iw= thermal=`）。
**本机（OnePlus 15T / Android 16）所有探测项都通过 → 判定路径与以前完全一样**，只多这一行日志。

缺哪项就打一行 `⚠ ...` 并走对应的降级分支（不静默失败）：

| 缺失 / 场景 | ⚠ 日志（daemon） | 降级行为 |
| :--- | :--- | :--- |
| `su <uid> -c` 不可用（Magisk 等） | `this root solution lacks su <uid> -c …` | 定位 / TetheringManager 启停不可用；热点走 `cmd wifi start-softap` 兜底 |
| `cmd wifi` 没有 `start-softap`（API < 33） | `cmd wifi (start-softap) unavailable on this ROM …` / `Android API n < 33 …` | 只有 TetheringManager 一条路 |
| `cmd wifi force-softap-channel` 缺失 | `cmd wifi … lacks force-softap-channel` | 放弃强制信道，走 ACS |
| 没有 `iw` | `iw unavailable: client list and signal info will be empty` | 客户端列表/信号为空 |
| 温度阈值开着但温度源读不到 | `⚠ battery/skin temperature source missing — MAX_…_TEMP_C cannot be enforced` / `SoC thermal zone not found …` | 该项不判定（明确写出，不是静默通过） |
| Android 16 找不到 `WifiConfigStoreSoftAp.xml` | `⚠ SoftAP auto-shutdown: WifiConfigStoreSoftAp.xml not found …` | 无法关 autoShutdownEnabled，10 分钟超时可能还在 |
| `setsoftap` helper 缺失 / 失败 | `⚠ SoftAP auto-shutdown: setsoftap helper missing …` / `setsoftap failed — …` | 同上（打日志，不再无声无息） |
| 蓝牙适配器 / BLE 扫描器拿不到 | daemon: `✗ beacon scanner unavailable: ERR:NoAdapter (…)` 等 | 信标这一轮不算，回落到围栏 |
| 老 Android 没有 `BluetoothFrameworkInitializer` | GetBeacon 自动回退 `BluetoothAdapter.getDefaultAdapter()` | 同上（能用就扫） |

兼容性相关的实现点：

- `ap_iface()` / `usb_ifaces()` 按名字模式找接口（`wlanN` / `apN` / `softapN` / `swlanN` / `ap_br_*` …），不硬编码接口名；
- SoftAP auto-shutdown：优先旧的 `settings … soft_ap_timeout_enabled 0`；Android 16 再查
  `softap_xml_path()`（`/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml`、
  `/data/misc/wifi/WifiConfigStoreSoftAp.xml` 两个候选），`AutoShutdownEnabled="true"` 时调
  `setsoftap.sh off`（重试失败会 ⚠ 一次）；
- 温度：`read_skin` 有 name → `mType=3` 兜底，`soc_max_temp` 有白名单 → 全热区兜底，缺源时 ⚠；
- 所有温控/超时开关「留空或 0 = 不限制」的老约定不变。
