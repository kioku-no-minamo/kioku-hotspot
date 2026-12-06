/* auto_hotspot 的 api.sh 封装 */
import { run } from './ksu.js';

export const MOD_DIR = '/data/adb/modules/auto_hotspot';
export const API = MOD_DIR + '/webroot/api.sh';
export const TMP_NEW = '/data/local/tmp/ah_webui.conf.new';

const sh = (s) => `sh ${API} ${s}`;

/** 原始结果 {code,out,err} */
export const apiRaw = (sub, arg) => run(sh(sub + (arg ? ' ' + arg : '')));

/** 只取 stdout（多数命令） */
export async function api(sub, arg) {
  const r = await apiRaw(sub, arg);
  return r.out || '';
}

/** 取最后一条非空行，并去掉 ERR 前缀 */
export const lastLine = (txt) =>
  String(String(txt || '').trim().split('\n').filter(Boolean).pop() || '').replace(/^ERR\s+/, '');

/** 域名/其它 明细（kind=dom|other, arg=域名） */
export const netdet = (kind, arg) => api('netdet', [kind, arg].filter(Boolean).join(' '));

/** devact 动作 */
export const devact = (...parts) => apiRaw('devact', parts.filter(Boolean).join(' '));

/** 写入临时配置再 save */
export async function saveConfigText(text) {
  const bytes = new TextEncoder().encode(text);
  let bin = '';
  for (let i = 0; i < bytes.length; i += 8192) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
  const b64 = btoa(bin);
  const w = await run(`printf '%s' '${b64}' | base64 -d > ${TMP_NEW}`);
  if (w.code !== 0) return { ok: false, msg: lastLine(w.err) || lastLine(w.out) || ('exit ' + w.code) };
  const r = await apiRaw('save');
  if (/^OK/.test(r.out || '')) return { ok: true, backup: String(r.out).trim().split(/\s+/)[1] || '' };
  return { ok: false, msg: lastLine(r.out) || lastLine(r.err) || ('exit ' + r.code) };
}
