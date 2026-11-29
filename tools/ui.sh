#!/system/bin/sh
# tools/ui.sh —— 打开本模块的 WebUI
#
# 支持的管理器（按优先级）：
#   KernelSU Next  com.rifsxd.ksunext
#   官方 KernelSU  me.weishu.kernelsu
#   APatch         me.bmax.apatch
# 注意：WebUIActivity 是 exported=false，必须 root 才能拉起；且不认 kernelsu:// 深链，
#      只能在 onCreate 里读 id / name 两个 extra。
MODDIR=$(cd "${0%/*}/.." && pwd)
ID=auto_hotspot
NAME=$(grep -m1 '^name=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2-)
[ -n "$NAME" ] || NAME="Auto Hotspot"

has_pkg() { pm list packages 2>/dev/null | grep -qx "package:$1"; }

try_open() {
  am start -n "$2" --es id "$ID" --es name "$NAME" >/dev/null 2>&1
  return 0
}

if has_pkg com.rifsxd.ksunext; then
  try_open com.rifsxd.ksunext "com.rifsxd.ksunext/.ui.webui.WebUIActivity"
  exit 0
fi
if has_pkg me.weishu.kernelsu; then
  try_open me.weishu.kernelsu "me.weishu.kernelsu/.ui.webui.WebUIActivity"
  exit 0
fi
if has_pkg me.bmax.apatch; then
  try_open me.bmax.apatch "me.bmax.apatch/.ui.WebUIActivity"
  exit 0
fi

echo "未找到可用的 WebUI 管理器（需 KernelSU Next / 官方 KernelSU / APatch）" >&2
echo "核心功能（自动开关热点、固定 IP、SSH）不受影响，可用 ah status / ah on / ah off。" >&2
exit 1
