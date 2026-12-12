/* 展示模式开关的回归测试（1.75-dev 踩过：开关被自己的守卫锁死）
 *
 * 为什么不是一个纯点击测试：happy-dom 渲染配置页会在组件内部
 * （HTMLInputElement.computeValidity）抛异常，页面停在状态页，点不到那个开关。
 * 所以这里分两层：
 *   1) 静态护栏：toggleDemo 的守卫里**不许**出现 A.isDemo()——这正是那个 bug；
 *   2) 行为断言：用假的管理器桥启动，确认它真的去读了 demo status / demo data。
 */
import { Window } from 'happy-dom';
import { readdirSync, readFileSync } from 'node:fs';

let bad = 0;
const ok = (m) => console.log('✓', m);
const no = (m) => { console.log('✗', m); bad++; };

/* ---- 1) 静态护栏 ---- */
const src = readFileSync('./src/app.js', 'utf8');
const at = src.indexOf('async function toggleDemo(');
if (at < 0) no('找不到 toggleDemo');
else {
  const body = src.slice(at, src.indexOf('\n}', at));
  // 去掉行注释再找「if (...) return snack(...)」那一条守卫，
  // 否则注释里为了解释这个 bug 提到的 A.isDemo() 也会被算进去
  const code = body.split('\n').map((l) => l.replace(/\/\/.*$/, '')).join('\n');
  const guardLine = (code.match(/^\s*if\s*\([^\n]*\)\s*return snack[^\n]*/m) || [''])[0];
  if (!guardLine) no('toggleDemo 里找不到守卫语句（改结构了？）');
  else if (/A\.isDemo\(\)/.test(guardLine)) no(`守卫把展示模式也拦了：${guardLine.trim()}，开关会把自己锁死`);
  else ok('toggleDemo 的守卫不拦展示模式本身');
}

/* ---- 2) 行为断言 ---- */
const win = new Window({ url: 'http://127.0.0.1:5174/' });
for (const k of Object.getOwnPropertyNames(win)) {
  if (k in globalThis) continue;
  try { const v = win[k]; if (typeof v === 'function' || (v && typeof v === 'object')) Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true }); } catch { /* noop */ }
}
for (const k of ['window', 'document', 'customElements', 'Element', 'Node', 'Document', 'CSSStyleSheet', 'requestAnimationFrame', 'getComputedStyle', 'navigator']) {
  try { Object.defineProperty(globalThis, k, { value: win[k], configurable: true, writable: true }); } catch { /* noop */ }
}
if (!win.Element.prototype.attachInternals) {
  win.Element.prototype.attachInternals = function () {
    return { setFormValue() {}, setValidity() {}, checkValidity() { return true; }, reportValidity() { return true; },
      get form() { return null; }, get labels() { return []; }, get validity() { return { valid: true }; },
      get willValidate() { return false; }, get validationMessage() { return ''; },
      states: { add() {}, delete() {}, has() { return false; } } };
  };
}

const calls = [];
win.ksu = {
  exec(cmd, _o, name) {
    calls.push(cmd);
    let out = '';
    if (/'demo'\s+'status'/.test(cmd)) out = '1';
    else if (/'demo'\s+'(off|on)'/.test(cmd)) out = 'OK';
    setTimeout(() => { try { win[name](0, out, ''); } catch { /* noop */ } }, 0);
  },
};
win.document.body.innerHTML = '<div id="app"></div>';
process.on('unhandledRejection', () => { /* happy-dom 的已知噪音 */ });

const entry = readdirSync('../webroot/assets').find((f) => f.endsWith('.js'));
await import('../webroot/assets/' + entry);
await new Promise((r) => setTimeout(r, 700));

const asked = (what) => calls.some((c) => new RegExp(`'demo'\\s+'${what}'`).test(c));
if (asked('status')) ok('启动时读了 demo status'); else no('启动时没有读 demo status');
if (asked('data')) ok('启动时读了 demo data（自定义演示数据）'); else no('启动时没有读 demo data');

console.log(bad ? `\n✗ ${bad} 项失败` : '\n✓ 全部通过');
process.exitCode = bad ? 1 : 0;
