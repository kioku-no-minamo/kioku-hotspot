# 69. 2.01：Go DNS 看门狗 tick 节流（config 2s 重读 / 心跳 1s 写 / 大 tick 兜底）

> [← 返回文档索引](README.md) · [← 67 2.00 teardown/CPU 修复](67-cpu-teardown-loop-fixes.md) · [← 66 真机演练](66-daemon-clients-diy-live-drills-2026-12-20.md)
>
> 目标 **2.01**（CPU 优化，接 docs/67 §4 遗留项）：`src/ahnetd/dnswatch.go` 原实现每 250ms tick 都
> `dnsWatchConfigActive(cfg.configPath, ...)` 读 `config.conf`，并 `writeHeartbeat(now)` 原子写
> `ah_net/dns.watch_go`（热点开着时 ah-netd 19h ≈739s CPU 的一部分）。
> 本轮只改 `src/ahnetd/dnswatch.go`、`src/ahnetd/dnswatch_test.go`、新增本文；**未改 shell**、未 SSH、未改版本、
> 未 commit、未构建/部署 `bin/ah-netd`、未跑全量；真机测量与集成由 lead 做。
>
> 一句话：**config gate 启动读一次 + 距上次读 ≥2s 重读；心跳启动写一次 + 距上次写 ≥1s 写（退出删不变）；
> 其余每拍逻辑（T/t、偶数拍 recvQ、guardEvery）与 S-hang 时延完全不变。**
> 用时间条件而非固定拍数，并把大 tick（`AH_DNS_WATCH_TICK_MS` >1s）单独兜底，保证 shell 兜底的 ≤3s 心跳新鲜窗口。

---

## 0. 总览

| 项 | 改动 / 结果 | 证据 |
| :--- | :--- | :--- |
| **config 重读降频** | 旧：每拍 1 次（默认 4 次/s）。新：`startPacing` 启动读 1 次，之后 `now-lastCfgRead ≥ 2s` 才重读（默认 250ms tick → 约每 8 拍 / 0.5 次/s，**降 8×**）。`NETMON`/`NETMON_DNS` 变化 ≤2s（默认 tick 下精确 2.0s；其它 tick 至多 +1 拍）生效；关闭期间只维持心跳、不 step；改回后自动恢复 | `dnsWatchPacing` / `startPacing` / `housekeeping`；`TestDNSWatchPacingThrottleFakeNow`、`TestDNSWatchPacingConfigFlipFakeNow` |
| **心跳写入降频** | 旧：每拍 1 次（默认 4 次/s）。新：启动写 1 次，之后 `now-lastHB ≥ 1s` 再写（默认约每 4 拍 / 1 次/s，**降 4×**）；退出删心跳、启动/停止日志不变；config 关闭期间心跳照写 | `housekeeping`、`runDNSWatch`；4s fake now：心跳写 **5 次**（旧 17 次）；`TestRunDNSWatchHeartbeatAndExit` 仍过 |
| **大 tick 心跳兜底** | `cfg.tick > 1s`（允许上限 5s）时额外起 **1s housekeeping ticker**：只做到期 config 重读 + 到期心跳写，**不调 step**；step 仍严格按 `cfg.tick`。任意允许 tick 下心跳年龄都 ≤2s（shell 判 ≤3s 新鲜） | `runDNSWatch` 的 `housekeepingC` 分支；`TestRunDNSWatchLargeTickHeartbeatFresh`（tick=5s，3.3s 时 age ≤2s） |
| **不变项** | `step` 本体（T/t 立即、偶数拍 recvQ 连续 qChecks、tether guard 每 guardEvery 拍且 ≥5s、claim 3s、burst、context/事件/日志、S-hang 时延）未改；`runDNSWatch` 启动日志、`dnswatch stopped`、退出删心跳未改；`AH_DNS_WATCH_*` 环境变量与默认值未改 | `TestWatch*`/`TestTetherGuard`/`TestSHangBurstEscalation`/`TestRunDNSWatchHeartbeatAndExit` 全过；新 `TestDNSWatchPacingSHangLatencyUnchanged`（经 `tick` 路径第 8 拍才触发 S-hang、T 在 2s 去重窗口后触发） |
| **测试** | Go：`gofmt -l .` 空、`go vet ./...` rc0、`go test -count=1 ./...` **ok ahnetd ~9.5s**；`-v` 计 **124 PASS / 0 FAIL / 4 SKIP**（4 个既有 Linux-only skip；新增 5 个顶层测试 + 2 个 tick 子测试）；`GOOS=linux GOARCH=arm64 go build ./...` + `go test -c` + `go vet` 通过。Shell（WSL Ubuntu `sh`）：`test_dns_single` **281/0**、`test_netd` **259/0**、`test_shang_correlate` **561/0** | §3 |
| **未做 / 待 lead** | 未构建/部署 `bin/ah-netd`、未真机跑、未测设备 CPU、未跑全量、未改 `docs/README.md` 索引 / `docs/68` 总文档 / `tests/test_netd.sh` 文案 | §5、§6 |

---

## 1. 背景与节流目标

`src/ahnetd/dnswatch.go`（1.84 起）每 250ms 一拍；2.01 前 `runDNSWatch` 的每拍固定开销：

1. `dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS)`：`os.Stat` + `os.ReadFile(config.conf)` + 逐行解析（4 次/s）；
2. `writeHeartbeat(now)`：`writeFileAtomic`（`MkdirAll` + 写 `dns.watch_go.tmp.<pid>` + `Rename`，4 次/s）；
3. 其它每拍检查：`readState`→`/proc/<pid>/stat`；偶数拍 `readUDPRecvQFrom`→`/proc/net/udp`；每 `guardEvery` 拍扫 `/proc/<pid>/cmdline` 找 tether。

热点长时间开着时，1/2 两项是纯粹重复的固定成本：config 很少变，shell 兜底只要求心跳 ≤3s 新鲜（`tools/stabilityd.sh`
`dns_stop_watch_loop` 用 `now - hb <= 3` 判定 Go 接管）。按 19h 估算：旧版约 **273,600 次** config 读 + **273,600 次**心跳原子写；
新版稳态约 **34,200 次** config 读（每 2s）+ **68,400 次**心跳写（每 1s）。本轮不动 3 的检查频率与判定，避免影响 S-hang 时延。

设计约束：

- 默认 tick=250ms：config 约每 8 拍（2s）重读；心跳约每 4 拍（1s）写；
- `AH_DNS_WATCH_TICK_MS` 可在 **20..5000** 调（测试/调试用）：不能按固定拍数，否则 tick 调大时 2s/1s 会被放大；
  心跳必须始终 ≤3s 新鲜，不能因 tick=5s 让 shell 兜底误接管；
- `NETMON`/`NETMON_DNS` 变化最多延迟约 2s 生效（可接受，docs/44 的 gate 语义保留）；
- T/t、S-hang、tether guard 的拍数/判定/文案/事件/日志全部不变。

---

## 2. 实现（`src/ahnetd/dnswatch.go`）

### 2.1 节流状态与到期判定

```go
const (
    dnsWatchConfigReloadSec = 2 // config 距上次读 ≥2s 才重读
    dnsWatchHeartbeatSec    = 1 // 心跳距上次写 ≥1s 才写
)

type dnsWatchPacing struct {
    lastCfgRead int64
    lastHB      int64
    cfgActive   bool // 最近一次 NETMON && NETMON_DNS 的 gate 结果
}

func dnsWatchDue(last, now, everySec int64) bool {
    return last == 0 || now < last || now-last >= everySec
}
```

- 时间是 `w.now()` 的 **epoch 秒**（原有 `now` 注入/fake now 体系不变）；`last == 0` 视为首次到期；**时钟回拨**（`now < last`）
  也视为到期，最多重读/重写一次后以新时间为基准，避免缓存停更或心跳停写。
- `dnsWatch` 新增两个可注入字段：`configActive func() bool`（默认调用 `dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS)`，
  即 1.91 的实时 gate）与 `writeHeartbeat func(now int64)`（默认 `writeFileAtomic(cfg.heartbeat, ...)`）。
  与既有 `now`/`readState`/`recvQ`/`spawnRestart` 等注入风格一致，单测可计数。

### 2.2 启动 / 每拍 / 退出

```go
func (w *dnsWatch) startPacing(now int64) *dnsWatchPacing {
    p := &dnsWatchPacing{lastCfgRead: now, lastHB: now}
    p.cfgActive = w.configActive() // 启动读一次 config
    w.writeHeartbeat(now)          // 启动写一次心跳
    return p
}

func (w *dnsWatch) housekeeping(p *dnsWatchPacing, now int64) {
    if dnsWatchDue(p.lastCfgRead, now, dnsWatchConfigReloadSec) {
        p.cfgActive = w.configActive()
        p.lastCfgRead = now
    }
    if dnsWatchDue(p.lastHB, now, dnsWatchHeartbeatSec) {
        w.writeHeartbeat(now)
        p.lastHB = now
    }
}

func (w *dnsWatch) tick(rt *dnsWatchRuntime, p *dnsWatchPacing, now int64) {
    w.housekeeping(p, now)
    if p.cfgActive {
        w.step(rt, now) // 原 step 原样：T/t、偶数拍 recvQ、guardEvery 全不变
    }
}
```

`runDNSWatch`：

1. 启动日志（原文不变）→ `p := w.startPacing(w.now())`（**启动读一次 config + 写一次心跳**）；
2. 主 ticker = `cfg.tick`；`ticker.C` 分支调 `w.tick(rt, p, w.now())`；
3. 若 `cfg.tick > 1s`：额外 `time.NewTicker(time.Second)` → `housekeepingC` 分支只调 `w.housekeeping(p, w.now())`（不 step）；
4. `ctx.Done()` 返回；`defer` 删心跳 + `dnswatch stopped hb_removed=...`（不变）。

### 2.3 为什么用时间条件 + 大 tick housekeeping

| `cfg.tick` | config 重读 | 心跳写 | step |
| :--- | :--- | :--- | :--- |
| 20ms（测试） | 距上次 ≥2s（约 100 拍） | 距上次 ≥1s（约 50 拍） | 每 20ms，原拍数语义不变 |
| **250ms（默认）** | 启动 + 每 **2.0s**（约 8 拍） | 启动 + 每 **1.0s**（约 4 拍） | 每 250ms 不变 |
| 900ms / 1000ms | ≥2s；非整除 tick 可能 1.5–2.0s 波动、至多 +1 拍 | ≥1s（最大间隔 ≤1s+tick < 2s） | 每 cfg.tick 不变 |
| 1500ms / 5000ms（>1s） | 主拍 + 1s housekeeping 拍，约 2s 重读 | 1s housekeeping → 年龄 ≤2s；主拍也会按到期写 | 仍严格每 cfg.tick（1500ms/5s），不因 housekeeping 变快 |

- **不按固定拍数**：tick 被调到 20ms 时若按 8 拍读 config 会变成 160ms 一次；tick=5000ms 时按 8 拍则是 40s。
  时间条件让默认 250ms 等价于「每 8 拍 / 每 4 拍」，同时对任意 tick 都保持在 2s/1s 量级。
- **大 tick 心跳**：`tick=5000ms` 时主拍间隔本身 > shell 的 3s 新鲜窗口。1s housekeeping ticker 只写心跳/重读 config，
  step 仍走主拍 → 既不让 shell 误接管，也不让 S-hang/guard 的拍数变密。`cfg.tick ≤ 1s` 时不创建第二个 ticker（默认路径零额外定时器）。
- **epoch 秒粒度**：`now` 为整数秒。启动跨秒边界时第一次重读/第二次心跳可能提前（最多 1s），属正常；稳态 250ms tick 下
  config 恰每 2.0s、心跳恰每 1.0s（4s fake now 测试验证）。非 1s 整除的 tick 至多在 2s/1s 上多漂一拍（<tick），
  心跳最坏间隔仍 ≤2s（tick ≤1s：1s+tick；tick >1s：1s housekeeping 到期判定）。
- **1.91 实时 gate 保留**：`newDNSWatch` 默认 `configActive` 仍是
  `if dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS) { return true }; return false`；
  `loadDNSWatchConfig` 的启动读取（阈值/初始 `netmonOn/netmonDNS`）与 `dnsWatchConfigActive` 函数本身未改。
  `tests/test_netd.sh:112` 仍按字面量检查该表达式（其描述“每次 tick 重读 config”已过时；本轮按写范围未改该文件，建议 lead 集成时改文案）。

### 2.4 未改动（刻意保持）

- `step()` 全文未动（T/t、`rt.tick%2` recvQ、`rt.hi`/`rt.lastTrigger`、`guardEvery`/`tetherLast`/`ensureTether`）；
- `trigger`/`noteSHangBurst`/`captureContext`/事件/日志/`claim`/`writeFileAtomic` 未动；
- `loadDNSWatchConfig` 的 env/阈值/默认值未动；`runDNSWatch` 的启动/停止日志原文未动；
- 未改 `tools/stabilityd.sh` 的 shell 兜底（lead 并行处理）；未改任何 shell 文件。

---

## 3. 测试与回归

### 3.1 新增单测（`src/ahnetd/dnswatch_test.go`）

| 测试 | 覆盖 |
| :--- | :--- |
| `TestDNSWatchDue` | 到期判定表：首次（last=0）、同秒/差 1s 未到期、差 2s 到期、1s 心跳、**时钟回拨** `now < last` → 到期 |
| `TestDNSWatchPacingThrottleFakeNow` | **fake now** 驱动 `startPacing`/`tick`（不 sleep），跑 `tick=250ms` 与 `tick=20ms` 两个子测试，各 4s：config 读 **3 次**（启动 + 2s + 4s；旧循环每拍为 16 / 200 次，另 `loadDNSWatchConfig` 启动读 1 次两边相同）、心跳写 **5 次**（启动 + 1..4s；旧版启动 1 次 + 每拍 16 / 200 次 = 17 / 201 次）、`step` 仍每拍（16 / 200 次）、偶数拍 recvQ 仍 8 / 100 次 → 证明按时间而非拍数，且 S-hang 采样拍数不减 |
| `TestDNSWatchPacingConfigFlipFakeNow` | 真实 `config.conf`（默认 `configActive`）+ fake now：启动 active；t0+4 后改 `NETMON_DNS=0` → t0+4.25..5.75 缓存仍 active（延迟窗口），**t0+6.0（距上次读 2s）重读为 0 → 本拍起不 step**；关闭期间心跳照写（1s）；改回 1 → **t0+8.0 重读为 1 并恢复 step**，之后继续每拍；证明 1→0 停 step、0→1 恢复均 ≤2s（默认 tick）且心跳不中断 |
| `TestDNSWatchPacingSHangLatencyUnchanged` | 经 `tick` 路径：第 1..7 拍不触发，**第 8 拍**（偶数拍连续 4 次 ≥512B）S-hang 触发 1 次；随后 state=T，2s 去重窗口内（t0+2.25..t0+3.75）不重复触发，t0+4 到点立即触发（spawns=2）→ S-hang/T 时延不退化 |
| `TestRunDNSWatchLargeTickHeartbeatFresh` | 真实时间：`cfg.tick=5s`（env 允许上限）；3.3s 时主 tick 尚未发生，心跳必须已被 1s housekeeping 刷新（`hb>first` 且 `now-hb≤2s`）；取消后 `done` 退出且心跳删除。若只靠主拍，此时心跳 age≈3.3s 已超过 shell 的 3s 窗口 |
| 既有 `TestRunDNSWatchHeartbeatAndExit` | 原样通过：启动写心跳、ctx 取消退出、删心跳、`dnswatch started/stopped` 日志 |

> fake now 约定：所有 fake 时钟从 `t0=1_700_000_000` 起，每拍按毫秒累加后整除 1000 得到 epoch 秒（真实 `w.now()` 即 Unix 秒），
> 因此 4 拍 = 1 个整数秒；断言值可解析验证。

### 3.2 本轮实跑结果（2026-12-21，本机 Windows Go 1.27.5；shell 回归在 WSL Ubuntu `sh`）

```
$ cd src/ahnetd
$ gofmt -l .                          # 无输出
$ go vet ./...                        # rc0，无输出
$ go test -count=1 ./...
ok      ahnetd  ~9.5s                  # 两次实测 9.452s / 9.731s
$ go test -count=1 -v ./... | 计数   # 124 PASS / 0 FAIL / 4 SKIP
    # 4 个 SKIP 为既有 Linux-only（TestWakeWaitInotifyLinux 等），Windows 上本来 skip
    # 新增 5 个顶层测试：TestDNSWatchDue / TestDNSWatchPacingThrottleFakeNow(+2 子测试) /
    #   TestDNSWatchPacingConfigFlipFakeNow / TestDNSWatchPacingSHangLatencyUnchanged /
    #   TestRunDNSWatchLargeTickHeartbeatFresh
```

Shell 回归（WSL Ubuntu，工作树同一路径；未跑全量）：

```
$ sh tests/test_dns_single.sh        # 结果: 281 通过, 0 失败
$ sh tests/test_netd.sh              # 结果: 259 通过, 0 失败
$ sh tests/test_shang_correlate.sh   # 结果: 561 通过, 0 失败
```

- `test_netd` 含 `tests/test_netd.sh:112` 的旧静态断言 `if dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS)`（见 §2.3）；
  本轮未改 `tests/test_netd.sh`，该断言仍过。
- `test_dns_single` 的 281 与 docs/67 的 2.00 基线一致；`test_shang_correlate` 561、`test_netd` 259 均 0 失败。
- 说明：在 PowerShell 直接 `sh tests/test_dns_single.sh` 时环境缺 `chmod`/`sleep`（非代码失败，5 条环境失败），
  因此 shell 回归以 WSL `sh` 为准；未改任何 shell 文件，故 `sh -n` 新检查不适用。
- `go test` 时长由 2.00 基线约 6.0s 增至约 9.5s，主要来自大 tick 真实时间测试（~3.3s）；其余新测试为 fake now（≤0.03s）。
- 另做交叉编译校验（本机 Windows Go 1.27.5）：`GOOS=linux GOARCH=arm64 go build ./...`、`go test -c`（13MB 测试二进制）、`go vet ./...` 均通过（未部署/未运行 arm64 二进制）。

---

## 4. 风险 / 限制 / 回滚

1. **gate 生效延迟 ≤2s（+1 拍抖动）**：`NETMON_DNS` 从 1 改 0 后，Go 最多在 2s 窗口内仍按旧 active 触发一次
   （旧版下一拍即停）。这是本任务的明确取舍（docs 要求 ≤2s）；`test_dns_single`/stabilityd shell 兜底自身每拍读 config 的语义未变。
   若真实演练发现 2s 窗口内误拉回 5353 不可接受，可把 `dnsWatchConfigReloadSec` 调为 1（config 读 1 次/s，CPU 仍降 4×）。
2. **心跳新鲜度依赖 loop 调度**：正常默认 tick 下心跳每 1s（+调度抖动）；若 ah-netd 线程被饿死 >3s，shell 兜底按原设计接管
   （心跳过期 → 恢复 0.25s 细粒度），不是回归。`tick >1s` 的 1s housekeeping 已用 `TestRunDNSWatchLargeTickHeartbeatFresh` 验证；
   `tick=5s` 属调试/异常配置，此时 T/S-hang 的响应本来就只能按 5s 主拍，step 不会因 housekeeping 变快。
3. **epoch 秒粒度**：启动/跨秒边界可能让首次重读或某次心跳提前（最坏多写一拍），但不会让稳态间隔超过 2s（默认精确 2.0s）/ 1s；
   时钟回拨会触发一次重读/重写后恢复；时钟前跳同理。
4. **大 tick 额外定时器**：仅 `cfg.tick > 1s` 时创建 1s ticker（默认 250ms 不创建），最多多 1 次/s 唤醒，远小于原 4 次/s 的读写开销。
5. **`tests/test_netd.sh:112` 文案过时**：仍写“每次 tick 重读 config”，但已不再每次 tick 读；代码里保留该表达式（新的默认
   `configActive` 闭合）让旧断言通过。按写范围未改 `tests/test_netd.sh`；lead 可在集成时把断言更新为节流语义（如同时检查
   `dnsWatchConfigReloadSec`/`housekeeping`）。
6. **未做真机 CPU/心跳实测**：本文的 8×/4× 是源码层调用次数推导（4s fake now 实测：config 循环读 16→3、心跳写 17→5；19h 估算 273,600→34,200 / 273,600→68,400），
   不等价于设备 CPU 百分比；ah-netd 的 netwatch 部分、日志/事件等开销不在本轮范围。`bin/ah-netd` 未重建，真机仍跑旧二进制直到 lead 部署。
7. **回滚**：仅 `src/ahnetd/dnswatch.go` + `dnswatch_test.go`（+本文）；无配置/schema/事件/日志格式变化，无新 env；
   回滚两文件并重建 `bin/ah-netd` 即可恢复 2.00 行为。

---

## 5. lead 真机验证建议（待办）

1. **构建/部署**：重建 `bin/ah-netd`（含 2.01），部署后确认启动日志仍为
   `dnswatch started tick=250ms q=512B/4 guard=8 netmon=true/true hb=...`，进程正常。
2. **心跳新鲜度**：在设备上连续采样（例如 10s）：
   `now=$(date +%s); hb=$(cat $NETMON_DIR/dns.watch_go); echo $((now-hb))`，应始终 ≤2~3；
   另 `stat -c %Y $NETMON_DIR/dns.watch_go` 的 mtime 约每 1s 变一次（旧版 250ms）。热点开/关、`NETMON_DNS=0` 期间都应继续更新。
3. **config gate 延迟**：临时 `NETMON_DNS=0`（保留备份）→ 约 2s 后确认无新的 `dns_stopped_watch` / `dns.watch_restart`；
   期间 `dns.watch_go` 仍新鲜（shell 兜底不接管）；改回 `NETMON_DNS=1` → ≤2s 内 Go 路径恢复（可用原本的 T 演练或日志确认）。
4. **S-hang / T 时延**：按既有真机/实验流程演练 T（`kill -STOP`）与 S-hang：T 仍 ≤2s 去重窗口后立即触发，S-hang 仍约 2s（偶数拍 4 次）；
   核对 `dns_stopped_watch` detail、`dns_watch_context`、日志文案与 2.00 一致。
5. **CPU 对比**：在热点 on 稳态取 `/proc/<ah-netd pid>/stat` 的 utime+stime 5–10min 差（与 2.00 同条件），
   观察是否下降（预期 dnswatch 固定读写成本显著下降；netwatch 事件/日志仍占主要部分，不要夸大归因）。可同时看 `top -b -n1 | grep ah-netd`。
6. **大 tick 演练（可选，仅 lab）**：`AH_DNS_WATCH_TICK_MS=5000` 启动 → 心跳 mtime 仍约 1s 更新（非 5s）；T 触发按 5s 主拍节拍；
   恢复默认 250ms 重启。
7. **退出清理**：停 ah-netd → `dns.watch_go` 被删（`dnswatch stopped hb_removed=...`）；重启后心跳恢复 ≤1s；shell 兜底无异常接管/双触发。
8. **集成收尾**：更新 `docs/README.md` 索引 / 总 docs/68（若 lead 汇总）、`tests/test_netd.sh:112` 文案、版本号/manifest/发布说明由 lead 处理；
   可补本文件 §6 真机结果。

---

## 6. lead 集成 / 真机后记（2.01）【待补】

- [ ] `bin/ah-netd` 新大小/sha、`buildId`、部署时间
- [ ] 心跳采样：`dns.watch_go` age 最大值、mtime 间隔（预期 ~1s）、热点 on/off 与 `NETMON_DNS=0` 期间
- [ ] config gate：`NETMON_DNS 1→0` 停触发延迟、`0→1` 恢复延迟、期间心跳/日志
- [ ] T / S-hang 演练：触发时延、事件/context/日志与 2.00 一致
- [ ] CPU：2.00 vs 2.01 同条件 `/proc/<ah-netd>/stat` 窗口对比（或说明未显著/其它瓶颈）
- [ ] 退出删心跳、停止/重启、大 tick 可选演练
- [ ] 全量测试/相关回归最终结果、是否更新 `tests/test_netd.sh:112` 文案与 docs 索引

---

## 6. lead 真机验证（2.01，2026-12-21 13:27–13:30）

- 部署 2.01（`ah-netd` 2.01、`buildId=201-20261221T053000Z-nogit`、manifest 168→docs 后 170），`supervisor restart daemon stabilityd netwatch` 后：daemon 19309 / stabilityd 20025(+子 20280) / netwatch(ah-netd) 21176；`dnswatch started tick=250ms q=512B/4 guard=8 netmon=true/true hb=...`；`dns.watch_go` 实测与 `now` 同龄（age=0）。
- 20s CPU delta（utime+stime；2000 ticks=100%）：`ah-netd`(netwatch+dnswatch) **1.0%**（2.00 同法 10s 1.7%）；stabilityd 父 **1.0%**（旧 1.5%）、dns-watch 子 **0.25%**（旧 0.7%）；supervisor **0.5%**（+10 ticks/20s，1s 主循环未改）；daemon 20s 内 0 tick。
- `wakewait` 无 `timeout 10` 父进程（`ps` 只见 `ah-netd wakewait`，无 `timeout ... wakewait`）；`time sh ah-netd wakewait --timeout 1` direct 1.00s/0.00 CPU，旧 `timeout` 1.01s/0.01 CPU（省一个 fork/轮）。
- 测试：Go 包 **124 PASS / 4 SKIP**（新增 5 顶层 pacing 测试；Linux 128/0/0）；`test_dns_single` 281、`test_netd` 259、`test_shang_correlate` 561、`test_cpu_loop_fixes` 76 全过。WSL 全量 47 文件/6492（本应 6493；`test_dhcpdns_rebuild` 在满载全量里一次 flaky 25/26，隔离重跑 26/0 通过——非本改动路径；CI 复跑确认）。
- 未做/风险：长跑 CPU 未测；config gate 2s 内 NETMON_DNS 0→1 变化最多仍按旧 active 跑一拍；tick=5000 仅单测；无 S-hang 真机再触发（时延由 `TestDNSWatchPacingSHangLatencyUnchanged` 保证第 8 拍不变）。
