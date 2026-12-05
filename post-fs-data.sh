#!/system/bin/sh
# post-fs-data：在 system_server 起来之前，把 SoftAP 的 MAC 随机化从
# NON_PERSISTENT 改成 PERSISTENT —— Wi-Fi 服务只在启动时读一次这个配置，
# 所以必须早期改；运行中改要重启才生效。
#
# 起因：每次开热点 AP 都换一张随机 MAC，而本热点内手机的固定地址（别名）
# 钉在这张脸上，客户端看到的永远是「网关 IP 的 MAC 变了」，火绒/360 判 ARP 欺骗。
# 不影响别的功能：开关在 config.conf 的 PHONE_AP_MAC_STABLE。
MODDIR=${0%/*}
[ -f "$MODDIR/tools/apmac.sh" ] || exit 0
sh "$MODDIR/tools/apmac.sh" apply >/dev/null 2>&1
exit 0
