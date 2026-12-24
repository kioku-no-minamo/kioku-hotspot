#!/usr/bin/env node
/*
 * webui/tools/check-i18n.mjs —— WebUI 配置表单（schema.js）文案的 i18n 覆盖回归。
 *
 * 背景：cfgView() 用 tf() 渲染 SCHEMA 的组标题 / label / hint / 枚举选项 labels。
 * round-3 把表单从 76 键 / 15 组扩到 113 键 / 22 组后（2.03 扩到 114 键 / 22 组），新增的组标题 / label / hint
 * 没登记进 i18n.js 的 DICT，en/ja 下会直接显示中文。页面级 smoke 只渲染了“基本”页，
 * 高级页折叠着的字段抓不到，所以这里做静态 + 实跑的双重回归。
 *
 * 检查项：
 *   1. 组标题 / label / hint / 枚举选项 labels 每一条都在 DICT 里（缺失即失败）；
 *   2. DICT[zh] = [en, ja] 两个非空字符串，且不能原样等于中文原文。
 *      SAME_AS_ZH_OK 是显式白名单：产品/技术名（SSID、2.4G/5G/6G）和日文与中文
 *      同形的汉字词（通知、温度上限、VIP 固定入口——日文本身就这么写，en 仍是英文）。
 *   3. 在 en / ja 下实际调用 tf()，结果必须与词条完全一致：
 *      DICT 是“长键优先、单遍”的子串替换表，能抓出新增短键把长句切碎、
 *      或译文里的中文片段被更短键二次替换（round-4 修过 ja「VIP 固定入口」）。
 *      en 下还不能残留中文。
 *   4. schema 里用到的单位（unit: '秒' 等）必须在 UNITS 里且 en 下不残留中文。
 *
 * 不检查 on/off：布尔项在 WebUI 用 md-switch 渲染，schema 的 on/off 当前不显示；
 * 缺的两个值「是/否」是单字，登记进 DICT 会被子串替换误伤别的句子（故意不收录）。
 *
 * 用法：
 *   node webui/tools/check-i18n.mjs              # 默认检查仓库里的 schema.js / i18n.js
 *   node webui/tools/check-i18n.mjs --self-test  # 自检：缺词条/空译文/同文/错译都能被识别
 * 退出码：0 通过；1 有问题或读取失败；2 参数错误。
 * 不依赖 node_modules：schema.js / i18n.js 都是纯 ESM，tests/run.sh 没 npm install 也能跑。
 */
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { SCHEMA } from '../src/lib/schema.js';
import { DICT, UNITS, setLang, getLang, tf, unit } from '../src/lib/i18n.js';

const CJK = /[\u4e00-\u9fff]/;

/* 译文与中文原文同形但并非漏翻的条目（见文件头）。 */
const SAME_AS_ZH_OK = new Set([
  'SSID', '2.4G', '5G', '6G',            // 产品/技术名
  '通知', '温度上限', 'VIP 固定入口',      // 日文与中文同形的汉字词（en 有正常英文）
]);
const KIND_LABEL = { title: '标题', label: '标签', hint: '提示', option: '选项' };
const KIND_ORDER = ['title', 'label', 'hint', 'option'];

/** 收集 SCHEMA 里会被 cfgView() 渲染成文案的字段（去重前/后两份）。 */
export function collectSchemaTexts(schema = SCHEMA) {
  const occurrences = [];
  const add = (kind, text, where) => {
    if (typeof text !== 'string' || !text) return;
    occurrences.push({ kind, text, where });
  };
  for (const g of schema || []) {
    if (!g || typeof g !== 'object') continue;
    const gid = g.id || '?';
    add('title', g.title, `${gid}.title`);
    for (const it of g.items || []) {
      if (!it || typeof it !== 'object') continue;
      const where = `${gid}/${it.k || '?'}`;
      add('label', it.label, `${where}.label`);
      add('hint', it.hint, `${where}.hint`);
      (it.labels || []).forEach((l, i) => add('option', l, `${where}.labels[${i}]`));
    }
  }
  /* 同一句文案可能被多处复用；去重后只需校验一次，但计数按出现次数展示。 */
  const seen = new Map();
  for (const e of occurrences) if (!seen.has(e.text)) seen.set(e.text, e);
  return { entries: [...seen.values()], occurrences };
}

/** 收集 SCHEMA 里用到的单位（unit: '秒' 等）。 */
export function collectUnits(schema = SCHEMA) {
  const out = [];
  const seen = new Set();
  for (const g of schema || []) {
    for (const it of (g && g.items) || []) {
      if (it && typeof it.unit === 'string' && it.unit && !seen.has(it.unit)) {
        seen.add(it.unit);
        out.push(it.unit);
      }
    }
  }
  return out;
}

/**
 * 静态覆盖检查（纯函数，可注入 schema / dict / units 用于自检）。
 * 返回 { errors, missing, empty, same, allowedSame, missingUnits, counts }。
 */
export function checkCoverage(schema = SCHEMA, dict = DICT, units = UNITS) {
  const errors = [];
  const { entries, occurrences } = collectSchemaTexts(schema);
  const counts = { title: 0, label: 0, hint: 0, option: 0 };
  for (const e of occurrences) counts[e.kind]++;

  const missing = [];
  const empty = [];
  const same = [];
  const allowedSameSet = new Set();

  for (const e of entries) {
    const where = `${KIND_LABEL[e.kind]} ${e.where}`;
    if (!Object.prototype.hasOwnProperty.call(dict, e.text)) {
      missing.push(e);
      errors.push(`缺 DICT 词条（${where}）：${JSON.stringify(e.text)}`);
      continue;
    }
    const v = dict[e.text];
    if (!Array.isArray(v) || v.length < 3) {
      errors.push(`DICT 词条不是 [en, ja, es] 三元组（${where}）：${JSON.stringify(e.text)} → ${JSON.stringify(v)}`);
      continue;
    }
    for (let i = 0; i < 3; i++) {
      const lang = i === 0 ? 'en' : i === 1 ? 'ja' : 'es';
      const tv = v[i];
      if (typeof tv !== 'string' || !tv.trim()) {
        empty.push({ lang, text: e.text });
        errors.push(`${lang} 译文为空（${where}）：${JSON.stringify(e.text)}`);
        continue;
      }
      if (lang !== 'ja' && CJK.test(tv)) {
        errors.push(`${lang} 译文残留中文（${where}）：${JSON.stringify(e.text)} → ${JSON.stringify(tv)}`);
      }
      if (tv === e.text) {
        if (SAME_AS_ZH_OK.has(e.text)) allowedSameSet.add(e.text);
        else {
          same.push({ lang, text: e.text });
          errors.push(`${lang} 译文与中文原文相同（${where}）：${JSON.stringify(e.text)}（产品名/同形汉字词请加入 SAME_AS_ZH_OK 并写明原因）`);
        }
      }
    }
  }

  const usedUnits = collectUnits(schema);
  const missingUnits = [];
  for (const u of usedUnits) {
    if (!Object.prototype.hasOwnProperty.call(units, u)) {
      missingUnits.push(u);
      errors.push(`schema 单位 ${JSON.stringify(u)} 不在 UNITS 里（en 下会原样漏出中文）`);
      continue;
    }
    const uv = units[u];
    if (!Array.isArray(uv) || uv.length < 3 || typeof uv[0] !== 'string' || typeof uv[1] !== 'string' || typeof uv[2] !== 'string') {
      errors.push(`UNITS[${JSON.stringify(u)}] 不是 [en, ja, es] 三元组：${JSON.stringify(uv)}`);
    } else {
      if (CJK.test(uv[0])) errors.push(`UNITS[${JSON.stringify(u)}] 的 en 仍含中文：${JSON.stringify(uv[0])}`);
      if (CJK.test(uv[2])) errors.push(`UNITS[${JSON.stringify(u)}] 的 es 仍含中文：${JSON.stringify(uv[2])}`);
    }
  }

  return {
    errors, missing, empty, same,
    allowedSame: [...allowedSameSet],
    missingUnits, usedUnits,
    counts, unique: entries.length, occurrences: occurrences.length,
  };
}

/**
 * 实跑检查：en / ja / es 下真的调用 tf() / unit()，确认词条能被完整命中且不被短键二次切碎。
 * 可注入 tfFn / unitFn / setLangFn（自检用）；默认用 src/lib/i18n.js 的真实实现。
 */
export function checkRuntime(schema = SCHEMA, {
  dict = DICT, units = UNITS, tfFn = tf, unitFn = unit, setLangFn = setLang,
} = {}) {
  const errors = [];
  const { entries } = collectSchemaTexts(schema);
  const prev = getLang();
  const usedUnits = collectUnits(schema);
  try {
    for (const [lang, col] of [['en', 0], ['ja', 1], ['es', 2]]) {
      setLangFn(lang);
      for (const e of entries) {
        if (!Object.prototype.hasOwnProperty.call(dict, e.text)) continue; // 静态检查已报缺词条
        const v = dict[e.text];
        if (!Array.isArray(v) || typeof v[col] !== 'string') continue;
        const want = v[col];
        const got = tfFn(e.text);
        if (got !== want) {
          errors.push(`tf() 实测与词条不一致（${lang} ${KIND_LABEL[e.kind]} ${e.where}）：词条 ${JSON.stringify(want)}，实际 ${JSON.stringify(got)}`);
        }
        if (lang !== 'ja' && CJK.test(got)) {
          errors.push(`tf() 的 ${lang} 输出仍含中文（${KIND_LABEL[e.kind]} ${e.where}）：${JSON.stringify(got)}`);
        }
      }
      for (const u of usedUnits) {
        if (!Object.prototype.hasOwnProperty.call(units, u)) continue;
        const got = unitFn(u);
        if (lang !== 'ja' && CJK.test(got)) {
          errors.push(`unit(${JSON.stringify(u)}) 的 ${lang} 输出仍含中文：${JSON.stringify(got)}`);
        }
      }
    }
  } finally {
    setLangFn(prev);
  }
  return { errors };
}

/** 合并检查结果并打印（CLI 用）。 */
function run({ schema = SCHEMA, dict = DICT, units = UNITS } = {}) {
  let cov;
  let rt;
  try {
    cov = checkCoverage(schema, dict, units);
    rt = checkRuntime(schema, { dict, units });
  } catch (e) {
    console.error(`检查本身出错：${e && e.stack ? e.stack : e}`);
    return 1;
  }
  console.log('WebUI schema i18n 覆盖检查');
  console.log(`  文案: ${cov.counts.title} 标题 / ${cov.counts.label} 标签 / ${cov.counts.hint} 提示 / ${cov.counts.option} 选项 → 去重 ${cov.unique} 条（${cov.occurrences} 处）`);
  console.log(`  缺失: ${cov.missing.length}${cov.missing.length ? ' → ' + cov.missing.map((e) => JSON.stringify(e.text)).join(' ') : ''}`);
  console.log(`  空译文: ${cov.empty.length}  同文: ${cov.same.length}  同形放行: ${cov.allowedSame.length ? cov.allowedSame.join('、') : '无'}`);
  console.log(`  单位: ${cov.usedUnits.length} 个（${cov.usedUnits.join(' ')}）；UNITS 缺失: ${cov.missingUnits.length}`);
  console.log(`  tf() 实测: en / ja / es × ${cov.unique} 条文案${rt.errors.length ? ' ✗' : ' ✓'}`);
  const errors = [...cov.errors, ...rt.errors];
  if (errors.length) {
    console.error(`FAIL: ${errors.length} 个问题`);
    for (const e of errors) console.error('  - ' + e);
    return 1;
  }
  console.log(`OK: SCHEMA 的标题 / label / hint / 选项标签全部有 en/ja/es 词条，tf() 实测与词条一致，en/es 无中文残留`);
  return 0;
}

/* 自检：构造缺词条 / 空译文 / 同文 / 错译 / 缺单位等坏输入，确认检查真的会报错。 */
function selfTest() {
  const problems = [];
  const cloneSchema = (schema) => schema.map((g) => ({ ...g, items: g.items.map((it) => ({ ...it, ...(it.labels ? { labels: [...it.labels] } : {}) })) }));
  const miniSchema = [
    { id: 'mini', title: '测试标题', items: [
      { k: 'A', label: '测试标签', hint: '测试提示', unit: '秒', type: 'text' },
      { k: 'B', label: 'SSID', type: 'text', labels: ['2.4G'] },
    ] },
  ];
  const miniDict = {
    '测试标题': ['Test title', 'テストタイトル', 'Título de prueba'],
    '测试标签': ['Test label', 'テストラベル', 'Etiqueta de prueba'],
    '测试提示': ['Test hint', 'テストヒント', 'Pista de prueba'],
    'SSID': ['SSID', 'SSID', 'SSID'],
    '2.4G': ['2.4G', '2.4G', '2.4G'],
  };
  const miniUnits = { '秒': ['s', '秒', 's'] };

  // 0) 基准：真实 schema 与 mini 样本都必须通过
  const base = checkCoverage(SCHEMA, DICT, UNITS);
  if (base.errors.length) problems.push('基准 schema 本身不通过：' + base.errors.slice(0, 3).join('; '));
  const baseRt = checkRuntime(SCHEMA);
  if (baseRt.errors.length) problems.push('基准 schema 的 tf() 实测不通过：' + baseRt.errors.slice(0, 3).join('; '));
  const mini = checkCoverage(miniSchema, miniDict, miniUnits);
  if (mini.errors.length) problems.push('mini 基准样本不通过：' + mini.errors.join('; '));

  // 1) 缺词条
  {
    const s = cloneSchema(miniSchema);
    s[0].items.push({ k: 'MISS', label: '不存在的标签', type: 'text' });
    const r = checkCoverage(s, miniDict, miniUnits);
    if (!r.missing.some((e) => e.text === '不存在的标签')) problems.push('缺词条未被识别');
    if (!r.errors.length) problems.push('缺词条时 errors 为空');
  }

  // 2) 空译文
  {
    const d = { ...miniDict, '测试标签': ['', 'テストラベル', 'Etiqueta de prueba'] };
    const r = checkCoverage(miniSchema, d, miniUnits);
    if (!r.errors.some((e) => e.includes('en 译文为空'))) problems.push('en 空译文未被识别');
    const d2 = { ...miniDict, '测试标签': ['Test label', '   ', 'Etiqueta de prueba'] };
    const r2 = checkCoverage(miniSchema, d2, miniUnits);
    if (!r2.errors.some((e) => e.includes('ja 译文为空'))) problems.push('ja 空译文未被识别');
    const d3 = { ...miniDict, '测试标签': ['Test label', 'テストラベル', '   '] };
    const r3 = checkCoverage(miniSchema, d3, miniUnits);
    if (!r3.errors.some((e) => e.includes('es 译文为空'))) problems.push('es 空译文未被识别');
  }

  // 3) 与中文原文相同（未在白名单）
  {
    const d = { ...miniDict, '测试标签': ['测试标签', 'テストラベル', 'Etiqueta de prueba'] };
    const r = checkCoverage(miniSchema, d, miniUnits);
    if (!r.errors.some((e) => e.includes('en 译文与中文原文相同'))) problems.push('同文译文未被识别');
    if (!r.errors.some((e) => e.includes('en 译文残留中文'))) problems.push('en 译文残留中文未被识别');
  }

  // 4) 白名单里的产品名/同形汉字词应当放行（mini 已含 SSID/2.4G；真实 schema 含通知等）
  if (!mini.errors.length && !base.allowedSame.length) problems.push('白名单同形词未被记录');

  // 5) 缺单位 / 单位 en 残留中文
  {
    const r = checkCoverage(miniSchema, miniDict, {});
    if (!r.missingUnits.includes('秒')) problems.push('缺单位未被识别');
    const r2 = checkCoverage(miniSchema, miniDict, { '秒': ['秒', '秒', 's'] });
    if (!r2.errors.some((e) => e.includes('en 仍含中文'))) problems.push('单位 en 残留中文未被识别');
  }

  // 6) tf() 实测错译 / 中文残留：注入坏 tfFn，必须报错
  {
    const r = checkRuntime(miniSchema, { dict: miniDict, units: miniUnits, tfFn: () => 'wrong', unitFn: () => '秒', setLangFn: setLang });
    if (!r.errors.some((e) => e.includes('tf() 实测与词条不一致'))) problems.push('tf() 错译未被识别');
    if (!r.errors.some((e) => e.includes('en 输出仍含中文'))) problems.push('tf() en 中文残留未被识别');
    if (!r.errors.some((e) => e.includes('unit("秒")'))) problems.push('unit() en/es 中文残留未被识别');
  }

  if (problems.length) {
    for (const p of problems) console.error('  ✗ ' + p);
    console.error(`FAIL: self-test ${problems.length} 项未通过`);
    return 1;
  }
  console.log('self-test OK：缺词条 / 空译文 / 同文 / en 中文残留 / 缺单位 / tf() 错译 均能被识别');
  return 0;
}

function main(argv) {
  if (argv.includes('--self-test')) return selfTest();
  if (argv.length) {
    console.error('用法: node tools/check-i18n.mjs [--self-test]');
    return 2;
  }
  return run();
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  process.exitCode = main(process.argv.slice(2));
}
