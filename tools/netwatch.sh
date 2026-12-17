#!/system/bin/sh
# tools/netwatch.sh —— 兼容入口：bin/ah-netd（NETLINK_ROUTE 事件）优先，失败时退回旧 shell 循环
#
# 历史：本脚本原来是 `ip monitor link | while read → netctl reconcile --force` 的薄事件源
# （docs/28：只触发，不写内核规则）。现在主实现是 Go 的 bin/ah-netd（源码 src/ahnetd）：
#   - 订阅 NETLINK_ROUTE 的 link / addr / route / rule（IPv4+IPv6），去抖/合并后写唤醒文件
#     （AH_WAKE，默认 /data/local/tmp/ah_state/wake）并调用 netctl reconcile --force；
#   - 保留 NETWATCH_PID 与 `stop` CLI；supervisor 的 netwatch 槽位（sh tools/netwatch.sh）不变。
# 如果 bin/ah-netd 缺失、不可执行或 --check 失败（没有构建产物 / ABI 不符 / 无 netlink 权限），
# 自动退回旧的 `ip monitor link` 循环（同样写 wake + 调 netctl，不写任何内核规则）。
# 回退事件源可用 NETWATCH_MONITOR 覆盖（默认 "link"；设备上确认 toybox 支持后可试
# "link address route rule"；不支持时保持默认最稳）。
#
# 本脚本与 ah-netd 都只调用 tools/netctl.sh reconcile --force；不直接写 iptables / ip rule / route。
set -u

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
# 仅离线测试：测试可用 AH_NETWATCH_TEST_PATH 放 mock ip/pgrep（设备上不要设置）。
[ -n "${AH_NETWATCH_TEST_PATH:-}" ] && PATH="$AH_NETWATCH_TEST_PATH:$PATH"
export PATH

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=${NETWATCH_LOG:-${AH_LOG:-/data/local/tmp/auto_hotspot.log}}
PIDF=${NETWATCH_PID:-/data/local/tmp/netwatch.pid}
BIN="$MODDIR/bin/ah-netd"
NETCTL=${AH_NETCTL:-"$MODDIR/tools/netctl.sh"}
WAKE=${AH_WAKE:-}
if [ -z "$WAKE" ]; then
  WAKE="${AH_STATE_DIR:-/data/local/tmp/ah_state}/wake"
fi

log() { echo "[$(date '+%m-%d %H:%M:%S')] [netwatch] $*" >> "$LOG" 2>/dev/null; }

# 进程是否活着（/proc 存在且不是僵尸）；只用于 stop 等待。
_alive() {
  [ -d "/proc/$1" ] || return 1
  _st=$(awk '{sub(/^.*\) /, ""); print $1}' "/proc/$1/stat" 2>/dev/null)
  case "$_st" in Z|X|x|"") return 1 ;; esac
  return 0
}

# 直接子进程列表：优先 toybox pgrep（设备）；没有 pgrep 时单次 awk 扫 /proc 兜底。
# 1.79：MSYS/Git Bash 的 sh 里没有 pgrep，旧兜底逐文件 fork awk（/proc 有几百个）在负载下
# 可 >2s → stop 的 2s 等待超时后 KILL → 子 shell wait rc=137（tests/test_netd 偶发红）。
# 改成一次 awk 处理全部 stat（同样在设备上作为 pgrep 空结果的兜底）。
_children() {
  local _pg
  if command -v pgrep >/dev/null 2>&1; then
    _pg=$(pgrep -P "$1" 2>/dev/null)
    if [ -n "$_pg" ]; then printf '%s\n' "$_pg"; return 0; fi
  fi
  awk -v pp="$1" '
    { f=FILENAME; sub(/^.*\/proc\//, "", f); sub(/\/stat$/, "", f);
      s=$0; sub(/^.*\) /, "", s); split(s, a, " ");
      if (a[2] == pp) print f }' /proc/[0-9]*/stat 2>/dev/null
  return 0
}

# ---------------- stop（Go 后端与 shell 回退共用；pid + cmdline 校验） ----------------
if [ "${1:-}" = "stop" ]; then
  p=$(cat "$PIDF" 2>/dev/null | tr -d ' \r\n')
  case "$p" in
    ''|*[!0-9]*) rm -f "$PIDF"; exit 0 ;;
  esac
  if [ "$p" = "$$" ] || [ ! -d "/proc/$p" ]; then
    rm -f "$PIDF"
    exit 0
  fi
  # 防止 PID 复用误杀：只接受 cmdline 像 netwatch / ah-netd 的进程（旧版不校验，这里更保守）。
  _cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
  case "$_cmd" in
    *ah-netd*|*ahnetd*|*netwatch*) ;;
    *) rm -f "$PIDF"; exit 0 ;;
  esac
  # 旧版：先杀直接子进程（fallback 的 ip monitor/while、ah-netd 的 netctl），再 TERM 主进程。
  for c in $(_children "$p"); do kill "$c" 2>/dev/null; done
  kill "$p" 2>/dev/null
  # 若它是进程组长（如 setsid 启动），负 PID 结束整组；不是组长时该组不存在，kill 无副作用。
  kill -TERM -- "-$p" 2>/dev/null
  _i=0
  while [ "$_i" -lt 20 ] && _alive "$p"; do
    sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || break
    _i=$((_i + 1))
  done
  if _alive "$p"; then
    kill -KILL "$p" 2>/dev/null
    kill -KILL -- "-$p" 2>/dev/null
  fi
  [ "$(cat "$PIDF" 2>/dev/null | tr -d ' \r\n')" = "$p" ] && rm -f "$PIDF"
  exit 0
fi

# ---------------- 单实例（旧逻辑）：pid 活着且 cmdline 是 netwatch / ah-netd → 直接退出 0 ----------------
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null | tr -d ' \r\n')
  if [ -n "$old" ] && [ "$old" != "$$" ] && [ -d "/proc/$old" ]; then
    _oc=$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)
    case "$_oc" in
      *" stop"|*" --check"|*" --version"|*" check"|*" version") ;;
      *ah-netd*|*ahnetd*|*netwatch*) exit 0 ;;
    esac
  fi
fi

# ---------------- 首选：bin/ah-netd（--check 通过才 exec，失败如实回退） ----------------
FB_REASON=""
if [ -f "$BIN" ]; then
  [ -x "$BIN" ] || chmod 755 "$BIN" 2>/dev/null
  if [ -x "$BIN" ]; then
    _chk=$("$BIN" --check 2>&1)
    _crc=$?
    if [ "$_crc" -eq 0 ]; then
      log "started (ah-netd netlink -> wake + netctl reconcile --force)"
      exec "$BIN" "$@"
      # exec 成功不会到这里；某些 shell 在 exec 失败后会继续 → 落到下面的 shell 回退。
      FB_REASON="exec failed: $BIN"
    else
      FB_REASON="--check failed: $(printf '%s' "$_chk" | tr '\n' ' ' | cut -c1-160)"
    fi
  else
    FB_REASON="not executable: $BIN"
  fi
else
  FB_REASON="missing: $BIN"
fi

# ---------------- 回退：旧 shell 事件循环（ip monitor link → wake + netctl reconcile） ----------------
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null | tr -d ' \r\n')
  if [ -n "$old" ] && [ "$old" != "$$" ] && [ -d "/proc/$old" ] \
     && case "$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)" in *"netwatch"*|*"ah-netd"*|*"ahnetd"*) true;; *) false;; esac; then
    exit 0
  fi
fi
printf '%s\n' "$$" > "$PIDF.$$" 2>/dev/null && mv -f "$PIDF.$$" "$PIDF" 2>/dev/null
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null

cleanup() {
  for c in $(_children "$$"); do kill "$c" 2>/dev/null; done
  [ "$(cat "$PIDF" 2>/dev/null | tr -d ' \r\n')" = "$$" ] && rm -f "$PIDF"
  return 0
}
trap 'cleanup' EXIT
trap 'cleanup; exit 0' TERM INT

# 与 Go 版同样的唤醒契约：原子替换为 unix 秒 epoch；stabilityd 在循环顶部消费。
write_wake() {
  _w=$WAKE
  [ -n "$_w" ] || _w=/data/local/tmp/ah_state/wake
  case "$_w" in */*) mkdir -p "${_w%/*}" 2>/dev/null ;; esac
  printf '%s\n' "$(date +%s)" > "$_w.tmp.$$" 2>/dev/null && mv -f "$_w.tmp.$$" "$_w" 2>/dev/null
}

MON_OBJS=${NETWATCH_MONITOR:-link}
log "started (fallback: ip monitor $MON_OBJS -> wake + netctl reconcile --force; ah-netd unavailable: $FB_REASON)"

# 只在事件到来时 reconcile；同一秒内的连发事件合并成一次（最多 1 次/秒）。
# shellcheck disable=SC2086
ip monitor $MON_OBJS 2>/dev/null | while IFS= read -r _line; do
  now=$(date +%s)
  if [ -n "${last:-}" ] && [ "$now" -le "$last" ]; then
    sleep 1
  fi
  write_wake
  if sh "$NETCTL" reconcile --force >/dev/null 2>&1; then
    log "event → wake + reconcile --force"
  else
    log "! event → wake + netctl reconcile --force failed"
  fi
  last=$(date +%s)
done
log "ip monitor ended; exiting"
exit 0
