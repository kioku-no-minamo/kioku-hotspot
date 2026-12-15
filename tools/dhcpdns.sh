#!/system/bin/sh
# tools/dhcpdns.sh —— 给热点/USB 客户端下发模块 DNS（DHCP option 6）
#
# Android 16 的 Java DhcpServer 使用 netd 的 tether DNS 作为 option 6。
# ndc tether dns set 是系统支持的入口；模块只改这一项，不接管 67 端口。
# 关闭时恢复下发前的 upstream DNS，系统 DHCP 立即回到原状态。
#
# 用法：dhcpdns.sh ensure|start|stop|status
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF="$MODDIR/config.conf"
LOG=/data/local/tmp/auto_hotspot.log
MARK=/data/local/tmp/ah_dhcpdns.on
NDC=/system/bin/ndc

[ -f "$CONF" ] && . "$CONF" 2>/dev/null
: "${DHCP_DNS:=1}"
: "${DHCP_DNS_ADDR:=192.168.1.1}"
: "${DHCP_DNS_EXTRA:=223.5.5.5}"
: "${VPN_SHARE_USB:=1}"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [dhcpdns] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
usb_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] && case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}
share_iface() {
  local i
  i=$(ap_iface); [ -n "$i" ] && { echo "$i"; return 0; }
  for i in $(usb_ifaces); do echo "$i"; return 0; done
  return 1
}

# 取当前系统 tether DNS（IPv4，最多两个），只在下发前记录一次。
upstream_dns() {
  local list
  list=$($NDC tether dns list 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -2)
  if [ -z "$list" ]; then
    list=$(dumpsys tethering 2>/dev/null | grep 'SET DNS forwarders' | tail -1 \
      | sed 's/.*dnsServers=\[//; s/\].*//' | tr ',' ' ' \
      | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -2)
  fi
  printf '%s ' $list
}

dns_set() {
  local addrs="$*"
  [ -x "$NDC" ] || { log "! ndc not found; cannot advertise DHCP DNS"; return 1; }
  out=$($NDC tether dns set 0 $addrs 2>&1)
  case "$out" in
    200*) return 0 ;;
    *) log "! ndc tether dns set failed: ${out:-no output}"; return 1 ;;
  esac
}

restore() {
  local saved
  [ -f "$MARK" ] || return 0
  saved=$(sed -n 's/^dns=//p' "$MARK" 2>/dev/null)
  if [ -n "$saved" ]; then
    if dns_set $saved; then
      log "tether DNS restored: $saved"
    else
      $NDC tether dns clear >/dev/null 2>&1
      log "failed to restore upstream; tether DNS cleared"
    fi
  else
    $NDC tether dns clear >/dev/null 2>&1
    log "tether DNS cleared"
  fi
  rm -f "$MARK"
}

status() {
  local st=off
  [ -f "$MARK" ] && st=on
  echo "state=$st"
  echo "addr=$DHCP_DNS_ADDR"
  echo "extra=$DHCP_DNS_EXTRA"
  echo "iface=$(share_iface)"
  echo "saved=$(sed -n 's/^dns=//p' "$MARK" 2>/dev/null)"
}

ensure() {
  local saved
  if [ "$DHCP_DNS" != "1" ]; then
    restore
    return 0
  fi
  echo "$DHCP_DNS_ADDR" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || {
    log "! invalid DHCP DNS address: $DHCP_DNS_ADDR"; return 1; }
  # 已下发且地址没变：仍然重放一次，防止 Tethering 重建后把 forwarder 覆盖回 upstream。
  if [ -f "$MARK" ] && [ "$(sed -n 's/^addr=//p' "$MARK")" = "$DHCP_DNS_ADDR" ]; then
    dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA && return 0
  fi
  saved=$(upstream_dns)
  if dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA; then
    printf 'addr=%s\ndns=%s\n' "$DHCP_DNS_ADDR" "$saved" > "$MARK.$$" && mv -f "$MARK.$$" "$MARK"
    log "DHCP DNS advertised: option6=$DHCP_DNS_ADDR${DHCP_DNS_EXTRA:+ + $DHCP_DNS_EXTRA} (iface $(share_iface), upstream=$saved)"
    return 0
  fi
  return 1
}

case "${1:-ensure}" in
  ensure) ensure ;;
  start) DHCP_DNS=1; ensure ;;
  stop|off) DHCP_DNS=0; restore ;;
  status) status ;;
  *) echo "用法: dhcpdns.sh ensure|start|stop|status" >&2; exit 2 ;;
esac
