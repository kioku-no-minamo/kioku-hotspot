#!/system/bin/sh
# tools/dns-report.sh —— DNS 可观测性只读报告（1.83；1.92 追加 dnsmasq 缓存/TTL 指标，见 docs/47）
#
# 用途：
#   - WebUI「稳定性」卡 / `webroot/api.sh stability`、`api.sh dnshealth`
#   - `tools/status.sh` 的 `== DNS / 看门狗 ==`
#   - 离线测试 tests/test_observability.sh
#
# 只读：不写任何状态/事件/日志，不调外部通知；输入缺失时输出默认值，始终退出 0。
# 输出：每行一个 `key=value`，字段顺序固定（见文件末尾）。
#
# 数据来源：
#   $DNS_NET_DIR/dns.pid dns.start dns.up dns.fallback dns.force_fb dns.log
#   $DNS_NET_DIR/dns.watch_restart（可选；看门狗最近一次触发时间）
#   $DNS_REPORT_PROC/<pid>/cmdline（引擎 / 严格顺序 / 用户模式推断；默认 /proc）
#   $DNS_NET_DIR/dns.log + 上面的 cmdline（1.92 缓存/TTL 指标；见下方「缓存指标口径」）
#   $AH_STATE_DIR/net.json（dns_probe / fail_open / dns_failover）
#   $AH_STATE_DIR/events-*.jsonl（今日 / 近 1 小时重启；最近重启原因 = 最后一条
#       dns_proxy_start 前 15s 内最新的触发类事件，否则回落 dns_proxy_start:<detail>）
#       2.05 后续：近 1 小时重启拆成「意外失败重启」（触发类事件为 dns_stopped_watch /
#       dns_probe_restart / dns_upstream_fallback，或无触发事件的启动/手动重启）与
#       「正常上游切换」（触发类事件是 dns_upstream_switch，即 fail-open 切换主上游）。
#
# 环境覆盖（离线测试用；设备上不要设置）：
#   AH_STATE_DIR       事件/状态目录（默认 /data/local/tmp/ah_state）
#   DNS_NET_DIR        netmon 运行目录（默认 ${AH_NET_DIR:-/data/local/tmp/ah_net}）
#   AH_NET_DIR         同上别名（只在 DNS_NET_DIR 未设时生效；netmon/soak/dns-rtt 用这个名字）
#   MODDIR             模块根（默认由脚本位置推导；用于默认引擎路径与 dhcpdns 回退）
#   DNS_REPORT_NOW     now（epoch；默认 date +%s）
#   DNS_REPORT_TETHER  tether 结果覆盖：stopped | running:<pid> | unknown
#   DNS_REPORT_PROC    /proc 覆盖（默认 /proc；读 dns.pid 存活 / cmdline）
#   DNS_RESTART_ALERT_PER_HOUR  1h 重启告警阈值（默认 6）
#
# 告警优先级（首个命中即止）：
#   1) dns_restarts_unexpected_1h >= 阈值 → dns_alert_reason=unexpected_restarts_1h=<n>>=<thr>
#   2) dns_force_fb_left > 0（force_fb 生效）→ dns_alert_reason=force_fb=<秒>s
#   3) dns_tether=running:*               → dns_alert_reason=tether=running
#   否则 dns_alert=0、dns_alert_reason 为空。
#
# 约定：
#   - dns_pid / dns_uptime / 计数 / dns_force_fb_left / dns_log_bytes / dns_watchdog_last
#     在缺失或无效时为 0；dns_last_restart_reason 无重启记录时为空。
#   - dns_engine 只在有存活 pid 且能读到 cmdline 时推断；否则 unknown。
#     cmdline 含 --strict-order → *-failover；argv0 为模块内 */bin/dnsmasq → bundled-*；
#     /system/* 下 → system-*（system-2.51-single / system-failover）。
#   - dns_engine_path：运行中为 argv0；无 cmdline 时回落到默认二进制
#     （模块 bin/dnsmasq 存在则用它，否则 /system/bin/dnsmasq）。
#   - dns_tether：有 DNS_REPORT_TETHER 时直接归一化使用；否则 pgrep 快速检测；
#     无 pgrep 时试 dhcpdns.sh status；都不可得则 unknown。
#   - 今日 = 以 DNS_REPORT_NOW 的本地日期命名的 events-YYYY-MM-DD.jsonl；
#     近 1 小时 = 所有 events-*.jsonl 中 now-3600 <= ts <= now 的 dns_proxy_start。
#   - 触发类事件：dns_stopped_watch / dns_probe_restart / dns_upstream_fallback /
#     dns_upstream_switch；只取不晚于最后一条 dns_proxy_start 的事件。
#
# 缓存指标口径（1.92；只读 dns.log，无时间戳；netmon 每次 dns_spawn 会 : > dns.log，
# 所以只反映当前 dnsmasq 实例自启动以来的日志；dnsmasq 2.93 的 --log-queries 不打印 TTL）：
#   接受行：`dnsmasq: ...`、`dnsmasq[pid]: ...`（可带 syslog 时间/主机前缀），以及无前缀但
#   以 query[/forwarded/cached/reply/started, 开头的容错行；其它行忽略。
#   dns_cache_queries      query[...] 行数（所有查询类型；客户端每发一次查询一行）
#   dns_cache_queries_a    query[A] 行数（与 docs/40 的 query[A] 查询量口径一致）
#   dns_cache_cached       cached ... 行数（从缓存直接应答的记录行；一次查询可多行）
#   dns_cache_forwarded    forwarded ... 行数（向上游转发的尝试行；重试/多上游可多行）
#   dns_cache_hit_pct      100*cached/(cached+forwarded)，四舍五入取整；分母 0 → 0。
#                          **日志行级近似命中率**，不是严格查询级命中率（多 IP/CNAME/重试会放大
#                          各计数）；只用于趋势/排障，不要当成精确 SLA。
#   dns_cache_size         cmdline 的 --cache-size=N（也接受 `--cache-size N`）；cmdline 没写该
#                          参数时回退 dns.log 启动行 `started, ... cachesize N`；都没有 → 0（未知）。
#   dns_cache_ttl          cmdline 的 --max-cache-ttl=N（缓存 TTL 上限）；未配置 → 0。
#                          实际 TTL 由上游应答决定且不写日志，无法从这里观测。
#   dns_cache_min_ttl      cmdline 的 --min-cache-ttl=N；未配置 → 0。
#   reply 行不参与任何计数；非 dnsmasq 行忽略。

SELF_DIR=$(cd "${0%/*}" 2>/dev/null && pwd)
[ -n "$SELF_DIR" ] || SELF_DIR=$(pwd)
SELF_ROOT=$(cd "$SELF_DIR/.." 2>/dev/null && pwd)
[ -n "$SELF_ROOT" ] || SELF_ROOT=$SELF_DIR/..
MODDIR=${MODDIR:-$SELF_ROOT}

# state.sh 提供 state_get；从脚本自身位置加载（不依赖外部 MODDIR 指向真实模块）。
if [ -f "$SELF_ROOT/tools/state.sh" ]; then
  . "$SELF_ROOT/tools/state.sh"
fi
AH_STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
DNS_NET_DIR=${DNS_NET_DIR:-${AH_NET_DIR:-/data/local/tmp/ah_net}}
DNS_REPORT_PROC=${DNS_REPORT_PROC:-/proc}

REPORT_NOW=${DNS_REPORT_NOW:-}
case "$REPORT_NOW" in ''|*[!0-9]*) REPORT_NOW=$(date +%s) ;; esac

file_trim() {
  [ -f "$1" ] || return 0
  sed -n '1{s/^[[:space:]]*//; s/[[:space:]]*$//; p;}' "$1" 2>/dev/null
}
uint_or_zero() {
  case "${1-}" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac
}
net_get() {
  [ -f "$AH_STATE_DIR/net.json" ] || return 0
  command -v state_get >/dev/null 2>&1 || return 0
  state_get "$AH_STATE_DIR/net.json" "$1" 2>/dev/null
}

# ---------------------------------------------------------------- DNS 进程 ----
raw_pid=$(file_trim "$DNS_NET_DIR/dns.pid")
case "$raw_pid" in ''|*[!0-9]*) raw_pid=0 ;; esac
dns_pid=$raw_pid
pid_alive=0
if [ "$dns_pid" -gt 0 ] 2>/dev/null && [ -d "$DNS_REPORT_PROC/$dns_pid" ]; then pid_alive=1; fi

cmd=""
if [ "$pid_alive" = 1 ] && [ -f "$DNS_REPORT_PROC/$dns_pid/cmdline" ]; then
  cmd=$(tr '\000' ' ' < "$DNS_REPORT_PROC/$dns_pid/cmdline" 2>/dev/null | tr '\n\r\t' '   ' | sed 's/[ ][ ]*/ /g; s/^ //; s/ $//')
fi
argv0=""
[ -n "$cmd" ] && argv0=${cmd%% *}

dns_uptime=0
if [ "$pid_alive" = 1 ]; then
  start_ts=$(file_trim "$DNS_NET_DIR/dns.start")
  case "$start_ts" in
    ''|*[!0-9]*) ;;
    *) if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$REPORT_NOW" -ge "$start_ts" ]; then dns_uptime=$((REPORT_NOW - start_ts)); fi ;;
  esac
fi

dns_strict_order=0
case " $cmd " in *" --strict-order "*) dns_strict_order=1 ;; esac

dns_user_mode=unknown
case " $cmd " in
  *" --user= "*) dns_user_mode=empty ;;
  *" --user=root "*) dns_user_mode=root ;;
esac

dns_engine=unknown
if [ -n "$cmd" ]; then
  engine_bundled=0
  case "$argv0" in
    /system/*|*/system/*) engine_bundled=0 ;;
    */bin/dnsmasq|*/sbin/dnsmasq) engine_bundled=1 ;;
    *) engine_bundled=0 ;;
  esac
  if [ "$engine_bundled" = 1 ]; then
    if [ "$dns_strict_order" = 1 ]; then dns_engine=bundled-2.93-failover; else dns_engine=bundled-2.93-single; fi
  else
    if [ "$dns_strict_order" = 1 ]; then dns_engine=system-failover; else dns_engine=system-2.51-single; fi
  fi
fi

dns_engine_path=$argv0
if [ -z "$dns_engine_path" ]; then
  if [ -f "$MODDIR/bin/dnsmasq" ]; then dns_engine_path="$MODDIR/bin/dnsmasq"; else dns_engine_path=/system/bin/dnsmasq; fi
fi

# ---------------------------------------------------------------- 上游 / 状态 ----
dns_upstream=$(file_trim "$DNS_NET_DIR/dns.up")
if [ -z "$dns_upstream" ]; then dns_upstream=$(net_get upstream); fi
dns_fallback=$(file_trim "$DNS_NET_DIR/dns.fallback")

dns_probe=$(net_get dns_probe)
[ -n "$dns_probe" ] || dns_probe=unknown
dns_fail_open=$(net_get fail_open)
case "$dns_fail_open" in 1) ;; *) dns_fail_open=0 ;; esac
dns_failover=$(net_get dns_failover)
case "$dns_failover" in 1) ;; *) dns_failover=0 ;; esac

# ---------------------------------------------------------------- 重启事件 ----
day=$(date -d "@$REPORT_NOW" +%Y-%m-%d 2>/dev/null)
case "$day" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
  *) day=$(date +%Y-%m-%d) ;;
esac

dns_restarts_today=0
today_file="$AH_STATE_DIR/events-$day.jsonl"
if [ -f "$today_file" ]; then
  dns_restarts_today=$(awk -v now="$REPORT_NOW" '
    {
      ts = 0
      if (match($0, /"ts":[0-9]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5) + 0
      if (ts > now) next
      if (index($0, "\"event\":\"dns_proxy_start\"") > 0) n++
    }
    END { print n + 0 }' "$today_file" 2>/dev/null)
  dns_restarts_today=$(uint_or_zero "$dns_restarts_today")
fi

# 一次 awk 扫描所有事件文件：输出
#   行1 = 近 1h dns_proxy_start 数
#   行2 = 最后一条 dns_proxy_start 的 ts（无则 0）
#   行3 = 最近重启原因（无重启则空）
event_scan() {
  local f
  set --
  for f in "$AH_STATE_DIR"/events-*.jsonl; do
    [ -f "$f" ] && set -- "$@" "$f"
  done
  if [ "$#" -eq 0 ]; then
    printf '0\n0\n\n0\n0\n'
    return 0
  fi
  awk -v now="$REPORT_NOW" -v since="$((REPORT_NOW - 3600))" -v win=15 '
    function unesc(s,   i, n, c, d, out) {
      out = ""; n = length(s); i = 1
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "\\" && i < n) {
          i++; d = substr(s, i, 1)
          if (d == "n" || d == "t" || d == "r") out = out " "; else out = out d
        } else out = out c
        i++
      }
      return out
    }
    {
      seq++
      ts = 0; ev = ""; de = ""
      if (match($0, /"ts":[0-9]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5) + 0
      if (ts <= 0 || ts > now) next
      if (match($0, /"event":"([^"\\]|\\.)*"/)) {
        ev = substr($0, RSTART + 9, RLENGTH - 10)
        ev = unesc(ev)
      }
      if (match($0, /"detail":"([^"\\]|\\.)*"/)) {
        de = substr($0, RSTART + 10, RLENGTH - 11)
        de = unesc(de)
      }
      if (ev == "dns_proxy_start") {
        if (ts >= since) {
          h1++
          # 2.05 后续：按「最近一条 trigger 事件」分类（仅看当前 start 之前的事件，
          # 15s 窗口与上面 last_restart_reason 同口径）。
          if (ltrg_ts > 0 && ts >= ltrg_ts && (ts - ltrg_ts) <= win && ltrg_ev == "dns_upstream_switch") sw1++
          else un1++
        }
        if (ts > last_ts || (ts == last_ts && seq > last_seq)) {
          last_ts = ts; last_seq = seq; last_detail = de
        }
        next
      }
      if (ev == "dns_stopped_watch" || ev == "dns_probe_restart" || ev == "dns_upstream_fallback" || ev == "dns_upstream_switch") {
        trg_ts[seq] = ts; trg_ev[seq] = ev; trg_de[seq] = de
        if (ts >= ltrg_ts) { ltrg_ts = ts; ltrg_ev = ev }
      }
    }
    END {
      best = -1
      for (i = 1; i <= seq; i++) {
        if (!(i in trg_ev)) continue
        if (trg_ts[i] < last_ts - win || trg_ts[i] > last_ts) continue
        if (trg_ts[i] == last_ts && i > last_seq) continue
        if (trg_ts[i] > best || (trg_ts[i] == best && i > bestseq)) {
          best = trg_ts[i]; bestseq = i; best_ev = trg_ev[i]; best_de = trg_de[i]
        }
      }
      if (last_ts > 0) {
        sub(/^[ \t]+/, "", last_detail); sub(/[ \t]+$/, "", last_detail)
        gsub(/[ \t]+/, " ", last_detail)
      }
      printf "%d\n%d\n", h1 + 0, last_ts + 0
      if (last_ts > 0) {
        if (best >= 0) {
          sub(/^[ \t]+/, "", best_de); sub(/[ \t]+$/, "", best_de)
          gsub(/[ \t]+/, " ", best_de)
          printf "%s:%s\n", best_ev, best_de
        } else {
          printf "dns_proxy_start:%s\n", last_detail
        }
      } else {
        printf "\n"
      }
      printf "%d\n%d\n", un1 + 0, sw1 + 0
    }
  ' "$@" 2>/dev/null
}

scan=$(event_scan)
dns_restarts_1h=$(printf '%s\n' "$scan" | sed -n '1p')
dns_last_restart_ts=$(printf '%s\n' "$scan" | sed -n '2p')
dns_last_restart_reason=$(printf '%s\n' "$scan" | sed -n '3p')
dns_restarts_unexpected_1h=$(printf '%s\n' "$scan" | sed -n '4p')
dns_restarts_switch_1h=$(printf '%s\n' "$scan" | sed -n '5p')
[ -n "$dns_restarts_1h" ] || dns_restarts_1h=0
[ -n "$dns_last_restart_ts" ] || dns_last_restart_ts=0
[ -n "$dns_restarts_unexpected_1h" ] || dns_restarts_unexpected_1h=0
[ -n "$dns_restarts_switch_1h" ] || dns_restarts_switch_1h=0
dns_restarts_1h=$(uint_or_zero "$dns_restarts_1h")
dns_last_restart_ts=$(uint_or_zero "$dns_last_restart_ts")
dns_restarts_unexpected_1h=$(uint_or_zero "$dns_restarts_unexpected_1h")
dns_restarts_switch_1h=$(uint_or_zero "$dns_restarts_switch_1h")

# ---------------------------------------------------------------- force_fb ----
dns_force_fb_left=0
ff=$(file_trim "$DNS_NET_DIR/dns.force_fb")
case "$ff" in
  ''|*[!0-9]*) ;;
  *) if [ "$ff" -gt "$REPORT_NOW" ] 2>/dev/null; then dns_force_fb_left=$((ff - REPORT_NOW)); fi ;;
esac

# ---------------------------------------------------------------- tether ----
normalize_tether() {
  local t
  t=$(printf '%s' "${1-}" | tr -d ' \r\n\t')
  case "$t" in
    stopped) printf 'stopped\n' ;;
    running:*)
      t=${t#running:}
      t=${t%%,*}
      case "$t" in
        ''|*[!0-9]*) printf 'unknown\n' ;;
        *) printf 'running:%s\n' "$t" ;;
      esac ;;
    *) printf 'unknown\n' ;;
  esac
}

detect_tether() {
  local p c
  if command -v pgrep >/dev/null 2>&1; then
    for p in $(pgrep -f -- '--user dns_tether' 2>/dev/null) $(pgrep -f -- '--listen-mark ' 2>/dev/null); do
      c=$(tr '\000' ' ' < "$DNS_REPORT_PROC/$p/cmdline" 2>/dev/null)
      case "$c" in
        */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) printf 'running:%s\n' "$p"; return 0 ;;
      esac
    done
    printf 'stopped\n'
    return 0
  fi
  # 无 pgrep 的极简环境：退回 dhcpdns status（设备 toybox 有 pgrep，通常不会走这里）
  if [ -f "$MODDIR/tools/dhcpdns.sh" ]; then
    c=$(sh "$MODDIR/tools/dhcpdns.sh" status 2>/dev/null | sed -n 's/^tether=//p' | sed -n '1p')
    if [ -n "$c" ]; then normalize_tether "$c"; return 0; fi
  fi
  printf 'unknown\n'
}

if [ -n "${DNS_REPORT_TETHER:-}" ]; then
  dns_tether=$(normalize_tether "$DNS_REPORT_TETHER")
else
  dns_tether=$(detect_tether)
fi
[ -n "$dns_tether" ] || dns_tether=unknown

# ---------------------------------------------------------------- 日志 / 看门狗 ----
dns_log_bytes=0
if [ -f "$DNS_NET_DIR/dns.log" ]; then
  dns_log_bytes=$(wc -c < "$DNS_NET_DIR/dns.log" 2>/dev/null | tr -d ' \r\n')
  dns_log_bytes=$(uint_or_zero "$dns_log_bytes")
fi

# ---------------------------------------------------------------- 缓存 / TTL ----
# 一次 awk 扫 dns.log：行1=query[*] 行数，行2=query[A] 行数，行3=cached 行数，
# 行4=forwarded 行数，行5=启动行 cachesize（无则 0）。不产生任何写操作。
cache_scan() {
  [ -f "$DNS_NET_DIR/dns.log" ] || return 0
  awk '
    BEGIN { qq = 0; qa = 0; cc = 0; ff = 0; cs = 0 }
    {
      line = $0
      rest = ""
      # 快路径：绝大多数行以 dnsmasq: 或 dnsmasq[pid]: 开头（$0 丢给 awk 做空白切分）。
      if (substr(line, 1, 7) == "dnsmasq") {
        ch = substr(line, 8, 1)
        if (ch == ":" || ch == "[") {
          p = index(line, ":")
          if (p > 0) rest = substr(line, p + 1)
        }
      } else {
        # 慢路径：syslog 前缀（"... host dnsmasq[pid]: ..."）或无前缀的容错行。
        ix = index(line, " dnsmasq")
        if (ix > 0) {
          ch = substr(line, ix + 8, 1)
          if (ch == ":" || ch == "[") {
            p = index(substr(line, ix + 1), ":")
            if (p > 0) rest = substr(line, ix + 1 + p)
          }
        } else {
          rest = line
        }
      }
      $0 = rest
      if ($1 == "") next
      if (substr($1, 1, 6) == "query[" && substr($1, length($1), 1) == "]") {
        qq++
        if ($1 == "query[A]") qa++
        next
      }
      if ($1 == "cached" && NF >= 2) { cc++; next }
      if ($1 == "forwarded" && NF >= 2) { ff++; next }
      if ($1 == "started," && match($0, /cachesize[ \t]+[0-9]+/)) {
        cs = substr($0, RSTART, RLENGTH)
        sub(/^cachesize[ \t]+/, "", cs)
        cs += 0
      }
    }
    END { printf "%d\n%d\n%d\n%d\n%d\n", qq + 0, qa + 0, cc + 0, ff + 0, cs + 0 }
  ' "$DNS_NET_DIR/dns.log" 2>/dev/null
}

dns_cache_queries=0
dns_cache_queries_a=0
dns_cache_cached=0
dns_cache_forwarded=0
dns_cache_hit_pct=0
dns_cache_size=0
dns_cache_ttl=0
dns_cache_min_ttl=0

cache_out=$(cache_scan 2>/dev/null)
log_cache_size=0
if [ -n "$cache_out" ]; then
  {
    IFS= read -r dns_cache_queries
    IFS= read -r dns_cache_queries_a
    IFS= read -r dns_cache_cached
    IFS= read -r dns_cache_forwarded
    IFS= read -r log_cache_size
  } <<EOF
$cache_out
EOF
fi
dns_cache_queries=$(uint_or_zero "$dns_cache_queries")
dns_cache_queries_a=$(uint_or_zero "$dns_cache_queries_a")
dns_cache_cached=$(uint_or_zero "$dns_cache_cached")
dns_cache_forwarded=$(uint_or_zero "$dns_cache_forwarded")
log_cache_size=$(uint_or_zero "$log_cache_size")

# cmdline 里的缓存参数（--opt=V 与 --opt V 两种写法；只认 dnsmasq 的长选项）。
cache_size_cmd=0
cache_size_seen=0
cache_ttl_cmd=0
cache_min_ttl_cmd=0
if [ -n "$cmd" ]; then
  set -f   # 只做空白切分；cmdline 里出现 * 等字符也不做路径展开
  set -- $cmd
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cache-size=*) cache_size_seen=1; cache_size_cmd=${1#*=} ;;
      --cache-size) if [ "$#" -ge 2 ]; then cache_size_seen=1; cache_size_cmd=$2; shift; fi ;;
      --max-cache-ttl=*) cache_ttl_cmd=${1#*=} ;;
      --max-cache-ttl) if [ "$#" -ge 2 ]; then cache_ttl_cmd=$2; shift; fi ;;
      --min-cache-ttl=*) cache_min_ttl_cmd=${1#*=} ;;
      --min-cache-ttl) if [ "$#" -ge 2 ]; then cache_min_ttl_cmd=$2; shift; fi ;;
    esac
    shift
  done
  set +f
fi
dns_cache_size=$(uint_or_zero "$cache_size_cmd")
if [ "$cache_size_seen" != 1 ] && [ "$log_cache_size" -gt 0 ] 2>/dev/null; then
  dns_cache_size=$log_cache_size
fi
dns_cache_ttl=$(uint_or_zero "$cache_ttl_cmd")
dns_cache_min_ttl=$(uint_or_zero "$cache_min_ttl_cmd")

cache_den=$((dns_cache_cached + dns_cache_forwarded))
if [ "$cache_den" -gt 0 ] 2>/dev/null; then
  dns_cache_hit_pct=$(( (dns_cache_cached * 200 + cache_den) / (cache_den * 2) ))
else
  dns_cache_hit_pct=0
fi

dns_watchdog_last=0
wd_last=$(file_trim "$DNS_NET_DIR/dns.watch_restart")
case "$wd_last" in
  ''|*[!0-9]*) ;;
  *) dns_watchdog_last=$wd_last ;;
esac

# ---------------------------------------------------------------- 告警 ----
thr=${DNS_RESTART_ALERT_PER_HOUR:-6}
case "$thr" in ''|*[!0-9]*) thr=6 ;; esac
[ "$thr" -ge 1 ] 2>/dev/null || thr=6

dns_alert=0
dns_alert_reason=""
if [ "$dns_restarts_unexpected_1h" -ge "$thr" ] 2>/dev/null; then
  dns_alert=1
  dns_alert_reason="unexpected_restarts_1h=$dns_restarts_unexpected_1h>=$thr"
elif [ "$dns_force_fb_left" -gt 0 ] 2>/dev/null; then
  dns_alert=1
  dns_alert_reason="force_fb=${dns_force_fb_left}s"
else
  case "$dns_tether" in
    running:*) dns_alert=1; dns_alert_reason="tether=running" ;;
  esac
fi

# ---------------------------------------------------------------- 输出 ----
rkv() { printf '%s=%s\n' "$1" "${2-}"; }

rkv dns_pid "$dns_pid"
rkv dns_uptime "$dns_uptime"
rkv dns_engine "$dns_engine"
rkv dns_engine_path "$dns_engine_path"
rkv dns_upstream "$dns_upstream"
rkv dns_fallback "$dns_fallback"
rkv dns_strict_order "$dns_strict_order"
rkv dns_user_mode "$dns_user_mode"
rkv dns_probe "$dns_probe"
rkv dns_fail_open "$dns_fail_open"
rkv dns_failover "$dns_failover"
rkv dns_restarts_today "$dns_restarts_today"
rkv dns_restarts_1h "$dns_restarts_1h"
rkv dns_restarts_unexpected_1h "$dns_restarts_unexpected_1h"
rkv dns_restarts_switch_1h "$dns_restarts_switch_1h"
rkv dns_last_restart_ts "$dns_last_restart_ts"
rkv dns_last_restart_reason "$dns_last_restart_reason"
rkv dns_force_fb_left "$dns_force_fb_left"
rkv dns_tether "$dns_tether"
rkv dns_log_bytes "$dns_log_bytes"
rkv dns_alert "$dns_alert"
rkv dns_alert_reason "$dns_alert_reason"
rkv dns_watchdog_last "$dns_watchdog_last"
rkv dns_cache_queries "$dns_cache_queries"
rkv dns_cache_queries_a "$dns_cache_queries_a"
rkv dns_cache_cached "$dns_cache_cached"
rkv dns_cache_forwarded "$dns_cache_forwarded"
rkv dns_cache_hit_pct "$dns_cache_hit_pct"
rkv dns_cache_size "$dns_cache_size"
rkv dns_cache_ttl "$dns_cache_ttl"
rkv dns_cache_min_ttl "$dns_cache_min_ttl"
exit 0
