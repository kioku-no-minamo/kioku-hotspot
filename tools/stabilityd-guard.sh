#!/system/bin/sh
# stabilityd-super 的父监督：1 秒检查，父监督被杀后立即拉起。
# 进程树：stabilityd-guard → stabilityd-super → stabilityd

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.guard.pid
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
  rm -f "$PIDF"
  log "已停止"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q stabilityd-guard; then
    exit 0
  fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
rm -f "$STOP"
trap 'rm -f "$PIDF"; exit 0' TERM INT

log "启动父监督"
while true; do
  [ -f "$STOP" ] && break
  p=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  if ! alive "$p"; then
    rm -f /data/local/tmp/stabilityd.super.pid
    setsid "$SUPER" >/dev/null 2>&1 &
    log "stabilityd-super 不在，已重新拉起"
  fi
  sleep 1
done
rm -f "$PIDF"
