# 版本控制与提交历史说明

> [← 返回 README](../README.md) [← 热点流量走 VPN](12-vpn-share.md) [跨 ROM / 跨设备兼容性 →](14-portability.md)

---

## 13.1 为什么有这篇

本项目最初**没有纳入版本控制**。开发过程中靠手工复制 `.bak.月日时分` 文件留档，累计散落了多份这样的备份（`daemon.sh.bak.*`、`config.conf.bak.*`、`README.md.bak.*` 等）。

2026-11-29 才正式 `git init`，并把历史补建为一条**按真实修改时间排列**的提交序列。

这篇文档说明这条历史是**怎么来的**，免得以后（包括自己）看到密集的提交时觉得奇怪。

## 13.2 提交时间的来源

补建历史时，每个提交的时间戳取自**该文件真实的 `mtime`**（最后修改时间），按时间从早到晚排列：

| 时间 | 大致内容 |
| :--- | :--- |
| 2026-11-17 21:07 | `tools/killdaemon.sh` —— 最早的工具脚本 |
| 2026-11-17 / 11-18 | `tether/classes.dex`、`getloc/classes.dex` 两个编译组件先行落地 |
| 2026-11-20 21:10 | `tools/pcip.sh` |
| 2026-11-20 21:57 | 一批核心文档（04 / 06 / 07 / 10 / 11） |
| 2026-11-25 09:54 | `tools/forceap.sh` |
| 2026-11-25 09:58 | `docs/09-checklist.md` |
| 2026-11-29 11:25 起 | VPN 分流、WebUI、companion（桌面图标组件）、通知、l10n 等集中开发 |
| 2026-11-29 12:49 起 | 收尾整理、源码归位、`.gitignore`、本说明 |

## 13.3 诚实声明（重要）

这份历史**不是**当年逐次提交的原始记录，而是事后重建的：

1. **内容真实**：每个提交里的文件内容，就是该文件当时（按 mtime）的实际内容；最终 HEAD 的文件树与重建前完全一致（已用 tree hash 校验）。
2. **粒度是加工过的**：真实开发中往往一次改若干文件才提交，重建时按「文件 / 分钟」切分得更细，看起来像每改一点就提交一次。
3. **`daemon.sh` 的真实创建时间已不可考**：它的 mtime 在收尾恢复文件时被刷新，因此历史里出现「先有 `killdaemon.sh`，后有 `daemon.sh`」的顺序。这不代表真实开发顺序，只是证据留下的痕迹。

> 如果将来要从零重来，请以**本仓库当前状态**为准，不要拿这条补建历史的中间提交当功能还原的依据。

## 13.4 源码位置

历史补建时一并把散落在 Termux 工作区的 Java 源码归位到仓库内：

| 源码 | 位置 | 对应产物 |
| :--- | :--- | :--- |
| `StartTether` | `src/tether/StartTether.java` | `tether/classes.dex` |
| `DumpApi` | `src/tether/DumpApi.java` | （调试用） |
| `GetLoc` | `src/getloc/GetLoc.java` | `getloc/classes.dex` |
| `GetLoc`（旧版） | `src/getloc/legacy/GetLoc-v1.java` | 仅备查，勿用于构建 |

`StartTether.java` / `GetLoc.java` 均经 `javac --release 8` + `d8` 实测编译，产物 MD5 与仓库内 `.dex` 完全一致。

## 13.5 不予入库的内容

`.gitignore` 明确排除以下内容，且经全历史校验确认从未进入仓库：

- `config.conf` —— 含精确坐标与热点密码
- `companion/keystore.jks` —— 签名密钥
- `*.apk` / `auto_hotspot.zip` —— 构建产物
- `*.bak.*` —— 手工备份
- `*.log` / `*.pcap` —— 日志与抓包

需要发布时，以 `config.conf.example` 为模板，不要提交真实配置。

## 13.6 推送

仓库托管在自己的 VPS：`git@<host>:/home/git/repositories/auto_hotspot.git`（具体地址见本地 remote）。

本机（Termux）根环境无出站网络，故推送走「root 导出 bundle → 普通用户推送到 VPS」的脚本 `~/workspace/ahpush.sh`。

---

*最后更新：2026-11-29*
