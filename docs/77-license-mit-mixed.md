# 77. 许可变更：自有代码 MIT + 第三方组件保留原许可证

> [← 返回文档索引](README.md) · [← 76 DNS S-hang 修复](76-dns-s-hang-tcp-no-daemon-fix.md) · [第三方声明](../THIRD-PARTY.md)
>
> 2026-12-24。经作者确认：项目所有代码均为作者本人原创、没有外部贡献、没有复制其他
> GPL 项目的代码。据此把**项目自有代码**的许可证从 GPL-3.0 改为 **MIT**；随包分发的
> 第三方组件不重新许可，继续保留各自的上游许可证。

## 1. 范围与边界

- **自有代码（MIT）**：shell 脚本、Go（`src/ahnetd`）、Java/C 源码、WebUI 源码与构建
  产物中的自有部分、文档、测试、配置。见仓库根 [`LICENSE`](../LICENSE)：
  `MIT License`，`Copyright (c) 2026 kioku-no-minamo`。
- **旧版本（仍为 GPL-3.0）**：截至 `59cf6e3`（2.05 DNS S-hang 修复提交）及更早的提交/
  发布包仍按 GPL-3.0 授权。GPL 授权不可撤回，已发出的副本继续适用当时的许可证；
  Git 历史里的旧 `LICENSE` 是历史版本的原样记录。
- **独立第三方可执行文件（不改变许可证）**：
  - `bin/sing-box`：GPL-3.0-or-later，未修改的上游静态二进制；
  - `bin/dnsmasq`：GPL-2.0-or-later，未修改上游源码的可复现构建。
  两者以独立进程通过命令行调用，属于聚合分发（mere aggregation），其合规说明、
  对应源码地址、许可证全文与校验和仍保留在 [THIRD-PARTY.md](../THIRD-PARTY.md)。
- **WebUI 前端依赖（不改变许可证）**：运行时会进入 `webroot/assets/index-*.js` 的
  lit 家族（BSD-3-Clause）、`@material/web` 与 `@material-design-icons/svg`
  （Apache-2.0）、`qrcode-generator`（MIT）、`tslib`（0BSD）；
  `@types/trusted-types`（MIT）仅为类型声明、不进运行时 bundle。逐项版本/版权/许可证
  见 [THIRD-PARTY.md](../THIRD-PARTY.md)「前端依赖（WebUI）」表。

## 2. 改动文件

- 根 `LICENSE`：GPL-3.0 全文 → MIT License（保留版权人/年份）。
- `THIRD-PARTY.md`：明确自有代码 MIT、第三方不在 MIT 范围；一次补齐前端生产依赖
  （直接 + 运行时传递依赖，版本与 `webui/package-lock.json` 对齐），并说明 devDependencies
  不随包分发；更新「本模块自身」段与历史版本说明。
- `LICENSES/` 新增：
  - `lit-BSD-3-Clause.txt`（lit/lit-element/lit-html/@lit/reactive-element/@lit/context/@lit-labs/ssr-dom-shim，含 2017/2021/2019,2024 版权行）
  - `Apache-2.0.txt`（@material/web、@material-design-icons/svg）
  - `qrcode-generator-MIT.txt`
  - `tslib-0BSD.txt`
  - `trusted-types-MIT.txt`
  原有 `GPL-3.0.txt`、`sing-box.txt`、`dnsmasq-GPL-2.0.txt` 保留不动。
- `README.md` / `README.zh.md` / `README.ja.md`：License/许可/ライセンス段改成混合许可表述，
  并指向 `THIRD-PARTY.md`、`LICENSES/`。
- `tools/package.sh`：发布白名单 `FILES` 纳入根 `LICENSE`（此前只打包 `LICENSES/*`，根
  LICENSE 不在 zip/manifest 内）。
- `tools/build-release.sh`：zip 必备清单新增根 `LICENSE` 及 5 个新增许可证文本；
  `SHA256SUMS` 注释/发布说明写明自有代码 MIT 与第三方许可证。
- `tests/test_license.sh`：新增回归（根 LICENSE、三语 README、THIRD-PARTY 前端条目与
  版本、许可证全文、package/build-release 白名单）。

运行代码、配置、模块版本号（仍 2.05 / versionCode 205）未变；本变更只涉及许可证、
第三方声明、发布白名单和文档/测试。

## 3. 离线验证

- `sh tests/test_license.sh`：**71 通过 / 0 失败**。
- `sh -n tools/package.sh`、`sh -n tools/build-release.sh`、`sh -n tests/test_license.sh` 通过。
- 许可相关文件都是 UTF-8 LF；`THIRD-PARTY.md` 中 GPL 三件套全文仍在，根 `LICENSE` 已为 MIT。
- 全量 `sh tests/run.sh`（WSL，`git archive HEAD` 临时副本 + 本轮工作区改动）：
  **50 个测试文件 / 6738 通过 / 0 失败**（新增 `test_license.sh` 71 条；本轮未改运行脚本的决策逻辑）。
