/* 配置表单数值范围（1.84）
 *
 * 权威来源是 conf/config.schema.tsv 的 rule 列：int/num 形如 `min..max`
 * （允许负数与小数，如 -90..90、0.1..3600）。schema.js 的 RANGES 是它的镜像，
 * 由 tools/check-schema.mjs 校验完全一致，防止两边漂移。
 *
 * 其它 rule 形式（bool/enum 的 0|1、uid 的 0..99999|companion、以及 `-`）
 * 不在这里解释，保持原样校验（不误杀）。
 */

const NUM_RE = /^-?\d+(?:\.\d+)?$/;

/** 解析 'min..max' → { min, max }；不是合法 a..b（或 min > max）返回 null（不限制）。 */
export function parseRange(rule) {
  const m = /^(-?\d+(?:\.\d+)?)\.\.(-?\d+(?:\.\d+)?)$/.exec(String(rule == null ? '' : rule).trim());
  if (!m) return null;
  const min = Number(m[1]);
  const max = Number(m[2]);
  if (!Number.isFinite(min) || !Number.isFinite(max) || min > max) return null;
  return { min, max };
}

/**
 * 值是否在范围内。
 * 空值 = 未设置（合法）；没有范围 / rule 无法解析 = 不限制；非数字 → false。
 */
export function inRange(value, range) {
  const s = String(value == null ? '' : value).trim();
  if (s === '' || !range) return true;
  if (!NUM_RE.test(s)) return false;
  const n = Number(s);
  return n >= range.min && n <= range.max;
}

/**
 * 通过返回 null；否则 { kind: 'number' | 'range', min, max }。
 *   - kind='number'：不是十进制数字（交给调用方报「需要整数/需要数字」）
 *   - kind='range' ：数值越界，调用方可拼「范围 min–max」
 * 空值、无范围、非法 rule（range 为 null）均返回 null（不误杀）。
 */
export function rangeError(value, range) {
  const s = String(value == null ? '' : value).trim();
  if (s === '' || !range) return null;
  if (!NUM_RE.test(s)) return { kind: 'number', min: range.min, max: range.max };
  const n = Number(s);
  if (n >= range.min && n <= range.max) return null;
  return { kind: 'range', min: range.min, max: range.max };
}
