#!/system/bin/sh
# tests/test_cpu_loop_fixes.sh —— 2.00：热点关闭时 teardown 死循环 / VIP 告警刷屏 / netmon 空转 / dns-watch 唤醒
#
# 对应事故（2026-12-21）：force 被关 + 低电/定位失败 → hotspot 合法 off；随后
#   1) daemon 每轮无共享接口都调 vpn_teardown → vpnshare teardown 每次 VS_FORCE=1 reconcile --force
#      → `[vpn] sharing off (teardown); netctl mode=off` 130 次/18min、netctl lock busy、CPU 燃烧；
#   2) stabilityd 每 15s 探 VIP → 每次 `⚠ vip probe: VIP DNAT rule missing`（237 次/2h）；
#   3) netmon tick 每轮仍跑全量（~3s real / ~1.3s CPU），无共享接口也没有采集对象；
#   4) dns_stop_watch_loop 子进程在 Go 看门狗心跳新鲜时仍 0.25s 唤醒（19h ~277s CPU）。
# 本测试：源码静态契约 + 可安全独立执行的小运行时（VIP 转换日志 / netmon 跳过 / vpnshare 幂等分支逻辑）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

DAEMON="$ROOT/daemon.sh"
VPNSHARE="$ROOT/vpnshare.sh"
STAB="$ROOT/tools/stabilityd.sh"
NETMON="$ROOT/tools/netmon.sh"
WORK="${TMPDIR:-/tmp}/ah_test_cpu_loop.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

echo "== 1. 语法 / 静态契约 =="
for f in "$DAEMON" "$VPNSHARE" "$STAB" "$NETMON"; do
  sh -n "$f" 2>/dev/null; t_eq "$?" "0" "$(basename "$f") sh -n 通过"
done
VS=$(cat "$VPNSHARE"); SD=$(cat "$STAB"); NM=$(cat "$NETMON"); DM=$(cat "$DAEMON")

# ---- vpnshare teardown 幂等 ----
t_contains '2.00：已处于 off/absent/disabled 且 netctl 不在 VPN 模式 → 幂等直接返回' "$VS" "vpnshare teardown 幂等注释"
t_contains '_tw=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null)' "$VS" "teardown 读 want"
t_contains '_ts=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)' "$VS" "teardown 读 state"
t_contains '_tm=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)' "$VS" "teardown 读 netctl mode"
t_contains 'case "$_ts" in off|absent|disabled)' "$VS" "teardown 接受 off/absent/disabled"
t_contains 'case "$_tm" in off|none|'"''"')' "$VS" "teardown 接受 netctl off/none/空"
t_contains '[ "$_tw" = "0" ] && exit 0' "$VS" "三者均 off → 直接 exit 0（不写意图/不 reconcile/不日志）"
# 顺序：幂等判断必须在 VS_TEARDOWN=1 之前，否则仍会走 vs_ensure
_i1=$(printf '%s\n' "$VS" | grep -n '_tw=$(state_get "$AH_STATE_DIR/vpn.json" want' | head -1 | cut -d: -f1)
_i2=$(printf '%s\n' "$VS" | grep -n 'VS_TEARDOWN=1' | tail -1 | cut -d: -f1)
[ -n "$_i1" ] && [ -n "$_i2" ] && [ "$_i1" -lt "$_i2" ]; t_eq "$?" "0" "幂等判断在 VS_TEARDOWN=1 之前"
# ensure 在意图未变(force=0)时不再每轮 reconcile
t_contains '2.00：意图未变（force=0）且上次已成功回填 → 跳过每轮无谓 reconcile' "$VS" "vpnshare ensure force=0 跳过 reconcile 注释"
_ef=$(printf '%s\n' "$VS" | sed -n '/if \[ "\$force" = "1" \]; then/,/^  fi$/p' | tail -8)
t_contains 'rc=0' "$_ef" "force=0 分支 rc=0（不调 netctl）"
t_not_contains 'sh "$NETCTL" reconcile >/dev/null 2>&1; rc=$?' "$VS" "旧 force=0 reconcile 行已移除"
# teardown 仍走 VS_FORCE=1 + ensure（首次从 on→off 必须收回规则）
_te=$(printf '%s\n' "$VS" | sed -n '/^  teardown)/,/^    ;;/p')
t_contains 'VS_TEARDOWN=1' "$_te" "首次 teardown 仍设 VS_TEARDOWN=1"
t_contains 'VS_FORCE=1' "$_te" "首次 teardown 仍 VS_FORCE=1"
t_contains 'vs_ensure' "$_te" "首次 teardown 仍调 vs_ensure"

# ---- stabilityd VIP：无共享接口跳过 + 只在转换时告警 ----
t_contains 'if [ -z "$IFACES" ]; then' "$SD" "stabilityd 主循环按 IFACES 判断 VIP 不适用"
t_contains 'VIP_OK=1; VIP_TARGET=""; VIP_LAST_OK=1' "$SD" "无共享接口：安静置 N/A（不复用旧告警状态）"
t_contains 'elif [ $((now - VIP_TS)) -ge "$VIP_PROBE_EVERY" ]; then' "$SD" "有共享接口才按间隔 probe_vip"
t_eq "$(printf '%s\n' "$SD" | grep -c 'if \[ "$VIP_LAST_OK" != 0 \]; then')" "2" "rule missing 转换判断：Go 路径 + shell 回落各 1"
t_eq "$(printf '%s\n' "$SD" | grep -c 'VIP_OK=0; log "⚠ vip probe: VIP DNAT rule missing')" "0" "旧版每次无条件 VIP rule missing 日志已移除"
t_contains '旧版每 15s 重复告警' "$SD" "VIP 转换告警注释（2.00）"
# 保持原有事件/状态语义：首次缺失仍 event vip_degraded，恢复仍 log recovered
t_contains 'event vip_degraded "rule missing"' "$SD" "首次缺失仍发 vip_degraded 事件"
t_contains 'vip probe recovered (target $VIP_TARGET)' "$SD" "恢复日志仍保留"

# ---- stabilityd dns_stop_watch_loop：心跳新鲜 1s，过期/缺失 0.25s ----
t_contains '_hb0=$(cat "$NETMON_DIR/dns.watch_go"' "$SD" "dns_watch 兜底循环先读心跳"
t_contains 'if [ $(( $(date +%s) - _hb0 )) -ge 0 ] && [ $(( $(date +%s) - _hb0 )) -le 3 ]; then sleep 2' "$SD" "心跳新鲜 → sleep 2（4×/s → 0.5×/s；2.02；2.03 时钟回拨防呆）"
t_contains 'else sleep 0.25 2>/dev/null || sleep 1; fi' "$SD" "心跳过期 → sleep 0.25 细粒度"
t_contains '旧版无论 Go 是否接管都 4×/s 唤醒' "$SD" "dns_watch 唤醒注释（2.00）"

# ---- netmon tick：无共享接口且 DNS 未运行 → 早退 ----
t_contains 'if [ -z "$(share_ifaces)" ] && ! dns_alive; then exit 0; fi' "$NM" "netmon tick 无共享且 dns 未运行早退"
t_contains '2.00：无共享接口且 5353 代理未运行' "$NM" "netmon tick 早退注释"
# 早退必须在 dns_lock/dns_start 之前（否则仍会 restart/扫描）
_n1=$(printf '%s\n' "$NM" | grep -n 'if \[ -z "$(share_ifaces)" \] && ! dns_alive; then exit 0; fi' | head -1 | cut -d: -f1)
_n2=$(printf '%s\n' "$NM" | grep -n 'dns_lock && { dns_start; dns_unlock; }' | head -1 | cut -d: -f1)
[ -n "$_n1" ] && [ -n "$_n2" ] && [ "$_n1" -lt "$_n2" ]; t_eq "$?" "0" "netmon 早退在 dns_start 之前"

# ---- daemon vip_guard：无共享且无 VIP 意图/状态 → 跳过 ensure ----
t_contains 'if [ -z "$(share_ifaces)" ] && [ ! -f /data/local/tmp/ah_vip.state ]' "$DM" "vip_guard 无共享且无 ah_vip.state 判断"
t_contains '2.00：无共享接口且无 VIP 意图/状态' "$DM" "vip_guard 跳过注释"
t_contains '&& [ "$_vip_want" = 0 ]; then' "$DM" "vip_guard 无 want=1 判断（case，不新增 grep -q）"
t_contains 'case "$(cat "$vipjson" 2>/dev/null)" in *'"'"'"want":"1"'"'"'*) _vip_want=1' "$DM" "vip_guard 用 case 读 want=1"
# 有共享接口/VIP 状态时仍走原 ensure
t_contains 'sh "$VIP_SH" ensure >/dev/null 2>&1' "$DM" "vip_guard 有意图时仍 ensure"

# ---- 原有行为不回归：旧 teardown 日志文案/旧 VIP 告警文案/旧 0.25s 仍存在 ----
t_contains '· sharing off (${why}); netctl mode=${nmode:-?}' "$VS" "首次 teardown 仍打 sharing off"
t_contains '⚠ vip probe: VIP DNAT rule missing (comment ahctl-vip/ah-vip)' "$SD" "首次 VIP rule missing 仍告警"
t_contains 'sleep 0.25 2>/dev/null || sleep 1' "$SD" "shell 看门狗细粒度 0.25s 原文保留"

echo "== 2. 运行时：vpnshare teardown 幂等分支（纯状态判断） =="
# 从 vpnshare.sh 抽 teardown) 分支里的状态判断（到 VS_TEARDOWN=1 之前），用假 state_get/exit 验证只在该跳时跳。
CASE=$(printf '%s\n' "$VS" | sed -n '/^  teardown)/,/VS_TEARDOWN=1/p' | sed '1d;$d')
t_contains '[ "$_tw" = "0" ] && exit 0' "$CASE" "抽取到 teardown 幂等判定"
cat > "$WORK/teardown_probe.sh" <<'EOF'
#!/bin/sh
# $1=want $2=state $3=mode；$4=want2(optional for second run)
state_get() {
  case "$1/$2" in
    */want) printf '%s\n' "$W" ;;
    */state) printf '%s\n' "$S" ;;
  esac
}
[ "$(basename "$1")" = netctl.json ] && printf '%s\n' "$M"
AH_STATE_DIR=/tmp/x
EOF
# 直接重写为函数式探针：把 CASE 中 state_get 对 vpn.json/netctl.json 的取值换成变量
cat > "$WORK/teardown_case.sh" <<'EOF'
#!/bin/sh
W="$1"; S="$2"; M_="$3"
state_get() {
  case "$1" in
    */vpn.json) [ "$2" = want ] && { printf '%s\n' "$W"; return; }; printf '%s\n' "$S" ;;
    */netctl.json) printf '%s\n' "$M_" ;;
  esac
}
EOF
printf '%s\n' "$CASE" >> "$WORK/teardown_case.sh"
printf '%s\n' 'echo NO_SKIP' >> "$WORK/teardown_case.sh"
teardown_run() { sh "$WORK/teardown_case.sh" "$1" "$2" "$3"; }
out=$(teardown_run 0 off off); t_eq "$out" "" "want=0 state=off netctl=off → 幂等跳过（无输出）"
out=$(teardown_run 0 absent none); t_eq "$out" "" "want=0 state=absent netctl=none → 跳过"
out=$(teardown_run 0 disabled ''); t_eq "$out" "" "want=0 state=disabled netctl 空 → 跳过"
out=$(teardown_run 0 on tun); t_contains "NO_SKIP" "$out" "want=0 state=on → 不跳过（需清理）"
out=$(teardown_run 0 off tun); t_contains "NO_SKIP" "$out" "want=0 state=off 但 netctl=tun → 不跳过（清理残留）"
out=$(teardown_run 1 off off); t_contains "NO_SKIP" "$out" "want=1 → 不跳过（hotspot on 时不能被误判）"
out=$(teardown_run 1 absent none); t_contains "NO_SKIP" "$out" "want=1 absent → 不跳过"

echo "== 3. 运行时：netmon tick 无共享早退（fake share_ifaces/dns_alive） =="
# 抽 tick) 的前 3 个判断（NETMON=0 退出 / 无共享且 dns 未运行退出），fake 两个函数。
cat > "$WORK/netmon_early.sh" <<'EOF'
#!/bin/sh
NETMON="$1"; SHARE="$2"; ALIVE="$3"
share_ifaces() { [ "$SHARE" = 1 ] && echo wlan2; }
dns_alive() { [ "$ALIVE" = 1 ]; }
EOF
sed -n '/^  tick)/,/dns_lock && { dns_start; dns_unlock; }/p' "$NETMON" | sed '1d;$d' >> "$WORK/netmon_early.sh"
printf '%s\n' 'echo REACHED_TICK' >> "$WORK/netmon_early.sh"
t_eq "$(sh "$WORK/netmon_early.sh" 0 0 0)" "" "NETMON=0 → 不 tick"
t_eq "$(sh "$WORK/netmon_early.sh" 1 0 0)" "" "无共享+无 dns → 早退（不 tick）"
t_contains "REACHED_TICK" "$(sh "$WORK/netmon_early.sh" 1 1 0)" "有共享接口 → 继续 tick"
t_contains "REACHED_TICK" "$(sh "$WORK/netmon_early.sh" 1 0 1)" "无共享但 dns 仍在跑 → 继续 tick（负责收尾）"

echo "== 3b. 2.01：portfwd/vipmap 未变不再 reconcile、netmon 降频、wakewait 去 timeout、dnswatch pacing =="
PF=$(cat "$ROOT/tools/portfwd.sh"); VM=$(cat "$ROOT/tools/vipmap.sh"); GO=$(cat "$ROOT/src/ahnetd/dnswatch.go")
t_contains '2.01：意图未变（changed=0）→ 跳过每轮 reconcile' "$PF" "portfwd 未变跳 reconcile 注释"
t_contains '2.01：不再每轮 netctl reconcile' "$VM" "vipmap 未变跳 reconcile 注释"
VMB=$(printf '%s\n' "$VM" | sed -n '/^  if \[ "\$changed" = "0" \] && \[ "\$old_sig" = "\$sig" \]/,/^    return 0/p')
t_not_contains 'sh "$NETCTL" reconcile' "$VMB" "vipmap changed=0 分支不再调用 reconcile"
t_contains 'add_addr "$ifc" "$vip"' "$VMB" "vipmap changed=0 仍幂等补挂地址"

# 运行时 portfwd write_reconcile：未变不调 netctl；变了调 --force
cat > "$WORK/pf_stub.sh" <<'EOF'
state_get() { case "$2" in want) echo 0 ;; iface) echo "" ;; rules) echo "" ;; esac; }
state_write() { return 0; }
log() { :; }
NETCTL="$1"
AH_STATE_DIR="$2"; mkdir -p "$AH_STATE_DIR"; : > "$AH_STATE_DIR/portfwd.json"
EOF
sed -n '/^write_reconcile() {/,/^}/p' "$ROOT/tools/portfwd.sh" >> "$WORK/pf_stub.sh"
cat > "$WORK/fake_netctl.sh" <<'EOF'
#!/bin/sh
echo "$*" >> "$PF_CALLS"
EOF
chmod +x "$WORK/fake_netctl.sh"
PF_CALLS="$WORK/pf_calls"; : > "$PF_CALLS"; export PF_CALLS
cat >> "$WORK/pf_stub.sh" <<'EOF'
write_reconcile 0 "" ""
echo "after_unchanged=$(cat "$PF_CALLS" 2>/dev/null | wc -l)"
write_reconcile 1 wlan2 "tcp:80>1.2.3.4:80"
echo "after_changed=$(cat "$PF_CALLS" 2>/dev/null | wc -l)"
echo "changed_args=$(cat "$PF_CALLS" 2>/dev/null)"
EOF
PFOUT=$(sh "$WORK/pf_stub.sh" "$WORK/fake_netctl.sh" "$WORK/ahstate" 2>&1)
t_contains "after_unchanged=0" "$PFOUT" "portfwd 未变化：不调用 netctl reconcile"
t_contains "after_changed=1" "$PFOUT" "portfwd 变化：调用 netctl reconcile 一次"
t_contains "reconcile --force" "$PFOUT" "portfwd 变化：--force"

# netmon tick 最小间隔 60s（默认）：静态 + 顺序
t_contains 'NETMON_TICK_MIN:-60' "$NM" "netmon tick 默认 60s 最小间隔"
t_contains 'printf '\''%s\n'\'' "$_tnow" > "$DIR/.tick.last"' "$NM" "netmon tick 记 .tick.last"
_m1=$(printf '%s\n' "$NM" | grep -n 'if \[ -z "$(share_ifaces)" \] && ! dns_alive; then exit 0; fi' | head -1 | cut -d: -f1)
_m2=$(printf '%s\n' "$NM" | grep -n '_tmin=${NETMON_TICK_MIN:-60}' | head -1 | cut -d: -f1)
_m3=$(printf '%s\n' "$NM" | grep -n 'dns_lock && { dns_start; dns_unlock; }' | head -1 | cut -d: -f1)
[ -n "$_m1" ] && [ -n "$_m2" ] && [ -n "$_m3" ] && [ "$_m1" -lt "$_m2" ] && [ "$_m2" -lt "$_m3" ]; t_eq "$?" "0" "netmon：无共享早退 → 60s 节流 → dns_start 顺序"

# wakewait：去掉每轮 timeout 10 外壳，Go 内建 --timeout 兜底
t_contains '_out=$("$MODDIR/bin/ah-netd" wakewait --wake-file "$AH_STATE_DIR/wake"' "$SD" "wakewait_go 直接调用 ah-netd（无 timeout 壳）"
t_not_contains 'timeout 10 "$MODDIR/bin/ah-netd" wakewait' "$SD" "wakewait_go 已移除 timeout 10"
t_contains '--also-file "${CELL_CPU_REQ:-}" --timeout "$1" --poll-ms 250' "$SD" "wakewait 仍传 also/内建 timeout/poll-ms"

# Go dnswatch pacing：常量/字段/函数 + 文档
t_contains 'dnsWatchConfigReloadSec' "$GO" "Go dnswatch config 重读节流常量"
t_contains 'dnsWatchHeartbeatSec' "$GO" "Go dnswatch 心跳节流常量"
t_contains 'dnsWatchPacing' "$GO" "Go dnswatch pacing 状态"
t_contains 'startPacing' "$GO" "Go dnswatch 启动即读 config + 写心跳"
t_contains 'housekeeping' "$GO" "大 tick 时 housekeeping 保心跳新鲜"

echo "== 3c. 2.02：state_get 快速路径 / 非阻塞 dns_watchdog / TTL 缓存 / force 去重 / supervisor 2s =="
ST=$(cat "$ROOT/tools/state.sh"); SUP=$(cat "$ROOT/tools/supervisor.sh")
t_contains '_state_get_awk() {' "$ST" "state_get 保留 awk 回退实现"
t_contains 'while IFS= read -r __line || [ -n "$__line" ]' "$ST" "state_get 纯 shell 读 JSON（无 fork 快路径）"
t_contains 'state_get() {' "$ST" "state_get 快速路径入口"
# 运行时：紧凑 JSON / 空格 JSON / 数字 / 空串 / 空格 / 冒号= 值，快速与 awk 结果一致
cat > "$WORK/sget.sh" <<'EOF'
. "$1"
f="$2"; k="$3"
a=$(state_get "$f" "$k"); b=$(_state_get_awk "$f" "$k")
[ "$a" = "$b" ] && printf 'SAME:%s=[%s]\n' "$k" "$a" || printf 'DIFF:%s fast=[%s] awk=[%s]\n' "$k" "$a" "$b"
EOF
printf '{"v":1,"ts":123,"want":"0","s":"hello world","z":"","q":"a=b:c","n":42}\n' > "$WORK/sg1.json"
for _k in v ts want s z q n; do
  SG1=$(sh "$WORK/sget.sh" "$ROOT/tools/state.sh" "$WORK/sg1.json" "$_k" 2>&1)
  t_contains "SAME:$_k=" "$SG1" "state_get 快速=awk: $_k"
done
printf '{"v": 1, "want": "1"}\n' > "$WORK/sg2.json"
SG2=$(sh "$WORK/sget.sh" "$ROOT/tools/state.sh" "$WORK/sg2.json" want 2>&1)
t_contains 'SAME:want=[1]' "$SG2" "带空格 JSON 回退 awk（保持原语义）"
t_eq "$(sh -c '. "$1"; state_get "$2" missing' _ "$ROOT/tools/state.sh" "$WORK/sg1.json")" "" "缺 key 返回空（awk 回退）"

# dns_watchdog：跨拍采样、不再 sleep 2；阈值换算 55 ticks/s
NWD=$(printf '%s\n' "$NM" | sed -n '/^dns_watchdog() {/,/^}/p')
t_contains 'dns.cpu.sample' "$NWD" "dns_watchdog 跨拍采样文件"
t_not_contains 'sleep 2' "$NWD" "dns_watchdog 不再 sleep 2（不阻塞 tick/dns 锁）"
t_contains '55 * el' "$NWD" "dns_watchdog 阈值 55 ticks/s（≈原 60/s）"
t_contains 'a - lk' "$NWD" "dns_watchdog 用采样差值判断空转"

# daemon 2.02：TTL 缓存 + force 重复 helper 去重 + enable 重置
t_contains 'VPN_ENSURE_EVERY:-60' "$DM" "vpn_ensure TTL 60s"
t_contains '_VPN_ENSURE_SIG' "$DM" "vpn 指纹变化立即 ensure"
t_contains 'CLIENTS_APPLY_EVERY:-60' "$DM" "clients_apply TTL 60s"
t_contains 'DHCP_DNS_ENSURE_EVERY:-60' "$DM" "dhcp_dns_guard TTL 60s"
t_contains '_force_hs_on=1' "$DM" "force 分支记录 hotspot 已 on"
t_contains 'if [ "$_force_hs_on" != 1 ]; then apply_alias; vpn_ensure; fi' "$DM" "force 分支不重复 apply_alias/vpn_ensure"
t_contains '_VPN_ENSURE_LAST=0; _VPN_ENSURE_SIG=""; _DHCP_ENSURE_LAST=0; _CLIENTS_APPLY_LAST=0' "$DM" "enable_hotspot 清零 TTL（立即补一次）"
t_contains 'sleep 2 9>&-' "$SUP" "supervisor 主循环 2s"

# 2.03 审计：TTL/节流/心跳的新鲜判断必须防时钟回拨（now<last 不得当成仍在冷却/新鲜）
t_contains '[ "${_VPN_ENSURE_LAST:-0}" -le "$_now" ]' "$DM" "vpn_ensure TTL 防时钟回拨"
t_contains '[ "${_DHCP_ENSURE_LAST:-0}" -le "$_now" ]' "$DM" "dhcp_dns_guard TTL 防时钟回拨"
t_contains '[ "${_CLIENTS_APPLY_LAST:-0}" -le "$_now" ]' "$DM" "clients_apply TTL 防时钟回拨"
t_contains '[ "$_tlast" -gt 0 ] && [ "$_tnow" -ge "$_tlast" ]' "$NM" "netmon 60s 节流防时钟回拨"
t_contains 'if [ $(( $(date +%s) - _hb0 )) -ge 0 ] && [ $(( $(date +%s) - _hb0 )) -le 3 ]' "$SD" "dns-watch 心跳新鲜判断防时钟回拨"

# 2.03 审计（audit-review）：Go 看门狗心跳门 itself 必须防未来 hb（否则回拨时 continue 跳过整个 shell 兜底）
t_not_contains '[ "$now" -le $((hb + 3)) ]' "$SD" "旧 Go 心跳门（now<=hb+3）已移除"
t_contains '[ "$now" -ge "$hb" ] && [ $((now - hb)) -le 3 ]' "$SD" "Go 心跳门要求 now>=hb 且差<=3"
HGATE=$(printf '%s\n' "$SD" | grep -F 'if [ "$hb" -gt 0 ]' | head -1 | sed 's/^[[:space:]]*if //; s/; then[[:space:]]*$//')
hgate() { sh -c "hb=$1; now=$2; if $HGATE; then echo FRESH; else echo STALE; fi"; }
t_eq "$(hgate 200 100)" "STALE" "运行时：hb 在未来（时钟回拨）→ 不当作新鲜，进 shell 兜底"
t_eq "$(hgate 99 100)" "FRESH" "运行时：心跳 age=1s → Go 接管"
t_eq "$(hgate 95 100)" "STALE" "运行时：心跳 age=5s → 过期，进 shell 兜底"

# 2.03 审计（audit-review）：PORTFWD_ENABLE=0 必须清掉既有 want=1 转发（历史 bug），启用时仍 apply
PFA=$(printf '%s\n' "$DM" | sed -n '/^portfwd_apply() {/,/^}/p')
t_contains 'portfwd.sh" clear' "$PFA" "portfwd_apply disabled 分支会 clear"
t_contains '"want":"1"' "$PFA" "只在 want=1 时 clear（幂等）"
t_contains 'case "$(cat' "$PFA" "用 case 判定，不新增 grep -q"
mkdir -p "$WORK/fa/tools" "$WORK/fa/state"
cat > "$WORK/fa/tools/portfwd.sh" <<'EOF'
#!/bin/sh
echo "$1" >> "$PF_LOG"
EOF
chmod +x "$WORK/fa/tools/portfwd.sh"
printf '%s\n' "$PFA" > "$WORK/fa/pf.sh"
cat > "$WORK/fa/run.sh" <<'EOF'
#!/bin/sh
MODDIR="$1"; AH_STATE_DIR="$2"; PORTFWD_ENABLE="$3"; PF_LOG="$4"
. "$1/pf.sh"
portfwd_apply
EOF
pf_run() { PORTFWD_ENABLE="$1" PF_LOG="$WORK/fa/calls" sh "$WORK/fa/run.sh" "$WORK/fa" "$WORK/fa/state" "$1" "$WORK/fa/calls" >/dev/null 2>&1; }
: > "$WORK/fa/calls"; printf '{"want":"0"}\n' > "$WORK/fa/state/portfwd.json"; pf_run 1
t_eq "$(cat "$WORK/fa/calls")" "apply" "enabled=1 → apply"
: > "$WORK/fa/calls"; printf '{"want":"1"}\n' > "$WORK/fa/state/portfwd.json"; pf_run 0
t_eq "$(cat "$WORK/fa/calls")" "clear" "enabled=0 + want=1 → clear（撤既有规则）"
: > "$WORK/fa/calls"; printf '{"want":"0"}\n' > "$WORK/fa/state/portfwd.json"; pf_run 0
t_eq "$(cat "$WORK/fa/calls")" "" "enabled=0 + want=0 → 不再调用（幂等）"
: > "$WORK/fa/calls"; rm -f "$WORK/fa/state/portfwd.json"; pf_run 0
t_eq "$(cat "$WORK/fa/calls")" "" "enabled=0 + 无 portfwd.json → 不调用"

echo "== 4. 文档/配置/进程证据（可选，存在才断言） =="
if [ -f "$ROOT/docs/67-cpu-teardown-loop-fixes.md" ]; then
  DOC=$(cat "$ROOT/docs/67-cpu-teardown-loop-fixes.md")
  t_contains "teardown" "$DOC" "docs/67 记录 teardown 修复"
  t_contains "NETCTL_EVERY" "$DOC" "docs/67 记录 NETCTL_EVERY 调优"
  t_contains "cpuwatch" "$DOC" "docs/67 记录调试进程清理"
else
  t_ok "docs/67 尚未写（lead 稍后补；可选）"
fi
for _d in docs/68-cpu-helper-optimizations.md docs/69-go-dnswatch-tick.md docs/70-cpu-cache-netmon-watchdog.md; do
  if [ -f "$ROOT/$_d" ]; then t_ok "$_d 已写"; else t_ok "$_d 尚未写（lead 稍后补；可选）"; fi
done
t_summary
