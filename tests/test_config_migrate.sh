#!/system/bin/sh
# tests/test_config_migrate.sh —— config-validate --missing + config-migrate.sh 离线测试
#
# 覆盖：--missing（117 example=0；subset 数量/键名/默认值/schema 顺序）；
#       config-migrate --dry-run 不改文件不建备份；真迁移只追加（已有自定义值/注释/未知键/顺序
#       原样保留）、空/字符串/整数/bool/含空格默认值示例、备份=原文件、原子替换、幂等
#       （第二次 added=0 且不新增备份/不改文件）、--no-backup、无尾换行、CRLF TSV/config、
#       特殊字符安全引号（enum 校验解码值）、控制字符拒绝、坏 file/schema/usage 退出码、
#       迁移后 config-validate 0 error（有 error 时 exit 1 且保留备份）、默认 MODDIR 路径。
# 全部在 mktemp 临时目录操作；绝不碰真实 config.conf，也不创建仓库内 config.conf。
set -u
LC_ALL=C
export LC_ALL
TZ=UTC
export TZ
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
export AH_TEST_SH="$SELF_SH"
. "$TESTDIR/lib/testlib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ah_test_config_migrate.XXXXXX") || {
  echo "!! mktemp -d 失败" >&2
  exit 1
}
trap 'rm -rf "$WORK"' EXIT INT TERM

CM="$ROOT/tools/config-migrate.sh"
CV="$ROOT/tools/config-validate.sh"
SCHEMA="$ROOT/conf/config.schema.tsv"
EXAMPLE="$ROOT/config.conf.example"

OUT=""
ERR=""
RC=0
run_at() {
  _script=$1
  shift
  "$SELF_SH" "$_script" "$@" > "$WORK/.out" 2> "$WORK/.err"
  RC=$?
  OUT=$(cat "$WORK/.out")
  ERR=$(cat "$WORK/.err")
}
run_cm() { run_at "$CM" "$@"; }
run_cv() { run_at "$CV" "$@"; }

# ---------------------------------------------------------------- 入口 / 用法
t_file "$CM" "tools/config-migrate.sh 存在"
"$SELF_SH" -n "$CV" >/dev/null 2>&1 && "$SELF_SH" -n "$CM" >/dev/null 2>&1
t_zero $? "config-validate.sh / config-migrate.sh sh -n 通过"
run_cm --help
t_eq "$RC-$(printf '%s\n' "$OUT" | grep -c '^用法: config-migrate.sh')" "0-1" "config-migrate --help 退出 0 并打印用法"

# ---------------------------------------------------------------- --missing
TINY="$WORK/tiny.conf"
printf 'HOTSPOT_SSID="tiny"\nPOLL_INTERVAL=30\nVPN_SHARE=auto\n' > "$TINY"

run_cv --example --missing
t_eq "$RC|$OUT" "0|missing=0" "--missing 在 117 键 example 上：exit 0、只输出 missing=0"

run_cv --file "$TINY" --missing --summary
t_eq "$RC|$(printf '%s\n' "$OUT" | tail -n 1)" "0|$TINY: keys=3 errors=0 warnings=0 missing=114" \
     "subset --missing --summary：exit 0、keys=3 / missing=114"

MFIELDS=$(printf '%s\n' "$OUT" | awk -F '\t' '
  /^MISSING\t/ {
    n++
    if (n == 1 && $2 == "MIN_BATTERY_LEVEL" && $3 == "int" && $4 == "50") first = 1
    if ($2 == "SOFTAP_NOTIFY_OPT" && $3 == "bool" && $4 == "1") last = 1
    if ($2 == "BEACON_MAC" && $3 == "maclist" && $4 == "-") empty = 1
    if ($2 == "DNS_PROBE_EXPECT" && $3 == "ipv4list" && $4 == "1.1.1.1 1.0.0.1") space = 1
    if ($2 == "POLL_INTERVAL") present = 1
  }
  END { print n + 0, first + 0, last + 0, empty + 0, space + 0, present + 0 }')
t_eq "$MFIELDS" "114 1 1 1 1 0" \
     "MISSING 行：114 行、schema 顺序、键名/类型/default（空=-、空格原样）、不列已有键"

# ---------------------------------------------------------------- 迁移夹具
# 8 个 schema 键（含自定义值、export 形式）⇒ 缺 109 键，最终 117 键（未知键另见专门用例）。
SMALL="$WORK/small.conf"
cat > "$SMALL" <<'EOF'
# 旧设备自定义配置（旧版 66 键子集风格）——注释/自定义值/顺序都必须保留
HOTSPOT_SSID="My Home WiFi"
HOTSPOT_SECURITY="wpa2"
HOTSPOT_PASSWORD="p@ss$w0rd`x#y"
export POLL_INTERVAL=17   # 自定义轮询
NETMON=0
VPN_SHARE=off
SPLIT_DIRECT="deepseek.com example.cn"
BEACON_MAC=
EOF
cp "$SMALL" "$WORK/small.orig"

# ---------------------------------------------------------------- dry-run
DRY="$WORK/dry.conf"
cp "$SMALL" "$DRY"
run_cm --dry-run --file "$DRY"
t_eq "$RC|$(printf '%s\n' "$OUT" | tail -n 1)" "0|added=109 total=117 backup=none dry_run=1" \
     "dry-run：exit 0、added=109 total=117 backup=none dry_run=1"
if cmp -s "$WORK/small.orig" "$DRY" && [ -z "$(ls "$DRY".bak.* 2>/dev/null)" ]; then
  t_ok "dry-run 不改原文件、不建备份"
else
  t_bad "dry-run 改了原文件或建了备份"
fi

# ---------------------------------------------------------------- 真迁移
MIG="$WORK/mig.conf"
cp "$SMALL" "$MIG"
run_cm --file "$MIG"
t_zero "$RC" "真迁移 --file：退出 0（迁移后校验无 error）"
t_contains "added=109 total=117 backup=" "$OUT" "迁移摘要：added=109 total=117 backup=<path>"
t_contains "keys=117 errors=0 warnings=0" "$OUT" "迁移后自动跑 config-validate --summary：keys=117 / 0 error / 0 warning"

BK=$(printf '%s\n' "$OUT" | sed -n 's/^added=.* backup=//p')
BK_OK=0
if [ -f "$BK" ] && cmp -s "$WORK/small.orig" "$BK"; then
  case "${BK##*/}" in
    mig.conf.bak.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) BK_OK=1 ;;
  esac
fi
t_eq "$BK_OK" "1" "备份 <file>.bak.<YYYYmmdd-HHMMSS> 存在且内容=迁移前原文件"

ORIG_LINES=$(wc -l < "$WORK/small.orig" | tr -d ' \t\r')
head -n "$ORIG_LINES" "$MIG" > "$WORK/prefix"
if cmp -s "$WORK/small.orig" "$WORK/prefix"; then
  t_ok "已有键/自定义值/注释/顺序原样保留（迁移后文件前缀=原文件）"
else
  t_bad "已有内容被改动（迁移后前缀 != 原文件）"
fi

awk '/^# ---- config-migrate /{f=1;next} f{print}' "$MIG" > "$WORK/added.lines"
ADDED_LINES=$(wc -l < "$WORK/added.lines" | tr -d ' \t\r')
SAMPLE=$(grep -E '^(BEACON_ENABLE|BEACON_RSSI|PHONE_ALIAS_IP|NETMON_CLASH|MAX_CLIENTS|CPU_WATCH|DNS_PROBE_EXPECT|SOFTAP_NOTIFY_OPT)=' "$WORK/added.lines")
EXPECTED_SAMPLE=$(printf '%s\n' 'BEACON_ENABLE=0' 'BEACON_RSSI=-75' 'PHONE_ALIAS_IP=' \
  'NETMON_CLASH=127.0.0.1:9090' 'MAX_CLIENTS=0' 'CPU_WATCH=1' 'DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"' 'SOFTAP_NOTIFY_OPT=1')
t_eq "$ADDED_LINES|$SAMPLE" "109|$EXPECTED_SAMPLE" \
     "追加 109 行默认值正确：bool/int/空串/字符串/含空格引号，按 schema 顺序"

CMT=$(grep -c -E '^# ---- config-migrate [0-9]{4}-[0-9]{2}-[0-9]{2}: added 109 missing keys \(schema 117\) ----$' "$MIG")
t_eq "$CMT" "1" "注释头格式：config-migrate YYYY-MM-DD: added 109 missing keys (schema 117)"

# 未知键：同样只追加缺失的 schema 键；未知键原样保留并计入 total（117 + 1 = 118）。
UNK="$WORK/unk.conf"
cp "$WORK/small.orig" "$UNK"
printf '\n# 未知键/未知注释也必须保留\nZZ_UNKNOWN_KNOB=42\n' >> "$UNK"
run_cm --file "$UNK"
UNK_GOT=$(grep -c '^ZZ_UNKNOWN_KNOB=42$' "$UNK")
t_eq "$RC|$UNK_GOT|$(printf '%s\n' "$OUT" | grep -c -E '^(added=109 total=118 backup=)|keys=118 errors=0 warnings=1')" \
     "0|1|2" "未知键保留（仅 1 行）并计入 total=118：exit 0、0 error/1 warning"

# ---------------------------------------------------------------- 幂等
cp "$MIG" "$WORK/mig.snap"
run_cm --file "$MIG"
t_eq "$RC|$(printf '%s\n' "$OUT" | sed -n '1p')" "0|added=0 total=117 backup=none" \
     "第二次迁移幂等：exit 0、added=0 total=117 backup=none"
if cmp -s "$WORK/mig.snap" "$MIG"; then
  t_ok "幂等：第二次不改文件字节"
else
  t_bad "幂等失败：第二次改了文件"
fi
t_eq "$(ls "$MIG".bak.* 2>/dev/null | wc -l | tr -d ' \t\r')" "1" "幂等：不新增备份（仍 1 个）"

# ---------------------------------------------------------------- --no-backup + 无尾换行
NB="$WORK/nb.conf"
printf 'HOTSPOT_SSID="NoNL"\nPOLL_INTERVAL=30' > "$NB"
run_cm --file "$NB" --no-backup
t_eq "$RC|$(printf '%s\n' "$OUT" | sed -n '1p')|$(printf '%s\n' "$OUT" | grep -c 'keys=117 errors=0 warnings=0')" \
     "0|added=115 total=117 backup=none|1" \
     "--no-backup：exit 0、added=115 total=117 backup=none；迁移后校验 keys=117 / 0 error / 0 warning"
NB_LINE2=$(sed -n '2p' "$NB")
NB_LINE3=$(sed -n '3p' "$NB" | cut -c1-21)
t_eq "$(ls "$NB".bak.* 2>/dev/null | wc -l | tr -d ' \t\r')|$NB_LINE2|$NB_LINE3" \
     "0|POLL_INTERVAL=30|# ---- config-migrate" \
     "--no-backup 不建备份；无尾换行原末行完整、注释头另起一行"

# 权限保留：POSIX 文件系统且 chmod/stat 可用时才真正断言（本机 MSYS chmod 可能无效 → 跳过）。
if command -v chmod >/dev/null 2>&1 && command -v stat >/dev/null 2>&1; then
  cp "$WORK/small.orig" "$WORK/mode.conf"
  chmod 600 "$WORK/mode.conf" 2>/dev/null
  MODE_BEFORE=$(stat -c %a "$WORK/mode.conf" 2>/dev/null)
  if [ "$MODE_BEFORE" = "600" ]; then
    run_cm --file "$WORK/mode.conf"
    MODE_AFTER=$(stat -c %a "$WORK/mode.conf" 2>/dev/null)
    MODE_BK=$(stat -c %a "$WORK"/mode.conf.bak.* 2>/dev/null | head -n 1)
    t_eq "$RC|$MODE_AFTER|$MODE_BK" "0|600|600" \
         "temp+mv 原子替换：迁移后文件与备份均保留原权限 600"
  else
    t_ok "跳过权限保留断言（chmod 600 在本文件系统无效: $MODE_BEFORE）"
  fi
else
  t_ok "跳过权限保留断言（本机无 chmod/stat；POSIX CI/Android 会执行）"
fi

# ---------------------------------------------------------------- 自定义 schema：CRLF TSV/config + 特殊字符默认值
cat > "$WORK/special.lf.tsv" <<'EOF'
key	type	rule	default	allow_empty	secret	desc
SPECIAL_SPACE	string	-	hello world	1	0	含空格
SPECIAL_DOLLAR	enum	a$b`c"d\e|other	a$b`c"d\e	1	0	含特殊字符（enum 校验解码值）
SPECIAL_EMPTY	string	-	-	1	0	空默认
SPECIAL_BOOL	bool	0|1	1	1	0	布尔
EOF
awk '{ printf "%s\r\n", $0 }' "$WORK/special.lf.tsv" > "$WORK/special.schema.tsv"
printf 'SPECIAL_BOOL=0\r\n' > "$WORK/special.conf"
run_cm --file "$WORK/special.conf" --schema "$WORK/special.schema.tsv" --no-backup
t_eq "$RC|$(printf '%s\n' "$OUT" | sed -n '1p')" "0|added=3 total=4 backup=none" \
     "自定义 schema（CRLF TSV）+ CRLF config：exit 0、added=3 total=4"
t_contains "keys=4 errors=0 warnings=0" "$OUT" \
     "特殊默认值 round-trip：enum 规则命中解码后的值，已有 SPECIAL_BOOL=0 保留"
t_eq "$(sed -n '3,5p' "$WORK/special.conf")" \
     "$(printf '%s\n' 'SPECIAL_SPACE="hello world"' 'SPECIAL_DOLLAR="a\$b\`c\"d\\e"' 'SPECIAL_EMPTY=')" \
     "特殊默认值安全引号/转义：空格→双引号，\\\$ \\\` \\\" \\\\ 转义，空→KEY="

# 无法安全写入（default 含 CR 控制字符）：报错、不写任何内容、不建备份、stderr 点名键。
printf 'key\ttype\trule\tdefault\tallow_empty\tsecret\tdesc\nUNSAFE_X\tstring\t-\tbad\rvalue\t1\t0\tdesc\n' > "$WORK/unsafe.schema.tsv"
printf 'POLL_INTERVAL=30\n' > "$WORK/unsafe.conf"
cp "$WORK/unsafe.conf" "$WORK/unsafe.orig"
run_cm --file "$WORK/unsafe.conf" --schema "$WORK/unsafe.schema.tsv"
t_eq "$RC" "2" "default 含控制字符无法安全写入：拒绝迁移 exit 2"
UNSAFE_OK=0
if cmp -s "$WORK/unsafe.orig" "$WORK/unsafe.conf" && [ -z "$(ls "$WORK/unsafe.conf".bak.* 2>/dev/null)" ] \
   && printf '%s' "$ERR" | grep -q 'UNSAFE_X'; then
  UNSAFE_OK=1
fi
t_eq "$UNSAFE_OK" "1" "无法安全写入：原文件不变、不建备份、stderr 点名 UNSAFE_X"

# ---------------------------------------------------------------- 坏 file / schema / usage
RCS=""
"$SELF_SH" "$CM" --file "$WORK/nope.conf" >/dev/null 2>&1; RCS="$RCS $?"
"$SELF_SH" "$CM" --bogus >/dev/null 2>&1; RCS="$RCS $?"
"$SELF_SH" "$CM" --file >/dev/null 2>&1; RCS="$RCS $?"
t_eq "$RCS" " 2 2 2" "坏 file / 未知选项 / --file 缺参：均 exit 2"

printf 'key\ttype\trule\tdefault\tallow_empty\tsecret\tdesc\nDUP\tstring\t-\tx\t1\t0\td\nDUP\tstring\t-\ty\t1\t0\td\n' > "$WORK/dup.schema.tsv"
printf 'key\ttype\trule\tdefault\tallow_empty\tsecret\tdesc\nBADROW\tonlytwo\n' > "$WORK/bad.schema.tsv"
printf 'POLL_INTERVAL=30\n' > "$WORK/arg.conf"
RCS=""
"$SELF_SH" "$CM" --file "$WORK/arg.conf" --schema "$WORK/nope.schema.tsv" >/dev/null 2>&1; RCS="$RCS $?"
"$SELF_SH" "$CM" --file "$WORK/arg.conf" --schema "$WORK/bad.schema.tsv" >/dev/null 2>&1; RCS="$RCS $?"
"$SELF_SH" "$CM" --file "$WORK/arg.conf" --schema "$WORK/dup.schema.tsv" >/dev/null 2>&1; RCS="$RCS $?"
t_eq "$RCS" " 2 2 2" "坏 schema（不存在 / 列数不足 / 重复键）：均 exit 2"

# ---------------------------------------------------------------- 迁移后校验有 error：exit 1 + 保留备份
BAD="$WORK/bad.conf"
printf 'NETMON=yes\nPOLL_INTERVAL=30\n' > "$BAD"
cp "$BAD" "$WORK/bad.orig"
run_cm --file "$BAD"
t_eq "$RC" "1" "迁移后 config-validate 有 error：exit 1"
BAD_OUT_OK=$(printf '%s\n' "$OUT" | grep -c -E '^(added=115 total=117 backup=)|errors=1')
t_eq "$BAD_OUT_OK" "2" "校验失败路径仍完成追加（added=115 total=117）且校验输出 errors=1"
BADBK=$(printf '%s\n' "$OUT" | sed -n 's/^added=.* backup=//p')
BADBK_OK=0
if [ -f "$BADBK" ] && cmp -s "$WORK/bad.orig" "$BADBK" && printf '%s' "$ERR" | grep -q '已保留备份'; then
  BADBK_OK=1
fi
t_eq "$BADBK_OK" "1" "校验失败保留备份=原文件，stderr 说明已保留备份"

# ---------------------------------------------------------------- 默认目标：$MODDIR/config.conf + conf/config.schema.tsv
MOD="$WORK/mod"
mkdir -p "$MOD/tools" "$MOD/conf"
cp "$CM" "$MOD/tools/config-migrate.sh"
cp "$CV" "$MOD/tools/config-validate.sh"
cp "$SCHEMA" "$MOD/conf/config.schema.tsv"
printf 'POLL_INTERVAL=30\n' > "$MOD/config.conf"
run_at "$MOD/tools/config-migrate.sh"
t_eq "$RC|$(printf '%s\n' "$OUT" | sed -n '1p' | sed 's/\.bak\..*/.bak.<ts>/')" \
     "0|added=116 total=117 backup=$MOD/config.conf.bak.<ts>" \
     "默认目标：\$MODDIR/config.conf + conf/config.schema.tsv（exit 0、added=116 total=117）"
t_contains "keys=117 errors=0 warnings=0" "$OUT" "默认目标迁移后校验：keys=117 / 0 error / 0 warning"
t_eq "$(ls "$MOD"/config.conf.bak.* 2>/dev/null | wc -l | tr -d ' \t\r')" "1" "默认目标备份建在模块目录 config.conf.bak.*"

t_summary
