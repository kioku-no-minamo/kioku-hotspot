# 排障手册（实战案例）

> [← 返回 README](../README.md) [← 常见问题 / 隐私 / 兼容性](06-faq.md) [诊断命令速查 →](08-commands.md)

---

# 11. 排障手册（实战踩坑记录）

本节按"现象 → 判断 → 处理"组织，全部来自本机真实故障。

## 11.1 热点：电脑能搜到、但连不上

**现象**：SSID 可见，连接时提示"无法连接到此网络"，手机侧 DHCP 没发地址。

**判断**：看 AP 配置是否与系统设置一致

```bash
dumpsys wifi | awk '/mCurrentSoftApConfiguration/{f=1} f{print; n++} n>7{exit}'
```

| 字段 | 用 `cmd wifi start-softap` 启动 | 用 TetheringManager（设置同路径） |
| :--- | :--- | :--- |
| `SecurityType` | 1（WPA2） | 2（WPA3 过渡，与设置一致） |
| `MaxClient` | 0 | 10（与设置一致） |

**根因**：`cmd wifi start-softap` 只拉起 AP，不走 `TetheringManager`，ColorOS 的私有热点栈 `rkstack` 不会正确配置 DHCP/NAT。`cmd wifi help` 里就写着 "doesn't activate internet tethering"。

**处理**：用 `tether/classes.dex`（`StartTether`）以 uid 1000 调
`TetheringManager.startTethering(int, Executor, StartTetheringCallback)`，
**不传 SoftApConfiguration**，从而沿用系统保存的热点配置。

## 11.2 热点：充到 80% 就断

**现象**：电量到 80% 时热点关闭，几秒后又恢复。

**判断**：

```bash
dumpsys battery | grep -E "status|level|powered"
# status: 4 (Not charging) / Wireless powered: true / level: 80
```

**根因**：开了「自定义充电上限 80%」，到 80% 后系统停止充电，`status` 从 2 变 4。早期版本只认 2/5 → 判为未充电 → 关热点。

**处理**：`status ∈ {3,4}` 但 `AC/USB/Wireless powered = true` 时按"插着电"处理（已在 `check_charging()` 实现）。

## 11.3 热点：反复开关（抖动）

**现象**：热点每隔一两分钟自己断一下又开。

**三种成因与处理**：

| 成因 | 日志特征 | 处理 |
| :--- | :--- | :--- |
| 充电状态瞬时抖动 | `✗ not charging (status=3)` 后又正常 | `CLOSE_CONFIRM=2`：非温度类需连续 2 轮失败才关 |
| 热点开启后 STA 断开、定位失效 | `✗ location unavailable` / `location(cached…)` | `LOC_TTL`(900s) 内沿用；我们维持热点时允许无过期续航 |
| 芯片温度在阈值附近跳 | `✗ die temp avg … > 90℃` | `DIE_WIN=300` + `DIE_AVG_N=10` 滑动平均；温度类仍立即关 |

## 11.4 定位：`dumpsys location` 坐标被打码

**现象**：`Location[gps 39.90****,116.39****]`，`su 0` / `su 1000` 都一样。

**结论**：ColorOS 在 `LocationManagerService.dump()` 里无条件脱敏，**换任何 uid 都拿不到完整坐标**，不要在这条路上试。

**处理**：走 `app_process` + `LocationManager` API（本模块的 `getloc/classes.dex`）。

## 11.5 定位：`getLastKnownLocation()` 恒为 null

**根因**：Android 10 起该接口是 **per-uid 缓存**，新进程自身从未请求过位置 → 永远 null。

**处理**：主动 `requestLocationUpdates`。本模块顺序为 `passive → fused → gps → network`，
`passive` 通常能立即拿到系统里其它应用触发的最近一次定位（约 450ms）。

## 11.6 定位：`invalid package "android" for uid 0`

**根因**：位置服务要求"包名与 uid 匹配"。`app_process` 的包名是 `android`（属 uid 1000），用 root 跑包名校验失败。

**处理**：必须 `su 1000 -c`，且 dex 放在 `/data/local/tmp`（`/data/adb` 是 0700，uid 1000 进不去）。

## 11.7 定位：`Aborted` / `BOOTCLASSPATH must not be empty`

**根因**：`su -c` 环境没有 `BOOTCLASSPATH`，ART 直接 abort。

**处理**：从 `system_server` 的 `/proc/<pid>/environ` 复制（`service.sh` 自动完成）。

## 11.8 定位：坐标"自己变了"几百米

**现象**：昨天圆心附近，今天显示超出 200m，但人没动。

**判断**：给定位工具加了 `provider` 与 `age` 输出：

```bash
su 1000 -c /data/local/tmp/getloc.sh
# 39.90871234,116.39754321,24.247957,gps,3789
#                                          ^^^^ 一小时前的旧 fix
```

**根因**：`lastKnown` 拿到的是旧缓存，而早期代码把它当成"实时"，还用**当前时间**写 `LASTFIX`，让旧数据永远显得新鲜。

**处理**：
1. 收集所有 provider 的 fix，取 **age 最小**的；
2. age > 120s 时主动请求新 fix（gps/fused/network，最多 20s）；
3. `LASTFIX` 写 **fix 自身时间戳**；
4. 日志标注 `位置(实时)` / `位置(缓存(4007s前))` / `位置(最后已知…)`。

## 11.9 定位：飞行模式后热点永久起不来

**死锁链**：

```
飞行模式 → Wi-Fi 射频关闭 → 定位(依赖 Wi-Fi 扫描)返回 NONE
        → 位置条件失败 → 短路，走不到"开热点" → 死锁
```

**处理**：`ensure_wifi_on()` 在"充电+温度通过后、定位判定前"先打开 Wi-Fi；
再加 `LOC_FALLBACK_TTL=1800` 与 `LOC_LAST_RESORT_TTL=43200` 两级兜底。

## 11.10 固定 IP：系统分配的热点网段会变

**实测**：同一设备连续开关热点是 `10.197.228.97/24`，飞行模式重注册后变成 `10.123.207.61/24`。

**结论**：不要依赖"手机在热点里的地址固定"。

**处理**：用别名 `PHONE_ALIAS_IP="192.168.1.1"`，每轮幂等添加；改地址时自动删旧地址与旧路由。

## 11.11 固定 IP：能收 ARP 但一个 ICMP 都不通

**现象**：电脑 `192.168.1.2` 与手机 `192.168.1.1` 同网段，ARP 正常，ping 全丢。

**判断**：

```bash
ip route get 192.168.1.2
# 修复前：192.168.1.2 via 10.111.124.178 dev rmnet_data1   ← 走蜂窝！
# 修复后：192.168.1.2 dev wlan2 table local_network
```

**根因**：Android **不使用 `main` 表**选路，而是按网络分表。`ip addr add` 的别名只进 `main`，
导致手机主动发往该网段的包按默认网络（蜂窝）发走。

**处理**（`apply_alias()` 已自动做）：

```bash
ip addr replace 192.168.1.1/24 dev wlan2
ip route replace 192.168.1.0/24 dev wlan2 table local_network
```

## 11.12 电脑侧：给 DHCP 网卡加静态 IP 会把网卡搞瘫

**踩坑记录**：
- `New-NetIPAddress ... -SkipAsSource $true` → 地址进 `Tentative → Invalid`，随后被丢弃
- `netsh interface ipv4 add address` 报"对象已存在"，并把 **DHCP 关闭**，接口变成无 IPv4

**正确做法**：在 **设置 → 网络和 Internet → WLAN → 该网络 → IP 分配 → 手动** 里改。
该配置**按 Wi-Fi 配置文件（SSID）生效**，换别的网络仍是 DHCP。

**恢复**：

```powershell
netsh interface ipv4 set address name="WLAN" dhcp
netsh interface ipv4 set dns name="WLAN" dhcp
ipconfig /renew "WLAN"
```

## 11.13 电脑侧：ping 通手机，但 SSH 超时

**根因**：Termux 的 sshd 常带一条 `TERMUX_SSHD` 链，末尾 `--dport 8022 -j DROP`，
热点网段不在白名单。

**判断 / 处理**（守护每轮自动补，幂等）：

```bash
iptables -S TERMUX_SSHD
# -A TERMUX_SSHD -s 192.168.1.0/24 -p tcp --dport 8022 -j ACCEPT
# -A TERMUX_SSHD -p tcp --dport 8022 -j DROP
```

## 11.14 电脑侧：ping/HTTPS 正常，只有 DNS 全超时

**现象**：`ping 8.8.8.8` 通、网页能开，但 `nslookup` 任何服务器都超时。

**判断流程**（本次实战）：

| 步骤 | 结果 | 说明 |
| :--- | :--- | :--- |
| 手机侧抓包 `host <电脑IP> and udp port 53` | **0 条** | 包根本没上网卡 |
| 电脑 → 手机 `UDP:9999` | 收到 | UDP 通 |
| 电脑 → 手机 `UDP:53` | 收不到 | 只（或至少）53 被拦 |
| 关闭 Windows 防火墙三个 Profile | 仍失败 | 不是 Windows 防火墙 |
| `tailscale down` + `Find-NetRoute` | 路由走 WLAN，仍失败 | 不是 Tailscale |
| 停 Astrill 服务 / 禁用火绒 NDIS 绑定 | 仍失败 | 不是这两者（且此操作把 UDP 全搞坏，见 11.15） |
| 重启电脑 | 仍失败 | 过滤器持久化 |

**结论**：本机装了多个带 TAP/WFP 的 VPN 客户端（Astrill、ZoogVPN 残留），
其「Kill Switch / DNS 泄漏保护」用 WFP 拦截 IPv4 UDP，且持久化。

**可用解法（DoH 绕过 UDP 53）**：

```powershell
# 管理员
netsh dns add encryption server=223.5.5.5 dohtemplate=https://dns.alidns.com/dns-query autoupgrade=yes udpfallback=no
netsh dns add encryption server=119.29.29.29 dohtemplate=https://doh.pub/dns-query autoupgrade=yes udpfallback=no
netsh dns show encryption server=223.5.5.5

# 验证（nslookup 不走 DoH，必须用下面两个）
ping www.baidu.com
Resolve-DnsName www.baidu.com
```

**根治**：卸载不用的 VPN 客户端（Astrill / ZoogVPN），清掉其 WFP 过滤器。

## 11.15 教训：不要随手 `Disable-NetAdapterBinding`

禁用/启用 LWF（如 `hrndis6`）会重载整个绑定栈，本次直接把 **IPv4 UDP 全废**，
且重启也不恢复。要隔离某个安全软件，优先：

```powershell
Get-Service | Where-Object { $_.DisplayName -match "火绒|Huorong" }   # 先查服务名
Stop-Service -Name "<服务名>" -Force                                 # 只停服务
```

---

## 11.16 固定 IP：电脑上的安全软件报"网关欺骗"

**现象**：电脑（火绒 / 360 / 卡巴）弹「发现网关欺骗，攻击者正在冒充网关」，
`arp -a` 里网关 `192.168.1.1` 的 MAC 和上次不一样。停掉模块就不报了。

**判断**：看 AP 接口的 MAC 是不是每次开热点都在变

```bash
cat /sys/class/net/wlan2/address      # 记下来
su 1000 -c /data/local/tmp/tether.sh stop && sleep 3
sh /data/adb/modules/auto_hotspot/tools/forceap.sh on
cat /sys/class/net/wlan2/address      # 变了 → 就是它
```

再看框架为什么换：

```bash
sh /data/adb/modules/auto_hotspot/tools/apmac.sh status
# SoftAP MacRandomizationSetting : 2  NON_PERSISTENT（每次开热点都换）
```

**根因**：不是被攻击。Android 13+ 的 SoftAP 默认
`MacRandomizationSetting = 2`（NON_PERSISTENT），**每次开热点都会重建
netdev 并掷一枚新的随机 MAC**（连 ifindex 都会变）。而本模块把
`PHONE_ALIAS_IP`（默认 `192.168.1.1`）钉在这张脸上 —— 对客户端来说就是
"网关 IP 的 MAC 变了"，ARP 欺骗检测规则必然会响。电脑用的是静态 IP 时更明显：
它不会重新走 DHCP，缓存里的网关 MAC 一直留着，于是每次开热点都报一次。

**处理**：把随机化改成"持久"（`1`），框架下次开热点就会用
`PersistentRandomizedMacAddress` 那个固定值。

```bash
sh /data/adb/modules/auto_hotspot/tools/apmac.sh on     # 改配置，需重启生效
sh /data/adb/modules/auto_hotspot/tools/apmac.sh off    # 改回系统默认
sh /data/adb/modules/auto_hotspot/tools/apmac.sh status # 看当前状态
```

这个开关对应 `config.conf` 的 `PHONE_AP_MAC_STABLE`（默认 `1`）。模块由
`post-fs-data.sh` 在开机早期改配置，因为 Wi-Fi 服务只在启动时读一次这个文件。

**为什么不直接 `ip link set dev wlan2 address`**：这台 OnePlus 的 QTI 驱动直接
拒绝（`RTNETLINK answers: Unknown error 524`），而且热点关闭时 `wlan2` 根本不存在，
没有可改的窗口。daemon 里仍保留 `ap_pin_mac()` 作为运行时兜底（驱动允许改的机型
会走这条），但主路径是改配置。

**PC 端如果还想兜一层**：火绒 → 防护中心 → 网络防护 → ARP 欺骗防护，
把这张网卡或这个网关加入信任；或者干脆用 DHCP 而不是静态 IP。

---

## 11.17 定位：Locate now 反复失败（室内无卫星 + 1.72 的早退 bug）

**现象**：点「Locate now」→ `Location failed`；状态页 last fix 停在 15 小时前；daemon 日志
`✗ location unavailable: empty, and no cached fix within 1800s`。

**排查**：

- `su 1000 -c /data/local/tmp/getloc.sh` 约 21 秒返回 `NONE`；
- `dumpsys location` 里 `SV count: 0`（一颗卫星都看不到）、`Number of location reports` 不增长
  → GPS 引擎被拉起来了，但没有信号（室内）；
- 那时 network / fused 定位也没有回调。

**两个原因**：

1. **环境**：室内无卫星；network/fused 也没给 fix。离窗 / 室外才拿得到。
2. **代码 bug（1.72 引入）**：没有 12h 内缓存时先走 21 秒的 `requestFresh`，然后 `out("NONE")`
   ——而 `out()` 会 `Runtime.halt(0)` 直接退出，它后面那段更长的等待循环
   （passive 6s + fused 12s + gps 15s + network 10s）成了**死代码**。
   冷启动 TTFF 均值 17s、标准差 35s，室内更久 → 21 秒常常不够。

**修复**：

- 删掉提前的 `out("NONE")`，让流程走完整个等待循环（最长约 65 秒）；重编 `getloc/classes.dex`；
- WebUI 的 `loc` 调用超时从 exec 默认 15s 提到 120s（`ksu.js` 的 `run(cmd, onData, timeoutMs)`）；
- 实测：等待循环跑满 65 秒仍是 `NONE` —— 因为 `SV count: 0`，这是环境，不是代码。

**怎么判**：`dumpsys location | grep -E "SV count|mStarted"`，或 logcat 里的
`GnssLocationProvider: SV count`。`SV count: 0` 就是没有卫星。

## 11.18 开热点后 DNS 代理被误判「空转」重启（启动宽限期）

**现象**：每次热点开启后几秒，日志出现

```
[net] dns proxy spinning (101 ticks/1s), restarting
[net] dns proxy stopped
[net] dns proxy started …
```

dnsmasq 重启要几秒 → 每开一次热点丢 3~5 秒 DNS（2026-12-15 当天 5/5 次）。

**原因**：`tools/netmon.sh` 的 `dns_watchdog` 每轮采样 `/proc/<pid>/stat` 的 utime+stime，
1 秒 >50 tick 就判空转重启。但 dnsmasq 一启动要解析 200+ 条 `--server=/域名/223.5.5.5` 规则，
正好撞上客户端重连的查询风暴，第一秒 CPU 能到 100+ tick → 5/5 次误判。
`dns_start` 里紧跟 `dns_spawn` 的 `dns_spinning` 检查同样危险。

**修复**（`tools/netmon.sh`）：

- `dns_spawn` 写 `$DIR/dns.start`（`date +%s`）；
- 新增 `dns_in_grace()`：距启动 <15 秒的宽限期；
- `dns_watchdog` 宽限期内直接跳过；`dns_start` 里的 `dns_spinning` 也只在宽限期外跑；
- 采样窗口 1s → 2s，阈值 50 → 120 tick（≈60 tick/s），正常尖峰更不容易误判。

**怎么判**：`dns.start` 文件存在；启动后日志里不再有 `dns proxy spinning`。

## 11.19 热点每 ~10 分钟被系统关掉（Android 16：SoftApConfiguration.autoShutdownEnabled）

**现象**：`[netwatch] interface wlan2 gone; withdrew 20450 alone` 每 ~9m53s 一次；
`settings get global soft_ap_timeout_enabled` 已是 0（1.51 的修法）也没用。
`dumpsys wifi` 里 SoftApManager 显示 `mTimeoutEnabled: true`、
`mCurrentSoftApInfoMap {wlan2=SoftApInfo{... mIdleShutdownTimeoutMillis= 600000}}`。

**原因**：Android 16 起 `SoftApManager.mTimeoutEnabled` 来自
`SoftApConfiguration.isAutoShutdownEnabled()`（默认 true），不是 global setting
`soft_ap_timeout_enabled`（已废弃）。持久化在
`/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml`：
`<boolean name="AutoShutdownEnabled" value="true" />`。
系统在「没有客户端连接 10 分钟」后关热点（SoftApManager 的
`CMD_NO_ASSOCIATED_STATIONS_TIMEOUT`；alarm 名 "Soft AP Send Message Timeout"，之前抓到的
那条 alarm 就是它）。

**修复**：

- 新增 `src/setsoftap/SetSoftAp.java` → `setsoftap/classes.dex`（app_process，su 1000）：
  反射 `WifiManager.getSoftApConfiguration()` →
  `new SoftApConfiguration.Builder(cfg).setAutoShutdownEnabled(false).build()` →
  `setSoftApConfiguration(...)`（都是 `@SystemApi`，SDK stub 里没有，全反射）。
  用法 `SetSoftAp get|off|on`，输出 `OK autoShutdownEnabled=false`；
- `service.sh` 部署 `/data/local/tmp/setsoftap.dex` + `setsoftap.sh`；
- `daemon.sh softap_no_idle_off()`：旧的 global setting 照旧设 0，然后看
  `WifiConfigStoreSoftAp.xml`——仍是 `AutoShutdownEnabled" value="true"` 就
  `su 1000 -c /data/local/tmp/setsoftap.sh off`，成功打日志
  `· SoftAP auto-shutdown disabled (SoftApConfiguration.autoShutdownEnabled=false)`；
- `uninstall.sh`：如果模块改过（marker `/data/local/tmp/auto_hotspot.softapcfg.changed`）
  就 `setsoftap.sh on` 恢复。

**实测**：`SetSoftAp off` → `SET result=true`、`dumpsys wifi` 的 `mTimeoutEnabled: false`、
`mIdleShutdownTimeoutMillis= 0`；XML 几秒后写盘为 `false`；daemon 重启后自己再改一次并打日志。

## 11.20 电脑「能连热点但没网络」：VPN 规则每 30 秒重下发（lans 顺序 / VIP 的 /32）

**现象**：PC 连着热点/USB 共享，但网页打不开、连接频繁断。日志里每 ~30 秒：

```
[vpn] · re-applying (tun0 table tun0 #1138, reason: lans changed)
[vpn] ✓ sharing: wlan2 rndis0 → tun0 …
```

**原因**（两条，都是 lans 的比较出问题）：

1. `vs_apply()` 写进 STATE 的 `lans_all` 是按接口遍历顺序拼的；`vs_ensure()` 拿来比较的
   `newlans` 是 `sort -u` 之后的。单接口 wlan2 时两者碰巧一样；21:50 USB 共享 rndis0
   上线后变成两个接口，顺序不同 → 永远 "lans changed" → 每轮（30s）`vs_remove` + `vs_apply`
   一次，把 ip rule / iptables / NAT 全部拆了重建 → 客户端连接每次都被打断（“能连没网络”）。
2. `vs_lans()` 把 `ip -4 addr` 的地址按 /24 归零算网段；vipmap 会临时给 wlan2 加/删
   `192.168.1.2/32` 的 VIP 地址 → 变成 `192.168.1.0/32` 混进 lans → VIP 一增删就
   “lans changed” → 又一次全量重下发。

**修复**（vpnshare.sh）：

- `vs_apply()` 的 `lans_all` 做与 `newlans` 相同的规范化：
  `printf '%s\n' $lans_all | sort -u | tr '\n' ' ' | sed 's/ *$//'`；
- `vs_lans()` 跳过 `/32` 主机地址（VIP 地址不参与 LAN 列表）。

**验证**：部署后 state lans = `10.216.160.0/24 10.46.198.0/24 192.168.1.0/24`，
22:00:35 之后 0 次 re-apply（此前每 30s 一次）；PC ping / DNS A 记录 / HTTP 200 恢复。

**教训**：状态快照的字符串比较必须用**规范形式**（排序+去重+固定分隔）；
看到日志里 `re-applying` 一直出现（同一种 reason），就是比较逻辑回归的信号。

## 11.21 热点重启后「无 Internet」：VIP 的 /32 被 alias_conflict 当成网段冲突

**现象**：2026-12-15 23:02–23:08，Wi-Fi / USB 连上热点但「无 Internet」。日志里
`dns proxy started (... ap wlan2/10.216.160.146)`（不是 192.168.1.1），
`✓ added fixed address 192.168.1.1 to wlan2` 直到 23:08:29 才出现；
`alias 192.168.1.1 skipped` 只在 22:32:56 打过一次。

**原因**：vipmap 现在会在解析到的共享接口（当时是 rndis0）上加 VIP `192.168.1.2/32`；
`alias_conflict()` 把「其它接口有 192.168.1.x 地址」当冲突 → 之后只要热点重启
（强制模式 off 会 stop_ap→守护再开），`apply_alias` 就一直被误判跳过，
192.168.1.1 不回来 → 客户端 DNS（指向 192.168.1.1）全挂；VIP 撤掉后立即恢复。

**修复**：`alias_conflict()` 忽略 /32 主机地址（daemon.sh 与 tools/forceap.sh 两处）。
**验证**：给 rndis0 临时加 192.168.1.2/32 再调 alias_conflict wlan2 → rc=1（无冲突）。

## 11.22 2026-12-16 10:04 VPN 短暂断开 → 33 秒无网（tunshare 「VIF 不在」分支没 pause）

**现象**：10:04:04 `vpn_absent（no tun0）` → 10:04:37 tunshare 才 paused → 10:04:48 active → 10:05:23 第一条新连接。
断网约 1 分钟；期间 VPN 的 tun0 消失（Astrill 重连，时间上紧跟 10:03:56 rndis0 出现）。

**原因**：`tunshare.sh` 的 `path_gate` 在「VIF 不存在」分支里 `set_failopen` 后 `return 0`
（注释写「默认：VPN 不在时客户端照旧走蜂窝」）→ 主循环继续 `apply_rules`，20450 还在，
客户端仍被送进 sb0 → sing-box → 已不存在的隧道；要等到健康文件变成 absent 走 `*)`
分支才 paused。这条「照旧走蜂窝」的假设没验证过，实际就是黑网。

**修复**：VIF 缺失分支不再 return 0：`PAUSE_WHY=...; return 1` → pause → 撤 20450 →
客户端掉到 20500 直连蜂窝；VPN 回来再恢复。SB_REQUIRE_VPN=1 的行为不变。

**演练（2026-12-16 10:12–10:16）**：
- 第一次 `ip link set tun0 down`：2 秒内 paused、20450=0、fail-open marker → PC 在窗口内
  ping ✓ / DNS ✓ / HTTP 200。Astrill 自建 tun1（table 1162）→ 10:13:06 sharing active。
- 第二次 `ip link set tun1 down`：连续 45 次 PC ping **全 True，0 失败**；1 秒内 paused。
- 注：第二次演练后 Astrill 没自愈（tun1 变 DOWN、table tun1 被清空）→
  `ip route add default dev tun1 table tun1` 补回后 health 回 up、10:15:59 sharing active。
  （演练手段本身会让 VPN 状态表被清，属预期副作用。）

## 11.23 2026-12-16 19:33 path_gate 的「health 文件过期」回退不再默认放行

`path_gate` 在 vpn.health 文件缺失/过期（>10s）时原来是 `return 0`（注释「stabilityd 尚未写
健康文件：退回只检查路由，避免启动竞态误暂停」）。开机时 stabilityd 还没写第一份健康、
或它卡住时，这等于把客户端放行到「可能没通的隧道」——2026-12-16 18:58 截图的无 Internet
与 18:53 重启后 health 抖动同源。

改成：health 缺失/过期 → `set_failopen` + `PAUSE_WHY="VPN 健康文件缺失或过期..."` + `return 1`
→ 撤 20450 → 客户端走 20500 直连兜底；等 health 新鲜且 up 再恢复。

**演练**：`kill -STOP $(cat stabilityd.pid)` 冻结 stabilityd →
- 11 秒后（health ts 过期）tunshare 打「健康文件缺失或过期」→ 20450=0；PC ping/DNS/HTTP ✓
- `kill -CONT` → 12 秒后 VPN/DNS recovered → sharing active（20450=2）→ PC ✓

**另发现（同日 19:29）**：18:52 重启后模块里 12 个被改过的 .sh（daemon.sh / vpnshare.sh /
tools/* 等）全部变回 2026-12-14 16:37 的安装版（无 poll_sleep / wait_hotspot / vs_lans
/32 skip / vs_lans_norm …）→ 老版 `vs_lans` 把 192.168.1.2/32 又算进 LAN →
日志每 30 秒 `re-applying (reason: lans changed)` 一次（反复拆装规则 → 断流）。
已从 repo 重新 tar 部署 12 个文件 + 新 restart.sh 重启；smoke 83 ✓；19:29 后 churn 归零。
教训：重启/重装后要校验模块文件 md5 与 repo 一致。

## 11.24 2026-12-16 21:17–21:28 DNS 10 分钟不应答 → stabilityd 加 DNS 主动探针

**现象**：`state=up`、隧道通（ping IP ✓），但 PC 的 nslookup（→192.168.1.1）超时 10 分钟；
21:28:30 netmon dnsmasq 重启后才恢复。旧检查全瞎：`dns5353_alive` 只看 pid+listen；
隧道探针 curl 走系统解析器；5354 备用 DNS 只在 fail-open（need_dns）时才切。

**新增 stabilityd DNS 探针**：
- 每 5s：`dig @192.168.1.1 -p 5353 github.com +time=1 +tries=1 +short`（Termux 的 dig，root 可直接执行）；
- 判定：dig exit=0 **且** 输出严格是 IP 行（坑：dig 的 `communications error to
  192.168.1.1#5353: timed out` 打在 **stdout**，之前的 `*[0-9].[0-9]*` 会把它当成功 →
  探针永远成功、从不触发 —— 演练抓到的）；
- 失败 ×2 → 日志 + `netmon dns off/on` 重启 dnsmasq；
- 失败 ≥4 → `DNS_PROBE_HINT=1` → `need_dns=1` → `top_dns_on` → 客户端 DNS DNAT 到
  `192.168.1.1:5354`（蜂窝 DNS，不依赖 VPN）；
- 成功 → 清 hint/失败计数、切回 5353；每 60s 一条 `DNS probe ok` 心跳。

**演练**：`kill -STOP $(cat ah_net/dns.pid)`（进程在 + 端口 listen，但不应答）→
21:39:54 `DNS probe failed x2 → restart netmon dnsmasq` → 21:40:04 `still failing →
client DNS to fallback 5354`（ahs-dns-fb DNAT 2 条）→ PC DNS 正常（20.6.7.17）→
CONT → 21:40:24 `5353 answers again (after 7 fails, hint=1)` → 清 hint。

**遗留**：netmon 的 `dns off` 对 SIGSTOP 的 dnsmasq 杀不动（`dns_stop` 等 ~9s 才回）；
`dns5353_dedupe` 在重启竞态里曾保留被冻的 6508、杀掉新实例（21:37:01）。本次靠 5354
fallback 兜住 PC 的 DNS；这两点待修。

## 11.25 2026-12-16 22:56 两条 100% CPU 空转：tr 读死 /proc 的 cmdline、系统 dns_tether dnsmasq

**现象**：PID 17139 `tr '\0' ' ' < /proc/23114/cmdline` R 态烧 3h24m；PID 22189 系统 dnsmasq（dns_tether）烧 3h54m。
链：`sh -c`(15237, 我的 19:28 ssh 命令，ssh 断后留在设备上) → restart.sh → stabilityd-guard.sh stop
→ 遍历 `/proc/[0-9]*` 时目标日志 23114 消失 → tr 读 /proc 出错后死循环，整条重启链卡住。

**修**：全仓 42 处 `tr '\0' ' ' < /proc/.../cmdline` → `cat ... | tr '\0' ' '`（18 个文件），
第 43 处嵌套形式另改。cat 遇错退出，不再空转。已部署。

**处置**：kill 掉僵链 17139/15863/15648/15237；kill -9 系统 dns_tether dnsmasq 22189。
netd 的 tether DNS 随之失效（dhcpdns: `ndc tether dns set failed: 400`）；重启 tethering
（tether.sh stop/start）后系统 dns_tether 重新拉起（dnsmasq 恢复 3 实例），state=up。

**另**：清理 `/data/local/tmp/g*.sh` 的 glob 误删了 `getloc_env.sh` / `getloc.sh` / `getbeacon.sh`
（service.sh 开机生成）→ 按 service.sh 的生成块重建（用 system_server environ 的 BOOTCLASSPATH）。
以后清理只按明确文件名，不用 g*.sh。