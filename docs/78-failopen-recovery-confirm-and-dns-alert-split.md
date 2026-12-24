# 78. 2.06：fail-open 恢复先确认隧道路由 + DNS 重启告警拆分

> [← 返回文档索引](README.md) · [← 77 许可变更](77-license-mit-mixed.md) · [← 76 2.05 DNS S-hang 修复](76-dns-s-hang-tcp-no-daemon-fix.md)
>
> 2026-12-24（版本 **2.06**，`versionCode=206`）。2.05 修掉 dnsmasq `--no-daemon`
> 导致的 S-hang 后，20:41 又出现一次红色 DNS alert：1 小时重启 6/6，但 DNS 探针
> 当时是 ok。现场取证后确认是两处独立缺陷：fail-open 恢复没有等隧道路由真的装回，
> 且重启告警把 fail-open 的正常上游切换也一起计数。本轮只修这两个 bug。

## 1. 现场回顾（2026-12-24 20:40–20:41）

- 20:40:31 VPN health `up→down`；20:40:37 `client_path_wrong(2)` → `fail-open ON`，
  5353 切到 `223.5.5.5`（第 1 次重启）。
- 20:40:46 VPN up；20:40:47 `fail-open off`，写入 `fail_open=0` 并立刻切回隧道 DNS
  （第 2 次）。但日志中 `netctl reconcile lock busy, skipped` 持续，直到 **20:41:24**
  才 `applied mode=tun`（20450/2001 才真正恢复）。
- 恢复后 `probe_path` 已按 relay 期望探测，而路由仍是 fail-open 后的 direct →
  `PATH_FAILS` 再次到 2；20:41:10 又 `fail-open ON`（第 3 次），20:41:12 又恢复
  （第 4 次）；20:41:13 累计 1h 重启 6 次 → `dns_alert=1`（另 20:29 两个 VPN 恢复
  重启也计入）。04:xx 起部署 2.05 后 **S-hang 事件为 0**，截图并非 S-hang 复发。
- 根因：旧逻辑把 `decide` 的 latch 1→0 当成已恢复，立刻 `dns_failopen_switch(0)`
  重启 DNS，同时把 `FAILOPEN_LATCH=0` 交给路径探针；但 `netctl` 的隧道路由恢复是
  异步的（最坏几十秒），于是“恢复后探针看到 direct/weak → 再次 fail-open → 再恢复”
  在几秒内振荡，并把 1 小时重启计数推过阈值。

## 2. 修复一：fail-open 恢复前确认隧道路由

`tools/stabilityd.sh`：

- 新增状态 `FAILOPEN_RECOVERING / FAILOPEN_RECOVER_START`，以及
  `FAILOPEN_RECOVER_TIMEOUT`（env，默认 **120s**；超时回 fail-open）。
- 新增 `failopen_recovery_gate()`：当 `decide` 给出 latch 1→0、FO=0 时，**不直接
  宣告 recovered/不切 DNS**，而是进入恢复等待：
  - `net.json` 写 `fail_open=0`（仅此值变化让 netctl 把 20450/2001 装回）；
  - `FAILOPEN_LATCH` 保持 1、DNS 仍用 `223.5.5.5`，不重启 dnsmasq；
  - `probe_path` 在 `FAILOPEN_RECOVERING=1` 时传 `--latch 0`（更新说明：正常时仍按
    `FAILOPEN_LATCH`；恢复确认时强制 relay 期望；旧 shell 回退路径同样用 relay 期望）。
  - 只有 `path_ok=1 && client_path=relay`（即 20450→sb0 实际生效）才清 latch、
    置 `FO=0/DNSFO=0`、记录 recovered 并触发 `dns_upstream_switch` 重启切回隧道 DNS。
  - 等待期间 path weak 不重新触发 fail-open（避免振荡）；VPN/tunshare/sing-box 任一
    不健康或 120s 超时 → 立即回 fail-open（DNS 仍在 223，不额外重启）；日志带
    `pending / aborted / timeout`，正常恢复沿用既有 `VPN/DNS recovered: fail-open off`。
- `probe_path`/`path_probe_go`：新增 `expect_latch`；`path_probe_go` 可用参数覆盖 latch。
  未在恢复等待时行为与旧版逐字节一致。

## 3. 修复二：DNS 重启告警拆成“意外失败重启”和“正常上游切换”

分类口径（`dns-report.sh` 与 `netmon.sh` 共用同一口径）：对每条 `dns_proxy_start`，看它之前
15s 内最新一条触发类事件（`dns_stopped_watch` / `dns_probe_restart` /
`dns_upstream_fallback` / `dns_upstream_switch`）：

- 最新触发是 **`dns_upstream_switch`** → **正常上游切换**（fail-open 主上游切换）；
- 其它触发，或无触发事件（启动/手动重启） → **意外失败重启**。

- `tools/dns-report.sh` 新增输出：
  `dns_restarts_unexpected_1h`、`dns_restarts_switch_1h`；
  保留 `dns_restarts_1h`（总数）、`dns_restarts_today`（今日总数）兼容旧消费者。
  **`dns_alert` 阈值只对 `dns_restarts_unexpected_1h` 判定**，reason 变为
  `unexpected_restarts_1h=<n>>=<thr>`（旧原因 `restarts_1h=...` 的前端兼容保留，
  后端不再产出旧原因）。
- `tools/netmon.sh`：`dns_note_proxy_start` 用 `dns_restart_split` 分类计数；
  仅意外失败重启数 ≥ 阈值才发 `dns_restart_storm`：
  `detail="unexpected_1h=$un switch_1h=$sw total_1h=$n threshold=$thr"`，日志改
  `DNS unexpected restart storm: ...`；正常上游切换不触发 storm。
- `webroot/api.sh` stability 白名单透传两个新字段；`tools/status.sh` 重启行追加
  `(意外失败 N / 正常上游切换 M)`。
- `webui/src/app.js`：DNS 卡片新增「重启分类」行（近 1 小时 意外失败重启 / 正常上游切换）；
  `dnsAlertText` 先匹配 `unexpected_restarts_1h=`，旧 `restarts_1h=` 仍识别；
  `webui/src/lib/i18n.js` 补 en/ja 词条；`webroot` 重建为新的 bundle。
- 事件 `dns_restart_storm` 的 `detail` 形状变更；旧 `count_1h=` 仅历史记录保留展示。

## 4. 验证

- `tests/test_stability_logic.sh`：154/0（新增 fail-open recovery gate 12 条：
  pending、等待期 path weak 不反弹、relay 确认、direct 不算、VPN down/sing-box dead
  中止、120s 超时、普通判定不变、主循环接入）。
- `tests/test_pathvip_probe.sh`：284/0（新增恢复确认期间 Go/旧 shell 的 relay 期望）。
- `tests/test_observability.sh`：303/0（新增告警拆分/正常切换不告警测试）；
  `tests/test_cache_metrics.sh` 119/0、`tests/test_cache_ui.sh` 151/0。
- WSL 全量 `sh tests/run.sh`（`git archive HEAD` 临时副本 + 本轮工作区改动）：
  **50 个测试文件 / 6790 通过 / 0 失败**。同轮重建 WebUI bundle 为
  `webroot/assets/index-Ikyzjwa3.js`（旧 `index-BxQjkQGh.js` 已删）；
  `npm run check:schema`、`npm run check:i18n`、`node webui/smoke.mjs` 通过。
- 真机验证：见部署后的提交说明/现场状态（VPN 抖动时 fail-open 恢复必须等待
  `path=relay`；`dns_restarts_switch_1h` 单独计数且不触发 alert）。
