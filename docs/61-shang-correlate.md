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

> 本工具**只**配对 `dns_stopped_watch` 的 `dns_watch_context`；`dns_probe_fail_context`
> （1.95 首次探针失败上下文，docs/57）不是本工具的输入事件，不会出现在事件块或汇总里。
> `Recv-Q=0` 静默挂死仍需按 docs/57 §2.5 单独看 `dns_probe_fail_context`（见 §7）。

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
4. **context 只配 `dns_watch_context`**：`dns_probe_fail_context`（含 `recvq=0` 静默挂死候选）**不在**本
   工具输出里，且壳兜底 `dns_watch_trigger` 不写 context → `context=missing` 是预期现象。若要看首次
   探针失败 / `Recv-Q=0`，请按 docs/57 §2.5 单独过滤 `dns_probe_fail_context`；后续可增强为合并两路。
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
   同时对照 docs/57 的 `dns-probe_fail_context`（本工具不输出它——见 §7.4）。
5. **核 docs/58 direct**：先跑 `sh tools/dns-rtt-direct.sh report` 看 18 样本级（primary msft 6/18=33.3%、
   google 1/18=5.6%、base 0、ctrl 0）；再看本工具事件块 `direct_primary`（force_fb 段应为 223.5.5.5）与
   `direct_ge200_events`/`direct_matched`。事件级分母是“前 45s 有 direct 样本的自然事件数”，不要拿它和
   18 样本直接比；若 direct 采样时段与自然事件重叠少，`direct_matched` 会很小（正常）。
6. **`--last` / 窗口 / Top 抽查**：`--last 5` 看最近 5 个块与 `follow_*`；`--since/--until` 看某个
   force_fb 窗口；`--top 10` 看全天 tail Top；`--test-window` 可重复（如把 T drill 时段也标记）。
7. **仍待真机验证**：设备 `date -d "@ts"` 是否可用（1.94 `dns-report.sh` 已用同款 → 预期可用）；toybox
   `awk` 的 `getline < ENVIRON[...]`/`split`/`match` 行为；大文件（几十 MB）耗时；`dns-rtt-direct.tsv`
   仍缺/短行时的容错（已 fake 覆盖）；`dns_probe_fail_context` 与 `recvq=0` 静默挂死仍按 docs/57 单独看。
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
