#!/system/bin/sh
# tests/test_pathvip_probe.sh —— 1.93 Go 阶段 2d：路径探针 + VIP 探针执行入 Go
#   （ah-netd pathprobe / vipprobe；stabilityd.probe_path / probe_vip 优先 Go，旧 shell 回落）
#
# 覆盖：
#   1) 源码/静态契约：pathprobe.go / pathprobe_test.go / vipprobe.go / vipprobe_test.go /
#      main.go 子命令+usage / stabilityd 的 Go 优先、*_PROBE_GO=0、126/127/坏输出回落、
#      状态机（PATH_FAILS / VIP_LAST_OK / VIP_TARGET / 日志/事件）仍在 shell、旧实现保留、
#      无 grep -q 提前退出管道；
#   2) 运行时路径探针（fake ah-netd + fake ip / nl_client_src）：
#      - Go relay / weak / direct / unknown 结果交给 shell 状态机（PATH_FAILS 增减/清零）；
#      - Go 失败/126/127/坏输出/不一致 KV → 回落旧 shell 实现（ip / nl_client_src 被调用）；
#      - PATH_PROBE_GO=0 / 无 ah-netd → 强制/回落旧路径；
#      - IFACES 为空 → no share iface 早退，不改 PATH_FAILS，不调用 Go/ip；
#      - 传给 Go 的参数与当前状态一致（--ifaces/--health/--tun-ready/--latch）；
#      - 默认 PATH_PROBE_GO=1；
#   3) 运行时 VIP 探针（fake ah-netd + fake iptables / ping）：
#      - Go ok / disabled / rule missing / target invalid / ping failed → shell 的
#        VIP_OK / VIP_TARGET / VIP_LAST_OK / 日志 / 事件语义与旧实现一致（含 rule missing
#        不覆盖旧 VIP_TARGET、disabled 清 VIP_TARGET、target ? 文案）；
#      - Go 失败/126/127/坏输出 → 回落旧 shell（nat 规则/目标/ping 全走 shell）；
#      - VIP_PROBE_GO=0 / 无 ah-netd → 旧路径；旧路径 rule missing / ping fail / disabled；
#      - 传给 Go 的参数含 --conf/--vip-state。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_pathvip.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/bin" "$WORK/state"
trap 'rm -rf "$WORK"' EXIT INT TERM

SELF="$ROOT/tests/test_pathvip_probe.sh"
STAB="$ROOT/tools/stabilityd.sh"
PATHGO="$ROOT/src/ahnetd/pathprobe.go"
PATHGOT="$ROOT/src/ahnetd/pathprobe_test.go"
VIPGO="$ROOT/src/ahnetd/vipprobe.go"
VIPT="$ROOT/src/ahnetd/vipprobe_test.go"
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
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_pathvip_probe.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$PATHGO" "$PATHGOT" "$VIPGO" "$VIPT" "$MAIN" "$STAB" "$SELF"; do
  t_file "$f" "${f##*/} 存在"
done
sh -n "$STAB" 2>/dev/null; t_zero $? "stabilityd.sh sh -n 通过"
sh -n "$SELF" 2>/dev/null; t_zero $? "test_pathvip_probe.sh sh -n 通过"

P_SRC=$(cat "$PATHGO")
PT_SRC=$(cat "$PATHGOT")
V_SRC=$(cat "$VIPGO")
VT_SRC=$(cat "$VIPT")
MAIN_SRC=$(cat "$MAIN")
STAB_SRC=$(cat "$STAB")
PP_SRC=$(fn "$STAB" probe_path)
PG_SRC=$(fn "$STAB" path_probe_go)
PV_SRC=$(fn "$STAB" probe_vip)
VG_SRC=$(fn "$STAB" vip_probe_go)

# ---- pathprobe.go ----
has "$P_SRC" '--ifaces' "pathprobe 支持 --ifaces"
has "$P_SRC" '--health' "pathprobe 支持 --health"
has "$P_SRC" '--tun-ready' "pathprobe 支持 --tun-ready"
has "$P_SRC" '--latch' "pathprobe 支持 --latch"
has "$P_SRC" '--ip-bin' "pathprobe 支持 --ip-bin"
has "$P_SRC" 'AH_IP_BIN' "pathprobe 默认 ip 可由 AH_IP_BIN 覆盖"
has "$P_SRC" '"-4", "rule", "show"' "执行 ip -4 rule show"
has "$P_SRC" '"neigh", "show", "dev"' "执行 ip neigh show dev <ifc>（nl_client_src 第 1 步）"
has "$P_SRC" '"-4", "addr", "show"' "执行 ip -4 addr show（邻居缺失时回退网段 .100）"
has "$P_SRC" '"route", "get"' "执行 ip route get"
has "$P_SRC" '1.1.1.1' "route get 目标是 1.1.1.1"
has "$P_SRC" '20450:' "识别 20450 规则"
has "$P_SRC" 'iif "+ifc+" "' '规则匹配 "iif <ifc> "（带尾随空格）'
has "$P_SRC" '"sb0"' "relay 期望 dev=sb0"
has "$P_SRC" 'no share iface' "IFACES 为空输出 no share iface"
has "$P_SRC" 'no client src' "无客户端源输出 no client src"
has "$P_SRC" '直连兜底' "direct why 文案与旧 shell 一致"
has "$P_SRC" '期望 sb0/20450' "relay weak why 文案与旧 shell 一致"
has "$P_SRC" '期望直连' "direct weak why 文案与旧 shell 一致"
has "$P_SRC" 'path_ok=%d\nclient_path=%s\nclient_src=%s\npath_why=%s\n' "stdout 4 行 KV 格式"
has "$P_SRC" 'runPathProbeCLI' "pathprobe CLI 入口"
has "$P_SRC" 'exec.Command' "经 os/exec 调 ip"
lacks "$P_SRC" 'golang.org/x' "pathprobe 只用标准库（无 golang.org/x）"
lacks "$P_SRC" 'github.com/' "pathprobe 只用标准库（无第三方包）"

# ---- pathprobe_test.go ----
has "$PT_SRC" 'TestParsePathProbeArgs' "Go 测试：参数解析"
has "$PT_SRC" 'TestPathRulesHave20450' "Go 测试：20450 规则匹配"
has "$PT_SRC" 'TestPathNeighborSrc' "Go 测试：邻居源地址"
has "$PT_SRC" 'TestPathFallbackClientSrc' "Go 测试：网段 .100 回退"
has "$PT_SRC" 'TestPathRouteDev' "Go 测试：route dev 解析"
has "$PT_SRC" 'TestProbePathRelayAndDirect' "Go 测试：relay/direct/weak 判定"
has "$PT_SRC" 'TestProbePathMultiIface' "Go 测试：多 iface 循环（成功继续/weak break）"
has "$PT_SRC" 'TestPathProbeRealExecWithFakeBin' "Go 测试：真实 exec + AH_IP_BIN"
has "$PT_SRC" 'TestMain' "Go 测试：测试二进制充当 fake ip（跨平台）"

# ---- vipprobe.go ----
has "$V_SRC" '--conf' "vipprobe 支持 --conf"
has "$V_SRC" '--vip-state' "vipprobe 支持 --vip-state"
has "$V_SRC" '--iptables-bin' "vipprobe 支持 --iptables-bin"
has "$V_SRC" '--ping-bin' "vipprobe 支持 --ping-bin"
has "$V_SRC" 'AH_IPTABLES_BIN' "iptables 可由 AH_IPTABLES_BIN 覆盖"
has "$V_SRC" 'AH_PING_BIN' "ping 可由 AH_PING_BIN 覆盖"
has "$V_SRC" 'VIP_FORWARD=' "读 config 的 VIP_FORWARD="
has "$V_SRC" '--comment ahctl-vip' "识别新注释 ahctl-vip"
has "$V_SRC" '--comment ah-vip' "兼容旧注释 ah-vip"
has "$V_SRC" '"-w", "5", "-t", "nat", "-S"' "iptables -w 5 -t nat -S"
has "$V_SRC" '"-c", "1", "-W", "1"' "ping -c 1 -W 1 <target>"
has "$V_SRC" 'vip_ok=%d\nvip_target=%s\nvip_why=%s\n' "stdout 3 行 KV 格式"
has "$V_SRC" 'vipWhyDisabled' "输出 disabled"
has "$V_SRC" 'vipWhyRuleMissing' "输出 rule missing"
has "$V_SRC" 'vipWhyTargetInvalid' "输出 target invalid"
has "$V_SRC" 'vipWhyPingFailed' "输出 ping failed"
has "$V_SRC" 'runVIPProbeCLI' "vipprobe CLI 入口"
has "$V_SRC" 'exec.Command' "经 os/exec 调 iptables/ping"
lacks "$V_SRC" 'golang.org/x' "vipprobe 只用标准库（无 golang.org/x）"
lacks "$V_SRC" 'github.com/' "vipprobe 只用标准库（无第三方包）"

# ---- vipprobe_test.go ----
has "$VT_SRC" 'TestParseVIPProbeArgs' "Go 测试：VIP 参数解析"
has "$VT_SRC" 'TestVIPForwardEnabled' "Go 测试：VIP_FORWARD 启停判定"
has "$VT_SRC" 'TestVIPRulePresent' "Go 测试：nat 规则注释"
has "$VT_SRC" 'TestVIPTargetFromState' "Go 测试：VIP_STATE 首行 target"
has "$VT_SRC" 'TestProbeVIPModes' "Go 测试：disabled/rule missing/target invalid/ping failed/ok"
has "$VT_SRC" 'TestVIPProbeRealExecWithFakeBin' "Go 测试：真实 exec + AH_IPTABLES_BIN/AH_PING_BIN"

# ---- main.go ----
has "$MAIN_SRC" 'case "pathprobe":' "main.go 新增 pathprobe 分支"
has "$MAIN_SRC" 'runPathProbeCLI' "main.go 调 runPathProbeCLI"
has "$MAIN_SRC" 'case "vipprobe":' "main.go 新增 vipprobe 分支"
has "$MAIN_SRC" 'runVIPProbeCLI' "main.go 调 runVIPProbeCLI"
has "$MAIN_SRC" 'pathprobe  client-view path probe' "usage 说明 pathprobe"
has "$MAIN_SRC" 'vipprobe   VIP DNAT rule' "usage 说明 vipprobe"
has "$MAIN_SRC" 'pathprobe|vipprobe|stop' "usage 行列出 pathprobe/vipprobe"

# ---- stabilityd：助手 + 回退 + 状态机仍在 shell ----
has "$STAB_SRC" 'path_probe_go()' "stabilityd 新增 path_probe_go 助手"
has "$STAB_SRC" 'vip_probe_go()' "stabilityd 新增 vip_probe_go 助手"
has "$PG_SRC" '"$MODDIR/bin/ah-netd" pathprobe --ifaces "$IFACES"' "优先调 ah-netd pathprobe --ifaces"
has "$PG_SRC" '--health "${HEALTH_STATE:-unknown}"' "传 --health（当前 HEALTH_STATE）"
has "$PG_SRC" '--tun-ready "${P_TUN_READY:-0}"' "传 --tun-ready（当前 P_TUN_READY）"
has "$PG_SRC" 'pl="${1:-${FAILOPEN_LATCH:-1}}"' "path_probe_go 可用参数覆盖 latch（恢复确认时传 0）"
has "$PG_SRC" '--latch "$pl"' "传 --latch（默认当前 FAILOPEN_LATCH；空值按非 0→direct）"
has "$PG_SRC" 'timeout 10 "$MODDIR/bin/ah-netd" pathprobe' "pathprobe 外层 timeout 10 兜底"
has "$PG_SRC" '126|127) return 1' "pathprobe 不可执行（126/127）→ 回落"
has "$PG_SRC" "while IFS='=' read -r k v" "pathprobe 解析 4 行 KV（IFS='=' read）"
has "$PG_SRC" 'case "$cp" in' "pathprobe 校验 client_path 取值"
has "$PG_SRC" 'weak) [ "$ok" = 0 ]' "pathprobe 校验 weak ⇔ path_ok=0"
has "$PG_SRC" 'relay|direct|unknown) [ "$ok" = 1 ]' "pathprobe 校验成功/unknown ⇔ path_ok=1"
has "$PG_SRC" 'PATH_GO_OK=$ok' "pathprobe 助手只写 PATH_GO_* 临时结果"
lacks "$PG_SRC" 'PATH_FAILS' "path_probe_go 不碰 PATH_FAILS（状态机在 probe_path）"
lacks "$PG_SRC" 'PATH_TS' "path_probe_go 不碰 PATH_TS（状态机在 probe_path）"
lacks "$PG_SRC" 'nl_client_src' "Go 路径不再调 shell nl_client_src（源地址由 Go 取）"

has "$PP_SRC" 'path_probe_go' "probe_path 先走 Go 助手"
has "$PP_SRC" 'PATH_PROBE_GO:-1' "PATH_PROBE_GO 默认 1（=0 强制旧 shell）"
has "$PP_SRC" 'rules=$(ip -4 rule show' "旧 shell：ip -4 rule show 保留（回落路径）"
has "$PP_SRC" 'nl_client_src "$ifc"' "旧 shell：nl_client_src 保留（回落路径）"
has "$PP_SRC" 'ip route get 1.1.1.1 from "$src" iif "$ifc"' "旧 shell：ip route get 保留（回落路径）"
has "$PP_SRC" '20450:' "旧 shell：20450 匹配保留（回落路径）"
has "$PP_SRC" 'CLIENT_PATH=relay; PATH_WHY=' "旧 shell：relay 判定保留（回落路径）"
has "$PP_SRC" 'CLIENT_PATH=direct; PATH_WHY=' "旧 shell：direct 判定保留（回落路径）"
has "$PP_SRC" 'PATH_FAILS=0' "PATH_FAILS 清零仍在 shell"
has "$PP_SRC" 'PATH_FAILS=$((PATH_FAILS + 1))' "PATH_FAILS 递增仍在 shell"
has "$PP_SRC" 'no share iface' "IFACES 为空的 no share iface 早退仍在 shell"
has "$PP_SRC" 'PATH_OK=1; PATH_WHY=""; CLIENT_PATH=unknown; CLIENT_SRC=""' "probe_path 仍负责状态变量初始化"
lacks "$PP_SRC" 'grep -q' "probe_path 无 grep -q 管道"

has "$VG_SRC" '"$MODDIR/bin/ah-netd" vipprobe --conf "$CONF" --vip-state "$VIP_STATE"' "优先调 ah-netd vipprobe --conf/--vip-state"
has "$VG_SRC" 'timeout 10 "$MODDIR/bin/ah-netd" vipprobe' "vipprobe 外层 timeout 10 兜底"
has "$VG_SRC" '126|127) return 1' "vipprobe 不可执行（126/127）→ 回落"
has "$VG_SRC" "while IFS='=' read -r k v" "vipprobe 解析 3 行 KV（IFS='=' read）"
has "$VG_SRC" 'case "$why" in' "vipprobe 校验 vip_why 取值"
has "$VG_SRC" '"rule missing") [ "$ok" = 0 ]' "vipprobe 校验 rule missing ⇔ vip_ok=0"
has "$VG_SRC" 'VIP_GO_OK=$ok' "vipprobe 助手只写 VIP_GO_* 临时结果"
lacks "$VG_SRC" 'VIP_LAST_OK' "vip_probe_go 不碰 VIP_LAST_OK（状态机在 probe_vip）"
lacks "$VG_SRC" 'vip_degraded' "vip_probe_go 不发事件（事件在 probe_vip）"
lacks "$VG_SRC" 'event ' "vip_probe_go 不调用 event"
lacks "$VG_SRC" 'log ' "vip_probe_go 不调用 log"

has "$PV_SRC" 'vip_probe_go' "probe_vip 先走 Go 助手"
has "$PV_SRC" 'VIP_PROBE_GO:-1' "VIP_PROBE_GO 默认 1（=0 强制旧 shell）"
has "$PV_SRC" "sed -n 's/^VIP_FORWARD=//p'" "旧 shell：VIP_FORWARD 解析保留（回落路径）"
has "$PV_SRC" 'iptables -w 5 -t nat -S' "旧 shell：iptables -w 5 -t nat -S 保留（回落路径）"
has "$PV_SRC" 'vip_rule_present' "旧 shell：vip_rule_present 保留（回落路径）"
has "$PV_SRC" 'head -1 "$VIP_STATE"' "旧 shell：VIP_STATE 首行 target 保留（回落路径）"
has "$PV_SRC" 'ping -c 1 -W 1 "$target"' "旧 shell：ping 保留（回落路径）"
has "$PV_SRC" 'VIP_LAST_OK=$VIP_OK' "VIP_LAST_OK 更新仍在 shell"
has "$PV_SRC" 'event vip_degraded "rule missing"' "vip_degraded(rule missing) 事件仍在 shell"
has "$PV_SRC" 'event vip_ok "$VIP_TARGET"' "vip_ok 事件仍在 shell"
has "$PV_SRC" 'VIP_OK=1; VIP_TARGET=""' "disabled 清 VIP_OK/VIP_TARGET 仍在 shell"
lacks "$STAB_SRC" '| grep -q' "未新增提前退出 grep -q 管道（smoke 门禁）"

echo "== 2. fake ah-netd / fake ip / fake iptables / fake ping =="
cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  pathprobe)
    case "${FAKE_PATH_MODE:-relay}" in
      relay) printf 'path_ok=1\nclient_path=relay\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → sb0 (20450)\n'; exit 0 ;;
      weak) printf 'path_ok=0\nclient_path=weak\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → rmnet_data1 (期望 sb0/20450，实际 20450=0)\n'; exit 0 ;;
      direct) printf 'path_ok=1\nclient_path=direct\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)\n'; exit 0 ;;
      unknown) printf 'path_ok=1\nclient_path=unknown\nclient_src=\npath_why=no client src\n'; exit 0 ;;
      err) exit 1 ;;
      exec126) exit 126 ;;
      exec127) exit 127 ;;
      garbage) printf 'not-a-pathprobe-result\n'; exit 0 ;;
      badok) printf 'path_ok=2\nclient_path=relay\nclient_src=1.2.3.4\npath_why=x\n'; exit 0 ;;
      badcp) printf 'path_ok=1\nclient_path=bogus\nclient_src=1.2.3.4\npath_why=x\n'; exit 0 ;;
      weakok) printf 'path_ok=1\nclient_path=weak\nclient_src=1.2.3.4\npath_why=x\n'; exit 0 ;;
      relayok0) printf 'path_ok=0\nclient_path=relay\nclient_src=1.2.3.4\npath_why=x\n'; exit 0 ;;
      emptywhy) printf 'path_ok=1\nclient_path=relay\nclient_src=1.2.3.4\npath_why=\n'; exit 0 ;;
      missingwhy) printf 'path_ok=1\nclient_path=relay\nclient_src=1.2.3.4\n'; exit 0 ;;
      *) exit 1 ;;
    esac ;;
  vipprobe)
    case "${FAKE_VIP_MODE:-ok}" in
      ok) printf 'vip_ok=1\nvip_target=10.0.0.2\nvip_why=ok\n'; exit 0 ;;
      disabled) printf 'vip_ok=1\nvip_target=\nvip_why=disabled\n'; exit 0 ;;
      rulemissing) printf 'vip_ok=0\nvip_target=\nvip_why=rule missing\n'; exit 0 ;;
      pingfail) printf 'vip_ok=0\nvip_target=10.0.0.2\nvip_why=ping failed\n'; exit 0 ;;
      targetinvalid) printf 'vip_ok=0\nvip_target=bad!\nvip_why=target invalid\n'; exit 0 ;;
      emptytarget) printf 'vip_ok=0\nvip_target=\nvip_why=target invalid\n'; exit 0 ;;
      err) exit 1 ;;
      exec126) exit 126 ;;
      exec127) exit 127 ;;
      garbage) printf 'nope\n'; exit 0 ;;
      badok) printf 'vip_ok=2\nvip_target=10.0.0.2\nvip_why=ok\n'; exit 0 ;;
      badwhy) printf 'vip_ok=1\nvip_target=10.0.0.2\nvip_why=mystery\n'; exit 0 ;;
      badtarget) printf 'vip_ok=1\nvip_target=10.0.0.x\nvip_why=ok\n'; exit 0 ;;
      oktargetempty) printf 'vip_ok=1\nvip_target=\nvip_why=ok\n'; exit 0 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$WORK/mod/bin/ah-netd"

cat > "$WORK/bin/iptables" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$IPT_LOG"
cat "$NAT_FILE" 2>/dev/null
exit "${FAKE_IPT_RC:-0}"
EOF
cat > "$WORK/bin/ping" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$PING_LOG"
exit "${MOCK_PING_RC:-0}"
EOF
chmod +x "$WORK/bin/iptables" "$WORK/bin/ping"

export PATH="$WORK/bin:$PATH"
FAKE_LOG="$WORK/go.log"; IP_LOG="$WORK/ip.log"; SRC_LOG="$WORK/src.log"
IPT_LOG="$WORK/ipt.log"; PING_LOG="$WORK/ping.log"; NAT_FILE="$WORK/nat.rules"
export FAKE_LOG IP_LOG SRC_LOG IPT_LOG PING_LOG NAT_FILE
FAKE_PATH_MODE=relay; FAKE_VIP_MODE=ok; MOCK_PING_RC=0; FAKE_IPT_RC=0
export FAKE_PATH_MODE FAKE_VIP_MODE MOCK_PING_RC FAKE_IPT_RC

MODDIR="$WORK/mod"
CONF="$WORK/vip.conf"
VIP_STATE="$WORK/ah_vip.state"
HEALTH_STATE=up; P_TUN_READY=1; FAILOPEN_LATCH=0; IFACES=wlan2
PATH_PROBE_GO=1; VIP_PROBE_GO=1
export CONF VIP_STATE

# 从 stabilityd.sh 抠出纯函数（脚本会进主循环，不能直接 source）。
eval "$(fn "$STAB" path_probe_go)"
eval "$(fn "$STAB" probe_path)"
eval "$(fn "$STAB" vip_rule_present)"
eval "$(fn "$STAB" vip_probe_go)"
eval "$(fn "$STAB" probe_vip)"

# shell 侧依赖桩：旧路径用 ip / nl_client_src；VIP 旧路径用 PATH 里的 fake iptables/ping。
ip() {
  printf 'ip %s\n' "$*" >> "$IP_LOG"
  case "$*" in
    "-4 rule show") printf '%s\n' "${FAKE_RULES:-}" ;;
    *"route get"*) printf '%s\n' "${FAKE_ROUTE:-}" ;;
    "neigh show dev "*) printf '%s\n' "${FAKE_NEIGH:-}" ;;
    "-4 addr show") printf '%s\n' "${FAKE_ADDR:-}" ;;
  esac
  return 0
}
nl_client_src() {
  printf '%s\n' "${FAKE_SRC:-10.133.16.207}" >> "$SRC_LOG"
  printf '%s\n' "${FAKE_SRC:-10.133.16.207}"
}
log() { printf '%s\n' "$*" >> "$LOG"; }
event() { printf '%s|%s\n' "$1" "${2:-}" >> "$EVENTS"; }
LOG="$WORK/stabilityd.log"; EVENTS="$WORK/events.log"
: > "$LOG"; : > "$EVENTS"

go_calls() { wc -l < "$FAKE_LOG" 2>/dev/null | tr -d ' \n'; }
go_log() { cat "$FAKE_LOG" 2>/dev/null; }
ip_calls() { wc -l < "$IP_LOG" 2>/dev/null | tr -d ' \n'; }
src_calls() { wc -l < "$SRC_LOG" 2>/dev/null | tr -d ' \n'; }
ipt_calls() { wc -l < "$IPT_LOG" 2>/dev/null | tr -d ' \n'; }
ping_calls() { wc -l < "$PING_LOG" 2>/dev/null | tr -d ' \n'; }
reset_logs() { : > "$FAKE_LOG"; : > "$IP_LOG"; : > "$SRC_LOG"; : > "$IPT_LOG"; : > "$PING_LOG"; : > "$LOG"; : > "$EVENTS"; }

reset_path() {
  PATH_TS=0; PATH_OK=1; PATH_WHY=""; CLIENT_PATH=unknown; CLIENT_SRC=""; PATH_FAILS=0
  HEALTH_STATE=up; P_TUN_READY=1; FAILOPEN_LATCH=0; IFACES=wlan2
  FAILOPEN_RECOVERING=0
  FAKE_PATH_MODE=relay; FAKE_SRC=10.133.16.207
  FAKE_RULES="20450:	from all iif wlan2 lookup 2001 "
  FAKE_ROUTE="1.1.1.1 from 10.133.16.207 dev sb0 table 2001"
  PATH_PROBE_GO=1
  reset_logs
}

reset_vip() {
  VIP_TS=0; VIP_OK=1; VIP_TARGET=""; VIP_LAST_OK=1
  printf 'VIP_FORWARD=1\n' > "$CONF"
  printf 'wlan2|10.0.0.5|10.0.0.2\n' > "$VIP_STATE"
  printf '%s\n' '-P PREROUTING ACCEPT' \
    '-A PREROUTING -j AHCTL_VIP_PRE' \
    '-A AHCTL_VIP_PRE -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2' > "$NAT_FILE"
  FAKE_VIP_MODE=ok; MOCK_PING_RC=0; FAKE_IPT_RC=0; VIP_PROBE_GO=1
  reset_logs
}

echo "== 3. pathprobe：Go ok → shell 状态机 =="
reset_path
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_FAILS" "1|relay|10.133.16.207|0" "Go relay → PATH_OK=1/CLIENT_PATH=relay/CLIENT_SRC/FAILS=0"
t_eq "$PATH_WHY" "wlan2: 10.133.16.207 → sb0 (20450)" "Go relay 的 PATH_WHY 原样写入"
t_ne "$PATH_TS" "0" "PATH_TS 更新"
t_eq "$(go_calls)" "1" "Go pathprobe 被调用一次"
t_contains 'pathprobe --ifaces wlan2 --health up --tun-ready 1 --latch 0' "$(go_log)" "Go 调用参数与当前状态一致"
t_eq "$(ip_calls)|$(src_calls)" "0|0" "Go 成功时不再调 shell ip / nl_client_src"

reset_path; FAKE_PATH_MODE=direct; HEALTH_STATE=absent; P_TUN_READY=0; FAILOPEN_LATCH=1; IFACES="wlan2 usb0"
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_FAILS" "1|direct|10.133.16.207|0" "Go direct → PATH_OK=1/CLIENT_PATH=direct"
t_eq "$PATH_WHY" "wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)" "Go direct 的 PATH_WHY 原样写入"
t_contains 'pathprobe --ifaces wlan2 usb0 --health absent --tun-ready 0 --latch 1' "$(go_log)" "多 iface 与健康/latch 状态原样传给 Go"
t_eq "$(ip_calls)|$(src_calls)" "0|0" "Go direct 时也不调 shell ip / nl_client_src"

# fail-open 恢复确认期间：latch 仍为 1（DNS 仍走 223），但路径按 relay 期望探测，
# 防止 netctl 还没把 20450 装回就误判恢复。
reset_path; FAILOPEN_LATCH=1; FAILOPEN_RECOVERING=1
probe_path
t_contains 'pathprobe --ifaces wlan2 --health up --tun-ready 1 --latch 0' "$(go_log)" "FAILOPEN_RECOVERING=1 → 传给 pathprobe 的 latch=0（期望 relay）"
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "1|relay|0" "恢复确认按 relay 探测成功 → relay/PATH_OK=1"
reset_path; FAILOPEN_LATCH=1; FAILOPEN_RECOVERING=1; FAKE_PATH_MODE=weak
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "0|weak|1" "恢复确认期间路由未复原 → weak/PATH_FAILS 增加"

echo "== 4. pathprobe：Go weak/unknown 的状态机仍在 shell =="
reset_path; FAKE_PATH_MODE=weak; PATH_FAILS=0
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "0|weak|1" "Go weak → PATH_OK=0/CLIENT_PATH=weak/PATH_FAILS 0→1"
t_eq "$PATH_WHY" "wlan2: 10.133.16.207 → rmnet_data1 (期望 sb0/20450，实际 20450=0)" "Go weak 的 PATH_WHY 原样写入"
probe_path
t_eq "$PATH_FAILS" "2" "第 2 次 Go weak → PATH_FAILS=2（计数在 shell）"
FAKE_PATH_MODE=direct
probe_path
t_eq "$PATH_OK|$PATH_FAILS" "1|0" "Go direct → PATH_FAILS 清零（状态机在 shell）"
t_eq "$(ip_calls)|$(src_calls)" "0|0" "整个 weak/direct 序列未回落 shell ip"
t_eq "$(go_calls)" "3" "每次 probe_path 调一次 Go"

reset_path; FAKE_PATH_MODE=unknown; PATH_FAILS=3
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_WHY|$PATH_FAILS" "1|unknown||no client src|0" "Go unknown → PATH_OK=1/unknown/no client src/FAILS 清零"

echo "== 5. pathprobe：Go 失败/不可执行/坏输出 → 回落旧 shell 实现 =="
for _mode in err exec126 exec127 garbage badok badcp weakok relayok0 emptywhy missingwhy; do
  reset_path; FAKE_PATH_MODE=$_mode
  probe_path
  t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_FAILS" "1|relay|10.133.16.207|0" "FAKE_PATH_MODE=$_mode → 回落旧 shell：relay 判定一致"
  t_eq "$PATH_WHY" "wlan2: 10.133.16.207 → sb0 (20450)" "FAKE_PATH_MODE=$_mode：旧 shell why 一致"
  t_eq "$(go_calls)" "1" "FAKE_PATH_MODE=$_mode：先尝试了 Go"
  if [ "$(ip_calls)" -ge 2 ] && [ "$(src_calls)" = 1 ]; then
    t_ok "FAKE_PATH_MODE=$_mode：回落旧 shell 执行 ip -4 rule show + nl_client_src + ip route get"
  else
    t_bad "FAKE_PATH_MODE=$_mode：未按旧路径执行 ip/nl_client_src（ip=$(ip_calls) src=$(src_calls)）"
  fi
done

# 回落后的旧状态机：weak / direct 分支仍工作（不只是 relay）。
reset_path; FAKE_PATH_MODE=err
FAKE_RULES="20500:	from all iif wlan2 lookup rmnet_data1 "; FAKE_ROUTE="1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1"; PATH_FAILS=0
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "0|weak|1" "回落旧 shell：期望 relay 但缺 20450 → weak/PATH_FAILS=1"
reset_path; FAKE_PATH_MODE=err; HEALTH_STATE=absent; FAILOPEN_LATCH=1
FAKE_RULES="20500:	from all iif wlan2 lookup rmnet_data1 "; FAKE_ROUTE="1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1"
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_WHY" "1|direct|wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)" "回落旧 shell：期望 direct 且直连 → direct"

echo "== 6. pathprobe：PATH_PROBE_GO=0 / 无 ah-netd / IFACES 为空 / 默认值 =="
reset_path; PATH_PROBE_GO=0; FAKE_PATH_MODE=relay; HEALTH_STATE=absent; FAILOPEN_LATCH=1
FAKE_RULES="20500:	from all iif wlan2 lookup rmnet_data1 "; FAKE_ROUTE="1.1.1.1 from 10.133.16.207 dev rmnet_data1"
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_WHY" "1|direct|wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)" "PATH_PROBE_GO=0 → 走旧 shell 且结果正确"
t_eq "$(go_calls)" "0" "PATH_PROBE_GO=0：不调用 ah-netd"
t_eq "$(ip_calls)|$(src_calls)" "2|1" "PATH_PROBE_GO=0：旧 shell 调 ip×2 + nl_client_src"

# 旧 shell 回退路径也必须遵守恢复确认的 relay 期望。
reset_path; PATH_PROBE_GO=0; FAILOPEN_LATCH=1; FAILOPEN_RECOVERING=1
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "1|relay|0" "FAILOPEN_RECOVERING=1 + PATH_PROBE_GO=0：旧 shell 按 relay 期望并通过"
reset_path; PATH_PROBE_GO=0; FAILOPEN_LATCH=1; FAILOPEN_RECOVERING=1
FAKE_RULES="20500:	from all iif wlan2 lookup rmnet_data1 "; FAKE_ROUTE="1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1"
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "0|weak|1" "FAILOPEN_RECOVERING=1 + PATH_PROBE_GO=0：缺 20450 仍判 weak"

reset_path
mv "$MODDIR/bin/ah-netd" "$MODDIR/bin/ah-netd.off"
probe_path
mv "$MODDIR/bin/ah-netd.off" "$MODDIR/bin/ah-netd"
t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_WHY|$PATH_FAILS" "1|relay|10.133.16.207|wlan2: 10.133.16.207 → sb0 (20450)|0" "无 ah-netd（-x 失败）→ 回落旧 shell"
t_eq "$(go_calls)|$(ip_calls)|$(src_calls)" "0|2|1" "无 ah-netd：未调 Go，旧 shell 完整执行"

reset_path; IFACES=""; PATH_FAILS=2; PATH_WHY="stale"
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$CLIENT_SRC|$PATH_WHY|$PATH_FAILS" "1|unknown||no share iface|2" "IFACES 为空 → no share iface 早退且不改 PATH_FAILS（同旧逻辑）"
t_eq "$(go_calls)|$(ip_calls)|$(src_calls)" "0|0|0" "IFACES 为空：不调用 Go/ip/nl_client_src"

reset_path
unset PATH_PROBE_GO
probe_path
t_eq "$PATH_OK|$CLIENT_PATH|$PATH_FAILS" "1|relay|0" "PATH_PROBE_GO 默认 1 → 走 Go"
t_eq "$(go_calls)|$(ip_calls)" "1|0" "默认值下 Go 被调用、不调 shell ip"
PATH_PROBE_GO=1

echo "== 7. vipprobe：Go ok/recovery/ping failed/rule missing/target invalid =="
reset_vip
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1|10.0.0.2|1" "Go ok → VIP_OK=1/VIP_TARGET/VIP_LAST_OK=1"
t_ne "$VIP_TS" "0" "VIP_TS 更新"
t_eq "$(log)" "" "Go ok 且 LAST_OK=1 → 无日志"
t_eq "$(cat "$EVENTS" 2>/dev/null)" "" "Go ok 且 LAST_OK=1 → 无事件"
t_eq "$(go_calls)" "1" "Go vipprobe 被调用一次"
t_contains "vipprobe --conf $CONF --vip-state $VIP_STATE" "$(go_log)" "Go 调用参数含 --conf/--vip-state"
t_eq "$(ipt_calls)|$(ping_calls)" "0|0" "Go 成功时不再调 shell iptables/ping"

reset_vip; VIP_LAST_OK=0; VIP_TARGET=""
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1|10.0.0.2|1" "Go ok 且 LAST_OK=0 → 恢复，VIP_TARGET 更新"
t_contains "vip probe recovered (target 10.0.0.2)" "$(cat "$LOG")" "恢复日志仍在 shell"
t_contains "vip_ok|10.0.0.2" "$(cat "$EVENTS")" "恢复事件 vip_ok 仍在 shell"
t_eq "$(go_calls)|$(ipt_calls)|$(ping_calls)" "1|0|0" "恢复路径全走 Go"

reset_vip; FAKE_VIP_MODE=pingfail
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0|10.0.0.2|0" "Go ping failed → VIP_OK=0/VIP_TARGET/VIP_LAST_OK=0"
t_contains "vip probe failed (target 10.0.0.2)" "$(cat "$LOG")" "ping failed 日志仍在 shell"
t_contains "vip_degraded|target 10.0.0.2" "$(cat "$EVENTS")" "ping failed 发 vip_degraded(target ...) 事件"

reset_vip; FAKE_VIP_MODE=pingfail; VIP_LAST_OK=0
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0|10.0.0.2|0" "Go ping failed 且 LAST_OK=0：保持 down"
t_eq "$(cat "$EVENTS" 2>/dev/null)" "" "LAST_OK=0 时 ping failed 不重复发事件"

reset_vip; FAKE_VIP_MODE=rulemissing; VIP_TARGET="10.0.0.9"
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0|10.0.0.9|0" "Go rule missing → VIP_OK=0，VIP_TARGET 保持旧值（同旧逻辑）"
t_contains "VIP DNAT rule missing (comment ahctl-vip/ah-vip)" "$(cat "$LOG")" "rule missing 日志仍在 shell"
t_contains "vip_degraded|rule missing" "$(cat "$EVENTS")" "rule missing 发 vip_degraded 事件"

reset_vip; FAKE_VIP_MODE=rulemissing; VIP_LAST_OK=0
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0||0" "Go rule missing 且 LAST_OK=0：保持 down"
t_eq "$(cat "$EVENTS" 2>/dev/null)" "" "LAST_OK=0 时 rule missing 不重复发事件"

reset_vip; FAKE_VIP_MODE=disabled; VIP_LAST_OK=0; VIP_TARGET="10.0.0.9"
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1||0" "Go disabled → VIP_OK=1/VIP_TARGET 清空，不改 VIP_LAST_OK"
t_eq "$(log)|$(cat "$EVENTS" 2>/dev/null)" "|" "disabled 不记日志/事件"
t_eq "$(go_calls)|$(ipt_calls)|$(ping_calls)" "1|0|0" "disabled 仍由 Go 判定，不调 shell iptables/ping"

reset_vip; FAKE_VIP_MODE=emptytarget
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0||0" "Go target invalid（空 target）→ VIP_OK=0/VIP_TARGET 空"
t_contains "vip probe failed (target ?)" "$(cat "$LOG")" "空 target 的失败日志用 target ? 文案"
t_contains "vip_degraded|target ?" "$(cat "$EVENTS")" "空 target 的失败事件用 target ? 文案"

reset_vip; FAKE_VIP_MODE=targetinvalid; VIP_LAST_OK=0
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0|bad!|0" "Go target invalid（保留原样 target）→ VIP_OK=0/VIP_TARGET 原样"
t_eq "$(cat "$EVENTS" 2>/dev/null)" "" "LAST_OK=0 时 target invalid 不重复发事件"

echo "== 8. vipprobe：Go 失败/不可执行/坏输出 → 回落旧 shell 实现 =="
for _mode in err exec126 exec127 garbage badok badwhy badtarget oktargetempty; do
  reset_vip; FAKE_VIP_MODE=$_mode
  probe_vip
  t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1|10.0.0.2|1" "FAKE_VIP_MODE=$_mode → 回落旧 shell：nat 规则+target+ping 成功"
  t_eq "$(go_calls)" "1" "FAKE_VIP_MODE=$_mode：先尝试了 Go"
  t_eq "$(ipt_calls)|$(ping_calls)" "1|1" "FAKE_VIP_MODE=$_mode：旧 shell 执行 iptables + ping"
  t_contains "-w 5 -t nat -S" "$(cat "$IPT_LOG")" "FAKE_VIP_MODE=$_mode：iptables 参数 -w 5 -t nat -S"
  t_contains "-c 1 -W 1 10.0.0.2" "$(cat "$PING_LOG")" "FAKE_VIP_MODE=$_mode：ping 参数 -c 1 -W 1 <target>"
done

# 旧 shell 的 rule missing / ping fail / disabled 分支仍工作。
reset_vip; FAKE_VIP_MODE=err; printf '%s\n' '-P PREROUTING ACCEPT' > "$NAT_FILE"
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0||0" "回落旧 shell：无 ahctl-vip/ah-vip 注释 → VIP_OK=0（旧路径）"
t_contains "vip_degraded|rule missing" "$(cat "$EVENTS")" "回落旧 shell：rule missing 事件"
t_eq "$(ipt_calls)|$(ping_calls)" "1|0" "回落旧 shell rule missing：不 ping"

reset_vip; FAKE_VIP_MODE=err; MOCK_PING_RC=1
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0|10.0.0.2|0" "回落旧 shell：ping 失败 → VIP_OK=0/VIP_LAST_OK=0"
t_contains "vip_degraded|target 10.0.0.2" "$(cat "$EVENTS")" "回落旧 shell：ping 失败事件"

reset_vip; FAKE_VIP_MODE=err; printf 'VIP_FORWARD=0\n' > "$CONF"; rm -f "$VIP_STATE"
VIP_LAST_OK=0; VIP_TARGET="10.0.0.9"
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1||0" "回落旧 shell：未启用 → VIP_OK=1/VIP_TARGET 清空/不改 LAST_OK"
t_eq "$(ipt_calls)|$(ping_calls)" "0|0" "回落旧 shell 未启用：不调用 iptables/ping"

echo "== 9. vipprobe：VIP_PROBE_GO=0 / 无 ah-netd / 默认值 =="
reset_vip; VIP_PROBE_GO=0; FAKE_VIP_MODE=ok; printf '%s\n' '-P PREROUTING ACCEPT' > "$NAT_FILE"
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "0||0" "VIP_PROBE_GO=0 → 走旧 shell（空 nat 表 → rule missing；不采用 Go ok）"
t_eq "$(go_calls)" "0" "VIP_PROBE_GO=0：不调用 ah-netd"
t_eq "$(ipt_calls)|$(ping_calls)" "1|0" "VIP_PROBE_GO=0：旧 shell 调 iptables"

reset_vip
mv "$MODDIR/bin/ah-netd" "$MODDIR/bin/ah-netd.off"
probe_vip
mv "$MODDIR/bin/ah-netd.off" "$MODDIR/bin/ah-netd"
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1|10.0.0.2|1" "无 ah-netd（-x 失败）→ 回落旧 shell 成功"
t_eq "$(go_calls)|$(ipt_calls)|$(ping_calls)" "0|1|1" "无 ah-netd：未调 Go，旧 shell iptables+ping 各一次"

reset_vip
unset VIP_PROBE_GO
probe_vip
t_eq "$VIP_OK|$VIP_TARGET|$VIP_LAST_OK" "1|10.0.0.2|1" "VIP_PROBE_GO 默认 1 → 走 Go"
t_eq "$(go_calls)|$(ipt_calls)" "1|0" "默认值下 Go 被调用、不调 shell iptables"
VIP_PROBE_GO=1

t_summary
