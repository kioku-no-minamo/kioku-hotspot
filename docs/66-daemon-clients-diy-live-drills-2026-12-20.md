# 66. 1.99 真机演练：hotpolicy 全分支 / clients kick·portal·白名单重启持久化 / diy on·off

> [← 返回文档索引](README.md) · [← 63 hotpolicy](63-hotpolicy-go.md) · [← 48 clients/diy](48-clients-diy-protocolization.md) · [← 64 过夜观察](64-overnight-vpn-absent-soak-rollover-2026-12-20.md)
>
> 2026-12-20 16:20–17:10 在设备 1.98（后 1.99 接入 daphase）上做的安全演练；每项都有备份 + detached 自动回退 / 恢复校验。
> **注意**：16:50 与 16:58 两次重启后外部 VPN 应用（Astrill/Zoog）未自动重连，`vpn=absent`、`upstream=223.5.5.5`（fail-open），
> 重启后 hotspot 网段从 10.119.89.0/24 变为 172.26.197.0/24，再变为 10.127.74.0/24；固定别名 `192.168.1.1` 始终可 SSH。
> 本地 `ssh` 目标从旧 `10.119.89.206` 改为 `192.168.1.1`（p 8022）。

## 1. hotpolicy 全分支真机（1.98，Go 路径默认）

设备条件：`force=1`、`CLOSE_CONFIRM=2`、`POLL_INTERVAL=30`；充电状态随无线充电器上下线变化（16:25:55 曾 on charger 2；16:45 后 discharging）。
用临时移走 `/data/local/tmp/auto_hotspot.force`（+必要时 `owned`）让 daemon 走条件分支；每项完毕立即还原，detached 25–230s 兜底。

| 动作/分支 | 时间 | 真机证据 | 恢复 |
| :--- | :--- | :--- | :--- |
| **skip-manual** | 16:24:54 | 移 force+owned → `✗ no charger connected (status=3)` → `· conditions not met, but hotspot was opened manually, not closing it`；热点保持 | 16:24:54 还原；hotspot/ap 正常；PC ping |
| **disable（第二败）** | 16:25:23–26 | 承接上一轮 manual 遗留 `fail_count=1`；移 force → 下一拍 `→ disabling hotspot` → `✓ hotspot disabled` / `hotspot state: off`；AP 中断约 35s；16:25:55 无线充电上线 → 16:25:58 `→ enabling hotspot` → `hotspot enabled`（`conditions met, hotspot kept` 16:26:29） | force 16:26:48 还原；PC ping 恢复 |
| **keep-ours** | 16:27:26 | 移 force；charge ok（on charger 2, 76% > 50%）→ `· conditions met, hotspot kept (opened by this script)`；热点保持 | 立即还原 force；PC 正常 |
| **debounce 1/2 + 第二败 disable + idle-off + re-enable** | 16:28:04–16:29:36 | 临时 `MIN_BATTERY_LEVEL=99` + 重启 daemon（force）；移 force：16:28:04 `conditions not met yet (1/2, charge), hotspot kept` → 16:28:34 `→ disabling hotspot` → 16:28:38 `✓ hotspot disabled` → 16:29:06 **`· conditions not met, hotspot stays off`（idle-off）** → 16:29:06 还原 force → 16:29:33 `→ force mode: hotspot is off, enabling again` → 16:29:36 热点恢复（28s）；config 还原 MIN=50，daemon 重启 20198 | PC 16:28:39–16:29:36 断开约 57s 后自动重连；audit in sync；manifest ok |
| **temp 首败立即关** | 16:46:19–23 | 模拟充电（`dumpsys battery set wireless 1/status 2`）+ 临时 `MAX_BATTERY_TEMP_C=20` + 重启 daemon；16:46:19 `✓ on charger (2), 75% > 50%` → 16:46:21 **`✗ battery temp 26.9℃ > 20℃`** → `→ disabling hotspot`（未等 CLOSE_CONFIRM）→ 16:46:23 `✓ hotspot disabled`；16:46:24 还原 force → 16:46:53 re-enabled（28s）；config/battery 还原、daemon 26965 | PC 约 2min 后重连；audit sync |
| **geo debounce** | 16:49:21–22 | 模拟充电 + 临时 GEO center=0,0 + 重启；16:49:21 `✓ temps...` → 16:49:22 **`✗ location(cached(919s ago)) ... outside 300m geofence`** → `· conditions not met yet (1/2, geo), hotspot kept`（未关热点）；config/电池/daemon 还原 31712 | 全程 PC ping；audit sync |
| **charge debounce（正常无充电）** | 16:45:32（失败尝试） | 移 force → `no charger connected` → `(1/2, charge)` debounce；当时想测 geo 但因无充电先命中 charge → 立即还原 | 正常 |

→ Go hotpolicy 的 7 个 action 中真机已现场覆盖 **enable（force 重开）/ keep-ours / keep-manual?（未单独）/ debounce / disable / skip-manual / idle-off**；`keep-manual`（ok=1 & 热点手开）未单独演练，离线表覆盖。`HOTPOLICY_GO=0` 回落演练见 §5（1.99 启动日志）。
注意：`fail_count` 会跨轮累计（manual skip 那轮已 +1）；若要“干净 1/2→2/2”，应确保 force 分支先跑一拍清零，或用 `MIN_BATTERY_LEVEL=99` 连续两拍（上表第三行已做）。
`temp` 不看 CLOSE_CONFIRM、`geo` 走阈值，两者差异真机确认。

## 2. clients kick 真机（6s，PC）

16:49:34–16:49:50，`clients.sh kick 80:13:16:8d:e3:b6 6`（detached 到期后 `clients.sh apply`）：
- during（16:49:37）：`clients list` → `IPv6 封禁: 生效`、`v4 DROP: 8 包 / 308 字节`、`80:... 已封禁`、`当前封禁: 80:...`；`iptables -S AH_CLIENTS` = `-N AH_CLIENTS` + `-A AH_CLIENTS -j DROP`；**audit 此时 5 drift groups**（kick 的直达链不在 netctl 期望内，属临时策略；不是持久状态）。
- PC：16:49:44/51 ping=0（无法上网），16:49:53 ping 恢复；SSH 回来。
- after（16:49:47 到期 apply + 16:49:50）：`AH_CLIENTS` 清空、block 文件空、`clients list` 允许 PC、`audit in sync`、force=1；16:49:50 end。
- 备注：kick 期间 audit drift 5 属预期（netctl 审计只认 clients.json 持久意图）；到期 apply 后恢复 in sync。**portal 例外**：kick 不带 portal（白名单关，blocked 不触发 portal）。

## 3. clients 受限页面（portal）真机（PC 被拒 → 实际看到页面）

16:50:02–16:50:29：白名单开（`CLIENT_WHITELIST=1`）+ 无 `clients.allow` → PC 落入 blocked；`CLIENT_PORTAL=1`：
- during（16:50:06）：
  - `clients.json`：`want=1 allowed="" blocked="80:13:16:8d:e3:b6" portal=1 portal_ip=192.168.1.1 portal_port=8088`；
  - `clients list`：`受限页面=开`、`门户: 状态: 运行中 pid=24997 监听 192.168.1.1:8088`、`IPv6 封禁: 生效`、`v4 DROP: 19 包 / 1622 字节`、`v6 DROP: 1 包 / 689 字节`；
  - `AH_CLIENTS`：PC 的 udp/67、udp/53、tcp/53、tcp/8088 RETURN，末尾 `-j DROP`；v6 只有 `-j DROP`；
  - `AH_PORTAL`（nat）：`-p tcp --dport 80 -j DNAT --to-destination 192.168.1.1:8088`；`PREROUTING -i wlan2 -j AH_PORTAL`；
  - `portal.sh status`：运行中 pid 24997，页面 2413B；设备本地 `nc 192.168.1.1 8088` → `HTTP/1.1 200 OK Content-Length: 2413`。
- **PC 侧（被拒时）**：ping 192.168.1.1 = 0（ICMP 被 DROP）；`Invoke-WebRequest http://192.168.1.1/` → **200、len=2209、`<title>访问受限</title>`**（16:50:08/14/21 三次）→ 真实 captive portal 生效；SSH 被断。
- restore（16:50:26）：config 回 whitelist=0、allow absent；`clients.sh apply` → `AH_CLIENTS`/`AH_PORTAL` 清空、门户停止、`audit in sync`、PC ping/SSH 16:50:28 恢复；HTTP 192.168.1.1:80 拒绝（门户已停）。
- 备注：`portal.sh` 用 toybox `nc -l -p 8088 -s 192.168.1.1` 实际工作；页面 title 访问受限；`v4 DROP` 计数来自被拒 PC。

## 4. 白名单持久化：两次重启（第二次干净验证）

- **重启 #1**（16:50:46 设 whitelist=1 + allow PC → `reboot`）：hotspot 重建、网段变 172.26.197.0/24；boot safety service.d 95s（16:52:47）自动还原 whitelist=0/删 allow 后才重新连上，故仅证明 **config/allow 跨重启存在且 boot 恢复路径工作**，未直接观察白名单在运行期生效。
- **重启 #2**（16:58:20 → 17:04:34，safety 300s；PC 允许）：
  - 重启后 `CLIENT_WHITELIST=1`、`clients.allow=80:...` 仍在；`clients list` 白名单=开、PC `允许`；
  - `iptables -S AH_CLIENTS`：`-m mac --mac-source 80:... -j RETURN` + `-j DROP`；`ip6tables` 同形；
  - `audit in sync`；PC 实际连在 hotspot 上并能 SSH 到 192.168.1.1（**PC 被放行**）；daemon 13106 force=1、probe ok、hijack on；
  - 手动恢复：config whitelist=0、删 allow、`apply` → 链清空、audit sync、安全 service.d 删除；PC ping 正常。
- → **白名单 + allow 跨重启持久化，且 boot 后自动重新生效（PC 放行）** 真机验证。
- 重启后 **VPN 未自动重连**：`vpn=absent`（reason `no tun`）、`upstream=223.5.5.5`（fail-open）；`sing-box`/tunshare sb0 仍在但无 tun0；尝试 `monkey` 启动 Astrill/Zoog 未自动连接（需用户在手机 UI 点连接）。

## 5. diy 真机 on/off（--force 共存模式；framework wlan2 保留）

- `diy.sh on`（无 --force）→ 拒绝：`✗ the framework hotspot is up on wlan2`（不创建 ap0/意图）；`diy status` NONE。
- `diy.sh on --force`（17:07:56，detached 28s `diy off` 兜底）：
  - `✓ DIY AP up: ap0 ch6 10.42.0.1/24 upstream=rmnet_data1`；`diy status`：DIY/manual stack、iface ap0、SSID、ch6、hostapd running pid 16829；**wlan2 保留** `10.127.74.147 / 192.168.1.1 / 192.168.1.2/32`，PC 全程 ping=1；
  - `diy.json`：`want=1 iface=ap0 ip=10.42.0.1 prefix=24 subnet=10.42.0.0/24 upstream=rmnet_data1`；
  - `AH_DIY_FWD` 3 条（ap0↔rmnet_data1 ACCEPT+RELATED+RETURN）；`AH_DIY_NAT` `-s 10.42.0.0/24 -o rmnet_data1 -j MASQUERADE`；`netctl audit in sync`；
  - **dnsmasq failed (udp/67 busy or config error)** → `dnsmasq: NOT RUNNING (clients get no address)`：`--force` 共存时 system tethering 已占 UDP/67（预期冲突）；AP 起来了但没 DHCP/DNS；未客户端连接测试。
- `diy.sh off`（17:08:09）：`✓ DIY AP off`；`ap0` 删除；`diy.json want=0`；`AH_DIY_*` 链清空；`diy status` NONE（framework wlan2 仍 up）；`audit in sync`；wlan2/hotspot 正常；PC 无感。
- 再次 `diy off`（safety 17:08:19）：`diy off: nothing was running`（幂等）。
- **未做**：framework hotspot 关闭后的真正 diy 全量路径（hostapd+dnsmasq 在 67 空闲时、DHCP/DNS/客户端、切回 framework）——`--force` 仅验证 AP/意图/规则/清理/审计；dnsmasq 失败是 67 冲突（非 --force 模式需单独窗口，高风险）。

## 6. 状态/告警

- 演练期间多次 AP off/on + 重启 → `dns_restarts_today` 大幅增加（17:05 约 44；1h 24），`dns_alert=1`（reason `restarts_1h>=6`）；hotspot 恢复后 `dns_alert_reason` 为 restarts 阈值；**未清 alert/events**。重启后 `vpn=absent` 期间 `fail_open` / upstream 223 可能有 `fail_open` 副作用。
- 重启使 hotspot DHCP 网段变化（10.119.89→172.26.197→10.127.74）；`PHONE_ALIAS_IP=192.168.1.1` 与 VIP 192.168.1.2 始终在；SSH 应用 `192.168.1.1`。
- 演练结束（17:08 后）应确认：whitelist=0/allow absent、clients 链空、audit sync、diy NONE、force=1、daemon alive、manifest verify ok、无 integrity alert；`dns_restarts/alert` 待 1h 窗口自然回落。

## 7. 1.99 daphase / fallback / suspend 补记（17:22–17:35）

- 17:22 部署 1.99（ah-netd sha `edff90cf…`，manifest 167）；`ah-netd --help` 有 daphase；`ah-netd daphase --force 1 --owned 1 --hotspot-on 1` → `phase=force` + do_clear_air=1。
- 默认 Go（force）：启动 `· decision: hotpolicy=1 daphase=1`；17:27:01 / 17:31:23 / 17:33:31 `· daphase: Go path active (phase=force)`；force/热点/PC 正常。
- **HOTPOLICY_GO=0 回落**（17:30:06）：启动 `hotpolicy=0 daphase=1`；移 force 一拍 → `✗ no charger connected` → `(1/2, charge), hotspot kept`（旧块）；`daphase: Go path active (phase=normal)`；还原后 `hotpolicy=1 daphase=1`、config 113/0/0、audit sync。
- **DAPHASE_GO=0 回落**（17:30:57）：启动 `hotpolicy=1 daphase=0`；移 force → `(1/2, charge)` + `· daphase: shell fallback`；还原 `daphase=1`、config 113/0/0、audit sync。
- **suspend clear**（17:34:24、17:34:54）：SUSPEND_FILE + force 移走（真实 battery=Discharging）→ `idle suspend cleared (charger removed)` → `(1/2, charge)` debounce；热点保持；两次（owned 有/无）均如此；audit sync。**suspend_hold 未真机**：`/sys/class/power_supply/battery/status` 只读，`dumpsys battery set` 伪造的 charging 不被 daemon 的 sysfs 读取采纳（17:33:57 尝试命中 clear 而非 hold）；hotpolicy 的 temp/geo 用 dumpsys 伪造则有效（因 check_charging 读 dumpsys battery；check_temp 读 battery temp via dumpsys）。airplane 真机未演练（会断网/切射频）。
- 注意：`config.conf` **末尾无换行**；追加临时开关必须 `printf '\nNAME=val\n' >> config.conf`，否则与末行 `NETCTL_EVERY=4` 粘连 → config-validate error=1（已恢复）。
- 结束后：force=1、daemon 29492、hs=1、audit sync、PC ping；whitelist=0/allow absent；diy NONE；vpn=absent（重启后未重连）、upstream 223.5.5.5、dns_alert=1（restarts 阈值，未清）。

## 8. GitHub Actions 1.99

- 1.99 提交 `ebe3a80` 推送后 run **50611933960**（https://github.com/kioku-no-minamo/kioku-hotspot/actions/runs/50611933960，10:12:55Z–10:15:03Z）：**3/3 job success**（shell tests + static gates 46 文件 / Go 123 / WebUI）。此前 1.97（50588210641）、1.98（50593301513）、docs runs 均全绿。
- 17:37 起 VPN 自行恢复 `state=on`（upstream 198.19.255.254），`smoke --live` 169/0；`dns_restarts_today=47 / 1h=17 / alert=1 reason=restarts_1h=17>=6`（演练+重启；未清，随 1h 窗口回落）。

## 9. 21:16–21:19 真机补充：hotpolicy keep-manual + daphase airplane

- **keep-manual**：21:16 首轮仅 `dumpsys battery set level 80` 但 sysfs/status 仍 3 → 命中 skip-manual（重验）；21:17 用 `dumpsys battery set wireless 1; status 2; level 80` 后 `on charger (2), battery 80% > 50% (8.46W)`；**必须等 action 日志再还原 OWNED**（首轮 21:17:05 提前 touch OWNED → 变 keep-ours）：21:17:35 `· conditions met, hotspot was opened manually, leaving it alone`（keep-manual）；还原 force+owned、dumpsys reset；hs/ap 正常、audit sync、PC ping。
- **airplane（daphase，settings-only）** 21:17:59 设 `settings put global airplane_mode_on 1` → 21:18:01 `· ✈ airplane mode on` + `snapshot ... hotspot=ours force=1 wifi=1 bt=1 data=1` + `disabling hotspot (force mode overridden)`；21:18:02–04 hotspot disabled + Wi-Fi/Bluetooth/mobile data off（hs=3, wifi disabled, data=0, bt=0, PC ping=0）；21:18:06 设 0 → 21:18:31 `left airplane mode, restoring ...` + restoring Wi-Fi/Bluetooth/mobile data；21:18:34 force 重开 → 21:18:39 hotspot enabled；21:18:47 PC 恢复（离线约 35s）；end `airplane=0 force=1 owned=1 hs=7 ap=1 audit in sync`；AP_STATE `/data/local/tmp/auto_hotspot.airplane` 已清、STATE_DIR/air 已清；wifi/data/bt 还原。→ **daphase airplane 真机**；`suspend_hold` 因 sysfs status 在 21:16 后回到 Discharging 仍未真机（clear 已真机；hold 离线）。
- 21:18:52：VPN 短暂 `partial`（airplane 后恢复）、`dns_restarts_today=65 / 1h=6 / alert=1`（阈值；未清）；manifest ok、no integrity alert、PC ping。
