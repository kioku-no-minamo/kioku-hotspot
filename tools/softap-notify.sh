#!/system/bin/sh
# softap-notify.sh —— 2.03：ColorOS 热点通知 / 流量统计轮询降载（docs/72、docs/73）
#
# 背景：ColorOS 的 OplusTetheringNotification 每 softap.notify.freq 秒（未设置时默认 3s）
# 调 OplusTetheringStatistician.getTotalTraffic() → NetworkStats.forceUpdate() + querySummary()
# → AOSP NetworkPolicy.MSG_UPDATE_INTERFACE_QUOTAS → netd BandwidthController remove/set quota
# → 重建 bw_costly_tun0 / bw_costly_rmnet_data6 → iptables-restore/ip6tables-restore 每 ~3s 重放，
# 残留在系统 netd（不是模块 netctl；docs/71/72）。
#
# 本工具把系统属性 softap.notify.freq 按模块高级配置 SOFTAP_NOTIFY_OPT 落地：
#   SOFTAP_NOTIFY_OPT=1（默认，开启）：softap.notify.freq=30  → 3s→30s，显著降载
#   SOFTAP_NOTIFY_OPT=0（关闭）      ：softap.notify.freq=3   → 恢复系统默认 3s
# 注意：Oplus 的 mFreq 只在「热点客户端数量变化（连上/断开）」或热点重启时读取并缓存；
# 仅 setprop 不会改变当前正在跑的 3s 定时器，所以提示语要说明「下次客户端重连/重启热点生效」。
# 调用点：service.sh 开机（热点/客户端连接前，持久化）、daemon 的 netmon_tick 每轮（配置热更新）、
# webroot/api.sh do_save（WebUI 保存后立即 setprop；仍等客户端重连/热点重启生效）。
#
# 用法：softap-notify.sh [apply|status|revert]
# 环境（测试可覆盖）：AH_CONF、LOG/AH_LOG、AH_STATE_DIR、SOFTAP_NOTIFY_ON_FREQ、SOFTAP_NOTIFY_OFF_FREQ

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH

case "$0" in */*) MODDIR=$(cd "${0%/*}/.." && pwd) ;; *) MODDIR=$(pwd) ;; esac
CONF=${AH_CONF:-$MODDIR/config.conf}
LOG=${LOG:-${AH_LOG:-/data/local/tmp/auto_hotspot.log}}
STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
ON_FREQ=${SOFTAP_NOTIFY_ON_FREQ:-30}
OFF_FREQ=${SOFTAP_NOTIFY_OFF_FREQ:-3}
ERRMARK="$STATE_DIR/softap_notify.err"

sn_log() { echo "[$(date '+%m-%d %H:%M:%S')] [notify] $*" >> "$LOG" 2>/dev/null; }

# 读配置；缺键/空/无法识别 → 默认开启（1），只有明确 0/off/false/no 才关闭。
sn_opt() {
  local v
  v=$(sed -n 's/^[[:space:]]*SOFTAP_NOTIFY_OPT=//p' "$CONF" 2>/dev/null | tail -1 | tr -d ' "\t\r' | tr 'A-Z' 'a-z')
  case "$v" in
    0|off|false|no) echo 0 ;;
    *) echo 1 ;;
  esac
}
sn_cur() { getprop softap.notify.freq 2>/dev/null | tr -d ' \t\r\n'; }
sn_want() {
  local opt; opt=$(sn_opt)
  if [ "$opt" = 1 ]; then echo "$ON_FREQ"; else echo "$OFF_FREQ"; fi
}

sn_apply() {
  command -v getprop >/dev/null 2>&1 && command -v setprop >/dev/null 2>&1 || return 0
  local opt want got old
  opt=$(sn_opt); want=$(sn_want); got=$(sn_cur)
  [ "$got" = "$want" ] && { rm -f "$ERRMARK" 2>/dev/null; return 0; }
  old=$got; [ -n "$old" ] || old=unset
  setprop softap.notify.freq "$want" 2>/dev/null || true
  got=$(sn_cur)
  if [ "$got" = "$want" ]; then
    rm -f "$ERRMARK" 2>/dev/null
    if [ "$opt" = 1 ]; then
      sn_log "热点通知降载开启：softap.notify.freq ${old} → ${want}（下次客户端重连/重启热点后生效）"
    else
      sn_log "热点通知降载关闭：softap.notify.freq ${old} → ${want}（系统默认；下次客户端重连/重启热点后生效）"
    fi
    return 0
  fi
  # setprop 失败（SELinux/ROM 限制）：同一 want 只记一行，避免每轮刷屏。
  if [ "$(cat "$ERRMARK" 2>/dev/null)" != "$want" ]; then
    printf '%s\n' "$want" > "$ERRMARK" 2>/dev/null
    sn_log "! 无法设置 softap.notify.freq=${want}（当前 ${got:-unset}；可能被 ROM 限制）"
  fi
  return 1
}

sn_status() {
  local opt cur want
  opt=$(sn_opt); cur=$(sn_cur); want=$(sn_want)
  printf 'SOFTAP_NOTIFY_OPT=%s softap.notify.freq=%s want=%s conf=%s\n' "$opt" "${cur:-unset}" "$want" "$CONF"
}

case "${1:-apply}" in
  apply|ensure) sn_apply; exit $? ;;
  status) sn_status; exit 0 ;;
  revert)
    if command -v setprop >/dev/null 2>&1; then setprop softap.notify.freq "$OFF_FREQ" 2>/dev/null || true; fi
    sn_status; exit 0 ;;
  *) echo "用法: softap-notify.sh apply|status|revert" >&2; exit 2 ;;
esac
