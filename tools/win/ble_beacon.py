import asyncio
import winrt.windows.devices.bluetooth.advertisement as ble_adv
import winrt.windows.storage.streams as streams


async def main():
    # 1. 准备厂商数据 (Company ID 0xFFFE, 数据 "Hello")
    writer = streams.DataWriter()
    writer.write_string("Hello")

    manufacturer_data = ble_adv.BluetoothLEManufacturerData()
    manufacturer_data.company_id = 0xFFFE
    manufacturer_data.data = writer.detach_buffer()

    # 2. 创建广播并添加数据
    advertisement = ble_adv.BluetoothLEAdvertisement()
    advertisement.manufacturer_data.append(manufacturer_data)

    # 3. 创建发布器并启动
    publisher = ble_adv.BluetoothLEAdvertisementPublisher(advertisement)

    # 状态回调 (可选，用于调试)
    def on_status_changed(sender, args):
        print(f"状态变更: {args.status.name}")

    publisher.add_status_changed(on_status_changed)

    try:
        publisher.start()
        print("✅ BLE 信标已启动。按 Ctrl+C 停止。")
        # 保持运行，直到被中断
        await asyncio.Event().wait()
    except Exception as e:
        print(f"❌ 启动失败: {e}")
    finally:
        publisher.stop()
        print("🛑 广播已停止。")


if __name__ == "__main__":
    asyncio.run(main())