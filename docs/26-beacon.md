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
