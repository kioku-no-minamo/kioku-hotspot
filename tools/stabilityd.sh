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
VIF=tun0
DNS_FALLBACK=223.5.5.5
SB_PATH_PROBE=1
SB_PATH_PROBE_FAILS=1
PROXY_PKG=""
PROXY_RESTART_ON_STALE=0

PROBE_TS=0
FAILS=0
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
  [ -f "$CONF" ] && . "$CONF" 2>/dev/null
  ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
  VIF=${VPN_SHARE_IFACE:-tun0}
  [ -n "$VIF" ] || VIF=tun0
  DNS_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
  case "$DNS_FALLBACK" in
    ''|*[!0-9.]*|*.*.*.*.*) DNS_FALLBACK=223.5.5.5 ;;
  esac
  SB_PATH_PROBE=${SB_PATH_PROBE:-1}
  SB_PATH_PROBE_FAILS=${SB_PATH_PROBE_FAILS:-1}
  case "$SB_PATH_PROBE_FAILS" in ''|*[!0-9]*) SB_PATH_PROBE_FAILS=1 ;; esac
  [ "$SB_PATH_PROBE_FAILS" -ge 1 ] 2>/dev/null || SB_PATH_PROBE_FAILS=1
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
        [ -n "$i" ] && ip -4 addr show dev "$i" 2>/dev/null | grep -q 'inet ' && echo "$i"
      done
}
share_ifaces() {
  local list="" i
  i=$(ap_iface); [ -n "$i" ] && list="$i"
  for i in $(usb_ifaces); do
    case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
  done
  echo $list
}
cell_iface() {
  local i
  for i in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 \
             | grep -E '^(rmnet|ccmni|wwan|pdp|seth)[0-9_]*$'); do
    ip -4 addr show dev "$i" 2>/dev/null | grep -q 'inet ' || continue
    ip route show table "$i" 2>/dev/null | grep -q '^default' && { echo "$i"; return 0; }
  done
  ip route show table all 2>/dev/null \
    | awk '$1 == "default" { for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) ~ /^(rmnet|ccmni|wwan|pdp)/) { print $(i+1); exit } }'
}
alias_up() { ip -4 addr show 2>/dev/null | grep -q "inet $ALIAS/"; }

# ---------------- 进程 ----------------
pid_alive() {
  local p="$1" sig="${2:-}"
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  [ -z "$sig" ] && return 0
  tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "$sig"
}
tunshare_alive() {
  pid_alive "$(cat /data/local/tmp/tunshare.pid 2>/dev/null)" tunshare
}
singbox_alive() {
  pidof sing-box >/dev/null 2>&1 && ip link show sb0 >/dev/null 2>&1
}
dns5353_alive() {
  local p
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  pid_alive "$p" dnsmasq && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q -- '--port=5353'
}
dns_cell_alive() {
  pid_alive "$(cat "$CELLPID" 2>/dev/null)" dnsmasq \
    && tr '\0' ' ' < "/proc/$(cat "$CELLPID" 2>/dev/null)/cmdline" 2>/dev/null | grep -q -- "--port=$CELLPORT"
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
  command -v dnsmasq >/dev/null 2>&1 || { log "! dnsmasq 不存在，DNS 备用实例无法启动"; return 1; }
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
  log "DNS 备用实例启动：$ALIAS:$CELLPORT → $DNS_FALLBACK（pid $p）"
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
    log "⚠ DNS 备用实例 5354 CPU 空转（$((b - CELL_TICKS)) ticks/3s），重启"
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
  if [ -z "$cell" ] || ! ip route show table "$cell" 2>/dev/null | grep -q '^default'; then
    [ "$FB_RULE_WARNED" = 1 ] || { log "! 找不到蜂窝默认路由表，DNS 兜底规则未下发"; FB_RULE_WARNED=1; }
    return 1
  fi
  FB_RULE_WARNED=0
  ip rule 2>/dev/null | grep -q "to $DNS_FALLBACK lookup $cell" && return 0
  ip rule del pref $PREF_FB 2>/dev/null
  if ip rule add pref $PREF_FB to "$DNS_FALLBACK" lookup "$cell" 2>/dev/null; then
    log "DNS 兜底策略：$DNS_FALLBACK via $cell（pref $PREF_FB）"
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
  local i
  alias_up || { top_dns_off; return 0; }
  # 每次先删再插到最前，防止 vpnshare 重下 5353 规则后抢走优先级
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
clear_client_rules() {
  ip rule 2>/dev/null | grep -q '^20450:' || { ip route flush table 2001 2>/dev/null; return 0; }
  while ip rule del pref 20450 2>/dev/null; do :; done
  ip route flush table 2001 2>/dev/null
}
failopen_on() {
  clear_client_rules
  [ -f "$FAILOPEN" ] && return 0
  printf 'dns=%s cell=%s\n' "$DNS_FALLBACK" "$(cell_iface)" > "$FAILOPEN"
  event failopen_on
  log "⚠ fail-open：客户端回直连（20450 已撤）"
}
failopen_off() {
  [ -f "$FAILOPEN" ] || return 0
  rm -f "$FAILOPEN"
  event failopen_off
  log "VPN/DNS 恢复：fail-open 关闭"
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
  log "DNS 代理刷新：${out:-无输出}"
  # netmon 有时要等自己的 tick（最长 30 秒）才真正拉起；5354 已经兜底，
  # 但尽快恢复 5353 才能让境外 DNS 回到隧道。这里直接补一个 5353 实例。
  if ! dns5353_alive; then
    start_5353
  fi
}

# 兜底启动 5353：优先隧道 DNS，故障/无隧道时用蜂窝 DNS。正常情况下由 netmon
# 管理；只有 netmon 在 3 秒内还没恢复时才走到这里。
start_5353() {
  local p up
  alias_up || return 0
  dns5353_alive && return 0
  # 用 pidof 找真正的 dnsmasq；不能用 ps|awk 匹配自己命令行里的模式串
  for p in $(pidof dnsmasq 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q -- '--port=5353'; then
      echo "$p" > "$NETMON_DIR/dns.pid"
      return 0
    fi
  done
  up=$(cut -d'|' -f5 /data/local/tmp/auto_hotspot.vpn 2>/dev/null | tr -d ' \r\t')
  case "$up" in
    ''|auto|off|none) up="$DNS_FALLBACK" ;;
  esac
  [ -f "$FAILOPEN" ] && up="$DNS_FALLBACK"
  mkdir -p "$NETMON_DIR" 2>/dev/null
  [ -p "$NETMON_DIR/dns.fifo" ] || { rm -f "$NETMON_DIR/dns.fifo"; mkfifo "$NETMON_DIR/dns.fifo" 2>/dev/null; }
  chmod 600 "$NETMON_DIR/dns.fifo" 2>/dev/null
  setsid dnsmasq --no-daemon --port=5353 --listen-address="$ALIAS" \
    --bind-interfaces --no-resolv --server="${up}#53" \
    --cache-size=1000 --log-queries --user=root 0<>"$NETMON_DIR/dns.fifo" >>"$NETMON_DIR/dns.log" 2>&1 &
  p=$!
  echo "$p" > "$NETMON_DIR/dns.pid"
  log "5353 未恢复，已直接拉起（上游 $up，pid $p）"
  event dns_restart
}

# ---------------- 健康探测 ----------------
probe_vpn() {
  local now route code url why ok
  now=$(date +%s)
  PROBE_TS=$now
  if ! ip link show "$VIF" >/dev/null 2>&1; then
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
  ok=0; code=""; why=""
  for url in "https://www.gstatic.com/generate_204" "https://ipinfo.io/"; do
    code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 2 "$url" 2>/dev/null)
    why="$why ${url##*/}=${code:-timeout}"
    case "$code" in
      2??|3??|401|403|404) ok=1; break ;;
    esac
  done
  HEALTH_CODE=$code
  HEALTH_WHY=$why
  if [ "$ok" = "1" ]; then
    FAILS=0; HEALTH_STATE=up
  else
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
      [ "$PROXY_WARNED" = 1 ] || { log "! 代理包名为空或不可用，跳过假死重启"; PROXY_WARNED=1; }
      return 0 ;;
  esac
  printf '%s' "$pkg" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' || return 0
  pm list packages --user 0 2>/dev/null | cut -d: -f2 | grep -Fx "$pkg" >/dev/null 2>&1 || {
    [ "$PROXY_WARNED" = 1 ] || { log "! 代理应用未安装：$pkg"; PROXY_WARNED=1; }
    return 0
  }
  PROXY_WARNED=0
  now=$(date +%s)
  last=$(cat "$PROXY_TS" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 120 ] || return 0
  echo "$now" > "$PROXY_TS"
  log "VPN 假死：重启代理应用 $pkg"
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
  setsid "$TUNSHARE" >/dev/null 2>&1 &
  log "tunshare 不在，已重新拉起"
  event tunshare_restart
}

# ---------------- 主循环 ----------------
if [ "${1:-}" = "stop" ]; then
  touch /data/local/tmp/stabilityd.stop
  sp=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  [ -n "$sp" ] && kill "$sp" 2>/dev/null
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] && kill "$p" 2>/dev/null
  top_dns_off
  stop_cell_dns
  ip rule del pref 12550 2>/dev/null
  rm -f "$PIDF" "$FAILOPEN" "$HEALTH"
  log "已停止并清理 DNS 备用实例/fail-open"
  exit 0
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if pid_alive "$old" stabilityd; then exit 0; fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
trap 'top_dns_off; stop_cell_dns; ip rule del pref 12550 2>/dev/null; rm -f "$PIDF"; exit 0' TERM INT
read_cfg
log "启动（probe=$SB_PATH_PROBE fallback=$DNS_FALLBACK）"
event stability_start

while true; do
  read_cfg
  now=$(date +%s)

  start_cell_dns
  cell_cpu_guard
  ensure_fallback_rule

  ts_ok=0; sb_ok=0
  tunshare_alive && ts_ok=1
  singbox_alive && sb_ok=1
  [ "$ts_ok" = 1 ] || restart_tunshare
  if [ "$sb_ok" = 0 ]; then
    clear_client_rules
  fi

  # 2 秒探测一次；curl 最多 2 秒 × 2 个目标
  if [ $((now - PROBE_TS)) -ge 2 ]; then
    probe_vpn
  fi

  d53=0
  alias_up && dns5353_alive && d53=1
  if [ "$d53" = 0 ] && alias_up; then
    # 不等 netmon 的 tick/pid 状态：直接补 5353，保证 DNS 代理挂了也能立刻恢复
    start_5353
  fi

  need=0
  [ "${HEALTH_STATE:-}" = "up" ] || need=1
  [ "$ts_ok" = 0 ] || [ "$sb_ok" = 0 ] && need=1
  need_dns=0
  [ "$need" = 1 ] && need_dns=1
  [ "$d53" = 0 ] && alias_up && need_dns=1

  if [ "$need" = 1 ]; then failopen_on; else failopen_off; fi
  if [ "$need_dns" = 1 ] && alias_up; then top_dns_on; else top_dns_off; fi

  # 数据面/DNS 状态变化时立刻让 netmon 重载上游，不等 30 秒 tick
  if [ "$need" != "$LAST_NEED" ]; then
    LAST_NEED=$need
    dns_refresh
  fi

  sleep 1
done
