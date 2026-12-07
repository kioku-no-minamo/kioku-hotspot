# 第三方组件

本模块的发布包（zip）内附带以下第三方**可执行文件**。它们以独立进程方式
通过命令行与本模块脚本交互，不链接本模块代码，属于聚合分发（mere aggregation），
不改变本模块自身的许可证。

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

## 本模块自身

模块代码同样以 **GPL-3.0** 发布，见仓库根目录 [`LICENSE`](LICENSE)。

## 更新本文件

发布前请用 `sh tools/build-release.sh` 生成校验和，并把 `dist/SHA256SUMS` 与
本文件的 `二进制校验和` 一行对齐（构建脚本会在末尾打印可直接粘贴的片段）。
