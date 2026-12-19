# 56. S-hang 与多域名 RTT 相关性（2026-12-19，1.94）

> [← 返回文档索引](README.md) · [← 46 dns_watch_context + 多域名 RTT](46-shang-context-multidomain-rtt.md) · [← 49 §4.1 自然 S-hang](49-native-tether-rebuild-2026-12-19.md)
>
> 1.92 加了 `dns_watch_context` 与多域名 RTT；1.94 把当天积累的数据做了量化对拍：
> **one.one.one.one 主探测 RTT 从未 >=200ms（270 样本，max 86ms），而额外域名 >=200ms 很常见
> （msft 49/270、google 32/270、youtube 39/270）；19 个带 RTT 的自然 S-hang 中，9 个（47%）前 45s 内
> 有额外域名 >=200ms 尖峰，0 个有主域名 >=200ms。** 结合 context（state=S/wchan=wait_woken、probe=ok），
> 继续指向“特定域名/查询在主上游上慢”而非进程卡死/主上游整体中断；但不是充分条件（10/19 无尖峰），
> 因果仍未闭合，`Recv-Q=0` 静默挂死也未单独解决。

---

## 1. 数据与口径（设备 `/data/local/tmp/ah_state`、`ah_net`）

- 时间：2026-12-19 18:18 起 `dns-rtt` 多域名采样（30s 周期；第 8 列 `extras`：`www.msftconnecttest.com=ms/rc;www.google.com=...;www.youtube.com=...`）。
- 样本：**270** 条带 extras 的样本（截至 20:40 左右；不含 18:18 前的 7 列旧样本）。
- S-hang 事件：`events-2026-12-19.jsonl` 的 `dns_stopped_watch` 共 **35** 条：
  - 00:13–00:15 低阈值压测 8 条（recvq）；
  - 18:19:35 `dns-freeze` T 触发 1 条（`state=T`）；
  - **自然 26 条**（`recvq=.../4checks`），时间跨度 15:08–20:23（中间 18:15、18:26、18:38、19:02、19:05、19:24、19:26、19:35、19:46、19:53、20:03、20:05、20:13、20:15、20:22、20:23 等）。
- 对拍方法：对每个自然 S-hang 的 `ts`，取它之前 45s 内**最近一条** RTT 样本，看 `base`（one.one.one.one）与 extras 是否 >=200ms。

## 2. 结果

### 2.1 基线 RTT（270 样本，18:18 起）

| 指标 | 值 |
| :--- | :--- |
| one.one.one.one（base）max | **86ms** |
| base >=200ms 样本数 | **0 / 270** |
| `www.msftconnecttest.com` >=200ms | **49 / 270（18.1%）**，max 1003ms |
| `www.google.com` >=200ms | **32 / 270（11.9%）**，max 1003ms |
| `www.youtube.com` >=200ms | **39 / 270（14.4%）**，max 1003ms |
| 任一 extras >=200ms 的样本 | 约 1/3（三域名有重叠；见上） |

→ 主探测域名一直“健康”，但同一个 dnsmasq 对其它域名的上游查询经常 >200ms；单域名 one.one.one.one 探针**天生看不到**这类慢查询。

### 2.2 自然 S-hang 前的 RTT（19 个可对拍）

- 有 extras 且前 45s 内有样本的自然事件：**19** 个；
- 其中前一样本 **任一 extra >=200ms：9 / 19（47.4%）**；
- 其中前一样本 **base >=200ms：0 / 19**；
- 其余 10 个前一样本 extras 正常（如 19:46:07 前为 `19/6/11ms`、19:35:05 前为 `7/3/21ms`）→ 尖峰**不是必要条件**；20:00 后 20:03、20:05、20:22 等事件前又有 1000ms 级尖峰。
- 典型对照（docs/49 §4.1、46）：
  - 19:02:12 `msft=718ms`（base 20ms）→ 19:02:21 S-hang；
  - 19:05:46 `youtube=241ms`（base 9ms）→ 19:05:56 S-hang；
  - 19:24:08 附近 `1000/1001/1000ms` + 1024/11264B Recv-Q → 两次 S-hang；随后 force_fb；
  - 19:53:13? `youtube=356ms` → 19:53:21/24 两次 S-hang → force_fb；
  - force_fb→223.5.5.5 期间（19:06–19:08、19:54–19:56）extras 约 50–60ms、无尖峰；TTL 回主后又出现 200–400ms 尖峰。
  - 也有尖峰不触发：19:04:24 `google=981ms` 无 S-hang；19:13 `msft=455/youtube=724` 无 S-hang → 尖峰不充分。
- 现有 context（19:02:21/19:05:56/19:46:07/19:53:21/19:53:24 等）一致：`state=S wchan=wait_woken`，`dns_probe=ok dns_fails=0`，`dnslog` 71–410KB，load ~9–10、memavail ~5.6–6.0GB；**不是 D/I/O 阻塞，RSS/内存正常**；但 Recv-Q 在触发时为 1–11KB，说明**客户端查询在队列里堆积**。

### 2.3 直接向主上游查询（20:37 手动对拍，5 次/域名）

`ah-netd dnsprobe --server <ip> --port <p> --name <dom> --rtt`（RTT 输出在 stderr；直接 198.19.255.254:53 vs 经模块 192.168.1.1:5353 vs 直连 223.5.5.5:53）：

| 域名 | 直连主上游 198.19.255.254:53 | 经 5353 | 直连 223.5.5.5:53 |
| :--- | :--- | :--- | :--- |
| one.one.one.one | 20 20 20 20 21 | 20 22 20 21 21 | 52 53 50 54 54 |
| www.msftconnecttest.com | **568** 21 20 20 20 | 22 20 23 21 21 | 53 60 51 87 51 |
| www.google.com | 20 20 20 21 21 | 24 21 20 20 22 | 51 50 55 59 59 |
| www.youtube.com | 20 21 21 21 20 | 20 23 20 21 21 | 46 48 57 45 56 |

- **直接向主上游**查 `www.msftconnecttest.com` 的**冷查询 568ms**（随后 20ms），与 S-hang 前 `msft=718ms` 的量级一致 → 慢点可以在 **VPN 主上游本身**，不一定在 dnsmasq；223.5.5.5 直连同一域名 53–87ms。
- 同一次经 5353 是 20–23ms，是因为 dnsmasq **缓存命中**（dns-rtt extras 也只在 cache miss 时看到上游慢）；所以多域名 RTT 的 200ms+ 尖峰与 cache miss 有关，不能解释为“所有时刻都慢”。
- 因为 `--rtt` 不绕过缓存，下一步若要量化“上游慢查询率”应直接向 198.19.255.254:53 采样（本轮只做了 5 次手动）；这也可作为后续 `dns-rtt` 增强项（未做）。

## 3. 解释（假说，未证明）

- **主假说**：主上游（198.19.255.254，VPN 隧道 DNS）对**部分域名/查询**响应慢（0.2–1s，甚至超时 1s+），单个 one.one.one.one 查询仍 20ms；慢查询占住 dnsmasq worker，后续查询在 socket 队列堆积（Recv-Q）；`--strict-order` 下慢查询不落到 223.5.5.5；触发 S-hang 后 watchdog 在 2–3s 重启 dnsmasq；若 5 分钟内 2 次 → force_fb 223.5.5.5 120s，此时 extras 全部 ~50–60ms。
- **为何 10/19 无尖峰仍 S-hang**：30s 采样可能错过瞬时慢查询；或慢的是其它未采样域名/客户端查询（CNAME/AAAA/TXT、特定 CDN）；或查询突发（当前无查询计数/时间戳可证）。
- **为何 force_fb 有效**：223.5.5.5 对三域名均 49–59ms → 切走慢上游即可缓解；但 223 直连有投毒/无 DNSSEC 取舍（docs/47 §5），仍只能 120s 自动回主 + 2 次突发升级。
- **非假说**：主上游整体不通（base 20ms 正常）、dnsmasq 进程卡死（state=S/wchan=wait_woken）、内存/fd/CPU（load 9–10 但 memavail 5.6GB+，rchar/wchar 正常），strict-order 慢主 lab（docs/42）也支持慢查询阻塞。

## 4. 仍缺 / 下一步（未做）

1. **查询级证据**：dnsmasq 2.93 无 `--log-time`，`dns.log` 无时间戳；无法直接证明“哪个域名/哪条查询在 S-hang 前变慢”。可考虑：客户端侧抓包/查询日志；或 `dns-rtt` 扩大到更多域名/记录 rc、超时；或外部上游（如直接向 198.19.255.254 查特定域名）RTT/超时采样。
2. **查询突发**：context 只有累计 rchar/wchar 与 dnslog 字节数，没有“过去 30s 查询数/域名分布”；可加 context 的 dns.log 增量/尾部统计，但无时间戳仍弱。
3. **Recv-Q=0 静默挂死**：仍依赖主循环 2-strike；本轮未新增快速路径（没有可靠区分“瞬时慢查询”和“真挂死”）。
4. 是否把“多域名慢 → 提前 force_fb”作为缓解：当前未做（先有证据，避免误切）；可设“连续 N 个样本 extras>=200ms → force_fb”实验，但需评估 223 投毒面。
5. 自然 S-hang 仍频繁（截至 20:40 自然 26 次；`dns_restarts_today` 已 88+、1h 27、alert=1）；1.89 force_fb 持续生效、每次 2–3s 恢复，但重启风暴/告警仍在。

## 5. 复现命令

```sh
E=/data/local/tmp/ah_state/events-2026-12-19.jsonl
R=/data/local/tmp/ah_net/dns-rtt.tsv
grep '"event":"dns_stopped_watch"' $E | tail
awk -F'\t' 'NR>1 && NF>=8 {n++; if($4!="-" && $4+0>=200) b++; split($8,a,";"); for(i in a){split(a[i],b,"="); split(b[2],c,"/"); if(c[1]!="-" && c[1]+0>=200) print b[1]}}' $R
# 对拍：每个自然事件取前 45s 最近样本（简版）
grep '"event":"dns_stopped_watch"' $E | grep 'recvq=' | sed -n 's/.*"ts":\([0-9]*\).*/\1/p' | while read ts; do
  awk -F'\t' -v t="$ts" 'NR>1 && $1<=t && $1>=t-45 {last=$0} END{print last}' $R
done
```

## 6. 1.95/1.96 更新：直接上游 + 客户端 query tail（见 docs/57/58/61）

- `dns_watch_context` 1.95 起带 `dnslog_tail`：22:00:37/22:03:21 自然 S-hang 的最后 query 为 `config.immersivetranslate.com`、`ai.immersivetranslate.com`；23:30 汇总 5 个 tail 域名：前两者 + `i.ytimg.com`、`ynuf.alipay.com`、`dc.services.visualstudio.com`。
- 直连主上游（绕过 5353）18 样本：base>=200ms=0；msft ge200 6/18 (33.3%)、max 1000ms；google 1/18；youtube 0；ctrl 223 全 0；手动直接查 `config/ai.immersivetranslate.com` 冷查询 331/351ms（223=45–98ms）。
- shang-correlate（45 watch，test window 排除 8 压测）：natural_with_context=28；`rtt_extras_ge200=13/28 (46.4%)`、base=0；direct_ge200=3/5、ctrl=0；force_fb=18 全 shang_burst。
- → 结论由“其它域名慢的迹象”升级为：**主上游 198.19.255.254 对若干客户端域名冷查询选择性慢（数百 ms–1s），one.one.one.one 与 223 对照正常；S-hang 尾部正是这些客户端查询**。仍缺查询级时间戳以证明队列堆积因果；Recv-Q=0 仍待样本。
