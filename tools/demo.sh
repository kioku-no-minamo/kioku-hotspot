#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# tools/demo.sh —— 展示模式（只影响运行时，不写任何配置）
#
#   开：暂停模块的全部功能。顺序照 uninstall.sh（它是验证过的）：
#       先挡掉 service.sh 的父循环，再停会互相拉起的监督树，最后停 daemon /
#       中转 / sing-box / DNS 代理 / VIP，并撤掉 20450、2001、12550。
#       **不动热点本身**——演示时多半还靠这台热点联网，关了会把自己断掉。
#   关：清标志 + 重新拉起 service.sh 与 restart.sh，恢复正常工作。
#
#   标志 /data/local/tmp/ah_demo：service.sh 与 restart.sh 启动时都会清掉，
#   所以「模块重启（重启手机 / 重启守护）」会自动退出展示模式。
#
#   用法：demo.sh on|off|status|stop
MODDIR=$(cd "${0%/*}/.." && pwd)
FLAG=/data/local/tmp/ah_demo
SVC_STOP=/data/local/tmp/auto_hotspot.service.stop
LOG=/data/local/tmp/auto_hotspot.log
log() { echo "[$(date '+%m-%d %H:%M:%S')] [demo] $*" >> "$LOG"; }

stop_tools() {
  for s in stabilityd-guard.sh stabilityd-super.sh stabilityd.sh netwatch.sh \
           proxy_keepalive.sh connlog.sh; do
    [ -f "$MODDIR/tools/$s" ] && sh "$MODDIR/tools/$s" stop >/dev/null 2>&1
  done
}

# 只靠 pid 文件停不干净：多代进程会互相拉起（guard→super→stabilityd），
# pid 文件还可能是旧的。这里按 cmdline 扫，且反复扫几轮直到没有为止。
kill_module_procs() {
  local round=0 any p cmd
  while [ "$round" -lt 8 ]; do
    any=0
    for d in /proc/[0-9]*; do
      p=${d#/proc/}
      case "$p" in ''|*[!0-9]*) continue ;; esac
      [ "$p" = "$$" ] && continue
      [ "$p" = "$PPID" ] && continue
      [ -r "$d/cmdline" ] || continue          # 进程可能刚好退出，别刷 stderr
      cmd=$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ') || continue
      case "$cmd" in
        *demo.sh*) continue ;;
        *"/data/adb/modules/auto_hotspot/"*|*"/tunshare/sing-box"*)
          kill "$p" 2>/dev/null; any=1 ;;
      esac
    done
    [ "$any" = "0" ] && return 0
    sleep 1
    round=$((round + 1))
  done
  return 0
}

demo_on() {
  [ -f "$FLAG" ] && { echo OK; return 0; }
  : > "$FLAG"
  : > "$SVC_STOP"                     # 关键：否则 service.sh 会在 2 秒内把 daemon 拉回来
  log "demo mode on: pausing all module functions"

  stop_tools
  kill_module_procs

  if [ -f "$MODDIR/tools/dhcpdns.sh" ]; then sh "$MODDIR/tools/dhcpdns.sh" stop >/dev/null 2>&1; fi
  if [ -f "$MODDIR/tools/vipmap.sh" ]; then sh "$MODDIR/tools/vipmap.sh" stop >/dev/null 2>&1; fi

  while ip rule del pref 20450 2>/dev/null; do :; done
  ip route flush table 2001 2>/dev/null
  while ip rule del pref 12550 2>/dev/null; do :; done
  p=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null

  [ -f "$MODDIR/tools/netmon.sh" ] && NETMON_FORCE_STOP=1 sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1
  [ -f "$MODDIR/vpnshare.sh" ] && sh "$MODDIR/vpnshare.sh" teardown >/dev/null 2>&1

  echo OK
}

demo_off() {
  rm -f "$FLAG" "$SVC_STOP"
  log "demo mode off: restoring module functions"
  # 先把父监督拉回来，再用 restart.sh 立刻把 daemon / 中转 / netwatch 起起来。
  # 两个都放后台：restart.sh 万一自己卡住，也不能把开关和调用它的会话拖死
  # （曾经因为 netwatch 落成前台，restart.sh 和 demo.sh off 一起挂了 15 小时）。
  if [ -f "$MODDIR/service.sh" ]; then
    setsid sh "$MODDIR/service.sh" </dev/null >/dev/null 2>&1 &
  fi
  if [ -f "$MODDIR/tools/restart.sh" ]; then
    setsid sh "$MODDIR/tools/restart.sh" </dev/null >/dev/null 2>&1 &
  else
    setsid "$MODDIR/daemon.sh" </dev/null >/dev/null 2>&1 &
  fi
  # 只等到 daemon 出现为止（最多 20 秒），不无条件等 restart.sh 退出
  i=0
  while [ "$i" -lt 40 ]; do
    p=$(cat /data/local/tmp/auto_hotspot.pid 2>/dev/null)
    if [ -n "$p" ] && [ -d "/proc/$p" ]; then break; fi
    sleep 0.5
    i=$((i + 1))
  done
  echo OK
}

case "${1:-status}" in
  on)     demo_on ;;
  off)    demo_off ;;
  status) [ -f "$FLAG" ] && echo 1 || echo 0 ;;
  stop)   rm -f "$FLAG" "$SVC_STOP" ;;      # 开机/重启时静默清除
  data)
    # 彩蛋：模块目录里的 demo.conf 可以自定义所有演示数据。
    # 用 awk 只挑 DEMO_* 行，**不 source**——演示文件没有理由能执行命令。
    [ -f "$MODDIR/demo.conf" ] || exit 0
    [ "$(wc -c < "$MODDIR/demo.conf" 2>/dev/null | tr -d ' ')" -le 65536 ] 2>/dev/null || exit 0
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*DEMO_[A-Z0-9_]+[[:space:]]*=/ {
        k = $0; sub(/^[[:space:]]+/, "", k); sub(/[[:space:]]*=.*$/, "", k)
        v = $0; sub(/^[^=]*=/, "", v); sub(/[[:space:]]+$/, "", v)
        print k "=" v
      }' "$MODDIR/demo.conf" 2>/dev/null
    ;;
  *) echo "用法: demo.sh on|off|status|stop|data" >&2; exit 2 ;;
esac
