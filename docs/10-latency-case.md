# Wi-Fi 延迟尖刺排查记录：AX211 笔记本 × Android 手机热点

> [← 返回 README](../README.md) [← 快速自检表](09-checklist.md) [网络延迟 · 指纹手册 →](11-latency-fingerprints.md)

> 问题：电脑通过手机热点上网，网页"时快时慢"；ping 热点网关（192.168.1.1）小包稳定 2~3ms，1400 字节大包随机出现 78~152ms 尖刺，约 28% 的包被拖慢 20ms 以上。
>
> 结论：**根因是 Windows WLAN AutoConfig 的后台扫描**。笔记本网卡周期性离信道扫描导致流量被缓冲，与手机热点、信号、信道、驱动省电均无关。
>
> 修复：`netsh wlan set autoconfig enabled=no interface="WLAN"` 后，300 包长测 p90 从 100ms 降到 6ms、平均 3.86ms。
>
> 环境：手机 OnePlus PLZ110（Android 16 / KernelSU / WCN786x 芯片）；笔记本 Intel AX211（驱动 24.40.0.4）；连接方式为手机 5GHz 热点。

---

## 1. 问题现象

| 测试 | 结果 |
|---|---|
| ping 192.168.1.1（32 字节） | 稳定 2~3ms，0 丢包 |
| ping 192.168.1.1（1400 字节） | 2~5ms 的"好包"中随机插入 78/97/112ms 尖刺，成簇出现 |
| 300 包采样 | p50 4.1ms、p90 70ms、p99 121ms、max 152ms；>20ms 占 28%，>50ms 占 15.7% |
| 外网（223.5.5.5 / baidu） | 通，但延迟沿上游一起抖 |

典型逐包形态（注意尖刺成簇）：

```
2.9 3.9 2.6 49.0 72.8 97.0 4.5 2.8 2.5 32.8 ... 115 ... 2.4 2.6 3.7
```

## 2. 排查时间线

### 阶段一：怀疑 Wi-Fi 信号/信道（笔记本侧观察）

- `netsh wlan show interfaces`：RSSI −21dBm、802.11ax、协商 961/1081Mbps —— **信号完美，排除**。
- 邻居扫描：157 信道有同频校园 AP（−80dBm）、153 有邻频 AP（−73dBm），40/80MHz 下 OBSS 压力大 —— 一度怀疑空口重传。

### 阶段二：Intel 网卡省电设置（无效）

修改 AX211 高级属性（MIMO 节能模式→无 SMPS、U-APSD→禁用、漫游主动性→最低）并复测：**无改善**。后经验证这些设置与该问题无关。

### 阶段三：确认连接的是手机热点，转入手机侧排查

用户澄清 `192.168.1.1` 是**手机热点**的网关（自定义别名地址），不是路由器。手机侧（Termux + su）排查：

| 检查项 | 结果 | 结论 |
|---|---|---|
| CPU 负载 | load 10（8 核） | **假警报**：D 状态全是内核线程（zram_comp 等），idle 348%，实际不忙 |
| 芯片温度 | 一度误读 95°C | **假警报**：`sort | tail` 取到了 `cpu-hw-trip-0` 跳闸阈值常量（固定 95000），真实芯片 50~55°C |
| 内存 | 15.1G 用 14.7G，swap 5.6G | 后台 App 多（B站 636MB、QQ、支付宝、微信），但不是延迟主因 |
| 空口重传率 | 100 包仅 2.5% 重传 | **排除空口重传**（延迟照旧，重传却很少） |
| 蓝牙 | 开启但无连接设备 | 排除蓝牙共存（未实测关闭，后按低优先放弃） |
| TWT | `config_wifiSoftapHeTwtSupported = false` | **排除 TWT**（该设备 SoftAP 不支持） |
| 无线充电 | Wireless powered，功率 0.58~7.36W 波动 | 排除（Qi 为百 kHz 磁场，与 5GHz 无关） |
| 后台 Wi-Fi 扫描 | 关闭 `wifi_scan_always_enabled` | 无改善，排除手机侧扫描 |

### 阶段四：热点模块改动（信道/带宽，非根因但有价值）

发现本模块（auto_hotspot）通过 TetheringManager 开热点时**未指定信道/带宽**，固件 ACS 自动选了 **157 信道 + 80MHz**，恰好压在同频校园 AP 上。

- `config.conf` 新增：`HOTSPOT_CHANNEL_FREQ=5745`（ch149，环境最干净）、`HOTSPOT_CHANNEL_WIDTH=20`
- `daemon.sh` 新增 `apply_forced_channel()`：开热点前强制信道，主循环幂等刷新（实测对运行中热点无副作用），关热点时清除强制

改后实测：信道 149/20MHz，发射功率 21→23dBm，重传率降到 2.5~4.2%。**但 100ms 尖刺依旧** —— 信道不是根因。

### 阶段五：决定性实验（找到指纹）

1. **手机 ping 自己（192.168.1.1 = 自身别名）0.26ms** —— 曾误判为"手机侧无问题"的证据，实际上该路径走本地协议栈、**不过空口**，属无效测试。⚠️ 教训记入第 5 节。
2. **踢下线重连实验**（`iw dev wlan2 station del <mac>` 强制重关联）：

| 时刻 | avg | max |
|---|---|---|
| 重连后 7 秒 | **3.92ms** | 15.9 |
| +60 秒 | 30.8ms | 111.5 |
| +120 秒 | 18.2ms | 80.5 |

   **"重连后短暂干净 → 1~2 分钟内恶化"** —— 这就是 STA 侧状态问题的指纹。
3. 用户笔记本侧复现：重连后**前 5 个包 2ms，第 6 包起突然恶化**（约 5~10 秒干净窗口）。
4. **RTT 尖刺 × STA 空闲时间关联实验**：逐毫秒采样发现，每个 100ms+ 尖刺都伴随 STA "静默"（AP 收不到它的任何帧）100~300ms，静默结束后 RTT 恢复 —— **笔记本周期性离信道**。

### 阶段六：锁定根因并修复

- 网络检索确认 Intel AX211 存在著名的"ping 尖刺"问题（Intel 社区多帖），已知缓解手段包括关闭 WLAN 自动配置。
- 用户执行 `netsh wlan set autoconfig enabled=no interface="WLAN"`：

| 指标 | 修复前 | 修复后 |
|---|---|---|
| 60 包短测 | avg 22~31ms / max 115ms | **avg 2ms / max 24ms** |
| 300 包长测 | p90 100ms / 28%>20ms | **p90 6ms / 0.69%>20ms / avg 3.86ms** |

## 3. 根因解释

Windows 的 WLAN AutoConfig 会周期性做后台 Wi-Fi 扫描（探测其他 AP）。每次扫描让网卡**离开当前信道 100~300ms**，期间进出流量被缓冲，恢复后一口气放行。表现为：

- 成簇的 100ms+ 尖刺（一次扫描 = 一簇）
- 与流量密度无关（10ms 超密集打也照抖）
- 与包大小无关（64B 也抖）
- 重连后前 5~10 秒干净（刚关联完，首次扫描还没开始）
- 关掉自动配置后尖刺清零

## 4. 修复与长期方案

**核心命令（管理员 PowerShell）：**

```powershell
netsh wlan set autoconfig enabled=no interface="WLAN"   # 关闭后台扫描（修复）
netsh wlan set autoconfig enabled=yes interface="WLAN"  # 需要手动连接 Wi-Fi 时先恢复
```

**副作用与对策：** 自动配置关闭后 Windows 不会自动连接/重连 Wi-Fi。可创建登录计划任务：启用自动配置 → 等 20 秒（完成连接）→ 再禁用：

```powershell
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument '-NoProfile -WindowStyle Hidden -Command "netsh wlan set autoconfig enabled=yes interface=WLAN; Start-Sleep 20; netsh wlan set autoconfig enabled=no interface=WLAN"'
$trigger = New-ScheduledTaskTrigger -AtLogOn
Register-ScheduledTask -TaskName "WLAN-AutoConnect-Then-Off" -Action $action -Trigger $trigger -RunLevel Highest
```

前提：热点必须是唯一"自动连接"的网络（管理已知网络里关掉其他网络的自动连接）。

## 5. 经验总结（下次快速定位）

**这个指纹记住：** "重连后几秒干净，随后 1~2 分钟内恶化，尖刺成簇、与流量密度和包大小无关" → 优先怀疑 **STA 侧周期性离信道（后台扫描）或省电协议**，而不是 AP/空口。

**避免的坑：**

1. 手机热点里 `192.168.1.1` 是 AP 自身地址，**手机 ping 它走本地栈，测不到空口**；应 ping 客户端实际 IP（如 DHCP 分配的 10.x.x.x）。
2. Android `load average` 会把 D 状态内核线程算进去，高 load 不代表 CPU 真忙，看 `%idle` 才准。
3. 读温度时排除 `*-trip-*` 常量区，否则可能把阈值（95000 = 95°C）当成实时温度。
4. `iw station dump` 的 `tx retries` 正常（<5%）但 RTT 仍抖 → 延迟不在空口传输，往协议栈上层或客户端行为查。
5. 手机上 `hostapd_cli` 在本固件连接 ctrl socket 后无响应（命令超时），该路径不可用。
6. 改 Intel 网卡高级设置后**必须断网重连**才生效，且即使生效也未必对症 —— 先验证再信仰。

**快速排查命令索引：**

```bash
# 手机侧（Termux + su）
iw dev wlan2 info                      # 当前信道/带宽
iw dev wlan2 station dump              # 客户端速率/重传/信号/连接时长
iw dev wlan2 station del <client-mac>  # 强制客户端重连（实验用）
cmd wifi force-softap-channel enabled 5745 -w 20   # 强制热点信道/带宽
cmd wifi force-softap-channel disabled              # 恢复自动
ping -c 30 -s 1400 -i 0.2 <client-ip> # 真实空口测试（注意目标必须是对端 IP）
```

```powershell
# Windows 侧
netsh wlan show interfaces             # 信号/信道/速率
netsh wlan set autoconfig enabled=no interface="WLAN"  # 关后台扫描
ping 192.168.1.1 -l 1400 -n 300        # 长测验证
Get-NetAdapter -Name "WLAN" | fl DriverVersion   # 查驱动版本
```

## 6. 本模块顺带改动记录

- `config.conf`：新增 `HOTSPOT_CHANNEL_FREQ=5745`、`HOTSPOT_CHANNEL_WIDTH=20`（避免 ACS 自动选到同频干扰信道）
- `daemon.sh`：新增 `apply_forced_channel()`（enable_hotspot 前调用 + 主循环幂等调用 + disable 时清理）
- 备份：`config.conf.bak.11182330`、`daemon.sh.bak.11182330`
- 其余模块逻辑未动；这些改动对本次问题非必需，但作为环境优化保留。

---

*排查日期：2026-11-18 晚。最终验证：300 包 0 丢包，avg 3.86ms，p99 19ms。*
