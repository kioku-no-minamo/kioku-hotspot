#!/system/bin/sh
# tests/test_dhcpdns_tether.sh —— 1.79：dhcpdns.sh 停系统 dns_tether（先写入 DHCP DNS 再 kill）
#
# 用假 /proc、假 ndc、临时 LOG/MARK，绝不碰真实系统 dns_tether / ndc。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

D="$ROOT/tools/dhcpdns.sh"
WORK="${TMPDIR:-/tmp}/ah_test_dhcpdns.$$"
mkdir -p "$WORK/proc" || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM

NDC_LOG="$WORK/ndc.log"; : > "$NDC_LOG"
cat > "$WORK/ndc" <<'EOF'
#!/bin/sh
echo "$*" >> "$NDC_LOG"
case "$*" in
  *"tether dns list"*) printf '200 0 Tether operation succeeded\n' ;;
  *) printf '200 0 Tether operation succeeded\n' ;;
esac
exit 0
EOF
chmod +x "$WORK/ndc"

# 1.83：假 tether.sh（native 恢复用）。start 在假 /proc 里放一个 tether dnsmasq；stop 移除它。
cat > "$WORK/tether.sh" <<EOF
#!/bin/sh
echo "\$1" >> "$WORK/tether.log"
case "\${1:-}" in
  start)
    mkdir -p "\$DHCPDNS_PROC/900001"
    printf '%s\n' '/system/bin/dnsmasq --keep-in-foreground --listen-mark 0xf0063 --user dns_tether ' > "\$DHCPDNS_PROC/900001/cmdline"
    ;;
  stop) rm -rf "\$DHCPDNS_PROC/900001" ;;
esac
exit 0
EOF
chmod +x "$WORK/tether.sh"

mkproc() { # pid cmdline
  mkdir -p "$WORK/proc/$1"
  printf '%s\n' "$2" > "$WORK/proc/$1/cmdline"
}
TETHER_CMD='/system/bin/dnsmasq --keep-in-foreground --no-resolv --dhcp-ignore-names --no-poll --dhcp-authoritative --dhcp-option-force=43,ANDROID_METERED --pid-file --listen-mark 0xf0063 --user dns_tether '
mkproc 900001 "$TETHER_CMD"
mkproc 900002 '/system/bin/dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1 --user=root '
mkproc 900003 '/system/bin/dnsmasq --no-daemon --port=5354 --listen-address=192.168.1.1 --user=root '
mkproc 900004 '/system/bin/sleep 1000 '

run_dns() { # env prefix + args
  NDC_LOG="$NDC_LOG" DHCPDNS_LOG="$WORK/log" DHCPDNS_MARK="$WORK/mark" DHCPDNS_NDC="$WORK/ndc" \
  DHCPDNS_PROC="$WORK/proc" DHCPDNS_KILL_WAIT=1 DHCPDNS_SCAN=1 \
  DHCPDNS_TETHER_SH="$WORK/tether.sh" DHCPDNS_TETHER_RUNNER="sh -c" DHCPDNS_TETHER_START_WAIT=20 \
  DHCPDNS_NATIVE_MARK="$WORK/native" \
  NETMON="${T_NETMON:-1}" NETMON_DNS="${T_NETMON_DNS:-1}" DHCP_DNS="${T_DHCP_DNS:-1}" \
  DHCP_DNS_ADDR=192.168.1.1 DHCP_DNS_EXTRA=223.5.5.5 \
    sh "$D" "$@"
}

echo "== 1. 源码约束 =="
SRC=$(cat "$D")
t_contains '--user dns_tether' "$SRC" "tether_pids 只认 --user dns_tether/--listen-mark（不按名字批量杀）"
t_contains '*/dnsmasq*"--listen-mark "' "$SRC" "tether_pids 认 --listen-mark 形状"
t_contains 'tether_stop' "$SRC" "有 tether_stop"
t_contains 'dns_hijack_active' "$SRC" "NETMON_DNS=0 时不碰系统 dns_tether"
t_contains 'DHCPDNS_PROC' "$SRC" "测试可用假 /proc"
t_contains 'DHCPDNS_SCAN' "$SRC" "1.81：有 pgrep 时不全扫 /proc（无 pgrep/测试才全扫）"
t_contains 'pgrep -f --' "$SRC" "tether_pids 用 pgrep -f 缩小候选"

echo "== 2. status：tether 运行中 & hijack on =="
OUT=$(run_dns status)
t_contains 'tether=running:900001' "$OUT" "tether 检测只认系统 dns_tether（不认 5353/5354/root）"
t_contains 'hijack=on' "$OUT" "DNS 劫持模式 on"

echo "== 3. ensure（tether 活）→ 先 ndc set 再停 dns_tether =="
OUT=$(run_dns ensure 2>&1); RC=$?
t_zero "$RC" "ensure rc=0"
t_contains 'tether dns set 0 192.168.1.1 223.5.5.5' "$(cat "$NDC_LOG")" "先调 ndc tether dns set 写模块 DNS（DHCP option6）"
t_file "$WORK/mark" "写 MARK（addr/dns）"
t_contains 'addr=192.168.1.1' "$(cat "$WORK/mark")" "MARK addr=192.168.1.1"
LOG=$(cat "$WORK/log")
t_contains 'DHCP DNS advertised: option6=192.168.1.1 + 223.5.5.5' "$LOG" "记录 DHCP DNS 下发"
t_contains 'system dns_tether stopped (pid 900001' "$LOG" "停掉系统 dns_tether（pid 900001）"
t_not_contains '900002' "$LOG" "不把 5353 当 dns_tether"
t_not_contains '900003' "$LOG" "不把 5354 当 dns_tether"
t_not_contains '900004' "$LOG" "不碰其它进程"

echo "== 4. tether 已停 → ensure 不再调 ndc（避免 400 刷屏） =="
rm -rf "$WORK/proc/900001"
BEFORE=$(wc -l < "$NDC_LOG")
OUT=$(run_dns ensure 2>&1); RC=$?
t_zero "$RC" "ensure（tether 已停）rc=0"
t_eq "$(wc -l < "$NDC_LOG" | tr -d ' ')" "$(printf '%s' "$BEFORE" | tr -d ' ')" "tether 已停：不再调用 ndc tether dns set"
t_eq "$(grep -c 'system dns_tether stopped' "$WORK/log")" "1" "不再重复记 stopped 日志"
OUT=$(run_dns status)
t_contains 'tether=stopped' "$OUT" "status tether=stopped"

echo "== 5. tether 被系统重建 → ensure 重放 set + 再停 =="
mkproc 900001 "$TETHER_CMD"
OUT=$(run_dns ensure 2>&1); RC=$?
t_zero "$RC" "重建后 ensure rc=0"
t_eq "$(grep -c 'tether dns set 0 192.168.1.1 223.5.5.5' "$NDC_LOG")" "2" "重建后再次 ndc set（重放 MARK 地址）"
t_eq "$(grep -c 'system dns_tether stopped' "$WORK/log")" "2" "重建后再次停掉"

echo "== 6. NETMON_DNS=0（模块 DNS 代理关）→ 不碰系统 dns_tether =="
mkproc 900001 "$TETHER_CMD"
BEFORE_STOP=$(grep -c 'system dns_tether stopped' "$WORK/log")
OUT=$(T_NETMON_DNS=0 run_dns ensure 2>&1); RC=$?
t_zero "$RC" "NETMON_DNS=0 ensure rc=0"
t_eq "$(grep -c 'system dns_tether stopped' "$WORK/log")" "$BEFORE_STOP" "NETMON_DNS=0：没有停 dns_tether"
OUT=$(T_NETMON_DNS=0 run_dns status)
t_contains 'tether=running:900001' "$OUT" "NETMON_DNS=0：tether 仍运行"
t_contains 'hijack=off' "$OUT" "NETMON_DNS=0：hijack off"

echo "== 7. DHCP_DNS=0（仍 hijack）→ restore/clear 后停 dns_tether =="
printf 'addr=192.168.1.1\ndns=\n' > "$WORK/mark"   # 保存的 upstream 为空 → restore 走 clear
mkproc 900001 "$TETHER_CMD"
OUT=$(T_DHCP_DNS=0 run_dns ensure 2>&1); RC=$?
t_zero "$RC" "DHCP_DNS=0 ensure rc=0"
t_contains 'tether dns clear' "$(cat "$NDC_LOG")" "DHCP_DNS=0：restore 走 tether dns clear"
t_eq "$(grep -c 'system dns_tether stopped' "$WORK/log")" "$((BEFORE_STOP + 1))" "DHCP_DNS=0 仍停 dns_tether（单解析器）"

echo "== 8. tether_stop 等待/KILL 路径：假 pid 不存在时最多 TETHER_KILL_WAIT×0.1s 不挂住 =="
rm -rf "$WORK/proc/900001"
mkproc 900001 "$TETHER_CMD"
T0=$(date +%s)
OUT=$(run_dns ensure 2>&1); RC=$?
T1=$(date +%s)
t_zero "$RC" "假 pid（kill 不到）ensure 仍 rc=0"
[ $((T1 - T0)) -le 10 ] && t_ok "tether_stop 有界（≤10s；实测 $((T1 - T0))s）" || t_bad "tether_stop 无界（$((T1 - T0))s）"

echo "== 9. tether_pids 源级：匹配 --user dns_tether 或 --listen-mark =="
t_contains "--user dns_tether" "$TETHER_CMD" "测试 fixture 带 --user dns_tether"

echo "== 10. 1.83 native 恢复 / NETMON_DNS=0 自动拉回 tether =="
rm -rf "$WORK/proc/900001"
printf 'addr=192.168.1.1\ndns=218.104.78.2 58.242.2.2 \n' > "$WORK/mark"
: > "$WORK/tether.log"
OUT=$(run_dns native 2>&1); RC=$?
t_zero "$RC" "native rc=0"
t_eq "$(cat "$WORK/tether.log" 2>/dev/null)" "start" "native 调 tether.sh start"
t_contains 'tether=running:900001' "$(run_dns status)" "native 后系统 tether running"
t_contains 'native=on' "$(run_dns status)" "native 写抑制标记（native=on）"
t_contains 'tether dns set 0 218.104.78.2 58.242.2.2' "$(cat "$NDC_LOG")" "native 用 ndc 恢复保存的 upstream DNS"
t_not_contains 'dns=218' "$(cat "$WORK/mark" 2>/dev/null)" "native 后 MARK 移除"
BEFORE_NDC=$(wc -l < "$NDC_LOG" | tr -d ' ')
OUT=$(run_dns ensure 2>&1); RC=$?
t_zero "$RC" "native 模式 ensure rc=0"
t_contains 'tether=running:900001' "$(run_dns status)" "native 模式 ensure 不杀 tether（抑制生效）"
t_eq "$(wc -l < "$NDC_LOG" | tr -d ' ')" "$BEFORE_NDC" "native 模式 ensure 不调 ndc"
OUT=$(run_dns start 2>&1); RC=$?
t_zero "$RC" "start 退出 native rc=0"
t_eq "$(run_dns status | sed -n 's/^native=//p')" "off" "start 清除 native 标记"
t_contains 'tether dns set 0 192.168.1.1 223.5.5.5' "$(cat "$NDC_LOG")" "start：ensure 先写模块 DHCP DNS"
t_contains 'system dns_tether stopped (pid 900001' "$(cat "$WORK/log")" "start：ensure 走 set→kill"
# 单测假 pid 无法真被 kill：手动移除假 /proc 项，模拟 tether 已停止
rm -rf "$WORK/proc/900001"
t_eq "$(run_dns status | sed -n 's/^tether=//p')" "stopped" "start 后 tether 已停（回到模块 DNS）"

# NETMON_DNS=0 + DHCP_DNS=0：tether 已被停 → ensure 自动拉回原生 tether + 恢复 upstream
rm -rf "$WORK/proc/900001"
printf 'addr=192.168.1.1\ndns=218.104.78.2 58.242.2.2 \n' > "$WORK/mark"
OUT=$(T_NETMON_DNS=0 T_DHCP_DNS=0 run_dns ensure 2>&1); RC=$?
t_zero "$RC" "NETMON_DNS=0/DHCP_DNS=0 ensure rc=0"
t_contains 'tether=running:900001' "$(run_dns status)" "NETMON_DNS=0+DHCP_DNS=0：自动拉回系统 tether"
t_contains 'tether dns set 0 218.104.78.2 58.242.2.2' "$(cat "$NDC_LOG")" "…并恢复 upstream DNS"
t_eq "$(run_dns status | sed -n 's/^native=//p')" "off" "自动 native 不写抑制标记（之后仍可自动回模块模式）"

# NETMON_DNS=0 + DHCP_DNS=1：tether 被停 → ensure 拉回，下发模块 DHCP DNS，但保留 tether（不 kill）
rm -rf "$WORK/proc/900001"
printf 'addr=192.168.1.1\ndns=218.104.78.2 58.242.2.2 \n' > "$WORK/mark"
OUT=$(T_NETMON_DNS=0 run_dns ensure 2>&1); RC=$?
t_zero "$RC" "NETMON_DNS=0/DHCP_DNS=1 ensure rc=0"
t_contains 'tether=running:900001' "$(run_dns status)" "NETMON_DNS=0+DHCP_DNS=1：tether 保留运行（不 kill）"
t_contains 'tether dns set 0 192.168.1.1 223.5.5.5' "$(cat "$NDC_LOG")" "…DHCP DNS 仍下发模块地址（由原生 tether 应答）"

# 1.83：_native-worker（tethering 已 on、tether 被停时 stop→start 重建）；单测用假 tether
rm -rf "$WORK/proc/900001"
printf 'addr=192.168.1.1\ndns=218.104.78.2 58.242.2.2 \n' > "$WORK/mark"
: > "$WORK/tether.log"
OUT=$(run_dns _native-worker 2>&1); RC=$?
t_zero "$RC" "_native-worker rc=0"
t_eq "$(cat "$WORK/tether.log" 2>/dev/null)" "stop
start" "_native-worker 先 stop 再 start（重建 dns_tether）"
t_contains 'tether=running:900001' "$(run_dns status)" "_native-worker 后 tether running"
t_contains 'native=on' "$(run_dns status)" "_native-worker 写 native 抑制标记"
t_contains 'tether dns set 0 218.104.78.2 58.242.2.2' "$(cat "$NDC_LOG")" "_native-worker 恢复 upstream"
OUT=$(run_dns start 2>&1); RC=$?
t_zero "$RC" "worker 后 start 退出 native rc=0"
rm -rf "$WORK/proc/900001"

t_summary
