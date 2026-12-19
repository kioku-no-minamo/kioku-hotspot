# 54. dnsmasq 缓存/TTL 指标接入状态 API + WebUI（1.94 旧账）

> [← 返回文档索引](README.md) · [← 47 缓存指标 + witness/CI/VPN 审计](47-cache-witness-vpn-audit.md) · [← 52 DHCP option6 toggle 尝试](52-dhcp-option6-toggle-2026-12-19.md)
>
> 目标版本 **1.94**（旧账收敛）。`module.prop` / 版本号 / README / HANDOFF / docs 索引 / manifest / `bin/` 由 lead 集成时更新，本轮**未改**。
> 本轮写范围只有：`webroot/api.sh`、`tools/status.sh`、`webui/src/app.js`、`webui/src/lib/i18n.js`、
> `webroot/index.html` + `webroot/assets/*`（`npm run build:mod` 产物）、`tests/test_observability.sh`（仅新增键断言）、
> 新 `tests/test_cache_ui.sh`、本文；**未改 `src/ahnetd`、`stabilityd`、manifest、clients/netctl/diy、dhcpdns、dns-rtt、dnswatch**，
> **未 SSH 设备、未 commit、未跑全量**。
>
> 背景：docs/47 §1（1.92）已让 `tools/dns-report.sh` 产出 8 个 `dns_cache_*` KV，但
> `webroot/api.sh stability` 的 `DNS_REPORT_KEYS` 白名单**没**包含它们 → 只有 `dnshealth` / 直接 `dns-report`
> 能看到，WebUI 稳定性卡看不到。本轮只做「让用户看见」：白名单透传 + WebUI 展示 + status 一行 + i18n + 测试/构建。
> 口径本身（行级近似命中率、TTL 是配置上下限不是实测 TTL）完全沿用 docs/47 §1.2–§1.4，**未改 dns-report**。

---

## 0. 总览

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **后端：stability 透传** | `webroot/api.sh` 的 `DNS_REPORT_KEYS` 末尾追加 8 个 `dns_cache_*`（旧 17 键顺序/值不动）；`dnshealth` 仍原样输出 dns-report 全部 29 键 | `tests/test_cache_ui.sh` 152/0；`tests/test_observability.sh` 269/0；`tests/test_cache_metrics.sh` 119/0 |
| **WebUI：DNS 缓存区** | `stabilityCard()` 的 `DNS 可观测性` 块末尾新增 `DNS 缓存` 小节：命中率（+cached/forwarded+近似说明）、查询数（+A）、cache size、TTL 上限/下限。ttl=0 → **未限制**；缺失/非法/size=0 → **-**；旧后端无 `dns_cache_*` 键时整块不渲染 | happy-dom 实渲染 en/ja 通过；`node smoke.mjs` rc 0（5 页无中文残留）；`tests/test_cache_ui.sh` |
| **i18n** | 新增 8 条 zh/en/ja 词条；`check:i18n` 通过；`smoke.mjs` 的「app.js 中文单引号字面量都在 DICT」检查通过；node 实测 `t()`/`tf()` 均等于词条、en 无中文、ja 不被短键二次改写 | `npm run check:i18n`；`test_cache_ui.sh` §4 |
| **status.sh** | DNS 段末尾追加一行 `缓存: 命中率 …% (cached=… / forwarded=…)  查询 … (A …)  size=…  TTL 上限=… 下限=…`；旧 dns-report 缺键时整行不输出 | `test_cache_ui.sh` §2/§3；`test_observability.sh` §3 |
| **构建产物** | `cd webui && npm run build:mod` → 新 `webroot/assets/index-D-qkiWUT.js`（507,971 B）；`webroot/index.html` 引用更新；旧 `index-DTPtwkms.js` 已删；CSS 未变 | `webroot/assets/` 列表；`test_cache_ui.sh` 构建产物断言 |
| **未做 / 真机** | 未 SSH 真机、未部署、未跑全量；真机 `dns.log` 计数对拍与 UI 目视由 lead 部署后做（§6） | 本轮约束 |

修改文件：

```text
webroot/api.sh                         白名单 +8 键（注释同步）
tools/status.sh                        DNS 段末尾追加缓存/TTL 一行（只读）
webui/src/app.js                       dnsCacheBlock()/dnsCacheNum()/dnsCacheTtl() + 稳定性卡接线 + 演示数据 +8 键
webui/src/lib/i18n.js                  +8 条 en/ja 词条
webroot/index.html                     构建产物引用（hash 更新）
webroot/assets/index-D-qkiWUT.js       新构建产物（旧 index-DTPtwkms.js 删除）
tests/test_observability.sh            仅新增 1.94 缓存键/status/WebUI/构建产物断言
tests/test_cache_ui.sh                 新：非零值透传 + 旧后端兼容 + status + 静态/i18n/构建/DOM
docs/54-cache-metrics-ui.md            本文
```

---

## 1. 后端

### 1.1 `webroot/api.sh`：stability 白名单追加 8 键

```sh
DNS_REPORT_KEYS='dns_engine|dns_engine_path|dns_upstream|dns_fallback|dns_uptime|dns_restarts_today|dns_restarts_1h|dns_last_restart_ts|dns_last_restart_reason|dns_force_fb_left|dns_tether|dns_log_bytes|dns_alert|dns_alert_reason|dns_strict_order|dns_user_mode|dns_watchdog_last|dns_cache_queries|dns_cache_queries_a|dns_cache_cached|dns_cache_forwarded|dns_cache_hit_pct|dns_cache_size|dns_cache_ttl|dns_cache_min_ttl'
```

`do_stability` 仍是 `do_dns_report | grep -E "^(${DNS_REPORT_KEYS})=" || true`：

- **只新增**：旧 17 键全部保留；dns-report 的输出顺序是旧 21 行在前、8 个缓存键追加在末尾，
  `grep -E` 按输入顺序输出 → stability 新 8 行自然排在 `dns_watchdog_last` 之后。
- **不重复**：`dns_probe`/`dns_failover` 本来就不在白名单（由 `do_stability` 用 net.json 单独 `kv`），
  `dns_pid` 仍不进 stability；`test_cache_ui.sh` 逐键断言 8 个新键恰一次、旧 17 键恰一次、
  `dns_probe`/`dns_failover`/`dns_log_bytes` 恰一次、`dns_pid` 0 次。
- **向后兼容**：旧版 `dns-report.sh` 没有 `dns_cache_*` 时 grep 不命中任何新行 → stability 输出与新增前**逐行一致**；
  `test_cache_ui.sh` §3 用假「旧模块」（21 键 dns-report）实测 rc 0、无 `dns_cache_*`、旧键正常。
- `dnshealth` 未改：仍 `do_dns_report` 原样输出（29 键），`test_cache_ui.sh` 断言与 dns-report 逐字相等。
- 未新增 `grep -q` 管道；未改其他 stability 字段。

### 1.2 `tools/status.sh`：DNS 段末尾追一行（只读，旧输出不变）

在 `== DNS / 看门狗 ==` 段的「告警」行之后、`fi` 之前追加：

```text
  缓存: 命中率 60% (cached=3 / forwarded=2)  查询 4 (A 2)  size=1000  TTL 上限=600s 下限=30s
```

取值仍用原有的 `dr <key>`（纯 shell 读 dns-report KV，不新增 fork）；规则：

| 情况 | 显示 |
| :--- | :--- |
| `dns_cache_size` 缺失或 0 | `size=-`（0 在 dns-report 口径里是「读不到 / 显式禁用」，UI 不猜） |
| `dns_cache_ttl` / `dns_cache_min_ttl` = 0 | `未限制`（未配置；**不是**实测 TTL） |
| 同上 > 0 | `600s` / `30s` |
| 同上缺失 | `-` |
| 旧 dns-report（没有 `dns_cache_hit_pct` 键） | **整行不输出** → 旧输出完全不变 |
| `cached` / `forwarded` / `queries` / `queries_a` 缺失 | 兜底 `0`（正常 dns-report 总会给） |

测试：`test_cache_ui.sh` §2 用非零 fixture 断言整行（60% / 3 / 2 / 4 / A 2 / 1000 / 600s / 30s）；
用空缓存场景断言 `size=-` 与两个 `未限制`；§3 断言旧 dns-report 时无 `缓存:` 行。
`test_observability.sh` §3 在既有全 0 场景断言 `缓存: 命中率 0% (cached=0 / forwarded=0)  查询 0 (A 0)  size=-  TTL 上限=未限制 下限=未限制`。

---

## 2. WebUI

### 2.1 位置与 DOM（最小改动）

`stabilityCard()` 的 `DNS 可观测性` 块（`hasDns` 判定不变）末尾、`系统 dns_tether` 行之后插入
`${dnsCacheBlock(s)}`；只用现有的 `sect()` / `kvRow()` / `.mono` / `.small.muted`，**没有新 CSS / 新组件**。
`dnsCacheBlock()` 若 8 个 `dns_cache_*` 键**一个都没有**（旧后端 / 旧 api.sh）则返回 `nothing` → 整块不渲染，旧界面不变。

渲染出的 4 行（zh）：

```text
DNS 缓存
缓存命中率        34%          cached 37 · forwarded 71 · 日志行级近似
查询数            128 · A 96
缓存大小          1000
缓存 TTL          未限制 / 未限制      TTL 上限 / 下限（0 = 未限制）
```

（en / ja 对应：`DNS cache` / `DNS キャッシュ`；`Cache hit rate` / `キャッシュヒット率`；
`log-line approximation` / `ログ行単位の近似`；`Queries` / `クエリ数`；`Cache size` / `キャッシュサイズ`；
`Cache TTL` / `キャッシュ TTL`；`Unlimited` / `無制限`；`TTL max / min (0 = unlimited)` / `TTL 上限 / 下限（0 = 無制限）`。）

### 2.2 显示规则（实现见 `webui/src/app.js` 的 `dnsCacheNum` / `dnsCacheTtl` / `dnsCacheBlock`）

| 键 | 展示 | 缺失 / 非法 | 特殊值 |
| :--- | :--- | :--- | :--- |
| `dns_cache_hit_pct` | `NN%` | `-` | 报告值原样（分母 0 时 dns-report 给 0 → 显示 `0%`，同行的 `cached 0 · forwarded 0` 可分辨） |
| `dns_cache_queries` | 数字，右侧 `· A <queries_a>` | `-`（A 亦 `-`） | — |
| `dns_cache_cached` / `dns_cache_forwarded` | 命中率行下方 `cached N · forwarded N` | `-` | — |
| `dns_cache_size` | 数字 | `-` | **0 → `-`**（未知 / 未配置；netmon 正常设备固定 1000） |
| `dns_cache_ttl` / `dns_cache_min_ttl` | `上限 / 下限` 两值 | `-` | **0 → `未限制`**；>0 → `Ns` |
| 8 键全无（旧后端） | 不渲染 `DNS 缓存` 块 | — | — |

- 解析只接受 `/^\d+$/`（`dnsCacheNum`），任何空串/非数字 → `null` → `-`，不会出现 `NaN%` / `undefined`。
- `dns_cache_hit_pct` 行固定带 `日志行级近似` 小字；TTL 行固定带 `TTL 上限 / 下限（0 = 未限制）` 小字，
  避免把配置上界误读为实测 TTL（口径见 docs/47 §1.3–§1.4）。
- 演示数据（`refreshStatus` 的 demo `S.stab`）追加 8 键：`queries=128, queries_a=96, cached=37,
  forwarded=71, hit_pct=34, size=1000, ttl=0, min_ttl=0` → `smoke.mjs` 与 happy-dom 都能渲染到缓存块 + 未限制分支。

### 2.3 i18n（`webui/src/lib/i18n.js`，DICT 新增 8 条）

| zh key | en | ja |
| :--- | :--- | :--- |
| `DNS 缓存` | `DNS cache` | `DNS キャッシュ` |
| `缓存命中率` | `Cache hit rate` | `キャッシュヒット率` |
| `日志行级近似` | `log-line approximation` | `ログ行単位の近似` |
| `查询数` | `Queries` | `クエリ数` |
| `缓存大小` | `Cache size` | `キャッシュサイズ` |
| `缓存 TTL` | `Cache TTL` | `キャッシュ TTL` |
| `未限制` | `Unlimited` | `無制限` |
| `TTL 上限 / 下限（0 = 未限制）` | `TTL max / min (0 = unlimited)` | `TTL 上限 / 下限（0 = 無制限）` |

- 词条均避开已有短键碰撞（`未限制` 等 8 个 key 在原有 `app.js` / `i18n.js` / `schema.js` 中无其他出现）；
  `t()` / `tf()` 实测与词条一致，en 无中文，ja 不会被其他短键二次替换（`test_cache_ui.sh` node 实测）。
- `smoke.mjs` 的静态 DICT 覆盖扫描（app.js 里所有含中文的单引号字面量都要有 `'key':`）通过；
  5 个页面 en 下无中文残留，ja / 拉丁语覆盖层也照常（`node smoke.mjs` rc 0）。
- 未改 `schema.js` / `conf/config.schema.tsv`（113 键不变）。

---

## 3. 构建

```sh
cd webui && npm run build:mod
```

输出要点（本机 Node v24.19.0 / npm 11.17.0）：

```text
../webroot/index.html                   0.81 kB
../webroot/assets/style-Dr14v-Ug.css   27.94 kB   （未变）
../webroot/assets/index-D-qkiWUT.js   507.97 kB   （新）
  删除残留: index-DTPtwkms.js
  共删除 1 个
```

- `webroot/index.html` 的 `<script type="module" ... src="./assets/index-D-qkiWUT.js">` 已随构建更新；
  旧 `webroot/assets/index-DTPtwkms.js` 由 `tools/clean-assets.mjs` 删除。构建产物已保留在工作区（未 commit）。
- 未改 `webroot/api.sh` 之外的其他 webroot 手写文件；构建前后 `api.sh` 不受影响。

---

## 4. 测试与证据（可复现）

| 检查 | 命令 | 结果 |
| :--- | :--- | :--- |
| 新缓存 UI/透传测试 | `sh tests/test_cache_ui.sh` | **152 通过, 0 失败** |
| 可观测性回归 | `sh tests/test_observability.sh` | **269 通过, 0 失败**（原 219，+50 条 1.94 断言） |
| 缓存口径回归 | `sh tests/test_cache_metrics.sh` | **119 通过, 0 失败** |
| WebUI schema | `cd webui && npm run check:schema` | OK：113 键一致、缺失 0 / 多余 0、范围 48 键 |
| WebUI i18n | `cd webui && npm run check:i18n` | OK：239 条去重文案，缺失 0 / 空 0 / 同文 0，tf() en/ja 实测 ✓ |
| WebUI schema 测试 | `sh tests/test_webui_schema.sh` | **25 通过, 0 失败** |
| WebUI range 测试 | `sh tests/test_webui_range.sh` | **39 通过, 0 失败** |
| WebUI 冒烟 | `cd webui && node smoke.mjs` | rc 0；5 页无中文残留、DICT 覆盖 ✓、24 个值行、日志/彩蛋/拉丁语等全 ✓ |
| 管道门禁 | `grep -hE '\|[[:space:]]*grep -[a-zA-Z]*q' *.sh tools/*.sh webroot/*.sh \| wc -l` | **0** |
| 离线 smoke 门禁 | `sh tools/smoke.sh --root .` | **124 通过 / 2 失败**，仅缺 `/system/bin/iptables` 与 `/system/bin/ip`（与 docs/47 的 CI 预期一致）；`webroot 资源引用完整` ✓、`没有 grep -q 管道` ✓。Windows 直接跑需把 Git `usr/bin` 放 PATH（否则 `sort -u` 缺失会误报 index 引用/`lans`；`tests/run.sh` 会自动补） |
| 语法 | `sh -n webroot/api.sh tools/status.sh tests/test_cache_ui.sh tests/test_observability.sh` | 全部 rc 0 |
| DOM 实渲染 | `test_cache_ui.sh` 内置 happy-dom（en / ja） | 11 个期望串命中：`DNS cache`/`DNS キャッシュ`、`Cache hit rate`/`キャッシュヒット率`、`34%`、`cached 37`、`forwarded 71`、`Queries`/`クエリ数`、`Cache size`/`キャッシュサイズ`、`1000`、`Cache TTL`/`キャッシュ TTL`、`Unlimited`/`無制限`、`TTL max / min (0 = unlimited)`/`TTL 上限 / 下限（0 = 無制限）`；en 无缓存中文残留 |
| WSL Ubuntu `/bin/sh`（dash）补跑 | `wsl -d Ubuntu -e sh -c 'cd /mnt/d/.../dsh-bade77c0-9e2c && sh tests/test_cache_ui.sh'`；`sh tests/test_observability.sh` | `test_cache_ui` **151 通过 / 0 失败**（WSL 无 node → 跳过 i18n 深检与 2 条 DOM 断言，故比 Windows 少 1 条）；`test_observability` **269/0** |

> 环境：Windows + MSYS `sh` = GNU bash 5.3.15、Node v24.19.0；WSL Ubuntu `/bin/sh` = dash（无 node，跳过 node 相关断言）。
> **未跑 `tests/run.sh` 全量、未跑 Go/CI 全量、未 SSH 真机**（按约束只跑相关子集）。

`tests/test_cache_ui.sh` 覆盖要点：

1. **真数据路径（非零值）**：伪 `dns.log`（`dnsmasq[4321]:` 格式：query[A]×2 + query[AAAA] + query[HTTPS]；
   cached×3（含 `<CNAME>`）；forwarded×2）+ cmdline `--cache-size=1000 --max-cache-ttl=600 --min-cache-ttl=30`：
   `dns-report` 得 `queries=4 / queries_a=2 / cached=3 / forwarded=2 / hit_pct=60 / size=1000 / ttl=600 / min_ttl=30`；
   `api.sh stability` 8 个新键逐值命中、各恰一次；旧 17 键各恰一次、旧值逐项不变（含 `health`、`health_ts`、
   `dns_engine`、`dns_log_bytes`、`dns_alert` 等）；`dns_pid` 不在 stability；`dns_probe`/`dns_failover` 不重复；
   `api.sh dnshealth` 与 `dns-report` 逐字相等。
2. **status.sh**：整行断言（60% / 3 / 2 / 查询 4 / A 2 / size 1000 / 600s / 30s）；空缓存场景 → `size=-`、`未限制`；
   旧行（引擎/PID/重启/告警）仍在。
3. **旧后端兼容**：假「旧模块」目录（拷贝本仓库 `api.sh` + `state.sh`，假 dns-report 只吐 21 个旧键）→
   stability rc 0、有 `dns_engine` / `health` 等、无任何 `dns_cache_*`、`dns_pid` 仍不出现；dnshealth 正常；
   status rc 0、旧 DNS 行正常、没有 `缓存:` 行。
4. **静态 / i18n / 构建 / DOM**：`DNS_REPORT_KEYS` 含 8 键；app.js 用 8 键 + `DNS_CACHE_KEYS.some((k) => k in s)` +
   `v === 0 ? t('未限制')` + `size === null || size === 0` + 4 个展示标签 + 演示数据；8 条 i18n 词条；
   node 深检 `t()`/`tf()`；构建产物含新键/新词条；happy-dom en/ja 实渲染；管道卫生 + `sh -n`。

`tests/test_observability.sh` 的 1.94 增量（仅新键，不改旧断言）：

- §2：stability 透传 8 个 `dns_cache_*=0`（该场景无缓存日志/参数）、每键恰一次、`dns_engine` 恰一次。
- §3：status 缓存行（全 0 场景）+ 源码含 `dns_cache_hit_pct` / `dns_cache_size` / `未限制`。
- §8：app.js 使用 8 个新键、缓存块静态标记、DICT 词条 8 条、node 深检、构建产物含新词条。
- §9：`sh -n` 增加 `test_cache_ui.sh`。

---

## 5. 风险 / 边界 / 已知取舍

1. **口径不是新造的**：`hit_pct` 仍是 docs/47 §1.3 的「日志行级近似」——`cached` 是记录行数（一条查询可多行），
   `forwarded` 是转发尝试行数（重试/多上游可多行），相除只是趋势；UI 已加「日志行级近似」说明，不当精确 SLA。
2. **`dns_cache_ttl` / `dns_cache_min_ttl` 是配置上下限，不是实测 TTL**：netmon 不传这两个参数 → 设备值 0 →
   UI 显示「未限制」+「0 = 未限制」小字；实际每条记录 TTL 仍不可观测（docs/47 §1.4，本轮未改）。
   不要把它读成「缓存 0 秒过期」。
3. **计数是「当前 dnsmasq 实例 / 当前日志段」**：重启或 `dns.log > 4MB` 截断后归零；UI 没有时间窗，需结合
   引擎行里的「已运行」与「重启统计」看。仅展示原始计数，未做滑动窗口。
4. **`dns_cache_size=0` 歧义**：可能是 cmdline/启动行都读不到，也可能显式 `--cache-size=0`；netmon 固定传 1000，
   设备上 0 基本是读不到 → UI 显示 `-`（不宣称缓存被禁用）。
5. **分母 0 时 hit_pct**：dns-report 定义 `cached+forwarded=0 → hit_pct=0`；UI 原样显示 `0%` 并同显
   `cached 0 · forwarded 0`，没有改写成 `-`（避免与报告值不一致）。若想把它当「未知」，可在后续同时改
   dns-report 口径 + UI，本轮保持报告契约。
6. **旧后端 / 混装**：旧 `api.sh` 不带新键 → 旧 UI 忽略未知键；新 `api.sh` + 旧 `dns-report` → 无新键，WebUI 缓存块
   不渲染、status 不出缓存行（已验证）。反向新 WebUI + 旧 api.sh → `dns_cache_*` 缺失 → 同样不渲染。
7. **`status.sh` 缓存行是中文 CLI**：与 status 其他行一致，不参与 WebUI i18n；en/ja 词条只覆盖 WebUI。
8. **未改文档索引 / HANDOFF / module.prop**：docs/README 索引未加 54（写范围外，lead 集成时补）；
   未 bump 版本（仍 1.93）；未 commit；未跑全量；未碰任何被约束的 Go / stabilityd / manifest / clients / dhcpdns / dns-rtt / dnswatch 文件。
9. **构建产物与源码同步**：hash 从 `index-DTPtwkms.js` → `index-D-qkiWUT.js`；后续任何 `webui/src` 改动都要重新
   `cd webui && npm run build:mod`，否则 `test_observability.sh` / `test_cache_ui.sh` 的产物断言会报「未重建」。

---

## 6. 真机检查步骤（lead 部署后）

前置：把本轮文件（`webroot/api.sh`、`webroot/index.html`、`webroot/assets/index-D-qkiWUT.js`、`tools/status.sh`）
随包部署；`webroot/assets/index-DTPtwkms.js` **不要**再留（`clean-assets` 已删，打包前确认无残留）。

```sh
# 1) 设备上 dns-report 新键（应有 8 行；设备正常预期 size=1000, ttl=0, min_ttl=0）
sh tools/dns-report.sh | grep '^dns_cache_'

# 2) stability 透传（应与上面 8 行逐字一致；旧键仍在）
sh webroot/api.sh stability | grep '^dns_cache_'
sh webroot/api.sh stability | grep -c '^dns_pid='          # 期望 0
sh webroot/api.sh dnshealth | grep '^dns_cache_'           # 原样透传，同样 8 行

# 3) status 一行（ttl=0 → 未限制；size=0 时显示 -）
sh tools/status.sh | sed -n '/== DNS \/ 看门狗 ==/,/== 监督 ==/p'

# 4) WebUI（KernelSU WebUI）：状态页 → 稳定性卡 → DNS 可观测性 → DNS 缓存
#    - 中文：DNS 缓存 / 缓存命中率 / 日志行级近似 / 查询数 / 缓存大小 / 缓存 TTL / 未限制
#    - 切换 en / ja 后全量翻译，不残留中文；切回中文正常
#    - 设备真实快照（docs/47 lead 实测）：hit_pct 约 11%（queries=64 queries_a=54 cached=8 forwarded=62 size=1000 ttl=0）
#    - 打开几个网页/多次 DNS 查询后下拉/重进状态页，看 queries、cached、forwarded 增长；hit_pct 随之变化
#    - 重启 DNS（dns_restart / dns-proxy 重启）后计数归零、size 仍 1000、ttl 仍 0

# 5) 未知值分支（可选）：临时让 dnsmasq 不在 + 日志里无 started 行（或清空 dns.pid/cmdline 的测试环境）
#    → WebUI 缓存大小显示 '-'；status 显示 size=-
```

手工对拍（可选）：`awk '/query\[/ {q++} / cached / {c++} / forwarded / {f++} END {print q,c,f}' /data/local/tmp/ah_net/dns.log`
与 `dns-report` 的 `dns_cache_queries/cached/forwarded` 对照（注意旧/新 `dnsmasq[pid]:` 两种前缀；口径见 docs/47 §1.5）。

回退：恢复旧 `webroot/api.sh` + 旧 `webroot/assets` + 旧 `index.html`（旧 UI 会忽略未知键，新 `dns-report` 不破坏旧 API）；
`tools/status.sh` 恢复旧文件即可；都不改数据库/配置，无状态迁移。

---

## 8. lead 集成后记（1.94）

- 设备 20:59（1.94，webroot 新资产 `index-D-qkiWUT.js`，旧 `index-DTPtwkms.js` 已删）：`webroot/api.sh stability` 透传 8 键：`dns_cache_queries=1442 dns_cache_queries_a=1209 dns_cache_cached=90 dns_cache_forwarded=1218 dns_cache_hit_pct=7 dns_cache_size=1000 dns_cache_ttl=0 dns_cache_min_ttl=0`；`tools/status.sh`：`缓存: 命中率 7% (cached=90 / forwarded=1219)  查询 1443 (A 1210)  size=1000  TTL 上限=未限制 下限=未限制`；`smoke --live` 166/0；`audit in sync`。
- 测试：Windows `test_cache_ui` 152/0、`test_observability` 269/0、`test_cache_metrics` 119/0；WSL dash `test_cache_ui` 151/0（无 node 少 1 条）、observability 269/0；WebUI `check:schema`/`check:i18n`/`smoke.mjs` 通过（Node 24）。
- 真机 WebUI 页面未在浏览器实看（KernelSU WebUI 由用户/宿主打开）；只验证 API/status/构建产物/静态与 happy-dom 渲染。命中率仍为日志行级近似，TTL 仍是上下限（0=未限制）。

