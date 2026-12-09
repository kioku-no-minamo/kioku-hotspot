/* auto_hotspot 的 api.sh 封装 */
import { run } from './ksu.js';

export const MOD_DIR = '/data/adb/modules/auto_hotspot';
export const API = MOD_DIR + '/webroot/api.sh';
export const TMP_NEW = '/data/local/tmp/ah_webui.conf.new';

// 所有参数都经过 POSIX 单引号转义；域名/SNI/MAC 等来自网络的数据不能直接拼进 root shell。
export const shellQuote = (s) => "'" + String(s).replace(/'/g, "'\\''") + "'";

const sh = (parts) => parts.map(shellQuote).join(' ');

/** 原始结果 {code,out,err}；args 逐个作为独立 argv，不拼接 */
export const apiRaw = (sub, ...args) => run(`sh ${shellQuote(API)} ${sh([sub, ...args])}`);

/** 只取 stdout（多数命令） */
export async function api(sub, ...args) {
  const r = await apiRaw(sub, ...args);
  return r.out || '';
}

/** 取最后一条非空行，并去掉 ERR 前缀 */
export const lastLine = (txt) =>
  String(String(txt || '').trim().split('\n').filter(Boolean).pop() || '').replace(/^ERR\s+/, '');

/** 域名/其它 明细（kind=dom|other, arg=域名） */
export const netdet = (kind, arg) => api('netdet', kind, arg);

/** devact 动作；每个 part 独立转义 */
export const devact = (...parts) => apiRaw('devact', ...parts);

/** 写入临时配置再 save */
export async function saveConfigText(text) {
  const bytes = new TextEncoder().encode(text);
  let bin = '';
  for (let i = 0; i < bytes.length; i += 8192) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
  const b64 = btoa(bin);
  const w = await run(`printf '%s' '${b64}' | base64 -d > ${shellQuote(TMP_NEW)}`);
  if (w.code !== 0) return { ok: false, msg: lastLine(w.err) || lastLine(w.out) || ('exit ' + w.code) };
  const r = await apiRaw('save');
  if (/^OK/.test(r.out || '')) return { ok: true, backup: String(r.out).trim().split(/\s+/)[1] || '' };
  return { ok: false, msg: lastLine(r.out) || lastLine(r.err) || ('exit ' + r.code) };
}
