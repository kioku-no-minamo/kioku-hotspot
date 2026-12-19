# 50. Go 阶段 2d：路径探针 + VIP 探针执行入 Go（ah-netd pathprobe / vipprobe）（2026-12-19）

> [← 返回文档索引](README.md) · [← 45 vpnprobe 阶段 2c](45-vpnprobe-phase2c.md) · [← 39 第十一轮（阶段 2b）](39-round11-2026-12-18.md)
>
> 目标版本 **1.93**（阶段 2d）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新，本轮只改
> `src/ahnetd/pathprobe.go`（新）、`src/ahnetd/pathprobe_test.go`（新）、`src/ahnetd/vipprobe.go`（新）、`src/ahnetd/vipprobe_test.go`（新）、
> `src/ahnetd/main.go`（仅子命令/usage）、`tools/stabilityd.sh`（仅 `probe_path` / `probe_vip` 区域）、
> `tests/test_pathvip_probe.sh`（新）、`tests/test_netd.sh`（Go 文件清单 + 子命令断言）和本文；
> **未 SSH 设备、未 commit、未跑全量**。
>
> 背景：docs/39 §6 的「VPN / 路径 / VIP 探针」中 VPN 已在 2c 迁入 `vpnprobe`；本轮把 `stabilityd.probe_path` 的
> `ip` 查询执行 + relay/direct/weak 分类、以及 `probe_vip` 的启用/规则/target/ping 执行搬进 Go
> （`ah-netd pathprobe` / `ah-netd vipprobe`）。**状态机、日志、事件、FAILS / VIP_LAST_OK / VIP_TARGET 更新仍留 shell**。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 2d：路径探针** | 新 `ah-netd pathprobe --ifaces ... --health ... --tun-ready ... --latch ...`：执行 `ip -4 rule show`、`ip neigh show dev`、`ip -4 addr show`（邻居缺失时网段 `.100`，同 `nl_client_src`）、`ip route get 1.1.1.1 from <src> iif <ifc>`，判定 relay/direct/weak/unknown；stdout 固定 4 行 KV | 新增 13 个 Go 测试函数；全包 **65 PASS / 0 FAIL / 3 SKIP**（Windows 本机；3 skip 为既有 Linux-only）；`gofmt` / `go vet` 通过 |
| **Go 阶段 2d：VIP 探针** | 新 `ah-netd vipprobe --conf ... --vip-state ...`：VIP_FORWARD/VIP_STATE enabled、`iptables -w 5 -t nat -S` 的 ahctl-vip/ah-vip 注释、VIP_STATE 首行 `cut -f3` target、`ping -c 1 -W 1`；stdout 固定 3 行 KV（`vip_ok`/`vip_target`/`vip_why`） | 新增 10 个 Go 测试函数；同上 |
| **`stabilityd.probe_path`** | 优先 Go（`PATH_PROBE_GO=1` 默认，`=0` 强制旧 shell）；Go 非 0 / 126 / 127 / 输出不合法 → 回落旧 shell 实现（原样保留）。PATH_TS/PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY 落值、PATH_FAILS 计数、`no share iface` 早退、net.json/日志/事件**全部保留** | 新 `tests/test_pathvip_probe.sh`（静态 + fake 运行时）**278/0** |
| **`stabilityd.probe_vip`** | 优先 Go（`VIP_PROBE_GO=1` 默认，`=0` 强制旧 shell）；失败/输出不合法回落旧 shell 实现（原样保留）。VIP_OK/VIP_TARGET/VIP_LAST_OK、vip_ok/vip_degraded 事件与日志**全部保留** | `test_pathvip_probe.sh` 278/0；既有 `test_stability_logic.sh` 用真实 linux/amd64 Go 二进制 **57/0**（5 次 pathprobe + 6 次 vipprobe，见 §4） |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；Android toybox `ip`/`iptables`/`ping` 实机输出与耗时由 lead 验证（§6） | 本轮约束：不要 SSH 设备 |

---

## 1. `ah-netd pathprobe` 设计与契约

### 1.1 用法与输入

```sh
ah-netd pathprobe [--ifaces "wlan2 usb0"] [--health up|down|absent|unknown] \
                  [--tun-ready 0|1] [--latch 0|1] [--ip-bin PATH]
```

- `--ifaces`（= `IFACES`，空格分隔；空 = 无可探接口 → 输出 `unknown` / `no share iface`）。
- `--health`（= `HEALTH_STATE`，缺省 `unknown`）：只有恰为 `up` 才可能期望 relay。
- `--tun-ready`（= `P_TUN_READY`，缺省 `0`）、`--latch`（= `FAILOPEN_LATCH`）：必须 `0`/`1`，否则 exit 2。
- `--ip-bin`：`ip` 可执行文件；缺省 `$AH_IP_BIN`，再退回 PATH 的 `ip`。
- 期望语义与旧 shell 完全一致：`expected=relay` 当且仅当 `health=up && tun-ready=1 && latch=0`；其余 `expected=direct`。
- shell 传参时 `--latch "${FAILOPEN_LATCH:-1}"`：旧 shell 只在 latch 恰为 `"0"` 时期望 relay，空值按 direct（不是 0）处理。

### 1.2 执行（全部经同一个 ip 可执行文件；stderr 丢弃，非 0 退出按空 stdout 处理）

| 步骤 | 命令 | 用途 |
| :--- | :--- | :--- |
| 1 | `ip -4 rule show` | 判断是否有 `20450:` 且其后出现 `iif <ifc> `（与旧 `case *"20450:"*"iif $ifc "*` 同序、同尾随空格；避免 `wlan2` 误配 `wlan20`） |
| 2 | `ip neigh show dev <ifc>` | `nl_client_src` 第 1 步：首个首字段匹配 `[0-9.]+` 且整行含 `lladdr` 的行，取首字段 |
| 3 | `ip -4 addr show`（仅当某 iface 邻居为空时懒加载一次） | `nl_client_src` 第 2 步：首个非 `/32` 地址 → `nl_addr_rows` 同款网段 `.100` 计算（`/24`、`/26`、`/28`、`/16` 等均按无符号 32 位算） |
| 4 | `ip route get 1.1.1.1 from <src> iif <ifc>` | 取 stdout 首行第一个 `dev` 后一个字段 |

- 与旧 shell 的 `2>/dev/null` 对齐：`ip` 非 0 退出**不是**执行失败（按 stdout 继续解析，通常为空）；只有 **ip 无法启动**（找不到/不可执行）或写 stdout 失败才 exit 1 → shell 回落。
- 邻居为空 → `ip -4 addr show` 只查一次（旧 shell 用循环开始时 `nl_refresh` 缓存的 `NL_ADDR`；Go 用即时查询，数据更新一点，解析规则相同）。

### 1.3 判定语义（逐字对齐旧 shell）

```text
expected=relay:
  has204 && dev=sb0  → client_path=relay  path_why="<ifc>: <src> → sb0 (20450)"
  否则                → client_path=weak   path_why="<ifc>: <src> → <dev> (期望 sb0/20450，实际 20450=<0|1>)"
expected=direct:
  !has204 && dev!=sb0 → client_path=direct path_why="<ifc>: <src> → <dev> (直连兜底)"
  否则                 → client_path=weak   path_why="<ifc>: <src> → <dev> (期望直连，实际 20450=<0|1>)"
所有 iface 都没有 src 或 route 首行无 dev → client_path=unknown path_why="no client src" path_ok=1
```

- **循环控制与旧 shell 的 `[ "$weak" = 0 ] || break` 完全一致**：relay/direct 成功会**继续**下一个 iface（最后一个成功 iface 的 src/why 生效）；第一次 weak **立即 break**。这是旧实现的行为，测试 `TestProbePathMultiIface` / `TestProbePathEmptyIfacesAndAddrLazyOnce` 明确锁定。
- `client_src` 只在某 iface 的 `route get` 首行解析出非空 `dev` 后才写入（同旧 `any=1; CLIENT_SRC=$src` 的位置）。
- `→`、全角逗号与中文提示与旧 shell 逐字一致，`net.json` 的 `path_why` 文案不变。

### 1.4 stdout / 退出码

固定 4 行 KV（`shell` 用 `while IFS='=' read -r k v` 解析；`path_why` 可含空格和 `=`，`read` 的最后一个变量拿余下整段）：

```text
path_ok=1
client_path=relay
client_src=10.133.16.207
path_why=wlan2: 10.133.16.207 → sb0 (20450)
```

- `path_ok`：`1` ⇔ 非 weak（relay/direct/unknown）；`0` ⇔ weak。
- 退出码：**0 = 探测完成**（`path_ok=1` 或 `0` 都是有效结果，stdout 总是可解析）；`2` = 参数错；`1` = ip 无法启动/写 stdout 失败（stderr 有原因）。
- `path_ok=0` 是探测结果不是进程失败：shell 据它 `PATH_FAILS++`，**不会**再跑一遍旧 shell（避免一次真实 weak 重复 ip 查询）。只有 Go 非 0（含 126/127、超时 124、旧版 ah-netd 不认子命令 → exit 2）或输出不合法才回落。

### 1.5 shell 助手 `path_probe_go` 的校验（`probe_path` 头部）

- `out=$(timeout 10 "$MODDIR/bin/ah-netd" pathprobe --ifaces "$IFACES" --health "${HEALTH_STATE:-unknown}" --tun-ready "${P_TUN_READY:-0}" --latch "${FAILOPEN_LATCH:-1}" 2>/dev/null)`。
- `rc` 必须 `0`；解析 `path_ok`/`client_path`/`client_src`/`path_why`。
- 校验：`path_ok ∈ {0,1}`；`client_path ∈ {relay,direct,weak,unknown}`；`weak ⇔ path_ok=0`；`relay|direct|unknown ⇔ path_ok=1`；`path_why` 非空。任一不合法 → 返回 1 → 回落旧 shell。
- 助手只写临时变量 `PATH_GO_OK/PATH_GO_CLIENT_PATH/PATH_GO_CLIENT_SRC/PATH_GO_WHY`，**不碰** `PATH_TS`/`PATH_FAILS`/状态变量。
- `probe_path` 拿到结果后：落 `PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY`；`PATH_OK=1 → PATH_FAILS=0`，否则 `PATH_FAILS++`；`return 0`（`PATH_TS` 在函数开头照旧更新）。
- `IFACES` 为空仍由 `probe_path` 早退：`PATH_OK=1; PATH_WHY="no share iface"`、不改 `PATH_FAILS`（同旧逻辑；Go CLI 空 ifaces 直接跑也会输出 `no share iface`，但 shell 不会走到 Go）。
- `PATH_PROBE_GO=0` → 完全不调 Go；`PATH_PROBE_GO` 未设 → 默认 `1`。旧 shell 实现（`ip -4 rule show` / `nl_client_src` / `ip route get` / 分类 / `PATH_FAILS` 更新）**原样保留在 Go 分支之后**。

---

## 2. `ah-netd vipprobe` 设计与契约

### 2.1 用法

```sh
ah-netd vipprobe [--conf PATH] [--vip-state PATH] [--iptables-bin PATH] [--ping-bin PATH]
```

- `--conf`：`config.conf`（缺省 `$AH_MODDIR/../config.conf`，否则可执行文件推导 / `/data/adb/modules/auto_hotspot/config.conf`；shell 总是显式传 `"$CONF"`）。
- `--vip-state`：`VIP_STATE`（缺省 `$AH_VIP_STATE` → `/data/local/tmp/ah_vip.state`；shell 显式传 `"$VIP_STATE"`）。
- `--iptables-bin`：缺省 `$AH_IPTABLES_BIN` → PATH 的 `iptables`；`--ping-bin`：缺省 `$AH_PING_BIN` → PATH 的 `ping`。
- 未知 flag / 空 bin → exit 2。

### 2.2 启用判定（同旧 shell）

- `VIP_FORWARD`：读 `--conf` 全部行，取**最后一个** `VIP_FORWARD=` 开头的行，值去掉空格、CR、双引号后等于 `"1"` 即启用；缺失/不可读 = 未启用。
- 或 `VIP_STATE` **是普通文件**（同 `[ -f ]`：跟随符号链接；目录/FIFO/设备不算；空文件也算启用）。
- 未启用 → 输出 `vip_ok=1 / vip_target= / vip_why=disabled`，**不执行** iptables/ping。

### 2.3 规则 / target / ping

- 规则：`iptables -w 5 -t nat -S`，stdout 去掉所有双引号后含 `--comment ahctl-vip` 或 `--comment ah-vip`。查整张 nat 表（netctl 新规则在 `AHCTL_VIP_PRE/OUT/POST` 自定义链，PREROUTING 只有跳转）。iptables 非 0 退出按空 stdout 处理（→ `rule missing`）；只有无法启动才 exit 1。
- target：`--vip-state` 文件首行（到第一个 `\n`）按 `|` 切第 3 段（`cut -d'|' -f3` 语义：**无 `|` 时取整行**；有 `|` 但不足 3 段为空；`\r` 保留 → 后续校验失败）。
- 校验：target 非空且只含 `[0-9.]`（旧 shell 的字符集检查，不校验 IPv4 语法）→ 才 `ping -c 1 -W 1 <target>`；否则 `vip_ok=0 / vip_why=target invalid`，**不 ping**。
- ping 退出 0 → `ok`；非 0 → `ping failed`；ping 无法启动 → exit 1 → 回落。`ping -c 1 -W 1` 参数与旧 shell 一致。

### 2.4 `vip_why` → shell 动作（状态机全部在 `probe_vip`）

| `vip_why` | `vip_ok` | `vip_target` | shell 行为（与旧实现一致） |
| :--- | :---: | :--- | :--- |
| `disabled` | 1 | 空 | `VIP_OK=1; VIP_TARGET=""`；不改 `VIP_LAST_OK`；不记日志/事件 |
| `rule missing` | 0 | 空 | `VIP_OK=0`；**不更新 `VIP_TARGET`**（保持上一拍值）；`log "⚠ vip probe: VIP DNAT rule missing (comment ahctl-vip/ah-vip)"`；`VIP_LAST_OK=1` 时 `event vip_degraded "rule missing"`；`VIP_LAST_OK=0` |
| `target invalid` | 0 | 原样 target（可为空/含非法字符） | `VIP_TARGET=$vip_target; VIP_OK=0`；按 `VIP_LAST_OK` 发/记 `vip probe failed (target <target 或 ?>)` |
| `ping failed` | 0 | target | 同上（`VIP_OK=0`） |
| `ok` | 1 | target | `VIP_TARGET=$vip_target; VIP_OK=1`；`VIP_LAST_OK!=1` 时 `log "· vip probe recovered (target ...)"` + `event vip_ok "<target>"` |

- 之后统一 `VIP_LAST_OK=$VIP_OK`；`VIP_TS` 在函数开头照旧更新。
- 空 target 的失败日志/事件 detail 用 `target ${VIP_TARGET:-?}` → `target ?`（同旧 shell）。

### 2.5 stdout / 退出码

```text
vip_ok=1
vip_target=10.0.0.2
vip_why=ok
```

- `vip_ok`：`1` ⇔ `ok` 或 `disabled`；`0` ⇔ `rule missing`/`target invalid`/`ping failed`。
- 退出码：**0 = 判定完成**（`vip_ok=1` 与 `0` 都是有效结果）；`2` = 参数错；`1` = iptables/ping 无法启动或写 stdout 失败（stderr 有原因）。
- shell 助手 `vip_probe_go` 校验：`vip_ok ∈ {0,1}`；`vip_why ∈ {disabled, rule missing, target invalid, ping failed, ok}` 且与 `vip_ok` 一致；`ok`/`ping failed` 时 target 必须非空且只含 `[0-9.]`；`target invalid` 时 target 任意；`disabled`/`rule missing` 时 target 忽略。不合法 → 返回 1 → 回落旧 shell。
- 助手只写 `VIP_GO_OK/VIP_GO_TARGET/VIP_GO_WHY`，**不碰** `VIP_OK/VIP_TARGET/VIP_LAST_OK`、不调用 `log`/`event`。
- `VIP_PROBE_GO=0` → 不调 Go；未设 → 默认 `1`；旧 shell 实现（`sed` 读 VIP_FORWARD、`[ -f VIP_STATE ]`、`iptables -w 5 -t nat -S | tr -d '"'`、`vip_rule_present`、`head -1 | cut -d'|' -f3`、`ping -c 1 -W 1`、日志/事件/VIP_LAST_OK 更新）**原样保留在 Go 分支之后**。

---

## 3. `stabilityd` 集成（只改 probe_path / probe_vip 区）

```text
probe_path:
  now; PATH_TS=now; 状态变量初始化（同旧）
  IFACES 为空 → PATH_WHY="no share iface"; return（不改 PATH_FAILS）
  [Go 优先] -x bin/ah-netd && PATH_PROBE_GO=1 && 助手存在：
      path_probe_go（timeout 10 ah-netd pathprobe ...，rc/KV 校验）
      → PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY；PATH_OK=1 → PATH_FAILS=0，否则 +1；return
  → 旧 shell 实现（原样）

probe_vip:
  now; VIP_TS=now
  [Go 优先] -x bin/ah-netd && VIP_PROBE_GO=1 && 助手存在：
      vip_probe_go（timeout 10 ah-netd vipprobe --conf ... --vip-state ...，rc/KV 校验）
      disabled → VIP_OK=1/VIP_TARGET=""; return
      rule missing → 旧日志/事件/VIP_LAST_OK 逻辑；return
      其余 → VIP_TARGET/VIP_OK + 旧恢复/失败日志/事件；VIP_LAST_OK=VIP_OK；return
  → 旧 shell 实现（原样）
```

- 新增助手 `path_probe_go` / `vip_probe_go` 与 `vip_rule_present` / `probe_path` / `probe_vip` 相邻；`test_stability_logic.sh` 只 `sed` 抽取 `probe_path`、`vip_rule_present`、`probe_vip`（不含新助手），因此用 `command -v path_probe_go` / `command -v vip_probe_go` 守卫：提取测试仍走**旧 shell 回落路径**（继续回归旧实现），真实 stabilityd 里函数存在 → 走 Go。**这是有意的**：要验证 Go 路径，用新 `test_pathvip_probe.sh` 或把助手一起 eval（§4 的 WSL 证据）。
- `PATH_PROBE_GO` / `VIP_PROBE_GO` 默认 `1`；设为 `0` 强制旧路径（可在 config.conf 或 stabilityd 环境设置）。
- 未改：`VPN_PROBE_GO`/probe_vpn、DNS 探针、decide、主循环/wake、net.json 写者；未新增 `| grep -q` 提前退出管道（smoke 门禁 `pipe_bad=0`）。

---

## 4. 测试

### 4.1 Go（本机 Windows + Go 1.27.5；`GOTOOLCHAIN=local`）

- `gofmt -l .` → 空；`go vet ./...` → rc0；`go test -count=1 -v ./...` → **65 PASS / 0 FAIL / 3 SKIP**（3 skip 为既有 Linux-only：
  `TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`）。基线 42 PASS，本轮 **+23** 个顶层测试函数。
- **pathprobe（13）**：
  - `TestParsePathProbeArgs`（默认值、`=` 形式、多 iface、`AH_IP_BIN`、`--ip-bin` 覆盖、坏参数/默认值校验）；
  - `TestPathRulesHave20450`（`20450:` 子串顺序/尾随空格/wlan2 vs wlan20/多规则）；
  - `TestPathNeighborSrc`（lladdr 首行、跳过非点分/无 lladdr）；
  - `TestPathFallbackClientSrc`（标准多行 `ip addr`、一行 dev 形式、/24 /26 /28 /30 /16、跳过 /32、IPv6 忽略、坏前缀）；
  - `TestPathRouteDev`（首行 dev、无 dev、第二行 dev 不算、尾随 dev）；
  - `TestProbePathRelayAndDirect`（11 个表项：relay ok / 缺 20450 / 错 dev / 无 20450+sb0 / absent / tun not ready / latch / unknown / direct 残留 20450 / direct 仍 sb0 / 两者皆错等，逐字 why 断言 + route get 参数断言）；
  - `TestProbePathNoClientAndUnknown`（无邻居+无地址 → unknown、route 无 dev → 跳过且 src 不落）；
  - `TestProbePathNeighborFallbackUses100`（邻居缺失 → addr `.100` → route get 参数）；
  - `TestProbePathMultiIface`（成功继续/最后成功生效、weak 立即 break、无 src 跳过）；
  - `TestProbePathEmptyIfacesAndAddrLazyOnce`（空 ifaces 不调 ip；addr show 多 iface 只查一次）；
  - `TestProbePathIPExecErrors`（rules/neigh/addr/route 任一无法启动 → error）；
  - `TestRunPathProbeCLI`（relay/weak/空 ifaces 精确 stdout、weak exit0、坏参数 exit2、ip 启动失败 exit1 无 stdout）；
  - `TestPathProbeRealExecWithFakeBin`（**真实 exec**：`AH_IP_BIN` 指向测试二进制自身充当 fake ip；`--ip-bin` 覆盖；缺 bin exit1；校验调用参数）。
- **vipprobe（10）**：
  - `TestParseVIPProbeArgs`（默认/`=` 形式/`AH_IPTABLES_BIN`/`AH_PING_BIN`/`AH_MODDIR`/`AH_VIP_STATE`/坏参数）；
  - `TestVIPForwardEnabled`（1/0/最后一行生效/引号/空格+CRLF/注释不生效/无尾换行/CR/tab 不剥离等 15 个内容表项 + 缺文件/空路径）；
  - `TestVIPRulePresent`（ahctl-vip、ah-vip、netctl 自定义链形状、带引号、无注释、子串一致性）；
  - `TestVIPTargetFromState`（首行、cut `-f3`、无 `|` 取整行、不足 3 段空、CRLF 保留 `\r`、空格保留）；
  - `TestVIPTargetValid`（字符集式校验：`1.2.3.4.5`/`...` 通过；空格/字母/负号/换行/CR 拒绝）；
  - `TestProbeVIPModes`（16 个表项：ok、disabled 三种来源、conf on 无 state、rule missing、iptables 非 0 空/带规则、旧注释、带引号、ping failed/rc2、target invalid 空/字母/CR、字符集合法但 IPv4 语法怪的 target 仍 ping；逐项断言 iptables/ping 调用序列）；
  - `TestProbeVIPStateMustBeRegularFile`（VIP_STATE 为目录不算启用；conf on + 目录 → target invalid；符号链接到普通文件算启用）；
  - `TestProbeVIPExecErrors`（iptables/ping 无法启动 → error；未启用时即使两 bin 都不可用也不执行）；
  - `TestRunVIPProbeCLI`（ok/disabled/rule missing/ping failed 精确 stdout；坏参数 exit2；启动失败 exit1 无 stdout）；
  - `TestVIPProbeRealExecWithFakeBin`（**真实 exec**：`AH_IPTABLES_BIN`/`AH_PING_BIN` 指向测试二进制；ping rc1 → ping failed 仍 exit0；显式 bin 覆盖 env；缺 ping exit1）。
- `TestMain` 让测试二进制在 `AH_TEST_TOOL_HELPER=ip|vip` 时充当 fake ip/iptables/ping（跨平台，不依赖 sh 脚本）——这是真实 exec 覆盖的关键。

### 4.2 Shell

| 测试 | Windows MSYS `sh` | WSL Ubuntu `dash` | 备注 |
| :--- | :---: | :---: | :--- |
| `sh -n tools/stabilityd.sh` / `tests/test_pathvip_probe.sh` | rc0 | rc0 | |
| `tests/test_pathvip_probe.sh`（新） | **278/0** | **278/0** | 静态契约 + fake ah-netd/ip/iptables/ping 运行时（见下） |
| `tests/test_netd.sh` | **148/0**（原 138） | **154/0**（原 144） | +4 文件清单 + 6 子命令/输出断言；WSL 多出的 6 条为既有 readelf/sleep 用例 |
| `tests/test_vpnprobe.sh` | 118/0 | 118/0 | 回归 |
| `tests/test_stability_logic.sh`（仓库原样） | 57/0 | 57/0 | 只 eval `probe_path`/`probe_vip`；新助手未定义 → 走旧 shell 回落（原测试仍锁旧实现） |
| 临时副本：`test_stability_logic.sh` + eval `path_probe_go`/`vip_probe_go`，真实 linux/amd64 `ah-netd` | — | **57/0** | `ah-netd` 调用统计：**5 × pathprobe + 6 × vipprobe** → 旧有 5 个路径用例 + 6 个 VIP 用例全部经 Go 通过（逐字 why/事件/日志一致） |
| `tests/test_vpn_absent.sh` | 29/0 | — | 回归 |

`tests/test_pathvip_probe.sh` 覆盖：

- **静态契约**：pathprobe.go（flags、`AH_IP_BIN`、4 条 ip 命令、20450/sb0、中文文案、4 行 KV、标准库）、vipprobe.go（flags、`AH_IPTABLES_BIN`/`AH_PING_BIN`、VIP_FORWARD、两种注释、iptables/ping 参数、3 行 KV、5 种 why、标准库）、两个 `*_test.go` 关键测试名、main.go 分支/usage、stabilityd 助手/回落/状态机/旧实现保留/无 `grep -q`；
- **路径运行时**：Go relay/weak/direct/unknown → PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY/PATH_TS 落值；PATH_FAILS 0→1→2→0 全在 shell；Go 不调 shell `ip`/`nl_client_src`；传参 `--ifaces/--health/--tun-ready/--latch` 与当前状态一致；**10 种坏输出/失败模式**（`err`/`exec126`/`exec127`/`garbage`/`badok`/`badcp`/`weakok`/`relayok0`/`emptywhy`/`missingwhy`）→ 回落旧 shell 并验证 relay/weak/direct 三种旧分支；`PATH_PROBE_GO=0`、无 ah-netd、`IFACES` 为空（不改 PATH_FAILS、不调 Go/ip）、`PATH_PROBE_GO` 默认 1；
- **VIP 运行时**：Go ok（无日志/事件）、ok 且 LAST_OK=0（recovered 日志 + `vip_ok` 事件）、ping failed（`vip_degraded|target ...` + 日志）、LAST_OK=0 不重复事件；rule missing（**VIP_TARGET 保持旧值**、日志/事件、不重复）；disabled（VIP_OK=1/VIP_TARGET 清空/不改 LAST_OK/无日志事件）；target invalid 空（`target ?`）与保留原样；**8 种坏输出**（`err`/`exec126`/`exec127`/`garbage`/`badok`/`badwhy`/`badtarget`/`oktargetempty`）→ 回落旧 shell（iptables/ping 参数与结果断言）；旧 shell 的 rule missing / ping fail / disabled；`VIP_PROBE_GO=0`、无 ah-netd、默认值 1；传参 `--conf/--vip-state`。
- 未跑全量（按要求）；`test_netd.sh` 的 GOCODE「不写内核策略」清单**没有**加入 vipprobe.go（它只读执行 `iptables -S`，加入会触发既有的 `iptables` 禁词断言）；改为 `test_pathvip_probe.sh` 静态断言其只做查询（`-w 5 -t nat -S` / `ping -c 1 -W 1`），不写规则。

---

## 5. 变更文件

- `src/ahnetd/pathprobe.go`（新，~450 行）：pathprobe flags/输入、ip runner（可注入）、rules 匹配、邻居/地址 `.100`/route dev 解析、relay/direct/weak/unknown 判定、4 行 KV、CLI。
- `src/ahnetd/pathprobe_test.go`（新）：13 个测试函数 + `TestMain`/fake ip helper。
- `src/ahnetd/vipprobe.go`（新，~350 行）：vipprobe flags、VIP_FORWARD 启用、`vipRulePresent`、`vipTargetFromState`、target 字符集校验、ping 执行、3 行 KV、CLI。
- `src/ahnetd/vipprobe_test.go`（新）：10 个测试函数 + fake iptables/ping 测试。
- `src/ahnetd/main.go`：`realMain` 加 `case "pathprobe"` / `case "vipprobe"`；usage 行与两行说明。
- `tools/stabilityd.sh`：仅 `probe_path` / `probe_vip` 区域 —— 新增 `path_probe_go`/`vip_probe_go`，`probe_path`/`probe_vip` 开头 Go 优先 + 校验，失败回落旧实现；旧实现、状态机、日志/事件未改。
- `tests/test_pathvip_probe.sh`（新）：静态 + fake 运行时，278 条断言。
- `tests/test_netd.sh`：文件清单 +4、`SRC` 加 pathprobe.go/vipprobe.go、+6 子命令/KV 断言。
- `docs/50-path-vip-probes-go.md`（本文）。

未改：`module.prop`、版本号、`bin/ah-netd`、manifest、`README*`、`docs/README.md`、`HANDOFF.md`、`probe_vpn`/`VPN_PROBE_GO`、DNS 探针、`decide`、`net.json` schema、`netctl`、`dhcpdns`、`clients`、`netctl`、`dns-rtt`/`dns-report`/`dnswatch`/`vpnprobe` 相关代码；未 commit；未 SSH 设备；未跑全量。

---

## 6. 真机验证建议（lead）

1. `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`；`ah-netd --help` 应出现 `pathprobe` / `vipprobe`；确认二进制 ≤8MB（`test_netd.sh` 上限；本轮无新依赖，预计仅小幅增长）。
2. **裸跑 pathprobe**（relay 期望场景：VPN up / tun ready / latch=0）：
   ```sh
   ah-netd pathprobe --ifaces "wlan2" --health up --tun-ready 1 --latch 0; echo rc=$?
   ```
   期望 `path_ok=1` / `client_path=relay` / `client_src=10.x` / `path_why=wlan2: ... → sb0 (20450)`、rc=0。再在 fail-open（latch=1）或 VPN down 时跑：期望 `client_path=direct`、`path_why=... (直连兜底)`。若某 iface 无邻居，确认 `client_src` 是网段 `.100`（同旧 `nl_client_src`）。
3. **裸跑 vipprobe**（VIP 启用）：`ah-netd vipprobe --conf "$MODDIR/config.conf" --vip-state /data/local/tmp/ah_vip.state; echo rc=$?` → 期望 `vip_ok=1` / `vip_target=<VIP>` / `vip_why=ok`；临时把 `VIP_FORWARD=0` 且移走 VIP_STATE → `disabled`；规则缺失（实验环境）→ `rule missing`；把 target 改成不可达 → `ping failed`。同时 `time` 记录 iptables/ping 耗时（`iptables -w 5 -t nat -S` 可能 0.2–1s；`ping -c 1 -W 1` ≤ ~1–2s）。
4. 重启 stabilityd，观察日志/状态：`net.json` 的 `path_ok/path_why/client_path/client_src/path_fails/vip_ok/vip_target/vip_checked` 与旧值格式一致；VIP 日志仍是 `⚠ vip probe: ...` / `· vip probe recovered ...` / `⚠ vip probe failed ...`，事件仍是 `vip_degraded` / `vip_ok`；无 `pathprobe:`/`vipprobe:` stderr 噪音（shell 2>/dev/null 丢弃）。
5. 回落演练：stabilityd 环境设 `PATH_PROBE_GO=0`（或 `VIP_PROBE_GO=0`）→ 行为与旧版一致；临时把 `bin/ah-netd` 改名或放旧版二进制（不认子命令 → exit 2）→ 自动回落旧 shell，日志无异常。
6. 真故障对照：在实验环境制造路径 weak（期望 relay 时撤掉 20450/路由）→ `path_fails` 递增、`path_why` 文案、fail-open 时机与旧版一致；制造 VIP 规则缺失/恢复 → 事件只发一次、不刷屏；VIP 探测超时/耗时不会拖慢主循环（外层 `timeout 10`）。
7. CI/回归：`go test ./...`、`sh tests/test_pathvip_probe.sh`、`sh tests/test_netd.sh`、`sh tests/test_stability_logic.sh`、`sh tests/test_vpnprobe.sh`、`sh tests/test_vpn_absent.sh`；有 WSL/Linux 时复跑（本轮 WSL dash 全过，见 §4.2）。全量 `sh tests/run.sh` 由 lead 集成后跑。

---

## 7. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：Android toybox `ip` / `iptables` / `ping` 的实际输出格式与 PATH 解析未在设备上跑；本机用 fake ip + 真实 exec 测了 Go 逻辑，WSL 用真实 linux/amd64 Go 二进制 + 仓库 tests/mockbin 验证了旧有 11 个用例完全一致（§4.2）。若设备 `ip`/`iptables` 输出与预期格式有差异：path 可能落到 `no client src`/weak，vip 可能 `rule missing`/`target invalid`；先按 §6 裸跑定位，可临时 `PATH_PROBE_GO=0` / `VIP_PROBE_GO=0` 回旧路径。
2. **PATH 依赖**：Go 经 `exec.Command("ip"/"iptables"/"ping")` 解析 PATH（与旧 shell 同一依赖）；stabilityd 的 PATH 若缺这些命令，Go 会 exit 1 → 回落旧 shell（旧 shell 也会失败，行为不回退）。`AH_IP_BIN`/`AH_IPTABLES_BIN`/`AH_PING_BIN` 可显式指定路径。
3. **源地址选取时机**：旧 shell 用循环开始 `nl_refresh` 缓存的 `NL_ADDR`，Go 在探针时现跑 `ip -4 addr show`（仅邻居缺失时）；地址刚变化的瞬间两者可能不同（Go 更新）。`ip neigh` 旧 shell 也是现跑，一致。
4. **循环语义保留**：成功（relay/direct）不 break、继续下一个 iface（最后成功者生效）；只有 weak 才 break —— 与旧 shell `[ "$weak" = 0 ] || break` 一致，但容易误读，测试已锁定。`PATH_FAILS` 仍由 shell 按 `path_ok` 更新；`IFACES` 为空仍早退不改 `PATH_FAILS`。
5. **`path_ok=0` / `vip_ok=0` 不再复核**（同 vpnprobe 权衡）：Go 正常完成时以结论为准，不再跑旧 shell；只有不可执行/非 0/坏输出才回落。若担心 Go 与 shell 环境差异造成误判，用 `*_PROBE_GO=0` 强制旧路径。真实速度/开销未真机测（每次 probe 多一个 Go 子进程 + `ip`/`iptables`/`ping` 子进程；预期与旧 shell 相当或更轻，未压测）。
6. **规则匹配**：`20450:` + `iif <ifc> `、`--comment ahctl-vip/ah-vip` 都是子串/顺序匹配（与旧 shell 相同），非结构化解析；旧 shell 的怪癖（如 `20450:` 出现在另一 iface 规则之前、`iif wlan2 ` 出现在后续规则）也保留。`VIP_FORWARD` 的 `tr -d ' \r\"'` 语义按「去空格/CR/双引号」实现；tab 不去（同旧）。
7. **`vip_target` 解析**：`cut` 语义「无 `|` 取整行」已实现；CRLF 状态文件的 `\r` 保留 → `target invalid`（同旧）。`vip_target` 可能含 `=`/空格，shell 的 `IFS='=' read -r k v` 能正确取余下整段；不含换行（只取首行）。shell 校验会拒绝 `ok`/`ping failed` 但 target 非法的输出 → 回落旧 shell。
8. **`vip_why` 是新契约**：5 个固定值；未来新增状态需同步 shell 校验（否则回落旧路径）与文档。`vip_target` 在 `rule missing` 时不输出旧值（Go 不知道），由 shell 保留旧值（测试锁定）。
9. **`command -v` 守卫**：`probe_path`/`probe_vip` 用 `command -v path_probe_go` / `vip_probe_go` 才尝试 Go；这样 `test_stability_logic.sh`（只抽 probe 函数）继续跑旧实现。真实脚本中函数总存在；若将来把函数改名而忘改守卫，会静默走旧路径（与 §6 裸跑/日志可发现）。Android mksh 的 `command -v` 对函数支持良好（POSIX；WSL dash 已验证）。
10. **`read_cfg` 的 local 列表**：新增临时变量 `PATH_GO_*` / `VIP_GO_*` 未加入 `read_cfg` 的 local 影子列表（与 vpnprobe 的 `VPN_HTTP_*` 一致）。若未来 config.conf 恰好有同名键会被 source 覆盖（当前无）；可在后续统一治理。
11. **`test_netd.sh` 的 GOCODE 禁词**：vipprobe.go 合法包含 `"iptables"`（只读 `-S`），故未加入 GOCODE 清单；由 `test_pathvip_probe.sh` 断言其只查询不写入。`tests/test_netd.sh` 的 8MB 上限需 lead 重建后确认（本轮无新依赖，预计 ~6.4MB 基础上小幅增加）。
12. **未跑全量**（按要求）；未改 `docs/README.md`/`README*`/`HANDOFF.md`/`module.prop`/`bin/ah-netd`/manifest（lead 集成时更新）。其他并行工作（如 diy/netctl）在本共享工作树里的改动与本任务无关，未触碰。

---

## 8. lead 集成后记（1.93）

（由 lead 在集成真机验证后补：`bin/ah-netd` 新大小、裸跑 `pathprobe`/`vipprobe` 输出与耗时、stabilityd 日志 `path_ok`/`vip_ok` 观察、`PATH_PROBE_GO=0`/`VIP_PROBE_GO=0` 演练、全量测试结果。）
