# 80. 2.08：Force Mode 定时/倒计时自动关闭 + 通知节流 + 端口转发嵌入

> [← 返回文档索引](README.md) · [← 79 多语言与西语 l10n](79-multilingual-readmes-spanish-l10n-language-cycle.md)
>
> 2026-12-25（版本 **2.08**，`versionCode=208`）。围绕 Force Mode 增加定时与倒计时能力，
> 收紧通知刷新与待机显示，并把端口转发编辑器收进对应高级设置组。默认行为保持兼容：
> 三个新配置默认关闭，不配置时 Force Mode / 通知 / 端口转发与 2.07 一致。

## 1. 新高级配置（3 键，117 键 schema）

| 键 | 默认 | 说明 |
| :--- | ---: | :--- |
| `FORCE_DURATION_PICKER` | `0` | 状态页开启 Force Mode 前先弹窗选择自动关闭时长；`0` = 当前旧行为（直接无限期）。 |
| `FORCE_SCHEDULE_ENABLE` | `0` | 按 `FORCE_SCHEDULE_RANGES` 的本地时段自动开启 Force Mode。 |
| `FORCE_SCHEDULE_RANGES` | 空 | 时段列表，格式 `HH:MM-HH:MM`，逗号/分号分隔，如 `07:00-09:00,22:00-23:30`；支持跨午夜 `22:00-02:00` 与 `00:00-24:00`；留空=不自动开启。 |

- WebUI 高级新增「强制模式」组（schema 由 114 键/22 组 → **117 键/23 组**，数值范围仍 48 键；
  i18n 文案 23 标题 / 117 标签 / 104 提示 / 5 选项）。
- 时段输入框在 `FORCE_SCHEDULE_ENABLE=0` 时隐藏（打开开关即出现）；保存时会做前后端格式
  校验：`forceRangesError()`（WebUI）与 `force-schedule.sh` 的本地时间解析同一口径。
- `FORCE_SCHEDULE_RANGES` 是普通 `string`（allow_empty=1），不新增 schema 类型；非法格式前端拦截，
  手改配置文件时的非法项由 daemon 侧忽略（不会误开）。
- `config.conf.example` 追加注释与默认值；`config.schema.tsv` 末尾追加 3 行。

## 2. 后端：Force Mode 倒计时与定时

### 文件与字段

- `auto_hotspot.force`：沿用原标记，存在=Force Mode。
- `auto_hotspot.force_until`：epoch 秒；仅倒计时强制存在；到期自动退出。
- `auto_hotspot.force_src`：`manual` / `schedule`；手动强制不受时段结束影响。
- `auto_hotspot.force_sched_last`：本轮时段内是否已触发过，用于“进入时段边沿只自动开启一次”。
- `api.sh status` 新增 `force_until`、`force_left`、`force_src`；到期后 `force_until=0/force_left=0`。

### `tools/force-schedule.sh`（新）

由 `daemon.sh` 每轮在 `daphase` 判定前调用 `tick`（所以 airplane > force 的优先级不变）：

1. 若 `force_until` 已到期（`now >= until`）：删除 force/until/src，日志
   `force mode auto-disabled (countdown expired)`；交回守护正常条件判定（不直接停热点，
   与 `forceap off` 一致）。
2. 若 `FORCE_SCHEDULE_ENABLE=1` 且当前本地时间命中任一时段：
   - 只在“进入时段”（`force_sched_last` 非 1）时创建 `force`，来源写 `schedule`；
   - 同一时段内用户手动 `forceap off` 或倒计时到期后**不会**被每轮强拉回来；
   - 离开时段清除 `force_sched_last`，下一个时段重新自动开启。
3. 在时段外或关闭计划功能时：只删除 `source=schedule` 的强制；`manual`/旧标记不碰。
4. `match` 子命令供离线测试与调试：命中打印匹配时段并 exit 0；无命中 exit 1；格式错 exit 2。

### `tools/forceap.sh`

- `forceap.sh on [seconds]`：`seconds>0` 写 `force_until=now+seconds` 并记录 `manual`；
  无参数/0 = 旧行为无限期（清除 until/src 后写 manual）。上限 1 年（31536000s）。
- `forceap.sh off` 同时删 force/until/src；`status` 输出剩余分钟、来源。
- 启动失败会清理所有 meta 文件；成功日志仍包含旧字符串 `force mode enabled`，带时长时附
  `auto-off after Ns`。
- `tools/ah.sh` / 通知按钮调用 `forceap on`（无时长）→ 继续是“直到手动关闭”，不弹窗
  （时长询问只影响 Status 页；符合“影响 Status 页打开 Force Mode 的行为”）。

## 3. WebUI

- **端口转发**：`portfwdEditor()` 不再作为独立卡片渲染；只在高级「端口转发」`<details>`
  内、且 `PORTFWD_ENABLE=1` 时显示规则编辑器。关闭开关（未保存也会即时反映）时编辑器与
  规则列表都不显示；组标题右侧在开启时显示 `N 条规则`（复用既有 RULES），关闭时显示项数。
  原 `portfwdCard()` 已删除；提示文案更新为“本组下方维护”。
- **Force Mode 弹窗**（`forceDurationDlg`，M3 dialog + `md-radio` + `md-checkbox`）：
  - 标题「开启强制模式」，4 个单选项：直到手动关闭 / 1 小时后 / 3 小时后 / 自定义小时数；
  - 自定义输入框 `type=number`：>0、≤8760 小时，0/非法值留在弹窗内显示错误；
  - 小复选框「以后不再询问（始终直到手动关闭）」：确认后把 `FORCE_DURATION_PICKER=0`
    写回 config（走既有 `saveConfigText` 校验/备份流程，保留其它未保存草稿）；
  - 取消/ESC 返回不改配置；弹窗关闭事件与 `close()` 双保险（兼容极简 WebView）。
- `doForce(true)`：当 `FORCE_DURATION_PICKER=1` 时先弹窗；选择秒数通过
  `api.sh forceap on <seconds>` 下发。选项“直到手动关闭”不传秒数。
- **Status 倒计时**：读取 `force_until`，在 hero 中显示带计时器图标的
  `自动关闭倒计时 H:MM:SS`；每秒刷新，到期触发 `refreshStatus()`，无倒计时不启动定时器。
- **Status 卡片布局**：「可用性（Availability）」与「稳定性（Stability）」改为默认折叠的 `<details class="card">`
  （summary 仍显示原状态 badge），并移到「热点流量走 VPN」「定位」所在的控制卡之后；
  不新增文案（沿用既有「可用性 / 稳定性」三语词条）。
- **i18n**：新增 19 条 DICT（en/ja/es）与西语映射（`spanish-data.js` 共 792 条 DICT），
  `check-i18n` 继续 0 缺失、en/es 无中文；拉丁语覆盖层未收录的新句回落英文。

## 4. 通知：倒计时 + 省电刷新

`tools/notify.sh`：

- **热点未开启（`ap=` 为空）**：只显示静态待机状态（不显示电量/温度等会变的数据），
  保留 Open WebUI 与 Force Mode 按钮；首次发一条待机，之后同一状态（`off|force`）直接
  退出，**不调用 `am`，不周期刷新**（电量变化也不刷新；强制按钮状态变化时允许更新一次）。
- **热点开启**：状态签名（force/alive/客户端数/VPN 状态/倒计时分钟桶）；状态变化立即刷新，
  否则最少间隔 `NOTIFY_REFRESH_SEC`（默认 **60s**）才刷新一次；未到间隔时在读取速率前退出。
- **倒计时**：`force=1 && force_until>now` 时标题追加 `· 剩 N 分`（en `N m left`，
  ja `残り N 分`），big 正文追加「自动关闭：约剩 N 分钟」；分钟桶变化触发刷新（约 1 次/分）。
  到期后 daemon 删标记，下一拍通知立即回退到普通强制/待机状态。
- 通知状态文件 `$T/auto_hotspot.notify.state`（2 行：上次时间戳 / 状态签名）；`off` 时删除。
  支持 `AH_TMP_DIR` 便于离线测试；`NOTIFY_REFRESH_SEC` 可环境覆盖（默认 60）。
- **待机要一直看得见**：`StatusService` 之前 10 分钟收不到新状态就自杀；2.08 给通知增加
  `--es standby 1/0`，待机时不再启动 stale watchdog（服务常驻、通知不刷新不消失）；
  热点开启仍保留 10 分钟看门狗。companion APK 重编为 **1.2 / versionCode 3**（沿用原项目
  keystore / alias `ah`，证书 SHA-256 不变），安装后旧包名数据保留。
- 现有 VPN 未连接提示/按钮/系统通知 snooze 行为保留。

## 5. 验证

- 新增 `tests/test_force_controls.sh`：**90 通过**（Windows Git sh / WSL + Node；无 node 时 89）：
  时段匹配（多段/边界/跨午夜/24:00/中文逗号/非法）、tick 定时开关与边沿语义、手动不干扰、
  关闭计划清理、倒计时到期、daemon 接线静态检查、配置键默认值、notify 待机不刷新 / 热点
  节流 / 周期刷新 / 倒计时标题正文 / 分钟桶刷新、WebUI 静态接线、`fmtCountdown` /
  `forceRangesError` Node 单测。
- 配置类测试同步到 117 键：`test_config_validate` 158/0、`test_config_migrate` 35/0、
  `test_softap_notify` 54/0、`test_webui_schema` 26/0、`test_webui_range` 39/0、
  `test_i18n_docs` 123/0、`test_vpn_absent` 29/0。
- WebUI：`npm run check:schema`（117 键）、`npm run check:i18n`（23 标题/117 标签/104 提示/
  5 选项，去重 248，en/ja/es 实测通过）、`node webui/smoke.mjs`（端口转发嵌入/隐藏、
  Force 弹窗 4 选项+校验+不再询问、语言循环/西语全页）通过。
- 全量 WSL `sh tests/run.sh`（Git archive 2.08 覆盖 + 原 ARM `ah-netd`，Node 可用）：**52 文件 / 7045 通过 / 0 失败**；
  `test_netd` 继续校验入库 AArch64 二进制（host 测试不替换它）。
- 真机：见提交说明与部署记录（2.08 manifest / codefp / APK 1.2 安装 / API 倒计时字段 /
  通知待机不消失）。

## 6. 文件

- 新：`tools/force-schedule.sh`、`docs/80-force-mode-schedule-auto-off-notify.md`、
  `tests/test_force_controls.sh`。
- 改：`daemon.sh`、`tools/forceap.sh`、`tools/notify.sh`、`webroot/api.sh`、
  `conf/config.schema.tsv`、`config.conf.example`、`webui/src/app.js`、`pure.js`、
  `schema.js`、`main.js`、`icons.js`、`ui.css`、`i18n.js`、`spanish-data.js`、
  `webui/smoke.mjs`、`webui/tools/check-i18n.mjs`、`webroot/assets/*`（重建）、
  `module.prop`、`HANDOFF.md`、README 五语、`docs/README.md`、`docs/02`、`docs/03`、
  `companion/src/.../StatusService.java`、`companion/build.sh`、`companion/AndroidManifest.xml`、
  `companion/AutoHotspot.apk`（重建，不入库）。

## 7. 真机部署记录（2026-12-25）

- 部署方式：`/data/local/tmp/kioku208-stage` 上传 30 个改动文件 → 备份到
  `/data/local/tmp/kioku208-backup` → 仅覆盖模块运行时文件（保留 `config.conf`、`rules.tsv`、
  `bin/sing-box` 等）→ `manifest.sh generate/bootstrap/verify` → 更新 `auto_hotspot.codefp`
  → `pm install -r` companion APK → `supervisor.sh restart daemon`。
- 结果：版本 **2.08 / versionCode=208**，`buildId=208-20261225T052019Z-nogit`，
  新 manifest **202 文件 / ok=1**（missing=0 changed=0 extra=0），
  codefp=`fe7489ddd8cf9d78b5bc0ea51658c4b4`（第二次 touch-up 后的最终值）；assets 为
  `index-CMQp82fh.js` / `style-BM5F_QG_.css`，旧 bundle 已移除。
- Force Mode 原位保留：`alive=1 force=1 ap_up=1 clients=1`（`force_src=manual`、
  `force_until=0/force_left=0`），未因部署关闭。
- companion：原 keystore / alias `ah` 重签，证书 SHA-256
  `5e:db:...:80:bc` 不变，包 `1.2 / versionCode 3` 安装成功；`StatusService` 以前台服务运行。
- 临时倒计时验证：`forceap.sh on 120` → `force_until` 写入、`force_left≈110`、
  `force_src=manual`，`notify.sh tick` 后通知标题出现 `Force mode · 1 · 2m left`；
  随后 `forceap.sh on`（无秒数）恢复无限期，`force_until/force_left` 归 0、通知回到
  `Force mode · 1`。验证完未留下倒计时状态。
- 设备 mksh 下 `force-schedule.sh match/tick`（隔离 `AH_TMP_DIR`）验证：跨午夜命中、
  无命中 rc=1、时段内创建 `schedule`、时段外自动清除。
