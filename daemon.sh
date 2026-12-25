#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 自动热点守护：充电+电量+温度+位置 条件满足时开启热点
MODDIR=${0%/*}
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
# 结构化状态/事件（tools/state.sh，写 daemon.json 与 events-*.jsonl）
[ -f "$MODDIR/tools/state.sh" ] && . "$MODDIR/tools/state.sh" 2>/dev/null
# 防御：配置缺失/旧版没有这些键时不能让 sleep "" 变成忙循环。
: "${POLL_INTERVAL:=30}"
case "${POLL_INTERVAL:-30}" in ''|*[!0-9]*|0) POLL_INTERVAL=30 ;; esac
: "${CLOSE_CONFIRM:=2}"
# 热点开着但连续 N 分钟没有客户端就自动关闭；0 / 留空 = 不启用
: "${IDLE_OFF_MIN:=0}"
: "${PHONE_AP_MAC_STABLE:=1}"
: "${PHONE_AP_MAC:=}"
# 1 = 关掉 Android 的 SoftAP 空闲超时（默认 10 分钟无客户端就关热点）。
# 模块持有热点时这是可用性问题：USB 共享还在，热点却被系统关掉。
: "${HOTSPOT_NO_IDLE_OFF:=1}"
# 日志轮转：按"字节数"触发。行数/年龄都依赖正确的内容和时钟，而实际踩过
# 一次开机时钟错乱（日志里出现几个月前的行、时间戳为空），所以只信大小。
: "${LOG_MAX_KB:=512}"
: "${LOG_KEEP_LINES:=400}"

LOG=/data/local/tmp/auto_hotspot.log
OWNED=/data/local/tmp/auto_hotspot.owned          # 存在 => 热点由本脚本开启
LOCK=/data/local/tmp/auto_hotspot.pid             # 单实例锁
LOCKDIR=/data/local/tmp/auto_hotspot.lock.d
STATE_DIR=/data/local/tmp/auto_hotspot.state      # 每组上次状态键（日志去重）
LASTFIX=/data/local/tmp/auto_hotspot.lastfix      # "ts lat lon"
DIEHIST=/data/local/tmp/auto_hotspot.diehist      # "ts die_temp" 滑动窗口
TETHER_SH=/data/local/tmp/tether.sh               # TetheringManager 启停器（uid 1000）
DHCPDNS_SH="$MODDIR/tools/dhcpdns.sh"             # DHCP option6 DNS 下发
VIP_SH="$MODDIR/tools/vipmap.sh"                  # VIP 固定入口（默认关闭）
ALIAS_STATE=/data/local/tmp/auto_hotspot.alias    # 上次添加的别名地址
ALIAS_SKIP=/data/local/tmp/auto_hotspot.alias.skip # 别名因网段冲突被跳过（日志去重）
AP_MAC_STATE=/data/local/tmp/auto_hotspot.apmac   # 上次钉住的 AP MAC（免得每轮 dumpsys wifi）
FORCE_FILE=/data/local/tmp/auto_hotspot.force     # 存在 => 强制模式（忽略所有条件）
IDLE_FILE=/data/local/tmp/auto_hotspot.idle       # 空闲计时起点
SUSPEND_FILE=/data/local/tmp/auto_hotspot.suspend # 空闲关闭后的挂起标记（拔充电器解除）

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# 按"组"去重写日志：charge / temp / geo / act 各自独立，只在变化时输出。
# 每个组最近一条完整日志行存到 $STATE_DIR/<grp>.msg，供 daemon.json 快照使用；
# 六个主判定组变化时立即刷新状态（write_daemon_state 只读 .msg，不回调 log_group）。
log_group() {
  local grp="$1" key="$2" msg="$3" f line
  [ -z "$grp" ] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null
  f="$STATE_DIR/$grp"
  if [ "$(cat "$f" 2>/dev/null)" = "$key" ]; then
    # 旧版升级后只有 key 文件没有 .msg：静默补一次状态，不重复写主日志
    if [ ! -f "$f.msg" ]; then
      line="[$(date '+%m-%d %H:%M:%S')] $msg"
      printf '%s' "$line" > "$f.msg" 2>/dev/null
      case "$grp" in
        charge|temp|geo|act|air|beacon) write_daemon_state ;;
      esac
    fi
    return 0
  fi
  printf '%s' "$key" > "$f"
  line="[$(date '+%m-%d %H:%M:%S')] $msg"
  printf '%s\n' "$line" >> "$LOG"
  printf '%s' "$line" > "$f.msg" 2>/dev/null
  case "$grp" in
    charge|temp|geo|act|air|beacon) write_daemon_state ;;
  esac
}

# 结构化结论快照：conf/schema/daemon.schema 的精确字段（state.sh 校验后原子写）。
# 只读 $STATE_DIR/*.msg 与标记文件，不写日志、不调用 log_group（避免递归）。
write_daemon_state() {
  command -v state_write >/dev/null 2>&1 || return 0
  local c t g a air b force owned ifc up now
  c=$(cat "$STATE_DIR/charge.msg" 2>/dev/null)
  t=$(cat "$STATE_DIR/temp.msg" 2>/dev/null)
  g=$(cat "$STATE_DIR/geo.msg" 2>/dev/null)
  a=$(cat "$STATE_DIR/act.msg" 2>/dev/null)
  air=$(cat "$STATE_DIR/air.msg" 2>/dev/null)
  b=$(cat "$STATE_DIR/beacon.msg" 2>/dev/null)
  [ -f "$FORCE_FILE" ] && force=1 || force=0
  [ -f "$OWNED" ] && owned=1 || owned=0
  ifc=$(ap_iface)
  [ -n "$ifc" ] && up=1 || up=0
  now=$(date +%s)
  state_write daemon charge="$c" temp="$t" geo="$g" act="$a" air="$air" beacon="$b" \
    force="$force" owned="$owned" ap_iface="$ifc" ap_up="$up" updated="$now" >/dev/null 2>&1
  return 0
}

# 阈值项「关掉」的约定：留空 或 0（或负数）= 这一项不参与判定。
# 电量下限、四个温度上限、围栏半径都走这个判断。
limit_on() {
  [ -n "${1:-}" ] || return 1
  awk -v x="$1" 'BEGIN{ exit !(x+0 > 0) }'
}

# 主循环节拍：把本轮耗时算进 POLL_INTERVAL 里，不再 "睡满 30s + 本轮耗时"。
# 最差也睡 1s，避免耗时超过周期时变成忙循环。_t0 在每轮 while 开头设置。
poll_sleep() {
  local el w
  el=$(( $(date +%s) - ${_t0:-0} ))
  w=$(( ${POLL_INTERVAL:-30} - el ))
  [ "$w" -lt 1 ] && w=1
  sleep "$w"
}

# 日志轮转已抽到 tools/logrotate.sh：轮转前完整主日志归档到 AH_LOG_DIR
# （默认 /data/local/tmp/ah_logs，保留 24h），活跃日志仍截为末尾 LOG_KEEP_LINES
# 行 + 一行轮转标记；log_rotate / log_archive_pruned 事件写入 state.sh 的 JSONL。
# 阈值/保留行数语义（非法值回落、MAX>=64、KEEP>=50 下限）在脚本里保持一致。
# 这里显式传 daemon 的 $LOG 与配置值；失败/缺脚本不阻塞主循环；标记行只由脚本
# 写一次（daemon 不再 log 一次，避免重复）。
log_rotate() {
  [ -f "$MODDIR/tools/logrotate.sh" ] || return 0
  AH_LOG="$LOG" AH_LOG_DIR="${AH_LOG_DIR:-/data/local/tmp/ah_logs}" \
    LOG_MAX_KB="${LOG_MAX_KB:-512}" LOG_KEEP_LINES="${LOG_KEEP_LINES:-400}" \
    AH_STATE_DIR="${AH_STATE_DIR:-}" sh "$MODDIR/tools/logrotate.sh" >/dev/null 2>&1 || true
}

# ---------------- 运行环境能力探测 ----------------
# 只用于"缺能力时给出明确提示并降级"，在能力齐全的设备上完全走原路径。
CAPS_FILE=/data/local/tmp/auto_hotspot.caps

# 部分 root 方案（如 Magisk）不支持 `su <uid> -c`；本模块定位/热点启停依赖它
uid_su_ok() {
  if [ -z "$AH_UID_SU" ]; then
    if timeout 10 su 1000 -c true >/dev/null 2>&1; then
      AH_UID_SU=1
    else
      AH_UID_SU=0
      log "⚠ this root solution lacks su <uid> -c: location and TetheringManager control unavailable"
      log "  consider KernelSU / APatch for the full feature set"
    fi
  fi
  [ "$AH_UID_SU" = "1" ]
}

# 本机 cmd wifi 是否支持某子命令（结果缓存，避免每轮拉进程）
cmd_wifi_has() {
  [ -f "$CAPS_FILE" ] || cmd wifi help > "$CAPS_FILE" 2>/dev/null
  grep -q -- "$1" "$CAPS_FILE" 2>/dev/null
}

# ---------------- 兼容性探测（把「设备差异」显式化） ----------------
# 目标：能力齐全时判定路径一行不变；缺能力时打 ⚠ 说明并走已有的降级分支，
# 不允许静默失败。结果同时写 /data/local/tmp/auto_hotspot.compat（WebUI/api 可读）。
COMPAT_FILE=/data/local/tmp/auto_hotspot.compat
SDK=""

compat_init() {
  local sdk rel brand model csv th
  sdk=$(getprop ro.build.version.sdk 2>/dev/null)
  case "$sdk" in ''|*[!0-9]*) sdk=0 ;; esac
  SDK="$sdk"
  rel=$(getprop ro.build.version.release 2>/dev/null)
  brand=$(getprop ro.product.brand 2>/dev/null)
  model=$(getprop ro.product.model 2>/dev/null)

  uid_su_ok && csv="su-uid=ok" || csv="su-uid=NO"
  if cmd_wifi_has start-softap; then
    csv="$csv cmd-wifi=ok"
  else
    csv="$csv cmd-wifi=NO"
    log "⚠ cmd wifi (start-softap) unavailable on this ROM: hotspot fallback / channel forcing / radio toggle limited"
  fi
  if command -v iw >/dev/null 2>&1; then
    csv="$csv iw=ok"
  else
    csv="$csv iw=NO"
    log "⚠ iw unavailable: client list and signal info will be empty"
  fi

  th=""
  [ -n "$(read_skin 2>/dev/null)" ] && th="${th}skin,"
  [ "$(soc_max_temp 2>/dev/null)" != "0" ] && th="${th}die,"
  [ -n "$(cat /sys/class/power_supply/battery/temp 2>/dev/null)" ] && th="${th}batt,"
  th="${th%,}"

  log "compat: Android ${rel:-?} (API $sdk) · ${brand:-?} ${model:-?} · $csv · thermal=${th:-none}"
  {
    printf 'sdk=%s\nrel=%s\nbrand=%s\nmodel=%s\n' "$sdk" "$rel" "$brand" "$model"
    case "$csv" in *su-uid=ok*) echo 'su_uid=1' ;; *) echo 'su_uid=0' ;; esac
    case "$csv" in *cmd-wifi=ok*) echo 'cmd_wifi=1' ;; *) echo 'cmd_wifi=0' ;; esac
    case "$csv" in *iw=ok*) echo 'iw=1' ;; *) echo 'iw=0' ;; esac
    echo "thermal=$th"
  } > "$COMPAT_FILE" 2>/dev/null

  if [ "$sdk" -gt 0 ] && [ "$sdk" -lt 33 ]; then
    log "⚠ Android API $sdk < 33: cmd wifi start-softap not available; only the TetheringManager path can start the hotspot"
  fi
}

# ---------------- AP 接口 ----------------
# Android 的 sed 是 toybox 版，不支持 \{1,\} 之类 BRE 扩展，用 grep+cut
ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 \
    | cut -d: -f2 \
    | tr -d ' '
}

# USB 网络共享的网卡（rndis0 / usb0 / ncm0），只认 UP 且有 IPv4 的
usb_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] && case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}

# 需要做 VPN 共享 / 防火墙放行的接口：热点 + USB（VPN_SHARE_USB=0 时只留热点）
share_ifaces() {
  local list="" i
  i=$(ap_iface); [ -n "$i" ] && list="$i"
  if [ "${VPN_SHARE_USB:-1}" = "1" ]; then
    for i in $(usb_ifaces); do
      case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
    done
  fi
  echo $list
}

is_hotspot_on() {
  [ -n "$(ap_iface)" ] && return 0
  # 兜底只认「AP 接口的 TetheredState」。不能看到任意 TetheredState 就返回真：
  # USB 共享（rndis0）也会出现在 Tether state 里，之前就是它让守护误以为
  # 热点还开着，AP 被系统关掉后一直不重建。
  dumpsys tethering 2>/dev/null | awk '
    /Tether state:/ { f=1; next }
    f && /- TetheredState/ && /(^| )(wlan[0-9]+|ap[0-9]+|softap[0-9]+|swlan[0-9]+)( |$)/ { found=1; f=0 }
    f && /^[^ ]/ { f=0 }
    END { exit !found }' && return 0
  return 1
}

# 轮询热点状态，最多 $2 秒（每 0.5s 一次）；$1=on|off。条件达到就立刻返回 0，
# 超时返回 1。代替原来 enable/disable 里的固定 sleep 盲等（slept 6+3+3 / 3+3，
# 最长 ~12s 同步阻塞主循环，连温度/飞行模式守护都被延迟）。
wait_hotspot() {
  local want="$1" max="${2:-12}" i=0 n
  n=$((max * 2))
  while [ "$i" -lt "$n" ]; do
    if is_hotspot_on; then
      [ "$want" = "on" ] && return 0
    else
      [ "$want" = "off" ] && return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

# Android/ColorOS 的 SoftAP 空闲超时：默认 10 分钟没有 Wi-Fi 客户端就关热点。
# 模块持有热点时这会把「USB 还在用」的场景误伤，所以默认关掉这个超时。
#   - Android <=15：global soft_ap_timeout_enabled=0 有效（1.51 的修法）；
#   - Android 16：SoftApManager.mTimeoutEnabled 改读
#     SoftApConfiguration.isAutoShutdownEnabled()（默认 true，持久化在
#     /data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml），
#     global setting 已废弃 → 1.51 的修法失效（2026-12-15 定位）。
#     用 app_process（su 1000）调 WifiManager.setSoftApConfiguration 改成 false。
# Android 16 的 SoftAP auto-shutdown 配置持久化在 WifiConfigStoreSoftAp.xml；
# 不同 ROM 路径可能不同 → 候选路径先找；找不到且 API 够新就 ⚠（不能假装已经关了）。
softap_xml_path() {
  local f
  for f in /data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml \
           /data/misc/wifi/WifiConfigStoreSoftAp.xml; do
    [ -f "$f" ] && { echo "$f"; return 0; }
  done
  return 1
}

softap_no_idle_off() {
  [ "${HOTSPOT_NO_IDLE_OFF:-1}" = "1" ] || return 0
  local cur out xml
  cur=$(settings get global soft_ap_timeout_enabled 2>/dev/null | tr -d ' \r\n')
  if [ "$cur" != "0" ]; then
    # 首次修改前保存原值，卸载时恢复，避免模块永久改掉系统 SoftAP 超时。
    if [ ! -f /data/local/tmp/auto_hotspot.softap_timeout ]; then
      printf '%s\n' "${cur:-null}" > /data/local/tmp/auto_hotspot.softap_timeout 2>/dev/null
    fi
    if settings put global soft_ap_timeout_enabled 0 >/dev/null 2>&1; then
      log "· SoftAP idle timeout disabled (soft_ap_timeout_enabled=0)"
    fi
  fi
  # Android 16 的新开关（global setting 不再被读取）。XML 里已是 false 就什么都不做。
  xml=$(softap_xml_path)
  if [ -z "$xml" ]; then
    if [ "${SDK:-0}" -ge 36 ]; then
      log_group warn-softapcfg "notfound" "⚠ SoftAP auto-shutdown: WifiConfigStoreSoftAp.xml not found — cannot verify autoShutdownEnabled (10-min timeout may stay on)"
    fi
    return 0
  fi
  case "$(cat "$xml" 2>/dev/null)" in
    *'AutoShutdownEnabled" value="true"'*)
      if [ ! -x /data/local/tmp/setsoftap.sh ]; then
        log_group warn-softapcfg "nohelper" "⚠ SoftAP auto-shutdown: setsoftap helper missing (/data/local/tmp/setsoftap.sh) — 10-min timeout stays on"
        return 0
      fi
      out=$(timeout 30 su 1000 -c /data/local/tmp/setsoftap.sh off 2>&1)
      case "$out" in
        *"OK autoShutdownEnabled=false"*)
          touch /data/local/tmp/auto_hotspot.softapcfg.changed
          log "· SoftAP auto-shutdown disabled (SoftApConfiguration.autoShutdownEnabled=false)" ;;
        *)
          log_group warn-softapcfg "fail" "⚠ SoftAP auto-shutdown: setsoftap failed — $(printf '%s' "$out" | tail -1 | cut -c1-140)" ;;
      esac
      ;;
  esac
}

net24() { echo "$1" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}'; }

# Android 的 SoftAP 默认是 NON_PERSISTENT 随机 MAC（MacRandomizationSetting=2）：
# 每开一次热点 AP 接口就换一张脸，而别名地址钉在这张脸上 —— 客户端眼里就是
# "网关 IP 的 MAC 变了"，火绒 / 360 会按 ARP 欺骗报警（实测复现）。
# 这里钉回系统自己记住的那个持久随机 MAC（dumpsys wifi 的
# mPersistentRandomizedMacAddress），PHONE_AP_MAC 可手动指定。
# 驱动拒绝（部分 MTK / 小米机型返回 EBUSY）只记一行日志，不中断主流程。
ap_pin_mac() {
  local ifc="$1" mac cur
  [ "${PHONE_AP_MAC_STABLE:-1}" = "1" ] || return 0
  [ -z "$ifc" ] && return 0
  cur=$(cat "/sys/class/net/$ifc/address" 2>/dev/null)
  [ -z "$cur" ] && return 0

  mac=${PHONE_AP_MAC:-}
  if [ -z "$mac" ]; then
    mac=$(cat "$AP_MAC_STATE" 2>/dev/null)
    # 接口 MAC 没再变就不用查 dumpsys（热点一重启 MAC 就变，届时自然会重查）
    [ "$mac" = "$cur" ] && return 0
    mac=$(dumpsys wifi 2>/dev/null \
          | sed -n 's/.*mPersistentRandomizedMacAddress *= *//p' | head -1 | tr -d ' \r')
  fi
  echo "$mac" | grep -Eq '^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$' || return 0
  [ "$mac" = "$cur" ] && { echo "$mac" > "$AP_MAC_STATE"; return 0; }

  if ip link set dev "$ifc" address "$mac" 2>/dev/null; then
    echo "$mac" > "$AP_MAC_STATE"
    log "✓ AP MAC pinned to $mac (was $cur)"
  else
    echo "$cur" > "$AP_MAC_STATE"      # 记下当前值：本轮不再重试，下次开热点再试
    log "· cannot pin AP MAC on $ifc (driver refused), left as $cur"
  fi
  return 0
}

# 别的接口（上游 WiFi / USB 回传 / 蓝牙）已经有同网段地址时不要加别名：
# 家用路由器默认网段就是 192.168.1.0/24，撞上等于局域网里出现两个"网关"，
# 客户端会判 ARP 欺骗；而 Linux 默认 arp_ignore=0，手机在上游也会替别名抢答 ARP。
# 命中返回 0。
alias_conflict() {
  local ifc="$1" net
  net=$(net24 "$PHONE_ALIAS_IP")
  ip -4 addr show 2>/dev/null | awk -v me="$ifc" -v n="$net" '
    /^[0-9]+:/ { cur=$2; sub(/:$/,"",cur); next }
    /^[[:space:]]*inet / {
      split($2, a, "/")
      # /32 是主机地址（vipmap 的 VIP，如 192.168.1.2/32 挂在别的共享接口上）——
      # 那不是“另一个接口占用了同一网段”，别让 alias 被误判成冲突而跳过。
      if (a[2] == "32") next
      split(a[1], q, "."); split(n, p, ".")
      if (cur != me && p[1]==q[1] && p[2]==q[2] && p[3]==q[3]) { found=1; exit }
    }
    END { exit !found }'
}

# 给 AP 接口加固定别名地址；配置改了地址会先移除旧别名
apply_alias() {
  local ifc old j
  ifc=$(ap_iface)
  if [ -z "$ifc" ]; then
    # USB-only：没有 AP 时把固定别名加到 USB 接口，5353/5354 和顶层 DNAT
    # 仍有一个本机地址可绑定（USB 客户端 DNS 通过 PREROUTING 改写到这里）。
    ifc=$(usb_ifaces | head -1)
  fi
  [ -z "$ifc" ] && return 1

  # AP 才需要钉 MAC；USB 接口没有 SoftAP 随机 MAC 问题。
  [ "$ifc" = "$(ap_iface)" ] && ap_pin_mac "$ifc"

  old=$(cat "$ALIAS_STATE" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$PHONE_ALIAS_IP" ]; then
    ip addr del "$old/${PHONE_ALIAS_PREFIX:-24}" dev "$ifc" 2>/dev/null \
      && log "· removed stale alias $old"
    ip route del "$(net24 "$old")" dev "$ifc" table local_network 2>/dev/null
    rm -f "$ALIAS_STATE"
  fi

  [ -z "$PHONE_ALIAS_IP" ] && return 0

  # USB 先起来时别名会先落在 rndis0；AP 后来出现必须把别名迁回 wlan2，
  # 否则 alias_conflict 会误判并把 wlan2 的 192.168.1.1 跳过（实测 PC 走 Wi-Fi 时 .1 不通）。
  for j in $(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {print $2}' | cut -d@ -f1); do
    [ "$j" = "$ifc" ] && continue
    ip addr del "${PHONE_ALIAS_IP}/${PHONE_ALIAS_PREFIX:-24}" dev "$j" 2>/dev/null
    ip route del "$(net24 "$PHONE_ALIAS_IP")" dev "$j" table local_network 2>/dev/null
  done

  if alias_conflict "$ifc"; then
    if [ "$(cat "$ALIAS_SKIP" 2>/dev/null)" != "$PHONE_ALIAS_IP" ]; then
      echo "$PHONE_ALIAS_IP" > "$ALIAS_SKIP"
      log "✗ alias $PHONE_ALIAS_IP skipped: another interface already uses that subnet"
    fi
    return 0
  fi
  rm -f "$ALIAS_SKIP"

  if case "$(ip addr show dev "$ifc" 2>/dev/null)" in *"inet ${PHONE_ALIAS_IP}/"*) true;; *) false;; esac; then
    echo "$PHONE_ALIAS_IP" > "$ALIAS_STATE"
    ip route replace "$(net24 "$PHONE_ALIAS_IP")" dev "$ifc" table local_network 2>/dev/null
    return 0
  fi
  if ip addr replace "${PHONE_ALIAS_IP}/${PHONE_ALIAS_PREFIX:-24}" dev "$ifc" 2>/dev/null; then
    echo "$PHONE_ALIAS_IP" > "$ALIAS_STATE"
    log "✓ added fixed address ${PHONE_ALIAS_IP} to $ifc"
    # 关键：Android 不用 main 表选路。别名网段必须同时写进 local_network 表，
    # 否则手机主动发往该网段的包会按默认网络（蜂窝）发走，导致不通。
    ip route replace "$(net24 "$PHONE_ALIAS_IP")" dev "$ifc" table local_network 2>/dev/null \
      && log "✓ added route $(net24 "$PHONE_ALIAS_IP") → local_network"
    return 0
  fi
  log "✗ failed to add fixed address ${PHONE_ALIAS_IP}"
  return 1
}

# 放行热点网段访问 SSH(8022)。Termux 的 TERMUX_SSHD 链末尾是"其余全 DROP"。
ensure_firewall() {
  local ifcs ifc nets n cnt
  ifcs=$(share_ifaces)
  [ -z "$ifcs" ] && return 0
  command -v iptables >/dev/null 2>&1 || return 0
  iptables -S TERMUX_SSHD >/dev/null 2>&1 || return 0

  for ifc in $ifcs; do
    nets=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
    [ -z "$nets" ] && continue
    for n in $nets; do
      n=$(net24 "$n")
      cnt=$(iptables -S TERMUX_SSHD 2>/dev/null | grep -cF -- "-s $n -p tcp -m tcp --dport 8022 -j ACCEPT")
      [ "${cnt:-0}" -eq 1 ] && continue
      while iptables -C TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null; do
        iptables -D TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null || break
      done
      iptables -I TERMUX_SSHD 1 -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null \
        && log "✓ firewall allowed $n → 8022"
    done
  done
  return 0
}

# ---------------- VPN 共享（热点流量走 Android 的 VPN）----------------
# 实现在 vpnshare.sh 里，这里只做"每轮对一次账"的薄封装。
# 它自己判断：没热点/没 VPN/已关闭都不动；环境变了（VPN 重连换了表）或规则被系统
# 重建链冲掉了才重下发。失败绝不半途留规则。
VPN_SHARE_SH="$MODDIR/vpnshare.sh"
NOTIFY_SH="$MODDIR/tools/notify.sh"        # 常驻通知（Termux:API），失败不影响守护
_VPN_ENSURE_LAST=0; _VPN_ENSURE_SIG=""
# 2.02：vpnshare ensure 稳定态每 VPN_ENSURE_EVERY（默认 60s）跑一次；VPN/隧道/DNS 代理
# 状态指纹变化（net.json vpn、tun.json phase/ready、dns.json proxy_alive/addr）则立即跑。
# 旧版每轮 30s 调一次（~0.5s CPU）；VPN 重连/代理切换仍能在下一轮（≤30s）内被指纹感知。
vpn_ensure() {
  [ -f "$VPN_SHARE_SH" ] || return 0
  local _now _st _sig _vpnjson="${AH_STATE_DIR:-/data/local/tmp/ah_state}/vpn.json"
  _now=$(date +%s)
  _st="${AH_STATE_DIR:-/data/local/tmp/ah_state}"
  _sig="$(state_get "$_st/net.json" vpn 2>/dev/null)|$(state_get "$_st/tun.json" phase 2>/dev/null)|$(state_get "$_st/tun.json" ready 2>/dev/null)|$(state_get "$_st/dns.json" proxy_alive 2>/dev/null)|$(state_get "$_st/dns.json" addr 2>/dev/null)"
  # 2.03 审计：时钟回拨（NTP/手动改时间）时 now-last 为负，绝不能因此把 TTL 当成“还在冷却”
  # 而永久跳过 ensure；要求 last <= now 才走 TTL 快路径（否则立即重跑）。
  if [ -f "$_vpnjson" ] && [ "$_sig" = "$_VPN_ENSURE_SIG" ] \
     && [ "${_VPN_ENSURE_LAST:-0}" -le "$_now" ] \
     && [ $((_now - ${_VPN_ENSURE_LAST:-0})) -lt "${VPN_ENSURE_EVERY:-60}" ]; then
    return 0
  fi
  _VPN_ENSURE_LAST=$_now; _VPN_ENSURE_SIG=$_sig
  sh "$VPN_SHARE_SH" ensure >/dev/null 2>&1
}
vpn_teardown() { [ -f "$VPN_SHARE_SH" ] && sh "$VPN_SHARE_SH" teardown >/dev/null 2>&1; }
_DHCP_ENSURE_LAST=0
# 2.02：稳定态 60s 一次；dns_tether 重生由 Go/shell 的 ~2s guard 立即 ensure（stabilityd:1606-1613），
# 这里只是守护兜底。enable_hotspot 时清零保证重新开机/切热点立即下发 DHCP DNS。
dhcp_dns_guard() {
  [ -x "$DHCPDNS_SH" ] || return 0
  local _now; _now=$(date +%s)
  if [ "${_DHCP_ENSURE_LAST:-0}" -le "$_now" ] \
     && [ $((_now - ${_DHCP_ENSURE_LAST:-0})) -lt "${DHCP_DNS_ENSURE_EVERY:-60}" ]; then return 0; fi
  if sh "$DHCPDNS_SH" ensure >/dev/null 2>&1; then _DHCP_ENSURE_LAST=$_now; fi
}
vip_guard() {
  local c="$MODDIR/config.conf" vipjson="${AH_STATE_DIR:-/data/local/tmp/ah_state}/vip.json" _vip_want=0
  [ -x "$VIP_SH" ] || return 0
  # 关闭且从未启用时完全不碰；启用中（config）或还留有状态/意图时才 reconcile。
  # 不能只看 /data/local/tmp/ah_vip.state：VIP_FORWARD=1 但首次还没解析到目标时
  # 状态文件不存在，也必须跑 ensure 去写 vip.json/清理旧映射。
  # 2.00：无共享接口且无 VIP 意图/状态 → 不跑 ensure（旧版热点关闭时每轮 0.7s 空转）。
  [ -f "$vipjson" ] && case "$(cat "$vipjson" 2>/dev/null)" in *'"want":"1"'*) _vip_want=1 ;; esac
  if [ -z "$(share_ifaces)" ] && [ ! -f /data/local/tmp/ah_vip.state ] \
     && [ "$_vip_want" = 0 ]; then
    return 0
  fi
  if grep -q '^VIP_FORWARD=1' "$c" 2>/dev/null || [ -f /data/local/tmp/ah_vip.state ] \
     || { [ -f "$vipjson" ] && grep -q '"want":"1"' "$vipjson" 2>/dev/null; }; then
    sh "$VIP_SH" ensure >/dev/null 2>&1
  fi
}

# ---------------- 可选功能（默认关闭，未启用时不产生任何副作用） ----------------
_CLIENTS_APPLY_LAST=0
# 2.02：稳定态 60s 一次（clients.json 签名未变本来就不 reconcile；这里省掉每次 ~0.15-0.24s 的
# 解析/扫描）。白名单/踢人等管理命令自身会立即 apply；enable_hotspot 时清零立即补一次。
clients_apply() {
  [ -x "$MODDIR/tools/clients.sh" ] || return 0
  local _now; _now=$(date +%s)
  if [ "${_CLIENTS_APPLY_LAST:-0}" -le "$_now" ] \
     && [ $((_now - ${_CLIENTS_APPLY_LAST:-0})) -lt "${CLIENTS_APPLY_EVERY:-60}" ]; then return 0; fi
  if sh "$MODDIR/tools/clients.sh" apply >/dev/null 2>&1; then _CLIENTS_APPLY_LAST=$_now; fi
}
clients_clear() { [ -x "$MODDIR/tools/clients.sh" ] && sh "$MODDIR/tools/clients.sh" clear >/dev/null 2>&1; }
portfwd_apply() {
  if [ "${PORTFWD_ENABLE:-0}" = "1" ]; then
    [ -x "$MODDIR/tools/portfwd.sh" ] && sh "$MODDIR/tools/portfwd.sh" apply >/dev/null 2>&1
    return 0
  fi
  # 2.03 审计（历史遗留）：PORTFWD_ENABLE=0 时必须撤掉既有转发意图/规则；
  # 旧版 disabled 直接不执行、无人 clear → portfwd.json 仍 want=1，netctl 继续保留 AHCTL_PFWD/FWD。
  # 只在确实有 want=1 时调 clear（clear 后 want=0，后续每轮 0 成本）；用 case 判定，不新增 grep 判定。
  case "$(cat "${AH_STATE_DIR:-/data/local/tmp/ah_state}/portfwd.json" 2>/dev/null)" in
    *'"want":"1"'*)
      [ -x "$MODDIR/tools/portfwd.sh" ] && sh "$MODDIR/tools/portfwd.sh" clear >/dev/null 2>&1 ;;
  esac
  return 0
}
portfwd_clear() { [ -x "$MODDIR/tools/portfwd.sh" ] && sh "$MODDIR/tools/portfwd.sh" clear >/dev/null 2>&1; }
stats_tick()    { [ "${STATS_ENABLE:-0}" = "1" ] && [ -x "$MODDIR/tools/stats.sh" ] && sh "$MODDIR/tools/stats.sh" tick >/dev/null 2>&1; }
# 流量统计：L0 每客户端 / L1 按域名（近似），见 tools/netmon.sh
# 不在守护里缓存 NETMON：netmon.sh 每轮自己读 config.conf 决定是否采集，
# 这样「设备页/配置页」的开关（NETMON=0/1）实时生效，两个方向都不用重启守护。
netmon_tick() {
  # 2.03：借每轮都会调用的 netmon_tick 钩子做热点通知降载配置热更新（SOFTAP_NOTIFY_OPT →
  # softap.notify.freq=30/3）。该工具只在属性需要变化时 setprop/log；WebUI 保存后 api.sh 也会立即调一次。
  if [ -f "$MODDIR/tools/softap-notify.sh" ]; then sh "$MODDIR/tools/softap-notify.sh" apply >/dev/null 2>&1 || true; fi
  [ -x "$MODDIR/tools/netmon.sh" ] && sh "$MODDIR/tools/netmon.sh" tick >/dev/null 2>&1
}
# 关热点时立刻收掉 DNS 代理（DNAT 规则 + dnsmasq）；tick 里也会兜一次，这里是即时版
netmon_dns_off() { [ -x "$MODDIR/tools/netmon.sh" ] && sh "$MODDIR/tools/netmon.sh" dns off >/dev/null 2>&1; }

# ---------------- 电池 ----------------
# 输出: level|voltage_mV|current_mA|status|temp_raw
read_battery() {
  dumpsys battery 2>/dev/null | awk -F': ' '
    /^[[:space:]]*level:/           { l=$2 }
    /^[[:space:]]*voltage:/         { v=$2 }
    /Battery current[[:space:]]*:/  { c=$2 }
    /^[[:space:]]*status:/          { s=$2 }
    /^[[:space:]]*temperature:/     { t=$2 }
    /^[[:space:]]*AC powered:/      { if ($2 ~ /true/) p=1 }
    /^[[:space:]]*USB powered:/     { if ($2 ~ /true/) p=1 }
    /^[[:space:]]*Wireless powered:/{ if ($2 ~ /true/) p=1 }
    END {
      gsub(/[^0-9.-]/,"",l); gsub(/[^0-9.-]/,"",v);
      gsub(/[^0-9.-]/,"",c); gsub(/[^0-9.-]/,"",s); gsub(/[^0-9.-]/,"",t);
      printf "%s|%s|%s|%s|%s|%s\n", l, v, c, s, t, (p+0)
    }'
}

check_charging() {
  local bat level volt cur status power plugged
  bat=$(read_battery)
  level=$(echo "$bat"  | cut -d'|' -f1)
  volt=$(echo "$bat"   | cut -d'|' -f2)
  cur=$(echo "$bat"    | cut -d'|' -f3)
  status=$(echo "$bat" | cut -d'|' -f4)
  plugged=$(echo "$bat"| cut -d'|' -f6)

  case "$status" in
    2|5) ;;
    4|3)
      # 4=Not charging：已达充电上限（如自定义 80%）、涓流暂停、无线充电间歇
      # 3=Discharging：部分设备在限充/温控/旁路供电时也会报放电
      # 只要还接着充电器（AC/USB/无线），就按"插着电"处理。
      if [ "$plugged" = "1" ]; then
        log "· status=${status} (paused/bypass) but a charger is present, treating as plugged in"
      else
        log_group charge "not-charging" "✗ no charger connected (status=${status})"; return 1
      fi
      ;;
    *)
      log_group charge "not-charging" "✗ not charging (status=${status:-?})"; return 1
      ;;
  esac

  if [ -z "$volt" ] || [ -z "$cur" ]; then
    power="?"
    log "⚠ voltage/current fields unavailable (ROM difference); power display skipped, decisions unaffected"
  else
    power=$(awk -v v="$volt" -v i="$cur" 'BEGIN{
      p=v*i/1000000; if(p<0)p=-p; printf "%.2f", p }')
  fi

  if [ "$status" = "5" ]; then
    log_group charge "full" "✓ fully charged (status=5), battery ${level}%"
    return 0
  fi

  if [ -n "$level" ] && ! limit_on "$MIN_BATTERY_LEVEL"; then
    # 下限留空 / 0：只要插着电就过，不看电量
    log_group charge "ok-nolimit" "✓ on charger (${status}), battery ${level}% (no level limit) (${power}W)"
    return 0
  fi
  if [ -n "$level" ] && awk -v l="$level" -v t="$MIN_BATTERY_LEVEL" 'BEGIN{exit !(l>t)}'; then
    log_group charge "ok" "✓ on charger (${status}), battery ${level}% > ${MIN_BATTERY_LEVEL}% (${power}W)"
    return 0
  fi
  if ! limit_on "$MIN_BATTERY_LEVEL"; then
    log_group charge "nolimit" "✗ charging but battery level unknown (no level limit)"
    return 1
  fi
  log_group charge "low" "✗ battery too low: charging but ${level}% <= ${MIN_BATTERY_LEVEL}%"
  return 1
}

# ---------------- 温度 ----------------
# 只取 HAL 实时小节里的 skin（Cached 小节可能是"冻死"的旧值）
read_skin() {
  local v
  v=$(dumpsys thermalservice 2>/dev/null | awk '
    /^Current temperatures from HAL:/ { hal=1; next }
    /^[A-Za-z].*:$/ { hal=0 }
    hal && /mName=skin/ && !/shell_skin/ {
      if (match($0, /mValue=[0-9.]+/)) { print substr($0, RSTART+7, RLENGTH-7); exit }
    }')
  if [ -z "$v" ]; then
    v=$(dumpsys thermalservice 2>/dev/null | awk '
      /mName=skin/ && !/shell_skin/ {
        if (match($0, /mValue=[0-9.]+/)) { print substr($0, RSTART+7, RLENGTH-7); exit }
      }')
  fi
  if [ -z "$v" ]; then
    v=$(dumpsys thermalservice 2>/dev/null | awk '
      /mName=shell_skin/ {
        if (match($0, /mValue=[0-9.]+/)) { print substr($0, RSTART+7, RLENGTH-7); exit }
      }')
  fi
  # 兜底：名字不叫 skin 时，按 HAL 的类型取（mType=3 即 TEMPERATURE_TYPE_SKIN），取最大值
  if [ -z "$v" ]; then
    v=$(dumpsys thermalservice 2>/dev/null | awk '
      /^Current temperatures from HAL:/ { hal=1; next }
      /^[A-Za-z].*:$/ { hal=0 }
      hal && /mType=3/ && /mValue=[0-9.]+/ {
        c++; x=substr($0, index($0,"mValue=")+7); sub(/,.*/, "", x); if (x+0 > max) max=x+0
      }
      END { if (c>0) printf "%.1f", max }')
  fi
  echo "$v"
}

norm_thermal() {
  awk -v r="$1" 'BEGIN{
    if (r<=0) { print 0; exit }
    d[1]=1000; d[2]=100; d[3]=10; d[4]=1
    for (i=1;i<=4;i++){ v=r/d[i]; if (v>=20 && v<=90){ printf "%.1f", v; exit } }
    for (i=1;i<=4;i++){ v=r/d[i]; if (v>=5 && v<=120){ printf "%.1f", v; exit } }
    print 0
  }'
}

# 只统计 SoC 内核热区，排除 sys-therm/flash（板级，读数高 25~30℃）与 trip/ibat/vbat
soc_max_temp() {
  local z n raw v max=0 found=0
  for z in /sys/class/thermal/thermal_zone*; do
    n=$(cat "$z/type" 2>/dev/null)
    case "$n" in
      *trip*|*ibat*|*vbat*|*sys-therm*|*flash*) continue ;;
      cpu*|cpullc*|qmx*|gpu*|nsp*) ;;
      # 其他平台（MTK / Exynos / 通用）常见命名；本题不命中，行为不变
      mtkts*|mtk_t*|tsens*|soc_thermal*|soc-thermal*|ap_thermal*|ap-thermal*|exynos*|big*|little*|mid*|cluster*|npu*|s5e*) ;;
      *) continue ;;
    esac
    raw=$(cat "$z/temp" 2>/dev/null)
    [ -z "$raw" ] && continue
    found=1
    v=$(norm_thermal "$raw")
    max=$(awk -v a="$v" -v b="$max" 'BEGIN{print (a>b)?a:b}')
  done
  if [ "$found" = "0" ]; then
    max=0
    for z in /sys/class/thermal/thermal_zone*; do
      n=$(cat "$z/type" 2>/dev/null)
      case "$n" in *trip*|*ibat*|*vbat*) continue ;; esac
      raw=$(cat "$z/temp" 2>/dev/null)
      [ -z "$raw" ] && continue
      v=$(norm_thermal "$raw")
      max=$(awk -v a="$v" -v b="$max" 'BEGIN{print (a>b)?a:b}')
    done
  fi
  echo "$max"
}

# 滑动平均：抑制瞬时抖动；瞬时超硬上限立即动作
die_update_avg() {
  local cur="$1" now
  now=$(date +%s)
  [ -f "$DIEHIST" ] || : > "$DIEHIST"
  printf '%s %s\n' "$now" "$cur" >> "$DIEHIST"
  awk -v now="$now" -v win="$DIE_WIN" '$1 >= now-win {print}' "$DIEHIST" \
    | tail -n "$DIE_AVG_N" > "$DIEHIST.tmp" 2>/dev/null
  mv "$DIEHIST.tmp" "$DIEHIST" 2>/dev/null
  awk '{s+=$2; c++} END{ if(c>0) printf "%.1f", s/c; else printf "0.0" }' "$DIEHIST"
}

check_temp() {
  local braw btemp skin die die_avg skin_fmt
  braw=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
  [ -z "$braw" ] && braw=$(read_battery | cut -d'|' -f5)
  [ -z "$braw" ] && braw=0
  btemp=$(awk -v r="$braw" 'BEGIN{printf "%.1f", r/10}')

  skin=$(read_skin)
  die=$(soc_max_temp)

  # 阈值开着却读不到这个温度源 = 这项判定形同虚设：必须 ⚠ 写一次，不能静默通过
  if limit_on "$MAX_BATTERY_TEMP_C"; then
    case "$braw" in ''|0) log_group warn-tempbatt "missing" "⚠ battery temperature source missing — MAX_BATTERY_TEMP_C cannot be enforced" ;; esac
  fi
  if limit_on "$MAX_SKIN_TEMP_C" && [ -z "$skin" ]; then
    log_group warn-tempskin "missing" "⚠ skin temperature source missing — MAX_SKIN_TEMP_C cannot be enforced"
  fi
  if { limit_on "$MAX_DIE_TEMP_C" || limit_on "$DIE_HARD_C"; } && [ "$die" = "0" ]; then
    log_group warn-tempdie "missing" "⚠ SoC thermal zone not found — MAX_DIE_TEMP_C / DIE_HARD_C cannot be enforced"
  fi

  if limit_on "$MAX_BATTERY_TEMP_C" && awk -v t="$btemp" -v m="$MAX_BATTERY_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "bat" "✗ battery temp ${btemp}℃ > ${MAX_BATTERY_TEMP_C}℃"
    return 1
  fi
  if [ -n "$skin" ] && limit_on "$MAX_SKIN_TEMP_C" && awk -v t="$skin" -v m="$MAX_SKIN_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "skin" "✗ skin temp ${skin}℃ > ${MAX_SKIN_TEMP_C}℃"
    return 1
  fi
  if limit_on "$DIE_HARD_C" && awk -v t="$die" -v m="$DIE_HARD_C" 'BEGIN{exit !(t>m)}'; then
    die_avg=$(die_update_avg "$die")
    log_group temp "die-hard" "✗ die temp spike ${die}℃ > hard limit ${DIE_HARD_C}℃"
    return 1
  fi
  die_avg=$(die_update_avg "$die")
  if limit_on "$MAX_DIE_TEMP_C" && awk -v t="$die_avg" -v m="$MAX_DIE_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "die" "✗ die temp avg ${die_avg}℃ (peak ${die}℃) > ${MAX_DIE_TEMP_C}℃"
    return 1
  fi

  skin_fmt=$(awk -v v="${skin:-0}" 'BEGIN{printf "%.1f", v}')
  log_group temp "ok" "✓ temps: battery ${btemp}℃ / skin ${skin_fmt}℃ / die avg ${die_avg}℃ (peak ${die}℃)"
  return 0
}

# ---------------- 位置 ----------------
# 热点开启时 STA 会断开，fused/network 定位依赖 Wi-Fi 扫描，坐标可能漂出围栏，
# 造成"开→关→开"抖动，所以热点开着时沿用 LOC_TTL 内的旧定位。
# 完全取不到定位时（如飞行模式关了 Wi-Fi），允许沿用 LOC_FALLBACK_TTL 内的最后坐标。
check_geo() {
  local out lat lon ts age src lat2 lon2 fage
  # 半径留空 / 0：这一项不做限制，连定位都不必取（室内无 GPS 也能开热点）
  if ! limit_on "$GEO_RADIUS_M"; then
    log_group geo "off" "✓ geofence disabled (GEO_RADIUS_M=${GEO_RADIUS_M:-empty}), location not required"
    return 0
  fi

  src="live"
  # 我们自己维持热点期间，AP 开着时 STA 关闭，fused/network 基本拿不到新定位。
  # 因此在 LOC_TTL 内直接沿用缓存，避免每次都白跑一次 app_process。
  if [ -f "$LASTFIX" ]; then
    read -r ts lat lon < "$LASTFIX" 2>/dev/null
    if [ -n "$ts" ] && [ -n "$lat" ] && [ -n "$lon" ]; then
      age=$(( $(date +%s) - ts ))
      if [ -f "$OWNED" ] && [ "$age" -ge 0 ] && [ "$age" -lt "$LOC_TTL" ]; then
        src="cached"
      elif is_hotspot_on && [ "$age" -ge 0 ] && [ "$age" -lt "$LOC_TTL" ]; then
        src="cached"
      fi
    fi
  fi

  if [ "$src" = "live" ]; then
    if uid_su_ok; then
      # 定位是 app_process，室内可能长时间无回调；必须限时，否则整个 daemon
      # 会卡在这里，热点开关/温度保护全部停摆。
      out=$(timeout "${LOC_TIMEOUT:-12}" su 1000 -c /data/local/tmp/getloc.sh 2>/dev/null)
      # timeout 124/137 都表示没有及时拿到定位，按空结果走缓存/失败分支
      case "$?" in 124|137) out="" ;; esac
    else
      out=""
    fi
    lat2=""; lon2=""
    case "$out" in
      NONE|ERR:*|"") ;;
      *)
        lat2=$(echo "$out" | cut -d',' -f1)
        lon2=$(echo "$out" | cut -d',' -f2)
        ;;
    esac

    if [ -n "$lat2" ] && [ -n "$lon2" ]; then
      # getloc 输出 lat,lon,acc,provider,ageSec；用 fix 自身时间戳写 LASTFIX
      fage=$(echo "$out" | cut -d, -f5)
      case "$fage" in ""|*[!0-9-]*) fage=0 ;; esac
      [ "$fage" -lt 0 ] && fage=0
      lat="$lat2"; lon="$lon2"
      printf "%s %s %s\n" "$(( $(date +%s) - fage ))" "$lat" "$lon" > "$LASTFIX.$$" && mv -f "$LASTFIX.$$" "$LASTFIX"
      if [ "$fage" -gt "${LOC_FRESH_MAX:-600}" ]; then
        src="cached(${fage}s ago)"
      else
        src="live"
      fi
    else
      # 拿不到新鲜定位
      lat=""; lon=""
      if [ -f "$LASTFIX" ]; then
        read -r ts lat lon < "$LASTFIX" 2>/dev/null
        age=$(( $(date +%s) - ts ))
        if [ -z "$lat" ]; then
          log_group geo "none" "✗ location unavailable: ${out:-empty}, and no cached coordinates"
          return 1
        fi
        if [ -f "$OWNED" ]; then
          # 热点是我们在维持：物理上无法刷新定位，沿用旧坐标（不设过期），
          # 否则会陷入"热点开着→定位失败→关热点→能定位→再开"的慢振荡。
          src="cached(${age}s old)"
        else
          if [ "$age" -lt 0 ]; then
            log_group geo "none" "✗ location timestamp invalid"
            return 1
          elif [ "$age" -lt "$LOC_FALLBACK_TTL" ]; then
            src="fallback ${age}s"
          elif [ "${LOC_LAST_RESORT_TTL:-0}" -gt 0 ] && [ "$age" -lt "$LOC_LAST_RESORT_TTL" ]; then
            # 长时间拿不到任何定位（室内无 GPS、其它 App 未在定位）时，
            # 最后一次已知坐标仍可作为兜底，否则热点永远开不起来。
            src="last-known ${age}s"
            log "⚠ no new fix for ${age}s, falling back to last known position"
          else
            log_group geo "none" "✗ location unavailable: ${out:-empty}, and no cached fix within ${LOC_FALLBACK_TTL}s"
            return 1
          fi
        fi
      else
        log_group geo "none" "✗ location unavailable: ${out:-empty}"
        return 1
      fi
    fi
  fi

  if awk -v lat="$lat" -v lon="$lon" \
        -v clat="$GEO_CENTER_LAT" -v clon="$GEO_CENTER_LON" -v rad="$GEO_RADIUS_M" '
      BEGIN{
        pi=3.14159265358979
        dlat=(lat-clat)*pi/180
        dlon=(lon-clon)*pi/180
        a=sin(dlat/2)^2 + cos(clat*pi/180)*cos(lat*pi/180)*sin(dlon/2)^2
        if (a>1) a=1
        d=6371000*2*atan2(sqrt(a), sqrt(1-a))
        exit !(d<=rad)
      }'; then
    log_group geo "in" "✓ location(${src}) $lat,$lon within ${GEO_RADIUS_M}m"
    return 0
  fi
  log_group geo "out" "✗ location(${src}) $lat,$lon outside ${GEO_RADIUS_M}m geofence"
  return 1
}

# ---------------- BLE 信标（位置条件的 OR 分支） ----------------
# 位置条件 = 围栏 OR 信标。围栏没启用（GEO_RADIUS_M 为空/0）时仍按原样“不做位置限制”。
# 信标设置：BEACON_ENABLE=1、BEACON_MAC（逗号分隔）、BEACON_RSSI 门限、BEACON_TIMEOUT 宽限秒数。
BEACON_STATE=/data/local/tmp/auto_hotspot.beacon

beacon_mac_valid() {
  printf '%s' "$1" | grep -Eq '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}(,([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})*$'
}

check_beacon() {
  local now ts mac rssi age out best bmac brssi secs macarg reason
  [ "${BEACON_ENABLE:-0}" = "1" ] || return 1
  if [ -n "${BEACON_MAC:-}" ]; then
    if ! beacon_mac_valid "$BEACON_MAC"; then
      log_group beacon "bad" "✗ beacon: BEACON_MAC must be AA:BB:CC:DD:EE:FF[,..]"
      return 1
    fi
  fi
  if [ -n "${BEACON_MFR:-}" ]; then
    if ! printf '%s' "$BEACON_MFR" | grep -Eq '^[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{2,})?(,[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{2,})?)*$'; then
      log_group beacon "bad" "✗ beacon: BEACON_MFR must be FFFE or FFFE:48656c6c6f[,..]"
      return 1
    fi
  fi
  [ -n "${BEACON_MAC:-}" ] || [ -n "${BEACON_MFR:-}" ] || return 1
  now=$(date +%s)
  # 宽限期：刚刚扫到过就直接算“在”，不重复扫
  if [ -f "$BEACON_STATE" ]; then
    read -r ts mac rssi < "$BEACON_STATE" 2>/dev/null
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    age=$(( now - ts ))
    if [ "$age" -ge 0 ] && [ "$age" -le "${BEACON_TIMEOUT:-90}" ]; then
      log_group beacon "in" "✓ beacon $mac rssi=$rssi (seen ${age}s ago)"
      return 0
    fi
  fi
  [ -x /data/local/tmp/getbeacon.sh ] || { log_group beacon "noh" "✗ beacon helper missing (/data/local/tmp/getbeacon.sh)"; return 1; }
  uid_su_ok || { log_group beacon "nosu" "✗ beacon: su 1000 unavailable"; return 1; }
  secs="${BEACON_SCAN:-4}"
  macarg="${BEACON_MAC:--}"
  out=$(timeout $(( secs + 5 )) su 1000 -c "/data/local/tmp/getbeacon.sh $secs $macarg ${BEACON_MFR:-}" 2>/dev/null)
  # 扫描器报错（蓝牙关着 / 没有 BLE / 适配器拿不到）要显式 ⚠，不能当成“没扫到”
  case "$out" in
    *ERR:*)
      reason=$(printf '%s\n' "$out" | awk '/ERR:/{print; exit}' | cut -c1-120)
      log_group beacon "err" "✗ beacon scanner unavailable: $reason"
      return 1 ;;
  esac
  # 本轮取 RSSI 最强的一条（HIT <mac> <rssi> <name>）
  best=$(printf '%s\n' "$out" | awk '/^HIT /{ if (best=="" || $3+0 > best+0) { best=$3; mac=$2 } } END { if (best!="") print mac " " best }')
  if [ -z "$best" ]; then
    log_group beacon "out" "✗ beacon not seen in ${secs}s scan"
    return 1
  fi
  bmac=${best%% *}; brssi=${best#* }
  if [ "$brssi" -lt "${BEACON_RSSI:--75}" ]; then
    log_group beacon "weak" "✗ beacon $bmac too far (rssi=$brssi < ${BEACON_RSSI:--75})"
    return 1
  fi
  printf '%s %s %s\n' "$now" "$bmac" "$brssi" > "$BEACON_STATE.$$" 2>/dev/null && mv -f "$BEACON_STATE.$$" "$BEACON_STATE"
  log_group beacon "in" "✓ beacon $bmac rssi=$brssi (${secs}s scan)"
  return 0
}

check_location() {
  # 围栏没启用就是不限制位置（和 check_geo 的 off 分支一致）——别再去扫信标
  if ! limit_on "$GEO_RADIUS_M"; then
    check_geo
    return 0
  fi
  check_beacon && return 0
  check_geo
}

# ---------------- 强制热点信道/带宽 ----------------
# 固件 ACS 会自动选信道（实测易压到被占用的信道，重传率升高）。
# HOTSPOT_CHANNEL_FREQ 填频率(MHz)，如 5745 = ch149；留空 = 交回 ACS。
# HOTSPOT_CHANNEL_WIDTH 填 20/40/80；留空 = 只带频率、不加 -w。
# 命令：cmd wifi force-softap-channel enabled <freq> [-w <width>]
FORCE_CH_STATE=/data/local/tmp/auto_hotspot.channel

# 下发强制信道；只有命令成功才写状态文件，失败留给主循环重试
apply_forced_channel() {
  local want got ifc real

  [ -z "$HOTSPOT_CHANNEL_FREQ" ] && return 0

  # 老版本 Android 的 cmd wifi 没有 force-softap-channel，直接放弃固定信道
  if ! cmd_wifi_has 'force-softap-channel'; then
    log_group ch "unsupported" "· cmd wifi on this device lacks force-softap-channel; fixed-channel setting ignored"
    return 0
  fi

  if [ -n "$HOTSPOT_CHANNEL_WIDTH" ]; then
    want="${HOTSPOT_CHANNEL_FREQ}/${HOTSPOT_CHANNEL_WIDTH}MHz"
  else
    want="${HOTSPOT_CHANNEL_FREQ}"
  fi

  got=$(cat "$FORCE_CH_STATE" 2>/dev/null)
  [ "$got" = "$want" ] && return 0

  if [ -n "$HOTSPOT_CHANNEL_WIDTH" ]; then
    cmd wifi force-softap-channel enabled "$HOTSPOT_CHANNEL_FREQ" -w "$HOTSPOT_CHANNEL_WIDTH" >/dev/null 2>&1
  else
    cmd wifi force-softap-channel enabled "$HOTSPOT_CHANNEL_FREQ" >/dev/null 2>&1
  fi
  if [ $? -ne 0 ]; then
    log_group ch "fail-${want}" "· forcing channel ${want} failed (hotspot may not be ready), retrying next round"
    return 1
  fi

  printf '%s' "$want" > "$FORCE_CH_STATE"

  # 回读实际生效的信道，作为证据记一条
  ifc=$(ap_iface)
  real=""
  if [ -n "$ifc" ]; then
    real=$(iw dev "$ifc" info 2>/dev/null | grep 'channel' | head -1 | tr -s ' ')
  fi
  if [ -n "$real" ]; then
    log "✓ forced hotspot channel ${want} (actual:${real})"
  else
    log "✓ forced hotspot channel ${want}"
  fi
  return 0
}

# 主循环幂等刷新：仅在热点已开时尝试，避免频繁拉起 cmd wifi 进程
refresh_forced_channel() {
  [ -z "$HOTSPOT_CHANNEL_FREQ" ] && return 0
  is_hotspot_on || return 0
  apply_forced_channel
}

# 关热点时清除强制，交还 ACS，避免影响用户手动开启的热点
clear_forced_channel() {
  [ -f "$FORCE_CH_STATE" ] || return 0
  cmd wifi force-softap-channel disabled >/dev/null 2>&1
  rm -f "$FORCE_CH_STATE"
  log "· channel forcing cancelled, hotspot back to ACS auto-select"
}

# ---------------- 热点开关 ----------------
# 热点依赖 Wi-Fi 射频；飞行模式后可能被关掉，先打开
ensure_wifi_on() {
  case "$(cmd wifi status 2>/dev/null)" in
    *"Wifi is disabled"*)
      log "· Wi-Fi radio is off (airplane mode?), enabling it first"
      cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
      # 轮询等射频起来（原 sleep 3）；最多 5 秒
      local _w=0
      while [ "$_w" -lt 10 ]; do
        case "$(cmd wifi status 2>/dev/null)" in
          *"Wifi is disabled"*) sleep 0.5; _w=$((_w + 1)) ;;
          *) break ;;
        esac
      done
      ;;
  esac
}

enable_hotspot() {
  is_hotspot_on && { log_group act "enable-skip" "· hotspot already running, skipping enable"; return 0; }
  # 2.02：重新开热点时清掉 TTL 缓存，保证 vpnshare/dhcpdns/clients 立即各跑一次（不等 60s）。
  _VPN_ENSURE_LAST=0; _VPN_ENSURE_SIG=""; _DHCP_ENSURE_LAST=0; _CLIENTS_APPLY_LAST=0
  softap_no_idle_off
  ensure_wifi_on
  apply_forced_channel   # 必须在 softap 启动前下发，启动时才会采用

  # 优先 TetheringManager（与"设置"同路径，沿用系统保存的热点配置并建立 DHCP/NAT）
  log "→ enabling hotspot (TetheringManager)"
  local msg
  msg=""
  if uid_su_ok; then
    msg=$(timeout 45 su 1000 -c "$TETHER_SH start" 2>&1)
  else
    log "  · skipping TetheringManager (root solution lacks su <uid>)"
  fi
  log "  tethering: $msg"
  case "$msg" in
    OK) ;;
    *)
      log "  TetheringManager failed, falling back to cmd wifi start-softap (clients may have no internet)"
      case "$HOTSPOT_SECURITY" in
        open|owe|owe_transition)
          cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
        *)
          cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" "$HOTSPOT_PASSWORD" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
      esac
      ;;
  esac

  # 首次开热点/换信道时 TetheringManager 可能 >6 秒才起来：轮询等待（最多 15 秒），
  # 代替原来的 sleep 6+3+3 固定盲等。不能只因一次检查失败就丢掉所有权标记，
  # 否则主循环会把它当成“用户手动开的热点”永远不关。
  wait_hotspot on 15
  if is_hotspot_on; then
    # is_hotspot_on 也可能靠 dumpsys tethering 的 TetheredState 抢先成立（链路还没 UP）→
    # 那时 ap_iface 还是空的，apply_alias 会走 usb 回退把 192.168.1.1 临时挂到 rndis0 上。
    # 等 ap_iface 真的出现再继续（最多 10s，超时打一行 ⚠）。
    _wi=0
    while [ -z "$(ap_iface)" ] && [ "$_wi" -lt 20 ]; do sleep 0.5; _wi=$((_wi + 1)); done
    [ -n "$(ap_iface)" ] || log "⚠ hotspot reported on but no AP interface appeared after 10s"
    : > "$OWNED"
    apply_alias
    clients_apply
    portfwd_apply
    vpn_ensure
    dhcp_dns_guard
    vip_guard
    log "✓ hotspot enabled (marked as opened by this script)"
    log_group act "ours" "· hotspot state: opened by this script"
  else
    log "✗ failed to enable hotspot"
    log_group act "fail" "✗ failed to enable hotspot"
    # AP 起不来但 USB 已共享时，USB-only 仍要继续中转/DNS。
    if [ -n "$(share_ifaces)" ]; then
      apply_alias
      vpn_ensure
      dhcp_dns_guard
      vip_guard
    fi
  fi
}

disable_hotspot() {
  local cause="$1"
  # 本次热点生命周期结束：清掉空闲计时，避免下次开启时立刻触发 CLIENTS_IDLE
  rm -f "$IDLE_FILE"
  # 竞态保护：如果这期间已进入强制模式，就别关
  # 例外：飞行模式守护（cause=airplane）优先级高于强制模式，必须关
  if [ -f "$FORCE_FILE" ] && [ "$cause" != "airplane" ]; then
    log "· force mode active, cancelling hotspot shutdown"
    return 0
  fi
  log "→ disabling hotspot"
  uid_su_ok && timeout 45 su 1000 -c "$TETHER_SH stop" >/dev/null 2>&1
  wait_hotspot off 3
  if is_hotspot_on; then
    cmd wifi stop-softap >/dev/null 2>&1
    wait_hotspot off 3
  fi
  if is_hotspot_on; then
    log "✗ hotspot did not turn off (marker kept, retrying next round)"
  else
    clients_clear
    portfwd_clear
    rm -f "$OWNED"
    clear_forced_channel
    # 只关了 AP：如果 USB 还在共享，vpnshare/DNS 代理不能撤。
    if [ -n "$(share_ifaces)" ]; then
      vpn_ensure
    else
      vpn_teardown
      netmon_dns_off
    fi
    log "✓ hotspot disabled"
    log_group act "off" "· hotspot state: off"
  fi
}

# ---------------- 飞行模式守护 ----------------
# 飞行模式一旦打开：热点让位（优先级高于强制模式），并把 Wi-Fi / 蓝牙 / 移动数据关掉。
# 飞行模式关闭后自动恢复原逻辑（强制模式会重新开热点）。
airplane_on() {
  local v
  v=$(settings get global airplane_mode_on 2>/dev/null)
  case "$v" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  # 设置项读不到时，改问 connectivity 服务
  v=$(cmd connectivity airplane-mode 2>/dev/null)
  case "$v" in
    enabled)  return 0 ;;
    disabled) return 1 ;;
  esac
  return 1
}

# 关掉某一路射频（已经是关闭状态就连命令都不发）
airplane_radio_off() {
  case "$1" in
    wifi)
      case "$(cmd wifi status 2>/dev/null)" in
        *"Wifi is enabled"*)
          log "· ✈ airplane mode: turning Wi-Fi off"
          svc wifi disable >/dev/null 2>&1 || cmd wifi set-wifi-enabled disabled >/dev/null 2>&1
          ;;
      esac ;;
    bt)
      case "$(settings get global bluetooth_on 2>/dev/null)" in
        1)
          log "· ✈ airplane mode: turning Bluetooth off"
          svc bluetooth disable >/dev/null 2>&1
          ;;
      esac ;;
    data)
      case "$(settings get global mobile_data 2>/dev/null)" in
        1)
          log "· ✈ airplane mode: turning mobile data off"
          svc data disable >/dev/null 2>&1
          ;;
      esac ;;
  esac
  return 0
}

# ---------------- 飞行模式状态记忆 ----------------
# 进入飞行模式前把"热点所有权 / 强制模式 / 三路射频"记到文件里，
# 飞行模式结束后原样恢复；daemon 重启也不会丢。
AP_STATE=/data/local/tmp/auto_hotspot.airplane

airplane_snapshot() {
  [ -f "$AP_STATE" ] && return 0          # 只在进入时记一次，不覆盖
  local owner force wifi bt data
  if [ -f "$FORCE_FILE" ]; then force=1; else force=0; fi
  if is_hotspot_on; then
    if [ -f "$OWNED" ]; then owner=ours; else owner=manual; fi
  else
    owner=off
  fi
  case "$(cmd wifi status 2>/dev/null)" in
    *"Wifi is enabled"*) wifi=1 ;;
    *) wifi=0 ;;
  esac
  case "$(settings get global bluetooth_on 2>/dev/null)" in 1) bt=1 ;; *) bt=0 ;; esac
  case "$(settings get global mobile_data 2>/dev/null)" in 1) data=1 ;; *) data=0 ;; esac
  {
    echo "ts=$(date +%s)"
    echo "owner=$owner"
    echo "force=$force"
    echo "wifi=$wifi"
    echo "bt=$bt"
    echo "data=$data"
  } > "$AP_STATE" 2>/dev/null
  log "· ✈ snapshot before airplane mode: hotspot=$owner force=$force wifi=$wifi bt=$bt data=$data"
}

airplane_radio_on() {
  case "$1" in
    wifi) log "· ✈ restoring Wi-Fi"; svc wifi enable >/dev/null 2>&1 ;;
    bt)   log "· ✈ restoring Bluetooth"; svc bluetooth enable >/dev/null 2>&1 ;;
    data) log "· ✈ restoring mobile data"; svc data enable >/dev/null 2>&1 ;;
  esac
  return 0
}

airplane_restore() {
  [ -f "$AP_STATE" ] || return 0
  local owner force wifi bt data k v
  owner=off; force=0; wifi=0; bt=0; data=0
  while IFS='=' read -r k v; do
    case "$k" in
      owner) owner="$v" ;;
      force) force="$v" ;;
      wifi)  wifi="$v" ;;
      bt)    bt="$v" ;;
      data)  data="$v" ;;
    esac
  done < "$AP_STATE"
  rm -f "$AP_STATE"

  log "· ✈ left airplane mode, restoring: hotspot=$owner force=$force wifi=$wifi bt=$bt data=$data"
  [ "${AIRPLANE_RESTORE:-1}" = "1" ] || { log "  · restore disabled (AIRPLANE_RESTORE=0)"; return 0; }

  [ "$wifi" = "1" ] && airplane_radio_on wifi
  [ "$bt" = "1" ] && airplane_radio_on bt
  [ "$data" = "1" ] && airplane_radio_on data

  # 强制模式标记本来就没删，主循环的 force 分支会自己把热点开回来；
  # 条件模式下主循环会在条件满足时重开。只有"用户手动开的"没人管，这里补一次。
  if [ "$owner" = "manual" ] && [ "${AIRPLANE_RESTORE_HOTSPOT:-1}" = "1" ]; then
    if is_hotspot_on; then
      log "  · hotspot is already back on"
    else
      log "  · restoring the manually-opened hotspot"
      enable_hotspot
      rm -f "$OWNED"     # 恢复后仍算"手动开的"，主循环继续不碰它
    fi
  fi
  return 0
}

# 返回 0 = 飞行模式已接管，本轮跳过；返回 1 = 继续按原逻辑走
airplane_guard() {
  if [ "${AIRPLANE_GUARD:-1}" != "1" ] || ! airplane_on; then
    # 清掉去重状态，下次进入飞行模式能重新记一行
    [ -f "$STATE_DIR/air" ] && rm -f "$STATE_DIR/air" "$STATE_DIR/air.msg"
    airplane_restore
    return 1
  fi

  log_group air "on" "· ✈ airplane mode on: hotspot held off, radios released"
  airplane_snapshot

  if is_hotspot_on; then
    if [ "${AIRPLANE_OFF_HOTSPOT:-1}" = "1" ] || [ -f "$OWNED" ] || [ -f "$FORCE_FILE" ]; then
      log "→ airplane mode: disabling hotspot (force mode overridden)"
      disable_hotspot airplane
    else
      log_group air "manual" "· ✈ hotspot was opened manually, left alone (AIRPLANE_OFF_HOTSPOT=0)"
    fi
  fi

  [ "${AIRPLANE_OFF_WIFI:-1}" = "1" ] && airplane_radio_off wifi
  [ "${AIRPLANE_OFF_BT:-1}" = "1" ] && airplane_radio_off bt
  [ "${AIRPLANE_OFF_DATA:-1}" = "1" ] && airplane_radio_off data

  return 0
}

# 1.98（Go 阶段 3a）：热点条件纯决策 helper（ah-netd hotpolicy）。
# 参数：ok reason fail_count close_confirm hotspot_on owned。
# 成功：只写 HOTPOLICY_GO_NEW_FAIL_COUNT / HOTPOLICY_GO_SHOULD_CLOSE / HOTPOLICY_GO_ACTION 并返回 0；
# 参数/退出码（126|127 或其它非 0）/坏 KV/枚举/一致性任一不合法 → 返回 1，调用方回落旧 shell 决策块。
# 校验的是「与输入自洽」：new_fail_count 必须 0（ok=1）或旧值+1（ok=0）；should_close 必须
# 等于 reason=temp || new_fail_count>=CLOSE_CONFIRM（ok=1 恒 0）；action 必须与 ok/on/owned/should_close
# 对应的旧分支一致。校验只决定是否采用 Go 结果；不发日志/事件、不调动作、不碰状态文件。
hotpolicy_go() {
  local ok="$1" reason="$2" fc="$3" cc="$4" on="$5" owned="$6"
  local out rc line k v newfc sc act rsn seen_r=0 seen_n=0 seen_s=0 seen_a=0 exp_fc exp_sc exp_act
  case "$ok" in 0|1) ;; *) return 1 ;; esac
  case "$on" in 0|1) ;; *) return 1 ;; esac
  case "$owned" in 0|1) ;; *) return 1 ;; esac
  case "$fc" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$cc" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" hotpolicy --ok "$ok" --reason "$reason" --fail-count "$fc" --close-confirm "$cc" --hotspot-on "$on" --owned "$owned" 2>/dev/null); rc=$?
  case "$rc" in 0) ;; 126|127) return 1 ;; *) return 1 ;; esac
  newfc="" sc="" act="" rsn=""
  while IFS= read -r line; do
    case "$line" in
      *=*) ;;
      *) return 1 ;;
    esac
    k=${line%%=*}; v=${line#*=}
    case "$k" in
      new_fail_count) [ "$seen_n" = 0 ] || return 1; seen_n=1; newfc=$v ;;
      should_close) [ "$seen_s" = 0 ] || return 1; seen_s=1; sc=$v ;;
      action) [ "$seen_a" = 0 ] || return 1; seen_a=1; act=$v ;;
      reason) [ "$seen_r" = 0 ] || return 1; seen_r=1; rsn=$v ;;
      '') return 1 ;;
      *) ;;   # 未知 key 容忍（前向兼容）
    esac
  done <<EOF
$out
EOF
  [ "$seen_n" = 1 ] && [ "$seen_s" = 1 ] && [ "$seen_a" = 1 ] || return 1
  case "$newfc" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$sc" in 0|1) ;; *) return 1 ;; esac
  case "$act" in enable|disable|keep-ours|keep-manual|debounce|skip-manual|idle-off) ;; *) return 1 ;; esac
  if [ "$seen_r" = 1 ] && [ "$rsn" != "$reason" ]; then return 1; fi
  if [ "$ok" = "1" ]; then
    exp_fc=0; exp_sc=0
    if [ "$on" = "0" ]; then exp_act=enable
    elif [ "$owned" = "1" ]; then exp_act=keep-ours
    else exp_act=keep-manual
    fi
  else
    exp_fc=$((fc + 1))
    if [ "$reason" = "temp" ] || [ "$exp_fc" -ge "$cc" ]; then exp_sc=1; else exp_sc=0; fi
    if [ "$on" = "0" ]; then exp_act=idle-off
    elif [ "$owned" = "0" ]; then exp_act=skip-manual
    elif [ "$exp_sc" = "1" ]; then exp_act=disable
    else exp_act=debounce
    fi
  fi
  [ "$newfc" = "$exp_fc" ] || return 1
  [ "$sc" = "$exp_sc" ] || return 1
  [ "$act" = "$exp_act" ] || return 1
  HOTPOLICY_GO_NEW_FAIL_COUNT=$newfc
  HOTPOLICY_GO_SHOULD_CLOSE=$sc
  HOTPOLICY_GO_ACTION=$act
  return 0
}

# 1.99（Go 阶段 3b）：daemon 优先级/动作纯决策 helper（ah-netd daphase）。
# 输入（18 个）：airplane_on airplane_guard airplane_off_hotspot airplane_off_wifi airplane_off_bt
#   airplane_off_data airplane_restore airplane_restore_hotspot ap_state ap_owner ap_wifi ap_bt ap_data
#   force suspend battery_status owned hotspot_on。
# 成功：只写 DAPHASE_GO_PHASE / DAPHASE_GO_DO_* 并返回 0；参数/退出码/坏 KV/与输入不自洽 → 返回 1，
# 调用方回落旧 shell（airplane_guard / force / suspend 原文保留）。纯决策；不发日志/不调动作/不碰文件。
# 输出固定 16 行（顺序固定，严格校验）：phase + 15 个 do_*（0|1）。实际旧顺序 = airplane > force > suspend > normal。
daphase_go() {
  local a_on="$1" a_guard="$2" a_offh="$3" a_offw="$4" a_offb="$5" a_offd="$6" a_rest="$7" a_resth="$8"
  local ap="$9" ap_owner="${10}" ap_w="${11}" ap_b="${12}" ap_d="${13}" fo="${14}" su="${15}" bat="${16}" owned="${17}" hs="${18}"
  local out rc line k v ek p="" c_air="" c_susp="" c_snap="" c_dis="" c_man="" c_rw="" c_rb="" c_rd=""
  local c_rst="" c_rstd="" c_row="" c_rob="" c_rod="" c_rh="" c_rha="" n=0
  case "$a_on" in 0|1) ;; *) return 1 ;; esac
  case "$a_guard" in 0|1) ;; *) return 1 ;; esac
  case "$a_offh" in 0|1) ;; *) return 1 ;; esac
  case "$a_offw" in 0|1) ;; *) return 1 ;; esac
  case "$a_offb" in 0|1) ;; *) return 1 ;; esac
  case "$a_offd" in 0|1) ;; *) return 1 ;; esac
  case "$a_rest" in 0|1) ;; *) return 1 ;; esac
  case "$a_resth" in 0|1) ;; *) return 1 ;; esac
  case "$ap" in 0|1) ;; *) return 1 ;; esac
  case "$ap_owner" in off|manual|ours) ;; *) return 1 ;; esac
  case "$ap_w" in 0|1) ;; *) return 1 ;; esac
  case "$ap_b" in 0|1) ;; *) return 1 ;; esac
  case "$ap_d" in 0|1) ;; *) return 1 ;; esac
  case "$fo" in 0|1) ;; *) return 1 ;; esac
  case "$su" in 0|1) ;; *) return 1 ;; esac
  case "$bat" in discharging|charging|full|not-charging|unknown) ;; *) return 1 ;; esac
  case "$owned" in 0|1) ;; *) return 1 ;; esac
  case "$hs" in 0|1) ;; *) return 1 ;; esac
  out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" daphase \
    --airplane-on "$a_on" --airplane-guard "$a_guard" --airplane-off-hotspot "$a_offh" \
    --airplane-off-wifi "$a_offw" --airplane-off-bt "$a_offb" --airplane-off-data "$a_offd" \
    --airplane-restore "$a_rest" --airplane-restore-hotspot "$a_resth" \
    --ap-state "$ap" --ap-owner "$ap_owner" --ap-wifi "$ap_w" --ap-bt "$ap_b" --ap-data "$ap_d" \
    --force "$fo" --suspend "$su" --battery-status "$bat" --owned "$owned" --hotspot-on "$hs" 2>/dev/null); rc=$?
  case "$rc" in 0) ;; 126|127) return 1 ;; *) return 1 ;; esac
  set -- phase do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual \
    do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled \
    do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already
  while IFS= read -r line; do
    [ -n "$line" ] || return 1
    [ "$#" -gt 0 ] || return 1
    ek=$1; shift
    k=${line%%=*}; v=${line#*=}
    [ "$k" = "$ek" ] || return 1
    n=$((n + 1))
    case "$k" in
      phase) p=$v ;;
      do_clear_air) c_air=$v ;;
      do_clear_suspend) c_susp=$v ;;
      do_snapshot) c_snap=$v ;;
      do_disable_hotspot) c_dis=$v ;;
      do_air_manual) c_man=$v ;;
      do_radio_off_wifi) c_rw=$v ;;
      do_radio_off_bt) c_rb=$v ;;
      do_radio_off_data) c_rd=$v ;;
      do_restore) c_rst=$v ;;
      do_restore_disabled) c_rstd=$v ;;
      do_radio_on_wifi) c_row=$v ;;
      do_radio_on_bt) c_rob=$v ;;
      do_radio_on_data) c_rod=$v ;;
      do_restore_hotspot) c_rh=$v ;;
      do_restore_hotspot_already) c_rha=$v ;;
    esac
  done <<EOF
$out
EOF
  [ "$#" = 0 ] && [ "$n" = 16 ] || return 1
  case "$p" in airplane|force|suspend_hold|normal) ;; *) return 1 ;; esac
  for v in "$c_air" "$c_susp" "$c_snap" "$c_dis" "$c_man" "$c_rw" "$c_rb" "$c_rd" \
           "$c_rst" "$c_rstd" "$c_row" "$c_rob" "$c_rod" "$c_rh" "$c_rha"; do
    case "$v" in 0|1) ;; *) return 1 ;; esac
  done
  # 与输入自洽（逐项对齐旧分支；任何不一致都回落旧块）
  local exp_phase exp_air exp_susp exp_snap exp_dis exp_man exp_rw exp_rb exp_rd
  local exp_rst exp_rstd exp_row exp_rob exp_rod exp_rh exp_rha
  if [ "$a_guard" = 1 ] && [ "$a_on" = 1 ]; then exp_phase=airplane
  elif [ "$fo" = 1 ]; then exp_phase=force
  elif [ "$su" = 1 ] && [ "$bat" != discharging ]; then exp_phase=suspend_hold
  else exp_phase=normal
  fi
  exp_air=1; exp_susp=0; exp_snap=0; exp_dis=0; exp_man=0; exp_rw=0; exp_rb=0; exp_rd=0
  exp_rst=0; exp_rstd=0; exp_row=0; exp_rob=0; exp_rod=0; exp_rh=0; exp_rha=0
  if [ "$exp_phase" = airplane ]; then
    exp_air=0; exp_snap=1
    if [ "$hs" = 1 ]; then
      if [ "$a_offh" = 1 ] || [ "$owned" = 1 ] || [ "$fo" = 1 ]; then exp_dis=1; else exp_man=1; fi
    fi
    exp_rw=$a_offw; exp_rb=$a_offb; exp_rd=$a_offd
  else
    exp_rst=$ap
    if [ "$ap" = 1 ]; then
      if [ "$a_rest" = 0 ]; then
        exp_rstd=1
      else
        exp_row=$ap_w; exp_rob=$ap_b; exp_rod=$ap_d
        if [ "$ap_owner" = manual ] && [ "$a_resth" = 1 ]; then
          if [ "$hs" = 1 ]; then exp_rha=1; else exp_rh=1; fi
        fi
      fi
    fi
    if [ "$exp_phase" = suspend_hold ]; then
      if [ "$hs" = 1 ] && [ "$owned" = 1 ]; then exp_dis=1; fi
    elif [ "$exp_phase" = normal ] && [ "$su" = 1 ] && [ "$bat" = discharging ]; then
      exp_susp=1
    fi
  fi
  [ "$p" = "$exp_phase" ] && [ "$c_air" = "$exp_air" ] && [ "$c_susp" = "$exp_susp" ] && \
    [ "$c_snap" = "$exp_snap" ] && [ "$c_dis" = "$exp_dis" ] && [ "$c_man" = "$exp_man" ] && \
    [ "$c_rw" = "$exp_rw" ] && [ "$c_rb" = "$exp_rb" ] && [ "$c_rd" = "$exp_rd" ] && \
    [ "$c_rst" = "$exp_rst" ] && [ "$c_rstd" = "$exp_rstd" ] && [ "$c_row" = "$exp_row" ] && \
    [ "$c_rob" = "$exp_rob" ] && [ "$c_rod" = "$exp_rod" ] && [ "$c_rh" = "$exp_rh" ] && \
    [ "$c_rha" = "$exp_rha" ] || return 1
  DAPHASE_GO_PHASE=$p
  DAPHASE_GO_DO_CLEAR_AIR=$c_air
  DAPHASE_GO_DO_CLEAR_SUSPEND=$c_susp
  DAPHASE_GO_DO_SNAPSHOT=$c_snap
  DAPHASE_GO_DO_DISABLE_HOTSPOT=$c_dis
  DAPHASE_GO_DO_AIR_MANUAL=$c_man
  DAPHASE_GO_DO_RADIO_OFF_WIFI=$c_rw
  DAPHASE_GO_DO_RADIO_OFF_BT=$c_rb
  DAPHASE_GO_DO_RADIO_OFF_DATA=$c_rd
  DAPHASE_GO_DO_RESTORE=$c_rst
  DAPHASE_GO_DO_RESTORE_DISABLED=$c_rstd
  DAPHASE_GO_DO_RADIO_ON_WIFI=$c_row
  DAPHASE_GO_DO_RADIO_ON_BT=$c_rob
  DAPHASE_GO_DO_RADIO_ON_DATA=$c_rod
  DAPHASE_GO_DO_RESTORE_HOTSPOT=$c_rh
  DAPHASE_GO_DO_RESTORE_HOTSPOT_ALREADY=$c_rha
  return 0
}

# ---------------- 主循环 ----------------
daemon_proc_running() {
  local d p
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" = "$$" ] && continue
    case "$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac && return 0
  done
  return 1
}
# 原子锁：并发启动时只有一个 mkdir 成功；PID 文件只用于展示/兼容。
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  sleep 1
  OLD=$(cat "$LOCK" 2>/dev/null)
  case "$OLD" in ''|*[!0-9]*) OLD="" ;; esac
  if daemon_proc_running || { [ -n "$OLD" ] && case "$(cat "/proc/$OLD/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac; }; then
    log "daemon already running (PID ${OLD:-?}), this instance exits"
    exit 0
  fi
  rm -rf "$LOCKDIR"
  mkdir "$LOCKDIR" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK"
# 只删自己的 pid 文件/锁目录：防止“旧实例退出时把新实例刚写的锁删掉”的竞态
trap '[ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] && { rm -f "$LOCK"; rmdir "$LOCKDIR" 2>/dev/null; }' EXIT
trap 'exit 0' INT TERM

log_rotate
log "================ daemon started ================"
log "· decision: hotpolicy=${HOTPOLICY_GO:-1} daphase=${DAPHASE_GO:-1} (1=Go, 0=shell fallback)"
DAEMON_LIVE_LOG=1   # 仅真实主循环：force 首次路径观测行；测试 harness 不设 → trace 不受影响
# 启动横幅里把「关掉」的项显式写成 off，方便一眼看出判定范围
_geo_desc="off"
limit_on "$GEO_RADIUS_M" && _geo_desc="${GEO_CENTER_LAT},${GEO_CENTER_LON} r=${GEO_RADIUS_M}m"
_bat_desc="off"
limit_on "$MIN_BATTERY_LEVEL" && _bat_desc=">${MIN_BATTERY_LEVEL}%"
_t_desc() { limit_on "$1" && echo "$1" || echo off; }
log "geofence ${_geo_desc} | battery ${_bat_desc} | batt$(_t_desc "$MAX_BATTERY_TEMP_C")℃ skin$(_t_desc "$MAX_SKIN_TEMP_C")℃ die$(_t_desc "$MAX_DIE_TEMP_C")℃ | interval ${POLL_INTERVAL}s"
compat_init

softap_no_idle_off
[ -n "$(share_ifaces)" ] && apply_alias

# 守护自己低 oom 优先级：厂商清理/内存压力时别先被杀
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null

dhcp_dns_guard
vip_guard
write_daemon_state

[ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1

i=0
fail_count=0
while true; do
  _t0=$(date +%s)
  # 日志轮转每轮都查一次：只在启动时查的话，长跑期间永远不会触发
  # （旧版按 1200 行也是启动时一次，所以那份日志里一直躺着几个月前的行）。
  log_rotate
  # 2.08：倒计时到期 / 按时段自动强制必须在 daphase 读取 FORCE_FILE 之前生效。
  [ -f "$MODDIR/tools/force-schedule.sh" ] && sh "$MODDIR/tools/force-schedule.sh" tick >/dev/null 2>&1
  # 每轮都刷新结构化结论快照；主判定组变化时 log_group 会立即写一次。
  write_daemon_state
  # daphase-begin
  # ---------- 1.99 优先级/动作纯决策（Go 阶段 3b）：airplane > force > suspend > normal ----------
  # Go 优先：DAPHASE_GO=1（默认）+ helper + bin；DAPHASE_GO=0/无 bin/126|127/非 0/坏 KV/不自洽 → 旧 shell 原文块。
  # 只替换优先级与 do_* 标志；log/snapshot/disable/radio/restore/force 主体/正常检查全部保留。
  _dp_go=0
  if [ "${DAPHASE_GO:-1}" = "1" ] && command -v daphase_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then
    if airplane_on; then _dp_air_on=1; else _dp_air_on=0; fi
    case "${AIRPLANE_GUARD:-1}" in 1) _dp_ag=1 ;; *) _dp_ag=0 ;; esac
    case "${AIRPLANE_OFF_HOTSPOT:-1}" in 1) _dp_offh=1 ;; *) _dp_offh=0 ;; esac
    case "${AIRPLANE_OFF_WIFI:-1}" in 1) _dp_offw=1 ;; *) _dp_offw=0 ;; esac
    case "${AIRPLANE_OFF_BT:-1}" in 1) _dp_offb=1 ;; *) _dp_offb=0 ;; esac
    case "${AIRPLANE_OFF_DATA:-1}" in 1) _dp_offd=1 ;; *) _dp_offd=0 ;; esac
    case "${AIRPLANE_RESTORE:-1}" in 1) _dp_rest=1 ;; *) _dp_rest=0 ;; esac
    case "${AIRPLANE_RESTORE_HOTSPOT:-1}" in 1) _dp_resth=1 ;; *) _dp_resth=0 ;; esac
    _dp_ap=0; _dp_owner=off; _dp_aw=0; _dp_ab=0; _dp_ad=0
    if [ -f "$AP_STATE" ]; then
      _dp_ap=1
      while IFS='=' read -r _k _v; do
        case "$_k" in
          owner) _dp_owner=$_v ;;
          wifi) [ "$_v" = "1" ] && _dp_aw=1 ;;
          bt) [ "$_v" = "1" ] && _dp_ab=1 ;;
          data) [ "$_v" = "1" ] && _dp_ad=1 ;;
        esac
      done < "$AP_STATE"
      case "$_dp_owner" in manual|ours) ;; *) _dp_owner=off ;; esac
    fi
    if [ -f "$FORCE_FILE" ]; then _dp_fo=1; else _dp_fo=0; fi
    if [ -f "$SUSPEND_FILE" ]; then _dp_su=1; else _dp_su=0; fi
    _dp_bat=unknown
    case "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" in
      Discharging) _dp_bat=discharging ;;
      Charging) _dp_bat=charging ;;
      Full) _dp_bat=full ;;
      "Not charging") _dp_bat=not-charging ;;
    esac
    if is_hotspot_on; then _dp_hs=1; else _dp_hs=0; fi
    if [ -f "$OWNED" ]; then _dp_owned=1; else _dp_owned=0; fi
    if daphase_go "$_dp_air_on" "$_dp_ag" "$_dp_offh" "$_dp_offw" "$_dp_offb" "$_dp_offd" "$_dp_rest" "$_dp_resth" \
        "$_dp_ap" "$_dp_owner" "$_dp_aw" "$_dp_ab" "$_dp_ad" "$_dp_fo" "$_dp_su" "$_dp_bat" "$_dp_owned" "$_dp_hs"; then
      _dp_go=1
    fi
  fi

  # ---- 飞行模式守护（最高优先）：[Go] phase=airplane → 按 do_* 标志执行原动作；
  #      非 airplane → 旧 airplane_guard 的 return 1 分支（清 air 去重状态 + airplane_restore）。
  #      [回落] _dp_go=0 → 原样调用 airplane_guard（内部自己清状态/恢复/接管）。airplane 模式下不清状态。
  _dp_air=0
  if [ "$_dp_go" = "1" ]; then
    if [ "$DAPHASE_GO_PHASE" = "airplane" ]; then
      _dp_air=1
      if [ "${DAEMON_LIVE_LOG:-0}" = "1" ] && [ "${_dp_logged:-0}" != "1" ]; then
        log "· daphase: Go path active (phase=airplane)"; _dp_logged=1
      fi
      log_group air "on" "· ✈ airplane mode on: hotspot held off, radios released"
      [ "$DAPHASE_GO_DO_SNAPSHOT" = "1" ] && airplane_snapshot
      if [ "$DAPHASE_GO_DO_DISABLE_HOTSPOT" = "1" ]; then
        log "→ airplane mode: disabling hotspot (force mode overridden)"
        disable_hotspot airplane
      elif [ "$DAPHASE_GO_DO_AIR_MANUAL" = "1" ]; then
        log_group air "manual" "· ✈ hotspot was opened manually, left alone (AIRPLANE_OFF_HOTSPOT=0)"
      fi
      [ "$DAPHASE_GO_DO_RADIO_OFF_WIFI" = "1" ] && airplane_radio_off wifi
      [ "$DAPHASE_GO_DO_RADIO_OFF_BT" = "1" ] && airplane_radio_off bt
      [ "$DAPHASE_GO_DO_RADIO_OFF_DATA" = "1" ] && airplane_radio_off data
    else
      [ "$DAPHASE_GO_DO_CLEAR_AIR" = "1" ] && [ -f "$STATE_DIR/air" ] && rm -f "$STATE_DIR/air" "$STATE_DIR/air.msg"
      [ "$DAPHASE_GO_DO_RESTORE" = "1" ] && airplane_restore
    fi
  else
  # ---------- 飞行模式守护：优先级最高，连强制模式也让位（回落原文）----------
  if airplane_guard; then _dp_air=1; fi
  fi
  if [ "$_dp_air" = "1" ]; then
    fail_count=0
    write_daemon_state
    poll_sleep
    continue
  fi

  dhcp_dns_guard
  vip_guard

  # ---------- 强制模式：无视一切条件，只保证热点开着 ----------
  # [Go] phase=force（force 优先于 suspend，且不看 SUSPEND_FILE）；[回落] 原文条件 [ -f "$FORCE_FILE" ]。
  _dp_force=0
  if [ "$_dp_go" = "1" ]; then
    if [ "$DAPHASE_GO_PHASE" = "force" ]; then _dp_force=1; fi
  else
    if [ -f "$FORCE_FILE" ]; then _dp_force=1; fi
  fi
  if [ "$_dp_force" = "1" ]; then
    fail_count=0
    softap_no_idle_off
    log_group act "force" "· force mode (ignoring charge/temperature/location conditions)"
    ensure_wifi_on
    _force_hs_on=0
    if is_hotspot_on; then
      _force_hs_on=1
      apply_alias
      refresh_forced_channel
      ensure_firewall
      clients_apply
      portfwd_apply
      vpn_ensure
    else
      log "→ force mode: hotspot is off, enabling again"
      enable_hotspot
    fi
    # USB-only：AP 没开也要保持别名和共享规则
    if [ -n "$(share_ifaces)" ]; then
      # 2.02：hotspot 已 on 时上面已 apply_alias + vpn_ensure；旧版这里又调一次
      # （vpnshare ensure ~0.5s/轮 重复）→ 只在 AP 没开（USB-only / 刚刚拉不起来）时补。
      if [ "$_force_hs_on" != 1 ]; then apply_alias; vpn_ensure; fi
      dhcp_dns_guard
      vip_guard
    fi
    [ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1
    # 每实例首次进入 force 的路径观测（不参与决策；非 daphase-* 抽取块）。
    if [ "${DAEMON_LIVE_LOG:-0}" = "1" ] && [ "${_dp_logged:-0}" != "1" ]; then
      if [ "$_dp_go" = "1" ]; then
        log "· daphase: Go path active (phase=force)"
      else
        log "· daphase: shell fallback"
      fi
      _dp_logged=1
    fi
  stats_tick
  netmon_tick
    i=$((i+1))
    write_daemon_state
    poll_sleep
    continue
  fi

  # ---------- 空闲自动关闭后的挂起 ----------
  # 只有"拔掉充电器"才解除：下次插上算新的一次使用，会重新尝试开热点
  # [Go] phase=suspend_hold → 按 do_disable_hotspot 关热点并早退；do_clear_suspend → rm + log 后落入 normal。
  # [回落] _dp_go=0 → 原文 case（Discharging 清 SUSPEND_FILE 后落入 normal；其它 hold 早退）。
  if [ "$_dp_go" = "1" ]; then
    if [ "$DAPHASE_GO_PHASE" = "suspend_hold" ]; then
      if [ "${DAEMON_LIVE_LOG:-0}" = "1" ] && [ "${_dp_logged:-0}" != "1" ]; then
        log "· daphase: Go path active (phase=suspend_hold)"; _dp_logged=1
      fi
      [ "$DAPHASE_GO_DO_DISABLE_HOTSPOT" = "1" ] && disable_hotspot
      log_group act "suspend" "· idle-off suspended, waiting for the charger to be removed"
      stats_tick; netmon_tick
      write_daemon_state
      poll_sleep
      continue
    fi
    if [ "$DAPHASE_GO_DO_CLEAR_SUSPEND" = "1" ]; then
      rm -f "$SUSPEND_FILE"
      log "idle suspend cleared (charger removed)"
    fi
  else
  if [ -f "$SUSPEND_FILE" ]; then
    case "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" in
      Discharging)
        rm -f "$SUSPEND_FILE"
        log "idle suspend cleared (charger removed)"
        ;;
      *)
        if is_hotspot_on && [ -f "$OWNED" ]; then disable_hotspot; fi
        log_group act "suspend" "· idle-off suspended, waiting for the charger to be removed"
        stats_tick; netmon_tick
        write_daemon_state
        poll_sleep
        continue
        ;;
    esac
  fi
  fi
  # daphase-end

  # 1.99 观测：每实例首次决定后记一行实际路径（在 daphase-* 抽取块之外；不参与决策）。
  if [ "${_dp_logged:-0}" != "1" ]; then
    if [ "$_dp_go" = "1" ]; then
      log "· daphase: Go path active (phase=$DAPHASE_GO_PHASE)"
    else
      log "· daphase: shell fallback"
    fi
    _dp_logged=1
  fi

  ok=1
  reason=""
  check_charging || { ok=0; reason="charge"; }
  [ "$ok" = "1" ] && { check_temp || { ok=0; reason="temp"; }; }
  # 充电/温度都过了才需要热点；此时若 Wi-Fi 射频被关（飞行模式）先打开，
  # 否则定位（依赖 Wi-Fi 扫描）失败会导致热点永远起不来。
  [ "$ok" = "1" ] && ensure_wifi_on
  [ "$ok" = "1" ] && { check_location || { ok=0; reason="geo"; }; }

  # ---------- 热点条件纯决策（1.98 / Go 阶段 3a）----------
  # Go 优先：ok/reason/fail_count/CLOSE_CONFIRM + is_hotspot_on/[ -f OWNED ] → ah-netd hotpolicy；
  # helper 校验失败（HOTPOLICY_GO=0 / 无 bin / 126|127 / 非 0 / 坏 KV）时执行下方原样保留的旧 shell 决策块。
  # 这里只做纯决策：条件采集/ensure_wifi_on/动作/日志/事件/force/airplane/suspend/idle 都未改。
  # hotpolicy-begin
  _hp_go=0
  if [ "${HOTPOLICY_GO:-1}" = "1" ] && command -v hotpolicy_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then
    if is_hotspot_on; then _hp_on=1; else _hp_on=0; fi
    if [ -f "$OWNED" ]; then _hp_owned=1; else _hp_owned=0; fi
    if hotpolicy_go "$ok" "$reason" "$fail_count" "$CLOSE_CONFIRM" "$_hp_on" "$_hp_owned"; then
      _hp_go=1
    fi
  fi

  if [ "$_hp_go" = "1" ]; then
    fail_count=$HOTPOLICY_GO_NEW_FAIL_COUNT
    should_close=$HOTPOLICY_GO_SHOULD_CLOSE
    case "$HOTPOLICY_GO_ACTION" in
      enable) enable_hotspot ;;
      keep-ours) log_group act "keep-ours" "· conditions met, hotspot kept (opened by this script)" ;;
      keep-manual) log_group act "keep-manual" "· conditions met, hotspot was opened manually, leaving it alone" ;;
      disable) disable_hotspot ;;
      debounce) log_group act "debounce" "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round" ;;
      skip-manual) log_group act "skip-manual" "· conditions not met, but hotspot was opened manually, not closing it" ;;
      idle-off) log_group act "idle-off" "· conditions not met, hotspot stays off" ;;
      *) ;;   # helper 已校验 7 枚举；不可达。
    esac
  fi

  # HOTPOLICY_GO=0 / 无 bin / 126|127 / 非 0 / 坏 KV：旧 shell 决策块（原文保留，仅多一层 if 包裹）↓
  if [ "$_hp_go" = "0" ]; then
  if [ "$ok" = "1" ]; then
    fail_count=0
  else
    fail_count=$((fail_count + 1))
  fi

  should_close=0
  if [ "$ok" = "0" ]; then
    case "$reason" in
      temp) should_close=1 ;;
      *)    [ "$fail_count" -ge "$CLOSE_CONFIRM" ] && should_close=1 ;;
    esac
  fi

  if [ "$ok" = "1" ]; then
    if is_hotspot_on; then
      if [ -f "$OWNED" ]; then
        log_group act "keep-ours" "· conditions met, hotspot kept (opened by this script)"
      else
        log_group act "keep-manual" "· conditions met, hotspot was opened manually, leaving it alone"
      fi
    else
      enable_hotspot
    fi
  else
    if is_hotspot_on; then
      if [ -f "$OWNED" ]; then
        if [ "$should_close" = "1" ]; then
          disable_hotspot
        else
          log_group act "debounce" "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round"
        fi
      else
        log_group act "skip-manual" "· conditions not met, but hotspot was opened manually, not closing it"
      fi
    else
      log_group act "idle-off" "· conditions not met, hotspot stays off"
    fi
  fi
  fi
  # hotpolicy-end

  # ---------- 空闲自动关闭 ----------
  if [ "$ok" = "1" ] && is_hotspot_on && [ -f "$OWNED" ] && limit_on "$IDLE_OFF_MIN"; then
    _ifc=$(ap_iface); _cnt=0
    [ -n "$_ifc" ] && _cnt=$(iw dev "$_ifc" station dump 2>/dev/null | grep -c '^Station')
    if [ "${_cnt:-0}" -gt 0 ]; then
      rm -f "$IDLE_FILE"
    else
      _now=$(date +%s); _since=$(cat "$IDLE_FILE" 2>/dev/null)
      [ -z "$_since" ] && { echo "$_now" > "$IDLE_FILE"; _since=$_now; }
      if [ $((_now - _since)) -ge $((IDLE_OFF_MIN * 60)) ]; then
        log "no client for ${IDLE_OFF_MIN} min, turning hotspot off (resumes after the charger is removed)"
        disable_hotspot; touch "$SUSPEND_FILE"; rm -f "$IDLE_FILE"
      fi
    fi
  fi

  if [ -n "$(share_ifaces)" ]; then
    apply_alias
    refresh_forced_channel
    ensure_firewall
    clients_apply
    portfwd_apply
    vpn_ensure
    dhcp_dns_guard
    vip_guard
  else
    vpn_teardown
  fi

  [ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1
  stats_tick
  netmon_tick

  i=$((i+1))
  if [ $((i % 20)) -eq 0 ]; then
    if is_hotspot_on; then hs=on; else hs=off; fi
    log "· heartbeat #${i}: conditions=${ok} hotspot=${hs} battery=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%"
  fi

  write_daemon_state
  poll_sleep
done
