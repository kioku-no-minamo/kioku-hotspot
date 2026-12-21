#!/system/bin/sh
# vpnshare.sh —— VPN 共享的「意图 writer」（docs/27 §P0-1/P0-2/P0-3）
#
# 用法：
#   sh vpnshare.sh on        启用共享（解除临时关闭）
#   sh vpnshare.sh off       临时关闭（写 auto_hotspot.vpn.off；重启前有效）
#   sh vpnshare.sh toggle    切换
#   sh vpnshare.sh status    状态摘要（live + ah_state）
#   sh vpnshare.sh detect    环境探测（接口 / 路由表 / DNS / 网段）
#   sh vpnshare.sh ensure    守护调用：探测事实 → 写 vpn.json → netctl reconcile
#   sh vpnshare.sh teardown  写 want=0 并 reconcile --force（不设临时关闭标记）
#   sh vpnshare.sh usb on|off 改 config.conf 的 VPN_SHARE_USB
#   sh vpnshare.sh log [N]   看 [vpn] 日志
#
# 本脚本不再直接写任何内核策略（ip rule / 路由表 / 防火墙链全部归 tools/netctl.sh）。
# 只做三件事：
#   1. 用 tools/netlib.sh 探测共享接口 / VPN 接口 / 路由表 / LAN / VPN DNS；
#   2. 把意图写到 $AH_STATE_DIR/vpn.json（state_write，schema 校验，原子写）；
#   3. 调 tools/netctl.sh reconcile（意图变化或无旧状态时 --force）。
# 状态文件：自动字段 ts 由 state_write 写入；state 在 reconcile 后按 netctl.json 的 mode 回填：
#   tun → on，direct → partial，none → absent，off → 关闭时 off（OFF_FLAG 则 disabled）。

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH

case "$0" in */*) MODDIR=$(cd "${0%/*}" && pwd) ;; *) MODDIR=$(pwd) ;; esac
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null

. "$MODDIR/tools/state.sh"
. "$MODDIR/tools/netlib.sh"
nl_defaults
nl_refresh

: "${VPN_SHARE:=auto}"              # auto = 有 VPN 就跟随；off = 完全不共享
: "${VPN_SHARE_IFACE:=}"            # 手动指定 VPN 接口，空 = 自动

LOG=${LOG:-${AH_LOG:-/data/local/tmp/auto_hotspot.log}}
OFF_FLAG=${VPN_OFF_FLAG:-/data/local/tmp/auto_hotspot.vpn.off}
: "${NETMON_DIR:=/data/local/tmp/ah_net}"
DNS_PID="$NETMON_DIR/dns.pid"
NETCTL="$MODDIR/tools/netctl.sh"
LOCKDIR="$AH_STATE_DIR/.vpnshare.lock"

vs_log() { echo "[$(date '+%m-%d %H:%M:%S')] [vpn] $*" >> "$LOG" 2>/dev/null; }

# 简单互斥：daemon 的 ensure 与 CLI（vpn on/off）可能并发，串行化 vpn.json 的读改写。
# 锁目录放在 AH_STATE_DIR 下（离线测试可直接换目录）。
vs_lock() {
  local i=0
  mkdir -p "$AH_STATE_DIR" 2>/dev/null
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 75 ]; then          # 15s 还没拿到：才可能是上次异常退出留下的锁
      rmdir "$LOCKDIR" 2>/dev/null
      mkdir "$LOCKDIR" 2>/dev/null || return 1
      break
    fi
    sleep 0.2 2>/dev/null || sleep 1
  done
  trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT
  return 0
}

# ---------------- 环境探测（只读；来自 netlib 的缓存快照） ----------------

# /30 对端地址（sing-box / NekoBox 这类 172.19.0.1/30 的写法）
vs_dns_30() {
  ip -4 addr show dev "$1" 2>/dev/null | awk '/inet / {
      split($2, a, "/"); split(a[1], o, ".")
      if (a[2] == 30) {
        m = o[4] % 4
        if (m == 1) print o[1]"."o[2]"."o[3]"."(o[4]+1)
        else if (m == 2) print o[1]"."o[2]"."o[3]"."(o[4]-1)
      }
      exit }'
}

# 从 dumpsys 读该接口所属网络下发的 DNS（最可靠：Astrill 这类 /32 隧道也能拿到）
vs_dns_sysdns() {
  dumpsys connectivity 2>/dev/null \
    | grep -o "InterfaceName: $1[^}]*DnsAddresses: \[[^]]*\]" \
    | head -1 | sed 's/.*DnsAddresses: \[//' \
    | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1
}

# VPN DNS：VPN_SHARE_DNS=off 不劫持；auto 优先系统给的 DNS，其次 /30 对端；否则用固定 IPv4
vs_dns() {
  case "$VPN_SHARE_DNS" in
    off) return 0 ;;
    auto)
      local d
      d=$(vs_dns_sysdns "$1")
      [ -z "$d" ] && d=$(vs_dns_30 "$1")
      [ -n "$d" ] && echo "$d"
      ;;
    *)
      echo "$VPN_SHARE_DNS" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && echo "$VPN_SHARE_DNS"
      ;;
  esac
}

# 本机 5353 DNS 代理是否看起来存活（netmon 写 dns.json + ah_net/dns.pid）。
# 事件驱动的新 netmon 继续保持 dns.pid；这里同时核对 pid 与 cmdline，防 pid 复用。
vs_dns_proxy() {
  local p addr ifc
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || return 1
  [ "$(state_get "$AH_STATE_DIR/dns.json" proxy_alive 2>/dev/null)" = "1" ] || return 1
  [ -f "$DNS_PID" ] || return 1
  p=$(cat "$DNS_PID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  nl_pid_alive "$p" "dnsmasq" || return 1
  nl_pid_alive "$p" "--port=$NETMON_DNS_PORT" || return 1
  addr=$(state_get "$AH_STATE_DIR/dns.json" addr 2>/dev/null)
  [ -n "$addr" ] && { echo "$addr"; return 0; }
  for ifc in $(nl_share_ifaces); do
    addr=$(nl_proxy_addr "$ifc")
    [ -n "$addr" ] && { echo "$addr"; return 0; }
  done
  return 1
}

# vpn.json.mode 记录 DNS 交付方式（proxy:<addr>:5353 / direct / off）
vs_dns_mode() {
  local p
  if p=$(vs_dns_proxy); then echo "proxy:$p:$NETMON_DNS_PORT"; else echo "direct"; fi
}

# netctl.json mode → vpn.json state
vs_state_from_mode() { # want mode
  case "$2" in
    tun)    [ "$1" = "1" ] && echo on || echo off ;;
    direct) [ "$1" = "1" ] && echo partial || echo off ;;
    none)   echo absent ;;
    off|disabled|'')
      if [ "$1" = "0" ]; then
        if [ -f "$OFF_FLAG" ] && [ "$VPN_SHARE" != "off" ]; then echo disabled; else echo off; fi
      else
        echo absent
      fi ;;
    *) echo absent ;;
  esac
}

# 结构化状态（schema: conf/schema/vpn.schema，全部字段必填，空字符串合法）
vs_write_vpn() { # want state mode reason
  state_write vpn "want=$1" "state=$2" "tun=$VS_TUN" "table=$VS_TBL" "tblid=$VS_TBLID" \
    "dns=$VS_DNS" "ifaces=$VS_IFACES" "lans=$VS_LANS" "cfgfp=$VS_CFG" \
    "mode=$3" "reason=$4" 2>/dev/null
}

vs_state_word() {
  local s
  s=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)
  case "$s" in
    on) echo ON ;;
    partial) echo PARTIAL ;;
    *) echo OFF ;;
  esac
}

# ---------------- 守护入口：探测事实 → 写意图 → reconcile ----------------
vs_ensure() {
  local want=1 why="" force=0 fresh=0 rc st0 nmode newstate final_reason dm
  local prev_want prev_tun prev_tbl prev_tblid prev_dns prev_cfg prev_state

  if [ "$VPN_SHARE" = "off" ]; then
    want=0; why="VPN_SHARE=off"
  elif [ -f "$OFF_FLAG" ]; then
    want=0; why="OFF_FLAG: temporary off"
  elif [ "${VS_TEARDOWN:-0}" = "1" ]; then
    want=0; why="teardown"
  fi

  vs_lock || { vs_log "· lock busy, skipping this ensure"; return 0; }

  # ---- 事实（只读；nl_refresh 的快照在进程入口已经取过一次）----
  VS_TUN=$(nl_tun_iface 2>/dev/null)
  VS_TBL=""; VS_TBLID=""
  if [ -n "$VS_TUN" ]; then
    VS_TBL=$(nl_tun_table "$VS_TUN" 2>/dev/null)
    if [ -n "$VS_TBL" ]; then
      VS_TBLID=$(nl_tblid "$VS_TBL" 2>/dev/null) || VS_TBLID="$VS_TBL"
    fi
  fi
  VS_DNS=""
  [ -n "$VS_TUN" ] && VS_DNS=$(vs_dns "$VS_TUN" 2>/dev/null)
  VS_IFACES=$(nl_share_ifaces 2>/dev/null)
  VS_LANS=$(nl_all_lans 2>/dev/null)
  VS_CFG=$(nl_cfgfp 2>/dev/null)
  if [ "$want" = "1" ]; then dm=$(vs_dns_mode 2>/dev/null); else dm="off"; fi

  if [ "$want" = "1" ]; then
    if [ -z "$VS_TUN" ]; then why="no tun"
    elif [ -z "$VS_TBL" ]; then why="no route table for $VS_TUN"
    elif [ -z "$VS_IFACES" ]; then why="no share iface"
    else why="ok"
    fi
  fi

  # ---- 与上次写入的意图比较（决定是否 --force；state 不参与，避免 reconcile 后自激）----
  prev_state=""
  if [ -f "$AH_STATE_DIR/vpn.json" ]; then
    prev_want=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null)
    prev_tun=$(state_get "$AH_STATE_DIR/vpn.json" tun 2>/dev/null)
    prev_tbl=$(state_get "$AH_STATE_DIR/vpn.json" table 2>/dev/null)
    prev_tblid=$(state_get "$AH_STATE_DIR/vpn.json" tblid 2>/dev/null)
    prev_dns=$(state_get "$AH_STATE_DIR/vpn.json" dns 2>/dev/null)
    prev_cfg=$(state_get "$AH_STATE_DIR/vpn.json" cfgfp 2>/dev/null)
    prev_state=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)
    if [ "$prev_want" != "$want" ] || [ "$prev_tun" != "$VS_TUN" ] || [ "$prev_tbl" != "$VS_TBL" ] \
       || [ "$prev_tblid" != "$VS_TBLID" ] || [ "$prev_dns" != "$VS_DNS" ] \
       || [ "$prev_cfg" != "$VS_CFG" ]; then
      force=1
    fi
  else
    fresh=1
    force=1
  fi
  [ "${VS_FORCE:-0}" = "1" ] && force=1

  # ---- 先写一版（schema 要求 state 必填）；reconcile 后按 netctl.json 回填 ----
  # 2.02：只有 force=1（要 reconcile）才需要预写；force=0 时意图未变且不 reconcile，
  # 直接等下面回填后写一次即可（旧版每轮写两次 vpn.json ≈ 0.13s；稳定态省一半）。
  case "$prev_state" in on|off|partial|absent|disabled) ;; *) prev_state="" ;; esac
  if [ "$want" = "0" ]; then
    if [ -f "$OFF_FLAG" ] && [ "$VPN_SHARE" != "off" ]; then st0=disabled; else st0=off; fi
  else
    case "$prev_state" in on|partial) st0=$prev_state ;; *) st0=absent ;; esac
  fi
  if [ "$force" = "1" ]; then
    vs_write_vpn "$want" "$st0" "$dm" "$why" || vs_log "! state_write vpn.json failed"
    sh "$NETCTL" reconcile --force >/dev/null 2>&1; rc=$?
  else
    # 2.00：意图未变（force=0）且上次已成功回填 → 跳过每轮无谓 reconcile（旧版每次 ~0.6s CPU）。
    # 防漂移仍由 stabilityd 周期 reconcile / netwatch 事件 / daemon ensure_firewall 兜底。
    rc=0
  fi
  [ "$rc" = "0" ] || vs_log "! netctl reconcile failed (rc=$rc)"

  nmode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)
  newstate=$(vs_state_from_mode "$want" "$nmode")
  if [ "$want" = "1" ]; then
    case "$nmode" in
      tun)    final_reason="ok" ;;
      direct) final_reason="netctl mode=direct (relay not ready / fail-open -> direct fallback)" ;;
      none)   final_reason="${why:-no tun}" ;;
      *)      final_reason="netctl mode=${nmode:-unknown}" ;;
    esac
  else
    final_reason="$why"
  fi
  vs_write_vpn "$want" "$newstate" "$dm" "$final_reason" || vs_log "! state_write vpn.json failed"

  if [ "$fresh" = "1" ] || [ "$force" = "1" ]; then
    if [ "$want" = "1" ]; then
      vs_log "✓ sharing intent: ${VS_IFACES:-none} → ${VS_TUN:-?} (table ${VS_TBL:-?} #${VS_TBLID:-?}), DNS ${dm}, netctl mode=${nmode:-?}, state=${newstate} (rules by netctl)"
    else
      vs_log "· sharing off (${why}); netctl mode=${nmode:-?}"
    fi
  elif [ "$newstate" != "$prev_state" ]; then
    vs_log "· vpn state ${prev_state:-?} → $newstate (netctl mode=${nmode:-?})"
  fi
  return 0
}

# ---------------- CLI ----------------

vs_status() {
  local vstate want nmode nstatus st dm rules ifcs ifc tun tbl dns nself ts reason
  vstate=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)
  want=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null)
  nmode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)
  nstatus=$(state_get "$AH_STATE_DIR/netctl.json" status 2>/dev/null)
  reason=$(state_get "$AH_STATE_DIR/vpn.json" reason 2>/dev/null)
  case "$vstate" in on) st=ON ;; partial) st=PARTIAL ;; *) st=OFF ;; esac

  echo "状态        $st"
  echo "netctl      mode=${nmode:-?} status=${nstatus:-?}（vpn.json: want=${want:-?} state=${vstate:-?} reason=${reason:-?}）"
  echo "配置        VPN_SHARE=$VPN_SHARE  DNS=$VPN_SHARE_DNS  BLOCK_V6=$VPN_SHARE_BLOCK_V6  USB=$VPN_SHARE_USB"
  dm=$(state_get "$AH_STATE_DIR/vpn.json" mode 2>/dev/null)
  case "$dm" in
    proxy:*) echo "DNS 下发    本机缓存代理 ${dm#proxy:}" ;;
    direct)  echo "DNS 下发    直连隧道 DNS（无缓存）" ;;
    off)     echo "DNS 下发    未下发（共享关闭）" ;;
    *)       echo "DNS 下发    ${dm:-未知}" ;;
  esac
  [ -f "$OFF_FLAG" ] && echo "临时关闭    是（vpn on 或重启解除）" || echo "临时关闭    否"
  ifcs=$(nl_share_ifaces)
  echo "共享接口    ${ifcs:-未开启}"
  for ifc in $ifcs; do
    for n in $(nl_lans "$ifc"); do echo "  $ifc 网段   $n"; done
  done
  tun=$(nl_tun_iface)
  tbl=""
  [ -n "$tun" ] && tbl=$(nl_tun_table "$tun" 2>/dev/null)
  echo "VPN 接口    ${tun:-未发现}"
  echo "VPN 路由表  ${tbl:-—}"
  dns=$(state_get "$AH_STATE_DIR/vpn.json" dns 2>/dev/null)
  echo "VPN DNS     ${dns:-未获取}"
  rules=$(ip -4 rule show 2>/dev/null)
  echo "规则统计    20400=$(printf '%s\n' "$rules" | grep -c '^20400:') 12500=$(printf '%s\n' "$rules" | grep -c '^12500:') 12550=$(printf '%s\n' "$rules" | grep -c '^12550:') 20450=$(printf '%s\n' "$rules" | grep -c '^20450:') 20500=$(printf '%s\n' "$rules" | grep -c '^20500:')（netctl 管理）"
  if [ -n "$ifcs" ] && [ -n "$tun" ]; then
    if nl_path_ok_all "$ifcs" "$tun"; then echo "路径自检    通过（共享接口流量确实进 $tun / sb0）"
    else echo "路径自检    ✗ 异常：有共享接口的流量没进 $tun（跑一次 vpn on 或看 netctl status）"; fi
  fi
  if [ "$VPN_SHARE_LAN_SELF" = "1" ]; then
    nself=$(printf '%s\n' "$rules" | grep -c '^12500:')
    echo "手机→客户端 $nself 条例外（pref 12500，ping/ssh/pcip 可用）"
  fi
  if [ -f "$AH_STATE_DIR/vpn.json" ]; then
    ts=$(state_get "$AH_STATE_DIR/vpn.json" ts 2>/dev/null)
    echo "上次写入    $(date -r "$AH_STATE_DIR/vpn.json" '+%m-%d %H:%M:%S' 2>/dev/null || echo "${ts:-?}")"
  fi
  [ "$st" = OFF ] && return 0
  echo "规则明细"
  printf '%s\n' "$rules" | grep -E '^(12500|12550|20400|20450|20500):' | sed 's/^/  /'
  return 0
}

vs_detect() {
  local ifc ifcs tun tbl tblid dns src
  ifc=$(nl_ap_iface)
  ifcs=$(nl_share_ifaces)
  tun=$(nl_tun_iface)
  echo "AP 接口      : ${ifc:-<无>}"
  echo "USB 接口     : $(nl_usb_ifaces | tr '\n' ' ' | sed 's/ $//')"
  echo "共享接口     : ${ifcs:-<无>}（VPN_SHARE_USB=$VPN_SHARE_USB）"
  for ifc in $ifcs; do
    for n in $(nl_lans "$ifc"); do echo "  $ifc 网段 : $n"; done
  done
  echo "VPN 接口     : ${tun:-<未发现>}"
  if [ -n "$tun" ]; then
    tbl=$(nl_tun_table "$tun" 2>/dev/null)
    tblid=""
    [ -n "$tbl" ] && tblid=$(nl_tblid "$tbl" 2>/dev/null)
    echo "VPN 路由表   : ${tbl:-<无>}${tblid:+ (#$tblid)}"
    dns=$(vs_dns_sysdns "$tun"); src="dumpsys"
    if [ -z "$dns" ]; then dns=$(vs_dns_30 "$tun"); src="/30 推导"; fi
    echo "VPN DNS      : ${dns:-<无>}（${src}）"
    [ -z "$dns" ] && echo "               → 建议在 config.conf 里手动指定 VPN_SHARE_DNS"
    ip route show table all 2>/dev/null | grep "dev $tun " | head -5 | sed 's/^/  /'
  fi
  echo "当前状态     : $(vs_state_word)（vpn.json state=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)，netctl mode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)）"
  echo "DNS 下发模式 : $(state_get "$AH_STATE_DIR/vpn.json" mode 2>/dev/null)"
  echo "netctl       : status=$(state_get "$AH_STATE_DIR/netctl.json" status 2>/dev/null) digest=$(state_get "$AH_STATE_DIR/netctl.json" digest 2>/dev/null)"
  [ -f "$OFF_FLAG" ] && echo "临时关闭     : 是" || echo "临时关闭     : 否"
  echo "ip rules     : $(ip -4 rule show 2>/dev/null | grep -cE '^(12500|12550|20400|20450|20500):') 条（netctl 管理）"
  echo "tunshare     : $(state_get "$AH_STATE_DIR/tun.json" phase 2>/dev/null) ready=$(state_get "$AH_STATE_DIR/tun.json" ready 2>/dev/null)"
}

# 改 config.conf 里的单个键（保注释/顺序；存在则替换，不存在则追加）。
# 用临时文件 + cat 覆盖，保住 inode / 属主 / SELinux 上下文。
vs_setkey() {
  local k="$1" v="$2" f="$MODDIR/config.conf" tmp
  [ -f "$f" ] || { echo "找不到 $f" >&2; return 1; }
  tmp="$f.new.$$"
  awk -v k="$k" -v v="$v" '
    $0 ~ ("^" k "=") { print k "=" v; done=1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
  cp -f "$f" "$f.bak.$(date +%m%d%H%M%S)" 2>/dev/null
  cat "$tmp" > "$f" && rm -f "$tmp"
}

vs_do_on() {
  rm -f "$OFF_FLAG"
  VS_FORCE=1
  vs_ensure
  echo "状态: $(vs_state_word)（netctl mode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)）"
}

vs_do_off() {
  : > "$OFF_FLAG" || { echo "无法写入 $OFF_FLAG" >&2; return 1; }
  VS_FORCE=1
  vs_ensure
  vs_log "· sharing disabled manually (temporary; undo with restart or vpn on)"
  echo "已关闭；自动模式同时被临时禁用，直到 vpn on 或重启"
}

case "${1:-status}" in
  on)
    vs_do_on
    ;;
  off)
    vs_do_off
    ;;
  toggle)
    w=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null)
    if [ -f "$OFF_FLAG" ] || [ "$w" != "1" ]; then
      vs_do_on
    else
      vs_do_off
    fi
    ;;
  teardown)
    # 2.00：已处于 off/absent/disabled 且 netctl 不在 VPN 模式 → 幂等直接返回。
    # 旧行为每次 teardown 都 VS_FORCE=1 写意图 + reconcile --force；热点关闭时 daemon 每轮
    # 调用 vpn_teardown → teardown 死循环（日志 130+ 次/18min、lock busy、CPU 燃烧）。
    _tw=$(state_get "$AH_STATE_DIR/vpn.json" want 2>/dev/null)
    _ts=$(state_get "$AH_STATE_DIR/vpn.json" state 2>/dev/null)
    _tm=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)
    if [ "$_tw" = "0" ]; then
      case "$_ts" in off|absent|disabled) ;; *) _tw="" ;; esac
      case "$_tm" in off|none|'') ;; *) _tw="" ;; esac
      [ "$_tw" = "0" ] && exit 0
    fi
    VS_TEARDOWN=1
    VS_FORCE=1
    vs_ensure
    vs_log "· sharing intent cleared (teardown; rules withdrawn by netctl)"
    ;;
  ensure)
    vs_ensure
    ;;
  status)  vs_status ;;
  detect)  vs_detect ;;
  log)
    grep -F '[vpn]' "$LOG" 2>/dev/null | tail -n "${2:-20}"
    ;;
  usb)
    case "${2:-}" in
      on|1|enable)   nv=1 ;;
      off|0|disable) nv=0 ;;
      *) echo "用法: ah vpn usb on|off"; exit 2 ;;
    esac
    vs_setkey VPN_SHARE_USB "$nv" || { echo "写入 config.conf 失败"; exit 1; }
    VPN_SHARE_USB=$nv
    rm -f "$OFF_FLAG"
    vs_log "· VPN_SHARE_USB set to $nv via CLI"
    VS_FORCE=1
    vs_ensure
    echo "VPN_SHARE_USB=$nv  状态: $(vs_state_word)"
    ;;
  *)
    echo "用法: sh vpnshare.sh on|off|toggle|usb on|off|status|detect|ensure|teardown|log [N]"
    exit 2
    ;;
esac
