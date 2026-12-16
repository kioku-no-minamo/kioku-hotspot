#!/system/bin/sh
# 一眼看状态：实例 / 电池 / 温度 / 热点 / 最近日志
PIDF=/data/local/tmp/auto_hotspot.pid
echo "== 实例 =="
PID=$(cat "$PIDF" 2>/dev/null)
if [ -n "$PID" ] && [ -d "/proc/$PID" ] \
   && case "$(cat "/proc/$PID/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac; then
  echo "运行中，PID $PID"
else
  echo "未运行"
fi
echo "== 电池 =="
echo "  $(cat /sys/class/power_supply/battery/status 2>/dev/null) / $(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%"
echo "== 热点 =="
ip link 2>/dev/null | grep -oE "^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):.*state [A-Z]+" || echo "  无 AP 接口"
[ -f /data/local/tmp/auto_hotspot.owned ] && echo "  （热点由模块开启）" || echo "  （无模块所有权标记）"
echo "== VPN 共享 =="
sh "$(cd "${0%/*}/.." && pwd)/vpnshare.sh" status 2>/dev/null | sed -n '1p'
echo "== 定位缓存 =="
cat /data/local/tmp/auto_hotspot.lastfix 2>/dev/null || echo "  无"
echo "== 最近日志 =="
tail -n 8 /data/local/tmp/auto_hotspot.log 2>/dev/null
