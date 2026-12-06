#!/data/data/com.termux/files/usr/bin/bash
# ah —— Auto Hotspot 统一入口
MOD=/data/adb/modules/auto_hotspot
T=/data/local/tmp
# 注意：helper 不能叫 r —— AOSP 的 /system/etc/mkshrc 里有
#   alias r='\builtin fc -e -'
# 而 mksh 的别名是在**解析期**展开的，所以原来的 `r "cmd"` 会被改写成
# `fc -e - "cmd"`（fc 需要 history，脚本里没有 → 报
# "fc: history functions not available" 并返回空）。bash 无此问题，
# 所以这个坑只在 `sh tools/ah.sh` 时出现。
root_run() { su -c "$1" 2>/dev/null; }

AP_IF() {
  root_run 'ip link | grep -E "^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):" | grep "state UP" | head -1 | cut -d: -f2 | tr -d " "'
}

usage() {
cat <<'HELP'
用法: ah <命令>

  总览 / 控制
    status            模式、守护、电池、热点、地址、客户端、定位
    on                强制开热点（忽略充电/温度/位置条件）
    off               退出强制模式并关闭热点
    restart           重启守护（改 config.conf 后执行）
    ui                打开模块 WebUI（和桌面图标同一个入口）

  日志
    log [N]           最近 N 行（默认 20）
    log -f            实时跟随
    log err           只看失败/错误行

  网络
    clients           已连客户端：MAC / IP / 信号
    ap                热点 AP 配置（安全类型 / 最大客户端 / 信道）
    pcip [MAC]        查热点内某设备的当前 IP

  客户端管控
    clients allow <MAC>        加入白名单
    clients deny <MAC>         移出白名单
    clients mode on|off        白名单模式开关（仅放行 clients.allow 里的 MAC）
    clients max <N>            客户端上限（0=不限，超出后新设备被拒）
    clients kick <MAC> [秒]    临时封禁（默认 300 秒）
    clients unkick <MAC>       解除封禁
    clients status             策略状态 + 每台设备是否放行

  端口转发
    portfwd list               查看规则与当前生效状态
    portfwd add tcp:8080>192.168.1.2:80
    portfwd del <序号>
    portfwd clear

  统计 / 备份
    stats [天数]               开启时长 / 会话数 / 客户端峰值 / 耗电 mAh / 最高温
    backup [路径]              备份配置（含坐标与密码，注意保管）
    restore <文件>             恢复配置（之后需 ah restart）

  定位
    loc               当前定位（简）
    loc raw           原始：lat,lon,acc,provider,age
    loc map           地图链接

  热点 / VPN
    vpn status        热点流量是否走 VPN（状态 / 路由表 / DNS）
    vpn detect        环境探测：AP 接口、子网、VPN 接口与路由表、DNS 来源
    vpn on            立即把热点流量切到 VPN（并解除临时禁用）
    vpn off           立即撤销共享，并临时禁用自动模式（重启失效）
    vpn usb on|off    切换「USB 网络共享也走 VPN」(VPN_SHARE_USB)，写回 config.conf 并立即应用
    vpn log [N]       只看 [vpn] 日志（默认 20 行）

  兜底（没有 system_server 时）
    diy status        手工软 AP 栈状态（不需要 system_server）
    diy on            启用手工软 AP（框架热点在跑时会拒绝，--force 为测试模式）
    diy off           关闭手工软 AP（幂等清理，跑两次也安全）

  ah help             本帮助
HELP
}

cmd_status() {
  local force pid alive batt lvl temp hs
  force=$(root_run "test -f $T/auto_hotspot.force && echo 开启 || echo 关闭")
  pid=$(root_run "cat $T/auto_hotspot.pid 2>/dev/null")
  [ -n "$pid" ] && [ "$(root_run "[ -d /proc/$pid ] && echo 1")" = "1" ] && alive="运行中 (PID $pid)" || alive="未运行"
  batt=$(root_run "cat /sys/class/power_supply/battery/status 2>/dev/null")
  lvl=$(root_run "cat /sys/class/power_supply/battery/capacity 2>/dev/null")
  local skin
  skin=$(root_run "grep -aoE 'skin[^0-9]{1,6}[0-9.]+' $T/auto_hotspot.log 2>/dev/null | grep -oE '[0-9.]+$' | tail -1")
  local ifc ips
  ifc=$(AP_IF)
  if [ -n "$ifc" ]; then
    hs="开启 ($ifc)"
    ips=$(root_run "ip -4 addr show dev $ifc 2>/dev/null | awk '/inet /{print \"  \" \$2}'")
  else
    hs="关闭"
    ips=""
  fi
  local ncli=0
  [ -n "$ifc" ] && ncli=$(root_run "iw dev $ifc station dump 2>/dev/null | grep -c '^Station'")

  local owned
  [ "$(root_run "test -f $T/auto_hotspot.owned && echo 1")" = "1" ] && owned="有（脚本开启）" || owned="无"

  local apm apg
  apm=$(root_run "settings get global airplane_mode_on")
  [ "$apm" = "1" ] && apm="开启" || apm="关闭"
  apg=$(root_run "grep -q '^AIRPLANE_GUARD=0' $MOD/config.conf 2>/dev/null && echo 关闭 || echo 开启")
  echo "模式    强制: $force    所有权标记: $owned"
  echo "飞行模式  $apm    守护: $apg"
  if [ "$(root_run "test -f $T/auto_hotspot.airplane && echo 1")" = "1" ]; then
    echo "快照      $(root_run "tr '\n' ' ' < $T/auto_hotspot.airplane")"
  fi
  echo "守护    $alive"
  echo "电池    ${batt:-?} ${lvl:-?}%    机身 ${skin:-?}℃"
  echo "热点    $hs    客户端: ${ncli} 台"
  [ -n "$ips" ] && echo "$ips"
  local vpng
  vpng=$(root_run "sh $MOD/tools/vpn.sh status 2>/dev/null | sed -n '1s/^状态 *//p'")
  echo "VPN     ${vpng:-?}   （ah vpn detect 看详情）"
  echo "定位    $(cmd_loc_short)"
  echo "──────── 最近日志 ────────"
  root_run "tail -n 5 $T/auto_hotspot.log"
}

cmd_loc_short() {
  local raw
  raw=$(root_run "su 1000 -c /data/local/tmp/getloc.sh")
  case "$raw" in
    NONE|ERR:*|"") echo "不可用" ; return ;;
  esac
  local lat lon acc prov age
  lat=$(echo "$raw" | cut -d, -f1); lon=$(echo "$raw" | cut -d, -f2)
  acc=$(echo "$raw" | cut -d, -f3); prov=$(echo "$raw" | cut -d, -f4); age=$(echo "$raw" | cut -d, -f5)
  printf '%s, %s  (±%sm, %s, %ss前)\n' "$lat" "$lon" "$acc" "$prov" "$age"
}

cmd_loc() {
  local raw
  raw=$(root_run "su 1000 -c /data/local/tmp/getloc.sh")
  case "$raw" in
    NONE|ERR:*|"")
      echo "定位不可用: ${raw:-空}" >&2
      echo "提示：室内 GPS 常无信号，可到窗边/室外再试" >&2
      exit 1 ;;
  esac
  case "$1" in
    raw) echo "$raw"; return ;;
  esac
  local lat lon acc prov age
  lat=$(echo "$raw" | cut -d, -f1); lon=$(echo "$raw" | cut -d, -f2)
  acc=$(echo "$raw" | cut -d, -f3); prov=$(echo "$raw" | cut -d, -f4); age=$(echo "$raw" | cut -d, -f5)
  if [ "$1" = "map" ]; then
    echo "https://www.google.com/maps?q=${lat},${lon}"
    return
  fi
  printf '坐标   %s, %s\n' "$lat" "$lon"
  printf '精度   %s 米\n' "$acc"
  printf '来源   %s，%s 秒前\n' "$prov" "$age"
  printf '地图   https://www.google.com/maps?q=%s,%s\n' "$lat" "$lon"
  case "$age" in
    ''|*[!0-9]*) ;;
    *) [ "$age" -gt 600 ] && printf '提示   这条定位已 %s 秒未更新\n' "$age" ;;
  esac
}

cmd_clients() {
  local ifc
  ifc=$(AP_IF)
  if [ -z "$ifc" ]; then echo "热点未开启"; return 1; fi
  echo "接口: $ifc"
  root_run "iw dev $ifc station dump 2>/dev/null" | awk '
    /^Station/ { if (mac != "") printf "  %-18s 信号 %s dBm\n", mac, sig; mac=$2; sig="?"; next }
    /signal:/  { sig=$2 }
    END { if (mac != "") printf "  %-18s 信号 %s dBm\n", mac, sig }'
  echo
  echo "邻居（IP ↔ MAC）:"
  root_run "ip neigh show dev $ifc 2>/dev/null" | awk '$1 !~ /:/ {printf "  %-16s %s\n", $1, $3}'
}

cmd_ap() {
  root_run 'dumpsys wifi 2>/dev/null | awk "/mCurrentSoftApConfiguration/{f=1} f{print; n++} n>10{exit}"'
}

cmd_log() {
  case "$1" in
    -f|follow) su -c "tail -f $T/auto_hotspot.log" ;;
    err) root_run "grep -E '✗|ERROR|FAIL' $T/auto_hotspot.log | tail -n 30" ;;
    ""|*[!0-9]*) root_run "tail -n 20 $T/auto_hotspot.log" ;;
    *) root_run "tail -n $1 $T/auto_hotspot.log" ;;
  esac
}

case "$1" in
  status)   cmd_status ;;
  on)       su -c "sh $MOD/tools/forceap.sh on" ;;
  off)      su -c "sh $MOD/tools/forceap.sh off" ;;
  restart)  su -c "sh $MOD/tools/restart.sh" ;;
  ui)       su -c "sh $MOD/tools/ui.sh" ;;
  log)      shift; cmd_log "$@" ;;
  loc)      shift; cmd_loc "$@" ;;
  pcip)     shift; su -c "sh $MOD/tools/pcip.sh $*" ;;
  vpn)      shift; [ -z "$1" ] && set -- status; su -c "sh $MOD/tools/vpn.sh $*" ;;
  clients)
    shift
    if [ -z "$1" ]; then cmd_clients; else su -c "sh $MOD/tools/clients.sh $*"; fi ;;
  portfwd)  shift; su -c "sh $MOD/tools/portfwd.sh $*" ;;
  stats)    shift; su -c "sh $MOD/tools/stats.sh report ${1:-7}" ;;
  backup)
    shift
    if [ "$1" = "list" ]; then
      su -c "sh $MOD/tools/backup.sh list"
    else
      su -c "sh $MOD/tools/backup.sh backup $*"
    fi ;;
  restore)  shift; su -c "sh $MOD/tools/backup.sh restore $*" ;;
  ap)       cmd_ap ;;
  coffee)
    # 彩蛋：不做任何事，只负责续命
    _l=$(getprop persist.sys.locale 2>/dev/null | cut -d- -f1)
    case "$_l" in
      zh) _m="热点靠咖啡续命。" ;;
      ja) _m="ホットスポットはコーヒーで動いています。" ;;
      *)  _m="The hotspot runs on coffee." ;;
    esac
    cat <<'EOF'
       ( (
        ) )
     ........
     |      |]
     \      /
      `----'
EOF
    echo
    echo "  $_m"
    ;;
  diy)      shift; su -c "sh $MOD/tools/diy.sh $*" ;;
  help|-h|--help|"") usage ;;
  *) echo "未知命令: $1" >&2; echo; usage; exit 2 ;;
esac
