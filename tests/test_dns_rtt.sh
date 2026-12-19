#!/system/bin/sh
# tests/test_dns_rtt.sh —— 1.88 上游 DNS RTT 采样工具 tools/dns-rtt.sh（离线，fake ah-netd）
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
t_contains "--rtt" "$SRC" "调用 ah-netd dnsprobe --rtt"
t_contains "rtt_ms=" "$SRC" "解析 rtt_ms= 输出"
t_contains 'dns-rtt.sh" start 30' "$(cat "$ROOT/service.sh")" "1.88：service.sh 开机自启 dns-rtt（30s）"
t_contains 'sample_line' "$SRC" "sample_line 存在"
t_contains 'probe_ms' "$SRC" "probe_ms 存在"
sh -n "$ROOT/service.sh" 2>/dev/null; t_eq "$?" "0" "service.sh 语法正确"

echo "== 2. 假 ah-netd 与配置 =="
FAKE="$WORK/ah-netd"
cat > "$FAKE" <<'EOF'
#!/bin/sh
srv=""; prev=""
for a in "$@"; do
  [ "$prev" = "--server" ] && srv="$a"
  prev="$a"
done
echo "$srv" >> "$FAKE_CALLS"
case "$srv" in
  198.19.255.254) echo 1.1.1.1; echo 1.0.0.1; echo "rtt_ms=12" >&2; exit 0 ;;
  223.5.5.5) echo 1.1.1.1; echo "rtt_ms=45" >&2; exit 0 ;;
  10.0.0.9) echo "rtt_ms=999" >&2; exit 1 ;;
  10.0.0.10) echo "rtt_ms=25" >&2; exit 0 ;;
  *) echo "rtt_ms=7" >&2; exit 0 ;;
esac
EOF
chmod +x "$FAKE"
CONF="$WORK/config.conf"
printf 'VPN_SHARE_DNS_FALLBACK=223.5.5.5\nDNS_PROBE_NAME=one.one.one.one\n' > "$CONF"
export FAKE_CALLS="$WORK/calls.txt" AH_NET_DIR="$WORK/net" AH_NETD_BIN="$FAKE" DNS_RTT_CONF="$CONF" \
       DNS_RTT_OUT="$WORK/net/dns-rtt.tsv" DNS_RTT_PIDFILE="$WORK/rtt.pid"
: > "$FAKE_CALLS"
printf '198.19.255.254\n' > "$WORK/net/dns.up"

echo "== 3. sample：主/备各一次，7 列 TSV =="
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "7" "sample 7 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "198.19.255.254" "primary = dns.up"
t_eq "$(printf '%s\n' "$OUT" | cut -f3)" "223.5.5.5" "fallback = config VPN_SHARE_DNS_FALLBACK"
t_eq "$(printf '%s\n' "$OUT" | cut -f4,5)" "12	0" "primary_ms=12 / rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "45	0" "fallback_ms=45 / rc=0"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "2" "分别探测主/备（2 次调用）"
t_contains "198.19.255.254" "$(cat "$FAKE_CALLS")" "调用 primary"
t_contains "223.5.5.5" "$(cat "$FAKE_CALLS")" "调用 fallback"
t_contains "--name" "$SRC" "传查询名"
t_contains "--timeout 1s" "$SRC" "探测超时 1s"

echo "== 4. 主=备（fail-open 时）→ fallback 不重复探测 =="
: > "$FAKE_CALLS"; printf '223.5.5.5\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3)" "223.5.5.5	223.5.5.5" "primary=fallback=223.5.5.5"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7)" "-	-" "主=备时 fallback 列 -/-"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' ')" "1" "只探测 1 次（不重复）"
t_eq "$(printf '%s\n' "$OUT" | cut -f4)" "45" "primary_ms=45"

echo "== 5. 主上游失败/缺失 =="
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

echo "== 6. report：avg/max/failures =="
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
sh "$S" report "$WORK/nope.tsv" >/dev/null 2>&1; t_nonzero $? "report 缺文件非 0"
sh "$S" bogus >/dev/null 2>&1; t_nonzero $? "未知子命令非 0"

echo "== 7. status（未运行） =="
OUT=$(sh "$S" status 2>&1)
t_contains "not running" "$OUT" "未运行时 status=not running"

t_summary
