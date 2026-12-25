# 日常操作

> [← 返回 README](../README.md) [← 配置与判定逻辑](02-config.md) [技术要点与踩坑 →](04-internals.md)

---

## 6.00 统一入口 `ah`

所有常用操作都收在一个命令里（`/data/data/com.termux/files/usr/bin/ah`），不需要记模块路径：

```bash
ah status             # 总览
ah on / ah off        # 强制开 / 退出强制
ah restart            # 重启守护
ah log [N] [-f|err]   # 日志
ah loc [raw|map]      # 定位
ah clients            # 已连客户端（MAC/信号）+ 邻居 IP
ah ap                 # AP 配置
ah pcip [MAC]         # 查某设备当前 IP
ah diy status|on|off  # 手工软 AP 栈（不需要 system_server）
ah vpn usb on|off     # USB 网络共享是否也走 VPN（改 config 并立即应用）
ah help
```

`ah` 只是分发层，实际调用 `tools/*.sh` 和 `getloc`，所以底层脚本仍可单独使用：

| 子命令 | 等价操作 |
| :--- | :--- |
| `ah on` / `ah off` | `su -c 'sh tools/forceap.sh on|off'` |
| `ah restart` | `su -c 'sh tools/restart.sh'` |
| `ah pcip` | `su -c 'sh tools/pcip.sh'` |
| `ah loc` | `su 1000 -c /data/local/tmp/getloc.sh` |
| `ah status` | `tools/status.sh` 的扩展版（多了客户端数量/机身温度/定位摘要） |
| `ah diy status\|on\|off` | `su -c 'sh tools/diy.sh status\|on\|off'`（手工软 AP，见 [14](14-portability.md)） |
| `ah vpn usb on\|off` | 改 `VPN_SHARE_USB` 并立即 `vpn ensure` 重下发 |

## 6.0 强制模式（忽略所有条件）

想让热点一直开着、暂时不管充电/温度/位置判定时用：

```bash
forceap on        # 开启：立刻开热点，之后守护无条件保持它（直到手动关闭）
forceap on 3600   # 开启并设置倒计时：3600 秒后自动退出强制模式（1h）
forceap status    # 查看：强制模式开关 + 热点/地址/所有权标记
forceap off       # 退出：热点保持，守护恢复正常条件判定（条件不满足时由守护关闭）
```

行为说明：

| 项目 | 强制模式下 |
| :--- | :--- |
| 充电 / 电量 | 忽略 |
| 温度 | 忽略（日志会提示） |
| 地理位置 | 忽略 |
| 热点被外部关闭 | 下一个周期（≤30s）自动重新开启 |
| 别名 / `local_network` 路由 / SSH 放行 | 每轮自动补齐 |
| 退出方式 | `forceap off`、倒计时到期（`force_until`）、或删除 `/data/local/tmp/auto_hotspot.force`；定时时段结束时只退出 `source=schedule` 的强制 |

`forceap on` 也会顺带设置"本脚本开启"的所有权标记，这样退出强制模式后，条件不满足时热点能被正常关闭。
退出强制模式（`forceap off`）**不再停热点**（2026-12-15）：只删 FORCE 标记，热点继续开着交回守护判定——条件满足就无缝保持，不满足才由守护按正常逻辑关闭。

> 实现：强制模式只是一个标记文件 `/data/local/tmp/auto_hotspot.force`。守护每轮循环开头检查它，命中就用 `continue` 跳过全部条件判定，只做"确保 Wi-Fi 开 → 确保热点开 → 补别名/路由/防火墙"。另在 `disable_hotspot()` 里加了竞态保护：如果关闭动作执行前标记已出现，就取消这次关闭。
> 2.08 起还有 `force_until`（倒计时到期）与 `force_src`（`manual` / `schedule`）：`tools/force-schedule.sh tick` 在 daphase 前处理到期与时段自动开启；详见 [80](80-force-mode-schedule-auto-off-notify.md)。WebUI 高级「强制模式」可开关“开启时询问关闭时长”与“按时间段自动开启”；时段只在进入时自动开启一次，段内手动退出/倒计时结束后不反复拉起。

## 6.1 常用操作

**一眼看状态**
```bash
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

**杀掉所有守护实例**
```bash
su -c 'sh /data/adb/modules/auto_hotspot/tools/killdaemon.sh'
```

**查看实时日志**
```bash
tail -f /data/local/tmp/auto_hotspot.log
```

**重启守护（改配置后必须执行，推荐用脚本）**

```bash
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'
```

`tools/restart.sh` 会先发 TERM，最多等 3 秒，仍存活则 `kill -9`（守护可能正阻塞在 `sleep` 里），然后拉新实例并回显 PID。

从 2026-12-15 起：长驻进程（stabilityd 树 / tunshare / netwatch）只有在它们的**代码变了**（`/data/local/tmp/auto_hotspot.codefp` 指纹不符）才会一起重启；代码没变时只重启 daemon，不再触发 fail-open（实测重启期间 PC ping 不掉）。要强制重启长驻进程：`sh tools/restart.sh --all`。

**手动重启（等价的原始命令）**
```bash
su -c '[ -f /data/local/tmp/auto_hotspot.pid ] && kill "$(cat /data/local/tmp/auto_hotspot.pid)" 2>/dev/null; sleep 1; setsid /data/adb/modules/auto_hotspot/daemon.sh </dev/null >/dev/null 2>&1 &'
```

> 守护脚本自带单实例保护：如果 `auto_hotspot.pid` 中的进程仍存活，新实例会直接退出，重复执行是安全的。

**手动执行一次 service.sh（模拟开机）**
```bash
su -c 'sh /data/adb/modules/auto_hotspot/service.sh'
```

**单独测试定位**
```bash
su 1000 -c /data/local/tmp/getloc.sh
# 输出示例：12.34567890,123.45678901,6.462279（纬度,经度,精度米）
```

**卸载**
```bash
su -c 'rm -rf /data/adb/modules/auto_hotspot /data/local/tmp/getloc.* /data/local/tmp/auto_hotspot.*'
# 然后重启
```

## 6.2 模块 WebUI（图形界面）

KernelSU 管理器可以直接渲染模块自带的网页：**管理器 → 模块 → Kioku Hotspot → WebUI**。
它和 `ah` 是同一套底层（动作全部转给 `tools/*.sh`、`vpnshare.sh`、`getloc`），判定逻辑没有第二份实现。

| 页签 | 能做什么 | 等价命令 |
| :--- | :--- | :--- |
| 状态 | 模式 / 守护 / 电量 / 热点 / 客户端；充电、温度三源、围栏三行 ✓✗ 加最后一次判定原文；网络与所有权；VPN 摘要；稳定性事件 | `ah status` / `api.sh stability` |
| 配置 | 13 组 64 个字段的图形编辑（枚举用分段按钮、布尔用开关、密码用密码框） | `vi config.conf` |
| 设备 | 客户端白名单/暂停/踢出、端口转发、流量统计、备份恢复、网络监控 | `clients.sh` / `portfwd.sh` / `stats.sh` |
| 关于 | 版本 / 仓库 / 日志（刷新、只看错误、实时跟随） | `ah log 200`、`ah log err` |

### 配置页怎么改文件

只替换你动过的那一行，尽量保留注释、顺序和其余内容。值使用 POSIX 单引号转义（`$`、反引号、`$(...)` 不会在 source 时展开）。保存流程：

1. 新内容写到 `/data/local/tmp/ah_webui.conf.new`（WebUI 用 base64 传，SSID 里的特殊字符不用转义）
2. `sh -n` 语法校验，不通过就放弃
3. 检查关键项还在：`MIN_BATTERY_LEVEL` / `GEO_CENTER_LAT` / `GEO_CENTER_LON` / `GEO_RADIUS_M` / `POLL_INTERVAL`
4. 备份为 `config.conf.bak.MMDDHHMMSS`
5. 覆盖 `config.conf`，提示重启守护

> 配置是守护启动时**一次性读取**的，所以必须重启才生效。页面上的「保存并重启」会一起做掉。

### 手工调用（排障用）

```bash
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh status'
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh clients'
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh vpn detect'
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh log 50'
```

### 打不开 / 点了没反应

| 现象 | 原因与处理 |
| :--- | :--- |
| 卡片上没有 WebUI 入口 | 模块被禁用、正在更新或待卸载时入口不存在；管理器版本过老也不认 `webroot` |
| 打开后白屏 | `webroot` 的权限 / SELinux context 被改过，重装模块让 `ksud` 重新设置 |
| 按钮点了没反应 | 页面脚本报错：管理器设置里打开「Web 调试」，电脑 `chrome://inspect` 连 `mui.kernelsu.org` 看 Console |
| 配置存不进去 | 页面会明确回显原因：语法检查失败 / 缺关键项 / 没收到文件 |

> WebUI 是纯增量：删掉 `webroot/` 就回到纯命令行，其它文件一行都不用改。

## 6.3 桌面图标与常驻通知

### 桌面图标

安装模块时 `customize.sh` 会装一个约 **21 KB** 的小组件（`companion/AutoHotspot.apk`，只有通知 + 前台服务权限）。
**不会自动弹「添加到主屏幕」**：应用抽屉里的「Kioku Hotspot」点开就是 WebUI（等价于 `sh tools/ui.sh`）。

| 想要桌面图标 | 做法 |
| :--- | :--- |
| 最省事 | 长按应用抽屉里的「Kioku Hotspot」拖到桌面（桌面图标就是 App 图标本身） |
| 钉一个快捷方式 | `su -c 'sh /data/adb/modules/auto_hotspot/tools/pin.sh'` → 系统弹窗点「添加」 |

**为什么必须 root**：管理器的 `WebUIActivity` 是 `exported=false`，第三方应用 `startActivity` 会被
`SecurityException: not exported` 拒（uid 2000 实测如此），只有 uid 0 能起。所以走图标这条路绕不开 root。
第一次点会提示「需要 root」并自动跳到管理器：**超级用户 → 给「Kioku Hotspot」打开开关**，之后就秒开。

> **踩坑记录（v1.9 修复）**：KernelSU Next 的 `WebUIActivity` **不解析 `kernelsu://` 深链**。
> 反编译 `onCreate` 可以看到它只读两个 extra：
> `getStringExtra("id")` 和 `getStringExtra("name")`，**少任何一个就 `finishAndRemoveTask()`** ——
> 表现就是"点开一闪就退回桌面"。正确调法：
>
> ```bash
> am start -n com.rifsxd.ksunext/.ui.webui.WebUIActivity \
>   --es id auto_hotspot --es name "Kioku Hotspot"
> ```

**要不要给这个 App root**：

| 想做的事 | 需要 root |
| :--- | :--- |
| 桌面图标 / 通知里的「打开 WebUI」 | 要（`am start` 一个非导出 Activity） |
| 通知上的「强制打开 / 退出强制」 | 要（跑 `tools/forceap.sh`） |
| 看状态、收通知、刷速率、改配置 | 不要（状态由守护进程广播过来） |

不想多一个 App 被授权 root，可以直接用管理器自带的 **模块卡片 → 创建 WebUI 快捷方式**：
那个快捷方式由管理器自己持有，天然有权限，不用 root。

**快捷方式 vs App 图标**：`requestPinShortcut` 只是为了"自动"把图标放桌面；App 本身就有 Launcher
入口，从应用抽屉拖到桌面效果完全一样。不想要自动添加，就把 `customize.sh` 里 `PinActivity` 那行删掉。

| 情况 | 处理 |
| :--- | :--- |
| 想要桌面图标 | 安装不会自动加：从应用抽屉拖，或 `su -c 'sh /data/adb/modules/auto_hotspot/tools/pin.sh'` |
| 提示需要 root | 管理器 → 超级用户 → 打开「Kioku Hotspot」的开关 |
| 不想要图标 | `pm uninstall com.kiokunominamo.autohotspot`（卸载模块时 `uninstall.sh` 也会清） |

### 常驻通知（原生，不依赖 Termux:API）

守护每轮（默认 30s）调用 `notify.sh tick`；2.08 起由它判断是否需要刷新：热点开启时最多每 60s 刷新一次（状态/客户端数/VPN/倒计时分钟桶变化立即刷新），**热点未开启时只发一次静态待机状态，之后完全不刷新通知**（不调用 `am`）。通知由前台服务 `com.kiokunominamo.autohotspot/.StatusService` 用 `Notification.Builder` 画：

```
强制模式 · 1 台
↓ 249 B/s    ↑ 501 B/s
────────────────────────
wlan2 · 客户端 1 台 · VPN tun0
↓ 下载 249 B/s    ↑ 上传 501 B/s
电量 80% · 电池 36.4℃
[打开 WebUI] [退出强制]
```

倒计时强制时标题追加 `· 剩 N 分`，正文追加 `自动关闭：约剩 N 分钟`（en/ja 各自本地化）；
热点关闭时显示静态 `热点待命 / Hotspot standby`，只保留「打开 WebUI」「强制打开」两个按钮，
不显示电量/速率等动态数据。待机通知带 `standby=1` 标记，`StatusService` 在待机期间不再按
“10 分钟无更新”自我退出，因此这条静态通知会一直保留；热点重新开启后恢复原有看门狗与刷新。

| 数据 | 来源 |
| :--- | :--- |
| 客户端数 | `iw dev <ap> station dump` 计数 |
| ↓ 下载 / ↑ 上传 | `/sys/class/net/<ap>/statistics/{tx,rx}_bytes` 两次采样平均（30s 窗口） |
| 电量 / 温度 | sysfs |
| VPN | `ip rule` 里 20400/20500 的规则数 |

方向：`tx` = 手机发给客户端（客户端「下载」），`rx` = 客户端发来（客户端「上传」）。第一次采样没有
基线，显示 `—`，下一轮才有数。

按钮全部在 App 内处理（`ActionReceiver` + `su`），**不经过 Termux**，因此不需要 `allow-external-apps`。
通知权限由 `customize.sh` 用 `pm grant` + `appops` 预授权，正常不会弹窗。

实现上通知由一个**前台服务**（`StatusService`）持有：ColorOS 会把后台 App 冻住，普通广播根本到不了
（实测 `numEnqueuedByApp=6 / numPostedByApp=1`），前台服务进程不会被冻，通知才刷得动。服务 10 分钟
收不到新状态会自己退出，避免模块停用后留下一条过期通知。

### 系统那条热点通知去哪了

系统通知（`pkg=android`、channel `TetherNotification`、ongoing、uid 1000）**删不掉**：通知监听器不能
取消 ongoing；改渠道 importance 的 hidden API 被系统拦（实测 `NoSuchMethodException`）。所以这里用
`cmd notification snooze` 每轮续期（1 小时）把它压下去。

```bash
# 关掉这个行为（两条并存）
# config.conf: NOTIFY_HIDE_SYSTEM=0 然后 ah restart

# 立刻恢复系统通知
cmd notification unsnooze '0|android|0|null|1000'

# 手动发/撤我们的通知
su -c 'sh /data/adb/modules/auto_hotspot/tools/notify.sh tick'
su -c 'sh /data/adb/modules/auto_hotspot/tools/notify.sh off'
```

副作用：系统那条只是"被延后"，仍能在下拉通知的「已延后」区里找到；热点开关的一瞬间可能闪一下
（下一个轮询周期会被重新 snooze）。要真正删掉只能上 hook（Vector / LSPosed）或通知拦截（Thanox）。

## 6.4 多语言（中文 / 日本語 / English / Español + 拉丁语覆盖）

App / 通知 / 模块描述跟随**系统语言**（`settings get system system_locales` 的第一条，退到 `persist.sys.locale`）；
WebUI 首次也跟随系统语言，之后可用顶栏语言按钮在五种界面语言间手动切换：

| 位置 | 机制 | 改语言的方法 |
| :--- | :--- | :--- |
| App 名称 / Toast / 通知渠道名 | Android 资源 `values` / `values-zh` / `values-ja` | 系统语言，或系统设置里给这个 App 单独指定语言 |
| 常驻通知正文 | `tools/notify.sh` 里三套模板 | 同上；也可 `AH_LANG=ja sh tools/notify.sh tick` 手动指定 |
| 模块卡片描述 | `tools/l10n.sh` 写 `ksud module config override.description` | 同上；开机会自动刷新 |
| WebUI | 顶栏「语言」按钮：中文 / 日本語 / Español / Latina / English | 初始跟随系统；点按钮按 中文 → 日本語 → Español → Latina → English 循环，记在 localStorage（`auto` 不再是独立一档，系统英文时不再出现 English → 中文 → English 的重复） |

```bash
# 看当前判定成什么语言
sh /data/adb/modules/auto_hotspot/tools/l10n.sh lang

# 强制某种语言（调试用，也适用于通知和模块描述）
AH_LANG=ja sh /data/adb/modules/auto_hotspot/tools/notify.sh tick
AH_LANG=zh sh /data/adb/modules/auto_hotspot/tools/l10n.sh desc
```

> 更新 WebUI 后如果界面还是旧的：管理器的 WebView 会缓存页面。清一下再开：
>
> ```bash
> su -c 'rm -rf /data/data/com.rifsxd.ksunext/app_webview/Default/Cache'
> su -c 'am force-stop com.rifsxd.ksunext'
> ```
>
> （管理器包名换成你自己的；缓存目录是 `app_webview/Default/Cache`。）

顶栏调色板按钮 = **主题：跟随系统 / 浅色 / 深色**（记在 localStorage）。强制浅色时整页会变浅，
但状态栏那一条是管理器窗口自己的背景（不在 WebView 里），页面改不了。

WebUI 的翻译是**渲染后对文本节点做替换**（中文是源文，`DICT` / `RULES` 的 en/ja/es 三列负责精确匹配与动态串；
拉丁语 `la` 是 `latin.js` 的整句覆盖层，未收录时回落英文）。运行日志卡（关于页）的英文日志通过 `LOG_RULES`
反向翻成中文 / 日文 / 西语（`trLog` 第 3 列），拉丁语按覆盖层尽量翻、未命中保留英文。

---
