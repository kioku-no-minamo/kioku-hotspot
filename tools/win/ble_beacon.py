# -*- coding: utf-8 -*-
"""Windows BLE 信标（无人值守 / 登录自启版）

相对原版新增：文件日志、单实例、防空闲休眠、失败重试、状态看门狗。
"""

import asyncio
import contextlib
import ctypes
import logging
import logging.handlers
import os
import sys

COMPANY_ID = 0xFFFE          # 0xFFFE = 测试/无厂商 ID
PAYLOAD_TEXT = "Hello"
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
LOG_PATH = os.path.join(BASE_DIR, "ble_beacon.log")
RETRY_DELAY = 10             # 秒

log = logging.getLogger("ble_beacon")


def setup_logging() -> None:
    handler = logging.handlers.RotatingFileHandler(
        LOG_PATH, maxBytes=512 * 1024, backupCount=3, encoding="utf-8")
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))

    handlers = [handler]
    # 从控制台跑时同时输出到屏幕；pythonw 下 stdout 为 None，跳过
    if sys.stdout is not None:
        with contextlib.suppress(Exception):
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
            handlers.append(logging.StreamHandler(sys.stdout))

    logging.basicConfig(level=logging.INFO, handlers=handlers,
                        force=True)


setup_logging()

try:
    import winrt.windows.devices.bluetooth.advertisement as ble_adv
    import winrt.windows.storage.streams as streams
except ImportError:
    log.exception("缺少 winrt 依赖，请: python -m pip install winrt-Windows.Devices.Bluetooth.Advertisement winrt-Windows.Storage.Streams")
    sys.exit(1)


def single_instance() -> bool:
    """同名实例只允许一个，避免计划任务和手动启动撞车。"""
    global _mutex_handle
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _mutex_handle = k32.CreateMutexW(None, False, "Global\\BleBeacon")
    return ctypes.get_last_error() != 183   # ERROR_ALREADY_EXISTS


def keep_awake(enable: bool = True) -> None:
    """阻止空闲睡眠（不防合盖/现代待机）。ES_CONTINUOUS | ES_SYSTEM_REQUIRED"""
    ctypes.windll.kernel32.SetThreadExecutionState(
        (0x80000000 | 0x00000001) if enable else 0x80000000)


def build_publisher():
    writer = streams.DataWriter()
    writer.write_string(PAYLOAD_TEXT)

    manufacturer_data = ble_adv.BluetoothLEManufacturerData()
    manufacturer_data.company_id = COMPANY_ID
    manufacturer_data.data = writer.detach_buffer()

    advertisement = ble_adv.BluetoothLEAdvertisement()
    advertisement.manufacturer_data.append(manufacturer_data)

    return ble_adv.BluetoothLEAdvertisementPublisher(advertisement)


async def advertise_once() -> None:
    loop = asyncio.get_running_loop()
    publisher = build_publisher()
    stopped = asyncio.Event()

    def on_status_changed(sender, args):
        status = args.status.name
        log.info("状态变更: %s", status)
        if status in ("ABORTED", "STOPPED"):
            # WinRT 回调在别的线程：Event.set() 不是线程安全的，且事件循环此时
            # 正停在 selector 里（wait 没有超时），跨线程 set 不会把它唤醒。
            loop.call_soon_threadsafe(stopped.set)

    publisher.add_status_changed(on_status_changed)
    publisher.start()
    log.info("publisher.start() 已调用 (company_id=0x%04X, payload=%r)",
             COMPANY_ID, PAYLOAD_TEXT)

    await stopped.wait()
    log.warning("广播被系统停止，准备重建 publisher")
    with contextlib.suppress(Exception):
        publisher.stop()


async def main() -> None:
    while True:
        try:
            await advertise_once()
        except asyncio.CancelledError:
            raise
        except Exception:
            log.exception("启动失败，%d 秒后重试", RETRY_DELAY)
        await asyncio.sleep(RETRY_DELAY)


if __name__ == "__main__":
    if not single_instance():
        log.info("已有实例在运行，退出")
        sys.exit(0)
    keep_awake()
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        log.info("收到 Ctrl+C，退出")
    finally:
        keep_awake(False)
