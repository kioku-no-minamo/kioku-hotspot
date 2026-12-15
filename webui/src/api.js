/* auto_hotspot 的 api.sh 封装 */
import { run } from './ksu.js';

export const MOD_DIR = '/data/adb/modules/auto_hotspot';
export const API = MOD_DIR + '/webroot/api.sh';
export const TMP_NEW = '/data/local/tmp/ah_webui.conf.new';

// 所有参数都经过 POSIX 单引号转义；域名/SNI/MAC 等来自网络的数据不能直接拼进 root shell。
export const shellQuote = (s) => "'" + String(s).replace(/'/g, "'\\''") + "'";

const sh = (parts) => parts.map(shellQuote).join(' ');

/* ---------------------------------------------------------------------------
   展示模式：开了之后 WebUI 里一个真实字段都不许出现。
   做法是「读」全部走 app.js 里的预览数据（每个加载函数本来就有预览分支），
   「写」在这里统一吞掉 —— 只有 demo 子命令本身必须真的下发，否则关不掉。
   --------------------------------------------------------------------------- */
let DEMO = false;
export const isDemo = () => DEMO;
export const setDemo = (v) => { DEMO = !!v; };

/** 原始结果 {code,out,err}；args 逐个作为独立 argv，不拼接 */
export const apiRaw = (sub, ...args) => {
  if (DEMO && sub !== 'demo') return Promise.resolve({ code: 0, out: 'OK', err: '' });
  // 定位要等 GPS：缓存过期时 GetLoc 最长会等约 65 秒（21s 快路径 + 43s 慢循环），
  // exec 的默认 15s 超时会把还没跑完的结果直接丢掉。
  const timeout = sub === 'loc' ? 120000 : undefined;
  return run(`sh ${shellQuote(API)} ${sh([sub, ...args])}`, undefined, timeout);
};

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
  if (DEMO) return { ok: true, backup: 'demo' };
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
