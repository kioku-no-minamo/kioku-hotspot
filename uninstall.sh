#!/system/bin/sh
# 模块卸载钩子：撤通知、停止所有守护、清理规则/DNS，再卸组件。
MODDIR=${0%/*}
LOG=/data/local/tmp/auto_hotspot.log
# 阻止 service.sh 的 daemon 父循环在卸载过程中把 daemon 再拉起来
: > /data/local/tmp/auto_hotspot.service.stop

# 1) 先停稳定性树 / netwatch / 代理保活。它们会互相拉起，
#    如果先杀 tunshare，stabilityd 会在 1 秒内把它重新拉回来并重建规则。
[ -f "$MODDIR/tools/stabilityd-guard.sh" ] && sh "$MODDIR/tools/stabilityd-guard.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/stabilityd-super.sh" ] && sh "$MODDIR/tools/stabilityd-super.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/stabilityd.sh" ] && sh "$MODDIR/tools/stabilityd.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/netwatch.sh" ] && sh "$MODDIR/tools/netwatch.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/proxy_keepalive.sh" ] && sh "$MODDIR/tools/proxy_keepalive.sh" stop >/dev/null 2>&1
# 恢复 DHCP option6 的 original upstream DNS
[ -f "$MODDIR/tools/dhcpdns.sh" ] && sh "$MODDIR/tools/dhcpdns.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/vipmap.sh" ] && sh "$MODDIR/tools/vipmap.sh" stop >/dev/null 2>&1

# 2) 停 daemon，再停 tunshare 与 sing-box
if [ -f "$MODDIR/tools/killdaemon.sh" ]; then
  sh "$MODDIR/tools/killdaemon.sh" >/dev/null 2>&1
else
  p=$(cat /data/local/tmp/auto_hotspot.pid 2>/dev/null)
  [ -n "$p" ] && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac && kill "$p" 2>/dev/null
fi
p=$(cat /data/local/tmp/tunshare.pid 2>/dev/null)
if [ -n "$p" ] && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"tunshare"*) true;; *) false;; esac; then
  kill "$p" 2>/dev/null
fi

# 连接记录采集器（只读；daemon 停了之后再停，否则会被守护重新拉起）
[ -f "$MODDIR/tools/connlog.sh" ] && sh "$MODDIR/tools/connlog.sh" stop >/dev/null 2>&1

# 3) 只杀本模块的 sing-box，不能误杀用户自己的 sing-box。
for p in $(pidof sing-box 2>/dev/null); do
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *"/auto_hotspot/bin/sing-box"*|*"/tunshare/sing-box"*) kill "$p" 2>/dev/null ;; esac
done

# 4) 收 20450/2001、DNS 兜底 12550、备用 DNS 和顶层 DNAT
while ip rule del pref 20450 2>/dev/null; do :; done
ip route flush table 2001 2>/dev/null
while ip rule del pref 12550 2>/dev/null; do :; done
p=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
[ -n "$p" ] && kill "$p" 2>/dev/null
iptables -w 5 -t nat -S PREROUTING 2>/dev/null \
  | grep -F -- '--comment ahs-dns-fb' \
  | sed 's/^-A /-D /' \
  | while read -r line; do iptables -w 5 -t nat $line 2>/dev/null; done
# tunshare 的 FORWARD 放行规则（带 comment；兼容旧版无注释）
iptables -w 5 -S FORWARD 2>/dev/null \
  | grep -F -- '--comment tunshare' \
  | sed 's/^-A /-D /' \
  | while read -r line; do iptables -w 5 $line 2>/dev/null; done
iptables -w 5 -t mangle -S FORWARD 2>/dev/null \
  | grep -F -- '--comment tunshare' \
  | sed 's/^-A /-D /' \
  | while read -r line; do iptables -w 5 -t mangle $line 2>/dev/null; done
for i in wlan2 rndis0 usb0 ncm0; do
  iptables -w 5 -D FORWARD -i "$i" -o sb0 -j ACCEPT 2>/dev/null
  iptables -w 5 -D FORWARD -i sb0 -o "$i" -j ACCEPT 2>/dev/null
done

# 5) 通知、DNS 代理（热点还开着也必须强制停）、VPN 共享规则
[ -f "$MODDIR/tools/notify.sh" ] && sh "$MODDIR/tools/notify.sh" off >/dev/null 2>&1
dumpsys deviceidle whitelist -"com.m.autohotspot" >/dev/null 2>&1
pm uninstall com.m.autohotspot >/dev/null 2>&1
[ -f "$MODDIR/tools/netmon.sh" ] && NETMON_FORCE_STOP=1 sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1
[ -f "$MODDIR/vpnshare.sh" ] && sh "$MODDIR/vpnshare.sh" teardown >/dev/null 2>&1

rm -f /data/local/tmp/tunshare.failopen /data/local/tmp/vpn.health /data/local/tmp/stability.events 2>/dev/null
# 恢复模块改过的系统 SoftAP 超时（首次修改前的原值）
if [ -f /data/local/tmp/auto_hotspot.softap_timeout ]; then
  orig=$(cat /data/local/tmp/auto_hotspot.softap_timeout 2>/dev/null | tr -d ' \r\n')
  case "$orig" in
    0|1) settings put global soft_ap_timeout_enabled "$orig" >/dev/null 2>&1 ;;
    null|'') settings delete global soft_ap_timeout_enabled >/dev/null 2>&1 ;;
  esac
  rm -f /data/local/tmp/auto_hotspot.softap_timeout
fi
# 恢复 Android 16 的 SoftAP autoShutdownEnabled（模块改动前是 true）
if [ -f /data/local/tmp/auto_hotspot.softapcfg.changed ] && [ -x /data/local/tmp/setsoftap.sh ]; then
  timeout 30 su 1000 -c /data/local/tmp/setsoftap.sh on >/dev/null 2>&1
  rm -f /data/local/tmp/auto_hotspot.softapcfg.changed
fi
rm -f /data/local/tmp/auto_hotspot.owned /data/local/tmp/auto_hotspot.force \
      /data/local/tmp/auto_hotspot.alias /data/local/tmp/auto_hotspot.alias.skip \
      /data/local/tmp/auto_hotspot.suspend /data/local/tmp/auto_hotspot.idle 2>/dev/null
rm -rf /data/local/tmp/auto_hotspot.state 2>/dev/null
echo "[$(date '+%m-%d %H:%M:%S')] module uninstalled; daemons/rules cleaned" >> "$LOG" 2>/dev/null
exit 0
