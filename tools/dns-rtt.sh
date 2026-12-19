#!/system/bin/sh
# tools/dns-rtt.sh —— 上游 DNS RTT 采样（主 / 备），给 S-hang 根因关联用（1.88，docs/40 §5 / docs/41）
#
# 背景：23:10–23:32 的 S-hang 突发假设是“主 VPN DNS 慢 + --strict-order 让 dnsmasq 阻塞”，但 1.86 的
# dns.log 没有时间戳、也没有历史 RTT 可证。本脚本每 interval 秒（默认 30s）用 Go 单次探测
# （`ah-netd dnsprobe --rtt`）分别测：
#   primary  = 当前 5353 主上游（$AH_NET_DIR/dns.up，通常是 198.19.255.254 隧道 DNS）
#   fallback = config 的 VPN_SHARE_DNS_FALLBACK（默认 223.5.5.5，走蜂窝直连）
# 追加一行 TSV 到 $AH_NET_DIR/dns-rtt.tsv：
#   ts  primary  fallback  primary_ms  primary_rc  fallback_ms  fallback_rc
# 只读 DNS，不改配置/路由；不改 5353；用于下次 S-hang 时与 dns.watch_restart / dns_probe_fail 对齐。
#
# 用法：
#   dns-rtt.sh start [interval]   # 后台启动（默认 30s）
#   dns-rtt.sh stop / status
#   dns-rtt.sh sample             # 打印一行 TSV（不写文件）
#   dns-rtt.sh run [interval]     # 前台循环
#   dns-rtt.sh report [FILE]      # 汇总 avg/max/failures
# env（测试/覆盖）：AH_NET_DIR、AH_NETD_BIN、DNS_RTT_OUT、DNS_RTT_PIDFILE、DNS_RTT_CONF、VPN_SHARE_DNS_FALLBACK、
#   DNS_PROBE_NAME、DNS_RTT_INTERVAL
set -u

MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || MODDIR=/data/adb/modules/auto_hotspot
NET_DIR=${AH_NET_DIR:-/data/local/tmp/ah_net}
BIN=${AH_NETD_BIN:-$MODDIR/bin/ah-netd}
CONF=${DNS_RTT_CONF:-$MODDIR/config.conf}
OUT=${DNS_RTT_OUT:-$NET_DIR/dns-rtt.tsv}
PIDF=${DNS_RTT_PIDFILE:-/data/local/tmp/ah_dns_rtt.pid}
NAME_DEF=${DNS_PROBE_NAME:-}
FALLBACK_DEF=${VPN_SHARE_DNS_FALLBACK:-}
HEADER='ts	primary	fallback	primary_ms	primary_rc	fallback_ms	fallback_rc'

cfg_val() { # $1=key $2=def
  local v=""
  [ -f "$CONF" ] && v=$(sed -n "s/^[[:space:]]*$1=//p" "$CONF" 2>/dev/null | tail -n 1 | tr -d " \r\"'")
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

name_val() { local v="$NAME_DEF"; [ -n "$v" ] || v=$(cfg_val DNS_PROBE_NAME one.one.one.one); printf '%s' "$v"; }
fallback_val() { local v="$FALLBACK_DEF"; [ -n "$v" ] || v=$(cfg_val VPN_SHARE_DNS_FALLBACK 223.5.5.5); printf '%s' "$v"; }

# probe_ms <ip> → "ms rc"（ms 为 - 表示没有 rtt 输出）；失败 rc 由 dnsprobe 返回。
probe_ms() {
  local ip="$1" out rc ms
  case "$ip" in
    ''|unknown|same|-|*[!0-9.]*) printf '%s %s' "-" "-"; return ;;
  esac
  out=$(timeout 3 "$BIN" dnsprobe --server "$ip" --port 53 --name "$(name_val)" --timeout 1s --rtt 2>&1 >/dev/null); rc=$?
  ms=$(printf '%s\n' "$out" | sed -n 's/^rtt_ms=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  [ -n "$ms" ] || ms="-"
  printf '%s %s' "$ms" "$rc"
}

sample_line() {
  local now primary fb same=0 pms prc fms frc
  now=$(date +%s)
  primary=$(cat "$NET_DIR/dns.up" 2>/dev/null | tr -d ' \r\n')
  [ -n "$primary" ] || primary="-"
  fb=$(fallback_val)
  [ "$fb" = "$primary" ] && same=1
  set -- $(probe_ms "$primary"); pms=$1; prc=$2
  if [ "$same" = 1 ]; then fms="-"; frc="-"; else set -- $(probe_ms "$fb"); fms=$1; frc=$2; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$primary" "$fb" "$pms" "$prc" "$fms" "$frc"
}

out_file() { printf '%s' "$OUT"; }

report() {
  local f="${1:-$(out_file)}"
  [ -n "$f" ] && [ -f "$f" ] || { echo "dns-rtt report: no TSV" >&2; return 1; }
  awk -F'\t' '
    NR==1 { next }
    {
      n++
      if (n==1) { ts0=$1; pname=$2; fname=$3 }
      ts1=$1
      if ($4 ~ /^[0-9]+$/) { pn++; ps+=$4; if ($4>pmax) pmax=$4 }
      if ($5 != "" && $5+0 != 0) pfail++
      if ($6 ~ /^[0-9]+$/) { fn++; fs+=$6; if ($6>fmax) fmax=$6 }
      if ($7 != "" && $7+0 != 0) ffail++
    }
    END {
      if (!n) { print "dns-rtt report: no samples"; exit 1 }
      span=ts1-ts0
      printf "samples=%d span_s=%d primary=%s fallback=%s\n", n, span, pname, fname
      printf "primary_avg_ms=%.1f primary_max_ms=%d primary_failures=%d\n", (pn>0?ps/pn:0), pmax+0, pfail+0
      printf "fallback_avg_ms=%.1f fallback_max_ms=%d fallback_failures=%d\n", (fn>0?fs/fn:0), fmax+0, ffail+0
    }' "$f"
}

run_loop() {
  local iv="${1:-30}" f
  case "$iv" in ''|*[!0-9]*|0) iv=30 ;; esac
  mkdir -p "$(dirname "$OUT")" 2>/dev/null
  f=$(out_file)
  [ -s "$f" ] || printf '%s\n' "$(printf '%s' "$HEADER" | tr ' ' '\t')" > "$f"
  printf '%s\n' "$$" > "$PIDF.$$" && mv -f "$PIDF.$$" "$PIDF"
  trap 'rm -f "$PIDF"; exit 0' TERM INT
  while :; do
    sample_line >> "$f"
    sleep "$iv" 2>/dev/null || sleep 5
  done
}

start_bg() {
  local iv="${1:-30}" old i=0
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *dns-rtt.sh*) true;; *) false;; esac; then
    echo "dns-rtt already running pid=$old"; return 0
  fi
  rm -f "$PIDF"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  else
    sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  fi
  while [ "$i" -lt 30 ]; do
    old=$(cat "$PIDF" 2>/dev/null)
    [ -n "$old" ] && [ -d "/proc/$old" ] && { echo "dns-rtt started pid=$old interval=${iv}s"; return 0; }
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  echo "dns-rtt failed to start" >&2; return 1
}

stop_bg() {
  local old
  old=$(cat "$PIDF" 2>/dev/null)
  case "$old" in ''|*[!0-9]*) echo "dns-rtt not running"; return 0 ;; esac
  if [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *dns-rtt.sh*) true;; *) false;; esac; then
    kill -TERM "$old" 2>/dev/null; sleep 0.3 2>/dev/null || :
    [ -d "/proc/$old" ] && kill -KILL "$old" 2>/dev/null
    echo "dns-rtt stopped pid=$old"
  else
    echo "dns-rtt not running (stale pidfile)"
  fi
  rm -f "$PIDF"
}

case "${1:-sample}" in
  sample) sample_line ;;
  run) shift; run_loop "${1:-30}" ;;
  start) shift; start_bg "${1:-30}" ;;
  stop) stop_bg ;;
  status)
    old=$(cat "$PIDF" 2>/dev/null)
    if [ -n "$old" ] && [ -d "/proc/$old" ]; then echo "running pid=$old"; else echo "not running"; fi
    f=$(out_file)
    [ -f "$f" ] && { echo "file=$f"; echo "samples=$(($(wc -l < "$f" | tr -d ' ') - 1))"; echo "last=$(tail -1 "$f" | cut -f1)"; } ;;
  report) shift; report "${1:-}" ;;
  -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) echo "用法: dns-rtt.sh start [interval]|stop|status|sample|run [interval]|report [FILE]" >&2; exit 2 ;;
esac
