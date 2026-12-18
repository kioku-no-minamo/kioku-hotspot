# 28. 网络策略所有权与单一写入者（netctl 整改）

> [← 返回文档索引](README.md) · [← 架构审计（2026-12-16）](27-architecture-audit-2026-12-16.md)
>
> **2026-12-17 第三轮（1.78）变更**：客户端 DNS 收敛为**单一解析器 5353**；`AHCTL_DNS_TOP` 链/钩子已删除
> （`nat PREROUTING` 顺序现为 `AHCTL_VIP_PRE → AHCTL_DNS → AHCTL_PFWD`）；5354 只作应急 base（proxy 不在时）
> 与 CPU 看门狗对象（**不再作第二上游**：dnsmasq 2.51 多 default 上游实测会卡死）；上游 failover 由 stabilityd
> 探针驱动的 `dns.force_fb`（120s TTL）+ fail_open 切换完成；`dns_failover` 仅诊断（不再切 DNAT）；netwatch
> 优先用 Go `bin/ah-netd`（netlink 事件→wake + reconcile）；主日志由 `tools/logrotate.sh` 归档 24h。
>
> **2026-12-17 第四轮（1.79）**：`dns-freeze` 冻结恢复压到 **0.8–2.3s**（独立 5353 T 看门狗；drill 阈值回 5s）；
> 系统 **`dns_tether` 已停**（`tools/dhcpdns.sh ensure`：tether 活着时先 `ndc tether dns set` 写 DHCP DNS，再 TERM/KILL；
> 之后不再调 ndc；`NETMON_DNS=0` 时保留）；WebUI schema 文案 i18n 补齐；`ah-netd` 日志本地时区。详见 [docs/32](32-round4-2026-12-17.md)。
>
> **2026-12-17 第五轮（1.80）**：DNS 非 T 探针 2-strike + 0.3s 复检（T 仍立即）；看门狗加 Recv-Q ≥512B×4 的 S 挂死检测；
> cpuwatch 的 dns_tether 旧 stop/start 退役（改 dhcpdns ensure；看门狗 2s tether guard）；CI 三 job。详见 [docs/33](33-round5-2026-12-17.md)。
>
> **2026-12-18 第十轮（1.85）**：`do_save` 后端 config-validate 兜底；纯决策表迁入 Go `ah-netd decide`（stabilityd `decide_run` 优先 Go、回落
> `decide.sh`；阶段 2a）；native DHCP 深测（二次 tether 重建后 option6 仍模块 DNS，需热点 toggle）；soak 开机自启。详见 [docs/38](38-round10-2026-12-18.md)。
>
> **2026-12-18 第九轮（1.84）**：5353 DNS 看门狗（T/t、Recv-Q S-hang、tether guard）迁入 Go `ah-netd`（`src/ahnetd/dnswatch.go`），
> 心跳 `ah_net/dns.watch_go` + stabilityd shell 兜底；WebUI 日志归档浏览器/48 键数值范围校验/S.cfg 修复；设备 config 66→113；
> VPN 保活/自动重拉启用 + 通知“VPN 未连接”。详见 [docs/37](37-round9-2026-12-18.md)。
>
> **2026-12-17 第八轮（1.83）**：DNS 可观测性（`dns_proxy_start`/`dns_restart_storm`、`tools/dns-report.sh`、WebUI DNS 卡/告警、
> `status.sh` DNS/监督段）；`config-validate --missing` + `tools/config-migrate.sh`；`dhcpdns native`（抑制文件 + detached
> tether stop→start 重建；`NETMON_DNS=0` 自动拉回 tether）；`tools/soak.sh` 24h 采样。详见 [docs/36](36-round8-2026-12-17.md)。
>
> **2026-12-17 第七轮（1.82）**：supervisor 采用既有 tunshare（`adopt_tunshare`，结束 60s rc=0 重启循环）；
> T 冻结主循环/看门狗共享 `dns.restart_req` 3s 占位（`set -C`，只发一次 netmon restart）。详见 [docs/35](35-round7-2026-12-17.md)。
>
> **2026-12-17 第六轮（1.81）**：内置 **dnsmasq 2.93** 静态 arm64（`bin/dnsmasq`）替代系统 2.51；5353 默认用
> `--strict-order` 主上游 + 直连 223.5.5.5 fallback（现代引擎；系统回退时仍单上游）；`--user=`（Android 无 root
> passwd）；修 1.80 看门狗 tether guard / dhcpdns tether_pids 的 /proc 全扫性能 bug。详见 [docs/34](34-round6-2026-12-17.md)。
>
> 下文 §1/§2/§4 的 DNS 顶层描述是 1.77 时的设计，
> 最新以 [docs/31 §1](31-round3-2026-12-17.md) 为准（其余矩阵/状态契约仍有效）。
>
> 对应 docs/27 的 **P0-1（单一 owner）/ P0-2（状态机）/ P0-3（状态收敛）/ P0-4（客户端探针）/ P0-5（契约去重）**。
> 写于 2026-12-17。文中的「现在」指本仓库 HEAD（整改后）；整改记录见 [29](29-rectification-2026-12-17.md)。

---

## 0. 一句话

**内核里的客户端网络策略（ip rule / table 2001 / 转发、MSS、DoH、DNS 劫持）只由 `tools/netctl.sh` 写；
其它组件只写「意图」JSON（`/data/local/tmp/ah_state/*.json`）并调用 `netctl reconcile`。**

原来 6 个组件各写各的（vpnshare / tunshare / stabilityd / netmon / netwatch / daemon），
靠 `-I 1` 抢顺序、靠 `tunshare.failopen` 这种「文件在不在」当信号。整改后：

- 期望规则只在 `netctl.sh: nc_desired` 生成一份（原 `vs_apply` / `vs_apply_inc` 两套代码删除）；
- 变化用 `iptables-restore --noflush` **整链原子替换**（不再逐条 `-I/-D` 抢顺序）；
- ip rule 按 netctl 独占的 pref 集合 diff：整组删旧、重建期望；
- 每次 apply 后复核；`netctl audit` 可随时检查漂移；`drill.sh rule-drift*` 验证自愈。

---

## 1. 所有权矩阵（谁写什么）

### 1.1 netctl 独占（其它脚本禁止直接写）

| 资源 | 形式 | 写入者 | 读取/消费 |
| :--- | :--- | :--- | :--- |
| ip rule pref `12500` | 手机→客户端 LAN 例外（`to <net> lookup local_network`） | **netctl** | 内核 |
| ip rule pref `12550` | DNS 兜底出口（`to <fallback> lookup <cell表>`） | **netctl** | 5354 dnsmasq、5353 上游 |
| ip rule pref `20400` | 客户端 LAN 例外（`to <net> iif <iface> lookup local_network`） | **netctl** | 内核 |
| ip rule pref `20450` | 客户端进 sing-box（`from all iif <iface> lookup 2001`） | **netctl** | 内核、api/smoke/drill |
| ip rule pref `20500` | 直连兜底 / VPN 表（tunshare 接管时固定指向蜂窝直连表） | **netctl** | 内核 |
| 路由表 `2001` | `0.0.0.0/1`、`128.0.0.0/1` → `sb0` | **netctl** | 内核 |
| `filter FORWARD` → `AHCTL_FWD` | sb0 放行（双向）、DoH REJECT/计数 | **netctl** | 内核 |
| `ip6tables filter FORWARD` → `AHCTL_FWD6` | 客户端 IPv6 REJECT | **netctl** | 内核 |
| `nat PREROUTING` → `AHCTL_DNS_TOP` | DNS 兜底顶层（→ 5354，插在最前） | **netctl** | 内核 |
| `nat PREROUTING` → `AHCTL_DNS` | 常规 53 劫持（→ 5353 代理 / 隧道 DNS / 5354） | **netctl** | 内核 |
| `mangle FORWARD` → `AHCTL_MANGLE` | 客户端→sb0 SYN 的 MSS clamp（1300） | **netctl** | 内核 |
| `nat PREROUTING` → `AHCTL_VIP_PRE` | VIP 固定入口 DNAT（`! -s <target> -d <vip> -i <ifc>`，**最优先，先于 DNS**） | **netctl**（意图 `vip.json` ← `vipmap.sh`） | 内核；stabilityd vip 探针认 `ahctl-vip` |
| `nat OUTPUT` → `AHCTL_VIP_OUT` | 手机自身发往 VIP 的 DNAT | **netctl**（同上） | 内核 |
| `nat POSTROUTING` → `AHCTL_VIP_POST` | VIP 回程 SNAT（conntrack DNAT） | **netctl**（同上） | 内核 |
| `nat PREROUTING` → `AHCTL_PFWD` | 端口转发 DNAT（在 `AHCTL_DNS` 之后，53 仍归 DNS） | **netctl**（意图 `portfwd.json` ← `portfwd.sh`） | 内核 |
| `filter AHCTL_FWD` 最前 → portfwd ACCEPT | `-i ifc -o ifc -d dip --dport dp -j ACCEPT`（仍在 AH_PAUSE/AH_CLIENTS 锚点之后） | **netctl**（意图 `portfwd.json`） | 内核 |

**旧版本写过的规则**（`--comment autohs-vpn` / `--comment tunshare` / `--comment ahs-dns-fb` /
无注释的 netmon 53 DNAT / 旧 20400·20450·20500·12500·12550 ip rule / table 2001）由
`netctl.sh cleanup-legacy` 一次性清掉；首次切换时执行一次（见 §8 部署）。

### 1.2 仍由功能 owner 写的独立资源（netctl 不碰；不共享受管 pref / AHCTL 链）

| 资源 | 写入者 | 说明 |
| :--- | :--- | :--- |
| `AH_CLIENTS` / `AH_PAUSE` / `AH_PORTAL`、`FORWARD`/`INPUT` 的 `-j AH_*` 钩子、`nat PREROUTING -j AH_PORTAL` | `tools/clients.sh` | 客户端白名单/封禁/门户。**顺序契约**：`AH_PAUSE`/`AH_CLIENTS` 必须在 netctl 的 `AHCTL_FWD` **之前**（netctl 的钩子插在头部锚点之后；若系统重建后重插，会重新计算锚点位置） |
| `TERMUX_SSHD` 放行 | `daemon.sh ensure_firewall` / `tools/forceap.sh` | 只改 TERMUX_SSHD 链 |
| `ndc tether dns set/clear` | `tools/dhcpdns.sh` | DHCP option6 下发（非 iptables） |
| 别名地址 / `local_network` 表路由 | `daemon.sh apply_alias` / `forceap.sh` | 不是 netctl 的 2001 表/受管 pref |
| `AH_DIY_FWD` / `AH_DIY_NAT` + `local_network` + `TERMUX_SSHD` | `tools/diy.sh` | **人工应急 AP 模式**（system_server 挂了时用；不接 daemon；不写 AHCTL/受管 pref/table 2001） |
| `uninstall.sh` 的旧版回退（仅 netctl 缺失时删 20450/12550/table 2001） | `uninstall.sh` | 正常路径走 `netctl.sh flush` |

> 这一层是本次整改的**边界**：它们不写受管 pref / AHCTL 链，所以不会与 netctl 抢同一资源。
> **2026-12-17 第二轮**：`vipmap.sh` / `portfwd.sh` 已收编为 netctl 的 declarative 功能组（`vip.json` /
> `portfwd.json` 意图，`AHCTL_VIP_*` / `AHCTL_PFWD` 链，注释 `ahctl-vip` / `ahctl-pfwd`）；`clients.sh`、
> `daemon/forceap` 的 `TERMUX_SSHD` 与 `local_network`、`diy.sh` 仍按上表保留为外部 owner。
> `tests/test_ownership.sh` 对"只剩 7 个允许写内核的脚本"和"netctl 不碰外部链/表"做静态门禁（见 docs/30 §6）。

### 1.3 只读 / 触发者

| 组件 | 角色 |
| :--- | :--- |
| `webroot/api.sh`、`tools/smoke.sh`、`tools/drill.sh`、`tools/stability-test.sh` | 只读状态与规则；`drill.sh` 可注入故障并验证自愈 |
| `tools/netwatch.sh` | `ip monitor link` 事件到来时只调用 `netctl reconcile --force`（不再撤规则） |
| `tools/supervisor.sh` | 只管道进程生命周期；不写网络规则 |

静态回归（`tools/smoke.sh`，按命令段判断，管道后的 `grep -F` 不算）会 grep：
`vpnshare.sh / tunshare.sh / tools/stabilityd.sh / tools/netmon.sh / tools/netwatch.sh / tools/vipmap.sh / tools/portfwd.sh`
里不得出现 `iptables|ip6tables` 的 **A/I/D/F/N/X** 操作、`ip rule add|del`、以及 `ip route replace|flush|add|del ... table 2001`。
`tests/test_ownership.sh` 再扩大为"writer 白名单 + 外部链/表 fence"（见 docs/30 §6）。

---

## 2. netctl 的输入：意图 JSON

组件只写 `/data/local/tmp/ah_state/*.json`（schema：`conf/schema/*.schema`），
`netctl` 读这些文件 + `config.conf` + 实时 `ip link / addr / route / rule` 计算期望。

| 文件 | 唯一 writer | 关键字段（给 netctl 的） | 说明 |
| :--- | :--- | :--- | :--- |
| `vpn.json` | `vpnshare.sh` | `want`、`tun`、`table`、`tblid`、`dns` | `want=0` 表示 `VPN_SHARE=off` / 临时 OFF_FLAG；`tun` 为空 = 没 VPN。`dns` 是 vpnshare 解析出的隧道 DNS（auto→dumpsys / 固定值） |
| `tun.json` | `tunshare.sh` | `ready`、`sb_ok`、`sb_uid`、`phase`、`ts` | `ready=1` 表示 sing-box 在、sb0 在、path gate 通过、应装 20450；`ts` 心跳（>15s 不可信） |
| `net.json` | `tools/stabilityd.sh` | `fail_open`、`dns_failover`、`fallback_alive`、`fallback_dns`、`vpn`、`path_ok`、`ts` | 决策控制器的唯一快照（§4）。`ts`>15s → netctl 视为失联：保守 fail-open；若 5354 pid 还活着则顶层 DNS 切 5354 |
| `dns.json` | `tools/netmon.sh` | `proxy_alive`、`addr`、`port` | 5353 代理的实际情况；`ts`>120s 或 alive=0 → 不把 DNS 指到 5353 |
| `portfwd.json` | `tools/portfwd.sh` | `want`、`iface`、`rules`（`proto:lp>dip:dp;...`） | 端口转发意图；`want=0`/缺文件 → 不生成 `AHCTL_PFWD`/portfwd 放行（见 §2.2） |
| `vip.json` | `tools/vipmap.sh` | `want`、`mappings`（`ifc|vip|target;...`） | VIP 固定入口意图；地址仍由 vipmap 用 `ip addr` 维护，规则由 netctl 生成 |

`netctl.json` 是 netctl 自己的输出快照（mode / digest / 规则数 / dns_target / last_apply），
也是 api/smoke 判断「规则是不是 netctl 的期望」的依据。

### 2.1 期望规则如何计算（`nc_compute`）

输入：`S_*`（意图）+ 实时事实（share ifaces、tun link、tun/tbl/tblid、直连表、蜂窝表、LAN 网段）。

- `mode`：
  - `tun` = VPN 启用 + tun 在 + tunshare `ready=1` 且新鲜 + `sb0` 在 + net.json 新鲜且 `fail_open=0`；
  - `direct` = VPN 启用 + tun 在，但不满足 relay 条件（tunshare 没 ready / fail-open / net 失联）；
  - `none` = VPN 启用但 tun 不在；`off` = `vpn.want=0`。
- 只有 `tun`：`20450` → table 2001 → sb0；`20500` 仍指向直连表（20450 一撤，客户端立即回落蜂窝）。
  同时出 `AHCTL_FWD`（放行 iface↔sb0）、`AHCTL_MANGLE`（MSS 1300）、`AHCTL_FWD6`（IPv6 阻断）、DoH 规则。
- `direct`：只出 `20400`/`12500` LAN 例外 + `20500` → 直连表；**不出** 20450、不放行 sb0、不拦 DoH/IPv6 ——
  客户端走蜂窝直连时不再被「防绕过」规则误伤。
- `none` / `off`：不出 VPN 路由/转发规则（DNS 与 12550 仍按 §2.2 出）。
- **不再有 tun0 直连模式**：`20500` 永远不做「tunshare 不在就指 tun 表」——没有 uid 的转发包进 Astrill 会被丢；
  没 sing-box 就 direct，宁可直连。
- `12550`：蜂窝表存在就装（5354 的 `223.5.5.5` 查询必须走蜂窝；VPN 正常时 5354 也常驻）。
- DNS（与 VPN 模式无关，只要有共享接口）：
  - 常规 `AHCTL_DNS` 目标优先级：`dns.json.proxy_alive`（→ `addr:5353`）> 隧道 DNS（`vpn.dns:53`，仅 mode=tun）> 5354（fallback_alive）；
  - `AHCTL_DNS_TOP`（→ `addr:5354`）仅在 `dns_failover=1 && fallback_alive` 时出；与常规目标相同时不重复叠；
  - `AHCTL_DNS_TOP` 钩子永远在 `AHCTL_DNS` 之前（见 §3）。

### 2.2 与旧行为的差异（有意为之）

1. `SB_FAILOPEN_DELAY` 真正生效：旧 stabilityd 在 `down` 的第一个采样就写 marker（绕过 10s 迟滞）。
   新 `decide.sh`：`down` 未到延迟 → 20450 保留、DNS 立刻切 5354；到延迟 → fail-open。`absent`/`unknown`/进程死 → 立即。
2. `SB_PATH_CHECK=0` 不再「删 failopen 标记」：跳过 uid 路由检查，但健康/决策照常（不会再和 stabilityd 打架）。
3. `SB_REQUIRE_VPN=1` 与 `SB_UID` 一致：健康探测用 `tun.json.sb_uid`（不再 uid 0 与 SB_UID 不一致）。
4. fail-open 时清掉 DoH REJECT / IPv6 REJECT：客户端直连时不应该被 VPN 防绕过规则拦住。
5. `VPN_SHARE=off` / OFF_FLAG 由 netctl 统一执行（旧 `vs_apply` 无视它们）；`want=0` 时 20450/20500/20400/12500 全撤。
6. 无蜂窝表时不出 20500（旧代码会留一个指向 VPN 表的 20500；20450 撤掉后就是死路）→ 让系统 21000 接管。
7. `net.json` 失联（stabilityd 死/冻）→ 保守 fail-open + 5354 可用则 DNS 顶层兜底。

---

## 3. netctl 的写入纪律

- **链**：`AHCTL_FWD`（filter/FORWARD）、`AHCTL_FWD6`（ip6 filter/FORWARD）、`AHCTL_DNS_TOP`、`AHCTL_DNS`（nat/PREROUTING）、`AHCTL_MANGLE`（mangle/FORWARD）。
- **钩子**（固定，只在缺失/错位时重插）：
  - `FORWARD → AHCTL_FWD`：插在头部客户端管控锚点（`AH_PAUSE`/`AH_CLIENTS`）之后（有锚点时第 anchor+1 位），保证暂停/白名单先生效；
  - `nat PREROUTING`：`AHCTL_DNS_TOP` 在 1；`AHCTL_DNS` 紧随其后；
  - `mangle FORWARD → AHCTL_MANGLE` 在 1；`ip6tables FORWARD → AHCTL_FWD6` 同 FWD 锚点规则。
- **应用**：任何一条 AHCTL 链内容变了 → 该表的所有 AHCTL 链用 `iptables-restore --noflush` 一次 flush+重建（同一张表内原子）。
  ip rule 每个受管 pref 整组 diff（不等就删该 pref 全部 + 按期望加）；table 2001 不等就 flush + `ip route replace`。
  应用后重新读内核复核；仍漂移 → `netctl.json.status=drift`，下轮重试。
- **幂等/节流**：`NETCTL_VERIFY_EVERY`（默认 5s）内且期望 digest 未变 → 跳过内核读；`--force` 强制核验。
  `netctl` 用 `flock`（无 flock 的测试环境用 mkdir 锁兜底）串行化；所有调用者（vpnshare/tunshare/stabilityd/netmon/netwatch）
  可以在任意时刻并发调用。
- **审计**：`sh tools/netctl.sh audit` 重新计算期望并与内核逐项比较（链内容/钩子/ip rule/路由），有漂移 exit 1。
  `smoke.sh --live` 与 `drill.sh` 用它；`netctl.sh plan` 只打印期望（离线测试直接断言）。

---

## 4. 决策表（stabilityd 的唯一状态机）

纯函数 `tools/decide.sh`（离线单测 `tests/test_decide.sh`）。输入：`vpn ∈ {up,down,absent,unknown}`、
`down_for/delay`、`ts_ok`（tunshare 活）、`sb_ok`（sing-box+API 活）、`dns_up`（5353 进程/listen）、
`dns_hint`（DNS 主动探针首次彻底失败或 5353 不在）、`path_fails`（客户端路径探针连续失败）、`latch`（上次 fail-open）。

| 条件 | fail_open | dns_failover | latch |
| :--- | :---: | :---: | :---: |
| `vpn=up` 且 ts_ok/sb_ok/path 正常、dns 正常 | 0 | 0 | 0 |
| `vpn=down`，`down_for < SB_FAILOPEN_DELAY`（10s） | 0（迟滞，20450 保留） | **1**（DNS 先切 5354） | 0 |
| `vpn=down`，`down_for >= 延迟` | 1 | 1 | 1 |
| `vpn=absent` 或 `unknown` | 1 | 1 | 1 |
| tunshare 死 / sing-box 死 | 1 | 1 | 1 |
| 客户端路径探针连续失败 ≥2（数据面「该走 sb0 没走」或「该直连还被塞 sb0」） | 1 | 1 | 1 |
| 仅 DNS 探针失败/5353 不活（数据面健康） | 0 | 1 | 不变 |
| latch=1 时恢复：需 `vpn=up && ts_ok && sb_ok && path_fails=0` | 0 | 0（`dns_hint` 仍为 1 则 1） | 0 |
| latch=1 但仍有任一不健康 | 1 | 1 | 1 |

`tools/stabilityd.sh` 负责计时/计数器（`DOWN_SINCE`、`OKS` 连续 2 次成功才从 down 回 up、`DNS_PROBE_FAILS`）、
写 `net.json`、调 `decide.sh`、发 JSONL 事件、并请求 netctl 对账（意图变化立即；否则每 4s 一次，防 tether 重建）。

**DNS 探针的「答对」标准**：`dig @<alias> -p 5353 one.one.one.one A` 必须返回包含 `1.1.1.1` 或 `1.0.0.1`
的公网 A 记录（先 UDP，失败再 TCP 试一次）。只「有响应」、或返回被投毒的地址（例如 5354 对 google 返回的
`157.240.7.20`）都算 fail。`DNS_PROBE_NAME` / `DNS_PROBE_EXPECT` 可在 config.conf 覆盖。
失败计数：x2（`DNS_RESTART_AFTER`，冷却 30s）→ 请求 `netmon.sh dns restart`（内部 owner 重启，不再被
「AP 还在就拒绝」挡掉，也不会阻塞 stabilityd）；**首次彻底失败**（UDP 与 TCP 重试都不对，`DNS_HINT_AFTER=1`）即置 `dns_hint=1` → 顶层切 5354；x2 时再异步重启 5353。
探针每 2s 一次（UDP 失败再 TCP 试一次），故 5353 冻结/不应答后 **≤~5s** 客户端 DNS 就切到 5354；5353 恢复答对后立刻清 hint、撤顶层。
（2026-12-17 实测：等 x2 才切要 8–10s，超过「≤5s」目标；改成首败即切后 drill 的 8s 断言通过。）

**路径探针（客户端视角）**：取真实客户端源地址（`ip neigh`，否则网段 `.100`），
`ip route get 1.1.1.1 from <src> iif <iface>`，与「上一拍决策 + tunshare ready」的期望（relay/direct）比较；
`net.json` 记 `client_path ∈ {relay,direct,weak,unknown}`、`path_ok`、`path_why`、`path_fails`。
连续 2 次 `weak` → 决策表 fail-open（撤 20450 → 直连），避免「监测都正常但客户端第一跳走错」。

**VIP 探针**：启用 VIP 时每 15s 检查 `ah-vip` DNAT 规则在不在 + ping 目标；记 `vip_ok/vip_target/vip_checked`，
失败只记事件 `vip_degraded`，不触发 fail-open。

**时间/阈值**（默认）：VPN 探测 up 时 2s / 非 up 5s；health down 需 `SB_PATH_PROBE_FAILS`（2）次；
从 down 恢复需 2 次 OK；DNS 探针 2s（首次彻底失败 → 顶层切 5354；连续 2 次失败 → 重启 5353）；路径探针 3s；VIP 15s；netctl 对账 4s；net.json 心跳 ≤2s；
`tunshare` 的 gate 把「net.json 过期 >15s」当控制器失联 → 暂停 relay；此时若 5354 pid 还活着，netctl 的 stale-net 回退会同时把 DNS 顶层切到 5354。

---

## 5. 状态文件（版本化 JSON，单写者）

目录 `/data/local/tmp/ah_state/`（`AH_STATE_DIR` 可覆盖，测试用）。所有文件单行扁平 JSON：
`{"v":1,"ts":<epoch>,"k":"v",...}`；**原子写**（同目录 `.$$` + `mv`）；写前按 `conf/schema/<name>.schema`
校验（缺字段/未知字段/类型/枚举不符 → 拒绝写，旧文件不变）。

| 文件 | 唯一 writer | 内容 |
| :--- | :--- | :--- |
| `daemon.json` | `daemon.sh` | 四组判定结论 `charge/temp/geo/act`（完整日志行，文案不变）、`air/beacon`、`force/owned`、`ap_iface/ap_up`、`updated`。api.sh `last_verdicts` 改读它（不再 grep 英文日志） |
| `vpn.json` | `vpnshare.sh` | `want/state/tun/table/tblid/dns/ifaces/lans/cfgfp/mode/reason` |
| `tun.json` | `tunshare.sh` | `want/ready/phase/sb_ok/sb_uid/sb_pid/ifaces/paused` |
| `net.json` | `tools/stabilityd.sh` | `vpn/vpn_code/vpn_fails/vpn_why/health_ts`、`dns_probe/dns_fails/dns_hint/dns_answer/dns_up`、`fail_open/dns_failover/fallback_dns/fallback_alive`、`path_ok/path_why/client_path/client_src/path_fails`、`vip_ok/vip_target/vip_checked`、`probe_ts` |
| `dns.json` | `tools/netmon.sh` | `proxy_alive/addr/port/upstream/iface/split_count/state` |
| `netctl.json` | `tools/netctl.sh` | `status/mode/digest/ip4_rules/ipt_rules/changed/last_change_ts/last_verify_ts/dns_target/fail_open` |
| `integrity.json` | `tools/manifest.sh` | `ok/expected/actual/missing/changed/extra/checked_ts` |
| `vip.json` | `tools/vipmap.sh` | `want`、`mappings`（`ifc|vip|target;...`）；地址仍由 vipmap `ip addr` 维护，规则由 netctl 在 `AHCTL_VIP_*` 生成 |
| `portfwd.json` | `tools/portfwd.sh` | `want`、`iface`、`rules`（`proto:lp>dip:dp;...`）；规则由 netctl 在 `AHCTL_PFWD` / `AHCTL_FWD` 头部生成 |

其它状态：`/data/local/tmp/ah_vip.state`（vipmap 的映射缓存，api/stabilityd 读）、
`/data/local/tmp/ah_vip.sig`、`ah_vip.miss`、`ah_vip.logkey`（vipmap 日志/丢失确认）；
`conf/config.schema.tsv` + `tools/config-validate.sh` 是 config 的 schema/校验（113 键，见 docs/30 §3）。

事件：`/data/local/tmp/ah_state/events-YYYY-MM-DD.jsonl`（`{"v":1,"ts":..,"event":"..","detail":".."}`，
`tools/state.sh state_event`；每天一个文件，保留 2 天，单文件 5000 行封顶）。
`webroot/api.sh events` 现场转成旧 `ts|event|detail` 文本给 WebUI；`stability` 卡从 `net.json` 读。
**不再写**：`vpn.health`、`tunshare.failopen`、`auto_hotspot.vpn`（8 字段）、`stability.events`；
旧文件在迁移后不再被任何活跃代码读写（api 保留 fallback 读旧文件仅用于滚动升级窗口）。
`auto_hotspot.vpn.off`（OFF_FLAG）仍是用户可手动 touch 的兼容标记；`service.sh` 开机会清掉它。

工具：`tools/state.sh` 提供 `state_write / state_get / state_valid / state_event / state_snapshot /
state_events_legacy`（POSIX sh + awk，无 jq/python）。

---

## 6. 监督与 CPU 看门狗（P1-6 / P1-7）

见 `docs/29` 与 `tools/supervisor.sh` / `tools/cpuwatch.sh` 头注释。要点：

- **单层 supervisor**：`service.sh` 启动 `tools/supervisor.sh run`；由它直接管理 `daemon`、`tunshare`、
  `stabilityd`、`netwatch`、`connlog`、`proxy_keepalive`、`cpuwatch`。旧的
  `stabilityd-guard → stabilityd-super → stabilityd` 三层与 daemon 里的 `*_guard()`/`tunshare_guard` 全部移除。
- `flock` 单实例；子进程为直接子进程，用 `wait` 回收；崩溃指数退避（1s→60s）；TERM→3s→KILL；
  `restart.sh` 保留 CODEFP 语义（代码没变只重启 daemon；变了/--all 整树重载）。
- **cpuwatch.sh**：每 2s 采样 `/proc/<pid>/stat` 的 utime+stime，持续 N 次超阈值 → 记 `cpu_high` 事件并按类型处理：
  我们的 5353 → 请求 netmon 重启；5354 → 写 `ah_net/dns-cell.cpu-restart` 请求 stabilityd 重启（**stabilityd 有
  `cell_cpu_request()` handler 时**；只有旧版无 handler 才 TERM→KILL 回退）；`tr`/shell 空转 → 杀掉/请 supervisor 重启；
  系统 `dns_tether` dnsmasq → 按审计 §4.3 的
  安全路径（停 tether → 等 AP 消失 → 启动 → 等 AP 回来 → 重放 DHCP DNS）；未知进程只记录不杀。
  2026-12-16 现场再次复现系统 `dns_tether` dnsmasq 烧 ~97% CPU（审计时的 22189 → 重启后的 3375）。
  stabilityd 每轮在 `cell_cpu_guard` 之前消费该请求（pidfile+cmdline 校验，`mv` 原子取走，stale 忽略），
  事件 `dns_cell_cpu_restart`/`dns_cell_restart`；`sleep_loop` 0.5s 切片让请求 ≤~0.5s 被处理（见 docs/30 §2）。

---

## 7. 发布完整性（P1-10）

`tools/manifest.sh generate <dir>` 在打包暂存区写 `manifest.sha256` + buildId（`module.prop` 的 `buildId=`），
`verify` 校验当前模块文件并写 `integrity.json`（`ok/expected/actual/missing/changed/extra`）。
外部见证首选 `/data/adb/auto_hotspot.manifest.expected`（+ legacy 镜像 `/data/local/tmp/ah_state/manifest.expected`）
记录上一次校验通过的 manifest 摘要（**2026-12-17 第二轮**：`/data/adb` 不随 `/data/local/tmp` 清理丢失）。
KernelSU 更新/回滚把整个模块目录换成旧版本时，即便旧版本自带 manifest，也会因摘要与见证不符而 `ok=0`。
`service.sh` 启动时调用一次；`api.sh integrity` / `api.sh statejson` 可读。
另有独立开机守卫 `/data/adb/service.d/99-auto-hotspot-integrity.sh`（`customize.sh` 安装；不执行模块代码）对比
`manifest.sha256` 自身摘要与 witness，异常追加 `/data/adb/auto_hotspot.integrity.alert` 并 `log -t ah-integrity`；
`uninstall.sh` 会清 external/alert/guard/legacy。详见 `docs/30` §4。

---

## 8. 部署 / 切换（从旧架构到 netctl）

旧代码的内存实例不会因为文件被替换而改变行为，所以切换要**先停旧树、再起新树**：

1. 备份：`tar -czf /data/local/tmp/ah_pre_netctl.tar.gz -C /data/adb/modules auto_hotspot`；另存
   `iptables-save` / `ip rule show` / `ip route show table 2001` 到 `/data/local/tmp/ah_pre_netctl.rules/`。
2. 部署新文件（保留 `config.conf` 等运行时配置）。
3. 停旧：`touch auto_hotspot.service.stop`；停旧 `stabilityd-guard/super/stabilityd`、`netwatch`、旧 `daemon`/`tunshare`/`connlog`/`proxy_keepalive`（按 pid + cmdline 校验）。
4. `sh tools/netctl.sh cleanup-legacy`（清 `autohs-vpn`/`tunshare`/`ahs-dns-fb`/无注释 53 DNAT/旧 ip rule/table 2001）。
5. `sh tools/supervisor.sh start`（或 `run` 前台）→ 等 `netctl audit` 通过、`net.json`/`tun.json` 新鲜。
6. 验证：`smoke.sh --live`、`api.sh status/avail/stability/statejson`、`drill.sh --yes`。
7. 回滚：stop 新 supervisor → `netctl.sh flush` → 恢复 tar → 启动旧 `service.sh`（`setsid sh .../service.sh &`）。

> 若通过 SSH 部署且怕断线：在设备上先挂一个 `setsid` 的「N 分钟未确认成功就自动回滚」脚本
> （以 `/data/local/tmp/ah_deploy_ok` 为确认标记）。

---

## 9. 未做的 / 下一步（诚实清单）

> **2026-12-17 第二轮后**的现状（完整见 `docs/30`）：
> ✅ `vipmap.sh`/`portfwd.sh` 已收编 netctl；仍外部 owner 的只有 `clients.sh`（客户端管控链）、
> `daemon/forceap` 的 `local_network` + `TERMUX_SSHD`、`diy.sh` 人工应急模式；`tests/test_ownership.sh` 守住边界。
> ✅ config schema（`conf/config.schema.tsv` 113 键 + `tools/config-validate.sh`）；✅ 外部 witness + service.d 守卫；
> ✅ 5354 cpu-restart 请求；✅ getbeacon/setsoftap 打包；✅ 事件 JSONL 2 天。
> ❌ 仍未做：**单 dnsmasq + 上游 failover**（5353 代理 + 5354 应急兜底仍是两个实例；理由/路线见 docs/30 §8.1）、
> **控制面 Go/Rust + netlink 事件**（仍 shell 轮询；netwatch 已事件触发）、**主日志归档/JSONL**（仍 512KB 环形）、
> **WebUI schema 同步**（webui/src/lib/schema.js 仍 76 键）。
