#!/system/bin/sh
# 接口事件守护（P1）：ip monitor link 一旦发现热点/USB 接口消失，
# 立刻撤掉它对应的 20450，不等 tunshare 的 2 秒轮询。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/netwatch.pid
TABLE=2001
PREF=20450
FALLBACK_DNS=223.5.5.5

read_cfg() {
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  FALLBACK_DNS=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
}

log() { echo "[$(date '+%m-%d %H:%M:%S')] [netwatch] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
usb_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] && case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}
share_ifaces() {
  local list="" i
  i=$(ap_iface); [ -n "$i" ] && list="$i"
  for i in $(usb_ifaces); do
    case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
  done
  echo $list
}
iface_up() {
  local o f
  o=$(ip link show "$1" 2>/dev/null | head -1)
  f=${o#*<}; f=${f%%>*}
  case ",$f," in
    *",UP,"*) return 0 ;;
    *) return 1 ;;
  esac
}
clear_all() {
case "$(ip rule 2>/dev/null)" in *"$PREF:"*) true;; *) false;; esac || return 0
  while ip rule del pref "$PREF" 2>/dev/null; do :; done
  ip route flush table "$TABLE" 2>/dev/null
  [ -f /data/local/tmp/tunshare.failopen ] \
    || printf 'dns=%s cell=%s\n' "$FALLBACK_DNS" "$(ip route show table all 2>/dev/null | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev"&&$(i+1)~/^(rmnet|ccmni|wwan|pdp)/){print $(i+1);exit}}')" \
       > /data/local/tmp/tunshare.failopen
  log "all shared interfaces gone; withdrew $PREF/$TABLE"
}

if [ "${1:-}" = "stop" ]; then
  p=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$p" ]; then
    for c in $(pgrep -P "$p" 2>/dev/null); do kill "$c" 2>/dev/null; done
    kill "$p" 2>/dev/null
    # netwatch 由 setsid 启动，负 PID 结束整个进程组（含 ip monitor/while）
    kill -TERM -- "-$p" 2>/dev/null
  fi
  rm -f "$PIDF"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] \
     && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"netwatch"*) true;; *) false;; esac; then
    exit 0
  fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
trap 'for c in $(pgrep -P $$ 2>/dev/null); do kill "$c" 2>/dev/null; done; rm -f "$PIDF"; exit 0' TERM INT
log "started (ip monitor link)"

read_cfg
ip monitor link 2>/dev/null | while read -r _line; do
  for i in $(ip rule 2>/dev/null | awk '/^20450:/ { for (n=1; n<=NF; n++) if ($n == "iif") { print $(n+1); break } }' | sort -u); do
    if ! iface_up "$i"; then
      ip rule del pref "$PREF" iif "$i" 2>/dev/null && log "interface $i gone; withdrew $PREF alone"
    fi
  done
  [ -z "$(share_ifaces)" ] && clear_all
done
