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

t_summary
