#!/system/bin/sh
# tests/test_diy.sh —— DIY 应急 AP 防火墙协议化：diy.json 意图 → netctl → AH_DIY_FWD/AH_DIY_NAT
#   - diy.sh on/off 只写 diy.json + 调 netctl reconcile；AH_DIY_FWD/AH_DIY_NAT 由 netctl 生成
#   - 顺序契约：FORWARD [AH_PAUSE] [AH_CLIENTS] AH_DIY_FWD AHCTL_FWD；
#                nat POSTROUTING AH_DIY_NAT AHCTL_VIP_POST
#   - 保留旧语义：FWD ap↔up ACCEPT/RELATED,ESTABLISHED/RETURN；NAT -s subnet -o up MASQUERADE
#   - local_network 路由 / TERMUX_SSHD / hostapd+dnsmasq / addr/sysctl 仍在 diy.sh 直写
#   - flush 撤 netctl 接管的 DIY 链；缺 diy.json 不动外部链（test_features 覆盖）
#   - 降级：AH_DIY_LEGACY=1 / 旧 netctl（无 nc_diy_protocol）/ 缺 diy.schema → 旧版直写
#   - 旧直写残留：diy.sh off 写 want=0，由 netctl prune（即使 STATE 已丢）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_diy.$$"
rm -rf "$WORK"; mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/sys/ieee80211/phy0" "$WORK/iwstate"
trap 'rm -rf "$WORK"' EXIT INT TERM

export AH_TEST_ROOT="$ROOT"
export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export AH_LOG="$WORK/auto.log"
export STATE_SCHEMA_DIR="$ROOT/conf/schema"
export NL_RT_TABLES="$MOCK_ROOT/rt_tables"
export PATH="$WORK/bin:$ROOT/tests/mockbin:$PATH"
export NETCTL_VERIFY_EVERY=0
export NETCTL_STATE_TTL=7200 NETCTL_DNS_TTL=7200
export PHONE_ALIAS_IP=192.168.1.1
export VPN_SHARE_BLOCK_DOH=1 VPN_SHARE_BLOCK_V6=1 VPN_SHARE_USB=1
export VPN_SHARE_LAN_SELF=1 VPN_SHARE_MSS=1340
export VPN_SHARE_DNS_FALLBACK=223.5.5.5
export VPN_SHARE_DOH_IPS="1.1.1.1 8.8.8.8"
export AH_CONFIG="$WORK/config.conf"
export AH_DIY_STATE="$WORK/auto_hotspot.diy"
export AH_DIY_DIR="$WORK/diy.d"
export AH_DIY_HOSTAPD="$WORK/bin/hostapd"
export AH_DIY_DNSMASQ="$WORK/bin/dnsmasq"
export AH_DIY_SYS_IEEE80211="$WORK/sys/ieee80211"
export AH_DIY_IP_FORWARD_FILE="$WORK/ip_forward"
export AH_DIY_BOOT_SLEEP=0 AH_DIY_DHCP_SLEEP=0 AH_DIY_OFF_SLEEP=0
export AH_CLIENTS_TMP="$WORK/tmp"
export AH_CLIENTS_ALLOW="$WORK/clients.allow"
export AH_CLIENTS_PORTAL_SH="$WORK/portal_fake.sh"
export PORTAL_CALLS="$WORK/portal.calls"
export DIY_IWSTATE="$WORK/iwstate"

NETCTL="sh $ROOT/tools/netctl.sh"
STATE="sh $ROOT/tools/state.sh"
DIY="sh $ROOT/tools/diy.sh"
CLIENTS="sh $ROOT/tools/clients.sh"

# 假 iw：ap0 的 add/del/info/station dump（diy.sh 与 clients.sh 共用）
cat > "$WORK/bin/iw" <<'EOF'
#!/bin/sh
s="${DIY_IWSTATE:?}"
r="${MOCK_ROOT:?}"
mkdir -p "$s"
case "$*" in
  "phy phy0 interface add ap0 type __ap")
    : > "$s/ap0"
    if ! grep -qE '^[0-9]+: ap0:' "$r/links" 2>/dev/null; then
      printf '3: ap0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n' >> "$r/links"
    fi
    ;;
  "dev ap0 del")
    rm -f "$s/ap0" "$s/up"
    awk '!/^[0-9]+: ap0:/' "$r/links" > "$r/.links.$$" 2>/dev/null && mv -f "$r/.links.$$" "$r/links"
    awk '!/ dev ap0( |$)/' "$r/addrs" > "$r/.addrs.$$" 2>/dev/null && mv -f "$r/.addrs.$$" "$r/addrs"
    ;;
  "dev")
    [ -f "$s/ap0" ] && echo "Interface ap0"
    ;;
  "dev ap0 info")
    [ -f "$s/ap0" ] || exit 1
    echo "Interface ap0"
    echo "	type AP"
    if [ -f "$s/up" ]; then
      echo "	ssid AH-DIY"
      echo "	channel 6 (2437 MHz), width: 20 MHz"
    fi
    ;;
  "dev ap0 station dump")
    [ -f "$r/stations" ] && cat "$r/stations"
    ;;
esac
exit 0
EOF
chmod +x "$WORK/bin/iw"

# 假 hostapd：只写 pidfile + 置 AP up 标记（diy.sh 用 iw info 看到 ssid 即成功）
cat > "$WORK/bin/hostapd" <<'EOF'
#!/bin/sh
s="${DIY_IWSTATE:?}"
pidfile=""
while [ $# -gt 0 ]; do
  case "$1" in
    -P) pidfile="$2"; shift 2 ;;
    -g) shift 2 ;;
    -B) shift ;;
    *) shift ;;
  esac
done
[ -n "$pidfile" ] && echo 999999 > "$pidfile"
: > "$s/up"
exit 0
EOF
chmod +x "$WORK/bin/hostapd"

# 假 dnsmasq：只写 pidfile（pid 不存在 → diy 只记 warning，不影响成功返回）
cat > "$WORK/bin/dnsmasq" <<'EOF'
#!/bin/sh
pidfile=""
for a in "$@"; do
  case "$a" in --pid-file=*) pidfile="${a#--pid-file=}" ;; esac
done
[ -n "$pidfile" ] && echo 999998 > "$pidfile"
exit 0
EOF
chmod +x "$WORK/bin/dnsmasq"

# 假 ip 包装：仅拦截 diy 用到而 mockbin/ip 没实现的 addr replace / route del；
# 其余（link/addr show/route get/show/replace/rules）交给 tests/mockbin/ip。
cat > "$WORK/bin/ip" <<'EOF'
#!/bin/sh
R="${MOCK_ROOT:?MOCK_ROOT not set}"
echo "ip $*" >> "$R/calls.log" 2>/dev/null
case "$1 $2" in
  "addr replace")
    cidr="$3"; ifc="$5"
    awk -v d="$ifc" '!($0 ~ (" dev " d "( |$)"))' "$R/addrs" > "$R/.addrs.$$" 2>/dev/null && mv -f "$R/.addrs.$$" "$R/addrs"
    printf 'inet %s dev %s scope global\n' "$cidr" "$ifc" >> "$R/addrs"
    exit 0 ;;
  "route del")
    dest="$3"; shift 3; ifc=""; tbl="main"
    while [ $# -gt 0 ]; do
      case "$1" in
        dev) ifc="$2"; shift 2 ;;
        table) tbl="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ -f "$R/route_$tbl" ]; then
      awk -v d="$dest" -v i="$ifc" '!($1 == d && (i == "" || index($0, " dev " i) > 0))' "$R/route_$tbl" > "$R/.route.$$" && mv -f "$R/.route.$$" "$R/route_$tbl"
    fi
    exit 0 ;;
esac
exec "$AH_TEST_ROOT/tests/mockbin/ip" "$@"
EOF
chmod +x "$WORK/bin/ip"

seed_kernel() {
  rm -rf "$MOCK_ROOT" "$AH_STATE_DIR" "$AH_DIY_STATE" "$AH_DIY_DIR" "$DIY_IWSTATE" "$AH_CLIENTS_TMP"
  mkdir -p "$MOCK_ROOT/ipt4" "$MOCK_ROOT/ipt6" "$AH_STATE_DIR" "$DIY_IWSTATE" "$AH_CLIENTS_TMP" "$WORK/sys/ieee80211/phy0"
  echo 0 > "$WORK/ip_forward"
  : > "$AH_LOG"; : > "$AH_CLIENTS_ALLOW"; rm -f "$PORTAL_CALLS" "$AH_CLIENTS_TMP/ah_clients.pause"
  cat > "$MOCK_ROOT/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
7: rmnet_data1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
EOF
  cat > "$MOCK_ROOT/addrs" <<'EOF'
inet 10.151.194.187/29 dev rmnet_data1 scope global
EOF
  cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
EOF
  cat > "$MOCK_ROOT/rt_tables" <<'EOF'
97 local_network
1022 rmnet_data1
EOF
  cat > "$MOCK_ROOT/neigh" <<'EOF'
EOF
  cat > "$MOCK_ROOT/stations" <<'EOF'
Station 02:00:00:00:00:01 (on ap0)
Station 02:00:00:00:00:02 (on ap0)
EOF
  : > "$MOCK_ROOT/rules4"; : > "$MOCK_ROOT/rules6"; : > "$MOCK_ROOT/route_2001"
  : > "$MOCK_ROOT/route_local_network"; : > "$MOCK_ROOT/calls.log"
  cat > "$MOCK_ROOT/ipt4/filter" <<'EOF'
-P INPUT ACCEPT
-P FORWARD ACCEPT
-P OUTPUT ACCEPT
-N AH_PAUSE
-A FORWARD -i wlan2 -j AH_PAUSE
-A FORWARD -j oem_fwd
-A FORWARD -j tetherctrl_FORWARD
-N TERMUX_SSHD
-A TERMUX_SSHD -s 192.168.1.0/24 -p tcp --dport 8022 -j ACCEPT
-N tetherctrl_FORWARD
-A tetherctrl_FORWARD -j DROP
EOF
  cat > "$MOCK_ROOT/ipt4/nat" <<'EOF'
-P PREROUTING ACCEPT
-P POSTROUTING ACCEPT
-A POSTROUTING -o rmnet_data1 -j MASQUERADE
-N tetherctrl_nat_POSTROUTING
-A tetherctrl_nat_POSTROUTING -o rmnet_data1 -j MASQUERADE
EOF
  cat > "$MOCK_ROOT/ipt4/mangle" <<'EOF'
-P FORWARD ACCEPT
EOF
  cat > "$MOCK_ROOT/ipt6/filter" <<'EOF'
-P FORWARD ACCEPT
EOF
}

write_config() { # whitelist
  cat > "$AH_CONFIG" <<EOF
PHONE_ALIAS_IP=192.168.1.1
HOTSPOT_SSID=AH-DIY
HOTSPOT_PASSWORD=
CLIENT_WHITELIST=${1:-0}
CLIENT_PORTAL=0
MAX_CLIENTS=0
PORTAL_PORT=8088
EOF
}

write_clients_state() { # want allowed blocked paused subnet
  $STATE write clients want="$1" iface=ap0 allowed="$2" blocked="$3" portal=0 \
    portal_ip= portal_port=8088 paused="$4" subnet="$5" >/dev/null
}

intent_get() { $STATE get "$AH_STATE_DIR/diy.json" "$1" 2>/dev/null; }
clients_get() { $STATE get "$AH_STATE_DIR/clients.json" "$1" 2>/dev/null; }
line_no() { grep -nE -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }
count() { grep -c -- "$1" "$2" 2>/dev/null | tr -d ' \r'; }
nlines() { awk 'END { print NR + 0 }' "$1" 2>/dev/null; }
check_audit() {
  if $NETCTL audit > "$WORK/audit.out" 2>&1; then
    t_ok "$1"
  else
    t_bad "$1"
    sed -n '1,30p' "$WORK/audit.out"
  fi
}
check_order() { # file label first-re second-re
  local p1 p2
  p1=$(line_no "$1" "$3"); p2=$(line_no "$1" "$4")
  if [ -n "$p1" ] && [ -n "$p2" ] && [ "$p1" -lt "$p2" ]; then
    t_ok "$2（$p1 < $p2）"
  else
    t_bad "$2（$p1 !< $p2）"
  fi
}

FILF="$MOCK_ROOT/ipt4/filter"
NATF="$MOCK_ROOT/ipt4/nat"
FIL6="$MOCK_ROOT/ipt6/filter"

# ============================================================ 1. diy.sh on（无 clients.json）
echo "== 1. diy.sh on：diy.json 意图 → netctl 生成 AH_DIY_FWD/AH_DIY_NAT =="
seed_kernel; write_config 0
$DIY on > "$WORK/on.out" 2>&1
t_zero $? "diy.sh on 成功"

t_eq "$(intent_get want)" "1" "intent want=1"
t_eq "$(intent_get iface)" "ap0" "intent iface=ap0"
t_eq "$(intent_get ip)" "192.168.1.1" "intent ip=192.168.1.1"
t_eq "$(intent_get prefix)" "24" "intent prefix=24"
t_eq "$(intent_get subnet)" "192.168.1.0/24" "intent subnet=192.168.1.0/24"
t_eq "$(intent_get upstream)" "rmnet_data1" "intent upstream=rmnet_data1"
$STATE valid diy >/dev/null 2>&1; t_zero $? "diy.json 通过 conf/schema/diy.schema"
t_file "$AH_DIY_STATE" "DIY STATE 文件存在"

st=$($DIY status 2>&1)
t_contains "mode     : DIY" "$st" "status 显示 DIY 模式"
t_contains "upstream : rmnet_data1" "$st" "status 显示上游接口"
t_contains "forward  : 3 rules, 1 nat" "$st" "status 读到 netctl 生成的 3+1 条规则"

P=$($NETCTL plan)
t_contains "CHAIN|4|filter|AH_DIY_FWD|-i ap0 -o rmnet_data1 -j ACCEPT" "$P" "plan：ap→up ACCEPT"
t_contains "CHAIN|4|filter|AH_DIY_FWD|-i rmnet_data1 -o ap0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" "$P" "plan：回程 RELATED,ESTABLISHED ACCEPT（-S 规范序）"
t_contains "CHAIN|4|filter|AH_DIY_FWD|-j RETURN" "$P" "plan：链尾 RETURN"
t_contains "CHAIN|4|nat|AH_DIY_NAT|-s 192.168.1.0/24 -o rmnet_data1 -j MASQUERADE" "$P" "plan：MASQUERADE 保持旧语义"
t_eq "$(printf '%s\n' "$P" | grep -c '^CHAIN|4|filter|AH_DIY_FWD|')" "3" "plan：AH_DIY_FWD 共 3 条"
t_eq "$(printf '%s\n' "$P" | grep -c '^CHAIN|4|nat|AH_DIY_NAT|')" "1" "plan：AH_DIY_NAT 共 1 条"

t_contains "-N AH_DIY_FWD" "$(cat "$FILF")" "filter 创建 AH_DIY_FWD"
t_eq "$(count '^-A AH_DIY_FWD ' "$FILF")" "3" "filter AH_DIY_FWD 3 条规则"
t_eq "$(count '^-A FORWARD -j AH_DIY_FWD$' "$FILF")" "1" "filter FORWARD → AH_DIY_FWD 钩子一条"
t_contains "-N AH_DIY_NAT" "$(cat "$NATF")" "nat 创建 AH_DIY_NAT"
t_eq "$(count '^-A AH_DIY_NAT ' "$NATF")" "1" "nat AH_DIY_NAT 1 条规则"
t_eq "$(count '^-A POSTROUTING -j AH_DIY_NAT$' "$NATF")" "1" "nat POSTROUTING → AH_DIY_NAT 钩子一条"
check_order "$FILF" "FORWARD：外部 AH_PAUSE → AH_DIY_FWD" '^-A FORWARD -i wlan2 -j AH_PAUSE$' '^-A FORWARD -j AH_DIY_FWD$'
check_order "$FILF" "FORWARD：AH_DIY_FWD → AHCTL_FWD" '^-A FORWARD -j AH_DIY_FWD$' '^-A FORWARD -j AHCTL_FWD$'
check_order "$NATF" "POSTROUTING：AH_DIY_NAT → AHCTL_VIP_POST" '^-A POSTROUTING -j AH_DIY_NAT$' '^-A POSTROUTING -j AHCTL_VIP_POST$'
t_contains "-N AH_PAUSE" "$(cat "$FILF")" "外部 AH_PAUSE 链未被 netctl 删除"
t_contains "-A FORWARD -i wlan2 -j AH_PAUSE" "$(cat "$FILF")" "外部 AH_PAUSE 钩子未被 netctl 删除"

t_contains "-A TERMUX_SSHD -s 192.168.1.0/24 -p tcp --dport 8022 -j ACCEPT" "$(cat "$FILF")" "TERMUX_SSHD 白名单仍由 diy.sh 直写"
t_eq "$(count '^-A TERMUX_SSHD ' "$FILF")" "1" "TERMUX_SSHD 旧条目去重后只有一条"
t_eq "$(nlines "$MOCK_ROOT/route_local_network")" "1" "local_network 路由仍由 diy.sh 直写"
t_contains "192.168.1.0/24 dev ap0" "$(cat "$MOCK_ROOT/route_local_network")" "local_network 网段正确"
t_contains "inet 192.168.1.1/24 dev ap0" "$(cat "$MOCK_ROOT/addrs")" "ip addr 已配置在 ap0"
t_contains "ap0" "$(cat "$MOCK_ROOT/links")" "ap0 接口存在"
t_eq "$(cat "$WORK/ip_forward")" "1" "ip_forward sysctl 置 1（仍由 diy.sh 直写）"
check_audit "diy on 后 audit in sync"

# ============================================================ 2. 幂等
echo "== 2. diy on / reconcile 幂等 =="
r1=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
l1=$(count '\[diy\]' "$AH_LOG")
$DIY on > "$WORK/on2.out" 2>&1
t_zero $? "重复 diy.sh on 成功（already running）"
r2=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
l2=$(count '\[diy\]' "$AH_LOG")
t_eq "$r2" "$r1" "重复 on 不重写 iptables（restore 次数不变）"
t_eq "$l2" "$l1" "重复 on 不追加 [diy] 日志"
$NETCTL reconcile >/dev/null 2>&1
r3=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
t_eq "$r3" "$r1" "意图不变时普通 reconcile 不重写表"
check_audit "幂等后 audit in sync"

# ============================================================ 3. 与 clients 协议共存
echo "== 3. 与 clients 协议共存：AH_PAUSE → AH_CLIENTS → AH_DIY_FWD → AHCTL_FWD =="
write_config 1
printf '02:00:00:00:00:01\n' > "$AH_CLIENTS_ALLOW"
printf '02:00:00:00:00:02\n' > "$AH_CLIENTS_TMP/ah_clients.pause"
$CLIENTS apply > "$WORK/clients_apply.out" 2>&1
t_zero $? "clients.sh apply 成功（与 diy 并存）"
t_eq "$(clients_get want)" "1" "clients intent want=1"
t_eq "$(clients_get iface)" "ap0" "clients intent iface=ap0（找到 diy 的 ap0）"
t_eq "$(clients_get allowed)" "02:00:00:00:00:01" "clients allowed"
t_eq "$(clients_get paused)" "02:00:00:00:00:02" "clients paused"
check_order "$FILF" "FORWARD：[AH_PAUSE] → [AH_CLIENTS]" '^-A FORWARD -i ap0 -j AH_PAUSE$' '^-A FORWARD -i ap0 -j AH_CLIENTS$'
check_order "$FILF" "FORWARD：[AH_CLIENTS] → AH_DIY_FWD" '^-A FORWARD -i ap0 -j AH_CLIENTS$' '^-A FORWARD -j AH_DIY_FWD$'
check_order "$FILF" "FORWARD：AH_DIY_FWD → AHCTL_FWD" '^-A FORWARD -j AH_DIY_FWD$' '^-A FORWARD -j AHCTL_FWD$'
t_contains "-A AH_PAUSE ! -d 192.168.1.0/24 -m mac --mac-source 02:00:00:00:00:02 -j DROP" "$(cat "$FILF")" "AH_PAUSE 仍只断外网（保留 LAN）"
t_eq "$(count '^-A AH_DIY_FWD ' "$FILF")" "3" "共存时 AH_DIY_FWD 规则仍为 3 条"
t_eq "$(count '^-A AH_DIY_NAT ' "$NATF")" "1" "共存时 AH_DIY_NAT 规则仍为 1 条"
check_order "$NATF" "POSTROUTING：AH_DIY_NAT → AHCTL_VIP_POST" '^-A POSTROUTING -j AH_DIY_NAT$' '^-A POSTROUTING -j AHCTL_VIP_POST$'
check_audit "clients + diy 共存 audit in sync"

# ============================================================ 4. flush：diy.json 存在时一并撤
echo "== 4. netctl flush：diy.json 存在时撤 AH_DIY_* 与客户端链（意图保留） =="
$NETCTL flush >/dev/null 2>&1
t_zero $? "netctl flush 成功"
t_eq "$(count 'AH_DIY' "$FILF")" "0" "flush 后 filter 无 AH_DIY"
t_eq "$(count 'AH_DIY' "$NATF")" "0" "flush 后 nat 无 AH_DIY"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "flush 后 filter 无 AH_CLIENTS"
t_eq "$(count 'AH_PAUSE' "$FILF")" "0" "flush 后 filter 无 AH_PAUSE"
t_eq "$(count 'AHCTL_' "$FILF")" "0" "flush 后 filter 无 AHCTL"
t_eq "$(intent_get want)" "1" "flush 不改 diy.json 意图"
$NETCTL reconcile --force >/dev/null 2>&1
t_contains "-A AH_DIY_FWD -i ap0 -o rmnet_data1 -j ACCEPT" "$(cat "$FILF")" "flush 后按意图重建 AH_DIY_FWD"
t_eq "$(count '^-A AH_CLIENTS ' "$FILF")" "2" "flush 后按意图重建 AH_CLIENTS（allow + drop）"
check_order "$FILF" "重建后：[AH_CLIENTS] → AH_DIY_FWD" '^-A FORWARD -i ap0 -j AH_CLIENTS$' '^-A FORWARD -j AH_DIY_FWD$'
check_audit "flush 后 reconcile 恢复 audit in sync"

# ============================================================ 5. diy off：撤 DIY 链，保留 clients
echo "== 5. diy.sh off：撤 AH_DIY_*；clients 链保留并恢复 AHCTL_FWD 前序 =="
$DIY off > "$WORK/off.out" 2>&1
t_zero $? "diy.sh off 成功"
t_eq "$(intent_get want)" "0" "off → intent want=0"
t_eq "$(intent_get ip)" "192.168.1.1" "off 保留旧 ip（清理元数据）"
t_eq "$(intent_get prefix)" "24" "off 保留旧 prefix"
t_eq "$(intent_get subnet)" "192.168.1.0/24" "off 保留旧 subnet"
t_eq "$(intent_get upstream)" "rmnet_data1" "off 保留旧 upstream"
t_eq "$(count 'AH_DIY_FWD' "$FILF")" "0" "off 后 filter 无 AH_DIY_FWD"
t_eq "$(count 'AH_DIY_NAT' "$NATF")" "0" "off 后 nat 无 AH_DIY_NAT"
t_contains "-A FORWARD -i ap0 -j AH_CLIENTS" "$(cat "$FILF")" "off 后 AH_CLIENTS 钩子仍在"
t_contains "-A FORWARD -i ap0 -j AH_PAUSE" "$(cat "$FILF")" "off 后 AH_PAUSE 钩子仍在"
check_order "$FILF" "off 后：[AH_PAUSE] → [AH_CLIENTS]" '^-A FORWARD -i ap0 -j AH_PAUSE$' '^-A FORWARD -i ap0 -j AH_CLIENTS$'
check_order "$FILF" "off 后：[AH_CLIENTS] → AHCTL_FWD" '^-A FORWARD -i ap0 -j AH_CLIENTS$' '^-A FORWARD -j AHCTL_FWD$'
t_eq "$(count '^-A TERMUX_SSHD ' "$FILF")" "0" "off 撤掉 TERMUX_SSHD 放行"
t_eq "$(nlines "$MOCK_ROOT/route_local_network")" "0" "off 删除 local_network 路由"
t_eq "$(count 'ap0' "$MOCK_ROOT/links")" "0" "off 删除 ap0 接口"
if [ -e "$AH_DIY_STATE" ]; then t_bad "off 应移除 DIY STATE"; else t_ok "off 移除 DIY STATE"; fi
check_audit "diy off 后 audit in sync"

# 清掉 clients 意图/链，给下一节一个干净起点
rm -f "$AH_CLIENTS_TMP/ah_clients.pause"
$CLIENTS clear >/dev/null 2>&1
t_zero $? "clients.sh clear 成功"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "clients clear 后无 AH_CLIENTS"
t_eq "$(count 'AH_PAUSE' "$FILF")" "0" "clients clear 后无 AH_PAUSE"
check_audit "clients clear 后 audit in sync"

# ============================================================ 6. --force + 已存在 clients 意图 + off 幂等
echo "== 6. diy.sh on --force：10.42.0.1/24；clients 意图先于 on；off 幂等 =="
write_clients_state 1 "02:00:00:00:00:01" "02:00:00:00:00:02" "02:00:00:00:00:02" "192.168.1.0/24"
$DIY on --force > "$WORK/on_force.out" 2>&1
t_zero $? "diy.sh on --force 成功"
t_eq "$(intent_get ip)" "10.42.0.1" "force → intent ip=10.42.0.1"
t_eq "$(intent_get prefix)" "24" "force → intent prefix=24"
t_eq "$(intent_get subnet)" "10.42.0.0/24" "force → intent subnet=10.42.0.0/24"
check_order "$FILF" "on 前已有 clients 意图：[AH_PAUSE] → [AH_CLIENTS]" '^-A FORWARD -i ap0 -j AH_PAUSE$' '^-A FORWARD -i ap0 -j AH_CLIENTS$'
check_order "$FILF" "on 前已有 clients 意图：[AH_CLIENTS] → AH_DIY_FWD" '^-A FORWARD -i ap0 -j AH_CLIENTS$' '^-A FORWARD -j AH_DIY_FWD$'
check_order "$FILF" "on 前已有 clients 意图：AH_DIY_FWD → AHCTL_FWD" '^-A FORWARD -j AH_DIY_FWD$' '^-A FORWARD -j AHCTL_FWD$'
t_contains "-A AH_DIY_NAT -s 10.42.0.0/24 -o rmnet_data1 -j MASQUERADE" "$(cat "$NATF")" "force → NAT 用 10.42.0.0/24"
t_contains "-A TERMUX_SSHD -s 10.42.0.0/24 -p tcp --dport 8022 -j ACCEPT" "$(cat "$FILF")" "force → TERMUX_SSHD 放行 10.42.0.0/24"
check_audit "force + clients audit in sync"

$DIY off >/dev/null 2>&1
t_zero $? "force 模式 diy.sh off 成功"
t_eq "$(count 'AH_DIY' "$FILF")" "0" "force off 后 filter 无 AH_DIY"
t_eq "$(count 'AH_DIY' "$NATF")" "0" "force off 后 nat 无 AH_DIY"
t_eq "$(intent_get want)" "0" "force off → want=0"
check_audit "force off 后 audit in sync"
$DIY off >/dev/null 2>&1
t_zero $? "第二次 diy.sh off 幂等成功"
t_eq "$(intent_get want)" "0" "重复 off 后 want=0"
check_audit "重复 off 后 audit in sync"

# ============================================================ 7. 旧直写残留 / stale 审计
echo "== 7. 旧直写残留：want=0 + AH_DIY_* 仍在 → audit 报 stale；diy.sh off 清掉 =="
seed_kernel; write_config 0
$STATE write diy want=0 iface=ap0 ip=192.168.1.1 prefix=24 subnet=192.168.1.0/24 upstream=rmnet_data1 >/dev/null
cat >> "$FILF" <<'EOF'
-N AH_DIY_FWD
-A AH_DIY_FWD -i ap0 -o rmnet_data1 -j ACCEPT
-A AH_DIY_FWD -j RETURN
-A FORWARD -j AH_DIY_FWD
EOF
cat >> "$NATF" <<'EOF'
-N AH_DIY_NAT
-A AH_DIY_NAT -s 192.168.1.0/24 -o rmnet_data1 -j MASQUERADE
-A POSTROUTING -j AH_DIY_NAT
EOF
if $NETCTL audit > "$WORK/audit_stale.out" 2>&1; then
  t_bad "want=0 且旧链仍在时 audit 应报漂移"
else
  t_ok "want=0 且旧链仍在时 audit 报漂移"
fi
t_contains "DRIFT diy stale" "$(cat "$WORK/audit_stale.out")" "audit 输出 DRIFT diy stale"
$DIY off >/dev/null 2>&1
t_zero $? "半启动残留下 diy.sh off 成功"
t_eq "$(count 'AH_DIY' "$FILF")" "0" "off 后旧 AH_DIY_FWD 钩子/链已清"
t_eq "$(count 'AH_DIY' "$NATF")" "0" "off 后旧 AH_DIY_NAT 钩子/链已清"
t_eq "$(intent_get want)" "0" "off 保持 want=0"
check_audit "旧直写残留清理后 audit in sync"

# ============================================================ 8. 降级：AH_DIY_LEGACY=1
echo "== 8. 降级：AH_DIY_LEGACY=1 走旧版直写（不写 diy.json、不调 netctl） =="
seed_kernel; write_config 0
r1=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
AH_DIY_LEGACY=1 $DIY on > "$WORK/legacy_on.out" 2>&1
t_zero $? "legacy on 成功"
r2=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
t_eq "$r2" "$r1" "legacy on 不经过 netctl（无 iptables-restore）"
if [ -e "$AH_STATE_DIR/diy.json" ]; then t_bad "legacy on 不应写 diy.json"; else t_ok "legacy on 不写 diy.json"; fi
t_contains "-A AH_DIY_FWD -i ap0 -o rmnet_data1 -j ACCEPT" "$(cat "$FILF")" "legacy：直写 ap→up ACCEPT"
t_contains "-A AH_DIY_FWD -i rmnet_data1 -o ap0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT" "$(cat "$FILF")" "legacy：直写旧版回程规则形状"
t_contains "-A AH_DIY_FWD -j RETURN" "$(cat "$FILF")" "legacy：直写 RETURN"
t_contains "-A AH_DIY_NAT -s 192.168.1.0/24 -o rmnet_data1 -j MASQUERADE" "$(cat "$NATF")" "legacy：直写 MASQUERADE"
check_order "$FILF" "legacy：AH_DIY_FWD 插在 FORWARD 第 1 条（在 AH_PAUSE 前）" '^-A FORWARD -j AH_DIY_FWD$' '^-A FORWARD -i wlan2 -j AH_PAUSE$'
check_order "$NATF" "legacy：AH_DIY_NAT 插在 POSTROUTING 第 1 条" '^-A POSTROUTING -j AH_DIY_NAT$' '^-A POSTROUTING -o rmnet_data1 -j MASQUERADE$'
t_contains "-A TERMUX_SSHD -s 192.168.1.0/24 -p tcp --dport 8022 -j ACCEPT" "$(cat "$FILF")" "legacy：TERMUX_SSHD 仍直写"
AH_DIY_LEGACY=1 $DIY off >/dev/null 2>&1
t_zero $? "legacy off 成功"
t_eq "$(count 'AH_DIY' "$FILF")" "0" "legacy off 后 filter 无 AH_DIY"
t_eq "$(count 'AH_DIY' "$NATF")" "0" "legacy off 后 nat 无 AH_DIY"
if [ -e "$AH_STATE_DIR/diy.json" ]; then t_bad "legacy off 不应写 diy.json"; else t_ok "legacy off 不写 diy.json"; fi

# ============================================================ 9. 降级：旧 netctl / 缺 schema
echo "== 9. 降级：旧 netctl（无 nc_diy_protocol）/ 缺 diy.schema → 旧版直写 =="
seed_kernel; write_config 0
cat > "$WORK/oldnetctl.sh" <<'EOF'
#!/bin/sh
# 旧版 netctl 占位：不支持 diy 意图（无协议标记）
exit 0
EOF
AH_DIY_NETCTL="$WORK/oldnetctl.sh" $DIY on >/dev/null 2>&1
t_zero $? "旧 netctl 下 diy on 成功（legacy）"
if [ -e "$AH_STATE_DIR/diy.json" ]; then t_bad "旧 netctl：不应写 diy.json"; else t_ok "旧 netctl：不写 diy.json"; fi
t_contains "-A AH_DIY_FWD -i ap0 -o rmnet_data1 -j ACCEPT" "$(cat "$FILF")" "旧 netctl：直写 AH_DIY_FWD"
AH_DIY_NETCTL="$WORK/oldnetctl.sh" $DIY off >/dev/null 2>&1
t_eq "$(count 'AH_DIY' "$FILF")" "0" "旧 netctl：off 后无 AH_DIY_FWD"

seed_kernel; write_config 0
rm -rf "$WORK/noschema"; mkdir -p "$WORK/noschema"
STATE_SCHEMA_DIR="$WORK/noschema" $DIY on >/dev/null 2>&1
t_zero $? "缺 diy.schema 下 diy on 成功（legacy）"
if [ -e "$AH_STATE_DIR/diy.json" ]; then t_bad "缺 schema：不应写 diy.json"; else t_ok "缺 schema：不写 diy.json"; fi
t_contains "-A AH_DIY_NAT -s 192.168.1.0/24 -o rmnet_data1 -j MASQUERADE" "$(cat "$NATF")" "缺 schema：直写 AH_DIY_NAT"
STATE_SCHEMA_DIR="$WORK/noschema" $DIY off >/dev/null 2>&1
t_eq "$(count 'AH_DIY' "$NATF")" "0" "缺 schema：off 后无 AH_DIY_NAT"

# ============================================================ 10. 意图字段防御
echo "== 10. 意图防御：非法 upstream / ip / subnet 不注入规则 =="
seed_kernel; write_config 0
$STATE write diy want=1 iface=ap0 ip=192.168.1.1 prefix=24 subnet=192.168.1.0/24 upstream='bad;name' >/dev/null
P=$($NETCTL plan)
t_not_contains "bad;name" "$P" "非法 upstream 被丢弃（不注入规则）"
t_contains "CHAIN|4|filter|AH_DIY_FWD|-j RETURN" "$P" "upstream 非法时仍生成 RETURN（旧空 upstream 语义）"
t_not_contains "CHAIN|4|nat|AH_DIY_NAT|" "$P" "upstream 非法时不生成 MASQUERADE"
$STATE write diy want=1 iface=ap0 ip=999.1.1.1 prefix=24 subnet=192.168.1.0/24 upstream=rmnet_data1 >/dev/null
P=$($NETCTL plan)
t_not_contains "AH_DIY" "$P" "非法 ip 不激活 builder"
$STATE write diy want=1 iface=ap0 ip=192.168.1.1 prefix=33 subnet=192.168.1.0/24 upstream=rmnet_data1 >/dev/null
P=$($NETCTL plan)
t_not_contains "AH_DIY" "$P" "非法 prefix 不激活 builder"
$STATE write diy want=1 iface=ap0 ip=192.168.1.1 prefix=24 subnet=not-a-cidr upstream=rmnet_data1 >/dev/null
P=$($NETCTL plan)
t_not_contains "AH_DIY" "$P" "非法 subnet 不激活 builder"

t_summary
