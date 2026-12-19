#!/system/bin/sh
# tests/test_ownership.sh —— docs/28 所有权矩阵的静态门禁（docs/29 §5.1 收尾）
#
# 第二轮把 portfwd / VIP 收进了 netctl；1.92 起 clients.sh 正常路径也改为
# clients.json 意图 + netctl reconcile（保留旧版直写作为降级，因此仍在 writer 白名单内）：
#   - netctl.sh                     唯一核心策略 writer（AHCTL_* / 受管 pref / table 2001 / 功能组）
#   - clients.sh                    客户端访问控制（正常路径只写 clients.json；直写仅限 legacy 降级区块）
#   - daemon.sh / forceap.sh        LAN plumbing：local_network 路由 + TERMUX_SSHD 白名单
#   - diy.sh                        人工应急 AP：正常路径只写 diy.json（AH_DIY_* 由 netctl 生成）；
#                                   直写仅限 legacy 降级区块 + 未协议化的 TERMUX_SSHD/local_network
#   - drill.sh                      故障注入（故意删/改规则后恢复；由 test_drill_static 另行约束）
#   - probe-fail-drill.sh           受控 probe 失败演练：只加/删 OUTPUT -o lo udp/5353 + 固定 comment（1.97；由 test_probe_fail_drill 约束）
#   - uninstall.sh                  仅 netctl 缺失时的旧版回退清理（≤3 行）+ netctl.sh flush
# 这个测试防止以后又冒出新 writer，或 fence 被破坏（比如 netctl 误删 AH_CLIENTS / TERMUX_SSHD）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

# 输出该文件里「真正的写操作」行：FNR:原始行（去掉注释后）。
# 关键：只看命令段 —— 管道/分号/&&/|| 之后的内容不算这条命令的参数
# （否则 `iptables -S X | grep -F ...` 会被误判成 iptables -F）。
WH_AWK='
    {
      line = $0; seg = line
      sub(/\|.*/, "", seg); sub(/;.*/, "", seg); sub(/&&.*/, "", seg); sub(/\|\|.*/, "", seg)
      hit = 0
      if (seg ~ /(^|[[:space:]])(iptables|ip6tables)[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/) hit = 1
      if (seg ~ /(^|[[:space:]])ip([[:space:]]+-[46])?[[:space:]]+rule[[:space:]]+(add|del)([[:space:]]|$)/) hit = 1
      if (seg ~ /(^|[[:space:]])ip([[:space:]]+-[46])?[[:space:]]+route[[:space:]]+(replace|flush|add|del)([[:space:]]|$)/) hit = 1
      if (hit) print FNR ": " line
    }'
write_hits() { # file
  sed 's/#.*$//' "$1" 2>/dev/null | awk "$WH_AWK"
}

# ---- 1) 已迁移的核心 + 功能组 owner：不允许任何内核策略写入 ----------------------------
migrated="vpnshare.sh tunshare.sh tools/stabilityd.sh tools/netmon.sh tools/netwatch.sh tools/vipmap.sh tools/portfwd.sh"
for f in $migrated; do
  h=$(write_hits "$ROOT/$f" | head -2)
  if [ -z "$h" ]; then t_ok "$f: 无直接 iptables/ip rule/ip route 写入"; else t_bad "$f: 仍在写内核策略 → $(printf '%s' "$h" | head -1)"; fi
done
t_file "$ROOT/tools/vipmap.sh" "vipmap.sh 存在"
t_file "$ROOT/tools/portfwd.sh" "portfwd.sh 存在"
t_contains "vip.json" "$(cat "$ROOT/tools/vipmap.sh" 2>/dev/null)" "vipmap.sh 写 vip.json 意图"
t_contains "portfwd.json" "$(cat "$ROOT/tools/portfwd.sh" 2>/dev/null)" "portfwd.sh 写 portfwd.json 意图"

# ---- 2) 剩余 writer 白名单：只允许这 8 个文件（多一个都要先想清楚 ownership）-------
expected="daemon.sh tools/clients.sh tools/diy.sh tools/drill.sh tools/forceap.sh tools/netctl.sh tools/probe-fail-drill.sh uninstall.sh"
actual=""
for f in $(cd "$ROOT" && find . -name '*.sh' -not -path './tests/*' -not -path './legacy/*' -not -path './webui/*' -not -path './.git/*' | sed 's#^\./##' | sort); do
  if [ -n "$(write_hits "$ROOT/$f" | head -1)" ]; then actual="$actual $f"; fi
done
actual=$(printf '%s\n' $actual | sort | tr '\n' ' ' | sed 's/ *$//')
expected_s=$(printf '%s\n' $expected | sort | tr '\n' ' ' | sed 's/ *$//')
t_eq "$actual" "$expected_s" "writer 白名单=8 个（其余脚本均已收口）"

# ---- 3) clients.sh 只碰自己的客户端管控链（netctl 的锚点） -------------------------
cl=$(sed 's/#.*$//' "$ROOT/tools/clients.sh" 2>/dev/null)
t_not_contains "AHCTL_" "$cl" "clients.sh 不引用 netctl 的链"
t_not_contains "table 2001" "$cl" "clients.sh 不碰 table 2001"
t_not_contains "ip rule" "$cl" "clients.sh 不写 ip rule"
t_not_contains "ip route" "$cl" "clients.sh 不写 ip route"
cl_bad=$(printf '%s\n' "$cl" | awk '
  { seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg)
    if (seg ~ /(^|[[:space:]])iptables[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/) {
      if (seg !~ /\$CHAIN|\$PAUSE_CHAIN|\$NAT_CHAIN|AH_CLIENTS|AH_PAUSE|AH_PORTAL/) print FNR
    } }' | head -3)
t_eq "$cl_bad" "" "clients.sh 的 iptables 写入只针对 AH_CLIENTS/AH_PAUSE/AH_PORTAL"
t_contains "AH_CLIENTS" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 仍把 AH_CLIENTS 当锚点/兼容"
# clients.sh 的直接 iptables 写必须全部落在 legacy 降级区块（其余走 clients.json → netctl）
cl_all=$(write_hits "$ROOT/tools/clients.sh" | wc -l | tr -d ' ')
cl_fb=$(sed -n '/^# >>> clients legacy direct-write fallback/,/^# <<< clients legacy direct-write fallback/p' "$ROOT/tools/clients.sh" 2>/dev/null \
  | sed 's/#.*$//' | awk "$WH_AWK" | wc -l | tr -d ' ')
if [ "${cl_fb:-0}" -gt 0 ] && [ "$cl_all" = "$cl_fb" ]; then
  t_ok "clients.sh 直接写只在 legacy 降级区块（$cl_fb 行），正常路径走 clients.json"
else
  t_bad "clients.sh 有 legacy 区块外的直接写（all=${cl_all:-0} fallback=${cl_fb:-0}）"
fi
t_contains "clients.json" "$(cat "$ROOT/tools/clients.sh" 2>/dev/null)" "clients.sh 写 clients.json 意图"
t_contains "netctl.sh" "$(cat "$ROOT/tools/clients.sh" 2>/dev/null)" "clients.sh 调用 netctl"
t_contains "reconcile" "$(cat "$ROOT/tools/clients.sh" 2>/dev/null)" "clients.sh 调 netctl reconcile"
t_contains "AH_CLIENTS_LEGACY" "$(cat "$ROOT/tools/clients.sh" 2>/dev/null)" "clients.sh 保留 legacy 降级开关"

# ---- 4) daemon.sh / forceap.sh：只写 local_network 路由 + TERMUX_SSHD 白名单 ----------
for f in daemon.sh tools/forceap.sh; do
  c=$(sed 's/#.*$//' "$ROOT/$f" 2>/dev/null)
  t_not_contains "AHCTL_" "$c" "$f 不引用 netctl 的 AHCTL 链"
  t_not_contains "table 2001" "$c" "$f 不碰 table 2001"
  t_not_contains "ip rule" "$c" "$f 不写 ip rule"
  ipt_bad=$(printf '%s\n' "$c" | awk '
    { seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg)
      if (seg ~ /(^|[[:space:]])iptables[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/) {
        if (seg !~ /TERMUX_SSHD/) print FNR
      } }' | head -3)
  t_eq "$ipt_bad" "" "$f 的 iptables 写入只限 TERMUX_SSHD"
  rt_bad=$(printf '%s\n' "$c" | awk '
    { seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg)
      if (seg ~ /(^|[[:space:]])ip([[:space:]]+-[46])?[[:space:]]+route[[:space:]]+(replace|flush|add|del)([[:space:]]|$)/ && seg !~ /local_network/) print FNR
    }' | head -3)
  t_eq "$rt_bad" "" "$f 的 ip route 写入只限 local_network 表"
done

# ---- 5) diy.sh：正常路径写 diy.json + netctl；直接写只限 legacy 区块 / TERMUX_SSHD / local_network ----
diy_raw="$ROOT/tools/diy.sh"
diy=$(sed 's/#.*$//' "$diy_raw" 2>/dev/null)
t_not_contains "AHCTL_" "$diy" "diy.sh 不引用 netctl 的 AHCTL 链"
t_not_contains "table 2001" "$diy" "diy.sh 不碰 table 2001"
t_not_contains "ip rule" "$diy" "diy.sh 不写 ip rule"
diy_ls=$(grep -n '^# >>> diy legacy direct-write fallback' "$diy_raw" 2>/dev/null | head -1 | cut -d: -f1)
diy_le=$(grep -n '^# <<< diy legacy direct-write fallback' "$diy_raw" 2>/dev/null | head -1 | cut -d: -f1)
if [ -n "$diy_ls" ] && [ -n "$diy_le" ] && [ "$diy_ls" -lt "$diy_le" ]; then
  t_ok "diy.sh 有 legacy 直写区块标记（$diy_ls..$diy_le）"
else
  t_bad "diy.sh 缺 legacy 直写区块标记"
fi
diy_fb=$(sed -n '/^# >>> diy legacy direct-write fallback/,/^# <<< diy legacy direct-write fallback/p' "$diy_raw" 2>/dev/null \
  | sed 's/#.*$//' | awk "$WH_AWK" | wc -l | tr -d ' ')
if [ "${diy_fb:-0}" -gt 0 ]; then
  t_ok "diy.sh legacy 区块保留旧直写（$diy_fb 行，降级路径）"
else
  t_bad "diy.sh legacy 区块没有直写（降级失效）"
fi
diy_bad=$(sed 's/#.*$//' "$diy_raw" | awk -v s="${diy_ls:-0}" -v e="${diy_le:-0}" '
  { if (FNR > s && FNR < e) next
    seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg); sub(/&&.*/, "", seg); sub(/\|\|.*/, "", seg)
    if (seg ~ /(^|[[:space:]])iptables[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/ && seg !~ /TERMUX_SSHD/) print FNR ": " $0
    if (seg ~ /ip([[:space:]]+-[46])?[[:space:]]+route[[:space:]]+(replace|flush|add|del)([[:space:]]|$)/ && seg !~ /local_network/) print FNR ": " $0
  }' | head -3)
t_eq "$diy_bad" "" "diy.sh 直接写只在 legacy 区块或 TERMUX_SSHD/local_network"
t_contains "TERMUX_SSHD" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 仍直接写 TERMUX_SSHD 白名单"
t_contains "table local_network" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 仍直接写 local_network 路由"
t_contains "diy.json" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 写 diy.json 意图"
t_contains "netctl.sh" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 调用 netctl"
t_contains "reconcile" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 调 netctl reconcile"
t_contains "AH_DIY_LEGACY" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 保留 legacy 降级开关"
t_contains "nc_diy_protocol" "$(cat "$diy_raw" 2>/dev/null)" "diy.sh 探测 netctl 的 diy 协议标记"

# ---- 6) uninstall.sh：优先 netctl flush；直接写只允许旧版回退的 3 行（缺 netctl 时）---
un=$(sed 's/#.*$//' "$ROOT/uninstall.sh" 2>/dev/null)
t_contains "netctl.sh\" flush" "$(cat "$ROOT/uninstall.sh" 2>/dev/null)" "uninstall 调用 netctl.sh flush"
un_n=$(write_hits "$ROOT/uninstall.sh" | wc -l | tr -d ' ')
if [ "${un_n:-0}" -le 3 ]; then t_ok "uninstall 直接写 ≤3 行（仅 netctl 缺失回退）"; else t_bad "uninstall 直接写 $un_n 行（应仅 netctl 缺失回退）"; fi
un_bad=$(write_hits "$ROOT/uninstall.sh" | grep -vE 'pref 20450|table 2001|pref 12550|^[0-9]+: *done' | head -2)
t_eq "$un_bad" "" "uninstall 的残留直接写仅限旧 20450/2001/12550 回退"

# ---- 7) netctl 接管客户端 + diy 防火墙链；仍不碰外部 owner（TERMUX_SSHD / local_network） ----
nw=$(sed 's/#.*$//' "$ROOT/tools/netctl.sh" 2>/dev/null | awk '
  { seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg)
    w = 0
    if (seg ~ /(^|[[:space:]])(iptables|ip6tables)[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/) w = 1
    if (seg ~ /ip([[:space:]]+-[46])?[[:space:]]+route[[:space:]]+(replace|flush|add|del)([[:space:]]|$)/) w = 1
    if (w) print seg
  }')
t_not_contains "TERMUX_SSHD" "$nw" "netctl 写入段不碰 TERMUX_SSHD"
t_not_contains "local_network" "$nw" "netctl 写入段不碰 local_network 表路由（只读/规则引用不算）"
t_contains "clients.json" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 读取 clients.json 意图"
t_contains "nc_clients_protocol" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 声明 clients 协议标记（供 clients.sh 检测降级）"
t_contains "nc_emit_client_rules" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 有客户端规则 builder"
t_contains "AH_CLIENTS" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 AH_CLIENTS（v4+v6）"
t_contains "AH_PAUSE" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 AH_PAUSE"
t_contains "AH_PORTAL" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 AH_PORTAL"
t_contains "diy.json" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 读取 diy.json 意图"
t_contains "nc_diy_protocol" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 声明 diy 协议标记（供 diy.sh 检测降级）"
t_contains "nc_emit_diy_rules" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 有 DIY 规则 builder"
t_contains "AH_DIY_FWD" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 AH_DIY_FWD"
t_contains "AH_DIY_NAT" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 AH_DIY_NAT"

# ---- 8) 功能组意图 + schema 齐备（netctl 只从 JSON 生成 VIP/portfwd 规则）----------
for s in portfwd vip clients diy; do
  t_file "$ROOT/conf/schema/$s.schema" "conf/schema/$s.schema 存在"
done
t_contains "ahctl-vip" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 ahctl-vip 规则"
t_contains "ahctl-pfwd" "$(cat "$ROOT/tools/netctl.sh" 2>/dev/null)" "netctl 生成 ahctl-pfwd 规则"
t_contains "ahctl-vip" "$(cat "$ROOT/tools/stabilityd.sh" 2>/dev/null)" "stabilityd vip 探针识别 ahctl-vip"

t_summary
