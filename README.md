**English** | [简体中文](README.zh.md) | [日本語](README.ja.md) | [Español](README.es.md) | [Latina](README.la.md)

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
| Localisation | App/notification strings: 简体中文 / 日本語 / English; WebUI: 简体中文 / 日本語 / English / Español (plus a joking Latin overlay, `la`). The WebUI follows the system language initially; the language button cycles 中文 → 日本語 → Español → Latina → English (saved in localStorage). |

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

See [03 Operations](docs/03-operations.md) for details. If you would rather not type commands, use **KernelSU Manager → Modules → Kioku Hotspot → WebUI** (WebUI usage and troubleshooting: § 6.2).

Installing the module adds a "Kioku Hotspot" companion app, so an icon shows up in the app drawer; tapping it opens the WebUI. It does **not** ask to add a home-screen shortcut — drag the icon out of the drawer yourself, or run `tools/pin.sh`. If it asks for root, enable **Kioku Hotspot** under "Superuser" in the manager and it will open instantly from then on. See § 6.3.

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
├── README*.md           English index + 中文 / 日本語 / Español / Latina translations
├── config.conf          configuration (coordinates and password — never publish)
├── config.conf.example  configuration template
├── daemon.sh            main loop: evaluate conditions + toggle the hotspot
├── vpnshare.sh          route hotspot traffic through the VPN (apply / revoke / status / probe)
├── tunshare.sh          relay client traffic through sing-box (sb0) so the upstream VPN accepts it
├── conf/singbox.json    sing-box config (tun in, direct out, no auto_route)
├── bin/                 sing-box (not in git; fetched) + sbwrap (built from src/sbwrap.c)
├── LICENSES/ THIRD-PARTY.md  third-party notices (sing-box, dnsmasq, WebUI libraries)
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
├── docs/                documentation (01–79; index at docs/README.md)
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

Recent releases only. Full history: [docs/CHANGELOG.md](docs/CHANGELOG.md) (English) · [中文归档](docs/CHANGELOG.zh.md) · [日本語アーカイブ](docs/CHANGELOG.ja.md); per-release notes and current docs are indexed in [docs/README.md](docs/README.md).

| Version | Changes |
| :--- | :--- |
| 2.08 | **Force Mode scheduling + timed auto-off**: new advanced settings let Force Mode auto-enable during multiple local-time ranges (overnight supported; manual force is untouched) and, on the Status page, ask for an auto-off duration — until manual off / 1h / 3h / custom hours — with a “don’t ask again” checkbox that permanently disables the prompt. Countdowns appear on Status and in the notification. Port-forwarding rules now live inside the Port forwarding group and are hidden when it is off. Notifications refresh at most once a minute while the hotspot is on and stop periodic refreshes in standby (static standby state with Open WebUI / Force Mode buttons).  Status now collapses Availability and Stability and places them after Hotspot over VPN and Location. [docs/80](docs/80-force-mode-schedule-auto-off-notify.md) |
| 2.07 | **Docs + multilingual polish**: READMEs now also in Español and Latina (five languages), each with concise current release notes; full historical changelogs archived under `docs/CHANGELOG*.md`. WebUI adds complete Spanish (`es`) localization for the dictionary, dynamic rules, log lines and units; the language button now cycles 中文 → 日本語 → Español → Latina → English without duplicating system English. [docs/79](docs/79-multilingual-readmes-spanish-l10n-language-cycle.md) |
| 2.06 | **Fail-open recovery confirms the tunnel route; DNS restart alert split**: recovery now enters a pending phase (`fail_open=0` asks netctl to restore routes while the latch stays set and DNS stays on the backup upstream). Only `path=relay` (20450→sb0) completes recovery and switches DNS back; a 120s timeout aborts to fail-open. New `dns_restarts_unexpected_1h` / `dns_restarts_switch_1h` counters separate unexpected failure restarts from normal fail-open upstream switches; alerts count only the former. |
| 2.05 | **DNS S-hang root cause fixed**: dnsmasq ran in `--no-daemon` debug mode, which does not fork for TCP and left its only event loop blocked reading an upstream TCP reply (UDP 5353 Recv-Q piled up). Now runs with `--keep-in-foreground`, bundled `--log-facility=-`, and an explicit `--pid-file`; 5354 is fixed the same way. |
| 2.04 | **Brand migration**: app/module/package renamed to **Kioku Hotspot** / `com.kiokunominamo.autohotspot`; launcher, notification, shortcuts, WebUI and About card updated. |
| 2.03 | **Hotspot notification polling reduced**: `SOFTAP_NOTIFY_OPT` (default on) raises ColorOS hotspot notification polling from 3s to 30s; configurable in WebUI → Advanced → Notifications. |

See [docs/78](docs/78-failopen-recovery-confirm-and-dns-alert-split.md), [docs/76](docs/76-dns-s-hang-tcp-no-daemon-fix.md), [docs/75](docs/75-companion-rebrand-kioku-hotspot.md) and [docs/73](docs/73-softap-notify-adv-config.md) for details.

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

The project's **own code** is released under the [MIT License](LICENSE).

Third-party components keep their own licenses: the bundled `sing-box` (GPL-3.0-or-later) and `dnsmasq` (GPL-2.0-or-later) executables are separate processes, and the frontend libraries bundled into the WebUI (Lit, Material Web, etc.) are under BSD-3-Clause, Apache-2.0, MIT and 0BSD. See [THIRD-PARTY.md](THIRD-PARTY.md) and [LICENSES/](LICENSES/) for details and full texts. Releases up to `59cf6e3` (the 2.05 S-hang fix) remain under GPL-3.0.

---

*Last updated: 2026-12-25 (v2.08)*
