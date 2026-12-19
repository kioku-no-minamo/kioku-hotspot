#!/system/bin/sh
# tests/test_cache_metrics.sh —— 1.92 dnsmasq 缓存/TTL 可观测性（离线）
#
# 覆盖：
#   1) 旧格式 `dnsmasq:`（2.51 风格）+ 启动行 cachesize 回退（无 cmdline）；
#   2) 新格式 `dnsmasq[pid]:` + 运行中 cmdline 的 --cache-size/--max-cache-ttl/--min-cache-ttl
#      （cmdline 优先于启动行）；旧 KV 不变；api.sh dnshealth 原样透传；api.sh stability 仍可用；
#   3) --opt V 空格写法；cmdline 无 cache-size 时回退启动行；
#   4) 空日志 / 缺日志 / 缺目录 / AH_NET_DIR 别名；
#   5) 解析边界：syslog 前缀、无前缀容错、非 dnsmasq 行与 reply 不计、命中率舍入与 100 边界；
#   6) 静态断言（新键、口径注释、无 grep -q 管道）与 sh -n。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

export TZ=UTC
export LC_ALL=C
export STATE_SCHEMA_DIR="$ROOT/conf/schema"

WORK="${TMPDIR:-/tmp}/ah_test_cache_metrics.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

DNSREPORT="$ROOT/tools/dns-report.sh"
API="$ROOT/webroot/api.sh"

CASE=""; STATE=""; NET=""; PROC=""; NOW=0; RPT=""; RC=0

new_case() { # <name>: 建立隔离目录并导出 dns-report 环境
  CASE="$WORK/$1"
  rm -rf "$CASE"; mkdir -p "$CASE/state" "$CASE/net" "$CASE/proc"
  STATE="$CASE/state"; NET="$CASE/net"; PROC="$CASE/proc"
  NOW=$(date +%s)
  export AH_STATE_DIR="$STATE" DNS_NET_DIR="$NET" DNS_REPORT_NOW="$NOW"
  export DNS_REPORT_PROC="$PROC" DNS_REPORT_TETHER=stopped
  unset AH_NET_DIR 2>/dev/null || true
  unset DNS_RESTART_ALERT_PER_HOUR 2>/dev/null || true
}

run_report() { RPT=$(sh "$DNSREPORT" 2>/dev/null); RC=$?; }

rv() { # <key>：从 $RPT 取单行 KV 值（纯 shell，不启 sed）
  local k="$1" line
  while IFS= read -r line; do
    case "$line" in
      "$k="*) printf '%s' "${line#"$k="}"; return 0 ;;
    esac
  done <<EOF
$RPT
EOF
  return 0
}

rq() { # <key> <want> <label>
  t_eq "$(rv "$1")" "$2" "$3"
}

has_line() { # <text> <line> <label>
  case "
$1
" in
    *"
$2
"*) t_ok "$3" ;;
    *) t_bad "$3 (缺行 [$2])" ;;
  esac
}

fake_proc() { # <pid> <cmdline（空格分隔即可；真实 /proc 是 NUL）>
  mkdir -p "$PROC/$1"
  printf '%s' "$2" > "$PROC/$1/cmdline"
}

CACHE_KEYS='dns_cache_queries dns_cache_queries_a dns_cache_cached dns_cache_forwarded dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl'

cache_keys_once() { # 每个新键恰出现一次（不重复/不丢行）
  local k
  for k in $CACHE_KEYS; do
    t_eq "$(printf '%s\n' "$RPT" | grep -c "^$k=")" 1 "新键 $k 恰出现一次"
  done
}

# ============================================================================
echo "== 1. 旧格式 dnsmasq:（2.51 风格）：计数 / 命中率 / 启动行 cachesize =="
# ============================================================================
new_case A
cat > "$NET/dns.log" <<'EOF'
dnsmasq: started, version 2.51 cachesize 1000
dnsmasq: using nameserver 198.19.255.254#53
dnsmasq: query[A] one.one.one.one from 192.168.1.1
dnsmasq: forwarded one.one.one.one to 198.19.255.254
dnsmasq: reply one.one.one.one is 1.1.1.1
dnsmasq: reply one.one.one.one is 1.0.0.1
dnsmasq: query[A] example.com from 10.0.0.5
dnsmasq: cached example.com is 93.184.216.34
dnsmasq: cached example.com is 93.184.216.35
dnsmasq: query[AAAA] example.com from 10.0.0.5
dnsmasq: forwarded example.com to 198.19.255.254
dnsmasq: reply example.com is 2606:2800:220:1:248:1893:25c8:1946
dnsmasq: query[HTTPS] example.com from 10.0.0.5
dnsmasq: cached example.com is <CNAME>
dnsmasq: query[PTR] 5.0.0.10.in-addr.arpa from 10.0.0.5
dnsmasq: forwarded 5.0.0.10.in-addr.arpa to 198.19.255.254
dnsmasq: reply 5.0.0.10.in-addr.arpa is <NXDOMAIN>
EOF
LOGBYTES=$(wc -c < "$NET/dns.log" 2>/dev/null | tr -d ' \r\n')
run_report
t_zero "$RC" "dns-report 退出 0（旧格式日志）"
rq dns_cache_queries 5 "dns_cache_queries = 5（A/AAAA/HTTPS/PTR 全算）"
rq dns_cache_queries_a 2 "dns_cache_queries_a = 2（只数 query[A]）"
rq dns_cache_cached 3 "dns_cache_cached = 3（cached 行；含 <CNAME> 也计）"
rq dns_cache_forwarded 3 "dns_cache_forwarded = 3（forwarded 行；reply 不计）"
rq dns_cache_hit_pct 50 "dns_cache_hit_pct = 50（3/(3+3)）"
rq dns_cache_size 1000 "dns_cache_size 回退启动行 cachesize 1000"
rq dns_cache_ttl 0 "dns_cache_ttl 未配置 → 0"
rq dns_cache_min_ttl 0 "dns_cache_min_ttl 未配置 → 0"
rq dns_log_bytes "$LOGBYTES" "dns_log_bytes 仍 = dns.log 字节数"
rq dns_pid 0 "兼容：无 dns.pid → dns_pid=0"
rq dns_engine unknown "兼容：无运行进程 → dns_engine=unknown"
rq dns_tether stopped "兼容：dns_tether=stopped"
rq dns_alert 0 "兼容：无事件/force_fb/tether → dns_alert=0"
t_eq "$(printf '%s\n' "$RPT" | sed -n '1p')" 'dns_pid=0' "旧键仍在首位（既有输出顺序未破坏）"
t_eq "$(printf '%s\n' "$RPT" | tail -n 1)" 'dns_cache_min_ttl=0' "新键追加在末尾"
cache_keys_once

# ============================================================================
echo "== 2. 新格式 dnsmasq[pid]: / cmdline cache-size+TTL / api.sh 兼容 =="
# ============================================================================
new_case B
printf '4321\n' > "$NET/dns.pid"
fake_proc 4321 '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1 --bind-interfaces --no-resolv --strict-order --server=198.19.255.254#53 --server=223.5.5.5#53 --cache-size=1000 --max-cache-ttl=600 --min-cache-ttl=30 --log-queries --user= '
cat > "$NET/dns.log" <<'EOF'
dnsmasq[999]: started, version 2.93 cachesize 150
dnsmasq[999]: query[A] a.example from 10.0.0.5
dnsmasq[999]: forwarded a.example to 198.19.255.254
dnsmasq[999]: reply a.example is 1.2.3.4
dnsmasq[999]: query[A] b.example from 10.0.0.5
dnsmasq[999]: cached b.example is 5.6.7.8
dnsmasq[999]: query[A] c.example from 10.0.0.5
dnsmasq[999]: cached c.example is 9.9.9.9
dnsmasq[999]: query[AAAA] d.example from 10.0.0.5
dnsmasq[999]: forwarded d.example to 198.19.255.254
EOF
run_report
t_zero "$RC" "dns-report 退出 0（新格式日志 + cmdline）"
rq dns_cache_queries 4 "dns_cache_queries = 4（query[A]x3 + query[AAAA]x1）"
rq dns_cache_queries_a 3 "dns_cache_queries_a = 3"
rq dns_cache_cached 2 "dns_cache_cached = 2"
rq dns_cache_forwarded 2 "dns_cache_forwarded = 2"
rq dns_cache_hit_pct 50 "dns_cache_hit_pct = 50（2/(2+2)）"
rq dns_cache_size 1000 "dns_cache_size = 1000：cmdline 优先于启动行 cachesize 150"
rq dns_cache_ttl 600 "dns_cache_ttl 读 --max-cache-ttl=600"
rq dns_cache_min_ttl 30 "dns_cache_min_ttl 读 --min-cache-ttl=30"
rq dns_engine bundled-2.93-failover "兼容：引擎仍 bundled-2.93-failover"
rq dns_strict_order 1 "兼容：dns_strict_order=1"
rq dns_user_mode empty "兼容：dns_user_mode=empty"
cache_keys_once
RPT_B="$RPT"

OUT=$(sh "$API" dnshealth 2>/dev/null); ARC=$?
t_zero "$ARC" "api.sh dnshealth 退出 0"
t_eq "$OUT" "$RPT_B" "api.sh dnshealth 原样输出 dns-report（含新缓存键）"
has_line "$OUT" 'dns_cache_hit_pct=50' "dnshealth 输出含 dns_cache_hit_pct"
has_line "$OUT" 'dns_cache_size=1000' "dnshealth 输出含 dns_cache_size"

ST=$(sh "$API" stability 2>/dev/null); SRC=$?
t_zero "$SRC" "api.sh stability 退出 0（新键未破坏旧接口）"
has_line "$ST" 'dns_engine=bundled-2.93-failover' "stability 仍含 dns_engine"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_log_bytes=')" 1 "stability 仍含旧键 dns_log_bytes（恰一次）"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_probe=')" 1 "stability 中 dns_probe 仍只出现一次"

# ============================================================================
echo "== 3. --opt V 空格写法 / cmdline 无 cache-size 回退启动行 =="
# ============================================================================
new_case C1
printf '555\n' > "$NET/dns.pid"
fake_proc 555 '/system/bin/dnsmasq --no-daemon --port=5353 --cache-size 777 --max-cache-ttl 900 --min-cache-ttl 0 --user=root '
run_report
t_zero "$RC" "C1：dns-report 退出 0"
rq dns_cache_size 777 "C1：--cache-size 777（空格写法）"
rq dns_cache_ttl 900 "C1：--max-cache-ttl 900（空格写法）"
rq dns_cache_min_ttl 0 "C1：--min-cache-ttl 0"
rq dns_cache_queries 0 "C1：无 dns.log → 计数 0"
rq dns_cache_hit_pct 0 "C1：分母 0 → hit_pct=0"
rq dns_engine system-2.51-single "C1：兼容系统 2.51 引擎识别"
rq dns_user_mode root "C1：兼容 --user=root 识别"

new_case C2
printf '556\n' > "$NET/dns.pid"
fake_proc 556 '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --log-queries --user= '
printf 'dnsmasq: started, version 2.93 cachesize 1000\n' > "$NET/dns.log"
run_report
t_zero "$RC" "C2：dns-report 退出 0"
rq dns_cache_size 1000 "C2：cmdline 未写 cache-size → 回退启动行 cachesize 1000"
rq dns_cache_ttl 0 "C2：无 max-cache-ttl → 0"
rq dns_cache_queries 0 "C2：仅启动行 → query=0"

# ============================================================================
echo "== 4. 空日志 / 缺日志 / 缺目录 / AH_NET_DIR 别名 =="
# ============================================================================
new_case D
: > "$NET/dns.log"
run_report
t_zero "$RC" "D：空 dns.log 仍退出 0"
for _k in dns_cache_queries dns_cache_queries_a dns_cache_cached dns_cache_forwarded dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl dns_log_bytes; do
  rq "$_k" 0 "D：空日志 → $_k=0"
done

new_case E
printf '4321\n' > "$NET/dns.pid"
fake_proc 4321 '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --cache-size=1000 --log-queries --user= '
run_report
t_zero "$RC" "E：缺 dns.log 仍退出 0"
rq dns_cache_queries 0 "E：缺日志 → 计数 0"
rq dns_cache_cached 0 "E：缺日志 → cached=0"
rq dns_cache_forwarded 0 "E：缺日志 → forwarded=0"
rq dns_cache_hit_pct 0 "E：缺日志 → hit_pct=0"
rq dns_cache_size 1000 "E：缺日志但 cmdline 可读 → size=1000"
rq dns_log_bytes 0 "E：缺日志 → dns_log_bytes=0"

new_case F
rm -rf "$STATE" "$NET"
run_report
t_zero "$RC" "F：状态/网络目录都不存在时仍退出 0"
for _k in dns_cache_queries dns_cache_cached dns_cache_forwarded dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl; do
  rq "$_k" 0 "F：缺目录 → $_k=0"
done

new_case G
cat > "$NET/dns.log" <<'EOF'
dnsmasq: query[A] g1.example from 10.0.0.5
dnsmasq: cached g1.example is 1.1.1.1
dnsmasq: query[A] g2.example from 10.0.0.5
dnsmasq: forwarded g2.example to 198.19.255.254
EOF
run_report
t_zero "$RC" "G：dns-report 退出 0"
RPT_G="$RPT"
ALIAS_OUT=$(DNS_NET_DIR= AH_NET_DIR="$NET" sh "$DNSREPORT" 2>/dev/null); ALIAS_RC=$?
t_zero "$ALIAS_RC" "G：仅设 AH_NET_DIR 时 dns-report 退出 0"
t_eq "$ALIAS_OUT" "$RPT_G" "G：AH_NET_DIR 别名解析出同一份报告"

# ============================================================================
echo "== 5. 解析边界：时间前缀 / 无前缀容错 / 忽略行 / 舍入与 100 边界 =="
# ============================================================================
new_case H
cat > "$NET/dns.log" <<'EOF'
Dec 19 17:00:00 phone dnsmasq[123]: query[A] sys.example from 10.0.0.5
Dec 19 17:00:00 phone dnsmasq[123]: cached sys.example is 1.1.1.1
not-dnsmasq: cached fake.example is 9.9.9.9
query[AAAA] bare.example from 10.0.0.5
forwarded bare.example to 198.19.255.254
cached bare.example is 2001:db8::1
reply x.example is 3.3.3.3
dnsmasq: garbage line
garbage cached nope is 1.2.3.4
EOF
run_report
t_zero "$RC" "H：dns-report 退出 0"
rq dns_cache_queries 2 "H：只有带前缀/无前缀的 2 条 query 计入"
rq dns_cache_queries_a 1 "H：query[A] 只 1 条（syslog 前缀行）"
rq dns_cache_cached 2 "H：cached=2（syslog 前缀行 + 无前缀行）；not-dnsmasq/garbage 不计"
rq dns_cache_forwarded 1 "H：forwarded=1（无前缀行）；reply 不计"
rq dns_cache_hit_pct 67 "H：2/(2+1) → 67（四舍五入）"
rq dns_cache_size 0 "H：无启动行/cmdline → size=0"

new_case I
cat > "$NET/dns.log" <<'EOF'
dnsmasq: query[A] x.example from 10.0.0.5
dnsmasq: cached x.example is 1.2.3.4
dnsmasq: query[A] y.example from 10.0.0.5
dnsmasq: cached y.example is 1.2.3.5
dnsmasq: reply z.example is 9.9.9.9
EOF
run_report
rq dns_cache_cached 2 "I：cached=2"
rq dns_cache_forwarded 0 "I：forwarded=0（reply 不算）"
rq dns_cache_hit_pct 100 "I：全缓存命中 → hit_pct=100"

new_case J
cat > "$NET/dns.log" <<'EOF'
dnsmasq: query[A] a.example from 10.0.0.5
dnsmasq: cached a.example is 1.1.1.1
dnsmasq: query[A] b.example from 10.0.0.5
dnsmasq: forwarded b.example to 198.19.255.254
dnsmasq: query[A] c.example from 10.0.0.5
dnsmasq: forwarded c.example to 198.19.255.254
EOF
run_report
rq dns_cache_queries 3 "J：queries=3"
rq dns_cache_cached 1 "J：cached=1"
rq dns_cache_forwarded 2 "J：forwarded=2"
rq dns_cache_hit_pct 33 "J：1/(1+2) → 33（四舍五入）"

# ============================================================================
echo "== 6. 静态断言 / sh -n =="
# ============================================================================
SRC=$(cat "$DNSREPORT")
for _k in $CACHE_KEYS; do
  t_contains "$_k" "$SRC" "dns-report.sh 定义 $_k"
done
t_contains 'AH_NET_DIR' "$SRC" "dns-report.sh 支持 AH_NET_DIR 别名"
t_contains '缓存指标口径' "$SRC" "dns-report.sh 注明命中率/扫描口径"
t_eq "$(grep -cE '\|[[:space:]]*grep -[a-zA-Z]*q' "$DNSREPORT" 2>/dev/null || true)" 0 "dns-report.sh 没有 grep -q 管道"
for f in "$DNSREPORT" "$TESTDIR/test_cache_metrics.sh"; do
  sh -n "$f" 2>/dev/null
  t_zero $? "sh -n ${f##*/}"
done

t_summary
