#!/system/bin/sh
# tests/test_daphase.sh —— 1.99 Go 阶段 3b：daemon 优先级/动作纯决策入 Go（ah-netd daphase）+ daemon.sh 接入
#
# 覆盖：
#   1) 源码/静态契约：daphase.go（18 flags/4 phase 枚举/决定顺序 airplane>force>suspend>normal/airplane
#      guard 与 airplane restore 各分支/16 行 KV 顺序/默认 flags/纯函数）、daphase_test.go 测试名与差分、
#      main.go 子命令+usage、tests/test_netd.sh 存在并引用 daphase、daemon.sh 的 DAPHASE_GO 默认 1、
#      daphase_go helper（18 入参/调用/16 行严格 KV/枚举/自洽校验/只写 DAPHASE_GO_*）、主循环 Go 路径与
#      原样旧 airplane_guard / force / suspend 分支保留、airplane_guard/airplane_restore 原文、无 grep -q；
#   2) 运行时：从 daemon.sh 抽取 daphase_go helper + daphase-begin..end 决策段，桩掉动作/日志/状态函数
#      （不跑真实 daemon 主循环、不改系统），fake ah-netd 记录参数并回放可控 stdout/rc：
#      - helper 直调（18 位置参数校验、合法/非法 KV、枚举、自洽、rc、只写结果变量）；
#      - 主循环 Go 路径分支表（airplane 接管/手动保留/射频旗标、restore、force 优先于 suspend、
#        suspend hold/disable、suspend discharging 清除→normal、normal）；
#      - 回落（DAPHASE_GO=0/无 bin/helper 未定义/坏 KV/坏 rc/自洽不符）走原样旧 airplane_guard/force/suspend；
#      - 门卫默认（DAPHASE_GO 未设 → Go）与前向兼容（无结尾换行仍采用 Go 输出）；
#      - 可选 AH_DAPHASE_REAL_BIN=<host ah-netd>：真实 Go 二进制跑同一张分支表 + 裸 CLI 契约。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"
SELF_SH=${AH_TEST_SH:-sh}
SELF="$ROOT/tests/test_daphase.sh"
DAEMON="$ROOT/daemon.sh"
DAPGO="$ROOT/src/ahnetd/daphase.go"
DAPGOT="$ROOT/src/ahnetd/daphase_test.go"
MAIN="$ROOT/src/ahnetd/main.go"
NETD="$ROOT/tests/test_netd.sh"
DOC="$ROOT/docs/65-daphase-go.md"

WORK="${TMPDIR:-/tmp}/ah_test_daphase.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/nobin" "$WORK/rec"
trap 'rm -rf "$WORK"' EXIT INT TERM

# 本机 Windows/MSYS：PATH 里的 timeout 可能是 Windows 自带（不接受 `timeout 10 cmd` 用法）。
# 只把可用的 GNU timeout 放进临时目录提前（与 test_hotpolicy.sh / test_dnsstate.sh 同法）。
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
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_daphase.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$DAPGO" "$DAPGOT" "$MAIN" "$DAEMON" "$NETD" "$SELF" "$DOC"; do
  t_file "$f" "${f##*/} 存在"
done
"$SELF_SH" -n "$DAEMON" 2>/dev/null; t_zero $? "daemon.sh sh -n 通过"
"$SELF_SH" -n "$SELF" 2>/dev/null; t_zero $? "test_daphase.sh sh -n 通过"

DAP_SRC=$(cat "$DAPGO")
DAP_TEST_SRC=$(cat "$DAPGOT")
MAIN_SRC=$(cat "$MAIN")
DAEMON_SRC=$(cat "$DAEMON")
NETD_SRC=$(cat "$NETD")
HELPER_SRC=$(fn "$DAEMON" daphase_go)
BLOCK_SRC=$(sed -n '/# daphase-begin/,/# daphase-end/p' "$DAEMON")
DAP_CODE=$(sed 's#//.*$##' "$DAPGO")
DAP_COMPACT=$(tr -d '[:space:]' < "$DAPGO")
HELPER_CODE=$(printf '%s\n' "$HELPER_SRC" | sed 's/#.*$//')

# ---- daphase.go：flags / 枚举 / 纯函数 ----
for _flag in --airplane-on --airplane-guard --airplane-off-hotspot --airplane-off-wifi \
             --airplane-off-bt --airplane-off-data --airplane-restore --airplane-restore-hotspot \
             --ap-state --ap-owner --ap-wifi --ap-bt --ap-data --force --suspend \
             --battery-status --owned --hotspot-on; do
  has "$DAP_SRC" "case \"$_flag\":" "daphase 支持 $_flag"
done
has "$DAP_SRC" 'func decideDaphase(st daphaseState) daphaseDecision' "纯决策函数 decideDaphase"
has "$DAP_SRC" 'type daphaseState struct' "输入结构 daphaseState"
has "$DAP_SRC" 'type daphaseDecision struct' "决策结构 daphaseDecision"
has "$DAP_SRC" 'type daphaseOptions struct' "flags 结构 daphaseOptions"
has "$DAP_SRC" 'func defaultDaphaseOptions() daphaseOptions' "默认值函数 defaultDaphaseOptions"
has "$DAP_SRC" 'func parseDaphaseArgs(args []string) (daphaseOptions, error)' "flags 解析函数"
has "$DAP_SRC" 'func formatDaphaseResult(d daphaseDecision) string' "KV 格式化函数"
has "$DAP_SRC" 'func runDaphaseCLI(args []string) int' "daphase CLI 入口"
has "$DAP_SRC" 'daphasePhaseAirplane    = "airplane"' "phase 枚举 airplane"
has "$DAP_SRC" 'daphasePhaseForce       = "force"' "phase 枚举 force"
has "$DAP_SRC" 'daphasePhaseSuspendHold = "suspend_hold"' "phase 枚举 suspend_hold"
has "$DAP_SRC" 'daphasePhaseNormal      = "normal"' "phase 枚举 normal"
has "$DAP_SRC" 'daphaseBatteryDischarging = "discharging"' "battery 枚举 discharging"
has "$DAP_SRC" 'daphaseBatteryCharging    = "charging"' "battery 枚举 charging"
has "$DAP_SRC" 'daphaseBatteryFull        = "full"' "battery 枚举 full"
has "$DAP_SRC" 'daphaseBatteryNotCharging = "not-charging"' "battery 枚举 not-charging"
has "$DAP_SRC" 'daphaseBatteryUnknown     = "unknown"' "battery 枚举 unknown"
has "$DAP_SRC" 'daphaseOwnerOff    = "off"' "ap owner 枚举 off"
has "$DAP_SRC" 'daphaseOwnerManual = "manual"' "ap owner 枚举 manual"
has "$DAP_SRC" 'daphaseOwnerOurs   = "ours"' "ap owner 枚举 ours"
has "$DAP_SRC" 'validDaphaseBattery' "--battery-status 枚举校验"
has "$DAP_SRC" 'validDaphaseOwner' "--ap-owner 枚举校验"

# 默认 flags（去空白后逐项断言）：guard/off_*/restore/restore_hotspot=1；owner=off；battery=unknown。
for _def in 'AirplaneGuard:true,' 'AirplaneOffHotspot:true,' 'AirplaneOffWifi:true,' \
            'AirplaneOffBTO:true,' 'AirplaneOffData:true,' 'AirplaneRestore:true,' \
            'AirplaneRestoreHotspot:true,' 'APOwner:daphaseOwnerOff,' 'BatteryStatus:daphaseBatteryUnknown,'; do
  has "$DAP_COMPACT" "$_def" "daphase 默认值：$_def"
done

# 决策分支：airplane guard（全分支条件）
has "$DAP_SRC" 'if st.AirplaneGuard && st.AirplaneOn {' "decision：airplane 接管条件 guard && airplane_on"
has "$DAP_SRC" 'd.Phase = daphasePhaseAirplane' "decision：flight 分支 phase=airplane"
has "$DAP_SRC" 'd.DoSnapshot = true' "decision：airplane → do_snapshot"
has "$DAP_SRC" 'if st.AirplaneOffHotspot || st.Owned || st.Force {' "decision：disable = off_hotspot || owned || force"
has "$DAP_SRC" 'd.DoDisableHotspot = true' "decision：airplane disable_hotspot"
has "$DAP_SRC" 'd.DoAirManual = true' "decision：airplane 手开保留 do_air_manual"
has "$DAP_SRC" 'd.DoRadioOffWifi = st.AirplaneOffWifi' "decision：do_radio_off_wifi = AIRPLANE_OFF_WIFI"
has "$DAP_SRC" 'd.DoRadioOffBTO = st.AirplaneOffBTO' "decision：do_radio_off_bt = AIRPLANE_OFF_BT"
has "$DAP_SRC" 'd.DoRadioOffData = st.AirplaneOffData' "decision：do_radio_off_data = AIRPLANE_OFF_DATA"
# 决策分支：非 airplane 的 clear air + airplane restore（全分支条件）
has "$DAP_SRC" 'd.DoClearAir = true' "decision：非 airplane → do_clear_air"
has "$DAP_SRC" 'if st.APState {' "decision：AP_STATE 存在才 restore"
has "$DAP_SRC" 'd.DoRestore = true' "decision：do_restore"
has "$DAP_SRC" 'if !st.AirplaneRestore {' "decision：AIRPLANE_RESTORE=0 分支"
has "$DAP_SRC" 'd.DoRestoreDisabled = true' "decision：do_restore_disabled"
has "$DAP_SRC" 'd.DoRadioOnWifi = st.APWifi' "decision：do_radio_on_wifi = 快照 wifi"
has "$DAP_SRC" 'd.DoRadioOnBTO = st.APBTO' "decision：do_radio_on_bt = 快照 bt"
has "$DAP_SRC" 'd.DoRadioOnData = st.APData' "decision：do_radio_on_data = 快照 data"
has "$DAP_SRC" 'if st.APOwner == daphaseOwnerManual && st.AirplaneRestoreHotspot {' "decision：manual && RESTORE_HOTSPOT"
has "$DAP_SRC" 'd.DoRestoreHotspotAlready = true' "decision：hotspot 已开 → already"
has "$DAP_SRC" 'd.DoRestoreHotspot = true' "decision：hotspot 关 → 重开"
# 决策分支：force 优先于 suspend；suspend discharging 清除→normal；suspend hold disable
has "$DAP_SRC" 'if st.Force {' "decision：force 分支"
has "$DAP_SRC" 'd.Phase = daphasePhaseForce' "decision：phase=force"
has "$DAP_SRC" 'if st.Suspend {' "decision：suspend 分支"
has "$DAP_SRC" 'd.Phase = daphasePhaseSuspendHold' "decision：phase=suspend_hold"
has "$DAP_SRC" 'st.BatteryStatus == daphaseBatteryDischarging' "decision：只认 discharging"
has "$DAP_SRC" 'd.DoClearSuspend = true' "decision：discharging → do_clear_suspend"
has "$DAP_SRC" 'd.DoDisableHotspot = st.HotspotOn && st.Owned' "decision：suspend hold disable = hotspot_on && owned"
_AIRLN=$(awk '/if st\.AirplaneGuard && st\.AirplaneOn \{/{print NR; exit}' "$DAPGO")
_FORCELN=$(awk '/if st\.Force \{/{print NR; exit}' "$DAPGO")
_SUSPLN=$(awk '/if st\.Suspend \{/{print NR; exit}' "$DAPGO")
_ORDER_OK=0
if [ -n "$_AIRLN" ] && [ -n "$_FORCELN" ] && [ -n "$_SUSPLN" ] && \
   [ "$_AIRLN" -lt "$_FORCELN" ] && [ "$_FORCELN" -lt "$_SUSPLN" ]; then _ORDER_OK=1; fi
t_eq "$_ORDER_OK" "1" "decision 源码顺序：airplane → force → suspend（force 先于 suspend）"

# 纯函数：不 exec/不网络/不读写状态文件/不写内核策略/只用标准库
lacks "$DAP_CODE" 'os/exec' "daphase 纯函数：不 exec（无 os/exec）"
lacks "$DAP_CODE" 'exec.Command' "daphase 纯函数：无 exec.Command"
lacks "$DAP_CODE" 'net/http' "daphase 纯函数：无 net/http"
lacks "$DAP_CODE" 'os.ReadFile' "daphase 纯函数：不读文件"
lacks "$DAP_CODE" 'os.WriteFile' "daphase 纯函数：不写文件"
lacks "$DAP_CODE" 'os.Open' "daphase 纯函数：无文件打开"
lacks "$DAP_CODE" 'iptables' "daphase 不写内核策略"
lacks "$DAP_CODE" 'golang.org/x' "只用标准库（无 golang.org/x）"
lacks "$DAP_CODE" 'github.com/' "只用标准库（无第三方包）"

# 16 行 KV：逐 key 断言 + 顺序（fmt.Fprintf 行号递增）+ 退出码
has "$DAP_SRC" 'fmt.Fprintf(&b, "phase=%s\n", d.Phase)' "KV：phase=%s"
for _kv in do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual \
           do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled \
           do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already; do
  has "$DAP_SRC" "fmt.Fprintf(&b, \"$_kv=%d\\n\"" "KV：$_kv=%d"
done
_KV_PREV=0; _KV_ORDER=1
for _kv in phase do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual \
           do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled \
           do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already; do
  _KV_LN=$(awk -v k="$_kv" 'index($0, "fmt.Fprintf(&b, \"" k "=") {print NR; exit}' "$DAPGO")
  [ -n "$_KV_LN" ] || { _KV_LN=0; _KV_ORDER=0; }
  if [ "$_KV_LN" -le "$_KV_PREV" ]; then _KV_ORDER=0; fi
  _KV_PREV=$_KV_LN
done
t_eq "$_KV_ORDER" "1" "formatDaphaseResult 16 行 KV 顺序固定（phase→do_clear_air→…→do_restore_hotspot_already）"
has "$DAP_SRC" 'os.Stdout.WriteString(formatDaphaseResult(res))' "CLI 成功时写 16 行 KV 到 stdout"
has "$DAP_SRC" 'return 2' "CLI 参数/枚举非法 → exit 2"
has "$DAP_SRC" 'fmt.Fprintf(os.Stderr, "daphase: %v\n", err)' "CLI 错误写 stderr（stdout 保持空）"
has "$DAP_SRC" 'return 1' "CLI 写 stdout 失败 → exit 1"

# ---- daphase_test.go ----
for _tf in TestParseDaphaseArgs TestDaphaseDefaults TestDaphaseAirplaneGuard TestDaphaseAirplaneRestore \
           TestDaphaseForcePriority TestDaphaseSuspend TestDaphaseNormal TestDaphaseStateTable \
           TestDaphaseMatchesOldShellSemantics TestDaphaseInvariants TestFormatDaphaseResult \
           TestDaphaseEnumCovered TestRunDaphaseCLI TestDaphaseMainDispatch; do
  has "$DAP_TEST_SRC" "func $_tf(t *testing.T)" "Go 测试：$_tf"
done
has "$DAP_TEST_SRC" 'func oldShellDaphaseRef(st daphaseState) daphaseDecision' "旧 shell 逐分支直译参照"
has "$DAP_TEST_SRC" 'daphase old/new differential: %d cases, %d diffs' "穷举差分统计输出"
has "$DAP_TEST_SRC" 'const masks = 1 << 16' "差分矩阵 2^16 全 bool 组合"
has "$DAP_TEST_SRC" 'daphase invariants: %d checked, 0 violations' "不变量统计输出"
has "$DAP_TEST_SRC" 'if diffs != 0' "差分有差异即失败"
has "$DAP_TEST_SRC" '"guard+on：接管（snapshot + 默认关三射频）；热点关 → 不 disable/manual"' "Go 测试：airplane 接管分支"
has "$DAP_TEST_SRC" '"suspend+discharging+热点开 owned → clear_suspend 后落 normal；不 disable"' "Go 测试：suspend discharging → normal"
has "$DAP_TEST_SRC" '"force+suspend+charging+热点开 owned → phase=force；不清 suspend、不 hold-disable"' "Go 测试：force 优先于 suspend"
has "$DAP_TEST_SRC" '"AP_STATE 存在+restore+owner=manual+三射频快照 1+热点关 → 恢复三射频 + 重开手动热点"' "Go 测试：restore 全分支"

# ---- main.go：子命令 / usage ----
has "$MAIN_SRC" 'case "daphase":' "main.go 新增 daphase 分支"
has "$MAIN_SRC" 'return runDaphaseCLI(args[1:])' "main.go 调 runDaphaseCLI"
has "$MAIN_SRC" 'daphase|--version|--check|decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 行插入 daphase（--version 之前）"
has "$MAIN_SRC" '--version|--check|decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 保留旧子串（test_hotpolicy / test_dnsstate 等断言）"
has "$MAIN_SRC" 'daphase    pre-loop priority decision (airplane>force>suspend>normal)' "usage 说明 daphase（实际顺序）"
has "$MAIN_SRC" 'hotpolicy  pure hotspot condition decision' "usage 保留 hotpolicy 说明"

# ---- tests/test_netd.sh / tests/test_daphase.sh 相互引用 ----
has "$NETD_SRC" 'src/ahnetd/daphase.go src/ahnetd/daphase_test.go' "test_netd 文件清单含 daphase.go/daphase_test.go"
has "$NETD_SRC" 'case "daphase":' "test_netd 断言 main.go daphase 子命令"
has "$NETD_SRC" 'runDaphaseCLI' "test_netd 断言 runDaphaseCLI"
has "$NETD_SRC" 'decideDaphase' "test_netd 断言 decideDaphase"
has "$NETD_SRC" 'do_restore_hotspot_already' "test_netd 断言 daphase KV 清单"

# ---- daemon.sh：helper 契约 ----
has "$DAEMON_SRC" 'daphase_go() {' "daemon.sh 定义 daphase_go 助手"
has "$DAEMON_SRC" 'airplane_restore() {' "daemon.sh 保留 airplane_restore 原函数"
has "$DAEMON_SRC" 'airplane_guard() {' "daemon.sh 保留 airplane_guard 原函数"
has "$DAEMON_SRC" 'hotpolicy_go() {' "daemon.sh 保留 hotpolicy_go（回归）"
has "$DAEMON_SRC" '# hotpolicy-begin' "daemon.sh 保留 hotpolicy 决策段标记（回归）"
has "$DAEMON_SRC" '# hotpolicy-end' "daemon.sh 保留 hotpolicy 决策段标记（回归）"
has "$HELPER_SRC" 'timeout 10 "${MODDIR:-}/bin/ah-netd" daphase \' "helper 调 ah-netd daphase（timeout 10）"
has "$HELPER_SRC" '--airplane-on "$a_on"' "helper 传 --airplane-on"
has "$HELPER_SRC" '--airplane-guard "$a_guard"' "helper 传 --airplane-guard"
has "$HELPER_SRC" '--airplane-off-hotspot "$a_offh"' "helper 传 --airplane-off-hotspot"
has "$HELPER_SRC" '--airplane-off-wifi "$a_offw"' "helper 传 --airplane-off-wifi"
has "$HELPER_SRC" '--airplane-off-bt "$a_offb"' "helper 传 --airplane-off-bt"
has "$HELPER_SRC" '--airplane-off-data "$a_offd"' "helper 传 --airplane-off-data"
has "$HELPER_SRC" '--airplane-restore "$a_rest"' "helper 传 --airplane-restore"
has "$HELPER_SRC" '--airplane-restore-hotspot "$a_resth"' "helper 传 --airplane-restore-hotspot"
has "$HELPER_SRC" '--ap-state "$ap"' "helper 传 --ap-state"
has "$HELPER_SRC" '--ap-owner "$ap_owner"' "helper 传 --ap-owner"
has "$HELPER_SRC" '--ap-wifi "$ap_w"' "helper 传 --ap-wifi"
has "$HELPER_SRC" '--ap-bt "$ap_b"' "helper 传 --ap-bt"
has "$HELPER_SRC" '--ap-data "$ap_d"' "helper 传 --ap-data"
has "$HELPER_SRC" '--force "$fo" --suspend "$su"' "helper 传 --force/--suspend"
has "$HELPER_SRC" '--battery-status "$bat" --owned "$owned" --hotspot-on "$hs"' "helper 传 --battery-status/--owned/--hotspot-on"
has "$HELPER_SRC" 'case "$rc" in 0) ;; 126|127) return 1 ;; *) return 1 ;; esac' "helper 非 0 rc（含 126|127）→ 回落"
has "$HELPER_SRC" 'set -- phase do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual \' "helper 按固定顺序校验 16 行 KV（1/3）"
has "$HELPER_SRC" 'do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled \' "helper 按固定顺序校验 16 行 KV（2/3）"
has "$HELPER_SRC" 'do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already' "helper 按固定顺序校验 16 行 KV（3/3）"
has "$HELPER_SRC" '[ "$k" = "$ek" ] || return 1' "helper 校验 key 顺序（错位即坏 KV）"
has "$HELPER_SRC" '[ "$#" = 0 ] && [ "$n" = 16 ] || return 1' "helper 校验恰好 16 行（缺/多行 → 坏 KV）"
has "$HELPER_SRC" 'case "$p" in airplane|force|suspend_hold|normal) ;; *) return 1 ;; esac' "helper 校验 phase 4 枚举"
has "$HELPER_SRC" 'for v in "$c_air" "$c_susp" "$c_snap" "$c_dis" "$c_man" "$c_rw" "$c_rb" "$c_rd" \' "helper 校验全部 do_*（1/2）"
has "$HELPER_SRC" 'case "$v" in 0|1) ;; *) return 1 ;; esac' "helper 校验 do_* ∈ {0,1}"
has "$HELPER_SRC" 'if [ "$a_guard" = 1 ] && [ "$a_on" = 1 ]; then exp_phase=airplane' "helper 自洽：phase 期望 airplane = guard && on"
has "$HELPER_SRC" 'elif [ "$fo" = 1 ]; then exp_phase=force' "helper 自洽：force 优先于 suspend"
has "$HELPER_SRC" 'elif [ "$su" = 1 ] && [ "$bat" != discharging ]; then exp_phase=suspend_hold' "helper 自洽：suspend hold = suspend && 非 discharging"
has "$HELPER_SRC" 'else exp_phase=normal' "helper 自洽：其余 normal"
has "$HELPER_SRC" 'exp_air=0; exp_snap=1' "helper 自洽：airplane → clear_air=0 + snapshot=1"
has "$HELPER_SRC" 'if [ "$a_offh" = 1 ] || [ "$owned" = 1 ] || [ "$fo" = 1 ]; then exp_dis=1; else exp_man=1; fi' "helper 自洽：airplane disable/manual 条件"
has "$HELPER_SRC" 'exp_rw=$a_offw; exp_rb=$a_offb; exp_rd=$a_offd' "helper 自洽：radio_off = INPUT flags"
has "$HELPER_SRC" 'exp_rst=$ap' "helper 自洽：do_restore = ap_state（非 airplane）"
has "$HELPER_SRC" 'if [ "$a_rest" = 0 ]; then' "helper 自洽：restore=0 → restore_disabled"
has "$HELPER_SRC" 'exp_row=$ap_w; exp_rob=$ap_b; exp_rod=$ap_d' "helper 自洽：radio_on = AP 快照"
has "$HELPER_SRC" 'if [ "$ap_owner" = manual ] && [ "$a_resth" = 1 ]; then' "helper 自洽：manual && restore_hotspot"
has "$HELPER_SRC" 'if [ "$hs" = 1 ]; then exp_rha=1; else exp_rh=1; fi' "helper 自洽：hotspot 已开→already / 关→restore"
has "$HELPER_SRC" 'if [ "$exp_phase" = suspend_hold ]; then' "helper 自洽：suspend_hold 分支"
has "$HELPER_SRC" 'if [ "$hs" = 1 ] && [ "$owned" = 1 ]; then exp_dis=1; fi' "helper 自洽：suspend hold disable = hotspot_on && owned"
has "$HELPER_SRC" 'elif [ "$exp_phase" = normal ] && [ "$su" = 1 ] && [ "$bat" = discharging ]; then' "helper 自洽：discharging → clear_suspend"
has "$HELPER_SRC" '[ "$p" = "$exp_phase" ]' "helper 自洽：phase 必须匹配"
has "$HELPER_SRC" '|| return 1' "helper 自洽不符 → 回落"
for _sv in PHASE DO_CLEAR_AIR DO_CLEAR_SUSPEND DO_SNAPSHOT DO_DISABLE_HOTSPOT DO_AIR_MANUAL \
           DO_RADIO_OFF_WIFI DO_RADIO_OFF_BT DO_RADIO_OFF_DATA DO_RESTORE DO_RESTORE_DISABLED \
           DO_RADIO_ON_WIFI DO_RADIO_ON_BT DO_RADIO_ON_DATA DO_RESTORE_HOTSPOT DO_RESTORE_HOTSPOT_ALREADY; do
  has "$HELPER_SRC" "DAPHASE_GO_$_sv=" "helper 写 DAPHASE_GO_$_sv"
done
lacks "$HELPER_CODE" 'log_group' "helper 不写日志（由主循环/旧块）"
lacks "$HELPER_CODE" 'enable_hotspot' "helper 不执行 enable_hotspot"
lacks "$HELPER_CODE" 'disable_hotspot airplane' "helper 不执行 disable_hotspot airplane"
lacks "$HELPER_CODE" 'airplane_snapshot' "helper 不执行 airplane_snapshot"
lacks "$HELPER_CODE" 'airplane_restore' "helper 不执行 airplane_restore"
lacks "$HELPER_CODE" 'airplane_radio_off' "helper 不执行 airplane_radio_off"
lacks "$HELPER_CODE" 'airplane_radio_on' "helper 不执行 airplane_radio_on"
lacks "$HELPER_CODE" 'is_hotspot_on' "helper 不读热点状态（调用方传参）"
lacks "$HELPER_CODE" 'write_daemon_state' "helper 不写 daemon 状态"
lacks "$HELPER_CODE" 'poll_sleep' "helper 不 sleep"
lacks "$HELPER_CODE" 'grep' "helper 无 grep（无 grep -q 管道）"
lacks "$HELPER_CODE" 'rm -f' "helper 不删状态文件"
lacks "$HELPER_CODE" 'OWNED' "helper 不直接读写 OWNED 标记"

# ---- daemon.sh：主循环 Go 路径 + 原样旧块 ----
has "$BLOCK_SRC" '# daphase-begin' "主循环有 daphase-begin 标记（测试可抽取）"
has "$BLOCK_SRC" '# daphase-end' "主循环有 daphase-end 标记"
has "$BLOCK_SRC" 'if [ "${DAPHASE_GO:-1}" = "1" ] && command -v daphase_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then' "Go 门卫：DAPHASE_GO 默认 1 + helper + 可执行"
has "$BLOCK_SRC" 'if [ "$_dp_go" = "1" ]; then' "Go 成功分支（_dp_go=1）"
has "$BLOCK_SRC" 'if airplane_guard; then' "旧 airplane_guard 早退原文保留（回落）"
has "$BLOCK_SRC" 'if [ -f "$FORCE_FILE" ]; then' "旧 force 判定 [ -f FORCE_FILE ] 原文保留（回落）"
has "$BLOCK_SRC" 'if [ -f "$SUSPEND_FILE" ]; then' "旧 suspend 原文保留（回落）"
has "$BLOCK_SRC" 'if [ "$DAPHASE_GO_PHASE" = "airplane" ]; then' "Go 路径按 phase=airplane 派发"
has "$BLOCK_SRC" 'if [ "$DAPHASE_GO_PHASE" = "force" ]; then' "Go 路径按 phase=force 派发"
has "$BLOCK_SRC" 'if [ "$DAPHASE_GO_PHASE" = "suspend_hold" ]; then' "Go 路径按 phase=suspend_hold 派发"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_SNAPSHOT' "Go 路径使用 DAPHASE_GO_DO_SNAPSHOT"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_DISABLE_HOTSPOT' "Go 路径使用 DAPHASE_GO_DO_DISABLE_HOTSPOT"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_AIR_MANUAL' "Go 路径使用 DAPHASE_GO_DO_AIR_MANUAL"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_RADIO_OFF_WIFI' "Go 路径使用 DAPHASE_GO_DO_RADIO_OFF_WIFI"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_RADIO_OFF_BT' "Go 路径使用 DAPHASE_GO_DO_RADIO_OFF_BT"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_RADIO_OFF_DATA' "Go 路径使用 DAPHASE_GO_DO_RADIO_OFF_DATA"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_CLEAR_AIR' "Go 路径使用 DAPHASE_GO_DO_CLEAR_AIR"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_RESTORE' "Go 路径使用 DAPHASE_GO_DO_RESTORE"
has "$BLOCK_SRC" 'DAPHASE_GO_DO_CLEAR_SUSPEND' "Go 路径使用 DAPHASE_GO_DO_CLEAR_SUSPEND"
has "$BLOCK_SRC" 'airplane_snapshot' "Go 路径仍调原 airplane_snapshot"
has "$BLOCK_SRC" 'airplane_restore' "Go 路径 restore 仍调原 airplane_restore"
has "$BLOCK_SRC" 'airplane_radio_off wifi' "Go 路径仍调原 airplane_radio_off wifi"
has "$BLOCK_SRC" 'airplane_radio_off bt' "Go 路径仍调原 airplane_radio_off bt"
has "$BLOCK_SRC" 'airplane_radio_off data' "Go 路径仍调原 airplane_radio_off data"
has "$BLOCK_SRC" 'disable_hotspot airplane' "Go 路径 airplane disable 仍调 disable_hotspot airplane"
has "$BLOCK_SRC" 'log_group air "on" "· ✈ airplane mode on: hotspot held off, radios released"' "Go 路径保留 airplane on 日志"
has "$BLOCK_SRC" 'log_group air "manual" "· ✈ hotspot was opened manually, left alone (AIRPLANE_OFF_HOTSPOT=0)"' "Go 路径保留 airplane manual 日志"
has "$BLOCK_SRC" 'log "idle suspend cleared (charger removed)"' "Go/旧路径保留 suspend cleared 日志"
has "$BLOCK_SRC" 'log_group act "suspend" "· idle-off suspended, waiting for the charger to be removed"' "Go/旧路径保留 suspend hold 日志"
has "$BLOCK_SRC" 'log_group act "force" "· force mode (ignoring charge/temperature/location conditions)"' "force 块原文保留"
has "$BLOCK_SRC" 'log "→ force mode: hotspot is off, enabling again"' "force 块 enable 日志保留"
has "$BLOCK_SRC" 'log "→ airplane mode: disabling hotspot (force mode overridden)"' "airplane disable 日志保留"
has "$BLOCK_SRC" 'if is_hotspot_on && [ -f "$OWNED" ]; then disable_hotspot; fi' "旧 suspend hold disable 原文保留"
has "$DAEMON_SRC" 'rm -f "$AP_STATE"' "airplane_restore rm AP_STATE 原文保留"
has "$DAEMON_SRC" '[ "${AIRPLANE_RESTORE:-1}" = "1" ] || { log "  · restore disabled (AIRPLANE_RESTORE=0)"; return 0; }' "airplane_restore restore disabled 原文保留"
has "$DAEMON_SRC" 'if [ "${AIRPLANE_OFF_HOTSPOT:-1}" = "1" ] || [ -f "$OWNED" ] || [ -f "$FORCE_FILE" ]; then' "airplane_guard disable 条件原文保留"
has "$DAEMON_SRC" '[ "$owner" = "manual" ] && [ "${AIRPLANE_RESTORE_HOTSPOT:-1}" = "1" ]' "airplane_restore manual 分支原文保留"
has "$DAEMON_SRC" 'log "· ✈ left airplane mode, restoring: hotspot=$owner force=$force wifi=$wifi bt=$bt data=$data"' "airplane_restore 日志原文保留"
has "$DAEMON_SRC" 'log "  · hotspot is already back on"' "airplane_restore already 日志原文保留"
has "$DAEMON_SRC" 'log "  · restoring the manually-opened hotspot"' "airplane_restore 重开热点日志原文保留"
has "$DAEMON_SRC" 'check_charging || { ok=0; reason="charge"; }' "check_charging 条件段保留"
has "$DAEMON_SRC" 'check_temp || { ok=0; reason="temp"; }' "check_temp 条件段保留"
has "$DAEMON_SRC" 'check_location || { ok=0; reason="geo"; }' "check_location 条件段保留"
has "$DAEMON_SRC" 'if [ "$ok" = "1" ] && is_hotspot_on && [ -f "$OWNED" ] && limit_on "$IDLE_OFF_MIN"; then' "idle 自动关闭段保留"
t_eq "$(grep -c 'grep -q' "$DAEMON")" "3" "daemon.sh 未新增 grep -q（既有 3 处）"
t_eq "$(grep -c 'if airplane_guard; then' "$DAEMON")" "1" "旧 airplane_guard 早退只保留 1 处（回落）"
lacks "$BLOCK_SRC" 'grep' "daphase 决策段无 grep（无 grep -q 管道）"

echo "== 2. 准备 harness（抽取 daemon.sh helper + 决策段 + 桩） =="
HELPER_FILE="$WORK/helper.fn"
BLOCK_FILE="$WORK/block.fn"
printf '%s\n' "$HELPER_SRC" > "$HELPER_FILE"
printf '%s\n' "$BLOCK_SRC" > "$BLOCK_FILE"
t_file "$HELPER_FILE" "已抽取 daphase_go 函数"
t_file "$BLOCK_FILE" "已抽取 daphase 决策段"

cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
if [ -n "${FAKE_DAPHASE_FILE:-}" ]; then
  cat "$FAKE_DAPHASE_FILE"
elif [ -n "${FAKE_DAPHASE_OUT:-}" ]; then
  printf '%s\n' "$FAKE_DAPHASE_OUT"
fi
exit "${FAKE_RC:-0}"
EOF
chmod +x "$WORK/mod/bin/ah-netd" 2>/dev/null || :

# 16 行 KV 生成 / 期望值辅助 -------------------------------------------------------------
# daphase_kv PHASE CA CS SN DIS MAN RW RB RD RST RSTD ROW ROB ROD RH RHA
daphase_kv() {
  printf 'phase=%s\ndo_clear_air=%s\ndo_clear_suspend=%s\ndo_snapshot=%s\ndo_disable_hotspot=%s\ndo_air_manual=%s\ndo_radio_off_wifi=%s\ndo_radio_off_bt=%s\ndo_radio_off_data=%s\ndo_restore=%s\ndo_restore_disabled=%s\ndo_radio_on_wifi=%s\ndo_radio_on_bt=%s\ndo_radio_on_data=%s\ndo_restore_hotspot=%s\ndo_restore_hotspot_already=%s' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" "${16}"
}
# vars_line PHASE CA CS SN DIS MAN RW RB RD RST RSTD ROW ROB ROD RH RHA
vars_line() {
  printf 'VARS|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" "${16}"
}
stale_line() {
  _sl="VARS"; _si=0
  while [ "$_si" -lt 16 ]; do _sl="$_sl|STALE"; _si=$((_si + 1)); done
  printf '%s' "$_sl"
}
# vars_to_kv "VARS|phase|ca|cs|sn|dis|man|rw|rb|rd|rst|rstd|row|rob|rod|rh|rha" → 16 行 KV（phase 在前）
vars_to_kv() {
  printf '%s' "$1" | awk -F'|' '
    BEGIN { n = split("do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already", k, " ") }
    { printf "phase=%s\n", $2; for (i = 1; i <= n; i++) printf "%s=%s\n", k[i], $(i + 2) }'
}
# go_args 18 个输入 → 期望 fake ah-netd 收到的 `daphase ...` 参数串
go_args() {
  printf 'daphase --airplane-on %s --airplane-guard %s --airplane-off-hotspot %s --airplane-off-wifi %s --airplane-off-bt %s --airplane-off-data %s --airplane-restore %s --airplane-restore-hotspot %s --ap-state %s --ap-owner %s --ap-wifi %s --ap-bt %s --ap-data %s --force %s --suspend %s --battery-status %s --owned %s --hotspot-on %s' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" "${16}" "${17}" "${18}"
}

echo "== 3. 运行时：helper 直调（18 入参 / 16 行 KV / 枚举 / 自洽 / rc） =="
cat > "$WORK/direct.sh" <<'EOF'
#!/bin/sh
_hf=$1; shift
. "$_hf"
MODDIR="$HP_MODDIR"
DAPHASE_GO_PHASE=STALE
DAPHASE_GO_DO_CLEAR_AIR=STALE
DAPHASE_GO_DO_CLEAR_SUSPEND=STALE
DAPHASE_GO_DO_SNAPSHOT=STALE
DAPHASE_GO_DO_DISABLE_HOTSPOT=STALE
DAPHASE_GO_DO_AIR_MANUAL=STALE
DAPHASE_GO_DO_RADIO_OFF_WIFI=STALE
DAPHASE_GO_DO_RADIO_OFF_BT=STALE
DAPHASE_GO_DO_RADIO_OFF_DATA=STALE
DAPHASE_GO_DO_RESTORE=STALE
DAPHASE_GO_DO_RESTORE_DISABLED=STALE
DAPHASE_GO_DO_RADIO_ON_WIFI=STALE
DAPHASE_GO_DO_RADIO_ON_BT=STALE
DAPHASE_GO_DO_RADIO_ON_DATA=STALE
DAPHASE_GO_DO_RESTORE_HOTSPOT=STALE
DAPHASE_GO_DO_RESTORE_HOTSPOT_ALREADY=STALE
daphase_go "$@"
_rc=$?
printf 'HELPER|%s\n' "$_rc"
printf 'VARS|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
  "$DAPHASE_GO_PHASE" "$DAPHASE_GO_DO_CLEAR_AIR" "$DAPHASE_GO_DO_CLEAR_SUSPEND" "$DAPHASE_GO_DO_SNAPSHOT" \
  "$DAPHASE_GO_DO_DISABLE_HOTSPOT" "$DAPHASE_GO_DO_AIR_MANUAL" "$DAPHASE_GO_DO_RADIO_OFF_WIFI" \
  "$DAPHASE_GO_DO_RADIO_OFF_BT" "$DAPHASE_GO_DO_RADIO_OFF_DATA" "$DAPHASE_GO_DO_RESTORE" \
  "$DAPHASE_GO_DO_RESTORE_DISABLED" "$DAPHASE_GO_DO_RADIO_ON_WIFI" "$DAPHASE_GO_DO_RADIO_ON_BT" \
  "$DAPHASE_GO_DO_RADIO_ON_DATA" "$DAPHASE_GO_DO_RESTORE_HOTSPOT" "$DAPHASE_GO_DO_RESTORE_HOTSPOT_ALREADY"
EOF
t_file "$WORK/direct.sh" "helper 直调 harness 生成成功"

RUN_OUT="$WORK/out"; RUN_ERR="$WORK/err"; RUN_FAKE="$WORK/fake.log"
RUN_RC=0; RUN_STDOUT=""; RUN_STDERR=""; RUN_CALLS=""

run_direct() {
  : > "$RUN_FAKE"; : > "$RUN_OUT"; : > "$RUN_ERR"
  FAKE_LOG="$RUN_FAKE" FAKE_RC="${FAKE_RC:-0}" FAKE_DAPHASE_OUT="${FAKE_DAPHASE_OUT:-}" \
    FAKE_DAPHASE_FILE="${FAKE_DAPHASE_FILE:-}" HP_MODDIR="${HP_MODDIR:-$WORK/mod}" \
    "$SELF_SH" "$WORK/direct.sh" "$HELPER_FILE" "$@" > "$RUN_OUT" 2> "$RUN_ERR"
  RUN_RC=$?
  RUN_STDOUT=$(cat "$RUN_OUT" 2>/dev/null)
  RUN_STDERR=$(cat "$RUN_ERR" 2>/dev/null)
  RUN_CALLS=$(cat "$RUN_FAKE" 2>/dev/null)
}

# 3.1 helper 合法直调：airplane / normal / suspend_hold / restore / restore_disabled / restore_already / force
# 每个用例：$1 name, $2 期望 VARS 行, $3 期望 go_args；其余 18 个为输入。
# 用 shell 函数逐个显式调用（可读性优先，避免超长位置参数错位）。
check_helper_case() {
  _hc_name="$1"; _hc_vars="$2"; _hc_args="$3"; shift 3
  FAKE_RC=0; FAKE_DAPHASE_FILE=""
  _hc_out=$(vars_to_kv "$_hc_vars")
  FAKE_DAPHASE_OUT="$_hc_out"
  run_direct "$@"
  t_eq "$RUN_STDOUT" "$(printf 'HELPER|0\n%s' "$_hc_vars")" "$_hc_name：helper rc=0 + 16 变量逐字一致"
  t_eq "$RUN_CALLS" "$_hc_args" "$_hc_name：Go 调用参数逐字一致/恰好 1 次"
}

# 输入顺序：a_on a_guard offh offw offb offd rest resth ap owner apw apb apd fo su bat owned hs
# normal：0 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0 → phase=normal, ca=1
check_helper_case "helper 直调 normal" \
  "$(vars_line normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0)" \
  0 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0
# airplane 接管（默认）：1 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1 → airplane, sn=1, rw/rb/rd=1, dis=1
check_helper_case "helper 直调 airplane" \
  "$(vars_line airplane 0 0 1 1 0 1 1 1 0 0 0 0 0 0 0)" \
  "$(go_args 1 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1)" \
  1 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1
# airplane 手开保留：offh=0，无 owned/force，hs=1 → air_manual=1（不 disable）
check_helper_case "helper 直调 airplane manual" \
  "$(vars_line airplane 0 0 1 0 1 1 1 1 0 0 0 0 0 0 0)" \
  "$(go_args 1 1 0 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1)" \
  1 1 0 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1
# suspend hold + owned 热点：0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 charging 1 1 → suspend_hold, ca=1, dis=1
check_helper_case "helper 直调 suspend_hold disable" \
  "$(vars_line suspend_hold 1 0 0 1 0 0 0 0 0 0 0 0 0 0 0)" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 charging 1 1)" \
  0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 charging 1 1
# suspend discharging：0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 discharging 1 1 → normal, ca=1, cs=1
check_helper_case "helper 直调 suspend discharging → normal + clear_suspend" \
  "$(vars_line normal 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0)" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 discharging 1 1)" \
  0 1 1 1 1 1 1 1 0 off 0 0 0 0 1 discharging 1 1
# force 优先：0 1 1 1 1 1 1 1 0 off 0 0 0 1 1 discharging 1 1 → force, ca=1
check_helper_case "helper 直调 force 优先于 suspend" \
  "$(vars_line force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 1 1 discharging 1 1)" \
  0 1 1 1 1 1 1 1 0 off 0 0 0 1 1 discharging 1 1
# restore manual：0 1 1 1 1 1 1 1 1 manual 1 1 1 0 0 unknown 0 0 → normal ca=1 rst=1 row/rob/rod=1 rh=1
check_helper_case "helper 直调 restore manual" \
  "$(vars_line normal 1 0 0 0 0 0 0 0 1 0 1 1 1 1 0)" \
  "$(go_args 0 1 1 1 1 1 1 1 1 manual 1 1 1 0 0 unknown 0 0)" \
  0 1 1 1 1 1 1 1 1 manual 1 1 1 0 0 unknown 0 0
# restore disabled：rest=0 → normal ca=1 rst=1 rstd=1
check_helper_case "helper 直调 restore disabled" \
  "$(vars_line normal 1 0 0 0 0 0 0 0 1 1 0 0 0 0 0)" \
  "$(go_args 0 1 1 1 1 1 0 1 1 manual 1 1 1 0 0 unknown 0 0)" \
  0 1 1 1 1 1 0 1 1 manual 1 1 1 0 0 unknown 0 0
# restore already：hs=1 → normal ca=1 rst=1 row/rob/rod=1 rha=1
check_helper_case "helper 直调 restore already" \
  "$(vars_line normal 1 0 0 0 0 0 0 0 1 0 1 1 1 0 1)" \
  "$(go_args 0 1 1 1 1 1 1 1 1 manual 1 1 1 0 0 unknown 0 1)" \
  0 1 1 1 1 1 1 1 1 manual 1 1 1 0 0 unknown 0 1

# 3.2 helper 坏输入（18 个位置逐一）：不调 Go，返回 1，结果变量保持 STALE
BASE_ARGS="1 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0"
direct_bad_at() {
  _dba_pos="$1"; _dba_val="$2"; _dba_name="$3"
  _dba_i=0; _dba_set=""
  for _dba_a in $BASE_ARGS; do
    _dba_i=$((_dba_i + 1))
    if [ "$_dba_i" = "$_dba_pos" ]; then _dba_a="$_dba_val"; fi
    _dba_set="$_dba_set $_dba_a"
  done
  FAKE_RC=0; FAKE_DAPHASE_FILE=""; FAKE_DAPHASE_OUT=$(daphase_kv airplane 0 0 1 0 0 1 1 1 0 0 0 0 0 0 0)
  run_direct $_dba_set
  t_eq "$RUN_STDOUT" "$(printf 'HELPER|1\n%s' "$(stale_line)")" "$_dba_name：helper 返回 1、结果变量未写"
  t_eq "$RUN_CALLS" "" "$_dba_name：参数不合法 → 不调 Go"
}
direct_bad_at 1 2 "坏 airplane_on=2"
direct_bad_at 2 2 "坏 airplane_guard=2"
direct_bad_at 3 2 "坏 airplane_off_hotspot=2"
direct_bad_at 4 2 "坏 airplane_off_wifi=2"
direct_bad_at 5 2 "坏 airplane_off_bt=2"
direct_bad_at 6 2 "坏 airplane_off_data=2"
direct_bad_at 7 2 "坏 airplane_restore=2"
direct_bad_at 8 2 "坏 airplane_restore_hotspot=2"
direct_bad_at 9 2 "坏 ap_state=2"
direct_bad_at 10 root "坏 ap_owner=root"
direct_bad_at 11 2 "坏 ap_wifi=2"
direct_bad_at 12 2 "坏 ap_bt=2"
direct_bad_at 13 2 "坏 ap_data=2"
direct_bad_at 14 2 "坏 force=2"
direct_bad_at 15 2 "坏 suspend=2"
direct_bad_at 16 Charging "坏 battery_status=Charging（大小写/枚举）"
direct_bad_at 17 2 "坏 owned=2"
direct_bad_at 18 2 "坏 hotspot_on=2"

# 3.3 helper 坏输出 / 坏 rc：返回 1、结果变量保持 STALE、只调 Go 一次
NORMAL_ARGS="0 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0"
NORMAL_GO=$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 0)
NORMAL_KV=$(daphase_kv normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)

helper_bad_out() {
  _hbo_name="$1"; _hbo_raw="$2"; _hbo_rc="${3:-0}"
  printf '%b' "$_hbo_raw" > "$WORK/bad.out"
  FAKE_RC="$_hbo_rc"; FAKE_DAPHASE_OUT=""; FAKE_DAPHASE_FILE="$WORK/bad.out"
  run_direct $NORMAL_ARGS
  t_eq "$RUN_STDOUT" "$(printf 'HELPER|1\n%s' "$(stale_line)")" "$_hbo_name：helper 返回 1、结果变量未写"
  t_eq "$RUN_CALLS" "$NORMAL_GO" "$_hbo_name：只尝试 Go 一次"
}
helper_bad_rc() {
  _hbr_name="$1"; _hbr_rc="$2"
  FAKE_RC="$_hbr_rc"; FAKE_DAPHASE_OUT="$NORMAL_KV"; FAKE_DAPHASE_FILE=""
  run_direct $NORMAL_ARGS
  t_eq "$RUN_STDOUT" "$(printf 'HELPER|1\n%s' "$(stale_line)")" "$_hbr_name：helper 返回 1、结果变量未写"
  t_eq "$RUN_CALLS" "$NORMAL_GO" "$_hbr_name：只尝试 Go 一次"
}

helper_bad_out "空输出" ''
helper_bad_out "缺最后一行" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\n'
helper_bad_out "多一行（17 行）" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\nextra=1\n'
helper_bad_out "换序（前两行互换）" 'phase=normal\ndo_clear_suspend=0\ndo_clear_air=1\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "未知 key 行" 'phase=normal\nfoo=bar\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "空行" 'phase=normal\n\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "坏 phase 枚举" 'phase=bogus\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "坏 bool do_snapshot=2" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=2\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "空 bool do_clear_air=" 'phase=normal\ndo_clear_air=\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "phase 与输入不符（normal 输入却回 airplane）" "$(daphase_kv airplane 0 0 1 0 0 1 1 1 0 0 0 0 0 0 0)\n"
helper_bad_out "clear_air 与输入不符（应为 1）" 'phase=normal\ndo_clear_air=0\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "snapshot 与输入不符（normal 却 snapshot=1）" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=1\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "clear_suspend 与输入不符（无 suspend 却 =1）" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=1\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "disable_hotspot 与输入不符（normal 却 =1）" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=1\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "restore 与输入不符（无 AP_STATE 却 =1）" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=1\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
helper_bad_out "radio_off 与输入不符：normal 却 radio_off=1" 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=1\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0\n'
for _badrc in 1 2 42 124 126 127; do
  helper_bad_rc "rc=$_badrc" "$_badrc"
done

# 修正：上面最后一条「无结尾换行」是合法输入，应当被采用（单独断言，不放 helper_bad_out）。
printf 'phase=normal\ndo_clear_air=1\ndo_clear_suspend=0\ndo_snapshot=0\ndo_disable_hotspot=0\ndo_air_manual=0\ndo_radio_off_wifi=0\ndo_radio_off_bt=0\ndo_radio_off_data=0\ndo_restore=0\ndo_restore_disabled=0\ndo_radio_on_wifi=0\ndo_radio_on_bt=0\ndo_radio_on_data=0\ndo_restore_hotspot=0\ndo_restore_hotspot_already=0' > "$WORK/noeol.out"
FAKE_RC=0; FAKE_DAPHASE_OUT=""; FAKE_DAPHASE_FILE="$WORK/noeol.out"
run_direct $NORMAL_ARGS
t_eq "$RUN_STDOUT" "$(printf 'HELPER|0\n%s' "$(vars_line normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)")" "无结尾换行但内容合法：采用 Go 输出（前向兼容）"
t_eq "$RUN_CALLS" "$NORMAL_GO" "无结尾换行：只调 Go 一次"

echo "== 4. 运行时：主循环 daphase 决策段 harness（Go 路径分支表） =="
cat > "$WORK/harness.head" <<'EOF'
#!/bin/sh
# 自动生成的 daphase 决策段 harness（仅测试用；不执行 daemon 主循环/真实动作）。
if [ "${HP_NO_HELPER:-0}" != "1" ]; then
  . "$1"
fi
MODDIR="$HP_MODDIR"
AP_STATE="$HP_AP_STATE"
FORCE_FILE="$HP_FORCE_FILE"
SUSPEND_FILE="$HP_SUSPEND_FILE"
OWNED="$HP_OWNED_FILE"
STATE_DIR="$HP_STATE_DIR"
DAPHASE_GO="$HP_GO"
REC="$HP_REC"
NOTIFY_SH=""
: > "$REC"
i=0
fail_count=0
airplane_on() { [ "${HP_AIRPLANE_ON:-0}" = "1" ]; }
is_hotspot_on() { [ "${HP_ON:-0}" = "1" ]; }
airplane_guard() { printf 'airplane_guard|rc=%s\n' "${HP_OLD_GUARD_RC:-0}" >> "$REC"; [ "${HP_OLD_GUARD_RC:-0}" = "0" ]; }
airplane_snapshot() { printf 'snapshot\n' >> "$REC"; }
airplane_restore() { printf 'restore\n' >> "$REC"; }
airplane_radio_off() { printf 'radio_off|%s\n' "${1:-}" >> "$REC"; }
airplane_radio_on() { printf 'radio_on|%s\n' "${1:-}" >> "$REC"; }
disable_hotspot() { printf 'disable_hotspot|%s\n' "${1:-}" >> "$REC"; }
enable_hotspot() { printf 'enable_hotspot\n' >> "$REC"; }
log() { printf 'log|%s\n' "$*" >> "$REC"; }
log_group() { printf 'log_group|%s|%s|%s\n' "$1" "$2" "$3" >> "$REC"; }
softap_no_idle_off() { printf 'softap_no_idle_off\n' >> "$REC"; }
ensure_wifi_on() { printf 'ensure_wifi_on\n' >> "$REC"; }
apply_alias() { printf 'apply_alias\n' >> "$REC"; }
refresh_forced_channel() { printf 'refresh_forced_channel\n' >> "$REC"; }
ensure_firewall() { printf 'ensure_firewall\n' >> "$REC"; }
clients_apply() { printf 'clients_apply\n' >> "$REC"; }
portfwd_apply() { printf 'portfwd_apply\n' >> "$REC"; }
vpn_ensure() { printf 'vpn_ensure\n' >> "$REC"; }
vpn_teardown() { printf 'vpn_teardown\n' >> "$REC"; }
dhcp_dns_guard() { printf 'dhcp_dns_guard\n' >> "$REC"; }
vip_guard() { printf 'vip_guard\n' >> "$REC"; }
stats_tick() { printf 'stats_tick\n' >> "$REC"; }
netmon_tick() { printf 'netmon_tick\n' >> "$REC"; }
write_daemon_state() { printf 'write_daemon_state\n' >> "$REC"; }
poll_sleep() { printf 'poll_sleep\n' >> "$REC"; }
share_ifaces() { printf ''; }
_dp_iter=0
while :; do
  _dp_iter=$((_dp_iter + 1))
  [ "$_dp_iter" -gt 1 ] && break
EOF
cat > "$WORK/harness.tail" <<'EOF'
  break
done
printf 'STATE|%s|%s|%s|%s|%s|%s\n' "${DAPHASE_GO_PHASE:-}" "$fail_count" "${_dp_air:-0}" "${_dp_force:-0}" "${_dp_go:-0}" "$_dp_iter"
EOF
# 仅测试 harness：把主循环读取电池状态的 sysfs 路径重定向到 fixture 文件（逻辑不变）。
sed 's#/sys/class/power_supply/battery/status#"$HP_BATTERY_FILE"#g' "$BLOCK_FILE" > "$WORK/block.sed"
cat "$WORK/harness.head" "$WORK/block.sed" "$WORK/harness.tail" > "$WORK/harness.sh"
t_file "$WORK/harness.sh" "主循环 daphase 决策段 harness 生成成功"

FX="$WORK/fixture"
EXP_GO_ARGS=""

fixture_defaults() {
  HP_AIRPLANE_ON=0; HP_ON=0
  AIRPLANE_GUARD=1; AIRPLANE_OFF_HOTSPOT=1; AIRPLANE_OFF_WIFI=1; AIRPLANE_OFF_BT=1; AIRPLANE_OFF_DATA=1
  AIRPLANE_RESTORE=1; AIRPLANE_RESTORE_HOTSPOT=1
  HP_AP_SPEC=""; HP_FORCE=0; HP_SUSPEND=0; HP_OWNED=0; HP_BATTERY="-"
  HP_GO=1; HP_OLD_GUARD_RC=0; HP_NO_HELPER=0; HP_FAKE_RC=0
  if [ "${MODE_REAL:-0}" = "1" ]; then HP_MODDIR="$WORK/modreal"; else HP_MODDIR="$WORK/mod"; fi
}

run_block() {
  _rb_dec="${1:-}"
  rm -rf "$FX"; mkdir -p "$FX/state"
  : > "$FX/state/air"; : > "$FX/state/air.msg"
  _rb_ap=0; _rb_owner=off; _rb_aw=0; _rb_ab=0; _rb_ad=0
  if [ -n "$HP_AP_SPEC" ]; then
    _rb_ap=1
    _rb_owner=${HP_AP_SPEC%%:*}
    _rb_rest=${HP_AP_SPEC#*:}
    _rb_aw=${_rb_rest%%:*}; _rb_rest=${_rb_rest#*:}
    _rb_ab=${_rb_rest%%:*}; _rb_ad=${_rb_rest#*:}
    printf 'ts=0\nowner=%s\nforce=0\nwifi=%s\nbt=%s\ndata=%s\n' \
      "$_rb_owner" "$_rb_aw" "$_rb_ab" "$_rb_ad" > "$FX/airplane"
  fi
  [ "$HP_FORCE" = "1" ] && : > "$FX/force"
  [ "$HP_SUSPEND" = "1" ] && : > "$FX/suspend"
  [ "$HP_OWNED" = "1" ] && : > "$FX/owned"
  [ "$HP_BATTERY" != "-" ] && printf '%s\n' "$HP_BATTERY" > "$FX/battery"
  case "$HP_BATTERY" in
    Discharging) _rb_bat=discharging ;;
    Charging) _rb_bat=charging ;;
    Full) _rb_bat=full ;;
    "Not charging") _rb_bat=not-charging ;;
    *) _rb_bat=unknown ;;
  esac
  EXP_GO_ARGS=$(go_args "$HP_AIRPLANE_ON" "$AIRPLANE_GUARD" "$AIRPLANE_OFF_HOTSPOT" "$AIRPLANE_OFF_WIFI" \
    "$AIRPLANE_OFF_BT" "$AIRPLANE_OFF_DATA" "$AIRPLANE_RESTORE" "$AIRPLANE_RESTORE_HOTSPOT" \
    "$_rb_ap" "$_rb_owner" "$_rb_aw" "$_rb_ab" "$_rb_ad" "$HP_FORCE" "$HP_SUSPEND" "$_rb_bat" \
    "$HP_OWNED" "$HP_ON")
  : > "$FX/fake.log"; : > "$FX/rec"; : > "$WORK/out"; : > "$WORK/err"
  if [ "${MODE_REAL:-0}" = "1" ]; then
    FAKE_DAPHASE_OUT=""; FAKE_DAPHASE_FILE=""; FAKE_RC=0
  else
    FAKE_DAPHASE_OUT=$(daphase_kv $_rb_dec); FAKE_DAPHASE_FILE=""; FAKE_RC="${HP_FAKE_RC:-0}"
  fi
  env HP_AIRPLANE_ON="$HP_AIRPLANE_ON" HP_ON="$HP_ON" \
      AIRPLANE_GUARD="$AIRPLANE_GUARD" AIRPLANE_OFF_HOTSPOT="$AIRPLANE_OFF_HOTSPOT" \
      AIRPLANE_OFF_WIFI="$AIRPLANE_OFF_WIFI" AIRPLANE_OFF_BT="$AIRPLANE_OFF_BT" \
      AIRPLANE_OFF_DATA="$AIRPLANE_OFF_DATA" AIRPLANE_RESTORE="$AIRPLANE_RESTORE" \
      AIRPLANE_RESTORE_HOTSPOT="$AIRPLANE_RESTORE_HOTSPOT" \
      HP_OLD_GUARD_RC="$HP_OLD_GUARD_RC" HP_GO="$HP_GO" HP_NO_HELPER="$HP_NO_HELPER" \
      HP_MODDIR="$HP_MODDIR" HP_AP_STATE="$FX/airplane" HP_FORCE_FILE="$FX/force" \
      HP_SUSPEND_FILE="$FX/suspend" HP_OWNED_FILE="$FX/owned" HP_STATE_DIR="$FX/state" \
      HP_BATTERY_FILE="$FX/battery" \
      HP_REC="$FX/rec" FAKE_LOG="$FX/fake.log" FAKE_RC="$FAKE_RC" \
      FAKE_DAPHASE_OUT="$FAKE_DAPHASE_OUT" FAKE_DAPHASE_FILE="$FAKE_DAPHASE_FILE" \
      "$SELF_SH" "$WORK/harness.sh" "$HELPER_FILE" > "$WORK/out" 2> "$WORK/err"
  RUN_RC=$?
  RUN_STDOUT=$(cat "$WORK/out" 2>/dev/null)
  RUN_STDERR=$(cat "$WORK/err" 2>/dev/null)
  RUN_ACTIONS=$(cat "$FX/rec" 2>/dev/null)
  RUN_CALLS=$(cat "$FX/fake.log" 2>/dev/null)
}

# 固定 trace 片段（stub 记录；不含时间戳/真实副作用）
TR_AIR_ON='log_group|air|on|· ✈ airplane mode on: hotspot held off, radios released'
TR_AIR_DISABLE='log|→ airplane mode: disabling hotspot (force mode overridden)'
TR_AIR_MANUAL='log_group|air|manual|· ✈ hotspot was opened manually, left alone (AIRPLANE_OFF_HOTSPOT=0)'
TR_FORCE_HEAD='log_group|act|force|· force mode (ignoring charge/temperature/location conditions)'
TR_FORCE_ENABLE="softap_no_idle_off;$TR_FORCE_HEAD;ensure_wifi_on;log|→ force mode: hotspot is off, enabling again;enable_hotspot;stats_tick;netmon_tick;write_daemon_state;poll_sleep"
TR_FORCE_ON="softap_no_idle_off;$TR_FORCE_HEAD;ensure_wifi_on;apply_alias;refresh_forced_channel;ensure_firewall;clients_apply;portfwd_apply;vpn_ensure;stats_tick;netmon_tick;write_daemon_state;poll_sleep"
TR_SUSPEND_HEAD='log_group|act|suspend|· idle-off suspended, waiting for the charger to be removed'
TR_SUSPEND_HOLD_DISABLE="disable_hotspot|;$TR_SUSPEND_HEAD;stats_tick;netmon_tick;write_daemon_state;poll_sleep"
TR_SUSPEND_HOLD="$TR_SUSPEND_HEAD;stats_tick;netmon_tick;write_daemon_state;poll_sleep"
TR_NORMAL='dhcp_dns_guard;vip_guard'
TR_CLEARED='log|idle suspend cleared (charger removed)'

go_case() {
  _gc_name="$1"; _gc_env="$2"; _gc_dec="$3"; _gc_trace="$4"
  fixture_defaults
  eval "$_gc_env"
  run_block "$_gc_dec"
  _gc_phase=$(printf '%s' "$_gc_dec" | awk '{print $1}')
  _gc_dp_air=0; _gc_dp_force=0; _gc_iter=1
  case "$_gc_phase" in
    airplane) _gc_dp_air=1; _gc_iter=2 ;;
    force) _gc_dp_force=1; _gc_iter=2 ;;
    suspend_hold) _gc_iter=2 ;;
  esac
  t_eq "$RUN_STDOUT" "STATE|$_gc_phase|0|$_gc_dp_air|$_gc_dp_force|1|$_gc_iter" "$_gc_name：Go 路径 STATE（phase/fail_count/dp_air/dp_force/dp_go/iter）"
  t_eq "$RUN_ACTIONS" "$(printf '%s' "$_gc_trace" | tr ';' '\n')" "$_gc_name：Go 路径动作/日志 trace"
  t_eq "$RUN_CALLS" "$EXP_GO_ARGS" "$_gc_name：Go 调用参数逐字一致/恰好 1 次"
}

# file_state PATH → 1/0（用于断言状态文件清理）
file_state() { [ -f "$1" ] && printf '1' || printf '0'; }

run_go_table() {
  go_case "airplane 接管：默认 off_* → snapshot+disable+三射频 off" \
    "HP_AIRPLANE_ON=1;HP_ON=1" \
    "airplane 0 0 1 1 0 1 1 1 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;$TR_AIR_DISABLE;disable_hotspot|airplane;radio_off|wifi;radio_off|bt;radio_off|data;write_daemon_state;poll_sleep"
  t_eq "$(file_state "$FX/state/air")" "1" "airplane 接管：不清 STATE_DIR/air（旧语义：仅非接管分支清）"

  go_case "airplane 接管：热点关 → snapshot+三射频 off，不 disable" \
    "HP_AIRPLANE_ON=1;HP_ON=0" \
    "airplane 0 0 1 0 0 1 1 1 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;radio_off|wifi;radio_off|bt;radio_off|data;write_daemon_state;poll_sleep"

  go_case "airplane 接管：OFF_HOTSPOT=0 手开保留 → air_manual 日志，不 disable" \
    "HP_AIRPLANE_ON=1;HP_ON=1;AIRPLANE_OFF_HOTSPOT=0" \
    "airplane 0 0 1 0 1 1 1 1 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;$TR_AIR_MANUAL;radio_off|wifi;radio_off|bt;radio_off|data;write_daemon_state;poll_sleep"

  go_case "airplane 接管：射频旗标混合（仅 BT off）" \
    "HP_AIRPLANE_ON=1;HP_ON=0;AIRPLANE_OFF_WIFI=0;AIRPLANE_OFF_BT=1;AIRPLANE_OFF_DATA=0" \
    "airplane 0 0 1 0 0 0 1 0 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;radio_off|bt;write_daemon_state;poll_sleep"

  go_case "airplane 接管：off_hotspot=0 但 force → disable（phase 仍 airplane）" \
    "HP_AIRPLANE_ON=1;HP_ON=1;AIRPLANE_OFF_HOTSPOT=0;HP_FORCE=1" \
    "airplane 0 0 1 1 0 1 1 1 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;$TR_AIR_DISABLE;disable_hotspot|airplane;radio_off|wifi;radio_off|bt;radio_off|data;write_daemon_state;poll_sleep"
  t_eq "$(file_state "$FX/force")" "1" "airplane 接管：FORCE_FILE 保持不动"

  go_case "airplane 优先于 force/suspend（discharging 不清 suspend）" \
    "HP_AIRPLANE_ON=1;HP_ON=1;HP_FORCE=1;HP_SUSPEND=1;HP_BATTERY=Discharging" \
    "airplane 0 0 1 1 0 1 1 1 0 0 0 0 0 0 0" \
    "$TR_AIR_ON;snapshot;$TR_AIR_DISABLE;disable_hotspot|airplane;radio_off|wifi;radio_off|bt;radio_off|data;write_daemon_state;poll_sleep"
  t_eq "$(file_state "$FX/suspend")" "1" "airplane 优先：SUSPEND_FILE 未被清除"
  t_eq "$(file_state "$FX/force")" "1" "airplane 优先：FORCE_FILE 未被清除"
  t_eq "$(file_state "$FX/state/air")" "1" "airplane 优先：STATE_DIR/air 未清"

  go_case "normal：非 airplane → clear_air（删除 state/air）+ dhcp/vip" \
    "HP_ON=1;HP_OWNED=1" \
    "normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL"
  t_eq "$(file_state "$FX/state/air")" "0" "normal：STATE_DIR/air 被清除"

  go_case "guard=0+airplane_on=1 → 非 airplane（clear_air + normal）" \
    "HP_AIRPLANE_ON=1;AIRPLANE_GUARD=0;HP_ON=1;HP_OWNED=1" \
    "normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL"
  t_eq "$(file_state "$FX/state/air")" "0" "guard=0：STATE_DIR/air 被清除"

  go_case "restore：AP_STATE manual+三射频快照+热点关 → 调原 airplane_restore" \
    "HP_AP_SPEC=manual:1:1:1;HP_ON=0" \
    "normal 1 0 0 0 0 0 0 0 1 0 1 1 1 1 0" \
    "restore;$TR_NORMAL"
  t_eq "$(file_state "$FX/state/air")" "0" "restore：先 clear_air（删除 state/air）"
  t_eq "$(file_state "$FX/airplane")" "1" "restore：AP_STATE 由原 airplane_restore 处理（harness 中桩，未删）"

  go_case "restore：manual+热点已开 → restore_hotspot_already" \
    "HP_AP_SPEC=manual:1:1:1;HP_ON=1" \
    "normal 1 0 0 0 0 0 0 0 1 0 1 1 1 0 1" \
    "restore;$TR_NORMAL"

  go_case "restore 关闭：AIRPLANE_RESTORE=0 → restore_disabled（仍调 airplane_restore）" \
    "HP_AP_SPEC=manual:1:1:1;AIRPLANE_RESTORE=0;HP_ON=0" \
    "normal 1 0 0 0 0 0 0 0 1 1 0 0 0 0 0" \
    "restore;$TR_NORMAL"

  go_case "restore：owner=ours → 只恢复快照射频（不重开手动热点）" \
    "HP_AP_SPEC=ours:0:1:0;HP_ON=0" \
    "normal 1 0 0 0 0 0 0 0 1 0 0 1 0 0 0" \
    "restore;$TR_NORMAL"

  go_case "restore + force：先 restore 标志，再走 force 块" \
    "HP_AP_SPEC=manual:1:0:0;HP_FORCE=1;HP_ON=0" \
    "force 1 0 0 0 0 0 0 0 1 0 1 0 0 1 0" \
    "restore;$TR_NORMAL;$TR_FORCE_ENABLE"

  go_case "force：热点关 → 原 force 块（enable_hotspot + 日志）" \
    "HP_FORCE=1;HP_ON=0" \
    "force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_FORCE_ENABLE"
  t_eq "$(file_state "$FX/state/air")" "0" "force：先 clear_air（删除 state/air）"

  go_case "force：热点开 owned → 原 force 块（apply_alias…vpn_ensure）" \
    "HP_FORCE=1;HP_ON=1;HP_OWNED=1" \
    "force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_FORCE_ON"

  go_case "force 优先于 suspend（charging）：不 hold、不 disable、不清 suspend" \
    "HP_FORCE=1;HP_SUSPEND=1;HP_BATTERY=Charging;HP_ON=1;HP_OWNED=1" \
    "force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_FORCE_ON"
  t_eq "$(file_state "$FX/suspend")" "1" "force 优先（charging）：SUSPEND_FILE 保留"

  go_case "force 优先于 suspend（discharging）：不 clear_suspend、不清 SUSPEND_FILE" \
    "HP_FORCE=1;HP_SUSPEND=1;HP_BATTERY=Discharging;HP_ON=0" \
    "force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_FORCE_ENABLE"
  t_eq "$(file_state "$FX/suspend")" "1" "force 优先（discharging）：SUSPEND_FILE 保留"

  go_case "suspend hold + owned 热点：disable_hotspot + suspend 日志/早退" \
    "HP_SUSPEND=1;HP_BATTERY=Charging;HP_ON=1;HP_OWNED=1" \
    "suspend_hold 1 0 0 1 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_SUSPEND_HOLD_DISABLE"
  t_eq "$(file_state "$FX/suspend")" "1" "suspend hold：SUSPEND_FILE 保留"
  t_eq "$(file_state "$FX/state/air")" "0" "suspend hold：clear_air 已清 state/air"

  go_case "suspend hold + manual 热点：不 disable" \
    "HP_SUSPEND=1;HP_BATTERY=Charging;HP_ON=1;HP_OWNED=0" \
    "suspend_hold 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_SUSPEND_HOLD"

  go_case "suspend hold + 热点关 owned：不 disable" \
    "HP_SUSPEND=1;HP_BATTERY=Full;HP_ON=0;HP_OWNED=1" \
    "suspend_hold 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_SUSPEND_HOLD"

  go_case "suspend hold + Not charging（→ not-charging）→ hold + disable" \
    "HP_SUSPEND=1;HP_BATTERY='Not charging';HP_ON=1;HP_OWNED=1" \
    "suspend_hold 1 0 0 1 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_SUSPEND_HOLD_DISABLE"

  go_case "suspend hold + 缺电池文件（→ unknown）→ hold + disable" \
    "HP_SUSPEND=1;HP_BATTERY=-;HP_ON=1;HP_OWNED=1" \
    "suspend_hold 1 0 0 1 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_SUSPEND_HOLD_DISABLE"

  go_case "suspend + discharging：clear_suspend（rm+log）后落 normal，不 disable" \
    "HP_SUSPEND=1;HP_BATTERY=Discharging;HP_ON=1;HP_OWNED=1" \
    "normal 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL;$TR_CLEARED"
  t_eq "$(file_state "$FX/suspend")" "0" "suspend discharging：SUSPEND_FILE 被删除"
  t_eq "$(file_state "$FX/state/air")" "0" "suspend discharging：clear_air 已清 state/air"

  go_case "suspend + discharging + AP_STATE：restore 标志 + clear_suspend 后 normal" \
    "HP_AP_SPEC=manual:1:0:0;HP_SUSPEND=1;HP_BATTERY=Discharging;HP_ON=0" \
    "normal 1 1 0 0 0 0 0 0 1 0 1 0 0 1 0" \
    "restore;$TR_NORMAL;$TR_CLEARED"
  t_eq "$(file_state "$FX/suspend")" "0" "restore+suspend discharging：SUSPEND_FILE 被删除"

  go_case "suspend hold + AP_STATE manual+热点已开：先 restore 再 hold+disable" \
    "HP_AP_SPEC=manual:1:0:0;HP_SUSPEND=1;HP_BATTERY=Charging;HP_ON=1;HP_OWNED=1" \
    "suspend_hold 1 0 0 1 0 0 0 0 1 0 1 0 0 0 1" \
    "restore;$TR_NORMAL;$TR_SUSPEND_HOLD_DISABLE"

  go_case "DAPHASE_GO 未设/空 → 默认 1，仍走 Go 路径" \
    "HP_GO=;HP_ON=1;HP_OWNED=1" \
    "normal 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
    "$TR_NORMAL"
}

MODE_REAL=0
run_go_table

echo "== 5. 运行时：回落（DAPHASE_GO=0 / 无 bin / helper 未定义 / 坏 KV / 坏 rc）→ 原样旧块 =="
fallback_case() {
  _fc_name="$1"; _fc_env="$2"; _fc_calls="$3"; _fc_trace="$4"
  fixture_defaults
  eval "$_fc_env"
  run_block "bogus 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
  _fc_dp_air=0; _fc_dp_force=0; _fc_iter=1
  if [ "$HP_OLD_GUARD_RC" = "0" ]; then
    _fc_dp_air=1; _fc_iter=2
  elif [ "$HP_FORCE" = "1" ]; then
    _fc_dp_force=1; _fc_iter=2
  elif [ "$HP_SUSPEND" = "1" ]; then
    case "$HP_BATTERY" in
      Discharging) ;;
      *) _fc_iter=2 ;;
    esac
  fi
  t_eq "$RUN_STDOUT" "STATE||0|$_fc_dp_air|$_fc_dp_force|0|$_fc_iter" "$_fc_name：回落旧路径 STATE"
  t_eq "$RUN_ACTIONS" "$(printf '%s' "$_fc_trace" | tr ';' '\n')" "$_fc_name：回落旧路径动作/日志 trace"
  t_eq "$RUN_CALLS" "$_fc_calls" "$_fc_name：Go 调用次数"
}

TR_OLD_PREFIX='airplane_guard|rc=1;dhcp_dns_guard;vip_guard'

fallback_case "DAPHASE_GO=0 + airplane（旧 airplane_guard 接管）" \
  "HP_GO=0;HP_AIRPLANE_ON=1;HP_ON=1;HP_OLD_GUARD_RC=0" \
  "" "airplane_guard|rc=0;write_daemon_state;poll_sleep"

fallback_case "DAPHASE_GO=0 + force（旧 FORCE_FILE 分支）" \
  "HP_GO=0;HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "DAPHASE_GO=0 + suspend hold（旧 SUSPEND_FILE 分支）" \
  "HP_GO=0;HP_SUSPEND=1;HP_BATTERY=Charging;HP_ON=1;HP_OWNED=1;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_SUSPEND_HOLD_DISABLE"

fallback_case "DAPHASE_GO=0 + suspend discharging（旧块 rm+log 后落 normal）" \
  "HP_GO=0;HP_SUSPEND=1;HP_BATTERY=Discharging;HP_ON=1;HP_OWNED=1;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_CLEARED"
t_eq "$(file_state "$FX/suspend")" "0" "DAPHASE_GO=0 + suspend discharging：旧块删除 SUSPEND_FILE"

fallback_case "DAPHASE_GO=0 + normal" \
  "HP_GO=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX"

fallback_case "坏 KV（phase=bogus）+ force → 旧 force 块" \
  "HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 1 0 unknown 0 0)" \
  "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "坏 KV + airplane → 旧 airplane_guard 接管" \
  "HP_AIRPLANE_ON=1;HP_ON=1;HP_OLD_GUARD_RC=0" \
  "$(go_args 1 1 1 1 1 1 1 1 0 off 0 0 0 0 0 unknown 0 1)" \
  "airplane_guard|rc=0;write_daemon_state;poll_sleep"

fallback_case "rc=126（不可执行）→ 旧 force 块" \
  "HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1;HP_FAKE_RC=126" \
  "$(go_args 0 1 1 1 1 1 1 1 0 off 0 0 0 1 0 unknown 0 0)" \
  "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "DAPHASE_GO=2（非 1）→ 旧 force 块，不调 Go" \
  "HP_GO=2;HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "无 bin/ah-netd → 旧 force 块，不调 Go" \
  "HP_MODDIR=$WORK/nobin;HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "helper 未定义 → 旧 force 块，不调 Go" \
  "HP_NO_HELPER=1;HP_FORCE=1;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"

fallback_case "DAPHASE_GO=0 + force+suspend+discharging：旧 force 优先，不清 suspend" \
  "HP_GO=0;HP_FORCE=1;HP_SUSPEND=1;HP_BATTERY=Discharging;HP_ON=0;HP_OLD_GUARD_RC=1" \
  "" "$TR_OLD_PREFIX;$TR_FORCE_ENABLE"
t_eq "$(file_state "$FX/suspend")" "1" "DAPHASE_GO=0 + force+suspend：旧 force 不清 SUSPEND_FILE"

echo "== 6. 可选：真实 host ah-netd daphase 对齐（AH_DAPHASE_REAL_BIN） =="
REAL_BIN="${AH_DAPHASE_REAL_BIN:-}"
if [ -n "$REAL_BIN" ] && [ -x "$REAL_BIN" ]; then
  mkdir -p "$WORK/modreal/bin"
  cp "$REAL_BIN" "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || t_bad "复制 AH_DAPHASE_REAL_BIN 失败"
  chmod +x "$WORK/modreal/bin/ah-netd.real" 2>/dev/null || :
  cat > "$WORK/modreal/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
  chmod +x "$WORK/modreal/bin/ah-netd" 2>/dev/null || :

  # 裸 CLI 契约：--help / 典型分支 / 参数错 exit 2 无 stdout
  _help=$("$WORK/modreal/bin/ah-netd.real" --help 2>&1)
  has "$_help" 'daphase' "真实 Go：--help 列出 daphase"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --force 1 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|$(daphase_kv force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)" "真实 Go：--force 1 → phase=force（rc0/16 行 KV）"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --airplane-on 1 --hotspot-on 1 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|$(daphase_kv airplane 0 0 1 1 0 1 1 1 0 0 0 0 0 0 0)" "真实 Go：airplane 接管 → 16 行 KV（rc0）"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --force 1 --suspend 1 --battery-status charging 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|$(daphase_kv force 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0)" "真实 Go：force 优先于 suspend → phase=force"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --suspend 1 --battery-status discharging 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|$(daphase_kv normal 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0)" "真实 Go：suspend discharging → normal + clear_suspend"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --ap-state 1 --ap-owner manual --ap-wifi 1 --hotspot-on 1 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "0|$(daphase_kv normal 1 0 0 0 0 0 0 0 1 0 1 0 0 0 1)" "真实 Go：restore manual 已开 → restore_hotspot_already"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --airplane-on 2 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "2|" "真实 Go：--airplane-on 2 → exit 2、无 stdout"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --ap-owner root 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "2|" "真实 Go：--ap-owner root → exit 2、无 stdout"
  _rout=$("$WORK/modreal/bin/ah-netd.real" daphase --battery-status Charging 2>/dev/null); _rrc=$?
  t_eq "$_rrc|$_rout" "2|" "真实 Go：--battery-status Charging（坏枚举）→ exit 2、无 stdout"

  # 同一张 Go 分支表走真实二进制（helper 自洽校验 + 主循环 trace 双重对齐）。
  MODE_REAL=1
  run_go_table
  MODE_REAL=0
else
  t_ok "跳过真实 host binary 对齐（未设 AH_DAPHASE_REAL_BIN；可用 WSL + linux/amd64 构建验证）"
fi

t_summary
