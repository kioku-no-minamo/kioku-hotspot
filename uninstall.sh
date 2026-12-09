#!/system/bin/sh
# 模块卸载钩子：撤掉常驻通知、解除系统通知的 snooze、卸掉图标组件
MODDIR=${0%/*}
[ -f "$MODDIR/tools/notify.sh" ] && sh "$MODDIR/tools/notify.sh" off >/dev/null 2>&1
dumpsys deviceidle whitelist -"com.m.autohotspot" >/dev/null 2>&1
pm uninstall com.m.autohotspot >/dev/null 2>&1
# 代理保活：恢复模块改过的白名单/AppOps（预先允许的项保持不动）
[ -f "$MODDIR/tools/proxy_keepalive.sh" ] && sh "$MODDIR/tools/proxy_keepalive.sh" stop >/dev/null 2>&1
# 稳定性守护：父监督 → super → stabilityd，逐层停止
[ -f "$MODDIR/tools/stabilityd-guard.sh" ] && sh "$MODDIR/tools/stabilityd-guard.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/stabilityd-super.sh" ] && sh "$MODDIR/tools/stabilityd-super.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/stabilityd.sh" ] && sh "$MODDIR/tools/stabilityd.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/netwatch.sh" ] && sh "$MODDIR/tools/netwatch.sh" stop >/dev/null 2>&1
# 收掉流量统计的 DNS 代理与 DNAT 规则（否则卸载后客户端 DNS 还指着它）
[ -f "$MODDIR/tools/netmon.sh" ] && sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1
# 撤掉 VPN 共享规则（否则卸载后热点仍被塞进隧道，直到重启）
[ -f "$MODDIR/vpnshare.sh" ] && sh "$MODDIR/vpnshare.sh" teardown >/dev/null 2>&1
exit 0
