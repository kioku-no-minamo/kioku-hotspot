#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 模块重启即退出展示模式（它只该是临时的演示状态）
rm -f /data/local/tmp/ah_demo
MODDIR=${0%/*}

until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 3; done
sleep 20

# 重新准备定位 dex 与运行环境（/data/local/tmp 可能被清）
cp -f "$MODDIR/getloc/classes.dex" /data/local/tmp/getloc.dex 2>/dev/null
chmod 644 /data/local/tmp/getloc.dex 2>/dev/null

SS=$(pidof system_server)
if [ -n "$SS" ]; then
  {
    for k in BOOTCLASSPATH DEX2OATBOOTCLASSPATH ANDROID_ROOT ANDROID_DATA ANDROID_ART_ROOT; do
      v=$(tr '\0' '\n' < /proc/$SS/environ | grep -m1 "^$k=" | cut -d= -f2-)
      [ -n "$v" ] && echo "export $k=\"$v\""
    done
    echo 'export ANDROID_ROOT=${ANDROID_ROOT:-/system}'
    echo 'export ANDROID_DATA=${ANDROID_DATA:-/data}'
  } > /data/local/tmp/getloc_env.sh
  chmod 644 /data/local/tmp/getloc_env.sh
fi

cat > /data/local/tmp/getloc.sh <<'INNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/getloc.dex
export CLASSPATH
exec app_process /system/bin GetLoc
INNER
chmod 755 /data/local/tmp/getloc.sh

# BLE 信标扫描器（与 getloc 共用 getloc_env.sh 的 BOOTCLASSPATH）
cp -f "$MODDIR/getbeacon/classes.dex" /data/local/tmp/getbeacon.dex 2>/dev/null
chmod 644 /data/local/tmp/getbeacon.dex 2>/dev/null
cat > /data/local/tmp/getbeacon.sh <<'BEACONINNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/getbeacon.dex
export CLASSPATH
exec app_process /system/bin GetBeacon "$@"
BEACONINNER
chmod 755 /data/local/tmp/getbeacon.sh

# Android 16 的 SoftAP 自动关闭开关（SoftApConfiguration.autoShutdownEnabled）
cp -f "$MODDIR/setsoftap/classes.dex" /data/local/tmp/setsoftap.dex 2>/dev/null
chmod 644 /data/local/tmp/setsoftap.dex 2>/dev/null
cat > /data/local/tmp/setsoftap.sh <<'SOFTAPINNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/setsoftap.dex
export CLASSPATH
exec app_process /system/bin SetSoftAp "$@"
SOFTAPINNER
chmod 755 /data/local/tmp/setsoftap.sh

# 准备 TetheringManager 启停器（热点走设置同一条路径）
cp -f "$MODDIR/tether/classes.dex" /data/local/tmp/tether.dex 2>/dev/null
chmod 644 /data/local/tmp/tether.dex 2>/dev/null
cat > /data/local/tmp/tether.sh <<'TETHER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/tether.dex
export CLASSPATH
exec app_process /system/bin StartTether "$@"
TETHER
chmod 755 /data/local/tmp/tether.sh

# 清掉上次的状态键，保证本轮启动能正常记录首条状态
rm -rf /data/local/tmp/auto_hotspot.state
rm -f /data/local/tmp/auto_hotspot.diehist
# /data/local/tmp 跨重启保留：suspend/idle/airplane 快照不能带到新会话，
# 否则旧 suspend 可能让开机后永远不开热点，旧 owned 会把用户热点误认成模块的。
rm -f /data/local/tmp/auto_hotspot.suspend \
      /data/local/tmp/auto_hotspot.idle \
      /data/local/tmp/auto_hotspot.airplane \
      /data/local/tmp/auto_hotspot.owned \
      /data/local/tmp/auto_hotspot.alias \
      /data/local/tmp/auto_hotspot.alias.skip \
      /data/local/tmp/auto_hotspot.channel 2>/dev/null

# 让模块卡片描述跟随系统语言（zh/ja/en）
[ -f "$MODDIR/tools/l10n.sh" ] && AH_LANG="${AH_LANG:-}" sh "$MODDIR/tools/l10n.sh" desc >/dev/null 2>&1

[ -x "$MODDIR/tunshare.sh" ] && setsid "$MODDIR/tunshare.sh" </dev/null >/dev/null 2>&1 &  # tunshare-hook
[ -x "$MODDIR/tools/stabilityd-guard.sh" ] && setsid "$MODDIR/tools/stabilityd-guard.sh" </dev/null >/dev/null 2>&1 &
[ -x "$MODDIR/tools/netwatch.sh" ] && setsid "$MODDIR/tools/netwatch.sh" </dev/null >/dev/null 2>&1 &
# 尽早把 DHCP option6 指到模块 DNS；此时 Tethering 还没起也能先设置 netd forwarder
[ -x "$MODDIR/tools/dhcpdns.sh" ] && sh "$MODDIR/tools/dhcpdns.sh" ensure >/dev/null 2>&1
[ -x "$MODDIR/tools/vipmap.sh" ] && sh "$MODDIR/tools/vipmap.sh" ensure >/dev/null 2>&1

# daemon 自身没有 guard：service 作为父进程，daemon 被 LMK/厂商清理杀掉后 2 秒重启。
# 原子锁保证 restart.sh 同时拉起的实例不会双开。
rm -f /data/local/tmp/auto_hotspot.service.stop
daemon_alive() {
  local p
  p=$(cat /data/local/tmp/auto_hotspot.pid 2>/dev/null)
  [ -n "$p" ] && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac
}
while [ ! -f /data/local/tmp/auto_hotspot.service.stop ]; do
  if daemon_alive; then
    sleep 2
  else
    "$MODDIR/daemon.sh"
    sleep 2
  fi
done
