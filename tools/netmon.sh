#!/system/bin/sh
# tools/netmon.sh —— 热点流量统计
#
#   L0：每台客户端的上/下行字节 —— 现在统一从 conntrack 计费(bytes=) 求增量，
#       同时覆盖 Wi-Fi 热点（wlan2）和 USB 网络共享（rndis0/usb0/ncm0）。
#   L1：按域名近似统计 —— conntrack 拿到每条流的水量；域名优先取 sing-box
#       的 SNI 嗅探（Clash API 的 connections.host），失败再退回本地 dnsmasq
#       的「域名 → IP」映射。
#
# 为什么 L1 是"近似"：一个 TLS/HTTP2 连接可能承载多个域名，ECH 看不到 SNI，
# CDN 还是共享 IP。所以只承诺"域名排行 + 量级"，不承诺精确。
#
# 数据目录 /data/local/tmp/ah_net/
#   cli-ip-<day>.tsv ip<TAB>tx<TAB>rx        当天每个客户端 IP 的增量
#   ip-<day>.tsv     ip<TAB>tx<TAB>rx         当天每个对端 IP 的增量
#   macs.tsv         ip<TAB>mac              客户端 IP → MAC（neigh / DHCP 租约）
#   dns.tsv          ip<TAB>domain            域名 → IP（DNS 代理，全量）
#   sb-hosts.tsv     ip<TAB>domain            sing-box SNI 嗅探到的 域名 → IP
#   ct.state         key tx rx                上次见到的 conntrack 字节
#   dns.log          dnsmasq 的 stderr（查询/应答日志）
#   dns.off          已经解析到第几行
#   dns.pid / dns.up 代理进程与当前上游
#
# 用法：
#   netmon.sh tick            守护每轮调用（幂等，增量累加）
#   netmon.sh report [天数]   给 WebUI 用（默认 1 天）
#   netmon.sh dns on|off      手动开关域名统计的代理
#   netmon.sh status          一眼看状态
#   netmon.sh reset           清空统计（不删 dns.tsv）
MODDIR=$(cd "${0%/*}/.." && pwd)
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null

: "${NETMON:=1}"
: "${NETMON_DNS:=1}"
: "${NETMON_ACCT:=1}"
: "${NETMON_KEEP_DAYS:=30}"
: "${NETMON_DNS_PORT:=5353}"
: "${NETMON_SNIFF:=1}"          # 1 = 用 sing-box Clash API 的 SNI 补域名
: "${NETMON_CLASH:=127.0.0.1:9090}"
: "${VPN_SHARE_DNS_CN:=223.5.5.5}"  # 国内域名用这个 DNS（走蜂窝）

DIR=/data/local/tmp/ah_net
ACCT=/proc/sys/net/netfilter/nf_conntrack_acct
DNSFIFO="$DIR/dns.fifo"
DNSLOG="$DIR/dns.log"
DNSPID="$DIR/dns.pid"
DNSOFF="$DIR/dns.off"
DNSUP="$DIR/dns.up"
DNSADDR="$DIR/dns.addr"
DNSSPLIT="$DIR/dns.split"
DNSSTART="$DIR/dns.start"

# 原子写小文件（先写 .$$ 再 mv）：读方 cat 不会看到被截断的空文件。
# 2026-12-15 审计：这些 DNS 状态文件原先直接 echo > file，读写撞上可能读成空值。
_aw() {
  local _f="$1"; shift
  printf '%s\n' "$*" > "$_f.$$" 2>/dev/null && mv -f "$_f.$$" "$_f" 2>/dev/null
}
VPNSTATE=/data/local/tmp/auto_hotspot.vpn
LOG=/data/local/tmp/auto_hotspot.log

mkdir -p "$DIR" 2>/dev/null
log() { echo "[$(date '+%m-%d %H:%M:%S')] [net] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
# USB 网络共享网卡；用 IFF_UP 标志判断（Android 的 rndis0 常见 state UNKNOWN）
usb_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] && case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}
# DNS 代理优先挂 AP；AP 不在时挂第一个有 IPv4 的 USB 共享接口。
dns_iface() {
  local i
  i=$(ap_iface); [ -n "$i" ] && { echo "$i"; return 0; }
  for i in $(usb_ifaces); do echo "$i"; return 0; done
  return 1
}
share_ifaces() {
  local list="" i a
  a=$(ap_iface); [ -n "$a" ] && list="$a"
  if [ "${VPN_SHARE_USB:-1}" = "1" ]; then
    for i in $(usb_ifaces); do
      case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
    done
  fi
  echo $list
}
# 优先用配置里的固定别名（192.168.1.1）—— 接口上还有运营商 DHCP 的地址，
# 拿错了网段，conntrack 里一条都匹配不上
ap_addr() {
  local ifc="$1" want="${PHONE_ALIAS_IP:-192.168.1.1}" a addrs
  addrs=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
  for a in $addrs; do [ "$a" = "$want" ] && { echo "$a"; return 0; }; done
  echo "$addrs" | head -1
}
subnet_of() {  # 192.168.1.1 → 192.168.1.
  echo "$1" | awk -F. '{print $1"."$2"."$3"."}'
}
# 所有共享接口的「客户端网段」前缀（排除固定别名网段）
# 所有共享接口的「客户端网段」前缀（含固定别名网段：电脑可能就配在别名网段上）
client_prefixes() {
  local i a addrs
  for i in $(share_ifaces); do
    addrs=$(ip -4 addr show dev "$i" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
    for a in $addrs; do subnet_of "$a"; done
  done | sort -u
}
# 手机自己在共享接口上的地址：这些源地址不是客户端，必须排除
self_addrs() {
  local i
  for i in $(share_ifaces); do
    ip -4 addr show dev "$i" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}'
  done | sort -u
}

# ---------------------------------------------------------------- 客户端 IP → MAC
# 统计口径已经统一成 conntrack（不再用 iw station dump），客户端身份靠 ARP / DHCP
# 租约还原；USB 网卡每次连接会随机 MAC，所以同一天可能出现多行，胜在不再漏计。
tick_macs() {
  local i
  {
    for i in $(share_ifaces); do
      ip neigh show dev "$i" 2>/dev/null \
        | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 ~ /^[0-9a-fA-F:]+$/ {print $1 "\t" tolower($3)}'
    done
    cat /data/misc/dhcp/dnsmasq.leases 2>/dev/null \
      | awk 'NF >= 3 && $2 ~ /^[0-9a-fA-F:]+$/ && $3 ~ /^[0-9.]+$/ {print $3 "\t" tolower($2)}'
  } | awk -F'\t' 'NF == 2 && $1 != "" && $2 ~ /:/ {m[$1] = $2} END {for (i in m) print i "\t" m[i]}' \
      > "$DIR/macs.tsv"
}

# conntrack 默认不记 packets/bytes，L0/L1 的 ip-<day>.tsv 就永远是空的。
# 这里按 NETMON_ACCT 打开它：只写 1、从不写 0（重启后内核自己恢复 ROM 默认），
# 不替别的工具做决定；写不进去（SELinux）只告警一次。
acct_ensure() {
  [ "$NETMON" = "1" ] && [ "$NETMON_ACCT" = "1" ] || return 0
  [ -r "$ACCT" ] || return 0
  [ "$(cat "$ACCT" 2>/dev/null)" = "1" ] && { rm -f "$DIR/acct.warn" 2>/dev/null; return 0; }
  if echo 1 > "$ACCT" 2>/dev/null; then
    rm -f "$DIR/acct.warn" 2>/dev/null
    log "nf_conntrack_acct enabled (per-flow bytes for domain ranking)"
  elif [ ! -f "$DIR/acct.warn" ]; then
    echo 1 > "$DIR/acct.warn" 2>/dev/null
    log "⚠ cannot enable nf_conntrack_acct (permission/SELinux), domain ranking will lack bytes"
  fi
  return 0
}

# ---------------------------------------------------------------- L1：按 IP 计流
tick_flows() {
  local nets self day alias
  nets=$(client_prefixes | tr '\n' ' ')
  self=$(self_addrs | tr '\n' ' ')
  [ -z "$nets" ] && return 0
  day=$(date +%Y-%m-%d)
  alias=${PHONE_ALIAS_IP:-192.168.1.1}
  [ -r /proc/net/nf_conntrack ] || return 0
  awk -v ST="$DIR/ct.state" -v DAY="$DIR/ip-$day.tsv" -v CLI="$DIR/cli-ip-$day.tsv" \
      -v NETS="$nets" -v SELF="$self" -v ALIAS="$alias" -v KEEP=40 '
    BEGIN {
      nn = split(NETS, NETA, " ")
      ns = split(SELF, SELF_A, " ")
      while ((getline l < ST) > 0) { split(l, a, " "); last_t[a[1]] = a[2]; last_r[a[1]] = a[3]; last_a[a[1]] = a[4] + 0; nstate++ }
      close(ST)
      while ((getline l < DAY) > 0) { split(l, a, "\t"); dtx[a[1]] = a[2]; drx[a[1]] = a[3] }
      close(DAY)
      while ((getline l < CLI) > 0) { split(l, a, "\t"); ctx[a[1]] = a[2]; crx[a[1]] = a[3] }
      close(CLI)
    }
    function in_net(ip,   j) {
      for (j = 1; j <= nn; j++) if (NETA[j] != "" && index(ip, NETA[j]) == 1) return 1
      return 0
    }
    function is_self(ip,   j) {
      for (j = 1; j <= ns; j++) if (SELF_A[j] == ip) return 1
      return 0
    }
    function private(ip) {
      return ip ~ /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/
    }
    /bytes=/ {
      n = 0; delete f
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^src=/)   { n++; f[n, "src"] = substr($i, 5) }
        if ($i ~ /^sport=/) f[n, "sp"]  = substr($i, 7)
        if ($i ~ /^dst=/)   f[n, "dst"] = substr($i, 5)
        if ($i ~ /^dport=/) f[n, "dp"]  = substr($i, 7)
        if ($i ~ /^bytes=/) f[n, "b"]   = substr($i, 7) + 0
      }
      if (n < 2) next
      src = f[1, "src"]
      if (!in_net(src)) next                       # 只算共享网段里的源
      if (is_self(src)) next                       # 手机自己的地址不是客户端
      peer = f[1, "dst"]
      # 本地/私网对端不是域名流量：别把手机自己或客户端互访算进「其它」
      if (peer == ALIAS || private(peer) || in_net(peer)) next
      key = $3 ":" src ":" f[1, "sp"] "-" peer ":" f[1, "dp"]
      ob = f[1, "b"]; rb = f[2, "b"]
      dt = 0; dr = 0
      if (key in last_t) {
        if (ob >= last_t[key] && rb >= last_r[key]) { dt = ob - last_t[key]; dr = rb - last_r[key] }
        else { dt = ob; dr = rb }                  # conntrack 重建 → 计数归零，按新流算
      } else if (nstate > 0) {
        # 状态文件已有内容，这条流是两轮之间新建的：整段都发生在本轮区间内，
        # 必须全量计入；否则「下载完就关」的短连接会被首见基线吞掉。
        dt = ob; dr = rb
      }
      # 状态文件为空 = netmon 首次启动/被清空：只落基线，避免把历史流量重算一遍
      cur_t[key] = ob; cur_r[key] = rb; seen[key] = 1
      dtx[peer] += dt; drx[peer] += dr
      ctx[src] += dt;  crx[src] += dr
    }
    END {
      printf "" > ST
      for (k in cur_t) printf "%s %s %s 0\n", k, cur_t[k], cur_r[k] > ST
      for (k in last_t) if (!(k in seen)) { ag = last_a[k] + 1; if (ag <= KEEP) printf "%s %s %s %d\n", k, last_t[k], last_r[k], ag > ST }
      close(ST)
      printf "" > DAY
      for (p in dtx) printf "%s\t%s\t%s\n", p, dtx[p], drx[p] > DAY
      close(DAY)
      printf "" > CLI
      for (p in ctx) printf "%s\t%s\t%s\n", p, ctx[p], crx[p] > CLI
      close(CLI)
    }' /proc/net/nf_conntrack 2>/dev/null
}

# ---------------------------------------------------------------- L1：DNS 代理
dns_upstream() {
  # tunshare 判定 VPN 数据面异常时会写这个标记；此时 DNS 必须走蜂窝兜底，
  # 不能再把客户端查询送进已经死掉的 VPN DNS。
  if [ -f /data/local/tmp/tunshare.failopen ]; then
    local fb="${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}"
    echo "$fb" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || fb=223.5.5.5
    echo "$fb"
    return 0
  fi
  # VPN 共享开着时，DNS 要跟着进隧道，否则会泄漏到蜂窝上游
  # 格式：ts|tun|tbl|tblid|dns|ifc|cfg|nets —— DNS 在第 5 个字段，
  # 第 4 个是路由表号（1068 之类），拿错会把 dnsmasq 指到不存在的服务器
  [ -f "$VPNSTATE" ] || { echo 127.0.0.1; return 0; }
  local d
  d=$(cut -d'|' -f5 "$VPNSTATE" 2>/dev/null | tr -d ' \r\t')
  case "$d" in
    # 状态文件里没给隧道 DNS → 退回系统解析器（走默认网络，属于已知泄漏面）
    ''|auto|off|none) echo 127.0.0.1; return 0 ;;
  esac
  # 有值就必须是合法 IPv4。写坏了宁可不代理，也不能把客户端指到不存在的服务器
  echo "$d" | awk -F. 'NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i + 0 > 255) exit 1 }' || return 1
  echo "$d"
}


# 找我们自己的 dnsmasq：用「端口 + 监听地址」两个相邻参数精确匹配，
# 再把 /proc/<pid>/cmdline 的 argv[0] 复核一遍 —— pgrep -f 会连调用它的
# shell（命令行里带着同样的字符串）一起命中，直接 kill 会杀掉自己
dns_procs() {
  local p cmd
  command -v pgrep >/dev/null 2>&1 || return 0
  for p in $(pgrep -f -- "--port=${NETMON_DNS_PORT} --listen-address=" 2>/dev/null); do
    cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$cmd" in
      */dnsmasq*"--port=${NETMON_DNS_PORT}"*) echo "$p" ;;
    esac
  done
}

# 按「目标端口」认规则，不依赖当前有没有 wlan2 —— 这正是以前删不掉的原因
dns_rules() {
  # 只认「自己插的、无 -m comment 的」规则。vpnshare 的 DNAT 都带
  # `-m comment --comment autohs-vpn`，共用同一个 5353 —— 不能把它一起删掉，
  # 否则 netmon dns off 会把 VPN 共享的 DNS 劫持规则误删（客户端 DNS 黑洞）。
  iptables -t nat -S PREROUTING 2>/dev/null \
    | grep -E -- "^-A PREROUTING .*--dport 53 .*-j DNAT --to-destination [^ ]+:${NETMON_DNS_PORT}$" \
    | grep -v -- '--comment'
}

dns_flush_rules() {
  local l
  dns_rules | while read -r l; do
    # -A PREROUTING ... → -D PREROUTING ...
    iptables -t nat -D PREROUTING ${l#-A PREROUTING } 2>/dev/null
  done
}

# pid 活着 ≠ 代理活着：/data/local/tmp 跨重启保留，dns.pid 里的号可能已被
# 系统重用给别的进程（实测重启后 9685 变成了 com.oplus.pantanal.ums）。
# 光 kill -0 会误判成「代理还在跑」，于是永远不启动 dnsmasq，而 vpnshare 还
# 把客户端 DNS DNAT 到这个没人监听的端口 —— 表现就是「热点能连，但没有网」。
# 用 /proc/<pid>/cmdline 核对它确实是我们的 dnsmasq（root 能读别人的 cmdline）。
dns_alive() {
  local p cmd
  [ -f "$DNSPID" ] || return 1
  p=$(cat "$DNSPID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *dnsmasq*"--port=$NETMON_DNS_PORT"*) ;; *) return 1 ;; esac
  # 进程活着不等于在监听：dnsmasq 可能卡在 bind/初始化。
  if command -v ss >/dev/null 2>&1; then
case "$(ss -lun 2>/dev/null)" in *":$NETMON_DNS_PORT "*) true;; *) false;; esac
  else
    port_hex=$(printf '%04X' "$NETMON_DNS_PORT")
    grep -qi ":$port_hex " /proc/net/udp 2>/dev/null
  fi
}

dns_stop() {
  local p killed=0
  if [ -f "$DNSPID" ]; then
    p=$(cat "$DNSPID" 2>/dev/null)
    [ -n "$p" ] && kill "$p" 2>/dev/null && killed=1
    rm -f "$DNSPID"
  fi
  # pid 文件丢了 / 进程换了 pid，也要能收尸（按端口+监听地址认，不依赖接口名）
  for p in $(dns_procs); do
    kill "$p" 2>/dev/null && killed=1
  done
  dns_flush_rules
  rm -f "$DNSFIFO" "$DNSUP" "$DNSADDR" "$DNSSPLIT"
  [ "$killed" = "1" ] && log "dns proxy stopped"
  return 0
}


# 起一台 dnsmasq（stdin 用「写端常开但没数据」的 FIFO，避免 100% CPU 空转）。
# dnsmasq 2.51 前台模式会把 stdin 放进 select 集：/dev/null 会立刻 EOF→空转。
# 国内域名的 dnsmasq 分流参数。SPLIT_DIRECT + 内置 cn-domains.txt。
dns_split_domains() {
  local f="${SPLIT_CN_LIST_FILE:-$MODDIR/conf/cn-domains.txt}"
  {
    printf '%s\n' "$SPLIT_DIRECT" | tr ',' '\n'
    [ "${SPLIT_CN_LIST:-1}" = "1" ] && [ -f "$f" ] && grep -vE '^[[:space:]]*(#|$)' "$f"
  } | tr 'A-Z' 'a-z' | tr -d ' \r\t' \
    | sed 's/^\*\.//; s/^\.//' \
    | grep -E '^[a-z0-9][a-z0-9.-]*$' | sort -u
}
dns_split_args() {
  local d
  for d in $(dns_split_domains); do
    printf -- '--server=/%s/%s#53 ' "$d" "${VPN_SHARE_DNS_CN:-223.5.5.5}"
  done
}
dns_split_sig() {
  local f="${SPLIT_CN_LIST_FILE:-$MODDIR/conf/cn-domains.txt}"
  printf '%s|%s|%s' "$SPLIT_DIRECT" "${SPLIT_CN_LIST:-1}" "$(stat -c '%Y:%s' "$f" 2>/dev/null)"
}

dns_spawn() { # $1=listen addr  $2=upstream
  : > "$DNSLOG"
  _aw "$DNSOFF" 0
  [ -p "$DNSFIFO" ] || { rm -f "$DNSFIFO"; mkfifo "$DNSFIFO" 2>/dev/null; }
  chmod 600 "$DNSFIFO" 2>/dev/null
  # 国内域名单独走国内 DNS：Astrill 的 DNS 会把 deepseek 等解析到
  # 代理侧地址，随后 cn 直连就会超时。dnsmasq 的 /domain/server 规则
  # 只覆盖匹配后缀，其余仍走隧道 DNS。
  local split_args
  split_args=$(dns_split_args)
  # 注意：2.51 的 --no-daemon 不写 pid-file，得自己记 $!
  /system/bin/dnsmasq --no-daemon --port="$NETMON_DNS_PORT" \
      --listen-address="$1" --bind-interfaces --no-resolv \
      --server="$2#53" $split_args --cache-size=1000 --log-queries --user=root \
      0<>"$DNSFIFO" >> "$DNSLOG" 2>&1 &
  _aw "$DNSPID" "$!"
  _aw "$DNSSTART" "$(date +%s)"
}

# 1 秒内 CPU 涨超过 ~50 tick 视为空转（100Hz 时钟，50 tick ≈ 半核）
dns_spinning() {
  local p a b
  p=$(cat "$DNSPID" 2>/dev/null); [ -n "$p" ] || return 1
  a=$(awk '{print $14+$15}' "/proc/$p/stat" 2>/dev/null); [ -n "$a" ] || return 1
  sleep 1
  b=$(awk '{print $14+$15}' "/proc/$p/stat" 2>/dev/null); [ -n "$b" ] || return 1
  [ $((b - a)) -gt 50 ]
}

# 启动宽限期：dnsmasq 一启动要解析 200+ 条 --server 规则，正好撞上客户端重连的
# 查询风暴，第一秒 CPU 能冲到 100+ ticks（2026-12-15 实测开热点 5/5 次被误判，
# 白重启一次丢 3~5 秒 DNS）。刚起不满 15 秒一律不算空转。
dns_in_grace() {
  local st now
  st=$(cat "$DNSSTART" 2>/dev/null)
  case "$st" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - st)) -lt "${DNS_GRACE:-15}" ]
}

# 运行中空转自愈：dns_spawn 起完只查一次，个别情况下跑了很久才开始空转
# （历史坑）。每轮 tick 采样 2 秒，>120 tick（≈ 60 tick/s）就重启代理。
# 宽限期内的尖峰不算（见 dns_in_grace）。
dns_watchdog() {
  local p a b
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || return 0
  dns_alive || return 0
  dns_in_grace && return 0
  p=$(cat "$DNSPID" 2>/dev/null); [ -n "$p" ] || return 0
  a=$(awk '{print $14+$15}' "/proc/$p/stat" 2>/dev/null); [ -n "$a" ] || return 0
  sleep 2
  b=$(awk '{print $14+$15}' "/proc/$p/stat" 2>/dev/null); [ -n "$b" ] || return 0
  [ $((b - a)) -gt 120 ] || return 0
  log "dns proxy spinning ($((b - a)) ticks/2s), restarting"
  dns_stop
  dns_start
}

dns_start() {
  local ifc addr up want bad
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || { dns_stop; return 0; }
  # 注意：**不能**因为没有 VPN 就撤掉代理。Android 的 dns_tether 只监听
  # 127.0.0.1 和 AP 的主地址（每次热点重启都会变的 10.x/172.x），**不监听**
  # 模块自己加的固定别名 192.168.1.1。客户端只要拿的是别名网段（静态 IP，
  # 或热点重启后没续租的旧 DHCP 地址），它的 DNS 就只能由这个代理应答；
  # 撤掉代理 = 这些客户端 DNS 直接超时（2026-12-06 23:07 实测）。
  # 没有 VPN 时代理的上游是 127.0.0.1（dns_tether），不经过隧道但照常解析。
  ifc=$(dns_iface)
  if [ -z "$ifc" ]; then dns_stop; return 0; fi   # 没有共享接口：顺手清理
  addr=$(ap_addr "$ifc")
  if [ -z "$addr" ]; then dns_stop; return 0; fi
  if ! up=$(dns_upstream); then
    # 状态文件写坏了：宁可不代理，也不能把客户端指到不存在的服务器。日志去重
    bad=$(cut -d'|' -f5 "$VPNSTATE" 2>/dev/null)
    if [ "$bad" != "$(cat "$DIR/dns.err" 2>/dev/null)" ]; then
      log "dns proxy skipped: bad dns field in $VPNSTATE (dns=[$bad])"
    fi
    echo "$bad" > "$DIR/dns.err"
    dns_stop
    return 0
  fi
  rm -f "$DIR/dns.err"
  [ -f "$DNSUP" ] && want=$(cat "$DNSUP")
  oldaddr=$(cat "$DNSADDR" 2>/dev/null)
  split_sig=$(dns_split_sig)
  oldsplit=$(cat "$DNSSPLIT" 2>/dev/null)
  # 上游、热点地址、国内域名分流表任一变化都要重启。
  if dns_alive; then
    [ "$want" = "$up" ] && [ "$oldaddr" = "$addr" ] && [ "$oldsplit" = "$split_sig" ] && return 0
    kill "$(cat "$DNSPID")" 2>/dev/null
    sleep 1
  fi
  # 没有认领的 5353 进程（例如 stabilityd 的直补实例）也要收掉，
  # 否则两个 dnsmasq 会同时 bind 5353，查询随机命中错误的 resolver。
  for p in $(dns_procs); do kill "$p" 2>/dev/null; done
  rm -f "$DNSPID"
  [ -x /system/bin/dnsmasq ] || { dns_stop; return 0; }
  dns_spawn "$addr" "$up"; sleep 1
  # 起不来就别插规则：规则在而代理死 = 热点里所有客户端 DNS 全挂
  if ! dns_alive; then
    log "dns proxy failed to start (upstream $up), no rules installed"
    rm -f "$DNSPID" "$DNSUP" "$DNSADDR" "$DNSSPLIT"
    dns_flush_rules
    return 0
  fi
  # 自愈：个别情况下 stdin 仍会空转（历史坑）。重建 FIFO 再起一次，别让它一直烧 CPU。
  # 刚起 15 秒内不做这项检查（启动瞬间的 CPU 冲高是正常的，见 dns_in_grace）。
  if ! dns_in_grace && dns_spinning; then
    log "dns proxy spinning on stdin, restarting"
    kill "$(cat "$DNSPID" 2>/dev/null)" 2>/dev/null
    rm -f "$DNSFIFO" "$DNSPID"
    dns_spawn "$addr" "$up"; sleep 1
    if ! dns_alive; then
      log "dns proxy failed to restart (upstream $up), no rules installed"
      rm -f "$DNSPID" "$DNSUP" "$DNSADDR" "$DNSSPLIT"
      dns_flush_rules
      return 0
    fi
  fi
  _aw "$DNSUP" "$up"
  _aw "$DNSADDR" "$addr"
  _aw "$DNSSPLIT" "$split_sig"
  # 先清掉可能残留的（旧接口名 / 旧地址），再插新的
  dns_flush_rules
  iptables -t nat -I PREROUTING 1 -i "$ifc" -p udp --dport 53 \
    -j DNAT --to "$addr:$NETMON_DNS_PORT" 2>/dev/null
  iptables -t nat -I PREROUTING 1 -i "$ifc" -p tcp --dport 53 \
    -j DNAT --to "$addr:$NETMON_DNS_PORT" 2>/dev/null
  log "dns proxy started (port $NETMON_DNS_PORT, upstream $up, ap $ifc/$addr)"
}


# 解析 dnsmasq 日志里新增的「域名 → IP」
tick_dns() {
  local n total size
  # 日志和映射表都要有上限：代理连续跑几天，dnsmasq 的 stderr 会一直长
  if [ -f "$DNSLOG" ]; then
    size=$(wc -c < "$DNSLOG" 2>/dev/null); : "${size:=0}"
    if [ "$size" -gt 4194304 ]; then
      dns_stop; dns_start
      return 0
    fi
  fi
  if [ -f "$DIR/dns.tsv" ]; then
    n=$(wc -l < "$DIR/dns.tsv" 2>/dev/null); : "${n:=0}"
    if [ "$n" -gt 20000 ]; then
      tail -n 10000 "$DIR/dns.tsv" > "$DIR/.dns.tmp" 2>/dev/null && mv -f "$DIR/.dns.tmp" "$DIR/dns.tsv"
    fi
  fi
  [ -f "$DNSLOG" ] || return 0
  n=$(cat "$DNSOFF" 2>/dev/null); : "${n:=0}"
  total=$(wc -l < "$DNSLOG" 2>/dev/null); : "${total:=0}"
  [ "$total" -le "$n" ] && return 0
  tail -n "+$((n + 1))" "$DNSLOG" 2>/dev/null | awk '
    $1 == "dnsmasq:" && ($2 == "reply" || $2 == "cached") && $4 == "is" && $5 ~ /^[0-9a-fA-F.:]+$/ {
      print $5 "\t" $3
    }' >> "$DIR/dns.tsv"
  _aw "$DNSOFF" "$total"
}

# ---------------------------------------------------------------- 域名补全（sing-box）
# Clash API 的 /connections 里每个连接都带 sniff 到的 host + destinationIP。
# 比 DNS 反查更准（客户端用 DoH 时也能覆盖 SNI 仍明文的流量）。
clash_hosts() {
  [ "$NETMON_SNIFF" = "1" ] || return 0
  local host port body tmp
  host=${NETMON_CLASH%:*}; port=${NETMON_CLASH##*:}
  body=$(printf 'GET /connections HTTP/1.0\r\nHost: %s\r\n\r\n' "$host" \
    | { if command -v timeout >/dev/null 2>&1; then timeout 2 nc "$host" "$port"; else nc "$host" "$port"; fi; } 2>/dev/null \
    | head -c 500000)
  [ -n "$body" ] || return 0
  tmp="$DIR/.sb-hosts.new"
  printf '%s' "$body" | tr -d '\r\n' | awk '
    {
      n = split($0, a, "\"id\":\"")
      for (i = 2; i <= n; i++) {
        o = a[i]; h = ""; d = ""
        if (match(o, /"host":"[^"]*"/))          h = substr(o, RSTART + 8,  RLENGTH - 9)
        if (match(o, /"destinationIP":"[^"]*"/)) d = substr(o, RSTART + 17, RLENGTH - 18)
        if (h != "" && d != "") print d "\t" h
      }
    }' > "$tmp" 2>/dev/null
  [ -s "$tmp" ] || { rm -f "$tmp"; return 0; }
  {
    cat "$DIR/sb-hosts.tsv" 2>/dev/null
    cat "$tmp"
  } | awk -F'\t' 'NF == 2 && $1 != "" && $2 != "" {m[$1] = $2} END {for (i in m) print i "\t" m[i]}' \
    | tail -n 20000 > "$DIR/.sb-hosts.all" 2>/dev/null \
    && mv -f "$DIR/.sb-hosts.all" "$DIR/sb-hosts.tsv"
  rm -f "$tmp"
}

# ---------------------------------------------------------------- 报告
# 输出约定：up=客户端发出去的（上行），down=客户端收到的（下行）
report() {
  local day dns sb
  day=$(date +%Y-%m-%d)
  dns="$DIR/dns.tsv";  [ -f "$dns" ] || dns=/dev/null
  sb="$DIR/sb-hosts.tsv"; [ -f "$sb" ] || sb=/dev/null
  echo "#cli"
  if [ -f "$DIR/cli-ip-$day.tsv" ]; then
    awk -F'\t' '
      FNR == NR { mac[$1] = $2; next }
      { m = ($1 in mac) ? mac[$1] : $1; up[m] += $2; down[m] += $3 }
      END { for (m in up) printf "cli|%s|%s|%s\n", m, up[m], down[m] }
    ' "$DIR/macs.tsv" "$DIR/cli-ip-$day.tsv" 2>/dev/null
  fi
  echo "#dom"
  if [ -f "$DIR/ip-$day.tsv" ]; then
    awk -F'\t' '
      FILENAME ~ /dns\.tsv$/ || FILENAME ~ /sb-hosts\.tsv$/ { dom[$1] = $2; next }
      $1 ~ /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/ { next }
      { d = ($1 in dom) ? dom[$1] : "其它"; up[d] += $2; down[d] += $3 }
      END { for (d in up) if (up[d] + down[d] > 0) printf "dom|%s|%s|%s\n", d, up[d], down[d] }
    ' "$dns" "$sb" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -30
  fi
  echo "#sum"
  if [ -f "$DIR/cli-ip-$day.tsv" ]; then
    awk -F'\t' '
      { up += $2; down += $3 }
      END { printf "sum|%d|%d\n", up, down }
    ' "$DIR/cli-ip-$day.tsv"
  elif [ -f "$DIR/ip-$day.tsv" ]; then
    awk -F'\t' '
      { up += $2; down += $3 }
      END { printf "sum|%d|%d\n", up, down }
    ' "$DIR/ip-$day.tsv"
  fi
}

prune() {
  # 只保留最近 N 天
  [ -d "$DIR" ] || return 0
  find "$DIR" -name '*.tsv' -mtime +"$NETMON_KEEP_DAYS" -delete 2>/dev/null
}

dns_status() {
  local n
  n=$(dns_rules 2>/dev/null | wc -l); : "${n:=0}"
  if dns_alive; then
    echo "DNS 代理 运行中 pid=$(cat "$DNSPID") 上游=$(cat "$DNSUP" 2>/dev/null) 规则=${n} 条"
  else
    echo "DNS 代理 未运行 规则=${n} 条"
  fi
}


# 明细钻取：某域名解析到的 IP / 「其它」里未映射的公网 IP，各自 up/down
detail() {
  local day kind arg dns sb
  day=$(date +%Y-%m-%d)
  kind="${1:-}"; arg="${2:-}"
  [ -f "$DIR/ip-$day.tsv" ] || return 0
  dns="$DIR/dns.tsv";      [ -f "$dns" ] || dns=/dev/null
  sb="$DIR/sb-hosts.tsv";  [ -f "$sb" ] || sb=/dev/null
  case "$kind" in
    dom)
      awk -F'\t' -v want="$arg" '
        FILENAME ~ /dns\.tsv$/ || FILENAME ~ /sb-hosts\.tsv$/ { dom[$1] = $2; next }
        { if (($1 in dom) && dom[$1] == want) printf "ip|%s|%s|%s\n", $1, $2, $3 }
      ' "$dns" "$sb" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -50
      ;;
    other)
      awk -F'\t' '
        FILENAME ~ /dns\.tsv$/ || FILENAME ~ /sb-hosts\.tsv$/ { known[$1] = 1; next }
        $1 ~ /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/ { next }
        !($1 in known) { printf "ip|%s|%s|%s\n", $1, $2, $3 }
      ' "$dns" "$sb" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -50
      ;;
  esac
}

case "${1:-tick}" in
  tick)
    [ "$NETMON" = "1" ] || exit 0
    dns_start
    acct_ensure
    tick_macs
    tick_flows
    clash_hosts
    tick_dns
    dns_watchdog
    prune
    ;;
  report)  shift; report "${1:-1}" ;;
  dns)
    case "${2:-status}" in
      on)  NETMON_DNS=1 NETMON_FORCE=1; dns_start; echo "dns proxy: $(cat "$DNSPID" 2>/dev/null)" ;;
      off)
        # 热点还在时别手动停：Android 的 dns_tether 不监听模块别名 192.168.1.1，
        # 别名网段客户端（电脑）的 DNS 只能由这个代理应答，停了就超时。
        if [ -n "$(ap_iface)" ] && [ "${NETMON_FORCE_STOP:-0}" != "1" ]; then
          echo "refused: AP is up; DNS proxy is the only resolver for alias-subnet clients"
          echo "        (set NETMON_FORCE_STOP=1 to force)"
        else
          dns_stop; echo "dns proxy stopped"
        fi ;;
      *)   dns_status ;;
    esac ;;
  acct)
    case "${2:-status}" in
      on)  echo 1 > "$ACCT" 2>/dev/null ;;
      off) echo 0 > "$ACCT" 2>/dev/null ;;
    esac
    echo "nf_conntrack_acct=$(cat "$ACCT" 2>/dev/null || echo '?')"
    ;;
  status)
    echo "开关      NETMON=$NETMON DNS=$NETMON_DNS SNIFF=$NETMON_SNIFF 保留 ${NETMON_KEEP_DAYS} 天"
    if [ "$(cat "$ACCT" 2>/dev/null)" = "1" ]; then
      echo "按流计费  nf_conntrack_acct=1"
    else
      echo "按流计费  nf_conntrack_acct=$(cat "$ACCT" 2>/dev/null)（NETMON_ACCT=$NETMON_ACCT，统计会没有字节）"
    fi
    echo "数据目录  $DIR"
    echo "客户端    $(wc -l < "$DIR/cli-ip-$(date +%Y-%m-%d).tsv" 2>/dev/null || echo 0) 个 IP"
    echo "流        $(wc -l < "$DIR/ip-$(date +%Y-%m-%d).tsv" 2>/dev/null || echo 0) 个对端 IP"
    echo "域名映射  $(cat "$DIR/dns.tsv" "$DIR/sb-hosts.tsv" 2>/dev/null | cut -f2 | sort -u | wc -l) 个域名（含 SNI）"
    dns_status ;;
  detail)  shift; detail "$@" ;;
  reset) rm -f "$DIR"/*.tsv "$DIR"/state "$DIR"/ct.state; echo "已清空" ;;
  *) echo "用法: netmon.sh tick|report [天]|dns on|off|status|acct on|off|status|reset" >&2; exit 2 ;;
esac
