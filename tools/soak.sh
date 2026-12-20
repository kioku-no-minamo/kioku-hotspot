#!/system/bin/sh
# tools/soak.sh —— 24h 长稳 / 功耗基线采样（只读，轻量；默认 60s 一行 TSV）
#
# 背景（docs/36）：tether 停掉、dnsmasq 2.93、stabilityd 1s 循环 + 4Hz 看门狗、S-hang 检测上线后，
# 需要确认没有新的慢性开销。本脚本只读取 /proc 与状态文件，每 interval 秒追加一行到
#   /data/local/tmp/ah_soak/soak-YYYYMMDD.tsv
# 字段含：load、内存/swap、dnsmasq/stabilityd CPU ticks+RSS+fd、supervisor/tunshare 状态与
# restart 计数、今日 dns_proxy_start 重启数、dns.log 字节、dns.tsv 行数、Recv-Q、vpn/fail_open/
# dns_probe/tether；report 汇总平均/峰值 CPU%、RSS/fd、重启与日志增长。
#
# 用法：
#   sh tools/soak.sh start [interval]   # 后台启动（默认 60s）；setsid；pid -> /data/local/tmp/ah_soak.pid
#   sh tools/soak.sh stop
#   sh tools/soak.sh status
#   sh tools/soak.sh sample             # 打印一行 TSV（不写文件）
#   sh tools/soak.sh run [interval]     # 前台循环（start 用）
#   sh tools/soak.sh report [FILE]      # 汇总（默认最新 soak-*.tsv）
#
# 环境覆盖（测试）：AH_STATE_DIR、AH_NET_DIR、SOAK_DIR、SOAK_PIDFILE、SOAK_LOG
set -u

MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || MODDIR=/data/adb/modules/auto_hotspot
STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
NET_DIR=${AH_NET_DIR:-/data/local/tmp/ah_net}
SOAK_DIR=${SOAK_DIR:-/data/local/tmp/ah_soak}
SOAK_PIDFILE=${SOAK_PIDFILE:-/data/local/tmp/ah_soak.pid}
SOAK_LOG=${SOAK_LOG:-/data/local/tmp/auto_hotspot.log}
SUP_STATE=/data/local/tmp/ah_supervisor/state
PROC=${SOAK_PROC:-/proc}

log() { echo "[$(date '+%m-%d %H:%M:%S')] [soak] $*" >> "$SOAK_LOG" 2>/dev/null; }

# /proc/<pid>/stat → "state utime stime start_ticks rss_pages"；pid 无效输出空。
pid_stat() {
  local p="$1" rest
  [ -n "$p" ] && [ -r "$PROC/$p/stat" ] || return 1
  read -r rest 2>/dev/null < "$PROC/$p/stat" || return 1
  rest=${rest##*") "}
  # shellcheck disable=SC2086
  set -- $rest
  [ $# -ge 22 ] || return 1
  # mksh/ksh 把 $12 解析成 ${1}2；必须用 ${12} 形式（设备实测踩过）。
  printf '%s %s %s %s %s\n' "$1" "${12}" "${13}" "${20}" "${22}"
}

pid_fds() {
  local p="$1" n
  [ -n "$p" ] && [ -d "$PROC/$p/fd" ] || { printf '0'; return; }
  n=$(ls "$PROC/$p/fd" 2>/dev/null | wc -l | tr -d ' ')
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

read_kv() { # file key
  sed -n "s/^\"$2\":\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$1" 2>/dev/null | head -1
}

json_str() { # file key  (net.json/dns.json 的 "key":"value" / "key":123)
  sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p" "$1" 2>/dev/null | head -1
}

uptime_s() {
  local u _
  read -r u _ 2>/dev/null < "$PROC/uptime" || u=0
  printf '%s' "${u%%.*}"
}

sample_line() {
  local now up load1 memavail memfree swapused procs dns_pid dns_sup dns_st dns_start dns_cpu dns_rss dns_fd
  local sd_pid sd_st sd_cpu sd_rss sup_pid tun_pid tun_restarts restarts_today dnslog tsv recvq vpn fo dp tet nowdate
  now=$(date +%s); up=$(uptime_s)
  read -r load1 _ 2>/dev/null < "$PROC/loadavg" || load1=0
  memavail=$(awk '/^MemAvailable:/{print $2}' "$PROC/meminfo" 2>/dev/null); : "${memavail:=0}"
  memfree=$(awk '/^MemFree:/{print $2}' "$PROC/meminfo" 2>/dev/null); : "${memfree:=0}"
  swapused=$(awk '/^SwapTotal:|^SwapFree:/{a[NR]=$2; s+=$2} END{if (s>0) print a[1]-a[2]; else print 0}' "$PROC/meminfo" 2>/dev/null); : "${swapused:=0}"
  procs=$(ls -d "$PROC"/[0-9]* 2>/dev/null | wc -l | tr -d ' ')
  dns_pid=$(cat "$NET_DIR/dns.pid" 2>/dev/null); case "$dns_pid" in ''|*[!0-9]*) dns_pid=0 ;; esac
  if [ "$dns_pid" != 0 ] && dns_sup=$(pid_stat "$dns_pid"); then
    set -- $dns_sup; dns_st=$1; dns_cpu=$(( $2 + $3 )); dns_start=$4; dns_rss=$(( ${5:-0} * 4 ))
  else dns_pid=0; dns_st="-"; dns_cpu=0; dns_start=0; dns_rss=0; fi
  dns_age=0
  [ "$dns_pid" != 0 ] && dns_age=$(( up - dns_start / 100 ))
  dns_fd=$(pid_fds "$dns_pid")
  sd_pid=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null); case "$sd_pid" in ''|*[!0-9]*) sd_pid=0 ;; esac
  if [ "$sd_pid" != 0 ] && sd_st=$(pid_stat "$sd_pid"); then
    set -- $sd_st; sd_cpu=$(( $2 + $3 )); sd_rss=$(( ${5:-0} * 4 ))
  else sd_pid=0; sd_cpu=0; sd_rss=0; fi
  sup_pid=$(cat /data/local/tmp/ah_supervisor.pid 2>/dev/null); case "$sup_pid" in ''|*[!0-9]*) sup_pid=0 ;; esac
  tun_pid=$(cat /data/local/tmp/tunshare.pid 2>/dev/null); case "$tun_pid" in ''|*[!0-9]*) tun_pid=0 ;; esac
  tun_restarts=$(sed -n 's/^slot tunshare .*restarts=\([0-9]*\).*/\1/p' "$SUP_STATE" 2>/dev/null | head -1); : "${tun_restarts:=0}"
  nowdate=$(date +%Y-%m-%d)
  restarts_today=$(grep -c '"event":"dns_proxy_start"' "$STATE_DIR/events-$nowdate.jsonl" 2>/dev/null); : "${restarts_today:=0}"
  dnslog=0; [ -f "$NET_DIR/dns.log" ] && dnslog=$(wc -c < "$NET_DIR/dns.log" 2>/dev/null | tr -d ' ')
  tsv=0; [ -f "$NET_DIR/dns.tsv" ] && tsv=$(wc -l < "$NET_DIR/dns.tsv" 2>/dev/null | tr -d ' ')
  recvq=$(ss -lun 2>/dev/null | awk '/192\.168\.1\.1:5353/ { print $2; exit }'); : "${recvq:=0}"
  vpn=$(json_str "$STATE_DIR/net.json" vpn); [ -n "$vpn" ] || vpn=$(json_str "$STATE_DIR/vpn.json" state)
  fo=$(json_str "$STATE_DIR/net.json" fail_open)
  dp=$(json_str "$STATE_DIR/net.json" dns_probe)
  if pgrep -f -- '--user dns_tether' >/dev/null 2>&1 || pgrep -f -- '--listen-mark ' >/dev/null 2>&1; then tet=running; else tet=stopped; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$now" "$up" "$load1" "$memavail" "$memfree" "$swapused" "$procs" \
    "$dns_pid" "$dns_age" "$dns_cpu" "$dns_rss" "$dns_fd" \
    "$sd_cpu" "$sd_rss" "$sup_pid" "$tun_pid" "$tun_restarts" "$restarts_today" "$dnslog" "$tsv" "$recvq" \
    "${vpn:-unknown}" "${fo:-0}" "${dp:-unknown}" "$tet"
}

HEADER='ts uptime_s load1 mem_avail_kb mem_free_kb swap_used_kb procs dns_pid dns_uptime_s dns_cpu_ticks dns_rss_kb dns_fds stabilityd_cpu_ticks stabilityd_rss_kb sup_pid tunshare_pid tunshare_restarts dns_restarts_today dns_log_bytes dns_tsv_lines dns_recvq vpn fail_open dns_probe tether'

out_file() {
  local d="$SOAK_DIR"
  mkdir -p "$d" 2>/dev/null
  printf '%s/soak-%s.tsv\n' "$d" "$(date +%Y-%m-%d)"
}

report() {
  local f="${1:-}" hz=100
  if [ -z "$f" ]; then f=$(ls -1 "$SOAK_DIR"/soak-*.tsv 2>/dev/null | sort | tail -1); fi
  [ -n "$f" ] && [ -f "$f" ] || { echo "soak report: no TSV (run 'sh tools/soak.sh start')" >&2; return 1; }
  awk -F'\t' -v hz="$hz" '
    NR==1 { next }
    {
      n++
      if (n==1) { ts0=$1; up0=$2; s_cpu0=$13; rt0=$18; log0=$19; tsv0=$20; tun0=$17; fd0=$12; rss0=$11; s_rss0=$14 }
      ts1=$1; up1=$2; s_cpu1=$13; rt1=$18; log1=$19; tsv1=$20; tun1=$17
      if ($8+0 > 0) dn++
      # 1.88：CPU 平均按“同一进程的相邻样本区间”累加——进程重启（pid/uptime 变化或 ticks 回退）的区间跳过，
      # 否则长跑后首尾是不同进程（或 last tick 更小）会得到负值/虚假均值（1.87 的 38h 报告 dns_cpu=-0.00）。
      if (n>1) {
        dt=$2-p_up
        if (dt>0) {
          if ($8+0>0 && $8+0==p_dpid && $9+0>=p_dup && $10+0>=p_dcpu) { dtk+=$10-p_dcpu; dsec+=dt; dint++ }
          if ($13+0>=p_scpu) { stk+=$13-p_scpu; ssec+=dt; sint++ }
        }
      }
      p_up=$2; p_dpid=$8+0; p_dup=$9+0; p_dcpu=$10+0; p_scpu=$13+0
      if ($9+0 > max_dns_age) max_dns_age=$9+0
      if ($12+0 > max_fd) max_fd=$12+0
      if ($11+0 > max_rss) max_rss=$11+0
      if ($14+0 > max_srss) max_srss=$14+0
      if ($11+0 < min_rss || min_rss==0) min_rss=$11+0
      if ($21+0 > max_q) max_q=$21+0
      if ($3+0 > max_load) max_load=$3+0
      if ($19+0 > max_log) max_log=$19+0
      if ($4+0 < min_mem || min_mem==0) min_mem=$4+0
      if ($8+0 == 0) dns_down++
      if ($25 != "stopped") tet_seen=1
    }
    END {
      if (!n) { print "soak report: no samples"; exit 1 }
      span=ts1-ts0
      rt_delta=rt1-rt0; rt_reset=0
      if (rt_delta < 0) { rt_delta=0; rt_reset=1 }
      dpct=(dsec>0) ? dtk/(hz*dsec)*100 : 0
      spct=(ssec>0) ? stk/(hz*ssec)*100 : 0
      printf "samples=%d span_s=%d\n", n, span
      printf "dns_cpu_avg_pct=%.2f (over %ds, %d intervals) stabilityd_cpu_avg_pct=%.2f (over %ds, %d intervals) up_samples=%d\n", dpct, dsec, dint, spct, ssec, sint, dn+0
      printf "dns_rss_kb_first=%d dns_rss_kb_max=%d stabilityd_rss_kb_max=%d\n", rss0, max_rss, max_srss
      printf "dns_fds_first=%d dns_fds_max=%d min_memavail_kb=%d max_load1=%.2f max_recvq=%d\n", fd0, max_fd, min_mem, max_load, max_q
      printf "dns_restarts_delta=%d tunshare_restarts_delta=%d dns_log_bytes_first=%d last=%d max=%d dns_tsv_delta=%d dns_restarts_today_first=%d last=%d reset=%d\n", rt_delta, tun1-tun0, log0, log1, max_log, tsv1-tsv0, rt0, rt1, rt_reset
      printf "dns_down_samples=%d tether_ever_running=%s max_dns_uptime_s=%d\n", dns_down+0, (tet_seen?"yes":"no"), max_dns_age
    }' "$f"
}

run_loop() {
  local iv="${1:-60}" f
  case "$iv" in ''|*[!0-9]*|0) iv=60 ;; esac
  mkdir -p "$SOAK_DIR" 2>/dev/null
  f=$(out_file)
  [ -s "$f" ] || printf '%s\n' "$(printf '%s' "$HEADER" | tr ' ' '\t')" > "$f"
  printf '%s\n' "$$" > "$SOAK_PIDFILE.$$" && mv -f "$SOAK_PIDFILE.$$" "$SOAK_PIDFILE"
  trap 'rm -f "$SOAK_PIDFILE"; exit 0' TERM INT
  log "started interval=${iv}s file=$f"
  while :; do
    # 1.98：跨午夜按当天重选文件（旧版只在启动时选一次 → 次日仍写前一天 soak-*.tsv）。
    # 新一天首次样本自动建新文件（首行 HEADER）；旧文件保留不动；不重启进程、不丢样本。
    _nf=$(out_file)
    if [ "$_nf" != "$f" ]; then
      f=$_nf
      [ -s "$f" ] || printf '%s\n' "$(printf '%s' "$HEADER" | tr ' ' '\t')" > "$f"
      log "rollover file=$f (date changed)"
    fi
    sample_line >> "$f"
    sleep "$iv" 2>/dev/null || sleep 1
  done
}

start_bg() {
  local iv="${1:-60}" old
  old=$(cat "$SOAK_PIDFILE" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *soak.sh*) true;; *) false;; esac; then
    echo "soak already running pid=$old"; return 0
  fi
  rm -f "$SOAK_PIDFILE"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  else
    sh "$0" run "$iv" >/dev/null 2>&1 < /dev/null &
  fi
  local i=0
  while [ "$i" -lt 30 ]; do
    old=$(cat "$SOAK_PIDFILE" 2>/dev/null)
    [ -n "$old" ] && [ -d "/proc/$old" ] && { echo "soak started pid=$old interval=${iv}s"; return 0; }
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  echo "soak failed to start (see $SOAK_LOG)" >&2; return 1
}

stop_bg() {
  local old
  old=$(cat "$SOAK_PIDFILE" 2>/dev/null)
  case "$old" in ''|*[!0-9]*) echo "soak not running"; return 0 ;; esac
  if [ -d "/proc/$old" ] && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *soak.sh*) true;; *) false;; esac; then
    kill -TERM "$old" 2>/dev/null; sleep 0.3 2>/dev/null || :
    [ -d "/proc/$old" ] && kill -KILL "$old" 2>/dev/null
    echo "soak stopped pid=$old"
  else
    echo "soak not running (stale pidfile)"
  fi
  rm -f "$SOAK_PIDFILE"
}

case "${1:-sample}" in
  sample) sample_line ;;
  run) shift; run_loop "${1:-60}" ;;
  start) shift; start_bg "${1:-60}" ;;
  stop) stop_bg ;;
  status)
    old=$(cat "$SOAK_PIDFILE" 2>/dev/null)
    if [ -n "$old" ] && [ -d "/proc/$old" ]; then echo "running pid=$old"; else echo "not running"; fi
    f=$(ls -1 "$SOAK_DIR"/soak-*.tsv 2>/dev/null | sort | tail -1)
    [ -n "$f" ] && { echo "file=$f"; echo "samples=$(($(wc -l < "$f" | tr -d ' ') - 1))"; echo "last=$(tail -1 "$f" | cut -f1)"; } ;;
  report) shift; report "${1:-}" ;;
  -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) echo "用法: soak.sh start [interval]|stop|status|sample|report [FILE]" >&2; exit 2 ;;
esac
