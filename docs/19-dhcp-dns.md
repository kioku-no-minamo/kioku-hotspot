# DHCP option 6 DNS 下发（1.62）

## 目标

热点/USB 客户端通过 DHCP 直接拿到模块的 DNS 地址（默认 `192.168.1.1`），
同时保留 53 端口 DNAT，防止客户端自带静态 DNS 绕过。

## 实现

Android 16 的 tether DNS 由 netd 管理，`ndc tether dns set` 会设置
DHCP option 6 的 forwarder：

```sh
ndc tether dns set 0 192.168.1.1
```

模块在 `tools/dhcpdns.sh` 中做三件事：

1. 热点/USB 接口出现时设置 `DHCP_DNS_ADDR`（默认 `192.168.1.1`）；
2. 每 5 秒重放一次，防止 Tethering 重建后覆盖回 upstream；
3. 关闭/卸载时恢复下发前的 upstream tether DNS。

`daemon.sh`、`stabilityd.sh`、`service.sh` 和 `uninstall.sh` 都已接入。
PC 真机验证：DHCP 租约 DNS = `192.168.1.1`，YouTube/DeepSeek 正常。

## 与 DNAT 的关系

- DHCP option 6：客户端主动把 DNS 指向 `192.168.1.1`；
- 53 DNAT：无论客户端用 DHCP DNS、`223.5.5.5`、`8.8.8.8` 还是静态 DNS，
  都会被 `-i wlan2/rndis0 --dport 53` 改写到本机 DNS 代理。

两层同时存在，DHCP 只是让客户端少走一次改写，DNAT 是绕过兜底。

## 配置

```ini
DHCP_DNS=1
DHCP_DNS_ADDR=192.168.1.1
```

- `DHCP_DNS=0`：恢复系统原 tether DNS；已连接的客户端可能需要重新
  DHCP/重连热点后才会刷新 option 6。
- `DHCP_DNS_ADDR` 必须是客户端可达、且模块 DNS 在监听的地址；
  默认别名 `192.168.1.1`。

## 限制

- 系统 Tethering 重启/DHCP 参数刷新由 Android 控制，模块只能重放，
  不能强制已连接客户端立即续租；
- 关闭后旧租约仍可能保留旧 DNS 到续租为止；
- 如果客户端使用 DoH/DoT 完全绕过 53，DNAT 和 option 6 都无效。

## 1.63 补充\n\n- 5353 只保留一个 dnsmasq：优先保留带 --server=/... 的 netmon 分流实例，杀掉直补旧实例；旧实例可能还指向已断开的 198.19.255.254，导致客户端 DNS 随机超时。\n
## 1.64 补充\n\n- dns_alive / dns5353_alive 不只检查 PID/cmdline，还检查 UDP 5353 是否真的在 listen；dnsmasq 进程活着但没 bind 时会被重启。\n
## 1.65 稳定性收口\n\n- 5353 唯一所有者是 netmon；stabilityd 只请求 netmon 重启，不再直补第二个 5353。\n- 20450/2001 唯一所有者是 tunshare；stabilityd 只写 fail-open 标记，不再直接清规则；tunshare 看到标记后单方面暂停并清规则。\n- DHCP_DNS_EXTRA（默认 223.5.5.5）作为 DHCP 的备用 DNS 一起下发；模块 DNS 挂了客户端还能解析国内站点。\n- 这是 1.63/1.64 重复实例问题的结构性修复，需要重启一次加载新的 stabilityd/tunshare。\n