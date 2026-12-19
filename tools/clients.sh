#!/system/bin/sh
# tools/clients.sh —— 热点客户端访问控制：白名单 / 客户端上限 / 踢人 / 暂停 / 受限页面
#
# 1.92 协议化（docs/48）：本脚本计算“意图”并写 $AH_STATE_DIR/clients.json
#   （schema: conf/schema/clients.schema），再调用 tools/netctl.sh reconcile；
#   AH_CLIENTS（filter v4+v6）/ AH_PAUSE / AH_PORTAL 由 netctl 统一生成，不再由本脚本直写。
#   - apply/clear：写意图 + reconcile；意图签名未变时幂等返回（不调 netctl）。
#   - 降级：若 netctl 不支持 clients 意图（缺 nc_clients_protocol 标记或 clients.schema），
#     或显式设置 AH_CLIENTS_LEGACY=1，则回退到旧版直写实现（下面 legacy 区块，行为同 1.91）。
#     旧版直写只在降级时使用；test_ownership.sh 将直接 iptables 写操作限定在该区块内。
#
# 原理：AP 是路由模式（非桥接），客户端帧从 AP 接口进来，可用 iptables 的
#       -m mac --mac-source 精确匹配。AH_CLIENTS 链挂在 INPUT/FORWARD 的
#       「-i <AP接口>」入口，只放行允许的 MAC，其余 DROP。
#       被拒的设备仍能关联，但拿不到 DHCP、也无法转发 → 实际不可用。
#
# 用法：clients.sh apply | clear | list | status
#       clients.sh allow <MAC> | deny <MAC>
#       clients.sh kick <MAC> [秒=300] | unkick <MAC>
#       clients.sh pause <MAC> | unpause <MAC>
#       clients.sh mode on|off      （白名单开关，写回 config.conf）
#       clients.sh portal on|off    （受限页面开关，写回 config.conf）
#       clients.sh max <N>          （客户端上限，写回 config.conf，0=不限）
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF=${AH_CONFIG:-$MODDIR/config.conf}
[ -f "$CONF" ] && . "$CONF" 2>/dev/null

# 状态/意图目录：默认 /data/local/tmp/ah_state；离线测试用 AH_STATE_DIR / STATE_SCHEMA_DIR 覆盖。
. "$MODDIR/tools/state.sh"

NETCTL=$MODDIR/tools/netctl.sh
CLIENTS_JSON=$AH_STATE_DIR/clients.json
TMP_CLIENTS=${AH_CLIENTS_TMP:-/data/local/tmp}
ALLOW=${AH_CLIENTS_ALLOW:-$MODDIR/clients.allow}
BLOCK=$TMP_CLIENTS/ah_clients.block      # 每行：MAC 过期时间戳
ACTIVE=$TMP_CLIENTS/ah_block_active
PAUSE=$TMP_CLIENTS/ah_clients.pause      # 每行一个 MAC
SIG=$TMP_CLIENTS/ah_clients.sig
PORTAL_SH=${AH_CLIENTS_PORTAL_SH:-$MODDIR/tools/portal.sh}
PORTAL_PORT=${PORTAL_PORT:-8088}
LOG=${AH_LOG:-/data/local/tmp/auto_hotspot.log}
CHAIN=AH_CLIENTS
PAUSE_CHAIN=AH_PAUSE                        # 只断外网、保留局域网
V6=ip6tables                                # IPv4 链的 IPv6 镜像（见 legacy apply 里的说明）
NAT_CHAIN=AH_PORTAL
mkdir -p "$TMP_CLIENTS" 2>/dev/null

log() { echo "[$(date '+%m-%d %H:%M:%S')] [clients] $*" >> "$LOG"; }
has_v6() { command -v "$V6" >/dev/null 2>&1; }
v6_blocked() { has_v6 && [ -n "$($V6 -S $CHAIN 2>/dev/null | grep -m1 -- '-j DROP')" ]; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}

valid_mac() {
  echo "$1" | grep -Eiq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
}
append_line() { # file line：确保上一行有换行，避免手工编辑后两条粘连
  local f="$1" line="$2"
  [ -s "$f" ] && [ -n "$(tail -c 1 "$f" 2>/dev/null)" ] && printf '\n' >> "$f"
  printf '%s\n' "$line" >> "$f"
}

stations() { iw dev "$(ap_iface)" station dump 2>/dev/null | awk '/^Station/{print $2}'; }
lc() { echo "$1" | tr 'A-Z' 'a-z'; }

# 优先用配置里的固定别名（192.168.1.1）：接口上还有运营商 DHCP 的地址，
# 取错了网段，暂停外网 / 受限页面的判断都会跟错
ap_ip() {
  local ifc want a addrs
  ifc=$(ap_iface); [ -z "$ifc" ] && return 1
  want=${PHONE_ALIAS_IP:-192.168.1.1}
  addrs=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
  for a in $addrs; do [ "$a" = "$want" ] && { echo "$a"; return 0; }; done
  echo "$addrs" | head -1
}

# 计算"已连接但不在允许列表"的设备
build_paused() { [ -f "$PAUSE" ] && grep -vE '^[[:space:]]*(#|$)' "$PAUSE" | tr 'A-Z' 'a-z'; }

build_blocked() {
  local mac m out=""
  for mac in $(stations); do
    m=$(lc "$mac")
    case " $(build_allowed) " in *" $m "*) continue ;; esac
    out="$out $m"
  done
  echo $out
}

# 生成"当前允许的 MAC 列表"（空格分隔）
build_allowed() {
  local mac m now out=""
  now=$(date +%s)
  : > "$ACTIVE"
  if [ -f "$BLOCK" ]; then
    awk -v now="$now" '$2+0 > now {print tolower($1)}' "$BLOCK" 2>/dev/null > "$ACTIVE"
    # 顺手清理过期条目
    awk -v now="$now" '$2+0 > now' "$BLOCK" 2>/dev/null > "$BLOCK.tmp" && mv -f "$BLOCK.tmp" "$BLOCK"
  fi

  for mac in $(stations); do
    m=$(lc "$mac")
    grep -qx "$m" "$ACTIVE" 2>/dev/null && continue
    if [ "${CLIENT_WHITELIST:-0}" = "1" ]; then
      [ -f "$ALLOW" ] || continue
      awk -v m="$m" '{ gsub(/[ \t\r]/,""); if (tolower($0)==m) f=1 } END{ exit !f }' "$ALLOW" || continue
    fi
    out="$out $m"
  done

  if [ "${MAX_CLIENTS:-0}" -gt 0 ] 2>/dev/null; then
    out=$(echo $out | tr ' ' '\n' | awk 'NF' | head -n "$MAX_CLIENTS" | tr '\n' ' ')
  fi
  echo $out
}

policy_active() {
  [ "${CLIENT_WHITELIST:-0}" = "1" ] && return 0
  [ "${MAX_CLIENTS:-0}" -gt 0 ] 2>/dev/null && return 0
  [ -s "$ACTIVE" ] && return 0
  return 1
}

# >>> clients legacy direct-write fallback
# 仅当 netctl 不支持 clients 意图（旧版 netctl/缺 schema）或 AH_CLIENTS_LEGACY=1 时使用。
# 行为与 1.91 完全一致：直接写 AH_CLIENTS/AH_PAUSE/AH_PORTAL。test_ownership.sh 限定
# 本文件的直接 iptables 写操作只允许出现在这两个标记之间。
#
# 暂停外网：匹配源 MAC，目标是"非热点网段"才 DROP（局域网 / 手机服务照常）
# 这条链不受白名单开关影响，clear() 也不会删它
apply_pause() {
  local ifc ip subnet m
  ifc=$(ap_iface); [ -z "$ifc" ] && return 0
  ip=$(ap_ip); [ -z "$ip" ] && return 0
  subnet=$(echo "$ip" | awk -F. '{print $1"."$2"."$3".0/24"}')
  iptables -N $PAUSE_CHAIN 2>/dev/null
  iptables -F $PAUSE_CHAIN 2>/dev/null
  for m in $(build_paused); do
    iptables -A $PAUSE_CHAIN -m mac --mac-source "$m" ! -d "$subnet" -j DROP 2>/dev/null
  done
  # 直达钩子必须排在 AH_CLIENTS 前面（白名单会 RETURN，先在它之前拦掉外网）
  while iptables -D FORWARD -i "$ifc" -j $PAUSE_CHAIN 2>/dev/null; do :; done
  iptables -I FORWARD 1 -i "$ifc" -j $PAUSE_CHAIN 2>/dev/null
}

legacy_apply() {
  local ifc allowed blocked sig ip portal=0
  ifc=$(ap_iface)
  [ -z "$ifc" ] && { legacy_clear; return 0; }

  allowed=$(build_allowed)
  if ! policy_active; then
    legacy_clear
    apply_pause          # 白名单关着，"暂停外网"照样生效
    return 0
  fi

  blocked=$(build_blocked)
  paused=$(build_paused)

  # 白名单 + 开门户：未授权设备保留 DHCP/DNS，但 80 端口被转到受限页面
  if [ "${CLIENT_WHITELIST:-0}" = "1" ] && [ "${CLIENT_PORTAL:-1}" = "1" ] && [ -n "$blocked" ]; then
    ip=$(ap_ip)
    [ -n "$ip" ] && portal=1
  fi

  sig="$ifc|$allowed|$blocked|$portal|$paused"
  [ "$(cat "$SIG" 2>/dev/null)" = "$sig" ] && return 0

  apply_pause

  # ---- filter 链 ----
  iptables -N $CHAIN 2>/dev/null
  iptables -F $CHAIN 2>/dev/null
  for m in $allowed; do
    iptables -A $CHAIN -m mac --mac-source "$m" -j RETURN 2>/dev/null
  done
  if [ "$portal" = "1" ]; then
    for m in $blocked; do
      # 保留 DHCP / DNS / 受限页面端口，其余全丢
      iptables -A $CHAIN -m mac --mac-source "$m" -p udp --dport 67 -j RETURN 2>/dev/null
      iptables -A $CHAIN -m mac --mac-source "$m" -p udp --dport 53 -j RETURN 2>/dev/null
      iptables -A $CHAIN -m mac --mac-source "$m" -p tcp --dport 53 -j RETURN 2>/dev/null
      iptables -A $CHAIN -m mac --mac-source "$m" -p tcp --dport "$PORTAL_PORT" -j RETURN 2>/dev/null
    done
  fi
  iptables -A $CHAIN -j DROP 2>/dev/null
  iptables -C INPUT   -i "$ifc" -j $CHAIN 2>/dev/null || iptables -I INPUT   1 -i "$ifc" -j $CHAIN 2>/dev/null
  iptables -C FORWARD -i "$ifc" -j $CHAIN 2>/dev/null || iptables -I FORWARD 1 -i "$ifc" -j $CHAIN 2>/dev/null

  # ---- IPv6 同步封 ----
  # 必须做：本机热点会把运营商下发的公网 IPv6（PD/SLAAC）直接发给客户端，
  # 只封 IPv4 时被拒设备照样能走 IPv6 上网。ip6tables 的 -m mac 一样可用；
  # 被拒设备在 v6 上直接 DROP（没法把 v6 的 80 端口 DNAT 到 v4 的提示页，
  # 浏览器会高速回落 IPv4，再撞上 AH_PORTAL 的 DNAT）。
  if has_v6; then
    $V6 -N $CHAIN 2>/dev/null
    $V6 -F $CHAIN 2>/dev/null
    for m in $allowed; do
      $V6 -A $CHAIN -m mac --mac-source "$m" -j RETURN 2>/dev/null
    done
    $V6 -A $CHAIN -j DROP 2>/dev/null
    $V6 -C INPUT   -i "$ifc" -j $CHAIN 2>/dev/null || $V6 -I INPUT   1 -i "$ifc" -j $CHAIN 2>/dev/null
    $V6 -C FORWARD -i "$ifc" -j $CHAIN 2>/dev/null || $V6 -I FORWARD 1 -i "$ifc" -j $CHAIN 2>/dev/null
  fi

  # ---- nat 链（把 80 转到受限页面） ----
  if [ "$portal" = "1" ]; then
    iptables -t nat -N $NAT_CHAIN 2>/dev/null
    iptables -t nat -F $NAT_CHAIN 2>/dev/null
    for m in $blocked; do
      iptables -t nat -A $NAT_CHAIN -m mac --mac-source "$m" -p tcp --dport 80 \
        -j DNAT --to-destination "$ip:$PORTAL_PORT" 2>/dev/null
    done
    iptables -t nat -C PREROUTING -i "$ifc" -j $NAT_CHAIN 2>/dev/null \
      || iptables -t nat -I PREROUTING 1 -i "$ifc" -j $NAT_CHAIN 2>/dev/null
    [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" start >/dev/null 2>&1
    log "restricted access enabled: blocking [$(echo $blocked | tr ' ' ',')], port 80 → $ip:$PORTAL_PORT"
  else
    iptables -t nat -D PREROUTING -i "$ifc" -j $NAT_CHAIN 2>/dev/null
    iptables -t nat -F $NAT_CHAIN 2>/dev/null
    iptables -t nat -X $NAT_CHAIN 2>/dev/null
    [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" stop >/dev/null 2>&1
  fi

  # AH_CLIENTS 刚被插到 FORWARD 第 1 条，把 pause 重新顶到它前面
  apply_pause

  echo "$sig" > "$SIG"
  log "client policy applied: allow [${allowed:-none}] block [${blocked:-none}] (IPv4${has_v6:+IPv6})"
}

legacy_clear() {
  local ifc
  ifc=$(ap_iface)
  if [ -n "$ifc" ]; then
    while iptables -D INPUT   -i "$ifc" -j $CHAIN 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$ifc" -j $CHAIN 2>/dev/null; do :; done
  fi
  iptables -F $CHAIN 2>/dev/null
  iptables -X $CHAIN 2>/dev/null
  if has_v6; then
    if [ -n "$ifc" ]; then
      while $V6 -D INPUT   -i "$ifc" -j $CHAIN 2>/dev/null; do :; done
      while $V6 -D FORWARD -i "$ifc" -j $CHAIN 2>/dev/null; do :; done
    fi
    $V6 -F $CHAIN 2>/dev/null
    $V6 -X $CHAIN 2>/dev/null
  fi
  if [ -n "$ifc" ]; then
    iptables -t nat -D PREROUTING -i "$ifc" -j $NAT_CHAIN 2>/dev/null
  fi
  iptables -t nat -F $NAT_CHAIN 2>/dev/null
  iptables -t nat -X $NAT_CHAIN 2>/dev/null
  [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" stop >/dev/null 2>&1
  rm -f "$SIG"
}
# <<< clients legacy direct-write fallback

# ---------------- 意图路径：clients.json → netctl reconcile ----------------
netctl_supports_clients() {
  [ "${AH_CLIENTS_LEGACY:-0}" = "1" ] && return 1
  [ -f "$NETCTL" ] || return 1
  [ -f "$STATE_SCHEMA_DIR/clients.schema" ] || return 1
  grep -F 'nc_clients_protocol' "$NETCTL" >/dev/null 2>&1 || return 1
  return 0
}

norm_macs() { # 任意空白分隔列表 → 小写、合法、去重、空格分隔
  printf '%s\n' $1 | tr 'A-Z' 'a-z' | awk '
    function okmac(s) { return s ~ /^([0-9a-f][0-9a-f]:){5}[0-9a-f][0-9a-f]$/ }
    okmac($0) && !seen[$0]++ { printf "%s%s", (n++ ? " " : ""), $0 }'
}

pause_subnet() { echo "$1" | awk -F. 'NF==4 {printf "%s.%s.%s.0/24\n", $1, $2, $3}'; }

intent_read_old() { # 读旧意图里与 clear 保留暂停相关的字段
  I_OLD_IFACE=""; I_OLD_SUBNET=""
  [ -f "$CLIENTS_JSON" ] || return 0
  I_OLD_IFACE=$(state_get "$CLIENTS_JSON" iface 2>/dev/null)
  I_OLD_SUBNET=$(state_get "$CLIENTS_JSON" subnet 2>/dev/null)
  return 0
}

# 写 clients.json + reconcile；签名未变直接返回（幂等）。参数：
# want ifc allowed blocked portal portal_ip paused subnet
intent_commit() {
  local want="$1" ifc="$2" allowed="$3" blocked="$4" portal="$5" pip="$6" paused="$7" subnet="$8"
  local sig
  sig="$ifc|$want|$allowed|$blocked|$portal|$pip|$PORTAL_PORT|$paused|$subnet"
  if [ -f "$CLIENTS_JSON" ] && [ "$(cat "$SIG" 2>/dev/null)" = "$sig" ]; then
    return 0
  fi
  if ! state_write clients want="$want" iface="$ifc" allowed="$allowed" blocked="$blocked" \
       portal="$portal" portal_ip="$pip" portal_port="$PORTAL_PORT" paused="$paused" subnet="$subnet" \
       >/dev/null 2>&1; then
    log "✗ clients.json write failed (policy not applied)"
    return 1
  fi
  if ! sh "$NETCTL" reconcile >/dev/null 2>&1; then
    log "✗ netctl reconcile failed (policy not confirmed)"
    rm -f "$SIG"
    return 1
  fi
  echo "$sig" > "$SIG"

  if [ "$want" = "1" ]; then
    if [ "$portal" = "1" ]; then
      [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" start >/dev/null 2>&1
      log "restricted access enabled: blocking [$(echo $blocked | tr ' ' ',')], port 80 → $pip:$PORTAL_PORT"
    else
      [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" stop >/dev/null 2>&1
    fi
    log "client policy applied: allow [${allowed:-none}] block [${blocked:-none}] (IPv4${has_v6:+IPv6})"
  else
    # ACL/门户已撤；AH_PAUSE 仍按 paused 意图由 netctl 保留/清理
    [ -f "$PORTAL_SH" ] && sh "$PORTAL_SH" stop >/dev/null 2>&1
  fi
  return 0
}

intent_apply() {
  local ifc ip allowed="" blocked="" paused="" portal=0 pip="" subnet="" want=0
  intent_read_old
  paused=$(norm_macs "$(build_paused)")
  ifc=$(ap_iface)
  if [ -z "$ifc" ]; then
    # AP 不在：清 ACL；沿用旧意图的 iface/subnet 保留 AH_PAUSE（旧 clear 也不删暂停）
    intent_commit 0 "$I_OLD_IFACE" "" "" 0 "" "$paused" "$I_OLD_SUBNET"
    return 0
  fi

  ip=$(ap_ip)
  [ -n "$ip" ] && subnet=$(pause_subnet "$ip")
  allowed=$(norm_macs "$(build_allowed)")
  if policy_active; then
    want=1
    blocked=$(norm_macs "$(build_blocked)")
    if [ "${CLIENT_WHITELIST:-0}" = "1" ] && [ "${CLIENT_PORTAL:-1}" = "1" ] \
       && [ -n "$blocked" ] && [ -n "$ip" ]; then
      portal=1; pip=$ip
    fi
  else
    want=0; allowed=""; blocked=""; portal=0; pip=""
  fi
  intent_commit "$want" "$ifc" "$allowed" "$blocked" "$portal" "$pip" "$paused" "$subnet"
}

intent_clear() {
  local ifc ip paused subnet=""
  intent_read_old
  paused=$(norm_macs "$(build_paused)")
  ifc=$(ap_iface)
  if [ -n "$ifc" ]; then
    ip=$(ap_ip)
    [ -n "$ip" ] && subnet=$(pause_subnet "$ip")
  fi
  [ -n "$ifc" ] || ifc="$I_OLD_IFACE"
  [ -n "$subnet" ] || subnet="$I_OLD_SUBNET"
  # 旧 clear 只撤 AH_CLIENTS/AH_PORTAL，保留 AH_PAUSE；意图里继续保留 paused + 其网段。
  intent_commit 0 "$ifc" "" "" 0 "" "$paused" "$subnet"
}

apply() {
  if netctl_supports_clients; then
    intent_apply
  else
    legacy_apply
  fi
}

clear() {
  if netctl_supports_clients; then
    intent_clear
  else
    legacy_clear
  fi
}

show_list() {
  local mac m mark
  echo "接口: $(ap_iface)"
  echo "模式: 白名单=$([ "${CLIENT_WHITELIST:-0}" = 1 ] && echo 开 || echo 关)  上限=${MAX_CLIENTS:-0}  受限页面=$([ "${CLIENT_PORTAL:-1}" = 1 ] && echo 开 || echo 关)"
  [ -f "$PORTAL_SH" ] && { printf "门户: "; sh "$PORTAL_SH" status 2>/dev/null | head -1; }
  printf "IPv6 封禁: %s\n" "$(v6_blocked && echo 生效 || echo 未生效)"
  iptables -L $CHAIN -v -n 2>/dev/null | awk '$3=="DROP" && $1+0>0 {printf "  v4 DROP: %s 包 / %s 字节\n", $1, $2}'
  if has_v6; then
    $V6 -L $CHAIN -v -n 2>/dev/null | awk '$3=="DROP" && $1+0>0 {printf "  v6 DROP: %s 包 / %s 字节\n", $1, $2}'
  fi
  echo "已连接客户端:"
  for mac in $(stations); do
    m=$(lc "$mac")
    mark="允许"
    if [ -s "$ACTIVE" ] && grep -qx "$m" "$ACTIVE"; then mark="已封禁"; fi
    if [ "${CLIENT_WHITELIST:-0}" = "1" ]; then
      inlist=0
      if [ -f "$ALLOW" ]; then
        awk -v m="$m" '{gsub(/[ \t\r]/,""); if(tolower($0)==m) f=1} END{exit !f}' "$ALLOW" && inlist=1
      fi
      [ "$inlist" = "1" ] || mark="$mark(不在白名单)"
    fi
    printf "  %-18s %s\n" "$m" "$mark"
  done
  [ -f "$ALLOW" ] && { echo "白名单文件 ($(grep -cvE '^[[:space:]]*(#|$)' "$ALLOW" 2>/dev/null) 条):"; sed 's/^/  /' "$ALLOW"; }
  [ -s "$ACTIVE" ] && { echo "当前封禁:"; sed 's/^/  /' "$ACTIVE"; }
  return 0
}

set_cfg() {  # $1=key $2=value
  local f="$CONF"
  if grep -qE "^$1=" "$f"; then
    sed -i "s|^$1=.*|$1=$2|" "$f"
  else
    printf '%s=%s\n' "$1" "$2" >> "$f"
  fi
}

case "$1" in
  apply)  apply ;;
  clear)  clear ;;
  status|list) show_list ;;
  allow)
    [ -z "$2" ] && { echo "用法: clients.sh allow <MAC>" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    touch "$ALLOW"; append_line "$ALLOW" "$(lc "$2")"
    sort -u "$ALLOW" -o "$ALLOW" 2>/dev/null || sort -u "$ALLOW" > "$ALLOW.t" && mv -f "$ALLOW.t" "$ALLOW" 2>/dev/null
    echo "已加入白名单: $(lc "$2")"; apply ;;
  deny)
    [ -z "$2" ] && { echo "用法: clients.sh deny <MAC>" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    if [ -f "$ALLOW" ]; then
      awk -v m="$(lc "$2")" '{ l=$0; gsub(/[ \t\r]/,"",l); if (tolower(l)!=m) print }' "$ALLOW" > "$ALLOW.t" && mv -f "$ALLOW.t" "$ALLOW"
    fi
    echo "已移出白名单: $(lc "$2")"; apply ;;
  pause)
    [ -z "$2" ] && { echo "用法: clients.sh pause <MAC>" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    touch "$PAUSE"; append_line "$PAUSE" "$(lc "$2")"
    sort -u "$PAUSE" -o "$PAUSE" 2>/dev/null || { sort -u "$PAUSE" > "$PAUSE.t"; mv -f "$PAUSE.t" "$PAUSE"; }
    echo "已暂停外网: $(lc "$2")"; apply ;;
  unpause)
    [ -z "$2" ] && { echo "用法: clients.sh unpause <MAC>" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    if [ -f "$PAUSE" ]; then
      awk -v m="$(lc "$2")" '{ l=$0; gsub(/[ \t\r]/,"",l); if (tolower(l)!=m) print }' "$PAUSE" > "$PAUSE.t" \
        && mv -f "$PAUSE.t" "$PAUSE"
    fi
    echo "已恢复外网: $(lc "$2")"; apply ;;
  kick)
    [ -z "$2" ] && { echo "用法: clients.sh kick <MAC> [秒]" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    case "${3:-300}" in ''|*[!0-9]*) echo "秒数要填正整数" >&2; exit 2 ;; esac
    append_line "$BLOCK" "$(lc "$2") $(( $(date +%s) + ${3:-300} ))"
    echo "已封禁 $(lc "$2") ${3:-300} 秒"; apply ;;
  unkick)
    [ -z "$2" ] && { echo "用法: clients.sh unkick <MAC>" >&2; exit 2; }
    valid_mac "$2" || { echo "MAC 格式不对（应为 aa:bb:cc:dd:ee:ff）" >&2; exit 2; }
    if [ -f "$BLOCK" ]; then
      awk -v m="$(lc "$2")" 'tolower($1) != m' "$BLOCK" > "$BLOCK.t" && mv -f "$BLOCK.t" "$BLOCK"
    fi
    echo "已解除封禁: $(lc "$2")"; apply ;;
  mode)
    case "$2" in
      on|1)  set_cfg CLIENT_WHITELIST 1; echo "白名单模式：开（未在 clients.allow 的设备将被拒绝）" ;;
      off|0) set_cfg CLIENT_WHITELIST 0; echo "白名单模式：关" ;;
      *) echo "用法: clients.sh mode on|off" >&2; exit 2 ;;
    esac
    . "$CONF" 2>/dev/null; apply ;;
  portal)
    case "$2" in
      on|1)  set_cfg CLIENT_PORTAL 1; echo "受限页面：开（未授权设备访问网页会看到提示页）" ;;
      off|0) set_cfg CLIENT_PORTAL 0; echo "受限页面：关（未授权设备完全断网）" ;;
      *) echo "用法: clients.sh portal on|off" >&2; exit 2 ;;
    esac
    . "$CONF" 2>/dev/null; apply ;;
  max)
    case "$2" in
      ''|*[!0-9]*) echo "用法: clients.sh max <N>（0=不限）" >&2; exit 2 ;;
    esac
    set_cfg MAX_CLIENTS "$2"; echo "客户端上限：$2"
    . "$CONF" 2>/dev/null; apply ;;
  *)
    echo "用法: clients.sh apply|clear|list|status|allow <MAC>|deny <MAC>|kick <MAC> [秒]|unkick <MAC>|pause <MAC>|unpause <MAC>|mode on|off|max <N>|portal on|off" >&2
    exit 2 ;;
esac
