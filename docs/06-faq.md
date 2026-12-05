# 常见问题 / 隐私 / 兼容性

> [← 返回 README](../README.md) [← 重新编译组件](05-build.md) [排障手册（实战案例） →](07-troubleshooting.md)

---

## 9. 排障

| 现象 | 原因 | 处理 |
| :--- | :--- | :--- |
| 日志里 `位置不可用: NONE` | 无定位缓存且没有 App 正在定位 | 打开地图 App 定位一次；或确认位置开关已开 |
| `位置不可用: ERR:...` | dex 执行异常 | 手动跑 `su 1000 -c /data/local/tmp/getloc.sh` 看完整报错 |
| `Aborted` + `ClassNotFoundException` | dex 路径 uid 1000 不可读 | 确认 `/data/local/tmp/getloc.dex` 为 0644 |
| `Aborted` + `BOOTCLASSPATH ... must not be empty` | 环境变量缺失 | 重新执行 `service.sh` 生成 `getloc_env.sh` |
| `invalid package "android" for uid 0` | 用了 root 运行 | 改用 `su 1000 -c` |
| 热点开不起来，`tether error: 18` | 热点已在运行（重复请求） | 正常现象，模块会先判断 `is_hotspot_on` |
| 温度判定一直失败 | 把 `cpu-hw-trip` 当成了实时温度 | 已排除 `*trip*`，若自定义请保留此规则 |
| 反复开关热点 | 温度/功率在阈值附近抖动 | 调大 `MAX_SKIN_TEMP_C` 或 `MIN_CHARGE_POWER_W` |
| 电脑上的火绒/360 弹「发现网关欺骗」 | Android 的 SoftAP 默认每次开热点换一张随机 MAC，而别名 `192.168.1.1` 钉在这张脸上 | 不是攻击，是误报。`PHONE_AP_MAC_STABLE=1`（默认）+ 重启一次，或在 PC 端把该网卡加白。见 [11.16](07-troubleshooting.md) |

---

## 9.5 隐私提醒

`config.conf` 含有**精确到小数点后 8 位的位置**（约毫米级）和**热点密码**：

- 仓库里只提交 `config.conf.example`（坐标 `0.0`、密码 `CHANGE_ME`），`.gitignore` 已排除 `config.conf`
- 分享排障日志前，先删掉 `geofence ...` 那行和 `✓ location ...` 坐标行
- 本 README 中所有坐标/密码均为占位符

## 10. 兼容性说明

- 需要支持 `service.sh` 的 root 方案（KernelSU / Magisk）
- 依赖系统命令：`cmd wifi start-softap` / `cmd wifi stop-softap`（本机 Android 16 实测可用；该子命令在较老 Android 上可能不存在，需先用 `cmd wifi help` 确认）
- 依赖 `dumpsys battery`、`dumpsys thermalservice`
- 热点接口检测规则：任意 `wlanN`(N≥1) / `apN` / `softapN` 处于 UP 状态即视为热点开启
- 已在 OnePlus 15T / Android 16 验证；其他 ColorOS 机型大概率可用，AOSP 类 ROM 的 `thermalservice` 字段名可能不同

---

---
