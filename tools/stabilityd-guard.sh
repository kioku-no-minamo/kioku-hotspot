#!/system/bin/sh
# stabilityd-super 的父监督：1 秒检查，父监督被杀后立即拉起。
# 进程树：stabilityd-guard → stabilityd-super → stabilityd

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.guard.pid
LOCKD=/data/local/tmp/stabilityd.guard.lock
SUPER="$MODDIR/tools/stabilityd-super.sh"
STOP=/data/local/tmp/stabilityd.stop

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd-guard] $*" >> "$LOG"; }

alive() {
  local p="$1"
  [ -n "$p" ] && [ -d "/proc/$p" ] \
    && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q stabilityd-super
}

if [ "${1:-}" = "stop" ]; then
  touch "$STOP"
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  sp=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  [ -n "$sp" ] && kill "$sp" 2>/dev/null
  cp=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
  [ -n "$cp" ] && kill "$cp" 2>/dev/null
  # 旧版本/竞态可能留下多个 guard，按 cmdline 全部收掉。
  for d in /proc/[0-9]*; do
    q=${d#/proc/}
    [ "$q" = "$$" ] && continue
    tr '\0' ' ' < "$d/cmdline" 2>/dev/null | grep -q 'stabilityd-guard\.sh' && kill "$q" 2>/dev/null
  done
  rm -rf "$PIDF" "$LOCKD"
  log "stopped"
  exit 0
fi

# 原子单实例：daemon 启动时和 guard 自身启动可能并发，光看 PID 文件会双开。
if ! mkdir "$LOCKD" 2>/dev/null; then
  sleep 1
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q stabilityd-guard; then
    exit 0
  fi
  rm -rf "$LOCKD"
  mkdir "$LOCKD" 2>/dev/null || exit 0
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
trap 'rmdir "$LOCKD" 2>/dev/null; rm -f "$PIDF"; exit 0' TERM INT
rm -f "$STOP"

log "parent supervisor started"
while true; do
  [ -f "$STOP" ] && break
  p=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  if ! alive "$p"; then
    rm -f /data/local/tmp/stabilityd.super.pid
    setsid "$SUPER" >/dev/null 2>&1 &
    log "stabilityd-super missing; respawned"
  fi
  sleep 1
done
rm -f "$PIDF"
