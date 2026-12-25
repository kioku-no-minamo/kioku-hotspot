# 配置与判定逻辑

> [← 返回 README](../README.md) [← 工作原理与目录结构](01-architecture.md) [日常操作 →](03-operations.md)

---

## 3. 配置说明（config.conf）

| 键 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `MIN_BATTERY_LEVEL` | `50` | 处于充电状态且电量 **大于** 此值（%）即视为满足；`0` / 留空 = 不看电量 |
| `MAX_BATTERY_TEMP_C` | `45` | 电池温度上限（℃）；`0` / 留空 = 不查 |
| `MAX_SKIN_TEMP_C` | `55` | 机身温度上限（℃，取 thermalservice **HAL 实时** 的 `skin`；系统第一档热限是 60℃）；`0` / 留空 = 不查 |
| `MAX_DIE_TEMP_C` | `90` | 芯片 die 温度上限（℃），对**滑动平均**判定；`0` / 留空 = 不查 |
| `DIE_WIN` | `300` | 芯片温度滑动窗口（秒），只统计窗口内样本 |
| `DIE_AVG_N` | `10` | 滑动窗口最多保留的样本数（30s×10 ≈ 5 分钟） |
| `DIE_HARD_C` | `95` | 芯片**瞬时**硬上限，超过立即关闭，不等平均；`0` / 留空 = 不查 |
| `GEO_CENTER_LAT` | — | 地理围栏圆心纬度 |
| `GEO_CENTER_LON` | — | 地理围栏圆心经度 |
| `GEO_RADIUS_M` | `200` | 地理围栏半径（米）；`0` / 留空 = 不做位置限制（连定位都不取） |
| `LOC_TTL` | `900` | 热点开启后沿用最近一次定位的秒数（防坐标漂移抖动） |
| `LOC_FRESH_MAX` | `600` | 新鲜定位的最大年龄（秒）；超过仍可用但标为 cached |
| `LOC_FALLBACK_TTL` | `1800` | 定位完全取不到时，允许沿用最后已知坐标的秒数（防止热点永久起不来） |
| `LOC_LAST_RESORT_TTL` | `0` | 比 fallback 更宽的“最后已知坐标”兜底；0 = 关闭 |
| `BEACON_ENABLE` | `0` | BLE 信标分支开关：1 = 与地理围栏 OR（互不依赖） |
| `BEACON_MAC` | 空 | 信标 MAC，逗号分隔；大小写不敏感；必须是固定地址 |
| `BEACON_MFR` | 空 | 按厂商数据匹配：`公司ID` 或 `公司ID:数据hex前缀`（如 `FFFE` / `FFFE:48656c6c6f`），逗号分隔；与 `BEACON_MAC` 任一命中即可 |
| `BEACON_RSSI` | `-75` | RSSI 门限（dBm）：低于它不算命中 |
| `BEACON_TIMEOUT` | `90` | 扫到后多少秒内算「在」（宽限期） |
| `BEACON_SCAN` | `4` | 需要扫时扫多少秒 |
| `HOTSPOT_SSID` | — | 热点名称（**仅回退路径使用**，正常走系统保存的配置） |
| `HOTSPOT_SECURITY` | `wpa2` | `open` / `wpa2` / `wpa3` / `wpa3_transition` / `owe` / `owe_transition` |
| `HOTSPOT_PASSWORD` | — | 热点密码（**仅回退路径使用**）；留空 = 无密码，此时 `HOTSPOT_SECURITY` 应为 `open` |
| `HOTSPOT_BAND` | `5` | 仅回退路径使用；正常路径的频段由系统保存配置决定 |
| `HOTSPOT_CHANNEL_FREQ` | 空 | 强制 SoftAP 信道频率（MHz）；空 = 不强制 |
| `HOTSPOT_CHANNEL_WIDTH` | 空 | 强制信道宽度（枚举 20/40/80/160）；空 = 由系统决定 |
| `PHONE_ALIAS_IP` | 空（脚本缺省按 `192.168.1.1`） | 热点开启后加到 AP 接口的固定地址（留空时脚本仍按 `192.168.1.1`；改地址会自动移除旧别名） |
| `PHONE_ALIAS_PREFIX` | `24` | 上面的前缀长度 |
| `PHONE_AP_MAC_STABLE` | `1` | 固定热点 AP 的 MAC（详见 [11.16](07-troubleshooting.md)）；`0` = 交给系统每次随机 |
| `PHONE_AP_MAC` | 空 | 手动指定 AP 的 MAC；留空 = 用系统记住的持久随机 MAC |
| `CLOSE_CONFIRM` | `2` | 非温度类条件连续失败几轮才关闭热点（防抖动误关） |
| `POLL_INTERVAL` | `30` | 轮询间隔（秒） |
| `FORCE_DURATION_PICKER` | `0` | `1` = 状态页开启强制模式先弹窗选自动关闭时长（手动 / 1h / 3h / 自定义小时；可勾选不再询问永久关闭）；`0` = 旧行为（无限期） |
| `FORCE_SCHEDULE_ENABLE` | `0` | `1` = 按 `FORCE_SCHEDULE_RANGES` 的本地时段自动开启强制模式 |
| `FORCE_SCHEDULE_RANGES` | 空 | 自动强制时段：`HH:MM-HH:MM`，多个逗号分隔；支持跨午夜（`22:00-02:00`）、`00:00-24:00`；留空=不自动开启（见 [80](80-force-mode-schedule-auto-off-notify.md)） |
| `LOG_MAX_KB` | `512` | 日志超过这个大小就轮转（只看字节数；底线 64 KB）。按行数/日期都不可靠——踩过开机时钟错乱把几个月前的行留在文件里的坑 |
| `LOG_KEEP_LINES` | `400` | 轮转后保留末尾多少行（底线 50） |
| `CONN_LOG` | `1` | 是否采集「最近的连接」（Clash API，只在中转运行时拉取）；`0` = 关闭，WebUI 的连接页也就没有数据 |
| `CONN_LOG_INTERVAL` | `3` | 连接采集间隔（秒） |
| `CONN_KEEP` | `300` | 保留最近多少条连接（环形库，超出丢最旧） |
| `HOTSPOT_NO_IDLE_OFF` | `1` | 关掉 Android SoftAP 的 10 分钟空闲超时（热点被系统关掉会连带断 USB 共享）；`0` = 保留系统省电行为 |
| `AIRPLANE_GUARD` | `1` | 飞行模式守护：飞行模式打开时接管，**优先级高于强制模式** |
| `AIRPLANE_OFF_HOTSPOT` | `1` | 飞行模式下关闭热点（`0` = 只关射频，保留热点） |
| `AIRPLANE_OFF_WIFI` | `1` | 飞行模式下关闭 Wi-Fi 射频 |
| `AIRPLANE_OFF_BT` | `1` | 飞行模式下关闭蓝牙 |
| `AIRPLANE_OFF_DATA` | `1` | 飞行模式下关闭移动数据 |
| `AIRPLANE_RESTORE` | `1` | 离开飞行模式后按快照恢复 Wi-Fi / 蓝牙 / 移动数据的开关状态 |
| `AIRPLANE_RESTORE_HOTSPOT` | `1` | 离开飞行模式后自动恢复"进入前手动打开"的热点 |

> 以上 `AIRPLANE_*` 也都在 WebUI「配置 → 飞行模式守护」里，可直接开关。

### 3.1 填 `0` 或留空 = 关掉这一项

阈值类配置项都遵守同一条约定，**互不影响**：

| 项 | 取 `0` / 留空 的效果 |
| :--- | :--- |
| `MIN_BATTERY_LEVEL` | 不看电量，只要插着电就满足（充电这一项本身无法关闭） |
| `MAX_BATTERY_TEMP_C` / `MAX_SKIN_TEMP_C` / `MAX_DIE_TEMP_C` / `DIE_HARD_C` | 对应的温度源不参与判定，不会因为"读不到温度"而误关 |
| `GEO_RADIUS_M` | 整个围栏跳过：不取定位、不看坐标，室内或飞行模式附近没有 GPS 也照常开热点；此时圆心填什么都无所谓 |

判定函数里统一走 `limit_on()`（`daemon.sh`）：

```sh
limit_on() { [ -n "${1:-}" ] || return 1; awk -v x="$1" 'BEGIN{ exit !(x+0 > 0) }'; }
```

也就是说"空 / 0 / 负数 / 非数字"一律当关闭，正数才启用。

关掉之后日志里能看出来：启动横幅会写 `geofence off | battery off | batt45℃ skin55℃ die90℃`，
围栏被跳过时会打一行 `✓ geofence disabled (GEO_RADIUS_M=0), location not required`。

> 只关温度 = 完全不设热保护：设备会一直发热直到系统自己降频或强制关机。
> 只留 `DIE_HARD_C`（瞬时硬上限）通常是最稳妥的折中。

修改后需重启守护（见 [日常操作](03-operations.md)），配置在守护启动时一次性读取。

---

## 4. 判定逻辑

### 充电条件

```
(status ∈ {2 Charging, 5 Full}) 或 (status ∈ {3,4} 且 AC/USB/无线供电 = true)
  且  (MIN_BATTERY_LEVEL 已关闭 或 电量 > MIN_BATTERY_LEVEL)
```

充电功率仅用于日志展示，不参与判定。电流符号在不同设备/充电阶段可能为正或负，计算时统一取绝对值。

> **为什么要放宽 3/4**：开了「自定义充电上限 80%」后，电池到 80% 就会停止充电，`dumpsys battery` 变成 `status: 4 (Not charging)` 而 `Wireless powered: true`。早期版本只认 2/5，结果正好在 80% 时把热点关掉，用户侧就是"充满 80% 热点就断"。现在只要还接着充电器就算插电；若 `status=3`（部分设备在限充/温控/旁路供电时报放电）但供电标志为 true，也一并放行。

### 温度条件（三个源、三个阈值）

| 源 | 取值 | 阈值键 | 默认 |
| :--- | :--- | :--- | :--- |
| 电池 | `/sys/class/power_supply/battery/temp` ÷ 10 | `MAX_BATTERY_TEMP_C` | 45℃ |
| 机身 | `dumpsys thermalservice` 中 **`Current temperatures from HAL`** 小节的 `mName=skin` | `MAX_SKIN_TEMP_C` | 55℃ |
| 芯片(SoC) | sysfs 中 `cpu*`/`cpullc*`/`qmx*`/`gpu*`/`nsp*` 热区的峰值 → **5 分钟滑动平均** | `MAX_DIE_TEMP_C` | 90℃ |

> ⚠️ 不要把三个源合并成一个阈值。die 温度空闲实测就有 75~79℃（远高于 skin），用 45℃ 或 80℃ 卡会导致热点频繁误关。die 只当**紧急兜底**，日常真正起作用的是 skin 与电池。

### 位置条件

`GetLoc.dex` 返回 `lat,lon,accuracy`，用 Haversine 公式计算与围栏圆心的球面距离，≤ `GEO_RADIUS_M` 视为通过。

不可用（`NONE` / `ERR:...` / 空）一律视为不满足 → 关闭热点。

`GEO_RADIUS_M` 为 `0` / 留空时整段跳过（`check_geo()` 一进来就返回），**不会调用定位组件**。

**定位 TTL（防抖动）**：热点开启时 STA 会断开，`fused/network` 定位依赖 Wi-Fi 扫描，坐标可能瞬间漂出围栏 → 关热点 → Wi-Fi 回来 → 再开，形成 30 秒级抖动。因此当**热点处于开启状态（或本脚本持有热点）**时，`LOC_TTL`（默认 900s）内的最近一次定位直接沿用，不再调用定位 dex。

---

## 5. 热点所有权机制

模块用 `/data/local/tmp/auto_hotspot.owned` 区分热点来源：

| 场景 | 状态标记 | 模块行为 |
| :--- | :--- | :--- |
| 模块开启的热点 | 存在 | 条件失败时**关闭** |
| 手动开启的热点 | 不存在 | 条件失败时**不关闭** |
| 手动关闭了模块开的热点 | 仍存在 | 下一轮条件满足会重新开启 |
| 手动关闭了自己开的热点 | 不存在 | 不干预 |

**已知边界**：若模块开启热点 → 用户手动关闭 → 用户在 30 秒内又手动开启，此时标记仍存在，模块可能把它当成自己开的热点并在条件失败时关闭。一个轮询周期后标记即被清理，影响很小。

---

## 6. VPN 共享（热点流量走 VPN）

在 `config.conf` 末尾「热点流量走 VPN」段落，全部可选（不写就用默认值）：

| 键 | 默认 | 说明 |
| :--- | :--- | :--- |
| `VPN_SHARE` | `auto` | `auto` = 检测到 VPN（带默认路由的 `tun*/wg*/ppp*/tap*`）就把热点客户端流量塞进它；`off` = 完全不碰 |
| `VPN_SHARE_IFACE` | 空 | 手动指定接口；留空自动挑。同时装了多个 VPN 时用它锁定 |
| `VPN_SHARE_USB` | `1` | 同时接管 USB 网络共享（`rndis0` / `usb0` / `ncm0`）；`0` = 只接管 Wi-Fi 热点 |
| `VPN_SHARE_DNS` | `auto` | 客户端 53 端口被 DNAT 到这个地址。`auto` = 读系统给该 VPN 网络下发的 DNS，取不到再退回 `/30` 对端推导；`off` = 不劫持（会泄漏）；也支持直接写 IPv4 |
| `VPN_SHARE_DNS_FALLBACK` | `223.5.5.5` | VPN 假死时 5354 兜底 DNS 的上游和 12550 规则目标 |
| `VPN_SHARE_DNS_CN` | `223.5.5.5` | 国内域名在 5353 代理里使用的 DNS（默认走蜂窝直连） |
| `DHCP_DNS` | `1` | 通过 DHCP option 6 向热点/USB 客户端下发模块 DNS；`0` = 恢复系统 tether DNS |
| `DHCP_DNS_ADDR` | `192.168.1.1` | 下发的 DNS 地址；必须是客户端可达、且模块在监听的地址 |
| `DHCP_DNS_EXTRA` | `223.5.5.5` | DHCP 备用 DNS；模块 DNS 不可用时客户端仍可解析国内站点 |
| `VPN_SHARE_BLOCK_V6` | `1` | 阻断热点侧 IPv6 转发。热点会给客户端下发公网 v6，不拦就绕开 VPN 直出 |
| `VPN_SHARE_IDLE_TEARDOWN` | `120` | **保留键（当前脚本无消费者，改它不生效）**；示例/WebUI 仅为兼容旧配置保留 |
| `NOTIFY` | `1` | 用模块自带 App 发原生常驻通知（状态 / 速率 / 客户端数）；热点开启时最多每 60s 刷新，待机只发静态状态不周期刷新；倒计时强制显示剩余分钟（见 [80](80-force-mode-schedule-auto-off-notify.md)） |
| `NOTIFY_HIDE_SYSTEM` | `1` | 每轮把系统那条「个人热点」通知 `snooze` 掉，避免两条并存 |
| `SOFTAP_NOTIFY_OPT` | `1` | 热点通知/流量统计轮询降载（**默认开启**）：设 ColorOS 私有属性 `softap.notify.freq=30`（系统默认 3s），降低 netd 配额重算 / `iptables-restore` CPU；`0` = 恢复系统默认 3s。修改后需热点客户端重连/断开或重启热点才生效（WebUI 高级 → 通知；docs/72/73） |

要点：

- 与充电/温度/位置条件**没有耦合**：热点开着且 VPN 在，就共享；VPN 不在，就什么都不做（不报错、不影响热点本身）。
- 下发是**内存级**的（`ip rule` + `iptables`），重启清零；常驻保持靠守护的 30s 轮询对账。
- 想临时关掉又不想改配置文件：`ah vpn off`（写 `/data/local/tmp/auto_hotspot.vpn.off`，重启失效）。

原理、规则清单与排障见 [12 热点流量走 VPN](12-vpn-share.md)。

---

| `VIP_FORWARD` | `0` | 启用 VIP 固定入口；默认关闭，关闭时不加地址/规则 |
| `VIP_ADDR` | `192.168.1.2` | PC 固定入口 VIP |
| `VIP_PC_MAC` | 空 | PC 的 MAC；VIP_ADDR 转发到它当前 DHCP 地址 |
| `VIP_MAP` | 空 | MAC=VIP，逗号分隔，多客户端固定入口 |
| `VIP_LOST_CONFIRM` | `3` | 连续几次查不到目标才撤销映射。`ip neigh` 会瞬时缺失，设 1 会让固定入口每分钟拆一次再建一次（1.72 实测 2.4 小时 36 次），表现为 `.2` 偶发不通 |
