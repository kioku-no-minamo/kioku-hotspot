#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# stabilityd-super 的父监督：1 秒检查，父监督被杀后立即拉起。
# 进程树：stabilityd-guard → stabilityd-super → stabilityd

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.guard.pid
LOCKD=/data/local/tmp/stabilityd.guard.lock
SUPER="$MODDIR/tools/stabilityd-super.sh"
STOP=/data/local/tmp/stabilityd.stop

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd-guard] $*" >> "$LOG"; }

# setsid 不是每个 ROM 都有；没有就退化成直接后台起，别让整棵守护树起不来。
spawn() {
  if command -v setsid >/dev/null 2>&1; then setsid "$@" >/dev/null 2>&1 &
  else "$@" >/dev/null 2>&1 & fi
}

alive() {
  local p="$1"
  [ -n "$p" ] && [ -d "/proc/$p" ] \
    && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"stabilityd-super"*) true;; *) false;; esac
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
    case "$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')" in *'stabilityd-guard.sh'*) true;; *) false;; esac && kill "$q" 2>/dev/null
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
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"stabilityd-guard"*) true;; *) false;; esac; then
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
FAILS=0
while true; do
  [ -f "$STOP" ] && break
  p=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  if ! alive "$p"; then
    rm -f /data/local/tmp/stabilityd.super.pid
    spawn "$SUPER"
    # 起不来时不要每秒刷一行（踩过 289 行空时间戳的互拉风暴）：
    # 第一次记，之后每分钟记一次。
    FAILS=$((FAILS + 1))
    case "$FAILS" in
      1) log "stabilityd-super missing; respawned" ;;
      *) [ $((FAILS % 60)) -eq 0 ] && log "· stabilityd-super still missing after $FAILS attempts; respawn retried" ;;
    esac
  else
    [ "$FAILS" != 0 ] && log "· stabilityd-super is back (respawn attempts: $FAILS)"
    FAILS=0
  fi
  sleep 1
done
rm -f "$PIDF"
