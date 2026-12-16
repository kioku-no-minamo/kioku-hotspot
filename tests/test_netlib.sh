#!/system/bin/sh
# tests/test_netlib.sh —— 共享探测的回归：特别是 VPN 拆分默认路由（Astrill 0/1 + 128/2 + 192/3）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_netlib.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mock"
trap 'rm -rf "$WORK"' EXIT INT TERM
export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export NL_RT_TABLES="$WORK/mock/rt_tables"
export PATH="$ROOT/tests/mockbin:$PATH"
. "$ROOT/tools/netlib.sh"

cat > "$MOCK_ROOT/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
5: tun0: <POINTOPOINT,MULTICAST,NOARP,UP,LOWER_UP> mtu 1500
6: sb0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1340
7: rmnet_data1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
8: rndis0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
EOF
cat > "$MOCK_ROOT/addrs" <<'EOF'
inet 10.133.16.138/24 dev wlan2 scope global
inet 192.168.1.1/24 dev wlan2 scope global secondary
inet 10.42.0.5/29 dev rndis0 scope global
inet 10.151.194.187/29 dev rmnet_data1 scope global
inet 198.19.255.253/30 dev tun0 scope global
inet 172.19.0.1/30 dev sb0 scope global
EOF
printf '97 local_network\n1022 rmnet_data1\n1052 tun0\n' > "$MOCK_ROOT/rt_tables"

# 1) Astrill 拆分默认路由：0.0.0.0/1 + 128.0.0.0/2 + 192.0.0.0/3（2026-12-17 实机形状）
cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
0.0.0.0/1 dev tun0 table tun0 proto static scope link
128.0.0.0/2 dev tun0 table tun0 proto static scope link
192.0.0.0/3 dev tun0 table tun0 proto static scope link
198.19.255.252/30 dev tun0 table tun0 proto static scope link
10.133.16.0/24 dev wlan2 proto kernel scope link src 10.133.16.138
192.168.1.0/24 dev wlan2 proto kernel scope link src 192.168.1.1
10.42.0.0/29 dev rndis0 proto kernel scope link src 10.42.0.5
EOF
nl_refresh
t_eq "$(nl_tun_iface)" "tun0" "Astrill 拆分路由（0/1+128/2+192/3）→ 找到 tun0"
t_eq "$(nl_tun_table tun0)" "tun0" "拆分路由 → 表名 tun0"
t_eq "$(nl_direct_tbl)" "rmnet_data1" "直连表 = rmnet_data1（不被 tun0 抢）"
t_eq "$(nl_cell_iface)" "rmnet_data1" "蜂窝接口 = rmnet_data1"
t_eq "$(nl_lans rndis0)" "10.42.0.0/29" "/29 网段按真实前缀算网络地址（不假设 /24）"
t_eq "$(nl_share_ifaces)" "wlan2 rndis0" "共享接口 = AP + USB"

# 2) 普通 default dev wg0
cat > "$MOCK_ROOT/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
9: wg0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420
EOF
cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
default dev wg0 table wg0 proto static
EOF
nl_refresh
t_eq "$(nl_tun_iface)" "wg0" "default dev wg0 → wg0"
t_eq "$(nl_tun_table wg0)" "wg0" "默认路由表 wg0"

# 3) 没有 tun → 空
cat > "$MOCK_ROOT/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
EOF
nl_refresh
t_eq "$(nl_tun_iface)" "" "没有隧道 → nl_tun_iface 为空"
t_eq "$(nl_tun_table '')" "" "没有隧道表 → 空"

t_summary
