# 技术要点与踩坑

> [← 返回 README](../README.md) [← 日常操作](03-operations.md) [重新编译组件 →](05-build.md)
>
> 2026-12-17：部分实现细节（`tunshare.failopen`/`vpn.health`/`auto_hotspot.vpn` 状态文件、`vs_apply`、guard 进程树）已被
> [28 网络策略所有权](28-net-policy-ownership.md) 的 netctl + ah_state JSON + supervisor 取代。

---

## 7. 技术要点与踩坑记录

这些是本模块能跑通的关键，修改时务必注意。

### 7.1 ColorOS 会对 `dumpsys location` 脱敏

```
last location=Location[gps 39.90****,116.39**** hAcc=5.93 ...]
```

即使用 `su 0` 或 `su 1000` 执行，坐标依然被打码，因此**不能用 `dumpsys location` 解析坐标**。只能走 Android API。

### 7.2 `getLastKnownLocation()` 是 per-uid 缓存

Android 10+ 起，每个 uid 有独立的"最后已知位置"缓存。新起的 `app_process` 进程自身从未请求过位置，缓存恒为 `null`，所以**必须主动注册监听**。

本模块优先注册 `passive` provider：系统里 `com.oplus.metis`、`coloros.sceneservice` 等持续在监听被动位置，新 listener 通常会**立即**收到最近一次定位（实测 ~450ms），比等 GPS 快得多。

### 7.3 必须以 **uid 1000** 运行，不能用 root

```
SecurityException: invalid package "android" for uid 0
```

位置服务要求**包名与 uid 匹配**。`app_process` 启动的进程包名是 `android`（属于 uid 1000），以 root(0) 运行时包名校验失败。

```bash
su 1000 -c /data/local/tmp/getloc.sh    # ✅
su -c      /data/local/tmp/getloc.sh    # ❌
```

### 7.4 `/data/adb` 是 0700，uid 1000 进不去

所以 dex 不能直接从模块目录加载，必须先复制到 `/data/local/tmp/getloc.dex`（0644）。

否则报 `ClassNotFoundException: GetLoc`，且 ART 会直接 abort。

### 7.5 必须补齐 `BOOTCLASSPATH`

`su -c` 环境里没有 `BOOTCLASSPATH`，直接跑 `app_process` 会 abort：

```
Check failed: !location.empty() BOOTCLASSPATH and DEX2OATBOOTCLASSPATH must not be empty
```

解决办法：从 `system_server` 的 `/proc/<pid>/environ` 复制（本模块 `service.sh` 自动完成）。

### 7.6 `LocationManager` 需要 listener 实现 `hashCode()`

用 `Proxy` 动态生成 `LocationListener` 时，`LocationManager` 会把它当 `WeakHashMap` 的 key，若 `hashCode()` 返回 `null` 会抛：

```
NullPointerException: Expected to unbox a 'int' primitive type but was returned null
```

必须在 `InvocationHandler` 中显式处理 `hashCode` / `equals` / `toString`。

### 7.7 必须先 `Looper.prepareMainLooper()`

`ActivityThread.systemMain()` 内部会创建 `Handler`，否则抛：

```
RuntimeException: Can't create handler inside thread ... that has not called Looper.prepare()
```

### 7.8 部分热区是硬件阈值，不是实时温度

`cpu-hw-trip-0/1` 恒为 `95000`（95℃），是 trip point。若直接取全热区最大值会导致温度判定永远失败。**必须排除名字含 `trip` 的热区**。

另外热区单位不统一（`56300` = 56.3℃、`4111` = 41.11℃、`450` = 45℃），本模块通过「选择让结果落在 20~90℃ 的除数」来归一化。

### 7.9 不要用 `pkill -f daemon.sh`

两个坑：

1. `pkill -f` 会匹配到执行该命令的 shell 自身（命令行里含同样字符串），把自己杀掉
2. 守护进程的实际 cmdline 是 `sh /data/adb/modules/auto_hotspot/daemon.sh`（**没有** `/system/bin` 前缀），所以 `pkill -f "^/system/bin/sh ..."` 匹配不到，旧实例会残留，出现**多个守护同时运行**

正确做法是走 pid 文件（守护启动时写入 `/data/local/tmp/auto_hotspot.pid`），并依赖脚本内置的单实例保护。

另外两个相关坑：

- `trap 'rm -f "$LOCK"' EXIT INT TERM` 这种写法里，**TERM 只会执行清理然后继续跑**，`kill` 看起来"没反应"。必须写成分开的两条：`trap 'rm -f "$LOCK"' EXIT` + `trap 'exit 0' INT TERM`
- 守护阻塞在 `sleep 30` 时，TERM 可能几十秒后才生效。所以 `restart.sh` 等到 3 秒就 `kill -9`，不要死等

### 7.10 thermalservice 有两条同名 skin，其中一条是"冻死"的

```
Cached temperatures:                   ← 旧值，实测恒为 41.66888，不随时间变化
    Temperature{mValue=41.66888, mType=3, mName=skin}
Current temperatures from HAL:         ← 真正在变的实时值（32~39℃）
    Temperature{mValue=38.98152, mType=3, mName=skin}
```

早期版本用 `grep mName=skin` 取**第一条**，等于读了一个不动的假传感器：不仅当前判断失真，等机器真烫了它也不会动，**温度门形同虚设**。

现在 `read_skin()` **只解析 `Current temperatures from HAL` 小节**，取不到才退回 Cached / shell_skin。改动后实测读数为 38.9~39.2℃（此前一直是 41.67℃），说明阈值需要按真实读数重新标定。

### 7.11 热点与定位存在负反馈，会来回抖动

```
进围栏 → 开热点 → STA 断开 → 定位源变差(Wi-Fi 扫描没了) → 坐标漂出围栏
      → 判失败关热点 → Wi-Fi 回来 → 坐标回围栏内 → 再开 ……
```

表现就是热点每 30 秒闪一次。解法是 `LOC_TTL`：热点开启状态下直接沿用 TTL 内的旧定位，切断这个环路。

### 7.12 日志去重不能只用一个状态槽

最初为了"只在变化时打日志"，把所有状态键写进同一个文件。结果一轮循环里先写 `not-charging` 再写 `idle-off`，两个键互相覆盖，**下一轮永远不相等** → 去重完全失效，依旧每 30 秒刷两行。

正确做法是**按组独立记录**（`charge` / `temp` / `geo` / `act` 各一个文件），每组只在自身变化时输出一行。实测稳态 70 秒日志零增长，另有每 20 轮（10 分钟）一条心跳。

### 7.13 `TetheredState` 不能全局 grep

`dumpsys tethering` 的**事件历史**里永远留着 `[wlan2] TetheredState got CMD_...`，全局 `grep TetheredState` 会在热点关闭时也判为"已开启"，导致脚本把闲置状态误认成"用户手动开的热点"，从而永不关闭。

只能解析 `Tether state:` 小节（热点开启时才有 `wlan2 - TetheredState - lastError = 0`）。

### 7.14 芯片温度必须做滑动平均

die 温度（`cpullc`/`sys-therm` 等热区）在负载切换时能在几秒内跳 5~10℃，直接用瞬时值判定会出现"开热点 → 温度跳过阈值 → 关热点 → 温度回落 → 再开"的循环。

现在改为：**5 分钟窗口（`DIE_WIN=300`，最多 10 个样本）的平均值**参与 `MAX_DIE_TEMP_C` 判定；同时保留 **`DIE_HARD_C=95℃` 的瞬时硬上限**，防止平均值把真正的骤升掩盖掉。历史样本存在 `/data/local/tmp/auto_hotspot.diehist`，`service.sh` / `tools/restart.sh` 启动时会清空，避免旧数据污染。

**另一个坑：不能取"全热区最大值"。** 实测 `sys-therm-6/7`、`flash_temp` 是板级/存储传感器，读数（85~88℃）比 SoC 内核（`cpullc`/`cpu`/`qmx`，68~78℃）高 25~30℃，取全局最大值会把阈值余量吃光。现在 `soc_max_temp()` 只统计 `cpu*|cpullc*|qmx*|gpu*|nsp*`，排除 `*trip*`（硬件阈值恒 95）、`ibat`/`vbat`（电量类）、`sys-therm*`/`flash*`；若一个都没匹配上（ROM 命名差异）才退回全热区最大值。

实测数据（热点开启 + 充电中）：SoC 瞬时 67~78℃、滑动平均 72~75℃、skin 43~45.7℃、电池 39~40℃。

> 注意 skin 阈值别设太低：热点开着 + 充电时实测会到 44.7℃ 左右，原来设 50℃ 只剩 5℃ 余量，容易在临界点反复开关。现默认 55℃（系统第一档热限是 60℃，仍有余量）。

### 7.15 `cmd wifi start-softap` 开的热点"能搜到但连不上"

`cmd wifi help` 里自己写着：

> the shell command doesn't activate internet tethering

也就是说它只把 AP 拉起来，**不走 `TetheringManager` 的完整流程**。而 ColorOS 有一套私有热点栈（`rkstack.process`）负责 DHCP/NAT，只有经 `TetheringManager` 启动时才会正确配置。

用 CLI 启动时现象是：

```
AP 起来了，SSID 可见                       ← 电脑能搜到
SecurityType = 1（WPA2）、MaxClient = 0     ← 与系统保存的配置不一致（2 / 10）
dumpsys tethering: ERROR Setting IPv4 address ... ioctl() failed (code 19)
电脑侧: "无法连接到这个网络"                 ← 关联/取址失败
```

**修复**：新增 `tether/classes.dex`（`StartTether`），以 uid 1000 调 `TetheringManager.startTethering(int, Executor, StartTetheringCallback)`，**不传 `SoftApConfiguration`**，从而沿用系统「设置 → 便携式热点」里保存的配置（含 WPA3 过渡、MaxClient=10），与手动开启完全等价。

启动后可用 `dumpsys wifi` 校验是否走了正确路径：

```
mCurrentSoftApConfiguration: ssid = "..."
 SecurityType = 2      ← WPA3 过渡（与设置里一致）
 MaxClient = 10        ← 与设置里一致
```

`cmd wifi start-softap` 仅保留为**回退路径**（tethering 调用失败时使用，此时可能无法共享网络）。

### 7.16 热点里手机自己的 IP 是怎么定的

ColorOS 的 `rkstack` 热点栈会给 AP 接口分配一个**固定网段**，实测连续开关 3 次都是：

```
wlan2: 10.197.228.97/24   （BSSID 每次都变，但 IP 不变）
```

也就是说手机在热点内的地址本来就是稳定的 `10.197.228.97`，电脑可以直接用它访问手机。

但如果 `10.x` 和公司网络 / VPN 网段撞车，或者嫌 `.97` 不好记，可以用别名地址：

```bash
PHONE_ALIAS_IP="192.168.1.1"
PHONE_ALIAS_PREFIX=24
```

守护会在每轮检测到热点运行时执行（幂等）：

```bash
ip addr replace 192.168.43.1/24 dev wlan2
```

效果是接口上同时存在两个地址：

```
inet 10.197.228.97/24 ...   ← 系统分配，电脑的 DHCP 网关
inet 192.168.43.1/24 ...    ← 别名，电脑用它访问手机
```

**⚠️ 别名网段必须同时进 `local_network` 路由表**：Android 不使用 `main` 表选路，而是按网络分表。用 `ip addr add` 加的别名只会进 `main` 表，结果手机主动发往该网段的包会按默认网络（蜂窝）发出去，表现为"能收到对端 ARP、但 ICMP 一个都不通"。必须补：

```bash
ip route replace 192.168.1.0/24 dev wlan2 table local_network
```

`apply_alias()` 已自动处理（幂等），换别名时会同步删除旧路由。

**为什么不用改 DHCP/NAT**：电脑的默认网关就是手机（10.197.228.97），所以发往 `192.168.1.1` 的包会先交给手机；手机发现该地址属于自己，直接在本机收下并回包，电脑侧无需任何额外路由。这样既拿到好记的固定地址，又不破坏系统原生的上网共享。

**局限**：这是"额外加一个地址"，不是"替换网段"。若真的要改热点网段（例如 192.168.43.0/24 作为 DHCP 池），就必须停掉系统 tethering、自己跑 dnsmasq 并重做 iptables NAT，会丢掉 OEM 的整套兼容性，不建议。

### 7.16.1 系统分配的网段会变，别名才是稳定入口

同一台设备连续开关热点时看到过 `10.197.228.97/24` 三次不变，**但飞行模式重注册后变成了 `10.123.207.61/24`**。所以"手机地址固定"这件事并不成立，`PHONE_ALIAS_IP`（如 `192.168.1.1`）才是真正稳定的入口。

副作用：换网段后电脑需要重新租约（通常自动），网关也会跟着变。

### 7.17 飞行模式后热点起不来（死锁）

打开再关闭飞行模式后，Wi-Fi 射频可能保持关闭。此时：

```
Wi-Fi 关 → 定位（fused/network 依赖 Wi-Fi 扫描）返回 NONE
        → 位置条件失败 → 短路，永远走不到"开热点"
        → 热点永久起不来
```

修复两层：

1. `ensure_wifi_on()`：充电与温度都通过后、定位判定之前，若 `cmd wifi status` 显示 disabled，先 `cmd wifi set-wifi-enabled enabled`
2. `LOC_FALLBACK_TTL=1800`：定位完全拿不到时，允许沿用最后已知坐标（日志会标 `位置(回退1642s)`），并记录 `且无 1800s 内的历史坐标` 作为超期提示

### 7.17.2 热点开着时定位无法刷新（30 分钟慢振荡）

热点开启后 STA 关闭，`fused/network` 依赖 Wi-Fi 扫描，基本拿不到新定位；`passive` 也可能长时间没有新 fix。于是 `LASTFIX` 逐渐变旧，超过 `LOC_FALLBACK_TTL` 后判定"位置不可用" → 关闭热点 → STA 恢复 → 又能定位 → 重新开启。周期大约 15~30 分钟，用户侧表现为"热点莫名其妙断一下又回来"。

规则调整为：

| 场景 | 行为 |
| :--- | :--- |
| `LOC_TTL` 内 | 直接沿用缓存，不调用定位（省电，避免白跑） |
| 超过 `LOC_TTL`，热点是我们维持的（`OWNED`） | **仍然尝试**获取实时定位；成功则更新，失败则沿用旧坐标（不设过期） |
| 超过 `LOC_TTL`，热点不是我们开的 | 实时定位；失败则按 `LOC_FALLBACK_TTL` 限制回退 |
| 完全没有历史坐标 | 判定失败 |

日志会明确标注来源，便于排查：

```
✓ location(live) 39.908...,116.397... within 200m
✓ location(cached) ...
✓ location(cached(1956s old)) ...   ← 热点维持期间沿用
✓ location(fallback 1642s) ...      ← 短暂取不到时的容错
```

> 代价：自己维持热点期间，若人离开了围栏，热点不会自动关闭（因为无法感知位置变化）。这是"热点开着就没法定位"的物理限制下的取舍。

### 7.17.1 热点一开一关的两种"假故障"

**充电读数抖动**：`dumpsys battery` 偶发一次 `status=3`（未充电），早期版本立刻关热点，用户侧表现为"网突然断了"。现加 `CLOSE_CONFIRM=2`：非温度类条件需连续 2 轮不满足才关闭；温度类仍立即关闭。

**SSH 被自装防火墙挡住**：Termux 的 sshd 常会装一条 `TERMUX_SSHD` 链：

```
-A TERMUX_SSHD -i lo -j ACCEPT
-A TERMUX_SSHD -s 192.168.1.0/24 -p tcp --dport 8022 -j ACCEPT
-A TERMUX_SSHD -s 10.174.32.0/24 -p tcp --dport 8022 -j ACCEPT
-A TERMUX_SSHD -p tcp --dport 8022 -j DROP      ← 其余全丢
```

热点网段不在白名单里 → 电脑 ping 通但 ssh 超时。守护每轮会自动把 AP 接口上所有 /24 网段插到链首（`iptables -I TERMUX_SSHD 1 ...`，幂等），不影响原有条目。

### 7.18 从电脑侧确认链路

```
C:\> ipconfig
   IPv4 地址 . . . : 10.197.228.207      ← DHCP 从手机拿到
   默认网关 . . . : 10.197.228.97        ← 手机

C:\> ping 192.168.43.1
   来自 192.168.43.1 的回复: 字节=32 时间=2ms TTL=64      ← 别名可用
```

手机侧抓包能看到一一对应的 request/reply：

```
wlan2 In  10.197.228.207 > 192.168.43.1: ICMP echo request
wlan2 Out 192.168.43.1 > 10.197.228.207: ICMP echo reply
```

---
### 7.19 日志文案是英文：改措辞要同步三处

日志（`/data/local/tmp/auto_hotspot.log`）里的文本**统一用英文**（约定始于 `e35f8ab`），
只保留 `✓` / `✗` / `⚠` / `·` 这几个符号作为固定锚点。原因是这些符号不带语义歧义，
而中文句子一旦被翻译成别的语言就没法再解析了。

由此产生一个**三处同步**的契约，改日志措辞时必须一起改：

| # | 位置 | 作用 |
| :--- | :--- | :--- |
| 1 | `daemon.sh` / `vpnshare.sh` / `tools/*.sh` 里的 `log` / `log_group` / `vs_log` | 产出日志行 |
| 2 | `webroot/api.sh` 的 `last_verdicts()` | 用 awk 正则从日志里取每组的"最后一次结论" |
| 3 | `webui/src/lib/i18n.js` 的 `LOG_RULES`（构建进 `webroot/assets/*.js`） | 英文日志 → 中文 / 日文 / 西语，供中文、日文、西语界面反向翻译；拉丁语走 `latin.js` 的 `LATIN_LOG` |

> 匹配规则时 `trLog()` 会先剥掉两层前缀：**时间戳** `[12-11 21:40:00]` 和**组件名**
> `[vipmap]` / `[stabilityd-guard]`。所以规则里只写消息本体，不要带组件名。
> （1.72 加 VIP 规则时踩过：锚定 `^✓ vip:` 永远匹配不上，因为正文是 `[vipmap] ✓ vip:`。）

为什么第 3 处是**反向**的：界面文案本身是中文源文，`DICT` / `RULES` 负责「中文 → en/ja/es」三列；
而日志是英文源文，所以日志那一半只能反过来查表（`LOG_RULES` 负责「英文 → zh/ja/es」）。
`localizeDom()` 因此在 `zh` 下只查 `LOG_RULES`，在 `ja`/`es` 下先查 `DICT`/`RULES` 再查 `LOG_RULES`；
拉丁语 `la` 是独立的整句覆盖层（`webui/src/lib/latin.js`），缺词条时整段回落英文。

漏改会有什么表现：

- 只改了 1、没改 2 → 状态页三条条件一直显示 `?`（正则匹配不上，取不到结论行）——
  v1.20 就踩过这个坑：`e35f8ab` 把结论行改成英文后，`api.sh` 里还是中文正则，
  结果整整一版状态页的 ✓/✗ 都是空的，只能显示前端的兜底文案。
- 只改了 1、没改 3 → 中文界面里冒出英文日志行，日文界面同理。

自查命令：

```bash
# 1) 产物里还有没有中文（应为空）
#    注意：busybox 的 grep 不支持 [一-龥] 这种写法（会把 → ✓ ℃ 也一起命中），
#    用 Termux 自带的 GNU grep + -P 才准确
G=/data/data/com.termux/files/usr/bin/grep
$G -nP '(log|log_group|vs_log)\s+"[^"]*[\x{4e00}-\x{9fff}]' \
  /data/adb/modules/auto_hotspot/daemon.sh /data/adb/modules/auto_hotspot/vpnshare.sh \
  /data/adb/modules/auto_hotspot/tools/*.sh

# 2) 解析端能不能取到结论（四行都应有内容，除最后一行与强制模式有关）
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh status' | grep last_
```

### 7.20 别把 helper 叫 `r`：mksh 的解析期别名

`tools/ah.sh` 里原本用 `r() { su -c "$1" 2>/dev/null; }` 做 root 调用的简写，
在 bash 下一直没问题；但用 `sh tools/ah.sh status` 跑就会满屏：

```
ah.sh[207]: fc: history functions not available
```

而且**每个值都是空的**（守护"未运行"、电池"?"、热点"关闭"）——看起来像功能坏了，
其实一条命令都没执行。

原因在 AOSP 的 `/system/etc/mkshrc`：

```sh
alias r='\builtin fc -e -'
```

这是老 ksh 留下的 `r`（重复上一条历史命令）。mksh 的别名在**解析期**展开，
优先级高于后面的函数定义，于是

```sh
r "test -f $T/auto_hotspot.force && echo 开启"
```

被改写成 `\builtin fc -e - "test -f …"`。而 `fc` 需要 history，非交互脚本里没有，
所以只留下报错和一个空串。

同一个 `mkshrc` 里还有 `local` → `typeset`、`type` → `whence -v`、`integer`、`hash`、
`history`、`login`、`nohup`、`autoload`、`functions`、`nameref`。写脚本时这些名字都别用。

- 修法：helper 改名为 `root_run`，调用点全部跟着改（`tools/ah.sh`）
- 自查：`sh -c 'alias'` 看一眼当前 shell 的别名表；函数名尽量取有意义的长名字
- 为什么以前没发现：`ah` 这个入口是 `su -c "bash …/tools/ah.sh"`（见 Termux 的
  `$PREFIX/bin/ah`），走的是 bash，bash 没有这条别名

### 7.21 界面文案在渲染后统一翻（`localizeDom`）

Lit 版把文案直接写在模板里，只有少数几处包了 `t()` / `tf()`。如果指望每个字都手写包裹，
迟早漏——1.22 就漏了八成，英文界面里整页整页的中文。

现在的做法和旧单文件版一致：`paint()` 渲染完调用 `localizeDom(root)`，
遍历文本节点用 `tf()` 翻译，顺带翻 `label` / `placeholder` / `aria-label` /
`supporting-text` 这几个属性；日志框单独走 `LOG_RULES`（英文日志 → 中/日/西，拉丁语另有覆盖层）。

维护时记住三条：

1. **新加的中文文案要进词表。** 纯句子直接加一条三列 `DICT`（en / ja / es）；带数字的用 `RULES`
   正则；组件化拼接的（`${n} 行`）必须整句交给 `t()`，否则会被插值切成两个文本节点，
   正则匹配不到。
2. **`tf()` 是子串替换，会把长句\"半翻\"。** 词表里没有的整句会被零散命中的词条拆开，
   出现「注释与顺序原样Keep」这种中英混杂。所以长句要么整条进 `DICT`，要么别让它
   被内联元素切断。
3. **`<span class="mono">` 会切断文本节点。** 像「保存前会做 `<span>sh -n</span>` 语法校验」
   会变成两个节点，得按片段各登记一条（见 `DICT` 里那两条以「只改你动过的键」开头的键）。

`webui/smoke.mjs` 末尾有断言：英文 / 西语 / 拉丁语模式下 5 个页面**不得出现任何中文**，
出现就把残留原文打出来并以非零码退出；它还核对语言按钮的轮转顺序。改文案后跑一次就知道有没有漏。

### 7.22 热点 AP 的 MAC 是每次开热点现掷的，而被钉的是别名

**症状**：电脑上（火绒 / 360）弹「发现网关欺骗」，`arp -a` 里网关的 MAC 和上次不一样。

**结论**：不是谁在攻击。Android 13+ 的 SoftAP 默认
`SoftApConfiguration` 里 `MacRandomizationSetting = 2`（`NON_PERSISTENT`），
**每次开热点都会重建 netdev 并生成一枚新的随机 MAC**：

```bash
cat /sys/class/net/wlan2/address      # 5e:ae:5f:d3:0c:9a
su 1000 -c /data/local/tmp/tether.sh stop && sleep 3 && sh tools/forceap.sh on
cat /sys/class/net/wlan2/address      # 7e:fe:61:c7:b8:bf   ← 连 ifindex 都从 34 变 35
```

而 `PHONE_ALIAS_IP`（默认 `192.168.1.1`）是钉在这张脸上的，所以在客户端看来
就是「网关 IP 换了一块网卡」。电脑用静态 IP 时最明显：它不走 DHCP，缓存里那条
网关 MAC 一直留着，于是每开一次热点报一次。

**关键位置**（`/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml`）：

```xml
<int name="MacRandomizationSetting" value="2" />                       <!-- 2=每次随机 -->
<string name="PersistentRandomizedMacAddress">66:49:d5:eb:ee:d4</string>
```

改成 `1`（`PERSISTENT`）后，框架会一直用后面那个值。这个文件**只在 Wi-Fi 服务
启动时读一次**，所以只能靠 `post-fs-data.sh` 在开机早期改，运行中改要重启。

两个坑：

1. **不能 `sed -i`**。`/data/misc/apexdata` 下的文件带
   `u:object_r:apex_system_server_data_file:s0`，`sed -i` 会新建 inode，属主和
   上下文一起丢。用「写临时文件 → `cat tmp > $STORE`」覆盖同一个 inode。
2. **不能靠 `ip link set dev wlan2 address`**。本机的高通驱动直接拒绝：

   ```
   RTNETLINK answers: Unknown error 524
   ```

   而且热点关着时 `wlan2` 根本不存在，没有可改的窗口。所以 `daemon.sh` 的
   `ap_pin_mac()` 只是兜底（驱动放行的机型当轮就生效），主路径是改配置。

**范围限定**：`arp_ignore=0` 是 Linux 默认值，意味着手机在**任何**接口上都愿意
替别名地址回 ARP。只有当上游（客户端 WiFi / USB 回传 / 蓝牙共享）与别名同网段
时才会变成真的抢答 —— 这正是 `alias_conflict()` 存在的理由：撞上就跳过别名并
记一行日志，而不是让两台设备的网关在同一个广播域里打架。

### 7.23 VIP 的「查不到目标」不等于「人走了」

**症状**：日志里 `VIP 固定入口已更新` 每分钟一条（值完全一样），PC 访问
`192.168.1.2` 偶发不通；PC 不在线时段则每 5 秒一条 `没有可解析的 VIP 目标`。

**原因**：`vipmap.sh` 的 `ensure()` 用 `ip neigh` 找目标 MAC 的当前 IP。ARP 条目
会瞬时缺失（`FAILED`/`REACHABLE` 之间抖动），**一次查不到就直接 `stop_all`**：
删掉 3 条 DNAT/SNAT 规则、删掉 VIP 地址；下一次查到再原样建回来。于是

```
查得到 → 建设规则 → 查不到（ARP 瞬时缺失）→ 全拆 → 再查到 → 再建 ……
```

`stabilityd` 每 5 秒也会调一次 `ensure`，所以一天下来拆建几十次，PC 侧就是
「`.2` 偶尔要重试」。日志上的表现就是同一条 `已更新` 反复出现。

**修法**：

1. `VIP_LOST_CONFIRM=3` —— 连续 3 次查不到才撤映射，单次缺失只保持现状；
2. 日志按「消息种类」去重（键里带 sig），重复下发压成一行，但目标 IP 真的变了仍会记；
3. `stop_all` 只做撤销、不自己写日志；关闭状态且本来就没规则时完全安静。

**教训**：凡是「每 N 秒跑一次」的对账型脚本，**把一次探测失败当成事实**都会导致
这种拆了再建的抖动。和 §7.17.1 的 `CLOSE_CONFIRM`、§7.14 的滑动平均是同一条原则：
**探测有噪声，动作要有确认次数**。

### 7.24 `${var%%|*}` 在 mksh 下是错的：`|` 被当成「或」

**症状**：日志里本该是 `✓ vip: 192.168.1.2→10.203.100.207(wlan2)`，
实际打印成 `✓ vip: →wlan2|192.168.1.2|10.203.100.207()`——字段全错位。

**原因**：同一个脚本在两种 shell 下结果完全不同：

```sh
ent='wlan2|192.168.1.2|10.203.100.207'
printf '[%s]\n' "${ent%%|*}"     # 期望 wlan2
```

| shell | `${ent%%|*}` | `${ent#*|}` |
| :--- | :--- | :--- |
| bash（Termux / PC 上测的） | `wlan2` | `192.168.1.2\|10.203.100.207` |
| mksh R59（root 的 `/system/bin/sh`） | 空 | **原串不变** |

原因是在 ksh 的模式扩展里 `|` 是**交替**：`|*` 展开成「空」或「任意」，
两者都能匹配整串，于是 `%%` 把整串剥光、`#` 因为「最短匹配」是空而什么都不做。

**修法**：不要在 `${var#pat}` / `${var%pat}` 的模式里用 `|`。改用 `cut` / `awk` / `IFS` 读取：

```sh
msg=$(printf '%s\n' "$desired" | awk -F'|' 'NF==3 {printf "%s%s→%s(%s)", (n++ ? " " : ""), $2, $3, $1}')
```

**为什么没被测出来**：本地只有 Git 自带的 bash，`bash -n` 和单元测试都过了；
真正的运行环境是 root 下的 mksh。凡是「解析字符串」的逻辑，**最后一定要在设备上
`su -c 'sh …'` 跑一遍**，别只在 bash 里验。

同类要注意的字符：`|` `(` `)` `[` `]` `?` `*` 放进模式里都有额外语义。

### 7.25 「PATH 为空」比「PATH 没设」更糟

**症状**：某次开机后日志最前面是 289 行 `[] [stabilityd-guard] stabilityd-super 不在，已重新拉起`
——时间戳是空的，而且一秒一条，父监督和子监督互相「重新拉起」到天荒地老。

**原因**：脚本里只有 `log() { echo "[$(date …)] …" }`，`date` 是外部命令。
`/system/bin/sh`（mksh）在 PATH **未设置**时自带上图里的默认搜索路径，所以正常开机没事；
但 PATH 被**设为空串**时，默认值不再生效，于是：

```sh
$ PATH= /system/bin/sh -c 'echo "[$(date +%H:%M:%S)]"; command -v setsid'
[]                     # date 也找不到
                       # setsid 也找不到
$ env -i /system/bin/sh -c 'echo "[$(date +%H:%M:%S)]"'
[19:49:52]             # 未设置 PATH 反而正常
```

`date` 没了 → 时间戳空；`setsid` 没了 → 子进程起不来 → 监督以为「它不在」→ 每秒重拉一次。
**两种失败叠在一条日志上，看起来像进程问题，其实是环境问题。**

**修法**：

1. 启动链上的脚本（`service.sh` / `post-fs-data.sh` / `daemon.sh` / `tunshare.sh` /
   `tools/restart.sh` / `tools/stabilityd-{guard,super}.sh`）开头显式给一份 PATH：
   `PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}`。
   `${PATH:+…}` 用「有没有值」判断，所以 PATH 为空和未设置两种情况都能补上。
2. 守护重拉加**退避**：第一次记一行，之后每 60 次（约 1 分钟）记一次；恢复时记一行。
   这样即使启动失败的原因还没查清，也不会把日志刷满。
3. `setsid` 不存在时退化为直接后台起（`command -v setsid` 判断），别让整棵树起不来。

### 7.26 路径自检失败 ≠ 需要重下发规则

**症状**：VPN 抖动的那 8 分钟里，`[vpn] · re-applying (… reason: path check: not in tunnel)`
每 37 秒来一次，连续 36 次；每次 `vs_apply` 都先 `vs_remove` 再装，客户端被反复断一下。

**原因**：`vpnshare.sh` 把「路径自检不过」和「配置/接口/表/DNS/网段变了」混进同一个
`why`，两者都触发重下发。但 tunshare 接管转发后，vpnshare 只装 20500（直连兜底），
**客户端能不能进隧道由 tunshare 的 20450 + 表 2001 决定**——那时重装 20500 修不了任何东西。

**修法**：`why` 只留「真的需要重装」的原因；路径自检失败时，如果 tunshare 在跑
（或 20450 规则还在），只记一行 `⚠ clients are not in tun0 yet; keeping the current rules`，
规则保持不动；恢复时再记一行。tunshare 没接管时才保留旧的「重下发试试」行为。

这和 §7.23（VIP 单次解析失败不拆映射）是同一条原则：**探测失败不等于要动手**。
实测：隔离测试里把探针伪造成出 `rmnet_data3`，20450 规则数 1→1、nat 表 22→22 行，
日志只有一行。
