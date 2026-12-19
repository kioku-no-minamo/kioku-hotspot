#!/system/bin/sh
# tools/probe-fail-drill.sh —— 1.97 安全 probe-fail 演练（docs/62）
#
# 默认只读预检；只有 --run 才注入。唯一会做的内核变更（精确 spec、comment 固定/可配）：
#   iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP
# 解除用同一条精确 spec：
#   iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP
# 只丢本机出向 lo→5353 的探针/RTT 查询；不碰入向客户端 DNS/DNAT、不碰其它链、不按链清空、
# 不停止/重启任何进程、不改配置/阈值。trap + detached sleep+delete 双保险。
#
# 用法：
#   sh tools/probe-fail-drill.sh                    # 只读预检（不注入、不改任何东西）
#   sh tools/probe-fail-drill.sh --run              # 预检通过才注入；--seconds 默认 18；--expect 默认 all
#   sh tools/probe-fail-drill.sh --run --expect context --seconds 3   # 短 drill：只验首败 context
#   sh tools/probe-fail-drill.sh --run --seconds 18 --comment ah-drill-probe-fail --events FILE
#   sh tools/probe-fail-drill.sh --help
#
# 退出码：0=期望满足且清理成功；1=期望未满足/超时/恢复或审计失败；
#         2=参数/预检失败；3=清理失败（按输出里的精确 -D 命令人工删除）；
#         信号中断（清理成功后）：129/130/143。

set -u

case "$0" in
  */*) MODDIR=$(cd "${0%/*}/.." && pwd) ;;
  *)   MODDIR=$(cd .. 2>/dev/null && pwd) ;;
esac
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/auto_hotspot
SELF="$MODDIR/tools/probe-fail-drill.sh"

AH_STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
NETMON_DIR=${NETMON_DIR:-/data/local/tmp/ah_net}
STABILITYD_PIDF=${STABILITYD_PIDF:-/data/local/tmp/stabilityd.pid}
PROC=${PROBE_DRILL_PROC:-/proc}
NETCTL_SH=${PROBE_DRILL_NETCTL:-$MODDIR/tools/netctl.sh}
STATE_SH="$MODDIR/tools/state.sh"

COMMENT=ah-drill-probe-fail
HOLD_SECONDS=18
EXPECT=all
EVENTS_OPT=""
RUN_MODE=0
POLL=${PROBE_DRILL_POLL:-0.2}
RECOVER_TIMEOUT=${PROBE_DRILL_RECOVER_TIMEOUT:-25}
SAFETY_GRACE=2

NET_JSON="$AH_STATE_DIR/net.json"
DNS_PIDF="$NETMON_DIR/dns.pid"
DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"
DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"

_tmpbase=${AH_STATE_DIR%/*}
if [ -z "$_tmpbase" ] || [ "$_tmpbase" = "$AH_STATE_DIR" ]; then _tmpbase=/tmp; fi
DRILL_TMP=$_tmpbase
DRILL_LOCK="$DRILL_TMP/ah_probe_fail_drill.lock.d"
CLEANUP_LOG="$DRILL_TMP/ah_probe_fail_drill_cleanup.log"

# ---- 运行时状态 ----
PF_FAILS=0
HAVE_IPT=0
EVENTS_MODE=auto
EVENTS_PRIMARY=""
EV0_FAIL=0; EV0_CTX=0; EV0_HINT=0; EV0_RESTART=0; EV0_UPFB=0; EV0_OK=0
NEW_FAIL=0; NEW_CTX=0; NEW_HINT=0; NEW_RESTART=0; NEW_UPFB=0; NEW_OK=0
EXP_CTX_OK=0; EXP_RESTART_OK=0; EXP_UPFB_OK=0; EXPECT_OK=0
RECOVERY_OK=0; AUDIT_OK=0; PID_OK=0
PID_CHANGED=no
DNS_PID_BEFORE=""; DNS_PID_AFTER=""; DNS_PROBE_AFTER=""
CTX_RECVQ_LAST="-"; CTX_RECVQ_MIN="-"; CTX_RECVQ_MAX="-"
CTX_PID_LAST="-"; CTX_STATE_LAST="-"; CTX_WCHAN_LAST="-"
RUN_START_TS=0; HOLD_ACTUAL=0; RECOVERY_ELAPSED=0; ELAPSED_S=""
EARLY_RELEASE=no
INJECT_ATTEMPTED=0; RULE_ADDED=0; CLEANUP_DONE=0; CLEANUP_OK=1
CLEANUP_MSG=""; RULE_COUNT_AFTER="-"
DETACHED_PID=""
LOCK_HELD=0
RUN_MODE=0; PREFLIGHT_OK=0; SUMMARY_PRINTED=0
AUDIT_TEXT="not_run"; AUDIT_DETAIL=""

usage() {
  cat <<'EOF'
用法: sh tools/probe-fail-drill.sh [选项]
  （无选项）        只读预检：root / iptables / 现有规则 / dns pid 与上游 / stabilityd /
                    net.json / dns.force_fb / netctl audit / events / 事件基线；不注入。
  --run             预检通过后注入一条 OUTPUT -o lo -p udp --dport 5353 + comment 的 DROP 规则；
                    期望事件满足后或 --seconds 到时立即精确删除，并等恢复、断言规则数 0 /
                    dns_probe=ok / audit in sync，打印摘要。
  --seconds N       注入持有上限（秒，3..60，默认 18）。期望事件提前满足会提前解除。
  --comment NAME    规则 comment（默认 ah-drill-probe-fail；只允许 [A-Za-z0-9_.:-]，≤64）。
  --events FILE     事件 JSONL（可绝对/相对路径；必须存在）。默认自动：今天有则今天，
                    否则 AH_STATE_DIR 下最近一天的 events-*.jsonl。
  --expect MODE     context | restart | fallback | all（默认 all）。
                      context  = 新增 dns_probe_fail + dns_probe_fail_context
                      restart  = context + dns_probe_restart + dns.pid 变化（新 pid）
                      fallback = context + dns_upstream_fallback + dns.pid 变化
                      all      = context + restart + fallback（以上全部）
                    任何模式都要求：新增 dns_probe_ok、最终 dns_probe=ok、audit in sync、规则数 0。
  -h, --help        本帮助

安全边界：只允许 OUTPUT -o lo -p udp --dport 5353 + comment 这一条 DROP；绝不碰入向客户端/
DNAT/其它链，不按链清空，不停止/重启任何进程，不改配置/阈值；已有同 comment（或任何 lo→5353
DROP）规则时拒绝注入。不提供保留规则的选项。
清理：trap EXIT/INT/TERM/HUP 用精确 -D（-w 5）；另有 detached sleep+delete 兜底（脚本被
kill -9 时也会在 --seconds+2s 内按同一精确 spec 删除）。结束时断言同 comment OUTPUT 规则数 0。

退出码：0=期望满足且清理成功；1=期望未满足/超时/恢复或审计失败；2=参数/预检失败；
        3=清理失败（紧急；按输出里的精确 -D 命令人工删除）；信号中断（清理成功后）：129/130/143。

环境变量（离线测试/调参）：AH_STATE_DIR / NETMON_DIR / STABILITYD_PIDF /
  PROBE_DRILL_NETCTL / PROBE_DRILL_PROC / PROBE_DRILL_POLL / PROBE_DRILL_RECOVER_TIMEOUT。
EOF
}

_valid_comment() {
  case "${1:-}" in ''|*[!A-Za-z0-9_.:-]*) return 1 ;; esac
  [ "${#1}" -le 64 ] || return 1
  return 0
}

die_arg() {
  printf '!! 参数错误: %s\n' "$1" >&2
  printf '   用 --help 查看用法。\n' >&2
  exit 2
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --run) RUN_MODE=1; shift ;;
      --seconds)
        [ "$#" -ge 2 ] || die_arg "--seconds 需要参数"
        HOLD_SECONDS=$2; shift 2 ;;
      --seconds=*) HOLD_SECONDS=${1#--seconds=}; shift ;;
      --comment)
        [ "$#" -ge 2 ] || die_arg "--comment 需要参数"
        COMMENT=$2; shift 2 ;;
      --comment=*) COMMENT=${1#--comment=}; shift ;;
      --events)
        [ "$#" -ge 2 ] || die_arg "--events 需要文件路径"
        EVENTS_OPT=$2; shift 2 ;;
      --events=*) EVENTS_OPT=${1#--events=}; shift ;;
      --expect)
        [ "$#" -ge 2 ] || die_arg "--expect 需要参数"
        EXPECT=$2; shift 2 ;;
      --expect=*) EXPECT=${1#--expect=}; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die_arg "未知选项: $1" ;;
      *) die_arg "不接受的参数: $1" ;;
    esac
  done
  case "$HOLD_SECONDS" in
    ''|*[!0-9]*|0?*) die_arg "--seconds 必须是 3..60 的整数（当前: ${HOLD_SECONDS:-空}）" ;;
  esac
  if [ "$HOLD_SECONDS" -lt 3 ] || [ "$HOLD_SECONDS" -gt 60 ]; then
    die_arg "--seconds 超出范围 3..60（当前: $HOLD_SECONDS）"
  fi
  case "$EXPECT" in
    context|restart|fallback|all) ;;
    *) die_arg "--expect 只能是 context|restart|fallback|all（当前: ${EXPECT:-空}）" ;;
  esac
  _valid_comment "$COMMENT" || die_arg "--comment 只允许 [A-Za-z0-9_.:-] 且 ≤64 字符（当前: ${COMMENT:-空}）"
  if [ -n "$EVENTS_OPT" ]; then
    case "$EVENTS_OPT" in *'
'*) die_arg "--events 路径不能含换行" ;; esac
  fi
  case "$POLL" in ''|*[!0-9.]*|.*|*.|*..*) POLL=0.2 ;; esac
  case "$RECOVER_TIMEOUT" in ''|*[!0-9]*) RECOVER_TIMEOUT=25 ;; esac
  [ "$RECOVER_TIMEOUT" -ge 1 ] || RECOVER_TIMEOUT=25
  return 0
}

# ---- 规则/事件纯读取 ----
count_comment_stdin() { # $1=comment；stdin=iptables -S 行
  awk -v c="$1" '{
    for (i = 1; i <= NF; i++) {
      if ($i == "--comment") {
        v = $(i + 1)
        gsub(/^"|"$/, "", v)
        if (v == c) n++
        break
      }
    }
  } END { print n + 0 }'
}

count_drop_stdin() { # stdin=iptables -S OUTPUT 行
  awk '($0 ~ /-o lo/ && $0 ~ /--dport 5353/ && $0 ~ /-j DROP/) { n++ } END { print n + 0 }'
}

rule_count_output() { # [$1=comment]；失败返回非 0、无输出
  local c="${1:-$COMMENT}" out
  out=$(iptables -w 5 -S OUTPUT 2>/dev/null) || return 1
  printf '%s\n' "$out" | count_comment_stdin "$c"
}

rule_count_filter() { # [$1=comment]；整个 filter 表
  local c="${1:-$COMMENT}" out
  out=$(iptables -w 5 -S 2>/dev/null) || return 1
  printf '%s\n' "$out" | count_comment_stdin "$c"
}

resolve_events() {
  local today latest
  if [ -n "$EVENTS_OPT" ]; then
    EVENTS_MODE=explicit
    EVENTS_PRIMARY=$EVENTS_OPT
    if [ ! -f "$EVENTS_PRIMARY" ] || [ ! -r "$EVENTS_PRIMARY" ]; then
      pf_fail "--events 文件不存在或不可读: $EVENTS_PRIMARY"
    fi
    return 0
  fi
  EVENTS_MODE=auto
  today="$AH_STATE_DIR/events-$(date +%Y-%m-%d).jsonl"
  if [ -f "$today" ]; then
    EVENTS_PRIMARY=$today
    return 0
  fi
  latest=$(ls -1 "$AH_STATE_DIR"/events-*.jsonl 2>/dev/null | sort | tail -n 1)
  if [ -n "$latest" ]; then EVENTS_PRIMARY=$latest; else EVENTS_PRIMARY=$today; fi
  return 0
}

count_events() { # 输出: fail ctx hint restart upstream_fallback ok
  if [ "$EVENTS_MODE" = explicit ]; then
    if [ -f "$EVENTS_PRIMARY" ]; then cat "$EVENTS_PRIMARY" 2>/dev/null; fi
  else
    cat "$AH_STATE_DIR"/events-*.jsonl 2>/dev/null
  fi | awk '
    {
      if (index($0, "\"event\":\"dns_probe_fail\"") > 0) fail++
      else if (index($0, "\"event\":\"dns_probe_fail_context\"") > 0) ctx++
      else if (index($0, "\"event\":\"dns_probe_fallback\"") > 0) hint++
      else if (index($0, "\"event\":\"dns_probe_restart\"") > 0) restart++
      else if (index($0, "\"event\":\"dns_upstream_fallback\"") > 0) upfb++
      else if (index($0, "\"event\":\"dns_probe_ok\"") > 0) ok++
    }
    END { printf "%d %d %d %d %d %d\n", fail + 0, ctx + 0, hint + 0, restart + 0, upfb + 0, ok + 0 }'
}

latest_event_ts() { # $1=event；返回最新 ts（没有/坏 → 0）
  if [ "$EVENTS_MODE" = explicit ]; then
    if [ -f "$EVENTS_PRIMARY" ]; then cat "$EVENTS_PRIMARY" 2>/dev/null; fi
  else
    cat "$AH_STATE_DIR"/events-*.jsonl 2>/dev/null
  fi | awk -v ev="$1" '
    index($0, "\"event\":\"" ev "\"") > 0 {
      if (match($0, /"ts":[0-9]+/)) {
        t = substr($0, RSTART + 5, RLENGTH - 5) + 0
        if (t > mx) mx = t
      }
    }
    END { print mx + 0 }'
}

snapshot_before_events() {
  set -- $(count_events)
  EV0_FAIL=${1:-0}; EV0_CTX=${2:-0}; EV0_HINT=${3:-0}
  EV0_RESTART=${4:-0}; EV0_UPFB=${5:-0}; EV0_OK=${6:-0}
  return 0
}

refresh_new() {
  set -- $(count_events)
  NEW_FAIL=$(( ${1:-0} - EV0_FAIL )); [ "$NEW_FAIL" -ge 0 ] || NEW_FAIL=0
  NEW_CTX=$(( ${2:-0} - EV0_CTX )); [ "$NEW_CTX" -ge 0 ] || NEW_CTX=0
  NEW_HINT=$(( ${3:-0} - EV0_HINT )); [ "$NEW_HINT" -ge 0 ] || NEW_HINT=0
  NEW_RESTART=$(( ${4:-0} - EV0_RESTART )); [ "$NEW_RESTART" -ge 0 ] || NEW_RESTART=0
  NEW_UPFB=$(( ${5:-0} - EV0_UPFB )); [ "$NEW_UPFB" -ge 0 ] || NEW_UPFB=0
  NEW_OK=$(( ${6:-0} - EV0_OK )); [ "$NEW_OK" -ge 0 ] || NEW_OK=0
  return 0
}

new_ctx_lines() { # 输出本次演练新增的 dns_probe_fail_context 原始行
  if [ "$EVENTS_MODE" = explicit ]; then
    if [ -f "$EVENTS_PRIMARY" ]; then cat "$EVENTS_PRIMARY" 2>/dev/null; fi
  else
    cat "$AH_STATE_DIR"/events-*.jsonl 2>/dev/null
  fi | awk -v skip="$EV0_CTX" '
    index($0, "\"event\":\"dns_probe_fail_context\"") > 0 { n++; if (n > skip) print }'
}

parse_new_ctx() {
  local out
  out=$(new_ctx_lines | awk '
    {
      got = 1
      if (match($0, / recvq=[^ ]+/)) {
        v = substr($0, RSTART + 7, RLENGTH - 7)
        lastq = v
        if (v ~ /^[0-9]+$/) {
          if (!nq++) { minq = v; maxq = v }
          if (v + 0 < minq + 0) minq = v
          if (v + 0 > maxq + 0) maxq = v
        }
      }
      if (match($0, / pid=[^ ]+/)) lastpid = substr($0, RSTART + 5, RLENGTH - 5)
      if (match($0, / state=[^ ]+/)) laststate = substr($0, RSTART + 7, RLENGTH - 7)
      if (match($0, / wchan=[^ "\\]+/)) lastw = substr($0, RSTART + 7, RLENGTH - 7)
    }
    END {
      if (!got) { print "- |- |- |- |- |-"; exit }
      if (lastq == "") lastq = "-"
      if (minq == "") minq = "-"
      if (maxq == "") maxq = "-"
      if (lastpid == "") lastpid = "-"
      if (laststate == "") laststate = "-"
      if (lastw == "") lastw = "-"
      printf "%s|%s|%s|%s|%s|%s\n", lastq, minq, maxq, lastpid, laststate, lastw
    }')
  case "$out" in
    *'|'*'|'*'|'*'|'*'|'*) ;;
    *) out="-|-|-|-|-|-" ;;
  esac
  IFS='|' read -r CTX_RECVQ_LAST CTX_RECVQ_MIN CTX_RECVQ_MAX CTX_PID_LAST CTX_STATE_LAST CTX_WCHAN_LAST <<EOF
$out
EOF
  [ -n "${CTX_RECVQ_LAST:-}" ] || CTX_RECVQ_LAST=-
  [ -n "${CTX_RECVQ_MIN:-}" ] || CTX_RECVQ_MIN=-
  [ -n "${CTX_RECVQ_MAX:-}" ] || CTX_RECVQ_MAX=-
  [ -n "${CTX_PID_LAST:-}" ] || CTX_PID_LAST=-
  [ -n "${CTX_STATE_LAST:-}" ] || CTX_STATE_LAST=-
  [ -n "${CTX_WCHAN_LAST:-}" ] || CTX_WCHAN_LAST=-
  return 0
}

# ---- 锁（--run 单实例；mkdir + pid 存活清理）----
acquire_lock() {
  local op=""
  if ! mkdir "$DRILL_LOCK" 2>/dev/null; then
    op=$(cat "$DRILL_LOCK/pid" 2>/dev/null)
    if [ -n "$op" ] && ! kill -0 "$op" 2>/dev/null; then
      rm -f "$DRILL_LOCK/pid" 2>/dev/null
      rmdir "$DRILL_LOCK" 2>/dev/null
      mkdir "$DRILL_LOCK" 2>/dev/null || { echo "!! 无法获取锁目录: $DRILL_LOCK" >&2; return 1; }
    else
      echo "!! 另一个 probe-fail drill 正在运行（$DRILL_LOCK，pid=${op:-?}）；本次不运行" >&2
      return 1
    fi
  fi
  printf '%s\n' "$$" > "$DRILL_LOCK/pid" 2>/dev/null
  LOCK_HELD=1
  return 0
}

release_lock() {
  if [ "$LOCK_HELD" = 1 ] && [ -n "$DRILL_LOCK" ]; then
    rm -f "$DRILL_LOCK/pid" 2>/dev/null
    rmdir "$DRILL_LOCK" 2>/dev/null
    LOCK_HELD=0
  fi
  return 0
}

# ---- 预检（纯只读）----
pf_fail() {
  PF_FAILS=$((PF_FAILS + 1))
  printf '  ✗ %s\n' "$1"
}

preflight() {
  local uid cmd have_ipt=0 out rc last sd_pid dns_pid cmdline up now ff wr req _laststart
  local n_comment n_all n_drop aout arc async alast
  PF_FAILS=0
  have_ipt=0
  echo "== probe-fail drill 预检（只读；未注入）=="
  echo "  · 模块: $MODDIR"
  if [ "$RUN_MODE" = 1 ]; then
    echo "  · 参数: run=yes seconds=$HOLD_SECONDS comment=$COMMENT expect=$EXPECT"
  else
    echo "  · 参数: run=no（只读预检）seconds=$HOLD_SECONDS comment=$COMMENT expect=$EXPECT"
  fi

  for cmd in awk date sleep id; do
    command -v "$cmd" >/dev/null 2>&1 || pf_fail "缺命令: $cmd"
  done
  uid=""
  if command -v id >/dev/null 2>&1; then uid=$(id -u 2>/dev/null); fi
  case "$uid" in
    0) echo "  · 权限: uid=0（root ok）" ;;
    '') pf_fail "无法确认 root（id -u 为空）" ;;
    *) pf_fail "需要 root 才能检查 iptables / 注入（当前 uid=$uid；请用 su -c 运行）" ;;
  esac
  if command -v iptables >/dev/null 2>&1; then
    have_ipt=1
    HAVE_IPT=1
    echo "  · iptables: $(command -v iptables)"
  else
    HAVE_IPT=0
    pf_fail "缺 iptables 命令"
  fi

  if [ -f "$STATE_SH" ]; then
    . "$STATE_SH"
  else
    pf_fail "缺 $STATE_SH（模块目录不对？）"
  fi
  resolve_events

  if [ ! -f "$NET_JSON" ]; then
    pf_fail "缺 net.json: $NET_JSON（模块在运行吗？）"
  elif command -v state_get >/dev/null 2>&1; then
    local _probe _fo _df _up _vpn
    _probe=$(state_get "$NET_JSON" dns_probe 2>/dev/null)
    _fo=$(state_get "$NET_JSON" fail_open 2>/dev/null)
    _df=$(state_get "$NET_JSON" dns_failover 2>/dev/null)
    _up=$(state_get "$NET_JSON" dns_up 2>/dev/null)
    _vpn=$(state_get "$NET_JSON" vpn 2>/dev/null)
    echo "  · net.json: vpn=${_vpn:--} dns_probe=${_probe:--} dns_failover=${_df:--} fail_open=${_fo:--} dns_up=${_up:--}"
    [ "$_probe" = ok ] || pf_fail "net.json dns_probe=${_probe:--}（期望 ok；基线未恢复，先修复再演练）"
    [ "$_fo" = 0 ] || pf_fail "net.json fail_open=${_fo:--}（期望 0；fail-open 中不演练）"
    [ "$_df" = 0 ] || pf_fail "net.json dns_failover=${_df:--}（期望 0；已有 hint/failover 状态）"
  fi

  sd_pid=$(cat "$STABILITYD_PIDF" 2>/dev/null | tr -d ' \r\n')
  case "$sd_pid" in
    ''|*[!0-9]*|0) pf_fail "stabilityd pid 缺失/非法（$STABILITYD_PIDF=${sd_pid:-空}）；stabilityd 在运行吗？" ;;
    *) if kill -0 "$sd_pid" 2>/dev/null; then
         echo "  · stabilityd: pid=$sd_pid（alive）"
       else
         pf_fail "stabilityd pid=$sd_pid 不存活（stabilityd 未运行？）"
       fi ;;
  esac

  dns_pid=$(cat "$DNS_PIDF" 2>/dev/null | tr -d ' \r\n')
  DNS_PID_BEFORE=""
  up="-"
  case "$dns_pid" in
    ''|*[!0-9]*|0) pf_fail "dns pid 缺失/非法（$DNS_PIDF=${dns_pid:-空}）；5353 dnsmasq 在运行吗？" ;;
    *)
      if ! kill -0 "$dns_pid" 2>/dev/null; then
        pf_fail "dns pid=$dns_pid 不存活（5353 dnsmasq 未运行？）"
      else
        DNS_PID_BEFORE=$dns_pid
        if [ -r "$PROC/$dns_pid/cmdline" ]; then
          cmdline=$(tr '\0' ' ' < "$PROC/$dns_pid/cmdline" 2>/dev/null)
          case "$cmdline" in
            *dnsmasq*--port=5353*) ;;
            *) pf_fail "dns.pid=$dns_pid 不是 5353 dnsmasq（cmdline: $(printf '%s' "$cmdline" | awk '{ print substr($0, 1, 120) }')）" ;;
          esac
          up=$(tr '\0' '\n' < "$PROC/$dns_pid/cmdline" 2>/dev/null | awk -F= '/^--server=[0-9]/{ print $2 }' | tr '\n' ' ')
          up=${up% }
          [ -n "$up" ] || up="-"
        else
          echo "  ! 读不到 $PROC/$dns_pid/cmdline（权限/SELinux？）→ 跳过 cmdline 校验与上游展示"
        fi
        echo "  · dns pid: $dns_pid（alive）；当前默认上游(cmdline): $up"
      fi ;;
  esac

  now=$(date +%s)
  _laststart=$(latest_event_ts dns_proxy_start)
  case "$_laststart" in ''|*[!0-9]*) _laststart=0 ;; esac
  if [ "$_laststart" -gt 0 ] && [ $((now - _laststart)) -lt 10 ]; then
    pf_fail "最近 10s 内刚有 dns_proxy_start（age=$((now - _laststart))s；可能在重启宽限期）→ 稍后重试"
  elif [ "$_laststart" -gt 0 ]; then
    echo "  · 最近 dns_proxy_start: ts=$_laststart（age=$((now - _laststart))s）"
  fi
  ff=$(cat "$DNS_FORCE_FB" 2>/dev/null | tr -d ' \r\n')
  case "$ff" in
    ''|*[!0-9]*) echo "  · dns.force_fb: ${ff:-无}（无/非数字，按过期处理）" ;;
    *) if [ "$ff" -gt "$now" ]; then
         pf_fail "dns.force_fb=$ff 未过期（上游 fallback 中，剩 $((ff - now))s；等过期后再演练）"
       else
         echo "  · dns.force_fb: $ff（已过期）"
       fi ;;
  esac
  wr=$(cat "$DNS_WATCH_RESTART" 2>/dev/null | tr -d ' \r\n')
  case "$wr" in
    ''|*[!0-9]*) echo "  · dns.watch_restart: ${wr:-无}" ;;
    *) if [ $((now - wr)) -lt 4 ]; then
         pf_fail "看门狗刚重启过（now-watch_restart=$((now - wr))s < 4s）；稍后重试"
       else
         echo "  · dns.watch_restart: $wr（已超过 4s 忽略窗口）"
       fi ;;
  esac
  req=$(cat "$DNS_RESTART_REQ" 2>/dev/null | tr -d ' \r\n')
  case "$req" in
    ''|*[!0-9]*) echo "  · dns.restart_req: ${req:-无}" ;;
    *) if [ $((now - req)) -lt 3 ]; then
         pf_fail "3s 内已有重启请求（dns.restart_req=$req）；稍后重试"
       else
         echo "  · dns.restart_req: $req（已超过 3s claim 窗口）"
       fi ;;
  esac

  if [ "$have_ipt" = 1 ] && [ "$uid" = 0 ]; then
    out=$(iptables -w 5 -S OUTPUT 2>&1); rc=$?
    if [ "$rc" != 0 ]; then
      last=$(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')
      pf_fail "iptables -w 5 -S OUTPUT 失败 rc=$rc: ${last:-无输出}"
    else
      n_comment=$(printf '%s\n' "$out" | count_comment_stdin "$COMMENT")
      n_drop=$(printf '%s\n' "$out" | count_drop_stdin)
      echo "  · OUTPUT 规则: 同 comment=$COMMENT $n_comment 条；lo→5353 DROP（任意 comment）$n_drop 条"
      if [ "$n_comment" -gt 0 ]; then
        pf_fail "已有同 comment=$COMMENT 的 OUTPUT 规则（$n_comment 条）→ 拒绝注入；确认后精确删除：iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment $COMMENT -j DROP"
        printf '%s\n' "$out" | awk -v c="$COMMENT" 'index($0, c) > 0 { print "      | " $0 }'
      fi
      if [ "$n_drop" -gt 0 ]; then
        pf_fail "已有丢 lo→5353 的 OUTPUT DROP 规则（$n_drop 条，可能来自其它 comment/旧演练）→ 拒绝注入；先确认并清理"
        printf '%s\n' "$out" | awk '($0 ~ /-o lo/ && $0 ~ /--dport 5353/ && $0 ~ /-j DROP/) { print "      | " $0 }'
      fi
    fi
    aout=$(iptables -w 5 -S 2>&1); arc=$?
    if [ "$arc" != 0 ]; then
      last=$(printf '%s\n' "$aout" | awk 'NF { l = $0 } END { print l }')
      pf_fail "iptables -w 5 -S 失败 rc=$arc: ${last:-无输出}"
    else
      n_all=$(printf '%s\n' "$aout" | count_comment_stdin "$COMMENT")
      if [ "$n_all" -gt 0 ] && [ "${n_comment:-0}" = 0 ]; then
        pf_fail "同 comment=$COMMENT 的规则存在于 OUTPUT 之外的链（filter 共 $n_all 条）→ 拒绝注入；先确认/清理"
        printf '%s\n' "$aout" | awk -v c="$COMMENT" 'index($0, c) > 0 { print "      | " $0 }'
      fi
    fi
  else
    echo "  · OUTPUT 规则: 跳过（需要 root + iptables）"
  fi

  if [ "$uid" = 0 ] && [ "$have_ipt" = 1 ]; then
    if [ ! -f "$NETCTL_SH" ]; then
      pf_fail "缺 netctl.sh: $NETCTL_SH"
    else
      aout=$(sh "$NETCTL_SH" audit 2>&1); arc=$?
      alast=$(printf '%s\n' "$aout" | awk 'NF { l = $0 } END { print l }')
      async=0
      case "$aout" in *"in sync"*) async=1 ;; esac
      if [ "$arc" = 0 ] && [ "$async" = 1 ]; then
        echo "  · netctl audit: in sync"
      else
        pf_fail "netctl audit 未通过（rc=$arc）：${alast:-无输出}；先修复基线再演练"
      fi
    fi
  else
    echo "  · netctl audit: 跳过（需要 root + iptables）"
  fi

  if [ "$EVENTS_MODE" = explicit ]; then
    echo "  · events: $EVENTS_PRIMARY（--events 指定）"
  else
    echo "  · events: $EVENTS_PRIMARY（自动：今天存在用今天，否则最近一天）"
  fi
  snapshot_before_events
  echo "  · 事件基线: fail=$EV0_FAIL context=$EV0_CTX hint=$EV0_HINT restart=$EV0_RESTART upstream_fallback=$EV0_UPFB ok=$EV0_OK"

  if [ "$EXPECT" = all ] && [ "$HOLD_SECONDS" -lt 12 ]; then
    echo "  ! --expect all 走完 x2 重启 + x3 上游 fallback 通常要 ~12s 以上；--seconds $HOLD_SECONDS 可能不足（默认 18）"
  fi
  echo
  if [ "$PF_FAILS" = 0 ]; then
    echo "预检结果: PASS（只读；未注入）"
    return 0
  fi
  echo "预检结果: FAIL（$PF_FAILS 项；拒绝注入）"
  return 1
}

# ---- 清理（精确 -D；可被 trap / 主流程 / detached worker 各自调用）----
cleanup_rule() {
  local n rc i=0 out rc2
  CLEANUP_DONE=1
  if [ "$INJECT_ATTEMPTED" != 1 ] && [ "$RULE_ADDED" != 1 ]; then
    CLEANUP_OK=1
    RULE_COUNT_AFTER=0
    return 0
  fi
  n=$(rule_count_output); rc=$?
  if [ "$rc" != 0 ]; then
    CLEANUP_OK=0
    RULE_COUNT_AFTER=ERR
    CLEANUP_MSG="无法读取 OUTPUT 规则（iptables -w 5 -S OUTPUT rc=$rc）"
    return 1
  fi
  while [ "$n" != 0 ] && [ "$i" -lt 5 ]; do
    i=$((i + 1))
    out=$(iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP 2>&1); rc=$?
    printf '%s main: delete attempt %s rc=%s %s\n' "$(date +%s)" "$i" "$rc" "$out" >> "$CLEANUP_LOG" 2>/dev/null
    n=$(rule_count_output); rc2=$?
    if [ "$rc2" != 0 ]; then
      CLEANUP_OK=0
      RULE_COUNT_AFTER=ERR
      CLEANUP_MSG="删除后无法读取 OUTPUT 规则（rc=$rc2）"
      return 1
    fi
    [ "$n" = 0 ] && break
    sleep 0.2 2>/dev/null || sleep 1
  done
  RULE_COUNT_AFTER=$n
  if [ "$n" = 0 ]; then
    CLEANUP_OK=1
    if [ -n "$DETACHED_PID" ]; then
      kill "$DETACHED_PID" 2>/dev/null
      DETACHED_PID=""
    fi
    return 0
  fi
  CLEANUP_OK=0
  CLEANUP_MSG="同 comment=$COMMENT 的 OUTPUT 规则仍有 $n 条"
  return 1
}

spawn_safety_cleanup() {
  local delay=$((HOLD_SECONDS + SAFETY_GRACE))
  : >> "$CLEANUP_LOG" 2>/dev/null || :
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$SELF" --cleanup-worker "$delay" "$COMMENT" </dev/null >>"$CLEANUP_LOG" 2>&1 &
  else
    ( exec sh "$SELF" --cleanup-worker "$delay" "$COMMENT" ) </dev/null >>"$CLEANUP_LOG" 2>&1 &
  fi
  DETACHED_PID=$!
  return 0
}

cleanup_worker_delete() {
  local c="$1" n rc i=0 out
  n=$(rule_count_output "$c"); rc=$?
  if [ "$rc" != 0 ]; then
    echo "!! cleanup-worker: iptables -w 5 -S OUTPUT 失败（rc=$rc）"
    return 1
  fi
  while [ "$n" != 0 ] && [ "$i" -lt 3 ]; do
    i=$((i + 1))
    out=$(iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment "$c" -j DROP 2>&1); rc=$?
    echo "cleanup-worker: delete attempt $i rc=$rc${out:+ out=$out}"
    n=$(rule_count_output "$c") || { echo "!! cleanup-worker: 计数失败"; return 1; }
    [ "$n" = 0 ] && break
    sleep 0.2 2>/dev/null || sleep 1
  done
  if [ "$n" = 0 ]; then
    echo "cleanup-worker: rule count 0 (clean)"
    return 0
  fi
  echo "!! cleanup-worker: 规则仍存在 count=$n；人工执行: iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment $c -j DROP"
  return 1
}

cleanup_worker_main() {
  local delay="${1:-}" comment="${2:-}"
  case "$delay" in ''|*[!0-9]*) echo "cleanup-worker: bad delay [$delay]" >&2; return 2 ;; esac
  if [ "$delay" -lt 1 ] || [ "$delay" -gt 120 ]; then
    echo "cleanup-worker: delay out of range [$delay]" >&2
    return 2
  fi
  _valid_comment "$comment" || { echo "cleanup-worker: bad comment [$comment]" >&2; return 2; }
  trap '' HUP
  printf '%s cleanup-worker: armed delay=%ss comment=%s\n' "$(date +%s)" "$delay" "$comment"
  sleep "$delay" 2>/dev/null || sleep "$delay"
  printf '%s cleanup-worker: deadline reached -> exact delete comment=%s\n' "$(date +%s)" "$comment"
  cleanup_worker_delete "$comment"
}

# ---- 期望/等待 ----
expect_met() {
  [ "$NEW_FAIL" -ge 1 ] || return 1
  [ "$NEW_CTX" -ge 1 ] || return 1
  case "$EXPECT" in
    context) return 0 ;;
    restart) [ "$NEW_RESTART" -ge 1 ] ;;
    fallback) [ "$NEW_UPFB" -ge 1 ] ;;
    all) [ "$NEW_RESTART" -ge 1 ] && [ "$NEW_UPFB" -ge 1 ] ;;
    *) return 1 ;;
  esac
}

evaluate_expect() {
  refresh_new
  EXP_CTX_OK=0; EXP_RESTART_OK=0; EXP_UPFB_OK=0; EXPECT_OK=0
  if [ "$NEW_FAIL" -ge 1 ] && [ "$NEW_CTX" -ge 1 ]; then EXP_CTX_OK=1; fi
  if [ "$NEW_RESTART" -ge 1 ]; then EXP_RESTART_OK=1; fi
  if [ "$NEW_UPFB" -ge 1 ]; then EXP_UPFB_OK=1; fi
  case "$EXPECT" in
    context) [ "$EXP_CTX_OK" = 1 ] && EXPECT_OK=1 ;;
    restart) [ "$EXP_CTX_OK" = 1 ] && [ "$EXP_RESTART_OK" = 1 ] && EXPECT_OK=1 ;;
    fallback) [ "$EXP_CTX_OK" = 1 ] && [ "$EXP_UPFB_OK" = 1 ] && EXPECT_OK=1 ;;
    all) [ "$EXP_CTX_OK" = 1 ] && [ "$EXP_RESTART_OK" = 1 ] && [ "$EXP_UPFB_OK" = 1 ] && EXPECT_OK=1 ;;
  esac
  parse_new_ctx
  return 0
}

hold_loop() {
  local start now elapsed reason=""
  HOLD_START=$(date +%s)
  start=$HOLD_START
  EARLY_RELEASE=no
  while :; do
    refresh_new
    now=$(date +%s)
    elapsed=$((now - start))
    if expect_met; then
      EARLY_RELEASE=yes
      reason=met
      break
    fi
    if [ "$elapsed" -ge "$HOLD_SECONDS" ]; then
      reason=timeout
      break
    fi
    sleep "$POLL" 2>/dev/null || sleep 1
  done
  HOLD_ACTUAL=$(( $(date +%s) - start ))
  [ "$HOLD_ACTUAL" -ge 0 ] 2>/dev/null || HOLD_ACTUAL=0
  HOLD_REASON=$reason
  return 0
}

wait_recovery() {
  local start deadline now
  start=$(date +%s)
  deadline=$((start + RECOVER_TIMEOUT))
  RECOVERY_OK=0
  while :; do
    refresh_new
    if [ "$NEW_OK" -ge 1 ]; then
      DNS_PROBE_AFTER=$(state_get "$NET_JSON" dns_probe 2>/dev/null)
      if [ "$DNS_PROBE_AFTER" = ok ]; then
        RECOVERY_OK=1
        break
      fi
    fi
    now=$(date +%s)
    [ "$now" -ge "$deadline" ] && break
    sleep "$POLL" 2>/dev/null || sleep 1
  done
  RECOVERY_ELAPSED=$(( $(date +%s) - start ))
  [ "$RECOVERY_ELAPSED" -ge 0 ] 2>/dev/null || RECOVERY_ELAPSED=0
  [ -n "${DNS_PROBE_AFTER:-}" ] || DNS_PROBE_AFTER=$(state_get "$NET_JSON" dns_probe 2>/dev/null)
  return 0
}

audit_check() {
  local out rc last sync=0
  out=$(sh "$NETCTL_SH" audit 2>&1); rc=$?
  last=$(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')
  case "$out" in *"in sync"*) sync=1 ;; esac
  if [ "$rc" = 0 ] && [ "$sync" = 1 ]; then
    AUDIT_OK=1; AUDIT_TEXT=in_sync; AUDIT_DETAIL="rc=0"
    return 0
  fi
  AUDIT_OK=0; AUDIT_TEXT=fail; AUDIT_DETAIL="rc=$rc ${last:-无输出}"
  return 1
}

# ---- 摘要/退出 ----
print_summary() {
  local out="$1" exp_txt recovery_txt cleanup_txt pid_ok_txt audit_txt
  if [ -n "$EVENTS_PRIMARY" ]; then
    refresh_new
    parse_new_ctx
  fi
  if [ -z "${ELAPSED_S:-}" ] && [ "$RUN_START_TS" != 0 ]; then
    ELAPSED_S=$(( $(date +%s) - RUN_START_TS ))
  fi
  if [ "$EXPECT_OK" = 1 ]; then exp_txt=ok; else exp_txt=FAIL; fi
  if [ "$RECOVERY_OK" = 1 ]; then recovery_txt=ok; else recovery_txt=FAIL; fi
  if [ "$CLEANUP_OK" = 1 ]; then cleanup_txt=ok; else cleanup_txt=failed; fi
  if [ "$PID_OK" = 1 ]; then pid_ok_txt=ok; else pid_ok_txt=FAIL; fi
  case "$AUDIT_TEXT" in in_sync) audit_txt=in_sync ;; *) audit_txt=${AUDIT_TEXT:-unknown} ;; esac
  echo
  echo "==== probe-fail drill 摘要 ===="
  echo "  · 参数: seconds=$HOLD_SECONDS hold_actual=${HOLD_ACTUAL}s early_release=$EARLY_RELEASE comment=$COMMENT expect=$EXPECT"
  echo "  · events(${EVENTS_MODE:-auto}): ${EVENTS_PRIMARY:-?}"
  echo "  · 新事件: dns_probe_fail=$NEW_FAIL dns_probe_fail_context=$NEW_CTX dns_probe_fallback=$NEW_HINT dns_probe_restart=$NEW_RESTART dns_upstream_fallback=$NEW_UPFB dns_probe_ok=$NEW_OK"
  echo "  · 期望($EXPECT): 事件命中 context=$EXP_CTX_OK restart=$EXP_RESTART_OK fallback=$EXP_UPFB_OK → expect_ok=$EXPECT_OK；pid_ok=$PID_OK"
  echo "  · 恢复: final_dns_probe=${DNS_PROBE_AFTER:--} new_dns_probe_ok=$NEW_OK → recovery_ok=$RECOVERY_OK"
  echo "  · ctx: recvq=${CTX_RECVQ_LAST:--} (min=${CTX_RECVQ_MIN:--} max=${CTX_RECVQ_MAX:--}) ctx_pid=${CTX_PID_LAST:--} state=${CTX_STATE_LAST:--} wchan=${CTX_WCHAN_LAST:--}"
  echo "  · dns pid: before=${DNS_PID_BEFORE:--} after=${DNS_PID_AFTER:--} changed=$PID_CHANGED"
  echo "  · 耗时: ${ELAPSED_S:-?}s（hold=${HOLD_ACTUAL}s recovery=${RECOVERY_ELAPSED}s）"
  echo "  · 规则: added=$RULE_ADDED count_after=${RULE_COUNT_AFTER:--} cleanup=$cleanup_txt"
  echo "  · audit: $audit_txt${AUDIT_DETAIL:+（$AUDIT_DETAIL）}"
  echo "probe-fail-drill summary: result=$out fail=$NEW_FAIL context=$NEW_CTX restart=$NEW_RESTART fallback=$NEW_UPFB recovery=$NEW_OK hint=$NEW_HINT recvq=${CTX_RECVQ_LAST:--} ctx_pid=${CTX_PID_LAST:--} pid=${DNS_PID_BEFORE:--}->${DNS_PID_AFTER:--} elapsed=${ELAPSED_S:-?}s rule_cleanup=$cleanup_txt rule_count=${RULE_COUNT_AFTER:--} audit=$audit_txt expect=$EXPECT expect_ok=$EXPECT_OK pid_ok=$PID_OK recovery_ok=$RECOVERY_OK"
  if [ "$CLEANUP_OK" != 1 ]; then
    echo "‼‼ 清理失败：$CLEANUP_MSG"
    echo "   立即人工执行（精确 spec；不要按链清空）："
    echo "     iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment $COMMENT -j DROP"
    echo "     iptables -w 5 -S OUTPUT   # 确认其中没有 --comment $COMMENT 的行（应为 0 条）"
    echo "   detached 兜底（若仍存活）会在安全截止时间再试；确认规则数 0 之前不要重跑演练。"
  fi
  SUMMARY_PRINTED=1
  return 0
}

on_exit() {
  local rc="${1:-0}" out
  trap '' 0 1 2 15
  if [ "$RUN_MODE" = 1 ] && [ "$PREFLIGHT_OK" = 1 ] && [ "$CLEANUP_DONE" != 1 ]; then
    cleanup_rule || :
  fi
  out=$rc
  if [ "$RUN_MODE" = 1 ] && [ "$PREFLIGHT_OK" = 1 ] && [ "$CLEANUP_OK" != 1 ]; then
    out=3
  elif [ "$rc" = 129 ] || [ "$rc" = 130 ] || [ "$rc" = 143 ]; then
    out=$rc
  elif [ "$rc" = 0 ] && [ "$RUN_MODE" = 1 ] && [ "$PREFLIGHT_OK" = 1 ]; then
    if [ "$EXPECT_OK" = 1 ] && [ "$PID_OK" = 1 ] && [ "$RECOVERY_OK" = 1 ] && [ "$AUDIT_OK" = 1 ]; then
      out=0
    else
      out=1
    fi
  fi
  if [ "$RUN_MODE" = 1 ] && [ "$PREFLIGHT_OK" = 1 ] && [ "$SUMMARY_PRINTED" != 1 ]; then
    print_summary "$out"
  fi
  release_lock
  exit "$out"
}

run_drill() {
  local add_out add_rc n rc ai=0
  RUN_START_TS=$(date +%s)
  echo
  echo "== 注入（只加 OUTPUT -o lo -p udp --dport 5353 + comment=$COMMENT；--seconds=$HOLD_SECONDS；expect=$EXPECT）=="
  n=$(rule_count_output); rc=$?
  if [ "$rc" != 0 ] || [ "$n" != 0 ]; then
    echo "!! 注入前复查失败（同 comment 规则数=${n:-ERR}，rc=$rc）；拒绝注入" >&2
    exit 2
  fi
  INJECT_ATTEMPTED=1
  add_out=$(iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP 2>&1); add_rc=$?
  if [ "$add_rc" != 0 ]; then
    echo "!! iptables -I 失败 rc=$add_rc: $add_out" >&2
    cleanup_rule || :
    exit 2
  fi
  n=$(rule_count_output); rc=$?
  if [ "$rc" != 0 ] || [ "$n" != 1 ]; then
    echo "!! 注入后规则数异常（n=${n:-ERR} rc=$rc；期望 1）；立即清理并中止" >&2
    cleanup_rule || :
    exit 2
  fi
  RULE_ADDED=1
  echo "  · 已注入: iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment $COMMENT -j DROP"
  echo "  · 只丢本机出向 lo→5353（探针/RTT）；不影响客户端 DNS/其它链；不停止/重启任何进程；不改配置/阈值"
  spawn_safety_cleanup
  echo "  · 双保险: trap EXIT/INT/TERM/HUP 精确 -D；detached 兜底 deadline=${HOLD_SECONDS}+${SAFETY_GRACE}s（pid=${DETACHED_PID:-?}）"
  hold_loop
  if [ "$EARLY_RELEASE" = yes ]; then
    echo "  · 持有 ${HOLD_ACTUAL}s（上限 ${HOLD_SECONDS}s；期望事件已达成 → 提前解除）"
  else
    echo "  · 持有 ${HOLD_ACTUAL}s（上限 ${HOLD_SECONDS}s；到达上限）"
  fi
  cleanup_rule || :
  if [ "$CLEANUP_OK" != 1 ]; then
    echo "‼‼ 清理失败：$CLEANUP_MSG" >&2
    exit 3
  fi
  echo "  · 规则已删除（精确 -D，-w 5）：同 comment OUTPUT 规则数 $RULE_COUNT_AFTER；未按链清空"
  echo
  echo "== 等恢复（dns_probe=ok 且新增 dns_probe_ok；最多 ${RECOVER_TIMEOUT}s）=="
  wait_recovery
  if [ "$RECOVERY_OK" = 1 ]; then
    echo "  · 恢复: OK（${RECOVERY_ELAPSED}s；dns_probe=$DNS_PROBE_AFTER，新增 dns_probe_ok=$NEW_OK）"
  else
    echo "  · 恢复: 未达成（等 ${RECOVERY_ELAPSED}s；dns_probe=${DNS_PROBE_AFTER:--}，新增 dns_probe_ok=$NEW_OK）"
  fi

  DNS_PID_AFTER=$(cat "$DNS_PIDF" 2>/dev/null | tr -d ' \r\n')
  PID_CHANGED=no
  if [ -n "$DNS_PID_BEFORE" ] && [ -n "$DNS_PID_AFTER" ] && [ "$DNS_PID_BEFORE" != "$DNS_PID_AFTER" ]; then
    PID_CHANGED=yes
  fi
  echo "  · dns pid: before=${DNS_PID_BEFORE:--} after=${DNS_PID_AFTER:--} changed=$PID_CHANGED"

  evaluate_expect
  case "$EXPECT" in
    context) PID_OK=1 ;;
    *) if [ "$PID_CHANGED" = yes ]; then PID_OK=1; else PID_OK=0; fi ;;
  esac
  echo "  · 期望($EXPECT): 事件命中 context=$EXP_CTX_OK restart=$EXP_RESTART_OK fallback=$EXP_UPFB_OK；pid_ok=$PID_OK → expect_ok=$EXPECT_OK"

  AUDIT_OK=0; AUDIT_TEXT=fail
  while [ "$ai" -lt 3 ]; do
    ai=$((ai + 1))
    if audit_check; then break; fi
    [ "$ai" -lt 3 ] && { sleep 1 2>/dev/null || :; }
  done
  echo "  · audit: $AUDIT_TEXT${AUDIT_DETAIL:+（$AUDIT_DETAIL）}"

  # 结束时再次断言同 comment 规则数 0（若期间被外部重新加入，则再清一次）。
  n=$(rule_count_output); rc=$?
  if [ "$rc" != 0 ] || [ "$n" != 0 ]; then
    CLEANUP_DONE=0
    cleanup_rule || :
    echo "  · 结束复查: 重新清理后同 comment 规则数 ${RULE_COUNT_AFTER:--}"
  fi
  ELAPSED_S=$(( $(date +%s) - RUN_START_TS ))
  echo "  · 耗时: ${ELAPSED_S}s"
  if [ "$CLEANUP_OK" = 1 ] && [ "$EXPECT_OK" = 1 ] && [ "$PID_OK" = 1 ] && [ "$RECOVERY_OK" = 1 ] && [ "$AUDIT_OK" = 1 ]; then
    exit 0
  fi
  exit 1
}

main() {
  if [ "${1:-}" = "--cleanup-worker" ]; then
    shift
    cleanup_worker_main "$@"
    exit $?
  fi
  parse_args "$@"
  trap 'on_exit $?' 0
  trap 'exit 129' 1
  trap 'exit 130' 2
  trap 'exit 143' 15
  if [ "$RUN_MODE" = 1 ]; then
    acquire_lock || exit 2
  fi
  if ! preflight; then
    exit 2
  fi
  PREFLIGHT_OK=1
  if [ "$RUN_MODE" != 1 ]; then
    echo "只读预检完成（未注入）。加 --run 才注入；--help 看用法。"
    exit 0
  fi
  run_drill
}

main "$@"
