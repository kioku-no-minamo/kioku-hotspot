# Auto Hotspot / kioku-hotspot —— 交接文档（HANDOFF）

> **2026-12-17 起**：本文是 1.74 时期的历史交接。架构已按 [docs/27](docs/27-architecture-audit-2026-12-16.md) 整改，
> 当前架构/状态/操作以 [docs/28](docs/28-net-policy-ownership.md) 与 [docs/29](docs/29-rectification-2026-12-17.md) 为准
> （版本 2.08；netctl 单一写入者 + ah_state JSON + supervisor + drill/manifest；第二轮把 VIP/portfwd 也收进 netctl、加 config schema、外部 witness/service.d 守卫、5354 cpu-restart、getbeacon/setsoftap 打包；第三轮收敛单客户端 dnsmasq + 上游 failover（`AHCTL_DNS_TOP` 删除）、Go `ah-netd` netlink 事件守护、主日志 24h 归档、WebUI 113 键 schema；第四轮：独立 5353 T 冻结看门狗（冻结恢复 ≤5s，实测 0.8–2.3s）、停系统 dns_tether（dhcpdns ensure 先写 DHCP DNS 再 kill）、WebUI 文案 i18n 100%、ah-netd 本地时区；第五轮：非 T 探针 2-strike + 0.3s 复检、看门狗 Recv-Q S 挂死检测、退役 cpuwatch tether 旧路径 + 2s tether guard、CI 三 job；第六轮：内置 dnsmasq 2.93 静态 arm64 + `--strict-order` 多上游 failover、`--user=` Android 适配、修 tether/看门狗 /proc 全扫性能 bug；第七轮：supervisor `adopt_tunshare` 采用既有 tunshare（结束 rc=0 重启循环）、T 冻结 `dns.restart_req`+`set -C` 3s 占位去重（dns-freeze delta=1）；第八轮：`dns-report.sh`+WebUI DNS 可观测性/告警、`config-validate --missing`+`config-migrate`、`dhcpdns native`+tether 重建演练、`soak.sh` 24h 采样、CI 注释/文档卫生；第九轮（1.84）：5353 看门狗迁入 Go ah-netd + 心跳/shell 兜底（真机 0.5s；兜底 1.8s）、WebUI 日志归档/48 键范围校验/S.cfg 修复、设备 config 66→113、VPN 保活/重拉 + 通知“VPN 未连接”；第十轮（1.85）：`do_save` 后端 config-validate、决策表入 Go（`ah-netd decide`，阶段 2a）、native DHCP 深测（option6 仍系统缓存）、soak 开机自启；第十一轮（1.86）：DNS 探测执行入 Go（`ah-netd dnsprobe`，阶段 2b；dig 兜底）、manifest 排除 `config.conf.bak.*`、soak report 跨午夜 reset、24h 观测到点；第十二轮（1.87）：S-hang 突发调查（23:10–23:33 12 次）+ Go 看门狗突发升级 force_fb（3 次/5min → 223.5.5.5 120s）；docs/40；第十三轮（1.88）：`dnsprobe --rtt` + `tools/dns-rtt.sh` 30s 主/备 RTT 采样（service.sh 自启）、soak CPU 逐区间法修正（24h 0.03%/1.08%）、1.87 后 14h 无自然 S-hang；docs/41；第十四轮（1.89）：strict-order 慢主上游 lab（1s 探针失败、fast-dns-retry 无效、all-servers 快但有投毒面、24 并发 Recv-Q 仍 0B）、突发阈值 3→2 次/5min；docs/42；第十五轮（1.90）：15:08 自然 S-hang 取证（RTT 正常，否定 slow-primary）+ vipmap `add_addr` 幂等修（每轮 `ip addr replace` 导致 netd 周期 reconcile；真机 addr trigger 5/60s→0/75s）；docs/43；第十六轮（1.91）：NETMON_DNS=0 gating 修（stabilityd DNS_ON、shell 看门狗/Go 看门狗 live config）、实测 0 下 tunnel DNS DNAT 可用、恢复 1 约 4s；native tether 重启后 ERR 18 仍失败；期间 16:36:50、17:10:25、17:11:08 自然 S-hang（RTT 正常）→ 17:10+17:11 首对触发阈值 2 → force_fb 120s；docs/44；第十七轮（1.92）：native tether ERR18 根因+detached rebuild/退避（真机重建成功，DHCP option6 未切；docs/49）、dns_watch_context+多域名 RTT（dns-freeze 验证；docs/46）、Go 阶段 2c vpnprobe（真机 ok=1 204；Go 45/0 Linux；bin 6.4MB；docs/45）、clients 全量协议化（clients.json→netctl；diy 仅审计；docs/48）、dns-report 缓存/TTL 8 键（docs/47）；WSL Ubuntu 全量 32 文件 + Go Linux 45/0；第十八轮（1.93）：Go 2d pathprobe/vipprobe（真机 path relay→sb0 / vip ok；docs/50）、diy 防火墙协议化第一步（diy.json→netctl AH_DIY_FWD/AH_DIY_NAT；真机 on/off 未练；docs/51）、DHCP option6 toggle 尝试仍未切（docs/52）；全量 34 文件/2951（WSL 34/2926）；第十九轮（1.94）：DHCP option6 实测闭环（DHCPDISCOVER：normal/native option6=10.119.89.206，normal DNAT / native 系统 dnsmasq；docs/52）、S-hang 多域名 RTT 相关性量化（270 样本 base>=200ms=0、extras>=200ms 49/32/39；19 事件 9 有尖峰；docs/56）、Go vpnstate 状态机（docs/55）、witness 加固（去静默 TOFU/marker/bootstrap/guard/watch；docs/53）、缓存指标入 API/WebUI（docs/54）；全量 37 文件/3631（WSL 3599）；第二十轮（1.95）：Go 2f wakewait 入 sleep_loop（真机进程/恢复 0.7–0.8s；docs/59）、dns_probe_fail_context + dnslog_tail 取证（docs/57）、dns-rtt-direct 直连上游采样（首样本 msft 358ms；docs/58）、clients pause 真机 AH_PAUSE 实链 audit sync（docs/48 §10）；全量 40 文件/4062（WSL 4030）；第二十一轮（1.96）：Go 2g dnsstate（DNS 探针状态机；docs/60）、shang-correlate 关联报告（45 watch/35 自然/tail 5 客户端域名/extras 46.4% vs base 0；docs/61）、tail 域名直连 331/351ms、采样域扩到 5；全量 42 文件/4929（WSL 4897）；第二十二轮（1.97）：受控 probe-fail 演练（OUTPUT lo 丢包，首份 dns_probe_fail_context recvq=0/state=S/tail=reply；2-strike→restart→fallback→恢复；docs/57/60）、安全演练脚本 probe-fail-drill.sh（docs/62）、shang-correlate --probe-fails 扩展（真机 3 块 recvq_zero=3/restart delta4/fallback delta9/ok 18s/two_strike=1；docs/61）；自然样本 01:02:32 probe_fail_context(recvq=0)→3s 后 S-hang recvq=6912B→watchdog 重启/恢复（docs/57/60/61）；全量 43 文件/5417（WSL 5385）；第二十三轮（1.98）：daemon hotpolicy 入 Go（docs/63）、过夜观察/VPN absent/soak 跨日修复（docs/64）、clients 白名单真机（docs/48 §11）、hotpolicy 条件模式 charge 首败 debounce 真机、GitHub Actions 首次真跑 3 job success（run 50588210641，1.97）；全量 45 文件/5890（WSL 5858）；第二十四轮（1.99）：daemon daphase 入 Go（airplane>force>suspend>normal；docs/65）、hotpolicy 全分支真机 + clients kick/portal/白名单重启持久化 + diy on/off 真机（docs/66）、HOTPOLICY_GO=0/DAPHASE_GO=0 真机回落、两次重启 VPN 未自动重连（vpn=absent；SSH 改 192.168.1.1）；全量 46 文件/6449（WSL 6417）、Go 123；第二十五轮（2.00）：修热点关闭时 teardown 死循环/VIP 告警/netmon 空转/dns-watch 唤醒（docs/67）；vpnshare teardown 幂等、VIP 无共享跳过+转换告警、netmon 早退、dns-watch 1s、设备 NETCTL_EVERY=30、停 soak/rtt/connlog/cpuwatch；off 演练 123s teardown=1/vipmissing=0/lockbusy=6（原 130/237/84）；test_cpu_loop_fixes 54/0；WSL/CI 全量 47 文件/6473（本地新增/相关测试全过）；第二十六轮（2.01）：on-state CPU 优化（docs/68/69）：portfwd 未变不 reconcile（1.17→0.17s）、vipmap 未变不 reconcile（0.68→0.20s）、netmon tick 60s 节流（2.71s→60s 内 0.03s）、wakewait 去 timeout 壳；Go dnswatch config 2s/心跳 1s（Go 128；Win 124+4 skip；Linux 128/0/0）；ah-netd 1.7→1.0%、stabilityd 父 1.5→1.0%/子 0.7→0.25%；netd iptables-restore 属系统 netd（父 2148），netctl 3min 0 apply；WSL 全量 47/6492（dhcpdns_rebuild 满负载一次 flaky 25/26，隔离 26/0）、test_cpu_loop_fixes 76/0。第二十七轮（2.02）：on-state 继续降载（docs/70）：state_get 纯 shell 快路径（本机 100 次 5044→133ms）、dns_watchdog 跨拍采样去 sleep 2（netmon tick 2.8→0.76s real）、force 分支重复 apply_alias/vpn_ensure 去除、vpnshare force=0 单次写、vpn/clients/dhcp TTL 60s（vpn 指纹变化即时；真机 vpn.ts 61s 一次）、dns-watch 2s、supervisor 2s（待 supervisor 重启）；30s delta：supervisor 9/daemon 4/stabilityd 父21 子2/netwatch 26 ticks（3000=100%）；test_cpu_loop 101/0；WSL 47/6518；自建 benchmark 死循环 21min 已清（非模块）；netd 系统侧排查（docs/71）：restore worker 每 ~3s v4/v6 等长重放，暂停 daemon+stabilityd 仍持续，规则归一化稳定（仅偶发 bw_costly_tun0 重建），logcat NetworkPolicy/TetherController/OplusTetheringStatistician/Astrill VPN requestNetwork；非模块；18:02 supervisor 重启使 2s loop 生效（connlog/cpuwatch 再次 stop）。第二十八轮（2.03）：netd 3s 轮询降载落地（docs/72/73）——WebUI 高级→通知 `SOFTAP_NOTIFY_OPT`（默认开启）→ `softap.notify.freq=30`（关=3）；schema 114 键 + config-migrate 114（备份）；`tools/softap-notify.sh` + service.sh 开机 / daemon netmon_tick / api do_save 三调用点；真机 prop=30 未重读仍 3s，重启热点后 FORCE_UPDATE +3/10s→+1/12s、rchar ~24–30s；新 test_softap_notify 54/0（WSL 53）；WSL 48 文件/6588、CI 48/~6588、Go 128；残留：ColorOS 私有属性/mFreq 缓存需重连重启/固定 30s/冷启动仅静态验证。第二十九轮（2.03 收尾）：审计 40 commits（docs/74）；修时钟回拨防呆（daemon vpn/dhcp/clients TTL + netmon 节流 + dns-watch 心跳：last<=now/age>=0；test_cpu_loop 118/0）；state_get 18 值 fuzz 一致、113 shell sh -n、do_save 退出码已在 4cb5b78 修；WSL 48 文件/6588、CI 48/~6588；main 已 fast-forward 到本提交并推送；远端/本地旧分支 feat/webui-lit-rewrite、fix/ap-mac-pin、feature/diy、dsh-bade77c0-9e2c 已清（feature/diy 旧提交 4999496/f3f12d4 记录哈希，未合入）；只留 main。第三十轮（2.04）：桌面组件品牌迁移（docs/75）——包名 com.m.autohotspot→com.kiokunominamo.autohotspot（Java 8 文件/目录、manifest、STATUS/CANCEL、notify/pin/tunshare/proxy/stabilityd/customize/uninstall；customize 升级清旧包，uninstall 清新旧两包）；应用名/快捷方式三语 Kioku Hotspot（WebUI 后缀）；About=Kioku Hotspot + 副标题 An Auto Hotspot Trigger.（module.prop name、do_about tagline、app.js/DEMO_ABOUT、bundle index-C3QCAhdx.js）；APK 重编（Android SDK 36 + 旧 keystore；21,092 B；badging 新包名/三语 label），设备旧包卸载→新包装入，FGS/通知 id 40001/进程 15997/About API 真机核过；旧快捷方式/root 授权随新包重置，首启需重新授权；新 test_companion_rebrand 64/0；WSL 49 文件/6652、CI 49/~6652。同日按用户要求首字母大写：Kioku Hotspot（app/module/About/快捷方式/toast；APK 1.0→1.1/versionCode 2 同签名 -r 覆盖；bundle index-BxQjkQGh.js；PID 16444；About name=Kioku Hotspot/tagline 不变）。
>
> 更新时间：2026-12-12  
> 当前版本：**1.74**（`versionCode=74`）  
> 最新代码提交：`670eae8 fix(stability): 守护树显式 PATH，互拉加退避`  
> 设备：OnePlus 15T / Android 16 / KernelSU

---

## 1. 项目是什么

这是一个 KernelSU 模块 + WebUI：

- 按充电、温度、位置等条件自动开关热点；
- 把热点/USB 客户端流量接入 VPN（Astrill 等）；
- sing-box 作为客户端中转（`sb0`），上游 VPN 是 `tun0`；
- 提供固定别名 `192.168.1.1`、DNS 代理、DHCP option 6、VIP 固定入口；
- WebUI 用 Lit + `@material/web` 实现，设备页可以查看在线客户端并配置 VIP。

当前稳定优先原则：

> **一个网络资源只能有一个写入者。**
> 不再用“再加一个兜底进程”解决稳定性问题。

---

## 2. 当前现场状态（2026-12-11 21:xx，快照，不是永久值）

```text
版本: 1.74
force=1
ap=wlan2
wlan2: 10.203.100.86/24 + 192.168.1.1/24 + 192.168.1.2/32(VIP)
PC:    10.203.100.207（DHCP）
GW:    10.203.100.86
DNS:   192.168.1.1, 223.5.5.5
VIP_FORWARD=1
VIP_PC_MAC=aa:bb:cc:dd:ee:ff
VIP_ADDR=192.168.1.2
VIP target=10.203.100.207
lastfix=7 小时前的 GPS
last_geo=✓ location manual ...
```

- PC 的固定入口 `.2` 由 **VIP 转发**实现，PC 自身仍是 DHCP 地址。
- 手机 `.1` 是 AP 别名，走 wlan2。
- `wlan2:67` 有 DHCP；`5353` 只有 netmon 的 dnsmasq；`5354` 是蜂窝兜底。
  注意：Android 的 `mdnsd` 也会绑定 `0.0.0.0:5353` / `[::]:5353`，那是 mDNS，
  不是 DNS 解析器；检查重复 DNS 时要按 `192.168.1.1:5353` 过滤，不能只看端口号。
- 当前 force 模式开启，会忽略充电/温度/位置条件。

> PC 的 IP、AP 网段、VIP target 都是动态的。以 `api.sh status` 和 `vipmap.sh status` 为准。

---

## 3. 目录与主要组件

```text
daemon.sh             主条件循环、热点开关、温度/充电/位置判断
service.sh            service 级父循环（daemon 被杀后重启）
tunshare.sh           sb0/sing-box、20450/2001 的唯一写入者
vpnshare.sh           20500/20400、VPN 接口选择
tools/netmon.sh       5353 DNS 代理（唯一所有者）
tools/stabilityd.sh   VPN 健康探测、5354 兜底、top DNS、fail-open 标记
tools/dhcpdns.sh      DHCP option6 下发（ndc tether dns）
tools/vipmap.sh       VIP 固定入口 + MAC→VIP
tools/forceap.sh      force 模式开关 / 重建 SoftAP
tools/getloc.sh       运行 GetLoc.dex 的包装脚本
getloc/classes.dex    GetLoc 编译产物
src/getloc/GetLoc.java
webroot/api.sh        WebUI 后端 API
webui/                Lit WebUI 源码
docs/                 设计、配置、运维、排障文档
```

### 3.1 单写者约束（非常重要）

| 资源 | 唯一所有者 | 其他组件只能做什么 |
| :--- | :--- | :--- |
| `5353` DNS | `netmon.sh` | stabilityd 只能请求 netmon 重启，不能自己拉 5353 |
| `20450/2001` | `tunshare.sh` | stabilityd 只写 `/data/local/tmp/tunshare.failopen` 标记 |
| `20500/20400` | `vpnshare.sh` | 其他脚本不要直接改 |
| VIP 地址/`ah-vip` 规则 | `vipmap.sh` | 不碰 `.1`、DNS、20450 |
| DHCP option6 | `dhcpdns.sh` | 默认 DNS 192.168.1.1，备用 DNS 由客户端自行配置 |

**不要再引入第二个 5353 dnsmasq，也不要让 stabilityd 直接清 20450。** 1.63/1.64/1.65 的断网根因就是重复所有者。

---

## 4. 近期版本（1.62 → 1.72）

| 版本 | 内容 |
| :--- | :--- |
| 1.62 | DHCP option6 下发模块 DNS；53 DNAT 保留兜底；USB-only 同一 forwarder |
| 1.63 | 5353 只保留一个 dnsmasq；优先 netmon split 实例 |
| 1.64 | `dns_alive` 校验 UDP 5353 真正 listen，不只 PID |
| 1.65 | 单写者收口：netmon 唯一 5353；tunshare 唯一 20450；stabilityd 只写 fail-open 标记 |
| 1.66 | VIP 固定入口（默认关闭）：VIP DNAT 到目标 MAC 当前 DHCP 地址 |
| 1.67 | VIP 与目标当前 IP 相同时跳过，防止手机/PC 抢同一地址 |
| 1.68 | Devices 在线客户端详情 + 按 MAC 设置 VIP |
| 1.69 | 去重客户端详情；M3 列表；别名从 rndis0 迁回 wlan2 |
| 1.70 | 客户端列表/详情改用 `md-outlined-card` + `md-list` |
| 1.71 | 客户端详情默认折叠，点击展开/再点收起 |
| 1.72 | GetLoc 12h 缓存立即返回；`api loc` 写回 lastfix/日志 |

关键提交：

```text
592d777 fix(location): 1.72 定位缓存立即返回
d896ca8 feat(webui): 1.71 客户端详情默认折叠
4f99882 feat(webui): 1.70 M3 card + list
ae27409 fix(stability/ui): 1.69 去重、别名迁移
def7e58 fix(stability): 1.65 单写者架构
```

---

## 5. 稳定性血泪（务必先读）

### 5.1 5353 重复实例

曾经 netmon 和 stabilityd 各自启动一个 5353 dnsmasq：一个上游是断开的 Astrill `198.19.255.254`，一个是 `223.5.5.5`。客户端随机命中坏实例，表现为：

- PC DNS 时好时坏；
- 浏览器/DeepSeek 偶发 transport failed；
- 手机却正常。

现在只允许 netmon 管理 5353；stabilityd 只请求 netmon 重启。

### 5.2 不要 kill `networkstack.process`

2026-12-11 为了重置 DHCP，执行过：

```sh
kill -9 <networkstack pid>
```

结果 networkstack 重启后 **SoftApManager=0**，但 `wlan2` 接口/IP 还残留：

- PC 还能“连上”热点但拿不到 DHCP（169.254）；
- `wlan2:67` 没有监听；
- 模块 `is_hotspot_on` 只看接口，误判热点还开着，不会自动恢复。

**正确恢复**：

```sh
sh /data/adb/modules/auto_hotspot/tools/forceap.sh off
sh /data/adb/modules/auto_hotspot/tools/forceap.sh on
```

它会重建 SoftAP、DHCP、别名和防火墙。**不要再 kill networkstack。**

### 5.3 rndis0 占用 192.168.1.1

USB 先起来时，别名会先落到 `rndis0`。之后 AP `wlan2` 出现，`alias_conflict` 会误判并跳过 wlan2 的别名，导致 PC 走 Wi-Fi 时 `.1` 不通。

1.69 已修：AP 出现后把别名从其他接口迁到 wlan2；USB-only 才留在 USB。

### 5.4 定位缓存

1.72 之前：

- GetLoc 对 >120s 缓存强制等新定位，最长 20s+；
- daemon 只等 12s，输出被 timeout 丢弃；
- 报 `location unavailable`，lastfix 停在 12 天前；
- `Locate now` 也超时失败。

1.72 后：

- 12h 内缓存立即返回；
- 没有可用缓存才请求新定位；
- `api loc` 写回 lastfix 并记录 `✓ location manual`。

室内没有新 GPS 时，7h 缓存会被接受；这是有意为之。

### 5.5 WebUI 缓存

部署新 UI 后，WebView 可能还加载旧 `index-*.js`。表现：

- 客户端详情仍重复；
- 样式不是新 M3；
- 点击没反应/详情被收起。

处理：彻底关闭 WebUI/管理器再打开，确认 `index.html` 指向当前 bundle。

---

## 6. 运行手册

### 6.1 连接设备

```powershell
ssh -i D:\Documents\deepseek-harness\default-workspace\.ssh\id_mobile `
    -p 8022 u0_a484@192.168.1.1
```

> 私钥不要提交到仓库。PC 直连时优先使用 `192.168.1.1`（AP 别名），
> 如果别名被占用/迁移，使用当前 AP 地址（`10.x.x.x`）。

### 6.2 常用只读检查

```sh
su -c '
  sed -n "1,4p" /data/adb/modules/auto_hotspot/module.prop
  sh /data/adb/modules/auto_hotspot/webroot/api.sh status
  sh /data/adb/modules/auto_hotspot/tools/vipmap.sh status
  ss -lunp | grep -E "5353|5354|:67"
  ip -4 addr show wlan2
  dumpsys tethering | grep -E "IpServer|client:"
'
```

### 6.3 热点/DHCP 坏了

先确认：

```sh
dumpsys wifi | grep -m1 "SoftApManagers"
ss -lunp | grep ":67"
```

如果 `SoftApManagers:0` 且 `wlan2:67` 缺失：

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/forceap.sh off'
su -c 'sh /data/adb/modules/auto_hotspot/tools/forceap.sh on'
```

**不要** kill networkstack。

### 6.4 定位

```sh
su -c 'su 1000 -c /data/local/tmp/getloc.sh'
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh loc'
```

预期 1 秒内返回：

```text
lat,lon,accuracy,provider,ageSec
```

### 6.5 VIP

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/vipmap.sh status'
su -c 'iptables -t nat -S | grep ah-vip'
```

关闭：

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/vipmap.sh stop'
```

开启 PC 固定入口：

```ini
VIP_FORWARD=1
VIP_ADDR=192.168.1.2
VIP_PC_MAC=aa:bb:cc:dd:ee:ff
```

MAC→VIP：

```ini
VIP_MAP=aa:bb:cc:dd:ee:ff=192.168.1.3
```

注意：VIP 是“固定访问入口”，不是 DHCP 静态租约。

### 6.6 冒烟测试

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/smoke.sh --live'
```

PC 侧：

```powershell
curl.exe -4 --noproxy '*' -sS -o NUL -w "%{http_code} %{time_total}" --max-time 15 https://www.youtube.com/
curl.exe -4 --noproxy '*' -sS -o NUL -w "%{http_code} %{time_total}" --max-time 10 https://api.deepseek.com/
```

预期：YouTube `200`，DeepSeek `401`。

---

## 7. 构建与部署

### 7.1 WebUI

```powershell
cd webui
npm run build:mod
```

产物：

```text
webroot/assets/index-*.js
webroot/assets/style-*.css
webroot/index.html
```

### 7.2 shell 规范化

所有 `.sh`、`.conf`、`.md` 部署前必须是 LF：

```powershell
$t = [IO.File]::ReadAllText($p) -replace "`r`n","`n" -replace "`r","`n"
[IO.File]::WriteAllText($p, $t, (New-Object Text.UTF8Encoding($false)))
```

Windows CRLF 会让 Android `sh -n` 全部失败。

### 7.3 部署

```sh
# 只更新文件，不重启
tar -xzf module.tar.gz -C /data/adb/modules/auto_hotspot
chmod 755 .../tools/*.sh .../*.sh
chmod 644 .../webroot/... .../module.prop
```

除非用户明确同意，不要用 `restart.sh` 或重启手机来部署 UI；会中断连接。

---

## 8. 当前配置要点

```ini
PHONE_ALIAS_IP=192.168.1.1
PHONE_ALIAS_PREFIX=24
PHONE_AP_MAC_STABLE=1

VPN_SHARE=auto
VPN_SHARE_USB=1
VPN_SHARE_DNS_FALLBACK=223.5.5.5

DHCP_DNS=1
DHCP_DNS_ADDR=192.168.1.1

VIP_FORWARD=1
VIP_ADDR=192.168.1.2
VIP_PC_MAC=aa:bb:cc:dd:ee:ff
VIP_MAP=
```

实际 config 不要提交到公开仓库；只提交 `config.conf.example`。

---

## 9. 已知问题 / 技术债

1. **`is_hotspot_on` 只看接口**
   - SoftApManager=0 但 wlan2 残留时会误判；
   - 需要更可靠的 SoftAP 健康检查（`dumpsys wifi`/`cmd wifi status`），但避免每轮太重。
2. **DHCP option6 只可靠下发一个 DNS**
   - Android DHCP 实际只给 PC 一个 `192.168.1.1`；
   - 223 备用需要客户端自己配；PC 目前是手动双 DNS。
3. **真正的 DHCP 静态租约未实现**
   - Android 16 DHCP 由 networkstack Java `IpServer` 持有 67；
   - 接管/替换会与 Tethering 冲突，高风险；
   - 当前只有 VIP 固定入口。
4. **Astrill/外部网络抖动**
   - Astrill 重连窗口内，已建立 TCP 仍可能失败；
   - 模块只能 fail-open，不能保证零 transport error。
5. **VIP PC 自身访问 `.2`**
   - PREROUTING 排除了 target 自己，PC 访问 `.2` 不会 hairpin；
   - PC 本机服务请用 `127.0.0.1`。
6. **WebView 缓存**
   - 部署 UI 后必须彻底关闭/重开管理器。
7. **位置精度**
   - 室内 GPS 可能只有几小时前缓存；
   - 1.72 接受 12h 内缓存；需要更新鲜定位时到窗边/户外。

---

## 10. 待办建议（按优先级）

1. **SoftAP/DHCP 健康检查**
   - 在 `daemon`/`forceap` 中检测 `SoftApManagers` 与 `wlan2:67`；
   - 异常时自动 `forceap off/on`，而不是只看 wlan2。
2. **真正的按 MAC 固定 DHCP IP**
   - 只在有把握接管 67 时做；
   - 否则继续保持 VIP 方案，不混进稳定链路。
3. **DHCP option6 备用 DNS**
   - 先确认 Android DHCP 是否支持多 DNS；
   - 不支持就明确文档写“客户端需自备 223”。
4. **VIP 多客户端 UI**
   - 当前后端 `VIP_MAP` 已支持；
   - WebUI 设备详情可继续完善。
5. **长稳测试**
   - 连续 2h：`5353` 唯一、`20450` 不抖、PC 不 000；
   - 失败时抓 `api status`、`ss`、`ip rule`、`dumpsys tethering`。

---

## 11. 不要做的事

- 不要启动第二个 5353 dnsmasq。
- 不要让 stabilityd 直接清 `20450/2001`。
- 不要 kill `networkstack.process`。
- 不要在用户正在使用时重启 daemon/手机来“验证”。
- 不要把 Windows CRLF 的脚本部署到 Android。
- 不要把真实 `config.conf`、SSH 私钥、代理密码提交到公开仓库。
- 不要把 VIP 当成 DHCP 静态租约宣传。

---

## 12. 关键日志/文件

```text
/data/local/tmp/auto_hotspot.log
/data/local/tmp/vpn.health
/data/local/tmp/tunshare.failopen
/data/local/tmp/ah_dhcpdns.on
/data/local/tmp/ah_vip.state
/data/local/tmp/ah_vip.sig
/data/local/tmp/auto_hotspot.lastfix
/data/local/tmp/auto_hotspot.force
```

WebUI 资源：

```text
/data/adb/modules/auto_hotspot/webroot/index.html
/data/adb/modules/auto_hotspot/webroot/assets/
```

---

## 13. 交接结论

当前链路已经能稳定提供：

- 手机固定 `192.168.1.1`；
- PC 固定入口 `192.168.1.2`（VIP → PC 当前 DHCP）；
- DHCP option6 下发 `/192.168.1.1`；
- 5353 单实例、20450 单写者；
- 在线设备 M3 详情 + MAC→VIP。

但必须记住：**Android Tethering 的 SoftAP/DHCP 状态本身会有残留，模块不是网络栈的替代品。** 出问题时优先恢复 SoftAP/DHCP，不要在 DNS/规则层继续叠兜底。
