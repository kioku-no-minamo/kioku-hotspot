#!/system/bin/sh
# tests/test_webui_schema.sh —— WebUI 配置表单 schema 与 conf/config.schema.tsv 的键覆盖回归
#
# 覆盖：schema.js/check 脚本存在；package.json 有 check:schema 入口；
#       node 可用时：113 键一致、类型映射/enum/secret 校验通过，自检通过，删一行 TSV 会报缺失并非 0 退出。
#       node 不存在时跳过（schema.js 是静态 ESM，不需要 npm install / node_modules）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

UI_SCHEMA="$ROOT/webui/src/lib/schema.js"
CHECK="$ROOT/webui/tools/check-schema.mjs"
TSV="$ROOT/conf/config.schema.tsv"
PKG="$ROOT/webui/package.json"

t_file "$UI_SCHEMA" "webui/src/lib/schema.js 存在"
t_file "$CHECK" "webui/tools/check-schema.mjs 存在"
t_file "$TSV" "conf/config.schema.tsv 存在"
t_file "$PKG" "webui/package.json 存在"

# 回归入口（纯文本检查，不依赖 node/npm）
if grep -q '"check:schema"[[:space:]]*:[[:space:]]*"node tools/check-schema.mjs"' "$PKG" 2>/dev/null; then
  t_ok "webui/package.json 有 check:schema 脚本"
else
  t_bad "webui/package.json 缺 check:schema 脚本"
fi

if ! command -v node >/dev/null 2>&1; then
  echo "  - 未找到 node，跳过 WebUI schema 比对（CI 需安装 node）"
  t_summary
  exit $?
fi

# 正常路径：113 键必须完全一致（从 webui/ 目录跑，模拟 npm run check:schema）
OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs 2>&1); RC=$?
echo "$OUT" | sed 's/^/    /'
t_zero "$RC" "node tools/check-schema.mjs 退出 0（WebUI 与 TSV 一致）"
t_contains "113" "$OUT" "输出包含 113 键计数"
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

t_summary
