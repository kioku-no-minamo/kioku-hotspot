/* 热点分享二维码：把 SSID / 密码编码成 WIFI: 二维码（离线生成，不联网） */
import qrcode from 'qrcode-generator';

// 这个库默认按 Latin-1 取字节（charCodeAt & 0xff），中文 SSID 会变乱码。
// 它每次 addData 都回头看 qrcode.stringToBytes，所以直接换掉即可。
qrcode.stringToBytes = (s) => Array.from(new TextEncoder().encode(String(s)));

/** WIFI: 载荷里的特殊字符要反斜杠转义 */
const esc = (s) => String(s == null ? '' : s).replace(/([\\;,":])/g, '\\$1');

/** security: 0=open，其余按 WPA 处理（WPA2/WPA3 扫描器都认） */
export function wifiPayload(ssid, pass, security) {
  const open = !pass || String(security) === '0';
  const parts = [`T:${open ? 'nopass' : 'WPA'}`, `S:${esc(ssid)}`];
  if (!open) parts.push(`P:${esc(pass)}`);
  return `WIFI:${parts.join(';')};;`;
}

/** 生成 SVG 字符串（矢量，任意缩放都清晰） */
export function qrSvg(text, cellSize = 4) {
  const qr = qrcode(0, 'M');
  qr.addData(text, 'Byte');
  qr.make();
  return qr.createSvgTag({ cellSize, margin: 0, alt: '', title: '' });
}
