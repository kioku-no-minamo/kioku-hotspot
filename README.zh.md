[English](README.md) | **简体中文** | [日本語](README.ja.md) | [Español](README.es.md) | [Latina](README.la.md)

# Auto Hotspot Trigger

基于 **KernelSU** 的 Android 自动热点模块：当**充电状态/电量**、**温度**、**地理围栏**条件同时满足时自动开启热点；任一条件不满足则自动关闭（只关由本模块开启的热点，**不干扰手动开启的热点**）。

- 测试设备：OnePlus 15T (PLZ110) / Android 16 / KernelSU
- 不依赖 Termux 软件包，运行时只用系统自带的 `sh`、`ip`、`dumpsys`、`cmd`、`app_process`
- 热点走 **TetheringManager**（与「设置」同路径），DHCP/NAT 正常，电脑能真正上网
- 热点内手机固定地址 **`192.168.1.1`**，可直接 SSH

## 特性

| 能力 | 说明 |
| :--- | :--- |
| 连接记录 | WebUI 按时间倒序列出最近的连接（域名 / 端口 / 协议 / 出口 / 字节，数据来自 sing-box 的 Clash API）。点一条即可生成分流规则——拦截、走蜂窝直连、或强制 VPN——按域名、后缀、端口、协议匹配。规则存在 `rules.tsv`，由 sing-box 在内置直连库之前执行 |
| 条件触发 | 充电中且电量 > 50% 且 温度安全 且 在围栏内 |
| 拒绝抖动 | 非温度类条件需连续 2 轮失败才关；温度类立即关 |
| 不干扰手动热点 | 用状态标记区分"脚本开的"和"用户开的" |
| 固定入口 | 别名 `192.168.1.1` + `local_network` 路由，随热点自动维护。AP 的 MAC 固定为持久随机值，电脑端 ARP 欺骗检测（火绒 / 360）不会再把这个网关当成攻击者；与别的接口撞网段时跳过别名，而不是硬抢 |
| 自动放行 SSH | 自动把热点网段插入 `TERMUX_SSHD` 白名单 |
| 定位可复用 | `loc` / `loc --raw` 随时查当前坐标 |
| 强制模式 | `ah on` / `ah off` —— 无视所有条件保持热点，直到手动关闭 |
| 飞行模式守护 | 打开飞行模式会压过强制模式：关闭热点，并同时关掉 Wi-Fi / 蓝牙 / 移动数据。进入前先把状态（热点归属 / 强制模式 / 三路射频）写成快照，离开飞行模式时按快照恢复，daemon 重启也不丢 |
| 统一入口 | `ah` 子命令：status / on / off / restart / log / loc / clients / ap / pcip / vpn |
| 热点走 VPN | 检测到 VPN 时自动把热点客户端的**流量与 DNS** 塞进隧道，可选阻断 v6 防绕过；`ah vpn` 随时控制；USB 网络共享的客户端同样接管 |
| 热点中转（sing-box） | 部分商业 VPN（Astrill 4.5.0）会丢弃**转发**流量，因为隧道里这些包没有归属 uid。可选中转：客户端流量先进模块自带的 sing-box tun（`sb0`），由 sing-box 以 uid 0 重新发起 socket，上游 VPN 便放行。覆盖 Wi-Fi + USB，可配运行 uid（`SB_UID`）、出口自检（`SB_PATH_CHECK`）与断网策略（`SB_REQUIRE_VPN`）；需保留 `VPN_SHARE=auto` 让 DNS 继续进隧道 |
| 客户端管控 | 白名单 / 客户端上限 / 踢人，全用 `iptables -m mac` 实现；**默认关闭**（知道密码就能连），想「只认自己人」再打开 |
| 受限提示页 | 白名单开启后，未授权设备访问任意网页（HTTP）会被转到模块自带的本地说明页，而不是静默断网；页面由系统自带 
c` 提供，零额外依赖 |
| 可视化界面 | 模块 WebUI（Material 3）：**状态 / 配置 / 设备 / 关于** 四个页签。配置页分「基本 / 高级」，设备页管客户端管控 / 在线设备与流量 / 耗电统计，关于页放文档链接、域名统计与运行日志；全部复用同一批脚本，没有第二份判定逻辑 |
| 桌面图标 | 安装模块时装一个约 21 KB 的小组件，应用抽屉里的图标点开直达 WebUI（不自动弹添加图标，需要桌面图标就从抽屉拖或跑 `tools/pin.sh`）；首次需在管理器里给一次 root |
| 常驻通知 | 原生常驻条（自带 App 发）：状态、**客户端数**、**上下行速率**、电量、VPN + 「打开 WebUI」「强制开关」；自动顶掉系统那条 |
| 多语言 | App/通知文案：中文 / 日本語 / English；WebUI：中文 / 日本語 / English / Español（另有拉丁语覆盖层 `la`，纯属玩梗）。WebUI 初始跟随系统语言，语言按钮按 中文 → 日本語 → Español → Latina → English 循环（记在 localStorage）。 |

## 快速开始

日常操作都收在 `ah` 一个命令里（Termux 里直接敲）：

```bash
ah status     # 总览：模式/守护/电池/热点/地址/客户端/定位
ah on         # 强制开热点（忽略所有条件）
ah off        # 退出强制模式
ah vpn status # 热点流量是否走 VPN（on / off / detect）
ah restart    # 改配置后重启守护
ah loc        # 当前定位
ah help       # 全部子命令
```

详细用法见 [03 日常操作](docs/03-operations.md)；不想敲命令时，直接在 **KernelSU 管理器 → 模块 → Kioku Hotspot → WebUI** 里点（WebUI 用法与排障见 § 6.2）。

装完模块会安装「Kioku Hotspot」组件，应用抽屉里出现图标；点它即打开 WebUI。
不会主动弹「添加到主屏幕」——想把图标放到桌面，从抽屉里拖出来，或跑 `tools/pin.sh`。
若提示需要 root，到管理器「超级用户」里给「Kioku Hotspot」打开开关，之后就秒开。详见 § 6.3。

> **从仓库自行安装时注意**：`companion/AutoHotspot.apk` 被 `.gitignore` 排除，clone 下来是没有的，上面那个桌面图标会**静默跳过**（模块本身照常工作）。需要图标就先编译一次：`cd companion && ./build.sh`，详见 [05 重新编译组件](docs/05-build.md) §9。

```bash
# 1) 改配置：围栏圆心/半径、电量阈值、温度阈值
vi /data/adb/modules/auto_hotspot/config.conf

# 2) 重启守护（改配置后必须执行）
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'

# 3) 看日志
tail -f /data/local/tmp/auto_hotspot.log

# 4) 看状态（实例/电池/热点/定位/最近日志）
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

开机自动运行，无需其他操作。

## 文档导航

完整索引见 **[docs/README.md](docs/README.md)**（按用途查找 / 按编号浏览 / 推荐阅读路径）。

| 文档 | 内容 |
| :--- | :--- |
| [01 工作原理与目录结构](docs/01-architecture.md) | 执行流程、模块文件树、运行时文件 |
| [02 配置与判定逻辑](docs/02-config.md) | 全部配置项、充电/温度/位置算法、热点所有权 |
| [03 日常操作](docs/03-operations.md) | 重启、查状态、自测定位、卸载、WebUI 用法与排障 |
| [04 技术要点与踩坑](docs/04-internals.md) | 21 条实现细节（脱敏、uid 1000、路由表、热区单位…） |
| [05 重新编译组件](docs/05-build.md) | `GetLoc` / `StartTether` 源码与编译步骤、sing-box 下载、`sbwrap` 编译、发布包 |
| [06 常见问题 / 隐私 / 兼容性](docs/06-faq.md) | 故障对照表、隐私提醒、版本兼容 |
| [07 排障手册（实战案例）](docs/07-troubleshooting.md) | 15 个真实故障：现象 → 判断 → 处理 |
| [08 诊断命令速查](docs/08-commands.md) | 手机侧 / 电脑侧常用命令 |
| [09 快速自检表](docs/09-checklist.md) | 现象 → 优先查 → 常见原因 |
| [12 热点流量走 VPN](docs/12-vpn-share.md) | 原理、配置、`ah vpn` 用法、实测证据、排障 |
| [14 跨 ROM / 跨设备兼容性](docs/14-portability.md) | 依赖分层、兼容矩阵、换机型适配清单 |
| [15 客户端管控 / 受限提示页 / 端口转发 / 统计 / 备份](docs/15-advanced.md) | 白名单/上限/踢人、未授权设备重定向提示页、DNAT 端口转发、耗电统计、配置备份、WebUI 设备页 |
| [16 热点中转（sing-box）](docs/16-tunshare.md) | 为什么 Astrill 丢弃转发包、`sb0` 中转架构、`SB_UID` / 出口自检 / 断网策略、第三方许可 |

**附加文档**（原有的排查记录）

| 文档 | 内容 |
| :--- | :--- |
| [10 Wi-Fi 延迟尖刺排查记录](docs/10-latency-case.md) | 实战记录：根因是 Windows WLAN AutoConfig 后台扫描；
etsh wlan set autoconfig enabled=no` 后 p90 从 100ms 降到 6ms |
| [11 网络延迟 · 指纹手册](docs/11-latency-fingerprints.md) | 「现象 → 怀疑对象 → 验证命令」速查清单 |

## 模块结构

```
/data/adb/modules/auto_hotspot/
├── module.prop
├── README*.md           说明文档（English / 中文 / 日本語 / Español / Latina）
├── config.conf          配置（含坐标与密码，勿公开）
├── config.conf.example  配置模板
├── daemon.sh            主循环：判定 + 开关热点
├── vpnshare.sh          热点流量走 VPN（下发/撤销/状态/探测）
├── service.sh           开机入口：准备运行时并拉起守护
├── customize.sh         安装钩子：装图标/通知组件 + 预授权通知权限
├── uninstall.sh         卸载钩子：撤通知 + 卸图标组件
├── companion/           桌面图标组件（源码 + 预编译 APK）
│   ├── AutoHotspot.apk  约 21 KB，点图标 → root 打开 WebUI；同时持有原生通知
│   ├── build.sh         aapt2 + d8 + apksigner 一键构建
│   └── src/ res/        Java 与资源
├── webroot/             WebUI 的成品（管理器 / 桌面图标实际加载的就是这里）
│   ├── index.html       外壳页，负责加载下面的 bundle
│   ├── assets/          index-<hash>.js + style-<hash>.css —— webui/ 的构建产物
│   └── api.sh           后端：只读状态 + 把动作转给已有脚本（新功能不重写逻辑）
├── docs/                文档（01~79；索引见 docs/README.md）
├── portal/
│   └── index.html       受限提示页（未授权设备看到的那一页）
├── tools/
│   ├── ah.sh            `ah` 的全部子命令
│   ├── restart.sh       重启守护
│   ├── killdaemon.sh    精确杀掉所有实例
│   ├── status.sh        一眼看状态
│   ├── smoke.sh         部署前后的冒烟测试（语法/文件/运行时一致性）
│   ├── forceap.sh       强制模式：忽略条件保持热点（on/off/status）
│   ├── pcip.sh          按 MAC 查热点内设备当前 IP
│   ├── clients.sh       客户端管控：白名单 / 上限 / 踢人 / 受限提示页
│   ├── portal.sh        受限提示页服务（toybox nc，单端口）
│   ├── portfwd.sh       端口转发（nat DNAT + FORWARD 放行）
│   ├── stats.sh         按天累计：时长 / 会话 / 峰值 / 耗电 / 最高温
│   ├── netmon.sh        流量统计：每客户端字节 + 按域名近似排行
│   ├── diy.sh           手工软 AP 兜底栈（不需要 system_server）；`ah diy`
│   ├── backup.sh        配置备份 / 恢复
│   ├── notify.sh        常驻通知（广播给 App 画）+ 压掉系统热点通知
│   ├── ui.sh            打开 WebUI（等价于点桌面图标）
│   ├── pin.sh           手动往桌面加图标
│   ├── l10n.sh          语言判定 / 让模块卡片描述跟随系统语言
│   ├── vpn.sh           热点走 VPN 的命令行入口
│   └── package.sh       按白名单打成可刷入的 zip（开发侧，见 05 §11）
├── getloc/classes.dex   定位组件
└── tether/classes.dex   热点启停组件（TetheringManager）
```

下面这些源码在仓库里维护，但**不会**装进 `/data/adb/modules/auto_hotspot/`：

| 路径 | 内容 |
| :--- | :--- |
| `webui/` | WebUI 源码（Vite + Lit + `@material/web`）；
pm run build:mod` 重新生成 `webroot/` |
| `src/` | `getloc/` 与 `tether/` 的 Java 源码 |
| `legacy/` | 1.22 之前的单文件版 WebUI，仅留档 |

`webroot/` 是**构建产物**：改界面请去 `webui/src/`，别直接改 `webroot/assets/*.js`。详见 [05 重新编译组件](docs/05-build.md) §10。

## 版本记录

只列最近版本；完整历史见 [docs/CHANGELOG.zh.md](docs/CHANGELOG.zh.md)（中文归档）、[English](docs/CHANGELOG.md)、[日本語](docs/CHANGELOG.ja.md)；逐版说明与当前文档索引见 [docs/README.md](docs/README.md)。

| 版本 | 变更 |
| :--- | :--- |
| 2.08 | **强制模式定时开启 + 倒计时自动关闭**：高级设置新增「按时间段自动开启」（多个本地时段、支持跨午夜，手动开启的不受影响）与「开启时询问关闭时长」（直到手动 / 1 小时 / 3 小时 / 自定义小时；可勾选“不再询问”永久关闭本设置）。倒计时显示在 Status 与通知中；端口转发规则编辑嵌入「端口转发」分组，关闭时不显示；热点开启时通知最多每 60 秒刷新，待机时不周期刷新（静态待机 + 打开 WebUI / 强制模式按钮）。 Status 页的可用性 / 稳定性折叠并移到「热点流量走 VPN」「定位」之后。 [docs/80](docs/80-force-mode-schedule-auto-off-notify.md) |
| 2.07 | **文档与多语言整理**：README 新增 Español / Latina 两版（共五种语言），各版只保留最近的版本说明，旧版完整记录归档到 `docs/CHANGELOG*.md`。WebUI 补齐西语（`es`）完整 l10n（词表、动态规则、日志和单位）；语言按钮改为 中文 → 日本語 → Español → Latina → English，不再重复系统英文。[docs/79](docs/79-multilingual-readmes-spanish-l10n-language-cycle.md) |
| 2.06 | **fail-open 恢复先确认隧道路由 + DNS 重启告警拆分**：恢复先进入 pending（写 `fail_open=0` 让 netctl 装回路由，但保持 latch、DNS 仍走备用上游）；只有 `path=relay`（20450→sb0）才确认恢复并切回隧道 DNS，120s 超时回 fail-open。新增 `dns_restarts_unexpected_1h` / `dns_restarts_switch_1h`，区分意外失败重启与正常上游切换，告警只数前者。 |
| 2.05 | **DNS S-hang 根因修复**：dnsmasq 的 `--no-daemon` 是 debug 模式，不为 TCP 查询 fork，唯一主循环阻塞在读上游 TCP 回包（UDP 5353 Recv-Q 堆积）。改用 `--keep-in-foreground`、内置 `--log-facility=-` 和显式 `--pid-file`；5354 同修。 |
| 2.04 | **品牌迁移**：应用/模块/包名改为 **Kioku Hotspot** / `com.kiokunominamo.autohotspot`，桌面图标、通知、快捷方式、WebUI 与 About 卡片同步。 |
| 2.03 | **热点通知轮询降载**：`SOFTAP_NOTIFY_OPT`（默认开）把 ColorOS 热点通知轮询从 3s 提到 30s；在 WebUI → 高级 → 通知里配置。 |

详见 [docs/76](docs/76-dns-s-hang-tcp-no-daemon-fix.md)、[docs/78](docs/78-failopen-recovery-confirm-and-dns-alert-split.md)、[docs/75](docs/75-companion-rebrand-kioku-hotspot.md)、[docs/73](docs/73-softap-notify-adv-config.md)。

## 隐私提醒

`config.conf` 含有**精确到小数点后 8 位的位置**（约毫米级）和**热点密码**。

- 仓库里只提交 `config.conf.example`（坐标 `0.0`、密码 `CHANGE_ME`），`.gitignore` 已排除 `config.conf`
- 分享排障日志前，先删掉 `geofence ...` 那行和 `✓ location ...` 坐标行

## 开发说明

本项目由作者独立设计，并在 AI 编程助手辅助下完成。

- 架构设计、判定逻辑、调试排障：作者
- 部分代码编写、文档整理、重构：AI 辅助，经作者审阅与实测
- 所有代码均在真实设备（OnePlus 15T / Android 16 / KernelSU）上运行验证

AI 是工具，责任在人。程序的正确性与安全性由作者负责。

## 许可

本项目**自有代码**以 [MIT License](LICENSE) 发布。

随包分发的第三方组件保留各自许可证：`sing-box`（GPL-3.0-or-later）和 `dnsmasq`（GPL-2.0-or-later）是独立进程，属于聚合分发；WebUI 构建产物内的前端库（Lit、Material Web 等）为 BSD-3-Clause / Apache-2.0 / MIT / 0BSD。详见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。`59cf6e3`（2.05 修复提交）及更早版本仍按 GPL-3.0 发布。

---

*最后更新：2026-12-25（v2.08）*
