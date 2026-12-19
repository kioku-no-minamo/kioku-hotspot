# 51. 旧账收敛：diy.sh 防火墙协议化（1.93 候选，2026-12-19）

> [← 文档索引](README.md) · [← 48 clients/diy 协议化](48-clients-diy-protocolization.md) · [← 30 遗留项](30-leftovers-2026-12-17.md) · [← 28 所有权](28-net-policy-ownership.md)
>
> 任务：承接 [docs/48 §7](48-clients-diy-protocolization.md) 的第 2 步——只收编 `diy.sh` 的
> **`AH_DIY_FWD` / `AH_DIY_NAT`** 两条链：`diy.json` 意图 + `netctl` builder；
> `local_network` 路由、`TERMUX_SSHD`、hostapd/dnsmasq、`ip addr/link`、sysctl 仍留 `diy.sh`
>（docs/48 §7 边界）。保守、可回退，保留旧版直写 fallback。
>
> **本轮结论（TL;DR）**
> - ✅ `tools/diy.sh` on/off 正常路径：写 `ah_state/diy.json`（schema `conf/schema/diy.schema`）
>   → `netctl.sh reconcile --force`；`AH_DIY_FWD`（filter FORWARD）/ `AH_DIY_NAT`
>   （nat POSTROUTING）由 netctl 生成，规则语义与旧版逐条一致。
> - ✅ 钩子顺序契约：FORWARD `[AH_PAUSE] [AH_CLIENTS] AH_DIY_FWD AHCTL_FWD`；
>   nat POSTROUTING `AH_DIY_NAT AHCTL_VIP_POST`；钩子仍是旧版的裸 `-j`。
>   **有意的行为变化**：旧版 `AH_DIY_FWD` 在 FORWARD 第 1 条，会绕过客户端管控；现在排在
>   `AH_PAUSE/AH_CLIENTS` 之后（详见 §4）。
> - ✅ 降级：`AH_DIY_LEGACY=1`，或旧 netctl（无 `nc_diy_protocol` 标记）/缺 `diy.schema`
>   → 旧版直写（不写 `diy.json`）。`diy.json` **不存在** = netctl 完全沿用旧行为，
>   不生成/不删除/不审计 `AH_DIY_*`（兼容旧版 diy.sh / 滚动升级）。
> - ✅ `local_network` 路由、`TERMUX_SSHD` 白名单、hostapd/dnsmasq、`ip addr/link`、
>   `ip_forward` sysctl **仍由 diy.sh 直写**，不协议化（§1.2）。
> - 测试（离线 mock 内核，Windows/MSYS）：`test_diy.sh` **140/0**（新）、`test_ownership.sh`
>   **69/0**、`test_features.sh` **54/0**、`sh -n` 通过。`test_clients.sh` / `test_netctl.sh`
>   已启动，但按 lead 收尾指示在跑完前叫停（部分输出无失败断言，**未完成计数**；由 lead
>   最终全量跑确认）。未 SSH 设备、未跑全量 `tests/run.sh`、未改 `module.prop`/版本号、未 commit。
> - 未做（诚实）：真机 `diy on/off` 演练与真实 `iptables -S` 形状验证（任务禁止 SSH）；
>   `TERMUX_SSHD`/`local_network` 仍为共享直写（不是完全协议化，见 §7）。

---

## 0. 范围与写范围

| 文件 | 改动 |
| :--- | :--- |
| `tools/diy.sh` | 新增 `diy.json` 意图路径（on/off）+ `AH_DIY_LEGACY=1`/旧 netctl/缺 schema 降级；旧直写收进 legacy 区块；测试/降级环境变量接缝；plumbing 原样保留 |
| `tools/netctl.sh` | 读取 `diy.json`；生成 `AH_DIY_FWD`/`AH_DIY_NAT`；钩子顺序/anchors/after；stale prune；audit；flush；`nc_diy_protocol` 标记 |
| `conf/schema/diy.schema` | **新增**（diy.json 契约：want/iface/ip/prefix/subnet/upstream） |
| `tests/test_diy.sh` | **新增**（140 断言：意图/builder/顺序/clients 共存/flush/off/force/旧直写残留/降级/字段防御） |
| `tests/test_features.sh` | 新增 §7：**无 `diy.json`** 时外部 `AH_DIY_*` 不被生成/撤销/审计；原 46 断言未改 |
| `tests/test_ownership.sh` | 更新：diy 直写限 legacy 区块 + TERMUX_SSHD/local_network；netctl 接管 AH_DIY_*；schema 循环加入 diy |
| `docs/51-diy-protocolization.md` | 本文 |

**未改**（按写范围）：`tools/smoke.sh`、`tools/clients.sh`、`tools/stabilityd.sh`、`tools/dhcpdns.sh`、
`tools/dns-rtt.sh`、`tools/dns-report.sh`、`tools/vipmap.sh`、`tools/manifest.sh`、`src/ahnetd`、
`module.prop`、`README*`、`conf/config.schema.tsv`、`tools/state.sh`、`tests/mockbin/*`。

> 版本号保持 1.92 不动；“1.93”是按任务口径的候选编号，发布时由 lead 统一升版。

---

## 1. 审计：旧 diy.sh 的写入与风险（1.92 前）

### 1.1 直接写内核的位置

| 资源 | 旧写法 | 共享/冲突面 |
| :--- | :--- | :--- |
| `filter AH_DIY_FWD` | `FORWARD -j AH_DIY_FWD` 插第 1 条；链内 `-i ap0 -o <up> ACCEPT`、`-i <up> -o ap0 -m conntrack --ctstate ESTABLISHED,RELATED ACCEPT`、`-j RETURN` | 挂在 FORWARD 头部，**先于** `AH_PAUSE/AH_CLIENTS/AHCTL_FWD`：旧版直接绕过客户端管控（docs/48 §7 指出的问题） |
| `nat AH_DIY_NAT` | `POSTROUTING -j AH_DIY_NAT` 插第 1 条；`-s <DIY /24> -o <up> -j MASQUERADE` | 与 netctl 的 `AHCTL_VIP_POST` 次序无契约 |
| `local_network` 路由 | `ip route replace <a.b.c.0/24> dev ap0 table local_network`；off 时 `ip route del ...` | **共享表**：daemon/forceap 也写；不协议化（docs/48 §7） |
| `TERMUX_SSHD` | `-I TERMUX_SSHD 1 -s <subnet> -p tcp --dport 8022 -j ACCEPT`（先删重复）；off 按同形状删 | **外部 owner 链**；daemon/forceap 也管；不协议化 |
| `ip addr replace` / `ip link set` / `iw phy interface add|del` | AP 网卡与地址 | 进程/内核 plumbing，留 diy.sh |
| hostapd / dnsmasq | 启动/停止/pid/leases/log | 进程 plumbing，留 diy.sh |
| `ip_forward` sysctl | 置 1 | 系统开关，留 diy.sh |

### 1.2 旧版的问题

1. 两套 writer（diy.sh 直写 + netctl）抢 FORWARD 头部顺序，netctl 无法审计/清理 `AH_DIY_*`；
2. 旧 `AH_DIY_FWD` 在第 1 条，`ap0` 上启用了白名单/暂停/门户时，diy 的 ACCEPT 会先命中，
   客户端管控被绕过；而 `AH_PAUSE/AH_CLIENTS` 钩子仍会插到 FORWARD（若 `clients.sh` 找到 ap0），
   形成“装了但不生效”的顺序；
3. `off` 按 `-C FORWARD -j AH_DIY_FWD` 精确删钩子：若钩子形态变化（或半启动留下别的形态）会删不掉；
4. 旧 `on` 不调用 netctl，`cleanup-legacy`/`flush`/audit 都不覆盖 AH_DIY_*。

### 1.3 为什么本轮可以只收编两条链（风险可控）

- diy 是人工应急路径，不接 daemon；但 `diy.json` **缺文件即不接管**，旧 diy.sh 与新 netctl 可互相兼容；
- 两条链名、规则内容、`-j` 形态都不变（只有 FORWARD 钩子位置按 §4 有意调整）；
- `local_network` / `TERMUX_SSHD` / 进程 plumbing 保持原样直写，不在 netctl 里新增共享 owner；
- 旧直写完整保留为 legacy 区块，可环境变量或自动探测降级。

---

## 2. 意图：`$AH_STATE_DIR/diy.json`

writer：仅 `tools/diy.sh`（`state_write diy ...`，原子写，经 schema 校验）。
schema：`conf/schema/diy.schema`（除 `v`/`ts` 外全部必填）：

| 字段 | 类型 | 含义 / 生成规则 |
| :--- | :--- | :--- |
| `want` | bool | `1` = `AH_DIY_FWD`/`AH_DIY_NAT` 及钩子生效；`0` = 不激活，reconcile 会 prune 残留 |
| `iface` | str | AP 接口（`DIY_IFC`，默认 `ap0`） |
| `ip` | ipv4 | AP 网关地址（`DIY_IP`/`PHONE_ALIAS_IP`/`192.168.1.1`；`--force` 为 `10.42.0.1`） |
| `prefix` | uint | 前缀（`DIY_PREFIX`/`PHONE_ALIAS_PREFIX`/`24`），netctl 校验 `1..32` |
| `subnet` | str | MASQUERADE 源网段 / SSH allow-list 网段；由 `net24 "$ip4"` 生成（固定 `a.b.c.0/24`，沿用旧语义） |
| `upstream` | str | 上游接口（`ip route get 1.1.1.1` 的 dev；可空 = 旧版“空链”语义） |

- **缺文件 = 不接管**：netctl 完全不碰 `AH_DIY_*`（旧版 diy.sh 直写/滚动升级/外部 owner）。
- **文件存在但 `want=0` 或字段非法**：不激活；reconcile 的 prune 会清掉 `AH_DIY_FWD`/`AH_DIY_NAT`
  的钩子与链，audit 会报 stale。字段防御在 netctl 侧再次执行（接口名字符、IPv4 严格 0-255、
  prefix 1..32、CIDR；`upstream` 非法或等于 `iface` 时按空处理，不注入规则）。
- `diy.sh off` 写 `want=0` 并保留旧 ip/prefix/subnet/upstream（清理元数据；`do_off` 在 STATE
  丢失时也能用旧意图里的 ip 清理 TERMUX_SSHD/路由）。

---

## 3. netctl：builder、顺序、接管范围

### 3.1 生成规则（`nc_emit_diy_rules`）

| 链（表/家族） | 规则（`CHAIN|fam|table|chain|...`） |
| :--- | :--- |
| `AH_DIY_FWD`（filter v4） | `-i <iface> -o <upstream> -j ACCEPT`；`-i <upstream> -o <iface> -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT`；`-j RETURN`（upstream 空时只生成 RETURN） |
| `AH_DIY_NAT`（nat v4） | `-s <subnet> -o <upstream> -j MASQUERADE`（upstream 空时为空链） |

**规则规范形状（audit 对 `iptables -S` 精确比较）**：

- 核心字段在前：`-s` → `-d` → `-i` → `-o` → `-p`；`AH_DIY_FWD` 两条 ACCEPT 无 `-s/-d`，即 `-i ... -o ...`；
- conntrack match 在核心字段之后；**`--ctstate` 的规范打印序是 `RELATED,ESTABLISHED`**：
  `libxt_conntrack.c` 的 `print_state()` 固定按 `INVALID, NEW, RELATED, ESTABLISHED, ...` 位序输出。
  旧 diy.sh 写 `--ctstate ESTABLISHED,RELATED`，真实 `iptables -S` 同样会显示为
  `RELATED,ESTABLISHED`；builder 直接生成规范序（mock 不归一化，所以 legacy 直写仍保留旧字面量）。
- 链名、无 comment、`-j` 形态、规则语义与旧版逐条对应。

### 3.2 钩子与顺序契约

| builtin | 顺序（只列活跃项） | 说明 |
| :--- | :--- | :--- |
| filter FORWARD | `[AH_PAUSE] [AH_CLIENTS] AH_DIY_FWD AHCTL_FWD` | 客户端管控优先；diy 在 `AHCTL_FWD` 之前；钩子仍是裸 `-j AH_DIY_FWD` |
| nat POSTROUTING | `AH_DIY_NAT AHCTL_VIP_POST` | 保持旧版 AH_DIY_NAT 第 1 条（“次序无契约”取保守） |

- **有 clients.json 时**：`nc_hook_order` 的 FORWARD 顺序加入 `AH_DIY_FWD`（`AH_PAUSE → AH_CLIENTS →
  AH_DIY_FWD → AHCTL_FWD`），由 `nc_order_state` 做完整前缀校验；`nc_ensure_hooks` 按前驱插入。
  POSTROUTING（无头部顺序表）用 `AHCTL_VIP_POST` 的 `after=@AH_DIY_NAT` 约束。
- **无 clients.json、仅 diy.json 时**：沿用 legacy anchors/after：
  `AH_DIY_FWD` 的 anchors 为 `AH_PAUSE AH_CLIENTS`（排在外部头部锚点之后，若无锚点则头部），
  `AHCTL_FWD` 的 `after=@AH_DIY_FWD`（保证在 diy 之后、且 diy 不在客户端锚点之前）；
  `AH_DIY_NAT` 头部（anchors 空），`AHCTL_VIP_POST` 的 `after=@AH_DIY_NAT`。
- **缺 diy.json 时**：`nc_hook_defs`/`nc_hook_order`/`nc_chains_for` 与 1.92 完全一致（原断言不改）。
- 旧直写残留（FORWARD 第 1 条的 AH_DIY_FWD、任意位置的 AH_DIY_NAT）在首次带 `diy.json` 的
  reconcile 会被 ensure/prune 重排或清理到契约位置。

### 3.3 接管 / 清理 / 审计 / flush

- `nc_load_diy`：读取意图并做防御校验；`NC_DIY_FILE/WANT/ACTIVE` 等全局，`nc_compute` 每次重算。
- `nc_chains_for`：`NC_DIY_ACTIVE=1` 时把 `AH_DIY_FWD` / `AH_DIY_NAT` 加入受管链（规则纳入
  `nc_table_expected/current` 与 `iptables-restore` 原子重建）。
- `nc_diy_prune_stale [all]`：reconcile 在 snapshot 之后、差异计算之前调用（clients prune 之后）：
  意图未激活（want=0/非法字段）时，先按目标删掉 FORWARD/POSTROUTING 的钩子（`nc_delete_hook_target`
  用 awk 全量读 `-S`，不提前退出），再 `-F`/`-X` 链；有改动重新 snapshot 并写 `changed=1`。
  `all` 用于 flush。
- `nc_diy_stale_audit`：`diy.json` 存在但链未激活而钩子/链还在 → `DRIFT diy stale hook/chain ...`；
  audit 返回非 0。`nc_audit` 同时通过 `nc_table_expected_block` 校验链内容、通过 `nc_hook_state`
  校验顺序。
- `nc_flush`：`nc_load_diy`；`diy.json` 存在时 `nc_diy_prune_stale all`（撤 DIY 链/钩子）；
  缺 `diy.json` 时保持旧行为（外部 owner，不碰）。flush 不改 `diy.json` 意图（与其它意图文件一致）。
- `cleanup-legacy`：**不碰** `AH_DIY_*`（与 1.92 一致；旧规则清理交给 diy.sh off / prune）。

---

## 4. diy.sh 新流程与行为差异

### 4.1 `on`

1. 照旧做前置检查/接口创建/hostapd/dnsmasq/`ip addr`/`ip route replace ... local_network`/
   `ip_forward`/`TERMUX_SSHD`；**这些全部未协议化**。
2. 判定协议路径：`diy_protocol_supported` = 未设 `AH_DIY_LEGACY=1`、`netctl.sh` 存在且含
   `nc_diy_protocol`、`conf/schema/diy.schema` 存在。
3. 协议路径：`state_write diy want=1 ...` → `sh netctl reconcile --force`。
   - 写意图/对账失败：记日志、删 `diy.json`、回退旧版直写（避免“意图 + 直写”双重 ownership）。
4. legacy 路径：删掉可能残留的 `diy.json`，旧版直写 `AH_DIY_*`（行为同 1.91，FORWARD 第 1 条）。
5. 仍按旧顺序写 STATE；`upstream` 为空时照旧日志提示 “NAT left empty”。

### 4.2 `off`

1. 先取 ip/prefix/upstream（STATE → 旧 `diy.json` → `PHONE_ALIAS_IP`/24）。
2. 照旧停 hostapd/dnsmasq、清 `TERMUX_SSHD`、删 `local_network` 路由、`iw dev del`、删 STATE/W。
3. 协议路径：写 `diy.json want=0`（保留旧字段）→ `netctl reconcile --force`；
   netctl prune 按目标清掉 `AH_DIY_FWD`/`AH_DIY_NAT` 的任意钩子/链（**即使 STATE 已丢/半启动**）。
   - 写意图失败：删旧意图 + legacy 直写清理；对账失败：直接 legacy 清理（意图已是 want=0，不会复活）。
4. legacy 路径：删 `diy.json` + 旧版直写清理（`-C/-D`、flush/delete）。

### 4.3 有意的行为差异（诚实清单）

1. **FORWARD 钩子位置变化（协议路径）**：旧 `AH_DIY_FWD` 在 FORWARD 第 1 条 → 现在在
   `[AH_PAUSE] [AH_CLIENTS]` 之后、`AHCTL_FWD` 之前。
   - 默认（白名单关、无 kick/暂停）`AH_PAUSE/AH_CLIENTS` 不生效，行为无差别；
   - 若 ap0 上启用了白名单/暂停/门户（`clients.sh` apply 找到 ap0），旧版 diy 的 ACCEPT 会绕过
     管控；新版先经过 `AH_PAUSE/AH_CLIENTS`，受限设备会被 DROP/门户，符合 docs/48 描述的
     “client allow-list/portal apply to ap0 for free”。这是**有意修正**，也是需要真机评审的点。
   - 纯 legacy 路径仍保持旧位置（第 1 条）。
2. **`diy off` 更彻底**：无论 iface/STATE 是否还在，`diy.json want=0` 都会 prune 全部
   `AH_DIY_FWD`/`AH_DIY_NAT` 钩子与链（旧 `-C` 精确删可能漏掉非标准形态/旧残留）。
3. **`on/off` 会触发一次完整 reconcile**：netctl 同时按当前 `clients.json`/功能组/VPN 意图
   对齐全部受管规则（diy 原本通过 daemon 也会间接发生；应急时若 vpn/tun 状态尚新鲜，
   AHCTL_* 可能同步变化）。测试里无 VPN 状态，AHCTL_* 为空链。
4. **legacy 模式删除 `diy.json`**：`AH_DIY_LEGACY=1` 或旧 netctl/缺 schema 时主动删掉旧意图，
   避免新 netctl 在后台继续按旧 want=1 重建（双重 ownership）。恢复协议路径后 `diy on` 会重写。
5. **非法/损坏 `diy.json`**：文件存在但 want=0/字段非法 → 不激活并 prune 残留；只有**缺文件**才
   完全不管（外部 owner）。
6. **`diy.json` 未进 `state_snapshot`**：`tools/state.sh` 不在写范围；WebUI/API 快照暂不暴露它。

---

## 5. 降级/兼容矩阵

| diy.sh | netctl.sh | `diy.json` | 结果 |
| :--- | :--- | :--- | :--- |
| 旧（直写） | 旧 | 无 | 旧行为 |
| 旧（直写） | 新 | 无 | `diy.json` 缺 → netctl 不接管；旧直写照常，audit 忽略（`test_features` §7） |
| 新（意图） | 旧 / 无 `nc_diy_protocol` / 缺 `diy.schema` | 不写（legacy 路径会删旧文件） | 回退旧版直写；不写 `diy.json` |
| 新 | 新 | 写 `want=1` → `want=0` | 协议路径（正常） |
| 新 + `AH_DIY_LEGACY=1` | 新 | 删除 | 强制旧版直写（排查/回退） |
| 新 | 新，意图写/对账失败 | 删除 | on/off 均回退旧版直写并记 `[diy]` 日志 |
| 新（旧直写残留 + `off`） | 新 | 写 `want=0` | reconcile prune 掉旧链/钩子（§6.7 测试） |

**测试/运维接缝（不改变生产默认值）**：`AH_CONFIG`、`AH_STATE_DIR`/`STATE_SCHEMA_DIR`（复用
state.sh）、`AH_LOG`、`AH_DIY_STATE`、`AH_DIY_DIR`、`AH_DIY_HOSTAPD`、`AH_DIY_DNSMASQ`、
`AH_DIY_SYS_IEEE80211`、`AH_DIY_IP_FORWARD_FILE`、`AH_DIY_NETCTL`、`AH_DIY_BOOT_SLEEP`/
`AH_DIY_DHCP_SLEEP`/`AH_DIY_OFF_SLEEP`。生产默认路径/命令不变；`AH_DIY_LEGACY` 与
`AH_DIY_NETCTL` 仅供降级/测试。

---

## 6. 测试

### 6.1 新增 `tests/test_diy.sh`（离线 mock 内核，140 断言）

假 iw/hostapd/dnsmasq + 假 ip 包装（拦截 `addr replace`/`route del`，其余交 `tests/mockbin/ip`），
覆盖：

1. `diy on`（无 clients.json、外部 AH_PAUSE）：`diy.json` 六字段 + schema；plan/内核 3+1 规则；
   FWD/NAT 钩子顺序；外部 AH_PAUSE 保留；TERMUX_SSHD 去重直写；`local_network` 路由、addr、
   ip_forward、STATE、status；audit in sync。
2. 幂等：重复 on 不重写 iptables/不追加日志；普通 reconcile 不重写表。
3. 与 clients 协议共存：真实 `clients.sh apply`（白名单+暂停）→
   `[AH_PAUSE] → [AH_CLIENTS] → AH_DIY_FWD → AHCTL_FWD`；AH_PAUSE 规则语义；audit。
4. `netctl flush`（diy.json + clients.json 存在）：撤 AH_DIY_*/客户端链/AHCTL_*；意图保留；
   reconcile 按意图重建；audit。
5. `diy off`：want=0、保留旧字段；AH_DIY_* 清空；clients 链保留且恢复
   `[AH_PAUSE][AH_CLIENTS] AHCTL_FWD`；TERMUX/路由/接口/STATE 清理；audit；随后 clients clear 清干净。
6. `diy on --force`：intent 10.42.0.1/24、subnet 10.42.0.0/24；**clients 意图先于 on** 时仍按
   `[AH_PAUSE][AH_CLIENTS] AH_DIY_FWD AHCTL_FWD`；TERMUX 用 10.42.0.0/24；off + 重复 off 幂等。
7. 旧直写残留 + `want=0`：audit 报 `DRIFT diy stale`；`diy.sh off` 清掉链/钩子后 audit sync。
8. `AH_DIY_LEGACY=1`：不写 diy.json、无 iptables-restore；旧形状（含 `ESTABLISHED,RELATED`、
   FORWARD 第 1 条、POSTROUTING 第 1 条）；legacy off 清干净。
9. 旧 netctl（占位脚本无标记）与缺 `diy.schema`：都走 legacy 直写、不写 diy.json。
10. 意图防御：非法 upstream（含 `;`）不注入、仅 RETURN；非法 ip / prefix=33 / subnet 不激活。

### 6.2 更新 `tests/test_features.sh`

- 原 46 断言未改（仍无 clients.json/diy.json）。
- 新增 §7：无 `diy.json` 时 plan 不生成 AH_DIY；手工植入外部 `AH_DIY_FWD/NAT` 链/钩子后
  `reconcile --force` 不动它们、audit 仍 in sync；`flush` 保留外部 AH_DIY 链/钩子。

### 6.3 更新 `tests/test_ownership.sh`

- writer 白名单仍 7 个（diy 仍因 TERMUX_SSHD/local_network 直写 + legacy 区块在列）；
- diy.sh：`AH_DIY_*` 直写只在 `# >>> diy legacy direct-write fallback` / `# <<<` 之间；区块外
  只允许 `TERMUX_SSHD`（iptables）与 `local_network`（route）；仍不碰 AHCTL/table 2001/ip rule；
  断言 diy.json/netctl/reconcile/AH_DIY_LEGACY/nc_diy_protocol；
- netctl：不再断言“不碰 AH_DIY”；改为断言读取 diy.json、有 `nc_diy_protocol` 与
  `nc_emit_diy_rules`、生成 AH_DIY_FWD/AH_DIY_NAT；仍不碰 TERMUX_SSHD/local_network；
- schema 循环加入 `diy`。

### 6.4 结果（Windows/MSYS，离线 mock 内核）

| 测试 | 结果 | 说明 |
| :--- | :--- | :--- |
| `tests/test_diy.sh`（新） | **140 / 0** | 见 §6.1；`sh -n` 通过 |
| `tests/test_ownership.sh` | **69 / 0** | 原 55 → 69（更新 diy/netctl 门禁 + schema） |
| `tests/test_features.sh` | **54 / 0** | 原 46 → 54（新增 §7 外部 AH_DIY 兼容） |
| `tests/test_clients.sh` | **未完成**（被 lead 叫停） | 已跑到 §6 `kick/unkick`，中止前无 `✗`；原断言未改，未重跑完（lead 最终全量跑） |
| `tests/test_netctl.sh` | **未完成**（被 lead 叫停） | 已跑到 §5 `VPN absent`，中止前无 `✗`；原断言未改，未重跑完（lead 最终全量跑） |
| `sh -n` | 通过 | `tools/diy.sh`、`tools/netctl.sh`、`tests/test_diy.sh`、`tests/test_ownership.sh`、`tests/test_features.sh` |
| `tests/run.sh`（全量） | **未跑** | 按任务要求只跑相关测试 |
| 设备实测 / SSH | **未做** | 任务禁止 SSH 设备；不改版本、不 commit |

- 未新增 `| grep -q` 管道：新增扫描用 awk 读完整 `-S`；diy.sh 只有原有 `grep -q` 直接读文件。
- mock 与真实内核的形状差异风险见 §7；`test_diy` 的 `--ctstate RELATED,ESTABLISHED` 按 xtables
  规范序断言（legacy 路径按旧字面量断言）。

---

## 7. 风险、验证缺口与回滚

**风险 1（最高）：真实 `iptables -S` 的 conntrack 规范序。**
- builder 按 `libxt_conntrack.c::print_state()` 的固定位序输出 `RELATED,ESTABLISHED`
  （源码顺序：INVALID → NEW → RELATED → ESTABLISHED → UNTRACKED → SNAT → DNAT），
  旧版 `ESTABLISHED,RELATED` 在真实内核里同样打印为 `RELATED,ESTABLISHED`。
- 若设备是 nft 兼容层/其它版本导致 `-S` 显示为 `ESTABLISHED,RELATED` 或重排 matches，
  `netctl audit` 会报 `DRIFT iptables 4/filter` 并每轮重下发（语义仍相同）。
  本轮未 SSH 设备验证；修复只需改 `nc_emit_diy_rules` 的字符串。
- 验证方法：真机 `diy on` 后 `iptables -S AH_DIY_FWD`、`iptables -t nat -S AH_DIY_NAT`、
  `netctl audit`，与 `netctl plan` 对比。

**风险 2：FORWARD 钩子位置是有意的行为变化。**
- 若 ap0 上启用了白名单/受限页面/暂停，旧 diy 绕过管控；新版会先被 `AH_PAUSE/AH_CLIENTS` 处理。
  对“默认全放行”的应急场景无影响；若有人依赖旧 diy 无视白名单，需要知悉（可用
  `AH_DIY_LEGACY=1` 临时走旧位置，或另行评审是否回退）。
- 真机验证需谨慎（可能断掉测试客户端）：先在可断网环境备份 `iptables -S`、`ip route show table
  local_network`、`TERMUX_SSHD`、`ah_state/{clients,diy}.json`，再演练 `diy off/on`。

**风险 3：reconcile 锁被占时可能“跳过”。**
- `nc_locked` 在 `netctl.lock` 忙时记 `reconcile lock busy, skipped` 并 **exit 0**；`diy.sh` 的
  `protocol_rules_on/off` 只看 rc，因此这次 on/off 可能未立即落内核。意图已写盘，下一轮
  netctl reconcile（daemon/其它意图调用）会按 digest/意图补；极端情况下 off 后链会短暂残留。
  与 clients 协议同类风险；本轮未改锁语义。可通过 `netctl audit` 确认，必要时
  `netctl reconcile --force`。

**风险 4：旧直写残留与首次切换。**
- 旧版 diy.sh 留下的 FORWARD 第 1 条 `AH_DIY_FWD` / POSTROUTING 第 1 条 `AH_DIY_NAT`：
  新 `diy off`（want=0）会 prune；新 `diy on`（want=1）会按契约重排并原子替换链内容。
- 旧直写无 `diy.json` 时新 netctl 完全不碰（`test_features` §7 验证）。

**风险 5：legacy 区块/直写范围。**
- `test_ownership.sh` 约束 `AH_DIY_*` 直写只在 legacy 区块；TERMUX_SSHD/local_network 仍允许
  直写（设计边界）。若以后把这两项也协议化，需要另立任务并同步 daemon/forceap。

**未做/后续（诚实清单）**：
1. 真机 `diy on/off`、`--force`、与白名单/受限页面/暂停共存的演练未做（禁止 SSH）。
2. `local_network` 路由、`TERMUX_SSHD`、hostapd/dnsmasq/addr/sysctl 未协议化（docs/48 §7 边界）。
3. `state_snapshot` / WebUI / `smoke.sh` 未纳入 `diy.json`（均不在写范围）。
4. 未跑全量 `tests/run.sh`；`test_clients.sh`/`test_netctl.sh` 本轮运行中被 lead 叫停，未取得
   完成计数（中止前无失败；由 lead 最终全量跑确认）。未改 `module.prop`/版本、未 commit。
5. `diy.json` 仅含防火墙所需字段；channel/ssid/test 等仍在 `$STATE`（不参与 netctl 决策）。
6. `cleanup-legacy` 不主动清 `AH_DIY_*`（由 `diy.json` prune / `diy off` 负责）。

**快速回滚**：
1. 恢复 1.92 的 `tools/diy.sh` 与 `tools/netctl.sh`（新 netctl 在**无 `diy.json`** 时也兼容旧 diy）。
2. `rm -f /data/local/tmp/ah_state/diy.json`（必须删，避免新 netctl 继续按意图接管）；
   如旧 diy 规则已被 prune，运行旧 `tools/diy.sh on` 重新直写；
   临时应急也可在当前版本：`AH_DIY_LEGACY=1 sh tools/diy.sh off`（删意图并走旧直写清理），
   再 `AH_DIY_LEGACY=1 sh tools/diy.sh on`。
3. `sh tools/netctl.sh audit` 确认 AHCTL/客户端链 in sync；diy 链在无 diy.json 时按外部 owner 忽略。

**上线顺序建议**：一起拷 `conf/schema/diy.schema`、`tools/netctl.sh`、`tools/diy.sh` 最稳；
若分批：先 schema + 新 netctl（无 diy.json 时与 1.92 完全一致，旧 diy 直写仍生效），再 diy.sh。
不要手工预写/伪造 `diy.json`（schema 严格；非法值会 prune 链）。首次 `diy on` 后看
`[diy]`/`[netctl]` 日志与 `netctl audit`、`iptables -S AH_DIY_FWD`。

**证据文件**：`tests/test_diy.sh`、`tests/test_features.sh`、`tests/test_ownership.sh`、
`conf/schema/diy.schema`；关键实现：`tools/netctl.sh`（`nc_load_diy` / `nc_emit_diy_rules` /
`nc_diy_prune_stale` / `nc_diy_stale_audit` / `nc_hook_defs` / `nc_hook_order` / `nc_flush`）、
`tools/diy.sh`（`diy_protocol_supported` / `protocol_rules_on` / `protocol_rules_off` /
`legacy_rules_on` / `legacy_rules_off`）。

---

## 9. lead 集成后记（1.93）

- 真机：设备原无 `diy.json` → `netctl audit` 保持 in sync（新 netctl 对无意图 diy 完全不碰，兼容旧 diy）；`clients.sh apply` 后仍 `audit in sync`（clients 协议与新 diy builder 共存）。
- **未做真机 `diy on/off`**（会改应急 AP/共享路由，当前在线 PC 不能断）；真机只验证“无 diy.json 兼容 + audit”；`diy` 意图/规则/顺序/降级全部为离线 mock（test_diy 140/0、ownership 69/0、features 54/0、clients 106/0、netctl 125/0）。
- WSL/全量最终结果见 docs/49 §4（1.93 后续）或 commit；`local_network`/`TERMUX_SSHD`/plumbing 仍留 diy.sh（docs/48 §7 边界，未做部分）。

