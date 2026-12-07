#!/system/bin/sh
# 热点透明共享（内嵌 auto_hotspot）：客户端 -> sb0 -> 本机 socket(uid 0) -> 上游 VPN
MODDIR=$(cd "$(dirname "$0")" && pwd)
CONF="$MODDIR/conf/singbox.json"
BIN="$MODDIR/bin/sing-box"
BAK=/data/adb/tunshare.bak
LOG=/data/local/tmp/tunshare.log
PIDF=/data/local/tmp/tunshare.pid
IFACE=wlan2
TABLE=2001
PREF=20450

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# ---- 单实例守卫 ----
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q tunshare; then
    exit 0
  fi
fi
echo $$ > "$PIDF"

# ---- 开机钩子（service.sh 的 exec 之前插入）----
hook_service() {
  S="$MODDIR/service.sh"
  [ -f "$S" ] || return 0
  grep -q "tunshare-hook" "$S" 2>/dev/null && return 0
  line='[ -x "$MODDIR/tunshare.sh" ] && setsid "$MODDIR/tunshare.sh" >/dev/null 2>&1 &  # tunshare-hook'
  awk -v L="$line" '/tunshare-hook/{next} /^exec .*daemon\\.sh/ && !d {print L; d=1} {print}' "$S" > "$S.new" 2>/dev/null \
    && mv -f "$S.new" "$S" && chmod 755 "$S" && log "已写入 service.sh 启动钩子"
}

# ---- 自愈：模块目录被升级覆盖后从备份恢复 ----
heal() {
  [ -d "$MODDIR/bin" ]  || mkdir -p "$MODDIR/bin"  2>/dev/null
  [ -d "$MODDIR/conf" ] || mkdir -p "$MODDIR/conf" 2>/dev/null
  if [ ! -s "$BIN" ]; then
    if ln -f "$BAK/sing-box" "$BIN" 2>/dev/null || cp -f "$BAK/sing-box" "$BIN" 2>/dev/null; then
      chmod 755 "$BIN"; log "已恢复 sing-box 二进制"
    fi
  fi
  [ -s "$CONF" ] || { cp -f "$BAK/singbox.json" "$CONF" 2>/dev/null && log "已恢复配置"; }
  [ -s "$MODDIR/tunshare.sh" ] || { cp -f "$BAK/tunshare.sh" "$MODDIR/tunshare.sh" 2>/dev/null; chmod 755 "$MODDIR/tunshare.sh"; log "已恢复脚本"; }
  hook_service
}

hotspot_up() { ip -4 addr show "$IFACE" 2>/dev/null | grep -q "inet 192.168.1.1/"; }
sb_up()      { pidof sing-box >/dev/null 2>&1; }

start_sb() {
  sb_up && return 0
  setsid "$BIN" run -c "$CONF" >/dev/null 2>&1 &
  local i=0
  while [ $i -lt 15 ]; do
    sleep 1; i=$((i+1))
    ip link show sb0 >/dev/null 2>&1 && sb_up && { log "sing-box 已启动 (pid $(pidof sing-box))"; return 0; }
  done
  log "sing-box 启动失败"
  return 1
}

apply_rules() {
  ip link show sb0 >/dev/null 2>&1 || return 1
  ip route replace table $TABLE 0.0.0.0/1   dev sb0 2>/dev/null
  ip route replace table $TABLE 128.0.0.0/1 dev sb0 2>/dev/null
  ip rule 2>/dev/null | grep -q "^$PREF:" || { ip rule add pref $PREF from all iif "$IFACE" lookup $TABLE; log "已下发 ip rule $PREF"; }
  iptables -w 5 -C FORWARD -i "$IFACE" -o sb0 -j ACCEPT 2>/dev/null || iptables -w 5 -I FORWARD 1 -i "$IFACE" -o sb0 -j ACCEPT
  iptables -w 5 -C FORWARD -i sb0 -o "$IFACE" -j ACCEPT 2>/dev/null || iptables -w 5 -I FORWARD 1 -i sb0 -o "$IFACE" -j ACCEPT
  return 0
}

clear_rules() {
  ip rule 2>/dev/null | grep -q "^$PREF:" && { ip rule del pref $PREF 2>/dev/null; log "已撤销 ip rule $PREF"; }
  ip route flush table $TABLE 2>/dev/null
  iptables -w 5 -D FORWARD -i "$IFACE" -o sb0 -j ACCEPT 2>/dev/null
  iptables -w 5 -D FORWARD -i sb0 -o "$IFACE" -j ACCEPT 2>/dev/null
}

log "tunshare 启动（内嵌模式, MODDIR=$MODDIR）"
heal
state=""
while true; do
  heal
  if hotspot_up; then
    if start_sb && apply_rules; then
      [ "$state" != up ] && { log "共享已生效"; state=up; }
    fi
  else
    if [ "$state" != down ]; then
      clear_rules
      sb_up && { killall sing-box 2>/dev/null; log "热点关闭，sing-box 已停"; }
      state=down
    fi
  fi
  sleep 10
done
