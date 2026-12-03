import { Window } from 'happy-dom';
import { readdirSync, readFileSync } from 'node:fs';

const win = new Window({ url: 'http://127.0.0.1:5174/' });
for (const k of Object.getOwnPropertyNames(win)) {
  if (k in globalThis) continue;
  try { const v = win[k]; if (typeof v === 'function' || (v && typeof v === 'object')) Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true }); } catch {}
}
for (const k of ['window','document','customElements','Element','Node','Document','CSSStyleSheet','requestAnimationFrame','getComputedStyle','navigator']) {
  try { Object.defineProperty(globalThis, k, { value: win[k], configurable: true, writable: true }); } catch {}
}
if (!win.Element.prototype.attachInternals) {
  win.Element.prototype.attachInternals = function () {
    return { setFormValue(){}, setValidity(){}, checkValidity(){return true}, reportValidity(){return true},
      get form(){return null}, get labels(){return []}, get validity(){return {valid:true}},
      get willValidate(){return false}, get validationMessage(){return ''},
      states:{add(){},delete(){},has(){return false}} };
  };
}
win.document.body.innerHTML = '<div id="app"></div>';
process.on('unhandledRejection', (e) => console.log('REJECT:', e?.message ?? e));

const entry = readdirSync('../webroot/assets').find((f) => f.endsWith('.js'));
await import('../webroot/assets/' + entry);
await new Promise((r) => setTimeout(r, 600));

const app = document.getElementById('app');
console.log('根节点:', app?.firstElementChild?.className);
console.log('底部导航项:', document.querySelectorAll('.nav-tab').length);
console.log('卡片数:', document.querySelectorAll('.card').length);
console.log('状态大字:', document.querySelector('.big')?.textContent);
console.log('顶栏副标题:', document.querySelector('.top-bar .sub')?.textContent);
console.log('值行数:', document.querySelectorAll('.kv').length);

// 切到控制页
const tabs = document.querySelectorAll('.nav-tab');
tabs[1].click();
await new Promise((r) => setTimeout(r, 300));
console.log('控制页卡片:', document.querySelectorAll('.card').length, '| 开关:', document.querySelectorAll('md-switch').length, '| 按钮:', document.querySelectorAll('md-filled-button,md-filled-tonal-button,md-outlined-button').length);
tabs[4].click();
await new Promise((r) => setTimeout(r, 300));
console.log('切到日志后卡片数:', document.querySelectorAll('.card').length);
console.log('active tab:', document.querySelector('.nav-tab.active .label')?.textContent);

// ---- 安全区回归（1.22 踩过） -------------------------------------------
// 顶栏必须优先用管理器注入的 --safe-area-inset-*：Android WebView 里
// env(safe-area-inset-*) 恒为 0，只靠它顶栏会被状态栏/挖孔遮挡。
const cssBundle = readdirSync('../webroot/assets')
  .filter((f) => f.endsWith('.css'))
  .map((f) => readFileSync('../webroot/assets/' + f, 'utf8'))
  .join('\n');
const usesManagerInset = /--top-inset:\s*var\(--safe-area-inset-top/.test(cssBundle);
const envOnly = /--top-inset:\s*env\(/.test(cssBundle);
const bottomOk = /--bottom-inset:\s*var\(--safe-area-inset-bottom/.test(cssBundle);
console.log('安全区顶部:', usesManagerInset ? '✓ 用 --safe-area-inset-top' : '✗ 没有用管理器变量');
console.log('安全区底部:', bottomOk ? '✓ 用 --safe-area-inset-bottom' : '✗ 没有用管理器变量');
if (envOnly) console.log('安全区警告: ⚠ --top-inset 直接依赖 env()，真机上会是 0');
if (!usesManagerInset || !bottomOk || envOnly) process.exitCode = 1;
