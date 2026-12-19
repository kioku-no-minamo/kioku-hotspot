#!/system/bin/sh
# tests/test_shang_correlate.sh —— S-hang 关联报告 tools/shang-correlate.sh（离线，1.96；1.97 加 --probe-fails）
# 覆盖：静态/用法/参数校验、自然/测试/T、recvq/pid、context 缺失、dnslog_tail 最后 query 域名、
#       前 45s 最近 dns-rtt / dns-rtt-direct 样本（边界 45/46s、同秒、未来样本、旧 7 列、extras、
#       base/extras/direct ge200 含 200/199/rc!=0）、随后 10s force_fb（同 ts 先写出）/dns_proxy_start
#       （+10 含 / +11 不含）、汇总数字、--last/--since/--until/--test-window/--top、--date/--events、
#       缺文件/空文件/坏行/CRLF、只读不改文件、无 grep-q 管道/无 strftime。
#       1.97：--probe-fails 分节（dns_probe_fail + dns_probe_fail_context 配对/recvq=0 vs -/tail/
#       2-strike·restart/fallback/upstream_fallback/proxy_start/dns_probe_ok 恢复/汇总；无 probe_fail 时旧输出不变）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_shang.$$"
rm -rf "$WORK"; mkdir -p "$WORK/state" "$WORK/net" "$WORK/out" "$WORK/empty" "$WORK/mini"
trap 'rm -rf "$WORK"' EXIT INT TERM
S="$ROOT/tools/shang-correlate.sh"
SRC=$(cat "$S")
EV="$WORK/state/events-2026-12-19.jsonl"
RTT="$WORK/net/dns-rtt.tsv"
DIR="$WORK/net/dns-rtt-direct.tsv"

# ---------------------------------------------------------------- 主夹具 ----
# 测试窗口 [1797610300,1797610600]（2026-12-19 00:11:40–00:16:40 本地）：1 条低阈值压测样本。
# 自然 S-hang 7 条（含 1 条无 context 的老事件、1 条无 context 的 512B 事件）；T 1 条。
# RTT/direct 夹具覆盖：45s 边界、46s 排除、未来样本排除、窗口内取最新、同秒取最新、
# extras 199 不计 / 200 与 1000/1 计、direct primary 跳过（127.0.0.1）、ctrl 关闭/同刻正常。
cat > "$EV" <<'EOF'
{"v":1,"ts":1797610405,"event":"dns_stopped_watch","detail":"recvq=512B/4checks (S-hang?) pid=9001"}
{"v":1,"ts":1797610405,"event":"dns_watch_context","detail":"pid=9001 state=S wchan=wait_woken rchar=1 wchar=2 syscr=3 syscw=4 load1=8.00 load5=8.00 load15=8.00 memavail=5000000 dnslog=100 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797610400 dnslog_tail=dnsmasq:_query[A]_test.example_from_192.168.1.1"}
{"v":1,"ts":1797610407,"event":"dns_proxy_start","detail":"pid=9002 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797664104,"event":"dns_stopped_watch","detail":"recvq=9216B/4checks (S-hang?) pid=12181"}
{"v":1,"ts":1797664106,"event":"dns_proxy_start","detail":"pid=18266 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797665000,"event":"dns_stopped_watch","detail":"recvq=2304B/4checks (S-hang?) pid=23991"}
{"v":1,"ts":1797665000,"event":"dns_watch_context","detail":"pid=23991 state=S wchan=wait_woken rchar=111 wchar=222 syscr=3 syscw=4 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=352 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664990 dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_query[A]_config.immersivetranslate.com_from_10.119.89.207"}
{"v":1,"ts":1797665002,"event":"dns_proxy_start","detail":"pid=24001 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797665100,"event":"dns_upstream_fallback","detail":"ttl=120 reason=shang_burst"}
{"v":1,"ts":1797665100,"event":"dns_stopped_watch","detail":"recvq=1024B/4checks (S-hang?) pid=11221"}
{"v":1,"ts":1797665100,"event":"dns_watch_context","detail":"pid=11221 state=S wchan=wait_woken rchar=333 wchar=444 syscr=5 syscw=6 load1=9.10 load5=9.20 load15=9.30 memavail=5460000 dnslog=999 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797665090 dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_query[A]_ai.immersivetranslate.com_from_10.119.89.207"}
{"v":1,"ts":1797665103,"event":"dns_proxy_start","detail":"pid=11300 engine=dnsmasq upstream=223.5.5.5 fallback=none"}
{"v":1,"ts":1797665200,"event":"dns_stopped_watch","detail":"recvq=4096B/4checks (S-hang?) pid=13001"}
{"v":1,"ts":1797665200,"event":"dns_watch_context","detail":"pid=13001 state=S wchan=wait_woken rchar=10 wchar=20 syscr=1 syscw=2 load1=9.11 load5=9.12 load15=9.13 memavail=5450000 dnslog=1000 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797665190 dnslog_tail=dnsmasq:_query[AAAA]_b.example_from_192.168.1.1|dnsmasq:_reply_b.example_is_1.2.3.4"}
{"v":1,"ts":1797665300,"event":"dns_stopped_watch","detail":"state=T pid=4242"}
{"v":1,"ts":1797665300,"event":"dns_watch_context","detail":"pid=4242 state=T wchan=0 rchar=5 wchar=6 syscr=7 syscw=8 load1=10.00 load5=10.00 load15=10.00 memavail=5464208 dnslog=200 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797665290 dnslog_tail=dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1|dnsmasq:_reply_one.one.one.one_is_1.1.1.1|dnsmasq:_reply_one.one.one.one_is_1.0.0.1"}
{"v":1,"ts":1797665302,"event":"dns_proxy_start","detail":"pid=4250 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797665350,"event":"dns_upstream_switch","detail":"fail_open=1"}
{"v":1,"ts":1797665400,"event":"dns_stopped_watch","detail":"recvq=2048B/4checks (S-hang?) pid=13991"}
{"v":1,"ts":1797665400,"event":"dns_watch_context","detail":"pid=13991 state=S wchan=wait_woken rchar=30 wchar=40 syscr=3 syscw=4 load1=9.30 load5=9.40 load15=9.50 memavail=5440000 dnslog=2000 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797665390 dnslog_tail=_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1|dnsmasq:_query[A]_c.example_from_10.0.0.1"}
{"v":1,"ts":1797665410,"event":"dns_proxy_start","detail":"pid=14000 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797665411,"event":"dns_upstream_fallback","detail":"ttl=120 reason=shang_burst"}
{"v":1,"ts":1797665500,"event":"dns_stopped_watch","detail":"recvq=512B/4checks (S-hang?) pid=7777"}
{"v":1,"ts":1797665511,"event":"dns_upstream_fallback","detail":"ttl=120 reason=shang_burst"}
{"v":1,"ts":1797665511,"event":"dns_proxy_start","detail":"pid=7700 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797665600,"event":"dns_stopped_watch","detail":"recvq=3072B/4checks (S-hang?) pid=15001"}
{"v":1,"ts":1797665600,"event":"dns_watch_context","detail":"pid=15001 state=S wchan=wait_woken rchar=50 wchar=60 syscr=5 syscw=6 load1=9.50 load5=9.60 load15=9.70 memavail=5400000 dnslog=300 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797665590 dnslog_tail=dnsmasq:_query[A]_www.google.com_from_192.168.1.1|dnsmasq:_reply_www.google.com_is_142.250.0.1|dnsmasq:_query[A]_config.immersivetranslate.com_from_10.119.89.207"}
{"v":1,"ts":1797665700,"event":"dns_upstream_fallback","detail":"ttl=120"}
{"v":1,"ts":1797665702,"event":"dns_proxy_start","detail":"pid=16000 engine=dnsmasq upstream=223.5.5.5 fallback=none"}
EOF

printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\n' > "$RTT"
printf '1797664960\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797664980\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=718/0;www.google.com=22/0;www.youtube.com=21/0\n' >> "$RTT"
printf '1797665054\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=1000/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665055\t198.19.255.254\t223.5.5.5\t10\t0\t50\t0\twww.msftconnecttest.com=20/0;www.google.com=199/0;www.youtube.com=21/0\n' >> "$RTT"
printf '1797665154\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=1000/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665201\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=999/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665290\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665380\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=1000/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665400\t198.19.255.254\t223.5.5.5\t250\t0\t50\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665455\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\n' >> "$RTT"
printf '1797665580\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\n' >> "$RTT"

printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n' > "$DIR"
printf '1797664970\t198.19.255.254\t21\t0\twww.msftconnecttest.com=659/0;www.google.com=310/0;www.youtube.com=20/0\t223.5.5.5\t51\t0\twww.msftconnecttest.com=58/0;www.google.com=43/0;www.youtube.com=46/0\n' >> "$DIR"
printf '1797665055\t198.19.255.254\t21\t0\twww.msftconnecttest.com=1000/1;www.google.com=22/0;www.youtube.com=20/0\t223.5.5.5\t52\t0\twww.msftconnecttest.com=55/0;www.google.com=50/0;www.youtube.com=48/0\n' >> "$DIR"
printf '1797665154\t198.19.255.254\t20\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\t223.5.5.5\t50\t0\twww.msftconnecttest.com=50/0;www.google.com=50/0;www.youtube.com=50/0\n' >> "$DIR"
printf '1797665170\t127.0.0.1\t-\t-\t\t223.5.5.5\t50\t0\twww.msftconnecttest.com=55/0;www.google.com=52/0;www.youtube.com=48/0\n' >> "$DIR"
printf '1797665201\t198.19.255.254\t20\t0\twww.msftconnecttest.com=999/0;www.google.com=20/0;www.youtube.com=20/0\t223.5.5.5\t50\t0\twww.msftconnecttest.com=50/0;www.google.com=50/0;www.youtube.com=50/0\n' >> "$DIR"
printf '1797665290\t198.19.255.254\t20\t0\twww.msftconnecttest.com=21/0;www.google.com=20/0;www.youtube.com=20/0\t223.5.5.5\t50\t0\twww.msftconnecttest.com=51/0;www.google.com=52/0;www.youtube.com=53/0\n' >> "$DIR"
printf '1797665399\t198.19.255.254\t200\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\t223.5.5.5\t55\t0\twww.msftconnecttest.com=50/0;www.google.com=50/0;www.youtube.com=50/0\n' >> "$DIR"
printf '1797665455\t198.19.255.254\t20\t0\twww.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0\t-\t-\t-\t\n' >> "$DIR"
printf '1797665580\t223.5.5.5\t50\t0\twww.msftconnecttest.com=199/0;www.google.com=20/0;www.youtube.com=20/0\t-\t-\t-\t\n' >> "$DIR"

# 只读基线（所有运行结束后再比对）。
BEFORE_LIST=$(ls -A "$WORK/state" "$WORK/net")
BEFORE_EV=$(cat "$EV"); BEFORE_RTT=$(cat "$RTT"); BEFORE_DIR=$(cat "$DIR")
BEFORE_SZ_EV=$(wc -c < "$EV" | tr -d ' '); BEFORE_SZ_RTT=$(wc -c < "$RTT" | tr -d ' '); BEFORE_SZ_DIR=$(wc -c < "$DIR" | tr -d ' ')

export AH_STATE_DIR="$WORK/state" AH_NET_DIR="$WORK/net"
RC=0
run_to() { # $1=输出前缀；其余参数透传；无 stdout/stderr 泄漏
  _o=$1; shift
  sh "$S" "$@" >"$_o" 2>"$_o.err"
  RC=$?
}
block_for() { # $1=输出文件 $2=ts
  awk -v t="$2" '
    /^event=/ {
      if (index($0, " ts=" t " ") > 0) { on = 1; print; next }
      else if (on) exit
    }
    on { if ($0 == "") exit; print }
  ' "$1"
}
summary_for() { awk '/^# --- summary ---$/{ on = 1; next } on { print }' "$1"; }
count_events() { awk '/^event=/{ n++ } END { print n + 0 }' "$1"; }
count_line_prefix() { awk -v p="$2" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$1"; }
pblock_for() { # $1=输出文件 $2=ts（probe-fail 分节里的块，从 probe_fail=k/N 到空行）
  awk -v t="$2" '
    /^probe_fail=[0-9]+\/[0-9]+ / {
      if (index($0, " ts=" t " ") > 0) { on = 1; print; next }
      else if (on) exit
    }
    on { if ($0 == "") exit; print }
  ' "$1"
}
pcount_blocks() { awk '/^probe_fail=[0-9]+\/[0-9]+ /{ n++ } END { print n + 0 }' "$1"; }
pf_summary_for() { awk '/^# --- probe-fail summary ---$/{ on = 1; next } on { print }' "$1"; }
old_prefix_for() { awk '/^# --- probe-fails ---$/{ exit } { print }' "$1"; }

# ============================================================================
echo "== 1. 静态 / 用法 / 参数校验 =="
sh -n "$S" 2>/dev/null; t_eq "$?" "0" "shang-correlate.sh 语法正确"
HELP=$(sh "$S" --help 2>&1)
t_contains "shang-correlate.sh [--date YYYY-MM-DD | --events FILE]" "$HELP" "help 给用法"
t_contains "--date YYYY-MM-DD" "$HELP" "help 说明 --date"
t_contains "--events FILE" "$HELP" "help 说明 --events"
t_contains "--rtt FILE" "$HELP" "help 说明 --rtt"
t_contains "--direct FILE" "$HELP" "help 说明 --direct"
t_contains "--since TS" "$HELP" "help 说明 --since"
t_contains "--until TS" "$HELP" "help 说明 --until"
t_contains "--last N" "$HELP" "help 说明 --last"
t_contains "--test-window START-END" "$HELP" "help 说明 --test-window"
t_contains "--top N" "$HELP" "help 说明 --top"
t_contains "dns-rtt-direct.tsv" "$HELP" "help 说明 direct 输入"
t_contains "dnslog_tail" "$HELP" "help 说明 dnslog_tail"
t_contains "force_fb" "$HELP" "help 说明 force_fb"
t_contains "dns_proxy_start" "$HELP" "help 说明 dns_proxy_start"
t_contains "只读" "$HELP" "help 声明只读"
t_contains "[--probe-fails]" "$HELP" "help 给出 --probe-fails 用法"
t_contains "--probe-fails" "$HELP" "help 说明 --probe-fails"
t_contains "dns_probe_fail_context" "$HELP" "help 说明 dns_probe_fail_context"
t_contains "recvq_zero" "$HELP" "help 说明 recvq_zero（0 有效 / - 不可读）"
t_contains "dns_probe_restart" "$HELP" "help 说明 dns_probe_restart"
t_contains "dns_upstream_fallback" "$HELP" "help 说明 dns_upstream_fallback"
t_contains "dns_probe_ok" "$HELP" "help 说明 dns_probe_ok"

t_not_contains "grep" "$SRC" "脚本完全不使用 grep（无 grep -q/-m 早退管道）"
t_not_contains "| head" "$SRC" "无 | head 早退管道"
t_not_contains "strftime" "$SRC" "不依赖 gawk strftime"
t_not_contains "rm -f" "$SRC" "无 rm -f（只读）"
t_not_contains "mkdir -p" "$SRC" "无 mkdir -p（只读）"
t_not_contains "mv -f" "$SRC" "无 mv -f（只读）"
t_contains "date -d" "$SRC" "用 date -d @ts 输出本地时间"
t_contains "getline line < evPath" "$SRC" "events 用 awk getline 全量读取"
t_contains "getline line < rttPath" "$SRC" "dns-rtt 用 awk getline 全量读取"
t_contains "getline line < dirPath" "$SRC" "dns-rtt-direct 用 awk getline 全量读取"
t_contains "PROBE_FAILS" "$SRC" "源码含 --probe-fails 开关"
t_contains "dns_probe_fail_context" "$SRC" "源码解析 dns_probe_fail_context"
t_contains "recvq_zero=" "$SRC" "源码输出 recvq_zero"
t_contains "probe_fail_total=" "$SRC" "源码输出 probe_fail_* 汇总"

sh "$S" --date >/dev/null 2>&1; t_eq "$?" "2" "--date 缺参数 rc=2"
sh "$S" --date bad >/dev/null 2>&1; t_eq "$?" "2" "--date 非法 rc=2"
sh "$S" --events >/dev/null 2>&1; t_eq "$?" "2" "--events 缺参数 rc=2"
sh "$S" --date 2026-12-19 --events "$EV" >/dev/null 2>&1; t_eq "$?" "2" "--date 与 --events 互斥 rc=2"
sh "$S" --last 0 >/dev/null 2>&1; t_eq "$?" "2" "--last 0 非法 rc=2"
sh "$S" --last x >/dev/null 2>&1; t_eq "$?" "2" "--last 非数字 rc=2"
sh "$S" --since abc >/dev/null 2>&1; t_eq "$?" "2" "--since 非数字 rc=2"
sh "$S" --until -1 >/dev/null 2>&1; t_eq "$?" "2" "--until 负数 rc=2"
sh "$S" --test-window 5-3 >/dev/null 2>&1; t_eq "$?" "2" "--test-window start>end rc=2"
sh "$S" --test-window abc >/dev/null 2>&1; t_eq "$?" "2" "--test-window 非法 rc=2"
sh "$S" --top -1 >/dev/null 2>&1; t_eq "$?" "2" "--top 负数 rc=2"
sh "$S" --bogus >/dev/null 2>&1; t_eq "$?" "2" "未知参数 rc=2"

# ============================================================================
echo "== 2. 主夹具（--date + --test-window） =="
MAIN="$WORK/out/main"
run_to "$MAIN" --date 2026-12-19 --test-window 1797610300-1797610600
t_eq "$RC" "0" "主夹具 rc=0"
t_eq "$(wc -c < "$MAIN.err" | tr -d ' ')" "0" "主夹具 stderr 为空"
OUT=$(cat "$MAIN"); SUM=$(summary_for "$MAIN")
t_eq "$(count_events "$MAIN")" "9" "9 个 dns_stopped_watch 事件块"
t_contains "events_status=ok" "$OUT" "events_status=ok"
t_contains "events_lines=29 malformed=0" "$OUT" "events 行数=29 / malformed=0"
t_contains "dns_rtt_status=ok" "$OUT" "dns_rtt_status=ok"
t_contains "dns_rtt_samples=11" "$OUT" "dns_rtt_samples=11（含表头/坏行跳过，旧 7 列行有效）"
t_contains "dns_rtt_direct_status=ok" "$OUT" "dns_rtt_direct_status=ok"
t_contains "dns_rtt_direct_samples=9" "$OUT" "dns_rtt_direct_samples=9"
t_contains "filters=since=- until=- last=all test_windows=1797610300-1797610600 top=5" "$OUT" "filters 回显"
t_contains "lookup=before_s=45 after_s=10" "$OUT" "lookup 窗口 45/10"

# 2.1 测试时段事件（scope=test）
B=$(block_for "$MAIN" 1797610405)
T_EXPECT=$(date -d "@1797610405" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)
if [ -n "$T_EXPECT" ]; then
  t_contains "time=$T_EXPECT ts=1797610405 kind=S scope=test" "$B" "time=date -d @ts 本地时间（ISO）"
else
  t_ok "time=date -d @ts（本机 date -d 不可用，跳过格式断言）"
fi
t_contains "event=1/9 " "$B" "测试事件是第 1 个块"
t_contains "recvq=512B/4checks pid=9001" "$B" "测试事件 recvq/pid"
t_contains "context=present state=S wchan=wait_woken load1=8.00 memavail=5000000 dnslog=100" "$B" "测试事件 context 字段"
t_contains "tail_last_query=test.example tail_last_reply=- tail_lines=1" "$B" "tail 提取最后 query"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797610407 follow_proxy_start_pid=9002" "$B" "测试事件后续 proxy_start"
t_contains "follow_force_fb=0 follow_force_fb_ts=-" "$B" "测试事件无 force_fb"

# 2.2 老自然事件：缺 context / 缺 RTT / 缺 direct；rtt 样本在更早时间但不在 45s 内
B=$(block_for "$MAIN" 1797664104)
t_contains "kind=S scope=natural" "$B" "自然 S-hang kind/scope"
t_contains "recvq=9216B/4checks pid=12181" "$B" "E1 recvq=9216B/4checks pid=12181"
t_contains "context=missing state=- wchan=- load1=- memavail=- dnslog=- dns_probe=- dns_fails=-" "$B" "缺 context → 全字段 - + context=missing"
t_contains "dnslog_tail=-" "$B" "缺 context → dnslog_tail=-"
t_contains "tail_last_query=- tail_last_reply=- tail_lines=0" "$B" "缺 context → tail 字段 -"
t_contains "rtt=miss rtt_ts=- rtt_age_s=-" "$B" "无 45s 内 dns-rtt 样本 → rtt=miss"
t_contains "direct=miss direct_ts=- direct_age_s=-" "$B" "无 45s 内 direct 样本 → direct=miss"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797664106 follow_proxy_start_pid=18266" "$B" "E1 后 2s proxy_start"

# 2.3 自然事件：context + tail 最后 query + 前 45s 最近 RTT/direct + extras>=200
B=$(block_for "$MAIN" 1797665000)
t_contains "context=present state=S wchan=wait_woken load1=9.42 memavail=5464208 dnslog=352 dns_probe=ok dns_fails=0" "$B" "E2 context 字段（state/wchan/load1/memavail/dnslog）"
t_contains "tail_last_query=config.immersivetranslate.com tail_last_reply=www.msftconnecttest.com tail_lines=3" "$B" "E2 最后 query=config.immersivetranslate.com，reply 保留"
t_contains "rtt=hit rtt_ts=1797664980 rtt_age_s=20 rtt_primary=198.19.255.254 rtt_base_ms=20 rtt_base_ge200=0" "$B" "E2 窗口内取最近 RTT 样本（20s 前，非 40s 前）"
t_contains "rtt_extras_ge200=www.msftconnecttest.com=718/0 rtt_any_ge200=1" "$B" "E2 extras msft=718>=200"
t_contains "direct=hit direct_ts=1797664970 direct_age_s=30 direct_primary=198.19.255.254 direct_primary_observed=1 direct_base_ms=21" "$B" "E2 最近 direct 样本（30s 前）"
t_contains "direct_extras_ge200=www.msftconnecttest.com=659/0,www.google.com=310/0 direct_any_ge200=1" "$B" "E2 direct primary extras>=200 列表"
t_contains "direct_ctrl=223.5.5.5 direct_ctrl_base_ms=51 direct_ctrl_base_rc=0 direct_ctrl_base_ge200=0" "$B" "E2 direct ctrl 字段"
t_contains "direct_ctrl_any_ge200=0 direct_ctrl_observed=1" "$B" "E2 ctrl 正常（0 ge200）"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797665002 follow_proxy_start_pid=24001" "$B" "E2 后 2s proxy_start"

# 2.4 45s 边界（含）/ extras 199 不计 / direct rc=1 的 1000ms 仍计 / 同 ts 先写出的 force_fb
B=$(block_for "$MAIN" 1797665100)
t_contains "tail_last_query=ai.immersivetranslate.com" "$B" "E3 最后 query=ai.immersivetranslate.com"
t_contains "rtt=hit rtt_ts=1797665055 rtt_age_s=45 rtt_primary=198.19.255.254 rtt_base_ms=10 rtt_base_ge200=0" "$B" "45s 边界样本计入（t-46 的 1000ms 被排除）"
t_contains "rtt_extras=www.msftconnecttest.com=20/0;www.google.com=199/0;www.youtube.com=21/0 rtt_extras_ge200=none rtt_any_ge200=0" "$B" "extras 199 不计 >=200（边界）"
t_contains "direct=hit direct_ts=1797665055 direct_age_s=45" "$B" "direct 45s 边界样本计入"
t_contains "direct_extras_ge200=www.msftconnecttest.com=1000/1 direct_any_ge200=1" "$B" "direct rc=1 的 1000ms 仍计 ge200"
t_contains "follow_force_fb=1 follow_force_fb_ts=1797665100 follow_force_fb_reason=shang_burst follow_force_fb_ttl=120" "$B" "同 ts 先写出的 dns_upstream_fallback 归到本次触发"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797665103 follow_proxy_start_pid=11300" "$B" "E3 后 3s proxy_start"

# 2.5 46s 排除 / 未来样本排除 / direct primary 跳过（127.0.0.1）/ ctrl 正常
B=$(block_for "$MAIN" 1797665200)
t_contains "tail_last_query=b.example tail_last_reply=b.example tail_lines=2" "$B" "E4 最后 query/reply 都是 b.example"
t_contains "rtt=miss rtt_ts=- rtt_age_s=-" "$B" "46s 前样本与未来样本都不用于 E4 → rtt=miss"
t_contains "direct=hit direct_ts=1797665170 direct_age_s=30 direct_primary=127.0.0.1 direct_primary_observed=0" "$B" "E4 取 30s 前样本（t-46 与未来 5201 不取）"
t_contains "direct_base_ms=- direct_base_rc=- direct_base_ge200=- direct_extras=- direct_extras_ge200=- direct_any_ge200=-" "$B" "primary 被跳过 → 全 -（不是 0）"
t_contains "direct_ctrl=223.5.5.5 direct_ctrl_base_ms=50 direct_ctrl_base_rc=0 direct_ctrl_base_ge200=0" "$B" "primary 跳过时 ctrl 仍统计"
t_contains "direct_ctrl_any_ge200=0 direct_ctrl_observed=1" "$B" "primary 跳过时 ctrl observed=1（any=0）"
t_contains "follow_force_fb=0 follow_force_fb_ts=-" "$B" "E4 无 force_fb"
t_contains "follow_proxy_start=0 follow_proxy_start_ts=-" "$B" "E4 无 proxy_start"

# 2.6 T 事件（state=T）
B=$(block_for "$MAIN" 1797665300)
t_contains "kind=T scope=T" "$B" "state=T → kind=T scope=T"
t_contains "recvq=- pid=4242" "$B" "T 事件 recvq=- pid=4242"
t_contains "context=present state=T wchan=0 load1=10.00 memavail=5464208 dnslog=200" "$B" "T context state=T wchan=0"
t_contains "tail_last_query=one.one.one.one tail_last_reply=one.one.one.one tail_lines=3" "$B" "T tail 最后 query/reply"
t_contains "follow_force_fb=0 follow_force_fb_ts=-" "$B" "T 不触发 force_fb（不计 upstream_switch）"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797665302 follow_proxy_start_pid=4250" "$B" "T 后 proxy_start"

# 2.7 同秒取最新 / 200 计入 / +10s proxy 计入 / +11s fallback 不计
B=$(block_for "$MAIN" 1797665400)
t_contains "tail_last_query=c.example tail_last_reply=a.example tail_lines=3" "$B" "E6 截断首段 reply + 最后 query c.example"
t_contains "rtt=hit rtt_ts=1797665400 rtt_age_s=0 rtt_primary=198.19.255.254 rtt_base_ms=250 rtt_base_ge200=1" "$B" "同秒样本优先于 20s 前样本；base 250>=200"
t_contains "rtt_extras=www.msftconnecttest.com=20/0;www.google.com=20/0;www.youtube.com=20/0 rtt_extras_ge200=none rtt_any_ge200=1" "$B" "最新样本 extras 正常（未被早先 1000ms 误导）"
t_contains "direct=hit direct_ts=1797665399 direct_age_s=1 direct_primary=198.19.255.254 direct_primary_observed=1" "$B" "E6 取 1s 前 direct 样本"
t_contains "direct_base_ms=200 direct_base_rc=0 direct_base_ge200=1" "$B" "direct base=200 计入 ge200"
t_contains "direct_extras_ge200=none direct_any_ge200=1" "$B" "direct base=200 使 any_ge200=1"
t_contains "follow_force_fb=0 follow_force_fb_ts=-" "$B" "fallback 在 +11s → 不计 force_fb"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797665410 follow_proxy_start_pid=14000" "$B" "+10s 边界 proxy_start 计入"

# 2.8 缺 context 的自然事件：45s 边界仍命中；+11s 事件不计；ctrl 关闭
B=$(block_for "$MAIN" 1797665500)
t_contains "context=missing state=- wchan=- load1=- memavail=- dnslog=-" "$B" "E7 缺 context"
t_contains "rtt=hit rtt_ts=1797665455 rtt_age_s=45 rtt_primary=198.19.255.254 rtt_base_ms=20 rtt_base_ge200=0" "$B" "E7 RTT 45s 边界命中"
t_contains "rtt_extras_ge200=none rtt_any_ge200=0" "$B" "E7 extras 正常"
t_contains "direct=hit direct_ts=1797665455 direct_age_s=45 direct_primary=198.19.255.254 direct_primary_observed=1 direct_base_ms=20" "$B" "E7 direct 45s 边界命中"
t_contains "direct_ctrl=- direct_ctrl_base_ms=- direct_ctrl_base_rc=- direct_ctrl_base_ge200=- direct_ctrl_extras=- direct_ctrl_extras_ge200=- direct_ctrl_any_ge200=- direct_ctrl_observed=0" "$B" "ctrl 关闭（-）→ observed=0"
t_contains "direct_any_ge200=0" "$B" "E7 direct primary 正常"
t_contains "follow_force_fb=0 follow_force_fb_ts=-" "$B" "fallback 在 +11s → 不计 force_fb"
t_contains "follow_proxy_start=0 follow_proxy_start_ts=-" "$B" "proxy_start 在 +11s → 不计"
t_contains "tail_last_query=-" "$B" "缺 context → 无 tail 域名"

# 2.9 旧 7 列 RTT 行（无 extras）/ force_fb 期间 direct primary=223.5.5.5 / extras 199 不计
B=$(block_for "$MAIN" 1797665600)
t_contains "tail_last_query=config.immersivetranslate.com tail_last_reply=www.google.com tail_lines=3" "$B" "E8 最后 query=config.immersivetranslate.com"
t_contains "rtt=hit rtt_ts=1797665580 rtt_age_s=20 rtt_primary=198.19.255.254 rtt_base_ms=20 rtt_base_ge200=0" "$B" "旧 7 列 RTT 行仍可用于 base"
t_contains "rtt_extras=- rtt_extras_ge200=- rtt_any_ge200=0" "$B" "旧 7 列无 extras → -（不当作 0 个 extras 样本分母）"
t_contains "direct=hit direct_ts=1797665580 direct_age_s=20 direct_primary=223.5.5.5 direct_primary_observed=1 direct_base_ms=50" "$B" "direct 显示当时 primary=223.5.5.5"
t_contains "direct_extras=www.msftconnecttest.com=199/0;www.google.com=20/0;www.youtube.com=20/0 direct_extras_ge200=none direct_any_ge200=0" "$B" "direct extras 199 不计 >=200"
t_contains "direct_ctrl=- direct_ctrl_base_ms=- direct_ctrl_base_rc=- direct_ctrl_base_ge200=-" "$B" "ctrl 关闭（-）"
t_contains "direct_ctrl_extras=- direct_ctrl_extras_ge200=- direct_ctrl_any_ge200=- direct_ctrl_observed=0" "$B" "ctrl 关闭不计入 ctrl 分母"

# 2.10 汇总数字（自然 S-hang 口径；force_fb 整文件计数）
t_contains "stopped_watch_total=9" "$SUM" "stopped_watch_total=9"
t_contains "selected=9" "$SUM" "selected=9"
t_contains "natural_s_hang=7" "$SUM" "自然 S-hang=7（测试 1 + T 1 不计）"
t_contains "test_s_hang=1" "$SUM" "测试时段 S-hang=1"
t_contains "t_events=1" "$SUM" "T 事件=1"
t_contains "other_events=0" "$SUM" "other_events=0"
t_contains "with_context=7" "$SUM" "带 context=7"
t_contains "without_context=2" "$SUM" "无 context=2"
t_contains "natural_with_context=5" "$SUM" "自然 S-hang 带 context=5"
t_contains "tail_query_natural=5" "$SUM" "tail 可解析的自然事件=5"
t_contains "tail_top_n=4" "$SUM" "tail 最后 query 域名去重=4"
t_contains "tail_top=1 domain=config.immersivetranslate.com count=2 pct=40.0" "$SUM" "Top1 config=2（40.0%）"
t_contains "tail_top=2 domain=ai.immersivetranslate.com count=1 pct=20.0" "$SUM" "Top2 ai=1（20.0%）"
t_contains "tail_top=3 domain=b.example count=1 pct=20.0" "$SUM" "Top3 b=1（20.0%）"
t_contains "tail_top=4 domain=c.example count=1 pct=20.0" "$SUM" "Top4 c=1（20.0%）"
t_eq "$(count_line_prefix "$MAIN" "tail_top=")" "4" "tail_top 行数=4（=去重域名数）"
t_contains "rtt_matched=5" "$SUM" "RTT 可对拍自然事件=5"
t_contains "rtt_base_numeric=5" "$SUM" "RTT base 数值=5"
t_contains "rtt_base_ge200_events=1" "$SUM" "RTT base>=200 事件=1"
t_contains "rtt_base_ge200_pct=20.0" "$SUM" "RTT base>=200 比例=20.0%"
t_contains "rtt_extras_matched=4" "$SUM" "RTT 带 extras 可对拍=4（E8 旧 7 列不计分母）"
t_contains "rtt_extras_ge200_events=1" "$SUM" "RTT extras>=200 事件=1"
t_contains "rtt_extras_ge200_pct=25.0" "$SUM" "RTT extras>=200 比例=25.0%"
t_contains "direct_matched=6" "$SUM" "direct 可对拍=6"
t_contains "direct_primary_missing=1" "$SUM" "direct primary 缺观测=1"
t_contains "direct_ge200_events=3" "$SUM" "direct primary>=200 事件=3（含 rc=1/缺失前样口径见 docs）"
t_contains "direct_ge200_pct=50.0" "$SUM" "direct ge200 比例=50.0%（3/6）"
t_contains "direct_ctrl_matched=4" "$SUM" "direct ctrl 可对拍=4（E7/E8 关闭）"
t_contains "direct_ctrl_ge200_events=0" "$SUM" "direct ctrl>=200 事件=0"
t_contains "direct_ctrl_ge200_pct=0.0" "$SUM" "direct ctrl>=200 比例=0.0%"
t_contains "force_fb=4" "$SUM" "force_fb=4（含 1 条 probe 驱动；upstream_switch 不计）"
t_contains "force_fb_shang_burst=3" "$SUM" "force_fb shang_burst=3"
t_contains "force_fb_other=1" "$SUM" "force_fb other=1"
t_contains "follow_force_fb_events=1" "$SUM" "随后 10s 有 force_fb 的选中事件=1"
t_contains "natural_follow_force_fb=1" "$SUM" "随后 10s 有 force_fb 的自然事件=1"
t_contains "proxy_start_total=8" "$SUM" "dns_proxy_start 总数=8"
t_contains "follow_proxy_start_events=6" "$SUM" "随后 10s 有 proxy_start 的选中事件=6"
t_contains "natural_follow_proxy_start=4" "$SUM" "随后 10s 有 proxy_start 的自然事件=4"

# ============================================================================
echo "== 3. --test-window / --top / --date / 默认日期 =="
run_to "$WORK/out/notw" --date 2026-12-19
t_eq "$RC" "0" "无 --test-window rc=0"
B=$(block_for "$WORK/out/notw" 1797610405)
t_contains "kind=S scope=natural" "$B" "无 --test-window 时低阈值样本默认 natural（需显式标记）"
SUM=$(summary_for "$WORK/out/notw")
t_contains "natural_s_hang=8" "$SUM" "无 --test-window：natural=8"
t_contains "test_s_hang=0" "$SUM" "无 --test-window：test=0"
t_contains "tail_query_natural=6" "$SUM" "测试域名进入 natural tail 分母=6"
t_contains "tail_top_n=5" "$SUM" "多出 test.example，Top 去重=5"
t_contains "tail_top=1 domain=config.immersivetranslate.com count=2 pct=33.3" "$SUM" "未分测试时 config=2/6=33.3%"
t_contains "tail_top=5 domain=test.example count=1 pct=16.7" "$SUM" "test.example 在 Top 中"

run_to "$WORK/out/top2" --date 2026-12-19 --test-window 1797610300-1797610600 --top 2
t_eq "$RC" "0" "--top 2 rc=0"
t_eq "$(count_line_prefix "$WORK/out/top2" "tail_top=")" "2" "--top 2 只输出 2 行"
SUM=$(summary_for "$WORK/out/top2")
t_contains "tail_top_n=4" "$SUM" "--top 2 仍报去重总数=4"
t_contains "tail_top=2 domain=ai.immersivetranslate.com count=1 pct=20.0" "$SUM" "--top 2 第 2 行"
t_not_contains "tail_top=3 " "$SUM" "--top 2 不输出第 3 行"

run_to "$WORK/out/tw_exact" --date 2026-12-19 --test-window 1797610405-1797610405
SUM=$(summary_for "$WORK/out/tw_exact")
t_contains "test_s_hang=1" "$SUM" "--test-window 边界 START=END=事件 ts 命中（含边界）"
t_contains "natural_s_hang=7" "$SUM" "边界命中时 natural 减 1"
run_to "$WORK/out/tw_excl" --date 2026-12-19 --test-window 1797610406-1797610600
SUM=$(summary_for "$WORK/out/tw_excl")
t_contains "test_s_hang=0" "$SUM" "--test-window 不含事件 ts → test=0"
t_contains "natural_s_hang=8" "$SUM" "不含时仍算 natural=8"
run_to "$WORK/out/tw_multi" --date 2026-12-19 --test-window 1-2 --test-window 1797610300-1797610600
t_contains "filters=since=- until=- last=all test_windows=1-2,1797610300-1797610600 top=5" "$(cat "$WORK/out/tw_multi")" "多个 --test-window 合并回显"
t_contains "test_s_hang=1" "$(summary_for "$WORK/out/tw_multi")" "多窗口任一命中即 test"

# 默认日期：把主夹具复制成 events-<今天>.jsonl，不给 --date/--events
mkdir -p "$WORK/today/state" "$WORK/today/net"
cp "$EV" "$WORK/today/state/events-$(date +%Y-%m-%d).jsonl"
cp "$RTT" "$WORK/today/net/dns-rtt.tsv"; cp "$DIR" "$WORK/today/net/dns-rtt-direct.tsv"
AH_STATE_DIR="$WORK/today/state" AH_NET_DIR="$WORK/today/net" sh "$S" --test-window 1797610300-1797610600 >"$WORK/out/today" 2>"$WORK/out/today.err"; RC=$?
t_eq "$RC" "0" "默认日期（今天）rc=0"
t_contains "events_file=$WORK/today/state/events-$(date +%Y-%m-%d).jsonl" "$(cat "$WORK/out/today")" "默认取 AH_STATE_DIR/events-<today>.jsonl"
t_contains "natural_s_hang=7" "$(summary_for "$WORK/out/today")" "默认日期读到同一夹具"

run_to "$WORK/out/explicit" --events "$EV" --rtt "$RTT" --direct "$DIR" --test-window 1797610300-1797610600
t_eq "$RC" "0" "显式 --events/--rtt/--direct rc=0"
t_contains "events_file=$EV" "$(cat "$WORK/out/explicit")" "显式 events 路径回显"
t_contains "natural_s_hang=7" "$(summary_for "$WORK/out/explicit")" "显式文件汇总一致"

# ============================================================================
echo "== 4. --last / --since / --until 过滤 =="
run_to "$WORK/out/last2" --date 2026-12-19 --test-window 1797610300-1797610600 --last 2
t_eq "$RC" "0" "--last 2 rc=0"
t_eq "$(count_events "$WORK/out/last2")" "2" "--last 2 只输出 2 个事件块"
SUM=$(summary_for "$WORK/out/last2")
t_contains "selected=2" "$SUM" "--last 2 selected=2"
t_contains "natural_s_hang=2" "$SUM" "--last 2 natural=2（E7/E8）"
t_contains "t_events=0" "$SUM" "--last 2 无 T"
t_contains "with_context=1" "$SUM" "--last 2 带 context=1（E8）"
t_contains "tail_query_natural=1" "$SUM" "--last 2 tail 可解析=1"
t_contains "tail_top=1 domain=config.immersivetranslate.com count=1 pct=100.0" "$SUM" "--last 2 Top=config 1/1"
t_contains "rtt_matched=2" "$SUM" "--last 2 rtt_matched=2"
t_contains "rtt_extras_matched=1" "$SUM" "--last 2 旧 7 列不计 extras 分母=1"
t_contains "rtt_base_ge200_events=0" "$SUM" "--last 2 base>=200=0"
t_contains "direct_matched=2" "$SUM" "--last 2 direct_matched=2"
t_contains "direct_ctrl_matched=0" "$SUM" "--last 2 ctrl 全关=0"
t_contains "force_fb=4" "$SUM" "--last 不改变整文件 force_fb=4"
t_contains "follow_force_fb_events=0" "$SUM" "--last 2 follow force_fb=0"
t_contains "follow_proxy_start_events=0" "$SUM" "--last 2 follow proxy=0"

run_to "$WORK/out/last4" --date 2026-12-19 --test-window 1797610300-1797610600 --last 4
t_eq "$(count_events "$WORK/out/last4")" "4" "--last 4 输出 4 块（T+3 自然）"
SUM=$(summary_for "$WORK/out/last4")
t_contains "natural_s_hang=3" "$SUM" "--last 4 含 T 时 natural=3"
t_contains "t_events=1" "$SUM" "--last 4 t_events=1"
t_contains "with_context=3" "$SUM" "--last 4 with_context=3（T/E6/E8）"
t_contains "rtt_matched=3" "$SUM" "--last 4 自然事件 RTT 可对拍=3"

run_to "$WORK/out/window" --date 2026-12-19 --since 1797665100 --until 1797665400
t_eq "$RC" "0" "--since/--until rc=0"
t_eq "$(count_events "$WORK/out/window")" "4" "窗口 [5100,5400] 选中 E3/E4/T/E6 共 4 块"
SUM=$(summary_for "$WORK/out/window")
t_contains "selected=4" "$SUM" "窗口 selected=4"
t_contains "natural_s_hang=3" "$SUM" "窗口 natural=3（含 T 1）"
t_contains "t_events=1" "$SUM" "窗口 t_events=1"
t_contains "with_context=4" "$SUM" "窗口 with_context=4"
t_contains "tail_query_natural=3" "$SUM" "窗口 tail_query_natural=3"
t_contains "tail_top_n=3" "$SUM" "窗口 tail_top_n=3"
t_contains "tail_top=1 domain=ai.immersivetranslate.com count=1 pct=33.3" "$SUM" "窗口 Top 平票按域名升序"
t_contains "rtt_matched=2" "$SUM" "窗口 rtt_matched=2（E4 仅 46s 前样本）"
t_contains "rtt_base_ge200_events=1" "$SUM" "窗口 base>=200=1"
t_contains "rtt_base_ge200_pct=50.0" "$SUM" "窗口 base>=200=50.0%"
t_contains "rtt_extras_matched=2" "$SUM" "窗口 extras_matched=2"
t_contains "rtt_extras_ge200_events=0" "$SUM" "窗口 extras>=200=0"
t_contains "direct_matched=3" "$SUM" "窗口 direct_matched=3"
t_contains "direct_primary_missing=1" "$SUM" "窗口 direct primary 缺观测=1"
t_contains "direct_ge200_events=2" "$SUM" "窗口 direct>=200=2"
t_contains "direct_ge200_pct=66.7" "$SUM" "窗口 direct ge200=2/3=66.7%"
t_contains "direct_ctrl_matched=3" "$SUM" "窗口 ctrl_matched=3"
t_contains "direct_ctrl_ge200_events=0" "$SUM" "窗口 ctrl>=200=0"
t_contains "force_fb=1" "$SUM" "窗口 force_fb=1（只计 <=until 的 fallback）"
t_contains "force_fb_shang_burst=1" "$SUM" "窗口 force_fb shang_burst=1"
t_contains "force_fb_other=0" "$SUM" "窗口 force_fb other=0"
t_contains "follow_force_fb_events=1" "$SUM" "窗口 follow force_fb=1（E3 同 ts）"
t_contains "proxy_start_total=2" "$SUM" "窗口 proxy_start_total=2（5103/5302；5410 超 until）"
t_contains "follow_proxy_start_events=3" "$SUM" "窗口 follow proxy=3（E6 看 +10s 实际事件 5410）"
t_contains "natural_follow_proxy_start=2" "$SUM" "窗口 natural follow proxy=2"

run_to "$WORK/out/edge_incl" --date 2026-12-19 --since 1797665400 --until 1797665500
t_eq "$(count_events "$WORK/out/edge_incl")" "2" "--since/--until 含边界（E6=5400、E7=5500）"
SUM=$(summary_for "$WORK/out/edge_incl")
t_contains "selected=2" "$SUM" "边界含 2 条"
t_contains "natural_s_hang=2" "$SUM" "边界 2 条都是自然"
t_contains "force_fb=1" "$SUM" "窗口内 fallback（5411）计 1"
t_contains "proxy_start_total=1" "$SUM" "窗口内 proxy（5410）计 1"

run_to "$WORK/out/edge_until" --date 2026-12-19 --since 1797660000 --until 1797664104
t_eq "$(count_events "$WORK/out/edge_until")" "1" "--until 含边界（E1 ts=4104）"
SUM=$(summary_for "$WORK/out/edge_until")
t_contains "natural_s_hang=1" "$SUM" "--until 只选 E1"
t_contains "with_context=0" "$SUM" "E1 无 context"
t_contains "tail_top=none" "$SUM" "无 tail 域名 → tail_top=none"
t_contains "force_fb=0" "$SUM" "<=4104 无 fallback"
t_contains "proxy_start_total=0" "$SUM" "窗口 [1797660000,1797664104] 内无 proxy_start（407 早于 since，4106 晚于 until）"
t_contains "follow_proxy_start_events=1" "$SUM" "follow 仍看实际 +2s（4106）"

run_to "$WORK/out/edge_since" --date 2026-12-19 --since 1797665600
SUM=$(summary_for "$WORK/out/edge_since")
t_contains "selected=1" "$SUM" "--since 含边界（E8=5600）"
t_contains "natural_s_hang=1" "$SUM" "--since 只选 E8"
t_contains "force_fb_other=1" "$SUM" "--since 5600 含 5700 的 probe 驱动 fallback"
t_contains "follow_force_fb_events=0" "$SUM" "E8 后无 force_fb"
t_contains "follow_proxy_start_events=0" "$SUM" "E8 后 10s 无 proxy"

run_to "$WORK/out/empty_sel" --date 2026-12-19 --since 1797699999
t_eq "$RC" "0" "过滤后 0 条仍 rc=0"
t_eq "$(count_events "$WORK/out/empty_sel")" "0" "过滤后无事件块"
SUM=$(summary_for "$WORK/out/empty_sel")
t_contains "selected=0" "$SUM" "selected=0"
t_contains "natural_s_hang=0" "$SUM" "natural=0"
t_contains "tail_top=none" "$SUM" "tail_top=none"

# ============================================================================
echo "== 5. 缺文件 / 空文件 / 坏行容错 =="
run_to "$WORK/out/miss_ev" --events "$WORK/nope.jsonl" --rtt "$RTT" --direct "$DIR"
t_eq "$RC" "1" "events 缺失 rc=1"
t_eq "$(count_events "$WORK/out/miss_ev")" "0" "events 缺失无事件块"
t_contains "events_status=missing" "$(cat "$WORK/out/miss_ev")" "events_status=missing"
t_contains "dns_rtt_status=ok" "$(cat "$WORK/out/miss_ev")" "events 缺失仍显示 rtt 状态"
t_contains "events file missing" "$(cat "$WORK/out/miss_ev.err")" "events 缺失 stderr 提示"
SUM=$(summary_for "$WORK/out/miss_ev")
t_contains "stopped_watch_total=0" "$SUM" "events 缺失汇总全 0"
t_contains "tail_top=none" "$SUM" "events 缺失 tail_top=none"
t_contains "force_fb=0" "$SUM" "events 缺失 force_fb=0"

run_to "$WORK/out/miss_tsv" --events "$EV" --rtt "$WORK/nope-rtt.tsv" --direct "$WORK/nope-direct.tsv" --test-window 1797610300-1797610600
t_eq "$RC" "0" "rtt/direct 缺失仍 rc=0"
OUT=$(cat "$WORK/out/miss_tsv"); SUM=$(summary_for "$WORK/out/miss_tsv")
t_contains "dns_rtt_status=missing" "$OUT" "dns_rtt_status=missing"
t_contains "dns_rtt_direct_status=missing" "$OUT" "dns_rtt_direct_status=missing"
t_contains "dns_rtt_samples=0" "$OUT" "dns_rtt_samples=0"
t_contains "dns_rtt_direct_samples=0" "$OUT" "dns_rtt_direct_samples=0"
t_contains "dns-rtt TSV missing" "$(cat "$WORK/out/miss_tsv.err")" "rtt 缺失 stderr 提示"
t_contains "dns-rtt-direct TSV missing" "$(cat "$WORK/out/miss_tsv.err")" "direct 缺失 stderr 提示"
B=$(block_for "$WORK/out/miss_tsv" 1797665000)
t_contains "rtt=miss rtt_ts=- rtt_age_s=- rtt_primary=- rtt_base_ms=- rtt_base_ge200=- rtt_extras=- rtt_extras_ge200=- rtt_any_ge200=-" "$B" "rtt 缺失 → 全 - / miss"
t_contains "direct=miss direct_ts=- direct_age_s=-" "$B" "direct 缺失 → miss"
t_contains "context=present state=S wchan=wait_woken load1=9.42" "$B" "缺 RTT 不影响 context"
t_contains "natural_s_hang=7" "$SUM" "缺 RTT 仍统计 natural=7"
t_contains "tail_top=1 domain=config.immersivetranslate.com count=2 pct=40.0" "$SUM" "缺 RTT 仍统计 tail Top"
t_contains "rtt_matched=0" "$SUM" "缺 RTT：rtt_matched=0"
t_contains "rtt_base_ge200_pct=0.0" "$SUM" "缺 RTT：base 比例 0.0"
t_contains "rtt_extras_matched=0" "$SUM" "缺 RTT：extras_matched=0"
t_contains "rtt_extras_ge200_pct=0.0" "$SUM" "缺 RTT：extras 比例 0.0"
t_contains "direct_matched=0" "$SUM" "缺 direct：direct_matched=0"
t_contains "direct_ge200_pct=0.0" "$SUM" "缺 direct：比例 0.0"
t_contains "direct_ctrl_matched=0" "$SUM" "缺 direct：ctrl_matched=0"
t_contains "force_fb=4" "$SUM" "缺 RTT 不影响 force_fb=4"
t_contains "follow_force_fb_events=1" "$SUM" "缺 RTT 不影响 follow"
t_contains "follow_proxy_start_events=6" "$SUM" "缺 RTT 不影响 follow proxy"

# 空文件（0 字节）
: > "$WORK/empty/events.jsonl"; : > "$WORK/empty/rtt.tsv"; : > "$WORK/empty/direct.tsv"
run_to "$WORK/out/empty" --events "$WORK/empty/events.jsonl" --rtt "$WORK/empty/rtt.tsv" --direct "$WORK/empty/direct.tsv"
t_eq "$RC" "0" "空 events 文件 rc=0"
t_eq "$(count_events "$WORK/out/empty")" "0" "空 events 无事件块"
OUT=$(cat "$WORK/out/empty"); SUM=$(summary_for "$WORK/out/empty")
t_contains "events_status=empty" "$OUT" "空 events → empty"
t_contains "dns_rtt_status=empty" "$OUT" "空 rtt → empty"
t_contains "dns_rtt_direct_status=empty" "$OUT" "空 direct → empty"
t_contains "events_lines=0 malformed=0" "$OUT" "空 events 行数 0"
t_contains "stopped_watch_total=0" "$SUM" "空 events 汇总 0"
t_contains "natural_s_hang=0" "$SUM" "空 events natural=0"
t_contains "tail_top_n=0" "$SUM" "空 events tail_top_n=0"
t_contains "tail_top=none" "$SUM" "空 events tail_top=none"
t_contains "rtt_matched=0" "$SUM" "空 rtt rtt_matched=0"
t_contains "direct_matched=0" "$SUM" "空 direct direct_matched=0"
t_contains "force_fb=0" "$SUM" "空 events force_fb=0"

# 表头/坏行 TSV → 视为 empty（awk 全读、跳过非 epoch 行）
printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\nnot-a-ts\tx\n\n' > "$WORK/empty/garbage-rtt.tsv"
printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\nbad\trow\n' > "$WORK/empty/garbage-direct.tsv"
run_to "$WORK/out/garbage" --events "$EV" --rtt "$WORK/empty/garbage-rtt.tsv" --direct "$WORK/empty/garbage-direct.tsv" --test-window 1797610300-1797610600
t_eq "$RC" "0" "只有表头/坏行的 TSV 不崩"
OUT=$(cat "$WORK/out/garbage")
t_contains "dns_rtt_status=empty" "$OUT" "坏行 RTT → status=empty"
t_contains "dns_rtt_samples=0" "$OUT" "坏行 RTT → samples=0"
t_contains "dns_rtt_direct_status=empty" "$OUT" "坏行 direct → status=empty"
t_contains "dns_rtt_direct_samples=0" "$OUT" "坏行 direct → samples=0"
t_contains "rtt_matched=0" "$(summary_for "$WORK/out/garbage")" "坏行 TSV 不计入可对拍"

# 坏事件行：跳过并计数 malformed，不中断有效行
cat > "$WORK/mini/bad-events.jsonl" <<'EOF'
not json at all
{"v":1,"ts":"notnum","event":"dns_stopped_watch","detail":"recvq=1B/4checks pid=1"}
{"v":1,"ts":1797667000,"event":"dns_stopped_watch","detail":"recvq=100B/4checks (S-hang?) pid=42"}
EOF
run_to "$WORK/out/malformed" --events "$WORK/mini/bad-events.jsonl" --rtt "$WORK/nope-rtt.tsv" --direct "$WORK/nope-direct.tsv"
t_eq "$RC" "0" "坏事件行不崩 rc=0"
OUT=$(cat "$WORK/out/malformed"); SUM=$(summary_for "$WORK/out/malformed")
t_contains "events_status=ok" "$OUT" "仍有 1 条有效事件 → status=ok"
t_contains "events_lines=1 malformed=2" "$OUT" "坏行计数 malformed=2"
t_contains "natural_s_hang=1" "$SUM" "有效事件仍统计 natural=1"
B=$(block_for "$WORK/out/malformed" 1797667000)
t_contains "recvq=100B/4checks pid=42" "$B" "坏行之后的有效事件正常输出"

# CRLF 夹具（events/rtt/direct 全 CRLF）
printf '%s\r\n' \
 '{"v":1,"ts":1797667000,"event":"dns_stopped_watch","detail":"recvq=100B/4checks (S-hang?) pid=42"}' \
 '{"v":1,"ts":1797667000,"event":"dns_watch_context","detail":"pid=42 state=S wchan=wait_woken load1=1.00 memavail=100 dnslog=50 dnslog_tail=dnsmasq:_query[A]_crlf.example_from_192.168.1.1"}' \
 '{"v":1,"ts":1797667005,"event":"dns_proxy_start","detail":"pid=43 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}' > "$WORK/mini/crlf-events.jsonl"
printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\r\n1797666980\t198.19.255.254\t223.5.5.5\t20\t0\t50\t0\twww.msftconnecttest.com=201/0\r\n' > "$WORK/mini/crlf-rtt.tsv"
printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\r\n1797666980\t198.19.255.254\t20\t0\twww.google.com=200/0;www.msftconnecttest.com=20/0\t223.5.5.5\t50\t0\twww.msftconnecttest.com=50/0\r\n' > "$WORK/mini/crlf-direct.tsv"
run_to "$WORK/out/crlf" --events "$WORK/mini/crlf-events.jsonl" --rtt "$WORK/mini/crlf-rtt.tsv" --direct "$WORK/mini/crlf-direct.tsv"
t_eq "$RC" "0" "CRLF 夹具 rc=0"
OUT=$(cat "$WORK/out/crlf"); SUM=$(summary_for "$WORK/out/crlf")
t_contains "events_lines=3 malformed=0" "$OUT" "CRLF events 全部解析（无尾部 \\r 污染）"
B=$(block_for "$WORK/out/crlf" 1797667000)
t_contains "context=present state=S wchan=wait_woken load1=1.00 memavail=100 dnslog=50" "$B" "CRLF context 字段"
t_contains "tail_last_query=crlf.example tail_last_reply=- tail_lines=1" "$B" "CRLF tail 提取"
t_contains "rtt=hit rtt_ts=1797666980 rtt_age_s=20 rtt_primary=198.19.255.254 rtt_base_ms=20 rtt_base_ge200=0" "$B" "CRLF RTT 解析"
t_contains "rtt_extras_ge200=www.msftconnecttest.com=201/0 rtt_any_ge200=1" "$B" "CRLF RTT extras ge200"
t_contains "direct=hit direct_ts=1797666980 direct_age_s=20 direct_primary=198.19.255.254 direct_primary_observed=1 direct_base_ms=20" "$B" "CRLF direct 解析"
t_contains "direct_extras_ge200=www.google.com=200/0 direct_any_ge200=1" "$B" "CRLF direct extras 200 计入"
t_contains "follow_proxy_start=1 follow_proxy_start_ts=1797667005 follow_proxy_start_pid=43" "$B" "CRLF follow proxy"
t_contains "natural_s_hang=1" "$SUM" "CRLF natural=1"
t_contains "rtt_extras_ge200_events=1" "$SUM" "CRLF rtt extras ge=1"
t_contains "rtt_extras_ge200_pct=100.0" "$SUM" "CRLF rtt extras 100.0%"
t_contains "direct_ge200_events=1" "$SUM" "CRLF direct ge=1"
t_contains "direct_ge200_pct=100.0" "$SUM" "CRLF direct 100.0%"
t_contains "direct_ctrl_matched=1" "$SUM" "CRLF ctrl_matched=1"
t_contains "direct_ctrl_ge200_events=0" "$SUM" "CRLF ctrl ge=0"
t_contains "tail_top=1 domain=crlf.example count=1 pct=100.0" "$SUM" "CRLF tail Top"

# tail 边界：只有 reply → 无最后 query；tail=- → 无
cat > "$WORK/mini/tail-events.jsonl" <<'EOF'
{"v":1,"ts":1797667100,"event":"dns_stopped_watch","detail":"recvq=200B/4checks (S-hang?) pid=51"}
{"v":1,"ts":1797667100,"event":"dns_watch_context","detail":"pid=51 state=S wchan=wait_woken load1=1.00 memavail=100 dnslog=50 dnslog_tail=dnsmasq:_reply_only.example_is_1.2.3.4"}
{"v":1,"ts":1797667200,"event":"dns_stopped_watch","detail":"recvq=300B/4checks (S-hang?) pid=52"}
{"v":1,"ts":1797667200,"event":"dns_watch_context","detail":"pid=52 state=S wchan=wait_woken load1=1.00 memavail=100 dnslog=50 dnslog_tail=-"}
EOF
run_to "$WORK/out/tailedge" --events "$WORK/mini/tail-events.jsonl" --rtt "$WORK/nope-rtt.tsv" --direct "$WORK/nope-direct.tsv"
t_eq "$RC" "0" "tail 边界夹具 rc=0"
SUM=$(summary_for "$WORK/out/tailedge")
B=$(block_for "$WORK/out/tailedge" 1797667100)
t_contains "tail_last_query=- tail_last_reply=only.example tail_lines=1" "$B" "只有 reply 行 → last_query=-，last_reply 有值"
B=$(block_for "$WORK/out/tailedge" 1797667200)
t_contains "dnslog_tail=-" "$B" "dnslog_tail=- 原样输出"
t_contains "tail_last_query=- tail_last_reply=- tail_lines=0" "$B" "dnslog_tail=- → 无域名"
t_contains "tail_query_natural=0" "$SUM" "无最后 query → tail_query_natural=0"
t_contains "tail_top_n=0" "$SUM" "无最后 query → tail_top_n=0"
t_contains "tail_top=none" "$SUM" "无最后 query → tail_top=none"
t_contains "natural_s_hang=2" "$SUM" "tail 边界夹具 natural=2"

# ============================================================================
echo "== 6. 只读不改文件 =="
AFTER_LIST=$(ls -A "$WORK/state" "$WORK/net")
t_eq "$AFTER_LIST" "$BEFORE_LIST" "运行后输入目录文件集合未变（不创建/删除文件）"
t_eq "$(cat "$EV")" "$BEFORE_EV" "events 文件内容未变"
t_eq "$(cat "$RTT")" "$BEFORE_RTT" "dns-rtt 文件内容未变"
t_eq "$(cat "$DIR")" "$BEFORE_DIR" "dns-rtt-direct 文件内容未变"
t_eq "$(wc -c < "$EV" | tr -d ' ')" "$BEFORE_SZ_EV" "events 大小未变"
t_eq "$(wc -c < "$RTT" | tr -d ' ')" "$BEFORE_SZ_RTT" "dns-rtt 大小未变"
t_eq "$(wc -c < "$DIR" | tr -d ' ')" "$BEFORE_SZ_DIR" "dns-rtt-direct 大小未变"

# ============================================================================
echo "== 7. --probe-fails：dns_probe_fail_context / Recv-Q=0 候选 / 2-strike·fallback·恢复 =="

# 独立 probe-fail 夹具（2026-12-20 00:11:19–00:14:10 本地；不改主夹具，既有 337 断言原样保留）。
# A(6679) 00:11:19 recvq=0 S do_sys_poll tail=reply；+0 fallback；+6 ok；另有一条无 restart 的 proxy_start（不算 follow）
# B(6699) 00:11:39 recvq=0 S do_sys_poll；context 跨秒(+1s) 配对；tail=query；+1 fallback；+6 ok
# C(6719) 00:11:59 recvq=0 S do_sys_poll tail=reply；+4 restart→+5 proxy(20522)→+9 restart→+9 upstream_fallback(ttl=120)
#         →+11 proxy(22504)→+18 ok（2-strike；两次 restart；probe 驱动 fallback）
# D(6800) context 缺失（旧事件）；+4 ok
# E(6810) recvq=-（不可读）state=R；tail=query；+4 restart→+6 proxy(30001)→+10 ok
# F(6830) recvq=2304（positive）state=S；tail=-；无 restart/ok（直到下一锚点 G 前）
# G(6850) state=T recvq=0；T 立即 restart 同 ts→+2 proxy(40001)→+6 ok；two_strike=0
mkdir -p "$WORK/probe"
PEV="$WORK/probe/events-2026-12-20.jsonl"
cat > "$PEV" <<'EOF'
{"v":1,"ts":1797696679,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696679,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=14205 recvq=0 wchan=do_sys_poll rchar=1026 wchar=883015 syscr=9 syscw=65403 load1=12.66 load5=12.34 load15=11.60 memavail=3726132 dnslog=883003 dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_reply_a39.d.akamai.net_is_23.2.20.202 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696674"}
{"v":1,"ts":1797696679,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696681,"event":"dns_proxy_start","detail":"pid=55555 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797696685,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
{"v":1,"ts":1797696699,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696700,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=14300 recvq=0 wchan=do_sys_poll rchar=100 wchar=200 syscr=3 syscw=4 load1=11.00 load5=11.00 load15=11.00 memavail=3700000 dnslog=884000 dnslog_tail=dnsmasq:_reply_www.msftconnecttest.com.edgesuite.net_is_<CNAME>|dnsmasq:_reply_a39.d.akamai.net_is_23.2.20.202|dnsmasq:_query[A]_config.immersivetranslate.com_from_10.119.89.207 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696694"}
{"v":1,"ts":1797696700,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696705,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
{"v":1,"ts":1797696719,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696719,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=15000 recvq=0 wchan=do_sys_poll rchar=300 wchar=400 syscr=5 syscw=6 load1=12.80 load5=12.50 load15=11.70 memavail=3710000 dnslog=885000 dnslog_tail=dnsmasq:_reply_x.azurefd.net_is_<CNAME>|dnsmasq:_reply_x.azurefd.net_is_13.107.4.52|dnsmasq:_reply_a.example_is_23.2.20.215 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696714"}
{"v":1,"ts":1797696719,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696723,"event":"dns_probe_restart","detail":"one.one.one.one"}
{"v":1,"ts":1797696724,"event":"dns_proxy_start","detail":"pid=20522 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797696728,"event":"dns_probe_restart","detail":"one.one.one.one"}
{"v":1,"ts":1797696728,"event":"dns_upstream_fallback","detail":"ttl=120"}
{"v":1,"ts":1797696730,"event":"dns_proxy_start","detail":"pid=22504 engine=dnsmasq upstream=223.5.5.5 fallback=none"}
{"v":1,"ts":1797696737,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
{"v":1,"ts":1797696800,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696800,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696804,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
{"v":1,"ts":1797696810,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696810,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=R pid=15100 recvq=- wchan=ep_poll rchar=10 wchar=20 syscr=1 syscw=2 load1=10.50 load5=10.40 load15=10.30 memavail=3690000 dnslog=886000 dnslog_tail=dnsmasq:_query[A]_i.ytimg.com_from_10.119.89.207|dnsmasq:_reply_i.ytimg.com_is_142.250.0.1|dnsmasq:_query[A]_ynuf.alipay.com_from_10.119.89.207 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696805"}
{"v":1,"ts":1797696810,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696814,"event":"dns_probe_restart","detail":"one.one.one.one"}
{"v":1,"ts":1797696816,"event":"dns_proxy_start","detail":"pid=30001 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797696820,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
{"v":1,"ts":1797696830,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696830,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=15200 recvq=2304 wchan=wait_woken rchar=30 wchar=40 syscr=3 syscw=4 load1=9.50 load5=9.60 load15=9.70 memavail=3680000 dnslog=887000 dnslog_tail=- dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696825"}
{"v":1,"ts":1797696830,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696850,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797696850,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=T pid=15300 recvq=0 wchan=0 rchar=5 wchar=6 syscr=7 syscw=8 load1=10.00 load5=10.00 load15=10.00 memavail=3670000 dnslog=888000 dnslog_tail=dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1|dnsmasq:_reply_one.one.one.one_is_1.1.1.1 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696845"}
{"v":1,"ts":1797696850,"event":"dns_probe_fallback","detail":"one.one.one.one"}
{"v":1,"ts":1797696850,"event":"dns_probe_restart","detail":"one.one.one.one"}
{"v":1,"ts":1797696852,"event":"dns_proxy_start","detail":"pid=40001 engine=dnsmasq upstream=198.19.255.254 fallback=223.5.5.5"}
{"v":1,"ts":1797696856,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
EOF
cat > "$WORK/probe/edge-events.jsonl" <<'EOF'
{"v":1,"ts":1797697000,"event":"dns_probe_fail","detail":"one.one.one.one"}
{"v":1,"ts":1797697002,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=19001 recvq=0 wchan=do_sys_poll load1=1.00 memavail=100 dnslog=50 dnslog_tail=- dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696995"}
{"v":1,"ts":1797697004,"event":"dns_probe_restart","detail":"one.one.one.one"}
{"v":1,"ts":1797697008,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}
EOF
P_BEFORE_LIST=$(ls -A "$WORK/probe")
P_BEFORE_EV=$(cat "$PEV"); P_BEFORE_SZ=$(wc -c < "$PEV" | tr -d ' ')
P_BEFORE_EDGE=$(cat "$WORK/probe/edge-events.jsonl")

# 7.1 不带 --probe-fails：probe 事件只计 events_lines，不产生新分节/新字段
run_to "$WORK/out/probe_noflag" --events "$PEV" --rtt "$RTT" --direct "$DIR"
t_eq "$RC" "0" "probe 夹具不带 --probe-fails rc=0"
OUT=$(cat "$WORK/out/probe_noflag")
t_eq "$(count_events "$WORK/out/probe_noflag")" "0" "probe 夹具无 dns_stopped_watch → 旧事件块 0"
t_eq "$(pcount_blocks "$WORK/out/probe_noflag")" "0" "不带 --probe-fails → 无 probe-fail 块"
t_not_contains "probe_fail" "$OUT" "不带 --probe-fails：不输出任何 probe_fail 字段"
t_not_contains "# --- probe-fails ---" "$OUT" "不带 --probe-fails：无新分节"
t_contains "events_lines=36 malformed=0" "$OUT" "probe 事件仍计入 events_lines（36）"
t_contains "stopped_watch_total=0" "$(summary_for "$WORK/out/probe_noflag")" "probe 夹具旧 summary stopped_watch_total=0"

# 7.2 --probe-fails 主视图（无 --test-window；7 个锚点 A–G）
P="$WORK/out/probe_main"
run_to "$P" --events "$PEV" --rtt "$RTT" --direct "$DIR" --probe-fails
t_eq "$RC" "0" "--probe-fails rc=0"
t_eq "$(wc -c < "$P.err" | tr -d ' ')" "0" "--probe-fails stderr 为空"
t_eq "$(count_events "$P")" "0" "probe 夹具旧事件块仍为 0（新分节不混入 event=）"
t_eq "$(pcount_blocks "$P")" "7" "7 个 probe-fail 块"
t_contains "events_lines=36 malformed=0" "$(cat "$P")" "probe 夹具 events_lines=36"
t_contains "# --- probe-fails ---" "$(cat "$P")" "输出 probe-fails 分节"
t_contains "# --- probe-fail summary ---" "$(cat "$P")" "输出 probe-fail summary 分节"
PSUM_OLD=$(summary_for "$P")
t_contains "stopped_watch_total=0" "$PSUM_OLD" "旧 summary 仍按 stopped_watch 统计"
t_contains "selected=0" "$PSUM_OLD" "旧 summary selected=0"
t_contains "force_fb=1" "$PSUM_OLD" "旧 summary 照旧计 dns_upstream_fallback=1"
t_contains "force_fb_other=1" "$PSUM_OLD" "probe 驱动 fallback 仍归 force_fb_other=1"
t_contains "proxy_start_total=5" "$PSUM_OLD" "旧 summary 照旧计 5 条 proxy_start（含无 restart 的 55555）"
t_contains "follow_proxy_start_events=0" "$PSUM_OLD" "无 stopped_watch → 旧 follow 为 0"

# A：recvq=0 + do_sys_poll + tail reply；+0 fallback；+6 ok；无 restart 的 proxy 不算 follow
B=$(pblock_for "$P" 1797696679)
t_contains "probe_fail=1/7 time=" "$B" "A 是第 1/7 块"
t_contains "ts=1797696679 probe=one.one.one.one scope=natural fails=1" "$B" "A 头部 time/ts/probe/scope/fails"
t_contains "context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll recvq=0 pid=14205 dns_fails=1" "$B" "A recvq=0 是有效零（recvq_zero=1）state=S wchan=do_sys_poll"
t_contains "load1=12.66 load5=12.34 load15=11.60 memavail=3726132 dnslog=883003" "$B" "A load/memavail/dnslog"
t_contains "rchar=1026 wchar=883015 syscr=9 syscw=65403" "$B" "A context 的 rchar/wchar/syscr/syscw 原样输出"
t_contains "dns_probe=fail dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696674" "$B" "A dns_probe/dns_up/probe_ts"
t_contains "tail_last_query=www.msftconnecttest.com tail_last_reply=a39.d.akamai.net tail_lines=3 tail_last_kind=reply" "$B" "A tail 最后一行是 reply"
t_contains "probe_fail_follow_fallback=1 probe_fail_follow_fallback_ts=1797696679 probe_fail_follow_fallback_delta_s=0 probe_fail_follow_fallback_count=1" "$B" "A 同 ts dns_probe_fallback"
t_contains "probe_fail_follow_restart=0 probe_fail_follow_restart_ts=- probe_fail_follow_restart_delta_s=- probe_fail_follow_restart_count=0 probe_fail_follow_restart_deltas=-" "$B" "A 无 restart"
t_contains "probe_fail_follow_proxy_start=0 probe_fail_follow_proxy_start_ts=-" "$B" "A 的 proxy_start 无 restart 前置 → 不算 follow"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696685 probe_fail_follow_ok_delta_s=6" "$B" "A 6s 后 dns_probe_ok 恢复"
t_contains "two_strike=0 fails_min=1" "$B" "A 非 2-strike / fails_min=1"

# B：context 跨秒 +1s 配对；tail 最后一行 query
B=$(pblock_for "$P" 1797696699)
t_contains "probe_fail=2/7 " "$B" "B 是第 2/7 块"
t_contains "context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll recvq=0 pid=14300 dns_fails=1" "$B" "B 配对 +1s 的 dns_probe_fail_context"
t_contains "tail_last_query=config.immersivetranslate.com tail_last_reply=a39.d.akamai.net tail_lines=3 tail_last_kind=query" "$B" "B tail 最后一行是 query"
t_contains "probe_fail_follow_fallback=1 probe_fail_follow_fallback_ts=1797696700 probe_fail_follow_fallback_delta_s=1 probe_fail_follow_fallback_count=1" "$B" "B fallback 在 +1s"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696705 probe_fail_follow_ok_delta_s=6" "$B" "B 锚点→恢复 6s"

# C：2-strike + 两次 restart + upstream_fallback(ttl=120, reason=-) + 两次 proxy + 18s 恢复
B=$(pblock_for "$P" 1797696719)
t_contains "probe_fail=3/7 time=" "$B" "C 是第 3/7 块"
t_contains "context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll recvq=0 pid=15000 dns_fails=1" "$B" "C recvq=0 state=S wchan=do_sys_poll"
t_contains "tail_last_query=- tail_last_reply=a.example tail_lines=3 tail_last_kind=reply" "$B" "C tail 全部 reply → last_query=-"
t_contains "probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797696723 probe_fail_follow_restart_delta_s=4 probe_fail_follow_restart_count=2 probe_fail_follow_restart_deltas=4,9" "$B" "C +4s/+9s 两次 dns_probe_restart"
t_contains "probe_fail_follow_upstream_fallback=1 probe_fail_follow_upstream_fallback_ts=1797696728 probe_fail_follow_upstream_fallback_delta_s=9 probe_fail_follow_upstream_fallback_count=1 probe_fail_follow_upstream_fallback_ttl=120 probe_fail_follow_upstream_fallback_reason=-" "$B" "C +9s dns_upstream_fallback ttl=120（无 shang_burst reason）"
t_contains "probe_fail_follow_proxy_start=1 probe_fail_follow_proxy_start_ts=1797696724 probe_fail_follow_proxy_start_delta_s=5 probe_fail_follow_proxy_start_count=2 probe_fail_follow_proxy_start_pids=20522,22504 probe_fail_follow_proxy_start_after_restart_s=1,2" "$B" "C restart 后 1s/2s 两次 proxy_start（pids 20522,22504）"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696737 probe_fail_follow_ok_delta_s=18" "$B" "C 18s 后恢复"
t_contains "two_strike=1 fails_min=3" "$B" "C 是 2-strike（state!=T 且 restart）fails_min=3"

# D：context 缺失（旧事件）→ 字段全 -，recvq_zero=0/recvq_kind=missing
B=$(pblock_for "$P" 1797696800)
t_contains "probe_fail=4/7 " "$B" "D 是第 4/7 块"
t_contains "context=missing recvq_zero=0 recvq_kind=missing state=- wchan=- recvq=- pid=- dns_fails=-" "$B" "D context 缺失 → 全 -，不是 recvq=0"
t_contains "load1=- load5=- load15=- memavail=- dnslog=-" "$B" "D load/memavail/dnslog 全 -"
t_contains "rchar=- wchar=- syscr=- syscw=-" "$B" "D rchar/wchar/syscr/syscw 全 -"
t_contains "dns_probe=- dns_up=- fail_open=- dns_failover=- vpn=- probe_ts=-" "$B" "D dns_probe/probe_ts 全 -"
t_contains "dnslog_tail=-" "$B" "D dnslog_tail=-"
t_contains "tail_last_query=- tail_last_reply=- tail_lines=0 tail_last_kind=none" "$B" "D tail 全空"
t_contains "probe_fail_follow_fallback=1 probe_fail_follow_fallback_ts=1797696800 probe_fail_follow_fallback_delta_s=0" "$B" "D 缺 context 仍能看到 fallback"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696804 probe_fail_follow_ok_delta_s=4" "$B" "D 4s 后恢复"
t_contains "two_strike=0 fails_min=1" "$B" "D 无 restart"

# E：recvq=-（不可读，不是 0）state=R；tail query；restart+proxy+10s 恢复；fails_min=2
B=$(pblock_for "$P" 1797696810)
t_contains "probe_fail=5/7 " "$B" "E 是第 5/7 块"
t_contains "context=present recvq_zero=0 recvq_kind=unreadable state=R wchan=ep_poll recvq=- pid=15100 dns_fails=1" "$B" "E recvq=- → 不可读/recvq_zero=0（区别于 0）"
t_contains "tail_last_query=ynuf.alipay.com tail_last_reply=i.ytimg.com tail_lines=3 tail_last_kind=query" "$B" "E tail 最后 query=ynuf.alipay.com"
t_contains "probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797696814 probe_fail_follow_restart_delta_s=4 probe_fail_follow_restart_count=1 probe_fail_follow_restart_deltas=4" "$B" "E +4s 单次 restart"
t_contains "probe_fail_follow_upstream_fallback=0 probe_fail_follow_upstream_fallback_ts=-" "$B" "E 无 upstream_fallback"
t_contains "probe_fail_follow_proxy_start=1 probe_fail_follow_proxy_start_ts=1797696816 probe_fail_follow_proxy_start_delta_s=6 probe_fail_follow_proxy_start_count=1 probe_fail_follow_proxy_start_pids=30001 probe_fail_follow_proxy_start_after_restart_s=2" "$B" "E restart 后 2s proxy(30001)"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696820 probe_fail_follow_ok_delta_s=10" "$B" "E 10s 后恢复"
t_contains "two_strike=1 fails_min=2" "$B" "E 是 2-strike（state=R）fails_min=2"

# F：recvq=2304（positive）state=S；tail=-；无恢复；下一锚点前结束 episode
B=$(pblock_for "$P" 1797696830)
t_contains "probe_fail=6/7 " "$B" "F 是第 6/7 块"
t_contains "context=present recvq_zero=0 recvq_kind=positive state=S wchan=wait_woken recvq=2304 pid=15200 dns_fails=1" "$B" "F recvq=2304 → positive/recvq_zero=0"
t_contains "dnslog_tail=-" "$B" "F dnslog_tail=-"
t_contains "tail_last_query=- tail_last_reply=- tail_lines=0 tail_last_kind=none" "$B" "F tail 为空"
t_contains "probe_fail_follow_restart=0 probe_fail_follow_restart_ts=-" "$B" "F 无 restart"
t_contains "probe_fail_follow_ok=0 probe_fail_follow_ok_ts=- probe_fail_follow_ok_delta_s=-" "$B" "F 未恢复（不误取下一锚点的 ok）"
t_contains "two_strike=0 fails_min=1" "$B" "F 无 restart"

# G：state=T → T 首败立即 restart（同 ts），two_strike=0；recvq=0 计入 states=T
B=$(pblock_for "$P" 1797696850)
t_contains "probe_fail=7/7 " "$B" "G 是第 7/7 块"
t_contains "context=present recvq_zero=1 recvq_kind=zero state=T wchan=0 recvq=0 pid=15300 dns_fails=1" "$B" "G state=T + recvq=0"
t_contains "tail_last_query=one.one.one.one tail_last_reply=one.one.one.one tail_lines=2 tail_last_kind=reply" "$B" "G tail 最后一行 reply"
t_contains "probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797696850 probe_fail_follow_restart_delta_s=0 probe_fail_follow_restart_count=1 probe_fail_follow_restart_deltas=0" "$B" "G T 立即 restart（delta=0）"
t_contains "probe_fail_follow_proxy_start=1 probe_fail_follow_proxy_start_ts=1797696852 probe_fail_follow_proxy_start_delta_s=2 probe_fail_follow_proxy_start_count=1 probe_fail_follow_proxy_start_pids=40001 probe_fail_follow_proxy_start_after_restart_s=2" "$B" "G restart 后 2s proxy(40001)"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696856 probe_fail_follow_ok_delta_s=6" "$B" "G 6s 后恢复"
t_contains "two_strike=0 fails_min=1" "$B" "G state=T 立即重启不算 2-strike；fails_min=1"

# 7.2 汇总
PSUM=$(pf_summary_for "$P")
t_contains "probe_fail_total=7" "$PSUM" "probe_fail_total=7"
t_contains "probe_fail_selected=7" "$PSUM" "probe_fail_selected=7"
t_contains "probe_fail_test=0" "$PSUM" "probe_fail_test=0"
t_contains "probe_fail_natural=7" "$PSUM" "probe_fail_natural=7"
t_contains "probe_fail_with_context=6" "$PSUM" "probe_fail_with_context=6（D 缺）"
t_contains "probe_fail_without_context=1" "$PSUM" "probe_fail_without_context=1"
t_contains "probe_fail_recvq_zero=4" "$PSUM" "probe_fail_recvq_zero=4（A/B/C/G；E 的 - 与 F 的 2304 不算）"
t_contains "probe_fail_recvq_zero_context=4" "$PSUM" "probe_fail_recvq_zero_context=4"
t_contains "probe_fail_recvq_zero_states=S=3,T=1" "$PSUM" "recvq=0 的 state 分布 S=3,T=1"
t_contains "probe_fail_recvq_zero_tail_reply=3" "$PSUM" "recvq=0 且 tail 最后一行为 reply=3（A/C/G）"
t_contains "probe_fail_recvq_zero_tail_query=1" "$PSUM" "recvq=0 且 tail 最后一行为 query=1（B）"
t_contains "probe_fail_recvq_zero_restart=2" "$PSUM" "recvq=0 后 restart=2（C/G）"
t_contains "probe_fail_recvq_zero_upstream_fallback=1" "$PSUM" "recvq=0 后 upstream_fallback=1（C）"
t_contains "probe_fail_recvq_zero_recovered=4" "$PSUM" "recvq=0 后恢复=4"
t_contains "probe_fail_recvq_positive=1" "$PSUM" "recvq positive=1（F）"
t_contains "probe_fail_recvq_unreadable=1" "$PSUM" "recvq unreadable=1（E）"
t_contains "probe_fail_recvq_missing=1" "$PSUM" "recvq missing=1（D）"
t_contains "probe_fail_fallback=7" "$PSUM" "probe_fail_fallback=7（dns_probe_fallback 块数）"
t_contains "probe_fail_fallback_events=7" "$PSUM" "probe_fail_fallback_events=7"
t_contains "probe_fail_restart=3" "$PSUM" "probe_fail_restart=3（C/E/G 块）"
t_contains "probe_fail_restart_events=4" "$PSUM" "probe_fail_restart_events=4（C 两次）"
t_contains "probe_fail_two_strike=2" "$PSUM" "probe_fail_two_strike=2（C/E；G 是 T 立即）"
t_contains "probe_fail_upstream_fallback=1" "$PSUM" "probe_fail_upstream_fallback=1"
t_contains "probe_fail_upstream_fallback_events=1" "$PSUM" "probe_fail_upstream_fallback_events=1"
t_contains "probe_fail_proxy_start=3" "$PSUM" "probe_fail_proxy_start=3（C/E/G；A 的孤儿 proxy 不算）"
t_contains "probe_fail_proxy_start_events=4" "$PSUM" "probe_fail_proxy_start_events=4"
t_contains "probe_fail_recovered=6" "$PSUM" "probe_fail_recovered=6（F 未恢复）"
t_contains "probe_fail_recovery_delay_max=18" "$PSUM" "锚点→恢复最大延迟=18"
t_contains "probe_fail_recovery_delay_avg=8.3" "$PSUM" "锚点→恢复平均=50/6=8.3"
t_contains "probe_fail_fallback_recovered=6" "$PSUM" "fallback→恢复可算 6"
t_contains "probe_fail_fallback_recovery_delay_max=18" "$PSUM" "dns_probe_fallback→恢复最大=18"
t_contains "probe_fail_fallback_recovery_delay_avg=8.2" "$PSUM" "dns_probe_fallback→恢复平均=49/6=8.2"
t_contains "probe_fail_upstream_fallback_recovered=1" "$PSUM" "dns_upstream_fallback→恢复可算 1"
t_contains "probe_fail_upstream_fallback_recovery_delay_max=9" "$PSUM" "dns_upstream_fallback→恢复最大=9"
t_contains "probe_fail_upstream_fallback_recovery_delay_avg=9.0" "$PSUM" "dns_upstream_fallback→恢复平均=9.0"
t_contains "probe_fail_tail_query=4" "$PSUM" "probe_fail_tail_query=4（A/B/E/G 有可解析 query）"
t_contains "probe_fail_tail_last_reply=3" "$PSUM" "tail 最后一行 reply=3（A/C/G）"
t_contains "probe_fail_tail_last_query=2" "$PSUM" "tail 最后一行 query=2（B/E）"
t_contains "probe_fail_tail_none=2" "$PSUM" "tail none=2（D/F）"

# 7.3 --test-window 给 probe_fail 锚点标 scope（drill 窗口 00:11:19–00:12:17 → A/B/C=test）
PTW="$WORK/out/probe_tw"
run_to "$PTW" --events "$PEV" --rtt "$RTT" --direct "$DIR" --probe-fails --test-window 1797696679-1797696737
t_eq "$RC" "0" "--probe-fails --test-window rc=0"
t_contains "ts=1797696679 probe=one.one.one.one scope=test fails=1" "$(pblock_for "$PTW" 1797696679)" "test-window 内 A → scope=test"
t_contains "ts=1797696699 probe=one.one.one.one scope=test fails=1" "$(pblock_for "$PTW" 1797696699)" "test-window 内 B → scope=test"
t_contains "ts=1797696719 probe=one.one.one.one scope=test fails=1" "$(pblock_for "$PTW" 1797696719)" "test-window 内 C（00:11:59）→ scope=test"
t_contains "ts=1797696800 probe=one.one.one.one scope=natural fails=1" "$(pblock_for "$PTW" 1797696800)" "窗口外 D → scope=natural"
PTWSUM=$(pf_summary_for "$PTW")
t_contains "probe_fail_test=3" "$PTWSUM" "probe_fail_test=3（A/B/C）"
t_contains "probe_fail_natural=4" "$PTWSUM" "probe_fail_natural=4（D/E/F/G）"
t_contains "probe_fail_total=7" "$PTWSUM" "test-window 不改 probe_fail_total"
t_contains "probe_fail_recvq_zero=4" "$PTWSUM" "recvq_zero 仍按全部选中锚点=4（含 test）"
t_contains "probe_fail_recvq_zero_states=S=3,T=1" "$PTWSUM" "test-window 不改 recvq_zero_states"

# 7.4 --since/--until 只筛锚点；episode follow 仍看整个文件（可越过 until）
PW="$WORK/out/probe_win"
run_to "$PW" --events "$PEV" --rtt "$RTT" --direct "$DIR" --probe-fails --since 1797696719 --until 1797696719
t_eq "$RC" "0" "--probe-fails --since/--until rc=0"
t_eq "$(pcount_blocks "$PW")" "1" "窗口 [1797696719,1797696719] 只选 C 一个锚点"
B=$(pblock_for "$PW" 1797696719)
t_contains "probe_fail=1/1 " "$B" "C 重新编号为 1/1"
t_contains "probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797696723 probe_fail_follow_restart_delta_s=4 probe_fail_follow_restart_count=2" "$B" "--until 不截断 follow：仍看到 6723/6728 restart"
t_contains "probe_fail_follow_upstream_fallback=1 probe_fail_follow_upstream_fallback_ts=1797696728 probe_fail_follow_upstream_fallback_delta_s=9" "$B" "--until 后仍看到 6728 upstream_fallback"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696737 probe_fail_follow_ok_delta_s=18" "$B" "--until 后仍看到 6737 恢复"
PWSUM=$(pf_summary_for "$PW")
t_contains "probe_fail_total=7" "$PWSUM" "total 仍是全文件 7（不受 since/until 影响）"
t_contains "probe_fail_selected=1" "$PWSUM" "selected=1"
t_contains "probe_fail_recvq_zero=1" "$PWSUM" "选中 1 个 recvq_zero"
t_contains "probe_fail_recvq_zero_states=S=1" "$PWSUM" "选中 recvq_zero_states=S=1"
t_contains "probe_fail_restart=1" "$PWSUM" "probe_fail_restart=1 块"
t_contains "probe_fail_restart_events=2" "$PWSUM" "probe_fail_restart_events=2"
t_contains "probe_fail_two_strike=1" "$PWSUM" "two_strike=1"
t_contains "probe_fail_upstream_fallback=1" "$PWSUM" "upstream_fallback=1"
t_contains "probe_fail_recovered=1" "$PWSUM" "recovered=1"
t_contains "probe_fail_recovery_delay_max=18" "$PWSUM" "recovery_delay_max=18"
t_contains "probe_fail_recovery_delay_avg=18.0" "$PWSUM" "recovery_delay_avg=18.0"
t_contains "probe_fail_upstream_fallback_recovery_delay_max=9" "$PWSUM" "upstream_fallback→恢复 max=9"
t_contains "probe_fail_upstream_fallback_recovery_delay_avg=9.0" "$PWSUM" "upstream_fallback→恢复 avg=9.0"
t_contains "probe_fail_tail_last_reply=1" "$PWSUM" "C tail_last_kind=reply"

# 7.5 --last N 对 probe_fail 锚点同样生效（与 stopped_watch 各自取最后 N 个）
PL="$WORK/out/probe_last2"
run_to "$PL" --events "$PEV" --rtt "$RTT" --direct "$DIR" --probe-fails --last 2
t_eq "$RC" "0" "--probe-fails --last 2 rc=0"
t_eq "$(pcount_blocks "$PL")" "2" "--last 2 → 2 个 probe-fail 块（F/G）"
t_contains "probe_fail=1/2 time=" "$(pblock_for "$PL" 1797696830)" "F 重新编号为 1/2"
t_contains "probe_fail=2/2 time=" "$(pblock_for "$PL" 1797696850)" "G 重新编号为 2/2"
PLSUM=$(pf_summary_for "$PL")
t_contains "probe_fail_total=7" "$PLSUM" "--last 不改 probe_fail_total=7"
t_contains "probe_fail_selected=2" "$PLSUM" "--last 2 → probe_fail_selected=2"
t_contains "probe_fail_recovered=1" "$PLSUM" "--last 2 仅 G 恢复"
t_contains "probe_fail_recovery_delay_max=6" "$PLSUM" "--last 2 recovery max=6"
t_contains "probe_fail_recovery_delay_avg=6.0" "$PLSUM" "--last 2 recovery avg=6.0"
t_contains "probe_fail_restart=1" "$PLSUM" "--last 2 restart 块=1（G）"
t_contains "probe_fail_restart_events=1" "$PLSUM" "--last 2 restart_events=1"
t_contains "probe_fail_two_strike=0" "$PLSUM" "--last 2 two_strike=0（G 是 T 立即）"
t_contains "probe_fail_proxy_start=1" "$PLSUM" "--last 2 proxy 块=1"
t_contains "probe_fail_proxy_start_events=1" "$PLSUM" "--last 2 proxy_events=1"
t_contains "probe_fail_recvq_zero=1" "$PLSUM" "--last 2 recvq_zero=1（G）"
t_contains "probe_fail_recvq_zero_states=T=1" "$PLSUM" "--last 2 recvq_zero_states=T=1"
t_contains "probe_fail_recvq_positive=1" "$PLSUM" "--last 2 positive=1（F）"
t_contains "probe_fail_tail_query=1" "$PLSUM" "--last 2 tail_query=1（G）"
t_contains "probe_fail_tail_none=1" "$PLSUM" "--last 2 tail_none=1（F）"

# 7.6 无 probe_fail 的主夹具：加 --probe-fails 时旧 blocks/summary 与默认输出逐字节一致；新分节全 0
PF0="$WORK/out/main_pf"
run_to "$PF0" --date 2026-12-19 --test-window 1797610300-1797610600 --probe-fails
t_eq "$RC" "0" "主夹具（无 probe_fail）+ --probe-fails rc=0"
t_eq "$(wc -c < "$PF0.err" | tr -d ' ')" "0" "主夹具 + --probe-fails stderr 为空"
t_eq "$(count_events "$PF0")" "9" "主夹具 + --probe-fails 旧事件块仍 9"
t_eq "$(pcount_blocks "$PF0")" "0" "主夹具无 dns_probe_fail → 0 个 probe-fail 块"
t_eq "$(old_prefix_for "$PF0")" "$(cat "$MAIN")" "--probe-fails 的旧 blocks/summary 与默认输出完全一致（逐行文本）"
t_not_contains "# --- probe-fails ---" "$(cat "$MAIN")" "默认输出（无 --probe-fails）无 probe-fails 分节"
t_not_contains "probe_fail" "$(cat "$MAIN")" "默认输出（无 --probe-fails）无 probe_fail 字段"
PFZ=$(pf_summary_for "$PF0")
t_contains "probe_fail_total=0" "$PFZ" "无 probe_fail 时 total=0"
t_contains "probe_fail_selected=0" "$PFZ" "无 probe_fail 时 selected=0"
t_contains "probe_fail_test=0" "$PFZ" "无 probe_fail 时 test=0"
t_contains "probe_fail_natural=0" "$PFZ" "无 probe_fail 时 natural=0"
t_contains "probe_fail_with_context=0" "$PFZ" "无 probe_fail 时 with_context=0"
t_contains "probe_fail_without_context=0" "$PFZ" "无 probe_fail 时 without_context=0"
t_contains "probe_fail_recvq_zero=0" "$PFZ" "无 probe_fail 时 recvq_zero=0"
t_contains "probe_fail_recvq_zero_states=none" "$PFZ" "无 probe_fail 时 recvq_zero_states=none"
t_contains "probe_fail_restart=0" "$PFZ" "无 probe_fail 时 restart=0"
t_contains "probe_fail_fallback=0" "$PFZ" "无 probe_fail 时 fallback=0"
t_contains "probe_fail_recovered=0" "$PFZ" "无 probe_fail 时 recovered=0"
t_contains "probe_fail_recovery_delay_max=0" "$PFZ" "无 probe_fail 时 recovery max=0"
t_contains "probe_fail_recovery_delay_avg=0.0" "$PFZ" "无 probe_fail 时 recovery avg=0.0"
t_contains "probe_fail_fallback_recovery_delay_avg=0.0" "$PFZ" "无 probe_fail 时 fallback→恢复 avg=0.0"
t_contains "probe_fail_upstream_fallback_recovery_delay_avg=0.0" "$PFZ" "无 probe_fail 时 upstream_fallback→恢复 avg=0.0"
t_contains "probe_fail_tail_none=0" "$PFZ" "无 probe_fail 时 tail_none=0"
t_contains "probe_fail_proxy_start_events=0" "$PFZ" "无 probe_fail 时 proxy_start_events=0"

# 7.6b 缺 / 空 events + --probe-fails：仍是零汇总（缺 events rc=1，空 events rc=0）
run_to "$WORK/out/probe_miss" --events "$WORK/nope-probe.jsonl" --rtt "$RTT" --direct "$DIR" --probe-fails
t_eq "$RC" "1" "缺 events + --probe-fails rc=1"
t_contains "probe_fail_total=0" "$(pf_summary_for "$WORK/out/probe_miss")" "缺 events：probe_fail_total=0"
t_contains "probe_fail_recvq_zero_states=none" "$(pf_summary_for "$WORK/out/probe_miss")" "缺 events：recvq_zero_states=none"
run_to "$WORK/out/probe_empty" --events "$WORK/empty/events.jsonl" --rtt "$WORK/empty/rtt.tsv" --direct "$WORK/empty/direct.tsv" --probe-fails
t_eq "$RC" "0" "空 events + --probe-fails rc=0"
t_eq "$(pcount_blocks "$WORK/out/probe_empty")" "0" "空 events：0 个 probe-fail 块"
t_contains "probe_fail_total=0" "$(pf_summary_for "$WORK/out/probe_empty")" "空 events：probe_fail_total=0"
t_contains "probe_fail_recovery_delay_avg=0.0" "$(pf_summary_for "$WORK/out/probe_empty")" "空 events：recovery avg=0.0"

# 7.6c 边界：context 在 +2s（超出 +1s 窗口 → 不配对）；缺 context 但有 restart → two_strike=-（无法区分 T 立即）
run_to "$WORK/out/probe_edge" --events "$WORK/probe/edge-events.jsonl" --rtt "$RTT" --direct "$DIR" --probe-fails
t_eq "$RC" "0" "probe 边界夹具（+2s context）rc=0"
t_eq "$(pcount_blocks "$WORK/out/probe_edge")" "1" "probe 边界夹具 1 个块"
B=$(pblock_for "$WORK/out/probe_edge" 1797697000)
t_contains "context=missing recvq_zero=0 recvq_kind=missing state=- wchan=- recvq=- pid=- dns_fails=-" "$B" "+2s 的 context 超出窗口 → 不配对（context=missing）"
t_contains "probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797697004 probe_fail_follow_restart_delta_s=4 probe_fail_follow_restart_count=1" "$B" "缺 context 仍能看 restart"
t_contains "two_strike=- fails_min=1" "$B" "缺 context + restart → two_strike=-（不能推断 2-strike）；fails_min=1"
t_contains "probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797697008 probe_fail_follow_ok_delta_s=8" "$B" "边界夹具 8s 后恢复"
PESUM=$(pf_summary_for "$WORK/out/probe_edge")
t_contains "probe_fail_total=1" "$PESUM" "边界夹具 total=1"
t_contains "probe_fail_with_context=0" "$PESUM" "边界夹具 with_context=0（孤立 context 不计）"
t_contains "probe_fail_recvq_zero=0" "$PESUM" "边界夹具 recvq_zero=0（未配到 context）"
t_contains "probe_fail_recvq_zero_states=none" "$PESUM" "边界夹具 recvq_zero_states=none"
t_contains "probe_fail_two_strike=0" "$PESUM" "边界夹具未证实 2-strike → two_strike 计数 0"
t_contains "probe_fail_restart=1" "$PESUM" "边界夹具 restart 块=1"
t_contains "probe_fail_recovered=1" "$PESUM" "边界夹具 recovered=1"

# 7.7 probe 夹具只读（新增运行不创建/不修改/不删除任何输入文件）
t_eq "$(ls -A "$WORK/probe")" "$P_BEFORE_LIST" "probe 输入目录文件集合未变（不创建/删除文件）"
t_eq "$(cat "$PEV")" "$P_BEFORE_EV" "probe events 文件内容未变"
t_eq "$(wc -c < "$PEV" | tr -d ' ')" "$P_BEFORE_SZ" "probe events 大小未变"
t_eq "$(cat "$WORK/probe/edge-events.jsonl")" "$P_BEFORE_EDGE" "probe 边界 events 文件内容未变"

t_summary
