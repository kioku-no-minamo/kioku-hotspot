#!/system/bin/sh
# tools/netwatch.sh —— 接口事件 → 触发 tools/netctl.sh reconcile --force（薄事件源）
#
# 只监听 `ip monitor link`，任何 link 事件都让 netctl 重新按 live 接口集合计算期望策略
# （接口消失由 netctl 自己从 20450/20500/... 里摘掉，不再由本脚本删规则/写标记）。
# 不写任何内核规则，不碰任何状态文件（netctl 是唯一 writer）。
# 由 supervisor 作为受管子进程运行；保留 PID 文件与 `stop` CLI 兼容旧卸载/重启脚本。

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=${NETWATCH_LOG:-${AH_LOG:-/data/local/tmp/auto_hotspot.log}}
PIDF=${NETWATCH_PID:-/data/local/tmp/netwatch.pid}
NETCTL="$MODDIR/tools/netctl.sh"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [netwatch] $*" >> "$LOG" 2>/dev/null; }

if [ "${1:-}" = "stop" ]; then
  p=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$p" ]; then
    for c in $(pgrep -P "$p" 2>/dev/null); do kill "$c" 2>/dev/null; done
    kill "$p" 2>/dev/null
    # netwatch 由 setsid 启动，负 PID 结束整个进程组（含 ip monitor/while）
    kill -TERM -- "-$p" 2>/dev/null
  fi
  rm -f "$PIDF"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"netwatch"*) true;; *) false;; esac; then
    exit 0
  fi
fi
printf '%s\n' "$$" > "$PIDF.$$" 2>/dev/null && mv -f "$PIDF.$$" "$PIDF" 2>/dev/null
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
cleanup() {
  for c in $(pgrep -P "$$" 2>/dev/null); do kill "$c" 2>/dev/null; done
  [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ] && rm -f "$PIDF"
  return 0
}
trap 'cleanup' EXIT
trap 'cleanup; exit 0' TERM INT
log "started (ip monitor link -> netctl reconcile --force)"

# 只在事件到来时 reconcile；同一秒内的连发事件合并成一次（最多 1 次/秒）。
ip monitor link 2>/dev/null | while IFS= read -r _line; do
  now=$(date +%s)
  if [ -n "${last:-}" ] && [ "$now" -le "$last" ]; then
    sleep 1
  fi
  if sh "$NETCTL" reconcile --force >/dev/null 2>&1; then
    log "link event → reconcile --force"
  else
    log "! link event → netctl reconcile --force failed"
  fi
  last=$(date +%s)
done
log "ip monitor ended; exiting"
exit 0
