# 17. 代理应用保活（1.53）

默认**关闭**。开启时必须手动填写一个已安装的代理应用包名；模块只做低风险的系统
豁免，不会自动禁用任何厂商清后台服务。

## 17.1 配置

```ini
PROXY_KEEPALIVE=0          # 1 = 开启
PROXY_PKG=""               # 开启时必填，例如 com.astrill.astrillvpn
PROXY_RESTART=0            # 1 = 进程消失后尝试 monkey 拉起（默认关）
```

WebUI：**配置 → 代理应用保活**。开启但包名为空/格式不对时保存会被拦下；
包名不存在或不是代理应用时，守护会拒绝并在 `auto_hotspot.log` 里写原因。

## 17.2 实际做了什么

开启后，`tools/proxy_keepalive.sh` 每 5 秒检查一次：

1. `dumpsys deviceidle whitelist +<pkg>`（Doze 白名单；已存在则不动）
2. `cmd appops set <pkg> RUN_ANY_IN_BACKGROUND allow`
3. `cmd appops set <pkg> WAKE_LOCK allow`
4. 把该包所有进程的 `/proc/<pid>/oom_score_adj` 降到 `-700`
5. 每 60 秒复核白名单/AppOps，被系统改回去会补上
6. 模块 daemon 自己设 `oom_score_adj=-900`，降低被 LMK/清理先挑中的概率

关闭或进程退出时，只还原**模块自己改过**的项：

- 白名单原本不在 → 删除；原本就在（例如 Astrill 自己申请过）→ 保留；
- AppOps 记录修改前的值并还原。

`oom_score_adj` 不回写：系统本来就会按进程状态不断调整，强行回写没有意义。

## 17.3 自动拉起（单独开关，默认关）

`PROXY_RESTART=1` 时，进程消失约 10 秒后执行：

```sh
monkey -p <pkg> -c android.intent.category.LAUNCHER 1
```

限制：

- 需要应用有 launcher activity；
- 可能弹出应用界面；
- 不保证 VPN 自动重连，重连仍取决于应用自身设置；
- 60 秒退避，避免反复拉起。

更推荐在代理应用内开启 **Auto-start / Start on boot** 和
**Reconnect on disconnect**，模块只负责别让系统过早杀掉它。

### VPN 数据面假死时重启

```ini
PROXY_RESTART_ON_STALE=1
PROXY_PKG="com.astrill.astrillvpn"
```

只在 `tun0` 仍在、但稳定性探测连续失败（数据面假死）时触发：

1. `am force-stop <pkg>`；
2. 1 秒后 `monkey` 拉起主界面；
3. 120 秒退避；
4. 事件写入 `/data/local/tmp/stability.events`，WebUI「稳定性」卡可见。

默认关闭。VPN 是你主动关闭（`tun0` 消失）时不会触发；重启后能否自动重连仍取决于
应用自身的 Auto-start / Reconnect 设置。

## 17.4 厂商后台限制：只给指引，不自动禁用

模块**不会** `pm disable` `com.oplus.battery`、`oppoguardelf` 这类服务——它们牵连
通知、网络、充电、OTA，且不同 ROM 差异很大。

### ColorOS / OPPO / OnePlus

1. 设置 → 应用 → 应用管理 → 代理应用：
   - 允许**自启动**
   - 允许**关联启动**（如有）
   - 电池 → **允许后台活动** / **不优化**
2. 设置 → 电池 → 更多设置 → 睡眠待机优化：关闭，或把代理应用设为不优化；
3. 最近任务里给代理应用**加锁**（如果有锁图标）；
4. 代理应用内：打开 Auto-start、Reconnect on disconnect。

### 小米 / HyperOS

应用信息 → 省电策略 → **无限制**；自启动 → 允许；最近任务加锁。

### 华为 / HarmonyOS

应用启动管理 → 关闭自动管理 → 允许自启动/关联启动/后台活动。

### 代理应用自身

- **Astrill**：Settings → 连接选项里的 Reconnect on disconnect / Auto-start；
- **Clash / sing-box / v2rayNG**：Auto-start、Reconnect、Always-on VPN（如支持）。

## 17.5 查看状态 / 停止

```sh
sh /data/adb/modules/auto_hotspot/tools/proxy_keepalive.sh status
sh /data/adb/modules/auto_hotspot/tools/proxy_keepalive.sh stop
```

`status` 输出：

```
on=1
pkg=com.astrill.astrillvpn
restart=0
pids=13717 13783
pid=13717
adj=-700
whitelist=1
applied=1
state=running        # running / missing / invalid / off
```

日志：

```sh
grep proxyka /data/local/tmp/auto_hotspot.log
```

## 17.6 已知边界

- 不能阻止 `force-stop`、用户手动“强行停止”、厂商清理服务直接杀进程；
- 低 `oom_score_adj` 只影响 LMK，不是免死金牌；
- 会略微增加待机耗电，默认关闭；
- 只支持一个包名；需要多个请分别使用，不建议把系统关键包填进来。
