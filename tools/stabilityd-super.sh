#!/system/bin/sh
# stabilityd 的父监督：1 秒检查子进程，子进程被杀后立即拉起。
# 这样即使 stabilityd 自己被 kill -9，也不用到 30 秒 daemon 轮询才恢复。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.super.pid
CHILD="$MODDIR/tools/stabilityd.sh"
STOP=/data/local/tmp/stabilityd.stop

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd-super] $*" >> "$LOG"; }

alive() {
  local p="$1"
  [ -n "$p" ] && [ -d "/proc/$p" ] \
    && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'stabilityd\.sh'
}

if [ "${1:-}" = "stop" ]; then
  touch "$STOP"
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  c=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
  [ -n "$c" ] && kill "$c" 2>/dev/null
  rm -f "$PIDF"
  log "stopped"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if alive "$old"; then exit 0; fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
rm -f "$STOP"
trap 'rm -f "$PIDF"; exit 0' TERM INT

log "parent supervisor started"
while true; do
  [ -f "$STOP" ] && break
  p=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
  if ! alive "$p"; then
    rm -f /data/local/tmp/stabilityd.pid
    setsid "$CHILD" >/dev/null 2>&1 &
    log "stabilityd missing; respawned"
  fi
  sleep 1
done
rm -f "$PIDF"
