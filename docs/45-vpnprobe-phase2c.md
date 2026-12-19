# 45. Go 阶段 2c：VPN HTTP 探针执行入 Go（ah-netd vpnprobe）（2026-12-19）

> [← 返回文档索引](README.md) · [← 44 NETMON_DNS=0 实测与 gating 修复](44-netmon-dns0-2026-12-19.md) · [← 39 第十一轮（阶段 2b）](39-round11-2026-12-18.md)
>
> 目标版本 **1.92**（阶段 2c）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新，本轮只改
> `src/ahnetd/vpnprobe.go`（新）、`src/ahnetd/vpnprobe_test.go`（新）、`src/ahnetd/main.go`（仅 vpnprobe 分支/usage）、
> `tools/stabilityd.sh`（仅 probe_vpn 相关区域）、`tests/test_vpnprobe.sh`（新）和本文；**未 SSH 设备、未 commit、未跑全量**。
>
> 背景：docs/39 §6 / docs/44 §5 的 Go 阶段 2 剩余项里，“VPN/路径/VIP 探针”仍未迁。本轮把 `stabilityd.probe_vpn` 的
> **HTTP 2-URL 探测执行**（旧：每拍 `curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 3` 探 gstatic、ipinfo 两个 URL）
> 搬进 Go `ah-netd vpnprobe`；**状态机（FAILS/OKS/HEALTH_STATE/EDGE_OKS）与 iface link / uid 路由检查仍留在 shell**。
> 真机验证（Android 纯 Go DNS、CA、耗时）由 lead 在集成新 `bin/ah-netd` 后完成（§5）。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 2c：VPN HTTP 探针执行** | 新 `ah-netd vpnprobe [--url URL ...] [--timeout 3s] [--dns IP[:port]]`：按顺序 GET 默认 2 URL，2xx/3xx/401/403/404 即成功（首个成功停），不跟随重定向，只标准库；stdout 固定三行 KV | 新增 13 个 Go 测试函数（含 8 个 HTTP 状态子测试）；全包 **42 PASS / 0 FAIL / 3 SKIP**（Windows 本机，3 skip 为既有 Linux-only）；`go vet`/`gofmt` 通过 |
| **`stabilityd.probe_vpn`** | 优先 Go（`VPN_PROBE_GO=1` 默认，`=0` 强制旧 curl）；Go 非 0 / 126 / 127 / 输出不合法 → 回落旧 curl 循环；FAILS/OKS/EDGE_OKS/HEALTH_STATE、iface link、uid 路由检查**全部保留** | 新 `tests/test_vpnprobe.sh` **118/0**（fake ah-netd + fake curl + stub iface/route） |
| **Android 适配（真机关键）** | Android 无 `/etc/resolv.conf` → Go 依次用 `--dns` / `AH_VPN_PROBE_DNS` / `$AH_NET_DIR/dns.up`（默认 `/data/local/tmp/ah_net/dns.up`，即模块 5353 当前上游）；GOOS=linux 构建不自动读 Android CA → 显式补 `/system/etc/security/cacerts`、`/apex/com.android.conscrypt/cacerts`；域名只查 A / 只连 IPv4（对齐 `curl -4`） | 单测：fake UDP DNS、`dns.up` 自动读取、`127.0.0.1` 占位忽略、CA 目录 PEM + `httptest.NewTLSServer` |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；Android DNS/CA 假设需真机确认（§5/§6） | 本轮约束：不要 SSH 设备 |

---

## 1. `ah-netd vpnprobe` 设计与契约

### 1.1 用法

```sh
ah-netd vpnprobe [--url URL ...] [--timeout 3s] [--dns IP[:port]]
```

- 默认 URL（按顺序）：`https://www.gstatic.com/generate_204`、`https://ipinfo.io/`。
- `--url` 可重复（`--url URL` 或 `--url=URL`）；**给过任意一次 `--url` 就替代默认列表**（1..N 个）。只接受 http/https 且带主机名的 URL。
- `--timeout` 每次请求的总超时（含 DNS/连接/TLS/响应头），默认 **3s**，范围 50ms..5s（复用 dnsprobe 的 `parseProbeTimeout`；支持 `3s`/`0.3s`/纯秒数）。
- `--dns` 可选解析服务器：`IP`、`IP:port`、`[IPv6]:port`；未指定时按 `AH_VPN_PROBE_DNS` → `$AH_NET_DIR/dns.up` → Go 系统解析器。
- 参数错 → stderr + **exit 2**；单个 URL 的超时/DNS/TLS/连接原因会写到 **stderr**（shell 里 `2>/dev/null` 丢弃），方便真机直接跑 CLI 排障。

### 1.2 成功判定（与旧 shell / curl 对齐）

- `GET`；**不跟随重定向**（`CheckRedirect` 返回 `http.ErrUseLastResponse`，与 curl 默认一致；3xx 直接算成功，不会追 Location）。
- 接受 `2xx`、`3xx`、`401`、`403`、`404`；**严格同旧 shell 的 `case "$code" in 2??|3??|401|403|404)`**。
- 首个成功即停；否则按顺序试下一个；全部失败 → `ok=0`。
- 域名只解析 A 记录、只连 IPv4（与旧 `curl -4` 一致；热点侧 IPv6 被阻断/不可靠）。

### 1.3 stdout / 退出码（机器可读）

固定三行 KV（与 `ah-netd decide` 同风格，shell 用 `while IFS='=' read -r k v` 解析）：

```text
# 首 URL 204 成功
ok=1
code=204
why= generate_204=204

# 两个 URL 都没有 HTTP 响应（超时/连接/TLS/DNS）
ok=0
code=000
why= generate_204=000 ipinfo.io=000

# 首 URL 500，第二 URL 200（最终成功）
ok=1
code=200
why= generate_204=500 ipinfo.io=200
```

- `code` = **最后一次尝试**的 HTTP 状态码；没拿到 HTTP 响应用 `000`（同 `curl -w '%{http_code}'`）。
- `why` 值以**空格开头**（与旧 `why="$why ..."` 完全一致）；每项 `<label>=<NNN>` 按尝试顺序；`label` 取 URL 路径最后一段，路径为空则取主机名：
  gstatic → `generate_204`，`https://ipinfo.io/` → `ipinfo.io`；label 里的空格/`=`/引号/反斜杠换成 `_`。
- 退出码：
  - `0`：探测完成 —— **`ok=1` 或 `ok=0` 都是有效结果，stdout 总是可解析**；
  - `2`：参数错（无 stdout）；
  - `1`：无法执行探测（无可用 DNS 解析器 / 写 stdout 失败；stderr 有原因）。
- **`ok=0` 是探测结果，不是 Go 进程失败**：shell 据它计 `FAILS`，不会再跑一遍 curl（否则一次真实失败会 2× 超时）。只有 Go 非 0
  （含 126/127 不可执行、外层 `timeout 10` → 124、旧版 ah-netd 不认 vpnprobe → 2）或 stdout 不合法才回落旧 curl。这与阶段 2b
  `dnsprobe` 的“Go 正常完成时以结论为准，仅不可执行回落 dig”同一思路（见 §6 权衡）。

### 1.4 Android 适配（真机需确认）

1. **DNS**：Android 没有 `/etc/resolv.conf`（由 netd 管理），纯 Go 解析器会退回 `127.0.0.1:53` 而全部失败。因此：
   `--dns` > `AH_VPN_PROBE_DNS` > `$AH_NET_DIR/dns.up`（默认 `/data/local/tmp/ah_net/dns.up`，netmon 写的 5353 当前上游，通常是
   `198.19.255.254`；fail-open 时 `223.5.5.5`）> Go 系统解析器。DNS 走模块自己的纯 Go 解析器（`net.Resolver{PreferGo:true, Dial:...}`），
   支持 UDP 与 TCP 回退；只查 A（IPv4）。
   - `dns.up=127.0.0.1`（netmon 在 vpn DNS=auto/off 时写的“走系统解析器”占位）**不作为自定义 DNS**（忽略，继续看系统解析器）；
     显式 `--dns 127.0.0.1:53` 仍尊重（测试/排障用）。
   - 既无自定义 DNS、又需要域名解析、且为 linux 且 `/etc/resolv.conf` 没有 nameserver → `probeVPN` 返回 error → **exit 1 → shell 回落 curl**
     （例如 `NETMON_DNS=0` 时 netmon 删了 `dns.up`、Android 又没有 resolv.conf：行为保持旧 curl，不会把 VPN 误判 down）。
2. **CA**：`GOOS=linux` 时 `crypto/x509` 不会自动加 Android 系统 CA（只在 `GOOS=android` 时加目录）。这里在系统 roots 之外显式追加
   `/system/etc/security/cacerts` 与 `/apex/com.android.conscrypt/cacerts`（存在才读，进程内 `sync.Once` 缓存），避免 HTTPS 全报
   unknown authority；其它系统（Windows/macOS/普通 Linux）只用系统 roots。测试可注入 `rootCAs`。
3. **IPv4-only**：旧探针是 `curl -4`；Go 的 `DialContext` 对域名只 `LookupIP(ctx, "ip4", host)` 并逐个拨 IPv4（IP 字面量 URL 原样连接）。
4. Windows/macOS/普通 Linux 离线单测不需要 DNS（`httptest` 用 `127.0.0.1` 字面量）；host 构建与 CLI 可直接跑。

---

## 2. `stabilityd.probe_vpn` 集成

只改 `probe_vpn` 区域（新增助手 `vpn_probe_http_go` + `probe_vpn` 内探测执行段）；改动前先做 iface/route 检查，顺序不变：

```text
now/PROBE_TS/HEALTH_TS
→ VIF 为空或 nl_iface_up 失败 → absent / "no <vif>"
→ SB_PATH_CHECK=1：ip route get 1.1.1.1 uid $SB_UID → 不经 $VIF → absent / "uid N not via <vif>"（FAILS=OKS=0）
→ SB_PATH_PROBE!=1 → up / route-only
→ [Go 优先] bin/ah-netd 可执行 且 VPN_PROBE_GO=1：vpn_probe_http_go
→ 否则 / Go 失败：旧 curl 循环（原样：两个 URL、--max-time 3、2??|3??|401|403|404、why 格式、no curl → route-only）
→ HEALTH_CODE=$code; HEALTH_WHY=$why
→ 原状态机：ok=1 → FAILS=0，down 时 OKS++ 且 OKS>=EDGE_OKS 才 up，否则 up/OKS=0；
           ok=0 → OKS=0，FAILS++，FAILS>=SB_PATH_PROBE_FAILS → down
```

- `vpn_probe_http_go`：`out=$(timeout 10 "$MODDIR/bin/ah-netd" vpnprobe --timeout 3s 2>/dev/null)` → `case rc`（`0` 继续；`126|127` 回落；其它回落）→
  `while IFS='=' read -r k v` 取 `ok`/`code`/`why` → 校验 `ok∈{0,1}` 且 `code=000` 或 3 位状态码 → 写 `VPN_HTTP_OK/CODE/WHY` 并返回 0；
  任何不合法返回 1 → `probe_vpn` 走 curl 回落。**助手不碰 `HEALTH_STATE`/`FAILS`/`OKS`**（静态断言锁住）。
- `VPN_PROBE_GO=0` 强制旧 curl（不调用 Go）；`VPN_PROBE_GO` 默认 `1`（`${VPN_PROBE_GO:-1}`）。
- 外层 `timeout 10` 兜底：正常最坏 2×3s=6s；若 Go 卡死/超时（rc=124）也回落 curl。
- 旧 curl 路径**原样保留**：`https://www.gstatic.com/generate_204`、`https://ipinfo.io/`、`curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 3`、
  `why="$why ${url##*/}=${code:-timeout}"`、`no curl, route-only` 降级都在；旧 `curl` 路径的 `why` 里 ipinfo 标签仍是空串（` =204`），**Go 路径
  的 ipinfo 标签为 `ipinfo.io`**（仅 why 文案变好；`code`、前导空格、FAILS/OKS 语义不变）。
- 未改：0.3s 复检/2-strike/force_fb/T 立即/grace（DNS 探针）、`probe_path`/`probe_vip`/`decide_run`、健康主循环/wake、`net.json` 写者、
  `SB_PATH_CHECK`/`SB_PATH_PROBE` 语义；未新增 `| grep -q` 提前退出管道（smoke 门禁 `pipe_bad=0`）。

---

## 3. 测试

### 3.1 Go（本机 Windows + Go 1.27.5；`GOTOOLCHAIN=local`）

- `gofmt -l .` → 空；`go vet ./...` → rc0；`go test -count=1 -v ./...` → **42 PASS / 0 FAIL / 3 SKIP**（顶层；3 个 skip 为既有 Linux-only：
  `TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`）。本轮 **+13** 个顶层测试函数
  （`TestVPNProbeHTTPStatuses` 内含 8 个子测试）。
- 新增：`TestParseVPNProbeArgs`、`TestVPNProbeStatusAccepted`、`TestVPNURLBase`、`TestVPNProbeHTTPStatuses`、
  `TestVPNProbeFirstFailsSecondSucceeds`、`TestVPNProbeBothFail`、`TestVPNProbeTimeout`、`TestVPNProbeConnectionRefused`、
  `TestVPNProbeHTTPSAndRootCADir`、`TestVPNProbeCustomDNS`、`TestVPNProbeDNSServerAutoDetect`、`TestVPNProbeResolvConfDetection`、`TestRunVPNProbeCLI`。
- 覆盖：httptest **204/200/301（不跟随重定向）/401/403/404/500/503**；请求方法是 GET；首 URL 500 → 第二 200 成功（顺序断言）；首 URL 成功即停
  （第二 URL 不请求）；两个都失败（code=最后状态码、why 两项）；**timeout**（120/150ms：ok=0 code=000、总耗时受限）；首 URL 超时 → 第二成功；
  连接拒绝；HTTPS + 注入 roots（空 roots 必须失败，证明证书校验未跳过）+ CA 目录 PEM 加载；**custom DNS**（fake UDP DNS 把 `vpnprobe.test`
  解析到 127.0.0.1，HTTP 204；NXDOMAIN → 000）；`$AH_NET_DIR/dns.up` 自动读取；`dns.up=127.0.0.1` 忽略；`resolv.conf` 检测；
  CLI stdout 精确格式（ok=1/ok=0 都 exit 0）、坏参数/坏 `--dns` exit 2。
- 另做了 host 构建 + 本地 Python HTTP server 的真二进制 e2e：`ok=1\ncode=204\nwhy= ok=204\n`、`ok=0\ncode=500\nwhy= bad=500\n`
  （exit0），以及 timeout 时 `=000`（详见交付报告）。**未访问真实外网**。

### 3.2 Shell（本机 Windows/MSYS `sh`；测试内部自带 GNU timeout 探测）

- `sh -n tools/stabilityd.sh`、`sh -n tests/test_vpnprobe.sh` → rc0。
- `tests/test_vpnprobe.sh` → **118 通过 / 0 失败**。覆盖：
  - 静态：vpnprobe.go/vpnprobe_test.go/main.go 契约、默认 URL、2xx/3xx/401/403/404、三行 KV、Android DNS/CA、只标准库；
    `stabilityd` 的 Go 优先 / `VPN_PROBE_GO` / `126|127` / `timeout 10` / 旧 curl 保留 / FAILS、OKS、EDGE_OKS、iface、route 仍在 shell / 无 `grep -q` 管道；
  - 运行时（fake ah-netd + fake curl + stub `nl_iface_up`/`ip`）：Go ok=1 → up/204/why/FAILS=0/OKS=0、curl 0 次；
    Go ok=0 → 不回落 curl，FAILS 1→2→down，down 后 OKS=1（仍 down）→2→up，up 成功清 OKS；Go 500/503 两 URL 都失败；
    **6 种 Go 失败模式**（`err`/`exec126`/`exec127`/`garbage`/`badok`/`ok1only`）→ 回落 curl 首 500 次 204（旧 why ` generate_204=500 =204`）；
    无 `ah-netd` → 回落；`VPN_PROBE_GO=0` → 不调 Go、走 curl（204；首 500 次 401 也算成功）；VIF down/空、路由错（uid 1017）→ absent 且不调 Go/curl；
    路由正确/`SB_PATH_CHECK=0` 继续探测；`SB_PATH_PROBE=0` → route-only。
- 回归：`test_vpn_absent.sh` **29/0**、`test_netd.sh` **138/0**、`test_stability_logic.sh` **57/0**。
  `test_dns_single.sh` **233 通过 / 5 失败** —— 这 5 条在本轮改动**之前**的本机基线完全相同（4 条 CN 分流 `--server=` 断言 + 1 条
  `dns_probe_once` 的 dig 回落；本机 Windows `timeout` 非 GNU/缺 CN 列表的环境问题），与 probe_vpn 改动无关。
- 按要求**未跑全量**；smoke 的 `| grep -q` 管道门禁逻辑单独手跑 `pipe_bad=0`。

---

## 4. 变更文件

- `src/ahnetd/vpnprobe.go`（新，~490 行）：`vpnprobe` 参数/URL 判定/HTTP 执行/Android DNS+CA/stdout 格式/CLI。
- `src/ahnetd/vpnprobe_test.go`（新）：13 个测试函数（见 §3.1）。
- `src/ahnetd/main.go`：`realMain` 加 `case "vpnprobe"`、usage 加一行与子命令列表。
- `tools/stabilityd.sh`：仅 `probe_vpn` 区域 —— 新增 `vpn_probe_http_go`，`probe_vpn` 的 HTTP 执行段改为 Go 优先 + 旧 curl 回落；状态机/iface/route 未动。
- `tests/test_vpnprobe.sh`（新）：静态 + fake 运行时测试；`tests/test_vpn_absent.sh` 不需要改（未改）。
- `docs/45-vpnprobe-phase2c.md`（本文）。

---

## 5. 真机验证建议（lead）

1. 用 `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`（`--help` 应出现 `vpnprobe`）。
2. VPN up 时裸跑（**重点**，验证 Android DNS/CA 假设）：

   ```sh
   ah-netd vpnprobe --timeout 3s; echo rc=$?
   ```

   期望：`ok=1` / `code=204` / `why= generate_204=204`、rc=0。**若 `ok=0`**：stderr 会打印每个 URL 的原因（`lookup ... no such host` / `i/o timeout` /
   `x509: certificate signed by unknown authority` / `connection refused`）：
   - DNS：看 `/data/local/tmp/ah_net/dns.up` 内容，试 `--dns "$(cat /data/local/tmp/ah_net/dns.up)"`；确认 netmon 正在写、5353 活着；
   - TLS：确认 `/system/etc/security/cacerts` 或 `/apex/com.android.conscrypt/cacerts` 存在且可读；可先用
     `--url http://www.gstatic.com/generate_204 --url http://ipinfo.io/` 把 DNS 与 TLS 分开（301 也会被接受）。
3. 记录耗时：`time ah-netd vpnprobe`，与旧 curl 对比（旧：两次 curl 约 0.1–1s；Go 应更快/相当）。观察 `net.json` 的 `vpn`/`vpn_code`/`vpn_why`/`vpn_fails`、
   日志 `VPN health:`、`audit in sync`、`dns_probe=ok`。
4. 回落演练：临时把 `bin/ah-netd` 改名/去执行位（或放一个旧版不认 vpnprobe 的二进制）→ stabilityd 应走旧 curl、行为不变；
   或在 stabilityd 环境里 `VPN_PROBE_GO=0` 强制 curl（`supervisor` 重启后观察）。`test_vpnprobe.sh` 已用 fake 覆盖。
5. 故障对照：断掉 VPN（或假死）观察 2-strike→down→fail-open 的耗时与旧版量级一致（Go 每次请求仍是 3s，最多 2 个 URL）；恢复后 `EDGE_OKS=2` 仍生效。
6. 可选：`ah-netd vpnprobe --url ...` 多 URL/404/500 对照；`sh tests/run.sh` 全量（lead 集成后）；`manifest`/`smoke --live`。

---

## 6. 剩余风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：Android 纯 Go DNS 依赖 `dns.up` 可读、可达（本机只能用 fake DNS 模拟）；若 `dns.up` 缺失/过期/不可达而旧 curl
   （Android netd 解析器）本来能成功，Go 的 `ok=0` 会被直接采信 → 可能误判 VPN down。缓解：`dns.up` 缺失且无 resolv.conf 时 Go exit 1 自动回落 curl；
   可临时 `VPN_PROBE_GO=0` 回旧路径；建议 lead 先按 §5 裸跑 `ah-netd vpnprobe` 确认。
2. **Android CA 假设**：`GOOS=linux` 的静态 Go 不自动读 Android 系统 CA，本实现补了 `/system/etc/security/cacerts` 与
   `/apex/com.android.conscrypt/cacerts`；若设备路径/格式/权限不同 → HTTPS 全 `000` → 可能误判 down。真机 stderr 可直接看到 `x509` 原因。
   未把 `/data/misc/keychain/certs-added`（用户 CA）加入 pools（默认不需要；如需 MITM 代理环境要另加）。
3. **`ok=0` 不再用 curl 复核**（设计权衡）：避免真实故障时 2× 超时（VPN 假死 fail-open 不额外 +6s/次），与阶段 2b 一致；代价是 Go 与
   curl 的 DNS/TLS/代理环境行为有任何差异时，比旧路径更容易判失败。若 lead 更看重“任何失败都回落旧 curl”，只需把 `probe_vpn` 中
   `if vpn_probe_http_go; then` 改为仅在 `$VPN_HTTP_OK = 1` 时采用（一行），但失败时每次探测最长 6s+6s=12s（2-strike/fail-open 会延迟约 6–12s）。
4. **耗时/开销未真机测**：每次 probe 启动一次 Go 进程（ARM64 静态二进制）+ 首次读 CA 目录（进程内缓存；CLI 每次新进程仍会读）；预期比 fork curl 轻，
   但未测。`--timeout 3s` 默认 + 外层 `timeout 10` 兜底。
5. **`why` 文案差异**：Go 路径 ipinfo 标签为 `ipinfo.io`（旧 shell `${url##*/}` 对尾斜杠 URL 得到空标签 ` =204`）；`code` 数值、前导空格、失败计数不变。
   仓库内未发现依赖空标签的消费方（`grep generate_204|ipinfo` 仅测试/文档）。UI 若展示 `vpn_why` 会从 ` =204` 变成 ` ipinfo.io=204`（更好）。
6. **代理环境**：Go `http.ProxyFromEnvironment` 大小写/`ALL_PROXY` 语义与 curl 略有差异；设备无代理环境时无影响（默认两站无代理）。
7. **IPv4-only**：与 `curl -4` 对齐；若 `--url` 指定只有 AAAA 的主机将失败（默认 gstatic/ipinfo 都有 A）。
8. **范围**：只迁“HTTP 2-URL 探测执行”；DNS 探针状态机/主循环/wake、`probe_path`/`probe_vip`、daemon 未动。`test_netd.sh` 未加入
   `vpnprobe.go` 文件清单/源码契约（不在写范围；`test_vpnprobe.sh` 已覆盖 vpnprobe 契约，lead 集成时可考虑把它们加进 test_netd）。
   `docs/README.md`/`README.md`/`HANDOFF.md`/`module.prop`/`bin/ah-netd` 未改。
9. **未跑全量**（按要求）；`test_dns_single.sh` 本机 5 条既有失败见 §3.2（改动前基线同样 233/5）。

---

## 8. lead 集成后记（1.92）

- 真机：`ah-netd vpnprobe --timeout 3s` → `rc=0`、`ok=1` / `code=204` / `why= generate_204=204`（约 1s；`--dns $(cat dns.up)` 同）；随后 `stabilityd` 重启日志 `VPN health: unknown → up ( generate_204=204)`，`vpn=on`、`dns_probe=ok`、`audit in sync`。
- 集成测试：Go **45 PASS / 0 FAIL / 0 SKIP**（Windows 42+3 skip；交叉编译 linux/amd64 test binary 在 WSL 跑 45/0）；`test_vpnprobe` 118/0、`test_vpn_absent` 29/0、`test_netd` 144/0、`test_dns_single` 238/0。
- `bin/ah-netd` 由 3.4MB → **6.4MB**（net/http+crypto/tls）；`tests/test_netd.sh` 入库上限 5→8MB 并注明；`dnsprobe` 加 `uname -m` arch guard（仅 aarch64/arm64 尝试 Go，避免 x86 CI 把 arm64 ELF 被 dash 解析成 rc0/空输出误判；`vpnprobe` 本身靠 KV 校验自动回落）。
- 未做：`VPN_PROBE_GO=0` 真机强制 curl 未单测（离线 test 覆盖）；真机长时间 Go 子进程开销/失败场景未压测；Android CA 已真机通（gstatic 204）。

