#!/system/bin/sh
# 热点透明共享（内嵌 auto_hotspot）：客户端 -> sb0 -> 本机 socket -> 上游 VPN
#
# 为什么要中转：上游 VPN 的引擎按"流的归属 uid"过滤，热点转发的包没有 uid 会被丢弃。
# 所以客户端流量先进 sb0（sing-box），由 sing-box 以本机 socket 重新发起。
#
# 可配置项（config.conf，WebUI 的「热点中转」页可直接改）：
#   SB_UID=0          sing-box 运行 uid。0 = root（默认）；非 0 会用 bin/sbwrap 降权，
#                     便于在上游 VPN 的分应用列表里勾选，但要求该 uid 在其放行列表内。
#   SB_PATH_CHECK=1   每轮自检该 uid 的出口是否真的落在上游 VPN 接口上；不在就告警并
#                     暂停共享（fail-closed），避免"静默直连"。
MODDIR=$(cd "$(dirname "$0")" && pwd)
CONF="$MODDIR/conf/singbox.json"
BIN="$MODDIR/bin/sing-box"
WRAP="$MODDIR/bin/sbwrap"
BAK=/data/adb/tunshare.bak
LOG=/data/local/tmp/tunshare.log
PIDF=/data/local/tmp/tunshare.pid
STAGE=/data/local/tmp/tunshare
IFACE=wlan2
TABLE=2001
PREF=20450
SB_UID=0
SB_PATH_CHECK=1
VIF=tun0

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# ---- 单实例守卫 ----
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ] && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q tunshare; then
    exit 0
  fi
fi
echo $$ > "$PIDF"

# ---- 读配置（每轮重读，WebUI 改完最多 10 秒生效）----
load_cfg() {
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  # SB_UID 三种写法：0 = root；companion = 自动取模块自带 App 的 uid；其它数字直接用
  SB_COMPANION_PKG=${SB_COMPANION_PKG:-com.m.autohotspot}
  SB_UID_RAW=${SB_UID:-0}
  case "$SB_UID_RAW" in
    0|companion) : ;;
    ''|*[!0-9]*) SB_UID_RAW=0 ;;
    *) [ "$SB_UID_RAW" -gt 99999 ] 2>/dev/null && SB_UID_RAW=0 ;;
  esac
  SB_UID=$(resolve_uid "$SB_UID_RAW")
  SB_PATH_CHECK=${SB_PATH_CHECK:-1}
  SB_REQUIRE_VPN=${SB_REQUIRE_VPN:-0}
  VIF=${VPN_SHARE_IFACE:-tun0}
  [ -n "$VIF" ] || VIF=tun0
}

# companion = 模块自带 App 的 uid。重装/恢复出厂后 uid 会变，所以每次现查并缓存。
CUID=""
resolve_uid() {
  case "$1" in
    companion)
      if [ -z "$CUID" ]; then
        CUID=$(pm list packages -U 2>/dev/null | sed -n "s|^package:${SB_COMPANION_PKG} uid:\([0-9]*\)$|\1|p" | head -1)
        case "$CUID" in ''|*[!0-9]*) CUID="" ;; esac
        if [ -n "$CUID" ]; then
          log "companion App（$SB_COMPANION_PKG）的 uid = $CUID"
        else
          log "! 找不到 companion App（$SB_COMPANION_PKG）的 uid，回落 root 运行"
        fi
      fi
      echo "${CUID:-0}" ;;
    *) echo "$1" ;;
  esac
}

# ---- 开机钩子（service.sh 的 exec 之前插入）----
hook_service() {
  S="$MODDIR/service.sh"
  [ -f "$S" ] || return 0
  grep -q "tunshare-hook" "$S" 2>/dev/null && return 0
  line='[ -x "$MODDIR/tunshare.sh" ] && setsid "$MODDIR/tunshare.sh" >/dev/null 2>&1 &  # tunshare-hook'
  awk -v L="$line" '/tunshare-hook/{next} /^exec .*daemon\.sh/ && !d {print L; d=1} {print}' "$S" > "$S.new" 2>/dev/null \
    && mv -f "$S.new" "$S" && chmod 755 "$S" && log "已写入 service.sh 启动钩子"
}

# ---- 自愈：模块目录被升级覆盖后从备份恢复 ----
heal() {
  [ -d "$MODDIR/bin" ]  || mkdir -p "$MODDIR/bin"  2>/dev/null
  [ -d "$MODDIR/conf" ] || mkdir -p "$MODDIR/conf" 2>/dev/null
  if [ ! -s "$BIN" ]; then
    ln -f "$BAK/sing-box" "$BIN" 2>/dev/null || cp -f "$BAK/sing-box" "$BIN" 2>/dev/null && {
      chmod 755 "$BIN"; log "已恢复 sing-box 二进制"; }
  fi
  [ -s "$WRAP" ] || { ln -f "$BAK/sbwrap" "$WRAP" 2>/dev/null || cp -f "$BAK/sbwrap" "$WRAP" 2>/dev/null; chmod 755 "$WRAP" 2>/dev/null; }
  [ -s "$CONF" ] || cp -f "$BAK/singbox.json" "$CONF" 2>/dev/null
  [ -s "$MODDIR/tunshare.sh" ] || { cp -f "$BAK/tunshare.sh" "$MODDIR/tunshare.sh" 2>/dev/null; chmod 755 "$MODDIR/tunshare.sh"; log "已恢复脚本"; }
  hook_service
}

hotspot_up() { ip -4 addr show "$IFACE" 2>/dev/null | grep -q "inet 192.168.1.1/"; }
sb_up()      { pidof sing-box >/dev/null 2>&1; }
cur_uid()    { cat "$STAGE/sb.uid" 2>/dev/null || echo 0; }

# 降权运行需要一份目标 uid 能读到的副本：/data/adb 是 root 专属，进不去
stage_for_uid() {
  mkdir -p "$STAGE" 2>/dev/null || return 1
  chmod 755 "$STAGE" 2>/dev/null
  # /data/adb 与 /data/local/tmp 常是不同挂载点，硬链接会失败；83 MB 不能每次重启都拷，
  # 所以用「大小+mtime」做签名，源没变就复用已有副本。
  sig=$(ls -l "$BIN" 2>/dev/null | awk '{print $5"_"$6"_"$7"_"$8}')
  if [ -x "$STAGE/sing-box" ] && [ "$(cat "$STAGE/.sig" 2>/dev/null)" = "$sig" ]; then
    :
  else
    cp -f "$BIN" "$STAGE/sing-box" 2>/dev/null || return 1
    echo "$sig" > "$STAGE/.sig" 2>/dev/null
  fi
  cp -f "$WRAP" "$STAGE/sbwrap" 2>/dev/null || return 1
  cp -f "$CONF" "$STAGE/singbox.json" 2>/dev/null || return 1
  chmod 755 "$STAGE/sing-box" "$STAGE/sbwrap"
  chmod 644 "$STAGE/singbox.json"
  : > /data/local/tmp/singbox.log 2>/dev/null; chmod 666 /data/local/tmp/singbox.log 2>/dev/null
  return 0
}

start_sb() {
  sb_up && return 0
  if [ "$SB_UID" != 0 ]; then
    [ -x "$WRAP" ] || { log "! 缺 bin/sbwrap，回落 root 运行"; SB_UID=0; }
  fi
  if [ "$SB_UID" != 0 ]; then
    if ! stage_for_uid; then log "! 降权暂存失败，回落 root 运行"; SB_UID=0; fi
  fi
  if [ "$SB_UID" != 0 ]; then
    setsid "$STAGE/sbwrap" "$SB_UID" "$STAGE/sing-box" run -c "$STAGE/singbox.json" >/dev/null 2>&1 &
  else
    setsid "$BIN" run -c "$CONF" >/dev/null 2>&1 &
  fi
  echo "$SB_UID" > "$STAGE/sb.uid" 2>/dev/null
  local i=0
  while [ $i -lt 15 ]; do
    sleep 1; i=$((i+1))
    ip link show sb0 >/dev/null 2>&1 && sb_up && { log "sing-box 已启动 (uid $SB_UID, pid $(pidof sing-box))"; return 0; }
  done
  log "sing-box 启动失败 (uid $SB_UID)"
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

# 出口自检：该 uid 的默认路由是否真的落在上游 VPN 接口上
# 出口自检：该 uid 的默认路由是否真的落在上游 VPN 接口上
#   返回 0 = 正常；返回 1 = 需要暂停共享，原因写在 PAUSE_WHY
path_gate() {
  PAUSE_WHY=""
  [ "${SB_PATH_CHECK:-1}" = 1 ] || return 0
  if ! ip link show "$VIF" >/dev/null 2>&1; then
    if [ "${SB_REQUIRE_VPN:-0}" = 1 ]; then
      PAUSE_WHY="上游 VPN $VIF 未连接（SB_REQUIRE_VPN=1，宁可断网也不静默直连）"
      return 1
    fi
    return 0          # 默认：VPN 不在时客户端照旧走蜂窝
  fi
  out=$(ip route get 1.1.1.1 uid "$SB_UID" 2>/dev/null | head -1)
  case "$out" in *"dev $VIF"*) return 0 ;; esac
  PAUSE_WHY="uid $SB_UID 的出口不在 $VIF（可能在上游 VPN 的分应用列表里被排除）：$out"
  return 1
}

log "tunshare 启动（内嵌模式, MODDIR=$MODDIR）"
load_cfg
heal
state=""
while true; do
  load_cfg
  heal
  if hotspot_up; then
    if [ "$(cur_uid)" != "$SB_UID" ]; then
      log "· 运行 uid 变更（$(cur_uid) → $SB_UID），重启 sing-box"
      killall sing-box 2>/dev/null; sleep 2
    fi
    if start_sb; then
      if path_gate; then
        if apply_rules; then
          [ "$state" != up ] && { log "共享已生效"; state=up; }
        fi
      else
        if [ "$state" != paused ]; then
          clear_rules
          log "⚠ 已暂停共享：$PAUSE_WHY"
          log "  修好后自动恢复"
          state=paused
        fi
      fi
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
