# BLE 信标（位置条件的 OR 分支）

> [← 返回 README](../README.md) · [配置项](02-config.md) · [故障排查](07-troubleshooting.md)

---

## 1. 它是什么

给「位置」条件加一个和地理围栏**并列**的判据：**围栏内 OR 信标在范围内**，满足一个就算位置条件通过。

```
充电 AND 温度 AND 电量 AND (围栏 OR 信标)
```

适合围栏内拿不到 GPS（室内）或者想在另一个地点（办公室）也能开的场景。

## 2. 配置（config.conf，WebUI → 配置 → 高级 → 「BLE 信标」）

| 键 | 默认 | 说明 |
| :--- | :--- | :--- |
| `BEACON_ENABLE` | `0` | 1 = 开启信标分支 |
| `BEACON_MAC` | 空 | 信标 MAC，多个用逗号分隔；大小写不敏感。必须是**固定地址**（随机地址的信标匹配不到） |
| `BEACON_MFR` | 空 | 按**厂商数据**匹配（随机地址的广播用它）：`公司ID` 或 `公司ID:数据hex前缀`，如 `FFFE` 或 `FFFE:48656c6c6f`（= "Hello"）；逗号分隔。`BEACON_MAC` 与 `BEACON_MFR` 任一命中即可 |
| `BEACON_RSSI` | `-75` | RSSI 门限（dBm）；低于它不算（越接近 0 越严格） |
| `BEACON_TIMEOUT` | `90` | 扫到一次后多少秒内都算「在」（宽限期，避免每轮都扫） |
| `BEACON_SCAN` | `4` | 需要扫的时候扫多少秒 |

围栏没启用（`GEO_RADIUS_M` 为 0 / 空）时按原样「不做位置限制」，信标也不参与（`check_location()`
第一步就返回 `check_geo` 的结果）。

状态页（「网络与热点」卡片）：`BEACON_ENABLE=1` 后多一个 chip `信标 -44 dBm`（在范围内）或 `信标 · 未发现`，
「守护进程」下面多一行 `信标`（在范围内/未发现 · 最近看到的 MAC · RSSI · 多久之前）。
数据来自 `api.sh status` 的 `beacon_*` 字段（`beacon_state` = in/out/never/off，按 `BEACON_TIMEOUT` 判宽限期）。

## 3. 实现

### 3.1 扫描器 `src/getbeacon/GetBeacon.java` → `getbeacon/classes.dex`

`app_process`（纯 Java，`su 1000` 身份）：

```
getbeacon.sh <seconds> [AA:BB:..,11:22:..]
  → HIT <mac> <rssi> <name 或 ->
  → DONE <命中条数>
```

以 `uid 1000`（package `android`）运行：`BLUETOOTH_SCAN` / `BLUETOOTH_CONNECT` 在该 uid 上
已 granted。**关键坑**（探针验证过）：app_process 没有走 `SystemServiceRegistry` 的初始化，
`BluetoothFrameworkInitializer.sBluetoothServiceManager` 是 null，于是
`BluetoothManager.getAdapter()` 和 `BluetoothAdapter.getDefaultAdapter()` 都返回 null。
所以自己补：

```
new android.os.BluetoothServiceManager()
  → 反射调用 BluetoothFrameworkInitializer.setBluetoothServiceManager(...)
  → 新建一个 BluetoothManager 实例 → getAdapter() → getBluetoothLeScanner()
```

（之前缓存的 BluetoothManager 实例的 `mAdapter` 已经是 null，必须新建。）

扫描用 `SCAN_MODE_LOW_LATENCY` + 不设 ScanFilter（在回调里按 MAC 列表过滤，大小写不敏感）。

部署：`service.sh` 开机把 dex 复制到 `/data/local/tmp/getbeacon.dex` 并生成
`/data/local/tmp/getbeacon.sh`（和 getloc 共用 `getloc_env.sh` 的 BOOTCLASSPATH）。

### 3.2 daemon 里的判定 `check_beacon()` / `check_location()`

- 每次条件轮询：`check_location()` = 先 `check_beacon`，没命中再 `check_geo`（原来的定位）。
- `check_beacon()`：
  1. `BEACON_ENABLE != 1` 或 `BEACON_MAC` 为空 → 返回 1（不参与）；
  2. 校验 MAC 列表格式（`AA:BB:CC:DD:EE:FF(,..)*`）；
  3. 读 `/data/local/tmp/auto_hotspot.beacon`（`ts mac rssi`）：`now - ts <= BEACON_TIMEOUT` → 直接算「在」；
  4. 否则 `timeout $((BEACON_SCAN+5)) su 1000 -c "/data/local/tmp/getbeacon.sh $BEACON_SCAN $BEACON_MAC"`，
     从 `HIT` 行里取 RSSI 最强的一条；`>= BEACON_RSSI` 才通过，并把 `now mac rssi` 写回状态文件；
  5. 命中/未命中都走 `log_group beacon ...` 去重日志。

日志（英文源文）：

```
✓ beacon 4F:77:CB:85:21:34 rssi=-71 (3s scan)
✓ beacon 4F:77:CB:85:21:34 rssi=-71 (seen 12s ago)
✗ beacon not seen in 3s scan
✗ beacon 4F:77:CB:85:21:34 too far (rssi=-72 < -75)
✗ beacon: BEACON_MAC must be AA:BB:CC:DD:EE:FF[,..]
```

## 4. 边界

- **只按 MAC 匹配**：随机地址的 BLE 设备（很多手机/耳机/手表）匹配不到，要用固定地址的信标。
  例：Windows 的 `BluetoothLEAdvertisementPublisher` 广播地址就不是 PAN 网卡的 MAC，而是
  轮换的随机地址（实测 PC 是 `0D:55:B3:6C:6F:F7`，PAN 是 `80:13:16:8D:E3:BA`）。
- **随机地址 → 用 `BEACON_MFR`**：电脑当信标时用厂商数据匹配（例如 `BEACON_MFR=FFFE`
  或 `FFFE:48656c6c6f`）；`company id` 不唯一时要带数据前缀。
- **蓝牙关着不会自动打开**：`getAdapter()`/扫描器为 null 时返回 `ERR:NoAdapter` → 这一轮信标不算，回落到围栏。
- **不扫「不满足其他条件」的时候**：充电/温度不过时 `check_location` 根本不会被走到。
- **宽限期**：`BEACON_TIMEOUT` 内不会重新扫描；超时后才扫一次。
- **未在息屏/深度睡眠下实测**（探针/测试都是亮屏状态）。
- `GEO_RADIUS_M` 为 0 时位置不做限制，信标无意义。

## 5. 验证过的

- 探针：8 秒扫到 104 条广播、3 秒 27 条；MAC 过滤（大小写）、无命中、不存在的 MAC 都正常；
- `check_beacon` 行为测试：命中→rc 0 并写状态文件；宽限期第二次调用 4 秒内返回（不扫描）；
  RSSI 门限不过→rc 1；不存在的 MAC→rc 1；非法 MAC→rc 1；`BEACON_ENABLE=0`→rc 1；
- 默认配置（没有 `BEACON_*`）下重启 daemon 后模块正常运行：`alive=1 ap_up=1 vpn_rules=4 20450=1`。

## 6. Windows 电脑当 BLE 信标

仓库里带了现成脚本：**`tools/win/ble_beacon.py`**（Windows 10/11 + 带 BLE 的蓝牙适配器）。

### 6.1 依赖

```powershell
python -m pip install winrt-runtime winrt-Windows.Devices.Bluetooth.Advertisement winrt-Windows.Foundation winrt-Windows.Foundation.Collections winrt-Windows.Storage.Streams
```

实测环境：Python 3.14，`winrt-runtime 4.2.1`，其余 winrt 包 `4!10.0.28000.3231`。

### 6.2 运行

```powershell
python tools\win\ble_beacon.py
```

它用 Windows 的 `BluetoothLEAdvertisementPublisher` 广播**厂商数据**：
company id `0xFFFE`，数据 `Hello`（hex `48656c6c6f`）。

这版是无人值守用的：

- 日志写脚本同目录的 `ble_beacon.log`（512 KB × 3 轮转；`pythonw` 下没有 stdout，自动跳过）；
- 单实例互斥量（`Local\BleBeacon`），计划任务和手动启动不会撞车；
- `SetThreadExecutionState` 防「空闲睡眠」（不防合盖 / 现代待机）；
- publisher 被系统停掉（`ABORTED` / `STOPPED`）时自动重建并重试，异常后 10 秒重试。

### 6.3 手机端配置（别用 MAC！）

Windows 的 BLE 广播地址是**轮换的随机地址**——实测 PC 广播时手机看到的是
`0D:55:B3:6C:6F:F7`，不是蓝牙 PAN 网卡上的 `80:13:16:8D:E3:BA`；而且过一段时间还会变。
所以要用**厂商数据匹配**（WebUI：配置 → 高级 → BLE 信标 → 「厂商数据」）：

```
BEACON_ENABLE=1
BEACON_MAC=                 # 留空
BEACON_MFR=fffe:48656c6c6f  # 公司ID:数据hex前缀（Hello）
```

- `fffe` 是公司 ID，`48656c6c6f` 是 "Hello" 的 hex；
- 只写 `fffe` 也能匹配，但 `0xFFFE` 是很常见的测试 ID，**建议带数据前缀**；
- 多个信标用逗号分隔；`BEACON_MAC` 与 `BEACON_MFR` 任一命中即可。

### 6.4 注意

- 脚本要一直跑着：关终端 / Ctrl+C / 电脑睡眠 → 广播停止 → 位置条件回落到围栏判定；
- 改了广播数据（比如把 `Hello` 换成别的字符串），`BEACON_MFR` 的数据前缀也要跟着改
  （小写 hex，不用空格）；
- 手机端可以用扫描器确认有没有收到：

  ```sh
  su 1000 -c "/data/local/tmp/getbeacon.sh 4 - fffe"
  # HIT 0D:55:B3:6C:6F:F7 -45 - mfr=0xfffe data=48656c6c6f
  ```

- 电脑睡眠/关机时，围栏仍是兜底；如果围栏也不满足，热点会按原有规则关闭。


### 6.5 计划任务自启（`tools/win/register_ble_beacon.ps1`）

以当前用户跑一次即可（不需要管理员；`Register-ScheduledTask -Force` 会覆盖同名任务）：

```powershell
powershell -ExecutionPolicy Bypass -File tools\win\register_ble_beacon.ps1
```

注册的计划任务名为 **`BLE Beacon`**：

- 触发器：当前用户登录时（`AtLogOn`），延迟 20 秒；
- 动作：`pythonw.exe "…\ble_beacon.py"`（无控制台窗口），工作目录为脚本所在目录；
- 账户：当前用户，`Interactive` / `Limited`（不提权）；
- 设置：电池上也跑、无执行时限、`IgnoreNew`（已有实例就不起第二个）、失败后每 1 分钟重试（最多 999 次）、空闲结束不停止。

> ⚠️ `register_ble_beacon.ps1` 里的 `$pythonw`（pythonw.exe 路径）和 `$script` 是写死的，
> 换机器或换 Python 安装位置时要先改这两行。

常用命令：

```powershell
Get-ScheduledTask -TaskName 'BLE Beacon' | Format-List TaskName, State     # 看状态
Stop-ScheduledTask  -TaskName 'BLE Beacon'                                 # 立即停
Start-ScheduledTask -TaskName 'BLE Beacon'                                 # 立即起
Get-Content C:\Scripts\ble_beacon.log -Tail 20                            # 看日志
Unregister-ScheduledTask -TaskName 'BLE Beacon' -Confirm:$false           # 取消自启
```

改完 `ble_beacon.py` 后要 `Stop-ScheduledTask` 再 `Start-ScheduledTask` 才会用上新代码
（`pythonw` 进程不会热加载）。

常见日志行：`publisher.start() 已调用 (company_id=0xFFFE, payload='Hello')`、
`状态变更: STARTED`；`已有实例在运行，退出` 是正常现象（单实例保护）。
