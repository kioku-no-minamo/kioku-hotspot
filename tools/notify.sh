#!/system/bin/sh
# tools/notify.sh —— 常驻状态通知（本模块自带 App 发原生通知）+ 压掉系统热点通知
#
#   sh tools/notify.sh tick    发/更新通知（守护每轮调用，幂等）
#   sh tools/notify.sh off     撤掉通知并解除 snooze（卸载前调用）
#
# 不依赖 Termux:API：状态通过 am start-foreground-service 推给 com.kiokunominamo.autohotspot。
# 通知文案跟随系统语言（zh / ja / en），可用 AH_LANG 强制指定。
MODDIR=$(cd "${0%/*}/.." && pwd)
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
: "${NOTIFY:=1}"
: "${NOTIFY_HIDE_SYSTEM:=1}"

PKG=com.kiokunominamo.autohotspot
T=${AH_TMP_DIR:-/data/local/tmp}
NETT="$T/auto_hotspot.net"
NOTIFY_STATE="$T/auto_hotspot.notify.state"
# 热点开启时的周期刷新下限（秒）；状态/倒计时分钟桶变化会立即刷新。
# 热点关闭时不周期刷新（只发首次待机），因此保持安静、省电。
NOTIFY_REFRESH_SEC=${NOTIFY_REFRESH_SEC:-60}
SYSKEY="0|android|0|null|1000"

case "${1:-tick}" in
  off)
    am stop-service -n "$PKG/.StatusService" >/dev/null 2>&1
    cmd notification unsnooze "$SYSKEY" >/dev/null 2>&1
    rm -f "$NOTIFY_STATE" 2>/dev/null
    exit 0
    ;;
esac

# 语言 + 模块卡片描述跟随系统
LNG=$(sh "$MODDIR/tools/l10n.sh" lang 2>/dev/null)
case "$LNG" in zh|ja|en) ;; *) LNG=en ;; esac
sh "$MODDIR/tools/l10n.sh" desc >/dev/null 2>&1

[ "$NOTIFY" = "1" ] || exit 0
case "$(pm list packages "$PKG" 2>/dev/null)" in *"$PKG"*) true;; *) false;; esac || exit 0

# ---- 读状态 ----
st=$(sh "$MODDIR/webroot/api.sh" status 2>/dev/null)
g() { echo "$st" | grep -m1 "^$1=" | cut -d= -f2-; }
alive=$(g alive); force=$(g force); ap=$(g ap); ncli=$(g clients)
lvl=$(g batt_level); bat=$(g batt_temp); vrules=$(g vpn_rules); vif=$(g vpn_iface)
voff=$(g vpn_off); vstate=$(g vpn_state)
until=$(g force_until); case "$until" in ''|*[!0-9]*) until=0 ;; esac
fsrc=$(g force_src)
now=$(date +%s)
left=0
if [ "$force" = "1" ] && [ "$until" -gt "$now" ] 2>/dev/null; then left=$((until - now)); fi

hr() {
  b=${1:-0}
  if [ "$b" -ge 1048576 ]; then
    awk -v b="$b" 'BEGIN{printf "%.1f MB/s", b/1048576}'
  elif [ "$b" -ge 1024 ]; then
    awk -v b="$b" 'BEGIN{printf "%.0f kB/s", b/1024}'
  else
    printf '%d B/s' "$b"
  fi
}

# ---- 节流（2.08）：省电 + 热点未开启时不周期刷新 ----
# - 热点开着：状态/倒计时分钟桶/客户端数/VPN 变化立即刷新；否则最多每 NOTIFY_REFRESH_SEC 秒一次。
# - 热点关着：只发首次待机（或强制状态变化时一次），之后同样的待机状态直接退出、不碰 am。
last_ts=0; last_sig=""
if [ -f "$NOTIFY_STATE" ]; then
  { IFS= read -r last_ts; IFS= read -r last_sig; } < "$NOTIFY_STATE" 2>/dev/null
fi
case "$last_ts" in ''|*[!0-9]*) last_ts=0 ;; esac
if [ -n "$ap" ]; then
  _bucket=0
  [ "$left" -gt 0 ] && _bucket=$(( (left + 59) / 60 ))
  _sig="on|$force|$alive|${ncli:-0}|$_bucket|$vstate|$fsrc"
  _age=$((now - last_ts))
  if [ "$_sig" = "$last_sig" ] && [ "$_age" -ge 0 ] && [ "$_age" -lt "$NOTIFY_REFRESH_SEC" ]; then
    exit 0
  fi
else
  _sig="off|$force"
  if [ -n "$last_sig" ] && [ "$_sig" = "$last_sig" ] && [ "$now" -ge "$last_ts" ]; then
    exit 0
  fi
fi

# ---- 速率：AP 接口字节计数，两次采样平均 ----
up="—"; down="—"
if [ -n "$ap" ] && [ -r "/sys/class/net/$ap/statistics/rx_bytes" ]; then
  now=$(date +%s)
  rx=$(cat "/sys/class/net/$ap/statistics/rx_bytes" 2>/dev/null)
  tx=$(cat "/sys/class/net/$ap/statistics/tx_bytes" 2>/dev/null)
  set -- $(cat "$NETT" 2>/dev/null)
  pts=$1; prx=$2; ptx=$3
  case "$pts" in ''|*[!0-9]*) pts="" ;; esac
  case "$prx" in ''|*[!0-9]*) prx="" ;; esac
  case "$ptx" in ''|*[!0-9]*) ptx="" ;; esac
  if [ -n "$pts" ] && [ -n "$prx" ] && [ -n "$ptx" ] && [ "$((now - pts))" -gt 0 ]; then
    dt=$((now - pts)); drx=$((rx - prx)); dtx=$((tx - ptx))
    [ "$drx" -lt 0 ] && drx=0
    [ "$dtx" -lt 0 ] && dtx=0
    up=$(hr $((drx / dt))); down=$(hr $((dtx / dt)))
  fi
  echo "$now $rx $tx" > "$NETT"
fi

vpn="—"
case "${vrules:-0}" in
  ''|*[!0-9]*) ;;
  *) [ "$vrules" -gt 0 ] && vpn="VPN ${vif:-?}" ;;
esac
# 1.84：VPN 应在线（用户没关 vpn_off=1）但状态不是 on / 状态缺失 → 常驻通知直接显示未连接，
# 不再只靠「VPN tun0」/「—」让用户猜。vpn_state 形如 `want=1 state=on tun=tun0 dns=…`。
if [ "${voff:-0}" != "1" ]; then
  case "$vstate" in
    *want=1*)
      case "$vstate" in
        *state=on*) ;;
        *) case "$LNG" in
             zh) vpn="VPN 未连接" ;;
             ja) vpn="VPN 未接続" ;;
             *)  vpn="VPN disconnected" ;;
           esac ;;
      esac ;;
  esac
fi

cd_title=""; cd_note=""
if [ "$force" = "1" ] && [ "$left" -gt 0 ]; then
  mins=$(( (left + 59) / 60 ))
  case "$LNG" in
    zh) cd_title=" · 剩 ${mins} 分"; cd_note="自动关闭：约剩 ${mins} 分钟" ;;
    ja) cd_title=" · 残り ${mins} 分"; cd_note="自動終了まで約 ${mins} 分" ;;
    *) cd_title=" · ${mins}m left"; cd_note="Auto-off in ~${mins} min" ;;
  esac
fi

n=${ncli:-0}; L=${lvl:-?}; T=${bat:-?}
if [ -n "$ap" ]; then
  case "$LNG" in
    zh)
      if [ "$force" = "1" ]; then title="强制模式 · $n 台${cd_title}"; else title="热点已开 · $n 台"; fi
      text="↓ $down    ↑ $up"
      big="$ap · 客户端 $n 台 · $vpn
↓ 下载 $down    ↑ 上传 $up
电量 $L% · 电池 $T℃"
      b1="打开 WebUI"
      if [ "$force" = "1" ]; then b2t="退出强制"; else b2t="强制打开"; fi
      ;;
    ja)
      if [ "$force" = "1" ]; then title="強制モード · $n 台${cd_title}"; else title="稼働中 · $n 台"; fi
      text="↓ $down    ↑ $up"
      big="$ap · クライアント $n 台 · $vpn
↓ ダウンロード $down    ↑ アップロード $up
バッテリー $L% · $T℃"
      b1="WebUI を開く"
      if [ "$force" = "1" ]; then b2t="強制解除"; else b2t="強制オン"; fi
      ;;
    *)
      if [ "$force" = "1" ]; then title="Force mode · $n${cd_title}"; else title="Hotspot on · $n"; fi
      text="↓ $down    ↑ $up"
      big="$ap · $n client(s) · $vpn
↓ down $down    ↑ up $up
Battery $L% · $T℃"
      b1="Open WebUI"
      if [ "$force" = "1" ]; then b2t="Exit force"; else b2t="Force on"; fi
      ;;
  esac
  if [ "$force" = "1" ]; then b2a=force_off; else b2a=force_on; fi
else
  # 2.08：热点未开启时只显示静态待机状态（不随电量/时间刷新；周期 tick 在 throttle 早退）。
  case "$LNG" in
    zh)
      title="热点待命"; text="打开 WebUI 或开启强制模式"
      big="条件未满足，热点保持关闭
点下方按钮打开 WebUI 或开启强制模式"
      b1="打开 WebUI"
      if [ "$force" = "1" ]; then b2t="退出强制"; else b2t="强制打开"; fi
      ;;
    ja)
      title="待機中"; text="WebUI または強制モードを開く"
      big="条件を満たしていないため停止中
下のボタンから WebUI を開くか強制モードを有効化"
      b1="WebUI を開く"
      if [ "$force" = "1" ]; then b2t="強制解除"; else b2t="強制オン"; fi
      ;;
    *)
      title="Hotspot standby"; text="Open WebUI or Force Mode"
      big="Conditions not met, hotspot stays off
Use the buttons below to open WebUI or enable Force Mode"
      b1="Open WebUI"
      if [ "$force" = "1" ]; then b2t="Exit force"; else b2t="Force on"; fi
      ;;
  esac
  if [ "$force" = "1" ]; then b2a=force_off; else b2a=force_on; fi
fi

[ -n "$ap" ] && [ -n "$cd_note" ] && big="$big
$cd_note"
_standby=0; [ -z "$ap" ] && _standby=1

# 用前台服务持有通知：后台 App 会被 ColorOS 冻住，普通广播到不了
if am start-foreground-service -n "$PKG/.StatusService" \
  --es title "$title" --es text "$text" --es big "$big" \
  --es b1 "$b1" --es b1a open \
  --es b2 "$b2t" --es b2a "$b2a" --es standby "$_standby" >/dev/null 2>&1; then
  printf '%s\n%s\n' "$now" "$_sig" > "$NOTIFY_STATE" 2>/dev/null
  if [ "$NOTIFY_HIDE_SYSTEM" = "1" ] && [ -n "$ap" ]; then
    cmd notification snooze --for 3600000 "$SYSKEY" >/dev/null 2>&1
  fi
fi
exit 0
