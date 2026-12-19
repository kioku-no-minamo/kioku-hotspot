# 47. 旧账审计：dnsmasq 缓存/TTL 可观测性 + witness / CI Ubuntu / VPN fail-open 投毒取舍（2026-12-19）

> [← 返回文档索引](README.md) · [← 44 NETMON_DNS=0 实测与 gating 修复](44-netmon-dns0-2026-12-19.md) · [← 42 strict-order 慢主上游实验室](42-strict-order-lab-2026-12-19.md) · [← 40 S-hang 突发调查](40-shang-burst-2026-12-19.md)
>
> 目标版本 **1.92**（旧账收敛；`module.prop` 本轮**未改**，仓库里仍写 1.91）。本轮写范围只有三个文件：
> `tools/dns-report.sh`、新 `tests/test_cache_metrics.sh`、本文 `docs/47-cache-witness-vpn-audit.md`。
> **未**改 `src/ahnetd`、`stabilityd`、`dns-rtt`、`netmon`、`clients/diy`、`api.sh`、WebUI、`module.prop`、
> README / HANDOFF / docs 索引；**未** SSH 设备；**未** commit；**未**跑全量。用户 13:02 关闭
> `PROXY_KEEPALIVE`/`PROXY_RESTART` 的决定**保持**，`PROXY_RESTART_ON_STALE=0` 未改。
>
> 结论先说：
> - **缓存/TTL**：缓存侧做成了可验证代码——`dns-report.sh` 新增 8 个 KV（原 21 → 29，全部追加在末尾）；
>   命中率是「日志行级」近似；**实际 TTL 仍不可观测**（`--log-queries` 不打印 TTL、2.93 无 `--log-time`），
>   `dns_cache_ttl` 只是 cmdline 的 `--max-cache-ttl` 配置上界。
> - **witness**：是「回滚/篡改留痕」，**不是防 root 篡改**；双 witness 被删后启动 verify 仍会按当前 manifest
>   重建基线（TOFU），也没有周期性运行期复核。可行改进见 §2.4，本轮不改代码。
> - **CI Ubuntu**：GitHub 上**没跑**（远端 `main` 停在 2026-12-16，落后当前 HEAD 18 个提交；`gh run list` 为空）。
>   本轮 WSL Ubuntu **可以启动**（与「WSL 挂起/无 Ubuntu」的旧说法不同），已补跑 shell 语法、两个目标测试和
>   offline smoke；但**三 job 全量仍未跑**，三处 CI 注释已与树不一致（§3）。
> - **VPN fail-open/投毒**：`strict-order` 主优先、`force_fb` 120s、fail-open 期间主上游切 223.5.5.5、
>   CN 分流 185 域始终直连 223，且探针只验 `one.one.one.one`。这是可用性优先的已知取舍；本轮**未改**配置/代码。

---

## 0. 总览

| 旧账 | 本轮结果 | 证据 |
| :--- | :--- | :--- |
| **dnsmasq 缓存/TTL 可观测性** | **做**：`tools/dns-report.sh` 追加 8 个缓存 KV（原 21 → 29）；新 `tests/test_cache_metrics.sh` | `test_cache_metrics` **119/0**、`test_observability` **219/0**（本机 + WSL Ubuntu/dash 各一遍）；§1 |
| **witness 局限** | **审计**（不改代码）：双 witness + service.d 守卫 + 启动 verify 能对「回滚/无意识篡改」留痕；root 可改/删全部；双清后 TOFU 重建基线；无周期复核 | §2；`tools/manifest.sh`、`conf/service.d/99-auto-hotspot-integrity.sh`、`customize.sh`、`service.sh` |
| **CI Ubuntu 全量** | **未跑全量 / 未推送**：远端 `main` 停在 12-16，18 commits 未推，`gh run list` 为空；WSL 本轮可启动，补跑 shell 语法（当时 95 文件）、2 个目标测试、offline smoke（124/2，仅允许的 2 项） | §3；三 job 与注释：shell 文件数/断言数、Go 测试数、webui 113 键 |
| **VPN fail-open / 223.5.5.5 投毒** | **审计**（不改配置）：主通时只走主；`force_fb` 120s；fail-open 持续期主上游=223；CN 185 域直连 223；probe 只验一个域名 | §4；用户 13:02 关闭的保活/重拉保持 off |

---

## 1. dnsmasq 缓存/TTL 可观测性（1.92 实现）

### 1.1 改了哪些文件

1. `tools/dns-report.sh`
   - 新增 `cache_scan()`：一次 `awk` 扫描 `$DNS_NET_DIR/dns.log`（`AH_NET_DIR` 作为别名兜底），统计 query/cached/forwarded + 启动行 `cachesize`。
   - 从运行中 dnsmasq 的 cmdline 解析 `--cache-size`、`--max-cache-ttl`、`--min-cache-ttl`（`--opt=V` 与 `--opt V` 两种写法）。
   - 输出在原有 21 个 KV 之后**追加** 8 个 KV；原有键/顺序/值不变；仍只读、缺输入给 0、始终 `exit 0`。
   - 头部注释写明口径与边界（`缓存指标口径` 段）。
2. 新 `tests/test_cache_metrics.sh`（119 条断言）
   - 旧格式 `dnsmasq:`、新格式 `dnsmasq[pid]:`、cmdline 优先/回退、空格参数、空日志/缺日志/缺目录、
     `AH_NET_DIR` 别名、syslog 前缀/无前缀容错/忽略行、命中率舍入与 100 边界、`api.sh dnshealth` 透传、
     `api.sh stability` 兼容、静态口径与 `sh -n`。
3. 本文。

**没改**：`netmon.sh`（`tick_dns` 原有 dns.tsv 解析不动）、`api.sh`、`status.sh`、WebUI、Go、schema。

### 1.2 新增 KV 与口径

原有 21 键（`dns_pid` … `dns_watchdog_last`）不动；新增 8 键（总数 29，`rkv` 行数可核对）：

| 键 | 含义 | 口径 / 来源 | 缺失/默认 |
| :--- | :--- | :--- | --: |
| `dns_cache_queries` | 客户端查询行数（**所有** `query[...]` 类型：A/AAAA/HTTPS/PTR…） | `dns.log` 中 `query[<type>] ...` 行数 | 0 |
| `dns_cache_queries_a` | 仅 `query[A]` 行数（与 [docs/40](40-shang-burst-2026-12-19.md) 的查询量口径一致，便于对旧数字） | `dns.log` 中 `query[A] ...` 行数 | 0 |
| `dns_cache_cached` | 缓存直接应答的**记录行**数 | `dns.log` 中 `cached <name> is ...` 行数（含 `<CNAME>`/`<NXDOMAIN>` 行） | 0 |
| `dns_cache_forwarded` | 向上游转发的**尝试行**数 | `dns.log` 中 `forwarded <name> to ...` 行数 | 0 |
| `dns_cache_hit_pct` | 粗略缓存命中率（百分比整数） | `round(100 * cached / (cached + forwarded))`；分母 0 → 0；**日志行级近似**，见 §1.3 | 0 |
| `dns_cache_size` | 当前实例的 cache size | 运行 cmdline 的 `--cache-size=N`（或 `--cache-size N`）；cmdline 不可得/没写该参数时回退启动行 `started, ... cachesize N`；都没有 → 0（未知） | 0 |
| `dns_cache_ttl` | 缓存 TTL 的**配置上限**（不是实测 TTL） | 运行 cmdline 的 `--max-cache-ttl=N`；未配置 → 0 | 0 |
| `dns_cache_min_ttl` | 缓存 TTL 的**配置下限** | 运行 cmdline 的 `--min-cache-ttl=N`；未配置 → 0 | 0 |

设备上 `netmon.sh` 的 `dns_build_args()` 固定传 `--cache-size=1000 --log-queries`（并**不**传
`--max-cache-ttl`/`--min-cache-ttl`），所以正常设备快照预期是：

```text
dns_cache_size=1000
dns_cache_ttl=0
dns_cache_min_ttl=0
```

`dns_cache_size=0` 有两种可能：cmdline/启动行都读不到（未知），或显式 `--cache-size=0`（禁用缓存）；netmon 总是传
1000，所以设备上 0 基本只表示「读不到」。启动行例子来自真实日志与 docs/34：`started, version 2.93 cachesize 1000`。

### 1.3 命中率口径（为什么是近似值）

- 定义：`dns_cache_hit_pct = round(100 * cached / (cached + forwarded))`，四舍五入整数；`cached+forwarded=0` → 0。
  例：`cached=3, forwarded=3` → 50；`cached=2, forwarded=1` → 67；`cached=1, forwarded=2` → 33；
  只有 cached → 100；只有 forwarded → 0。
- **不是严格查询级命中率**，原因（dnsmasq 日志本身限制）：
  1. 一次查询可能命中多条缓存记录（多 A / CNAME 链 / 多 RR）→ `cached` 行数 > 命中查询数；
  2. 一次 miss 可能重试、或 strict-order 下试多个上游 → `forwarded` 行数 > miss 查询数；
  3. 日志行没有可用于配对的查询 ID（netmon 只传 `--log-queries`），并发/重复查询无法一一配对；
  4. `query[A]` 与 `reply/cached/forwarded` 行不是一对一（CNAME、NODATA、本地 hosts 等）。
- 因此 `dns_cache_queries` 只用于看查询量，**不参与**命中率分母；`dns_cache_hit_pct` 只用于趋势/排障对比，
  不要当精确 SLA。需要精确口径只能抓包或改 dnsmasq 日志格式（未做）。
- 一起看更有意义：`dns_cache_queries` 看客户端压力；`cached/forwarded` 看上游负载；`hit_pct` 看缓存效果趋势。

### 1.4 缓存大小与 TTL：能观测到哪一步

- **cache size**：netmon 启动参数固定 `--cache-size=1000`（`dns_build_args`），可以从运行中 cmdline 读到；
  进程不在时用 `dns.log` 启动行 `cachesize N` 兜底。二者都有时 **cmdline 优先**（测试断言 1000 压过启动行 150）。
- **TTL**：本轮只能给出**配置的上下限**（`--max-cache-ttl` / `--min-cache-ttl`，dnsmasq 支持；`strings bin/dnsmasq`
  可见这两个选项名）。netmon 目前两个都不传 → 设备值为 0（未配置）。
- **实际每条记录的 TTL / 剩余 TTL / 到期时间不可观测**：
  - `dnsmasq --log-queries` 的 `cached ... is ...` / `reply ... is ...` 行不带 TTL，也不带时间戳；
  - 内置 dnsmasq 2.93 **没有 `--log-time`**（[docs/41](41-rtt-soak-cpu-2026-12-19.md) 已核，`strings bin/dnsmasq` 中也无
    `log-time`）；因此不能把日志行与 `dns_probe_fail`/S-hang 对齐；
  - 没有 cache 驱逐/占用/命中次数字段的日志；`dns_cache_cached` 是「自当前实例启动以来从缓存答了几行」，
    不是缓存里现在有多少条；
  - 所以「dnsmasq 2.93 缓存/TTL」旧账只收敛了**缓存命中统计 + 配置上界**；**实际 TTL 仍不可观测**（如要，需抓包、
    改 dnsmasq 日志格式/补丁或换带 TTL 日志的版本——未做）。
- **时间窗口**：`dns_spawn()` 每次 `: > "$DNSLOG"` 截断日志；`tick_dns` 发现 `dns.log > 4MB` 会 `dns_restart`
    （也会截断）。所以 8 个指标是**当前 dnsmasq 实例、当前日志段**的计数，重启/超限即归零；没有时间分布/峰值。
    `dns_restarts_today/1h`、`dns_log_bytes` 等原有键可辅助判断是否刚重启。

### 1.5 解析规则与容错（`cache_scan`）

- 接受：`dnsmasq: <body>`、`dnsmasq[pid]: <body>`；也接受带 syslog 风格前缀（`... host dnsmasq[pid]: ...`）的同类行；
  以及无前缀但以 `query[`、`forwarded `、`cached `、`reply `、`started,` 开头的容错行。
- 忽略：`using nameserver ...`、`read /etc/hosts ...`、`started, ...` 只取 `cachesize` 兜底、`reply` 行（不作为
  cached/forwarded/query）、`not-dnsmasq: ...`/`garbage ...` 等非 dnsmasq 行；CRLF 的 `\r` 不影响首字段判定。
- `cached` / `forwarded` 要求至少 2 个字段（`cached x` 这种残缺行不算，`cached x is ...` 才算）；
  query 要求首字段 `query[` 开头、`]` 结尾。
- 启动行 `cachesize N` 取最后一次出现（当前日志一般只有一条）；cmdline 的 `--cache-size` 优先。
- `DNS_NET_DIR` 没设时依次回退 `AH_NET_DIR` → `/data/local/tmp/ah_net`（netmon/soak/dns-rtt 用 `AH_NET_DIR`；
  这样单独跑 dns-report 也读得到同一个目录）。
- 只读：除这一次 `awk` 扫描外无新增写/副作用；`dns_log_bytes` 仍用原 `wc -c`。

### 1.6 输出兼容 / 谁能看到新键

- `tools/dns-report.sh`：29 行 KV；原 21 行顺序/值不变；新 8 行追加在 `dns_watchdog_last` 之后。
- `webroot/api.sh dnshealth`：**原样透传** → 直接包含 8 个新键（测试断言整段等于 dns-report 输出）。
- `webroot/api.sh stability`：用 `DNS_REPORT_KEYS` 白名单过滤（`api.sh` 中 `do_dns_report | grep -E "^(${DNS_REPORT_KEYS})="`），
  白名单**未改** → 新键被过滤掉，**不进 stability、不进 WebUI**（现有 WebUI 忽略未知键，不破坏）。
- `tools/status.sh`：只打印它自己取的旧键，不变。
- 因此：`curl/sh api.sh dnshealth` 或直接 `sh tools/dns-report.sh` 可看到；WebUI 稳定卡**看不到**。若要在 WebUI
  展示，需要在 `api.sh` 白名单加 `dns_cache_*`，再改 `webui/src/app.js` + i18n + 重建 `webroot/assets`——**超出本轮
  写范围，未做**（见 §5）。

### 1.7 测试与验证（可复现）

| 检查 | 结果 |
| :--- | :--- |
| `sh tests/test_cache_metrics.sh`（本机 `sh` = GNU bash 5.3.15） | **119 通过, 0 失败** |
| `sh tests/test_observability.sh`（本机，含既有 219 条） | **219 通过, 0 失败**（原有键/顺序/api/status/WebUI 契约不破） |
| WSL Ubuntu 26.04 / `/bin/sh` = dash 0.5.12：上述两个测试 | **119/0** 与 **219/0** |
| CI shell job 的 `Shell syntax` 步骤在 WSL 复跑 | 95 个脚本（写本文时快照）全部 `sh -n`/`bash -n` 通过 |
| `sh tools/smoke.sh --root .` 在 WSL 复跑（CI offline smoke 同款） | **124 通过 / 2 失败**，恰好是缺 `/system/bin/iptables` 与 `/system/bin/ip`；`grep -q` 管道门禁 ✓；rc=1（符合 CI 预期） |
| `sh -n tools/dns-report.sh`、`sh -n tests/test_cache_metrics.sh` | rc 0 |

测试覆盖的关键断言：

- 旧格式（`dnsmasq:`，2.51 风格）：5 个 query（A/AAAA/HTTPS/PTR）→ `queries=5`、`queries_a=2`；3 条 cached、3 条 forwarded → hit 50；
  启动行 `cachesize 1000` → `size=1000`；无 cmdline → ttl/min=0；`dns_log_bytes`/`dns_pid`/`dns_engine`/`dns_tether`/`dns_alert` 不变；
  首行仍是 `dns_pid=0`、末行是 `dns_cache_min_ttl=0`，8 个新键各出现一次。
- 新格式（`dnsmasq[999]:`）+ cmdline `--cache-size=1000 --max-cache-ttl=600 --min-cache-ttl=30`：queries=4、queries_a=3、
  cached=2、forwarded=2、hit=50、size=1000（压过启动行 150）、ttl=600、min=30；引擎/strict/user 旧推断仍对。
- `--opt V` 空格写法（`--cache-size 777 --max-cache-ttl 900`）→ 777/900/0；cmdline 无 `cache-size` 时回退启动行 1000。
- 空日志 → 9 个计数/大小/TTL 全 0；缺日志但 cmdline 可读 → size=1000；缺目录 → 全 0 且 rc 0；
  `DNS_NET_DIR=` + `AH_NET_DIR=<dir>` → 输出与正常路径完全一致。
- 边界：syslog 前缀行、无前缀容错行计入；`not-dnsmasq:`/garbage/`reply` 不计；`2/(2+1)=67`、`1/(1+2)=33`、全 cached=100。
- `api.sh dnshealth` 与 dns-report **逐字相等**且含 `dns_cache_hit_pct=50`、`dns_cache_size=1000`；
  `api.sh stability` 仍 rc 0，旧键 `dns_engine`/`dns_log_bytes` 仍在且 `dns_probe` 只出现一次。

性能提示（本机 Windows/MSYS，合成 4MB dns.log，仅作量级参考）：旧 dns-report ≈ 0.94s，新 ≈ 1.18s（增量 ≈ 0.25s，
单次 awk；设备未测）。netmon 的 4MB 上限保证扫描有界。

### 1.8 未做（缓存/TTL）

- 真机实测（按要求未 SSH）：真实 2.93 `dns.log` 中 `cached`/`forwarded` 行形态、多 A/重试放大、CN 分流域名对计数的影响未在设备对拍。
  建议下一轮：`sh tools/dns-report.sh | grep '^dns_cache_'` 与 `awk` 手工计数对照一次。
- 实际 TTL / 剩余 TTL / 缓存占用 / 逐查询命中率 / 时间分布：日志没有这些信息，未做。
- WebUI/status 展示：`api.sh` 白名单不在写范围，未做。
- 全量测试未跑（只跑了 2 个相关测试 + 静态门禁子集）。

---

## 2. witness 局限审计（只读代码，不改）

### 2.1 现状链路（读代码）

1. **manifest 指纹**：`tools/manifest.sh generate` 只在打包暂存区生成 `manifest.sha256`（每行 `<hash>  <相对路径>`）、
   `manifest.id`、`buildId`；排除 `config.conf`/`clients.allow`/`portfwd.conf`/`rules.tsv`/`demo.conf`/`manifest.*`/`backups/`。
   `manifest.sh verify` 重新计算每个文件并与 manifest 比对（missing/changed/extra），写 `$AH_STATE_DIR/integrity.json`。
2. **witness 是「manifest.sha256 文件自身的摘要」**，不是 buildId，放在模块目录之外：
   - 首选 external：`/data/adb/auto_hotspot.manifest.expected`（`AH_MANIFEST_WITNESS` 可覆盖；`/data/adb` 不随
     `/data/local/tmp` 清理丢失）；
   - 兼容 legacy 镜像：`$AH_STATE_DIR/manifest.expected`（默认 `/data/local/tmp/ah_state`）。
   - 读取顺序：external 非空就只看 external（即使与 legacy 不一致）；external 为空/缺失才回退 legacy。
   - 不一致 → `ok=0` / `reason=witness_mismatch`，**两份都不覆盖**。
   - 只有 **安装**（`customize.sh`）能更新基线；`verify` 只在「完全无 witness」「缺一份镜像」时补写（TOFU / 修复）。
     两份都写不了 → `ok=0` / `witness_write_failed`；只成功一份 → `ok=1` + stderr 警告，下次补。
   - witness 原子写（同目录临时文件 + `mv`），权限 644。
3. **独立 service.d 守卫**：`conf/service.d/99-auto-hotspot-integrity.sh` 由 `customize.sh` 安装到
   `/data/adb/service.d/99-auto-hotspot-integrity.sh`（755）。它**不 source、不执行模块目录里的任何代码**：
   只算 `$MOD/manifest.sha256` 自身摘要，与 external（优先）/legacy 的 witness 比较。
   - 一致 → 静默 `exit 0`；期望缺失 → `witness_missing`；manifest 缺失 → `manifest_missing`；不一致 → `manifest_mismatch`；
     expected 32 位用 md5sum，否则 sha256sum（都没装 → `hasher_missing`）。
   - 告警：一行带时间戳追加到 `/data/adb/auto_hotspot.integrity.alert`，并尽量 `log -t ah-integrity`；永不改模块、
     不杀进程、不阻塞启动、**任何情况 exit 0**。
   - 模板/安装/卸载：`customize.sh` 在 companion APK early-exit 之前装守卫；`uninstall.sh` 只在文件含 `ah-integrity`
     标记时删同名守卫，并清 witness/alert。
4. **触发点**：
   - 安装时 `customize.sh` 写双 witness 后立即 `manifest.sh verify`；
   - 开机 `service.sh`（boot_completed + 20s 后）执行一次 `manifest.sh verify` → 写 `integrity.json`；
   - `smoke.sh --live` 检查 external witness 与 manifest 摘要、守卫已安装、alert 文件有无；
   - `drill.sh manifest-check`（人工/演练）跑 `manifest.sh verify` 并要求 `integrity.json ok=1`；
   - `api.sh integrity` 读 `integrity.json`；`api.sh status` 输出 `integrity_ok/missing/changed/checked_ts`。

### 2.2 现有防护覆盖什么

| 场景 | 是否能发现 | 靠什么 |
| :--- | :--- | :--- |
| 版本文件损坏/漏拷（install 拷贝不完整） | 能 | 安装后 verify（missing/changed） |
| KernelSU 把整个模块目录回滚成旧版（无 `manifest.sh`） | 能留痕 | external witness + 独立 service.d 守卫；`service.sh` 的 verify 会因缺 `manifest.sh`/摘要不符失败或跳过 |
| 模块目录被换成另一版（manifest 摘要与 witness 不符） | 能 | verify → `witness_mismatch`；守卫 → `manifest_mismatch` 告警 |
| 删掉 `manifest.sha256` | 能 | verify（missing_manifest）/守卫 `manifest_missing` |
| 悄悄改一个受 manifest 覆盖的文件 | 能 | verify（changed） |
| 模块外多出未登记文件 | 仅记录，不判失败 | verify 的 `extra` 计数（`extra` 不参与 `ok`；仅信息性） |
| 只清了 legacy witness，external 还在 | 能（走 external） | external 优先 |
| 只清了 external，legacy 还在 | 能（走 legacy，之后补 external） | legacy 回退 |
| **有 root 的主动攻击者** | **不能可靠防** | 见 §2.3 |

### 2.3 边界与局限（如实）

1. **同一 root 信任域，没有秘密/签名**：witness 是 644 可读的普通摘要；谁能改模块，谁就能算新 manifest 摘要并
   同时写 external + legacy witness；守卫、alert、`integrity.json` 也都在同一 `/data` 分区、root 可写。
   这是「回滚/篡改**留痕**」，不是「防篡改」；**不能**宣称安全性或防恶意 root。
2. **TOFU 重建基线（双清可绕过）**：若 external 与 legacy 都被删除（或清空），守卫只留一条 `witness_missing` 告警并
   `exit 0`；随后 `service.sh` 的开机 `manifest.sh verify` 会走「无 witness 且自校验通过 → 写两份基线」分支，
   把**当前**（可能已被换过）的 manifest 当新基线，`integrity.json` 变 `ok=1`。root 再把 alert 删掉就无本地痕迹。
   这个局限 docs/30 §4 已明确记录，本轮代码**没有修**（不在写范围）。
3. **守卫只校验 manifest 的摘要，不逐文件校验**：逐文件 missing/changed/extra 是 `manifest.sh verify` 做的；
   守卫的职责是「manifest 是否与外部 witness 一致」。若攻击者保持 manifest 与文件一致并改 witness，两者都发现不了。
4. **只在开机/安装/手动时校验，没有周期性复核**：`service.sh` 只在启动跑一次 verify；运行中被替换的文件要等下次
   开机、`smoke --live` 或 `drill manifest-check` 才暴露。`integrity.json` 的 `checked_ts` 可能很旧，WebUI/`api.sh
   integrity` 仍显示旧 `ok=1`。
5. **只告警、不处置**：守卫永远 exit 0；verify 的 `ok=0` 也只写状态/打印，不阻止 daemon/service 启动，不隔离模块，
   不发通知。alert 文件没有接入 `api.sh stability` 或 WebUI；只有 `smoke --live` 会读 alert 文件。alert 可被删/改。
6. **守卫自身可被替换/删除**：`/data/adb/service.d/99-auto-hotspot-integrity.sh` 与模块同属 root；攻击者可让
   KernelSU 不再执行它。`uninstall.sh` 用 `ah-integrity` 标记避免误删同名无关脚本，但攻击者也能去掉标记或替换。
7. **守卫依赖开机环境 PATH**：守卫脚本没有像 `service.sh` 那样显式设置 `PATH`；依赖 KernelSU 的执行环境能找到
   `sha256sum/md5sum/tr/date/log/mkdir`。找不到 hasher 时只能 `hasher_missing` 告警（如果还能写 alert）；
   写文件/键全失败时是静默 `exit 0`。不同 KernelSU/ROM 的开机环境未逐一验证。
8. **WebUI 读的是 `integrity.json`，不是 witness**：`integrity.json` 位于 `AH_STATE_DIR`（root 可写，且是 verify
   生成的派生状态）；展示的 `expected` 也来自它。它可与 witness 不一致（陈旧/伪造），不能当独立可信源。
9. **同一 `/data` 分区**：external 放 `/data/adb` 只解决 `/data/local/tmp` 被清/整目录回滚；面对 root 或整盘
   替换并不构成隔离；没有远端/带外锚点；也没有离线签名。
10. `manifest.sha256` 的 `extra` 不导致 `ok=0`（仅记录）；`buildId` 不在 witness 里，witness 只认 manifest 摘要。

### 2.4 可行改进（按优先级；本轮**均未做**）

| 优先级 | 改进 | 效果 / 代价 |
| :--- | :--- | :--- |
| **P0** | **带外信任锚**：发布端对 manifest 做离线签名（Ed25519/ECDSA，公钥内置在独立守卫/PC 校验器），或用远端（PC/服务器/CI）保存期望摘要；开机/联网时对拍 | 唯一能显著抬高攻击门槛的办法：root 没有签名私钥/改不了远端记录。代价：签名密钥管理、离线发布流程、联网/PC 侧校验 |
| **P0/P1** | **去掉静默 TOFU**：区分「首次安装」与「witness 丢失」；双 witness 都缺时 `verify` 不自动重建基线（只告警/失败），基线只能由安装期写入（或需要用户显式操作） | 堵住「删两文件 → 重启即洗白」；代价：双清后需重装/手工恢复，需处理旧版升级路径 |
| **P1** | **运行期周期复核**：在 daemon 或独立循环里每小时跑一次 verify（低开销，仅 stat/hash 或抽样），把 `checked_ts`/alert 接入 `api.sh stability` + WebUI 通知；显示 alert 存在 | 缩短「运行中被改」的发现时间；代价：每小时哈希 100+ 文件的开销（约可接受，可限速/随机） |
| **P1** | **守卫强化**：显式 `PATH` + 绝对路径 hasher；逐文件摘要校验或校验「manifest + 文件」链；记录 boot id/时间；alert 同时写 logcat + 文件 + （可选）pstore | 减少环境依赖/提高取证质量；仍不能防 root |
| **P2** | **签名 manifest + witness**：manifest 文件带签名，守卫只信公钥；witness 记录签名摘要 | 防「改 manifest + 改 witness」；仍需防守卫被替换（靠外部/远端复核） |
| **P2** | 权限/不可变位（chmod 600、chattr +i） | 对 root 基本无效；`/data` 上 chattr 也不保证可用；不建议作为主要措施 |
| **P2** | 文档/UI 明确威胁模型：把 `integrity_ok` 标成「回滚/损坏留痕（非防 root）」；`integrity_checked_ts` 过于陈旧时 UI 标灰 | 降低误读；成本最低 |

### 2.5 结论

witness 机制对「**整目录回滚 / 无意识覆盖 / 安装不完整**」是有效的（双副本 + 独立开机守卫 + 安装/启动校验），
且现有测试（`test_manifest`、`test_guard`）覆盖了这些路径。但在**同机 root** 模型下，它能做到的最好是留痕与
提高攻击成本；双清后的 TOFU 自动重建是当前最实际的可绕过点。要真正提升可信度，优先级应是「带外/签名锚点」+
「去掉静默重建」+「运行期复核」，而不是继续加密本地文件。

---

## 3. CI Ubuntu 审计（三 job + 注释一致性 + 本轮实测边界）

### 3.1 事实：远程没跑过这些提交

- `git remote -v`：`origin git@github.com:kioku-no-minamo/kioku-hotspot.git`。
- `git ls-remote origin refs/heads/main` → `4946fe213f3a452ed98864465d1249a7c85499b3`（2026-12-16 的
  `docs: 27 架构审计与交接`）；本地 `origin/main` 同值，而写本文时 HEAD 分支 `dsh-bade77c0-9e2c` 比它**多 18 个提交**，
  且该分支没有 upstream。→ 1.76→1.91 的提交**从未推到 GitHub**，Actions 自然没跑。
- `gh auth status` 显示已登录 `kioku-no-minamo`；`gh run list --limit 5` **exit 0、无输出**（没有可见的 Actions 运行）。
- 本轮按约束**不 commit、不 push**；所以「CI Ubuntu 全量未推送」旧账**仍未关闭**。

### 3.2 `.github/workflows/ci.yml`：三 job 对照当前树

| job（name） | runs-on | 步骤 | 注释 vs 当前树 |
| :--- | :--- | :--- | :--- |
| **shell**（`shell tests + static gates`） | ubuntu-latest | ① checkout；② `Shell syntax`：遍历 `*.sh companion/*.sh tools/*.sh webroot/*.sh tests/*.sh tests/lib/*.sh tests/mockbin/*`，`tools/ah.sh` 与 `companion/*.sh` 用 `bash -n`，其余 `sh -n`；③ `sh tests/run.sh`；④ `sh tools/smoke.sh --root .`，要求 rc=1、恰好 2 个 `✗` 且是缺 `/system/bin/iptables`、`/system/bin/ip` | ③ 的 **注释「28 files, ~2092 assertions」已过时**：1.91 基线是 28/2092（docs/44），本轮新增 `test_cache_metrics.sh`，写本文时并行还新增了 `test_dhcpdns_rebuild.sh`/`test_clients.sh`/`test_vpnprobe.sh` → `tests/test_*.sh` 共 **32** 个；本轮没跑全量，断言总数未知，需收尾按实际改注释。④ 的「只允许 2 项」与代码一致；WSL 实测 124 通过/2 失败恰好这两项（§3.3）。② 的 95 个文件（写本文时快照）WSL 实测全过。 |
| **go**（`ah-netd (go vet / test / build)`） | ubuntu-latest | ① checkout；② setup-go `stable`（cache:false）；③ `gofmt -l .`；④ `go vet ./...`；⑤ `go test -count=1 -v ./...`；⑥ `GO=$(command -v go) sh tools/build-netd.sh` → `file bin/ah-netd` + `readelf` 校验 AArch64 且无 INTERP；⑦ host build + `out/ah-netd.host --version` | ⑤ 注释 **「Linux runner 会跑全部 13 个测试（3 个 Linux-only 用例在 Windows 本机是 skip）」**：**「3 个 skip」对**（`main_test.go` 里 3 处 `runtime.GOOS != "linux"`：`TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`）；**「13 个测试」严重过时**——1.91 提交 `9cddd0c` 静态就有 **30** 个顶层 `func Test`（decide 2 / dnsprobe 5 / dnswatch 10 / main 13；docs/44 记的 27/0 也与树不一致），写本文时并行新增后为 **45** 个（decide 2 / dnsprobe 5 / dnswatch 12 / main 13 / vpnprobe 13）；最终以收尾为准。未运行（本机/WSL 都没有 Go）。 |
| **webui**（`webui (schema + i18n + build + smoke)`） | ubuntu-latest（working-directory: webui） | ① checkout；② setup-node 24 + npm cache（package-lock.json）；③ `npm ci`；④ `npm run check:schema`；⑤ `npm run check:i18n`；⑥ `npm run build:mod`；⑦ 校验 `webroot/index.html` 引用 `assets/index-*` 且文件存在；⑧ `node smoke.mjs` | ④ 的 **「113 keys」一致**：`conf/config.schema.tsv` 去注释后 113 行数据（含表头共 114 行）。脚本存在：`webui/tools/check-schema.mjs`、`check-i18n.mjs`、`clean-assets.mjs`、`webui/smoke.mjs`、`package-lock.json`；`package.json` 有 `check:schema/check:i18n/build:mod`。**未运行**（未 `npm ci`/build/smoke）。 |

> 说明：`.github/workflows/ci.yml` 自己也有几处 `grep -q`（在 `printf '%s\n' "$out" | grep -q ...`、`grep -q` 读小文件）；
> 它们不是 `tools/smoke.sh` 门禁扫描的 `.sh`（smoke 只扫 `*.sh/tools/*.sh/webroot/*.sh`），且写端很小/是文件读取，
> 不属于 docs/24 的提前退出管道问题；CI 目前也没有 `actionlint`。

### 3.3 本轮 WSL 实测（修正「WSL 挂起/无 Ubuntu」的旧说法）

此前记录说 WSL 尝试挂起/没有 Ubuntu 环境，所以 CI 未跑。本轮为核对 `ci.yml` 重新试了一次：

- `wsl -l -v`：`Ubuntu`（WSL 2，**Stopped**），没有第二个发行版。
- `wsl -d Ubuntu -e bash -c 'uname -a; ...'`：约 **2.7s** 返回，`Ubuntu 26.04 LTS`，内核
  `6.18.33.2-microsoft-standard-WSL2 x86_64`，`/bin/sh -> /usr/bin/dash`（dash 0.5.12）。
  → **本轮 WSL Ubuntu 可用**（不是「无 Ubuntu 环境」；先前若挂起，可能是当时 WSL 服务/发行版状态不同，无法复现）。
- 在 WSL 里按 CI shell job 的口径补跑了**子集**：

| 补跑项 | 结果 |
| :--- | :--- |
| `Shell syntax` 同款循环（`*.sh companion/*.sh tools/*.sh webroot/*.sh tests/*.sh tests/lib/*.sh tests/mockbin/*`） | **95 文件**（写本文时快照）全部通过（`sh -n`；`tools/ah.sh`/`companion/*.sh` 用 `bash -n`） |
| `sh tests/test_cache_metrics.sh`（dash） | **119 通过 / 0 失败** |
| `sh tests/test_observability.sh`（dash） | **219 通过 / 0 失败** |
| `sh tools/smoke.sh --root .`（CI offline smoke 同款） | **124 通过 / 2 失败**，恰好是 `缺 /system/bin/iptables`、`缺 /system/bin/ip`，rc=1；`没有提前退出的 grep -q 管道` ✓ |

> 写文档时因并行新增脚本复跑了一次语法步骤：**97 文件**仍全过（以收尾树为准）。

**仍未跑**（所以不能说「CI Ubuntu 全绿」）：

1. `sh tests/run.sh` **全量**（按「不跑全量」要求；因此没有本轮断言总数，也无法验证 WSL 上全部 30+ 文件）；
2. **go job**：WSL 无 `go`（`command -v go` 空；`/usr/local/go` 不存在），Windows 也无 Go → gofmt/vet/test/build 未跑；
3. **webui job**：未 `npm ci`、未 build、未 `node smoke.mjs`；WSL 通过 `/mnt/c/Program Files/nodejs/node.exe` 可见
   Windows Node **v24.19.0**，但本轮未用它跑 webui 步骤（也不应把 Windows 二进制当 Linux CI 等价）；
4. **GitHub Actions** 本身：未 commit/push，远程没有这些提交（§3.1）。

### 3.4 结论 / 待收尾

- 「CI Ubuntu 全量」旧账**未关闭**：三 job 只在 WSL 复现了 shell job 的语法、目标测试、offline smoke；go/webui/全量/远端均未跑。
- 收尾时（lead）应更新 `.github/workflows/ci.yml` 注释：shell 文件数/断言数改成最终实际值；go 的「13 个测试」改成
  最终顶层 Test 数（并保留「3 个 Linux-only skip」说明）。考虑加 `actionlint` 步骤（当前没有）。
- 真正关闭该旧账：提交并推送分支/PR 触发 Actions，或在 WSL 安装 Go/Node 后完整跑三 job（并记录结果）。这两项都**不在本轮范围**。

---

## 4. VPN 假死 / fail-open / 223.5.5.5 投毒取舍审计（只读，不改配置/代码）

### 4.1 用户 13:02 的选择（保持，不改）

按 [docs/39](39-round11-2026-12-18.md) §6 与 [docs/44](44-netmon-dns0-2026-12-19.md) §5 的记录：13:01
自动重拉真实触发（monkey），13:02 用户**关闭 `PROXY_KEEPALIVE`/`PROXY_RESTART`**，并保持
`PROXY_RESTART_ON_STALE=0`。`config.conf.example` 里这三项默认就是 0；`tools/stabilityd.sh` 里
`PROXY_RESTART_ON_STALE=0` 也是硬默认。本轮**没有 SSH、没有读设备 config.conf、没有改任何配置**；按文档记录
与仓库默认值核对其为 off，审计结论以「保持 off」为前提：

- 不启用 Doze 白名单/oom 调整（`PROXY_KEEPALIVE=0`）→ 省电，但系统清后台后 VPN 不会被模块保活；
- 代理进程消失不自动 monkey 拉起（`PROXY_RESTART=0`）；tun0 还在但数据面假死也不强杀代理（`PROXY_RESTART_ON_STALE=0`）；
- 后果：**VPN 假死时模块不会自动重启代理应用**；恢复依赖 VPN 自身重连或用户手动。此时 DNS 会进入 fail-open/force_fb
  的 223.5.5.5 直连（见下），暴露时间可能等于假死持续时间。这是用户明确选择的代价（避免 monkey/force-stop 的副作用），
  **本轮保持，不建议静默改回**。

### 4.2 代码事实：DNS 上游什么时候变成 223.5.5.5

**正常路径（bundled dnsmasq 2.93，`tools/netmon.sh`）**

- `dns_build_args()`：`--strict-order --server=<主>#53 --server=<223.5.5.5>#53 … --cache-size=1000 --log-queries`；
  主上游来自 `vpn.json` 的 `dns`（正常是隧道 DNS，如 `198.19.255.254`）；备上游是 `VPN_SHARE_DNS_FALLBACK`（默认
  `223.5.5.5`，经校验的 IPv4）。
- `--strict-order`：**主可达时只问主**（docs/34 实测 `forwarded ... to 198.19.255.254`，无 223 抢先答；docs/42 lab
  也证主通时只走主）。主超时/不可达时 2.93 自动落备 223（这就是「不卡死」的来源，也是投毒面的来源之一）。
- **CN 分流**：`dns_split_args()` 对 `SPLIT_DIRECT` + `conf/cn-domains.txt`（默认 `SPLIT_CN_LIST=1`，写本文时 185 条
  非注释后缀）生成 `--server=/<domain>/223.5.5.5#53`。这些域名**始终直连 223.5.5.5**（不走隧道、不走主上游），
  与 VPN 状态无关；这是 `docs/34` 的既定取舍（国内域名走蜂窝直连）。

**故障/降级路径**

| 触发 | 条件（默认值） | 5353 主上游 | 预计持续时间 |
| :--- | :--- | :--- | :--- |
| 主上游超时 | `--strict-order` 且主不答，无 force_fb/fail-open | dnsmasq 自己落到备 `223.5.5.5` | 主不可达期间（每次查询按主→备） |
| 健康驱动 `force_fb` | `dns_probe` 连续失败 ≥ `DNS_FALLBACK_AFTER=3`（非 T 冻结；2-strike 重启后 fails 不清零） | `dns.force_fb` 未过期 → `dns_upstream()` 返回 223.5.5.5；fallback=none | `DNS_FALLBACK_TTL=120s`；到期后下一次 netmon tick 切回主（docs/44 实测 TTL 17:13:36 → 回切 17:13:46，约 10s） |
| S-hang 突发 `force_fb` | Go 看门狗 `noteSHangBurst`：**2 次 S-hang / 300s**（1.89 起）；T 冻结不算；已有未过期 force_fb 不重写 | 同上 223.5.5.5 | 同 120s（`DNS_FALLBACK_TTL` 或 `AH_DNS_WATCH_FALLBACK_TTL`；Go 路径 clamp 到 1..86400，默认 120） |
| `fail_open=1` | `decide.sh`：`vpn∈{absent,unknown}`、`ts_ok!=1`（tunshare 不活）、`sb_ok!=1`（sing-box 不活）、`path_fails>=2` 任一（hard）；或 `vpn=down` 持续 ≥ `SB_FAILOPEN_DELAY=10s`（timed）；latch 到 VPN 恢复且 ts/sb/path 全好才清 | `dns_upstream()`：`fail_open=1` 且 `net.json ts` ≤60s → 返回 223.5.5.5；fallback=none | **直到 VPN 恢复/ latch 清除**（不是 120s；`ts≤60s` 只是防 net.json 陈旧的保护） |
| CN 分流域名 | 默认 185 条 + `SPLIT_DIRECT` | 223.5.5.5（`--server=/d/223.5.5.5#53`） | 始终（这些域名） |

补充：

- `dns_probe`：`one.one.one.one` → 期望 `1.1.1.1 1.0.0.1`；`DNS_PROBE_EVERY=1s`；非 T 失败先 `0.3s` 复检，
  连续 `DNS_RESTART_AFTER=2` 次且过 `DNS_RESTART_COOLDOWN=30s` 才请 netmon 重启 5353；重启后 `DNS_RESTART_GRACE=5s`
  内失败不计数；T/t 冻结立即重启（不等冷却）；`DNS_HINT_AFTER=1` 的 `dns_hint/dns_failover` 只是诊断位，不改客户端
  DNAT（客户端 DNS 始终指向 5353）。
- `dns_failopen_switch()`：`fail_open` 变化时（3s 去抖）请求 netmon 重启 5353 切上游，事件 `dns_upstream_switch`；
  `fail_open=1` 时 `dns_failover` 也=1。
- 恢复：`fail_open` 0↔1 触发重启切回主；`force_fb` 到期后 `dns_start` 发现 `want != up` 杀掉旧实例、用主上游重启；
  **切上游必然重启 dnsmasq（缓存清空、`dns.log` 截断）**。
- `--all-servers` 被拒（快备会抢先答，直接扩大投毒面，docs/42）；`--fast-dns-retry` 对 strict-order 慢主无效（docs/42）。

### 4.3 现有保护（逐条）

1. **正常只走主**：`--strict-order` 让 223 在主健康时不参与外域解析；lab/真机都验证主通时 `forwarded` 只到主上游。
2. **探针期望 IP（不是「有响应就算成功」）**：`dns_answer_ok()` 要求 A 记录命中 `DNS_PROBE_EXPECT`（默认
   `1.1.1.1 1.0.0.1`）、拒绝 `;;` 错误文本、拒绝私有/回环/保留地址（10/127/169.254/0/255/172.16-31/192.168）。
   投毒成 `157.240.7.20` 这类公开错 IP 也会判失败；UDP 答错才试 TCP；0.3s 复检 + 2-strike 抗单次抖动。
3. **`force_fb` 有 TTL**：健康路径 3 连败才写、S-hang 突发 2 次/5min 才写；TTL 默认 120s，到期自动回主；
   有效期内不重写；T 冻结不触发 failover（避免无谓 120s 投毒面）；`dns_force_fb_left`/`dns_alert_reason=force_fb` 可见。
4. **切上游即重启 dnsmasq**：`force_fb` 到期或 fail-open 恢复时旧进程被杀、新进程空缓存启动 → 223 期间被污染的
   **dnsmasq 缓存不会跨阶段残留**；`dns.log` 同时清零，`dns_cache_*` 重新计数。
5. **客户端仍只指 5353**：`dns_failover=1` 不再生成顶层 5354 DNAT（1.78 起）；`5354` 不再是常规上游，只作应急 base。
   不存在「客户端随机打到 223 直连」的常规路径（CN 分流和故障切换除外）。
6. **fail-open 只在健康/路径真的失败时触发**：VPN down 有 10s 迟滞（DNS 不迟滞，但 DNS 故障只走 5353 内部 failover）；
   latch 防抖；`net.json ts` ≤60s 的新鲜度保护（stabilityd 死掉后不会永远用陈旧 fail_open 判断）。
7. **CN 分流是显式配置**：`SPLIT_CN_LIST=0` + 空 `SPLIT_DIRECT` 可关闭分流让全部域名走 VPN；默认开是为了国内直连速度。
8. **可观测/可见**：`dns_upstream=223.5.5.5`、`dns_force_fb_left>0`、`dns_alert=1`、`fail_open=1`、`dns_probe=fail`
   都在 dns-report / stability / status 中可见；`dns_upstream_fallback ttl=... reason=shang_burst` 有事件。

### 4.4 剩余风险（如实）

1. **223.5.5.5 是明文 UDP/TCP 53 直连，且在 VPN 外**：蜂窝链路/链路上的攻击者可伪造应答（投毒）、篡改；
   223 自身也可能对部分域名返回错误/污染结果。**未启用 DNSSEC 校验**（`dns_build_args` 不传 `--dnssec`/
   `--trust-anchor`，dnsmasq 默认关闭），也没有 DoH/DoT 兜底。
2. **探针只验一个域名**：`one.one.one.one` 答对不代表其他域名没被投毒；并且当主上游已是 223（force_fb/fail-open）
   时探针在 223 上答对 1.1.1.1/1.0.0.1 → **无法区分「隧道 DNS 健康」与「223 在回答」**，不会因为投毒报警或自动回切。
   如果 223 对 probe 域名也答错，主上游已经是 223，只会反复重启/探针失败，没有第三级上游可切。
3. **fail-open 暴露时间 = VPN 失联时间**：不是固定 120s；latch 未清就一直是 223。用户关闭了 `PROXY_RESTART*` 后，
   VPN 假死可能持续很久 → 223 暴露同样久（见 §4.1）。`net.json ts` 60s 只是防 `stabilityd` 陈旧，不是 fail-open 的 TTL。
4. **strict-order 自动落备**：即使 `fail_open=0`、`force_fb` 没写，主上游超时也会走 223（这是 2.93 多上游的设计）。
   若主上游只是慢/偶发丢包，客户端可能已收到 223 的回答。关掉它（`DNSMASQ_MULTI=0` 单主）会失去自动兜底、增加断网时间。
5. **CN 分流常驻**：185 个后缀 + `SPLIT_DIRECT` 的所有查询始终直达 223，不经 VPN；这些域名的投毒/隐私暴露与 VPN
   状态无关。用户自定义 `SPLIT_DIRECT` 会扩大该集合。
6. **客户端缓存可能残留**：dnsmasq 切回主时会清空自己的缓存，但客户端 OS/应用缓存的污染记录仍可能按 TTL 存活。
7. **S-hang 突发阈值 2/5min 的误伤**：两次无关 S-hang 落在 300s 内也会切 120s 223；突发升级只缩短 S-hang 症状，
   不能证明根因已解；若根因是本地 I/O/事件循环阻塞，切 223 未必有效（docs/40/42/43）。
8. **探针宽限/冷却**：`DNS_RESTART_GRACE=5s` 内失败不计数；`DNS_RESTART_COOLDOWN=30s` 内的普通失败可能延迟重启/切换
   （T 冻结不受限），极端情况下 223 切换被推迟；不过 `DNS_FALLBACK_AFTER=3` + fails 不清零是为压缩此时延。
9. **配置可削弱保护**：`DNS_PROBE_EXPECT` 可被改成空（此时只拒私有/保留 IP，任何公网 IP 都算成功）；`VPN_SHARE_DNS_FALLBACK`
   可改成任意 IPv4；`DNS_FALLBACK_TTL` 可调大（默认 120；Go 路径 clamp 1..86400）；这些都是 root 可改的配置面，默认值才是安全基线。
10. **可见性**：`fail_open=1` 时 stability 显示 `health`/`failopen` 等，但 WebUI 没有「当前 DNS 主上游=223 / 直连暴露中」
    的专门告警（`dns_alert` 只覆盖 restarts/force_fb/tether）；`dnshealth` 的 `dns_upstream` 要主动看。

### 4.5 权衡结论

- 以**可用性优先**（热点内 DNS 不能在 VPN 抖动时整体断掉）为前提，当前设计是合理的：
  主通只走主（strict-order）→ 慢主/死主用 `force_fb` 120s 跳出（比 `--all-servers` 的常态化抢答投毒面小）→
  VPN 真断才 fail-open 长时间走 223；切上游即清 dnsmasq 缓存。
- 代价是**明文 223 的投毒面**无法用本地方案消除；当前只能靠：主优先、单域期望 IP 探针、120s TTL、自动回切、
  CN 分流范围可控、以及 223 暴露在 dns-report 里可见。**这是已知取舍，不是「已解决」**。
- 由于用户 13:02 已关闭代理保活/重拉，**不要**为了缩短 223 暴露而静默改回 `PROXY_KEEPALIVE/PROXY_RESTART` 或
  `PROXY_RESTART_ON_STALE=1`；这属于用户决策，本轮保持。

### 4.6 可行改进（均未实现，供下一轮取舍）

1. **加强探针**：多个/随机域名 + 期望 IP 集合（如 `one.one.one.one` 之外加一个可控域名），或在 fail-open 时额外验证
   隧道上游（如直接用 `@<主>` 探一次）以区分「主恢复」与「223 在答」；当前只测客户端到 5353。
2. **DNSSEC**：dnsmasq 支持 `--dnssec`/`--trust-anchor`（二进制 strings 可见），启用后可识别部分伪造；代价：延迟/兼容性/
   国内域名的 DNSSEC 覆盖差异，需要 lab 验证，且 223 污染未必被完全覆盖。
3. **加密兜底上游**：DoT/DoH（dnsmasq 2.93 不原生支持 DoT；需要换 forwarder 或加代理）——能消除明文链路投毒，但增加
   依赖/延迟/配置复杂度，不符合当前「稳定优先、少依赖」。
4. **更短的 fail-open DNS 暴露**：例如 fail-open 时只让 DNS 走 223 有限时间后回退隧道（会牺牲 VPN 假死期间的 DNS 可用性）；
   或单独给 DNS fail-open 一个可配置 TTL；需用户决定，不能默认改。
5. **策略开关**：`SPLIT_CN_LIST=0`/`SPLIT_DIRECT=""`（减少直连 223 的域名）；或 `DNSMASQ_MULTI=0`（回到单主上游，
   没有自动落备，纯靠 force_fb）；都是已有配置，可写进运维文档供用户按隐私/可用性取舍，不需要改代码。
6. **告警/展示**：WebUI 在 `dns_upstream=223.5.5.5`、`fail_open=1`、`dns_force_fb_left>0` 时显示「DNS 走直连 223」；
   对 `DNS_PROBE_EXPECT` 为空/被改做配置校验提示；`dns_alert` 增加「fail-open 持续 > N 分钟」告警（需改 api/webui，超出本轮）。
7. **验证计划**：真机可控投毒/慢主（lab 已有 dnslab）+ 失败注入，验证探针与 force_fb 的实际时序；本轮未 SSH，未做。

---

## 5. 未做清单（汇总）

**dns-report/缓存**

- [ ] 真机实测新 KV 与真实 `dns.log` 对拍（未 SSH）；未验证 2.93 真实多 A/CNAME/重试日志的放大效应。
- [ ] 实际 TTL/剩余 TTL/缓存占用/逐查询命中率/时间分布（日志无信息，未做）。
- [ ] `api.sh stability` 白名单、WebUI/status 展示（写范围外；目前只有 `dnshealth`/直接跑 dns-report 可见）。
- [ ] 全量测试（按约束只跑 `test_cache_metrics`、`test_observability` 与静态/离线 smoke 子集）。

**witness**：未改任何代码；§2.4 的 P0/P1/P2 改进全部待下一轮（优先：带外/签名锚点、去 TOFU、周期复核、UI 告警）。

**CI**：未 commit/push；GitHub Actions 未跑；未跑 `sh tests/run.sh` 全量、Go job、WebUI job；WSL 只补跑了 shell 子集。
`.github/workflows/ci.yml` 注释未改（不在写范围）→ 需收尾更新 shell 文件数/断言数、Go 测试数。

**VPN**：未改配置/代码；未做真机投毒/慢主演练；未实现 DNSSEC/DoH/多域探针/UI 告警；`PROXY_KEEPALIVE`/`PROXY_RESTART`/
`PROXY_RESTART_ON_STALE` 保持用户 13:02 的选择（off/0）。

**文档/发布**：未改 `module.prop`/版本、README、HANDOFF、docs/README 索引；`docs/47` 尚未进入索引（写范围外）；
未 commit。

---

## 6. 附：本轮证据/命令（可复现）

```sh
# 本机（Git Bash sh = bash 5.3.15）
sh tests/test_cache_metrics.sh          # 119 通过, 0 失败
sh tests/test_observability.sh          # 219 通过, 0 失败
sh -n tools/dns-report.sh
sh -n tests/test_cache_metrics.sh

# WSL Ubuntu 26.04（/bin/sh = dash 0.5.12）；与 CI shell job 同款子集
wsl -d Ubuntu -e sh tests/test_cache_metrics.sh   # 119/0
wsl -d Ubuntu -e sh tests/test_observability.sh   # 219/0
wsl -d Ubuntu -e bash -c 'set -e; for f in *.sh companion/*.sh tools/*.sh webroot/*.sh tests/*.sh tests/lib/*.sh tests/mockbin/*; do [ -f "$f" ] || continue; case "$f" in tools/ah.sh|companion/*.sh) bash -n "$f" ;; *) sh -n "$f" ;; esac; done'  # 95 files OK（当时快照）
wsl -d Ubuntu -e sh tools/smoke.sh --root .        # 124 通过 / 2 失败（仅缺 /system/bin/iptables、/system/bin/ip）
```

CI 现状核对（写本文时）：

```text
git remote -v                    → origin git@github.com:kioku-no-minamo/kioku-hotspot.git
git ls-remote origin refs/heads/main → 4946fe2…（2026-12-16，与 origin/main 相同）
git rev-list --count origin/main..HEAD → 18
gh run list --limit 5            → 无输出（无可见 Actions 运行）
tests/test_*.sh                  → 32 个（1.91 基线 28 + test_cache_metrics + 并行新增 3）
Go 顶层 func Test（静态计数）    → 45（decide 2 / dnsprobe 5 / dnswatch 12 / main 13 / vpnprobe 13）
conf/config.schema.tsv 数据行    → 113（+表头 = 114）
```

新输出示例（来自 `tests/test_cache_metrics.sh` 场景 2：`dnsmasq[999]:` + cmdline `--cache-size=1000
--max-cache-ttl=600 --min-cache-ttl=30`）：

```text
dns_cache_queries=4
dns_cache_queries_a=3
dns_cache_cached=2
dns_cache_forwarded=2
dns_cache_hit_pct=50
dns_cache_size=1000
dns_cache_ttl=600
dns_cache_min_ttl=30
```

---

## 9. lead 集成后记（1.92）

- 设备 `tools/dns-report.sh` 新键实测：`dns_cache_queries=64 dns_cache_queries_a=54 dns_cache_cached=8 dns_cache_forwarded=62 dns_cache_hit_pct=11 dns_cache_size=1000 dns_cache_ttl=0 dns_cache_min_ttl=0`（重启后冷缓存；后续 `queries=47 hit_pct=5`）。`test_cache_metrics` 119/0、`test_observability` 219/0。
- CI Ubuntu：lead 在 WSL Ubuntu 26.04 跑**全量 `sh tests/run.sh` = 32 文件 / 32 通过 / 2476 断言**（Windows 为 2507；差 31 条是 WSL 无 node 等环境条件性断言：webui_range 39→28、webui_schema 25→8、log_browser 43→41、state 26→25）；Go linux/amd64 test binary **45/0/0 skip**（覆盖 3 个 Windows skip）；WebUI `check:schema`/`check:i18n`/`smoke.mjs` 在 Windows Node 24 下通过。**GitHub Actions 仍未跑/未推送**（origin/main 旧）；`.github/workflows/ci.yml` 注释更新为 shell 32 files/~2507、Go 45 tests。
- witness / VPN fail-open 审计结论保持；未改用户 VPN 配置（PROXY_KEEPALIVE/PROXY_RESTART off、PROXY_RESTART_ON_STALE=0）；未实现签名 witness / DNSSEC 等改进项。
