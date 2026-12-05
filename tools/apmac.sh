#!/system/bin/sh
# tools/apmac.sh —— 把热点 AP 的 MAC 固定下来
#
# 为什么：Android 13+ 的 SoftAP 默认 MacRandomizationSetting=NON_PERSISTENT(2)，
# 每次开热点都会重建 netdev 并掷一枚新的随机 MAC。而本模块把手机的固定地址
# （PHONE_ALIAS_IP）钉在这张脸上 —— 客户端每次重连看到的都是「网关 IP 的 MAC
# 变了」，火绒 / 360 直接按 ARP 欺骗（网关欺骗）报警。
#
# 做法：改 SoftAP 配置存储里的 MacRandomizationSetting → PERSISTENT(1)，框架下次
# 开热点就用 PersistentRandomizedMacAddress 那个固定值。这个文件只在 Wi-Fi 服务
# 启动时读一次，所以由 post-fs-data.sh 在开机早期改它，装完重启一次即永久生效；
# 运行中改的话要重启（或重启 Wi-Fi 服务）才生效。
#
# 有些驱动不让运行期改接口 MAC（这台 OnePlus 的 QTI 驱动直接返回 524），
# 所以「改存储」是主路径，「改接口」只是 daemon 里的兜底（见 daemon.sh 的 ap_pin_mac）。
#
# 用法: apmac.sh status | on | off | apply

MODDIR=$(cd "${0%/*}/.." && pwd)
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf"
: "${PHONE_AP_MAC_STABLE:=1}"

STORE=/data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml
BACKUP=/data/local/tmp/ah_softap_store.orig.xml
LOG=/data/local/tmp/auto_hotspot.log

log() { echo "[$(date '+%m-%d %H:%M:%S')] [apmac] $*" >> "$LOG"; }

AP_IF() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' | head -1 | cut -d: -f2 | tr -d ' '
}

store_val() {
  sed -n 's|^<int name="MacRandomizationSetting" value="\([0-9]*\)" */>|\1|p' "$STORE" 2>/dev/null | head -1
}
persist_mac() {
  sed -n 's|.*<string name="PersistentRandomizedMacAddress">\(.*\)</string>.*|\1|p' "$STORE" 2>/dev/null | head -1
}

# 改写一行，用「先写临时文件再 cat 覆盖」的方式保住属主与 SELinux 上下文
# （sed -i 会新建 inode，/data/misc/apexdata 下的文件不能丢 apex_system_server_data_file）
set_val() {
  local v="$1" tmp=/data/local/tmp/ah_softap_store.$$
  sed "s|^<int name=\"MacRandomizationSetting\" value=\"[0-9]*\" */>|<int name=\"MacRandomizationSetting\" value=\"$v\" />|" \
      "$STORE" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  grep -q "<int name=\"MacRandomizationSetting\" value=\"$v\" />" "$tmp" || { rm -f "$tmp"; return 2; }
  cat "$tmp" > "$STORE" 2>/dev/null || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  return 0
}

case "${1:-status}" in
  apply)
    [ "$PHONE_AP_MAC_STABLE" = "1" ] || {
      log "· AP MAC pin off (PHONE_AP_MAC_STABLE=0)"
      exit 0
    }
    [ -f "$STORE" ] || { log "· softap config store not found, skip"; exit 0; }
    [ -f "$BACKUP" ] || { cp -f "$STORE" "$BACKUP" 2>/dev/null; chmod 600 "$BACKUP" 2>/dev/null; }
    case "$(store_val)" in
      1) log "· AP MAC already persistent" ;;
      2)
        if set_val 1; then
          log "✓ AP MAC randomization → persistent ($(persist_mac))"
        else
          log "✗ cannot edit softap config store (rc=$?)"
        fi
        ;;
      *) log "· MacRandomizationSetting not \"2\" ($(store_val)), left untouched" ;;
    esac
    ;;
  on)
    [ -f "$STORE" ] || { echo "✗ 找不到 $STORE"; exit 1; }
    [ -f "$BACKUP" ] || { cp -f "$STORE" "$BACKUP" 2>/dev/null; chmod 600 "$BACKUP" 2>/dev/null; }
    if set_val 1; then
      echo "✓ 已改为持久随机 MAC（$(persist_mac)）"
      echo "  下次开热点生效；若当前热点已开着，重启一次手机（或重启 Wi-Fi 服务）最稳"
      log "✓ AP MAC randomization → persistent (manual)"
    else
      echo "✗ 改不了（rc=$?），本机型可能不是 AOSP 的 SoftAP 存储"
      exit 1
    fi
    ;;
  off)
    [ -f "$STORE" ] || { echo "✗ 找不到 $STORE"; exit 1; }
    if set_val 2; then
      echo "✓ 已恢复系统默认（每次开热点随机 MAC）"
      log "· AP MAC randomization → non-persistent (manual)"
    else
      echo "✗ 改不了（rc=$?）"
      exit 1
    fi
    ;;
  status)
    v=$(store_val)
    case "$v" in
      0) m="NONE（用硬件 MAC，固定）" ;;
      1) m="PERSISTENT（固定）" ;;
      2) m="NON_PERSISTENT（每次开热点都换）" ;;
      *) m="未知" ;;
    esac
    echo "SoftAP MacRandomizationSetting : ${v:-?}  $m"
    echo "持久随机 MAC                   : $(persist_mac)"
    echo "当前 AP 接口                   : $(AP_IF)"
    ifc=$(AP_IF)
    [ -n "$ifc" ] && echo "接口当前 MAC                   : $(cat "/sys/class/net/$ifc/address" 2>/dev/null)"
    echo "PHONE_AP_MAC_STABLE            : ${PHONE_AP_MAC_STABLE:-1}"
    ;;
  *)
    echo "用法: apmac.sh status | on | off | apply" >&2
    exit 2
    ;;
esac
