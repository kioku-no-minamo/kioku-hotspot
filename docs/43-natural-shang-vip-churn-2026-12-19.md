# 43. 15:08 自然 S-hang（RTT 正常）+ VIP `ip addr replace` 周期性 addr 事件/无谓 reconcile 修复（2026-12-19）

> [← 返回文档索引](README.md) · [← 42 strict-order lab](42-strict-order-lab-2026-12-19.md) · [← 41 RTT 采样 / soak CPU](41-rtt-soak-cpu-2026-12-19.md)
>
> 版本 **1.90**（`versionCode=90`）。1.88 的 RTT 采样上线后，**15:08:24 出现第一次自然 S-hang**（`recvq=9216B/4checks`，pid 12181）。
> 对齐 `dns-rtt.tsv`：**当时主上游 RTT 15–21ms（正常）**、备 49–66ms、0 失败 → 这次不是“慢主上游”；slow-primary 假设不能解释它。
> 进一步用 `ip monitor address` 发现：`vipmap.sh ensure` 每轮 daemon（POLL_INTERVAL 30s）对**已存在**的 `192.168.1.2/32` 无条件
> `ip addr replace` → 内核重发 `RTM_NEWADDR` → `ah-netd` 每 ~30s 触发 `netctl reconcile`（600–900ms、锁竞争）。1.90 修：**地址已在就跳过 replace**；
> 真机 75s 内 netd addr trigger 从 5 次/60s 降到 **0**，VIP/规则/audit/状态正常。另记录：**1.89 阈值 2 未触发**（只 1 次 S-hang；无 force_fb）。

---

## 0. 总览

| 项 | 结果 | 证据 |
| :--- | :--- | :--- |
| **15:08:24 自然 S-hang** | `dns_stopped_watch: recvq=9216B/4checks (S-hang?) pid=12181` → `dns_proxy_start pid=18266`；单次；之后 `dns_probe=ok`；`dns_restarts_today 21→22`、`1h=1`、`alert=0`；**未触发 force_fb**（阈值 2 未满） | events-2026-12-19 1797664104；日志 15:08:24–15:08:27 |
| **RTT 对齐（否定 slow-primary）** | 15:08:18 主 15ms；15:08:28 主 20ms；14:50–15:20 主 max **24ms**、备 max **91ms**、0 失败 → 当时上游正常 | `dns-rtt.tsv`（156 样本窗口）；docs/41 采样器 |
| **周期 addr 事件来源** | `ip monitor address`（70s）：`wlan2 inet 192.168.1.2/32` 反复出现（VIP 固定入口）；`vipmap.sh ensure` → `add_addr` 无条件 `ip addr replace`（daemon POLL_INTERVAL 30s、每轮 vip_guard）；netd addr trigger 15:03–15:17 每 5 分钟 4–5 次（成对 ~4s）、PC 离线时暂停、PC 回来又出现 | `ip monitor address`；netd 日志；daemon.sh `vip_guard`；vipmap `add_addr` |
| **1.90 修复** | `vipmap.add_addr`：先 `ip -o addr show dev "$ifc"`，已有 `inet $vip/32 ` → 直接 return；缺失才 `ip addr replace/add`。测试 `tests/test_vipmap_idem.sh` **19/0**；`test_features` 46/0 | 1.90 代码/tests |
| **真机验证** | 部署前 60s netd addr trigger 5 次；部署 `vipmap.sh` 后 75s **delta=0**；VIP `wlan2 192.168.1.2/32` 地址 1、ahctl-vip 规则 3、vip.json mapping 保持、`audit in sync`、`dns_probe=ok`、无新 S-hang | 15:49–15:53 设备查询 |
| **重启自启验证（终于做了）** | 15:57 真机 reboot（之前 1.86 只做了幂等 start 未重启）：16:02 up 5min；**soak 自启 pid 18667 写新文件 `soak-2026-12-19.tsv`**（5 样本）；**dns-rtt 自启 pid 18658**（文件续写，227 样本）；supervisor 18678 / tunshare 13808 / daemon 18944 / stabilityd 18906 / netwatch 18922 全部拉起；**VIP 自动跟随新 PC IP**（`10.119.89.207`，热点网段由 10.221.118.0/24 变 10.119.89.0/24）、`client_ping=ok`、`vpn=on`、`dns_probe=ok`、`answer=1.1.1.1 1.0.0.1`、`tether=stopped`、`audit in sync`、`hb_age=0s` | 16:02 设备状态；§3.1 |
| 发布 | 1.90；`ah-netd` 重建（1.90 sha 见 §4）；docs/43；全量 28 文件 / 2085 断言（§4） | §4 |

---

## 1. 15:08 自然 S-hang 的取证（RTT 正常）

- 15:05–15:09 soak：load 8.86–9.62、MemAvail 5.09–5.12GB、dns RSS 664–792KB、fd 9、stabilityd ticks 正常；dns.log 15:08:00 为 1,229,876B（远未到 4MB 上限）。
- events 仅两条：`1797664104 dns_stopped_watch recvq=9216B/4checks (S-hang?) pid=12181` + `dns_proxy_start pid=18266`；无 `dns_probe_fail`、无 failopen/VPN 事件、无 storm。
- 日志：15:07:24 `DNS probe ok`；15:08:24 watchdog 重启；15:08:27 重启中 probe 忽略、随后 ok；之后一直 ok。
- **RTT**（`dns-rtt.tsv`，每 30s）：15:07:58 主 21ms / 备 53ms；15:08:18 主 15ms / 备 49ms；15:08:28 主 20ms / 备 45ms；15:08:58 主 20ms / 备 55ms。14:50–15:20 主 max 24ms、备 max 91ms，**0 失败**。
- → 这次 S-hang 发生时**主/备上游 RTT 都正常**；`--strict-order` 慢主机制（docs/42 lab）不能解释本次。`9216B` 的 Recv-Q 仍需“dnsmasq 事件循环短暂不读 socket”或“客户端查询突发/重试”解释。
- 15:07:28–15:08:04 日志同时有多次 `netd trigger addr ... reconcile dur 600–939ms` 和 `netctl reconcile lock busy`；S-hang 发生在 15:08:24（前一次 addr reconcile 15:08:04、后一次 15:08:29/34），时间上处于 addr 事件 churn 期。

## 2. 发现：VIP 保活每轮 `ip addr replace` → netd 周期 reconcile

- `ip monitor address` 70s 捕获 5 次 `wlan2 inet 192.168.1.2/32` 重加（`valid_lft forever`）——这是 VIP（`VIP_ADDR=192.168.1.2`，PC 固定入口）地址。
- 来源：`daemon.sh` 主循环（`POLL_INTERVAL=30`）`vip_guard` → `vipmap.sh ensure` → 意图未变分支 `add_addr "$ifc" "$vip"`；`add_addr` 原来**无条件** `ip addr replace "$vip/32" dev "$ifc"`。`ip addr replace` 即使值相同也发 `RTM_NEWADDR`。
- `ah-netd` 订阅 addr 事件 → 每 ~30s（成对）触发 `netctl reconcile`（`dur=600–900ms`，与 vipmap 自己的 reconcile/其他 netctl 形成 `lock busy`）。15:03–15:17 每 5 分钟 4–5 次；15:18–15:32 PC 离线/VIP 无目标时停止；15:33 恢复 VIP 后又出现。
- 这不是新出现的故障（一直如此），但与 S-hang 同一时段；是否为 Recv-Q 的直接原因未证实（churn 全天存在，S-hang 仅 1 次）。
  合理的下一步假设：频繁 addr 事件→netctl 规则重建/锁竞争/客户端重试，可能叠加放大 DNS 队列；消灭无谓 churn 可降低风险并让后续观察更干净。

## 3. 1.90 修复：`add_addr` 幂等（地址已在不 replace）

```sh
add_addr() { # iface vip
  local ifc="$1" vip="$2" addrs
  addrs=$(ip -o addr show dev "$ifc" 2>/dev/null)
  case "$addrs" in *"inet $vip/32 "*) return 0 ;; esac
  ip addr replace "$vip/32" dev "$ifc" noprefixroute 2>/dev/null \
    || ip addr add "$vip/32" dev "$ifc" noprefixroute 2>/dev/null
}
```

- 地址已存在：只读查询，不发 addr 事件；地址缺失/被系统清掉：照旧 replace（失败 fallback add）。
- 注意：**不用** `ip -o addr show | grep -q` 管道（`grep -q` 提前退出可能使写端 SIGPIPE/互等，smoke 门禁会拦）；
  首版用了 `grep -qF`，全量 shell 通过但 `smoke --live` 报 165/1（“1 处提前退出的 grep -q 管道”），改为变量+`case` 后恢复 166/0。
- 测试：新 `tests/test_vipmap_idem.sh` **19/0**（fake ip：缺失→replace；已在→不 replace/add；系统清掉→重新 replace；只有 .99 时仍 replace .2；静态断言）；`test_features` 46/0（VIP ensure/stop 规则/audit 未受影响）。
- **设备验证**（15:50–15:53）：部署前 60s `netd trigger addr` 5 次（15:49:36–15:50:36）；部署 `vipmap.sh` + `sh tools/vipmap.sh ensure` 后 **75s 内 delta=0**；`ip -o addr show dev wlan2 | grep 192.168.1.2/32` = 1；`iptables -t nat -S | grep ahctl-vip` = 3；`vip.json mappings=wlan2|192.168.1.2|10.221.118.207` 不变；`audit in sync`；`dns_restarts_today=22`（未新增）、`1h=1`、`alert=0`、`dns_probe=ok`。
- 注意：`vipmap ensure` 仍会（意图不变时）调用 `netctl reconcile`（非 force、digest 节流）；1.90 只去掉**addr 事件引起的 netd reconcile**。后续可测 `netctl reconcile` 在无变化时的耗时/锁竞争。

### 3.1 重启自启验证（15:57 reboot，16:02 复查）

- reboot 前：`soak` pid 13794 写 `soak-2026-12-17.tsv`（1951 样本）；`dns-rtt` pid 9040（217 样本）；uptime 1d19h30m；wireless charging 80%。
- reboot 后（uptime 5min）：`version=1.90`；**soak 自启 pid 18667**，新文件 `/data/local/tmp/ah_soak/soak-2026-12-19.tsv`（first 1797667059 / last 1797667300，5 样本）；旧 12-17 文件保留；
  **dns-rtt 自启 pid 18658**，同一 `/data/local/tmp/ah_net/dns-rtt.tsv` 续写到 227 行（last `1797667332 198.19.255.254 223.5.5.5 20 0 45 0`）。
- supervisor 18678、tunshare 13808、daemon 18944、stabilityd 18906、netwatch 18922；`vpn=on`、`dns_probe=ok`、`dns_answer=1.1.1.1 1.0.0.1`、`tether=stopped`、`audit in sync`、`hb_age=0s`。
- 重启后热点网段改变：手机 wlan2 **10.119.89.206/24**、PC 新 IP **10.119.89.207**；VIP 映射自动跟到 `wlan2|192.168.1.2|10.119.89.207`，`client_ping=ok`、ahctl-vip 规则在（audit sync）。
- `dns_restarts_today=24`、`dns_restarts_1h=3`、`dns_alert=0`（重启/VPN 重连期间几次正常重启，无 storm；非 S-hang）。
- 注：重启后 manifest 尚未重生成前 `module.prop` 临时 `buildId=dev`；本节发布时已按 §4 重新 manifest（`90-…`）。
- **结论：1.86 起加的 soak 开机自启与 1.88 的 dns-rtt 开机自启均经真实 reboot 验证通过**（此前 docs/39 §6 的“未实际重启验证”可关闭）。

## 4. 测试 / 发布

- 全量 shell：**28 文件 / 28 通过 / 2085 断言**（最终版；一次通过）；新 `test_vipmap_idem` **19/0**；`test_features` 46/0、`test_soak` 44/0、
  `test_dns_rtt` 36/0、`test_netd` 142/0 等不变；Go `go test -count=1 -v ./...` **26/0**；`go vet`、`actionlint`、`sh -n` rc0。
  （注意：本轮 `test_features` 曾在被中断的旧测试进程残留时挂起/超时；清理残留 `sh` 进程后单跑 46/0，随后全量 28/28 一次通过。）
- `buildId=90-20261219T082259Z-nogit`、**files=139**（1.89 的 138 + docs/43）；`manifest verify ok=1`（digest 以设备 `integrity.json` 为准）；
  witness 重建、guard rc=0、no alert；`manifest-check` 2/0；`smoke --live` **166/0**；`netctl audit in sync`。
- 设备重建 `ah-netd 1.90`（sha `31c343ec…`）；netwatch 32602（重启前）→ reboot 后 18922；`dns_restarts_today=24`、`1h=3`、`dns_alert=0`
  （重启/VPN 重连期正常重启，无 storm/S-hang）；`dns_restarts` 自 15:08 后无新增 S-hang；`vpn=on`、`dns_probe=ok`、`dns_upstream=198.19.255.254`、
  `tether=stopped`、`audit in sync`、`config 113/0/0`、`proxy_keepalive` off；`soak` 新文件 `soak-2026-12-19.tsv`（pid 18667）；
  `dns-rtt` pid 18658 续写；`ip -o addr show dev wlan2` 有 `192.168.1.2/32`（VIP）且 `netd trigger addr` 自 15:59:01（重启启动时 addr+route）后无新增。
- 当前热点：手机 `10.119.89.206/24`、PC `10.119.89.207`（reboot 后网段变化）；后续 SSH 用新 IP。

## 5. 仍未做 / 下一步

1. **Recv-Q 成因**：下次 S-hang 抓 `/proc/<dns.pid>/wchan`、`stat` 状态、`/proc/<pid>/io`、dns.log 写时间、netctl reconcile 时间线；或加事件上下文（Go 看门狗触发时 dump 这些到 event）。本轮的 vip churn 修复先减少一个干扰源。
2. 1.89 阈值 2 的首个自然触发见 docs/44 §3.1（17:10:25 + 17:11:08 → force_fb 223.5.5.5 120s；RTT 仍正常）。**churn 修复后 16:36:50、17:10:25、17:11:08 仍出现自然 S-hang** → churn 不是唯一/主因（RTT one.one.one.one 正常 → 仍需查其它域名/事件循环/查询突发）。
3. 1.87 后仅 2 次自然 S-hang（15:08 一次；其余为测试）；任何“减少”结论都需更长时间。
4. Go 阶段 2 剩余（探针状态机/主循环/wake、VPN/路径/VIP 探针、daemon）；native / `NETMON_DNS=0` / 热点 toggle；soak 自启未实际重启验证；VPN 假死/投毒；`clients.sh`/`diy.sh` 协议化、witness、CI Ubuntu、dnsmasq 缓存/TTL、Recv-Q=0 静默挂死。
