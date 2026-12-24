#!/system/bin/sh
# 一眼看状态：实例 / 电池 / 温度 / 热点 / DNS 可观测性 / 监督 / 最近日志
#
# 1.83：新增 == DNS / 看门狗 == 与 == 监督 == 两段（只读，复用 tools/dns-report.sh
# 与 /data/local/tmp/ah_supervisor/state）。原有段落/用法不变。
# 1.94：DNS 段末尾追加一行 dnsmasq 缓存/TTL（命中率/查询/cache size/ttl），只读；
# 旧 dns-report 没有 dns_cache_* 键时整行不输出 → 旧输出不变。
# 离线测试 env 覆盖（设备上不要设置）：
#   AH_STATE_DIR DNS_NET_DIR DNS_REPORT_NOW DNS_REPORT_TETHER DNS_REPORT_PROC
#   STATUS_PROC（/proc） STATUS_PIDF STATUS_LOG AH_SUP_DIR AH_SUP_PIDFILE
STATUS_SELF=$(cd "${0%/*}" 2>/dev/null && pwd)
MODDIR=${MODDIR:-$(cd "$STATUS_SELF/.." 2>/dev/null && pwd)}
[ -n "$MODDIR" ] || MODDIR=.
STATUS_PROC=${STATUS_PROC:-/proc}
PIDF=${STATUS_PIDF:-/data/local/tmp/auto_hotspot.pid}
STATUS_LOG=${STATUS_LOG:-/data/local/tmp/auto_hotspot.log}
AH_STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
DNS_NET_DIR=${DNS_NET_DIR:-/data/local/tmp/ah_net}
AH_SUP_DIR=${AH_SUP_DIR:-/data/local/tmp/ah_supervisor}
AH_SUP_PIDFILE=${AH_SUP_PIDFILE:-/data/local/tmp/ah_supervisor.pid}
export AH_STATE_DIR DNS_NET_DIR

echo "== 实例 =="
PID=$(cat "$PIDF" 2>/dev/null)
if [ -n "$PID" ] && [ -d "$STATUS_PROC/$PID" ] \
   && case "$(tr '\0' ' ' < "$STATUS_PROC/$PID/cmdline" 2>/dev/null)" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac; then
  echo "运行中，PID $PID"
else
  echo "未运行"
fi
echo "== 电池 =="
echo "  $(cat /sys/class/power_supply/battery/status 2>/dev/null) / $(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%"
echo "== 热点 =="
ip link 2>/dev/null | grep -oE "^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):.*state [A-Z]+" || echo "  无 AP 接口"
[ -f /data/local/tmp/auto_hotspot.owned ] && echo "  （热点由模块开启）" || echo "  （无模块所有权标记）"
echo "== VPN 共享 =="
sh "$MODDIR/vpnshare.sh" status 2>/dev/null | sed -n '1p'
echo "== DNS / 看门狗 =="
DNS_RPT=""
[ -f "$MODDIR/tools/dns-report.sh" ] && DNS_RPT=$(sh "$MODDIR/tools/dns-report.sh" 2>/dev/null)
dr() { # <key>：从 dns-report KV 取第一个匹配值（纯 shell，避免 20+ 次 fork）
  local k="$1" line
  while IFS= read -r line; do
    case "$line" in
      "$k="*) printf '%s' "${line#"$k="}"; return 0 ;;
    esac
  done <<EOF
$DNS_RPT
EOF
  return 0
}
if [ -z "$DNS_RPT" ]; then
  echo "  （无 dns-report.sh 输出）"
else
  d_pid=$(dr dns_pid); d_uptime=$(dr dns_uptime)
  d_engine=$(dr dns_engine); d_path=$(dr dns_engine_path)
  d_up=$(dr dns_upstream); d_fb=$(dr dns_fallback)
  d_strict=$(dr dns_strict_order); d_user=$(dr dns_user_mode)
  d_probe=$(dr dns_probe); d_fo=$(dr dns_fail_open); d_failover=$(dr dns_failover)
  d_today=$(dr dns_restarts_today); d_1h=$(dr dns_restarts_1h)
  d_u1=$(dr dns_restarts_unexpected_1h); d_s1=$(dr dns_restarts_switch_1h)
  d_last_ts=$(dr dns_last_restart_ts); d_reason=$(dr dns_last_restart_reason)
  d_ff=$(dr dns_force_fb_left); d_tether=$(dr dns_tether)
  d_log=$(dr dns_log_bytes); d_alert=$(dr dns_alert); d_alert_reason=$(dr dns_alert_reason)
  d_wd=$(dr dns_watchdog_last)
  d_chit=$(dr dns_cache_hit_pct); d_cq=$(dr dns_cache_queries); d_cqa=$(dr dns_cache_queries_a)
  d_cc=$(dr dns_cache_cached); d_cf=$(dr dns_cache_forwarded); d_csize=$(dr dns_cache_size)
  d_cttl=$(dr dns_cache_ttl); d_cminttl=$(dr dns_cache_min_ttl)
  echo "  引擎: ${d_engine:-unknown}  ${d_path:-}"
  echo "  PID: ${d_pid:-0}  运行: ${d_uptime:-0}s  主上游: ${d_up:--}  备上游: ${d_fb:--}"
  echo "  strict_order=${d_strict:-0}  user_mode=${d_user:-unknown}  探针: ${d_probe:-unknown}  fail_open=${d_fo:-0}  failover=${d_failover:-0}"
  echo "  重启: 今日 ${d_today:-0} 次 / 近 1 小时 ${d_1h:-0} 次 (意外失败 ${d_u1:-0} / 正常上游切换 ${d_s1:-0})"
  if [ "${d_last_ts:-0}" != 0 ] || [ -n "${d_reason:-}" ]; then
    echo "  最近重启: ts=${d_last_ts:-0} 原因=${d_reason:-}"
  else
    echo "  最近重启: 无"
  fi
  echo "  force_fb 剩余: ${d_ff:-0}s  tether: ${d_tether:-unknown}  日志: ${d_log:-0} B  看门狗最近触发: ${d_wd:-0}"
  if [ "${d_alert:-0}" = "1" ]; then
    echo "  告警: ${d_alert_reason:-unknown} (alert=1)"
  else
    echo "  告警: 无 (alert=0)"
  fi
  # 1.94：dnsmasq 缓存/TTL（dns-report 1.92 的 8 个 dns_cache_* 键，只读追加）。
  # 旧 dns-report 没有 dns_cache_hit_pct → 整行不打印（旧输出不变）。
  # size=0 → 未知（显示 -）；ttl/min_ttl=0 → 未限制（配置上下限，不是实测 TTL）。
  if [ -n "$d_chit" ]; then
    case "$d_csize" in ''|0) c_size='-' ;; *) c_size="$d_csize" ;; esac
    case "$d_cttl" in 0) c_ttl='未限制' ;; '') c_ttl='-' ;; *) c_ttl="${d_cttl}s" ;; esac
    case "$d_cminttl" in 0) c_minttl='未限制' ;; '') c_minttl='-' ;; *) c_minttl="${d_cminttl}s" ;; esac
    echo "  缓存: 命中率 ${d_chit}% (cached=${d_cc:-0} / forwarded=${d_cf:-0})  查询 ${d_cq:-0} (A ${d_cqa:-0})  size=${c_size}  TTL 上限=${c_ttl} 下限=${c_minttl}"
  fi
fi
echo "== 监督 =="
SUP_STATE="$AH_SUP_DIR/state"
SUP_PID=$(cat "$AH_SUP_PIDFILE" 2>/dev/null | tr -d ' \r\n\t')
case "$SUP_PID" in ''|*[!0-9]*) SUP_PID=0 ;; esac
SUP_ALIVE=0
if [ "$SUP_PID" != 0 ] && [ -d "$STATUS_PROC/$SUP_PID" ]; then
  case "$(tr '\0' ' ' < "$STATUS_PROC/$SUP_PID/cmdline" 2>/dev/null)" in
    *supervisor.sh*) SUP_ALIVE=1 ;;
  esac
fi
echo "  supervisor: pid=$SUP_PID alive=$SUP_ALIVE"
tline=""
[ -f "$SUP_STATE" ] && tline=$(awk '$1 == "slot" && $2 == "tunshare" { print; exit }' "$SUP_STATE" 2>/dev/null)
t_pid=0; t_restarts=0; t_rc=0; t_enabled=0
if [ -n "$tline" ]; then
  set -- $tline
  shift 2
  for kv in "$@"; do
    case "$kv" in
      pid=*) t_pid=${kv#pid=} ;;
      restarts=*) t_restarts=${kv#restarts=} ;;
      rc=*) t_rc=${kv#rc=} ;;
      enabled=*) t_enabled=${kv#enabled=} ;;
    esac
  done
fi
case "$t_pid" in ''|*[!0-9]*) t_pid=0 ;; esac
case "$t_restarts" in ''|*[!0-9]*) t_restarts=0 ;; esac
case "$t_rc" in ''|*[!0-9-]*) t_rc=0 ;; esac
case "$t_enabled" in ''|*[!0-9]*) t_enabled=0 ;; esac
t_alive=0
if [ "$t_pid" != 0 ] && [ -d "$STATUS_PROC/$t_pid" ]; then t_alive=1; fi
if [ -n "$tline" ]; then
  echo "  tunshare: pid=$t_pid alive=$t_alive restarts=$t_restarts rc=$t_rc enabled=$t_enabled"
else
  echo "  tunshare: pid=0 alive=0 restarts=0 (state 无 tunshare 记录)"
fi
echo "== 定位缓存 =="
cat /data/local/tmp/auto_hotspot.lastfix 2>/dev/null || echo "  无"
echo "== 最近日志 =="
tail -n 8 "$STATUS_LOG" 2>/dev/null || true
