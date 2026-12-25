#!/system/bin/sh
# tests/test_i18n_docs.sh —— 2.07/2.08：README 五语 / docs 整理 / WebUI 西语 l10n / 语言按钮循环
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

echo "== 1. 五语 README：导航、结构、当前版本、许可 =="
for _f in README.md README.zh.md README.ja.md README.es.md README.la.md; do
  t_file "$ROOT/$_f" "$_f 存在"
  _t=$(cat "$ROOT/$_f" 2>/dev/null || true)
  _head=$(sed -n '1p' "$ROOT/$_f" 2>/dev/null)
  for _link in README.md README.zh.md README.ja.md README.es.md README.la.md; do
    if [ "$_link" = "$_f" ]; then
      case "$_head" in
        *"**"*) t_ok "$_f 顶栏标记当前语言 $_link" ;;
        *) t_bad "$_f 顶栏未标记当前语言 $_link" ;;
      esac
    else
      case "$_head" in
        *"($_link)"*) t_ok "$_f 顶栏链接 $_link" ;;
        *) t_bad "$_f 顶栏缺 $_link 链接" ;;
      esac
    fi
  done
  t_contains "2026-12-25" "$_t" "$_f 日期为 2026-12-25"
  t_contains "v2.08" "$_t" "$_f footer 为 v2.08"
  t_contains "| 2.07 |" "$_t" "$_f 有 2.07 版本行"
  t_contains "| 2.08 |" "$_t" "$_f 有 2.08 版本行"
  t_contains "docs/79-multilingual-readmes-spanish-l10n-language-cycle.md" "$_t" "$_f 链接 docs/79"
  t_contains "docs/80-force-mode-schedule-auto-off-notify.md" "$_t" "$_f 链接 docs/80"
  _h=$(grep -c '^## ' "$ROOT/$_f" 2>/dev/null)
  t_eq "$_h" "8" "$_f 有 8 个二级标题"
  t_not_contains "| 1.0 |" "$_t" "$_f 不再携带旧版巨型 changelog"
done
t_contains '**English**' "$(sed -n '1p' "$ROOT/README.md")" "README.md 标记 English"
t_contains '**简体中文**' "$(sed -n '1p' "$ROOT/README.zh.md")" "README.zh.md 标记简体中文"
t_contains '**日本語**' "$(sed -n '1p' "$ROOT/README.ja.md")" "README.ja.md 标记日本語"
t_contains '**Español**' "$(sed -n '1p' "$ROOT/README.es.md")" "README.es.md 标记 Español"
t_contains '**Latina**' "$(sed -n '1p' "$ROOT/README.la.md")" "README.la.md 标记 Latina"
t_contains 'enable **Kioku Hotspot** under "Superuser"' "$(cat "$ROOT/README.md")" "README.md 品牌残留已修（Kioku Hotspot）"

echo "== 2. 完整 changelog 归档与 docs 索引 =="
for _f in docs/CHANGELOG.md docs/CHANGELOG.zh.md docs/CHANGELOG.ja.md; do
  t_file "$ROOT/$_f" "$_f 存在"
done
t_contains "| 2.06 |" "$(cat "$ROOT/docs/CHANGELOG.md")" "英文归档含 2.06"
t_contains "| 1.0 |" "$(cat "$ROOT/docs/CHANGELOG.md")" "英文归档保留到 1.0"
t_contains "| 1.75 |" "$(cat "$ROOT/docs/CHANGELOG.zh.md")" "中文归档保留到 1.75"
t_contains "| 1.75 |" "$(cat "$ROOT/docs/CHANGELOG.ja.md")" "日文归档保留到 1.75"
t_not_contains "](docs/" "$(cat "$ROOT/docs/CHANGELOG.md")" "归档内旧 docs/... 链接已改为相对 docs"
t_not_contains "](docs/" "$(cat "$ROOT/docs/CHANGELOG.zh.md")" "中文归档内旧 docs/... 链接已改为相对 docs"
t_not_contains "](docs/" "$(cat "$ROOT/docs/CHANGELOG.ja.md")" "日文归档内旧 docs/... 链接已改为相对 docs"
t_contains "当前版本 **2.08**" "$(cat "$ROOT/docs/README.md")" "docs 索引标当前版本 2.08"
t_contains "最后更新：2026-12-25（2.08）" "$(cat "$ROOT/docs/README.md")" "docs 索引 footer 当前"
t_contains "| 79 |" "$(cat "$ROOT/docs/README.md")" "docs 索引含 79"
t_contains "| 80 |" "$(cat "$ROOT/docs/README.md")" "docs 索引含 80"
t_contains "## 历史归档" "$(cat "$ROOT/docs/README.md")" "docs 索引含历史归档小节"
awk -F'|' '
  /^\| [0-9][0-9] \|/ {
    n = $2 + 0
    if (n <= prev) bad = 1
    prev = n; c++
  }
  END { exit (c == 80 && !bad) ? 0 : 1 }
' "$ROOT/docs/README.md"
t_zero $? "docs/README.md 的 01–80 行按编号升序且齐全"

echo "== 3. 过时说明清理 =="
t_contains "中文 / 日本語 / English / Español" "$(cat "$ROOT/docs/03-operations.md")" "docs/03 语言列表含 Español"
t_contains "中文 → 日本語 → Español → Latina → English" "$(cat "$ROOT/docs/03-operations.md")" "docs/03 写明新循环"
t_contains "不再是独立一档" "$(cat "$ROOT/docs/03-operations.md")" "docs/03 解释 auto 不再独立一档"
t_not_contains "运行日志卡（关于页）里的内容不翻译" "$(cat "$ROOT/docs/03-operations.md")" "docs/03 删除过时的“日志不翻译”"
t_contains "en/ja/es" "$(cat "$ROOT/docs/04-internals.md")" "docs/04 说明 DICT/RULES 三列"
t_contains "LOG_RULES" "$(cat "$ROOT/docs/04-internals.md")" "docs/04 说明 LOG_RULES"
t_contains "github.com:kioku-no-minamo/kioku-hotspot.git" "$(cat "$ROOT/docs/13-git-history.md")" "docs/13 远端为 GitHub"
t_not_contains "自己的 VPS" "$(cat "$ROOT/docs/13-git-history.md")" "docs/13 删除过期 VPS 地址"
t_contains "中/日/西/拉丁" "$(cat "$ROOT/docs/23-demo-mode.md")" "docs/23 日志翻译补西语"
t_file "$ROOT/docs/79-multilingual-readmes-spanish-l10n-language-cycle.md" "docs/79 存在"
t_contains "语言按钮循环修复" "$(cat "$ROOT/docs/79-multilingual-readmes-spanish-l10n-language-cycle.md")" "docs/79 记录语言按钮修复"
t_file "$ROOT/docs/80-force-mode-schedule-auto-off-notify.md" "docs/80 存在"
t_contains "FORCE_DURATION_PICKER" "$(cat "$ROOT/docs/80-force-mode-schedule-auto-off-notify.md")" "docs/80 记录强制模式新配置"
t_contains "FORCE_SCHEDULE_RANGES" "$(cat "$ROOT/docs/80-force-mode-schedule-auto-off-notify.md")" "docs/80 记录定时时段"
t_contains "Availability" "$(cat "$ROOT/docs/80-force-mode-schedule-auto-off-notify.md")" "docs/80 记录 Status 折叠/顺序调整"
t_contains "README.es.md README.la.md" "$(cat "$ROOT/tools/package.sh")" "package.sh 纳入西语/拉丁语 README"

echo "== 4. 西语 l10n 数据与语言循环（静态） =="
for _sym in ES_DICT ES_RULES ES_LOG_RULES ES_UNITS; do
  t_contains "export const $_sym" "$(cat "$ROOT/webui/src/lib/spanish-data.js")" "spanish-data.js 导出 $_sym"
done
t_contains "./spanish-data.js" "$(cat "$ROOT/webui/src/lib/i18n.js")" "i18n.js 引入 spanish-data"
t_contains "l.indexOf('es') === 0" "$(cat "$ROOT/webui/src/lib/i18n.js")" "curLang 自动识别 es*"
t_contains "function langCol(lg)" "$(cat "$ROOT/webui/src/lib/i18n.js")" "i18n.js 统一三列索引"
t_contains "trLog(s, 3)" "$(cat "$ROOT/webui/src/lib/i18n.js")" "英文日志 → 西语走 trLog 第 3 列"
t_contains "order = ['zh', 'ja', 'es', 'la', 'en']" "$(cat "$ROOT/webui/src/app.js")" "语言按钮新循环顺序"
t_contains "const cur = curLang();" "$(cat "$ROOT/webui/src/app.js")" "auto 先解析为系统语言再继续循环"
t_contains "auto(en) → 中文 → 日本語 → Español → Latina → English" "$(cat "$ROOT/webui/smoke.mjs")" "smoke 覆盖新循环"
t_contains "auditPages('es')" "$(cat "$ROOT/webui/smoke.mjs")" "smoke 覆盖西语全页无中文"
t_contains "en/ja/es" "$(cat "$ROOT/webui/tools/check-i18n.mjs")" "check-i18n 覆盖 en/ja/es"

echo "== 5. Node 深检（有 node 时）：完整西语数据 + t/tf/unit/日志 =="
if command -v node >/dev/null 2>&1; then
  _out=$(cd "$ROOT/webui" && node --input-type=module -e '
    import { DICT, RULES, LOG_RULES, UNITS, setLang, t, tf, unit } from "./src/lib/i18n.js";
    const bad = [];
    const cjk = /[\u4e00-\u9fff]/;
    if (Object.keys(DICT).length !== 792) bad.push("dict count " + Object.keys(DICT).length);
    for (const [k, v] of Object.entries(DICT)) {
      if (!Array.isArray(v) || v.length !== 3 || typeof v[2] !== "string" || !v[2].trim() || cjk.test(v[2])) bad.push("DICT " + k);
    }
    if (RULES.length !== 46 || RULES.some((r) => r.length < 4 || typeof r[3] !== "string" || !r[3].trim() || cjk.test(r[3]))) bad.push("RULES");
    if (LOG_RULES.length !== 207 || LOG_RULES.some((r) => r.length < 4 || typeof r[3] !== "string" || !r[3].trim() || cjk.test(r[3]))) bad.push("LOG_RULES");
    if (Object.keys(UNITS).length !== 16 || Object.values(UNITS).some((v) => v.length !== 3 || typeof v[2] !== "string" || cjk.test(v[2]))) bad.push("UNITS");
    setLang("en");
    if (t("配置") !== "Config" || t("热点") !== "Hotspot") bad.push("en sample");
    setLang("es");
    if (t("配置") !== "Configuración") bad.push("es tab: " + t("配置"));
    if (t("热点") !== "Punto de acceso") bad.push("es hotspot: " + t("热点"));
    if (t("守护进程") !== "Demonio") bad.push("es daemon: " + t("守护进程"));
    if (tf("7 条规则") !== "7 reglas") bad.push("es rule: " + tf("7 条规则"));
    if (unit("秒") !== "s") bad.push("es unit: " + unit("秒"));
    const lg = t("✓ on charger (AC), battery 75% > 50% (12.3W)");
    if (!lg.includes("cargador") || !lg.includes("batería")) bad.push("es log: " + lg);
    if (bad.length) { console.error(bad.join(" | ")); process.exit(1); }
    console.log("ok");
  ' 2>&1); _rc=$?
  t_zero "$_rc" "Node 西语深检：792 DICT / 46 RULES / 207 LOG_RULES / 16 UNITS + t/tf/unit/日志"
  t_contains "ok" "$_out" "Node 西语深检输出 ok"
else
  t_ok "跳过 Node 西语深检（无 node）"
fi

t_summary
