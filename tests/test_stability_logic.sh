#!/system/bin/sh
# tests/test_stability_logic.sh —— stabilityd 里纯逻辑/请求处理的离线测试：
#   1) dns_answer_ok：DNS 探针要「答对」，不是「有响应」
#   2) probe_path：客户端视角路径分类（relay / direct / weak）
#   3) 5354 CPU 重启请求：cell_cpu_request(_take) 校验/消费/重启/事件 + cell_cpu_guard 协作
#   4) VIP 规则注释：新 ahctl-vip 与旧 ah-vip 都识别
#   5) probe_vpn 旧 shell 状态机（vpn_state_go 未 eval → Go 助手 command -v 守卫走 fallback）
#   6) 可选：AH_VPNSTATE_REAL_BIN=<host ah-netd> 时用真实 Go 二进制跑同一套 VPN 状态机用例
#   7) dns_probe_failed/dns_probe_succeeded 旧 shell 状态机（dns_state_go 未 eval → fallback）
#   8) 可选：AH_DNSSTATE_REAL_BIN=<host ah-netd> 时用真实 Go 二进制跑同一套 DNS 状态机用例
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_stab.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mock/ipt4" "$WORK/mock/ipt6" "$WORK/state"
trap 'rm -rf "$WORK"' EXIT INT TERM

export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export NL_RT_TABLES="$WORK/mock/rt_tables"
export PATH="$ROOT/tests/mockbin:$PATH"

# 从 stabilityd.sh 里抠出纯函数（脚本本身会进主循环，不能直接 source）
eval "$(sed -n '/^dns_answer_ok()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^probe_path()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^dns_cell_pid_alive()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^dns_cell_alive()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^cell_cpu_request_take()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^cell_cpu_request()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^cell_cpu_guard()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^vip_rule_present()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^probe_vip()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^probe_vpn()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
. "$ROOT/tools/netlib.sh"

# ---------- 1. dns_answer_ok ----------
DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"
if dns_answer_ok "1.0.0.1
1.1.1.1"; then t_ok "正确 A 记录（1.1.1.1/1.0.0.1）→ ok"; else t_bad "正确 A 记录应通过"; fi
if dns_answer_ok "1.1.1.1"; then t_ok "单个期望地址 → ok"; else t_bad "单个期望地址应通过"; fi
if dns_answer_ok "157.240.7.20"; then t_bad "被投毒地址（157.240.7.20，5354 对 google 的真实返回）不应通过"; else t_ok "被投毒地址 → fail"; fi
if dns_answer_ok ";; communications error to 192.168.1.1#5353: timed out"; then t_bad "dig 错误文本不应被当成解析结果"; else t_ok "dig 错误文本 → fail"; fi
if dns_answer_ok ""; then t_bad "空输出应 fail"; else t_ok "空输出 → fail"; fi
if dns_answer_ok "192.168.1.1"; then t_bad "私有地址不应算有效公网解析"; else t_ok "私有地址 → fail"; fi
if dns_answer_ok "8.8.8.8"; then t_bad "与期望不符的地址应 fail（答错）"; else t_ok "答案与期望不符 → fail（答错）"; fi
DNS_PROBE_EXPECT=""
if dns_answer_ok "8.8.8.8"; then t_ok "未设期望时任意公网 A → ok"; else t_bad "未设期望时任意公网 A 应通过"; fi
if dns_answer_ok "127.0.0.1"; then t_bad "未设期望时回环地址仍应 fail"; else t_ok "回环地址 → fail"; fi
DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"

# ---------- 2. probe_path ----------
seed() { # $1 = rules4 内容, $2 = route_2001 内容
  cat > "$WORK/mock/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
6: sb0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1340
7: rmnet_data1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
EOF
  cat > "$WORK/mock/addrs" <<'EOF'
inet 10.133.16.138/24 dev wlan2 scope global
inet 192.168.1.1/24 dev wlan2 scope global secondary
inet 10.151.194.187/29 dev rmnet_data1 scope global
inet 172.19.0.1/30 dev sb0 scope global
EOF
  cat > "$WORK/mock/neigh" <<'EOF'
10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE
EOF
  cat > "$WORK/mock/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
10.133.16.0/24 dev wlan2 proto kernel scope link src 10.133.16.138
192.168.1.0/24 dev wlan2 proto kernel scope link src 192.168.1.1
EOF
  printf '97 local_network\n1022 rmnet_data1\n' > "$WORK/mock/rt_tables"
  printf '%s\n' "$1" > "$WORK/mock/rules4"
  printf '%s\n' "$2" > "$WORK/mock/route_2001"
  NL_LOADED=0
}
run_probe() { # $1=HEALTH $2=TUN_READY $3=LATCH
  HEALTH_STATE="$1"; P_TUN_READY="$2"; FAILOPEN_LATCH="$3"
  IFACES=wlan2; PATH_TS=0; PATH_FAILS=0; PATH_OK=1; CLIENT_PATH=unknown; CLIENT_SRC=""; PATH_WHY=""
  nl_refresh
  probe_path
  printf '%s|%s|%s|%s' "$CLIENT_PATH" "$PATH_OK" "$PATH_FAILS" "$CLIENT_SRC"
}

# a) 期望 relay，20450 在，路由 dev sb0 → relay/ok
seed "20450:	from all iif wlan2 lookup 2001 " "0.0.0.0/1 dev sb0 scope link
128.0.0.0/1 dev sb0 scope link"
t_eq "$(run_probe up 1 0)" "relay|1|0|10.133.16.207" "路径：期望 relay + 20450 + dev sb0 → relay ok"

# b) 期望 relay，但 20450 不在（只走直连表）→ weak，path_fails++
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe up 1 0)" "weak|0|1|10.133.16.207" "路径：期望 relay 但 20450 缺失 → weak（fail_open 触发源）"

# c) 期望 direct（latch=1），20500 直连、无 20450 → direct/ok
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe up 1 1)" "direct|1|0|10.133.16.207" "路径：期望 direct + 20500 直连 → direct ok"

# d) 期望 direct，但 20450 还在 + 路由仍 sb0 → weak（该撤没撤）
seed "20450:	from all iif wlan2 lookup 2001
20500:	from all iif wlan2 lookup rmnet_data1 " "0.0.0.0/1 dev sb0 scope link"
t_eq "$(run_probe up 1 1)" "weak|0|1|10.133.16.207" "路径：期望 direct 但 20450 还在 → weak"

# e) fail-open 时 vpn=absent：direct 正常
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe absent 1 1)" "direct|1|0|10.133.16.207" "路径：VPN absent + fail-open → direct ok"

# ---------- 3. 5354 CPU 重启请求（cpuwatch → stabilityd）----------
CELL_ROOT="$WORK/cell"
mkdir -p "$CELL_ROOT/ah_net" "$CELL_ROOT/proc"
NETMON_DIR="$CELL_ROOT/ah_net"
CELLPID="$NETMON_DIR/dns-cell.pid"
CELLLOG="$NETMON_DIR/dns-cell.log"
CELLFIFO="$NETMON_DIR/dns-cell.fifo"
CELL_CPU_REQ="$NETMON_DIR/dns-cell.cpu-restart"
CELL_CPU_REQ_WORK="$NETMON_DIR/dns-cell.cpu-restart.take.$$"
CELL_PROC="$CELL_ROOT/proc"
CELLPORT=5354
ALIAS=192.168.1.1
DNS_FALLBACK=223.5.5.5
LOG="$CELL_ROOT/stabilityd.log"
EVENTS="$CELL_ROOT/events.log"
STOP_CALLS=0; START_CALLS=0; KILL_CALLS=0; START_RC=0; START_NEWPID=9999
CELL_TS=0; CELL_TICKS=0

log() { printf '%s\n' "$*" >> "$LOG"; }
event() { printf '%s|%s\n' "$1" "${2:-}" >> "$EVENTS"; }
stop_cell_dns() { STOP_CALLS=$((STOP_CALLS + 1)); rm -f "$CELLPID"; }
start_cell_dns() {
  START_CALLS=$((START_CALLS + 1))
  [ "$START_RC" = 0 ] || return "$START_RC"
  if [ -n "$START_NEWPID" ]; then
    printf '%s\n' "$START_NEWPID" > "$CELLPID"
    mkdir -p "$CELL_PROC/$START_NEWPID"
    printf '%s\n' "dnsmasq --no-daemon --port=$CELLPORT --listen-address=$ALIAS" > "$CELL_PROC/$START_NEWPID/cmdline"
  fi
  CELL_TS=0; CELL_TICKS=0
  return 0
}
kill_pid_force() { KILL_CALLS=$((KILL_CALLS + 1)); return 0; }

cell_proc() { # $1=pid $2=cmdline
  mkdir -p "$CELL_PROC/$1"
  printf '%s\n' "$2" > "$CELL_PROC/$1/cmdline"
}
cell_stat() { # $1=pid $2=utime $3=stime
  mkdir -p "$CELL_PROC/$1"
  printf '%s (dnsmasq) S 1 1 1 0 -1 4194560 0 0 0 0 %s %s 0 0 20 0 1 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' \
    "$1" "$2" "$3" > "$CELL_PROC/$1/stat"
}
cell_seed() { # $1=请求内容(可为空) $2=dns-cell.pid(可为空) [$3=cmdline]
  STOP_CALLS=0; START_CALLS=0; KILL_CALLS=0; START_RC=0; START_NEWPID=9999
  CELL_TS=0; CELL_TICKS=0
  rm -rf "$CELL_PROC" "$CELL_CPU_REQ" "$CELL_CPU_REQ_WORK" "$CELLPID"
  mkdir -p "$CELL_PROC"
  : > "$EVENTS"; : > "$LOG"
  [ -n "${1:-}" ] && printf '%s\n' "$1" > "$CELL_CPU_REQ"
  [ -n "${2:-}" ] && printf '%s\n' "$2" > "$CELLPID"
  cell_proc 1234 "${3:-dnsmasq --no-daemon --port=$CELLPORT --listen-address=$ALIAS}"
}

# a) 有效请求：pid == dns-cell.pid 且 cmdline 是 :5354 dnsmasq → stop/start 各一次
cell_seed 1234 1234
cell_cpu_request; RC=$?
t_zero "$RC" "5354 请求：有效请求 handler 返回 0"
t_eq "$STOP_CALLS|$START_CALLS" "1|1" "5354 请求：走 stop_cell_dns→start_cell_dns 重启"
t_eq "$(cat "$CELLPID" 2>/dev/null)" "9999" "5354 请求：重启后 pidfile 指向新实例 9999"
if [ ! -e "$CELL_CPU_REQ" ] && [ ! -e "$CELL_CPU_REQ_WORK" ]; then
  t_ok "5354 请求：请求文件已消费删除（无残留 take 文件）"
else
  t_bad "5354 请求：请求文件/临时文件未清理"
fi
t_contains "dns_cell_cpu_restart|pid=1234 port=5354" "$(cat "$EVENTS")" "5354 请求：事件 dns_cell_cpu_restart"
t_contains "dns_cell_restart|old_pid=1234 new_pid=9999 reason=cpu_watchdog" "$(cat "$EVENTS")" "5354 请求：事件 dns_cell_restart（old/new pid）"
t_contains "CPU restart requested for DNS fallback :5354 pid=1234" "$(cat "$LOG")" "5354 请求：日志记录收到请求"
t_contains "DNS fallback restarted after CPU request: old pid=1234 new pid=9999" "$(cat "$LOG")" "5354 请求：日志记录重启结果"
t_eq "$CELL_TS|$CELL_TICKS" "0|0" "5354 请求：重启后 guard 基线归零"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "1|1" "5354 请求：请求已消费，重复调用不再重启"

# b) 请求文件带空白/CRLF 仍能取出 pid
cell_seed 1234 1234
printf ' 1234 \r\n' > "$CELL_CPU_REQ"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "1|1" "5354 请求：带空白/CRLF 的 pid 仍能识别"

# c) stale：pid 与当前 dns-cell.pid 不符 → 忽略、移除、不重启
cell_seed 1234 7777
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "0|0" "5354 请求：pidfile 不符 → 不重启"
if [ ! -e "$CELL_CPU_REQ" ]; then t_ok "5354 请求：stale 请求也被移除"; else t_bad "5354 请求：stale 请求未移除"; fi
t_contains "dns_cell_cpu_restart_ignored|pid=1234 reason=pidfile_mismatch current=7777" "$(cat "$EVENTS")" "5354 请求：pidfile 不符发 ignored 事件"
t_contains "ignored stale 5354 CPU restart request: pid=1234" "$(cat "$LOG")" "5354 请求：pidfile 不符有明确日志"

# d) stale：pid 对但 cmdline 不是 :5354 dnsmasq（如 PID 复用/别的端口）→ 忽略
cell_seed 1234 1234 "dnsmasq --no-daemon --port=5353 --listen-address=$ALIAS"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "0|0" "5354 请求：cmdline 端口不符 → 不重启"
t_contains "dns_cell_cpu_restart_ignored|pid=1234 reason=cmdline_mismatch" "$(cat "$EVENTS")" "5354 请求：cmdline 不符发 ignored 事件"

# e) stale：pid 已不在（/proc 缺失）→ 忽略
cell_seed 1234 1234
rm -rf "$CELL_PROC/1234"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "0|0" "5354 请求：进程已不在 → 不重启"
t_contains "dns_cell_cpu_restart_ignored|pid=1234 reason=cmdline_mismatch" "$(cat "$EVENTS")" "5354 请求：进程已不在按 cmdline_mismatch 忽略"

# f) 非法/空请求 → 忽略
cell_seed 'not-a-pid' 1234
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "0|0" "5354 请求：非数字内容 → 不重启"
t_contains "dns_cell_cpu_restart_ignored|reason=bad_request value=not-a-pid" "$(cat "$EVENTS")" "5354 请求：非法内容发 bad_request 事件"
cell_seed '' 1234
: > "$CELL_CPU_REQ"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "0|0" "5354 请求：空文件 → 不重启"
t_contains "dns_cell_cpu_restart_ignored|reason=bad_request value=empty" "$(cat "$EVENTS")" "5354 请求：空请求发 bad_request 事件"

# g) 重启后没有新实例（如 alias down）→ 失败事件/日志，不伪装成成功
cell_seed 1234 1234
START_RC=0; START_NEWPID=""
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS" "1|1" "5354 请求：启动失败场景仍先 stop 再 start"
t_eq "$(cat "$CELLPID" 2>/dev/null)" "" "5354 请求：启动未产生新实例时 pidfile 为空"
t_contains "dns_cell_restart_failed|old_pid=1234 new_pid=none reason=cpu_watchdog" "$(cat "$EVENTS")" "5354 请求：无新实例发 dns_cell_restart_failed"
t_contains "DNS fallback CPU restart failed" "$(cat "$LOG")" "5354 请求：无新实例有失败日志"

# h) guard 协作：请求重启后 guard 基线已重置，同一轮不会对旧 pid/新 pid 再重启一次
cell_seed 1234 1234
cell_stat 1234 1000 0
CELL_TS=$(( $(date +%s) - 10 )); CELL_TICKS=100
cell_cpu_request
cell_stat 9999 1500 0
cell_cpu_guard
t_eq "$STOP_CALLS|$START_CALLS" "1|1" "guard 协作：请求重启重置基线后，同一轮 guard 不再重启"
t_eq "$CELL_TICKS" "1500" "guard 协作：guard 以新 pid 当前 ticks 重新建立基线"
t_ne "$CELL_TS" "0" "guard 协作：guard 重新记录基线时间"

# i) guard 先动作的竞态：guard 已重启旧 pid → 遗留请求按 stale 忽略，同样只重启一次
cell_seed 1234 1234
cell_stat 1234 1500 0
CELL_TS=$(( $(date +%s) - 10 )); CELL_TICKS=100
cell_cpu_guard
t_eq "$STOP_CALLS|$START_CALLS|$KILL_CALLS" "0|1|1" "guard 协作：spin 先触发 guard 重启一次（kill_pid_force→start_cell_dns）"
t_contains "dns_cell_spin|" "$(cat "$EVENTS")" "guard 协作：guard 路径仍发 dns_cell_spin"
cell_cpu_request
t_eq "$STOP_CALLS|$START_CALLS|$KILL_CALLS" "0|1|1" "guard 协作：guard 先重启后遗留请求被忽略，不二次重启"
t_contains "dns_cell_cpu_restart_ignored|pid=1234 reason=pidfile_mismatch current=9999" "$(cat "$EVENTS")" "guard 协作：guard 先重启的请求按 pidfile_mismatch 忽略"
if [ ! -e "$CELL_CPU_REQ" ]; then t_ok "guard 协作：遗留请求已移除"; else t_bad "guard 协作：遗留请求未移除"; fi

# ---------- 4. VIP 规则注释（新 ahctl-vip / 旧 ah-vip）----------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/ping" <<'EOF'
#!/bin/sh
exit "${MOCK_PING_RC:-0}"
EOF
chmod +x "$WORK/bin/ping"
PATH="$WORK/bin:$PATH"; export PATH
CONF="$WORK/vip.conf"
VIP_STATE="$WORK/ah_vip.state"
printf 'VIP_FORWARD=1\n' > "$CONF"
printf 'wlan2|10.0.0.5|10.0.0.2\n' > "$VIP_STATE"
vip_seed() { # [iptables -t nat -S 规则...]
  printf '%s\n' '-P PREROUTING ACCEPT' > "$MOCK_ROOT/ipt4/nat"
  [ $# -gt 0 ] && printf '%s\n' "$@" >> "$MOCK_ROOT/ipt4/nat"
  VIP_TS=0; VIP_OK=1; VIP_TARGET=""; VIP_LAST_OK=1
  : > "$EVENTS"
}
vip_seed '-A PREROUTING -i wlan2 -d 10.0.0.5/32 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2'
probe_vip
t_eq "$VIP_OK|$VIP_TARGET" "1|10.0.0.2" "VIP 探针：识别新注释 ahctl-vip → ok"
vip_seed '-A PREROUTING -i wlan2 -d 10.0.0.5/32 -m comment --comment ah-vip -j DNAT --to-destination 10.0.0.2'
probe_vip
t_eq "$VIP_OK|$VIP_TARGET" "1|10.0.0.2" "VIP 探针：过渡期仍识别旧注释 ah-vip → ok"
vip_seed '-A PREROUTING -j AHCTL_VIP_PRE' '-N AHCTL_VIP_PRE' \
  '-A AHCTL_VIP_PRE ! -s 10.0.0.2/32 -d 10.0.0.5/32 -i wlan2 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2'
probe_vip
t_eq "$VIP_OK|$VIP_TARGET" "1|10.0.0.2" "VIP 探针：netctl 形状（PREROUTING 只跳 AHCTL_VIP_PRE，注释在自定义链）→ ok"
vip_seed '-A PREROUTING -i wlan2 -d 10.0.0.5/32 -m comment --comment "ahctl-vip" -j DNAT --to-destination 10.0.0.2'
probe_vip
t_eq "$VIP_OK|$VIP_TARGET" "1|10.0.0.2" "VIP 探针：iptables -S 带引号的注释也能识别"
vip_seed
VIP_LAST_OK=1
probe_vip
t_eq "$VIP_OK|$VIP_LAST_OK" "0|0" "VIP 探针：两种注释都没有 → degraded"
t_contains "vip_degraded|rule missing" "$(cat "$EVENTS")" "VIP 探针：缺规则发 vip_degraded 事件"
vip_seed '-A PREROUTING -i wlan2 -d 10.0.0.5/32 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2'
VIP_LAST_OK=0
probe_vip
t_eq "$VIP_OK|$VIP_LAST_OK" "1|1" "VIP 探针：规则恢复后 ok"
t_contains "vip_ok|10.0.0.2" "$(cat "$EVENTS")" "VIP 探针：恢复发 vip_ok 事件"

# ---------- 5. probe_vpn 旧 shell 状态机（vpn_state_go 未 eval → fallback 路径）----------
# 真实 stabilityd 里 probe_vpn 在 HTTP 探测之后优先 Go `ah-netd vpnstate`；本文件只 eval probe_vpn，
# 不 eval vpn_state_go → probe_vpn 的 `command -v vpn_state_go` 守卫命中不到 → 走旧 shell 状态机
# （1.94 之前逐字节一致）。HTTP 探测用桩 vpn_probe_http_go 提供 ok/code/why（不依赖 curl）。
# Go 路径（同一套用例）见第 6 节可选真实 host binary，以及 tests/test_vpnstate.sh。
mkdir -p "$WORK/vpnmod/bin"
cat > "$WORK/vpnmod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$VPN_MOD_CALLS"
exit 0
EOF
chmod +x "$WORK/vpnmod/bin/ah-netd" 2>/dev/null || :
VPN_MOD_CALLS="$WORK/vpnmod.calls"; : > "$VPN_MOD_CALLS"; export VPN_MOD_CALLS
VPN_MOD_ALL="$WORK/vpnmod.all"; : > "$VPN_MOD_ALL"; export VPN_MOD_ALL
VPN_IP_LOG="$WORK/vpnip.log"; : > "$VPN_IP_LOG"
MODDIR="$WORK/vpnmod"
VIF=tun0; SB_PATH_CHECK=1; SB_PATH_PROBE=1; SB_UID=0
SB_PATH_PROBE_FAILS=2; EDGE_OKS=2
FAKE_IFACE_UP=1; IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
FAKE_HTTP_OK=1; FAKE_HTTP_CODE=204; FAKE_HTTP_WHY=" generate_204=204"
VPN_HTTP_CALLS=0
nl_iface_up() { [ "${FAKE_IFACE_UP:-1}" = "1" ]; }
ip() { printf '%s\n' "$*" >> "$VPN_IP_LOG"; printf '%s\n' "$IP_ROUTE_OUT"; }
vpn_probe_http_go() { # 桩：返回 FAKE_HTTP_*；不调 curl/ah-netd
  VPN_HTTP_CALLS=$((VPN_HTTP_CALLS + 1))
  VPN_HTTP_OK=$FAKE_HTTP_OK; VPN_HTTP_CODE=$FAKE_HTTP_CODE; VPN_HTTP_WHY=$FAKE_HTTP_WHY
  return 0
}
vpn_seed() { # $1=HEALTH_STATE $2=FAILS $3=OKS
  HEALTH_STATE="$1"; FAILS="$2"; OKS="$3"
  HEALTH_CODE=""; HEALTH_WHY=""; HEALTH_TS=0; PROBE_TS=0
  VIF=tun0; SB_PATH_CHECK=1; SB_PATH_PROBE=1; SB_UID=0
  SB_PATH_PROBE_FAILS=2; EDGE_OKS=2
  FAKE_IFACE_UP=1; FAKE_HTTP_OK=1; FAKE_HTTP_CODE=204; FAKE_HTTP_WHY=" generate_204=204"
  IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
  VPN_PROBE_GO=1; VPN_STATE_GO=1
  VPN_HTTP_CALLS=0; : > "$VPN_MOD_CALLS"; : > "$VPN_IP_LOG"
}
vpn_http_ok() { FAKE_HTTP_OK=1; FAKE_HTTP_CODE=204; FAKE_HTTP_WHY=" generate_204=204"; }
vpn_http_fail() { FAKE_HTTP_OK=0; FAKE_HTTP_CODE=000; FAKE_HTTP_WHY=" generate_204=000 ipinfo.io=000"; }

vpn_state_cases() { # $1=标签前缀；旧 shell fallback 与真实 Go 状态机共用同一套断言
  _p=$1
  vpn_seed unknown 0 0; vpn_http_ok; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "$_p：unknown + ok → up（code/why/FAILS/OKS 同旧行为）"
  t_ne "$HEALTH_TS" "0" "$_p：HEALTH_TS 由 shell 更新"
  t_ne "$PROBE_TS" "0" "$_p：PROBE_TS 由 shell 更新"

  vpn_seed unknown 0 0; vpn_http_fail; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "unknown|000| generate_204=000 ipinfo.io=000|1|0" "$_p：unknown + 第 1 次失败 → 保持 unknown（未达阈值）"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "$_p：unknown + 第 2 次失败 → down"

  vpn_seed up 0 0; vpn_http_fail; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|1|0" "$_p：up + 第 1 次失败 → 仍 up（FAILS=1）"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "$_p：up + 第 2 次失败 → down"

  vpn_seed up 3 1; vpn_http_ok; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "$_p：up + ok 清 FAILS=3/OKS=1"

  vpn_seed down 0 0; vpn_http_ok; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "$_p：down 后第 1 次成功 → OKS=1、仍 down"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|2" "$_p：down 后第 2 次成功（EDGE_OKS=2）→ up、OKS=2"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "$_p：up 后成功 → OKS=0"

  vpn_seed down 0 0; vpn_http_ok; EDGE_OKS=3; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "$_p：EDGE_OKS=3 第 1 次成功仍 down"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|2" "$_p：EDGE_OKS=3 第 2 次成功仍 down"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|3" "$_p：EDGE_OKS=3 第 3 次成功 → up"

  vpn_seed up 0 0; vpn_http_fail; SB_PATH_PROBE_FAILS=1; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|1|0" "$_p：SB_PATH_PROBE_FAILS=1 首次失败即 down"

  vpn_seed absent 0 0; vpn_http_fail; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "absent|1|0" "$_p：absent + 第 1 次失败 → 保持 absent（未达阈值）"
  probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|2|0" "$_p：absent + 第 2 次失败 → down"
  vpn_seed absent 1 1; vpn_http_ok; probe_vpn
  t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "$_p：absent + ok → up/FAILS=0/OKS=0"

  # absent / route-only 早退（不进入状态机；不调用 HTTP 桩）
  vpn_seed up 3 1; FAKE_IFACE_UP=0; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||no tun0|3|1" "$_p：VIF link down → absent（保留 FAILS/OKS）"
  t_eq "$VPN_HTTP_CALLS" "0" "$_p：VIF link down 不调用 HTTP 探测"
  vpn_seed up 3 1; VIF=""; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||no vpn|3|1" "$_p：VIF 为空 → absent/no vpn（保留 FAILS/OKS）"
  vpn_seed up 3 1; SB_UID=1017; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||uid 1017 not via tun0|0|0" "$_p：路由不经 VIF → absent + FAILS/OKS=0"
  t_contains 'route get 1.1.1.1 uid 1017' "$(cat "$VPN_IP_LOG")" "$_p：路由检查用 SB_UID=1017"
  t_eq "$VPN_HTTP_CALLS" "0" "$_p：路由不对不调用 HTTP 探测"
  vpn_seed up 0 0; SB_UID=1017; IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE" "up|204" "$_p：uid 1017 路由 dev tun0 → 继续探测 → up"
  vpn_seed up 0 0; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; SB_PATH_CHECK=0; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY" "up|204| generate_204=204" "$_p：SB_PATH_CHECK=0 跳过路由检查 → 继续探测"
  vpn_seed up 2 1; SB_PATH_PROBE=0; probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up||route-only|0|0" "$_p：SB_PATH_PROBE=0 → route-only（FAILS/OKS=0）"
  t_eq "$VPN_HTTP_CALLS" "0" "$_p：route-only 不调用 HTTP 探测"
}

t_eq "$(command -v vpn_state_go 2>/dev/null)" "" "旧 shell fallback：vpn_state_go 未定义（command -v 守卫命中不到）"
vpn_state_cases "旧 shell fallback"
t_eq "$(wc -l < "$VPN_MOD_CALLS" | tr -d ' ')" "0" "旧 shell fallback：vpn_state_go 未 eval → 不调用 ah-netd 状态机"
t_eq "$(wc -l < "$VPN_MOD_ALL" | tr -d ' ')" "0" "旧 shell fallback：累计调用日志也为空"

# ---------- 6. 可选：真实 host ah-netd 的 Go vpnstate 路径（与第 5 节同一套用例对齐）----------
# 用法（WSL/dash 或本机 Git sh；先在仓库外构建 host 二进制）：
#   AH_VPNSTATE_REAL_BIN=/path/to/ah-netd-linux sh tests/test_stability_logic.sh
# 默认不设置 → 只跑第 5 节旧 shell fallback（设备/CI 不依赖 Go）。
if [ -n "${AH_VPNSTATE_REAL_BIN:-}" ] && [ -x "${AH_VPNSTATE_REAL_BIN:-}" ]; then
  # Windows/MSYS：默认 PATH 的 timeout.exe 不接受 GNU 语法；把 Git 的 GNU timeout 提到前面。
  if ! timeout 1 true >/dev/null 2>&1; then
    for _t in "/c/Program Files/Git/usr/bin/timeout" "/usr/bin/timeout"; do
      if [ -x "$_t" ]; then
        mkdir -p "$WORK/gintools"
        ln -s "$_t" "$WORK/gintools/timeout" 2>/dev/null || cp "$_t" "$WORK/gintools/timeout" 2>/dev/null
        if [ -x "$WORK/gintools/timeout" ]; then PATH="$WORK/gintools:$PATH"; export PATH; fi
        break
      fi
    done
  fi
  if timeout 1 true >/dev/null 2>&1; then
    mkdir -p "$WORK/vpnmod_go/bin"
    cp "$AH_VPNSTATE_REAL_BIN" "$WORK/vpnmod_go/bin/ah-netd.real" 2>/dev/null
    chmod +x "$WORK/vpnmod_go/bin/ah-netd.real" 2>/dev/null || :
    cat > "$WORK/vpnmod_go/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$VPN_MOD_ALL"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
    chmod +x "$WORK/vpnmod_go/bin/ah-netd" 2>/dev/null || :
    # 同一套用例，但 eval vpn_state_go → probe_vpn 走真实 Go 状态机。
    eval "$(sed -n '/^vpn_state_go()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
    MODDIR="$WORK/vpnmod_go"
    : > "$VPN_MOD_ALL"
    vpn_state_cases "Go vpnstate（真实 host binary）"
    _go_calls=$(wc -l < "$VPN_MOD_ALL" | tr -d ' ')
    t_eq "$_go_calls" "18" "Go 路径：vpnstate 调用次数 = 进入状态机的 probe_vpn 次数（18）"
    t_eq "$(sed -n '1p' "$VPN_MOD_ALL")" "vpnstate --state unknown --fails 0 --oks 0 --ok 1 --edge-oks 2 --fail-threshold 2" "Go 路径：首调用参数（unknown/0/0/ok=1/默认阈值）"
    t_eq "$(sed -n '10p' "$VPN_MOD_ALL")" "vpnstate --state down --fails 0 --oks 0 --ok 1 --edge-oks 3 --fail-threshold 2" "Go 路径：EDGE_OKS=3 用例参数（第 10 次调用）"
  else
    t_ok "跳过 Go vpnstate 对齐（宿主机无 GNU timeout；可用 WSL/dash 跑）"
  fi
fi

# ---------- 7. DNS 探针旧 shell 状态机（dns_state_go 未 eval → fallback 路径）----------
# 真实 stabilityd 在 dns_probe_failed/dns_probe_succeeded 里优先 Go `ah-netd dnsstate`；本文件只 eval
# 这两个函数与 dns_restart_claim，不 eval dns_state_go → command -v 守卫命中不到 → 走旧 shell 逻辑
#（与 DNS_STATE_GO=0 / 坏输出同一 fallback 路径）。Go 路径见第 8 节可选真实 host binary 与 tests/test_dnsstate.sh。
mkdir -p "$WORK/dnsmod/bin" "$WORK/dnsnet"
cat > "$WORK/dnsmod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$DNS_MOD_CALLS"
exit 0
EOF
chmod +x "$WORK/dnsmod/bin/ah-netd" 2>/dev/null || :
DNS_MOD_CALLS="$WORK/dnsmod.calls"; : > "$DNS_MOD_CALLS"; export DNS_MOD_CALLS
DNS_MOD_ALL="$WORK/dnsmod.all"; : > "$DNS_MOD_ALL"; export DNS_MOD_ALL
MODDIR="$WORK/dnsmod"
NETMON_DIR="$WORK/dnsnet"
DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"
DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"
DNS_RESTART_CLAIM_WINDOW=3
DNS_PROBE_NAME=one.one.one.one
ALIAS=192.168.1.1
DNS_FALLBACK=223.5.5.5
DNS_RESTART_GRACE=5
DNS_STATE_GO=1
LOG="$WORK/dns_stab.log"
EVENTS="$WORK/dns_stab.events"
: > "$LOG"; : > "$EVENTS"

eval "$(sed -n '/^dns_restart_claim()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^dns_probe_failed()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^dns_probe_succeeded()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
DNS_FAKE_STOPPED=0
DNS_CTX_CALLS=0
dns5353_stopped() { [ "${DNS_FAKE_STOPPED:-0}" = 1 ]; }
dns_probe_fail_context() { DNS_CTX_CALLS=$((DNS_CTX_CALLS + 1)); printf 'dns_probe_fail_context|stub\n' >> "$EVENTS"; }
dns_ev_names() { sed 's/|.*//' "$EVENTS" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 }'; }
dns_ev_count() { grep -c "^$1|" "$EVENTS" 2>/dev/null; }
dns_seed() { # $1=state $2=fails $3=oks $4=hint $5=last_restart $6=last_ok_log
  DNS_PROBE_STATE="$1"; DNS_PROBE_FAILS="$2"; DNS_PROBE_OKS="$3"; DNS_PROBE_HINT="$4"
  LAST_DNS_RESTART="$5"; LAST_DNS_OK_LOG="$6"
  DNS_RESTART_PENDING=0; DNS_GRACE_UNTIL=0; DNS_ANSWER="1.1.1.1 1.0.0.1"
  DNS_RESTART_AFTER=2; DNS_HINT_AFTER=1; DNS_RESTART_COOLDOWN=30
  DNS_FALLBACK_AFTER=3; DNS_FALLBACK_TTL=120; DNS_RESTART_GRACE=5; DNS_RESTART_CLAIM_WINDOW=3
  DNS_FALLBACK=223.5.5.5; DNS_STATE_GO=1
  DNS_FAKE_STOPPED=0; DNS_CTX_CALLS=0
  : > "$LOG"; : > "$EVENTS"; : > "$DNS_MOD_CALLS"
  rm -f "$NETMON_DIR"/dns.force_fb "$NETMON_DIR"/dns.force_fb.* "$NETMON_DIR"/dns.watch_restart "$NETMON_DIR"/dns.restart_req
  printf '7777\n' > "$NETMON_DIR/dns.pid"
}

dns_state_cases() { # $1=标签前缀；旧 shell fallback 与真实 Go 状态机共用同一套断言
  _p=$1
  # 1) 首败：fail/1/hint=1 + fail→context→fallback 事件；不重启、不写 force_fb
  dns_seed unknown 0 0 0 0 0
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|0|1|0|0" "$_p：首败 fail/1/hint=1/不重启"
  t_eq "$(dns_ev_names)|$DNS_CTX_CALLS" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback|1" "$_p：首败事件顺序 + context"
  t_eq "$(test -e "$DNS_RESTART_REQ" && echo yes || echo no)|$(test -e "$DNS_FORCE_FB" && echo yes || echo no)" "no|no" "$_p：首败不写 claim/force_fb"
  t_contains "dns_hint=1 (diagnostic only" "$(cat "$LOG")" "$_p：hint 日志文案保留"

  # 2) 第二败：2-strike + 冷却 → claim + pending + 事件
  dns_seed fail 1 0 1 0 0
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1002" "$_p：fail2 过冷却 → pending + LAST=now"
  t_eq "$(dns_ev_names)|$(cat "$DNS_RESTART_REQ" 2>/dev/null)" "dns_probe_restart|1002" "$_p：fail2 事件 + claim=1002"
  t_eq "$(dns_ev_count dns_probe_fail)|$DNS_CTX_CALLS" "0|0" "$_p：非首败不发 fail/context"
  t_contains "restart netmon dnsmasq (owner: netmon)" "$(cat "$LOG")" "$_p：普通重启日志保留"

  # 3) 第三败：重启 + force_fb(now+TTL) + 事件顺序
  dns_seed fail 2 0 1 1002 0
  dns_probe_failed 1032
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$DNS_FORCE_FB" 2>/dev/null)" "3|1|1032|1152" "$_p：fail3 → pending + force_fb=1152"
  t_eq "$(dns_ev_names)|$(grep '^dns_upstream_fallback|' "$EVENTS")" "dns_probe_restart, dns_upstream_fallback|dns_upstream_fallback|ttl=120" "$_p：restart→upstream_fallback + detail 未改"
  t_contains "upstream failover to 223.5.5.5 for 120s; restart 5353 (owner: netmon)" "$(cat "$LOG")" "$_p：failover 日志保留"

  # 4) 冷却内 + force_fb 未过期：不重启、不重写、不 claim
  dns_seed fail 2 0 1 990 0
  printf '2000\n' > "$DNS_FORCE_FB"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$DNS_FORCE_FB" 2>/dev/null)" "3|0|990|2000" "$_p：冷却内 + ff 未过期 → 不动"
  t_eq "$(dns_ev_names)|$(test -e "$DNS_RESTART_REQ" && echo yes || echo no)" "|no" "$_p：冷却内 + ff 未过期 → 无事件/不 claim"

  # 5) 冷却内 + force_fb 过期：仅 force_fb（claim + pending + upstream_fallback，无 restart 事件）
  dns_seed fail 2 0 1 990 0
  printf '900\n' > "$DNS_FORCE_FB"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$DNS_FORCE_FB" 2>/dev/null)" "3|1|1000|1120" "$_p：冷却内 + ff 过期 → 仅 force_fb"
  t_eq "$(dns_ev_names)|$(cat "$DNS_RESTART_REQ" 2>/dev/null)" "dns_upstream_fallback|1000" "$_p：仅 force_fb 事件 + claim"

  # 6) T 冻结：绕过冷却立即重启，首败事件齐全，不写 force_fb
  dns_seed ok 0 0 0 999999 0
  DNS_FAKE_STOPPED=1
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|1|1|1000" "$_p：T 首败 → 立即 pending（冷却绕过）"
  t_eq "$(dns_ev_names)|$(test -e "$DNS_FORCE_FB" && echo yes || echo no)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback, dns_probe_restart|no" "$_p：T 首败事件顺序 + 不写 ff"
  t_contains "process stopped/T) → immediate restart (cooldown bypass; owner: netmon)" "$(cat "$LOG")" "$_p：T 立即日志"

  # 7) T + fails>=fallback：仍不写 force_fb、不发 upstream_fallback
  dns_seed fail 2 0 1 999999 0
  DNS_FAKE_STOPPED=1
  printf '900\n' > "$DNS_FORCE_FB"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$DNS_FORCE_FB" 2>/dev/null)" "3|1|1000|900" "$_p：T+fails3 → 立即重启且不重写 ff"
  t_eq "$(dns_ev_names)|$(dns_ev_count dns_upstream_fallback)" "dns_probe_restart|0" "$_p：T+fails3 仅 restart 事件"

  # 8) grace：不计数、不改状态、无事件（含 T 也不生效）
  dns_seed ok 2 5 1 900 0
  DNS_GRACE_UNTIL=1001
  DNS_FAKE_STOPPED=1
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "ok|2|5|1|0|900" "$_p：grace 内全状态不变"
  t_eq "$(dns_ev_names)|$DNS_CTX_CALLS" "|0" "$_p：grace 无事件/无 context"
  t_contains "post-restart grace (5s) → retry next loop, not counted (pid 7777)" "$(cat "$LOG")" "$_p：grace 日志"

  # 9) 看门狗标记 <4s：忽略
  dns_seed ok 0 0 0 0 0
  printf '997\n' > "$DNS_WATCH_RESTART"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "ok|0|0|0" "$_p：watch now-3<4 → 忽略"
  t_eq "$(dns_ev_names)|$DNS_CTX_CALLS" "|0" "$_p：watch 忽略无事件/无 context"
  t_contains "watchdog restart in progress (dns.watch_restart) → ignore" "$(cat "$LOG")" "$_p：watch 忽略日志"

  # 10) 看门狗边界 now-4==4：开始计数
  dns_seed unknown 0 0 0 0 0
  printf '996\n' > "$DNS_WATCH_RESTART"
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "fail|1|1|0" "$_p：watch 边界 4s → 正常首败"
  t_eq "$(dns_ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback" "$_p：watch 边界事件"

  # 11) claim skip duplicate：状态/计数/hint 已生效，但不排重启
  dns_seed fail 1 0 1 0 0
  printf '1001\n' > "$DNS_RESTART_REQ"
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|2|1|0|0" "$_p：claim 跳过 → 不重启/LAST 不变"
  t_eq "$(dns_ev_names)|$(cat "$DNS_RESTART_REQ" 2>/dev/null)" "|1001" "$_p：claim 跳过无事件/保留占位"
  t_contains "skip duplicate" "$(cat "$LOG")" "$_p：claim 跳过日志"

  # 12) 成功：重置 + dns_probe_ok + 60s 日志；OKS/LAST 不动
  dns_seed fail 2 4 1 900 900
  dns_probe_succeeded 960
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_OKS|$DNS_PROBE_HINT|$LAST_DNS_RESTART|$LAST_DNS_OK_LOG" "ok|0|4|0|900|960" "$_p：成功重置；OKS/LAST 保持；oklog 更新"
  t_eq "$(dns_ev_names)|$(grep '^dns_probe_ok|' "$EVENTS")" "dns_probe_ok|dns_probe_ok|1.1.1.1 1.0.0.1" "$_p：dns_probe_ok + detail"
  t_contains "after 2 fails, hint=1, pid=7777" "$(cat "$LOG")" "$_p：恢复日志用旧 fails/hint/pid"
  t_contains "DNS probe ok (5353 answered one.one.one.one → 1.1.1.1 1.0.0.1)" "$(cat "$LOG")" "$_p：60s 周期日志"

  # 13) 干净成功：不发事件、不更新 LAST_DNS_OK_LOG
  dns_seed ok 0 3 0 0 950
  dns_probe_succeeded 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_PROBE_OKS|$LAST_DNS_OK_LOG" "ok|0|0|3|950" "$_p：干净成功（diff50<60）不更新 oklog/保持 OKS"
  t_eq "$(dns_ev_names)|$(grep -c 'DNS probe ok (5353' "$LOG")" "|0" "$_p：干净成功无事件/无周期日志"

  # 14) hint_after=2：首败不 hint，第二败才 hint 且 2-strike 重启
  dns_seed unknown 0 0 0 0 0
  DNS_HINT_AFTER=2
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "1|0|0" "$_p：hint_after=2 首败不 hint/不重启"
  t_eq "$(dns_ev_names)" "dns_probe_fail, dns_probe_fail_context" "$_p：hint_after=2 首败无 fallback 事件"
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1|1002" "$_p：hint_after=2 第二败 hint+restart"
  t_eq "$(dns_ev_names)" "dns_probe_fail, dns_probe_fail_context, dns_probe_fallback, dns_probe_restart" "$_p：hint_after=2 第二败 fallback→restart"

  # 15) restart_after=3：前两败不重启，第三败重启且 force_fb=now+120
  dns_seed unknown 0 0 0 0 0
  DNS_RESTART_AFTER=3
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING" "1|0" "$_p：restart_after=3 首败不重启"
  dns_probe_failed 1001
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING" "2|0" "$_p：restart_after=3 第二败不重启"
  t_eq "$(test -e "$DNS_RESTART_REQ" && echo yes || echo no)" "no" "$_p：restart_after=3 第二败不 claim"
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART|$(cat "$DNS_FORCE_FB" 2>/dev/null)" "3|1|1002|1122" "$_p：restart_after=3 第三败重启 + ff"

  # 16) fallback_after=2：第二败即 force_fb
  dns_seed fail 1 0 1 0 0
  DNS_FALLBACK_AFTER=2
  dns_probe_failed 1002
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$(cat "$DNS_FORCE_FB" 2>/dev/null)|$(dns_ev_names)" "2|1|1122|dns_probe_restart, dns_upstream_fallback" "$_p：fallback_after=2 第二败 ff"

  # 17) TTL=60：force_fb=now+60，事件 detail ttl=60
  dns_seed fail 2 0 1 900 0
  DNS_FALLBACK_TTL=60
  dns_probe_failed 1000
  t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null)|$(grep '^dns_upstream_fallback|' "$EVENTS")" "1060|dns_upstream_fallback|ttl=60" "$_p：TTL=60 force_fb/事件"
  t_contains "for 60s; restart 5353 (owner: netmon)" "$(cat "$LOG")" "$_p：TTL=60 日志"

  # 18) 冷却边界 29s：不重启；19) 30s：重启
  dns_seed fail 1 0 1 971 0
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|0|971" "$_p：cool=30 diff=29 不重启"
  dns_seed fail 1 0 1 970 0
  dns_probe_failed 1000
  t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1000" "$_p：cool=30 diff=30 重启"

  # 20) fails=0 但旧 hint=1：成功仍发 dns_probe_ok 并清 hint
  dns_seed ok 0 1 1 0 1000
  dns_probe_succeeded 1000
  t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$(dns_ev_names)" "ok|0|0|dns_probe_ok" "$_p：fails=0/hint=1 → 仍发 dp_ok"
  t_contains "after 0 fails, hint=1, pid=7777" "$(cat "$LOG")" "$_p：hint=1 恢复日志"
}

t_eq "$(command -v dns_state_go 2>/dev/null)" "" "旧 shell fallback：dns_state_go 未定义（command -v 守卫命中不到）"
dns_state_cases "旧 shell fallback"
t_eq "$(wc -l < "$DNS_MOD_CALLS" | tr -d ' ')|$(wc -l < "$DNS_MOD_ALL" | tr -d ' ')" "0|0" "旧 shell fallback：dns_state_go 未 eval → 不调用 ah-netd 状态机"

# ---------- 8. 可选：真实 host ah-netd 的 Go dnsstate 路径（与第 7 节同一套用例对齐）----------
# 用法（WSL/dash 或本机 Git sh；先在仓库外构建 host 二进制）：
#   AH_DNSSTATE_REAL_BIN=/path/to/ah-netd-linux sh tests/test_stability_logic.sh
# 默认不设置 → 只跑第 7 节旧 shell fallback（设备/CI 不依赖 Go）。
if [ -n "${AH_DNSSTATE_REAL_BIN:-}" ] && [ -x "${AH_DNSSTATE_REAL_BIN:-}" ]; then
  if ! timeout 1 true >/dev/null 2>&1; then
    for _t in "/c/Program Files/Git/usr/bin/timeout" "/usr/bin/timeout"; do
      if [ -x "$_t" ]; then
        mkdir -p "$WORK/gintools"
        ln -s "$_t" "$WORK/gintools/timeout" 2>/dev/null || cp "$_t" "$WORK/gintools/timeout" 2>/dev/null
        if [ -x "$WORK/gintools/timeout" ]; then PATH="$WORK/gintools:$PATH"; export PATH; fi
        break
      fi
    done
  fi
  if timeout 1 true >/dev/null 2>&1; then
    mkdir -p "$WORK/dnsmod_go/bin"
    cp "$AH_DNSSTATE_REAL_BIN" "$WORK/dnsmod_go/bin/ah-netd.real" 2>/dev/null
    chmod +x "$WORK/dnsmod_go/bin/ah-netd.real" 2>/dev/null || :
    cat > "$WORK/dnsmod_go/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$DNS_MOD_CALLS"
printf '%s\n' "$*" >> "$DNS_MOD_ALL"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
    chmod +x "$WORK/dnsmod_go/bin/ah-netd" 2>/dev/null || :
    eval "$(sed -n '/^dns_state_go()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
    MODDIR="$WORK/dnsmod_go"
    : > "$DNS_MOD_ALL"
    dns_state_cases "Go dnsstate（真实 host binary）"
    t_eq "$(wc -l < "$DNS_MOD_ALL" | tr -d ' ')" "23" "Go 路径：dnsstate 调用次数 = 用例中的 23 次探针结果（无重试）"
    t_eq "$(sed -n '1p' "$DNS_MOD_ALL")" "dnsstate --result fail --now 1000 --state unknown --fails 0 --oks 0 --hint 0 --grace-until 0 --watch-restart 0 --stopped 0 --last-restart 0 --restart-after 2 --hint-after 1 --cooldown 30 --fallback-after 3 --fallback-ttl 120 --force-fb 0 --last-ok-log 0" "Go 路径：首调参数（首败）"
    t_eq "$(tail -n 1 "$DNS_MOD_ALL")" "dnsstate --result ok --now 1000 --state ok --fails 0 --oks 1 --hint 1 --last-ok-log 1000" "Go 路径：末调参数（成功路径）"
  else
    t_ok "跳过 Go dnsstate 对齐（宿主机无 GNU timeout；可用 WSL/dash 跑）"
  fi
fi

# ---------- 9. fail-open 恢复确认门（2.05 后续）----------
echo "== 9. fail-open 恢复确认：先等隧道路由确认，再清 latch =="
eval "$(sed -n '/^failopen_recovery_gate()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
gate_reset() {
  FAILOPEN_LATCH=1; FAILOPEN_RECOVERING=0; FAILOPEN_RECOVER_START=0; FAILOPEN_RECOVER_TIMEOUT=120
  FO=0; DNSFO=0; LATCH_NEXT=0; DNOTE=""; FAILOPEN_RECOVER_EVENT=""
}
# 1) decide 给出 latch 1→0、FO=0：不能直接恢复，先进入 pending；DNS 仍不切（DNSFO=1）
gate_reset
failopen_recovery_gate 1000 0 0 0 "recovered" up 1 1 1 relay 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_START|$FAILOPEN_RECOVER_EVENT" "0|1|1|1|1000|pending" "latch 1→0 先进入恢复等待（FO=0/latch=1/DNS 仍 fallback）"
# 2) 等待期间 netctl 还没装回 20450（path weak，raw 又被 hard 判成 fail-open）：保持请求 FO=0，
#    不重新 fail-open、不宣称 recovered、不切 DNS。
failopen_recovery_gate 1003 1 1 1 "fail_open:client_path_wrong(2)" up 1 1 0 weak 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "0|1|1|1|" "等待隧道路由期间 path weak 不重新 fail-open"
failopen_recovery_gate 1006 1 1 1 "fail_open:client_path_wrong(3)" up 1 1 0 weak 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "0|1|1|1|" "path weak 计数到 3 仍保持恢复等待（不被 hard 拉回）"
# 3) 只有 path_ok=1 且 client_path=relay（20450→sb0 实际生效）才清 latch/宣告 confirmed。
failopen_recovery_gate 1009 0 0 0 "recovered" up 1 1 1 relay 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_START|$FAILOPEN_RECOVER_EVENT" "0|0|0|0|0|confirmed" "relay 路由实际确认后才清 latch 并允许切回隧道 DNS"
# 4) path_ok=1 但只是 direct（20450 未恢复）不算确认。
gate_reset; FAILOPEN_RECOVERING=1; FAILOPEN_RECOVER_START=1000
failopen_recovery_gate 1009 0 0 0 "recovered" up 1 1 1 direct 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "0|1|1|1|" "direct 不算隧道路由恢复（仍 waiting）"
# 5) 等待期间 VPN/tunshare/sing-box 又不健康 → 立即回到 fail-open（DNS 仍 fallback，不重启）。
gate_reset; FAILOPEN_RECOVERING=1; FAILOPEN_RECOVER_START=1000
failopen_recovery_gate 1009 0 0 0 "recovered" down 1 1 0 weak 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_START|$FAILOPEN_RECOVER_EVENT" "1|1|1|0|0|aborted" "恢复等待期间 VPN down → 立刻回 fail-open"
gate_reset; FAILOPEN_RECOVERING=1; FAILOPEN_RECOVER_START=1000
failopen_recovery_gate 1009 0 0 0 "recovered" up 1 0 1 relay 1
t_eq "$FO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "1|1|0|aborted" "恢复等待期间 sing-box dead → 立刻回 fail-open"
# 6) 超时仍未确认（netctl 永远不恢复）→ 退避回 fail-open，避免长期停在等待态。
gate_reset; FAILOPEN_RECOVERING=1; FAILOPEN_RECOVER_START=1000; FAILOPEN_RECOVER_TIMEOUT=120
failopen_recovery_gate 1120 1 1 1 "fail_open:client_path_wrong(2)" up 1 1 0 weak 1
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_START|$FAILOPEN_RECOVER_EVENT" "1|1|1|0|0|timeout" "120s 内未确认隧道路由 → 回 fail-open（timeout）"
# 7) 正常 path 失败/latch=1 保持 fail-open；非 latch 场景 gate 不改写 decide 结果。
gate_reset; FAILOPEN_LATCH=0; FAILOPEN_RECOVERING=0
failopen_recovery_gate 2000 1 1 1 "fail_open:path" up 1 1 0 weak 0
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "1|1|1|0|" "普通 fail-open 判定原样通过 gate"
gate_reset; FAILOPEN_LATCH=0; FAILOPEN_RECOVERING=0
failopen_recovery_gate 2000 0 0 0 "ok" up 1 1 1 relay 0
t_eq "$FO|$DNSFO|$LATCH_NEXT|$FAILOPEN_RECOVERING|$FAILOPEN_RECOVER_EVENT" "0|0|0|0|" "正常健康态原样通过 gate"
t_contains 'failopen_recovery_gate "$now" "$FO" "$DNSFO" "$LATCH_NEXT" "$DNOTE"' "$(cat "$ROOT/tools/stabilityd.sh")" "主循环已接入 fail-open 恢复门"
t_contains 'FAILOPEN_RECOVERING:-0}' "$(cat "$ROOT/tools/stabilityd.sh")" "主循环在恢复确认期间跳过 recovered 分支"

t_summary
