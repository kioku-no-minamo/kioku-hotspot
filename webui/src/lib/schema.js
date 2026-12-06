export const SCHEMA = [
  { id: 'trig', title: '触发条件', items: [
    { k: 'MIN_BATTERY_LEVEL', label: '最低电量', unit: '%', type: 'int',
      hint: '充电中且电量大于此值才开热点。填 0 或留空 = 不看电量，插着电就开。' }
  ]},
  { id: 'temp', title: '温度上限', items: [
    { k: 'MAX_BATTERY_TEMP_C', label: '电池温度', unit: '℃', type: 'num',
      hint: '填 0 或留空 = 不查电池温度。' },
    { k: 'MAX_SKIN_TEMP_C', label: '机身温度', unit: '℃', type: 'num',
      hint: '取 thermalservice HAL 的 skin，系统第一档热限是 60℃。填 0 或留空 = 不查。' },
    { k: 'MAX_DIE_TEMP_C', label: '芯片温度（平均）', unit: '℃', type: 'num',
      hint: '对滑动平均判定，空闲就有 75~79℃，别设太低。填 0 或留空 = 不查。' },
    { k: 'DIE_HARD_C', label: '芯片瞬时硬上限', unit: '℃', type: 'num',
      hint: '瞬时值一超过立刻关热点，不等平均。填 0 或留空 = 不查。' },
    { k: 'DIE_WIN', label: '滑动窗口', unit: '秒', type: 'int' },
    { k: 'DIE_AVG_N', label: '窗口样本数', unit: '个', type: 'int' }
  ]},
  { id: 'geo', title: '地理围栏', items: [
    { k: 'GEO_CENTER_LAT', label: '圆心纬度', type: 'num' },
    { k: 'GEO_CENTER_LON', label: '圆心经度', type: 'num' },
    { k: 'GEO_RADIUS_M', label: '围栏半径', unit: '米', type: 'int',
      hint: '填 0 或留空 = 不做位置限制，连定位都不会去取。' },
    { k: 'LOC_TTL', label: '热点开着时沿用定位', unit: '秒', type: 'int',
      hint: '防止 STA 断开导致坐标漂移抖动。' },
    { k: 'LOC_FRESH_MAX', label: '定位“新鲜”上限', unit: '秒', type: 'int' },
    { k: 'LOC_FALLBACK_TTL', label: '定位不可用时回退', unit: '秒', type: 'int' },
    { k: 'LOC_LAST_RESORT_TTL', label: '最后兜底时长', unit: '秒', type: 'int',
      hint: '0 = 严格模式：拿不到定位就不开热点。' }
  ]},
  { id: 'ap', title: '热点参数', items: [
    { k: 'HOTSPOT_SSID', label: 'SSID', type: 'text',
      hint: '仅在 TetheringManager 开启失败、回退 cmd wifi 时使用。' },
    { k: 'HOTSPOT_SECURITY', label: '安全类型', type: 'enum',
      options: ['open', 'wpa2', 'wpa3', 'wpa3_transition', 'owe', 'owe_transition'] },
    { k: 'HOTSPOT_PASSWORD', label: '密码', type: 'secret',
      hint: '留空 = 无密码；此时安全类型要选「开放网络」（open）。' },
    { k: 'HOTSPOT_BAND', label: '频段', type: 'enum',
      options: ['2', '5', '6'], labels: ['2.4G', '5G', '6G'] },
    { k: 'HOTSPOT_CHANNEL_FREQ', label: '强制信道频率', unit: 'MHz', type: 'int',
      hint: '留空 = 固件自动选。5745 = ch149。' },
    { k: 'HOTSPOT_CHANNEL_WIDTH', label: '信道带宽', unit: 'MHz', type: 'enum',
      options: ['20', '40', '80', '160'] }
  ]},
  { id: 'addr', title: '手机固定地址', items: [
    { k: 'PHONE_ALIAS_IP', label: '别名 IP', type: 'text',
      hint: '留空 = 不改动。热点开启后加到 AP 接口，电脑可直接访问。' },
    { k: 'PHONE_ALIAS_PREFIX', label: '前缀长度', type: 'int' }
  ]},
  { id: 'beh', title: '行为', items: [
    { k: 'POLL_INTERVAL', label: '轮询间隔', unit: '秒', type: 'int' },
    { k: 'CLOSE_CONFIRM', label: '关闭确认轮数', unit: '轮', type: 'int',
      hint: '非温度类条件连续失败几轮才关热点（防抖动）。' },
    { k: 'IDLE_OFF_MIN', label: '空闲自动关闭', unit: '分钟', type: 'int', def: '0',
      hint: '连续这么久没有客户端就关热点；拔掉充电器后解除。0 = 不启用。' }
  ]},
  { id: 'vpn', title: '热点走 VPN', items: [
    { k: 'VPN_SHARE', label: '自动共享', type: 'enum',
      options: ['auto', 'off'], labels: ['自动', '关闭'] },
    { k: 'VPN_SHARE_IFACE', label: '指定 VPN 接口', type: 'text',
      hint: '留空自动挑。装了多个 VPN 时例如 tun0。' },
    { k: 'VPN_SHARE_DNS', label: 'DNS 劫持目标', type: 'text',
      hint: 'auto / off / 具体 IPv4。off 会有 DNS 泄漏。' },
    { k: 'VPN_SHARE_BLOCK_V6', label: '阻断 IPv6 转发', type: 'bool', def: '1', on: '阻断', off: '放行',
      hint: '防止客户端 v6 绕过 VPN 直接走蜂窝。' },
    { k: 'VPN_SHARE_IDLE_TEARDOWN', label: '隧道消失后等待', unit: '秒', type: 'int' },
    { k: 'VPN_SHARE_USB', label: 'USB 网络共享', type: 'bool', def: '1',
      hint: '手机插 USB 给电脑共享网络时，那台电脑的流量和 DNS 也一起走 VPN（rndis0/usb0/ncm0）。' },
    { k: 'VPN_SHARE_LAN_SELF', label: '手机访问热点设备', type: 'bool', def: '1',
      hint: '让手机自己也能 ping / ssh / 访问热点里的设备。' },
    { k: 'VPN_SHARE_BLOCK_DOH', label: '拦截客户端 DoH', type: 'bool', def: '0',
      hint: 'REJECT 客户端 DoH，逼浏览器回落系统 DNS；把 DoH 钉死的客户端会解析失败，确认能回落再开。' }
  ]},
  { id: 'notify', title: '通知', items: [
    { k: 'NOTIFY', label: '常驻状态通知', type: 'bool', def: '1', on: '开启', off: '关闭',
      hint: '由模块自带 App 发原生通知，显示速率和客户端数；改完重启守护生效。' },
    { k: 'NOTIFY_HIDE_SYSTEM', label: '隐藏系统热点通知', type: 'bool', def: '1', on: '隐藏', off: '保留',
      hint: '每轮把系统那条“个人热点”snooze 掉；卸载即回滚。' }
  ]},
];
