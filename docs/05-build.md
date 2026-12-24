# 重新编译组件

> [← 返回 README](../README.md) [← 技术要点与踩坑](04-internals.md) [常见问题 / 隐私 / 兼容性 →](06-faq.md)

---

## 8. 重新编译 GetLoc.dex

源码为**纯反射**实现，编译时**不需要 `android.jar`**，只需要 JDK 和 `d8`。

### 8.1 源码 GetLoc.java

源码见仓库内 **`src/getloc/GetLoc.java`**（约 179 行，纯反射实现）。

> 旧版（约 106 行）保留在 `src/getloc/legacy/GetLoc-v1.java` 备查，**不要**再用于构建。

编译后即得 `getloc/classes.dex`；当前入库的 dex 即由此源码按 §8.2 命令产出，MD5 已核对一致。
单文件即可编译，见 §8.2 / §8.3。

### 8.2 编译（Termux 或 PC 均可）

```bash
# Termux 里安装工具
pkg install openjdk-17 d8      # 或 pkg install openjdk-21 d8

# 在模块根目录执行；源码取自 src/getloc/GetLoc.java
# 编译 + 转 dex
javac --release 8 -nowarn -d out/ src/getloc/GetLoc.java
d8 --release --min-api 30 --output out/ out/GetLoc.class

# 部署
su -c 'cp out/classes.dex /data/adb/modules/auto_hotspot/getloc/classes.dex && chmod 644 /data/adb/modules/auto_hotspot/getloc/classes.dex'
su -c 'cp /data/adb/modules/auto_hotspot/getloc/classes.dex /data/local/tmp/getloc.dex && chmod 644 /data/local/tmp/getloc.dex'
```

PC 上用 Android SDK 的 `d8` 同样可行（`/opt/android-sdk/build-tools/<ver>/d8`）。

### 8.3 只看单文件即可，不要引入 android.jar

`GetLoc.java` 全部使用反射，**不要** `import android.*`，否则需要 `android.jar` 且会因 `ActivityThread` 属隐藏 API 而编译失败。

---

## 9. 重新编译桌面组件 AutoHotspot.apk

构建脚本为 `companion/build.sh`，产物是 `companion/AutoHotspot.apk`（约 21 KB）。
注意 `*.apk` 与 `*.jks` 都在 `.gitignore` 里，所以**从仓库 clone 下来是没有现成 APK 的**，需要自己编译一次；否则安装模块时 `customize.sh` 会跳过桌面图标（不报错，只是没有图标）。

### 9.1 依赖

```bash
pkg install aapt2 d8 apksigner openjdk-17
```

另外需要一个 `android.jar`，用 `ANDROID_JAR=/path/to/android.jar` 指定，默认在 `../android.jar` 找。

### 9.2 签名口令：环境变量 `KS_PASS`

密钥库 `companion/keystore.jks` 不入库，口令也不写在脚本里，一律通过 `KS_PASS` 传入：

```bash
# 情况一：目录下已有 keystore.jks（比如从自己的备份恢复）
#         必须给对口令，否则签出来的 APK 签名不同，系统会当成另一个应用，覆盖安装失败
KS_PASS='你的口令' ./build.sh

# 情况二：首次构建（没有 keystore.jks）
#         不给 KS_PASS 就自动随机生成一个，并打印到屏幕上
./build.sh
```

随机生成的口令只打印一次，务必自己保存。丢了就只能重新生成密钥库，届时 APK 签名全变，升级安装要先卸载旧组件。

### 9.3 密钥库只留在本地仓库

`companion/keystore.jks` 已在 `.gitignore` 里，也**不会**随模块装进
`/data/adb/modules/auto_hotspot/`（`tools/package.sh` 会主动拦掉，见 §11）。

因此**不要在设备上的模块目录里跑 `build.sh`**：那里没有 keystore，脚本会按
「首次构建」随机生成一把新的，签出来的 APK 签名就变了，覆盖安装会失败
（得先卸载旧组件，通知和图标都会重置）。要重新编译请回到仓库里做。

> 1.21 时期曾把整个 `companion/` 目录（含私钥）拷进模块目录，而且权限是 `644`
> ——私钥不该出现在运行时目录。现已清理，测试机上核过 `find` 无残留。

> **2026-12-03 换过一次密钥。** 为了给桌面名字加中/日/英三份资源，需要重编 APK，
> 但原口令早已不在手上，于是生成了一把新的 JKS（`alias ah`，RSA 2048，有效期 100 年），
> 并且**先 `pm uninstall` 再装**（签名变了，`pm install -r` 会失败）。
> 副作用：桌面钉的快捷方式消失（重新拖一次即可）、KernelSU 的 root 授权按 UID 走，
> 需要重新点一次「允许」。新口令不进仓库，本机只留了一份 `600` 权限的文本；
> 密钥本体在 `companion/keystore.jks`（不入库），另有一份副本放在仓库外留档。

### 9.4 为什么口令不进代码

`keystore.jks` 一旦泄露，任何人都能拿你的身份签 APK、伪造"官方更新包"。仓库里同样不应出现 `storepass xxx` 这类明文——这正是本项目早期版本犯过的错，现已改为环境变量。

---

### 9.5 桌面显示的名字（2.04 起统一品牌 Kioku Hotspot）

应用名（桌面图标下方那一行）和钉到桌面的快捷方式名都来资源，三份；**2.04 起三语都显示同一品牌**：

| 目录 | 语言 | `app_name` |
| :--- | :--- | :--- |
| `res/values/` | 英文（兜底） | Kioku Hotspot |
| `res/values-zh/` | 简体中文 | Kioku Hotspot |
| `res/values-ja/` | 日本語 | Kioku Hotspot |

`values/` 必须是**英文**：系统语言既不是中也不是日时（法语、俄语……）就落到它，
不会被中文糊一脸。`values-zh` / `values-ja` 仍保留，方便以后做本地化；当前品牌名不翻译。
快捷方式：`shortcut_short=Kioku Hotspot`、`shortcut_long=Kioku Hotspot WebUI`。

`PinHelper` 里快捷方式的 `shortLabel` / `longLabel` 也改成
`getString(R.string.shortcut_short/long)`，否则钉出来的图标还是写死的中文名。

**2.04 的包名/About 变更**：包名 `com.m.autohotspot` → `com.kiokunominamo.autohotspot`；
`module.prop name=Kioku Hotspot`；About 副标题 `An Auto Hotspot Trigger.`（`webroot/api.sh do_about`
的 `tagline` + `webui/src/app.js`）。详见 [docs/75](75-companion-rebrand-kioku-hotspot.md)。
升级安装时 `customize.sh` 会自动清理旧包 `com.m.autohotspot`（旧快捷方式/root 授权会重置）；
`uninstall.sh` 新旧两包都清。

**构建环境提示**：2.04 构建时设备 Termux 里的 `android-sdk/build-tools/*/aapt2` 为 x86_64（无 qemu），
无法直接跑 `build.sh`；本次改在 PC 上用 Android SDK `build-tools/36.0.0`（`aapt2`/`d8`/`apksigner`）+
`platforms/android-37.0/android.jar` + JDK 构建，并用旧 keystore（alias `ah`）签名。APK 文件名仍为
`AutoHotspot.apk`；旧 `AutoHotspot.apk.idsig` 已删除（不入库/不装机）。

改完必须**重编 APK 并重新安装**（`pm install -r` 要求签名一致，见 §9.2）。
只改 `res/` 不重编，桌面上不会有任何变化。

---

## 10. 重新编译 WebUI

1.22 起 WebUI 不再是单文件 HTML，而是 **Vite + Lit + `@material/web`** 的构建产物。

### 10.1 目录约定

| 路径 | 角色 |
| :--- | :--- |
| `webui/src/` | **源码**，改界面只动这里 |
| `webui/index.html` | 源码侧入口模板 |
| `webroot/` | **产物**，模块实际加载的目录，随仓库入库 |
| `webui/tools/clean-assets.mjs` | 构建后清理「上一版残留的哈希文件」 |

`vite.config.js` 里 `outDir: '../webroot'` + `emptyOutDir: false`：产物直接写进 `webroot/`，
同时**不会清空目录**——因为 `webroot/api.sh`（后端）就躺在旁边，清空会把它一起删掉。
所以清理由 `clean-assets.mjs` 负责：它只删 `assets/` 下「名字带 8 位以上哈希、且没有被
新 `index.html` 引用」的 `js/css/map`，其它文件一概不碰。

### 10.2 构建

```bash
cd webui
npm install          # 首次；已在 node_modules 里的话可跳过
npm run build:mod    # = vite build && node tools/clean-assets.mjs
```

- Node 需要 ≥ 20（实测 v26.13.1 / npm 12.2.3）
- 成功时尾部会打印 `✓ built in …`，随后是 `无残留` 或 `删除残留: …`
- 产物共三个文件，全部入库：

```
webroot/index.html
webroot/assets/index-<hash>.js
webroot/assets/style-<hash>.css
```

哈希由内容决定，**同样的源码重复构建哈希不变**，所以 `git status` 干净即说明产物与源码一致。
改了源码就会得到新哈希，此时必须把新旧文件一起提交（`clean-assets.mjs` 已删掉旧的那对），
否则模块包里会多带一份永远不会被加载的死代码。

### 10.3 构建期警告

```
/internal/colors.css doesn't exist at build time, it will remain unchanged to be resolved at runtime
/internal/insets.css  doesn't exist at build time, …
```

这是**预期**的：这两条 `<link>` 由 KernelSU 管理器在运行时注入（Monet 动态取色 / 安全区），
构建机上当然没有。`webui/src/tokens.css` 里有兜底值，直接用浏览器开 `webroot/index.html` 也不会崩。

### 10.4 冒烟测试

没有真机也能验证渲染是否正常（happy-dom 无头跑一遍真实产物）：

```bash
cd webui
node smoke.mjs
```

正常输出应包含 `根节点: app-root`、`底部导航项: 5`、`卡片数: 4`、`状态大字: …`，
以及切页后的 `配置页卡片: 3 | 开关: 2 | 按钮: 3`。

> 过程中刷屏的 `REJECT: Failed to execute 'dispatchEvent' … parameter 1 is not of type 'Event'`
> 是 happy-dom 对 `@material/web` 自定义事件派发的兼容性噪音，**不是**本项目的 bug，忽略即可。

### 10.5 验证构建产物与源码一致

```bash
cd webui && npm run build:mod && cd .. && git status --short
# 没有任何输出 = 入库的 webroot/ 正是当前源码的产物
```

### 10.6 改完之后怎么生效

- 走模块包安装：重新打包刷入（`customize.sh` 会把 `webroot/` 一起带过去）
- 不想重刷：把目录同步到设备再重启管理器

```bash
su -c 'cp -r webroot/. /data/adb/modules/auto_hotspot/webroot/'
# 然后从管理器重新打开 WebUI（页面本身会重新拉资源，无需重启守护）
```

守护进程不用重启——WebUI 只读状态、把动作转给已有脚本，改界面不影响判定逻辑。

---

## 11. 打包成刷入用的 zip

```bash
sh tools/package.sh                 # → auto_hotspot.zip（已被 .gitignore 忽略）
sh tools/package.sh /tmp/ah.zip     # 指定输出路径
```

打包走**白名单**，只收集运行时文件：`module.prop`、六个根脚本、`config.conf.example`、
`portfwd.conf`、`tools/`、`webroot/`、`portal/`、`getloc/`、`tether/`，外加
`companion/AutoHotspot.apk`（没有就打印提示并跳过，模块本身照常工作）。

以下内容**永远不进包**：

| 排除项 | 原因 |
| :--- | :--- |
| `config.conf` | 8 位小数坐标 + 热点密码 |
| `clients.allow` | 白名单 MAC 列表 |
| `*.jks` / `*.keystore` | 签名私钥，`companion/keystore.jks` 只该留在本地仓库 |
| `docs/` `src/` `webui/` `legacy*/` `.git/` | 开发侧内容，不是运行时依赖 |

打包前脚本会扫一遍暂存区，命中上表任一模式就**直接失败且不产出 zip**：

```
!! 暂存区里出现敏感文件，已中止打包：
     /data/data/com.termux/files/usr/tmp/tmp.xxx/tools/foo.jks
```

这条闸是为了不再重演 1.21 时期的做法——当时是把整个 `companion/`
目录（连 `keystore.jks` 一起）拷进了 `/data/adb/modules/auto_hotspot/`，
签名私钥就这么躺在模块目录里。用脚本打包不会有这个问题；**手工 zip 时请自己确认**。

刷入：

```bash
su -c '/data/adb/ksu/bin/ksud module install ./auto_hotspot.zip'
```

KernelSU Next 会把包解到 `/data/adb/modules_update/<id>/`、在那里跑 `customize.sh`
（保留 `config.conf` / `clients.allow` / `portfwd.conf`），**重启后才生效**。
所以刷完别急着看 WebUI，先重启；`/data/adb/modules_update/` 里的内容想看也可以直接看，
那就是重启后会生效的东西。

---

## 12. 部署前后的冒烟测试

任何改动在**正式部署到手机**之前，先跑一遍 `tools/smoke.sh`（只读，不改任何东西）：

```bash
# 部署前：对暂存目录做静态检查（语法 / 文件完整性 / 配置可解析 / WebUI 资源引用）
sh tools/smoke.sh --root /data/local/tmp/ah-stage

# 部署后：加上运行时一致性检查
su -c 'sh /data/adb/modules/auto_hotspot/tools/smoke.sh --live'
```

退出码 0 = 全过。部署前的检查至少覆盖本次改到的脚本；WebUI 有改动还要
`cd webui && npm run build:mod && node smoke.mjs`。

`--live` 检查的是「纸面之外」的东西：守护是否在跑、`ah_net/dns.pid` 指向的
是否真的是 dnsmasq、DNS 劫持目标（`192.168.1.1:5353`）是否真的有监听、
dnsmasq 有没有在空转、VPN 共享的 `ip rule 20400/20500` 是否齐全。

> 为什么加 `--live`：2026-12-06 的热点断网事故是 `dns.pid` 跨重启被别的进程
> 复用，netmon 以为代理还活着（永远不启动 dnsmasq），vpnshare 又把客户端 DNS
> 指向没人监听的 5353 —— `sh -n` 一条都查不出来，但 `--live` 的前三项会直接
> 报红。改 DNS/守护相关代码时，这一关不能省。

---

### 10.7 安全区：顶栏被状态栏 / 挖孔遮挡

WebUI 一旦请求 `/internal/insets.css`，管理器就会把 WebView 切成 **edge-to-edge**
（WebView 自己不再留 padding），真实内边距只通过 `--safe-area-inset-top/bottom/left/right`
给出；`--window-inset-*` 是同一组值的别名（MMRL / WebUI-X 用后者）。

所以规则是：

- ✅ 用 `var(--safe-area-inset-top, 0px)`，本项目统一收在 `tokens.css` 的变量链里
- ❌ 别直接用 `env(safe-area-inset-top)` —— **Android WebView 里它恒为 0**

1.22 初版就踩了两个坑，而且是叠加的：

1. 新增了 `<link rel="stylesheet" href="/internal/insets.css">` —— 这一请求本身就是
   「开启 edge-to-edge」的开关，WebView 从此不再自己留 padding；
2. 同一版把 `--top-inset` 写成了 `env(safe-area-inset-top, 0px)`，而它在 WebView 里是 0。

结果顶栏（64px）从 y=0 开始画，被状态栏和前置摄像头的挖孔压掉一截。对比一下：1.21 的
单文件版**没有**请求 insets.css，WebView 自带 padding，所以看着是正常的——这也是为什么
问题只在「更新之后」出现。

反过来说，如果哪天不想自己做安全区，把那条 `<link>` 删掉就退回 WebView 自带 padding 的
模式；代价是顶栏底色铺不到状态栏，观感差一截。要走 edge-to-edge 就必须消费变量。

现在 `tokens.css` 的取值顺序是

```
管理器 --safe-area-inset-*  →  管理器 --window-inset-*  →  env()  →  0px
```

`smoke.mjs` 末尾加了断言：`--top-inset` / `--bottom-inset` 一旦不再引用
`--safe-area-inset-*`，或者退化成直接依赖 `env()`，冒烟测试会报 `✗` 并以非零码退出。

## 13. sing-box 二进制（热点中转用）

`bin/sing-box` **不入库**（`.gitignore`），打包或本机调试前先下载：

```sh
sh tools/fetch-singbox.sh            # 默认 1.14.8
sh tools/fetch-singbox.sh 1.14.8
```

- 必须用 **musl 静态版**：官方 `linux-arm64` 普通包是 glibc 动态链接，Android 的 Bionic
  没有 `/lib/ld-linux-aarch64.so.1`，解出来直接 `not found`。
- 脚本会 `strip`（约 83 MB → 47 MB）并执行 `sing-box version` 自检；跑不起来会报错退出。
- 想更小可以从 Termux 复制 `$PREFIX/bin/sing-box`（`-s -w` 编译，约 47 MB）。
- 设备上装在 `/data/adb/modules/auto_hotspot/bin/sing-box`；升级会覆盖，
  `tunshare.sh` 的 `heal()` 会从 `/data/adb/tunshare.bak/` 恢复。

## 14. 编译 sbwrap（降权启动器）

`bin/sbwrap` 只有 8 KB，源码是 `src/sbwrap.c`；仅在 `SB_UID != 0` 时用到：

```sh
sh tools/build-sbwrap.sh             # 自动找 cc / clang / gcc
CC=clang sh tools/build-sbwrap.sh
```

Termux 里先 `pkg install clang`。脚本会 strip 并打印 usage 自检。
它做的三件事：`PR_SET_KEEPCAPS` → `setgid(vpn)` / `setuid(N)` → `capset` 只留
`CAP_NET_ADMIN` + ambient，让降权后的 sing-box 仍能 `TUNSETIFF`。

## 15. 发布包（tools/build-release.sh）

```sh
sh tools/build-release.sh 1.14.8
```

四步：① 确保 `bin/sing-box` 就位（缺则下载）；② 调 `tools/package.sh` 按白名单打包；
③ 校验 zip 里有 `bin/sing-box`、`tunshare.sh`、`conf/singbox.json`、根 `LICENSE`、
`LICENSES/*`（含第三方与前端许可全文）、`THIRD-PARTY.md`，且**不含**
`config.conf` / `clients.allow` / 签名密钥；
④ 生成 `dist/SHA256SUMS`。产物在 `dist/`，可直接发布。
