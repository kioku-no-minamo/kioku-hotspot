#!/system/bin/sh
# tests/test_dhcpdns_rebuild.sh —— 1.92：NETMON_DNS=0 + tethering 已 on 但 dns_tether 不在 → 调度 detached worker（stop→start）
#   不再每轮 ensure 直接 tether_start 阻塞 20s（ERR 18）；重启标记短退避防重复调度。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

D="$ROOT/tools/dhcpdns.sh"
WORK="${TMPDIR:-/tmp}/ah_test_dhcpdns_rebuild.$$"
rm -rf "$WORK"; mkdir -p "$WORK/proc" "$WORK/bin" || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
SRC=$(cat "$D")

echo "== 1. 源码 / 语法 =="
sh -n "$D" 2>/dev/null; t_eq "$?" "0" "dhcpdns.sh 语法正确"
t_contains 'native_rebuild_pending' "$SRC" "有 native_rebuild_pending"
t_contains 'schedule_native_rebuild' "$SRC" "有 schedule_native_rebuild"
t_contains 'tethering_on' "$SRC" "有 tethering_on（dumpsys 用 grep -c 不早退）"
t_contains 'DHCPDNS_REBUILD_MARK' "$SRC" "rebuild 标记可测试覆盖"
t_contains '_native-worker' "$SRC" "_native-worker 仍存在"
t_contains 'rm -f "$NATIVE_MARK" "$REBUILD_MARK"' "$SRC" "worker 失败清理两个标记"
t_contains 'scheduling detached rebuild' "$SRC" "ensure/native 都走 detached 调度"
t_not_contains 'dumpsys tethering 2>/dev/null | grep -q' "$SRC" "不用 grep -q 管道（smoke）"

# fake setsid：只记参数，不真的后台跑 worker（避免测试递归/挂起）
cat > "$WORK/bin/setsid" <<'EOF'
#!/bin/sh
echo "$*" >> "$SETSID_LOG"
exit 0
EOF
chmod +x "$WORK/bin/setsid"
# fake dumpsys：输出 TetheredState
cat > "$WORK/dumpsys" <<'EOF'
#!/bin/sh
echo "Tethering service: TetheredState"
exit 0
EOF
chmod +x "$WORK/dumpsys"
# fake ndc / tether.sh
cat > "$WORK/ndc" <<'EOF'
#!/bin/sh
echo "$*" >> "$NDC_LOG"
printf '200 0 Tether operation succeeded\n'
EOF
chmod +x "$WORK/ndc"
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

run_dns() {
  PATH="$WORK/bin:$PATH" SETSID_LOG="$WORK/setsid.log" NDC_LOG="$WORK/ndc.log" \
  DHCPDNS_LOG="$WORK/log" DHCPDNS_MARK="$WORK/mark" DHCPDNS_NDC="$WORK/ndc" \
  DHCPDNS_PROC="$WORK/proc" DHCPDNS_KILL_WAIT=1 DHCPDNS_SCAN=1 \
  DHCPDNS_TETHER_SH="$WORK/tether.sh" DHCPDNS_TETHER_START_WAIT=20 \
  DHCPDNS_TETHER_RUNNER="sh -c" \
  DHCPDNS_NATIVE_MARK="$WORK/native" DHCPDNS_REBUILD_MARK="$WORK/rebuild" \
  DHCPDNS_REBUILD_STALE=180 DHCPDNS_DUMPSYS="$WORK/dumpsys" \
  NETMON=1 NETMON_DNS=0 DHCP_DNS=1 DHCP_DNS_ADDR=192.168.1.1 DHCP_DNS_EXTRA=223.5.5.5 \
    sh "$D" "$@"
}
: > "$WORK/setsid.log"; : > "$WORK/log"; : > "$WORK/tether.log"

echo "== 2. ensure（tethering on、无 tether）→ 调度一次，不直接 tether_start 阻塞 =="
run_dns ensure >/dev/null 2>&1
t_file "$WORK/rebuild" "ensure 写 rebuild 标记"
t_eq "$(grep -c '_native-worker' "$WORK/setsid.log")" "1" "调度 detached worker（_native-worker）"
t_contains "scheduling detached rebuild" "$(cat "$WORK/log")" "日志说明 detached rebuild"
t_not_contains "starting system dns_tether" "$(cat "$WORK/log")" "ensure 不再直接调 tether_start（避免 ERR18+20s 阻塞）"
t_eq "$(cat "$WORK/tether.log")" "" "ensure 本身不直接 tether start/stop"

echo "== 3. 第二次 ensure → 标记未过期，不重复调度 =="
run_dns ensure >/dev/null 2>&1
t_eq "$(grep -c '_native-worker' "$WORK/setsid.log")" "1" "pending 期间不重复调度"
t_eq "$(grep -c 'scheduling detached rebuild' "$WORK/log")" "1" "pending 期间只记一次 scheduling（skip duplicate 在函数内）"

echo "== 4. 标记过期 → 可再次调度 =="
printf '1000000000\n' > "$WORK/rebuild"
run_dns ensure >/dev/null 2>&1
t_eq "$(grep -c '_native-worker' "$WORK/setsid.log")" "2" "过期后重新调度"
t_contains "scheduling detached rebuild" "$(cat "$WORK/log")" "过期后写调度日志"

echo "== 5. tether 在跑 → 不再调度 =="
rm -f "$WORK/rebuild"
mkdir -p "$WORK/proc/900001"
printf '%s\n' '/system/bin/dnsmasq --keep-in-foreground --listen-mark 0xf0063 --user dns_tether ' > "$WORK/proc/900001/cmdline"
run_dns ensure >/dev/null 2>&1
t_eq "$(grep -c '_native-worker' "$WORK/setsid.log")" "2" "tether 已在时不调度"
t_file "$WORK/mark" "tether 在时 ensure 正常下发 DHCP DNS（mark）"

echo "== 6. _native-worker：stop → start → 清理标记 → 写 NATIVE_MARK =="
rm -f "$WORK/rebuild" "$WORK/native" "$WORK/mark"; rm -rf "$WORK/proc/900001"; : > "$WORK/tether.log"; : > "$WORK/log"
run_dns _native-worker >/dev/null 2>&1
t_eq "$(grep -c '^stop$' "$WORK/tether.log")" "1" "worker 先 tether stop"
t_eq "$(grep -c '^start$' "$WORK/tether.log")" "1" "worker 再 tether start"
t_file "$WORK/proc/900001/cmdline" "worker 后 fake dns_tether 进程出现"
t_file "$WORK/native" "worker 成功写 NATIVE_MARK（抑制后续 ensure）"
if [ -e "$WORK/rebuild" ]; then t_bad "worker 成功后应删除 rebuild 标记"; else t_ok "worker 成功后删除 rebuild 标记"; fi
t_contains "system dns_tether rebuilt and upstream restored" "$(cat "$WORK/log")" "worker 成功日志"

t_summary
