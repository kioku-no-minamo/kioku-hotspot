#!/system/bin/sh
# tests/test_dns_rtt_direct.sh —— 直连主上游 RTT 采样工具 tools/dns-rtt-direct.sh（离线，fake ah-netd；1.95）
# 覆盖：静态/用法、service 自启、完整参数记录、9 列 TSV、默认 extras、DNS_RTT_NAMES 覆盖/去重/关闭、
#       DNS_PROBE_NAME、223 对照开关/同 IP/失败 rc、dns.up 缺失/127.0.0.1/空/非法、缺二进制容错、
#       sample→report 端到端、report avg/max/failures/ge200 次数与比例、边界（200/199）、
#       start/status/start 幂等/stop/stop 幂等/stale pidfile/非本脚本 pid 不杀、无 grep -q 管道。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_dnsrttdirect.$$"
rm -rf "$WORK"; mkdir -p "$WORK/net" "$WORK/bin"
S="$ROOT/tools/dns-rtt-direct.sh"
SRC=$(cat "$S")
export AH_NET_DIR="$WORK/net" AH_NETD_BIN="$WORK/ah-netd" DNS_RTT_CONF="$WORK/config.conf" \
       DNS_RTT_DIRECT_OUT="$WORK/net/dns-rtt-direct.tsv" DNS_RTT_DIRECT_PIDFILE="$WORK/rtt-direct.pid" \
       FAKE_CALLS="$WORK/calls.txt"
unset DNS_RTT_NAMES DNS_PROBE_NAME DNS_RTT_DIRECT_CTRL DNS_RTT_DIRECT_INTERVAL
trap 'sh "$S" stop >/dev/null 2>&1; rm -rf "$WORK"' EXIT INT TERM

# Windows/MSYS：默认 PATH 没有 sleep、timeout 命中 Windows 版（语义不同）。本测试给一个本地
# timeout 包装（fake ah-netd 不会挂；外层超时不是本测试关注点）；chmod/sleep 缺失时只补链接，
# 不改其它工具（tr/sed/awk 保持原样，/proc 判定才正常）。
for _t in chmod sleep; do
  command -v "$_t" >/dev/null 2>&1 && continue
  for _d in "/c/Program Files/Git/usr/bin" "/c/Program Files/Git/mingw64/bin"; do
    for _n in "$_t" "$_t.exe"; do
      if [ -x "$_d/$_n" ]; then ln -s "$_d/$_n" "$WORK/bin/$_t" 2>/dev/null || cp "$_d/$_n" "$WORK/bin/$_t" 2>/dev/null; break 2; fi
    done
  done
done
PATH="$WORK/bin:$PATH"; export PATH
cat > "$WORK/bin/timeout" <<'TOEOF'
#!/bin/sh
[ "$#" -ge 2 ] || exit 2
shift
exec "$@"
TOEOF
chmod +x "$WORK/bin/timeout"

calls_n() { awk 'END {print NR+0}' "$FAKE_CALLS" 2>/dev/null; }
wait_rows() { # $1=file $2=min rows
  local f="$1" want="$2" i=0
  while [ "$i" -lt 60 ]; do
    [ "$(awk 'END {print NR+0}' "$f" 2>/dev/null)" -ge "$want" ] 2>/dev/null && return 0
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  return 1
}
wait_gone() { # $1=pid
  local p="$1" i=0
  while [ "$i" -lt 30 ] && [ -d "/proc/$p" ]; do sleep 0.2 2>/dev/null || sleep 1; i=$((i + 1)); done
  [ ! -d "/proc/$p" ]
}

echo "== 1. 静态 / 用法 =="
sh -n "$S" 2>/dev/null; t_eq "$?" "0" "dns-rtt-direct.sh 语法正确"
sh -n "$ROOT/service.sh" 2>/dev/null; t_eq "$?" "0" "service.sh 语法正确"
HELP=$(sh "$S" --help 2>&1)
t_contains "dns-rtt-direct.sh start" "$HELP" "help 说明 start"
t_contains "dns-rtt-direct.tsv" "$HELP" "help 说明输出文件"
t_contains "DNS_RTT_NAMES" "$HELP" "help 说明 DNS_RTT_NAMES 覆盖"
t_contains "extras" "$HELP" "help 说明 extras 列"
t_contains "223.5.5.5" "$HELP" "help 说明 223 对照"
t_contains "ge200" "$HELP" "help 说明 >=200ms 汇总"
t_contains "--server" "$SRC" "调用 dnsprobe --server"
t_contains "--port 53" "$SRC" "直连 53（不走 5353）"
t_contains "--timeout 1s" "$SRC" "探测超时 1s"
t_contains "--rtt" "$SRC" "调用 ah-netd dnsprobe --rtt"
t_contains "rtt_ms=" "$SRC" "解析 rtt_ms= 输出"
t_contains "www.msftconnecttest.com" "$SRC" "默认多域名含 www.msftconnecttest.com"
t_contains "www.google.com" "$SRC" "默认多域名含 www.google.com"
t_contains "www.youtube.com" "$SRC" "默认多域名含 www.youtube.com"
t_contains "usable_ip" "$SRC" "usable_ip 跳过回环/非法地址"
t_contains "127.*" "$SRC" "跳过 127.* 回环"
t_contains "primary_ge200_pct" "$SRC" "report 输出 ge200 比例"
t_eq "$(grep -cE '\|[[:space:]]*grep -[a-zA-Z]*q' "$S" 2>/dev/null || true)" "0" "dns-rtt-direct.sh 没有 grep -q 提前退出管道"
t_eq "$(grep -cE '\|[[:space:]]*grep -[a-zA-Z]*q' "$ROOT/service.sh" 2>/dev/null || true)" "0" "service.sh 没有 grep -q 提前退出管道"
t_eq "$(grep -cE '\|[[:space:]]*(grep -[a-zA-Z]*[qm]|head)' "$S" 2>/dev/null || true)" "0" "也没有 grep -m/head 提前退出管道"
SVC=$(cat "$ROOT/service.sh")
t_contains 'dns-rtt-direct.sh" start 30 >/dev/null 2>&1 &' "$SVC" "service.sh 开机后台自启 dns-rtt-direct（30s）"
t_contains '[ -f "$MODDIR/tools/dns-rtt-direct.sh" ]' "$SVC" "自启前判断文件存在（缺失不阻塞 boot）"
t_contains 'dns-rtt.sh" start 30' "$SVC" "service.sh 仍自启 dns-rtt"
_line_boot=$(grep -n 'sys.boot_completed' "$ROOT/service.sh" 2>/dev/null | cut -d: -f1 | head -n 1)
_line_dir=$(grep -n 'dns-rtt-direct.sh" start 30' "$ROOT/service.sh" 2>/dev/null | cut -d: -f1 | head -n 1)
_line_exec=$(grep -n 'exec "$MODDIR/tools/supervisor.sh" run' "$ROOT/service.sh" 2>/dev/null | cut -d: -f1 | head -n 1)
if [ -n "$_line_boot" ] && [ -n "$_line_dir" ] && [ -n "$_line_exec" ] && [ "$_line_boot" -lt "$_line_dir" ] && [ "$_line_dir" -lt "$_line_exec" ]; then
  t_ok "自启位于 boot 等待之后、exec supervisor 之前"
else
  t_bad "自启位置不对（boot=$_line_boot direct=$_line_dir exec=$_line_exec）"
fi

echo "== 2. 假 ah-netd / 配置（记录完整参数，按 server+name 应答） =="
cat > "$WORK/ah-netd" <<'EOF'
#!/bin/sh
srv=""; name=""; prev=""
for a in "$@"; do
  [ "$prev" = "--server" ] && srv="$a"
  [ "$prev" = "--name" ] && name="$a"
  prev="$a"
done
printf '%s\n' "$*" >> "$FAKE_CALLS"
case "$srv:$name" in
  "198.19.255.254:one.one.one.one") echo 1.1.1.1; echo "rtt_ms=12" >&2; exit 0 ;;
  "198.19.255.254:www.msftconnecttest.com") echo 1.1.1.1; echo "rtt_ms=14" >&2; exit 0 ;;
  "198.19.255.254:www.google.com") echo 1.1.1.1; echo "rtt_ms=35" >&2; exit 0 ;;
  "198.19.255.254:www.youtube.com") echo 1.1.1.1; echo "rtt_ms=28" >&2; exit 0 ;;
  "198.19.255.254:www.example.com") echo 1.1.1.1; echo "rtt_ms=22" >&2; exit 0 ;;
  "198.19.255.254:www.fast.example") echo 1.1.1.1; echo "rtt_ms=13" >&2; exit 0 ;;
  "198.19.255.254:www.lag.example") echo 1.1.1.1; echo "rtt_ms=900" >&2; exit 0 ;;
  "198.19.255.254:www.slow.example") echo "rtt_ms=777" >&2; exit 1 ;;
  "223.5.5.5:one.one.one.one") echo 1.1.1.1; echo "rtt_ms=45" >&2; exit 0 ;;
  "223.5.5.5:www.msftconnecttest.com") echo 1.1.1.1; echo "rtt_ms=55" >&2; exit 0 ;;
  "223.5.5.5:www.google.com") echo 1.1.1.1; echo "rtt_ms=50" >&2; exit 0 ;;
  "223.5.5.5:www.youtube.com") echo 1.1.1.1; echo "rtt_ms=60" >&2; exit 0 ;;
  "223.5.5.5:www.example.com") echo 1.1.1.1; echo "rtt_ms=52" >&2; exit 0 ;;
  "223.5.5.5:www.fast.example") echo 1.1.1.1; echo "rtt_ms=53" >&2; exit 0 ;;
  "223.5.5.5:www.lag.example") echo 1.1.1.1; echo "rtt_ms=51" >&2; exit 0 ;;
  "223.5.5.5:www.slow.example") echo "rtt_ms=999" >&2; exit 1 ;;
  "10.0.0.9:"*) echo "rtt_ms=999" >&2; exit 1 ;;
  "10.0.0.10:one.one.one.one") echo "rtt_ms=25" >&2; exit 0 ;;
  "10.0.0.10:"*) echo "rtt_ms=7" >&2; exit 0 ;;
  *) echo "rtt_ms=7" >&2; exit 0 ;;
esac
EOF
chmod +x "$WORK/ah-netd"
printf 'VPN_SHARE_DNS_FALLBACK=223.5.5.5\nDNS_PROBE_NAME=one.one.one.one\n' > "$WORK/config.conf"
: > "$FAKE_CALLS"
printf '198.19.255.254\n' > "$WORK/net/dns.up"

echo "== 3. 默认 sample：直连 dns.up + 223 对照、9 列、默认 extras =="
OUT=$(sh "$S" sample 2>&1); RC=$?
t_zero "$RC" "sample rc=0"
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "9" "sample 9 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f1 | grep -cE '^[0-9]+$' || true)" "1" "ts 为 epoch 秒"
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "198.19.255.254" "primary = dns.up"
t_eq "$(printf '%s\n' "$OUT" | cut -f3,4)" "$(printf '12\t0')" "base_ms=12 / base_rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "www.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0" "primary extras = 默认 3 域名"
t_eq "$(printf '%s\n' "$OUT" | cut -f6)" "223.5.5.5" "ctrl = 223.5.5.5"
t_eq "$(printf '%s\n' "$OUT" | cut -f7,8)" "$(printf '45\t0')" "ctrl base_ms=45 / rc=0"
t_eq "$(printf '%s\n' "$OUT" | cut -f9)" "www.msftconnecttest.com=55/0;www.google.com=50/0;www.youtube.com=60/0" "ctrl extras = 默认 3 域名"
t_eq "$(calls_n)" "8" "每样本 8 次直连探测（primary+ctrl 各 base+3 extras）"
CALLS=$(cat "$FAKE_CALLS")
t_contains "dnsprobe --server 198.19.255.254 --port 53 --name one.one.one.one --timeout 1s --rtt" "$CALLS" "primary base 完整参数（--rtt/--timeout 1s）"
t_contains "dnsprobe --server 223.5.5.5 --port 53 --name www.msftconnecttest.com --timeout 1s --rtt" "$CALLS" "ctrl 也传完整参数"
t_not_contains "--port 5353" "$CALLS" "不经过 5353"
t_not_contains "192.168.1.1" "$CALLS" "不经过 dnsmasq 监听地址"
t_eq "$([ -f "$WORK/net/dns-rtt-direct.tsv" ] && echo yes || echo no)" "no" "sample 不写 TSV 文件"
t_eq "$(printf '%s\n' "$CALLS" | sed -n '1p')" "dnsprobe --server 198.19.255.254 --port 53 --name one.one.one.one --timeout 1s --rtt" "先测 primary base"

echo "== 4. DNS_RTT_NAMES 覆盖 / 去重 / 关闭 =="
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES="www.example.com, www.google.com  www.google.com bad/name one.one.one.one" sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "www.example.com=22/0;www.google.com=35/0" "primary：逗号/空格、过滤 base/重复/非法名"
t_eq "$(printf '%s\n' "$OUT" | cut -f9)" "www.example.com=52/0;www.google.com=50/0" "ctrl：同一 extras 集合"
t_eq "$(calls_n)" "6" "覆盖后 6 次探测（primary/ctrl 各 base+2 extras）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES= sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "9" "DNS_RTT_NAMES= 仍 9 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "" "DNS_RTT_NAMES= 关闭 primary extras"
t_eq "$(printf '%s\n' "$OUT" | cut -f9)" "" "DNS_RTT_NAMES= 关闭 ctrl extras"
t_eq "$(calls_n)" "2" "关闭 extras 只测 primary/ctrl 的 base（2 次）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_NAMES=- sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "" "DNS_RTT_NAMES=- 也关闭 extras"
t_eq "$(calls_n)" "2" "DNS_RTT_NAMES=- 只测 2 次"

echo "== 5. base 域名（DNS_PROBE_NAME env / config） =="
: > "$FAKE_CALLS"
OUT=$(DNS_PROBE_NAME=www.example.com sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f3)" "22" "DNS_PROBE_NAME env 覆盖 base（primary 22ms）"
t_eq "$(printf '%s\n' "$OUT" | cut -f7)" "52" "ctrl base 也用同一 base 名（52ms）"
t_eq "$(calls_n)" "8" "base 改变仍 base+3 extras ×2"
printf 'DNS_PROBE_NAME=www.google.com\n' > "$WORK/config.conf"
: > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f3,7)" "$(printf '35\t50')" "config DNS_PROBE_NAME=www.google.com → 35/50"
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "www.msftconnecttest.com=14/0;www.youtube.com=28/0" "extras 自动过滤 base（google 不重复测）"
t_eq "$(calls_n)" "6" "base=google 时 extras 只有 2 个（6 次）"
printf 'DNS_PROBE_NAME=one.one.one.one\n' > "$WORK/config.conf"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_CONF="$WORK/no-such.conf" sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f3)" "12" "config 缺失 → 默认 base one.one.one.one"
t_eq "$(calls_n)" "8" "config 缺失仍正常 sample"

echo "== 6. 223 对照：关闭 / 自定义 / 同 IP / 失败 rc / 缺二进制 =="
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_DIRECT_CTRL= sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "9" "关闭对照仍 9 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7,8,9)" "$(printf -- '-\t-\t-\t')" "DNS_RTT_DIRECT_CTRL= → ctrl 全 -"
t_eq "$(calls_n)" "4" "关闭对照只测 primary（4 次）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_DIRECT_CTRL=- sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f6)" "-" "DNS_RTT_DIRECT_CTRL=- → ctrl -"
t_eq "$(calls_n)" "4" "DNS_RTT_DIRECT_CTRL=- 只测 primary（4 次）"
: > "$FAKE_CALLS"
OUT=$(DNS_RTT_DIRECT_CTRL=10.0.0.10 sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7,8)" "$(printf '10.0.0.10\t25\t0')" "自定义对照 10.0.0.10 → 25/0"
t_eq "$(printf '%s\n' "$OUT" | cut -f9)" "www.msftconnecttest.com=7/0;www.google.com=7/0;www.youtube.com=7/0" "自定义对照 extras 也测"
t_eq "$(calls_n)" "8" "自定义对照 8 次"
: > "$FAKE_CALLS"
printf '223.5.5.5\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3,4)" "$(printf '223.5.5.5\t45\t0')" "fail-open 主=223 时 primary 45/0"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7,8,9)" "$(printf '223.5.5.5\t-\t-\t')" "主=对照同 IP → ctrl 不重复探测（-/ -）"
t_eq "$(calls_n)" "4" "同 IP 只测一次（4 次）"
: > "$FAKE_CALLS"
printf '10.0.0.9\n' > "$WORK/net/dns.up"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f3,4)" "$(printf '999\t1')" "主上游失败：ms=999 rc=1 仍记录"
t_eq "$(printf '%s\n' "$OUT" | cut -f5)" "www.msftconnecttest.com=999/1;www.google.com=999/1;www.youtube.com=999/1" "失败时 extras 记 ms/rc"
t_eq "$(printf '%s\n' "$OUT" | cut -f7,8)" "$(printf '45\t0')" "主失败时对照仍正常"
: > "$FAKE_CALLS"
printf '198.19.255.254\n' > "$WORK/net/dns.up"
OUT=$(AH_NETD_BIN="$WORK/no-such-ahnetd" sh "$S" sample 2>&1); RC=$?
t_zero "$RC" "缺 ah-netd 二进制 sample 仍 rc=0"
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "9" "缺二进制仍输出 9 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f3,4)" "$(printf -- '-\t127')" "缺二进制：ms=- rc=127 记录"
t_contains "www.msftconnecttest.com=-/127" "$(printf '%s\n' "$OUT" | cut -f5)" "缺二进制：extras 记 name=-/127"
t_eq "$(calls_n)" "0" "缺二进制没有假调用"

echo "== 7. dns.up 缺失 / 127.0.0.1 / 空 / 非法（跳过 primary，不跳过对照） =="
rm -f "$WORK/net/dns.up"; : > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3,4,5)" "$(printf -- '-\t-\t-\t')" "dns.up 缺失 → primary/base/extras 全 -"
t_eq "$(printf '%s\n' "$OUT" | cut -f6,7,8)" "$(printf '223.5.5.5\t45\t0')" "dns.up 缺失时对照仍采样"
t_eq "$(printf '%s\n' "$OUT" | cut -f9)" "www.msftconnecttest.com=55/0;www.google.com=50/0;www.youtube.com=60/0" "对照 extras 仍完整"
t_eq "$(calls_n)" "4" "dns.up 缺失只探对照（4 次）"
t_not_contains "--server 198.19.255.254" "$(cat "$FAKE_CALLS")" "dns.up 缺失不探 primary"
printf '127.0.0.1\n' > "$WORK/net/dns.up"; : > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "127.0.0.1" "127.0.0.1：primary 列保留原值"
t_eq "$(printf '%s\n' "$OUT" | cut -f3,4,5)" "$(printf -- '-\t-\t')" "127.0.0.1：跳过 primary 探测（ms/rc/extras 为 -）"
t_not_contains "--server 127.0.0.1" "$(cat "$FAKE_CALLS")" "127.0.0.1 不发探测"
t_eq "$(calls_n)" "4" "127.0.0.1 时只探对照（4 次）"
printf '   \n' > "$WORK/net/dns.up"; : > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3,4,5)" "$(printf -- '-\t-\t-\t')" "dns.up 空白 → 同缺失"
t_eq "$(calls_n)" "4" "空白 dns.up 只探对照"
printf 'garbage/ip\n' > "$WORK/net/dns.up"; : > "$FAKE_CALLS"
OUT=$(sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | cut -f2)" "garbage/ip" "非法地址：primary 列保留原值"
t_eq "$(printf '%s\n' "$OUT" | cut -f3,4,5)" "$(printf -- '-\t-\t')" "非法地址：跳过 primary 探测"
t_not_contains "--server garbage/ip" "$(cat "$FAKE_CALLS")" "非法地址不发探测"
: > "$FAKE_CALLS"
printf '127.0.0.1\n' > "$WORK/net/dns.up"
OUT=$(DNS_RTT_DIRECT_CTRL=- sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$OUT" | awk -F'\t' '{print NF}')" "9" "primary 与对照都跳过仍 9 列"
t_eq "$(printf '%s\n' "$OUT" | cut -f2,3,4,5,6,7,8,9)" "$(printf -- '127.0.0.1\t-\t-\t\t-\t-\t-\t')" "全跳过：仅 primary 保留原值，其余 -"
t_eq "$(calls_n)" "0" "全跳过 0 次探测"
printf '198.19.255.254\n' > "$WORK/net/dns.up"

echo "== 8. sample → report 端到端（fast/lag/slow；>=200ms 次数/比例） =="
: > "$FAKE_CALLS"
SAMPLE=$(DNS_RTT_NAMES="www.fast.example www.lag.example www.slow.example" sh "$S" sample 2>&1)
t_eq "$(printf '%s\n' "$SAMPLE" | cut -f5)" "www.fast.example=13/0;www.lag.example=900/0;www.slow.example=777/1" "sample：fast/lag/slow（primary）"
t_eq "$(printf '%s\n' "$SAMPLE" | cut -f9)" "www.fast.example=53/0;www.lag.example=51/0;www.slow.example=999/1" "sample：fast/lag/slow（ctrl）"
E2E="$WORK/e2e.tsv"
{ printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n'; printf '%s\n' "$SAMPLE"; } > "$E2E"
R=$(sh "$S" report "$E2E" 2>&1)
t_contains "samples=1 span_s=0 primary=198.19.255.254 ctrl=223.5.5.5" "$R" "report 样本/跨度/目标"
t_contains "primary_avg_ms=12.0 primary_max_ms=12 primary_failures=0 primary_ge200=0 primary_ge200_pct=0.0" "$R" "base 正常 → ge200=0/0.0%"
t_contains "ctrl_avg_ms=45.0 ctrl_max_ms=45 ctrl_failures=0 ctrl_ge200=0 ctrl_ge200_pct=0.0" "$R" "ctrl base 汇总"
t_contains "domain=one.one.one.one upstream=primary samples=1 avg_ms=12.0 max_ms=12 failures=0 ge200=0 ge200_pct=0.0" "$R" "base 域名行"
t_contains "domain=www.fast.example upstream=primary samples=1 avg_ms=13.0 max_ms=13 failures=0 ge200=0 ge200_pct=0.0" "$R" "fast 正常 13ms"
t_contains "domain=www.lag.example upstream=primary samples=1 avg_ms=900.0 max_ms=900 failures=0 ge200=1 ge200_pct=100.0" "$R" "lag 900ms → ge200=1（100%）"
t_contains "domain=www.slow.example upstream=primary samples=1 avg_ms=777.0 max_ms=777 failures=1 ge200=1 ge200_pct=100.0" "$R" "slow 777ms/rc1 → failures=1 且 ge200=1"
t_contains "domain=www.fast.example upstream=ctrl samples=1 avg_ms=53.0 max_ms=53 failures=0 ge200=0 ge200_pct=0.0" "$R" "ctrl fast 行"
t_contains "domain=www.slow.example upstream=ctrl samples=1 avg_ms=999.0 max_ms=999 failures=1 ge200=1 ge200_pct=100.0" "$R" "ctrl slow 行"
cp "$E2E" "$WORK/net/dns-rtt-direct.tsv"
R=$(sh "$S" report 2>&1)
t_contains "samples=1 span_s=0 primary=198.19.255.254 ctrl=223.5.5.5" "$R" "report 无参读默认 DNS_RTT_DIRECT_OUT"
rm -f "$WORK/net/dns-rtt-direct.tsv"

echo "== 9. report 统计口径（avg/max/failures/ge200/ge200_pct；200 计入、199 不计入） =="
RF="$WORK/report.tsv"
{
  printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n'
  printf '1000\t198.19.255.254\t12\t0\twww.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0\t223.5.5.5\t45\t0\twww.msftconnecttest.com=55/0;www.google.com=50/0;www.youtube.com=60/0\n'
  printf '1030\t198.19.255.254\t30\t0\twww.msftconnecttest.com=1200/1;www.google.com=900/0;www.youtube.com=28/0\t223.5.5.5\t50\t0\twww.msftconnecttest.com=60/0;www.google.com=55/0;www.youtube.com=65/0\n'
  printf '1060\t10.0.0.9\t-\t1\twww.msftconnecttest.com=-/124;www.google.com=-/1;www.youtube.com=-/1\t223.5.5.5\t50\t0\twww.msftconnecttest.com=55/0;www.google.com=-/1;www.youtube.com=60/0\n'
  printf '1090\t198.19.255.254\t20\t0\twww.msftconnecttest.com=16/0;www.google.com=20/0;www.youtube.com=200/0\t223.5.5.5\t47\t0\twww.msftconnecttest.com=54/0;www.google.com=50/0;www.youtube.com=201/0\n'
  printf '1120\t198.19.255.254\t202\t0\twww.msftconnecttest.com=200/0;www.google.com=199/0;www.youtube.com=-/1\t223.5.5.5\t60\t0\twww.msftconnecttest.com=-/1;www.google.com=55/0;www.youtube.com=-/1\n'
} > "$RF"
R=$(sh "$S" report "$RF" 2>&1)
t_contains "samples=5 span_s=120 primary=198.19.255.254 ctrl=223.5.5.5" "$R" "5 行 / 跨度 120 / 目标"
t_contains "primary_avg_ms=66.0 primary_max_ms=202 primary_failures=1 primary_ge200=1 primary_ge200_pct=20.0" "$R" "base avg(12,30,20,202)=66.0 / max / failures / ge200 1/5=20%"
t_contains "ctrl_avg_ms=50.4 ctrl_max_ms=60 ctrl_failures=0 ctrl_ge200=0 ctrl_ge200_pct=0.0" "$R" "ctrl base avg 50.4 / 0 慢样本"
t_contains "domain=one.one.one.one upstream=primary samples=5 avg_ms=66.0 max_ms=202 failures=1 ge200=1 ge200_pct=20.0" "$R" "base 域名行与 summary 一致"
t_contains "domain=www.msftconnecttest.com upstream=primary samples=5 avg_ms=357.5 max_ms=1200 failures=2 ge200=2 ge200_pct=40.0" "$R" "msft：avg(14,1200,16,200)=357.5 / fail=2 / ge200 2/5=40%"
t_contains "domain=www.google.com upstream=primary samples=5 avg_ms=288.5 max_ms=900 failures=1 ge200=1 ge200_pct=20.0" "$R" "google：avg(35,900,20,199)=288.5 / 199 不计入 ge200"
t_contains "domain=www.youtube.com upstream=primary samples=5 avg_ms=85.3 max_ms=200 failures=2 ge200=1 ge200_pct=20.0" "$R" "youtube：avg(28,28,200)=85.3 / 失败计入 samples 与 ge200 分母"
t_contains "domain=www.msftconnecttest.com upstream=ctrl samples=5 avg_ms=56.0 max_ms=60 failures=1 ge200=0 ge200_pct=0.0" "$R" "ctrl msft：avg 56.0 / 1 fail / 0 slow"
t_contains "domain=www.google.com upstream=ctrl samples=5 avg_ms=52.5 max_ms=55 failures=1 ge200=0 ge200_pct=0.0" "$R" "ctrl google：avg 52.5 / 1 fail"
t_contains "domain=www.youtube.com upstream=ctrl samples=5 avg_ms=96.5 max_ms=201 failures=1 ge200=1 ge200_pct=20.0" "$R" "ctrl youtube：201ms 计入 ge200"
t_eq "$(printf '%s\n' "$R" | grep -c '^domain=.*upstream=primary' || true)" "4" "primary 域名行 4 行（base+3 extras）"
t_eq "$(printf '%s\n' "$R" | grep -c '^domain=.*upstream=ctrl' || true)" "4" "ctrl 域名行 4 行"
t_eq "$(printf '%s\n' "$R" | grep -c 'ge200=' || true)" "10" "2 条 summary + 8 条域名行都带 ge200"

echo "== 10. report 边界：跳过行 / 关闭对照 / 空文件 / 缺文件 / 未知子命令 =="
RS="$WORK/report-skip.tsv"
{
  printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n'
  printf '2000\t127.0.0.1\t-\t-\t\t223.5.5.5\t45\t0\twww.msftconnecttest.com=50/0\n'
} > "$RS"
R=$(sh "$S" report "$RS" 2>&1)
t_contains "samples=1 span_s=0 primary=127.0.0.1 ctrl=223.5.5.5" "$R" "跳过行仍计入 samples（数据行）"
t_contains "primary_avg_ms=0.0 primary_max_ms=0 primary_failures=0 primary_ge200=0 primary_ge200_pct=0.0" "$R" "primary 跳过 → summary 0"
t_not_contains "upstream=primary" "$R" "primary 全跳过 → 无 primary 域名行"
t_contains "domain=one.one.one.one upstream=ctrl samples=1 avg_ms=45.0 max_ms=45 failures=0 ge200=0 ge200_pct=0.0" "$R" "对照 base 仍汇总"
t_contains "domain=www.msftconnecttest.com upstream=ctrl samples=1 avg_ms=50.0 max_ms=50 failures=0 ge200=0 ge200_pct=0.0" "$R" "对照 extras 仍汇总"
RSAME="$WORK/report-same.tsv"
{
  printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n'
  printf '3000\t223.5.5.5\t45\t0\twww.msftconnecttest.com=55/0\t223.5.5.5\t-\t-\t\n'
} > "$RSAME"
R=$(sh "$S" report "$RSAME" 2>&1)
t_contains "ctrl_avg_ms=0.0 ctrl_max_ms=0 ctrl_failures=0 ctrl_ge200=0 ctrl_ge200_pct=0.0" "$R" "对照同 IP 跳过 → ctrl summary 0"
t_not_contains "upstream=ctrl" "$R" "无 ctrl 样本 → 不输出 ctrl 域名行"
t_contains "domain=www.msftconnecttest.com upstream=primary samples=1 avg_ms=55.0 max_ms=55 failures=0 ge200=0 ge200_pct=0.0" "$R" "primary extras 正常"
RH="$WORK/header-only.tsv"
printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras\n' > "$RH"
sh "$S" report "$RH" > "$WORK/out.txt" 2>&1; t_nonzero $? "只有 header → report 非 0"
t_contains "no samples" "$(cat "$WORK/out.txt")" "只有 header → no samples"
RJ="$WORK/junk.tsv"
printf 'garbage\n\nnot-a-tsv\n' > "$RJ"
sh "$S" report "$RJ" > "$WORK/out.txt" 2>&1; t_nonzero $? "全垃圾行 → report 非 0"
sh "$S" report "$WORK/nope.tsv" > "$WORK/out.txt" 2>&1; t_nonzero $? "report 缺文件非 0"
t_contains "no TSV" "$(cat "$WORK/out.txt")" "report 缺文件提示 no TSV"
sh "$S" bogus > "$WORK/out.txt" 2>&1; t_nonzero $? "未知子命令非 0"

echo "== 11. start / status / start 幂等 / stop / stop 幂等 / stale =="
RUNOUT="$WORK/run/dns-rtt-direct.tsv"; RUNPID="$WORK/run/rtt-direct.pid"
export DNS_RTT_DIRECT_OUT="$RUNOUT" DNS_RTT_DIRECT_PIDFILE="$RUNPID"
printf '198.19.255.254\n' > "$WORK/net/dns.up"
: > "$FAKE_CALLS"
t_eq "$([ -f "$RUNPID" ] && echo yes || echo no)" "no" "前置：无 pidfile"
ST=$(sh "$S" status 2>&1)
t_contains "not running" "$ST" "未运行 status=not running"
t_not_contains "file=" "$ST" "无 TSV 时 status 不打印 file"
START1=$(sh "$S" start 30 2>&1); RC=$?
t_zero "$RC" "start rc=0"
t_contains "dns-rtt-direct started pid=" "$START1" "start 打印 started pid"
PID1=$(cat "$RUNPID" 2>/dev/null)
case "$PID1" in ''|*[!0-9]*) PID1="" ;; esac
[ -n "$PID1" ] && t_ok "pidfile 为数值 pid=$PID1" || t_bad "pidfile 缺失或非数值"
wait_rows "$RUNOUT" 2; t_zero "$?" "start 后写入 header + sample"
t_eq "$(sed -n '1p' "$RUNOUT")" "$(printf 'ts\tprimary\tbase_ms\tbase_rc\textras\tctrl\tctrl_base_ms\tctrl_base_rc\tctrl_extras')" "TSV header 9 列"
t_eq "$(awk -F'\t' 'NR==2 {print NF}' "$RUNOUT")" "9" "TSV 数据行 9 列"
t_eq "$(sed -n '2p' "$RUNOUT" | cut -f2,3,4,6,7,8)" "$(printf '198.19.255.254\t12\t0\t223.5.5.5\t45\t0')" "后台行 = dns.up+base+ctrl"
t_eq "$(sed -n '2p' "$RUNOUT" | cut -f5)" "www.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0" "后台行 primary extras"
ST=$(sh "$S" status 2>&1)
t_contains "running pid=$PID1" "$ST" "status 显示 running pid"
t_contains "file=$RUNOUT" "$ST" "status 显示文件路径"
t_contains "samples=1" "$ST" "status 显示 samples=1"
t_contains "last=$(sed -n '2p' "$RUNOUT" | cut -f1)" "$ST" "status 显示最后 ts"
START2=$(sh "$S" start 30 2>&1); RC=$?
t_zero "$RC" "二次 start rc=0"
t_contains "already running pid=$PID1" "$START2" "二次 start 幂等（already running）"
t_eq "$(cat "$RUNPID")" "$PID1" "二次 start 不改 pidfile"
t_eq "$(awk 'END {print NR+0}' "$RUNOUT")" "2" "二次 start 没有重复起进程/重复写行"
R=$(sh "$S" report 2>&1)
t_contains "samples=1 span_s=0 primary=198.19.255.254 ctrl=223.5.5.5" "$R" "后台文件 report 无参可读"
STOP1=$(sh "$S" stop 2>&1); RC=$?
t_zero "$RC" "stop rc=0"
t_contains "dns-rtt-direct stopped pid=$PID1" "$STOP1" "stop 打印 stopped pid"
t_eq "$([ -f "$RUNPID" ] && echo yes || echo no)" "no" "stop 清理 pidfile"
wait_gone "$PID1"; t_zero "$?" "stop 后进程退出"
ST=$(sh "$S" status 2>&1)
t_contains "not running" "$ST" "stop 后 status=not running"
t_not_contains "running pid=" "$ST" "stop 后 status 不再 running"
t_eq "$([ -f "$RUNOUT" ] && echo yes || echo no)" "yes" "stop 保留 TSV"
STOP2=$(sh "$S" stop 2>&1); RC=$?
t_zero "$RC" "二次 stop rc=0"
t_contains "not running" "$STOP2" "二次 stop 幂等（not running）"
# stale pidfile：已退出 pid → status/stop 不报错、清理
sh -c 'exit 0' & DEAD=$!; wait "$DEAD" 2>/dev/null || :
wait_gone "$DEAD" || :
printf '%s\n' "$DEAD" > "$RUNPID"
ST=$(sh "$S" status 2>&1)
t_contains "not running (stale pidfile)" "$ST" "死 pid → status stale"
STOP=$(sh "$S" stop 2>&1); RC=$?
t_zero "$RC" "stale stop rc=0"
t_contains "not running (stale pidfile)" "$STOP" "stale stop 提示"
t_eq "$([ -f "$RUNPID" ] && echo yes || echo no)" "no" "stale stop 清理 pidfile"
# pid 被复用为别的进程：不能误杀
sh -c 'sleep 5' & OTHER=$!
sleep 0.2 2>/dev/null || sleep 1
printf '%s\n' "$OTHER" > "$RUNPID"
STOP=$(sh "$S" stop 2>&1); RC=$?
t_zero "$RC" "pid 被复用 stop rc=0"
t_contains "not running (stale pidfile)" "$STOP" "pid 被复用 → 不当作自己"
if [ -d "/proc/$OTHER" ]; then t_ok "非本脚本进程未被杀"; else t_bad "非本脚本进程被误杀"; fi
kill "$OTHER" 2>/dev/null; wait "$OTHER" 2>/dev/null || :
t_eq "$([ -f "$RUNPID" ] && echo yes || echo no)" "no" "pid 被复用时仍清理 pidfile"

t_summary
