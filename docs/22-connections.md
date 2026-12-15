# 连接记录与分流规则

> [← 返回 README](../README.md) · [热点中转（sing-box）](16-tunshare.md) · [配置项](02-config.md)

---

## 1. 它是什么

两件相互配套的事：

1. **连接记录**：持续采集「最近若干条连接」（域名 / 目标 IP / 端口 / 协议 / 走的是 VPN 还是直连 / 字节数），在 WebUI 的「连接」页按时间倒序查看；
2. **分流规则**：点一条连接即可用它当模板生成规则，按**域名 / 域名后缀 / 端口 / 协议**匹配，动作是

   | 动作 | sing-box 里的表达 | 效果 |
   | :--- | :--- | :--- |
   | `block` | `{"action":"reject"}` | 拒绝连接（RST，不是超时） |
   | `direct` | `outbound: "cn"`（绑蜂窝网卡） | 绕过 VPN，从蜂窝出 |
   | `vpn` | `outbound: "vpn"` | 强制进隧道 |

「最近的连接」默认只显示前 10 条（`CONN_TOP`），其余折叠：点 `展开全部（N）` 展开、`收起` 折叠；切换「全部 / 仅 VPN / 仅直连」时会自动回到折叠状态，方便直接滚到下面的分流规则。

规则由 sing-box 执行，所以**只在中转（`sb0`）运行时有效**。模块本身不再引入第二个网络写入者。

## 2. 数据从哪来

客户端流量经 `sb0` 进 sing-box，所以 sing-box 的 **Clash API**（`127.0.0.1:9090/connections`）能给出比 `conntrack` 更完整的信息：**嗅探到的域名**、精确端口、协议、出口（`chains`）、双向字节和连接起始时间。短连接也不会像 30 秒轮询 `conntrack` 那样漏掉。

采集器 `tools/connlog.sh`：

- 每 `CONN_LOG_INTERVAL` 秒拉一次（默认 3 秒），**只在 `sb0` 存在时才拉**，不中转就完全空转；
- 用**一个 awk 进程**把整段 JSON 解析成 TSV（不在每条连接上起 sed）；
- 合并进环形库 `/data/local/tmp/ah_conn/conns.tsv`，同 id 保留最新，按 `start` 倒序，只留 `CONN_KEEP` 条（默认 300）；
- 由 daemon 的 `connlog_guard()` 看护（和 stabilityd 一样，掉了会拉起）。

`conns.tsv` 列：

```
id  start_iso  last_epoch  src_ip  src_port  host  dst_ip  dport  proto  chain  rule  up  down
```

WebUI 据此显示 `open`（8 秒内有更新）/ `closed`。

## 3. 规则怎么存、怎么生效

规则存在 `<模块目录>/rules.tsv`（**升级时保留**，见 `customize.sh` 的 `PRESERVE`），一行一条：

```
id  enabled  action  domain  suffix  port  proto  note
```

- `port` 支持单值或逗号列表（最多 5 个，如 `443,8443`）；
- 空字段 = 不限制；多个字段同时填 = **与**关系；
- `proto` 只有 `tcp` / `udp`；**没有匹配条件的规则不会被写入**（否则会命中一切）。

`tunshare` 每次渲染 sing-box 配置时调用 `tools/rules.sh json <蜂窝网卡>` 把 `rules.tsv` 变成 route 规则，顺序是：

```
sniff → 用户规则（按创建先后） → 内置/手写直连域名(cn) → final vpn
```

所以用户的 `block` 会**先于**直连域名库命中，用户也可以用 `vpn` 把一个本来直连的域名拉回隧道。

改动 `rules.tsv` 后，tunshare 在 2 秒内发现配置变化并**重启 sing-box**（约 10–15 秒），期间客户端短暂断流——这是当前实现的代价（sing-box 支持热重载配置，后续可以改成不重启）。

**没有蜂窝网卡时 `direct` 规则无法表达**，`rules.sh json` 会跳过它们，其余规则照常；WebUI 在表单里也写了这句提示。

## 4. 配置项

| 键 | 默认 | 说明 |
| :--- | :--- | :--- |
| `CONN_LOG` | `1` | 是否采集连接记录；`0` = 完全关闭 |
| `CONN_LOG_INTERVAL` | `3` | 采集间隔（秒），只在 `sb0` 存在时才拉 |
| `CONN_KEEP` | `300` | 保留最近多少条 |

## 5. API（`webroot/api.sh`）

| 命令 | 说明 |
| :--- | :--- |
| `conn [N]` | 最近 N 条连接（TSV，倒序） |
| `connclear` | 清空连接记录 |
| `rules` | 规则列表（TSV） |
| `ruleadd <action> <domain> <suffix> <port> <proto> <note>` | 新增规则，成功输出 id |
| `ruledel <id>` / `ruletoggle <id>` | 删除 / 启停 |

WebUI 调用时每个参数都是**独立 argv 并经 POSIX 单引号转义**（见 `webui/src/api.js`），不会再拼进 root shell。

## 6. 验证方法

真机（规则生效）：

```sh
# 1) 加一条拦截规则
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh ruleadd block example.com "" "" "" test'
# 2) 等 15~20 秒（tunshare 重渲染 + sing-box 重启），从热点里的电脑访问
curl -s -o /dev/null -w '%{http_code}\n' http://example.com/     # 期望 000 / Empty reply
curl -s -o /dev/null -w '%{http_code}\n' http://www.bing.com/    # 期望 200
# 3) 删除规则后恢复
```

连接记录：

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/connlog.sh status'
su -c 'sh /data/adb/modules/auto_hotspot/webroot/api.sh conn 5'
```

## 7. 已知边界

- **只在中转运行时有效**：没有 VPN / 没有 `sb0` 时 sing-box 不在，规则不会执行（连接记录也没有数据源）。要做「没有 VPN 也能拦」，得另写 iptables 层，本次没做。
- **`direct` 依赖蜂窝网卡**：只有 Wi-Fi 上网、没有可用的 `rmnet*`/`ccmni*`/`wwan*` 时该规则被跳过。
- **改规则会重启 sing-box**：客户端有约 10–15 秒断流。后续可改用 Clash API 的热重载。
- **协议匹配只有 tcp/udp**：sing-box 还支持按嗅探到的应用协议（`protocol: tls/http/quic`）匹配，`sing-box check` 已验证可用，但 UI 暂未暴露。
- **连接记录是采样**：3 秒一轮，极短的连接（<1 秒且落在两轮之间）仍可能漏；要更全只能缩短间隔或改用事件式采集。
- **数据是明文 TSV**：`conns.tsv` 里有访问过的域名，和日志一样属于隐私数据，分享前清空。
