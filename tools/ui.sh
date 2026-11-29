#!/system/bin/sh
# tools/ui.sh —— 打开本模块的 WebUI
#
# 注意：KernelSU Next 的 WebUIActivity **不认 kernelsu:// 深链**，
# onCreate 里只读两个 extra：
#     id   模块 id（缺了直接 finishAndRemoveTask）
#     name 模块名（同样必需）
# 另外它是 exported=false，必须 root 才能拉起。
MODDIR=$(cd "${0%/*}/.." && pwd)
NAME=$(grep -m1 '^name=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2-)
[ -n "$NAME" ] || NAME="Auto Hotspot"
exec am start -n com.rifsxd.ksunext/.ui.webui.WebUIActivity \
  --es id auto_hotspot --es name "$NAME" >/dev/null 2>&1
