/* 纯函数：从原版 index.html 原样抽出，仅把 trNode 换成 i18n 的 t() */
import { t, curLang } from './i18n.js';

export function parseKV(text) {
  const o = {};
  String(text || '').split('\n').forEach(line => {
    const i = line.indexOf('=');
    if (i <= 0) return;
    o[line.slice(0, i).trim()] = line.slice(i + 1).trim();
  });
  return o;
}

export function fmtClock(ts) {
  if (!ts) return '—';
  const d = new Date((+ts) * 1000);
  const p = n => String(n).padStart(2, '0');
  const now = new Date();
  const sameDay = d.toDateString() === now.toDateString();
  return (sameDay ? '' : (d.getMonth() + 1) + '/' + d.getDate() + ' ') + p(d.getHours()) + ':' + p(d.getMinutes());
}

export function fmtAge(sec) {
  sec = Math.max(0, Math.round(sec));
  /* 单位走 DICT：这样“缓存坐标 · 1 天前”这种拼在中间的相对时间也会跟着语言走 */
  if (sec < 60) return sec + t(' 秒前');
  if (sec < 3600) return Math.round(sec / 60) + t(' 分钟前');
  if (sec < 86400) return Math.round(sec / 3600) + t(' 小时前');
  return Math.round(sec / 86400) + t(' 天前');
}

export function haversine(la1, lo1, la2, lo2) {
  const R = 6371000, rad = Math.PI / 180;
  const dLa = (la2 - la1) * rad, dLo = (lo2 - lo1) * rad;
  const a = Math.sin(dLa / 2) * Math.sin(dLa / 2) +
            Math.cos(la1 * rad) * Math.cos(la2 * rad) * Math.sin(dLo / 2) * Math.sin(dLo / 2);
  return 2 * R * Math.asin(Math.sqrt(a));
}

export function verdictOf(line) {
  if (!line) return 'unknown';
  if (line.indexOf('\u2713') >= 0) return 'ok';
  if (line.indexOf('\u2717') >= 0) return 'bad';
  return 'unknown';
}

export function parseFix(raw) {
  const p = String(raw || '').trim().split(/\s+/);
  if (p.length < 3) return null;
  const ts = +p[0], la = +p[1], lo = +p[2];
  if (!isFinite(ts) || !isFinite(la) || !isFinite(lo)) return null;
  return { ts: ts, lat: la, lon: lo };
}

export function vpnSummary(st) {
  if (st.vpn_off === '1') return { text: '已临时关闭', cls: 'bad', note: '重启或点“开启”恢复' };
  const rules = num(st.vpn_rules, 0);
  if (rules > 0) return { text: '已生效', cls: 'ok', note: (st.vpn_iface || '?') + ' · ' + rules + ' 条规则' };
  if (st.vpn_iface) return { text: '待下发', cls: '', note: '检测到 ' + st.vpn_iface };
  return { text: '未启用', cls: '', note: '没有可用的 VPN 接口' };
}

export function parseDev(text) {
  const d = { kv: {}, sta: [], allow: [], block: [], pf: [], stats: [], bk: [], pl: [], pause: [] };
  let sect = 'kv';
  String(text || '').split('\n').forEach(function (line) {
    line = line.replace(/\r/g, '').trim();
    if (!line) return;
    if (line.charAt(0) === '#') { sect = line.slice(1); return; }
    const i = line.indexOf('=');
    if (i <= 0) return;
    const k = line.slice(0, i), v = line.slice(i + 1);
    if (sect === 'kv') d.kv[k] = v;
    else if (sect === 'sta') { const p = v.split('|'); if (p[0]) d.sta.push(p); }
    else if (sect === 'allow') d.allow.push(v.toLowerCase());
    else if (sect === 'block') { const p = v.split('|'); if (p[0]) d.block.push(p); }
    else if (sect === 'portfwd') d.pf.push(v.split('|'));
    else if (sect === 'stats') d.stats.push(v.split('|'));
    else if (sect === 'backup') d.bk.push(v.split('|'));
    else if (sect === 'portal') d.pl.push(v);
    else if (sect === 'pause') d.pause.push(String(v).toLowerCase());
  });
  return d;
}

/**
 * 解析 api.sh `logarchives` 的输出（1.84）：
 *   count=N
 *   archive=<name>|<size>|<mtime_epoch>
 * 只收 logrotate.sh 命名规则的 basename；按 mtime 降序、名称降序（新→旧）。
 * count=0 / 空文本 → []；畸形行忽略（前端不用相信 shell 输出）。
 */
export function parseLogArchives(text) {
  const out = [];
  String(text || '').split('\n').forEach((line) => {
    const m = /^archive=(.+)$/.exec(line.trim());
    if (!m) return;
    const p = m[1].split('|');
    if (p.length !== 3) return;
    const name = p[0];
    if (!/^auto_hotspot-[0-9]{8}-[0-9]{6}[A-Za-z0-9._-]*\.log$/.test(name) || name.indexOf('..') >= 0) return;
    const size = Number(p[1]), mtime = Number(p[2]);
    if (!Number.isFinite(size) || !Number.isFinite(mtime) || size < 0 || mtime < 0) return;
    out.push({ name, size, mtime });
  });
  out.sort((a, b) => (b.mtime - a.mtime) || (a.name < b.name ? 1 : a.name > b.name ? -1 : 0));
  return out;
}

export function fmtDur(sec) {
  sec = Math.max(0, Math.round(+sec || 0));
  const hh = Math.floor(sec / 3600), mm = Math.round((sec % 3600) / 60);
  if (hh) return hh + 'h' + String(mm).padStart(2, '0') + 'm';
  const lg = curLang();
  return lg === 'zh' ? (mm + ' 分钟') : lg === 'ja' ? (mm + ' 分') : (mm + 'm');
}

/** 强制模式倒计时：<1h 显示 MM:SS，超过 1h 显示 H:MM:SS。 */
export function fmtCountdown(sec) {
  let s = Math.max(0, Math.floor(+sec || 0));
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), ss = s % 60;
  const p = (x) => String(x).padStart(2, '0');
  return h > 0 ? `${h}:${p(m)}:${p(ss)}` : `${p(m)}:${p(ss)}`;
}

/** FORCE_SCHEDULE_RANGES 前端校验；返回空串=合法，否则返回 DICT 里的错误文案。 */
export function forceRangesError(raw) {
  const s = String(raw == null ? '' : raw).trim();
  if (!s) return '';
  const parts = s.split(/[,，;；\s]+/).filter(Boolean);
  if (!parts.length) return '';
  for (const part of parts) {
    const m = /^(\d{1,2}):(\d{2})-(\d{1,2}):(\d{2})$/.exec(part);
    if (!m) return '自动开启时段格式不正确';
    const sh = +m[1], sm = +m[2], eh = +m[3], em = +m[4];
    if (sh > 23 || sm > 59 || em > 59) return '自动开启时段格式不正确';
    if (eh > 24 || (eh === 24 && em !== 0)) return '自动开启时段格式不正确';
    if (sh * 60 + sm === eh * 60 + em) return '自动开启时段格式不正确';
  }
  return '';
}

export function fmtSize(n) {
  n = +n || 0;
  if (n >= 1073741824) return (n / 1073741824).toFixed(2) + ' GB';
  if (n >= 1048576) return (n / 1048576).toFixed(1) + ' MB';
  if (n >= 1024) return Math.round(n / 1024) + ' KB';
  return n + ' B';
}

export function devState(mac, d) {
  const m = String(mac).toLowerCase();
  for (let i = 0; i < d.block.length; i++) if (d.block[i][0] === m) return 'blocked';
  if (d.kv.whitelist === '1') return d.allow.indexOf(m) >= 0 ? 'ok' : 'deny';
  return 'ok';
}

export function unquote(raw) {
  const t = String(raw === undefined ? '' : raw).trim();
  if (t.length >= 2 && t[0] === '"' && t[t.length - 1] === '"') return t.slice(1, -1);
  if (t.length >= 2 && t[0] === "'" && t[t.length - 1] === "'") {
    return t.slice(1, -1).replace(/'\\''/g, "'");
  }
  return t;
}

export function parseConfigText(text) {
  const norm = String(text || '').replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  const lines = norm.split('\n');
  const map = {};
  lines.forEach((line, i) => {
    const m = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/.exec(line);
    if (m) map[m[1]] = { idx: i, raw: m[2], val: unquote(m[2]) };
  });
  return { lines: lines, map: map };
}

export function fmtValue(val, origRaw) {
  const wasQuoted = /^\s*["']/.test(origRaw || '');
  // 配置会被 root shell source：必须用 POSIX 单引号，不能让 $/`/\ 在 source 时展开。
  const s = String(val).replace(/[\r\n]+/g, ' ');
  const bare = /^[A-Za-z0-9._:\/+\-]+$/.test(s);
  if (wasQuoted || !bare) return "'" + s.replace(/'/g, "'\\''") + "'";
  return s;
}

export function b64encode(str) {
  const bytes = new TextEncoder().encode(str);
  let bin = '';
  for (let i = 0; i < bytes.length; i += 8192) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
  }
  return btoa(bin);
}

export function logCls(line) {
  if (line.indexOf('\u2713') >= 0) return 'lg-ok';
  if (line.indexOf('\u2717') >= 0 || /ERR|失败/.test(line)) return 'lg-err';
  if (line.indexOf('[vpn]') >= 0) return 'lg-vpn';
  if (line.indexOf('====') >= 0 || line.indexOf('\u00b7') === 0) return 'lg-dim';
  return '';
}

export const stripTs = line => String(line || '').replace(/^\[[^\]]*\]\s*/, '');
export const num = (v, d) => { const n = parseFloat(v); return isFinite(n) ? n : d; };
export const esc = s => String(s === null || s === undefined ? '' : s)
  .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
