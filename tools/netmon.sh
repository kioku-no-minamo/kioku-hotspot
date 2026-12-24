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
. "$MODDIR/tools/state.sh"

: "${NETMON:=1}"
: "${NETMON_DNS:=1}"
: "${NETMON_ACCT:=1}"
: "${NETMON_KEEP_DAYS:=30}"
: "${NETMON_DNS_PORT:=5353}"
: "${NETMON_SNIFF:=1}"          # 1 = 用 sing-box Clash API 的 SNI 补域名
: "${NETMON_CLASH:=127.0.0.1:9090}"
: "${VPN_SHARE_DNS_CN:=223.5.5.5}"  # 国内域名用这个 DNS（走蜂窝）
: "${VPN_SHARE_DNS_FALLBACK:=223.5.5.5}"  # 健康 failover / fail_open 时的直连主上游
: "${DNS_FALLBACK_PORT:=5354}"
: "${PHONE_ALIAS_IP:=192.168.1.1}"
NETMON_PROC=${NETMON_PROC:-/proc}   # 仅离线测试覆盖（5354 pid/cmdline 校验）

# 1.81 DNS 引擎：模块内置 bin/dnsmasq（2.93 静态 arm64）优先；缺失则回退系统 2.51。
#   DNSMASQ_BIN 可显式覆盖（测试/紧急回退：DNSMASQ_BIN=/system/bin/dnsmasq）
#   DNSMASQ_MULTI=0 可关闭多上游（强制单主上游）；auto=内置引擎用多上游、系统 2.51 单上游
DNSMASQ_BIN=${DNSMASQ_BIN:-}
if [ -z "$DNSMASQ_BIN" ]; then
  if [ -x "$MODDIR/bin/dnsmasq" ]; then DNSMASQ_BIN="$MODDIR/bin/dnsmasq"; else DNSMASQ_BIN=/system/bin/dnsmasq; fi
fi
DNSMASQ_MULTI=${DNSMASQ_MULTI:-auto}
# 1.83 DNS 可观测性：近 1h 的 dns_proxy_start 次数达到阈值 → dns_restart_storm 事件 + 日志。
# 只写事件/日志（state_event），不调外部通知；env 可覆盖（测试用）。
DNS_RESTART_ALERT_PER_HOUR=${DNS_RESTART_ALERT_PER_HOUR:-6}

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
DNSFB="$DIR/dns.fallback"
DNSLOCK="$DIR/dns.ctl.lock"     # 5353 控制面单实例锁（见 dns_lock）
DNS_LOCK_DEPTH=0

# 原子写小文件（先写 .$$ 再 mv）：读方 cat 不会看到被截断的空文件。
# 2026-12-15 审计：这些 DNS 状态文件原先直接 echo > file，读写撞上可能读成空值。
_aw() {
  local _f="$1"; shift
  printf '%s\n' "$*" > "$_f.$$" 2>/dev/null && mv -f "$_f.$$" "$_f" 2>/dev/null
}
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
# 客户端 DNS 只有一个目标（1.78 单一解析器）：nat AHCTL_DNS → 5353 dnsmasq。netmon 负责
# 5353 进程本身。1.81 起优先用模块内置 **dnsmasq 2.93**（静态 arm64）：
#   - `--strict-order --server=<主>#53 --server=<223.5.5.5>#53`：主上游（隧道 DNS / fail_open 时
#     的 223.5.5.5）优先，主不可达时 dnsmasq 自己落到直连 223.5.5.5（实测 40ms；不靠 5354）。
#     1.78 时系统 dnsmasq 2.51 加第二 default server 会反复卡住（Recv-Q 堆积）；2.93 无此问题。
#   - 第二层仍是 **健康驱动**：稳定性探针连续失败/挂死 → force_fb/重启（见 stabilityd）；
#   - 回退系统 2.51（bin/dnsmasq 缺失或 DNSMASQ_BIN=/system/bin/dnsmasq）时自动退回单主上游。
# 5354 只是应急 base（proxy 不在时 netctl 才把客户端 DNAT 指它）+ CPU 看门狗对象，
# 不再接常规客户端 DNAT、也不再作为 5353 的上游。
# netmon 把实际状态写进 /data/local/tmp/ah_state/dns.json（唯一 writer）。

dns_upstream() {
  # fail-open 时 DNS 必须走蜂窝兜底，不能送进死隧道。
  local now ts fo d fb ff
  now=$(date +%s)
  fb="${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}"
  echo "$fb" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || fb=223.5.5.5
  fo=$(state_get "$AH_STATE_DIR/net.json" fail_open 2>/dev/null)
  ts=$(state_get "$AH_STATE_DIR/net.json" ts 2>/dev/null)
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  if [ "$fo" = "1" ] && [ $((now - ts)) -le 60 ]; then
    echo "$fb"
    return 0
  fi
  # 健康驱动的上游 failover（stabilityd 写 dns.force_fb=过期 epoch；过期自然回隧道 DNS）。
  ff=$(cat "$DIR/dns.force_fb" 2>/dev/null | tr -d ' \r\n')
  case "$ff" in
    ''|*[!0-9]*) ;;
    *) if [ "$ff" -gt "$now" ]; then echo "$fb"; return 0; fi ;;
  esac
  # VPN 共享开着时，DNS 要跟着进隧道，否则会泄漏到蜂窝上游。
  # vpnshare 已把「VPN 下发 DNS / 手动指定 / off」解析成 vpn.json 的 dns 字段。
  d=$(state_get "$AH_STATE_DIR/vpn.json" dns 2>/dev/null)
  d=$(printf '%s' "$d" | tr -d ' \r\t')
  case "$d" in
    ''|auto|off|none|disabled) echo 127.0.0.1; return 0 ;;
  esac
  printf '%s' "$d" | awk -F. 'NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i + 0 > 255) exit 1 }' || return 1
  echo "$d"
}

# 5354 实例（stabilityd 管）是否活着：pidfile + cmdline 端口校验（和 stabilityd 的
# dns_cell_pid_alive 同口径）。1.78 起它只是 5353 的普通 fallback 上游，不再接客户端 DNAT。
dns_cell_upstream() { # echo "host#port"（5354 活着时）
  local p cmd port="${DNS_FALLBACK_PORT:-5354}"
  p=$(cat "$DIR/dns-cell.pid" 2>/dev/null)
  case "$p" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -d "$NETMON_PROC/$p" ] || return 1
  cmd=$(tr '\0' ' ' < "$NETMON_PROC/$p/cmdline" 2>/dev/null)
  case "$cmd" in *dnsmasq*"--port=$port"*) ;; *) return 1 ;; esac
  printf '%s#%s\n' "${PHONE_ALIAS_IP:-192.168.1.1}" "$port"
  return 0
}

# 5353 主上游之外的第二上游：优先用本机 5354 实例（→223.5.5.5）；5354 不在/不健康时
# 直连 VPN_SHARE_DNS_FALLBACK#53（默认 223.5.5.5）。输出 host#port。
dns_fallback_upstream() {
  local fb
  if fb=$(dns_cell_upstream); then printf '%s\n' "$fb"; return 0; fi
  fb="${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}"
  printf '%s' "$fb" | awk -F. 'NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i + 0 > 255) exit 1 }' || fb=223.5.5.5
  printf '%s#53\n' "$fb"
}

# 引擎判定（1.81）：
# - dns_engine_bundled：使用模块内置 bin/dnsmasq（2.93 静态）。新版在 Android 上不能用
#   --user=root（/etc/passwd 只有 system_ucenter，没有 root），必须 --user=（保持 uid 0）。
# - dns_engine_modern：可启用多 default 上游 + --strict-order 的 2.90+ 引擎。
#   1.78 时系统 2.51 加第二 default 上游会 Recv-Q 堆积卡死，所以只对内置新版启用；
#   DNSMASQ_MULTI=0 可强制退回单主上游；DNSMASQ_MULTI=1 可强制对非默认引擎启用（测试）。
dns_engine_bundled() { [ "$DNSMASQ_BIN" = "$MODDIR/bin/dnsmasq" ] && [ -f "$DNSMASQ_BIN" ]; }
dns_engine_modern() {
  case "${DNSMASQ_MULTI:-auto}" in
    0|no|false) return 1 ;;
    1|yes|true) return 0 ;;
  esac
  dns_engine_bundled
}
dns_engine_label() {
  if dns_engine_bundled; then
    if dns_engine_modern; then echo "bundled-2.93-failover"; else echo "bundled-2.93-single"; fi
  else
    if dns_engine_modern; then echo "system-failover"; else echo "system-2.51-single"; fi
  fi
}

# 现代引擎的第二上游：直连 VPN_SHARE_DNS_FALLBACK#53（默认 223.5.5.5）。5354 仍是独立应急
# base（proxy 不在时），不再作为 5353 的上游，少一层进程依赖。与主上游相同则输出 none。
dns_modern_fb() { # $1=primary upstream; echo "<ip>#53" | none
  local fb
  fb="${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}"
  printf '%s' "$fb" | awk -F. 'NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i + 0 > 255) exit 1 }' || fb=223.5.5.5
  [ "$fb" = "$1" ] && { echo none; return 0; }
  printf '%s#53\n' "$fb"
}

# 写入 dns.fallback 的签名；变化 → dns_start 重启（legacy 单上游="single"）。
dns_fb_sig() { # $1=primary upstream
  if dns_engine_modern; then dns_modern_fb "$1"; else echo single; fi
}

# --server 参数：
# - 内置 2.93 现代引擎：主上游 + 直连 fallback，**`--strict-order`**（主→备，主机通时只走主，
#   避免 223.5.5.5 抢先答外域被投毒；主不可达时快速落到备，实测 40ms）。1.78 的 2.51 多上游
#   卡死问题不再存在。
# - 系统 2.51 回退：单主上游（旧行为，避免卡死）。
dns_server_args() { # $1=primary upstream
  printf -- '--server=%s#53 ' "$1"
  if dns_engine_modern; then
    local fb
    fb=$(dns_modern_fb "$1")
    [ "$fb" != none ] && printf -- '--server=%s ' "$fb"
  fi
}

# 找我们自己的 dnsmasq：用「端口 + 监听地址」两个相邻参数精确匹配，
# 再把 /proc/<pid>/cmdline 的 argv[0] 复核一遍 —— pgrep -f 会连调用它的
# shell（命令行里带着同样的字符串）一起命中，直接 kill 会杀掉自己。
# 2.05：--keep-in-foreground 正常模式下 dnsmasq 会为每个 TCP DNS 连接 fork 子进程，
# 子进程继承同一 cmdline（也带 --port=5353），所以这里返回「主实例 + TCP 子进程」。
# 收尸/清理必须覆盖它们；判断重复实例（dns_dedupe）只能用下面的 dns_procs（仅主实例）。
dns_procs_all() {
  local p cmd proc="${NETMON_PROC:-/proc}"
  command -v pgrep >/dev/null 2>&1 || return 0
  for p in $(pgrep -f -- "--port=${NETMON_DNS_PORT} --listen-address=" 2>/dev/null); do
    cmd=$(cat "$proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$cmd" in
      */dnsmasq*"--port=${NETMON_DNS_PORT}"*) echo "$p" ;;
    esac
  done
}

# 仅主 dnsmasq：排除 PPID 仍指向同一端口 dnsmasq 的 TCP fork 子进程。
# 否则 dns_dedupe 会把 TCP 子进程当「另一个实例」，可能杀掉主实例留下短命子进程。
dns_procs() {
  local p ppid pcmd all proc="${NETMON_PROC:-/proc}"
  all=$(dns_procs_all)
  for p in $all; do
    ppid=$(awk '{print $4}' "$proc/$p/stat" 2>/dev/null)
    case "$ppid" in ''|*[!0-9]*|0|"$p") ppid="" ;; esac
    if [ -n "$ppid" ]; then
      pcmd=$(cat "$proc/$ppid/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$pcmd" in */dnsmasq*"--port=${NETMON_DNS_PORT}"*) continue ;; esac
    fi
    echo "$p"
  done
}

# 强行收掉一个 dnsmasq：SIGSTOP 的进程 TERM 不生效，先 CONT 再 TERM，最多等 0.5s，再 KILL。
# 以前 dns_stop 只发 TERM 不等 → 遇到冻结的实例会卡 ~9s 且杀不掉（审计 §4.2）；
# 1.79 再收紧轮询粒度（0.2s→0.05s）：正常 TERM 退出后约 0.05s 就能继续，冻结实例最多
# 0.5s + KILL 0.5s；加上 dns_wait_ready 0.05s 轮询，给 ≤5s 冻结恢复留出余量。
dns_kill() {
  local p="$1" i=0
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 0
  kill -CONT "$p" 2>/dev/null
  kill -TERM "$p" 2>/dev/null
  while [ "$i" -lt 10 ] && [ -d "/proc/$p" ]; do
    sleep 0.05 2>/dev/null || sleep 0.2
    i=$((i + 1))
  done
  if [ -d "/proc/$p" ]; then
    kill -KILL "$p" 2>/dev/null
    i=0
    while [ "$i" -lt 10 ] && [ -d "/proc/$p" ]; do
      sleep 0.05 2>/dev/null || sleep 0.2
      i=$((i + 1))
    done
  fi
  return 0
}

# 5353 只允许一个实例：优先保留「非 T 状态 + 带 --server=/ 国内分流」的 netmon 实例。
# （旧 dns5353_dedupe 会保 SIGSTOP 冻住的旧进程、杀新的 → 审计 §4.1）
dns_dedupe() {
  local p list keep="" alt="" st cmd
  list=$(dns_procs 2>/dev/null)
  # shellcheck disable=SC2086
  set -- $list
  [ $# -le 1 ] && return 0
  for p in "$@"; do
    st=$(awk '{print $3}' "/proc/$p/stat" 2>/dev/null)
    cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
    if [ "$st" != "T" ] && case "$cmd" in *"--server=/"*) true;; *) false;; esac; then keep=$p; break; fi
    [ -n "$alt" ] || alt=$p
  done
  if [ -z "$keep" ]; then
    for p in "$@"; do
      st=$(awk '{print $3}' "/proc/$p/stat" 2>/dev/null)
      [ "$st" != "T" ] && { keep=$p; break; }
    done
  fi
  [ -n "$keep" ] || keep=${alt:-$1}
  for p in "$@"; do
    [ "$p" = "$keep" ] && continue
    dns_kill "$p"
    log "⚠ duplicate 5353 resolver: killed $p, kept $keep"
  done
  _aw "$DNSPID" "$keep"
}

# pid 活着 ≠ 代理活着：/data/local/tmp 跨重启保留，dns.pid 里的号可能已被系统复用。
dns_alive() {
  local p cmd port_hex
  [ -f "$DNSPID" ] || return 1
  p=$(cat "$DNSPID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *dnsmasq*"--port=$NETMON_DNS_PORT"*) ;; *) return 1 ;; esac
  if command -v ss >/dev/null 2>&1; then
    case "$(ss -lun 2>/dev/null)" in *":$NETMON_DNS_PORT "*) true;; *) false;; esac
  else
    port_hex=$(printf '%04X' "$NETMON_DNS_PORT")
    grep -qi ":$port_hex " /proc/net/udp 2>/dev/null
  fi
}

# 把 5353 代理的实际状态写进 dns.json（单 writer）；变化时请 netctl 对账。
# 心跳最多每 20s 一次；netctl 的 DNS TTL 是 120s，足够覆盖。
DNS_LAST_SIG=""
DNS_LAST_TS=0
DNS_SPLIT_COUNT=""
dns_write_state() { # alive addr port upstream iface state split_count
  local alive="$1" addr="$2" port="$3" up="$4" ifc="$5" st="$6" sc="${7:-0}"
  local now sig
  now=$(date +%s)
  sig="$alive|$addr|$port|$up|$ifc|$st|$sc"
  if [ "$sig" = "$DNS_LAST_SIG" ] && [ $((now - DNS_LAST_TS)) -lt 20 ]; then return 0; fi
  if state_write dns proxy_alive="$alive" addr="$addr" port="$port" upstream="$up" iface="$ifc" split_count="$sc" state="$st" 2>/dev/null; then
    if [ "$sig" != "$DNS_LAST_SIG" ]; then
      DNS_LAST_SIG=$sig; DNS_LAST_TS=$now
      [ -x "$MODDIR/tools/netctl.sh" ] && ( sh "$MODDIR/tools/netctl.sh" reconcile --force >/dev/null 2>&1 </dev/null & ) 2>/dev/null
    else
      DNS_LAST_TS=$now
    fi
  fi
}

dns_stop() {
  local p
  if [ -f "$DNSPID" ]; then
    p=$(cat "$DNSPID" 2>/dev/null)
    [ -n "$p" ] && dns_kill "$p"
    rm -f "$DNSPID"
  fi
  # pid 文件丢了 / 进程换了 pid，也要能收尸（按端口+监听地址认）
  for p in $(dns_procs_all); do dns_kill "$p"; done
  rm -f "$DNSFIFO" "$DNSUP" "$DNSADDR" "$DNSSPLIT" "$DNSFB"
  dns_write_state 0 "" "$NETMON_DNS_PORT" "" "" stopped 0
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
  # 1.79：原来 `for d in $(dns_split_domains); do printf ...; done` 在 186 个国内域名上
  # 实测 ~1.5s（dns_spawn→dns_build_args 占整次重启 2.5s 的 60%）。改 awk 一次输出，
  # 输出字节完全一致（--server=/d/cn#53 空格分隔），重启压到 ~1s → 冻结恢复 ≤5s。
  dns_split_domains | awk -v cn="${VPN_SHARE_DNS_CN:-223.5.5.5}" \
    '{ printf "--server=/%s/%s#53 ", $0, cn }'
}
dns_split_sig() {
  local f="${SPLIT_CN_LIST_FILE:-$MODDIR/conf/cn-domains.txt}"
  printf '%s|%s|%s' "$SPLIT_DIRECT" "${SPLIT_CN_LIST:-1}" "$(stat -c '%Y:%s' "$f" 2>/dev/null)"
}
dns_split_count() {
  local n
  n=$(dns_split_domains | grep -c . 2>/dev/null)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  echo "$n"
}

# 5353 dnsmasq 的完整参数（纯函数，便于 tests/test_dns_single.sh 离线断言）：
#   现代（内置 2.93）：--no-resolv --strict-order --server=<主>#53 [--server=<备>#53] + CN 分流 … --user=
#   旧系统 2.51 回退：单主上游、无 strict-order、--user=root（1.77 旧行为）。
# 2.05：不能用 --no-daemon —— 它是 debug 模式，不会为 TCP DNS 查询 fork，会让唯一
# 主循环阻塞在 TCP recv（tcp_recvmsg）等上游回包，UDP Recv-Q 堆积被看门狗判为 S-hang。
# --keep-in-foreground 才是「正常前台模式」，TCP 查询由子进程处理，主循环继续 poll。
# 内置 2.93 加 --log-facility=- 保持 dns.log 查询日志；系统 2.51 Android 版不支持该选项。
# --pid-file 必须显式指定：Android 没有 /var/run，且不能与 netmon 自己的 dns.pid 混用。
#   国内域名单独走国内 DNS：Astrill 的 DNS 会把 deepseek 等解析到代理侧地址，随后 cn 直连
#   就会超时。dnsmasq 的 /domain/server 规则只覆盖匹配后缀，其余仍走主/备上游。
dns_build_args() { # $1=listen addr  $2=primary upstream
  local split_args extra="" user="--user=root" logopt=""
  split_args=$(dns_split_args)
  if dns_engine_modern; then extra="--strict-order "; fi
  if dns_engine_bundled; then user="--user="; logopt="--log-facility=- "; fi
  printf '%s\n' "--keep-in-foreground $logopt--pid-file=$DIR/dnsmasq.pid --port=$NETMON_DNS_PORT --listen-address=$1 --bind-interfaces --no-resolv $extra$(dns_server_args "$2")$split_args--cache-size=1000 --log-queries $user"
}

# 等新 dnsmasq 真正就绪（pid/cmdline/端口都 OK），最多 ~1.8s。
# 旧实现固定 sleep 1 再查一次：快则白等 1s，慢则误判启动失败——dns_restart 快恢复的关键。
# 1.79：轮询 0.15s→0.05s（36×0.05s 仍是 1.8s 上限），起好后立即返回到下一轮探针。
dns_wait_ready() {
  local i=0
  while [ "$i" -lt 36 ]; do
    dns_alive && return 0
    sleep 0.05 2>/dev/null || sleep 0.2
    i=$((i + 1))
  done
  dns_alive
}

# 5353 重启完成 → 写 wake，stabilityd sleep_loop 立刻醒来、把 DNS_PROBE_TS 清零并马上复探，
# 不用等下一个 1s/2s 探针节拍（1.79 冻结恢复 ≤5s 的最后一环）。netd 也写同一个 wake。
dns_wake() {
  local wd="${AH_STATE_DIR:-/data/local/tmp/ah_state}"
  mkdir -p "$wd" 2>/dev/null
  printf '%s\n' "$(date +%s)" > "$wd/wake.$$" 2>/dev/null && mv -f "$wd/wake.$$" "$wd/wake" 2>/dev/null
  return 0
}

# 1.83 DNS 可观测性：每次 dns_start 成功启动/重启 5353 后恰好记一条 dns_proxy_start；
# 再数最近 1h（含当前这条）的 dns_proxy_start，达到阈值且近 1h 没有 dns_restart_storm
# 时补一条风暴事件 + 日志。失败启动（dns_wait_ready 失败 / 二进制缺失）不会调用这里。
dns_restart_alert_threshold() {
  local t="${DNS_RESTART_ALERT_PER_HOUR:-6}"
  case "$t" in ''|*[!0-9]*) t=6 ;; esac
  [ "$t" -ge 1 ] 2>/dev/null || t=6
  printf '%s\n' "$t"
}

# 最近 $3 秒内（$2=now，边界含）某事件条数；读所有 events-*.jsonl，缺失/无匹配 → 0。
dns_recent_event_count() { # $1=event $2=now $3=window_sec
  local ev="$1" now="$2" win="$3" since f
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  case "$win" in ''|*[!0-9]*) win=3600 ;; esac
  since=$((now - win))
  for f in "$AH_STATE_DIR"/events-*.jsonl; do
    [ -f "$f" ] || continue
    cat "$f" 2>/dev/null
  done | awk -v ev="$ev" -v since="$since" -v now="$now" '
    {
      ts = 0
      if (match($0, /"ts":[0-9]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5) + 0
      if (ts < since || ts > now) next
      if (index($0, "\"event\":\"" ev "\"") > 0) n++
    }
    END { print n + 0 }' 2>/dev/null
}

# 2.05 后续：近 $2 秒窗口内 dns_proxy_start 按触发事件拆成
#   "<unexpected> <normal_upstream_switch> <total>"。
# 最近触发事件 = 当前 start 之前 15s 内最新一条 dns_stopped_watch / dns_probe_restart /
# dns_upstream_fallback / dns_upstream_switch（与 dns-report last_restart_reason 同口径）：
#   dns_upstream_switch → 正常上游切换（fail-open 切主上游）；其它触发或无触发 → 意外失败重启。
# 只用 events-*.jsonl；文件按日期升序读取，文件内按写入顺序扫描。
dns_restart_split() { # $1=now $2=window_sec
  local now="$1" win="$2" since f
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  case "$win" in ''|*[!0-9]*) win=3600 ;; esac
  since=$((now - win))
  for f in "$AH_STATE_DIR"/events-*.jsonl; do
    [ -f "$f" ] && cat "$f" 2>/dev/null
  done | awk -v since="$since" -v now="$now" '
    {
      ts = 0
      if (match($0, /"ts":[0-9]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5) + 0
      if (ts <= 0 || ts > now) next
      ev = ""
      if (match($0, /"event":"[^"]*"/)) ev = substr($0, RSTART + 9, RLENGTH - 10)
      if (ev == "dns_proxy_start") {
        if (ts >= since) {
          total++
          if (ltrg_ts > 0 && ts >= ltrg_ts && (ts - ltrg_ts) <= 15 && ltrg_ev == "dns_upstream_switch") sw++
          else un++
        }
        next
      }
      if (ev == "dns_stopped_watch" || ev == "dns_probe_restart" || ev == "dns_upstream_fallback" || ev == "dns_upstream_switch") {
        if (ts >= ltrg_ts) { ltrg_ts = ts; ltrg_ev = ev }
      }
    }
    END { printf "%d %d %d\n", un + 0, sw + 0, total + 0 }' 2>/dev/null
}

dns_note_proxy_start() { # $1=pid $2=upstream $3=fallback
  local pid="$1" up="$2" fb="$3" now n thr storm un sw
  state_event dns_proxy_start "pid=$pid engine=$(dns_engine_label) upstream=$up fallback=$fb"
  now=$(date +%s)
  # 2.05 后续：只有意外失败重启计入告警；正常上游切换（fail-open）单独报告，不触发 storm。
  set -- $(dns_restart_split "$now" 3600)
  un=${1:-0}; sw=${2:-0}; n=${3:-0}
  case "$un" in ''|*[!0-9]*) un=0 ;; esac
  case "$sw" in ''|*[!0-9]*) sw=0 ;; esac
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  thr=$(dns_restart_alert_threshold)
  if [ "$un" -ge "$thr" ]; then
    storm=$(dns_recent_event_count dns_restart_storm "$now" 3600)
    case "$storm" in ''|*[!0-9]*) storm=0 ;; esac
    if [ "$storm" -eq 0 ]; then
      state_event dns_restart_storm "unexpected_1h=$un switch_1h=$sw total_1h=$n threshold=$thr"
      log "⚠ DNS unexpected restart storm: $un unexpected + $sw normal upstream switches in 1h (total=$n, threshold=$thr); check upstream/probe/force_fb"
    fi
  fi
}

dns_spawn() { # $1=listen addr  $2=upstream
  : > "$DNSLOG"
  _aw "$DNSOFF" 0
  [ -p "$DNSFIFO" ] || { rm -f "$DNSFIFO"; mkfifo "$DNSFIFO" 2>/dev/null; }
  chmod 600 "$DNSFIFO" 2>/dev/null
  local args
  args=$(dns_build_args "$1" "$2")
  # 自己记 $! → dns.pid（主实例，即 shell 直接启动的那个进程）；dnsmasq 另有自己的
  # $DIR/dnsmasq.pid（--pid-file），两者不是同一个文件。
  # 保留 FIFO 作 stdin 的写端常开（2.51 前台/回退兼容，防 EOF 空转）。
  # 2.93 在 Android 无 root passwd 条目 → netmon 对内置引擎传 --user=（见 dns_build_args）。
  # shellcheck disable=SC2086
  "$DNSMASQ_BIN" $args 0<>"$DNSFIFO" >> "$DNSLOG" 2>&1 &
  _aw "$DNSPID" "$!"
  _aw "$DNSSTART" "$(date +%s)"
  _aw "$DNSFB" "$(dns_fb_sig "$2")"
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
# 查询风暴，第一秒 CPU 能冲到 100+ ticks（2026-12-15 实测开热点 5/5 次被误判）。
# 刚起不满 15 秒一律不算空转。
dns_in_grace() {
  local st now
  st=$(cat "$DNSSTART" 2>/dev/null)
  case "$st" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - st)) -lt "${DNS_GRACE:-15}" ]
}

# 运行中空转自愈：旧版每轮 tick 内 sleep 2 采样，>120 tick（≈60 tick/s）就重启代理；
# 2.02：改为**跨拍采样**（$DIR/dns.cpu.sample 记 `pid ts ticks`），不再 sleep 2s、不长时间
# 持 dns 控制锁，也不再阻塞 daemon 一轮 2s（netmon tick 2.7s real 的主要来源）。
# 间隔 ≥2s 才比较；同一 pid、非宽限期；平均 >55 tick/s（≈≥92% 单核）才重启（原 60/s）。
# 宽限期内的尖峰不算（见 dns_in_grace）；S-hang 仍由 stabilityd/Go 探针更快发现。
dns_watchdog() {
  local p a now lp lt lk el
  [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ] || return 0
  dns_alive || return 0
  dns_in_grace && return 0
  p=$(cat "$DNSPID" 2>/dev/null); [ -n "$p" ] || return 0
  a=$(awk '{print $14+$15}' "/proc/$p/stat" 2>/dev/null); [ -n "$a" ] || return 0
  now=$(date +%s)
  lp=""; lt=0; lk=0
  read lp lt lk < "$DIR/dns.cpu.sample" 2>/dev/null || true
  printf '%s %s %s\n' "$p" "$now" "$a" > "$DIR/dns.cpu.sample" 2>/dev/null
  case "$lp:$lt:$lk" in *[!0-9:]*|::*|*::*) return 0 ;; esac
  [ "$lp" = "$p" ] || return 0
  el=$((now - lt))
  [ "$el" -ge 2 ] || return 0
  [ "$a" -gt "$lk" ] || return 0
  [ $((a - lk)) -gt $((55 * el)) ] || return 0
  log "dns proxy spinning ($((a - lk)) ticks/${el}s), restarting"
  dns_restart
}

# 5353 控制面锁：netmon tick（daemon 每 30s）、stabilityd 的 dns restart / dns on、
# 探针 watchdog 可能同时进来。没有锁时它们会各 spawn 一个 dnsmasq（2026-12-17 13:07 实测
# 出现 3 个重复实例，dedupe 杀掉前探针乱失败）。mkdir 锁 + pid 存活回收 + 最多等 8s；
# 嵌套调用用深度计数（tick 锁内调用 dns_start / dns_watchdog→dns_restart 不重复加锁）。
dns_lock() {
  local i=0 p
  case "${DNS_LOCK_DEPTH:-0}" in ''|*[!0-9]*) DNS_LOCK_DEPTH=0 ;; esac
  if [ "$DNS_LOCK_DEPTH" -gt 0 ]; then DNS_LOCK_DEPTH=$((DNS_LOCK_DEPTH + 1)); return 0; fi
  mkdir -p "$DIR" 2>/dev/null
  while [ "$i" -lt 80 ]; do
    if mkdir "$DNSLOCK" 2>/dev/null; then
      printf '%s\n' "$$" > "$DNSLOCK/pid" 2>/dev/null
      DNS_LOCK_DEPTH=1
      return 0
    fi
    p=$(cat "$DNSLOCK/pid" 2>/dev/null)
    case "$p" in ''|*[!0-9]*) p="" ;; esac
    if [ -n "$p" ] && [ -d "/proc/$p" ]; then
      sleep 0.1 2>/dev/null || sleep 1
      i=$((i + 1))
      continue
    fi
    # 空锁（刚 mkdir 还没写 pid）或死锁：短暂等一下再回收，避免两个回收者互删。
    if [ "$i" -lt 5 ]; then sleep 0.1 2>/dev/null || sleep 1; i=$((i + 1)); continue; fi
    rm -rf "$DNSLOCK" 2>/dev/null
  done
  log "dns control lock busy ($DNSLOCK pid=${p:-?}); skip this trigger"
  DNS_LOCK_DEPTH=0
  return 1
}
dns_unlock() {
  case "${DNS_LOCK_DEPTH:-0}" in ''|*[!0-9]*) DNS_LOCK_DEPTH=0 ;; esac
  [ "$DNS_LOCK_DEPTH" -gt 0 ] || return 0
  DNS_LOCK_DEPTH=$((DNS_LOCK_DEPTH - 1))
  [ "$DNS_LOCK_DEPTH" -eq 0 ] && rm -rf "$DNSLOCK" 2>/dev/null
  return 0
}

# 内部重启（owner 自己用 / stabilityd 的 dns probe / fail_open 换上游）：只换 dnsmasq
# 进程，不动客户端 DNAT（netctl 里目标仍是 5353）。1.78 起没有 5354 顶层兜底，重启
# 窗口内客户端 DNS 会短暂失败 → 这里必须快：kill 最多等 1s，spawn 后轮询 ready
# 而不是固定 sleep 1；去掉旧的 0.2s 空等，重复实例交给 dns_start 的 dedupe 兜底。
# 调用方（tick / CLI）需持有 dns_lock；dns_restart 内部直接调 dns_start（同一把锁）。
dns_restart() {
  local p
  log "dns proxy restart requested"
  p=$(cat "$DNSPID" 2>/dev/null)
  [ -n "$p" ] && dns_kill "$p"
  rm -f "$DNSPID"
  # pidfile 丢了 / 进程换了 pid / 多实例：按端口+监听地址认出来全部收掉
  for p in $(dns_procs_all); do dns_kill "$p"; done
  rm -f "$DNSFIFO" "$DNSFB"
  # 已按端口把旧实例全收掉：dns_start 里再 dedupe / 再扫一遍 dns_procs 是重复的（各 ~0.1s），
  # 快恢复路径跳过（DNS_FAST=1）；tick 的常规 dns_start 仍保留双检。
  DNS_FAST=1
  dns_start
  DNS_FAST=0
}

dns_start() {
  local ifc addr up want bad oldaddr split_sig oldsplit p sc fb oldfb
  if [ "$NETMON" = "1" ] && [ "$NETMON_DNS" = "1" ]; then :; else dns_stop; return 0; fi
  # 注意：**不能**因为没有 VPN 就撤掉代理。Android 的 dns_tether 只监听
  # 127.0.0.1 和 AP 的主地址（每次热点重启都会变的 10.x/172.x），**不监听**
  # 模块自己加的固定别名 192.168.1.1。客户端只要拿的是别名网段（静态 IP，
  # 或热点重启后没续租的旧 DHCP 地址），它的 DNS 就只能由这个代理应答；
  # 撤掉代理 = 这些客户端 DNS 直接超时（2026-12-06 23:07 实测）。
  # 没有 VPN 时代理的上游是 127.0.0.1（dns_tether），不经过隧道但照常解析。
  ifc=$(ap_iface)
  if [ -z "$ifc" ]; then dns_stop; return 0; fi   # 没有共享接口：顺手清理
  addr=$(ap_addr "$ifc")
  if [ -z "$addr" ]; then dns_stop; return 0; fi
  if ! up=$(dns_upstream); then
    # vpn.json 写坏了：宁可不代理，也不能把客户端指到不存在的服务器。日志去重
    bad=$(state_get "$AH_STATE_DIR/vpn.json" dns 2>/dev/null)
    if [ "$bad" != "$(cat "$DIR/dns.err" 2>/dev/null)" ]; then
      log "dns proxy skipped: bad dns in vpn.json (dns=[$bad])"
    fi
    echo "$bad" > "$DIR/dns.err"
    dns_stop
    return 0
  fi
  rm -f "$DIR/dns.err"
  [ -f "$DNSUP" ] && want=$(cat "$DNSUP")
  oldaddr=$(cat "$DNSADDR" 2>/dev/null)
  fb=$(dns_fb_sig "$up")
  oldfb=$(cat "$DNSFB" 2>/dev/null)
  split_sig=$(dns_split_sig)
  oldsplit=$(cat "$DNSSPLIT" 2>/dev/null)
  if [ "$split_sig" != "$oldsplit" ] || [ -z "$DNS_SPLIT_COUNT" ]; then DNS_SPLIT_COUNT=$(dns_split_count); fi
  sc=$DNS_SPLIT_COUNT

  # 先清掉重复/冻结的旧实例（挑一个能用的保留），再看它是否已经满足当前配置
  # dns_restart 已做完全量 kill（DNS_FAST=1）→ 跳过重复 dedupe/procs 扫描（1.79 快恢复）
  [ "${DNS_FAST:-0}" = 1 ] || dns_dedupe
  if dns_alive; then
    if [ "$want" = "$up" ] && [ "$oldaddr" = "$addr" ] && [ "$oldsplit" = "$split_sig" ] && [ "$oldfb" = "$fb" ]; then
      dns_write_state 1 "$addr" "$NETMON_DNS_PORT" "$up" "$ifc" on "$sc"
      return 0
    fi
    dns_kill "$(cat "$DNSPID" 2>/dev/null)"
    rm -f "$DNSPID"
  fi
  # 没有认领的 5353 进程（例如旧 stabilityd 直补实例）也要收掉，否则两个 dnsmasq 抢 5353。
  if [ "${DNS_FAST:-0}" != 1 ]; then
    for p in $(dns_procs_all); do dns_kill "$p"; done
  fi
  rm -f "$DNSPID"
  [ -x "$DNSMASQ_BIN" ] || { log "dnsmasq binary missing: $DNSMASQ_BIN"; dns_stop; return 0; }
  dns_spawn "$addr" "$up"
  # 起不来就别宣称代理在跑：netctl 会把客户端 DNS 指向 5354/隧道 DNS
  if ! dns_wait_ready; then
    log "dns proxy failed to start (upstream $up), DNS stays on base target until next round"
    rm -f "$DNSPID" "$DNSUP" "$DNSADDR" "$DNSSPLIT" "$DNSFB"
    dns_write_state 0 "" "$NETMON_DNS_PORT" "" "$ifc" stopped "$sc"
    return 0
  fi
  # 自愈：个别情况下 stdin 仍会空转（历史坑）。重建 FIFO 再起一次，别让它一直烧 CPU。
  # 刚起 15 秒内不做这项检查（启动瞬间的 CPU 冲高是正常的，见 dns_in_grace）。
  if ! dns_in_grace && dns_spinning; then
    log "dns proxy spinning on stdin, restarting"
    dns_kill "$(cat "$DNSPID" 2>/dev/null)"
    rm -f "$DNSFIFO" "$DNSPID"
    dns_spawn "$addr" "$up"
    if ! dns_wait_ready; then
      log "dns proxy failed to restart (upstream $up), DNS stays on base target until next round"
      rm -f "$DNSPID" "$DNSUP" "$DNSADDR" "$DNSSPLIT" "$DNSFB"
      dns_write_state 0 "" "$NETMON_DNS_PORT" "" "$ifc" stopped "$sc"
      return 0
    fi
  fi
  _aw "$DNSUP" "$up"
  _aw "$DNSADDR" "$addr"
  _aw "$DNSSPLIT" "$split_sig"
  dns_write_state 1 "$addr" "$NETMON_DNS_PORT" "$up" "$ifc" on "$sc"
  dns_wake   # 重启完成立刻唤醒 stabilityd 复探（≤5s 恢复）
  log "dns proxy started (port $NETMON_DNS_PORT, upstream $up, fallback $fb, engine $(dns_engine_label) [$DNSMASQ_BIN], ap $ifc/$addr)"
  # 1.83：成功启动/重启 5353 恰好一条事件（失败路径在上面已 return，不会到这里）。
  dns_note_proxy_start "$(cat "$DNSPID" 2>/dev/null)" "$up" "$fb"
}

# 解析 dnsmasq 日志里新增的「域名 → IP」
tick_dns() {
  local n total size
  # 日志和映射表都要有上限：代理连续跑几天，dnsmasq 的 stderr 会一直长
  if [ -f "$DNSLOG" ]; then
    size=$(wc -c < "$DNSLOG" 2>/dev/null); : "${size:=0}"
    if [ "$size" -gt 4194304 ]; then
      dns_restart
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
    $1 ~ /^dnsmasq(\[[0-9]+\])?:$/ && ($2 == "reply" || $2 == "cached") && $4 == "is" && $5 ~ /^[0-9a-fA-F.:]+$/ {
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
  local alive=0 addr up fb ifc st
  dns_alive && alive=1
  addr=$(cat "$DNSADDR" 2>/dev/null); up=$(cat "$DNSUP" 2>/dev/null)
  fb=$(cat "$DNSFB" 2>/dev/null)
  ifc=$(state_get "$AH_STATE_DIR/dns.json" iface 2>/dev/null)
  st=$(state_get "$AH_STATE_DIR/dns.json" state 2>/dev/null)
  if [ "$alive" = 1 ]; then
    echo "DNS 代理 运行中 pid=$(cat "$DNSPID") 主上游=${up:-?} 备上游=${fb:-?} 监听=${addr:-?}:$NETMON_DNS_PORT${ifc:+ on $ifc}"
  else
    echo "DNS 代理 未运行（state=${st:-?}）"
  fi
  echo "DNS 引擎  $DNSMASQ_BIN（$(dns_engine_label)）"
  echo "客户端 DNS 单一目标 ${PHONE_ALIAS_IP:-192.168.1.1}:$NETMON_DNS_PORT（nat AHCTL_DNS，netctl 管理）；5354 仅作应急 base（proxy 不在时）"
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
    # 2.00：无共享接口且 5353 代理未运行（热点/USB 共享都关）→ 没有采集/守护对象，直接返回。
    # 旧版热点关闭时 daemon 每轮仍跑完整 tick（~3s real / ~1.3s CPU，含 DNS 扫描/conntrack/清理）。
    if [ -z "$(share_ifaces)" ] && ! dns_alive; then exit 0; fi
    # 2.01：有共享时也把 tick 最小间隔调到 NETMON_TICK_MIN（默认 60s；daemon 每 30s 调）。
    # 旧版每 30s 完整 tick（~2.8s real/1.1s CPU）；DNS 探针/重启由 stabilityd（1s 探针 + netmon dns restart）
    # 保证，流量/域名统计 60s 粒度足够。设 NETMON_TICK_MIN=30 可恢复原频率。
    _tnow=$(date +%s)
    _tlast=$(cat "$DIR/.tick.last" 2>/dev/null)
    case "$_tlast" in ''|*[!0-9]*) _tlast=0 ;; esac
    _tmin=${NETMON_TICK_MIN:-60}
    case "$_tmin" in ''|*[!0-9]*|0) _tmin=60 ;; esac
    # 2.03 审计：时钟回拨时 _tnow < _tlast（差为负）不能当作“还没到间隔”而长期跳过 tick。
    if [ "$_tlast" -gt 0 ] && [ "$_tnow" -ge "$_tlast" ] && [ $((_tnow - _tlast)) -lt "$_tmin" ]; then exit 0; fi
    printf '%s\n' "$_tnow" > "$DIR/.tick.last" 2>/dev/null
    # DNS 的两段动作都在控制面锁内：避免与 stabilityd 的 dns restart / dns on 并发 spawn 多个 5353。
    dns_lock && { dns_start; dns_unlock; }
    acct_ensure
    tick_macs
    tick_flows
    clash_hosts
    tick_dns
    dns_lock && { dns_watchdog; dns_unlock; }
    prune
    ;;
  report)  shift; report "${1:-1}" ;;
  dns)
    case "${2:-status}" in
      on)  NETMON_DNS=1 NETMON_FORCE=1; dns_lock && { dns_start; dns_unlock; }; echo "dns proxy: $(cat "$DNSPID" 2>/dev/null)" ;;
      restart)
        # owner 内部重启（stabilityd DNS 探针 / 手动恢复用）：绕过"AP 还在就拒绝"，
        # 只换 5353 的 dnsmasq 进程，不动 DNAT（netctl 侧仍指向 5353）。
        NETMON_DNS=1; dns_lock && { dns_restart; dns_unlock; }; echo "dns proxy: $(cat "$DNSPID" 2>/dev/null)" ;;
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
  *) echo "用法: netmon.sh tick|report [天]|dns on|off|restart|status|acct on|off|status|reset" >&2; exit 2 ;;
esac
