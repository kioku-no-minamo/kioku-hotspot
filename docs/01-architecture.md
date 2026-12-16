# 工作原理与目录结构

> [← 返回 README](../README.md) [配置与判定逻辑 →](02-config.md)
>
> **2026-12-17 整改提示**：网络策略只剩一个写入者 `tools/netctl.sh`；状态在 `/data/local/tmp/ah_state/*.json`；
> 进程监督是 `tools/supervisor.sh` 单层。本文的 20450/规则/状态文件/guard 描述是整改前结构，**以 [28](28-net-policy-ownership.md) 为准**。

---

## 1. 工作原理

```
service.sh（开机后 20s 执行）
   │  1. 生成 /data/local/tmp/getloc.dex（从模块目录复制）
   │  2. 从 system_server 复制 BOOTCLASSPATH 等环境变量
   │  3. 生成 /data/local/tmp/getloc.sh 运行器
   └─ exec daemon.sh
          │
          └─ 每 POLL_INTERVAL 秒循环一次：
               ├─ check_charging 充电状态 / 电量
               ├─ check_temp   电池 + 机身（skin）温度
               ├─ check_geo    调用 GetLoc.dex 取坐标，算球面距离
               │
               ├─ 全部通过 && 热点关闭        → TetheringManager 开启热点，写状态标记
               ├─ 全部通过 && 热点已开(本模块) → 保持
               ├─ 条件失败 && 热点已开(本模块) → 关闭热点，删标记
               ├─ 条件失败 && 热点已开(手动)   → 完全不干预
               └─ 热点在时每轮还会：别名地址 / 强制信道 / SSH 放行 / VPN 共享
```

---

## 2. 目录结构

```
/data/adb/modules/auto_hotspot/
├── module.prop          模块信息
├── service.sh           开机入口：准备运行环境并启动守护
├── daemon.sh            主循环（判定 + 开关热点）
├── vpnshare.sh          热点流量走 VPN（规则下发/撤销/状态）
├── config.conf          配置
├── config.conf.example  配置模板（公开仓库用）
├── README.md            本文件
├── tools/
│   ├── restart.sh       重启守护（TERM→3s→kill -9→起新实例）
│   ├── killdaemon.sh    精确杀掉所有守护实例
│   ├── status.sh        一眼看状态（实例/电池/热点/定位/日志）
│   ├── smoke.sh         部署前后的冒烟测试（语法/文件/配置 + 运行时一致性）
│   └── vpn.sh           热点走 VPN 的命令行入口
├── getloc/
│   └── classes.dex      定位组件（app_process 加载）
└── tether/
    └── classes.dex      热点启停组件（TetheringManager，app_process 加载）
```

运行时生成（重启会重建）：

```
/data/local/tmp/getloc.dex        定位 dex 副本（uid 1000 需可读）
/data/local/tmp/getloc_env.sh     ART 运行所需环境变量
/data/local/tmp/getloc.sh         定位运行器
/data/local/tmp/auto_hotspot.log  运行日志
/data/local/tmp/auto_hotspot.owned 状态标记（存在=热点由模块开启）
/data/local/tmp/auto_hotspot.pid  守护进程 PID
/data/local/tmp/auto_hotspot.vpn   VPN 共享的下发记录（ts|接口|表|DNS|…）
/data/local/tmp/auto_hotspot.vpn.off 存在 = 临时禁止自动共享（重启失效）
```

---
