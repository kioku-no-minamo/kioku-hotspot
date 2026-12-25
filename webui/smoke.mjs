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
const _typeDesc = Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype, 'type');
Object.defineProperty(win.HTMLInputElement.prototype, 'type', {
  configurable: true, get: _typeDesc.get,
  set(v) { if (v === undefined || v === null) return; _typeDesc.set.call(this, v); },
});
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

// 切到配置页
const tabs = document.querySelectorAll('.nav-tab');
tabs[1].click();
await new Promise((r) => setTimeout(r, 300));
console.log('配置页卡片:', document.querySelectorAll('.card').length, '| 开关:', document.querySelectorAll('md-switch').length, '| 按钮:', document.querySelectorAll('md-filled-button,md-filled-tonal-button,md-outlined-button').length);
tabs[tabs.length - 1].click();
await new Promise((r) => setTimeout(r, 300));
console.log('切到关于页后卡片数:', document.querySelectorAll('.card').length);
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

// 收起的保存栏必须彻底不参与命中测试：它贴在底栏上方，translateY(110%)
// 之后正好落在底栏位置，会把导航条盖住、点击也吃掉
const barGuard = /\.savebar\{[^}]*visibility:hidden/.test(cssBundle) &&
                 /\.savebar\{[^}]*pointer-events:none/.test(cssBundle);
console.log('保存栏收起:', barGuard ? '✓ 不遮挡底栏' : '✗ 收起后仍会盖住底栏');
if (!barGuard) process.exitCode = 1;

// ---- 本地化回归 -----------------------------------------------------------
// 英文模式下每个页面都不该出现中文（示例数据已统一成线上那种英文日志）
const CJK = /[\u4e00-\u9fff]/;
const ATTRS = ['label', 'placeholder', 'aria-label', 'supporting-text', 'title'];
function cjkNodes() {
  const out = [];
  const root = document.getElementById('app');
  (function walk(n) {
    for (let c = n.firstChild; c; c = c.nextSibling) {
      if (c.nodeType === 3) { if (CJK.test(c.nodeValue)) out.push(c.nodeValue); }
      else if (c.nodeType === 1 && !c.classList.contains('log-box')) walk(c);
    }
  })(root);
  // 属性也要查：输入框的 label / supporting-text 是走 tf() 翻的，
  // 漏词表时文本节点里看不出来，只在属性里留着中文
  for (const el of root.querySelectorAll('*')) {
    for (const a of ATTRS) {
      const v = el.getAttribute(a);
      if (v && CJK.test(v)) out.push(`${a}="${v}"`);
    }
  }
  return out;
}
let tabBtns = document.querySelectorAll('.nav-tab');
const leaks = [];
const tabBroken = [];
for (let i = 0; i < tabBtns.length; i++) {
  const want = tabBtns[i].querySelector('.label')?.textContent.trim();
  tabBtns[i].click();
  await new Promise((r) => setTimeout(r, 250));
  // 渲染如果抛异常，整棵树的更新会中断，顶栏标题就还停在上一页
  const got = document.querySelector('.top-bar h1')?.textContent.trim();
  if (!got || got !== want) tabBroken.push(`${want} → ${got}`);
  // 副标题每页都要在，否则标题块高度会变、切页时 h1 上下跳
  if (!document.querySelector('.top-bar .sub')?.textContent.trim()) tabBroken.push(`${want}: 缺副标题`);
  for (const t of cjkNodes()) leaks.push(`${want}: ${JSON.stringify(t)}`);
}
console.log('页签切换:', tabBroken.length ? `✗ ${tabBroken.join(', ')}` : '✓ 每个页签都能渲染');
if (tabBroken.length) process.exitCode = 1;
console.log('本地化:', leaks.length ? `✗ 英文界面残留中文 ${leaks.length} 处` : `✓ ${tabBtns.length} 个页面均无中文残留`);
if (leaks.length) { leaks.slice(0, 8).forEach((x) => console.log('   ', x)); process.exitCode = 1; }

// ---- 语言按钮循环：auto(系统) → 中文 → 日本語 → Español → Latina → English ----
// 不把 auto 当独立一档；系统是英文时旧顺序会看到 English→中文→English 的重复。
const langBtn = () => document.querySelectorAll('.top-bar md-icon-button')[0];
const navLabels = () => [...document.querySelectorAll('.nav-tab')]
  .map((b) => b.querySelector('.label')?.textContent.trim() || b.textContent.trim());
const nextLang = async () => { langBtn().click(); await new Promise((r) => setTimeout(r, 300)); };
async function auditPages(label) {
  const tabsNow = [...document.querySelectorAll('.nav-tab')];
  const bad = [];
  const broken = [];
  for (let i = 0; i < tabsNow.length; i++) {
    const want = tabsNow[i].querySelector('.label')?.textContent.trim();
    tabsNow[i].click();
    await new Promise((r) => setTimeout(r, 250));
    const got = document.querySelector('.top-bar h1')?.textContent.trim();
    if (!got || got !== want) broken.push(`${want} → ${got}`);
    for (const x of cjkNodes()) bad.push(`${label}: ${JSON.stringify(x)}`);
  }
  console.log(`本地化(${label}):`, bad.length ? `✗ 残留中文 ${bad.length} 处` : `✓ ${tabsNow.length} 个页面均无中文残留`);
  if (bad.length) { bad.slice(0, 8).forEach((x) => console.log('   ', x)); process.exitCode = 1; }
  if (broken.length) { console.log(`页签(${label}): ✗ ${broken.join(', ')}`); process.exitCode = 1; }
}

// 中文界面必须还是中文（换语言是整棵树重建，静态文案也要跟着回中文）
await nextLang(); // auto(en) -> zh
const zhOk = /[\u4e00-\u9fff]/.test(document.getElementById('app').textContent);
// 日志行是英文源文，中文界面下必须被 LOG_RULES 翻回来
const logTab = document.querySelectorAll('.nav-tab');
logTab[logTab.length - 1].click(); // 1.46 起日志卡在「关于」页（最后一个 tab）
await new Promise((r) => setTimeout(r, 300));
const zhLog = document.querySelector('.log-box')?.textContent || '';
const zhLogOk = /[\u4e00-\u9fff]/.test(zhLog);
// 带组件前缀的日志行（[vipmap] …）也必须命中规则：trLog 要先剥掉 [tag] 再匹配
const tagLogOk = zhLog.includes('固定入口') && !zhLog.includes('✓ vip:');
console.log('中文界面:', zhOk ? '✓ 为中文' : '✗ 没有中文');
console.log('中文日志:', zhLogOk ? '✓ 日志行已译成中文' : '✗ 日志行还是英文');
console.log('组件日志:', tagLogOk ? '✓ 带 [vipmap] 前缀的行也译成中文' : '✗ 组件前缀行未被翻译');
if (!zhOk || !zhLogOk || !tagLogOk) process.exitCode = 1;

await nextLang(); // zh -> ja
const jaOk = navLabels().includes('設定') && !navLabels().includes('Config');
console.log('日本語界面:', jaOk ? '✓ 日本語' : `✗ ${navLabels().join(' / ')}`);

await nextLang(); // ja -> es
const esNavOk = navLabels().includes('Configuración');
await auditPages('es');
const esLog = document.querySelector('.log-box')?.textContent || '';
const esLogOk = esLog.includes('conectado al cargador') && esLog.includes('batería') && !esLog.includes('✓ on charger');
console.log(' Español界面:', esNavOk ? '✓ 西语' : `✗ ${navLabels().join(' / ')}`);
console.log(' Español日志:', esLogOk ? '✓ 日志行已译成西语' : '✗ 日志行仍是英文/中文');
if (!esNavOk || !esLogOk) process.exitCode = 1;

await nextLang(); // es -> la
const laNavOk = navLabels().includes('Configuratio');
await auditPages('la');
console.log(' Latina界面:', laNavOk ? '✓ 拉丁语' : `✗ ${navLabels().join(' / ')}`);

await nextLang(); // la -> en
tabBtns = document.querySelectorAll('.nav-tab');
const backEnOk = navLabels().includes('Config');
await auditPages('en');
const langCycleOk = zhOk && jaOk && esNavOk && laNavOk && backEnOk;
console.log('语言循环:', langCycleOk ? '✓ auto(en) → 中文 → 日本語 → Español → Latina → English（无重复 English）' : '✗ 顺序不符合预期');
if (!langCycleOk) process.exitCode = 1;
// ---- 连接页：列表渲染 + 点按生成规则表单 ----
tabBtns[3].click();
await new Promise((r) => setTimeout(r, 350));
const connItems = document.querySelectorAll('.page md-list-item').length;
const connOk = connItems >= 2;                 // 演示数据：3 条连接 + 2 条规则
const firstConn = document.querySelector('.page md-list-item');
if (firstConn) firstConn.click();
await new Promise((r) => setTimeout(r, 300));
const formOk = !!document.querySelector('.rule-grid') && !!document.querySelector('.rule-preview');
const connRowsEl = [...document.querySelectorAll('.conn-list md-list-item')];
const dotsOk = connRowsEl.length > 0 && connRowsEl.every((li) => li.querySelector('.status-dot'));
console.log('连接页:', connOk ? `✓ ${connItems} 行` : '✗ 没有连接记录');
console.log('连接→规则:', formOk ? '✓ 点按后出现规则表单（含匹配预览）' : '✗ 表单不完整');
console.log('连接行结构:', dotsOk ? '✓ 每行都有出口色点' : '✗ 行结构与色点数量不符');
if (!connOk || !formOk || !dotsOk) process.exitCode = 1;

// ---- 配置页：放弃按钮（1.22 曾因 anyInvalid() 把三个按钮全禁用）----
// 1.46 的 tab 顺序：状态 / 配置 / 设备 / 关于
tabBtns[1].click();
await new Promise((r) => setTimeout(r, 400));
const flds = () => document.querySelectorAll('md-filled-text-field, md-outlined-text-field');
const barBtns = () => [...document.querySelectorAll('.savebar md-text-button, .savebar md-outlined-button, .savebar md-filled-button')];
if (!flds().length) {
  console.log('配置页: ✗ 没有渲染出字段'); process.exitCode = 1;
} else if (!customElements.get('md-outlined-text-field') && !customElements.get('md-filled-text-field')) {
  // 没注册的自定义元素只会渲染成空壳：属性都在，界面一片空白
  console.log('配置页: ✗ 文本框组件没注册（main.js 少 import）'); process.exitCode = 1;
} else {
  const before = flds()[0].value;
  flds()[0].value = '999';
  flds()[0].dispatchEvent(new win.Event('input', { bubbles: true }));
  await new Promise((r) => setTimeout(r, 200));
  const discardEnabled = !barBtns()[0].hasAttribute('disabled');
  barBtns()[0].click();
  await new Promise((r) => setTimeout(r, 250));
  const reverted = flds()[0].value === before;
  console.log('配置页放弃:', discardEnabled && reverted ? '✓ 可点且已还原' : `✗ 可点=${discardEnabled} 还原=${reverted}`);
  if (!(discardEnabled && reverted)) process.exitCode = 1;

  flds()[0].value = 'abc';
  flds()[0].dispatchEvent(new win.Event('input', { bubbles: true }));
  await new Promise((r) => setTimeout(r, 200));
  const saveBlocked = barBtns()[1].hasAttribute('disabled');
  const discardStill = !barBtns()[0].hasAttribute('disabled');
  console.log('配置页校验:', saveBlocked && discardStill ? '✓ 非法值只拦保存，放弃仍可用' : `✗ 保存禁用=${saveBlocked} 放弃可用=${discardStill}`);
  if (!(saveBlocked && discardStill)) process.exitCode = 1;
}

// ---- 日志：1.46 起在「关于」页底部的运行日志卡 ----
tabBtns[tabBtns.length - 1].click();
await new Promise((r) => setTimeout(r, 300));
const logText = document.querySelector('.log-box')?.textContent ?? '';
const logLines = document.querySelectorAll('.log-box pre span').length;
const logBad = logText.includes('[object Object]') || logLines < 2;
console.log('日志页:', logBad ? `✗ 异常（${logLines} 行）` : `✓ ${logLines} 行正常`);
if (logBad) process.exitCode = 1;

// ---- 状态页：围栏距离要用 config.conf 的中心算，不能用 (0,0) ----
tabBtns[0].click();
await new Promise((r) => setTimeout(r, 350));
const geo = document.getElementById('app').textContent.match(/(\d+)\s*\/\s*(\d+)\s*m/);
const dist = geo ? Number(geo[1]) : -1;
const geoOk = dist >= 0 && dist < 5000;
console.log('围栏距离:', geoOk ? `✓ ${dist} m` : `✗ ${dist} m（没读到配置，按 (0,0) 算了）`);
if (!geoOk) process.exitCode = 1;

// ---- 展示模式开关（配置页 / 高级）----
tabBtns[1].click();
await new Promise((r) => setTimeout(r, 300));
const advBtn = [...document.querySelectorAll('md-outlined-segmented-button')]
  .find((b) => /Advanced|高级/.test(b.getAttribute('label') || ''));
if (advBtn) { advBtn.click(); await new Promise((r) => setTimeout(r, 300)); }
const cfgText = document.getElementById('app').textContent;
const demoCardOk = /Showcase mode|展示模式/.test(cfgText);
  const demoSwitchOk = !!document.querySelector('md-switch');
  console.log('展示模式开关:', (demoCardOk && demoSwitchOk) ? '✓ 高级页有开关' : `✗ 卡片=${demoCardOk} 开关=${demoSwitchOk}`);
  if (!demoCardOk || !demoSwitchOk) process.exitCode = 1;

  // ---- 2.08：端口转发编辑器嵌入「端口转发」组；关闭开关时不显示 ----
  {
    const findPf = () => [...document.querySelectorAll('details.card.adv')]
      .find((d) => /Port forwarding|端口转发/.test(d.querySelector('summary')?.textContent || ''));
    const pf1 = findPf();
    const editor = pf1?.querySelector('.pf-editor');
    const nestedOk = !!pf1 && !!editor && !!editor.querySelector('md-filled-button');
    console.log('端口转发嵌入:', nestedOk ? '✓ 规则编辑器位于「端口转发」高级组内' : '✗ 未找到内嵌编辑器');
    if (!nestedOk) process.exitCode = 1;
    const standalone = [...document.querySelectorAll('.card:not(details)')]
      .filter((c) => /Port forwarding|端口转发/.test(c.querySelector('h2')?.textContent || ''));
    console.log('端口转发独立卡:', standalone.length === 0 ? '✓ 已移除独立卡片' : `✗ 仍有 ${standalone.length} 张`);
    if (standalone.length) process.exitCode = 1;
    const swOff = pf1?.querySelector('md-switch');
    if (!swOff) {
      console.log('端口转发关闭隐藏: ✗ 组内没有 PORTFWD_ENABLE 开关');
      process.exitCode = 1;
    } else {
      swOff.selected = false;
      swOff.dispatchEvent(new win.Event('change', { bubbles: true }));
      await new Promise((r) => setTimeout(r, 250));
      const pf2 = findPf();
      const hidden = !!pf2 && !pf2.querySelector('.pf-editor');
      console.log('端口转发关闭隐藏:', hidden ? '✓ 关闭后不显示规则编辑器' : '✗ 关闭后仍显示');
      if (!hidden) process.exitCode = 1;
      const swOn = pf2?.querySelector('md-switch');
      if (swOn) {
        swOn.selected = true;
        swOn.dispatchEvent(new win.Event('change', { bubbles: true }));
        await new Promise((r) => setTimeout(r, 250));
        const back = !!findPf()?.querySelector('.pf-editor');
        console.log('端口转发开启恢复:', back ? '✓ 重新开启后编辑器回来' : '✗ 重新开启后编辑器未回来');
        if (!back) process.exitCode = 1;
      }
    }
    // Force advanced 组存在且包含两个开关 + 时段输入（demo 默认开启 timed）
    const fg = [...document.querySelectorAll('details.card.adv')]
      .find((d) => /Force mode|强制模式/.test(d.querySelector('summary')?.textContent || ''));
    const fgOk = !!fg && fg.querySelectorAll('md-switch').length === 2 && !!fg.querySelector('md-outlined-text-field');
    console.log('Force 高级设置:', fgOk ? '✓ 时长询问 / 时段开关 / 时段输入已出现' : '✗ 组或字段缺失');
    if (!fgOk) process.exitCode = 1;
  }

  // ---- 关于页：耗电统计（1.46 起流量卡拆到「设备 / 关于」，旧 hero 卡已移除）----
tabBtns[tabBtns.length - 1].click();   // 关于在最后（连接页在它前面）
await new Promise((r) => setTimeout(r, 350));
const aboutText = document.getElementById('app').textContent;
const statsOk = /Power stats|耗电统计/.test(aboutText) && /mAh/.test(aboutText);
console.log('耗电统计:', statsOk ? '✓ 有数据' : '✗ 没有耗电统计卡或没有数据');
if (!statsOk) process.exitCode = 1;

// ---- 域名列表默认折叠成 Top10 ----
const domRows = () => document.querySelectorAll('.net-row').length;
const foldBtn = () => [...document.querySelectorAll('md-text-button')]
  .find((b) => /Show all|Collapse|展开全部|收起/.test(b.textContent));
const collapsed = domRows();
const hadBtn = !!foldBtn();
if (hadBtn) { foldBtn().click(); await new Promise((r) => setTimeout(r, 250)); }
const expanded = domRows();
const foldOk = !hadBtn || (collapsed === 10 && expanded > 10);
  console.log('域名折叠:', foldOk ? `✓ 默认 ${collapsed} 行，展开后 ${expanded} 行` : `✗ 默认 ${collapsed} 行 / 展开 ${expanded} 行`);
  if (!foldOk) process.exitCode = 1;

  // ---- 2.08：Status → Force Mode 时长弹窗（M3 radio + checkbox + 输入校验） ----
  tabBtns[0].click();
  await new Promise((r) => setTimeout(r, 350));
  // 2.08：Availability / Stability 折叠，并排在 Hotspot over VPN + Location 之后
  {
    const kids = [...document.querySelector('.page').children];
    const ctrlIdx = kids.findIndex((el) => /Hotspot over VPN|热点流量走 VPN/.test(el.textContent)
      && /Location|定位/.test(el.textContent));
    const avail = kids.find((el) => el.tagName === 'DETAILS' && el.classList.contains('card')
      && /Availability|可用性/.test(el.querySelector('summary')?.textContent || ''));
    const stab = kids.find((el) => el.tagName === 'DETAILS' && el.classList.contains('card')
      && /Stability|稳定性/.test(el.querySelector('summary')?.textContent || ''));
    const orderOk = ctrlIdx >= 0 && avail && stab && kids.indexOf(avail) > ctrlIdx && kids.indexOf(stab) > kids.indexOf(avail);
    const collapsedOk = !!avail && !!stab && !avail.open && !stab.open;
    console.log('Availability/Stability:', orderOk && collapsedOk
      ? '✓ 均折叠并排在 Hotspot over VPN / Location 之后'
      : `✗ order=${orderOk} collapsed=${collapsedOk} ctrl=${ctrlIdx} avail=${kids.indexOf(avail)} stab=${kids.indexOf(stab)}`);
    if (!(orderOk && collapsedOk)) process.exitCode = 1;
  }
  const forceBtn = () => document.querySelector('.card.hero md-filled-button');
  if (!forceBtn()) {
    console.log('Force 时长弹窗: ✗ 状态页没有 Force 按钮');
    process.exitCode = 1;
  } else {
    forceBtn().click();
    await new Promise((r) => setTimeout(r, 350));
    let dlg = document.querySelector('md-dialog');
    let radios = [...(dlg?.querySelectorAll('md-radio') || [])];
    const cb = () => dlg?.querySelector('#force-noask');
    const hours = () => dlg?.querySelector('#force-hours');
    const optsOk = !!dlg && radios.length === 4 && !!cb() && !!hours();
    console.log('Force 时长弹窗:', optsOk ? '✓ 4 个 radio 选项 + 自定义输入 + md-checkbox' : `✗ dialog=${!!dlg} radios=${radios.length}`);
    if (!optsOk) process.exitCode = 1;
    if (optsOk) {
      // 1h 选项：确认后关闭弹窗
      radios.forEach((r) => { r.checked = r.value === '1h'; });
      dlg.querySelector('#force-ok').click();
      await new Promise((r) => setTimeout(r, 350));
      const ok1 = !document.querySelector('md-dialog');
      console.log('Force 1h 选项:', ok1 ? '✓ 选 1 小时后弹窗关闭' : '✗ 弹窗未关闭');
      if (!ok1) process.exitCode = 1;

      // 自定义 0 小时：拦截并提示，弹窗保留
      if (!document.querySelector('md-dialog')) { forceBtn()?.click(); await new Promise((r) => setTimeout(r, 350)); dlg = document.querySelector('md-dialog'); }
      if (dlg) {
        radios = [...dlg.querySelectorAll('md-radio')];
        radios.forEach((r) => { r.checked = r.value === 'custom'; });
        const f = hours();
        f.value = '0';
        f.dispatchEvent(new win.Event('input', { bubbles: true }));
        dlg.querySelector('#force-ok').click();
        await new Promise((r) => setTimeout(r, 250));
        const err = document.querySelector('#force-err')?.textContent || '';
        const invalidOk = !!document.querySelector('md-dialog') && /greater than 0|大于 0/.test(err);
        console.log('Force 自定义校验:', invalidOk ? '✓ 0 小时被拦截且弹窗保留' : `✗ err=${err}`);
        if (!invalidOk) process.exitCode = 1;
        f.value = '0.5';
        f.dispatchEvent(new win.Event('input', { bubbles: true }));
        dlg.querySelector('#force-ok').click();
        await new Promise((r) => setTimeout(r, 350));
        const ok2 = !document.querySelector('md-dialog');
        console.log('Force 自定义时长:', ok2 ? '✓ 0.5h 合法值可确认' : '✗ 自定义合法值未关闭');
        if (!ok2) process.exitCode = 1;
      }

      // 勾选“不再询问”：永久关闭此设置，再次点击 Force 直接走旧行为、不再弹窗
      if (!document.querySelector('md-dialog')) { forceBtn()?.click(); await new Promise((r) => setTimeout(r, 350)); dlg = document.querySelector('md-dialog'); }
      if (dlg) {
        radios = [...dlg.querySelectorAll('md-radio')];
        radios.forEach((r) => { r.checked = r.value === 'manual'; });
        cb().checked = true;
        dlg.querySelector('#force-ok').click();
        await new Promise((r) => setTimeout(r, 350));
        const closed3 = !document.querySelector('md-dialog');
        forceBtn()?.click();
        await new Promise((r) => setTimeout(r, 350));
        const noDlg = !document.querySelector('md-dialog');
        console.log('Force 不再询问:', closed3 && noDlg ? '✓ 勾选后永久关闭本设置，再次点击不再弹窗' : `✗ closed=${closed3} noDlg=${noDlg}`);
        if (!(closed3 && noDlg)) process.exitCode = 1;
      }
    }
  }

  // ---- 彩蛋：连点标题 7 下 ----
const titleEl = document.querySelector('.top-bar h1');
for (let i = 0; i < 7; i++) { titleEl.click(); await new Promise((r) => setTimeout(r, 60)); }
await new Promise((r) => setTimeout(r, 400));
const eggCard = [...document.querySelectorAll('.card')].find((c) => /About/.test(c.textContent));
const eggLeaks = eggCard ? cjkNodes() : [];
const eggOk = !!eggCard && eggLeaks.length === 0;
console.log('彩蛋:', eggOk ? '✓ 连点 7 下出现「关于」，且无中文残留' : (eggCard ? `✗ 文案残留 ${JSON.stringify(eggLeaks)}` : '✗ 没出来'));
if (!eggOk) process.exitCode = 1;

/* ---- 静态：UI 里的中文单引号字面量必须都在 DICT 里 ----
   页面级 smoke 只看得到「渲染出来」的文字；busy overlay / snack / 确认框这类瞬时文案
   只在点击后出现，漏词条时会被 RULES 半翻成 "On强制…" 这种。这里直接扫源码。 */
{
  const appSrc = readFileSync('./src/app.js', 'utf8');
  const i18nSrc = readFileSync('./src/lib/i18n.js', 'utf8');
  const allow = new Set(['# Auto Hotspot 配置', 'portal_line=状态: 未运行']);   // 演示数据内容，不是界面文案
  const lits = new Set();
  for (const m of appSrc.matchAll(/'([^'\n]*[\u4e00-\u9fff][^'\n]*)'/g)) lits.add(m[1]);
  const gaps = [...lits].filter((k) => !allow.has(k) && !/[`$<>]/.test(k) && !i18nSrc.includes(`'${k}':`));
  console.log('DICT 覆盖:', gaps.length ? `✗ 缺 ${gaps.length} 条: ${gaps.slice(0, 4).join(' | ')}` : '✓ 中文 UI 字面量全部有词条');
  if (gaps.length) process.exitCode = 1;
}
