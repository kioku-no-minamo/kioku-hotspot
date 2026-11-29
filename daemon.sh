#!/system/bin/sh
# 自动热点守护：充电+电量+温度+位置 条件满足时开启热点
MODDIR=${0%/*}
. "$MODDIR/config.conf"

LOG=/data/local/tmp/auto_hotspot.log
OWNED=/data/local/tmp/auto_hotspot.owned          # 存在 => 热点由本脚本开启
LOCK=/data/local/tmp/auto_hotspot.pid             # 单实例锁
STATE_DIR=/data/local/tmp/auto_hotspot.state      # 每组上次状态键（日志去重）
LASTFIX=/data/local/tmp/auto_hotspot.lastfix      # "ts lat lon"
DIEHIST=/data/local/tmp/auto_hotspot.diehist      # "ts die_temp" 滑动窗口
TETHER_SH=/data/local/tmp/tether.sh               # TetheringManager 启停器（uid 1000）
ALIAS_STATE=/data/local/tmp/auto_hotspot.alias    # 上次添加的别名地址
FORCE_FILE=/data/local/tmp/auto_hotspot.force     # 存在 => 强制模式（忽略所有条件）

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# 按"组"去重写日志：charge / temp / geo / act 各自独立，只在变化时输出
log_group() {
  local grp="$1" key="$2" msg="$3" f
  [ -z "$grp" ] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null
  f="$STATE_DIR/$grp"
  [ "$(cat "$f" 2>/dev/null)" = "$key" ] && return 0
  printf '%s' "$key" > "$f"
  log "$msg"
}

log_rotate() {
  local n
  n=$(wc -l < "$LOG" 2>/dev/null || echo 0)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if [ "$n" -gt 1200 ]; then
    tail -n 300 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    log "（日志已滚动，保留最近 300 行）"
  fi
}

# ---------------- 运行环境能力探测 ----------------
# 只用于"缺能力时给出明确提示并降级"，在能力齐全的设备上完全走原路径。
CAPS_FILE=/data/local/tmp/auto_hotspot.caps

# 部分 root 方案（如 Magisk）不支持 `su <uid> -c`；本模块定位/热点启停依赖它
uid_su_ok() {
  if [ -z "$AH_UID_SU" ]; then
    if su 1000 -c true >/dev/null 2>&1; then
      AH_UID_SU=1
    else
      AH_UID_SU=0
      log "⚠ 当前 root 方案不支持 su <uid> -c：定位与 TetheringManager 启停将不可用"
      log "  建议改用 KernelSU / APatch 获得完整功能"
    fi
  fi
  [ "$AH_UID_SU" = "1" ]
}

# 本机 cmd wifi 是否支持某子命令（结果缓存，避免每轮拉进程）
cmd_wifi_has() {
  [ -f "$CAPS_FILE" ] || cmd wifi help > "$CAPS_FILE" 2>/dev/null
  grep -q -- "$1" "$CAPS_FILE" 2>/dev/null
}

# ---------------- AP 接口 ----------------
# Android 的 sed 是 toybox 版，不支持 \{1,\} 之类 BRE 扩展，用 grep+cut
ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' \
    | head -1 \
    | cut -d: -f2 \
    | tr -d ' '
}

is_hotspot_on() {
  [ -n "$(ap_iface)" ] && return 0
  # 兜底：只解析 "Tether state:" 小节（事件历史里也有 TetheredState，不能全局 grep）
  dumpsys tethering 2>/dev/null | awk '
    /Tether state:/ { f=1; n=0; next }
    f { n++; if (n>8) f=0; if ($0 ~ /- TetheredState/) { found=1; f=0 } }
    END { exit !found }' && return 0
  return 1
}

net24() { echo "$1" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}'; }

# 给 AP 接口加固定别名地址；配置改了地址会先移除旧别名
apply_alias() {
  local ifc old
  ifc=$(ap_iface)
  [ -z "$ifc" ] && return 1

  old=$(cat "$ALIAS_STATE" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$PHONE_ALIAS_IP" ]; then
    ip addr del "$old/${PHONE_ALIAS_PREFIX:-24}" dev "$ifc" 2>/dev/null \
      && log "· 已移除旧别名 $old"
    ip route del "$(net24 "$old")" dev "$ifc" table local_network 2>/dev/null
    rm -f "$ALIAS_STATE"
  fi

  [ -z "$PHONE_ALIAS_IP" ] && return 0

  if ip addr show dev "$ifc" 2>/dev/null | grep -q "inet ${PHONE_ALIAS_IP}/"; then
    echo "$PHONE_ALIAS_IP" > "$ALIAS_STATE"
    ip route replace "$(net24 "$PHONE_ALIAS_IP")" dev "$ifc" table local_network 2>/dev/null
    return 0
  fi
  if ip addr replace "${PHONE_ALIAS_IP}/${PHONE_ALIAS_PREFIX:-24}" dev "$ifc" 2>/dev/null; then
    echo "$PHONE_ALIAS_IP" > "$ALIAS_STATE"
    log "✓ 已为 $ifc 添加固定地址 ${PHONE_ALIAS_IP}"
    # 关键：Android 不用 main 表选路。别名网段必须同时写进 local_network 表，
    # 否则手机主动发往该网段的包会按默认网络（蜂窝）发走，导致不通。
    ip route replace "$(net24 "$PHONE_ALIAS_IP")" dev "$ifc" table local_network 2>/dev/null \
      && log "✓ 已添加路由 $(net24 "$PHONE_ALIAS_IP") → local_network"
    return 0
  fi
  log "✗ 添加固定地址 ${PHONE_ALIAS_IP} 失败"
  return 1
}

# 放行热点网段访问 SSH(8022)。Termux 的 TERMUX_SSHD 链末尾是"其余全 DROP"。
ensure_firewall() {
  local ifc nets n cnt
  ifc=$(ap_iface)
  [ -z "$ifc" ] && return 0
  command -v iptables >/dev/null 2>&1 || return 0
  iptables -S TERMUX_SSHD >/dev/null 2>&1 || return 0

  nets=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
  [ -z "$nets" ] && return 0

  for n in $nets; do
    n=$(net24 "$n")
    cnt=$(iptables -S TERMUX_SSHD 2>/dev/null | grep -cF -- "-s $n -p tcp -m tcp --dport 8022 -j ACCEPT")
    [ "${cnt:-0}" -eq 1 ] && continue
    while iptables -C TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null; do
      iptables -D TERMUX_SSHD -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null || break
    done
    iptables -I TERMUX_SSHD 1 -s "$n" -p tcp --dport 8022 -j ACCEPT 2>/dev/null \
      && log "✓ 防火墙已放行 $n → 8022"
  done
  return 0
}

# ---------------- VPN 共享（热点流量走 Android 的 VPN）----------------
# 实现在 vpnshare.sh 里，这里只做"每轮对一次账"的薄封装。
# 它自己判断：没热点/没 VPN/已关闭都不动；环境变了（VPN 重连换了表）或规则被系统
# 重建链冲掉了才重下发。失败绝不半途留规则。
VPN_SHARE_SH="$MODDIR/vpnshare.sh"
NOTIFY_SH="$MODDIR/tools/notify.sh"        # 常驻通知（Termux:API），失败不影响守护
vpn_ensure()   { [ -f "$VPN_SHARE_SH" ] && sh "$VPN_SHARE_SH" ensure   >/dev/null 2>&1; }
vpn_teardown() { [ -f "$VPN_SHARE_SH" ] && sh "$VPN_SHARE_SH" teardown >/dev/null 2>&1; }

# ---------------- 可选功能（默认关闭，未启用时不产生任何副作用） ----------------
clients_apply() { [ -x "$MODDIR/tools/clients.sh" ] && sh "$MODDIR/tools/clients.sh" apply >/dev/null 2>&1; }
clients_clear() { [ -x "$MODDIR/tools/clients.sh" ] && sh "$MODDIR/tools/clients.sh" clear >/dev/null 2>&1; }
portfwd_apply() { [ "${PORTFWD_ENABLE:-0}" = "1" ] && [ -x "$MODDIR/tools/portfwd.sh" ] && sh "$MODDIR/tools/portfwd.sh" apply >/dev/null 2>&1; }
portfwd_clear() { [ -x "$MODDIR/tools/portfwd.sh" ] && sh "$MODDIR/tools/portfwd.sh" clear >/dev/null 2>&1; }
stats_tick()    { [ "${STATS_ENABLE:-0}" = "1" ] && [ -x "$MODDIR/tools/stats.sh" ] && sh "$MODDIR/tools/stats.sh" tick >/dev/null 2>&1; }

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
        log "· status=${status}(暂停/旁路) 但检测到已接充电器，按插电处理"
      else
        log_group charge "not-charging" "✗ 未接充电器 (status=${status})"; return 1
      fi
      ;;
    *)
      log_group charge "not-charging" "✗ 未充电 (status=${status:-?})"; return 1
      ;;
  esac

  if [ -z "$volt" ] || [ -z "$cur" ]; then
    power="?"
    log "⚠ 取不到电压/电流字段（ROM 差异），功率仅跳过展示，不影响判定"
  else
    power=$(awk -v v="$volt" -v i="$cur" 'BEGIN{
      p=v*i/1000000; if(p<0)p=-p; printf "%.2f", p }')
  fi

  if [ "$status" = "5" ]; then
    log_group charge "full" "✓ 已充满 (status=5)，电量 ${level}%"
    return 0
  fi

  if [ -n "$level" ] && awk -v l="$level" -v t="$MIN_BATTERY_LEVEL" 'BEGIN{exit !(l>t)}'; then
    log_group charge "ok" "✓ 已接电(${status}), 电量 ${level}% > ${MIN_BATTERY_LEVEL}% (功率 ${power}W)"
    return 0
  fi
  log_group charge "low" "✗ 电量不足: 充电中但 ${level}% <= ${MIN_BATTERY_LEVEL}%"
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

  if awk -v t="$btemp" -v m="$MAX_BATTERY_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "bat" "✗ 电池温度 ${btemp}℃ > ${MAX_BATTERY_TEMP_C}℃"
    return 1
  fi
  if [ -n "$skin" ] && awk -v t="$skin" -v m="$MAX_SKIN_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "skin" "✗ 机身温度 ${skin}℃ > ${MAX_SKIN_TEMP_C}℃"
    return 1
  fi
  if awk -v t="$die" -v m="$DIE_HARD_C" 'BEGIN{exit !(t>m)}'; then
    die_avg=$(die_update_avg "$die")
    log_group temp "die-hard" "✗ 芯片温度瞬时 ${die}℃ > 硬上限 ${DIE_HARD_C}℃"
    return 1
  fi
  die_avg=$(die_update_avg "$die")
  if awk -v t="$die_avg" -v m="$MAX_DIE_TEMP_C" 'BEGIN{exit !(t>m)}'; then
    log_group temp "die" "✗ 芯片温度 均${die_avg}℃(瞬${die}℃) > ${MAX_DIE_TEMP_C}℃"
    return 1
  fi

  skin_fmt=$(awk -v v="${skin:-0}" 'BEGIN{printf "%.1f", v}')
  log_group temp "ok" "✓ 温度 电池 ${btemp}℃ / 机身 ${skin_fmt}℃ / 芯片 均${die_avg}℃(瞬${die}℃)"
  return 0
}

# ---------------- 位置 ----------------
# 热点开启时 STA 会断开，fused/network 定位依赖 Wi-Fi 扫描，坐标可能漂出围栏，
# 造成"开→关→开"抖动，所以热点开着时沿用 LOC_TTL 内的旧定位。
# 完全取不到定位时（如飞行模式关了 Wi-Fi），允许沿用 LOC_FALLBACK_TTL 内的最后坐标。
check_geo() {
  local out lat lon ts age src lat2 lon2 fage

  src="实时"
  # 我们自己维持热点期间，AP 开着时 STA 关闭，fused/network 基本拿不到新定位。
  # 因此在 LOC_TTL 内直接沿用缓存，避免每次都白跑一次 app_process。
  if [ -f "$LASTFIX" ]; then
    read -r ts lat lon < "$LASTFIX" 2>/dev/null
    if [ -n "$ts" ] && [ -n "$lat" ] && [ -n "$lon" ]; then
      age=$(( $(date +%s) - ts ))
      if [ -f "$OWNED" ] && [ "$age" -ge 0 ] && [ "$age" -lt "$LOC_TTL" ]; then
        src="缓存"
      elif is_hotspot_on && [ "$age" -ge 0 ] && [ "$age" -lt "$LOC_TTL" ]; then
        src="缓存"
      fi
    fi
  fi

  if [ "$src" = "实时" ]; then
    if uid_su_ok; then
      out=$(su 1000 -c /data/local/tmp/getloc.sh 2>/dev/null)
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
      printf "%s %s %s\n" "$(( $(date +%s) - fage ))" "$lat" "$lon" > "$LASTFIX"
      if [ "$fage" -gt "${LOC_FRESH_MAX:-600}" ]; then
        src="缓存(${fage}s前)"
      else
        src="实时"
      fi
    else
      # 拿不到新鲜定位
      lat=""; lon=""
      if [ -f "$LASTFIX" ]; then
        read -r ts lat lon < "$LASTFIX" 2>/dev/null
        age=$(( $(date +%s) - ts ))
        if [ -z "$lat" ]; then
          log_group geo "none" "✗ 位置不可用: ${out:-空}，且无历史坐标"
          return 1
        fi
        if [ -f "$OWNED" ]; then
          # 热点是我们在维持：物理上无法刷新定位，沿用旧坐标（不设过期），
          # 否则会陷入"热点开着→定位失败→关热点→能定位→再开"的慢振荡。
          src="缓存(旧${age}s)"
        else
          if [ "$age" -lt 0 ]; then
            log_group geo "none" "✗ 位置时间戳异常"
            return 1
          elif [ "$age" -lt "$LOC_FALLBACK_TTL" ]; then
            src="回退${age}s"
          elif [ "${LOC_LAST_RESORT_TTL:-0}" -gt 0 ] && [ "$age" -lt "$LOC_LAST_RESORT_TTL" ]; then
            # 长时间拿不到任何定位（室内无 GPS、其它 App 未在定位）时，
            # 最后一次已知坐标仍可作为兜底，否则热点永远开不起来。
            src="最后已知${age}s"
            log "⚠ 已 ${age}s 未取得新定位，沿用最后已知坐标兜底"
          else
            log_group geo "none" "✗ 位置不可用: ${out:-空}，且无 ${LOC_FALLBACK_TTL}s 内历史坐标"
            return 1
          fi
        fi
      else
        log_group geo "none" "✗ 位置不可用: ${out:-空}"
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
    log_group geo "in" "✓ 位置(${src}) $lat,$lon 在 ${GEO_RADIUS_M}m 内"
    return 0
  fi
  log_group geo "out" "✗ 位置(${src}) $lat,$lon 超出 ${GEO_RADIUS_M}m 围栏"
  return 1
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
    log_group ch "unsupported" "· 本机 cmd wifi 不支持 force-softap-channel，已忽略固定信道设置"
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
    log_group ch "fail-${want}" "· 强制信道 ${want} 下发失败（热点可能未就绪），下轮重试"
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
    log "✓ 已强制热点信道 ${want}（实际:${real}）"
  else
    log "✓ 已强制热点信道 ${want}"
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
  log "· 已取消强制信道，热点恢复 ACS 自动选择"
}

# ---------------- 热点开关 ----------------
# 热点依赖 Wi-Fi 射频；飞行模式后可能被关掉，先打开
ensure_wifi_on() {
  case "$(cmd wifi status 2>/dev/null)" in
    *"Wifi is disabled"*)
      log "· Wi-Fi 射频是关闭状态（可能是飞行模式），先打开"
      cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
      sleep 3
      ;;
  esac
}

enable_hotspot() {
  is_hotspot_on && { log_group act "enable-skip" "· 热点已在运行，跳过开启"; return 0; }
  ensure_wifi_on
  apply_forced_channel   # 必须在 softap 启动前下发，启动时才会采用

  # 优先 TetheringManager（与"设置"同路径，沿用系统保存的热点配置并建立 DHCP/NAT）
  log "→ 开启热点（TetheringManager）"
  local msg
  msg=""
  if uid_su_ok; then
    msg=$(su 1000 -c "$TETHER_SH start" 2>&1)
  else
    log "  · 跳过 TetheringManager（root 方案不支持 su <uid>）"
  fi
  log "  tethering: $msg"
  case "$msg" in
    OK) ;;
    *)
      log "  TetheringManager 失败，回退 cmd wifi start-softap（可能连不上网）"
      case "$HOTSPOT_SECURITY" in
        open|owe|owe_transition)
          cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
        *)
          cmd wifi start-softap "$HOTSPOT_SSID" "$HOTSPOT_SECURITY" "$HOTSPOT_PASSWORD" -b "$HOTSPOT_BAND" >/dev/null 2>&1 ;;
      esac
      ;;
  esac

  sleep 6
  if is_hotspot_on; then
    : > "$OWNED"
    apply_alias
    clients_apply
    portfwd_apply
    vpn_ensure
    log "✓ 热点已开启（标记为本脚本开启）"
    log_group act "ours" "· 热点状态：本脚本开启"
  else
    log "✗ 热点开启失败"
    log_group act "fail" "✗ 热点开启失败"
  fi
}

disable_hotspot() {
  # 竞态保护：如果这期间已进入强制模式，就别关
  if [ -f "$FORCE_FILE" ]; then
    log "· 检测到强制模式已开启，取消关闭热点"
    return 0
  fi
  log "→ 关闭热点"
  uid_su_ok && su 1000 -c "$TETHER_SH stop" >/dev/null 2>&1
  sleep 3
  if is_hotspot_on; then
    cmd wifi stop-softap >/dev/null 2>&1
    sleep 3
  fi
  if is_hotspot_on; then
    log "✗ 热点未能关闭（保留标记，下轮重试）"
  else
    clients_clear
    portfwd_clear
    rm -f "$OWNED"
    clear_forced_channel
    vpn_teardown
    log "✓ 热点已关闭"
    log_group act "off" "· 热点状态：已关闭"
  fi
}

# ---------------- 主循环 ----------------
if [ -f "$LOCK" ]; then
  OLD=$(cat "$LOCK" 2>/dev/null)
  case "$OLD" in ''|*[!0-9]*) OLD="" ;; esac
  if [ -n "$OLD" ] && [ -d "/proc/$OLD" ]; then
    OLDCMD=$(tr '\0' ' ' < "/proc/$OLD/cmdline" 2>/dev/null)
    case "$OLDCMD" in
      *auto_hotspot/daemon.sh*)
        log "已有守护在跑 (PID $OLD)，本实例退出"
        exit 0
        ;;
    esac
  fi
fi
echo $$ > "$LOCK"
# 只删自己的 pid 文件：防止“旧实例退出时把新实例刚写的 pid 删掉”的竞态
trap '[ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] && rm -f "$LOCK"' EXIT
trap 'exit 0' INT TERM

log_rotate
log "================ 守护启动 ================"
log "围栏 ${GEO_CENTER_LAT},${GEO_CENTER_LON} r=${GEO_RADIUS_M}m | 电量>${MIN_BATTERY_LEVEL}% | 电池${MAX_BATTERY_TEMP_C}℃ 机身${MAX_SKIN_TEMP_C}℃ 芯片${MAX_DIE_TEMP_C}℃ | 间隔 ${POLL_INTERVAL}s"

is_hotspot_on && apply_alias

[ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1

i=0
fail_count=0
while true; do
  # ---------- 强制模式：无视一切条件，只保证热点开着 ----------
  if [ -f "$FORCE_FILE" ]; then
    fail_count=0
    log_group act "force" "· 强制模式（忽略充电/温度/位置条件）"
    ensure_wifi_on
    if is_hotspot_on; then
      apply_alias
      refresh_forced_channel
      ensure_firewall
      clients_apply
      portfwd_apply
      vpn_ensure
    else
      log "→ 强制模式：热点不在，重新开启"
      enable_hotspot
    fi
    [ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1
  stats_tick
    i=$((i+1))
    sleep "$POLL_INTERVAL"
    continue
  fi

  ok=1
  reason=""
  check_charging || { ok=0; reason="charge"; }
  [ "$ok" = "1" ] && { check_temp || { ok=0; reason="temp"; }; }
  # 充电/温度都过了才需要热点；此时若 Wi-Fi 射频被关（飞行模式）先打开，
  # 否则定位（依赖 Wi-Fi 扫描）失败会导致热点永远起不来。
  [ "$ok" = "1" ] && ensure_wifi_on
  [ "$ok" = "1" ] && { check_geo || { ok=0; reason="geo"; }; }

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
        log_group act "keep-ours" "· 条件满足，热点保持（本脚本开启）"
      else
        log_group act "keep-manual" "· 条件满足，热点为用户手动开启，不干预"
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
          log_group act "debounce" "· 条件暂不满足($fail_count/${CLOSE_CONFIRM}, $reason)，热点保持，等下轮"
        fi
      else
        log_group act "skip-manual" "· 条件不满足，但热点为用户手动开启，不关闭"
      fi
    else
      log_group act "idle-off" "· 条件不满足，热点保持关闭"
    fi
  fi

  if is_hotspot_on; then
    apply_alias
    refresh_forced_channel
    ensure_firewall
    clients_apply
    portfwd_apply
    vpn_ensure
  else
    vpn_teardown
  fi

  [ -f "$NOTIFY_SH" ] && sh "$NOTIFY_SH" tick >/dev/null 2>&1
  stats_tick

  i=$((i+1))
  if [ $((i % 20)) -eq 0 ]; then
    if is_hotspot_on; then hs=on; else hs=off; fi
    log "· 心跳 #${i}: 条件=${ok} 热点=${hs} 电池=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%"
  fi

  sleep "$POLL_INTERVAL"
done
