#!/system/bin/sh
# tests/test_netctl.sh —— netctl 期望规则 / diff / 原子应用 / 漂移自愈 / 迁移清理（离线 mock 内核）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_netctl.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export AH_LOG="$WORK/auto.log"
export STATE_SCHEMA_DIR="$ROOT/conf/schema"
export NL_RT_TABLES="$MOCK_ROOT/rt_tables"
export PATH="$ROOT/tests/mockbin:$PATH"
export NETCTL_VERIFY_EVERY=0
# 本地/MSYS 下每个 fork 都很慢，一轮 reconcile 可能十几秒；把状态 TTL 放大，避免用例中途状态"过期"。
export NETCTL_STATE_TTL=600 NETCTL_DNS_TTL=600
export PHONE_ALIAS_IP=192.168.1.1
export VPN_SHARE_BLOCK_DOH=1 VPN_SHARE_BLOCK_V6=1 VPN_SHARE_USB=1
export VPN_SHARE_LAN_SELF=1 VPN_SHARE_MSS=1340
export VPN_SHARE_DNS_FALLBACK=223.5.5.5
export VPN_SHARE_DOH_IPS="1.1.1.1 8.8.8.8"

NETCTL="sh $ROOT/tools/netctl.sh"
STATE="sh $ROOT/tools/state.sh"

# 场景变量默认值
NET_VPN=up NET_FAILOPEN=0 NET_DNSFO=0 NET_FALLBACK_ALIVE=1
NET_DNS_PROBE=ok NET_DNS_UP=1 NET_HINT=0
VPN_WANT=1 VPN_TUN=tun0 VPN_TABLE=tun0 VPN_TBLID=1052 VPN_DNS=198.19.255.254
TUN_READY=1 TUN_PHASE=up TUN_SB_OK=1
DNS_ALIVE=1 DNS_ADDR=192.168.1.1 DNS_PORT=5353 DNS_UPSTREAM=198.19.255.254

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
inet 127.0.0.1/8 dev lo scope host
inet 10.133.16.138/24 dev wlan2 scope global
inet 192.168.1.1/24 dev wlan2 scope global secondary
inet 10.151.194.187/29 dev rmnet_data1 scope global
inet 198.19.255.253/30 dev tun0 scope global
inet 172.19.0.1/30 dev sb0 scope global
EOF
  cat > "$MOCK_ROOT/routes_kernel" <<'EOF'
10.133.16.0/24 dev wlan2 proto kernel scope link
192.168.1.0/24 dev wlan2 proto kernel scope link
EOF
  cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
10.133.16.0/24 dev wlan2 proto kernel scope link src 10.133.16.138
192.168.1.0/24 dev wlan2 proto kernel scope link src 192.168.1.1
0.0.0.0/1 dev tun0 table tun0 proto static
128.0.0.0/1 dev tun0 table tun0 proto static
default dev tun0 table tun0 proto static
default dev sb0 table 2001 proto static
EOF
  cat > "$MOCK_ROOT/rt_tables" <<'EOF'
97 local_network
1022 rmnet_data1
1052 tun0
EOF
  cat > "$MOCK_ROOT/neigh" <<'EOF'
10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE
EOF
  : > "$MOCK_ROOT/rules4"; : > "$MOCK_ROOT/rules6"; : > "$MOCK_ROOT/route_2001"
  : > "$MOCK_ROOT/calls.log"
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

write_net() {
  local now; now=$(date +%s)
  $STATE write net \
    vpn="$NET_VPN" vpn_code=204 vpn_fails=0 vpn_why="generate_204=204" health_ts="$now" \
    dns_probe="$NET_DNS_PROBE" dns_fails=0 dns_hint="$NET_HINT" dns_answer=1.1.1.1 dns_up="$NET_DNS_UP" \
    fail_open="$NET_FAILOPEN" dns_failover="$NET_DNSFO" fallback_dns=223.5.5.5 fallback_alive="$NET_FALLBACK_ALIVE" \
    path_ok=1 path_why=ok client_path=relay client_src=10.133.16.207 path_fails=0 \
    vip_ok=1 vip_target=10.133.16.207 vip_checked="$now" probe_ts="$now" >/dev/null
}
write_vpn() {
  $STATE write vpn want="$VPN_WANT" state=on tun="$VPN_TUN" table="$VPN_TABLE" tblid="$VPN_TBLID" \
    dns="$VPN_DNS" ifaces=wlan2 lans="10.133.16.0/24 192.168.1.0/24" cfgfp=x mode=proxy reason= >/dev/null
}
write_tun() {
  $STATE write tun want=1 ready="$TUN_READY" phase="$TUN_PHASE" sb_ok="$TUN_SB_OK" sb_uid=0 sb_pid=999 ifaces=wlan2 paused= >/dev/null
}
write_dns() {
  $STATE write dns proxy_alive="$DNS_ALIVE" addr="$DNS_ADDR" port="$DNS_PORT" upstream="$DNS_UPSTREAM" iface=wlan2 split_count=180 state=on >/dev/null
}
write_all() { write_vpn; write_tun; write_net; write_dns; }

age_state() { # name secs
  local f="$AH_STATE_DIR/$1.json" old
  old=$(( $(date +%s) - $2 ))
  sed "s/\"ts\":[0-9]*/\"ts\":$old/" "$f" > "$f.$$" && mv -f "$f.$$" "$f"
}

plan() { $NETCTL plan; }
reconcile() { $NETCTL reconcile --force >/dev/null 2>&1; }
audit() { $NETCTL audit >/dev/null 2>&1; }

# ============================================================ 1. 基准：tun 全开
echo "== 1. tun 模式 plan =="
seed_kernel; write_all
P=$(plan)
t_contains "RULE4|12550|from all to 223.5.5.5 lookup 1022" "$P" "12550 DNS 兜底走蜂窝表（数字表号）"
t_contains "RULE4|20400|from all to 10.133.16.0/24 iif wlan2 lookup local_network" "$P" "20400 LAN 例外（主网段）"
t_contains "RULE4|20400|from all to 192.168.1.0/24 iif wlan2 lookup local_network" "$P" "20400 LAN 例外（别名网段）"
t_contains "RULE4|12500|from all to 192.168.1.0/24 lookup local_network" "$P" "12500 手机→客户端例外"
t_contains "RULE4|20450|from all iif wlan2 lookup 2001" "$P" "20450 进 table 2001"
t_contains "RULE4|20500|from all iif wlan2 lookup 1022" "$P" "20500 直连兜底（数字表号）"
t_contains "ROUTE4|2001|0.0.0.0/1|sb0" "$P" "table 2001 路由 0/1"
t_contains "ROUTE4|2001|128.0.0.0/1|sb0" "$P" "table 2001 路由 128/1"
t_contains "CHAIN|4|filter|AHCTL_FWD|-i wlan2 -o sb0 -m comment --comment ahctl-fwd -j ACCEPT" "$P" "sb0 放行（去）"
t_contains "CHAIN|4|filter|AHCTL_FWD|-i sb0 -o wlan2 -m comment --comment ahctl-fwd -j ACCEPT" "$P" "sb0 放行（回）"
t_contains "CHAIN|4|mangle|AHCTL_MANGLE|-i wlan2 -o sb0 -p tcp -m tcp --tcp-flags SYN,RST SYN -m comment --comment ahctl-mss -j TCPMSS --set-mss 1300" "$P" "sb0 MSS clamp 1300"
t_contains "CHAIN|6|filter|AHCTL_FWD6|-i wlan2 -m comment --comment ahctl-v6 -j REJECT --reject-with icmp6-adm-prohibited" "$P" "IPv6 客户端阻断"
t_contains "CHAIN|4|filter|AHCTL_FWD|-d 1.1.1.1/32 -i wlan2 -p tcp -m tcp --dport 443 -m comment --comment ahctl-doh -j REJECT --reject-with tcp-reset" "$P" "DoH 拦截"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "常规 DNS → 5353 代理"
t_not_contains "AHCTL_DNS_TOP" "$P" "1.78 单解析器：期望里没有旧顶层 DNS 链"
t_not_contains "192.168.1.1:5354" "$P" "正常状态客户端 DNS 不指向 5354"
t_eq "$(printf '%s\n' "$P" | grep -c '^CHAIN|4|nat|AHCTL_DNS|')" "2" "AHCTL_DNS 只有 udp+tcp 两条（唯一客户端目标）"
t_not_contains "tun0" "$P" "tunshare 模式下不再往 tun0 写转发/NAT 规则"
t_eq "$(printf '%s\n' "$P" | grep -c '^CHAIN|4|filter|AHCTL_FWD|')" "4" "FWD 链 = 2 放行 + 2 DoH"

# ============================================================ 2. 首次 reconcile
echo "== 2. 首次 reconcile 与应用结果 =="
reconcile
t_zero $? "reconcile 成功"
t_contains "-N AHCTL_FWD" "$(cat "$MOCK_ROOT/ipt4/filter")" "创建 AHCTL_FWD 链"
t_contains "-A AHCTL_FWD -i wlan2 -o sb0 -m comment --comment ahctl-fwd -j ACCEPT" "$(cat "$MOCK_ROOT/ipt4/filter")" "链内规则写入"
t_contains "-A FORWARD -i wlan2 -j AH_PAUSE" "$(cat "$MOCK_ROOT/ipt4/filter")" "客户端管控钩子保留"
t_contains "-A FORWARD -j AHCTL_FWD" "$(cat "$MOCK_ROOT/ipt4/filter")" "netctl 钩子存在"
# 钩子必须在 AH_PAUSE 之后、oem_fwd 之前
order=$(grep '^-A FORWARD ' "$MOCK_ROOT/ipt4/filter" | grep -nE -- '-j (AH_PAUSE|AHCTL_FWD|oem_fwd|tetherctrl_FORWARD)' | tr '\n' ' ')
case "$order" in
  *"AH_PAUSE"*"AHCTL_FWD"*"oem_fwd"*) t_ok "钩子顺序：AH_PAUSE → AHCTL_FWD → oem_fwd（$order）" ;;
  *) t_bad "钩子顺序不对：$order" ;;
esac
t_contains "-A PREROUTING -j AHCTL_DNS" "$(cat "$MOCK_ROOT/ipt4/nat")" "nat 常规 DNS 钩子存在"
t_not_contains "AHCTL_DNS_TOP" "$(cat "$MOCK_ROOT/ipt4/nat")" "nat 无旧 AHCTL_DNS_TOP 钩子/链（单解析器）"
t_contains "-A FORWARD -j AHCTL_MANGLE" "$(cat "$MOCK_ROOT/ipt4/mangle")" "mangle 钩子存在"
t_contains "-A FORWARD -j AHCTL_FWD6" "$(cat "$MOCK_ROOT/ipt6/filter")" "IPv6 钩子存在"
vipidx=$(grep -n '^-A PREROUTING -j AHCTL_VIP_PRE$' "$MOCK_ROOT/ipt4/nat" | cut -d: -f1)
dnsidx=$(grep -n '^-A PREROUTING -j AHCTL_DNS$' "$MOCK_ROOT/ipt4/nat" | cut -d: -f1)
pfidx=$(grep -n '^-A PREROUTING -j AHCTL_PFWD$' "$MOCK_ROOT/ipt4/nat" | cut -d: -f1)
if [ -n "$vipidx" ] && [ -n "$dnsidx" ] && [ -n "$pfidx" ] && [ "$vipidx" -lt "$dnsidx" ] && [ "$dnsidx" -lt "$pfidx" ]; then
  t_ok "PREROUTING 钩子顺序：VIP_PRE < DNS < PFWD ($vipidx < $dnsidx < $pfidx)"
else
  t_bad "PREROUTING 钩子顺序不对 (vip=$vipidx dns=$dnsidx pf=$pfidx)"
fi
R=$($STATE get "$AH_STATE_DIR/netctl.json" status)
t_eq "$R" "ok" "netctl.json status=ok"
t_eq "$($STATE get "$AH_STATE_DIR/netctl.json" mode)" "tun" "netctl.json mode=tun"
t_eq "$($STATE get "$AH_STATE_DIR/netctl.json" digest)" "$(printf '%s\n' "$P" | md5sum | cut -d' ' -f1)" "digest 记录与 plan 一致"
audit; t_zero $? "audit 通过（期望=现状）"

# 幂等：再次 reconcile 不再调用 restore
before=$(grep -c 'iptables-restore' "$MOCK_ROOT/calls.log")
reconcile
after=$(grep -c 'iptables-restore' "$MOCK_ROOT/calls.log")
t_eq "$before" "$after" "第二次 reconcile 幂等（不再调用 iptables-restore）"
audit; t_zero $? "幂等后 audit 仍通过"

# ============================================================ 3. 漂移自愈
echo "== 3. 漂移自愈 =="
echo "20450 被误删：$(grep -c '^20450:' "$MOCK_ROOT/rules4")"
awk '!/^20450:/' "$MOCK_ROOT/rules4" > "$MOCK_ROOT/rules4.x" && mv -f "$MOCK_ROOT/rules4.x" "$MOCK_ROOT/rules4"
if audit; then t_bad "删掉 20450 后 audit 应报漂移"; else t_ok "audit 发现 ip rule 漂移"; fi
reconcile
t_eq "$(grep -c '^20450:' "$MOCK_ROOT/rules4")" "1" "reconcile 补回 20450"
# 模拟系统重建 FORWARD：钩子丢失
awk '!/^-A FORWARD -j AHCTL_FWD$/' "$MOCK_ROOT/ipt4/filter" > "$MOCK_ROOT/ipt4/filter.x" && mv -f "$MOCK_ROOT/ipt4/filter.x" "$MOCK_ROOT/ipt4/filter"
if audit; then t_bad "钩子丢失后 audit 应报漂移"; else t_ok "audit 发现钩子漂移"; fi
reconcile
t_eq "$(grep -c '^-A FORWARD -j AHCTL_FWD$' "$MOCK_ROOT/ipt4/filter")" "1" "reconcile 补回 FORWARD 钩子"
audit; t_zero $? "自愈后 audit 通过"

# ============================================================ 4. fail-open：撤 20450、DNS 仍 5353（无顶层）、直连兜底
echo "== 4. fail-open =="
NET_FAILOPEN=1 NET_DNSFO=1 NET_VPN=down
write_all
P=$(plan)
t_not_contains "RULE4|20450|" "$P" "fail-open 期望里没有 20450"
t_not_contains "ROUTE4|2001|" "$P" "fail-open 期望里没有 table 2001 路由"
t_not_contains "CHAIN|4|filter|AHCTL_FWD|" "$P" "fail-open 清空 sb0 放行/DoH 规则"
t_not_contains "CHAIN|6|filter|AHCTL_FWD6|" "$P" "fail-open 清空 IPv6 阻断"
t_contains "RULE4|20500|from all iif wlan2 lookup 1022" "$P" "fail-open 保留 20500 直连兜底"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "fail-open 下客户端 DNS 仍唯一指向 5353"
t_not_contains "AHCTL_DNS_TOP" "$P" "fail-open 不再生成 AHCTL_DNS_TOP 顶层"
t_not_contains "DNAT --to-destination 192.168.1.1:5354" "$P" "fail-open 不把客户端 DNS 切到 5354"
reconcile
t_eq "$(grep -c '^20450:' "$MOCK_ROOT/rules4")" "0" "reconcile 撤掉 20450"
t_eq "$(grep -c '^20500:' "$MOCK_ROOT/rules4")" "1" "reconcile 保留 20500"
t_eq "$(grep -c '^AHCTL_FWD$' "$MOCK_ROOT/ipt4/filter")" "0" "AHCTL_FWD 中规则已清空"
t_eq "$(grep -c . "$MOCK_ROOT/route_2001")" "0" "table 2001 已 flush"
t_eq "$(grep -c 'DNAT --to-destination 192.168.1.1:5354' "$MOCK_ROOT/ipt4/nat")" "0" "fail-open 后 nat 仍无 5354 客户端规则"
t_eq "$(grep -c 'DNAT --to-destination 192.168.1.1:5353' "$MOCK_ROOT/ipt4/nat")" "2" "fail-open 后 nat 仍是两条 5353 客户端规则"
audit; t_zero $? "fail-open 后 audit 通过"

# 恢复
NET_FAILOPEN=0 NET_DNSFO=0 NET_VPN=up
write_all
reconcile
t_eq "$(grep -c '^20450:' "$MOCK_ROOT/rules4")" "1" "恢复后 20450 回来"
t_eq "$(grep -c 'DNAT --to-destination 192.168.1.1:5354' "$MOCK_ROOT/ipt4/nat")" "0" "恢复后仍无 5354 客户端规则"
audit; t_zero $? "恢复后 audit 通过"

# ============================================================ 5. VPN absent（tun 消失）：只留 DNS + 12550
echo "== 5. VPN absent =="
grep -v '^5: tun0:' "$MOCK_ROOT/links" > "$MOCK_ROOT/links.x" && mv -f "$MOCK_ROOT/links.x" "$MOCK_ROOT/links"
NET_VPN=absent NET_FAILOPEN=1 NET_DNSFO=1
write_all
P=$(plan)
t_not_contains "RULE4|20400|" "$P" "VPN absent：无 LAN 例外"
t_not_contains "RULE4|20500|" "$P" "VPN absent：无 20500"
t_contains "RULE4|12550|" "$P" "VPN absent：12550 仍在（5354 要用蜂窝）"
t_not_contains "AHCTL_DNS_TOP" "$P" "VPN absent：无旧顶层 DNS 兜底"
t_not_contains "192.168.1.1:5354" "$P" "VPN absent：不把客户端 DNS 切 5354（仍 5353）"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "VPN absent：5353 代理仍服务客户端"
reconcile
audit; t_zero $? "VPN absent 后 audit 通过"
t_eq "$(grep -c '^20400:' "$MOCK_ROOT/rules4")" "0" "VPN absent：20400 已撤"
t_eq "$(grep -c '^20500:' "$MOCK_ROOT/rules4")" "0" "VPN absent：20500 已撤"

# 恢复 tun/up
printf '5: tun0: <POINTOPOINT,MULTICAST,NOARP,UP,LOWER_UP> mtu 1500\n' >> "$MOCK_ROOT/links"
NET_VPN=up NET_FAILOPEN=0 NET_DNSFO=0
write_all; reconcile
audit; t_zero $? "恢复 tun 后 audit 通过"

# ============================================================ 6. 代理挂掉：DNS 直接走隧道 DNS
echo "== 6. 5353 代理不在 =="
DNS_ALIVE=0; write_dns
P=$(plan)
t_contains "AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 198.19.255.254:53" "$P" "代理不在：DNS 直接 DNAT 到隧道 DNS"
t_not_contains "192.168.1.1:5353" "$P" "代理不在：不再指向 5353"
t_not_contains "AHCTL_DNS_TOP" "$P" "代理不在：仍无顶层 DNS 链"
reconcile; audit; t_zero $? "代理不在时 audit 通过"
# 6b. 代理不在 + 隧道未 ready（mode=direct）+ 5354 在 → base 应急目标 5354（单层 AHCTL_DNS，无 top）
TUN_READY=0 TUN_PHASE=paused
write_all
P=$(plan)
t_not_contains "RULE4|20450|" "$P" "代理不在 + tun 未 ready：无 20450"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5354" "$P" "代理不在 + tun 未 ready：base 应急目标 5354"
t_not_contains "AHCTL_DNS_TOP" "$P" "应急 5354 仍是单层 AHCTL_DNS（无 top）"
reconcile; audit; t_zero $? "应急 5354 base 时 audit 通过"
TUN_READY=1 TUN_PHASE=up DNS_ALIVE=1; write_all; reconcile

# ============================================================ 7. tunshare 未 ready（sing-box 不在）：20500 直连、无 20450
echo "== 7. sing-box 未 ready =="
TUN_READY=0 TUN_PHASE=paused
write_all
P=$(plan)
t_not_contains "RULE4|20450|" "$P" "tun 未 ready：无 20450"
t_contains "RULE4|20500|from all iif wlan2 lookup 1022" "$P" "tun 未 ready：20500 直连兜底"
t_not_contains "CHAIN|4|filter|AHCTL_FWD|" "$P" "tun 未 ready：无 sb0 放行"
reconcile; audit; t_zero $? "tun 未 ready 时 audit 通过"
TUN_READY=1 TUN_PHASE=up; write_all; reconcile

# ============================================================ 8. 状态过期不信任
echo "== 8. 状态过期 =="
NET_FAILOPEN=0 NET_DNSFO=0 write_net
age_state net 100
P=$(NETCTL_STATE_TTL=20 $NETCTL plan)
t_not_contains "RULE4|20450|" "$P" "net.json 过期：不装 20450（保守）"
t_not_contains "AHCTL_DNS_TOP" "$P" "net.json 过期：无顶层 DNS 兜底"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "net.json 过期 + 代理活着：DNS 仍 base 5353"
t_not_contains "192.168.1.1:5354" "$P" "net.json 过期：不因 stale 把客户端 DNS 切 5354"
write_net; reconcile
# tun.json 过期同样不装 20450
age_state tun 100
P=$(NETCTL_STATE_TTL=20 $NETCTL plan)
t_not_contains "RULE4|20450|" "$P" "tun.json 过期：不装 20450"
write_tun; reconcile
# 决策器失联（net.json 过期）+ 5354 在：保守 fail-open；代理活着时 DNS 仍 5353（无 top）
echo $$ > "$WORK/cell.pid"
age_state net 100
P=$(NETCTL_STATE_TTL=20 NETCTL_CELLPID="$WORK/cell.pid" $NETCTL plan)
t_not_contains "RULE4|20450|" "$P" "决策器失联：不装 20450（保守）"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "决策器失联 + 代理活着：DNS 仍 5353"
t_not_contains "AHCTL_DNS_TOP" "$P" "决策器失联：无顶层 DNS 切换"
# 决策器失联 + 代理也不在 + 5354 在 → base 应急 5354
DNS_ALIVE=0; write_dns
P=$(NETCTL_STATE_TTL=20 NETCTL_CELLPID="$WORK/cell.pid" $NETCTL plan)
t_contains "CHAIN|4|nat|AHCTL_DNS|-i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5354" "$P" "决策器失联 + 代理不在 + 5354 在：base 应急 5354"
t_not_contains "AHCTL_DNS_TOP" "$P" "决策器失联 + 代理不在：仍是单层 AHCTL_DNS"
rm -f "$WORK/cell.pid"; DNS_ALIVE=1; write_dns; write_net; reconcile

# ============================================================ 9. 多接口（wlan2 + rndis0）
echo "== 9. 多接口 =="
{ printf '8: rndis0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n'; cat "$MOCK_ROOT/links"; } > "$MOCK_ROOT/links.x" && mv -f "$MOCK_ROOT/links.x" "$MOCK_ROOT/links"
printf 'inet 10.42.0.1/24 dev rndis0 scope global\n' >> "$MOCK_ROOT/addrs"
printf '10.42.0.0/24 dev rndis0 proto kernel scope link\n' >> "$MOCK_ROOT/routes_kernel"
printf '10.42.0.0/24 dev rndis0 proto kernel scope link src 10.42.0.1\n' >> "$MOCK_ROOT/routes_all"
write_all
P=$(plan)
t_contains "RULE4|20450|from all iif rndis0 lookup 2001" "$P" "第二接口 20450"
t_contains "RULE4|20500|from all iif rndis0 lookup 1022" "$P" "第二接口 20500"
t_contains "RULE4|20400|from all to 10.42.0.0/24 iif rndis0 lookup local_network" "$P" "第二接口 LAN 例外"
t_contains "CHAIN|4|filter|AHCTL_FWD|-i rndis0 -o sb0 -m comment --comment ahctl-fwd -j ACCEPT" "$P" "第二接口 sb0 放行"
t_contains "CHAIN|4|nat|AHCTL_DNS|-i rndis0 -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination 192.168.1.1:5353" "$P" "第二接口 DNS 劫持"
reconcile; audit; t_zero $? "多接口 reconcile 后 audit 通过"

# ============================================================ 10. VPN_SHARE=off
echo "== 10. VPN_SHARE=off =="
VPN_WANT=0; write_vpn
P=$(plan)
t_not_contains "RULE4|20450|" "$P" "want=0：无 20450"
t_not_contains "RULE4|20500|" "$P" "want=0：无 20500"
t_not_contains "RULE4|20400|" "$P" "want=0：无 LAN 例外"
t_contains "RULE4|12550|" "$P" "want=0：DNS 兜底路由仍在"
t_contains "AHCTL_DNS" "$P" "want=0：5353 代理仍服务客户端 DNS"
reconcile; audit; t_zero $? "VPN_SHARE=off 时 audit 通过"
VPN_WANT=1; write_vpn; reconcile

# ============================================================ 11. 旧规则清理
echo "== 11. cleanup-legacy =="
# 注入旧版本留下的规则（tag 与无注释 53 DNAT）以及旧 ip rule
cat >> "$MOCK_ROOT/ipt4/filter" <<'EOF'
-A FORWARD -i wlan2 -o sb0 -m comment --comment tunshare -j ACCEPT
-A FORWARD -i wlan2 -o tun0 -m comment --comment autohs-vpn -j ACCEPT
EOF
cat >> "$MOCK_ROOT/ipt4/nat" <<'EOF'
-A PREROUTING -i wlan2 -p udp -m udp --dport 53 -j DNAT --to-destination 192.168.1.1:5353
-A PREROUTING -i wlan2 -p tcp -m tcp --dport 53 -m comment --comment autohs-vpn -j DNAT --to-destination 192.168.1.1:5353
-A PREROUTING -j AHCTL_DNS_TOP
-N AHCTL_DNS_TOP
-A AHCTL_DNS_TOP -i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-fb -j DNAT --to-destination 192.168.1.1:5354
EOF
cat >> "$MOCK_ROOT/ipt6/filter" <<'EOF'
-A FORWARD -i wlan2 -m comment --comment autohs-vpn -j REJECT --reject-with icmp6-adm-prohibited
EOF
cat >> "$MOCK_ROOT/rules4" <<'EOF'
20400:	from all to 9.9.9.0/24 iif wlan2 lookup local_network 
EOF
: > "$MOCK_ROOT/rules6"; echo "20500:	from all iif wlan2 lookup tun0 " >> "$MOCK_ROOT/rules6"
$NETCTL cleanup-legacy
t_not_contains "--comment tunshare" "$(cat "$MOCK_ROOT/ipt4/filter")" "旧 tunshare 规则已清"
t_not_contains "--comment autohs-vpn" "$(cat "$MOCK_ROOT/ipt4/filter")" "旧 autohs-vpn 规则已清"
t_eq "$(grep -E '^-A PREROUTING .*--dport 53 .*-j DNAT' "$MOCK_ROOT/ipt4/nat" | grep -vc -- '--comment ')" "0" "旧无注释 53 DNAT 已清"
t_not_contains "AHCTL_DNS_TOP" "$(cat "$MOCK_ROOT/ipt4/nat")" "旧 AHCTL_DNS_TOP 钩子/链已清（1.77→1.78）"
t_not_contains "192.168.1.1:5354" "$(cat "$MOCK_ROOT/ipt4/nat")" "旧顶层 5354 DNAT 已清"
t_contains "-A AHCTL_DNS -i wlan2" "$(cat "$MOCK_ROOT/ipt4/nat")" "cleanup 不碰 netctl 自己的 DNS 链"
t_not_contains "--comment autohs-vpn" "$(cat "$MOCK_ROOT/ipt6/filter")" "旧 IPv6 阻断已清"
t_not_contains "9.9.9.0/24" "$(cat "$MOCK_ROOT/rules4")" "旧 ip rule 已清"
t_eq "$(grep -c . "$MOCK_ROOT/rules6")" "0" "旧 ip -6 rule 已清"
t_contains "AHCTL_FWD" "$(cat "$MOCK_ROOT/ipt4/filter")" "cleanup 不碰 netctl 自己的链/钩子"
reconcile; audit; t_zero $? "cleanup 后 reconcile + audit 通过"

# 11b. 未跑 cleanup-legacy 的升级：audit 报旧顶层漂移；reconcile 自动清掉钩子/链
cat >> "$MOCK_ROOT/ipt4/nat" <<'EOF'
-A PREROUTING -j AHCTL_DNS_TOP
-N AHCTL_DNS_TOP
-A AHCTL_DNS_TOP -i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-fb -j DNAT --to-destination 192.168.1.1:5354
EOF
if audit; then t_bad "旧 AHCTL_DNS_TOP 存在时 audit 应报漂移"; else t_ok "audit 发现旧 AHCTL_DNS_TOP 漂移"; fi
reconcile
t_not_contains "AHCTL_DNS_TOP" "$(cat "$MOCK_ROOT/ipt4/nat")" "reconcile 自动清掉旧 AHCTL_DNS_TOP 钩子/链"
t_not_contains "192.168.1.1:5354" "$(cat "$MOCK_ROOT/ipt4/nat")" "reconcile 自动清掉旧顶层 5354 DNAT"
audit; t_zero $? "自动清旧顶层后 audit 通过"

# ============================================================ 12. flush
echo "== 12. flush =="
cat >> "$MOCK_ROOT/ipt4/nat" <<'EOF'
-A PREROUTING -j AHCTL_DNS_TOP
-N AHCTL_DNS_TOP
-A AHCTL_DNS_TOP -i wlan2 -p udp -m udp --dport 53 -m comment --comment ahctl-fb -j DNAT --to-destination 192.168.1.1:5354
EOF
$NETCTL flush
t_not_contains "AHCTL_" "$(cat "$MOCK_ROOT/ipt4/filter")" "flush 移除 filter 钩子/链"
t_not_contains "AHCTL_" "$(cat "$MOCK_ROOT/ipt4/nat")" "flush 移除 nat 钩子/链"
t_not_contains "AHCTL_DNS_TOP" "$(cat "$MOCK_ROOT/ipt4/nat")" "flush 也清掉旧 AHCTL_DNS_TOP（经 cleanup-legacy）"
t_not_contains "AHCTL_" "$(cat "$MOCK_ROOT/ipt4/mangle")" "flush 移除 mangle 钩子/链"
t_eq "$(ip -4 rule show | grep -cE '^(12500|12550|20400|20450|20500):')" "0" "flush 移除全部受管 ip rule"
t_eq "$(grep -c . "$MOCK_ROOT/route_2001")" "0" "flush 清空 table 2001"
t_contains "-A FORWARD -i wlan2 -j AH_PAUSE" "$(cat "$MOCK_ROOT/ipt4/filter")" "flush 不碰客户端管控链"

t_summary
