#!/system/bin/sh
# tests/test_clients.sh —— 客户端管控协议化：clients.json 意图 → netctl → AH_CLIENTS/AH_PAUSE/AH_PORTAL
#   - clients.sh apply/clear 只写意图 + 调 netctl reconcile（不直接写 iptables）
#   - 顺序契约：FORWARD AH_PAUSE → AH_CLIENTS → AHCTL_FWD；PREROUTING AH_PORTAL → VIP_PRE → DNS → PFWD
#   - clear 保留 AH_PAUSE；白名单关/无封禁时停用 ACL/门户；pause 可独立生效
#   - ip6tables AH_CLIENTS 镜像；kick/unkick；flush 撤掉 netctl 接管的客户端链
#   - 降级：AH_CLIENTS_LEGACY=1 走旧版直写（不写 clients.json、不调 netctl）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_clients.$$"
rm -rf "$WORK"; mkdir -p "$WORK/bin" "$WORK/tmp"
trap 'rm -rf "$WORK"' EXIT INT TERM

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
export AH_CLIENTS_TMP="$WORK/tmp"
export AH_CLIENTS_ALLOW="$WORK/clients.allow"
export AH_CLIENTS_PORTAL_SH="$WORK/portal_fake.sh"
export PORTAL_CALLS="$WORK/portal.calls"

NETCTL="sh $ROOT/tools/netctl.sh"
STATE="sh $ROOT/tools/state.sh"
CLIENTS="sh $ROOT/tools/clients.sh"

# 假 iw：只提供 stations 列表（clients.sh 的 stations() 只用 iw dev <if> station dump）
cat > "$WORK/bin/iw" <<'EOF'
#!/bin/sh
[ -f "$MOCK_ROOT/stations" ] && cat "$MOCK_ROOT/stations"
exit 0
EOF
chmod +x "$WORK/bin/iw"   # Linux CI/dash 不会像 MSYS 那样替非可执行脚本走 shebang

# 假 portal.sh：记录 start/stop/status 调用，不真的起 nc
cat > "$AH_CLIENTS_PORTAL_SH" <<'EOF'
#!/bin/sh
echo "$1" >> "$PORTAL_CALLS"
case "$1" in status) echo "状态: fake-portal" ;; esac
exit 0
EOF

seed_kernel() {
  rm -rf "$MOCK_ROOT"; mkdir -p "$MOCK_ROOT/ipt4" "$MOCK_ROOT/ipt6" "$AH_STATE_DIR"
  cat > "$MOCK_ROOT/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
5: tun0: <POINTOPOINT,MULTICAST,NOARP,UP,LOWER_UP> mtu 1500
6: sb0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1340
7: rmnet_data1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
EOF
  cat > "$MOCK_ROOT/addrs" <<'EOF'
inet 10.133.16.138/24 dev wlan2 scope global
inet 192.168.1.1/24 dev wlan2 scope global secondary
inet 10.151.194.187/29 dev rmnet_data1 scope global
inet 198.19.255.253/30 dev tun0 scope global
inet 172.19.0.1/30 dev sb0 scope global
EOF
  cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
10.133.16.0/24 dev wlan2 proto kernel scope link src 10.133.16.138
192.168.1.0/24 dev wlan2 proto kernel scope link src 192.168.1.1
0.0.0.0/1 dev tun0 table tun0 proto static
128.0.0.0/1 dev tun0 table tun0 proto static
default dev tun0 table tun0 proto static
EOF
  cat > "$MOCK_ROOT/rt_tables" <<'EOF'
97 local_network
1022 rmnet_data1
1052 tun0
EOF
  cat > "$MOCK_ROOT/neigh" <<'EOF'
10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE
EOF
  cat > "$MOCK_ROOT/stations" <<'EOF'
Station 02:00:00:00:00:01 (on wlan2)
Station 02:00:00:00:00:02 (on wlan2)
EOF
  : > "$MOCK_ROOT/rules4"; : > "$MOCK_ROOT/rules6"; : > "$MOCK_ROOT/route_2001"; : > "$MOCK_ROOT/calls.log"
  cat > "$MOCK_ROOT/ipt4/filter" <<'EOF'
-P INPUT ACCEPT
-P FORWARD ACCEPT
-P OUTPUT ACCEPT
-N AH_PAUSE
-A FORWARD -i wlan2 -j AH_PAUSE
-A FORWARD -j oem_fwd
-A FORWARD -j tetherctrl_FORWARD
-N tetherctrl_FORWARD
-A tetherctrl_FORWARD -j DROP
EOF
  cat > "$MOCK_ROOT/ipt4/nat" <<'EOF'
-P PREROUTING ACCEPT
-P POSTROUTING ACCEPT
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

write_base_states() {
  local now; now=$(date +%s)
  $STATE write net vpn=up vpn_code=204 vpn_fails=0 vpn_why="generate_204=204" health_ts="$now" \
    dns_probe=ok dns_fails=0 dns_hint=0 dns_answer=1.1.1.1 dns_up=1 fail_open=0 dns_failover=0 \
    fallback_dns=223.5.5.5 fallback_alive=1 path_ok=1 path_why=ok client_path=relay client_src=10.133.16.207 \
    path_fails=0 vip_ok=1 vip_target=10.133.16.207 vip_checked="$now" probe_ts="$now" >/dev/null
  $STATE write vpn want=1 state=on tun=tun0 table=tun0 tblid=1052 dns=198.19.255.254 \
    ifaces=wlan2 lans="10.133.16.0/24 192.168.1.0/24" cfgfp=x mode=proxy reason= >/dev/null
  $STATE write tun want=1 ready=1 phase=up sb_ok=1 sb_uid=0 sb_pid=999 ifaces=wlan2 paused= >/dev/null
  $STATE write dns proxy_alive=1 addr=192.168.1.1 port=5353 upstream=198.19.255.254 iface=wlan2 split_count=180 state=on >/dev/null
}

write_config() { # whitelist portal max
  cat > "$AH_CONFIG" <<EOF
CLIENT_WHITELIST=$1
CLIENT_PORTAL=$2
MAX_CLIENTS=$3
PHONE_ALIAS_IP=192.168.1.1
PORTAL_PORT=8088
EOF
}

line_no() { grep -nE -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }
count() { grep -c -- "$1" "$2" 2>/dev/null | tr -d ' \r'; }
intent_get() { $STATE get "$AH_STATE_DIR/clients.json" "$1"; }
check_audit() {
  if $NETCTL audit > "$WORK/audit.out" 2>&1; then
    t_ok "$1"
  else
    t_bad "$1"
    sed -n '1,25p' "$WORK/audit.out"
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

# ============================================================ 1. 全量意图 apply
echo "== 1. clients.sh apply：白名单 + 受限页面 + 暂停 → clients.json → netctl =="
seed_kernel; write_base_states
write_config 1 1 0
printf '02:00:00:00:00:01\n' > "$AH_CLIENTS_ALLOW"
printf '02:00:00:00:00:02\n' > "$AH_CLIENTS_TMP/ah_clients.pause"
$CLIENTS apply > "$WORK/apply.out" 2>&1
t_zero $? "clients.sh apply 成功"

t_eq "$(intent_get want)" "1" "intent want=1"
t_eq "$(intent_get iface)" "wlan2" "intent iface=wlan2"
t_eq "$(intent_get allowed)" "02:00:00:00:00:01" "intent allowed=白名单已连接设备"
t_eq "$(intent_get blocked)" "02:00:00:00:00:02" "intent blocked=未授权已连接设备"
t_eq "$(intent_get paused)" "02:00:00:00:00:02" "intent paused=暂停列表"
t_eq "$(intent_get portal)" "1" "intent portal=1"
t_eq "$(intent_get portal_ip)" "192.168.1.1" "intent portal_ip=AP 别名"
t_eq "$(intent_get portal_port)" "8088" "intent portal_port"
t_eq "$(intent_get subnet)" "192.168.1.0/24" "intent subnet"
$STATE valid clients >/dev/null 2>&1; t_zero $? "clients.json 通过 conf/schema/clients.schema"
t_file "$AH_CLIENTS_TMP/ah_clients.sig" "intent 模式写签名文件（幂等用）"

FILF="$MOCK_ROOT/ipt4/filter"; NATF="$MOCK_ROOT/ipt4/nat"; FIL6="$MOCK_ROOT/ipt6/filter"
t_contains "-A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:01 -j RETURN" "$(cat "$FILF")" "AH_CLIENTS 白名单放行（v4）"
t_contains "-A AH_CLIENTS -p udp -m mac --mac-source 02:00:00:00:00:02 -m udp --dport 67 -j RETURN" "$(cat "$FILF")" "门户放行 DHCP/67"
t_contains "-A AH_CLIENTS -p udp -m mac --mac-source 02:00:00:00:00:02 -m udp --dport 53 -j RETURN" "$(cat "$FILF")" "门户放行 DNS udp/53"
t_contains "-A AH_CLIENTS -p tcp -m mac --mac-source 02:00:00:00:00:02 -m tcp --dport 53 -j RETURN" "$(cat "$FILF")" "门户放行 DNS tcp/53"
t_contains "-A AH_CLIENTS -p tcp -m mac --mac-source 02:00:00:00:00:02 -m tcp --dport 8088 -j RETURN" "$(cat "$FILF")" "门户放行提示页端口 8088"
t_eq "$(count '^-A AH_CLIENTS -j DROP$' "$FILF")" "1" "AH_CLIENTS 链尾 DROP（仅一条）"
t_contains "-A AH_PAUSE ! -d 192.168.1.0/24 -m mac --mac-source 02:00:00:00:00:02 -j DROP" "$(cat "$FILF")" "AH_PAUSE 仅断外网（保留 192.168.1.0/24）"
t_contains "-A AH_PORTAL -p tcp -m mac --mac-source 02:00:00:00:00:02 -m tcp --dport 80 -j DNAT --to-destination 192.168.1.1:8088" "$(cat "$NATF")" "AH_PORTAL 80 → 提示页 DNAT"
check_order "$FILF" "FORWARD 头部顺序：AH_PAUSE → AH_CLIENTS" '^-A FORWARD -i wlan2 -j AH_PAUSE$' '^-A FORWARD -i wlan2 -j AH_CLIENTS$'
check_order "$FILF" "FORWARD 头部顺序：AH_CLIENTS → AHCTL_FWD" '^-A FORWARD -i wlan2 -j AH_CLIENTS$' '^-A FORWARD -j AHCTL_FWD$'
t_eq "$(count '^-A INPUT -i wlan2 -j AH_CLIENTS$' "$FILF")" "1" "INPUT 钩子 AH_CLIENTS"
t_eq "$(count '^-A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:01 -j RETURN$' "$FILF")" "1" "AH_CLIENTS 放行规则只有一条"
t_contains "-A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:01 -j RETURN" "$(cat "$FIL6")" "ip6tables AH_CLIENTS 白名单放行"
t_contains "-A AH_CLIENTS -j DROP" "$(cat "$FIL6")" "ip6tables AH_CLIENTS DROP"
t_eq "$(count '^-A FORWARD -i wlan2 -j AH_CLIENTS$' "$FIL6")" "1" "IPv6 FORWARD 钩子 AH_CLIENTS"
t_eq "$(count '^-A INPUT -i wlan2 -j AH_CLIENTS$' "$FIL6")" "1" "IPv6 INPUT 钩子 AH_CLIENTS"
check_order "$FIL6" "IPv6 FORWARD 顺序：AH_CLIENTS → AHCTL_FWD6" '^-A FORWARD -i wlan2 -j AH_CLIENTS$' '^-A FORWARD -j AHCTL_FWD6$'
check_order "$NATF" "PREROUTING 顺序：AH_PORTAL → AHCTL_VIP_PRE" '^-A PREROUTING -i wlan2 -j AH_PORTAL$' '^-A PREROUTING -j AHCTL_VIP_PRE$'
check_order "$NATF" "PREROUTING 顺序：AHCTL_VIP_PRE → AHCTL_DNS" '^-A PREROUTING -j AHCTL_VIP_PRE$' '^-A PREROUTING -j AHCTL_DNS$'
t_eq "$(count '^-A PREROUTING -i wlan2 -j AH_PORTAL$' "$NATF")" "1" "nat PREROUTING AH_PORTAL 钩子只有一条"
t_contains "start" "$(cat "$PORTAL_CALLS" 2>/dev/null)" "受限页面服务收到 start"
t_contains "restricted access enabled" "$(cat "$AH_LOG" 2>/dev/null)" "日志记录受限访问启用"
check_audit "意图路径应用后 audit in sync"

$CLIENTS status > "$WORK/status.out" 2>&1
t_zero $? "clients.sh status 可运行"
t_contains "02:00:00:00:00:02" "$(cat "$WORK/status.out")" "status 列出已连接客户端"
t_contains "白名单=开" "$(cat "$WORK/status.out")" "status 显示模式（仍读 config.conf）"

# ============================================================ 2. apply 幂等
echo "== 2. apply 幂等 =="
r1=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
l1=$(count '\[clients\]' "$AH_LOG")
$CLIENTS apply >/dev/null 2>&1
r2=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
l2=$(count '\[clients\]' "$AH_LOG")
t_eq "$r2" "$r1" "第二次 apply 不重写 iptables（restore 次数不变）"
t_eq "$l2" "$l1" "第二次 apply 签名未变、无新策略日志"

# ============================================================ 3. clear：撤 ACL/门户，保留暂停
echo "== 3. clear：撤 AH_CLIENTS/AH_PORTAL，保留 AH_PAUSE =="
$CLIENTS clear >/dev/null 2>&1
t_zero $? "clients.sh clear 成功"
t_eq "$(intent_get want)" "0" "clear → intent want=0"
t_eq "$(intent_get allowed)" "" "clear → allowed 清空"
t_eq "$(intent_get blocked)" "" "clear → blocked 清空"
t_eq "$(intent_get portal)" "0" "clear → portal=0"
t_eq "$(intent_get paused)" "02:00:00:00:00:02" "clear 保留 paused 意图"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "clear 后 filter 无 AH_CLIENTS"
t_eq "$(count 'AH_CLIENTS' "$FIL6")" "0" "clear 后 ip6tables 无 AH_CLIENTS"
t_eq "$(count 'AH_PORTAL' "$NATF")" "0" "clear 后 nat 无 AH_PORTAL"
t_eq "$(count '^-A AH_PAUSE ' "$FILF")" "1" "clear 后 AH_PAUSE 规则仍在"
check_order "$FILF" "clear 后 AH_PAUSE 仍在 AHCTL_FWD 之前" '^-A FORWARD -i wlan2 -j AH_PAUSE$' '^-A FORWARD -j AHCTL_FWD$'
t_contains "stop" "$(cat "$PORTAL_CALLS" 2>/dev/null)" "clear 停止受限页面服务"
check_audit "clear 后 audit in sync（AH_PAUSE 仍受管）"

# ============================================================ 4. 白名单关 + 取消暂停 → 全部客户端链清掉
echo "== 4. 白名单关 + unpause → 客户端链全清 =="
write_config 0 0 0
$CLIENTS unpause 02:00:00:00:00:02 >/dev/null 2>&1
t_zero $? "clients.sh unpause 成功"
t_eq "$(intent_get paused)" "" "unpause → paused 空"
t_eq "$(intent_get want)" "0" "unpause 后 want=0"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "filter 无 AH_CLIENTS"
t_eq "$(count 'AH_PAUSE' "$FILF")" "0" "filter 无 AH_PAUSE"
t_eq "$(count 'AH_CLIENTS' "$FIL6")" "0" "ip6tables 无 AH_CLIENTS"
t_eq "$(count 'AH_PORTAL' "$NATF")" "0" "nat 无 AH_PORTAL"
t_eq "$(count '^-A INPUT -i wlan2 -j AH_CLIENTS$' "$FILF")" "0" "INPUT 无 AH_CLIENTS 钩子"
check_audit "全清后 audit in sync"

# ============================================================ 5. 暂停可独立生效（白名单关）
echo "== 5. pause-only：AH_PAUSE 单独生效 =="
$CLIENTS pause 02:00:00:00:00:02 >/dev/null 2>&1
t_zero $? "clients.sh pause 成功"
t_eq "$(intent_get want)" "0" "pause-only：want=0"
t_eq "$(intent_get paused)" "02:00:00:00:00:02" "pause-only：paused 记录"
t_eq "$(count '^-A AH_PAUSE ' "$FILF")" "1" "pause-only：AH_PAUSE 规则存在"
t_eq "$(count '^-A FORWARD -i wlan2 -j AH_PAUSE$' "$FILF")" "1" "pause-only：AH_PAUSE 钩子存在"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "pause-only：无 AH_CLIENTS"
t_eq "$(count 'AH_PORTAL' "$NATF")" "0" "pause-only：无 AH_PORTAL"
check_order "$FILF" "pause-only：AH_PAUSE → AHCTL_FWD" '^-A FORWARD -i wlan2 -j AH_PAUSE$' '^-A FORWARD -j AHCTL_FWD$'
check_audit "pause-only 后 audit in sync"

$CLIENTS unpause 02:00:00:00:00:02 >/dev/null 2>&1
t_eq "$(count 'AH_PAUSE' "$FILF")" "0" "unpause 后 AH_PAUSE 清掉"

# ============================================================ 6. kick / unkick（无白名单、无门户）
echo "== 6. kick / unkick =="
$CLIENTS kick 02:00:00:00:00:01 300 >/dev/null 2>&1
t_zero $? "clients.sh kick 成功"
t_eq "$(intent_get want)" "1" "kick → want=1（封禁集合让策略生效）"
t_eq "$(intent_get allowed)" "02:00:00:00:00:02" "kick → allowed 排除被封禁设备"
t_eq "$(intent_get blocked)" "02:00:00:00:00:01" "kick → blocked 为被封禁设备"
t_eq "$(intent_get portal)" "0" "kick（白名单关）→ 不建门户"
t_contains "-A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:02 -j RETURN" "$(cat "$FILF")" "kick：其余已连接设备仍放行"
t_contains "-A AH_CLIENTS -j DROP" "$(cat "$FILF")" "kick：其他流量 DROP"
t_not_contains "AH_CLIENTS -p udp" "$(cat "$FILF")" "kick：无门户 DHCP/DNS 放行（完全断网）"
t_not_contains "AH_PORTAL" "$(cat "$NATF")" "kick：无 AH_PORTAL"
t_eq "$(count '^-A INPUT -i wlan2 -j AH_CLIENTS$' "$FILF")" "1" "kick：INPUT 钩子恢复"
check_audit "kick 后 audit in sync"

$CLIENTS unkick 02:00:00:00:00:01 >/dev/null 2>&1
t_zero $? "clients.sh unkick 成功"
t_eq "$(intent_get want)" "0" "unkick → 无策略 want=0"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "unkick 后 filter 无 AH_CLIENTS"
t_eq "$(count 'AH_CLIENTS' "$FIL6")" "0" "unkick 后 ip6tables 无 AH_CLIENTS"
check_audit "unkick 后 audit in sync"

# ============================================================ 7. flush：clients.json 存在时 netctl 接管的链一并撤
echo "== 7. flush（clients.json 存在）撤掉客户端管控链 =="
$CLIENTS pause 02:00:00:00:00:02 >/dev/null 2>&1
check_audit "flush 前 pause-only audit in sync"
$NETCTL flush >/dev/null 2>&1
t_eq "$(count 'AH_PAUSE' "$FILF")" "0" "flush 后 filter 无 AH_PAUSE"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "flush 后 filter 无 AH_CLIENTS"
t_eq "$(count 'AH_CLIENTS' "$FIL6")" "0" "flush 后 ip6tables 无 AH_CLIENTS"
t_eq "$(count 'AH_PORTAL' "$NATF")" "0" "flush 后 nat 无 AH_PORTAL"
t_eq "$(count 'AHCTL_' "$FILF")" "0" "flush 后 filter 无 AHCTL 链/钩子"
rm -f "$AH_STATE_DIR/clients.json" "$AH_CLIENTS_TMP/ah_clients.sig"

# ============================================================ 8. 降级：旧版直写回退
echo "== 8. 降级：AH_CLIENTS_LEGACY=1 走旧版直写（不写意图、不调 netctl） =="
seed_kernel; write_base_states
write_config 1 1 0
printf '02:00:00:00:00:01\n' > "$AH_CLIENTS_ALLOW"
rm -f "$AH_CLIENTS_TMP/ah_clients.pause"
r1=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
AH_CLIENTS_LEGACY=1 $CLIENTS apply > "$WORK/legacy.out" 2>&1
t_zero $? "legacy apply 成功"
r2=$(count 'iptables-restore' "$MOCK_ROOT/calls.log")
t_eq "$r2" "$r1" "legacy apply 不经过 netctl（无 iptables-restore）"
if [ -e "$AH_STATE_DIR/clients.json" ]; then t_bad "legacy 降级不应写 clients.json"; else t_ok "legacy 降级不写 clients.json"; fi
t_contains "-A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:01 -j RETURN" "$(cat "$FILF")" "legacy：直写 AH_CLIENTS 白名单"
t_contains "-A AH_CLIENTS -j DROP" "$(cat "$FILF")" "legacy：直写 AH_CLIENTS DROP"
t_contains "-A AH_PORTAL -m mac --mac-source 02:00:00:00:00:02 -p tcp --dport 80 -j DNAT --to-destination 192.168.1.1:8088" "$(cat "$NATF")" "legacy：直写 AH_PORTAL DNAT"
check_order "$FILF" "legacy：AH_PAUSE 重新顶到 AH_CLIENTS 前" '^-A FORWARD -i wlan2 -j AH_PAUSE$' '^-A FORWARD -i wlan2 -j AH_CLIENTS$'
t_contains "start" "$(cat "$PORTAL_CALLS" 2>/dev/null)" "legacy：portal start"

AH_CLIENTS_LEGACY=1 $CLIENTS clear >/dev/null 2>&1
t_zero $? "legacy clear 成功"
t_eq "$(count 'AH_CLIENTS' "$FILF")" "0" "legacy clear 后无 AH_CLIENTS"
t_eq "$(count 'AH_PORTAL' "$NATF")" "0" "legacy clear 后无 AH_PORTAL"
t_contains "-N AH_PAUSE" "$(cat "$FILF")" "legacy clear 保留 AH_PAUSE 链（旧语义）"

t_summary
