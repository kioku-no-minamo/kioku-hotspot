#!/system/bin/sh
# tests/test_dns_rtt.sh —— 上游 DNS RTT 采样工具 tools/dns-rtt.sh（离线，fake ah-netd；1.92 多域名）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_dnsrtt.$$"
rm -rf "$WORK"; mkdir -p "$WORK/net"
trap 'rm -rf "$WORK"' EXIT INT TERM
S="$ROOT/tools/dns-rtt.sh"
SRC=$(cat "$S")

echo "== 1. 静态 / 用法 =="
sh -n "$S" 2>/dev/null; t_eq "$?" "0" "dns-rtt.sh 语法正确"
HELP=$(sh "$S" --help 2>&1)
t_contains "dns-rtt.sh start" "$HELP" "help 说明 start"
t_contains "dns-rtt.tsv" "$HELP" "help 说明输出文件"
t_contains "DNS_RTT_NAMES" "$HELP" "1.92：help 说明 DNS_RTT_NAMES 覆盖"
t_contains "extras" "$HELP" "1.92：help 说明 extras 列"
t_contains "--rtt" "$SRC" "调用 ah-netd dnsprobe --rtt"
t_contains "rtt_ms=" "$SRC" "解析 rtt_ms= 输出"
t_contains 'dns-rtt.sh" start 30' "$(cat "$ROOT/service.sh")" "1.88：service.sh 开机自启 dns-rtt（30s）"
t_contains 'sample_line' "$SRC" "sample_line 存在"
t_contains 'probe_ms' "$SRC" "probe_ms 存在"
t_contains "www.msftconnecttest.com" "$SRC" "1.92：默认多域名含 www.msftconnecttest.com"
t_contains "www.google.com" "$SRC" "1.92：默认多域名含 www.google.com"
t_contains "www.youtube.com" "$SRC" "1.92：默认多域名含 www.youtube.com"
t_contains 'primary_rc\tfallback_ms\tfallback_rc\textras' "$SRC" "run 新文件写入 8 列 header"
sh -n "$ROOT/service.sh" 2>/dev/null; t_eq "$?" "0" "service.sh 语法正确"

echo "== 2. 假 ah-netd 与配置（按 server + name 应答） =="
FAKE="$WORK/ah-netd"
cat > "$FAKE" <<'EOF'
#!/bin/sh
srv=""; name=""; prev=""
for a in "$@"; do
  [ "$prev" = "--server" ] && srv="$a"
  [ "$prev" = "--name" ] && name="$a"
  prev="$a"
done
echo "$srv:$name" >> "$FAKE_CALLS"
case "$srv:$name" in
  "198.19.255.254:one.one.one.one") echo 1.1.1.1; echo 1.0.0.1; echo "rtt_ms=12" >&2; exit 0 ;;
  "198.19.255.254:www.msftconnecttest.com") echo 1.1.1.1; echo "rtt_ms=14" >&2; exit 0 ;;
  "198.19.255.254:www.google.com") echo 1.1.1.1; echo "rtt_ms=35" >&2; exit 0 ;;
  "198.19.255.254:www.youtube.com") echo 1.1.1.1; echo "rtt_ms=28" >&2; exit 0 ;;
  "198.19.255.254:www.example.com") echo 1.1.1.1; echo "rtt_ms=22" >&2; exit 0 ;;
  "198.19.255.254:www.fast.example") echo 1.1.1.1; echo "rtt_ms=13" >&2; exit 0 ;;
  "198.19.255.254:www.lag.example") echo 1.1.1.1; echo "rtt_ms=900" >&2; exit 0 ;;
  "198.19.255.254:www.slow.example") echo "rtt_ms=777" >&2; exit 1 ;;
  "223.5.5.5:one.one.one.one") echo 1.1.1.1; echo "rtt_ms=45" >&2; exit 0 ;;
  "223.5.5.5:"*) echo "rtt_ms=999" >&2; exit 1 ;;
  "10.0.0.9:"*) echo "rtt_ms=999" >&2; exit 1 ;;
  "10.0.0.10:one.one.one.one") echo "rtt_ms=25" >&2; exit 0 ;;
  *) echo "rtt_ms=7" >&2; exit 0 ;;
esac
EOF
chmod +x "$FAKE"
CONF="$WORK/config.conf"
printf 'VPN_SHARE_DNS_FALLBACK=223.5.5.5\nDNS_PROBE_NAME=one.one.one.one\n' > "$CONF"
export FAKE_CALLS="$WORK/calls.txt" AH_NET_DIR="$WORK/net" AH_NETD_BIN="$FAKE" DNS_RTT_CONF="$CONF" \
       DNS_RTT_OUT="$WORK/net/dns-rtt.tsv" DNS_RTT_PIDFILE="$WORK/rtt.pid"
unset DNS_RTT_NAMES
: > "$FAKE_CALLS"
printf '198.19.255.254\n' > "$WORK/net/dns.up"

echo "== 3. sample：默认多域名（旧 7 列 + extras） =="
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "8" "sample 8 列（旧 7 列 + extras）"
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "198.19.255.254" "primary = dns.up"
t_eq "$(printf '%s\n' "$OUT" | cut -f3)" "223.5.5.5" "fallback = config VPN_SHARE_DNS_FALLBACK"
t_eq "$(printf '%s\n' "$OUT" | cut -f4,5)" "12	0" "primary_ms=12 / rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "45	0" "fallback_ms=45 / rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f8)" "www.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0" "extras = 默认 3 域名（只测 primary）"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "5" "每样本 5 次探测（primary + 3 extra + fallback）"
t_contains "198.19.255.254:www.msftconnecttest.com" "$(cat "$FAKE_CALLS")" "调用 primary + msftconnecttest"
t_contains "198.19.255.254:www.google.com" "$(cat "$FAKE_CALLS")" "调用 primary + google"
t_contains "198.19.255.254:www.youtube.com" "$(cat "$FAKE_CALLS")" "调用 primary + youtube"
t_contains "198.19.255.254:one.one.one.one" "$(cat "$FAKE_CALLS")" "调用 primary + base 域名"
t_contains "223.5.5.5:one.one.one.one" "$(cat "$FAKE_CALLS")" "调用 fallback + base 域名"
t_not_contains "223.5.5.5:www." "$(cat "$FAKE_CALLS")" "额外域名不测 fallback"
t_contains "--name" "$SRC" "传查询名"
t_contains "--timeout 1s" "$SRC" "探测超时 1s"

echo "== 4. DNS_RTT_NAMES 覆盖 / 去重 / 关闭 =="
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES="www.example.com, www.google.com  www.google.com bad/name one.one.one.one" sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f8)" "www.example.com=22/0;www.google.com=35/0" "覆盖：逗号/空格、过滤 base/重复/非法名"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "4" "覆盖后只探测有效额外域名（4 次）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES= sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "8" "DNS_RTT_NAMES= 仍输出 8 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f8)" "" "DNS_RTT_NAMES= 关闭额外域名（extras 为空）"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "2" "关闭额外域名只测主/备（2 次）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES=- sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f8)" "" "DNS_RTT_NAMES=- 也关闭额外域名"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "2" "DNS_RTT_NAMES=- 只测主/备（2 次）"
export DNS_RTT_NAMES=""

echo "== 5. 旧列语义：主/备各一次（extras 关闭） =="
: > "$FAKE_CALLS"; printf '198.19.255.254\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "198.19.255.254" "primary = dns.up"
t_eq "$(printf '%s\n' "$OUT" | cut -f4,5)" "12	0" "primary_ms=12 / rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "45	0" "fallback_ms=45 / rc=0"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "2" "extras 关闭：主/备各探测一次"

echo "== 6. 主=备（fail-open 时）→ fallback 不重复探测 =="
: > "$FAKE_CALLS"; printf '223.5.5.5\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3)" "223.5.5.5	223.5.5.5" "primary=fallback=223.5.5.5"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "-	-" "主=备时 fallback 列 -/-"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "1" "只探测 1 次（不重复）"
t_eq "$(printf '%s\n' "$OUT" | cut -f4)" "45" "primary_ms=45"

echo "== 7. 主上游失败/缺失 =="
: > "$FAKE_CALLS"; printf '10.0.0.9\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "10.0.0.9" "primary=10.0.0.9"
t_eq "$(printf '%s\n' "$OUT" | cut -f4,5)" "999	1" "失败仍有 rtt_ms / rc=1"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "45	0" "fallback 正常"
printf '10.0.0.10\n' > "$WORK/net/dns.up"; : > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f4,5)" "25	0" "另一 RTT 值（25ms）"
rm -f "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,4,5)" "-	-	-" "dns.up 缺失 → primary/ms/rc 均 -"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "45	0" "主缺失时 fallback 仍采样"

echo "== 8. report：旧 7 列 avg/max/failures + base 域名 =="
RF="$WORK/rtt.tsv"
{ printf '%s\n' "$(printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc' | tr ' ' '\t')"
  printf '1000\t198.19.255.254\t223.5.5.5\t12\t0\t45\t0\n'
  printf '1030\t198.19.255.254\t223.5.5.5\t30\t0\t50\t0\n'
  printf '1060\t10.0.0.9\t223.5.5.5\t-\t1\t50\t0\n'
} > "$RF"
R=$(sh "$S" report "$RF" 2>&1)
t_contains "samples=3 span_s=60" "$R" "report 样本/跨度"
t_contains "primary=198.19.255.254 fallback=223.5.5.5" "$R" "report 记录主/备名"
t_contains "primary_avg_ms=21.0 primary_max_ms=30 primary_failures=1" "$R" "primary avg（12,30）/max/failure"
t_contains "fallback_avg_ms=48.3 fallback_max_ms=50 fallback_failures=0" "$R" "fallback avg（45,50,50）/max"
t_contains "domain=one.one.one.one upstream=primary samples=3 avg_ms=21.0 max_ms=30 failures=1" "$R" "旧 7 列文件也输出 base 域名汇总"
t_not_contains "domain=www." "$R" "旧 7 列文件没有额外域名行"
sh "$S" report "$WORK/nope.tsv" >/dev/null 2>&1; t_nonzero $? "report 缺文件非 0"
sh "$S" bogus >/dev/null 2>&1; t_nonzero $? "未知子命令非 0"

echo "== 9. report：旧行+新行混合；各域名 avg/max/fail（区分单域名正常/其它慢） =="
RFM="$WORK/rtt-multi.tsv"
{ printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\n'
  printf '1000\t198.19.255.254\t223.5.5.5\t12\t0\t45\t0\n'
  printf '1030\t198.19.255.254\t223.5.5.5\t30\t0\t50\t0\n'
  printf '1060\t10.0.0.9\t223.5.5.5\t-\t1\t50\t0\twww.msftconnecttest.com=1200/1;www.google.com=900/0;www.youtube.com=28/0\n'
  printf '1090\t198.19.255.254\t223.5.5.5\t20\t0\t47\t0\twww.msftconnecttest.com=16/0;www.google.com=20/0;www.youtube.com=-/124\n'
} > "$RFM"
R=$(sh "$S" report "$RFM" 2>&1)
t_contains "samples=4 span_s=90" "$R" "混合文件：样本/跨度（旧行+新行）"
t_contains "primary_avg_ms=20.7 primary_max_ms=30 primary_failures=1" "$R" "混合文件：primary 汇总沿用旧逻辑"
t_contains "fallback_avg_ms=48.0 fallback_max_ms=50 fallback_failures=0" "$R" "混合文件：fallback 汇总"
t_contains "domain=one.one.one.one upstream=primary samples=4 avg_ms=20.7 max_ms=30 failures=1" "$R" "base 域名汇总（含旧行）"
t_contains "domain=www.msftconnecttest.com upstream=primary samples=2 avg_ms=608.0 max_ms=1200 failures=1" "$R" "msft：avg(1200,16)/max/fail=1"
t_contains "domain=www.google.com upstream=primary samples=2 avg_ms=460.0 max_ms=900 failures=0" "$R" "google：avg(900,20)/max/0"
t_contains "domain=www.youtube.com upstream=primary samples=2 avg_ms=28.0 max_ms=28 failures=1" "$R" "youtube：-/124 计入 samples/fail 但不进 avg"

echo "== 10. 多域名端到端：单域名正常、其它域名慢/失败 → sample 编码 + report 可见 =="
: > "$FAKE_CALLS"; printf '198.19.255.254\n' > "$WORK/net/dns.up"
SAMPLE=$(DNS_RTT_NAMES="www.fast.example www.lag.example www.slow.example" sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$SAMPLE" | cut -f4)" "12" "base 域名正常（12ms）"
t_eq "$(printf '%s\n' "$SAMPLE" | cut -f8)" "www.fast.example=13/0;www.lag.example=900/0;www.slow.example=777/1" "同一 primary：fast 正常 / lag 慢 / slow 失败"
RS="$WORK/rtt-slow.tsv"
{ printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\n'
  printf '%s\n' "$SAMPLE"
} > "$RS"
R=$(sh "$S" report "$RS" 2>&1)
t_contains "domain=one.one.one.one upstream=primary samples=1 avg_ms=12.0 max_ms=12 failures=0" "$R" "base 正常（12ms/0 fail）"
t_contains "domain=www.fast.example upstream=primary samples=1 avg_ms=13.0 max_ms=13 failures=0" "$R" "fast 正常（13ms）"
t_contains "domain=www.lag.example upstream=primary samples=1 avg_ms=900.0 max_ms=900 failures=0" "$R" "lag 慢（900ms，rc=0）"
t_contains "domain=www.slow.example upstream=primary samples=1 avg_ms=777.0 max_ms=777 failures=1" "$R" "slow 失败（777ms/rc=1）"

echo "== 11. status（未运行） =="
OUT=$(sh "$S" status 2>&1)
t_contains "not running" "$OUT" "未运行时 status=not running"

t_summary
