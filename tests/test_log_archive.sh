#!/system/bin/sh
# tests/test_log_archive.sh —— tools/logrotate.sh 主日志归档 + daemon.sh 轮转包装
#
# 覆盖：按大小轮转（完整归档 / 活跃日志末 N 行 + 旧标记）、--force（小日志/空日志/
#       缺失日志）、阈值与保留行数下限/非法值回落、24h mtime 清理与 KEEP_MIN 覆盖、
#       归档总字节上限、log_rotate / log_archive_pruned 事件、归档名唯一、带空格
#       路径与嵌套目录、状态目录缺失/不可写时仍轮转、daemon 包装（不依赖 log()）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
# 先记下调用本测试的 sh：本地 MSYS 的 PATH 补上 Git usr/bin 后，裸 `sh` 会换成
# 另一个 MSYS sh（在 DSH 的 shell 下它会拿不到刚 export 的变量）。用它启动被测脚本。
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
TOOLBIN=""

# 本地 Windows/MSYS 直接跑本文件时可能没有 coreutils（或 find 命中 Windows 自带版）。
# 只做一个装缺失工具的临时目录，不把整个 Git/usr/bin 放前面（理由同 test_manifest.sh）。
_ah_toolbin() {
  local __g __n __p __need="" __tb
  __g="/c/Program Files/Git/usr/bin"
  [ -d "$__g" ] || return 0
  for __n in sha256sum md5sum sleep sort find unzip; do
    __p=$(command -v "$__n" 2>/dev/null) || __p=""
    case "$__p" in
      ""|/c/[Ww]indows/*) __need="$__need $__n" ;;
    esac
  done
  [ -n "$__need" ] || return 0
  __tb="${TMPDIR:-/tmp}/ah_toolbin.$$"
  mkdir -p "$__tb" || return 0
  for __n in $__need; do
    if [ -x "$__g/$__n" ]; then
      ln -s "$__g/$__n" "$__tb/$__n" 2>/dev/null || cp "$__g/$__n" "$__tb/$__n" 2>/dev/null
    elif [ -x "$__g/$__n.exe" ]; then
      ln -s "$__g/$__n.exe" "$__tb/$__n.exe" 2>/dev/null || cp "$__g/$__n.exe" "$__tb/$__n.exe" 2>/dev/null
    fi
  done
  PATH="$__tb:$PATH"; export PATH
  TOOLBIN="$__tb"
}
_ah_toolbin

. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_log_archive.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"; [ -n "$TOOLBIN" ] && rm -rf "$TOOLBIN"' EXIT INT TERM

STATE_SCHEMA="$ROOT/conf/schema"
SCRIPT="$ROOT/tools/logrotate.sh"

# 每个用例独立日志/归档/状态路径与阈值；run_lr 用环境显式传入，绝不碰真实 /data。
new_case() {
  CASE="$WORK/$1"
  mkdir -p "$CASE"
  T_LOG="$CASE/auto_hotspot.log"
  T_DIR="$CASE/ah_logs"
  T_STATE="$CASE/state"
  T_MAX=512; T_KEEP=400; T_KEEP_MIN=1440; T_CAP=32768
  T_SCHEMA="$STATE_SCHEMA"
}
run_lr() {
  AH_LOG="$T_LOG" AH_LOG_DIR="$T_DIR" AH_STATE_DIR="$T_STATE" STATE_SCHEMA_DIR="$T_SCHEMA" \
    LOG_MAX_KB="$T_MAX" LOG_KEEP_LINES="$T_KEEP" LOG_ARCHIVE_KEEP_MIN="$T_KEEP_MIN" \
    LOG_ARCHIVE_MAX_KB="$T_CAP" "$SELF_SH" "$SCRIPT" "$@"
}
# 每行约 123 字节；800 行 ≈ 98KB（> 64KB 下限），末尾 60 行 ≈ 7.4KB（< 64KB 阈值）
make_log() {
  awk -v n="$1" -v tag="$2" 'BEGIN {
    pad=""; for (j=0;j<90;j++) pad=pad "x";
    for (i=1;i<=n;i++) printf "[12-17 00:00:00] %s-%04d %s\n", tag, i, pad
  }' > "$3"
}
count_archives() {
  local _n=0 _a
  for _a in "$T_DIR"/auto_hotspot-*.log; do [ -f "$_a" ] && _n=$(( _n + 1 )); done
  printf '%s' "$_n"
}
first_archive() {
  local _a
  for _a in "$T_DIR"/auto_hotspot-*.log; do
    if [ -f "$_a" ]; then printf '%s' "$_a"; return 0; fi
  done
  return 1
}
archive_name_ok() {
  printf '%s\n' "${1##*/}" | grep -Eq '^auto_hotspot-[0-9]{8}-[0-9]{6}-[0-9]+(-[0-9]+)?\.log$'
}
events_text() { cat "$T_STATE"/events-*.jsonl 2>/dev/null; }
event_count() {
  local _n=0 _e
  for _e in "$T_STATE"/events-*.jsonl; do
    [ -f "$_e" ] || continue
    _n=$(( _n + $(wc -l < "$_e" | tr -d ' ') ))
  done
  printf '%s' "$_n"
}
first_event_file() {
  local _e
  for _e in "$T_STATE"/events-*.jsonl; do
    if [ -f "$_e" ]; then printf '%s' "$_e"; return 0; fi
  done
  return 1
}

# ================================================================== 静态检查
echo "== 静态检查：脚本存在 / sh -n / daemon 接线"
t_file "$SCRIPT" "tools/logrotate.sh 存在"
"$SELF_SH" -n "$SCRIPT" >/dev/null 2>&1; t_zero $? "tools/logrotate.sh 通过 sh -n"
"$SELF_SH" -n "$ROOT/daemon.sh" >/dev/null 2>&1; t_zero $? "daemon.sh 通过 sh -n"

DAEMON_FN=$(sed -n '/^log_rotate()/,/^}/p' "$ROOT/daemon.sh")
[ -n "$DAEMON_FN" ] && t_ok "daemon.sh 仍定义 log_rotate()" || t_bad "daemon.sh 缺少 log_rotate()"
t_contains 'tools/logrotate.sh' "$DAEMON_FN" "log_rotate 包装调用独立脚本"
t_contains 'AH_LOG="$LOG"' "$DAEMON_FN" "包装显式传 daemon 的 LOG（AH_LOG）"
t_contains 'LOG_MAX_KB="${LOG_MAX_KB:-512}"' "$DAEMON_FN" "包装传 LOG_MAX_KB"
t_contains 'LOG_KEEP_LINES="${LOG_KEEP_LINES:-400}"' "$DAEMON_FN" "包装传 LOG_KEEP_LINES"
t_not_contains 'wc -c' "$DAEMON_FN" "daemon 不再内联按字节判断"
t_not_contains 'tail -n' "$DAEMON_FN" "daemon 不再内联 tail 截断"
t_eq "$(grep -c 'log rotated:' "$ROOT/daemon.sh")" "0" "daemon 不再自己写轮转标记（避免重复）"
t_contains 'kept the last %s lines' "$(cat "$SCRIPT")" "logrotate.sh 写旧文案标记"
t_eq "$(grep -c '^[[:space:]]*log_rotate[[:space:]]*$' "$ROOT/daemon.sh")" "2" "daemon 启动与主循环两处 log_rotate 调用保留"

# ================================================================== 按大小轮转
echo "== 按大小轮转：完整归档 / 活跃日志末 N 行 + 标记 / 结构化事件"
new_case size_rotate
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
ORIG_BYTES=$(wc -c < "$T_LOG" | tr -d ' ')
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "超过阈值轮转返回 0"
t_contains 'archived' "$OUT" "stdout 摘要包含 archived"
t_eq "$(count_archives)" "1" "生成 1 个归档文件"
ARCH=$(first_archive 2>/dev/null || true)
if [ -n "${ARCH:-}" ]; then
  t_ok "归档路径可枚举: ${ARCH##*/}"
  if archive_name_ok "$ARCH"; then t_ok "归档名符合 auto_hotspot-YYYYmmdd-HHMMSS-<pid>.log"; else t_bad "归档名格式不对: ${ARCH##*/}"; fi
  t_eq "$(wc -c < "$ARCH" | tr -d ' ')" "$ORIG_BYTES" "归档字节数=轮转前日志完整大小"
  t_eq "$(wc -l < "$ARCH" | tr -d ' ')" "800" "归档保留全部旧行"
  t_contains 'old-line-0001' "$(head -n 1 "$ARCH")" "归档含轮转前首行"
  t_contains 'old-line-0800' "$(tail -n 1 "$ARCH")" "归档含轮转前末行"
else
  t_bad "未找到归档文件"
fi
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "活跃日志=末尾 60 行 + 1 行标记"
t_contains 'old-line-0741' "$(head -n 1 "$T_LOG")" "活跃日志从倒数第 60 行开始"
t_contains 'old-line-0800' "$(sed -n '60p' "$T_LOG")" "活跃日志保留轮转前末行"
MARK=$(tail -n 1 "$T_LOG")
t_contains '(log rotated: exceeded 64 KB, kept the last 60 lines)' "$MARK" "标记沿用旧文案与阈值/行数"
if printf '%s\n' "$MARK" | grep -Eq '^\[[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] '; then
  t_ok "标记带旧 log() 时间戳前缀"
else
  t_bad "标记缺时间戳前缀: $MARK"
fi
t_eq "$(grep -c 'log rotated:' "$T_LOG")" "1" "轮转标记只出现一次"
t_not_contains 'old-line-0001' "$(cat "$T_LOG")" "轮转前的早期行已从活跃日志移走"
NEW_SIZE=$(wc -c < "$T_LOG" | tr -d ' ')
if [ "$NEW_SIZE" -lt $(( 64 * 1024 )) ]; then
  t_ok "轮转后活跃日志回到阈值以内（$NEW_SIZE < 65536）"
else
  t_bad "轮转后活跃日志仍超阈值（$NEW_SIZE）"
fi
EV=$(events_text)
t_contains '"event":"log_rotate"' "$EV" "写入 log_rotate 事件"
t_contains "archive=${ARCH##*/} bytes=${ORIG_BYTES} kept=60 max_kb=64 trigger=size" "$EV" "log_rotate detail 含 archive/bytes/kept/max_kb/trigger"
t_eq "$(event_count)" "1" "本轮只写 1 条事件"
EF=$(first_event_file 2>/dev/null || true)
if command -v node >/dev/null 2>&1 && [ -n "${EF:-}" ]; then
  node -e 'const fs=require("fs");for(const l of fs.readFileSync(process.argv[1],"utf8").split(/\n/)) if(l.trim()) JSON.parse(l)' "$EF" 2>/dev/null
  t_zero $? "事件 JSONL 每行是合法 JSON（node）"
else
  t_ok "跳过 node JSON 校验（无 node）"
fi
# 第二轮：轮转后剩余内容已在阈值内，不应反复归档/重复写标记
cp "$T_LOG" "$CASE/after1"
OUT2=$(run_lr 2>&1); RC2=$?
t_zero "$RC2" "轮转后再次调用返回 0"
t_contains 'no rotation' "$OUT2" "轮转后再次调用为 no-op"
t_eq "$(count_archives)" "1" "不会因刚轮转过的日志反复归档"
cmp -s "$T_LOG" "$CASE/after1" && t_ok "no-op 不改动活跃日志" || t_bad "no-op 改动了活跃日志"
t_eq "$(event_count)" "1" "no-op 不再写事件"

# ================================================================== 下限/非法值
echo "== 阈值/保留行数下限与非法值（沿用旧 log_rotate 语义）"
new_case clamp
T_MAX=1; T_KEEP=1
make_log 100 old-line "$T_LOG"
cp "$T_LOG" "$CASE/orig"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "LOG_MAX_KB=1（低于下限 64）仍返回 0"
t_contains 'no rotation' "$OUT" "阈值被钳到 64KB：12KB 日志不轮转"
t_eq "$(count_archives)" "0" "钳位后未生成归档"
cmp -s "$T_LOG" "$CASE/orig" && t_ok "未轮转时日志字节不变" || t_bad "未轮转时日志被改"
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "--force 绕过阈值"
t_eq "$(count_archives)" "1" "--force 生成归档"
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "51" "LOG_KEEP_LINES=1 被钳到 50：活跃=50+标记"
t_contains '(log rotated: exceeded 64 KB, kept the last 50 lines)' "$(tail -n 1 "$T_LOG")" "钳位后的阈值/行数写进标记"
EV=$(events_text)
t_contains 'max_kb=64' "$EV" "事件记录钳位后的 max_kb=64"
t_contains 'kept=50' "$EV" "事件记录钳位后的 kept=50"
t_contains 'trigger=force' "$EV" "事件记录 trigger=force"

new_case invalid_env
T_MAX=abc; T_KEEP=xyz
make_log 800 old-line "$T_LOG"      # ≈98KB < 默认 512KB
cp "$T_LOG" "$CASE/orig"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "非法 LOG_MAX_KB/LOG_KEEP_LINES 不报错"
t_contains 'no rotation' "$OUT" "非法阈值回落到 512KB（98KB 日志不轮转）"
t_contains 'LOG_MAX_KB=512' "$OUT" "摘要显示回落后的 512"
cmp -s "$T_LOG" "$CASE/orig" && t_ok "非法 env 下日志不变" || t_bad "非法 env 下日志被改"

# ================================================================== --force
echo "== --force：低于阈值 / 空日志 / 缺失日志"
new_case force_small
printf 'alpha\nbeta\ngamma\n' > "$T_LOG"
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "--force 小日志返回 0"
t_eq "$(count_archives)" "1" "--force 低于阈值也归档"
ARCH=$(first_archive 2>/dev/null || true)
if [ -n "${ARCH:-}" ]; then
  t_contains 'alpha' "$(cat "$ARCH")" "归档含小日志原文"
fi
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "4" "活跃=原 3 行+标记（keep 大于行数时全保留）"
t_contains '(log rotated: exceeded 512 KB, kept the last 400 lines)' "$(tail -n 1 "$T_LOG")" "--force 也写旧文案标记"
t_contains 'trigger=force' "$(events_text)" "事件记 trigger=force"
t_contains 'kept=400 max_kb=512' "$(events_text)" "--force 事件带默认 keep/max"
t_eq "$(grep -c 'log rotated:' "$T_LOG")" "1" "--force 也只写一个标记"

new_case force_empty
: > "$T_LOG"
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "--force 空日志返回 0"
t_eq "$(count_archives)" "1" "--force 空日志也生成归档"
ARCH=$(first_archive 2>/dev/null || true)
if [ -n "${ARCH:-}" ]; then
  t_eq "$(wc -c < "$ARCH" | tr -d ' ')" "0" "空日志归档为 0 字节"
fi
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "1" "空日志轮转后只剩标记行"
t_contains '"event":"log_rotate"' "$(events_text)" "空日志 --force 也写 log_rotate 事件"

new_case force_missing
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "日志缺失时 --force 仍安全返回 0"
t_contains 'nothing to rotate' "$OUT" "缺失日志摘要提示 nothing to rotate"
[ ! -e "$T_DIR" ] && t_ok "缺失日志不会创建归档目录" || t_bad "缺失日志却创建了归档目录"
t_eq "$(event_count)" "0" "缺失日志不写事件"

# ================================================================== 空格/嵌套目录
echo "== 带空格路径 / 归档目录不存在（嵌套创建）"
new_case spaces
mkdir -p "$CASE/log dir"
T_LOG="$CASE/log dir/auto hotspot.log"
T_DIR="$CASE/arch dir/nested"
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
ORIG_BYTES=$(wc -c < "$T_LOG" | tr -d ' ')
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "带空格路径轮转成功"
[ -d "$T_DIR" ] && t_ok "嵌套归档目录已创建（含空格）" || t_bad "嵌套归档目录未创建"
t_eq "$(count_archives)" "1" "带空格目录下生成 1 个归档"
ARCH=$(first_archive 2>/dev/null || true)
if [ -n "${ARCH:-}" ]; then
  t_eq "$(wc -c < "$ARCH" | tr -d ' ')" "$ORIG_BYTES" "带空格路径归档字节完整"
  t_contains 'old-line-0001' "$(head -n 1 "$ARCH")" "带空格路径归档首行正确"
fi
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "带空格路径活跃日志=末尾 60+标记"
t_contains 'old-line-0741' "$(head -n 1 "$T_LOG")" "带空格路径活跃日志从倒数第 60 行开始"

# ================================================================== 24h 保留
echo "== 24h 保留（mtime 清理）与 LOG_ARCHIVE_KEEP_MIN 覆盖"
new_case prune_age
mkdir -p "$T_DIR"
OLD="$T_DIR/auto_hotspot-20200101-000000-9001.log"
printf 'old archive\n' > "$OLD"; touch -t 202001010000 "$OLD"
FRESH="$T_DIR/auto_hotspot-20261217-120000-9002.log"
printf 'fresh archive\n' > "$FRESH"
printf 'small active\n' > "$T_LOG"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "清理过期归档返回 0"
[ ! -e "$OLD" ] && t_ok "超过 24h 的归档被清理" || t_bad "过期归档仍在"
[ -f "$FRESH" ] && t_ok "24h 内的归档保留（按 mtime 而非文件名）" || t_bad "未过期归档被误删"
t_contains 'pruned 1 archive' "$OUT" "摘要报告清理 1 个归档"
EV=$(events_text)
t_contains '"event":"log_archive_pruned"' "$EV" "写 log_archive_pruned 事件"
t_contains 'count=1 age_removed=1 cap_removed=0' "$EV" "事件 detail 含 count/age_removed/cap_removed"
t_contains 'keep_min=1440' "$EV" "事件含 keep_min=1440"

OLD2="$T_DIR/auto_hotspot-20200102-000000-9003.log"
printf 'old2\n' > "$OLD2"; touch -t 202001020000 "$OLD2"
T_KEEP_MIN=99999999
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "KEEP_MIN 极大值返回 0"
[ -f "$OLD2" ] && t_ok "LOG_ARCHIVE_KEEP_MIN 覆盖生效（极老归档也不删）" || t_bad "KEEP_MIN 覆盖未生效，旧归档被删"
t_eq "$(event_count)" "1" "未清理时不追加事件"
T_KEEP_MIN=1440
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "恢复 1440 后返回 0"
[ ! -e "$OLD2" ] && t_ok "恢复默认后旧归档被清理" || t_bad "恢复默认后旧归档未清理"
t_contains 'count=1 age_removed=1' "$(events_text)" "第二次清理写事件"

# 同一轮里既轮转又清理：新归档必须在清理后保留，事件顺序为 log_rotate → 清理。
new_case rotate_and_prune
mkdir -p "$T_DIR"
OLD3="$T_DIR/auto_hotspot-20200103-000000-9004.log"
printf 'old archive 3\n' > "$OLD3"; touch -t 202001030000 "$OLD3"
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
ORIG_BYTES=$(wc -c < "$T_LOG" | tr -d ' ')
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "轮转+清理同轮返回 0"
[ ! -e "$OLD3" ] && t_ok "同轮清理掉 24h 前的旧归档" || t_bad "同轮未清理旧归档"
t_eq "$(count_archives)" "1" "同轮清理后只剩新归档"
ARCH=$(first_archive 2>/dev/null || true)
if [ -n "${ARCH:-}" ]; then
  t_contains 'old-line-0001' "$(head -n 1 "$ARCH")" "新归档是本次轮转的完整现场"
  t_eq "$(wc -c < "$ARCH" | tr -d ' ')" "$ORIG_BYTES" "新归档字节数=轮转前大小（同轮清理不影响）"
fi
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "同轮清理后活跃日志仍是 60 行+标记"
EV=$(events_text)
t_contains '"event":"log_rotate"' "$EV" "同轮写 log_rotate 事件"
t_contains '"event":"log_archive_pruned"' "$EV" "同轮写 log_archive_pruned 事件"
t_eq "$(event_count)" "2" "同轮共 2 条事件"
ROT_LINE=$(grep -n '"event":"log_rotate"' "$T_STATE"/events-*.jsonl 2>/dev/null | head -n 1 | cut -d: -f1)
PRUNE_LINE=$(grep -n '"event":"log_archive_pruned"' "$T_STATE"/events-*.jsonl 2>/dev/null | head -n 1 | cut -d: -f1)
if [ -n "$ROT_LINE" ] && [ -n "$PRUNE_LINE" ] && [ "$ROT_LINE" -lt "$PRUNE_LINE" ]; then
  t_ok "事件顺序：log_rotate 在 log_archive_pruned 之前"
else
  t_bad "事件顺序不对（rot=$ROT_LINE prune=$PRUNE_LINE）"
fi

# ================================================================== 字节上限
echo "== 归档总字节上限（LOG_ARCHIVE_MAX_KB）"
new_case cap
mkdir -p "$T_DIR"
T_KEEP_MIN=99999999
T_CAP=100
A1="$T_DIR/auto_hotspot-20260101-000001-1.log"
A2="$T_DIR/auto_hotspot-20260102-000002-2.log"
A3="$T_DIR/auto_hotspot-20260103-000003-3.log"
head -c 40960 /dev/zero > "$A1"; touch -t 202601010000 "$A1"
head -c 40960 /dev/zero > "$A2"; touch -t 202601020000 "$A2"
head -c 40960 /dev/zero > "$A3"; touch -t 202601030000 "$A3"
printf 'small active\n' > "$T_LOG"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "超字节上限清理返回 0"
[ ! -e "$A1" ] && t_ok "最旧归档先被删（总量 120KB > 100KB）" || t_bad "最旧归档未删"
[ -f "$A2" ] && t_ok "次旧归档保留（总量已降到 80KB）" || t_bad "次旧归档被误删"
[ -f "$A3" ] && t_ok "最新归档保留" || t_bad "最新归档被误删"
t_eq "$(count_archives)" "2" "清理后只留 2 个归档（80KB <= 100KB）"
t_eq "$(event_count)" "1" "超上限写 1 条 log_archive_pruned 事件"
EV=$(events_text)
t_contains '"event":"log_archive_pruned"' "$EV" "字节上限清理写 log_archive_pruned"
t_contains 'count=1' "$EV" "事件 count=1"
t_contains 'age_removed=0 cap_removed=1' "$EV" "事件区分 age_removed/cap_removed"
t_contains 'max_kb=100' "$EV" "事件含 max_kb=100"

T_CAP=0
A4="$T_DIR/auto_hotspot-20251201-000000-8000.log"
head -c 40960 /dev/zero > "$A4"; touch -t 202512010000 "$A4"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "LOG_ARCHIVE_MAX_KB=0 返回 0"
[ -f "$A4" ] && t_ok "LOG_ARCHIVE_MAX_KB=0 关闭字节上限（不删）" || t_bad "上限关闭仍删除"
t_eq "$(count_archives)" "3" "关闭上限后归档数量不减少"

# ================================================================== 状态目录异常
echo "== 状态目录缺失 / 不可写 / schema 目录缺失时轮转不受影响"
new_case state_missing
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
T_SCHEMA="$CASE/no-such-schema"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "AH_STATE_DIR 与 schema 目录不存在时轮转返回 0"
t_eq "$(count_archives)" "1" "状态目录缺失仍生成归档"
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "状态目录缺失活跃日志仍截断"
t_contains '"event":"log_rotate"' "$(events_text)" "state.sh 自行 mkdir 并写事件（schema 目录缺失不影响）"

new_case state_blocked
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
T_STATE="$CASE/blocked-state"
printf 'not a directory\n' > "$T_STATE"
OUT=$(run_lr 2>&1); RC=$?
t_zero "$RC" "状态路径是普通文件（无法 mkdir）时轮转仍返回 0"
t_eq "$(count_archives)" "1" "状态不可写仍生成归档"
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "状态不可写仍截断活跃日志"
t_contains 'archived' "$OUT" "状态不可写仍打印轮转摘要"

# ================================================================== 归档名唯一
echo "== 同秒多次 --force：归档名不冲突、旧现场连续"
new_case unique_names
printf 'first pass\n' > "$T_LOG"
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "第一次 --force 成功"
A1=$(first_archive 2>/dev/null || true)
printf 'second pass\n' >> "$T_LOG"
OUT=$(run_lr --force 2>&1); RC=$?
t_zero "$RC" "第二次 --force 成功"
t_eq "$(count_archives)" "2" "两次 --force 生成 2 个归档"
A2=""
for _a in "$T_DIR"/auto_hotspot-*.log; do
  [ -f "$_a" ] || continue
  [ "$_a" = "$A1" ] || A2=$_a
done
[ -n "$A2" ] && t_ok "第二次归档有独立文件名" || t_bad "第二次归档覆盖了第一次"
[ -n "$A1" ] && [ "$A1" != "$A2" ] && t_ok "归档名唯一（pid 后缀 + 冲突追加后缀）" || t_bad "归档名重复"
if [ -n "${A1:-}" ] && [ -n "${A2:-}" ]; then
  t_contains 'first pass' "$(cat "$A1")" "第一次归档内容保留"
  t_contains 'first pass' "$(cat "$A2")" "第二次归档包含第一次轮转后的内容"
  t_contains 'log rotated:' "$(cat "$A2")" "第二次归档含第一次的标记（现场连续）"
fi
t_contains 'log rotated:' "$(cat "$T_LOG")" "活跃日志含新的轮转标记"
t_contains 'second pass' "$(cat "$T_LOG")" "第一次轮转后追加的行进入第二次归档/活跃日志"
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "4" "第二次轮转后活跃=first pass + 旧标记 + second pass + 新标记"

# ================================================================== daemon 包装
echo "== daemon.sh log_rotate 包装集成（不定义 daemon 的 log()）"
new_case daemon_wrap
T_MAX=64; T_KEEP=60
make_log 800 old-line "$T_LOG"
OUT=$(
  MODDIR=$ROOT
  LOG=$T_LOG
  AH_LOG_DIR=$T_DIR
  LOG_MAX_KB=64
  LOG_KEEP_LINES=60
  AH_STATE_DIR=$T_STATE
  STATE_SCHEMA_DIR=$STATE_SCHEMA
  . "$ROOT/tools/state.sh" 2>/dev/null || true
  eval "$DAEMON_FN"
  log_rotate
) 2>&1
RC=$?
t_zero "$RC" "提取的 daemon log_rotate 包装可独立执行"
t_eq "$OUT" "" "包装静默（不把摘要写进 daemon stdout/stderr）"
t_eq "$(count_archives)" "1" "包装触发归档"
t_eq "$(wc -l < "$T_LOG" | tr -d ' ')" "61" "包装按配置保留 60 行+标记"
t_contains '(log rotated: exceeded 64 KB, kept the last 60 lines)' "$(tail -n 1 "$T_LOG")" "包装保留旧标记"
t_eq "$(grep -c 'log rotated:' "$T_LOG")" "1" "包装+脚本只产生一个标记"
t_contains '"event":"log_rotate"' "$(events_text)" "包装轮转也写 log_rotate 事件"
t_contains 'trigger=size' "$(events_text)" "包装轮转事件 trigger=size"

t_summary
