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
