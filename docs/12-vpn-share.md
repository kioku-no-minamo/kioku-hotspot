# 热点流量走 VPN

> [← 返回 README](../README.md) [← 网络延迟 · 指纹手册](11-latency-fingerprints.md) [版本控制与提交历史 →](13-git-history.md)
>
> **2026-12-17 整改提示**：VPN 共享现在只写 `vpn.json` 意图，规则由 `tools/netctl.sh` 统一生成；`auto_hotspot.vpn` 8 字段
> STATE、`vs_apply`/`vs_apply_inc`、`vpnshare` 直接写 iptables 都已删除。设计与新行为见 [28](28-net-policy-ownership.md)/[29](29-rectification-2026-12-17.md)。

---

## 1. 一句话

**热点照开，但客户端的流量和 DNS 全部塞进手机上的 VPN（tun/wg）走；没有 VPN 时什么都不做，客户端照常走蜂窝。**

命令行入口：`ah vpn on | off | status | detect`。

---

## 2. 为什么需要它

Android 的热点转发路径和 VPN 是完全两套东西：

```
热点客户端 → wlan2 → [ip rule 21000: iif wlan2 lookup rmnet_data4] → 蜂窝
```

系统的 tethering 规则在 `pref 21000` 就把"从热点接口进来的包"钉死在上游网络（蜂窝）上了。VPN 应用（Astrill / Clash / sing-box …）用的是 **fwmark 选择性路由**：

```
[ip rule 13000: fwmark … lookup tun0]   ← 只抓"本机应用"被标记的包
```

客户端转发的包不带这个 fwmark，也不走 `iif lo`，所以**永远不会进 VPN**。这就是为什么"开了 VPN，手机自己能翻，热点里的电脑不能"。

本模块做的事：在 21000 之前插一条规则，把"从热点接口进来"的包改送到 VPN 的路由表去查。

---

## 3. 它到底加了什么

| # | 位置 | 规则（带 `--comment autohs-vpn` 标记） | 作用 |
| :-- | :-- | :--- | :--- |
| ① | `ip rule` `pref 20500` | `iif wlan2 lookup tun0` | 热点进来的包改查 VPN 的表（21000 之前命中） |
| ② | `iptables filter` `tetherctrl_FORWARD` | `-i wlan2 -o tun0 -j ACCEPT` | 放行正向（必须插在链首，否则被末尾的 `-j DROP` 吃掉） |
| ③ | `tetherctrl_FORWARD` | `-i tun0 -o wlan2 -m state --state RELATED,ESTABLISHED -j ACCEPT` | 只放行回包，挡掉从隧道侧主动发起的连接 |
| ④ | `iptables nat` `tetherctrl_nat_POSTROUTING` | `-i wlan2 -o tun0 -j MASQUERADE` | 源 NAT。隧道只认自己的地址，不 NAT 对端直接丢 |
| ⑤ | `nat PREROUTING` | `-i wlan2 -p udp/tcp --dport 53 → DNAT 本机 dnsmasq（未运行时 → <VPN DNS>）` | DNS 劫持，见第 5 节 |
| ⑥ | `ip6tables` **`FORWARD`（内建链）** | `-i wlan2 -j REJECT --reject-with icmp6-adm-prohibited` | 掐断客户端的 IPv6。**必须插内建链**，插 `tetherctrl_FORWARD` 实测拦不住（计数恒为 0）；用 REJECT 而非 DROP，客户端立刻收到不可达、秒回落 v4 |
| ⑦ | `iptables` **`FORWARD`（内建链）** | `-i wlan2 -d <公共 DoH 地址> -p tcp --dport 443 -j REJECT --reject-with tcp-reset` | 拦客户端的 DoH，逼它回落到系统 DNS（见第 5 节「DoH 那半边」） |
| ⑧ | `ip rule` `pref 20400` | `iif wlan2 to <局域网网段> lookup local_network` | LAN 例外（客户端方向）：客户端互访、访问 `192.168.1.1` 不进隧道 |
| ⑨ | `ip rule` `pref 12500` | `to <局域网网段> lookup local_network` | LAN 例外（手机方向）：让**手机自己**也能 ping / ssh / `pcip` 热点里的设备。VPN 应用的全路由规则在 `pref 13000`，必须更小才抢得过 |

几点实现上的取舍：

- **规则①用"按入接口"而不是改默认路由**：作用域精确到"从热点接口进来的包"，手机自己的上网（含 VPN 应用自己的 fwmark 规则）完全不受影响。
- **规则④按入/出接口匹配，不按源网段**：热点接口上可能同时挂着系统分配的 `10.x.x.x/24` 和别名 `192.168.1.1/24` 两个地址（本机就是这样），按源网段写会漏掉一半客户端。
- **规则⑦是必须的**：`tun0` 表里是 `0.0.0.0/1 + 128.0.0.0/1` 的兜底路由，不加例外的话客户端连隔壁电脑都会被塞进隧道。
- **规则①里写的是「表号」，不是「表名」。** `ip rule ... lookup tun0` 只在**创建那一刻**把名字解析成数字（本机用 `/data/misc/net/rt_tables` 查表），而 netd 每次重建 VPN 网络都会分配一个**新的表号**——实测 `tun0` 从 `1142` 变成 `1143`。名字没变、表号变了，旧规则就指向一个空表：规则都在、状态 `ON`，但客户端全部回落到蜂窝。所以下发时一律解析成数字，表号也存进 STATE 参与比较。

> **这就是 v1.15 里"昨天好用、今天失效"的那个坑**：VPN 掉线重连后表号从 1142 漂到 1143，而当时的比较只认名字 `tun0`，永远发现不了变化。

---

## 4. 一个请求的完整路径

```
客户端 192.168.1.2 → 1.1.1.1
  ├─① 进 wlan2
  ├─② PREROUTING：不是 53，不处理
  ├─③ 路由决策：pref 20400 不匹配（目标不在局域网）→ pref 20500 命中 → lookup tun0
  │      tun0 表里 0.0.0.0/1 覆盖全部 IPv4 → dev tun0
  ├─④ FORWARD：规则②插在链首放行
  ├─⑤ POSTROUTING：规则④把源改成 198.19.255.253
  ├─⑥ 包写进 tun0 → VPN 应用从 tun 读到 → 隧道 → 服务端 → 公网
  └─⑦ 回包从 tun0 出来 → conntrack 反 NAT 成 192.168.1.2 → 规则③放行 → 回到客户端
```

链路层的识别、DHCP、ARP 都不受影响，所以 `ping 192.168.1.1`、SSH 进手机这些照旧。

---

## 5. DNS 为什么单独处理

热点里，客户端拿到的 DNS 是 `192.168.1.1`（手机上的 dnsmasq），dnsmasq 再往上转给**蜂窝的上游 DNS**。也就是说：**流量走了 VPN，DNS 却还在走蜂窝**——这是最典型的泄漏点。

做法是在 `PREROUTING` 阶段就改目的地，查询根本到不了系统的 dnsmasq：

```
客户端 → 192.168.1.1:53（或自己硬编码的 223.5.5.5:53）
   ├─ DNAT → 192.168.1.1:5353（netmon 的 dnsmasq：带缓存、域名日志）
   │    └─ 代理没跑时 → 直接 DNAT <VPN DNS>:53
   ├─ dnsmasq 的上游查询 → 路由 128.0.0.0/1 → 进隧道（本机发起，不会从蜂窝漏出去）
   └─ 回包 conntrack 反 NAT → 源变回 192.168.1.1，客户端毫无感知
```

规则**不限目标地址**，所以客户端硬编码公共 DNS 也会被一起劫持。

> **为什么优先给本机代理**：netmon 的 dnsmasq 同时是「域名统计」的采集点。旧版让它
> 和 VPN 抢 `PREROUTING` 第 1 条，谁后插入谁命中；VPN 重连重下发时经常把 DNS 直接
> 指去隧道，代理收不到查询、域名榜就一直是空的。现在由 vpnshare 主动判断代理是否
> 在跑（`ah_net/dns.pid` + `/proc`），并把它写进 STATE 的指纹里；代理启动/退出会让
> 守护下一轮自动重下发。两条规则（vpnshare 带注释的那条、netmon 自己那条）无论谁
> 先命中，结果都是同一个代理，不再依赖插入顺序。
>
> 实测（Astrill，2026-12-06）：冷解析仍要 300–450 ms —— 那是隧道到上游解析器的
> 往返，换 DNS 服务商（1.1.1.1 / 8.8.8.8 / 9.9.9.9）没有区别，偶发 1–3 s 尖峰也
> 在 VPN 侧；缓存命中约 10–25 ms，省的是「同一个域名第二次」的那部分。
>
> VPN 共享关闭时，代理仍然保留：此时客户端 DNS（含固定别名 `192.168.1.1` 网段的
> 静态/旧租约客户端）仍由本机 dnsmasq 应答，上游退回 `127.0.0.1`（系统的
> `dns_tether`）。Android 的 `dns_tether` 只监听 AP 主地址和回环，**不监听模块别名**，
> 所以撤掉代理会让别名网段的客户端 DNS 直接超时（2026-12-06 实测）。

VPN DNS 的来源优先级（`VPN_SHARE_DNS=auto`）：

1. `dumpsys connectivity` 里该 VPN 网络 `DnsAddresses` 下发的地址（最可靠，`/32` 隧道也能拿到）
2. 接口是 `/30` 时推导对端（sing-box/NekoBox 的 `172.19.0.1/30` → `172.19.0.2`）
3. 都没有 → 只打印警告，不做 DNS 劫持（此时请手动配 `VPN_SHARE_DNS`）

---

### DoH：53 端口那套管不到的另一半

上面的劫持只认 **53 端口**。浏览器开了「安全 DNS / DoH」时，查询是 **HTTPS(443)**，DNAT 完全看不到它，
于是客户端直接问公共 DoH（阿里 `223.5.5.5`、`223.6.6.6` …），拿回来的是**被投毒的答案**：

```
阿里 DoH  www.youtube.com A    → 69.171.235.22      ← Facebook 的地址，假的
阿里 DoH  www.youtube.com AAAA → 2001::1            ← 经典投毒特征
阿里 DoH  ipinfo.io       A    → 34.117.59.81       ← 正常
```

这就是「`curl ipinfo.io` 是东京 IP，浏览器却打不开 YouTube」的成因：curl 走系统 DNS（被劫持进隧道），
浏览器走 DoH（绕过了劫持）。修法两条，建议都做：

1. **客户端侧**：关掉浏览器的「使用安全 DNS」和系统的 DNS 加密 —— 这是根治。
2. **路由器侧检测**（`VPN_SHARE_BLOCK_DOH=0`，默认）：只挂计数规则、不拦。`ah vpn status` 会显示
   「DoH 检测 已命中 N 个包」，用来判断客户端到底还在不在偷偷走 DoH。
3. **路由器侧拦截**（`VPN_SHARE_BLOCK_DOH=1`，谨慎开）：把这些地址的 443 `REJECT` 掉。

> ⚠️ **别默认开拦截**：如果浏览器/系统把 DoH「钉死」成某个指定服务商（而不是"自动"），
> 被拦之后它**不会回落到 53 端口**，而是直接解析失败 —— 表现是"整台电脑什么网站都打不开"，
> 比只坏一个 YouTube 更糟。实测本机就是这种情况：拦截后抓包里 53 端口查询数为 **0**，
> 只有对 8.8.8.8/1.1.1.1/223.5.5.5 的 443 反复探测。所以默认只统计，根治仍需客户端关 DoH。

要放行某个 DoH（比如自己搭的），从 `VPN_SHARE_DOH_IPS` 里删掉它即可。

## 6. 生命周期：谁在什么时候调

| 时机 | 动作 |
| :--- | :--- |
| 热点刚被守护开启 | `vpn_ensure` → 有 VPN 就下发 |
| 每 `POLL_INTERVAL`（30s）一轮，热点在 | `vpn_ensure`：状态是 ON 且接口/表/DNS/配置都没变 → 只刷新时间戳（不重算 DNS）；变了或掉成 PARTIAL → 重下发 |
| 热点被守护关闭 | `vpn_teardown` → 删规则 |
| 热点本来就不在 | `vpn_teardown`（已经是 OFF 时立即返回，开销可忽略） |
| VPN 突然消失（重连/切节点） | 先留着规则等它回来；超过 `VPN_SHARE_IDLE_TEARDOWN` 秒仍没有 → 撤销，客户端回落蜂窝 |
| `ah vpn off` | 立即删规则 + 写临时禁用标记，守护不再自动下发（重启或 `ah vpn on` 解除） |

设计原则：**先检查、后改动**。`vs_apply` 把所有前置条件（AP 接口、VPN 接口、路由表、tetherctrl 链）检查完才动手，中途任一步失败就回滚到干净状态，不会留下半套规则。

### 增量更新（2026-12-15）

以前 `vs_ensure` 发现状态变了就 `vs_apply`：先 `vs_remove`（删光我们的 ip rule / iptables 规则）再重建 → 重建窗口里客户端转发/NAT 规则缺失，连接被断一下。现在常见的变化不再全删重来（`vs_apply_inc`）：

| 变化 | 现在怎么做 |
| :--- | :--- |
| LAN 网段变化（加别名、VIP 的 /32…） | 只对 ip rule（20400 / 12500）做集合差：加缺的、删多余的 |
| 共享接口增减（wlan2 ↔ USB rndis0） | 只加/删该接口的 iptables 规则；ip rule 同样差分 |
| DNS 目标变化 | 只重建 nat PREROUTING 的 53 规则 |
| 隧道 / 路由表 / 配置变了、路径自检不过 | 仍走原来的 `vs_remove` + `vs_apply` 全量 |

- 比较用的是 `ip rule show` 的显示文本（lookup 后面是**表名**），而 `ip rule add` 用数字表号；
- `vs_apply_inc` 任一检查 / 添加失败 → 返回 1 → 回退 `vs_apply` 全量；
- 验证：临时给 wlan2 加 `192.168.77.1/24` → 日志 `· incremental: ip-rule +2 −0 …`；删掉 → `+0 −2`；iptables 各链规则数不变；
- 日志里 `✓ sharing: … (incremental)` 是增量；没有 `(incremental)` 的是全量。


---

## 7. 配置项

都在 `config.conf` 末尾的「热点流量走 VPN」段：

| 键 | 默认 | 说明 |
| :--- | :--- | :--- |
| `VPN_SHARE` | `auto` | `auto` = 有 VPN 就跟随；`off` = 完全不碰 |
| `VPN_SHARE_IFACE` | 空 | 手动指定 VPN 接口；空 = 自动挑带默认路由的 `tun*/wg*/ppp*/tap*` |
| `VPN_SHARE_DNS` | `auto` | `auto` / `off` / `a.b.c.d` |
| `VPN_SHARE_BLOCK_V6` | `1` | `1` = 掐断客户端 v6（内建 FORWARD 上 REJECT，秒回落 v4） |
| `VPN_SHARE_BLOCK_DOH` | `0` | `0` = 只统计（status 里能看到客户端是否在用 DoH）；`1` = REJECT 这些 443（钉死 DoH 的客户端会彻底没 DNS，谨慎） |
| `VPN_SHARE_DOH_IPS` | 见 config | 需要拦的公共 DoH 地址，空格分隔 |
| `VPN_SHARE_IDLE_TEARDOWN` | `120` | 隧道消失多久后撤销（秒） |
| `VPN_SHARE_LAN_SELF` | `1` | `1` = 额外下发 `pref 12500` 例外，手机自己能访问热点客户端 |

改完执行 `ah restart`（或重开热点）生效。

WebUI 里不用手改文件：**配置 → 热点走 VPN** 已把 `VPN_SHARE_USB`、`VPN_SHARE_LAN_SELF`、`VPN_SHARE_BLOCK_DOH`、`VPN_SHARE_DOH_IPS` 做成开关。USB 也能命令行切：`ah vpn usb on|off`。

---

## 8. 命令行

```bash
ah vpn status      # 状态 + 规则明细 + 上次下发
ah vpn detect      # 环境探测：AP 接口 / 子网 / VPN 接口 / 路由表 / DNS 来源
ah vpn on          # 立即下发，并解除临时禁用
ah vpn off         # 立即撤销，并临时禁用自动模式（重启前有效）
ah vpn toggle
ah vpn log 20      # 只看 [vpn] 日志
```

不用 `ah` 时：

```bash
su -c 'sh /data/adb/modules/auto_hotspot/tools/vpn.sh status'
su -c 'sh /data/adb/modules/auto_hotspot/vpnshare.sh ensure'   # 守护用的那个（幂等）
```

`vpnshare.sh` 与 `tools/vpn.sh` 是同一个东西：前者是完整实现（含 `ensure`/`teardown`/`log` 等内部命令），后者只是转发入口。

---

## 9. 状态判定

`vpnshare.sh` 自己算三个数：`ip rule` 里 `pref 20500` 的条数、`tetherctrl_FORWARD` 里的标记条数、`tetherctrl_nat_POSTROUTING` 里的标记条数。

| 状态 | 含义 |
| :--- | :--- |
| `OFF` | 一个我们自己的规则都没有 |
| `ON` | 路由规则在，且放行 `≥2×`、源 NAT `≥1×` |
| `PARTIAL` | 介于两者之间 —— Android 重建过 `tetherctrl_*` 链，把我们插进去的规则冲掉了 |

每轮 `ensure` 还会做一次**路径自检**：取热点网段里一个非本机地址当源，直接问内核"去 `1.1.1.1` 走哪"（`ip route get 1.1.1.1 from <src> iif wlan2`）。结果里没有 `dev <VPN 接口>` 就重下发。这是**唯一**能发现"规则都在、但指向空表 / 路由被删"的检查——`ah vpn status` 里那行「路径自检」就是它的输出。

`PARTIAL` 是这套实现的常态风险：Android 重新评估 tethering 上游时会整链重建，`ip rule` 和 `PREROUTING` 的 DNAT 却活着。所以不能只看一条，必须三条一起看。下一个 30s 轮询会自动补回。

---

## 10. 本机实测（Astrill，2026-11-29）

环境：`wlan2`（`10.0.0.0/24` + 别名 `192.168.1.1/24`）、Astrill `tun0`（`198.19.255.253/32`，`0.0.0.0/1 + 128.0.0.0/1`，表名 `tun0`，DNS `198.19.255.254`）。

下发后 conntrack 里的实证：

```
# 客户端普通流量：源被 NAT 成隧道地址，回包也来自隧道
tcp src=192.168.1.2 dst=23.48.149.171 dport=80  ←→  src=23.48.149.171 dst=198.19.255.253

# 客户端硬编码 223.5.5.5 的 DNS：被劫持进隧道，且 VPN 的 DNS 真的回了包
udp src=192.168.1.2 dst=223.5.5.5 dport=53      ←→  src=198.19.255.254 dst=198.19.255.253 sport=53
```

规则计数器同步增长（`FORWARD` 105 pkts / 回包 57 pkts / MASQUERADE 27 pkts / DNS 9 pkts），说明 Astrill 会转发"不是它自己发起"的客户端流量。换成别的 VPN 应用需要自己验一次（见第 11 节）。

---

## 11. 已知限制

| 限制 | 说明 / 绕过 |
| :--- | :--- |
| 客户端 v6 只能"黑洞式"阻断，做不到秒失败 | 实测本机（OnePlus/Android 16）上 `ip6tables` 的 REJECT 和 AP 接口 `disable_ipv6` 都只能让客户端的 v6 卡到超时，收不到让浏览器立刻放弃的 ICMPv6。**最佳实践是客户端自己关掉 IPv6**（Windows：网卡属性里取消 `Internet 协议版本 6`），次优是把它当作泄漏兜底 |
| 只管 IPv4 | VPN 的 v6 一般是黑洞（Astrill 直接给 `::/0 unreachable`）。默认用规则⑥把热点侧 v6 转发 DROP 掉，逼客户端回落 v4。代价：访问纯 v6 站点会先失败再回落，偶发多几百毫秒。想放行就设 `VPN_SHARE_BLOCK_V6=0`（等于允许 v6 绕过 VPN） |
| ~~手机自己 ping 热点客户端不通~~ **已解决** | 根因是 VPN 应用的"全路由 + uidrange 规则"（`pref 13000 iif lo`）把手机发往局域网段的包也塞进隧道。v1.19 起 `VPN_SHARE_LAN_SELF=1`（默认）会自动下发 `pref 12500 to <局域网网段> lookup local_network`，随共享一起加/撤。不想要就设 `0` |
| 客户端 DNS 被迫用 VPN 的 DNS | 想要指定就改 `VPN_SHARE_DNS` |
| 生效有 30s 延迟 | 规则掉了要等下一个轮询周期。急用可 `ah vpn on` |
| 需要 VPN 应用肯转发外部来源的包 | 内核层面我们会把包塞进 tun，但应用会不会处理它取决于实现。Astrill 会；Clash/sing-box 的 tun 一般也会（它们无条件读 tun）。如果客户端全程断网但计数器在涨，就是应用侧不认 |
| 与 `vpn-tether` 模块冲突 | 两者都用 `pref 20500`。**请卸载 vpn-tether**，否则会互相删规则 |
| `pref` 占用 | 本模块占用 `12500`（可选，见上）、`20400`、`20500` |

---

## 12. 排障

| 现象 | 先查 | 常见原因 |
| :--- | :--- | :--- |
| 单个站点打不开、别的站正常（典型：YouTube） | `ah vpn status` 的「DoH 检测」行 + 电脑上 `nslookup www.youtube.com` | 客户端开了 **DoH/安全 DNS**，拿到投毒地址（如 `157.240.7.20` / `69.171.235.22`，都是 Facebook 段）。**必须关掉客户端的 DoH**，模块侧的 REJECT 只是兜底 |
| 电脑什么都打不开（连国内站也不通） | 同上，看 DoH 命中是否在涨 | 客户端 DoH 被"钉死"，被 REJECT 后无 DNS 可用 → 把 `VPN_SHARE_BLOCK_DOH` 改回 `0`，再去客户端关 DoH |
| 状态 `ON` 但客户端就是上不了网 | `ah vpn status` 的「路径自检」 | **VPN 重连后表号变了**（v1.15 的 bug，v1.16 起自动修正）。旧版手动 `ah vpn on` 即可 |
| `ah vpn detect` 显示 `<未发现>` | `ip route show table all \| grep tun` | VPN 没连；或 VPN 只有 `128.0.0.0/1` 没有 `0.0.0.0/1`（不支持） |
| 状态一直 `PARTIAL` | `iptables -S tetherctrl_FORWARD \| grep autohs` | 系统重建链，等下轮；一直这样说明热点在上游切换，属正常抖动 |
| 客户端能 ping 通 IP，域名不通 | `cat /proc/net/nf_conntrack \| grep 198.19` | DNS 没劫持（`VPN_SHARE_DNS` 解析失败）或 VPN 的 DNS 不回包 → 手动指定 `VPN_SHARE_DNS` |
| 客户端完全不通，但规则计数在涨 | 换一个客户端测；或在手机上 `curl --interface tun0 https://ifconfig.me` | VPN 应用不转发外部来源的包 |
| `ah vpn on` 报 tetherctrl 不存在 | `ah status` 看热点是否真的开着 | 热点没建好就下发；等热点起来 |
| 关了热点规则还在 | `ah vpn status` | 守护没在跑 → `ah restart` |

---

## 13. 同时接管 USB 网络共享

手机用 USB 给电脑共享网络时，这条链路和 Wi-Fi 热点是**两套独立的 tether 接口**
（`rndis0` / `usb0` / `ncm0`）。默认 `VPN_SHARE_USB=1`，会把它们和热点一起接管：

- `ip rule 20400/20500` 按接口分别下发（每个接口一条 `iif` 规则）；
- 每个接口各一组 `FORWARD ACCEPT`、`MASQUERADE`、`MSS clamp`、`DNS DNAT`、
  `DoH REJECT`、`IPv6 REJECT`；
- `STATE` 文件第 6 列从「单个接口」变成「空格分隔的接口列表」，代理/守护每轮对账时
  发现列表变化（插拔 USB、开关热点）会整体重下发；
- `ensure_firewall` 也按接口逐个放行 SSH(8022)，所以 USB 那侧的电脑也能直接 SSH 进手机。

验证是否生效：

```bash
ah vpn status        # 「共享接口」应同时列出 wlan2 和 rndis0，下面各自列网段
ah vpn detect        # 「AP 接口 / USB 接口 / 共享接口」三行分开显示
```

注意：

| 情况 | 说明 |
| :--- | :--- |
| ROM 的 USB 网卡不叫 `rndis*` / `usb*` / `ncm*` | 不在白名单里，不会被接管；先 `ip link` 看名字再补规则 |
| 只插 USB、没开热点 | 也能工作（共享不再依赖 AP 接口存在） |
| `VPN_SHARE_USB=0` | 退回旧行为：只接管 Wi-Fi 热点 |
| USB 和热点同时开 | 两边都走 VPN；`12500` 的「手机→客户端」例外会覆盖两边网段 |

---

*最后更新：2026-11-29（v1.19：新增 VPN_SHARE_LAN_SELF，手机可直连热点客户端）*
