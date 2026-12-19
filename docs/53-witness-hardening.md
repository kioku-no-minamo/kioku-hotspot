# 53. witness 加固（1.94）：去静默 TOFU + 基线标记 + bootstrap + guard fail-closed + 周期复核（2026-12-19）

> 承接 `docs/47-cache-witness-vpn-audit.md` §2（witness 局限审计）、`docs/29-rectification-2026-12-17.md` §5.6、
> `docs/30-leftovers-2026-12-17.md` §4。只动发布完整性链路（`tools/manifest.sh`、`customize.sh`、`service.sh`、
> `conf/service.d/99-auto-hotspot-integrity.sh`、`uninstall.sh`、测试 / 本文），**不改 `module.prop`/版本、不改
> stabilityd/supervisor/ahnetd 等**；未 commit、未 SSH、未跑全量。
>
> 路径说明：任务书写的是 `tools/service.sh` / `companion/**`；仓库里的实际路径是**根目录 `service.sh`** 与
> **`conf/service.d/99-auto-hotspot-integrity.sh`**（均按实际路径修改）。`uninstall.sh` 不在最初写范围列表里，
> 但基线标记必须随卸载清理，做了最小改动（见 §9）。

## 0. 一句话结论

1. **verify 不再静默 TOFU**：双 witness 缺失/为空时不再“当前 manifest 自洽就写成新基线”，而是
   `ok=0` / `reason=witness_missing`，写 `integrity.json`（ok=0、expected 为空），并向**同一个 alert 文件**追加
   一行 `ah-integrity ... baseline=1|0`，exit 1。首次部署与恢复只走两个明确入口：
   **安装期 `customize.sh`** 或显式 **`sh tools/manifest.sh bootstrap`**。
2. **“已建立基线”标记（marker）**：`/data/adb/auto_hotspot.manifest.baseline`（`AH_MANIFEST_BASELINE` 可覆盖）
   + `$AH_STATE_DIR/manifest.baseline` 镜像；安装 / bootstrap / verify 成功补写时写入；卸载清理。
   **marker + witness 全丢也 fail-closed**（不会把当前树当首装）。
3. **guard 可 fail-closed**：`manifest_missing` / `manifest_mismatch` / `hasher_missing` / “有 marker 但 witness
   缺失” → 仍写 alert，且 **exit 1**；**无 marker 的 witness_missing**（旧安装/升级迁移路径）→ 写 alert、
   **exit 0**。按 KernelSU 文档，`service.d` 属 `late_start service` 阶段（NON-BLOCKING，与启动并行）；
   预期非 0 退出码不阻塞开机，详见 §6 风险评估（未真机实测）。
4. **周期复核**：`tools/manifest.sh watch` 由 `service.sh` 在开机 verify 之后以后台子进程拉起，默认每
   **1800s** 跑一次 verify（失败写 integrity + alert）；`AH_INTEGRITY_RECHECK_S=0` 关闭；模块目录消失或
   uninstall 留下 `/data/local/tmp/auto_hotspot.service.stop` 后退出。另提供一次性 `manifest.sh guard`。
5. 首次安装、正常 verify、升级（仅 legacy witness）、标记丢失、损坏 witness、双删、bootstrap 恢复、写失败、
   guard fail-closed、周期复核均已有离线测试（§7）。
6. **边界不变**：marker 只是“基线建立过”的旗标，不是秘密/签名；同机 root 仍可把 marker + witness + alert
   一起删/改。本次是抬高“删两个文件 → 重启洗白”的成本，**不是**防同机 root 的安全边界。带外/签名锚点未做。

## 1. 问题回放（docs/47 §2 的三处缺口）

| 缺口 | 旧行为（1.93） | 本轮的修法 |
| :--- | :--- | :--- |
| 双 witness 被删 → verify 静默 TOFU | `service.sh` 开机 verify 走“无 witness 且自校验通过 → 写双 witness 基线”，`integrity.json` 变 `ok=1`；guard 虽然留过一行 `witness_missing` alert，但 root 删掉 alert 就无痕迹 | verify 在 expected 为空时**永远** fail-closed（`witness_missing` + alert + `ok=0`），不再写 witness/marker；要恢复只能 `bootstrap` 或重装 |
| 只在开机校验 | 运行中被替换的文件要等下次开机 / 手动 smoke / drill 才暴露；`checked_ts` 可能很旧 | `service.sh` 开机后拉起 `manifest.sh watch`，默认每 1800s verify 一次，刷新 `checked_ts`，失败追加 alert |
| guard 只告警 exit 0 | `manifest_mismatch/manifest_missing/witness_missing` 一律 exit 0，调用方无法区分 | 有 marker 的失败一律 exit 1；`manifest_missing`/`manifest_mismatch`/`hasher_missing` 也无条件 exit 1；仅“无 marker 的 witness_missing”保留 exit 0 兼容旧安装 |

## 2. 基线标记（marker）

- external：`${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}`（与 external witness 同目录，
  不随模块目录整目录替换 / `/data/local/tmp` 清理丢失）。
- state 镜像：`${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.baseline`（与 legacy witness 同目录）。
- 内容：单行 `baseline=1 buildId=<buildId> ts=<epoch>`（只作“已建立过基线”旗标 + 诊断；**不是**期望摘要，
  也**不是**签名；判定只看文件非空）。
- 读取：`-s external || -s state镜像` 任一非空 → `baseline=1`。
- 写入时机（只有这些）：
  1. `customize.sh` 安装期：**至少一份 witness 写成功**后写 external + state 两份 marker；双 witness 都写失败
     → 不写 marker，并打印 `未建立基线（启动校验将 fail-closed: witness_missing）` + bootstrap 提示；
  2. `manifest.sh bootstrap`：自检通过且至少一份 witness 写成功后，重写双 witness + 双 marker；
  3. `manifest.sh verify` 通过时：若 marker 缺失则补写（升级 / 标记丢失自愈；已有 marker 不动，写失败只告警）。
- 清理：`uninstall.sh` 的 `_ah_cleanup_release_files`（正常卸载末尾 + `--cleanup-release-files`）删除
  external/state 两份 marker；同时仍删 witness、alert、内容含 `ah-integrity` 的 service.d 守卫。
- 生命周期：升级时整个模块目录被替换，marker 在模块目录之外、由新包的 `customize.sh` 重写；
  整目录回滚到旧版不会带走 marker（新版 guard 仍能据此 exit 1）。

## 3. `manifest.sh verify` 新状态机

判定顺序：先读 external witness（非空优先）→ 再回退 legacy；再按 manifest 逐文件校验（逻辑未改）。

| 场景 | 旧 | 新（1.94） |
| :--- | :--- | :--- |
| 安装后正常 verify（witness 匹配 + 文件自洽） | ok=1，静默 | ok=1；补写缺失 marker；不写 alert |
| 双 witness 缺失 / 全为空白（即使 marker 也在） | **ok=1 + 写双 witness（TOFU）** | **ok=0，reason=witness_missing**；expected 为空；不写任何 witness/marker；写 integrity + alert；exit 1；stderr 提示 bootstrap |
| marker 丢失但 witness 仍在、匹配 | ok=1 | ok=1 + 补回双 marker；不写 alert |
| 旧安装仅 legacy witness（升级路径） | 通过 + 补 external | 通过 + 补 external + 补 marker |
| external 命中、legacy 缺失 | 通过 + 补 legacy | 通过 + 补 legacy + 补 marker |
| external 与 legacy 不符（external 优先） | witness_mismatch，不覆盖 | 同旧（另写 alert：`reason=witness_mismatch`；`baseline=1` 若已建基线） |
| external 正确、legacy 是旧值 | 通过，不覆盖 legacy | 同旧 |
| 文件被改/删（witness 仍匹配旧基线） | files_changed / files_missing | 同旧；另写 alert |
| manifest 缺失 / 损坏 | missing_manifest / invalid_manifest（changed=1 哨兵） | 同旧；另写 alert；若此时 expected 也为空，verify 的 reason 记为 `witness_missing`（与 guard 先查 witness 的次序一致） |
| 双 witness 都写不进去 | 无 witness 时 `witness_write_failed` | 该写入只发生在 **bootstrap**：两份都失败 → `witness_write_failed`，不写 marker，exit 1，不假装建基线 |
| 空白/截断/垃圾 witness | 空白=缺失（旧会 TOFU），垃圾=witness_mismatch | 空白=缺失 → fail-closed `witness_missing`；垃圾/截断/长度不对 → `witness_mismatch`，**不覆盖**任何一份 |

退出码：`ok=1` → 0；`ok=0` → 1；用法错误 → 2。

**`integrity.json` schema 未改**（`conf/schema/integrity.schema` 仍是 7 个字段）：fail-closed 时
`ok=0, expected="", actual=<当前 manifest 摘要>, missing/changed/extra/checked_ts` 照写，且 `state_valid integrity` 通过。
`reason` 不落盘（schema 无字段），只出现在 stdout 与 alert 行；`manifest.sh status` 输出不变。

## 4. 接口

### 4.1 命令

| 命令 | 语义 | 退出码 |
| :--- | :--- | :--- |
| `sh tools/manifest.sh generate <dir>` | 不变（仅打包暂存区） | 0/1/2 |
| `sh tools/manifest.sh verify [--root DIR]` | 校验；**双 witness 缺失 fail-closed**；通过时补镜像/补 marker；失败写 integrity + alert | 0/1/2 |
| `sh tools/manifest.sh bootstrap [--root DIR]` | **显式（重新）锚定基线**：先本地自检（文件 must missing=0/changed=0/hash ok；manifest 必须存在/可解析），通过才覆盖双 witness + 双 marker；自检不过 → 拒绝（不写 witness/marker），reason=`files_missing|files_changed|hash_error|missing_manifest|invalid_manifest`；两份 witness 都写失败 → `witness_write_failed` | 0/1/2 |
| `sh tools/manifest.sh guard [--root DIR]` | 一次性复核：成功静默；失败把 verify 结论打到 stderr（verify 已写 integrity + alert），exit 1 | 0/1/2 |
| `sh tools/manifest.sh watch [--root DIR] [--interval SEC]` | 阻塞循环：每 interval 秒 verify（失败写 integrity + alert）；模块目录消失 / stop 标记出现 / interval=0 → 退出 | 0 |
| `sh tools/manifest.sh status` | 不变；`ok=1` 才 exit 0 | 0/1 |

`bootstrap` 是**显式**恢复入口：它会在旧 witness 不符时也重置为当前自洽树。只应在确认当前模块文件可信
（例如对照正式发布包 / 重新安装）后手动运行；它不是防 root 的授权机制。

### 4.2 环境变量（测试/排障覆盖，默认都在真实路径）

| 变量 | 默认 | 用途 |
| :--- | :--- | :--- |
| `AH_MANIFEST_WITNESS` | `/data/adb/auto_hotspot.manifest.expected` | external witness（原有） |
| `AH_MANIFEST_BASELINE` | `/data/adb/auto_hotspot.manifest.baseline` | **新增**：external 基线标记 |
| `AH_STATE_DIR` | `/data/local/tmp/ah_state` | legacy witness / state marker / integrity.json 目录（原有） |
| `AH_GUARD_ALERT` | `/data/adb/auto_hotspot.integrity.alert` | alert 文件；**`manifest.sh verify` 现在也写同一个文件**（原有 guard/uninstall 变量） |
| `AH_INTEGRITY_RECHECK_S` | `1800` | `watch` 周期秒数；`0` 关闭（`service.sh` 原样透传） |
| `AH_INTEGRITY_RECHECK_STOP` | `/data/local/tmp/auto_hotspot.service.stop` | `watch` 停止标记（uninstall 会写） |
| `AH_GUARD_MOD` / `AH_GUARD_LEGACY` / `AH_GUARD_ALERT` | 原样 | guard 测试覆盖（原有） |

### 4.3 alert 行（guard 与 manifest verify 统一格式，append-only）

```text
<ISO8601 ts> ah-integrity reason=<reason> mod=<root> witness=<external|legacy|none> expected=<...|-> actual=<...|-> baseline=<0|1>
```

- `baseline=1` 表示当时 external/state 任一 marker 非空；`baseline=0` 用于区分“旧安装/未建基线”（fail-open 兼容路径）。
- `reason`：verify/bootstrap 用 `witness_missing | witness_mismatch | files_missing | files_changed | hash_error | invalid_manifest | missing_manifest | witness_write_failed | verify_failed`；
  guard 沿用 `witness_missing | manifest_missing | manifest_mismatch | hasher_missing`（两套命名在 1.93 已存在，未统一，避免破坏既有断言）。
- 写 alert 失败不会改变 verify/guard 的结果；告警文件只追加、不清空（成功后也不清历史）。

## 5. guard（`conf/service.d/99-auto-hotspot-integrity.sh`）行为矩阵

| 条件 | alert | 退出码（旧 → 新） |
| :--- | :--- | :--- |
| witness 匹配（external 优先；external 空才回退 legacy） | 不写 | 0 → 0（静默） |
| external 不符（即使 legacy 正确） | `manifest_mismatch` | 0 → **1** |
| manifest 缺失 | `manifest_missing` | 0 → **1** |
| `hasher_missing` | `hasher_missing` | 0 → **1** |
| 双 witness 缺失 + **有 marker** | `witness_missing`（`baseline=1`） | 0 → **1** |
| 双 witness 缺失 + **无 marker**（旧安装/升级兼容） | `witness_missing`（`baseline=0`） | 0 → 0 |
| 损坏/截断/垃圾 witness | `manifest_mismatch` | 0 → **1**；不覆盖 witness |
| 空白 witness 文件 | 视同缺失（external 空则回退 legacy；两者都空 → witness_missing） | 同上 |

- 守卫仍**不 source / 不执行模块目录代码**，只算 `manifest.sha256` 摘要；新增只读两个 marker 文件是否存在。
- 仍永不修改模块、不杀进程；告警写入/日志失败全部忽略。

## 6. fail-closed 退出码的风险评估（如实）

- **为什么不阻塞开机**：[KernelSU Module guide — Boot scripts](https://kernelsu.org/guide/module.html#boot-scripts)
  明确：`/data/adb/service.d` 属 **late_start service 模式**，“This stage is NON-BLOCKING. Your script runs in
  parallel with the rest of the booting process.”；`service.d` 脚本没有“退出码决定启动成功”的语义，本仓库
  既有 `tunshare-boot.sh` 也在同一目录。守卫的失败路径没有任何 `sleep`/阻塞调用，`exit 1` 与 `exit 0` 的
  耗时相同。因此 `exit≠0` 只影响**调用方**（手工运行、测试、将来 supervisor/巡检）。
- **没有在真机验证**（约束：不 SSH）。若某个 root 管理器/封装脚本把 service.d 非 0 当失败重试，最坏影响是
  多跑几次只读守卫；回退方法：把 `conf/service.d/99-auto-hotspot-integrity.sh` 的失败 `exit 1` 改回 `exit 0`
  （或直接还原本文件），marker/verify 加固不受影响。
- **兼容旧安装**：旧版本（1.76–1.93）升级到 1.94：全新安装/升级都会先跑新 `customize.sh`，它写双 witness +
  双 marker，然后 verify → ok=1；无需额外操作。**没有 marker 也没有 witness** 的旧/手工安装，verify 会
  fail-closed（`witness_missing`），此时按提示运行一次 `sh tools/manifest.sh bootstrap` 即可（不会阻塞启动，
  只是 `integrity.json` 显示 ok=0 + alert）。
- **不接受自动 TOFU 的代价**：任何绕过 `customize.sh` 的手工部署（tar 覆盖、脚本拷贝）且没有 legacy witness
  的环境，`verify` 首次会失败，必须显式 bootstrap。这是本轮的**有意行为**，已在 §10 真机步骤里写明。

## 7. 测试

测试环境：WSL Ubuntu `/bin/sh` = dash（与 CI `shell` job 同 shell）；本机 Windows/MSYS 直接跑
`test_manifest.sh` 在改动前就有 14 个环境性失败（portable-git `sh` 缺 `mv`/`chmod` 等），故以 WSL 结果为准。

| 测试 | 结果 | 说明 |
| :--- | :--- | :--- |
| `sh tests/test_manifest.sh` | **190 / 0**（旧 146） | 原 146 条保留语义；首跑改为 fail-closed + bootstrap；双删 fail-closed / 全丢 / bootstrap 恢复 / 写失败；customize 安装写 marker、重装更新 marker、external 写失败仍更新 marker + legacy |
| `sh tests/test_guard.sh` | **86 / 0**（旧 66） | 原 match/legacy/md5/回退/告警格式断言保留；失败退出码改为 fail-closed；无 marker 兼容 exit 0；有 marker / state 镜像 marker → exit 1；截断 witness；uninstall 清理 marker |
| `sh tests/test_witness_hardening.sh`（新） | **170 / 0** | 去 TOFU、marker 自愈、legacy-only/external-only、损坏/空白 witness、bootstrap 自检拒绝（files_changed/files_missing/missing_manifest）、bootstrap 重置不符 witness、写失败、guard 各分支、`manifest.sh guard`、`manifest.sh watch` 周期发现 + stop 退出 + interval=0、service.sh 静态接线 |
| `sh tests/test_drill_static.sh` / `test_soak.sh` / `test_dns_rtt.sh` / `test_ownership.sh` | 75/0、44/0、73/0、69/0 | 受 service.sh 静态断言影响的相关测试 |
| `sh tools/smoke.sh --root .`（离线静态） | 124 通过 / **2 失败**（仅缺 `/system/bin/iptables`、`/system/bin/ip`，与 CI 允许项一致） | 未改 smoke.sh；`manifest.sh` 语法/管道卫生门禁通过 |

未跑 `sh tests/run.sh` 全量（约束），未跑 Go / WebUI job；新增测试文件会被 `tests/run.sh` 的 `test_*.sh`
自动发现，CI 注释里的文件数/断言数未改（`.github/workflows/ci.yml` 不在写范围）。

## 8. 谁调用了 verify / 行为变化影响面

- `service.sh` 开机 verify（保留）→ 失败现在会写 alert；双 witness 缺失不再重建基线。
- `service.sh` 新增后台 `manifest.sh watch`（默认 1800s）→ 运行期复核；见 §9。
- `customize.sh` 安装期：写双 witness + 双 marker，再 verify；双 witness 都失败时不再承诺“启动后自行建基线”，
  改为打印 fail-closed 提示 + bootstrap 命令。
- `tools/smoke.sh --live` / `tools/drill.sh manifest-check` / `webroot/api.sh`：仍调用 `verify`（未改）；
  在失败场景下 verify 现在会多写一行 alert（`smoke --live` 随后会报“存在完整性告警”）。`smoke --live` 的
  外部 witness/守卫/alert 既有断言保持有效；**未新增 marker 检查**（smoke.sh 不在写范围），真机步骤里用
  `ls`/`cat` 手工核对。
- `tools/dns-report`、`stabilityd`、`ahnetd`、`netctl`、`dhcpdns`、`vpnprobe` 等未触碰。

## 9. 改动文件清单（全部未 commit）

| 文件 | 改动 |
| :--- | :--- |
| `tools/manifest.sh` | 新增 marker 路径/告警 helper、去 TOFU 状态机、`bootstrap`/`guard`/`watch` 子命令、`_manifest_load_state` 缺失时不再中断（周期复核遇到整目录回滚仍能告警）、verify 失败写 alert；`status` 语义不变 |
| `customize.sh` | `_ah_write_line` 原子写；至少一份 witness 成功即写 external + state marker；双失败不写 marker 并提示 bootstrap；输出/注释更新 |
| `conf/service.d/99-auto-hotspot-integrity.sh` | 基线标记判定（`AH_MANIFEST_BASELINE` + `AH_STATE_DIR/manifest.baseline`）；失败 exit 1 / 无 marker witness_missing exit 0；alert 增加 `baseline=` |
| `service.sh` | 注释更新；开机 verify 之后后台拉起 `manifest.sh watch`（`AH_INTEGRITY_RECHECK_S=0` 关闭） |
| `uninstall.sh` | `_ah_cleanup_release_files` 增删 external/state 两份基线标记（最小改动，任务书写范围外但卸载必需） |
| `tests/test_manifest.sh` | 190 断言（适配去 TOFU、bootstrap、marker、customize 安装期） |
| `tests/test_guard.sh` | 86 断言（fail-closed 退出码、marker、截断 witness、uninstall 清理） |
| `tests/test_witness_hardening.sh`（新） | 170 断言（见 §7） |
| `docs/53-witness-hardening.md`（新，本文） | 设计/接口/测试/风险/真机步骤 |

**未改**：`module.prop`、版本号、`tools/smoke.sh`、`docs/README` 索引、`stabilityd`、`supervisor.sh`、
`src/ahnetd`、`clients/netctl/diy`、`dhcpdns`、`dns-report`、`vpnprobe`、`conf/schema/integrity.schema`、
`.github/workflows/ci.yml`。

**回退**：改动均为工作区未提交修改；`git diff` 可逐文件审阅；单文件 `git checkout -- <path>` 可回退；
`tests/test_witness_hardening.sh` 与本文为新增文件，删除即可。无数据库/外部状态迁移；真机回退见 §10.7。

## 10. 真机部署验证步骤（lead 执行；本轮未 SSH）

> 目标机：OnePlus 15T / Android 16 / KernelSU（PLZ110）。以下路径均为默认值。**先备份再演练**。

### 10.1 部署前备份 / 基线记录

```sh
MOD=/data/adb/modules/auto_hotspot
BK=/data/local/tmp/ah_witness_hardening_backup
mkdir -p "$BK"
cp -f "$MOD/manifest.sha256" "$MOD/module.prop" "$BK/" 2>/dev/null
cp -f /data/adb/auto_hotspot.manifest.expected "$BK/ext.expected" 2>/dev/null
cp -f /data/adb/auto_hotspot.manifest.baseline "$BK/ext.baseline" 2>/dev/null
cp -f /data/local/tmp/ah_state/manifest.expected "$BK/legacy.expected" 2>/dev/null
cp -f /data/local/tmp/ah_state/manifest.baseline "$BK/legacy.baseline" 2>/dev/null
cp -f /data/adb/auto_hotspot.integrity.alert "$BK/alert" 2>/dev/null
sh "$MOD/tools/manifest.sh" status; echo "status rc=$?"
```

### 10.2 构建/刷入（lead 统一做；本轮未改 module.prop）

- `sh tools/package.sh` 打 zip（确认 `docs/53-witness-hardening.md` 与新版 `tools/manifest.sh` 在包内），
  KernelSU 刷入/重启。确认 `customize.sh` 输出含：
  - `- 已记录发布指纹 buildId=<new>`
  - `- manifest 校验通过`
  - `- 已安装独立完整性守卫（/data/adb/service.d/99-auto-hotspot-integrity.sh）`
- 预期新文件：`/data/adb/auto_hotspot.manifest.baseline`、`/data/local/tmp/ah_state/manifest.baseline`
  （各一行 `baseline=1 buildId=<new> ts=...`）。

### 10.3 安装后正常路径

```sh
MOD=/data/adb/modules/auto_hotspot
cat /data/adb/auto_hotspot.manifest.baseline
cat /data/local/tmp/ah_state/manifest.baseline
cat /data/adb/auto_hotspot.manifest.expected
cat /data/local/tmp/ah_state/manifest.expected
sh "$MOD/tools/manifest.sh" verify; echo "verify rc=$?"          # 期望 ok=1 rc=0
sh "$MOD/tools/manifest.sh" status; echo "status rc=$?"          # ok=1
sh "$MOD/tools/manifest.sh" guard; echo "guard rc=$?"            # 静默 rc=0
sh /data/adb/service.d/99-auto-hotspot-integrity.sh; echo "svc guard rc=$?"   # 静默 rc=0
sh "$MOD/tools/smoke.sh" --live | grep -E 'witness|守卫|完整性|发布指纹'
# 期望：外部 witness 一致、service.d 守卫已安装、无 integrity 告警文件、发布指纹校验通过
ps -ef | grep 'manifest.sh watch' | grep -v grep                 # 应能看到开机拉起的后台循环
```

### 10.4 fail-closed 演练（可控；先备份，演练后恢复）

```sh
MOD=/data/adb/modules/auto_hotspot
cp -f /data/adb/auto_hotspot.manifest.expected /data/local/tmp/ah_extw.bak
cp -f /data/local/tmp/ah_state/manifest.expected /data/local/tmp/ah_legw.bak
rm -f /data/adb/auto_hotspot.manifest.expected /data/local/tmp/ah_state/manifest.expected
sh "$MOD/tools/manifest.sh" verify; echo "verify rc=$?"
#   期望 rc=1；stdout: manifest verify: ok=0 ... expected= actual=<digest> reason=witness_missing
#   stderr 提示 bootstrap；integrity.json ok=0；alert 追加 reason=witness_missing ... baseline=1
ls -l /data/adb/auto_hotspot.manifest.expected /data/local/tmp/ah_state/manifest.expected 2>&1
#   期望：都不存在（verify 未重建 witness）
sh "$MOD/tools/manifest.sh" status; echo "status rc=$?"          # 期望 ok=0 rc=1
sh /data/adb/service.d/99-auto-hotspot-integrity.sh; echo "svc guard rc=$?"   # 期望 rc=1
tail -n 3 /data/adb/auto_hotspot.integrity.alert
# 显式恢复：
sh "$MOD/tools/manifest.sh" bootstrap; echo "bootstrap rc=$?"    # 期望 ok=1 rc=0
sh "$MOD/tools/manifest.sh" verify; echo "verify rc=$?"          # 期望 ok=1 rc=0
# （也可改为 cp 回备份的 witness，verify 会通过并补回 marker；演练产生的 alert 行可按需 rm 或保留留痕）
```

### 10.5 运行期周期复核（可选，缩短间隔演练）

```sh
MOD=/data/adb/modules/auto_hotspot
# 默认 1800s 太长；临时手动起 1 个 30s 间隔的 watch（不要和开机自带的那个混：仅观察 alert 是否新增）
sh "$MOD/tools/manifest.sh" watch --interval 30 >/dev/null 2>&1 &
WP=$!
sleep 2
rm -f /data/adb/auto_hotspot.manifest.expected /data/local/tmp/ah_state/manifest.expected
# 等 ≤30s：
sh "$MOD/tools/manifest.sh" status; echo "status rc=$?"      # 期望 ok=0
tail -n 1 /data/adb/auto_hotspot.integrity.alert             # 期望 reason=witness_missing ... baseline=1
kill "$WP" 2>/dev/null
sh "$MOD/tools/manifest.sh" bootstrap >/dev/null; sh "$MOD/tools/manifest.sh" verify   # 恢复 ok=1
```

> 注意：演练后把 `tail` 看到的 alert 行按需保留或清掉；开机自带的 watch 在默认 1800s 间隔下也会在下一周期
> 发现同样问题（若已 bootstrap 恢复则不会再有新告警）。

### 10.6 升级 / 卸载

- 升级：再刷一版新 build，核对新 buildId 出现在两个 marker 与 `manifest.expected`；`verify` → ok=1；
  alert 不新增。
- 卸载（或只清发布文件）：`sh uninstall.sh --cleanup-release-files` 后确认
  `/data/adb/auto_hotspot.manifest.expected`、`/data/adb/auto_hotspot.manifest.baseline`、
  `/data/adb/auto_hotspot.integrity.alert`、`/data/local/tmp/ah_state/manifest.expected`、
  `/data/local/tmp/ah_state/manifest.baseline`、`/data/adb/service.d/99-auto-hotspot-integrity.sh` 全部消失，
  其它 service.d 脚本（如 `tunshare-boot.sh`）保留。

### 10.7 回退

- 代码：`git checkout -- tools/manifest.sh customize.sh service.sh uninstall.sh conf/service.d/99-auto-hotspot-integrity.sh`
  （或按 §9 清单逐文件回退；测试/文档为新增文件可直接删除）。回退后重新打包刷入。
- 真机状态：恢复 §10.1 备份的 witness/marker；若旧版本不认识 marker 文件，保留/删除均不影响旧逻辑
  （旧代码不读 `manifest.baseline`）；删掉 marker 后旧 verify 行为与 1.93 完全一致。

## 11. 风险、局限与未做（如实）

1. **同机 root 仍可绕过**：marker 是普通 644 旗标，不是签名/秘密。root 可同时删 marker + 双 witness（4 个
   文件），此时 verify 仍 fail-closed（`witness_missing`，`baseline=0`），但 `bootstrap` 可以重新锚定到
   当前树；攻击者也能直接跑 `bootstrap`。这只把“删 2 个文件即可静默洗白”抬高为“删 4 个文件 + 显式调用
   bootstrap/重装 + 留 alert 痕迹”。带外/签名锚点（docs/47 P0/P2）**未做**。
2. **整目录回滚到 1.93 或更旧的代码**：旧代码不认 marker，仍会走旧 TOFU 逻辑；新 guard 在 `/data/adb/service.d`
   仍在，若 witness 缺失且 marker 在 → alert + exit 1；但旧代码自身无法被约束。这是代码回滚的固有边界。
3. **无 marker + 无 witness 的 verify 一律 fail-closed**：包括手工 tar 部署、没有走 `customize.sh` 的升级；
   需要显式 `bootstrap`。已在 customize 输出/verify stderr/本文写明。
4. **安装期两份 witness 都写失败**：不写 marker，customize 打印 fail-closed 提示；verify 会失败
   （witness_missing，baseline=0），修好权限后需要重装或 bootstrap。
5. **升级时 external witness 写失败但旧 external witness 仍在**：旧值会保留，legacy 已更新 → external 优先
   → `witness_mismatch`（1.93 已有 caveat；测试用路径覆盖模拟的是 external 完全缺失场景）。需要 bootstrap
   或重装恢复。可考虑后续在 customize 里当 external 写失败且旧文件存在时显式提示。
6. **重复告警**：开机时 service.d 守卫与 `service.sh` 的 verify 都可能对同一故障各追加一行 alert（格式一致、
   append-only）。周期复核在持续故障时每 1800s 追加一行（约 48 行/天，量很小，无轮转；后续可加去重/轮转）。
7. **`manifest.sh verify` 现在写 alert**：`smoke --live` / `drill manifest-check` 等只读检查在发现失败时也会
   追加 alert（属于“发现即留痕”，不是新故障）。
8. **周期复核实现边界**：未改 stabilityd/supervisor；由 `service.sh` 在开机 verify 后拉起，退出条件是模块
   目录消失 / uninstall 的 stop 标记 / interval=0；`supervisor.sh stop` 不会立刻杀掉这个正在 sleep 的循环
   （最坏一个周期后自行退出，它只读、不参与守护进程管理）。`watch` 直接调用当前进程已加载的 verify 函数，
   不重新 source 模块脚本；若运行中模块目录被替换成缺 `tools/state.sh` 的旧版，会跳过 integrity 写入但仍尝试
   alert（`manifest.sh` 已做 state.sh 缺失容错）。
9. **schema / UI 未动**：`integrity.json` 未加 `reason`/`baseline` 字段；WebUI / `api.sh stability` 仍只看到
   `ok=0`，不直接展示原因或 alert（docs/47 P2 “UI 告警”未做）。
10. **smoke.sh 未加 marker 检查**（写范围外）：真机按 §10.3 手工 `cat`/`ls` 核对；后续可在 `smoke --live`
    增加“baseline marker 存在 / 有 marker 时 witness 必须存在”的断言。
11. **未在真机验证**：没有 SSH 设备；WSL（dash）离线测试全过，Windows/MSYS 直跑 `test_manifest.sh` 的
    14 个既有环境性失败（缺 `mv`/`chmod`）与本次无关。未跑全量 `tests/run.sh`、Go、WebUI job。
12. **未改 `module.prop`/版本**（任务约束）；`docs/README` 索引未加 docs/53；`HANDOFF` 未更新；未 commit。
13. **guard 仍依赖开机 PATH**（docs/47 P1 守卫强化未做）：未改 `PATH`/绝对路径 hasher；`hasher_missing` 现在
    exit 1（之前 0）。

## 12. 复现命令（本机 WSL，2026-12-19）

```sh
cd /mnt/d/Documents/deepseek-harness/default-workspace/kioku-hotspot/.agents/worktrees/dsh-bade77c0-9e2c
for t in test_manifest test_guard test_witness_hardening test_drill_static test_soak test_dns_rtt test_ownership; do
  printf '== %s: ' "$t"; sh tests/$t.sh 2>&1 | grep -E '结果:' | tail -1
done
#   test_manifest 190/0, test_guard 86/0, test_witness_hardening 170/0,
#   test_drill_static 75/0, test_soak 44/0, test_dns_rtt 73/0, test_ownership 69/0
sh tools/smoke.sh --root . 2>&1 | grep -E '^  ✗|结果:'
#   ✗ 缺 /system/bin/iptables、✗ 缺 /system/bin/ip；结果: 通过 124 项，失败 2 项（CI 允许项）
sh -n tools/manifest.sh customize.sh service.sh uninstall.sh conf/service.d/99-auto-hotspot-integrity.sh tests/test_witness_hardening.sh
```

---

## 12. lead 集成后记（1.94）

- 真机（20:58–21:00）：部署 1.94 → `manifest.sh generate`（buildId `94-20261219T125500Z-nogit`，files=154）；因旧 witness 是 1.93，`verify` 首先按预期报 `ok=0 reason=witness_mismatch` 并写 alert / `guard_rc=1`（**fail-closed 生效**；部署脚本误把 `bootstrap .` 当位置参数，故先经历了这一轮；alert 已归档 `/data/local/tmp/ah_config_backups/integrity.alert.1.94-deploy-test.txt` 并从 alert 文件移除，非静默清除）。
- 正确执行 `sh tools/manifest.sh bootstrap`（无位置参数）→ `ok=1 buildId=94-… expected=b9c19f7a… total=154`；两份 marker 写入（`baseline=1 buildId=94-… ts=1797685155`）；`verify ok=1`；`guard rc=0`；`smoke --live` **166/0**（告警归档后）。
- `manifest.sh watch` 已启动（最终保留 1 个：pid 12241；重复启动的 25501 已 kill -9），`service.sh` 开机路径另起；默认 1800s 周期。
- 未真机演练：双 witness 删除 → witness_missing/guard rc1（离线 `test_witness_hardening` 170/0 覆盖）；卸载清理；旧安装无 marker 兼容；`service.sh` 开机 watch。真机实测了 witness_mismatch fail-closed + bootstrap 恢复 + 周期 watch 启动。
- 仍非防 root（marker 可删）；见 §风险。

