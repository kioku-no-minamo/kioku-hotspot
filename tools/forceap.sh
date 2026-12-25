#!/system/bin/sh
# forceap —— 强制模式：无视一切条件保持热点开启，直到手动关闭或倒计时到期
# 用法: forceap on [seconds] | off | status
#   seconds 可选（>0）：自动关闭倒计时；不填/0=直到手动关闭（保持旧行为）
MODDIR=$(cd "${0%/*}/.." && pwd)
. "$MODDIR/config.conf"

T=${AH_TMP_DIR:-/data/local/tmp}
FORCE="$T/auto_hotspot.force"
FORCE_UNTIL="$T/auto_hotspot.force_until"
FORCE_SRC="$T/auto_hotspot.force_src"
TETHER="$T/tether.sh"
LOG="$T/auto_hotspot.log"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [forceap] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
net24() { echo "$1" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}'; }
ap_mac_state="$T/auto_hotspot.apmac"
# 与 daemon.sh 里同名函数逻辑一致：SoftAP 每次开热点换随机 MAC，客户端会把
# "网关 IP 的 MAC 变了"当成 ARP 欺骗（火绒/360）。钉回系统的持久随机 MAC。
ap_pin_mac() {
  local ifc="$1" mac cur
  [ "${PHONE_AP_MAC_STABLE:-1}" = "1" ] || return 0
  [ -z "$ifc" ] && return 0
  cur=$(cat "/sys/class/net/$ifc/address" 2>/dev/null)
  [ -z "$cur" ] && return 0
  mac=${PHONE_AP_MAC:-}
  if [ -z "$mac" ]; then
    mac=$(cat "$ap_mac_state" 2>/dev/null)
    [ "$mac" = "$cur" ] && return 0
    mac=$(dumpsys wifi 2>/dev/null \
          | sed -n 's/.*mPersistentRandomizedMacAddress *= *//p' | head -1 | tr -d ' \r')
  fi
  echo "$mac" | grep -Eq '^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$' || return 0
  [ "$mac" = "$cur" ] && { echo "$mac" > "$ap_mac_state"; return 0; }
  if ip link set dev "$ifc" address "$mac" 2>/dev/null; then
    echo "$mac" > "$ap_mac_state"
    echo "  ✓ AP MAC ${mac}（原 ${cur}）"
  else
    echo "$cur" > "$ap_mac_state"
    echo "  · 驱动拒绝改 MAC，保持 ${cur}"
  fi
  return 0
}
alias_conflict() {
  local ifc="$1" net
  net=$(net24 "$PHONE_ALIAS_IP")
  ip -4 addr show 2>/dev/null | awk -v me="$ifc" -v n="$net" '
    /^[0-9]+:/ { cur=$2; sub(/:$/,"",cur); next }
    /^[[:space:]]*inet / {
      split($2, a, "/")
      # /32 是主机地址（vipmap 的 VIP，如 192.168.1.2/32 挂在别的共享接口上）——
      # 那不是“另一个接口占用了同一网段”，别让 alias 被误判成冲突而跳过。
      if (a[2] == "32") next
      split(a[1], q, "."); split(n, p, ".")
      if (cur != me && p[1]==q[1] && p[2]==q[2] && p[3]==q[3]) { found=1; exit }
    }
    END { exit !found }'
}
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

  ap_pin_mac "$ifc"

  if [ -n "$PHONE_ALIAS_IP" ]; then
    for j in $(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {print $2}' | cut -d@ -f1); do
      [ "$j" = "$ifc" ] && continue
      ip addr del "${PHONE_ALIAS_IP}/${PHONE_ALIAS_PREFIX:-24}" dev "$j" 2>/dev/null
      ip route del "$(net24 "$PHONE_ALIAS_IP")" dev "$j" table local_network 2>/dev/null
    done
    if alias_conflict "$ifc"; then
      echo "  ✗ 别名 ${PHONE_ALIAS_IP} 与其它接口同网段，已跳过"
      PHONE_ALIAS_IP=""
    fi
  fi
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
    dur="${2:-0}"
    case "$dur" in ''|*[!0-9]*) echo "用法: forceap on [seconds] | off | status" >&2; exit 2 ;; esac
    if [ "$dur" -gt 31536000 ]; then echo "自动关闭时间过长（最多 1 年）" >&2; exit 2; fi
    now=$(date +%s)
    : > "$FORCE"
    rm -f "$T/auto_hotspot.suspend"   # 手动强制开启 = 解除空闲挂起
    rm -f "$FORCE_UNTIL" "$FORCE_SRC"
    printf 'manual\n' > "$FORCE_SRC"
    [ "$dur" -gt 0 ] && printf '%s\n' "$((now + dur))" > "$FORCE_UNTIL"
    echo "=== 强制模式：开热点（忽略所有条件） ==="
    start_ap
    if is_hotspot_on; then
      : > "$T/auto_hotspot.owned"
      apply_net
      echo
      echo "热点已开启，守护会无视条件保持它运行。"
      if [ "$dur" -gt 0 ]; then
        echo "将在约 $(( (dur + 59) / 60 )) 分钟后自动退出强制模式；也可立即 forceap off。"
        log "force mode enabled (auto-off after ${dur}s)"
      else
        echo "如需恢复自动判定：forceap off"
        log "force mode enabled"
      fi
    else
      rm -f "$FORCE" "$FORCE_UNTIL" "$FORCE_SRC"
      echo "✗ 热点启动失败，已放弃强制模式"
      log "failed to enable force mode"
      exit 1
    fi
    ;;
  off)
    rm -f "$FORCE" "$FORCE_UNTIL" "$FORCE_SRC"
    echo "=== 退出强制模式 ==="
    # 2026-12-15：不再 stop_ap。退出强制模式只删 FORCE 标记，热点保持原样交回守护的
    # 自动判定：条件满足就无缝保持；不满足才由守护按它自己的确认/关闭逻辑去关。
    # （原来每次 off 都停热点 → 重启 + 重新 apply_alias，断流几秒到几分钟。）
    echo "热点保持开启，交回守护按正常条件判定（条件不满足时它会自动关闭）。"
    log "force mode disabled (hotspot kept; daemon resumes normal conditions)"
    ;;
  status|"")
    if [ -f "$FORCE" ]; then
      echo "强制模式: 开启"
      u=0; [ -f "$FORCE_UNTIL" ] && u=$(tr -d ' \r\n' < "$FORCE_UNTIL" 2>/dev/null)
      case "$u" in ''|*[!0-9]*) u=0 ;; esac
      now=$(date +%s)
      if [ "$u" -gt "$now" ]; then
        echo "自动关闭: 约 $(( (u - now + 59) / 60 )) 分钟后 (until=$u)"
      fi
      s=""; [ -f "$FORCE_SRC" ] && s=$(tr -d ' \r\n' < "$FORCE_SRC" 2>/dev/null)
      [ -n "$s" ] && echo "来源: $s"
    else echo "强制模式: 关闭"; fi
    if is_hotspot_on; then
      echo "热点: 开启 ($(ap_iface))"
      ip -4 addr show dev "$(ap_iface)" 2>/dev/null | awk '/inet /{printf "  %s\n", $2}'
    else
      echo "热点: 关闭"
    fi
    [ -f "$T/auto_hotspot.owned" ] && echo "所有权标记: 存在" || echo "所有权标记: 无"
    echo "守护: $(cat "$T/auto_hotspot.pid" 2>/dev/null || echo 未运行)"
    ;;
  *)
    echo "用法: forceap on [seconds] | off | status" >&2
    exit 2
    ;;
esac
