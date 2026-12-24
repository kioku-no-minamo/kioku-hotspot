# 第三方组件

本模块的自有代码以 **MIT License** 发布（见仓库根 [`LICENSE`](LICENSE)）。
本文件列出随发布包或 WebUI 构建产物分发的第三方组件；它们保留各自上游的许可证，
不属于 MIT 授权范围。

- 独立可执行文件（sing-box、dnsmasq）：以独立进程方式通过命令行与本模块脚本交互，
  不链接本模块代码，属于聚合分发（mere aggregation），不改变本模块自有代码的许可证。
- 前端库：构建时打入 WebUI 的 `webroot/assets/index-*.js`（发布时为压缩后的代码），
  其许可证与版权声明见下文「前端依赖（WebUI）」。

---

## sing-box

| 项 | 值 |
| :-- | :-- |
| 版本 | **1.14.8** |
| 构建 | `linux-arm64-musl`（静态，无 libc 依赖，可在 Android/Bionic 上直接运行） |
| 上游项目 | <https://github.com/SagerNet/sing-box> |
| 对应源码 | <https://github.com/SagerNet/sing-box/tree/v1.14.8> |
| 源码归档 | <https://github.com/SagerNet/sing-box/archive/refs/tags/v1.14.8.tar.gz> |
| 许可证 | **GPL-3.0-or-later**，© 2022 nekohasekai |
| 许可证全文 | [`LICENSES/GPL-3.0.txt`](LICENSES/GPL-3.0.txt) |
| 上游许可声明 | [`LICENSES/sing-box.txt`](LICENSES/sing-box.txt) |
| 修改情况 | **未修改**，与上游 release 资产逐字一致 |
| 二进制校验和 | `f773f34f53908a17dc32c01a953056995402aecc9d0e79d43eb9c13fefef1a4f  bin/sing-box` |
| 在本模块中的用途 | 把热点客户端的流量以 uid 0 的本机 socket 重新发起，绕开上游 VPN 对"无归属 uid 的转发包"的丢弃（详见 [`docs/16-tunshare.md`](docs/16-tunshare.md)） |
| 获取方式 | `sh tools/fetch-singbox.sh 1.14.8` |

### GPLv3 合规说明

1. **许可证副本**：GPL-3.0 全文随发布包提供（`LICENSES/GPL-3.0.txt`），不走"仅链接"。
2. **对应源码**：地址见上表；发布页面同时给出源码归档链接。二进制为**未修改的逐字副本**，
   因此 Corresponding Source 即上游该 tag 的源码。
3. **无额外限制**：本模块不对随包分发添加任何超出 GPLv3 的限制；接收者可自由再分发。
4. **名称**：二进制保留原名 `sing-box` 与上游版权声明；本项目与上游**无隶属、无背书**关系，
   仅作事实性描述（"内含 sing-box v1.14.8"）。
5. **若将来修改**：必须在此文件注明修改内容，并按 GPLv3 发布改动后的源码。

### 上游附加条款（GPLv3 §7 允许）

上游 `LICENSE` 末尾含一条附加条款：

> In addition, no derivative work may use the name or imply association with this
> application without prior consent.

即"衍生作品不得使用其名称或暗示关联"。本模块分发的是**未修改**的原始二进制，
且不使用其名义进行宣传，不涉及该条款限制。

---

## dnsmasq

| 项 | 值 |
| :-- | :-- |
| 版本 | **2.93**（上游 2026-06-04 发布） |
| 构建 | `aarch64-linux-musl` 静态（Zig 0.17.1 `zig cc -target aarch64-linux-musl`，CGO 不适用；无动态依赖，Android 直接运行） |
| 上游项目 | <https://thekelleys.org.uk/dnsmasq/> |
| 对应源码 | <https://thekelleys.org.uk/dnsmasq/dnsmasq-2.93.tar.gz>（sha256 `cc967771abdafeb43d10db18932d6b59fd4bed2c69c22acf8cb96aff6920d55f`） |
| 许可证 | **GPL-2.0-or-later**，© 2000–2026 Simon Kelley |
| 许可证全文 | [`LICENSES/dnsmasq-GPL-2.0.txt`](LICENSES/dnsmasq-GPL-2.0.txt) |
| 修改情况 | **未修改上游源码**；仅编译期关闭可选特性（`NO_DNSSEC NO_IDN NO_LUASCRIPT NO_DBUS NO_TLS NO_INOTIFY NO_NFTSET NO_CONNTRACK NO_UBUS`）并 `-static -s`。运行参数由本模块传入（`--user=` 等），不改二进制 |
| 二进制校验和 | `cc01926cb7f6a07ad2a8305b8e45a2b32944679eba1fb15d67de45fc64cfd7b1  bin/dnsmasq` |
| 构建方式 | `sh tools/build-dnsmasq.sh`（自动下载/校验 2.93 源码与 Zig 0.17.1，GNU make 交叉编译；Zig 0.17.1 的 sha256 也内置校验） |
| 在本模块中的用途 | 替代系统 `2.51`（2009）作为 5353 客户端 DNS 代理：获得现代解析/安全修复、`--strict-order` 多上游 failover（主 → 223.5.5.5 直连，实测主不可达 40ms 切换）、减少 Recv-Q 卡死；`bin/dnsmasq` 缺失/不可执行时自动回退系统 2.51（单主上游） |

### GPLv2 合规说明

1. **许可证副本**：GPLv2 全文随发布包提供（`LICENSES/dnsmasq-GPL-2.0.txt`）。dnsmasq 源码头部为
   “version 2 dated June, 1991, or (at your option) version 3”；本模块按 GPLv2-or-later 分发该二进制。
2. **对应源码**：上游 2.93 源码归档地址与 sha256 见上表；`tools/build-dnsmasq.sh` 固定该版本/校验和，
   构建出的二进制与随包 `bin/dnsmasq` 的 sha256 一致（可复现），接收者可自行重建。
3. **无额外限制**：本模块不对随包分发添加任何超出 GPLv2 的限制。
4. **修改情况**：源码未改；如需打补丁，必须在此注明并把修改后的源码一并提供。
5. **Android 注意**：2.93 在 Android 的 `/etc/passwd` 中查不到 `root` 用户，`--user=root` 会报
   `unknown user or group: root`；netmon 对内置二进制改用 `--user=`（保持 uid 0），对系统 2.51 仍 `--user=root`。

---

## 前端依赖（WebUI）

下列为 `webui/package.json` 的生产依赖及其运行时传递依赖（版本按
`webui/package-lock.json` 锁定）。它们经 Vite / Rollup 构建进
`webroot/assets/index-*.js`，发布包中不含 `node_modules` 源码目录，但包含构建后的代码，
因此在此逐项列出许可证与版权。许可证全文在 [`LICENSES/`](LICENSES/) 下。

| 组件 | 版本 | 许可证 | 版权 / 来源 | 许可证全文 |
| :--- | :--- | :--- | :--- | :--- |
| lit | 3.3.3 | BSD-3-Clause | © 2017 Google LLC | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| lit-element | 4.2.2 | BSD-3-Clause | © 2017 Google LLC | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| lit-html | 3.3.3 | BSD-3-Clause | © 2017 Google LLC | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| @lit/reactive-element | 2.1.2 | BSD-3-Clause | © 2017 Google LLC | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| @lit/context | 1.1.6 | BSD-3-Clause | © 2021 Google LLC | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| @lit-labs/ssr-dom-shim | 1.6.0 | BSD-3-Clause | Copyright 2019, 2024 Google LLC（源文件头 SPDX） | [`LICENSES/lit-BSD-3-Clause.txt`](LICENSES/lit-BSD-3-Clause.txt) |
| @material/web | 2.5.0 | Apache-2.0 | Copyright 2018-2023 Google, Inc.（上游 LICENSE 附录） | [`LICENSES/Apache-2.0.txt`](LICENSES/Apache-2.0.txt) |
| @material-design-icons/svg | 0.14.15 | Apache-2.0 | Google Material Design Icons（`@material-design-icons/svg`，Marella 维护的打包） | [`LICENSES/Apache-2.0.txt`](LICENSES/Apache-2.0.txt) |
| qrcode-generator | 2.0.4 | MIT | © 2009 Kazuhiko Arase | [`LICENSES/qrcode-generator-MIT.txt`](LICENSES/qrcode-generator-MIT.txt) |
| tslib | 2.9.1 | 0BSD | © Microsoft Corporation | [`LICENSES/tslib-0BSD.txt`](LICENSES/tslib-0BSD.txt) |
| @types/trusted-types | 2.0.7 | MIT | © Microsoft Corporation | [`LICENSES/trusted-types-MIT.txt`](LICENSES/trusted-types-MIT.txt) |

说明：

1. `@types/trusted-types` 是 TypeScript 类型声明，只在构建/类型检查时使用，不进入
   `webroot/assets/index-*.js` 运行时产物；为完整反映生产依赖树仍一并列出。
2. `@material/web` 与 `@material-design-icons/svg` 的 npm 包只带 `LICENSE`，未附带
   单独的 `NOTICE` 文件。Apache-2.0 全文见 `LICENSES/Apache-2.0.txt`。
3. `@lit-labs/ssr-dom-shim` 的 npm 包未附带 LICENSE 文件；其源文件头为
   `SPDX-License-Identifier: BSD-3-Clause`、`Copyright 2019 Google LLC` /
   `Copyright 2024 Google LLC`，按同族 Lit BSD-3-Clause 文本列入。
4. `webui/package.json` 的 devDependencies（直接依赖为 vite 8.4.0，MIT；happy-dom 21.0.4，
   MIT）及其传递依赖（仅本地构建/测试使用，例如 lightningcss 的 MPL-2.0）不进入
   `webroot` 产物和模块发布包，不随包分发；上游许可证见各自 npm 包。

## 本模块自身

除上述第三方组件外，本项目的**自有代码**（shell 脚本、Go、Java、C、WebUI 源码与
构建产物中的自有部分、文档、测试）以 **MIT License** 发布，见仓库根目录
[`LICENSE`](LICENSE)。MIT 仅适用于自有代码；第三方组件仍按本文件各自的许可证分发。

- **历史版本**：`59cf6e3`（2.05 DNS S-hang 修复提交）及更早的提交/发布包仍以
  GPL-3.0 发布（当时的根 `LICENSE` 为 GPL-3.0）。已发出的 GPL 授权不可撤回。
- 历史提交中保留当时的 GPL-3.0 `LICENSE` 文本只是历史版本的原样记录，不表示当前版本
  仍为 GPL。许可证变更说明见 [`docs/77-license-mit-mixed.md`](docs/77-license-mit-mixed.md)。

## 更新本文件

发布前请用 `sh tools/build-release.sh` 生成校验和，并把 `dist/SHA256SUMS` 与
本文件的 `二进制校验和` 一行对齐（构建脚本会在末尾打印可直接粘贴的片段）。
