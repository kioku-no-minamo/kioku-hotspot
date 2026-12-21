#!/system/bin/sh
# tools/pin.sh —— 重新请求“添加到主屏幕”（错过安装时的弹窗、或图标被删掉后用）
exec am start -n com.kiokunominamo.autohotspot/.PinActivity >/dev/null 2>&1
