# 57. S-hang 取证深化：dns_probe_fail_context + dnslog_tail（2026-12-19，1.95）

> [← 返回文档索引](README.md) · [← 56 S-hang 与多域名 RTT 相关性](56-shang-correlation-2026-12-19.md) · [← 46 dns_watch_context + 多域名 RTT](46-shang-context-multidomain-rtt.md) · [← 49 §4.1 自然 S-hang](49-native-tether-rebuild-2026-12-19.md)
>
> 1.95 **只做取证增强**：stabilityd 在首次 DNS 探针计数失败（`dns_probe_fail` 之后）抓一份只读上下文，
> 写**新事件** `dns_probe_fail_context` + 一行日志；Go `dnswatch` 的 `dns_watch_context` 末尾追加
> `dnslog_tail=`。旧 `dns_probe_fail` / `dns_stopped_watch` / `dns_watch_context` 既有字段与顺序、
> 2-strike / 冷却 / force_fb / 重启阈值全部不动；不改版本、不 SSH、不 commit。

---

## 0. 总览

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **A. stabilityd `dns_probe_fail_context`** | 首次计数失败（`DNS_PROBE_FAILS=1`，旧 `dns_probe_fail` 事件之后）抓只读上下文：`dns_probe/dns_fails/state/pid/recvq/wchan/rchar/wchar/syscr/syscw/load1/load5/load15/memavail/dnslog/dnslog_tail/dns_up/fail_open/dns_failover/vpn/probe_ts`（21 字段、空格分隔单 token）；写新事件 + 日志 `⚠ dns_probe_fail: ctx ...`。缺失一律 `-`；**`recvq=0` 是有效读数**（区别于不可读 `recvq=-`）→ 可明确识别 Recv-Q=0 静默挂死样本。 | `tools/stabilityd.sh`（`dns_ctx_*`、`dns_probe_fail_context`、`dns_probe_failed` 首败分支）；`tests/test_probe_context.sh` |
| **B. Go `dns_watch_context` 追加 `dnslog_tail=`** | 既有 19 字段/顺序不变，新字段追加在**末尾**（`probe_ts=` 之后）；事件与日志仍是同一串；空/缺文件 `-`。口径与 shell 的 `dnslog_tail` 一致。 | `src/ahnetd/dnswatch.go`（`dnsLogTailTokens`、`readDNSLogTailFrom`、`dnsWatchContext.dnslogTail`）；`src/ahnetd/dnswatch_test.go` |
| **C. 测试** | Go：dnswatch 相关 **11/11 PASS**；全包 **85 PASS / 4 SKIP / 0 FAIL**（4 个 Linux-only skip）。新 `tests/test_probe_context.sh` **58/0**（`sh` 与 `dash` 均通过）。`test_dns_single` 238→**248/0**；`test_netd` sh 155→**161/0**、dash 161→**167/0**。`gofmt -l` 空、`go vet` rc0、`sh -n` rc0、arm64 交叉编译 rc0（输出临时目录，未写 `bin/`）。 | §5 |
| **仍未做** | 尚无带新事件的真机自然样本；未部署/未 SSH/未 commit/未改版本；`Recv-Q=0` 快速路径只给方案（§4，未落地）；未跑全量 shell。 | §6 |

---

## 1. 背景：为什么还要 `dns_probe_fail_context`

- docs/56：19 个可对拍的自然 S-hang 中 9 个（47%）前 45s 有额外域名 ≥200ms 尖峰，但 **0 个** 有主域名
  `one.one.one.one` ≥200ms；尖峰也不是必要条件（10/19 无尖峰）。指向“特定域名/查询在主上游上慢”，
  但因果未闭合，**`Recv-Q=0` 的静默挂死**（探针失败/客户端查询无响应，但看门狗依赖的
  `Recv-Q>=512×4` 没触发）始终缺直接证据。
- 1.92 的 `dns_watch_context` 只在看门狗真正触发（T 或 S-hang Recv-Q）时写；如果主循环探针先连续失败、
  而队列一直是 0，则只有朴素的 `dns_probe_fail one.one.one.one` 和 2-strike 重启，**没有当时的
  state/wchan/io/recvq/dns.log 尾部**，无法与“队列堆积型 S-hang”对照。
- 1.95 补的正是这个窗口：**首次探针计数失败**的瞬间抓上下文。它不改任何判定，只把“那一拍是什么样”
  记下来，留给自然样本对齐。

---

## 2. A：stabilityd `dns_probe_fail_context`

### 2.1 触发位置 / 事件顺序（`dns_probe_failed`）

`dns_probe_failed` 先完成原有前置判断：grace 内 → 日志 + return（不计数）；看门狗重启标记 `<4s` →
日志 + return（不计数）。然后：

```
DNS_PROBE_STATE=fail
DNS_PROBE_FAILS++ / DNS_PROBE_OKS=0
event dns_probe_fail "$DNS_PROBE_NAME"          ← 既有事件/detail 原样
if DNS_PROBE_FAILS == 1:
    dns_probe_fail_context                      ← 1.95 新增：只读抓取 → 一行日志 → 新事件
DNS_PROBE_HINT=1 + event dns_probe_fallback     ← 既有（DNS_HINT_AFTER=1 时）
... 既有 restart claim / dns_probe_restart / dns_upstream_fallback ...
```

- 只在 `DNS_PROBE_FAILS=1`（**fails 0→1 的首个计数失败**）写一次；第二次失败（fails=2）及之后不写；
  grace 内、看门狗重启中被忽略的失败不写；成功后 fails 归零，下一次首败会再写。
- 事件顺序：`dns_probe_fail` → **`dns_probe_fail_context`** →（若有）`dns_probe_fallback` →
  `dns_probe_restart` / `dns_upstream_fallback`。shell 每个事件由 `state_event` 各自 `date +%s` 写 `ts`，
  通常同一秒；context 抓取若跨秒可能相差 ≤1s（按 JSONL 相邻行/顺序对齐更稳；Go `dns_watch_context`
  才是显式传同一个 `now`，两者不要混用假设）。
  T 状态首败同样写 context（`state=T`），且仍按原逻辑绕过 2-strike/冷却立即 pending。
- 日志（`$AH_LOG`，默认 `/data/local/tmp/auto_hotspot.log`）：
  ```
  [12-19 21:05:00] [stabilityd] ⚠ dns_probe_fail: ctx <detail>
  ```
  与 event 的 `detail` **同一串**；用 `grep 'dns_probe_fail: ctx '` 取。
- **不改**：`dns_probe_fail` detail（仍为 `$DNS_PROBE_NAME`）、`dns_probe_fallback`/`dns_probe_restart`/
  `dns_upstream_fallback` detail、`DNS_RESTART_AFTER=2`、`DNS_RESTART_COOLDOWN=30`、`DNS_FALLBACK_AFTER=3`、
  `DNS_HINT_AFTER=1`、T 立即、force_fb、3s claim 去重、grace。context 里的任何读取失败都不影响后续判定。
- “首次失败”是**计数失败**：主循环非 T 路径做过 `UDP 1s + 0.3s 复检`（答错才 +TCP），两次都不对才算
  1 次；所以它是“首个被计数的失败”时刻，不是第一个原始超时瞬间。`dns.log` 无时间戳，不能倒推时刻。

### 2.2 新事件格式（示例为 fake 数据）

事件（`$AH_STATE_DIR/events-YYYY-MM-DD.jsonl`）：

```json
{"v":1,"ts":1797664301,"event":"dns_probe_fail_context","detail":"dns_probe=fail dns_fails=1 state=S pid=4242 recvq=0 wchan=wait_woken rchar=111 wchar=222 syscr=3 syscw=4 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=352 dnslog_tail=dnsmasq:_query[A]_a.example_from_192.168.1.1|dnsmasq[999]:_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664199"}
```

同一串日志：

```
[12-19 21:05:01] [stabilityd] ⚠ dns_probe_fail: ctx dns_probe=fail dns_fails=1 state=S pid=4242 recvq=0 wchan=wait_woken rchar=111 wchar=222 syscr=3 syscw=4 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=352 dnslog_tail=dnsmasq:_query[A]_a.example_from_192.168.1.1|dnsmasq[999]:_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664199
```

### 2.3 字段表（顺序固定，21 项，空格分隔 `key=value`）

| # | key | 来源 | 说明 / 缺失行为 |
| :--- | :--- | :--- | :--- |
| 1 | `dns_probe` | 内存 `DNS_PROBE_STATE` | 本次首败后为 `fail`；不是 net.json 里的旧值；空 → `-` |
| 2 | `dns_fails` | 内存 `DNS_PROBE_FAILS` | 与 Go context 对齐的附加字段；首败恒为 `1`；空 → `-` |
| 3 | `state` | `$PROC/<pid>/stat` 第 3 字段（comm 按**最后一个** `") "` 切） | `S`/`T`/`R`/`D`/`I` 等；读不到/非单字母 → `-` |
| 4 | `pid` | `$NETMON_DIR/dns.pid` | 缺失/非数字/0 → `-`（注意与 Go context 的 `pid=0` 略不同；新事件按“缺失一律 `-`”） |
| 5 | `recvq` | `dns_udp_recvq`（`ss -lun` 里 `192.168.1.1:5353` 的 Recv-Q，字节） | **`0` 是有效值**（静默挂死样本的关键）；ss 无输出/无匹配/非数字 → `-` |
| 6 | `wchan` | `$PROC/<pid>/wchan` | 保留 `0`（抓取瞬间在跑）；缺失/空 → `-` |
| 7–10 | `rchar` `wchar` `syscr` `syscw` | `$PROC/<pid>/io` | 仅十进制；缺/权限/SELinux/坏行 → 对应字段 `-`（容忍部分缺失） |
| 11–13 | `load1` `load5` `load15` | `$PROC/loadavg` 前 3 个浮点 | 文件缺失/不足 3 个/含非法字符 → **三个都 `-`**（与 Go 一致） |
| 14 | `memavail` | `$PROC/meminfo` 的 `MemAvailable` | 单位 kB；缺行/坏 → `-`（不回落 MemFree） |
| 15 | `dnslog` | `$NETMON_DIR/dns.log` 字节数 | 缺/目录/不可读 → `-` |
| 16 | `dnslog_tail` | `$NETMON_DIR/dns.log` 末尾 query/reply 行（§2.4） | 缺/空/无匹配 → `-` |
| 17 | `dns_up` | `$AH_STATE_DIR/net.json`（只读 `state_get`） | 缺失/坏 JSON/缺键/空 → `-` |
| 18 | `fail_open` | 同上 | 同上 |
| 19 | `dns_failover` | 同上 | 同上 |
| 20 | `vpn` | 同上 | 同上 |
| 21 | `probe_ts` | 同上 | 上次 VPN 探测时间（epoch）；可判断 net.json 快照新鲜度 |

**重要口径（对齐时必看）：**

- `dns_probe`/`dns_fails` 是**本拍失败后的内存态（fail/1）**；`dns_up/fail_open/dns_failover/vpn/probe_ts`
  来自**上一拍 `state_write net`** 的持久化快照——主循环在本拍末尾才重写 net.json，所以 `dns_failover`
  等可能滞后一拍（本拍首次失败会设置 `DNS_PROBE_HINT=1`，但 `dns_failover` 要到下一拍才写）。
  不要把 `dns_failover=0` 解读为“没有 hint”。
- `dnslog` 是抓取时的当前大小（首败通常尚无重启；若后续进入 T 立即重启，grep 到的还是重启前日志大小）。
- 所有值都会被压成单 token；`|` 仅用于 `dnslog_tail` 行间分隔，不用于其它字段。
- 这些 helper 用 `$PROC`（默认 `/proc`，与 `dns5353_stopped` 相同）、`$NETMON_DIR`、`$AH_STATE_DIR`，
  因此测试可用 fake 目录完整覆盖（不碰设备）。

### 2.4 `dnslog_tail` 口径（shell 与 Go 相同）

- **过滤**：只收包含 `query[` 或 `reply ` 的非空行（`dnsmasq:` 与 `dnsmasq[pid]:` 前缀均可）；
  `started` / `forwarded` / `cached` / `noise` 等行不入 tail。
- **条数**：取文件里**最后 1–3 条**匹配行，按日志原顺序输出（不是倒序）。
- **压缩**：每行首尾空白去掉；内部空白（空格/Tab/`\r`）连续串压成 `_`；行间用 `|` 连接，整体无空格、
  无换行 → 单 token。
- **截断**：合并后若超过 **160 字节**，只保留**末尾 160 字节**（最新查询/回复；dnsmasq 日志一般 ASCII，
  IDN 为 punycode，字节≈字符）。截断可能落在某条行中间；不额外加 `…`。
- **缺失/空/无匹配**：`-`。
- 例：`dnsmasq: query[A]   a.example   from 192.168.1.1` → `dnsmasq:_query[A]_a.example_from_192.168.1.1`；
  3 条合并 `dnsmasq:_query[A]_a.example_from_192.168.1.1|dnsmasq[999]:_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1`。
- 局限：`dns.log` 无时间戳；tail 只是“最后几行线索”，不能证明时刻/耗时；若 `dnslog` 很大（最多
  4MB）只是大小量级。`query[` 后面的 `A/AAAA/...` 与 `reply`/`<CNAME>` 原样保留。

### 2.5 如何识别 `Recv-Q=0` 静默挂死样本

- `dns_probe=fail` + **`recvq=0`** +（通常）`state=S`：探针已经计数失败，但看门狗读到的 5353 UDP 队列
  **为空** → 不是“队列堆积 ≥512B×4”的既有 S-hang 触发路线；只有 2-strike（或 T 立即）会重启。
  若同一时刻没有 `dns_stopped_watch`/`dns_watch_context`（看门狗未触发），这条新事件就是唯一现场。
- `recvq=-` 表示 `ss` 不可用/无输出/无匹配（**不是 0**）；`recvq>0` 则是“探针失败且队列已有积压”，
  可再对照 `dns_stopped_watch` 的 `recvq=...B/...checks` 与 `dns_watch_context` 判断是否同一轮 S-hang。
- `state=T`：冻结，走 T 立即重启（不是静默挂死）；`state=D` 或 `wchan` 指向 I/O/锁、`load` 高、
  `memavail` 低、`dnslog` 接近 4MB 等，可作为阻塞/资源方向排查。
- `dnslog_tail` 最后一条只有 `query[...]`、没有对应 `reply` → 提示“查询已到 dnsmasq、未见回复”（上游慢/
  超时/卡在 worker）；最后有 `reply` 但探针仍 fail → 可能答错/迟到/被投毒（探针期望 `1.1.1.1 1.0.0.1`）
  或时间错位。两条都只是线索，需与 `dns_up/fail_open/dns_failover/vpn/probe_ts`、多域名 RTT 对齐。
- 查询示例：

```sh
E=/data/local/tmp/ah_state/events-$(date +%Y-%m-%d).jsonl
grep '"event":"dns_probe_fail_context"' "$E" | tail -5
grep '"event":"dns_probe_fail_context"' "$E" | grep ' recvq=0 ' | tail -5   # 静默挂死候选
grep '"event":"dns_probe_fail_context"' "$E" | grep ' recvq=[1-9][0-9]* ' | tail -5
grep 'dns_probe_fail: ctx ' /data/local/tmp/auto_hotspot.log | tail -5
# 对齐同一时间的看门狗/T/重启事件（按 ts 排序看）：
grep -E '"event":"(dns_probe_fail|dns_probe_fail_context|dns_probe_fallback|dns_probe_restart|dns_upstream_fallback|dns_stopped_watch|dns_watch_context)"' "$E" | tail -20
```

---

## 3. B：Go `dns_watch_context` 末尾追加 `dnslog_tail=`

- `src/ahnetd/dnswatch.go`：
  - 常量 `dnsWatchLogTailLines = 3`、`dnsWatchLogTailMax = 160`；
  - `dnsLogTailTokens(data, maxLines, maxBytes)` / `readDNSLogTailFrom(path)`：与 §2.4 **完全相同**的
    过滤/压缩/连接/末尾截断口径；空/缺文件返回 `""`；
  - `dnsWatchContext` 增 `dnslogTail`；`detail()` 在 `probe_ts=` 之后追加
    `dnslog_tail=<dashIfEmpty>`；`captureContext` 在重启前同时 `os.Stat` 与读 tail（只读，失败 `-`）。
- **既有 19 字段与顺序不变**：
  `pid state wchan rchar wchar syscr syscw load1 load5 load15 memavail dnslog dns_probe dns_fails dns_up fail_open dns_failover vpn probe_ts`，
  然后才是 `dnslog_tail=`。
- 事件 `dns_watch_context` 与日志 `⚠ dnsstop-watch: ctx ...` 仍是同一串；`dnswatch` 的触发顺序
  （claim → 可选 S-hang burst → 抓上下文 → `dns.watch_restart` → 旧 trigger 日志/`dns_stopped_watch`
  → ctx 日志/`dns_watch_context` → spawn）**未改**；`dns_stopped_watch` detail 未改。
- 追加后的 detail 形状（示例）：

```
pid=12038 state=S wchan=ep_poll rchar=123456 wchar=7890 syscr=321 syscw=45 load1=9.10 load5=8.20 load15=7.30 memavail=5123456 dnslog=1234567 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664321 dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_192.168.1.1|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_query[AAAA]_www.youtube.com_from_192.168.1.1
```

- 与 shell 新事件的差异（刻意保留）：Go `dns_watch_context` 的 `dns_probe/dns_fails` 仍来自**触发时
  `net.json` 快照**（1.92 既有行为），`dnslog_tail` 追加在末尾；shell `dns_probe_fail_context` 的
  `dns_probe/dns_fails` 是**内存态 fail/1**，`dnslog_tail` 紧随 `dnslog`。两个事件的 `dnslog_tail`
  语义一致，可直接对比；`dnslog` 大小也都在各事件自己的抓取点读取（均在重启前）。

---

## 4. 若后续做快速路径：仅方案，本轮不落地

- **观察**：`Recv-Q=0` 静默挂死目前只能等 `DNS_RESTART_AFTER=2`（约多等一整个 1s 探针周期+0.3s 复检；
  加 cooldown 约束）或看门狗 T。若能可靠识别 `recvq=0` 的真挂死，或可提前重启。
- **候选（未实现）**：主循环在 `dns_probe_fail_context` 出现后，对满足
  `recvq=0` + `state∈{S,R}` + `wchan` 非 D/阻塞 + 连续 N（如 2）次计数失败的样本，将本轮
  `DNS_RESTART_AFTER` 临时降为 1（或直接 `DNS_RESTART_PENDING=1`）；保留 30s 冷却与 2 次/300s
  force_fb 不变。可以做成 config 开关（默认关）。
- **为什么先不做**：docs/56 已见主上游单域名 200–1000ms 慢尖峰，且 1s 探针 + 0.3s 复检本身可能偶发
  两连失败；`recvq=0` 也可能是“查询尚未入队/刚被取走”的瞬时状态。误重启会加剧重启风暴（docs/56 已
  记 `dns_restarts_today` 88+）。必须先拿新事件统计：`recvq=0` 首败后 2-strike 是否已恢复、后续是否
  force_fb、同期多域名 RTT/`dnslog_tail` 特征，估算误报率后再决定；并且需要 lab/drill 验证。
- **本轮未改任何阈值/2-strike/冷却/force_fb**；`DNS_RESTART_AFTER=2`、`DNS_RESTART_COOLDOWN=30`、
  `DNS_FALLBACK_AFTER=3` 原样。

---

## 5. 测试与验证（本轮实际执行）

| 命令 | 基线 | 改动后 |
| :--- | ---: | ---: |
| `gofmt -l src/ahnetd`（`go fmt ./...` 后） | 空 | **空** |
| `go vet ./...`（src/ahnetd） | rc0 | **rc0** |
| `go test -count=1 -run '<dnswatch 相关>' -v ./...` | — | **11/11 PASS** |
| `go test -count=1 -v ./...` | — | **85 PASS / 4 SKIP / 0 FAIL**（全包含并发任务代码；4 个 Linux-only skip：`TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`、`TestWakeWaitInotifyLinux`） |
| `GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -o %TEMP%/<tmp> .` | — | **rc0**（未写 `bin/`） |
| `sh tests/test_probe_context.sh`（新） | — | **58/0**；`dash` 同为 **58/0** |
| `sh tests/test_dns_single.sh` | 238/0 | **248/0**（`sh` 与 `dash` 同；Git `usr/bin` 在 `PATH` 下） |
| `sh tests/test_netd.sh`（默认 PATH，后台用例跳过） | 155/0 | **161/0** |
| `dash tests/test_netd.sh`（Git `usr/bin` 在 PATH，含后台用例） | 161/0 | **167/0** |
| 逐个 `sh -n`：`tools/stabilityd.sh`、`tests/test_probe_context.sh`、`tests/test_dns_single.sh`、`tests/test_netd.sh` | rc0 | **4 个均 rc0**（`dash -n` 亦 rc0） |
| 全量 shell | — | **未跑**（按任务约束） |

- 环境：Windows + Go **1.27.5**（`%TEMP%\go\bin\go.exe`，`GOTOOLCHAIN=local`）；shell 用 Git `sh`/`dash`。
  `test_dns_single` 的 `sleep` 需把 `C:\Program Files\Git\usr\bin` 放进 `PATH`（否则改动前基线也会因
  `sleep: command not found` 出现 5 个环境性失败）；`test_netd` 默认 PATH 无 `sleep` 会跳过后台用例
  （155/161），用 `dash`+Git `usr/bin` 跑全量后台用例（161/167）。这些与本轮改动无关。
- Go 测试（`src/ahnetd/dnswatch_test.go`）：
  - 新 `TestDNSLogTailTokens`：最后 3 条/日志顺序、`query[`/`reply ` 过滤（排除 started/forwarded/
    cached）、Tab/多空格/`\r` 压缩、`dnsmasq[pid]:`、单条、空/无匹配、>160 字节取末尾 160 且保持单 token、
    `readDNSLogTailFrom` 缺文件 → `""`。
  - `TestWatchContextCapture`：fake dns.log 改为真实 query/reply 行，精确断言新 `wantDetail`（旧字段/
    顺序不变 + 末尾 `dnslog_tail=...`）、`dnslog=<len>`、事件/日志同串、事件顺序/旧 detail 不变。
  - `TestWatchContextMissingAndPartial`：缺失/坏文件时 `dnslog_tail=-` 且为**末尾字段**；`TestWatchT`
    补缺失时末尾 `dnslog_tail=-` 断言。
  - 既有 `TestWatchSHang`、`TestSHangBurstEscalation`（旧 detail、事件计数、force_fb 时机）继续通过。
- shell 测试：
  - 新 `tests/test_probe_context.sh`（58 断言）：full fake（S + Recv-Q=0 + dns.log 8 行 + net.json）逐字段
    精确断言；`recvq=0` vs 全缺失 `recvq=-`；部分坏（comm 含 `)`/空格、坏 io/loadavg/无 MemAvailable/
    net.json 缺键/无 query 行）逐字段回退；`dnslog_tail` 边界（最后 3 条、压缩、单 token、CRLF、>160
    截尾、空/缺/无匹配）；首败事件顺序（`dns_probe_fail` → `context` → `fallback`）与旧 detail；第二次
    失败不再写 context 且仍 2-strike+冷却重启；grace/看门狗忽略不写；T 首败仍立即 pending 且写
    `state=T`；stabilityd 源码契约（旧 `dns_probe_fail` 行、默认阈值未改）。
  - `tests/test_dns_single.sh`：eval 新 helpers/`state_get` 让首败 context 真正执行；新增 10 断言（首败
    新事件、旧 detail、`dns_probe=fail dns_fails=1 state=- pid=7777`、缺 dns.log 时 `dnslog=- dnslog_tail=-`、
    非首败不重复、源码契约）；旧 238 断言全部保留通过。
  - `tests/test_netd.sh`：新增 6 条源码契约（`dns_watch_context`、`dnslog_tail=`、`readDNSLogTailFrom`、
    `dnsLogTailTokens`、3 条/160 字节常量）；旧断言全部保留。
- 未执行：设备部署/自然样本观察、全量 shell 套件、actionlint/manifest/witness（lead 集成时做）。

---

## 6. 风险 / 回退 / 部署

### 6.1 风险与兼容性

- **事件/日志量**：仅 `DNS_PROBE_FAILS` 从 0→1 时多 1 条 JSONL + 1 行日志；持续故障期间 fails 不清零，
  不会每拍刷屏；恢复后下一次首败再 1 条。`dns-report.sh` 的事件扫描只白名单匹配
  `dns_proxy_start/dns_stopped_watch/dns_probe_restart/dns_upstream_fallback/dns_upstream_switch`，
  新事件不影响 `dns_restarts_today/1h`、`dns_last_restart_reason`（读源码确认）。WebUI 的通用事件列表
  会多看到一条长 detail（单行、合法 JSON）；外部脚本若按“最后一行=触发事件”取数需按 `event` 过滤
  （与 docs/46 §2.4 相同提醒）。
- **首次失败上下文开销**：一次 `ss -lun|awk`、`/proc` 若干小文件、`wc -c`、对 `dns.log` 做一次 awk
  扫描（现有上限约 4MB）、5 次 `state_get`（读 net.json）。只在首败执行（不在 0.25s watchdog 循环，
  也不在每次失败执行）；预计几十~几百 ms 量级（真机未测）。T 首败时它位于置 `DNS_RESTART_PENDING`
  之前，可能给主循环的 T 重启加一点延迟；独立 Go 看门狗仍按 0.25s 检测 T。若后续实测延迟敏感，可把
  `dnslog_tail` 扫描限制到文件尾部一段（先只读 tail chunk，未命中再全扫）或把 context 推迟到
  pending 之后——本轮未做，以保持事件“紧跟 `dns_probe_fail`”与真实现场。
- **net.json 滞后**：见 §2.3；不要用 `dns_failover=0` 判断本拍 hint；`probe_ts` 可判断快照新鲜度。
- **字段可读性**：真机上 `/proc/<pid>/io`、`wchan` 可能 SELinux 不可读 → 对应 `-`；`ss` 不可用 → `recvq=-`；
  `dns.log` 路径/权限变化 → `dnslog=-`、`dnslog_tail=-`。`-` 均不会中断触发。首次真机事件可据此确认。
- **`dnslog_tail` 边界**：无时间戳；最多 3 条且 ≤160 字节（截断可能从行中间开始）；只含 query/reply
  （不含 forwarded/cached）；dnsmasq 行内若出现 `|` 会与分隔符混淆（正常域名/IP 不会）；非 ASCII
  极端情况下按字节截断可能切到 UTF-8 多字节字符（dnsmasq 日志通常 ASCII/punycode）。
- **Go 侧读取**：`os.ReadFile(dns.log)` 在触发时读整文件（≤4MB）取末尾 3 条；只在 trigger 路径且
  claim 成功后执行，不读时不产生额外 I/O；失败即 `-`。`dns_watch_context` 只多一个末尾字段，旧字段
  顺序/值不变；`dns_stopped_watch` 完全未动。
- **测试依赖**：shell 测试依赖 Git `usr/bin` 的 `wc/tr/tail/awk/sed`（Windows 上 `sleep` 需 PATH）；
  `dns_probe_fail_context` 依赖同文件 helpers 与 `state_get`（真实 stabilityd 顶部已 source
  `tools/state.sh`；测试单独 eval）。**不要只 `fn dns_probe_failed` 而不 eval helpers**（旧
  `test_dns_single` 已更新）。

### 6.2 回退

- 还原：`src/ahnetd/dnswatch.go`、`src/ahnetd/dnswatch_test.go`、`tools/stabilityd.sh`、
  `tests/test_probe_context.sh`（删）、`tests/test_dns_single.sh`、`tests/test_netd.sh`、本文件；
  重新部署旧 `bin/ah-netd`/`tools/stabilityd.sh`。无 state schema/配置迁移；旧事件保留且解析不变；
  新事件只是额外 JSONL 行，回退后无需清理（按 `event` 过滤即可）。

### 6.3 部署 / 观察建议（lead）

1. **集成分**：Go 改动在 `dnswatch.go` → 由 lead 用 `tools/build-netd.sh` 重建 `bin/ah-netd`
   （**本轮未改 `bin/`**，也未改版本/module.prop）；部署 `tools/stabilityd.sh`。重启 netwatch（加载新
   Go 二进制）与 stabilityd（加载新 shell），按 lead 常规流程即可；无需改 config/schema/service。
   若只部署 shell 而沿用旧 `ah-netd`：新的 `dns_probe_fail_context` 可用，但 `dns_watch_context`
   不会带 `dnslog_tail`。
2. **部署后自检**：
   ```sh
   sh -n tools/stabilityd.sh
   grep 'dnswatch started' /data/local/tmp/auto_hotspot.log | tail -1
   grep 'dns_probe_fail: ctx ' /data/local/tmp/auto_hotspot.log | tail -3
   E=/data/local/tmp/ah_state/events-$(date +%Y-%m-%d).jsonl
   grep '"event":"dns_probe_fail_context"' "$E" | tail -3
   grep '"event":"dns_watch_context"' "$E" | tail -3
   ```
   首次自然/演练 `dns_probe_fail` 后，确认紧跟一条 `dns_probe_fail_context`，并核对 21 字段无缺项、
   `recvq=0`/`recvq=-` 区分正确、`dnslog_tail` 为单 token（日志与事件同串）。
3. **等自然 S-hang/探针失败**（或 lead 做 T/freeze 演练）：按 §2.5 的 grep 过滤 `recvq=0` 样本；
   与同一天 `dns_watch_context`（recvq≥512 的 S-hang）、`dns_stopped_watch`、`dns_proxy_start`、
   `dns_upstream_fallback`、`dns-rtt`/直连 RTT（task-15 docs/58）按 ts 对齐。记录首败→2-strike 重启的
   时间差、是否 force_fb、`dnslog_tail` 最后一条是 query 还是 reply。
4. **仍待真机验证**：`/proc/<pid>/io`/`wchan` 可读性、`ss` Recv-Q=0 与看门狗一致性、`dns.log` 大小与
   扫描耗时、T 首败的额外延迟、`dns_probe_fail_context` 是否在 WebUI 事件列表正常显示（未知事件应
   被通用列表展示；`dns-report` 不影响）。未 SSH、未部署、未改版本、未 commit。

### 6.4 本轮改动文件

- `src/ahnetd/dnswatch.go`：`dnsWatchLogTailLines/Max`、`isDNSLogQueryOrReply`、`dnsLogTailTokens`、
  `readDNSLogTailFrom`、`dnsWatchContext.dnslogTail`（`detail()` 末尾追加）、`captureContext` 读取。
- `src/ahnetd/dnswatch_test.go`：新 `TestDNSLogTailTokens`；上下文精确断言/缺失/末尾字段更新。
- `tools/stabilityd.sh`：新增 `dns_ctx_*` + `dns_probe_fail_context` helper（`dns5353_stopped` 之后）；
  `dns_probe_failed` 首败 `event dns_probe_fail` 之后调用一次。
- `tests/test_probe_context.sh`（新）：58 断言覆盖 fake /proc/dns.log/net.json/ss、recvq=0 与缺失、
  字段/顺序/tail 边界/事件顺序/2-strike 不变/T 首败/源码契约。
- `tests/test_dns_single.sh`：eval helpers + 10 条 1.95 断言（旧 238 条保留）。
- `tests/test_netd.sh`：+6 条 Go 源码契约（`dnslog_tail=` / helpers / 常量）。
- `docs/57-shang-probe-evidence.md`：本文件（`docs/README.md` 索引未改，由 lead 集成时补）。

---

## lead 集成后记（1.95）

- 设备 21:56 部署 1.95（`bin/ah-netd` sha `afbe1374…`，manifest files=158/buildId `95-20261219T135500Z-nogit`）；netwatch 重启 pid 9566、stabilityd pid 9962；`vpn=on`、`probe=ok`、`audit in sync`。
- 真机验证 `dns_watch_context` 追加 `dnslog_tail`：`dns-freeze` drill（14/0，9.5s）T 事件：`... probe_ts=1797688637 dnslog_tail=dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1|dnsmasq:_reply_one.one.one.one_is_1.1.1.1|dnsmasq:_reply_one.one.one.one_is_1.0.0.1`（字段在末尾，旧字段/顺序不变）。
- 21:57–22:00 尚未出现自然 `dns_probe_fail_context`（自然 S-hang 由 watchdog 先接管；`dns_probe_fail` 事件今日在 22:00 前 13 次）；离线 `test_probe_context` 58/0、`test_dns_single` 253/0、`test_netd` 173/0 覆盖 `recvq=0` 与 tail。后续观察命令：`grep '"event":"dns_probe_fail_context"' events-*.jsonl | grep ' recvq=0 '`。
- **22:00:37 / 22:03:21 自然 S-hang 首次带 `dnslog_tail`（重大线索）**：
  - `ts=1797688837`（22:00:37）`recvq=2304B/4checks pid=23991`，context `state=S wchan=wait_woken`，tail = `www.msftconnecttest.com_from_10.119.89.207 | dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1 | dnsmasq:_query[A]_config.immersivetranslate.com_from_10.119.89.207`
  - `ts=1797689001`（22:03:21）`recvq=1024B/4checks pid=11221`，tail = `…akamai.net_is_23.214.168.115 | dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207 | dnsmasq:_query[A]_ai.immersivetranslate.com_from_10.119.89.207`
  - → S-hang 触发时 dnsmasq 最后处理的**客户端查询**是 `www.msftconnecttest.com` / `config.immersivetranslate.com` / `ai.immersivetranslate.com`（PC 10.119.89.207），与 docs/56 的“其它域名/特定查询慢”方向一致；one.one.one.one 探针查询夹在其间仍正常。两次相隔 164s（<300s）→ force_fb 223.5.5.5；22:05:42 回主。
  - `dns_probe_fail_context` 截至 22:05 仍为 0（自然 S-hang 由 watchdog 先接管；probe 失败事件今日 16 次但部署后暂无首败）；继续等自然样本或独立故障注入。
- **1.96 汇总（shang-correlate 真机，23:30）**：1.95 部署后至 23:30 的 5 个带 tail 自然 S-hang 的 `tail_last_query` 分别是 `config.immersivetranslate.com`、`ai.immersivetranslate.com`、`i.ytimg.com`、`ynuf.alipay.com`、`dc.services.visualstudio.com`（Top 各 1 次）；全部是客户端域名，不是 one.one.one.one。`probe_fail_context` 仍为 0（自然 probe 失败未在部署后出现）。
- 未改阈值/2-strike/冷却（仅取证）；快速路径方案仍未落地。

---

## 1.97 lead 真机补记：受控 probe-fail 演练（首份 `recvq=0` context + 2-strike 实机）

方法：`iptables -w 8 -I OUTPUT 1 -o lo -p udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP`，只丢**本机出向 lo→5353** 的探针/RTT 查询；**不影响 wlan2 入向客户端查询**（客户端 DNS 经 INPUT/5353；PC ping/解析正常）。18s 后 detached 清理规则，并确认 `iptables -S OUTPUT | grep -c ah-drill-probe-fail = 0`。

三次（2026-12-20，events-2026-12-20.jsonl）：
1. 00:11:19（drop ~7s）：`dns_probe_fail` + **`dns_probe_fail_context`**：`dns_probe=fail dns_fails=1 state=S pid=14205 recvq=0 wchan=do_sys_poll rchar=1026 wchar=883015 syscr=9 syscw=65403 load1=12.66 load5=12.34 load15=11.60 memavail=3726132 dnslog=883003 dnslog_tail=dnsmasq:_reply_www.msftconnecttest.com.edgesuite.net_is_<CNAME>|dnsmasq:_reply_a39.d.akamai.net_is_23.2.20.202|..._23.2.20.215 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696674`；`dns_probe_fallback`；随后恢复（after 1 fail, hint=1, pid=14205）。
2. 00:11:39（drop ~6s）：再 1 次首败 context（`recvq=0 state=S wchan=do_sys_poll`，tail 为 msft/akamai reply）；恢复。
3. 00:11:59–00:12:17（drop 18s）：00:11:59 fail1+context（tail azurefd CNAME/reply）→ 00:12:03 fail2 → `dns_probe_restart` + `dns_proxy_start pid=20522`（00:12:04）→ grace 内不计 → 00:12:08 fail3 → `dns_upstream_fallback ttl=120`（无 reason=shang_burst；probe 驱动）+ `dns_proxy_start pid=22504`（00:12:10）→ grace → 00:12:17 恢复（after 5 fails, hint=1, pid=22504）；`dns_restarts_today=2`、`dns_alert=1 reason=force_fb=66s`（force_fb 期间；TTL 后回落）；`audit in sync`、PC 正常。

→ **`dns_probe_fail_context` 真机路径验证**；`recvq=0` 有效（不是 `-`）。注意：这 3 次 `recvq=0` 时 dnslog_tail 都是 **reply**（dnsmasq 正在给客户端作答），说明 **`recvq=0` 本身不等于静默挂死**；需结合 tail/后续恢复/客户端 query 判断。3 次均为本地探针被丢，不是真实上游/挂死；2-strike/restart/fallback 逻辑在真实环境被完整走通。

### 1.97 自然样本：`dns_probe_fail_context`（recvq=0）→ 3s 后 S-hang（recvq=6912B）

2026-12-20 01:02:32–01:02:36（**非演练**；脚本 drill 已于 00:59:19 结束，TTL 后 01:01 回主、dns pid 12432）：
- 01:02:32 `dns_probe_fail`（first fail）→ 01:02:33 `dns_probe_fail_context`：`dns_probe=fail dns_fails=1 state=S pid=12432 recvq=0 wchan=wait_woken rchar=2176 wchar=19489 syscr=36 syscw=1379 load1=9.68 load5=11.15 load15=11.37 memavail=5272236 dnslog=18559 dnslog_tail=dnsmasq:_reply_ax-0001.ax-msedge.net_is_150.171.28.10|dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1|dnsmasq:_query[HTTPS]_www2.bing.com_from_10.119.89.207 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797699746`；`dns_probe_fallback`。
- **3s 后 01:02:35** `dns_stopped_watch`：`recvq=6912B/4checks pid=12432`；`dns_watch_context`：`state=S wchan=wait_woken ... dns_probe=fail dns_fails=1 ... dns_failover=1 ... dnslog_tail=..._reply_one.one.one.one_is_1.0.0.1|dnsmasq:_query[A]_settings-win.data.microsoft.com_from_10.119.89.207|dnsmasq:_query[HTTPS]_r.bing.com_from_10.119.89.207`；01:02:36 `dns_proxy_start pid=11932`；`dns_probe_ok` 1797699756（follow_ok delta 4s）。
- → **Recv-Q=0 的首败 probe context 可以是 S-hang 的前奏**：3s 内 Recv-Q 从 0 堆到 6912B（客户端 query tail：www2.bing.com → settings-win.data.microsoft.com/r.bing.com），随后 watchdog 以 Recv-Q 规则重启；因此 `recvq=0` 不能排除挂死，也不能单独当挂死证据（需看后续 tail/Recv-Q）。这也是首份**自然** `dns_probe_fail_context`；`--probe-fails` 汇总如 docs/61（5 次 = 4 演练 + 1 自然，全部 recvq_zero/state=S，tail reply 4 + query 1，restart 2、upstream_fallback 2、recovered 5）。
