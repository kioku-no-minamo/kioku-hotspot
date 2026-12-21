#!/system/bin/sh
# 模块卸载钩子：撤通知、停止所有守护、清理规则/DNS，再卸组件。
MODDIR=${0%/*}
LOG=/data/local/tmp/auto_hotspot.log

# ---- 发布完整性外部文件清理（external witness / 基线标记 / service.d 守卫 / alert / legacy witness）----
# 只删这几个已知路径；守卫文件还要求内容像我们的模板（含 ah-integrity）才删，
# 不碰 service.d / /data/adb 里其它文件。正常卸载在末尾调用；也可单独执行：
#   sh uninstall.sh --cleanup-release-files
# （测试/手工清理用；不会停服务、不动其它状态。AH_* 环境变量可覆盖路径。）
_ah_cleanup_release_files() {
  local _ext _base _legacy _base_legacy _alert _svc _guard
  _ext=${AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected}
  _base=${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}
  _legacy=${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.expected
  _base_legacy=${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.baseline
  _alert=${AH_GUARD_ALERT:-/data/adb/auto_hotspot.integrity.alert}
  _svc=${AH_SERVICE_D:-/data/adb/service.d}
  _guard="$_svc/99-auto-hotspot-integrity.sh"
  rm -f "$_ext" "$_base" "$_legacy" "$_base_legacy" "$_alert" 2>/dev/null
  if [ -f "$_guard" ] && grep -q 'ah-integrity' "$_guard" 2>/dev/null; then
    rm -f "$_guard" 2>/dev/null
  fi
  return 0
}
if [ "${1:-}" = "--cleanup-release-files" ]; then
  _ah_cleanup_release_files
  exit 0
fi

# 阻止 service.sh 的 daemon 父循环在卸载过程中把 daemon 再拉起来
: > /data/local/tmp/auto_hotspot.service.stop

# 1) 先停唯一监督层：它会按顺序 TERM→KILL 并回收 daemon / tunshare / stabilityd /
#    netwatch / connlog / proxy_keepalive / cpuwatch 所有直接子进程。
#    （旧的 stabilityd-guard / stabilityd-super 等 stop 调用已随进程树删除。）
[ -f "$MODDIR/tools/supervisor.sh" ] && sh "$MODDIR/tools/supervisor.sh" stop >/dev/null 2>&1
# 恢复 DHCP option6 的 original upstream DNS
[ -f "$MODDIR/tools/dhcpdns.sh" ] && sh "$MODDIR/tools/dhcpdns.sh" stop >/dev/null 2>&1
[ -f "$MODDIR/tools/vipmap.sh" ] && sh "$MODDIR/tools/vipmap.sh" stop >/dev/null 2>&1

# 2) 停 daemon，再停 tunshare 与 sing-box
if [ -f "$MODDIR/tools/killdaemon.sh" ]; then
  sh "$MODDIR/tools/killdaemon.sh" >/dev/null 2>&1
fi
p=$(cat /data/local/tmp/auto_hotspot.pid 2>/dev/null)
[ -n "$p" ] && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac && kill "$p" 2>/dev/null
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

# 4) 先收备用 DNS 进程；netctl 管理的策略统一在最后 flush（见下方，等 netmon/vpnshare 都停了）
p=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
[ -n "$p" ] && kill "$p" 2>/dev/null

# 5) 通知、DNS 代理（热点还开着也必须强制停）、VPN 共享规则
[ -f "$MODDIR/tools/notify.sh" ] && sh "$MODDIR/tools/notify.sh" off >/dev/null 2>&1
# 2.04：新包名 + 旧包名都清理（升级/回退遗留；旧包已不再安装，但兼容历史设备）
for _ah_pkg in com.kiokunominamo.autohotspot com.m.autohotspot; do
  dumpsys deviceidle whitelist -"$_ah_pkg" >/dev/null 2>&1
  pm uninstall "$_ah_pkg" >/dev/null 2>&1
done
[ -f "$MODDIR/tools/netmon.sh" ] && NETMON_FORCE_STOP=1 sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1
[ -f "$MODDIR/vpnshare.sh" ] && sh "$MODDIR/vpnshare.sh" teardown >/dev/null 2>&1

# 4b) 最后再 flush netctl：netmon dns off / vpnshare teardown 退出时可能触发过 reconcile，
#     必须等它们都停了之后再收（AHCTL 链/钩子、受管 ip rule/work 2001、旧版规则一并清）。
sleep 1
if [ -f "$MODDIR/tools/netctl.sh" ]; then
  sh "$MODDIR/tools/netctl.sh" flush >/dev/null 2>&1
else
  while ip rule del pref 20450 2>/dev/null; do :; done
  ip route flush table 2001 2>/dev/null
  while ip rule del pref 12550 2>/dev/null; do :; done
fi

rm -f /data/local/tmp/tunshare.failopen /data/local/tmp/vpn.health /data/local/tmp/stability.events 2>/dev/null
# 发布完整性外部文件：external witness、基线标记（/data/adb）、service.d 守卫、alert，
# 以及 legacy witness / 基线标记 state 镜像
_ah_cleanup_release_files
rm -rf /data/local/tmp/ah_state /data/local/tmp/ah_supervisor 2>/dev/null
rm -f /data/local/tmp/ah_supervisor.pid /data/local/tmp/ah_supervisor.lock /data/local/tmp/stabilityd.pid /data/local/tmp/netwatch.pid /data/local/tmp/auto_hotspot.vpn.off 2>/dev/null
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
