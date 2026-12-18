#!/system/bin/sh
# tests/test_save_validate.sh —— 1.85：WebUI 保存后端 config-validate 兜底
#
# 从 webroot/api.sh 抽出 do_save()（原样），用临时 CFG/NEW 执行；不碰设备 /data、不改真实 config。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_save.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

API="$ROOT/webroot/api.sh"
SRC=$(cat "$API")
sed -n '/^do_save()/,/^}/p' "$API" > "$WORK/savefn.sh"
t_file "$WORK/savefn.sh" "从 api.sh 抽出 do_save()"

cat > "$WORK/run_save.sh" <<EOF
#!/bin/sh
MOD="$ROOT"
CFG="$WORK/config.conf"
NEW="$WORK/new.conf"
. "$WORK/savefn.sh"
do_save
EOF
chmod +x "$WORK/run_save.sh"

reset_cfg() { cp "$ROOT/config.conf.example" "$WORK/config.conf"; rm -f "$WORK/config.conf.bak."* "$WORK/new.conf"; }
mutate() { # $1=sed-expr on example → new.conf
  sed "$1" "$ROOT/config.conf.example" > "$WORK/new.conf"
}
count_bk() { ls "$WORK"/config.conf.bak.* 2>/dev/null | wc -l | tr -d ' '; }

echo "== 1. 源码 / 顺序契约 =="
t_contains 'config-validate.sh" --file "$NEW" --quiet' "$SRC" "do_save 调 config-validate --file NEW --quiet"
t_contains '# 1.85' "$SRC" "do_save 注明 1.85 后端兜底"
t_contains 'ERR 配置校验未通过' "$SRC" "校验失败返回可读 ERR"
t_contains 'rm -f "$NEW"; return 1' "$SRC" "校验失败清理临时文件并拒绝保存"
# 顺序：校验必须出现在备份/写入之前。
line_v=$(grep -n 'config-validate.sh" --file "$NEW"' "$API" | head -1 | cut -d: -f1)
line_bk=$(grep -n 'bk="$CFG.bak.' "$API" | head -1 | cut -d: -f1)
if [ -n "$line_v" ] && [ -n "$line_bk" ] && [ "$line_v" -lt "$line_bk" ]; then t_ok "后端校验在备份/写入之前（$line_v < $line_bk）"; else t_bad "后端校验顺序不对（v=$line_v bk=$line_bk）"; fi

echo "== 2. 合法配置 → 保存成功 + 备份 =="
reset_cfg; mutate 's/^POLL_INTERVAL=.*/POLL_INTERVAL=30/'
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_zero "$RC" "合法配置保存 rc=0"
t_contains "OK $WORK/config.conf.bak." "$OUT" "输出 OK <备份路径>"
t_eq "$(count_bk)" "1" "创建 1 个备份"
t_contains 'POLL_INTERVAL=30' "$(cat "$WORK/config.conf")" "写入新配置"
[ ! -f "$WORK/new.conf" ]; t_zero $? "保存后清理 new.conf"
t_eq "$(sed -n 's/^POLL_INTERVAL=//p' "$WORK/config.conf.bak."* | head -1)" "30" "备份内容为原配置"

echo "== 3. 数值越界 → 后端拒绝（不写/不备份/清 NEW） =="
reset_cfg; cp "$WORK/config.conf" "$WORK/orig.conf"; mutate 's/^POLL_INTERVAL=.*/POLL_INTERVAL=999999/'
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_nonzero "$RC" "越界配置 rc≠0"
t_contains 'ERR 配置校验未通过' "$OUT" "越界输出 ERR 配置校验未通过"
t_contains 'POLL_INTERVAL' "$OUT" "错误信息点名 POLL_INTERVAL"
t_eq "$(sha256sum "$WORK/config.conf" 2>/dev/null | cut -d' ' -f1)" "$(sha256sum "$WORK/orig.conf" | cut -d' ' -f1)" "越界时原 config 未被覆盖"
t_eq "$(count_bk)" "0" "越界时不创建备份"
[ ! -f "$WORK/new.conf" ]; t_zero $? "越界时清掉 new.conf"

echo "== 4. 类型错误（bool=yes） → 后端拒绝 =="
reset_cfg; mutate 's/^NETMON=.*/NETMON=yes/'
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_nonzero "$RC" "NETMON=yes rc≠0"
t_contains 'NETMON' "$OUT" "错误信息点名 NETMON"
t_contains 'invalid bool' "$OUT" "错误信息为类型错误"
t_eq "$(count_bk)" "0" "类型错误不备份"

echo "== 5. warning（未知键）仍允许保存（非 strict） =="
reset_cfg; { cat "$ROOT/config.conf.example"; echo 'UNKNOWN_TEST_KEY=1'; } > "$WORK/new.conf"
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_zero "$RC" "未知键（warning）不拦保存"
t_contains 'OK ' "$OUT" "未知键保存成功"
t_contains 'UNKNOWN_TEST_KEY=1' "$(cat "$WORK/config.conf")" "未知键保留"

echo "== 6. 原有关键键/语法检查仍生效 =="
reset_cfg; sed '/^POLL_INTERVAL=/d' "$ROOT/config.conf.example" > "$WORK/new.conf"
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_nonzero "$RC" "缺 POLL_INTERVAL 仍拒绝"
t_contains 'ERR 缺少关键配置项' "$OUT" "原有关键键检查保留"
reset_cfg; { cat "$ROOT/config.conf.example"; echo 'BROKEN="unterminated'; } > "$WORK/new.conf"
OUT=$("$WORK/run_save.sh" 2>&1); RC=$?
t_nonzero "$RC" "sh -n 语法错误仍拒绝"
t_contains 'ERR 语法检查未通过' "$OUT" "原有语法检查保留"

t_summary
