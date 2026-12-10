import { Window } from 'happy-dom';
import { readdirSync } from 'node:fs';

const win = new Window({ url: 'http://127.0.0.1:5174/' });
for (const k of Object.getOwnPropertyNames(win)) {
  if (k in globalThis) continue;
  try { const v = win[k]; if (typeof v === 'function' || (v && typeof v === 'object')) Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true }); } catch {}
}
for (const k of ['window','document','customElements','Element','Node','Document','CSSStyleSheet','requestAnimationFrame','getComputedStyle','navigator','Event','CustomEvent','MouseEvent','HTMLElement']) {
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
const td = Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype, 'type');
Object.defineProperty(win.HTMLInputElement.prototype, 'type', { configurable: true, get: td.get, set(v){ if(v!=null) td.set.call(this,v); } });
win.document.body.innerHTML = '<div id="app"></div>';

const CLIENTS = [
  'ifc=wlan2',
  'sta=80:13:16:8d:e3:b6|-30|8|103791031|19642702|81525|26684|1158|0|-37 [-37, -41, 0, 0] dBm|1200.9 MBit/s|1200.9 MBit/s|736|yes|1172.851Mbps',
  'neigh=192.168.1.2|80:13:16:8d:e3:b6',
  'lease=192.168.1.2|80:13:16:8d:e3:b6',
  'vip_forward=0', 'vip_addr=192.168.1.2', 'vip_pc_mac=', 'vipmap='
].join('\n');

const STATUS = [
  'daemon=1','alive=1','pid=1','owned=1','clients=1','poll=30','batt_level=80','batt_status=Charging',
  'batt_temp=33.0','ap=wlan2','ap_up=1','vpn=up','vpn_iface=tun0','vpn_state=','dhcp_dns=1','dhcp_addr=192.168.1.1',
  'dhcp_state=on','vip_forward=0','vip_addr=192.168.1.2','vip_pc_mac=','vip_map=','vip_state=off','vip_target=','vip_maps=0'
].join('\n');
const AVAIL = ['relay=up','relay_alive=1','sb=123','vpn=up','ifaces=wlan2','split=','split_count=0'].join('\n');
const DEV = ['wl=0','portal=0','max_clients=0','blacklist=','whitelist=','paused='].join('\n');
const NET = ['dns=192.168.1.1','dns2=223.5.5.5'].join('\n');
const CONFIG = ['POLL_INTERVAL=30','VIP_FORWARD=0','VIP_ADDR=192.168.1.2','VIP_PC_MAC=','VIP_MAP='].join('\n');

window.ksu = {
  exec(cmd, _opts, cb) {
    const s = String(cmd);
    let out = '';
    if (/api\.sh' 'clients'/.test(s)) out = CLIENTS;
    else if (/api\.sh' 'status'/.test(s)) out = STATUS;
    else if (/api\.sh' 'avail'/.test(s)) out = AVAIL;
    else if (/api\.sh' 'stability'/.test(s)) out = 'health=up\nfailopen=0\n';
    else if (/api\.sh' 'events'/.test(s)) out = '';
    else if (/api\.sh' 'dev'/.test(s)) out = DEV;
    else if (/api\.sh' 'net'/.test(s)) out = NET;
    else if (/api\.sh' 'config'/.test(s)) out = CONFIG;
    else if (/api\.sh' 'log'/.test(s)) out = '';
    else if (/api\.sh' 'about'/.test(s)) out = '';
    else if (/api\.sh' 'wifi'/.test(s)) out = '';
    else if (/api\.sh' 'vipmap'/.test(s)) out = 'OK';
    setTimeout(() => { try { window[cb](0, out, ''); } catch (e) { console.log('cb err', e); } }, 5);
  }
};

process.on('unhandledRejection', (e) => console.log('REJECT:', e?.message ?? e));
const entry = readdirSync('../webroot/assets').find((f) => f.endsWith('.js'));
await import('../webroot/assets/' + entry);
await new Promise((r) => setTimeout(r, 500));

const tabs = document.querySelectorAll('.nav-tab');
console.log('tabs', tabs.length);
tabs[2].click();
await new Promise((r) => setTimeout(r, 500));
console.log('dev cards', document.querySelectorAll('.card').length); console.log('buttons', [...document.querySelectorAll('button,md-filled-tonal-button,md-text-button,md-outlined-button')].map(b=>b.textContent.trim()).filter(Boolean).slice(0,20)); console.log('active', document.querySelector('.nav-tab.active .label')?.textContent); console.log('body', document.body.textContent.replace(/\\s+/g,' ').slice(0,300));
const buttons = [...document.querySelectorAll('button,md-filled-tonal-button,md-text-button,md-outlined-button')];
const view = buttons.find((b) => /查看客户端|View clients|Clients/.test(b.textContent));
console.log('view button', !!view, view?.textContent?.trim());
view?.click();
await new Promise((r) => setTimeout(r, 500));
console.log('rows', document.querySelectorAll('.client-row').length);
console.log('detail before', !!document.querySelector('.client-detail'));
const row = document.querySelector('.client-row');
row?.click();
await new Promise((r) => setTimeout(r, 500));
console.log('row sel', !!document.querySelector('.client-row.sel'));
console.log('detail after', !!document.querySelector('.client-detail'));
console.log('detail text', document.querySelector('.client-detail')?.textContent?.replace(/\s+/g,' ').slice(0, 300));
