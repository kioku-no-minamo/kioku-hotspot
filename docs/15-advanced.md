# 客户端管控 / 端口转发 / 统计 / 备份

> [← 返回 README](../README.md) [← 跨 ROM / 跨设备兼容性](14-portability.md)

---

本文的四个功能**默认全部处于"关闭/无效"状态**，不配置就不产生任何副作用。

## 1. 客户端管控（白名单 / 上限 / 踢人）

### 原理

AP 是**路由模式**（非桥接），客户端帧从 AP 接口进来，因此可以用 iptables 的
`-m mac --mac-source` 精确匹配：

```
AH_CLIENTS 链
  ├ -m mac --mac-source <允许的 MAC> -j RETURN   （每个允许的设备一条）
  └ -j DROP                                      （其余全丢）
挂在 INPUT/FORWARD 的「-i <AP接口>」入口
```

被拒设备仍能关联上，但**拿不到 DHCP、也无法转发** → 实际不可用。
`iw station del`（强制 deauth）在本机不被驱动支持，所以采用"封包 + 不给地址"的方案，更稳且无需驱动配合。

### 命令

```bash
ah clients                                  # 已连设备 + 策略状态（旧视图）
ah clients status                           # 策略细节：模式/上限/白名单内容/封禁列表
ah clients mode on                          # 开白名单：只放行 clients.allow 里的 MAC
ah clients allow AA:BB:CC:DD:EE:FF          # 加入白名单
ah clients deny  AA:BB:CC:DD:EE:FF          # 移出白名单
ah clients max 3                            # 最多 3 台，超出后新设备被拒（0=不限）
ah clients kick AA:BB:CC:DD:EE:FF 300       # 临时封禁 5 分钟
ah clients unkick AA:BB:CC:DD:EE:FF         # 立即解封
```

白名单文件：`clients.allow`（模块目录，一行一个 MAC，`#` 注释）。

### 注意

- 允许列表 = **已连接设备 ∩ 白名单**；白名单设备接入后，下一轮（≤30s）自动放行
- `mode` / `max` 会**写回 `config.conf`**，重启后仍生效
- 关掉 `mode` 且 `max 0` 且无封禁 → 链会被自动删除，回到完全放行

## 2. 端口转发

### 用途

让热点里的设备通过手机的某个端口访问内网另一台设备，例如：
`192.168.1.1:8080` → 电脑的 `192.168.1.2:80`。

### 配置

规则文件 `portfwd.conf`（模块目录）：

```
tcp:8080>192.168.1.2:80
udp:5353>192.168.1.2:53
```

### 命令

```bash
ah portfwd list                                  # 规则 + 实际生效的 DNAT 项
ah portfwd add tcp 8080 192.168.1.2 80           # 空格写法（推荐）
ah portfwd add 'tcp:8080>192.168.1.2:80'         # 单参数写法（必须加引号）
ah portfwd del 1                                 # 删除第 1 条
ah portfwd clear                                 # 清空全部转发
```

> 少了引号会被 shell 把 `>` 当成重定向吃掉，所以推荐空格写法。

### 原理

```
iptables -t nat PREROUTING -i wlan2 -p tcp --dport 8080 -j DNAT --to-destination 192.168.1.2:80
iptables -I FORWARD 1 -i wlan2 -o wlan2 -p tcp -d 192.168.1.2 --dport 80 -j ACCEPT
```

第二条是必需的：`tetherctrl_FORWARD` 末尾有 DROP，wlan2→wlan2 的同口转发需要显式放行。

实际下发过的规则会记录在 `/data/local/tmp/ah_portfwd.applied`，**删除时按记录清理**，
改配置或热点重启都不会残留。

## 3. 使用统计

```bash
ah stats            # 最近 7 天
ah stats 30         # 最近 30 天
```

输出示例：

```
日期         开启时长   会话 客户端峰  耗电mAh 最高温
2026-11-29      0h01m      1        0     28.0  36.1℃
```

数据文件：`/data/local/tmp/ah_stats/YYYY-MM-DD.tsv`（字段：秒数 会话 峰值 mAh 最高温）。

| 指标 | 来源与算法 |
| :--- | :--- |
| 开启时长 | 每轮累加实际间隔（≤300s，避免休眠后跳变） |
| 会话数 | 热点 off→on 的次数 |
| 客户端峰值 | 当天同时在线设备数最大值 |
| 耗电 mAh | `dumpsys battery` 的 `Charge counter` 下降量（单次 >20mAh 视为异常读数并跳过） |
| 最高温 | 当天 `skin` 温度峰值 |

清空：`ah stats reset`（或 `sh tools/stats.sh reset`）。

## 4. 一键备份 / 恢复

```bash
ah backup                       # 备份到 /data/local/tmp/ah_backup_<时间>.tar.gz
ah backup /sdcard/Download/x.tar.gz
ah backup list                  # 列出已有备份
ah restore <备份文件>            # 恢复（恢复前会自动另存当前配置）
ah restart                      # 恢复后重启守护生效
```

包含文件：`config.conf`、`clients.allow`、`portfwd.conf`、`module.prop`，以及 `MANIFEST.txt`（时间/版本/清单）。

安全设计：

- 备份文件权限 `600`
- 恢复时**只接受上述白名单文件名**，压缩包里的其它路径一律忽略
- 恢复前把现有配置拷到 `/data/local/tmp/ah_restore_before_<时间>/`

> ⚠ 备份包含**精确坐标与热点密码**，请勿外发；`.gitignore` 已排除 `*.tar.gz`? （未排除，若要把备份放仓库目录请先加规则）

## 与守护的集成

| 时机 | 动作 |
| :--- | :--- |
| 每轮循环（热点在跑） | `clients apply`、`portfwd apply`（幂等，规则不变则不动） |
| 热点关闭 | `clients clear`、`portfwd clear` |
| 每轮 | `stats tick` |
| 强制模式分支 | 同上（同样保证策略与统计生效） |

## 排障

| 现象 | 检查 |
| :--- | :--- |
| 白名单开了但设备还是能用 | `iptables -S AH_CLIENTS` 是否有该 MAC 的 RETURN；`ah clients status` 看是否"已连接" |
| 设了上限但没生效 | 上限只影响**新接入**设备；已连接的老设备要等它们断开重连 |
| 端口转发不生效 | `ah portfwd list` 看 nat 规则是否下发；目标设备是否允许该来源；`iptables -S FORWARD \| grep <目标IP>` |
| 统计数字不动 | `grep STATS_ENABLE config.conf` 是否为 1；`ls /data/local/tmp/ah_stats/` |
