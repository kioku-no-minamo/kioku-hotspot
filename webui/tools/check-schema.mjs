#!/usr/bin/env node
/*
 * webui/tools/check-schema.mjs —— WebUI 配置表单与 conf/config.schema.tsv 的回归检查。
 *
 * 权威来源是 conf/config.schema.tsv（114 键）。本脚本保证 webui/src/lib/schema.js
 * 的键集合与之一一对应（无缺失/多余/重复），并检查类型映射、secret、enum 选项与默认值。
 *
 * 用法：
 *   node webui/tools/check-schema.mjs                # 默认比对仓库里的两个文件
 *   node webui/tools/check-schema.mjs --tsv PATH     # 用备用 TSV（负例测试）
 *   node webui/tools/check-schema.mjs --self-test    # 自检：缺键/多余/重复/类型错配都能被识别
 * 退出码：0 一致；1 不一致或读取失败；2 参数错误。
 * 不依赖 node_modules：schema.js 是纯静态 ESM，tests/run.sh 没 npm install 也能跑。
 */
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SCHEMA, BASIC_KEYS, RANGES } from '../src/lib/schema.js';
import { parseRange, inRange, rangeError } from '../src/lib/range.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEFAULT_TSV = resolve(HERE, '../../conf/config.schema.tsv');

const UI_TYPES = new Set(['int', 'num', 'enum', 'bool', 'uid', 'pkg', 'text', 'secret']);
const SIMPLE_TYPE_MAP = { bool: 'bool', int: 'int', num: 'num', enum: 'enum', uid: 'uid', pkg: 'pkg' };
/* TSV 里这些类型在表单里都是文本输入（secret=1 时是 password） */
const TEXTY_TYPES = new Set([
  'string', 'ipv4', 'ipv4list', 'mac', 'maclist', 'macset', 'mfrlist', 'maplist', 'domainlist',
  'iface', 'host', 'vpn_dns', 'vipaddr',
]);

/** 解析 TSV（忽略注释/空行/表头），返回 { rows, errors } */
export function parseTsv(text) {
  const rows = [];
  const errors = [];
  const seen = new Set();
  const lines = text.replace(/^\uFEFF/, '').split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line || line.startsWith('#')) continue;
    const cols = line.split('\t');
    if (cols[0] === 'key' && cols[1] === 'type') continue;
    if (cols.length !== 7) {
      errors.push(`config.schema.tsv 第 ${i + 1} 行：应有 7 列，实际 ${cols.length} 列`);
      continue;
    }
    const [key, type, rule, def, allowEmpty, secret] = cols;
    if (!key || !type) {
      errors.push(`config.schema.tsv 第 ${i + 1} 行：key/type 为空`);
      continue;
    }
    if (seen.has(key)) {
      errors.push(`config.schema.tsv 第 ${i + 1} 行：重复键 ${key}`);
      continue;
    }
    seen.add(key);
    rows.push({ key, type, rule, def, allowEmpty, secret, line: i + 1 });
  }
  if (!rows.length) errors.push('config.schema.tsv：没有数据行');
  return { rows, errors };
}

/**
 * 比对 schema.js 的 RANGES 与 TSV 里 int/num 的 rule（`min..max`）。
 *   - 每个 int/num 键必须有 RANGES 条目，且 {min,max} 与 TSV rule 完全一致；
 *   - 非 int/num 键（bool/enum/uid/...）不允许出现在 RANGES；
 *   - RANGES 不允许有 TSV 里没有的键；
 *   - TSV int/num 的 rule 不是 a..b → 报错（TSV 契约要求 min..max）。
 */
export function checkRanges(rows, ranges = RANGES) {
  const errors = [];
  const map = ranges && typeof ranges === 'object' ? ranges : {};
  const want = new Map();
  const byKey = new Map((rows || []).map((r) => [r.key, r]));
  for (const r of rows || []) {
    if (r.type !== 'int' && r.type !== 'num') continue;
    const parsed = parseRange(r.rule);
    if (!parsed) {
      errors.push(`${r.key}: TSV ${r.type} 的 rule=${JSON.stringify(r.rule)} 不是 a..b 数值范围`);
      continue;
    }
    want.set(r.key, parsed);
    const got = map[r.key];
    if (!got || typeof got !== 'object') {
      errors.push(`${r.key}: RANGES 缺少该键（TSV rule=${r.rule}）`);
      continue;
    }
    if (!Number.isFinite(got.min) || !Number.isFinite(got.max) || got.min !== parsed.min || got.max !== parsed.max) {
      errors.push(`${r.key}: RANGES {min:${got.min},max:${got.max}} 与 TSV rule=${r.rule} 不一致`);
    }
  }
  for (const k of Object.keys(map)) {
    const row = byKey.get(k);
    if (!row) {
      errors.push(`RANGES 含未知键：${k}`);
    } else if (row.type !== 'int' && row.type !== 'num') {
      errors.push(`${k}: TSV type=${row.type} 不是 int/num，RANGES 不应设置数值范围`);
    } else if (!want.has(k)) {
      errors.push(`${k}: RANGES 有值，但 TSV rule=${JSON.stringify(row.rule)} 不是可解析的 a..b`);
    }
  }
  return { errors, keys: want.size };
}

/** 比对 TSV 文本与 SCHEMA，返回 { errors, missing, extra, duplicates, rows, items, sections, ranges } */
export function checkSchema(tsvText, schema = SCHEMA, basicKeys = BASIC_KEYS, ranges = RANGES) {
  const errors = [];
  const { rows, errors: tsvErrors } = parseTsv(tsvText);
  errors.push(...tsvErrors);
  if (!Array.isArray(schema)) {
    errors.push('SCHEMA 不是数组');
    return { errors, missing: [], extra: [], duplicates: [], rows: rows.length, items: 0, sections: 0, ranges: 0 };
  }

  const tsv = new Map(rows.map((r) => [r.key, r]));
  const items = [];
  const sectionIds = new Set();
  for (const g of schema) {
    const sid = g && g.id ? g.id : '(无 id)';
    if (!g || !g.id) errors.push(`SCHEMA 组缺少 id（title=${JSON.stringify(g && g.title)}）`);
    else if (sectionIds.has(g.id)) errors.push(`SCHEMA 组 id 重复：${g.id}`);
    else sectionIds.add(g.id);
    if (!g || !g.title) errors.push(`SCHEMA[${sid}] 缺少 title`);
    if (!g || !Array.isArray(g.items) || g.items.length === 0) {
      errors.push(`SCHEMA[${sid}] 没有 items`);
      continue;
    }
    for (const it of g.items) items.push({ ...it, section: sid });
  }

  const uiKeys = items.map((it) => it.k);
  const uiSet = new Set(uiKeys);
  const missing = rows.map((r) => r.key).filter((k) => !uiSet.has(k));
  const extra = [...new Set(uiKeys.filter((k) => !tsv.has(k)))];
  const duplicates = [...new Set(uiKeys.filter((k, i) => uiKeys.indexOf(k) !== i))];
  if (missing.length) errors.push(`缺失 ${missing.length} 个 TSV 键：${missing.join(' ')}`);
  if (extra.length) errors.push(`多余 ${extra.length} 个 UI 键（TSV 没有）：${extra.join(' ')}`);
  if (duplicates.length) errors.push(`SCHEMA 内重复 k：${duplicates.join(' ')}`);

  if (new Set(basicKeys).size !== basicKeys.length) errors.push('BASIC_KEYS 有重复键');
  for (const k of basicKeys) if (!uiSet.has(k)) errors.push(`BASIC_KEYS 含未知键：${k}`);

  const rangeCheck = checkRanges(rows, ranges);
  errors.push(...rangeCheck.errors);

  const seenItemKeys = new Set();
  for (const it of items) {
    const where = `${it.section}/${it.k || '?'}`;
    if (!it.k || typeof it.k !== 'string') {
      errors.push(`${where}: 缺少 k`);
      continue;
    }
    if (seenItemKeys.has(it.k)) continue; // 重复键已单独报告
    seenItemKeys.add(it.k);
    if (!it.label || typeof it.label !== 'string') errors.push(`${where}: 缺少 label`);
    if (!UI_TYPES.has(it.type)) {
      errors.push(`${where}: 未知 type ${JSON.stringify(it.type)}（可用：${[...UI_TYPES].join('/')}）`);
    }

    const t = tsv.get(it.k);
    if (!t) continue;
    const simple = SIMPLE_TYPE_MAP[t.type];
    if (!simple && !TEXTY_TYPES.has(t.type)) {
      errors.push(`${where}: TSV type=${t.type} 未映射到 WebUI 类型，请更新 check-schema.mjs`);
      continue;
    }
    if (t.secret === '1') {
      if (it.type !== 'secret') errors.push(`${where}: TSV secret=1，应使用 type:'secret'（实际 '${it.type}'）`);
    } else {
      if (it.type === 'secret') errors.push(`${where}: TSV secret=0，不应使用 type:'secret'`);
      const want = simple || 'text';
      if (it.type !== want) errors.push(`${where}: TSV type=${t.type} 应对应 WebUI type:'${want}'（实际 '${it.type}'）`);
    }

    if (it.type === 'enum') {
      if (!Array.isArray(it.options) || it.options.length === 0) {
        errors.push(`${where}: enum 缺少 options`);
      } else if (t.type === 'enum') {
        const allowed = t.rule.split('|');
        for (const o of it.options) {
          if (!allowed.includes(o)) errors.push(`${where}: enum 选项 '${o}' 不在 TSV rule '${t.rule}' 里`);
        }
      }
    }
    if (it.type === 'bool' && it.def !== undefined && it.def !== '0' && it.def !== '1') {
      errors.push(`${where}: bool 的 def 只能是 '0'/'1'（实际 ${JSON.stringify(it.def)}）`);
    }
    if (it.type === 'int' && it.def !== undefined && !/^-?\d+$/.test(String(it.def))) {
      errors.push(`${where}: int 的 def 不是整数：${JSON.stringify(it.def)}`);
    }
    if (it.type === 'num' && it.def !== undefined && !/^-?\d+(\.\d+)?$/.test(String(it.def))) {
      errors.push(`${where}: num 的 def 不是数字：${JSON.stringify(it.def)}`);
    }
    /* def 只在「缺键时界面显示什么」用；TSV default 是权威，不能各写各的。
       允许不写 def（例如 PORTFWD_ENABLE/STATS_ENABLE 缺键实际按关闭处理），但写了就必须一致。 */
    if (it.def !== undefined) {
      const tsvDef = t.def === '-' ? undefined : t.def;
      if (tsvDef === undefined) errors.push(`${where}: 写了 def=${JSON.stringify(it.def)}，但 TSV default 为空`);
      else if (String(it.def) !== tsvDef) errors.push(`${where}: def=${JSON.stringify(it.def)} 与 TSV default=${JSON.stringify(tsvDef)} 不一致`);
    }
  }

  return {
    errors, missing, extra, duplicates, rows: rows.length, items: items.length, sections: schema.length,
    ranges: rangeCheck.keys,
  };
}

/* 自检：构造几种坏输入，确认检查确实会报错（退出码 1 的判定不是空跑）。 */
function selfTest() {
  const baseText = readFileSync(DEFAULT_TSV, 'utf8');
  const cloneSchema = () => SCHEMA.map((g) => ({ ...g, items: g.items.map((it) => ({ ...it })) }));
  const problems = [];
  const base = checkSchema(baseText);
  if (base.errors.length) problems.push('基准文件本身不一致：' + base.errors.join('; '));

  // 缺键：TSV 多了一个界面没有的键
  const rMissing = checkSchema(baseText.trimEnd() + '\nMISSING_CONFIG_KEY\tbool\t0|1\t0\t1\t0\tfake\n', cloneSchema());
  if (!rMissing.missing.includes('MISSING_CONFIG_KEY')) problems.push('TSV 多出键后未报告缺失');
  if (!rMissing.errors.length) problems.push('缺键时 errors 为空');

  // 多余：TSV 删掉一个界面仍有的键
  const lines = baseText.split(/\r?\n/);
  const dropKey = 'DNS_PROBE_EVERY';
  const dropped = lines.filter((l) => !l.startsWith(dropKey + '\t')).join('\n');
  const rDropped = checkSchema(dropped, cloneSchema());
  if (!rDropped.extra.includes(dropKey)) problems.push(`删掉 ${dropKey} 后未报告多余`);
  if (!rDropped.errors.length) problems.push('多余键时 errors 为空');

  const sExtra = cloneSchema();
  sExtra[sExtra.length - 1].items.push({ k: 'NOT_A_REAL_CONFIG_KEY', label: 'fake', type: 'text' });
  const rExtra = checkSchema(baseText, sExtra);
  if (!rExtra.extra.includes('NOT_A_REAL_CONFIG_KEY')) problems.push('未报告多余 UI 键');
  if (!rExtra.errors.length) problems.push('有多余键时 errors 为空');

  const sDup = cloneSchema();
  sDup[0].items.push({ ...sDup[0].items[0] });
  const rDup = checkSchema(baseText, sDup);
  if (!rDup.duplicates.length) problems.push('未报告重复 k');

  const sType = cloneSchema();
  const boolItem = sType.flatMap((g) => g.items).find((it) => it.k === 'CPU_WATCH');
  if (!boolItem) problems.push('找不到 CPU_WATCH，无法验证类型映射');
  else {
    boolItem.type = 'text';
    const rType = checkSchema(baseText, sType);
    if (!rType.errors.some((e) => e.includes('CPU_WATCH'))) problems.push('未报告类型映射错误');
  }

  const sEnum = cloneSchema();
  const enumItem = sEnum.flatMap((g) => g.items).find((it) => it.k === 'HOTSPOT_BAND');
  if (!enumItem) problems.push('找不到 HOTSPOT_BAND，无法验证 enum 选项');
  else {
    enumItem.options.push('7');
    const rEnum = checkSchema(baseText, sEnum);
    if (!rEnum.errors.some((e) => e.includes('HOTSPOT_BAND'))) problems.push('未报告 enum 选项越界');
  }

  const sDef = cloneSchema();
  const defItem = sDef.flatMap((g) => g.items).find((it) => it.k === 'DNS_RESTART_AFTER');
  if (!defItem) problems.push('找不到 DNS_RESTART_AFTER，无法验证默认值漂移');
  else {
    defItem.def = '99';
    const rDef = checkSchema(baseText, sDef);
    if (!rDef.errors.some((e) => e.includes('DNS_RESTART_AFTER'))) problems.push('未报告 def 与 TSV default 不一致');
  }

  // 数值范围：RANGES 与 TSV rule 的漂移 / 缺失 / 非数值键误设，都必须报错
  const rangesClone = () => Object.fromEntries(Object.entries(RANGES).map(([k, v]) => [k, { ...v }]));
  const badRange = rangesClone();
  badRange.POLL_INTERVAL = { min: 1, max: 100 };
  const rRange = checkSchema(baseText, cloneSchema(), BASIC_KEYS, badRange);
  if (!rRange.errors.some((e) => e.includes('POLL_INTERVAL') && e.includes('RANGES'))) {
    problems.push('未报告 RANGES 与 TSV rule 不一致');
  }
  const missingRange = rangesClone();
  delete missingRange.POLL_INTERVAL;
  const rRangeMissing = checkSchema(baseText, cloneSchema(), BASIC_KEYS, missingRange);
  if (!rRangeMissing.errors.some((e) => e.includes('POLL_INTERVAL') && e.includes('RANGES'))) {
    problems.push('未报告 RANGES 缺少 int/num 键');
  }
  const extraRange = rangesClone();
  extraRange.HOTSPOT_BAND = { min: 2, max: 6 };
  const rRangeExtra = checkSchema(baseText, cloneSchema(), BASIC_KEYS, extraRange);
  if (!rRangeExtra.errors.some((e) => e.includes('HOTSPOT_BAND') && e.includes('RANGES'))) {
    problems.push('未报告非 int/num 键误设 RANGES');
  }
  const unknownRange = rangesClone();
  unknownRange.NOT_A_REAL_KEY = { min: 0, max: 1 };
  const rRangeUnknown = checkSchema(baseText, cloneSchema(), BASIC_KEYS, unknownRange);
  if (!rRangeUnknown.errors.some((e) => e.includes('NOT_A_REAL_KEY'))) {
    problems.push('未报告 RANGES 未知键');
  }
  // 纯函数边界：min..max 解析、边界值、负数/小数、空值/无范围/非法 rule 不误杀
  const rr = parseRange('1..3600');
  if (!rr || rr.min !== 1 || rr.max !== 3600) problems.push('parseRange 1..3600 解析错误');
  const rn = parseRange('-90..90');
  if (!rn || rn.min !== -90 || rn.max !== 90) problems.push('parseRange 负数范围解析错误');
  if (parseRange('0|1') !== null || parseRange('-') !== null || parseRange('5..1') !== null) {
    problems.push('parseRange 对非 a..b / 反向范围未返回 null');
  }
  if (!inRange('1', rr) || !inRange('3600', rr) || inRange('0', rr) || inRange('3601', rr)) {
    problems.push('inRange 边界或越界判定错误');
  }
  if (!inRange('', rr) || inRange('abc', rr) || !inRange('999', null)) {
    problems.push('inRange 空值/非数字/无范围行为错误');
  }
  if (rangeError('1', rr) !== null || rangeError('', rr) !== null || rangeError('0', rr)?.kind !== 'range'
      || rangeError('abc', rr)?.kind !== 'number' || rangeError('1', null) !== null) {
    problems.push('rangeError 分类错误');
  }

  if (problems.length) {
    for (const p of problems) console.error('  ✗ ' + p);
    console.error(`FAIL: self-test ${problems.length} 项未通过`);
    return 1;
  }
  console.log('self-test OK：缺键 / 多余键 / 重复 k / 类型错配 / enum 选项越界 / 默认值漂移 / 数值范围漂移 均能被识别');
  return 0;
}

function main(argv) {
  if (argv.includes('--self-test')) return selfTest();
  let tsvPath = DEFAULT_TSV;
  const at = argv.indexOf('--tsv');
  if (at >= 0) {
    if (!argv[at + 1]) {
      console.error('用法: node tools/check-schema.mjs [--tsv PATH] [--self-test]');
      return 2;
    }
    tsvPath = resolve(argv[at + 1]);
  }

  let text;
  try {
    text = readFileSync(tsvPath, 'utf8');
  } catch (e) {
    console.error(`读取失败 ${tsvPath}: ${e.message}`);
    return 1;
  }

  const r = checkSchema(text);
  console.log('WebUI config schema 检查');
  console.log(`  TSV : ${r.rows} 键 (${tsvPath})`);
  console.log(`  界面: ${r.items} 键 / ${r.sections} 组 (webui/src/lib/schema.js)`);
  console.log(`  缺失: ${r.missing.length}${r.missing.length ? ' → ' + r.missing.join(' ') : ''}`);
  console.log(`  多余: ${r.extra.length}${r.extra.length ? ' → ' + r.extra.join(' ') : ''}`);
  console.log(`  数值范围: ${r.ranges} 键（TSV rule a..b ↔ RANGES 逐键一致）`);
  if (r.errors.length) {
    console.error(`FAIL: ${r.errors.length} 个问题`);
    for (const e of r.errors) console.error('  - ' + e);
    return 1;
  }
  console.log(`OK: WebUI schema 与 TSV ${r.rows} 键完全一致（无缺失/多余/重复；类型映射/默认值一致）`);
  return 0;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  process.exitCode = main(process.argv.slice(2));
}
