# 网络延迟问题 · 指纹手册

> [← 返回 README](../README.md) [← Wi-Fi 延迟尖刺排查记录](10-latency-case.md)

> 用途：遇到「网络时快时慢 / 卡顿 / 掉帧」时，**先对指纹，再动手**。
> 每一项都是「现象 → 立即怀疑什么 → 一条命令验证 → 结论」。
> 详细案例见 [`10-latency-case.md`](./10-latency-case.md)。

---

## 0. 三句话总则

1. **先确认你测的是不是真的空口**。测到本地协议栈会给出完美数据，把你带沟里。
2. **先看时序，再看分布**。avg 会骗人，p90/p99 和「尖刺是否成簇」才是证据。
3. **先假设客户端，再怀疑 AP**。AP 侧改信道/功率收效甚微时，八成在 STA。

---

## 1. 高频指纹（按命中率排序）

### F1 ⭐「重连后短暂干净，1~2 分钟内恶化」

**现象**：断开重连后头几个包 2~4ms，几十秒后 avg 涨到 20~30ms，尖刺成簇出现。

**立即怀疑**：**STA 侧周期性离信道**（后台扫描 / 省电协议 / 漫游探测）。不是 AP，不是干扰。

**验证**：
```bash
# 手机侧（AP 端）触发客户端重连，立刻计时长测
iw dev wlan2 station del <client-mac>
ping -c 60 -s 1400 -i 0.2 <client-ip>
```
判定：头 5~10 包干净、随后崩 → 命中。

**定因**：Windows 上基本是 **WLAN AutoConfig 后台扫描**。
```powershell
netsh wlan set autoconfig enabled=no interface="WLAN"
```
300 包长测 p90 应降到个位数。

---

### F2 「尖刺成簇，与流量密度无关，与包大小无关」

**现象**：`2.9 3.9 2.6 49 72.8 97 4.5 2.8` —— 一次抖就是一串，然后秒回。64 字节包也抖。

**立即怀疑**：**射频周期性不可用**（扫描 / 脱网 / 信道切换 / 驱动挂起）。

**排除法**：与流量密度无关 → 不是拥塞或排队；与包大小无关 → 不是 MTU/分片/加密开销。

**结论**：往「射频离场多久、多频繁」查，别查协议栈。

---

### F3 ⭐「测本地地址，数据完美」

**现象**：`ping 192.168.1.1` 0.26ms、0 丢包，于是判断「手机侧没问题」。

**立即怀疑**：**你测的是 AP 自身地址，走本地协议栈，根本不过空口**。

**验证**：
```bash
ip route | grep default          # 确认网关
dhcp-lease-list                  # 或看手机热点客户端列表，拿到真实客户端 IP
ping -c 30 -s 1400 <client-ip>   # 目标必须是「对端设备」，不是本机
```

**教训**：测延迟的**目标必须在对端**。测自己永远是 0.x ms。

---

### F4 「重传率正常（<5%），但 RTT 照样抖」

**现象**：`iw dev wlan2 station dump | grep retries` 很干净，延迟却烂。

**立即怀疑**：**延迟不在空口传输层**。要么射频离场（F1/F2），要么上层（DNS、队列、应用同步）。

**结论**：**空口体检好 ≠ 网络好**。别在这里耗尽时间，转时序分析。

---

### F5 「负载很高但机器其实不忙」

**现象**：`load average: 10.x`（8 核），看着像过载。

**真相**：Android 把 **D 状态内核线程**（`zram_comp`、`kcompactd` 等）算进 load。

**验证**：
```bash
top -b -n1 | head -5     # 看 %idle，>90% 就是假警报
ps -eo stat,comm | grep '^D'   # D 状态里是不是全是内核线程
```

**结论**：看 `%idle`，不看 load average。

---

### F6 「温度显示 95°C」

**现象**：读 thermal 时看到 95000 / 95°C 的稳定值。

**真相**：大概率取到了 **`*-trip-*` 跳闸阈值常量**（`cpu-hw-trip-0` = 95000 恒定不变）。

**验证**：
```bash
for z in /sys/class/thermal/thermal_zone*/; do
  echo "$z $(cat $z/type) $(cat $z/temp)"
done | grep -v trip
```

**结论**：过滤掉 `type` 里含 `trip` 的 zone；温度几乎不变 = 那是常量不是传感器。

---

### F7 「某些特性根本不支持，别浪费时间去关它」

**例子**：
- `config_wifiSoftapHeTwtSupported = false` → 该机 SoftAP **不支持 TWT**，排除
- 蓝牙开启但**无连接设备** → 共存干扰优先级低，实测关闭收益不明
- 无线充电（Qi，百 kHz 磁场）→ 与 5GHz 无耦合，排除

**方法**：动开关之前，**先确认这个特性在这台设备上是否存在**。
```bash
cmd wifi get-features        # 或 dumpsys wifi | grep -i <feature>
```

---

### F8 「改设置后必须重连才生效，而且可能根本不对症」

**现象**：调了 Intel 网卡高级属性（SMPS、U-APSD、漫游主动性），复测无改善。

**教训**：
1. 网卡高级设置改完**必须断网重连**才生效，不重连等于没改。
2. **生效 ≠ 对症**。先验证再信仰，别把配置项当安慰剂。

---

### F9 「信道优化了，尖刺还在」

**现象**：从 ACS 自动的 157/80MHz 强制到 149/20MHz，发射功率 21→23dBm，重传降到 2.5~4.2%，**但 100ms 尖刺依旧**。

**结论**：信道是**环境优化**，不是根因。**能改善 ≠ 是病因**。

**手法**：
```bash
cmd wifi force-softap-channel enabled 5745 -w 20
cmd wifi force-softap-channel disabled
```

---

## 2. 无效 / 危险测试清单

| 测试 | 为什么无效 |
|---|---|
| 手机 ping 自己的热点网关 | 走本地栈，不过空口 |
| 只看 avg 延迟 | 尖刺被平均掉，必须看 p90/p99/max |
| 看 load average 判断 CPU | D 状态内核线程污染 |
| 读 `*-trip-*` 当温度 | 那是跳闸阈值常量 |
| 只测 32 字节小包 | 大包慢而小包快，可能漏掉序列化/缓冲问题 |
| 改完设置不重连就复测 | 设置未生效 |
| 拿「重传率正常」当「网络正常」 | 延迟可以不在传输层 |

---

## 3. 标准排查顺序（照抄即可）

```bash
# ── 1. 建立基线（对端！对端！对端！）
ping -c 60 -s 32   <client-ip>    # 小包
ping -c 60 -s 1400 <client-ip>    # 大包 —— 差别大就有戏

# ── 2. 看时序而不是只看均值
ping -c 300 -s 1400 -i 0.2 <client-ip> | tee ~/lat.log
awk '/time=/{split($7,a,"="); v=a[2]; n++; s+=v; if(v>m)m=v;
     if(v>20)o20++; if(v>50)o50++} END{printf "n=%d avg=%.2f max=%.1f >20=%d >50=%d\n",n,s/n,m,o20,o50}' ~/lat.log

# ── 3. 空口体检
iw dev wlan2 info
iw dev wlan2 station dump        # retries / signal / connected time

# ── 4. 时序指纹实验（决定性）
iw dev wlan2 station del <client-mac>   # 踢下线
# 立刻长测，观察「前几包干净 → 随后恶化」
```

```powershell
# ── Windows 侧
netsh wlan show interfaces
netsh wlan set autoconfig enabled=no interface="WLAN"   # F1 嫌疑优先关
ping 192.168.1.1 -l 1400 -n 300
```

---

## 4. 一句话判词速查

| 你看到 | 你在想什么 |
|---|---|
| 重连后先好后悔 | STA 周期性离信道 / 后台扫描 |
| 尖刺成簇、秒回 | 射频周期性不可用 |
| 小包好、大包烂 | 缓冲 / 序列化 / 速率协商 |
| 重传低、延迟高 | 不在空口传输层 |
| 改信道有效但没治好 | 是环境优化，不是根因 |
| 本机 ping 完美 | 无效测试，立刻换目标 |
| load 高但 %idle 高 | 假警报 |

---

*建立：2026-11-19。首个案例：[`10-latency-case.md`](./10-latency-case.md)（AX211 × Android 热点，根因 = WLAN AutoConfig 后台扫描）。*
