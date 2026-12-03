#!/system/bin/sh
# forceap —— 强制模式：无视一切条件保持热点开启，直到手动关闭
# 用法: forceap on | off | status
MODDIR=$(cd "${0%/*}/.." && pwd)
. "$MODDIR/config.conf"

FORCE=/data/local/tmp/auto_hotspot.force
TETHER=/data/local/tmp/tether.sh
LOG=/data/local/tmp/auto_hotspot.log

log() { echo "[$(date '+%m-%d %H:%M:%S')] [forceap] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' | head -1 | cut -d: -f2 | tr -d ' '
}
net24() { echo "$1" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}'; }
is_hotspot_on() { [ -n "$(ap_iface)" ]; }

ensure_wifi_on() {
  case "$(cmd wifi status 2>/dev/null)" in
    *"Wifi is disabled"*)
      echo "  · Wi-Fi 射频关闭，正在打开"
      cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
      sleep 3
      ;;
  esac
}

# 别名地址 + local_network 路由 + SSH 放行（与 daemon 内逻辑一致）
apply_net() {
  local ifc nets ip n cnt
  ifc=$(ap_iface)
  [ -z "$ifc" ] && { echo "  ✗ 没有 AP 接口"; return 1; }

  if [ -n "$PHONE_ALIAS_IP" ]; then
    ip addr replace "${PHONE_ALIAS_IP}/${PHONE_ALIAS_PREFIX:-24}" dev "$ifc" 2>/dev/null \
      && echo "  ✓ 别名 ${PHONE_ALIAS_IP}"
    ip route replace "$(net24 "$PHONE_ALIAS_IP")" dev "$ifc" table local_network 2>/dev/null \
      && echo "  ✓ 路由 $(net24 "$PHONE_ALIAS_IP") → local_network"
  fi

  nets=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
  for ip in $nets; do
    n=$(net24 "$ip")
    cnt=$(iptables -S TERMUX_SSHD 2>/dev/null | grep -cF -- "-s $n -p tcp -m tcp --dport 8022 -j ACCEPT")
    [ "${cnt:-0}" -eq 1 ] && continue
    while iptables -C TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null; do
      iptables -D TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null || break
    done
    iptables -I TERMUX_SSHD 1 -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null \
      && echo "  ✓ 防火墙放行 $n → 8022"
  done
  return 0
}

start_ap() {
  local msg
  ensure_wifi_on
  msg=$(su 1000 -c "$TETHER start" 2>&1)
  echo "  tethering: $msg"
  sleep 6
  if ! is_hotspot_on; then
    echo "  · TetheringManager 未成功，回退 cmd wifi start-softap"
    case "$HOTSPOT_SECURITY" in
      open|owe|owe_transition)
        cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
      *)
        cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" "$HOTSPOT_PASSWORD" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
    esac
    sleep 6
  fi
}

stop_ap() {
  su 1000 -c "$TETHER stop" >/dev/null 2>&1
  sleep 3
  is_hotspot_on && { cmd wifi stop-softap >/dev/null 2>&1; sleep 3; }
}

case "$1" in
  on)
    : > "$FORCE"
    rm -f /data/local/tmp/auto_hotspot.suspend   # 手动强制开启 = 解除空闲挂起
    echo "=== 强制模式：开热点（忽略所有条件） ==="
    start_ap
    if is_hotspot_on; then
      : > /data/local/tmp/auto_hotspot.owned
      apply_net
      echo
      echo "热点已开启，守护会无视条件保持它运行。"
      echo "如需恢复自动判定：forceap off"
      log "force mode enabled"
    else
      rm -f "$FORCE"
      echo "✗ 热点启动失败，已放弃强制模式"
      log "failed to enable force mode"
      exit 1
    fi
    ;;
  off)
    rm -f "$FORCE"
    echo "=== 退出强制模式 ==="
    stop_ap
    if is_hotspot_on; then
      echo "✗ 热点未能关闭"
      log "left force mode but hotspot is still on"
      exit 1
    fi
    rm -f /data/local/tmp/auto_hotspot.owned
    echo "热点已关闭，守护恢复正常条件判定。"
    log "force mode disabled"
    ;;
  status|"")
    if [ -f "$FORCE" ]; then echo "强制模式: 开启"; else echo "强制模式: 关闭"; fi
    if is_hotspot_on; then
      echo "热点: 开启 ($(ap_iface))"
      ip -4 addr show dev "$(ap_iface)" 2>/dev/null | awk '/inet /{printf "  %s\n", $2}'
    else
      echo "热点: 关闭"
    fi
    [ -f /data/local/tmp/auto_hotspot.owned ] && echo "所有权标记: 存在" || echo "所有权标记: 无"
    echo "守护: $(cat /data/local/tmp/auto_hotspot.pid 2>/dev/null || echo 未运行)"
    ;;
  *)
    echo "用法: forceap on|off|status" >&2
    exit 2
    ;;
esac
