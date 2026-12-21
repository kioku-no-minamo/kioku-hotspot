# 74. 2.03 收尾审计 + main 合并 / 分支清理

> [← 返回文档索引](README.md) · [← 73 2.03 热点通知降载](73-softap-notify-adv-config.md)
>
> 2026-12-21 20:35–20:50：对 `main..HEAD`（40 commits，重点 2.00–2.03）做一次简单代码审计，修掉发现的中风险防呆问题；随后把当前分支 fast-forward 合并进 `main`、推远端，并清理旧分支。

## 1. 审计范围与方法

- `git diff main..HEAD`（40 个提交；近期 2.00 teardown/VIP/netmon、2.01 helper、2.02 state_get/dns_watchdog/TTL、2.03 softap 通知降载 + docs/72–73）。
- 自动检查：**113 个 tracked `.sh` 全部 `sh -n` 通过**；`git diff --check` 仅历史文档尾部空行/mock 文件/压缩 bundle 的既有 trailing-whitespace（无代码语义问题）；Go `vet/test` 128、WebUI check-schema/i18n/smoke 全过（CI 亦验证）。
- 重点人工复核：新 TTL/节流算术、状态文件读写（`state_get` 快路径）、`do_save` 退出码、`softap-notify` 配置/属性、`service.sh` 启动顺序、`netmon`/`dns_watchdog` 边界、vpnshare teardown 幂等、force 去重、WebUI schema/默认值一致、可执行位/manifest。
- `state_get` 快速路径做 18 个特殊值对照 fuzz（`a=b:c`、`q"uote`、`back\slash`、换行、`{"k":"v"}`、`x"want":"1"`、空串、null/true/负数等）：**fast 与 awk 完全一致**，无解析回归。

## 2. 发现并修复

### 2.1（中）时钟回拨会让 2.02 新增的 TTL / 节流 / 心跳判断“长期跳过”

- `daemon.sh`：`vpn_ensure` / `dhcp_dns_guard` / `clients_apply` 的 `now - LAST < 60` 在 **NTP/手动把时间调回** 时差为负 → 被当成“仍在 60s 冷却”，会一直跳过到时钟追上（可能数小时），VPN 共享/客户端策略/DHCP DNS 不刷新。
  - 修复：TTL 快路径额外要求 `LAST <= now`；回拨时立即重跑并重置时间戳。
- `tools/netmon.sh`：`NETMON_TICK_MIN` 的 `now - .tick.last < 60` 同理会让 netmon tick 长期不跑（DNS 代理/流量统计停滞）。
  - 修复：`_tlast > 0 && _tnow >= _tlast && diff < min` 才跳过；回拨时照常 tick 并更新 `.tick.last`。
- `tools/stabilityd.sh`：dns-watch shell 兜底 `now - hb <= 3` 在回拨时把旧心跳当“新鲜”，可能长期不回落 0.25s 细粒度。
  - 修复：要求 `age >= 0 && age <= 3`。
- 测试：`test_cpu_loop_fixes.sh` 增防回拨断言（并在 §2.4/2.5 继续补运行时断言）→ 最终 **118/0**；WSL 全量 **48 文件/6588**（原 6571）。

### 2.2（已在 4cb5b78 修复）`do_save` 在 hook 缺失/不可执行时成功保存却返回 1

- CI 首次 2.03 run `50800195715` 仅 `test_save_validate` 失败：`api.sh do_save` 末尾 `[ -x "$MOD/tools/softap-notify.sh" ] && sh ... apply` 在测试临时 MOD（无该文件/无 +x）返回 1，导致保存成功但 rc=1（WebUI 以为失败）。
- 修复：三处调用改为 `if [ -f ... ]; then sh ... || true; fi`；`do_save` 成功路径显式 `return 0`；`tools/softap-notify.sh`、`tests/test_softap_notify.sh` 置 755。修复后 CI run `50801134815` **3/3 success**；`test_save_validate` 29/0。

### 2.3 其他复核结论（未发现恶性问题）

- `softap-notify.sh` 配置读取只 `sed` 取值、不 `eval`；`setprop/getprop` 不可用时 no-op；`setprop` 失败只记一行；`do_save` 已忽略其 rc；`service.sh` 在热点/客户端前调用；daemon `netmon_tick` 钩子测试中被 stub，不改变 trace。
- WebUI：`SOFTAP_NOTIFY_OPT` bool 默认 `1`，不在 `BASIC_KEYS`（只在高级）；check-schema 114 键/22 组、check-i18n 114 标签/101 提示、smoke 通过；`config.conf.example` 与设备 config 均 1。
- `state_get` 快路径：缺 key/带空格 JSON/转义字符串回退 awk；fuzz 无差异；`test_state` 26/0。
- 风险提示（非本次引入/非恶性，保留）：60s TTL 会让 VPN/客户端/DHCP 的“无指纹变化”状态最多延迟 60s 才重跑（有意换 CPU；指纹/事件路径仍即时）；`netmon` 空转检测延迟 ≤60s；ColorOS 私有属性；`feature/diy` 旧分支含 2 个 1.20 时代未合入提交（见 §3）；soak/dns-rtt 仍随 `service.sh` 开机自启（既有设计，运行中曾手动停）；系统侧 netd 轮询/其它 NetworkPolicy 活动仍在（docs/72 §5）；历史 17:30 `files_changed` alert 与 20:13 重启导致的 `dns_alert=1` 未清（按约定；约 1h 回落）。

### 2.4（中｜audit-review 补充，已修）stabilityd Go 心跳“接管”门仍把未来 hb 当新鲜

- `tools/stabilityd.sh` dns-watch 兜底里有两处“心跳新鲜”判断：§2.1 只改了**睡眠时长**那句；真正决定“Go 接管中 → `continue` 跳过 shell 的 T 冻结/S-hang/tether 检查”的是 `if [ "$hb" -gt 0 ] && [ "$now" -le $((hb + 3)) ] && [ $((now - hb)) -le 3 ]; then ... continue; fi`。时钟回拨后 `hb` 在未来（`now < hb`）仍为真 → shell 兜底**整个 continue**，Go 若已死会一直不接管，直到时钟追上旧 hb。
- 修复：门改为 `[ "$hb" -gt 0 ] && [ "$now" -ge "$hb" ] && [ $((now - hb)) -le 3 ]`（去掉 `now<=hb+3`）；`test_cpu_loop_fixes` 增 2 静态 + 3 运行时（从源码抽取该门：hb=200/now=100→STALE、99→FRESH、95→STALE）断言。

### 2.5（中｜历史遗留，非 2.00–2.03 引入；已修）关闭端口转发不撤既有规则

- `daemon.sh` 旧 `portfwd_apply`：`PORTFWD_ENABLE=0` 时直接不执行、也无人调 `portfwd_clear` → `portfwd.json` 仍 `want=1`，netctl 继续保留/重建 `AHCTL_PFWD/FWD`（WebUI 关闭「启用端口转发」不撤既有规则；只有热点关闭时才顺带 clear）。
- 修复：disabled 分支若 `portfwd.json` 含 `"want":"1"` → 调 `portfwd.sh clear`（用 `case` 判定，不新增 `grep -q`；clear 后变 want=0，后续幂等 0 成本）；enabled 仍 apply。`test_cpu_loop_fixes` 增运行断言（fake portfwd：enabled→apply；disabled+want=1→clear；want=0/无文件→不调用）+ 静态断言。

## 3. 合并与分支清理

- `main` 原在 `4946fe2`（docs/27），是当前分支祖先（`HEAD..main = 0`，`main..HEAD = 40`）；**fast-forward** 合并到 `main`（无 merge commit、无冲突）。
- 当前审计修复提交后：`main` 与 `dsh-bade77c0-9e2c` 指向同一提交；推送 `main` 到 GitHub；CI 在 `main` 上跑。
- 远端旧分支清理（删除）：
  - `feat/webui-lit-rewrite`（606cf82）：`main` 已包含（unique=0），旧开发分支；
  - `fix/ap-mac-pin`（7bc9f22）：`main` 已包含（unique=0），1.33 旧发布分支；
  - `feature/diy`（4999496）：2 个 1.20 时代提交（`4999496 feat(diy)` + `f3f12d4`），早于后来 docs/51/66 的 DIY 协议化/真机实现；**不属于当前 main 必需历史**；删除前记录哈希（GitHub 悬空提交短期仍可按哈希找回）；
  - `dsh-bade77c0-9e2c`（本工作分支）：合并后删除（本地与远端）。
- 清理后：远端/本地只保留 `main`；本 worktree 切到 detached 合并提交（或移除 worktree），不再保留多余分支。最终 hash/CI 见 README 2.03 行与 HANDOFF 第二十九轮。
