#!/system/bin/sh
# tests/test_softap_notify.sh —— 2.03：热点通知/流量统计轮询降载高级配置
#   SOFTAP_NOTIFY_OPT（默认开）→ tools/softap-notify.sh → softap.notify.freq=30（关=3）。
#   WebUI 高级 → 通知；service.sh 开机；daemon netmon_tick 热更新；api.sh do_save 立即 setprop。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

TOOL="$ROOT/tools/softap-notify.sh"
WORK="${TMPDIR:-/tmp}/ah_test_softap_notify.$$"
rm -rf "$WORK"; mkdir -p "$WORK/bin" "$WORK/state"
trap 'rm -rf "$WORK"' EXIT INT TERM

# fake getprop/setprop（记录 setprop 调用；FAIL=1 时模拟 ROM 拒绝写入）
cat > "$WORK/bin/getprop" <<'EOF'
#!/bin/sh
[ "${SOFTAP_NOTIFY_FAIL:-0}" = 1 ] && { cat "$FAKE_PROP" 2>/dev/null; exit 0; }
[ "$1" = "softap.notify.freq" ] && cat "$FAKE_PROP" 2>/dev/null
exit 0
EOF
cat > "$WORK/bin/setprop" <<'EOF'
#!/bin/sh
[ "${SOFTAP_NOTIFY_FAIL:-0}" = 1 ] && { echo "$1=$2" >> "$FAKE_CALLS"; exit 1; }
[ "$1" = "softap.notify.freq" ] && printf '%s' "$2" > "$FAKE_PROP"
echo "$1=$2" >> "$FAKE_CALLS"
exit 0
EOF
chmod +x "$WORK/bin/getprop" "$WORK/bin/setprop"

export FAKE_PROP="$WORK/prop" FAKE_CALLS="$WORK/calls"
export AH_CONF="$WORK/config.conf" LOG="$WORK/log" AH_STATE_DIR="$WORK/state"
export PATH="$WORK/bin:$PATH"
: > "$FAKE_CALLS"; : > "$WORK/log"; : > "$FAKE_PROP"

run_tool() { sh "$TOOL" "$@" 2>&1; }

echo "== 1. schema / 示例 / WebUI 文案 / 调用点静态契约 =="
TSV="$ROOT/conf/config.schema.tsv"
EXA="$ROOT/config.conf.example"
SWEB="$ROOT/webui/src/lib/schema.js"
IWEB="$ROOT/webui/src/lib/i18n.js"
t_contains "$(printf 'SOFTAP_NOTIFY_OPT\tbool\t0|1\t1\t1\t0')" "$(cat "$TSV")" "schema：SOFTAP_NOTIFY_OPT bool 默认 1"
EXC=$(cat "$EXA"); SWC=$(cat "$SWEB")
t_contains 'SOFTAP_NOTIFY_OPT=1' "$EXC" "config.conf.example 默认开=1"
t_contains "SOFTAP_NOTIFY_OPT" "$SWC" "WebUI schema 有该键"
t_contains "降低系统热点通知刷新频率" "$SWC" "WebUI 标签存在"
t_contains "默认开启。把 ColorOS 的 softap.notify.freq 设为 30 秒" "$SWC" "WebUI 说明文字（含默认开启/30s/3s/生效条件）"
IW=$(cat "$IWEB")
t_contains "On by default. Sets ColorOS softap.notify.freq to 30 seconds" "$IW" "i18n en 译文"
t_contains "既定で有効。ColorOS の softap.notify.freq を 30 秒" "$IW" "i18n ja 译文"
SV=$(cat "$ROOT/service.sh"); DM=$(cat "$ROOT/daemon.sh"); APIP="$ROOT/webroot/api.sh"; APIC=$(cat "$APIP")
t_contains 'tools/softap-notify.sh" apply' "$SV" "service.sh 开机 apply（热点/客户端连接前）"
t_contains 'softap-notify.sh" apply' "$DM" "daemon netmon_tick 钩子 apply（配置热更新）"
t_contains 'softap-notify.sh" apply' "$APIC" "api.sh do_save 保存后立即 apply"
_sv1=$(printf '%s\n' "$SV" | grep -n 'softap-notify.sh" apply' | head -1 | cut -d: -f1)
_sv2=$(printf '%s\n' "$SV" | grep -n 'exec "$MODDIR/tools/supervisor.sh" run' | head -1 | cut -d: -f1)
[ -n "$_sv1" ] && [ -n "$_sv2" ] && [ "$_sv1" -lt "$_sv2" ]; t_eq "$?" "0" "service.sh：setprop 在 supervisor/热点启动前执行"
t_contains 'SOFTAP_NOTIFY_OPT' "$(cat "$ROOT/docs/02-config.md")" "docs/02-config 有该键说明"
for f in "$TOOL" "$ROOT/tools/config-validate.sh" "$ROOT/service.sh" "$ROOT/daemon.sh" "$APIP"; do
  sh -n "$f" 2>/dev/null; t_eq "$?" "0" "sh -n $(basename "$f")"
done

echo "== 2. 缺键 → 默认开启（30s） =="
printf 'HOTSPOT_SSID="x"\n' > "$AH_CONF"
OUT=$(run_tool apply); RC=$?
t_eq "$RC" "0" "缺键 apply rc=0"
t_eq "$(cat "$FAKE_PROP")" "30" "缺键默认开：softap.notify.freq=30"
t_eq "$(grep -c '^softap.notify.freq=30$' "$FAKE_CALLS")" "1" "只 setprop 一次"
t_contains "热点通知降载开启" "$(cat "$LOG")" "日志记录开启"
t_contains "softap.notify.freq unset → 30" "$(cat "$LOG")" "日志含旧值→新值"
OUT=$(run_tool status)
t_contains "SOFTAP_NOTIFY_OPT=1" "$OUT" "status：缺键按开启显示"
t_contains "softap.notify.freq=30" "$OUT" "status：显示当前属性"
t_contains "want=30" "$OUT" "status：显示期望值"

echo "== 3. 幂等：已是 30 不再 setprop/不刷日志 =="
: > "$FAKE_CALLS"; : > "$WORK/log"
OUT=$(run_tool apply); RC=$?
t_eq "$RC" "0" "幂等 apply rc=0"
t_eq "$(wc -l < "$FAKE_CALLS" | tr -d ' \t\r')" "0" "幂等：不调用 setprop"
t_eq "$(wc -l < "$WORK/log" | tr -d ' \t\r')" "0" "幂等：不写日志"

echo "== 4. 关闭（0/off/false/quoted） → 3 =="
for v in 0 off '"0"' ' false '; do
  printf 'SOFTAP_NOTIFY_OPT=%s\n' "$v" > "$AH_CONF"
  printf '30' > "$FAKE_PROP"
  : > "$FAKE_CALLS"; : > "$WORK/log"
  OUT=$(run_tool apply); RC=$?
  t_eq "$RC|$(cat "$FAKE_PROP")" "0|3" "关闭值 [$v] → softap.notify.freq=3"
  t_contains "热点通知降载关闭" "$(cat "$WORK/log")" "关闭值 [$v] 日志记录关闭"
done

echo "== 5. 再开启 1 → 30；非法值按默认开启 =="
printf 'SOFTAP_NOTIFY_OPT=1\n' > "$AH_CONF"; : > "$FAKE_CALLS"; : > "$WORK/log"
OUT=$(run_tool apply); t_eq "$RC|$(cat "$FAKE_PROP")" "0|30" "1 → 30"
t_contains "→ 30" "$(cat "$WORK/log")" "1 → 30 日志"
printf 'SOFTAP_NOTIFY_OPT=maybe\n' > "$AH_CONF"; : > "$FAKE_CALLS"
OUT=$(run_tool apply); t_eq "$(cat "$FAKE_PROP")" "30" "非法值按默认开启（30）"
printf '  SOFTAP_NOTIFY_OPT=1\n' > "$AH_CONF"
OUT=$(run_tool status); t_contains "SOFTAP_NOTIFY_OPT=1" "$OUT" "前导空格仍能读取配置"

echo "== 6. setprop 失败：只记一次 + err 标记，恢复后清标记 =="
printf 'SOFTAP_NOTIFY_OPT=0\n' > "$AH_CONF"; : > "$FAKE_CALLS"; : > "$WORK/log"
export SOFTAP_NOTIFY_FAIL=1
OUT=$(run_tool apply); RC=$?
t_eq "$RC" "1" "setprop 失败 apply rc=1"
t_eq "$(cat "$FAKE_PROP")" "30" "失败时属性未变（仍 30）"
t_eq "$(grep -c '无法设置 softap.notify.freq=3' "$WORK/log")" "1" "失败日志一行"
OUT=$(run_tool apply); RC=$?
t_eq "$(grep -c '无法设置 softap.notify.freq=3' "$WORK/log")" "1" "同 want 重复失败不刷屏"
export SOFTAP_NOTIFY_FAIL=0
OUT=$(run_tool apply); RC=$?
t_eq "$RC|$(cat "$FAKE_PROP")" "0|3" "恢复后可设置=3"
t_eq "$([ -f "$AH_STATE_DIR/softap_notify.err" ] && echo err || echo clean)" "clean" "成功清 err 标记"

echo "== 7. revert / status =="
printf 'SOFTAP_NOTIFY_OPT=1\n' > "$AH_CONF"
OUT=$(run_tool apply); t_eq "$(cat "$FAKE_PROP")" "30" "revert 前设为 30"
OUT=$(run_tool revert); t_eq "$(cat "$FAKE_PROP")" "3" "revert → 3"
OUT=$(run_tool status); t_contains "softap.notify.freq=3" "$OUT" "status 显示 3"
OUT=$(run_tool bogus); t_nonzero "$?" "未知子命令 exit 非 0"

echo "== 8. WebUI / 配置校验闭环（node 可用时） =="
if command -v node >/dev/null 2>&1; then
  OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs 2>&1); RC=$?
  t_eq "$RC" "0" "check-schema 通过（114 键）"
  OUT=$(cd "$ROOT/webui" && node tools/check-i18n.mjs 2>&1); RC=$?
  t_eq "$RC" "0" "check-i18n 通过（新标签/提示有 en/ja）"
else
  t_ok "node 不可用，跳过 check-schema/i18n（test_webui_schema 负责）"
fi
OUT=$(sh "$ROOT/tools/config-validate.sh" --example --summary 2>&1); RC=$?
t_eq "$RC" "0" "config-validate --example rc=0"
t_contains "keys=114 errors=0 warnings=0" "$OUT" "example 114 键校验通过"

t_summary
