# 75. 桌面组件品牌迁移：Kioku Hotspot / com.kiokunominamo.autohotspot

> [← 返回文档索引](README.md) · [← 74 2.03 审计与 main 合并](74-audit-and-merge.md)
>
> 2026-12-21 夜–12-22 00:xx（版本 **2.04**，`versionCode=204`）：桌面组件（companion app）包名从 `com.m.autohotspot` 改为 `com.kiokunominamo.autohotspot`；应用名改为 **Kioku Hotspot**；WebUI About 名称 **Kioku Hotspot**、副标题 **An Auto Hotspot Trigger.**

## 1. 改动清单

### 1.1 包名（全链路）

| 位置 | 改动 |
| :--- | :--- |
| `companion/AndroidManifest.xml` | `package="com.kiokunominamo.autohotspot"`；广播 action `com.kiokunominamo.autohotspot.STATUS` / `.CANCEL` |
| `companion/src/com/kiokunominamo/autohotspot/*.java` | 8 个 Java 文件迁目录并改 `package`；`StatusReceiver` 两个 action 常量；`Shell.MODULE_NAME = "Kioku Hotspot"` |
| `companion/src/com/m/` | 旧目录删除（无残留） |
| `tools/notify.sh` | `PKG=com.kiokunominamo.autohotspot`（`am start-foreground-service` / `am broadcast -p` 全走 `$PKG`） |
| `tools/pin.sh` | `am start -n com.kiokunominamo.autohotspot/.PinActivity` |
| `tunshare.sh` | `SB_COMPANION_PKG` 默认/回退 → 新包名（`SB_UID=companion` 时解析新包 UID） |
| `tools/proxy_keepalive.sh`、`tools/stabilityd.sh` | 过滤列表加入新包名（保留旧包名作 legacy 过滤，避免升级过渡期误选） |
| `customize.sh` | `PKG` 新包；`LEGACY_PKG=com.m.autohotspot`；新包装好并授权后，如旧包仍在 → 停旧 FGS、撤旧 deviceidle 白名单、`pm uninstall` 旧包（升级不出现两个图标/旧通知） |
| `uninstall.sh` | 循环清理新包 + 旧包（whitelist 与 `pm uninstall`） |
| `tests/test_vpn_absent.sh` | 假 `pm list packages` 输出新包名 |
| `docs/03-operations.md` | 包名/应用名/模块名/`--es name` 更新为 Kioku Hotspot / 新包 |

### 1.2 应用名 / 应用内品牌

- `companion/res/values{,-zh,-ja}/strings.xml`：`app_name`、`shortcut_short` 全部 **`Kioku Hotspot`**（品牌名不随语言翻译；系统语言三语都显示同一品牌）；`shortcut_long` = **`Kioku Hotspot WebUI`**（钉到桌面的 WebUI 快捷方式）。
- `OpenUiActivity` / `PinActivity` 的 root 提示与 toast 中「自动热点」→ **Kioku Hotspot**（英文/中文提示里的应用名一致）。
- `companion/build.sh` 的 keystore `-dname` → `CN=Kioku Hotspot`（**APK 文件名仍沿用 `AutoHotspot.apk`**，不破坏 `customize.sh`/`tools/package.sh`/文档路径；新包名是全新应用身份，首版 1.0，同日首字母大写修正版 **1.1 / versionCode 2**）。
- `Shell.MODULE_NAME` → `Kioku Hotspot`（点图标拉起 KernelSU WebUIActivity 的 `--es name` 标题）。
- **同日修正（用户要求）**：应用名/模块名首字母大写——`kioku hotspot` → **`Kioku Hotspot`**（Title Case；三语 `app_name`、快捷键、toast、`Shell.MODULE_NAME`、`module.prop name`、About fallback/DEMO 全部一致）。APK 1.0 → **1.1（versionCode 2）** 重编，`pm install -r` 同签名覆盖。

### 1.3 About

- `module.prop`：`name=Kioku Hotspot`（About 的 `name` 由 `do_about` 从 module.prop 读取；KernelSU 模块列表/WebUI 的 `--es name` 也随之更新。README/项目标题仍保留 *Auto Hotspot Trigger* 作为项目名）。
- `webroot/api.sh do_about`：新增 `kv tagline "An Auto Hotspot Trigger."`。
- `webui/src/app.js` About 页 hero：
  - 名称：`${a.name || 'Kioku Hotspot'}`；
  - 副标题：`${a.tagline || 'An Auto Hotspot Trigger.'}`（替换原来的中文一句话说明）；
  - `DEMO_ABOUT`：`name: 'Kioku Hotspot', tagline: 'An Auto Hotspot Trigger.'`。
- WebUI 重建：旧 bundle `index-D-kBUXdO.js` 删除 → 新 **`index-BxQjkQGh.js`**（`webroot/index.html` 已更新）；check-schema 114 键 / check-i18n / smoke 通过。
- `aboutCard`（配置页底部的关于卡片）保持版本/作者/仓库；完整名称+副标题在 About 页。

## 2. APK 构建与签名

- 环境：本地 Windows Android SDK（`build-tools/36.0.0` 的 `aapt2`/`d8`/`apksigner`、`platforms/android-37.0/android.jar`）+ JDK 25（`javac --release 8`）；Termux 里的 `build-tools` 是 x86_64，设备本机没有可用 aapt2，因此**在 PC 上构建**。
- 用**复用旧签名密钥** `sb-companion/keystore.jks`（alias `ah`；口令来自本机保存的 `auto_hotspot-keystore-password.txt`，不打印/不入库）签名；证书 DN 仍为旧 `CN=Auto Hotspot`（key 未换，保持与旧包同一签名身份；新包名本来也是新身份）。
- 产物：`companion/AutoHotspot.apk`（**21,092 bytes**；APK 仍被 `.gitignore` 忽略，不入库）。旧的 `companion/AutoHotspot.apk.idsig` 属于旧 APK，已删除（新 APK 由 `apksigner` 重新生成 idsig 留在临时构建目录，不入库/不装机）。
- `aapt2 dump badging` 核对（最终 1.1）：
  - `package: name='com.kiokunominamo.autohotspot' versionCode='2' versionName='1.1'`
  - `application-label:'Kioku Hotspot'` / `-zh:'Kioku Hotspot'` / `-ja:'Kioku Hotspot'`
  - `launchable-activity: com.kiokunominamo.autohotspot.OpenUiActivity`。

## 3. 真机安装与验证（2026-12-22 00:08–00:27）

- 部署：`module.prop`（`name=Kioku Hotspot`、`version=2.04`、`versionCode=204`）、`bin/ah-netd 2.04`、所有改动的脚本、`webroot`（新 bundle）、`companion/AutoHotspot.apk`（21,092B）已落到 `/data/adb/modules/auto_hotspot/`；`webroot/api.sh about` 输出：
  - `name=Kioku Hotspot`、`tagline=An Auto Hotspot Trigger.`、`author=kioku-no-minamo`、`version=2.04 (2026-12-21)`；新 bundle 含 tagline/name。
- 应用替换：
  - 停旧通知服务、撤旧 whitelist、`pm uninstall com.m.autohotspot` → **Success**；
  - 首版 1.0：`pm install -r AutoHotspot.apk` → **Success**；`dumpsys package`：`versionName=1.0`、`firstInstallTime=2026-12-22 00:08:28`；`pm path old` 为空、`pm path new` 存在；
  - 新包 UID `u0_a514`；`pm grant POST_NOTIFICATIONS` + `cmd appops set ... POST_NOTIFICATION allow`（appops 读出 allow）；`dumpsys deviceidle whitelist` 含 `user,com.kiokunominamo.autohotspot,10514`；
  - `resolve-activity LAUNCHER` → `com.kiokunominamo.autohotspot/.OpenUiActivity`。
- **00:26 首字母大写修正（1.1 / versionCode 2）**：部署 `module.prop name=Kioku Hotspot`、新 bundle `index-BxQjkQGh.js`、新 APK（21,092B）；`pm install -r` → **Success**；`dumpsys package`：`versionCode=2`、`versionName=1.1`、`lastUpdateTime=2026-12-22 00:26:06`、`firstInstallTime=2026-12-22 00:08:28`（同包覆盖，不清数据）；`notify.sh tick` → 新 PID **16444**、`isForeground=true`、通知仍 pkg=新包 id=40001；`webroot/api.sh about`：`name=Kioku Hotspot`、`tagline=An Auto Hotspot Trigger.`；新 bundle 含 `Kioku Hotspot`/tagline。
- 通知/广播链路（新包）：
  - `sh tools/notify.sh tick` → 进程 `15997 u0_a514 com.kiokunominamo.autohotspot`（1.0 首装；1.1 覆盖后 PID 16444）；
  - `dumpsys activity services`：`ServiceRecord ... com.kiokunominamo.autohotspot/.StatusService`、`isForeground=true foregroundId=40001`；
  - `dumpsys notification --noredact`：`NotificationRecord ... pkg=com.kiokunominamo.autohotspot ... id=40001`、`opPkg=new`、icon 新包资源；旧包通知不再出现；
  - 说明：新包 = 新 UID，KernelSU **root 授权需用户首次点图标时重新允许**（旧包的授权随卸载消失；`OpenUiActivity` 提示已改为 Kioku Hotspot）。
- 设备其它状态（00:12–00:27）：`force=1 ap=1 clients=1`，`audit: in sync`、netctl ok；00:09–00:12 及 00:16–00:22 VPN/上游连接出现抖动：短暂 VPN down → fail-open 直连兜底 → 自动恢复，伴随 DNS 探针失败/dnsmasq 重启（截至 00:22 `dns_restarts_today=41 / 1h=41 / dns_alert=1`，未清 alert、按约定不动；`vpn=partial`、`netctl mode=tun`）。与换包无直接关系（`sb_uid=0`、app 无网络路径改动）；模块 fail-open/audit 正常。00:26 更新后复核：`vpn=on`、`netctl ok mode=tun`、`audit in sync`。
- 旧桌面快捷方式（`auto_hotspot_webui`）随旧包卸载消失，需要时可重新拖图标/`tools/pin.sh`。
- **注意**：`customize.sh` 升级路径本次未重跑安装器（直接做了等价的手动替换）；它包含新包安装 + 旧包清理逻辑，静态/测试覆盖，真机可按「安装模块 zip」再演练。

## 4. 测试 / CI

- 新增 `tests/test_companion_rebrand.sh`：**64/0** —— manifest/包路径/8 个 Java package、action 常量、三语 strings、toast、Shell/Quick 名称、notify/pin/tunshare/proxy/stabilityd/customize/uninstall/test_vpn_absent 消费方、legacy 清理、module.prop name、About API tagline、app.js/fallback/DEMO、bundle、sh -n、旧包名仅保留在 legacy 清理/过滤（5 行）。
- 相关：`test_vpn_absent` 29/0、`test_webui_schema` 25/0、`test_cpu_loop_fixes` 118/0、`test_save_validate` 29/0、`test_manifest` 190/0、`test_features` 54/0、`test_ownership` 69/0；WebUI check-schema/i18n/build/smoke 通过。
- **WSL 全量 49 文件 / 6652 断言 / 0 失败**；CI 49 files / ~6652。
- 设备 manifest（加 docs/75 后）：**178 files**、buildId `204-20261221T161500Z-nogit`、`manifest verify ok=1`、`manifest status ok=1`、integrity ok=1。

## 5. 边界 / 残留

- 包名变更 = 新应用身份：旧快捷方式、旧 root 授权、旧通知渠道不再继承；新包首次点图标需在 KernelSU 重新允许 root（通知/状态服务不依赖 root 授权，装好即可工作）。
- `customize.sh` 的旧包清理只在**新包安装成功且旧包仍在**时执行；若设备从未装过旧包或已卸载则跳过。`uninstall.sh` 新旧两包都清（兼容）。
- APK 文件名 `AutoHotspot.apk`、快捷方式 ID `auto_hotspot_webui`、模块 id `auto_hotspot`、广播 action 以外的大部分内部标识未改；项目 README 标题/仓库名/模块 id 仍为 Auto Hotspot / kioku-hotspot。
- About 副标题固定英文 `An Auto Hotspot Trigger.`（用户指定）；不做 zh/ja 翻译；About 页原来的中文功能说明句被副标题替换。
- 旧文档/历史记录中的旧包名 `com.m.autohotspot` 未逐一回写（除 `docs/03-operations` 操作文档与 README 应用名）；升级后以新包名为准。
- 设备端 `customize.sh` 升级安装器未真机重跑（见 §3）；新包安装流程已手动等价验证。
