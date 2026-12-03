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

### 9.3 为什么口令不进代码

`keystore.jks` 一旦泄露，任何人都能拿你的身份签 APK、伪造"官方更新包"。仓库里同样不应出现 `storepass xxx` 这类明文——这正是本项目早期版本犯过的错，现已改为环境变量。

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
以及切页后的 `控制页卡片: 5 | 开关: 1 | 按钮: 7`。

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
