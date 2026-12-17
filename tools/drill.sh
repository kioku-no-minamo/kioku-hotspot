#!/system/bin/sh
# tools/drill.sh —— 场景/故障注入演练（docs/27 §P1-9 / §P0-4，runtime-analysis §E）
#
# 用法（Android /system/bin/sh + toybox；纯 shell/awk，无第三方 JSON/脚本运行时）：
#   sh tools/drill.sh --list                  # 列场景、是否破坏性、预算与断言目标（不需要 root/设备）
#   sh tools/drill.sh --yes                   # 跑全部 9 个场景（含 vpn-absent；会真实 down VPN 接口）
#   sh tools/drill.sh --yes dns-freeze ...    # 只跑指定场景
#   sh tools/drill.sh --yes --client 192.168.1.23 dns-freeze
#   sh tools/drill.sh --yes --scale 2         # 阈值/预算 ×2（也可 DRILL_SCALE=2）
#   sh tools/stability-test.sh --yes          # 兼容入口（薄包装 → drill.sh）
#
# 安全规则（务必遵守）：
#   - 没有显式 --yes 一律拒绝并打印场景列表，退出码 2。所有场景（含只读 manifest-check）统一要求 --yes。
#   - 只操作「已校验」的模块进程：pid 来自模块 pid 文件/pidof，并核对 /proc/<pid>/cmdline + starttime。
#     绝不按名字批量杀进程；绝不碰系统 dns_tether、sshd/dropbear、iptables-restore、system_server 等。
#   - 只注入下面这些：SIGSTOP/SIGCONT 已校验模块 pid；SIGKILL 已校验的模块 sing-box/tunshare/stabilityd；
#     `ip link set <VIF> down|up`（仅 vpn-absent，真实 VPN 接口）；`ip rule del pref 20450`；
#     `iptables -D FORWARD -j AHCTL_FWD`（或 `iptables -t nat -D AHCTL_DNS 1`）。规则自愈靠 stabilityd 周期 reconcile。
#   - 全局 trap（EXIT/INT/TERM/HUP）：CONT 所有冻结 pid、把被 down 的网卡 up、netctl reconcile --force，
#     再等健康基线恢复；失败会大声打印恢复命令并保持退出码非 0。
#   - 每个场景结束等稳定健康基线（net.json vpn=up / dns_probe=ok / fail_open=0、20450 在、客户端路由 sb0、
#     client_dns 答对、netctl audit 0）才继续；基线不恢复立即停止继续注入。
#   - 单实例：/data/local/tmp/ah_drill.lock.d（mkdir 目录锁 + pid 存活清理；toybox flock 在 mksh 下不可靠）。
#   - 严禁在 ssh 前台被 Hangup 时心存侥幸：已 trap HUP，但最好用 `setsid ... </dev/null >/tmp/drill.log 2>&1 &`。
#   - 真机上 vpn-absent 有风险（VPN App 可能重建 tun/路由）；先把模块部署好并确认可接受再跑。
#
# 依赖：tools/state.sh（state_get/state_events_legacy）、tools/netlib.sh（nl_refresh/nl_share_ifaces/nl_client_src/
#       nl_tun_iface）、tools/netctl.sh（reconcile --force / audit）、conf/schema（由 state.sh 使用）。
#       可选：tools/supervisor.sh（tunshare-kill/stabilityd-kill 需要）、tools/manifest.sh（manifest-check）、
#       /data/data/com.termux/files/usr/bin/dig（client_dns；缺失则相关断言跳过并警告）。
#
# 阈值全部在下面「阈值」区；可用 DRILL_T_* 环境变量覆盖（见每个变量的默认值），--scale 统一倍乘。
# 退出码：0 全过（可能含 SKIP，见汇总）；1 有断言失败或恢复失败；2 用法/拒绝/预检失败。

case "$0" in
  */*) MODDIR=$(cd "${0%/*}/.." && pwd) ;;
  *)   MODDIR=$(cd .. 2>/dev/null && pwd) ;;
esac
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/auto_hotspot

# ------------------------------ 阈值（可用 DRILL_T_* / DRILL_* 覆盖） ------------------------------
DRILL_SCALE=${DRILL_SCALE:-1}
T_BASELINE=${DRILL_T_BASELINE:-30}                 # 每个场景后等健康基线的上限
T_CLEANUP=${DRILL_T_CLEANUP:-15}                   # 退出 trap 清理后等基线的上限
T_HTTP=${DRILL_T_HTTP:-10}                         # client_http 断言的等待上限
T_WITHDRAW=${DRILL_T_WITHDRAW:-3}                  # 进程死亡后 20450 应撤销（audit：≤3s）
T_DNS_FREEZE=${DRILL_T_DNS_FREEZE:-${DRILL_DNS_FO_SECS:-5}}  # 5353 冻结 → 看门狗重启新 pid 且 client_dns 经 5353 恢复（1.79 目标 ≤5s；实测 0.9–2.3s）
T_DNS_FAILOPEN=${DRILL_T_DNS_FAILOPEN:-8}          # sing-box/tunshare 死亡后 fail_open → 5353 换上游重启，client_dns 恢复上限
T_DNS_RECOVER=${DRILL_T_DNS_RECOVER:-20}           # 5353 解冻/恢复后的恢复上限
T_SB_RECOVER=${DRILL_T_SB_RECOVER:-20}             # sing-box 被 KILL 后 sing-box + 20450 恢复上限
T_TS_RECOVER=${DRILL_T_TS_RECOVER:-20}             # tunshare 被 KILL 后恢复上限
T_SD_RESPAWN=${DRILL_T_SD_RESPAWN:-5}              # stabilityd 被 KILL 后新 pid 出现上限
T_SD_RECOVER=${DRILL_T_SD_RECOVER:-20}             # stabilityd 被 KILL 后健康/审计恢复上限
T_SD_FREEZE_FO=${DRILL_T_SD_FREEZE_FO:-25}         # stabilityd 冻结 → stale fail-open 上限
T_SD_FREEZE_FALLBACK=${DRILL_T_SD_FREEZE_FALLBACK:-10}  # 自动 reconcile 没发生时，手动 reconcile 的 fallback 断言上限
T_SD_FREEZE_RECOVER=${DRILL_T_SD_FREEZE_RECOVER:-20}    # stabilityd 解冻后的恢复上限
T_VPN_ABSENT=${DRILL_T_VPN_ABSENT:-8}              # VPN 接口 down → fail-open + 5353 换上游 + client_dns 上限
T_VPN_RECOVER=${DRILL_T_VPN_RECOVER:-25}           # VPN 接口 up 后恢复上限
T_SELFHEAL=${DRILL_T_SELFHEAL:-12}                 # rule-drift 周期 reconcile 自愈上限
DRILL_POLL=${DRILL_POLL:-0.2}                      # wait_for 轮询间隔（秒，toybox sleep 支持小数）

SCENARIO_IDS="dns-freeze singbox-kill tunshare-kill stabilityd-kill stabilityd-freeze vpn-absent rule-drift rule-drift-hook manifest-check"

scenario_meta() { # id -> "flag|description"（flag: 0=只读 1=破坏性 2=破坏性且动真实 VPN）
  case "$1" in
    dns-freeze)        echo "1|冻结模块 5353 dnsmasq（SIGSTOP）→ stabilityd 独立冻结看门狗重启出新的 5353 pid，客户端 DNS 经 AHCTL_DNS→5353 恢复（无顶层兜底）→ CONT（旧 pid 已死则跳过）" ;;
    singbox-kill)      echo "1|KILL 已校验的模块 sing-box → 20450 撤销、客户端直连且 DNS 可用（5353 fail_open 换上游）→ 自动拉起 sing-box/20450" ;;
    tunshare-kill)     echo "1|KILL 已校验的模块 tunshare（需 supervisor）→ 故障窗口无黑洞（撤→直连，或 sb0+sing-box 仍有效）、DNS 可用（5353 换上游）→ 自动拉起 tunshare/20450" ;;
    stabilityd-kill)   echo "1|KILL 已校验的 stabilityd（需 supervisor）→ 新 pid 出现 → 健康/审计恢复" ;;
    stabilityd-freeze) echo "1|SIGSTOP stabilityd → 心跳过期驱动 fail-open（20450 撤/直连/netctl.json fail_open=1；DNS 仍 5353 单解析器答对，无顶层）→ SIGCONT 恢复" ;;
    vpn-absent)        echo "2|真实 VPN 接口 link down → fail-open 直连（DNS 仍 5353，fail_open 换上游重启，无顶层）→ link up 恢复（trap 必恢复）" ;;
    rule-drift)        echo "1|删一条 20450 ip rule → netctl audit 必须报漂移 → stabilityd 周期 reconcile 自愈" ;;
    rule-drift-hook)   echo "1|删 AHCTL_FWD 钩子（或一条 AHCTL_DNS 规则）→ audit 报漂移 → 周期 reconcile 自愈" ;;
    manifest-check)    echo "0|只读：sh tools/manifest.sh verify 必须 rc=0 且 integrity.json ok=1" ;;
    *) return 1 ;;
  esac
}

scenario_timeout() { # 粗略最坏预算（秒，已按 SCALE 放大）
  case "$1" in
    dns-freeze)        echo $((T_DNS_FREEZE + T_DNS_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    singbox-kill)      echo $((T_WITHDRAW + T_SB_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    tunshare-kill)     echo $((T_WITHDRAW + T_TS_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    stabilityd-kill)   echo $((T_SD_RESPAWN + T_SD_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    stabilityd-freeze) echo $((T_SD_FREEZE_FO + T_SD_FREEZE_FALLBACK + T_SD_FREEZE_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    vpn-absent)        echo $((T_VPN_ABSENT + T_VPN_RECOVER + T_BASELINE + T_HTTP + 15)) ;;
    rule-drift)        echo $((T_SELFHEAL + T_BASELINE + T_HTTP + 15)) ;;
    rule-drift-hook)   echo $((T_SELFHEAL + T_BASELINE + T_HTTP + 15)) ;;
    manifest-check)    echo 30 ;;
    *) echo 0 ;;
  esac
}

scenario_targets() { # --list 展示的关键断言阈值
  case "$1" in
    dns-freeze)        echo "重启恢复≤${T_DNS_FREEZE}s, 恢复≤${T_DNS_RECOVER}s" ;;
    singbox-kill)      echo "撤20450≤${T_WITHDRAW}s, DNS≤${T_DNS_FAILOPEN}s, 恢复≤${T_SB_RECOVER}s" ;;
    tunshare-kill)     echo "无黑洞窗口≤${T_WITHDRAW}s, DNS≤${T_DNS_FAILOPEN}s, 恢复≤${T_TS_RECOVER}s" ;;
    stabilityd-kill)   echo "新pid≤${T_SD_RESPAWN}s, 恢复≤${T_SD_RECOVER}s" ;;
    stabilityd-freeze) echo "fail-open≤${T_SD_FREEZE_FO}s, 恢复≤${T_SD_FREEZE_RECOVER}s" ;;
    vpn-absent)        echo "fail-open+DNS≤${T_VPN_ABSENT}s, 恢复≤${T_VPN_RECOVER}s" ;;
    rule-drift)        echo "自愈≤${T_SELFHEAL}s" ;;
    rule-drift-hook)   echo "自愈≤${T_SELFHEAL}s" ;;
    manifest-check)    echo "rc=0 / ok=1" ;;
    *) echo "?" ;;
  esac
}

usage() {
  cat <<EOF
用法: sh tools/drill.sh [--list] [--yes] [--client IP] [--scale N] [scenario...]
  --list, -l      只列场景（id / 破坏性 / 预算 / 目标 / 说明），可在任何机器运行，不碰设备
  --yes, -y       必须显式给出才允许注入（所有场景统一要求，含 manifest-check）
  --client IP     客户端视角检查（ip route get from <IP> iif <iface>）用这个源地址；默认 nl_client_src
  --scale N       把全部等待阈值/预算乘 N（1..50，默认 1；也可 DRILL_SCALE=N）
  -h, --help      本帮助
  scenario...     场景 id（可多个）；不写 = 全部 9 个（含 vpn-absent）；写 all 也可
环境变量: DRILL_SCALE / DRILL_POLL / DRILL_T_*（如 DRILL_T_WITHDRAW=5、DRILL_T_DNS_FREEZE=5、DRILL_T_DNS_FAILOPEN=8、DRILL_DNS_FO_SECS=5）
          DRILL_DIG / DRILL_DNS_NAME / DRILL_DNS_EXPECT / DRILL_HTTP_URL / DRILL_STRICT=1（SKIP 也算失败）
EOF
}

list_scenarios() {
  local id meta flag desc disc
  echo "可用场景（DRILL_SCALE=$SCALE；预算含基线与余量，目标为关键断言阈值）："
  printf '  %-20s %-8s %-8s %-28s %s\n' "场景" "破坏性" "预算" "目标" "说明"
  for id in $SCENARIO_IDS; do
    meta=$(scenario_meta "$id") || continue
    flag=${meta%%|*}; desc=${meta#*|}
    case "$flag" in
      0) disc="否" ;;
      1) disc="是" ;;
      2) disc="是(VPN)" ;;
      *) disc="?" ;;
    esac
    printf '  %-20s %-8s %-8s %-28s  %s\n' "$id" "$disc" "~$(scenario_timeout "$id")s" "$(scenario_targets "$id")" "$desc"
  done
  echo "  * 所有场景（含 manifest-check）都要求 --yes；vpn-absent 会把真实 VPN 接口 ip link down（trap 必 up）。"
  echo "  * 示例: sh tools/drill.sh --yes dns-freeze ; sh tools/drill.sh --list"
}

# ------------------------------ 运行时状态（由 load_runtime 之后才可用） ------------------------------
PASS=0; FAIL=0; SKIP=0; WARN=0; RESTORE_FAILED=0
ABORT_AFTER=0
SCN_FAIL_BEFORE=0
SCN_SKIP_BEFORE=0
DID_INJECT=0
UNDO_STOPPED=""
UNDO_LINK=""
CLEANUP_DONE=0
IN_FINAL=0
LOCK_MODE=""
LOCKDIR=""
RUN_START_CS=""
LAST_WHY=""
WHY=""
CLIENT_IP=""
HAVE_DIG=0
HAVE_CURL=0
DRILL_DIG=${DRILL_DIG:-}
DRILL_DNS_NAME=${DRILL_DNS_NAME:-}
DRILL_DNS_EXPECT=${DRILL_DNS_EXPECT:-}
DRILL_HTTP_URL=${DRILL_HTTP_URL:-}
DNS_FALLBACK_PORT=5354
NETMON_DNS_PORT_DEFAULT=5353
NET_JSON=""
NETCTL_JSON=""
NETCTL=""
NETMON_DIR=${NETMON_DIR:-}
AH_STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
TUNSHARE_PIDF=${TUNSHARE_PIDF:-/data/local/tmp/tunshare.pid}
STABILITYD_PIDF=${STABILITYD_PIDF:-/data/local/tmp/stabilityd.pid}
AH_SUP_PIDFILE_OVERRIDE=${AH_SUP_PIDFILE:-/data/local/tmp/ah_supervisor.pid}
DRILL_LOCK=""
SCALE=${DRILL_SCALE:-1}
NEED_NET=0

fmt_dur() { # centiseconds -> "1.2s"
  printf '%d.%ds' $(( $1 / 100 )) $(( ($1 % 100) / 10 ))
}

now_cs() {
  local u
  u=$(awk '{ printf "%d", $1 * 100 }' /proc/uptime 2>/dev/null)
  case "$u" in ''|*[!0-9]*) u=$(( $(date +%s) * 100 )) ;; esac
  printf '%s' "$u"
}

step_ok() { # label elapsed_cs limit_s
  PASS=$((PASS + 1))
  printf '  ✓ %s %s（目标 ≤%ss）\n' "$1" "$(fmt_dur "$2")" "$3"
}

step_bad() { # label elapsed_cs limit_s
  FAIL=$((FAIL + 1))
  printf '  ✗ %s 未达成（等了 %s，目标 ≤%ss）\n' "$1" "$(fmt_dur "$2")" "$3"
  [ -n "${WHY:-}" ] && printf '      ↳ %s\n' "$WHY"
  return 0
}

skip_scenario() {
  SKIP=$((SKIP + 1))
  printf '  - SKIP：%s\n' "$*"
}

warn_note() {
  WARN=$((WARN + 1))
  printf '  ! %s\n' "$*"
}

restore_failed() { # message [exact command]
  RESTORE_FAILED=$((RESTORE_FAILED + 1))
  printf '\n  ‼‼‼ 恢复失败：%s\n' "$1"
  if [ -n "${2:-}" ]; then printf '       立即执行：%s\n' "$2"; fi
  printf '       然后核查：sh %s/tools/netctl.sh audit ; sh %s/tools/supervisor.sh status\n' "$MODDIR" "$MODDIR"
}

wait_for() { # deadline_cs predicate [args...]
  local dl="$1"; shift
  while :; do
    WHY=""
    if "$@"; then return 0; fi
    [ "$(now_cs)" -ge "$dl" ] && return 1
    sleep "$DRILL_POLL" 2>/dev/null || sleep 1
  done
}

assert_wait() { # label limit_sec predicate [args...]  （从调用时开始计时）
  local label="$1" lim="$2"; shift 2
  local st dl
  st=$(now_cs); dl=$((st + lim * 100))
  if wait_for "$dl" "$@"; then
    step_ok "$label" $(( $(now_cs) - st )) "$lim"
    return 0
  fi
  step_bad "$label" $(( $(now_cs) - st )) "$lim"
  return 1
}

assert_from() { # label start_cs limit_sec predicate [args...]  （截止时间从 start_cs 起算）
  local label="$1" start="$2" lim="$3"; shift 3
  local dl=$((start + lim * 100))
  if wait_for "$dl" "$@"; then
    step_ok "$label" $(( $(now_cs) - start )) "$lim"
    return 0
  fi
  step_bad "$label" $(( $(now_cs) - start )) "$lim"
  return 1
}

assert_now() { # label predicate [args...]  （只查一次；不计时限）
  local label="$1"; shift
  local st
  st=$(now_cs)
  WHY=""
  if "$@"; then
    PASS=$((PASS + 1))
    printf '  ✓ %s（%s）\n' "$label" "$(fmt_dur $(( $(now_cs) - st )))"
    return 0
  fi
  FAIL=$((FAIL + 1))
  printf '  ✗ %s\n' "$label"
  [ -n "${WHY:-}" ] && printf '      ↳ %s\n' "$WHY"
  return 1
}

# ------------------------------ 基础读取/进程校验 ------------------------------
load_runtime() {
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  [ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
  [ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR="$MODDIR/conf/schema"
  [ -f "$MODDIR/tools/state.sh" ] || { echo "!! 缺 $MODDIR/tools/state.sh" >&2; exit 2; }
  [ -f "$MODDIR/tools/netlib.sh" ] || { echo "!! 缺 $MODDIR/tools/netlib.sh" >&2; exit 2; }
  . "$MODDIR/tools/state.sh"
  . "$MODDIR/tools/netlib.sh"
  nl_defaults
  NET_JSON="$AH_STATE_DIR/net.json"
  NETCTL_JSON="$AH_STATE_DIR/netctl.json"
  NETCTL="$MODDIR/tools/netctl.sh"
  NETMON_DIR=${NETMON_DIR:-/data/local/tmp/ah_net}
  local tmpbase
  tmpbase=${AH_STATE_DIR%/*}
  [ -n "$tmpbase" ] && [ "$tmpbase" != "$AH_STATE_DIR" ] || tmpbase=/data/local/tmp
  DRILL_LOCK=${DRILL_LOCK:-$tmpbase/ah_drill.lock}
  DRILL_RUN_DIR=${DRILL_RUN_DIR:-$tmpbase/ah_drill}
  DNS_FALLBACK_PORT=${DNS_FALLBACK_PORT:-5354}
  NETMON_DNS_PORT_DEFAULT=${NETMON_DNS_PORT:-5353}
  [ -n "$DRILL_DIG" ] || DRILL_DIG=${DNS_DIG:-/data/data/com.termux/files/usr/bin/dig}
  [ -n "$DRILL_DNS_NAME" ] || DRILL_DNS_NAME=${DNS_PROBE_NAME:-one.one.one.one}
  [ -n "$DRILL_DNS_EXPECT" ] || DRILL_DNS_EXPECT=${DNS_PROBE_EXPECT:-1.1.1.1 1.0.0.1}
  [ -n "$DRILL_HTTP_URL" ] || DRILL_HTTP_URL=https://www.gstatic.com/generate_204
  if [ -x "$DRILL_DIG" ]; then HAVE_DIG=1; else HAVE_DIG=0; fi
  if command -v curl >/dev/null 2>&1; then HAVE_CURL=1; else HAVE_CURL=0; fi
  return 0
}

proc_state() {
  [ -r "/proc/$1/stat" ] || return 1
  awk '{ sub(/^.*\) /, ""); print $1 }' "/proc/$1/stat" 2>/dev/null
}

proc_starttime() {
  [ -r "/proc/$1/stat" ] || return 1
  awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null
}

proc_alive() { # 活着且不是 Z/X
  case "${1:-}" in ''|*[!0-9]*|0) return 1 ;; esac
  local s
  s=$(proc_state "$1") || return 1
  case "$s" in ''|Z|X|x) return 1 ;; esac
  return 0
}

proc_cmdline() {
  cat "/proc/$1/cmdline" 2>/dev/null | tr '\0' ' '
}

verify_pid_common() { # pid literal-substring...
  local p="$1"; shift
  proc_alive "$p" || return 1
  local cmd pat
  cmd=$(proc_cmdline "$p")
  [ -n "$cmd" ] || return 1
  for pat in "$@"; do
    case "$cmd" in *"$pat"*) ;; *) return 1 ;; esac
  done
  return 0
}

same_pid() { # pid starttime —— 同一个进程仍活着（含 T 停止态）
  [ -n "${2:-}" ] || return 1
  proc_alive "$1" || return 1
  [ "$(proc_starttime "$1")" = "$2" ]
}

verify_dns5353_pid() {
  local p="$1" cmd
  proc_alive "$p" || return 1
  cmd=$(proc_cmdline "$p")
  case "$cmd" in
    *dnsmasq*--port=5353*) return 0 ;;
  esac
  return 1
}

find_dns5353_pid() {
  local p
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  case "$p" in ''|*[!0-9]*|0) return 1 ;; esac
  verify_dns5353_pid "$p" || return 1
  printf '%s' "$p"
}

verify_singbox_pid() {
  local p="$1" cmd
  proc_alive "$p" || return 1
  cmd=$(proc_cmdline "$p")
  case "$cmd" in *sing-box*|*sbwrap*) ;; *) return 1 ;; esac
  case "$cmd" in *auto_hotspot*|*tunshare*|*"$MODDIR"*) return 0 ;; esac
  return 1
}

find_singbox_pid() {
  local p
  for p in $(pidof sing-box 2>/dev/null); do
    if verify_singbox_pid "$p"; then printf '%s' "$p"; return 0; fi
  done
  p=$(state_get "$AH_STATE_DIR/tun.json" sb_pid 2>/dev/null)
  if verify_singbox_pid "$p"; then printf '%s' "$p"; return 0; fi
  for p in $(pgrep -f sing-box 2>/dev/null); do
    if verify_singbox_pid "$p"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

verify_tunshare_pid() {
  local p="$1" cmd
  proc_alive "$p" || return 1
  cmd=$(proc_cmdline "$p")
  case "$cmd" in *tunshare.sh*) return 0 ;; esac
  return 1
}

find_tunshare_pid() {
  local p
  p=$(cat "$TUNSHARE_PIDF" 2>/dev/null)
  if verify_tunshare_pid "$p"; then printf '%s' "$p"; return 0; fi
  for p in $(pgrep -f tunshare.sh 2>/dev/null); do
    if verify_tunshare_pid "$p"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

verify_stabilityd_pid() {
  local p="$1" cmd
  proc_alive "$p" || return 1
  cmd=$(proc_cmdline "$p")
  case "$cmd" in *stabilityd.sh*) return 0 ;; esac
  return 1
}

find_stabilityd_pid() {
  local p
  p=$(cat "$STABILITYD_PIDF" 2>/dev/null)
  if verify_stabilityd_pid "$p"; then printf '%s' "$p"; return 0; fi
  for p in $(pgrep -f stabilityd.sh 2>/dev/null); do
    if verify_stabilityd_pid "$p"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

supervisor_running() {
  [ -f "$MODDIR/tools/supervisor.sh" ] || return 1
  local p
  p=$(cat "$AH_SUP_PIDFILE_OVERRIDE" 2>/dev/null)
  case "$p" in ''|*[!0-9]*|0) return 1 ;; esac
  proc_alive "$p" || return 1
  case "$(proc_cmdline "$p")" in *supervisor.sh*) return 0 ;; esac
  return 1
}

iface_is_up() {
  local f
  f=$(cat "/sys/class/net/$1/flags" 2>/dev/null)
  case "$f" in
    0x*|0X*)
      # IFF_UP = 0x1 → flags 十六进制最低位为奇数即 UP
      case "$f" in *[13579bBdDfF]) return 0 ;; *) return 1 ;; esac ;;
  esac
  case "$(ip link show dev "$1" 2>/dev/null)" in *'<UP'*|*',UP,'*|*',UP>'*) return 0 ;; esac
  return 1
}

detect_vif() {
  local v
  nl_refresh
  v=$(nl_tun_iface 2>/dev/null)
  [ -n "$v" ] || v=$(state_get "$AH_STATE_DIR/vpn.json" tun 2>/dev/null)
  [ -n "$v" ] || return 1
  case "$v" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
  printf '%s' "$v"
}

# ------------------------------ 状态与断言原语 ------------------------------
net_get() { state_get "$NET_JSON" "$1" 2>/dev/null; }
netctl_get() { state_get "$NETCTL_JSON" "$1" 2>/dev/null; }

net_expect() { # key value —— 读 net.json
  local v
  v=$(net_get "$1")
  [ "$v" = "$2" ] && return 0
  WHY="net.json $1=${v:-<空>}（期望 $2）"
  return 1
}

netctl_expect() { # key value —— 读 netctl.json
  local v
  v=$(netctl_get "$1")
  [ "$v" = "$2" ] && return 0
  WHY="netctl.json $1=${v:-<空>}（期望 $2）"
  return 1
}

pref_line() { ip -4 rule show 2>/dev/null | awk -v p="$1:" '$1 == p { print; exit }'; }

rule_pref_present() {
  local l
  l=$(pref_line "$1")
  [ -n "$l" ] || { WHY="ip rule $1 缺失"; return 1; }
  RULE_LINE=$l
  return 0
}

rule_pref_absent() {
  local l
  l=$(pref_line "$1")
  [ -z "$l" ] || { WHY="ip rule $1 仍存在: $l"; return 1; }
  return 0
}

# 1.78：客户端 DNS 只有一个目标（AHCTL_DNS→5353），旧版 AHCTL_DNS_TOP 顶层兜底链已删除。
# 升级后若旧链/钩子还在，会抢在 AHCTL_DNS 之前把客户端 DNS 切到 5354 —— 一律算失败。
dns_top_absent() {
  local out
  out=$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null)
  case "$out" in
    *"-j AHCTL_DNS_TOP"*) WHY="nat PREROUTING 仍有旧 AHCTL_DNS_TOP 钩子（1.78 单解析器应无顶层 DNS）"; return 1 ;;
  esac
  out=$(iptables -w 5 -t nat -S AHCTL_DNS_TOP 2>/dev/null)
  case "$out" in
    *"-A AHCTL_DNS_TOP"*|*"-N AHCTL_DNS_TOP"*)
      WHY="旧 AHCTL_DNS_TOP 链仍存在：$(printf '%s\n' "$out" | awk '$1 == "-A" { print; exit }')"
      return 1 ;;
  esac
  return 0
}

fwd_hook_present() {
  local out
  out=$(iptables -w 5 -t filter -S FORWARD 2>/dev/null)
  case "$out" in *"-j AHCTL_FWD"*) return 0 ;; esac
  WHY="filter FORWARD 的 AHCTL_FWD 钩子缺失"
  return 1
}

# 客户端 DNS 实际会命中的 DNAT 目标：1.78 起只看 AHCTL_DNS（唯一客户端目标）。
# 成功时设置 DNS_CHAIN=AHCTL_DNS、DNS_TARGET=host:port（host 可能是别名 IP、隧道 DNS 或应急 5354）。
dns_target() {
  local out line
  DNS_CHAIN=AHCTL_DNS
  DNS_TARGET=""
  out=$(iptables -w 5 -t nat -S AHCTL_DNS 2>/dev/null)
  line=$(printf '%s\n' "$out" | awk '/--to-destination/ { for (i = 1; i <= NF; i++) if ($i == "--to-destination") { print $(i + 1); exit } }')
  [ -n "$line" ] || { WHY="AHCTL_DNS 没有 --to-destination 规则"; return 1; }
  DNS_TARGET=$line
  return 0
}

dns_answer_ok() { # $1=dig 输出
  printf '%s\n' "$1" | awk -v expect="$DRILL_DNS_EXPECT" '
    BEGIN { n = split(expect, a, " "); for (i = 1; i <= n; i++) if (a[i] != "") ok[a[i]] = 1 }
    { gsub(/\r/, ""); if ($0 in ok) found = 1 }
    END { exit found ? 0 : 1 }'
}

client_dns_ok() {
  local host port out rc
  if [ ! -x "$DRILL_DIG" ]; then WHY="dig 不存在: $DRILL_DIG"; return 0; fi
  dns_target || return 1
  case "$DNS_TARGET" in
    *:*) host=${DNS_TARGET%:*}; port=${DNS_TARGET##*:} ;;
    *)   host=$DNS_TARGET; port=53 ;;
  esac
  case "$host" in ''|*[!0-9.]*) WHY="DNAT 目标主机异常: $DNS_TARGET"; return 1 ;; esac
  case "$port" in ''|*[!0-9]*) WHY="DNAT 目标端口异常: $DNS_TARGET"; return 1 ;; esac
  out=$(timeout 4 "$DRILL_DIG" @"$host" -p "$port" "$DRILL_DNS_NAME" A +time=1 +tries=1 +short 2>/dev/null)
  rc=$?
  DNS_ANSWER=$(printf '%s' "$out" | tr '\n' ' ')
  if [ "$rc" = 0 ] && dns_answer_ok "$out"; then return 0; fi
  WHY="dig @$host -p $port $DRILL_DNS_NAME rc=$rc 答案=[$DNS_ANSWER]（期望含 $DRILL_DNS_EXPECT；来源 ${DNS_CHAIN}:${DNS_TARGET}）"
  return 1
}

# 单一客户端解析器：无旧顶层链，AHCTL_DNS 唯一 DNAT 指向 5353 且客户端真的答对。
dns_via_5353_ok() {
  dns_top_absent || return 1
  dns_target || return 1
  [ "$DNS_CHAIN" = "AHCTL_DNS" ] || { WHY="DNAT 目标取自 $DNS_CHAIN，不是 AHCTL_DNS"; return 1; }
  case "$DNS_TARGET" in
    *":${NETMON_DNS_PORT_DEFAULT}") ;;
    *) WHY="客户端 DNAT 目标 $DNS_TARGET 不是 :$NETMON_DNS_PORT_DEFAULT"; return 1 ;;
  esac
  client_dns_ok || return 1
  return 0
}

client_http_ok() {
  local code
  if [ "$HAVE_CURL" != 1 ]; then WHY="curl 不存在"; return 1; fi
  code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 5 "$DRILL_HTTP_URL" 2>/dev/null)
  case "$code" in
    2[0-9][0-9]|3[0-9][0-9]|401|403|404) return 0 ;;
  esac
  WHY="curl -4 $DRILL_HTTP_URL http_code=${code:-000}"
  return 1
}

route_dev_for() { # src iface -> ROUTE_DEV
  local out
  ROUTE_DEV=""
  out=$(ip route get 1.1.1.1 from "$1" iif "$2" 2>&1) || {
    WHY="ip route get 失败($1 iif $2): $(printf '%s' "$out" | head -n 1)"
    return 1
  }
  ROUTE_DEV=$(printf '%s\n' "$out" | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i+1); exit } }')
  [ -n "$ROUTE_DEV" ] || { WHY="ip route get 输出无 dev: $(printf '%s' "$out" | head -n 1)"; return 1; }
  return 0
}

# 客户端视角路由：sb0 = 应走隧道；direct = 应直连（20450 必须缺失且 dev != sb0）。
# 同时断言 20450 规则存在性与期望一致。默认每个共享接口分别用 nl_client_src；--client 强制覆盖源地址。
client_route_expect() {
  local want="$1" ifcs ifc src any=0
  nl_refresh
  ifcs=$(nl_share_ifaces)
  [ -n "$ifcs" ] || { WHY="没有共享接口（nl_share_ifaces 为空）"; return 1; }
  if [ "$want" = "sb0" ]; then
    rule_pref_present 20450 || return 1
  else
    rule_pref_absent 20450 || return 1
  fi
  for ifc in $ifcs; do
    if [ -n "$CLIENT_IP" ]; then
      src=$CLIENT_IP
    else
      src=$(nl_client_src "$ifc" 2>/dev/null)
    fi
    [ -n "$src" ] || { WHY="$ifc 无可用客户端源地址（可用 --client IP 覆盖）"; return 1; }
    route_dev_for "$src" "$ifc" || return 1
    any=$((any + 1))
    if [ "$want" = "sb0" ]; then
      [ "$ROUTE_DEV" = "sb0" ] || { WHY="$ifc: from $src iif $ifc → dev $ROUTE_DEV（期望 sb0）"; return 1; }
    else
      [ "$ROUTE_DEV" != "sb0" ] || { WHY="$ifc: from $src iif $ifc → dev sb0（期望非 sb0 直连）"; return 1; }
    fi
  done
  [ "$any" -ge 1 ] || { WHY="未检查任何共享接口"; return 1; }
  return 0
}

audit_ok() {
  local out rc
  out=$(sh "$NETCTL" audit 2>&1)
  rc=$?
  [ "$rc" = 0 ] && return 0
  WHY="netctl audit rc=$rc: $(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')"
  return 1
}

audit_detects_drift() {
  if audit_ok; then
    WHY="netctl audit 仍返回 0（期望检测到漂移）"
    return 1
  fi
  return 0
}

net_age_ge() { # seconds —— net.json ts 已过期至少这么多秒
  local ts now age
  ts=$(net_get ts)
  case "$ts" in ''|*[!0-9]*) WHY="net.json ts 缺失/非数字"; return 1 ;; esac
  now=$(date +%s); age=$((now - ts))
  [ "$age" -ge "$1" ] || { WHY="net.json 只过期 ${age}s（当前需要 ≥$1s）"; return 1; }
  return 0
}

baseline_ok() {
  net_expect vpn up || return 1
  net_expect fail_open 0 || return 1
  net_expect dns_failover 0 || return 1
  if [ "$HAVE_DIG" = 1 ]; then net_expect dns_probe ok || return 1; fi
  rule_pref_present 20450 || return 1
  client_route_expect sb0 || return 1
  dns_top_absent || return 1
  audit_ok || return 1
  if [ "$HAVE_DIG" = 1 ]; then client_dns_ok || return 1; fi
  return 0
}

wait_baseline() { # limit_sec
  local lim="$1" st now
  st=$(now_cs); BASELINE_CS=0
  while :; do
    WHY=""
    if baseline_ok; then BASELINE_CS=$(( $(now_cs) - st )); return 0; fi
    now=$(now_cs)
    if [ "$now" -ge $((st + lim * 100)) ]; then BASELINE_CS=$(( now - st )); return 1; fi
    sleep 1
  done
}

show_net_brief() {
  printf '  · net.json: vpn=%s fail_open=%s dns_probe=%s dns_failover=%s fallback_alive=%s path=%s why=[%s]\n' \
    "$(net_get vpn)" "$(net_get fail_open)" "$(net_get dns_probe)" "$(net_get dns_failover)" \
    "$(net_get fallback_alive)" "$(net_get client_path)" "$(net_get path_why)"
  printf '  · netctl.json: status=%s mode=%s fail_open=%s dns_target=%s\n' \
    "$(netctl_get status)" "$(netctl_get mode)" "$(netctl_get fail_open)" "$(netctl_get dns_target)"
  printf '  · 最近事件: %s\n' "$(state_events_legacy 3 2>/dev/null | tr '\n' ' ')"
}

print_recovery_help() {
  printf '  ‼ 人工恢复/核查命令：\n'
  printf '      sh %s/tools/netctl.sh reconcile --force\n' "$MODDIR"
  printf '      sh %s/tools/netctl.sh audit\n' "$MODDIR"
  printf '      sh %s/tools/supervisor.sh status\n' "$MODDIR"
  printf '      sh %s/tools/supervisor.sh restart stabilityd    # 或 restart tunshare / restart\n' "$MODDIR"
  printf '      ip link set <VIF> up                          # vpn-absent 后接口仍 down 时（先确认 VPN）\n'
  printf '      kill -CONT <pid>                             # 仍有被 SIGSTOP 的模块 pid 时\n'
  printf '      状态: %s ; 日志: /data/local/tmp/auto_hotspot.log\n' "$NET_JSON"
}

# ------------------------------ 注入/撤销原语 ------------------------------
snapshot_scenario() { # id —— 注入前把相关 pids/内核规则/状态文件快照到 $DRILL_RUN_DIR/<id>.snapshot
  local id="$1" dir file
  dir=${DRILL_RUN_DIR:-}
  [ -n "$dir" ] || return 0
  file="$dir/$id.snapshot"
  mkdir -p "$dir" 2>/dev/null || { warn_note "无法创建快照目录 $dir（继续 drill）"; return 0; }
  {
    echo "# drill snapshot id=$id ts=$(date +%s) scale=$SCALE"
    echo "# pidfiles: dns5353=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null) cell=$(cat "$NETMON_DIR/dns-cell.pid" 2>/dev/null) singbox=$(find_singbox_pid 2>/dev/null) tunshare=$(find_tunshare_pid 2>/dev/null) stabilityd=$(find_stabilityd_pid 2>/dev/null)"
    echo "# ip -4 rule show"; ip -4 rule show 2>/dev/null
    echo "# ip route show table 2001"; ip route show table 2001 2>/dev/null
    echo "# ip link show"; ip link show 2>/dev/null
    echo "# nat AHCTL_DNS"; iptables -w 5 -t nat -S AHCTL_DNS 2>/dev/null
    echo "# nat PREROUTING (legacy AHCTL_DNS_TOP must be absent)"; iptables -w 5 -t nat -S PREROUTING 2>/dev/null
    echo "# filter FORWARD"; iptables -w 5 -t filter -S FORWARD 2>/dev/null
    echo "# net.json"; cat "$NET_JSON" 2>/dev/null
    echo "# netctl.json"; cat "$NETCTL_JSON" 2>/dev/null
  } > "$file" 2>/dev/null || { warn_note "写快照失败：$file"; return 0; }
  printf '  · 快照: %s\n' "$file"
  return 0
}

inject_stop() { # pid starttime
  if ! same_pid "$1" "$2"; then WHY="pid $1 在注入前已变化/不是同一进程"; return 1; fi
  if ! kill -STOP "$1" 2>/dev/null; then WHY="kill -STOP $1 失败"; return 1; fi
  UNDO_STOPPED="$UNDO_STOPPED $1:$2"
  DID_INJECT=1
  return 0
}

undo_stop_remove() { # pid
  local e out=""
  for e in $UNDO_STOPPED; do
    [ "${e%%:*}" = "$1" ] || out="$out $e"
  done
  UNDO_STOPPED=$out
}

# 解除冻结；若进程已被 owner 重启/替换（pid 不在或 starttime 变化）视为已恢复，不碰别的进程。
restore_stopped() { # pid starttime
  local p="$1" st="$2" i=0
  [ -d "/proc/$p" ] || { undo_stop_remove "$p"; return 0; }
  same_pid "$p" "$st" || { undo_stop_remove "$p"; return 0; }
  kill -CONT "$p" 2>/dev/null || return 1
  while [ "$i" -lt 20 ]; do
    [ "$(proc_state "$p")" = "T" ] || { undo_stop_remove "$p"; return 0; }
    i=$((i + 1))
    sleep 0.1 2>/dev/null || sleep 1
  done
  [ "$(proc_state "$p")" = "T" ] || { undo_stop_remove "$p"; return 0; }
  return 1
}

restore_link() { # iface —— 等它存在并 ip link set up；最多约 4s
  local v="$1" i=0
  iface_is_up "$v" && return 0
  while [ "$i" -lt 10 ]; do
    if ip link show dev "$v" >/dev/null 2>&1; then
      ip link set "$v" up 2>/dev/null
      sleep 0.2 2>/dev/null || sleep 1
      iface_is_up "$v" && return 0
    fi
    i=$((i + 1))
    sleep 0.2 2>/dev/null || sleep 1
  done
  return 1
}

# 幂等：把所有已记录的注入撤掉并 netctl reconcile --force（场景末尾和全局 trap 都调用）
drill_restore_faults() {
  local e p st out rc bad=0
  for e in $UNDO_STOPPED; do
    p=${e%%:*}; st=${e#*:}
    if restore_stopped "$p" "$st"; then :; else
      restore_failed "被冻结的模块进程 pid=$p 仍未能 SIGCONT" "kill -CONT $p"
      bad=1
    fi
  done
  if [ -n "$UNDO_LINK" ]; then
    if restore_link "$UNDO_LINK"; then
      UNDO_LINK=""
    else
      restore_failed "VPN 接口 ${UNDO_LINK} 未能恢复 up" "ip link set ${UNDO_LINK} up"
      bad=1
    fi
  fi
  if [ "$DID_INJECT" = 1 ] && [ -f "$NETCTL" ]; then
    out=$(sh "$NETCTL" reconcile --force 2>&1); rc=$?
    if [ "$rc" != 0 ]; then
      restore_failed "netctl reconcile --force rc=$rc: $(printf '%s' "$out" | tail -n 1)" "sh $NETCTL reconcile --force"
      bad=1
    fi
  fi
  return "$bad"
}

# ------------------------------ 场景断言辅助 ------------------------------
# dns-freeze：stabilityd watchdog 应已把 5353 重启成新的、通过 cmdline 校验的 dnsmasq pid。
dns5353_restarted() { # old_pid
  local p
  p=$(find_dns5353_pid) || { WHY="没有已验证的 5353 dnsmasq（$NETMON_DIR/dns.pid 缺失或 cmdline 不含 dnsmasq --port=5353）"; return 1; }
  [ "$p" != "$1" ] || { WHY="5353 pid 未变（$p）：watchdog 没有重启 dnsmasq"; return 1; }
  return 0
}

sbkill_window_ok() { # 故障窗口：20450 撤销 + 客户端直连
  rule_pref_absent 20450 || return 1
  client_route_expect direct || return 1
  return 0
}

# tunshare-kill 的故障窗口不变量是「客户端没有黑洞」，不强制要求 20450 被撤：
# supervisor 通常 ~1s 内就把 tunshare 拉起来；只要 sing-box 还在、sb0 在、20450→sb0 路由有效，
# 客户端继续走中转反而是零中断（比先撤 20450 再恢复更好）。两种合法结果都接受：
#   A) 20450 已撤 + 客户端路由直连（旧行为/慢拉起）
#   B) 20450 仍在 + 客户端路由 sb0 + 模块 sing-box 仍活着（快速拉起，路径仍有效）
tunshare_window_ok() {
  rule_pref_absent 20450 && client_route_expect direct && return 0
  WHY=""
  if rule_pref_present 20450 && client_route_expect sb0; then
    if find_singbox_pid >/dev/null 2>&1; then return 0; fi
    WHY="20450 在且客户端路由 sb0，但模块 sing-box 不在了（黑洞）"
  fi
  return 1
}

singbox_back() { # old_pid
  local p
  p=$(find_singbox_pid) || { WHY="没有已验证的新 sing-box（cmdline 需含 auto_hotspot/tunshare）"; return 1; }
  [ "$p" != "$1" ] || { WHY="sing-box pid 未变（$p）"; return 1; }
  rule_pref_present 20450 || return 1
  return 0
}

tunshare_back() { # old_pid
  local p
  p=$(find_tunshare_pid) || { WHY="没有已验证的新 tunshare pid（$TUNSHARE_PIDF）"; return 1; }
  [ "$p" != "$1" ] || { WHY="tunshare pid 未变（$p）"; return 1; }
  rule_pref_present 20450 || return 1
  return 0
}

stabilityd_respawned() { # old_pid
  local p
  p=$(find_stabilityd_pid) || { WHY="没有已验证的新 stabilityd（$STABILITYD_PIDF）"; return 1; }
  [ "$p" != "$1" ] || { WHY="stabilityd pid 未变（$p）"; return 1; }
  return 0
}

# stabilityd 冻结期的系统态（lead 决策：net.json 在冻结期无法写 fail_open=1，只看 netctl.json + 内核）
sd_freeze_state_ok() {
  rule_pref_absent 20450 || return 1
  client_route_expect direct || return 1
  dns_via_5353_ok || return 1
  dns_top_absent || return 1
  netctl_expect fail_open 1 || return 1
  audit_ok || return 1
  return 0
}

finish_scenario() {
  drill_restore_faults
  if [ "$NEED_NET" = 1 ]; then
    if wait_baseline "$T_BASELINE"; then
      printf '  ✓ 场景后基线稳定（%s，等待上限 %ss；health up / client_dns ok / audit 0）\n' "$(fmt_dur "$BASELINE_CS")" "$T_BASELINE"
    else
      FAIL=$((FAIL + 1))
      printf '  ✗ 场景后基线未恢复（等了 %s）：%s\n' "$(fmt_dur "$BASELINE_CS")" "$WHY"
      print_recovery_help
      show_net_brief
      ABORT_AFTER=1
      return 1
    fi
    if [ "$HAVE_CURL" = 1 ]; then
      assert_wait "client_http 正常（$DRILL_HTTP_URL）" "$T_HTTP" client_http_ok
    fi
  fi
  if [ "$FAIL" -gt "$SCN_FAIL_BEFORE" ] && [ "$NEED_NET" = 1 ]; then show_net_brief; fi
  return 0
}

# ------------------------------ 场景实现 ------------------------------
scn_dns_freeze() {
  local p st mark mark2
  if [ "$HAVE_DIG" != 1 ]; then skip_scenario "dig 不存在（$DRILL_DIG），无法验证 client_dns；不注入"; return 0; fi
  p=$(find_dns5353_pid) || { skip_scenario "没有已验证的模块 5353 dnsmasq（$NETMON_DIR/dns.pid 缺失或 cmdline 不含 dnsmasq --port=5353）"; return 0; }
  st=$(proc_starttime "$p")
  [ -n "$st" ] || { skip_scenario "读不到 pid $p 的 starttime"; return 0; }
  printf '  · 目标: dnsmasq 5353 pid=%s start=%s\n' "$p" "$st"
  snapshot_scenario dns-freeze
  if ! inject_stop "$p" "$st"; then
    restore_failed "无法冻结 dnsmasq($p): $WHY" "kill -STOP $p"
    return 0
  fi
  mark=$(now_cs)
  printf '  · 注入: kill -STOP %s（模块 5353 dnsmasq，不是系统 dns_tether）\n' "$p"
  assert_from "watchdog 重启 5353（新 pid，cmdline 校验）" "$mark" "$T_DNS_FREEZE" dns5353_restarted "$p"
  assert_from "net.dns_probe=ok（新 5353 答对）" "$mark" "$T_DNS_FREEZE" net_expect dns_probe ok
  assert_from "client_dns 经 AHCTL_DNS→5353 答对（无顶层兜底）" "$mark" "$T_DNS_FREEZE" dns_via_5353_ok
  assert_from "net.dns_failover 回到 0（诊断位清除）" "$mark" "$T_DNS_FREEZE" net_expect dns_failover 0
  assert_now "data-plane fail_open 仍为 0" net_expect fail_open 0
  assert_now "旧 AHCTL_DNS_TOP 顶层不存在（单解析器）" dns_top_absent
  assert_now "net.fallback_alive=1（5354 应急 base 在线）" net_expect fallback_alive 1
  printf '  · 恢复: kill -CONT %s（若 owner 已重启/替换则不碰新进程）\n' "$p"
  if ! restore_stopped "$p" "$st"; then
    restore_failed "无法 SIGCONT dnsmasq pid=$p" "kill -CONT $p ; sh $MODDIR/tools/netmon.sh dns restart"
  fi
  mark2=$(now_cs)
  assert_from "5353 探针恢复（net.dns_probe=ok）" "$mark2" "$T_DNS_RECOVER" net_expect dns_probe ok
  assert_from "旧 AHCTL_DNS_TOP 顶层不存在" "$mark2" "$T_DNS_RECOVER" dns_top_absent
  assert_from "net.dns_failover=0" "$mark2" "$T_DNS_RECOVER" net_expect dns_failover 0
  assert_from "client_dns 经 AHCTL_DNS→5353 答对" "$mark2" "$T_DNS_RECOVER" dns_via_5353_ok
  assert_from "netctl audit 0" "$mark2" "$T_DNS_RECOVER" audit_ok
  finish_scenario
}

scn_singbox_kill() {
  local old st mark
  old=$(find_singbox_pid) || { skip_scenario "找不到已验证的模块 sing-box（pidof/state + cmdline 含 auto_hotspot/tunshare）"; return 0; }
  st=$(proc_starttime "$old")
  [ -n "$st" ] || { skip_scenario "读不到 sing-box pid=$old 的 starttime"; return 0; }
  printf '  · 目标: sing-box pid=%s start=%s\n' "$old" "$st"
  snapshot_scenario singbox-kill
  if ! kill -KILL "$old" 2>/dev/null; then
    restore_failed "无法 KILL sing-box pid=$old" "sh $MODDIR/tools/supervisor.sh restart tunshare"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: kill -KILL %s（已校验 cmdline）\n' "$old"
  assert_from "故障窗口：20450 撤销且 client_route 直连" "$mark" "$T_WITHDRAW" sbkill_window_ok
  if [ "$HAVE_DIG" = 1 ]; then
    # 1.78 单解析器：fail_open 后需等 stabilityd 发现 + 5353 换上游重启；单独用 DNS 阈值
    assert_from "故障窗口：client_dns 仍答对（5353 fail_open 换上游）" "$mark" "$T_DNS_FAILOPEN" client_dns_ok
  else
    warn_note "dig 不存在，跳过故障窗口 client_dns 断言"
  fi
  assert_from "sing-box 新 pid 且 20450 恢复" "$mark" "$T_SB_RECOVER" singbox_back "$old"
  assert_from "netctl audit 0" "$mark" "$T_SB_RECOVER" audit_ok
  finish_scenario
}

scn_tunshare_kill() {
  local old st mark
  if ! supervisor_running; then
    skip_scenario "未检测到 tools/supervisor.sh 运行（无 supervisor 不会拉起被 KILL 的 tunshare）；不注入"
    return 0
  fi
  old=$(find_tunshare_pid) || { skip_scenario "没有已验证的 tunshare pid（$TUNSHARE_PIDF）"; return 0; }
  st=$(proc_starttime "$old")
  [ -n "$st" ] || { skip_scenario "读不到 tunshare pid=$old 的 starttime"; return 0; }
  printf '  · 目标: tunshare pid=%s start=%s\n' "$old" "$st"
  snapshot_scenario tunshare-kill
  if ! kill -KILL "$old" 2>/dev/null; then
    restore_failed "无法 KILL tunshare pid=$old" "sh $MODDIR/tools/supervisor.sh restart tunshare"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: kill -KILL %s（已校验 cmdline；supervisor 负责拉起）\n' "$old"
  assert_from "故障窗口：无黑洞（20450 撤→直连，或 20450 仍在但 sb0+sing-box 有效）" "$mark" "$T_WITHDRAW" tunshare_window_ok
  if [ "$HAVE_DIG" = 1 ]; then
    assert_from "故障窗口：client_dns 仍答对（5353 fail_open 换上游）" "$mark" "$T_DNS_FAILOPEN" client_dns_ok
  else
    warn_note "dig 不存在，跳过故障窗口 client_dns 断言"
  fi
  assert_from "新 tunshare pid 且 20450 恢复" "$mark" "$T_TS_RECOVER" tunshare_back "$old"
  assert_from "netctl audit 0" "$mark" "$T_TS_RECOVER" audit_ok
  finish_scenario
}

scn_stabilityd_kill() {
  local old st mark
  if ! supervisor_running; then
    skip_scenario "未检测到 tools/supervisor.sh 运行（无法保证重新拉起 stabilityd）；不注入"
    return 0
  fi
  old=$(find_stabilityd_pid) || { skip_scenario "没有已验证的 stabilityd pid（$STABILITYD_PIDF）"; return 0; }
  st=$(proc_starttime "$old")
  [ -n "$st" ] || { skip_scenario "读不到 stabilityd pid=$old 的 starttime"; return 0; }
  printf '  · 目标: stabilityd pid=%s start=%s\n' "$old" "$st"
  snapshot_scenario stabilityd-kill
  if ! kill -KILL "$old" 2>/dev/null; then
    restore_failed "无法 KILL stabilityd pid=$old" "sh $MODDIR/tools/supervisor.sh restart stabilityd"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: kill -KILL %s（已校验 cmdline；supervisor 负责拉起）\n' "$old"
  assert_from "新 stabilityd pid 出现" "$mark" "$T_SD_RESPAWN" stabilityd_respawned "$old"
  assert_from "健康状态与审计恢复（vpn=up/dns_probe=ok/fail_open=0/20450/client 路由/client_dns）" "$mark" "$T_SD_RECOVER" baseline_ok
  assert_from "netctl audit 0" "$mark" "$T_SD_RECOVER" audit_ok
  finish_scenario
}

scn_stabilityd_freeze() {
  local p st mark mark2 auto_ok=0
  p=$(find_stabilityd_pid) || { skip_scenario "没有已验证的 stabilityd pid（$STABILITYD_PIDF）"; return 0; }
  st=$(proc_starttime "$p")
  [ -n "$st" ] || { skip_scenario "读不到 stabilityd pid=$p 的 starttime"; return 0; }
  printf '  · 目标: stabilityd pid=%s start=%s\n' "$p" "$st"
  snapshot_scenario stabilityd-freeze
  if ! inject_stop "$p" "$st"; then
    restore_failed "无法冻结 stabilityd($p): $WHY" "kill -STOP $p"
    return 0
  fi
  mark=$(now_cs)
  printf '  · 注入: kill -STOP %s（不重启；由 tunshare/netctl 的 stale 路径驱动 fail-open）\n' "$p"
  # 先断言「无人工触发」的自动路径；失败时再用 lead 允许的手动 reconcile fallback 验证 stale 策略本身。
  if assert_from "stale 自动 fail-open（20450 撤/直连/5353 单解析器仍答对/netctl.fail_open=1/audit 0）" "$mark" "$T_SD_FREEZE_FO" sd_freeze_state_ok; then
    auto_ok=1
  fi
  if [ "$auto_ok" = 0 ]; then
    assert_wait "net.json 过期 >16s（等 stale 生效）" "$T_SD_FREEZE_FALLBACK" net_age_ge 16
    printf '  ! 自动 reconcile 路径未在 %ss 内达成；按 lead 决策做 fallback：手动 sh tools/netctl.sh reconcile --force 一次，单独再断言 stale 系统态\n' "$T_SD_FREEZE_FO"
    sh "$NETCTL" reconcile --force >/dev/null 2>&1
    assert_wait "fallback（手动 reconcile）后 stale 系统态成立" "$T_SD_FREEZE_FALLBACK" sd_freeze_state_ok
  fi
  printf '  · 恢复: kill -CONT %s\n' "$p"
  if ! restore_stopped "$p" "$st"; then
    restore_failed "无法 SIGCONT stabilityd pid=$p" "kill -CONT $p"
  fi
  mark2=$(now_cs)
  assert_from "恢复：20450 回来" "$mark2" "$T_SD_FREEZE_RECOVER" rule_pref_present 20450
  assert_from "恢复：旧 AHCTL_DNS_TOP 顶层不存在" "$mark2" "$T_SD_FREEZE_RECOVER" dns_top_absent
  assert_from "恢复：net.json fail_open=0" "$mark2" "$T_SD_FREEZE_RECOVER" net_expect fail_open 0
  assert_from "恢复：netctl audit 0" "$mark2" "$T_SD_FREEZE_RECOVER" audit_ok
  assert_from "恢复：健康基线（vpn=up/dns_probe=ok/client_dns ok）" "$mark2" "$T_SD_FREEZE_RECOVER" baseline_ok
  finish_scenario
}

scn_vpn_absent() {
  local vif mark mark2
  vif=$(detect_vif) || { skip_scenario "找不到 VPN 接口（nl_tun_iface / vpn.json tun）"; return 0; }
  ip link show dev "$vif" >/dev/null 2>&1 || { skip_scenario "VPN 接口 $vif 不存在"; return 0; }
  iface_is_up "$vif" || { skip_scenario "VPN 接口 $vif 当前不是 UP"; return 0; }
  printf '  · 目标: 真实 VPN 接口 %s（当前 up）\n' "$vif"
  snapshot_scenario vpn-absent
  UNDO_LINK=$vif
  if ! ip link set "$vif" down 2>/dev/null; then
    UNDO_LINK=""
    restore_failed "ip link set $vif down 失败" "ip link set $vif up"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: ip link set %s down（真实 VPN；全局 trap 必 up）\n' "$vif"
  assert_from "fail-open：20450 已撤销" "$mark" "$T_VPN_ABSENT" rule_pref_absent 20450
  assert_from "fail-open：client_route 直连" "$mark" "$T_VPN_ABSENT" client_route_expect direct
  assert_from "fail-open：net.fail_open=1" "$mark" "$T_VPN_ABSENT" net_expect fail_open 1
  assert_from "fail-open：net.dns_failover=1" "$mark" "$T_VPN_ABSENT" net_expect dns_failover 1
  assert_from "fail-open：net.fallback_alive=1" "$mark" "$T_VPN_ABSENT" net_expect fallback_alive 1
  assert_from "fail-open：client_dns 经 AHCTL_DNS→5353 仍答对（fail_open 换上游，无顶层）" "$mark" "$T_VPN_ABSENT" dns_via_5353_ok
  assert_from "fail-open：netctl audit 0" "$mark" "$T_VPN_ABSENT" audit_ok
  printf '  · 恢复: ip link set %s up\n' "$vif"
  mark2=$(now_cs)
  if restore_link "$vif"; then
    UNDO_LINK=""
  else
    restore_failed "VPN 接口 $vif 未能恢复 up（可能被 VPN App 重建/删除）；请检查 VPN 并重连" "ip link set $vif up ; sh $NETCTL reconcile --force"
  fi
  assert_from "恢复：net.vpn=up" "$mark2" "$T_VPN_RECOVER" net_expect vpn up
  assert_from "恢复：20450 回来" "$mark2" "$T_VPN_RECOVER" rule_pref_present 20450
  assert_from "恢复：旧 AHCTL_DNS_TOP 顶层不存在" "$mark2" "$T_VPN_RECOVER" dns_top_absent
  assert_from "恢复：net.fail_open=0" "$mark2" "$T_VPN_RECOVER" net_expect fail_open 0
  assert_from "恢复：net.dns_failover=0" "$mark2" "$T_VPN_RECOVER" net_expect dns_failover 0
  if [ "$HAVE_DIG" = 1 ]; then
    assert_from "恢复：net.dns_probe=ok" "$mark2" "$T_VPN_RECOVER" net_expect dns_probe ok
    assert_from "恢复：client_dns 经 AHCTL_DNS→5353 答对" "$mark2" "$T_VPN_RECOVER" dns_via_5353_ok
  fi
  assert_from "恢复：netctl audit 0" "$mark2" "$T_VPN_RECOVER" audit_ok
  assert_from "恢复：健康基线" "$mark2" "$T_VPN_RECOVER" baseline_ok
  finish_scenario
}

scn_rule_drift() {
  local line mark
  line=$(pref_line 20450)
  [ -n "$line" ] || { skip_scenario "没有 20450 ip rule 可删"; return 0; }
  printf '  · 目标: 删除一条 20450 rule：%s\n' "$line"
  snapshot_scenario rule-drift
  if ! ip rule del pref 20450 2>/dev/null; then
    restore_failed "ip rule del pref 20450 失败" "sh $NETCTL reconcile --force"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: ip rule del pref 20450（只删一条；不手动恢复，靠周期 reconcile）\n'
  assert_now "netctl audit 检测到 ip rule 漂移（rc!=0）" audit_detects_drift
  assert_from "stabilityd 周期 reconcile 自愈：netctl audit 0" "$mark" "$T_SELFHEAL" audit_ok
  assert_from "自愈：20450 恢复" "$mark" "$T_SELFHEAL" rule_pref_present 20450
  assert_from "自愈：client_route sb0" "$mark" "$T_SELFHEAL" client_route_expect sb0
  finish_scenario
}

scn_rule_drift_hook() {
  local mark kind=""
  snapshot_scenario rule-drift-hook
  if iptables -w 5 -t filter -D FORWARD -j AHCTL_FWD 2>/dev/null; then
    kind=fwd
  elif iptables -w 5 -t nat -D AHCTL_DNS 1 2>/dev/null; then
    kind=dns
  else
    skip_scenario "删不掉 AHCTL_FWD 钩子（可能本就没有），也删不掉 AHCTL_DNS 第 1 条规则；不注入"
    return 0
  fi
  DID_INJECT=1
  mark=$(now_cs)
  printf '  · 注入: 删除 %s（不手动恢复，靠周期 reconcile）\n' "$([ "$kind" = fwd ] && echo 'filter FORWARD → AHCTL_FWD 钩子' || echo 'nat AHCTL_DNS 第 1 条规则')"
  assert_now "netctl audit 检测到 ${kind} 漂移（rc!=0）" audit_detects_drift
  assert_from "stabilityd 周期 reconcile 自愈：netctl audit 0" "$mark" "$T_SELFHEAL" audit_ok
  assert_from "自愈：20450 仍在" "$mark" "$T_SELFHEAL" rule_pref_present 20450
  assert_from "自愈：client_route sb0" "$mark" "$T_SELFHEAL" client_route_expect sb0
  if [ "$kind" = fwd ]; then
    assert_from "自愈：filter FORWARD 的 AHCTL_FWD 钩子恢复" "$mark" "$T_SELFHEAL" fwd_hook_present
  fi
  finish_scenario
}

scn_manifest_check() {
  local m="$MODDIR/tools/manifest.sh" out rc okv
  if [ ! -f "$m" ]; then
    skip_scenario "tools/manifest.sh 不存在（manifest 校验器未落地）"
    return 0
  fi
  out=$(sh "$m" verify 2>&1); rc=$?
  printf '%s\n' "$out" | tail -n 6 | sed 's/^/    | /'
  if [ "$rc" = 0 ]; then
    PASS=$((PASS + 1)); printf '  ✓ manifest verify rc=0\n'
  else
    FAIL=$((FAIL + 1)); printf '  ✗ manifest verify rc=%s（期望 0）\n' "$rc"
  fi
  okv=$(state_get "$AH_STATE_DIR/integrity.json" ok 2>/dev/null)
  if [ "$okv" = 1 ]; then
    PASS=$((PASS + 1)); printf '  ✓ integrity.json ok=1\n'
  else
    FAIL=$((FAIL + 1)); printf '  ✗ integrity.json ok=%s（期望 1）\n' "${okv:-<空>}"
  fi
  finish_scenario
}

run_scenario() {
  case "$1" in
    dns-freeze)        scn_dns_freeze ;;
    singbox-kill)      scn_singbox_kill ;;
    tunshare-kill)     scn_tunshare_kill ;;
    stabilityd-kill)   scn_stabilityd_kill ;;
    stabilityd-freeze) scn_stabilityd_freeze ;;
    vpn-absent)        scn_vpn_absent ;;
    rule-drift)        scn_rule_drift ;;
    rule-drift-hook)   scn_rule_drift_hook ;;
    manifest-check)    scn_manifest_check ;;
    *) echo "内部错误: 未知场景 $1" >&2; FAIL=$((FAIL + 1)) ;;
  esac
}

# ------------------------------ 预检 / 锁 / 退出 ------------------------------
preflight_net() {
  local ifcs c
  [ "$(id -u 2>/dev/null)" = "0" ] || { echo "!! 需要 root 才能做网络故障注入（当前 uid=$(id -u 2>/dev/null)）" >&2; exit 2; }
  for c in ip iptables awk date; do
    command -v "$c" >/dev/null 2>&1 || { echo "!! 缺命令 $c" >&2; exit 2; }
  done
  [ -f "$NETCTL" ] || { echo "!! 缺 $NETCTL" >&2; exit 2; }
  [ -d "$AH_STATE_DIR" ] || { echo "!! 状态目录不存在：$AH_STATE_DIR（模块在运行吗？）" >&2; exit 2; }
  nl_refresh
  ifcs=$(nl_share_ifaces)
  [ -n "$ifcs" ] || { echo "!! 没有共享接口（AP/USB，nl_share_ifaces 为空），无法做客户端视角检查" >&2; exit 2; }
  echo "  · 模块: $MODDIR"
  echo "  · 共享接口: $ifcs ；客户端源: ${CLIENT_IP:-自动（nl_client_src：邻居表，否则网段 .100）}"
  echo "  · 状态目录: $AH_STATE_DIR ；netctl: $NETCTL"
  if [ "$HAVE_DIG" = 1 ]; then
    echo "  · dig: $DRILL_DIG ；DNS 金丝雀: $DRILL_DNS_NAME A → $DRILL_DNS_EXPECT"
  else
    warn_note "dig 不存在（$DRILL_DIG）→ dns-freeze 将 SKIP；其他场景的 client_dns 断言跳过并警告"
  fi
  [ "$HAVE_CURL" = 1 ] || warn_note "curl 不存在 → client_http 断言跳过"
  if [ -f "$MODDIR/tools/supervisor.sh" ] && supervisor_running; then
    echo "  · supervisor: 运行中（tunshare-kill / stabilityd-kill 可用）"
  else
    echo "  ! supervisor 未运行/不存在 → tunshare-kill 与 stabilityd-kill 会 SKIP，不注入"
  fi
  [ -f "$MODDIR/tools/manifest.sh" ] || echo "  ! tools/manifest.sh 不存在 → manifest-check 会 SKIP"
  return 0
}

acquire_lock() {
  local op=""
  # 注意：toybox flock 只认「subshell 重定向」继承的 fd；mksh 的 `exec 9>>file` 会给 fd 9
  # 打 CLOEXEC，外部 flock 进程看不到它 → "Bad file descriptor"（2026-12-17 设备实测）。
  # drill 要跨整个运行期持锁，不能像 supervisor 那样 subshell+exec 自己重跑，所以这里
  # 固定用 mkdir 目录锁 + pid 存活清理（设备/本地都可靠）。
  LOCKDIR="${DRILL_LOCK}.d"
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    [ -f "$LOCKDIR/pid" ] && op=$(cat "$LOCKDIR/pid" 2>/dev/null)
    if [ -n "$op" ] && ! kill -0 "$op" 2>/dev/null; then
      rm -f "$LOCKDIR/pid" 2>/dev/null
      rmdir "$LOCKDIR" 2>/dev/null
      mkdir "$LOCKDIR" 2>/dev/null || { echo "!! 无法获取锁目录 $LOCKDIR" >&2; return 1; }
    else
      echo "!! 另一个 drill 正在运行（$LOCKDIR，pid=${op:-?}）；本次不运行" >&2
      return 1
    fi
  fi
  printf '%s\n' "$$" > "$LOCKDIR/pid" 2>/dev/null
  LOCK_MODE=mkdir
  return 0
}

release_lock() {
  if [ "$LOCK_MODE" = "mkdir" ] && [ -n "$LOCKDIR" ]; then
    rm -f "$LOCKDIR/pid" 2>/dev/null
    rmdir "$LOCKDIR" 2>/dev/null
  fi
  return 0
}

print_summary() {
  local total=""
  [ -n "$RUN_START_CS" ] && total="；用时 $(fmt_dur $(( $(now_cs) - RUN_START_CS )))"
  echo
  echo "==== drill 结果：通过 $PASS，失败 $FAIL，跳过 $SKIP，警告 $WARN，恢复失败 $RESTORE_FAILED$total ===="
  [ "$FAIL" -gt 0 ] && echo "✗ 有断言失败，见上方 ✗ 行。"
  [ "$SKIP" -gt 0 ] && echo "! 有场景被跳过（环境不满足，见上方 SKIP 行）；DRILL_STRICT=1 可让 SKIP 也返回非 0。"
  [ "$RESTORE_FAILED" -gt 0 ] && echo "‼‼ 有恢复失败未确认；按上方恢复命令人工处理后才能再跑。"
  if [ "$FAIL" -eq 0 ] && [ "$RESTORE_FAILED" -eq 0 ] && [ "$SKIP" -eq 0 ]; then
    echo "全部通过。"
  fi
}

final_exit() { # rc
  local rc="$1"
  if [ "$IN_FINAL" = 1 ]; then exit "$rc"; fi
  IN_FINAL=1
  trap '' 0 1 2 15
  if [ "$CLEANUP_DONE" != 1 ]; then
    CLEANUP_DONE=1
    if [ "$DID_INJECT" = 1 ] || [ -n "$UNDO_STOPPED" ] || [ -n "$UNDO_LINK" ]; then
      printf '\n== 退出清理（trap） ==\n'
      drill_restore_faults
      if [ "$NEED_NET" = 1 ]; then
        if wait_baseline "$T_CLEANUP"; then
          printf '  ✓ 退出清理后基线恢复（%s）\n' "$(fmt_dur "$BASELINE_CS")"
        else
          FAIL=$((FAIL + 1))
          restore_failed "退出时基线未恢复：$WHY" "sh $NETCTL reconcile --force ; sh $NETCTL audit ; sh $MODDIR/tools/supervisor.sh status"
          print_recovery_help
        fi
      fi
    fi
    release_lock
    print_summary
  fi
  if [ "$FAIL" -gt 0 ] || [ "$RESTORE_FAILED" -gt 0 ]; then
    [ "$rc" = 0 ] && rc=1
  fi
  if [ "${DRILL_STRICT:-0}" = 1 ] && [ "$SKIP" -gt 0 ]; then
    [ "$rc" = 0 ] && rc=1
  fi
  exit "$rc"
}

apply_scale() {
  [ "$SCALE" = 1 ] && return 0
  T_BASELINE=$((T_BASELINE * SCALE)); T_CLEANUP=$((T_CLEANUP * SCALE)); T_HTTP=$((T_HTTP * SCALE))
  T_WITHDRAW=$((T_WITHDRAW * SCALE)); T_DNS_FREEZE=$((T_DNS_FREEZE * SCALE)); T_DNS_RECOVER=$((T_DNS_RECOVER * SCALE))
  T_DNS_FAILOPEN=$((T_DNS_FAILOPEN * SCALE))
  T_SB_RECOVER=$((T_SB_RECOVER * SCALE)); T_TS_RECOVER=$((T_TS_RECOVER * SCALE))
  T_SD_RESPAWN=$((T_SD_RESPAWN * SCALE)); T_SD_RECOVER=$((T_SD_RECOVER * SCALE))
  T_SD_FREEZE_FO=$((T_SD_FREEZE_FO * SCALE)); T_SD_FREEZE_FALLBACK=$((T_SD_FREEZE_FALLBACK * SCALE))
  T_SD_FREEZE_RECOVER=$((T_SD_FREEZE_RECOVER * SCALE))
  T_VPN_ABSENT=$((T_VPN_ABSENT * SCALE)); T_VPN_RECOVER=$((T_VPN_RECOVER * SCALE))
  T_SELFHEAL=$((T_SELFHEAL * SCALE))
  return 0
}

is_ipv4() {
  printf '%s\n' "$1" | awk -F. '
    NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i + 0 > 255) exit 1 }
    END { }' 2>/dev/null
}

main() {
  local LIST_ONLY=0 YES=0 SELECTED="" raw id valid n idx desc meta
  local SCENARIO_ARGS=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --list|-l) LIST_ONLY=1; shift ;;
      --yes|-y) YES=1; shift ;;
      --client)
        [ "$#" -ge 2 ] || { echo "--client 需要 IP 参数" >&2; usage; exit 2; }
        CLIENT_IP=$2; shift 2 ;;
      --client=*) CLIENT_IP=${1#--client=}; shift ;;
      --scale)
        [ "$#" -ge 2 ] || { echo "--scale 需要数字参数" >&2; usage; exit 2; }
        SCALE=$2; shift 2 ;;
      --scale=*) SCALE=${1#--scale=}; shift ;;
      -h|--help) usage; exit 0 ;;
      --) shift; while [ "$#" -gt 0 ]; do SCENARIO_ARGS="$SCENARIO_ARGS $1"; shift; done ;;
      -*) echo "未知选项: $1" >&2; usage; exit 2 ;;
      *) SCENARIO_ARGS="$SCENARIO_ARGS $1"; shift ;;
    esac
  done
  case "$SCALE" in ''|*[!0-9]*) echo "--scale 必须是 1..50 的整数: [$SCALE]" >&2; exit 2 ;; esac
  if [ "$SCALE" -lt 1 ] || [ "$SCALE" -gt 50 ]; then echo "--scale 超出范围 1..50: $SCALE" >&2; exit 2; fi
  apply_scale
  if [ -n "$CLIENT_IP" ]; then
    if ! is_ipv4 "$CLIENT_IP"; then echo "--client 不是合法 IPv4: $CLIENT_IP" >&2; exit 2; fi
  fi
  if [ "$LIST_ONLY" = 1 ]; then list_scenarios; exit 0; fi
  if [ -n "$SCENARIO_ARGS" ]; then
    for raw in $(printf '%s' "$SCENARIO_ARGS" | tr ',' ' '); do
      if [ "$raw" = "all" ]; then
        for id in $SCENARIO_IDS; do
          case " $SELECTED " in *" $id "*) ;; *) SELECTED="$SELECTED $id" ;; esac
        done
        continue
      fi
      valid=0
      case " $SCENARIO_IDS " in *" $raw "*) valid=1 ;; esac
      if [ "$valid" != 1 ]; then
        echo "未知场景: $raw" >&2
        list_scenarios
        exit 2
      fi
      case " $SELECTED " in *" $raw "*) ;; *) SELECTED="$SELECTED $raw" ;; esac
    done
    SELECTED=$(printf '%s' "$SELECTED" | sed 's/^ *//; s/ *$//')
    [ -n "$SELECTED" ] || { echo "没有选择任何场景" >&2; exit 2; }
  else
    SELECTED="$SCENARIO_IDS"
  fi
  if [ "$YES" != 1 ]; then
    echo "拒绝运行：drill 会注入故障（冻结/杀模块进程、改 ip rule/iptables；vpn-absent 会把真实 VPN 接口 link down）。"
    echo "确认请在命令中显式加 --yes（所有场景统一要求）。"
    echo
    list_scenarios
    exit 2
  fi
  for id in $SELECTED; do
    [ "$id" = "manifest-check" ] || NEED_NET=1
  done
  load_runtime
  if [ "$NEED_NET" = 1 ]; then preflight_net; fi
  RUN_START_CS=$(now_cs)
  trap 'final_exit $?' 0
  trap 'exit 129' 1
  trap 'exit 130' 2
  trap 'exit 143' 15
  if [ "$NEED_NET" = 1 ]; then
    acquire_lock || exit 2
    echo "== 注入前基线检查 =="
    if wait_baseline "$T_BASELINE"; then
      printf '  ✓ 基线健康（%s，等待上限 %ss）：health up / client_dns ok / audit 0 / 20450 / 客户端路由 sb0\n' "$(fmt_dur "$BASELINE_CS")" "$T_BASELINE"
    else
      FAIL=$((FAIL + 1))
      printf '  ✗ 基线不健康（等了 %s，上限 %ss）：%s\n' "$(fmt_dur "$BASELINE_CS")" "$T_BASELINE" "$WHY"
      show_net_brief
      printf '  先修复基线再演练：sh %s/tools/netctl.sh audit ; cat %s\n' "$NETCTL" "$NET_JSON"
      exit 1
    fi
    if [ "$HAVE_CURL" = 1 ]; then
      assert_wait "client_http 基线（$DRILL_HTTP_URL）" "$T_HTTP" client_http_ok
    else
      warn_note "curl 不存在，client_http 断言跳过"
    fi
  fi
  n=0
  for id in $SELECTED; do n=$((n + 1)); done
  idx=0
  for id in $SELECTED; do
    idx=$((idx + 1))
    meta=$(scenario_meta "$id") || meta="?|?"
    desc=${meta#*|}
    echo
    echo "== [$idx/$n] $id — $desc =="
    SCN_FAIL_BEFORE=$FAIL
    SCN_SKIP_BEFORE=$SKIP
    run_scenario "$id"
    if [ "$ABORT_AFTER" = 1 ]; then
      echo "!! 基线未恢复，已中止剩余场景（不再注入）"
      break
    fi
  done
  exit 0
}

main "$@"
