#!/system/bin/sh
# stabilityd —— 1.55 的快速稳定性看护
#
# 1 秒级：
#   - tunshare / sing-box / sb0 / dnsmasq 存活
#   - VPN 数据面探测（tun0 在但包全丢时判定 stale）
#   - fail-open：撤 20450，客户端走 20500 → 蜂窝
#   - DNS 备用实例 5354（蜂窝 DNS）+ 顶层 DNAT 原子切换
#
# 不做：禁厂商服务、改 Android resolver、自动重连 Astrill。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
CONF="$MODDIR/config.conf"
LOG=/data/local/tmp/auto_hotspot.log
PIDF=/data/local/tmp/stabilityd.pid
HEALTH=/data/local/tmp/vpn.health
FAILOPEN=/data/local/tmp/tunshare.failopen
EVENTS=/data/local/tmp/stability.events
PROXY_TS=/data/local/tmp/stabilityd.proxy_restart
NETMON="$MODDIR/tools/netmon.sh"
TUNSHARE="$MODDIR/tunshare.sh"
NETMON_DIR=/data/local/tmp/ah_net
CELLPID="$NETMON_DIR/dns-cell.pid"
CELLLOG="$NETMON_DIR/dns-cell.log"
CELLFIFO="$NETMON_DIR/dns-cell.fifo"
CELLPORT=5354
PREF_FB=12550
ALIAS=192.168.1.1
VIF=""
DNS_FALLBACK=223.5.5.5
SB_PATH_PROBE=1
SB_PATH_PROBE_FAILS=2
PROXY_PKG=""
PROXY_RESTART_ON_STALE=0

PROBE_TS=0
FAILS=0
OKS=0
DOWN_SINCE=0
SB_API_TS=0
SB_API_OK=1
DHCPDNS_TS=0
VIP_TS=0
HEALTH_STATE=""
HEALTH_CODE=""
HEALTH_WHY=""
LAST_HEALTH=""
LAST_RESTART=0
LAST_DNS=0
LAST_NEED=""
TOP_ON=0
FB_RULE_WARNED=0
PROXY_WARNED=0
CELL_TS=0
CELL_TICKS=0
DNS_PROBE_TS=0
DNS_PROBE_LAST_OK_LOG=0
DNS_PROBE_FAILS=0
DNS_PROBE_OKS=0
DNS_PROBE_HINT=0
DNS_PROBE_EVERY=${DNS_PROBE_EVERY:-5}
DNS_PROBE_NAME=${DNS_PROBE_NAME:-github.com}
DNS_DIG=/data/data/com.termux/files/usr/bin/dig

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd] $*" >> "$LOG"; }

event() {
  local ts lines
  ts=$(date +%s)
  printf '%s|%s|%s\n' "$ts" "$1" "${2:-}" >> "$EVENTS" 2>/dev/null
  lines=$(wc -l < "$EVENTS" 2>/dev/null)
  case "$lines" in ''|*[!0-9]*) lines=0 ;; esac
  if [ "$lines" -gt 200 ]; then
    tail -n 200 "$EVENTS" > "$EVENTS.$$" 2>/dev/null && mv -f "$EVENTS.$$" "$EVENTS"
  fi
}

read_cfg() {
  # 重置默认值，避免 WebUI 删除键后继续使用上一轮的值。
  SB_PATH_PROBE=1
  SB_PATH_PROBE_FAILS=2
  PROXY_PKG=""
  PROXY_RESTART_ON_STALE=0
  VPN_SHARE_IFACE=""
  VPN_SHARE_USB=1
  [ -f "$CONF" ] && . "$CONF" 2>/dev/null
  ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
  # 与 tunshare 一致：空 = 自动从 vpnshare 状态/路由表识别 tun/wg/ppp/tap。
  if [ -n "${VPN_SHARE_IFACE:-}" ]; then
    VIF=$VPN_SHARE_IFACE
  else
    VIF=$(cut -d'|' -f2 /data/local/tmp/auto_hotspot.vpn 2>/dev/null | tr -d ' \r')
    [ -n "$VIF" ] || VIF=$(ip route show table all 2>/dev/null \
      | awk '$1 == "default" { for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) ~ /^(tun|wg|ppp|tap)[0-9]*$/) { print $(i+1); exit } }')
  fi
  VIF=$(printf '%s' "$VIF" | tr -d ' \r')
  DNS_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
  VPN_SHARE_USB=${VPN_SHARE_USB:-1}
  case "$DNS_FALLBACK" in
    ''|*[!0-9.]*|*.*.*.*.*) DNS_FALLBACK=223.5.5.5 ;;
  esac
  SB_PATH_PROBE=${SB_PATH_PROBE:-1}
  SB_PATH_PROBE_FAILS=${SB_PATH_PROBE_FAILS:-2}
  SB_FAILOPEN_DELAY=${SB_FAILOPEN_DELAY:-10}
  case "$SB_PATH_PROBE_FAILS" in ''|*[!0-9]*) SB_PATH_PROBE_FAILS=2 ;; esac
  [ "$SB_PATH_PROBE_FAILS" -ge 1 ] 2>/dev/null || SB_PATH_PROBE_FAILS=2
  PROXY_PKG=${PROXY_PKG:-}
  PROXY_RESTART_ON_STALE=${PROXY_RESTART_ON_STALE:-0}
}

# ---------------- 接口 ----------------
ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
usb_ifaces() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
    | cut -d: -f2 | tr -d ' ' \
    | while read -r i; do
        [ -n "$i" ] && case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac && echo "$i"
      done
}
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
cell_iface() {
  local i
  for i in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 \
             | grep -E '^(rmnet|ccmni|wwan|pdp|seth)[0-9_]*$'); do
case "$(ip -4 addr show dev "$i" 2>/dev/null)" in *'inet '*) true;; *) false;; esac || continue
case "$(ip route show table "$i" 2>/dev/null)" in *"default"*) true;; *) false;; esac && { echo "$i"; return 0; }
  done
  ip route show table all 2>/dev/null \
    | awk '$1 == "default" { for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) ~ /^(rmnet|ccmni|wwan|pdp)/) { print $(i+1); exit } }'
}
alias_up() { case "$(ip -4 addr show 2>/dev/null)" in *"inet $ALIAS/"*) true;; *) false;; esac; }

# ---------------- 进程 ----------------
pid_alive() {
  local p="$1" sig="${2:-}"
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  [ -z "$sig" ] && return 0
case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"$sig"*) true;; *) false;; esac
}
tunshare_alive() {
  pid_alive "$(cat /data/local/tmp/tunshare.pid 2>/dev/null)" tunshare
}
singbox_alive() {
  local p cmd
  for p in $(pidof sing-box 2>/dev/null); do
    cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$cmd" in
      *"/auto_hotspot/bin/sing-box"*|*"/tunshare/sing-box"*)
        ip link show sb0 >/dev/null 2>&1 && return 0 ;;
    esac
  done
  return 1
}
singbox_api_alive() {
  local now
  command -v curl >/dev/null 2>&1 || { SB_API_OK=1; return 0; }
  now=$(date +%s)
  [ $((now - SB_API_TS)) -ge 10 ] || return "$([ "$SB_API_OK" = 1 ] && echo 0 || echo 1)"
  SB_API_TS=$now
  if curl -sS --max-time 1 http://127.0.0.1:9090/version >/dev/null 2>&1; then
    SB_API_OK=1
  else
    SB_API_OK=0
  fi
  [ "$SB_API_OK" = 1 ]
}
dns5353_alive() {
  local p cmd
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  pid_alive "$p" dnsmasq || return 1
  # 不要写成 `tr … | grep -q`：5353 的 dnsmasq 命令行有 4KB 多（几百个 --server=），
  # 这种「写端 tr、读端 grep -q」的组合在实测里会互相等死——stabilityd 因此整个
  # 主循环停摆过一次（健康文件 21 分钟不更新，fail-open 标记再也没人清）。
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *"--port=5353"*) ;; *) return 1 ;; esac
  case "$cmd" in *"--listen-address=$ALIAS"*) ;; *) return 1 ;; esac
  if command -v ss >/dev/null 2>&1; then
case "$(    ss -lun 2>/dev/null)" in *':5353 '*) true;; *) false;; esac
  else
    grep -qi ':14F1 ' /proc/net/udp 2>/dev/null
  fi
}
# 5353 只允许一个实例：优先保留带 --server=/... 国内分流的 netmon 实例，
# 杀掉 stabilityd 直补的旧实例（旧实例可能还指着已断开的 Astrill DNS）。
dns5353_dedupe() {
  local p keep="" list=""
  for p in $(pidof dnsmasq 2>/dev/null); do
    case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"--port=5353"*) true;; *) false;; esac && list="$list $p"
  done
  set -- $list
  [ $# -le 1 ] && return 0
  for p in "$@"; do
    if case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"--server=/"*) true;; *) false;; esac; then
      keep=$p; break
    fi
  done
  [ -n "$keep" ] || keep=$1
  for p in "$@"; do
    [ "$p" = "$keep" ] && continue
    kill "$p" 2>/dev/null
    log "⚠ duplicate 5353 resolver: killed $p, kept $keep"
  done
  echo "$keep" > "$NETMON_DIR/dns.pid"
}
dns_cell_alive() {
  pid_alive "$(cat "$CELLPID" 2>/dev/null)" dnsmasq \
    && case "$(cat "/proc/$(cat "$CELLPID" 2>/dev/null)/cmdline" 2>/dev/null | tr '\0' ' ')" in *"--port=$CELLPORT"*) true;; *) false;; esac
}

# ---------------- DNS 备用实例 ----------------
start_cell_dns() {
  alias_up || { stop_cell_dns; return 0; }
  dns_cell_alive && return 0
  local old p
  old=$(cat "$CELLPID" 2>/dev/null)
  [ -n "$old" ] && kill "$old" 2>/dev/null
  rm -f "$CELLPID"
  mkdir -p "$NETMON_DIR" 2>/dev/null
  : > "$CELLLOG" 2>/dev/null
  command -v dnsmasq >/dev/null 2>&1 || { log "! dnsmasq not found; cannot start the DNS fallback instance"; return 1; }
  # dnsmasq 2.51 --no-daemon 会把 stdin 放进 select；stdin 是 /dev/null 时
  # 立刻 EOF 并 100% CPU 空转。用写端常开的 FIFO（netmon 5353 同款）。
  [ -p "$CELLFIFO" ] || { rm -f "$CELLFIFO"; mkfifo "$CELLFIFO" 2>/dev/null; }
  chmod 600 "$CELLFIFO" 2>/dev/null
  setsid dnsmasq --no-daemon --port="$CELLPORT" --listen-address="$ALIAS" \
    --bind-interfaces --no-resolv --server="${DNS_FALLBACK}#53" \
    --cache-size=1000 --user=root 0<>"$CELLFIFO" >>"$CELLLOG" 2>&1 &
  p=$!
  echo "$p" > "$CELLPID"
  CELL_TS=0; CELL_TICKS=0
  log "DNS fallback started: $ALIAS:$CELLPORT → $DNS_FALLBACK (pid $p)"
  event dns_cell_start
}
stop_cell_dns() {
  local p
  p=$(cat "$CELLPID" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  rm -f "$CELLPID"
}

# 5354 空转看门狗：dnsmasq stdin 异常时 100% CPU，历史已复现两次。
# 3 秒采样，>60 tick（约 20% 一个核）就重启实例。
cell_cpu_guard() {
  local p now a b restarted=0
  dns_cell_alive || { CELL_TS=0; CELL_TICKS=0; return 0; }
  p=$(cat "$CELLPID" 2>/dev/null)
  now=$(date +%s)
  a=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null)
  case "$a" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$CELL_TS" = 0 ]; then
    CELL_TS=$now; CELL_TICKS=$a; return 0
  fi
  if [ $((now - CELL_TS)) -lt 3 ]; then return 0; fi
  b=$a
  if [ $((b - CELL_TICKS)) -gt 60 ]; then
    log "⚠ DNS fallback on 5354 is spinning ($((b - CELL_TICKS)) ticks/3s); restarting"
    event dns_cell_spin
    kill "$p" 2>/dev/null
    rm -f "$CELLPID"
    start_cell_dns
    restarted=1
  fi
  if [ "$restarted" = 0 ]; then
    CELL_TS=$now; CELL_TICKS=$b
  fi
}

# 常驻：让兜底 DNS 从蜂窝出去（不依赖故障时的临时规则）
ensure_fallback_rule() {
  local cell
  cell=$(cell_iface)
  if [ -z "$cell" ] || ! case "$(ip route show table "$cell" 2>/dev/null)" in *"default"*) true;; *) false;; esac; then
    [ "$FB_RULE_WARNED" = 1 ] || { log "! no cellular default-route table; DNS fallback rule not installed"; FB_RULE_WARNED=1; }
    return 1
  fi
  FB_RULE_WARNED=0
case "$(ip rule 2>/dev/null)" in *"to $DNS_FALLBACK lookup $cell"*) true;; *) false;; esac && return 0
  ip rule del pref $PREF_FB 2>/dev/null
  if ip rule add pref $PREF_FB to "$DNS_FALLBACK" lookup "$cell" 2>/dev/null; then
    log "DNS fallback policy: $DNS_FALLBACK via $cell (pref $PREF_FB)"
  fi
}

# 顶层 DNAT：故障/DNS 代理异常时把客户端 :53 原子切到 5354
top_dns_clear() {
  local line
  iptables -w 5 -t nat -S PREROUTING 2>/dev/null \
    | grep -F -- '--comment ahs-dns-fb' \
    | sed 's/^-A /-D /' \
    | while read -r line; do iptables -w 5 -t nat $line 2>/dev/null; done
}
top_dns_off() {
  if [ "$TOP_ON" = "1" ]; then
    event dns_fb_off
    TOP_ON=0
  fi
  top_dns_clear
}
top_dns_on() {
  local i n=0 first
  alias_up || { top_dns_off; return 0; }
  for i in $(share_ifaces); do n=$((n + 1)); done
  # 规则已经在最前面时不要每秒重删重插：iptables 抖动本身也会耗电/唤醒 CPU
  if [ "$TOP_ON" = "1" ] && [ "$n" -gt 0 ]; then
    first=$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null | head -n $((n * 2)) | grep -c -- '--comment ahs-dns-fb')
    [ "$first" -eq $((n * 2)) ] && return 0
  fi
  # 先删再插到最前，防止 vpnshare 重下 5353 规则后抢走优先级
  top_dns_clear
  [ "$TOP_ON" = "1" ] || { event dns_fb_on; TOP_ON=1; }
  for i in $(share_ifaces); do
    iptables -w 5 -t nat -I PREROUTING 1 -i "$i" -p udp --dport 53 \
      -m comment --comment ahs-dns-fb -j DNAT --to-destination "$ALIAS:$CELLPORT" 2>/dev/null
    iptables -w 5 -t nat -I PREROUTING 1 -i "$i" -p tcp --dport 53 \
      -m comment --comment ahs-dns-fb -j DNAT --to-destination "$ALIAS:$CELLPORT" 2>/dev/null
  done
}

# ---------------- fail-open ----------------
# 20450/2001 只能由 tunshare 写。stabilityd 只写标记，不直接动客户端策略规则。
failopen_on() {
  [ -f "$FAILOPEN" ] && return 0
  printf 'dns=%s cell=%s\n' "$DNS_FALLBACK" "$(cell_iface)" > "$FAILOPEN"
  event failopen_on
  log "⚠ fail-open: marker written; tunshare (single writer) withdraws 20450"
}
failopen_off() {
  [ -f "$FAILOPEN" ] || return 0
  rm -f "$FAILOPEN"
  event failopen_off
  log "VPN/DNS recovered: fail-open off"
}

dns_refresh() {
  local now out
  now=$(date +%s)
  [ $((now - LAST_DNS)) -lt 3 ] && return 0
  LAST_DNS=$now
  [ -x "$NETMON" ] || return 0
  # netmon 的 pid 文件可能指向刚被杀的进程，先清掉再让它重新拉起
  if [ -f "$NETMON_DIR/dns.pid" ] && ! dns5353_alive; then
    rm -f "$NETMON_DIR/dns.pid"
  fi
  out=$(sh "$NETMON" dns on 2>&1)
  log "DNS proxy refreshed: ${out:-no output}"
  # netmon 有时要等自己的 tick（最长 30 秒）才真正拉起；5354 已经兜底，
  # 但尽快恢复 5353 才能让境外 DNS 回到隧道。这里只让 netmon 单写者重启，
  # 不再由 stabilityd 直补第二个 5353（1.63 断网根因）。
  if ! dns5353_alive; then
    sh "$NETMON" dns on >/dev/null 2>&1
  fi
}

# ---------------- 健康探测 ----------------
probe_vpn() {
  local now route code url why ok
  now=$(date +%s)
  PROBE_TS=$now
  if [ -z "$VIF" ] || ! ip link show "$VIF" >/dev/null 2>&1; then
    HEALTH_STATE=absent; HEALTH_CODE=""; HEALTH_WHY="no $VIF"
    write_health; return 0
  fi
  route=$(ip route get 1.1.1.1 uid 0 2>/dev/null | head -1)
  case "$route" in
    *"dev $VIF"*) : ;;
    *) HEALTH_STATE=absent; HEALTH_CODE=""; HEALTH_WHY="root not via $VIF"
       write_health; return 0 ;;
  esac
  if [ "$SB_PATH_PROBE" != "1" ]; then
    HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY="route-only"; FAILS=0
    write_health; return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY="no curl, route-only"; FAILS=0
    write_health; return 0
  fi
  ok=0; code=""; why=""
  for url in "https://www.gstatic.com/generate_204" "https://ipinfo.io/"; do
    code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null)
    why="$why ${url##*/}=${code:-timeout}"
    case "$code" in
      2??|3??|401|403|404) ok=1; break ;;
    esac
  done
  HEALTH_CODE=$code
  HEALTH_WHY=$why
  if [ "$ok" = "1" ]; then
    FAILS=0
    if [ "$HEALTH_STATE" = "down" ]; then
      OKS=$((OKS + 1))
      # 单次探测成功不足以退出 fail-open，避免边缘隧道 1 秒内来回抖
      [ "$OKS" -ge 2 ] && HEALTH_STATE=up
    else
      HEALTH_STATE=up
      OKS=0
    fi
  else
    OKS=0
    FAILS=$((FAILS + 1))
    [ "$FAILS" -ge "$SB_PATH_PROBE_FAILS" ] && HEALTH_STATE=down
  fi
  write_health
}
write_health() {
  local tmp="$HEALTH.$$"
  printf 'state=%s\nts=%s\ncode=%s\nfails=%s\nwhy=%s\n' \
    "${HEALTH_STATE:-unknown}" "$(date +%s)" "${HEALTH_CODE:-}" "${FAILS:-0}" "${HEALTH_WHY:-}" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$HEALTH"
  if [ "${HEALTH_STATE:-}" != "${LAST_HEALTH:-}" ]; then
    event "vpn_${HEALTH_STATE:-unknown}"
    LAST_HEALTH=$HEALTH_STATE
    case "$HEALTH_STATE" in
      down) : ;;
      *) DOWN_SINCE=0 ;;
    esac
    [ "$HEALTH_STATE" = "down" ] && maybe_restart_proxy
  fi
}

# P2 可选：VPN 假死时强制重启代理 App（默认关闭，需填包名）。
# 只有 tun0 仍在、探测失败（down）才触发；VPN 未连接（absent）视为用户主动关闭。
maybe_restart_proxy() {
  local pkg now last
  [ "$PROXY_RESTART_ON_STALE" = "1" ] || return 0
  [ "$HEALTH_STATE" = "down" ] || return 0
  pkg=$(printf '%s' "$PROXY_PKG" | tr -d ' \r\n')
  case "$pkg" in
    ''|android|com.android.systemui|com.android.settings|com.m.autohotspot)
      [ "$PROXY_WARNED" = 1 ] || { log "! proxy package empty or unusable; skipping stale-proxy relaunch"; PROXY_WARNED=1; }
      return 0 ;;
  esac
  printf '%s' "$pkg" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' || return 0
  pm list packages --user 0 2>/dev/null | cut -d: -f2 | grep -Fx "$pkg" >/dev/null 2>&1 || {
    [ "$PROXY_WARNED" = 1 ] || { log "! proxy app not installed: $pkg"; PROXY_WARNED=1; }
    return 0
  }
  PROXY_WARNED=0
  now=$(date +%s)
  last=$(cat "$PROXY_TS" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 120 ] || return 0
  echo "$now" > "$PROXY_TS"
  log "VPN stale: relaunching proxy app $pkg"
  event proxy_restart "$pkg"
  am force-stop "$pkg" >/dev/null 2>&1
  sleep 1
  timeout 5 monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
}

restart_tunshare() {
  local now
  now=$(date +%s)
  [ $((now - LAST_RESTART)) -ge 5 ] || return 0
  LAST_RESTART=$now
  rm -f /data/local/tmp/tunshare.pid
  setsid "$TUNSHARE" </dev/null >/dev/null 2>&1 &
  log "tunshare missing; respawned"
  event tunshare_restart
}

# DNS 主动探针（2026-12-16）：从客户端实际用的 resolver 上发一次真查询，
# 补「进程在 + 端口在 listen 就算健康」的盲区（21:17–21:28 曾 10 分钟不应答）。
dns_probe_answer() {   # $1 = 端口
  local out rc
  out=$(timeout 4 "$DNS_DIG" @"$ALIAS" -p "$1" "$DNS_PROBE_NAME" +time=1 +tries=1 +short 2>/dev/null); rc=$?
  # 注意：dig 的 "communications error to 192.168.1.1#5353: timed out" 打在 stdout！
  # 只写 *[0-9].[0-9]* 会把报错里的 IP 当成解析结果（2026-12-16 实测，探针永远成功）。
  [ "$rc" = 0 ] || return 1
  case "$out" in *';;'*) return 1 ;; esac
  printf '%s\n' "$out" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  return 0
}

# ---------------- 主循环 ----------------
if [ "${1:-}" = "stop" ]; then
  touch /data/local/tmp/stabilityd.stop
  # 先停最外层 guard，否则它会在 1 秒内把 super/child 重新拉起来。
  gp=$(cat /data/local/tmp/stabilityd.guard.pid 2>/dev/null)
  [ -n "$gp" ] && kill "$gp" 2>/dev/null
  sp=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  [ -n "$sp" ] && kill "$sp" 2>/dev/null
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  top_dns_off
  stop_cell_dns
  ip rule del pref 12550 2>/dev/null
  rm -f "$PIDF" "$FAILOPEN" "$HEALTH" /data/local/tmp/stabilityd.guard.pid /data/local/tmp/stabilityd.super.pid
  rm -rf /data/local/tmp/stabilityd.guard.lock
  log "stopped; DNS fallback and fail-open cleaned up"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if pid_alive "$old" 'stabilityd\.sh'; then exit 0; fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
trap 'top_dns_off; stop_cell_dns; ip rule del pref 12550 2>/dev/null; rm -f "$PIDF"; exit 0' TERM INT
read_cfg
log "started (probe=$SB_PATH_PROBE fallback=$DNS_FALLBACK)"
event stability_start

while true; do
  read_cfg
  now=$(date +%s)

  start_cell_dns
  cell_cpu_guard
  ensure_fallback_rule

  ts_ok=0; sb_ok=0
  tunshare_alive && ts_ok=1
  singbox_alive && singbox_api_alive && sb_ok=1
  [ "$ts_ok" = 1 ] || restart_tunshare
  # sing-box 死掉时只写 fail-open 标记；20450/2001 的撤除由 tunshare 单写者完成。

  # 健康时 2 秒探测；已经 down/absent 后降频到 5 秒，避免对着死隧道持续发请求。
  probe_iv=2
  [ "${HEALTH_STATE:-}" = "up" ] || probe_iv=5
  if [ $((now - PROBE_TS)) -ge "$probe_iv" ]; then
    probe_vpn
  fi

  d53=0
  dns5353_dedupe
  alias_up && dns5353_alive && d53=1
  if [ "$d53" = 0 ] && alias_up; then
    # 5353 的唯一所有者是 netmon；这里只请求它重启，不直补第二个实例。
    sh "$NETMON" dns on >/dev/null 2>&1
  fi

  need=0
  case "${HEALTH_STATE:-}" in
    down)
      now=$(date +%s)
      [ "$DOWN_SINCE" = 0 ] && DOWN_SINCE=$now
      # Astrill/慢速隧道一次 5 秒探测失败不等于死；先保留中转，
      # 连续 down 超过 SB_FAILOPEN_DELAY 才撤 20450，避免 PC 每几秒断一次。
      [ $((now - DOWN_SINCE)) -ge "${SB_FAILOPEN_DELAY:-10}" ] && need=1
      ;;
    "") need=1 ;;
  esac
  [ "$ts_ok" = 0 ] || [ "$sb_ok" = 0 ] && need=1
  need_dns=0
  case "${HEALTH_STATE:-}" in
    up) : ;;
    *) need_dns=1 ;;
  esac
  [ "$d53" = 0 ] && alias_up && need_dns=1

  # ---- DNS 主动探针：客户端实际用的 192.168.1.1:5353 能不能应答？----
  if [ -x "$DNS_DIG" ] && [ $((now - DNS_PROBE_TS)) -ge "$DNS_PROBE_EVERY" ] && alias_up; then
    DNS_PROBE_TS=$now
    if dns_probe_answer 5353; then
      if [ "$DNS_PROBE_FAILS" -gt 0 ] || [ "$DNS_PROBE_HINT" = 1 ]; then
        log "DNS probe: 5353 answers again (after $DNS_PROBE_FAILS fails, hint=$DNS_PROBE_HINT)"
        event dns_probe_ok
      fi
      DNS_PROBE_FAILS=0
      DNS_PROBE_HINT=0
      if [ $((now - DNS_PROBE_LAST_OK_LOG)) -ge 60 ]; then
        DNS_PROBE_LAST_OK_LOG=$now
        log "DNS probe ok (5353 answered, fails since last: $DNS_PROBE_OKS)"
        DNS_PROBE_OKS=0
      fi
    else
      DNS_PROBE_FAILS=$((DNS_PROBE_FAILS + 1))
      DNS_PROBE_OKS=0
      if [ "$DNS_PROBE_FAILS" = 2 ]; then
        log "⚠ DNS probe failed x2 ($ALIAS:5353 no answer) → restart netmon dnsmasq"
        event dns_probe_fail
        sh "$NETMON" dns off >/dev/null 2>&1
        sleep 1
        sh "$NETMON" dns on >/dev/null 2>&1
      elif [ "$DNS_PROBE_FAILS" -ge 4 ] && [ "$DNS_PROBE_HINT" != 1 ]; then
        DNS_PROBE_HINT=1
        log "⚠ DNS probe still failing after restart → client DNS to fallback $ALIAS:5354 (cellular)"
        event dns_probe_fallback
      fi
    fi
    if [ "$DNS_PROBE_HINT" = 1 ] && ! dns_probe_answer 5354; then
      log "⚠ DNS probe: fallback 5354 also not answering"
    fi
  fi
  [ "$DNS_PROBE_HINT" = 1 ] && need_dns=1

  # Tethering 重建会覆盖 netd tether DNS；每 5 秒重放一次 DHCP option6。
  if [ $((now - DHCPDNS_TS)) -ge 5 ]; then
    DHCPDNS_TS=$now
    [ -x "$MODDIR/tools/dhcpdns.sh" ] && sh "$MODDIR/tools/dhcpdns.sh" ensure >/dev/null 2>&1
  fi

  # VIP 固定入口：只在启用或还留有状态时运行，默认关闭不碰 iptables。
  if [ $((now - VIP_TS)) -ge 5 ]; then
    VIP_TS=$now
    if grep -q '^VIP_FORWARD=1' "$CONF" 2>/dev/null || [ -f /data/local/tmp/ah_vip.state ]; then
      [ -x "$MODDIR/tools/vipmap.sh" ] && sh "$MODDIR/tools/vipmap.sh" ensure >/dev/null 2>&1
    fi
  fi

  if [ "$need" = 1 ]; then
    failopen_on
  elif [ "${HEALTH_STATE:-}" = "up" ]; then
    failopen_off
  else
    # absent = 没有 VPN。客户端仍应走 sb0 直连，不能每秒撤 20450/2001；
    # 但 DNS 必须切到蜂窝兜底。只写 marker，不碰客户端策略规则。
    if [ ! -f "$FAILOPEN" ]; then
      printf 'dns=%s cell=%s\n' "$DNS_FALLBACK" "$(cell_iface)" > "$FAILOPEN"
      event dns_fb_on
    fi
  fi
  if [ "$need_dns" = 1 ] && alias_up; then top_dns_on; else top_dns_off; fi

  # 数据面/DNS 状态变化时立刻让 netmon 重载上游，不等 30 秒 tick
  if [ "$need" != "$LAST_NEED" ]; then
    LAST_NEED=$need
    dns_refresh
  fi

  # 全健康时 2 秒一轮，减少 1 秒循环的常驻开销；down/absent 仍 1 秒，
  # 不牺牲故障恢复速度。
  if [ "${HEALTH_STATE:-}" = "up" ] && [ "$need" = 0 ] && [ "$need_dns" = 0 ]; then
    sleep 2
  else
    sleep 1
  fi
done
