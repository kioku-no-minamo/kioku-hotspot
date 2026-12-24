#!/system/bin/sh
# tests/test_webui_schema.sh —— WebUI 配置表单 schema 与 conf/config.schema.tsv 的键覆盖回归
#                          + SCHEMA 文案（title/label/hint/选项标签）的 i18n（en/ja）覆盖回归
#
# 覆盖：schema.js / check-schema.mjs / check-i18n.mjs 存在；package.json 有 check:schema 与 check:i18n 入口；
#       node 可用时：114 键一致、类型映射/enum/secret 校验通过，自检通过，删一行 TSV 会报缺失并非 0 退出；
#       i18n：schema 文案 0 缺失、en/ja 非空且不与原文相同（产品名/同形汉字词白名单）、tf() 实测一致、单位覆盖，自检通过。
#       node 不存在时跳过（schema.js 是静态 ESM，不需要 npm install / node_modules）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

UI_SCHEMA="$ROOT/webui/src/lib/schema.js"
CHECK="$ROOT/webui/tools/check-schema.mjs"
I18N_CHECK="$ROOT/webui/tools/check-i18n.mjs"
I18N_SRC="$ROOT/webui/src/lib/i18n.js"
TSV="$ROOT/conf/config.schema.tsv"
PKG="$ROOT/webui/package.json"

t_file "$UI_SCHEMA" "webui/src/lib/schema.js 存在"
t_file "$CHECK" "webui/tools/check-schema.mjs 存在"
t_file "$I18N_CHECK" "webui/tools/check-i18n.mjs 存在"
t_file "$I18N_SRC" "webui/src/lib/i18n.js 存在"
t_file "$TSV" "conf/config.schema.tsv 存在"
t_file "$PKG" "webui/package.json 存在"

# 回归入口（纯文本检查，不依赖 node/npm）
if grep -q '"check:schema"[[:space:]]*:[[:space:]]*"node tools/check-schema.mjs"' "$PKG" 2>/dev/null; then
  t_ok "webui/package.json 有 check:schema 脚本"
else
  t_bad "webui/package.json 缺 check:schema 脚本"
fi
if grep -q '"check:i18n"[[:space:]]*:[[:space:]]*"node tools/check-i18n.mjs"' "$PKG" 2>/dev/null; then
  t_ok "webui/package.json 有 check:i18n 脚本"
else
  t_bad "webui/package.json 缺 check:i18n 脚本"
fi

if ! command -v node >/dev/null 2>&1; then
  echo "  - 未找到 node，跳过 WebUI schema 比对（CI 需安装 node）"
  t_summary
  exit $?
fi

# 正常路径：114 键必须完全一致（从 webui/ 目录跑，模拟 npm run check:schema）
OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs 2>&1); RC=$?
echo "$OUT" | sed 's/^/    /'
t_zero "$RC" "node tools/check-schema.mjs 退出 0（WebUI 与 TSV 一致）"
t_contains "114" "$OUT" "输出包含 114 键计数"
t_contains "缺失: 0" "$OUT" "无缺失键"
t_contains "多余: 0" "$OUT" "无多余键"

# 自检：缺键/多余/重复/类型错配的判定本身有效
OUT3=$(cd "$ROOT/webui" && node tools/check-schema.mjs --self-test 2>&1); RC3=$?
echo "$OUT3" | sed 's/^/    /'
t_zero "$RC3" "node tools/check-schema.mjs --self-test 通过"

# 负例：TSV 副本多一行 / 少一行，必须分别报「缺失」「多余」并退出 1（证明检查真的在比对）
WORK="${TMPDIR:-/tmp}/ah_test_webui_schema.$$"
rm -rf "$WORK"; mkdir -p "$WORK" || { t_bad "无法创建临时目录 $WORK"; t_summary; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM
cp "$TSV" "$WORK/tsv.extra" || { t_bad "无法复制 TSV"; t_summary; exit 1; }
printf 'FAKE_NEW_KEY\tbool\t0|1\t0\t1\t0\tfake\n' >> "$WORK/tsv.extra"
OUT2=$(node "$CHECK" --tsv "$WORK/tsv.extra" 2>&1); RC2=$?
echo "$OUT2" | sed 's/^/    /'
t_nonzero "$RC2" "TSV 多出 FAKE_NEW_KEY 后检查退出非 0"
t_contains "FAKE_NEW_KEY" "$OUT2" "缺失清单指出 FAKE_NEW_KEY"
t_contains "缺失: 1" "$OUT2" "缺失计数为 1"

awk -F '\t' 'NR == 1 || $1 != "DNS_PROBE_EVERY"' "$TSV" > "$WORK/tsv.missing"
OUT3=$(node "$CHECK" --tsv "$WORK/tsv.missing" 2>&1); RC3=$?
echo "$OUT3" | sed 's/^/    /'
t_nonzero "$RC3" "删掉 DNS_PROBE_EVERY 后检查退出非 0"
t_contains "DNS_PROBE_EVERY" "$OUT3" "多余清单指出 DNS_PROBE_EVERY"
t_contains "多余: 1" "$OUT3" "多余计数为 1"

# i18n 覆盖：round-3 新增的组标题 / label / hint / 选项标签必须全有 en/ja 词条。
# 页面级 smoke 只渲染「基本」页，高级页折叠着的字段抓不到；这里静态 + tf() 实跑兜底。
OUT4=$(cd "$ROOT/webui" && node tools/check-i18n.mjs 2>&1); RC4=$?
echo "$OUT4" | sed 's/^/    /'
t_zero "$RC4" "node tools/check-i18n.mjs 退出 0（SCHEMA 文案 en/ja 覆盖完整）"
t_contains "22 标题 / 114 标签 / 101 提示 / 5 选项" "$OUT4" "i18n 覆盖 22 标题 / 114 标签 / 101 提示 / 5 选项"
t_contains "缺失: 0" "$OUT4" "i18n 无缺失词条"
t_contains "tf() 实测与词条一致" "$OUT4" "tf() 实测与词条一致（无子串误伤）"
t_contains "tf() 实测: en / ja / es" "$OUT4" "i18n 实测覆盖 en/ja/es 三语"
t_not_contains "FAIL:" "$OUT4" "i18n 检查无 FAIL"

# 自检：缺词条/空译文/同文/en 中文残留/缺单位/tf() 错译的判定本身有效
OUT5=$(cd "$ROOT/webui" && node tools/check-i18n.mjs --self-test 2>&1); RC5=$?
echo "$OUT5" | sed 's/^/    /'
t_zero "$RC5" "node tools/check-i18n.mjs --self-test 通过"

t_summary
