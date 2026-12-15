# VIP 固定入口（1.66，默认关闭）

## 目标

- 手机固定 `192.168.1.1`（已有别名）；
- PC 用固定入口 `192.168.1.2`，但 PC 自身仍走 DHCP，不依赖静态别名；
- 未来客户端按 MAC 获得固定访问入口（VIP），客户端自身仍由 DHCP 分配地址。

## 默认关闭

```ini
VIP_FORWARD=0
VIP_ADDR=192.168.1.2
VIP_PC_MAC=
VIP_MAP=
```

`VIP_FORWARD=0` 时：

- 不加 VIP 地址；
- 不写任何 iptables 规则；
- 不改 `192.168.1.1`、DNS、20450、tunshare；
- 对现有稳定链路没有运行时影响。

## 开启后的规则

每个 VIP（如 `192.168.1.2`）映射到目标 MAC 当前的 DHCP 地址：

```text
手机/其他客户端 → VIP
  nat PREROUTING/OUTPUT DNAT → 目标 DHCP IP
  nat POSTROUTING SNAT → VIP（仅 conntrack DNAT 连接）
```

目标 IP 由：

1. `ip neigh` 按 MAC 查；
2. ARP 过期时退回 `dumpsys tethering` 的 DHCP lease。

找不到目标 MAC 时**不安装这个 VIP**，避免 `.2` 变成黑洞。

## PC 固定入口

```ini
VIP_FORWARD=1
VIP_ADDR=192.168.1.2
VIP_PC_MAC=aa:bb:cc:dd:ee:ff
```

- PC 不需要静态 IP；
- 局域网和手机访问 `192.168.1.2` 会转给 PC 当前地址；
- PC 自己访问 `.2` 被排除，避免 hairpin 回环；PC 本机应用请用 `127.0.0.1`。

目标在**所有共享接口**（AP 的 wlan2 + USB 的 rndis0/usb0…）里按 MAC 找——**与 `VPN_SHARE_USB` 无关**：VIP 是本地入口，即使 VPN 共享只开了 AP，USB 上的目标同样能找到并加 VIP 规则。
Wi-Fi 与 USB 网络共享的网卡 MAC 不同 → `VIP_PC_MAC` 可写多个，逗号分隔：
`VIP_PC_MAC=80:13:16:8d:e3:b6,4a:45:1f:f3:01:a0`（前一个 Wi-Fi，后一个 USB RNDIS）。

## MAC → VIP（未来固定入口）

```ini
VIP_MAP=aa:bb:cc:dd:ee:ff=192.168.1.3,11:22:33:44:55:66=192.168.1.4
```

这是**固定访问入口**，不是 DHCP 静态租约：

- 客户端自身 IP 仍是 DHCP；
- 任何设备访问 VIP 都会转到该 MAC 当前 IP；
- MAC 变化/IP 续租时自动重新解析。

## 真正的 DHCP 静态租约

Android 16 的 DHCP 是 `networkstack` 的 Java `IpServer`，没有静态租约 API，
67 端口由它持有。要真正按 MAC 分配固定 DHCP IP，需要接管/替换系统 DHCP，
会与系统 Tethering 冲突，风险高，不在 1.66 范围。

## 稳定性边界

- 默认关闭时零规则；
- 开启后只匹配 VIP，`.1` 和正常客户端流量不受影响；
- PC 掉线只影响对应 VIP，不影响 `.1`；
- PC 换 IP 的瞬间旧连接可能断，新连接自动恢复；
- 手机自身访问 VIP 走 OUTPUT DNAT，PC 访问 VIP 被排除；
- 需要 PC 服务监听 `0.0.0.0` 或当前 DHCP 地址，不能只监听旧的 `.2`。

## 1.67 保护\n\n- 如果 VIP 地址等于目标 MAC 当前 IP（例如 PC 仍是静态 192.168.1.2），工具跳过该映射，避免手机和 PC 同时占用同一地址。\n- 启用 VIP 前，目标客户端必须处于 DHCP 地址（不能自身已占用 VIP）。\n
## 1.68 WebUI：在线设备详情\n\n- 设备页的在线客户端可点击，展开基本信息、详细信息、统计信息。\n- 详情页可直接填写 VIP，保存后写入 VIP_MAP=MAC=VIP 并自动开启 VIP_FORWARD=1；移除会删除该 MAC 的映射。\n- 数据来自 iw station dump（信号/速率/字节/包/重试/连接时间）和 ip neigh（IP）。\n
## 1.69 稳定性修正\n\n- 删除 Status 页 ctrlCards 里的重复客户端块；客户端列表只用 md-list/md-list-item（M3）。\n- 修复 USB（rndis0）先占用 192.168.1.1 时，AP wlan2 的别名被 lias_conflict 跳过：AP 出现后把别名迁回 wlan2，USB-only 才留在 USB。\n- orceap off/on 可重建 SoftAP/DHCP（本次现场恢复：wlan2:67 与 lease 10.169.114.207 恢复）。\n
## 1.70 M3 详情\n\n- 客户端在线列表与详情都改用 M3 md-outlined-card + md-list/md-list-item；详情字段不再用自定义键值行。\n
## 1.72 定位缓存\n\n- GetLoc 对 12 小时内的缓存坐标立即返回，不再阻塞等待新定位；daemon/API 不再因 12 秒超时误报 location unavailable。\n- pi loc 会把结果写回 /data/local/tmp/auto_hotspot.lastfix，并在日志写 ✓ location manual ...，状态页条件恢复。\n