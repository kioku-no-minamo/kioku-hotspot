# 46. 1.92 取证增强：dnswatch 触发上下文（dns_watch_context）+ 多域名 RTT 采样（2026-12-19）

> [← 返回文档索引](README.md) · [← 44 NETMON_DNS=0 / gating 实测](44-netmon-dns0-2026-12-19.md) · [← 43 15:08 自然 S-hang](43-natural-shang-vip-churn-2026-12-19.md)
>
> 目标版本 **1.92**（本轮只做**取证增强**；`module.prop` / 版本号 / README 索引未改，由 lead 集成）。
> 背景：docs/44 §3.1 的 16:36:50、17:10:25、17:11:08 自然 S-hang（15:08 见 docs/43）发生时
> **one.one.one.one 主上游 RTT 都正常（17–29ms）**，但 Recv-Q 1–17KB；17:10+17:11 首次自然触发 1.89 的
> `force_fb`。现有证据只有 `recvq/pid`、单域名 RTT 与粗粒度 soak，无法回答：
> ① 触发瞬间 dnsmasq 到底睡在哪个内核点、是否在写 dns.log / 等 I/O / CPU 抢占；
> ② 是不是“one.one.one.one 正常、其它域名慢”。本轮补这两类取证，**不改触发语义、不切上游、不碰设备**。

---

## 0. 总览

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **A. dnswatch 触发上下文** | `trigger()` 在 claim / force_fb 判定之后、写 `dns.watch_restart` 与 spawn 重启之前，只读抓 `/proc/<pid>/stat` state、`wchan`、`io` 的 `rchar/wchar/syscr/syscw`、`/proc/loadavg`、`/proc/meminfo MemAvailable`、`netDir/dns.log` 大小、`stateDir/net.json` 的 `dns_probe` 等；写**新事件** `dns_watch_context` + 一行日志 `⚠ dnsstop-watch: ctx ...`。旧事件 `dns_stopped_watch` 的 detail **原样未改**；缺失/不可读字段一律 `-`。 | `src/ahnetd/dnswatch.go`（`dnsWatchContext`、`captureContext`、`trigger`）；`dnswatch_test.go` |
| **B. 多域名 RTT 采样** | `tools/dns-rtt.sh` 每样本在原有 primary/fallback 之外，对当前 primary 再查 `www.msftconnecttest.com`、`www.google.com`、`www.youtube.com`（`DNS_RTT_NAMES` 可覆盖/关闭）；TSV **前 7 列完全不变**，追加第 8 列 `extras`（`name=ms/rc;...`）；`report` 保留旧三行汇总并逐域名输出 `domain=... avg_ms=... max_ms=... failures=...`。 | `tools/dns-rtt.sh`；`tests/test_dns_rtt.sh` |
| **测试** | Go 基线 27 PASS/3 SKIP/0 FAIL → **29 PASS/3 SKIP/0 FAIL**（+`TestWatchContextCapture`、`TestWatchContextMissingAndPartial`；3 个 Linux-only 在 Windows skip）。`test_dns_rtt.sh` 36/0 → **73/0**（+37 断言；dash 下同为 73/0）。`test_netd.sh` **144/0** 不变。`gofmt -l` 空、`go vet` rc0、`sh -n` rc0。未跑全量（按任务约束）。 | §4 |
| **仍未做** | 未 SSH 设备、未部署、未 commit；**尚无带有 1.92 上下文的自然 S-hang 样本**；新事件在真机 `/proc/<pid>/io`、`wchan` 是否可读未知；`dns_report`/UI 未新增展示（未知事件被忽略，不影响既有统计）。 | §5–§7 |

---

## 1. 背景与设计约束

- docs/40 §2/§3、docs/41 §1/§5、docs/43 §1/§5、docs/44 §3.1：S-hang 时主上游 `one.one.one.one` RTT 正常
  （15:08 主 15–21ms；16:36/17:10/17:11 17–29ms）、0 失败；负载/内存/RSS/fd 正常；但 Recv-Q 1–17KB。
  因此“慢主上游 + strict-order”不能解释自然 S-hang；需要**触发时刻的进程态**与**多域名 RTT** 来分辨：
  dnsmasq 本地阻塞（事件循环 / 日志 I/O / 锁 / CPU）、单个域名上游慢、或探针域名特例。
- 约束：
  1. **不破坏旧格式**：`dns_stopped_watch` 的 detail 仍是 `state=T pid=<pid>` / `recvq=...B/Nchecks (S-hang?) pid=<pid>`；
     旧 7 列 `dns-rtt.tsv` 仍可读、旧 `report` 三行输出不变。
  2. **不改变判定**：T 立即、2s/claim 去重、4 次 Recv-Q、S-hang 突发 2 次/300s → `force_fb`、NETMON/NETMON_DNS gating 都不动。
  3. 上下文读取全部**只读、容错、无 shell fork**；任何失败只让字段变 `-`，不能让触发失败或明显延迟。
  4. 可离线 fake：`procRoot`、`netDir`、`stateDir` 都是 `dnsWatchConfig` 已有字段，单测不碰设备。

---

## 2. A：dnswatch 触发上下文（`dns_watch_context`）

### 2.1 触发顺序（`src/ahnetd/dnswatch.go` `trigger()`）

```
claim(now)（3s 去重，不变）
  └─ 失败：日志 skip duplicate，返回（不抓上下文、不写事件）
  └─ 成功：
       strings.HasPrefix(reason, "recvq=") → noteSHangBurst(rt, now)   （不变；可能写 dns.force_fb + dns_upstream_fallback）
       pid := readDNSWatchPID(netDir)
       ctx := captureContext(pid)          ← 1.92 新增：重启前快照（只读）
       writeWatchRest(now)                 （dns.watch_restart，不变）
       logWatch("⚠ dnsstop-watch: 5353 pid=... <reason> → netmon dns restart ...")   （不变）
       appendEvent("dns_stopped_watch", now, "<reason> pid=<pid>")                    （不变）
       logWatch("⚠ dnsstop-watch: ctx " + ctx.detail())                               ← 新增
       appendEvent("dns_watch_context", now, ctx.detail())                             ← 新增
       spawnRestart()                      （netmon dns restart，不变）
```

- 事件顺序：**`dns_stopped_watch` 紧邻在前，`dns_watch_context` 紧随其后，同 `ts`**（同一个 `now`，都在 `dns_proxy_start` 之前）。
  对齐既可按 `ts`，也可取同一天 JSONL 中 `dns_stopped_watch` 的下一行。（S-hang 第 2 次触发时 `dns_upstream_fallback` 会先一步写出，见 §5。）
- 日志顺序：先旧 trigger 行，再 `⚠ dnsstop-watch: ctx ...`；**旧 trigger 行文字不变**。
- 1.92 只在真正 `claim` 成功时抓上下文：claim 失败的 skip duplicate、2s 内重复 T、阈值以下 Recv-Q 均不写 context 事件、不增加日志。

### 2.2 新事件格式

事件（`$AH_STATE_DIR/events-YYYY-MM-DD.jsonl`，新增一种 `event`，旧事件字段不变）：

```json
{"v":1,"ts":1797664325,"event":"dns_watch_context","detail":"pid=12038 state=S wchan=ep_poll rchar=123456 wchar=7890 syscr=321 syscw=45 load1=9.10 load5=8.20 load15=7.30 memavail=5123456 dnslog=1234567 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664321"}
```

同一条的日志（`$NETWATCH_LOG`，默认 `/data/local/tmp/auto_hotspot.log`）：

```
[12-19 17:12:05] [stabilityd] ⚠ dnsstop-watch: ctx pid=12038 state=S wchan=ep_poll rchar=123456 wchar=7890 syscr=321 syscw=45 load1=9.10 load5=8.20 load15=7.30 memavail=5123456 dnslog=1234567 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664321
```

> 例中数值仅示意；`ts=...` 与同一触发的 `dns_stopped_watch` 相同。`ctx` 日志行由 `writeWatchLog` 加 `[时间] [stabilityd] ` 前缀。

### 2.3 字段表（顺序固定，空格分隔 `key=value`）

| key | 来源 | 说明 / 缺失行为 |
| :--- | :--- | :--- |
| `pid` | `netDir/dns.pid` | 与 `dns_stopped_watch` 的 `pid=` 相同；缺失为 `0` |
| `state` | `procRoot/<pid>/stat` 第 3 字段（comm 用最后一个 `") "` 切） | `T`/`t`/`S`/`R` 等；读不到 `-` |
| `wchan` | `procRoot/<pid>/wchan` | 内核等待点（如 `ep_poll`、`do_wait`）；`0` 表示抓取瞬间在跑（保留 `0`，不当作缺失）；缺失/空 `-` |
| `rchar` `wchar` `syscr` `syscw` | `procRoot/<pid>/io` | 仅接受十进制数字；文件缺失/无权限/SELinux 拒绝/坏行 → 该字段 `-`（**容忍部分字段缺失**） |
| `load1` `load5` `load15` | `procRoot/loadavg` | 前 3 个浮点数；缺失/格式坏 → 三个都 `-` |
| `memavail` | `procRoot/meminfo` 的 `MemAvailable` | 单位 **kB**；缺该行 → `-`（不回落 MemFree） |
| `dnslog` | `stat(netDir/dns.log)` | 触发时 `dns.log` 的字节数（重启会截断，故记录重启前大小）；缺失/目录 → `-` |
| `dns_probe` `dns_fails` `dns_up` `fail_open` `dns_failover` `vpn` `probe_ts` | `stateDir/net.json` | 只读取这些键（`conf/schema/net.schema` 字段；兼容字符串/数字/bool）；文件缺失/坏 JSON/缺键 → `-` |
| — | 不包含 `recvq` | 触发阈值 `recvq=...` 仍由 `dns_stopped_watch` 的 reason 提供，避免重复/二次读数不一致 |

- 所有值会压成单个 token（空白/换行→`_`）；`-` 表示缺失/不可读，绝不因上下文失败而中断触发。
- `/proc/<pid>/io` 的 4 个计数是**进程启动以来的累计值**，单点快照不是速率：主要与 `dnslog` 大小、`syscr/syscw`、
  同 pid 的后续样本（若未重启）一起看；上下文在重启前，所以通常会随 pid 更换而清零。
- `probe_ts` 是 stabilityd 最近一次写 `net.json` 的 epoch，可用于判断 `dns_probe` 快照的新鲜度。
- 上下文不写 `dns.force_fb`、不改 `dns.restart_req`/`dns.watch_restart` 内容；`dns.watch_restart` 仍只在原位置写一次。

### 2.4 兼容性

- `dns_stopped_watch` 的 detail 在代码里仍是 `fmt.Sprintf("%s pid=%d", reason, pid)`，**旧测试/解析器不变**。
- `tools/dns-report.sh` 的事件扫描只匹配 `dns_proxy_start / dns_stopped_watch / dns_probe_restart / dns_upstream_fallback / dns_upstream_switch`（读源码确认），
  新事件名不在其中 → `dns_restarts_today/1h`、`dns_last_restart_reason` 均不受影响；无需改它。
- 新增一个事件意味着**每次触发从 1 行变 2 行**：仓库内唯一假设“一次触发一行事件”的是 `dnswatch_test.go` 的 `TestWatchT`（原来对整文件 `json.Unmarshal`），
  已改为逐行 JSONL 解析并保留旧 detail 断言；`TestWatchSHang`/`TestSHangBurstEscalation` 也补了事件计数与旧 detail 断言。
  外部若有人按 `tail -1 events-*.jsonl` 取触发事件，需要按 `event` 过滤（例如 `grep '"event":"dns_stopped_watch"'`）。
- 测试（fake procRoot/netDir/stateDir，不碰设备）：
  - `TestWatchContextCapture`：完整 fake（stat `S`、wchan `ep_poll`、io 4 项、loadavg、MemAvailable、1234B dns.log、net.json `dns_probe=fail` 等）
    → 精确断言 ctx 日志/事件 detail、事件顺序与旧 detail、`dns.watch_restart=5008`、单次 S-hang 不写 `force_fb`。
  - `TestWatchContextMissingAndPartial`：缺 wchan、空 wchan、部分 io（`wchar=55`，`syscr=bad`）、坏 loadavg、无 MemAvailable、坏 net.json、无 dns.log
    → 全部 `-`；T 仍立即触发（spawn=1）。
  - `TestWatchT`：仍断言 T 立即（1000 触发）、2s 内不重复、3s claim 去重、4s 后再触发；新增断言 dedupe 不写 context、两次触发=2 个 context；
    旧 `dns_stopped_watch` detail=`state=T pid=4242` 不变。
  - `TestWatchSHang`：旧 detail=`recvq=512B/4checks (S-hang?) pid=4242` 不变；context 紧随同 ts、`pid=4242 state=S`；阈值以下不加事件。
  - `TestSHangBurstEscalation`：原有 force_fb 阈值/TTL/不重写/窗口裁剪断言全部保留；补充 4 次触发 = 4 stopped + 4 context、2 fallback，且每条 stopped detail 仍是旧格式。
  - `TestTetherGuard`、`TestRunDNSWatchHeartbeatAndExit`、`TestDNSWatchConfigActive`、`TestLoadDNSWatchConfig` 未改并继续通过。

---

## 3. B：多域名 RTT 采样（`tools/dns-rtt.sh`）

### 3.1 TSV 布局（旧 7 列不变，追加第 8 列）

```
ts	primary	fallback	primary_ms	primary_rc	fallback_ms	fallback_rc	extras
1797664325	198.19.255.254	223.5.5.5	12	0	45	0	www.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0
```

- 前 7 列与 1.88–1.91 **完全一致**（同名列、同含义、同主/备去重逻辑）→ 旧的 `cut -f1..7` / awk 分析继续可用。
- `extras`（第 8 列）：`name=ms/rc` 以 `;` 分隔；`ms` 是 `ah-netd dnsprobe --rtt` 的 `rtt_ms=`，`rc` 是退出码（`0` 成功；非 0 失败，含 `timeout 3` 的 124）。
  缺值写 `-`（如 `dns.up` 缺失/非法时 `name=-/-`）；无额外域名时该列为空。
- 旧文件（只有 7 列）**原地兼容**：`report` 跳过第 8 列缺失的行；旧 7 列表头保持不动，新行直接追加 8 列。
  新文件（原本不存在/为空）由 `run` 写 8 列表头。旧文件里 7 列头 + 新 8 列行可共存，`report` 均能读（§4 混合 fixture）。
- 仍写同一个 `$AH_NET_DIR/dns-rtt.tsv`（未新建 `dns-rtt-multi.tsv`）；`status`、`stop`、`start` 行为与行数语义不变。

### 3.2 域名列表：`DNS_RTT_NAMES`

- 默认（`DNS_RTT_NAMES` **未设置**）：`www.msftconnecttest.com www.google.com www.youtube.com`。
- 覆盖：`DNS_RTT_NAMES="www.example.com,www.google.com"`（**空格或逗号**分隔均可）；每样本按顺序各查一次。
- 关闭额外域名：`DNS_RTT_NAMES=`（设为空）或 `DNS_RTT_NAMES=-`；此时仍输出 8 列（`extras` 为空），只做旧的主/备两次探测。
- 规范化：过滤非法字符（仅允许 `[A-Za-z0-9._-]`）、`none`/`-`、与 base 域名（`DNS_PROBE_NAME`，默认 `one.one.one.one`）相同的项以及重复项。
- **额外域名只测当前 primary**（`dns.up`），不额外测 fallback；primary 是 223.5.5.5 时（fail-open / force_fb 生效）自然就是在测 fallback。
  这样默认每样本 5 次 dnsprobe（base primary + 3 extra + base fallback；主=备时 4 次）；每次 `--timeout 1s`，正常最坏 ~5s/样本
  （`timeout 3` 兜底时单次最多 3s，极端卡死可到 ~15s，仍小于 30s 周期）。
- `probe_ms <ip> [name]` 增加可选 name；base 列仍用 `DNS_PROBE_NAME`，extra 用列表域名；`--rtt`/`--timeout 1s` 未变。

### 3.3 `report`：保留旧三行，追加各域名

旧 7 列 fixture 的输出仍是原来的三行，再追加 base 域名行（base 走 primary 列；`DNS_PROBE_NAME` 当前值）：

```
samples=3 span_s=60 primary=198.19.255.254 fallback=223.5.5.5
primary_avg_ms=21.0 primary_max_ms=30 primary_failures=1
fallback_avg_ms=48.3 fallback_max_ms=50 fallback_failures=0
domain=one.one.one.one upstream=primary samples=3 avg_ms=21.0 max_ms=30 failures=1
```

旧行 + 新行混合（§4 的 `rtt-multi.tsv` fixture）追加 extra 域名行：

```
samples=4 span_s=90 primary=198.19.255.254 fallback=223.5.5.5
primary_avg_ms=20.7 primary_max_ms=30 primary_failures=1
fallback_avg_ms=48.0 fallback_max_ms=50 fallback_failures=0
domain=one.one.one.one upstream=primary samples=4 avg_ms=20.7 max_ms=30 failures=1
domain=www.msftconnecttest.com upstream=primary samples=2 avg_ms=608.0 max_ms=1200 failures=1
domain=www.google.com upstream=primary samples=2 avg_ms=460.0 max_ms=900 failures=0
domain=www.youtube.com upstream=primary samples=2 avg_ms=28.0 max_ms=28 failures=1
```

逐域名行格式：`domain=<name> upstream=primary samples=<N> avg_ms=<x.x> max_ms=<int> failures=<int>`。

- `samples`：该域名出现且不是 `-/-` 的行数；`failures`：`rc` 非空、非 `-` 且非 0 的次数；`avg/max`：只统计数字 `ms`。
  与旧 primary 语义一致：**`rc` 非 0 但有数字 `rtt_ms` 的值仍计入 avg/max**（如 `777/1`）；`-/124` 这类无 ms 的失败只计 `samples/failures`，不进 avg。
- base 域名行来自 primary 列，名字取**当前** `DNS_PROBE_NAME`（仅作标签；历史行实际查询名取决于当时配置）；extra 域名名内嵌在行里，不依赖 report 时 env。
- 旧三行 `primary_*` / `fallback_*` 的数值与语义未改；新增行不改变它们的计算。

### 3.4 用法

```sh
sh tools/dns-rtt.sh sample                 # 打印一行（默认 3 个额外域名）
sh tools/dns-rtt.sh report                 # 汇总当前 $AH_NET_DIR/dns-rtt.tsv
sh tools/dns-rtt.sh report FILE            # 汇总指定文件
DNS_RTT_NAMES="www.msftconnecttest.com www.google.com" sh tools/dns-rtt.sh sample
DNS_RTT_NAMES= sh tools/dns-rtt.sh sample  # 关闭额外域名（只做主/备）
DNS_RTT_NAMES="www.google.com www.youtube.com" sh tools/dns-rtt.sh start 30
```

- 后台采样仍由 `service.sh` 的 `dns-rtt.sh start 30` 启动（**service.sh 未改**，因此默认启用 3 个额外域名）；
  若要在设备上持久覆盖域名，可由 lead 在部署时用 env 手动 `stop` 再 `start`（或后续改 service，不在本轮写范围）。
- 只读 DNS，不改配置/路由/5353；不改 `dns.up`、`dns.force_fb`、`netctl`。
- 额外探测失败不会写事件/日志（每样本最多 stderr 丢弃）；`dns-rtt.sh` 自身退出行为未变。

### 3.5 怎么用多域名区分“单域名正常、其它域名慢”

- **base 正常（如 12–30ms，失败 0），某个/某些 extra 的 `max_ms` 很大或 `failures>0`** → 不是“整个主上游慢”，
  更像**该域名相关的上游/缓存/解析路径**问题（例如某域名上游超时、缓存未命中、CNAME 链）。
  例（§4 端到端）：`one.one.one.one` 12ms/0，`www.fast.example` 13ms/0，`www.lag.example` 900ms/0，`www.slow.example` 777ms/rc1。
- **base + 全部 extra 同时慢/失败** → 更像主上游/隧道/VPN 路径整体问题（与单域名 RTT 正常矛盾时需看采样时刻偏差：RTT 每 30s 一次，S-hang 可能在两次采样之间）。
- **base 失败但 extra 正常** → 可能 `DNS_PROBE_NAME` 特定（缓存/域名策略/探针查询类型）。
- 与 events 对齐：取 S-hang `ts`，看 `dns-rtt.tsv` 前后各 1–2 行（±30–60s）及各域名 `report` 的 max/fail；再结合 `dns_watch_context` 的 `wchan/io/dnslog/dns_probe`。
- 仍有限制：默认 3 个域名不覆盖客户端全部查询；每 30s 一次可能错过瞬时尖峰；额外域名只测 primary（fallback 仅 base 名）；
  `www.youtube.com` 可能答 CNAME（`dnsprobe` 只看 A 记录，RCODE=0 时 rc=0 即使没有 A —— 对“上游是否响应”仍有效）。

---

## 4. 测试与验证（本轮实际执行）

| 命令 | 基线 | 改动后 |
| :--- | ---: | ---: |
| `cd src/ahnetd && gofmt -l .` | 空 | **空**（`dnswatch.go`、`dnswatch_test.go` 已 gofmt） |
| `cd src/ahnetd && go vet ./...` | rc0 | **rc0** |
| `cd src/ahnetd && go test -count=1 -v ./...` | 27 PASS / 3 SKIP / 0 FAIL | **29 PASS / 3 SKIP / 0 FAIL**（3 个 Linux-only 在 Windows skip，与基线同） |
| `sh tests/test_dns_rtt.sh` | 36/0 | **73/0**（+37 断言）；`dash` 下同为 **73/0** |
| `sh tests/test_netd.sh`（源码契约，相关回归） | 144/0 | **144/0** |
| `sh -n tools/dns-rtt.sh` / `sh -n tests/test_dns_rtt.sh` | rc0 | **rc0** |
| `GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build`（输出到临时目录，未写 `bin/`） | — | **rc0**（arm64 静态二进制可构建） |
| 全量 shell | — | **未跑**（按任务约束；仅跑上述相关测试） |

> 注：Go 计数为本任务改动单独加入时的基线对比（27→29 PASS，+2 测试）。并发工作树随后并入了其它任务的测试，
> 末次全包观测为 **42 PASS / 3 SKIP / 0 FAIL**；dnswatch 相关 12 个测试 `-run` 单跑 **12/12**。最终全包计数以 lead 合并时为准。

- Go 新增/改动：
  - 新 `TestWatchContextCapture`：完整 fake procRoot + netDir/dns.log + stateDir/net.json；断言日志两行（旧 trigger 行 + `ctx` 行）、事件两条
    （`dns_stopped_watch` 旧 detail、`dns_watch_context` 全字段、同 ts/顺序）、`dns.watch_restart`、单次 S-hang 不写 `force_fb`。
  - 新 `TestWatchContextMissingAndPartial`：缺失/坏文件/坏格式 → `-`；T 立即触发；旧 detail 不变。
  - 更新 `TestWatchT`（JSONL 逐行解析、旧 detail 保留、context 存在、dedupe 不写 context、2 次触发 2 个 context）、
    `TestWatchSHang`（旧 detail 保留、context 紧随同 ts、阈值以下无事件）、`TestSHangBurstEscalation`（旧 force_fb 断言保留 + 4/4/2 事件计数 + 旧 detail 校验）。
- shell `tests/test_dns_rtt.sh`（fake ah-netd 按 `server:name` 应答）：
  - 默认 3 域名 → 8 列、5 次调用、extras 顺序/值、只测 primary；
  - `DNS_RTT_NAMES` 空格/逗号覆盖、过滤 base/重复/非法名、空/`-` 关闭（仍 8 列、2 次调用）；
  - 旧列语义（主/备、主=备去重、失败/缺失、extras 关闭）；
  - `report`：旧 7 列文件（旧三行 + base 行、无 extra 行）、旧行+新行混合 fixture（4 样本，逐域名 avg/max/fail，`-/124` 语义）；
  - 端到端“base 正常、fast 正常、lag 900ms、slow 777ms/rc1” → sample 编码 + report 逐域名可见；
  - help 含 `DNS_RTT_NAMES`/`extras`、service.sh 自启断言、status/report 错误路径。
- 本机复现说明（Windows/MSYS）：shell 测试需 Git `usr/bin` 在 `PATH`（`chmod`/`sleep` 等）并用 Git `sh`/`dash`；
  否则改动前的基线也会因 `chmod: command not found` 让 fake ah-netd 不可执行而失败（与本轮无关）。Go 用 Go 1.27.5。
- 未执行：设备部署/真机事件观察、全量 28 文件、actionlint、manifest/witness（均由 lead 集成时做）。

---

## 5. 真机部署 / 观察建议（lead）

1. **部署**：重建 `ah-netd`（含新 `dnswatch.go`）并替换；部署 `tools/dns-rtt.sh`；重启 `netwatch`（加载新 Go 看门狗二进制）
   和 `dns-rtt` 采样器（`sh tools/dns-rtt.sh stop; sh tools/dns-rtt.sh start 30`）。**不需要**改 `stabilityd`/`dhcpdns`/`netctl`/`module.prop`。
   - 旧 `dns-rtt.tsv` 可原样保留（新行追加 8 列、旧行 7 列，`report` 兼容）；如担心可先备份。
   - `service.sh` 未改：重启后默认 3 个额外域名随 `start 30` 生效。
2. **部署后自检**：
   ```sh
   sh tools/dns-rtt.sh status
   sh tools/dns-rtt.sh sample | awk -F'\t' '{print NF, $8}'     # 期望 8 与 3 个 name=ms/rc
   sh tools/dns-rtt.sh report | tail -8                         # 期望 domain=... 四行（base + 3）
   ```
   `dns-rtt` 的 `sample` 会真的查一次主/备/3 域名；正常应看到 base 12–30ms、3 个 extra 正常或个别慢，`report` 有 `domain=` 行。
3. **等自然 S-hang**（或既有触发）后取证：
   ```sh
   E=/data/local/tmp/ah_state/events-$(date +%Y-%m-%d).jsonl
   grep -E '"event":"(dns_stopped_watch|dns_watch_context|dns_proxy_start|dns_probe_fail|dns_probe_ok|dns_upstream_fallback)"' "$E" | tail -12
   grep 'dnsstop-watch: ctx' /data/local/tmp/auto_hotspot.log | tail -3
   sh tools/dns-rtt.sh report /data/local/tmp/ah_net/dns-rtt.tsv | tail -8
   tail -8 /data/local/tmp/ah_net/dns-rtt.tsv
   ```
   取 `dns_stopped_watch` 的 `ts`，其下一条 `dns_watch_context` 即该次快照（同 ts）；再看 `dns-rtt.tsv` 中该 ts 前后 1–2 行和 `dns_proxy_start`。
4. **解读线索（假设，待自然事件验证）**：
   - `state=S wchan=ep_poll` + `rchar/syscr` 不高 + `dnslog` 无明显增长 + all-RTT 正常 → dnsmasq 事件循环处于等待/空闲态
     或阻塞点不在可观测的 I/O 计数上；需结合查询突发、上游响应包时序（当前证据无法定论）。
   - `wchar/syscw` 与 `dnslog` 大、`wchan` 指向写/刷盘路径 → 关注 `--log-queries` 写 `/data` 的 I/O 阻塞（dnslog 到 4MB 会触发重启，见 docs/43/44）。
   - `wchan` 指向等锁/管道/读路径 → 结合同期 `netctl reconcile`、`dns_probe_*` 时间线排查。
   - base 正常但某 extra 慢/fail → 单域名上游/缓存问题（多域名 RTT 的直接用途）；base+全部 extra 慢 → 主上游/VPN 路径问题。
   - `dns_probe=fail`/`dns_up=0` 说明 stabilityd 同拍也探针失败；`dns_probe=ok` 而 Recv-Q 已满说明看门狗先于探针发现队列堆积；`fail_open=1`/`dns_failover=1` 提示当时控制面已处于 failover 诊断态（不等于 `force_fb`）。
   - `load1` 很高 / `memavail` 很低 → 资源压力（docs/40/43 的既往数据不支持是常态，但需每次确认）。
   - 若自然 S-hang 成对触发 `force_fb`：第二次起 `noteSHangBurst` 先在 `claim` 之后写 `dns_upstream_fallback`，随后才是 `dns_stopped_watch`（旧 detail）→ `dns_watch_context`（net.json 的 `dns_probe/dns_failover/fail_open` 仍是触发前快照）→ `dns_proxy_start`；
      `dns_watch_context` 的 `dnslog` 是**重启前**日志大小。
5. 仍待验证 / 未覆盖：
   - 尚无任何自然 S-hang 的 `dns_watch_context` 样本；`wchan` 正常值（`ep_poll`? `0`?）与 `/proc/<pid>/io` 在真机 SELinux 下是否可读未知（不可读会全 `-`，可从首条事件确认）。
   - `dns_watch_context` 不参与 `dns-report` 计数，UI 是否展示未知事件未验证（不影响既有统计；若要展示需另改 dns-report/UI，不在本轮范围）。
   - 多域名 RTT 尚未与自然 S-hang 对齐验证“其它域名慢”假设；30s 粒度可能错过瞬时尖峰。

---

## 6. 风险 / 回退

- **触发路径开销**：每次触发多读 ~5 个 `/proc` 文件 + `stat(dns.log)` + 解析 `net.json`；均为本地只读、无 fork、无网络；失败即 `-`，不阻塞 spawn。
  claim 去重、T 立即、force_fb 写入时机、gating 均未改（旧测试 + 新断言验证）。
- **事件量**：每次触发多 1 条 JSONL/日志行（S-hang 本来 1–3s 自愈；量级很小）。若外部脚本按行数/最后一行取事件，需按 `event` 过滤（见 §2.4）。
- **多域名开销**：默认每样本多 3 次 dnsprobe（2→5 次）；`--timeout 1s` 下最坏约 5s/30s；`timeout 3` 兜底；不改 5353/路由。`DNS_RTT_NAMES=` 可一键退回旧行为（仍输出 8 列空 extras）。
- **`report` 兼容**：旧三行仍在；新增 `domain=` 行。若外部脚本 `diff` 整个 report 输出，需接受新增行；数值口径见 §3.3。
- **回退**：还原这 5 个文件并重新部署旧 `ah-netd` / `tools/dns-rtt.sh` 即可；旧 7 列 TSV 行保持有效，新 8 列行旧脚本也可忽略第 8 列。
- **未改**：`module.prop`、`README.md`、`stabilityd.sh`、`dhcpdns.sh`、`netctl.sh`、`dns-report.sh`、`service.sh`、其它测试；无 commit、无设备 SSH。

---

## 7. 本轮改动文件

- `src/ahnetd/dnswatch.go`：`dnsWatchContext`、`captureContext`、`readProcWchanFrom`、`readProcIOFrom`、`readLoadAvgFrom`、
  `readMemAvailableFrom`、`fileSizeBytesString`、`readNetWatchContextFrom`、`dashIfEmpty`；`trigger()` 写 `dns_watch_context` + ctx 日志。
- `src/ahnetd/dnswatch_test.go`：JSONL helper、`TestWatchContextCapture`、`TestWatchContextMissingAndPartial`、既有 T/S-hang/force_fb 测试更新与旧 detail 保留断言。
- `tools/dns-rtt.sh`：`DNS_RTT_NAMES` 多域名、`extras` 第 8 列、`report` 逐域名、`DNS_RTT_NAMES` 规范化/去重/关闭、8 列 header。
- `tests/test_dns_rtt.sh`：fake 按 `server:name` 应答；多域名/覆盖/关闭/混合 TSV/逐域名 report/端到端用例；36→73 断言。
- `docs/46-shang-context-multidomain-rtt.md`：本文件。

---

## 8. lead 集成后记（1.92）

- 真机验证（`dns-freeze` drill，14/0，9.7s）产生 `dns_watch_context`（同 ts、在 `dns_stopped_watch` 后）：
  `pid=16896 state=T wchan=do_signal_stop rchar=5848 wchar=35200 syscr=140 syscw=2422 load1=9.28 load5=9.68 load15=9.95 memavail=5469648 dnslog=31097 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797675571`
  → 真机 `/proc/<pid>/wchan`、`/proc/<pid>/io` 可读；日志 `⚠ dnsstop-watch: ctx ...` 同串。
- 多域名：`dns-rtt` 重启 pid 11794 后新行第 8 列 `www.msftconnecttest.com=20/0;www.google.com=21/0;www.youtube.com=21/0`（冷启动首样 google=344ms）；report 逐域名输出正常。
- 集成测试：`test_dns_rtt` 73/0；Go 45/0 Linux；全量 32 文件/2507（WSL Ubuntu 同）。
- **已有自然样本（19:02:21 / 19:05:56）**：见 docs/49 §4.1——`state=S wchan=wait_woken`、`dns_probe=ok`；多域名 RTT 在 S-hang 前出现 `www.msftconnecttest.com=718ms`（19:02:12）与 `www.youtube.com=241ms`（19:05:46）尖峰，而 one.one.one.one 仅 20/9ms；force_fb→223.5.5.5 后三域名 49–59ms。
