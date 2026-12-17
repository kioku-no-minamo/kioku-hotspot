#!/system/bin/sh
# tests/test_webui_range.sh —— 1.84 WebUI：配置数值范围校验 + S.cfg 缓存刷新回归
#
# 覆盖：
#   1) lib/range.js 纯函数：parseRange / inRange / rangeError 的边界（含负数、小数）、
#      空值合法、无范围/非法 rule 不误杀、非数字分类；
#   2) schema.js 的 RANGES 与 conf/config.schema.tsv 的 int/num rule 完全一致（48 键），
#      check-schema 能识别漂移/缺失/多余；--self-test 与 TSV 负例实跑；
#   3) i18n：范围错误句 en/ja/zh 实测（Range 1–3600 / 範囲 / 范围），en 无中文；
#   4) app.js：itemError/itemValid 用 rangeError + RANGES，errorText 明确，只标改动字段；
#   5) S.cfg 刷新：devAct 里会改写 config.conf 的动作（whitelist/portal/max/netmon/restore）
#      完成后 await loadCfg()；restoreBk 恢复后重读并清草稿；进入配置页无条件重读；
#      saveCfg/toggleDemo/saveClientVip 原有重读保留；vpn on/off/detect 不写 config（证据）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

RANGE="$ROOT/webui/src/lib/range.js"
SCHEMA="$ROOT/webui/src/lib/schema.js"
CHECK="$ROOT/webui/tools/check-schema.mjs"
APP="$ROOT/webui/src/app.js"
I18N="$ROOT/webui/src/lib/i18n.js"
TSV="$ROOT/conf/config.schema.tsv"
API="$ROOT/webroot/api.sh"
CLIENTS="$ROOT/tools/clients.sh"
VPN="$(cd "$ROOT" && pwd)/vpnshare.sh"

WORK="${TMPDIR:-/tmp}/ah_test_webui_range.$$"
rm -rf "$WORK"; mkdir -p "$WORK" || { t_bad "无法创建临时目录 $WORK"; t_summary; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM

# ============================================================================
echo "== 1. 静态：range.js / RANGES / 校验接线 =="
# ============================================================================
t_file "$RANGE" "webui/src/lib/range.js 存在"
t_file "$CHECK" "webui/tools/check-schema.mjs 存在"
APP_SRC=$(cat "$APP")
SCHEMA_SRC=$(cat "$SCHEMA")

if grep -q 'export const RANGES' "$SCHEMA" 2>/dev/null && grep -q 'RANGES' "$APP" 2>/dev/null; then
  t_ok "schema.js 导出 RANGES，app.js 使用 RANGES"
else
  t_bad "RANGES 未导出或 app.js 未使用"
fi
if grep -q 'rangeError' "$APP" 2>/dev/null && grep -q 'rangeError' "$CHECK" 2>/dev/null; then
  t_ok "app.js / check-schema.mjs 都使用 rangeError（/ 依赖 range.js）"
else
  t_bad "rangeError 接线缺失"
fi
if grep -q 'function itemError' "$APP" 2>/dev/null \
   && grep -q 'rangeError(v, RANGES\[it.k\] || null)' "$APP" 2>/dev/null; then
  t_ok "itemValid 拆成 itemError：int/num 按 RANGES 做范围校验"
else
  t_bad "itemValid 未接入 rangeError/RANGES"
fi
if grep -q 'const bad = (it.k in S.edits) && !itemValid(it);' "$APP" 2>/dev/null; then
  t_ok "只给改动过的字段标红（未碰过的旧值不拦保存）"
else
  t_bad "cfgView 的 bad 未限制为改动过的字段"
fi
if grep -q ".errorText=\${err ? t(err) : ''}" "$APP" 2>/dev/null \
   && ! grep -q "it.type === 'int' ? '需要整数' : it.type === 'num' ? '需要数字' : '取值非法'" "$APP" 2>/dev/null; then
  t_ok "errorText 走 itemError（越界显示「范围 min–max」，不再笼统「取值非法」）"
else
  t_bad "errorText 仍只按类型拼文案或未走 itemError"
fi

# ============================================================================
echo "== 2. S.cfg 缓存刷新回归（1.84：devAct/restore 写 config 后重读） =="
# ============================================================================
SET_SRC=$(sed -n '/^const CFG_WRITE_DEVACTS = new Set/,/]);/p' "$APP")
DEVACT_SRC=$(sed -n '/^const devAct = /,/^}, /p' "$APP")
RESTORE_SRC=$(sed -n '/^async function restoreBk/,/^}/p' "$APP")
SWITCH_SRC=$(sed -n '/^async function switchTab/,/^}/p' "$APP")
SAVE_SRC=$(sed -n '/^async function saveCfg/,/^}/p' "$APP")
TOGGLE_SRC=$(sed -n '/^async function toggleDemo/,/^}/p' "$APP")
VIP_SRC=$(sed -n '/^async function saveClientVip/,/^}/p' "$APP")
DEVACT_API=$(sed -n '/^do_devact()/,/^}/p' "$API")

for a in whitelist portal max netmon restore; do
  t_contains "'$a'" "$SET_SRC" "CFG_WRITE_DEVACTS 覆盖 $a（会写 config.conf 的动作）"
done
t_contains 'CFG_WRITE_DEVACTS.has(action)' "$DEVACT_SRC" "devAct 按写配置动作白名单决定是否重读"
t_contains 'await loadCfg()' "$DEVACT_SRC" "devAct 动作完成后 await loadCfg()"
t_contains 'await loadCfg()' "$RESTORE_SRC" "restoreBk 恢复备份后 await loadCfg()"
t_contains 'S.edits = {}' "$RESTORE_SRC" "restoreBk 清掉旧草稿（避免覆盖恢复后的配置）"
t_contains "if (id === 'cfg') loadCfg();" "$SWITCH_SRC" "进入配置页无条件重读（兜底其它页/CLI 改动）"
t_not_contains "if (id === 'cfg' && !S.cfg)" "$SWITCH_SRC" "不再只在 S.cfg 为空时才加载"
t_contains 'await loadCfg()' "$SAVE_SRC" "saveCfg 保存后仍 await loadCfg()"
t_contains 'await loadCfg()' "$TOGGLE_SRC" "toggleDemo 切换展示模式后仍重读配置"
t_contains "parseConfigText(await A.api('config'))" "$VIP_SRC" "saveClientVip 改 VIP 后仍重读 config"

# 证据：这些动作确实会绕过配置页改 config.conf
t_contains 'set_cfg CLIENT_WHITELIST' "$(cat "$CLIENTS")" "clients.sh mode 会写 CLIENT_WHITELIST"
t_contains 'set_cfg CLIENT_PORTAL' "$(cat "$CLIENTS")" "clients.sh portal 会写 CLIENT_PORTAL"
t_contains 'set_cfg MAX_CLIENTS' "$(cat "$CLIENTS")" "clients.sh max 会写 MAX_CLIENTS"
t_contains 'config.conf' "$DEVACT_API" "api.sh do_devact netmon 直接写 config.conf"
t_contains 'backup.sh" restore' "$DEVACT_API" "api.sh do_devact restore 调 backup.sh（覆盖 config.conf）"
if [ -f "$VPN" ]; then
  t_eq "$(grep -c 'vs_setkey VPN_SHARE_USB' "$VPN")" "1" "vpnshare.sh 只有 usb 分支写 config（on/off/detect 不写）"
else
  t_bad "找不到 vpnshare.sh（无法确认 vpn on/off 不写 config）"
fi
t_not_contains "doVpn('usb'" "$APP_SRC" "WebUI 未暴露 vpn usb（不写 VPN_SHARE_USB）"

# ============================================================================
echo "== 3. Node：range 纯逻辑 / RANGES↔TSV 一致 / i18n 实测 =="
# ============================================================================
if ! command -v node >/dev/null 2>&1; then
  echo "  - 未找到 node，跳过纯逻辑与 TSV 实跑（CI 需安装 node）"
  t_summary
  exit $?
fi

node --check "$RANGE" >/dev/null 2>&1
t_zero $? "node --check webui/src/lib/range.js"
node --check "$APP" >/dev/null 2>&1
t_zero $? "node --check webui/src/app.js"

LOGIC=$(cd "$ROOT/webui" && node --input-type=module - <<'NODE' 2>&1
import { readFileSync } from 'node:fs';
import { RANGES } from './src/lib/schema.js';
import { parseRange, inRange, rangeError } from './src/lib/range.js';
import { parseTsv, checkSchema, checkRanges } from './tools/check-schema.mjs';
import { setLang, t, tf } from './src/lib/i18n.js';

const fails = []; let n = 0;
const ck = (name, cond) => { n++; if (!cond) fails.push(name); };
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// --- parseRange ---
ck('parse 1..3600', same(parseRange('1..3600'), { min: 1, max: 3600 }));
ck('parse -90..90', same(parseRange('-90..90'), { min: -90, max: 90 }));
ck('parse 0.1..3600', same(parseRange('0.1..3600'), { min: 0.1, max: 3600 }));
ck('parse rejects non-range', ['0|1', '-', '5..1', 'a..b', '0..99999|companion', '', '1...2'].every((r) => parseRange(r) === null));

// --- inRange：合法边界 / 越界 / 负数 / 小数 / 空值 / 无范围 / 非数字 ---
const r1 = { min: 1, max: 3600 };
const rn = { min: -90, max: 90 };
const rf = { min: 0.1, max: 3600 };
ck('inRange inclusive bounds', inRange('1', r1) && inRange('3600', r1));
ck('inRange out of bounds', !inRange('0', r1) && !inRange('3601', r1));
ck('inRange negative bounds', inRange('-90', rn) && inRange('90', rn) && !inRange('-91', rn) && !inRange('90.01', rn));
ck('inRange float bounds', inRange('0.1', rf) && inRange('3600', rf) && !inRange('0.09', rf) && !inRange('3601', rf));
ck('inRange empty is valid', inRange('', r1) && inRange('   ', r1) && rangeError('', r1) === null);
ck('inRange no range (illegal rule) unlimited', inRange('999999999', null) && inRange('abc', null) && inRange('1', undefined));
ck('inRange non-number false', !inRange('abc', r1) && !inRange('1.2.3', r1) && !inRange('1e3', r1));

// --- rangeError：Null=通过；range 越界带 min/max；number 非数字 ---
ck('rangeError null in bounds', rangeError('1', r1) === null && rangeError('3600', r1) === null && rangeError('-90', rn) === null);
const er = rangeError('3601', r1);
ck('rangeError range kind + bounds', er && er.kind === 'range' && er.min === 1 && er.max === 3600);
const en = rangeError('abc', r1);
ck('rangeError number kind', en && en.kind === 'number');
ck('rangeError null for no range', rangeError('999', null) === null && rangeError('999', undefined) === null);

// --- RANGES ↔ TSV ---
const tsvText = readFileSync('../conf/config.schema.tsv', 'utf8');
const parsed = parseTsv(tsvText);
const intnum = parsed.rows.filter((r) => r.type === 'int' || r.type === 'num');
ck('RANGES count 48 = TSV int/num 48', Object.keys(RANGES).length === 48 && intnum.length === 48);
ck('RANGES keys = TSV int/num keys', intnum.every((r) => RANGES[r.key]) && Object.keys(RANGES).every((k) => intnum.some((r) => r.key === k)));
ck('RANGES values match TSV rule exactly', intnum.every((r) => {
  const p = parseRange(r.rule); const g = RANGES[r.key];
  return p && g && g.min === p.min && g.max === p.max;
}));
ck('checkSchema clean', checkSchema(tsvText).errors.length === 0);
ck('checkRanges catches mismatch', checkRanges(parsed.rows, { ...RANGES, POLL_INTERVAL: { min: 1, max: 100 } }).errors.some((e) => e.includes('POLL_INTERVAL')));
const missing = { ...RANGES }; delete missing.POLL_INTERVAL;
ck('checkRanges catches missing', checkRanges(parsed.rows, missing).errors.some((e) => e.includes('POLL_INTERVAL')));
ck('checkRanges catches non-int extra', checkRanges(parsed.rows, { ...RANGES, HOTSPOT_BAND: { min: 2, max: 6 } }).errors.some((e) => e.includes('HOTSPOT_BAND')));
ck('checkRanges catches unknown key', checkRanges(parsed.rows, { ...RANGES, NOT_A_REAL_KEY: { min: 0, max: 1 } }).errors.some((e) => e.includes('NOT_A_REAL_KEY')));

// --- i18n 实测：越界句 en/ja/zh ---
setLang('en');
ck('en range text', t('范围 1–3600') === 'Range 1–3600' && tf('范围 1–3600') === 'Range 1–3600' && !/[\u4e00-\u9fff]/.test(t('范围 1–3600')));
ck('en negative/decimal range text', t('范围 -90–90') === 'Range -90–90' && t('范围 0.1–3600') === 'Range 0.1–3600');
setLang('ja');
ck('ja range text', t('范围 1–3600') === '範囲 1–3600' && tf('范围 1–3600') === '範囲 1–3600');
setLang('zh');
ck('zh range text', t('范围 1–3600') === '范围 1–3600');

// --- app.js 源码接线 ---
const appSrc = readFileSync('./src/app.js', 'utf8');
ck('app imports RANGES/rangeError', appSrc.includes('RANGES') && appSrc.includes("from './lib/range.js'"));
ck('app errorText uses t(err)', appSrc.includes(".errorText=${err ? t(err)"));
ck('app bad only for edits', appSrc.includes('(it.k in S.edits) && !itemValid(it)'));
ck('app uses rangeError(v, RANGES[it.k])', appSrc.includes('rangeError(v, RANGES[it.k] || null)'));

if (fails.length) {
  console.error('FAIL ' + fails.join(' | '));
  process.exit(1);
}
console.log('ok logic=' + n + ' ranges=' + Object.keys(RANGES).length);
NODE
); LOGIC_RC=$?
if [ "$LOGIC_RC" -ne 0 ]; then echo "$LOGIC" | sed 's/^/    /'; fi
t_zero "$LOGIC_RC" "range 纯逻辑 / RANGES↔TSV / i18n / app 接线（node 实测）"
t_contains "ranges=48" "$LOGIC" "RANGES 覆盖 48 个 int/num 键"

# check-schema 主输出 + self-test（RANGES 漂移检查已含在 self-test 内）
CS_OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs 2>&1); CS_RC=$?
t_zero "$CS_RC" "check-schema 退出 0（RANGES 与 TSV 一致）"
t_contains "数值范围: 48 键" "$CS_OUT" "check-schema 输出数值范围 48 键"
SELF_OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs --self-test 2>&1); SELF_RC=$?
if [ "$SELF_RC" -ne 0 ]; then echo "$SELF_OUT" | sed 's/^/    /'; fi
t_zero "$SELF_RC" "check-schema --self-test 通过（含数值范围漂移识别）"
t_contains "数值范围漂移" "$SELF_OUT" "self-test 覆盖数值范围漂移"

# 端到端负例：TSV 副本把 POLL_INTERVAL 的 rule 改成 1..100，RANGES 必须报不一致并非 0
awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "POLL_INTERVAL" { $3 = "1..100" } { print }' "$TSV" > "$WORK/tsv.range"
DRIFT_OUT=$(cd "$ROOT/webui" && node tools/check-schema.mjs --tsv "$WORK/tsv.range" 2>&1); DRIFT_RC=$?
t_nonzero "$DRIFT_RC" "TSV rule 改成 1..100 后 check-schema 退出非 0"
t_contains "POLL_INTERVAL" "$DRIFT_OUT" "漂移报告指出 POLL_INTERVAL"
t_contains "RANGES" "$DRIFT_OUT" "漂移报告说明 RANGES 与 TSV rule 不一致"

t_summary
