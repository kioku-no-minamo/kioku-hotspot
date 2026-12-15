/* ---------------------------------------------------------------------------
   Lingua Latina —— 玩梗用的覆盖层

   只翻「屏幕上看得到」的词：标签、按钮、状态、卡片标题。
   没收录的字符串会自动回落到英文（见 i18n.js 的 la 分支），
   所以不会出现"拉丁语 + 中文"的怪东西，最多是"拉丁语 + 英语"。
   ------------------------------------------------------------------------- */

/** 中文源文 → 拉丁语（键与 DICT 一致，长句优先） */
export const LATIN = {
  /* 页签 / 顶栏 */
  '状态': 'Status', '控制': 'Moderatio', '配置': 'Configuratio',
  '设备': 'Machinae', '日志': 'Acta',

  /* 通用动作 */
  '刷新': 'Renova', '复制': 'Copia', '保存': 'Serva', '放弃': 'Abice',
  '取消': 'Abnue', '确定': 'Confirma', '删除': 'Dele', '添加': 'Adde',
  '应用': 'Applica', '恢复': 'Restitue', '收起': 'Contrahe',
  '保存并重启': 'Serva et restitue', '重启守护': 'Restitue daemonem',
  '修改配置': 'Muta configurationem', '立即备份': 'Confestim serva',

  /* 状态页 */
  '强制模式': 'Modus coactus', '自动判定': 'Iudicium automaticum',
  '忽略条件': 'Condiciones negligere', '热点已开': 'Locus calidus apertus',
  '待命中': 'Praestolans', '自动待命': 'Praestolans', '守护运行中': 'Daemon currit', '守护未运行': 'Daemon non currit',
  '电量': 'Batteria', '热点': 'Locus calidus', '客户端': 'Clientes',
  '条件判定': 'Iudicium condicionum', '充电 + 电量': 'Chargator + batteria',
  '温度三源': 'Tres fontes temperaturae', '地理围栏': 'Termini geographici',
  '网络与热点': 'Rete et locus calidus', 'AP 接口': 'Interfacies AP',
  '手机地址': 'Inscriptio telephoni', '固定入口': 'Introitus fixus',
  '热点所有权': 'Dominium loci calidi', '手动开启': 'Manu apertus',
  '模块开启': 'A modulo apertus', 'VPN 共享': 'Partitio VPN',
  '最近动作': 'Ultima actio', '查看客户端': 'Ostende clientes',
  '收起客户端': 'Cela clientes', '快捷操作': 'Actiones celeres',
  '强制开热点': 'Aperi locum calidum', '退出强制模式': 'Exi modo coacto',
  '正在读取…': 'Legens…', '当前': 'Nunc',
  '守护只负责保持热点': 'Daemon tantum locum calidum servat',
  '充电 + 电量 + 温度 + 围栏 全满足才开': 'Aperi solum si omnia conveniunt: chargator + batteria + temperaturae + termini',
  '强制模式中：下面是最近一次进入强制模式前的判定，仅供参考。':
    'Modus coactus: iudicia infra ex cursu proxime ante modum coactum sumpta sunt — tantum ad informationem.',
  'UP': 'SURSUM', 'DOWN': 'DEORSUM', '未设置': 'Non statutum',
  '预览模式：数据是示例，操作不会执行。': 'Modus praevius: data exempli gratia, actiones non exsecuntur.',
  '预览模式：数据是示例。': 'Modus praevius: data exempli gratia.',
  ' 秒前': 's abhinc', ' 分钟前': ' min abhinc', ' 小时前': 'h abhinc', ' 天前': 'd abhinc',

  /* 设备 / 流量 */
  '在线设备': 'Machinae conexae', '客户端访问控制': 'Moderatio accessus',
  '白名单与封禁': 'Index et prohibitiones', '端口转发': 'Transmissio portuum',
  '按域名（近似）': 'Per nomen (approx.)', '今日流量': 'Transitus hodiernus',
  '含热点所有客户端，按天重置': 'Omnes clientes, cotidie renovatur',
  '下行': 'Deorsum', '上行': 'Sursum', '允许上网': 'Permissus',
  '已封禁': 'Prohibitus', '未授权': 'Non permissus', '允许': 'Permitte',
  '解封': 'Solve', '踢出': 'Expelle', '添加规则': 'Adde regulam',
  '分享热点': 'Participa locum calidum', '显示二维码': 'Ostende codicem QR',
  '隐藏二维码': 'Cela codicem QR', '暂停外网': 'Siste interrete',
  '恢复外网': 'Redde interrete', '外网已暂停': 'Interrete sistitur',
  '空闲自动关闭': 'Clausio automatica', '耗电统计': 'Sumptus energiae',
  '配置备份': 'Subsidia configurationis', '密码': 'Verbum secretum',
  '监听端口': 'Portus auscultans', '热点接口': 'Interfacies loci calidi',

  /* 配置页 */
  '触发条件': 'Condiciones', '温度上限': 'Limites temperaturae',
  '热点参数': 'Parametra loci calidi', '手机固定地址': 'Inscriptio fixa',
  '行为': 'Mores', '通知': 'Notificationes', '其它（原样保留）': 'Alia (ut sunt)',
  '最低电量': 'Batteria minima', '电池温度': 'Temp. batteriae',
  '机身温度': 'Temp. corporis', '芯片温度（平均）': 'Temp. SoC (media)',
  '芯片瞬时硬上限': 'Limes SoC instans', '滑动窗口': 'Fenestra',
  '窗口样本数': 'Exempla', '圆心纬度': 'Latitudo centri',
  '圆心经度': 'Longitudo centri', '围栏半径': 'Radius termini',
  '安全类型': 'Genus securitatis', '频段': 'Banda', '信道带宽': 'Latitudo canalis',
  '别名 IP': 'IP alternum', '前缀长度': 'Longitudo praefixi',
  '轮询间隔': 'Intervallum', '关闭确认轮数': 'Confirmatio clausionis',
  '自动共享': 'Partitio automatica', '阻断 IPv6 转发': 'Impedi IPv6',
  '还没有改动': 'Nihil mutatum', '还没有数据。': 'Nondum data.',
  '预览模式，不执行': 'Modus praevius, nihil agitur',

  /* 日志 */
  '运行日志': 'Acta cursus', '只看错误': 'Tantum errores',

  /* 彩蛋 */
  '作者': 'Auctor',
  '外观': 'Species', '自动': 'Automaticum', '浅色': 'Clarus', '深色': 'Obscurus',
  '关于': 'De hoc', '你点了 7 下': 'Septies pressisti',
  '版本': 'Versio', '更新于': 'Renovatum', '累计开启': 'Tempus totum',
  '体量': 'Magnitudo',

  /* 连接 / 分流规则 */
  '连接': 'Nexus', '连接概况': 'Summarium nexus',
'厂商数据': 'Data fabricatoris', '信标': 'Signum', '未发现': 'Non inventum', '在范围内': 'In spatio',   'BLE 信标': 'Signum BLE', '启用信标': 'Signum accende', '信标 MAC': 'Signi MAC', 'RSSI 门限': 'Limen RSSI', '信标宽限': 'Mora signi', '每轮扫描时长': 'Tempus explorationis',
  '保存中…': 'Servatur…', '定位中…': 'Locus quaeritur…', '读取客户端…': 'Machinae leguntur…',
  '恢复中…': 'Restituitur…', '开启强制…': 'Modus coactus excitatur…', '添加中…': 'Additur…',
  '退出强制…': 'Modus coactus clauditur…', '移除中…': 'Tollitur…', '正在执行…': 'Exsequitur…',
  '重启守护…': 'Daemon restituitur…', '还没有坐标': 'Nondum locus', '先加载配置页': 'Prius configurationem aperi',
  '已复制地图链接': 'Nexus tabulae descriptus', '（空）': '(vacuum)', '（备份 ': '(copia ',
 '最近的连接': 'Nexus recentes', '分流规则': 'Regulae divisionis',
  '全部': 'Omnes', '仅 VPN': 'Tantum VPN', '仅直连': 'Tantum directa',
  '清空': 'Purga', '刷新': 'Renova', '进行中': 'Apertus', '已结束': 'Clausus',
  '已停用': 'Inactivus', '无条件': 'Sine condicione', '将匹配': 'Conveniet',
  '新建分流规则': 'Nova regula divisionis', '来自连接': 'Ex nexu',
  '动作': 'Actio', '协议': 'Protocollum', '端口': 'Portus', '备注': 'Nota',
  '精确域名': 'Dominium exactum', '域名后缀': 'Suffixum dominii',
  '保存规则': 'Serva regulam', '拦截': 'Interclude', '直连': 'Directe', '任意': 'Quilibet',
  '匹配条件（留空表示不限制）': 'Condiciones (vacuum = sine limite)',
  '还没有连接记录': 'Nullus nexus adhuc', '还没有规则': 'Nullae regulae adhuc',
  '已清空连接记录': 'Nexus purgati',
  '规则已保存，中转会在几秒内重新加载配置': 'Regula servata, transitus paucis secundis se renovat',
  '已删除规则': 'Regula deleta', '保存失败': 'Servare non potui',
  '按时间倒序；数据来自 sing-box 的 Clash API，只在中转运行时采集。点一条可据此创建分流规则。':
    'Ordine temporis inverso; data ex Clash API sing-box, tantum dum transitus currit. Tange nexum ut regulam crees.',
  '规则由 sing-box 执行：拦截=拒绝连接，直连=绕过 VPN 走蜂窝，VPN=强制走隧道。顺序按创建先后。':
    'Regulae a sing-box exsequuntur: interclude = reice, directe = VPN praeteri per cellulam, VPN = coge cuniculum.',
  '保存后中转会在几秒内重新加载配置；直连规则需要蜂窝网卡，没有时暂不生效。':
    'Post servationem transitus paucis secundis configurat se renovat; regulae directae rete cellulari egent.',

  /* 展示模式 */
  '展示模式': 'Modus ostentationis', '已开启': 'Activus', '已关闭': 'Inactivus',
  '展示模式，不执行': 'Modus ostentationis: non exsequitur',
  '展示模式已开启：模块功能已暂停，界面为演示数据':
    'Modus ostentationis activus: functiones suspensae, data ficta monstrantur',
  '展示模式已关闭：模块已恢复': 'Modus ostentationis inactivus: functiones restitutae',
  '正在切换…': 'Commutatur…', '正在恢复…': 'Restituitur…', '切换失败': 'Commutare non potui',
  '打开后暂停模块的全部功能，界面里所有数据换成演示数据（域名、设备、日志、坐标都不来自本机），适合截图或演示。':
    'Cum activus est, omnes functiones suspenduntur et data ficta monstrantur (dominia, machinae, acta, locus non ex hoc telephono).',
  '本开关不写入 config.conf；模块重启（重启手机或重启守护）会自动关闭并恢复功能。':
    'Hic commutator config.conf non mutat; cum modulus iterum incipit, modus sponte clauditur.',
};

/** 带数字的整句：{1} 这种占位和 RULES 一致 */
export const LATIN_RULES = [
  [/^(\d+) 台$/, '{1} clientes'],
  [/^每 (\d+) 秒一轮$/, 'Singulis {1} secundis'],
  [/^(\d+) 行$/, '{1} versus'],
  [/^(\d+) 条$/, '{1} regulae'],
  [/^最近 (\d+) 天$/, '{1} diebus'],
  [/^第 (\d+) 条$/, 'regula {1}'],
  [/^已修改 (\d+) 项$/, '{1} mutata'],
  [/^下行 (.+) · 上行 (.+)$/, 'Deorsum {1} · Sursum {2}'],
  [/^还差 (\d+) 次$/, 'Adhuc {1}'],
  [/^展开全部（(\d+)）$/, 'Omnia ({1})'],
  [/^(.+) · (\d+) 次$/, '{1} · {2} vicibus'],
  [/^shell (\d+) 行 · 前端 (\d+) KB$/, 'shell {1} versus · UI {2} KB'],
  [/^阈值 电池 (.+)℃ \/ 机身 (.+)℃ \/ 芯片 (.+)℃$/, 'Limites batteria {1}℃ / corpus {2}℃ / SoC {3}℃'],
  [/^缓存坐标 · (.+)$/, 'Locus conditus · {1}'],
  [/^暂无可用定位$/, 'Locus non praesto'],
  [/^温度不限$/, 'Temperaturae: nullus limes'],
  [/^不限制$/, 'Sine limite'],
];

/** 日志行（英文源文）→ 拉丁语；顺序与 i18n 的 LOG_RULES 对齐 */
export const LATIN_LOG = [
  [/^✓ on charger \((.+)\), battery (.+)% > (.+)% \((.+)W\)$/, '✓ in chargatore ({1}), batteria {2}% > {3}% ({4}W)'],
  [/^✓ on charger \((.+)\), battery (.+)% \(no level limit\) \((.+)\)$/, '✓ in chargatore ({1}), batteria {2}% (sine limite) ({3})'],
  [/^✗ battery too low: charging but (.+)% <= (.+)%$/, '✗ batteria parum: in chargatore sed {1}% <= {2}%'],
  [/^✗ no charger connected \(status=(.+)\)$/, '✗ nullus chargator (status={1})'],
  [/^✗ not charging \(status=(.+)\)$/, '✗ non in chargatore (status={1})'],
  [/^✓ fully charged \(status=5\), battery (.+)%$/, '✓ plene charges (status=5), batteria {1}%'],
  [/^✓ temps: battery (.+)℃ \/ skin (.+)℃ \/ die avg (.+)℃ \(peak (.+)℃\)$/, '✓ temperaturae: batteria {1}℃ / corpus {2}℃ / SoC media {3}℃ (apex {4}℃)'],
  [/^✗ battery temp (.+)℃ > (.+)℃$/, '✗ temp. batteriae {1}℃ > {2}℃'],
  [/^✗ skin temp (.+)℃ > (.+)℃$/, '✗ temp. corporis {1}℃ > {2}℃'],
  [/^✗ die temp avg (.+)℃ \(peak (.+)℃\) > (.+)℃$/, '✗ temp. SoC media {1}℃ (apex {2}℃) > {3}℃'],
  [/^✗ die temp spike (.+)℃ > hard limit (.+)℃$/, '✗ temp. SoC instans {1}℃ > limes {2}℃'],
  [/^✓ location\((.+)\) (.+) within (.+)m$/, '✓ locus({1}) {2} intra {3}m'],
  [/^✗ location\((.+)\) (.+) outside (.+)m geofence$/, '✗ locus({1}) {2} extra {3}m'],
  [/^✗ location unavailable: (.*)$/, '✗ locus non praesto: {1}'],
  [/^· force mode \(ignoring charge\/temperature\/location conditions\)$/, '· modus coactus (condiciones neglectae)'],
  [/^· conditions met, hotspot kept \(opened by this script\)$/, '· condiciones impletae, locus calidus servatus (a hoc scripto apertus)'],
  [/^· conditions met, hotspot was opened manually, leaving it alone$/, '· condiciones impletae, locus calidus manu apertus, non tangitur'],
  [/^· hotspot state: opened by this script$/, '· status loci calidi: a scripto apertus'],
  [/^· hotspot state: off$/, '· status loci calidi: clausus'],
  [/^✓ geofence disabled \(GEO_RADIUS_M=(.*)\), location not required$/, '✓ termini geographici inactivi (GEO_RADIUS_M={1}), locus non necessarius'],
  [/^✗ charging but battery level unknown \(no level limit\)$/, '✗ in chargatore sed batteria ignita (sine limite)'],
];
