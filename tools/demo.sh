#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# tools/demo.sh —— 展示模式（只影响运行时，不写任何配置）
#
#   开：暂停模块的全部功能。停唯一的 supervisor（它按顺序 TERM→KILL 并回收
#       daemon / tunshare / stabilityd / netwatch / connlog / proxy_keepalive / cpuwatch
#       以及已记录的 sing-box、5354 dnsmasq 等后代），再清理规则 / DNS 代理 / VIP。
#       **不动热点本身**——演示时多半还靠这台热点联网，关了会把自己断掉。
#   关：清标志 + 通过 supervisor.sh start 拉起整套常驻进程。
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

demo_on() {
  [ -f "$FLAG" ] && { echo OK; return 0; }
  : > "$FLAG"
  log "demo mode on: pausing all module functions"

  # 唯一监督层：stop 会按顺序 TERM→KILL 并回收所有常驻子进程与已确认后代。
  if [ -f "$MODDIR/tools/supervisor.sh" ]; then
    sh "$MODDIR/tools/supervisor.sh" stop >/dev/null 2>&1
  fi

  if [ -f "$MODDIR/tools/dhcpdns.sh" ]; then sh "$MODDIR/tools/dhcpdns.sh" stop >/dev/null 2>&1; fi
  if [ -f "$MODDIR/tools/vipmap.sh" ]; then sh "$MODDIR/tools/vipmap.sh" stop >/dev/null 2>&1; fi

  p=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null

  [ -f "$MODDIR/tools/netmon.sh" ] && NETMON_FORCE_STOP=1 sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1
  [ -f "$MODDIR/vpnshare.sh" ] && sh "$MODDIR/vpnshare.sh" teardown >/dev/null 2>&1
  # 等上述退出/对账落定，再由唯一 writer 把 AHCTL 链/钩子、受管 ip rule、table 2001 全收掉
  sleep 1
  [ -f "$MODDIR/tools/netctl.sh" ] && sh "$MODDIR/tools/netctl.sh" flush >/dev/null 2>&1

  echo OK
}

demo_off() {
  rm -f "$FLAG" "$SVC_STOP"
  log "demo mode off: restoring module functions"
  # supervisor start 自己会 setsid 脱离调用者会话；再放后台，保证 demo.sh off
  # 不会被启动过程拖住。等 daemon 的 pid 出现（最多 20 秒）。
  if [ -f "$MODDIR/tools/supervisor.sh" ]; then
    setsid sh "$MODDIR/tools/supervisor.sh" start </dev/null >/dev/null 2>&1 &
  fi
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
