#!/system/bin/sh
# tools/dhcpdns.sh —— 给热点/USB 客户端下发模块 DNS（DHCP option 6）+ 停掉系统 dns_tether
#
# Android 16 的 Java DhcpServer 使用 netd 的 tether DNS 作为 option 6。
# ndc tether dns set 是系统支持的入口；模块只改这一项，不接管 67 端口。
# 关闭时恢复下发前的 upstream DNS，系统 DHCP 立即回到原状态。
#
# 1.79（docs/32，docs/27 P1-8）：模块 5353 是唯一客户端解析器（netctl AHCTL_DNS 对客户端
# 所有 :53 做 DNAT；即使 DHCP 下发的是别的 DNS，查询仍被劫持到 5353）。系统 netd 的
# dns_tether（:53 上所有地址的 dnsmasq，--listen-mark/--user dns_tether）只会抢监听 +
# 有已知空转缺陷，必须停掉：
#   ensure: 若 dns_tether 还活着 → 先 ndc tether dns set 写入模块 DNS（netd 保留 forwarders，
#           DHCP 继续下发 192.168.1.1/223.5.5.5；实测 lease renew 仍生效）→ 立刻 TERM/KILL
#           dns_tether；之后它已停就不再调 ndc（否则返回 400）。
#   tether 若被系统重建，daemon/cpuwatch 的 ensure 会再执行同一流程（set → kill）。
#   NETMON_DNS!=1（模块 DNS 代理关闭）时不碰系统 dns_tether，保留原生解析路径。
#
# 用法：dhcpdns.sh ensure|start|stop|status
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF="$MODDIR/config.conf"
LOG=${DHCPDNS_LOG:-/data/local/tmp/auto_hotspot.log}
MARK=${DHCPDNS_MARK:-/data/local/tmp/ah_dhcpdns.on}
NDC=${DHCPDNS_NDC:-/system/bin/ndc}
PROC=${DHCPDNS_PROC:-/proc}              # 测试可指向假 /proc
TETHER_KILL_WAIT=${DHCPDNS_KILL_WAIT:-20} # 0.1s 步数（默认最多 2s）

[ -f "$CONF" ] && . "$CONF" 2>/dev/null
: "${DHCP_DNS:=1}"
: "${DHCP_DNS_ADDR:=192.168.1.1}"
: "${DHCP_DNS_EXTRA:=223.5.5.5}"
: "${VPN_SHARE_USB:=1}"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [dhcpdns] $*" >> "$LOG"; }

# 只认系统 dns_tether：cmdline 是 dnsmasq 且带 --user dns_tether 或 --listen-mark。
# 绝不按名字杀：5353/5354 是 --user=root，不匹配。
# 1.81：设备 /proc 有 ~1000 进程，逐进程 fork cat 的全扫要数秒（load 高时更久，导致 ensure
# 卡住/看门狗迟滞）。有 pgrep 时先用 pgrep -f 缩小候选再复核 cmdline；只有没有 pgrep 的
# 环境（本机测试/极简 shell）才全扫。测试可用 DHCPDNS_SCAN=1 强制走假 /proc 扫描。
tether_pids() {
  local d p c
  if command -v pgrep >/dev/null 2>&1 && [ "${DHCPDNS_SCAN:-0}" != 1 ]; then
    for p in $(pgrep -f -- '--user dns_tether' 2>/dev/null) $(pgrep -f -- '--listen-mark ' 2>/dev/null); do
      c=$(cat "$PROC/$p/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$c" in
        */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) echo "$p" ;;
      esac
    done
    return 0
  fi
  for d in "$PROC"/[0-9]*; do
    p=${d##*/}
    case "$p" in ''|*[!0-9]*) continue ;; esac
    [ "$p" = "$$" ] && continue
    # 用 cat|tr 而不是 `< file`：/proc 里进程可能瞬间消失，`< file` 的失败发生在
    # 2>/dev/null 生效之前，会在 mksh 里刷 "can't open /proc/N/cmdline" 噪音。
    c=$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$c" in
      */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) echo "$p" ;;
    esac
  done
}

# 停掉系统 dns_tether（先 CONT 再 TERM，最多 ~2s，再 KILL）。幂等：不在时静默。
# 停掉后客户端 DNS 全部由 AHCTL_DNS→5353 应答（DHCP option6 仍按 netd 保留的 forwarders）。
tether_stop() {
  local pids p i=0
  pids=$(tether_pids)
  [ -n "$pids" ] || return 0
  for p in $pids; do kill -CONT "$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; done
  while [ "$i" -lt "$TETHER_KILL_WAIT" ]; do
    [ -z "$(tether_pids)" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  for p in $(tether_pids); do kill -KILL "$p" 2>/dev/null; done
  log "system dns_tether stopped (pid $(printf '%s' "$pids" | tr '\n' ' ' | sed 's/ *$//')); clients DNS -> module 5353 (AHCTL_DNS DNAT)"
  return 0
}

dns_hijack_active() {
  [ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ]
}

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
  echo "tether=$( [ -n "$(tether_pids)" ] && echo "running:$(printf '%s' "$(tether_pids)" | tr '\n' ',')" || echo stopped )"
  echo "hijack=$(dns_hijack_active && echo on || echo off)"
}

ensure() {
  local saved
  if [ "$DHCP_DNS" != "1" ]; then
    restore
    dns_hijack_active && tether_stop
    return 0
  fi
  echo "$DHCP_DNS_ADDR" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || {
    log "! invalid DHCP DNS address: $DHCP_DNS_ADDR"; return 1; }
  if dns_hijack_active; then
    # 系统 dns_tether 还活着时：先写 netd forwarders（=DHCP option6 的模块 DNS，netd 会保留），
    # 再把它停掉。已停则不再调 ndc（dns_tether 不在时 ndc tether dns set 返回 400）。
    if [ -n "$(tether_pids)" ]; then
      if [ -f "$MARK" ] && [ "$(sed -n 's/^addr=//p' "$MARK")" = "$DHCP_DNS_ADDR" ]; then
        # 已下发且地址没变：Tethering 重建后重放一次，防止 forwarder 被覆盖回 upstream。
        dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA || log "! ndc tether dns set failed (will still stop system dns_tether)"
      else
        saved=$(upstream_dns)
        if dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA; then
          printf 'addr=%s\ndns=%s\n' "$DHCP_DNS_ADDR" "$saved" > "$MARK.$$" && mv -f "$MARK.$$" "$MARK"
          log "DHCP DNS advertised: option6=$DHCP_DNS_ADDR${DHCP_DNS_EXTRA:+ + $DHCP_DNS_EXTRA} (iface $(share_iface), upstream=$saved)"
        else
          log "! ndc tether dns set failed (will still stop system dns_tether; DNAT 5353 still serves clients)"
        fi
      fi
    fi
    tether_stop
    return 0
  fi
  # NETMON_DNS 关闭：保留系统 dns_tether 作原生解析器，只做原来的 DHCP DNS 下发。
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
  stop|off) DHCP_DNS=0; restore; if dns_hijack_active; then tether_stop; fi ;;
  status) status ;;
  *) echo "用法: dhcpdns.sh ensure|start|stop|status" >&2; exit 2 ;;
esac
