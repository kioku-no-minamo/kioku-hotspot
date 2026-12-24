# 版本记录归档（中文，截至 1.75）

> 2026-12-24 从 `README.zh.md` 移出的旧版记录，原样保留。中文版此后未逐版同步；2.04–2.06 的中文摘要见 [README.zh.md](../README.zh.md)，完整英文记录见 [docs/CHANGELOG.md](CHANGELOG.md)。


| 版本 | 变更 |
| :--- | :--- |
| 1.75 | **连接记录 + 一键分流规则**：新增「连接」页，按时间倒序列出最近的连接（域名 / 端口 / 协议 / 出口 / 字节，来源是 sing-box 的 Clash API——客户端流量本来就穿过中转，所以能拿到嗅探到的域名，短连接也不会漏）。点一条即可生成规则（拦截 / 直连 / 强制 VPN），按域名、后缀、端口、协议匹配；规则存进 `rules.tsv`，编译进 sing-box 且排在内置直连库之前——所以 block 优先于直连库，vpn 也能把域名拉回隧道。**展示模式**：只在高级里出现的开关，打开后暂停模块全部功能、界面数据全换成演示值（域名、设备、日志、坐标都不来自本机），不写 `config.conf`，模块重启自动关闭；可选的 `demo.conf` 能自定义这些演示数据。**管道卫生**：约 75 处 `cmd | grep -q` 全部改成 `case` 匹配——4 KB 的 dnsmasq 命令行曾把 stabilityd 的探测循环卡死、健康文件不再更新、客户端被永久钉在直连上（就是"电脑打不开 YouTube、手机正常"那次）；现在过期的 fail-open 标记会被忽略，smoke 也会拦住重新引入的管道。**宽屏适配**：≥600 px 时底栏变左侧导航栏，内容在 900 px 以上加宽，真平板上的配置页走双列 |
| 1.74 | **不再自己把自己弄断**：路径自检失败时（例如上游 VPN 正在重连），`vpnshare` 每 37 秒重下发一次规则——8 分钟里 36 次，每轮都把 `20500`/`20400` 撤掉重装。现在只保留规则并记一行日志：sing-box 中转接管后，重装 `20500` 救不回一个本来就不在的隧道。**开机不再刷屏**：`PATH` 被设为空串会让 `date` 和 `setsid` 一起消失，监督进程起不来了还每秒重试（一次 289 行）；启动链脚本现在显式设置 `PATH`，重拉退避到每分钟一行，`setsid` 缺失时退化为直接后台启动 |
| 1.73 | **固定入口不再抖动**：一次 `ip neigh` 查不到就会把整个 VIP 拆掉再重建（2.4 小时 36 次，表现为 `192.168.1.2` 偶发不通）；新增 `VIP_LOST_CONFIRM=3`，连续三次查不到才撤，重复下发压成一行日志。**日志全部英文化**：其余 9 个脚本的 70 条中文日志改为英文，并补 76 条 `LOG_RULES`（中/日）让中文界面照常可读；`trLog` 先剥 `[组件名]` 再匹配；轮转改为按大小（`LOG_MAX_KB` / `LOG_KEEP_LINES`），因为踩过开机时钟错乱把几个月前的行留在文件里 |
| 1.72 | **定位缓存修复**：GetLoc 12 小时内缓存立即返回，不再阻塞；api loc 写回 lastfix 并记录成功日志 |
| 1.71 | **客户端详情默认折叠**：重开客户端面板清空选中；点击客户端展开，再点同一客户端收起 |
| 1.70 | **M3 客户端详情**：在线列表和详情都改用 `md-outlined-card` + `md-list`/`md-list-item`；详情字段不再用自定义键值行 |
| 1.69 | **客户端列表 M3 + 别名恢复**：去掉重复详情，改用 `md-list`/`md-list-item`；AP 出现时把 `192.168.1.1` 从 `rndis0` 迁回 `wlan2`，USB-only 才保留 USB |
| 1.68 | **在线设备详情**：设备页点击客户端，查看基本信息/详细信息/统计信息（IP、信号、速率、字节、包、重试、连接时间），并可在同一面板按 MAC 设置或移除 VIP 固定入口 |
| 1.67 | **VIP 保护**：VIP 与目标当前 IP 相同时跳过映射（例如 PC 仍是静态 192.168.1.2），避免手机和 PC 同时占用同一地址 |
| 1.66 | **VIP 固定入口（默认关闭）**：`VIP_FORWARD=0`；手机拥有 VIP（默认 192.168.1.2），把手机自身和局域网发往 VIP 的包 DNAT 到电脑当前 DHCP 地址；`VIP_MAP` 提供 MAC→VIP 固定入口。关闭时不写规则，不碰 .1/DNS/20450 |
| 1.65 | **单写者稳定化**：5353 唯一所有者是 netmon（stabilityd 只请求它重启）；20450/2001 唯一所有者是 tunshare（stabilityd 只写 fail-open 标记，由 tunshare 暂停/清理）。DHCP 增加备用 DNS 223.5.5.5。需重启一次加载新守护 |
| 1.64 | **DNS 监听健康**：`dns_alive`/`dns5353_alive` 不只看 PID/cmdline，还检查 5353 是否真的绑定；进程活着但没监听会被重启。补 1.63 的重复实例清理 |
| 1.63 | **DNS 重复实例修复**：5353 只保留一个 dnsmasq，优先保留 netmon 的分流实例，杀掉可能还指向已断开 Astrill DNS 的旧直补实例；修复 VPN 断开后客户端 DNS 随机超时 |
| 1.62 | **DHCP DNS 下发**：`DHCP_DNS=1` 通过 Android tether DNS / DHCP option 6 下发 `DHCP_DNS_ADDR`（默认 192.168.1.1）；53 DNAT 保留兜底；USB-only 同样生效；WebUI 增加开关和状态行 |
| 1.61 | **PC/DeepSeek 分流修复**：dnsmasq 对国内后缀（`deepseek.com` 等）改用 223.5.5.5；sb0 中转补 MSS 压制（MTU 1340）；探测超时 5 秒、连续失败 2 次、fail-open 延迟 10 秒，避免慢速 Astrill 被误判死亡；清理重复 5353 resolver |
| 1.60 | **审计后续修复**：USB-only 的 DNS/LAN 路径（USB 加别名、DNS 代理重绑）、daemon/tunshare 原子锁、service 级 daemon 父监督、健康时 2 秒自适应轮询、sing-box Clash API 检查、MAC/IP/端口校验与安全追加、portal nc 退避、WebUI 实时日志/忙状态遮罩、文档与示例同步 |
| 1.59 | **审计加固**：修复地理围栏 `live` 死分支和全新安装缺 `config.conf`；无 VPN（absent）不再每秒撤/加 20450；自动识别 tun/wg/ppp/tap；只管理本模块的 sing-box；AP 地址变化时重建 DNS；重启/卸载顺序修正；WebUI 确认框和配置 shell 转义 |
| 1.58 | **耗电热修**：5354 蜂窝 DNS 的 dnsmasq 2.51 会因 stdin EOF 100% CPU 空转。现改为写端常开的 FIFO（与 netmon 5353 相同），并加 3 秒 CPU 看门狗；空转会重启并记录 `dns_cell_spin` |
| 1.57 | **P2**：新增 `PROXY_RESTART_ON_STALE`，VPN 数据面假死时可强制重启代理应用（默认关，需填 `PROXY_PKG`）；stabilityd 记录健康/fail-open/DNS/代理重启事件，WebUI 增加「稳定性」卡显示最近事件 |
| 1.56 | **P1 加固**：1 秒父监督看护 stabilityd 自身；`ip monitor link` 在接口消失时立即撤对应 `20450`；`tools/stability-test.sh --yes` 做故障注入门禁（sing-box / tunshare / dnsmasq / stabilityd / 父监督），当前 9/9 |
| 1.55 | **快速稳定性守护**：独立的 1 秒级 `stabilityd` 监控 tunshare / sing-box / sb0 / dnsmasq 和 VPN 数据面；探测失败约 1–4 秒内撤规则、客户端回直连；常驻 5354 蜂窝 DNS 备用实例，用顶层 DNAT 原子切换，DNS 代理挂掉不再黑洞。附 sing-box / tunshare / dnsmasq 故障注入结果 |
| 1.54 | **VPN 数据面探测与 fail-open**：通过 tun0 做真实 HTTP 探测，识别“接口在、包全丢”的假死；连续 2 次失败自动撤 `20450`、客户端回直连，并把热点 DNS 切到蜂窝兜底（`VPN_SHARE_DNS_FALLBACK`，配 `12550` 规则），恢复后自动切回。`VPN_SHARE_DNS=auto` 跟随隧道 DNS，不再写死公共 DNS |
| 1.53 | **代理应用保活（默认关闭）**：手动填写一个已安装包名，模块加 Doze 白名单、`RUN_ANY_IN_BACKGROUND`/`WAKE_LOCK`、降低代理进程 oom 优先级；另有独立开关可在进程消失后尝试拉起。**不禁用任何厂商清理服务**，只给设置指引，并在关闭时还原模块改过的项 |
| 1.52 | **内置国内域名库**：模块自带 `conf/cn-domains.txt`（约 185 个常用国内后缀 + `cn` 全域），与 `SPLIT_DIRECT` 合并去重后渲染成 sing-box `domain_suffix`；`SPLIT_CN_LIST=1` 启用，`SPLIT_CN_LIST_FILE` 可换自定义库；配置/文件变化约 2 秒内生效 |
| 1.51 | **可用性（P0+P1）**：默认关掉 Android SoftAP 的 10 分钟空闲超时；模块持有的热点消失会自动重开；USB 中转不再依赖热点/别名，`wlan2` 掉了 `rndis0` 照常工作；sing-box 退出后约 2 秒内撤规则，tunshare 被杀由守护重新拉起；tunshare 接管时 vpnshare 的 20500 降级为蜂窝直连兜底；WebUI 新增「可用性」卡 |
| 1.50 | **companion APK 补上 INTERNET 权限**，可以降权跑 sing-box（旧 APK 仍会自动回退 root）；状态页修复：邻居表补 i18n、「收起客户端」现在真的能收起、AP 配置按钮也能收起 |
| 1.49 | **1.48 事故修复**：非 root 的 `SB_UID` 若无法开 socket（companion APK 没有 INTERNET 权限），现在会自动回退 root，并先清掉已下发的规则，不再让客户端指向一个没有 sing-box 的 `sb0`；netmon 会重启运行中开始空转的 DNS 代理；WebUI 明确提示 companion uid 不能跑 sing-box |
| 1.48 | **域名直连（最小版）**：`SPLIT_DIRECT` 里的域名后缀（如 `deepseek.com`）由 sing-box 绑定蜂窝网卡直连，其余仍走 VPN；列表或蜂窝网卡变化时会自动重渲染配置并重启 sing-box。WebUI：配置 → 热点中转 → 直连域名后缀 |
| 1.47 | **流量统计重写**：字节统一从 conntrack 取，覆盖 Wi-Fi 热点 + USB 网络共享；客户端身份改用 ARP / DHCP 还原（不再依赖只看 Wi-Fi 的 `iw station dump`）；域名优先用 sing-box 的 SNI（本地 Clash API），dnsmasq 表兜底。新增 `NETMON_SNIFF`。升级后旧格式的日统计不再读取，当天数字从零重新累计 |
| 1.46 | **WebUI 大改版**：5 个页签收敛为 4 个（状态 / 配置 / 设备 / 关于），配置页拆「基本 / 高级」，单选控件换成 M3 segmented button，端口转发搬到「配置 → 高级」；判定逻辑未变 |
| 1.44 | **`SB_UID` 运行身份 + 出口自检**：sing-box 可以 root、companion App 的 uid 或手填 uid 运行（`sbwrap` 在降权时保留 `CAP_NET_ADMIN`）；`SB_PATH_CHECK` 每 10 秒检查该 uid 的默认路由是否还在上游 VPN 接口上，不在就暂停共享 |
| 1.43 | **热点中转（sing-box）**：Astrill 4.5.0 会丢弃没有归属 uid 的转发包；客户端流量现在先进 `sb0`（sing-box，gvisor，MTU 1340），由 sing-box 以 uid 0 重新发起后再进 `tun0`。同时加入二进制下载脚本、GPL/第三方声明与 `build-release.sh` |
| 1.42 | **修「电脑/别名网段客户端没 DNS」**：Android 的 `dns_tether` 只监听 `127.0.0.1` 和 AP 主地址，**不监听**模块加的别名 `192.168.1.1`；所以别名网段客户端（如电脑 `192.168.1.2`）的 DNS 只有本模块的代理能应答。据此：① 无论 VPN 是否开启都保留 DNS 代理与 DNAT（撤销了「没 VPN 就撤代理」的错误逻辑）；② 「设备」页流量总开关关闭时**只停采集、不再倒掉代理**；③ 手动 
etmon dns off` 在热点开着时直接拒绝（`NETMON_FORCE_STOP=1` 可强制） |
| 1.41 | **DNS 代理空转自愈**：`dns_start` 起完 1 秒检测 CPU，若仍在空转（dnsmasq 把 stdin 当可读的旧坑）就重建 FIFO 再起一次，避免偶发 100% CPU；顺带把起代理抽成 `dns_spawn()` |
| 1.40 | **统计明细钻取（默认关）**：新增 `NETMON_DETAIL`。开启后，「设备」页按域名列表的**每一行（包括「其它」）都能点开**，列出该域名解析到的 IP —— 或「其它」里未映射的公网 IP —— 各自的上下行字节。默认关闭，开关在 WebUI「配置 → 流量统计」；后端加 
etmon detail dom\|other` 与 `api.sh netdet` |
| 1.39 | **修流量域名统计「其它」爆量**：根因是 `tick_flows` 用 `ap_addr()` 选网段，而它优先返回别名 `192.168.1.1`，于是客户端（`172.24.x`）流量全被漏掉、手机自身流量反被记到 `192.168.1.1` 名下，「其它」一度到 38 GB。现在按「非别名的 AP 地址」取客户端网段，并把本地/私网对端（别名、AP 地址、客户端互访）直接排除；同时 `ct.state` 丢失时不再把整量重复累加（首次见到某流只记基线），避免长连接把数字刷爆；`report` 也跳过私网对端 |
| 1.38 | **流量统计开关改为完全实时**：守护不再缓存 `NETMON`，每轮都调 
etmon.sh`（脚本自己读 `config.conf` 判断是否采集）。于是「设备页总开关」和「配置页流量统计」两个方向都**立即生效、无需重启守护**（之前若守护启动时 `NETMON=0`，重新开启要手动 `ah restart`）。开启时 API 会立刻跑一轮 
etmon tick`，DNS 代理当场恢复 |
| 1.37 | **流量统计总开关搬到设备页**：「设备」页顶部「今日流量」卡右上角新增 `NETMON` 总开关，就地开关流量采集（关闭会立即停 DNS 代理、数字定格），不用再翻到配置页；改动写回 `config.conf` 并自动备份。配置页的「流量统计」卡保留 |
| 1.36 | **配置页继续补全 + CLI + 修复**：WebUI「配置」新增三张卡 —— **飞行模式守护**（7 项）、**流量统计**（`NETMON` 四个键）、**热点 MAC**（`PHONE_AP_MAC_STABLE` / `PHONE_AP_MAC`），并在「热点走 VPN」补上 `VPN_SHARE_DOH_IPS`。CLI 新增 `ah vpn usb on|off`（改 `config.conf` 并立即重下发，不用手改）。**修复**：
etmon dns off` 之前按端口整片删 `DNAT`，会把 vpnshare 带 `-m comment` 的 DNS 劫持规则一并删掉（客户端 DNS 黑洞）；现在只删自己插的、无注释的规则 |
| 1.35 | **WebUI 补齐新配置**：把 1.26 之后新增、但界面里一直缺的开关补进「配置 → 热点走 VPN」——`VPN_SHARE_USB`（USB 网络共享是否一起走 VPN）、`VPN_SHARE_LAN_SELF`（手机能否访问热点内设备）、`VPN_SHARE_BLOCK_DOH`（是否拦截客户端 DoH）；三档开关直接切，不用再手改 config.conf。三语 + 拉丁语，冒烟无中文残留 |
| 1.34 | **DNS 代理收尸 + 手工软 AP 兜底**：热点关闭时，DNS 代理（两条 `DNAT` 规则 + 背后的 `dnsmasq`）现在按**目标端口**收掉，而不是按接口名 —— 旧写法先取 `ap_iface`，`wlan2` 一消失就永远匹配不上，规则与进程会残留到下次开机。现在 `disable_hotspot` 当场调 
etmon dns off`，`NETMON` 关掉时也清理。VPN 状态文件里的上游 DNS 改为严格校验：空/`auto` → `127.0.0.1`，但任何非合法 IPv4（路由表号 `1068`、`1.2.3.4:53`、IPv6）都**不代理**并记一行去重日志，而不是把客户端指向一个不存在的服务器；`dnsmasq` 起完复查存活才插规则（规则在而代理死 = 热点里所有客户端 DNS 全挂）。另新增 `tools/diy.sh`：手工软 AP 栈（`iw` + `hostapd` + 系统 `dnsmasq` + `iptables`），不依赖 `system_server`，用于 TetheringManager 与 `cmd wifi` 同时失效的场合；接口名 `ap0`，守护/白名单/门户/别名逻辑原样适用，纯手动、不自启。详见 [14](14-portability.md) 与 [15 §6](15-advanced.md) |
| 1.33 | **固定网关 MAC**：Android 的 SoftAP 默认 `MacRandomizationSetting = 2`（NON_PERSISTENT），每次开热点都会重建 netdev 并掷一枚新的随机 MAC（这台机器连 ifindex 都变）。而别名 `192.168.1.1` 就钉在这张脸上，客户端看到的永远是"网关 IP 的 MAC 变了"，火绒 / 360 于是按 ARP 欺骗报了"网关欺骗"。新增 `tools/apmac.sh`（status / on / off / apply），把 `/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml` 里的值改成 `1`（PERSISTENT），由 `post-fs-data.sh` 在开机早期执行 —— Wi-Fi 服务只在启动时读一次这个文件。写入走"临时文件 + `cat` 覆盖"而不是 `sed -i`，为的是保住属主与 `apex_system_server_data_file` 上下文。运行期兜底 `ap_pin_mac()` 仍会试 `ip link set address`（驱动放行的机型直接生效，这台回 524）。另外：别的接口已有同 /24 地址时跳过别名并记一行日志，否则那才是共享局域网里真的 ARP 欺骗。新增 `PHONE_AP_MAC_STABLE` / `PHONE_AP_MAC`，详见 [11.16](07-troubleshooting.md) |
| 1.31 | **关于卡与文档**：「配置」页底部新增「关于」—— 项目名 `kioku-hotspot`、版本、作者、仓库地址（可一键复制），WebUI 的 `<title>` 也带上了项目名；模块包现在随附 `README.md`（三语）与 `docs/`，装完在模块目录里就能翻文档（之前只有脚本，没有任何说明） |
| 1.30 | **修主题**：①`auto` 之前不跟随系统 —— 管理器注入的 Monet 色是浅色一套，把 `prefers-color-scheme: dark` 的 fallback 盖掉了；现在 auto 在系统深色时强制 `data-theme=dark`，系统浅色则保留 Monet 动态取色，并监听系统切换实时更新。②顶栏那颗按钮原来是**电源图标**，看不出是主题开关——现在按模式显示太阳/月亮/自动。③控制页新增「外观」卡，自动/浅色/深色三档直接点，不用猜按钮 |
| 1.29 | **玩梗：拉丁语界面** —— 语言按钮多一档 `la`（页签变成 Status / Moderatio / Configuratio / Machinae / Acta）。只做了覆盖层（`src/lib/latin.js`，114 条词 + 12 条规则），没覆盖的整句自动回落到英文，所以是「拉丁语 beta」，但**不会夹中文**；smoke 里加了断言：切到拉丁语后所有页面不得有中文残留。**状态页已做到整页拉丁语**（含日志行、相对时间、徽章） |
| 1.28 | **三个常用功能**：①**空闲自动关闭** —— 连续 `IDLE_OFF_MIN` 分钟没有客户端就关热点，拔掉充电器解除（下次插上重新尝试），强制模式也会解除；②**分享二维码** —— 设备页新卡片，扫码直连，密码从 SoftAp 配置文件读（`dumpsys` 里是打码的），中文 SSID 走 UTF-8；③**暂停外网** —— 和「踢人」不同，只断外网保留局域网（独立链 `AH_PAUSE`，白名单关着也生效），设备页每台一个暂停按钮。顺带修：`ap_ip()` 取了运营商 DHCP 地址导致网段判断错、
etmon` 把 VPN 状态文件的路由表号当成 DNS。详见 [15 §7](15-advanced.md) |
| 1.27 | **WebUI 视觉整理**（按 [UI 美化方案](UI-BEAUTIFY-PLAN.md)）：卡片去掉 1px 描边、改纯色阶分层；卡内间距 16→12，再把「标题-内容」收紧 4px，让分组看得出来；字号收成 8 级阶梯（原来卡标题 16 和数值 15 只差 1px，层级是塌的）；数字统一 `tabular-nums`，IP / 百分比 / 字节的右缘不再参差；分隔线降到 55% 透明度不再抢字；hero 三格加图标；条件判定换成 44px 状态圆点 + 两行文本；三处手写的 `cubic-bezier` 收进 `--ease-standard` token。模板里 `font-size` / `padding` / `border-radius` 这类 inline style 全部清零，只剩布局类。随后把输入框从 M3 填充式统一成**描边式**（1px 边框 + 4dp 圆角），配置页、设备页共 6 处 |
| 1.26 | **新增流量统计（并入「设备」页）**：L0 每台客户端的上/下行字节（`iw station dump` 的累计计数，按天求增量，精确）；L1 按域名的近似排行（打开 
f_conntrack_acct` 拿每流字节 + 一台只做记录的 dnsmasq 截获客户端 DNS，把「域名 → IP」和 IP 的字节对齐）。域名级只能是近似：连接复用、QUIC/ECH、CDN 共享 IP。`NETMON` / `NETMON_DNS` 可分别关掉，数据按天存 `/data/local/tmp/ah_net/`，保留 `NETMON_KEEP_DAYS` 天。详见 [15 §6](15-advanced.md) |
| 1.25 | **配置语义：`0` / 留空 = 关掉这一项** —— 电量下限、四个温度上限、围栏半径都可以单独关：关电量=插着电就开；关温度=对应热源不参与判定（不再因为读不到温度误关）；关围栏=**连定位都不取**，室内或飞行模式附近没有 GPS 也照常开热点。判定统一走 `limit_on()`，正数才启用。配置页的说明、状态页的显示（`不限制`）、启动横幅（`geofence off`）、日志译文都跟着改了；热点密码留空 = 无密码（需把安全类型选成 `open`）。详见 [02 §3.1](02-config.md)。附带修复：配置页的提示语和「（秒）/（米）/（个）」这类单位没进词表，英文界面里会中英混杂 —— 提示语整条补进词表，单位改成单独的精确匹配表；冒烟测试的「零中文」断言现在也扫 `label` / `supporting-text` 等属性（之前只看文本节点，这类漏检是看不见的） |
| 1.24 | **修复（WebUI）**：日志页整页显示 `[object Object]` —— 行渲染时把 Lit 的模板对象 `join('\n')` 成字符串了，现在每行独立渲染并按语言翻译；**换语言后静态文案不还原** —— 模板里的静态文字/属性渲染后被改写过，Lit 不会重写它们，切回中文时还留着英文，现改为换语言时整棵树重建；**状态页围栏距离按 (0,0) 算** —— 启动时只读状态没读配置，距离差出上万公里（`12671866 / 200 m`），现在启动即加载 config；日志行带 `[时间]` 前缀时 `LOG_RULES` 匹配不上，已容忍前缀。顺带把「最近 160 行」、强制模式提示等残留文案补进词表。另：配置页「放弃」在真机上状态清了但输入框里的字不跟着换（`md-filled-text-field` 的 `.value` 绑定不生效），改为整树重建并给出「已放弃修改」提示；保存栏也避开软键盘。另修：**收起的保存栏会盖住底栏** —— 它本来就贴在导航条上方，`translateY(110%)` 之后正好落到导航条的位置，底部导航看不见也点不动（切不了页），现在收起时 `visibility:hidden` + `pointer-events:none` |
| 1.23 | 维护版。**修复：WebUI 顶栏被状态栏和前置摄像头挖孔遮挡** —— 1.22 开始请求 `/internal/insets.css`（这一步会把 WebView 切成 edge-to-edge），却只用了 `env(safe-area-inset-top)`，而它在 Android WebView 里恒为 0；现在按「管理器 `--safe-area-inset-*` → `--window-inset-*` → `env()` → 0」取值，并补上左右安全区（横屏时侧边挖孔也不压字），`smoke.mjs` 里加了断言防止改回去。**修复：`ah` 在 `sh` 下不可用** —— AOSP 的 `mkshrc` 有 `alias r='fc -e -'`，而 `tools/ah.sh` 的 helper 恰好叫 `r`，mksh 在解析期就把它展开成 `fc -e -`，于是刷 `fc: history functions not available` 且所有状态值都是空的（`ah` 入口走 bash，所以没受影响）。新增 `tools/package.sh`：按白名单打包，`config.conf` / `clients.allow` / `*.jks` 进包就直接失败。**WebUI 本地化修复**：Lit 重写后大量文案是写死在模板里的，英文/日文界面整页中文——补回旧版「渲染后遍历 DOM 统一翻译」（`localizeDom()`），并把被插值切断的句子整句交给 `t()`，现在英文界面 5 个页面零中文残留（`smoke.mjs` 里有断言）。**修复配置页「放弃」点不动**：`anyInvalid()` 把配置里缺省的键当成格式错误，导致保存栏三个按钮永久禁用，连撤销都点不了；现改为留空即视为「用默认值」且只校验改动过的字段，放弃永不禁用。**桌面应用名跟着系统语言**：新增 `values-zh` / `values-ja`，`values/` 改为英文兜底，快捷方式名也走资源；APK 已重编并安装（换新签名需先卸载旧组件，见 05 §9.3）。文档补上 WebUI 构建链（05 §10）、打包（§11）、以及为什么 `keystore.jks` 不该出现在模块目录（§9.3） |
| 1.22 | **WebUI 用 Lit 重写**（新）：单文件 `webroot/index.html` 换成 Vite + Lit + `@material/web` 应用；源码在 `webui/`，
pm run build:mod` 把带哈希的 bundle 写回 `webroot/`（见 [05 §10](05-build.md)），`webui/smoke.mjs` 可用 happy-dom 无头跑真实产物做回归。**修复**：升级模块时保留 `config.conf`、`clients.allow` 与 `portfwd.conf`，不再被静默重置；VPN 共享对客户端 SYN 打 MSS clamp，绕开隧道 MTU 黑洞 |
| 1.21 | **飞行模式守护**（新）：打开飞行模式即接管——即使处于强制模式也立刻关热点，并关掉 Wi-Fi / 蓝牙 / 移动数据；进入前先快照状态（热点归属 / 强制模式 / 三个射频开关），退出飞行模式后按快照恢复，守护重启也不丢。**修复**：`portal.sh stop()` 幂等化——客户端策略未开启时它每 30 秒往日志写一条 `captive notice page stopped`（占全文件 71 %，把真事件全埋掉）；WebUI 的拼接文案（当前状态、温度阈值、缓存坐标、客户端信号 / 空闲）重新接回 i18n，英/日界面不再夹中文；最后 13 条中文日志清零，并修好 `webroot/api.sh` 仍在匹配 `e35f8ab` 之前中文结论行的问题——状态页的 ✓/✗ 从 1.20 起其实一直是空的（显示 `?`） |
| 1.20 | 日志文本统一为英文（`✓`/`✗`/`⚠`/`·` 符号保留）；`ah status` 修复取不到失败行机身温度的问题；文档三语化（英文 / 简体中文 / 日本語），`README.md` 改为英文默认 |
| 1.15 | **修**：客户端管控只封了 IPv4，被拒设备仍可经热点下发的公网 IPv6 上网 —— `clients.sh` 现在把 `AH_CLIENTS` 链镜像到 `ip6tables`；`clients.sh status` 增加 v4/v6 的 DROP 计数，并修正「`clients.allow` 不存在时误报允许」；WebUI 端口转发表单改成两列网格（原来一行硬塞 5 个元素，窄屏会挤成三行，且分段按钮比输入框矮 16px） |
| 1.14 | WebUI 新增「设备」页，把客户端管控、端口转发、统计、备份全部搬进图形界面（`api.sh dev` / `devact`）；新增**受限提示页**：白名单开启后未授权设备访问 HTTP 会被 DNAT 到 `portal/index.html`（`tools/portal.sh`，toybox 
c`）；白名单默认**关闭** |
| 1.13 | 客户端管控（白名单 / 上限 / 踢人）、LAN 端口转发、按天耗电统计、配置备份恢复，并集成进守护循环；新增 [docs/15](15-advanced.md) |
| 1.12 | 跨 ROM 兼容层：`su <uid>` 能力探测（Magisk 下降级并提示）、`cmd wifi` 能力缓存、温度源 `mType=3` 兜底、SoC 热区白名单扩展（MTK/Exynos/通用簇）；WebUI 活动类依次尝试 KernelSU Next / KernelSU / APatch。新增 [docs/14 移植与兼容](14-portability.md) |
| 1.11 | 修复「深色/浅色切换无效」：`data-theme` 现在会真正覆盖调色板（之前只改了 `color-scheme`），并修正配置未加载完就渲染导致围栏半径/阈值用默认值的问题 |
| 1.10 | 中日英三语：App 资源（含 launcher 名称）、常驻通知文案、模块卡片描述（`override.description`）、WebUI（顶栏语言切换）；新增 `tools/l10n.sh` |
| 1.9 | 通知改为**原生**（自带 App 的 `Notification.Builder`）：显示客户端数与上下行速率；按钮走 App 内 `BroadcastReceiver`，去掉 Termux:API 与 `allow-external-apps` 依赖；通知权限由安装脚本预授权；修复"点图标一闪就退"（`WebUIActivity` 只认 `id`/
ame` 两个 extra，不解析 `kernelsu://`） |
| 1.8 | 桌面图标直开 WebUI（`companion/AutoHotspot.apk`，安装时自动装组件；不再自动弹「添加到主屏幕」）；常驻状态通知（Termux:API）顶替系统热点通知；新增 `tools/ui.sh`、`tools/notify.sh`、`customize.sh`、`uninstall.sh` |
| 1.7 | 新增模块 WebUI（`webroot/`，Material 3）：状态总览与条件 ✓/✗、强制模式开关、VPN 控制、客户端/AP 详情、`config.conf` 图形编辑（按行替换 + `sh -n` 校验 + 自动备份）、日志查看 |
| 1.6 | 新增 `vpnshare.sh`：热点客户端流量 + DNS 走 Android VPN，IPv6 防泄漏，LAN 例外；`ah vpn` 命令行控制；文档 [docs/12](12-vpn-share.md) |
| 1.4 | README 拆分为 `docs/` 多篇；新增排障手册 / 命令速查 / 自检表 |
| 1.3 | 热点改用 TetheringManager；固定别名 `192.168.1.1`；`local_network` 路由 |
| 1.2 | 温度三源阈值 + die 滑动平均；定位 TTL 与最后已知兜底 |
| 1.1 | 判定条件改为"充电中且电量 > 50%" |
| 1.0 | 初版：充电 + 温度 + 围栏 |

