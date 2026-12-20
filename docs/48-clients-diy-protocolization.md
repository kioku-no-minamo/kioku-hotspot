# 48. 旧账收敛：clients.sh / diy.sh 协议化（1.92 候选，2026-12-19）

> [← 文档索引](README.md) · [← 30 遗留项](30-leftovers-2026-12-17.md) · [← 36 §7](36-round8-2026-12-17.md) · [← 44 NETMON_DNS=0](44-netmon-dns0-2026-12-19.md)
>
> 任务：把 `tools/clients.sh`（白名单 / 客户端上限 / 踢人 / 暂停 / 受限页面）与
> `tools/diy.sh`（人工应急 AP）从“直接写 iptables / ip rule”改为“意图 JSON → `netctl` builder”。
> 高风险、保守交付：**不改在线客户端行为**；先审计与方案，再做最小安全可验证的一块；diy 若太难只做方案。
>
> **本轮结论（TL;DR）**
> - ✅ **clients.sh 已全量协议化**：`apply` / `clear` 只写 `ah_state/clients.json` 意图 + 调
>   `netctl.sh reconcile`；`AH_CLIENTS`(filter v4+v6) / `AH_PAUSE` / `AH_PORTAL` 由 netctl 生成。
>   保留旧版直写作为**降级 fallback**（`AH_CLIENTS_LEGACY=1` 或旧 netctl/缺 schema）。
> - ✅ **顺序契约保持**：FORWARD 头部 `AH_PAUSE → AH_CLIENTS → AHCTL_FWD`；INPUT `AH_CLIENTS`；
>   nat PREROUTING 头部 `AH_PORTAL → AHCTL_VIP_PRE → AHCTL_DNS → AHCTL_PFWD`；v6 `AH_CLIENTS → AHCTL_FWD6`。
>   钩子仍带 `-i <AP接口>`，链名/规则语义与旧版一致；audit 纳入客户端链。
> - ✅ **未改 diy.sh**：只完成审计 + 后续方案（§7 明确写“未做”）。原因见 §1.2/§7：共享
>   `local_network` / `TERMUX_SSHD` 的所有权以及应急路径不可在线回归，风险高于收益。
> - 测试（离线 mock 内核，Windows/MSYS）：`test_clients.sh` **106/0**（新）、`test_ownership.sh`
>   **55/0**、`test_features.sh` **46/0**、`test_netctl.sh` **125/0**（后两者原断言未改）。
>   未 SSH 设备、未跑全量 `tests/run.sh`、未改 `module.prop`/版本号、未 commit。
> - 未改（按写范围）：`tools/diy.sh`、`src/ahnetd`、`stabilityd`、`dns-rtt`、`dns-report`、`vipmap`、
>   `manifest`、`README`、`module.prop`、`tools/smoke.sh`。

---

## 0. 范围与写范围

允许并实际修改的文件：

| 文件 | 改动 |
| :--- | :--- |
| `tools/clients.sh` | 新增 `clients.json` 意图路径（apply/clear）；旧版直写收进 legacy 降级区块；测试/降级环境变量接缝 |
| `tools/netctl.sh` | 读取 `clients.json`；生成 `AH_CLIENTS`(v4+v6)/`AH_PAUSE`/`AH_PORTAL`；头部顺序校验/修正；stale prune；audit；flush |
| `conf/schema/clients.schema` | **新增**（clients.json 契约） |
| `tests/test_clients.sh` | **新增**（106 断言，覆盖意图/顺序/幂等/clear/kick/pause-only/flush/降级） |
| `tests/test_ownership.sh` | 更新：clients 直接写限定 legacy 区块；netctl 接管客户端链；仍不碰外部 owner |
| `tests/test_features.sh` | 仅注释澄清（该文件不写 clients.json，故仍按外部 owner 语义断言；语义未变） |
| `docs/48-clients-diy-protocolization.md` | 本文 |

**未改**：`tools/diy.sh`（只审计，见 §7）、`tools/smoke.sh`（不在写范围；见 §6.3）、
`src/ahnetd`、`stabilityd`、`dns-rtt`、`dns-report`、`vipmap`、`manifest`、`README*`、`module.prop`。

> 版本号保持 1.91 不动；“1.92”是按任务口径的候选编号，发布时由 lead 统一升版。

---

## 1. 审计：旧实现的直接写入与风险

### 1.1 clients.sh（旧版，1.91）

直接写内核的位置（全部在 `iptables` / `ip6tables`）：

| 链 | 钩子 | 规则语义 |
| :--- | :--- | :--- |
| `filter AH_PAUSE` | `FORWARD -i <AP> -j AH_PAUSE`（插到 **第 1 条**） | 对每个 paused MAC：`-m mac --mac-source M ! -d <AP>/24 -j DROP`（只断外网，保留局域网） |
| `filter AH_CLIENTS` | `INPUT -i <AP> -j AH_CLIENTS`、`FORWARD -i <AP> -j AH_CLIENTS`（插到第 1 条；随后 pause 再顶到最前） | allowed 的每 MAC `-m mac --mac-source M -j RETURN`；若 portal：每个 blocked MAC 放行 `udp/67`、`udp/53`、`tcp/53`、`tcp/<PORTAL_PORT>`，再 `RETURN`；链尾 `-j DROP` |
| `ip6tables filter AH_CLIENTS` | `INPUT -i <AP> -j AH_CLIENTS`、`FORWARD -i <AP> -j AH_CLIENTS` | allowed 每 MAC `RETURN`，链尾 `DROP`（v6 不能 DNAT 到 v4 提示页，直接断） |
| `nat AH_PORTAL` | `PREROUTING -i <AP> -j AH_PORTAL`（插到第 1 条） | 每个 blocked MAC：`-p tcp --dport 80 -j DNAT --to-destination <AP_IP>:<PORTAL_PORT>` |

其它行为（必须保留）：

- `apply` 的输入：`config.conf` 的 `CLIENT_WHITELIST` / `CLIENT_PORTAL` / `MAX_CLIENTS`、`clients.allow`、
  `/data/local/tmp/ah_clients.block`（kick 到期时间戳）、`ah_clients.pause`、`iw dev <AP> station dump`。
- `allowed = 已连接设备 − (kick 未过期) − (白名单开启时不在 clients.allow)；再按 MAX_CLIENTS 截断`。
- `blocked = 已连接但不在 allowed`；`portal = 白名单开 & CLIENT_PORTAL=1 & blocked 非空 & 有 AP_IP`。
- 幂等：`sig = ifc|allowed|blocked|portal|paused` 写 `/data/local/tmp/ah_clients.sig`；未变直接返回。
- `policy_active` 为假（白名单关、上限 0、无 kick）时：清 `AH_CLIENTS`/`AH_PORTAL`，但 `AH_PAUSE` 仍生效。
- `clear`：撤 `AH_CLIENTS`(v4+v6) 与 `AH_PORTAL`、停 portal 服务；**不删 `AH_PAUSE`**。
- portal 进程（`tools/portal.sh start/stop/status`）由 clients.sh 管理（不是规则）。

**旧实现的问题**：同一套“客户端管控策略”有第二个 writer（`clients.sh`），与 netctl 各自抢
FORWARD/PREROUTING 头部顺序；netctl 只能把 `AH_PAUSE`/`AH_CLIENTS` 当静态锚点，无法校验它们
的规则/顺序；`netctl cleanup-legacy`/audit/flush 都不覆盖它们；两个 writer 对 `iptables-restore`
原子性的收益也被绕开。旧 `apply` 在 `policy_active=0` 时每轮 daemon 循环都 `clear + apply_pause`
（有 churn）。

### 1.2 diy.sh（未改，只审计）

直接写内核/路由的位置：

| 资源 | 旧写法 | 共享/冲突面 |
| :--- | :--- | :--- |
| `filter AH_DIY_FWD` | `FORWARD -j AH_DIY_FWD` 插第 1 条；链内 `-i ap0 -o <up> ACCEPT`、回程 `ESTABLISHED,RELATED ACCEPT`、`RETURN` | 独立链，但挂在 FORWARD 头部，会绕过/先于 netctl 与 `AH_PAUSE`/`AH_CLIENTS`（diy 是应急 AP，白名单/客户端管控仍会由 `clients.sh` 找 `ap0` 生效，顺序未协调） |
| `nat AH_DIY_NAT` | `POSTROUTING -j AH_DIY_NAT` 插第 1 条；`-s <DIY /24> -o <up> MASQUERADE` | 独立链；与 netctl 的 nat POSTROUTING 钩子（VIP_POST）次序无契约 |
| `local_network` 路由 | `ip route replace <DIY /24> dev ap0 table local_network`；`off` 时 `ip route del` | **共享表**：`daemon.sh` / `forceap.sh` 也写 `local_network`；需要确认删除边界（不能清掉正常热点网段） |
| `TERMUX_SSHD` | `-I TERMUX_SSHD 1 -s <DIY /24> -p tcp --dport 8022 -j ACCEPT`；`off` 时按同样形状删 | **外部 owner 链**（Termux sshd）；daemon/forceap 也管；netctl 明确不碰 |
| `ip addr replace` / `ip link` / `iw phy interface add|del` | AP 网卡与地址 | 进程/内核 plumbing，不属于 netctl 策略（应留在 diy.sh） |
| hostapd / dnsmasq | 启动/停止/pid/leases | 进程 plumbing，不属于 netctl |
| `ip_forward` sysctl | 置 1 | 系统开关，不属于 netctl |

为什么本轮**不做 diy**：

1. 它是 **system_server 挂掉时的手工应急路径**，无法在正常在线设备上无风险回归；本轮又不允许 SSH 设备
   做故障注入。
2. 三个共享面（`local_network` 表路由、`TERMUX_SSHD` 外部链、FORWARD 头部钩子）都涉及其它 owner；
   仅把 `AH_DIY_*` 搬进 netctl 会形成“半改”：diy 仍需直接写 route/TERMUX_SSHD，并且 netctl 要新增
   “diy 模式”（与 daemon 不共存），复杂度/风险都高于收益。
3. 目标允许“diy 若太难只做方案/审计，不要半改”。因此 **`tools/diy.sh` 一字未改**，后续最小步骤见 §7。

---

## 2. 方案：clients 意图 → netctl builder

### 2.1 意图文件 `$AH_STATE_DIR/clients.json`

writer：仅 `tools/clients.sh`（`state_write clients ...`，原子写）。
schema：`conf/schema/clients.schema`（除 `v`/`ts` 外全部字段）：

| 字段 | 类型 | 含义 / 生成规则 |
| :--- | :--- | :--- |
| `want` | bool | 1 = ACL 策略生效（白名单开 / MAX_CLIENTS>0 / 有未过期 kick）；0 = 不建 `AH_CLIENTS`/`AH_PORTAL`（paused 仍可单独生效） |
| `iface` | str | 当前 AP 接口（`ap_iface()`）；无 AP 时可保留旧值以维持 `AH_PAUSE`（见 `clear`） |
| `allowed` | str | 规范化的小写 MAC 列表（空格分隔、去重）：与旧 `build_allowed` 完全相同的集合与顺序 |
| `blocked` | str | 规范化的小写 MAC 列表：与旧 `build_blocked` 相同（已连接但不在 allowed） |
| `paused` | str | 规范化的小写 MAC 列表：来自 `ah_clients.pause`（`#`/空行忽略） |
| `portal` | bool | 1 = 受限页面策略生效（等价旧 `portal=1` 条件，规则内再校验 blocked/portal_ip） |
| `portal_ip` | ipv4 | 受限页面 DNAT 目标 IP（旧 `ap_ip`；portal=0 时可空） |
| `portal_port` | uint | `PORTAL_PORT`（默认 8088） |
| `subnet` | str | `AH_PAUSE` 的局域网例外网段（`a.b.c.0/24`，由 `ap_ip` 前 3 段生成；空 = 不装暂停） |

**缺文件 = 不接管**：`clients.json` 不存在时，netctl 在 FORWARD/PREROUTING 仍沿用 1.91 的
“外部锚点 + 旧规则”逻辑，不创建/不删除/不审计 `AH_CLIENTS`/`AH_PAUSE`/`AH_PORTAL`。
这保证：旧 `clients.sh` + 新 `netctl`、滚动升级、旧规则残留都不会被新 netctl 误删。

### 2.2 netctl 接管后的链/规则（与旧版逐条对应）

> 命名说明：任务描述里写作 `AHCTL_CLIENTS/AHCTL_PAUSE/AHCTL_PORTAL`；按“保持现有链名/锚点”的要求，
> 实际继续使用现有链名 `AH_CLIENTS` / `AH_PAUSE` / `AH_PORTAL`（不改名，避免影响旧规则清理/外部引用）。

| 链（表/家族） | 生成规则（`CHAIN|fam|table|chain|…`） | 注释/顺序 |
| :--- | :--- | :--- |
| `AH_CLIENTS`（filter v4） | 每个 allowed：`-m mac --mac-source M -j RETURN`；portal 时每个 blocked：`-p udp -m mac --mac-source M -m udp --dport 67 -j RETURN`、`… udp/53`、`… tcp/53`、`… tcp/<port>`；链尾 `-j DROP` | 无注释（与旧版相同，audit 靠 netctl 自有链名） |
| `AH_CLIENTS`（ip6tables filter） | 每个 allowed：`-m mac --mac-source M -j RETURN`；链尾 `-j DROP` | 同旧版 |
| `AH_PAUSE`（filter v4） | 每个 paused：`! -d <subnet> -m mac --mac-source M -j DROP` | 无注释；仅当 `paused` 非空且 iface/subnet 合法 |
| `AH_PORTAL`（nat v4） | 每个 blocked：`-p tcp -m mac --mac-source M -m tcp --dport 80 -j DNAT --to-destination <ip>:<port>` | 无注释；仅 portal 生效时 |

**规则规范形状**（audit 是对 `iptables -S` 的精确比较）：

- 核心字段（`-d`/`-s`/`-i`/`-o`/`-p`）在 matches 之前；matches 保持“先 `-m mac`，后协议 match”的
  存储顺序（旧 `clients.sh` 的 `-m mac … -p udp --dport …` 存储顺序相同）→ 输出形如
  `-p udp -m mac --mac-source aa:… -m udp --dport 67 -j RETURN`；
- `AH_PAUSE` 的 `! -d <subnet>` 属于核心字段，输出在 `-m mac` 之前：
  `! -d 192.168.1.0/24 -m mac --mac-source aa:… -j DROP`；
- MAC 在 `clients.sh` 规范化为小写；xtables 1.8（Android 现代 iptables）的 `xtables_print_mac`
  也以小写 `%02x` 输出；
- `AH_PORTAL` 输出形如
  `-p tcp -m mac --mac-source aa:… -m tcp --dport 80 -j DNAT --to-destination 192.168.1.1:8088`。

### 2.3 钩子与头部顺序契约（`nc_hook_order` / `nc_hook_defs`）

`clients.json` 存在时，netctl 为以下 builtin 强制**头部前缀**（顺序表，缺省/未激活的链不出现）：

| builtin | 头部（只列活跃项） |
| :--- | :--- |
| filter FORWARD (v4) | `[AH_PAUSE] [AH_CLIENTS] AHCTL_FWD` |
| filter INPUT (v4) | `[AH_CLIENTS]` |
| nat PREROUTING (v4) | `[AH_PORTAL] AHCTL_VIP_PRE AHCTL_DNS AHCTL_PFWD` |
| filter FORWARD (v6) | `[AH_CLIENTS] AHCTL_FWD6` |
| filter INPUT (v6) | `[AH_CLIENTS]` |

- 客户端钩子都带 `-i <iface>`（与旧 `clients.sh` 完全一致）：`-A FORWARD -i wlan2 -j AH_CLIENTS`、
  `-A INPUT -i wlan2 -j AH_CLIENTS`、`-A FORWARD -i wlan2 -j AH_PAUSE`、
  `-A PREROUTING -i wlan2 -j AH_PORTAL`。AHCTL 钩子维持裸 `-j AHCTL_*`（规则自身含 `-i`）。
- 校验分两层：
  - **audit**：`nc_hook_state` → `nc_hook_order` → `nc_order_state`：要求该 builtin 的前 N 条规则正好是
    顺序表（每条出现一次、客户端链带正确 `-i iface`）。顺序漂移/重复/缺失都会报 `DRIFT hook …`。
  - **ensure**：`nc_ensure_hooks` 用 `nc_hook_member_state` 逐链只看“到本链为止的前缀”，后面的链由
    各自 def 补齐，避免“后面的钩子未装→前面的钩子被反复删插”；插入位置是顺序表里前驱的
    “当前序号 + 1”，无前驱则插到第 1 条。
- 当 `clients.json` **不存在**：`nc_hook_order` 直接返回失败，`nc_hook_state`/`nc_ensure_hooks` 走
  1.91 原有 anchors/after 逻辑（`AHCTL_FWD` 的 anchors 仍是 `AH_PAUSE AH_CLIENTS`），因此 `test_netctl.sh`
  的既有 104 断言不需修改。

### 2.4 接管/清理/审计/flush

- **prune**（`nc_clients_prune_stale`，reconcile 中 snapshot 之后、差异计算之前）：
  意图里未激活的客户端链（如白名单关后的 `AH_CLIENTS`、清空后的 `AH_PAUSE`、无门户时的 `AH_PORTAL`）
  先删全部钩子，再 `-F`/`-X` 链；只有 `NC_CL_FILE=1` 时才做。prune 有改动时重新 snapshot 并把
  `changed=1` 写入 `netctl.json`。
- **audit**：除原有表/钩子/ip rule/路由对账外：① 客户端链内容纳入 `nc_table_expected_block`；
  ② `nc_clients_stale_audit` 检查“意图未激活但链/钩子还在”的 stale 残留；③ 钩子顺序由
  `nc_hook_state` 的头部前缀校验覆盖。
- **flush**：`clients.json` 存在时，客户端链已归 netctl，flush 会一并撤掉（所有客户端钩子/链）；
  **缺 clients.json 时保持旧行为**（外部 owner，不碰 `AH_PAUSE`，`test_features.sh` 的原断言即此）。
- **cleanup-legacy**：不碰客户端链（与旧版一致）；若旧版直写规则还在而 `clients.json` 已存在，
  下一次 reconcile 会按意图接管（同名链内容被 `iptables-restore` 原子替换；不需要的钩子由 prune 清）。

### 2.5 clients.sh 新流程（apply / clear）

`apply`：

1. `netctl_supports_clients`：`tools/netctl.sh` 存在 + 含 `nc_clients_protocol` 标记 +
   `conf/schema/clients.schema` 存在 + 未设 `AH_CLIENTS_LEGACY=1`。否则走 `legacy_apply`（旧直写）。
2. 计算与旧版相同的 `allowed` / `blocked` / `paused` / `portal` / `portal_ip` / `subnet`。
3. 组装 9 字段签名 `ifc|want|allowed|blocked|portal|portal_ip|port|paused|subnet`；若
   `clients.json` 已存在且 `/data/local/tmp/ah_clients.sig` 与签名一致 → 直接返回（**幂等，不调 netctl**）。
4. `state_write clients …`（schema 校验，失败则记日志返回 1，不改内核），然后
   `sh tools/netctl.sh reconcile`；失败则删 `SIG` 并返回 1（下轮重试）；成功后写 `SIG`。
5. portal 服务仍由 clients.sh 管：portal=1 时 `portal.sh start` + 旧日志；portal=0 时 `stop`；
   want=1 时写旧的 `client policy applied …` 日志。`clear` 时停止 portal、不写 policy applied。
6. 无 AP 接口时：写 `want=0`、清 ACL；沿用旧意图的 `iface`/`subnet` 保留 `AH_PAUSE`（旧 `clear`
   也不删暂停链）；无旧意图则暂停自然不生效。
7. `clear`：`want=0`、`allowed`/`blocked` 清空、`portal=0`，**`paused` 保留** → netctl 撤
   `AH_CLIENTS`(v4+v6)/`AH_PORTAL`，保留 `AH_PAUSE`（与旧行为一致）。

降级/兼容矩阵：

| clients.sh | netctl.sh | 结果 |
| :--- | :--- | :--- |
| 旧（直写） | 旧 | 旧行为 |
| 旧（直写） | 新 | 无 `clients.json` → netctl 走旧锚点逻辑，不接管；旧直写照常 |
| 新（意图） | 旧 | 检测不到 `nc_clients_protocol`（或 schema 缺失）→ `legacy_apply/clear` 直写，降级成功 |
| 新 | 新 | `clients.json` → netctl builder（正常路径） |
| 新 + `AH_CLIENTS_LEGACY=1` | 新 | 强制走 legacy 直写（排查/回退开关） |

### 2.6 测试/运维接缝（不改变生产默认值）

`tools/clients.sh` 新增可覆盖变量（默认值同旧版）：`AH_CONFIG`（= `$MODDIR/config.conf`）、
`AH_STATE_DIR`/`STATE_SCHEMA_DIR`（复用 state.sh 约定）、`AH_CLIENTS_TMP`（= `/data/local/tmp`，
派生 block/active/pause/sig 路径）、`AH_CLIENTS_ALLOW`（= `$MODDIR/clients.allow`）、
`AH_CLIENTS_PORTAL_SH`（= `$MODDIR/tools/portal.sh`）、`AH_LOG`（= `/data/local/tmp/auto_hotspot.log`）。
`has_v6` 从“`command -v` + `/system/bin/ip6tables` 可执行”放宽为“`command -v ip6tables`”，
portal 调用从 `[ -x ]` 改为 `[ -f ]`（本来就用 `sh portal.sh` 执行；生产不受影响，离线测试可注入假 portal）。
生产默认路径/命令不变。

---

## 3. 完成度清单

- [x] `clients.json` schema + netctl loader（字段防御：MAC 校验/小写/去重、iface、IPv4、CIDR、端口范围）。
- [x] netctl 生成 4 类客户端规则 + 条件钩子；头部前缀顺序校验/修正；`-i iface` 保持。
- [x] netctl prune（意图关闭/清除后的旧链/钩子）、audit（内容 + stale + 顺序）、flush（接管后一并撤）。
- [x] `clients.sh apply/clear` 写意图 + reconcile；幂等签名；portal 启停；日志。
- [x] 保留全部 CLI：`apply/clear/list/status/allow/deny/pause/unpause/kick/unkick/mode/portal/max`。
- [x] 保留旧版直写 fallback（legacy 区块 + `AH_CLIENTS_LEGACY=1` + 旧 netctl/缺 schema 探测）。
- [x] `test_clients.sh`（106 断言）、`test_ownership.sh`（55 断言）；`test_features.sh`/`test_netctl.sh` 回归。
- [ ] **diy.sh 未做**（只审计+方案，见 §7）。
- [ ] 未在真机验证（任务禁止 SSH 设备；见 §5/§8）。
- [ ] `tools/smoke.sh` 未加入 clients（不在写范围；且有 legacy 直写区块，加入会误报；见 §6.3）。

---

## 4. 行为保持与有意差异（诚实）

**保持**：

- 链名/钩子语义/顺序：`AH_PAUSE` 仍先于 `AH_CLIENTS`；`AH_CLIENTS` 仍在 `AHCTL_FWD` 前；
  `AH_PORTAL` 仍在 VIP/DNS/PFWD 前；v4+v6 都封；portal 放行端口集合、AH_PAUSE 的 `! -d subnet` 不变。
- `allowed`/`blocked`/`paused`/`portal` 计算与旧 `clients.sh` 相同（含 kick 到期、MAX_CLIENTS 截断、
  whitelist 开且 portal 开才建 AH_PORTAL、policy_active 为假时只留 pause）。
- `apply` 幂等（签名未变不调 netctl、不写内核）；`clear` 撤 ACL/门户、**保留 AH_PAUSE**、停 portal。
- 所有 CLI 输出/用法/`mode`/`portal`/`max` 写 `config.conf` 的行为不变。
- 旧版 `clients.sh` 直写路径原样保留在 legacy 区块（降级时行为同 1.91）。

**有意差异（均需知悉）**：

1. **空链不再常驻**：旧 `apply_pause` 即使 `paused` 为空也会创建空 `AH_PAUSE` 链和 FORWARD 钩子；
   新 builder 只在 `paused` 非空（且 iface/subnet 合法）时创建。规则语义不变；audit 在无暂停时
   不再要求 `AH_PAUSE` 存在。
2. **`clear` / 无 AP 时更彻底**：旧 `clear` 在 AP 接口已消失时删不掉 `-i ifc` 钩子（`-D` 跳过），可能
   留下空链/钩子；新 `clear` 的意图 `want=0` 会让 netctl 按链名清掉所有 `AH_CLIENTS`/`AH_PORTAL`
   钩子与链（无论 iface 是否还在）。`AH_PAUSE` 仍通过旧意图 iface/subnet 保留（与旧 clear 一致）。
3. **`netctl flush` 语义扩展**：`clients.json` 存在时，flush 会同时撤掉 netctl 接管的客户端链/钩子
   （卸载/demo 更干净；旧版 flush 保留它们）。缺 `clients.json` 时完全不变。若手工 flush 后想恢复
   客户端管控：改一下意图/重新 `clients.sh apply`，或等下一次 netctl reconcile（意图仍在）重建。
4. **clients 规则进入 netctl audit**：规则形状按 `iptables -S` 规范生成；见 §5 的风险与回滚。
5. **非法/重复 MAC**：`clients.sh` 在 intent 里规范化（小写、去重、过滤非 MAC）；旧版会把 pause 文件
   里的垃圾行直接交给 iptables（失败）或重复添加。正常输入结果相同。
6. **`cleanup-legacy` 不处理客户端链**：旧直写规则在 `clients.json` 不存在时仍由旧逻辑/旧 clients.sh
   管；`clients.json` 存在后由 reconcile 接管并 prune。
7. **`portal.sh` 调用判断** `[ -x ]` → `[ -f ]`，`has_v6` 去掉 `/system/bin` 硬编码；生产等价。

---

## 5. 风险、验证缺口与回滚

**风险 1（最高）：真实 `iptables -S` 规范形状与预期不一致。**
audit 对 netctl 自有链逐字比较。预期形状基于 xtables 1.8 源码（`print_rule4`：核心字段→matches；
`libxt_mac.c`/`xtables_print_mac` 小写输出）与旧 `clients.sh` 的 match 添加顺序推导：
`-p udp -m mac --mac-source … -m udp --dport 67 -j RETURN` 等。若设备实际是 nft 兼容层/其它版本，
`-S` 可能重排 matches 或大小写不同 → audit 报 `DRIFT iptables`、reconcile 反复重写（语义上规则仍
是同一批，但因精确比较会每 5s 重下发表）。**本轮未 SSH 设备验证**（任务禁止）。
- 缓解：`netctl audit` 会明确报漂移；规则本身语义正确；回滚见下。
- 后续必做：真机 `netctl.sh reconcile --force && netctl.sh audit`、`iptables -S AH_CLIENTS|AH_PAUSE|AH_PORTAL`、
  以及 `clients.sh status` 的 DROP 计数确认；若形状不同，只需调整 `nc_emit_client_rules` 的规范串
  （或按 uid 归一化），不动意图/审计框架。

**风险 2：切换瞬间。**
- 升级前无 `clients.json` → netctl 不接管，旧规则不动；新 `clients.sh` 第一次 `apply` 写意图并
  reconcile（如果旧直写规则的规范形状与预期一致，`nc_table_changed=0`，零重写；不一致则一次
  `iptables-restore` 原子替换同名链）。旧钩子已在正确位置（`-i ifc`、顺序一致）时 ensure 不动它们。
- 若第一次 `apply` 前旧 `clients.sh` 已把规则写乱，新 netctl 会按头部前缀重排（最多 6 轮/钩子）。
- `netctl.lock` 被占时 reconcile 会 skip（返回 0）；意图已落盘，下一次 netctl reconcile（portfwd/vpn 等
  每轮 daemon 会调）会按 digest/TTL 补上；clients.sh 写 `SIG` 前只要求 reconcile rc=0（skip 也是 0）——
  极端情况下下一轮 apply 因签名一致不主动重调，但其它 netctl 调用会补。这是低概率延迟，不是丢策略。

**风险 3：`state_write` / schema 缺失。**
- 缺 schema 或 netctl 无协议标记 → 自动 legacy 降级（不写意图、直写）。
- schema 存在但 `state_write` 失败（磁盘/格式问题）→ 日志报错、返回 1、不 fallback 直写（避免
  “意图 + 直写” 双 ownership 混用）；旧规则不会被新 netctl 误删（若 clients.json 之前不存在）。
- 回滚：恢复 1.91 的 `tools/clients.sh`，删除 `$AH_STATE_DIR/clients.json`（和 `ah_clients.sig`），
  重新 `clients.sh apply`；新 netctl 看到无 `clients.json` 即回归旧锚点语义，不碰客户端链。
  临时应急可 `AH_CLIENTS_LEGACY=1 sh tools/clients.sh apply`（手动/脚本调用时）。

**风险 4：diy 未迁移。** 旧 diy 仍直接写 `AH_DIY_*`/`local_network`/`TERMUX_SSHD`；与 netctl 的潜在
顺序/共享表冲突保持原状（docs/30 §6 的边界），本轮未引入新风险，也未消除旧风险。

---

## 6. 测试

### 6.1 新增 `tests/test_clients.sh`（离线 mock 内核，106 断言）

覆盖：

1. 全量意图 apply：白名单 + 受限页面 + 暂停 → `clients.json` 字段/schema、v4 `AH_CLIENTS` 放行/门户
   4 端口/DROP、`AH_PAUSE ! -d /24`、`AH_PORTAL` DNAT、v6 镜像、5 个头部顺序契约、portal start、
   日志、`status`、`audit in sync`。
2. 幂等：第二次 `apply` 不触发 `iptables-restore`、不写新策略日志。
3. `clear`：意图 want=0、ACL/门户撤掉、**AH_PAUSE 保留且仍在 AHCTL_FWD 前**、portal stop、audit。
4. 白名单关 + `unpause`：所有客户端链/钩子清干净、audit。
5. pause-only（白名单关）：`AH_PAUSE` 单独生效、`AH_PAUSE → AHCTL_FWD`、audit。
6. `kick` / `unkick`（白名单关、无门户）：`want=1`、allowed/blocked、完全断网（无 DHCP/DNS 放行）、
   INPUT/FORWARD 钩子、audit。
7. `clients.json` 存在时 `netctl flush` 一并撤客户端链；`AHCTL_` 也清。
8. 降级：`AH_CLIENTS_LEGACY=1 apply/clear` 不写 `clients.json`、无 `iptables-restore`、直写规则形状
   与旧版一致、`AH_PAUSE` 重顶到 `AH_CLIENTS` 前、legacy clear 保留 `AH_PAUSE` 链。

### 6.2 回归/门禁

| 测试 | 结果 | 说明 |
| :--- | :--- | :--- |
| `tests/test_clients.sh`（新） | **106 / 0** | 见上；`sh -n` 通过 |
| `tests/test_ownership.sh` | **55 / 0** | 直接写白名单仍 7 文件；clients.sh 直写全部落在 legacy 区块；netctl 接管 clients；仍不碰 TERMUX_SSHD/AH_DIY/local_network；clients schema 存在 |
| `tests/test_features.sh` | **46 / 0** | 原断言未改；无 clients.json → flush 保留外部 AH_PAUSE 语义仍成立 |
| `tests/test_netctl.sh` | **125 / 0** | 原断言未改；无 clients.json → 旧钩子/anchor/audit/flush 全部不变 |
| `tests/test_webui_range.sh` | **39 / 0** | 仍能识别 `clients.sh` 的 `set_cfg` 字面量（静态门禁） |
| `sh -n` | 通过 | `tools/clients.sh`、`tools/netctl.sh`、`tests/test_clients.sh`、`tests/test_ownership.sh`、`tests/test_features.sh` |
| `tests/run.sh`（全量） | **未跑** | 按任务要求不跑全量；仅跑上述相关测试（Windows/MSYS，mock 内核） |
| `tools/smoke.sh` | **未在设备/Android 上跑** | 静态检查依赖 `/system/bin/{iptables,ip}` 等设备路径；未改 smoke |
| 设备实测 / SSH | **未做** | 任务禁止 SSH 设备、不改版本、不 commit |

**已更新断言/门禁**：

- `tests/test_ownership.sh`：
  - writer 白名单仍 7 个（clients 因保留 legacy fallback 仍在其中）；
  - 新增：`clients.sh` 的直接 iptables 写**只在** `# >>> clients legacy direct-write fallback` 与
    `# <<< …` 之间；正常路径必须引用 `clients.json` + `netctl.sh` + `reconcile`；`AH_CLIENTS_LEGACY` 存在；
  - 旧“netctl 写入段不碰 AH_CLIENTS/AH_PAUSE/AH_PORTAL”改为“netctl 读取 clients.json 并生成
    AH_CLIENTS/AH_PAUSE/AH_PORTAL”；仍断言不碰 `TERMUX_SSHD`/`AH_DIY`/`local_network`；
  - schema 循环加入 `clients`。
- `tests/test_features.sh`：仅注释说明该文件不写 `clients.json`（外部 owner 语义），断言未改。

### 6.3 关于 `smoke.sh` 门禁

- 未改 `tools/smoke.sh`（不在写范围）。其单写入者门禁当前只列
  `vpnshare/tunshare/stabilityd/netmon/netwatch/vipmap/portfwd`；`clients.sh`/`diy.sh` 本来就不在列表里
  （见 docs/30 §6 / docs/36 §7）。
- 因为 `clients.sh` 仍保留 legacy 直写 fallback（为了旧 netctl/部分部署的安全降级），**现在把
  `tools/clients.sh` 加进 smoke 单写入者列表会直接失败**，所以不能只加名字；等 fallback 真正移除后
  再把 `tools/clients.sh` 加入 smoke 列表。当前由 `test_ownership.sh` 的“直写仅在 legacy 区块 +
  正常路径写意图”门禁兜底。
- 没有新增 `| grep -q` 提前退出管道：新增扫描用 awk 读完整输出；`nc_delete_hook_target` 用 awk
  全量读 `-S`；clients.sh 只保留原有 `echo | grep -Eiq`（小写入，smoke 白名单允许 `-E`）。

---

## 7. 未做：diy.sh（审计 + 后续最小步骤）

**本轮未改 `tools/diy.sh`，不做任何半成品改动。** 后续建议按阶段推进（每步可独立回退）：

1. **意图拆分（只读/写意图，不换 writer）**：新增 `diy.json`（`want`、`iface`=`ap0`、`ip`、`prefix`、
   `subnet`、`upstream`、`test`），由 `diy.sh` 写；先只用于状态/审计，不改规则。
2. **只收编 `AH_DIY_FWD` / `AH_DIY_NAT`**：在 netctl 增 `nc_emit_diy_rules`（仅当 `diy.json want=1` 时生成），
   钩子顺序需明确：diy 是“替代正常热点”的手工模式，`daemon.sh` 不运行；但 `clients.sh` 仍会找 `ap0`。
   需要决定 diy 的 FORWARD 钩子在 `AH_PAUSE/AH_CLIENTS` 之后还是之前（旧版 diy 在 FORWARD 1，会**绕过**
   客户端管控；建议改为 `[AH_PAUSE][AH_CLIENTS]…` 之后，但这是行为变化，需单独评审）。
3. **最后再谈共享资源**：`local_network` 路由与 `TERMUX_SSHD` 白名单涉及 daemon/forceap 的共享所有权，
   netctl 当前明确不碰（test_ownership §7）。可选：① 保留 diy.sh 写这两项（那就不是完全协议化）；
   ② 定义 `diy.json` 驱动的共享 route/allowlist builder，并让 daemon/forceap 也走同一意图（大改，另立任务）。
4. hostapd/dnsmasq/iw/ip addr/sysctl 属进程与网卡 plumbing，应留在 diy.sh，不进 netctl。
5. 验证：离线 mock 覆盖 diy on/off 幂等与钩子顺序；真机只能在确认可断网时做 `diy off/on` 演练，
   并先备份 `iptables -S`/`ip route show table local_network`/`TERMUX_SSHD`。

其它后续：

- 真机验证 clients 规范 `iptables -S` 形状（§5 风险 1）与白名单/门户/暂停/踢人/`clear` 行为。
- 移除 legacy fallback 后：把 clients.sh 从 writer 白名单移出、加入 smoke 单写入者列表；把
  `clients.json` 纳入 `state_snapshot`/`smoke --live` 校验（当前 smoke 的 schema 列表未含 clients）。
- `tests/test_clients.sh` 可在 CI 的 Linux 环境跑；本轮只在 Windows/MSYS mock 内验证。

---

## 8. 改动摘要与回滚

**改动的行为入口**：

- 运行 `clients.sh apply`：写 `ah_state/clients.json` → `netctl reconcile` → netctl 生成客户端链/钩子；
  portal 服务仍由 clients.sh 启停。
- 运行 `clients.sh clear`：意图 `want=0`（保留 paused）→ netctl 撤 ACL/门户、保留 `AH_PAUSE`。
- 运行 `netctl audit`：现在覆盖客户端链/钩子/stale/顺序；`netctl flush`（有 clients.json 时）撤客户端链。
- 运行 `netctl` 且 `clients.json` 不存在：1.91 原行为（兼容）。

**快速回滚（无版本变更、无 commit 的前提下）**：

1. 恢复 1.91 的 `tools/clients.sh`（或 `git checkout -- tools/clients.sh` 之前的版本），
   恢复 `tools/netctl.sh`（可选；新 netctl 在无 clients.json 时也兼容）。
2. `rm -f /data/local/tmp/ah_state/clients.json /data/local/tmp/ah_clients.sig`；
   `sh tools/clients.sh apply`（旧脚本直写）；`sh tools/netctl.sh audit` 确认 AHCTL 仍 in sync。
3. 若只想临时绕过新路径（手动调用）：`AH_CLIENTS_LEGACY=1 sh tools/clients.sh apply`。

**上线顺序建议（若由 lead 部署）**：一起拷 `conf/schema/clients.schema`、`tools/netctl.sh`、`tools/clients.sh`
最稳；若分批：先 `conf/schema/clients.schema` + `tools/netctl.sh`（无 `clients.json` 时新 netctl 与 1.91
行为一致，旧 clients.sh 直写仍生效），再 `tools/clients.sh`。不要手工预写/伪造 `clients.json`。
首次 `clients_apply`（daemon 下一轮，≤30s）写意图并 reconcile；看 `[clients]`/`[netctl]` 日志与
`netctl audit`。回滚时先恢复旧 `clients.sh`、删 `clients.json` 与 `ah_clients.sig`，再 `clients.sh apply`。

**证据文件**：`tests/test_clients.sh`、`tests/test_ownership.sh`、`conf/schema/clients.schema`；
关键实现：`tools/netctl.sh`（`nc_load_clients` / `nc_emit_client_rules` / `nc_hook_order` /
`nc_clients_prune_stale` / `nc_clients_stale_audit` / `nc_flush`）、`tools/clients.sh`
（`intent_apply` / `intent_clear` / `intent_commit` / legacy 区块）。

---

## 9. lead 集成后记（1.92）

- 真机（18:19）：`clients.sh apply` → `clients.json` `{"v":1,...,"want":"0","iface":"wlan2","allowed":"","blocked":"","portal":"0","portal_ip":"","portal_port":"8088","paused":"","subnet":"192.168.1.0/24"}`；`clients list` 白名单=关/上限=0/受限页面=开。
- 首次 audit 紧接 apply 曾看到 `DRIFT clients stale chain 4/filter AH_PAUSE` + `DRIFT hook 4/filter FORWARD -> AHCTL_FWD`（netctl prune 日志 18:19:01）；`netctl reconcile --force` 后 **audit in sync**，随后 `clients.sh apply` 两次均 immediate **in sync**；AH_PAUSE/AH_CLIENTS/AH_PORTAL 在 want=0 时不存在；FORWARD=`-j AHCTL_FWD` 开头，nat PREROUTING=`AHCTL_VIP_PRE → AHCTL_DNS → AHCTL_PFWD`。
- 设备未做真白名单/门户/踢人（会断 PC） → 仅离线 mock 覆盖（test_clients 106/0；ownership 55/0；features 46/0；netctl 125/0）；WSL Ubuntu 同 test_clients 106/0（修了 fake iw 缺 `chmod +x`：Linux dash 不会像 MSYS 自动走 shebang）。
- `diy.sh` 未改（仅 docs §7 分阶段方案）；`clients.sh` 保留 legacy 直写 fallback（`AH_CLIENTS_LEGACY=1`），smoke 单写入者表仍未含 clients（由 ownership 门禁约束 legacy 区块）；**真机白名单语义仍待演练**。


---

## 10. 1.95 真机补测：pause/unpause 实际链 + audit（PC 安全）

2026-12-19 21:34，正常 1.94 设备（`clients.json want=0`、audit in sync）用**假 MAC** `02:aa:bb:cc:dd:ee`（不是 PC）验证 pause 规则形状；PC 始终 ping/解析正常：

- `sh tools/clients.sh pause 02:aa:bb:cc:dd:ee`：
  - `clients.json`：`want=0, paused="02:aa:bb:cc:dd:ee", iface=wlan2, subnet=192.168.1.0/24`；
  - `iptables -S AH_PAUSE`：`-A AH_PAUSE ! -d 192.168.1.0/24 -m mac --mac-source 02:aa:bb:cc:dd:ee -j DROP`；
  - `FORWARD` 头部：`-A FORWARD -i wlan2 -j AH_PAUSE` → `-A FORWARD -j AHCTL_FWD` → `oem_fwd`；
  - `netctl audit` = **in sync**（真实 iptables 形状与 audit 期望一致；无 v6 AH_PAUSE，符合旧语义）；
  - PC ping 10.119.89.206 / 解析 1.1.1.1 正常（假 MAC 规则不影响 PC）。
- `sh tools/clients.sh unpause 02:aa:bb:cc:dd:ee`：`AH_PAUSE` 清空、`FORWARD` 头部回到 `-j AHCTL_FWD`；`clients.json paused=""`；`netctl audit` in sync；PC 正常；`vpn=on`、`probe=ok`。

→ pause 协议化在真机安全场景已实测通过；**白名单（`CLIENT_WHITELIST=1` 全放行表）/受限页面/踢人**真机演练仍会冒断 PC 风险，未做；`diy on/off` 仍未真机（`diy.sh off` 会触及 hostapd/`local_network`/`iw dev`，正常 force-mode 在线时不做）。

## 11. 1.98 真机补测：白名单模式（PC 放行，安全回退）

2026-12-20 13:53:54–13:54:16，用**备份 + detached 20s 自动回退**保护，在当前唯一客户端（PC 80:13:16:8d:e3:b6）上实际启用白名单：
- 备份：`config.conf`、`clients.allow`（当时 absent）、`clients.json`、`ah_clients.sig` → `/data/local/tmp/ah_config_backups/clients-wl-1797746042/`；`wl_safety.sh` 20s 自动还原。
- 写 `clients.allow` = PC MAC；`clients.sh mode on`（config `CLIENT_WHITELIST=1`）→ `clients.sh apply`：
  - `clients list`：白名单=开，PC `允许`；`clients.json want=1 allowed="80:13:16:8d:e3:b6" blocked="" portal=0`；
  - `iptables -S AH_CLIENTS`：`-A AH_CLIENTS -m mac --mac-source 80:13:16:8d:e3:b6 -j RETURN` + `-A AH_CLIENTS -j DROP`；`ip6tables -S AH_CLIENTS` 同形；`list` 显示 `IPv6 封禁: 生效`；
  - `FORWARD` 头：`-i wlan2 -j AH_CLIENTS` → `-j AHCTL_FWD` → `oem_fwd`；`INPUT` 头：`-i wlan2 -j AH_CLIENTS` → `TERMUX_SSHD` → `customize_INPUT`；
  - `netctl audit` = **in sync**；**PC ping/解析/SSH 全部正常**（在当前 SSH 会话内完成 apply → 输出 → 恢复）。
- 显式恢复：kill safety → 还原 config（`CLIENT_WHITELIST=0`）、删 `clients.allow` → `clients.sh apply`：`AH_CLIENTS` 清空、`FORWARD` 首条回 `AHCTL_FWD`、`INPUT` 回 `TERMUX_SSHD`、`clients.json want=0`、audit in sync、PC ping 正常。
- 仍未真机：**受限页面（portal）** 需要 blocked 非空（另一个未授权客户端；当前只有 PC）与 `AH_PORTAL→portal.sh`；**kick/unkick** 真机会短暂断 PC，未做；白名单为开时设备重启/配置持久化未测。黑名单 `blocked` 空 → portal=0 路径在 `test_clients` 离线覆盖。
