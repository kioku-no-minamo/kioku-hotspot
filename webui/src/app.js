/* ============================================================================
   Auto Hotspot WebUI —— Lit + @material/web 重写版
   数据层（parseKV / parseDev / parseConfigText / SCHEMA / 词表）沿用原实现
   ========================================================================== */
import { html, render, nothing } from 'lit';
import { unsafeHTML } from 'lit/directives/unsafe-html.js';
import { icon, mountIcons } from './icons.js';
import { inManager } from './ksu.js';
import * as A from './api.js';
import { t, tf, unit, setLang, getLang, curLang, localizeDom } from './lib/i18n.js';
import { SCHEMA, BASIC_KEYS, RANGES } from './lib/schema.js';
import { rangeError } from './lib/range.js';
import { qrSvg, wifiPayload } from './lib/qr.js';
import {
  parseKV, parseDev, parseConfigText, parseFix, vpnSummary, verdictOf, devState,
  fmtClock, fmtAge, fmtDur, fmtCountdown, fmtSize, haversine, unquote, fmtValue, logCls, esc as rawEsc,
  forceRangesError,
  parseLogArchives,
} from './lib/pure.js';

const ic = (n, s = 24, slot = '') => unsafeHTML(icon(n, s, slot));
const num = (v, d) => { const n = parseFloat(v); return isFinite(n) ? n : d; };

/* ------------------------------------------------------------------ 状态 -- */
const TABS = [
  { id: 'status', icon: 'bolt',   label: '状态' },
  { id: 'cfg',    icon: 'dns',    label: '配置' },
  { id: 'dev',    icon: 'memory', label: '设备' },
  { id: 'conn',   icon: 'terminal', label: '连接' },
  { id: 'about',  icon: 'info',   label: '关于' },
];

const S = {
  tab: 'status',
  lang: 'auto',
  theme: 'auto',
  st: null,
  avail: null,          // 可用性快照（转发规则 / sing-box / VPN / 直连域名）
  stab: null,           // 稳定性健康
  events: '',           // 最近稳定性事件
  dev: null,
  net: null,
  domAll: false,        // 域名列表默认只显示 Top10
  wifi: null,           // 热点 SSID / 密码（分享二维码用）
  qrOpen: false,
  about: null,          // 彩蛋：模块自述
  egg: false,
  cfg: null,
  edits: {},
  logText: '',
  logErr: false,
  logFollow: false,
  logFull: false,
  logArchives: null,      // 归档列表（api logarchives）；null = 还没拉过
  logArchivesErr: false,  // 归档列表读取失败
  logArchive: '',         // 正在查看的归档名；空串 = 实时主日志
  logArchiveErr: false,   // 当前归档读取失败（空态）
  logArchiveBusy: false,  // 正在读取归档
  clientsOpen: false,
  clientSel: null,
  clientVipInput: '',
  apText: '',
  conn: '',             // 最近的连接（TSV，来自 tools/connlog.sh）
  rules: '',            // 分流规则（TSV，来自 tools/rules.sh）
  connFilter: 'all',    // all | vpn | cn
  connAll: false,       // 最近连接默认折叠（超过 CONN_TOP 条时）
  connSel: null,        // 选中的连接（作为规则模板）
  ruleForm: null,       // 正在编辑的规则
  vpnDetail: '',
  pfProto: 'tcp',
  pf: { lport: '', dip: '', dport: '' },
  busy: 0,
  busyText: '',
};

const LOG_ARCHIVE_LIMIT = 12;   // 归档列表最多显示多少个
const LOG_ARCHIVE_LINES = 400;  // 查看归档时请求的最后 N 行

const store = {
  get(k, d) { try { return localStorage.getItem('ah.' + k) ?? d; } catch { return d; } },
  set(k, v) { try { localStorage.setItem('ah.' + k, v); } catch { /* noop */ } },
};

/* ------------------------------------------------------------------ 工具 -- */
const kvRow = (k, v) => html`<div class="kv"><span class="k">${k}</span><span class="v">${v}</span></div>`;
const sect = (title) => html`<div class="sect-title">${title}</div>`;
const badge = (cls, text) => html`<span class="badge ${cls}">${text}</span>`;
const loading = () => html`<div class="card"><p class="muted small" style="margin:0">${t('正在读取…')}</p></div>`;

function cfgVal(k, d = '') {
  const rec = S.cfg && S.cfg.map[k];
  return rec ? rec.val : d;
}
function editedVal(k, d = '') {
  return (k in S.edits) ? S.edits[k] : cfgVal(k, d);
}

/* 按钮原地状态（2026-12-15）：不再用全屏遮罩；把「处理中 → ✓ 完成」挂在被点的
   那个按钮上。click 捕获阶段记下触发元素，act() 直接拿它。 */
let actEl = null, actElAt = 0;
document.addEventListener('click', (e) => {
  const el = e.target && e.target.closest && e.target.closest(
    'md-filled-button,md-outlined-button,md-text-button,md-filled-tonal-button,md-icon-button,md-switch,button');
  if (el) { actEl = el; actElAt = Date.now(); }
}, true);

function actAnchor() {
  const el = actEl;
  if (!el || !el.isConnected || Date.now() - actElAt > 1500) return null;
  if (el.tagName.toLowerCase() === 'md-switch') return null;   // 开关太小，不做原地文字（全局 busy 会灰掉）
  return el;
}
function actBegin(el, text) {
  if (!el) return;
  el._actTok = (el._actTok || 0) + 1;
  el.classList.remove('act-done');
  el.classList.add('act-busy');
  el.setAttribute('data-act-label', t(text || '处理中…'));
  el.setAttribute('aria-busy', 'true');
}
function actEnd(el, ok) {
  if (!el) return;
  el.classList.remove('act-busy');
  el.removeAttribute('aria-busy');
  if (ok === false) { el.removeAttribute('data-act-label'); return; }
  el.classList.add('act-done');
  el.setAttribute('data-act-label', '✓ ' + t('已完成'));
  const tok = (el._actTok = (el._actTok || 0) + 1);
  setTimeout(() => {
    if (el._actTok !== tok) return;
    el.classList.remove('act-done');
    el.removeAttribute('data-act-label');
  }, 1200);
}

const busyOn = () => { S.busy++; if (S.busy === 1) document.body.classList.add('ah-busy'); };
const busyOff = () => { S.busy = Math.max(0, S.busy - 1); if (!S.busy) document.body.classList.remove('ah-busy'); };

let logTimer = null;
function setLogFollow(on) {
  S.logFollow = !!on;
  if (logTimer) { clearInterval(logTimer); logTimer = null; }
  if (on) {
    // 实时跟随只对主日志有意义：归档是静态快照。查看归档时打开跟随 = 回到当前日志。
    if (S.logArchive) { S.logArchive = ''; S.logArchiveErr = false; S.logArchiveBusy = false; }
    refreshLog();
    logTimer = setInterval(refreshLog, 3000);
  }
  paint();
}

/* ------------------------------------------------------------------ 启动 -- */
function trackKeyboardInset() {
  const vv = window.visualViewport;
  if (!vv) return;
  const apply = () => {
    const kb = Math.max(0, window.innerHeight - vv.height - vv.offsetTop);
    document.documentElement.style.setProperty('--kb-inset', Math.round(kb) + 'px');
  };
  vv.addEventListener('resize', apply);
  vv.addEventListener('scroll', apply);
  apply();
}

function boot() {
  mountIcons();
  watchSystemTheme();
  trackKeyboardInset();
  S.lang = store.get('lang', 'auto');
  S.theme = store.get('theme', 'auto');
  setLang(S.lang);
  applyTheme();
  paint();
  // 状态页要用 config.conf 里的围栏中心 / 半径 / 各阈值；不先读配置就会
  // 全部退化成默认值（距离按 (0,0) 算，能差出上万公里）
  // 展示模式必须**在第一次取数之前**确定，否则第一屏会闪一下真实数据。
  initDemo().then(() => Promise.all([refreshStatus(), loadCfg()]));
}

/** 读一次展示模式标志；读不到就当关闭（宁可真机可用，不能卡在假数据里） */
async function initDemo() {
  if (!inManager) return;
  try {
    const r = await A.apiRaw('demo', 'status');
    A.setDemo(String(r.out || '').trim() === '1');
    if (A.isDemo()) await loadDemoData();
  } catch { /* 保持关闭 */ }
}

/** 彩蛋：把模块目录 demo.conf 里的 DEMO_* 读进来覆盖内置演示数据 */
async function loadDemoData() {
  try {
    const r = await A.apiRaw('demo', 'data');
    const map = {};
    String(r.out || '').split('\n').forEach((line) => {
      const m = line.match(/^\s*(DEMO_[A-Z0-9_]+)=(.*)$/);
      if (m) map[m[1]] = m[2];
    });
    setDemoOverrides(map);
  } catch { setDemoOverrides({}); }
}

/** 展示模式的开关：这是唯一必须真的下发到设备的动作 */
async function toggleDemo(on) {
  // 注意：这里不能用 A.isDemo() 拦——展示模式开着时它一定为 true，
  // 那样开关会把自己锁死（实测点了只弹「展示模式：操作已跳过」）。
  if (!inManager) return snack('预览模式，不执行');
  await act(async () => {
    const r = await A.apiRaw('demo', on ? 'on' : 'off');
    const txt = String(r.out || '').trim();
    if (r.code !== 0 || !/OK/.test(txt)) { snack(A.lastLine(r.err) || A.lastLine(txt) || '切换失败'); return; }
    A.setDemo(!!on);
    if (on) await loadDemoData(); else setDemoOverrides({});
    S.st = null; S.dev = null; S.net = null; S.cfg = null; S.about = null;
    S.conn = ''; S.rules = ''; S.clientsData = ''; S.apText = ''; S.wifi = null;
    await refreshStatus(); await loadCfg();
    snack(on ? '展示模式已开启：模块功能已暂停，界面为演示数据' : '展示模式已关闭：模块已恢复');
  }, on ? '正在切换…' : '正在恢复…');
}

const themeMQ = (typeof window !== 'undefined' && window.matchMedia)
  ? window.matchMedia('(prefers-color-scheme: dark)') : null;

/** auto = 跟系统走；手动选了就固定 */
function applyTheme() {
  const el = document.documentElement;
  if (S.theme === 'light') { el.setAttribute('data-theme', 'light'); return; }
  if (S.theme === 'dark') { el.setAttribute('data-theme', 'dark'); return; }
  // auto：系统是深色就强制深色（管理器注入的 Monet 通常是浅色，会盖掉媒体查询）；
  // 系统是浅色就不设 data-theme，保留管理器给的动态取色
  if (themeMQ && themeMQ.matches) el.setAttribute('data-theme', 'dark');
  else el.removeAttribute('data-theme');
}

function setTheme(v) {
  S.theme = v;
  store.set('theme', v);
  applyTheme();
  paint();
}

function hardRepaint() {
  // 换语言必须整棵树重建：模板里的静态文案/属性在渲染后被 localizeDom 改写过，
  // 而 Lit 只更新有绑定的部分，静态节点不会自己变回去（切到中文后还留着英文）。
  // 换一个容器再 render，lit 的 part 缓存跟着换新，等于强制全量重绘。
  const old = document.getElementById('app');
  const fresh = document.createElement('div');
  fresh.id = 'app';
  old.replaceWith(fresh);
  paint();
}

function cycleLang() {
  // 手动切换只循环具体语言，不把 auto（系统语言）当成独立一档：
  // 旧顺序 auto→zh→en→ja→la 在系统是英文时会看到 English→中文→English 的重复。
  // auto 只作为首次跟随系统的初始值；点击后记下具体语言。es 是完整西语，la 是拉丁语覆盖层。
  const order = ['zh', 'ja', 'es', 'la', 'en'];
  const cur = curLang();                        // auto 先解析成实际系统语言
  const i = order.indexOf(cur);
  const next = order[(i + 1 + order.length) % order.length];
  S.lang = next;
  setLang(next);
  store.set('lang', next);
  hardRepaint();
}

function cycleTheme() {
  const order = ['auto', 'light', 'dark'];
  const next = order[(order.indexOf(S.theme) + 1) % order.length];
  setTheme(next);
  snack(t(next === 'auto' ? '自动' : next === 'light' ? '浅色' : '深色'));
}

// 系统在浅/深之间切换时，auto 模式要立刻跟上
function watchSystemTheme() {
  if (!themeMQ) return;
  const onSys = () => { if (S.theme === 'auto') { applyTheme(); paint(); } };
  if (themeMQ.addEventListener) themeMQ.addEventListener('change', onSys);
  else if (themeMQ.addListener) themeMQ.addListener(onSys);
}

/* ------------------------------------------------------------------ 数据 -- */
async function refreshStatus() {
  if (!inManager || A.isDemo()) {
    S.st = parseKV(demoStatus());
    S.avail = parseKV('relay=up\nsb=1234\nvpn=up\nifaces=wlan2 rndis0\nsplit=deepseek.com');
    const dn = Math.floor(Date.now() / 1000);
    S.stab = parseKV([
      'health=up', 'health_ts=' + dn, 'failopen=0', 'dns_probe=ok', 'dns_failover=0',
      'dns_engine=bundled-2.93-failover',
      'dns_engine_path=/data/adb/modules/auto_hotspot/bin/dnsmasq',
      'dns_upstream=198.19.255.254', 'dns_fallback=223.5.5.5#53',
      'dns_uptime=3600', 'dns_restarts_today=2', 'dns_restarts_1h=1',
      'dns_restarts_unexpected_1h=1', 'dns_restarts_switch_1h=0',
      'dns_last_restart_ts=' + (dn - 180),
      'dns_last_restart_reason=dns_stopped_watch:state=T pid=22886',
      'dns_force_fb_left=0', 'dns_tether=stopped', 'dns_alert=0', 'dns_alert_reason=',
      'dns_strict_order=1', 'dns_user_mode=empty',
      'dns_cache_queries=128', 'dns_cache_queries_a=96',
      'dns_cache_cached=37', 'dns_cache_forwarded=71',
      'dns_cache_hit_pct=34', 'dns_cache_size=1000',
      'dns_cache_ttl=0', 'dns_cache_min_ttl=0',
    ].join('\n'));
    S.events = [
      `${dn - 180}|dns_stopped_watch|state=T pid=22886`,
      `${dn - 178}|dns_proxy_start|pid=23500 engine=bundled-2.93-failover`,
      `${dn - 120}|stability_start|`,
      `${dn}|vpn_up|`,
    ].join('\n');
    paint();
    return;
  }
  const [r, a, s, e] = await Promise.all([
    A.api('status'), A.api('avail'), A.api('stability'), A.api('events'),
  ]);
  S.st = parseKV(r);
  S.avail = parseKV(a);
  S.stab = parseKV(s);
  S.events = String(e || '');
  paint();
}

// withNet=false：只要设备/备份数据（配置页的备份卡用），不拉流量
async function refreshDev(withNet = true) {
  if (!inManager || A.isDemo()) {
    S.dev = parseDev(demoDev());
    if (withNet) S.net = demoNet();
    paint(); return;
  }
  const [dev, net] = await Promise.all([A.api('dev'), withNet ? A.api('net') : Promise.resolve('')]);
  S.dev = parseDev(dev);
  if (withNet) S.net = parseNet(net);
  paint();
}

async function loadCfg() {
  if (!inManager || A.isDemo()) { S.cfg = parseConfigText(demoConf()); paint(); return; }
  S.cfg = parseConfigText(await A.api('config'));
  paint();
}

let logReq = 0;
let logArchivesReq = 0;
const LOG_ERROR_RE = /✗|ERROR|FAIL|ERR/;

function stopLogFollow() {
  S.logFollow = false;
  if (logTimer) { clearInterval(logTimer); logTimer = null; }
}

/* 拉归档列表（api logarchives → KV count=N + archive=name|size|mtime）。 */
async function loadLogArchives() {
  if (!inManager || A.isDemo()) {
    S.logArchives = demoLogArchives();
    S.logArchivesErr = false;
    paint();
    return;
  }
  const tok = ++logArchivesReq;
  try {
    const r = await A.apiRaw('logarchives');
    if (tok !== logArchivesReq) return;
    if (r.code !== 0) throw new Error(A.lastLine(r.err || r.out) || ('exit ' + r.code));
    S.logArchives = parseLogArchives(r.out);
    S.logArchivesErr = false;
  } catch {
    if (tok !== logArchivesReq) return;
    S.logArchives = [];
    S.logArchivesErr = true;
  }
  paint();
}

/* 实时主日志。查看归档时 refreshLog 只重读当前归档，绝不把归档内容覆盖成主日志。 */
async function refreshLog() {
  if (S.logArchive) return refreshArchive();
  if (!inManager || A.isDemo()) { S.logText = demoLog(); paint(); return; }
  const tok = ++logReq;
  const out = await A.api('log', S.logErr ? 'err' : '160');
  if (tok !== logReq || S.logArchive) return;
  S.logText = out;
  paint();
}

async function refreshArchive() {
  const name = S.logArchive;
  if (!name) return;
  if (!inManager || A.isDemo()) {
    S.logText = demoLogArchive(name);
    S.logArchiveErr = false;
    S.logArchiveBusy = false;
    paint();
    return;
  }
  const tok = ++logReq;
  S.logArchiveBusy = true;
  paint();
  let ok = true;
  try {
    const r = await A.apiRaw('logarchive', name, LOG_ARCHIVE_LINES);
    if (tok !== logReq || S.logArchive !== name) return;
    if (r.code !== 0) ok = false;
    else { S.logText = r.out || ''; S.logArchiveErr = false; }
  } catch {
    ok = false;
  }
  if (tok !== logReq || S.logArchive !== name) return;
  S.logArchiveBusy = false;
  if (!ok) {
    S.logText = '';
    S.logArchiveErr = true;
    snack('读取归档失败');
    loadLogArchives();   // 归档可能已被轮转清掉，同步刷新列表
  }
  paint();
}

/* 选择归档：停掉实时跟随（归档是静态快照），载入最后 LOG_ARCHIVE_LINES 行。 */
async function selectLogArchive(name) {
  stopLogFollow();
  S.logArchive = name;
  S.logErr = false;
  S.logArchiveErr = false;
  S.logArchiveBusy = true;
  S.logText = '';
  paint();
  await refreshArchive();
}

function selectLogLive() {
  S.logArchive = '';
  S.logArchiveErr = false;
  S.logArchiveBusy = false;
  S.logErr = false;
  paint();
  refreshLog();
}

async function switchTab(id) {
  S.tab = id;
  if (id !== 'about' && logTimer) { clearInterval(logTimer); logTimer = null; S.logFollow = false; }
  paint();
  if (id === 'status' && !S.st) refreshStatus();
  if (id === 'dev' && (!S.dev || !S.net)) refreshDev();
  // 进入配置页就重读：其它页动作 / CLI 可能绕过配置页改过 config.conf；
  // 未保存的 S.edits 仍优先显示（editedVal），不会丢。
  if (id === 'cfg') loadCfg();
  if (id === 'cfg' && !S.dev) refreshDev(false);   // 备份列表的数据在 dev 里，不用拉流量
  if (id === 'conn') refreshConn();
  if (id === 'about') {
    if (!S.about) refreshAbout();                  // 版本 / 作者 / 仓库
    if (!S.dev || !S.net) refreshDev(true);        // 耗电统计 + 按域名统计
    if (!S.logText) refreshLog();
    loadLogArchives();                             // 日志归档列表（日志页的归档浏览器）
  }
}

/* ------------------------------------------------------------------ 动作 -- */
async function act(fn, text) {
  if (!inManager || A.isDemo()) return snack(A.isDemo() ? '展示模式，不执行' : '预览模式，不执行');
  const el = actAnchor();
  busyOn(text);
  actBegin(el, text);
  let ok = true;
  try { await fn(); } catch (e) { ok = false; snack(String(e && e.message || e)); }
  finally { busyOff(); actEnd(el, ok); }
  return ok;
}

async function doForce(on) {
  if (!on) {
    await act(async () => { await A.apiRaw('forceap', 'off'); await refreshStatus(); }, '退出强制…');
    return;
  }
  let durationSec = 0;
  if (String(editedVal('FORCE_DURATION_PICKER', '0')).trim() === '1') {
    const choice = await forceDurationDlg();
    if (!choice) return;
    durationSec = choice.durationSec || 0;
    if (choice.noAsk) {
      const ok = await persistForcePickerOff();
      if (!ok) return;
    }
  }
  await act(async () => {
    const args = durationSec > 0 ? ['on', String(durationSec)] : ['on'];
    await A.apiRaw('forceap', ...args);
    await refreshStatus();
  }, '开启强制…');
}

/** 弹窗里勾选“不再询问”后，把 FORCE_DURATION_PICKER 永久写回 0（保留其它未保存草稿在内存）。 */
async function persistForcePickerOff() {
  if (!S.cfg) return false;
  const rec = S.cfg.map.FORCE_DURATION_PICKER;
  const lines = S.cfg.lines.slice();
  const raw = 'FORCE_DURATION_PICKER=0';
  if (rec) lines[rec.idx] = raw; else lines.push(raw);
  delete S.edits.FORCE_DURATION_PICKER;
  if (!inManager || A.isDemo()) {
    S.cfg = parseConfigText(lines.join('\n'));
    return true;
  }
  const r = await A.saveConfigText(lines.join('\n'));
  if (!r || !r.ok) { snack('保存设置失败' + (r && r.msg ? '：' + r.msg : '')); return false; }
  await loadCfg();
  return true;
}

async function forceDurationDlg() {
  return new Promise((resolve) => {
    const dlg = document.createElement('md-dialog');
    dlg.innerHTML = `
      <div slot="headline">${rawEsc(t('开启强制模式'))}</div>
      <div slot="content" class="dlg-body force-dlg">
        <p class="small muted" style="margin:0 0 6px">${rawEsc(t('选择自动关闭时间'))}</p>
        <div class="force-options" role="radiogroup">
          <label class="force-option"><md-radio name="force-duration" value="manual"></md-radio><span>${rawEsc(t('直到手动关闭'))}</span></label>
          <label class="force-option"><md-radio name="force-duration" value="1h"></md-radio><span>${rawEsc(t('1 小时后自动关闭'))}</span></label>
          <label class="force-option"><md-radio name="force-duration" value="3h"></md-radio><span>${rawEsc(t('3 小时后自动关闭'))}</span></label>
          <label class="force-option"><md-radio name="force-duration" value="custom"></md-radio><span>${rawEsc(t('自定义小时数'))}</span>
            <md-outlined-text-field id="force-hours" type="number" min="0.1" step="0.5" label="h"></md-outlined-text-field></label>
        </div>
        <div id="force-err" class="small" style="color:var(--md-sys-color-error);min-height:18px"></div>
        <label class="force-option force-noask"><md-checkbox id="force-noask"></md-checkbox><span>${rawEsc(t('以后不再询问（始终直到手动关闭）'))}</span></label>
      </div>
      <form slot="actions" method="dialog" class="dlg-actions">
        <md-text-button type="button" id="force-cancel">${rawEsc(t('取消'))}</md-text-button>
        <md-filled-button type="button" id="force-ok">${rawEsc(t('开启强制模式'))}</md-filled-button>
      </form>`;
    document.body.appendChild(dlg);
    const radios = [...dlg.querySelectorAll('md-radio')];
    const field = dlg.querySelector('#force-hours');
    const err = dlg.querySelector('#force-err');
    let done = false;
    const finish = (rv) => {
      if (done) return;
      done = true;
      dlg.remove();
      if (rv && rv !== 'cancel') {
        try { resolve(JSON.parse(rv)); return; } catch { /* fall through */ }
      }
      resolve(null);
    };
    // md-dialog.close() normally emits `closed`; a few minimal WebViews (and happy-dom)
    // skip that event, so schedule an idempotent fallback. ESC/backdrop still use `closed`.
    const closeNow = (rv) => { dlg.close(rv); setTimeout(() => finish(rv), 0); };
    const select = (val) => radios.forEach((r) => { r.checked = r.value === val; });
    select('manual');
    radios.forEach((r) => r.addEventListener('change', () => select(r.value)));
    field.addEventListener('focus', () => select('custom'));
    field.addEventListener('input', () => { if (String(field.value || '').trim()) select('custom'); err.textContent = ''; });
    dlg.querySelector('#force-cancel').addEventListener('click', () => closeNow('cancel'));
    dlg.querySelector('#force-ok').addEventListener('click', () => {
      const sel = radios.find((r) => r.checked);
      const v = sel ? sel.value : 'manual';
      let durationSec = 0;
      if (v === '1h') durationSec = 3600;
      else if (v === '3h') durationSec = 10800;
      else if (v === 'custom') {
        const raw = String(field.value || '').trim();
        const n = Number(raw);
        if (!raw || !isFinite(n) || n <= 0 || n > 8760) {
          err.textContent = t('请输入大于 0 的小时数（最多 8760）');
          return;
        }
        durationSec = Math.max(1, Math.round(n * 3600));
      }
      closeNow(JSON.stringify({ durationSec, noAsk: !!dlg.querySelector('#force-noask').checked }));
    });
    dlg.addEventListener('closed', () => finish(dlg.returnValue || ''));
    dlg.show();
  });
}
async function doRestart() {
  await act(async () => { await A.apiRaw('restart'); await refreshStatus(); }, '重启守护…');
}
async function doVpn(cmd) {
  await act(async () => {
    const r = await A.apiRaw('vpn', cmd);
    S.vpnDetail = (r.out || r.err || '').trim();
    await refreshStatus();
  }, '正在执行…');
}
async function doLoc() {
  await act(async () => {
    const r = await A.api('loc');
    const fix = parseFix(r);
    snack(fix ? tf('已定位') : tf('定位失败'));
    await refreshStatus();
  }, '定位中…');
}
async function doClients() {
  await act(async () => {
    const r = await A.api('clients');
    S.clientsData = r;
    S.clientsOpen = true;
    // 每次打开客户端面板默认折叠详情，点击客户端才展开
    S.clientSel = null;
    S.clientVipInput = '';
    paint();
  }, '读取客户端…');
}

// 同一颗按钮要能开也能收；之前只 set true，所以显示「收起」时点了没反应
function toggleClients() {
  if (S.clientsOpen) { S.clientsOpen = false; paint(); return; }
  doClients();
}
async function doReadAp() {
  if (!inManager || A.isDemo()) { S.apText = demoAp(); paint(); return; }
  await act(async () => { S.apText = await A.api('ap'); paint(); }, '读取中…');
}

function toggleAp() {
  if (S.apText) { S.apText = ''; paint(); return; }
  doReadAp();
}

/* ------------------------------------------------------------- 强制 / 配置 -- */
async function saveCfg(restart) {
  if (!inManager || A.isDemo()) return snack(A.isDemo() ? '展示模式，不执行' : '预览模式，不执行');
  const badList = badEdits();
  if (badList.length) return snack(`有 ${badList.length} 项格式不对：${t(badList[0].label)}`);
  const keepaliveOn = String(editedVal('PROXY_KEEPALIVE', '0')).trim() === '1';
  const staleRestartOn = String(editedVal('PROXY_RESTART_ON_STALE', '0')).trim() === '1';
  if (keepaliveOn || staleRestartOn) {
    const pkg = String(editedVal('PROXY_PKG', '')).trim();
    if (!pkg) return snack(staleRestartOn ? '假死重启代理前必须填写代理应用包名' : '开启代理保活前必须填写代理应用包名');
    if (!/^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/.test(pkg)) return snack('代理应用包名格式不对');
  }
  // 跨字段校验：空值单独看是合法的，但组合起来会让核心功能永远不工作。
  const radiusRaw = String(editedVal('GEO_RADIUS_M', '0')).trim();
  const radius = radiusRaw === '' ? 0 : Number(radiusRaw);
  const clat = String(editedVal('GEO_CENTER_LAT', '')).trim();
  const clon = String(editedVal('GEO_CENTER_LON', '')).trim();
  if (Number.isFinite(radius) && radius > 0 && (!clat || !clon || !Number.isFinite(Number(clat)) || !Number.isFinite(Number(clon)))) {
    return snack('开启围栏前必须填写有效的圆心经纬度');
  }
  const ssid = String(editedVal('HOTSPOT_SSID', '')).trim();
  if (!ssid) return snack('热点名称不能为空');
  const sec = String(editedVal('HOTSPOT_SECURITY', 'wpa2')).trim();
  const pwd = String(editedVal('HOTSPOT_PASSWORD', '')).trim();
  if (sec !== 'open' && sec !== 'owe' && sec !== 'owe_transition' && !pwd) {
    return snack('当前加密方式必须填写热点密码');
  }
  const fb = String(editedVal('VPN_SHARE_DNS_FALLBACK', '')).trim();
  if (fb && !/^(\d{1,3}\.){3}\d{1,3}$/.test(fb)) return snack('DNS 兜底地址格式不对');
  const dhcpOn = String(editedVal('DHCP_DNS', '1')).trim() === '1';
  const dhcpAddr = String(editedVal('DHCP_DNS_ADDR', '192.168.1.1')).trim();
  if (dhcpOn && !/^(\d{1,3}\.){3}\d{1,3}$/.test(dhcpAddr)) return snack('下发的 DNS 地址格式不对');
  const vipOn = String(editedVal('VIP_FORWARD', '0')).trim() === '1';
  const vipAddr = String(editedVal('VIP_ADDR', '192.168.1.2')).trim();
  const vipMac = String(editedVal('VIP_PC_MAC', '')).trim();
  const vipMap = String(editedVal('VIP_MAP', '')).trim();
  const isIp = (s) => /^(\d{1,3}\.){3}\d{1,3}$/.test(s);
  const isMac = (s) => /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/i.test(s);
  if (vipOn) {
    if (!isIp(vipAddr) || vipAddr === '192.168.1.1') return snack('VIP 地址格式不对或占用了 .1');
    if (!vipMac && !vipMap) return snack('至少填一个电脑 MAC 或 MAC→VIP 映射');
    if (vipMac && !vipMac.split(/[,;\s]+/).filter(Boolean).every(isMac)) return snack('电脑 MAC 格式不对');
    if (vipMap) {
      for (const ent of vipMap.split(/[,;]/)) {
        const t = ent.trim(); if (!t) continue;
        const [m, v] = t.split('=').map(x => x && x.trim());
        if (!isMac(m || '') || !isIp(v || '') || v === '192.168.1.1') return snack('MAC→VIP 映射格式不对');
      }
    }
  }
  const forceRangeRaw = String(editedVal('FORCE_SCHEDULE_RANGES', '')).trim();
  const forceRangeErr = forceRangesError(forceRangeRaw);
  if (forceRangeErr) return snack(forceRangeErr);
  if (String(editedVal('FORCE_SCHEDULE_ENABLE', '0')).trim() === '1' && !forceRangeRaw) {
    return snack('开启按时段自动运行时至少填写一个时段');
  }
  const text = buildConfig();
  const bEl = actAnchor();
  busyOn('写入配置…');
  actBegin(bEl, '写入配置…');
  let r;
  try {
    r = await A.saveConfigText(text);
  } catch (e) {
    busyOff(); actEnd(bEl, false); throw e;
  }
  busyOff();
  if (!r.ok) { actEnd(bEl, false); return snack('保存失败：' + r.msg); }
  actEnd(bEl, true);
  S.edits = {};
  await loadCfg();
  const bk = r.backup ? '（备份 ' + r.backup.replace(/^.*\//, '') + '）' : '';
  snack('已保存' + bk + (restart ? '' : '，重启守护后生效'), restart ? null : { label: '立即重启', run: doRestart });
  if (restart) doRestart();
}

/**
 * 校验单个字段，返回空串（通过）或中文错误原因。渲染时统一过 t()：
 *   - 空值 = 不写这个键，交给 daemon 默认值，不算格式错误（见 1.22 的回归）；
 *   - int/num 除类型外，再按 RANGES（TSV rule 的镜像）做闭区间范围校验（含负数/小数）；
 *     越界返回「范围 min–max」，不再笼统显示「取值非法」；
 *   - 只有改动过的字段会被 badEdits 用于拦保存（没碰过的旧值不拦）。
 */
function itemError(it) {
  const raw = editedVal(it.k, it.def === undefined ? '' : it.def);
  const v = String(raw == null ? '' : raw).trim();
  if (it.k === 'FORCE_SCHEDULE_RANGES') {
    if (String(editedVal('FORCE_SCHEDULE_ENABLE', '0')).trim() === '1' && v === '') return '开启按时段自动运行时至少填写一个时段';
    const fe = forceRangesError(v);
    if (fe) return fe;
  }
  // 留空 = 这个键不写，交给 daemon 的默认值 —— 不算格式错误。
  // config.conf 里少几个键是常态（有些项是后来版本才加的），1.22 时期这里
  // 把空值判成非法，结果 anyInvalid() 永远为真，保存栏三个按钮全部禁用，
  // 连“放弃”都点不动。
  if (v === '') return '';
  if (it.type === 'int' && !/^-?\d+$/.test(v)) return '需要整数';
  if (it.type === 'num' && !/^-?\d+(\.\d+)?$/.test(v)) return '需要数字';
  if (it.type === 'int' || it.type === 'num') {
    const re = rangeError(v, RANGES[it.k] || null);
    if (re) return re.kind === 'range' ? `范围 ${re.min}–${re.max}` : (it.type === 'int' ? '需要整数' : '需要数字');
    return '';
  }
  if (it.type === 'enum') return it.options.indexOf(v) >= 0 ? '' : '取值非法';
  if (it.type === 'bool') return v === '0' || v === '1' ? '' : '取值非法';
  if (it.type === 'uid') return v === '0' || v === 'companion' || /^\d+$/.test(v) ? '' : '需要整数';
  if (it.type === 'pkg') return /^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/.test(v) ? '' : '取值非法';
  return v.indexOf('\n') < 0 ? '' : '取值非法';
}
function itemValid(it) { return itemError(it) === ''; }
const ALL_ITEMS = SCHEMA.flatMap((g) => g.items);
/** 只有「改动过的」字段才可能拦住保存；没碰过的键不参与校验 */
const badEdits = () => ALL_ITEMS.filter((it) => it.k in S.edits && !itemValid(it));
const anyInvalid = () => badEdits().length > 0;

function buildConfig() {
  const lines = S.cfg.lines.slice();
  Object.keys(S.edits).forEach((k) => {
    const rec = S.cfg.map[k];
    const raw = k + '=' + fmtValue(S.edits[k], rec ? rec.raw : '');
    if (rec) lines[rec.idx] = raw; else lines.push(raw);
  });
  return lines.join('\n');
}

/* ------------------------------------------------------------ 设备页动作 -- */
/* 这些 devact 动作会绕过配置页直接改写 config.conf：
 *   whitelist/portal/max → tools/clients.sh set_cfg（CLIENT_WHITELIST / CLIENT_PORTAL / MAX_CLIENTS）
 *   netmon             → api.sh do_devact 直接改 NETMON
 *   restore            → tools/backup.sh restore 用备份覆盖 config.conf
 * 执行完必须重读 S.cfg，否则配置页拿着旧底稿，下一次保存会把刚改的值覆盖回去。
 * 其余 devact 只写名单/暂停/规则/统计/备份包，不碰 config.conf。
 * vpn on|off|detect 只写临时标记；vpnshare.sh 只有 CLI 的 `usb on|off` 会写 VPN_SHARE_USB（WebUI 未暴露）。 */
const CFG_WRITE_DEVACTS = new Set(['whitelist', 'portal', 'max', 'netmon', 'restore']);
const devAct = (action, ...args) => act(async () => {
  await A.devact(action, ...args);
  await refreshDev();
  if (CFG_WRITE_DEVACTS.has(action)) await loadCfg();
}, '处理中…');

async function pfAdd() {
  const { lport, dip, dport } = S.pf;
  if (!/^\d+$/.test(lport) || !/^\d+$/.test(dport) || !dip) return snack('端口和目标 IP 要填对');
  await act(async () => {
    await A.devact('pfadd', S.pfProto, lport, dip, dport);
    S.pf = { lport: '', dip: '', dport: '' };
    await refreshDev();
  }, '添加中…');
}

async function restoreBk(f) {
  const ok = await confirmDlg('恢复备份', `会用 ${f.replace(/^ah_backup_/, '')} 覆盖当前配置与名单，确定吗？`);
  if (!ok) return;
  await act(async () => {
    await A.devact('restore', f);
    S.edits = {};            // 备份覆盖了当前配置，旧草稿没有意义了
    await refreshDev();
    await loadCfg();         // 恢复的 config.conf 可能和 S.cfg 完全不同
  }, '恢复中…');
}

/* ---------------------------------------------------------------- 提示 -- */
let snackState = null;
function snack(msg, action) {
  snackState = { msg: tf(msg), action };
  paint();
  clearTimeout(snack._t);
  snack._t = setTimeout(() => { snackState = null; paint(); }, action ? 6000 : 3200);
}

function confirmDlg(title, body) {
  return new Promise((resolve) => {
    const dlg = document.createElement('md-dialog');
    dlg.innerHTML = `
      <div slot="headline">${rawEsc(t(title))}</div>
      <div slot="content" class="dlg-body">${rawEsc(tf(body))}</div>
      <form slot="actions" method="dialog" class="dlg-actions">
        <md-text-button type="submit" value="cancel" @click=${() => dlg.close('cancel')}>${rawEsc(t('取消'))}</md-text-button>
        <md-text-button type="submit" value="ok" @click=${() => dlg.close('ok')}>${rawEsc(t('确定'))}</md-text-button>
      </form>`;
    document.body.appendChild(dlg);
    dlg.addEventListener('closed', () => { const v = dlg.returnValue === 'ok'; dlg.remove(); resolve(v); });
    dlg.show();
  });
}

/* ================================================================ 视图：状态 -- */
function statusView() {
  const st = S.st;
  if (!st) return loading();

  const force = st.force === '1', apUp = st.ap_up === '1', alive = st.alive === '1';
  const funtil = num(st.force_until, 0);
  const fleft = force && funtil > 0 ? Math.max(0, funtil - Math.floor(Date.now() / 1000)) : 0;
  const lvl = num(st.batt_level, NaN);
  const minB = num(cfgVal('MIN_BATTERY_LEVEL', '50'), 50);
  const radius = num(cfgVal('GEO_RADIUS_M', '200'), 200);
  const fix = parseFix(st.lastfix);
  const dist = fix ? haversine(fix.lat, fix.lon,
    num(cfgVal('GEO_CENTER_LAT', '0'), 0), num(cfgVal('GEO_CENTER_LON', '0'), 0)) : null;
  const v = vpnSummary(st);
  const beaconOn = st.beacon_enable === '1';

  // 位置条件是「围栏 OR 信标」（daemon check_location）：一项满足即通过，另一项没满足
  // 只是中性信息，不该标红；红只留给真正卡住条件的那一项。围栏未启用（radius<=0）时
  // daemon 压根不看信标 → 信标也不标红。
  const geoVerdict = verdictOf(st.last_geo);
  const geoOk = geoVerdict === 'ok';
  const beaconIn = st.beacon_state === 'in';
  const locOr = radius > 0 && beaconOn;
  const locOk = geoOk || (locOr && beaconIn);
  const geoChip = geoOk ? 'ok' : (locOk ? 'info' : geoVerdict);
  const beaconChip = beaconIn ? 'ok' : (geoOk || !locOr || st.beacon_state === 'never' ? 'info' : 'bad');

  // 条件收成一行 chip：值都很短，正好吃掉横向空间
  const cond = (verdict, text) => {
    const cls = verdict === 'ok' ? 'ok' : verdict === 'bad' ? 'bad' : 'info';
    const ico = verdict === 'ok' ? 'check' : verdict === 'bad' ? 'close' : 'info';
    return html`<span class="cond-chip ${cls}">${ic(ico, 14)}${text}</span>`;
  };

  return html`
    ${!inManager ? html`<div class="note warn">${ic('warn', 20)}<div>${t('预览模式：数据是示例，操作不会执行。')}</div></div>` : nothing}

    <div class="card hero">
      <div class="row" style="align-items:flex-start">
        <div style="flex:1;min-width:0">
          <div class="cap">${force ? t('强制模式') : t('自动判定')}</div>
          <div class="big">${force ? t('忽略条件') : t(apUp ? '热点已开' : '待命中')}</div>
          <div class="cap">${force ? t('守护只负责保持热点') : (beaconOn ? t('充电 + 电量 + 温度 + 围栏或信标 全满足才开') : t('充电 + 电量 + 温度 + 围栏 全满足才开'))}</div>
        </div>
        <div style="display:flex;flex-direction:column;align-items:flex-end;gap:8px">
          ${badge(alive ? 'ok' : 'bad', alive ? t('运行中') : t('未运行'))}
          <md-switch ?selected=${force} @change=${(e) => doForce(e.target.selected)}></md-switch>
        </div>
      </div>
      ${fleft > 0
        ? html`<div class="force-countdown">${ic('timer', 18)}<span>${t('自动关闭倒计时')}</span><span class="mono">${fmtCountdown(fleft)}</span></div>`
        : nothing}
      <div class="hero-grid">
        <div class="hero-cell"><div class="k">${ic('battery', 14)}${t('电量')}</div><div class="v">${isFinite(lvl) ? lvl + '%' : '—'}</div></div>
        <div class="hero-cell"><div class="k">${ic('devices', 14)}${t('客户端')}</div><div class="v">${t(`${num(st.clients, 0)} 台`)}</div></div>
        <div class="hero-cell"><div class="k">${ic('shield', 14)}${t('隧道')}</div><div class="v">${v.text || '—'}</div></div>
      </div>
      <div class="row" style="flex-wrap:wrap">
        ${force
          ? html`<md-filled-button @click=${() => doForce(false)}>${ic('power', 18, 'icon')}${t('退出强制模式')}</md-filled-button>`
          : html`<md-filled-button @click=${() => doForce(true)}>${ic('power', 18, 'icon')}${t('强制开热点')}</md-filled-button>`}
        <md-outlined-button @click=${doRestart}>${ic('refresh', 18, 'icon')}${t('重启守护')}</md-outlined-button>
      </div>
    </div>


    <div class="card">
      <div class="card-head"><h2>${ic('tethering', 20)}网络与热点</h2>${badge(apUp ? 'ok' : '', apUp ? 'UP' : 'DOWN')}</div>
      <div class="cond-chips">
        ${cond(verdictOf(st.last_charge), isFinite(lvl) ? (minB > 0 ? `${lvl}% > ${minB}%` : `${lvl}%`) : '—')}
        ${cond(verdictOf(st.last_temp), (st.batt_temp || '?') + '℃')}
        ${cond(geoChip, radius > 0 ? (dist === null ? '—' : t(`${Math.round(dist)} / ${radius} m`)) : t('不限制'))}
        ${beaconOn ? cond(beaconChip, t('信标') + (beaconIn ? ' ' + (st.beacon_rssi || '?') + ' dBm' : ' · ' + t('未发现'))) : nothing}
      </div>
      ${kvRow('AP 接口', apUp ? (st.ap || '—') : '—')}
      ${kvRow('手机地址', html`${(String(st.alias_ip || '').trim().split(/\s+/).filter(Boolean).join(' · ')) || '—'}${cfgVal('PHONE_ALIAS_IP') ? html` <span class="small muted">· ${cfgVal('PHONE_ALIAS_IP')}/${cfgVal('PHONE_ALIAS_PREFIX', '24')}</span>` : nothing}`)}
      ${kvRow(t('守护进程'), html`${badge(alive ? 'ok' : 'bad', alive ? t('运行中') : t('未运行'))} <span class="small muted">${st.owned === '1' ? t('模块开启') : (apUp ? t('手动开启') : '—')} · PID ${alive ? st.pid : '—'} · ${st.poll || cfgVal('POLL_INTERVAL', '30')}s</span>`)}
      ${beaconOn ? kvRow(t('信标'), html`${badge(beaconChip === 'ok' ? 'ok' : beaconChip === 'bad' ? 'bad' : '', beaconIn ? t('在范围内') : t('未发现'))} <span class="small muted">${st.beacon_seen || '—'} · ${st.beacon_rssi || '—'} dBm${st.beacon_age !== '' && st.beacon_age !== undefined ? ' · ' + fmtAge(num(st.beacon_age, 0)) : ''}</span>`) : nothing}
      <div class="row" style="flex-wrap:wrap">
        <md-filled-tonal-button @click=${toggleClients}>${ic('list', 18, 'icon')}${S.clientsOpen ? t('收起客户端') : t('查看客户端')}</md-filled-tonal-button>
        <md-text-button @click=${() => switchTab('about')}>${ic('terminal', 18, 'icon')}日志</md-text-button>
      </div>
      ${S.clientsOpen && S.clientsData ? clientsBlock(S.clientsData) : nothing}
    </div>

    ${ctrlCards()}
    ${availCard()}
    ${stabilityCard()}`;
}

function clientsModel(raw) {
  const text = String(raw || '');
  const ifc = /(^|\n)ifc=([^\n]*)/.exec(text)?.[2] || '';
  const stas = [], neigh = {}, lease = {}, vipMap = {};
  let vipAddr = '192.168.1.2', pcMac = '', vipForward = '0';
  text.split('\n').forEach((l) => {
    if (l.startsWith('sta=')) {
      const p = l.slice(4).split('|');
      stas.push({ mac: (p[0] || '').toLowerCase(), signal: p[1] || '?', inactive: p[2] || '?',
        rxBytes: p[3] || '0', txBytes: p[4] || '0', rxPkts: p[5] || '0', txPkts: p[6] || '0',
        retries: p[7] || '0', failed: p[8] || '0', sigAvg: p[9] || '?', txRate: p[10] || '?',
        rxRate: p[11] || '?', connected: p[12] || '?', authorized: p[13] || '?', expected: p[14] || '?' });
    } else if (l.startsWith('neigh=')) {
      const p = l.slice(6).split('|');
      if (p[0] && p[0].indexOf(':') < 0 && p[1] && p[1] !== '-') neigh[p[1].toLowerCase()] = p[0];
    } else if (l.startsWith('lease=')) {
      const p = l.slice(6).split('|');
      if (p[0] && p[1]) lease[p[1].toLowerCase()] = p[0];
    } else if (l.startsWith('vip_addr=')) vipAddr = l.slice(9).trim() || vipAddr;
    else if (l.startsWith('vip_pc_mac=')) pcMac = l.slice(11).trim().toLowerCase();
    else if (l.startsWith('vip_forward=')) vipForward = l.slice(12).trim();
    else if (l.startsWith('vipmap=')) l.slice(7).split(',').forEach((e) => {
      const [m, v] = e.trim().split('='); if (m && v) vipMap[m.toLowerCase()] = v.trim();
    });
  });
  stas.forEach((s) => { s.ip = neigh[s.mac] || lease[s.mac] || ''; s.vip = vipMap[s.mac] || ''; });
  return { ifc, stas, neigh, lease, vipMap, vipAddr, pcMac, vipForward };
}

function pcMacSet(s) {
  return String(s || '').toLowerCase().split(/[,;\s]+/).filter(Boolean);
}

function clientVipFor(m) {
  const sel = m.stas.find((s) => s.mac === S.clientSel);
  if (!sel) return '';
  return sel.vip || (pcMacSet(m.pcMac).includes(sel.mac) ? m.vipAddr : '');
}

function selectClient(m, mac) {
  // 再点同一个客户端 = 收起详情
  if (S.clientSel === mac) {
    S.clientSel = null;
    S.clientVipInput = '';
    paint();
    return;
  }
  S.clientSel = mac;
  S.clientVipInput = (m.stas.find((s) => s.mac === mac)?.vip) || (pcMacSet(m.pcMac).includes(mac) ? m.vipAddr : '');
  paint();
  // 详情卡片在列表下方；点击后滚过去，避免“点了没反应”的观感
  setTimeout(() => {
    const d = document.querySelector('.client-detail');
    if (d) d.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
  }, 0);
}

async function saveClientVip(m, mac, remove) {
  const vip = remove ? '' : String(S.clientVipInput || '').trim();
  const isIp = (s) => /^(\d{1,3}\.){3}\d{1,3}$/.test(s);
  if (!remove && (!isIp(vip) || vip === '192.168.1.1')) return snack('VIP 地址格式不对或占用了 .1');
  await act(async () => {
    const args = remove ? ['vipmap', 'map', 'del', mac] : ['vipmap', 'map', 'set', mac, vip];
    const r = await A.apiRaw(...args);
    if (!/^OK/m.test(String(r.out || ''))) { snack(String(r.out || r.err || '保存失败').trim().slice(0, 80)); return; }
    if (remove) S.clientVipInput = '';
    S.clientsData = (A.isDemo() || !inManager) ? demoClients() : await A.api('clients');
    S.cfg = parseConfigText(await A.api('config'));
    await refreshStatus();
    paint();
  }, remove ? '移除中…' : '保存中…');
}

const mdRow = (k, v) => html`
  <md-list-item>
    <div slot="headline">${k}</div>
    <div slot="trailing-supporting-text" class="mono">${v}</div>
  </md-list-item>`;

function clientsDetail(m, sel) {
  if (!sel) return nothing;
  const vip = clientVipFor(m);
  return html`
    <md-outlined-card class="client-detail">
      <div class="card-head"><h2>${ic('devices', 20)}${t('客户端详情')}</h2>${badge('ok', t('在线'))}</div>
      ${sect(t('基本信息'))}
      <md-list class="detail-list">
        ${mdRow(t('MAC'), html`<span class="mono">${sel.mac}</span>`)}
        ${mdRow(t('IP 地址'), html`<span class="mono">${sel.ip || t('未分配')}</span>`)}
        ${mdRow(t('信号'), html`<span class="mono">${sel.signal} dBm · ${t('空闲')} ${sel.inactive}</span>`)}
      </md-list>
      ${sect(t('详细信息'))}
      <md-list class="detail-list">
        ${mdRow(t('网络接口'), html`<span class="mono">${m.ifc}</span>`)}
        ${mdRow(t('连接时间'), html`<span class="mono">${sel.connected === '?' ? '—' : fmtDur(sel.connected)}</span>`)}
        ${mdRow(t('授权'), html`<span class="mono">${sel.authorized || '?'}</span>`)}
        ${mdRow(t('发送/接收速率'), html`<span class="mono">${sel.txRate} / ${sel.rxRate}</span>`)}
        ${mdRow(t('固定访问入口'), html`<span class="mono">${vip || t('未设置')}</span>`)}
      </md-list>
      ${sect(t('统计信息'))}
      <md-list class="detail-list">
        ${mdRow(t('接收'), html`<span class="mono">${fmtSize(sel.rxBytes)} · ${sel.rxPkts} ${t('包')}</span>`)}
        ${mdRow(t('发送'), html`<span class="mono">${fmtSize(sel.txBytes)} · ${sel.txPkts} ${t('包')}</span>`)}
        ${mdRow(t('重试/失败'), html`<span class="mono">${sel.retries} / ${sel.failed}</span>`)}
        ${mdRow(t('信号均值'), html`<span class="mono">${sel.sigAvg}</span>`)}
        ${mdRow(t('期望吞吐'), html`<span class="mono">${sel.expected}</span>`)}
      </md-list>
      ${sect(t('为该客户端固定访问入口'))}
      <div class="vip-edit">
        <md-outlined-text-field label=${t('VIP 地址')} value=${S.clientVipInput || ''}
          placeholder="192.168.1.3"
          @input=${(e) => { S.clientVipInput = e.target.value; }}></md-outlined-text-field>
        <md-filled-tonal-button @click=${() => saveClientVip(m, sel.mac, false)}>${ic('check', 18, 'icon')}${t('保存')}</md-filled-tonal-button>
        <md-text-button @click=${() => saveClientVip(m, sel.mac, true)}>${ic('delete', 18, 'icon')}${t('移除')}</md-text-button>
      </div>
      <p class="small muted" style="margin:8px 0 0">${t('保存后该 MAC 的 VIP 会转发到它当前 DHCP 地址；未开启 VIP 会自动启用。')}</p>
    </md-outlined-card>`;
}

function clientsBlock(raw) {
  const m = clientsModel(raw);
  if (!m.ifc) return html`<p class="small muted" style="margin:0">热点未开启</p>`;
  const sel = m.stas.find((s) => s.mac === S.clientSel);
  return html`
    <div class="sep"></div>
    ${m.stas.length
      ? html`<md-outlined-card class="client-list-card"><md-list>
          ${m.stas.map((s) => html`
            <md-list-item class="client-item ${sel && sel.mac === s.mac ? 'sel' : ''}" type="button"
              @click=${() => selectClient(m, s.mac)}>
              <div slot="headline" class="mono">${s.mac}</div>
              <div slot="supporting-text">${s.ip || t('未分配')} · ${s.signal} dBm</div>
              <div slot="trailing-supporting-text" class="mono">${s.vip || (pcMacSet(m.pcMac).includes(s.mac) ? m.vipAddr : '')}</div>
              <md-icon slot="end">${ic('chevron', 18)}</md-icon>
            </md-list-item>`)}
        </md-list></md-outlined-card>`
      : html`<p class="small muted" style="margin:0">暂无已关联设备</p>`}
    ${sel ? clientsDetail(m, sel) : nothing}
    ${Object.keys(m.neigh).filter((k) => !m.stas.some((s) => s.mac === k)).length
      ? html`${sect(t('邻居表'))}${Object.keys(m.neigh).filter((k) => !m.stas.some((s) => s.mac === k))
          .map((k) => kvRow(m.neigh[k], k))}`
      : nothing}`;
}
function availCard() {
  const a = S.avail;
  if (!a || !a.relay) return nothing;
  const ok = a.relay === 'up';
  const relayTxt = ok ? t('转发中')
    : (a.relay === 'idle' ? t('空闲') : (a.relay === 'stale' ? t('规则残留') : t('未运行')));
  const vpnTxt = a.vpn === 'up' ? t('在线') : (a.vpn === 'stale' ? t('数据面异常') : t('离线'));
  const nsplit = parseInt(a.split_count || '0', 10) || 0;
  const splitTxt = nsplit > 0
    ? `${nsplit} ${t('个后缀')}${a.split ? ' · ' + a.split : ''}`
    : (a.split || t('无'));
  const dhcpOn = (S.st && S.st.dhcp_dns === '1') || false;
  const dhcpState = S.st ? S.st.dhcp_state : 'off';
  const dhcpTxt = !dhcpOn ? t('关闭') : (dhcpState === 'on' ? t('已下发') : t('待下发'));
  const vipOn = (S.st && S.st.vip_forward === '1') || false;
  const vipState = S.st ? S.st.vip_state : 'off';
  const vipTxt = !vipOn ? t('关闭') : (vipState === 'on' ? t('已映射') : t('待命'));
  return html`
    <details class="card">
      <summary class="card-head"><h2>${ic('shield', 20)}${t('可用性')}</h2>${badge(ok ? 'ok' : 'bad', relayTxt)}</summary>
      ${kvRow(t('转发路径'), html`<span class="mono">${a.ifaces || '—'}</span>`)}
      ${kvRow(t('sing-box / VPN'), html`<span class="mono">${a.sb || '—'} / ${vpnTxt}</span>`)}
      ${kvRow(t('直连域名'), html`<span class="mono">${splitTxt}</span>`)}
      ${kvRow(t('DNS 下发'), html`${badge(dhcpState === 'on' && dhcpOn ? 'ok' : 'bad', dhcpTxt)} <span class="mono">${S.st && S.st.dhcp_addr || '—'}</span>`)}
      ${kvRow(t('VIP 固定入口'), html`${badge(vipState === 'on' && vipOn ? 'ok' : 'bad', vipTxt)} <span class="mono">${S.st && S.st.vip_target ? `${S.st.vip_addr} → ${S.st.vip_target}` : (S.st && S.st.vip_addr || '—')}</span>`)}
    </details>`;
}

// 1.83 DNS 可观测性：把 dns-report/API 的告警原因翻成人话（原始 reason 仍在告警条里显示）。
function dnsAlertText(reason) {
  const r = String(reason || '').trim();
  let m = r.match(/^unexpected_restarts_1h=(\d+)>=(\d+)$/);
  if (m) return `${t('近 1 小时意外失败重启达到阈值')}: ${m[1]} / ${m[2]}`;
  // 兼容旧后端/旧事件里仍使用 restarts_1h= 的告警原因。
  m = r.match(/^restarts_1h=(\d+)>=(\d+)$/);
  if (m) return `${t('近 1 小时重启次数达到阈值')}: ${m[1]} / ${m[2]}`;
  m = r.match(/^force_fb=(\d+)s$/);
  if (m) return `${t('force_fb 生效中：已切到备用上游，剩余')} ${m[1]}s`;
  if (r === 'tether=running') return t('系统 dns_tether 正在运行');
  return r ? `${t('DNS 状态异常')}: ${r}` : t('DNS 状态异常');
}

function dnsTetherText(tether) {
  if (tether === 'stopped') return t('已停止');
  if (String(tether).indexOf('running:') === 0) return `${t('运行中')} · pid ${String(tether).slice(8)}`;
  return t('未知');
}

// 1.94 dnsmasq 缓存/TTL 指标（dns-report 1.92 新增的 8 个 dns_cache_* 键，经 api.sh stability 透传）。
// 旧后端没有这些键 → 缓存块整块不渲染（保持旧界面）；单键缺失/非法或 size=0 → 显示 "-"；
// ttl=0 → t('未限制')（这是配置上下限，不是实测 TTL）。
const DNS_CACHE_KEYS = [
  'dns_cache_queries', 'dns_cache_queries_a', 'dns_cache_cached', 'dns_cache_forwarded',
  'dns_cache_hit_pct', 'dns_cache_size', 'dns_cache_ttl', 'dns_cache_min_ttl',
];
function dnsCacheNum(s, k) {
  const v = s ? s[k] : undefined;
  return /^\d+$/.test(String(v === undefined || v === null ? '' : v)) ? Number(v) : null;
}
function dnsCacheTtl(v) {
  if (v === null) return '-';
  return v === 0 ? t('未限制') : `${v}s`;
}
function dnsCacheBlock(s) {
  if (!DNS_CACHE_KEYS.some((k) => k in s)) return nothing;
  const q = dnsCacheNum(s, 'dns_cache_queries');
  const qa = dnsCacheNum(s, 'dns_cache_queries_a');
  const cached = dnsCacheNum(s, 'dns_cache_cached');
  const forwarded = dnsCacheNum(s, 'dns_cache_forwarded');
  const hit = dnsCacheNum(s, 'dns_cache_hit_pct');
  const size = dnsCacheNum(s, 'dns_cache_size');
  const ttl = dnsCacheNum(s, 'dns_cache_ttl');
  const minTtl = dnsCacheNum(s, 'dns_cache_min_ttl');
  const dv = (v) => (v === null ? '-' : String(v));
  const hitText = hit === null ? '-' : `${hit}%`;
  const sizeText = (size === null || size === 0) ? '-' : String(size);
  return html`
    ${sect(t('DNS 缓存'))}
    ${kvRow(t('缓存命中率'), html`<span class="mono">${hitText}</span><div class="small muted">cached ${dv(cached)} · forwarded ${dv(forwarded)} · ${t('日志行级近似')}</div>`)}
    ${kvRow(t('查询数'), html`<span class="mono">${dv(q)}</span><span class="small muted"> · A ${dv(qa)}</span>`)}
    ${kvRow(t('缓存大小'), html`<span class="mono">${sizeText}</span>`)}
    ${kvRow(t('缓存 TTL'), html`<span class="mono">${dnsCacheTtl(ttl)} / ${dnsCacheTtl(minTtl)}</span><div class="small muted">${t('TTL 上限 / 下限（0 = 未限制）')}</div>`)}
  `;
}

function stabilityCard() {
  const s = S.stab;
  if (!s || !s.health) return nothing;
  const health = s.health;
  const dnsAlert = s.dns_alert === '1';
  const ok = health === 'up' && s.failopen !== '1' && !dnsAlert;
  const label = ok ? t('正常')
    : (dnsAlert ? t('DNS 告警')
      : (health === 'down' ? t('数据面异常') : health === 'absent' ? t('未连接') : t('未知')));
  // dns_proxy_start 单独计数（重启统计），不挤占最近事件里的关键触发事件。
  const evs = String(S.events || '').trim().split('\n').filter(Boolean)
    .filter((ln) => ln.split('|')[1] !== 'dns_proxy_start')
    .slice(-6).reverse();
  // 旧后端没有 dns_* 字段时不渲染 DNS 块（向后兼容）。
  const hasDns = ['dns_engine', 'dns_restarts_1h', 'dns_alert', 'dns_upstream'].some((k) => k in s);
  const engine = s.dns_engine || 'unknown';
  const enginePath = s.dns_engine_path || '';
  const upstream = s.dns_upstream || '—';
  const fbRaw = s.dns_fallback || '';
  const fallback = (!fbRaw || fbRaw === 'none' || fbRaw === 'single') ? t('无') : fbRaw;
  const today = num(s.dns_restarts_today, 0);
  const h1 = num(s.dns_restarts_1h, 0);
  const u1 = num(s.dns_restarts_unexpected_1h, -1);
  const s1 = num(s.dns_restarts_switch_1h, -1);
  const hasSplit = u1 >= 0 && s1 >= 0;
  const lastTs = num(s.dns_last_restart_ts, 0);
  const lastReason = s.dns_last_restart_reason || '';
  const fbLeft = num(s.dns_force_fb_left, 0);
  const tether = s.dns_tether || 'unknown';
  const uptime = num(s.dns_uptime, 0);
  const strict = s.dns_strict_order === '1';
  const userMode = s.dns_user_mode || 'unknown';
  const alertReason = s.dns_alert_reason || '';
  return html`
    <details class="card">
      <summary class="card-head"><h2>${ic('shield', 20)}${t('稳定性')}</h2>${badge(ok ? 'ok' : 'bad', label)}</summary>
      ${kvRow(t('健康状态'), html`${badge(ok ? 'ok' : 'bad', label)} <span class="small muted">${s.failopen === '1' ? t('fail-open 生效') : t('未触发 fail-open')}</span>`)}
      ${hasDns ? html`
        ${sect(t('DNS 可观测性'))}
        ${dnsAlert ? html`<div class="note warn">${ic('warn', 20)}<div><b>${t('DNS 告警')}</b>: ${dnsAlertText(alertReason)}${alertReason ? html`<div class="small mono" style="margin-top:2px">${alertReason}</div>` : nothing}</div></div>` : nothing}
        ${kvRow(t('引擎'), html`<span class="mono">${engine}</span>${enginePath ? html`<div class="small muted mono" style="word-break:break-all">${enginePath}</div>` : nothing}<div class="small muted">${t('已运行')} ${fmtDur(uptime)} · ${t('严格顺序')} ${strict ? '1' : '0'} · ${t('运行用户')} ${userMode}</div>`)}
        ${kvRow(t('主上游 / 备上游'), html`<span class="mono">${upstream} / ${fallback}</span>`)}
        ${kvRow(t('重启统计'), html`<span class="mono">${t('今日')} ${today} · ${t('近 1 小时')} ${h1}</span>`)}
        ${hasSplit ? kvRow(t('重启分类'), html`<span class="mono">${t('意外失败重启')} ${u1} · ${t('正常上游切换')} ${s1}</span><div class="small muted">${t('近 1 小时')}</div>`) : nothing}
        ${kvRow(t('最近重启'), lastTs > 0 ? html`<span class="mono">${fmtClock(lastTs)}</span>${lastReason ? html`<div class="small muted mono" style="word-break:break-word">${lastReason}</div>` : nothing}` : html`<span class="small muted">${t('暂无重启记录')}</span>`)}
        ${kvRow(t('force_fb 剩余'), fbLeft > 0 ? html`<span class="mono">${fbLeft}s</span>` : html`<span class="small muted">${t('未生效')}</span>`)}
        ${kvRow(t('系统 dns_tether'), html`${badge(tether === 'stopped' ? 'ok' : (String(tether).indexOf('running:') === 0 ? 'bad' : 'info'), dnsTetherText(tether))}`)}
        ${dnsCacheBlock(s)}
      ` : nothing}
      ${kvRow(t('最近事件'), evs.length ? html`<div class="small mono">${evs.map((ln) => {
        const p = ln.split('|');
        const time = p[0] ? new Date(Number(p[0]) * 1000).toLocaleTimeString() : '';
        return html`<div>${time} · ${t(p[1] || 'unknown')}</div>`;
      })}</div>` : html`<span class="small muted">${t('暂无事件')}</span>`)}
    </details>`;
}

/* ================================================================ 视图：控制 -- */
function ctrlCards() {
  const st = S.st || {};
  const force = st.force === '1', alive = st.alive === '1';
  const v = vpnSummary(st);
  const fix = parseFix(st.lastfix);
  const now = num(st.now, Date.now() / 1000);
  const radius = num(cfgVal('GEO_RADIUS_M', '200'), 200);
  const dist = fix ? haversine(fix.lat, fix.lon,
    num(cfgVal('GEO_CENTER_LAT', '0'), 0), num(cfgVal('GEO_CENTER_LON', '0'), 0)) : null;

  return html`
    <div class="card" style="gap:0;padding-top:0;padding-bottom:0">
    <details class="more">
      <summary class="more-row"><h2>热点流量走 VPN</h2>${badge(v.cls, v.text)}</summary>
      ${kvRow('接口 / 规则', v.note)}
      ${kvRow('配置', `VPN_SHARE=${cfgVal('VPN_SHARE', 'auto')} · DNS=${cfgVal('VPN_SHARE_DNS', 'auto')} · BLOCK_V6=${cfgVal('VPN_SHARE_BLOCK_V6', '1')}`)}
      <div class="row" style="flex-wrap:wrap">
        <md-filled-tonal-button @click=${() => doVpn('on')}>${ic('lock', 18, 'icon')}立即开启</md-filled-tonal-button>
        <md-outlined-button @click=${() => doVpn('off')}>临时关闭</md-outlined-button>
        <md-text-button @click=${() => doVpn('detect')}>探测环境</md-text-button>
      </div>
      ${S.vpnDetail ? html`<pre class="mono" style="margin:0;white-space:pre-wrap;word-break:break-word;color:var(--md-sys-color-on-surface-variant)">${S.vpnDetail}</pre>` : nothing}
    </details>

    <details class="more">
      <summary class="more-row"><h2>定位</h2>${badge(fix ? 'ok' : 'bad', fix ? fmtAge(now - fix.ts) : '无缓存')}</summary>
      ${kvRow('最近坐标', fix ? `${fix.lat.toFixed(6)}, ${fix.lon.toFixed(6)}` : '—')}
      ${kvRow('距圆心', html`${dist === null ? '—' : t(`${Math.round(dist)} 米 / 半径 ${radius} 米`)} <span class="small muted">· ${fix ? fmtClock(fix.ts) : '—'}</span>`)}
      <div class="row" style="flex-wrap:wrap">
        <md-filled-tonal-button @click=${doLoc}>${ic('globe', 18, 'icon')}立即定位</md-filled-tonal-button>
        <md-outlined-button @click=${() => copyMap(fix)}>复制地图链接</md-outlined-button>
        ${fix ? html`<md-text-button @click=${() => useGeo(fix)}>设为围栏圆心</md-text-button>` : nothing}
      </div>
      <p class="small muted" style="margin:0">${t('立即定位最多要等 30~40 秒。')}</p>
    </details>
    </div>`;
}

async function copyMap(fix) {
  if (!fix) return snack('还没有坐标');
  const url = `https://www.google.com/maps?q=${fix.lat},${fix.lon}`;
  try { await navigator.clipboard.writeText(url); snack('已复制地图链接'); }
  catch { snack(url); }
}
function useGeo(fix) {
  if (!S.cfg) { snack('先加载配置页'); return; }
  S.edits.GEO_CENTER_LAT = fix.lat.toFixed(6);
  S.edits.GEO_CENTER_LON = fix.lon.toFixed(6);
  snack('已填入围栏圆心，去配置页保存');
  switchTab('cfg');
}

/* ================================================================ 视图：配置 -- */
/* 展示模式卡片：只影响运行时，不写 config.conf；重启模块会自动关闭 */
function demoCard() {
  const on = A.isDemo();
  return html`
    <div class="card">
      <div class="card-head">
        <h2>${ic('info', 20)}${t('展示模式')}</h2>
        <span class="sub">${on ? t('已开启') : t('已关闭')}</span>
      </div>
      <div class="row" style="align-items:flex-start;gap:12px">
        <div style="flex:1;min-width:0">
          <p class="small muted" style="margin:0">${t('打开后暂停模块的全部功能，界面里所有数据换成演示数据（域名、设备、日志、坐标都不来自本机），适合截图或演示。')}</p>
          <p class="small muted" style="margin:6px 0 0">${t('本开关不写入 config.conf；模块重启（重启手机或重启守护）会自动关闭并恢复功能。')}</p>
        </div>
        <md-switch ?selected=${on} @change=${(e) => toggleDemo(e.target.selected)}></md-switch>
      </div>
    </div>`;
}
function cfgView() {
  if (!S.cfg) return loading();

  const field = (it) => {
    const v = editedVal(it.k, it.def === undefined ? '' : it.def);
    // 只给「改动过的」字段标红：config.conf 里没碰过的旧值不拦保存，也不平白变红。
    const bad = (it.k in S.edits) && !itemValid(it);
    const err = bad ? itemError(it) : '';
    if (it.type === 'enum') {
      return html`
        <div style="margin-bottom:18px">
          <div class="small muted" style="margin-bottom:8px">${tf(it.label)}</div>
          <div class="row row-wrap" style="gap:8px">
            ${it.options.map((o, i) => html`
              <md-filter-chip label=${tf((it.labels && it.labels[i]) || o)}
                ?selected=${String(v) === o}
                @click=${() => { S.edits[it.k] = o; paint(); }}></md-filter-chip>`)}
          </div>
          ${it.hint ? html`<div class="small muted" style="margin-top:6px">${tf(it.hint)}</div>` : nothing}
        </div>`;
    }
    if (it.type === 'bool') {
      return html`
        <div class="row" style="margin-bottom:18px">
          <div style="flex:1;min-width:0">
            <div class="small val-strong">${tf(it.label)}</div>
            ${it.hint ? html`<div class="small muted" style="margin-top:2px">${tf(it.hint)}</div>` : nothing}
          </div>
          <md-switch ?selected=${String(v) === '1'}
            @change=${(e) => { S.edits[it.k] = e.target.selected ? '1' : '0'; paint(); }}></md-switch>
        </div>`;
    }
    if (it.type === 'uid') {
      // 三选一：root(0) / companion App（自动识别）/ 手动填写数字
      const mode = String(v) === '0' ? 'root' : (String(v) === 'companion' ? 'comp' : 'manual');
      const pick = (m, val) => { S.edits[it.k] = val; paint(); };
      return html`
        <div style="margin-bottom:18px">
          <div class="small muted" style="margin-bottom:8px">${tf(it.label)}</div>
          <md-outlined-segmented-button-set>
            <md-outlined-segmented-button label="root" ?selected=${mode === 'root'}
              @click=${() => pick('root', '0')}></md-outlined-segmented-button>
            <md-outlined-segmented-button label="companion" ?selected=${mode === 'comp'}
              @click=${() => pick('comp', 'companion')}></md-outlined-segmented-button>
            <md-outlined-segmented-button label=${tf('手动')} ?selected=${mode === 'manual'}
              @click=${() => pick('manual', mode === 'manual' ? String(v) : '')}></md-outlined-segmented-button>
          </md-outlined-segmented-button-set>
          ${mode === 'manual' ? html`
            <md-outlined-text-field style="margin-top:12px;max-width:220px"
              label="uid" type="text" .value=${String(v)}
              ?error=${bad} .errorText=${err ? t(err) : ''}
              supporting-text=${bad ? '' : t('例如 10100')}
              @input=${(e) => { S.edits[it.k] = e.target.value; paint(); }}></md-outlined-text-field>` : nothing}
          ${it.hint ? html`<div class="small muted" style="margin-top:6px">${tf(it.hint)}</div>` : nothing}
        </div>`;
    }
    // 单位：英文用半角括号并留空格；标签本身已带括号（如 "SoC temp (avg)"）就只补单位，
    // 免得出现 "SoC temp (avg)（℃）" 这种双层括号
    const u = unit(it.unit);
    const lab = tf(it.label) + (u ? (/[)）]\s*$/.test(tf(it.label)) ? ` ${u}` : ` (${u})`) : '');
    return html`
      <div style="margin-bottom:18px">
        <md-outlined-text-field
          label=${lab}
          type=${it.type === 'secret' ? 'password' : (it.type === 'text' ? 'text' : 'text')}
          .value=${String(v)}
          ?error=${bad}
          .errorText=${err ? t(err) : ''}
          supporting-text=${it.hint ? tf(it.hint) : ''}
          @input=${(e) => { S.edits[it.k] = e.target.value; paint(); }}
        ></md-outlined-text-field>
      </div>`;
  };

  const known = {};
  SCHEMA.forEach((g) => g.items.forEach((it) => { known[it.k] = 1; }));
  const extra = Object.keys(S.cfg.map).filter((k) => !known[k]);
  const nEdits = Object.keys(S.edits).length;
  const tab = S.cfgTab || 'basic';
  const basicItems = [];
  SCHEMA.forEach((g) => g.items.forEach((it) => { if (BASIC_KEYS.includes(it.k)) basicItems.push(it); }));

  return html`
    <div class="card outlined">
      <div class="card-head"><h2>config.conf</h2><span class="sub">${t(`${S.cfg.lines.length} 行`)}</span></div>
      <p class="small muted" style="margin:0">只改你动过的键，注释与顺序原样保留。保存前会做 <span class="mono">sh -n</span> 语法校验，并自动备份。</p>
    </div>

    <md-outlined-segmented-button-set style="margin-bottom:12px">
      <md-outlined-segmented-button label=${t('基本')} ?selected=${tab === 'basic'}
        @click=${() => { S.cfgTab = 'basic'; paint(); }}></md-outlined-segmented-button>
      <md-outlined-segmented-button label=${t('高级')} ?selected=${tab === 'adv'}
        @click=${() => { S.cfgTab = 'adv'; paint(); }}></md-outlined-segmented-button>
    </md-outlined-segmented-button-set>

      ${tab === 'basic'
        ? html`<div class="card">${basicItems.map(field)}</div>`
        : SCHEMA
            .map((g) => ({
              g,
              items: g.items.filter((it) => !BASIC_KEYS.includes(it.k)
                && (it.k !== 'FORCE_SCHEDULE_RANGES' || String(editedVal('FORCE_SCHEDULE_ENABLE', '0')).trim() === '1')),
            }))
            .filter((x) => x.items.length)
            .map(({ g, items }) => {
              const pfOn = g.id === 'portfwd' && String(editedVal('PORTFWD_ENABLE', '0')).trim() === '1';
              const sub = pfOn && S.dev ? t(`${S.dev.pf.length} 条规则`) : t(`${items.length} 项`);
              return html`
                <details class="card adv">
                  <summary class="card-head">
                    <h2>${tf(g.title)}</h2>
                    <span class="sub">${sub}</span>
                  </summary>
                  ${items.map(field)}
                  ${pfOn ? portfwdEditor() : nothing}
                </details>`;
            })}

      ${tab === 'adv' ? demoCard() : nothing}

    ${tab === 'adv' && extra.length
      ? html`${sect('其它（原样保留）')}
        <div class="card">
          ${extra.map((k) => kvRow(k, S.cfg.map[k].val || '（空）'))}
          <p class="small muted" style="margin:0">这些键不在界面里，保存时不会被改动。</p>
        </div>`
      : nothing}

    ${nEdits === 0
      ? html`<p class="small muted" style="text-align:center;margin:8px 0 0">还没有改动</p>`
      : nothing}

    ${backupCard()}`;
}

/* ================================================================ 视图：设备 -- */
function devView() {
  const d = S.dev;
  if (!d) return loading();
  const k = d.kv;
  const wl = k.whitelist === '1', pt = k.portal === '1';

  return html`
    ${!inManager ? html`<div class="note warn">${ic('warn', 20)}<div>${t('预览模式：数据是示例。')}</div></div>` : nothing}

    ${netHero()}
    ${shareCard()}

    <div class="card">
      <div class="card-head"><h2>客户端访问控制</h2>${badge(wl ? 'ok' : '', wl ? '白名单已开' : '白名单未开')}</div>
      <div class="row">
        <p class="small muted" style="flex:1;margin:0">开启白名单后，只有名单里的 MAC 会被放行。</p>
        <md-switch ?selected=${wl} @change=${(e) => devAct('whitelist', e.target.selected ? '1' : '0')}></md-switch>
      </div>
      <div class="row">
        <p class="small muted" style="flex:1;margin:0">受限提示页：被拦下的设备访问任意网页都会看到本地提示页。</p>
        <md-switch ?selected=${pt} @change=${(e) => devAct('portal', e.target.selected ? '1' : '0')}></md-switch>
      </div>
      ${kvRow('监听端口', 'tcp/' + (k.portal_port || '8088'))}
      <div class="row">
        <md-outlined-text-field label="客户端上限（0 = 不限）" type="text" .value=${String(S.devMax ?? k.max_clients ?? '0')}
          @input=${(e) => { S.devMax = e.target.value; }}></md-outlined-text-field>
        <md-filled-tonal-button @click=${() => devAct('max', S.devMax ?? k.max_clients ?? '0')}>应用</md-filled-tonal-button>
      </div>
      ${kvRow('热点接口', k.ifc ? `${k.ifc} · ${k.ap_ip || '—'}` : t('未开启'))}

      <div class="sep"></div>
      <div class="card-head"><h2>白名单与封禁</h2><span class="sub">${d.allow.length} / ${d.block.length}</span></div>
      ${d.allow.length
        ? html`<div class="row row-wrap" style="gap:8px">
            ${d.allow.map((m) => html`
              <md-input-chip label=${m} remove-only
                @remove=${() => devAct('deny', m)}></md-input-chip>`)}
          </div>`
        : html`<p class="small muted" style="margin:0">白名单为空。</p>`}
      ${d.block.length
        ? html`${sect('临时封禁')}${d.block.map((b) => {
            const left = Math.max(0, (+b[1] || 0) - Math.floor(Date.now() / 1000));
            return html`<div class="row">
              <div style="flex:1;min-width:0">
                <div class="mono">${String(b[0]).toLowerCase()}</div>
                <div class="small muted">${t(`自动解封剩余 ${fmtDur(left)}`)}</div>
              </div>
              <md-text-button @click=${() => devAct('unkick', String(b[0]).toLowerCase())}>解封</md-text-button>
            </div>`;
          })}`
        : nothing}
    </div>

    <div class="card">
      <div class="card-head"><h2>在线设备</h2><span class="sub">${t(`${d.sta.length} 台`)}</span></div>
      ${d.sta.length
        ? html`<md-list class="list-flat">
            ${d.sta.map((s) => {
              const mac = String(s[0]).toLowerCase();
              const stt = devState(mac, d);
              const ok = stt === 'ok';
              const paused = (d.pause || []).indexOf(mac) >= 0;
              return html`
                <md-list-item>
                  <div slot="start" class="status-dot lg ${ok ? 'ok' : 'bad'}">
                    ${ic(ok ? 'check' : 'close', 16)}
                  </div>
                  <div slot="headline" class="mono">${mac}</div>
                  <div slot="supporting-text">
                    ${t(`${ok ? '允许上网' : (stt === 'blocked' ? '已封禁' : '未授权')} · 信号 ${s[1] || '?'} dBm`)}
                    ${paused ? html`<div class="small muted">${t('外网已暂停')}</div>` : nothing}
                    ${netOf(mac) ? html`<div class="small muted">${t(`下行 ${fmtSize(netOf(mac)[1])} · 上行 ${fmtSize(netOf(mac)[0])}`)}</div>` : nothing}
                  </div>
                  <div slot="end" class="row" style="gap:2px">
                    <md-icon-button @click=${() => devAct(paused ? 'unpause' : 'pause', mac)}
                      aria-label=${t(paused ? '恢复外网' : '暂停外网')}>${ic(paused ? 'play' : 'pause', 18)}</md-icon-button>
                    ${ok ? nothing : html`<md-text-button @click=${() => devAct('allow', mac)}>允许</md-text-button>`}
                    ${stt === 'blocked'
                      ? html`<md-text-button @click=${() => devAct('unkick', mac)}>解封</md-text-button>`
                      : html`<md-text-button style="--md-text-button-label-text-color:var(--md-sys-color-error)"
                          @click=${() => devAct('kick', mac, '300')}>踢出</md-text-button>`}
                  </div>
                </md-list-item>`;
            })}
          </md-list>`
        : html`<p class="small muted" style="margin:0">暂无设备关联。</p>`}
      <div class="row">
        <md-outlined-text-field label="手动输入 MAC（aa:bb:cc:11:22:33）" type="text" .value=${S.devMac ?? ''}
          @input=${(e) => { S.devMac = e.target.value; }}></md-outlined-text-field>
        <md-filled-tonal-button @click=${() => devAct('allow', S.devMac)}>放行</md-filled-tonal-button>
      </div>
    </div>

    



    `;
}

/* ================================================================ 视图：流量 -- */
function parseNet(txt) {
  const out = { cli: [], dom: [], sum: [0, 0] };
  let sect = '';
  String(txt || '').split('\n').forEach((line) => {
    line = line.replace(/\r/g, '').trim();
    if (!line) return;
    if (line.charAt(0) === '#') { sect = line.slice(1); return; }
    const p = line.split('|');
    if (sect === 'sum' && p[0] === 'sum') { out.sum = [+p[1] || 0, +p[2] || 0]; return; }
    const up = +p[2] || 0, down = +p[3] || 0;
    if (sect === 'cli' && p[0] === 'cli') out.cli.push([p[1], up, down]);
    else if (sect === 'dom' && p[0] === 'dom') out.dom.push([p[1], up, down]);
  });
  return out;
}

async function resetNet() {
  if (!inManager || A.isDemo()) return snack(A.isDemo() ? '展示模式，不执行' : '预览模式，不执行');
  const ok = await confirmDlg('清空流量统计', '只删除今天的流量记录，不动 config.conf 与日志。');
  if (!ok) return;
  await act(async () => { await A.apiRaw('netreset'); await refreshNet(); }, '正在清空…');
}

function backupCard() {
  const d = S.dev;
  if (!d) return nothing;
  return html`
    <div class="card">
      <div class="card-head"><h2>配置备份</h2><span class="sub">${t(`${d.bk.length} 个`)}</span></div>
      <p class="small muted" style="margin:0">备份 config.conf、clients.allow、portfwd.conf，含热点密码与精确坐标。</p>
      <md-filled-tonal-button @click=${() => devAct('backup')}>${ic('save', 18, 'icon')}立即备份</md-filled-tonal-button>
      ${d.bk.length
        ? html`${sect('已有备份')}${d.bk.map((b) => {
            const nm = String(b[0] || '');
            return html`<div class="row">
              <div style="flex:1;min-width:0">
                <div class="mono" style="word-break:break-all">${nm.replace(/^ah_backup_/, '').replace(/\.tar\.gz$/, '')}</div>
                <div class="small muted">${fmtSize(b[1])} · ${fmtClock(b[2])}</div>
              </div>
              <md-text-button @click=${() => restoreBk(nm)}>恢复</md-text-button>
            </div>`;
          })}`
        : nothing}
    </div>`;
}

function netOf(mac) {
  const m = String(mac || '').toLowerCase();
  const row = ((S.net && S.net.cli) || []).find((c) => String(c[0]).toLowerCase() === m);
  return row ? [row[1], row[2]] : null;
}

async function toggleQr() {
  if (!S.qrOpen) {
    if (!S.wifi) {
      S.wifi = (inManager && !A.isDemo())
        ? parseKV(await A.api('wifi'))
        : { ssid: 'Sunrise-Home', security: '2', pass: 'sunrise2026' };
    }
  }
  S.qrOpen = !S.qrOpen;
  paint();
}

function shareCard() {
  const w = S.wifi || {};
  const payload = w.ssid ? wifiPayload(w.ssid, w.pass, w.security) : '';
  return html`
    <div class="card">
      <div class="card-head"><h2>${ic('qr', 20)}${t('分享热点')}</h2></div>
      ${!S.qrOpen
        ? html`<div class="row" style="align-items:center;gap:var(--space-4)">
            <p class="small muted" style="flex:1;margin:0">${t('让客人扫码连接，不用念密码。')}</p>
            <md-filled-tonal-button @click=${toggleQr}>${t('显示二维码')}</md-filled-tonal-button>
          </div>`
        : html`
          <div class="qr-box">${payload ? unsafeHTML(qrSvg(payload, 4)) : nothing}</div>
          ${kvRow('SSID', html`<span class="mono">${w.ssid || '—'}</span>`)}
          ${kvRow(t('密码'), html`<span class="mono">${w.pass || '—'}</span>`)}
          <md-text-button @click=${toggleQr}>${t('隐藏二维码')}</md-text-button>`}
    </div>`;
}

function netHero() {
  if (!S.net) return nothing;
  const n = S.net;
  const mon = (S.netmon !== undefined) ? S.netmon : (String(cfgVal('NETMON', '1')) !== '0');
  return html`
    <div class="card hero">
      <div class="row" style="align-items:flex-start">
        <div style="flex:1;min-width:0">
          <div class="cap">${t('今日流量')}</div>
          <div class="big">${fmtSize(n.sum[0] + n.sum[1])}</div>
          <div class="cap">${t('含热点所有客户端，按天重置')}</div>
        </div>
        <div style="flex:0 0 auto;text-align:center">
          <md-switch ?selected=${mon} aria-label=${t('流量统计')}
            @change=${(e) => { const on = e.target.selected; S.netmon = on; devAct('netmon', on ? '1' : '0'); }}></md-switch>
          <div class="cap">${t('流量统计')}</div>
        </div>
      </div>
      <div class="hero-grid two">
        <div class="hero-cell"><div class="k">${t('下行')}</div><div class="v">${fmtSize(n.sum[1])}</div></div>
        <div class="hero-cell"><div class="k">${t('上行')}</div><div class="v">${fmtSize(n.sum[0])}</div></div>
      </div>
    </div>`;
}

const DOM_TOP = 10;      // 默认只展开这么多条，其余点开再看
const CONN_TOP = 10;     // 最近连接默认最多显示这么多条，其余折叠（展开全部）

async function toggleDomDet(d) {
  if (S.domDetKey === d) { S.domDetKey = null; S.domDetRows = []; paint(); return; }
  S.domDetKey = d; S.domDetRows = []; S.domDetLoading = true; paint();
  const kind = d === '其它' ? 'other' : 'dom';
  try {
    const out = await A.netdet(kind, kind === 'dom' ? d : '');
    S.domDetRows = String(out).split('\n').filter(Boolean).map((l) => {
      const p = l.split('|');
      return p[0] === 'ip' ? [p[1], +p[2] || 0, +p[3] || 0] : null;
    }).filter(Boolean);
  } catch { S.domDetRows = []; }
  S.domDetLoading = false; paint();
}

function domDetail(d) {
  const cap = d === '其它' ? t('未映射的 IP') : t('解析到的 IP');
  const rows = S.domDetRows || [];
  return html`<div style="padding:2px 0 10px 12px">
    <div class="small muted" style="margin-bottom:4px">${cap}</div>
    ${S.domDetLoading
      ? html`<div class="small muted">${t('读取中…')}</div>`
      : (rows.length
        ? rows.map(([ip, up, down]) => html`
            <div class="row" style="justify-content:space-between;gap:10px;padding:2px 0">
              <span class="mono small">${ip}</span>
              <span class="small muted">${t(`下行 ${fmtSize(down)} · 上行 ${fmtSize(up)}`)}</span>
            </div>`)
        : html`<div class="small muted">${t('无明细')}</div>`)}
  </div>`;
}

function netDomains() {
  if (!S.net) return nothing;
  const n = S.net;
  const shown = S.domAll ? n.dom : n.dom.slice(0, DOM_TOP);
  const more = n.dom.length > DOM_TOP;
  const detailOn = String(cfgVal('NETMON_DETAIL', '0')) === '1';
  return html`
    <div class="card">
      <div class="card-head">
        <h2>${t('按域名（近似）')}</h2>
        <span class="sub">${shown.length} / ${n.dom.length}</span>
      </div>
      ${n.dom.length
        ? shown.map(([d, up, down]) => html`
            <div class="kv net-row ${detailOn ? 'clickable' : ''}"
              @click=${detailOn ? () => toggleDomDet(d) : undefined}>
              <span class="k mono">${d}${detailOn ? (S.domDetKey === d ? ' ▾' : ' ▸') : ''}</span>
              <span class="v">${t(`下行 ${fmtSize(down)} · 上行 ${fmtSize(up)}`)}</span>
            </div>
            ${detailOn && S.domDetKey === d ? domDetail(d) : nothing}`)
        : html`<p class="small muted" style="margin:0">${t('还没有数据。')}</p>`}
      ${more
        ? html`<md-text-button @click=${() => { S.domAll = !S.domAll; paint(); }}>
            ${S.domAll ? t('收起') : t(`展开全部（${n.dom.length}）`)}
          </md-text-button>`
        : nothing}
      <p class="small muted" style="margin:0">${t('按域名是近似值：一个连接可能承载多个域名，QUIC / ECH 看不到域名，CDN 共用 IP。')}</p>
      <md-text-button style="--md-text-button-label-text-color:var(--md-sys-color-error)"
        @click=${resetNet}>${t('清空统计')}</md-text-button>
    </div>`;
}

function demoNet() {
  // demo.conf 覆盖：DEMO_NET_n = cli|名字|上行|下行 / dom|域名|上行|下行 / sum|上行|下行
  const custom = demoRows('DEMO_NET', 30);
  if (custom.length) {
    const out = { cli: [], dom: [], sum: [0, 0] };
    for (const r of custom) {
      const kind = String(r[0] || 'dom').toLowerCase();
      if (kind === 'sum') out.sum = [+r[1] || 0, +r[2] || 0];
      else if (kind === 'cli') out.cli.push([r[1] || '', +r[2] || 0, +r[3] || 0]);
      else out.dom.push([r[1] || '', +r[2] || 0, +r[3] || 0]);
    }
    return out;
  }
  // 故意多给几条，预览里能试到「展开全部」的折叠
  const doms = [
    ['upos-sz-mirrorcos.bilivideo.com', 3456789, 123456789],
    ['data.bilicdn2.com', 123456, 4567890],
    ['dlsvr04.huashuo.cdnudns.com', 1082, 11539],
    ['www.tm.prd.ags.akadns.net', 3034, 7609],
    ['a.w.bilicdn1.com', 2345, 6789],
    ['ins-pe24hspk.ias.tencent-cloud.net', 1234, 4321],
    ['d74ac4fd39464f81a86c0ae502bb9770.vip1.huaweicloudwaf.com', 987, 3456],
    ['appcu.jianguoyun.com', 23456, 23333],
    ['dw-online.ksosoft.com', 613, 22000],
    ['shuc-pc-hunt.ksord.com', 880, 4776],
    ['p2p-hkg1.discovery.steamserver.net', 512, 2048],
    ['其它', 1000000, 2000000],
  ];
  return { cli: [['aa:bb:cc:11:22:33', 12_345_678, 234_567_890]], dom: doms, sum: [4_456_789, 125_456_789] };
}

/* ================================================================ 视图：日志 -- */
/* ================================================================ 视图：关于 -- */
/* 端口转发规则编辑器：2.08 起嵌在「端口转发」高级分组里，仅在 PORTFWD_ENABLE=1 时显示。 */
function portfwdEditor() {
  const d = S.dev;
  if (!d) return nothing;
  return html`
    <div class="pf-editor">
      ${d.pf.length
        ? d.pf.map((r) => html`
            <div class="row">
              <div style="flex:1;min-width:0">
                <div class="mono">${r[1]} ${r[2]} → ${r[3]}:${r[4]}</div>
                <div class="small muted">${t(`第 ${r[0]} 条`)}</div>
              </div>
              <md-text-button @click=${() => devAct('pfdel', r[0])}>删除</md-text-button>
            </div>`)
        : html`<p class="small muted" style="margin:0">还没有规则。</p>`}
      <div class="sep"></div>
      <div class="row" style="gap:8px">
        ${['tcp', 'udp'].map((p) => html`
          <md-filter-chip label=${p.toUpperCase()} ?selected=${S.pfProto === p}
            @click=${() => { S.pfProto = p; paint(); }}></md-filter-chip>`)}
      </div>
      <div class="row" style="gap:8px;flex-wrap:wrap">
        <md-outlined-text-field style="flex:1 1 120px" label="手机端口" type="text" .value=${S.pf.lport}
          @input=${(e) => { S.pf.lport = e.target.value; }}></md-outlined-text-field>
        <md-outlined-text-field style="flex:1 1 160px" label="目标 IP" type="text" .value=${S.pf.dip}
          @input=${(e) => { S.pf.dip = e.target.value; }}></md-outlined-text-field>
        <md-outlined-text-field style="flex:1 1 120px" label="目标端口" type="text" .value=${S.pf.dport}
          @input=${(e) => { S.pf.dport = e.target.value; }}></md-outlined-text-field>
      </div>
      <md-filled-button @click=${pfAdd}>${ic('add', 18, 'icon')}添加规则</md-filled-button>
    </div>`;
}

function statsCard() {
  const d = S.dev;
  if (!d) return nothing;
  const rows = (d.stats || []).slice().sort((a, b) => (a[0] < b[0] ? 1 : -1));
  return html`
    <div class="card">
      <div class="card-head"><h2>${ic('memory', 20)}${t('耗电统计')}</h2><span class="sub">${t(`最近 ${rows.length} 天`)}</span></div>
      ${rows.length
        ? rows.map((r) => html`
            ${kvRow(html`<span class="mono">${r[0]}</span>`,
              html`${t(`${fmtDur(r[1])} · ${num(r[2], 0)} 次 · 峰值 ${num(r[3], 0)} 台`)}<br>
                   <span class="small muted">${t(`${num(r[4], 0).toFixed(1)} mAh · 最高 ${num(r[5], 0).toFixed(1)}℃`)}</span>`)}`)
        : html`<p class="small muted" style="margin:0">还没有数据。</p>`}
      <md-text-button style="--md-text-button-label-text-color:var(--md-sys-color-error)"
        @click=${() => devAct('statsreset')}>清空统计</md-text-button>
    </div>`;
}

async function openExt(url) {
  if (!inManager || A.isDemo()) return snack(A.isDemo() ? '展示模式，不执行' : '预览模式，不执行');
  const r = await A.apiRaw('open', url);
  if (r.code !== 0 || /^ERR/.test(String(r.out || ''))) {
    snack('打不开浏览器，链接已复制');
    try { await navigator.clipboard.writeText(url); } catch { /* ignore */ }
  }
}

function aboutView() {
  const a = S.about || {};
  const lines = String(S.logText || '').split('\n').filter((x) => x !== '');
  const tail = lines.slice(-20);
  const short = repoShort(a);
  const repo = a.repo || '';
  const ext = (url, icon, label) => html`
    <md-text-button @click=${() => openExt(url)}>${ic(icon, 18, 'icon')}${t(label)}</md-text-button>`;

  return html`
    <div class="card hero">
      <div class="card-head"><h2>${ic('info', 20)}${t('关于')}</h2>${badge(a.version ? 'ok' : '', a.version || '')}</div>
      <div class="big">${a.name || 'Kioku Hotspot'}</div>
      <p class="small muted" style="margin:0">${a.tagline || 'An Auto Hotspot Trigger.'}</p>
      ${kvRow(t('作者'), html`<span class="mono">${a.author || '—'}</span>`)}
      ${kvRow(t('版本'), html`<span class="mono">${a.version || '—'}</span>`)}
    </div>

    <div class="card">
      <div class="card-head"><h2>${t('链接')}</h2><span class="sub">${short || ''}</span></div>
      ${repo
        ? html`<div class="row row-wrap" style="gap:8px">
            ${ext(repo, 'info', '项目主页')}
            ${ext(repo + '/tree/main/docs', 'terminal', '文档')}
            ${ext(repo + '/blob/main/LICENSE', 'shield', '许可证')}
          </div>
          <p class="small muted" style="margin:0;word-break:break-all;user-select:text">${repo}</p>`
        : html`<p class="small muted" style="margin:0">未读到仓库地址。</p>`}
    </div>

    ${statsCard()}
    ${netDomains()}

    ${S.logFull ? logView() : html`
      <div class="card">
        <div class="card-head"><h2>${ic('terminal', 20)}${t('运行日志')}</h2><span class="sub">${t('最近 20 行')}</span></div>
        <div class="log-box"><pre>${tail.length
          ? tail.map((l) => html`<span class=${logCls(l)}>${t(l)}</span>\n`)
          : html`<span class="small muted">${t('暂无日志')}</span>`}</pre></div>
        <div class="row" style="flex-wrap:wrap">
          <md-filled-tonal-button @click=${refreshLog}>${ic('refresh', 18, 'icon')}${t('刷新')}</md-filled-tonal-button>
          <md-text-button @click=${openLogFull}>${t('查看全部')}</md-text-button>
          <md-outlined-button @click=${copyLog}>${ic('copy', 18, 'icon')}${t('复制')}</md-outlined-button>
        </div>
      </div>`}`;
}

/* 归档显示用：优先 mtime；mtime 缺失时从文件名 YYYYmmdd-HHMMSS 还原 */
function logArchiveStamp(a) {
  const m = /^auto_hotspot-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})/.exec(String(a.name || ''));
  const d = a.mtime > 0 ? new Date(a.mtime * 1000) : null;
  if (d && !isNaN(d.getTime())) {
    const p = (x) => String(x).padStart(2, '0');
    return `${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }
  return m ? `${m[2]}-${m[3]} ${m[4]}:${m[5]}` : String(a.name || '');
}
function logArchiveLabel(a) { return `${logArchiveStamp(a)} · ${fmtSize(a.size)}`; }

/* 归档视图也支持「只看错误」：按 api log err 的同一组关键字过滤取回的 400 行 */
function visibleLogLines() {
  let lines = String(S.logText || '').split('\n').filter((x) => x !== '');
  if (S.logArchive && S.logErr) lines = lines.filter((l) => LOG_ERROR_RE.test(l));
  return lines;
}

function openLogFull() {
  S.logFull = true;
  if (!S.logText) refreshLog();
  loadLogArchives();
  paint();
}

function closeLogFull() {
  const wasArchive = !!S.logArchive;
  S.logFull = false;
  S.logArchive = '';
  S.logArchiveErr = false;
  S.logArchiveBusy = false;
  paint();
  if (wasArchive) refreshLog();   // 从归档视图收起时，把摘要卡换回主日志
}

function logView() {
  const lines = visibleLogLines();
  const n = lines.length;
  const arch = S.logArchive;
  const all = S.logArchives || [];
  const archives = all.slice(0, LOG_ARCHIVE_LIMIT);
  const emptyText = arch
    ? (S.logArchiveErr ? '读取归档失败' : (S.logErr ? '暂无日志' : '归档为空'))
    : '暂无日志';
  return html`
    <div class="card" style="gap:12px">
      <div class="card-head">
        <h2>${ic('terminal', 20)}${t('运行日志')}</h2>
        <span class="sub">${arch ? `${t('正在查看归档')} · ${t(`${n} 行`)}` : t(`${n} 行`)}</span>
      </div>
      <div class="row row-wrap" style="gap:8px">
        <md-filter-chip label=${arch ? t(`最近 ${LOG_ARCHIVE_LINES} 行`) : t('最近 160 行')} ?selected=${!S.logErr}
          @click=${() => { S.logErr = false; refreshLog(); }}></md-filter-chip>
        <md-filter-chip label=${t('只看错误')} ?selected=${S.logErr}
          @click=${() => { S.logErr = true; refreshLog(); }}></md-filter-chip>
        <span class="spacer"></span>
        ${arch ? html`
          <md-filled-tonal-button @click=${selectLogLive}>${ic('refresh', 18, 'icon')}${t('返回当前日志')}</md-filled-tonal-button>
        ` : html`
          <span class="row" style="gap:8px;align-items:center">
            <span class="small muted">${t('实时跟随')}</span>
            <md-switch ?selected=${S.logFollow}
              @change=${(e) => setLogFollow(e.target.selected)}></md-switch>
          </span>`}
      </div>
      ${arch ? html`<p class="small muted" style="margin:0">${t('归档')} <span class="mono">${arch}</span>${S.logArchiveErr ? ' · ' + t('读取归档失败') : ''}</p>` : nothing}
      <div class="log-box"><pre>${S.logArchiveBusy
        ? html`<span class="small muted">${t('正在读取…')}</span>`
        : (lines.length
          ? lines.map((l) => html`<span class=${logCls(l)}>${t(l)}</span>\n`)
          : html`<span class="small muted">${t(emptyText)}</span>`)}</pre></div>
      <div class="row" style="flex-wrap:wrap">
        <md-filled-tonal-button @click=${refreshLog}>${ic('refresh', 18, 'icon')}${t('刷新')}</md-filled-tonal-button>
        <md-outlined-button @click=${copyLog}>${ic('copy', 18, 'icon')}${t('复制')}</md-outlined-button>
        <md-text-button @click=${closeLogFull}>${t('收起')}</md-text-button>
      </div>
      <p class="small muted" style="margin:0">${t('来源')} <span class="mono">${arch || '/data/local/tmp/auto_hotspot.log'}</span></p>

      <div class="sep"></div>
      <div class="card-head" style="margin:0">
        <h2>${ic('terminal', 20)}${t('日志归档')}</h2>
        <span class="sub">${t(`${all.length} 个`)}</span>
      </div>
      ${S.logArchivesErr
        ? html`<div class="note warn">${ic('warn', 20)}<div>${t('归档列表读取失败')} <md-text-button @click=${loadLogArchives}>${t('重试')}</md-text-button></div></div>`
        : S.logArchives === null
          ? html`<p class="small muted" style="margin:0">${t('正在读取…')}</p>`
          : all.length
            ? html`
                <div class="row row-wrap" style="gap:8px">
                  <md-filter-chip label=${t('当前日志')} ?selected=${!arch} @click=${selectLogLive}></md-filter-chip>
                  ${archives.map((a) => html`
                    <md-filter-chip label=${logArchiveLabel(a)} ?selected=${arch === a.name} title=${a.name}
                      @click=${() => selectLogArchive(a.name)}></md-filter-chip>`)}
                </div>
                ${all.length > LOG_ARCHIVE_LIMIT
                  ? html`<p class="small muted" style="margin:0">${t(`仅显示最近 ${LOG_ARCHIVE_LIMIT} 个归档`)}</p>`
                  : nothing}`
            : html`<p class="small muted" style="margin:0">${t('暂无日志归档')}</p>`}
    </div>`;
}

async function copyLog() {
  try { await navigator.clipboard.writeText(S.logText || ''); snack('已复制'); }
  catch { snack('复制失败'); }
}

/* ================================================================ 外壳 -- */
function statusSummary() {
  const st = S.st;
  if (!st) return '正在读取…';
  const force = st.force === '1', apUp = st.ap_up === '1', alive = st.alive === '1';
  const lvl = num(st.batt_level, NaN);
  // 逐段过 t()：拉丁语覆盖层是按"整段"命中的，
  // 直接拼中文再整体 tf() 会退回英文
  return `${t(force ? '强制模式' : (apUp ? '热点已开' : '自动待命'))} · ${t('电量')} ${isFinite(lvl) ? lvl + '%' : '?'}` +
         (alive ? ` · PID ${st.pid}` : ` · ${t('守护未运行')}`);
}

let eggTaps = 0;          // 连点标题的次数（彩蛋）

const DEMO_ABOUT = {
  name: 'Kioku Hotspot', tagline: 'An Auto Hotspot Trigger.', author: 'kioku-no-minamo',
  repo: 'https://github.com/kioku-no-minamo/kioku-hotspot', version: '1.30',
  installed: '1796000000', seconds: 138374, sessions: 29, shell_lines: 3496, bundle_kb: 315,
};

async function refreshAbout() {
  if (S.about) return;
  S.about = (inManager && !A.isDemo()) ? parseKV(await A.api('about')) : { ...DEMO_ABOUT };
  paint();
}

async function openEgg() {
  await refreshAbout();
  S.egg = true;
  eggTaps = 0;
  paint();
}

function repoShort(a) {
  const r = String(a && a.repo || '').replace(/\.git$/, '');
  return r ? r.split('/').pop() : '';
}

async function copyRepo() {
  try { await navigator.clipboard.writeText(S.about.repo || ''); snack('已复制'); }
  catch { snack('复制失败'); }
}

/* 配置页底部的「关于」：项目名、版本、作者、仓库都在这里 */
function aboutCard() {
  const a = S.about;
  if (!a) return nothing;
  const short = repoShort(a);
  return html`
    <div class="card outlined">
      <div class="card-head"><h2>${ic('info', 20)}${t('关于')}</h2>
        <span class="sub">${short || ''}</span>
      </div>
      ${kvRow(t('版本'), html`<span class="mono">${a.version || '—'}</span>`)}
      ${kvRow(t('作者'), html`<span class="mono">${a.author || '—'}</span>`)}
      ${a.repo ? html`<p class="small muted" style="margin:0;word-break:break-all;user-select:text">${a.repo}</p>
        <md-text-button @click=${copyRepo}>${ic('copy', 18, 'icon')}${t('复制')}</md-text-button>` : nothing}
    </div>`;
}

function tapTitle() {
  eggTaps += 1;
  if (eggTaps >= 7) { openEgg(); return; }
  if (eggTaps >= 3) snack(t(`还差 ${7 - eggTaps} 次`));
}

function eggCard() {
  if (!S.egg) return nothing;
  const a = S.about || {};
  let day = '—';
  if (a.installed) {
    const d = new Date(+a.installed * 1000);
    day = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
  }
  return html`
    <div class="card">
      <div class="card-head"><h2>${ic('info', 20)}${t('关于')}</h2><span class="sub">${t('你点了 7 下')}</span></div>
      ${kvRow(t('版本'), html`<span class="mono">${a.version || '—'}</span>`)}
      ${kvRow(t('更新于'), day)}
      ${kvRow(t('累计开启'), t(`${fmtDur(a.seconds || 0)} · ${a.sessions || 0} 次`))}
      ${kvRow(t('体量'), t(`shell ${a.shell_lines || 0} 行 · 前端 ${a.bundle_kb || 0} KB`))}
      <p class="small muted" style="margin:0">${t('最初只是不想让手机在口袋里烤腿。')}</p>
      <md-text-button @click=${() => { S.egg = false; paint(); }}>${t('收起')}</md-text-button>
    </div>`;
}

function topBar() {
  const cur = TABS.find((x) => x.id === S.tab);
  return html`
    <header class="top-bar">
      <div class="titles">
        <h1 @click=${tapTitle}>${tf(cur.label)}</h1>
        <p class="sub">${tf(statusSummary())}</p>

      </div>
      <md-icon-button @click=${cycleLang} aria-label="Language">${ic('globe')}</md-icon-button>
      <md-icon-button @click=${cycleTheme} aria-label=${t('外观')}
        >${ic(S.theme === 'auto' ? 'auto' : S.theme === 'light' ? 'light' : 'dark')}</md-icon-button>
      <md-icon-button @click=${onRefresh} aria-label="Refresh">${ic('refresh')}</md-icon-button>
    </header>`;
}

function onRefresh() {
  if (S.tab === 'status') refreshStatus();
  else if (S.tab === 'dev') refreshDev();
  else if (S.tab === 'cfg') loadCfg();
  else if (S.tab === 'conn') refreshConn();
  else { refreshAbout(); refreshLog(); refreshDev(false); loadLogArchives(); }
}

function bottomNav() {
  return html`
    <nav class="bottom-nav" role="tablist">
      ${TABS.map((x) => html`
        <button class="nav-tab ${S.tab === x.id ? 'active' : ''}" role="tab"
          aria-selected=${S.tab === x.id ? 'true' : 'false'}
          @click=${() => switchTab(x.id)}>
          <span class="icon-pill">${ic(x.icon)}</span>
          <span class="label">${tf(x.label)}</span>
        </button>`)}
    </nav>`;
}

function discardEdits() {
  S.edits = {};
  snack('已放弃修改');            // 先给反馈，不然看着像没点动
  // 只靠重新渲染不够：文本框是自定义元素，Lit 走的是 .value
  // 属性绑定，实测真机上点了以后输入框里的字不一定跟着换。整棵树重建最稳，
  // 字段是从 S.cfg 里重新造出来的，一定回到原值。
  const sc = document.querySelector('.page-scroller');
  const top = sc ? sc.scrollTop : 0;
  hardRepaint();
  const sc2 = document.querySelector('.page-scroller');
  if (sc2) sc2.scrollTop = top;
}


function saveBar() {
  if (S.tab !== 'cfg') return nothing;
  const n = Object.keys(S.edits).length;
  const bad = anyInvalid();
  return html`
    <div class="savebar ${n > 0 ? 'show' : ''}">
      <span class="txt">${n > 0 ? t(`已修改 ${n} 项`) : ''}</span>
      <md-text-button @click=${discardEdits}>放弃</md-text-button>
      <md-outlined-button ?disabled=${bad} @click=${() => saveCfg(false)}>保存</md-outlined-button>
      <md-filled-button ?disabled=${bad} @click=${() => saveCfg(true)}>保存并重启</md-filled-button>
    </div>`;
}

function snackBar() {
  if (!snackState) return nothing;
  return html`
    <div class="snackbar-mod snackbar-host">
      <div style="pointer-events:auto;display:flex;align-items:center;gap:8px;max-width:600px;
                  min-height:48px;padding:10px 8px 10px 16px;border-radius:var(--radius-xs);
                  background:var(--md-sys-color-inverse-surface);color:var(--md-sys-color-inverse-on-surface);
                  font-size:14px;line-height:20px;letter-spacing:.25px">
        <span>${snackState.msg}</span>
        ${snackState.action
          ? html`<md-text-button style="--md-text-button-label-text-color:var(--md-sys-color-inverse-primary)"
              @click=${() => { const a = snackState.action; snackState = null; paint(); a.run(); }}>${a0(snackState.action)}</md-text-button>`
          : nothing}
      </div>
    </div>`;
}
const a0 = (a) => (typeof a === 'string' ? a : a.label);

/* ------------------------------------------------------ 连接 / 分流规则 -- */
const ACTIONS = [['block', '拦截'], ['direct', '直连'], ['vpn', 'VPN']];
const PROTOS = [['', '任意'], ['tcp', 'TCP'], ['udp', 'UDP']];

function connRows(raw) {
  if (!raw) return [];
  return String(raw).trim().split('\n').filter(Boolean).map((line) => {
    const f = line.split('\t');
    return {
      id: f[0], start: f[1] || '', last: +(f[2] || 0), src: f[3] || '', sport: f[4] || '',
      host: f[5] || '', dst: f[6] || '', dport: f[7] || '', proto: f[8] || '',
      chain: f[9] || '', rule: f[10] || '', up: +(f[11] || 0), down: +(f[12] || 0), state: f[13] || '',
    };
  });
}

function ruleRows(raw) {
  if (!raw) return [];
  return String(raw).trim().split('\n').filter(Boolean).map((line) => {
    const f = line.split('\t');
    return {
      id: f[0], on: f[1] === '1', action: f[2] || '', domain: f[3] || '', suffix: f[4] || '',
      port: f[5] || '', proto: f[6] || '', note: f[7] || '',
    };
  });
}

/** ISO 时间 → 本地 HH:MM:SS（拿不到就退回原串里的时间部分） */
function stamp(iso) {
  const d = new Date(iso);
  if (isNaN(d.getTime())) return String(iso).slice(11, 19);
  const p = (n) => String(n).padStart(2, '0');
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

/** chat.deepseek.com → deepseek.com；只有两段时返回空（避免和精确域名重复） */
function parentSuffix(host) {
  const p = String(host || '').split('.').filter(Boolean);
  return p.length >= 3 ? p.slice(-2).join('.') : '';
}

async function refreshConn() {
  if (!inManager || A.isDemo()) {
    // 预览 / 展示模式：给一组假数据，方便看列表与表单的样子
    S.conn = demoConn();
    S.rules = S.rules || demoRules();
    paint();
    return;
  }
  const [c, r] = await Promise.all([A.api('conn', 200), A.api('rules')]);
  S.conn = c; S.rules = r;
  paint();
}

async function clearConns() {
  await A.api('connclear');
  S.connSel = null; S.ruleForm = null;
  await refreshConn();
  snack('已清空连接记录');
}

function pickConn(c) {
  const host = c.host && !/^\d+\.\d+\.\d+\.\d+$/.test(c.host) ? c.host : '';
  S.connSel = c;
  S.ruleForm = {
    action: 'block',
    domain: host,
    suffix: parentSuffix(host),
    port: c.dport || '',
    proto: c.proto === 'tcp' || c.proto === 'udp' ? c.proto : '',
    note: host || c.dst || '',
  };
  paint();
}

async function saveRule() {
  const f = S.ruleForm;
  if (!f) return;
  const r = await A.apiRaw('ruleadd', f.action, f.domain, f.suffix, f.port, f.proto, f.note);
  const out = String(r.out || '').trim();
  if (r.code !== 0 || !out || /^ERR/.test(out)) {
    snack(A.lastLine(r.err) || A.lastLine(out) || '保存失败');
    return;
  }
  S.connSel = null; S.ruleForm = null;
  await refreshConn();
  snack('规则已保存，中转会在几秒内重新加载配置');
}

async function delRule(id) {
  await A.api('ruledel', id);
  await refreshConn();
  snack('已删除规则');
}

async function toggleRule(id) {
  await A.api('ruletoggle', id);
  await refreshConn();
}

function matchText(r) {
  const parts = [];
  if (r.domain) parts.push(`domain=${r.domain}`);
  if (r.suffix) parts.push(`suffix=${r.suffix}`);
  if (r.port) parts.push(`port=${r.port}`);
  if (r.proto) parts.push(r.proto);
  return parts.join(' · ');
}

/** 列表顶部的三格概览 */
function connStat(rows) {
  let open = 0, bytes = 0, viaVpn = 0;
  for (const r of rows) {
    if (r.state === 'open') open++;
    bytes += r.up + r.down;
    if (r.chain !== 'cn') viaVpn++;
  }
  return { total: rows.length, open, bytes, viaVpn };
}

function connRow(c) {
  const direct = c.chain === 'cn';
  const open = c.state === 'open';
  const age = Math.max(0, Math.floor(Date.now() / 1000) - (c.last || 0));
  const ago = age < 60 ? `${age}s` : age < 3600 ? `${Math.floor(age / 60)}m` : `${Math.floor(age / 3600)}h`;
  const bytes = (c.up || 0) + (c.down || 0);
  return html`
    <md-list-item type="button" @click=${() => pickConn(c)}>
      <div slot="start" class="status-dot lg ${direct ? 'cn' : 'vpn'} ${open ? '' : 'idle'}">
        ${ic(direct ? 'bolt' : 'shield', 16)}
      </div>
      <div slot="headline" class="mono">${c.host || c.dst}</div>
      <div slot="supporting-text">
        ${ago} · ${c.proto}${c.dport ? ':' + c.dport : ''}${bytes > 0 ? ' · ' + fmtSize(bytes) : ''} · ${direct ? t('直连') : 'VPN'}
      </div>
      <div slot="trailing-supporting-text">${badge(open ? 'ok' : '', t(open ? '进行中' : '已结束'))}</div>
      <md-icon slot="end">${ic('chevron', 18)}</md-icon>
    </md-list-item>`;
}

function rulesCard(rules) {
  const style = {
    block: ['close', 'bad', '拦截'],
    direct: ['bolt', 'cn', '直连'],
    vpn: ['shield', 'vpn', 'VPN'],
  };
  return html`
    <div class="card">
      <div class="card-head">
        <h2>${ic('shield', 20)}${t('分流规则')}</h2>
        <span class="sub">${t(`${rules.length} 条`)}</span>
      </div>
      <p class="small muted" style="margin:0">${t('规则由 sing-box 执行：拦截=拒绝连接，直连=绕过 VPN 走蜂窝，VPN=强制走隧道。顺序按创建先后。')}</p>
      ${rules.length
        ? html`<md-list class="list-flat rule-list">
            ${rules.map((r) => {
              const [icon, cls, label] = style[r.action] || ['info', '', r.action];
              return html`
                <md-list-item>
                  <div slot="start" class="status-dot lg ${cls}">${ic(icon, 16)}</div>
                  <div slot="headline" class="mono">${matchText(r) || t('无条件')}</div>
                  <div slot="supporting-text">
                    ${badge(r.action === 'block' ? 'bad' : 'ok', t(label))}
                    ${r.note ? html`<span class="muted"> ${r.note}</span>` : nothing}
                    ${r.on ? nothing : html`<span class="muted"> · ${t('已停用')}</span>`}
                  </div>
                  <div slot="end" class="row" style="gap:2px">
                    <md-switch ?selected=${r.on} @change=${() => toggleRule(r.id)}></md-switch>
                    <md-icon-button @click=${() => delRule(r.id)} aria-label=${t('删除')}>${ic('delete', 20)}</md-icon-button>
                  </div>
                </md-list-item>`;
            })}
          </md-list>`
        : html`<div class="empty">${ic('shield', 28)}<span>${t('还没有规则')}</span></div>`}
    </div>`;
}

function ruleFormCard() {
  const f = S.ruleForm;
  const src = S.connSel;
  const chip = (val, cur, set, label) => html`
    <md-filter-chip label=${tf(label)} ?selected=${cur === val}
      @click=${() => { set(val); paint(); }}></md-filter-chip>`;
  const preview = matchText({ domain: f.domain, suffix: f.suffix, port: f.port, proto: f.proto });
  const actLabel = (ACTIONS.find((a) => a[0] === f.action) || ['', f.action])[1];
  return html`
    <div class="card">
      <div class="card-head">
        <h2>${ic('shield', 20)}${t('新建分流规则')}</h2>
        <md-icon-button aria-label=${t('取消')}
          @click=${() => { S.ruleForm = null; S.connSel = null; paint(); }}>${ic('close', 20)}</md-icon-button>
      </div>
      ${src
        ? html`<div class="form-src">
            <span class="mono">${src.host || src.dst}</span>
            <span class="sep">·</span><span class="mono">${src.proto}${src.dport ? ':' + src.dport : ''}</span>
            <span class="sep">·</span><span>${src.chain === 'cn' ? t('直连') : 'VPN'}</span>
          </div>`
        : nothing}
      <div class="sect-title">${t('动作')}</div>
      <div class="chips">${ACTIONS.map(([v, label]) => chip(v, f.action, (x) => { f.action = x; }, label))}</div>
      <div class="sect-title">${t('匹配条件（留空表示不限制）')}</div>
      <div class="rule-grid">
        <md-outlined-text-field label=${t('精确域名')} value=${f.domain || ''}
          @input=${(e) => { f.domain = e.target.value; }}></md-outlined-text-field>
        <md-outlined-text-field label=${t('域名后缀')} value=${f.suffix || ''}
          @input=${(e) => { f.suffix = e.target.value; }}></md-outlined-text-field>
        <md-outlined-text-field label=${t('端口')} value=${f.port || ''} placeholder="443,8443"
          @input=${(e) => { f.port = e.target.value; }}></md-outlined-text-field>
      </div>
      <div class="sect-title">${t('协议')}</div>
      <div class="chips">${PROTOS.map(([v, label]) => chip(v, f.proto, (x) => { f.proto = x; }, label))}</div>
      <md-outlined-text-field label=${t('备注')} value=${f.note || ''}
        @input=${(e) => { f.note = e.target.value; }}></md-outlined-text-field>
      <div class="rule-preview">
        <span class="k">${t('将匹配')}</span>
        <span class="mono">${preview || t('无条件')}</span>
        <span class="arrow">→</span>
        <span class="v">${t(actLabel)}</span>
      </div>
      <div class="form-actions">
        <md-text-button @click=${() => { S.ruleForm = null; S.connSel = null; paint(); }}>${t('取消')}</md-text-button>
        <md-filled-button @click=${saveRule}>${t('保存规则')}</md-filled-button>
      </div>
      <p class="small muted" style="margin:0">${t('保存后中转会在几秒内重新加载配置；直连规则需要蜂窝网卡，没有时暂不生效。')}</p>
    </div>`;
}

function connView() {
  const all = connRows(S.conn);
  const rules = ruleRows(S.rules);
  const st = connStat(all);
  const rows = all.filter((r) => (S.connFilter === 'all' ? true : S.connFilter === 'vpn' ? r.chain !== 'cn' : r.chain === 'cn'));
  const shown = S.connAll ? rows : rows.slice(0, CONN_TOP);
  const more = rows.length > CONN_TOP;
  const seg = (v, label) => html`
    <md-outlined-segmented-button label=${tf(label)} ?selected=${S.connFilter === v}
      @click=${() => { S.connFilter = v; S.connAll = false; paint(); }}></md-outlined-segmented-button>`;
  return html`
    <div class="page">
      ${S.ruleForm ? ruleFormCard() : nothing}

      <div class="card hero">
        <div class="row" style="align-items:flex-start">
          <div style="flex:1;min-width:0">
            <div class="cap">${t('连接概况')}</div>
            <div class="big">${st.total}</div>
          </div>
          <div style="display:flex;flex-direction:column;align-items:flex-end;gap:8px">
            <span class="row" style="gap:2px">
              <md-icon-button @click=${refreshConn} aria-label=${t('刷新')}>${ic('refresh', 20)}</md-icon-button>
              <md-icon-button @click=${clearConns} aria-label=${t('清空')}>${ic('delete', 20)}</md-icon-button>
            </span>
          </div>
        </div>
        <div class="hero-grid">
          <div class="hero-cell"><div class="k">${ic('power', 14)}${t('进行中')}</div><div class="v">${st.open}</div></div>
          <div class="hero-cell"><div class="k">${ic('memory', 14)}${t('流量')}</div><div class="v">${fmtSize(st.bytes)}</div></div>
          <div class="hero-cell"><div class="k">${ic('shield', 14)}VPN</div><div class="v">${st.viaVpn}</div></div>
        </div>
      </div>

      <div class="card">
        <div class="card-head">
          <h2>${ic('list', 20)}${t('最近的连接')}</h2>
          <span class="sub">${shown.length} / ${rows.length}</span>
        </div>
        <md-outlined-segmented-button-set>
          ${seg('all', '全部')}${seg('vpn', '仅 VPN')}${seg('cn', '仅直连')}
        </md-outlined-segmented-button-set>
        ${rows.length
          ? html`<md-list class="list-flat conn-list">${shown.map(connRow)}</md-list>`
          : html`<div class="empty">${ic('terminal', 28)}<span>${t('还没有连接记录')}</span></div>`}
        ${more
          ? html`<md-text-button @click=${() => { S.connAll = !S.connAll; paint(); }}>
              ${S.connAll ? t('收起') : t(`展开全部（${rows.length}）`)}
            </md-text-button>`
          : nothing}
      </div>

      ${rulesCard(rules)}
    </div>`;
}

/* ================================================================ 渲染 -- */
const VIEWS = { status: statusView, cfg: cfgView, dev: devView, conn: connView, about: aboutView };

let forceTicker = null;
function ensureForceTicker() {
  const need = S.tab === 'status' && S.st && S.st.force === '1' && Number(S.st.force_until) > 0;
  if (need && !forceTicker) {
    forceTicker = setInterval(() => {
      if (!(S.tab === 'status' && S.st && S.st.force === '1' && Number(S.st.force_until) > 0)) {
        clearInterval(forceTicker); forceTicker = null; return;
      }
      if (Math.floor(Date.now() / 1000) >= Number(S.st.force_until)) { refreshStatus(); return; }
      paint();
    }, 1000);
  } else if (!need && forceTicker) {
    clearInterval(forceTicker); forceTicker = null;
  }
}

function paint() {
  const root = document.getElementById('app');
  // 保存栏展开时要给滚动区多留一段内边距，否则它会把最后一个输入框压住
  const barOpen = S.tab === 'cfg' && Object.keys(S.edits).length > 0;
  render(html`
    <div class="app-root ${barOpen ? 'has-savebar' : ''}">
      ${topBar()}
      <div class="page-scroller"><div class="page ${S.tab === 'cfg' ? 'cfg-page' : ''}">${VIEWS[S.tab]()}${eggCard()}</div></div>
      ${bottomNav()}
      ${saveBar()}
            ${snackBar()}
    </div>`, root);
  // 模板里写死的中文在这儿统一翻（旧版的做法），见 lib/i18n.js
  localizeDom(root);
  ensureForceTicker();
}

/* ================================================================ 预览数据 -- */
/* ------------------------------------------------------- 演示数据（彩蛋） -- */
/* 模块目录里的 demo.conf 能覆盖这里的一切（DEMO_ 开头的 key=value）。
   文件不存在 / 读不到 / 被改坏，都退回下面这套内置默认值——它本身不含真实数据。 */
const DEMO_OVR = {};

function setDemoOverrides(map) {
  for (const k of Object.keys(DEMO_OVR)) delete DEMO_OVR[k];
  Object.assign(DEMO_OVR, map || {});
}

/** 取覆盖值；空串当没设 */
function dv(key, def) {
  const v = DEMO_OVR[key];
  return v === undefined || String(v).trim() === '' ? def : String(v).trim();
}

/** 收集 DEMO_X_1..N，每行按 | 分字段 */
function demoRows(prefix, max = 24) {
  const out = [];
  for (let i = 1; i <= max; i++) {
    const v = DEMO_OVR[`${prefix}_${i}`];
    if (v === undefined || String(v).trim() === '') continue;
    out.push(String(v).split('|').map((s) => s.trim()));
  }
  return out;
}

/** 收集 DEMO_X_1..N 的原始整行（不切字段，给日志/AP 原文用） */
function demoLines(prefix, max = 40) {
  const out = [];
  for (let i = 1; i <= max; i++) {
    const v = DEMO_OVR[`${prefix}_${i}`];
    if (v === undefined || String(v).trim() === '') continue;
    out.push(String(v).trim());
  }
  return out;
}

/** 把 text 里 key=value 的值按 DEMO_<KEY> 覆盖（KEY 转大写） */
function ovr(text) {
  return String(text).split('\n').map((line) => {
    const m = line.match(/^([A-Za-z0-9_]+)=(.*)$/);
    if (!m) return line;
    const v = DEMO_OVR['DEMO_' + m[1].toUpperCase()];
    return v === undefined || String(v).trim() === '' ? line : `${m[1]}=${String(v).trim()}`;
  }).join('\n');
}

function demoStatus() {
    const lat = dv('DEMO_GEO_LAT', '31.230416');
    const lon = dv('DEMO_GEO_LON', '121.473701');
    return ovr([
      'alive=1', 'pid=22886', 'force=0', 'force_until=0', 'force_left=0', 'force_src=',
    'ap_up=' + dv('DEMO_AP_UP', '1'), 'ap=' + dv('DEMO_AP_IFACE', 'ap0'), 'owned=1',
    'clients=' + dv('DEMO_CLIENT_COUNT', '2'),
    'batt_level=' + dv('DEMO_BATT_LEVEL', '75'),
    'batt_status=' + dv('DEMO_BATT_STATUS', 'Charging'),
    'batt_temp=' + dv('DEMO_BATT_TEMP', '31.2'),
    `last_charge=[2026-12-01 18:02:11] ✓ on charger (AC), battery ${dv('DEMO_BATT_LEVEL', '75')}% > 50% (12.3W)`,
    `last_temp=[2026-12-01 18:02:11] ✓ temps: battery ${dv('DEMO_BATT_TEMP', '31.2')}℃ / skin 34.0℃ / die avg 42.0℃ (peak 45.0℃)`,
    `last_geo=[2026-12-01 18:02:11] ✓ location(gps) ${lat},${lon} within 42m`,
    'lastfix=' + Math.floor(Date.now() / 1000 - 90) + ' ' + lat + ' ' + lon,
    'alias_ip=' + dv('DEMO_ALIAS_IP', '192.168.1.1'),
    'poll=' + dv('DEMO_POLL', '30'),
    'now=' + Math.floor(Date.now() / 1000),
    'vpn_iface=' + dv('DEMO_VPN_IFACE', 'tun0'),
    'vpn_rules=' + dv('DEMO_VPN_RULES', '3'),
    'last_act=[2026-12-01 18:01:40] · conditions met, hotspot kept (opened by this script)',
    'cfg_mtime=' + Math.floor(Date.now() / 1000 - 3600),
  ].join('\n'));
}

function demoDev() {
  const now = Math.floor(Date.now() / 1000);
  const cl = demoRows('DEMO_CLIENT', 8);
  const stas = cl.length ? cl : [['aa:bb:cc:11:22:33', '-48', '120'], ['de:ad:be:ef:00:01', '-61', '8']];
  const first = stas[0][0] || 'aa:bb:cc:11:22:33';
  const second = (stas[1] && stas[1][0]) || first;
  return ovr([
    'whitelist=' + dv('DEMO_WHITELIST', '1'), 'portal=1', 'portal_port=8088',
    'max_clients=' + dv('DEMO_MAX_CLIENTS', '0'),
    'ifc=' + dv('DEMO_AP_IFACE', 'ap0'), 'ap_ip=' + dv('DEMO_ALIAS_IP', '192.168.1.1'),
    '#sta', ...stas.map((m) => 'sta=' + [m[0], m[1] || '?', m[2] || '0'].join('|')),
    '#allow', 'allow=' + first,
    '#block', 'block=' + second + '|' + (now + 240),
    '#pause', 'pause=' + second,
    '#portfwd', 'pf=1|tcp|8080|192.168.1.2|80',
    '#stats', 'st=2026-12-01|3600|3|5|120.5|38.2', 'st=2026-11-30|7200|6|4|240.1|39.0',
    '#backup', 'bk=ah_backup_20261201_1800.tar.gz|20480|' + (now - 600),
    '#portal', 'portal_line=状态: 未运行',
  ].join('\n'));
}

function demoConf() {
  const extra = demoRows('DEMO_CFG', 24).map((r) => r.join('='));
  return ovr([
    '# Auto Hotspot 配置', '',
    'HOTSPOT_SSID=' + dv('DEMO_SSID', 'Sunrise-Home'),
    'HOTSPOT_PASSWORD=' + dv('DEMO_PASS', 'sunrise2026'),
    'MIN_BATTERY_LEVEL=' + dv('DEMO_MIN_BATT', '50'),
    'GEO_CENTER_LAT=' + dv('DEMO_GEO_LAT', '31.230416'),
    'GEO_CENTER_LON=' + dv('DEMO_GEO_LON', '121.473701'),
    'GEO_RADIUS_M=' + dv('DEMO_GEO_RADIUS', '200'),
    'POLL_INTERVAL=' + dv('DEMO_POLL', '30'),
    'MAX_BATTERY_TEMP_C=' + dv('DEMO_MAX_BATT_TEMP', '45'),
    'MAX_SKIN_TEMP_C=' + dv('DEMO_MAX_SKIN_TEMP', '55'),
    'MAX_DIE_TEMP_C=' + dv('DEMO_MAX_DIE_TEMP', '90'),
      'VPN_SHARE=' + dv('DEMO_VPN_SHARE', 'auto'),
      'VPN_SHARE_DNS=auto', 'VPN_SHARE_BLOCK_V6=1',
      'SB_UID=0', 'SB_PATH_CHECK=1',
      'FORCE_DURATION_PICKER=' + dv('DEMO_FORCE_PICKER', '1'),
      'FORCE_SCHEDULE_ENABLE=' + dv('DEMO_FORCE_SCHED_ENABLE', '1'),
      'FORCE_SCHEDULE_RANGES=' + dv('DEMO_FORCE_SCHED_RANGES', '22:00-23:30'),
      'PORTFWD_ENABLE=' + dv('DEMO_PORTFWD_ENABLE', '1'),
      ...extra,
  ].join('\n'));
}

/** 3 条连接（列与 tools/connlog.sh list 一致） */
function demoConn() {
  const now = Math.floor(Date.now() / 1000);
  const iso = (ago) => new Date((now - ago) * 1000).toISOString();
  const src = dv('DEMO_ALIAS_IP', '192.168.1.1');
  const custom = demoRows('DEMO_CONN', 12);
  if (custom.length) {
    return custom.map((r, i) => [
      'c' + (i + 1), iso(6 * (i + 1)), now - (i ? 40 : 0), src, String(40000 + i * 137),
      r[0] || '', r[4] || ('203.0.113.' + (10 + i)), r[1] || '443', r[2] || 'tcp',
      r[3] || 'vpn', 'default', 1200 + i * 300, 3400 + i * 800,
      i === 0 ? 'open' : 'closed',
    ].join('\t')).join('\n');
  }
  const rows = [
    ['c1', iso(4), now, src, '7016', 'api.deepseek.com', '112.84.131.227', '443', 'tcp', 'cn', 'builtin cn list', 9047812, 169357, 'open'],
    ['c2', iso(18), now, src, '63698', '', '74.125.21.94', '443', 'udp', 'vpn', 'default', 6148, 5868, 'open'],
    ['c3', iso(120), now - 95, src, '8484', 'activity.windows.com', '4.145.11.36', '443', 'tcp', 'vpn', 'default', 7629, 13365, 'closed'],
  ];
  return rows.map((r) => r.join('\t')).join('\n');
}

/** 2 条规则（列与 rules.tsv 一致；DEMO_RULE_n = action|suffix|port|proto|note） */
function demoRules() {
  const custom = demoRows('DEMO_RULE', 12);
  const rows = custom.length
    ? custom.map((r, i) => ['r' + (i + 1), '1', r[0] || 'block', '', r[1] || '', r[2] || '', r[3] || '', r[4] || ''])
    : [
      ['r1', '1', 'block', '', 'ads.example.com', '', '', 'demo: block one suffix'],
      ['r2', '1', 'direct', '', 'deepseek.com', '443', 'tcp', 'demo: direct deepseek'],
    ];
  return rows.map((r) => r.join('\t')).join('\n');
}

/** AP 参数原文（DEMO_AP_n = 整行原文，给了就整段替换） */
function demoAp() {
  const custom = demoLines('DEMO_AP', 40);
  if (custom.length) return custom.join('\n');
  return [
    'SoftApConfiguration:',
    `  ssid = "${dv('DEMO_SSID', 'Sunrise-Home')}"`,
    '  bssid = ' + dv('DEMO_AP_MAC', '66:49:d5:eb:ee:d4'),
    '  band = ' + dv('DEMO_AP_BAND', '2'),
    '  channel = ' + dv('DEMO_AP_CHANNEL', '6'),
    '  hiddenSsid = false',
    '  securityType = ' + dv('DEMO_AP_SEC', '1'),
    `  passphrase = "${dv('DEMO_PASS', 'sunrise2026')}"`,
    '  maxNumberOfClients = 0',
    '  shutdownTimeoutMillis = 600000',
    '  clientControl = { allowed: [] }',
  ].join('\n');
}

/** 在线客户端原文（DEMO_CLIENT_n = mac|信号|空闲秒） */
function demoClients() {
  const now = Math.floor(Date.now() / 1000);
  const cl = demoRows('DEMO_CLIENT', 8);
  const stas = cl.length ? cl : [['aa:bb:cc:11:22:33', '-48', '120'], ['de:ad:be:ef:00:01', '-61', '8']];
  const lines = ['ifc=' + dv('DEMO_AP_IFACE', 'ap0')];
  stas.forEach((m, i) => {
    lines.push([
      'sta=' + (m[0] || 'aa:bb:cc:11:22:33'), m[1] || '?', m[2] || '0',
      12345678 - i * 1000, 234567890 - i * 1000, 0, 0, 0, 0, 1,
      now - 3600 - i * 100, now - 120 - i * 10, 1700000000 + i, 'true', '',
    ].join('|'));
  });
  return lines.join('\n');
}

/** 日志样例（DEMO_LOG_n = 整行原文） */
function demoLog() {
  const custom = demoLines('DEMO_LOG', 40);
  if (custom.length) return custom.join('\n');
  return [
    '[18:01:40] · conditions met, hotspot kept (opened by this script)',
    '[18:01:41] · hotspot state: off',
    '[18:02:11] ✓ on charger (AC), battery ' + dv('DEMO_BATT_LEVEL', '75') + '% > 50% (12.3W)',
    // 带组件前缀的行：smoke 用它验证 trLog 会剥掉 [vipmap] 再匹配规则
    '[18:02:30] [vipmap] ✓ vip: 192.168.1.2→10.203.100.207(wlan2)',
    '[18:02:52] ✗ skin temp 56.4℃ > 55℃',
    '[18:03:10] · conditions met, hotspot was opened manually, leaving it alone',
  ].join('\n');
}

/** 归档样例（展示模式 / 无管理器预览）：与 logrotate.sh 的命名/格式一致 */
function demoLogArchives() {
  const now = Math.floor(Date.now() / 1000);
  return [
    { name: 'auto_hotspot-20261217-235959-22886.log', size: 148512, mtime: now - 1800 },
    { name: 'auto_hotspot-20261217-210000-21540.log', size: 96320, mtime: now - 14000 },
    { name: 'auto_hotspot-20261216-080000-19001.log', size: 58112, mtime: now - 90000 },
  ];
}
function demoLogArchive(name) {
  return [
    `[12-17 23:59:58] · archived snapshot: ${name}`,
    '[12-17 23:59:59] ✓ on charger (AC), battery 75% > 50% (12.3W)',
    '[12-17 23:59:59] · hotspot state: off',
  ].join('\n');
}

boot();
