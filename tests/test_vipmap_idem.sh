#!/system/bin/sh
# tests/test_vipmap_idem.sh —— 1.90：vipmap add_addr 幂等（地址已在时不 `ip addr replace`，避免周期 addr 事件/无谓 reconcile）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_vipidem.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM
S="$ROOT/tools/vipmap.sh"
SRC=$(cat "$S")

echo "== 1. 静态 / 语法 =="
sh -n "$S" 2>/dev/null; t_eq "$?" "0" "vipmap.sh 语法正确"
t_contains 'addrs=$(ip -o addr show dev "$ifc" 2>/dev/null)' "$SRC" "add_addr 先查地址是否存在（结果入变量，不用 grep -q 管道）"
t_contains '*"inet $vip/32 "*) return 0 ;;' "$SRC" "case 精确匹配 inet <vip>/32（避免 /320 等误匹配）"
ADDR_SRC=$(awk '/^add_addr\(\)/{f=1} f{print} f&&/^}/{exit}' "$S")
t_not_contains '| grep -q' "$ADDR_SRC" "add_addr 不再用提前退出的 grep -q 管道（smoke 门禁）"
t_contains '1.90' "$SRC" "注释标注 1.90（docs/43）"
t_contains 'ip addr replace "$vip/32" dev "$ifc" noprefixroute' "$SRC" "缺失时仍 replace 补挂"
t_contains 'ip addr add "$vip/32" dev "$ifc" noprefixroute' "$SRC" "replace 失败仍 fallback add"

echo "== 2. 提取 add_addr（fake ip） =="
eval "$(awk '/^add_addr\(\)/{f=1} f{print} f&&/^}/{exit}' "$S")"
type add_addr >/dev/null 2>&1; t_zero $? "eval 出 add_addr 函数"
FAKE="$WORK/ip"
IPSTATE="$WORK/ip.state"; IPLOG="$WORK/ip.log"
cat > "$FAKE" <<'EOF'
#!/bin/sh
echo "$*" >> "$IPLOG"
case "$1" in
  -o)
    if [ -f "$IPSTATE" ]; then echo "57: wlan2    inet 192.168.1.2/32 scope global noprefixroute wlan2"; fi
    exit 0 ;;
  addr)
    if { [ "$2" = "replace" ] || [ "$2" = "add" ]; } && [ "$3" = "192.168.1.2/32" ]; then
      touch "$IPSTATE"
    fi
    exit 0 ;;
esac
exit 0
EOF
chmod +x "$FAKE"
export IPSTATE IPLOG
export PATH="$WORK:$PATH"
: > "$IPLOG"

echo "== 3. 地址缺失 → replace 补挂 =="
add_addr wlan2 192.168.1.2
t_file "$IPSTATE" "首次 add_addr 挂上地址（state 文件出现）"
t_eq "$(grep -c 'addr replace 192.168.1.2/32 dev wlan2 noprefixroute' "$IPLOG")" "1" "首次调用 ip addr replace"
t_contains "-o addr show dev wlan2" "$(cat "$IPLOG")" "先查 ip -o addr show dev wlan2"

echo "== 4. 地址已存在 → 不再 replace（消除 addr 事件） =="
: > "$IPLOG"
add_addr wlan2 192.168.1.2
t_eq "$(grep -c 'addr replace' "$IPLOG")" "0" "已在时不调用 ip addr replace"
t_eq "$(grep -c 'addr add' "$IPLOG")" "0" "已在时不调用 ip addr add"
t_eq "$(grep -c -- '-o addr show dev wlan2' "$IPLOG")" "1" "只做一次只读查询"
t_zero $? "add_addr 幂等返回 0"

echo "== 5. 系统清掉地址 → 会重新补挂 =="
rm -f "$IPSTATE"; : > "$IPLOG"
add_addr wlan2 192.168.1.2
t_eq "$(grep -c 'addr replace 192.168.1.2/32 dev wlan2 noprefixroute' "$IPLOG")" "1" "地址丢失后能重新 replace"
t_file "$IPSTATE" "地址恢复"

echo "== 6. 其它地址在、VIP 不在 → replace =="
rm -f "$IPSTATE"; : > "$IPLOG"
cat > "$FAKE" <<'EOF'
#!/bin/sh
echo "$*" >> "$IPLOG"
case "$1" in
  -o) echo "57: wlan2    inet 192.168.1.99/32 scope global noprefixroute wlan2"; exit 0 ;;
  addr) [ "$2" = "replace" ] && [ "$3" = "192.168.1.2/32" ] && touch "$IPSTATE"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$FAKE"
add_addr wlan2 192.168.1.2
t_eq "$(grep -c 'addr replace 192.168.1.2/32 dev wlan2 noprefixroute' "$IPLOG")" "1" "只有 .99 时仍为 VIP .2 replace"
t_file "$IPSTATE" "VIP .2 补挂"

t_summary
