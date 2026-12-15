/* ============================================================================
   管理器桥（与 chrome_doh 同款）

   ⚠ 关键：ksu.exec / ksu.spawn 的第三个参数是【挂在 window 上的函数名】，
     不是函数对象。传函数对象进去，回调永远不会触发，Promise 就永久挂起。
   ========================================================================== */

const g = typeof window !== 'undefined' ? window : {};
export const ksu = g.ksu || g.mmrl?.KernelSU || null;
export const inManager = !!ksu;
export const apiKind = !ksu
  ? 'mock'
  : typeof ksu.exec === 'function'
    ? 'exec'
    : typeof ksu.spawn === 'function' ? 'spawn' : '无 exec/spawn';

let seq = 0;
const uid = (p) => `__m3_${p}_${++seq}_${Date.now()}`;

/** 执行命令 → { code, out, err }，永不 reject / 永不永久挂起 */
export function exec(cmd, timeoutMs = 15000) {
  return new Promise((resolve) => {
    if (!inManager || typeof ksu.exec !== 'function') {
      return resolve({ code: 127, out: '', err: 'no ksu.exec' });
    }
    const name = uid('x');
    let done = false;
    const finish = (r) => {
      if (done) return;
      done = true;
      try { delete g[name]; } catch { /* noop */ }
      resolve(r);
    };
    g[name] = (errno, stdout, stderr) => finish({ code: errno | 0, out: stdout || '', err: stderr || '' });
    try {
      ksu.exec(cmd, '{}', name);          // ← 传名字
    } catch (e) {
      finish({ code: -1, out: '', err: String(e && e.message || e) });
    }
    setTimeout(() => finish({ code: -2, out: '', err: 'timeout' }), timeoutMs);
  });
}

/** 长任务流式读取 */
export function spawn(cmd, onData, timeoutMs = 240000) {
  return new Promise((resolve) => {
    if (!inManager || typeof ksu.spawn !== 'function') {
      return resolve({ code: 127, out: '', err: 'no ksu.spawn' });
    }
    const name = uid('s');
    const out = [], err = [];
    let done = false;
    const finish = (code) => {
      if (done) return;
      done = true;
      try { delete g[name]; } catch { /* noop */ }
      resolve({ code: code | 0, out: out.join('\n'), err: err.join('\n') });
    };
    const stream = (arr) => ({
      emit: (ev, data) => { if (ev === 'data' && data != null) { arr.push(String(data)); onData?.(String(data)); } },
      on: () => {},
    });
    g[name] = {
      stdout: stream(out),
      stderr: stream(err),
      emit: (type, arg) => {
        if (type === 'exit') finish(arg);
        else if (type === 'error') finish(arg?.exitCode ?? -1);
      },
    };
    try {
      ksu.spawn(cmd, '[]', '{}', name);
    } catch (e) {
      finish(-1);
    }
    setTimeout(() => finish(-2), timeoutMs);
  });
}

/** 优先 spawn（能拿 stderr 流），否则 exec。
    timeoutMs 可选：个别命令（定位）要等 GPS，可能远超 exec 默认的 15 秒。 */
export function run(cmd, onData, timeoutMs) {
  if (!inManager) return Promise.resolve({ code: 127, out: '', err: 'mock' });
  return typeof ksu.spawn === 'function'
    ? spawn(cmd, onData, timeoutMs === undefined ? 240000 : timeoutMs)
    : exec(cmd, timeoutMs === undefined ? 15000 : timeoutMs);
}
