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
