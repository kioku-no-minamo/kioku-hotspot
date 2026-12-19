#!/system/bin/sh
# tools/dns-rtt-direct.sh —— 直连主上游 DNS RTT 采样（绕过 5353 缓存；223 对照），给 S-hang 根因关联用
# （1.95，docs/58；接 docs/56 §2.3 的手工直连对拍）
#
# 背景：docs/56 发现 dns-rtt 的多域名 extras 只在 dnsmasq cache miss 时才看到上游慢；
# 20:37 手工直连主上游 198.19.255.254:53 查 www.msftconnecttest.com 冷查询 568ms（随后 20ms），
# 而经 5353 只 20–23ms。本脚本每 interval 秒（默认 30s）绕过 5353，直接向：
#   primary = $AH_NET_DIR/dns.up（当前主上游，通常 198.19.255.254；空/非法/127.* / ::1 / localhost 跳过）
#   ctrl    = 223.5.5.5（固定对照；DNS_RTT_DIRECT_CTRL 可覆盖，空或 - 关闭）
# 用 `ah-netd dnsprobe --server <ip> --port 53 --name <dom> --timeout 1s --rtt` 测：
#   base 域名（DNS_PROBE_NAME 或 config.conf，默认 one.one.one.one）
#   extras（默认 www.msftconnecttest.com www.google.com www.youtube.com；DNS_RTT_NAMES 覆盖/关闭）
# primary 与 ctrl 各测 base + extras；不经过 dnsmasq/5353，只读 DNS，不改配置/路由。
# 追加一行 TSV 到 $AH_NET_DIR/dns-rtt-direct.tsv（与 dns-rtt.tsv 并行，互不影响）：
#   ts  primary  base_ms  base_rc  extras  ctrl  ctrl_base_ms  ctrl_base_rc  ctrl_extras
# 前 5 列 = primary 的目标 + base 的 ms/rc + extras=`name=ms/rc;name=ms/rc`；
# 后 4 列 = 223 对照的同构列（ctrl 为目标；对照关闭或与 primary 同 IP 时 ms/rc 记 -）。
# 缺失/跳过记 `-`；extras 为空 = 未配置额外域名或 primary 被跳过；rc 是 dnsprobe 退出码
# （0 成功；1 无响应/RCODE 错；2 参数错；124 外层 timeout；127 二进制/命令缺失）。
#
# 用法：
#   dns-rtt-direct.sh start [interval]   # 后台启动（默认 30s）
#   dns-rtt-direct.sh stop / status
#   dns-rtt-direct.sh sample             # 打印一行 TSV（不写文件）
#   dns-rtt-direct.sh run [interval]     # 前台循环
#   dns-rtt-direct.sh report [FILE]      # 按域名汇总 avg/max/failures/>=200ms 次数(ge200)与比例(ge200_pct)
# env（测试/覆盖）：AH_NET_DIR、AH_NETD_BIN、DNS_RTT_CONF、DNS_RTT_DIRECT_OUT、DNS_RTT_DIRECT_PIDFILE、
#   DNS_RTT_DIRECT_CTRL（默认 223.5.5.5；空或 - 关闭对照）、DNS_PROBE_NAME、DNS_RTT_NAMES
#   （空格/逗号分隔；未设置=默认 3 个；空或 - = 关闭额外域名；primary 与 ctrl 都测）、
#   DNS_RTT_DIRECT_INTERVAL（start/run 未显式给 interval 时使用，默认 30）
set -u

MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || MODDIR=/data/adb/modules/auto_hotspot
NET_DIR=${AH_NET_DIR:-/data/local/tmp/ah_net}
BIN=${AH_NETD_BIN:-$MODDIR/bin/ah-netd}
CONF=${DNS_RTT_CONF:-$MODDIR/config.conf}
OUT=${DNS_RTT_DIRECT_OUT:-$NET_DIR/dns-rtt-direct.tsv}
PIDF=${DNS_RTT_DIRECT_PIDFILE:-/data/local/tmp/ah_dns_rtt_direct.pid}
CTRL_DEF=${DNS_RTT_DIRECT_CTRL-223.5.5.5}
NAME_DEF=${DNS_PROBE_NAME:-}
DEFAULT_NAMES='www.msftconnecttest.com www.google.com www.youtube.com'
HDR='ts	primary	base_ms	base_rc	extras	ctrl	ctrl_base_ms	ctrl_base_rc	ctrl_extras'

cfg_val() { # $1=key $2=def
  local v=""
  [ -f "$CONF" ] && v=$(sed -n "s/^[[:space:]]*$1=//p" "$CONF" 2>/dev/null | tail -n 1 | tr -d " \r\"'")
  [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

name_val() {
  local v="$NAME_DEF"
  [ -n "$v" ] || v=$(cfg_val DNS_PROBE_NAME one.one.one.one)
  case "$v" in ''|*[!A-Za-z0-9._-]*) v=one.one.one.one ;; esac
  printf '%s' "$v"
}

# extra_names：规范化额外域名（空格分隔）。DNS_RTT_NAMES 未设置→默认；空/-→无；
# 支持逗号或空白分隔；过滤非法字符、base 域名（base 列已测）与重复项。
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

# usable_ip：可直连探测的上游地址。空/占位/回环（127.*、::1、localhost、0.0.0.0）跳过；
# 只接受 IPv4/IPv6 字面量字符，避免把奇怪内容传给 dnsprobe。
usable_ip() {
  local v="$1"
  case "$v" in ''|unknown|same|-|localhost|0.0.0.0|::1|127.*) return 1 ;; esac
  case "$v" in *[!0-9A-Fa-f:.]*) return 1 ;; esac
  return 0
}

# ctrl_val：223 对照目标；空或 - 表示关闭。
ctrl_val() {
  local v="$CTRL_DEF"
  case "$v" in ''|-) printf '%s' "-" ;; *) printf '%s' "$v" ;; esac
}

# probe_ms <ip> [name] → "ms rc"（ms 为 - 表示没有 rtt 输出）；失败 rc 由 dnsprobe 返回。
probe_ms() {
  local ip="$1" nm="${2-}" out rc ms
  [ -n "$nm" ] || nm=$(name_val)
  out=$(timeout 3 "$BIN" dnsprobe --server "$ip" --port 53 --name "$nm" --timeout 1s --rtt 2>&1 >/dev/null); rc=$?
  ms=$(printf '%s\n' "$out" | sed -n 's/^rtt_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$ms" ] || ms="-"
  case "$ms" in *[!0-9]*) ms=${ms%%[!0-9]*} ;; esac
  [ -n "$ms" ] || ms="-"
  printf '%s %s' "$ms" "$rc"
}

sample_line() {
  local now primary ctrl p_ok=0 c_ok=0 pms prc cms crc n ems erc extra="" cextra=""
  now=$(date +%s)
  primary=""
  [ -r "$NET_DIR/dns.up" ] && primary=$(tr -d ' \t\r\n' < "$NET_DIR/dns.up" 2>/dev/null)
  [ -n "$primary" ] || primary="-"
  ctrl=$(ctrl_val)
  usable_ip "$primary" && p_ok=1
  usable_ip "$ctrl" && c_ok=1
  [ "$c_ok" = 1 ] || ctrl="-"
  if [ "$p_ok" = 1 ]; then
    set -- $(probe_ms "$primary"); pms=$1; prc=$2
    for n in $EXTRA_NAMES; do
      set -- $(probe_ms "$primary" "$n"); ems=$1; erc=$2
      extra="${extra:+$extra;}$n=$ems/$erc"
    done
  else
    pms="-"; prc="-"; extra=""
  fi
  # 对照：关闭、目标非法、或与 primary 同 IP（fail-open 到 223 时）都不重复探测，ms/rc 记 -。
  if [ "$c_ok" = 1 ] && [ "$ctrl" != "$primary" ]; then
    set -- $(probe_ms "$ctrl"); cms=$1; crc=$2
    for n in $EXTRA_NAMES; do
      set -- $(probe_ms "$ctrl" "$n"); ems=$1; erc=$2
      cextra="${cextra:+$cextra;}$n=$ems/$erc"
    done
  else
    cms="-"; crc="-"; cextra=""
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$now" "$primary" "$pms" "$prc" "$extra" "$ctrl" "$cms" "$crc" "$cextra"
}

out_file() { printf '%s' "$OUT"; }

# report [FILE]：按域名（primary / ctrl 两组）输出 avg/max/failures/ge200/ge200_pct。
# 口径：samples=有探测结果（数值 ms 或 rc 非 -）的条数；avg/max 只用数值 ms；
#       failures=rc 非 0；ge200=数值 ms>=200 的次数（含 rc!=0 但仍有 rtt_ms 的超时样本，
#       与 docs/56 的 grep 口径一致）；ge200_pct=ge200/samples*100。
report() {
  local f="${1:-$(out_file)}" base
  [ -n "$f" ] && [ -f "$f" ] || { echo "dns-rtt-direct report: no TSV" >&2; return 1; }
  base=$(name_val)
  awk -F'\t' -v base="$base" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function add(up, dn, ms, rc,    key, isnum) {
      if (dn == "") return
      isnum = (ms ~ /^[0-9]+$/)
      if (!isnum && (rc == "" || rc == "-")) return
      key = up "|" dn
      if (!(key in seen)) {
        seen[key] = 1
        order[++cnt] = key
        s_dn[key] = dn
        s_up[key] = up
      }
      total[key]++
      if (isnum) {
        num[key]++
        sum[key] += ms
        if (!(key in mx) || (ms + 0) > mx[key]) mx[key] = ms + 0
        if ((ms + 0) >= 200) ge[key]++
      }
      if (rc ~ /^[0-9]+$/ && (rc + 0) != 0) fail[key]++
    }
    function domline(key,    dn, up) {
      dn = s_dn[key]; up = s_up[key]
      printf "domain=%s upstream=%s samples=%d avg_ms=%.1f max_ms=%d failures=%d ge200=%d ge200_pct=%.1f\n", \
        dn, up, total[key], (num[key] > 0 ? sum[key] / num[key] : 0), mx[key] + 0, fail[key] + 0, \
        ge[key] + 0, (total[key] > 0 ? (ge[key] + 0) / total[key] * 100 : 0)
    }
    {
      if ($1 == "ts") next
      if (NF < 4 || $1 !~ /^[0-9]+$/) next
      n++
      if (n == 1) ts0 = $1
      ts1 = $1
      if (NF >= 2 && $2 != "" && $2 != "-") pname = $2
      if (NF >= 6 && $6 != "" && $6 != "-") cname = $6
      # primary base（第 3/4 列）
      if ($3 ~ /^[0-9]+$/) {
        pn++; pnum++; ps += $3; if ($3 > pmax) pmax = $3; if (($3 + 0) >= 200) pge++
      } else if ($4 != "" && $4 != "-") pn++
      if ($4 ~ /^[0-9]+$/ && ($4 + 0) != 0) pfail++
      add("primary", base, $3, $4)
      # primary extras（第 5 列）
      if (NF >= 5 && $5 != "" && $5 != "-") {
        m = split($5, items, ";")
        for (i = 1; i <= m; i++) {
          it = trim(items[i]); if (it == "") continue
          eq = index(it, "="); if (eq <= 1) continue
          dn = substr(it, 1, eq - 1); val = substr(it, eq + 1)
          sl = index(val, "/")
          if (sl > 0) { ms = substr(val, 1, sl - 1); rc = substr(val, sl + 1) } else { ms = val; rc = "" }
          add("primary", dn, ms, rc)
        }
      }
      # ctrl base（第 7/8 列）
      if ($7 ~ /^[0-9]+$/) {
        cn++; cnum++; cs += $7; if ($7 > cmax) cmax = $7; if (($7 + 0) >= 200) cge++
      } else if ($8 != "" && $8 != "-") cn++
      if ($8 ~ /^[0-9]+$/ && ($8 + 0) != 0) cfail++
      add("ctrl", base, $7, $8)
      # ctrl extras（第 9 列）
      if (NF >= 9 && $9 != "" && $9 != "-") {
        m = split($9, items, ";")
        for (i = 1; i <= m; i++) {
          it = trim(items[i]); if (it == "") continue
          eq = index(it, "="); if (eq <= 1) continue
          dn = substr(it, 1, eq - 1); val = substr(it, eq + 1)
          sl = index(val, "/")
          if (sl > 0) { ms = substr(val, 1, sl - 1); rc = substr(val, sl + 1) } else { ms = val; rc = "" }
          add("ctrl", dn, ms, rc)
        }
      }
    }
    END {
      if (!n) { print "dns-rtt-direct report: no samples"; exit 1 }
      span = ts1 - ts0
      printf "samples=%d span_s=%d primary=%s ctrl=%s\n", n, span, (pname == "" ? "-" : pname), (cname == "" ? "-" : cname)
      printf "primary_avg_ms=%.1f primary_max_ms=%d primary_failures=%d primary_ge200=%d primary_ge200_pct=%.1f\n", \
        (pnum > 0 ? ps / pnum : 0), pmax + 0, pfail + 0, pge + 0, (pn > 0 ? (pge + 0) / pn * 100 : 0)
      printf "ctrl_avg_ms=%.1f ctrl_max_ms=%d ctrl_failures=%d ctrl_ge200=%d ctrl_ge200_pct=%.1f\n", \
        (cnum > 0 ? cs / cnum : 0), cmax + 0, cfail + 0, cge + 0, (cn > 0 ? (cge + 0) / cn * 100 : 0)
      for (i = 1; i <= cnt; i++) if (s_up[order[i]] == "primary") domline(order[i])
      for (i = 1; i <= cnt; i++) if (s_up[order[i]] == "ctrl") domline(order[i])
    }' "$f"
}

run_loop() {
  local iv="${1:-${DNS_RTT_DIRECT_INTERVAL:-30}}" f
  case "$iv" in ''|*[!0-9]*|0) iv=30 ;; esac
  mkdir -p "$(dirname "$OUT")" "$(dirname "$PIDF")" 2>/dev/null
  f=$(out_file)
  if [ ! -s "$f" ]; then
    printf '%s\n' "$HDR" > "$f"
  fi
  printf '%s\n' "$$" > "$PIDF.$$" && mv -f "$PIDF.$$" "$PIDF"
  trap '[ "$(cat "$PIDF" 2>/dev/null)" = "$$" ] && rm -f "$PIDF"; exit 0' TERM INT
  while :; do
    mkdir -p "$(dirname "$f")" 2>/dev/null
    sample_line >> "$f"
    sleep "$iv" 2>/dev/null || sleep 5
  done
}

start_bg() {
  local iv="${1:-${DNS_RTT_DIRECT_INTERVAL:-30}}" old i=0
  case "$iv" in ''|*[!0-9]*|0) iv=30 ;; esac
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *dns-rtt-direct.sh*) true;; *) false;; esac; then
    echo "dns-rtt-direct already running pid=$old"; return 0
  fi
  rm -f "$PIDF"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  else
    sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  fi
  while [ "$i" -lt 30 ]; do
    old=$(cat "$PIDF" 2>/dev/null)
    [ -n "$old" ] && [ -d "/proc/$old" ] && { echo "dns-rtt-direct started pid=$old interval=${iv}s"; return 0; }
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  echo "dns-rtt-direct failed to start" >&2; return 1
}

stop_bg() {
  local old
  old=$(cat "$PIDF" 2>/dev/null)
  case "$old" in ''|*[!0-9]*) echo "dns-rtt-direct not running"; return 0 ;; esac
  if [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *dns-rtt-direct.sh*) true;; *) false;; esac; then
    kill -TERM "$old" 2>/dev/null; sleep 0.3 2>/dev/null || :
    [ -d "/proc/$old" ] && kill -KILL "$old" 2>/dev/null
    echo "dns-rtt-direct stopped pid=$old"
  else
    echo "dns-rtt-direct not running (stale pidfile)"
  fi
  rm -f "$PIDF"
}

status_bg() {
  local old f
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *dns-rtt-direct.sh*) true;; *) false;; esac; then
    echo "running pid=$old"
  elif [ -n "$old" ] && [ -d "/proc/$old" ]; then
    echo "not running (pid $old is not dns-rtt-direct)"
  elif [ -n "$old" ]; then
    echo "not running (stale pidfile)"
  else
    echo "not running"
  fi
  f=$(out_file)
  if [ -f "$f" ]; then
    echo "file=$f"
    echo "samples=$(awk 'NR>1 && $1 != "" {n++} END {print n+0}' "$f" 2>/dev/null)"
    echo "last=$(tail -n 1 "$f" 2>/dev/null | cut -f1)"
  fi
}

case "${1:-sample}" in
  sample) sample_line ;;
  run) shift; run_loop "${1:-}" ;;
  start) shift; start_bg "${1:-}" ;;
  stop) stop_bg ;;
  status) status_bg ;;
  report) shift; report "${1:-}" ;;
  -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0" ;;
  *) echo "用法: dns-rtt-direct.sh start [interval]|stop|status|sample|run [interval]|report [FILE]" >&2; exit 2 ;;
esac
