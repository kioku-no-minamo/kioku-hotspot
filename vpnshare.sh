#!/system/bin/sh
# vpnshare.sh —— 让热点客户端的流量走 Android 的 VPN（tun / wg 类接口）
#
# 用法：
#   sh vpnshare.sh on        立即下发（并解除临时关闭）
#   sh vpnshare.sh off       立即撤销，并临时禁止守护再下发（重启前有效）
#   sh vpnshare.sh toggle    切换
#   sh vpnshare.sh status    状态 + 规则明细
#   sh vpnshare.sh detect    环境探测（接口 / 路由表 / DNS / 子网）
#   sh vpnshare.sh ensure    守护调用：让规则与当前环境一致（幂等、失败不改动）
#   sh vpnshare.sh teardown  只清规则，不设临时关闭标记
#   sh vpnshare.sh log [N]   只看 [vpn] 开头的日志
#
# 与原版 vpn-tether 的差别（为了适配 Astrill / Clash 这类"拆分默认路由"的 VPN）：
#   1. 同时识别 default 与 0.0.0.0/1 + 128.0.0.0/1 两种默认路由写法
#   2. 路由表名直接取自路由本身（可能是数字，也可能是 tun0 这样的名字）
#   3. MASQUERADE 按入接口匹配，不按源网段（热点接口上可能挂着多个 IPv4）
#   4. 额外加 LAN 例外规则：客户端互访、访问 192.168.1.1 不会被塞进隧道
#   5. DNS 优先从 dumpsys connectivity 读该 VPN 网络真实下发的 DNS
#   6. 可选阻断热点侧 IPv6 转发，否则 v6 会绕开 VPN 从蜂窝直出

case "$0" in */*) MODDIR=$(cd "${0%/*}" && pwd) ;; *) MODDIR=$(pwd) ;; esac
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf"

# ---- 默认值：config.conf 没写也能跑 ----
: "${VPN_SHARE:=auto}"              # auto = 有 VPN 就跟随；off = 完全不碰
: "${VPN_SHARE_IFACE:=}"            # 手动指定 VPN 接口，空 = 自动
: "${VPN_SHARE_DNS:=auto}"          # auto | off | 具体 IPv4
: "${VPN_SHARE_BLOCK_V6:=1}"        # 1 = 阻断热点侧 IPv6 转发（防绕过）
: "${VPN_SHARE_IDLE_TEARDOWN:=120}" # 隧道消失超过这么久就撤销（秒）
: "${VPN_SHARE_LAN_SELF:=1}"        # 1 = 让手机自己也能访问热点客户端（ping/ssh/pcip）
: "${VPN_SHARE_USB:=1}"             # 1 = 同时接管 USB 网络共享（rndis0/usb0/ncm0）
: "${VPN_SHARE_BLOCK_DOH:=0}"       # 1 = 拦掉客户端到公共 DoH 的 443；0 = 只统计不拦
: "${VPN_SHARE_MSS:=1340}"     # 0=不改；否则把客户端 SYN 的 MSS 压到这个值（隧道路径 MTU ~1400）
: "${VPN_SHARE_DOH_IPS:=223.5.5.5 223.6.6.6 119.29.29.29 120.53.53.53 1.12.12.12 \
1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 208.67.222.222 94.140.14.14 176.103.130.130}"

TAG=autohs-vpn
PREF_LAN=20400          # LAN 例外（客户端方向）：必须比 PREF_VPN 先命中
PREF_LAN_SELF=12500     # LAN 例外（手机自己方向）：必须小于 Astrill 的 13000 才抢得过
PREF_VPN=20500          # 必须小于系统 tethering 规则（21000）
PREF_TUNSHARE=20450     # tunshare 自己的规则；它接管时 20500 只做直连兜底
IP=/system/bin/ip
IPT="/system/bin/iptables -w 5"     # -w：撞到 xtables 锁时等 5 秒，而不是直接失败
IPT6="/system/bin/ip6tables -w 5"
LOG=${LOG:-/data/local/tmp/auto_hotspot.log}
STATE=/data/local/tmp/auto_hotspot.vpn          # ts|tun|tbl|dns|ifc|cfg
PATH_NOTE=/data/local/tmp/auto_hotspot.vpn.path # 路径自检的"已告警"标记（去重）
OFF_FLAG=/data/local/tmp/auto_hotspot.vpn.off   # 存在 => 临时关闭（重启失效）
NETMON_DIR=/data/local/tmp/ah_net
DNS_PID="$NETMON_DIR/dns.pid"                   # netmon 的 dnsmasq 进程号
: "${NETMON:=1}"
: "${NETMON_DNS:=1}"
: "${NETMON_DNS_PORT:=5353}"

vs_log() { echo "[$(date '+%m-%d %H:%M:%S')] [vpn] $*" >> "$LOG"; }

# 简单互斥：两个实例同时"先删后加"会互相踩，导致规则翻倍
LOCKDIR=/dev/vpnshare.lock
vs_lock() {
  local i=0
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 75 ]; then          # 15s 还没拿到：才可能是上次异常退出留下的锁
      rmdir "$LOCKDIR" 2>/dev/null
      mkdir "$LOCKDIR" 2>/dev/null || return 1
      break
    fi
    sleep 0.2
  done
  trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT
  return 0
}

# ---------------- 环境探测 ----------------

vs_ap_iface() {
  $IP link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}

# USB 网络共享的网卡。Android 常见命名：rndis0（大多数）、usb0/usb1（部分机型）、
# ncm0（NCM 模式）。只认"UP 且已拿到 IPv4"的，避免把 adb/无线调试的接口算进来。
vs_usb_ifaces() {
  $IP link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] || continue
case "$($IP -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}

# 所有要接管的接口（热点 + USB），空格分隔。没有热点时 USB 也能单独工作。
vs_share_ifaces() {
  local list="" i
  i=$(vs_ap_iface)
  [ -n "$i" ] && list="$i"
  if [ "${VPN_SHARE_USB:-1}" = "1" ]; then
    for i in $(vs_usb_ifaces); do
      case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
    done
  fi
  echo $list
}

# 找 VPN 接口：在某个表里拥有 default 或 0.0.0.0/1+128.0.0.0/1 的 tun/wg/ppp/tap
vs_tun() {
  if [ -n "$VPN_SHARE_IFACE" ]; then
    $IP link show "$VPN_SHARE_IFACE" >/dev/null 2>&1 && echo "$VPN_SHARE_IFACE"
    return 0
  fi
  $IP route show table all 2>/dev/null | awk '
    function ok(n) { return n ~ /^(tun|wg|ppp|tap)[0-9a-zA-Z_]*$/ }
    $2=="dev" && $4=="table" && ok($3) {
      if (!($3 in seen)) { seen[$3]=1; order[++n]=$3 }
      if ($1=="default" && !dflt) dflt=$3
      if ($1=="0.0.0.0/1")   lo[$3]=1
      if ($1=="128.0.0.0/1") hi[$3]=1
    }
    END {
      if (dflt) { print dflt; exit }
      for (i=1;i<=n;i++) if (lo[order[i]] && hi[order[i]]) { print order[i]; exit }
    }'
}

# VPN 默认路由所在的表（名字或数字）
vs_table() {
  $IP route show table all 2>/dev/null | awk -v t="$1" '
    $3==t && $4=="table" {
      if (!tb) tb=$5
      if ($1=="default") { print $5; done=1; exit }
      if ($1=="0.0.0.0/1")   l=1
      if ($1=="128.0.0.0/1") h=1
    }
    END { if (!done && l && h) print tb }'
}

# 表名 -> 表号。ip rule 里必须写数字：名字只会在"创建规则那一刻"被解析成数字，
# 而 VPN 重连后 netd 会换一个新表号（实测 1142 -> 1143），旧规则就指向一个空表，
# 路由查表失败 → 回落 21000 → 又走蜂窝了。这就是"昨天好用今天失效"的原因。
vs_tblid() {
  local n="$1" id
  case "$n" in ''|*[!0-9]*) ;; *) echo "$n"; return 0 ;; esac
  if [ -r /data/misc/net/rt_tables ]; then
    id=$(awk -v n="$n" '$2==n {print $1; exit}' /data/misc/net/rt_tables)
    [ -n "$id" ] && { echo "$id"; return 0; }
  fi
  return 1
}

# 非隧道的默认路由表（蜂窝/上行）：tunshare 接管转发时，20500 指向它做兜底。
# 这样 tunshare 一停，客户端立刻回直连，而不是掉进没有 uid 的 tun0。
vs_direct_tbl() {
  $IP route show table all 2>/dev/null | awk '
    $1 == "default" {
      dev=""; tbl=""
      for (i = 1; i <= NF; i++) {
        if ($i == "dev") dev = $(i+1)
        if ($i == "table") tbl = $(i+1)
      }
      if (dev ~ /^(rmnet|ccmni|wwan|pdp|seth)/ && tbl != "" && tbl !~ /^(tun|wg|ppp|tap)/) {
        print tbl; exit
      }
    }'
}

# tunshare 守护是否还活着（pid 文件跨重启可能被复用，核 cmdline）
vs_ts_alive() {
  local p
  p=$(cat /data/local/tmp/tunshare.pid 2>/dev/null)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"tunshare"*) true;; *) false;; esac
}

# 探针源：热点网段里一个"非本机"地址（本机地址做源会让内核直接报 EINVAL）
vs_probe_src() {
  $IP -4 route show dev "$1" proto kernel 2>/dev/null | awk '$1 ~ /\// {
      split($1, a, "/"); split(a[1], o, ".")
      printf "%s.%s.%s.100\n", o[1], o[2], o[3]; exit }'
}

# 唯一可信的健康判断：问内核"从热点进来的包去 1.1.1.1 走哪条"
#   0 = 正常（或无法判断）  1 = 明显走错了（没进 VPN）
vs_path_ok() {
  local src out
  src=$(vs_probe_src "$1")
  [ -z "$src" ] && return 0
  out=$($IP route get 1.1.1.1 from "$src" iif "$1" 2>&1) || return 0
  # tunshare 中转时客户端先进 sb0、再由本机 socket 出网，同样算"在隧道里"
  case "$out" in *"dev $2"*|*"dev sb0"*) return 0 ;; esac
  return 1
}

# 多个共享接口（热点 + USB）时，每一个都要自检
vs_path_ok_all() {
  local i
  for i in $1; do
    vs_path_ok "$i" "$2" || return 1
  done
  return 0
}

# 路径不达标但规则还在：只记一次，恢复时再记一次。
# 这和 §7.23 是同一条原则——探测失败不等于要动手；尤其是 tunshare 接管时，
# 重装 20500/20400/DNAT 根本治不了"隧道本身不在"，只会每轮把客户端断一次。
vs_path_wait() {
  [ "$(cat "$PATH_NOTE" 2>/dev/null)" = "bad" ] && return 0
  printf 'bad' > "$PATH_NOTE" 2>/dev/null
  vs_log "⚠ clients are not in $1 yet; keeping the current rules (the tunnel is probably reconnecting)"
}
vs_path_ok_note() {
  [ -f "$PATH_NOTE" ] || return 0
  rm -f "$PATH_NOTE" 2>/dev/null
  vs_log "· clients are back in the tunnel"
}

# /30 对端地址（sing-box / NekoBox 这类 172.19.0.1/30 的写法）
vs_dns_30() {
  $IP -4 addr show dev "$1" 2>/dev/null | awk '/inet / {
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

# 热点接口上代理要绑的地址：优先用模块固定别名（192.168.1.1），
# 拿不到再退回首地址 —— 必须和 netmon 的 ap_addr() 选同一个，否则 DNAT 指空。
vs_proxy_addr() {
  local ifc="$1" want="${PHONE_ALIAS_IP:-192.168.1.1}" a addrs
  addrs=$($IP -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
  for a in $addrs; do [ "$a" = "$want" ] && { echo "$a"; return 0; }; done
  echo "$addrs" | head -1
}

# 本机 DNS 代理（netmon 的 dnsmasq）在跑就返回它的地址。
# 为什么优先用它：它有缓存和域名日志；直接走隧道时每个新域名都要付一次
# 往返（Astrill 实测 300–450ms，且偶发 1–3s 尖峰）。
vs_dns_proxy() {
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || return 1
  [ -f "$DNS_PID" ] || return 1
  local p addr cmd
  p=$(cat "$DNS_PID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  # pid 文件跨重启会保留，里面的号可能已被系统重用给无关进程 —— 光 kill -0
  # 会误判代理还活着，把客户端 DNS 指到一个没人监听的端口（热点就会「没网」）。
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *dnsmasq*"--port=$NETMON_DNS_PORT"*) ;; *) return 1 ;; esac
  local ifc
  for ifc in $(vs_share_ifaces); do
    addr=$(vs_proxy_addr "$ifc")
    [ -n "$addr" ] && { echo "$addr"; return 0; }
  done
  return 1
}

# 指纹里带上「DNS 交给谁」：代理启动/退出时让守护下一轮重新下发
vs_dns_mode() {
  local p
  if p=$(vs_dns_proxy); then echo "proxy:$p:$NETMON_DNS_PORT"; else echo "direct"; fi
}

# 热点接口上的全部局域网网段（互访/网关访问要绕过隧道）
vs_lans() {
  { $IP -4 route show dev "$1" proto kernel 2>/dev/null | awk '$1 ~ /\//{print $1}'
    # /32 主机地址不算 LAN：vipmap 会临时 add/del 192.168.1.2/32（noprefixroute），
    # 它一进 lans 就让 "lans changed" 每次 VIP 增删都触发一次全量重下发（断流）。
    $IP -4 addr show dev "$1" 2>/dev/null \
      | awk '/inet /{split($2,a,"/"); if (a[2] == "32") next; split(a[1],o,"."); print o[1]"."o[2]"."o[3]".0/"a[2]}'
  } | sort -u
}

# 网段集合的规范形式（sort -u 去重 + 单空格 + 无尾空格）。
# vs_apply / vs_apply_inc 写 STATE 的 lans 与 vs_ensure 比较的 newlans 必须都走这里：
# 2026-12-15 的 bug 就是两处各写了一份、一处 sort 一处没 sort → 多接口时每轮
# 都判 "lans changed" → 每 30s 全量重下发（客户端反复断流）。
vs_lans_norm() { printf '%s\n' $1 | sort -u | tr '\n' ' ' | sed 's/ *$//'; }

# ---------------- 状态 ----------------

vs_tags() { $IPT -t "$1" -S "$2" 2>/dev/null | grep -cF -- "--comment $TAG"; }

vs_state() {
  local r f m d tot
  r=$($IP rule 2>/dev/null | grep -c "^$PREF_VPN:")
  f=$(vs_tags filter tetherctrl_FORWARD)
  m=$(vs_tags nat tetherctrl_nat_POSTROUTING)
  d=$(vs_tags nat PREROUTING)
  tot=$((r + f + m + d))
  if [ "$tot" -eq 0 ]; then echo OFF; return; fi
  if [ "$r" -ge 1 ] && [ "$f" -ge $((2 * r)) ] && [ "$m" -ge "$r" ]; then
    echo ON
  else
    echo PARTIAL
  fi
}

vs_cfgfp() { echo "$VPN_SHARE_DNS/$VPN_SHARE_BLOCK_V6/$VPN_SHARE_BLOCK_DOH/$(vs_dns_mode)/$VPN_SHARE_USB/$VPN_SHARE_LAN_SELF/$VPN_SHARE_MSS/$(printf '%s' "$VPN_SHARE_DOH_IPS" | tr ' \t\n' ',,,' | sed 's/,,*/,/g')"; }

# ---------------- 下发 / 撤销 ----------------

vs_remove() {
  # 规则撤了，路径告警的去重标记也一起清掉：下次重新下发后若仍不达标要能再记一行
  rm -f "$PATH_NOTE" 2>/dev/null
  while $IP rule del pref $PREF_VPN 2>/dev/null; do :; done
  while $IP rule del pref $PREF_LAN 2>/dev/null; do :; done
  # 12500 只删"我们自己记过的网段"，避免误删别的工具的同优先级规则
  lans=""
  [ -f "$STATE" ] && IFS='|' read -r _ _ _ _ _ _ _ lans < "$STATE"
  if [ -z "$lans" ]; then
    for i in $(vs_share_ifaces); do lans="$lans $(vs_lans "$i")"; done
    lans=$(echo $lans | tr ' ' '\n' | sort -u)
  fi
  for net in $lans; do
    [ "$net" = "-" ] && continue
    while $IP rule del pref $PREF_LAN_SELF to "$net" lookup local_network 2>/dev/null; do :; done
  done
  while $IP -6 rule del pref $PREF_VPN 2>/dev/null; do :; done
  while $IP -6 rule del pref $PREF_LAN 2>/dev/null; do :; done
  local spec t c line i
  # tetherctrl_* 会被系统重建，内建 FORWARD 不会 —— 两处都清
  for spec in "filter tetherctrl_FORWARD" "filter FORWARD" \
              "nat tetherctrl_nat_POSTROUTING" "nat PREROUTING" "mangle FORWARD"; do
    t=${spec%% *}; c=${spec##* }
    $IPT -t "$t" -S "$c" 2>/dev/null | grep -F -- "--comment $TAG" | sed 's/^-A /-D /' \
      | while read -r line; do $IPT -t "$t" $line 2>/dev/null; done
  done
  for c in tetherctrl_FORWARD FORWARD; do
    $IPT6 -S "$c" 2>/dev/null | grep -F -- "--comment $TAG" | sed 's/^-A /-D /' \
      | while read -r line; do $IPT6 $line 2>/dev/null; done
  done
  return 0
}

# 幂等插入：已在就跳过。系统可能正好在我们插入的瞬间重建 tetherctrl_* 链，
# 用 -C 先查能让"缺哪条补哪条"，不会重复也能自愈。
vs_ins() {
  local t="$1" c="$2"; shift 2
  $IPT -t "$t" -C "$c" "$@" 2>/dev/null || $IPT -t "$t" -I "$c" 1 "$@"
}

# ---------------- 增量更新（2026-12-15） ----------------
# 以前：任何状态变化 → vs_remove（删光我们所有规则）→ vs_apply（重建）。
# 重建窗口里客户端转发/NAT 规则消失，连接被断一下（2026-12-15 21:50 的 lans
# 顺序 bug 把它放大成每 30 秒一次）。现在常见的变化只做增量：
#   - ip rule：按 "pref|规范化 spec" 集合作差，只加缺的 / 删多余的；
#   - iptables：共享接口增减只动那个接口的规则；DNS 目标变了只重建 PREROUTING 的 53 规则；
#   - 隧道 / 路由表 / 配置变了、路径自检不过 → 仍走原来的全量 vs_apply。
# vs_apply_inc 只在所有前置检查通过后才动手；否则 return 1，调用方回退全量。

# 当前内核里归我们管的 ip rule → "pref|spec"（空白折叠成单个空格）
vs_rules_cur() {
  $IP -4 rule show 2>/dev/null | while IFS= read -r line; do
    pref=${line%%:*}; spec=${line#*:}
    spec=$(printf '%s' "$spec" | awk '{$1=$1; print}')
    case "$pref" in
      "$PREF_LAN"|"$PREF_VPN") printf '%s|%s\n' "$pref" "$spec" ;;
      "$PREF_LAN_SELF")
        case "$spec" in
          'from all to '*' lookup local_network') printf '%s|%s\n' "$pref" "$spec" ;;
        esac ;;
    esac
  done | sort -u
}

# 删除某个共享接口相关的 tagged iptables/ip6tables 规则（接口被移除时用）
vs_del_iface_rules() {
  local ifc="$1" spec t c line
  for spec in "filter tetherctrl_FORWARD" "filter FORWARD" "nat tetherctrl_nat_POSTROUTING" \
              "nat PREROUTING" "mangle FORWARD"; do
    t=${spec%% *}; c=${spec##* }
    $IPT -t "$t" -S "$c" 2>/dev/null | grep -F -- "--comment $TAG" \
      | grep -E -- "(^| )-[io] $ifc( |$)" | sed 's/^-A /-D /' \
      | while IFS= read -r line; do $IPT -t "$t" $line 2>/dev/null; done
  done
  $IPT6 -S FORWARD 2>/dev/null | grep -F -- "--comment $TAG" \
    | grep -E -- "(^| )-i $ifc( |$)" | sed 's/^-A /-D /' \
    | while IFS= read -r line; do $IPT6 $line 2>/dev/null; done
}

# 给一个共享接口补齐所有 per-iface 规则（幂等：vs_ins 用 -C 先查）。
# 需要调用方设好 tun / dns / dnstgt（shell 的 local 是动态作用域）。
vs_iface_rules_add() {
  local i="$1" dohip
  vs_ins filter tetherctrl_FORWARD -i "$i" -o "$tun" -m comment --comment $TAG -j ACCEPT
  vs_ins filter tetherctrl_FORWARD -i "$tun" -o "$i" -m state --state RELATED,ESTABLISHED \
    -m comment --comment $TAG -j ACCEPT
  vs_ins nat tetherctrl_nat_POSTROUTING -i "$i" -o "$tun" -m comment --comment $TAG -j MASQUERADE
  if [ "${VPN_SHARE_MSS:-0}" != "0" ]; then
    vs_ins mangle FORWARD -i "$i" -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment $TAG -j TCPMSS --set-mss "$VPN_SHARE_MSS"
  fi
  if [ -n "$dns" ]; then
    vs_ins nat PREROUTING -i "$i" -p udp --dport 53 \
      -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
    vs_ins nat PREROUTING -i "$i" -p tcp --dport 53 \
      -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
  fi
  for dohip in $VPN_SHARE_DOH_IPS; do
    if [ "$VPN_SHARE_BLOCK_DOH" = "1" ]; then
      vs_ins filter FORWARD -i "$i" -d "$dohip" -p tcp --dport 443 \
        -m comment --comment $TAG -j REJECT --reject-with tcp-reset
    else
      vs_ins filter FORWARD -i "$i" -d "$dohip" -p tcp --dport 443 -m comment --comment $TAG
    fi
  done
  if [ "$VPN_SHARE_BLOCK_V6" = "1" ] && $IPT6 -S FORWARD >/dev/null 2>&1; then
    $IPT6 -C FORWARD -i "$i" -m comment --comment $TAG -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null \
      || $IPT6 -I FORWARD 1 -i "$i" -m comment --comment $TAG -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null \
      || $IPT6 -I FORWARD 1 -i "$i" -m comment --comment $TAG -j DROP 2>/dev/null
  fi
}

vs_apply_inc() {
  local ifcs ifc tun tbl tblid dns net prox dnstgt dtbl dtblid ts_fb rtbl
  local old_ts old_tun old_tbl old_tblid old_dns old_ifcs old_cfg old_lans
  local cur des add del pref spec lans_all newifs oldifs x nadd ndel
  local cfile dfile

  [ "$VPN_SHARE" = "off" ] && return 1
  [ -f "$OFF_FLAG" ] && return 0
  [ -f "$STATE" ] || return 1
  IFS='|' read -r old_ts old_tun old_tbl old_tblid old_dns old_ifcs old_cfg old_lans < "$STATE"

  ifcs=$(vs_share_ifaces)
  [ -n "$ifcs" ] || return 1
  tun=$(vs_tun)
  [ -n "$tun" ] || return 1
  tbl=$(vs_table "$tun")
  [ -n "$tbl" ] || return 1
  tblid=$(vs_tblid "$tbl") || tblid="$tbl"
  # 隧道、路由表、配置变了 → 回退全量（这些变化涉及的东西太多）
  [ "$tun" = "$old_tun" ] && [ "$tblid" = "$old_tblid" ] && [ "$old_cfg" = "$(vs_cfgfp)" ] || return 1

  dtbl=""
  if vs_ts_alive || case "$($IP rule 2>/dev/null)" in *"$PREF_TUNSHARE:"*) true;; *) false;; esac; then
    dtbl=$(vs_direct_tbl)
    if [ -n "$dtbl" ]; then
      dtblid=$(vs_tblid "$dtbl") || dtblid="$dtbl"
    fi
  fi
  dns=$(vs_dns "$tun")
  prox=""; dnstgt=""
  if [ -n "$dns" ]; then
    if prox=$(vs_dns_proxy); then dnstgt="$prox:$NETMON_DNS_PORT"; else dnstgt="$dns:53"; fi
  fi

  # ---- 期望的 ip rule 集合（与 vs_apply 同口径） ----
  lans_all=""
  des=""
  for ifc in $ifcs; do
    for net in $(vs_lans "$ifc"); do
      des="$des
$PREF_LAN|from all to $net iif $ifc lookup local_network"
      case " $lans_all " in *" $net "*) ;; *) lans_all="$lans_all $net" ;; esac
    done
  done
  lans_all=$(vs_lans_norm "$lans_all")
  if [ "$VPN_SHARE_LAN_SELF" = "1" ]; then
    for net in $lans_all; do
      des="$des
$PREF_LAN_SELF|from all to $net lookup local_network"
    done
  fi
  ts_fb=0
  for ifc in $ifcs; do
    # 比较用的是 `ip rule show` 的显示文本：lookup 后面是名字（rt_tables 的标签），
    # 不是数字表号（加规则时用数字、显示时按 rt_tables 换回名字）。
    rtbl="$tbl"
    if [ -n "$dtblid" ] && { vs_ts_alive || case "$($IP rule 2>/dev/null)" in *"$PREF_TUNSHARE:"*"iif $ifc"*) true;; *) false;; esac; }; then
      rtbl="$dtbl"; ts_fb=1
    fi
    des="$des
$PREF_VPN|from all iif $ifc lookup $rtbl"
  done

  # 与全量 vs_apply 一样必须先拿锁：daemon 的 vpn_ensure 和 CLI（ah vpn on）可能并发，
  # 两边同时改 ip rule / iptables 会重复下发或互相删掉对方的规则（2026-12-15 审计）。
  vs_lock || { vs_log "· lock busy, skipping this apply"; return 0; }

  # ---- ip rule 差分：只加缺的、删多余的 ----
  cfile=/data/local/tmp/ah_vpn_cur.$$; dfile=/data/local/tmp/ah_vpn_des.$$
  vs_rules_cur > "$cfile"
  printf '%s\n' "$des" | sed '/^$/d' | sort -u > "$dfile"
  add=$(awk 'NR==FNR{h[$0]=1;next} NF && !($0 in h)' "$cfile" "$dfile")
  del=$(awk 'NR==FNR{w[$0]=1;next} NF && !($0 in w)' "$dfile" "$cfile")
  nadd=$(printf '%s\n' "$add" | awk 'NF{n++} END{print n+0}')
  ndel=$(printf '%s\n' "$del" | awk 'NF{n++} END{print n+0}')
  while IFS='|' read -r pref spec; do
    [ -n "$pref" ] || continue
    $IP rule add pref "$pref" $spec 2>/dev/null || { rm -f "$cfile" "$dfile"; vs_log "✗ incremental ip rule add failed: $pref $spec"; rmdir "$LOCKDIR" 2>/dev/null; return 1; }
  done <<EOF
$add
EOF
  while IFS='|' read -r pref spec; do
    [ -n "$pref" ] || continue
    $IP rule del pref "$pref" $spec 2>/dev/null || {
      rm -f "$cfile" "$dfile"
      vs_log "✗ incremental ip rule del failed: $pref $spec"
      rmdir "$LOCKDIR" 2>/dev/null
      return 1
    }
  done <<EOF
$del
EOF
  rm -f "$cfile" "$dfile"

  # ---- 共享接口增减：只动该接口的 iptables 规则 ----
  newifs=""; oldifs=""
  for x in $ifcs; do case " $old_ifcs " in *" $x "*) ;; *) newifs="$newifs $x" ;; esac; done
  for x in $old_ifcs; do case " $ifcs " in *" $x "*) ;; *) oldifs="$oldifs $x" ;; esac; done
  for x in $oldifs; do vs_del_iface_rules "$x"; done
  for x in $newifs; do vs_iface_rules_add "$x"; done

  # ---- DNS 目标变了：只重建 nat PREROUTING 的 53 规则 ----
  if [ "$old_dns" != "$dns" ]; then
    $IPT -t nat -S PREROUTING 2>/dev/null | grep -F -- "--comment $TAG" | sed 's/^-A /-D /' \
      | while IFS= read -r line; do $IPT -t nat $line 2>/dev/null; done
    if [ -n "$dns" ]; then
      for ifc in $ifcs; do
        vs_ins nat PREROUTING -i "$ifc" -p udp --dport 53 \
          -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
        vs_ins nat PREROUTING -i "$ifc" -p tcp --dport 53 \
          -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
      done
    fi
  fi

  printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$(date +%s)" "$tun" "$tbl" "$tblid" "$dns" "$ifcs" \
    "$(vs_cfgfp)" "$lans_all" > "$STATE.$$" && mv -f "$STATE.$$" "$STATE"

  vs_log "· incremental: ip-rule +$nadd −$ndel, iface +$(echo $newifs) −$(echo $oldifs), dns ${old_dns:-off}→${dns:-off}"
  [ "$ts_fb" = 1 ] && vs_log "· tunshare took over forwarding; 20500 demoted to a direct fallback ($dtbl)"
  if [ -n "$prox" ]; then dns_txt="local proxy $dnstgt (upstream $dns)"; else dns_txt="${dnstgt:-not hijacked}"; fi
  vs_log "✓ sharing: $ifcs → $tun (table $tbl #$tblid), DNS $dns_txt, IPv6 block ${VPN_SHARE_BLOCK_V6}, DoH ${VPN_SHARE_BLOCK_DOH} (incremental)"
  return 0
}

vs_apply() {
  local ifcs ifc tun tbl tblid dns net err dohip ndoh lans lans_all prox dnstgt
  local dtbl dtblid ts_fb rtbl

  vs_lock || { vs_log "· lock busy, skipping this apply"; return 0; }

  ifcs=$(vs_share_ifaces)
  if [ -z "$ifcs" ]; then vs_log "✗ no sharing interface (hotspot/USB off), nothing to do"; return 1; fi

  tun=$(vs_tun)
  if [ -z "$tun" ]; then vs_log "· no usable VPN interface, skipping"; return 1; fi

  tbl=$(vs_table "$tun")
  if [ -z "$tbl" ]; then vs_log "✗ $tun has no default-route table, skipping"; return 1; fi
  tblid=$(vs_tblid "$tbl") || tblid="$tbl"

  # tunshare 在跑（或已经下发 20450）时，转发由它接管；20500 只保留为
  # 「直连兜底」：tunshare 一停/一暂停，客户端直接回落蜂窝，而不是进
  # 没有 uid 的 tun0 被 Astrill 丢弃。
  dtbl=""
  if vs_ts_alive || case "$($IP rule 2>/dev/null)" in *"$PREF_TUNSHARE:"*) true;; *) false;; esac; then
    dtbl=$(vs_direct_tbl)
    if [ -n "$dtbl" ]; then
      dtblid=$(vs_tblid "$dtbl") || dtblid="$dtbl"
    fi
  fi

  dns=$(vs_dns "$tun")

  # 先清干净，保证幂等
  vs_remove

  # ① LAN 例外：客户端互访、访问手机 192.168.1.1 仍走本地（每个共享接口各自一套）
  lans_all=""
  for ifc in $ifcs; do
    lans=$(vs_lans "$ifc")
    for net in $lans; do
      $IP rule add pref $PREF_LAN iif "$ifc" to "$net" lookup local_network 2>/dev/null
      case " $lans_all " in *" $net "*) ;; *) lans_all="$lans_all $net" ;; esac
    done
  done
  # 与 vs_ensure 的 newlans 用同一种规范形式（sort -u 之后空格分隔），
  # 否则多接口时（如 wlan2+rndis0）顺序不同 → 每轮都判 "lans changed" → 反复
  # vs_remove+vs_apply，客户端连接被每 30s 打断一次（2026-12-15 21:50 实测）。
  lans_all=$(vs_lans_norm "$lans_all")
  # ①b 手机自己方向：VPN 应用的全路由规则（pref 13000 iif lo uidrange …）会把手机发往
  #     共享网段的包也塞进隧道，导致 ping / ssh / pcip 全不通。12500 更小才抢得过。
  if [ "$VPN_SHARE_LAN_SELF" = "1" ]; then
    for net in $lans_all; do
      $IP rule add pref $PREF_LAN_SELF to "$net" lookup local_network 2>/dev/null
    done
  fi

  # ② 主规则：来自每个共享接口的流量都查 VPN 的表；
  #    tunshare 接管时改查直连表（20450 优先级更高，正常情况下不会走到这里）
  ts_fb=0
  for ifc in $ifcs; do
    rtbl="$tblid"
    if [ -n "$dtblid" ] && { vs_ts_alive || case "$($IP rule 2>/dev/null)" in *"$PREF_TUNSHARE:"*"iif $ifc"*) true;; *) false;; esac; }; then
      rtbl="$dtblid"; ts_fb=1
    fi
    err=$($IP rule add pref $PREF_VPN iif "$ifc" lookup "$rtbl" 2>&1) || {
      vs_log "✗ failed to install ip rule for $ifc: $err"; vs_remove; return 1; }
  done
  [ "$ts_fb" = 1 ] && vs_log "· tunshare took over forwarding; 20500 demoted to a direct fallback ($dtbl)"

  # ③ 防火墙：放行 + 反向回包 + 源 NAT（每个共享接口各一套）
  if ! $IPT -S tetherctrl_FORWARD >/dev/null 2>&1; then
    vs_log "✗ tetherctrl_FORWARD not found (tethering not up yet?)"; vs_remove; return 1
  fi
  if ! $IPT -t nat -S tetherctrl_nat_POSTROUTING >/dev/null 2>&1; then
    vs_log "✗ tetherctrl_nat_POSTROUTING not found"; vs_remove; return 1
  fi
  for ifc in $ifcs; do
    vs_ins filter tetherctrl_FORWARD -i "$ifc" -o "$tun" \
      -m comment --comment $TAG -j ACCEPT
    vs_ins filter tetherctrl_FORWARD -i "$tun" -o "$ifc" -m state --state RELATED,ESTABLISHED \
      -m comment --comment $TAG -j ACCEPT
    vs_ins nat tetherctrl_nat_POSTROUTING -i "$ifc" -o "$tun" \
      -m comment --comment $TAG -j MASQUERADE
  done

  # ③b MSS clamp：隧道里的实际路径 MTU 只有约 1400（tun0 是 1500，底层 rmnet 1400），
  #     客户端按 1500 发出的 1460 字节段会被直接丢掉 —— 现象是 TCP 握手成功、
  #     但 TLS/大响应全部卡死超时。把 SYN 的 MSS 压小即可，用 0 关闭。
  if [ "${VPN_SHARE_MSS:-0}" != "0" ]; then
    for ifc in $ifcs; do
      vs_ins mangle FORWARD -i "$ifc" -o "$tun" -p tcp --tcp-flags SYN,RST SYN \
        -m comment --comment $TAG -j TCPMSS --set-mss "$VPN_SHARE_MSS"
    done
  fi

  # ④ DNS 劫持：优先交给本机 DNS 代理（有缓存、有域名日志）；代理没跑时直接进
  #    隧道里的 DNS。netmon 自己也有一条指向 :5353 的规则，两条无论谁先命中，
  #    结果不是同一个代理就是同一条直连，不再依赖插入顺序。
  if [ -n "$dns" ]; then
    if prox=$(vs_dns_proxy); then
      dnstgt="$prox:$NETMON_DNS_PORT"
    else
      dnstgt="$dns:53"
    fi
    for ifc in $ifcs; do
      vs_ins nat PREROUTING -i "$ifc" -p udp --dport 53 \
        -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
      vs_ins nat PREROUTING -i "$ifc" -p tcp --dport 53 \
        -m comment --comment $TAG -j DNAT --to-destination "$dnstgt"
    done
  fi

  # ⑤ 拦掉客户端到公共 DoH 的 443：DoH 走 HTTPS，劫持不了，只能让它连不上；
  #    浏览器随即回落到系统 DNS（192.168.1.1 → 我们的 53 端口 DNAT → 隧道 DNS），
  #    否则客户端会拿到被投毒的地址（实测 www.youtube.com → 69.171.235.22 / 2001::1）。
  #    BLOCK_DOH=1 时 REJECT；=0 时只挂计数规则（不拦，但能在 status 里看到客户端还在不在用 DoH）
  ndoh=0
  for ifc in $ifcs; do
    for dohip in $VPN_SHARE_DOH_IPS; do
      if [ "$VPN_SHARE_BLOCK_DOH" = "1" ]; then
        $IPT -I FORWARD 1 -i "$ifc" -d "$dohip" -p tcp --dport 443 \
          -m comment --comment $TAG -j REJECT --reject-with tcp-reset 2>/dev/null && ndoh=$((ndoh + 1))
      else
        $IPT -I FORWARD 1 -i "$ifc" -d "$dohip" -p tcp --dport 443 \
          -m comment --comment $TAG 2>/dev/null && ndoh=$((ndoh + 1))
      fi
    done
  done

  # ⑥ 阻断热点侧 IPv6 转发。必须插在【内建 FORWARD】而不是 tetherctrl_FORWARD：
  #    实测客户端 v6 上行报文走不到 tetherctrl_FORWARD（计数一直 0），插内建链才生效。
  #    用 REJECT 而不是 DROP —— 让客户端立刻收到不可达，秒回落 IPv4，而不是干等超时。
  if [ "$VPN_SHARE_BLOCK_V6" = "1" ] && $IPT6 -S FORWARD >/dev/null 2>&1; then
    for ifc in $ifcs; do
      $IPT6 -I FORWARD 1 -i "$ifc" -m comment --comment $TAG \
        -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null \
        || $IPT6 -I FORWARD 1 -i "$ifc" -m comment --comment $TAG -j DROP 2>/dev/null
    done
  fi

  # 原子写：netmon 每轮都读这个文件决定 dnsmasq 上游，截断+写入的中间态
  # （空行/半行）会被读成「没有 DNS」而触发一次无谓的代理重启。
  # 第 6 列是共享接口列表（空格分隔），升级后旧记录只有单个接口，会被 ensure 重下发。
  printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$(date +%s)" "$tun" "$tbl" "$tblid" "$dns" "$ifcs" \
    "$(vs_cfgfp)" "$lans_all" > "$STATE.$$" && mv -f "$STATE.$$" "$STATE"

  if [ "$VPN_SHARE_BLOCK_DOH" = "1" ]; then doh_txt="$ndoh rules (blocking)"; else doh_txt="$ndoh rules (count only)"; fi
  if [ -n "$prox" ]; then dns_txt="local proxy $dnstgt (upstream $dns)"; else dns_txt="${dnstgt:-not hijacked}"; fi
  vs_log "✓ sharing: $ifcs → $tun (table $tbl #$tblid), DNS $dns_txt, IPv6 block ${VPN_SHARE_BLOCK_V6}, DoH $doh_txt"
  echo "ON: $ifcs → $tun (table $tbl #$tblid)"
  if [ -n "$dnstgt" ]; then
    if [ -n "$prox" ]; then
      echo "DNS: 共享客户端的 53 → $dnstgt（本机缓存代理，上游 $dns 走隧道）"
    else
      echo "DNS: 共享客户端的 53 端口 → $dnstgt（走隧道）"
    fi
  else
    echo "WARNING: 没拿到 VPN 内 DNS，客户端 DNS 会走蜂窝上游（可能泄漏）"
    echo "         可在 config.conf 里设 VPN_SHARE_DNS=<IPv4> 指定"
  fi
  return 0
}

# ---------------- 守护入口：让现状与目标一致 ----------------

vs_ensure() {
  local ifcs tun tbl tblid st ts cur_ts cur_tun cur_tbl cur_tblid cur_dns cur_ifc cur_cfg cur_lans now why
  local rpf now_s recent lastwarn inc

  if [ "$VPN_SHARE" = "off" ]; then
    if [ "$(vs_state)" != OFF ]; then
      vs_remove; rm -f "$STATE"
      vs_log "· VPN_SHARE=off, sharing rules cleared"
    fi
    return 0
  fi

  [ -f "$OFF_FLAG" ] && return 0

  ifcs=$(vs_share_ifaces)
  if [ -z "$ifcs" ]; then
    if [ "$(vs_state)" != OFF ]; then
      vs_remove; rm -f "$STATE"
      vs_log "· no sharing interface (hotspot/USB off), clearing rules"
    fi
    return 0
  fi

  tun=$(vs_tun)
  if [ -z "$tun" ]; then
    # 隧道暂时不在：先留着（VPN 重连通常几秒），超过 IDLE 才撤
    if [ -f "$STATE" ] && [ "$(vs_state)" != OFF ]; then
      cur_ts=$(awk -F'|' '{print $1}' "$STATE" 2>/dev/null)
      case "$cur_ts" in ''|*[!0-9]*) cur_ts=$(date +%s) ;; esac
      now=$(date +%s)
      if [ $((now - cur_ts)) -ge "${VPN_SHARE_IDLE_TEARDOWN:-120}" ]; then
        vs_remove; rm -f "$STATE"
        vs_log "· VPN down for ${VPN_SHARE_IDLE_TEARDOWN}s, withdrawing sharing (clients fall back to cellular)"
      fi
    fi
    return 0
  fi

  tbl=$(vs_table "$tun")
  [ -z "$tbl" ] && { vs_log "· $tun table not ready yet, retrying next round"; return 0; }
  tblid=$(vs_tblid "$tbl") || tblid="$tbl"

  # 快速路径也要比较 DNS 与 LAN 网段：VPN 重连可能换 DNS，热点/USB 重建
  # 可能换网段；只比较 tun/table/config 会留下指向旧 DNS/旧网段的规则。
  newdns=$(vs_dns "$tun")
  newlans=""
  for i in $ifcs; do
    for n in $(vs_lans "$i"); do newlans="$newlans $n"; done
  done
  newlans=$(vs_lans_norm "$newlans")

  st=$(vs_state)
  if [ "$st" = ON ] && [ -f "$STATE" ]; then
    IFS='|' read -r cur_ts cur_tun cur_tbl cur_tblid cur_dns cur_ifc cur_cfg cur_lans < "$STATE"
    if [ "$cur_tun" = "$tun" ] && [ "$cur_ifc" = "$ifcs" ] \
       && [ "$cur_tblid" = "$tblid" ] && [ "$cur_cfg" = "$(vs_cfgfp)" ] \
       && [ "$cur_dns" = "$newdns" ] && [ "$cur_lans" = "$newlans" ] \
       && vs_path_ok_all "$ifcs" "$tun"; then
      # 一切正常：只刷新时间戳（不重算 DNS，省一次 dumpsys）
      printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$(date +%s)" "$cur_tun" "$cur_tbl" "$cur_tblid" \
        "$cur_dns" "$cur_ifc" "$cur_cfg" "$cur_lans" > "$STATE.$$" && mv -f "$STATE.$$" "$STATE"
      vs_path_ok_note
      return 0
    fi
    why=""
    [ -z "$cur_cfg" ] && why="$why record format upgrade"   # 旧版 6 列 STATE，忽略字段错位
    [ "$cur_tun" != "$tun" ]     && why="$why iface:${cur_tun:-?}→$tun"
    [ "$cur_ifc" != "$ifcs" ]    && why="$why share ifaces:${cur_ifc:-?}→$ifcs"
    [ "$cur_tblid" != "$tblid" ] && why="$why table:${cur_tblid:-?}→$tblid"
    [ "$cur_cfg" != "$(vs_cfgfp)" ] && why="$why config changed"
    [ "$cur_dns" != "$newdns" ] && why="$why dns:${cur_dns:-off}→${newdns:-off}"
    [ "$cur_lans" != "$newlans" ] && why="$why lans changed"
    if ! vs_path_ok_all "$ifcs" "$tun"; then
      # 只有 tunshare 没接管时才把"路径不对"当成必须重下发的理由：那种情况下
      # 20500 真的指向隧道表，重写它有可能修好。tunshare 接管时 20500 只是直连
      # 兜底，路径不对等于"中转/上游 VPN 自己不在"，重下发只会把客户端断一次。
      if [ -z "$why" ] && { vs_ts_alive || case "$($IP rule 2>/dev/null)" in *"$PREF_TUNSHARE:"*) true;; *) false;; esac; }; then
        vs_path_wait "$tun"
        return 0
      fi
      why="$why path check: not in tunnel"
    fi
    vs_log "· re-applying ($tun table $tbl #$tblid, reason:${why:- state not ON})"
    # 重下发会把规则全删了重建（客户端连接会断一下）。同一状态每 10 分钟反复重下发
    # ≥5 次，多半是状态比较写错了（2026-12-15 的 lans 顺序 bug 就是这样每 30 秒
    # 一次、连续 50 次）。记一笔并 ⚠ 一次，别让它静默循环。
    rpf=/data/local/tmp/ah_vpn.reapply
    now_s=$(date +%s)
    printf '%s\n' "$now_s" >> "$rpf" 2>/dev/null
    tail -n 200 "$rpf" > "$rpf.$$" 2>/dev/null && mv -f "$rpf.$$" "$rpf" 2>/dev/null
    recent=$(awk -v n="$now_s" '$1 >= n-600' "$rpf" 2>/dev/null | wc -l)
    lastwarn=$(cat /data/local/tmp/ah_vpn.reapply.warn 2>/dev/null)
    case "$lastwarn" in ''|*[!0-9]*) lastwarn=0 ;; esac
    if [ "$recent" -ge 5 ] && [ $((now_s - lastwarn)) -ge 600 ]; then
      printf '%s' "$now_s" > /data/local/tmp/ah_vpn.reapply.warn 2>/dev/null
      vs_log "⚠ vpn rules re-applied $recent times in 10min (reason:${why:- state not ON}) — stability risk"
    fi
  fi

  # 2026-12-15：只有 LAN 网段 / DNS 目标 / 共享接口增减时走增量更新；
  # 隧道、路由表、配置变了或路径自检不过 → 还是全量重下发。
  inc=0
  case "$why" in
    ''|*"path check"*|*"config changed"*|*"table:"*|*"iface:"*|*"record format upgrade"*|*"state not ON"*) ;;
    *) inc=1 ;;
  esac
  if [ "$inc" = "1" ] && [ "$st" = "ON" ] && [ -f "$STATE" ]; then
    vs_apply_inc || vs_apply
  else
    vs_apply
  fi
  return 0
}

# ---------------- CLI ----------------

vs_status() {
  local st tun tbl ifc ifcs ndoh nc_doh nself dm
  st=$(vs_state)
  ifcs=$(vs_share_ifaces)
  ifc=$(vs_ap_iface)
  tun=$(vs_tun)
  tbl=$([ -n "$tun" ] && vs_table "$tun")

  echo "状态        $st"
  echo "配置        VPN_SHARE=$VPN_SHARE  DNS=$VPN_SHARE_DNS  BLOCK_V6=$VPN_SHARE_BLOCK_V6  USB=$VPN_SHARE_USB"
  dm=$(vs_dns_mode)
  case "$dm" in
    proxy:*) echo "DNS 下发    本机缓存代理 ${dm#proxy:}" ;;
    *)       echo "DNS 下发    直连隧道 DNS（无缓存）" ;;
  esac
  [ -f "$OFF_FLAG" ] && echo "临时关闭    是（vpn on 或重启解除）" || echo "临时关闭    否"
  echo "共享接口    ${ifcs:-未开启}"
  for i in $ifcs; do
    for n in $(vs_lans "$i"); do echo "  $i 网段   $n"; done
  done
  echo "VPN 接口    ${tun:-未发现}"
  echo "VPN 路由表  ${tbl:-—}"
  if $IP rule 2>/dev/null | awk -v p="$PREF_VPN:" '$1 == p && /lookup (rmnet|ccmni|wwan)/ { found=1 } END { exit !found }'; then
    echo "20500 目标  直连兜底（tunshare 接管；异常时客户端先回蜂窝）"
  fi
  if [ -z "$tun" ] && [ "$st" = ON ]; then
    echo "提示        上游 VPN 未连接：现有规则处于空闲状态，客户端按系统默认路由走；VPN 连上后自动恢复"
  fi
  if [ -f "$STATE" ]; then
    IFS='|' read -r s_ts s_tun s_tbl s_tblid s_dns s_ifc s_cfg s_lans < "$STATE"
    echo "上次下发    $(date -r "$STATE" '+%m-%d %H:%M:%S' 2>/dev/null || echo "$s_ts")  接口=$s_ifc 表=$s_tbl(#${s_tblid:-?}) DNS=${s_dns:-未劫持}"
  fi
  if [ -n "$ifcs" ] && [ -n "$tun" ]; then
    if vs_path_ok_all "$ifcs" "$tun"; then echo "路径自检    通过（共享接口流量确实进 $tun）"
    else echo "路径自检    ✗ 异常：有共享接口的流量没进 $tun（跑一次 vpn on 修）"; fi
  fi
  if [ "$VPN_SHARE_LAN_SELF" = "1" ]; then
    nself=$($IP rule 2>/dev/null | grep -c "^$PREF_LAN_SELF:")
    echo "手机→客户端 ${nself} 条例外（pref $PREF_LAN_SELF，ping/ssh/pcip 可用）"
  fi
  [ "$st" = OFF ] && return 0
  # 注意：iptables -L 里注释显示成 /* autohs-vpn */，不是 --comment
  ndoh=$($IPT -L FORWARD -v -n 2>/dev/null | grep -F "/* $TAG */" | awk '{s+=$1} END {print s+0}')
  nc_doh=$($IPT -S FORWARD 2>/dev/null | grep -cF -- "--comment $TAG")
  if [ "$nc_doh" -gt 0 ]; then
    if [ "$VPN_SHARE_BLOCK_DOH" = "1" ]; then
      echo "DoH 拦截    $nc_doh 条规则，已拒绝 $ndoh 个包（客户端 443 → REJECT）"
    else
      echo "DoH 检测    $nc_doh 条规则，已命中 $ndoh 个包（仅统计）"
      [ "$ndoh" -gt 0 ] && echo "            有 DoH 流量（Windows 的周期性探测也算）—— 若个别站点解析异常，把客户端 DNS 改成 192.168.1.1 或关掉安全 DNS"
    fi
  fi
  if case "$($IPT6 -S FORWARD 2>/dev/null)" in *"--comment $TAG"*) true;; *) false;; esac; then
    echo "IPv6 阻断   已生效（客户端 v6 → REJECT，秒回落 IPv4）"
  elif [ "$VPN_SHARE_BLOCK_V6" = "1" ]; then
    echo "IPv6 阻断   ⚠ 未下发"
  fi
  echo "规则明细"
  $IP rule 2>/dev/null | grep -E "^($PREF_LAN|$PREF_VPN):" | sed 's/^/  /'
  echo "  转发放行 $(vs_tags filter tetherctrl_FORWARD) 条 / 源NAT $(vs_tags nat tetherctrl_nat_POSTROUTING) 条 / DNS劫持 $(vs_tags nat PREROUTING) 条"
  if case "$($IPT6 -S tetherctrl_FORWARD 2>/dev/null)" in *"--comment $TAG"*) true;; *) false;; esac; then
    echo "  IPv6 转发已阻断"
  fi
  [ "$st" = PARTIAL ] && echo "提示: 部分规则丢了（系统重建过 tetherctrl 链），下个轮询周期会自动补，也可手动 vpn on"
  return 0
}

vs_detect() {
  local ifc ifcs tun tbl tblid dns src
  ifc=$(vs_ap_iface)
  ifcs=$(vs_share_ifaces)
  tun=$(vs_tun)
  echo "AP 接口      : ${ifc:-<无>}"
  echo "USB 接口     : $(vs_usb_ifaces | tr '\n' ' ' | sed 's/ $//')"
  echo "共享接口     : ${ifcs:-<无>}（VPN_SHARE_USB=$VPN_SHARE_USB）"
  for ifc in $ifcs; do
    for n in $(vs_lans "$ifc"); do echo "  $ifc 网段 : $n"; done
  done
  echo "VPN 接口     : ${tun:-<未发现>}"
  if [ -n "$tun" ]; then
    tbl=$(vs_table "$tun")
    tblid=$([ -n "$tbl" ] && vs_tblid "$tbl")
    echo "VPN 路由表   : ${tbl:-<无>}${tblid:+ (#$tblid)}"
    dns=$(vs_dns_sysdns "$tun"); src="dumpsys"
    if [ -z "$dns" ]; then dns=$(vs_dns_30 "$tun"); src="/30 推导"; fi
    echo "VPN DNS      : ${dns:-<无>}（${src}）"
    [ -z "$dns" ] && echo "               → 建议在 config.conf 里手动指定 VPN_SHARE_DNS"
    $IP route show table all 2>/dev/null | grep "dev $tun " | head -5 | sed 's/^/  /'
  fi
  echo "当前状态     : $(vs_state)"
  echo "tetherctrl   : FORWARD $([ -n "$($IPT -S tetherctrl_FORWARD 2>/dev/null)" ] && echo 存在 || echo 不存在) / nat POSTROUTING $([ -n "$($IPT -t nat -S tetherctrl_nat_POSTROUTING 2>/dev/null)" ] && echo 存在 || echo 不存在)"
  echo "IPv6 链      : $($IPT6 -S tetherctrl_FORWARD >/dev/null 2>&1 && echo 存在 || echo 不存在)"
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

case "${1:-status}" in
  on)
    rm -f "$OFF_FLAG"
    vs_apply && { echo "状态: $(vs_state)"; } || echo "未下发（见日志 / 用 detect 看环境）"
    ;;
  off)
    vs_lock
    : > "$OFF_FLAG"
    vs_remove; rm -f "$STATE"
    vs_log "· sharing disabled manually (temporary; undo with restart or vpn on)"
    echo "已关闭；自动模式同时被临时禁用，直到 vpn on 或重启"
    ;;
  toggle)
    case "$(vs_state)" in
      ON) : > "$OFF_FLAG"; vs_remove; rm -f "$STATE"; vs_log "· sharing disabled manually (temporary)"; echo "已关闭" ;;
      *)  rm -f "$OFF_FLAG"; vs_apply && echo "状态: $(vs_state)" ;;
    esac
    ;;
  teardown)
    [ "$(vs_state)" = OFF ] && exit 0
    vs_lock
    vs_remove; rm -f "$STATE"; vs_log "· sharing rules cleared"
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
    if vs_apply; then echo "VPN_SHARE_USB=$nv  状态: $(vs_state)"
    else echo "VPN_SHARE_USB=$nv（当前未下发规则，见日志 / ah vpn detect）"; fi
    ;;
  *)
    echo "用法: sh vpnshare.sh on|off|toggle|usb on|off|status|detect|ensure|teardown|log [N]"
    exit 2
    ;;
esac
