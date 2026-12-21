# 73. 2.03：热点通知轮询降载落地为 WebUI 高级配置 `SOFTAP_NOTIFY_OPT`（默认开启）

> [← 返回文档索引](README.md) · [← 72 netd 3s 轮询根因](72-netd-quota-poll-root-cause.md) · [← 71 netd 初查](71-netd-system-side-audit.md)
>
> 接 docs/72：3s 的 netd quota 重算 / iptables-restore 重放来自 ColorOS `OplusTetheringNotification` 按 `softap.notify.freq`（未设置默认 3s）轮询热点流量。
> 按用户决定：**落地降载，但不写死**——做成 WebUI「高级 → 通知」里用户可开关的高级配置，**默认开启**，附说明文字。2.03（2026-12-21 20:13 部署）已真机验证 3s→~30s 有效。

## 1. 配置与 WebUI

| 项 | 值 |
| :--- | :--- |
| 键 | `SOFTAP_NOTIFY_OPT`（bool，schema 114 键） |
| 默认 | **`1`（开启）**；`config.conf.example` 与设备 `config.conf` 均 1；缺键也按开启处理 |
| 开启 | `softap.notify.freq=30`（ColorOS 默认 3s）→ 热点流量通知/统计每 30s 刷新，netd quota/iples 重放同比减少 |
| 关闭 | `0` / `off` / `false` / `no` → `softap.notify.freq=3`（系统默认 3s） |
| 位置 | WebUI **高级 → 通知**：标签「降低系统热点通知刷新频率」（开关：开启/关闭，默认开启） |
| 说明文字（中） | 默认开启。把 ColorOS 的 softap.notify.freq 设为 30 秒（系统默认 3 秒）：热点流量通知/流量统计刷新变慢，但可显著减少系统 netd 的配额重算和 iptables-restore 的 CPU 消耗。关闭 = 恢复系统默认 3 秒。修改后需等热点客户端重新连接/断开或重启热点才会生效。 |
| 说明文字 | 已配 en/ja 译文（`webui/src/lib/i18n.js`；check-i18n 通过：22 标题 / 114 标签 / 101 提示 / 5 选项） |

- **生效时机（重要）**：ColorOS 的 `OplusTetheringNotification.mFreq` 只在**热点客户端数量变化（连上/断开）**或**热点重启**时从属性读取并缓存。只 `setprop` 不会改变当前运行中的 3s 定时器——所以说明文字明确写了这一条；开机由 `service.sh` 在热点/客户端连接前设置，所以开机默认即 30s。
- **`service.sh` 开机**（boot_completed + sleep 20 后，启动其它组件/supervisor 之前）调用 `tools/softap-notify.sh apply`。
- **运行中热更新**：`daemon.sh` 的 `netmon_tick` 每轮（30s）先调 `softap-notify.sh apply`（配置改动会在下一轮 setprop；仍等客户端重连/重启热点才改 mFreq）；**WebUI 保存**后 `webroot/api.sh do_save` 也会立即调一次（同一句提示）。
- **失败去重**：`setprop` 被 ROM 拒绝时同一 want 只写一条 `[notify] ! 无法设置 ...` 日志（`ah_state/softap_notify.err`），成功后清标记；不会每轮刷屏。
- 工具：`tools/softap-notify.sh apply|status|revert`；`status` 显示 `SOFTAP_NOTIFY_OPT / 当前属性 / want`。

## 2. 实现文件

- `conf/config.schema.tsv`：`SOFTAP_NOTIFY_OPT	bool	0|1	1	1	0	...`；`config.conf.example`：默认开启注释块 + `SOFTAP_NOTIFY_OPT=1`。
- `webui/src/lib/schema.js`：`notify` 组新增 bool（不进 `BASIC_KEYS` → 只在高级页）；`i18n.js` 新标签/提示 en/ja；`webroot/assets/index-D-kBUXdO.js` 重建，旧 `index-D-qkiWUT.js` 已清。
- `tools/softap-notify.sh`（新）：配置→属性；默认缺键=开；失败去重；日志 `[notify] 热点通知降载开启/关闭：softap.notify.freq old → new（下次客户端重连/重启热点后生效）`。
- `service.sh` / `daemon.sh`（`netmon_tick` 钩子）/ `webroot/api.sh`（`do_save` 后）三个调用点。
- `docs/02-config.md` 通知表新增行；`tests/test_softap_notify.sh`（新）覆盖：schema/example/WebUI/三调用点、缺键默认开=30、幂等、关闭值、非法值、setprop 失败去重、revert/status、config-validate 114 键。

## 3. 真机验证（2026-12-21 20:13–20:19，OnePlus PLZ110 / Android 16）

部署：2.03（`versionCode=203`、`buildId=203-20261221T121500Z-nogit`、最终 manifest **175**、integrity ok=1）；`config-migrate` **added=1 total=114**（备份 `config.conf.bak.20261221-201303`）；`config-validate` keys=114/0/0；`softap-notify.sh apply` 日志 20:13:04 `热点通知降载开启：softap.notify.freq unset → 30`；`getprop=30`。

### 3.1 只改属性、尚未触发 mFreq 重读（缓存仍 3s）

- 20:13:31：`prop=[30] clients=1`；rchar（29160/5816）：20:13:33 `+245/+245`、20:13:36 `+2659/+2659`、20:13:39 `+2659/+2659`（仍 ~3s 脉冲）。
- `dumpsys netstats` FORCE_UPDATE：**17307 → 17310（10s +3）**；`dumpsys netd` quota remove/set 20:13:38–39（3s 一拍）。
- → 印证 docs/72 的“mFreq 缓存，仅 setprop 不立刻生效”。

### 3.2 触发客户端变化/热点重启后（mFreq 重读）

- 20:13:49 `cmd wifi stop-softap` → 20:14:21 daemon `force mode: hotspot is off, enabling again` → 20:14:23 AP up（`wlan2` 192.168.1.1）、20:14:24 `✓ hotspot enabled`。
- **后 38s 采样**：无任何 3s 脉冲（只 20:17:03 `+98`、20:17:05 `+1452`；此间 PC 尚未重连，clients=0）；`dumpsys netstats` FORCE_UPDATE **17316→17316（12s +0）**；quota 下一拍 20:17:04（上一拍 20:16:24，~40s）。
- PC 重新连回后（约 20:17:5x；20:18:04 clients=1）稳态采样 20:18:12–20:18:58：rchar 仅 **20:18:22 `+1599`、20:18:46 `+3866`**（间隔 ~24s，无 3s 脉冲）；`dumpsys netstats` FORCE_UPDATE **17320→17321（12s +1）**（基线 10s +3）；quota 20:18:46（单次 remove/set 对，非 3s）。
- 结论：**3s 脉冲消失，quota/FORCE_UPDATE/worker rchar 重放降至 ~1/10 量级**（~24–30s 一次；余下抖动来自其它 NetworkPolicy/NetworkStats 触发，见 docs/72 §5）。代价：ColorOS 热点流量通知/统计刷新从 3s 变 ~30s（预期）。
- **副作用记录**：为让 mFreq 重读，本轮短暂停/重启了热点（20:13:49–20:14:23 约 34s AP 恢复；PC 自动重连较慢，约 20:17:5x 才回，期间 PC 断网 ~4min；期间手机蜂窝/VPN 正常；20:18 已恢复 clients=1）。
- 结束状态（20:18–20:24）：`prop=30`、clients=1、ap=1、force=1、`vpn=on`、audit in sync；热点重启导致 `dns_restarts_today=23 / 1h=8 / dns_alert=1`（正常重建、未清、约 1h 回落）；17:30 的 `files_changed` alert 为历史热部署记录（未清，integrity ok=1）；无残留测试脚本（临时 `softap_notify_*` 已清；结果见 `/data/local/tmp/softap_notify_test.log`）。

## 4. 测试

- `tests/test_softap_notify.sh`：本地 **54/0**（WSL 53/0 —— WSL 无 node 时走 `t_ok` 分支）。
- 计数更新：`test_config_validate` **158/0**（114 键）；`test_config_migrate` 35/0；`test_webui_schema` 25/0；`check-schema` 114 键 / 22 组 / 48 ranges；`check-i18n` 22 标题 / 114 标签 / 101 提示 / 5 选项。
- **WSL 全量 48 文件 / 6588 断言 / 0 失败**；CI Ubuntu 同（见 README）；Go 128 未变。
- 相关回归：`test_daphase` 512、`test_hotpolicy` 430、`test_features` 54、`test_save_validate`、`test_webui_range` 等（WSL 全量覆盖）。

## 5. 残留 / 边界

- `softap.notify.freq` 是 **ColorOS 私有属性**（`/system_ext/framework/oplus-wifi-service.jar`）；其它 ROM/系统更新后可能无效或语义变化；工具在无 `getprop/setprop` 环境直接 no-op，不报错。
- 固定 30s（未做用户自定义秒数；若需可后续把 `SOFTAP_NOTIFY_ON_FREQ` 提升为配置）；关闭固定回 3s。用户在 daemon 运行期间手改属性会被下一轮 `apply` 按配置覆盖（预期，配置为权威）。
- 只降 **ColorOS 热点通知轮询**；Astrill VPN 的 ~5s `requestNetwork`、`com.oplus.nas` 通知、其它 NetworkPolicy 触发仍在（docs/72 §5）；若仍见 3s 重放，先 `getprop softap.notify.freq`/`dumpsys netd` 复核是否又被调用方改回或需再次触发客户端变化。
- 修改后**必须等客户端重连/断开或重启热点**；WebUI 保存/daemon 轮询都不会强制重启热点（避免替用户断网）。
- 未做重启后（service.sh 冷启动）自动设置的实机重启验证（本轮只验证 boot 路径静态 + 运行时 apply；service.sh 在 supervisor 前调用）；下次重启可复核 `getprop=30`。
