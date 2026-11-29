#!/system/bin/sh
# vpn —— 热点流量走 Android VPN 的命令行入口
# 用法: vpn on | off | toggle | status | detect | log [N]
MODDIR=$(cd "${0%/*}/.." && pwd)
exec sh "$MODDIR/vpnshare.sh" "$@"
