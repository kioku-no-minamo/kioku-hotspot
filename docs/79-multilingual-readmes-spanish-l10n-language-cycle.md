# 79. 2.07：README 五语 + WebUI 西语 l10n + 语言按钮循环修复

> [← 返回文档索引](README.md) · [← 78 fail-open 恢复确认与 DNS 告警拆分](78-failopen-recovery-confirm-and-dns-alert-split.md)
>
> 2026-12-24（版本 **2.07**，`versionCode=207`）。这一轮不加功能：整理 README / 文档的
> 过时内容，为 README 增加 Español 与 Latina，给 WebUI 补完整西语 l10n，并修掉顶栏语言按钮
> 在系统为英文时出现 `English → 中文 → English` 的重复循环。

## 1. 文档整理（过时内容收敛）

- **README 五语**：`README.md` / `README.zh.md` / `README.ja.md` 顶部语言栏加入
  `README.es.md`（Español）与 `README.la.md`（Latina）；五份 README 互相链接，结构/标题数
  一致（8 个二级标题）。新增两版是完整翻译（含快速开始、文档表、模块树注释、隐私、许可）。
- **README 版本记录收敛**：三份旧 README 的巨型逐版表已过时且语言混杂（英文版的 2.0x
  部分行仍是中文；zh/ja 停在 1.75，footer 还写 1.74）。现在五份 README 只保留最近的
  2.07 / 2.06 / 2.05 / 2.04 / 2.03 条目（当前语言），完整历史归档到：
  - `docs/CHANGELOG.md`（English，1.0–2.06，原样移出，含 2.0x 中文行）
  - `docs/CHANGELOG.zh.md`（中文，截至 1.75）
  - `docs/CHANGELOG.ja.md`（日本語，1.75 まで）
- `README.md` 顺带修掉旧品牌残留：manager「Superuser」里应启用 **Kioku Hotspot**（2.04
  已改名；中文/日文版原本正确）；模块布局里 `docs/` 数量从 `01–16` 更新为 `01–79`，
  README 说明改为 `README*.md` 多语言。
- `docs/README.md`：按编号重排 01–78（原先 78 排在 77 前、21 落最后）；顶部标当前版本
  2.07 与「常青参考 / 历史审计记录」边界；加入最近修复与多语言入口；新增「历史归档」小节
  链接三份 CHANGELOG；footer 从 1.74 更新到 2.07。
- 过时说明修正：
  - `docs/03-operations.md` §6.4 语言列表改为中/日/英/西 + 拉丁覆盖，写清语言按钮新循环、
    `auto` 不再独立一档；删除「运行日志卡不翻译」的旧说法（实际 `LOG_RULES` 支持中/日/西）。
  - `docs/04-internals.md` §7.19：DICT/RULES 列为 en/ja/es 三列，LOG_RULES 英文→中/日/西，
    拉丁走 `latin.js` 覆盖层；§7.21 smoke 断言改为 en/es/la + 语言循环。
  - `docs/13-git-history.md` §13.6：远端从过期 VPS 地址改为 GitHub
    `git@github.com:kioku-no-minamo/kioku-hotspot.git`，并注明多远端逐个推送。
  - `docs/23-demo-mode.md`：DEMO_LOG 说明补西语。
- 打包白名单 `tools/package.sh` 纳入 `README.es.md` / `README.la.md`；`docs/` 目录整体打包，
  三份 CHANGELOG 归档与 docs/79 自动随包。

## 2. WebUI Spanish（es）l10n

完整 l10n 不是覆盖层：`webui/src/lib/spanish-data.js`（生成物）提供四份数据，`i18n.js`
把西语并入现有结构：

| 数据 | 数量 | 说明 |
| :--- | ---: | :--- |
| `ES_DICT` → `DICT[k][2]` | 773 | 中文源文 → 西语；schema 文案 + 全部 UI 文案 |
| `ES_RULES` → `RULES[i][3]` | 46 | 动态规则（`7 条规则`、`3 秒前`、信号/空闲……），占位符 `{1}` 对齐 |
| `ES_LOG_RULES` → `LOG_RULES[i][3]` | 207 | 英文运行日志 → 西语（日志卡逐行走 `t()`） |
| `ES_UNITS` → `UNITS[k][2]` | 16 | 单位（秒/分钟/米/轮/天/字节……） |

- `curLang()` 自动识别 `es*` 系统语言；`langCol()` 统一映射 en=0/ja=1/es=2；
  `t()`/`tf()`/`unit()`/`localizeDom()` 都走三列；`trLog(s,3)` 负责英文日志 → 西语。
- 西语按「中文源文 → 英语参考 → 西语」翻译，再统一术语：
  `punto de acceso`（hotspot）、`demonio`（daemon）、`geocerca`、`lista de permitidos`、
  `modo forzado`、`ubicación`；技术标识/路径/CLI 参数保持原样。
- 生成流程在 `webui/.es-l10n/`（仅开发期，不入库）：分块输入 → 子代理翻译 → `merge.mjs`
  校验 key 覆盖、非空、无 CJK、占位符集合一致后生成 `spanish-data.js`。
  校验失败不会写出数据文件。
- `webui/tools/check-i18n.mjs`：DICT 从 `[en,ja]` 二元组升级为 `[en,ja,es]` 三元组，
  `checkRuntime` 增跑 `es`，UNITS 也要三列；self-test 补西语空译文场景。241 条 schema 文案
  en/ja/es 实测全部通过。
- `webui/smoke.mjs`：新增全页面西语检查（5 页无中文残留、日志行是西语）与拉丁/英文复查；
  语言按钮循环单独断言。

## 3. 语言按钮循环修复

旧逻辑（`app.js`）：
```js
const order = ['auto', 'zh', 'en', 'ja', 'la'];
```
`auto` 解析成系统语言；系统为英文时实际看到：
`English(auto) → 中文 → English → 日本語 → Latina`，English 紧邻中文后重复，且 `auto` 与
显式 English 占了两档。

新逻辑：
```js
const order = ['zh', 'ja', 'es', 'la', 'en']; // 与 README 语言栏的循环顺序一致
const cur = curLang();                        // auto 先解析为实际系统语言
```
- 手动循环只走 5 个具体语言：`中文 → 日本語 → Español → Latina → English → 中文……`
- 系统为英文（最常见）时：初始 `auto` 显示 English，第一次点击进入 中文，之后是 日本語、
  Español、Latina、English，不再出现 `中文 → English` 的重复。
- `auto` 只作为首次跟随系统的默认值；点击后保存具体语言到 localStorage。历史存档里的
  `auto` 仍有效（按 `curLang()` 映射到系统的实际语言，再继续循环）。
- 语言顺序与 README 顶栏一致：`English | 简体中文 | 日本語 | Español | Latina`。

## 4. 验证

- 目标测试：`test_i18n_docs` 新增五语 README / 归档 / docs 整理 / 西语数据 / 循环断言；
  `test_license` 扩到五语 README 并核对 package 白名单；`test_webui_schema` 的
  check-i18n en/ja/es + self-test；`test_observability` 同步。
- WebUI：`npm run check:schema`、`npm run check:i18n`、`node webui/smoke.mjs`（含
  Español 五页无中文、西语日志、`auto(en)→zh→ja→es→la→en` 循环）全部通过。
- WSL 全量 `sh tests/run.sh`（`git archive HEAD` 临时副本 + 本轮工作区改动）：
  **51 个测试文件 / 6906 通过 / 0 失败**；新增 `test_i18n_docs.sh` 在 WSL 为 107/0，
  Windows（有 Node 深检）为 108/0。`test_license.sh`、`test_webui_schema.sh`、
  `test_observability.sh`、`test_cache_ui.sh`、`test_cache_metrics.sh` 均 0 失败。
- 真机部署后核对新 bundle、README/docs 文件、构建号与 WebUI 语言按钮。

## 5. 文件

- 文档：`README.md`、`README.zh.md`、`README.ja.md`、新增 `README.es.md` / `README.la.md`；
  `docs/README.md`、`docs/03`、`docs/04`、`docs/13`、`docs/23`、新增 `docs/79`；
  新增 `docs/CHANGELOG*.md`；`HANDOFF.md`、`module.prop`。
- WebUI：`webui/src/lib/i18n.js`、新增 `spanish-data.js`、`webui/src/app.js`、
  `webui/tools/check-i18n.mjs`、`webui/smoke.mjs`；重建 `webroot/assets/index-*.js`。
- 构建/测试：`tools/package.sh`、`tests/test_i18n_docs.sh`、`tests/test_license.sh`、
  `tests/test_observability.sh`、`.github/workflows/ci.yml`。
