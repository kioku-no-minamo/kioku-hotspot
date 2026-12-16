#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# stabilityd 的父监督：1 秒检查子进程，子进程被杀后立即拉起。
# 这样即使 stabilityd 自己被 kill -9，也不用到 30 秒 daemon 轮询才恢复。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.super.pid
CHILD="$MODDIR/tools/stabilityd.sh"
STOP=/data/local/tmp/stabilityd.stop

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd-super] $*" >> "$LOG"; }

# setsid 不是每个 ROM 都有；没有就退化成直接后台起，别让整棵守护树起不来。
spawn() {
  if command -v setsid >/dev/null 2>&1; then setsid "$@" >/dev/null 2>&1 &
  else "$@" >/dev/null 2>&1 & fi
}

alive() {
  local p="$1"
  [ -n "$p" ] && [ -d "/proc/$p" ] \
    && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'stabilityd.sh'*) true;; *) false;; esac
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
FAILS=0
while true; do
  [ -f "$STOP" ] && break
  p=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
  if ! alive "$p"; then
    rm -f /data/local/tmp/stabilityd.pid
    spawn "$CHILD"
    # 起不来时不要每秒刷一行：第一次记，之后每分钟记一次。
    FAILS=$((FAILS + 1))
    case "$FAILS" in
      1) log "stabilityd missing; respawned" ;;
      *) [ $((FAILS % 60)) -eq 0 ] && log "· stabilityd still missing after $FAILS attempts; respawn retried" ;;
    esac
  else
    [ "$FAILS" != 0 ] && log "· stabilityd is back (respawn attempts: $FAILS)"
    FAILS=0
  fi
  sleep 1
done
rm -f "$PIDF"
