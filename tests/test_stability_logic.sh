#!/system/bin/sh
# tests/test_stability_logic.sh —— stabilityd 里两段纯逻辑的离线测试：
#   1) dns_answer_ok：DNS 探针要「答对」，不是「有响应」
#   2) probe_path：客户端视角路径分类（relay / direct / weak）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_stab.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mock/ipt4" "$WORK/mock/ipt6" "$WORK/state"
trap 'rm -rf "$WORK"' EXIT INT TERM

export MOCK_ROOT="$WORK/mock"
export AH_STATE_DIR="$WORK/state"
export NL_RT_TABLES="$WORK/mock/rt_tables"
export PATH="$ROOT/tests/mockbin:$PATH"

# 从 stabilityd.sh 里抠出纯函数（脚本本身会进主循环，不能直接 source）
eval "$(sed -n '/^dns_answer_ok()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
eval "$(sed -n '/^probe_path()/,/^}/p' "$ROOT/tools/stabilityd.sh")"
. "$ROOT/tools/netlib.sh"

# ---------- 1. dns_answer_ok ----------
DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"
if dns_answer_ok "1.0.0.1
1.1.1.1"; then t_ok "正确 A 记录（1.1.1.1/1.0.0.1）→ ok"; else t_bad "正确 A 记录应通过"; fi
if dns_answer_ok "1.1.1.1"; then t_ok "单个期望地址 → ok"; else t_bad "单个期望地址应通过"; fi
if dns_answer_ok "157.240.7.20"; then t_bad "被投毒地址（157.240.7.20，5354 对 google 的真实返回）不应通过"; else t_ok "被投毒地址 → fail"; fi
if dns_answer_ok ";; communications error to 192.168.1.1#5353: timed out"; then t_bad "dig 错误文本不应被当成解析结果"; else t_ok "dig 错误文本 → fail"; fi
if dns_answer_ok ""; then t_bad "空输出应 fail"; else t_ok "空输出 → fail"; fi
if dns_answer_ok "192.168.1.1"; then t_bad "私有地址不应算有效公网解析"; else t_ok "私有地址 → fail"; fi
if dns_answer_ok "8.8.8.8"; then t_bad "与期望不符的地址应 fail（答错）"; else t_ok "答案与期望不符 → fail（答错）"; fi
DNS_PROBE_EXPECT=""
if dns_answer_ok "8.8.8.8"; then t_ok "未设期望时任意公网 A → ok"; else t_bad "未设期望时任意公网 A 应通过"; fi
if dns_answer_ok "127.0.0.1"; then t_bad "未设期望时回环地址仍应 fail"; else t_ok "回环地址 → fail"; fi
DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"

# ---------- 2. probe_path ----------
seed() { # $1 = rules4 内容, $2 = route_2001 内容
  cat > "$WORK/mock/links" <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
6: sb0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1340
7: rmnet_data1: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
EOF
  cat > "$WORK/mock/addrs" <<'EOF'
inet 10.133.16.138/24 dev wlan2 scope global
inet 192.168.1.1/24 dev wlan2 scope global secondary
inet 10.151.194.187/29 dev rmnet_data1 scope global
inet 172.19.0.1/30 dev sb0 scope global
EOF
  cat > "$WORK/mock/neigh" <<'EOF'
10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE
EOF
  cat > "$WORK/mock/routes_all" <<'EOF'
default dev rmnet_data1 table rmnet_data1 proto static
10.133.16.0/24 dev wlan2 proto kernel scope link src 10.133.16.138
192.168.1.0/24 dev wlan2 proto kernel scope link src 192.168.1.1
EOF
  printf '97 local_network\n1022 rmnet_data1\n' > "$WORK/mock/rt_tables"
  printf '%s\n' "$1" > "$WORK/mock/rules4"
  printf '%s\n' "$2" > "$WORK/mock/route_2001"
  NL_LOADED=0
}
run_probe() { # $1=HEALTH $2=TUN_READY $3=LATCH
  HEALTH_STATE="$1"; P_TUN_READY="$2"; FAILOPEN_LATCH="$3"
  IFACES=wlan2; PATH_TS=0; PATH_FAILS=0; PATH_OK=1; CLIENT_PATH=unknown; CLIENT_SRC=""; PATH_WHY=""
  nl_refresh
  probe_path
  printf '%s|%s|%s|%s' "$CLIENT_PATH" "$PATH_OK" "$PATH_FAILS" "$CLIENT_SRC"
}

# a) 期望 relay，20450 在，路由 dev sb0 → relay/ok
seed "20450:	from all iif wlan2 lookup 2001 " "0.0.0.0/1 dev sb0 scope link
128.0.0.0/1 dev sb0 scope link"
t_eq "$(run_probe up 1 0)" "relay|1|0|10.133.16.207" "路径：期望 relay + 20450 + dev sb0 → relay ok"

# b) 期望 relay，但 20450 不在（只走直连表）→ weak，path_fails++
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe up 1 0)" "weak|0|1|10.133.16.207" "路径：期望 relay 但 20450 缺失 → weak（fail_open 触发源）"

# c) 期望 direct（latch=1），20500 直连、无 20450 → direct/ok
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe up 1 1)" "direct|1|0|10.133.16.207" "路径：期望 direct + 20500 直连 → direct ok"

# d) 期望 direct，但 20450 还在 + 路由仍 sb0 → weak（该撤没撤）
seed "20450:	from all iif wlan2 lookup 2001
20500:	from all iif wlan2 lookup rmnet_data1 " "0.0.0.0/1 dev sb0 scope link"
t_eq "$(run_probe up 1 1)" "weak|0|1|10.133.16.207" "路径：期望 direct 但 20450 还在 → weak"

# e) fail-open 时 vpn=absent：direct 正常
seed "20500:	from all iif wlan2 lookup rmnet_data1 " ""
t_eq "$(run_probe absent 1 1)" "direct|1|0|10.133.16.207" "路径：VPN absent + fail-open → direct ok"

t_summary
