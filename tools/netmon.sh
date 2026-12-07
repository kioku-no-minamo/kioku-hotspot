#!/system/bin/sh
# tools/netmon.sh —— 热点流量统计
#
#   L0：每台客户端的上/下行字节（iw station dump 的累计计数，按天求增量）
#   L1：按域名近似统计 —— conntrack 计费(bytes=) 拿到每条流的水量，
#       本地 dnsmasq 记下「域名 → IP」，报告时把 IP 的水量归到域名上。
#
# 为什么 L1 是"近似"：一个 TLS/HTTP2 连接可能承载多个域名，QUIC 和 ECH
# 也看不到 SNI，CDN 还是共享 IP。所以只承诺"域名排行 + 量级"，不承诺精确。
#
# 数据目录 /data/local/tmp/ah_net/
#   <day>.tsv        mac<TAB>rx<TAB>tx        当天每个客户端的增量
#   ip-<day>.tsv     ip<TAB>tx<TAB>rx         当天每个对端 IP 的增量
#   dns.tsv          ip<TAB>domain            域名 → IP（全量，去重）
#   state            mac rx tx                上次见到的累计值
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

DIR=/data/local/tmp/ah_net
ACCT=/proc/sys/net/netfilter/nf_conntrack_acct
DNSFIFO="$DIR/dns.fifo"
DNSLOG="$DIR/dns.log"
DNSPID="$DIR/dns.pid"
DNSOFF="$DIR/dns.off"
DNSUP="$DIR/dns.up"
VPNSTATE=/data/local/tmp/auto_hotspot.vpn
LOG=/data/local/tmp/auto_hotspot.log

mkdir -p "$DIR" 2>/dev/null
log() { echo "[$(date '+%m-%d %H:%M:%S')] [net] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' | head -1 | cut -d: -f2 | tr -d ' '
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

# ---------------------------------------------------------------- L0：客户端
tick_clients() {
  local ifc day
  ifc=$(ap_iface); [ -z "$ifc" ] && return 0
  day=$(date +%Y-%m-%d)
  iw dev "$ifc" station dump 2>/dev/null | awk \
      -v ST="$DIR/state" -v DAY="$DIR/$day.tsv" '
    function out(mac, rx, tx,   drx, dtx) {
      if (!(mac in last_rx)) { drx = rx; dtx = tx }
      else if (rx >= last_rx[mac] && tx >= last_tx[mac]) { drx = rx - last_rx[mac]; dtx = tx - last_tx[mac] }
      else { drx = rx; dtx = tx }                  # 断开重连 → 计数归零
      day_rx[mac] += drx; day_tx[mac] += dtx
      cur_rx[mac] = rx; cur_tx[mac] = tx
    }
    BEGIN {
      while ((getline l < ST) > 0) { split(l, a, " "); last_rx[a[1]] = a[2]; last_tx[a[1]] = a[3] }
      close(ST)
      while ((getline l < DAY) > 0) { split(l, a, "\t"); day_rx[a[1]] = a[2]; day_tx[a[1]] = a[3] }
      close(DAY)
    }
    /^Station/ { mac = $2; rx = ""; tx = "" }
    /rx bytes:/ { rx = $3 + 0 }
    /tx bytes:/ { tx = $3 + 0; if (mac != "" && rx != "") out(mac, rx, tx); mac = "" }
    END {
      printf "" > ST
      for (m in cur_rx) printf "%s %s %s\n", m, cur_rx[m], cur_tx[m] > ST
      close(ST)
      printf "" > DAY
      for (m in day_rx) printf "%s\t%s\t%s\n", m, day_rx[m], day_tx[m] > DAY
      close(DAY)
    }'
}

# conntrack 默认不记 packets/bytes，L1 的 ip-<day>.tsv 就永远是空的。
# 这里按 NETMON_ACCT 打开它：只写 1、从不写 0（重启后内核自己恢复 ROM 默认），
# 不替别的工具做决定；写不进去（SELinux）只告警一次，L0 不受影响。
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
  local ifc addrs alias addr pre day
  ifc=$(ap_iface); [ -z "$ifc" ] && return 0
  # 客户端网段 ≠ 别名网段：ap_addr() 会优先返回别名 192.168.1.1，
  # 但 DHCP 发给客户端的是 ROM tethering 的 172.x/192.x。这里挑「非别名」那个，
  # 否则只认别名网段 → 客户端流量全漏、手机侧流量反被算成「其它」。
  addrs=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{split($2,p,"/"); print p[1]}')
  alias=${PHONE_ALIAS_IP:-192.168.1.1}
  addr=""
  for a in $addrs; do [ "$a" != "$alias" ] && { addr=$a; break; }; done
  [ -z "$addr" ] && addr=$(echo "$addrs" | head -1)
  [ -z "$addr" ] && return 0
  pre=$(subnet_of "$addr")
  day=$(date +%Y-%m-%d)
  [ -r /proc/net/nf_conntrack ] || return 0
  awk -v ST="$DIR/ct.state" -v DAY="$DIR/ip-$day.tsv" -v PRE="$pre" \
      -v AIP="$addr" -v ALIAS="$alias" -v KEEP=40 '
    BEGIN {
      while ((getline l < ST) > 0) { split(l, a, " "); last_t[a[1]] = a[2]; last_r[a[1]] = a[3]; last_a[a[1]] = a[4] + 0 }
      close(ST)
      while ((getline l < DAY) > 0) { split(l, a, "\t"); dtx[a[1]] = a[2]; drx[a[1]] = a[3] }
      close(DAY)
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
      if (index(f[1, "src"], PRE) != 1) next          # 只算热点客户端发起的
      peer = f[1, "dst"]
      # 本地/私网对端不是域名流量：别把手机自己（别名、AP 地址）或客户端互访
      # 算进「其它」，否则一个错网段就能把榜刷成几十 GB
      if (peer == AIP || peer == ALIAS || index(peer, PRE) == 1) next
      key = $3 ":" f[1, "src"] ":" f[1, "sp"] "-" f[1, "dst"] ":" f[1, "dp"]
      ob = f[1, "b"]; rb = f[2, "b"]
      dt = 0; dr = 0
      if (key in last_t) {
        if (ob >= last_t[key] && rb >= last_r[key]) { dt = ob - last_t[key]; dr = rb - last_r[key] }
        else { dt = ob; dr = rb }                     # conntrack 重建 → 计数归零，按新流算
      }
      # 第一次见到某条流：只落基线、不计增量。之前 state 一丢就把整量重加一遍，
      # 长连接能把「其它」刷到几十 GB。
      cur_t[key] = ob; cur_r[key] = rb; seen[key] = 1
      dtx[peer] += dt; drx[peer] += dr
    }
    END {
      printf "" > ST
      for (k in cur_t) printf "%s %s %s 0\n", k, cur_t[k], cur_r[k] > ST
      # 暂时没出现的流保留基线（最多 KEEP 轮），避免一次抖动就重置增量
      for (k in last_t) if (!(k in seen)) { ag = last_a[k] + 1; if (ag <= KEEP) printf "%s %s %s %d\n", k, last_t[k], last_r[k], ag > ST }
      close(ST)
      printf "" > DAY
      for (p in dtx) printf "%s\t%s\t%s\n", p, dtx[p], drx[p] > DAY
      close(DAY)
    }' /proc/net/nf_conntrack 2>/dev/null
}

# ---------------------------------------------------------------- L1：DNS 代理
dns_upstream() {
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
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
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
  local p
  [ -f "$DNSPID" ] || return 1
  p=$(cat "$DNSPID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'dnsmasq'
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
  rm -f "$DNSFIFO" "$DNSUP"
  [ "$killed" = "1" ] && log "dns proxy stopped"
  return 0
}


# 起一台 dnsmasq（stdin 用「写端常开但没数据」的 FIFO，避免 100% CPU 空转）。
# dnsmasq 2.51 前台模式会把 stdin 放进 select 集：/dev/null 会立刻 EOF→空转。
dns_spawn() { # $1=listen addr  $2=upstream
  : > "$DNSLOG"
  echo 0 > "$DNSOFF"
  [ -p "$DNSFIFO" ] || { rm -f "$DNSFIFO"; mkfifo "$DNSFIFO" 2>/dev/null; }
  chmod 600 "$DNSFIFO" 2>/dev/null
  # 注意：2.51 的 --no-daemon 不写 pid-file，得自己记 $!
  /system/bin/dnsmasq --no-daemon --port="$NETMON_DNS_PORT" \
      --listen-address="$1" --bind-interfaces --no-resolv \
      --server="$2#53" --cache-size=1000 --log-queries --user=root \
      0<>"$DNSFIFO" >> "$DNSLOG" 2>&1 &
  echo "$!" > "$DNSPID"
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

dns_start() {
  local ifc addr up want bad
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || { dns_stop; return 0; }
  # 注意：**不能**因为没有 VPN 就撤掉代理。Android 的 dns_tether 只监听
  # 127.0.0.1 和 AP 的主地址（每次热点重启都会变的 10.x/172.x），**不监听**
  # 模块自己加的固定别名 192.168.1.1。客户端只要拿的是别名网段（静态 IP，
  # 或热点重启后没续租的旧 DHCP 地址），它的 DNS 就只能由这个代理应答；
  # 撤掉代理 = 这些客户端 DNS 直接超时（2026-12-06 23:07 实测）。
  # 没有 VPN 时代理的上游是 127.0.0.1（dns_tether），不经过隧道但照常解析。
  ifc=$(ap_iface)
  if [ -z "$ifc" ]; then dns_stop; return 0; fi   # 热点不在：顺手清理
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
  # 上游变了（VPN 开关）→ 重启代理
  if dns_alive; then
    [ "$want" = "$up" ] && return 0
    kill "$(cat "$DNSPID")" 2>/dev/null
  fi
  rm -f "$DNSPID"
  [ -x /system/bin/dnsmasq ] || { dns_stop; return 0; }
  dns_spawn "$addr" "$up"; sleep 1
  # 起不来就别插规则：规则在而代理死 = 热点里所有客户端 DNS 全挂
  if ! dns_alive; then
    log "dns proxy failed to start (upstream $up), no rules installed"
    rm -f "$DNSPID" "$DNSUP"
    dns_flush_rules
    return 0
  fi
  # 自愈：个别情况下 stdin 仍会空转（历史坑）。重建 FIFO 再起一次，别让它一直烧 CPU。
  if dns_spinning; then
    log "dns proxy spinning on stdin, restarting"
    kill "$(cat "$DNSPID" 2>/dev/null)" 2>/dev/null
    rm -f "$DNSFIFO" "$DNSPID"
    dns_spawn "$addr" "$up"; sleep 1
    if ! dns_alive; then
      log "dns proxy failed to restart (upstream $up), no rules installed"
      rm -f "$DNSPID" "$DNSUP"
      dns_flush_rules
      return 0
    fi
  fi
  echo "$up" > "$DNSUP"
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
  echo "$total" > "$DNSOFF"
}

# ---------------------------------------------------------------- 报告
# 输出约定：up=客户端发出去的（上行），down=客户端收到的（下行）
report() {
  local days="${1:-1}" day
  day=$(date +%Y-%m-%d)
  echo "#cli"
  [ -f "$DIR/$day.tsv" ] && awk -F'\t' '{printf "cli|%s|%s|%s\n", $1, $2, $3}' "$DIR/$day.tsv"
  echo "#dom"
  if [ -f "$DIR/ip-$day.tsv" ] && [ -f "$DIR/dns.tsv" ]; then
    awk -F'\t' '
      FNR == NR { ip2dom[$1] = $2; next }
      $1 ~ /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/ { next }
      { dom = ($1 in ip2dom) ? ip2dom[$1] : "其它"; up[dom] += $2; down[dom] += $3 }
      END { for (d in up) printf "dom|%s|%s|%s\n", d, up[d], down[d] }
    ' "$DIR/dns.tsv" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -30
  fi
  echo "#sum"
  # 总量用 L0（station 计数）而不是 conntrack：两个口径本来就不完全一致，
  # 用同一个来源才不会出现"总量 8.4 MB，客户端却是 5.8 MB"的困惑
  [ -f "$DIR/$day.tsv" ] && awk -F'\t' '
    { up += $2; down += $3 }
    END { printf "sum|%d|%d\n", up, down }
  ' "$DIR/$day.tsv"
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
  local day kind arg dn
  day=$(date +%Y-%m-%d)
  kind="${1:-}"; arg="${2:-}"
  [ -f "$DIR/ip-$day.tsv" ] || return 0
  dn="$DIR/dns.tsv"; [ -f "$dn" ] || dn=/dev/null
  case "$kind" in
    dom)
      [ -f "$DIR/dns.tsv" ] || return 0
      awk -F'\t' -v want="$arg" '
        FNR == NR { ip2dom[$1] = $2; next }
        { if (($1 in ip2dom) && ip2dom[$1] == want) printf "ip|%s|%s|%s\n", $1, $2, $3 }
      ' "$DIR/dns.tsv" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -50
      ;;
    other)
      awk -F'\t' '
        FNR == NR { known[$1] = 1; next }
        $1 ~ /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/ { next }
        !($1 in known) { printf "ip|%s|%s|%s\n", $1, $2, $3 }
      ' "$dn" "$DIR/ip-$day.tsv" 2>/dev/null | sort -t'|' -k4,4 -nr | head -50
      ;;
  esac
}

case "${1:-tick}" in
  tick)
    [ "$NETMON" = "1" ] || exit 0
    dns_start
    acct_ensure
    tick_clients
    tick_flows
    tick_dns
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
    echo "开关      NETMON=$NETMON DNS=$NETMON_DNS 保留 ${NETMON_KEEP_DAYS} 天"
    if [ "$(cat "$ACCT" 2>/dev/null)" = "1" ]; then
      echo "按流计费  nf_conntrack_acct=1"
    else
      echo "按流计费  nf_conntrack_acct=$(cat "$ACCT" 2>/dev/null)（NETMON_ACCT=$NETMON_ACCT，域名榜会缺流量）"
    fi
    echo "数据目录  $DIR"
    echo "客户端    $(wc -l < "$DIR/$(date +%Y-%m-%d).tsv" 2>/dev/null || echo 0) 条记录"
    echo "流        $(wc -l < "$DIR/ip-$(date +%Y-%m-%d).tsv" 2>/dev/null || echo 0) 个对端 IP"
    echo "域名映射  $(cut -f2 "$DIR/dns.tsv" 2>/dev/null | sort -u | wc -l) 个域名"
    dns_status ;;
  detail)  shift; detail "$@" ;;
  reset) rm -f "$DIR"/*.tsv "$DIR"/state "$DIR"/ct.state; echo "已清空" ;;
  *) echo "用法: netmon.sh tick|report [天]|dns on|off|status|acct on|off|status|reset" >&2; exit 2 ;;
esac
