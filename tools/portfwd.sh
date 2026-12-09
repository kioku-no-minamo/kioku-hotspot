#!/system/bin/sh
# tools/portfwd.sh —— 热点内的端口转发（LAN 客户端 → 手机某端口 → 内网某设备）
#
# 规则文件：$MODDIR/portfwd.conf，每行 `协议:监听端口>目标IP:目标端口`
#   tcp:8080>192.168.1.2:80
#   udp:5353>192.168.1.2:53
# 使用：portfwd.sh apply | clear | list | add <规则> | del <序号> | test
MODDIR=$(cd "${0%/*}/.." && pwd)
. "$MODDIR/config.conf"

CONF=$MODDIR/portfwd.conf
STATE=/data/local/tmp/ah_portfwd.applied   # 记录实际下发过的规则：ifc|proto|lp|dip|dp
LOG=/data/local/tmp/auto_hotspot.log
log() { echo "[$(date '+%m-%d %H:%M:%S')] [portfwd] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}

rules() { [ -f "$CONF" ] && grep -vE '^[[:space:]]*(#|$)' "$CONF"; }

# 解析一行 -> PROTO LPORT DIP DPORT
parse() {
  echo "$1" | awk -F'[:>]' 'NF>=4 {print $1, $2, $3, $4}'
}

valid_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_ip() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
append_line() {
  local f="$1" line="$2"
  [ -s "$f" ] && [ -n "$(tail -c 1 "$f" 2>/dev/null)" ] && printf '\n' >> "$f"
  printf '%s\n' "$line" >> "$f"
}

apply() {
  local ifc line proto lp dip dp
  ifc=$(ap_iface)
  [ -z "$ifc" ] && return 0
  [ -f "$CONF" ] || return 0

  while read -r line; do
    set -- $(parse "$line")
    [ $# -lt 4 ] && continue
    proto=$1; lp=$2; dip=$3; dp=$4

    # DNAT：把手机的 lp 端口转到内网设备
    iptables -t nat -C PREROUTING -i "$ifc" -p "$proto" --dport "$lp" \
        -j DNAT --to-destination "$dip:$dp" 2>/dev/null \
      || iptables -t nat -A PREROUTING -i "$ifc" -p "$proto" --dport "$lp" \
        -j DNAT --to-destination "$dip:$dp" 2>/dev/null

    # 放行 wlan2 → wlan2 的转发（默认会被 tetherctrl_FORWARD 末尾 DROP 掉）
    iptables -C FORWARD -i "$ifc" -o "$ifc" -p "$proto" -d "$dip" --dport "$dp" -j ACCEPT 2>/dev/null \
      || iptables -I FORWARD 1 -i "$ifc" -o "$ifc" -p "$proto" -d "$dip" --dport "$dp" -j ACCEPT 2>/dev/null
    grep -qxF "$ifc|$proto|$lp|$dip|$dp" "$STATE" 2>/dev/null || echo "$ifc|$proto|$lp|$dip|$dp" >> "$STATE"
  done <<IN
$(rules)
IN
  [ -n "$(rules)" ] && log "port forwarding applied: $(echo $(rules) | tr '\n' ' ')"
  return 0
}

clear() {
  local ifc proto lp dip dp f
  [ -f "$STATE" ] || return 0
  while IFS='|' read -r ifc proto lp dip dp; do
    [ -z "$ifc" ] && continue
    while iptables -t nat -D PREROUTING -i "$ifc" -p "$proto" --dport "$lp" \
            -j DNAT --to-destination "$dip:$dp" 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$ifc" -o "$ifc" -p "$proto" -d "$dip" --dport "$dp" -j ACCEPT 2>/dev/null; do :; done
  done < "$STATE"
  rm -f "$STATE"
  return 0
}

list_rules() {
  local i=0 line
  if [ ! -f "$CONF" ] || [ -z "$(rules)" ]; then
    echo "（未配置端口转发）"
    echo "添加示例: portfwd.sh add tcp:8080>192.168.1.2:80"
    return 0
  fi
  echo "当前转发规则："
  while read -r line; do
    i=$((i+1)); printf "  %d) %s\n" "$i" "$line"
  done <<IN
$(rules)
IN
  echo
  echo "实际生效（nat PREROUTING，需热点开启）："
  iptables -t nat -S PREROUTING 2>/dev/null | grep -- "-j DNAT" | sed 's/^/  /' || echo "  （无）"
}

add_rule() {
  [ -z "$1" ] && { echo "用法: portfwd.sh add tcp:8080>192.168.1.2:80" >&2; exit 2; }
  set -- $(parse "$1")
  [ $# -lt 4 ] && { echo "规则格式不对，应为 协议:监听端口>目标IP:目标端口" >&2; exit 2; }
  case "$1" in tcp|udp) ;; *) echo "协议只能是 tcp 或 udp" >&2; exit 2 ;; esac
  valid_port "$2" || { echo "监听端口必须在 1-65535" >&2; exit 2; }
  valid_ip "$3" || { echo "目标 IP 格式不对" >&2; exit 2; }
  valid_port "$4" || { echo "目标端口必须在 1-65535" >&2; exit 2; }
  touch "$CONF"
  grep -qxF "$(echo "$1:$2>$3:$4")" "$CONF" 2>/dev/null || append_line "$CONF" "$1:$2>$3:$4"
  echo "已添加: $1:$2>$3:$4"
  apply
}

del_rule() {
  local n=$1 i=0
  [ -f "$CONF" ] || { echo "没有规则"; return 0; }
  [ -z "$n" ] && { echo "用法: portfwd.sh del <序号>"; list_rules; exit 2; }
  awk -v n="$n" 'BEGIN{i=0} /^[[:space:]]*(#|$)/ {print; next} {i++; if(i!=n) print}' "$CONF" > "$CONF.t" && mv -f "$CONF.t" "$CONF"
  echo "已删除第 $n 条"
  clear
  apply
}

case "$1" in
  apply) apply ;;
  clear) clear ;;
  list|status) list_rules ;;
  add)
    shift
    # 支持两种写法：
    #   portfwd.sh add 'tcp:8080>192.168.1.2:80'     （整体加引号）
    #   portfwd.sh add tcp 8080 192.168.1.2 80        （空格分隔，避免 > 被 shell 吃掉）
    if [ $# -ge 4 ]; then add_rule "$1:$2>$3:$4"; else add_rule "$*"; fi ;;
  del) shift; del_rule "$1" ;;
  *)
    echo "用法: portfwd.sh apply|clear|list|add <规则>|del <序号>" >&2
    exit 2 ;;
esac
