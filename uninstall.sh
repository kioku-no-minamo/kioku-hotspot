#!/system/bin/sh
# 模块卸载钩子：撤掉常驻通知、解除系统通知的 snooze、卸掉图标组件
MODDIR=${0%/*}
[ -f "$MODDIR/tools/notify.sh" ] && sh "$MODDIR/tools/notify.sh" off >/dev/null 2>&1
dumpsys deviceidle whitelist -"com.m.autohotspot" >/dev/null 2>&1
pm uninstall com.m.autohotspot >/dev/null 2>&1
exit 0
