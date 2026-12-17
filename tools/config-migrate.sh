#!/system/bin/sh
# tools/config-migrate.sh —— 给旧 config.conf 补齐 schema 缺失键（只追加，不改已有内容）
#
# 背景：conf/config.schema.tsv 是权威 113 键；旧设备 config.conf 可能只有 66 键（缺键允许）。
#       缺键报告用 tools/config-validate.sh --missing；本工具按 schema default 把缺失键
#       追加到 config.conf 末尾，方便把旧配置补全到当前 schema。
#
# 行为：
#   - 先读 schema（key/type/rule/default/allow_empty/secret/desc）与目标 config 的活跃键；
#     只把 schema 中不存在的键按 schema 原顺序追加到末尾；已有键/注释/未知键/顺序原样保留
#     （原文件字节是迁移后文件的前缀；原文件末尾没有换行时只补一个换行再追加）。
#   - 每个缺失键用 schema default 生成 KEY=DEFAULT：default 为 "-" → KEY=；含空格或
#     非白名单字符 → 双引号包住并转义 \ " $ `（与 config.conf.example 风格/校验器解析一致）；
#     其他安全字符 → KEY=VALUE 原样。default 含控制字符等无法安全写入 → 报错、不写任何
#     内容、exit 2（不会只迁移一半）。
#   - 默认追加注释头 "# ---- config-migrate YYYY-MM-DD: added N missing keys (schema S) ----"；
#     --no-comment 关闭。
#   - 写前备份 <file>.bak.<YYYYmmdd-HHMMSS>（默认；重名时再追加 .1/.2…）；--no-backup 关闭。
#     只有实际新增（added>0）才写文件/建备份；同目录 temp + mv 原子替换，保留原权限。
#   - --dry-run：只把将追加的行（注释头 + KEY=DEFAULT）打印到 stdout；不写文件、不备份、
#     不跑校验（exit 0，除非用法/文件/schema 错）。
#   - 迁移后跑 tools/config-validate.sh --file <file> --summary（非 strict；schema 经
#     CONFIG_SCHEMA 传入）：有 error → exit 1 并在 stderr 说明；默认保留备份（--no-backup 时
#     没有备份可留）。warnings 不影响（仍 exit 0）。added=0 时也会跑校验，但绝不写文件/备份。
#
# 用法：
#   sh tools/config-migrate.sh --dry-run
#   sh tools/config-migrate.sh [--file PATH] [--schema PATH] [--no-backup] [--no-comment]
# 默认 --file $MODDIR/config.conf；--schema ${CONFIG_SCHEMA:-$MODDIR/conf/config.schema.tsv}。
# 也接受 --file=PATH / --schema=PATH。目标 config 必须已存在（本工具不创建新配置）。
#
# 输出（stdout，稳定可脚本消费）：
#   正常： added=N total=<迁移后不同活跃键数（含未知键）> backup=<备份路径|none>
#          随后是 config-validate 的输出（--summary 的 keys=/errors=/warnings= 行）。
#   dry-run：先输出将追加的行（无缺键时没有），末尾：
#          added=N total=<预计最终键数> backup=none dry_run=1
#   added=0：added=0 total=T backup=none（不写文件、不备份）+ 校验输出。
#   错误/说明走 stderr。
#
# 退出码：0 = 成功（含幂等 added=0 且校验无 error）；1 = 备份/写入/校验失败；2 = 用法/文件/schema 错。
set -u
LC_ALL=C
export LC_ALL

case "$0" in
  */*) SELF=${0%/*} ;;
  *) SELF=. ;;
esac
SELF_DIR=$(cd "$SELF" 2>/dev/null && pwd) || {
  echo "config-migrate: cannot locate tools directory" >&2
  exit 2
}
MODDIR=$(cd "$SELF_DIR/.." 2>/dev/null && pwd) || {
  echo "config-migrate: cannot locate module directory" >&2
  exit 2
}
VALIDATOR="$SELF_DIR/config-validate.sh"
SH_RUN=${AH_TEST_SH:-sh}

usage() {
  cat <<'USAGE'
用法: config-migrate.sh [选项]

  (无参)                迁移 $MODDIR/config.conf（按 $MODDIR/conf/config.schema.tsv）
  --file PATH           要迁移的 config（也可 --file=PATH）；默认 $MODDIR/config.conf
  --schema PATH         权威 schema（也可 --schema=PATH）；
                        默认 ${CONFIG_SCHEMA:-$MODDIR/conf/config.schema.tsv}
  --dry-run             只打印将追加的注释头与 KEY=DEFAULT；不写文件、不备份、不跑校验
  --no-backup           不创建 <file>.bak.<YYYYmmdd-HHMMSS>（默认创建）
  --no-comment          不追加 "# ---- config-migrate ... ----" 注释头
  -h, --help            显示本帮助

行为: 只把 schema 中缺失的键按 schema 顺序追加到文件末尾；已有键/注释/未知键/顺序不变。
      default "-" → KEY=；含空格/特殊字符 → 双引号+转义；default 含控制字符 → 报错 exit 2（不写）。
      仅 added>0 才写文件/备份；同目录 temp+mv 原子替换并保留权限；dry-run 不落盘。
      迁移后跑 config-validate.sh --file <file> --summary（非 strict，允许 warnings；有 error exit 1，
      默认保留备份）。added=0 时也跑校验但不写文件/不备份。
输出: added=N total=<最终不同活跃键数，含未知键> backup=<路径|none>
      dry-run 末尾: added=N total=T backup=none dry_run=1
      随后是 config-validate 的 --summary 输出（errors=/warnings=）。
退出码: 0 成功（含 added=0 且校验无 error）；1 备份/写入/校验失败；2 用法/文件/schema 错。
USAGE
}

DRY=0
NO_BACKUP=0
COMMENT=1
FILE=""
SCHEMA=""
HAVE_FILE=0
HAVE_SCHEMA=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --no-backup) NO_BACKUP=1; shift ;;
    --no-comment) COMMENT=0; shift ;;
    --file)
      [ "$HAVE_FILE" = 0 ] || { echo "config-migrate: 只能指定一个 --file" >&2; exit 2; }
      [ $# -ge 2 ] || { echo "config-migrate: --file 需要 PATH" >&2; exit 2; }
      [ -n "$2" ] || { echo "config-migrate: --file 的 PATH 不能为空" >&2; exit 2; }
      FILE=$2; HAVE_FILE=1; shift 2 ;;
    --file=*)
      [ "$HAVE_FILE" = 0 ] || { echo "config-migrate: 只能指定一个 --file" >&2; exit 2; }
      FILE=${1#--file=}
      [ -n "$FILE" ] || { echo "config-migrate: --file 的 PATH 不能为空" >&2; exit 2; }
      HAVE_FILE=1; shift ;;
    --schema)
      [ "$HAVE_SCHEMA" = 0 ] || { echo "config-migrate: 只能指定一个 --schema" >&2; exit 2; }
      [ $# -ge 2 ] || { echo "config-migrate: --schema 需要 PATH" >&2; exit 2; }
      [ -n "$2" ] || { echo "config-migrate: --schema 的 PATH 不能为空" >&2; exit 2; }
      SCHEMA=$2; HAVE_SCHEMA=1; shift 2 ;;
    --schema=*)
      [ "$HAVE_SCHEMA" = 0 ] || { echo "config-migrate: 只能指定一个 --schema" >&2; exit 2; }
      SCHEMA=${1#--schema=}
      [ -n "$SCHEMA" ] || { echo "config-migrate: --schema 的 PATH 不能为空" >&2; exit 2; }
      HAVE_SCHEMA=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --)
      shift
      if [ $# -gt 0 ]; then
        echo "config-migrate: 不接受位置参数: $1（请用 --file PATH）" >&2
        exit 2
      fi ;;
    -*)
      echo "config-migrate: 未知选项: $1" >&2
      exit 2 ;;
    *)
      echo "config-migrate: 不接受位置参数: $1（请用 --file PATH）" >&2
      exit 2 ;;
  esac
done

[ "$HAVE_FILE" = 1 ] || FILE="$MODDIR/config.conf"
[ "$HAVE_SCHEMA" = 1 ] || SCHEMA=${CONFIG_SCHEMA:-"$MODDIR/conf/config.schema.tsv"}

[ -f "$SCHEMA" ] || { echo "config-migrate: 找不到 schema: $SCHEMA" >&2; exit 2; }
[ -r "$SCHEMA" ] || { echo "config-migrate: schema 不可读: $SCHEMA" >&2; exit 2; }
[ -f "$FILE" ] || { echo "config-migrate: 找不到配置文件: $FILE" >&2; exit 2; }
[ -r "$FILE" ] || { echo "config-migrate: 配置文件不可读: $FILE" >&2; exit 2; }
[ -f "$VALIDATOR" ] || { echo "config-migrate: 找不到 config-validate.sh: $VALIDATOR" >&2; exit 2; }
if ! command -v "$SH_RUN" >/dev/null 2>&1; then
  echo "config-migrate: 找不到用于运行校验的 sh: $SH_RUN" >&2
  exit 2
fi

TODAY=$(date '+%Y-%m-%d') || { echo "config-migrate: date 运行失败" >&2; exit 1; }

WORK_TMP=""
TMPFILE=""
cleanup() {
  [ -n "$WORK_TMP" ] && rm -rf "$WORK_TMP" 2>/dev/null
  [ -n "$TMPFILE" ] && rm -f "$TMPFILE" 2>/dev/null
  return 0
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ah_config_migrate.XXXXXX" 2>/dev/null) || {
  WORK_TMP="${TMPDIR:-/tmp}/ah_config_migrate.$$"
  rm -rf "$WORK_TMP" 2>/dev/null
  mkdir -p "$WORK_TMP" || { echo "config-migrate: 无法创建临时目录: $WORK_TMP" >&2; exit 1; }
}
BLOCK="$WORK_TMP/block"

# ------------------------------------------------------------------ 读 schema + config，算迁移计划
# stdout 仅输出一行元数据: "<schema 键数> <新增键数> <迁移后不同活跃键数>"
# 需要追加的赋值行按 schema 顺序写入 $BLOCK。任何 schema/读取错误 exit 2（此时不写目标文件）。
META=$(awk -v schema="$SCHEMA" -v cfg="$FILE" -v block="$BLOCK" '
BEGIN {
  CR = sprintf("%c", 13)
  BARE = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:@+,=%-"
  nschema = 0; bad = 0; r = 0

  while ((r = (getline line < schema)) > 0) {
    while (length(line) > 0 && substr(line, length(line), 1) == CR) line = substr(line, 1, length(line) - 1)
    if (line == "" || substr(line, 1, 1) == "#") continue
    nf = split(line, C, "\t")
    if (C[1] == "key") continue
    if (nf < 7) {
      print "config-migrate: schema 行列数不足 (" nf "): " line > "/dev/stderr"
      bad = 1; continue
    }
    k = C[1]; t = C[2]; d = C[4]
    if (k !~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
      print "config-migrate: schema 键名非法: " k > "/dev/stderr"
      bad = 1; continue
    }
    if (k in stype) {
      print "config-migrate: schema 重复键: " k > "/dev/stderr"
      bad = 1; continue
    }
    if (t !~ /^(bool|int|num|enum|string|ipv4|ipv4list|mac|maclist|macset|mfrlist|maplist|domainlist|iface|pkg|host|uid|vpn_dns|vipaddr)$/) {
      print "config-migrate: schema 未知类型: " k " type=" t > "/dev/stderr"
      bad = 1
    }
    if (C[5] != "0" && C[5] != "1") {
      print "config-migrate: schema allow_empty 非 0/1: " k > "/dev/stderr"
      bad = 1
    }
    if (C[6] != "0" && C[6] != "1") {
      print "config-migrate: schema secret 非 0/1: " k > "/dev/stderr"
      bad = 1
    }
    if (d == "") {
      print "config-migrate: schema default 为空（空值应写 -）: " k > "/dev/stderr"
      bad = 1
    }
    order[++nschema] = k
    stype[k] = t; srule[k] = C[3]; sdef[k] = d
    sallow[k] = C[5]; ssecret[k] = C[6]; sdesc[k] = C[7]
  }
  if (r < 0) { print "config-migrate: 读取 schema 失败: " schema > "/dev/stderr"; bad = 1 }
  close(schema)
  if (!bad && nschema == 0) { print "config-migrate: schema 为空: " schema > "/dev/stderr"; bad = 1 }
  if (bad) exit 2

  # 现有 config 的活跃键：行首（可带空白）KEY= / KEY = / export KEY=；注释行不算。
  ndistinct = 0; r = 0
  while ((r = (getline line < cfg)) > 0) {
    while (length(line) > 0 && substr(line, length(line), 1) == CR) line = substr(line, 1, length(line) - 1)
    s = line
    gsub(/^[ \t]+/, "", s)
    if (s == "" || substr(s, 1, 1) == "#") continue
    if (s ~ /^export[ \t]+/) {
      sub(/^export[ \t]+/, "", s)
      gsub(/^[ \t]+/, "", s)
    }
    if (s ~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*=/) {
      k = s
      sub(/[ \t]*=.*/, "", k)
      if (!(k in present)) { present[k] = 1; ndistinct++ }
    }
  }
  if (r < 0) { print "config-migrate: 读取配置文件失败: " cfg > "/dev/stderr"; exit 2 }
  close(cfg)

  nadded = 0; encok = 1
  for (i = 1; i <= nschema; i++) {
    k = order[i]
    if (k in present) continue
    v = sdef[k]
    if (v == "-") {
      assignment = k "="
    } else {
      n = length(v)
      unsafe = 0
      for (j = 1; j <= n; j++) {
        c = substr(v, j, 1)
        if (c < " ") { unsafe = 1; break }
      }
      if (unsafe) {
        print "config-migrate: schema default 含控制字符，无法安全写入: " k > "/dev/stderr"
        encok = 0
        continue
      }
      bare = 1
      for (j = 1; j <= n; j++) {
        c = substr(v, j, 1)
        if (index(BARE, c) == 0) { bare = 0; break }
      }
      if (bare) {
        assignment = k "=" v
      } else {
        q = ""
        for (j = 1; j <= n; j++) {
          c = substr(v, j, 1)
          if (c == "\\" || c == "\"" || c == "$" || c == "`") q = q "\\" c
          else q = q c
        }
        assignment = k "=\"" q "\""
      }
    }
    nadded++
    addline[nadded] = assignment
  }
  if (!encok) exit 2

  if (nadded > 0) {
    for (i = 1; i <= nadded; i++) print addline[i] > block
    close(block)
  }
  total = ndistinct + nadded
  printf "%d %d %d\n", nschema, nadded, total
  exit 0
}
') || { rc=$?; exit "$rc"; }

set -- $META
if [ $# -ne 3 ]; then
  echo "config-migrate: 内部错误: 无法解析迁移计划" >&2
  exit 1
fi
NSCHEMA=$1
NADDED=$2
TOTAL=$3
case "$NSCHEMA$NADDED$TOTAL" in
  *[!0-9]*) echo "config-migrate: 内部错误: 迁移计划不是数字: $META" >&2; exit 1 ;;
esac

# 输出一段“将追加的内容”：可选注释头 + 缺失键赋值行。
print_block() {
  if [ "$COMMENT" = 1 ]; then
    printf '# ---- config-migrate %s: added %s missing keys (schema %s) ----\n' "$TODAY" "$NADDED" "$NSCHEMA"
  fi
  cat "$BLOCK"
}

# ------------------------------------------------------------------ dry-run
if [ "$DRY" = 1 ]; then
  if [ "$NADDED" -gt 0 ]; then
    print_block
  fi
  printf 'added=%s total=%s backup=none dry_run=1\n' "$NADDED" "$TOTAL"
  exit 0
fi

# ------------------------------------------------------------------ 幂等：没有缺失键
if [ "$NADDED" -eq 0 ]; then
  printf 'added=0 total=%s backup=none\n' "$TOTAL"
  CONFIG_SCHEMA="$SCHEMA" "$SH_RUN" "$VALIDATOR" --file "$FILE" --summary
  VRC=$?
  if [ "$VRC" -ne 0 ]; then
    echo "config-migrate: 迁移后校验失败 (config-validate rc=$VRC)；没有缺失键、未修改文件、无备份" >&2
    exit 1
  fi
  exit 0
fi

# ------------------------------------------------------------------ 真迁移
# 1) 写前备份（默认）
BACKUP="none"
if [ "$NO_BACKUP" = 0 ]; then
  TS=$(date '+%Y%m%d-%H%M%S') || { echo "config-migrate: date 运行失败（未修改原文件）" >&2; exit 1; }
  BP="$FILE.bak.$TS"
  n=1
  while [ -e "$BP" ] || [ -L "$BP" ]; do
    BP="$FILE.bak.$TS.$n"
    n=$((n + 1))
  done
  cp -p "$FILE" "$BP" || {
    echo "config-migrate: 无法创建备份: $BP（未修改原文件）" >&2
    exit 1
  }
  BACKUP=$BP
fi

# 2) 同目录临时文件：复制原文件（保留权限）→ 追加 → 原子替换。
LAST_NL=1
if [ -s "$FILE" ]; then
  case "$(tail -c 1 "$FILE" 2>/dev/null | wc -l | tr -d ' \t\r')" in
    0) LAST_NL=0 ;;
  esac
fi

TMPFILE=$(mktemp "$FILE.migrate.XXXXXX" 2>/dev/null) || {
  TMPFILE="$FILE.migrate.$$"
  if [ -e "$TMPFILE" ]; then
    echo "config-migrate: 无法创建临时文件: $TMPFILE（未修改原文件）" >&2
    exit 1
  fi
  (set -C; : > "$TMPFILE") 2>/dev/null || {
    echo "config-migrate: 无法创建临时文件: $TMPFILE（未修改原文件）" >&2
    exit 1
  }
}

if ! cp -p "$FILE" "$TMPFILE"; then
  echo "config-migrate: 无法写入临时文件: $TMPFILE（未修改原文件）" >&2
  exit 1
fi
{
  if [ "$LAST_NL" = 0 ]; then
    printf '\n'
  fi
  print_block
} >> "$TMPFILE" || {
  echo "config-migrate: 追加迁移内容失败（未修改原文件）" >&2
  exit 1
}
if ! mv -f "$TMPFILE" "$FILE"; then
  echo "config-migrate: 原子替换失败（原文件未修改）: $FILE" >&2
  exit 1
fi
TMPFILE=""

# 3) primary 机器可读摘要，然后跑校验（非 strict；允许 warning）。
printf 'added=%s total=%s backup=%s\n' "$NADDED" "$TOTAL" "$BACKUP"
CONFIG_SCHEMA="$SCHEMA" "$SH_RUN" "$VALIDATOR" --file "$FILE" --summary
VRC=$?
if [ "$VRC" -ne 0 ]; then
  if [ "$BACKUP" != "none" ]; then
    echo "config-migrate: 迁移后校验失败 (config-validate rc=$VRC)；已保留备份: $BACKUP" >&2
    echo "config-migrate: 回滚命令: cp -p \"$BACKUP\" \"$FILE\"" >&2
  else
    echo "config-migrate: 迁移后校验失败 (config-validate rc=$VRC)；未创建备份（--no-backup），请手工修复" >&2
  fi
  exit 1
fi
exit 0
