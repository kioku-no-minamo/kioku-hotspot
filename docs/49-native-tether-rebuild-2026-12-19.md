# 49. native tether ERR 18 根因 / detached rebuild + 退避 / DHCP option6（2026-12-19）

> [← 返回文档索引](README.md) · [← 44 NETMON_DNS=0 gating / native tether 失败](44-netmon-dns0-2026-12-19.md)
>
> 版本 **1.92**（`versionCode=92`）。接 docs/44 §5：`NETMON_DNS=0` 时 `dhcpdns ensure` 每轮直接 `tether_start`，
> 遇到 **tethering 已经 `TetheredState` 但系统 `dns_tether` 不在** → `StartTether start` 只回 **ERR:onTetheringFailed(18)**、
> 不会重造 dnsmasq，20s 超时反复重试、阻塞 daemon。1.92 把 `native` 命令已有的 **stop→start detached worker** 用到自动 ensure，
> 并加 **rebuild 标记 180s 退避**（不再 20s 阻塞/重复调度）。真机 17:28 实测：`NETMON_DNS=0` → ensure 立即调度 worker →
> tether stop→start 重建成功（pid 9428，AP blip 约 3–10s）→ alias/VIP/tun 自动恢复、target 隧道 DNS、PC 解析正常。
> **DHCP option6 仍未真正切换**（NATIVE_MARK 抑制 ensure，`dhcpdns state=off`；PC `ipconfig /renew` 未改 DNS 服务器；
> 仍需热点 toggle/刷新缓存验证）。

---

## 0. 总览

| 项 | 结果 |
| :--- | :--- |
| **ERR 18 根因** | `dumpsys tethering` 为 `TetheredState`（force-mode 热点开着）但 `dns_tether` 被模块停过/不在时，`StartTether start` 只回 `ERR:onTetheringFailed(18)`，不会重造 dnsmasq（docs/36 对 `dhcpdns native` 已记录）；`ensure` 的 NETMON_DNS=0 分支只调 `native_restore→tether_start`，所以每轮 20s 失败重试 |
| **1.92 修复** | `tools/dhcpdns.sh`：`tethering_on()`（`dumpsys tethering` + `grep -c`，不早退）、`native_rebuild_pending()`（`REBUILD_MARK`/`DHCPDNS_REBUILD_STALE=180`）、`schedule_native_rebuild()`（detached `setsid sh $0 _native-worker`，不阻塞）；ensure 两个 NETMON_DNS=0 分支与 `native` CLI 统一走调度；`_native-worker` 写/清 rebuild 标记，成功写 `NATIVE_MARK` |
| **测试** | 新 `tests/test_dhcpdns_rebuild.sh` **26/0**（ensure 调度/不直接 start/退避/重复跳过/过期重调度/tether 在时不调度/worker stop→start→NATIVE_MARK）；`test_dhcpdns_tether.sh` 62/0 不变 |
| **真机 17:28** | 设 NETMON_DNS=0 → `ensure_rc=1` 立即返回；日志 `scheduling detached rebuild` → worker `tether stop` → `start`（17:28:43）→ dns_tether **pid 9428** → upstream restored `218.104.78.2 58.242.2.2` → worker 成功（17:28:44）；PC ping：17:28:47 false → **17:28:50 true**（AP blip 短）；17:29:31 alias/VIP 恢复、mode=tun、target `198.19.255.254:53`、tether running、native=on、vpn=on、PC 解析正常 |
| **DHCP option6** | **未完成**：worker 写 `NATIVE_MARK` → `dhcpdns ensure` 抑制；`dhcpdns status` `state=off tether=running:9428 hijack=off native=on`；PC DNS 仍 `192.168.1.1 / 223.5.5.5`（系统 DHCP option6 缓存）；`ipconfig /renew`（all / WLAN）没改变 DNS 服务器；**热点 toggle 未做**（高风险/留待下一轮） |
| 恢复 17:30 | 还原 config NETMON_DNS=1 → `dhcpdns.sh start` 清 NATIVE_MARK/强制 hijack；tether 停（pid 9428）；5353 pid 15141 起；target 回 192.168.1.1:5353；probe ok、vpn on、audit sync、PC 解析正常；config 113/0/0 |
| 发布 | 1.92；docs/45–49；版本/构建/测试见 §4 |

---

## 1. 根因与 1.92 改动

- 设备 17:28 前状态：`NETMON_DNS=1`、`tether=stopped`、force-mode 热点 on；`dumpsys tethering` 为 `TetheredState`。
- 设 `NETMON_DNS=0` 后，旧 `ensure` 每轮（daemon 30s）走：
  ```
  if [ -z "$(tether_pids)" ]; then native_restore || log ...; fi
    native_restore → tether_start → tether.sh start → ERR:onTetheringFailed(18)
    uid 1000 失败→root 重试→等 20s → 失败；daemon 被阻塞 20s
  ```
  → 之前 docs/44 测试看到 90s 才停 5353、日志反复 native 尝试；`native` 手动命令已用 detached `_native-worker`（stop→start）绕开 ERR18（docs/36），但自动 ensure 没有。
- 1.92（`tools/dhcpdns.sh`）：
  - `tethering_on()`：`"$DUMPSYS" tethering | grep -c 'TetheredState' >/dev/null`（用 `-c` 读完整流，避免 `grep -q` 管道 SIGPIPE/互等）。
  - `native_rebuild_pending()`：`REBUILD_MARK` 文件 epoch；`0 <= age < DHCPDNS_REBUILD_STALE(180)` 视为进行中。
  - `schedule_native_rebuild()`：pending 时只记日志返回；否则写 `REBUILD_MARK`，`setsid sh "$0" _native-worker`（无 setsid 则 & 后台），立即返回。
  - `ensure` 的 `DHCP_DNS=0 & NETMON_DNS=0` 分支与 `DHCP_DNS=1` + NETMON_DNS=0 分支：tether 不在时先查 pending（返回 1 快退），再 `tethering_on` → `schedule_native_rebuild` + return 1；否则才 `native_restore`（原路径）。
  - `native` CLI 的重复调度代码改用 `schedule_native_rebuild`；`native_worker()` 开头写 `REBUILD_MARK`、成功/失败都清它；成功写 `NATIVE_MARK`。
- 测试：`tests/test_dhcpdns_rebuild.sh` **26/0**（fake setsid/dumpsys/ndc/tether/proc；ensure 只调度不阻塞、pending 跳过、过期重调度、tether 在时不调度、worker stop→start→NATIVE_MARK 与标记清理）；`test_dhcpdns_tether.sh` 62/0。
- 未改：`native_worker` 仍 `tether_off` → sleep3 → `tether_start` → `native_restore`；AP 会短暂 blip（本次约 3–10s）；`tether_off` 仍 `su 1000` 再 root（真机实测本次成功）。

## 2. 真机实测（17:28:38–17:30:14）

- **触发**：17:28:38 `NETMON_DNS=0`（validate 113/0/0）；`dhcpdns.sh ensure` **立即返回 rc=1**（不再阻塞 20s）；日志：
  ```
  17:28:38 native: tethering already on but dns_tether absent → scheduling detached rebuild (stop→start; AP blip ~5-15s)
  17:28:38 native worker: rebuilding system dns_tether (tether stop → start; AP will blip)
  17:28:43 native: starting system dns_tether (/data/local/tmp/tether.sh start)
  17:28:43 native: upstream DNS restored: 218.104.78.2 58.242.2.2
  17:28:44 native: system dns_tether running (pid 9428 9428 ); native DNS path restored
  17:28:44 native worker: system dns_tether rebuilt and upstream restored (inhibit=/data/local/tmp/ah_dhcpdns.native)
  ```
- **PC 侧连通性**：17:28:47 ping 手机 false，17:28:50 true；PC IP 仍 10.119.89.207、手机 10.119.89.206（tether stop/start 未换子网；与 reboot 不同）。
- **恢复后**（17:29:31）：`wlan2` 有 `192.168.1.1/24` 与 `192.168.1.2/32`（daemon 重新 apply alias/vip）；`tether=running:9428`；`hijack=off`；`native=on`；`netctl mode=tun`、`dns_target=198.19.255.254:53`；`vpn=on`、`dns_probe=unknown`、`audit in sync`、`hb_age=0s`；PC `Resolve-DnsName one.one.one.one` → 1.1.1.1/1.0.0.1。
- **DHCP option6**：`dhcpdns status = state=off ... tether=running:9428 hijack=off native=on`；`NATIVE_MARK` 使后续 ensure no-op，所以没有重新 `ndc tether dns set` 为 DHCP option6 的模块 DNS；PC `Get-DnsClientServerAddress` 仍 `192.168.1.1, 223.5.5.5`；尝试 `ipconfig /renew`（全部与 `WLAN`）~0.15s 返回、DNS 未变（Windows 缓存/系统网络缓存）；**DHCP option6 切换仍需热点 toggle 验证**（未做）。
- **恢复原状**：17:30 还原 config NETMON_DNS=1 → `dhcpdns.sh start`：清 NATIVE_MARK、`hijack=on`、tether 停（pid 9428）、5353 pid 15141 起、target 回 `192.168.1.1:5353`、probe ok、vpn on、audit sync、PC 解析正常；`dns_alert=1` 仅因 `restarts_1h=8>=6`（本轮维护/重建重启所致，1h 后回落）。
- 备注：`dhcpdns status` 的 `tether=running:9428,9428` 重复 pid（`tether_pids` pgrep+扫描重复？）为已知小瑕疵，不影响；`dns-report` 在 NETMON_DNS=0 下 `dns_alert` 以 restart 1h 计、显示 `dns_tether=running`；是否需把「NETMON_DNS=0 时 tether 运行」从告警中区分可后续。

## 3. 仍未做 / 下一步

1. **DHCP option6 热点 toggle**：在 NATIVE_MARK/tether 运行时关开热点，验证客户端 DHCP option6 是否改为系统/上游 DNS（而不是 192.168.1.1/223.5.5.5 缓存）；确认真·native 客户端解析。
2. `NATIVE_MARK` 下是否应该调用一次 `ndc tether dns set` 写 DHCP option6（或让 ensure 在 native=on 时仍下发）— 需先理解 Android tether DHCP option6 来源（本轮未改，避免影响在线 PC）。
3. `dns-report` 对 NETMON_DNS=0/tether running 的告警语义；`tether_pids` 重复 pid 小修。
4. 其余见 docs/44 §5、docs/45–48。

## 4. 测试 / 发布 / 集成

- **shell 全量**：**32 文件 / 2507 断言 / 0 失败**（Windows 一次通过）；**WSL Ubuntu 26.04 全量 32 文件 / 32 通过 / 2476 断言 / 0 失败**（CI-like；少 31 条为 node/环境条件性断言：webui_range 39→28、webui_schema 25→8、log_browser 43→41、state 26→25；文件全部通过。修了 `test_clients` fake iw 缺 `chmod +x`、`dns_probe_once` 在 x86 上把 arm64 ELF 被 dash 解析 rc0/空当答错而不回落 dig 的 arch guard、`test_netd` 二进制上限 5→8MB）。新增：`test_dhcpdns_rebuild` 26/0、`test_vpnprobe` 118/0、`test_cache_metrics` 119/0、`test_clients` 106/0；`test_dns_rtt` 36→73/0；`test_ownership` 46→55/0；`test_netd` 144/0、`test_dns_single` 238/0、`test_features` 46/0、`test_netctl` 125/0。
- **Go**：Windows `go test` **42 PASS / 3 SKIP / 0 FAIL**（3 Linux-only）；交叉编译 linux/amd64 test binary 在 WSL **45 PASS / 0 FAIL / 0 SKIP**；`go vet` rc0。顶层测试 45（+`TestVPNProbe*` 13、+`TestWatchContext*` 2、+`TestDNSWatchConfigActive` 1）。
- **WebUI CI 检查**（Node 24；无 webui 改动）：`check:schema`、`check:i18n`、`smoke.mjs` 全部 rc0。`sh -n` 全脚本通过（WSL 同样）。
- **CI 注释**：`.github/workflows/ci.yml` 更新 shell `32 files / ~2507 assertions`、Go `45 个测试`（3 个 Linux-only skip 说明保留）。**GitHub Actions 仍未推送/未运行**（origin/main 停在 2026-12-16，HEAD 领先 19+ commits）；WSL Ubuntu 全量 + Go Linux + WebUI 检查已本地补齐。
- **构建/发布**：`module.prop=1.92`、`ah-netd 1.92`（sha `3ccc3dac…`，**6.4MB**）；`buildId=92-20261219T104500Z-nogit`、**files=146**（1.91 的 140 + docs/45–49 五篇 + `conf/schema/clients.schema`）；`manifest verify ok=1`、witness 重建、guard rc=0、no alert、`manifest-check` 2/0、`smoke --live` 166/0、`audit in sync`。
- **设备 18:40 左右**：`supervisor 18678`、`netwatch 27108`、`stabilityd 30841`、`daemon 18944`；`config 113/0/0`（NETMON=1 NETMON_DNS=1 DHCP_DNS=1）；`tether=stopped`、`hijack=on`、`native=off`、`dns pid=26581`（18:19 后）、target `192.168.1.1:5353`、upstream `198.19.255.254`、`dns_probe=ok`、`vpn=on`、`audit in sync`、`hb_age=0s`；`clients.json want=0`、`clients apply` 幂等 audit sync；`dns_restarts_today=41`、`1h=9`、`dns_alert=1`（本轮维护/演练/测试重启所致，1h 滑窗后回落；未清事件）；soak pid 18667（`soak-2026-12-19.tsv`）；dns-rtt pid 11794 多域名（最近 `www.msftconnecttest.com=20/0;www.google.com=21/0;www.youtube.com=21/0`）；`dns_watch_context` 由 `dns-freeze` drill（14/0，9.7s）验证；`vpnprobe` 真机 `ok=1 code=204` ~1s。
- **DHCP option6 仍待**（热点 toggle）；`diy.sh` 仅审计；自然 S-hang 尚待带 context 的样本；`Recv-Q=0` 静默挂死、Go 阶段 2 剩余（探针状态机/主循环/wake、path/VIP 探针、daemon）、witness 签名/CI GitHub 推送等见 docs/45–48、docs/44 §5。

### 4.1 集成期间的自然 S-hang（带 `dns_watch_context` + 多域名 RTT）

- **自然 S-hang 持续出现**：1.92 集成/测试期间（未计 00:13–00:15 的 8 次低阈值压测与 18:19:35 的 dns-freeze T）至少 11 次自然 S-hang；其中成对触发 1.89 force_fb 的自然 pair：
  - 18:15:12 + 18:15:17（5s）→ 18:15:17 `shang_burst` → 223.5.5.5；
  - 18:26:08 + 18:26:25（17s）→ 18:26:25 `shang_burst`；
  - 18:38:39 单次；
  - 19:02:21 + 19:05:56（215s，300s 窗内）→ 19:05:56 `shang_burst` → 223.5.5.5；19:08:14 TTL 到期回主。
  今日 `dns_stopped_watch` 共 21 条（8 压测 + 1 T drill + 11–12 自然；force_fb `shang_burst` 共 6 条，其中 4 条自然）。
- 19:46:07、19:53:21、19:53:24 又出现自然 S-hang（context 均 `state=S wchan=wait_woken`；19:53:24 触发 force_fb→223.5.5.5 120s，19:55:45 TTL 回主；20:00 `dns_restarts_today=68 / 1h=27 / alert=1`；每次 2–3s 恢复）。
- **context（19:02:21 / 19:05:56，均由 Go 看门狗在同一秒写 `dns_watch_context`）**：
  - `pid=16122 state=S wchan=wait_woken rchar=67519 wchar=462046 syscr=1935 syscw=31922 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=410980 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797678132`
  - `pid=2640 state=S wchan=wait_woken rchar=18508 wchar=84987 syscr=541 syscw=5629 load1=9.12 load5=9.50 load15=9.81 memavail=6087212 dnslog=71546 dns_probe=ok dns_fails=0 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=1797678352`
  - 解读：两次都是 **state=S / wchan=wait_woken**（不是 D/I/O 阻塞），rchar/wchar 累计无异常；主循环 `dns_probe=ok`、`dns_fails=0`（watchdog 在 Recv-Q 触发时探针还没失败）→ 更像“队列堆积/客户端查询突发或其它域名慢”而非进程卡死；dnslog 410KB/71KB 远未到 4MB。
- **多域名 RTT 首次与自然事件对齐（关键新证据）**：one.one.one.one 仍 ~20ms，但其它域名在 S-hang 前出现 0.2–1s 尖峰：
  - 19:02:12 样本 `www.msftconnecttest.com=718ms`（one=20ms，google=21，youtube=20）→ 9 秒后 19:02:21 S-hang；
  - 19:05:46 样本 `www.youtube.com=241ms`（one=9ms，msft=9，google=9）→ 10 秒后 19:05:56 S-hang；
  - 19:04:24 `www.google.com=981ms` 未立即 S-hang（尖峰不必然触发）；19:13:25 `msft=455ms;youtube=724ms` 持续有尖峰；
  - force_fb 之后（19:06:17–19:07:58，走到 223.5.5.5）三域名全 **49–59ms**、无尖峰；19:08:14 回主后又逐渐出现 344/357/439ms。
  → 支持“**其它域名/特定查询在主上游上慢**（单域名 one.one.one.one 探针看不出）”这一方向；与 strict-order 慢主 lab、1.89 force_fb 自然生效相互印证，但仍未直接证明 Recv-Q 的因果（19:04:24 981ms 无 S-hang）。
- 仍缺：该 pair 前是否有客户端查询突发/特定域名（需要 dns.log 时间戳或查询计数上下文）；Recv-Q=0 静默挂死仍走 2-strike。
