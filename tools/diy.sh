#!/system/bin/sh
# ============================================================================
# tools/diy.sh - manual soft-AP stack that needs no system_server
#
#   diy.sh on [--force]   start   (refuses while the framework hotspot is up)
#   diy.sh off            stop    (idempotent: cleans by feature, not by memory)
#   diy.sh status         report
#
# MANUAL BY DESIGN. Nothing here is wired into daemon.sh. When system_server is
# healthy, use the normal path (TetheringManager) - it owns DHCP, NAT and the
# BPF offload, and it is what the Settings app shows you. This script exists for
# the one case that path cannot cover: system_server gone, phone still has to
# serve Wi-Fi.
#
# Why the interface is called ap0: daemon.sh / clients.sh / portal.sh all find
# the AP through ap_iface(), which matches /ap[0-9]+/ and requires "state UP".
# A live ap0 therefore reads as "a hotspot is already running", so the daemon
# will not try to bring up a second one, and the client allow-list, the captive
# portal and the fixed-alias logic all apply to it for free.
#
# 1.93 协议化（docs/51）：AH_DIY_FWD / AH_DIY_NAT 改由 diy.json 意图 +
# tools/netctl.sh reconcile 生成；本脚本只写意图并调 reconcile。local_network
# 路由、TERMUX_SSHD、hostapd/dnsmasq、ip addr/link、sysctl 等 plumbing 仍留在这里
#（docs/48 §7 边界）。降级：AH_DIY_LEGACY=1，或旧 netctl/缺 diy.schema 时回退旧版直写。
# Additive, not shared: log lines are prefixed [diy]; no module file is read
# except config.conf; the daemon's state files are never written to.
# ============================================================================
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF=${AH_CONFIG:-$MODDIR/config.conf}
[ -f "$CONF" ] && . "$CONF" 2>/dev/null

# 状态/意图目录：默认 /data/local/tmp/ah_state；离线测试用 AH_STATE_DIR / STATE_SCHEMA_DIR 覆盖。
. "$MODDIR/tools/state.sh"

LOG=${AH_LOG:-/data/local/tmp/auto_hotspot.log}
NETCTL=${AH_DIY_NETCTL:-$MODDIR/tools/netctl.sh}
DIY_JSON=$AH_STATE_DIR/diy.json
STATE=${AH_DIY_STATE:-/data/local/tmp/auto_hotspot.diy}      # exists => DIY AP up (owner lock)
W=${AH_DIY_DIR:-/data/local/tmp/auto_hotspot.diy.d}          # conf / pid files / ctrl sockets
IFC=${DIY_IFC:-ap0}
PHY=${DIY_PHY:-phy0}
HAPD=${AH_DIY_HOSTAPD:-/vendor/bin/hw/hostapd}
DNSMASQ=${AH_DIY_DNSMASQ:-/system/bin/dnsmasq}
SYS_IEEE=${AH_DIY_SYS_IEEE80211:-/sys/class/ieee80211}
IP_FORWARD_FILE=${AH_DIY_IP_FORWARD_FILE:-/proc/sys/net/ipv4/ip_forward}
BOOT_SLEEP=${AH_DIY_BOOT_SLEEP:-3}
DHCP_SLEEP=${AH_DIY_DHCP_SLEEP:-1}
OFF_SLEEP=${AH_DIY_OFF_SLEEP:-1}
HAP_PID=$W/hostapd.pid
DNS_PID=$W/dnsmasq.pid
HAP_CONF=$W/hapd.conf
FWD=AH_DIY_FWD
NAT=AH_DIY_NAT

log() { echo "[$(date '+%m-%d %H:%M:%S')] [diy] $*" >> "$LOG"; }
say() { echo "$*"; }
net24() { echo "$1" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}'; }

st_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -1; }

# every AP-type interface that is UP, one per line
ap_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' '
}

# framework-owned AP (anything matching ap_iface() that is not ours)
frame_ap() {
  local i
  for i in $(ap_ifaces); do
    [ "$i" = "$IFC" ] && continue
    echo "$i"; return 0
  done
  return 1
}

# channels already occupied by AP interfaces (DIY AP must avoid them)
ap_channels() {
  local n
  for n in $(iw dev 2>/dev/null | awk '/Interface/{print $2}'); do
    case "$(iw dev "$n" info 2>/dev/null)" in *"type AP"*) ;; *) continue ;; esac
    iw dev "$n" info 2>/dev/null | sed -n 's/.*channel \([0-9][0-9]*\).*/\1/p' | head -1
  done
}

pick_channel() {
  local want="$1" used ch
  used=$(ap_channels)
  for ch in $want 6 1 11 149 153 157 161; do
    case " $used " in
      *" $ch "*) continue ;;
    esac
    echo "$ch"; return 0
  done
  echo 6
}

ch_mode() {
  case "$1" in
    1|2|3|4|5|6|7|8|9|10|11|12|13) echo g ;;
    *) echo a ;;
  esac
}

# configured 5G/2.4G frequency -> channel number
cfg_channel() {
  case "${HOTSPOT_CHANNEL_FREQ:-}" in
    2412) echo 1 ;; 2437) echo 6 ;; 2462) echo 11 ;;
    5180) echo 36 ;; 5200) echo 40 ;; 5220) echo 44 ;; 5240) echo 48 ;;
    5745) echo 149 ;; 5765) echo 153 ;; 5785) echo 157 ;;
    5805) echo 161 ;; 5825) echo 165 ;;
    *) echo '' ;;
  esac
}

upstream() {
  local d
  d=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
  if [ -z "$d" ]; then
    d=$(ip route show table all 2>/dev/null | awk '$1=="default" && $3=="dev" {print $4; exit}')
  fi
  [ "$d" = "$IFC" ] && d=''
  echo "$d"
}

# ---------------- 防火墙意图 / legacy 降级 ----------------
diy_protocol_supported() {
  [ "${AH_DIY_LEGACY:-0}" = "1" ] && return 1
  [ -f "$NETCTL" ] || return 1
  [ -f "$STATE_SCHEMA_DIR/diy.schema" ] || return 1
  grep -F 'nc_diy_protocol' "$NETCTL" >/dev/null 2>&1 || return 1
  return 0
}

# >>> diy legacy direct-write fallback
# 仅当 netctl 不支持 diy 意图（旧版 netctl / 缺 schema）或 AH_DIY_LEGACY=1 时使用。
# 行为与 1.91 完全一致：直接写 AH_DIY_FWD / AH_DIY_NAT。test_ownership.sh 把本文件的
# AH_DIY_* 直接写限定在这两个标记之间（TERMUX_SSHD 白名单与 local_network 路由不在内）。
legacy_rules_on() { # ifc ip4 up
  local ifc="$1" ip4="$2" up="$3"
  iptables -N $FWD 2>/dev/null
  iptables -F $FWD 2>/dev/null
  if [ -n "$up" ]; then
    iptables -A $FWD -i "$ifc" -o "$up" -j ACCEPT 2>/dev/null
    iptables -A $FWD -i "$up" -o "$ifc" -m conntrack \
      --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null
  fi
  iptables -A $FWD -j RETURN 2>/dev/null
  iptables -C FORWARD -j $FWD 2>/dev/null || iptables -I FORWARD 1 -j $FWD 2>/dev/null
  iptables -t nat -N $NAT 2>/dev/null
  iptables -t nat -F $NAT 2>/dev/null
  if [ -n "$up" ]; then
    iptables -t nat -A $NAT -s "$(net24 "$ip4")" -o "$up" -j MASQUERADE 2>/dev/null
  fi
  iptables -t nat -C POSTROUTING -j $NAT 2>/dev/null \
    || iptables -t nat -I POSTROUTING 1 -j $NAT 2>/dev/null
  return 0
}

legacy_rules_off() {
  while iptables -C FORWARD -j $FWD 2>/dev/null; do
    iptables -D FORWARD -j $FWD 2>/dev/null || break
  done
  iptables -F $FWD 2>/dev/null; iptables -X $FWD 2>/dev/null
  while iptables -t nat -C POSTROUTING -j $NAT 2>/dev/null; do
    iptables -t nat -D POSTROUTING -j $NAT 2>/dev/null || break
  done
  iptables -t nat -F $NAT 2>/dev/null; iptables -t nat -X $NAT 2>/dev/null
  return 0
}
# <<< diy legacy direct-write fallback

# 意图路径：写 diy.json → netctl reconcile --force。写/对账失败时回退旧直写，并删掉意图
# 避免与 netctl 双重 ownership（成功时 diy.json 是 AH_DIY_* 的唯一意图来源）。
protocol_rules_on() { # ifc ip4 pfx up
  local ifc="$1" ip4="$2" pfx="$3" up="$4"
  if ! state_write diy want=1 iface="$ifc" ip="$ip4" prefix="$pfx" \
       subnet="$(net24 "$ip4")" upstream="$up" >/dev/null 2>&1; then
    log "✗ diy.json write failed; falling back to legacy direct rules"
    rm -f "$DIY_JSON" 2>/dev/null
    legacy_rules_on "$ifc" "$ip4" "$up"
    return 0
  fi
  if ! sh "$NETCTL" reconcile --force >/dev/null 2>&1; then
    log "✗ netctl reconcile failed; falling back to legacy direct rules"
    rm -f "$DIY_JSON" 2>/dev/null
    legacy_rules_on "$ifc" "$ip4" "$up"
    return 0
  fi
  return 0
}

protocol_rules_off() { # fallback-ip4 fallback-pfx fallback-up
  local ip4="$1" pfx="$2" up="$3" old_ifc old_ip old_pfx old_sub old_up
  old_ifc=$(state_get "$DIY_JSON" iface 2>/dev/null)
  old_ip=$(state_get "$DIY_JSON" ip 2>/dev/null)
  old_pfx=$(state_get "$DIY_JSON" prefix 2>/dev/null)
  old_sub=$(state_get "$DIY_JSON" subnet 2>/dev/null)
  old_up=$(state_get "$DIY_JSON" upstream 2>/dev/null)
  [ -n "$old_ifc" ] || old_ifc=$IFC
  [ -n "$old_ip" ] || old_ip=$ip4
  [ -n "$old_pfx" ] || old_pfx=$pfx
  [ -n "$old_sub" ] || old_sub=$(net24 "$old_ip")
  [ -n "$old_up" ] || old_up=$up
  if state_write diy want=0 iface="$old_ifc" ip="$old_ip" prefix="$old_pfx" \
       subnet="$old_sub" upstream="$old_up" >/dev/null 2>&1; then
    if sh "$NETCTL" reconcile --force >/dev/null 2>&1; then
      return 0
    fi
    log "✗ netctl reconcile failed during diy off; falling back to legacy direct cleanup"
    legacy_rules_off
    return 0
  fi
  log "✗ diy.json write failed during diy off; falling back to legacy direct cleanup"
  rm -f "$DIY_JSON" 2>/dev/null
  legacy_rules_off
  return 0
}

# ------------------------------------------------------------------ status
do_status() {
  local ip ch up n p
  if [ ! -f "$STATE" ]; then
    if ip link show "$IFC" >/dev/null 2>&1; then
      say "mode     : ORPHAN  ($IFC exists but no state file)"
      say "           run 'ah diy off' to clean it up"
      return 0
    fi
    say "mode     : NONE    (framework path in charge)"
    n=$(frame_ap)
    [ -n "$n" ] && say "framework: hotspot up on $n"
    say "hostapd  : $(pidof hostapd >/dev/null 2>&1 && echo running || echo not running)"
    return 0
  fi

  ip=$(st_get ip); ch=$(st_get ch); up=$(st_get up)
  say "mode     : DIY     (manual stack, no system_server)"
  say "iface    : $IFC"
  if iw dev "$IFC" info >/dev/null 2>&1 || [ -n "$ip" ]; then
    say "ssid     : $(st_get ssid)"
    say "channel  : $ch ($(ch_mode "$ch"))"
    say "address  : $ip/$(st_get prefix)"
  else
    say "iface    : MISSING  (was it removed under us?)"
  fi
  p=$(cat "$HAP_PID" 2>/dev/null)
  if [ -n "$p" ] && [ -d "/proc/$p" ]; then
    say "hostapd  : running (pid $p)"
  else
    say "hostapd  : NOT RUNNING  (no beacon)"
  fi
  p=$(cat "$DNS_PID" 2>/dev/null)
  if [ -n "$p" ] && [ -d "/proc/$p" ]; then
    say "dnsmasq  : running (pid $p)"
  else
    say "dnsmasq  : NOT RUNNING  (clients get no address)"
  fi
  say "upstream : ${up:-unknown}  (NAT target; re-run off/on if it changed)"
  say "clients  : $(iw dev "$IFC" station dump 2>/dev/null | grep -c '^Station')"
  say "forward  : $(iptables -S $FWD 2>/dev/null | grep -c '^-A') rules, $(iptables -t nat -S $NAT 2>/dev/null | grep -c '^-A') nat"
  [ "$(st_get test)" = "1" ] && say "note     : started with --force (test mode)"
  return 0
}

# ---------------------------------------------------------------------- on
do_on() {
  local force=0 ip4 pfx ch ssid_hex up n p proto=0
  [ "$1" = "--force" ] && force=1

  if [ -f "$STATE" ]; then
    say "already running:"
    do_status
    return 0
  fi

  n=$(frame_ap)
  if [ -n "$n" ]; then
    if [ "$force" = 0 ]; then
      say "✗ the framework hotspot is up on $n."
      say "  diy replaces that path, it does not sit next to it: two APs would fight"
      say "  over the fixed alias address and over the client lists."
      say "  Run 'ah off' first, or use '--force' for a throwaway test AP on 10.42.0.1/24."
      log "✗ refused: framework AP on $n is up"
      return 1
    fi
    say "⚠ --force (test mode): $n is left alone, this AP uses 10.42.0.1/24"
    log "⚠ force mode: framework AP $n present, subnet 10.42.0.1/24"
  fi

  [ -x "$HAPD" ] || { say "✗ $HAPD not found"; return 1; }
  [ -x "$DNSMASQ" ] || { say "✗ $DNSMASQ not found"; return 1; }
  [ -d "$SYS_IEEE/$PHY" ] || { say "✗ $PHY not found"; return 1; }

  if [ "$force" = 1 ]; then
    ip4=10.42.0.1; pfx=24
  else
    ip4=${DIY_IP:-${PHONE_ALIAS_IP:-192.168.1.1}}
    pfx=${DIY_PREFIX:-${PHONE_ALIAS_PREFIX:-24}}
  fi
  diy_protocol_supported && proto=1

  # --- interface -----------------------------------------------------------
  ip link show "$IFC" >/dev/null 2>&1 && { iw dev "$IFC" del 2>/dev/null; sleep 0.3; }
  if ! iw phy "$PHY" interface add "$IFC" type __ap 2>/dev/null; then
    say "✗ firmware refused a new AP interface on $PHY"
    log "✗ iw phy $PHY interface add $IFC failed"
    return 1
  fi
  log "· created AP interface $IFC on $PHY"

  # --- hostapd config ------------------------------------------------------
  mkdir -p "$W/ctrl" 2>/dev/null
  ch=$(pick_channel "$(cfg_channel)")
  [ "$force" = 1 ] && ch=$(pick_channel "")
  ssid_hex=$(printf '%s' "${HOTSPOT_SSID:-AH-DIY}" | od -An -tx1 | tr -d ' \n')
  {
    echo "interface=$IFC"
    echo "driver=nl80211"
    echo "ctrl_interface=$W/ctrl"
    echo "hw_mode=$(ch_mode "$ch")"
    echo "channel=$ch"
    echo "ieee80211n=1"
    echo "ssid2=$ssid_hex"
    echo "utf8_ssid=1"
    echo "ignore_broadcast_ssid=0"
    if [ -n "${HOTSPOT_PASSWORD:-}" ] && [ "${#HOTSPOT_PASSWORD}" -ge 8 ]; then
      echo "wpa=2"
      echo "rsn_pairwise=CCMP"
      echo "wpa_key_mgmt=WPA-PSK"
      echo "wpa_passphrase=$HOTSPOT_PASSWORD"
    fi
  } > "$HAP_CONF"
  chmod 644 "$HAP_CONF"
  # hostapd drops to uid wifi, so it must be able to write here
  chown wifi:wifi "$W" "$W/ctrl" 2>/dev/null
  chmod 775 "$W" "$W/ctrl" 2>/dev/null

  # --- start hostapd -------------------------------------------------------
  rm -f "$HAP_PID"
  "$HAPD" -B -g "$W/global" -P "$HAP_PID" "$HAP_CONF" >/dev/null 2>&1
  sleep "$BOOT_SLEEP"
  if ! case "$(iw dev "$IFC" info 2>/dev/null)" in *'ssid'*) true;; *) false;; esac; then
    say "✗ hostapd did not bring the AP up (channel $ch may be taken)"
    log "✗ hostapd failed on channel $ch"
    p=$(cat "$HAP_PID" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    rm -f "$HAP_PID"
    iw dev "$IFC" del 2>/dev/null
    return 1
  fi
  log "✓ AP up: $IFC ch$ch"

  # --- address / route -----------------------------------------------------
  ip addr replace "$ip4/$pfx" dev "$IFC" 2>/dev/null
  ip link set "$IFC" up 2>/dev/null
  ip route replace "$(net24 "$ip4")" dev "$IFC" table local_network 2>/dev/null

  # --- forwarding ----------------------------------------------------------
  [ "$(cat "$IP_FORWARD_FILE" 2>/dev/null)" = "1" ] \
    || echo 1 > "$IP_FORWARD_FILE" 2>/dev/null
  up=$(upstream)
  [ -z "$up" ] && log "⚠ no upstream route yet, NAT left empty"
  if [ "$proto" = 1 ]; then
    protocol_rules_on "$IFC" "$ip4" "$pfx" "$up"
  else
    # 旧 netctl/缺 schema/AH_DIY_LEGACY=1：回到 1.91 直写；删旧意图，避免双重 ownership。
    rm -f "$DIY_JSON" 2>/dev/null
    legacy_rules_on "$IFC" "$ip4" "$up"
  fi

  # --- DHCP / DNS ----------------------------------------------------------
  n=$(echo "$ip4" | cut -d. -f1-3)
  "$DNSMASQ" --keep-in-foreground --interface="$IFC" --bind-interfaces \
    --no-resolv --no-poll --dhcp-ignore-names --dhcp-authoritative \
    --dhcp-range="$n.10,$n.200,12h" \
    --dhcp-option=3,"$ip4" --dhcp-option=6,"$ip4" \
    --server="${VPN_SHARE_DNS:-223.5.5.5}" \
    --dhcp-leasefile="$W/leases" --pid-file="$DNS_PID" --user=root \
    >>"$W/dnsmasq.log" 2>&1 &
  sleep "$DHCP_SLEEP"
  if [ -f "$DNS_PID" ] && [ -d "/proc/$(cat "$DNS_PID" 2>/dev/null)" ]; then
    log "✓ dnsmasq up on $IFC ($n.10-$n.200)"
  else
    if grep -q "Address already in use" "$W/dnsmasq.log" 2>/dev/null; then
      say "⚠ dnsmasq cannot bind udp/67: the system tethering DHCP server still owns it."
      say "  expected while the framework hotspot is up (i.e. in --force mode)."
      say "  with the framework hotspot off this port is free and DHCP works."
    else
      say "⚠ dnsmasq did not start, see $W/dnsmasq.log"
    fi
    log "✗ dnsmasq failed (udp/67 busy or config error)"
  fi

  # --- ssh allow-list ------------------------------------------------------
  if iptables -S TERMUX_SSHD >/dev/null 2>&1; then
    while iptables -C TERMUX_SSHD -s "$(net24 "$ip4")" -p tcp --dport 8022 -j ACCEPT 2>/dev/null; do
      iptables -D TERMUX_SSHD -s "$(net24 "$ip4")" -p tcp --dport 8022 -j ACCEPT 2>/dev/null || break
    done
    iptables -I TERMUX_SSHD 1 -s "$(net24 "$ip4")" -p tcp --dport 8022 -j ACCEPT 2>/dev/null
  fi

  {
    echo "ifc=$IFC"
    echo "ip=$ip4"
    echo "prefix=$pfx"
    echo "ch=$ch"
    echo "up=$up"
    echo "ssid=${HOTSPOT_SSID:-AH-DIY}"
    echo "test=$force"
    echo "ts=$(date +%s)"
  } > "$STATE"
  chmod 600 "$STATE"

  say "✓ DIY AP up: $IFC  ch$ch  ${ip4}/${pfx}  upstream=${up:-none}"
  say "  ssh: ssh -p 8022 <user>@${ip4}   (allow-list: $(net24 "$ip4"))"
  log "✓ diy on complete: $IFC ch$ch $ip4/$pfx up=${up:-none}"
  return 0
}

# --------------------------------------------------------------------- off
do_off() {
  local ip4 pfx up p n proto=0
  ip4=$(st_get ip); [ -z "$ip4" ] && ip4=$(state_get "$DIY_JSON" ip 2>/dev/null)
  [ -z "$ip4" ] && ip4=${PHONE_ALIAS_IP:-192.168.1.1}
  pfx=$(st_get prefix); [ -z "$pfx" ] && pfx=$(state_get "$DIY_JSON" prefix 2>/dev/null)
  case "$pfx" in ''|*[!0-9]*) pfx=24 ;; esac
  up=$(st_get up); [ -z "$up" ] && up=$(state_get "$DIY_JSON" upstream 2>/dev/null)
  diy_protocol_supported && proto=1

  # 1. hostapd: by pidfile, then by any process carrying our conf
  p=$(cat "$HAP_PID" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  for p in $(pgrep -f "hostapd.*$HAP_CONF" 2>/dev/null); do kill "$p" 2>/dev/null; done
  # 2. dnsmasq: by pidfile, then by our interface
  p=$(cat "$DNS_PID" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  for p in $(pgrep -f "dnsmasq.*--interface=$IFC" 2>/dev/null); do kill "$p" 2>/dev/null; done
  sleep "$OFF_SLEEP"

  # 3. rules - removed by feature, so a half-finished start still cleans up
  if [ "$proto" = 1 ]; then
    # 意图 want=0 → netctl prune 掉 AH_DIY_FWD/AH_DIY_NAT（即使 STATE 已丢/半启动）。
    protocol_rules_off "$ip4" "$pfx" "$up"
  else
    rm -f "$DIY_JSON" 2>/dev/null
    legacy_rules_off
  fi

  # 4. ssh allow-list entry
  if iptables -S TERMUX_SSHD >/dev/null 2>&1; then
    while iptables -C TERMUX_SSHD -s "$(net24 "$ip4")" -p tcp --dport 8022 -j ACCEPT 2>/dev/null; do
      iptables -D TERMUX_SSHD -s "$(net24 "$ip4")" -p tcp --dport 8022 -j ACCEPT 2>/dev/null || break
    done
  fi

  # 5. route + interface
  ip route del "$(net24 "$ip4")" dev "$IFC" table local_network 2>/dev/null
  iw dev "$IFC" del 2>/dev/null

  # 6. state
  rm -rf "$W"
  if [ -f "$STATE" ]; then
    rm -f "$STATE"
    log "✓ diy off: $IFC removed, rules flushed"
  else
    log "· diy off: nothing was running"
  fi
  say "✓ DIY AP off (idempotent: safe to run twice)"
  return 0
}

case "$1" in
  on)     shift; do_on "$@" ;;
  off)    do_off ;;
  status|'') do_status ;;
  *) echo "usage: diy.sh on [--force] | off | status" >&2; exit 2 ;;
esac
