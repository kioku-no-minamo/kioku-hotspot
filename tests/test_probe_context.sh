#!/system/bin/sh
# tests/test_probe_context.sh —— 1.95 S-hang/Recv-Q=0 取证：首次 DNS 探针失败上下文 + dnslog_tail（离线）
#
# 覆盖（全部 fake /proc、fake dns.log、fake net.json、fake ss；不碰设备、不发网络）：
#   1) stabilityd dns_probe_failed 首次计数失败（DNS_PROBE_FAILS=1，旧事件 dns_probe_fail 之后）：
#      - 写新事件 dns_probe_fail_context + 一行日志（与 event detail 同串）；旧 dns_probe_fail /
#        dns_probe_fallback detail 与事件顺序不变；
#      - 字段：dns_probe/dns_fails/state/pid/recvq/wchan/rchar/wchar/syscr/syscw/load1/load5/load15/
#        memavail/dnslog/dnslog_tail/dns_up/fail_open/dns_failover/vpn/probe_ts；
#      - fake ss Recv-Q=0 → recvq=0（可与 recvq=- 区分：Recv-Q=0 静默挂死样本）；
#      - dnslog_tail：最后 1–3 条非空 query/reply 行，空白压 "_"，"|" 连接，>160 字节取末尾；
#      - 缺失/坏文件一律 "-"，且不影响首败计数/hint/2-strike；
#      - 非首次失败、grace 内、看门狗重启中也都不写 context；T 首败仍立即 pending（行为不变）。
#   2) 源码契约：新事件/日志名、旧 dns_probe_fail detail、2-strike/冷却默认值未改。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_probe_ctx.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

STAB="$ROOT/tools/stabilityd.sh"
STAB_SRC=$(cat "$STAB")
fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { # haystack needle label（与 test_dns_single 同风格）
  case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2] in: $(printf '%s' "$1" | head -c 400))" ;; esac
}

# state_get（stabilityd 通过 tools/state.sh 读 net.json）；仅取纯函数，不 source 主循环。
eval "$(fn "$ROOT/tools/state.sh" state_get)"
# 只抽取 1.95 上下文 helpers + dns_probe_failed 依赖的纯函数（测试不启动主循环）。
for _ctxfn in dns_ctx_token dns_ctx_pid dns_ctx_proc_state dns_ctx_proc_wchan \
              dns_ctx_proc_io dns_ctx_loadavg dns_ctx_memavail dns_ctx_dnslog_bytes \
              dns_ctx_dnslog_tail dns_ctx_netjson dns_probe_fail_context \
              dns_udp_recvq dns5353_stopped dns_restart_claim dns_probe_failed; do
  eval "$(fn "$STAB" "$_ctxfn")"
done

EV_LOG="$WORK/events.log"
LOG_FILE="$WORK/log.txt"
: > "$EV_LOG"; : > "$LOG_FILE"
log() { printf '%s\n' "$*" >> "$LOG_FILE"; }
event() { printf '%s|%s\n' "$1" "${2:-}" >> "$EV_LOG"; }

# fake ss：dns_udp_recvq 的输入（置空即模拟 ss 无输出/不可读 → recvq=-）。
SS_OUT=""
ss() { printf '%s\n' "$SS_OUT"; }

use_fixture() { # $1=workdir（含 ah_net/ah_state/proc）
  NETMON_DIR="$1/ah_net"
  AH_STATE_DIR="$1/ah_state"
  PROC="$1/proc"
  DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
  DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"
  DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"
}

reset_vars() {
  DNS_PROBE_STATE=unknown
  DNS_PROBE_FAILS=0
  DNS_PROBE_OKS=0
  DNS_PROBE_HINT=0
  DNS_RESTART_PENDING=0
  DNS_GRACE_UNTIL=0
  DNS_RESTART_GRACE=5
  LAST_DNS_RESTART=0
  LAST_DNS_FO_RESTART=0
  LAST_DNS_OK_LOG=0
  DNS_PROBE_NAME=one.one.one.one
  ALIAS=192.168.1.1
  DNS_HINT_AFTER=1
  DNS_RESTART_AFTER=2
  DNS_RESTART_COOLDOWN=30
  DNS_FO_DEBOUNCE=3
  DNS_FALLBACK_AFTER=3
  DNS_FALLBACK_TTL=120
  DNS_FALLBACK=223.5.5.5
  DNS_ANSWER="1.1.1.1 1.0.0.1"
  DNS_RESTART_CLAIM_WINDOW=3
  : > "$EV_LOG"
  : > "$LOG_FILE"
}

# ============================================================================
# 1. 完整 fake：S 状态 + Recv-Q=0 + dns.log tail + net.json
# ============================================================================
echo "== 1. 首次失败上下文（recvq=0 静默挂死样本 + dnslog_tail + net.json）=="
A="$WORK/full"
mkdir -p "$A/ah_net" "$A/ah_state" "$A/proc/4242"
printf '4242\n' > "$A/ah_net/dns.pid"
printf '%s (dnsmasq) S 1 1 1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 1 100 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n' '4242' > "$A/proc/4242/stat"
printf 'wait_woken\n' > "$A/proc/4242/wchan"
printf 'rchar: 111\nwchar: 222\nsyscr: 3\nsyscw: 4\nread_bytes: 99\nwrite_bytes: 88\n' > "$A/proc/4242/io"
printf '9.42 9.91 10.00 2/1234 5678\n' > "$A/proc/loadavg"
printf 'MemTotal: 8000000 kB\nMemFree: 100000 kB\nMemAvailable: 5464208 kB\n' > "$A/proc/meminfo"
cat > "$A/ah_net/dns.log" <<'EOF'
dnsmasq: started, version 2.93
dnsmasq: query[A] one.one.one.one from 192.168.1.1
dnsmasq: forwarded one.one.one.one to 198.19.255.254
dnsmasq: reply one.one.one.one is 1.1.1.1
dnsmasq: query[A]   a.example   from 192.168.1.1
dnsmasq[999]: reply a.example is 1.2.3.4
dnsmasq: cached a.example is 1.2.3.4
dnsmasq: query[AAAA] b.example from 192.168.1.1
EOF
printf '%s\n' '{"v":1,"ts":1797664200,"dns_probe":"ok","dns_fails":"0","dns_up":"1","fail_open":"0","dns_failover":"0","vpn":"up","probe_ts":"1797664199"}' > "$A/ah_state/net.json"
use_fixture "$A"
SS_OUT='UNCONN 0 0 0.0.0.0:5353 0.0.0.0:*
UNCONN 0 0 192.168.1.1:5353 0.0.0.0:*'
reset_vars
DNSLOG_BYTES_A=$(wc -c < "$A/ah_net/dns.log" | tr -d ' \t\r\n')
TAIL_A='dnsmasq:_query[A]_a.example_from_192.168.1.1|dnsmasq[999]:_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1'
WANT_A="dns_probe=fail dns_fails=1 state=S pid=4242 recvq=0 wchan=wait_woken rchar=111 wchar=222 syscr=3 syscw=4 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=$DNSLOG_BYTES_A dnslog_tail=$TAIL_A dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664199"

t_eq "$(dns_udp_recvq)" "0" "fake ss：192.168.1.1:5353 Recv-Q=0 → dns_udp_recvq 返回 0"
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|1|0|0" "首败：fails=1 / hint=1 / 不重启（2-strike 不变）"
t_eq "$(sed -n '1p' "$EV_LOG")" "dns_probe_fail|one.one.one.one" "首败第 1 条仍是旧 dns_probe_fail（detail 未改）"
t_eq "$(sed -n '2p' "$EV_LOG")" "dns_probe_fail_context|$WANT_A" "首败第 2 条为新事件 dns_probe_fail_context（21 字段/顺序精确）"
t_eq "$(sed -n '3p' "$EV_LOG")" "dns_probe_fallback|one.one.one.one" "第 3 条仍为旧 dns_probe_fallback（后续逻辑未改）"
t_eq "$(wc -l < "$EV_LOG" | tr -d ' \t\r\n')" "3" "首败事件 = 旧 2 条 + 新 1 条"
t_eq "$(sed -n '1p' "$LOG_FILE")" "⚠ dns_probe_fail: ctx $WANT_A" "首败日志第 1 行为 ctx（+ 一行日志，与 event detail 同串）"
has "$(cat "$LOG_FILE")" "dns_hint=1 (diagnostic only" "既有 hint 日志仍在（判定逻辑未改）"
t_eq "$(grep -c '^⚠ dns_probe_fail: ctx ' "$LOG_FILE")" "1" "ctx 日志只写一行"
t_eq "$(printf '%s' "$WANT_A" | awk '{print NF}')" "21" "context detail = 21 个空格分隔单 token 字段"
t_eq "$(printf '%s' "$WANT_A" | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="recvq") print a[2]}}')" "0" "recvq=0 是有效读数（Recv-Q=0 静默挂死样本；不是缺失）"
t_eq "$(printf '%s' "$WANT_A" | awk '{for(i=1;i<=NF;i++){split($i,a,"="); if(a[1]=="dnslog_tail") print a[2]}}')" "$TAIL_A" "dnslog_tail 只取最后 3 条 query/reply 行（含 dnsmasq[pid]）"
case "$TAIL_A" in
  *cached*|*forwarded*|*started*) t_bad "dnslog_tail 不应含 cached/forwarded/started: $TAIL_A" ;;
  *) t_ok "dnslog_tail 排除 cached/forwarded/started，多条用 | 连接（单 token）" ;;
esac
has "$(sed -n '2p' "$EV_LOG")" "dns_probe=fail dns_fails=1 state=S pid=4242 recvq=0 wchan=wait_woken rchar=111 wchar=222 syscr=3 syscw=4 " "首败内存态 dns_probe=fail 与 proc/io 字段"
has "$(sed -n '2p' "$EV_LOG")" " dnslog=$DNSLOG_BYTES_A dnslog_tail=$TAIL_A dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664199" "dnslog bytes/tail + net.json 字段（来自上一拍快照）"

# 第二次失败：仍按旧 2-strike/冷却重启；不再写 context。
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1002" "第二次失败：仍 2-strike+冷却后请求重启（阈值不变）"
t_eq "$(grep -c '^dns_probe_fail|' "$EV_LOG")" "1" "dns_probe_fail 仍只在首败写一次"
t_eq "$(grep -c '^dns_probe_fail_context|' "$EV_LOG")" "1" "非首次失败不再写 dns_probe_fail_context"
t_eq "$(grep -c '^dns_probe_restart|' "$EV_LOG")" "1" "第二次失败仍发 dns_probe_restart（旧语义）"
t_eq "$(grep -c '^⚠ dns_probe_fail: ctx ' "$LOG_FILE")" "1" "ctx 日志不重复"
if [ ! -f "$DNS_FORCE_FB" ]; then t_ok "首对失败（fails=2<3）仍不写 dns.force_fb（fallback 阈值不变）"; else t_bad "不应在 fails=2 写 dns.force_fb"; fi

# ============================================================================
# 2. 全缺失：所有字段 "-"；recvq=- 不是 0
# ============================================================================
echo "== 2. 全缺失/不可读：一律 '-'（recvq 不可读 ≠ 0）=="
B="$WORK/missing"
mkdir -p "$B/ah_net" "$B/ah_state" "$B/proc"
use_fixture "$B"
SS_OUT=""
reset_vars
dns_probe_failed 2000
WANT_B="dns_probe=fail dns_fails=1 state=- pid=- recvq=- wchan=- rchar=- wchar=- syscr=- syscw=- load1=- load5=- load15=- memavail=- dnslog=- dnslog_tail=- dns_up=- fail_open=- dns_failover=- vpn=- probe_ts=-"
t_eq "$(sed -n '2p' "$EV_LOG")" "dns_probe_fail_context|$WANT_B" "全缺失 → 21 字段全部 '-'（recvq=-，明确不是 recvq=0）"
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_STATE|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "1|fail|1|0" "上下文全失败仍正常计数/hint/不重启"
t_eq "$(sed -n '1p' "$LOG_FILE")" "⚠ dns_probe_fail: ctx $WANT_B" "全缺失时仍写一行 ctx 日志"
t_eq "$(grep -c '^dns_probe_fail|' "$EV_LOG")" "1" "旧 dns_probe_fail 事件仍写"
t_eq "$(grep -c '^dns_probe_fail_context|' "$EV_LOG")" "1" "新事件仍写"
t_eq "$(printf '%s' "$WANT_B" | awk '{print NF}')" "21" "全缺失 detail 仍为 21 个单 token 字段"

# ============================================================================
# 3. 部分坏/缺：逐字段回退；recvq=2048 保留；comm 含 ')'/空格仍能取到 state
# ============================================================================
echo "== 3. 部分坏/缺逐字段回退（state/io/loadavg/net.json/dns.log）=="
C="$WORK/partial"
mkdir -p "$C/ah_net" "$C/ah_state" "$C/proc/4242"
printf '4242\n' > "$C/ah_net/dns.pid"
printf '%s (dns (m) x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n' '4242' > "$C/proc/4242/stat"
printf '\n' > "$C/proc/4242/wchan"
printf 'rchar: bad\nwchar: 55\nsyscr: 7\nsyscw: -1\nread_bytes: 99\n' > "$C/proc/4242/io"
printf '1.00 2.00\n' > "$C/proc/loadavg"
printf 'MemTotal: 1 kB\nMemFree: 2 kB\n' > "$C/proc/meminfo"
printf 'dnsmasq: started, version 2.93\ndnsmasq: cached a.example is 1.2.3.4\n' > "$C/ah_net/dns.log"
printf '%s\n' '{"v":1,"ts":1,"dns_probe":"ok","dns_up":"1","fail_open":"0","vpn":"up"}' > "$C/ah_state/net.json"
use_fixture "$C"
SS_OUT='UNCONN 2048 0 192.168.1.1:5353 0.0.0.0:* users:(("dnsmasq",pid=4242,fd=5))'
reset_vars
DNSLOG_BYTES_C=$(wc -c < "$C/ah_net/dns.log" | tr -d ' \t\r\n')
WANT_C="dns_probe=fail dns_fails=1 state=S pid=4242 recvq=2048 wchan=- rchar=- wchar=55 syscr=7 syscw=- load1=- load5=- load15=- memavail=- dnslog=$DNSLOG_BYTES_C dnslog_tail=- dns_up=1 fail_open=0 dns_failover=- vpn=up probe_ts=-"
t_eq "$(dns_udp_recvq)" "2048" "fake ss Recv-Q=2048 → dns_udp_recvq 返回 2048"
dns_probe_failed 3000
t_eq "$(sed -n '2p' "$EV_LOG")" "dns_probe_fail_context|$WANT_C" "部分坏/缺：仅坏字段 '-'；recvq=2048/comm 含 ')' 的 state=S 正常"
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING" "1|1|0" "部分坏字段不影响首败语义"

# ============================================================================
# 4. dns_ctx_dnslog_tail 边界：最后 1–3 条、空白压缩、>160 取末尾、空/缺/无匹配
# ============================================================================
echo "== 4. dnslog_tail：最后 1–3 条 / 压缩 / 截断 160 / 空缺 =="
T="$WORK/tail"
mkdir -p "$T/ah_net"
NETMON_DIR="$T/ah_net"
printf '%s\n' \
  'dnsmasq: query[A] old.example from 192.168.1.1' \
  'dnsmasq: reply old.example is 1.1.1.1' \
  'noise line' \
  'dnsmasq: forwarded new.example to 198.19.255.254' \
  'dnsmasq: cached new.example is 2.2.2.2' > "$T/ah_net/dns.log"
printf 'dnsmasq: query[A]\ttab.example   from 192.168.1.1\n' >> "$T/ah_net/dns.log"
printf '%s\n' 'dnsmasq[7]: reply tab.example is 2.2.2.2' 'dnsmasq: query[AAAA] last.example from 192.168.1.1' >> "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" 'dnsmasq:_query[A]_tab.example_from_192.168.1.1|dnsmasq[7]:_reply_tab.example_is_2.2.2.2|dnsmasq:_query[AAAA]_last.example_from_192.168.1.1' "取最后 3 条 query/reply；tab/多空格→_；forwarded/cached/noise 排除"
case "$(dns_ctx_dnslog_tail)" in
  *' '*|*'	'*|*'  '*|*'
'*) t_bad "dnslog_tail 必须是单 token（无空白/换行）" ;;
  *) t_ok "dnslog_tail 是单 token（无空白/换行）" ;;
esac

# 单条 / CRLF
printf 'dnsmasq: query[A] solo.example from 192.168.1.1\n' > "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" 'dnsmasq:_query[A]_solo.example_from_192.168.1.1' "仅 1 条 query 时只输出该条（无 |）"
printf 'dnsmasq: query[A] crlf.example from 192.168.1.1\r\n' > "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" 'dnsmasq:_query[A]_crlf.example_from_192.168.1.1' "CRLF 的 \\r 不进入 token"

# 超过 160 字节：只保留末尾 160 字节（最新），保证单 token
awk 'BEGIN { a=""; b=""; for (i=0;i<120;i++) { a=a "a"; b=b "b" } print "dnsmasq: query[A] " a ".example from 192.168.1.1"; print "dnsmasq: reply " b ".example is 1.2.3.4" }' > "$T/ah_net/dns.log"
FULL_LONG=$(awk 'BEGIN { a=""; b=""; for (i=0;i<120;i++) { a=a "a"; b=b "b" } printf "dnsmasq:_query[A]_%s.example_from_192.168.1.1|dnsmasq:_reply_%s.example_is_1.2.3.4", a, b }')
LONG_GOT=$(dns_ctx_dnslog_tail)
t_eq "$(printf '%s' "$LONG_GOT" | wc -c | tr -d ' \t\r\n')" "160" "超 160 字节 → 截为 160 字节"
t_eq "$LONG_GOT" "$(printf '%s' "$FULL_LONG" | tail -c 160)" "截断保留末尾 160 字节（最新 query/reply）"
case "$LONG_GOT" in *' '*|*'	'*|*'
'*) t_bad "截断后仍是单 token" ;; *) t_ok "截断后仍是单 token" ;; esac

# 空 / 缺 / 无匹配 → "-"
: > "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" "-" "空 dns.log → dnslog_tail=-"
printf 'dnsmasq: started\ndnsmasq: forwarded a.example to 1.2.3.4\ndnsmasq: cached a.example is 1.2.3.4\n' > "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" "-" "无 query/reply 行 → dnslog_tail=-"
rm -f "$T/ah_net/dns.log"
t_eq "$(dns_ctx_dnslog_tail)" "-" "缺 dns.log → dnslog_tail=-"

# ============================================================================
# 5. 只在首次计数失败写 context：grace / 看门狗重启中 / T 首败
# ============================================================================
echo "== 5. 只在首次计数失败写 context（grace/看门狗忽略不写；T 仍立即）=="
D="$WORK/guards"
mkdir -p "$D/ah_net" "$D/ah_state" "$D/proc"
use_fixture "$D"
SS_OUT='UNCONN 0 0 192.168.1.1:5353 0.0.0.0:*'
reset_vars
DNS_GRACE_UNTIL=5000
dns_probe_failed 4999
t_eq "$(wc -l < "$EV_LOG" | tr -d ' \t\r\n')" "0" "grace 内失败：不计数、不写任何事件（含 context）"
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_STATE" "0|unknown" "grace 内探针状态不变"
DNS_GRACE_UNTIL=0
NOW_REAL=$(date +%s)
printf '%s\n' "$NOW_REAL" > "$DNS_WATCH_RESTART"
dns_probe_failed "$NOW_REAL"
t_eq "$(wc -l < "$EV_LOG" | tr -d ' \t\r\n')" "0" "看门狗重启中（<4s）失败：不计数、不写 context"
rm -f "$DNS_WATCH_RESTART"

# T 状态首败：仍无视 2-strike/冷却立即 pending；同样记录 state=T 的 context。
reset_vars
rm -f "$DNS_RESTART_REQ"
mkdir -p "$D/proc/4242"
printf '4242 (dnsmasq) T 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n' > "$D/proc/4242/stat"
printf '4242\n' > "$D/ah_net/dns.pid"
LAST_DNS_RESTART=999999999
dns_probe_failed 7000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|1|7000" "T 首败：仍无视 2-strike/冷却立即 pending（行为不变）"
t_eq "$(grep -c '^dns_probe_fail_context|' "$EV_LOG")" "1" "T 首败同样写一次 dns_probe_fail_context"
has "$(sed -n '2p' "$EV_LOG")" "state=T pid=4242 recvq=0 " "T 首败 context：state=T / pid / recvq=0"
has "$(sed -n '2p' "$EV_LOG")" "dns_probe=fail dns_fails=1 " "T 首败 context：dns_probe=fail dns_fails=1"
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null || true)" "" "T 冻结仍不写 force_fb（未改）"

# ============================================================================
# 6. 源码契约：新事件/日志/字段顺序、旧 detail、2-strike/冷却默认值未改
# ============================================================================
echo "== 6. 源码契约（stabilityd）=="
has "$STAB_SRC" 'dns_probe_fail_context()' "定义 dns_probe_fail_context()"
has "$STAB_SRC" 'event dns_probe_fail_context "$_detail"' "写新事件 dns_probe_fail_context"
has "$STAB_SRC" 'log "⚠ dns_probe_fail: ctx $_detail"' "写一行 ctx 日志（与 event 同串）"
has "$STAB_SRC" '[ "$DNS_PROBE_FAILS" = 1 ] && event dns_probe_fail "$DNS_PROBE_NAME"' "旧 dns_probe_fail 事件/detail 未改"
has "$STAB_SRC" 'if [ "$DNS_PROBE_FAILS" = 1 ]; then' "仅首败调用 context（DNS_PROBE_FAILS=1）"
has "$STAB_SRC" 'recvq=$_q wchan=$_wchan rchar=$_rchar wchar=$_wchar syscr=$_syscr syscw=$_syscw' "字段顺序：recvq→wchan→io（单行 key=value）"
has "$STAB_SRC" 'dnslog=$_dlg dnslog_tail=$_dtail dns_up=$(dns_ctx_netjson dns_up) fail_open=$(dns_ctx_netjson fail_open) dns_failover=$(dns_ctx_netjson dns_failover) vpn=$(dns_ctx_netjson vpn) probe_ts=$(dns_ctx_netjson probe_ts)' "dnslog_tail 与 net.json 字段顺序"
has "$STAB_SRC" 'DNS_RESTART_AFTER=${DNS_RESTART_AFTER:-2}' "2-strike 默认值未改"
has "$STAB_SRC" 'DNS_RESTART_COOLDOWN=${DNS_RESTART_COOLDOWN:-30}' "冷却默认值未改"
has "$STAB_SRC" 'DNS_FALLBACK_AFTER=${DNS_FALLBACK_AFTER:-3}' "fallback 阈值未改"

t_summary
