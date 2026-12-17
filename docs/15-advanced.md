# 客户端管控 / 受限提示页 / 端口转发 / 统计 / 备份

> [← 返回 README](../README.md) [← 跨 ROM / 跨设备兼容性](14-portability.md)

---

这些功能**默认都不产生副作用**：客户端管控默认关（知道密码就能连）、端口转发默认没有规则、
统计只是记账；受限提示页虽然有开关，但只有在「白名单开启 + 确实有未授权设备」时才会真的启动。

## 1. 客户端管控（白名单 / 上限 / 踢人）

### 原理

AP 是**路由模式**（非桥接），客户端帧从 AP 接口进来，因此可以用 iptables 的
`-m mac --mac-source` 精确匹配：

```
AH_CLIENTS 链
  ├ -m mac --mac-source <允许的 MAC> -j RETURN   （每个允许的设备一条）
  └ -j DROP                                      （其余全丢）
挂在 INPUT/FORWARD 的「-i <AP接口>」入口
```

被拒设备仍能关联上，但**拿不到 DHCP、也无法转发** → 实际不可用。
`iw station del`（强制 deauth）在本机不被驱动支持，所以采用"封包 + 不给地址"的方案，更稳且无需驱动配合。

**必须同时封 IPv6**（1.15 修复的坑）。热点会把运营商下发的**公网 IPv6**（PD/SLAAC）直接发给客户端，
只挂 `iptables` 时被拒设备照样能走 IPv6 上网。现场表现很有迷惑性：`iptables` 的 DROP 计数一直在涨、
`ping 192.168.1.2` 100% 丢包，电脑却还能刷网页 —— 因为它走的是 `2408:...` 的 v6 地址。

所以 `apply` 会把同一条 `AH_CLIENTS` 链**镜像到 `ip6tables`**（`-m mac` 在 v6 上一样可用）：

```bash
ip6tables -N AH_CLIENTS
ip6tables -A AH_CLIENTS -m mac --mac-source <允许的 MAC> -j RETURN
ip6tables -A AH_CLIENTS -j DROP
ip6tables -I INPUT   1 -i wlan2 -j AH_CLIENTS
ip6tables -I FORWARD 1 -i wlan2 -j AH_CLIENTS
```

被拒设备在 v6 上直接 DROP（v6 的 80 端口没法 DNAT 到 v4 的提示页），浏览器会在几百毫秒内回落 IPv4，
再撞上 `AH_PORTAL` 的 DNAT，所以提示页照常出现。

一条命令自检（会打出两个家族的 DROP 计数）：

```
$ sh tools/clients.sh status
模式: 白名单=开  上限=0  受限页面=开
门户: 状态: 运行中  pid=12345  监听 192.168.43.1:8088
IPv6 封禁: 生效
  v4 DROP: 134 包 / 6884 字节
  v6 DROP: 90 包 / 6480 字节
已连接客户端:
  02:00:00:00:00:01  允许(不在白名单)
```

### 命令

```bash
ah clients                                  # 已连设备 + 策略状态（旧视图）
ah clients status                           # 策略细节：模式/上限/白名单内容/封禁列表
ah clients mode on                          # 开白名单：只放行 clients.allow 里的 MAC
ah clients allow AA:BB:CC:DD:EE:FF          # 加入白名单
ah clients deny  AA:BB:CC:DD:EE:FF          # 移出白名单
ah clients max 3                            # 最多 3 台，超出后新设备被拒（0=不限）
ah clients kick AA:BB:CC:DD:EE:FF 300       # 临时封禁 5 分钟
ah clients unkick AA:BB:CC:DD:EE:FF         # 立即解封
```

白名单文件：`clients.allow`（模块目录，一行一个 MAC，`#` 注释）。

### 注意

- 允许列表 = **已连接设备 ∩ 白名单**；白名单设备接入后，下一轮（≤30s）自动放行
- `mode` / `max` 会**写回 `config.conf`**，重启后仍生效
- 关掉 `mode` 且 `max 0` 且无封禁 → 链会被自动删除，回到完全放行

### 未授权设备的重定向（受限提示页）

`CLIENT_PORTAL=1`（默认）时，白名单一旦开启，**不在白名单里的设备访问任意网页都会被转到一个本地说明页**，
而不是干等超时。页面在 `portal/index.html`，文案可以自己改。

```
未授权设备
  ├ DHCP   udp/67      放行   ← 先得拿到地址，才谈得上显示页面
  ├ DNS    udp/tcp 53  放行   ← 域名能解析，浏览器才会真的发出 HTTP 请求
  ├ HTTP   tcp/80      nat DNAT → AP_IP:8088（提示页）
  ├ 提示页  tcp/8088    放行
  └ 其余                DROP（含 443，见下面的「限制」）
```

实际下发的规则（`tools/clients.sh apply`，只在「白名单开 + 确有被拒设备」时才建）：

```bash
# filter：对每个被拒 MAC 先放行 DHCP / DNS / 提示页端口，其余由链尾 DROP 兜底
iptables -A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:02 -p udp --dport 67 -j RETURN
iptables -A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:02 -p udp --dport 53 -j RETURN
iptables -A AH_CLIENTS -m mac --mac-source 02:00:00:00:00:02 -p tcp --dport 8088 -j RETURN

# nat：访问 80 端口一律转到提示页
iptables -t nat -N AH_PORTAL
iptables -t nat -A AH_PORTAL -m mac --mac-source 02:00:00:00:00:02 -p tcp --dport 80 \
    -j DNAT --to-destination 192.168.43.1:8088
iptables -t nat -I PREROUTING 1 -i wlan2 -j AH_PORTAL
```

提示页由 `tools/portal.sh` 用系统自带的 toybox `nc` 提供（`nc -l -p 8088 -s AP_IP`），
只绑定热点接口，不装 nginx、也不常驻多余进程：

```bash
ah clients portal on       # 开启重定向（写回 CLIENT_PORTAL=1）
ah clients portal off      # 关闭：被拒设备直接断网
sh tools/portal.sh status  # 服务是否在跑、页面多大
```

实测（本机 wlan2 = `192.168.43.1`，连发三次）：

```
$ curl -s -o /dev/null -w '%{http_code} %{size_download} %{content_type}\n' http://192.168.43.1:8088/
200 2413 text/html; charset=utf-8
（三次内容 md5 一致）
```

**限制 / 说明**

- 只拦 **80 端口**。`https://`（443）会被直接丢弃，浏览器表现为转圈/超时 —— 本地页面没法冒充 TLS。
- Android / Windows 的「联网检测」走明文 HTTP（如 `connectivitycheck.gstatic.com/generate_204`），
  被转到我们页面后返回 200 而非 204，系统会弹「此网络需要登录」并允许点开提示页 —— 顺带的好处。
- 关掉白名单（`ah clients mode off`）后 `apply` 发现策略不生效，会自动删链并停服务，不留残规则。

## 2. 端口转发

### 用途

让热点里的设备通过手机的某个端口访问内网另一台设备，例如：
`192.168.1.1:8080` → 电脑的 `192.168.1.2:80`。

### 配置

规则文件 `portfwd.conf`（模块目录）：

```
tcp:8080>192.168.1.2:80
udp:5353>192.168.1.2:53
```

### 命令

```bash
ah portfwd list                                  # 规则 + 实际生效的 DNAT 项
ah portfwd add tcp 8080 192.168.1.2 80           # 空格写法（推荐）
ah portfwd add 'tcp:8080>192.168.1.2:80'         # 单参数写法（必须加引号）
ah portfwd del 1                                 # 删除第 1 条
ah portfwd clear                                 # 清空全部转发
```

> 少了引号会被 shell 把 `>` 当成重定向吃掉，所以推荐空格写法。

### 原理

```
# 2026-12-17 第二轮起：portfwd.sh 不再直接写 iptables，只写 ah_state/portfwd.json 意图，
# 规则由 tools/netctl.sh 统一生成（下面两条是 netctl 实际下发的形状；--comment ahctl-pfwd）：
iptables -t nat -A AHCTL_PFWD -i wlan2 -p tcp --dport 8080 -m comment --comment ahctl-pfwd -j DNAT --to-destination 192.168.1.2:80
iptables -A AHCTL_FWD -d 192.168.1.2/32 -i wlan2 -o wlan2 -p tcp --dport 80 -m comment --comment ahctl-pfwd -j ACCEPT
# AHCTL_FWD 是 filter FORWARD 的 netctl 链；portfwd 的 ACCEPT 放在该链最前。
```

第二条是必需的：`tetherctrl_FORWARD` 末尾有 DROP，wlan2→wlan2 的同口转发需要显式放行。
（现在它排在 `AHCTL_FWD` 最前、但整个钩子在 `AH_PAUSE/AH_CLIENTS` 锚点之后——不会绕过客户端管控。
PREROUTING 中 `AHCTL_PFWD` 在 DNS 劫持之后，53 端口仍归 DNS。）

**旧版**的规则记录在 `/data/local/tmp/ah_portfwd.applied`（无注释规则）；`netctl.sh cleanup-legacy`
会按该文件精确清掉旧规则并删除它（文件已丢则无法识别旧无注释规则）。新状态只在
`ah_state/portfwd.json`（`want/iface/rules`；`want=0`/缺文件 = 无规则）。

## 3. 使用统计

```bash
ah stats            # 最近 7 天
ah stats 30         # 最近 30 天
```

输出示例：

```
日期         开启时长   会话 客户端峰  耗电mAh 最高温
2026-11-29      0h01m      1        0     28.0  36.1℃
```

数据文件：`/data/local/tmp/ah_stats/YYYY-MM-DD.tsv`（字段：秒数 会话 峰值 mAh 最高温）。

| 指标 | 来源与算法 |
| :--- | :--- |
| 开启时长 | 每轮累加实际间隔（≤300s，避免休眠后跳变） |
| 会话数 | 热点 off→on 的次数 |
| 客户端峰值 | 当天同时在线设备数最大值 |
| 耗电 mAh | `dumpsys battery` 的 `Charge counter` 下降量（单次 >20mAh 视为异常读数并跳过） |
| 最高温 | 当天 `skin` 温度峰值 |

清空：`ah stats reset`（或 `sh tools/stats.sh reset`）。

## 4. 一键备份 / 恢复

> 图形界面在 **「配置」页最下面**的「配置备份」卡片（1.26 起从「设备」页搬过去的，
> 备份内容跟设备没关系，放在配置页更顺手）。

```bash
ah backup                       # 备份到 /data/local/tmp/ah_backup_<时间>.tar.gz
ah backup /sdcard/Download/x.tar.gz
ah backup list                  # 列出已有备份
ah restore <备份文件>            # 恢复（恢复前会自动另存当前配置）
ah restart                      # 恢复后重启守护生效
```

包含文件：`config.conf`、`clients.allow`、`portfwd.conf`、`module.prop`，以及 `MANIFEST.txt`（时间/版本/清单）。

安全设计：

- 备份文件权限 `600`
- 恢复时**只接受上述白名单文件名**，压缩包里的其它路径一律忽略
- 恢复前把现有配置拷到 `/data/local/tmp/ah_restore_before_<时间>/`

> ⚠ 备份包含**精确坐标与热点密码**，请勿外发；`.gitignore` 已排除 `*.tar.gz`? （未排除，若要把备份放仓库目录请先加规则）

## 5. WebUI（「设备」页）

上面这些功能都能在 KernelSU 管理器的模块 WebUI 里点，不用敲命令。
打开模块 → 标签栏第 4 个「设备」：

| 卡片 | 能做什么 | 落到的脚本 |
| :--- | :--- | :--- |
| 客户端访问控制 | 白名单开关、受限提示页开关、客户端上限 | `clients.sh mode / portal / max` |
| 在线设备 | 每台的信号与空闲时间、放行、踢出、解封 | `allow / kick / unkick` |
| 白名单与封禁 | 白名单芯片可单个移除；封禁显示剩余时间 | `deny / unkick` |
| 端口转发 | 列规则、删规则、新增（协议 / 手机端口 / 目标 IP / 目标端口） | `portfwd.sh add \| del` |
| 使用统计 | 最近 7 天：时长 / 会话 / 峰值 / 耗电 / 最高温 | `stats.sh report` |
| 配置备份 | 立即备份、从列表里点恢复（带二次确认） | `backup.sh backup \| restore` |

实现方式：WebUI 只调 `webroot/api.sh` 新增的两个子命令，不复制任何判定逻辑。

```bash
sh webroot/api.sh dev              # 分段 KV：#sta #allow #block #portfwd #stats #backup #portal
sh webroot/api.sh devact <动作> …  # whitelist|portal|max|allow|deny|kick|unkick|pfadd|pfdel|backup|restore|statsreset
```

`dev` 输出示例（热点开着、一台设备在线）：

```
ifc=wlan2
whitelist=1
max_clients=0
portal=1
portal_port=8088
ap_ip=192.168.43.1
#sta
sta=02:00:00:00:00:02|-52|1200
#allow
allow=02:00:00:00:00:02
#block
#portfwd
pf=1|tcp|8080|192.168.1.2|80
#stats
st=2026-11-29|471|1|0|104.0|36.09
#backup
bk=ah_backup_20261129_145515.tar.gz|3607|1795935316
#portal
portal_line=状态: 未运行
#end
```

> 白名单**默认是关的**：知道热点密码就能上网，跟以前一样。想「只认自己人」再去 WebUI 里打开开关。

## 6. 流量统计（每客户端 / 按域名近似）

WebUI「设备」页顶部的流量卡片（原来是独立页签，6 个 tab 太挤，已并进设备页），后端是 `tools/netmon.sh`，守护每轮（`POLL_INTERVAL`）调一次 `tick`。

### 两层数据

| 层 | 数据 | 来源 | 精度 |
| :--- | :--- | :--- | :--- |
| L0 | 每台客户端的上/下行字节 | `conntrack` 的 `bytes=`，按天求增量；Wi-Fi 和 USB 共享网段统一处理 | 近似（轮询之间的短连接可能漏） |
| L1 | 域名排行 + 每域名字节 | 优先 sing-box 的 SNI 嗅探（Clash API），退回 dnsmasq 的「域名 → IP」 | **近似** |

> 1.47 起 L0 不再用 `iw station dump`：它只认 Wi-Fi 客户端，USB 客户端永远不在列表里，
> 一换到 USB 统计就整段消失。现在统一按 conntrack 计，客户端 IP 再通过 ARP / DHCP 租约还原成 MAC。

域名列表默认只展开 Top 10，点「展开全部（N）」看剩下的；「设备」页本来就很长，收起后不用滚半天。

为什么 L1 只能是近似：一个 TLS / HTTP2 连接可以承载多个域名，ECH 和 QUIC 在部分场景下不给明文域名，
CDN 还共享 IP。所以它适合回答「今天谁吃得多」，不适合当计费依据。

### L1 是怎么接上的

1. `nf_conntrack_acct` 打开后，`/proc/net/nf_conntrack` 每条流都带 `packets= / bytes=`（两个方向各一份）；
   netmon 在 `tick` 里按 `NETMON_ACCT`（默认 `1`）幂等写入这个 sysctl——只写 `1`、从不写回 `0`，
   重启后内核恢复 ROM 默认，不替别的工具做决定；写不进去（SELinux）只在日志里告警一次；
2. 起一台**只做记录**的 dnsmasq（`/system/bin/dnsmasq`，端口 5353，监听热点网关地址），
   把客户端的 DNS 用 `iptables -t nat` 的 DNAT 引到它，日志里就有 `query/reply`；
3. `tick` 解析日志得到「域名 → IP」，把 conntrack 里按 IP 累加的字节归到域名上；
4. **优先用 sing-box 的 SNI**：`tunshare` 的 sing-box 开了 Clash API（`127.0.0.1:9090`），
   `tick` 拉一次 `/connections`，把 `host` + `destinationIP` 写进 `sb-hosts.tsv`。这个映射比 DNS 反查准，
   客户端用 DoH 时也能覆盖到 SNI 仍是明文的流量；拉不到就自动只用 dnsmasq 的表。

VPN 共享开着时，代理的上游会自动切到 `auto_hotspot.vpn` 里记录的隧道 DNS，避免 DNS 泄漏到蜂窝。

### 命令

```bash
sh tools/netmon.sh status        # 开关 / 记录数 / 代理状态
sh tools/netmon.sh report        # 给 WebUI 的原始输出（#cli / #dom / #sum）
sh tools/netmon.sh dns on|off    # 手动开关域名统计用的代理
sh tools/netmon.sh acct on|off   # 手动开关 nf_conntrack_acct（按流计费）
sh tools/netmon.sh reset         # 清空当天的统计
```

### 配置

| 键 | 默认 | 说明 |
| :--- | :--- | :--- |
| `NETMON` | `1` | 总开关，关掉就完全不采集 |
| `NETMON_DNS` | `1` | 是否做域名级统计（会多一个常驻 dnsmasq） |
| `NETMON_ACCT` | `1` | 是否让 netmon 打开内核 `nf_conntrack_acct`（**L0/L1 的字节都靠它**；只写 1，不写 0） |
| `NETMON_KEEP_DAYS` | `30` | 日文件保留天数 |
| `NETMON_DETAIL` | `0` | `1` = 域名/「其它」行可点开看 IP 明细 |
| `NETMON_SNIFF` | `1` | `1` = 用 sing-box 的 SNI（Clash API）补域名；`0` = 只用 dnsmasq 表 |

> 这几项也在 WebUI「配置 → 流量统计」里；「设备」页「今日流量」卡右上还有 `NETMON` 总开关，可就地开关；守护不缓存该值，**两个方向都即时生效、无需重启**。

### 数据位置

```
/data/local/tmp/ah_net/cli-ip-YYYY-MM-DD.tsv  客户端 IP   上行  下行
/data/local/tmp/ah_net/ip-YYYY-MM-DD.tsv      对端 IP     上行  下行
/data/local/tmp/ah_net/macs.tsv               客户端 IP → MAC（ARP / DHCP）
/data/local/tmp/ah_net/dns.tsv                IP   域名（dnsmasq）
/data/local/tmp/ah_net/sb-hosts.tsv           IP   域名（sing-box SNI）
/data/local/tmp/ah_net/dns.log                dnsmasq 查询日志（每天清空一次）
```

> 升级到 1.47 后旧格式的 `<day>.tsv` 不再读取；当天的旧数字会归零重新累计，需要保留历史的话先备份 `/data/local/tmp/ah_net/`。

### 注意

- 客户端开了 DoH / DoT 时，DNS 表看不到它的查询；SNI 嗅探能补回大部分（TLS 的 SNI 仍是明文），但 **ECH / 纯 QUIC** 仍会落到「其它」；「其它」= 无法映射的对外 IP + 未映射项；本机/私网对端已排除、不计入；
- **VPN 关闭时代理仍然要跑**：Android 的 `dns_tether` 只监听 `127.0.0.1` 和 AP 主地址，
  **不监听模块的固定别名 `192.168.1.1`**。客户端只要在别名网段（静态 IP，或热点重启后
  没续租的旧 DHCP），DNS 只能由这个代理应答；撤掉代理它们会直接超时。
  没有 VPN 时代理上游是 `127.0.0.1`，不走隧道但照常解析；
- `NETMON_ACCT=0` 现在会让**所有**流量统计失效（L0/L1 都从 conntrack 取数），不再只是「域名没有字节」；
- USB 网卡的 MAC 每次连接会随机（Windows 行为），同一天可能拆成多行；按 IP 归户可以避免，但设备页是按 MAC 匹配的，暂时保留按 MAC；
- **轮询间隔内新建并关闭的短连接**：只要 conntrack 还保留（TCP 的 TIME_WAIT 一般 60–120 秒），下一轮会按整段计入；UDP 若在下一轮前已消失则可能漏；
- 打开 `nf_conntrack_acct` 会让每条连接多几个字节的内存开销，流量大的机器可以设 `NETMON_ACCT=0` 停掉统计；
- 这台 dnsmasq 是**我们自己的**，netd 那台仍然负责正常的网络解析，两者端口不同（5353 vs 53）；别名网段客户端（`192.168.1.x`）的 DNS 只有它能应答（`dns_tether` 不监听别名），所以「设备」页流量开关关闭时只停采集、不停代理；
- 热点关闭时按**目标端口 5353** 收掉两条 `DNAT` 规则与 `dnsmasq`（不依赖接口名），`dnsmasq` 起完复查存活才插规则，上游 DNS 不是合法 IPv4 时宁可不代理（详见 1.34 变更）。

## 与守护的集成

| 时机 | 动作 |
| :--- | :--- |
| 每轮循环（热点在跑） | `clients apply`、`portfwd apply`（幂等，规则不变则不动） |
| 热点关闭 | `clients clear`、`portfwd clear`、`netmon dns off`（按端口收掉 DNS 代理） |
| 每轮 | `stats tick` |
| 白名单开 + 有被拒设备 | 下 `AH_PORTAL` nat 链并 `portal.sh start`；条件不成立时整条链拆掉 |
| 强制模式分支 | 同上（同样保证策略与统计生效） |

## 排障

| 现象 | 检查 |
| :--- | :--- |
| 白名单开了但设备还是能用 | 先看 `ip6tables -L AH_CLIENTS -v -n` 的 DROP 计数；`ip neigh show dev wlan2` 里出现 `2408:` / `fe80::` 就说明它在走 IPv6（旧版本只封了 v4） |
| 白名单开着，status 却显示「允许」 | 1.15 之前的判定有误（`clients.allow` 不存在时不算"不在白名单"）；现在会显示「允许(不在白名单)」 |
| v6 计数不涨、v4 涨 | 说明客户端没用 IPv6，属正常；也可能运营商没下发 v6 前缀 |
| 设了上限但没生效 | 上限只影响**新接入**设备；已连接的老设备要等它们断开重连 |
| 端口转发不生效 | `ah portfwd list` 看 nat 规则是否下发；目标设备是否允许该来源；`iptables -S FORWARD \| grep <目标IP>` |
| 统计数字不动 | `grep STATS_ENABLE config.conf` 是否为 1；`ls /data/local/tmp/ah_stats/` |
| 被拦设备看不到提示页 | `sh tools/portal.sh status` 是否运行；`iptables -t nat -S AH_PORTAL` 是否有 DNAT；试的是不是 `https://`（只拦 80） |
| 提示页能开但点不了链接 | 正常：页面里没有外部链接；它只是说明页，不是真正的登录门户 |
| 拆白名单后还有残规则 | `iptables -S AH_CLIENTS`、`iptables -t nat -S AH_PORTAL`，都应为空；有就 `ah clients apply` 或 `ah restart` |

---

## 7. 空闲自动关闭 / 分享二维码 / 暂停外网（1.28）

### 7.1 空闲自动关闭

热点开着但连续 `IDLE_OFF_MIN` 分钟没有任何客户端，自动关掉。

```
IDLE_OFF_MIN=30      # 分钟；0 或留空 = 不启用
```

> 还有**系统级**的 SoftAP 空闲超时（`soft_ap_timeout_enabled`，默认 10 分钟没有
> Wi-Fi 客户端就关 AP）。它和 `IDLE_OFF_MIN` 是两套逻辑；1.51 起模块默认设
> `HOTSPOT_NO_IDLE_OFF=1` 关掉系统超时，否则「电脑切到 USB、Wi-Fi 没客户端」
> 会把热点连 USB 共享一起关掉。

关掉之后进入**挂起**状态（`/data/local/tmp/auto_hotspot.suspend`），
热点的条件判定整轮跳过。解除只有两种情况：

- **拔掉充电器**（回到 `Discharging`）—— 下次插上算新的一次使用，会重新尝试；
- `ah on`（强制模式）—— 手动接管，顺手清掉挂起标记。

为什么不是"过 N 分钟自己再开"：没有热点就没有客户端，自动重开只会变成
"开了关、关了开"的循环。绑定在"一次插电"上最符合直觉。

### 7.2 分享二维码

设备页的「分享热点」卡片，默认收起，点「显示二维码」才展开（展开时才去读配置）。

- 二维码内容是标准 `WIFI:T:WPA;S:<ssid>;P:<pass>;;`，iOS / Android 相机都能直接连；
- SSID 从 `dumpsys wifi` 读，**密码只能从 SoftAp 配置文件读** ——
  `dumpsys` 里它是 `<non-empty>` 打码的：`/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml`；
- 特殊字符（`\ ; , : "`）按规范反斜杠转义；
- 纯前端生成（`qrcode-generator`），不联网、不依赖外部服务；
- SSID 里的中文/emoji 走 UTF-8 —— 这个库默认按 Latin-1 取字节，会变乱码，
  `src/lib/qr.js` 里把 `stringToBytes` 换成了 `TextEncoder`。

### 7.3 暂停某台设备的互联网

和「踢人」不同：踢人断开连接，暂停只是**断外网、保留局域网**。

```bash
sh tools/clients.sh pause  aa:bb:cc:dd:ee:ff
sh tools/clients.sh unpause aa:bb:cc:dd:ee:ff
```

实现：独立链 `AH_PAUSE` 挂在 `FORWARD` 第 1 条（排在 `AH_CLIENTS` 之前），
规则是「源 MAC 匹配 且 目标不在热点网段 → DROP」。所以：

- 局域网访问（NAS、打印机、手机上的 8088 提示页）照常；
- DNS 到网关是 INPUT，不受影响；
- 白名单关着也生效（`apply()` 在 `!policy_active` 分支里也会建这条链）；
- 名单存在 `/data/local/tmp/ah_clients.pause`，每行一个 MAC。

> 顺手修了个老 bug：`ap_ip()` 原来取接口上的**第一个** inet 地址，而这台机器
> 上它是运营商 DHCP 的 `10.162.225.126`，不是热点网段的 `192.168.1.1`。
> 暂停规则和受限提示页的网段判断都会跟着错，现在优先用 `PHONE_ALIAS_IP`。
