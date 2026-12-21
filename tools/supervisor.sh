#!/system/bin/sh
# tools/supervisor.sh —— 模块唯一监督层（docs/drafts/runtime-analysis.md §B）
#
# 拥有并直接等待这些常驻子进程：daemon、tunshare、stabilityd、netwatch、
# connlog（CONN_LOG=1 时）、proxy_keepalive（PROXY_KEEPALIVE=1 时）、cpuwatch
# （CPU_WATCH=1 时）。叶子资源仍归各自 owner：sing-box 归 tunshare，5353 dnsmasq
# 归 netmon，5354 dnsmasq 归 stabilityd。这里只杀自己跟踪的直接子进程（以及
# 启动前记录过 starttime 的已确认后代），绝不按名字 kill。
#
# 单实例：内核 flock（toybox 只支持 `flock [-sxun] fd`，所以用子壳重定向 fd 9，
# 再 exec 自身进入内层；锁随进程死亡自动释放，不再用 pid 文件/mkdir 判定）。
# 子进程必须 9>&-，否则它会继承锁。
#
# CLI:
#   supervisor.sh run                 前台引擎（service.sh 用 exec 调用）
#   supervisor.sh start               后台 setsid 拉起 run，等 state/pid（≤10s）
#   supervisor.sh stop                停整个 supervisor（TERM→等 →KILL），并等子进程退出
#   supervisor.sh stop <name>         让本轮的某个槽位保持关闭（desired-off）
#   supervisor.sh restart [name...]   通过命令文件让引擎重启指定槽位（默认全部）
#   supervisor.sh restart --all       stop + start（新 supervisor 代码与所有子进程一起重载）
#   supervisor.sh status [--json]     运行中返回 0，否则 1
#
# 控制文件：
#   /data/local/tmp/ah_supervisor.lock         flock 锁（不删除）
#   /data/local/tmp/ah_supervisor.pid          运行中的 inner supervisor PID（只用于显示/停止）
#   /data/local/tmp/ah_supervisor/state        原子文本快照（slot <name> pid= start_ticks= ...）
#   /data/local/tmp/ah_supervisor/cmd          原子单行命令文件：restart <name>|restart all|stop <name>
#
# 环境覆盖（离线测试用；设备上不要设置）：
#   AH_SUP_DIR / AH_SUP_LOCK / AH_SUP_PIDFILE / AH_SUP_LOG

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin
# 仅离线测试：显式追加宿主 PATH（设备上不要设置；默认绝不继承调用者的 PATH）
[ -n "${AH_SUP_TEST_PATH:-}" ] && PATH="$PATH:$AH_SUP_TEST_PATH"
export PATH
umask 022
LC_ALL=C
export LC_ALL

case "$0" in
  */*) MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) ;;
  *)   MODDIR=$(cd .. 2>/dev/null && pwd) ;;
esac
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/auto_hotspot
SELF="$MODDIR/tools/supervisor.sh"
[ -f "$SELF" ] || SELF="$0"

SUP_DIR=${AH_SUP_DIR:-/data/local/tmp/ah_supervisor}
LOCK=${AH_SUP_LOCK:-/data/local/tmp/ah_supervisor.lock}
PIDFILE=${AH_SUP_PIDFILE:-/data/local/tmp/ah_supervisor.pid}
STATE="$SUP_DIR/state"
CMD="$SUP_DIR/cmd"
LOG=${AH_SUP_LOG:-/data/local/tmp/auto_hotspot.log}
TUNSHARE_PIDF=${TUNSHARE_PIDF:-/data/local/tmp/tunshare.pid}

SLOTS="daemon tunshare stabilityd netwatch connlog proxy_keepalive cpuwatch"
START_ORDER="tunshare stabilityd netwatch daemon connlog proxy_keepalive cpuwatch"
STOP_ORDER="daemon stabilityd tunshare netwatch connlog proxy_keepalive cpuwatch"
BOOT_GRACE=3
KILL_GRACE=1

log() { echo "[$(date '+%m-%d %H:%M:%S')] [supervisor] $*" >> "$LOG"; }

# ---------------- 基础 / /proc 读取（只用 read，不 fork） ----------------

uptime_sec() {
  local _u _r
  _u=""
  read -r _u _r 2>/dev/null < /proc/uptime
  _u=${_u%%.*}
  case "$_u" in ''|*[!0-9]*) _u=$(date +%s) ;; esac
  printf '%s' "$_u"
}

# 解析 /proc/<pid>/stat 第 3/4/22 字段到 P_STATE / P_PPID / P_START
proc_fields() {
  local _line _rest
  [ -n "$1" ] || return 1
  _line=""
  read -r _line 2>/dev/null < "/proc/$1/stat" || return 1
  _rest=${_line##*") "}
  [ "$_rest" != "$_line" ] || return 1
  set -- $_rest
  [ $# -ge 20 ] || return 1
  P_STATE=$1
  P_PPID=$2
  P_START=${20}
  return 0
}

# 进程活着（不是 Z/X）。PID 0 永远不算。
pid_live() {
  case "${1:-}" in ''|*[!0-9]*|0) return 1 ;; esac
  proc_fields "$1" || return 1
  case "$P_STATE" in Z|X|x) return 1 ;; esac
  return 0
}

# 同一个进程（starttime 一致）并且活着
same_live() {
  proc_fields "$1" 2>/dev/null || return 1
  [ "$P_START" = "$2" ] || return 1
  case "$P_STATE" in Z|X|x) return 1 ;; esac
  return 0
}

slot_get() { eval "printf '%s' \"\${S_${1}_${2}:-}\""; }

# 一次性扫描 /proc/*/stat 的 ppid 图，输出 root 的所有后代 "pid starttime"。
# 只在 stop/restart/启动清理时调用；不能放进每秒主循环。comm 里可能有括号/空格，
# 所以像内核/工具一样按最后一个 ") " 切字段。
descendants_of() {
  awk -v root="$1" '
    {
      s = $0
      p = index(s, "(")
      if (p <= 0) next
      pid = substr(s, 1, p - 1) + 0
      t = s
      sub(/^.*\) /, "", t)
      n = split(t, f, " ")
      if (n < 20) next
      state = f[1]
      if (state == "Z" || state == "X") next
      pp = f[2] + 0
      ppid[pid] = pp
      st[pid] = f[20]
      kids[pp] = kids[pp] " " pid
    }
    END {
      q[1] = root
      head = 1
      tail = 1
      while (head <= tail) {
        cur = q[head]
        head++
        n = split(kids[cur], k, " ")
        for (i = 1; i <= n; i++) {
          if (k[i] == "" || k[i] == root || seen[k[i]]) continue
          seen[k[i]] = 1
          print k[i], st[k[i]]
          q[++tail] = k[i]
        }
      }
    }
  ' /proc/[0-9]*/stat 2>/dev/null
}

# TERM 记录过的后代（只杀 starttime 仍一致的），等 ≤1s 后 KILL 剩下的。
cleanup_desc_file() {
  local _f="$1" _p _s _i _any
  [ -n "$_f" ] && [ -s "$_f" ] || { rm -f "$_f"; return 0; }
  while read -r _p _s; do
    [ -n "$_p" ] || continue
    same_live "$_p" "$_s" && kill -TERM "$_p" 2>/dev/null
  done < "$_f"
  _i=0
  while [ "$_i" -lt 5 ]; do
    _any=0
    while read -r _p _s; do
      [ -n "$_p" ] || continue
      if same_live "$_p" "$_s"; then _any=1; break; fi
    done < "$_f"
    [ "$_any" = 0 ] && break
    sleep 0.2 9>&-
    _i=$((_i + 1))
  done
  while read -r _p _s; do
    [ -n "$_p" ] || continue
    same_live "$_p" "$_s" && kill -KILL "$_p" 2>/dev/null
  done < "$_f"
  rm -f "$_f"
  return 0
}

# 配置读取（config.conf 在设备上由 WebUI 维护，可能不存在）
cfg_get() {
  local _v
  _v=$(sed -n "s/^[[:space:]]*$1=//p" "$MODDIR/config.conf" 2>/dev/null | tail -n 1 | tr -d ' \r')
  _v=${_v#\"}; _v=${_v%\"}; _v=${_v#\'}; _v=${_v%\'}
  [ -n "$_v" ] || _v=$2
  printf '%s' "$_v"
}

# ---------------- 槽位状态 ----------------

init_slots() {
  local s o
  for s in $SLOTS; do
    o=0
    case "$s" in connlog|proxy_keepalive|cpuwatch) o=1 ;; esac
    eval "S_${s}_pid=0; S_${s}_st=0; S_${s}_since=0; S_${s}_restarts=0; S_${s}_rc=0; S_${s}_next=0; S_${s}_enabled=0; S_${s}_fail=0; S_${s}_lastlog=0; S_${s}_hold=0; S_${s}_opt=$o"
  done
  DIRTY=0
}

write_state() {
  local _tmp _s _p _st _since _restarts _rc _next _enabled
  mkdir -p "$SUP_DIR" 2>/dev/null
  _tmp="$STATE.$$"
  {
    printf 'supervisor=%s since=%s hz=%s\n' "$$" "${SUP_STARTED:-0}" "${HZ_SUP:-100}"
    for _s in $SLOTS; do
      eval "_p=\${S_${_s}_pid}; _st=\${S_${_s}_st}; _since=\${S_${_s}_since}; _restarts=\${S_${_s}_restarts}; _rc=\${S_${_s}_rc}; _next=\${S_${_s}_next}; _enabled=\${S_${_s}_enabled}"
      printf 'slot %s pid=%s start_ticks=%s since=%s restarts=%s rc=%s next_try=%s enabled=%s\n' \
        "$_s" "${_p:-0}" "${_st:-0}" "${_since:-0}" "${_restarts:-0}" "${_rc:-0}" "${_next:-0}" "${_enabled:-0}"
    done
  } > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$STATE" 2>/dev/null
  DIRTY=0
  return 0
}

# 1.82：tunshare 单实例守卫遇到已有进程时 exit 0（旧 supervisor 留下的孤儿、boot 竞态等）。
# 以前 supervisor 把 rc=0 当失败 → 每 60s 拉起→exit 0→再拉起（实测 restarts=120 的日志噪音）。
# 现在从 tunshare.pid 采用真实进程作为槽位进程（cmdline + /proc 存活/starttime 校验），不重启、
# 不计失败；之后 stop/restart/status 都按该 pid 工作，它一旦退出 check_slots 照常重启。
adopt_tunshare() {
  local _p _st _cl
  _p=$(cat "$TUNSHARE_PIDF" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*|0) return 1 ;; esac
  [ "$_p" = "$$" ] && return 1
  proc_fields "$_p" || return 1
  case "$P_STATE" in Z|X|x) return 1 ;; esac
  _st=$P_START
  _cl=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
  case "$_cl" in
    *"$MODDIR/tunshare.sh"*|*"auto_hotspot/tunshare.sh"*) ;;
    *) return 1 ;;
  esac
  S_tunshare_pid=$_p
  S_tunshare_st=$_st
  S_tunshare_since=$(uptime_sec)
  S_tunshare_enabled=1
  S_tunshare_fail=0
  S_tunshare_next=0
  return 0
}

start_slot() {
  local s="$1" _cmd="" _arg="" _pid _st
  if [ "$s" = "tunshare" ] && adopt_tunshare; then
    log "slot tunshare adopted existing pid=$S_tunshare_pid (single-instance guard; no duplicate launch)"
    DIRTY=1
    return 0
  fi
  case "$s" in
    daemon)          _cmd="$MODDIR/daemon.sh" ;;
    tunshare)        _cmd="$MODDIR/tunshare.sh" ;;
    stabilityd)      _cmd="$MODDIR/tools/stabilityd.sh" ;;
    netwatch)        _cmd="$MODDIR/tools/netwatch.sh" ;;
    connlog)         _cmd="$MODDIR/tools/connlog.sh"; _arg=start ;;
    proxy_keepalive) _cmd="$MODDIR/tools/proxy_keepalive.sh" ;;
    cpuwatch)        _cmd="$MODDIR/tools/cpuwatch.sh"; _arg=run ;;
    *) return 1 ;;
  esac
  NOW=$(uptime_sec)
  if [ ! -f "$_cmd" ]; then
    log "slot $s missing script $_cmd"
    eval "S_${s}_next=$((NOW + 60))"
    return 1
  fi
  if [ -n "$_arg" ]; then
    ( cd "$MODDIR" || exit 1; exec sh "$_cmd" "$_arg" ) </dev/null >>"$LOG" 2>&1 9>&- &
  else
    ( cd "$MODDIR" || exit 1; exec sh "$_cmd" ) </dev/null >>"$LOG" 2>&1 9>&- &
  fi
  _pid=$!
  _st=0
  if proc_fields "$_pid"; then _st=$P_START; fi
  eval "S_${s}_pid=$_pid; S_${s}_st=${_st:-0}; S_${s}_since=$NOW; S_${s}_next=0"
  log "slot $s started pid=$_pid"
  DIRTY=1
  return 0
}

# 主动停止一个槽位：先记录后代，再 TERM→最多 3s→KILL，wait 回收，最后清理后代。
# 不算失败（restart/disable/stop 的预期退出）。
stop_slot() {
  local s="$1" _pid _st _rc _i _df
  eval "_pid=\${S_${s}_pid}"
  case "${_pid:-}" in ''|*[!0-9]*|0) eval "S_${s}_pid=0; S_${s}_st=0"; return 0 ;; esac
  _df="$SUP_DIR/desc.$$.tmp"
  : > "$_df" 2>/dev/null
  descendants_of "$_pid" >> "$_df" 2>/dev/null
  kill -TERM "$_pid" 2>/dev/null
  _i=0
  while [ "$_i" -lt 15 ]; do
    pid_live "$_pid" || break
    sleep 0.2 9>&-
    _i=$((_i + 1))
  done
  if pid_live "$_pid"; then
    log "slot $s (pid $_pid) ignored TERM for 3s; sending KILL"
    kill -KILL "$_pid" 2>/dev/null
    _i=0
    while [ "$_i" -lt 10 ]; do
      pid_live "$_pid" || break
      sleep 0.1 9>&-
      _i=$((_i + 1))
    done
  fi
  wait "$_pid" 2>/dev/null
  _rc=$?
  # 1.82：采用的 tunshare 不是本 shell 的直接子进程，wait 会返回 127（not a child）；
  # 这是预期停止，不是退出码 127，归零避免 status 显示误导。
  [ "$_rc" = 127 ] && _rc=0
  cleanup_desc_file "$_df"
  rm -f "$_df"
  eval "S_${s}_pid=0; S_${s}_st=0; S_${s}_rc=$_rc"
  DIRTY=1
  return 0
}

restart_slot() {
  local s="$1" _pid _r _en
  eval "_pid=\${S_${s}_pid}"
  if pid_live "$_pid"; then
    stop_slot "$s"
    eval "_r=\${S_${s}_restarts}"; _r=$((_r + 1)); eval "S_${s}_restarts=$_r"
  elif [ "${_pid:-0}" != 0 ]; then
    # 已经是僵尸/消失但还没被主循环收掉：先 wait，避免留下重复 pid。
    wait "$_pid" 2>/dev/null
    eval "S_${s}_pid=0; S_${s}_st=0"
  fi
  eval "S_${s}_fail=0; S_${s}_next=0"
  NOW=$(uptime_sec)
  eval "_en=\${S_${s}_enabled}"
  [ "$_en" = 1 ] && start_slot "$s"
  write_state
  return 0
}

# 非预期退出：可选槽位 rc=0 当作主动关闭；其余按 1,2,4..60s 退避；
# 跑满 60s 的实例退出时重置连续失败计数；持久失败每分钟最多一行日志。
handle_exit() {
  local s="$1" rc="$2" _opt _old _since _en _hold _fail _d _i _last _r
  eval "_opt=\${S_${s}_opt}; _old=\${S_${s}_fail}; _since=\${S_${s}_since}; _en=\${S_${s}_enabled}; _hold=\${S_${s}_hold}"
  eval "S_${s}_pid=0; S_${s}_st=0; S_${s}_rc=$rc"
  DIRTY=1
  [ "$_en" = 1 ] || return 0
  [ "$_hold" = 1 ] && return 0
  if [ "$s" = "tunshare" ] && adopt_tunshare; then
    log "slot tunshare adopted existing pid=$S_tunshare_pid (launch exited rc=$rc; no restart)"
    return 0
  fi
  eval "_r=\${S_${s}_restarts}"; _r=$((_r + 1)); eval "S_${s}_restarts=$_r"
  if [ "$_opt" = 1 ] && [ "$rc" = 0 ]; then
    eval "S_${s}_fail=0; S_${s}_next=$((NOW + 5))"
    log "slot $s exited cleanly rc=0 (optional slot; waiting for config/next try)"
    return 0
  fi
  if [ $((NOW - _since)) -ge 60 ]; then _old=0; fi
  _fail=$((_old + 1))
  _d=1
  _i=1
  while [ "$_i" -lt "$_fail" ] && [ "$_d" -lt 60 ]; do _d=$((_d * 2)); _i=$((_i + 1)); done
  [ "$_d" -gt 60 ] && _d=60
  eval "S_${s}_fail=$_fail; S_${s}_next=$((NOW + _d))"
  eval "_last=\${S_${s}_lastlog}"
  case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
  if [ "$_fail" -eq 1 ] || [ "$_last" -eq 0 ] || [ $((NOW - _last)) -ge 60 ]; then
    log "slot $s exited rc=$rc; restart in ${_d}s (consecutive failures $_fail)"
    eval "S_${s}_lastlog=$NOW"
  fi
  return 0
}

check_slots() {
  local s _pid _rc
  for s in $SLOTS; do
    eval "_pid=\${S_${s}_pid}"
    case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
    if pid_live "$_pid"; then continue; fi
    # 死掉或僵尸（状态 Z）：wait 回收，取退出码。
    wait "$_pid" 2>/dev/null
    _rc=$?
    handle_exit "$s" "$_rc"
  done
}

start_due_slots() {
  local s _pid _en _next
  for s in $START_ORDER; do
    eval "_en=\${S_${s}_enabled}; _pid=\${S_${s}_pid}; _next=\${S_${s}_next}"
    [ "$_en" = 1 ] || continue
    case "${_pid:-}" in ''|*[!0-9]*) _pid=0 ;; esac
    [ "$_pid" -eq 0 ] || continue
    [ "$NOW" -ge "${_next:-0}" ] || continue
    start_slot "$s"
  done
}

refresh_cfg() {
  local s _want _cur _hold _pid
  CFG_CONN_LOG=$(cfg_get CONN_LOG 1)
  CFG_PROXY_KEEPALIVE=$(cfg_get PROXY_KEEPALIVE 0)
  CFG_CPU_WATCH=$(cfg_get CPU_WATCH 1)
  for s in $SLOTS; do
    case "$s" in
      connlog) _want=$CFG_CONN_LOG ;;
      proxy_keepalive) _want=$CFG_PROXY_KEEPALIVE ;;
      cpuwatch) _want=$CFG_CPU_WATCH ;;
      *) _want=1 ;;
    esac
    [ "$_want" = 1 ] || _want=0
    eval "_cur=\${S_${s}_enabled}; _hold=\${S_${s}_hold}"
    [ "$_hold" = 1 ] && _want=0
    if [ "$_cur" != "$_want" ]; then
      eval "S_${s}_enabled=$_want"
      DIRTY=1
      if [ "$_want" = 0 ]; then
        eval "_pid=\${S_${s}_pid}"
        case "${_pid:-}" in ''|*[!0-9]*|0) ;; *)
          log "slot $s disabled by config/command; stopping pid $_pid"
          stop_slot "$s" ;;
        esac
      else
        eval "S_${s}_fail=0; S_${s}_next=0"
        log "slot $s enabled"
      fi
    fi
  done
  return 0
}

# 所有槽位一起停（supervisor 退出/restart all 用）：先 TERM 全部并记录后代，
# 等最多 3s，再 KILL 剩下的，wait 回收，最后清理后代。
stop_all_slots() {
  local s _pid _rc _i _any _df
  _df="$SUP_DIR/descall.$$"
  : > "$_df" 2>/dev/null
  for s in $STOP_ORDER; do
    eval "_pid=\${S_${s}_pid}"
    case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
    descendants_of "$_pid" >> "$_df" 2>/dev/null
    kill -TERM "$_pid" 2>/dev/null
  done
  _i=0
  while [ "$_i" -lt 15 ]; do
    _any=0
    for s in $SLOTS; do
      eval "_pid=\${S_${s}_pid}"
      case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
      if pid_live "$_pid"; then _any=1; fi
    done
    [ "$_any" = 0 ] && break
    sleep 0.2 9>&-
    _i=$((_i + 1))
  done
  for s in $SLOTS; do
    eval "_pid=\${S_${s}_pid}"
    case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
    pid_live "$_pid" && kill -KILL "$_pid" 2>/dev/null
  done
  _i=0
  while [ "$_i" -lt 10 ]; do
    _any=0
    for s in $SLOTS; do
      eval "_pid=\${S_${s}_pid}"
      case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
      pid_live "$_pid" && _any=1
    done
    [ "$_any" = 0 ] && break
    sleep 0.1 9>&-
    _i=$((_i + 1))
  done
  for s in $STOP_ORDER; do
    eval "_pid=\${S_${s}_pid}"
    case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
    wait "$_pid" 2>/dev/null
    _rc=$?
    [ "$_rc" = 127 ] && _rc=0
    eval "S_${s}_pid=0; S_${s}_st=0; S_${s}_rc=$_rc"
  done
  cleanup_desc_file "$_df"
  rm -f "$_df"
  DIRTY=1
  return 0
}

restart_all_slots() {
  local s _en
  log "restarting all slots (supervisor stays up)"
  stop_all_slots
  for s in $SLOTS; do eval "S_${s}_fail=0; S_${s}_next=0"; done
  NOW=$(uptime_sec)
  for s in $START_ORDER; do
    eval "_en=\${S_${s}_enabled}"
    [ "$_en" = 1 ] && start_slot "$s"
  done
  write_state
  return 0
}

# 启动时：用上一次的 state（pid + starttime 双重校验 + cmdline 是模块路径）清理
# supervisor 崩溃后遗留的孤儿子进程。PID 复用 / 状态文件乱写都不会误杀。
cleanup_stale_children() {
  local _line _name _pid _st _kv _cl _tmp _i _any _i2
  [ -f "$STATE" ] || return 0
  _tmp="$SUP_DIR/stale.$$"
  : > "$_tmp" 2>/dev/null
  while read -r _line; do
    case "$_line" in slot\ *) ;; *) continue ;; esac
    set -- $_line
    shift
    _name=$1
    shift
    _pid=0
    _st=0
    for _kv in "$@"; do
      case "$_kv" in
        pid=*) _pid=${_kv#pid=} ;;
        start_ticks=*) _st=${_kv#start_ticks=} ;;
      esac
    done
    case "${_pid:-}" in ''|*[!0-9]*|0) continue ;; esac
    case "${_st:-}" in ''|*[!0-9]*|0) continue ;; esac
    same_live "$_pid" "$_st" || continue
    _cl=$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)
    case "$_cl" in *auto_hotspot*|*"$MODDIR/"*) ;; *) continue ;; esac
    printf '%s %s\n' "$_pid" "$_st" >> "$_tmp"
    descendants_of "$_pid" >> "$_tmp" 2>/dev/null
  done < "$STATE"
  if [ -s "$_tmp" ]; then
    log "cleaning up verified stale children from the previous supervisor"
    while read -r _pid _st; do
      [ -n "$_pid" ] || continue
      same_live "$_pid" "$_st" && kill -TERM "$_pid" 2>/dev/null
    done < "$_tmp"
    _i=0
    while [ "$_i" -lt 10 ]; do
      _any=0
      while read -r _pid _st; do
        [ -n "$_pid" ] || continue
        if same_live "$_pid" "$_st"; then _any=1; break; fi
      done < "$_tmp"
      [ "$_any" = 0 ] && break
      sleep 0.2 9>&-
      _i=$((_i + 1))
    done
    while read -r _pid _st; do
      [ -n "$_pid" ] || continue
      same_live "$_pid" "$_st" && kill -KILL "$_pid" 2>/dev/null
    done < "$_tmp"
    sleep 0.2 9>&-
  fi
  rm -f "$_tmp"
  return 0
}

# ---------------- 命令文件 ----------------

handle_cmd_file() {
  local _src _line _name _en
  [ -f "$CMD" ] || return 0
  _src="$SUP_DIR/cmd.proc.$$"
  mv -f "$CMD" "$_src" 2>/dev/null || return 0
  _line=$(head -n 1 "$_src" 2>/dev/null)
  rm -f "$_src"
  case "$_line" in
    "restart all"|"restart --all")
      restart_all_slots ;;
    restart\ *)
      _name=${_line#restart }
      case " $SLOTS " in
        *" $_name "*) restart_slot "$_name" ;;
        *) log "unknown slot in command file: $_name" ;;
      esac ;;
    "stop all")
      STOP=1 ;;
    stop\ *)
      _name=${_line#stop }
      case " $SLOTS " in
        *" $_name "*)
          eval "S_${_name}_hold=1; S_${_name}_enabled=0"
          DIRTY=1
          stop_slot "$_name" ;;
        *) log "unknown slot in command file: $_name" ;;
      esac ;;
  esac
  return 0
}

send_cmd() {
  mkdir -p "$SUP_DIR" 2>/dev/null
  printf '%s\n' "$1" > "$CMD.$$" 2>/dev/null && mv -f "$CMD.$$" "$CMD" 2>/dev/null
}

# ---------------- run 内层 ----------------

run_inner() {
  local _s _en _pid _tick
  mkdir -p "$SUP_DIR" 2>/dev/null
  NOW=$(uptime_sec)
  SUP_STARTED=$NOW
  printf '%s\n' "$$" > "$PIDFILE.$$" 2>/dev/null && mv -f "$PIDFILE.$$" "$PIDFILE" 2>/dev/null
  printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
  STOP=0
  trap 'STOP=1' TERM INT HUP
  init_slots
  HZ_SUP=100
  cleanup_stale_children
  rm -f "$CMD"
  rm -f "$STATE"
  NOW=$(uptime_sec)
  refresh_cfg
  log "supervisor started pid=$$"
  for _s in $START_ORDER; do
    [ "$STOP" = 1 ] && break
    eval "_en=\${S_${_s}_enabled}; _pid=\${S_${_s}_pid}"
    [ "$_en" = 1 ] && [ "${_pid:-0}" = 0 ] && start_slot "$_s"
  done
  write_state
  _tick=0
  while [ "$STOP" != 1 ]; do
    NOW=$(uptime_sec)
    handle_cmd_file
    [ "$STOP" = 1 ] && break
    if [ $((_tick % 5)) -eq 0 ]; then refresh_cfg; fi
    check_slots
    [ "$STOP" = 1 ] && break
    start_due_slots
    if [ "$DIRTY" = 1 ] || [ $((_tick % 15)) -eq 0 ]; then write_state; fi
    _tick=$((_tick + 1))
    # 2.02：主循环 1s→2s（19h ~286s CPU/0.4%→~0.2%）；refresh_cfg 仍每 5 拍=10s、state 15 拍=30s，
    # 槽位退出检测最多晚 2s（cmd stop/restart 等待上限 15s，测试与操作均覆盖）。
    sleep 2 9>&-
  done
  log "supervisor stopping pid=$$"
  stop_all_slots
  rm -f "$PIDFILE" "$STATE" "$CMD"
  log "supervisor stopped"
  exit 0
}

cmd_run() {
  local child rc
  if [ "${AH_SUP_INNER:-0}" = 1 ]; then
    run_inner
    return $?
  fi
  if ! command -v flock >/dev/null 2>&1; then
    log "flock not found; refusing to run without single-instance lock"
    exit 1
  fi
  mkdir -p "$SUP_DIR" 2>/dev/null
  # toybox flock 只接受 fd 形式：在子壳里打开 fd9 加锁，然后 exec 自身进入 __run。
  # 锁的 fd 只在 Q（真正的 supervisor）里；外层 P 只负责转发 TERM 并等 Q 退出。
  ( flock -n 9 || exit 91; AH_SUP_INNER=1; export AH_SUP_INNER; exec sh "$SELF" __run ) 9>>"$LOCK" &
  child=$!
  trap 'kill -TERM "$child" 2>/dev/null' TERM INT HUP
  while :; do
    wait "$child"
    rc=$?
    [ -d "/proc/$child" ] || break
  done
  if [ "$rc" = 91 ]; then log "another supervisor already holds $LOCK; not starting"; fi
  return "$rc"
}

# ---------------- CLI ----------------

sup_pid() {
  local _p
  _p=$(cat "$PIDFILE" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_p"
}

sup_running() {
  local _p
  _p=$(cat "$PIDFILE" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  pid_live "$_p" || return 1
  case "$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)" in *supervisor.sh*) return 0 ;; *) return 1 ;; esac
}

slot_pid_state() {
  local _n="$1" _line _name _kv _p _en
  [ -f "$STATE" ] || return 0
  while read -r _line; do
    case "$_line" in slot\ *) ;; *) continue ;; esac
    set -- $_line
    shift
    _name=$1
    [ "$_name" = "$_n" ] || continue
    shift
    _p=0
    for _kv in "$@"; do
      case "$_kv" in pid=*) _p=${_kv#pid=} ;; esac
    done
    printf '%s' "$_p"
    return 0
  done < "$STATE"
  return 0
}

slot_enabled_state() {
  local _n="$1" _line _name _kv _v _target
  _target=$_n
  [ -f "$STATE" ] || { printf '1'; return 0; }
  while read -r _line; do
    case "$_line" in slot\ *) ;; *) continue ;; esac
    set -- $_line
    shift
    _name=$1
    [ "$_name" = "$_target" ] || continue
    shift
    _v=1
    for _kv in "$@"; do
      case "$_kv" in enabled=*) _v=${_kv#enabled=} ;; esac
    done
    printf '%s' "$_v"
    return 0
  done < "$STATE"
  printf '1'
  return 0
}

all_pids_state() {
  local _s _out=""
  for _s in $SLOTS; do
    _out="$_out $_s:$(slot_pid_state "$_s")"
  done
  printf '%s' "$_out"
}

cmd_start() {
  local _p _i
  if sup_running; then
    _p=$(cat "$PIDFILE" 2>/dev/null)
    echo "supervisor already running (PID $_p)"
    return 0
  fi
  mkdir -p "$SUP_DIR" 2>/dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$SELF" run </dev/null >>"$LOG" 2>&1 &
  else
    sh "$SELF" run </dev/null >>"$LOG" 2>&1 &
  fi
  _i=0
  while [ "$_i" -lt 40 ]; do
    if sup_running; then
      _p=$(cat "$PIDFILE" 2>/dev/null)
      echo "supervisor started (PID $_p)"
      return 0
    fi
    sleep 0.25
    _i=$((_i + 1))
  done
  echo "supervisor failed to start (see $LOG)" >&2
  return 1
}

cmd_stop() {
  local _name="${1:-}" _p _i _cur
  if [ -n "$_name" ]; then
    if ! sup_running; then echo "supervisor not running"; return 0; fi
    case " $SLOTS " in *" $_name "*) ;; *) echo "unknown slot: $_name" >&2; return 2 ;; esac
    send_cmd "stop $_name" || return 1
    _i=0
    while [ "$_i" -lt 60 ]; do
      _p=$(slot_pid_state "$_name")
      case "${_p:-0}" in ''|0) echo "slot $_name stopped"; return 0 ;; esac
      sleep 0.25
      _i=$((_i + 1))
    done
    echo "stop $_name requested" >&2
    return 0
  fi
  if ! sup_running; then
    echo "supervisor not running"
    return 0
  fi
  _p=$(cat "$PIDFILE" 2>/dev/null)
  kill -TERM "$_p" 2>/dev/null
  _i=0
  while [ "$_i" -lt 48 ]; do
    pid_live "$_p" || break
    sleep 0.25
    _i=$((_i + 1))
  done
  if pid_live "$_p"; then
    echo "supervisor did not stop in 12s; sending KILL"
    kill -KILL "$_p" 2>/dev/null
    sleep 0.5
  fi
  if ! pid_live "$_p"; then
    _cur=$(cat "$PIDFILE" 2>/dev/null)
    [ "$_cur" = "$_p" ] && rm -f "$PIDFILE"
    echo "supervisor stopped (PID $_p)"
    return 0
  fi
  echo "failed to stop supervisor (PID $_p)" >&2
  return 1
}

restart_named() {
  local _name="$1" _old _new _i _en
  if ! sup_running; then echo "supervisor not running" >&2; return 1; fi
  case " $SLOTS " in *" $_name "*) ;; *) echo "unknown slot: $_name" >&2; return 2 ;; esac
  _en=$(slot_enabled_state "$_name")
  _old=$(slot_pid_state "$_name")
  [ -n "$_old" ] || _old=0
  send_cmd "restart $_name" || return 1
  _i=0
  while [ "$_i" -lt 60 ]; do
    _new=$(slot_pid_state "$_name")
    if [ -n "$_new" ] && [ "$_new" != "$_old" ] && [ "$_new" != 0 ]; then
      echo "restarted $_name (PID $_new)"
      return 0
    fi
    if [ "$_en" = 0 ] && [ "$_new" = 0 ]; then
      echo "slot $_name is disabled; not restarted"
      return 0
    fi
    sleep 0.25
    _i=$((_i + 1))
  done
  echo "restart $_name requested (no new PID observed)" >&2
  return 1
}

restart_all_cli() {
  local _old _new _i
  if ! sup_running; then echo "supervisor not running" >&2; return 1; fi
  _old=$(all_pids_state)
  send_cmd "restart all" || return 1
  _i=0
  while [ "$_i" -lt 100 ]; do
    _new=$(all_pids_state)
    if [ "$_new" != "$_old" ]; then echo "restarted all slots"; return 0; fi
    sleep 0.25
    _i=$((_i + 1))
  done
  echo "restart all requested (no state change observed)" >&2
  return 1
}

cmd_restart() {
  local _a _i
  if [ $# -eq 0 ]; then set -- all; fi
  for _a in "$@"; do
    case "$_a" in
      --all)
        cmd_stop || return 1
        cmd_start
        return $? ;;
      all)
        restart_all_cli
        return $? ;;
      *)
        restart_named "$_a" || return $? ;;
    esac
  done
  return 0
}

cmd_status() {
  local _json=0 _p _line _name _kv _pid _st _since _restarts _rc _next _enabled _spst _now _first _alive
  [ "${1:-}" = "--json" ] && _json=1
  _now=$(uptime_sec)
  if ! sup_running; then
    if [ "$_json" = 1 ]; then
      printf '{"v":1,"alive":0,"slots":[]}\n'
    else
      echo "supervisor not running"
    fi
    return 1
  fi
  _p=$(cat "$PIDFILE" 2>/dev/null)
  if [ "$_json" = 1 ]; then
    printf '{"v":1,"alive":1,"pid":%s,"slots":[' "${_p:-0}"
    _first=1
    if [ -f "$STATE" ]; then
      while read -r _line; do
        case "$_line" in slot\ *) ;; *) continue ;; esac
        set -- $_line
        shift
        _name=$1
        shift
        _pid=0; _since=0; _restarts=0; _rc=0; _next=0; _enabled=0
        for _kv in "$@"; do
          case "$_kv" in
            pid=*) _pid=${_kv#pid=} ;;
            since=*) _since=${_kv#since=} ;;
            restarts=*) _restarts=${_kv#restarts=} ;;
            rc=*) _rc=${_kv#rc=} ;;
            next_try=*) _next=${_kv#next_try=} ;;
            enabled=*) _enabled=${_kv#enabled=} ;;
          esac
        done
        _spst="-"
        if [ "${_pid:-0}" != 0 ] && proc_fields "$_pid" 2>/dev/null; then _spst=$P_STATE; fi
        _alive=0
        if [ "${_pid:-0}" != 0 ] && [ "$_spst" != "-" ] && [ "$_spst" != "Z" ] && [ "$_spst" != "X" ]; then _alive=1; fi
        [ "$_first" = 1 ] || printf ','
        _first=0
        printf '{"name":"%s","pid":%s,"state":"%s","alive":%s,"uptime":%s,"restarts":%s,"rc":%s,"next_try":%s,"enabled":%s}' \
          "$_name" "${_pid:-0}" "$_spst" "$_alive" "$_since" "${_restarts:-0}" "${_rc:-0}" "${_next:-0}" "${_enabled:-0}"
      done < "$STATE"
    fi
    printf ']}\n'
    return 0
  fi
  echo "supervisor pid=$_p state=running"
  [ -f "$STATE" ] || return 0
  while read -r _line; do
    case "$_line" in slot\ *) ;; *) continue ;; esac
    set -- $_line
    shift
    _name=$1
    shift
    _pid=0; _since=0; _restarts=0; _rc=0; _next=0; _enabled=0
    for _kv in "$@"; do
      case "$_kv" in
        pid=*) _pid=${_kv#pid=} ;;
        since=*) _since=${_kv#since=} ;;
        restarts=*) _restarts=${_kv#restarts=} ;;
        rc=*) _rc=${_kv#rc=} ;;
        next_try=*) _next=${_kv#next_try=} ;;
        enabled=*) _enabled=${_kv#enabled=} ;;
      esac
    done
    _spst="-"
    if [ "${_pid:-0}" != 0 ] && proc_fields "$_pid" 2>/dev/null; then _spst=$P_STATE; fi
    _alive=0
    [ "$_spst" != "-" ] && [ "$_spst" != "Z" ] && [ "$_spst" != "X" ] && _alive=1
    printf '%s pid=%s state=%s uptime=%s restarts=%s rc=%s next_try=%s enabled=%s\n' \
      "$_name" "${_pid:-0}" "$_spst" "$((_now - _since))" "${_restarts:-0}" "${_rc:-0}" "${_next:-0}" "${_enabled:-0}"
  done < "$STATE"
  return 0
}

# ---------------- main ----------------

case "${1:-status}" in
  run) cmd_run ;;
  __run) run_inner ;;
  start) cmd_start ;;
  stop) shift; cmd_stop "$@" ;;
  restart) shift; cmd_restart "$@" ;;
  status) shift; cmd_status "$@" ;;
  *)
    echo "usage: supervisor.sh run|start|stop [name]|restart [name...|all|--all]|status [--json]" >&2
    exit 2 ;;
esac
