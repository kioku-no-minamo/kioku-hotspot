#!/system/bin/sh
# tests/test_vpnstate.sh —— 1.94 Go 阶段 2e：VPN 健康状态机入 Go（ah-netd vpnstate）
#
# 覆盖：
#   1) 源码/静态契约：vpnstate.go / vpnstate_test.go / main.go 子命令+usage /
#      stabilityd.vpn_state_go + probe_vpn（Go 优先、VPN_STATE_GO=0、仅 got=1 时用 Go 状态机、
#      126/127/坏输出回落旧 shell 状态机、旧实现/iface/route/route-only/absent 早退保留、无 grep -q 管道）；
#   2) 运行时（fake ah-netd + fake curl + stub iface/route + 抽取 stabilityd 函数）：
#      - Go 路径：第 1 个 Go 子进程 vpnprobe → 第 2 个 vpnstate，参数与当前 HEALTH_STATE/FAILS/OKS/
#        ok/EDGE_OKS/SB_PATH_PROBE_FAILS 一致；
#      - Go 输出 health_state/fails/oks 被 shell 原样落值（manual 模式证明不是 shell 重算）；
#      - 状态机各分支（fake auto 与 Go 同语义）：unknown→up/down、up/down 抖动、EDGE_OKS=2/3/1、
#        FAILS 阈值 2/1、absent 保留、down 恢复 OKS 迟滞；
#      - 坏输出/非 0/126/127 → 回落旧 shell 状态机（结果仍与旧行为一致，且只尝试 vpnstate 一次）；
#      - VPN_STATE_GO=0 强制旧 shell 状态机；VPN_STATE_GO 默认 1；
#      - VPN_PROBE_GO=0 → HTTP 走 curl，状态机也走旧 shell（不调用 vpnstate；Go/旧路径不混用）；
#      - vpnprobe 失败/坏输出 → 回落旧 curl，状态机也走旧 shell（不调用 vpnstate）；
#      - VIF down/空、uid 路由不对、SB_PATH_CHECK=0、SB_PATH_PROBE=0 route-only、
#        no curl route-only → absent/route-only 语义保留，不调用 Go 状态机；
#      - 无 ah-netd（-x 失败）→ 回落旧 curl + 旧状态机；
#      - PROBE_TS/HEALTH_TS 仍由 shell 更新；HEALTH_CODE/WHY 由 shell 原样保留。
# 事件 vip_degraded 一类不在 probe_vpn：主循环的 event/log/restart 未改（静态断言）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_vpnstate.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/bin"
trap 'rm -rf "$WORK"' EXIT INT TERM

SELF="$ROOT/tests/test_vpnstate.sh"
STAB="$ROOT/tools/stabilityd.sh"
VPNGO="$ROOT/src/ahnetd/vpnstate.go"
VPNGOT="$ROOT/src/ahnetd/vpnstate_test.go"
MAIN="$ROOT/src/ahnetd/main.go"

# 本机 Windows/MSYS：PATH 里的 timeout 可能是 Windows 自带（不接受 `timeout 10 cmd` 用法）。
# 只把可用的 GNU timeout 放进临时目录提前，不把整个 Git usr/bin 提前（避免换掉 sed）。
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
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_vpnstate.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$VPNGO" "$VPNGOT" "$MAIN" "$STAB" "$SELF"; do
  t_file "$f" "${f##*/} 存在"
done
sh -n "$STAB" 2>/dev/null; t_zero $? "stabilityd.sh sh -n 通过"
sh -n "$SELF" 2>/dev/null; t_zero $? "test_vpnstate.sh sh -n 通过"

VS_SRC=$(cat "$VPNGO")
VST_SRC=$(cat "$VPNGOT")
MAIN_SRC=$(cat "$MAIN")
STAB_SRC=$(cat "$STAB")
PV_SRC=$(fn "$STAB" probe_vpn)
SG_SRC=$(fn "$STAB" vpn_state_go)
GH_SRC=$(fn "$STAB" vpn_probe_http_go)
VS_CODE=$(sed 's#//.*$##' "$VPNGO")

# ---- vpnstate.go ----
has "$VS_SRC" '--state' "vpnstate 支持 --state"
has "$VS_SRC" '--fails' "vpnstate 支持 --fails"
has "$VS_SRC" '--oks' "vpnstate 支持 --oks"
has "$VS_SRC" '--ok' "vpnstate 支持 --ok"
has "$VS_SRC" '--edge-oks' "vpnstate 支持 --edge-oks"
has "$VS_SRC" '--fail-threshold' "vpnstate 支持 --fail-threshold"
has "$VS_SRC" 'vpnStateTransition' "纯状态转移函数 vpnStateTransition"
has "$VS_SRC" 'vpnStateUp' "状态常量 up"
has "$VS_SRC" 'vpnStateDown' "状态常量 down"
has "$VS_SRC" 'vpnStateUnknown' "状态常量 unknown"
has "$VS_SRC" 'vpnStateAbsent' "状态常量 absent"
has "$VS_SRC" 'health_state=%s\nfails=%d\noks=%d\n' "stdout 3 行 KV 格式 health_state/fails/oks"
has "$VS_SRC" 'runVPNStateCLI' "vpnstate CLI 入口"
has "$VS_SRC" 'defaultVPNEdgeOKS' "EDGE_OKS 默认 2"
has "$VS_SRC" 'defaultVPNFailThreshold' "SB_PATH_PROBE_FAILS 默认 2"
lacks "$VS_CODE" 'os/exec' "vpnstate 纯函数：不 exec（无 os/exec）"
lacks "$VS_CODE" 'exec.Command' "vpnstate 纯函数：无 exec.Command"
lacks "$VS_CODE" 'net/http' "vpnstate 纯函数：无 net/http"
lacks "$VS_CODE" 'iptables' "vpnstate 不写内核策略（无 iptables）"
lacks "$VS_CODE" 'golang.org/x' "只用标准库（无 golang.org/x）"
lacks "$VS_CODE" 'github.com/' "只用标准库（无第三方包）"

# ---- vpnstate_test.go ----
has "$VST_SRC" 'TestParseVPNStateArgs' "Go 测试：参数解析"
has "$VST_SRC" 'TestVPNStateTransitionMatrix' "Go 测试：状态转移矩阵"
has "$VST_SRC" 'TestVPNStateFlappingAndRecoverySequence' "Go 测试：up/down 抖动与恢复序列"
has "$VST_SRC" 'TestVPNStateUnknownAndAbsentPreserved' "Go 测试：unknown/absent 边界保留"
has "$VST_SRC" 'TestVPNStateMatchesOldShellSemantics' "Go 测试：与旧 shell 直译穷举对齐"
has "$VST_SRC" 'TestVPNStateInvariants' "Go 测试：不变量"
has "$VST_SRC" 'TestRunVPNStateCLI' "Go 测试：CLI stdout/退出码"
has "$VST_SRC" 'vpnState{vpnStateDown, 0, 1}' "Go 测试：EDGE_OKS=2 首次成功仍 down"
has "$VST_SRC" 'vpnState{vpnStateAbsent, 1, 0}' "Go 测试：absent 未达阈值保留"

# ---- main.go ----
has "$MAIN_SRC" 'case "vpnstate":' "main.go 新增 vpnstate 分支"
has "$MAIN_SRC" 'runVPNStateCLI' "main.go 调 runVPNStateCLI"
has "$MAIN_SRC" 'vpnprobe|vpnstate|pathprobe|vipprobe|stop' "usage 行列出 vpnstate（并保留 pathprobe|vipprobe|stop 子串）"
has "$MAIN_SRC" 'vpnstate   VPN health state machine' "usage 说明 vpnstate"

# ---- stabilityd：vpn_state_go 助手 ----
has "$STAB_SRC" 'vpn_state_go()' "stabilityd 新增 vpn_state_go 助手"
has "$SG_SRC" '"$MODDIR/bin/ah-netd" vpnstate --state "${HEALTH_STATE:-unknown}"' "调 ah-netd vpnstate 并传当前 HEALTH_STATE"
has "$SG_SRC" '--fails "${FAILS:-0}" --oks "${OKS:-0}" --ok "$1"' "传当前 FAILS/OKS 与本次 ok"
has "$SG_SRC" '--edge-oks "${EDGE_OKS:-2}" --fail-threshold "${SB_PATH_PROBE_FAILS:-2}"' "传 EDGE_OKS / SB_PATH_PROBE_FAILS"
has "$SG_SRC" 'timeout 10 "$MODDIR/bin/ah-netd" vpnstate' "vpnstate 外层 timeout 10 兜底"
has "$SG_SRC" '126|127) return 1' "vpnstate 不可执行（126/127）→ 回落"
has "$SG_SRC" "while IFS='=' read -r k v" "解析 3 行 KV（IFS='=' read）"
has "$SG_SRC" 'case "$st" in up|down|unknown|absent)' "校验 health_state 枚举"
has "$SG_SRC" 'VPN_STATE_GO_STATE=$st; VPN_STATE_GO_FAILS=$fails; VPN_STATE_GO_OKS=$oks' "助手只写 VPN_STATE_GO_* 临时结果"
lacks "$SG_SRC" 'HEALTH_STATE=' "vpn_state_go 不赋值 HEALTH_STATE（状态由 probe_vpn 落值）"
lacks "$SG_SRC" 'HEALTH_CODE' "vpn_state_go 不碰 HEALTH_CODE"
lacks "$SG_SRC" 'HEALTH_WHY' "vpn_state_go 不碰 HEALTH_WHY"
lacks "$SG_SRC" 'HEALTH_TS' "vpn_state_go 不碰 HEALTH_TS"
lacks "$SG_SRC" 'PROBE_TS' "vpn_state_go 不碰 PROBE_TS"
lacks "$SG_SRC" 'event ' "vpn_state_go 不发事件（事件在主循环）"
lacks "$SG_SRC" 'log ' "vpn_state_go 不记日志"
lacks "$SG_SRC" 'maybe_restart_proxy' "vpn_state_go 不触发 restart"

# ---- stabilityd：probe_vpn ----
has "$PV_SRC" 'vpn_state_go "$ok"' "probe_vpn 在 HTTP 探测之后尝试 Go 状态机"
has "$PV_SRC" 'VPN_STATE_GO:-1' "VPN_STATE_GO 默认 1（=0 强制旧 shell 状态机）"
has "$PV_SRC" 'command -v vpn_state_go' "helper 未定义时（抽取测试）走旧 shell 状态机"
has "$PV_SRC" '[ "$got" = 1 ]' "只有 HTTP 由 Go 完成（got=1）才用 Go 状态机（Go/旧路径不混用）"
has "$PV_SRC" 'HEALTH_STATE=$VPN_STATE_GO_STATE; FAILS=$VPN_STATE_GO_FAILS; OKS=$VPN_STATE_GO_OKS' "Go 结果由 probe_vpn 落值"
has "$PV_SRC" 'vpn_probe_http_go' "vpn_probe_http_go 保持（阶段 2c 未动）"
has "$PV_SRC" 'HEALTH_CODE=$code' "HEALTH_CODE 仍由 shell 落值"
has "$PV_SRC" 'HEALTH_WHY=$why' "HEALTH_WHY 仍由 shell 落值"
has "$PV_SRC" 'HEALTH_TS=$now' "HEALTH_TS 仍由 shell 更新"
has "$PV_SRC" 'FAILS=$((FAILS + 1))' "旧 shell 状态机 FAILS 递增保留（回落路径）"
has "$PV_SRC" 'OKS=$((OKS + 1))' "旧 shell 状态机 OKS 递增保留（回落路径）"
has "$PV_SRC" '[ "$OKS" -ge "$EDGE_OKS" ] && HEALTH_STATE=up' "旧 shell 状态机 EDGE_OKS 迟滞保留（回落路径）"
has "$PV_SRC" '[ "$FAILS" -ge "$SB_PATH_PROBE_FAILS" ] && HEALTH_STATE=down' "旧 shell 状态机 2-strike 保留（回落路径）"
has "$PV_SRC" 'nl_iface_up "$VIF"' "VIF link 检查仍在 shell"
has "$PV_SRC" 'ip route get 1.1.1.1 uid "$probe_uid"' "uid 路由检查仍在 shell"
has "$PV_SRC" 'HEALTH_STATE=absent; HEALTH_CODE=""; HEALTH_WHY="no ${VIF:-vpn}"' "VIF 异常 absent 早退仍在 shell"
has "$PV_SRC" 'HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY="route-only"; FAILS=0; OKS=0' "SB_PATH_PROBE=0 route-only 早退仍在 shell"
has "$PV_SRC" 'no curl, route-only' "no curl 的 route-only 旧降级保留"
has "$PV_SRC" 'SB_PATH_CHECK' "SB_PATH_CHECK 开关保留"
has "$PV_SRC" 'SB_PATH_PROBE' "SB_PATH_PROBE 开关保留"
lacks "$STAB_SRC" '| grep -q' "未新增提前退出 grep -q 管道（smoke 门禁）"
has "$GH_SRC" 'timeout 10 "$MODDIR/bin/ah-netd" vpnprobe --timeout 3s' "vpn_probe_http_go 仍未改（阶段 2c）"

echo "== 2. fake ah-netd / fake curl / stub iface+route =="
cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  vpnprobe)
    case "${FAKE_HTTP_MODE:-ok}" in
      ok) printf 'ok=1\ncode=204\nwhy= generate_204=204\n'; exit 0 ;;
      fail) printf 'ok=0\ncode=000\nwhy= generate_204=000 ipinfo.io=000\n'; exit 0 ;;
      fail500) printf 'ok=0\ncode=500\nwhy= generate_204=500 ipinfo.io=503\n'; exit 0 ;;
      err) exit 1 ;;
      bad) printf 'not-a-vpnprobe-result\n'; exit 0 ;;
      *) exit 1 ;;
    esac ;;
  vpnstate)
    case "${FAKE_STATE_MODE:-auto}" in
      auto)
        shift
        state=""; fails=""; oks=""; ok=""; edge=2; thr=2
        while [ $# -gt 0 ]; do
          case "$1" in
            --state) state=$2; shift 2 ;;
            --fails) fails=$2; shift 2 ;;
            --oks) oks=$2; shift 2 ;;
            --ok) ok=$2; shift 2 ;;
            --edge-oks) edge=$2; shift 2 ;;
            --fail-threshold) thr=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ "$ok" = 1 ]; then
          fails=0
          if [ "$state" = down ]; then
            oks=$((oks + 1))
            [ "$oks" -ge "$edge" ] && state=up
          else
            state=up; oks=0
          fi
        else
          oks=0
          fails=$((fails + 1))
          [ "$fails" -ge "$thr" ] && state=down
        fi
        printf 'health_state=%s\nfails=%s\noks=%s\n' "$state" "$fails" "$oks"
        exit 0 ;;
      manual) printf 'health_state=%s\nfails=%s\noks=%s\n' "${FAKE_RESULT_STATE:-up}" "${FAKE_RESULT_FAILS:-0}" "${FAKE_RESULT_OKS:-0}"; exit 0 ;;
      garbage) printf 'not-a-vpnstate-result\n'; exit 0 ;;
      empty) exit 0 ;;
      badstate) printf 'health_state=sideways\nfails=0\noks=0\n'; exit 0 ;;
      badfails) printf 'health_state=up\nfails=x\noks=0\n'; exit 0 ;;
      badoks) printf 'health_state=up\nfails=0\noks=-1\n'; exit 0 ;;
      leadingzero) printf 'health_state=up\nfails=00\noks=0\n'; exit 0 ;;
      leadingzerooks) printf 'health_state=up\nfails=0\noks=01\n'; exit 0 ;;
      missingfails) printf 'health_state=up\noks=0\n'; exit 0 ;;
      missingoks) printf 'health_state=up\nfails=0\n'; exit 0 ;;
      missingstate) printf 'fails=0\noks=0\n'; exit 0 ;;
      ok1nonzero) printf 'health_state=down\nfails=2\noks=0\n'; exit 0 ;;
      ok1absent) printf 'health_state=absent\nfails=0\noks=0\n'; exit 0 ;;
      ok0oksnonzero) printf 'health_state=up\nfails=0\noks=1\n'; exit 0 ;;
      ok0fails0) printf 'health_state=up\nfails=0\noks=0\n'; exit 0 ;;
      err) exit 1 ;;
      exec126) exit 126 ;;
      exec127) exit 127 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$WORK/mod/bin/ah-netd" 2>/dev/null || :

cat > "$WORK/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
n=$(wc -l < "$FAKE_CURL_LOG" | tr -d ' ')
val=""
i=0
for c in ${FAKE_CURL_CODES:-204}; do
  i=$((i + 1))
  [ "$i" = "$n" ] && val=$c
done
[ -n "$val" ] || val=204
printf '%s' "$val"
exit 0
EOF
chmod +x "$WORK/bin/curl" 2>/dev/null || :
export PATH="$WORK/bin:$PATH"

FAKE_LOG="$WORK/go.log"; FAKE_CURL_LOG="$WORK/curl.log"; IP_LOG="$WORK/ip.log"
export FAKE_LOG FAKE_CURL_LOG IP_LOG
export FAKE_HTTP_MODE FAKE_STATE_MODE FAKE_RESULT_STATE FAKE_RESULT_FAILS FAKE_RESULT_OKS FAKE_CURL_CODES FAKE_IFACE_UP
FAKE_HTTP_MODE=ok; FAKE_STATE_MODE=auto
FAKE_RESULT_STATE=up; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=0
FAKE_CURL_CODES=204; FAKE_IFACE_UP=1
IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
MODDIR="$WORK/mod"

nl_iface_up() { [ "${FAKE_IFACE_UP:-1}" = "1" ]; }
ip() { printf '%s\n' "$*" >> "$IP_LOG"; printf '%s\n' "$IP_ROUTE_OUT"; }

# 从 stabilityd.sh 抠出三个纯函数（脚本会进主循环，不能直接 source）。
eval "$(fn "$STAB" vpn_probe_http_go)"
eval "$(fn "$STAB" vpn_state_go)"
eval "$(fn "$STAB" probe_vpn)"

reset_case() {
  VIF=tun0; SB_PATH_CHECK=1; SB_PATH_PROBE=1; SB_UID=0
  SB_PATH_PROBE_FAILS=2; EDGE_OKS=2
  FAILS=0; OKS=0
  HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY=""; HEALTH_TS=0; PROBE_TS=0
  FAKE_HTTP_MODE=ok; FAKE_STATE_MODE=auto
  FAKE_RESULT_STATE=up; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=0
  FAKE_CURL_CODES=204; FAKE_IFACE_UP=1
  IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
  VPN_PROBE_GO=1; VPN_STATE_GO=1
  : > "$FAKE_LOG"; : > "$FAKE_CURL_LOG"; : > "$IP_LOG"
}
go_calls() { wc -l < "$FAKE_LOG" | tr -d ' '; }
vpnprobe_calls() { awk '$1 == "vpnprobe" { n++ } END { print n + 0 }' "$FAKE_LOG"; }
vpnstate_calls() { awk '$1 == "vpnstate" { n++ } END { print n + 0 }' "$FAKE_LOG"; }
curl_calls() { wc -l < "$FAKE_CURL_LOG" | tr -d ' '; }

echo "== 3. Go 路径：vpnprobe → vpnstate 两个子进程；参数与落值 =="
reset_case; HEALTH_STATE=down; FAILS=0; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|2" "Go 状态机：down+OKS=1 + ok → up（EDGE_OKS=2 迟滞）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(go_calls)|$(curl_calls)" "1|1|2|0" "一次探测：vpnprobe+vpnstate 各 1 次（总 2），curl 0 次"
t_eq "$(sed -n '1p' "$FAKE_LOG")" "vpnprobe --timeout 3s" "调用顺序：第 1 个 Go 子进程是 vpnprobe --timeout 3s"
t_eq "$(sed -n '2p' "$FAKE_LOG")" "vpnstate --state down --fails 0 --oks 1 --ok 1 --edge-oks 2 --fail-threshold 2" "vpnstate 参数 = 当前 HEALTH_STATE/FAILS/OKS/ok/EDGE_OKS/SB_PATH_PROBE_FAILS"
t_ne "$PROBE_TS" "0" "PROBE_TS 由 shell 更新"
t_ne "$HEALTH_TS" "0" "HEALTH_TS 由 shell 更新"

# manual：Go 输出 health_state=down（auto 应算 up/0/0）→ shell 原样采用，证明不是 shell 重算。
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=down; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "down|204| generate_204=204|0|1" "manual 输出被原样落值（state/fails/oks 取 Go；CODE/WHY 由 shell 保留）"
t_eq "$(vpnstate_calls)" "1" "manual：vpnstate 调用 1 次"

# manual ok=0 + absent：helper 校验允许 absent（ok=0 时保留 absent），shell 原样落值。
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_HTTP_MODE=fail; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=absent; FAKE_RESULT_FAILS=1; FAKE_RESULT_OKS=0
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent|000| generate_204=000 ipinfo.io=000|1|0" "manual：ok=0 时 Go 输出 absent 被原样保留"
t_eq "$(sed -n '2p' "$FAKE_LOG")" "vpnstate --state up --fails 0 --oks 0 --ok 0 --edge-oks 2 --fail-threshold 2" "ok=0 时传 --ok 0"

# 自定义计数原样传给 Go；up+ok 清 FAILS/OKS。
reset_case; HEALTH_STATE=up; FAILS=3; OKS=2
probe_vpn
t_eq "$(sed -n '2p' "$FAKE_LOG")" "vpnstate --state up --fails 3 --oks 2 --ok 1 --edge-oks 2 --fail-threshold 2" "FAILS=3/OKS=2 原样传给 Go"
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "up + ok → FAILS=0/OKS=0"

echo "== 4. 状态机各分支（fake auto 与 Go 同语义；shell 传参 + 落值） =="
# up → fail×2 → down → ok → ok → up → ok
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0
FAKE_HTTP_MODE=fail; probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|1|0" "up + 第 1 次失败 → 仍 up、FAILS=1"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "up + 第 2 次失败（SB_PATH_PROBE_FAILS=2）→ down"
FAKE_HTTP_MODE=ok; probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "down 后第 1 次成功 → FAILS=0、OKS=1、仍 down（EDGE_OKS=2）"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|2" "down 后连续第 2 次成功 → up、OKS=2"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "up 后成功 → OKS 清 0"
t_eq "$(curl_calls)" "0" "Go 路径全程不调用 curl"

# 抖动：失败后成功（未到阈值）清 FAILS。
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_HTTP_MODE=fail
probe_vpn
FAKE_HTTP_MODE=ok; probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "失败后成功（未到阈值）→ FAILS 清零，仍 up"

# unknown → up / down
reset_case; HEALTH_STATE=unknown; FAILS=0; OKS=0; FAKE_HTTP_MODE=fail
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "unknown|1|0" "unknown + 第 1 次失败 → 保持 unknown（未达阈值）"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "unknown + 第 2 次失败 → down"
reset_case; HEALTH_STATE=unknown; FAILS=0; OKS=0
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "unknown + ok → up/FAILS=0/OKS=0"

# absent 保留
reset_case; HEALTH_STATE=absent; FAILS=0; OKS=0; FAKE_HTTP_MODE=fail
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "absent|1|0" "absent + 第 1 次失败 → 保持 absent（未达阈值）"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "absent + 第 2 次失败 → down"
reset_case; HEALTH_STATE=absent; FAILS=1; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "absent + ok → up/FAILS=0/OKS=0"

# EDGE_OKS=3：恢复需要 3 次；阈值传入 Go
reset_case; HEALTH_STATE=down; FAILS=0; OKS=0; EDGE_OKS=3
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "EDGE_OKS=3：第 1 次成功 OKS=1 仍 down"
t_eq "$(sed -n '2p' "$FAKE_LOG")" "vpnstate --state down --fails 0 --oks 0 --ok 1 --edge-oks 3 --fail-threshold 2" "EDGE_OKS=3 传入 Go"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|2" "EDGE_OKS=3：第 2 次成功 OKS=2 仍 down"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|3" "EDGE_OKS=3：第 3 次成功 → up、OKS=3"

# EDGE_OKS=1：首次成功即恢复
reset_case; HEALTH_STATE=down; FAILS=0; OKS=0; EDGE_OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|1" "EDGE_OKS=1：down 后首次成功即 up"

# SB_PATH_PROBE_FAILS=1：首次失败即 down；阈值传入 Go
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; SB_PATH_PROBE_FAILS=1; FAKE_HTTP_MODE=fail
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|1|0" "SB_PATH_PROBE_FAILS=1：首次失败即 down"
t_eq "$(sed -n '2p' "$FAKE_LOG")" "vpnstate --state up --fails 0 --oks 0 --ok 0 --edge-oks 2 --fail-threshold 1" "SB_PATH_PROBE_FAILS=1 传入 Go"

echo "== 5. 坏输出 / 非 0 / 126 / 127 → 回落旧 shell 状态机 =="
for _mode in garbage empty badstate badfails badoks leadingzero leadingzerooks missingfails missingoks missingstate ok1nonzero ok1absent err exec1 exec126 exec127; do
  reset_case; HEALTH_STATE=up; FAILS=1; OKS=1; FAKE_HTTP_MODE=ok; FAKE_STATE_MODE=$_mode
  probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "FAKE_STATE_MODE=$_mode → 回落旧 shell 状态机：up+ok 清 FAILS/OKS"
  t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "1|1|0" "FAKE_STATE_MODE=$_mode：vpnprobe 成功 → vpnstate 尝试 1 次 → 回落（不再 curl）"
done
for _mode in garbage badstate badoks missingfails ok0oksnonzero ok0fails0 err exec126 exec127; do
  reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_HTTP_MODE=fail; FAKE_STATE_MODE=$_mode
  probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|000| generate_204=000 ipinfo.io=000|1|0" "FAKE_STATE_MODE=$_mode（ok=0）→ 回落旧 shell 状态机：up/FAILS=1"
  t_eq "$(vpnstate_calls)|$(curl_calls)" "1|0" "FAKE_STATE_MODE=$_mode（ok=0）：vpnstate 尝试 1 次 → 回落（不再 curl）"
done

echo "== 6. VPN_STATE_GO=0 强制旧 shell 状态机；默认 1 =="
reset_case; VPN_STATE_GO=0; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=down; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "VPN_STATE_GO=0：旧 shell 状态机（manual 的 down 输出不采用）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "1|0|0" "VPN_STATE_GO=0：不调用 vpnstate（vpnprobe 仍 Go）"

reset_case; VPN_STATE_GO=0; HEALTH_STATE=down; FAILS=0; OKS=0
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "VPN_STATE_GO=0 旧状态机：down + ok → OKS=1、仍 down"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|2" "VPN_STATE_GO=0 旧状态机：第 2 次成功 → up、OKS=2"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "VPN_STATE_GO=0 旧状态机：up + ok → OKS=0"
FAKE_HTTP_MODE=fail; probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|1|0" "VPN_STATE_GO=0 旧状态机：up + 第 1 次失败 → FAILS=1"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "VPN_STATE_GO=0 旧状态机：第 2 次失败 → down"
t_eq "$(vpnstate_calls)" "0" "VPN_STATE_GO=0 全序列：vpnstate 0 次"

reset_case; unset VPN_STATE_GO; HEALTH_STATE=down; FAILS=0; OKS=0; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=up; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=2
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|2" "VPN_STATE_GO 未设（默认 1）→ 走 Go 状态机（manual 输出生效）"
t_eq "$(vpnstate_calls)" "1" "VPN_STATE_GO 未设：vpnstate 被调用 1 次"

echo "== 7. HTTP 走 curl / VPN_PROBE_GO=0 → 状态机也走旧 shell（不调 vpnstate） =="
reset_case; VPN_PROBE_GO=0; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=down; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=1; FAKE_CURL_CODES="204"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "VPN_PROBE_GO=0：curl 204 → 旧状态机 up（不采用 manual）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "0|0|1" "VPN_PROBE_GO=0：不调 vpnprobe/vpnstate，只走 curl"

reset_case; VPN_PROBE_GO=0; HEALTH_STATE=down; FAILS=0; OKS=0; FAKE_CURL_CODES="204"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$FAILS|$OKS" "down|204|0|1" "VPN_PROBE_GO=0：down 后成功 → 旧状态机 OKS=1"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$FAILS|$OKS" "up|204|0|2" "VPN_PROBE_GO=0：第 2 次成功 → up"

reset_case; VPN_PROBE_GO=0; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_CURL_CODES="500 401"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|401| generate_204=500 =401|0|0" "VPN_PROBE_GO=0：curl 首 500 次 401 → 成功"
t_eq "$(vpnstate_calls)" "0" "VPN_PROBE_GO=0：curl 成功也不调用 vpnstate（Go/旧路径不混用）"

# vpnprobe 失败/坏输出 → curl；状态机也留旧 shell。
reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_HTTP_MODE=err; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=down; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=1; FAKE_CURL_CODES="500 204"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=500 =204|0|0" "vpnprobe 失败 → 回落 curl；状态机走旧 shell（不采用 manual）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "1|0|2" "vpnprobe 失败：不调用 vpnstate，curl 2 次"

reset_case; HEALTH_STATE=up; FAILS=0; OKS=0; FAKE_HTTP_MODE=bad; FAKE_CURL_CODES="500 500"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|500| generate_204=500 =500|1|0" "vpnprobe 坏输出 → curl 两 URL 均 500 → FAILS=1"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "1|0|2" "vpnprobe 坏输出：不调用 vpnstate，curl 2 次"

echo "== 8. absent / route-only 早退保留（不调用 Go 状态机） =="
reset_case; FAKE_IFACE_UP=0; HEALTH_STATE=up; FAILS=3; OKS=1; FAKE_STATE_MODE=manual
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||no tun0|3|1" "VIF link down → absent（保留 FAILS/OKS，不调 Go）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "0|0|0" "VIF link down：不调 Go/curl"

reset_case; VIF=""; HEALTH_STATE=up; FAILS=3; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||no vpn|3|1" "VIF 为空 → absent / no vpn（保留计数）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "0|0|0" "VIF 为空：不调 Go/curl"

reset_case; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; SB_UID=1017; HEALTH_STATE=up; FAILS=3; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||uid 1017 not via tun0|0|0" "路由不经 VIF → absent + FAILS/OKS 清零"
t_contains 'route get 1.1.1.1 uid 1017' "$(cat "$IP_LOG")" "路由检查用 SB_UID=1017"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "0|0|0" "路由不对：不调 Go/curl"

reset_case; IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"; SB_UID=1017
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$FAILS|$OKS" "up|204|0|0" "uid 1017 路由 dev tun0 → 继续 Go 探测/状态机"
t_contains 'route get 1.1.1.1 uid 1017' "$(cat "$IP_LOG")" "路由正确路径也查 SB_UID"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)" "1|1" "路由正确：Go 路径两个子进程各 1 次"

reset_case; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; SB_PATH_CHECK=0
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY" "up|204| generate_204=204" "SB_PATH_CHECK=0：跳过 uid 路由检查（VIF link 仍在）→ Go 探测"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)" "1|1" "SB_PATH_CHECK=0：Go 路径照常（vpnprobe+vpnstate）"

reset_case; SB_PATH_PROBE=0; HEALTH_STATE=up; FAILS=2; OKS=1; FAKE_STATE_MODE=manual; FAKE_RESULT_STATE=down; FAKE_RESULT_FAILS=0; FAKE_RESULT_OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up||route-only|0|0" "SB_PATH_PROBE=0 → route-only（早退，不改用 Go 输出）"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)|$(curl_calls)" "0|0|0" "route-only：不调用 Go 状态机/curl"

# 无 curl 的 route-only 旧降级：PATH 只留 date（SB_PATH_CHECK=0 不需要 head），command -v curl 失败。
reset_case; VPN_PROBE_GO=0; VPN_STATE_GO=0; SB_PATH_CHECK=0; HEALTH_STATE=up; FAILS=2; OKS=1
mkdir -p "$WORK/minbin"
printf '#!/bin/sh\necho 0\n' > "$WORK/minbin/date"
chmod +x "$WORK/minbin/date" 2>/dev/null || :
_SAVED_PATH=$PATH
PATH="$WORK/minbin"
probe_vpn
PATH=$_SAVED_PATH
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up||no curl, route-only|0|0" "无 curl（VPN_PROBE_GO=0）：no curl, route-only 旧降级保留"
t_eq "$(vpnprobe_calls)|$(vpnstate_calls)" "0|0" "无 curl：不调 Go"

echo "== 9. 无 ah-netd（-x 失败）→ 回落旧 curl + 旧状态机 =="
reset_case; mv "$WORK/mod/bin/ah-netd" "$WORK/mod/bin/ah-netd.off"
FAKE_CURL_CODES="204"; probe_vpn
mv "$WORK/mod/bin/ah-netd.off" "$WORK/mod/bin/ah-netd"
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "无 ah-netd → 回落旧 curl + 旧状态机"
t_eq "$(go_calls)|$(curl_calls)" "0|1" "无 ah-netd：不调用 Go，curl 1 次"

t_summary
