# 展示模式

> [← 返回 README](../README.md) · [配置项](02-config.md) · [连接记录与分流规则](22-connections.md)

---

## 1. 它是什么

给截图 / 演示用的临时状态。打开后：

- **WebUI 里不出现任何本机数据**：域名、设备 MAC、IP、日志、坐标、SSID/密码、连接记录，全部换成演示数据（数量、格式都和真实一致，看着像一台真在跑的机器）；
- **模块的全部功能暂停**：守护、稳定性树、netwatch、中转（sing-box）、DNS 代理、VIP、连接采集器全部停掉，`20450` / `table 2001` / `12550` 一并撤掉；
- **不写任何配置**：`config.conf` 一个字节都不动，开关本身也不进配置；
- **模块重启就自动退出**：重启手机或重启守护后，标志被清掉、功能按正常流程恢复。

## 2. 开关在哪

配置页 → **高级** → 「展示模式」。

开关背后是一次 API 调用（`api.sh demo on|off`），不是 `config.conf` 里的键——因为它必须是临时的。

## 3. 它是怎么实现的

| 部分 | 做法 |
| :--- | :--- |
| 状态 | 标志文件 `/data/local/tmp/ah_demo`（存在 = 开启） |
| 停功能 | `tools/demo.sh on`：先写 `/data/local/tmp/auto_hotspot.service.stop` 挡住 `service.sh` 的父循环，再按 `uninstall.sh` 的验证过的顺序停监督树 → daemon → tunshare → sing-box → DNS 代理 → VIP，最后撤 `20450`/`2001`/`12550` |
| 停不干净怎么办 | 只信 pid 文件会漏（多代进程互相拉起），所以额外按 `cmdline` 扫 `/proc` 反复清 8 轮，直到一个不剩 |
| 恢复 | `tools/demo.sh off`：清标志 + 重新拉起 `service.sh` 与 `restart.sh`，daemon 再把中转/稳定性树/采集器带起来 |
| 自动退出 | `service.sh` 与 `tools/restart.sh` 启动时 `rm -f /data/local/tmp/ah_demo` |
| 界面假数据 | WebUI 的每个加载函数本来就有「预览模式」分支（无管理器时用），展示模式直接复用同一套 `demo*` 数据；**读**根本不发请求，**写**在 `api.js` 里统一返回成功（只有 `demo` 子命令真的下发） |

**热点本身不关**：演示时多半还靠这台热点联网，关了会把自己（和演示用的电脑）一起断掉。这是有意的取舍。

## 4. 假数据长什么样

- 状态页：一台华为/一加风格的机器，电量 75% 充电中、31.2℃、围栏 31.230416,121.473701（城市中心点，不是本机位置）
- 设备页：两块客户端（`aa:bb:cc:11:22:33` / `de:ad:be:ef:00:01`），信号 -48/-61 dBm
- 连接页：DeepSeek / Bing / Windows 更新之类的真实域名，含 VPN 与直连两种出口
- 日志：条件判定、温度、VIP 映射的样例行
- 配置页：`Sunrise-Home` / `sunrise2026`、`MIN_BATTERY_LEVEL=50` 等

## 5. 边界（重要）

- **这不是安全边界**：它只保证「WebUI 不显示真实数据」，用 root shell 直接跑 `api.sh status` 仍然能读到真值。要做真正的遮蔽得在 `api.sh` 里按标志返回假响应——本次没做。
- **恢复依赖 `restart.sh`**：如果模块文件被人为删掉，`off` 只能退回直接起 `daemon.sh`。
- **演示期间 CLI 仍可用**：`ah status` 这类终端命令照旧看真值；演示只面向屏幕。
- **热点保持原状**：开启期间热点不会因为条件不满足而关闭（daemon 已停），关闭后会重新纳入自动管理。

## 6. 验证

```sh
M=/data/adb/modules/auto_hotspot
sh $M/webroot/api.sh demo status        # 0 / 1
sh $M/webroot/api.sh demo on            # 之后 ps 里应看不到模块进程，sb0 消失，热点还在
ip rule show | grep 20450               # 应为空
sh $M/webroot/api.sh demo off           # 约 25 秒后 daemon / tunshare / connlog 全部回来
```

实测（1.75-dev）：`on` 后模块进程 0 个、`20450` 0 条、`table 2001` 空、`ap_up=1`；`off` 后 `alive=1 ap_up=1 clients=1 vpn_rules=4`、`20450` 恢复。
