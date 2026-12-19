# 58. 直连主上游 RTT 采样（绕过 5353 缓存，223 对照；1.95）

> [← 返回文档索引](README.md) · [← 56 S-hang 与多域名 RTT 相关性](56-shang-correlation-2026-12-19.md) · [← 46 dns_watch_context + 多域名 RTT](46-shang-context-multidomain-rtt.md) · [← 24 管道卫生](24-pipe-sweep.md)

## 0. 总览

[docs/56](56-shang-correlation-2026-12-19.md) §2.3 的手工对拍发现：**直连主上游** `198.19.255.254:53`
查 `www.msftconnecttest.com` 的**冷查询 568ms**（随后 20ms），而同一时刻经 5353 是 20–23ms
（dnsmasq 缓存命中）；223.5.5.5 直连同一域名是 53–87ms。

也就是说，现有 `dns-rtt.tsv` 的 extras 尖峰只在 **dnsmasq cache miss** 时才能看到上游慢，
无法直接量化“主上游本身的慢查询率”。本轮新增**独立**采样器 `tools/dns-rtt-direct.sh`
（不改 `dns-rtt.sh` / `dns-rtt.tsv` 既有格式）：

- 每 30s **直接**向 `dns.up`（通常 `198.19.255.254`）的 **53** 端口发查询（**不经过 5353 / dnsmasq**），
  测 base `one.one.one.one` + 默认 3 个 extras（`www.msftconnecttest.com`、`www.google.com`、`www.youtube.com`）；
- 同一轮再直连 **223.5.5.5:53** 测**同一组域名**作对照（可关 / 可换）；
- 写 `/data/local/tmp/ah_net/dns-rtt-direct.tsv`，与现有 `/data/local/tmp/ah_net/dns-rtt.tsv`
  **并行、互不影响**；
- `report` 按域名给 `avg/max/failures` 与 **`>=200ms` 次数/比例**（`ge200` / `ge200_pct`）；
- `start/stop/status/sample/run/report` 齐全；`service.sh` 开机后台自启（30s）；
- 只读 DNS 查询；不改 dnsmasq / 5353 / 配置 / 路由 / 版本。

**范围**：新增 `tools/dns-rtt-direct.sh`、`tests/test_dns_rtt_direct.sh`、`docs/58`，`service.sh` +4 行
（自启）。未改 `src/ahnetd`、`stabilityd`、`dnswatch`、manifest、webui、clients、netctl、diy、dhcpdns、
dns-report，也未改 `dns-rtt.sh` / `test_dns_rtt.sh` / `smoke.sh` / `test_soak.sh`。

---

## 1. 与 docs/56 的关系

| | `dns-rtt.tsv`（1.88/1.92，已有） | `dns-rtt-direct.tsv`（1.95，本轮） |
| :--- | :--- | :--- |
| 查询路径 | `192.168.1.1:5353`（dnsmasq，模块 DNS） | 直接 `dns.up:53`（主上游）+ `223.5.5.5:53`（对照） |
| 看的是什么 | 客户端视角（dnsmasq 之后）；extras 仅在 cache miss 时见上游慢 | 上游视角（dnsmasq 之前）；每次都是直连查询 |
| extras | 只测 primary；cache 命中时返回 20ms 级，掩盖上游慢 | primary 与 ctrl 都测 base + extras |
| 采样周期 | 30s | 30s（与 dns-rtt 独立并行） |
| 用途 | 与 S-hang 事件对齐（docs/56 的 270 样本） | 量化“主上游慢查询率”，检验 docs/56 主假说 |

- docs/56 §2.3 的手工表（主上游 568ms、223 53–87ms、5353 20–23ms）是本脚本要自动化的对象；
  docs/56 §4 “仍缺/下一步”第 1 条提到的“直接向 198.19.255.254 查特定域名 RTT/超时采样” 即本项。
- 两个文件**靠 `ts` 对齐**（epoch 秒；采样不同步，取事件前 45s 内最近一条，方法同 docs/56）。
- 本脚本**不**替代 `dns-rtt`：一个看“经 dnsmasq 的客户端体验”，一个看“直连上游自身的慢/失败”；
  两者同一时刻的差异（direct 慢、dns-rtt extras 正常）就是 **cache 命中** 的直接证据。

---

## 2. 方法

每样本（默认 30s 周期）：

1. 读 `$AH_NET_DIR/dns.up`（默认 `/data/local/tmp/ah_net/dns.up`），去空白/换行。
   - 空 / 不可读 → `primary` 记 `-`；
   - 回环或占位（`127.*`、`::1`、`localhost`、`0.0.0.0`、`unknown`、`same`、`-`）或非法字符 →
     **跳过 primary 探测**（`primary` 列保留原值便于诊断，`base_ms/base_rc` 记 `-`，extras 为空）；
2. 依次用 `ah-netd dnsprobe` 直连探测（**端口固定 53**）：
   ```
   timeout 3 <ah-netd> dnsprobe --server <ip> --port 53 --name <dom> --timeout 1s --rtt
   ```
   - RTT 从 `stderr` 的 `rtt_ms=<毫秒>` 解析（stdout 的 A 记录丢弃）；
   - `rc` 取进程退出码：`0` 成功；`1` 无响应 / RCODE 错；`2` 参数错；
     `124` 外层 `timeout` 3s（一般不会到，dnsprobe 自己 1s 超时）；`127` 二进制/`timeout` 缺失；
   - Go 侧即使失败也会先打印 `rtt_ms=`（例如超时 ≈1000ms 且 rc=1），因此失败样本可同时有 ms 和 rc；
3. 探测顺序：primary base → primary extras（按顺序）→ ctrl base → ctrl extras；
4. 223 对照：
   - 默认 `ctrl = 223.5.5.5`（**固定对照**，不读 `VPN_SHARE_DNS_FALLBACK`）；
   - `DNS_RTT_DIRECT_CTRL=`（空）或 `-` → 关闭，ctrl 列记 `-`，不探；
   - ctrl 非法（非 IP 字面量）按关闭处理；
   - **`primary` 与 `ctrl` 同 IP**（fail-open 到 223 时）→ 只探一次，ctrl 列记目标但 ms/rc 记 `-`、extras 空；
   - ctrl 关闭 / 同 IP 时，primary 仍照常采样；
5. 追加一行 TSV；`sleep 30` 后进入下一轮。

**默认探测数**：primary 4 次（base + 3 extras）+ ctrl 4 次 = **8 次/样本**。
周期是“采样耗时 + 30s”，不是硬 30s 墙钟：正常每探 20–60ms；若对端超时，8 次 × 1s（外层上限 3s）会把
本周期的采样段拉长，但不会阻塞 dnsmasq/5353（完全独立）。

**base 域名**：`DNS_PROBE_NAME`（env）→ `config.conf` 的 `DNS_PROBE_NAME` → 默认 `one.one.one.one`
（与 `dns-rtt.sh` 同源）。
**extras**：`DNS_RTT_NAMES` 未设置 → 默认 3 个；空或 `-` → 关闭；支持逗号/空格分隔；
过滤非法字符、base 域名与重复项（与 `dns-rtt.sh` 同规则）。
**不经过 dnsmasq**：`--server` 始终是 `dns.up` 原值或 `ctrl`，`--port 53`，脚本中完全没有 5353/192.168.1.1。

---

## 3. TSV 字段

文件：`$AH_NET_DIR/dns-rtt-direct.tsv`，默认 `/data/local/tmp/ah_net/dns-rtt-direct.tsv`。
`run` 首次创建时写 header；**前 5 列**接 docs/56 的 `ts primary base_ms base_rc ...` 设计，
**后 4 列**是 223 对照的同构列：

```tsv
ts	primary	base_ms	base_rc	extras	ctrl	ctrl_base_ms	ctrl_base_rc	ctrl_extras
```

| # | 列 | 含义 |
| :-: | :--- | :--- |
| 1 | `ts` | epoch 秒（`date +%s`） |
| 2 | `primary` | `dns.up` 去空白后的值；为空/不可读记 `-`。回环/非法值保留原值但**不探测** |
| 3 | `base_ms` | primary 查 base 域名的 `rtt_ms`；无 rtt 输出记 `-` |
| 4 | `base_rc` | primary base 的退出码；跳过记 `-`（失败如 `1`/`124`/`127` 照记） |
| 5 | `extras` | primary 的额外域名：`name=ms/rc;name=ms/rc;...`（按探测顺序）；无 extras / primary 跳过时为空 |
| 6 | `ctrl` | 对照目标（默认 `223.5.5.5`）；关闭/非法记 `-`；与 primary 同 IP 时仍记目标 |
| 7 | `ctrl_base_ms` | ctrl 查 base 的 ms；对照关闭 / 同 IP / 跳过记 `-` |
| 8 | `ctrl_base_rc` | ctrl base 的退出码；跳过记 `-` |
| 9 | `ctrl_extras` | ctrl 的额外域名，格式同第 5 列；对照关闭 / 同 IP 时为空 |

约定：
- **缺失统一用 `-`**；单个探测失败写成 `name=-/rc`（没有 rtt 输出）或 `name=ms/rc`（有 ms 但 rc≠0）；
- `extras` 为**空串**只表示“没有配额外域名”或“primary 被跳过/未探测”；整列为 `-` 也按空处理（report 兼容）；
- 目标（第 2/6 列）是“当时 dns.up/对照的原值”，不代表一定探测成功（看 ms/rc）；
- rc 是 `dnsprobe` 退出码（0/1/2）或外层 `timeout`/shell 的 124/127 等，全部按原值记录；
- 一行示例（测试 fake 数据）：
  ```tsv
  1700000000	198.19.255.254	12	0	www.msftconnecttest.com=14/0;www.google.com=35/0;www.youtube.com=28/0	223.5.5.5	45	0	www.msftconnecttest.com=55/0;www.google.com=50/0;www.youtube.com=60/0
  ```

---

## 4. report 口径

`sh tools/dns-rtt-direct.sh report [FILE]`（缺省 `$DNS_RTT_DIRECT_OUT`）。示例（3 行合成数据）：

```text
samples=3 span_s=60 primary=198.19.255.254 ctrl=223.5.5.5
primary_avg_ms=21.0 primary_max_ms=30 primary_failures=1 primary_ge200=0 primary_ge200_pct=0.0
ctrl_avg_ms=48.3 ctrl_max_ms=50 ctrl_failures=0 ctrl_ge200=0 ctrl_ge200_pct=0.0
domain=one.one.one.one upstream=primary samples=3 avg_ms=21.0 max_ms=30 failures=1 ge200=0 ge200_pct=0.0
domain=www.msftconnecttest.com upstream=primary samples=3 avg_ms=607.0 max_ms=1200 failures=2 ge200=1 ge200_pct=33.3
domain=www.google.com upstream=primary samples=3 avg_ms=467.5 max_ms=900 failures=1 ge200=1 ge200_pct=33.3
domain=www.youtube.com upstream=primary samples=3 avg_ms=28.0 max_ms=28 failures=1 ge200=0 ge200_pct=0.0
domain=one.one.one.one upstream=ctrl samples=3 avg_ms=48.3 max_ms=50 failures=0 ge200=0 ge200_pct=0.0
domain=www.msftconnecttest.com upstream=ctrl samples=3 avg_ms=56.7 max_ms=60 failures=0 ge200=0 ge200_pct=0.0
domain=www.google.com upstream=ctrl samples=3 avg_ms=52.5 max_ms=55 failures=1 ge200=0 ge200_pct=0.0
domain=www.youtube.com upstream=ctrl samples=3 avg_ms=61.7 max_ms=65 failures=0 ge200=0 ge200_pct=0.0
```

定义（与 docs/56 的 200ms 口径对齐）：

| 字段 | 口径 |
| :--- | :--- |
| 首行 `samples` / `span_s` | 有效数据**行数** / 最后 ts − 最早 ts；只跳过表头、空行、非 epoch 开头或列数不足的行 |
| 首行 `primary=` / `ctrl=` | 该列**最后一个非 `-` 原值**（可能只是 dns.up 原值而实际跳过，如 `127.0.0.1`）；看 `samples` 判断是否真有样本 |
| `primary_*` | **base 域名在 primary 上**（第 3/4 列）的汇总；`ctrl_*` 是 base 在 ctrl 上（第 7/8 列）的汇总 |
| 域名行 `samples` | 该域名该 upstream 的**有效探测数**：有数值 ms **或** rc 非 `-`；`-/-` 跳过不计 |
| `avg_ms` / `max_ms` | 只对**数值 ms** 求平均 / 最大值（没有数值 ms 时 avg=0.0 / max=0） |
| `failures` | rc 为数值且 ≠0 的探测数（rc=`-` 不计） |
| `ge200` / `ge200_pct` | **数值 ms ≥ 200** 的次数（**含 rc≠0 但仍有 rtt_ms 的超时样本**，同 docs/56 的 awk 口径） / `ge200 / samples × 100`（保留 1 位）；**分母含失败样本** |
| base 域名行 | 由 `DNS_PROBE_NAME`/config 决定；没有 primary（或 ctrl）base 样本时不输出那一组 base 行 |
| `domain=... upstream=primary` | 先按首次出现顺序输出全部 primary 域名，再输出全部 ctrl 域名；顺序 = base、extras 出现顺序 |

- 与 `dns-rtt.sh report` 一样：`avg` 会把“有 ms 的失败探测”（如 1000ms/rc=1）算进去；要看**成功样本**
  的延迟，可先过滤 `rc==0` 再自己算（report 不篡改原始样本）。
- 退出码：文件不存在 → stderr `dns-rtt-direct report: no TSV`、rc=1；无有效行 → `no samples`、rc=1；否则 rc=0。
- 注意：report 的 base 行用**当前** `DNS_PROBE_NAME`/config 命名；若采样期间改过 base 名，请用当时 env 跑 report
  （与 `dns-rtt.sh report` 同一注意点）。

---

## 5. 用法与环境变量

```sh
sh tools/dns-rtt-direct.sh start [interval]   # 后台启动，默认 30s；pidfile /data/local/tmp/ah_dns_rtt_direct.pid
sh tools/dns-rtt-direct.sh status            # running pid / file / samples / last
sh tools/dns-rtt-direct.sh stop              # TERM→(0.3s)→KILL；只删自己的 pidfile；二次 stop 幂等
sh tools/dns-rtt-direct.sh sample            # 打印一行 TSV（不写文件；不需要先 start）
sh tools/dns-rtt-direct.sh run [interval]    # 前台循环（service.sh 最终起的就是它）
sh tools/dns-rtt-direct.sh report [FILE]     # 不传 FILE 用 $DNS_RTT_DIRECT_OUT
sh tools/dns-rtt-direct.sh --help
```

| env | 默认 | 说明 |
| :--- | :--- | :--- |
| `AH_NET_DIR` | `/data/local/tmp/ah_net` | 读 `$AH_NET_DIR/dns.up`，默认写 `$AH_NET_DIR/dns-rtt-direct.tsv` |
| `AH_NETD_BIN` | `$MODDIR/bin/ah-netd` | `dnsprobe` 所在二进制 |
| `DNS_RTT_CONF` | `$MODDIR/config.conf` | 只读 `DNS_PROBE_NAME`；缺失则回默认 |
| `DNS_RTT_DIRECT_OUT` | `$AH_NET_DIR/dns-rtt-direct.tsv` | 输出 TSV；`sample` 不写它 |
| `DNS_RTT_DIRECT_PIDFILE` | `/data/local/tmp/ah_dns_rtt_direct.pid` | pidfile；`start/stop/status` 共用 |
| `DNS_RTT_DIRECT_CTRL` | `223.5.5.5` | 对照目标；空 / `-` 关闭；非 IP 视为关闭 |
| `DNS_PROBE_NAME` | config → `one.one.one.one` | base 域名 |
| `DNS_RTT_NAMES` | 未设置=3 个默认 | 空格/逗号分隔；空 / `-` 关闭；过滤 base、重复、非法名 |
| `DNS_RTT_DIRECT_INTERVAL` | `30` | 仅 `start`/`run` 未显式给 interval 时生效 |

- **start 幂等**：pidfile 中的 pid 活着且 `/proc/<pid>/cmdline` 含 `dns-rtt-direct.sh` → 打印
  `dns-rtt-direct already running pid=...`，不再起第二个；否则清理 stale pidfile 后启动。
- **stop 幂等**：pid 不存在 / 非本脚本 → 打印 `not running`（或 `stale pidfile`）并清 pidfile，不杀别的进程；
  二次 stop rc=0。
- **容错**：`dns.up` 缺失/空白/回环/非法、`ah-netd` 缺失、单次探测失败、TSV 为空/有垃圾行/缺文件、pidfile 为死 pid
  或别的进程 pid —— 都有测试覆盖（见 §8）。采样循环本身不会因为一次探测失败而退出；`run` 落盘失败只影响该行。
- 单次探测用 `2>&1 >/dev/null` 捕获 dnsprobe 的 stderr（`rtt_ms=`），stdout 的 A 记录丢弃；`sample` 正常只输出一行 TSV，
  探测失败也输出 9 列（ms/rc 记录失败）。
- 无 `… | grep -q` 提前退出管道：`/proc/<pid>/cmdline` 判定用 `case "$(tr … )"`；`rtt_ms=` 用
  `sed -n 's/^rtt_ms=…/p'` 读出全部匹配、再在 shell 里取首段（无早退读端）；`report` 全在 awk；`docs/24` 的 smoke 管道门禁不受影响。
  （新脚本也没有 `| grep -m` / `| head`。）

---

## 6. `service.sh` 自启

在 `dns-rtt.sh start 30` 之后、`exec supervisor.sh run` 之前、boot 等待（`sys.boot_completed` + `sleep 20`）
之后加 1 行（+2 行注释、1 空行，共 +4 行）：

```sh
# 1.95：直连主上游 RTT 采样（绕过 5353 缓存，223 对照，30s 一行，写 ah_net/dns-rtt-direct.tsv；
# 与 dns-rtt 并行，量化“上游慢查询率”，见 docs/58）。同样后台启动，不阻塞 boot。
[ -f "$MODDIR/tools/dns-rtt-direct.sh" ] && sh "$MODDIR/tools/dns-rtt-direct.sh" start 30 >/dev/null 2>&1 &
```

- 与 `dns-rtt`/`soak` 同款：**后台 `&`** + 重定向 `/dev/null`，`start` 的 ≤6s 等待发生在子 shell 里，
  不阻塞 boot，也不在 supervisor 里多加一个被看护进程；
- 文件缺失时 `[ -f … ]` 直接跳过（旧部署/回退安全）；
- 开机时旧 pidfile 若还在，`start` 会核对 `/proc/<pid>/cmdline`：死 pid / 非本脚本 → 重新启动，不误判；
- `stop` 由脚本自身清理 pidfile（`trap` 仅在 pidfile 仍等于自己 `$$` 时删除，避免误删新实例的 pidfile）；TSV 保留；
- `service.sh` 未增加任何前台等待；本轮只改这 4 行（`sh -n service.sh` rc=0）。

---

## 7. 与现有采样/事件的关联分析（lead 做）

数据源：
- `/data/local/tmp/ah_net/dns-rtt-direct.tsv`（本脚本，直连 primary + 223 ctrl）
- `/data/local/tmp/ah_net/dns-rtt.tsv`（现有，经 5353；extras 只在 cache miss 见上游慢）
- `/data/local/tmp/ah_state/events-2026-12-19.jsonl`（`dns_stopped_watch` 事件）

建议步骤：

1. **先看按域名汇总**：`sh tools/dns-rtt-direct.sh report` 对比 `upstream=primary` 与 `upstream=ctrl`
   的 `ge200_pct` / `failures` / `avg_ms`。若 primary 的 msft/google/youtube 有 ≥200ms 而 ctrl 同域名没有
   （223 手动一直是 49–87ms），就是“主上游/到主上游路径对该域名慢”的直接证据；若 ctrl 也慢 → 是本地网络/蜂窝侧。
2. **与 S-hang 事件对齐**（与 docs/56 §2.2 同法：事件前 45s 内最近一条样本）：
   ```sh
   E=/data/local/tmp/ah_state/events-2026-12-19.jsonl
   DR=/data/local/tmp/ah_net/dns-rtt-direct.tsv
   grep '"event":"dns_stopped_watch"' "$E" | grep 'recvq=' \
     | sed -n 's/.*"ts":\([0-9]*\).*/\1/p' | while read ts; do
       awk -F'\t' -v t="$ts" 'NR>1 && $1 ~ /^[0-9]+$/ && $1<=t && $1>=t-45 {last=$0}
         END { if (last=="") print t "\tMISS"; else print t "\t" last }' "$DR"
     done
   ```
   对每条输出行看：primary `base_ms` / extras 中任一 ms≥200 或 rc≠0（尤其 1/124）；统计
   “前一样本 primary 任一域名 ≥200ms 的事件数 / 可对拍事件数”，与 docs/56 的 9/19（dns-rtt extras）对拍。
3. **每样本任一 primary 域名 ≥200ms 的占比**（快速看整体）：
   ```sh
   awk -F'\t' 'NR>1 && $1 ~ /^[0-9]+$/ {
     n++; s=($3 ~ /^[0-9]+$/ && $3+0>=200);
     if($5!=""){m=split($5,a,";"); for(i=1;i<=m;i++){split(a[i],b,"="); split(b[2],c,"/");
       if(c[1] ~ /^[0-9]+$/ && c[1]+0>=200) s=1}}
     if(s) k++
   } END {printf "rows=%d any_primary_ge200=%d (%.1f%%)\n", n, k+0, (n?k/n*100:0)}' \
     /data/local/tmp/ah_net/dns-rtt-direct.tsv
   ```
4. **direct vs dns-rtt 同时刻对拍**：两者 `ts` 独立（不一定同秒），各取事件前 45s 最近一条或按最近 ts 配对：
   - direct 慢 + dns-rtt extras 正常 → 上游慢但 dnsmasq **cache 命中**（docs/56 解释的直接证据）；
   - dns-rtt extras 慢 + direct 正常 → 可能是 cache miss 时段的其它查询/时序差，需谨慎；
   - 两者都慢 → 上游/到上游路径整体问题，而非单域名；
   - 两者都正常但 S-hang → 30s 采样没抓到，或慢的是未采样域名/查询类型（CNAME/AAAA/TXT）、查询突发、Recv-Q=0 静默挂死仍另说。
5. 只有积累 ≥2h、最好覆盖 1 次自然 S-hang/force 测试后，再按上述口径下结论；不要把单次 568ms 当稳定比例。

---

## 8. 验证（离线，未真机）

本轮在本机（Windows MSYS `sh` = bash 5.3；另用 Git `dash` 交叉跑）：
**不 SSH、不跑全量、不 commit**。

| 检查 | 结果 |
| :--- | :--- |
| `sh tests/test_dns_rtt_direct.sh` | **171 通过 / 0 失败**（默认 PATH；自带 toolbin） |
| `dash tests/test_dns_rtt_direct.sh`（Git usr/bin 在 PATH） | **171 通过 / 0 失败** |
| `sh tests/test_dns_rtt.sh`（同一 shell，Git usr/bin 在 PATH） | **73 通过 / 0 失败**（既有测试未改） |
| `sh tests/test_soak.sh`（service.sh 回归，soak 未改） | **44 通过 / 0 失败** |
| `sh tests/test_netd.sh` | 167 通过 / 0 失败（未改 `ahnetd`；工作树有其他并行改动，仅作参考） |
| `sh -n tools/dns-rtt-direct.sh` / `service.sh` / `tests/test_dns_rtt_direct.sh` | 全部 rc=0 |
| 管道门禁（同 `smoke.sh` 正则） | 新脚本 0 处 `… | grep -q`；`service.sh` 0 处；新脚本也无 `| grep -m` / `| head` |
| `service.sh` 自启静态断言 | 含 `dns-rtt-direct.sh" start 30 >/dev/null 2>&1 &`，在 boot 等待之后、`exec supervisor` 之前；`dns-rtt` 自启仍在 |

> Windows 环境说明：默认 PATH 里 `timeout` 命中 `C:\Windows\System32\timeout.exe`、没有 `sleep`/`chmod`，
> 所以直接跑 `test_dns_rtt.sh` 会在 fake 调用处失败（既有环境问题，非本轮回归）；把它所需的
> `C:\Program Files\Git\usr\bin` 放到 PATH 前即可 73/0。**新测试自带** `timeout` 包装 + `chmod`/`sleep`
> 最小 toolbin，因此默认 PATH 直接跑也 171/0。未跑 `tools/smoke.sh --live` / 全量测试。

新测试覆盖（`tests/test_dns_rtt_direct.sh`，11 组）：
1. 静态/用法：`sh -n`、help、`--server/--port 53/--timeout 1s/--rtt`、默认 3 域名、`usable_ip`/`127.*`、
   `ge200` 字段、无 `grep -q` 管道、service 自启位置/文件存在/顺序；
2. fake `ah-netd` 记录**完整参数**；配置/`dns.up`;
3. 默认 sample：9 列、primary=`dns.up`、extras、223 对照、8 次探测、先 base、无 5353/192.168.1.1、`sample` 不写文件；
4. `DNS_RTT_NAMES`：逗号/空格、去重、过滤 base/非法名、空/`-` 关闭（primary 与 ctrl 同步）；
5. base：`DNS_PROBE_NAME` env、config、缺失 config 回默认、extras 自动过滤 base；
6. 对照：空/`-` 关闭、自定义目标、同 IP 不重复探、主失败 `999/1` 仍记录、缺 `ah-netd` → `-/127` 且 9 列；
7. `dns.up` 缺失 / `127.0.0.1` / 空白 / `garbage/ip` / 全跳过（不探 primary、仍探对照；`127.0.0.1` 保留原值不探测）；
8. `sample → report` 端到端（fast/lag/slow；900/777/999ms；rc1；ge200=1/100%）；
9. report 统计：5 行合成数据，base avg 66.0/max 202/failures 1/ge200 1=20.0%；msft 357.5/1200/2/2=40.0%；
   google 288.5/900/1/1=20.0%；youtube 85.3/200/2/1=20.0%；ctrl 50.4→56.0/52.5/96.5、youtube ctrl 201ms；
   **200 计入、199 不计入**；失败样本进 `samples` 与 ge200 分母；
10. report 边界：跳过行（primary 全 `-`、对照同 IP 不输出 ctrl 行）、只有 header / 全垃圾行 / 缺文件 → rc=1、未知子命令 rc≠0；
11. start/status/二次 start 幂等/stop/二次 stop/死 pid stale/pid 被复用不误杀/pidfile 清理、TSV 保留、
    `report` 无参读 `DNS_RTT_DIRECT_OUT`。

---

## 9. 真机验证建议（lead 做；本轮未 SSH）

1. **部署**（不改 `module.prop`/版本）：把 `tools/dns-rtt-direct.sh`、更新后的 `service.sh` 同步到
   `/data/adb/modules/auto_hotspot/`（可选同步 `tests/test_dns_rtt_direct.sh`、`docs/58`）。
   如发布链路检查可执行位：`chmod 755 tools/dns-rtt-direct.sh`（service 用 `sh …` 调用，非必须）。
2. **离线/真机语法**：`sh -n tools/dns-rtt-direct.sh service.sh tests/test_dns_rtt_direct.sh`。
3. **先手工 sample（不启动后台）**：
   ```sh
   cat /data/local/tmp/ah_net/dns.up                          # 期望 198.19.255.254（或当前主上游）
   sh tools/dns-rtt-direct.sh sample | awk -F'\t' '{print NF; print $0}'
   ```
   期望：9 列；`$2=198.19.255.254`、`$6=223.5.5.5`；base 约 20ms、ctrl base 约 45–60ms；
   某域名可能偶发 >200ms 或 `-/rc`；**不应**出现 5353 / 192.168.1.1。
4. **启动 + 观察 2–3 个周期**：
   ```sh
   sh tools/dns-rtt-direct.sh start 30
   sh tools/dns-rtt-direct.sh status
   # 等 ~65s
   tail -n 3 /data/local/tmp/ah_net/dns-rtt-direct.tsv
   sh tools/dns-rtt-direct.sh report
   ```
   检查 `/data/local/tmp/ah_dns_rtt_direct.pid`、`/data/local/tmp/ah_net/dns-rtt-direct.tsv`
   （header + 行数增长、ts 递增）；`sh tools/dns-rtt.sh status` 仍 running，`dns-rtt.tsv` 仍在长且列未变。
   此时两份 TSV 并行；`report` 的 ctrl 应普遍低延迟、primary 偶发慢/失败。
5. **reboot 验证自启**（可选但推荐）：重启后等 `sys.boot_completed=1` + ≥25s，确认：
   `cat /data/local/tmp/ah_dns_rtt_direct.pid` 有活 pid、`status` running、TSV 继续追加、
   `dns-rtt.sh status`/`soak.sh status` 也正常；观察开机是否有额外延迟（新增只是后台 `&`，无前台等待）。
6. **积累数据后关联**（见 §7）：至少 2–4h 或跨 1 次自然 S-hang；先 `report` 对比 primary/ctrl 的
   `ge200_pct`，再按事件前 45s 最近样本对拍，并与 `dns-rtt.tsv` extras 同时刻对照。
7. **回退**：`sh tools/dns-rtt-direct.sh stop`；删除 `service.sh` 中新增的 2 行注释 + 1 行启动；
   删除 `tools/dns-rtt-direct.sh`（可选删 TSV）。`dns-rtt.tsv`、dnsmasq、5353 全程未受影响，无需回滚其它文件。

---

## 10. 风险 / 限制（诚实清单）

1. **未真机跑过**：本轮全部离线 fake；真机 `dns.up` 直连可达性/延迟以 docs/56 20:37 手工表为预期，但未自动验证。
   `dns.up` 为空/`127.0.0.1` 时 primary 自动跳过（对照仍采），此时 primary 列可能显示 `-`/原值而 `- -`。
2. **上游缓存仍在**：绕过了 5353/dnsmasq 缓存，但**绕不过 VPN 上游解析器自己的缓存**；同一组 3 域名每 30s 重复查，
   很可能多数命中上游缓存。docs/56 的 568ms 正是**冷查询**；所以本采样得到的 `ge200_pct` 是上游慢查询率的
   **下界/采样瞬时值**，不是“所有客户端查询”的慢率。要更接近冷查询需轮换域名/在事件时立刻查，未做。
3. **30s 粒度 + 顺序探测**：采样是一个瞬时 burst（先 primary 后 ctrl，单样本内串行）；慢查询可能发生在两次采样之间；
   8 次探测在超时情况下会把周期拉长（最坏单探 3s×8=24s + sleep 30s），30s 不是硬实时。可能漏掉短时尖峰；
   无法替代查询级日志/抓包（docs/56 §4 的缺口仍在）。
4. **223 只是延迟对照**：UDP 53 可能被运营商拦截/投毒/限速；223 答案内容不记录（只记 ms/rc），不用于 DNS 正确性/DNSSEC；
   只作“同域名另一个上游的延迟基线”。`VPN_SHARE_DNS_FALLBACK` 自定义时本脚本仍固定 223（`DNS_RTT_DIRECT_CTRL` 可改）。
5. **额外开销**：默认 8 次/30s（原 dns-rtt 是 5 次/30s），dnsprobe 是短命 Go 进程，负载/流量很小；但 S-hang 时
   load 本就 ~9–10，属额外观察成本；**不是**缓解/force_fb 改动。若担心可 `DNS_RTT_NAMES=` 或 `DNS_RTT_DIRECT_CTRL=` 减半。
6. **存储**：默认 3 extras 时约 230–250 字节/行，约 0.65–0.7MB/天（~20MB/30 天）；本脚本**不自动轮转**（同 dns-rtt/soak），
   需手动截断/归档（`stop` 后清或 `: > file`，再 `start`）；先确认没有别的采集在依赖旧文件再清。
7. **dns.up 值语义**：回环/非法值保留原值但不探（便于发现上游配置异常）；`report` 的 `primary=` 可能是这个原值，
   要结合 `samples`/summary 看。`primary == ctrl` 时 ctrl 不重复探（fail-open 期间没有独立 223 对照，report ctrl 为 0 样本）。
8. **失败样本进入 avg/ge200**：与 docs/56 的 awk 口径一致（`rtt_ms=1000, rc=1` 算 200ms+ 且进 samples 分母）；
   若需“成功样本延迟”，请过滤 `rc==0` 后重算。`failures` 独立可看。
9. **仅 base 的 A 查询**：`dnsprobe` 默认 A/IN、UDP、无 EDNS（`--tcp` 未用）；不覆盖 AAAA/CNAME/TXT、TCP fallback、DNSSEC 等；
   与 dns-rtt 的观测能力相同，只是换了直连目标。
10. **未做的关联/告警**：不写 events、不改 `dns_watch_context`、不触发 force_fb、不改 WebUI/流量页面、不自动分析；
    关联脚本只在本文档提供（lead 在真机取数后跑）。未更新 `docs/README.md` 索引（不在写范围，lead 可补一行）。
11. **`status` 的 samples 是行数**：`awk 'NR>1 && $1!=""'` 统计非空首列（含潜在垃圾行）；与 report 的“有效行”口径略有差别，
    只作快速看进度；正式统计用 `report`。
12. **`timeout` 依赖**：同 dns-rtt 用 `timeout 3` 保护；若设备无 `timeout` → rc=127、ms=`-` 被记录（不会崩，但全是失败）；
    Android toybox 一般有。`awk`/`sed`/`tr` 依赖同现有 dns-rtt report。

---

## 11. 变更文件

| 文件 | 变更 |
| :--- | :--- |
| `tools/dns-rtt-direct.sh` | **新增**：直连 primary + 223 对照采样器（start/stop/status/sample/run/report；9 列 TSV；`ge200/ge200_pct`；无 `grep -q` 管道；pidfile `/data/local/tmp/ah_dns_rtt_direct.pid`） |
| `service.sh` | +4 行：`dns-rtt` 自启之后、`exec supervisor` 之前，后台 `dns-rtt-direct.sh start 30`（文件存在才启） |
| `tests/test_dns_rtt_direct.sh` | **新增**：离线 fake `ah-netd` 测试 11 组，171 断言 |
| `docs/58-rtt-direct-upstream.md` | **新增**：本文档 |

未改：`tools/dns-rtt.sh`、`tests/test_dns_rtt.sh`、`tools/smoke.sh`、`tools/soak.sh`、`tests/test_soak.sh`、
`src/**`、`module.prop`、manifest/webui/clients/netctl/diy/dhcpdns/dns-report。

---

## lead 集成后记（1.95）

- 设备 21:57 `dns-rtt-direct.sh start 30` pid 12746；首样本：
  `ts=1797688626 primary=198.19.255.254 base=20/0 extras msft=21/0 google=21/0 youtube=20/0 ctrl=223.5.5.5 ctrl_base=54/0 ctrl_extras 51/55/51`（9 列）。
- 21:59 6 样本 report：`primary_avg=20.3 max=21 failures=0 ge200=0`；**primary msft avg=76.8 max=358 ge200=1 (16.7%)**（1797688717 样本 msft=358/0，同时 ctrl=53/0；base=21）→ 直连上游（绕过 5353 缓存）首样本即捕获到 msft 358ms 尖峰，与 docs/56 的 568/718ms 同向；ctrl 各域名 0 ge200（ctrl msft avg 54 max 63）。
- 与 `dns-rtt.tsv`（经 5353，缓存命中时 20ms）并行；`dns-rtt`/soak 仍正常；service.sh 已加自启行（下次开机）；本次手动 start。
- 测试：`test_dns_rtt_direct` 171/0、`test_dns_rtt` 73/0、`test_soak` 44/0；`dns-rtt-direct` 无 `grep -q` 管道。
- 待 2–4h 数据后按 docs §7 与 `dns_stopped_watch` 对齐；TSV 不自动轮转（需注意）。
- **force_fb 期间行为（22:04–22:06）**：22:00:37 + 22:03:21 两次自然 S-hang 触发 force_fb 223.5.5.5；`dns-rtt-direct` 的 `primary` 列随 `dns.up` 变为 `223.5.5.5`（`primary=ctrl=223.5.5.5`，ctrl 列因同 IP 记 `-`/`-`），采样值 46–58ms / extras 49–66ms；22:05:42 TTL 回主后 `primary=198.19.255.254`、extras 19/20/20。说明直连采样能跟随 failover，且 force_fb 期间三域名全 ~50–66ms。
- **22:06 18 样本 report（直连绕过 5353 缓存）**：
  `primary_avg=26.8 max=61 failures=0 ge200=0`；`ctrl_avg=53.4 max=67 ge200=0`；
  **primary msft avg=204.4 max=1000 failures=1 ge200=6 (33.3%)**、google avg=42.6 max=310 ge200=1 (5.6%)、youtube avg=26.1 max=60 ge200=0、base avg=26.8 max=61 ge200=0；
  ctrl 全部 0 ge200（avg 53–56ms）。最后样本 `ts=1797689148 primary=198.19.255.254 base=21 msft=659 google=310 youtube=20 ctrl=223.5.5.5 base=51 msft=58 google=43 youtube=46`。
  → **主上游 198.19.255.254 对 msft/google 选择性慢（最高 1s），base 与 223 对照正常**；与 docs/57 的客户端 query tail（msftconnecttest/immersivetranslate）互相印证。采样含 force_fb 片段，但对比 ctrl 同刻正常仍清楚。
- **1.96：tail 里出现的客户端域名直接对拍（23:03，手动 5 次/域名）**：
  - `config.immersivetranslate.com`：primary198 **331** / 21 / 21 / 20 / 6 ms；ctrl223 54/65/61/45/46；
  - `ai.immersivetranslate.com`：primary198 **351** / 7 / 10 / 12 / 2 ms；ctrl223 98/54/88/50/85；
  - `www.msftconnecttest.com`：primary198 1/18/14/1/10；ctrl223 56/56/54/48/61。
  → 客户端 query tail 的 **immersivetranslate 两个域名在主上游冷查询 331/351ms**（随后 7–21ms，上游缓存/已解析），223 对照 45–98ms。**S-hang 时出现的客户端查询确实对应主上游冷查询慢**，与 docs/57/61 对齐。
- **1.96 sampler 扩充**：`service.sh` 给 `dns-rtt` / `dns-rtt-direct` 的默认 `DNS_RTT_NAMES` 追加 `config.immersivetranslate.com ai.immersivetranslate.com`（共 5 域名；可用环境变量覆盖）；设备 23:06 以 5 域名重启（`dns-rtt` pid 11859、`dns-rtt-direct` pid 12316），TSV extras 5 项。
