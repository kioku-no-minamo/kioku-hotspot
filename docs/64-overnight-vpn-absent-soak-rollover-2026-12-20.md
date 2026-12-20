# 64. 过夜观察（12-20 00:00–13:45）：S-hang 静默 / VPN absent 周期 / probe-fail 自然样本 / soak 跨日修复（1.98）

> [← 返回文档索引](README.md) · [← 57 probe-fail 证据](57-shang-probe-evidence.md) · [← 60 dnsstate](60-dnsstate-go.md) · [← 61 shang-correlate](61-shang-correlate.md) · [← 58 直连 RTT](58-rtt-direct-upstream.md)
>
> 设备从 01:02 的自然 S-hang 后到 13:45 约 12.7h 内：`dns_stopped_watch` **只有 1 次**（01:02:35，见 docs/57），
> 但 `dns_restarts_today` 到 13:45 为 **20**、`dns_alert=1 reason=restarts_1h=6>=6`——主要不是 S-hang，
> 而是 **VPN 多次 absent → fail-open（upstream 127.0.0.1/223.5.5.5）→ up** 的重启链；期间 `probe_fail` 4 次自然样本
> 全是 `recvq=0 state=S wchan=do_sys_poll`（与 VPN 掉线同时），恢复 1–4s。另发现并修复 **soak 跨日文件不切换**（旧版一直写 `soak-2026-12-19.tsv`）。

---

## 1. 12-20 过夜事件（events-2026-12-20.jsonl）

- `dns_stopped_watch`：**1**（01:02:35，recvq=6912B，见 docs/57 自然 S-hang）。
- `dns_probe_fail`：8 = 4 演练（00:11:19/38/59、00:59:07）+ 4 自然（12:18:53、12:26:24、13:15:27、…见 §2）。
- VPN / fail-open：
  - 02:03:54 `vpn_absent` → `failopen_on (vpn=absent)` → `dns_fb_on hint=0 dns_up=1`；11:18:41 `vpn_up`/`failopen_off`。
  - 12:18:57 `vpn_absent` → 12:20:19 `vpn_up`；12:26:27 absent → 12:47:25 up；13:15:24 absent → 13:24:20 up；共 3 次白天 VPN 掉线（Astrill 侧）。
  - 期间 `dns_proxy_start upstream=127.0.0.1 fallback=223.5.5.5#53`（fail-open 本机/隧道路径）、`upstream=223.5.5.5`（force_fb）与回主交替；`dns_restart_storm count_1h=6 threshold=6`（12:47:39）。
- `dns-report` 13:45：`upstream=198.19.255.254`、`restarts_today=20`、`restarts_1h=6`、`alert=1 reason=restarts_1h=6>=6`；`vpn=on`、probe ok、path/vip ok、audit sync。
- → **过夜 S-hang 基本静默**（1 次）；重启/告警主要由 VPN 掉线 + fail-open/回主/force_fb 造成；`dns_alert` 阈值 6/1h 在 VPN 抖动时会亮（合理但需区分原因：`dns_alert_reason` 是 restarts_1h，不区分 S-hang/VPN）。

## 2. 自然 `dns_probe_fail_context`（排除演练，since 1797699700）

`sh tools/shang-correlate.sh --events events-2026-12-20.jsonl --probe-fails --since 1797699700`：
- 4 个自然 probe_fail：12:18:53（pid 13922）、12:26:24（pid 30215）、13:15:27（pid 30503）、+1；
- 全部 `context=present`、**`recvq=0`、`state=S`、`wchan=do_sys_poll`**、`dns_fails=1`；`tail_reply=1`、`tail_query=3`（近 VPN 掉线时 tail 多为客户端 query，如日志中的 settings-win/r.bing/msedge 等）；
- `follow_fallback=1`（delta 0–1）、`follow_ok=1`（**delta 1–3s**；recovery avg 2.5s、max 4s）；`restart=0`、`upstream_fallback=0`、`two_strike=0`；
- 与 VPN `absent` 时间相邻（如 12:18:53 fail → 12:18:57 vpn_absent；12:26:24 fail → 12:26:27 absent；13:15:27 fail → 13:15:24 absent）。
- → `recvq=0 + state=S + wchan=do_sys_poll` 的自然首败多数对应 **VPN/上游短暂不可达**，1–4s 自愈；与 01:02 的 S-hang 前奏（recvq=0 → 3s 后 6912B）不同（那次 tail 有 www2.bing.com query 且随后 S-hang）。**Recv-Q=0 不能单独判挂死**，需结合后续 Recv-Q/通知/尾查询。

## 3. soak 跨日文件不切换：根因 + 1.98 修复

- 现象：12-20 13:48 `soak status` 仍 `file=/data/local/tmp/ah_soak/soak-2026-12-19.tsv samples=791`（文件 mtime 13:48、96169B）→ 旧 `run_loop` **只在启动时** `f=$(out_file)` 选一次文件，跨午夜不换名，12-20 的样本继续追加到 12-19 文件。
- 修复（`tools/soak.sh` run_loop）：每拍 `_nf=$(out_file)`；若与当前 `f` 不同 → `f=$_nf`，文件不存在/空则写 HEADER，`log "rollover file=$f (date changed)"`；随后 `sample_line >> "$f"`。**不重启进程、不丢样本、旧文件保留**；`report` 默认仍取最新排序文件（跨日后即新文件）。
- 真机 13:48：`soak stop`（pid 18667）→ `start 60`（pid 17626）→ 4s 后 `file=/data/local/tmp/ah_soak/soak-2026-12-20.tsv samples=1`；新文件 406B（HEADER+1 行 25 列），旧 12-19 文件保留 96169B；`soak report 12-20` `samples=1`；日志 `[soak] started interval=60s file=.../soak-2026-12-20.tsv`。
- 测试：新 `tests/test_soak_rollover.sh` **22/0**（fake date/sleep 跨日；旧/新文件表头+≥1 样本+25 列；启动/rollover 日志；report 新文件与默认最新；静态 run_loop 每拍 out_file）；`test_soak` 44/0 不回归。
- 未做：soak 自身未做文件轮转/保留上限（旧文件手动清理）；report 默认只汇总最新一天（跨多天需显式传文件）。

## 4. 其它 overnight 观察

- `dns-rtt`/`dns-rtt-direct` 采样器仍在跑（5 域名；direct 跟随 `dns.up` 在 223/198 间切换）。
- 01:02 后无自然 S-hang；`dns_restarts_today=20` 主要来自 VPN absent/fail-open/failover 切换（每轮 127.0.0.1 ↔ 223 ↔ 198 至少 1 次 `dns_proxy_start`）。
- 未做/仍待：Go 主循环/daemon（1.98 先做 daemon 纯决策 hotpolicy，docs/63）、diy 真机、clients 白名单/门户/踢人真机、witness 带外/签名、GitHub Actions 推送、查询级时间戳、缓存 TTL 精确值。

## 5. GitHub Actions 首次真实运行（1.97，分支已推送）

- 2026-12-20 13:53 将分支 `dsh-bade77c0-9e2c`（HEAD `ce7ab2c` = 1.97）推到 `origin`（`git@github.com:kioku-no-minamo/kioku-hotspot.git` 改 HTTPS + `gh auth setup-git`；远端此前无该分支）。
- **CI run 50588210641**（https://github.com/kioku-no-minamo/kioku-hotspot/actions/runs/50588210641，05:53:32Z–05:56:03Z）：**3/3 job success**：
  - `ah-netd (go vet / test / build)` success（go vet/test/arm64 build/host build）；
  - `shell tests + static gates` success（`sh tests/run.sh` 43 文件 + offline smoke 允许仅 2 项缺 /system 二进制）；
  - `webui (schema + i18n + build + smoke)` success（npm ci/check:schema/check:i18n/build:mod/smoke）。
- 这是本任务周期内**首次** GitHub Actions 真跑（此前 origin/main 停在 12-16、本地 25+ commits 未推）；1.98 提交后将再推一次触发最新 CI。
- 分支仅推送（未动 `main`、未开 PR）；`gh auth setup-git` 写入了本机 git credential helper（`gh auth git-credential`），便于后续 HTTPS 推送。

### 1.98 推送后的 CI

- 1.98 提交 `f890d3c` 推送后 run **50593301513**（https://github.com/kioku-no-minamo/kioku-hotspot/actions/runs/50593301513，06:51:31Z–06:54:03Z）：**3/3 job success**（`shell tests + static gates` 45 文件、`ah-netd (go vet / test / build)`、`webui`）。
- 两次 GitHub Actions（1.97 run 50588210641、1.98 run 50593301513）均全绿；CI 注释（45 files/~5890、Go 109）与实际一致。1.97/1.98 分支已推送，未改 main、未开 PR。
