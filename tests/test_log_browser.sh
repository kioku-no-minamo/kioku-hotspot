#!/system/bin/sh
# tests/test_log_browser.sh —— 1.84 日志归档浏览器（离线）
#
# 覆盖：
#   1) webroot/api.sh：logarchives 子命令（缺目录/空目录/count=0、mtime→名称新到旧、
#      archive=name|size|mtime 字段、过滤非归档名）与 logarchive 子命令（默认 300 行、
#      lines 夹在 1..1000、非数字回落默认、空归档、缺文件非 0、非法 basename 拒绝、
#      NUL/ANSI 控制字节清理 + UTF-8 保留、tail 不 cat 整文件、AH_LOG_DIR 隔离）；
#   2) WebUI：app.js 拉 logarchives/logarchive、归档选中态 S.logArchive、自动刷新只在
#      实时日志生效（归档模式不覆盖）、当前日志/归档切换、12 个上限 / 400 行请求；
#      lib/pure.js 的 parseLogArchives 纯逻辑（排序/字段/过滤）；i18n 新词条 en/ja 完整；
#      构建产物 webroot/assets/index-*.js 已重建并含归档功能；
#   3) sh -n webroot/api.sh。
# 全部在临时 AH_LOG_DIR 里做，不碰 /data；Windows/MSYS 也能跑（API 不依赖 stat/sort）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

API="$ROOT/webroot/api.sh"
APP="$ROOT/webui/src/app.js"
I18N="$ROOT/webui/src/lib/i18n.js"
ASSETS_DIR="$ROOT/webroot/assets"

WORK="${TMPDIR:-/tmp}/ah_test_log_browser.$$"
rm -rf "$WORK"; mkdir -p "$WORK/state" || { t_bad "无法创建临时目录 $WORK"; t_summary; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM

# 每次都显式传 AH_LOG_DIR / AH_STATE_DIR，绝不读真实 /data。
run_api() { # <logdir> <api args...>
  local d="$1"; shift
  AH_LOG_DIR="$d" AH_STATE_DIR="$WORK/state" STATE_SCHEMA_DIR="$ROOT/conf/schema" \
    sh "$API" "$@"
}

# ============================================================================
echo "== 1. 静态：API 子命令/用法、app.js 接线、i18n 词条、构建产物 =="
# ============================================================================
t_file "$API" "webroot/api.sh 存在"
sh -n "$API" >/dev/null 2>&1
t_zero $? "webroot/api.sh 通过 sh -n"

API_SRC=$(cat "$API")
t_contains 'sh api.sh logarchives' "$API_SRC" "顶部用法包含 logarchives"
t_contains 'sh api.sh logarchive NAME' "$API_SRC" "顶部用法包含 logarchive NAME"
if grep -q '^  logarchives) do_logarchives' "$API" 2>/dev/null \
   && grep -q '^  logarchive)  shift; do_logarchive' "$API" 2>/dev/null; then
  t_ok "api.sh 注册 logarchives / logarchive 两个子命令"
else
  t_bad "api.sh 缺少 logarchives/logarchive 子命令注册"
fi
if grep -q '^AH_LOG_DIR=${AH_LOG_DIR:-' "$API" 2>/dev/null && grep -q 'ah_logs' "$API" 2>/dev/null; then
  t_ok "AH_LOG_DIR 可由 env 覆盖（默认 ah_logs 目录）"
else
  t_bad "AH_LOG_DIR 未做成 env 可覆盖"
fi

APP_SRC=$(cat "$APP")
t_contains "A.apiRaw('logarchives')" "$APP_SRC" "app.js 调 api logarchives"
t_contains "A.apiRaw('logarchive', name, LOG_ARCHIVE_LINES)" "$APP_SRC" "app.js 调 api logarchive NAME 400"
t_contains 'S.logArchive' "$APP_SRC" "app.js 有归档选中态 S.logArchive"
t_contains 'loadLogArchives' "$APP_SRC" "app.js 拉取并维护归档列表"
t_contains 'LOG_ARCHIVE_LIMIT = 12' "$APP_SRC" "app.js 归档列表最多显示 12 个"
t_contains 'LOG_ARCHIVE_LINES = 400' "$APP_SRC" "app.js 查看归档请求最后 400 行"
if grep -q 'if (S.logArchive) return refreshArchive();' "$APP" 2>/dev/null \
   && grep -q "if (S.logArchive) { S.logArchive = '';" "$APP" 2>/dev/null; then
  t_ok "自动刷新兼容归档：归档模式只重读归档，开实时跟随时切回主日志"
else
  t_bad "app.js 自动刷新/归档状态互斥逻辑缺失"
fi

if command -v node >/dev/null 2>&1; then
  NODE_OUT=$(cd "$ROOT/webui" && node --input-type=module - <<'NODE' 2>&1
import { DICT } from './src/lib/i18n.js';
import { parseLogArchives } from './src/lib/pure.js';
const fails = [];
const keys = ['日志归档', '当前日志', '返回当前日志', '正在查看归档', '归档', '读取归档失败',
  '归档为空', '暂无日志归档', '归档列表读取失败', '重试', '最近 160 行'];
for (const k of keys) {
  const v = DICT[k];
  if (!Array.isArray(v) || v.length < 2 || !v[0] || !v[1] || /[\u4e00-\u9fff]/.test(v[0]) || v[0] === k) fails.push('dict:' + k);
}
const rows = parseLogArchives([
  'count=4',
  'archive=auto_hotspot-20261217-020304-333.log|30|200',
  'nonsense line',
  'archive=../x|1|1',
  'archive=auto_hotspot-20261217-010203-111.log|10|100',
  'archive=auto_hotspot-20261217-020304-222.log|20|200',
  'archive=auto_hotspot-20261217-090000-1.log|40|50',
].join('\n'));
const names = rows.map((r) => r.name).join(',');
const want = 'auto_hotspot-20261217-020304-333.log,auto_hotspot-20261217-020304-222.log,auto_hotspot-20261217-010203-111.log,auto_hotspot-20261217-090000-1.log';
if (names !== want) fails.push('order:' + names);
if (rows.length !== 4) fails.push('len:' + rows.length);
if (rows[0].size !== 30 || rows[0].mtime !== 200) fails.push('fields:' + JSON.stringify(rows[0]));
if (parseLogArchives('count=0').length !== 0) fails.push('empty');
if (fails.length) { console.error('FAIL ' + fails.join('; ')); process.exit(1); }
console.log('ok dict=' + keys.length + ' parse=4');
NODE
); NODE_RC=$?
  if [ "$NODE_RC" -ne 0 ]; then echo "$NODE_OUT" | sed 's/^/    /'; fi
  t_zero "$NODE_RC" "归档 i18n 词条 + parseLogArchives 纯逻辑（node 实测）"
  t_contains "ok dict=11 parse=4" "$NODE_OUT" "11 条归档词条 en/ja 完整；parseLogArchives 排序/字段/过滤正确"
else
  echo "  - 未找到 node，跳过 i18n / parseLogArchives 深检"
fi

ASSET=$(ls "$ASSETS_DIR"/*.js 2>/dev/null | sed -n '1p')
if [ -n "$ASSET" ] && grep -q 'logarchives' "$ASSET" 2>/dev/null && grep -q '日志归档' "$ASSET" 2>/dev/null; then
  t_ok "构建产物 ${ASSET##*/} 含归档浏览器（已重建）"
else
  t_bad "构建产物缺归档浏览器（未重建？）"
fi

# ============================================================================
echo "== 2. logarchives：缺目录 / 空目录 / 排序 / 字段 / 过滤 =="
# ============================================================================
OUT=$(run_api "$WORK/no_such_dir" logarchives 2>/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [ "$OUT" = "count=0" ]; then
  t_ok "缺目录：exit 0 且只输出 count=0"
else
  t_bad "缺目录：rc=$RC out=[$OUT]"
fi

DIR="$WORK/logs"
mkdir -p "$DIR"
OUT=$(run_api "$DIR" logarchives 2>/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [ "$OUT" = "count=0" ]; then
  t_ok "空目录：exit 0 且只输出 count=0"
else
  t_bad "空目录：rc=$RC out=[$OUT]"
fi

# 固定 mtime（touch -t）：B/C 同秒（测名称降序），D 名称时间戳最大但 mtime 最老（测 mtime 优先）
A="$DIR/auto_hotspot-20261217-010203-111.log"
B="$DIR/auto_hotspot-20261217-020304-222.log"
C="$DIR/auto_hotspot-20261217-020304-333.log"
D="$DIR/auto_hotspot-20261217-090000-999.log"
printf 'A1\nA2\nA3\n' > "$A"
printf 'B1\nB2\n' > "$B"
printf 'C1\nC2\nC3\nC4\n' > "$C"
printf 'D1\n' > "$D"
touch -t 202612170102.03 "$A"
touch -t 202612170203.04 "$B"
touch -t 202612170203.04 "$C"
touch -t 202612170000.01 "$D"
printf 'x\n' > "$DIR/auto_hotspot-bad.log"
printf 'y\n' > "$DIR/other.log"

OUT=$(run_api "$DIR" logarchives 2>/dev/null); RC=$?
t_zero "$RC" "logarchives（有归档）退出 0"
t_eq "$(printf '%s\n' "$OUT" | sed -n '1p')" "count=4" "count=4（忽略非归档名）"
NAMES=$(printf '%s\n' "$OUT" | awk -F'|' '/^archive=/ { sub(/^archive=/, "", $1); print $1 }')
WANT_NAMES=$(printf '%s\n' \
  'auto_hotspot-20261217-020304-333.log' \
  'auto_hotspot-20261217-020304-222.log' \
  'auto_hotspot-20261217-010203-111.log' \
  'auto_hotspot-20261217-090000-999.log')
t_eq "$NAMES" "$WANT_NAMES" "按 mtime 新→旧，同秒按名称新→旧（C,B,A,D）"
t_eq "$(printf '%s\n' "$OUT" | grep -c '^archive=')" "4" "每个归档一行 archive=name|size|mtime"

LINE1=$(printf '%s\n' "$OUT" | sed -n '2p')
printf '%s\n' "$LINE1" | grep -Eq '^archive=auto_hotspot-20261217-020304-333\.log\|[0-9]+\|[0-9]+$'
t_zero $? "archive 行格式 archive=<name>|<size>|<mtime_epoch>（mtime 为数字）"
WANT_SIZE=$(wc -c < "$C" | tr -d ' \r')
GOT_SIZE=$(printf '%s\n' "$LINE1" | cut -d'|' -f2)
t_eq "$GOT_SIZE" "$WANT_SIZE" "archive 行 size = 归档真实字节数"
case "$OUT" in
  *auto_hotspot-bad.log*|*other.log*) t_bad "非归档名不应出现在列表里" ;;
  *) t_ok "非归档名（auto_hotspot-bad.log / other.log）被过滤" ;;
esac

# ============================================================================
echo "== 3. logarchive：行数/夹取/空态/校验/UTF-8 安全 =="
# ============================================================================
TNAME='auto_hotspot-20261217-040506-444.log'
T="$DIR/$TNAME"
awk 'BEGIN { for (i = 1; i <= 1100; i++) printf "line-%04d\n", i }' > "$T"

expect_tail() { # <label> <want_n> <first> <last> [lines-arg]
  local out rc n first last
  if [ $# -ge 5 ]; then
    out=$(run_api "$DIR" logarchive "$TNAME" "$5" 2>/dev/null)
  else
    out=$(run_api "$DIR" logarchive "$TNAME" 2>/dev/null)
  fi
  rc=$?
  n=$(printf '%s\n' "$out" | wc -l | tr -d ' \r')
  first=$(printf '%s\n' "$out" | sed -n '1p')
  last=$(printf '%s\n' "$out" | sed -n '$p')
  if [ "$rc" -eq 0 ] && [ "$n" -eq "$2" ] && [ "$first" = "$3" ] && [ "$last" = "$4" ]; then
    t_ok "$1"
  else
    t_bad "$1 (rc=$rc n=$n first=[$first] last=[$last])"
  fi
}
expect_tail "默认输出最后 300 行（1100 行归档 → 0801..1100）" 300 line-0801 line-1100
expect_tail "lines=5 → 最后 5 行" 5 line-1096 line-1100 5
expect_tail "lines=5000 夹到 1000 行（0101..1100）" 1000 line-0101 line-1100 5000
expect_tail "lines=0 夹到 1 行" 1 line-1100 line-1100 0
expect_tail "lines 非数字回落默认 300 行" 300 line-0801 line-1100 abc

EMPTY_NAME='auto_hotspot-20261217-050607-555.log'
: > "$DIR/$EMPTY_NAME"
OUT=$(run_api "$DIR" logarchive "$EMPTY_NAME" 10 2>/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [ -z "$OUT" ]; then
  t_ok "空归档：exit 0、输出为空"
else
  t_bad "空归档：rc=$RC out=[$OUT]"
fi

OUT=$(run_api "$DIR" logarchive auto_hotspot-20261217-999999-999.log 10 2>/dev/null); RC=$?
if [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -q 'ERR.*不存在'; then
  t_ok "缺文件：exit 非 0 且给出简短 ERR 错误"
else
  t_bad "缺文件：rc=$RC out=[$OUT]"
fi

bad_name() { # <name> <label>
  local out rc
  out=$(run_api "$DIR" logarchive "$1" 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '^ERR'; then
    t_ok "$2"
  else
    t_bad "$2 (rc=$rc out=[$out])"
  fi
}
bad_name '../x' "拒绝 ../x（路径穿越）"
bad_name 'a/b' "拒绝 a/b（含 /）"
bad_name '' "拒绝空名称"
bad_name 'x.log' "拒绝 x.log（非 auto_hotspot- 前缀）"
bad_name 'auto_hotspot-x.log' "拒绝 auto_hotspot-x.log（时间戳形状不对）"
bad_name 'auto_hotspot-20261217-010203..log' "拒绝含 .. 的名称"
bad_name 'auto_hotspot-20261217-010203-111.log/../../x' "拒绝带子路径的归档名"

UNAME='auto_hotspot-20261217-060708-666.log'
U="$DIR/$UNAME"
printf 'ok-✓-已接电\na\033[31mb\000c\n' > "$U"
EXPECTED=$(printf 'ok-✓-已接电\na[31mbc')
WANT_BYTES=$(printf 'ok-✓-已接电\na[31mbc\n' | wc -c | tr -d ' \r')
OUTFILE="$WORK/utf8.out"
run_api "$DIR" logarchive "$UNAME" 10 > "$OUTFILE" 2>/dev/null; RC=$?
GOT=$(cat "$OUTFILE")
t_eq "$GOT" "$EXPECTED" "NUL/ANSI 控制字节被清掉、UTF-8 原样保留"
t_eq "$(wc -c < "$OUTFILE" | tr -d ' \r')" "$WANT_BYTES" "输出字节数与清理后的内容一致（无 NUL/ESC 残留）"

FN=$(sed -n '/^do_logarchive()/,/^}/p' "$API")
if printf '%s\n' "$FN" | grep -q 'tail -n' && ! printf '%s\n' "$FN" | grep -q 'cat "\$f"'; then
  t_ok "do_logarchive 用 tail -n 限量读取，不 cat 整文件"
else
  t_bad "do_logarchive 没有用 tail 限量（或仍 cat 整文件）"
fi
if printf '%s\n' "$FN" | grep -q 'lines="${2:-300}"' && printf '%s\n' "$FN" | grep -q -- '-gt 1000'; then
  t_ok "do_logarchive 默认 300 行、上限 1000"
else
  t_bad "do_logarchive 默认值/上限缺失"
fi

t_summary
