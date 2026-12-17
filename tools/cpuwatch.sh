#!/system/bin/sh
# tools/cpuwatch.sh —— 通用「持续高 CPU」看门狗（docs/drafts/runtime-analysis.md §C）
#
# 由 tools/supervisor.sh 作为普通子进程 `cpuwatch.sh run` 拉起。
# 每 CPU_SAMPLE_IV 秒（默认 2s）只起一个 awk 扫一次 /proc/[0-9]*/stat，算出
# 每个 pid 的 CPU%（以单核为 100%）。上一份快照放 tmpfs（默认 /dev/ah_cpuwatch.prev），
# 不往 /data 写全量快照。持续 CPU_SAMPLES 次 ≥ CPU_HIGH_PCT（默认 5×2s=10s，>70%）
# 且进程启动超过 CPU_GRACE（默认 20s）才成为候选；回差用 CPU_LOW_PCT（默认 50%）。
#
# 处置（按身份分类，先于阈值/保护名单）：
#   dns5353   我们的 5353 dnsmasq        → 请求 owner: tools/netmon.sh dns restart（若已支持）
#   dns5354   我们的 5354 dnsmasq        → 写 ah_net/dns-cell.cpu-restart 请 stabilityd 重启
#                                          （stabilityd 有 cell_cpu_request 处理器时）；
#                                          仅当 stabilityd 无该处理器才回退 TERM→KILL 这个
#                                          已校验的 dnsmasq，让 stabilityd 重新拉起
#   dns_tether 系统 netd 的 dns_tether   → 绝不 kill；tether stop→等 AP 消失→start→等 AP 上线→dhcpdns ensure
#   tr        模块父链下的 tr            → 只 TERM→KILL 这个 tr
#   module_shell 模块路径的 shell        → supervisor 的已跟踪子进程就写 cmd `restart <slot>`；
#                                          否则（孤儿）校验后 TERM→KILL 该 shell
#   protected 系统/网络关键进程          → 只记日志，绝不发信号
#   unknown   其它                        → 只记日志
# 每类冷却时间（默认 CPU_COOLDOWN=300s；dns5353/dns5354 至少 180s；dns_tether 900s），
# 冷却内不重复记录/动作。状态文件只在出现候选/动作时写几个字节到
# /data/local/tmp/auto_hotspot.cpu/。
#
# 事件写 state_event（tools/state.sh，JSONL）：cpu_high / cpu_restart / cpu_action_fail /
# cpu_recover_start / cpu_recover_ok / cpu_recover_fail；同时写 [cpuwatch] 主日志。
#
# CLI:
#   cpuwatch.sh run                              常驻循环（supervisor 用）
#   cpuwatch.sh once                             采样一次并打印候选（离线测试用）
#   cpuwatch.sh classify COMM CMDLINE PPID_COMM MODULE_OWNED DIY
#   cpuwatch.sh decide CLASS                     打印 action=… cooldown=…
#   cpuwatch.sh cool KEY COOLDOWN NOW            冷却门：allow(0)/block(1)，allow 时写入 NOW
#   cpuwatch.sh act-dns5354 PID START CMDLINE    执行一次 dns5354 处置（离线测试用）
#
# 环境覆盖（离线测试用；设备上不要设置）：
#   CPUWATCH_PROC / CPUWATCH_UPTIME_FILE / CPUWATCH_TMP / CPUWATCH_STATE_DIR /
#   CPUWATCH_LOG / CPUWATCH_SUP_STATE / CPUWATCH_SUP_DIR / CPUWATCH_SUP_PIDFILE /
#   CPUWATCH_STABILITYD / CPUWATCH_NET_DIR / CPUWATCH_HZ / AH_STATE_DIR / STATE_SCHEMA_DIR

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
umask 022
LC_ALL=C
export LC_ALL

case "$0" in
  */*) MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) ;;
  *)   MODDIR=$(cd .. 2>/dev/null && pwd) ;;
esac
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/auto_hotspot

PROC=${CPUWATCH_PROC:-/proc}
UPTIME_FILE=${CPUWATCH_UPTIME_FILE:-/proc/uptime}
TMPBASE=${CPUWATCH_TMP:-/dev/ah_cpuwatch}
PREV="${TMPBASE}.prev"
CAND="${TMPBASE}.cand"
STATE_DIR=${CPUWATCH_STATE_DIR:-/data/local/tmp/auto_hotspot.cpu}
LOG=${CPUWATCH_LOG:-/data/local/tmp/auto_hotspot.log}
SUP_STATE=${CPUWATCH_SUP_STATE:-/data/local/tmp/ah_supervisor/state}
SUP_DIR=${CPUWATCH_SUP_DIR:-/data/local/tmp/ah_supervisor}
SUP_PIDFILE=${CPUWATCH_SUP_PIDFILE:-/data/local/tmp/ah_supervisor.pid}
STABILITYD=${CPUWATCH_STABILITYD:-$MODDIR/tools/stabilityd.sh}
CELL_NET_DIR=${CPUWATCH_NET_DIR:-/data/local/tmp/ah_net}
CELL_PIDFILE="$CELL_NET_DIR/dns-cell.pid"
CELL_CPU_REQ="$CELL_NET_DIR/dns-cell.cpu-restart"

# state.sh 默认目录/ schema 目录（先设好，state.sh 会尊重已有值）
: "${AH_STATE_DIR:=/data/local/tmp/ah_state}"
: "${STATE_SCHEMA_DIR:=$MODDIR/conf/schema}"
export AH_STATE_DIR STATE_SCHEMA_DIR
if [ -f "$MODDIR/tools/state.sh" ]; then . "$MODDIR/tools/state.sh" 2>/dev/null; fi

# ---------------- 配置 ----------------

load_cfg() {
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  : "${CPU_WATCH:=1}"
  : "${CPU_HIGH_PCT:=70}"
  : "${CPU_LOW_PCT:=50}"
  : "${CPU_SAMPLE_IV:=2}"
  : "${CPU_SAMPLES:=5}"
  : "${CPU_GRACE:=20}"
  : "${CPU_COOLDOWN:=300}"
  : "${NETMON:=1}"
  : "${NETMON_DNS:=1}"
  case "$CPU_HIGH_PCT" in ''|*[!0-9.]*) CPU_HIGH_PCT=70 ;; esac
  case "$CPU_LOW_PCT" in ''|*[!0-9.]*) CPU_LOW_PCT=50 ;; esac
  case "$CPU_SAMPLE_IV" in ''|*[!0-9.]*) CPU_SAMPLE_IV=2 ;; esac
  case "$CPU_SAMPLES" in ''|*[!0-9]*) CPU_SAMPLES=5 ;; esac
  [ "$CPU_SAMPLES" -lt 1 ] && CPU_SAMPLES=1
  case "$CPU_GRACE" in ''|*[!0-9]*) CPU_GRACE=20 ;; esac
  case "$CPU_COOLDOWN" in ''|*[!0-9]*) CPU_COOLDOWN=300 ;; esac
  return 0
}

# ---------------- 日志 / 事件 ----------------

log_cw() { echo "[$(date '+%m-%d %H:%M:%S')] [cpuwatch] $*" >> "$LOG"; }

cw_event() {
  if command -v state_event >/dev/null 2>&1; then
    state_event "$1" "$2" >/dev/null 2>&1 || true
  fi
  return 0
}

# ---------------- /proc 小工具（候选专用，不扫全量） ----------------

read_uptime() {
  local _u _r
  _u=""
  read -r _u _r 2>/dev/null < "$UPTIME_FILE" || return 1
  case "$_u" in ''|*[!0-9.]*) return 1 ;; esac
  printf '%s' "$_u"
}

now_int() {
  local _u
  _u=$(read_uptime 2>/dev/null) || return 1
  printf '%s' "${_u%%.*}"
}

get_hz() {
  local _h
  if [ -n "${CPUWATCH_HZ:-}" ]; then
    case "$CPUWATCH_HZ" in ''|*[!0-9]*|0) : ;; *) printf '%s' "$CPUWATCH_HZ"; return 0 ;; esac
  fi
  _h=$(getconf CLK_TCK 2>/dev/null)
  case "$_h" in ''|*[!0-9]*|0) _h=100 ;; esac
  printf '%s' "$_h"
}

# 解析 $PROC/<pid>/stat 第 3/4/22 字段 → P_STATE / P_PPID / P_START
proc_fields_cw() {
  local _line _rest
  [ -n "${1:-}" ] || return 1
  _line=""
  read -r _line 2>/dev/null < "$PROC/$1/stat" || return 1
  _rest=${_line##*") "}
  [ "$_rest" != "$_line" ] || return 1
  set -- $_rest
  [ $# -ge 20 ] || return 1
  P_STATE=$1
  P_PPID=$2
  P_START=${20}
  return 0
}

same_live_cw() {
  proc_fields_cw "$1" 2>/dev/null || return 1
  [ "$P_START" = "$2" ] || return 1
  case "$P_STATE" in Z|X|x) return 1 ;; esac
  return 0
}

proc_cmdline_cw() {
  [ -r "$PROC/$1/cmdline" ] || return 1
  tr '\0' ' ' < "$PROC/$1/cmdline" 2>/dev/null
}

# 父进程链（最多 8 层）里有模块路径 → 归模块所有
module_owned() {
  local _p="$1" _i=0 _pp _cmd
  while [ "$_i" -lt 8 ]; do
    proc_fields_cw "$_p" 2>/dev/null || return 1
    _pp=$P_PPID
    case "$_pp" in ''|*[!0-9]*|0|1) return 1 ;; esac
    _cmd=""
    [ -r "$PROC/$_pp/cmdline" ] && _cmd=$(tr '\0' ' ' < "$PROC/$_pp/cmdline" 2>/dev/null)
    case "$_cmd" in *auto_hotspot*|*"$MODDIR"/*) return 0 ;; esac
    _p=$_pp
    _i=$((_i + 1))
  done
  return 1
}

# ---------------- 分类 / 策略（纯函数，可离线测试） ----------------

# $1 comm, $2 cmdline(空格连接), $3 ppid 的 comm, $4 是否模块父链(0/1), $5 是否 DIY 状态(0/1)
classify_proc() {
  local comm="${1:-}" cmd="${2:-}" ppcomm="${3:-}" mown="${4:-0}" diy="${5:-0}"
  case "$comm" in
    dnsmasq)
      case "$cmd" in
        *"--port=5353"*) printf 'dns5353'; return 0 ;;
        *"--port=5354"*) printf 'dns5354'; return 0 ;;
      esac
      [ "$diy" = 1 ] && { printf 'unknown'; return 0; }
      case "$cmd" in
        *"--interface=ap0"*|*"--interface=ap"*) printf 'unknown'; return 0 ;;
      esac
      # 2026-12-17 实机：netd 主线程 comm 显示为 `Binder:netd`（不是 netd），旧判断会把
      # 唯一真正烧 CPU 的系统 dns_tether 归成 unknown → 永远不处理。父进程名含 netd 即可；
      # 另外用 `--user dns_tether` / `--listen-mark` 兜底识别（系统 tether dnsmasq 特征）。
      case "$ppcomm" in
        netd|*:netd|*netd*) printf 'dns_tether'; return 0 ;;
      esac
      case "$cmd" in
        *"--user dns_tether"*|*"--user=dns_tether"*|*"--listen-mark "*)
          printf 'dns_tether'; return 0 ;;
      esac
      printf 'unknown'
      return 0 ;;
  esac
  case "$comm" in
    tr)
      if [ "$mown" = 1 ]; then printf 'tr'; else printf 'unknown'; fi
      return 0 ;;
    sh|mksh|bash|dash|ash)
      case "$cmd" in
        *supervisor.sh*|*cpuwatch.sh*) printf 'protected'; return 0 ;;
      esac
      case "$cmd" in
        *"$MODDIR"/*|*auto_hotspot*) printf 'module_shell'; return 0 ;;
      esac
      printf 'unknown'; return 0 ;;
  esac
  case "$comm" in
    surfaceflinger|system_server|audioserver|cameraserver|media*|vendor*|zygote*|netd|init|\
    iptables-restore|ip6tables-restore|iptables|ip6tables|sshd|networkstack*)
      printf 'protected'; return 0 ;;
  esac
  printf 'unknown'
  return 0
}

action_for_class() {
  case "${1:-}" in
    dns5353) printf 'netmon_restart' ;;
    dns5354) printf 'stabilityd_cell_restart' ;;
    dns_tether) printf 'tether_restart' ;;
    tr) printf 'kill_tr' ;;
    module_shell) printf 'module_shell_action' ;;
    protected) printf 'log_only' ;;
    *) printf 'log_only' ;;
  esac
}

cooldown_for_class() {
  local _cd="${CPU_COOLDOWN:-300}"
  case "$_cd" in ''|*[!0-9]*) _cd=300 ;; esac
  case "${1:-}" in
    dns5353|dns5354)
      [ "$_cd" -ge 180 ] && printf '%s' "$_cd" || printf '180' ;;
    dns_tether)
      [ "$_cd" -ge 900 ] && printf '%s' "$_cd" || printf '900' ;;
    *) printf '%s' "$_cd" ;;
  esac
}

# 冷却门：now - last < cooldown → block(1)；否则写入 now → allow(0)。
# 用 uptime 秒（单调）。状态在 /data 上只有候选/动作时写一行。
cooldown_allow() {
  local k="$1" cd="$2" now="$3" f last
  case "$now" in ''|*[!0-9]*) now=0 ;; esac
  case "$cd" in ''|*[!0-9]*) cd=0 ;; esac
  f="$STATE_DIR/cool.$k"
  last=$(cat "$f" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last="" ;; esac
  if [ -n "$last" ] && [ "$now" -ge "$last" ] && [ $((now - last)) -lt "$cd" ]; then
    return 1
  fi
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s\n' "$now" > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null
  return 0
}

# ---------------- 采样（一个 awk / 样本） ----------------
#
# 读 prevfile（tmpfs 快照：每行 "pid ticks starttime streak"，头一行 "# uptime <秒>"），
# 秒差 dt = now - prev_uptime；dt<=0 或 dt>3*interval（设备睡过）→ 本次只重置基线。
# 回差：pct>=high 累加；pct<low 清零；中间保留但不累加。启动不足 grace 的 pid 不计。
# 满足 streak>=need 的候选输出到 stdout：pid pct streak starttime state ppid comm

CPU_AWK='
BEGIN {
  pu = -1
  while ((getline line < prevfile) > 0) {
    if (substr(line, 1, 1) == "#") {
      split(line, hh, " ")
      pu = hh[3] + 0
      continue
    }
    split(line, aa, " ")
    if (aa[1] != "") {
      pt[aa[1]+0] = aa[2]+0
      ps[aa[1]+0] = aa[3]+0
      pk[aa[1]+0] = aa[4]+0
    }
  }
  dt = -1
  if (pu >= 0) dt = now - pu
  reset = 0
  if (pu < 0 || dt <= 0 || dt > iv * 3) reset = 1
}
{
  line = $0
  p = index(line, "(")
  if (p <= 0) next
  pid = substr(line, 1, p - 1) + 0
  rest = line
  sub(/^.*\) /, "", rest)
  n = split(rest, f, " ")
  if (n < 20) next
  state = f[1]
  ppid = f[2] + 0
  ticks = f[12] + f[13]
  start = f[20] + 0
  clen = length(line) - length(rest) - p - 2
  if (clen < 0) clen = 0
  comm = substr(line, p + 1, clen)
  seen[pid] = 1
  streak = 0
  pct = 0
  if (!reset && !(state == "Z" || state == "X") && (pid in pt) && ps[pid] == start) {
    age = now - start / hz
    if (age >= grace) {
      d = ticks - pt[pid]
      if (d < 0) d = 0
      pct = d * 100 / (dt * hz)
      if (pct < 0) pct = 0
      prevst = pk[pid] + 0
      if (pct >= high) streak = prevst + 1
      else if (pct < low) streak = 0
      else streak = prevst
      if (streak >= need) {
        printf "%d %d %d %d %s %d %s\n", pid, int(pct + 0.5), streak, start, state, ppid, comm
      }
    }
  }
  nt[pid] = ticks
  ns[pid] = start
  nk[pid] = streak
}
END {
  print "# uptime " now > outfile
  for (p in seen) {
    printf "%d %d %d %d\n", p, nt[p], ns[p], nk[p] > outfile
  }
  close(outfile)
}
'

sample_once() {
  local up out
  up=$(read_uptime) || return 1
  out="${PREV}.$$.tmp"
  rm -f "$CAND"
  awk -v prevfile="$PREV" -v outfile="$out" -v now="$up" -v hz="$HZ" \
      -v high="$CPU_HIGH_PCT" -v low="$CPU_LOW_PCT" -v grace="$CPU_GRACE" \
      -v need="$CPU_SAMPLES" -v iv="$CPU_SAMPLE_IV" "$CPU_AWK" \
      "$PROC"/[0-9]*/stat > "$CAND" 2>/dev/null
  if [ -f "$out" ]; then
    mv -f "$out" "$PREV" 2>/dev/null || return 1
    return 0
  fi
  rm -f "$out"
  return 1
}

# ---------------- owner 请求 / 处置 ----------------

netmon_has_restart() {
  [ -f "$MODDIR/tools/netmon.sh" ] || return 1
  grep -Eq '^[[:space:]]*restart\)' "$MODDIR/tools/netmon.sh" 2>/dev/null && return 0
  return 1
}

# stabilityd 是否带 5354 CPU 重启请求处理器。只认 cell_cpu_request() 函数定义：
# 旧写法只 grep 'cpu-restart' 会被注释/日志字面量误判为"已支持请求"。
stabilityd_has_cell_restart() {
  [ -f "$STABILITYD" ] || return 1
  grep -Eq '^[[:space:]]*cell_cpu_request[[:space:]]*\(\)' "$STABILITYD" 2>/dev/null || return 1
  grep -q 'dns-cell.cpu-restart' "$STABILITYD" 2>/dev/null || return 1
  return 0
}

supervisor_slot_for_pid() {
  local _target="$1" _line _name _spid _kv
  [ -f "$SUP_STATE" ] || return 1
  while read -r _line; do
    case "$_line" in slot\ *) ;; *) continue ;; esac
    set -- $_line
    shift
    _name=$1
    shift
    _spid=0
    for _kv in "$@"; do
      case "$_kv" in pid=*) _spid=${_kv#pid=} ;; esac
    done
    if [ "$_spid" = "$_target" ]; then printf '%s' "$_name"; return 0; fi
  done < "$SUP_STATE"
  return 1
}

# 只对已校验 starttime 的 tr/shell 用：TERM → 1s → KILL
term_kill_verified() {
  local _pid="$1" _st="$2"
  same_live_cw "$_pid" "$_st" || return 1
  kill -TERM "$_pid" 2>/dev/null
  sleep 1
  if same_live_cw "$_pid" "$_st"; then kill -KILL "$_pid" 2>/dev/null; fi
  return 0
}

act_dns5353() {
  local pid="$1" start="$2" rc
  if [ "${NETMON:-1}" != 1 ] || [ "${NETMON_DNS:-1}" != 1 ]; then
    cw_event cpu_action_fail "class=dns5353 pid=$pid action=netmon_restart reason=dns_disabled"
    log_cw "skip dns5353 restart: NETMON/NETMON_DNS disabled"
    return 1
  fi
  if ! netmon_has_restart; then
    cw_event cpu_action_fail "class=dns5353 pid=$pid action=netmon_restart reason=netmon_no_restart"
    log_cw "skip dns5353 restart: tools/netmon.sh has no 'dns restart' command"
    return 1
  fi
  same_live_cw "$pid" "$start" || return 1
  timeout 20 sh "$MODDIR/tools/netmon.sh" dns restart >/dev/null 2>&1
  rc=$?
  if [ "$rc" = 0 ]; then
    cw_event cpu_restart "class=dns5353 pid=$pid action=netmon_restart"
    log_cw "requested dns5353 restart via netmon (pid=$pid)"
  else
    cw_event cpu_action_fail "class=dns5353 pid=$pid action=netmon_restart rc=$rc"
    log_cw "dns5353 restart via netmon failed rc=$rc (pid=$pid)"
  fi
  return 0
}

act_dns5354() {
  local pid="$1" start="$2" cmd="$3" cp tmp act
  if stabilityd_has_cell_restart; then act=stabilityd_restart_request; else act=kill_cell_dns; fi
  # 请求与回退走同一套校验：候选 == 当前 dns-cell.pid，且 cmdline 是 5354 dnsmasq。
  cp=$(cat "$CELL_PIDFILE" 2>/dev/null)
  if [ "$cp" != "$pid" ]; then
    cw_event cpu_action_fail "class=dns5354 pid=$pid action=$act reason=pidfile_mismatch"
    log_cw "skip 5354 $act: pidfile=[$cp] != candidate pid=$pid"
    return 1
  fi
  case "$cmd" in *dnsmasq*) ;; *)
    cw_event cpu_action_fail "class=dns5354 pid=$pid action=$act reason=cmdline_mismatch"
    log_cw "skip 5354 $act: candidate cmdline is not dnsmasq (pid=$pid)"
    return 1 ;;
  esac
  case "$cmd" in *"--port=5354"*) ;; *)
    cw_event cpu_action_fail "class=dns5354 pid=$pid action=$act reason=cmdline_mismatch"
    log_cw "skip 5354 $act: candidate cmdline has no --port=5354 (pid=$pid)"
    return 1 ;;
  esac
  same_live_cw "$pid" "$start" || return 1

  if [ "$act" = stabilityd_restart_request ]; then
    mkdir -p "$CELL_NET_DIR" 2>/dev/null
    tmp="$CELL_CPU_REQ.$$"
    # 目标路径若被目录占用，mv 会把临时文件挪进目录且仍返回 0 → 必须提前拒绝。
    if [ ! -d "$CELL_CPU_REQ" ] \
       && printf '%s\n' "$pid" > "$tmp" 2>/dev/null \
       && mv -f "$tmp" "$CELL_CPU_REQ" 2>/dev/null; then
      cw_event cpu_restart "class=dns5354 pid=$pid action=stabilityd_restart_request"
      log_cw "requested 5354 restart via stabilityd request file (pid=$pid)"
      return 0
    fi
    rm -f "$tmp" 2>/dev/null
    cw_event cpu_action_fail "class=dns5354 pid=$pid action=stabilityd_restart_request reason=request_write_failed"
    log_cw "failed to write 5354 restart request (pid=$pid); handler present, not killing"
    return 1
  fi

  # 旧版 stabilityd 没有请求处理器：回退到已验证的 TERM→KILL（它下一轮会重新拉起 5354）。
  kill -TERM "$pid" 2>/dev/null
  sleep 1
  if same_live_cw "$pid" "$start"; then kill -KILL "$pid" 2>/dev/null; fi
  cw_event cpu_restart "class=dns5354 pid=$pid action=kill_cell_dns"
  log_cw "killed spinning 5354 dnsmasq pid=$pid (stabilityd restarts it)"
  return 0
}

tether_ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 \
    | cut -d: -f2 \
    | tr -d ' '
}

wait_ap_changed() { # $1 = up|down, $2 = max polls (0.5s each)
  local _want="$1" _max="$2" _i=0
  while [ "$_i" -lt "$_max" ]; do
    if [ "$_want" = up ]; then
      [ -n "$(tether_ap_iface)" ] && return 0
    else
      [ -z "$(tether_ap_iface)" ] && return 0
    fi
    sleep 0.5
    _i=$((_i + 1))
  done
  if [ "$_want" = up ]; then [ -n "$(tether_ap_iface)" ]; else [ -z "$(tether_ap_iface)" ]; fi
}

tether_attempts_in_hour() {
  local _now="$1" _f="$STATE_DIR/tether.attempts" _n=0 _line
  [ -f "$_f" ] || { printf '0'; return 0; }
  while read -r _line; do
    case "$_line" in ''|*[!0-9]*) continue ;; esac
    if [ "$_line" -le "$_now" ] && [ $((_now - _line)) -lt 3600 ]; then _n=$((_n + 1)); fi
  done < "$_f"
  printf '%s' "$_n"
}

tether_record_attempt() {
  local _now="$1" _f="$STATE_DIR/tether.attempts" _tmp _line
  mkdir -p "$STATE_DIR" 2>/dev/null
  _tmp="$_f.$$"
  : > "$_tmp" 2>/dev/null
  if [ -f "$_f" ]; then
    while read -r _line; do
      case "$_line" in ''|*[!0-9]*) continue ;; esac
      if [ "$_line" -le "$_now" ] && [ $((_now - _line)) -lt 3600 ]; then printf '%s\n' "$_line" >> "$_tmp"; fi
    done < "$_f"
  fi
  printf '%s\n' "$_now" >> "$_tmp"
  mv -f "$_tmp" "$_f" 2>/dev/null
}

# 系统 dns_tether dnsmasq 自旋：绝不 kill 它。按 docs C.6 走 TetheringManager 重建。
act_dns_tether() {
  local pid="$1" start="$2" _lock _lp _now _out _rc _n _i
  if [ -f /data/local/tmp/auto_hotspot.diy ]; then
    cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=diy_active"
    log_cw "skip tether recovery: DIY state present (pid=$pid)"
    return 1
  fi
  if [ -z "$(tether_ap_iface)" ]; then
    cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=ap_down"
    log_cw "skip tether recovery: AP is not up (pid=$pid)"
    return 1
  fi
  if [ ! -x /data/local/tmp/tether.sh ] || [ ! -r /data/local/tmp/tether.dex ] || [ ! -r /data/local/tmp/getloc_env.sh ]; then
    cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=helpers_missing"
    log_cw "skip tether recovery: tether.sh/tether.dex/getloc_env.sh missing"
    return 1
  fi
  if ! timeout 10 su 1000 -c true >/dev/null 2>&1; then
    cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=su_failed"
    log_cw "skip tether recovery: 'su 1000 -c true' failed"
    return 1
  fi
  # 重建锁（mkdir；上一个 cpuwatch 崩溃留下的死锁可回收）
  _lock="$STATE_DIR/tether.recover"
  mkdir -p "$STATE_DIR" 2>/dev/null
  if ! mkdir "$_lock" 2>/dev/null; then
    _lp=$(cat "$_lock/pid" 2>/dev/null)
    case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
    if [ -n "$_lp" ] && [ -d "/proc/$_lp" ] && [ "$_lp" != "$$" ]; then
      cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=recover_busy"
      log_cw "skip tether recovery: lock held by pid $_lp"
      return 1
    fi
    rm -rf "$_lock" 2>/dev/null
    mkdir "$_lock" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$_lock/pid" 2>/dev/null
  _now=$(now_int 2>/dev/null || echo 0)
  _n=$(tether_attempts_in_hour "$_now")
  if [ "${_n:-0}" -ge 3 ]; then
    cw_event cpu_action_fail "class=dns_tether pid=$pid action=tether_restart reason=hour_cap"
    log_cw "skip tether recovery: already $_n attempts in the last hour"
    rm -rf "$_lock" 2>/dev/null
    return 1
  fi
  tether_record_attempt "$_now"
  cw_event cpu_recover_start "class=dns_tether pid=$pid"
  log_cw "tether recovery start (dns_tether pid=$pid)"
  _out=$(timeout 45 su 1000 -c '/data/local/tmp/tether.sh stop' 2>&1)
  _rc=$?
  log_cw "tether stop rc=$_rc out=$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"
  if ! wait_ap_changed down 20; then
    cw_event cpu_recover_fail "class=dns_tether pid=$pid stage=stop_ap_still_up"
    log_cw "tether recovery failed: AP still up 10s after stop; not starting"
    rm -rf "$_lock" 2>/dev/null
    return 1
  fi
  _out=$(timeout 45 su 1000 -c '/data/local/tmp/tether.sh start' 2>&1)
  _rc=$?
  log_cw "tether start rc=$_rc out=$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"
  if ! wait_ap_changed up 60; then
    sleep 3
    _out=$(timeout 45 su 1000 -c '/data/local/tmp/tether.sh start' 2>&1)
    _rc=$?
    log_cw "tether start retry rc=$_rc out=$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"
    if ! wait_ap_changed up 60; then
      cw_event cpu_recover_fail "class=dns_tether pid=$pid stage=start_ap_not_up"
      log_cw "tether recovery failed: AP not up 30s after start + retry"
      rm -rf "$_lock" 2>/dev/null
      return 1
    fi
  fi
  if [ -f "$MODDIR/tools/dhcpdns.sh" ]; then
    timeout 20 sh "$MODDIR/tools/dhcpdns.sh" ensure >/dev/null 2>&1
  fi
  cw_event cpu_recover_ok "class=dns_tether pid=$pid"
  log_cw "tether recovery ok (dns_tether pid=$pid)"
  rm -rf "$_lock" 2>/dev/null
  return 0
}

act_tr() {
  local pid="$1" start="$2" _c
  proc_fields_cw "$pid" 2>/dev/null || return 1
  [ "$P_START" = "$start" ] || return 1
  _c=$(cat "$PROC/$pid/comm" 2>/dev/null)
  [ "$_c" = tr ] || return 1
  module_owned "$pid" || return 1
  term_kill_verified "$pid" "$start" || return 1
  cw_event cpu_restart "class=tr pid=$pid action=kill_tr"
  log_cw "killed module-owned tr pid=$pid"
  return 0
}

act_module_shell() {
  local pid="$1" start="$2" cmd="$3" slot
  case "$cmd" in *supervisor.sh*|*cpuwatch.sh*) return 0 ;; esac
  slot=$(supervisor_slot_for_pid "$pid" 2>/dev/null) || slot=""
  if [ -n "$slot" ]; then
    mkdir -p "$SUP_DIR" 2>/dev/null
    printf 'restart %s\n' "$slot" > "$SUP_DIR/cmd.cw.$$" 2>/dev/null \
      && mv -f "$SUP_DIR/cmd.cw.$$" "$SUP_DIR/cmd" 2>/dev/null
    cw_event cpu_restart "class=module_shell pid=$pid slot=$slot action=supervisor_restart"
    log_cw "requested supervisor restart of slot=$slot (pid=$pid)"
    return 0
  fi
  case "$cmd" in *"$MODDIR"/*|*auto_hotspot*) ;; *) return 1 ;; esac
  term_kill_verified "$pid" "$start" || return 1
  cw_event cpu_restart "class=module_shell pid=$pid action=kill_shell"
  log_cw "killed untracked module shell pid=$pid"
  return 0
}

# 处理 awk 吐出来的一个候选（已持续达到阈值）
handle_candidate() {
  local pid="$1" pct="$2" streak="$3" cstart="$4" state="$5" ppid="$6" comm="$7"
  local cmd ppcomm mown diy cls key act cd now _sup
  case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  [ "$pid" = "$$" ] && return 0
  [ "$pid" = "$PPID" ] && return 0
  _sup=$(cat "$SUP_PIDFILE" 2>/dev/null)
  case "$_sup" in ''|*[!0-9]*) ;; *) [ "$pid" = "$_sup" ] && return 0 ;; esac
  proc_fields_cw "$pid" 2>/dev/null || return 0
  [ "$P_START" = "$cstart" ] || return 0
  cmd=""
  [ -r "$PROC/$pid/cmdline" ] && cmd=$(tr '\0' ' ' < "$PROC/$pid/cmdline" 2>/dev/null)
  ppcomm=""
  case "$ppid" in ''|*[!0-9]*|0) ;; *) [ -r "$PROC/$ppid/comm" ] && ppcomm=$(cat "$PROC/$ppid/comm" 2>/dev/null) ;; esac
  mown=0
  if [ "$comm" = tr ]; then module_owned "$pid" && mown=1; fi
  diy=0
  [ -f /data/local/tmp/auto_hotspot.diy ] && diy=1
  cls=$(classify_proc "$comm" "$cmd" "$ppcomm" "$mown" "$diy")
  case "$cls" in
    dns5353|dns5354|dns_tether) key="$cls" ;;
    tr) key="tr.$pid.$cstart" ;;
    module_shell) key="shell.$pid.$cstart" ;;
    protected) key="protected" ;;
    *) key="unknown.$pid.$cstart" ;;
  esac
  cd=$(cooldown_for_class "$cls")
  now=$(now_int 2>/dev/null || echo 0)
  cooldown_allow "$key" "$cd" "$now" || return 0
  act=$(action_for_class "$cls")
  cw_event cpu_high "pid=$pid comm=$comm class=$cls pct=$pct n=$streak action=$act"
  log_cw "cpu_high pid=$pid comm=$comm class=$cls pct=$pct n=$streak action=$act"
  case "$cls" in
    dns5353) act_dns5353 "$pid" "$cstart" ;;
    dns5354) act_dns5354 "$pid" "$cstart" "$cmd" ;;
    dns_tether) act_dns_tether "$pid" "$cstart" ;;
    tr) act_tr "$pid" "$cstart" ;;
    module_shell) act_module_shell "$pid" "$cstart" "$cmd" ;;
    *) : ;;
  esac
  return 0
}

# ---------------- 主循环 ----------------

run_cw() {
  local _t=0 _line _f _v _now
  load_cfg
  HZ=$(get_hz)
  mkdir -p "$STATE_DIR" 2>/dev/null
  # 上一次启动留下的冷却时间戳可能是更大的 uptime（重启后）→ 清掉
  _now=$(now_int 2>/dev/null || echo 0)
  for _f in "$STATE_DIR"/cool.*; do
    [ -f "$_f" ] || continue
    _v=$(cat "$_f" 2>/dev/null)
    case "$_v" in ''|*[!0-9]*) rm -f "$_f" ;; *) [ "$_v" -gt "$_now" ] && rm -f "$_f" ;; esac
  done
  if [ -f "$STATE_DIR/tether.attempts" ]; then
    while read -r _line; do
      case "$_line" in ''|*[!0-9]*) continue ;; esac
      [ "$_line" -gt "$_now" ] && rm -f "$STATE_DIR/tether.attempts" && break
    done < "$STATE_DIR/tether.attempts"
  fi
  rm -f "${STATE_DIR}/tether.recover/pid" 2>/dev/null
  rmdir "$STATE_DIR/tether.recover" 2>/dev/null
  trap 'rm -f "$CAND" "${PREV}.$$.tmp" 2>/dev/null; exit 0' TERM INT HUP
  log_cw "started (interval=${CPU_SAMPLE_IV}s samples=${CPU_SAMPLES} high=${CPU_HIGH_PCT}% grace=${CPU_GRACE}s cooldown=${CPU_COOLDOWN}s)"
  while :; do
    if [ $((_t % 30)) -eq 0 ]; then load_cfg; HZ=$(get_hz); fi
    if [ "${CPU_WATCH:-1}" = 1 ]; then
      if sample_once; then
        while read -r c_pid c_pct c_streak c_start c_state c_ppid c_comm; do
          [ -n "$c_pid" ] || continue
          handle_candidate "$c_pid" "$c_pct" "$c_streak" "$c_start" "$c_state" "$c_ppid" "$c_comm"
        done < "$CAND"
      fi
    fi
    _t=$((_t + 1))
    sleep "$CPU_SAMPLE_IV"
  done
}

# ---------------- CLI ----------------

case "${1:-run}" in
  run) run_cw ;;
  once)
    load_cfg
    HZ=$(get_hz)
    if sample_once; then cat "$CAND" 2>/dev/null; exit 0; fi
    exit 1 ;;
  classify)
    shift
    classify_proc "${1:-}" "${2:-}" "${3:-}" "${4:-0}" "${5:-0}"
    printf '\n' ;;
  decide)
    shift
    load_cfg
    printf 'action=%s cooldown=%s\n' "$(action_for_class "${1:-}")" "$(cooldown_for_class "${1:-}")" ;;
  cool)
    shift
    if cooldown_allow "${1:-}" "${2:-0}" "${3:-0}"; then echo allow; exit 0; else echo block; exit 1; fi ;;
  act-dns5354)
    shift
    load_cfg
    act_dns5354 "${1:-}" "${2:-}" "${3:-}" ;;
  *)
    echo "usage: cpuwatch.sh run|once|classify COMM CMDLINE PPID_COMM MODULE_OWNED DIY|decide CLASS|cool KEY COOLDOWN NOW|act-dns5354 PID START CMDLINE" >&2
    exit 2 ;;
esac
