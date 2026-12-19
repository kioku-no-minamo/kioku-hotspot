# 52. DHCP option6 实测闭环（2026-12-19，1.94）—— DISCOVER=10.119.89.206；两模式 DNS 均可达

> [← 返回文档索引](README.md) · [← 49 native tether 重建 / DHCP option6](49-native-tether-rebuild-2026-12-19.md)
>
> 版本 **1.93/1.94**（`versionCode=94`）。1.93 期间做了三次 PC 侧重试（快速 stop/re-enable、暂停 daemon 后 AP 关 ~22s、
> `ipconfig /renew`）——PC 的 DHCP 租约 `Lease Obtained` 始终是 17:29:57、从未重新 DHCP，所以只看 PC DNS 无法判断 option6。
> **1.94 用 `tests/lab/dhcpdiscover`（Go，绑 wlan2 发 DHCPDISCOVER）直接读 Android DHCP 服务器的 option6**：
> native 与 normal 两模式都下发 **`10.119.89.206`（AP 接口 IP）**；normal 靠 netctl `AHCTL_DNS` 把 wlan2:53 全 DNAT 到
> 192.168.1.1:5353（模块 dnsmasq），native 由系统 `dns_tether` dnsmasq 监听 `10.119.89.206:53`（上游 218.104.78.2/58.242.2.2）；
> PC 用 `-Server 10.119.89.206` 在两模式下都解析成功。**DHCP option6 不是“未切换”，而是两模式都发 AP IP 且各有可用 DNS 路径**；
> PC 旧租约的 `192.168.1.1/223.5.5.5` 只是 17:29 历史值（也仍可用）。早期“option6 未验证”的结论在 §5 更正。

---

## 1. 步骤与观察（2026-12-19 19:15–19:24）

1. **进入 native 状态**：19:15:31 设 `NETMON_DNS=0`（validate 113/0/0）→ `ensure` 调度 worker → tether pid 13564 重建（19:15:36，upstream `218.104.78.2 58.242.2.2`）；
   mode=tun、target `198.19.255.254:53`、5353 停；PC DNS 仍 `192.168.1.1, 223.5.5.5`；`Resolve-DnsName` 走 192.168.1.1（DNAT 隧道）/223 均能解析。
2. **19:16:29 `cmd wifi stop-softap`**（root）：`Soft AP stopped successfully`。
   - daemon force mode 下一轮（19:16:36）日志 `→ enabling hotspot (TetheringManager)` → `tethering: OK`（19:16:37）→ `✓ hotspot enabled`（19:16:39）；
   - 新 `dns_tether` pid **9953** 运行，`dhcpdns native=on`、`hijack=off`、`state=off`（NATIVE_MARK 使 ensure no-op）；
   - 监控 PC WLAN：仍 `Status=Up / connected / IP 10.119.89.207 / gateway 10.119.89.206`（采样时未见长掉线；PC 可能只是短暂重连/未重新 DHCP）；
   - **`Get-DnsClientServerAddress -InterfaceAlias WLAN` 仍 = 192.168.1.1, 223.5.5.5**；`Resolve-DnsName one.one.one.one` 仍返回 1.1.1.1/1.0.0.1。
3. **切换后不稳定（19:19–19:22）**：`VPN health: up → down ( generate_204=000 =000)` / 恢复反复（19:19:37、19:20:06、19:20:23、19:20:38、19:20:57、19:21:27、19:21:44…）；
   mode 在 direct/tun 间切换；target 一度 5354（应急 base）；`dns_proxy_start` 反复切上游（198.19.255.254 ↔ 223.5.5.5）与 force_fb；
   `dns_restarts_today` 44→58、`dns_restarts_1h` 11→21；`dns_alert=1`（restarts_1h>=6）。PC 解析仍正常，audit 一直 in sync。
   - 不确定是 `cmd wifi stop-softap` 后 VPN/tun 重建的正常抖动，还是 Go vpnprobe 期间误报（两边 URL 都 000，随后恢复）；需要独立观察。
4. **19:23:39 恢复**：还原 `config.conf`（NETMON=1 NETMON_DNS=1 DHCP_DNS=1）→ `dhcpdns.sh start`（清 NATIVE_MARK、hijack=on、停 tether、`DHCP DNS advertised: option6=192.168.1.1 + 223.5.5.5`）；
   5353 重启（多次，最后 pid 21493/…），19:24:07 mode=tun，vpn=on、probe=ok、audit sync、tether=stopped、hijack=on、native=off；`dns_upstream` 短暂 223.5.5.5（force_fb TTL 余波）后应回主。
   PC 仍 `192.168.1.1, 223.5.5.5`，可解析。
5. **第二次（暂停 daemon，AP 真关 ~22s）**：20:26:11 再进 native（tether pid 16177）；20:26:47 `kill -STOP daemon 18944` → `cmd wifi stop-softap`（success）→ 14s 后 `kill -CONT`；日志 `20:27:09 → force mode: hotspot is off, enabling again` → `TetheringManager tethering: OK` → `20:27:11 ✓ hotspot enabled`；detached watchdog log `TOGGLE start 20:26:47 / daemon STOP / softap stopped / daemon CONT 20:27:01 / hotspot back 20:27:36`；tether 10633、native=on、mode=tun、target tunnel、vpn=on、audit sync。
   - PC WLAN 掉线后重连（同 SSID/IP 10.119.89.207）；**`ipconfig /all`：Lease Obtained 仍是 2026-12-19 17:29:57（Lease Expires 21:27:15→21:28:21），DNS 仍 192.168.1.1/223.5.5.5** → Windows 重连保留原租约、未重新 DHCP。
6. **第三次（native 下 `ipconfig /renew WLAN`）**：20:28:27 设 NETMON_DNS=0；20:28:52 tether 19629、mode=tun、target tunnel、5353 停；PC `ipconfig /renew WLAN` rc=0 / 0.1s；**Lease Obtained 仍 17:29:57（Expires 21:29:00）**、DNS 仍 192.168.1.1/223.5.5.5；Resolve 正常。20:29:09 还原 NETMON_DNS=1 + `dhcpdns.sh start`：dns 8391、tether stopped、hijack on、mode tun、target 5353、vpn on、probe ok、audit sync。

## 2. 结论（诚实）

> **1.94 更正**：以下 §2/§3 是 1.93 当时只看 PC DNS 的结论（PC 未重新租约，故无法判断）；DHCP option6 已由 §5 的
> DHCPDISCOVER 实测闭环：两模式 option6 都是 `10.119.89.206`，normal/native 各有可达 DNS 路径。保留 §1–§3 作为过程记录。

- **DHCP option6 仍未验证**：三次尝试（快速 stop/re-enable、daemon 暂停 14s + AP 关 ~22s、native 下 `ipconfig /renew`）后，PC 的 **DHCP 租约 `Lease Obtained` 始终是 17:29:57**（只更新了 Expires）→ **PC 根本没重新走 DHCP**，所以 DNS 一直显示旧租约的 192.168.1.1/223.5.5.5；这既不能证明切换成功，也不能否定（Android DHCP 服务器是否已发新 option6 未知）。
- 旁证（只读）：`dumpsys tethering` 20:26:07（第 2 次 toggle 重开热点）显示 `SET DNS forwarders: network=100 dnsServers=[218.104.78.2, 58.242.2.2, 2408:...]` → 重开后 TetheringManager 的 **DNS forwarder 是蜂窝 DNS（native）**；`defaultIPv4DNS: [8.8.4.4, 8.8.8.8]`；`ndc tether dns list` 仅返回操作成功（空）；`/data/misc/dhcp/dnsmasq.leases` 0 字节。即系统 tether 上游已是 native，但 **DHCP option6 实际发给客户端的值仍无法从 PC 旧租约确认**。
- 本次 toggle 造成 **VPN health 抖动、force_fb/代理重启增多**（`restarts_1h` 21、`alert=1`），已恢复 normal 配置；不建议在活跃使用期反复做该操作。
- 19:46:07、19:53:21/24 又出现**自然 S-hang**（context 均 `state=S wchan=wait_woken`；19:53:24 再触发 force_fb→223.5.5.5 120s，19:55:45 TTL 回主）→ 到 20:00 `dns_restarts_today=68 / 1h=27 / dns_alert=1`，**既有 toggle/测试重启、也有自然 S-hang**，不能全归因于测试；每 1h 滑窗自动回落。
- 之前 1.85 的“需热点 toggle”仍是未验证方向；本轮只确认“快速 softap stop/re-enable”不足以让 PC 重新取 DNS。

## 3. 下一步（可做）

1. **让 PC 真正重新 DHCP**：`ipconfig /release` 需管理员权限（本机 shell 非管理员，前两次 `ipconfig /release/renew` 0.15s 内返回、IP 未变，疑似未执行成功）；需用管理员 PowerShell 或重启 WLAN 适配器（`Restart-NetAdapter` 需 admin）；或用另一台新客户端连接热点（无旧 lease/DNS 缓存）。
   本次已确认：`ipconfig /renew WLAN`（非管理员）rc0 0.1s、Lease Obtained 不变；PC 重连 AP 也保留原租约（17:29:57）。**必须用管理员 `ipconfig /release` 或全新客户端**才能验证 option6。
2. **检查 Android 侧 DHCP option6 来源**：`dumpsys tethering` / `TetheringManager` 的 dhcp option 与 `ndc tether dns set/list`；看 native tether 时 option6 是否仍为 192.168.1.1/223.5.5.5（可能由缓存 `/data/misc/dhcp` 或系统 Tethering 配置决定）。是否需要在 `native=on` 时调用 `ndc tether dns set`（写 upstream DNS）而非 no-op。
3. 更长关闭热点（例如 10–20s 保持 off 再让 daemon 重开）以强制 PC 重连 DHCP；用 `cmd wifi stop-softap`+临时移除 force 或等待条件；注意 AP 断线风险。
4. `dns_alert` 语义：NETMON_DNS=0 下 tether running 时 `dns_report` 仍按 restarts 1h/`dns_up=0` 可能告警；是否区分。

## 4. 测试 / 发布（1.93）

- 全量 shell：**34 文件 / 2957 断言 / 0 失败**（Windows）；**WSL Ubuntu 26.04 34 文件 / 34 通过 / 2926 断言**（少 31 条环境条件断言：webui/log/state 等；文件全过）。新增 `test_pathvip_probe` 278/0、`test_diy` 140/0；`test_netd` 148（Windows）/154（WSL）；`test_ownership` 55→69；`test_features` 46→54；`test_clients` 106/0、`test_netctl` 125/0；`test_dns_rtt` 73/0、`test_cache_metrics` 119、`test_vpnprobe` 118、`test_dhcpdns_rebuild` 26 等。
- Go：顶层 **68**（Windows 65 PASS/3 SKIP；Linux amd64 test binary 在 WSL **68 PASS / 0 FAIL / 0 SKIP**）；`go vet` rc0。
- `buildId=93-20261219T115000Z-nogit`、**files=150**（1.92 的 146 + docs/50–52 + `conf/schema/diy.schema`）；`manifest verify ok=1`、guard clean、`manifest-check` 2/0、`smoke --live` 166/0、`audit in sync`。
- 设备 1.93：`ah-netd 1.93`（sha `7471ff26…`，6,488,224B）、`stabilityd 19426`、`netwatch 27108`；`pathprobe`/`vipprobe` 真机直跑与 `net.json` 一致（`path_ok=1/client_path=relay/client_src=10.119.89.207/...→sb0(20450)`、`vip_ok=1/vip_target=10.119.89.207`）；`vpn=on`、`probe=ok`、`tether=stopped`、`hijack=on`、`native=off`、`target=192.168.1.1:5353`、`upstream=198.19.255.254`、`audit in sync`、config 113/0/0；`clients.json want=0`；无 `diy.json`（旧行为）。
- 19:16–19:24 的 DHCP toggle/flap 后：`dns_restarts_today=58`、`1h=21`（19:24 快照）；20:00 `dns_restarts_today=68`、`1h=27`、`dns_alert=1`（含 19:46:07、19:53:21/24 自然 S-hang 与 force_fb；1h 滑窗后回落；未清事件）；20:29 两次 toggle/renew 后 `dns_restarts_today=88`、`1h=27`，恢复后 `dns_upstream=198.19.255.254`、`dns=8391`、`vpn=on`、`probe=ok`、`audit in sync`；PC 解析正常。
- 保留未做：DHCP option6（见 §2/§3）、真机 `diy on/off`、`diy` 的 local_network/TERMUX_SSHD、真机 path weak / vip 故障注入、Go 阶段 2 状态机/主循环/daemon 等（docs/50/51、docs/49 §4.1）。

## 5. 1.94 补测：DHCP option6 已闭环（DHCPDISCOVER）

### 5.1 方法

- 新增 `tests/lab/dhcpdiscover/main.go`（不打包；纯 Go stdlib；`SO_BINDTODEVICE` 绑 `wlan2`，向 `255.255.255.255:67` 发
  **DHCPDISCOVER**（`-msg 1`，`-flags 0x8000`，可指定 `chaddr`），读回 **DHCPOFFER** 的 option 6 DNS）。
  **必须绑 wlan2**：不绑时广播走默认路由到蜂窝，会被上游运营商 DHCP（`10.165.133.200`，option6=`218.104.78.2,58.242.2.2`）回答——这本身也旁证了 native 上游 DNS。
- 同一工具也尝试过 DHCPINFORM（msg 8）：Android AP DHCP 服务器不回答 INFORM（无论 wlan2 绑定/广播/单播），DISCOVER 可回答。

### 5.2 实测（2026-12-19 20:32–20:35）

| 模式 | 设备状态 | DHCPDISCOVER 的 DHCPOFFER | DNS 实际路径 | PC `Resolve-DnsName -Server 10.119.89.206` |
| :--- | :--- | :--- | :--- | :--- |
| **native** (`NETMON_DNS=0`) | tether pid 16496、mode=tun、target `198.19.255.254:53`、模块 5353 停 | `serverid=10.119.89.206`；fake MAC → yiaddr `10.119.89.1`；PC MAC → yiaddr `10.119.89.207`；**OPTION6_DNS=10.119.89.206** | 系统 `dnsmasq`(16496) 监听 `10.119.89.206:53`（UDP/TCP，还有 127.0.0.1/::1）；上游 218.104.78.2/58.242.2.2 | **成功** 1.1.1.1/1.0.0.1 |
| **normal** (`NETMON_DNS=1`) | tether stopped、5353 pid 20047 监听 `192.168.1.1:5353` | `serverid=10.119.89.206`；fake MAC yiaddr `10.119.89.1`、PC MAC `10.119.89.207`；**OPTION6_DNS=10.119.89.206** | `10.119.89.206:53` 无监听；但 `AHCTL_DNS` 两条规则：`-i wlan2 -p udp/tcp --dport 53 -j DNAT --to-destination 192.168.1.1:5353`（**所有 wlan2:53**） | **成功** 1.1.1.1/1.0.0.1（192.168.1.1 / 223.5.5.5 也成功） |

- 旁证：`dumpsys tethering` 20:26:07 重开热点时 `SET DNS forwarders: network=100 dnsServers=[218.104.78.2, 58.242.2.2, 2408:...]`；`defaultIPv4DNS: [8.8.4.4, 8.8.8.8]`；`/data/misc/dhcp/dnsmasq.leases` 0 字节（DHCP 服务器是 `com.android.networkstack.process`，`:67` on wlan2）。

### 5.3 结论

1. **Android DHCP 服务器在 normal/native 两模式下都下发 option6 = `10.119.89.206`（热点接口 IP）**；它不随 `dhcpdns`/`ndc tether dns` 改为 192.168.1.1/223.5.5.5（PC 旧租约里的 192.168.1.1/223.5.5.5 是 17:29 历史租约，不是当前 DHCP 应答）。
2. **新客户端在两模式下都能通过 option6 解析**：normal 下 `AHCTL_DNS` 劫持所有 `wlan2:53` → `192.168.1.1:5353` 模块 dnsmasq；native 下系统 `dns_tether` 直接监听 `10.119.89.206:53`，上游已恢复蜂窝 DNS。
3. **所以 DHCP option6 已闭环/可用**；不是阻塞项。之前“option6 没切到原生 DNS”的说法不准确——它本来就是 AP IP，切换的是“谁在该 IP 上应答/怎么 DNAT”。
4. 仅剩：让**已存在的 PC 租约**更新为 10.119.89.206 需管理员 `ipconfig /release`/新客户端；不更新也不影响（旧 192.168.1.1 在 normal 仍被 DNAT；native 下 PC 默认解析也实测成功）。若要让 PC 旧租约在 native 下也直接走 10.119.89.206，需管理员操作或等租约 21:29 到期后重连。
