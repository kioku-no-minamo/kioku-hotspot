#!/system/bin/sh
# tools/vipmap.sh —— 固定入口 VIP（默认关闭）
#
# 手机拥有 VIP 地址（如 192.168.1.2），把发往 VIP 的包 DNAT 到目标客户端
# 当前 DHCP 地址，并用 conntrack 反向 SNAT，让客户端始终看到 VIP。
#
# 本脚本只负责本地事实与意图：
#   - 发现目标、把 VIP/32 挂到共享接口（ip addr replace/del，不是 iptables）；
#   - 写 $AH_STATE_DIR/vip.json（schema: conf/schema/vip.schema），再调用 netctl reconcile；
#     nat PREROUTING/OUTPUT/POSTROUTING 的规则由 netctl 在 AHCTL_VIP_PRE / AHCTL_VIP_OUT /
#     AHCTL_VIP_POST 生成（--comment ahctl-vip）。本脚本不写任何 iptables 规则。
#   - /data/local/tmp/ah_vip.state（ifc|vip|target）仍保留：api.sh 读它显示映射，
#     stabilityd 的 VIP 探针也读它取目标/判断是否启用。
#   - 旧版 --comment ah-vip 规则（含重复 OUTPUT）由 netctl.sh cleanup-legacy 一次性清理。
#
# 关键边界：
#   - 只匹配 dport/destination == VIP；不碰 192.168.1.1、DNS、20450；
#   - 默认 VIP_FORWARD=0，关闭时不加地址、不写任何规则；
#   - 目标 IP 由 MAC 从 ARP/DHCP lease 动态发现；找不到目标就不装 VIP；
#   - PC 固定入口：VIP_ADDR + VIP_PC_MAC；
#   - 多客户端固定入口：VIP_MAP="MAC=VIP,MAC=VIP"。
#
# 用法：vipmap.sh ensure|start|stop|status
# 环境变量（离线测试用）：AH_STATE_DIR、STATE_SCHEMA_DIR、AH_LOG、AH_VIP_DIR（默认
#   /data/local/tmp）、VIP_CONF、NETCTL_SH。
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF=${VIP_CONF:-$MODDIR/config.conf}
[ -f "$CONF" ] && . "$CONF" 2>/dev/null
LOG=${AH_LOG:-/data/local/tmp/auto_hotspot.log}
[ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
[ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR="$MODDIR/conf/schema"
NETCTL=${NETCTL_SH:-$MODDIR/tools/netctl.sh}
VIP_TMP=${AH_VIP_DIR:-/data/local/tmp}
STATE=$VIP_TMP/ah_vip.state
SIG=$VIP_TMP/ah_vip.sig
LOCK=$VIP_TMP/ah_vip.lock
MISS=$VIP_TMP/ah_vip.miss          # 连续解析失败次数
LOGKEY=$VIP_TMP/ah_vip.logkey      # 日志去重：上一次输出的消息键
. "$MODDIR/tools/state.sh"

: "${VIP_FORWARD:=0}"
: "${VIP_ADDR:=192.168.1.2}"
: "${VIP_PC_MAC:=}"
: "${VIP_MAP:=}"
: "${VIP_IFACE:=}"
: "${VPN_SHARE_USB:=1}"
# 解析不到目标时不要立刻拆映射：ip neigh 会瞬时缺失，拆掉再建会让 PC 的
# 固定入口闪断（实测 2.4 小时里重下发 36 次）。连续 N 次失败才认定目标真的不在。
: "${VIP_LOST_CONFIRM:=3}"
case "$VIP_LOST_CONFIRM" in ''|*[!0-9]*) VIP_LOST_CONFIRM=3 ;; esac
[ "$VIP_LOST_CONFIRM" -lt 1 ] && VIP_LOST_CONFIRM=1

log() { echo "[$(date '+%m-%d %H:%M:%S')] [vipmap] $*" >> "$LOG"; }

# 同 §7.12 的分组去重：stabilityd 每 5 秒调一次 ensure，同一种消息只应记一行。
vip_log() {
  local k="$1"; shift
  [ "$(cat "$LOGKEY" 2>/dev/null)" = "$k" ] && return 0
  printf '%s' "$k" > "$LOGKEY" 2>/dev/null
  log "$*"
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
vip_iface() {
  local i
  if [ -n "$VIP_IFACE" ] && ip link show "$VIP_IFACE" >/dev/null 2>&1; then
    echo "$VIP_IFACE"; return 0
  fi
  i=$(ap_iface); [ -n "$i" ] && { echo "$i"; return 0; }
  for i in $(usb_ifaces); do echo "$i"; return 0; done
  return 1
}

# 全部共享接口（AP + USB）。VIP 的目标可能接在任意一个上：PC 从 Wi-Fi 切到
# USB 共享后，只在 wlan2 的 neigh 里找就会 "target not resolvable"（2026-12-15）。
vip_ifaces() {
  local i seen=" "
  if [ -n "$VIP_IFACE" ] && ip link show "$VIP_IFACE" >/dev/null 2>&1; then
    echo "$VIP_IFACE"; return 0
  fi
  # 注意：不看 VPN_SHARE_USB —— VIP 是本地入口，和 VPN 共享开关无关；即使 VPN 共享
  # 只开了 AP，USB 上的目标也要能找到并加 VIP 规则（2026-12-15 确认的语义）。
  for i in $(ap_iface) $(usb_ifaces); do
    [ -n "$i" ] || continue
    case "$seen" in *" $i "*) continue ;; esac
    seen="$seen$i "
    echo "$i"
  done
}

# find_target <mac> → "ifc|ip"（在全部共享接口里找该 MAC 的当前地址）
find_target() {
  local mac="$1" i ip line dev
  mac=$(lower "$mac")
  for i in $(vip_ifaces); do
    ip=$(ip neigh show dev "$i" 2>/dev/null \
      | awk -v m="$mac" 'tolower($0) ~ m && $1 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ {print $1; exit}')
    if [ -n "$ip" ]; then printf '%s|%s\n' "$i" "$ip"; return 0; fi
  done
  # ARP 过期时退回 dumpsys tethering 的 DHCP lease；它不标接口，用路由反查属于哪个共享接口
  line=$(dumpsys tethering 2>/dev/null | grep -i "$mac" | head -1)
  [ -n "$line" ] || return 1
  ip=$(echo "$line" | grep -oE '/[0-9.]+=downstream' | head -1 | sed 's#^/##; s/=downstream$//')
  [ -n "$ip" ] || return 1
  dev=$(ip route get "$ip" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
  [ -n "$dev" ] || return 1
  case " $(vip_ifaces) " in *" $dev "*) ;; *) return 1 ;; esac
  printf '%s|%s\n' "$dev" "$ip"
}

is_ipv4() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
is_mac() { echo "$1" | grep -Eiq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; }
lower() { echo "$1" | tr 'A-F' 'a-f'; }

find_ip() { # iface mac
  local ifc="$1" mac ip line
  mac=$(lower "$2")
  ip=$(ip neigh show dev "$ifc" 2>/dev/null \
    | awk -v m="$mac" 'tolower($0) ~ m && $1 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ {print $1; exit}')
  [ -n "$ip" ] && { echo "$ip"; return 0; }
  # Java DhcpServer 的 lease 在 dumpsys tethering 里；ARP 过期时兜底。
  line=$(dumpsys tethering 2>/dev/null | grep -i "$mac" | head -1)
  [ -n "$line" ] && ip=$(echo "$line" | grep -oE '/[0-9.]+=downstream' | head -1 \
    | sed 's#^/##; s/=downstream$//')
  [ -n "$ip" ] && { echo "$ip"; return 0; }
  return 1
}

acquire_lock() {
  local p
  if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; return 0; fi
  p=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$p" ] && [ -d "/proc/$p" ]; then return 1; fi
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null && { echo $$ > "$LOCK/pid"; return 0; }
  return 1
}
release_lock() { rm -rf "$LOCK" 2>/dev/null; }

# 只读统计（status / teardown 判断用；不写 iptables）。含旧注释 ah-vip 只用于判断"有东西可撤"。
rules_count() { iptables -t nat -S 2>/dev/null | grep -cE -- '--comment (ahctl-vip|ah-vip)( |$)'; }

clean_state() {
  local ifc vip target
  if [ -f "$STATE" ]; then
    while IFS='|' read -r ifc vip target; do
      [ -n "$ifc" ] && [ -n "$vip" ] && ip addr del "$vip/32" dev "$ifc" 2>/dev/null
    done < "$STATE"
  fi
  rm -f "$STATE" "$SIG"
}

# 只做撤销：删地址 + 写 vip.json want=0 + netctl 对账；不写日志（由调用方决定记哪一句）。
# 显式 stop 时即使之前没有映射也会写 want=0（清掉可能漂移的规则）。
stop_all() {
  local ow om changed=0
  clean_state
  rm -f "$MISS"
  if [ -f "$AH_STATE_DIR/vip.json" ]; then
    ow=$(state_get "$AH_STATE_DIR/vip.json" want 2>/dev/null)
    om=$(state_get "$AH_STATE_DIR/vip.json" mappings 2>/dev/null)
    [ "$ow" = "0" ] && [ -z "$om" ] || changed=1
  else
    changed=1
  fi
  state_write vip want=0 mappings="" 2>/dev/null || true
  if [ "$changed" = "1" ]; then
    sh "$NETCTL" reconcile --force >/dev/null 2>&1
  else
    sh "$NETCTL" reconcile >/dev/null 2>&1
  fi
}

# 撤销现有设置；只有"确实有东西可撤"时才写 want=0 + 记一行，避免关闭状态下的空转。
teardown_logged() { # key message
  local k="$1"; shift
  local had=0 rn
  [ -f "$STATE" ] && had=1
  [ "$(state_get "$AH_STATE_DIR/vip.json" want 2>/dev/null)" = "1" ] && had=1
  rn=$(rules_count 2>/dev/null)
  case "$rn" in ''|*[!0-9]*) rn=0 ;; esac
  [ "$rn" -gt 0 ] && had=1
  if [ "$had" = "1" ]; then
    stop_all >/dev/null 2>&1
    vip_log "$k" "$*"
  else
    rm -f "$MISS"
  fi
}

# 本地地址（不是 iptables）：幂等替换 VIP/32。
add_addr() { # iface vip
  local ifc="$1" vip="$2" addrs
  # 1.90（docs/43）：地址已在就直接返回，不再无条件 `ip addr replace`。
  # replace 即使值不变也会发 RTM_NEWADDR；ah-netd 会把 daemon 每轮（~30s）的 VIP ensure
  # 当作 addr 事件 → 触发 netctl reconcile（约 600–900ms + 锁竞争）。跳过无变化的 replace
  # 可消除周期性 addr 事件/无谓 reconcile；地址缺失/被系统清掉时仍会补挂。
  # 注意：不用 `ip -o addr show` 后接 grep -q 的管道（grep -q 提前退出会让写端可能 SIGPIPE/互等，smoke 门禁拦）。
  addrs=$(ip -o addr show dev "$ifc" 2>/dev/null)
  case "$addrs" in
    *"inet $vip/32 "*) return 0 ;;
  esac
  ip addr replace "$vip/32" dev "$ifc" noprefixroute 2>/dev/null \
    || ip addr add "$vip/32" dev "$ifc" noprefixroute 2>/dev/null
}

status() {
  local ifc maps n
  ifc=$(vip_iface)
  maps=$(grep -c . "$STATE" 2>/dev/null)
  n=$(rules_count 2>/dev/null)
  echo "enabled=$VIP_FORWARD"
  echo "state=$([ -n "$maps" ] && echo on || echo off)"
  echo "iface=${ifc:-}"
  echo "pc_mac=$VIP_PC_MAC"
  echo "pc_vip=$VIP_ADDR"
  echo "maps=${maps:-0}"
  echo "rules=${n:-0}"
}

ensure() {
  local ifc mac vip target sig desired="" lines=0 miss=0 msg="" hit maps="" rn=0
  local ow="" om="" old_sig="" old_lines=0 changed=0
  [ "$VIP_FORWARD" = "1" ] || { teardown_logged disabled "· vip: forwarding withdrawn (disabled)"; return 0; }
  [ -n "$(vip_ifaces)" ] || { teardown_logged noiface "· vip: forwarding withdrawn (no shared interface)"; return 0; }

  # PC 固定入口（VIP_PC_MAC 可写多个 MAC，逗号/空格分隔：Wi-Fi 与 USB RNDIS 的 MAC 不同）
  if [ -n "$VIP_PC_MAC" ] && is_ipv4 "$VIP_ADDR"; then
    vip="$VIP_ADDR"
    if [ "$vip" != "192.168.1.1" ]; then
      for mac in $(echo "$VIP_PC_MAC" | tr ',;' '  '); do
        is_mac "$mac" || continue
        hit=$(find_target "$mac" 2>/dev/null)
        [ -n "$hit" ] || continue
        # 注意：mksh 会把 ${hit%%|*} 的 | 当模式「或」→ 解析出空 / 整串。用 cut。
        ifc=$(printf '%s' "$hit" | cut -d'|' -f1)
        target=$(printf '%s' "$hit" | cut -d'|' -f2)
        [ "$target" != "$vip" ] && desired="$desired${ifc}|${vip}|${target}
"
        break
      done
    fi
  fi
  # MAC=VIP 多客户端（未来固定入口）
  echo "$VIP_MAP" | tr ',;' '\n' | while IFS= read -r ent; do
    mac=$(echo "$ent" | sed 's/^ *//; s/ *=.*//; s/ *$//')
    vip=$(echo "$ent" | sed 's/.*= *//; s/ *$//')
    is_mac "$mac" || continue
    is_ipv4 "$vip" || continue
    [ "$vip" = "192.168.1.1" ] && continue
    hit=$(find_target "$mac" 2>/dev/null)
    [ -n "$hit" ] || continue
    ifc=$(printf '%s' "$hit" | cut -d'|' -f1)
    target=$(printf '%s' "$hit" | cut -d'|' -f2)
    [ "$target" != "$vip" ] && printf '%s|%s|%s\n' "$ifc" "$vip" "$target"
  done > "$VIP_TMP/ah_vip_map" 2>/dev/null
  if [ -s "$VIP_TMP/ah_vip_map" ]; then
    desired="$desired$(cat "$VIP_TMP/ah_vip_map")
"
  fi
  rm -f "$VIP_TMP/ah_vip_map"

  # 去掉重复 VIP（后者不覆盖前者）
  desired=$(printf '%s' "$desired" | awk -F'|' 'NF==3 && !seen[$2]++ {print}')
  if [ -z "$desired" ]; then
    # 目标解析不到：可能只是 ip neigh 的瞬时缺失。已有映射时先留着，
    # 连续 VIP_LOST_CONFIRM 次都失败才认定"人真的走了"，此时才撤映射。
    lines=$(grep -c . "$STATE" 2>/dev/null) || lines=0
    case "$lines" in ''|*[!0-9]*) lines=0 ;; esac
    miss=$(cat "$MISS" 2>/dev/null) || miss=0
    case "$miss" in ''|*[!0-9]*) miss=0 ;; esac
    miss=$((miss + 1))
    printf '%s' "$miss" > "$MISS" 2>/dev/null
    if [ "$lines" -gt 0 ] && [ "$miss" -lt "$VIP_LOST_CONFIRM" ]; then
      vip_log kept "· vip: target not resolvable, keeping the current mapping"
      return 0
    fi
    rn=$(rules_count 2>/dev/null)
    case "$rn" in ''|*[!0-9]*) rn=0 ;; esac
    if [ "$lines" -gt 0 ] || [ "$(state_get "$AH_STATE_DIR/vip.json" want 2>/dev/null)" = "1" ] || [ "$rn" -gt 0 ]; then
      teardown_logged notarget "· vip: forwarding withdrawn (target not resolvable)"
    else
      vip_log nomap "· vip: no resolvable target (PC offline?), nothing to map"
    fi
    return 0
  fi
  rm -f "$MISS"
  sig=$(printf '%s\n' "$desired" | awk 'NF { printf "%s%s", (n++ ? ";" : ""), $0 }')
  maps="$sig"
  ow=$(state_get "$AH_STATE_DIR/vip.json" want 2>/dev/null)
  om=$(state_get "$AH_STATE_DIR/vip.json" mappings 2>/dev/null)
  changed=0
  [ "$ow" = "1" ] && [ "$om" = "$maps" ] || changed=1
  old_sig=$(cat "$SIG" 2>/dev/null)
  old_lines=$(grep -c . "$STATE" 2>/dev/null) || old_lines=0
  case "$old_lines" in ''|*[!0-9]*) old_lines=0 ;; esac
  # 用 awk 拼可读结果。不能写 ${ent%%|*}：mksh（root 的 /system/bin/sh）会把模式
  # 里的 | 当成“或”，于是 `|*` 匹配整串、拼出来是空的——bash 下却完全正常（§7.20 同类）。
  msg=$(printf '%s\n' "$desired" | awk -F'|' 'NF==3 {printf "%s%s→%s(%s)", (n++ ? " " : ""), $2, $3, $1}')

  if [ "$changed" = "0" ] && [ "$old_sig" = "$sig" ] && [ "$old_lines" -gt 0 ]; then
    # 意图未变：地址幂等补挂；2.01：不再每轮 netctl reconcile（旧版 ~0.6s/轮；daemon 每 30s
    # vip_guard → ensure，且与 stabilityd 周期对账抢锁）。地址缺失时 add_addr 触发 addr 事件由
    # netwatch 对账；规则漂移由 stabilityd 周期 reconcile 兜底。
    printf '%s\n' "$desired" | while IFS='|' read -r ifc vip target; do
      [ -n "$ifc" ] && [ -n "$vip" ] && add_addr "$ifc" "$vip"
    done
    vip_log "on:$sig" "✓ vip: ${msg}"
    return 0
  fi

  # 映射变化（或首次）：先撤旧地址，再挂新地址，写 ah_vip.state + vip.json，force 对账。
  clean_state
  : > "$STATE.$$"
  printf '%s\n' "$desired" | while IFS='|' read -r ifc vip target; do
    [ -n "$ifc" ] && [ -n "$vip" ] && [ -n "$target" ] || continue
    add_addr "$ifc" "$vip"
    printf '%s|%s|%s\n' "$ifc" "$vip" "$target" >> "$STATE.$$"
  done
  mv -f "$STATE.$$" "$STATE"
  printf '%s' "$sig" > "$SIG"
  if ! state_write vip want=1 mappings="$maps"; then
    vip_log statefail "✗ vip: state_write vip.json failed"
    return 0
  fi
  if [ "$changed" = "1" ]; then
    sh "$NETCTL" reconcile --force >/dev/null 2>&1
  else
    sh "$NETCTL" reconcile >/dev/null 2>&1
  fi
  # 键里带上 sig：重复下发被压成一行，但目标 IP 真的变了仍然会记一条。
  vip_log "on:$sig" "✓ vip: ${msg}"
}

map_current() {
  sed -n 's/^VIP_MAP=//p' "$CONF" 2>/dev/null | tail -1 | tr -d ' \r"'
}

map_write() {
  local val="$1" tmp="$VIP_TMP/ah_vip_conf.$$"
  awk -v val="$val" '
    BEGIN { m=0; v=0 }
    /^VIP_MAP=/ { print "VIP_MAP=" val; m=1; next }
    /^VIP_FORWARD=/ { print "VIP_FORWARD=1"; v=1; next }
    { print }
    END { if (!m) print "VIP_MAP=" val; if (!v) print "VIP_FORWARD=1" }
  ' "$CONF" > "$tmp" && mv -f "$tmp" "$CONF"
  chmod 600 "$CONF" 2>/dev/null
}

map_action() {
  local action="${1:-}" mac vip old new ent em found=0
  mac=$(lower "$2")
  vip="${3:-}"
  is_mac "$mac" || { echo "ERR MAC 格式不对"; return 1; }
  if [ "$action" = "set" ]; then
    is_ipv4 "$vip" || { echo "ERR VIP 格式不对"; return 1; }
    [ "$vip" = "192.168.1.1" ] && { echo "ERR VIP 不能是 192.168.1.1"; return 1; }
  elif [ "$action" != "del" ]; then
    echo "ERR 用法: vipmap map set MAC VIP | map del MAC"; return 1
  fi
  old=$(map_current)
  new=""
  if [ -n "$old" ]; then
    IFS=','; for ent in $old; do
      em=$(echo "$ent" | sed 's/ *=.*//; s/^ *//; s/ *$//')
      if [ "$(lower "$em")" = "$mac" ]; then
        found=1
        [ -n "$vip" ] && new="${new}${mac}=${vip},"
      else
        [ -n "$ent" ] && new="${new}${ent},"
      fi
    done; unset IFS
  fi
  if [ "$found" = "0" ] && [ -n "$vip" ]; then new="${new}${mac}=${vip},"; fi
  new=${new%,}
  map_write "$new"
  VIP_FORWARD=1
  VIP_MAP="$new"
  echo "OK"
  vip_log "map:$mac" "· vip: MAC→VIP $mac=${vip:-removed}"
}

case "${1:-ensure}" in
  ensure)
    acquire_lock || exit 0
    ensure
    release_lock
    ;;
  start)
    VIP_FORWARD=1
    acquire_lock || exit 0
    ensure
    release_lock
    ;;
  stop|off)
    acquire_lock || exit 0
    stop_all
    vip_log off "· vip: forwarding stopped"
    release_lock
    ;;
  map) shift; acquire_lock || exit 0; map_action "$@"; _rc=$?; release_lock; [ "$_rc" = 0 ] && sh "$0" ensure; exit "$_rc" ;;
  status) status ;;
  *) echo "用法: vipmap.sh ensure|start|stop|status" >&2; exit 2 ;;
esac
