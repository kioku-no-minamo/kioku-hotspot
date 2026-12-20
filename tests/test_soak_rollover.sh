#!/system/bin/sh
# tests/test_soak_rollover.sh —— 1.98：soak run 跨午夜按当天新建 soak-YYYY-MM-DD.tsv（不重启进程、旧文件不动）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_soak_roll.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM
S="$ROOT/tools/soak.sh"
SRC=$(cat "$S")

echo "== 1. 静态 =="
sh -n "$S" 2>/dev/null
t_eq "$?" "0" "soak.sh 语法正确"
t_contains '_nf=$(out_file)' "$SRC" "run_loop 每拍重选当天文件"
t_contains 'if [ "$_nf" != "$f" ]; then' "$SRC" "跨日切换条件"
t_contains 'rollover file=$f (date changed)' "$SRC" "跨日切换写日志"
t_contains 'HEADER' "$SRC" "新文件会写表头"
# 旧文件选择逻辑仍保留：f=$(out_file) 在启动时
t_contains 'f=$(out_file)' "$SRC" "启动时仍先选 out_file"
# 不按文件轮转/清空旧文件
t_contains 'sample_line >> "$f"' "$SRC" "样本仍只追加当前文件"

echo "== 2. fake 时钟：跨日自动建新文件 =="
FAKE="$WORK/fakebin"; mkdir -p "$FAKE"
REAL_DATE=$(command -v date 2>/dev/null) || REAL_DATE=""
REAL_SLEEP=$(command -v sleep 2>/dev/null) || REAL_SLEEP=""
[ -n "$REAL_DATE" ] || { echo "!! no date" >&2; exit 1; }
[ -n "$REAL_SLEEP" ] || { echo "!! no sleep" >&2; exit 1; }
cat > "$FAKE/date" <<EOF
#!/bin/sh
if [ "\${1:-}" = "+%Y-%m-%d" ]; then
  if [ -f "\${SOAK_NEXTDAY:?}" ]; then echo 2026-12-20; else echo 2026-12-19; fi
  exit 0
fi
exec "$REAL_DATE" "\$@"
EOF
cat > "$FAKE/sleep" <<EOF
#!/bin/sh
if [ -n "\${SOAK_NEXTDAY:-}" ] && [ ! -f "\$SOAK_NEXTDAY" ]; then
  : > "\$SOAK_NEXTDAY"
fi
exec "$REAL_SLEEP" 0.05
EOF
chmod +x "$FAKE/date" "$FAKE/sleep"
# 初始文件已有 header？不预建：让 run_loop 自己建 12-19 文件；12-20 文件由 rollover 建。
D="$WORK/soak"
NEXT="$WORK/nextday"
PIDF="$WORK/soak.pid"
LOG="$WORK/soak.log"
F19="$D/soak-2026-12-19.tsv"
F20="$D/soak-2026-12-20.tsv"
SOAK_DIR="$D" SOAK_PIDFILE="$PIDF" AH_STATE_DIR="$WORK/state" AH_NET_DIR="$WORK/net" \
  SOAK_LOG="$LOG" SOAK_NEXTDAY="$NEXT" PATH="$FAKE:$PATH" \
  sh "$S" run 1 >/dev/null 2>&1 &
rp=$!
# Windows/MSYS 下首次 sample_line 可能较慢（pgrep/ss/proc 扫描）；轮询等跨日文件出现（最多 ~12s）
i=0
while [ "$i" -lt 48 ]; do
  if [ -f "$F20" ] && [ "$(wc -l < "$F20" 2>/dev/null | tr -d ' ')" -ge 2 ]; then break; fi
  sleep 0.25 2>/dev/null || sleep 1
  i=$((i + 1))
done
sleep 0.3 2>/dev/null || true
kill "$rp" 2>/dev/null || true
wait "$rp" 2>/dev/null || true
# 清掉假 sleep 可能残留的进程（无）
t_file "$F19" "旧日文件 soak-2026-12-19.tsv 存在"
t_file "$F20" "跨日新文件 soak-2026-12-20.tsv 存在"
[ -f "$F19" ] && [ -f "$F20" ] || { echo "---- log ----"; cat "$LOG" 2>/dev/null; ls -l "$D" 2>/dev/null; echo "REAL_SLEEP=[$REAL_SLEEP] REAL_DATE=[$REAL_DATE] nextday=$([ -f "$NEXT" ] && echo yes || echo no)"; cat "$FAKE/sleep" 2>/dev/null; cat "$FAKE/date" 2>/dev/null; exit 1; }
t_contains "ts	uptime_s	load1" "$(head -1 "$F19" 2>/dev/null)" "旧文件表头"
t_contains "ts	uptime_s	load1" "$(head -1 "$F20" 2>/dev/null)" "新文件表头"
L19=$(wc -l < "$F19" | tr -d ' ')
L20=$(wc -l < "$F20" | tr -d ' ')
[ "$L19" -ge 2 ]; t_eq "$?" "0" "旧文件至少 1 样本（lines=$L19）"
[ "$L20" -ge 2 ]; t_eq "$?" "0" "新文件至少 1 样本（lines=$L20）"
t_eq "$(awk -F'\t' 'NR==2{print NF}' "$F19")" "25" "旧文件样本 25 列"
t_eq "$(awk -F'\t' 'NR==2{print NF}' "$F20")" "25" "新文件样本 25 列"
t_contains "started interval=1s file=$F19" "$(cat "$LOG" 2>/dev/null)" "启动日志指向 12-19 文件"
t_contains "rollover file=$F20 (date changed)" "$(cat "$LOG" 2>/dev/null)" "跨日日志 rollover → 12-20 文件"
# 旧文件没有因为新一天继续追加（若只追加旧文件则新文件不存在；已由 F20 存在与 L19 检查覆盖）
# 新文件报告可用（默认 report 取最新 = 12-20）；旧文件仍可显式报告
SOAK_DIR="$D" sh "$S" report "$F20" > "$WORK/r20.txt" 2>&1
t_eq "$?" "0" "report 新文件 exit0"
t_contains "samples=" "$(cat "$WORK/r20.txt")" "report 新文件输出 samples"
SOAK_DIR="$D" sh "$S" report > "$WORK/rdef.txt" 2>&1
t_eq "$?" "0" "默认 report（最新文件）exit0"
t_contains "samples=" "$(cat "$WORK/rdef.txt")" "默认 report 输出 samples（指向 12-20）"
t_contains "rollover" "$(cat "$LOG")" "日志保留 rollover 记录"
t_summary
