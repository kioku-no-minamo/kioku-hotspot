**English** | [简体中文](README.zh.md) | [日本語](README.ja.md)

# Auto Hotspot Trigger

A KernelSU-based Android module that turns the hotspot on automatically only when **charging state / battery level**, **temperature** and **geofence** conditions are satisfied at the same time, and turns it off as soon as any of them fails. Only hotspots opened by this module are closed — **a hotspot you opened by hand is never touched**.

- Tested on: OnePlus 15T (PLZ110) / Android 16 / KernelSU
- No Termux packages required; at runtime it only uses the system's own `sh`, `ip`, `dumpsys`, `cmd` and `app_process`
- Tethering goes through **TetheringManager** (the same path the Settings app uses), so DHCP/NAT behave normally and client machines really do get internet access
- The phone keeps a fixed address **`192.168.1.1`** inside the hotspot, so you can SSH straight in

## Features

| Capability | Description |
| :--- | :--- |
| Connections view | The WebUI lists recent connections newest-first (domain, port, protocol, egress, bytes; source: the sing-box Clash API). Tap one to build a routing rule — block, direct via cellular, or force-VPN — matched by domain, suffix, port and protocol. Rules live in `rules.tsv` and are compiled into sing-box ahead of the built-in CN split |
| Condition-based trigger | On when charging, battery > 50 %, temperature within limits and inside the geofence |
| Anti-flapping | Non-thermal conditions must fail 2 consecutive rounds before the hotspot is closed; thermal failures close it immediately |
| Manual hotspots untouched | A state flag distinguishes "opened by the script" from "opened by the user" |
| Fixed gateway | Alias `192.168.1.1` + `local_network` route, maintained automatically together with the hotspot. The AP's MAC is pinned to a persistent value, so client-side ARP-spoofing detectors (火绒 / 360) no longer mistake the gateway for an attacker; a subnet clash with another interface skips the alias instead of fighting over it |
| SSH allow-list | The hotspot subnet is inserted into the `TERMUX_SSHD` allow-list automatically |
| Reusable location | `loc` / `loc --raw` returns the current coordinates at any time |
| Force mode | `ah on` / `ah off` — keep the hotspot on regardless of conditions until you switch it off |
| Airplane-mode guard | Turning airplane mode on overrides force mode: the hotspot is closed and Wi-Fi / Bluetooth / mobile data are switched off. The previous state (hotspot owner, force mode, Wi-Fi / Bluetooth / mobile data) is snapshotted first and restored when airplane mode goes off, surviving daemon restarts |
| Single entry point | `ah` subcommands: status / on / off / restart / log / loc / clients / ap / pcip / vpn |
| Hotspot over VPN | When a VPN is detected, hotspot clients' **traffic and DNS** are pushed into the tunnel, with optional IPv6 blocking to prevent leaks; controlled at any time with `ah vpn`; USB-tethered clients are covered too |
| Hotspot relay (sing-box) | Some commercial VPNs (Astrill 4.5.0) drop **forwarded** packets because they have no owning uid inside the tunnel. Optional relay: client traffic enters a bundled sing-box tun (`sb0`), sing-box re-originates the sockets as uid 0, and the upstream VPN accepts them. Covers Wi-Fi + USB, configurable run uid (`SB_UID`), exit self-check (`SB_PATH_CHECK`) and fail-closed (`SB_REQUIRE_VPN`). Requires `VPN_SHARE=auto` so DNS keeps going through the tunnel |
| Client control | Allow-list / client limit / kick, all implemented with `iptables -m mac`; **off by default** (anyone with the password can join) — turn it on when you want "my devices only" |
| Captive notice page | With the allow-list enabled, unauthorised devices requesting any web page (HTTP) are redirected to a local notice page shipped with the module instead of being silently cut off; it is served by the system's own `nc`, with zero extra dependencies |
| Web UI | Module WebUI (Material 3): status, control, config, logs, plus a "Devices" tab (client control, live clients with per-client traffic, port forwarding, power stats) and backups on the "Config" tab (client control / port forwarding / stats / backup); everything reuses the same scripts, there is no second copy of the decision logic |
| Launcher icon | Installing the module adds a ~21 KB companion app; its icon in the app drawer opens the WebUI directly (it does not prompt to add a home-screen shortcut — drag it out of the drawer yourself, or run `tools/pin.sh`); grant root once in the manager |
| Persistent notification | Native ongoing notification (posted by the companion app): status, **client count**, **up/down throughput**, battery, VPN, plus "Open WebUI" / "Force toggle"; it replaces the system hotspot notification |
| Localisation | 简体中文 / 日本語 / English (plus a joking Latin overlay, `la`): app label, toasts, persistent notification, module card description and WebUI all follow the system language (the WebUI also has a manual switch) |

## Quick start

Day-to-day operations are all behind a single `ah` command (run it in Termux):

```bash
ah status     # overview: mode / daemon / battery / hotspot / address / clients / location
ah on         # force the hotspot on (ignores every condition)
ah off        # leave force mode
ah vpn status # is hotspot traffic going through the VPN (on / off / detect)
ah restart    # restart the daemon after editing the config
ah loc        # current location
ah help       # every subcommand
```

See [03 Operations](docs/03-operations.md) for details. If you would rather not type commands, use **KernelSU Manager → Modules → Auto Hotspot Trigger → WebUI** (WebUI usage and troubleshooting: § 6.2).

Installing the module adds an "Auto Hotspot" companion app, so an icon shows up in the app drawer; tapping it opens the WebUI. It does **not** ask to add a home-screen shortcut — drag the icon out of the drawer yourself, or run `tools/pin.sh`. If it asks for root, enable **Auto Hotspot** under "Superuser" in the manager and it will open instantly from then on. See § 6.3.

> **Note when installing from this repository**: `companion/AutoHotspot.apk` is excluded by `.gitignore`, so a fresh clone does not contain it, and the home-screen icon step is **silently skipped** (the module itself works fine). Build it once if you want the icon: `cd companion && ./build.sh`. See [05 Rebuilding the components](docs/05-build.md) §9.

```bash
# 1) Edit the config: geofence centre/radius, battery threshold, temperature threshold
vi /data/adb/modules/auto_hotspot/config.conf

# 2) Restart the daemon (required after editing the config)
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'

# 3) Follow the log
tail -f /data/local/tmp/auto_hotspot.log

# 4) Inspect the state (instances / battery / hotspot / location / recent log)
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

Everything starts automatically on boot; no further action is needed.

## Documentation

The full index is in **[docs/README.md](docs/README.md)** (browse by purpose / by number / by reading path).

> The documents below are currently written in Simplified Chinese.

| Document | Contents |
| :--- | :--- |
| [01 Architecture](docs/01-architecture.md) | Execution flow, module file tree, runtime files |
| [02 Configuration and decision logic](docs/02-config.md) | Every option, charging/temperature/location algorithms, hotspot ownership |
| [03 Operations](docs/03-operations.md) | Restart, status, testing location, uninstall, WebUI usage and troubleshooting |
| [04 Internals and pitfalls](docs/04-internals.md) | 21 implementation notes (redaction, uid 1000, routing tables, thermal-zone units …) |
| [05 Rebuilding the components](docs/05-build.md) | `GetLoc` / `StartTether` sources and build steps; sing-box download, `sbwrap`, release zip |
| [06 FAQ / privacy / compatibility](docs/06-faq.md) | Fault table, privacy notes, version compatibility |
| [07 Troubleshooting](docs/07-troubleshooting.md) | 15 real-world faults: symptom → diagnosis → fix |
| [08 Diagnostic commands](docs/08-commands.md) | Common commands, phone side and PC side |
| [09 Self-check table](docs/09-checklist.md) | Symptom → check first → usual cause |
| [12 Hotspot traffic over VPN](docs/12-vpn-share.md) | How it works, configuration, `ah vpn`, measured evidence, troubleshooting |
| [14 Cross-ROM / cross-device portability](docs/14-portability.md) | Dependency layering, compatibility matrix, porting checklist |
| [15 Client control / captive page / port forwarding / stats / backup](docs/15-advanced.md) | Allow-list/limit/kick, redirect page for unauthorised devices, DNAT port forwarding, power stats, config backup, WebUI Devices tab |
| [16 Hotspot relay (sing-box)](docs/16-tunshare.md) | Why Astrill drops forwarded packets, `sb0` relay architecture, `SB_UID` / path self-check / fail-closed, licensing |

**Additional documents** (original investigation notes)

| Document | Contents |
| :--- | :--- |
| [10 Wi-Fi latency spike investigation](docs/10-latency-case.md) | Field notes: the root cause was Windows WLAN AutoConfig background scanning; after `netsh wlan set autoconfig enabled=no` p90 went from 100 ms to 6 ms |
| [11 Latency fingerprint handbook](docs/11-latency-fingerprints.md) | "Symptom → suspect → verification command" quick-reference list |

## Module layout

```
/data/adb/modules/auto_hotspot/
├── module.prop
├── README.md            this file (index)
├── config.conf          configuration (coordinates and password — never publish)
├── config.conf.example  configuration template
├── daemon.sh            main loop: evaluate conditions + toggle the hotspot
├── vpnshare.sh          route hotspot traffic through the VPN (apply / revoke / status / probe)
├── tunshare.sh          relay client traffic through sing-box (sb0) so the upstream VPN accepts it
├── conf/singbox.json    sing-box config (tun in, direct out, no auto_route)
├── bin/                 sing-box (not in git; fetched) + sbwrap (built from src/sbwrap.c)
├── LICENSES/ THIRD-PARTY.md  third-party notices for the bundled sing-box
├── service.sh           boot entry point: prepare the runtime and start the daemon
├── customize.sh         install hook: install the icon/notification app + pre-grant notification permission
├── uninstall.sh         uninstall hook: drop the notification + remove the companion app
├── companion/           launcher icon app (sources + prebuilt APK)
│   ├── AutoHotspot.apk  ~21 KB, tap the icon → open the WebUI as root; also owns the native notification
│   ├── build.sh         one-shot build with aapt2 + d8 + apksigner
│   └── src/ res/        Java sources and resources
├── webroot/             WebUI as served to the manager / launcher icon (Material 3)
│   ├── index.html       shell page; loads the bundle below
│   ├── assets/          index-<hash>.js + style-<hash>.css — build output of webui/
│   └── api.sh           backend: read-only state + forwards actions to the existing scripts (no re-implementation)
├── docs/                documentation (01–16 in this directory)
├── portal/
│   └── index.html       captive notice page (what unauthorised devices see)
├── tools/
│   ├── ah.sh            every `ah` subcommand
│   ├── restart.sh       restart the daemon
│   ├── killdaemon.sh    kill every instance precisely
│   ├── status.sh        state at a glance
│   ├── smoke.sh         pre/post-deploy smoke test (syntax, files, runtime consistency)
│   ├── forceap.sh       force mode: keep the hotspot on regardless of conditions (on/off/status)
│   ├── pcip.sh          look up the current IP of a hotspot client by MAC
│   ├── clients.sh       client control: allow-list / limit / kick / notice page
│   ├── portal.sh        captive notice page server (toybox nc, single port)
│   ├── portfwd.sh       port forwarding (nat DNAT + FORWARD accept)
│   ├── stats.sh         per-day totals: duration / sessions / peak / power / max temperature
│   ├── netmon.sh        traffic stats: per-client bytes + approximate per-domain ranking
│   ├── diy.sh           manual soft-AP stack (no system_server); `ah diy`
│   ├── backup.sh        config backup / restore
│   ├── notify.sh        persistent notification (broadcast to the app) + suppress the system hotspot notification
│   ├── ui.sh            open the WebUI (equivalent to tapping the launcher icon)
│   ├── pin.sh           add a home-screen icon manually
│   ├── l10n.sh          language detection / make the module card description follow the system language
│   ├── vpn.sh           CLI entry point for hotspot-over-VPN
│   ├── build-sbwrap.sh  compile bin/sbwrap from src/sbwrap.c (Termux / device)
│   ├── fetch-singbox.sh download the official static sing-box into bin/
│   ├── build-release.sh release zip: fetch + package + verify + SHA256SUMS
│   └── package.sh       build a flashable zip from a whitelist (dev-side; see 05 §11)
├── getloc/classes.dex   location component
└── tether/classes.dex   hotspot toggle component (TetheringManager)
```

Sources kept in this repository but **not** installed under `/data/adb/modules/auto_hotspot/`:

| Path | Contents |
| :--- | :--- |
| `webui/` | WebUI sources (Vite + Lit + `@material/web`); `npm run build:mod` regenerates `webroot/` |
| `src/` | Java sources of `getloc/` and `tether/`, plus `sbwrap.c` (privilege-drop launcher for sing-box) |
| `legacy/` | The pre-1.22 single-file WebUI, kept for reference only |

`webroot/` is a **build artifact**: edit the UI in `webui/src/`, never in `webroot/assets/*.js`. See [05 Rebuilding the components](docs/05-build.md) §10.

## Changelog

| Version | Changes |
| :--- | :--- |
| 1.95 | **wake 等待入 Go + 取证深化 + 直连上游采样 + clients pause 真机**：① **Go 阶段 2f** 新 `ah-netd wakewait`（inotify/`--also-file`/poll 降级；不删 wake/CELL_CPU_REQ；`sleep_loop` Go 优先，`WAKEWAIT_GO=0`/坏输出回落旧 0.25s 循环）；真机进程出现 `wakewait --wake-file … --also-file …/dns-cell.cpu-restart`，`dns-freeze` drill 14/0 9.5s、恢复 0.7/0.8s；Go **89**（Win 85+4 skip；Linux 89/0）；test_wakewait 175/0、dns_single 253/0；docs/59；② **S-hang 取证深化**：首次 probe 失败新事件 `dns_probe_fail_context`（`recvq=0` 有效 vs `-`、state/wchan/io/load/dnslog/tail/net；不改 2-strike/冷却）+ `dns_watch_context` 末尾 `dnslog_tail`（T drill 真机 capture query/reply 尾）；test_probe_context 58/0、test_dns_single 253/0、test_netd 173/0；docs/57；③ **直连上游 RTT 采样** 新 `tools/dns-rtt-direct.sh`（绕过 5353 缓存直连 dns.up + 223 对照，9 列 TSV + report 含 >=200ms 次数/比例；service.sh 自启）；设备 pid 12746、首 6 样本 primary msft max **358ms** ge200 1/6、ctrl 0；test 171/0；docs/58；④ **clients pause 真机**（假 MAC）：`AH_PAUSE` 实链 `! -d 192.168.1.0/24 -m mac --mac-source … -j DROP`、FORWARD 头顺序、`audit in sync`、unpause 清链，PC 无影响（docs/48 §10）；⑤ 全量 **40 文件/4062**（WSL 4030）、Go 89 |
| 1.94 | **DHCP option6 闭环 + S-hang 相关性量化 + Go vpnstate + witness 加固 + 缓存指标 UI**：① **DHCP option6**：新增 `tests/lab/dhcpdiscover`（Go，绑 wlan2 发 DHCPDISCOVER）→ normal/native 的 **OPTION6_DNS 都是 10.119.89.206**；normal `AHCTL_DNS` 把 wlan2:53 全 DNAT→192.168.1.1:5353，native 系统 dnsmasq 监听 10.119.89.206:53（上游 218.104.78.2/58.242.2.2）；PC 用 `-Server 10.119.89.206` 两模式解析成功；PC 旧租约（Lease Obtained 17:29:57）未续租只是历史 192.168.1.1/223.5.5.5，**option6 已闭环**；docs/52；② **S-hang 相关性**：270 样本 base>=200ms=0，extras>=200ms msft 49/google 32/youtube 39；19 个可对拍自然 S-hang 中 9 个前 45s 有 extras 尖峰、0 个 base 尖峰；直连主上游 msft 冷查 568ms vs 223 53–87ms、5353 缓存 20ms；自然 S-hang 26 次；docs/56；③ **Go 阶段 2e**：`ah-netd vpnstate` 纯状态机+`VPN_STATE_GO=0` 回落旧 shell；真机 unknown→up、vpn on/probe ok/audit sync；Go **75**（Win 72+3 skip；Linux 75/0）；test_vpnstate 200、stability 88、vpnprobe 118；一次探测 2 个 Go 子进程（待合并）；docs/55；④ **witness 加固**：双 witness 缺失且 marker 在 → `witness_missing`+alert 不静默 TOFU；`manifest.sh bootstrap/guard/watch`（1800s 周期，service.sh 拉起）；真机 witness_mismatch→bootstrap 恢复、markers 2、guard 0、watch pid 12241、smoke 166/0；test 170/190/86；docs/53；⑤ **缓存指标入 UI**：`api.sh stability` 8 键、WebUI DNS 缓存小节（en/ja、0=未限制）、status 缓存行、webroot 新资产 `index-D-qkiWUT.js`；真机 API/status 实测；test_cache_ui 152、observability 269；docs/54；全量 **37 文件/3631**（WSL 3599）、Go 75 |
| 1.93 | **Go 阶段 2d pathprobe/vipprobe + diy 防火墙协议化 + DHCP option6 toggle 尝试**：① 新 `ah-netd pathprobe`（`ip rule/neigh/route` 判定 relay/direct/weak；真机 `path_ok=1 client_path=relay client_src=10.119.89.207 path_why=wlan2: … → sb0 (20450)`）与 `ah-netd vipprobe`（iptables ahctl-vip + ping；真机 `vip_ok=1 vip_target=10.119.89.207 vip_why=ok`）；`stabilityd.probe_path/probe_vip` Go 优先、`PATH_PROBE_GO=0`/`VIP_PROBE_GO=0`/坏输出回落旧 shell；状态机/事件仍 shell；Go 68 tests（Windows 65+3 skip，Linux 68/0），`test_pathvip_probe` 278/0、`test_netd` 148/154；② **diy.sh 防火墙协议化第一步**：`diy.json`→netctl 生成 `AH_DIY_FWD`/`AH_DIY_NAT`（顺序 `AH_PAUSE→AH_CLIENTS→AH_DIY_FWD→AHCTL_FWD`；旧的 FORWARD 第 1 条行为有意改为在客户端管控后）；`AH_DIY_LEGACY=1` 降级；`local_network`/`TERMUX_SSHD`/plumbing 仍留 diy；无 `diy.json` 完全旧行为；真机仅验无意图兼容（**diy on/off 真机未练**）；`test_diy` 140/0、ownership 69/0、features 54/0；③ **DHCP option6 仍未被证实**：三次尝试（快速 stop/re-enable；暂停 daemon 14s→AP 真关 ~22s；native 下 `ipconfig /renew WLAN`）后 PC **Lease Obtained 始终 17:29:57**（仅 Expires 变）→ PC 未重新 DHCP，DNS 仍 192.168.1.1/223.5.5.5；期间 VPN health 抖动/force_fb/重启增多（已恢复 NETMON_DNS=1、tether stopped、hijack on、probe ok、audit sync）；**下一步需管理员 release/renew 或全新客户端**；docs/52；全量 34 文件/2957（WSL 34/2926） |
| 1.92 | **四线并进：native tether 重建 / S-hang 上下文+多域名 RTT / Go vpnprobe 2c / clients 协议化+缓存指标**：① native ERR18 根因=tethering 已 `TetheredState` 而 dns_tether 不在（`StartTether start` 只回 18）；`dhcpdns ensure` 改**detached `_native-worker` stop→start + 180s rebuild 退避**，不再每轮 20s 阻塞；真机 `NETMON_DNS=0` → tether pid 9428 重建成功（AP blip ~3–10s）、alias/VIP/tun/PC 解析恢复；**DHCP option6 仍未切**（NATIVE_MARK 抑制 ensure；ipconfig renew 未变；待热点 toggle）；② `dns_watch_context`（wchan/io/load/memavail/dnslog/net.json；dns-freeze 验证 wchan=do_signal_stop）+ `dns-rtt` 多域名（msftconnecttest/google/youtube）；自然 S-hang 时 one.one.one.one RTT 正常 → 非慢主；**19:02:21/19:05:56 自然 pair 带 context：state=S wchan=wait_woken；之前 msft=718ms/youtube=241ms 尖峰（one=9–20ms），force_fb 后三域名 49–59ms**；17:10/18:15/18:26/19:05 自然 pair 触发 force_fb 并 TTL 回主；③ **Go 阶段 2c** `ah-netd vpnprobe`（Android DNS/CA；stabilityd Go 优先/curl 回落；真机 ok=1 code=204 ~1s；Go 45 tests，Linux 45/0；二进制 3.4→6.4MB，test_netd 上限 5→8MB；dnsprobe 加 arm64 arch guard 防 CI x86 误判）；④ **clients 全量协议化**（`clients.json`→netctl 生成 AH_CLIENTS/AH_PAUSE/AH_PORTAL；设备 apply want=0 audit sync；**diy 仅审计未改**）；dns-report 缓存/TTL 8 新键（设备验证）；witness/CI/VPN 审计；**WSL Ubuntu 全量 32 文件通过 + Linux Go 45/0**（GitHub Actions 未推）；docs/45–49 |
| 1.91 | **NETMON_DNS=0 实测 + gating 修复（stabilityd / Go 看门狗）+ 首次自然 force_fb**：此前设 0 会被 `stabilityd` 的 `dns_ctl_async on`（不看 NETMON_DNS）与 Go 看门狗拉回 5353；1.91 主循环 `DNS_ON` gate（探针/early-T/on 全跳过）、shell 看门狗每拍读实时 config、Go `dnsWatchConfigActive` 每 tick 重读（关闭只续心跳、恢复自动生效）；实测 0：5353 停、netctl DNAT 隧道 DNS 198.19.255.254:53，**PC 通过 192.168.1.1/默认/223.5.5.5 均解析、gstatic 204**；还原 1 后 ~4s 回 5353；**native `dns_tether` 重启后 `StartTether` ERR 18 / ndc 400 仍失败**（native/DHCP option6 未通；daemon 每轮被 20s 超时阻塞）；期间 **16:36:50、17:10:25、17:11:08 自然 S-hang**（RTT 正常）→ 17:10+17:11 对（43s）首次自然触发 1.89 阈值 2 → force_fb 223.5.5.5 120s → TTL 后回主；Go 27/0，全量 28 文件/2092；docs/44 |
| 1.90 | **15:08 自然 S-hang 取证 + VIP 周期 `ip addr replace` 修复 + 重启自启验证**：RTT 采样显示该次 S-hang 时主 15–21ms/备 49–66ms（正常）→ 否定 slow-primary；`ip monitor` 发现 `vipmap.add_addr` 每轮对已存在的 `192.168.1.2/32` 无条件 `ip addr replace` → `ah-netd` 每 ~30s reconcile（600–900ms + 锁竞争）；1.90：地址已在即跳过 replace（缺失仍补挂；用变量+case，不用 grep -q 管道）；真机 75s 内 netd addr trigger 5 次/60s → **0**，VIP 地址/规则/状态/audit 正常；**15:57 真实 reboot 验证** soak/dns-rtt 自启、VIP 跟随新 PC IP、VPN/DNS/audit 恢复；`test_vipmap_idem` 19/0；docs/43 |
| 1.89 | **strict-order 慢主上游实验室 + S-hang 突发阈值下调**：lab（`tests/lab/dnslab`，不打包）证实 `--strict-order` + 慢主 2s → 5s 查询 2002ms 答慢主、**1s 探针 rc=1**；`--fast-dns-retry=500/1000` 仍只重试慢主（无效）；`--all-servers`/默认 1–2ms 答快备（投毒面，不采用）；24 并发 Recv-Q 仍 0B → strict-order 不解释真实 Recv-Q 1–17KB（另有事件循环阻塞）；Go 看门狗突发升级阈值 **3→2 次/5min**（真实首对 23:10:25/23:13:40 即 force_fb，早 ~3.5 分钟）；Go 26/0，test_netd 142/0；docs/42 |
| 1.88 | **上游 RTT 采样 + soak CPU 逐区间修正 + 1.87 后自然观察**：新 `tools/dns-rtt.sh`（30s 用 `ah-netd dnsprobe --rtt` 测主 `dns.up`/备 `VPN_SHARE_DNS_FALLBACK` RTT，写 `ah_net/dns-rtt.tsv`；start/stop/report；service.sh 自启；已启动 pid 9040；约 20ms/50ms）；`soak report` CPU 改为**同一进程相邻区间累加**（修正首尾法跨重启低估/负值：24h 重算 dns **0.03%**、stabilityd **1.08%**；38h 0.03%/1.36%）；1.87 后约 14h **无自然 S-hang**（12-19 的 8 次全是低阈值压测），升级路径自然效果仍待观察；`dnsmasq 2.93` 无 `--log-time`；docs/41 |
| 1.87 | **S-hang 突发调查 + 突发升级缓解 + 时间线更正**：用事件/soak/dns.log/延迟基线取证 23:10–23:33 的 12 次 S-hang（约 22 分钟；非 CPU/内存/fd/查询洪水；假设=主 VPN DNS 慢 + strict-order 阻塞 → Recv-Q 堆积）；**更正 docs/39 的 23:45–23:52 错写**；Go 看门狗新增：5 分钟内 3 次 S-hang → 写 `dns.force_fb`（120s，切 223.5.5.5 直连）再重启（复用既有 failover；Go 26/0；真机待触发验证）；docs/40 |
| 1.86 | **DNS 探测执行入 Go（阶段 2b）+ manifest/soak 卫生 + 24h 观测**：`ah-netd dnsprobe`（手写 DNS A 查询、UDP/TCP、A 记录解析/压缩指针/CNAME 跳过；stabilityd `dns_probe_once` 优先 Go、失败/非 Linux 回落 dig；`DNS_PROBE_GO=0` 强制 dig；0.3s 复检/2-strike/force_fb/T 仍 shell）；`manifest` 排除 `config.conf.bak.*`（WebUI 保存备份不再污染 extra/不被打包）；soak report 跨午夜不再负 delta（reset 标记）；**24h 观测**：1030 样本/24h、dns CPU **0.03%**、stabilityd **1.08%**（1.88 修正）、tunshare restarts 0；但 S-hang 18 次/24h（23:10–23:33 约 22 分钟 12 次 → alert=1），看门狗自愈、根因待查；docs/39 |
| 1.85 | **保存后端校验 + 决策表入 Go（阶段 2a）+ native DHCP 深测 + soak 自启**：`do_save` 在备份/写入前调 `config-validate --file NEW --quiet`（error 拒绝、warning 放行；设备越界 `POLL_INTERVAL` 被拒且原 config 不变）；`ah-netd decide` 纯决策表（与 `decide.sh` 逐条一致；stabilityd `decide_run` 优先 Go、失败回落 shell；`DECIDE_GO=0` 可强制 shell）；`native` 深测：二次 tether 重建后 DHCP option6 仍模块 DNS（系统缓存，需热点 toggle），日志已注明；`service.sh` 开机自动续跑 soak；docs/38 |
| 1.84 | **Go 看门狗阶段 1 + WebUI 收尾 + 迁移落地 + VPN 保活**：5353 DNS 看门狗（T/t、Recv-Q S-hang、tether guard）迁入 `ah-netd`（`src/ahnetd/dnswatch.go`，直接读 `/proc/net/udp`/stat，无 fork），写 `ah_net/dns.watch_go` 心跳；stabilityd shell 看门狗保留兜底（心跳 ≤3s 退避，过期接管）；日志归档浏览器（`api.sh logarchives/logarchive` + WebUI chips）；48 个 int/num 键范围校验（RANGES↔TSV 由 check-schema 校验）；S.cfg 陈旧修复；设备 config 66→113（47 键）；VPN 保活/重拉启用 + 通知“VPN 未连接”；docs/37 |
| 1.83 | **可观测性 / 配置迁移 / native DNS / 24h 采样**：`dns_proxy_start`/`dns_restart_storm` 事件 + `tools/dns-report.sh`（21 KV：引擎/重启今日与1h/最近原因/force_fb/tether/告警）+ `api.sh dnshealth` + `status.sh` DNS/监督段 + WebUI 稳定性卡 DNS 块与告警；`config-validate --missing` + `tools/config-migrate.sh`；`dhcpdns.sh native`（抑制文件 + detached tether stop→start 重建，`NETMON_DNS=0` 自动拉回 tether）；`tools/soak.sh` 24h 采样（设备已启动）；清旧备份 122MB；docs/02、README 版本表、新 docs/36 |
| 1.82 | **tunshare 采用 + T 冻结去重**：supervisor `adopt_tunshare` 采用既有 tunshare（结束 60s rc=0 重启循环；采用后 stop/restart/退出都按该 pid 工作）；stabilityd 用 `dns.restart_req` + `set -C` 3s 占位，使主循环 early-T 与看门狗只发一次 `netmon dns restart`。`dns-freeze` delta=1，看门狗 T 触发 1.0s |
| 1.81 | **内置 dnsmasq 2.93（静态 arm64）+ 真正多上游 failover**：`bin/dnsmasq` 用 Zig 0.17.1 从上游源码可复现构建（GPL-2.0，`tools/build-dnsmasq.sh`）；5353 用 `--strict-order` 主上游 + 直连 223.5.5.5 fallback（`--user=` 适配 Android 无 root passwd；系统 2.51 回退仍单上游）；修 tether guard / `dhcpdns tether_pids` 的 `/proc` 全扫性能 bug（`dns-freeze` 回 1.0s、ensure 0.19s） |
| 1.80 | **DNS 稳定性收口 + CI**：非 T 探针 0.3s 复检 + 连续 2 次失败才重启（T 仍立即）；看门狗 Recv-Q 持续 ≥512B×4 的 S 挂死快检；退役 cpuwatch 的 tether stop/start 旧路径 + 2s tether guard；CI 增加 Go（vet/test/arm64 build）与 WebUI（npm ci/schema/i18n/build/smoke）job |
| 1.79 | **冻结恢复 ≤5s / 停系统 dns_tether / i18n / netd 时区**：独立 5353 冻结看门狗（0.5s 级，0.8–2.3s 恢复）；`dhcpdns ensure` 先写 DHCP DNS 再停系统 dns_tether；WebUI 文案 239/239 i18n；`ah-netd` 日志用本地时区 |
| 1.78 | **单一客户端解析器 + Go 事件守护**：单 5353 dnsmasq（删顶层 DNS 兜底）、健康驱动 force_fb 上游 failover、修 stabilityd `NETMON` 变量碰撞；Go `ah-netd` netlink 事件→wake+reconcile；主日志 24h 归档 + JSONL 事件；WebUI 113 键 schema 校验 |
| 1.77 | **netctl 单一 writer 收编 + 可验证发布**：VIP/portfwd 进 netctl、config schema 113 键 + `config-validate`、外部 witness + service.d 守卫、5354 CPU 看门狗、打包 getbeacon/setsoftap |
| 1.76 | **控制面重构**：netctl 成为 iptables/ip rule 唯一 writer；`ah_state` JSON 状态；supervisor 监督层；cpuwatch 看门狗；`drill` 故障注入；manifest/完整性 |
| 1.75 | **Connections view with one-tap rules**: the new "Connections" tab lists recent connections newest-first (domain, port, protocol, egress, bytes) from the sing-box Clash API — client traffic crosses the relay, so sniffed domains are available and short flows are not missed. Tap a row to create a routing rule (block / direct / force-VPN) matched by domain, suffix, port and protocol; rules are stored in `rules.tsv` and compiled ahead of the built-in CN split, so a block wins over it and vpn can pull a domain back into the tunnel. **Showcase mode**: an Advanced-only toggle that pauses every module function and replaces all WebUI data with demo values (domains, devices, logs and coordinates never come from the phone); it never writes `config.conf` and turns itself off when the module restarts — an optional `demo.conf` can customise the fake data. **Pipe hygiene**: all ~75 `cmd | grep -q` pipelines were rewritten as `case` matches; a 4 KB dnsmasq cmdline used to deadlock stabilityd's probe loop, freeze the health file and leave clients pinned to direct (the reason the PC could not open YouTube while the phone could). A stale fail-open marker is now ignored, and smoke fails if such a pipeline is reintroduced. **Wide layout**: at ≥600 px the bottom bar becomes a navigation rail, content widens past 900 px, and the config page goes two-column on real tablets |
| 1.74 | **No more self-inflicted VPN flaps**: when the path self-check failed (e.g. the upstream VPN was reconnecting), `vpnshare` re-applied its rules every 37 s — 36 rounds in 8 minutes — tearing `20500`/`20400` down and back up each time. It now keeps the rules and logs a single line, because once the sing-box relay has taken over, re-installing `20500` cannot restore a tunnel that is not there. **Booting no longer floods the log**: an empty-but-set `PATH` hides `date` and `setsid`, so the supervisors could not spawn their children and retried every second (289 lines at once); the boot-chain scripts now set `PATH` explicitly, respawns are limited to one line a minute, and a missing `setsid` falls back to a plain background start |
| 1.73 | **The fixed entry stops flapping**: one failed `ip neigh` lookup used to tear the whole VIP down and rebuild it (36 times in 2.4 h, felt as `192.168.1.2` dropping out); new `VIP_LOST_CONFIRM=3` requires three consecutive misses, and repeated re-applies collapse into one log line. **Every log line is English now**: the last 70 Chinese `log` calls across 9 scripts were converted, with 76 new `LOG_RULES` entries (zh/ja) so the Chinese UI still reads naturally; `trLog` strips the `[component]` prefix before matching, and rotation is now size-based (`LOG_MAX_KB` / `LOG_KEEP_LINES`) instead of line-count, because a clock-skewed boot once left months-old lines in the file |
| 1.72 | **Location cache fix**: GetLoc returns cached fixes up to 12 h immediately instead of blocking; `api loc` writes `lastfix` and a success log, so geofence/location UI no longer sticks on a stale failure |
| 1.71 | **Client details collapsed by default**: reopening the clients panel clears the selection; clicking a client expands details, clicking the same client again collapses them |
| 1.70 | **M3 client detail**: both the online list and detail panel use `md-outlined-card` + `md-list`/`md-list-item`; detail fields no longer use custom key-value rows |
| 1.69 | **Client list M3 + alias recovery**: remove duplicated client detail, use `md-list`/`md-list-item`; migrate `192.168.1.1` from `rndis0` to `wlan2` when AP appears; keep USB-only fallback |
| 1.68 | **Online device details**: click a client on the Devices page to see basic/detailed/statistics (IP, signal, rates, bytes, packets, retries, connected time) and set or remove a per-MAC VIP fixed entry from the same panel |
| 1.67 | **VIP guard**: skip a mapping when the VIP equals the target’s current IP (e.g. PC still static at 192.168.1.2), preventing the phone and PC from owning the same address |
| 1.66 | **VIP fixed entry (default off)**: `VIP_FORWARD=0`; phone owns a VIP (default `192.168.1.2`) and DNATs it to the PC’s current DHCP address, including phone-origin traffic; `VIP_MAP` adds MAC→VIP entries for fixed client access. No rules when off; `.1`, DNS, 20450 untouched |
| 1.65 | **Single-writer stability**: netmon is the only 5353 owner (stabilityd only asks it to restart); tunshare is the only 20450/2001 writer (stabilityd writes only the fail-open marker and tunshare pauses/clears). Adds DHCP secondary DNS `223.5.5.5`. Requires one reboot to load the new daemons |
| 1.64 | **DNS listener health**: `dns_alive`/`dns5353_alive` now verify UDP 5353 is actually bound, not just that the dnsmasq PID exists; a hung/non-listening process is restarted. Complements 1.63 duplicate cleanup |
| 1.63 | **DNS duplicate fix**: only one 5353 dnsmasq is allowed; the split (netmon) instance wins over a stale direct instance that may still point at a dead Astrill resolver. Fixes random client DNS timeouts after VPN disconnect |
| 1.62 | **DHCP DNS distribution**: `DHCP_DNS=1` advertises `DHCP_DNS_ADDR` (default `192.168.1.1`) via Android tether DNS / DHCP option 6; 53 DNAT remains as fallback; USB-only uses the same forwarder; WebUI toggle and status row |
| 1.61 | **PC/DeepSeek split fixes**: dnsmasq split DNS for CN suffixes (`deepseek.com` etc. via 223.5.5.5), MSS clamp on the sb0 relay path (MTU 1340), 5 s probe timeout + 2 failures + 10 s fail-open grace so slow Astrill isn't treated as dead, duplicate 5353 resolver cleanup |
| 1.60 | **Follow-up audit fixes**: USB-only DNS/LAN path (alias on USB, DNS proxy rebind), atomic daemon/tunshare locks, service-level daemon supervisor, adaptive 2 s healthy watchdog, sing-box Clash API check, MAC/IP/port validation + newline-safe appends, captive portal nc backoff, WebUI live-log timer/busy overlay, docs/config-example sync |
| 1.59 | **Audit hardening**: fixed the dead geofence `live` branch and missing fresh-install `config.conf`; no-VPN (`absent`) no longer flaps `20450`; auto-detect `tun/wg/ppp/tap`; only manage our own sing-box; rebind DNS when the AP address changes; ordered restart/uninstall; WebUI confirm dialog and shell-safe config quoting |
| 1.58 | **Battery hotfix**: the 5354 cellular DNS instance could spin at 100% CPU because dnsmasq 2.51 treats stdin EOF as readable. It now starts with a write-open FIFO (same as netmon 5353) and has a 3-second CPU watchdog; spinning instances are restarted and recorded as `dns_cell_spin` |
| 1.57 | **P2**: optional `PROXY_RESTART_ON_STALE` restarts the proxy app when the VPN data path is stale (default off, requires `PROXY_PKG`); a stability event ring records health/fail-open/DNS/proxy events and the WebUI adds a **Stability** card with recent events |
| 1.56 | **P1 hardening**: a 1-second guard supervises the stability supervisor itself; `ip monitor link` removes the vanished interface's `20450` immediately; `tools/stability-test.sh --yes` gates fault injection for sing-box, tunshare, dnsmasq, stabilityd and stabilityd-super (currently 9/9) |
| 1.55 | **Fast stability watchdog**: independent 1-second `stabilityd` monitors tunshare, sing-box, sb0, dnsmasq and the VPN data path. A failed probe triggers fail-open (rules withdrawn, clients direct) in about 1–4 s; a second cellular DNS instance on port 5354 is switched in atomically with top-level DNAT, so a dead DNS proxy no longer blackholes clients. Includes fault-injection results for sing-box, tunshare and dnsmasq kills |
| 1.54 | **VPN data-plane probe & fail-open**: a real HTTP probe through `tun0` detects a stale VPN (interface up, packets dropped). Two failures withdraw `20450`, send clients direct, and switch hotspot DNS to a cellular fallback (`VPN_SHARE_DNS_FALLBACK`, with a `12550` policy rule); recovery is automatic. `VPN_SHARE_DNS=auto` follows the tunnel DNS instead of a hard-coded resolver |
| 1.53 | **Proxy app keep-alive (default off)**: manually enter one installed package; adds a Doze whitelist entry, `RUN_ANY_IN_BACKGROUND`/`WAKE_LOCK`, and lowers its process oom priority. A separate opt-in toggle can relaunch the app after it dies. No vendor cleanup service is disabled; the module only provides setup guidance and restores the settings it changed |
| 1.52 | **Built-in China domain database**: `conf/cn-domains.txt` ships ~185 common domestic suffixes plus `cn` TLD, merged/deduped with `SPLIT_DIRECT` and rendered into sing-box `domain_suffix`; `SPLIT_CN_LIST=1` enables it, `SPLIT_CN_LIST_FILE` allows a custom list; config/file changes reload in ~2 s |
| 1.51 | **Availability (P0+P1)**: the module disables Android's 10-minute SoftAP idle timeout and reopens a module-owned hotspot when it disappears; the USB relay no longer depends on the hotspot/alias, so losing `wlan2` keeps `rndis0` working; relay rules are withdrawn within ~2 s when sing-box exits and tunshare is re-supervised by the daemon; vpnshare's 20500 becomes a cellular direct fallback while tunshare owns routing; new **Availability** card in the WebUI |
| 1.50 | **Companion APK gets the INTERNET permission** so it can run sing-box unprivileged (older APKs still fall back to root); status-page fixes: the neighbour table is localised, "Hide clients" actually hides, and the AP-config button toggles |
| 1.49 | **Fixes after the 1.48 incident**: a non-root `SB_UID` that cannot open sockets (the companion APK has no INTERNET permission) now falls back to root automatically and clears the relay rules instead of leaving clients pointed at a dead `sb0`; netmon restarts a DNS proxy that starts spinning later; WebUI warns that the companion uid cannot run sing-box |
| 1.48 | **Direct-domain split (minimal)**: `SPLIT_DIRECT` lists domain suffixes (e.g. `deepseek.com`) whose client connections egress directly through the cellular interface (`bind_interface`) instead of the VPN; the sing-box config is re-rendered and reloaded when the list or the cellular interface changes. WebUI: Config → Hotspot relay → Direct-domain suffixes |
| 1.47 | **Traffic stats rebuilt**: byte accounting now comes from conntrack for every shared interface (Wi-Fi hotspot + USB tethering), with clients resolved through ARP/DHCP instead of `iw station dump` (which only saw Wi-Fi); domains come from sing-box's SNI sniffing through the local Clash API, with the dnsmasq table as fallback. New `NETMON_SNIFF`. Old per-day files are ignored after upgrade (today's totals restart from zero) |
| 1.46 | **WebUI refactor**: 5 tabs collapsed to 4 (Status / Config / Devices / About), config page split into Basic / Advanced, M3 segmented buttons, port forwarding moved to Config → Advanced; no change to the decision logic |
| 1.44 | **`SB_UID` run identity + exit self-check**: sing-box can run as root, as the companion app's uid, or a manual uid (`sbwrap` keeps `CAP_NET_ADMIN` across the uid switch); `SB_PATH_CHECK` checks every 10 s that the run uid's default route is still the upstream VPN and pauses sharing if not |
| 1.43 | **Hotspot relay (sing-box)**: Astrill 4.5.0 discards forwarded packets because they have no owning uid; client traffic now enters `sb0` (sing-box, gvisor, MTU 1340) and is re-originated as uid 0 before entering `tun0`. Adds the bundled binary fetch script, GPL/third-party notices and `build-release.sh` |
| 1.42 | **Fix "the PC / alias-subnet client has no DNS"**: Android's `dns_tether` only listens on `127.0.0.1` and the AP primary address and **does not listen on the module alias `192.168.1.1`**, so alias-subnet clients (e.g. a PC at `192.168.1.2`) can only resolve through this module's proxy. Hence: ① the DNS proxy + DNAT are kept whether or not VPN sharing is on (the earlier "withdraw when no VPN" logic is reverted); ② turning the Devices traffic switch off now **only stops collection, never kills the proxy**; ③ manual `netmon dns off` is refused while the AP is up (`NETMON_FORCE_STOP=1` to force) |
| 1.41 | **Self-heal for a spinning DNS proxy**: after starting, `dns_start` samples CPU for 1s and, if it is still spinning (the old dnsmasq-treats-stdin-as-readable trap), rebuilds the FIFO and starts it once more, so an occasional 100% CPU does not persist. Spawning is factored into `dns_spawn()` |
| 1.40 | **Stats drill-down (off by default)**: new `NETMON_DETAIL`. When on, **every row in the per-domain list — including Other — can be tapped** to list the IPs that domain resolved to, or the unmapped public IPs hiding inside Other, with their up/down bytes. Off by default; the switch is in WebUI Config → Traffic stats. Backend adds `netmon detail dom\|other` and `api.sh netdet` |
| 1.39 | **Fix for runaway Other bucket in traffic stats**: `tick_flows` picked its subnet via `ap_addr()`, which prefers the alias `192.168.1.1`, so client traffic (172.24.x) was dropped while the phone's own traffic was credited to `192.168.1.1` — Other reached 38 GB. It now takes the client subnet from the non-alias AP address and skips local/private peers (alias, AP address, client-to-client); `ct.state` loss no longer re-adds a flow's full counters (first sighting only records a baseline), so long connections cannot inflate the numbers; `report` also skips private peers |
| 1.38 | **Traffic switch is now fully live**: the daemon no longer caches `NETMON`; it calls `netmon.sh` every round and the script itself reads `config.conf` to decide. So the Devices master switch and the Config Traffic card both take effect **immediately in either direction, with no daemon restart** (before, if the daemon had started with `NETMON=0`, re-enabling needed a manual `ah restart`). Enabling now runs one `netmon tick` right away so the DNS proxy comes back at once |
| 1.37 | **Traffic master switch on the Devices tab**: the Today-traffic card now has a `NETMON` master switch in its corner, so traffic collection can be toggled right there (turning it off stops the DNS proxy at once and freezes the numbers) without opening Config; the change is written back to `config.conf` with a backup. The Config tab Traffic card stays |
| 1.36 | **More Config coverage + CLI + fix**: the WebUI Config tab gained three cards — **Airplane guard** (7 keys), **Traffic stats** (the four `NETMON` keys) and **Hotspot MAC** (`PHONE_AP_MAC_STABLE` / `PHONE_AP_MAC`) — and the VPN card now exposes `VPN_SHARE_DOH_IPS`. CLI gains `ah vpn usb on|off` (rewrites `config.conf` and re-applies immediately). **Fix**: `netmon dns off` used to delete every `DNAT` rule on the port by pattern, wiping vpnshare's `-m comment`-tagged DNS hijack rules too (client DNS black-hole); it now removes only its own untagged rules |
| 1.35 | **New toggles in the WebUI**: options added after 1.26 that were never surfaced in the UI are now in Config → Hotspot over VPN — `VPN_SHARE_USB` (route USB-tethered traffic through the VPN too), `VPN_SHARE_LAN_SELF` (whether the phone can reach devices inside the hotspot) and `VPN_SHARE_BLOCK_DOH` (reject client DoH). Flip a switch instead of editing config.conf by hand. zh/ja/en + Latin, smoke-clean (no CJK residue) |
| 1.34 | **DNS proxy teardown + DIY soft-AP fallback**: when the hotspot goes down the DNS proxy (its two `DNAT` rules and the `dnsmasq` behind them) is now torn down by *destination port* instead of by interface name — the old path asked for `ap_iface` first, and once `wlan2` was gone it could never match, so the rules and the process survived until the next reboot. The proxy is also dropped the moment `disable_hotspot` runs (`netmon dns off`), and when `NETMON` is turned off. The upstream DNS read from the VPN state file is strictly validated now: empty/`auto` → `127.0.0.1`, but anything that is not a valid IPv4 (a route-table number like `1068`, `1.2.3.4:53`, IPv6) means *no proxying* plus one de-duplicated log line, instead of pointing clients at a server that does not exist; and `dnsmasq` is checked alive after start before any rule is installed (a rule with a dead proxy black-holes every client's DNS). Also new: `tools/diy.sh` — a manual soft-AP stack (`iw` + `hostapd` + system `dnsmasq` + `iptables`) that needs no `system_server`, for when TetheringManager and `cmd wifi` are both dead; the interface is `ap0` so the daemon, allow-list, portal and alias logic apply unchanged. Manual-only, never auto-started. See [14](docs/14-portability.md), [15 §6](docs/15-advanced.md) |
| 1.33 | **Stable gateway MAC**: Android's SoftAP defaults to `MacRandomizationSetting = 2` (NON_PERSISTENT), so every hotspot start rebuilds the netdev with a fresh random MAC (on this device even the ifindex changes). Since the alias `192.168.1.1` is bound to that MAC, a client sees "the gateway IP changed its MAC" and 火绒 / 360 raise an ARP-spoofing alarm ("gateway spoofing"). New `tools/apmac.sh` (status / on / off / apply) switches the value in `/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml` to `1` (PERSISTENT), and `post-fs-data.sh` applies it early — Wi-Fi reads that file once at service start. The write goes through "temp file + `cat`" rather than `sed -i` so the owner and the `apex_system_server_data_file` label survive. Runtime fallback `ap_pin_mac()` still tries `ip link set address` for drivers that allow it (this one answers 524). Also: the alias is skipped—with one log line—when another interface already uses the same /24, which would otherwise be real ARP spoofing on a shared LAN. New `PHONE_AP_MAC_STABLE` / `PHONE_AP_MAC`, see [11.16](docs/07-troubleshooting.md) |
| 1.31 | **About card and docs**: the Config tab got an "About" card with the project name `kioku-hotspot`, version, author and repository URL (copy button), and the WebUI `<title>` carries the project name too. The module zip now ships `README.md` (three languages) and `docs/`, so the installed module directory is self-documenting instead of scripts-only |
| 1.30 | **Theme fixes**: ① `auto` never followed the system — the manager's injected Monet palette is a light set, which overrode the `prefers-color-scheme: dark` fallback. Now auto forces `data-theme=dark` when the system is dark, keeps Monet dynamic colour when it is light, and listens for system changes. ② The top-bar button was a **power icon**, so nobody could tell it was the theme switch — it now shows sun/moon/auto per mode. ③ The Control tab gained an "Appearance" card with Auto / Light / Dark chips |
| 1.29 | **For fun: a Latin UI** — the language button gained a `la` stop (tabs read Status / Moderatio / Configuratio / Machinae / Acta). It is an overlay only (`src/lib/latin.js`, 114 terms and 12 rules); anything not covered falls back to English as a whole sentence, so it is "Latin beta" but never mixes in Chinese. The smoke test now asserts that switching to Latin leaves no Chinese anywhere, and the Status page is fully Latin — log lines, relative times and badges included |
| 1.28 | **Three everyday features**: ① **idle auto-off** — turns the hotspot off after `IDLE_OFF_MIN` minutes with no clients; cleared by unplugging the charger (the next plug-in tries again), and force mode lifts it too. ② **share QR** — a new card on the Devices tab; guests scan to join, the passphrase is read from the SoftAp config store (`dumpsys` redacts it), and non-ASCII SSIDs are UTF-8 encoded. ③ **pause internet** — unlike "kick", it only cuts WAN and keeps the LAN (separate `AH_PAUSE` chain, works with the allow-list off), one button per client. Also fixed: `ap_ip()` picked the carrier's DHCP address (wrong subnet), and `netmon` mistook the VPN state file's routing-table id for a DNS server. See [15 §7](docs/15-advanced.md) |
| 1.27 | **WebUI visual cleanup** (per [the plan](docs/UI-BEAUTIFY-PLAN.md)): cards drop the 1px outline and rely on surface levels; card padding 16→12 with the title/content gap tightened another 4px so groups read apart; the type scale is collapsed into 8 steps (card titles at 16 and values at 15 were 1px apart — no hierarchy); all numbers use `tabular-nums` so IPs, percentages and byte counts stop jittering; separators drop to 55% opacity so they no longer compete with text; the hero cells get icons; condition rows use a 44px status dot plus two lines; the three hand-written `cubic-bezier` values become `--ease-standard`. Presentational inline styles (`font-size` / `padding` / `border-radius`) are gone from the templates, only layout ones remain. The text fields then moved from M3 filled to **outlined** (1px border + 4dp corners) in all 6 places |
| 1.26 | **Traffic stats (folded into the Devices tab)**: L0 gives per-client up/down bytes (cumulative counters from `iw dev <if> station dump`, diffed per day — exact); L1 gives an approximate per-domain ranking (turn on `nf_conntrack_acct` for per-flow bytes, run a logging-only dnsmasq to capture client DNS, then map "domain → IP" onto the per-IP byte counts). Domain figures are approximate by nature: connection reuse, QUIC/ECH and shared CDN IPs. `NETMON` / `NETMON_DNS` switch each layer off, data lives in `/data/local/tmp/ah_net/` per day and is kept for `NETMON_KEEP_DAYS` days. See [15 §6](docs/15-advanced.md) |
| 1.25 | **Config semantics: `0` or blank disables a rule** — the battery floor, all four temperature limits and the geofence radius can each be switched off independently: no battery floor means "plugged in is enough"; disabling a temperature source removes it from the check (no more false shutdowns when the sensor can't be read); disabling the geofence **skips location entirely**, so the hotspot comes up indoors or in airplane mode with no GPS fix. All checks go through `limit_on()` — only a positive number enables a rule. The config page hints, the status page (shows "No limit"), the startup banner (`geofence off`) and the log translations follow. An empty hotspot password now means "no password" (set the security type to `open`). See [02 §3.1](docs/02-config.md). Also fixed: the config page hints and unit suffixes such as "（秒）" were missing from the dictionary, so the English UI mixed Chinese in; the hints are registered as whole strings and units now go through an exact-match table. The smoke test's "no Chinese" assertion also covers `label` / `supporting-text` attributes now — it only looked at text nodes before, which is why this slipped through |
| 1.24 | **WebUI fixes**: the log page rendered `[object Object]` on every line — the map result (Lit template objects) was `join('\n')`-ed into a string; lines are rendered individually now and translated per language. **Switching language left stale English behind** — static text/attributes rewritten after render are never touched again by Lit, so going back to Chinese kept English; a language switch now rebuilds the whole tree. **The geofence distance on the status page was computed from (0,0)** — boot loaded only the state, not the config, so the distance came out as tens of thousands of km (`12671866 / 200 m`); the config is loaded at boot now. `LOG_RULES` also failed to match log lines carrying a `[timestamp]` prefix, which is handled now. Leftover strings ("最近 160 行", the force-mode note, …) were added to the dictionary. Also: on a real device the config page's Discard cleared the state but the text fields kept the typed text (the `.value` binding on `md-filled-text-field` does not take effect), so it now rebuilds the view and shows a "Changes discarded" snack; the save bar also stays above the soft keyboard. Another fix: **the collapsed save bar covered the bottom navigation** — it already sits right above the nav, so `translateY(110%)` parked it exactly on top of the nav, hiding it and swallowing its taps (you could not switch tabs); it is now `visibility:hidden` + `pointer-events:none` while collapsed |
| 1.23 | Maintenance release. **Fixed: the WebUI top bar was covered by the status bar and the front-camera cutout** — 1.22 started requesting `/internal/insets.css` (which flips the WebView to edge-to-edge) but only consumed `env(safe-area-inset-top)`, which is always `0` inside an Android WebView; the value now resolves as manager `--safe-area-inset-*` → `--window-inset-*` → `env()` → `0`, left/right insets are honoured too (a side-mounted cutout no longer covers text in landscape), and `smoke.mjs` asserts it. **Fixed: `ah` was unusable under `sh`** — AOSP's `mkshrc` defines `alias r='fc -e -'` and the helper in `tools/ah.sh` was named `r`, so mksh expanded it at parse time into `fc -e -`, printing `fc: history functions not available` and returning empty values (the `ah` wrapper uses bash, so it was unaffected). New `tools/package.sh` builds the flashable zip from a whitelist and aborts if `config.conf` / `clients.allow` / `*.jks` would end up inside. **WebUI localisation fixed**: the Lit rewrite left most strings hard-coded in templates, so the en/ja UI was mostly Chinese — the old "translate the DOM after render" pass is back (`localizeDom()`), sentences split by interpolation now go through `t()` as a whole, and all 5 pages are free of Chinese in English mode (`smoke.mjs` asserts it). **Fixed: the config page's Discard button did nothing** — `anyInvalid()` treated missing config keys as malformed, which permanently disabled all three buttons in the save bar, even the cancel; empty values now mean "use the default" and only edited fields are validated, and Discard is never disabled. **The app name now follows the system language**: new `values-zh` / `values-ja`, `values/` switched to the English fallback, and the shortcut labels use resources too; the APK has been rebuilt and reinstalled (a new signing key means uninstalling first, see 05 §9.3). Docs: the WebUI build chain (05 §10), packaging (§11) and why `keystore.jks` has no business in the module directory (§9.3) |
| 1.22 | **WebUI rewritten in Lit** (new): the single-file `webroot/index.html` is replaced by a Vite + Lit + `@material/web` app; sources live in `webui/`, `npm run build:mod` writes the hashed bundle back into `webroot/` (see [05 §10](docs/05-build.md)), and `webui/smoke.mjs` renders the real bundle headlessly for quick regression checks. **Fixes**: upgrading the module now keeps `config.conf`, `clients.allow` and `portfwd.conf` instead of silently resetting them; VPN sharing clamps the MSS of client SYN packets, bypassing a tunnel MTU black hole |
| 1.21 | **Airplane-mode guard** (new): airplane mode takes over immediately — the hotspot is closed even in force mode, and Wi-Fi / Bluetooth / mobile data are switched off; the previous state (hotspot owner, force mode, radios) is snapshotted first and restored when airplane mode goes off, surviving daemon restarts. **Fixes**: `portal.sh stop()` is idempotent — with the client policy off it used to write one `captive notice page stopped` line every 30 s (71 % of the log), burying real events; the WebUI's composed strings (current status, temperature limits, cached fix, per-client signal / idle) are localised again, so en/ja no longer show mixed Chinese; the last 13 Chinese log messages are gone, and `webroot/api.sh` no longer matches the pre-`e35f8ab` Chinese verdicts — the Status page's ✓/✗ had silently been empty (`?`) since 1.20 |
| 1.20 | Log messages unified in English (`✓`/`✗`/`⚠`/`·` markers kept); `ah status` now also picks up the skin temperature from failure lines; documentation available in English, Simplified Chinese and Japanese, with `README.md` as the English default |
| 1.15 | **Fix**: client control only blocked IPv4 — rejected devices could still reach the internet over the public IPv6 address handed out by the hotspot. `clients.sh` now mirrors the `AH_CLIENTS` chain into `ip6tables`; `clients.sh status` reports v4/v6 DROP counters and no longer claims "allowed" when `clients.allow` is missing; the WebUI port-forward form became a two-column grid (it crammed five elements into one row, wrapped to three lines on narrow screens, and the segmented button was 16 px shorter than the inputs) |
| 1.14 | New "Devices" tab in the WebUI, moving client control, port forwarding, stats and backup into the GUI (`api.sh dev` / `devact`); new **captive notice page**: with the allow-list on, unauthorised HTTP requests are DNAT'ed to `portal/index.html` (`tools/portal.sh`, toybox `nc`); the allow-list is **off by default** |
| 1.13 | Client control (allow-list / limit / kick), LAN port forwarding, per-day power stats, config backup and restore, wired into the daemon loop; added [docs/15](docs/15-advanced.md) |
| 1.12 | Cross-ROM compatibility layer: `su <uid>` capability probe (degrades with a warning on Magisk), `cmd wifi` capability cache, thermal-source fallback to `mType=3`, wider SoC thermal-zone allow-list (MTK / Exynos / generic clusters); the WebUI activity class tries KernelSU Next / KernelSU / APatch in order. Added [docs/14](docs/14-portability.md) |
| 1.11 | Fixed "the dark/light switch does nothing": `data-theme` now really overrides the palette (previously only `color-scheme` was changed); fixed the UI rendering before the config had loaded, which left the geofence radius and thresholds at their default values |
| 1.10 | Simplified Chinese / Japanese / English: app resources (including the launcher label), persistent notification strings, module card description (`override.description`) and WebUI (language switch in the top bar); added `tools/l10n.sh` |
| 1.9 | The notification is now **native** (`Notification.Builder` in the companion app): shows client count and up/down throughput; buttons are delivered through an in-app `BroadcastReceiver`, dropping the Termux:API and `allow-external-apps` dependency; notification permission is pre-granted by the install script; fixed "tap the icon, it flashes and exits" (`WebUIActivity` accepts only the `id`/`name` extras and does not parse `kernelsu://`) |
| 1.8 | Launcher icon opens the WebUI directly (`companion/AutoHotspot.apk`, installed automatically with the module; it no longer prompts to add a home-screen shortcut); persistent status notification (Termux:API) replaces the system hotspot notification; added `tools/ui.sh`, `tools/notify.sh`, `customize.sh`, `uninstall.sh` |
| 1.7 | Module WebUI (`webroot/`, Material 3): status overview with per-condition ✓/✗, force-mode switch, VPN control, client/AP details, graphical editing of `config.conf` (line replacement + `sh -n` validation + automatic backup), log viewer |
| 1.6 | Added `vpnshare.sh`: hotspot clients' traffic and DNS go through the Android VPN, IPv6 leak protection, LAN exceptions; `ah vpn` CLI control; documented in [docs/12](docs/12-vpn-share.md) |
| 1.4 | README split into `docs/`; added troubleshooting guide / command cheat-sheet / self-check table |
| 1.3 | Tethering switched to TetheringManager; fixed alias `192.168.1.1`; `local_network` route |
| 1.2 | Three thermal sources + die moving average; location TTL and last-known fallback |
| 1.1 | Condition changed to "charging and battery > 50 %" |
| 1.0 | Initial release: charging + temperature + geofence |

## Privacy notice

`config.conf` contains a **location precise to 8 decimal places** (millimetre-level) and the **hotspot password**.

- Only `config.conf.example` is committed (coordinates `0.0`, password `CHANGE_ME`); `.gitignore` excludes `config.conf`
- Before sharing a troubleshooting log, delete the `geofence ...` line and the `✓ location ...` coordinate line

## Development notes

This project was designed by the author and implemented with the help of an AI coding assistant.

- Architecture, decision logic, debugging and troubleshooting: the author
- Parts of the code, documentation clean-up and refactoring: AI-assisted, reviewed and tested by the author
- All code has been run and verified on a real device (OnePlus 15T / Android 16 / KernelSU)

AI is a tool; responsibility stays with the human. The author is responsible for the correctness and safety of the program.

## License

Released under the [GNU General Public License v3.0](LICENSE).
You may use, modify and redistribute it freely; if you distribute a modified version, it must also be open-sourced under GPL-3.0.

---

*Last updated: 2026-12-19 (v1.95)*
