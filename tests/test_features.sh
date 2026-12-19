#!/system/bin/sh
# tests/test_features.sh —— 功能组规则收编：VIP + portfwd 走 netctl（离线 mock 内核）
#   - 意图 portfwd.json / vip.json → netctl 期望（CHAIN|...）→ 链/钩子顺序；audit 0
#   - vipmap.sh ensure/stop 与 portfwd.sh apply/clear 只写意图，不再直接写 iptables
#   - cleanup-legacy 清旧 --comment ah-vip / 旧无注释 portfwd（按旧 state 文件）
#   - flush 只清 netctl 自己的链/钩子，保留外部 AH_PAUSE
#     （本文件不写 clients.json：模拟旧版/未启用客户端管控的外部 owner 语义；
#       clients.json 存在时 AH_PAUSE 由 netctl 接管并在 flush 时一并撤掉，见 test_clients.sh）
#   - 本文件也不写 diy.json：AH_DIY_* 属于外部 owner，netctl 不生成/不撤销/不审计（见 §7）；
#     diy.json 存在时的接管/顺序/prune/降级见 test_diy.sh
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_features.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export AH_LOG="$WORK/auto.log"
export STATE_SCHEMA_DIR="$ROOT/conf/schema"
export NL_RT_TABLES="$MOCK_ROOT/rt_tables"
export PATH="$ROOT/tests/mockbin:$PATH"
export NETCTL_VERIFY_EVERY=0
export NETCTL_STATE_TTL=600 NETCTL_DNS_TTL=600
export PHONE_ALIAS_IP=192.168.1.1
export VPN_SHARE_BLOCK_DOH=1 VPN_SHARE_BLOCK_V6=1 VPN_SHARE_USB=1
export VPN_SHARE_LAN_SELF=1 VPN_SHARE_MSS=1340
export VPN_SHARE_DNS_FALLBACK=223.5.5.5
export VPN_SHARE_DOH_IPS="1.1.1.1 8.8.8.8"

NETCTL="sh $ROOT/tools/netctl.sh"
STATE="sh $ROOT/tools/state.sh"
plan() { $NETCTL plan; }
reconcile() { $NETCTL reconcile --force >/dev/null 2>&1; }
audit() { $NETCTL audit >/dev/null 2>&1; }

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

line_no() { # file pattern
  grep -nE -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1
}

# ============================================================ 1. 意图 → 期望规则
echo "== 1. portfwd/vip 意图 → netctl 期望 =="
seed_kernel; write_base_states
$STATE write portfwd want=1 iface=wlan2 rules="tcp:8080>192.168.1.2:80;udp:5353>192.168.1.2:53" >/dev/null
$STATE write vip want=1 mappings="wlan2|192.168.1.2|10.133.16.207" >/dev/null
P=$(plan)
t_contains "CHAIN|4|nat|AHCTL_VIP_PRE|! -s 10.133.16.207/32 -d 192.168.1.2/32 -i wlan2 -m comment --comment ahctl-vip -j DNAT --to-destination 10.133.16.207" "$P" "VIP PREROUTING DNAT 规则"
t_contains "CHAIN|4|nat|AHCTL_VIP_OUT|-d 192.168.1.2/32 -m comment --comment ahctl-vip -j DNAT --to-destination 10.133.16.207" "$P" "VIP OUTPUT DNAT 规则"
t_contains "CHAIN|4|nat|AHCTL_VIP_POST|-s 10.133.16.207/32 -o wlan2 -m conntrack --ctstate DNAT -m comment --comment ahctl-vip -j SNAT --to-source 192.168.1.2" "$P" "VIP POSTROUTING 反向 SNAT 规则"
t_contains "CHAIN|4|nat|AHCTL_PFWD|-i wlan2 -p tcp -m tcp --dport 8080 -m comment --comment ahctl-pfwd -j DNAT --to-destination 192.168.1.2:80" "$P" "portfwd tcp DNAT"
t_contains "CHAIN|4|nat|AHCTL_PFWD|-i wlan2 -p udp -m udp --dport 5353 -m comment --comment ahctl-pfwd -j DNAT --to-destination 192.168.1.2:53" "$P" "portfwd udp DNAT"
t_contains "CHAIN|4|filter|AHCTL_FWD|-d 192.168.1.2/32 -i wlan2 -o wlan2 -p tcp -m tcp --dport 80 -m comment --comment ahctl-pfwd -j ACCEPT" "$P" "portfwd tcp FORWARD 放行"
t_contains "CHAIN|4|filter|AHCTL_FWD|-d 192.168.1.2/32 -i wlan2 -o wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-pfwd -j ACCEPT" "$P" "portfwd udp FORWARD 放行"
t_contains "ahctl-pfwd" "$(printf '%s\n' "$P" | grep '^CHAIN|4|filter|AHCTL_FWD|' | head -1)" "portfwd 放行在 AHCTL_FWD 最前（先于 DoH/常规放行）"
t_eq "$(printf '%s\n' "$P" | grep -c '^CHAIN|4|nat|AHCTL_PFWD|')" "2" "portfwd 只生成 2 条 nat 规则"

# ============================================================ 2. 应用 + 钩子顺序 + audit
echo "== 2. reconcile：链/钩子顺序与 audit =="
reconcile
audit; t_zero $? "应用后 audit in sync"
NATF="$MOCK_ROOT/ipt4/nat"; FILF="$MOCK_ROOT/ipt4/filter"
n_vip=$(line_no "$NATF" '^-A PREROUTING -j AHCTL_VIP_PRE$')
n_dns=$(line_no "$NATF" '^-A PREROUTING -j AHCTL_DNS$')
n_pf=$(line_no "$NATF" '^-A PREROUTING -j AHCTL_PFWD$')
if [ -n "$n_vip" ] && [ -n "$n_dns" ] && [ -n "$n_pf" ] \
   && [ "$n_vip" -lt "$n_dns" ] && [ "$n_dns" -lt "$n_pf" ]; then
  t_ok "PREROUTING 钩子顺序：VIP_PRE < DNS < PFWD（$n_vip<$n_dns<$n_pf）"
else
  t_bad "PREROUTING 钩子顺序不对（vip=$n_vip dns=$n_dns pf=$n_pf）"
fi
t_not_contains "AHCTL_DNS_TOP" "$(cat "$NATF")" "单解析器：nat 无旧 AHCTL_DNS_TOP 钩子/链"
t_contains "-A OUTPUT -j AHCTL_VIP_OUT" "$(cat "$NATF")" "nat OUTPUT 钩子 AHCTL_VIP_OUT"
t_contains "-A POSTROUTING -j AHCTL_VIP_POST" "$(cat "$NATF")" "nat POSTROUTING 钩子 AHCTL_VIP_POST"
t_contains "-A AHCTL_VIP_PRE ! -s 10.133.16.207/32 -d 192.168.1.2/32 -i wlan2 -m comment --comment ahctl-vip -j DNAT --to-destination 10.133.16.207" "$(cat "$NATF")" "nat 里写入 VIP PRE 规则"
t_contains "-A AHCTL_PFWD -i wlan2 -p tcp -m tcp --dport 8080 -m comment --comment ahctl-pfwd -j DNAT --to-destination 192.168.1.2:80" "$(cat "$NATF")" "nat 里写入 PFWD 规则"
f_anchor=$(line_no "$FILF" '^-A FORWARD -i wlan2 -j AH_PAUSE$')
f_hook=$(line_no "$FILF" '^-A FORWARD -j AHCTL_FWD$')
if [ -n "$f_anchor" ] && [ -n "$f_hook" ] && [ "$f_anchor" -lt "$f_hook" ]; then t_ok "FORWARD：AH_PAUSE 锚点在 AHCTL_FWD 之前（portfwd 不绕过客户端管控）"; else t_bad "FORWARD 锚点顺序不对（pause=$f_anchor hook=$f_hook）"; fi
t_contains "-A AHCTL_FWD -d 192.168.1.2/32 -i wlan2 -o wlan2 -p tcp -m tcp --dport 80 -m comment --comment ahctl-pfwd -j ACCEPT" "$(cat "$FILF")" "filter 里写入 PFWD 放行"
t_contains "-A AHCTL_FWD -i wlan2 -o sb0 -m comment --comment ahctl-fwd -j ACCEPT" "$(cat "$FILF")" "原有 sb0 放行仍在"
t_contains "-N AH_PAUSE" "$(cat "$FILF")" "外部 AH_PAUSE 链未被 netctl 删除"

# 幂等：普通 reconcile 不再 iptables-restore
c1=$(grep -c 'iptables-restore' "$MOCK_ROOT/calls.log" 2>/dev/null || echo 0)
$NETCTL reconcile >/dev/null 2>&1
c2=$(grep -c 'iptables-restore' "$MOCK_ROOT/calls.log" 2>/dev/null || echo 0)
t_eq "$c2" "$c1" "意图不变时 reconcile 不重写表（幂等）"

# ============================================================ 3. vipmap.sh CLI
echo "== 3. vipmap.sh ensure/stop 只写意图 =="
cat > "$WORK/vip.conf" <<'EOF'
VIP_FORWARD=1
VIP_ADDR=192.168.1.2
VIP_PC_MAC="80:13:16:8d:e3:b6"
VIP_MAP=
VIP_IFACE=
VPN_SHARE_USB=1
VIP_LOST_CONFIRM=3
EOF
VIPENV="AH_VIP_DIR=$WORK/vip VIP_CONF=$WORK/vip.conf AH_LOG=$WORK/vip.log"
mkdir -p "$WORK/vip"
eval "$VIPENV sh \"$ROOT/tools/vipmap.sh\" ensure" >/dev/null 2>&1
t_eq "$($STATE get "$AH_STATE_DIR/vip.json" mappings)" "wlan2|192.168.1.2|10.133.16.207" "vipmap ensure → vip.json mappings"
t_eq "$(cat "$WORK/vip/ah_vip.state" 2>/dev/null)" "wlan2|192.168.1.2|10.133.16.207" "vipmap 仍写 ah_vip.state 映射缓存（api/stabilityd 用）"
audit; t_zero $? "vipmap ensure 后 audit in sync"
t_contains "--comment ahctl-vip" "$(cat "$NATF")" "vipmap 生效的是 ahctl-vip 规则"
eval "$VIPENV sh \"$ROOT/tools/vipmap.sh\" stop" >/dev/null 2>&1
t_eq "$($STATE get "$AH_STATE_DIR/vip.json" want)" "0" "vipmap stop → vip.json want=0"
audit; t_zero $? "vipmap stop 后 audit in sync"
t_not_contains "ahctl-vip" "$(cat "$NATF")" "vipmap stop 后 VIP 规则清空"

# ============================================================ 4. portfwd.sh CLI
echo "== 4. portfwd.sh apply/clear 只写意图 =="
cat > "$WORK/portfwd.conf" <<'EOF'
# test
tcp:18080>192.168.1.2:18081
EOF
PFENV="PORTFWD_CONF=$WORK/portfwd.conf AH_LOG=$WORK/pf.log"
eval "$PFENV sh \"$ROOT/tools/portfwd.sh\" apply" >/dev/null 2>&1
t_eq "$($STATE get "$AH_STATE_DIR/portfwd.json" want)" "1" "portfwd apply → want=1"
t_eq "$($STATE get "$AH_STATE_DIR/portfwd.json" rules)" "tcp:18080>192.168.1.2:18081" "portfwd apply → rules 规范化"
audit; t_zero $? "portfwd apply 后 audit in sync"
t_contains "-A AHCTL_PFWD -i wlan2 -p tcp -m tcp --dport 18080 -m comment --comment ahctl-pfwd -j DNAT --to-destination 192.168.1.2:18081" "$(cat "$NATF")" "portfwd apply 后 nat 规则存在"
eval "$PFENV sh \"$ROOT/tools/portfwd.sh\" list" > "$WORK/pf_list.out" 2>&1
t_contains "tcp:18080>192.168.1.2:18081" "$(cat "$WORK/pf_list.out")" "portfwd list 显示配置"
eval "$PFENV sh \"$ROOT/tools/portfwd.sh\" clear" >/dev/null 2>&1
t_eq "$($STATE get "$AH_STATE_DIR/portfwd.json" want)" "0" "portfwd clear → want=0"
audit; t_zero $? "portfwd clear 后 audit in sync"
t_not_contains "ahctl-pfwd" "$(cat "$NATF")" "portfwd clear 后 PFWD 规则清空"

# ============================================================ 5. cleanup-legacy 清旧规则
echo "== 5. cleanup-legacy：旧 ah-vip + 旧无注释 portfwd =="
cat >> "$NATF" <<'EOF'
-A PREROUTING -i wlan2 -d 192.168.1.2/32 -m comment --comment ah-vip -j DNAT --to-destination 10.133.16.207
-A OUTPUT -d 192.168.1.2/32 -m comment --comment ah-vip -j DNAT --to-destination 10.133.16.207
-A OUTPUT -d 192.168.1.2/32 -m comment --comment ah-vip -j DNAT --to-destination 10.133.16.207
-A POSTROUTING -s 10.133.16.207/32 -o wlan2 -m conntrack --ctstate DNAT -m comment --comment ah-vip -j SNAT --to-source 192.168.1.2
-A PREROUTING -i wlan2 -p tcp -m tcp --dport 18080 -j DNAT --to-destination 192.168.1.2:18081
EOF
cat >> "$FILF" <<'EOF'
-A FORWARD -i wlan2 -o wlan2 -p tcp -d 192.168.1.2/32 --dport 18081 -j ACCEPT
EOF
printf 'wlan2|tcp|18080|192.168.1.2|18081\n' > "$WORK/legacy_pfwd.applied"
AH_LEGACY_PORTFWD_STATE="$WORK/legacy_pfwd.applied" sh "$ROOT/tools/netctl.sh" cleanup-legacy >/dev/null 2>&1
t_not_contains "--comment ah-vip" "$(cat "$NATF")" "cleanup-legacy 清掉旧 ah-vip（含重复 OUTPUT）"
t_not_contains "dport 18080 -j DNAT" "$(cat "$NATF")" "cleanup-legacy 清掉旧无注释 portfwd DNAT"
t_not_contains "dport 18081 -j ACCEPT" "$(cat "$FILF")" "cleanup-legacy 清掉旧 portfwd FORWARD 放行"
if [ -e "$WORK/legacy_pfwd.applied" ]; then t_bad "旧 portfwd state 文件应被删除"; else t_ok "旧 portfwd state 文件已删除"; fi
t_contains "-N AH_PAUSE" "$(cat "$FILF")" "cleanup-legacy 不碰 AH_PAUSE"

# ============================================================ 6. flush
echo "== 6. flush 只清 netctl 自己的资源 =="
$NETCTL flush >/dev/null 2>&1
allnat=$(cat "$NATF"); allfil=$(cat "$FILF")
t_not_contains "AHCTL_" "$allnat" "flush 后 nat 无 AHCTL 链/钩子"
t_not_contains "AHCTL_" "$allfil" "flush 后 filter 无 AHCTL 链/钩子"
t_not_contains "ahctl-" "$allnat" "flush 后 nat 无 ahctl 规则"
t_contains "-N AH_PAUSE" "$allfil" "flush 保留外部 AH_PAUSE"
t_contains "-A FORWARD -i wlan2 -j AH_PAUSE" "$allfil" "flush 保留 AH_PAUSE 钩子"

# ============================================================ 7. 无 diy.json：AH_DIY_* 仍是外部 owner
echo "== 7. 无 diy.json：外部 AH_DIY_* 不被 netctl 生成 / 撤销 / 审计 =="
cat >> "$FILF" <<'EOF'
-N AH_DIY_FWD
-A AH_DIY_FWD -i wlan2 -o rmnet_data1 -j ACCEPT
-A AH_DIY_FWD -j RETURN
-A FORWARD -j AH_DIY_FWD
EOF
cat >> "$NATF" <<'EOF'
-N AH_DIY_NAT
-A AH_DIY_NAT -s 192.168.1.0/24 -o rmnet_data1 -j MASQUERADE
-A POSTROUTING -j AH_DIY_NAT
EOF
P=$(plan)
t_not_contains "AH_DIY" "$P" "无 diy.json：netctl plan 不生成 AH_DIY_* 规则"
$NETCTL reconcile --force >/dev/null 2>&1
audit; t_zero $? "无 diy.json：外部 AH_DIY_* 存在时 audit 仍 in sync（不接管）"
t_contains "-A FORWARD -j AH_DIY_FWD" "$(cat "$FILF")" "无 diy.json：reconcile 不动外部 AH_DIY_FWD 钩子"
t_contains "-A POSTROUTING -j AH_DIY_NAT" "$(cat "$NATF")" "无 diy.json：reconcile 不动外部 AH_DIY_NAT 钩子"
$NETCTL flush >/dev/null 2>&1
t_contains "-N AH_DIY_FWD" "$(cat "$FILF")" "无 diy.json：flush 保留外部 AH_DIY_FWD 链"
t_contains "-A FORWARD -j AH_DIY_FWD" "$(cat "$FILF")" "无 diy.json：flush 保留外部 AH_DIY_FWD 钩子"
t_contains "-N AH_DIY_NAT" "$(cat "$NATF")" "无 diy.json：flush 保留外部 AH_DIY_NAT 链"
t_contains "-A POSTROUTING -j AH_DIY_NAT" "$(cat "$NATF")" "无 diy.json：flush 保留外部 AH_DIY_NAT 钩子"

t_summary
