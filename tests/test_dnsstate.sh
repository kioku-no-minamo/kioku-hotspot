#!/system/bin/sh
# tests/test_dnsstate.sh —— 1.96 Go 阶段 2g：DNS 探针失败/成功状态机入 Go（ah-netd dnsstate）
#
# 覆盖：
#   1) 源码/静态契约：dnsstate.go / dnsstate_test.go / main.go 子命令+usage /
#      stabilityd.dns_state_go（只读输入→传 flags→严格校验 18 行 KV→只写 DNS_STATE_GO_*）、
#      dns_probe_failed / dns_probe_succeeded 的 Go 优先分支（事件/日志/claim/force_fb/context 全保留）、
#      旧 shell 逻辑原样保留、默认阈值未改、无 grep -q 管道；
#   2) 运行时（fake ah-netd + stub dns5353_stopped/context + 抽取 stabilityd 函数）：
#      - Go 路径：首败（fail/context/fallback）、2-strike 重启（claim+restart）、
#        第 3 次失败（force_fb expiry + 两个事件顺序）、冷却内 + force_fb 未过期/过期（仅 force_fb claim）、
#        T 立即（绕过冷却、不写 force_fb）、grace / 看门狗<4s 忽略、claim skip duplicate、
#        manual 输出被原样采用（证明 shell 不重算）、成功重置/ok 事件/60s 日志、边界（grace/watch/cooldown=30）；
#      - 坏 KV/坏退出码（20+ 组）→ 回落旧 shell 逻辑，只尝试 Go 一次；
#      - DNS_STATE_GO=0 → 不调 Go，旧逻辑完整行为；DNS_STATE_GO 未设 → 默认 1；无 ah-netd → 旧逻辑；
#      - 阈值：hint_after=2、restart_after=3、fallback_after=2/4、TTL=60、cooldown 29/30；
#      - 可选 AH_DNSSTATE_REAL_BIN=<host ah-netd>：真实 Go 二进制跑同一组核心用例并断言首调参数/总调用数。
# 事件名/detail/日志文案/2-strike/冷却/force_fb/claim/context 均与 1.95 旧逻辑一致（旧分支原样保留）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_dnsstate.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/bin" "$WORK/ah_net"
trap 'rm -rf "$WORK"' EXIT INT TERM

SELF="$ROOT/tests/test_dnsstate.sh"
STAB="$ROOT/tools/stabilityd.sh"
DSGO="$ROOT/src/ahnetd/dnsstate.go"
DSGOT="$ROOT/src/ahnetd/dnsstate_test.go"
MAIN="$ROOT/src/ahnetd/main.go"
DOC="$ROOT/docs/60-dnsstate-go.md"

# 本机 Windows/MSYS：PATH 里的 timeout 可能是 Windows 自带（不接受 `timeout 10 cmd` 用法）。
# 只把可用的 GNU timeout 放进临时目录提前（与 test_vpnstate.sh 同法）。
if ! timeout 1 true >/dev/null 2>&1; then
  for _t in "/c/Program Files/Git/usr/bin/timeout" "/d/Program Files/Git/usr/bin/timeout" "/usr/bin/timeout"; do
    if [ -x "$_t" ]; then
      mkdir -p "$WORK/gintools"
      ln -s "$_t" "$WORK/gintools/timeout" 2>/dev/null || cp "$_t" "$WORK/gintools/timeout" 2>/dev/null
      if [ -x "$WORK/gintools/timeout" ]; then PATH="$WORK/gintools:$PATH"; export PATH; fi
      break
    fi
  done
fi
if ! timeout 1 true >/dev/null 2>&1; then
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_dnsstate.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$DSGO" "$DSGOT" "$MAIN" "$STAB" "$SELF" "$DOC"; do
  t_file "$f" "${f##*/} 存在"
done
sh -n "$STAB" 2>/dev/null; t_zero $? "stabilityd.sh sh -n 通过"
sh -n "$SELF" 2>/dev/null; t_zero $? "test_dnsstate.sh sh -n 通过"

DS_SRC=$(cat "$DSGO")
DST_SRC=$(cat "$DSGOT")
MAIN_SRC=$(cat "$MAIN")
STAB_SRC=$(cat "$STAB")
DF_SRC=$(fn "$STAB" dns_probe_failed)
DS_OK_SRC=$(fn "$STAB" dns_probe_succeeded)
SG_SRC=$(fn "$STAB" dns_state_go)
CTX_SRC=$(fn "$STAB" dns_probe_fail_context)
DS_CODE=$(sed 's#//.*$##' "$DSGO")

# ---- dnsstate.go ----
for _flag in --result --now --state --fails --oks --hint --grace-until --watch-restart --stopped \
             --last-restart --restart-after --hint-after --cooldown --fallback-after \
             --fallback-ttl --force-fb --last-ok-log; do
  has "$DS_SRC" "$_flag" "dnsstate 支持 $_flag"
done
has "$DS_SRC" 'decideDNSState' "纯状态机函数 decideDNSState"
has "$DS_SRC" 'type dnsState struct' "状态结构 dnsState"
has "$DS_SRC" 'type dnsStateDecision struct' "决策结构 dnsStateDecision"
has "$DS_SRC" 'dnsActionGrace' "action 常量 grace"
has "$DS_SRC" 'dnsActionWatchRestart' "action 常量 watch_restart"
has "$DS_SRC" 'dnsActionFail' "action 常量 fail"
has "$DS_SRC" 'dnsActionOK' "action 常量 ok"
has "$DS_SRC" 'dnsRestartStopped' "restart_kind 常量 stopped"
has "$DS_SRC" 'dnsRestartNormal' "restart_kind 常量 normal"
has "$DS_SRC" 'defaultDNSRestartAfter    = 2' "DNS_RESTART_AFTER 默认 2"
has "$DS_SRC" 'defaultDNSHintAfter       = 1' "DNS_HINT_AFTER 默认 1"
has "$DS_SRC" 'defaultDNSRestartCooldown = 30' "DNS_RESTART_COOLDOWN 默认 30"
has "$DS_SRC" 'defaultDNSFallbackAfter   = 3' "DNS_FALLBACK_AFTER 默认 3"
has "$DS_SRC" 'defaultDNSFallbackTTL     = 120' "DNS_FALLBACK_TTL 默认 120"
has "$DS_SRC" 'dnsWatchIgnoreWindow = 4' "看门狗标记 <4s 忽略常量"
has "$DS_SRC" 'dnsOKLogEvery        = 60' "成功日志 60s 常量"
has "$DS_SRC" '"action=%s\nignore=%d\nnew_state=%s\nnew_fails=%d\nnew_oks=%d\nhint=%d\n"' "stdout 前 6 行 KV 格式"
has "$DS_SRC" '"hint_changed=%d\nfirst_fail=%d\nrestart=%d\nrestart_kind=%s\nneed_claim=%d\n"' "stdout 中 5 行 KV 格式"
has "$DS_SRC" '"fallback=%d\nforce_fb=%d\nforce_fb_exp=%d\nnew_last_restart=%d\nlast_ok_log=%d\n"' "stdout 中 5 行 KV 格式"
has "$DS_SRC" '"ok_event=%d\nok_log=%d\n"' "stdout 末 2 行 KV 格式"
has "$DS_SRC" 'runDNSStateCLI' "dnsstate CLI 入口"
lacks "$DS_CODE" 'os/exec' "dnsstate 纯函数：不 exec（无 os/exec）"
lacks "$DS_CODE" 'exec.Command' "dnsstate 纯函数：无 exec.Command"
lacks "$DS_CODE" 'net/http' "dnsstate 纯函数：无 net/http"
lacks "$DS_CODE" 'os.ReadFile' "dnsstate 纯函数：不读文件"
lacks "$DS_CODE" 'os.WriteFile' "dnsstate 纯函数：不写文件"
lacks "$DS_CODE" 'iptables' "dnsstate 不写内核策略（无 iptables）"
lacks "$DS_CODE" 'golang.org/x' "只用标准库（无 golang.org/x）"
lacks "$DS_CODE" 'github.com/' "只用标准库（无第三方包）"

# ---- dnsstate_test.go ----
for _tf in TestParseDNSStateArgs TestDNSStateGraceAndWatchIgnore TestDNSStateFailureCountingAndHint \
           TestDNSStateRestartCooldownAndLastRestartZero TestDNSStateTStoppedImmediate \
           TestDNSStateForceFBExpiry TestDNSStateSucceededReset TestDNSStateFlappingRecoverySequence \
           TestDNSStateMatchesOldShellSemantics TestDNSStateInvariants TestRunDNSStateCLI; do
  has "$DST_SRC" "$_tf" "Go 测试：$_tf"
done
has "$DST_SRC" 'watch_restart=0 now=%d: want watch ignore unchanged' "Go 测试：watch_restart=0 且 now<4 旧边界"
has "$DST_SRC" 'T at fallback threshold must not force_fb' "Go 测试：T 冻结不写 force_fb"
has "$DST_SRC" 'force_fb-only claim' "Go 测试：仅 force_fb 也需 claim"
has "$DST_SRC" 'ok_log boundary diff==59' "Go 测试：成功日志 59s 边界"
has "$DST_SRC" 'oldShellDNSFailRef' "Go 测试：旧 shell 失败逻辑直译参照"
has "$DST_SRC" 'oldShellDNSOKRef' "Go 测试：旧 shell 成功逻辑直译参照"
has "$DST_SRC" 'differential compared failure=%d success=%d' "Go 测试：旧/新穷举差分统计输出"
has "$DST_SRC" 'if count < 500000' "Go 测试：失败矩阵下限 500000 组"
has "$DST_SRC" 'if okCount < 5000' "Go 测试：成功矩阵下限 5000 组"

# ---- main.go ----
has "$MAIN_SRC" 'case "dnsstate":' "main.go 新增 dnsstate 分支"
has "$MAIN_SRC" 'runDNSStateCLI' "main.go 调 runDNSStateCLI"
has "$MAIN_SRC" 'dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 行列出 dnsstate（保留既有子命令顺序/子串）"
has "$MAIN_SRC" 'vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 保留 test_wakewait 断言的旧子串（dnsstate 插在 dnsprobe 之后）"
has "$MAIN_SRC" 'dnsstate   DNS probe fail/ok state machine' "usage 说明 dnsstate"

# ---- stabilityd：dns_state_go 助手 ----
has "$STAB_SRC" 'dns_state_go()' "stabilityd 新增 dns_state_go 助手"
has "$SG_SRC" '"${MODDIR:-}/bin/ah-netd" dnsstate --result fail --now "$now"' "helper 调 ah-netd dnsstate fail 并传 now"
has "$SG_SRC" '"${MODDIR:-}/bin/ah-netd" dnsstate --result ok --now "$now"' "helper 调 ah-netd dnsstate ok 并传 now"
has "$SG_SRC" '--state "$oldstate" --fails "$oldfails" --oks "$oldoks" --hint "$oldhint"' "helper 传当前 state/fails/oks/hint"
has "$SG_SRC" '--grace-until "$grace" --watch-restart "$wr" --stopped "$stopped" --last-restart "$oldlast"' "helper 传 grace/watch/stopped/last-restart"
has "$SG_SRC" '--restart-after "$rafter" --hint-after "$hafter" --cooldown "$cool"' "helper 传 restart-after/hint-after/cooldown"
has "$SG_SRC" '--fallback-after "$fafter" --fallback-ttl "$fttl" --force-fb "$ff"' "helper 传 fallback-after/ttl/force-fb"
has "$SG_SRC" '--last-ok-log "$oldoklog"' "helper 传 last-ok-log"
has "$SG_SRC" 'timeout 10 "${MODDIR:-}/bin/ah-netd" dnsstate' "dnsstate 外层 timeout 10 兜底"
has "$SG_SRC" '126|127) return 1' "dnsstate 不可执行（126/127）→ 回落"
has "$SG_SRC" 'while IFS='"'"'='"'"' read -r k v' "解析 18 行 KV（IFS='=' read）"
has "$SG_SRC" 'case "$act" in ok|fail|grace|watch_restart)' "校验 action 枚举"
has "$SG_SRC" 'case "$nstate" in unknown|ok|fail)' "校验 new_state 枚举"
has "$SG_SRC" 'case "$rkind" in none|normal|stopped)' "校验 restart_kind 枚举"
has "$SG_SRC" '[ "$act" = ok ] || return 1' "校验 action 与 result 一致（ok 调用只接受 ok）"
has "$SG_SRC" 'case "$act" in fail|grace|watch_restart) ;; *) return 1 ;; esac' "校验 action 与 result 一致（fail 调用只接受 fail/grace/watch_restart）"
has "$SG_SRC" "case \"\$nfails\" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac" "校验 new_fails 规范非负十进制"
has "$SG_SRC" "case \"\$noks\" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac" "校验 new_oks 规范非负十进制"
has "$SG_SRC" "[ \"\$nfails\" -eq \$((oldfails + 1)) ] || return 1" "校验 new_fails=旧 fails+1"
has "$SG_SRC" 'if [ "$act" = grace ] || [ "$act" = watch_restart ]; then' "忽略动作不得改状态"
has "$SG_SRC" 'if [ "$forc" = 1 ]; then' "force_fb 结构校验"
has "$SG_SRC" '[ "$claim" = "$_needc" ] || return 1' "验证 need_claim = restart || force_fb"
has "$SG_SRC" 'DNS_STATE_GO_ACTION=$act; DNS_STATE_GO_IGNORE=$ign; DNS_STATE_GO_NEW_STATE=$nstate' "结果写 DNS_STATE_GO_* 临时变量"
has "$SG_SRC" 'cat "${DNS_WATCH_RESTART:-}"' "helper 读 dns.watch_restart 并传数值"
has "$SG_SRC" 'cat "${DNS_FORCE_FB:-}"' "helper 读 dns.force_fb 并传数值"
lacks "$SG_SRC" 'DNS_PROBE_FAILS=' "helper 不赋值 DNS_PROBE_FAILS"
lacks "$SG_SRC" 'DNS_PROBE_HINT=' "helper 不赋值 DNS_PROBE_HINT"
lacks "$SG_SRC" 'DNS_PROBE_STATE=' "helper 不赋值 DNS_PROBE_STATE"
lacks "$SG_SRC" 'LAST_DNS_RESTART=' "helper 不赋值 LAST_DNS_RESTART"
lacks "$SG_SRC" 'DNS_RESTART_PENDING=' "helper 不赋值 DNS_RESTART_PENDING"
lacks "$SG_SRC" 'dns_restart_claim' "helper 不碰 claim 文件（由 dns_probe_failed 调）"
lacks "$SG_SRC" 'event ' "helper 不发事件"
lacks "$SG_SRC" 'dns_ctl_async' "helper 不异步重启"
lacks "$SG_SRC" 'DNS_FORCE_FB.$$' "helper 不写 force_fb 文件"
lacks "$SG_SRC" 'log "DNS probe' "helper 不记 DNS 探针日志"
lacks "$SG_SRC" 'log "⚠' "helper 不记 ⚠ 日志"
lacks "$SG_SRC" 'event dns_probe' "helper 不发 dns_probe_* 事件"

# ---- stabilityd：dns_probe_failed ----
has "$DF_SRC" 'if [ "${DNS_STATE_GO:-1}" = 1 ] && command -v dns_state_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then' "Go 优先 + helper/可执行守卫（DNS_STATE_GO 默认 1）"
has "$DF_SRC" 'dns_state_go fail "$now" "$_stopped"' "失败路径调 dns_state_go fail"
has "$DF_SRC" 'grace)' "Go action=grace 分支保留旧 grace 日志"
has "$DF_SRC" 'watch_restart)' "Go action=watch_restart 分支保留旧看门狗忽略日志"
has "$DF_SRC" 'DNS_PROBE_STATE=$DNS_STATE_GO_NEW_STATE' "Go 结果落 DNS_PROBE_STATE"
has "$DF_SRC" 'DNS_PROBE_FAILS=$DNS_STATE_GO_NEW_FAILS' "Go 结果落 DNS_PROBE_FAILS"
has "$DF_SRC" 'DNS_PROBE_OKS=$DNS_STATE_GO_NEW_OKS' "Go 结果落 DNS_PROBE_OKS"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_FIRST_FAIL" = 1 ]; then' "首败分支由 Go first_fail 驱动"
has "$DF_SRC" 'event dns_probe_fail "$DNS_PROBE_NAME"' "首败发旧 dns_probe_fail 事件"
has "$DF_SRC" 'dns_probe_fail_context' "首败仍调 1.95 dns_probe_fail_context"
has "$DF_SRC" 'DNS_PROBE_HINT=$DNS_STATE_GO_HINT' "Go 结果落 DNS_PROBE_HINT"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_HINT_CHANGED" = 1 ]; then' "hint 变化由 Go hint_changed 驱动"
has "$DF_SRC" 'event dns_probe_fallback "$DNS_PROBE_NAME"' "hint 变化发旧 dns_probe_fallback 事件"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_NEED_CLAIM" = 1 ] && ! dns_restart_claim "$now"; then' "claim 判定由 Go need_claim 驱动"
has "$DF_SRC" 'restart already requested within ${DNS_RESTART_CLAIM_WINDOW}s; skip duplicate' "claim 跳过日志保留"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_RESTART" = 1 ]; then' "restart 动作由 Go restart 驱动"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_RESTART_KIND" = stopped ]; then' "T 立即日志由 restart_kind 区分"
has "$DF_SRC" 'process stopped/T) → immediate restart (cooldown bypass; owner: netmon)' "stopped/T 冷却绕过日志原样"
has "$DF_SRC" 'restart netmon dnsmasq (owner: netmon)' "普通重启日志原样"
has "$DF_SRC" 'event dns_probe_restart "$DNS_PROBE_NAME"' "发旧 dns_probe_restart 事件"
has "$DF_SRC" 'if [ "$DNS_STATE_GO_FORCE_FB" = 1 ]; then' "force_fb 写入由 Go force_fb 驱动"
has "$DF_SRC" '_exp=$DNS_STATE_GO_FORCE_FB_EXP' "force_fb expiry 用 Go 输出"
has "$DF_SRC" '_ff=$(cat "$DNS_FORCE_FB" 2>/dev/null | tr -d '"'"' \r\n'"'"')' "写前再读 force_fb（旧 shell claim 后重读语义）"
has "$DF_SRC" 'event dns_upstream_fallback "ttl=$DNS_FALLBACK_TTL"' "发旧 dns_upstream_fallback 事件（detail 未改）"
has "$DF_SRC" 'upstream failover to ${DNS_FALLBACK} for ${DNS_FALLBACK_TTL}s; restart 5353 (owner: netmon)' "failover 日志原样"
has "$DF_SRC" 'DNS_RESTART_PENDING=1' "DNS_RESTART_PENDING 仍由 shell 置位"
has "$DF_SRC" 'LAST_DNS_RESTART=$now' "LAST_DNS_RESTART 仍由 shell 落值"
# 旧 shell 分支原样保留（Go 失败/关闭/坏 KV 时走这里）
has "$DF_SRC" 'if [ "$now" -lt "$DNS_GRACE_UNTIL" ]; then' "旧 grace 分支保留"
has "$DF_SRC" 'if [ $((now - _wr)) -lt 4 ]; then' "旧看门狗 <4s 分支保留"
has "$DF_SRC" 'DNS_PROBE_FAILS=$((DNS_PROBE_FAILS + 1))' "旧 fails 递增保留"
has "$DF_SRC" '[ "$DNS_PROBE_FAILS" = 1 ] && event dns_probe_fail "$DNS_PROBE_NAME"' "旧首败事件保留"
has "$DF_SRC" 'if [ "$DNS_PROBE_FAILS" -ge "$DNS_HINT_AFTER" ] && [ "$DNS_PROBE_HINT" != 1 ]; then' "旧 hint 阈值分支保留"
has "$DF_SRC" '_need_claim=0' "旧 need_claim 计算保留"
has "$DF_SRC" 'if [ "$_stopped" = 1 ] || { [ "$DNS_PROBE_FAILS" -ge "$DNS_RESTART_AFTER" ] && [ $((now - LAST_DNS_RESTART)) -ge "$DNS_RESTART_COOLDOWN" ]; }; then' "旧 T 立即/2-strike+冷却分支保留"
has "$DF_SRC" 'printf '"'"'%s\n'"'"' "$_exp" > "$DNS_FORCE_FB.$$"' "旧 force_fb 原子写保留"

# ---- stabilityd：dns_probe_succeeded ----
has "$DS_OK_SRC" 'if [ "${DNS_STATE_GO:-1}" = 1 ] && command -v dns_state_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then' "成功路径 Go 优先 + 回落守卫"
has "$DS_OK_SRC" 'dns_state_go ok "$now"' "成功路径调 dns_state_go ok"
has "$DS_OK_SRC" 'if [ "$DNS_STATE_GO_OK_EVENT" = 1 ]; then' "ok 恢复事件由 Go ok_event 驱动"
has "$DS_OK_SRC" 'DNS probe: 5353 answers correctly again ($DNS_ANSWER; after $DNS_PROBE_FAILS fails, hint=$DNS_PROBE_HINT' "恢复日志仍用旧 fails/hint 且文案未改"
has "$DS_OK_SRC" 'event dns_probe_ok "$DNS_ANSWER"' "发旧 dns_probe_ok 事件（detail=DNS_ANSWER）"
has "$DS_OK_SRC" 'DNS_PROBE_FAILS=$DNS_STATE_GO_NEW_FAILS' "成功结果落 DNS_PROBE_FAILS=0"
has "$DS_OK_SRC" 'DNS_PROBE_HINT=$DNS_STATE_GO_HINT' "成功结果落 DNS_PROBE_HINT=0"
has "$DS_OK_SRC" 'if [ "$DNS_STATE_GO_OK_LOG" = 1 ]; then' "60s 周期日志由 Go ok_log 驱动"
has "$DS_OK_SRC" 'LAST_DNS_OK_LOG=$now' "LAST_DNS_OK_LOG 仍由 shell 落值"
has "$DS_OK_SRC" 'DNS probe ok (5353 answered $DNS_PROBE_NAME → $DNS_ANSWER)' "周期 ok 日志文案未改"
has "$DS_OK_SRC" 'if [ "$DNS_PROBE_FAILS" -gt 0 ] || [ "$DNS_PROBE_HINT" = 1 ]; then' "旧成功条件分支保留"
has "$DS_OK_SRC" 'DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0' "旧成功重置保留"
has "$DS_OK_SRC" 'if [ $((now - LAST_DNS_OK_LOG)) -ge 60 ]; then' "旧 60s ok 日志分支保留"

# ---- 1.95 context / 默认阈值 / 无 grep -q ----
has "$CTX_SRC" 'event dns_probe_fail_context "$_detail"' "1.95 context 事件仍保留"
has "$CTX_SRC" 'log "⚠ dns_probe_fail: ctx $_detail"' "1.95 context 日志仍保留"
has "$STAB_SRC" 'DNS_RESTART_AFTER=${DNS_RESTART_AFTER:-2}' "默认 DNS_RESTART_AFTER=2 未改"
has "$STAB_SRC" 'DNS_HINT_AFTER=${DNS_HINT_AFTER:-1}' "默认 DNS_HINT_AFTER=1 未改"
has "$STAB_SRC" 'DNS_RESTART_COOLDOWN=${DNS_RESTART_COOLDOWN:-30}' "默认 DNS_RESTART_COOLDOWN=30 未改"
has "$STAB_SRC" 'DNS_FALLBACK_AFTER=${DNS_FALLBACK_AFTER:-3}' "默认 DNS_FALLBACK_AFTER=3 未改"
has "$STAB_SRC" 'DNS_FALLBACK_TTL=${DNS_FALLBACK_TTL:-120}' "默认 DNS_FALLBACK_TTL=120 未改"
has "$STAB_SRC" 'DNS_PROBE_EVERY=${DNS_PROBE_EVERY:-1}' "默认 DNS_PROBE_EVERY=1 未改"
lacks "$STAB_SRC" '| grep -q' "未新增提前退出 grep -q 管道（smoke 门禁）"

echo "== 2. fake ah-netd / 环境与 helper 抽取 =="
cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  dnsstate)
    case "${FAKE_DNS_MODE:-auto}" in
      auto)
        shift
        result=""; now=0; state=unknown; fails=0; oks=0; hint=0; grace=0; watch=0; stopped=0; last=0
        rafter=2; hafter=1; cool=30; fafter=3; fttl=120; ff=0; lok=0
        while [ $# -gt 0 ]; do
          case "$1" in
            --result) result=$2; shift 2 ;;
            --now) now=$2; shift 2 ;;
            --state) state=$2; shift 2 ;;
            --fails) fails=$2; shift 2 ;;
            --oks) oks=$2; shift 2 ;;
            --hint) hint=$2; shift 2 ;;
            --grace-until) grace=$2; shift 2 ;;
            --watch-restart) watch=$2; shift 2 ;;
            --stopped) stopped=$2; shift 2 ;;
            --last-restart) last=$2; shift 2 ;;
            --restart-after) rafter=$2; shift 2 ;;
            --hint-after) hafter=$2; shift 2 ;;
            --cooldown) cool=$2; shift 2 ;;
            --fallback-after) fafter=$2; shift 2 ;;
            --fallback-ttl) fttl=$2; shift 2 ;;
            --force-fb) ff=$2; shift 2 ;;
            --last-ok-log) lok=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        act=fail; ign=0; nstate=$state; nfails=$fails; noks=$oks; nhint=$hint; hchg=0; first=0
        rest=0; rkind=none; claim=0; fb=0; forc=0; fexp=0; nlast=$last; loko=$lok; okev=0; oklog=0
        if [ "$result" = ok ]; then
          act=ok; nstate=ok; nfails=0; noks=$oks; nhint=0
          if [ "$fails" -gt 0 ] || [ "$hint" = 1 ]; then okev=1; fi
          if [ $((now - lok)) -ge 60 ]; then oklog=1; loko=$now; fi
        elif [ "$now" -lt "$grace" ]; then
          act=grace; ign=1
        elif [ $((now - watch)) -lt 4 ]; then
          act=watch_restart; ign=1
        else
          nstate=fail; nfails=$((fails + 1)); noks=0
          [ "$nfails" = 1 ] && first=1
          if [ "$nfails" -ge "$hafter" ] && [ "$hint" != 1 ]; then nhint=1; hchg=1; fi
          if [ "$stopped" = 1 ] || { [ "$nfails" -ge "$rafter" ] && [ $((now - last)) -ge "$cool" ]; }; then
            rest=1
            if [ "$stopped" = 1 ]; then rkind=stopped; else rkind=normal; fi
          fi
          if [ "$nfails" -ge "$fafter" ] && [ "$stopped" != 1 ]; then
            fb=1
            if [ "$ff" -le "$now" ]; then forc=1; fexp=$((now + fttl)); fi
          fi
          if [ "$rest" = 1 ] || [ "$forc" = 1 ]; then claim=1; nlast=$now; fi
        fi
        printf 'action=%s\nignore=%s\nnew_state=%s\nnew_fails=%s\nnew_oks=%s\nhint=%s\nhint_changed=%s\nfirst_fail=%s\nrestart=%s\nrestart_kind=%s\nneed_claim=%s\nfallback=%s\nforce_fb=%s\nforce_fb_exp=%s\nnew_last_restart=%s\nlast_ok_log=%s\nok_event=%s\nok_log=%s\n' \
          "$act" "$ign" "$nstate" "$nfails" "$noks" "$nhint" "$hchg" "$first" "$rest" "$rkind" "$claim" "$fb" "$forc" "$fexp" "$nlast" "$loko" "$okev" "$oklog"
        exit 0 ;;
      manual) cat "$FAKE_DNS_KV_FILE" 2>/dev/null; exit 0 ;;
      garbage) printf 'not-a-dnsstate-result\n'; exit 0 ;;
      empty) exit 0 ;;
      err) exit 1 ;;
      exec126) exit 126 ;;
      exec127) exit 127 ;;
      timeout) exit 124 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$WORK/mod/bin/ah-netd" 2>/dev/null || :

FAKE_LOG="$WORK/go.log"; : > "$FAKE_LOG"; export FAKE_LOG
FAKE_DNS_KV_FILE="$WORK/kv.txt"; : > "$FAKE_DNS_KV_FILE"; export FAKE_DNS_KV_FILE
FAKE_DNS_MODE=auto; export FAKE_DNS_MODE
EV_LOG="$WORK/events.log"; : > "$EV_LOG"
LOG_FILE="$WORK/stabilityd.log"; : > "$LOG_FILE"
CTX_CALLS=0

# 从 stabilityd.sh 抠出状态机/包装函数（脚本会进主循环，不能直接 source）。
eval "$(fn "$STAB" dns_state_go)"
eval "$(fn "$STAB" dns_restart_claim)"
eval "$(fn "$STAB" dns_probe_failed)"
eval "$(fn "$STAB" dns_probe_succeeded)"

# 纯测试桩：T 状态与 1.95 上下文（上下文行为由 test_probe_context/test_dns_single 覆盖）。
FAKE_STOPPED=0
dns5353_stopped() { [ "${FAKE_STOPPED:-0}" = 1 ]; }
dns_probe_fail_context() { CTX_CALLS=$((CTX_CALLS + 1)); printf 'dns_probe_fail_context|stub\n' >> "$EV_LOG"; }
log() { printf '%s\n' "$*" >> "$LOG_FILE"; }
event() { printf '%s|%s\n' "$1" "${2:-}" >> "$EV_LOG"; }

MODDIR="$WORK/mod"
NETMON_DIR="$WORK/ah_net"
DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"
DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"
DNS_RESTART_CLAIM_WINDOW=3
DNS_PROBE_NAME=one.one.one.one
ALIAS=192.168.1.1
DNS_FALLBACK=223.5.5.5
DNS_RESTART_GRACE=5

reset_case() {
  DNS_PROBE_STATE=unknown
  DNS_PROBE_FAILS=0
  DNS_PROBE_OKS=0
  DNS_PROBE_HINT=0
  DNS_RESTART_PENDING=0
  DNS_GRACE_UNTIL=0
  LAST_DNS_RESTART=0
  LAST_DNS_OK_LOG=0
  DNS_ANSWER="1.1.1.1 1.0.0.1"
  DNS_STATE_GO=1
  DNS_RESTART_AFTER=2
  DNS_HINT_AFTER=1
  DNS_RESTART_COOLDOWN=30
  DNS_FALLBACK_AFTER=3
  DNS_FALLBACK_TTL=120
  DNS_RESTART_GRACE=5
  DNS_RESTART_CLAIM_WINDOW=3
  DNS_FALLBACK=223.5.5.5
  FAKE_STOPPED=0
  FAKE_DNS_MODE=auto
  CTX_CALLS=0
  : > "$FAKE_LOG"; : > "$EV_LOG"; : > "$LOG_FILE"
  rm -f "$NETMON_DIR"/dns.force_fb "$NETMON_DIR"/dns.force_fb.* "$NETMON_DIR"/dns.watch_restart "$NETMON_DIR"/dns.restart_req
  printf '7777\n' > "$NETMON_DIR/dns.pid"
}
go_calls() { wc -l < "$FAKE_LOG" | tr -d ' '; }
ev_names() { sed 's/|.*//' "$EV_LOG" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 }'; }
ev_count() { grep -c "^$1|" "$EV_LOG" 2>/dev/null; }
kv() { # action ignore new_state new_fails new_oks hint hint_changed first_fail restart restart_kind need_claim fallback force_fb force_fb_exp new_last_restart last_ok_log ok_event ok_log
  printf 'action=%s\nignore=%s\nnew_state=%s\nnew_fails=%s\nnew_oks=%s\nhint=%s\nhint_changed=%s\nfirst_fail=%s\nrestart=%s\nrestart_kind=%s\nneed_claim=%s\nfallback=%s\nforce_fb=%s\nforce_fb_exp=%s\nnew_last_restart=%s\nlast_ok_log=%s\nok_event=%s\nok_log=%s\n' "$@"
}
valid_first_kv() { kv fail 0 fail 1 0 1 1 1 0 none 0 0 0 0 0 0 0 0; }

echo "== 3. Go 路径：首败 / 事件顺序 / 参数传递 =="
reset_case; DNS_PROBE_OKS=4
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|0|1|0|0" "首败：fail/1/OKS=0/hint=1/不重启"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "首败事件顺序：fail → context → fallback（旧顺序）"
t_eq "$(ev_count dns_probe_fail)|$(ev_count dns_probe_fail_context)|$(ev_count dns_probe_fallback)" "1|1|1" "首败事件各一次"
t_eq "$CTX_CALLS" "1" "首败仍调用 dns_probe_fail_context（1 次）"
t_eq "$(sed -n '1p' "$FAKE_LOG")" "dnsstate --result fail --now 1000 --state unknown --fails 0 --oks 4 --hint 0 --grace-until 0 --watch-restart 0 --stopped 0 --last-restart 0 --restart-after 2 --hint-after 1 --cooldown 30 --fallback-after 3 --fallback-ttl 120 --force-fb 0 --last-ok-log 0" "Go 参数完整（1 次调用）"
t_eq "$(go_calls)" "1" "首败只调 Go 1 次"
t_eq "$(grep '^dns_probe_fail|' "$EV_LOG")" "dns_probe_fail|one.one.one.one" "dns_probe_fail detail 仍为 DNS_PROBE_NAME"
t_eq "$(grep '^dns_probe_fallback|' "$EV_LOG")" "dns_probe_fallback|one.one.one.one" "dns_probe_fallback detail 未改"
has "$(cat "$LOG_FILE")" "dns_hint=1 (diagnostic only; client DNS stays on 5353, upstream failover handles it)" "hint 日志文案未改"
t_eq "$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)|$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no|no" "首败不写 claim / force_fb"

echo "== 4. 2-strike 重启（正常，T=false）：claim + 事件 + 日志 =="
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1
dns_probe_failed 1002
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|2|1|1|1002" "fail2：过冷却 → pending=1 + LAST=now"
t_eq "$(ev_names)" "dns_probe_restart" "fail2 只发 dns_probe_restart（不重复 fail/hint）"
t_eq "$(ev_count dns_probe_restart)|$(ev_count dns_probe_fail)|$CTX_CALLS" "1|0|0" "非首败不发 dns_probe_fail、不写 context"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1002" "claim 文件记录 now"
t_eq "$(go_calls)" "1" "fail2 调 Go 1 次"
has "$(cat "$LOG_FILE")" "restart netmon dnsmasq (owner: netmon)" "普通重启日志保留"
t_eq "$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no" "fail2（fails=2<3）不写 force_fb"
has "$(sed -n '1p' "$FAKE_LOG")" "--now 1002 --state fail --fails 1 --oks 0 --hint 1" "fail2 传旧 state/fails/hint"

echo "== 5. fail3：重启 + force_fb expiry + 事件顺序 =="
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=1002
dns_probe_failed 1032
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1032" "fail3：pending=1 + LAST=1032"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "1152" "force_fb=now+TTL(120)=1152"
t_eq "$(ev_names)" "dns_probe_restart, dns_upstream_fallback" "事件顺序：dns_probe_restart → dns_upstream_fallback"
t_eq "$(grep '^dns_upstream_fallback|' "$EV_LOG")" "dns_upstream_fallback|ttl=120" "dns_upstream_fallback detail 未改"
has "$(cat "$LOG_FILE")" "upstream failover to 223.5.5.5 for 120s; restart 5353 (owner: netmon)" "failover 日志保留"
t_eq "$(grep -c 'upstream failover' "$LOG_FILE")|$(grep -c 'restart netmon dnsmasq' "$LOG_FILE")" "1|1" "两条日志各 1 次"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1032" "claim 记录 1032"

echo "== 6. 冷却内：force_fb 未过期 → 什么都不做；过期 → 仅 force_fb claim =="
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=990
printf '2000\n' > "$NETMON_DIR/dns.force_fb"
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|0|990" "冷却内 + force_fb 未过期：不重启、LAST 不变"
t_eq "$(ev_names)|$(go_calls)" "|1" "冷却内 + force_fb 未过期：无事件、Go 调 1 次"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)|$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)" "2000|no" "不覆盖未过期 force_fb、不 claim"
t_eq "$(cat "$LOG_FILE")" "" "无日志（无 hint/首败/重启）"

reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=990
printf '900\n' > "$NETMON_DIR/dns.force_fb"
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1000" "冷却内 + force_fb 过期：写成功 → pending=1 + LAST=now"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "1120" "force_fb 重写为 1000+120"
t_eq "$(ev_names)" "dns_upstream_fallback" "仅 force_fb：只发 dns_upstream_fallback（不发 dns_probe_restart）"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1000" "仅 force_fb 也要 claim"
t_eq "$(grep -c 'restart netmon dnsmasq' "$LOG_FILE")" "0" "仅 force_fb 无普通重启日志"
has "$(cat "$LOG_FILE")" "upstream failover to 223.5.5.5 for 120s; restart 5353 (owner: netmon)" "仅 force_fb 的 failover 日志"
t_eq "$(sed -n '1p' "$FAKE_LOG" | grep -o -- '--force-fb [0-9]*')" "--force-fb 900" "helper 把 force_fb 旧值传 Go"

echo "== 7. T/t 冻结：绕过冷却立即重启；即使 fails>=fallback 也不写 force_fb =="
reset_case; FAKE_STOPPED=1; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; LAST_DNS_RESTART=999999
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|1|1|1000" "T 首败：立即 pending，冷却绕过"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback, dns_probe_restart" "T 首败事件顺序"
has "$(sed -n '1p' "$FAKE_LOG")" "--stopped 1 --last-restart 999999" "T 传 --stopped 1 与旧 LAST"
has "$(cat "$LOG_FILE")" "process stopped/T) → immediate restart (cooldown bypass; owner: netmon)" "T 立即日志保留"
t_eq "$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)|$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "no|1000" "T 不写 force_fb；claim=1000"

reset_case; FAKE_STOPPED=1; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=999999
printf '900\n' > "$NETMON_DIR/dns.force_fb"
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1000" "T + fails=3：仍立即 pending"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "900" "T + fails>=fallback：不重写 force_fb"
t_eq "$(ev_names)" "dns_probe_restart" "T + fails>=fallback：只发 dns_probe_restart，无 upstream_fallback"
t_eq "$(grep -c 'upstream failover' "$LOG_FILE")" "0" "T 无 failover 日志"

echo "== 8. grace / 看门狗 <4s 忽略与边界 =="
reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=5; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; DNS_GRACE_UNTIL=1001
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "ok|2|5|1|0|900" "grace 内：状态/计数/hint/pending/LAST 全不变"
t_eq "$(ev_names)|$(go_calls)" "|1" "grace 内：无事件、Go 仍被调 1 次（由 Go 判 grace）"
has "$(cat "$LOG_FILE")" "DNS probe failed inside post-restart grace (5s) → retry next loop, not counted (pid 7777)" "grace 日志文案/pid 保留"
t_eq "$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)|$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no|no" "grace：不 claim、不写 force_fb"

reset_case; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0; DNS_GRACE_UNTIL=1000
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "fail|1|1|0" "grace 边界 now==grace_until：不忽略、正常计数"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "grace 边界：正常首败事件"
t_eq "$(sed -n '1p' "$FAKE_LOG" | grep -o -- '--grace-until [0-9]*')" "--grace-until 1000" "传当前 grace deadline"

reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
printf '997\n' > "$NETMON_DIR/dns.watch_restart"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "ok|0|0|0" "看门狗标记 now-3<4：忽略本轮，不计数"
t_eq "$(ev_names)|$(go_calls)" "|1" "watch 忽略：无事件、Go 1 次"
has "$(cat "$LOG_FILE")" "DNS probe failed while watchdog restart in progress (dns.watch_restart) → ignore" "看门狗忽略日志文案保留"

reset_case; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0
printf '996\n' > "$NETMON_DIR/dns.watch_restart"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "fail|1|1|0" "看门狗边界 now-4==4：不再忽略，正常首败"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "watch 边界：正常首败事件"
t_eq "$(sed -n '1p' "$FAKE_LOG" | grep -o -- '--watch-restart [0-9]*')" "--watch-restart 996" "helper 把 watch 标记值传 Go"

echo "== 9. claim skip duplicate（普通 2-strike 与 T 立即） =="
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1; LAST_DNS_RESTART=0
printf '1001\n' > "$NETMON_DIR/dns.restart_req"
dns_probe_failed 1002
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|2|1|0|0" "claim 失败：计数/hint 已生效，但不排重启、LAST 不变"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1001" "claim 失败不覆盖已有占位"
t_eq "$(ev_names)" "" "claim 失败：不发 dns_probe_restart"
has "$(cat "$LOG_FILE")" "skip duplicate" "claim 跳过日志保留"
t_eq "$(go_calls)|$CTX_CALLS" "1|0" "claim 跳过仍只调 Go 一次、非首败不写 context"

reset_case; FAKE_STOPPED=1; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; LAST_DNS_RESTART=999999
printf '998\n' > "$NETMON_DIR/dns.restart_req"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|1|0|999999" "T + claim 失败：首败/hint 已生效，但不排重启"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "T claim 跳过：仍发 fail/context/fallback（旧顺序）"
has "$(cat "$LOG_FILE")" "skip duplicate" "T claim 跳过日志"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "998" "T claim 跳过保留旧占位"

echo "== 10. manual 输出被原样采用（证明 shell 不重算） =="
# 旧逻辑在 LAST=now 时不会重启；manual KV 声明 restart=1（结构一致）→ shell 必须按 Go 结果重启。
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1; LAST_DNS_RESTART=1000
FAKE_DNS_MODE=manual
kv fail 0 fail 2 0 1 0 0 1 normal 1 0 0 0 1000 0 0 0 > "$FAKE_DNS_KV_FILE"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|2|1|1|1000" "manual restart=1：shell 原样落值/置 pending（不按旧逻辑重算）"
t_eq "$(ev_names)|$(go_calls)" "dns_probe_restart|1" "manual：按 Go 输出发 dns_probe_restart（旧逻辑本不会重启）"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1000" "manual：按 Go need_claim 写 claim"
has "$(cat "$LOG_FILE")" "restart netmon dnsmasq (owner: netmon)" "manual：按 Go restart_kind=normal 选日志"

# manual 成功：ok_event/ok_log/last_ok_log 全部按 Go 输出（560-500>=60 边界；这里用 566-500=66）。
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=500
FAKE_DNS_MODE=manual
kv ok 0 ok 0 4 0 0 0 0 none 0 0 0 0 900 566 1 1 > "$FAKE_DNS_KV_FILE"
dns_probe_succeeded 566
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_PROBE_OKS|$LAST_DNS_RESTART|$LAST_DNS_OK_LOG" "ok|0|0|4|900|566" "manual ok：状态/OKS 保持/LAST_OK_LOG 按 Go 输出"
t_eq "$(ev_names)" "dns_probe_ok" "manual ok：按 ok_event 发 dns_probe_ok"
t_eq "$(grep '^dns_probe_ok|' "$EV_LOG")" "dns_probe_ok|1.1.1.1 1.0.0.1" "manual ok：事件 detail=DNS_ANSWER"
has "$(cat "$LOG_FILE")" "after 2 fails, hint=1, pid=7777" "manual ok：恢复日志仍用重置前旧 fails/hint"
has "$(cat "$LOG_FILE")" "DNS probe ok (5353 answered one.one.one.one → 1.1.1.1 1.0.0.1)" "manual ok：周期日志按 ok_log=1 输出"
t_eq "$(go_calls)" "1" "manual ok：Go 仅 1 次"

echo "== 11. 坏 KV / 坏退出码 → 回落旧 shell 逻辑（只尝试 Go 一次） =="
bad_kv_case() { # $1=label $2=KV 文本（可空，需 manual 模式）
  reset_case; FAKE_DNS_MODE=manual
  printf '%s\n' "$2" > "$FAKE_DNS_KV_FILE"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|0|1|0|0" "$1：坏 KV → 回落旧逻辑（首败计数/hint/不重启）"
  t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "$1：回落旧逻辑事件顺序"
  t_eq "$(go_calls)|$CTX_CALLS" "1|1" "$1：只尝试 Go 一次；旧 context 仍写"
  t_eq "$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)|$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no|no" "$1：回落不写 claim/force_fb"
}
bad_rc_case() { # $1=label $2=mode
  reset_case; FAKE_DNS_MODE=$2
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|0|1|0|0" "$1（$2）：回落旧逻辑"
  t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "$1（$2）：回落旧逻辑事件"
  t_eq "$(go_calls)" "1" "$1（$2）：只尝试 Go 一次"
}

bad_rc_case "坏输出" garbage
bad_rc_case "空输出" empty
bad_rc_case "Go 退出 1" err
bad_rc_case "不可执行 126" exec126
bad_rc_case "不可执行 127" exec127
bad_rc_case "timeout 124" timeout

bad_kv_case "坏 action" "$(valid_first_kv | sed 's/^action=fail$/action=sideways/')"
bad_kv_case "fail 调用却返回合法 ok 输出" "$(kv ok 0 ok 0 0 0 0 0 0 none 0 0 0 0 0 1000 0 1)"
bad_kv_case "action/ignore 矛盾" "$(valid_first_kv | sed 's/^ignore=0$/ignore=1/')"
bad_kv_case "坏 new_state 枚举" "$(valid_first_kv | sed 's/^new_state=fail$/new_state=sideways/')"
bad_kv_case "ok 的 new_state 用在 fail" "$(valid_first_kv | sed 's/^new_state=fail$/new_state=ok/')"
bad_kv_case "new_fails 非数字" "$(valid_first_kv | sed 's/^new_fails=1$/new_fails=x/')"
bad_kv_case "new_fails 前导零" "$(valid_first_kv | sed 's/^new_fails=1$/new_fails=01/')"
bad_kv_case "new_fails 非旧+1" "$(valid_first_kv | sed 's/^new_fails=1$/new_fails=2/')"
bad_kv_case "fail 的 new_oks 非 0" "$(valid_first_kv | sed 's/^new_oks=0$/new_oks=1/')"
bad_kv_case "hint 非 0/1" "$(valid_first_kv | sed 's/^hint=1$/hint=2/')"
bad_kv_case "hint_changed 矛盾" "$(valid_first_kv | sed 's/^hint_changed=1$/hint_changed=0/')"
bad_kv_case "first_fail 矛盾" "$(valid_first_kv | sed 's/^first_fail=1$/first_fail=0/')"
bad_kv_case "need_claim 矛盾" "$(valid_first_kv | sed 's/^need_claim=0$/need_claim=1/')"
bad_kv_case "restart 与 restart_kind 矛盾" "$(valid_first_kv | sed -e 's/^restart=0$/restart=1/' -e 's/^need_claim=0$/need_claim=1/' -e 's/^new_last_restart=0$/new_last_restart=1000/')"
bad_kv_case "restart_kind 枚举坏" "$(kv fail 0 fail 1 0 1 1 1 0 weird 0 0 0 0 0 0 0 0)"
bad_kv_case "force_fb 缺 fallback" "$(valid_first_kv | sed 's/^force_fb=0$/force_fb=1/')"
bad_kv_case "force_fb_exp 非 0 但无 force_fb" "$(valid_first_kv | sed 's/^force_fb_exp=0$/force_fb_exp=1120/')"
bad_kv_case "force_fb_exp 已过期" "$(kv fail 0 fail 1 0 1 1 1 0 none 1 1 1 999 1000 0 0 0)"
bad_kv_case "new_last_restart 矛盾" "$(valid_first_kv | sed 's/^new_last_restart=0$/new_last_restart=1000/')"
bad_kv_case "fail 的 ok_event=1" "$(valid_first_kv | sed 's/^ok_event=0$/ok_event=1/')"
bad_kv_case "fail 的 ok_log=1" "$(valid_first_kv | sed 's/^ok_log=0$/ok_log=1/')"
bad_kv_case "缺少 last_ok_log key" "$(valid_first_kv | grep -v '^last_ok_log=')"
bad_kv_case "缺少 action key" "$(valid_first_kv | grep -v '^action=')"
bad_kv_case "grace 忽略却改了状态" "$(kv grace 1 fail 1 0 1 0 0 0 none 0 0 0 0 0 0 0 0)"
bad_kv_case "ignore 字段坏" "$(valid_first_kv | sed 's/^ignore=0$/ignore=2/')"
bad_kv_case "ok action 却 fails=1" "$(kv ok 0 ok 1 0 0 0 0 0 none 0 0 0 0 0 0 0 1)"

# 末尾缺换行/多余未知 key：未知 key 容忍（前向兼容），有效 KV 仍被采用。
reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; FAKE_DNS_MODE=manual
printf '%s\nextra_key=whatever\n' "$(valid_first_kv)" > "$FAKE_DNS_KV_FILE"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT" "fail|1|1" "有效 KV + 未知 key：容忍并采用（前向兼容）"

# 成功路径坏 KV → 回落旧 dns_probe_succeeded（重置/事件/日志仍正确）。
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=900
FAKE_DNS_MODE=manual
kv ok 0 ok 0 4 0 0 0 0 none 0 0 0 0 900 1000 1 1 > "$FAKE_DNS_KV_FILE"
dns_probe_succeeded 960
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_PROBE_OKS|$LAST_DNS_RESTART|$LAST_DNS_OK_LOG" "ok|0|0|4|900|960" "成功 bad KV（last_ok_log 错）：回落旧逻辑并重置/记日志"
t_eq "$(ev_names)|$(go_calls)" "dns_probe_ok|1" "成功 bad KV：回落旧 dp_ok 事件，仅调 Go 一次"
has "$(cat "$LOG_FILE")" "DNS probe: 5353 answers correctly again (1.1.1.1 1.0.0.1; after 2 fails, hint=1, pid=7777)" "成功 bad KV：恢复日志仍用旧 fails/hint"

# 成功调用却返回合法 fail 输出（action=fail 结构自洽但与 result=ok 不符）→ 必须回落旧成功逻辑。
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=900
FAKE_DNS_MODE=manual
kv fail 0 fail 3 0 1 0 0 0 none 0 0 0 0 900 900 0 0 > "$FAKE_DNS_KV_FILE"
dns_probe_succeeded 960
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$LAST_DNS_OK_LOG|$(ev_names)|$(go_calls)" "ok|0|0|960|dns_probe_ok|1" "成功调用却返回 fail action：回落旧成功逻辑（不会被带成 fail 状态）"

echo "== 12. DNS_STATE_GO=0 / 未设默认 1 / 无 ah-netd =="
reset_case; DNS_STATE_GO=0; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "fail|1|1|0" "DNS_STATE_GO=0：旧逻辑首败"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "DNS_STATE_GO=0：旧事件顺序"
t_eq "$(go_calls)" "0" "DNS_STATE_GO=0：不调用 Go"
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1002" "DNS_STATE_GO=0：旧 2-strike 重启"
t_eq "$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "1002" "DNS_STATE_GO=0：旧 claim"
dns_probe_failed 1032
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1032" "DNS_STATE_GO=0：旧 fail3 重启"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "1152" "DNS_STATE_GO=0：旧 force_fb expiry=1152"
t_eq "$(go_calls)" "0" "DNS_STATE_GO=0 全序列：Go 0 次"
DNS_STATE_GO=0
dns_probe_succeeded 1034
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT" "ok|0|0" "DNS_STATE_GO=0：旧成功重置"
t_eq "$(go_calls)|$(ev_count dns_probe_ok)" "0|1" "DNS_STATE_GO=0：成功也不调 Go，旧事件照发"

reset_case; unset DNS_STATE_GO; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(go_calls)" "fail|1|1|1" "DNS_STATE_GO 未设：默认 1，走 Go"
DNS_STATE_GO=1

reset_case; mv "$MODDIR/bin/ah-netd" "$MODDIR/bin/ah-netd.off"
DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0
dns_probe_failed 1000
mv "$MODDIR/bin/ah-netd.off" "$MODDIR/bin/ah-netd"
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(go_calls)" "fail|1|1|0" "无 ah-netd（-x 失败）：回落旧逻辑"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "无 ah-netd：旧事件顺序"

echo "== 13. 阈值：hint_after / restart_after / fallback_after / TTL / cooldown 边界 =="
reset_case; DNS_HINT_AFTER=2; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "1|0|0" "hint_after=2：首败不置 hint、不重启"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context" "hint_after=2：首败无 dns_probe_fallback 事件"
t_eq "$(grep -c 'dns_hint=1' "$LOG_FILE")" "0" "hint_after=2：首败无 hint 日志"
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "2|1|1" "hint_after=2：第二败置 hint 且 2-strike 重启"
t_eq "$(ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback, dns_probe_restart" "hint_after=2：累计事件：首败 fail/context，第二败 fallback→restart"

reset_case; DNS_RESTART_AFTER=3; DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|0|0" "restart_after=3：首败不重启"
dns_probe_failed 1001
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|0|0" "restart_after=3：第二败不重启"
t_eq "$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)" "no" "restart_after=3：第二败不 claim"
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1002" "restart_after=3：第三败重启"
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "1122" "restart_after=3：第三败 force_fb=1002+120"
t_eq "$(sed -n '1p' "$FAKE_LOG" | grep -o -- '--restart-after [0-9]*')" "--restart-after 3" "helper 传 restart_after=3"

reset_case; DNS_FALLBACK_AFTER=2; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "2|1|1002|1122" "fallback_after=2：第二败即 force_fb=1122"
t_eq "$(ev_names)" "dns_probe_restart, dns_upstream_fallback" "fallback_after=2：restart → upstream_fallback"

reset_case; DNS_FALLBACK_AFTER=4; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1002" "fallback_after=4：第三败只重启"
t_eq "$(ev_names)" "dns_probe_restart" "fallback_after=4：无 upstream_fallback"
t_eq "$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no" "fallback_after=4：不写 force_fb"

reset_case; DNS_FALLBACK_TTL=60; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900
dns_probe_failed 1000
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)" "1060" "TTL=60：force_fb=1000+60"
t_eq "$(grep '^dns_upstream_fallback|' "$EV_LOG")" "dns_upstream_fallback|ttl=60" "TTL=60：事件 detail ttl=60"
has "$(cat "$LOG_FILE")" "upstream failover to 223.5.5.5 for 60s; restart 5353 (owner: netmon)" "TTL=60：日志用 60s"

reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1; LAST_DNS_RESTART=971
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(test -e "$NETMON_DIR/dns.restart_req" && echo yes || echo no)" "2|0|971|no" "cool=30：diff=29 不重启、不 claim"
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1; LAST_DNS_RESTART=970
dns_probe_failed 1000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1000" "cool=30：diff=30 重启"

reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900
printf '1000\n' > "$NETMON_DIR/dns.force_fb"
dns_probe_failed 1000
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)|$(ev_names)" "1120|dns_probe_restart, dns_upstream_fallback" "force_fb==now：视为过期，重写 1120 + fallback 事件"
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900
printf '1001\n' > "$NETMON_DIR/dns.force_fb"
dns_probe_failed 1000
t_eq "$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)|$(ev_names)" "1001|dns_probe_restart" "force_fb=now+1：未过期，不重写/无 fallback 事件"

echo "== 14. 成功路径（Go）：重置 / ok 事件 / 60s 日志 / OKS 保持 =="
reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=900
dns_probe_succeeded 960
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$LAST_DNS_RESTART|$LAST_DNS_OK_LOG" "ok|0|4|0|900|960" "成功：state=ok/fails=0/hint=0；OKS/LAST 不动；diff=60 更新 oklog"
t_eq "$(ev_names)|$(go_calls)" "dns_probe_ok|1" "成功：发一次 dns_probe_ok；Go 1 次"
t_eq "$(grep '^dns_probe_ok|' "$EV_LOG")" "dns_probe_ok|1.1.1.1 1.0.0.1" "dns_probe_ok detail=DNS_ANSWER"
has "$(cat "$LOG_FILE")" "DNS probe: 5353 answers correctly again (1.1.1.1 1.0.0.1; after 2 fails, hint=1, pid=7777)" "恢复日志用旧 fails/hint/pid（文案未改）"
has "$(cat "$LOG_FILE")" "DNS probe ok (5353 answered one.one.one.one → 1.1.1.1 1.0.0.1)" "周期 ok 日志文案未改"
t_eq "$(sed -n '1p' "$FAKE_LOG")" "dnsstate --result ok --now 960 --state fail --fails 2 --oks 4 --hint 1 --last-ok-log 900" "成功 Go 参数完整（不读 watch/force_fb）"
dns_probe_succeeded 961
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$LAST_DNS_OK_LOG" "ok|0|0|960" "已恢复后成功：状态保持；961-960<60 不更新/不刷日志"
t_eq "$(ev_count dns_probe_ok)|$(grep -c 'DNS probe ok (5353' "$LOG_FILE")" "1|1" "已恢复后不重复 dns_probe_ok / 周期日志"
t_eq "$(go_calls)" "2" "两次成功各调 Go 1 次"

reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_OKS=3; DNS_PROBE_HINT=0; LAST_DNS_OK_LOG=950
dns_probe_succeeded 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_PROBE_OKS|$LAST_DNS_OK_LOG" "ok|0|0|3|950" "干净成功 diff=50<60：不记日志、LAST_OK_LOG 不变、OKS 保持"
t_eq "$(ev_names)" "" "干净成功：不发 dns_probe_ok"
t_eq "$(grep -c 'DNS probe ok (5353' "$LOG_FILE")" "0" "干净成功未到 60s：无周期日志"

reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_OKS=1; DNS_PROBE_HINT=1; LAST_DNS_OK_LOG=1000
dns_probe_succeeded 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(ev_names)" "ok|0|0|dns_probe_ok" "fails=0 但旧 hint=1：仍发 dns_probe_ok 并清 hint（旧条件保留）"
has "$(cat "$LOG_FILE")" "after 0 fails, hint=1, pid=7777" "fails=0+hint=1 恢复日志用旧 hint=1"

reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=900
DNS_STATE_GO=0
dns_probe_succeeded 960
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$LAST_DNS_OK_LOG|$(go_calls)" "ok|0|0|960|0" "DNS_STATE_GO=0：成功走旧逻辑、不调 Go"
t_eq "$(ev_names)" "dns_probe_ok" "DNS_STATE_GO=0：旧成功事件照发"

echo "== 15. 可选：真实 host ah-netd dnsstate 对齐（AH_DNSSTATE_REAL_BIN） =="
if [ -n "${AH_DNSSTATE_REAL_BIN:-}" ] && [ -x "${AH_DNSSTATE_REAL_BIN:-}" ]; then
  mkdir -p "$WORK/modreal/bin"
  cp "$AH_DNSSTATE_REAL_BIN" "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || t_bad "复制 AH_DNSSTATE_REAL_BIN 失败"
  chmod +x "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || :
  REAL_ALL_LOG="$WORK/real.all"; : > "$REAL_ALL_LOG"; export REAL_ALL_LOG
  cat > "$WORK/modreal/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
printf '%s\n' "$*" >> "$REAL_ALL_LOG"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
  chmod +x "$WORK/modreal/bin/ah-netd" 2>/dev/null || :
  MODDIR="$WORK/modreal"

  reset_case; DNS_PROBE_OKS=4
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(ev_names)" "fail|1|1|dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "真实 Go：首败/事件顺序"
  t_eq "$(sed -n '1p' "$FAKE_LOG")" "dnsstate --result fail --now 1000 --state unknown --fails 0 --oks 4 --hint 0 --grace-until 0 --watch-restart 0 --stopped 0 --last-restart 0 --restart-after 2 --hint-after 1 --cooldown 30 --fallback-after 3 --fallback-ttl 120 --force-fb 0 --last-ok-log 0" "真实 Go：首调参数一致（helper 传参）"

  reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$NETMON_DIR/dns.restart_req" 2>/dev/null)" "2|1|1002|1002" "真实 Go：fail2 重启 + claim"
  t_eq "$(ev_names)" "dns_probe_restart" "真实 Go：fail2 事件"

  reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=1002
  dns_probe_failed 1032
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)|$(ev_names)" "3|1|1152|dns_probe_restart, dns_upstream_fallback" "真实 Go：fail3 重启 + force_fb 1152 + 事件顺序"

  reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_HINT=1; LAST_DNS_RESTART=990
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$NETMON_DIR/dns.force_fb" 2>/dev/null)|$(ev_names)" "3|1|1000|1120|dns_upstream_fallback" "真实 Go：冷却内 + force_fb 过期 → 仅 force_fb claim"

  reset_case; FAKE_STOPPED=1; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; LAST_DNS_RESTART=999999
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(ev_names)" "1|1|1000|dns_probe_fail, dns_probe_fail_context, dns_probe_fallback, dns_probe_restart" "真实 Go：T 立即重启 + 首败事件"
  t_eq "$(test -e "$NETMON_DIR/dns.force_fb" && echo yes || echo no)" "no" "真实 Go：T 不写 force_fb"

  reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=5; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; DNS_GRACE_UNTIL=1001
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$(ev_names)" "ok|2|5|1|0|" "真实 Go：grace 忽略（状态/计数不变、无事件）"

  reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
  printf '997\n' > "$NETMON_DIR/dns.watch_restart"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(ev_names)" "ok|0|0|" "真实 Go：看门狗<4s 忽略"

  reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=1; DNS_PROBE_HINT=1
  printf '1001\n' > "$NETMON_DIR/dns.restart_req"
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(ev_names)" "2|0|0|" "真实 Go：claim skip duplicate（计数生效、不排重启）"
  has "$(cat "$LOG_FILE")" "skip duplicate" "真实 Go：claim 跳过日志"

  reset_case; DNS_PROBE_STATE=fail; DNS_PROBE_FAILS=2; DNS_PROBE_OKS=4; DNS_PROBE_HINT=1; LAST_DNS_RESTART=900; LAST_DNS_OK_LOG=900
  dns_probe_succeeded 960
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$LAST_DNS_RESTART|$LAST_DNS_OK_LOG|$(ev_names)" "ok|0|4|0|900|960|dns_probe_ok" "真实 Go：成功重置/OKS 保持/ok 事件/60s 日志"
  t_eq "$(sed -n '1p' "$FAKE_LOG")" "dnsstate --result ok --now 960 --state fail --fails 2 --oks 4 --hint 1 --last-ok-log 900" "真实 Go：成功调参一致"

  reset_case; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_OKS=3; DNS_PROBE_HINT=0; LAST_DNS_OK_LOG=950
  dns_probe_succeeded 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$LAST_DNS_OK_LOG|$(ev_names)" "ok|0|0|950|" "真实 Go：干净成功不发事件/不更新 60s 日志"

  t_eq "$(wc -l < "$REAL_ALL_LOG" | tr -d ' ')" "10" "真实 Go：本组 10 个用例 = 10 次 dnsstate 调用（无重试）"
  MODDIR="$WORK/mod"
else
  t_ok "跳过真实 host binary 对齐（未设 AH_DNSSTATE_REAL_BIN；可用 WSL + linux/amd64 构建验证）"
fi

t_summary
