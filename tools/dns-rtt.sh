#!/system/bin/sh
# tools/dns-rtt.sh —— 上游 DNS RTT 采样（主 / 备 + 多域名），给 S-hang 根因关联用（1.88，docs/40 §5 / docs/41）
#
# 背景：23:10–23:32 的 S-hang 突发假设是“主 VPN DNS 慢 + --strict-order 让 dnsmasq 阻塞”，但 1.86 的
# dns.log 没有时间戳、也没有历史 RTT 可证。本脚本每 interval 秒（默认 30s）用 Go 单次探测
# （`ah-netd dnsprobe --rtt`）分别测：
#   primary  = 当前 5353 主上游（$AH_NET_DIR/dns.up，通常是 198.19.255.254 隧道 DNS）
#   fallback = config 的 VPN_SHARE_DNS_FALLBACK（默认 223.5.5.5，走蜂窝直连）
# 1.92（docs/46）：每样本再对 primary 查询一组额外域名（默认 www.msftconnecttest.com、www.google.com、
# www.youtube.com；env DNS_RTT_NAMES 覆盖，空/- 关闭），用于区分“单域名正常、其它域名慢”。
# 追加一行 TSV 到 $AH_NET_DIR/dns-rtt.tsv：
#   ts  primary  fallback  primary_ms  primary_rc  fallback_ms  fallback_rc  extras
# 前 7 列与 1.88–1.91 完全一致；第 8 列 extras=`name=ms/rc;name=ms/rc`（额外域名只测 primary；
# 无额外域名/旧行为空）。只读 DNS，不改配置/路由；不改 5353；与 dns.watch_restart / dns_watch_context /
# dns_probe_fail 对齐。
#
# 用法：
#   dns-rtt.sh start [interval]   # 后台启动（默认 30s）
#   dns-rtt.sh stop / status
#   dns-rtt.sh sample             # 打印一行 TSV（不写文件）
#   dns-rtt.sh run [interval]     # 前台循环
#   dns-rtt.sh report [FILE]      # 汇总 avg/max/failures（含各域名）
# env（测试/覆盖）：AH_NET_DIR、AH_NETD_BIN、DNS_RTT_OUT、DNS_RTT_PIDFILE、DNS_RTT_CONF、VPN_SHARE_DNS_FALLBACK、
#   DNS_PROBE_NAME、DNS_RTT_NAMES（空格/逗号分隔；未设置=默认 3 个；空或 - = 关闭额外域名）、DNS_RTT_INTERVAL
set -u

MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || MODDIR=/data/adb/modules/auto_hotspot
NET_DIR=${AH_NET_DIR:-/data/local/tmp/ah_net}
BIN=${AH_NETD_BIN:-$MODDIR/bin/ah-netd}
CONF=${DNS_RTT_CONF:-$MODDIR/config.conf}
OUT=${DNS_RTT_OUT:-$NET_DIR/dns-rtt.tsv}
PIDF=${DNS_RTT_PIDFILE:-/data/local/tmp/ah_dns_rtt.pid}
NAME_DEF=${DNS_PROBE_NAME:-}
FALLBACK_DEF=${VPN_SHARE_DNS_FALLBACK:-}
DEFAULT_NAMES='www.msftconnecttest.com www.google.com www.youtube.com'

cfg_val() { # $1=key $2=def
  local v=""
  [ -f "$CONF" ] && v=$(sed -n "s/^[[:space:]]*$1=//p" "$CONF" 2>/dev/null | tail -n 1 | tr -d " \r\"'")
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

name_val() { local v="$NAME_DEF"; [ -n "$v" ] || v=$(cfg_val DNS_PROBE_NAME one.one.one.one); printf '%s' "$v"; }
fallback_val() { local v="$FALLBACK_DEF"; [ -n "$v" ] || v=$(cfg_val VPN_SHARE_DNS_FALLBACK 223.5.5.5); printf '%s' "$v"; }

# extra_names：规范化额外域名（空格分隔）。DNS_RTT_NAMES 未设置→默认；空/-→无；
# 支持逗号或空白分隔；过滤非法字符、base 域名（primary 列已测）与重复项。
extra_names() {
  local raw n base seen="" out=""
  if [ "${DNS_RTT_NAMES+x}" = x ]; then raw=$DNS_RTT_NAMES; else raw=$DEFAULT_NAMES; fi
  raw=$(printf '%s' "$raw" | tr ',' ' ')
  base=$(name_val)
  for n in $raw; do
    case "$n" in ''|none|-|*[!A-Za-z0-9._-]*) continue ;; esac
    [ "$n" = "$base" ] && continue
    case " $seen " in *" $n "*) continue ;; esac
    seen="$seen $n"
    out="${out:+$out }$n"
  done
  printf '%s' "$out"
}
EXTRA_NAMES=$(extra_names)

# probe_ms <ip> [name] → "ms rc"（ms 为 - 表示没有 rtt 输出）；失败 rc 由 dnsprobe 返回。
probe_ms() {
  local ip="$1" nm="${2-}" out rc ms
  [ -n "$nm" ] || nm=$(name_val)
  case "$ip" in
    ''|unknown|same|-|*[!0-9.]*) printf '%s %s' "-" "-"; return ;;
  esac
  out=$(timeout 3 "$BIN" dnsprobe --server "$ip" --port 53 --name "$nm" --timeout 1s --rtt 2>&1 >/dev/null); rc=$?
  ms=$(printf '%s\n' "$out" | sed -n 's/^rtt_ms=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  [ -n "$ms" ] || ms="-"
  printf '%s %s' "$ms" "$rc"
}

sample_line() {
  local now primary fb same=0 pms prc fms frc n ems erc extra=""
  now=$(date +%s)
  primary=$(cat "$NET_DIR/dns.up" 2>/dev/null | tr -d ' \r\n')
  [ -n "$primary" ] || primary="-"
  fb=$(fallback_val)
  [ "$fb" = "$primary" ] && same=1
  set -- $(probe_ms "$primary"); pms=$1; prc=$2
  if [ "$same" = 1 ]; then fms="-"; frc="-"; else set -- $(probe_ms "$fb"); fms=$1; frc=$2; fi
  # 额外域名：每样本对当前 primary 各查一次（只测 primary，不重复测 fallback）。
  for n in $EXTRA_NAMES; do
    set -- $(probe_ms "$primary" "$n"); ems=$1; erc=$2
    extra="${extra:+$extra;}$n=$ems/$erc"
  done
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$primary" "$fb" "$pms" "$prc" "$fms" "$frc" "$extra"
}

out_file() { printf '%s' "$OUT"; }

report() {
  local f="${1:-$(out_file)}" base
  [ -n "$f" ] && [ -f "$f" ] || { echo "dns-rtt report: no TSV" >&2; return 1; }
  base=$(name_val)
  awk -F'\t' -v base="$base" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    NR==1 { next }
    {
      n++
      if (n==1) { ts0=$1; pname=$2; fname=$3 }
      ts1=$1
      if ($4 ~ /^[0-9]+$/) { pn++; ps+=$4; if ($4>pmax) pmax=$4 }
      if ($5 != "" && $5+0 != 0) pfail++
      if ($6 ~ /^[0-9]+$/) { fn++; fs+=$6; if ($6>fmax) fmax=$6 }
      if ($7 != "" && $7+0 != 0) ffail++
      # 1.92：第 8 列 extras=`name=ms/rc;...`；旧行（7 列）自动跳过。
      if (NF >= 8 && $8 != "") {
        m = split($8, items, ";")
        for (i=1; i<=m; i++) {
          it = trim(items[i])
          if (it == "") continue
          eq = index(it, "=")
          if (eq <= 1) continue
          dn = substr(it, 1, eq-1)
          val = substr(it, eq+1)
          sl = index(val, "/")
          if (sl > 0) { ms = substr(val, 1, sl-1); rc = substr(val, sl+1) } else { ms = val; rc = "" }
          if (ms == "-" && (rc == "-" || rc == "")) continue
          if (!(dn in dseen)) { dseen[dn] = 1; dorder[++dcount] = dn }
          dtotal[dn]++
          if (ms ~ /^[0-9]+$/) { dnum[dn]++; dsum[dn] += ms; if (!(dn in dmax) || (ms+0) > (dmax[dn]+0)) dmax[dn] = ms+0 }
          if (rc != "" && rc != "-" && rc+0 != 0) dfail[dn]++
        }
      }
    }
    END {
      if (!n) { print "dns-rtt report: no samples"; exit 1 }
      span=ts1-ts0
      printf "samples=%d span_s=%d primary=%s fallback=%s\n", n, span, pname, fname
      printf "primary_avg_ms=%.1f primary_max_ms=%d primary_failures=%d\n", (pn>0?ps/pn:0), pmax+0, pfail+0
      printf "fallback_avg_ms=%.1f fallback_max_ms=%d fallback_failures=%d\n", (fn>0?fs/fn:0), fmax+0, ffail+0
      # 各域名：base 域名走 primary 列（历史/汇总一致）；额外域名来自 extras 列。
      if (base ~ /^[A-Za-z0-9._-]+$/) {
        printf "domain=%s upstream=primary samples=%d avg_ms=%.1f max_ms=%d failures=%d\n", base, n, (pn>0?ps/pn:0), pmax+0, pfail+0
      }
      for (i=1; i<=dcount; i++) {
        dn = dorder[i]
        printf "domain=%s upstream=primary samples=%d avg_ms=%.1f max_ms=%d failures=%d\n", dn, dtotal[dn], (dnum[dn]>0?dsum[dn]/dnum[dn]:0), dmax[dn]+0, dfail[dn]+0
      }
    }' "$f"
}

run_loop() {
  local iv="${1:-30}" f
  case "$iv" in ''|*[!0-9]*|0) iv=30 ;; esac
  mkdir -p "$(dirname "$OUT")" 2>/dev/null
  f=$(out_file)
  if [ ! -s "$f" ]; then
    printf 'ts\tprimary\tfallback\tprimary_ms\tprimary_rc\tfallback_ms\tfallback_rc\textras\n' > "$f"
  fi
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
  -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0" ;;
  *) echo "用法: dns-rtt.sh start [interval]|stop|status|sample|run [interval]|report [FILE]" >&2; exit 2 ;;
esac
