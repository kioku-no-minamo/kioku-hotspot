#!/system/bin/sh
# tests/test_drill_static.sh —— tools/drill.sh 的静态/CLI 冒烟（不碰设备、不需要 root）
#
# 覆盖：sh -n；--list 可在无设备环境运行并列出全部 9 个场景；无 --yes 一律拒绝并打印列表；
#       wrapper 是薄包装；阈值变量/倍率；关键安全原语存在；不存在 killall。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
SELF_SH=${AH_TEST_SH:-$(command -v sh)}

. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_drill.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

DRILL="$ROOT/tools/drill.sh"
WRAP="$ROOT/tools/stability-test.sh"
NO_STATE="$WORK/no-such-state"

"$SELF_SH" -n "$DRILL" > "$WORK/syn.out" 2>&1
t_zero $? "drill.sh sh -n 通过"
"$SELF_SH" -n "$WRAP" > "$WORK/syn2.out" 2>&1
t_zero $? "stability-test.sh sh -n 通过"

# ---- --list：不读 AH_STATE_DIR、不需要 root/设备 ----
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" --list > "$WORK/list.out" 2>&1
t_zero $? "--list 退出 0（无设备也可用）"
LIST=$(cat "$WORK/list.out")
for _id in dns-freeze singbox-kill tunshare-kill stabilityd-kill stabilityd-freeze vpn-absent rule-drift rule-drift-hook manifest-check; do
  t_contains "$_id" "$LIST" "--list 含场景 $_id"
done
t_contains "破坏性" "$LIST" "--list 标注破坏性"
t_contains "是(VPN)" "$LIST" "--list 标注 vpn-absent 动真实 VPN"
t_contains "目标" "$LIST" "--list 显示断言目标阈值"
t_contains "重启恢复≤5s" "$LIST" "--list dns-freeze 目标默认 ≤5s（1.79 冻结看门狗；实测 0.9–2.3s）"
t_contains "fail-open≤25s" "$LIST" "--list stabilityd-freeze 目标 ≤25s"
t_contains "自愈≤12s" "$LIST" "--list rule-drift 目标 ≤12s"

# ---- 无 --yes：拒绝并打印列表；不能进入设备预检/注入 ----
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" > "$WORK/noargs.out" 2>&1
t_nonzero $? "无参数（无 --yes）必须拒绝"
NOARGS=$(cat "$WORK/noargs.out")
t_contains "拒绝运行" "$NOARGS" "拒绝时说明原因"
t_contains "dns-freeze" "$NOARGS" "拒绝时打印场景列表"
t_not_contains "状态目录不存在" "$NOARGS" "拒绝时未进入设备预检"
t_not_contains "注入前基线检查" "$NOARGS" "拒绝时未进入基线预检"

AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" dns-freeze > "$WORK/noyes.out" 2>&1
t_nonzero $? "指定场景但无 --yes 也必须拒绝"
t_contains "拒绝运行" "$(cat "$WORK/noyes.out")" "指定场景拒绝提示"

AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" --yes no-such-scenario > "$WORK/bad.out" 2>&1
t_nonzero $? "未知场景返回非 0"
t_contains "未知场景" "$(cat "$WORK/bad.out")" "未知场景报错"

# ---- 阈值倍率 ----
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=2 "$SELF_SH" "$DRILL" --list > "$WORK/list2.out" 2>&1
t_zero $? "DRILL_SCALE=2 --list 退出 0"
LIST2=$(cat "$WORK/list2.out")
t_contains "DRILL_SCALE=2" "$LIST2" "列表显示倍率"
t_contains "重启恢复≤10s" "$LIST2" "DRILL_SCALE=2 放大 dns-freeze 目标"

AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" --list --scale 2 > "$WORK/list3.out" 2>&1
t_zero $? "--scale 2 --list 退出 0"
t_contains "重启恢复≤10s" "$(cat "$WORK/list3.out")" "--scale 2 放大目标"
t_contains "DRILL_SCALE=2" "$(cat "$WORK/list3.out")" "--scale 2 列表显示倍率"

AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" --list --scale 0 > "$WORK/badscale.out" 2>&1
t_nonzero $? "--scale 0 拒绝"
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$DRILL" --list --client 999.1.1.1 > "$WORK/badip.out" 2>&1
t_nonzero $? "--client 非 IPv4 拒绝"
t_contains "不是合法 IPv4" "$(cat "$WORK/badip.out")" "--client 错误提示"

# ---- stability-test.sh 兼容包装 ----
WSRC=$(cat "$WRAP")
t_contains 'exec sh "$MODDIR/tools/drill.sh" "$@"' "$WSRC" "wrapper exec drill.sh 并透传参数"
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$WRAP" > "$WORK/wrap.out" 2>&1
t_nonzero $? "wrapper 无 --yes 也拒绝"
t_contains "dns-freeze" "$(cat "$WORK/wrap.out")" "wrapper 拒绝时打印场景列表"
AH_STATE_DIR="$NO_STATE" DRILL_SCALE=1 "$SELF_SH" "$WRAP" --list > "$WORK/wraplist.out" 2>&1
t_zero $? "wrapper --list 退出 0"
t_contains "stabilityd-freeze" "$(cat "$WORK/wraplist.out")" "wrapper --list 输出场景"

# ---- 源码静态安全/契约检查 ----
SRC=$(cat "$DRILL")
t_contains "trap 'final_exit \$?' 0" "$SRC" "注册 EXIT trap 清理入口"
t_contains "trap '' 0 1 2 15" "$SRC" "清理时屏蔽重复信号/重入"
t_contains "trap 'exit 130' 2" "$SRC" "INT trap 走 exit → EXIT 清理"
t_contains "trap 'exit 143' 15" "$SRC" "TERM trap 走 exit → EXIT 清理"
t_contains "UNDO_STOPPED" "$SRC" "跟踪被冻结待 CONT 的 pid"
t_contains "UNDO_LINK" "$SRC" "跟踪被 down 的 VPN 接口"
t_contains "kill -CONT" "$SRC" "恢复冻结用 kill -CONT"
t_contains "ip link set \"\$vif\" down" "$SRC" "vpn-absent 用 ip link set down"
t_contains "ip link set \"\$v\" up" "$SRC" "restore_link 用 ip link set up"
t_contains "reconcile --force" "$SRC" "清理时 netctl reconcile --force"
t_contains "state_events_legacy" "$SRC" "使用 state_events_legacy"
t_contains "state_get" "$SRC" "使用 state.sh state_get"
t_contains "nl_client_src" "$SRC" "使用 netlib nl_client_src"
t_contains "nl_share_ifaces" "$SRC" "使用 netlib nl_share_ifaces"
t_contains "nl_tun_iface" "$SRC" "使用 netlib nl_tun_iface"
t_contains "dns_top_absent" "$SRC" "drill 断言旧 AHCTL_DNS_TOP 顶层不存在（单解析器）"
t_not_contains "dns_top_fallback_client_ok" "$SRC" "drill 不再有 5354 顶层兜底断言"
t_contains "dns5353_restarted" "$SRC" "dns-freeze 断言 watchdog 重启 5353（新 pid）"
t_contains "AHCTL_DNS" "$SRC" "client_dns 解析 AHCTL_DNS（唯一客户端目标）"
t_contains "T_DNS_FAILOPEN" "$SRC" "singbox/tunshare 的 DNS 恢复有独立阈值"
t_contains "--to-destination" "$SRC" "从 DNAT 规则提取目标"
t_contains "+time=1 +tries=1 +short" "$SRC" "dig 参数按规格"
t_contains "curl -4 -sS -o /dev/null" "$SRC" "client_http 用 curl 取 http_code"
t_contains "--max-time 5" "$SRC" "curl 5s 上限"
# client_http_ok 的非 2xx/3xx/401/403/404 路径必须以 return 1 结束（不能被 000 骗过）
HTTP_FN=$(awk '/^client_http_ok\(\)/ { f = 1 } f { print } f && /^}/ { exit }' "$DRILL")
t_contains "return 1" "$HTTP_FN" "client_http_ok 失败路径 return 1"
t_contains "401|403|404" "$HTTP_FN" "client_http_ok 接受 401/403/404"
t_contains "3[0-9][0-9]" "$HTTP_FN" "client_http_ok 接受 3xx"
t_contains "--client" "$SRC" "--client IP 覆盖"
t_contains "supervisor_running" "$SRC" "supervisor 缺失时 skip 而非盲目 kill"
t_contains "starttime" "$SRC" "pid 校验用 starttime"
t_contains "/proc/\$1/cmdline" "$SRC" "pid 校验用 /proc/<pid>/cmdline"

case "$SRC" in
  *killall*) t_bad "drill.sh 不应包含 killall" ;;
  *) t_ok "drill.sh 无 killall（不再按名字杀 sing-box）" ;;
esac
case "$SRC" in
  *"pkill"*) t_bad "drill.sh 不应包含 pkill" ;;
  *) t_ok "drill.sh 无 pkill" ;;
esac
case "$SRC" in
  *"python"*|*"jq "*|*"node "*) t_bad "drill.sh 不应依赖 python/jq/node" ;;
  *) t_ok "drill.sh 不依赖 python/jq/node" ;;
esac

t_summary
