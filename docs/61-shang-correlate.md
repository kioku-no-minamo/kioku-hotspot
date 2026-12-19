# 61. S-hang 关联报告：events + context/tail + dns-rtt + dns-rtt-direct 一键对齐（1.96）

> [← 返回文档索引](README.md) · [← 56 S-hang 与多域名 RTT 相关性](56-shang-correlation-2026-12-19.md) · [← 57 dns_probe_fail_context + dnslog_tail](57-shang-probe-evidence.md) · [← 58 直连主上游 RTT](58-rtt-direct-upstream.md)
>
> 1.96 新增**只读**关联工具 `tools/shang-correlate.sh`：把 `events-YYYY-MM-DD.jsonl` 里的
> `dns_stopped_watch` 与紧随的 `dns_watch_context`（含 1.95 `dnslog_tail`）、前 45s 最近
> `dns-rtt.tsv` 样本、前 45s 最近 `dns-rtt-direct.tsv`（9 列）样本、随后 10s 的
> force_fb（`dns_upstream_fallback`）/`dns_proxy_start` 一次对齐，并输出自然 S-hang 汇总。
> **只读**：不改/不删/不创建任何文件；不 SSH、不触发重启/force_fb、不改版本、不 commit。
> 本轮只做离线验证（真机运行建议见 §8）；未修改既有 `dns-rtt.sh` / `dns-rtt-direct.sh` /
> `dns-report.sh` / `src/**` / `service.sh` / `module.prop`。
>
> **1.97 更新**：新增可选 `--probe-fails` 分节（`dns_probe_fail` + `dns_probe_fail_context` / Recv-Q=0 候选 /
> probe-fail→restart·fallback·恢复 关联）。不传该选项时输出与 1.96 **逐字节一致**；旧 blocks/summary 与旧 337
> 条断言不变。字段/口径/真机 drill 样例见 **§10**。

---

## 0. 总览

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **A. 新工具** | `tools/shang-correlate.sh`：默认读 `AH_STATE_DIR/events-YYYY-MM-DD.jsonl` + `AH_NET_DIR/dns-rtt.tsv` + `dns-rtt-direct.tsv`；支持 `--date/--events/--rtt/--direct/--since/--until/--last/--test-window/--top`；逐事件输出 time/ts/kind/scope/recvq/pid/context/tail 最后 query 域名/RTT/direct/随后 10s force_fb+proxy_start；汇总自然 S-hang、context、tail Top、RTT/direct 比例、force_fb。全 awk 读取（无 grep 管道、无 gawk `strftime`），缺文件/空文件/坏行/CRLF 容错。 | `tools/shang-correlate.sh`；§2–§4 |
| **B. 测试** | 新 `tests/test_shang_correlate.sh`：**337 通过 / 0 失败**（`sh` 默认 PATH、`sh` 加 Git `usr/bin`、`dash` 均通过）；覆盖自然/测试/T、recvq、context 缺失、tail 提取、45/46s 边界、同秒/未来样本、extras/base/direct ge200（199/200/1000-rc1）、同 ts force_fb、+10/+11s、汇总数字、`--last/--since/--until/--test-window/--top`、缺/空文件、CRLF、只读不改文件、无 grep-q 管道。 | `tests/test_shang_correlate.sh`；§6 |
| **C. 文档** | 本文：用法、字段、口径、对照 docs/56/57/58 真实设备数字的示例、风险、真机运行建议。 | 本文件 |
| **未做** | 未 SSH / 未在真机运行本工具；未部署、未改版本、未 commit；未跑全量 shell；未改 `docs/README.md` 索引（不在写范围，lead 可补一行）。 | §6/§8 |

---

## 1. 背景：把 docs/56/57/58 的手工对拍脚本化

1.94（docs/56 §5）与 1.95（docs/58 §7）里的关联分析都是手工 `grep | sed | while awk`：

- 取每个 `dns_stopped_watch` 的 `ts`，找前 45s 内**最近一条** `dns-rtt.tsv`，看 base/extras 是否 ≥200ms；
- 后来多了 `dns-rtt-direct.tsv`（9 列）和 `dns_watch_context` 末尾的 `dnslog_tail=`（docs/57），
  还要对照 `dns_proxy_start` / `dns_upstream_fallback` 判断随后是否 force_fb；
- 手工命令要处理自然 vs 测试时段、T 事件、缺 context、`--last` 之类，每次复制易错。

本工具把上述对拍固定成一个**只读、幂等、可重复**的报告：

```text
events-YYYY-MM-DD.jsonl ──┬─ dns_stopped_watch（S/T）── dns_watch_context（state/wchan/load1/memavail/dnslog/dnslog_tail）
                          ├─ dns_upstream_fallback / dns_proxy_start（每个事件 [ts, ts+10s]）
                          ├─ dns-rtt.tsv（每个事件 [ts-45s, ts] 最近一条）
                          └─ dns-rtt-direct.tsv（同窗口最近一条；primary + ctrl）
                                   ↓
                         逐事件块 + 汇总（自然 S-hang / tail Top / ge200 比例 / force_fb 数）
```

与既有工具的分工：

| 工具 | 看什么 | 什么时候用 |
| :--- | :--- | :--- |
| `tools/dns-rtt.sh report` | `dns-rtt.tsv` 全体样本的 avg/max/failures/各域名 | 看 30s 采样整体基线（docs/56 §2.1 的 270 样本） |
| `tools/dns-rtt-direct.sh report` | 直连 primary/ctrl 的样本级 avg/max/failures/`ge200` | 看“主上游慢查询率”的整体视图（docs/58 §4） |
| **`tools/shang-correlate.sh`** | **以 `dns_stopped_watch` 为锚点**的事件级对拍（context/tail + 前 45s 最近样本 + 后 10s） | 回答“这次 S-hang 前有没有尖峰、最后 query 是什么域名、是否随后 force_fb” |
| `tools/dns-report.sh` | 当前状态/重启计数/告警 | 看当下 DNS 健康与重启风暴 |

> 本工具默认**只**配对 `dns_stopped_watch` 的 `dns_watch_context`；`dns_probe_fail_context`
> （1.95 首次探针失败上下文，docs/57）不在旧事件块/旧 summary 里。**1.97 起**可显式加 `--probe-fails`
> 追加独立的 probe-fail 分节（见 §10；默认输出不变）。`Recv-Q=0` 候选与 probe-fail→restart/fallback/恢复
> 用该分节看（§10.5 有真机 drill 样例）。

---

## 2. 用法

```sh
sh tools/shang-correlate.sh [--date YYYY-MM-DD | --events FILE]
                            [--rtt FILE] [--direct FILE]
                            [--since TS] [--until TS] [--last N]
                            [--test-window START-END]... [--top N] [--help]
```

### 2.1 选项

| 选项 | 说明 |
| :--- | :--- |
| `--date YYYY-MM-DD` | 读 `${AH_STATE_DIR:-/data/local/tmp/ah_state}/events-YYYY-MM-DD.jsonl`；与 `--events` 互斥。不给 `--date/--events` 时取**今天**（`date +%Y-%m-%d`）。 |
| `--events FILE` | 直接指定 events JSONL（跨午夜/已拉回主机的文件用这个）。 |
| `--rtt FILE` | 覆盖 `dns-rtt.tsv`（默认 `${AH_NET_DIR:-/data/local/tmp/ah_net}/dns-rtt.tsv`）。 |
| `--direct FILE` | 覆盖 `dns-rtt-direct.tsv`（默认 `${AH_NET_DIR:-/data/local/tmp/ah_net}/dns-rtt-direct.tsv`）。 |
| `--since TS` | 只看 `ts >= TS` 的 `dns_stopped_watch`（epoch 秒，含边界）；同时过滤 `force_fb`/`proxy_start` 的窗口汇总。 |
| `--until TS` | 只看 `ts <= TS` 的 `dns_stopped_watch`（epoch 秒，含边界）；同上。 |
| `--last N` | 在 `--since/--until` 过滤后只取最后 N 个 `dns_stopped_watch`（N≥1）。RTT/direct/tail/context/follow 汇总都只针对选中事件；`force_fb`/`proxy_start` 总数**不受** `--last` 影响（见 §4.6）。 |
| `--test-window START-END` | **可重复**；事件 `ts` 落在任一 `[START,END]` 即标 `scope=test`，不计入“自然 S-hang”及其 tail/RTT/direct 比例。epoch 秒，含边界。**默认没有测试窗口**：低阈值压测/演练必须显式传，否则 S 事件会被当自然（T 事件仍按 `kind=T` 排除）。 |
| `--top N` | tail Top 输出前 N 个域名（默认 5；`0`=全部；`tail_top_n` 始终是去重总数）。 |
| `-h, --help` | 打印脚本头部说明（与本文 §2–§4 一致）。 |

```sh
# 今天（默认日期），自动读 AH_STATE_DIR/AH_NET_DIR 默认目录
sh tools/shang-correlate.sh

# 指定某天；2026-12-19 00:13–00:16 是低阈值压测，显式标为 test
#（Asia/Shanghai 下：00:13:00=1797610380，00:16:00=1797610560；窗口按实际 ts 可放宽）
sh tools/shang-correlate.sh --date 2026-12-19 --test-window 1797610380-1797610560

# 只看最近 10 次 dns_stopped_watch（含 T）
sh tools/shang-correlate.sh --date 2026-12-19 --test-window 1797610380-1797610560 --last 10

# 只看某窗口（含边界）；可配 --last
sh tools/shang-correlate.sh --events events-2026-12-19.jsonl \
    --since 1797685000 --until 1797689500 --top 10

# 文件已拉到主机（不依赖设备目录）
sh tools/shang-correlate.sh --events ./events-2026-12-19.jsonl \
    --rtt ./dns-rtt.tsv --direct ./dns-rtt-direct.tsv \
    --test-window 1797610380-1797610560
```

### 2.2 环境变量 / 默认输入

| env | 默认 | 说明 |
| :--- | :--- | :--- |
| `AH_STATE_DIR` | `/data/local/tmp/ah_state` | `events-YYYY-MM-DD.jsonl` 所在目录 |
| `AH_NET_DIR` | `/data/local/tmp/ah_net` | `dns-rtt.tsv`、`dns-rtt-direct.tsv` 所在目录 |

- 路径优先级：`--events/--rtt/--direct` > 默认路径（`AH_*` 环境变量 > 内置设备路径）。
- 脚本只读这些文件；**不会**创建目录、临时文件、pidfile、锁或输出文件。要保存报告请由调用方重定向 stdout。
- 输入文件只要求可读；不要求 root（设备上这些文件通常 644）。
- **时区**：`time=` 用 `date -d "@ts"`（失败再试 `date -r ts`）转**本机本地时间**；
  `ts=` 是 epoch 秒，对拍/过滤/排序全部用 `ts`，不受时区影响。若主机与设备时区不同，
  请看 `ts` 或设 `TZ=Asia/Shanghai`。`date` 两种写法都失败时 `time=-`（不影响其它字段）。

### 2.3 退出码 / 缺文件行为

| 情况 | stdout | stderr | rc |
| :--- | :--- | :--- | :---: |
| 正常（含只缺 rtt、只缺 direct、rtt/direct 为空、events 为空） | 完整报告（缺的字段 `-`/`miss`，比例 `0.0`） | 缺 rtt/direct 时各一行提示；events 为空时无提示 | **0** |
| events 文件缺失/不可读 | 仍打印头部 + 空事件 + 零汇总（`events_status=missing`/`unreadable`） | `events file missing: ...` | **1** |
| events 存在但 0 字节/只有坏行 | 头部 + 零汇总（`events_status=empty`，坏行计 `malformed`） | 无 | **0** |
| 参数错误（未知选项、缺值、非数字 `--since/--until/--last/--top`、`--last 0`、`--test-window` 区间非法、`--date` 格式不对、`--date` 与 `--events` 同给） | 无 | `shang-correlate: ...` | **2** |

> 缺 rtt/direct 时单事件块仍是完整结构（`rtt=miss`、`direct=miss`，所有字段 `-`），
> context/tail/force_fb/proxy_start 照常输出；`natural_s_hang`、`with_context`、`force_fb` 等
> 不依赖 TSV 的计数不受影响。

---

## 3. 输出字段

输出为纯文本 `key=value` 行：头部（`events_file=` …）→ 每个事件一块（空行分隔）→ `# --- summary ---` → 汇总。
没有颜色/ANSI 转义；可直接重定向保存或 `awk` 解析。事件块/汇总里的值不含空格（`detail=` 一行除外）。

### 3.1 头部

| key | 说明 |
| :--- | :--- |
| `events_file=` / `dns_rtt_file=` / `dns_rtt_direct_file=` | 实际读取的路径 |
| `events_status=` | `ok` / `empty` / `missing` / `unreadable` |
| `events_lines= malformed=` | 有效事件行数（`v/ts/event` 可解析，**所有 event 类型**）/ 跳过的坏行数（非空、无有效 `ts` 或 `event`） |
| `dns_rtt_status=` / `dns_rtt_samples=` | `ok`/`empty`/`missing`/`unreadable`；有效 RTT 行数（跳过表头/非 epoch 首列/空行；旧 7 列行有效） |
| `dns_rtt_direct_status=` / `dns_rtt_direct_samples=` | 同上（9 列 direct；短行按缺列容错） |
| `filters=` | `since=- until=- last=all test_windows=... top=5`（原样回显） |
| `lookup=` | `before_s=45 after_s=10` |

### 3.2 事件块

每个 `dns_stopped_watch` 一个块（顺序=events 文件顺序；`event=k/N` 为选中后的序号）：

```text
event=3/9 time=2026-12-19T15:23:20 ts=1797665000 kind=S scope=natural
detail=recvq=2304B/4checks (S-hang?) pid=23991
recvq=2304B/4checks pid=23991
context=present state=S wchan=wait_woken load1=9.42 memavail=5464208 dnslog=352 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797664990
dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_query[A]_config.immersivetranslate.com_from_10.119.89.207
tail_last_query=config.immersivetranslate.com tail_last_reply=www.msftconnecttest.com tail_lines=3
rtt=hit rtt_ts=1797664980 rtt_age_s=20 rtt_primary=198.19.255.254 rtt_base_ms=20 rtt_base_ge200=0 rtt_extras=www.msftconnecttest.com=718/0;www.google.com=22/0;www.youtube.com=21/0 rtt_extras_ge200=www.msftconnecttest.com=718/0 rtt_any_ge200=1
direct=hit direct_ts=1797664970 direct_age_s=30 direct_primary=198.19.255.254 direct_primary_observed=1 direct_base_ms=21 direct_base_rc=0 direct_base_ge200=0 direct_extras=www.msftconnecttest.com=659/0;www.google.com=310/0;www.youtube.com=20/0 direct_extras_ge200=www.msftconnecttest.com=659/0,www.google.com=310/0 direct_any_ge200=1
direct_ctrl=223.5.5.5 direct_ctrl_base_ms=51 direct_ctrl_base_rc=0 direct_ctrl_base_ge200=0 direct_ctrl_extras=www.msftconnecttest.com=58/0;www.google.com=43/0;www.youtube.com=46/0 direct_ctrl_extras_ge200=none direct_ctrl_any_ge200=0 direct_ctrl_observed=1
follow_force_fb=0 follow_force_fb_ts=- follow_force_fb_reason=- follow_force_fb_ttl=-
follow_proxy_start=1 follow_proxy_start_ts=1797665002 follow_proxy_start_pid=24001
```

（以上是测试夹具的示意值，非真机数据。）

| 字段 | 说明 |
| :--- | :--- |
| `event=k/N` | 第 k 个 / 选中总数 N |
| `time=` / `ts=` | 本地时间 ISO（`YYYY-MM-DDTHH:MM:SS`）/ epoch 秒（events 的 `ts`） |
| `kind=` | `S`=detail 含 `recvq=`（S-hang，recvq 文本保留）；`T`=detail 含 `state=T`（或 `state=t`）；`O`=其它 reason（保留扩展；不计自然/测试 S、也不计 T） |
| `scope=` | `test`=落在任一 `--test-window`；否则 `natural`=S；`T`=T；`other`=其它 |
| `detail=` | events 原始 `detail`（原样，便于核对） |
| `recvq=` / `pid=` | 从 detail 的 `recvq=...`、`pid=...` token 提取；T 无 recvq → `recvq=-`；缺失 `-` |
| `context=` | `present`（配到同 `ts` 的 `dns_watch_context`）或 `missing`（旧事件/壳兜底 `dns_watch_trigger` 无 context） |
| `state= wchan= load1= memavail= dnslog=` | context 的 `/proc` 状态、wchan、load1、MemAvailable(kB)、dns.log 字节；缺/读不到 `-`。另带 `dns_probe dns_fails dns_up fail_open dns_failover vpn probe_ts` 便于看 1.95 现场 |
| `dnslog_tail=` | context 的 `dnslog_tail` 原文（单 token；可能很长，最多 160 字节）；缺 `-` |
| `tail_last_query=` | 从 `dnslog_tail` 的 `query[...]` 行提取的**最后一条 query 域名**；没有可解析 query → `-` |
| `tail_last_reply=` | 最后一条 `reply` 的域名（辅助；没有 → `-`） |
| `tail_lines=` | `dnslog_tail` 按 `\|` 分出的非空段数（`-` 时为 0） |
| `rtt=hit/miss` | 前 45s 内是否有 dns-rtt 样本；miss 时全部 `-` |
| `rtt_ts= rtt_age_s=` | 样本 ts / `event.ts - sample.ts`（0..45） |
| `rtt_primary=` | 样本第 2 列（当时 dns.up；force_fb 期间可能是 223.5.5.5） |
| `rtt_base_ms= rtt_base_ge200=` | 第 4 列 primary_ms；数值 ≥200 为 1、否则 0、非数值 `-` |
| `rtt_extras=` | 第 8 列原值（`name=ms/rc;...`）；旧 7 列/空/`-` → `-` |
| `rtt_extras_ge200=` | 任一 extras 数值 ms ≥200 的 `name=ms/rc` 列表（`,` 分隔）；extras 存在但都不满足 → `none`；无 extras → `-` |
| `rtt_any_ge200=` | base 或 extras 任一 ≥200 → 1；都不满足 → 0；两者都不可用 → `-` |
| `direct=hit/miss` | 前 45s 内是否有 direct 样本；miss 时两行全 `-` |
| `direct_ts= direct_age_s= direct_primary=` | 样本 ts / 年龄 / 第 2 列 primary 原值 |
| `direct_primary_observed=` | 1=primary 有可观测结果（base ms/rc 数值，或 extras 有 ms/rc）；0=primary 被跳过（如 `dns.up` 回环/非法，全 `-`）；miss 时 `-` |
| `direct_base_ms= direct_base_rc= direct_base_ge200=` | 第 3/4 列；ge200 判定只看**数值 ms ≥200**（`1000/1` 也算，与 docs/58 report 一致）；`-`/非数值 → `-` |
| `direct_extras= direct_extras_ge200= direct_any_ge200=` | 第 5 列原值 / extras 中 ≥200 的 `name=ms/rc` 列表（`none` 或 `-`）/ primary base 或 extras 任一 ≥200（`-`=无 primary 观测） |
| `direct_ctrl= … direct_ctrl_observed=` | 第 6–9 列（223 对照）：`direct_ctrl_base_ms/rc/ge200`、`direct_ctrl_extras`、`direct_ctrl_extras_ge200`、`direct_ctrl_any_ge200`、`direct_ctrl_observed`。ctrl 关闭/同 IP 时 ctrl 列 `-`，`observed=0` |
| `follow_force_fb=` | 1=随后 10s `[ts, ts+10]`（含边界）内有 `dns_upstream_fallback` 事件；0=没有 |
| `follow_force_fb_ts/reason/ttl=` | 匹配到的 fallback 的 ts、detail 的 `reason=`（`shang_burst` 或 `-`）、`ttl=`；无则 `-` |
| `follow_proxy_start=` | 1=随后 10s 内有 `dns_proxy_start`；`follow_proxy_start_ts/pid=` 为匹配事件 ts 与 `pid=`；无则 `-` |

### 3.3 汇总（`# --- summary ---`）

| key | 口径 |
| :--- | :--- |
| `stopped_watch_total=` | events 文件中全部 `dns_stopped_watch` 行数（不受 `--since/--until/--last` 影响） |
| `selected=` | 过滤（`--since/--until` + `--last`）后进入报告的事件数；`= natural_s_hang + test_s_hang + t_events + other_events` |
| `natural_s_hang=` | `kind=S` 且 `scope=natural` 的选中事件数（**自然 S-hang 数**） |
| `test_s_hang=` | `kind=S` 且 `scope=test` |
| `t_events=` | 选中 `kind=T`（不论是否落在 test-window；不计入 natural/test_s_hang） |
| `other_events=` | 选中非 S/T（`kind=O`） |
| `with_context=` / `without_context=` | 选中事件中配到 / 未配到 `dns_watch_context` 的数量（`= selected - with_context`） |
| `natural_with_context=` | 自然 S-hang 中配到 context 的数量（**带 context 数**） |
| `tail_query_natural=` | 自然 S-hang 中 `dnslog_tail` 可解析出最后 query 域名的事件数（Top 百分比分母） |
| `tail_top_n=` | 最后 query 域名去重数（不受 `--top` 截断影响） |
| `tail_top=k domain=… count=… pct=…` | 按 count 降序、同 count 按域名升序；`pct = count / tail_query_natural × 100`（1 位小数）。没有任何域名时输出 `tail_top=none`。只统计自然 S-hang |
| `rtt_matched=` | 自然 S-hang 中前 45s 有 dns-rtt 样本的事件数（`rtt_base_ge200_pct` 的分母） |
| `rtt_base_numeric=` | 其中 base ms 有数值的事件数（透明计数；base `-` 仍留在 `rtt_matched` 分母里，按未命中计） |
| `rtt_base_ge200_events=` / `rtt_base_ge200_pct=` | base 数值 ≥200 事件数 / `×100 / rtt_matched` |
| `rtt_extras_matched=` | 自然 S-hang 中，前样带 extras（`rtt_extras` 非空非 `-`）的事件数（extras 百分比分母，对应 docs/56 的“带 extras 且前 45s 有样本”） |
| `rtt_extras_ge200_events=` / `rtt_extras_ge200_pct=` | extras 任一数值 ≥200 的事件数 / `×100 / rtt_extras_matched` |
| `direct_matched=` | 自然 S-hang 中前 45s 有 direct 样本的事件数（可对拍；`direct_ge200_pct` 分母） |
| `direct_primary_missing=` | `direct_matched` 中 primary 被跳过（base 与 extras 均无观测）的事件数（按“未命中”留在分母；要排除请自行用 `direct_matched - direct_primary_missing`） |
| `direct_ge200_events=` / `direct_ge200_pct=` | primary base 或 extras 任一数值 ≥200 的事件数 / `×100 / direct_matched` |
| `direct_ctrl_matched=` | 自然 S-hang 中前样 ctrl 有观测（base ms/rc 或 extras 有 ms/rc）的事件数 |
| `direct_ctrl_ge200_events=` / `direct_ctrl_ge200_pct=` | ctrl base 或 extras 任一 ≥200 的事件数 / `×100 / direct_ctrl_matched`（分母 0 → 0.0） |
| `force_fb=` | events 文件中 `ts ∈ [since, until]` 的 `dns_upstream_fallback` 事件数（**不受 `--last` 影响**） |
| `force_fb_shang_burst=` / `force_fb_other=` | 其中 detail 含 `reason=shang_burst` 的 / 其余（如 probe 驱动的 `ttl=120`）；二者相加=force_fb |
| `follow_force_fb_events=` / `natural_follow_force_fb=` | 选中事件（/其中自然 S-hang）随后 10s 有 force_fb 的事件数 |
| `proxy_start_total=` | events 文件中 `ts ∈ [since, until]` 的 `dns_proxy_start` 事件数（不受 `--last` 影响） |
| `follow_proxy_start_events=` / `natural_follow_proxy_start=` | 选中事件（/其中自然 S-hang）随后 10s 有 `dns_proxy_start` 的事件数 |

比例在分母为 0 时统一输出 `0.0`（同时看对应的 `*_matched` 判断是否有样本；不要只看 0.0 就认为“测过且为 0”）。

---

## 4. 口径（精确定义）

### 4.1 事件识别：`kind` / `scope` / `--test-window`

- 遍历 events 文件所有可解析行（`v/ts/event/detail`；坏行跳过并计 `malformed`；CRLF 自动去掉 `\r`）。
- `kind`：
  - `S`：`detail` 里有 `recvq=...` token（含 `(S-hang?)` 文案）→ `recvq=` 取该 token；`pid=` 取 `pid=` token；
  - 否则 `detail` 里 `state=T`（或 `state=t`）→ `T`（`recvq=-`、`pid=` 取 detail 的 `pid=`）；
  - 否则 `O`。
- `scope`（先判 test-window）：
  - 若 `ts` 落在任一 `--test-window START-END`（`START ≤ ts ≤ END`，含边界）→ `scope=test`；
  - 否则 `S → natural`、`T → T`、`O → other`。
- **自然 S-hang** = `kind=S && scope=natural`。T 事件无论是否在测试窗口都不算自然；`t_events` 计全部选中 T。
- `--test-window` 可以重复；任一个命中即 `test`。**默认无窗口**：1.96 之前的低阈值压测（docs/56：00:13–00:15，8 条）
  在真机数据里与自然 recvq 事件长得一样，必须显式传入窗口才会被排除（示例见 §5.1）。
- 若把 `--test-window` 传成空区间（`START > END`）→ 参数错误 rc=2。

### 4.2 context 与 `dnslog_tail`

- **配对**：对每个 `dns_stopped_watch`（事件索引 i），在 events 文件里向后找第一条**同 `ts`**、尚未被占用
  的 `dns_watch_context`；找到即 `context=present`。找不到 → `context=missing`（旧版本事件、壳
  `dns_watch_trigger` 兜底不会写 context，docs/46/57）。
  - `dns_probe_fail_context` 是另一种事件（首败上下文，docs/57），**不**与本工具的 stopped_watch 配对；
    也不会被算进 `with_context`。
  - 正常顺序（Go 触发）：`… → dns_stopped_watch → dns_watch_context → dns_proxy_start`，同 `ts`；
    S-hang 第 2 次触发时 `dns_upstream_fallback` 会先在**同一 ts** 写出，再 `dns_stopped_watch → context`。
- 取 context 的 `state/wchan/load1/memavail/dnslog`，附带 `dns_probe/dns_fails/dns_up/fail_open/
  dns_failover/vpn/probe_ts` 与 `dnslog_tail`。缺失字段按 context 原样 `-`；context 缺失时整行 `-`。
- **tail 域名提取**：把 `dnslog_tail` 按 `|` 分非空段（`tail_lines` 计段数），逐段扫描：
  - `query[...]`：取 `query[` 后 `]` 之后的域名，去掉前导 `_`/空格，截到 `_from_`/` from `（或段尾）。
    **最后一条** query 的域名即 `tail_last_query`；截断段（160 字节截断可能从行中间开始）没有
    `query[` 就跳过；有 `query[` 但尾部被截断（无 `_from_`）仍会取到剩余域名。
  - `reply_..._is_...`（或 `reply ... is ...`）：取 `reply` 后的域名到 `_is_`，**最后一条**为 `tail_last_reply`。
    `dnsmasq:` / `dnsmasq[pid]:` 前缀均可；只有在 `reply` 后紧跟 `_` 或空格才算 reply 行。
  - 只有 reply 没有 query → `tail_last_query=-`，`tail_last_reply` 有值；`dnslog_tail=-` → 两者都 `-`、`tail_lines=0`。
  - 局限：`dns.log` 无时间戳；tail 只是最后 1–3 条 query/reply 行（docs/57 §2.4），不能证明
    “慢的是该域名”或发生时刻；被截断/未采样域名可能看不到。
- `dnslog_tail` 中域名若被尾部截断、或域名含非标准字符/`|`，提取可能不完整或丢失（正常 DNS 域名不含 `|`）。

### 4.3 前 45s 最近 dns-rtt 样本

- 对每个选中事件 `ts`，在 `dns-rtt.tsv` 有效行中找 `ts - 45 ≤ sample.ts ≤ ts` 的**最大 `ts`** 那一条；
  相同 `ts` 取文件中**靠后**的一行（后写覆盖先写）。严格不取 `sample.ts > event.ts`（“前”）。
- 无样本 → `rtt=miss`，所有 `rtt_*` 为 `-`；有样本 → `rtt=hit`，`rtt_age_s = event.ts - sample.ts`（0..45）。
- 有效行：首列是纯数字（跳过表头、空行、非 epoch 行）；列不足按缺列处理（`extras` 需 `NF≥8`）。
  旧 7 列行可用于 `base`，`extras=-`（**不**计入 `rtt_extras_matched` 分母）。
- `base` = 第 4 列 `primary_ms`（即 `one.one.one.one` 经 dnsmasq 的探测；docs/56 的 base）；第 2 列
  `primary` 仅用于展示当时 `dns.up`。`extras` = 第 8 列 `name=ms/rc;...`（默认 3 域名）。
- `ge200`：**数值 ms ≥ 200**（`200` 计、`199` 不计）。`rc` 非 0 但仍有数值 ms（如 `1000/1`）**也计**
  （与 `dns-rtt.sh report`/docs/56 的 awk 口径一致）；`-/rc`（无 ms）不计。
- 取最近一条（而非窗口内任一）是 docs/56 的既定口径；30s 采样下窗口最多包含约 2–3 条样本，
  “最近”只代表触发前最后一拍，**可能漏掉窗口内更早的尖峰**。

### 4.4 前 45s 最近 dns-rtt-direct 样本

- 同 4.3：`[ts-45, ts]` 最大 `ts`，同 ts 取靠后行；不取未来。
- 9 列（docs/58）：`ts primary base_ms base_rc extras ctrl ctrl_base_ms ctrl_base_rc ctrl_extras`。
- **primary**：`direct_base_ms/rc`、`direct_base_ge200`、`direct_extras`、`direct_extras_ge200`（`none`=有 extras 但都不≥200）、
  `direct_any_ge200` = primary base 或 extras 任一数值 ≥200（与 docs/58 §7 的推荐口径一致；
  `rc≠0` 但有 ms 的也计入）。`direct_primary_observed=0` 表示 primary 该行被跳过（如 `dns.up` 回环/非法，
  docs/58 会保留 `primary` 原值但不探），此时 base/extras 全 `-`、`any_ge200=-`；汇总 `direct_primary_missing` 记录。
- **ctrl**（默认 223.5.5.5 对照）：同理输出 `direct_ctrl_*`；`ctrl` 关闭 / 与 primary 同 IP
  （force_fb 时 `dns.up` 可能已是 223.5.5.5）→ ctrl 列 `-`、`direct_ctrl_observed=0`，不计入
  `direct_ctrl_matched`。
- `direct_primary` 原样输出样本第 2 列：**force_fb/fail-open 期间它可能是 `223.5.5.5` 而不是主上游**；
  做“主上游慢”结论时应看这一列并排除/单列这些事件（工具不自动剔除）。
- `direct_ge200_pct` 的分母是 `direct_matched`（自然 S-hang 中前 45s 有 direct 样本的事件数）；
  `direct_primary_missing` 按未命中留在分母。若想按“有 primary 观测”重算：
  `direct_ge200_events / (direct_matched - direct_primary_missing)`（示例见 §5.3）。
- 与 `dns-rtt-direct.sh report` 的区别：report 是**样本级**（每行每次探测，分母=18 样本等）；
  本工具是**事件级**（每个自然事件只取前 45s 最近一行，分母=可对拍事件数）。两者数值不可直接等同。

### 4.5 随后 10s：force_fb / dns_proxy_start

- 窗口：`event.ts ≤ x.ts ≤ event.ts + 10`（**含两端**；同一秒也含）。在**整个 events 文件**里找（不受
  `--since/--until` 截断；样例：`--since 5100 --until 5400` 的 E6@5400 仍能在 +10s 看到 5410 的 proxy_start）。
- **force_fb 的事件表示**：`dns_upstream_fallback`（docs/36/46；stabilityd 写 `dns.force_fb` 时发
  `ttl=120`；Go 看门狗 S-hang 突发升级发 `ttl=120 reason=shang_burst`）。**`dns_upstream_switch`
  是 fail_open 切换，不是 force_fb，不计**。`dns_probe_restart` 也不是 force_fb。
  - 命中多条时取 `ts` 最小的一条（同 ts 取先出现的）；输出 `follow_force_fb_ts/reason/ttl`。
  - **同 `ts` 先写出的 `dns_upstream_fallback` 也算**：S-hang 第 2 次触发时 Go `noteSHangBurst` 在
    `trigger()` 里先写 `dns_upstream_fallback`（同 ts），再写 `dns_stopped_watch → dns_watch_context`；
    只看“行号在事件之后”会漏掉这次 force_fb，本工具按 `ts` 窗口匹配，能归到该次触发。
  - 这是时间窗启发式：同 ts/相邻秒的 fallback 可能属于别的路径；`reason` 可辅助区分
    `shang_burst` 与 probe 驱动（`reason=-`）。
- **dns_proxy_start**：同窗口取 `ts` 最小者，输出 `follow_proxy_start_ts/pid`（restart 后 2–3s 出现）。
- `force_fb` 汇总（§3.3）与 `follow_force_fb_events` 是两种视角：
  - `force_fb` = events 文件里 `[since,until]` 内所有 `dns_upstream_fallback`（含没有 stopped_watch
    在附近的 probe 驱动 fallback；**不受 `--last` 影响**）；
  - `follow_force_fb_events` / `natural_follow_force_fb` = 选中事件里随后 10s 有 fallback 的个数。

### 4.6 `--since` / `--until` / `--last` 与汇总范围

- `--since/--until`：**含边界**，只筛选 `dns_stopped_watch` 事件；同时用于 `force_fb`、`force_fb_shang_burst`、
  `force_fb_other`、`proxy_start_total` 的 ts 窗口。
- `--last N`：在 `--since/--until` 之后取文件顺序最后 N 个；N≥1（`--last 0` 为参数错误；默认=全部）。
- 选中事件后的所有事件级统计（natural/test/T、context、tail Top、RTT/direct 比例、follow 计数）都以选中集合为准。
- `force_fb`/`proxy_start_total` 只受 `--since/--until` 影响，**不受 `--last` 影响**（即 `--last 2` 时
  `force_fb` 仍是整个窗口的总数）；要只看选中事件相关的，用 `follow_force_fb_events` /
  `natural_follow_force_fb` / `follow_proxy_start_events`。
- RTT/direct 的前 45s 样本查找**不受** `--since` 限制（可回溯到 since 之前）；`--until` 也不截断 follow
  的 10s 前视（见 §4.5）。

### 4.7 排序、时间、只读、管道

- Top 排序：count 降序，同 count 按域名字典序升序；`tail_top_n` 是去重总数，`--top` 只限制打印行数。
- `time=` 只用于人读；`ts=` 是唯一对齐键（epoch）。不依赖 gawk `strftime`；`date -d "@ts"` 失败时
  回退 `date -r ts`，再失败输出 `-`。
- 只读：脚本没有任何写文件/删文件/清文件/建目录动作；不创建临时文件；不调用 `netmon`/`stabilityd`/
  `ah-netd`；不写事件/不写 `dns.force_fb`。可反复运行、可对只读挂载的数据运行。
- 管道：events 与两份 TSV 全在 awk 的 `BEGIN` 里用 `getline < file` 读完；脚本**不含 `grep`**，
  没有 `| grep -q` / `| grep -m` / `| head` 提前退出管道（docs/24）。`awk` 程序只用 POSIX awk 写法
  （`split/match/sub/index`、数组、函数、`getline`、`ENVIRON`），不用 gawk 扩展；`date` 仅用于格式化
  `time`。

---

## 5. 示例：对照 docs/56/57/58 的真实设备数字

> 以下“预期读数”是拿 docs/56/57/58 已记录的真机数字，按本工具口径推出来的**说明性示例**；
> 本轮未 SSH、未拿到原始 events/TSV 文件，**不是本轮真机输出**。真机跑出来的精确值（尤其
> `with_context`、`events_lines`、全天 `force_fb` 总数、Top 计数）以工具实际输出为准。

### 5.1 docs/56：35 条 stopped_watch、19 个可对拍、9 个 extras≥200、base 0

docs/56 §1/§2：2026-12-19 当天 `dns_stopped_watch` 35 条 = 00:13–00:15 低阈值压测 8 条 + 18:19:35
`dns-freeze` T 1 条 + 自然 26 条；270 条带 extras 的 RTT 样本中，自然事件前 45s 最近样本
**extras≥200 为 9/19（47.4%），base≥200 为 0/19**（`one.one.one.one` 最大 86ms）。

用 `--test-window 1797610380-1797610560`（= Asia/Shanghai 2026-12-19 00:13–00:16）标记压测窗口，预期汇总的关键行：

```text
stopped_watch_total=35
selected=35
natural_s_hang=26
test_s_hang=8
t_events=1
other_events=0
...
rtt_extras_matched=19
rtt_extras_ge200_events=9
rtt_extras_ge200_pct=47.4
rtt_base_ge200_events=0
rtt_base_ge200_pct=0.0
```

> - docs/56 的“19”对应本工具 `rtt_extras_matched`（带 extras 且有前样）；`rtt_matched` 可能略大
>   （若某些自然事件前样是 18:18 前的旧 7 列行，只有 base、无 extras）；`rtt_base_ge200_pct` 分母用
>   `rtt_matched`，分子 0，仍为 `0.0`。
> - 样本级（270 样本，msft 49/270、google 32/270、youtube 39/270，max 1003ms）请用
>   `sh tools/dns-rtt.sh report` 看；本工具只做事件级“前 45s 最近一条”，不是 270 样本的全体统计。
> - 若忘记传 `--test-window`，低阈值 8 条会被算进 `natural_s_hang`（→ 34）并进入 tail Top/RTT 分母，
>   数字对不上 docs/56 时先检查这一点。

### 5.2 docs/57：tail 最后 query 域名、22:00 两次自然 S-hang → force_fb

docs/57 lead 后记给出 1.95 部署后两条带 `dnslog_tail` 的真实自然 S-hang：

| ts | recvq / pid | `dnslog_tail` 末尾（最后 query 域名） | 随后 |
| :--- | :--- | :--- | :--- |
| 1797688837（22:00:37） | `recvq=2304B/4checks pid=23991` | `…www.msftconnecttest.com…` → `one.one.one.one` → **`config.immersivetranslate.com`** | 22:00:37 触发重启；无 force_fb |
| 1797689001（22:03:21） | `recvq=1024B/4checks pid=11221` | `…akamai.net…` → `www.msftconnecttest.com` → **`ai.immersivetranslate.com`** | 相隔 164s（<300s）→ `shang_burst` → force_fb 223.5.5.5 120s；22:05:42 回主 |

工具在这两条上的预期字段：

```text
# ts=1797688837：tail_last_query=config.immersivetranslate.com；context 应为 state=S wchan=wait_woken（docs/56 一致）
follow_force_fb=0 follow_force_fb_ts=-
follow_proxy_start=1 follow_proxy_start_ts=<~+2s> ...

# ts=1797689001：tail_last_query=ai.immersivetranslate.com
follow_force_fb=1 follow_force_fb_ts=1797689001 follow_force_fb_reason=shang_burst follow_force_fb_ttl=120
follow_proxy_start=1 follow_proxy_start_ts=<~+2s> ...
```

- 第 2 次的 `dns_upstream_fallback` 与 `dns_stopped_watch` 在 Go 里是**同一 ts、fallback 行在前**；
  本工具按 `[ts, ts+10]` 匹配，所以能归到该事件（见 §4.5）。读原始 JSONL 时若按“下一行”取事件，
  会先看到 fallback 而不是 stopped/context——请按 `event` 过滤。
- 两次的 tail 最后 query 正好是 `config.immersivetranslate.com` / `ai.immersivetranslate.com`
  （客户端 10.119.89.207），与 docs/56 主假说（部分域名/查询慢）同向；`tail_last_query` Top 会把这些域名计入。
  单看一次 tail 不能证明慢的就是该域名（`dns.log` 无时间戳），需要与 RTT/direct 一起看。
- `dns-freeze` drill 的 T 事件（docs/57：`state=T`，`dnslog_tail=…query[A]_one.one.one.one…`）：
  块为 `kind=T scope=T recvq=-`，`t_events=1`，不计自然；不需要 `--test-window` 也会被排除（但若想看
  它落在哪个测试时段，可把 drill 时间也传 `--test-window`，此时 `scope=test`，仍计 `t_events`）。
- 同一天更早的 `force_fb`（docs/49：截至 19:xx 有 6 条 `shang_burst`，其中 4 条自然）由
  `force_fb=` / `force_fb_shang_burst=` / `force_fb_other=` 统计；22:03 又新增 1 条（上表），
  所以全天总数以事件文件实际计数为准。`reason` 可区分 `shang_burst`（S-hang 突发）与 probe 驱动 fallback。

### 5.3 docs/58：direct 18 样本的 33.3% / 5.6% 与事件级比例不是一回事

docs/58 lead 后记（22:06，18 个 direct 样本）：`primary msft ge200=6/18（33.3%）`、`google 1/18（5.6%）`、
`base 0/18`；ctrl 全部 0 ge200；其中 `msft` avg 204.4 max 1000，`google` max 310；样本
`ts=1797688717 msft=358/0`、`ts=1797689148 msft=659/0 google=310/0 base=21`；22:04–22:06 force_fb 期间
`primary=223.5.5.5`、`ctrl=223.5.5.5` 同 IP → ctrl 列记 `-`/`-`。

工具读同一天的 `dns-rtt-direct.tsv` 时：

- 样本级数字用 `sh tools/dns-rtt-direct.sh report`（18 样本、33.3% 等）。
- 事件级看每个自然 S-hang 前 45s **最近一条** direct 样本的 `direct_*` 字段与汇总
  `direct_matched / direct_ge200_events / direct_ge200_pct`。例如某事件前样是 `ts=1797689148`：
  ```text
  direct=hit direct_ts=1797689148 direct_age_s=<0..45> direct_primary=198.19.255.254 direct_primary_observed=1 direct_base_ms=21 direct_base_rc=0 direct_base_ge200=0 direct_extras=…msft=659/0;google=310/0;youtube=20/0… direct_extras_ge200=…msft=659/0,google=310/0 direct_any_ge200=1
  ```
  （`direct_extras` 为 docs/58 记录值的示意；实际整行以文件为准。）
- 若某事件前样落在 force_fb 期间：`direct_primary=223.5.5.5`、`direct_ctrl=-`、`direct_ctrl_observed=0`；
  这条样本是“当前上游=223.5.5.5 的直连”，**不能**用来证明 198.19.255.254 慢。统计主上游慢查询率时应
  按 `direct_primary` 排除这些事件（或看 `--since/--until` 避开 force_fb 窗口）。
- 事件级比例分母是 `direct_matched`（前 45s 有 direct 样本的自然事件数），不等于 report 的 18 个样本；
  工具还会报 `direct_primary_missing`（primary 被跳过的事件数，仍留在分母、按未命中计）。
  若只想要“有 primary 观测”的比例：`direct_ge200_events / (direct_matched - direct_primary_missing)`。
- docs/58 的结论（主上游对 msft/google 选择性慢、base 正常、ctrl 正常）在本工具里对应：
  `direct_ctrl_ge200_pct=0.0`、`direct_base_ge200_events=0`、`direct_ge200_events` 主要来自
  extras 的 `msft/google`（或 force_fb 期间的 primary=223 样本需排除后重看）。

### 5.4 怎么读（避免过度解读）

1. 先看 `natural_s_hang` / `test_s_hang` / `t_events` 是否与 docs 的事件分类一致（先排除测试窗口漏标）。
2. 看 `with_context` / `natural_with_context`：1.92 之后的事件才有 context；缺失不算异常（旧事件/壳兜底）。
3. 看 tail Top 与单块 `tail_last_query`；再用 `rtt_*`、`direct_*` 判断前 45s 是否有尖峰；最后看 `follow_*`。
4. **相关性不是因果**：30s 采样、45s 前视、1–3 行 tail、无查询时间戳，都可能漏掉真正的慢查询；
   extras 只在 cache miss 时见上游慢，direct 也绕不过上游缓存。docs/56 §4 的缺口仍未闭合。

---

## 6. 测试与验证（本轮离线，未真机）

| 检查 | 结果 |
| :--- | :--- |
| `sh tests/test_shang_correlate.sh`（默认 PATH） | **337 通过 / 0 失败** |
| `dash tests/test_shang_correlate.sh`（Git `usr/bin` 在 PATH） | **337 通过 / 0 失败** |
| `sh -n tools/shang-correlate.sh` / `dash -n tools/shang-correlate.sh` | rc=0 |
| `sh -n tests/test_shang_correlate.sh` / `dash -n tests/test_shang_correlate.sh` | rc=0 |
| `sh tests/test_dns_rtt.sh` | **73 通过 / 0 失败**（任务开始时基线 73/0；未改相关文件） |
| `sh tests/test_dns_rtt_direct.sh` | **171 通过 / 0 失败**（基线 171/0；未改相关文件） |
| `sh tests/test_netd.sh` | **191 通过 / 0 失败**（任务开始时基线 173/0；当前 191 增量来自并行任务的 `dnsstate`/`stabilityd` 改动，不在本任务写范围；本工具未改 `src/**`/`test_netd.sh`） |
| 管道门禁（`tools/smoke.sh` 同款正则 `\|[[:space:]]*grep [a-zA-Z]*q`） | 新脚本不含 `grep`、`| head`（测试静态断言） |
| 全量 shell / 真机 / SSH / deploy | **未跑**（按任务约束） |

`tests/test_shang_correlate.sh` 的夹具与覆盖（337 断言）：

- **主夹具**：29 条 events（9 个 `dns_stopped_watch` = 1 参数化测试时段 S + 7 自然 S + 1 T；7 个
  `dns_watch_context`，其中 E1/E7 故意缺 context；4 个 `dns_upstream_fallback`：同 ts shang_burst、
  +11s shang_burst、+11s shang_burst、probe 驱动；8 个 `dns_proxy_start`；1 个 `dns_upstream_switch`
  验证不计 force_fb）；11 行 RTT（含旧 7 列行）；9 行 direct（含 primary 跳过、ctrl 关闭、force_fb 期间
  primary=223.5.5.5）。
- 静态/用法：help 各选项/输入/字段；无 `grep`、无 `| head`、无 `strftime`、无 `rm/mkdir/mv`；用
  `date -d`、`getline` 全读；13 个非法参数 rc=2。
- 事件块：自然/测试/T 分类与 `scope`；recvq/pid；T 的 `recvq=-`；context 缺失全 `-`；tail 最后 query
  （query-reply-query、reply 在最后、截断首段、`dnsmasq[pid]:`、只有 reply、`dnslog_tail=-`）；
  RTT 45s 含/46s 不含、同秒取最新、未来样本不取、旧 7 列、extras 199/200/1000-rc1；direct 45s 边界、
  primary 跳过、ctrl 关闭、ctrl 正常、base=200、extras 199；同 ts fallback 归因、+10s proxy 含/+11s 不含。
- 汇总数字：自然 7 / 测试 1 / T 1 / context 7（自然 5）/ tail Top（config=2 40.0%，并列按域名升序）/
  RTT 5 对拍 4 extras（1/4=25.0%，base 1/5=20.0%）/ direct 6 对拍 3 ge200（50.0%，primary 缺观测 1）/
  ctrl 4 对拍 0 / force_fb=4（shang_burst 3 + other 1）/ follow 1 / proxy 8（follow 6，自然 4）。
- 过滤：`--last 2`、`--last 4`（含 T）、`--since/--until` 窗口与含边界、空结果、`--top 2`。
- 测试时段：无 `--test-window` 默认 natural=8；`--test-window` 边界 START=END 命中；不含则不命中；
  多窗口任一命中；`--date` 路径；默认今天日期；`--events/--rtt/--direct` 显式路径。
- 容错：events 缺失 rc=1/全零；rtt/direct 缺失 rc=0/全 `miss`/比例 0.0；events/rtt/direct 0 字节；
  表头+坏行 TSV；坏事件行 `malformed=2` 不中断有效行；events/rtt/direct 全 CRLF。
- 只读：运行前后输入目录文件集合、三份输入内容与字节数全部不变（多次运行后比对）。
- 测试环境：Windows + Git `sh`（bash）/ Git `dash` 5.3；`sh` 默认 PATH 直接通过（测试不依赖 `sleep`/`chmod`/
  `timeout`）；`dash` 运行时把 Git `usr/bin` 放进 PATH（运行环境既有约定，同 docs/58）。新测试无需 fake 二进制。

---

## 7. 风险 / 限制（诚实清单）

1. **未真机跑过**：本轮只离线 fake 夹具；真机 `date -d "@ts"`（toybox）、awk（toybox/one-true-awk）、
   CRLF/编码/超大文件路径等以实跑为准。脚本只用 `sh` + `awk` + `date` + 常见内建，不依赖 Go/Python。
2. **因果仍未闭合**：工具只是把 docs/56/57/58 的对拍脚本化。30s 采样、前 45s 只取最近一条、tail
   无时间戳且最多 3 行/160 字节、extras 只在 cache miss 见慢、direct 绕不过上游缓存——单次尖峰或
   tail 域名都不能证明“该域名慢导致 S-hang”；docs/56 §4 的查询级证据缺口仍在。
3. **`dnslog_tail` 提取的边界**：压成 `_` 的 token + 160 字节截断可能从某行中间开始/在域名中间结束；
   只取 `query[...]` 行；只有 reply 时 `tail_last_query=-`；若域名含非标准字符或 `|`（正常不会）会误切；
   多段 query 取最后一条，reply 不参与最后 query。Top 只统计能解析出 query 的自然事件。
4. **context 只配 `dns_watch_context`**：旧事件块的 `context=` 只认 `dns_watch_context`；`dns_probe_fail_context`
   （含 `recvq=0` 候选）不会混进旧 `context=`/旧汇总，壳兜底 `dns_watch_trigger` 不写 context →
   `context=missing` 是预期现象。**1.97 起**用 `--probe-fails` 看 probe-fail 分节（§10）：`dns_probe_fail`
   配对 `dns_probe_fail_context`（`context=present|missing`，`recvq_zero=1` 仅对有效 `recvq=0`）；
   不加该选项时仍可用 docs/57 §2.5 的 grep 单看。
5. **force_fb 归因是时间窗启发式**：`dns_upstream_fallback` 与 `dns_stopped_watch` 按 `[ts, ts+10]` 匹配；
   同 ts 先写出的 `shang_burst` fallback 已覆盖，但相邻/同秒的其它路径 fallback、或 10s 外的重试可能漏/误配。
   `force_fb` 汇总把 probe 驱动 fallback 也算入，用 `force_fb_shang_burst` / `force_fb_other` 区分；
   `dns_upstream_switch`（fail_open）不是 force_fb。`dns_proxy_start` 只会告诉你重启发生了，不保证是本次触发。
6. **direct 的 force_fb/fail-open 污染**：force_fb 期间 `dns.up=223.5.5.5`，`direct_primary=223.5.5.5`、
   `ctrl` 关闭；这些样本反映的是 223 直连而不是主上游。工具只如实显示 `direct_primary`，不自动剔除；
   事件级 `direct_ge200_events` 若包含这段会高估“主上游慢”。按 `direct_primary` 人工排除或限制时间窗。
   另外 primary 被跳过（`dns.up` 回环/非法）时 `direct_primary_missing` 仍在 `direct_matched` 分母（保守按
   未命中）；要看“有观测”的比例请用公式（§4.4）。
7. **`ge200` 含失败样本**：`1000/1`（超时但有 rtt_ms）计入 ge200（与 docs/56/58 report 一致）；若只想
   成功样本，需按 `direct_base_rc` / `direct_extras` 里的 rc 另行过滤（工具保留 rc 原值）。
8. **`--test-window` 要人工指定**：默认不猜测试时段；忘记标记时低阈值压测/演练 S 会进入 `natural_s_hang`
   与 tail/RTT 分母（数字对不上 docs 时先查）。T 事件按 `kind=T` 排除，不依赖窗口。窗口是 epoch 秒，
   epoch 与 TZ 无关，但从本地时间换算请用 `date -d`（示例）并确认版本/时区；跨日窗口可重复传。
9. **过滤语义**：`--since/--until` 含边界，只筛 stopped 事件与 force_fb/proxy 总数；前 45s 样本可回溯到
   `--since` 之前；follow 的 +10s 可越过 `--until`（全文件实际事件）；`--last` 不影响 `force_fb` /
   `proxy_start_total`，只看选中事件用 `follow_*`。跨午夜的事件分属两个 `events-YYYY-MM-DD.jsonl`，
   需分别/合并文件后 `--events` 传入（工具不自动合并）。
10. **性能**：awk 先把全部 events/RTT/direct 读入内存；每个选中事件线性扫 RTT/direct/events 找最近/后续
    （一天几百事件 × 几千样本可接受）。事件/TSV 极大（几十 MB、数万事件）时建议用 `--since/--until`、
    `--last` 或按天拆分；`fmt_time` 对每个唯一事件 ts 调一次 `date`（只对选中事件，几十次量级）。
11. **`time=` 依赖本机时区/`date`**：设备/主机 TZ 不同会导致 `time` 不同；请以 `ts` 为准或设 `TZ`。
    `date -d`/`date -r` 都不可用时 `time=-`，其它不受影响。
12. **事件解析**：按 `v/ts/event/detail` 的 JSON 行做字段正则（容忍冒号后空白、`\"`/`\\` 转义、CRLF）；
    非标准/截断 JSON 行会被跳过并计 `malformed`；`detail` 里的未知 token 忽略。未知 `event` 类型只作为
    后续 force_fb/代理事件候选（fallback/proxy）之外忽略；未知 stopped reason 归 `kind=O/scope=other`。
13. **没有自动结论/告警**：工具只打印证据，不判断因果、不写 events、不通知、不改阈值；百分比分母 0 时
    显示 `0.0`，务必结合 `*_matched` 看。`docs/README.md` 索引未改（lead 可补）。

---

## 8. 真机运行建议（lead 做；本轮未 SSH）

1. **无需部署也能先跑**：`tools/shang-correlate.sh` 只读；可把当天
   `/data/local/tmp/ah_state/events-YYYY-MM-DD.jsonl`、`/data/local/tmp/ah_net/dns-rtt.tsv`、
   `dns-rtt-direct.tsv` 拉到主机后本地跑（推荐，避免设备上 `date`/awk 差异）：
   ```sh
   sh tools/shang-correlate.sh --events ./events-2026-12-19.jsonl \
       --rtt ./dns-rtt.tsv --direct ./dns-rtt-direct.tsv \
       --test-window 1797610380-1797610560 > shang-2026-12-19.txt
   ```
   或直接在设备上（只读；无需 root，文件可读即可）：
   ```sh
   sh /data/adb/modules/auto_hotspot/tools/shang-correlate.sh --date 2026-12-19 \
       --test-window 1797610380-1797610560
   ```
   （2026-12-19 的压测窗口按 docs/56 的 00:13–00:15 放宽到 00:16；若跨日/时区不同，用
   `date -d '2026-12-19 00:13:00' +%s` 重算并确认覆盖压测 8 条事件。）
2. **首次自检**：
   ```sh
   sh -n tools/shang-correlate.sh
   sh tools/shang-correlate.sh --date 2026-12-19 --test-window 1797610380-1797610560 | sed -n '1,15p'
   # 期望：events_status=ok；events_lines≥35；dns_rtt_status=ok；dns_rtt_direct_status=ok/missing（1.95 后应有）
   ```
   若 `time=-`：设备 `date` 不支持 `@ts`/`-r`，不影响 `ts` 对齐，可反馈；若 `events_lines` 明显不等于
   实际（或 `malformed>0`），检查 events 是否被截断/格式变化。
3. **先核 docs/56 数字**（同一天数据）：
   ```sh
   sh tools/shang-correlate.sh --date 2026-12-19 --test-window 1797610380-1797610560 \
       | awk '/^# --- summary ---/{s=1} s'
   ```
   重点核对 `natural_s_hang=26`、`test_s_hang=8`、`t_events=1`、`rtt_extras_matched=19`、
   `rtt_extras_ge200_events=9` / `pct=47.4`、`rtt_base_ge200_events=0`；`with_context` 取决于 1.92 之后
   事件数，以实际为准。若 `natural_s_hang` 明显偏大（如 34；T 仍按 kind=T 排除），检查
   `--test-window` 是否漏标压测窗口。
4. **核 docs/57 tail/force_fb**：找 `ts=1797688837`、`ts=1797689001` 两个块：
   ```sh
   sh tools/shang-correlate.sh --date 2026-12-19 --test-window 1797610380-1797610560 \
       | awk '/^event=/{b=$0; buf=""} {buf=buf $0 "\n"} /^$/{ if (buf ~ /ts=1797688837 |ts=1797689001 /) printf "%s", buf }'
   ```
   期望两块 `tail_last_query` 分别为 `config.immersivetranslate.com`、`ai.immersivetranslate.com`；
   第 2 块 `follow_force_fb=1 reason=shang_burst`（若该 fallback 与 stopped 同 ts），两块 `follow_proxy_start=1`。
   同时对照 docs/57 的 `dns_probe_fail_context`（1.97 起加 `--probe-fails` 看 §10；默认输出不含）。
5. **核 docs/58 direct**：先跑 `sh tools/dns-rtt-direct.sh report` 看 18 样本级（primary msft 6/18=33.3%、
   google 1/18=5.6%、base 0、ctrl 0）；再看本工具事件块 `direct_primary`（force_fb 段应为 223.5.5.5）与
   `direct_ge200_events`/`direct_matched`。事件级分母是“前 45s 有 direct 样本的自然事件数”，不要拿它和
   18 样本直接比；若 direct 采样时段与自然事件重叠少，`direct_matched` 会很小（正常）。
6. **`--last` / 窗口 / Top 抽查**：`--last 5` 看最近 5 个块与 `follow_*`；`--since/--until` 看某个
   force_fb 窗口；`--top 10` 看全天 tail Top；`--test-window` 可重复（如把 T drill 时段也标记）。
7. **仍待真机验证**：设备 `date -d "@ts"` 是否可用（1.94 `dns-report.sh` 已用同款 → 预期可用）；toybox
   `awk` 的 `getline < ENVIRON[...]`/`split`/`match` 行为；大文件（几十 MB）耗时；`dns-rtt-direct.tsv`
   仍缺/短行时的容错（已 fake 覆盖）；`dns_probe_fail_context` 与 `recvq=0` 候选用 1.97 的 `--probe-fails`
   核（§10；本轮未真机跑 `--probe-fails`）。
8. **回退**：本工具不改变任何运行时行为，直接删 `tools/shang-correlate.sh`、`tests/test_shang_correlate.sh`、
   `docs/61-shang-correlate.md` 即可；数据文件/配置/服务均未触碰。若 lead 集成时更新 `docs/README.md`
   索引，加一行 61 即可（不在本任务写范围）。

---

## 9. 变更文件

| 文件 | 变更 |
| :--- | :--- |
| `tools/shang-correlate.sh` | **新增**：只读 S-hang 关联报告（`--date/--events/--rtt/--direct/--since/--until/--last/--test-window/--top/--help`；全 awk 读取；无 grep 早退管道；缺/空/坏行/CRLF 容错；缺 events rc=1、缺 rtt/direct rc=0） |
| `tests/test_shang_correlate.sh` | **新增**：离线夹具 + 337 断言（自然/测试/T、recvq、context 缺失、tail 提取、45/46s 边界、direct/ctrl/ge200、force_fb 同 ts/+10/+11s、汇总、--last/--since/--until/--test-window/--top、缺/空/CRLF、只读、无 grep-q） |
| `docs/61-shang-correlate.md` | **新增**：本文（用法/字段/口径/对照 docs/56/57/58 的示例/风险/真机建议） |

**1.97 增补**（同一写范围）：`tools/shang-correlate.sh`（新增 `--probe-fails` 分节，默认输出不变）、
`tests/test_shang_correlate.sh`（+224 断言 → **561/0**）、本文件 §10；未改其它文件。

未改：`tools/dns-rtt.sh`、`tools/dns-rtt-direct.sh`、`tools/dns-report.sh`、`src/**`、`tools/stabilityd.sh`、
`tools/dnswatch*`、manifest/webui/clients/netctl/diy/dhcpdns/vpnstate/wakewait、`service.sh`、`module.prop`、
其它 tests、`docs/README.md`。（工作树中 `service.sh`、`src/ahnetd/main.go`、`tools/stabilityd.sh` 等
`git status` 改动来自并行任务，非本任务所为。）
## lead 真机运行补记（1.96）

2026-12-19 23:30 在设备上运行本工具（`--events events-2026-12-19.jsonl --rtt dns-rtt.tsv --direct dns-rtt-direct.tsv --test-window 1797610380-1797610560`，只读）：

- 汇总：`stopped_watch_total=45`、`test_s_hang=8`、`t_events=2`、`natural_s_hang=35`、`with_context=30`、`without_context=15`、`natural_with_context=28`；`tail_query_natural=5`（1.95 `dnslog_tail` 后新增自然事件）；`rtt_matched=35`、`rtt_base_ge200_events=0`、`rtt_extras_matched=28`、**`rtt_extras_ge200_events=13`（46.4%）**；`direct_matched=5`、**`direct_ge200_events=3`（60.0%）**、`direct_ctrl_ge200_events=0`；`force_fb=18`（全部 `shang_burst`）、`natural_follow_force_fb=21`、`proxy_start_total=116`。
- **tail Top 5（各 1 次，全部是客户端域名，不是 one.one.one.one）**：`ai.immersivetranslate.com`、`config.immersivetranslate.com`、`dc.services.visualstudio.com`、`i.ytimg.com`、`ynuf.alipay.com`。
- 最新 4 块示例：22:03:21 `tail_last_query=ai.immersivetranslate.com` + `follow_force_fb=1 reason=shang_burst`；22:21:13 `tail_last_query=i.ytimg.com tail_last_reply=yt3.ggpht.com`；22:22:11 `ynuf.alipay.com` + follow force_fb；22:25:40 `dc.services.visualstudio.com` + follow force_fb。**S-hang 触发时 dnsmasq 尾部都是不同客户端域名（msftconnecttest/immersivetranslate/ytimg/alipay/visualstudio）**，支持“特定客户端域名在主上游慢 → 队列堆积”方向。
- 真实运行未发现 toybox `date -d`/awk 问题；工具从 `/data/local/tmp` 只读运行。注意 5 个 tail 事件只是 1.95 部署后至 23:30 的样本，不能外推为全部 S-hang；`direct_matched=5` 因直连采样 21:57 才启动。

---

## 10. 1.97 扩展：`--probe-fails`（dns_probe_fail_context / Recv-Q=0 候选 / restart·fallback·恢复）

> 1.97 **只扩展只读关联工具**：`tools/shang-correlate.sh` 新增可选 `--probe-fails` 分节，把 1.95 的
> `dns_probe_fail` + `dns_probe_fail_context`（21 字段）与后续 `dns_probe_fallback` / `dns_probe_restart` /
> `dns_upstream_fallback` / `dns_proxy_start` / 恢复 `dns_probe_ok` 对成 episode，并汇总 Recv-Q=0 候选、
> 2-strike/restart/fallback/恢复延迟。**默认输出与 1.96 完全一致**（不传 `--probe-fails` 时无新分节/新字段）。
> 不改 `src/**`、`tools/stabilityd.sh`、`tools/probe-fail-drill.sh`、版本/`module.prop`；不 SSH、不 commit、不跑全量。

### 10.0 总览（1.97）

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **新接口** | `--probe-fails`（无参数，可与其他选项同用）：在旧 summary 之后追加 `# --- probe-fails ---`（每锚点一块）和 `# --- probe-fail summary ---`（39 行 `probe_fail_*` 汇总）。 | `tools/shang-correlate.sh`；§10.1–§10.4 |
| **旧输出兼容** | 不传 `--probe-fails`：无新分节/新字段（主夹具输出与改前一致；旧 337 断言原样通过）。传了该选项：`# --- probe-fails ---` 之前的旧 blocks/summary 与默认输出**逐行文本一致**（`t_eq` 比对），仅追加新分节。 | §10.6；`tests/test_shang_correlate.sh` |
| **测试** | `sh tests/test_shang_correlate.sh` **561 通过 / 0 失败**（337 旧 + **224 新**）；`dash` 同 **561/0**；`test_probe_context` 58/0、`test_dnsstate` 430/0（均未改）；`sh -n`/`dash -n` rc0。 | §10.6 |
| **真机样例** | lead 2026-12-20 00:11:19–00:12:17 受控 probe-fail drill 的 3 次 `recvq=0 state=S wchan=do_sys_poll` 首败上下文、2-strike restart（00:12:03/04）、fail3 fallback（00:12:08/10）、00:12:17 恢复 → 预期读数见 §10.5。 | docs/57/60 lead 补记；§10.5 |
| **未做** | 未 SSH；**未在真机跑 `--probe-fails`**（只据 lead 补记推演预期）；未改 `probe-fail-drill`/`stabilityd`/`dnswatch`；未跑全量。 | §10.7/§10.8 |

### 10.1 用法与接口

```sh
# 只读；在既有报告末尾追加 probe-fail 分节（drill 窗口 00:11:19–00:12:17 = 1797696679–1797696737）
sh tools/shang-correlate.sh --events ./events-2026-12-20.jsonl \
    --rtt ./dns-rtt.tsv --direct ./dns-rtt-direct.tsv \
    --test-window 1797696679-1797696737 --probe-fails > probe-2026-12-20.txt

# 设备上（只读；文件可读即可）
sh /data/adb/modules/auto_hotspot/tools/shang-correlate.sh --date 2026-12-20 \
    --test-window 1797696679-1797696737 --probe-fails

# 只看某个 probe-fail 窗口（含边界）；follow 到恢复仍扫全文件 episode
sh tools/shang-correlate.sh --events ./events-2026-12-20.jsonl \
    --since 1797696719 --until 1797696719 --probe-fails
```

**新选项**：`--probe-fails` —— 无参数，默认关。开启后判定/输出顺序固定为：

```text
头部（不变）→ 旧 dns_stopped_watch 块（不变）→ # --- summary ---（不变）
  → # --- probe-fails --- → 每个选中 dns_probe_fail 锚点一块（空行分隔）
  → # --- probe-fail summary --- → probe_fail_* 汇总
```

- **不改旧字段/旧语义**：头部、旧 `event=` 块、`# --- summary ---` 的所有 key/顺序/值都不变；不传 `--probe-fails`
  时脚本不会进入新分节逻辑（默认输出与 1.96 相同）。
- **不新增输入文件**：仍只读 `events-*.jsonl` + 两份 TSV；不创建任何文件/目录/临时文件。
- **过滤对 probe-fail 的语义**（与旧 `stopped_watch` 流独立但同规则）：
  - `--since/--until`：按锚点 `ts` 含边界过滤；**follow（到恢复）仍扫全文件**，不被 `--until` 截断（同旧 `follow_*` 语义）。
  - `--last N`：在 `--since/--until` 后，`stopped_watch` 与 `probe_fail` 锚点**各自**只取最后 N 个；
    `probe_fail_total` 仍是全文件锚点数，`probe_fail_selected` 是 `--since/--until`+`--last` 后选中数。
  - `--test-window`：给 probe_fail 锚点标 `scope=test|natural`（无 S/T/O 分类）；汇总的 `probe_fail_recvq_zero*` 等
    仍按**全部选中锚点**计，用 `probe_fail_test` / `probe_fail_natural` 看拆分；drill 要标 test 需显式传窗口。
  - `--top` 只影响旧 tail Top，不影响新分节；`--date/--events/--rtt/--direct` 照旧。
- **缺/空 events**：缺失 → 仍打印零汇总、rc=1；空/只有坏行 → 零汇总、rc=0（新分节同样输出零 summary）。

### 10.2 probe-fail 事件块（`# --- probe-fails ---` 下）

示例（离线夹具 A；真实 drill 见 §10.5）：

```text
probe_fail=1/7 time=2026-12-20T00:11:19 ts=1797696679 probe=one.one.one.one scope=natural fails=1
probe_fail_detail=one.one.one.one
context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll recvq=0 pid=14205 dns_fails=1
load1=12.66 load5=12.34 load15=11.60 memavail=3726132 dnslog=883003
rchar=1026 wchar=883015 syscr=9 syscw=65403
dns_probe=fail dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696674
dnslog_tail=dnsmasq:_query[A]_www.msftconnecttest.com_from_10.119.89.207|dnsmasq:_reply_www.msftconnecttest.com_is_13.107.4.52|dnsmasq:_reply_a39.d.akamai.net_is_23.2.20.202
tail_last_query=www.msftconnecttest.com tail_last_reply=a39.d.akamai.net tail_lines=3 tail_last_kind=reply
probe_fail_follow_fallback=1 probe_fail_follow_fallback_ts=1797696679 probe_fail_follow_fallback_delta_s=0 probe_fail_follow_fallback_count=1
probe_fail_follow_restart=0 probe_fail_follow_restart_ts=- probe_fail_follow_restart_delta_s=- probe_fail_follow_restart_count=0 probe_fail_follow_restart_deltas=-
probe_fail_follow_upstream_fallback=0 probe_fail_follow_upstream_fallback_ts=- probe_fail_follow_upstream_fallback_delta_s=- probe_fail_follow_upstream_fallback_count=0 probe_fail_follow_upstream_fallback_ttl=- probe_fail_follow_upstream_fallback_reason=-
probe_fail_follow_proxy_start=0 probe_fail_follow_proxy_start_ts=- probe_fail_follow_proxy_start_delta_s=- probe_fail_follow_proxy_start_count=0 probe_fail_follow_proxy_start_pids=- probe_fail_follow_proxy_start_after_restart_s=-
probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696685 probe_fail_follow_ok_delta_s=6
two_strike=0 fails_min=1
```

（`+1s` 的 context 配对、`recvq=-`、context 缺失、T 立即、2-strike 等见 §10.6 夹具 A–G 与汇总表。）

| 字段 | 口径 |
| :--- | :--- |
| `probe_fail=k/N` | 第 k 个 / 选中 probe_fail 锚点数 N（events 文件顺序）。`N` 与 `probe_fail_selected` 一致。 |
| `time=` / `ts=` | 锚点 `dns_probe_fail` 的本地时间 ISO / epoch 秒（与旧块同 `date -d "@ts"` 格式化）。 |
| `probe=` | 锚点 `detail`（`dns_probe_fail` 的 `$DNS_PROBE_NAME`，一般 `one.one.one.one`）；原样进 `probe_fail_detail=`。 |
| `scope=` | `test`=锚点 `ts` 落在任一 `--test-window`；否则 `natural`（probe-fail 没有 T/S/O）。 |
| `fails=1` | 锚点的失败序号：`dns_probe_fail` 只在 `DNS_PROBE_FAILS` 0→1 时写（docs/57 §2.1、docs/60 §1.2），**恒为 1**；不要把它当 episode 的总失败数（看 `fails_min`/`follow_*`）。 |
| `context=` | `present`=配到紧随锚点、同 `ts` 或 `+1s` 内、未占用的 `dns_probe_fail_context`；`missing`=没有（旧事件/pre-1.95/超窗）。 |
| `recvq_zero=` | `1` 仅当 `context=present` 且 context 的 `recvq` token **恰好为 `0`**（有效读数）；`-`/正数/缺失都 `0`。 |
| `recvq_kind=` | `zero`（`recvq=0` 有效）/ `positive`（正整数）/ `unreadable`（`recvq=-` 等，ss 不可用）/ `missing`（context 缺失）。 |
| `state= wchan= recvq= pid= dns_fails=` | context 原值；缺失/读不到 `-`；context 缺失全 `-`（`dns_fails=1` 来自 context，不是锚点 detail）。 |
| `load1= load5= load15= memavail= dnslog=` | context 原值（`load5/load15` 也输出；`memavail` 单位 kB；`dnslog` 字节）。 |
| `rchar= wchar= syscr= syscw=` | context 的 `/proc/<pid>/io` 四个值；缺/不可读 `-`。 |
| `dns_probe= dns_up= fail_open= dns_failover= vpn= probe_ts=` | context 的 net.json 快照字段；`dns_probe` 是**首败后内存态** `fail`；`dns_failover` 等是上一拍持久化值（docs/57 §2.3，滞后一拍正常）。 |
| `dnslog_tail=` | context 的 `dnslog_tail` 原文（单 token；最长 160 字节）；缺失 `-`。 |
| `tail_last_query= tail_last_reply= tail_lines=` | 与旧块同一 `tail_parse`：最后一条 `query[...]` 域名、最后一条 `reply` 域名、`\|` 段数。 |
| `tail_last_kind=` | **最后一条非空 tail 段**的类型：`query`（含 `query[`）/ `reply`（含 `reply`）/ `other`（都不含）/ `none`（`dnslog_tail=-`、空或 context 缺失）。用于看“最后一条是 query（未见回复）还是 reply（有作答）”。 |
| `probe_fail_follow_fallback=1\|0` | episode 内是否有 `dns_probe_fallback`（**hint 置位**事件，`DNS_HINT_AFTER` 默认 1 → 首败同秒；**不是 force_fb**）。`_ts`/`_delta_s`=第一条（锚点→它），`_count`=条数。 |
| `probe_fail_follow_restart=1\|0` | episode 内是否有 `dns_probe_restart`；`_ts`/`_delta_s`=第一条；`_count`=条数；`_deltas`=每条 restart 相对锚点的秒数（如 `4,9`）。 |
| `probe_fail_follow_upstream_fallback=1\|0` | episode 内是否有 `dns_upstream_fallback`（force_fb）；`_ts`/`_delta_s`=第一条；`_count`；`_ttl`/`_reason`=第一条的 `ttl=`/`reason=`（probe 驱动通常 `ttl=120 reason=-`；S-hang 突发是 `reason=shang_burst`）。 |
| `probe_fail_follow_proxy_start=1\|0` | **只认** `dns_probe_restart` 后 10s 内（`[restart.ts, restart.ts+10]`，含边界）的第一条未占用 `dns_proxy_start`；每条 restart 最多配一条、按 restart 顺序。`_ts`/`_delta_s`=第一条 proxy（相对锚点）；`_count`=配到的 proxy 数；`_pids`=按匹配顺序的 pid；`_after_restart_s`=每个 proxy 相对其 restart 的秒数。无 restart 前置的 proxy 不配。 |
| `probe_fail_follow_ok=1\|0` | episode 内首个 `dns_probe_ok`（恢复；`ts>=锚点 ts`，在下一 `dns_probe_fail` 之前）；`_ts`；`_delta_s=ok.ts-锚点 ts`。无恢复 `0` 且 `_ts/_delta_s=-`。 |
| `two_strike=` | `1`=episode 有 `dns_probe_restart` 且 context `state!=T`（首败后至少再失败一次 → 2-strike）；`0`=无 restart 或 `state=T`（T 首败立即重启，不是 2-strike）；`-`=有 restart 但 context 缺失（无法区分 T 立即）。 |
| `fails_min=` | 由 episode 事件推断的“已计数失败次数”**下界**（非精确）：锚点=1；非 T 下每个 restart 至少 +1；出现 `dns_upstream_fallback` 至少 3；`state=T` 立即重启=1；context 缺失且有 restart 只记 1。events 没有 fail2/fail3 的计数，精确值需日志 `after N fails`。 |

### 10.3 probe-fail 汇总（`# --- probe-fail summary ---`）

`probe_fail_total=` 是**全文件** `dns_probe_fail` 行数；其余（除 `_events` 是选中 episode 内总条数外）都是**选中锚点**
（`--since/--until` + `--last`）的块级计数；延迟 max/avg 只在可算的块上统计（无样本 max=0、avg=0.0，同旧比例约定）。

| key | 口径 |
| :--- | :--- |
| `probe_fail_total=` / `probe_fail_selected=` | 全文件锚点数 / 过滤后选中锚点数（`selected = test + natural`）。 |
| `probe_fail_test=` / `probe_fail_natural=` | 选中锚点里落在 / 不落在 `--test-window` 的数量。 |
| `probe_fail_with_context=` / `probe_fail_without_context=` | 选中锚点配到 / 未配到 `dns_probe_fail_context` 的块数（相加=selected）。 |
| `probe_fail_recvq_zero=` / `probe_fail_recvq_zero_context=` | `recvq=0` 有效零的块数；其中 `context=present` 的块数（因 recvq 来自 context，二者恒等；保留 `_context` 作显式交叉核对）。**`recvq=-` 不计**。 |
| `probe_fail_recvq_zero_states=` | `recvq=0` 块的 state 分布：`S=3,T=1`（count 降序、同 count 按 state 升序）；无 → `none`。 |
| `probe_fail_recvq_zero_tail_reply=` / `probe_fail_recvq_zero_tail_query=` | `recvq=0` 块中 `tail_last_kind=reply` / `=query` 的数量（“最后一行是 reply/query”）。 |
| `probe_fail_recvq_zero_restart=` / `probe_fail_recvq_zero_upstream_fallback=` / `probe_fail_recvq_zero_recovered=` | `recvq=0` 块中随后有 `dns_probe_restart` / `dns_upstream_fallback` / `dns_probe_ok` 恢复的块数。 |
| `probe_fail_recvq_positive=` / `probe_fail_recvq_unreadable=` / `probe_fail_recvq_missing=` | `recvq` 分类：正整数 / 不可读（`-`）/ context 缺失。四类相加=selected。 |
| `probe_fail_fallback=` / `probe_fail_fallback_events=` | 有 `dns_probe_fallback` 的块数 / episode 内 `dns_probe_fallback` 总条数。 |
| `probe_fail_restart=` / `probe_fail_restart_events=` | 有 `dns_probe_restart` 的块数 / episode 内 `dns_probe_restart` 总条数。 |
| `probe_fail_two_strike=` | `two_strike=1` 的块数（不含 T 立即）。 |
| `probe_fail_upstream_fallback=` / `probe_fail_upstream_fallback_events=` | 有 `dns_upstream_fallback` 的块数 / episode 内总条数。 |
| `probe_fail_proxy_start=` / `probe_fail_proxy_start_events=` | 配到（restart 后 10s 内）proxy 的块数 / 配到的 `dns_proxy_start` 总条数。 |
| `probe_fail_recovered=` / `probe_fail_recovery_delay_max=` / `probe_fail_recovery_delay_avg=` | 有 `dns_probe_ok` 的块数 / `max(ok.ts-锚点 ts)` / 平均（1 位小数）。 |
| `probe_fail_fallback_recovered=` / `probe_fail_fallback_recovery_delay_max=` / `probe_fail_fallback_recovery_delay_avg=` | 已恢复且含 `dns_probe_fallback` 的块数 / `max(ok.ts - 首条 dns_probe_fallback.ts)` / 平均。 |
| `probe_fail_upstream_fallback_recovered=` / `probe_fail_upstream_fallback_recovery_delay_max=` / `probe_fail_upstream_fallback_recovery_delay_avg=` | 已恢复且含 `dns_upstream_fallback` 的块数 / `max(ok.ts - 首条 dns_upstream_fallback.ts)` / 平均（**“真正 force_fb→恢复”延迟**）。 |
| `probe_fail_tail_query=` | 有可解析 `tail_last_query`（非空）的块数（同旧 `tail_query_natural` 口径）。 |
| `probe_fail_tail_last_reply=` / `probe_fail_tail_last_query=` / `probe_fail_tail_none=` | `tail_last_kind` 为 reply / query / none（或 other）的块数；三者相加=selected。 |

### 10.4 口径与归因规则（精确）

1. **锚点**：`ev_name == "dns_probe_fail"`。按 docs/57 §2.1 / docs/60 §1.2，它只在 `DNS_PROBE_FAILS` 从 0→1 写一次，
   detail=`$DNS_PROBE_NAME`（不带 fails）。同一轮持续失败（fail2/fail3…）**不会**再写 `dns_probe_fail`；所以一个锚点 = 一个失败
   episode 的起点。`probe_fail_total` = 全文件锚点数（不受 `--since/--until/--last` 影响）。
2. **context 配对**：从锚点下一行向后扫，遇到下一个 `dns_probe_fail` 立即停（不偷下一锚点的 context）；取第一条未被占用、
   `锚点.ts ≤ ctx.ts ≤ 锚点.ts+1` 的 `dns_probe_fail_context`。docs/57 §2.1：shell 每个事件各自 `date +%s`，通常同秒，抓
   context 可能跨秒 ≤1s，按相邻顺序更稳；因此允许 +1s。找不到 → `context=missing`（旧版本事件/壳兜底/异常截断）。
   孤立 context（无锚点）不输出；每个 context 最多配一次。
3. **episode**：从锚点（含）向后到**首个** `dns_probe_ok`（`ts >= 锚点.ts`）为止（含该 ok）；若先遇到下一个
   `dns_probe_fail` → 到它前一行结束；否则到 EOF。follow 只看 episode 内且 `ts >= 锚点.ts` 的事件；**不受 `--since/--until`
   截断**（与旧 `follow_*` 看全文件一致），也不会跨到下一 episode。
4. **event 角色**（docs/57/60）：
   - `dns_probe_fallback` = hint 置位（默认 `DNS_HINT_AFTER=1` → 首败）；**不是** force_fb，不要与 `dns_upstream_fallback` 混。
   - `dns_probe_restart` = 重启事件（普通 2-strike 或 T/冻结立即；每次 restart 一条，一轮可多条）。
   - `dns_upstream_fallback` = force_fb（`ttl=120`）。probe 驱动没有 `reason`；S-hang 突发是 `reason=shang_burst`。
     工具只原样显示 `reason`，不自动判定归属；同 episode 内若混入 `shang_burst` fallback，请结合 `reason`/`delta_s` 人工看。
   - `dns_proxy_start` = netmon 每次成功起/重启 5353 后写（detail 含 `pid=`）。只有 restart 后 10s 内的才配给该 restart：
     按 `dns_probe_restart` 顺序，每条取 `[restart.ts, restart.ts+10]` 内第一条未占用 proxy（同一 restart 的 proxy 通常 +1~2s）。
     无 `dns_probe_restart` 前置的 proxy（如看门狗 S-hang 重启的 proxy）**不计**入 probe-fail follow；>10s 的迟到 proxy 也不计。
   - `dns_probe_ok` = 恢复（`FAILS>0 || HINT=1` 时成功才写）；取 episode 内第一条为恢复，`delta_s=ok.ts-锚点.ts`。
5. **two_strike / fails_min 是启发式**：events 在 fail2/fail3 不写 fail 计数事件、`dns_probe_ok` detail 也只有
   `DNS_ANSWER`；因此 `two_strike` 由“有 restart 且 state!=T”推断，`fails_min` 只给下界。T 首败会立即 `dns_probe_restart`
   （docs/60 §1.2），所以 `state=T` 的 restart 记 `two_strike=0 fails_min=1`；context 缺失且有 restart 时 `two_strike=-`。
   grace 内失败不计数、`DNS_PROBE_FAILS` 在重启后不清零（docs/60），真实“after N fails”以日志为准；不要把 `fails_min` 当精确值。
6. **Recv-Q**：`recvq=0` 是有效读数（`recvq_zero=1`）；`recvq=-` 是 ss 不可用/无输出/无匹配（`recvq_kind=unreadable`），
   **不是 0**；context 缺失是 `missing`；正整数是 `positive`。**`recvq=0` 本身不等于静默挂死**：lead drill 的 3 次
   `recvq=0` 都是本地 DROP 探针（客户端 DNS 正常、tail 都是 reply、全部恢复）；是否“静默挂死候选”要结合
   `tail_last_kind`（reply vs query）、`state/wchan`、后续 restart/fallback/恢复以及是否有对应 `dns_stopped_watch` 看。
7. **tail**：复用旧 `tail_parse`（`|` 分段，最后 query/reply 域名、段数）；新字段 `tail_last_kind` 只看最后一条非空段
   （`query[`→query；否则含 `reply`→reply；否则 other；空/`-`→none）。旧块的 `tail_*` 输出不变（`tail_last_kind` 只在
   probe-fail 块输出）。`dns.log` 无时间戳，tail 仍只是线索，不能证明慢查询/发生时刻；截断段可能没有 `query[`。
8. **时间**：`delta_s` 都是 `event.ts - 锚点.ts`（整数，秒）；`_after_restart_s` 是 `proxy.ts - 所配 restart.ts`；
   follow 只取 `ts >= 锚点.ts` 的事件（乱序/更早 ts 被跳过）；`--since/--until` 含边界。`time=` 用本机 TZ 的
   `date -d "@ts"`（失败回退 `date -r ts`，再失败 `-`）；对拍以 `ts` 为准。
9. **旧 summary 里的 `force_fb=` / `proxy_start_total=` 仍是全文件/旧窗口计数**（与 probe-fail 分节无关，字段名/口径不变）；
   在“只有 probe-fail、没有 stopped_watch”的 events 文件里它们仍可能非 0（因为旧 summary 按 `dns_upstream_fallback` /
   `dns_proxy_start` 整文件计数）——这是 1.96 原语义，不要以为是新分节的数据。

### 10.5 真实设备 drill 样例（2026-12-20 00:11:19–00:12:17）

> 数据来源：docs/57 / docs/60 的 lead 1.97 真机补记（受控演练：`iptables -w 8 -I OUTPUT 1 -o lo -p udp --dport 5353
> -m comment --comment ah-drill-probe-fail -j DROP`，只丢本机出向 lo→5353 探针/RTT 查询，不影响 wlan2 入向客户端；
> 18s 后清理规则）。**本轮没有 SSH，下文“预期输出”是按 lead 记录推算的示例；精确恢复 ts、pid、tail 第三段以真机
> `events-2026-12-20.jsonl` 实跑为准**（`time=` 按 Asia/Shanghai：00:11:19=1797696679、00:11:39=1797696699、
> 00:11:59=1797696719、00:12:03=1797696723、00:12:04=1797696724、00:12:08=1797696728、
> 00:12:10=1797696730、00:12:17=1797696737）。

| # | 锚点（time / ts） | 首败 context 关键值（lead 记录） | 后续（lead 记录） |
| :---: | :--- | :--- | :--- |
| 1 | 00:11:19 / 1797696679 | `recvq=0 state=S wchan=do_sys_poll`；`pid=14205`；`rchar=1026 wchar=883015 syscr=9 syscw=65403 load1=12.66 load5=12.34 load15=11.60 memavail=3726132 dnslog=883003`；`dns_probe=fail dns_fails=1 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797696674`；tail 为 msft/akamai **reply** | `dns_probe_fallback`；随后恢复（after 1 fail, hint=1, pid=14205；精确恢复 ts 未记录） |
| 2 | 00:11:39 / 1797696699 | `recvq=0 state=S wchan=do_sys_poll`；tail 为 msft/akamai **reply**（其余字段以实际为准；首败默认 hint_after=1） | fallback；随后恢复（drop ~6s；精确恢复 ts 未记录） |
| 3 | 00:11:59 / 1797696719 | `recvq=0 state=S wchan=do_sys_poll`；tail 为 azurefd CNAME/**reply** | 00:12:03(+4) `dns_probe_restart` → 00:12:04(+5) `dns_proxy_start pid=20522` → 00:12:08(+9) `dns_probe_restart` + `dns_upstream_fallback ttl=120`（无 `reason=shang_burst`）→ 00:12:10(+11) `dns_proxy_start pid=22504` → 00:12:17(+18) `dns_probe_ok` 恢复（after 5 fails, hint=1, pid=22504） |

第 3 轮（00:11:59 锚点）的块预期如下（`pid` 等 lead 未记录的值以实际 events 为准；`fails` 恒 1、`fails_min` 是下界）：

```text
probe_fail=3/3 time=2026-12-20T00:11:59 ts=1797696719 probe=one.one.one.one scope=test fails=1
context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll recvq=0 pid=<实际> dns_fails=1
...
probe_fail_follow_fallback=1 probe_fail_follow_fallback_ts=1797696719 probe_fail_follow_fallback_delta_s=0 probe_fail_follow_fallback_count=1
probe_fail_follow_restart=1 probe_fail_follow_restart_ts=1797696723 probe_fail_follow_restart_delta_s=4 probe_fail_follow_restart_count=2 probe_fail_follow_restart_deltas=4,9
probe_fail_follow_upstream_fallback=1 probe_fail_follow_upstream_fallback_ts=1797696728 probe_fail_follow_upstream_fallback_delta_s=9 probe_fail_follow_upstream_fallback_count=1 probe_fail_follow_upstream_fallback_ttl=120 probe_fail_follow_upstream_fallback_reason=-
probe_fail_follow_proxy_start=1 probe_fail_follow_proxy_start_ts=1797696724 probe_fail_follow_proxy_start_delta_s=5 probe_fail_follow_proxy_start_count=2 probe_fail_follow_proxy_start_pids=20522,22504 probe_fail_follow_proxy_start_after_restart_s=1,2
probe_fail_follow_ok=1 probe_fail_follow_ok_ts=1797696737 probe_fail_follow_ok_delta_s=18
two_strike=1 fails_min=3
```

（`probe_fail_follow_fallback` 行按 fail1 默认 `DNS_HINT_AFTER=1` 的预期；若实际 events 里该轮 hint 事件缺失/在别秒，以实际为准。）

用 `--test-window 1797696679-1797696737 --probe-fails` 跑这 3 轮，**预期**的关键汇总（若 `events-2026-12-20.jsonl` 里
00:11:19 之前/之后还有当天其它 `dns_probe_fail`，`probe_fail_total` 会更大；可用 `--since 1797696679 --until 1797696737`
限定 3 个锚点，`total` 仍是全文件值）：

```text
probe_fail_total=3
probe_fail_selected=3
probe_fail_test=3
probe_fail_natural=0
probe_fail_with_context=3
probe_fail_without_context=0
probe_fail_recvq_zero=3
probe_fail_recvq_zero_context=3
probe_fail_recvq_zero_states=S=3
probe_fail_recvq_zero_tail_reply=3
probe_fail_recvq_zero_tail_query=0
probe_fail_recvq_zero_restart=1
probe_fail_recvq_zero_upstream_fallback=1
probe_fail_recvq_zero_recovered=3
probe_fail_recvq_positive=0
probe_fail_recvq_unreadable=0
probe_fail_recvq_missing=0
probe_fail_fallback=3
probe_fail_fallback_events=3
probe_fail_restart=1
probe_fail_restart_events=2
probe_fail_two_strike=1
probe_fail_upstream_fallback=1
probe_fail_upstream_fallback_events=1
probe_fail_proxy_start=1
probe_fail_proxy_start_events=2
probe_fail_recovered=3
probe_fail_recovery_delay_max=<以实际为准；预计 18（第 3 轮）>
probe_fail_recovery_delay_avg=<以实际为准；(d1+d2+18)/3>
probe_fail_fallback_recovered=3
probe_fail_fallback_recovery_delay_max=<以实际为准；预计 18>
probe_fail_fallback_recovery_delay_avg=<以实际为准>
probe_fail_upstream_fallback_recovered=1
probe_fail_upstream_fallback_recovery_delay_max=9
probe_fail_upstream_fallback_recovery_delay_avg=9.0
probe_fail_tail_query=0
probe_fail_tail_last_reply=3
probe_fail_tail_last_query=0
probe_fail_tail_none=0
```

（`<...>` 不是工具输出格式，仅表示按实际 events 算；工具只会打印整数/1 位小数。第 1/2 轮 lead 只记“随后恢复”，
没有精确 ok ts，所以 max/avg 这里不编造；第 3 轮 `dns_upstream_fallback 1797696728 → dns_probe_ok 1797696737 = 9s` 是确定的。
`probe_fail_fallback=3` 是默认 hint_after=1 的预期，若第 2/3 轮在 events 中未见 `dns_probe_fallback` 则以实际为准。）

**这组真机样本说明什么**：

- **`dns_probe_fail_context` 真机路径首次验证**：3 次首败都有 `recvq=0 state=S wchan=do_sys_poll` 的 context；第 1 次
  lead 记录了完整 21 字段（`pid=14205 rchar=1026 … memavail=3726132 dnslog=883003 probe_ts=1797696674` 等，其余轮以实际为准）。
  `recvq=0` 是有效 0（不是 `recvq=-`）→ 工具标 `recvq_zero=1`、`recvq_kind=zero`、汇总 `recvq_zero=3` / `recvq_zero_states=S=3`。
- **Recv-Q=0 不等于静默挂死**：3 次 `recvq=0` 的 tail 都是 **reply**（`probe_fail_recvq_zero_tail_reply=3`），dnsmasq 仍在给客户端
  作答；这是本地 DROP 探针演练，客户端正常，随后都恢复（`probe_fail_recovered=3`）。需要结合 `tail_last_kind`、`state/wchan`、
  后续 restart/fallback/恢复与是否有 `dns_stopped_watch` 综合判断；**不能仅凭 `recvq_zero=1` 做自动快速重启**（docs/57 §4
  的快速路径仍未落地）。
- **2-strike + fallback 实机走通**：第 3 轮 `two_strike=1`、`fails_min=3`；`probe_fail_restart=1` 块但 `probe_fail_restart_events=2`
  （00:12:03、00:12:08 两次 `dns_probe_restart`）；`probe_fail_upstream_fallback=1`（ttl=120、reason=-，probe 驱动非
  shang_burst）；`probe_fail_proxy_start_events=2`（20522、22504）；`upstream_fallback→恢复=9s`，锚点→恢复=18s。
  与 `dns-report` 的 `dns_restarts_today=2` 一致（两次重启事件）。
- **`fails_min` 不是精确失败数**：第 3 轮 lead 日志恢复时 `after 5 fails`，但 events 只能从 2 次 restart + 1 次 upstream_fallback
  推到下界 3（grace 内不计数又继续失败，events 不记每次 fail 计数）；精确值看 `auto_hotspot.log` 的恢复日志。
- **`dns_restarts_today`/`dns_alert` 不在本工具**：`dns_restarts_today=2`、`dns_alert=1 reason=force_fb=66s`（force_fb 活动期）
  来自 `tools/dns-report.sh`/日志，不在 events 关联输出里；本工具用 `probe_fail_restart_events=2` 与
  `probe_fail_upstream_fallback_recovery_delay=9` 对拍。

### 10.6 测试与验证（本轮实际执行，离线）

| 检查 | 结果 |
| :--- | :--- |
| `sh tests/test_shang_correlate.sh`（默认 PATH） | **561 通过 / 0 失败**（旧 337 + 新 **224**；`224 = 194 t_contains + 26 t_eq + 4 t_not_contains`） |
| `dash tests/test_shang_correlate.sh`（Git `usr/bin` 在 PATH） | **561 通过 / 0 失败** |
| `sh -n tools/shang-correlate.sh` / `sh -n tests/test_shang_correlate.sh` | rc=0；`dash -n` 两个也 rc=0 |
| `sh tests/test_probe_context.sh` | **58 通过 / 0 失败**（基线 58/0；未改该文件/`stabilityd`） |
| `sh tests/test_dnsstate.sh` | **430 通过 / 0 失败**（基线 430/0；未改该文件/Go） |
| 无 `grep` / 无 `\| head` / 无 `strftime` | 旧静态断言继续通过（新代码未引入 grep 或早退管道；全部 awk 全读） |
| 全量 shell / SSH / 真机 / probe-fail-drill | **未跑**（按任务约束；`probe-fail-drill` 归并行任务，未触碰） |

**测试夹具**：独立 `probe/events-2026-12-20.jsonl`（**36 行 / 7 个 `dns_probe_fail` 锚点 A–G**；不改主夹具 29 行，
因此旧 337 断言原样）；另有 `probe/edge-events.jsonl`（4 行 / 1 锚点，+2s context 边界）。主夹具事件时间
00:11:19–00:14:10（epoch 1797696679–1797696850），含：

- A：`recvq=0 state=S wchan=do_sys_poll` + tail 末尾 reply + `dns_probe_fallback` + 6s 后 ok + 一条**无 restart 的
  `dns_proxy_start`**（验证不误配）；
- B：`context` 在锚点 **+1s**（跨秒配对）+ tail 末尾 query（`config.immersivetranslate.com`）+ fallback +1s + ok；
- C：2-strike 完整链路：`dns_probe_fallback` → +4s `dns_probe_restart` → +5s `dns_proxy_start`(20522) → +9s
  `dns_probe_restart` + `dns_upstream_fallback`(ttl=120, 无 reason) → +11s `dns_proxy_start`(22504) → +18s `dns_probe_ok`；
- D：**context 缺失**（旧式事件）：字段全 `-`、`recvq_kind=missing`、`recvq_zero=0`、仍能看 fallback/ok；
- E：**`recvq=-`（不可读）** + `state=R` + tail query + +4s restart + +6s proxy + +10s ok；`recvq_zero=0`、`recvq_kind=unreadable`；
- F：`recvq=2304`（positive）+ `state=S` + `dnslog_tail=-` + **无恢复**（episode 在 G 前结束，不误取 G 的 ok）；
- G：`state=T` + `recvq=0` → 同 ts `dns_probe_restart`（T 立即，非 2-strike）+ +2s proxy + +6s ok。
- 另 `probe/edge-events.jsonl`（**4 行 / 1 锚点**）：context 在锚点 **+2s**（超出 +1s 窗口→不配对，孤立 context 不计）+
  restart + 8s ok → `context=missing`、`two_strike=-`（缺 context 无法区分 T 立即）、`fails_min=1`、
  `probe_fail_with_context=0`/`probe_fail_recvq_zero=0`。

新增断言覆盖：help/静态（`--probe-fails`、`dns_probe_fail_context`、`recvq_zero`、`dns_probe_restart`、
`dns_upstream_fallback`、`dns_probe_ok`、无 grep 等）；A–G 逐块全字段（header/context/21 字段/io/tail/kinds/follow/deltas/
pids/two_strike/fails_min）；汇总 39 项（含 recvq 分类、states、tail kinds、restart events、two_strike、proxy、恢复与
两种 fallback→恢复延迟）；`--test-window`（test=3/natural=4）；`--since/--until`（total=7/selected=1、follow 越 until）；
`--last 2`（F/G 两块，旧/新流各自 last）；无 probe_fail 主夹具 + `--probe-fails`：旧前缀与默认输出**逐行文本一致**、
默认输出无 `probe_fail` 字样、新汇总全 0；probe 夹具不带 flag 无新字段/新分节；缺 events rc=1 零汇总、空 events rc=0；
probe 目录只读（文件集合/内容/大小不变）。

**“无 probe_fail 时旧输出完全不变”的验证方式**：主夹具（无 `dns_probe_fail`）默认运行输出为 `MAIN`；加 `--probe-fails`
运行后，取 `# --- probe-fails ---` 之前的文本与 `MAIN` 用 `t_eq` 比较（完全一致），且默认输出里 `probe_fail` 出现次数为 0；
probe 夹具（有 7 个锚点）**不带** `--probe-fails` 时也断言没有任何 `probe_fail` 字段/分节（`events_lines` 仍把 probe 事件
计入——这是旧口径“所有 event 类型”）。旧 337 条断言未删改（测试文件仅 header 注释 1 行变更 + 追加）。

### 10.7 风险 / 限制（诚实清单）

1. **未在真机跑过 `--probe-fails`**：只离线 fake + 据 lead drill 推演。新 awk 代码只用 POSIX 写法（数组、三元、
   `%.1f`、`split/index`、`getline`），但 toybox/one-true-awk 的 `pf_zs[pf_state[k]]` 这类动态下标、`printf %.1f`、
   长行解析未在设备验证；建议先在主机拉回 events 跑（§10.8），再上设备。`--probe-fails` 关闭时新逻辑不执行，旧路径风险为 0。
2. **episode 归因是时间/顺序启发式**：follow 到首个 `dns_probe_ok` 或下一锚点前/EOF；同 episode 内若混入其它路径的
   `dns_upstream_fallback`（如 `shang_burst`）、`dns_probe_restart` 或 `dns_proxy_start`，可能被算进该锚点（reason 会显示，
   但不自动剔除）。`dns_proxy_start` 只在 `dns_probe_restart` 后 10s 内匹配；若 proxy 延迟 >10s、claim skip 未重启、或
   netmon 重启由看门狗触发（无 `dns_probe_restart`），则不计—**可能少计**；反之重启后 10s 内的无关 proxy 可能被配到。
3. **`two_strike`/`fails_min` 是推断**：见 §10.4.5。`state=T` 立即重启不计 2-strike；context 缺失且有 restart → `two_strike=-`；
   `state` 为 `-`（读不到）时按非 T 处理（可能把 T 误判 2-strike）；`fails_min` 只是下界，不能当精确失败次数。
4. **`recvq=0` 不是静默挂死结论**：真机 drill 3/3 是 reply tail + 本地 DROP + 已恢复；工具只给候选计数
   （`probe_fail_recvq_zero*`），不替你判定挂死。`probe_fail_recvq_zero_context` 与 `probe_fail_recvq_zero` 恒等（交叉核对用，
   不是独立测量）；`recvq=-` 是“不可读”不是 0。
5. **context 配对窗口 `+1s`**：若 `dns_probe_fail` 与 context 的 `date +%s` 相差 >1s（极慢设备/时钟跳变）、或事件行被截断/乱序，
   可能 `context=missing`（不会误配下一锚点的 context，因为遇到下一个 `dns_probe_fail` 立即停）；isolated context 忽略。
6. **`--last` 双流语义**：`--probe-fails --last N` 对 stopped_watch 和 probe_fail 各自取最后 N 个，两块数量可能不同；
   `--test-window` 不排除 test 锚点（只拆 `probe_fail_test/natural`），想看自然样本要自己减/加 `--since/--until`；
   `probe_fail_total` 始终是全文件值（旧 `stopped_watch_total` 同理）。
7. **旧 summary 的 force_fb/proxy 总数与 probe 分节不互通**：老 `force_fb=`/`proxy_start_total=` 是整文件（受 since/until）
   计数，可能包含 probe 驱动的 fallback/proxy；新分节按锚点 episode 归因。两套数不要混用；对拍请看 `probe_fail_*`。
8. **`fails_min`/恢复延迟的分母**：`probe_fail_recovery_delay_*` 只在 `probe_fail_follow_ok=1` 的块上算；无恢复块（F）
   不计入、也不当 0。`fallback_recovery_delay` 用 `dns_probe_fallback`（hint）→ok，`upstream_fallback_recovery_delay`
   用 `dns_upstream_fallback`（force_fb）→ok；两者含义不同，别混。
9. **tail_last_kind**：只看最后一条非空段；若最后一段是截断残片（无 `query[`/`reply`）→`other`（汇总计入 `tail_none`）；
   `dnsmasq` 日志无时间戳，tail 只能作线索；`query` 最后一行≠“慢查询就是它”。
10. **性能**：`--probe-fails` 为每个锚点线性扫 events（O(锚点数×events)）+ 每唯一 ts 一次 `date`；一天几百锚点/几万行
    通常可接受；极大文件用 `--since/--until`/`--last` 缩窗口。关闭该选项无额外扫描。
11. **不自动结论/告警**：工具只打印证据；不写 events、不触发重启、不读 `dns.force_fb`/claim 文件、不判断是否静默挂死。
    `dns_restarts_today`、`dns_alert`、`after N fails` 日志不在本工具（看 `dns-report`/`auto_hotspot.log`）。
12. **drill ≠ 自然故障**：3 次 `recvq=0` 是本地 `OUTPUT lo:5353 DROP` 探针演练（客户端不受影响、dnsmasq 仍 reply、均恢复）；
    自然主上游慢/挂死时的 `recvq=0` / tail 分布仍要等自然样本；不要把 drill 的 `recvq_zero` 样本直接当自然静默挂死率。

### 10.8 真机运行建议（lead 做；本轮未 SSH）

1. **先在主机跑**（推荐，避免设备 awk/date 差异）：把 `events-2026-12-20.jsonl` 与 `dns-rtt.tsv`、`dns-rtt-direct.tsv`
   拉回主机后：
   ```sh
   sh tools/shang-correlate.sh --events ./events-2026-12-20.jsonl \
       --rtt ./dns-rtt.tsv --direct ./dns-rtt-direct.tsv \
       --test-window 1797696679-1797696737 --probe-fails > probe-2026-12-20.txt
   awk '/^# --- probe-fail summary ---/{s=1} s' probe-2026-12-20.txt
   ```
   重点核：`probe_fail_total`（当天全部锚点；若 >3 用 `--since 1797696679 --until 1797696737` 缩到 drill 3 轮，但 `total` 仍全文件）、
   `probe_fail_test=3`、`probe_fail_with_context=3`、`probe_fail_recvq_zero=3`、`probe_fail_recvq_zero_states=S=3`、
   `probe_fail_recvq_zero_tail_reply=3`、`probe_fail_restart=1`/`_events=2`、`probe_fail_two_strike=1`、
   `probe_fail_upstream_fallback=1`、`probe_fail_proxy_start_events=2`、`probe_fail_recovered=3`、
   `probe_fail_upstream_fallback_recovery_delay_max=9`（avg=9.0）；第 3 块 `ts=1797696719` 期望
   `restart_deltas=4,9`、`proxy_start_pids=20522,22504`、`after_restart_s=1,2`、`ok_delta_s=18`、`two_strike=1 fails_min=3`。
2. **看第 3 块**：
   ```sh
   sh tools/shang-correlate.sh --events ./events-2026-12-20.jsonl --rtt ./dns-rtt.tsv --direct ./dns-rtt-direct.tsv \
       --probe-fails --since 1797696719 --until 1797696719
   ```
   应只输出 1 个块（`probe_fail=1/1`），且 follow 仍能看到 00:12:03/04/08/10/17 的 restart/proxy/fallback/ok（不被 until 截断）。
3. **设备上直接跑**（只读；不需要 root，events 可读即可）：
   ```sh
   sh -n /data/adb/modules/auto_hotspot/tools/shang-correlate.sh
   sh /data/adb/modules/auto_hotspot/tools/shang-correlate.sh --date 2026-12-20 \
       --test-window 1797696679-1797696737 --probe-fails | sed -n '/^# --- probe-fails ---/,$p'
   ```
   若无 `dns_probe_fail` 历史（当天之前），可先只跑默认模式看旧报告不变；或等下一次自然首败/安全 drill 后再跑。
4. **与其它工具对拍**：
   - `sh tools/dns-report.sh`（或 status）看 `dns_restarts_today=2`、`dns_alert=1 reason=force_fb=66s`（活动期）→ 与
     `probe_fail_restart_events=2`、`probe_fail_upstream_fallback=1` 对照；`dns_alert` 时长/today 计数是旧工具口径。
   - `auto_hotspot.log` 的 `after 5 fails, hint=1, pid=22504` → 对 `fails_min=3`（下界）与恢复 `ok_delta_s=18`。
   - `dns-rtt`/`dns-rtt-direct`：本次 drill 是探针被 DROP（RTT 可能也受影响/失败），不要用 RTT 尖峰解释；自然样本才做 RTT 关联（§4–§5）。
   - `dns_probe_fail_context` 原始行可对照 `tools/probe-fail-drill.sh`（并行任务）的产出/清理摘要。
5. **若数字对不上**先查：① 是否漏传/多传 `--test-window`（只影响 test/natural 拆分，不影响 recvq_zero 总数）；②
   `--since/--until` 是否漏掉/多选锚点（`selected` 是筛后数、`total` 是全文件）；③ context 是否跨秒 >1s（`context=missing`）；④ 当天是否还有
   其它 `dns_probe_fail` 或 `shang_burst` fallback 落在同 episode；⑤ 第 1/2 轮恢复 ts 以 events 为准（本文件未记录）。
6. **建议的后续观察**：积累自然 `dns_probe_fail_context` 样本后，用本分节统计 `probe_fail_recvq_zero` vs
   `probe_fail_recvq_zero_tail_reply/tail_query`、`probe_fail_recvq_zero_restart/upstream_fallback/recovered` 与延迟分布；
   只有“`recvq=0` + 非 reply（最后是 query）+ 后续未恢复/需 restart/fallback”比例足够高且误报可控，才考虑 docs/57 §4
   的快速路径。**本轮未改任何阈值/2-strike/冷却/快速路径**，也不应仅凭本工具改变运行时行为。
7. **回退**：新分节只在 `--probe-fails` 时输出，不传即 1.96 行为；要完全回退删除 `--probe-fails` 相关代码/测试段落即可；
   无状态/schema/配置迁移，无数据文件改动。

### 10.9 1.97 变更文件（本次仅这 3 个）

| 文件 | 变更 |
| :--- | :--- |
| `tools/shang-correlate.sh` | 新增 `PROBE_FAILS` / `--probe-fails` 开关、help/注释；`tail_parse` 增 `TL`（last kind，仅新块输出）；末尾新增 probe-fail 配对/episode/follow/汇总/打印（约 +310 行）；旧 blocks/summary 未改。 |
| `tests/test_shang_correlate.sh` | 新增 §7：probe-fail 36 行/7 锚点夹具 A–G + 4 行/1 锚点 edge 夹具、静态/help 断言、逐块/汇总/过滤/只读/旧输出不变断言；**+224 断言**（337→**561/0**）；旧断言未删改。 |
| `docs/61-shang-correlate.md` | 本文 §10（接口/字段/口径/真机 drill 样例/测试/风险/真机建议）+ 顶部/§7.4/§8/§9 的 1.97 引用更新。 |

未改：`src/**`、`tools/stabilityd.sh`、`src/ahnetd/dnswatch.go`、`tools/probe-fail-drill.sh`、`tests/test_probe_context.sh`、
`tests/test_dnsstate.sh`、`module.prop`/版本、`bin/`、manifest/webui/clients/netctl/diy/dhcpdns/dns-rtt/dns-report、
`docs/57`/`docs/60`（lead 已补记，本任务只读引用）、`docs/README.md`。未 SSH、未 commit、未跑全量。

---

## lead 真机补记（1.97，`--probe-fails`）

2026-12-20 00:50 在设备上对受控 probe-fail 演练（00:11:19/00:11:38/00:11:59 三个锚点，events-2026-12-20.jsonl）实际运行 `sh tools/shang-correlate.sh --events ... --probe-fails --test-window 1797696679-1797696737`（只读）：

- 三块均 `context=present recvq_zero=1 recvq_kind=zero state=S wchan=do_sys_poll`、`recvq=0`、`load1 12.25–13.32`、`memavail 3.6–3.96GB`、`dnslog 883–893KB`；`tail_last_query=-`、`tail_last_reply=a39.d.akamai.net` / `mr-b02.tm-azurefd.net`（tail 类型全是 reply，`recvq_zero_tail_reply=3`、`recvq_zero_tail_query=0`）；`probe_fail_follow_fallback=1`（3 个，delta 0/1/0）、`probe_fail_follow_ok=1`（delta 4/5/18）。
- 第 3 块（00:11:59, ts=1797696719）：`restart=1 delta_s=4`（00:12:03）、`proxy_start=1 pids=20522 after_restart_s=1`（00:12:04）、`upstream_fallback=1 delta_s=9 ttl=120 reason=-`（00:12:08）、`ok delta_s=18`（00:12:17）、`two_strike=1 fails_min=3`。
- 汇总：`probe_fail_total=3 / selected=3 / test=3 / natural=0`；`with_context=3`、`recvq_zero=3`、`recvq_zero_states=S=3`、`recvq_zero_restart=1`、`recvq_zero_upstream_fallback=1`、`recvq_zero_recovered=3`、`recvq_positive=0`、`recvq_unreadable=0`、`probe_fail_fallback=3`、`probe_fail_restart=1`、`probe_fail_two_strike=1`。
- 不传 `--probe-fails` 时输出 grep `probe_fail` = 0 命中（默认旧输出不变）。
- 实跑确认 toybox awk 动态下标/`%.1f`/长 tail 行在设备正常；`--probe-fails` 真机可用。注意 3 个样本是 lead 用本地 OUTPUT lo 丢包制造的受控失败（非自然），`scope=test` 仅因传了 `--test-window`；tail 为 reply 说明 dnsmasq 当时仍在服务客户端，`recvq=0` 不等同静默挂死。

### lead 真机补记：`--probe-fails` 自然样本（01:02:32）

同日 01:02:32 还捕获 1 个**自然** probe_fail（非演练）：`context=present recvq_zero=1 recvq_kind=zero state=S wchan=wait_woken pid=12432 dns_fails=1`，tail 为 `ax-0001.ax-msedge.net` reply + `query[HTTPS] www2.bing.com`；`follow_fallback=1 delta=1`、`follow_ok=1 delta=4`（3s 后 Recv-Q 6912B S-hang 被 watchdog 重启，见 docs/57）；`two_strike=0 fails_min=1`。今天 5 个 probe_fail 全部 `recvq_zero`/state=S（4 演练 + 1 自然），`recvq_zero_tail_reply=4`、`recvq_zero_restart=2`、`recvq_zero_upstream_fallback=2`、`recovered=5`；不传 `--test-window` 时演练也计 natural，需按 `--test-window` 或事件时间区分。工具对真实自然/演练混合事件的 `context/recvq_zero/follow/two_strike` 解析全部正确。
