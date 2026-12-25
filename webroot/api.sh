#!/system/bin/sh
# webroot/api.sh —— Auto Hotspot WebUI 的后端接口
#
# 设计原则：只"读"运行时状态 + 调用模块里【已有】的脚本，
# 不复制、也不改动 daemon.sh / vpnshare.sh / forceap.sh 的任何判定逻辑。
#
# 用法：
#   sh api.sh status          # 机器可读的 KV 状态（WebUI 轮询用）
#   sh api.sh config          # 输出 config.conf 原文
#   sh api.sh save            # 校验并把 /data/local/tmp/ah_webui.conf.new 装入
#   sh api.sh clients         # 客户端列表（KV）
#   sh api.sh ap              # 热点 AP 配置原文
#   sh api.sh loc             # 立即定位（可能耗时 10~40s）
#   sh api.sh log [N|err]     # 日志
#   sh api.sh logarchives     # 日志归档列表（KV：count=N + archive=name|size|mtime，新→旧）
#   sh api.sh logarchive NAME [LINES]  # 读取归档（basename；默认最后 300 行，夹在 1..1000）
#   sh api.sh forceap on|off  # 强制模式（转 tools/forceap.sh）
#   sh api.sh restart         # 重启守护（转 tools/restart.sh）
#   sh api.sh vpn ...         # VPN 共享（转 tools/vpn.sh）
#   sh api.sh pcip [MAC]      # 按 MAC 查 IP（转 tools/pcip.sh）
#   sh api.sh net [天]        # 流量统计（转 tools/netmon.sh report）
#   sh api.sh netreset        # 清空流量统计
#   sh api.sh dnshealth       # DNS 可观测性 KV（tools/dns-report.sh 原样输出）

MOD=$(cd "${0%/*}/.." 2>/dev/null && pwd)
[ -d "$MOD" ] || MOD=/data/adb/modules/auto_hotspot
T=${AH_TMP_DIR:-/data/local/tmp}
LOG=$T/auto_hotspot.log
AH_LOG_DIR=${AH_LOG_DIR:-$T/ah_logs}   # logrotate.sh 的归档目录；测试/离线用 env 覆盖
CFG=$MOD/config.conf
NEW=$T/ah_webui.conf.new

[ -f "$CFG" ] && . "$CFG" 2>/dev/null
# 结构化状态（docs/27 §P0-3/P0-5）：结论/健康/网络字段都读 ah_state/*.json，
# 不再 grep 日志英文、不再 cut 竖线分隔的 STATE 文件。旧文件仅作迁移期 fallback。
MODDIR=$MOD
STATE_SCHEMA_DIR=${STATE_SCHEMA_DIR:-$MOD/conf/schema}
. "$MOD/tools/state.sh"

kv() { printf '%s=%s\n' "$1" "$(printf '%s' "${2-}" | tr '\n\r\t' '   ')"; }
num() { case "${1-}" in ''|*[!0-9]*) printf '%s' "${2-}" ;; *) printf '%s' "$1" ;; esac; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}

# 每个条件组"最后一次结论"，用于展示 ✓/✗。
#
# 首选 daemon.sh 写的结构化状态 daemon.json（charge/temp/geo/act 是完整日志行，
# 文案仍与 LOG_RULES 对齐）；daemon.json 还不存在时回退旧的日志 grep（迁移期）。
last_verdicts() {
  local dv="$AH_STATE_DIR/daemon.json" c="" t="" g="" a="" old="" oc="" ot="" og="" oa=""
  if [ -f "$dv" ]; then
    c=$(state_get "$dv" charge 2>/dev/null)
    t=$(state_get "$dv" temp 2>/dev/null)
    g=$(state_get "$dv" geo 2>/dev/null)
    a=$(state_get "$dv" act 2>/dev/null)
  fi
  # force 模式下 daemon 不评估充/温/位置 → daemon.json 里这几组为空；用主日志里的上一轮结论补齐
  # （与旧行为一致：UI 仍显示最后一次判定），同时不让空状态把旧结论盖掉。
  if { [ -z "$c" ] || [ -z "$t" ] || [ -z "$g" ] || [ -z "$a" ]; } && [ -f "$LOG" ]; then
    old=$(awk '
      /✓ temps:|✗ battery temp|✗ skin temp|✗ die temp/                              { t = $0 }
      /✓ on charger|✓ fully charged|✗ no charger|✗ not charging|✗ battery too low/  { c = $0 }
      /✓ location|✗ location/                                                       { g = $0 }
      /· force mode|· conditions met|· hotspot state|· ✈ airplane mode/             { a = $0 }
      END { print "c=" c; print "t=" t; print "g=" g; print "a=" a }' "$LOG")
    [ -z "$c" ] && c=$(printf '%s\n' "$old" | sed -n 's/^c=//p')
    [ -z "$t" ] && t=$(printf '%s\n' "$old" | sed -n 's/^t=//p')
    [ -z "$g" ] && g=$(printf '%s\n' "$old" | sed -n 's/^g=//p')
    [ -z "$a" ] && a=$(printf '%s\n' "$old" | sed -n 's/^a=//p')
  fi
  printf 'last_charge=%s\nlast_temp=%s\nlast_geo=%s\nlast_act=%s\n' "$c" "$t" "$g" "$a"
}

do_status() {
  local pid ifc ncli alias tun rules lf tmp fu fs fleft fnow

  kv now "$(date +%s)"

  # ---- 守护 ----
  pid=$(num "$(cat "$T/auto_hotspot.pid" 2>/dev/null)" "")
  if [ -n "$pid" ] && [ -d "/proc/$pid" ] \
     && case "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac; then
    kv alive 1
  else
    kv alive 0; pid=""
  fi
  kv pid "$pid"
  [ -f "$T/auto_hotspot.force" ] && kv force 1 || kv force 0
  # 2.08：强制模式倒计时 / 来源（manual|schedule）；倒计时到期后 force_until 视为 0。
  fu=0; fs=""; fleft=0
  if [ -f "$T/auto_hotspot.force" ]; then
    [ -f "$T/auto_hotspot.force_until" ] && fu=$(num "$(tr -d ' \r\n' < "$T/auto_hotspot.force_until")" 0)
    case "$fu" in ''|*[!0-9]*) fu=0 ;; esac
    [ -f "$T/auto_hotspot.force_src" ] && fs=$(tr -d ' \r\n' < "$T/auto_hotspot.force_src")
    case "$fs" in schedule|manual) ;; *) fs=manual ;; esac
    if [ "$fu" -gt 0 ] 2>/dev/null; then
      fnow=$(date +%s)
      if [ "$fu" -gt "$fnow" ]; then fleft=$((fu - fnow)); else fu=0; fi
    fi
  fi
  kv force_until "$fu"
  kv force_left "$fleft"
  kv force_src "$fs"
  [ -f "$T/auto_hotspot.owned" ] && kv owned 1 || kv owned 0

  # ---- 热点 ----
  ifc=$(ap_iface)
  kv ap "$ifc"
  if [ -n "$ifc" ]; then kv ap_up 1; else kv ap_up 0; fi
  ncli=0
  [ -n "$ifc" ] && ncli=$(iw dev "$ifc" station dump 2>/dev/null | grep -c '^Station')
  kv clients "$(num "$ncli" 0)"
  alias=""
  [ -n "$ifc" ] && alias=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | tr '\n' ' ')
  kv alias_ip "$alias"
  kv alias_cfg "$PHONE_ALIAS_IP"

  # ---- 电池 ----
  kv batt_status "$(cat /sys/class/power_supply/battery/status 2>/dev/null)"
  kv batt_level "$(num "$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)" "")"
  tmp=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
  case "$tmp" in ''|*[!0-9-]*) kv batt_temp "" ;; *) kv batt_temp "$(awk -v t="$tmp" 'BEGIN{printf "%.1f", t/10}')" ;; esac

  # ---- 条件结论（来自日志）----
  last_verdicts

  # ---- 定位缓存 ----
  lf=$(cat "$T/auto_hotspot.lastfix" 2>/dev/null)
  kv lastfix "$lf"

  # ---- BLE 信标（状态页用）----
  be=$(sed -n 's/^BEACON_ENABLE=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$be" ] || be=0
  kv beacon_enable "$be"
  bmac=$(sed -n 's/^BEACON_MAC=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  bmfr=$(sed -n 's/^BEACON_MFR=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  kv beacon_mac "$bmac"
  kv beacon_mfr "$bmfr"
  bto=$(sed -n 's/^BEACON_TIMEOUT=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$bto" ] || bto=90
  kv beacon_timeout "$bto"
  bs=off; bts=""; brssi=""; bseen=""; bage=""
  if [ "$be" = 1 ]; then
    if [ -s "$T/auto_hotspot.beacon" ]; then
      bts=$(cut -d' ' -f1 "$T/auto_hotspot.beacon" 2>/dev/null)
      bseen=$(cut -d' ' -f2 "$T/auto_hotspot.beacon" 2>/dev/null)
      brssi=$(cut -d' ' -f3 "$T/auto_hotspot.beacon" 2>/dev/null)
      case "$bts" in ''|*[!0-9]*) bts=0 ;; esac
      bage=$(( $(date +%s) - bts ))
      if [ "$bage" -ge 0 ] && [ "$bage" -le "$bto" ]; then bs=in; else bs=out; fi
    else
      bs=never
    fi
  fi
  kv beacon_state "$bs"
  kv beacon_seen "$bseen"
  kv beacon_rssi "$brssi"
  kv beacon_age "$bage"
  # ---- VPN 共享（轻量信号，详细用 vpn status）----
  [ -f "$T/auto_hotspot.vpn.off" ] && kv vpn_off 1 || kv vpn_off 0
  rules=$(ip rule 2>/dev/null | grep -cE '^(20400|20450|20500):')
  kv vpn_rules "$(num "$rules" 0)"
  tun=$(ip -o link 2>/dev/null | awk -F': ' '$2 ~ /^(tun|wg|ppp|tap)[0-9a-zA-Z_]*$/ {print $2; exit}')
  kv vpn_iface "$tun"
  if [ -f "$AH_STATE_DIR/vpn.json" ]; then
    kv vpn_state "want=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null) state=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null) tun=$(state_get "$AH_STATE_DIR/vpn.json" tun 2>/dev/null) dns=$(state_get "$AH_STATE_DIR/vpn.json" dns 2>/dev/null)"
  else
    kv vpn_state ""
  fi
  kv net_mode "$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)"
  kv failopen "$(state_get "$AH_STATE_DIR/net.json" fail_open 2>/dev/null)"
  kv dns_probe "$(state_get "$AH_STATE_DIR/net.json" dns_probe 2>/dev/null)"

  # ---- DHCP DNS 下发 ----
  df=$(sed -n 's/^DHCP_DNS=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$df" ] || df=1
  da=$(sed -n 's/^DHCP_DNS_ADDR=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$da" ] || da=192.168.1.1
  kv dhcp_dns "$df"
  kv dhcp_addr "$da"
  [ -f "$T/ah_dhcpdns.on" ] && kv dhcp_state on || kv dhcp_state off

  # ---- VIP 固定入口 ----
  vf=$(sed -n 's/^VIP_FORWARD=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$vf" ] || vf=0
  va=$(sed -n 's/^VIP_ADDR=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  [ -n "$va" ] || va=192.168.1.2
  vm=$(sed -n 's/^VIP_PC_MAC=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  vmap=$(sed -n 's/^VIP_MAP=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  kv vip_forward "$vf"
  kv vip_addr "$va"
  kv vip_pc_mac "$vm"
  kv vip_map "$vmap"
  if [ -s "$T/ah_vip.state" ]; then
    kv vip_state on
    kv vip_target "$(head -1 "$T/ah_vip.state" 2>/dev/null | cut -d'|' -f3)"
    kv vip_maps "$(grep -c . "$T/ah_vip.state" 2>/dev/null)"
  else
    kv vip_state off
    kv vip_target ""
    kv vip_maps 0
  fi

  # ---- 配置 / 日志元信息 ----
  kv cfg_mtime "$(stat -c %Y "$CFG" 2>/dev/null)"
  kv log_lines "$(num "$(wc -l < "$LOG" 2>/dev/null)" 0)"
  kv poll "$POLL_INTERVAL"
  kv geo_r "$GEO_RADIUS_M"

  # ---- 发布指纹 / 模块完整性（manifest.sh verify 写的 integrity.json）----
  kv integrity_ok "$(state_get "$AH_STATE_DIR/integrity.json" ok 2>/dev/null)"
  kv integrity_missing "$(state_get "$AH_STATE_DIR/integrity.json" missing 2>/dev/null)"
  kv integrity_changed "$(state_get "$AH_STATE_DIR/integrity.json" changed 2>/dev/null)"
  kv integrity_checked_ts "$(state_get "$AH_STATE_DIR/integrity.json" checked_ts 2>/dev/null)"
  kv build_id "$(sed -n 's/^buildId=//p' "$MOD/module.prop" 2>/dev/null | head -1)"
}

do_clients() {
  local ifc vf va vm vmap
  ifc=$(ap_iface)
  kv ifc "$ifc"
  [ -z "$ifc" ] && return 0
  iw dev "$ifc" station dump 2>/dev/null | awk '
    function flush() {
      if (m != "") printf "sta=%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n", m, s, i, rb, tb, rp, tp, tr, tf, sa, txr, rxr, ct, au, ex
    }
    /^Station/ { flush(); m = $2; s="?"; i="?"; rb="0"; tb="0"; rp="0"; tp="0"; tr="0"; tf="0"; sa="?"; txr="?"; rxr="?"; ct="?"; au="?"; ex="?"; next }
    /^[ \t]*inactive time:/ { i = $3 }
    /^[ \t]*rx bytes:/      { rb = $3 }
    /^[ \t]*tx bytes:/      { tb = $3 }
    /^[ \t]*rx packets:/    { rp = $3 }
    /^[ \t]*tx packets:/    { tp = $3 }
    /^[ \t]*tx retries:/    { tr = $3 }
    /^[ \t]*tx failed:/     { tf = $3 }
    /^[ \t]*signal:/        { s = $2 }
    /^[ \t]*signal avg:/    { sa = $0; sub(/.*:[ \t]*/, "", sa) }
    /^[ \t]*tx bitrate:/    { txr = $0; sub(/.*:[ \t]*/, "", txr) }
    /^[ \t]*rx bitrate:/    { rxr = $0; sub(/.*:[ \t]*/, "", rxr) }
    /^[ \t]*connected time:/ { ct = $3 }
    /^[ \t]*authorized:/    { au = $2 }
    /^[ \t]*expected throughput:/ { ex = $0; sub(/.*:[ \t]*/, "", ex) }
    END { flush() }'
  ip neigh show dev "$ifc" 2>/dev/null | awk '
    $1 !~ /:/ { m = "-"; for (i = 1; i <= NF; i++) if ($i == "lladdr") m = $(i + 1)
                printf "neigh=%s|%s\n", $1, m }'
  dumpsys tethering 2>/dev/null | grep -oE 'client: /[0-9.]+ \([0-9a-fA-F:]+\)' \
    | awk '{
        line=$0; sub(/^client: \//, "", line);
        ip=line; sub(/ .*/, "", ip);
        mac=line; sub(/.*\(/, "", mac); sub(/\).*/, "", mac);
        if (ip != "" && mac != "") print "lease=" ip "|" mac
      }'
  vf=$(sed -n 's/^VIP_FORWARD=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"'); [ -n "$vf" ] || vf=0
  va=$(sed -n 's/^VIP_ADDR=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"'); [ -n "$va" ] || va=192.168.1.2
  vm=$(sed -n 's/^VIP_PC_MAC=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  vmap=$(sed -n 's/^VIP_MAP=//p' "$CFG" 2>/dev/null | tail -1 | tr -d ' \r"')
  kv vip_forward "$vf"
  kv vip_addr "$va"
  kv vip_pc_mac "$vm"
  kv vipmap "$vmap"
}
do_loc() {
  local out lat lon age ts
  out=$(su 1000 -c /data/local/tmp/getloc.sh 2>/dev/null || echo NONE)
  case "$out" in
    NONE|ERR:*|"") echo "NONE"; return 0 ;;
  esac
  lat=$(echo "$out" | cut -d, -f1)
  lon=$(echo "$out" | cut -d, -f2)
  age=$(echo "$out" | cut -d, -f5)
  case "$age" in ''|*[!0-9-]*) age=0 ;; esac
  [ "$age" -lt 0 ] && age=0
  ts=$(( $(date +%s) - age ))
  printf '%s %s %s\n' "$ts" "$lat" "$lon" > /data/local/tmp/auto_hotspot.lastfix
  printf '[%s] ✓ location manual %s,%s age=%ss\n' "$(date '+%m-%d %H:%M:%S')" "$lat" "$lon" "$age" >> "$LOG"
  echo "$out"
}

do_log() {
  case "${1:-}" in
    err) grep -aE '✗|ERROR|FAIL|ERR' "$LOG" 2>/dev/null | tail -n 40 ;;
    ''|*[!0-9]*) tail -n 60 "$LOG" 2>/dev/null ;;
    *) tail -n "$1" "$LOG" 2>/dev/null ;;
  esac
}

log_archive_name_ok() {
  local n="${1-}"
  # 只接受 logrotate.sh 生成的 basename：auto_hotspot-YYYYmmdd-HHMMSS*.log。
  # 先限制时间戳形状，再限制字符集，最后挡掉 ../ 与子目录（不依赖外部命令）。
  case "$n" in
    auto_hotspot-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]*.log) ;;
    *) return 1 ;;
  esac
  case "$n" in
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*|*..*|*/*) return 1 ;;
  esac
  return 0
}

log_file_size() {
  local s
  s=$(stat -c %s "$1" 2>/dev/null)
  case "$s" in ''|*[!0-9]*) s=$(wc -c < "$1" 2>/dev/null | tr -d ' \r') ;; esac
  case "$s" in ''|*[!0-9]*) s=0 ;; esac
  printf '%s' "$s"
}

log_file_mtime() {
  local t
  # Android 的 stat -c %Y；Windows/MSYS 无 stat 时退回 GNU/BusyBox date -r。
  t=$(stat -c %Y "$1" 2>/dev/null)
  case "$t" in ''|*[!0-9]*) t=$(date -r "$1" +%s 2>/dev/null) ;; esac
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  printf '%s' "$t"
}

# 列出 AH_LOG_DIR 下的归档：count=N + 每行 archive=<name>|<size>|<mtime_epoch>，按 mtime/名称新→旧。
# 目录不存在 / 没有归档时只输出 count=0 并 exit 0。
do_logarchives() {
  local dir="$AH_LOG_DIR" f b sz mt n=0 rows=""
  if [ -d "$dir" ]; then
    for f in "$dir"/auto_hotspot-*.log; do
      [ -f "$f" ] || continue
      b=${f##*/}
      log_archive_name_ok "$b" || continue
      sz=$(log_file_size "$f")
      mt=$(log_file_mtime "$f")
      rows="${rows}${mt}|${b}|${sz}
"
      n=$((n + 1))
    done
  fi
  printf 'count=%s\n' "$n"
  [ "$n" -gt 0 ] || return 0
  # 不用 sort：mtime 数值降序，其次名称降序（同秒归档也能稳定倒序）。awk 插入排序，归档量很小。
  printf '%s' "$rows" | awk -F'|' '
    $0 == "" { next }
    { n++; mt[n] = $1 + 0; nm[n] = $2; sz[n] = $3 + 0 }
    END {
      for (i = 1; i <= n; i++) {
        vmt = mt[i]; vnm = nm[i]; vsz = sz[i]; j = i - 1
        while (j >= 1 && (mt[j] < vmt || (mt[j] == vmt && nm[j] < vnm))) {
          mt[j+1] = mt[j]; nm[j+1] = nm[j]; sz[j+1] = sz[j]; j--
        }
        mt[j+1] = vmt; nm[j+1] = vnm; sz[j+1] = vsz
      }
      for (i = 1; i <= n; i++) printf "archive=%s|%s|%s\n", nm[i], sz[i], mt[i]
    }'
}

# 读取某个归档的最后 N 行。只 tail 不 cat 整文件；清掉 NUL/ANSI 等控制字节，保留 UTF-8 高位字节。
do_logarchive() {
  local name="${1-}" lines="${2:-300}" f
  if ! log_archive_name_ok "$name"; then
    echo "ERR 归档名不合法"
    return 2
  fi
  f="$AH_LOG_DIR/$name"
  if [ -L "$f" ] || [ ! -f "$f" ]; then
    echo "ERR 归档不存在"
    return 1
  fi
  case "$lines" in ''|*[!0-9]*) lines=300 ;; esac
  [ "$lines" -lt 1 ] && lines=1
  [ "$lines" -gt 1000 ] && lines=1000
  LC_ALL=C tail -n "$lines" "$f" 2>/dev/null \
    | LC_ALL=C tr -d '\000-\010\013\014\016-\037\177'
}

do_save() {
  [ -f "$NEW" ] || { echo "ERR 没有收到新配置"; return 1; }
  if ! sh -n "$NEW" 2>/dev/null; then
    echo "ERR 语法检查未通过，已放弃写入"
    rm -f "$NEW"; return 1
  fi
  local k miss=""
  for k in MIN_BATTERY_LEVEL GEO_CENTER_LAT GEO_CENTER_LON GEO_RADIUS_M POLL_INTERVAL; do
    grep -qE "^$k=" "$NEW" || miss="$miss $k"
  done
  if [ -n "$miss" ]; then
    echo "ERR 缺少关键配置项:$miss"
    rm -f "$NEW"; return 1
  fi
  # 1.85：后端兜底校验（WebUI 前端范围校验可被直接 API 绕过；与前端同一份 schema/规则）。
  # 非 strict：历史 warning 允许保存；只有 error（类型/范围/枚举/allow_empty 等）才拒绝。
  if [ -f "$MOD/tools/config-validate.sh" ]; then
    local vout vrc vline
    vout=$(sh "$MOD/tools/config-validate.sh" --file "$NEW" --quiet 2>&1); vrc=$?
    if [ "$vrc" -ne 0 ]; then
      vline=$(printf '%s\n' "$vout" | head -n 1)
      echo "ERR 配置校验未通过: ${vline:-config-validate rc=$vrc}"
      rm -f "$NEW"; return 1
    fi
  fi
  local bk tmp
  bk=""
  if [ -f "$CFG" ]; then
    bk="$CFG.bak.$(date +%m%d%H%M%S)"
    cp -f "$CFG" "$bk" || { echo "ERR 备份失败"; return 1; }
  fi
  tmp="$CFG.new.$$"
  if cp -f "$NEW" "$tmp" 2>/dev/null && mv -f "$tmp" "$CFG" 2>/dev/null; then
    echo "OK $bk"
    rm -f "$NEW"
    # 2.03：配置已写入；热点通知降载（SOFTAP_NOTIFY_OPT）立即 setprop（属性生效仍等客户端重连/重启热点）。
    if [ -f "$MOD/tools/softap-notify.sh" ]; then sh "$MOD/tools/softap-notify.sh" apply >/dev/null 2>&1 || true; fi
  else
    rm -f "$tmp"
    echo "ERR 写入失败"
    return 1
  fi
  return 0
}

# ---- 设备页：一次输出 客户端 / 端口转发 / 统计 / 备份 ----
do_dev() {
  local ifc aip f
  ifc=$(ap_iface)
  kv ifc "$ifc"
  kv whitelist "${CLIENT_WHITELIST:-0}"
  kv max_clients "${MAX_CLIENTS:-0}"
  kv portal "${CLIENT_PORTAL:-1}"
  kv portal_port "${PORTAL_PORT:-8088}"
  aip=""
  [ -n "$ifc" ] && aip=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
  kv ap_ip "$aip"

  echo "#sta"
  if [ -n "$ifc" ]; then
    iw dev "$ifc" station dump 2>/dev/null | awk '
      /^Station/ { if (m != "") printf "sta=%s|%s|%s\n", m, s, i; m = $2; s = "?"; i = "?"; next }
      /signal:/ { s = $2 }
      /inactive time:/ { i = $3 }
      END { if (m != "") printf "sta=%s|%s|%s\n", m, s, i }'
  fi

  echo "#allow"
  if [ -f "$MOD/clients.allow" ]; then
    awk '{ gsub(/[ \t\r]/, "") }
         $0 != "" && $0 !~ /^#/ { print "allow=" tolower($0) }' "$MOD/clients.allow" 2>/dev/null
  fi

  echo "#block"
  if [ -f "$T/ah_clients.block" ]; then
    awk -v now="$(date +%s)" '$2 + 0 > now { print "block=" tolower($1) "|" $2 }' \
      "$T/ah_clients.block" 2>/dev/null
  fi

  echo "#portfwd"
  if [ -f "$MOD/portfwd.conf" ]; then
    awk -F'[:>]' '/^[ \t]*(#|$)/ { next }
                 NF >= 4 { n++; printf "pf=%d|%s|%s|%s|%s\n", n, $1, $2, $3, $4 }' \
      "$MOD/portfwd.conf" 2>/dev/null
  fi

  echo "#pause"
  if [ -f "$T/ah_clients.pause" ]; then
    awk '!/^[[:space:]]*(#|$)/ { print "pause=" tolower($0) }' "$T/ah_clients.pause" 2>/dev/null
  fi

  echo "#stats"
  for f in $(ls -1 "$T"/ah_stats/*.tsv 2>/dev/null | sort | tail -n 7); do
    set -- $(cat "$f" 2>/dev/null)
    printf 'st=%s|%s|%s|%s|%s|%s\n' "$(basename "$f" .tsv)" \
      "${1:-0}" "${2:-0}" "${3:-0}" "${4:-0}" "${5:-0}"
  done

  echo "#backup"
  for f in $(ls -1t "$T"/ah_backup_*.tar.gz 2>/dev/null | head -n 8); do
    printf 'bk=%s|%s|%s\n' "$(basename "$f")" \
      "$(stat -c %s "$f" 2>/dev/null)" "$(stat -c %Y "$f" 2>/dev/null)"
  done

  echo "#portal"
  if [ -x "$MOD/tools/portal.sh" ]; then
    sh "$MOD/tools/portal.sh" status 2>/dev/null | sed -n '1,2p' | while read -r l; do
      printf 'portal_line=%s\n' "$l"
    done
  fi
  echo "#end"
}

# 设备页的动作：全部转给模块里已有的脚本，不在这里复刻逻辑
do_devact() {
  local a="$1"
  [ $# -gt 0 ] && shift
  case "$a" in
    whitelist) sh "$MOD/tools/clients.sh" mode "$1" ;;
    portal)    sh "$MOD/tools/clients.sh" portal "$1" ;;
    max)       sh "$MOD/tools/clients.sh" max "$1" ;;
    allow)     sh "$MOD/tools/clients.sh" allow "$1" ;;
    deny)      sh "$MOD/tools/clients.sh" deny "$1" ;;
    kick)      sh "$MOD/tools/clients.sh" kick "$1" "${2:-300}" ;;
    unkick)    sh "$MOD/tools/clients.sh" unkick "$1" ;;
    pause)     sh "$MOD/tools/clients.sh" pause "$1" ;;
    unpause)   sh "$MOD/tools/clients.sh" unpause "$1" ;;
    apply)     sh "$MOD/tools/clients.sh" apply ;;
    pfadd)     sh "$MOD/tools/portfwd.sh" add "$1" "$2" "$3" "$4" ;;
    pfdel)     sh "$MOD/tools/portfwd.sh" del "$1" ;;
    backup)    sh "$MOD/tools/backup.sh" backup ;;
    restore)
      case "${1:-}" in
        ah_backup_*.tar.gz) sh "$MOD/tools/backup.sh" restore "$T/$1" ;;
        *) echo "ERR 备份文件名不合法" ; exit 2 ;;
      esac ;;
    statsreset) sh "$MOD/tools/stats.sh" reset ;;
    netmon)
      case "${1:-}" in 0|1) v="$1" ;; *) echo "ERR 参数需为 0 或 1" ; exit 2 ;; esac
      f="$MOD/config.conf"; tmp="$f.new.$$"
      awk -v v="$v" '$0 ~ "^NETMON=" { print "NETMON=" v; d=1; next } { print } END { if (!d) print "NETMON=" v }' "$f" > "$tmp" \
        || { rm -f "$tmp"; echo "ERR 写入失败" ; exit 1; }
      cp -f "$f" "$f.bak.$(date +%m%d%H%M%S)" 2>/dev/null
      cat "$tmp" > "$f"; rm -f "$tmp"
      if [ "$v" = "0" ]; then
        # 只停采集，**不倒掉 DNS 代理**：别名网段客户端（如电脑 192.168.1.2）
        # 的 DNS 只有这个代理能应答，停掉就是「电脑没 DNS」。
        :
      else
        # 守护不再缓存 NETMON，这里立刻跑一轮让采集当场恢复
        sh "$MOD/tools/netmon.sh" tick >/dev/null 2>&1
      fi
      echo "OK NETMON=$v" ;;
    *) echo "ERR 未知动作: $a" ; exit 2 ;;
  esac
}

do_about() {
  # 彩蛋用：装机时间 / 累计开启 / 体量
  local np="$MOD/module.prop" ver inst sec ses sloc kb
  ver=$(sed -n 's/^version=//p' "$np" 2>/dev/null | head -1)
  inst=$(stat -c %Y "$np" 2>/dev/null)
  sec=0; ses=0
  if ls "$T"/ah_stats/*.tsv >/dev/null 2>&1; then
    set -- $(awk '{ s += $1; c += $2 } END { printf "%d %d", s, c }' "$T"/ah_stats/*.tsv 2>/dev/null)
    sec=${1:-0}; ses=${2:-0}
  fi
  sloc=$(cat "$MOD"/*.sh "$MOD"/tools/*.sh 2>/dev/null | wc -l | tr -d ' ')
  kb=$(cat "$MOD"/webroot/assets/*.js 2>/dev/null | wc -c | awk '{printf "%d", $1/1024}')
  kv name "$(sed -n 's/^name=//p' "$np" 2>/dev/null | head -1)"
  kv tagline "An Auto Hotspot Trigger."
  kv author "$(sed -n 's/^author=//p' "$np" 2>/dev/null | head -1)"
  kv repo "$(sed -n 's/^repo=//p' "$np" 2>/dev/null | head -1)"
  kv version "$ver"
  kv installed "$inst"
  kv seconds "$sec"
  kv sessions "$ses"
  kv shell_lines "$sloc"
  kv bundle_kb "$kb"
}

do_wifi() {
  local tmp ssid sec pass
  tmp=$T/ah_wifi_dump.txt
  # dumpsys wifi 的输出有几 MB，塞进变量会撞 "Argument list too long"
  dumpsys wifi > "$tmp" 2>/dev/null
  ssid=$(sed -n 's/.*ssid = "\(.*\)" *$/\1/p' "$tmp" 2>/dev/null | head -1)
  sec=$(sed -n 's/.*SecurityType = \([0-9]*\).*/\1/p' "$tmp" 2>/dev/null | head -1)
  rm -f "$tmp"
  # dumpsys 把密码打码成 <non-empty>，真正的明文在 SoftAp 的配置文件里
  pass=""
  [ -f /data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml ] \
    && pass=$(grep -oE '<string name="Passphrase">[^<]*' /data/misc/apexdata/com.android.wifi/WifiConfigStoreSoftAp.xml 2>/dev/null | sed 's/.*>//' | head -1)
  kv ssid "$ssid"
  kv security "${sec:-0}"
  kv pass "$pass"
}

do_net() {
  sh "$MOD/tools/netmon.sh" report "${1:-1}" 2>/dev/null
}

# 可用性快照：转发规则是否存在、sing-box/VPN 是否健康、直连域名
do_avail() {
  local p alive ifcs relay sb vpn split sc
  p=$(cat "$T/tunshare.pid" 2>/dev/null)
  alive=0
  if [ -n "$p" ] && [ -d "/proc/$p" ] \
     && case "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)" in *"tunshare"*) true;; *) false;; esac; then
    alive=1
  fi
  ifcs=$(/system/bin/ip rule 2>/dev/null \
    | awk '/^20450:/ { for (i = 1; i <= NF; i++) if ($i == "iif") { print $(i+1); break } }' \
    | sort -u | tr '\n' ' ')
  ifcs=$(printf '%s' "$ifcs" | sed 's/ *$//')
  if [ -n "$ifcs" ] && [ "$alive" = "1" ]; then relay=up
  elif [ -n "$ifcs" ]; then relay=stale
  elif [ "$alive" = "1" ]; then relay=idle
  else relay=down
  fi
  sb=$(pidof sing-box 2>/dev/null | tr ' ' ',')
  vif=${VPN_SHARE_IFACE:-}
  [ -n "$vif" ] || vif=$(state_get "$AH_STATE_DIR/vpn.json" tun 2>/dev/null | tr -d ' \r')
  [ -n "$vif" ] || vif=$(/system/bin/ip route show table all 2>/dev/null \
    | awk '$1 == "default" { for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) ~ /^(tun|wg|ppp|tap)[0-9]*$/) { print $(i+1); exit } }')
  # 首选 stabilityd 的结构化决策；迁移期 net.json 还不存在时才看旧 marker
  if [ -f "$AH_STATE_DIR/net.json" ]; then
    case "$(state_get "$AH_STATE_DIR/net.json" fail_open 2>/dev/null)" in
      1) vpn=stale ;;
      *) if [ -n "$vif" ] && /system/bin/ip link show "$vif" >/dev/null 2>&1; then vpn=up; else vpn=down; fi ;;
    esac
  elif [ -f /data/local/tmp/tunshare.failopen ]; then
    vpn=stale
  elif [ -n "$vif" ] && /system/bin/ip link show "$vif" >/dev/null 2>&1; then
    vpn=up
  else
    vpn=down
  fi
  split=$(sed -n 's/^SPLIT_DIRECT=//p' "$CFG" 2>/dev/null | head -1 | tr -d '"' | tr -d "'")
  sc=$(grep -o '"domain_suffix":\[[^]]*\]' "$T/tunshare/singbox.json" 2>/dev/null \
    | sed 's/.*\[//; s/\]$//' | tr ',' '\n' | grep -c .)
  kv relay "$relay"
  kv relay_alive "$alive"
  kv sb "$sb"
  kv vpn "$vpn"
  kv ifaces "$ifcs"
  kv split "$split"
  kv split_count "${sc:-0}"
}

# 1.83 DNS 可观测性：tools/dns-report.sh 是唯一实现。
#   - dnshealth：原样输出全部 KV（CLI/测试）。
#   - do_stability：只追加约定字段（旧键保持不变；dns_probe/dns_failover 已有旧键，
#     不再重复；dns_pid 不进 stability，由 dnshealth/status.sh 提供）。
# 1.94：dns-report 1.92 新增的 8 个 dns_cache_* 键（queries/queries_a/cached/forwarded/
#   hit_pct/size/ttl/min_ttl）加入白名单 → stability 透传给 WebUI；旧 17 键与顺序不变。
#   旧 dns-report 没有这些键时 grep 不命中，stability 输出与新增前完全一致（向后兼容）。
DNS_REPORT_KEYS='dns_engine|dns_engine_path|dns_upstream|dns_fallback|dns_uptime|dns_restarts_today|dns_restarts_1h|dns_restarts_unexpected_1h|dns_restarts_switch_1h|dns_last_restart_ts|dns_last_restart_reason|dns_force_fb_left|dns_tether|dns_log_bytes|dns_alert|dns_alert_reason|dns_strict_order|dns_user_mode|dns_watchdog_last|dns_cache_queries|dns_cache_queries_a|dns_cache_cached|dns_cache_forwarded|dns_cache_hit_pct|dns_cache_size|dns_cache_ttl|dns_cache_min_ttl'
do_dns_report() { sh "$MOD/tools/dns-report.sh" 2>/dev/null; }
do_dnshealth() { do_dns_report; }

# 稳定性状态/事件：供 WebUI 告警卡使用（结构化 net.json 为准，旧文件仅 fallback）
do_stability() {
  local h ts fo last dp df cp po
  if [ -f "$AH_STATE_DIR/net.json" ]; then
    h=$(state_get "$AH_STATE_DIR/net.json" vpn 2>/dev/null)
    ts=$(state_get "$AH_STATE_DIR/net.json" health_ts 2>/dev/null)
    fo=$(state_get "$AH_STATE_DIR/net.json" fail_open 2>/dev/null)
    dp=$(state_get "$AH_STATE_DIR/net.json" dns_probe 2>/dev/null)
    df=$(state_get "$AH_STATE_DIR/net.json" dns_failover 2>/dev/null)
    cp=$(state_get "$AH_STATE_DIR/net.json" client_path 2>/dev/null)
    po=$(state_get "$AH_STATE_DIR/net.json" path_ok 2>/dev/null)
  else
    h=$(sed -n 's/^state=//p' /data/local/tmp/vpn.health 2>/dev/null | tail -1)
    ts=$(sed -n 's/^ts=//p' /data/local/tmp/vpn.health 2>/dev/null | tail -1)
    [ -f /data/local/tmp/tunshare.failopen ] && fo=1 || fo=0
  fi
  last=$(state_events_legacy 1 2>/dev/null | tail -1 | cut -d'|' -f2)
  [ -n "$last" ] || last=$(tail -n 1 /data/local/tmp/stability.events 2>/dev/null | cut -d'|' -f2)
  kv health "${h:-unknown}"
  kv health_ts "${ts:-0}"
  kv failopen "${fo:-0}"
  kv last_event "${last:-}"
  kv dns_probe "${dp:-}"
  kv dns_failover "${df:-0}"
  kv client_path "${cp:-}"
  kv path_ok "${po:-}"
  do_dns_report | grep -E "^(${DNS_REPORT_KEYS})=" || true
}

case "$1" in
  status)   do_status ;;
  avail)    do_avail ;;
  stability) do_stability ;;
  events)
    if ls "$AH_STATE_DIR"/events-*.jsonl >/dev/null 2>&1; then
      state_events_legacy "${2:-200}"
    else
      cat /data/local/tmp/stability.events 2>/dev/null
    fi ;;
  statejson) state_snapshot ;;
  integrity)
    if [ -f "$AH_STATE_DIR/integrity.json" ]; then
      state_get "$AH_STATE_DIR/integrity.json" ok 2>/dev/null | sed 's/^/ok=/'
      state_get "$AH_STATE_DIR/integrity.json" checked_ts 2>/dev/null | sed 's/^/checked_ts=/'
      state_get "$AH_STATE_DIR/integrity.json" changed 2>/dev/null | sed 's/^/changed=/'
      state_get "$AH_STATE_DIR/integrity.json" missing 2>/dev/null | sed 's/^/missing=/'
      state_get "$AH_STATE_DIR/integrity.json" expected 2>/dev/null | sed 's/^/expected=/'
      state_get "$AH_STATE_DIR/integrity.json" actual 2>/dev/null | sed 's/^/actual=/'
    else
      echo "ok="; echo "checked_ts=0"
    fi ;;
  config)   cat "$CFG" 2>/dev/null ;;
  save)     do_save ;;
  clients)  do_clients ;;
  dev)      do_dev ;;
  devact)   shift; do_devact "$@" ;;
  ap)       dumpsys wifi 2>/dev/null | awk '/mCurrentSoftApConfiguration/{f=1} f{print; n++} n>12{exit}' ;;
  loc)      do_loc ;;
  log)      shift; do_log "$@" ;;
  logarchives) do_logarchives ;;
  logarchive)  shift; do_logarchive "$@" ;;
  forceap)  shift; sh "$MOD/tools/forceap.sh" "$@" ;;
  restart)  sh "$MOD/tools/restart.sh" ;;
  vpn)      shift; sh "$MOD/tools/vpn.sh" "$@" ;;
  vipmap)   shift; sh "$MOD/tools/vipmap.sh" "$@" ;;
  pcip)     shift; sh "$MOD/tools/pcip.sh" "$@" ;;
  net)      shift; do_net "${1:-1}" ;;
  netdet)   shift; sh "$MOD/tools/netmon.sh" detail "$@" ;;
demo)      shift; sh "$MOD/tools/demo.sh" "$@" ;;
conn)      shift; sh "$MOD/tools/connlog.sh" list "${1:-200}" ;;
connclear) sh "$MOD/tools/connlog.sh" clear ;;
rules)     sh "$MOD/tools/rules.sh" list ;;
ruleadd)   shift; sh "$MOD/tools/rules.sh" add "$@" ;;
ruledel)   shift; sh "$MOD/tools/rules.sh" del "$@" ;;
ruletoggle) shift; sh "$MOD/tools/rules.sh" toggle "$@" ;;
  wifi)     do_wifi ;;
  about)    do_about ;;
  netreset) sh "$MOD/tools/netmon.sh" reset ;;
  netdns)   shift; sh "$MOD/tools/netmon.sh" dns "${1:-status}" ;;
  dnshealth) do_dnshealth ;;
  open)
    shift; _u="$1"
    case "$_u" in
      https://*|http://*) ;;
      *) echo "ERR 只接受 http(s) 链接"; exit 2 ;;
    esac
    # KSU WebUI 的 WebView 直接点外链会被拦（ERR_CONNECTION_REFUSED），改用系统 Intent
    if am start -a android.intent.action.VIEW -d "$_u" >/dev/null 2>&1; then echo OK
    else echo "ERR 打不开浏览器"; fi ;;
  *) echo "ERR 未知命令: $1"; exit 2 ;;
esac
