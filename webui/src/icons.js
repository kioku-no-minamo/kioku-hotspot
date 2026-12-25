/* 图标：直接用 Google 官方 @material-design-icons/svg 的 filled 版本（离线打包，不拉字体）
   M3 的图标是「实心路径」，不是描边线条——这一条对「像不像 Android」影响巨大。 */

import bolt from '@material-design-icons/svg/filled/bolt.svg?raw';
import tune from '@material-design-icons/svg/filled/tune.svg?raw';
import info from '@material-design-icons/svg/filled/info.svg?raw';
import moreVert from '@material-design-icons/svg/filled/more_vert.svg?raw';
import refresh from '@material-design-icons/svg/filled/refresh.svg?raw';
import check from '@material-design-icons/svg/filled/check.svg?raw';
import close from '@material-design-icons/svg/filled/close.svg?raw';
import chevronRight from '@material-design-icons/svg/filled/chevron_right.svg?raw';
import terminal from '@material-design-icons/svg/filled/terminal.svg?raw';
import shield from '@material-design-icons/svg/filled/shield.svg?raw';
import save from '@material-design-icons/svg/filled/save.svg?raw';
import power from '@material-design-icons/svg/filled/power_settings_new.svg?raw';
import memory from '@material-design-icons/svg/filled/memory.svg?raw';
import play from '@material-design-icons/svg/filled/play_arrow.svg?raw';
import del from '@material-design-icons/svg/filled/delete.svg?raw';
import add from '@material-design-icons/svg/filled/add.svg?raw';
import up from '@material-design-icons/svg/filled/arrow_upward.svg?raw';
import down from '@material-design-icons/svg/filled/arrow_downward.svg?raw';
import warn from '@material-design-icons/svg/filled/warning.svg?raw';
import lock from '@material-design-icons/svg/filled/lock.svg?raw';
import globe from '@material-design-icons/svg/filled/language.svg?raw';
import copy from '@material-design-icons/svg/filled/content_copy.svg?raw';
import list from '@material-design-icons/svg/filled/list.svg?raw';
import dnslocked from '@material-design-icons/svg/filled/dns.svg?raw';
import chart from '@material-design-icons/svg/filled/bar_chart.svg?raw';
import tethering from '@material-design-icons/svg/filled/wifi_tethering.svg?raw';
import battery   from '@material-design-icons/svg/filled/battery_full.svg?raw';
import devicesIco from '@material-design-icons/svg/filled/devices.svg?raw';
import pauseIco from '@material-design-icons/svg/filled/pause.svg?raw';
import qrIco from '@material-design-icons/svg/filled/qr_code_2.svg?raw';
import lightIco from '@material-design-icons/svg/filled/light_mode.svg?raw';
import darkIco from '@material-design-icons/svg/filled/dark_mode.svg?raw';
import autoIco from '@material-design-icons/svg/filled/brightness_auto.svg?raw';
import timerIco from '@material-design-icons/svg/filled/schedule.svg?raw';

const GLYPHS = {
  bolt, tune, info, more: moreVert, refresh, check, close,
  chevron: chevronRight, terminal, shield, save, power, memory,
  play, delete: del, add, up, down, warn, lock, globe, copy, list, dns: dnslocked, chart,
  tethering, battery, devices: devicesIco, pause: pauseIco, qr: qrIco,
  light: lightIco, dark: darkIco, auto: autoIco,
  timer: timerIco,
};

/** 从完整 svg 里取出内部路径 */
const inner = (svg) => svg.replace(/^[\s\S]*?<svg[^>]*>/, '').replace(/<\/svg>\s*$/, '');

export function mountIcons() {
  const symbols = Object.entries(GLYPHS)
    .map(([name, svg]) => `<symbol id="i-${name}" viewBox="0 0 24 24">${inner(svg)}</symbol>`)
    .join('');
  const host = document.createElement('div');
  host.innerHTML = `<svg xmlns="http://www.w3.org/2000/svg" style="position:absolute;width:0;height:0;overflow:hidden" aria-hidden="true"><defs>${symbols}</defs></svg>`;
  document.body.prepend(host.firstElementChild);
}

/** <md-icon><svg><use/></svg></md-icon>；slot 用于按钮的 slot="icon" */
export function icon(name, size = 24, slot = '') {
  const s = slot ? ` slot="${slot}"` : '';
  return `<md-icon${s} aria-hidden="true"><svg viewBox="0 0 24 24" style="width:${size}px;height:${size}px"><use href="#i-${name}"></use></svg></md-icon>`;
}
