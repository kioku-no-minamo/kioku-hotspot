#!/system/bin/sh
# tests/test_vpn_absent.sh —— 1.84 VPN 缺失策略：通知文案 + 可选 PROXY_* 保活/重拉
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_vpn.$$"
rm -rf "$WORK"; mkdir -p "$WORK/bin" "$WORK/tools" "$WORK/webroot"
trap 'rm -rf "$WORK"' EXIT INT TERM

N="$ROOT/tools/notify.sh"
K="$ROOT/tools/proxy_keepalive.sh"
S="$ROOT/tools/stabilityd.sh"
SCHEMA="$ROOT/conf/config.schema.tsv"

echo "== 1. 源码 / schema 契约 =="
t_contains 'vpn_state' "$(cat "$N")" "notify 读取 vpn_state"
t_contains 'vpn_off' "$(cat "$N")" "notify 尊重 vpn_off（用户主动关闭不告警）"
t_contains 'state=on' "$(cat "$N")" "notify 只在非 on 时提示未连接"
t_contains 'VPN 未连接' "$(cat "$N")" "中文未连接文案"
t_contains 'VPN 未接続' "$(cat "$N")" "日文未连接文案"
t_contains 'VPN disconnected' "$(cat "$N")" "英文未连接文案"
t_not_contains '| grep -q' "$(cat "$N")" "notify 无早退 grep -q 管道"
t_contains 'monkey -p "$PROXY_PKG"' "$(cat "$K")" "proxy_keepalive 支持可选 monkey 拉起"
t_contains 'PROXY_RESTART' "$(cat "$K")" "proxy_keepalive 读取 PROXY_RESTART"
t_contains '10' "$(cat "$K")" "缺失 ≥10s 才拉起"
t_contains 'PROXY_RESTART_ON_STALE' "$(cat "$S")" "stabilityd 支持假死可选重启（默认 0）"
t_contains 'am force-stop "$pkg"' "$(cat "$S")" "假死重启路径存在"
t_contains 'PROXY_KEEPALIVE	bool	0|1	0	' "$(cat "$SCHEMA")" "PROXY_KEEPALIVE 默认关闭"
t_contains 'PROXY_RESTART	bool	0|1	0	' "$(cat "$SCHEMA")" "PROXY_RESTART 默认关闭"
t_contains 'PROXY_RESTART_ON_STALE	bool	0|1	0	' "$(cat "$SCHEMA")" "PROXY_RESTART_ON_STALE 默认关闭"
t_contains 'VPN_SHARE_DNS_FALLBACK	' "$(cat "$SCHEMA")" "fail-open DNS 可配置（文档/§5）"

echo "== 2. notify 渲染：VPN 缺失提示（假 module，无设备依赖） =="
cp "$N" "$WORK/tools/notify.sh"
cat > "$WORK/tools/l10n.sh" <<'EOF'
#!/bin/sh
case "${1:-}" in
  lang) printf '%s\n' "${FAKE_LANG:-zh}" ;;
  desc) : ;;
esac
EOF
cat > "$WORK/webroot/api.sh" <<'EOF'
#!/bin/sh
cat "$FAKE_STATUS"
EOF
chmod +x "$WORK/tools/l10n.sh" "$WORK/webroot/api.sh"
cat > "$WORK/config.conf" <<'EOF'
NOTIFY=1
NOTIFY_HIDE_SYSTEM=0
EOF
cat > "$WORK/bin/pm" <<'EOF'
#!/bin/sh
[ "${1:-}" = "list" ] && [ "${2:-}" = "packages" ] && printf 'package:com.kiokunominamo.autohotspot\n'
exit 0
EOF
cat > "$WORK/bin/am" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$AM_LOG"
exit 0
EOF
cat > "$WORK/bin/cmd" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$WORK/bin/pm" "$WORK/bin/am" "$WORK/bin/cmd"

run_notify() { # $1=state $2=off $3=lang [$4=want] ; 输出 am 捕获
  local state="$1" off="$2" lang="$3" want="${4:-1}"
  : > "$WORK/am.log"
  rm -rf "$WORK/notmp"; mkdir -p "$WORK/notmp"
  if [ "$state" = missing ]; then
    printf 'alive=1\nforce=0\nap=wlan2\nclients=1\nbatt_level=80\nbatt_temp=35\nvpn_rules=0\nvpn_iface=\nvpn_off=%s\nvpn_state=\n' "$off" > "$WORK/status"
  else
    printf 'alive=1\nforce=0\nap=wlan2\nclients=1\nbatt_level=80\nbatt_temp=35\nvpn_rules=2\nvpn_iface=tun0\nvpn_off=%s\nvpn_state=want=%s state=%s tun=tun0 dns=198.19.255.254\n' "$off" "$want" "$state" > "$WORK/status"
  fi
  AM_LOG="$WORK/am.log" FAKE_LANG="$lang" FAKE_STATUS="$WORK/status" AH_TMP_DIR="$WORK/notmp" PATH="$WORK/bin:$PATH" \
    sh "$WORK/tools/notify.sh" tick >/dev/null 2>&1
  cat "$WORK/am.log" 2>/dev/null
}

OUT=$(run_notify off 0 zh)
t_contains 'VPN 未连接' "$OUT" "state=off + vpn_off=0 → 中文提示 VPN 未连接"
t_not_contains 'VPN tun0' "$OUT" "缺失时不再误显示 VPN tun0"
OUT=$(run_notify off 0 en)
t_contains 'VPN disconnected' "$OUT" "英文提示"
OUT=$(run_notify off 0 ja)
t_contains 'VPN 未接続' "$OUT" "日文提示"
OUT=$(run_notify stale 0 zh)
t_contains 'VPN 未连接' "$OUT" "state=stale → 提示未连接"
OUT=$(run_notify on 0 zh)
t_not_contains 'VPN 未连接' "$OUT" "state=on 时不提示未连接"
t_contains 'VPN tun0' "$OUT" "state=on 仍显示 VPN tun0"
OUT=$(run_notify off 1 zh)
t_not_contains 'VPN 未连接' "$OUT" "用户 vpn_off=1 时不提示未连接"
OUT=$(run_notify missing 0 zh)
t_not_contains 'VPN 未连接' "$OUT" "vpn_state 缺失时保持旧行为（不误报）"
OUT=$(run_notify off 0 zh 0)
t_not_contains 'VPN 未连接' "$OUT" "want=0（未启用 VPN）时不误报未连接"

echo "== 3. 数据面可选配置默认值不被本轮擅自改变 =="
t_contains 'PROXY_KEEPALIVE=0' "$(cat config.conf.example 2>/dev/null || cat "$ROOT/config.conf.example")" "示例仍默认 PROXY_KEEPALIVE=0（可选）"
t_contains 'PROXY_RESTART=0' "$(cat "$ROOT/config.conf.example")" "示例仍默认 PROXY_RESTART=0"
t_contains 'PROXY_PKG=""' "$(cat "$ROOT/config.conf.example")" "示例 PROXY_PKG 为空（需用户/运维填写）"

t_summary
