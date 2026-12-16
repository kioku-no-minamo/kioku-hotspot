# 热点流量经 sing-box 中转（绕开 VPN 的 uid 过滤）

> [← 返回 README](../README.md) [← 热点流量走 VPN](12-vpn-share.md)
>
> **2026-12-17 整改提示**：tunshare 只负责 sing-box 生命周期 + 写 `tun.json` 意图；20450/table 2001/AHCTL_* 链由
> `tools/netctl.sh` 统一生成（`tunshare.sh` 里已无 `apply_rules`/`clear_rules`/`set_failopen`/`hook_service`）。
> 新行为见 [28](28-net-policy-ownership.md)。

---

## 1. 要解决什么

某些商业 VPN（实测 Astrill 4.5.0）的引擎在转发时会按 **流的归属 uid** 做过滤：
本机应用发起的连接有 uid，能正常建中继；而 `12-vpn-share.md` 那种"把热点进来的包直接送进 tun0"的做法，
包在 tun 里**没有归属 uid**，引擎读到后直接丢弃——表现为客户端 DNS 正常（本机代理应答）、
但任何 TCP/UDP 都超时，且 `nf_conntrack` 里全是 `[UNREPLIED]`。

```
旧：客户端 → wlan2 → tun0 → VPN 引擎 → 查 uid：无 → 丢弃 ✗
新：客户端 → wlan2 → sb0 → sing-box 重建 socket(uid 0) → tun0 → VPN 引擎 → 放行 ✓
```

**要点：uid 不是包的属性，无法"贴"到转发包上；只能让流量换一个带 uid 的源头重新发起。**

## 2. 架构

```
客户端 → wlan2 / rndis0
  └─[ip rule 20450: iif <共享接口> → table 2001]→ sb0 (sing-box tun, gvisor, MTU 1340)
      └→ sing-box 以 uid 0 建真实 socket
          └─[系统规则 13000: uidrange 0-10108 → table tun0]→ tun0 (商业 VPN)
              └→ 隧道 → 公网
回程：公网 → 隧道 → tun0 → VPN 写入 socket → sing-box → sb0
     └─[ip rule 12500: to 192.168.1.0/24 → local_network]→ wlan2 → 客户端
```

DNS 仍由 `daemon.sh` 的 dnsmasq 在 `192.168.1.1:5353` 应答，上游 `1.1.1.1` 走隧道
（因此 `VPN_SHARE=auto` 必须保留，否则上游会退回蜂窝的 `dns_tether`）。

优先级刻意选在 **20450**：在局域网例外（20400）之后、本模块的 tun0 共享（20500）之前，
所以客户端访问 `192.168.1.1` 和互访仍然是本地转发。

## 3. 文件

| 文件 | 作用 |
| :-- | :-- |
| `tunshare.sh` | 守护：每 10 秒巡检，幂等下发/撤销规则，崩溃自愈，模块升级后从备份恢复 |
| `conf/singbox.json` | 基础配置（tun 入站 + direct 出站，不做分流；带本地 Clash API 供统计读 SNI） |
| `conf/singbox.template.json` | 有直连后缀时的模板：`__OUTBOUNDS__` / `__RULES__` 由 tunshare 渲染 |
| `conf/cn-domains.txt` | 内置国内域名库（一行一个后缀，随模块升级维护） |
| `bin/sing-box` | 静态二进制，**不入库**，用 `tools/fetch-singbox.sh` 下载 |
| `bin/sbwrap` + `src/sbwrap.c` | 降权启动器（8 KB）：`tools/build-sbwrap.sh` 可重新编译 |
| `tools/fetch-singbox.sh` | `curl` 下载对应架构的官方 release 并解压到 `bin/` |

启动两条通道（互为备份，`tunshare.sh` 内有 pidfile 单实例守卫）：

1. `/data/adb/service.d/tunshare-boot.sh`（模块外，升级不受影响）
2. `service.sh` 中 `exec daemon.sh` **之前**的一行钩子（安装脚本写入）

> `service.sh` 末尾是 `exec`，钩子必须插在它前面，写在结尾不会执行。

> **必须用 `-musl` 变体**：官方 `linux-arm64` 普通包是 glibc 动态链接，Android 的 Bionic 没有
> `/lib/ld-linux-aarch64.so.1`，解出来直接报 `not found`。musl 是静态的，可直接运行。
>
> 体积参考：官方 release 约 83 MB（Go 二进制 `strip` 只能削掉一点）；Termux 的
> `pkg install sing-box` 是 `-s -w` 编译的，约 47 MB，想省空间可以从 `$PREFIX/bin/sing-box` 复制。

## 4. sing-box 配置的关键点

| 配置 | 值 | 原因 |
| :-- | :-- | :-- |
| `auto_route` | `false` | **必须**。为 true 会抢系统默认路由，把手机自己和上游 VPN 一起搞乱 |
| `route.auto_detect_interface` | `false` | 同上 |
| `stack` | `gvisor` | 用户态协议栈，不依赖内核 TPROXY |
| `mtu` | `1340` | 与 `VPN_SHARE_MSS` 对齐，双层 tun 下避免 UDP 分片异常 |
| `interface_name` | `sb0` | 避开上游 VPN 的 `tun0` |
| `outbounds` | `direct` | 出口不自己选，交给内核 uid 规则落进上游 VPN |
| `experimental.clash_api` | `127.0.0.1:9090` | 给 netmon 读 `connections.host` / `destinationIP` 做域名统计；只监听回环，不对外 |

### 4.1 运行身份与出口自检（`SB_UID` / `SB_PATH_CHECK`）

默认以 **root（uid 0）** 运行，最省事。若想让它出现在上游 VPN 的「分应用」列表里直接勾选，
可把 `SB_UID` 改成某个已安装应用的 uid，此时由 `bin/sbwrap` 降权运行。

两个踩出来的硬约束：

1. `/dev/tun` 是 `crw-rw---- system:vpn` —— 带上 `vpn` 组就能 `open()`，但真正的
   **`TUNSETIFF` 需要 `CAP_NET_ADMIN`**（非 root 实测直接 `EPERM`）。`sbwrap` 的做法：
   `PR_SET_KEEPCAPS` → `setgid(vpn)` / `setuid(N)` → `capset` 只留 `CAP_NET_ADMIN`
   → ambient 能力带过 `exec`。
2. `/data/adb` 是 `700 root`，降权后**读不到模块目录**。所以降权模式会把 `sing-box`、
   `sbwrap`、配置硬链接/复制到 `/data/local/tmp/tunshare/`（`755`）再执行。

> **companion App 从 1.50 起补上了 INTERNET 权限**（旧版 APK 只有通知权限）。
> 旧 APK 选 `SB_UID=companion` 时 sing-box 的 bind 会被 Android 的 eBPF 拒绝
> （`socket: operation not permitted`），启动失败；模块检测到失败会**自动回退 root**，
> 并清掉已下发的规则，避免客户端黑洞。要用非 root，请确认 APK 已升级到 1.50+，
> 并把这个 uid 加进 VPN 的放行列表。

选 uid 之前先确认它真的落在隧道里：

```sh
ip route get 1.1.1.1 uid 10100    # 期望 dev tun0
                                  # 若是 dev rmnet_dataX，说明该 uid 被上游 VPN 排除了
```

`SB_PATH_CHECK=1`（默认开）每 10 秒做一次同样的检查，出口一旦不在 VPN 接口上就
**告警并暂停共享**（fail-closed），避免"客户端静默直连"；改回来会自动恢复。
上游 VPN 根本没连的时候不干预。

`SB_REQUIRE_VPN=0`（默认）：上游 VPN 未连接时**不干预**，客户端照旧走蜂窝。
改成 `1` 则改为 fail-closed —— VPN 不在就暂停共享，宁可断网也不静默泄直连。

WebUI 入口：**配置 → 热点中转（sing-box） → 运行 uid / 必须走 VPN / 出口自检 / 直连域名后缀**。

## 4.2 域名直连

`config.conf`：

```ini
# 个人增量：命中的域名后缀走蜂窝直连，其余走 VPN
SPLIT_DIRECT="deepseek.com example.cn"
# 1 = 叠加模块自带的 conf/cn-domains.txt；0 = 只用 SPLIT_DIRECT
SPLIT_CN_LIST=1
# 可选：手动指定蜂窝网卡，不填自动找 rmnet*/ccmni* 里有默认路由的那个
SPLIT_CELL_IFACE=""
```

模块自带一份**国内域名库** `conf/cn-domains.txt`：一行一个后缀，`#` 注释，
约 185 个常用国内站点 + `cn` 全域（覆盖 `.cn` / `.com.cn` / `.gov.cn` 等）。
`tunshare.sh` 启动/配置变化时把 `SPLIT_DIRECT` 与库合并、转小写、去重，缓存成
JSON 后缀数组，不会每轮重复扫描文件。

`tunshare.sh` 每轮把 `conf/singbox.template.json` 渲染成运行配置：

```
outbounds: vpn (direct, 走 uid→tun0)
           cn  (direct, bind_interface=<蜂窝网卡>)
route.rules: sniff → { domain_suffix: [...], outbound: cn }
final: vpn
```

- 域名列表、`SPLIT_CN_LIST` 或库文件一变，配置就重建并**自动重启 sing-box**；
- 两者都为空、或找不到蜂窝网卡时，退回 `conf/singbox.json`（全部走 VPN），日志里会说明；
- 只对热点/USB 客户端生效，手机自己的流量不受影响；
- 升级模块会覆盖 `conf/cn-domains.txt`；自己的补充写进 `SPLIT_DIRECT`，或用
  `SPLIT_CN_LIST_FILE` 指向自己的库文件。

限制：

- 依赖 SNI / HTTP Host / QUIC ClientHello 嗅探；**ECH 或纯 IP 连接会落到 `final`（VPN）**，不会误直连；
- 域名解析仍由 dnsmasq 走 VPN 上游，可能拿到海外 CDN 的 IP，再从蜂窝直连不一定是最近路径（后续可做按域名 DNS）；
- `bind_interface` 需要 root 或 `CAP_NET_ADMIN`（默认 `SB_UID=0` 满足）。

## 4.3 可用性（1.56）

1.55 引入 `stabilityd`，1.56 补齐它自身的监督和事件驱动：

| 故障 | 行为 |
| :--- | :--- |
| 系统 SoftAP 10 分钟空闲关闭 | 默认 `HOTSPOT_NO_IDLE_OFF=1` 关掉；AP 真掉了 daemon 会重开 |
| 热点 `wlan2` 消失、USB 还在 | `netwatch` 通过 `ip monitor link` **立即**撤 wlan2 的 20450；`rndis0` 继续 |
| sing-box 退出 | stabilityd 1 秒内撤 `20450/2001`；tunshare 重启后自动恢复 |
| tunshare 进程被杀 | stabilityd 1 秒内撤规则并 fail-open，≤5 秒重新拉起 |
| **VPN 假死（tun0 在、包全丢）** | 每 2 秒通过 tun0 请求 gstatic/ipinfo；达到 `SB_PATH_PROBE_FAILS`（默认 1）即撤 `20450`、客户端走 `20500 → 蜂窝`；恢复后自动切回 |
| **VPN DNS 配错** | `VPN_SHARE_DNS=auto` 跟随 VPN 下发 DNS；写死 1.1.1.1 在 Astrill 等隧道里可能 UDP/53 不通，导致热点 DNS 全超时 |
| **DNS 代理 5353 挂掉** | 常驻 `192.168.1.1:5354` 蜂窝 DNS；顶层 DNAT 原子切换；stabilityd 还会直接补 5353，1–3 秒恢复 |
| **5354 备用 DNS 空转** | dnsmasq 2.51 前台模式 stdin EOF 会 100% CPU；5354 现在和 netmon 5353 一样用写端常开的 FIFO，并有 3 秒 CPU 看门狗，异常会重启并记录 `dns_cell_spin` |
| **稳定性守护自身被杀** | 进程树 `stabilityd-guard → stabilityd-super → stabilityd`，父层每秒检查，任一子进程被杀 1–3 秒拉起 |
| **需要看历史/告警** | stabilityd 记录最近 200 条事件到 `/data/local/tmp/stability.events`；WebUI「稳定性」卡显示 health、fail-open 和最近 6 条事件 |
| **VPN 假死可选重启代理** | `PROXY_RESTART_ON_STALE=1` 且填写 `PROXY_PKG` 时，在 tun0 仍在、探测失败的情况下 force-stop 后 monkey 拉起应用；默认关闭，120 秒退避，VPN 主动关闭不触发 |
| 需要看当前状态 | WebUI「可用性」卡：转发接口 / sing-box PID / VPN（`stale` = 数据面假死）/ 直连域名 |

故障注入门禁（会短暂断网）：

```sh
sh /data/adb/modules/auto_hotspot/tools/stability-test.sh --yes
```

当前基线 9/9：sing-box、tunshare、dnsmasq、stabilityd、stabilityd-super 全部在目标时间内恢复。

> 快速失败切换的边界：只保证“客户端不静默黑洞 + 国内直连兜底”；
> 手机自己的 Android resolver、Astrill 服务器本身、物理链路不在模块控制范围内。

## 4.4 DNS 分流与 MSS（1.61）

- 5353 的 dnsmasq 默认上游是隧道 DNS；`SPLIT_DIRECT` + 内置 `cn-domains.txt`
  中的后缀用 `VPN_SHARE_DNS_CN`（默认 `223.5.5.5`）解析。这样 `api.deepseek.com`
  不会拿到 Astrill 代理侧地址，随后 `cn` 直连不会超时。
- sb0 的 MTU 是 1340；tunshare 对客户端 → sb0 的 SYN 统一压到 MSS 1300。
  没有这条规则时表现为 TCP 443 能握手、TLS 大包卡死。
- 健康探测 `--max-time 5`、连续失败阈值 2、down 后 10 秒才 fail-open；
  慢速 Astrill 不再被单次 2 秒超时误判。

## 5. 运维
```sh
# 状态
ip rule | grep 20450
ip route show table 2001
pidof sing-box; cat /data/local/tmp/tunshare.log | tail

# 自愈（模块升级后会自动执行，也可手动）
sh /data/adb/modules/auto_hotspot/tunshare.sh

# 停用（立即，不断手机自身网络）
kill $(cat /data/local/tmp/tunshare.pid); killall sing-box
ip rule del pref 20450; ip route flush table 2001
```

## 6. 已知限制

- 依赖上游 VPN 的 uid 白名单**包含 uid 0**（Astrill 实测包含）。若对方收紧到排除 root，本方案失效。
- 双层用户态栈多两次拷贝，吞吐低于直连；手机持续大流量时注意温度和功耗。
- 模块升级会覆盖 `tunshare.sh` / `conf/` / `service.sh` 钩子
  （`customize.sh` 的 `PRESERVE` 只保留 `config.conf`、`clients.allow`、`portfwd.conf`），
  所以守护会把这三样从 `/data/adb/tunshare.bak/` 自动补回来（安装脚本会在刷入时建好这份备份）。
- **共享接口**：自动取 Wi-Fi 热点（`wlan2` 等）和 USB 网络共享（`rndis0` / `usb0` / `ncm0`，
  可用 `VPN_SHARE_USB=0` 关掉）；每个接口各一条 `ip rule 20450` 和一对 FORWARD 放行。
  **1.51 起不再要求热点/别名存在**：只剩 USB 时继续中转，`wlan2` 掉了只撤 `wlan2` 的规则。
- 热点接口名不是自动识别的那几个时，脚本不会动作，需要改 `tunshare.sh` 顶部的匹配规则。
- **可用性兜底**：daemon 每轮检查 tunshare 存活，进程不在就先撤 `20450/2001/20500`
  （客户端回直连）再重新拉起；vpnshare 的 `20500` 在 tunshare 接管时改成直连表，
  sing-box 异常退出时不会把客户端留在 Astrill 会丢包的 `tun0` 上。
- Android 的 SoftAP 10 分钟空闲超时由 `HOTSPOT_NO_IDLE_OFF=1`（默认）关闭；
  AP 消失时 daemon 会按 `force mode / 条件满足` 重新拉起。

## 7. DoH 建议

客户端流量已经走隧道后，**国外** DoH（Cloudflare/Google/AdGuard）是通的且答案干净；
**国内** DoH（阿里 `223.5.5.5`、DNSPod `119.29.29.29` 等）会返回被污染的答案，应继续留在拦截名单里。

```ini
VPN_SHARE_DOH_IPS="223.5.5.5 223.6.6.6 119.29.29.29 120.53.53.53 1.12.12.12"
```
