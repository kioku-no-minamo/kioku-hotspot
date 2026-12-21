#!/system/bin/sh
# 代理应用保活（默认关闭，由 config.conf 的 PROXY_KEEPALIVE 控制）
#
# 只做低风险动作：
#   - doze 白名单（dumpsys deviceidle whitelist）
#   - AppOps: RUN_ANY_IN_BACKGROUND / WAKE_LOCK = allow
#   - 代理进程 oom_score_adj 降到 -700（每 5 秒复核）
#   - 可选：进程不在了用 monkey 拉起（PROXY_RESTART=1，默认 0）
#
# 不会碰任何厂商清后台服务；ColorOS/小米/HyperOS 的后台限制请在设置里手动放行。
# 关闭或进程退出时会恢复模块自己改过的白名单/AppOps（预先就允许的项保持不动）。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
CONF="$MODDIR/config.conf"
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/auto_hotspot.proxyka.pid
STATE=/data/local/tmp/auto_hotspot.proxyka

PROXY_KEEPALIVE=0
PROXY_PKG=""
PROXY_RESTART=0
PKG=""
INVALID_LOGGED=""
MISS_SINCE=""

log() { echo "[$(date '+%m-%d %H:%M:%S')] [proxyka] $*" >> "$LOG"; }
state_get() { cat "$STATE/$1" 2>/dev/null; }
state_set() { mkdir -p "$STATE" 2>/dev/null; printf '%s\n' "$2" > "$STATE/$1" 2>/dev/null; }

read_cfg() {
  [ -f "$CONF" ] && . "$CONF" 2>/dev/null
  PROXY_KEEPALIVE=${PROXY_KEEPALIVE:-0}
  PROXY_PKG=${PROXY_PKG:-}
  PROXY_PKG=$(printf '%s' "$PROXY_PKG" | tr -d ' \r\n')
  PROXY_RESTART=${PROXY_RESTART:-0}
}

valid_pkg() {
  case "$1" in
    ''|android|com.android.systemui|com.android.settings|com.kiokunominamo.autohotspot|com.m.autohotspot) return 1 ;;
  esac
  case "$1" in
    *..*|.*|*.|*[!A-Za-z0-9._]*) return 1 ;;
  esac
  printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$'
}

pkg_installed() {
  pm list packages --user 0 2>/dev/null | cut -d: -f2 | grep -Fx "$1" >/dev/null 2>&1
}

appops_get() {
  cmd appops get "$1" "$2" 2>/dev/null \
    | sed -n 's/^[^:]*: *\([a-z]*\).*/\1/p' | head -1
}

whitelisted() {
  case "$(dumpsys deviceidle whitelist 2>/dev/null)" in *",$1,"*) true;; *) false;; esac
}

pids_of() {
  ps -A -o PID,ARGS 2>/dev/null \
    | awk -v p="$1" '$2 == p || index($2, p ":") == 1 { print $1 }'
}

set_adj() {
  local pid="$1" want=-700 cur
  [ -d "/proc/$pid" ] || return 1
  cur=$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)
  case "$cur" in ''|*[!0-9-]*) return 1 ;; esac
  [ "$cur" -le "$want" ] && return 0
  printf '%s\n' "$want" > "/proc/$pid/oom_score_adj" 2>/dev/null || return 1
  return 0
}

restore() {
  local old prev
  [ -d "$STATE" ] || return 0
  old=$(state_get pkg)
  [ -n "$old" ] || { rm -rf "$STATE"; return 0; }
  if [ "$(state_get wl_added)" = "1" ]; then
    dumpsys deviceidle whitelist -"$old" >/dev/null 2>&1
  fi
  prev=$(state_get run_prev)
  [ -n "$prev" ] && cmd appops set "$old" RUN_ANY_IN_BACKGROUND "$prev" >/dev/null 2>&1
  prev=$(state_get wake_prev)
  [ -n "$prev" ] && cmd appops set "$old" WAKE_LOCK "$prev" >/dev/null 2>&1
  rm -rf "$STATE"
}

apply() {
  local pkg="$1" was prev
  [ -n "$pkg" ] || return 1
  # 先恢复上一个包（如果换过包）
  old=$(state_get pkg)
  [ -n "$old" ] && [ "$old" != "$pkg" ] && restore

  mkdir -p "$STATE" 2>/dev/null
  state_set pkg "$pkg"
  state_set applied 1

  was=0
  whitelisted "$pkg" && was=1
  if [ "$was" = 0 ]; then
    dumpsys deviceidle whitelist +"$pkg" >/dev/null 2>&1
    state_set wl_added 1
  else
    state_set wl_added 0
  fi

  prev=$(appops_get "$pkg" RUN_ANY_IN_BACKGROUND)
  [ -n "$prev" ] || prev=default
  state_set run_prev "$prev"
  [ "$prev" = "allow" ] || cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1

  prev=$(appops_get "$pkg" WAKE_LOCK)
  [ -n "$prev" ] || prev=default
  state_set wake_prev "$prev"
  [ "$prev" = "allow" ] || cmd appops set "$pkg" WAKE_LOCK allow >/dev/null 2>&1

  # 守护自己尽量别被 LMK 先挑中
  printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
  log "enabled: $pkg (allowlist + AppOps, auto-relaunch=$PROXY_RESTART)"
}

ensure() {
  local pkg="$1" prev
  [ -n "$pkg" ] || return 0
  if [ "$(state_get wl_added)" = "1" ] && ! whitelisted "$pkg"; then
    dumpsys deviceidle whitelist +"$pkg" >/dev/null 2>&1
  fi
  prev=$(appops_get "$pkg" RUN_ANY_IN_BACKGROUND)
  [ "$prev" = "allow" ] || cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
  prev=$(appops_get "$pkg" WAKE_LOCK)
  [ "$prev" = "allow" ] || cmd appops set "$pkg" WAKE_LOCK allow >/dev/null 2>&1
}

status_out() {
  local pids pid adj
  read_cfg
  pids=$(pids_of "$PROXY_PKG" 2>/dev/null | tr '\n' ' ')
  pid=${pids%% *}
  adj=""
  [ -n "$pid" ] && adj=$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)
  echo "on=$PROXY_KEEPALIVE"
  echo "pkg=$PROXY_PKG"
  echo "restart=$PROXY_RESTART"
  echo "pids=$pids"
  echo "pid=$pid"
  echo "adj=$adj"
  echo "whitelist=$(whitelisted "$PROXY_PKG" 2>/dev/null && echo 1 || echo 0)"
  echo "applied=$([ -f "$STATE/applied" ] && echo 1 || echo 0)"
  if [ "$PROXY_KEEPALIVE" != "1" ]; then
    echo "state=off"
  elif ! valid_pkg "$PROXY_PKG" || ! pkg_installed "$PROXY_PKG"; then
    echo "state=invalid"
  elif [ -n "$pid" ]; then
    echo "state=running"
  else
    echo "state=missing"
  fi
}

if [ "${1:-}" = "status" ]; then
  status_out
  exit 0
fi
if [ "${1:-}" = "stop" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"proxy_keepalive"*) true;; *) false;; esac; then
    kill "$old" 2>/dev/null
    i=0
    while [ -d "/proc/$old" ] && [ "$i" -lt 3 ]; do sleep 1; i=$((i+1)); done
    [ -d "/proc/$old" ] && kill -9 "$old" 2>/dev/null
  fi
  restore
  rm -f "$PIDF"
  log "stopped; system settings restored"
  exit 0
fi

# 单实例
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"proxy_keepalive"*) true;; *) false;; esac; then
    exit 0
  fi
fi
echo $$ > "$PIDF"

cleanup() {
  restore
  rm -f "$PIDF"
}
trap 'cleanup; exit 0' TERM INT

read_cfg
log "daemon started (initial pkg=${PROXY_PKG:-none}, restart=$PROXY_RESTART)"

# 主循环：5 秒一轮；配置关闭/包名变化都会自动处理
while true; do
  read_cfg
  if [ "$PROXY_KEEPALIVE" != "1" ]; then
    restore
    rm -f "$PIDF"
    log "disabled in config; exiting"
    exit 0
  fi

  if ! valid_pkg "$PROXY_PKG" || ! pkg_installed "$PROXY_PKG"; then
    if [ "$INVALID_LOGGED" != "$PROXY_PKG" ]; then
      log "! invalid or missing package: ${PROXY_PKG:-empty} (set the package of an installed proxy app)"
      INVALID_LOGGED=$PROXY_PKG
    fi
    restore
    sleep 5
    continue
  fi
  INVALID_LOGGED=""

  if [ -z "$(state_get pkg)" ] || [ "$(state_get pkg)" != "$PROXY_PKG" ]; then
    restore
    apply "$PROXY_PKG"
  else
    ensure "$PROXY_PKG"
  fi

  # 复核白名单/AppOps（每分钟）
  now=$(date +%s)
  last_ensure=$(state_get last_ensure)
  case "$last_ensure" in ''|*[!0-9]*) last_ensure=0 ;; esac
  if [ $((now - last_ensure)) -ge 60 ]; then
    ensure "$PROXY_PKG"
    state_set last_ensure "$now"
  fi

  pids=$(pids_of "$PROXY_PKG")
  if [ -z "$pids" ]; then
    if [ -z "$MISS_SINCE" ]; then
      MISS_SINCE=$now
      log "proxy process not running: $PROXY_PKG"
    fi
    if [ "$PROXY_RESTART" = "1" ] && [ $((now - MISS_SINCE)) -ge 10 ]; then
      last_start=$(state_get last_start)
      case "$last_start" in ''|*[!0-9]*) last_start=0 ;; esac
      if [ $((now - last_start)) -ge 60 ]; then
        monkey -p "$PROXY_PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
        state_set last_start "$now"
        log "trying to relaunch $PROXY_PKG (monkey)"
        MISS_SINCE=$now
      fi
    fi
  else
    MISS_SINCE=""
    for pid in $pids; do
      set_adj "$pid" || log "! cannot set oom_score_adj: pid=$pid"
    done
  fi

  sleep 5
done
