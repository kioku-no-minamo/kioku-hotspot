#!/system/bin/sh
# tests/test_hotpolicy.sh —— 1.98 Go 阶段 3a：热点条件纯决策入 Go（ah-netd hotpolicy）+ daemon.sh 接入
#
# 覆盖：
#   1) 源码/静态契约：hotpolicy.go（flags/7 动作枚举/纯函数/KV 格式/CLI）、hotpolicy_test.go 测试名、
#      main.go 子命令+usage（保留旧子串）、daemon.sh 的 HOTPOLICY_GO 默认 1、hotpolicy_go 的调用/严格
#      KV 校验/枚举/一致性/只写 HOTPOLICY_GO_*、Go 动作派发与旧 shell 决策块原文保留、防抖日志
#      N/CLOSE_CONFIRM/reason、check_*/ensure_wifi_on/force/airplane/suspend/idle 未改、无新增 grep 管道；
#   2) 运行时（从 daemon.sh 抽取 hotpolicy-begin..end 决策段 + hotpolicy_go helper + 桩函数，不跑主循环）：
#      - Go 路径：20 个分支（enable/keep-ours/keep-manual/debounce/disable/skip-manual/idle-off、
#        fail_count 先自增、temp 不看 CLOSE_CONFIRM、close_confirm=0/1/2/99、reason=wifi、ok=1 带 reason），
#        逐字断言 Go 调用参数、STATE（ok/reason/fail_count/should_close）与动作/日志；
#      - 回落（HOTPOLICY_GO=0）同 20 分支走原样旧块，不调 Go；
#      - 坏输出/坏 rc：空、垃圾行、缺 key、重复 key、坏枚举、坏数字、前导零、非 old+1、should_close/
#        action 不自洽、reason 不一致、temp 漏 should_close、rc=1/2/124/126/127 → 旧块结果，只调 Go 一次；
#      - 前向兼容：无 reason 行、未知 key、无结尾换行仍采用 Go 输出；
#      - 门卫：HOTPOLICY_GO=2、无 bin、helper 未定义 → 不调 Go 走旧块；HOTPOLICY_GO 未设 → 默认 1 调 Go；
#      - helper 直接参数校验：ok/on/owned 越界、fail_count/close_confirm 负数/前导零/非数字/空 → 不调 Go；
#      - 可选 AH_HOTPOLICY_REAL_BIN=<host ah-netd>：真实 Go 二进制跑同一张 20 分支表 + 裸 CLI 契约。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"
SELF_SH=${AH_TEST_SH:-sh}
SELF="$ROOT/tests/test_hotpolicy.sh"
DAEMON="$ROOT/daemon.sh"
HOTGO="$ROOT/src/ahnetd/hotpolicy.go"
HOTGOT="$ROOT/src/ahnetd/hotpolicy_test.go"
MAIN="$ROOT/src/ahnetd/main.go"
NETD="$ROOT/tests/test_netd.sh"
DOC="$ROOT/docs/63-hotpolicy-go.md"

WORK="${TMPDIR:-/tmp}/ah_test_hotpolicy.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/nobin" "$WORK/rec"
trap 'rm -rf "$WORK"' EXIT INT TERM

# 本机 Windows/MSYS：PATH 里的 timeout 可能是 Windows 自带（不接受 `timeout 10 cmd` 用法）。
# 只把可用的 GNU timeout 放进临时目录提前（与 test_dnsstate.sh 同法）。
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
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_hotpolicy.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$HOTGO" "$HOTGOT" "$MAIN" "$DAEMON" "$NETD" "$SELF" "$DOC"; do
  t_file "$f" "${f##*/} 存在"
done
"$SELF_SH" -n "$DAEMON" 2>/dev/null; t_zero $? "daemon.sh sh -n 通过"
"$SELF_SH" -n "$SELF" 2>/dev/null; t_zero $? "test_hotpolicy.sh sh -n 通过"

HOT_SRC=$(cat "$HOTGO")
HOT_TEST_SRC=$(cat "$HOTGOT")
MAIN_SRC=$(cat "$MAIN")
DAEMON_SRC=$(cat "$DAEMON")
HELPER_SRC=$(fn "$DAEMON" hotpolicy_go)
BLOCK_SRC=$(sed -n '/# hotpolicy-begin/,/# hotpolicy-end/p' "$DAEMON")
HOT_CODE=$(sed 's#//.*$##' "$HOTGO")
HELPER_CODE=$(printf '%s\n' "$HELPER_SRC" | sed 's/#.*$//')

# ---- hotpolicy.go ----
for _flag in --ok --reason --fail-count --close-confirm --hotspot-on --owned; do
  has "$HOT_SRC" "case \"$_flag\":" "hotpolicy 支持 $_flag"
done
has "$HOT_SRC" 'func decideHotPolicy(st hotPolicyState) hotPolicyDecision' "纯决策函数 decideHotPolicy"
has "$HOT_SRC" 'type hotPolicyState struct' "输入结构 hotPolicyState"
has "$HOT_SRC" 'type hotPolicyDecision struct' "决策结构 hotPolicyDecision"
has "$HOT_SRC" 'hotPolicyActionEnable' "动作常量 enable"
has "$HOT_SRC" 'hotPolicyActionDisable' "动作常量 disable"
has "$HOT_SRC" 'hotPolicyActionKeepOurs' "动作常量 keep-ours"
has "$HOT_SRC" 'hotPolicyActionKeepManual' "动作常量 keep-manual"
has "$HOT_SRC" 'hotPolicyActionDebounce' "动作常量 debounce"
has "$HOT_SRC" 'hotPolicyActionSkipManual' "动作常量 skip-manual"
has "$HOT_SRC" 'hotPolicyActionIdleOff' "动作常量 idle-off"
has "$HOT_SRC" '= "enable"' 'enable 枚举字面量'
has "$HOT_SRC" '= "disable"' 'disable 枚举字面量'
has "$HOT_SRC" '= "keep-ours"' 'keep-ours 枚举字面量'
has "$HOT_SRC" '= "keep-manual"' 'keep-manual 枚举字面量'
has "$HOT_SRC" '= "debounce"' 'debounce 枚举字面量'
has "$HOT_SRC" '= "skip-manual"' 'skip-manual 枚举字面量'
has "$HOT_SRC" '= "idle-off"' 'idle-off 枚举字面量'
has "$HOT_SRC" 'defaultHotPolicyCloseConfirm = 2' "CLOSE_CONFIRM 默认 2"
has "$HOT_SRC" 'hotPolicyReasonTemp = "temp"' "temp 特判常量"
has "$HOT_SRC" 'func parseHotPolicyArgs(args []string) (hotPolicyOptions, error)' "flags 解析函数"
has "$HOT_SRC" 'func validHotPolicyReason(s string) bool' "--reason 安全 token 校验"
has "$HOT_SRC" '"new_fail_count=%d\nshould_close=%d\naction=%s\nreason=%s\n"' "固定 4 行 KV 格式"
has "$HOT_SRC" 'func formatHotPolicyResult(d hotPolicyDecision) string' "KV 格式化函数"
has "$HOT_SRC" 'func runHotPolicyCLI(args []string) int' "hotpolicy CLI 入口"
has "$HOT_SRC" 'missing --ok 0|1' "缺 --ok → 参数错"
has "$HOT_SRC" 'd.NewFailCount = st.FailCount + 1' "fail_count 在 should_close 之前自增"
has "$HOT_SRC" 'st.Reason == hotPolicyReasonTemp || d.NewFailCount >= st.CloseConfirm' "should_close = temp || new_fail_count>=close_confirm"
lacks "$HOT_CODE" 'os/exec' "hotpolicy 纯函数：不 exec（无 os/exec）"
lacks "$HOT_CODE" 'exec.Command' "hotpolicy 纯函数：无 exec.Command"
lacks "$HOT_CODE" 'net/http' "hotpolicy 纯函数：无 net/http"
lacks "$HOT_CODE" 'os.ReadFile' "hotpolicy 纯函数：不读文件"
lacks "$HOT_CODE" 'os.WriteFile' "hotpolicy 纯函数：不写文件"
lacks "$HOT_CODE" 'os.Open' "hotpolicy 纯函数：无文件打开"
lacks "$HOT_CODE" 'iptables' "hotpolicy 不写内核策略"
lacks "$HOT_CODE" 'golang.org/x' "只用标准库（无 golang.org/x）"
lacks "$HOT_CODE" 'github.com/' "只用标准库（无第三方包）"

# ---- hotpolicy_test.go ----
for _tf in TestParseHotPolicyArgs TestHotPolicyStateTable TestHotPolicyTempBypassesCloseConfirm \
           TestHotPolicyFailCountIncrementAndRecoverySequence TestHotPolicyMatchesOldShellSemantics \
           TestHotPolicyInvariants TestFormatHotPolicyResult TestRunHotPolicyCLI TestHotPolicyActionEnumCovered; do
  has "$HOT_TEST_SRC" "func $_tf(t *testing.T)" "Go 测试：$_tf"
done
has "$HOT_TEST_SRC" 'func oldShellHotPolicyRef(st hotPolicyState) (newFailCount int, shouldClose bool, action string)' "旧 shell 逐分支直译参照"
has "$HOT_TEST_SRC" 'hotpolicy old/new differential: %d cases, 0 diffs' "穷举差分统计输出"
has "$HOT_TEST_SRC" 'if count < 2000' "差分矩阵下限 2000 组"
has "$HOT_TEST_SRC" 'temp must increment and should_close' "Go 测试：temp 不看 close_confirm"
has "$HOT_TEST_SRC" 'manual hotspot temp' "Go 测试：手动热点 temp 仍 skip-manual"
has "$HOT_TEST_SRC" 'ok=1 即使 reason=temp 也不 should_close' "Go 测试：ok=1 恒 should_close=0"
has "$HOT_TEST_SRC" 'fail charge close_confirm=0 → 首败即 disable（阈值不夹紧）' "Go 测试：close_confirm=0 边界"
has "$HOT_TEST_SRC" 'unknown action %q for in=%+v' "Go 测试：action 枚举不变量"

# ---- main.go ----
has "$MAIN_SRC" 'case "hotpolicy":' "main.go 新增 hotpolicy 分支"
has "$MAIN_SRC" 'return runHotPolicyCLI(args[1:])' "main.go 调 runHotPolicyCLI"
has "$MAIN_SRC" '--version|--check|decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 行插入 hotpolicy（decide 之后、dnsprobe 之前）"
has "$MAIN_SRC" 'dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 保留 test_dnsstate 断言的旧子串"
has "$MAIN_SRC" 'vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 保留 test_wakewait 断言的旧子串"
has "$MAIN_SRC" 'pathprobe|vipprobe|stop' "usage 保留 test_pathvip_probe 断言的旧子串"
has "$MAIN_SRC" 'hotpolicy  pure hotspot condition decision' "usage 说明 hotpolicy"

# ---- daemon.sh：helper 调用/校验/只写临时变量 ----
has "$DAEMON_SRC" 'hotpolicy_go()' "daemon.sh 定义 hotpolicy_go 助手"
has "$HELPER_SRC" 'timeout 10 "${MODDIR:-}/bin/ah-netd" hotpolicy --ok "$ok" --reason "$reason" --fail-count "$fc" --close-confirm "$cc" --hotspot-on "$on" --owned "$owned" 2>/dev/null' "helper 调 ah-netd hotpolicy 并传 6 个输入（timeout 10）"
has "$HELPER_SRC" '126|127) return 1' "helper 不可执行/找不到（126/127）→ 回落"
has "$HELPER_SRC" 'while IFS= read -r line' "helper 解析 KV 行"
for _k in new_fail_count should_close action reason; do
  has "$HELPER_SRC" "$_k)" "helper 解析 $_k"
done
has "$HELPER_SRC" 'case "$act" in enable|disable|keep-ours|keep-manual|debounce|skip-manual|idle-off) ;; *) return 1 ;; esac' "helper 校验 action 7 枚举"
has "$HELPER_SRC" 'case "$sc" in 0|1) ;; *) return 1 ;; esac' "helper 校验 should_close 0|1"
has "$HELPER_SRC" "case \"\$newfc\" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac" "helper 校验 new_fail_count 规范非负十进制"
has "$HELPER_SRC" 'if [ "$seen_r" = 1 ] && [ "$rsn" != "$reason" ]; then return 1; fi' "helper 校验回显 reason 与输入一致（若带 reason）"
has "$HELPER_SRC" 'if [ "$reason" = "temp" ] || [ "$exp_fc" -ge "$cc" ]; then exp_sc=1; else exp_sc=0; fi' "helper 一致性：should_close = temp || new_fail_count>=close_confirm"
has "$HELPER_SRC" '[ "$newfc" = "$exp_fc" ] || return 1' "helper 一致性：new_fail_count=旧+1（ok=1 为 0）"
has "$HELPER_SRC" '[ "$sc" = "$exp_sc" ] || return 1' "helper 一致性：should_close 必须匹配输入"
has "$HELPER_SRC" '[ "$act" = "$exp_act" ] || return 1' "helper 一致性：action 必须匹配 ok/on/owned/should_close"
has "$HELPER_SRC" 'HOTPOLICY_GO_NEW_FAIL_COUNT=$newfc' "helper 写 HOTPOLICY_GO_NEW_FAIL_COUNT"
has "$HELPER_SRC" 'HOTPOLICY_GO_SHOULD_CLOSE=$sc' "helper 写 HOTPOLICY_GO_SHOULD_CLOSE"
has "$HELPER_SRC" 'HOTPOLICY_GO_ACTION=$act' "helper 写 HOTPOLICY_GO_ACTION"
lacks "$HELPER_CODE" 'log_group' "helper 不写日志（由调用方/旧块）"
lacks "$HELPER_CODE" 'enable_hotspot' "helper 不执行 enable_hotspot"
lacks "$HELPER_CODE" 'disable_hotspot' "helper 不执行 disable_hotspot"
lacks "$HELPER_CODE" 'is_hotspot_on' "helper 不读热点状态（调用方传参）"
lacks "$HELPER_CODE" 'check_charging' "helper 不做充电检查"
lacks "$HELPER_CODE" 'check_temp' "helper 不做温度检查"
lacks "$HELPER_CODE" 'check_location' "helper 不做定位检查"
lacks "$HELPER_CODE" 'ensure_wifi_on' "helper 不碰 Wi-Fi 开关"
lacks "$HELPER_CODE" 'event ' "helper 不发事件"
lacks "$HELPER_CODE" 'log ' "helper 不写 log()"
lacks "$HELPER_CODE" 'OWNED' "helper 不直接读写 OWNED 标记"
lacks "$HELPER_CODE" 'grep' "helper 无 grep（无 grep -q 管道）"

# ---- daemon.sh：Go 优先 + 原样旧块 + 动作派发/日志 ----
has "$BLOCK_SRC" '# hotpolicy-begin' "决策段有 hotpolicy-begin 标记（测试可抽取）"
has "$BLOCK_SRC" '# hotpolicy-end' "决策段有 hotpolicy-end 标记"
has "$BLOCK_SRC" 'if [ "${HOTPOLICY_GO:-1}" = "1" ] && command -v hotpolicy_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then' "Go 优先门卫：HOTPOLICY_GO 默认 1 + helper + 可执行"
has "$BLOCK_SRC" 'if is_hotspot_on; then _hp_on=1; else _hp_on=0; fi' "输入：is_hotspot_on → _hp_on"
has "$BLOCK_SRC" 'if [ -f "$OWNED" ]; then _hp_owned=1; else _hp_owned=0; fi' "输入：[ -f OWNED ] → _hp_owned"
has "$BLOCK_SRC" 'if hotpolicy_go "$ok" "$reason" "$fail_count" "$CLOSE_CONFIRM" "$_hp_on" "$_hp_owned"; then' "调用 hotpolicy_go 并传 6 输入"
has "$BLOCK_SRC" 'fail_count=$HOTPOLICY_GO_NEW_FAIL_COUNT' "Go 成功：落 fail_count"
has "$BLOCK_SRC" 'should_close=$HOTPOLICY_GO_SHOULD_CLOSE' "Go 成功：落 should_close"
has "$BLOCK_SRC" 'case "$HOTPOLICY_GO_ACTION" in' "Go 成功：按 action 派发"
has "$BLOCK_SRC" 'enable) enable_hotspot ;;' "Go action=enable → enable_hotspot"
has "$BLOCK_SRC" 'disable) disable_hotspot ;;' "Go action=disable → disable_hotspot"
has "$BLOCK_SRC" 'keep-ours) log_group act "keep-ours" "· conditions met, hotspot kept (opened by this script)" ;;' "Go action=keep-ours → 原日志"
has "$BLOCK_SRC" 'keep-manual) log_group act "keep-manual" "· conditions met, hotspot was opened manually, leaving it alone" ;;' "Go action=keep-manual → 原日志"
has "$BLOCK_SRC" 'debounce) log_group act "debounce" "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round" ;;' "Go action=debounce → 原日志（N/CLOSE_CONFIRM/reason）"
has "$BLOCK_SRC" 'skip-manual) log_group act "skip-manual" "· conditions not met, but hotspot was opened manually, not closing it" ;;' "Go action=skip-manual → 原日志"
has "$BLOCK_SRC" 'idle-off) log_group act "idle-off" "· conditions not met, hotspot stays off" ;;' "Go action=idle-off → 原日志"
has "$BLOCK_SRC" 'if [ "$_hp_go" = "0" ]; then' "Go 失败/关闭时进入旧 shell 决策块"
has "$BLOCK_SRC" 'fail_count=$((fail_count + 1))' "旧块保留：fail_count 自增"
has "$BLOCK_SRC" 'temp) should_close=1 ;;' "旧块保留：temp 不看 CLOSE_CONFIRM"
has "$BLOCK_SRC" '*)    [ "$fail_count" -ge "$CLOSE_CONFIRM" ] && should_close=1 ;;' "旧块保留：其它原因按 CLOSE_CONFIRM 判阈"
has "$BLOCK_SRC" 'if [ "$should_close" = "1" ]; then' "旧块保留：owned+should_close → disable"
has "$BLOCK_SRC" 'log_group act "debounce" "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round"' "旧块保留：debounce 日志文案"
t_eq "$(grep -c 'fail_count=$((fail_count + 1))' "$DAEMON")" "1" "daemon.sh 只有旧块保留 fail_count 自增（Go 路径不重算）"
t_eq "$(grep -c 'temp) should_close=1 ;;' "$DAEMON")" "1" "daemon.sh 只有旧块保留 temp → should_close=1"
t_eq "$(grep -c 'log_group act "debounce"' "$DAEMON")" "2" "debounce 日志：Go 派发 + 旧块各 1 处"
for _act in keep-ours keep-manual skip-manual idle-off; do
  t_eq "$(grep -c "log_group act \"$_act\"" "$DAEMON")" "2" "$_act 日志：Go 派发 + 旧块各 1 处"
done
t_eq "$(grep -c 'HOTPOLICY_GO_NEW_FAIL_COUNT' "$DAEMON")" "3" "HOTPOLICY_GO_NEW_FAIL_COUNT：注释 + helper 写 + 主循环读"
t_eq "$(grep -c 'HOTPOLICY_GO_SHOULD_CLOSE' "$DAEMON")" "3" "HOTPOLICY_GO_SHOULD_CLOSE：注释 + helper 写 + 主循环读"
t_eq "$(grep -c 'HOTPOLICY_GO_ACTION' "$DAEMON")" "3" "HOTPOLICY_GO_ACTION：注释 + helper 写 + 主循环读"

# ---- 保留不动：条件采集/force/airplane/suspend/idle/默认阈值 ----
has "$DAEMON_SRC" ': "${CLOSE_CONFIRM:=2}"' "CLOSE_CONFIRM 默认 2 未改"
has "$DAEMON_SRC" 'check_charging || { ok=0; reason="charge"; }' "check_charging 条件段保留"
has "$DAEMON_SRC" 'check_temp || { ok=0; reason="temp"; }' "check_temp 条件段保留"
has "$DAEMON_SRC" '[ "$ok" = "1" ] && ensure_wifi_on' "ensure_wifi_on 保留在定位之前"
has "$DAEMON_SRC" 'check_location || { ok=0; reason="geo"; }' "check_location 条件段保留"
has "$DAEMON_SRC" 'if airplane_guard; then' "airplane_guard 早退保留"
has "$DAEMON_SRC" 'if [ -f "$FORCE_FILE" ]; then' "force 早退保留"
has "$DAEMON_SRC" 'if [ -f "$SUSPEND_FILE" ]; then' "suspend 早退保留"
has "$DAEMON_SRC" 'if [ "$ok" = "1" ] && is_hotspot_on && [ -f "$OWNED" ] && limit_on "$IDLE_OFF_MIN"; then' "idle 自动关闭段保留"
has "$BLOCK_SRC" 'enable_hotspot' "动作 enable_hotspot 仍由 daemon 执行"
has "$BLOCK_SRC" 'disable_hotspot' "动作 disable_hotspot 仍由 daemon 执行"
lacks "$BLOCK_SRC" 'grep' "决策段无 grep（无 grep -q 管道）"
lacks "$BLOCK_SRC" 'check_charging' "决策段不包含 check_charging（仍在段外）"
lacks "$BLOCK_SRC" 'cleanup' "决策段无清理/退出逻辑"

echo "== 2. 准备 harness（抽取 daemon.sh 决策段 + helper + 桩） =="
HELPER_FILE="$WORK/helper.fn"
BLOCK_FILE="$WORK/block.fn"
printf '%s\n' "$HELPER_SRC" > "$HELPER_FILE"
printf '%s\n' "$BLOCK_SRC" > "$BLOCK_FILE"
t_file "$HELPER_FILE" "已抽取 hotpolicy_go 函数"
t_file "$BLOCK_FILE" "已抽取 hotpolicy 决策段"

cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
if [ -n "${FAKE_HOTPOLICY_FILE:-}" ]; then
  cat "$FAKE_HOTPOLICY_FILE"
elif [ -n "${FAKE_HOTPOLICY_OUT:-}" ]; then
  printf '%s\n' "$FAKE_HOTPOLICY_OUT"
fi
exit "${FAKE_RC:-0}"
EOF
chmod +x "$WORK/mod/bin/ah-netd" 2>/dev/null || :

cat > "$WORK/harness.head" <<'EOF'
#!/bin/sh
# 自动生成的 hotpolicy 决策段 harness（仅测试用；不执行 daemon 主循环/真实动作）。
if [ "${HP_NO_HELPER:-0}" != "1" ]; then
  . "$1"
fi
MODDIR="$HP_MODDIR"
OWNED="$HP_OWNED_FILE"
ok="$HP_OK"
reason="$HP_REASON"
fail_count="$HP_FAIL_COUNT"
CLOSE_CONFIRM="$HP_CLOSE_CONFIRM"
HOTPOLICY_GO="$HP_GO"
REC="$HP_REC"
: > "$REC"
is_hotspot_on() { [ "${HP_ON:-0}" = "1" ]; }
enable_hotspot() { printf 'enable\n' >> "$REC"; }
disable_hotspot() { printf 'disable\n' >> "$REC"; }
log_group() { printf 'log_group|%s|%s|%s\n' "$1" "$2" "$3" >> "$REC"; }
run_decide() {
EOF

cat > "$WORK/harness.tail" <<'EOF'
}
if [ "${HP_DIRECT:-0}" = "1" ]; then
  HOTPOLICY_GO_NEW_FAIL_COUNT=""
  HOTPOLICY_GO_SHOULD_CLOSE=""
  HOTPOLICY_GO_ACTION=""
  hotpolicy_go "$HP_OK" "$HP_REASON" "$HP_FAIL_COUNT" "$HP_CLOSE_CONFIRM" "$HP_ON" "$HP_OWNED"
  _hprc=$?
  printf 'HELPER|%s|%s|%s|%s\n' "$_hprc" "${HOTPOLICY_GO_NEW_FAIL_COUNT:-}" "${HOTPOLICY_GO_SHOULD_CLOSE:-}" "${HOTPOLICY_GO_ACTION:-}"
  exit 0
fi
run_decide
_hprc=$?
printf 'STATE|%s|%s|%s|%s|%s\n' "$ok" "$reason" "$fail_count" "$should_close" "$_hprc"
printf 'ACTION|%s\n' "${HOTPOLICY_GO_ACTION:-}"
EOF
cat "$WORK/harness.head" "$BLOCK_FILE" "$WORK/harness.tail" > "$WORK/harness.sh"
t_file "$WORK/harness.sh" "harness 生成成功"

RUN_OUT="$WORK/out"; RUN_ERR="$WORK/err"; RUN_REC="$WORK/rec/actions"; RUN_FAKE="$WORK/fake.log"
OWNED_FILE="$WORK/owned"
RUN_RC=0; RUN_STDOUT=""; RUN_STDERR=""; RUN_ACTIONS=""; RUN_CALLS=""

# run_case MODDIR OK REASON FAIL_COUNT CLOSE_CONFIRM ON OWNED [HOTPOLICY_GO]
run_case() {
  _rc_mod="$1"; _rc_ok="$2"; _rc_reason="$3"; _rc_fc="$4"; _rc_cc="$5"; _rc_on="$6"; _rc_owned="$7"; _rc_go="${8-1}"
  if [ "$_rc_owned" = "1" ]; then : > "$OWNED_FILE"; else rm -f "$OWNED_FILE"; fi
  : > "$RUN_REC"; : > "$RUN_FAKE"
  HP_MODDIR="$_rc_mod" HP_OWNED_FILE="$OWNED_FILE" HP_OK="$_rc_ok" HP_REASON="$_rc_reason" \
    HP_FAIL_COUNT="$_rc_fc" HP_CLOSE_CONFIRM="$_rc_cc" HP_ON="$_rc_on" HP_OWNED="$_rc_owned" \
    HP_GO="$_rc_go" HP_REC="$RUN_REC" HP_DIRECT="${HP_DIRECT:-0}" HP_NO_HELPER="${HP_NO_HELPER:-0}" \
    FAKE_LOG="$RUN_FAKE" FAKE_RC="${FAKE_RC:-0}" FAKE_HOTPOLICY_OUT="${FAKE_HOTPOLICY_OUT:-}" \
    FAKE_HOTPOLICY_FILE="${FAKE_HOTPOLICY_FILE:-}" \
    "$SELF_SH" "$WORK/harness.sh" "$HELPER_FILE" "$BLOCK_FILE" > "$RUN_OUT" 2> "$RUN_ERR"
  RUN_RC=$?
  RUN_STDOUT=$(cat "$RUN_OUT" 2>/dev/null)
  RUN_STDERR=$(cat "$RUN_ERR" 2>/dev/null)
  RUN_ACTIONS=$(cat "$RUN_REC" 2>/dev/null)
  RUN_CALLS=$(cat "$RUN_FAKE" 2>/dev/null)
}

expected_record() {
  case "$1" in
    enable) printf 'enable' ;;
    disable) printf 'disable' ;;
    keep-ours) printf 'log_group|act|keep-ours|· conditions met, hotspot kept (opened by this script)' ;;
    keep-manual) printf 'log_group|act|keep-manual|· conditions met, hotspot was opened manually, leaving it alone' ;;
    debounce) printf 'log_group|act|debounce|· conditions not met yet (%s/%s, %s), hotspot kept, waiting for next round' "$2" "$3" "$4" ;;
    skip-manual) printf 'log_group|act|skip-manual|· conditions not met, but hotspot was opened manually, not closing it' ;;
    idle-off) printf 'log_group|act|idle-off|· conditions not met, hotspot stays off' ;;
    *) printf 'UNKNOWN-ACTION(%s)' "$1" ;;
  esac
}

arg_line() {
  printf 'hotpolicy --ok %s --reason %s --fail-count %s --close-confirm %s --hotspot-on %s --owned %s' \
    "$1" "$2" "$3" "$4" "$5" "$6"
}

# 分支表：name|ok|reason|fail_count|close_confirm|hotspot_on|owned|new_fail_count|should_close|action
BRANCHES="$WORK/branches.tsv"
cat > "$BRANCHES" <<'EOF'
ok-off-enable|1||5|2|0|1|0|0|enable
ok-on-ours|1||0|2|1|1|0|0|keep-ours
ok-on-manual|1||0|2|1|0|0|0|keep-manual
ok-stale-owned-enable|1||5|2|0|1|0|0|enable
ok-reason-temp|1|temp|4|0|1|1|0|0|keep-ours
fail-charge-debounce|0|charge|0|2|1|1|1|0|debounce
fail-charge-disable|0|charge|1|2|1|1|2|1|disable
fail-charge-over|0|charge|5|2|1|1|6|1|disable
fail-charge-cc1|0|charge|0|1|1|1|1|1|disable
fail-charge-cc0|0|charge|0|0|1|1|1|1|disable
fail-geo-disable|0|geo|1|2|1|1|2|1|disable
fail-temp-bypass|0|temp|0|99|1|1|1|1|disable
fail-temp-manual|0|temp|0|2|1|0|1|1|skip-manual
fail-temp-off|0|temp|0|2|0|0|1|1|idle-off
fail-manual-debounce|0|charge|0|2|1|0|1|0|skip-manual
fail-manual-over|0|charge|5|2|1|0|6|1|skip-manual
fail-off-debounce|0|charge|0|2|0|1|1|0|idle-off
fail-off-close|0|charge|2|2|0|0|3|1|idle-off
fail-wifi-debounce|0|wifi|0|2|1|1|1|0|debounce
fail-wifi-disable|0|wifi|1|2|1|1|2|1|disable
EOF

go_row() {
  _g_name="$1"; _g_ok="$2"; _g_reason="$3"; _g_fc="$4"; _g_cc="$5"; _g_on="$6"; _g_owned="$7"
  _g_nfc="$8"; _g_sc="$9"; _g_act="${10}"
  FAKE_RC=0; FAKE_HOTPOLICY_FILE=""
  FAKE_HOTPOLICY_OUT=$(printf 'new_fail_count=%s\nshould_close=%s\naction=%s\nreason=%s' "$_g_nfc" "$_g_sc" "$_g_act" "$_g_reason")
  run_case "$WORK/mod" "$_g_ok" "$_g_reason" "$_g_fc" "$_g_cc" "$_g_on" "$_g_owned" 1
  t_eq "$RUN_STDOUT" "$(printf 'STATE|%s|%s|%s|%s|0\nACTION|%s' "$_g_ok" "$_g_reason" "$_g_nfc" "$_g_sc" "$_g_act")" "$_g_name：Go 路径状态/动作"
  t_eq "$RUN_ACTIONS" "$(expected_record "$_g_act" "$_g_nfc" "$_g_cc" "$_g_reason")" "$_g_name：Go 路径动作/日志"
  t_eq "$RUN_CALLS" "$(arg_line "$_g_ok" "$_g_reason" "$_g_fc" "$_g_cc" "$_g_on" "$_g_owned")" "$_g_name：Go 调用参数/次数"
}

legacy_row() {
  _l_name="$1"; _l_ok="$2"; _l_reason="$3"; _l_fc="$4"; _l_cc="$5"; _l_on="$6"; _l_owned="$7"
  _l_nfc="$8"; _l_sc="$9"; _l_act="${10}"
  FAKE_RC=0; FAKE_HOTPOLICY_FILE=""; FAKE_HOTPOLICY_OUT=""
  run_case "$WORK/mod" "$_l_ok" "$_l_reason" "$_l_fc" "$_l_cc" "$_l_on" "$_l_owned" 0
  t_eq "$RUN_STDOUT" "$(printf 'STATE|%s|%s|%s|%s|0\nACTION|' "$_l_ok" "$_l_reason" "$_l_nfc" "$_l_sc")" "$_l_name：HOTPOLICY_GO=0 旧块状态"
  t_eq "$RUN_ACTIONS" "$(expected_record "$_l_act" "$_l_nfc" "$_l_cc" "$_l_reason")" "$_l_name：HOTPOLICY_GO=0 旧块动作/日志"
  t_eq "$RUN_CALLS" "" "$_l_name：HOTPOLICY_GO=0 不调 Go"
}

echo "== 3. 运行时：20 分支（Go 路径 + HOTPOLICY_GO=0 旧块） =="
while IFS='|' read -r _b_name _b_ok _b_reason _b_fc _b_cc _b_on _b_owned _b_nfc _b_sc _b_act; do
  [ -z "$_b_name" ] && continue
  go_row "$_b_name" "$_b_ok" "$_b_reason" "$_b_fc" "$_b_cc" "$_b_on" "$_b_owned" "$_b_nfc" "$_b_sc" "$_b_act"
  legacy_row "$_b_name" "$_b_ok" "$_b_reason" "$_b_fc" "$_b_cc" "$_b_on" "$_b_owned" "$_b_nfc" "$_b_sc" "$_b_act"
done < "$BRANCHES"

echo "== 4. 运行时：前向兼容（无 reason 行 / 未知 key / 无结尾换行仍采用 Go） =="
accept_raw_case() {
  _a_name="$1"; _a_raw="$2"
  printf '%b' "$_a_raw" > "$WORK/good.out"
  FAKE_RC=0; FAKE_HOTPOLICY_OUT=""; FAKE_HOTPOLICY_FILE="$WORK/good.out"
  run_case "$WORK/mod" 0 charge 0 2 1 1 1
  t_eq "$RUN_STDOUT" "$(printf 'STATE|0|charge|1|0|0\nACTION|debounce')" "$_a_name：采用 Go 输出"
  t_eq "$RUN_ACTIONS" "$(expected_record debounce 1 2 charge)" "$_a_name：动作/日志"
  t_eq "$RUN_CALLS" "$(arg_line 0 charge 0 2 1 1)" "$_a_name：只调 Go 一次"
}
accept_raw_case "无 reason 行" 'new_fail_count=1\nshould_close=0\naction=debounce\n'
accept_raw_case "未知 key 容忍" 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\nfoo=bar\n'
accept_raw_case "无结尾换行" 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge'

echo "== 5. 运行时：坏输出 / 坏 rc → 回落原样旧块，只调 Go 一次 =="
# fallback_case NAME RAW RC OK REASON FC CC ON OWNED WANT_FC WANT_SC WANT_ACTION
fallback_case() {
  _f_name="$1"; _f_raw="$2"; _f_rc="$3"; shift 3
  _f_ok="$1"; _f_reason="$2"; _f_fc="$3"; _f_cc="$4"; _f_on="$5"; _f_owned="$6"
  _f_nfc="$7"; _f_sc="$8"; _f_act="$9"
  printf '%b' "$_f_raw" > "$WORK/bad.out"
  FAKE_RC="$_f_rc"; FAKE_HOTPOLICY_OUT=""; FAKE_HOTPOLICY_FILE="$WORK/bad.out"
  run_case "$WORK/mod" "$_f_ok" "$_f_reason" "$_f_fc" "$_f_cc" "$_f_on" "$_f_owned" 1
  t_eq "$RUN_STDOUT" "$(printf 'STATE|%s|%s|%s|%s|0\nACTION|' "$_f_ok" "$_f_reason" "$_f_nfc" "$_f_sc")" "$_f_name：坏输出回落旧块状态"
  t_eq "$RUN_ACTIONS" "$(expected_record "$_f_act" "$_f_nfc" "$_f_cc" "$_f_reason")" "$_f_name：坏输出回落旧块动作/日志"
  t_eq "$RUN_CALLS" "$(arg_line "$_f_ok" "$_f_reason" "$_f_fc" "$_f_cc" "$_f_on" "$_f_owned")" "$_f_name：只尝试 Go 一次"
}
# 公共输入：ok=0 charge fc=0 cc=2 on=1 owned=1 → 旧块：new_fail_count=1 should_close=0 debounce。
bad_kv_case() { fallback_case "$1" "$2" "${3:-0}" 0 charge 0 2 1 1 1 0 debounce; }

bad_kv_case "空输出" ''
bad_kv_case "垃圾文本" 'not a kv\n'
bad_kv_case "缺 new_fail_count" 'should_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "缺 should_close" 'new_fail_count=1\naction=debounce\nreason=charge\n'
bad_kv_case "缺 action" 'new_fail_count=1\nshould_close=0\nreason=charge\n'
bad_kv_case "坏 action 枚举" 'new_fail_count=1\nshould_close=0\naction=nope\nreason=charge\n'
bad_kv_case "坏 should_close=2" 'new_fail_count=1\nshould_close=2\naction=debounce\nreason=charge\n'
bad_kv_case "坏 should_close=yes" 'new_fail_count=1\nshould_close=yes\naction=debounce\nreason=charge\n'
bad_kv_case "new_fail_count=abc" 'new_fail_count=abc\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "new_fail_count=-1" 'new_fail_count=-1\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "new_fail_count 前导零 01" 'new_fail_count=01\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "new_fail_count 空" 'new_fail_count=\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "new_fail_count 不是旧值+1（2）" 'new_fail_count=2\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "should_close 与输入不自洽（1 应为 0）" 'new_fail_count=1\nshould_close=1\naction=debounce\nreason=charge\n'
bad_kv_case "action 与 should_close 不自洽（disable 但 sc=0）" 'new_fail_count=1\nshould_close=0\naction=disable\nreason=charge\n'
bad_kv_case "action 与 ok 不自洽（ok=0 却 enable）" 'new_fail_count=1\nshould_close=0\naction=enable\nreason=charge\n'
bad_kv_case "action 与 on/owned 不自洽（idle-off）" 'new_fail_count=1\nshould_close=0\naction=idle-off\nreason=charge\n'
bad_kv_case "reason 回显不一致（geo != charge）" 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=geo\n'
bad_kv_case "重复 action" 'new_fail_count=1\nshould_close=0\naction=debounce\naction=debounce\nreason=charge\n'
bad_kv_case "重复 reason" 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\nreason=charge\n'
bad_kv_case "重复 new_fail_count" 'new_fail_count=1\nnew_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "空 key 行" '=x\nnew_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\n'
bad_kv_case "夹杂无等号行" 'new_fail_count=1\nshould_close=0\nBROKEN\naction=debounce\nreason=charge\n'
# temp 漏 should_close：输入 temp cc=99 应 should_close=1；Go 说 0 → helper 拒绝 → 旧块 disable。
fallback_case "temp 漏 should_close 回落" 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=temp\n' 0 0 temp 0 99 1 1 1 1 disable
# 达阈值却 debounce：输入 fc=1 cc=2 应 new=2 sc=1 disable；Go 说 debounce → 拒绝 → 旧块 disable。
fallback_case "达阈值却 debounce 回落" 'new_fail_count=2\nshould_close=0\naction=debounce\nreason=charge\n' 0 0 charge 1 2 1 1 2 1 disable
# 非法 rc：126/127（不可执行/找不到）、124（timeout）、2（参数错）、1（写失败）、42。
for _badrc in 1 2 42 124 126 127; do
  fallback_case "rc=$_badrc" '' "$_badrc" 0 charge 0 2 1 1 1 0 debounce
done

echo "== 6. 运行时：门卫（HOTPOLICY_GO=0/2/未设/无 bin/helper 未定义） =="
# 为后续用例准备一份合法 Go 输出（若被调用会返回 debounce）。
GOOD_OUT=$(printf 'new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge')
skip_go_case() {
  _s_name="$1"; _s_mod="$2"; _s_go="$3"; _s_nh="${4:-0}"
  HP_NO_HELPER="$_s_nh"
  FAKE_RC=0; FAKE_HOTPOLICY_OUT="$GOOD_OUT"; FAKE_HOTPOLICY_FILE=""
  run_case "$_s_mod" 0 charge 0 2 1 1 "$_s_go"
  HP_NO_HELPER=0
  t_eq "$RUN_STDOUT" "$(printf 'STATE|0|charge|1|0|0\nACTION|')" "$_s_name：不调 Go、旧块状态"
  t_eq "$RUN_ACTIONS" "$(expected_record debounce 1 2 charge)" "$_s_name：不调 Go、旧块动作/日志"
  t_eq "$RUN_CALLS" "" "$_s_name：Go 调用 0 次"
}
skip_go_case "HOTPOLICY_GO=0" "$WORK/mod" 0
skip_go_case "HOTPOLICY_GO=2（只认 1）" "$WORK/mod" 2
skip_go_case "无 bin/ah-netd" "$WORK/nobin" 1
skip_go_case "helper 未定义（旧测试只 eval 旧块场景）" "$WORK/mod" 1 1

# 默认（HOTPOLICY_GO 未设）→ 调 Go。
FAKE_RC=0; FAKE_HOTPOLICY_OUT="$GOOD_OUT"; FAKE_HOTPOLICY_FILE=""
run_case "$WORK/mod" 0 charge 0 2 1 1 ""
t_eq "$RUN_STDOUT" "$(printf 'STATE|0|charge|1|0|0\nACTION|debounce')" "HOTPOLICY_GO 未设：默认走 Go（ACTION 来自 Go）"
t_eq "$RUN_ACTIONS" "$(expected_record debounce 1 2 charge)" "HOTPOLICY_GO 未设：动作/日志"
t_eq "$RUN_CALLS" "$(arg_line 0 charge 0 2 1 1)" "HOTPOLICY_GO 未设：Go 调用 1 次"

echo "== 7. 运行时：helper 直接参数校验（坏输入不调 Go） =="
HP_DIRECT=1
direct_bad() {
  _d_name="$1"; _d_ok="$2"; _d_reason="$3"; _d_fc="$4"; _d_cc="$5"; _d_on="$6"; _d_owned="$7"
  FAKE_RC=0; FAKE_HOTPOLICY_OUT="$GOOD_OUT"; FAKE_HOTPOLICY_FILE=""
  run_case "$WORK/mod" "$_d_ok" "$_d_reason" "$_d_fc" "$_d_cc" "$_d_on" "$_d_owned" 1
  t_eq "$RUN_STDOUT" 'HELPER|1|||' "$_d_name：helper 返回 1、不写结果变量"
  t_eq "$RUN_CALLS" "" "$_d_name：参数不合法 → 不调 Go"
}
direct_bad "坏 ok=2" 2 charge 0 2 1 1
direct_bad "坏 ok=yes" yes charge 0 2 1 1
direct_bad "坏 ok 空" "" charge 0 2 1 1
direct_bad "坏 owned=2" 0 charge 0 2 1 2
direct_bad "坏 owned=yes" 0 charge 0 2 1 yes
direct_bad "坏 hotspot_on=2" 0 charge 0 2 2 1
direct_bad "坏 hotspot_on=-1" 0 charge 0 2 -1 1
direct_bad "坏 fail_count=-1" 0 charge -1 2 1 1
direct_bad "坏 fail_count=01" 0 charge 01 2 1 1
direct_bad "坏 fail_count=abc" 0 charge abc 2 1 1
direct_bad "坏 fail_count 空" 0 charge "" 2 1 1
direct_bad "坏 close_confirm=-1" 0 charge 0 -1 1 1
direct_bad "坏 close_confirm=02" 0 charge 0 02 1 1
direct_bad "坏 close_confirm=abc" 0 charge 0 abc 1 1
direct_bad "坏 close_confirm 空" 0 charge 0 "" 1 1

# helper 正向直调：结果变量 + 参数逐字一致（ok=0 charge fc=0 cc=2 on=1 owned=1 → 1/0/debounce）。
FAKE_RC=0; FAKE_HOTPOLICY_OUT="$GOOD_OUT"; FAKE_HOTPOLICY_FILE=""
run_case "$WORK/mod" 0 charge 0 2 1 1 1
t_eq "$RUN_STDOUT" 'HELPER|0|1|0|debounce' "helper 直调：有效输入 → 0 / new=1 / sc=0 / debounce"
t_eq "$RUN_CALLS" "$(arg_line 0 charge 0 2 1 1)" "helper 直调：Go 参数逐字一致"
# helper 正向直调：ok=1 on=1 manual → 0/0/0/keep-manual。
FAKE_RC=0; FAKE_HOTPOLICY_OUT=$(printf 'new_fail_count=0\nshould_close=0\naction=keep-manual\nreason='); FAKE_HOTPOLICY_FILE=""
run_case "$WORK/mod" 1 "" 3 2 1 0 1
t_eq "$RUN_STDOUT" 'HELPER|0|0|0|keep-manual' "helper 直调：ok=1 + manual → keep-manual 且 fail_count 归 0"
t_eq "$RUN_CALLS" "$(arg_line 1 "" 3 2 1 0)" "helper 直调：ok=1 参数逐字一致"
# helper 直调坏 KV：重复 key / 缺 key → 1。
printf 'new_fail_count=1\nnew_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\n' > "$WORK/dup.out"
FAKE_RC=0; FAKE_HOTPOLICY_OUT=""; FAKE_HOTPOLICY_FILE="$WORK/dup.out"
run_case "$WORK/mod" 0 charge 0 2 1 1 1
t_eq "$RUN_STDOUT" 'HELPER|1|||' "helper 直调：重复 key → 返回 1"
t_eq "$RUN_CALLS" "$(arg_line 0 charge 0 2 1 1)" "helper 直调：坏 KV 只调 Go 一次"
printf 'new_fail_count=1\nshould_close=0\nreason=charge\n' > "$WORK/miss.out"
FAKE_RC=0; FAKE_HOTPOLICY_OUT=""; FAKE_HOTPOLICY_FILE="$WORK/miss.out"
run_case "$WORK/mod" 0 charge 0 2 1 1 1
t_eq "$RUN_STDOUT" 'HELPER|1|||' "helper 直调：缺 action → 返回 1"
HP_DIRECT=0

echo "== 8. 可选：真实 host ah-netd hotpolicy 对齐（AH_HOTPOLICY_REAL_BIN） =="
if [ -n "${AH_HOTPOLICY_REAL_BIN:-}" ] && [ -x "${AH_HOTPOLICY_REAL_BIN:-}" ]; then
  mkdir -p "$WORK/modreal/bin"
  cp "$AH_HOTPOLICY_REAL_BIN" "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || t_bad "复制 AH_HOTPOLICY_REAL_BIN 失败"
  chmod +x "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || :
  cat > "$WORK/modreal/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
  chmod +x "$WORK/modreal/bin/ah-netd" 2>/dev/null || :

  # 裸 CLI：usage + 最小决策 + temp + 参数错 exit 2。
  _help=$("$WORK/modreal/bin/ah-netd.real" --help 2>&1)
  has "$_help" 'hotpolicy' "真实 Go：--help 列出 hotpolicy"
  _rout=$("$WORK/modreal/bin/ah-netd.real" hotpolicy --ok 1 --hotspot-on 0 --owned 0 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|new_fail_count=0
should_close=0
action=enable
reason=" "真实 Go：--ok 1 → enable（rc0/4 行 KV）"
  _rout=$("$WORK/modreal/bin/ah-netd.real" hotpolicy --ok 0 --reason temp --fail-count 0 --close-confirm 99 --hotspot-on 1 --owned 1 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|new_fail_count=1
should_close=1
action=disable
reason=temp" "真实 Go：temp 不看 close_confirm=99 → disable"
  _rout=$("$WORK/modreal/bin/ah-netd.real" hotpolicy --ok 2 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "2|" "真实 Go：--ok 2 → exit 2、无 stdout"
  _rout=$("$WORK/modreal/bin/ah-netd.real" hotpolicy --ok 1 --hotspot-on 1 --owned 1 --close-confirm abc 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "2|" "真实 Go：坏 --close-confirm → exit 2、无 stdout"

  # 同一张 20 分支表走真实 Go。
  while IFS='|' read -r _b_name _b_ok _b_reason _b_fc _b_cc _b_on _b_owned _b_nfc _b_sc _b_act; do
    [ -z "$_b_name" ] && continue
    FAKE_RC=0; FAKE_HOTPOLICY_OUT=""; FAKE_HOTPOLICY_FILE=""
    run_case "$WORK/modreal" "$_b_ok" "$_b_reason" "$_b_fc" "$_b_cc" "$_b_on" "$_b_owned" 1
    t_eq "$RUN_STDOUT" "$(printf 'STATE|%s|%s|%s|%s|0\nACTION|%s' "$_b_ok" "$_b_reason" "$_b_nfc" "$_b_sc" "$_b_act")" "真实 Go：$_b_name 状态/动作"
    t_eq "$RUN_ACTIONS" "$(expected_record "$_b_act" "$_b_nfc" "$_b_cc" "$_b_reason")" "真实 Go：$_b_name 动作/日志"
    t_eq "$RUN_CALLS" "$(arg_line "$_b_ok" "$_b_reason" "$_b_fc" "$_b_cc" "$_b_on" "$_b_owned")" "真实 Go：$_b_name 调用参数"
  done < "$BRANCHES"
else
  t_ok "跳过真实 host binary 对齐（未设 AH_HOTPOLICY_REAL_BIN；可用 WSL + linux/amd64 构建验证）"
fi

t_summary
