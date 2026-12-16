#!/system/bin/sh
# tools/portal.sh —— 受限设备的重定向页面服务
#
# 说明：用系统自带的 toybox nc 做极简 HTTP 服务，对任何请求都返回同一个页面。
#       配合 clients.sh 的 DNAT（tcp/80 → AP_IP:PORT），未授权设备访问任何网页
#       都会看到这个页面。
#
# 用法：portal.sh start | stop | status
MODDIR=$(cd "${0%/*}/.." && pwd)
. "$MODDIR/config.conf"

PORT=${PORTAL_PORT:-8088}
PAGE=$MODDIR/portal/index.html
RESP=/data/local/tmp/ah_portal.resp
RUN=/data/local/tmp/ah_portal.run
PID=/data/local/tmp/ah_portal.pid
LOG=/data/local/tmp/auto_hotspot.log
log() { echo "[$(date '+%m-%d %H:%M:%S')] [portal] $*" >> "$LOG"; }

ap_ip() {
  local ifc
  ifc=$(ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' ')
  [ -z "$ifc" ] && return 1
  local want a addrs
  want=${PHONE_ALIAS_IP:-192.168.1.1}
  addrs=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
  for a in $addrs; do [ "$a" = "$want" ] && { echo "$a"; return 0; }; done
  echo "$addrs" | head -1
}

build_resp() {
  local len
  [ -f "$PAGE" ] || { log "missing page $PAGE"; return 1; }
  len=$(wc -c < "$PAGE" | tr -d ' ')
  {
    printf 'HTTP/1.1 200 OK\r\n'
    printf 'Content-Type: text/html; charset=utf-8\r\n'
    printf 'Content-Length: %s\r\n' "$len"
    printf 'Cache-Control: no-store\r\n'
    printf 'Connection: close\r\n\r\n'
    cat "$PAGE"
  } > "$RESP"
}

running() {
  local p
  p=$(cat "$PID" 2>/dev/null)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'ah_portal.run'*) true;; *) false;; esac
}

start() {
  local ip
  ip=$(ap_ip) || { echo "热点未开启，无法启动受限页面服务" >&2; return 1; }
  build_resp || return 1

  if running; then
    echo "受限页面服务已在运行（$(cat "$PID")，端口 $PORT，绑定 $ip）"
    return 0
  fi

  : > "$RUN"
  setsid sh -c "while [ -f '$RUN' ]; do nc -l -p $PORT -s $ip < '$RESP' >/dev/null 2>&1; sleep 1; done" \
    </dev/null >/dev/null 2>&1 &
  echo $! > "$PID"
  sleep 1
  if running; then
    log "captive notice page serving on $ip:$PORT"
    echo "captive notice page serving on $ip:$PORT"
    return 0
  fi
  echo "受限页面服务启动失败" >&2
  rm -f "$RUN" "$PID"
  return 1
}

stop() {
  # 幂等且静默：本来就没在跑的时候什么都不做、不写日志。
  # 守护每轮轮询都会经过 clients.sh 的 clear 路径调一次本脚本，
  # 原先无条件 log 会让日志每 30 秒多一条 "stopped"，真事件全被埋掉。
  local was=0 p old
  [ -f "$PID" ] && was=1
  rm -f "$RUN"
  old=$(cat "$PID" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *'ah_portal.run'*) true;; *) false;; esac; then
    kill "$old" 2>/dev/null
    sleep 0.3
    kill -9 "$old" 2>/dev/null
  fi
  # 清掉可能残留的 nc 监听（仅本端口）
  for p in $(pidof nc 2>/dev/null); do
    if case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"-p $PORT"*) true;; *) false;; esac; then
      kill -9 "$p" 2>/dev/null
      was=1
    fi
  done
  rm -f "$PID"
  if [ "$was" = "1" ]; then
    log "captive notice page stopped"
    echo "captive notice page stopped"
  fi
  return 0
}

status() {
  local ip
  ip=$(ap_ip) || ip="(热点未开启)"
  if running; then
    echo "状态: 运行中  pid=$(cat "$PID")  监听 ${ip}:${PORT}"
    echo "页面: $PAGE ($(wc -c < "$PAGE" 2>/dev/null | tr -d ' ') 字节)"
  else
    echo "状态: 未运行"
  fi
}

case "$1" in
  start)  start ;;
  stop)   stop ;;
  status) status ;;
  *) echo "用法: portal.sh start|stop|status" >&2; exit 2 ;;
esac
