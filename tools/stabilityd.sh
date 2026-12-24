#!/system/bin/sh
# stabilityd —— VPN/DNS 决策控制器 + 客户端视角探针（docs/27 §P0-2 / P0-4）
#
# 它不再直接写 iptables / ip rule（那是 tools/netctl.sh 的唯一职责），也不写 vpn.health /
# tunshare.failopen 这些"存在即信号"的文件：所有结论写进版本化状态 /data/local/tmp/ah_state/net.json，
# 由 netctl 读它计算期望规则。决策本身是纯函数 tools/decide.sh（有离线单测 tests/test_decide.sh）。
#
# 每个循环（健康 2s / 异常 1s）做这些事：
#   1. VPN 健康探测（经上游隧道接口；路由 + curl 主动探测；down 有迟滞，恢复要连续 2 次 OK）
#   2. DNS 主动探针（客户端实际用的 192.168.1.1:5353 是否"答对" one.one.one.one → 1.1.1.1/1.0.0.1）
#      + 5354 实例生命周期（1.78 起只作应急 base（proxy 不在时）/ CPU 看门狗对象，不再有客户端顶层 DNAT；
#        常驻但不接客户端流量，仍受 cpu-restart / spin 看门狗管理）
#      + 首次彻底失败（UDP+TCP 都不对）→ 置 dns_hint/dns_failover（诊断/UI）并立即（30s 冷却）
#        异步请 netmon 重启 5353；fail_open 切换时也请 netmon 重启以切换主上游
#      + 消费 cpuwatch 的 dns-cell.cpu-restart 请求：校验 pidfile + cmdline 后重启 5354
#   3. 客户端视角路径探针（从真实客户端地址 `ip route get ... from <client> iif <iface>` 看是否进 sb0）
#   4. VIP 探针（启用时：VIP DNAT 规则在不在 + 目标 ping 得通；规则注释 ahctl-vip，
#      兼容旧 ah-vip），只记状态，不据此 fail-open
#   5. 调 decide.sh → fail_open / dns_failover → 写 net.json → 通知 netctl reconcile
#
# 不做：规则/路由的直接写入（netctl）、重启 tunshare（supervisor）、禁厂商服务、改 Android resolver。

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
CONF="$MODDIR/config.conf"
[ -f "$CONF" ] && . "$CONF" 2>/dev/null
[ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
[ -n "${AH_LOG:-}" ] || AH_LOG=/data/local/tmp/auto_hotspot.log
[ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR="$MODDIR/conf/schema"
. "$MODDIR/tools/state.sh"
. "$MODDIR/tools/netlib.sh"
nl_defaults

LOG=$AH_LOG
PIDF=/data/local/tmp/stabilityd.pid
# 注意：不要叫 NETMON —— config.conf 的 NETMON=1 是流量统计开关，read_cfg() 每次
# source 配置都会把它覆盖成 "1"，导致 `sh "$NETMON" dns restart` 变成 `sh 1 ...`
# 静默失败（2026-12-17 12:22 P1-8 事故）。路径类内部变量统一以 _SH 结尾，并在
# read_cfg() 里用 local 影子保护（见该函数）。
NETMON_SH="$MODDIR/tools/netmon.sh"
NETCTL="$MODDIR/tools/netctl.sh"
DECIDE="$MODDIR/tools/decide.sh"
NETMON_DIR=/data/local/tmp/ah_net
CELLPID="$NETMON_DIR/dns-cell.pid"
CELLLOG="$NETMON_DIR/dns-cell.log"
CELLFIFO="$NETMON_DIR/dns-cell.fifo"
# cpuwatch 的 5354 CPU 重启请求（内容 = 期望的 5354 pid）；stabilityd 负责消费并重启。
CELL_CPU_REQ="$NETMON_DIR/dns-cell.cpu-restart"
CELL_CPU_REQ_WORK="$NETMON_DIR/dns-cell.cpu-restart.take.$$"
DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"   # 独立冻结看门狗写的时间戳（主循环据此避免重复重启）
# 1.82：T 冻结竞态去重——主循环 early-T 与独立看门狗常在同一秒都发现 T，曾各发一次
# netmon dns restart（22:38 实测同秒 2 次）。dns_restart_claim 用 set -C(noclobber) 原子占位，
# 3s 内先到者写 DNS_RESTART_REQ 并重启，后来者跳过（真正失败超过 3s 仍可再次请求）。
DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"
DNS_RESTART_CLAIM_WINDOW=${DNS_RESTART_CLAIM_WINDOW:-3}
PROC=${AH_PROC:-/proc}      # 只用于 dns5353_stopped()；测试可指向假 proc
# 5354 的 pid/cmdline 校验默认读 /proc；STABILITYD_PROC 仅离线测试覆盖。
CELL_PROC=${STABILITYD_PROC:-/proc}
CELLPORT=${DNS_FALLBACK_PORT:-5354}
ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
DNS_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
DNS_DIG=${DNS_DIG:-/data/data/com.termux/files/usr/bin/dig}
VIP_STATE=/data/local/tmp/ah_vip.state
DNS_PROBE_EVERY=${DNS_PROBE_EVERY:-1}     # 1s 一次（1.79 起；配合 1s 主循环 + 首个失败即重启 + 重启完成 wake → ≤5s 恢复）
DNS_PROBE_NAME=${DNS_PROBE_NAME:-one.one.one.one}
DNS_PROBE_EXPECT=${DNS_PROBE_EXPECT:-"1.1.1.1 1.0.0.1"}
DNS_RESTART_AFTER=${DNS_RESTART_AFTER:-2}  # 非 T：连续 2 次失败（每次失败含 0.3s 复检）才重启 5353；T 冻结仍立即
DNS_HINT_AFTER=${DNS_HINT_AFTER:-1}        # 首次彻底失败 → dns_hint/dns_failover=1（仅诊断/UI，不改客户端 DNAT）
DNS_RESTART_COOLDOWN=${DNS_RESTART_COOLDOWN:-30}
# 重启 5353 后的探针宽限（1.79）：冷缓存/新进程首查可能 >1s，不能立刻当失败触发
# force_fb/再重启（13:57 实测：重启后隧道上游首查 1s 超时 → 误切 223.5.5.5 多花 2s）。
# 宽限期内首次失败只记一条日志并下一拍重试；不计数、不 fallback、不重启。
DNS_RESTART_GRACE=${DNS_RESTART_GRACE:-5}
DNS_FO_DEBOUNCE=${DNS_FO_DEBOUNCE:-3}      # fail_open 0↔1 引起的 5353 重启去抖（秒）；与探针冷却独立
# fail-open 退出确认（2.05 后续）：decide 允许退出 latch 时先写 fail_open=0 让 netctl 装回隧道路由，
# 但保持 latch 并用 relay 期望复测路径；确认 20450+sb0 生效后才宣告 recovered/切回隧道 DNS。
FAILOPEN_RECOVER_TIMEOUT=${FAILOPEN_RECOVER_TIMEOUT:-120}
# 健康驱动的上游 failover（dnsmasq 2.51 多 default server 会卡死，不能用多 --server）：
# 探针连续失败 ≥ DNS_FALLBACK_AFTER 次 → 写 ah_net/dns.force_fb（now+TTL）→ 重启 5353，
# netmon dns_upstream() 改返回 VPN_SHARE_DNS_FALLBACK；TTL 过期后下一次 tick/重启回隧道 DNS。
DNS_FALLBACK_AFTER=${DNS_FALLBACK_AFTER:-3}  # 1.80：fails 不在重启时清零；2 次失败重启后仍失败（fails=3）才切 223.5.5.5
DNS_FALLBACK_TTL=${DNS_FALLBACK_TTL:-120}
# 1.80：S 状态挂死快速检测（12:22 事故签名：进程 S、Recv-Q 堆积、不再读 socket）。
# 看门狗每 0.5s 读一次 192.168.1.1:5353 的 UDP Recv-Q，连续 4 次(≈2s) ≥512 字节 → 视为挂死并重启。
DNS_WATCH_Q_BYTES=${DNS_WATCH_Q_BYTES:-512}
DNS_WATCH_Q_CHECKS=${DNS_WATCH_Q_CHECKS:-4}
# 系统 dns_tether 已被 dhcpdns ensure 停掉；若它重生，每 ~2s 的快速 guard 调 ensure 写 DHCP DNS 再停。
DNS_TETHER_GUARD_EVERY=${DNS_TETHER_GUARD_EVERY:-8}
PATH_PROBE_EVERY=${PATH_PROBE_EVERY:-3}
VIP_PROBE_EVERY=${VIP_PROBE_EVERY:-15}
NETCTL_EVERY=${NETCTL_EVERY:-4}
EDGE_OKS=${EDGE_RECOVER_OKS:-2}

VIF=""
SB_UID=0
SB_PATH_CHECK=1
SB_PATH_PROBE=1
SB_PATH_PROBE_FAILS=2
SB_FAILOPEN_DELAY=10
PROXY_PKG=""
PROXY_RESTART_ON_STALE=0

PROBE_TS=0
FAILS=0
OKS=0
DOWN_SINCE=0
SB_API_TS=0
SB_API_OK=1
HEALTH_STATE=unknown
HEALTH_CODE=""
HEALTH_WHY=""
HEALTH_TS=0
LAST_HEALTH=""
LAST_HEALTH_EVT=""

DNS_PROBE_TS=0
DNS_PROBE_FAILS=0
DNS_PROBE_OKS=0
DNS_PROBE_HINT=0
DNS_PROBE_STATE=unknown
DNS_ANSWER=""
LAST_DNS_RESTART=0
DNS_RESTART_PENDING=0
DNS_GRACE_UNTIL=0
LAST_DNS_FO_RESTART=0
LAST_DNS_OK_LOG=0
LAST_DNS_ON=0

PATH_TS=0
PATH_OK=1
PATH_WHY=""
CLIENT_PATH=unknown
CLIENT_SRC=""
PATH_FAILS=0

VIP_TS=0
VIP_OK=1
VIP_TARGET=""
VIP_LAST_OK=1

FAILOPEN_LATCH=0
FAILOPEN_RECOVERING=0
FAILOPEN_RECOVER_START=0
FAILOPEN_RECOVER_EVENT=""
LAST_FAILOPEN=0
LAST_DNSFO=0
LAST_NC_TS=0
LAST_NC_SIG=""
LAST_CFG_TS=0
CFG_SIG=""

IFACES=""
ALIAS_UP=0
CELL_TICKS=0
CELL_TS=0
WOKE=0

log() { echo "[$(date '+%m-%d %H:%M:%S')] [stabilityd] $*" >> "$LOG"; }
event() { state_event "$1" "${2:-}" 2>/dev/null; }

read_cfg() {
  # P1-8：config.conf 的键和 stabilityd 内部变量在同一 shell 里，直接 `. "$CONF"` 时
  # 同名键会把内部值覆盖（事故：NETMON=1 覆盖 netmon.sh 路径，重启变 `sh 1 dns restart`）。
  # 这里把「非配置键」的内部路径/状态变量声明为 local：source 的赋值只落在局部，
  # 不会动全局；真正的配置键（SB_*/DNS_*_AFTER/VPN_SHARE_*/PHONE_ALIAS_IP/...）照旧
  # 写全局。已知唯一同名键是 NETMON（已改名 NETMON_SH 并不再使用）；新增内部变量时
  # 请把名字加进这个 local 列表，避免再次被将来的配置键覆盖。
  local NETMON NETMON_DIR NETMON_SH NETCTL DECIDE LOG PIDF \
    CELLPID CELLLOG CELLFIFO CELL_CPU_REQ CELL_CPU_REQ_WORK CELL_PROC \
    VIP_STATE IFACES VIF ALIAS_UP P_TUN_READY FO DNSFO LATCH_NEXT DNOTE \
    PROBE_TS FAILS OKS DOWN_SINCE SB_API_TS SB_API_OK HEALTH_STATE HEALTH_CODE \
    HEALTH_WHY HEALTH_TS LAST_HEALTH LAST_HEALTH_EVT DNS_PROBE_TS DNS_PROBE_FAILS \
    DNS_PROBE_OKS DNS_PROBE_HINT DNS_PROBE_STATE DNS_PROBE_RAW DNS_ANSWER DNS_DIG \
    LAST_DNS_RESTART DNS_RESTART_PENDING DNS_RESTART_GRACE DNS_GRACE_UNTIL LAST_DNS_FO_RESTART LAST_DNS_OK_LOG DNS_FORCE_FB PROC \
    DNS_WATCH_RESTART DNS_WATCH_PID DNS_WATCH_Q_BYTES DNS_WATCH_Q_CHECKS DNS_TETHER_GUARD_EVERY \
    LAST_DNS_ON PATH_TS PATH_OK PATH_WHY CLIENT_PATH CLIENT_SRC PATH_FAILS \
    VIP_TS VIP_OK VIP_TARGET VIP_LAST_OK FAILOPEN_LATCH FAILOPEN_RECOVERING FAILOPEN_RECOVER_START \
    FAILOPEN_RECOVER_TIMEOUT FAILOPEN_RECOVER_EVENT LAST_FAILOPEN LAST_DNSFO \
    LAST_NC_TS LAST_NC_SIG LAST_CFG_TS CFG_SIG WOKE EDGE_OKS PROXY_WARNED
  SB_PATH_PROBE=1
  SB_PATH_PROBE_FAILS=2
  SB_FAILOPEN_DELAY=10
  PROXY_PKG=""
  PROXY_RESTART_ON_STALE=0
  VPN_SHARE_IFACE=""
  VPN_SHARE_USB=1
  SB_PATH_CHECK=1
  [ -f "$CONF" ] && . "$CONF" 2>/dev/null
  ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
  DNS_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
  CELLPORT=${DNS_FALLBACK_PORT:-5354}
  case "$DNS_FALLBACK" in
    ''|*[!0-9.]*|*.*.*.*.*) DNS_FALLBACK=223.5.5.5 ;;
  esac
  VPN_SHARE_USB=${VPN_SHARE_USB:-1}
  SB_PATH_CHECK=${SB_PATH_CHECK:-1}
  case "$SB_PATH_CHECK" in 0|1) ;; *) SB_PATH_CHECK=1 ;; esac
  SB_PATH_PROBE=${SB_PATH_PROBE:-1}
  case "$SB_PATH_PROBE_FAILS" in ''|*[!0-9]*) SB_PATH_PROBE_FAILS=2 ;; esac
  [ "$SB_PATH_PROBE_FAILS" -ge 1 ] 2>/dev/null || SB_PATH_PROBE_FAILS=2
  case "$SB_FAILOPEN_DELAY" in ''|*[!0-9]*) SB_FAILOPEN_DELAY=10 ;; esac
  PROXY_PKG=${PROXY_PKG:-}
  PROXY_RESTART_ON_STALE=${PROXY_RESTART_ON_STALE:-0}
}

# ---------------- 进程 ----------------
tunshare_alive() {
  nl_pid_alive "$(cat /data/local/tmp/tunshare.pid 2>/dev/null)" tunshare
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
# 5353 的 dnsmasq：pid 活着 + 命令行对 + 端口真的在 listen
dns5353_alive() {
  local p cmd
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  nl_pid_alive "$p" dnsmasq || return 1
  cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
  case "$cmd" in *"--port=5353"*) ;; *) return 1 ;; esac
  case "$cmd" in *"--listen-address=$ALIAS"*) ;; *) return 1 ;; esac
  if command -v ss >/dev/null 2>&1; then
    case "$(ss -lun 2>/dev/null)" in *':5353 '*) true;; *) false;; esac
  else
    grep -qi ':14F1 ' /proc/net/udp 2>/dev/null
  fi
}
# 5354 实例存活判定：pid 是 dnsmasq 且带 --port=$CELLPORT。
# CELL_PROC 默认 /proc，仅离线测试覆盖。
dns_cell_pid_alive() {
  local p="$1" cmd
  case "$p" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -d "$CELL_PROC/$p" ] || return 1
  [ -r "$CELL_PROC/$p/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' < "$CELL_PROC/$p/cmdline" 2>/dev/null)
  case "$cmd" in *dnsmasq*) ;; *) return 1 ;; esac
  case "$cmd" in *"--port=$CELLPORT"*) return 0 ;; esac
  return 1
}
dns_cell_alive() {
  dns_cell_pid_alive "$(cat "$CELLPID" 2>/dev/null)"
}

# TERM → 短暂等待 → KILL（SIGSTOP 的进程 TERM 不生效，必须先拉回再杀）
kill_pid_force() {
  local p="$1" i=0
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 0
  kill -CONT "$p" 2>/dev/null
  kill -TERM "$p" 2>/dev/null
  while [ "$i" -lt 10 ] && [ -d "/proc/$p" ]; do
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null
  return 0
}

# ---------------- 5354 蜂窝兜底 DNS ----------------
start_cell_dns() {
  nl_alias_up || { stop_cell_dns; return 0; }
  dns_cell_alive && return 0
  local old p
  old=$(cat "$CELLPID" 2>/dev/null)
  [ -n "$old" ] && kill_pid_force "$old"
  rm -f "$CELLPID"
  mkdir -p "$NETMON_DIR" 2>/dev/null
  : > "$CELLLOG" 2>/dev/null
  command -v dnsmasq >/dev/null 2>&1 || { log "! dnsmasq not found; cannot start the DNS fallback instance"; return 1; }
  # 2.05：不用 --no-daemon（debug 模式会在唯一主循环同步处理 TCP DNS，TCP 读阻塞时
  # 5354 也会 S-hang）。--keep-in-foreground 才是正常前台模式，TCP 连接由 dnsmasq
  # fork 子进程处理。FIFO 写端常开保留（旧 2.51 回退兼容，防 stdin EOF 空转）；
  # 系统 2.51 Android 版不支持 --log-facility（日志走 Android log），这里不传。
  # --pid-file 用独立文件：Android 没有 /var/run，也不能和 shell 的 dns-cell.pid 混用。
  [ -p "$CELLFIFO" ] || { rm -f "$CELLFIFO"; mkfifo "$CELLFIFO" 2>/dev/null; }
  chmod 600 "$CELLFIFO" 2>/dev/null
  setsid dnsmasq --keep-in-foreground --pid-file="$NETMON_DIR/dnsmasq-cell.pid" \
    --port="$CELLPORT" --listen-address="$ALIAS" \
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
  [ -n "$p" ] && kill_pid_force "$p"
  rm -f "$CELLPID"
}
# 5354 空转看门狗（3 秒采样，>60 tick 约 20% 一个核就重启）。
# 与 cell_cpu_request 共用同一套 pid/cmdline 校验，且请求处理在 guard 之前：
#   - 请求重启后 CELL_TS/CELL_TICKS 已归零 → 本轮 guard 只重建基线，不会再重启一次；
#   - guard 若先因空转重启了旧 pid → 下一轮遗留请求的 pid 与 pidfile 不符，按 stale 忽略。
# 所以两个入口同时存在也只会重启一次。
cell_cpu_guard() {
  local p now a b
  dns_cell_alive || { CELL_TS=0; CELL_TICKS=0; return 0; }
  p=$(cat "$CELLPID" 2>/dev/null)
  now=$(date +%s)
  a=$(awk '{print $14 + $15}' "$CELL_PROC/$p/stat" 2>/dev/null)
  case "$a" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$CELL_TS" = 0 ]; then
    CELL_TS=$now; CELL_TICKS=$a; return 0
  fi
  [ $((now - CELL_TS)) -ge 3 ] || return 0
  b=$a
  if [ $((b - CELL_TICKS)) -gt 60 ]; then
    log "⚠ DNS fallback on $CELLPORT is spinning ($((b - CELL_TICKS)) ticks/3s); restarting"
    event dns_cell_spin
    kill_pid_force "$p"
    rm -f "$CELLPID"
    start_cell_dns
    CELL_TS=0; CELL_TICKS=0
  else
    CELL_TS=$now; CELL_TICKS=$b
  fi
}

# cpuwatch 的 5354 CPU 重启请求：文件内容是"期望重启的 5354 pid"。
# 原子取走请求文件（rename 到 take.<pid>）后校验：必须是当前 dns-cell.pid 且
# cmdline 仍是 :$CELLPORT 的 dnsmasq。stale/非法请求只记日志/事件并忽略。
cell_cpu_request_take() {
  local req cur
  [ -f "$CELL_CPU_REQ" ] || return 1
  rm -f "$CELL_CPU_REQ_WORK" 2>/dev/null
  mv -f "$CELL_CPU_REQ" "$CELL_CPU_REQ_WORK" 2>/dev/null || return 1
  req=$(head -1 "$CELL_CPU_REQ_WORK" 2>/dev/null | tr -d ' \r\n')
  rm -f "$CELL_CPU_REQ_WORK" 2>/dev/null
  case "$req" in
    ''|*[!0-9]*|0)
      log "ignored malformed 5354 CPU restart request: [${req:-empty}]"
      event dns_cell_cpu_restart_ignored "reason=bad_request value=${req:-empty}"
      return 1 ;;
  esac
  cur=$(cat "$CELLPID" 2>/dev/null)
  if [ "$req" != "$cur" ]; then
    log "ignored stale 5354 CPU restart request: pid=$req != current dns-cell.pid [${cur:-none}]"
    event dns_cell_cpu_restart_ignored "pid=$req reason=pidfile_mismatch current=${cur:-none}"
    return 1
  fi
  if ! dns_cell_pid_alive "$req"; then
    log "ignored stale 5354 CPU restart request: pid=$req is not a live :$CELLPORT dnsmasq"
    event dns_cell_cpu_restart_ignored "pid=$req reason=cmdline_mismatch"
    return 1
  fi
  printf '%s' "$req"
  return 0
}

# 有效请求：走既有 stop_cell_dns/start_cell_dns 重启；重启会重置 CELL_TS/CELL_TICKS，
# 本轮的 cell_cpu_guard 只重新建立基线，不会对同一个旧 pid 再重启一次。
# 若 guard 先一步因空转重启了旧 pid，这里 pidfile 已变化 → 该请求按 stale 忽略，同样只重启一次。
cell_cpu_request() {
  local req rc newpid
  req=$(cell_cpu_request_take) || return 0
  log "CPU restart requested for DNS fallback :$CELLPORT pid=$req → restarting (owner: stabilityd)"
  event dns_cell_cpu_restart "pid=$req port=$CELLPORT"
  stop_cell_dns
  start_cell_dns
  rc=$?
  newpid=$(cat "$CELLPID" 2>/dev/null)
  if [ "$rc" = 0 ] && [ -n "$newpid" ] && [ "$newpid" != "$req" ]; then
    log "DNS fallback restarted after CPU request: old pid=$req new pid=$newpid"
    event dns_cell_restart "old_pid=$req new_pid=$newpid reason=cpu_watchdog"
  else
    log "! DNS fallback CPU restart failed: old pid=$req rc=$rc new pid=${newpid:-none}"
    event dns_cell_restart_failed "old_pid=$req new_pid=${newpid:-none} reason=cpu_watchdog"
  fi
  CELL_TS=0; CELL_TICKS=0
  return 0
}

# ---------------- VPN 健康探测 ----------------
# 写 HEALTH_STATE/HEALTH_CODE/HEALTH_WHY/HEALTH_TS/FAILS/OKS；不做事件/落盘（主循环统一做）。
# 1.92（阶段 2c）：HTTP 2-URL 探测执行优先 Go `ah-netd vpnprobe`（GET + 2xx/3xx/401/403/404 判定），
# 不可执行（126/127）/出错/输出不合法时回落旧 curl 循环（VPN_PROBE_GO=0 强制 curl）。
# 1.94（阶段 2e）：HTTP 探测之后的**健康状态转移**（HEALTH_STATE/FAILS/OKS/EDGE_OKS）优先 Go
# `ah-netd vpnstate`（纯状态机）；`VPN_STATE_GO=0`/不可执行（126/127）/非 0/输出不合法时回落
# 下面旧 shell 状态机。**仍在 shell**：iface link 与 uid 路由检查（SB_PATH_CHECK）、SB_PATH_PROBE=0
# 的 route-only、no curl 的 route-only、absent 早退、HEALTH_CODE/WHY/TS 落值、事件/日志/restart。
# Go vpnprobe stdout 三行 KV：ok=1|0 / code=NNN（无 HTTP 响应=000）/ why=" <label>=<NNN> ..."；
# Go exit 0 且 KV 合法即采用（ok=0 是有效探测失败，不再重复 curl，避免 2× 超时）。
vpn_probe_http_go() {
  # 调 ah-netd vpnprobe 并解析 stdout；rc=0 且 KV 合法 → 写 VPN_HTTP_OK/CODE/WHY 并返回 0；
  # 其余（126/127 不可执行、非 0、超时、输出不合法）返回 1 → probe_vpn 回落旧 curl 循环。
  local out rc k v ok code why
  ok=""; code=""; why=""
  out=$(timeout 10 "$MODDIR/bin/ah-netd" vpnprobe --timeout 3s 2>/dev/null); rc=$?
  case "$rc" in
    0) ;;
    126|127) return 1 ;;  # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落 curl
    *) return 1 ;;        # Go 自身失败/超时 → 回落 curl
  esac
  while IFS='=' read -r k v; do
    case "$k" in
      ok) ok=$v ;;
      code) code=$v ;;
      why) why=$v ;;
    esac
  done <<EOF
$out
EOF
  case "$ok" in 0|1) ;; *) return 1 ;; esac
  case "$code" in 000|[1-5][0-9][0-9]) ;; *) return 1 ;; esac
  VPN_HTTP_OK=$ok; VPN_HTTP_CODE=$code; VPN_HTTP_WHY=$why
  return 0
}

# 1.94（阶段 2e）：HTTP 探测之后的健康状态转移优先 Go `ah-netd vpnstate`（纯状态机）。
# 输入：当前 HEALTH_STATE/FAILS/OKS、本次 HTTP ok（$1=0|1）、EDGE_OKS、SB_PATH_PROBE_FAILS；
# 输出 health_state/fails/oks（与下面旧 shell 状态机逐字节同结果）。
# rc=0 且 KV 合法/自洽 → 写 VPN_STATE_GO_STATE/FAILS/OKS 并返回 0；其余（126/127 不可执行、
# 非 0、超时、输出不合法）返回 1 → probe_vpn 回落旧 shell 状态机（VPN_STATE_GO=0 强制旧状态机）。
vpn_state_go() {
  # 调 ah-netd vpnstate 并解析 stdout；辅助变量只在 VPN_STATE_GO_* 里，不碰 HEALTH_*/FAILS/OKS。
  local out rc k v st fails oks
  st=""; fails=""; oks=""
  out=$(timeout 10 "$MODDIR/bin/ah-netd" vpnstate --state "${HEALTH_STATE:-unknown}" \
    --fails "${FAILS:-0}" --oks "${OKS:-0}" --ok "$1" \
    --edge-oks "${EDGE_OKS:-2}" --fail-threshold "${SB_PATH_PROBE_FAILS:-2}" 2>/dev/null); rc=$?
  case "$rc" in
    0) ;;
    126|127) return 1 ;;  # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落旧 shell 状态机
    *) return 1 ;;        # Go 自身失败/超时 → 回落旧 shell 状态机
  esac
  while IFS='=' read -r k v; do
    case "$k" in
      health_state) st=$v ;;
      fails) fails=$v ;;
      oks) oks=$v ;;
    esac
  done <<EOF
$out
EOF
  # KV 校验：状态枚举 + 规范非负十进制（拒绝空/负数/非数字/前导零——避免 dash 把 08 当八进制）。
  case "$st" in up|down|unknown|absent) ;; *) return 1 ;; esac
  case "$fails" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$oks" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  # 与旧 shell 状态机不变量自洽：ok=1 必 FAILS=0 且状态为 up/down（成功不会停在 unknown/absent）；
  # ok=0 必 OKS=0 且 FAILS>=1。
  if [ "$1" = 1 ]; then
    [ "$fails" = 0 ] || return 1
    case "$st" in up|down) ;; *) return 1 ;; esac
  else
    [ "$oks" = 0 ] || return 1
    [ "$fails" -ge 1 ] 2>/dev/null || return 1
  fi
  VPN_STATE_GO_STATE=$st; VPN_STATE_GO_FAILS=$fails; VPN_STATE_GO_OKS=$oks
  return 0
}

probe_vpn() {
  local now code url why ok route probe_uid got
  now=$(date +%s)
  PROBE_TS=$now
  HEALTH_TS=$now
  if [ -z "$VIF" ] || ! nl_iface_up "$VIF"; then
    HEALTH_STATE=absent; HEALTH_CODE=""; HEALTH_WHY="no ${VIF:-vpn}"; return 0
  fi
  # 路径自检：和 tunshare 用同一个 uid（非 root SB_UID 时不再一个查 uid 0 一个查 SB_UID）。
  # SB_PATH_CHECK=0 时按配置跳过 uid 路由检查（但 VIF 的 link 检查仍在）。
  if [ "$SB_PATH_CHECK" = "1" ]; then
    probe_uid=${SB_UID:-0}
    case "$probe_uid" in ''|*[!0-9]*) probe_uid=0 ;; esac
    route=$(ip route get 1.1.1.1 uid "$probe_uid" 2>/dev/null | head -1)
    case "$route" in
      *"dev $VIF"*) : ;;
      *) HEALTH_STATE=absent; HEALTH_CODE=""; HEALTH_WHY="uid $probe_uid not via $VIF"
         FAILS=0; OKS=0; return 0 ;;
    esac
  fi
  if [ "$SB_PATH_PROBE" != "1" ]; then
    HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY="route-only"; FAILS=0; OKS=0
    return 0
  fi
  ok=0; code=""; why=""; got=0
  if [ -x "$MODDIR/bin/ah-netd" ] && [ "${VPN_PROBE_GO:-1}" = "1" ]; then
    if vpn_probe_http_go; then
      ok=$VPN_HTTP_OK; code=$VPN_HTTP_CODE; why=$VPN_HTTP_WHY; got=1
    fi
  fi
  if [ "$got" = 0 ]; then
    # 旧 curl 循环（回落路径，保持原语义）：Go 不可用/失败时才走到这里。
    if ! command -v curl >/dev/null 2>&1; then
      HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY="no curl, route-only"; FAILS=0; OKS=0
      return 0
    fi
    for url in "https://www.gstatic.com/generate_204" "https://ipinfo.io/"; do
      code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null)
      why="$why ${url##*/}=${code:-timeout}"
      case "$code" in
        2??|3??|401|403|404) ok=1; break ;;
      esac
    done
  fi
  HEALTH_CODE=$code
  HEALTH_WHY=$why
  # 1.94（阶段 2e）：状态转移（HEALTH_STATE/FAILS/OKS）优先 Go `ah-netd vpnstate`。
  # 仅当本次 HTTP 探测由 Go 完成（got=1）才继续用 Go 状态机（Go 路径/旧路径不混用）；
  # VPN_STATE_GO=0 / 不可执行 / 坏输出 → 回落下面旧 shell 状态机（原样保留）。
  if [ "$got" = 1 ] && [ -x "$MODDIR/bin/ah-netd" ] && [ "${VPN_STATE_GO:-1}" = "1" ] && command -v vpn_state_go >/dev/null 2>&1; then
    if vpn_state_go "$ok"; then
      HEALTH_STATE=$VPN_STATE_GO_STATE; FAILS=$VPN_STATE_GO_FAILS; OKS=$VPN_STATE_GO_OKS
      return 0
    fi
  fi
  if [ "$ok" = "1" ]; then
    FAILS=0
    if [ "$HEALTH_STATE" = "down" ]; then
      OKS=$((OKS + 1))
      # 单次探测成功不足以退出 fail-open，避免边缘隧道 1 秒内来回抖
      [ "$OKS" -ge "$EDGE_OKS" ] && HEALTH_STATE=up
    else
      HEALTH_STATE=up
      OKS=0
    fi
  else
    OKS=0
    FAILS=$((FAILS + 1))
    [ "$FAILS" -ge "$SB_PATH_PROBE_FAILS" ] && HEALTH_STATE=down
  fi
  return 0
}

# P2 可选：VPN 假死时强制重启代理 App（默认关闭，需填包名）。
maybe_restart_proxy() {
  local pkg now last
  [ "$PROXY_RESTART_ON_STALE" = "1" ] || return 0
  [ "$HEALTH_STATE" = "down" ] || return 0
  pkg=$(printf '%s' "$PROXY_PKG" | tr -d ' \r\n')
  case "$pkg" in
    ''|android|com.android.systemui|com.android.settings|com.kiokunominamo.autohotspot|com.m.autohotspot)
      [ "${PROXY_WARNED:-0}" = 1 ] || { log "! proxy package empty or unusable; skipping stale-proxy relaunch"; PROXY_WARNED=1; }
      return 0 ;;
  esac
  printf '%s' "$pkg" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' || return 0
  pm list packages --user 0 2>/dev/null | cut -d: -f2 | grep -Fx "$pkg" >/dev/null 2>&1 || {
    [ "${PROXY_WARNED:-0}" = 1 ] || { log "! proxy app not installed: $pkg"; PROXY_WARNED=1; }
    return 0
  }
  PROXY_WARNED=0
  now=$(date +%s)
  last=$(cat /data/local/tmp/stabilityd.proxy_restart 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 120 ] || return 0
  echo "$now" > /data/local/tmp/stabilityd.proxy_restart
  log "VPN stale: relaunching proxy app $pkg"
  event proxy_restart "$pkg"
  am force-stop "$pkg" >/dev/null 2>&1
  sleep 1
  timeout 5 monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
}

# ---------------- DNS 主动探针 ----------------
# 客户端实际用的 192.168.1.1:5353 能不能"答对"？默认查 one.one.one.one，
# 期望拿到 A 记录 1.1.1.1/1.0.0.1（2026-12-17 实测 5353 与 5354 都返回这两个）。
# 只"有响应"不算数：dig 的错误文本里也带 IP，以及被投毒的回答（如 157.240.7.20）要判 fail。
dns_answer_ok() { # $1=dig 输出
  local out="$1" expect="$DNS_PROBE_EXPECT" ip4s ip nl
  case "$out" in *';;'*) return 1 ;; esac
  ip4s=$(printf '%s\n' "$out" | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$')
  [ -n "$ip4s" ] || return 1
  # 私有/回环/保留地址不算有效公网解析（192.0.2.0/24 等仅测试网段除外）
  printf '%s\n' "$ip4s" | grep -Eq '^(10\.|127\.|169\.254\.|0\.|255\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)' && return 1
  if [ -n "$expect" ]; then
    nl="
$ip4s
"
    for ip in $expect; do
      case "$nl" in *"
$ip"*) return 0 ;; esac
    done
    return 1
  fi
  return 0
}

dns_probe_once() { # $1=port, $2=extra dig args（可空）
  local port="$1" extra="${2:-}" out rc tcpflag="" arch
  DNS_PROBE_RAW=""
  # 1.86（阶段 2b）：单次探测执行优先 Go `ah-netd dnsprobe`（UDP/TCP + A 记录解析，不依赖 dig）。
  # 输出语义同 dig +short：每行 A 记录；rc=0 有响应（可能无 A）；rc!=0 无响应/RCODE 错。
  # 不可执行（非 Linux/旧 bin，如本机离线测试）→ 回落 dig；DNS_PROBE_GO=0 可强制 dig。
  # 0.3s 复检 / 2-strike / force_fb / T 立即 / UDP 答错才试 TCP 等状态机仍在 shell 主循环。
  # 1.92：仅 aarch64/arm64 才尝试 Go（CI Ubuntu x86_64 上 arm64 ELF 被 dash 当脚本解析会返回 rc=0/空输出，
  # 不能靠 126/127 判断；不加 arch guard 会误把空输出当“答错”而不回落 dig，见 docs/49 集成记录）。
  arch=$(uname -m 2>/dev/null || echo unknown)
  case "$arch" in aarch64|arm64) ;; *) arch=other ;; esac
  [ "$extra" = "+tcp" ] && tcpflag="--tcp"
  if [ -x "$MODDIR/bin/ah-netd" ] && [ "$arch" != other ] && [ "${DNS_PROBE_GO:-1}" = "1" ]; then
    # shellcheck disable=SC2086
    out=$(timeout 2 "$MODDIR/bin/ah-netd" dnsprobe --server "$ALIAS" --port "$port" --name "$DNS_PROBE_NAME" --timeout 1s $tcpflag 2>/dev/null); rc=$?
    case "$rc" in
      126|127) : ;;  # 执行格式/找不到 → 回落 dig
      *)
        [ "$rc" = 0 ] || return 1
        DNS_PROBE_RAW="$out"
        dns_answer_ok "$out" || return 1
        DNS_ANSWER=$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')
        return 0 ;;
    esac
  fi
  # shellcheck disable=SC2086
  out=$(timeout 2 "$DNS_DIG" @"$ALIAS" -p "$port" "$DNS_PROBE_NAME" A +time=1 +tries=1 +short $extra 2>/dev/null); rc=$?
  # 给调用方区分「超时/无响应」与「有响应但答错」：dig 9.x 超时也把
  # ";; communications error ..." 打到 stdout，所以按 **rc** 判断：rc!=0（超时/无服务器）
  # 时 DNS_PROBE_RAW 保持空 → 不再白等 +tcp 的 1s；rc=0 但答错（投毒/截断/非期望 IP）
  # 才设 RAW 让调用方重试 TCP。冻结 5353 时省掉这 1s（1.79 ≤5s 恢复的关键）。
  [ "$rc" = 0 ] || return 1
  DNS_PROBE_RAW="$out"
  dns_answer_ok "$out" || return 1
  DNS_ANSWER=$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')
  return 0
}

# 异步调用 netmon 的 DNS 子命令（on|restart）。固定走 NETMON_SH 绝对路径；
# 不经过 $PATH，也不再引用可能被 config 覆盖的变量。
dns_ctl_async() { # $1=on|restart
  ( setsid sh "$NETMON_SH" dns "$1" >/dev/null 2>&1 </dev/null & ) 2>/dev/null
}

# 1.85（阶段 2a）：决策表优先用 Go `ah-netd decide`（与 tools/decide.sh 等价；Go 版有单测）。
# 非 Linux/旧 bin/出错（如本地 Windows 测试跑不了 arm64 ELF）→ 回落 sh "$DECIDE"；DECIDE_GO=0 强制 shell。
decide_run() {
  local out rc
  if [ -x "$MODDIR/bin/ah-netd" ] && [ "${DECIDE_GO:-1}" = "1" ]; then
    out=$("$MODDIR/bin/ah-netd" decide "$@" 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then printf '%s\n' "$out"; return 0; fi
  fi
  sh "$DECIDE" "$@"
}

# 5353 进程是否被冻结（/proc/<pid>/stat 状态 T/t）。SIGSTOP 类冻结不必等 dig 的 1s 超时，
# 主循环看到就立即判失败并请求重启；同时**绕过 DNS_RESTART_COOLDOWN**（进程明确被停住，
# 不是上游抖动引发的重启循环；也让 30s 内第二次冻结仍能 ≤5s 恢复）。
dns5353_stopped() {
  local p st
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  st=$(awk '{print $3}' "$PROC/$p/stat" 2>/dev/null)
  case "$st" in T|t) return 0 ;; esac
  return 1
}

# ---------------- 1.95：首次 DNS 探针失败上下文（只读取证；缺失/失败一律 "-"） ----------------
# dns_probe_failed 在 DNS_PROBE_FAILS=1（首次计数失败、事件 dns_probe_fail 之后）调用
# dns_probe_fail_context：记录 recvq（保留 0，用于区分 Recv-Q=0 静默挂死样本）、/proc 进程态/io/
# loadavg/MemAvailable、dns.log 大小与末尾 query/reply 行、上次 net.json 快照。全部只读、无网络、
# 不写配置；任何读取失败只回退为 "-"。不参与重启阈值 / 2-strike / 冷却 / force_fb 判定。

# 把任意值压成单个 token（空白→"_"；空→"-"），保证事件/日志单行且空格分隔 key=value 可解析。
dns_ctx_token() {
  local _s
  _s=$(printf '%s' "${1:-}" | tr -s ' \t\r\n' '_' | sed 's/^_*//; s/_*$//')
  [ -n "$_s" ] || _s=-
  printf '%s' "$_s"
}

# $NETMON_DIR/dns.pid：缺失/非数字/0 → "-"。
dns_ctx_pid() {
  local _p=""
  if [ -n "${NETMON_DIR:-}" ]; then
    _p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null | tr -d ' \t\r\n')
  fi
  case "$_p" in ''|0|*[!0-9]*) _p=- ;; esac
  printf '%s' "$_p"
}

# /proc/<pid>/stat 第 3 字段（comm 可能含空格，按最后一个 ") " 切）；读不到/非单字母 → "-"。
dns_ctx_proc_state() {
  local _p="${1:--}" _s="" _proc="${PROC:-/proc}"
  case "$_p" in ''|*[!0-9]*) printf '%s' "-"; return 0 ;; esac
  if [ -r "$_proc/$_p/stat" ]; then
    _s=$(awk '{ s=$0; sub(/^.*\) /, "", s); split(s, a, " "); print a[1] }' "$_proc/$_p/stat" 2>/dev/null)
  fi
  case "$_s" in [A-Za-z]) ;; *) _s=- ;; esac
  printf '%s' "$_s"
}

# /proc/<pid>/wchan：保留 "0"（抓取瞬间在跑）；缺失/空 → "-"。
dns_ctx_proc_wchan() {
  local _p="${1:--}" _w="" _proc="${PROC:-/proc}"
  case "$_p" in ''|*[!0-9]*) printf '%s' "-"; return 0 ;; esac
  if [ -r "$_proc/$_p/wchan" ]; then
    _w=$(awk 'NF { print $1; exit }' "$_proc/$_p/wchan" 2>/dev/null)
    _w=$(dns_ctx_token "$_w")
  fi
  [ -n "$_w" ] || _w=-
  printf '%s' "$_w"
}

# /proc/<pid>/io：输出 "rchar wchar syscr syscw"（各十进制；缺/坏 → 对应 "-"；容忍部分缺失）。
dns_ctx_proc_io() {
  local _p="${1:--}" _proc="${PROC:-/proc}" _f _k="" _v="" _rchar=- _wchar=- _syscr=- _syscw=-
  case "$_p" in ''|*[!0-9]*) printf '%s' "- - - -"; return 0 ;; esac
  _f="$_proc/$_p/io"
  if [ -r "$_f" ]; then
    while IFS=: read -r _k _v || [ -n "${_k:-}" ]; do
      _k=$(printf '%s' "$_k" | tr -d ' \t\r')
      _v=$(printf '%s' "$_v" | tr -d ' \t\r\n')
      case "$_v" in ''|*[!0-9]*) continue ;; esac
      case "$_k" in
        rchar) _rchar=$_v ;;
        wchar) _wchar=$_v ;;
        syscr) _syscr=$_v ;;
        syscw) _syscw=$_v ;;
      esac
    done < "$_f" 2>/dev/null
  fi
  printf '%s %s %s %s' "$_rchar" "$_wchar" "$_syscr" "$_syscw"
}

# /proc/loadavg 前 3 个浮点数；缺失/格式坏 → 三个都 "-"（与 Go 上下文一致）。
dns_ctx_loadavg() {
  local _proc="${PROC:-/proc}" _f _a=- _b=- _c=- _x="" _y="" _z="" _rest=""
  _f="$_proc/loadavg"
  if [ -r "$_f" ]; then
    read -r _x _y _z _rest < "$_f" 2>/dev/null || :
    if [ -n "$_x" ] && [ -n "$_y" ] && [ -n "$_z" ]; then
      case "$_x$_y$_z" in
        *[!0-9.]*) ;;
        *) _a=$_x; _b=$_y; _c=$_z ;;
      esac
    fi
  fi
  printf '%s %s %s' "$_a" "$_b" "$_c"
}

# /proc/meminfo 的 MemAvailable（kB）；缺行/坏 → "-"（不回落 MemFree）。
dns_ctx_memavail() {
  local _proc="${PROC:-/proc}" _f _v=""
  _f="$_proc/meminfo"
  if [ -r "$_f" ]; then
    _v=$(awk '/^MemAvailable:/ { if ($2 ~ /^[0-9]+$/) { printf "%s", $2; exit } }' "$_f" 2>/dev/null)
  fi
  case "$_v" in ''|*[!0-9]*) _v=- ;; esac
  printf '%s' "$_v"
}

# $NETMON_DIR/dns.log 字节数；缺失/目录/不可读 → "-"。
dns_ctx_dnslog_bytes() {
  local _f _n=""
  if [ -n "${NETMON_DIR:-}" ]; then
    _f="$NETMON_DIR/dns.log"
    if [ -f "$_f" ] && [ -r "$_f" ]; then
      _n=$(wc -c < "$_f" 2>/dev/null | tr -d ' \t\r\n')
    fi
  fi
  case "$_n" in ''|*[!0-9]*) _n=- ;; esac
  printf '%s' "$_n"
}

# dns.log 末尾 1–3 条非空 query/reply 行：空白压成 "_"，按日志顺序用 "|" 连接（单 token）；
# 合并后超过 160 字节只保留末尾（最新）160 字节。缺失/空/无匹配 → "-"。
# 与 Go dnswatch.go 的 dnsLogTailTokens 口径一致：只认 query[ / reply 行（不含 forwarded/cached）。
dns_ctx_dnslog_tail() {
  local _f _t="" _n=0
  if [ -n "${NETMON_DIR:-}" ]; then
    _f="$NETMON_DIR/dns.log"
    if [ -f "$_f" ] && [ -r "$_f" ]; then
      _t=$(awk '
        /query\[|reply / {
          s=$0
          sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s)
          if (s == "") next
          gsub(/[ \t\r]+/, "_", s)
          k++
          if (k <= 3) a[k]=s
          else { a[1]=a[2]; a[2]=a[3]; a[3]=s }
        }
        END {
          m=k; if (m > 3) m=3
          if (m == 0) exit
          s=a[1]; for (i=2; i<=m; i++) s=s "|" a[i]
          printf "%s", s
        }
      ' "$_f" 2>/dev/null)
    fi
  fi
  if [ -n "$_t" ]; then
    _n=$(printf '%s' "$_t" | wc -c | tr -d ' \t\r\n')
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    if [ "$_n" -gt 160 ]; then
      _t=$(printf '%s' "$_t" | tail -c 160)
    fi
  fi
  [ -n "$_t" ] || _t=-
  printf '%s' "$_t"
}

# 读上一拍 state_write 的 $AH_STATE_DIR/net.json 一个字段（只读；缺失/坏 JSON/空 → "-"）。
dns_ctx_netjson() {
  local _v=""
  if [ -n "${AH_STATE_DIR:-}" ] && command -v state_get >/dev/null 2>&1; then
    _v=$(state_get "$AH_STATE_DIR/net.json" "${1:-}" 2>/dev/null)
  fi
  dns_ctx_token "$_v"
}

# 首次探针失败的只读上下文：抓取 + 一行日志 + 新事件 dns_probe_fail_context。
# 固定 21 个字段（空格分隔 key=value，顺序固定）：
#   dns_probe dns_fails state pid recvq wchan rchar wchar syscr syscw load1 load5 load15
#   memavail dnslog dnslog_tail dns_up fail_open dns_failover vpn probe_ts
# - dns_probe/dns_fails 是本次失败后的内存态（fail/1），不是 net.json 的旧值；
# - net.json 的 dns_up/fail_open/dns_failover/vpn/probe_ts 是上一拍持久化快照（主循环本拍末尾才
#   重写 net.json，dns_failover 等可能滞后一拍；probe_ts 可判断新鲜度）；
# - recvq=0 是 dns_udp_recvq 的有效读数（Recv-Q=0 静默挂死样本），"-" 才表示读不到/无匹配。
dns_probe_fail_context() {
  local _pid _q _wchan _io _la _rchar _wchar _syscr _syscw _l1 _l5 _l15 _ma _dlg _dtail _detail
  _pid=$(dns_ctx_pid)
  _q=$(dns_udp_recvq 2>/dev/null | tr -d ' \t\r\n')
  case "$_q" in ''|*[!0-9]*) _q=- ;; esac
  _wchan=$(dns_ctx_proc_wchan "$_pid")
  _io=$(dns_ctx_proc_io "$_pid")
  set -- $_io
  _rchar="${1:--}"; _wchar="${2:--}"; _syscr="${3:--}"; _syscw="${4:--}"
  _la=$(dns_ctx_loadavg)
  set -- $_la
  _l1="${1:--}"; _l5="${2:--}"; _l15="${3:--}"
  _ma=$(dns_ctx_memavail)
  _dlg=$(dns_ctx_dnslog_bytes)
  _dtail=$(dns_ctx_dnslog_tail)
  _detail="dns_probe=$(dns_ctx_token "${DNS_PROBE_STATE:-}") dns_fails=$(dns_ctx_token "${DNS_PROBE_FAILS:-}") state=$(dns_ctx_proc_state "$_pid") pid=$_pid recvq=$_q wchan=$_wchan rchar=$_rchar wchar=$_wchar syscr=$_syscr syscw=$_syscw load1=$_l1 load5=$_l5 load15=$_l15 memavail=$_ma dnslog=$_dlg dnslog_tail=$_dtail dns_up=$(dns_ctx_netjson dns_up) fail_open=$(dns_ctx_netjson fail_open) dns_failover=$(dns_ctx_netjson dns_failover) vpn=$(dns_ctx_netjson vpn) probe_ts=$(dns_ctx_netjson probe_ts)"
  log "⚠ dns_probe_fail: ctx $_detail"
  event dns_probe_fail_context "$_detail"
  return 0
}

# 1.96（阶段 2g）：DNS 探针失败/成功状态机优先 Go `ah-netd dnsstate`。
# 纯计数/阈值/grace/看门狗<4s/T 立即/2-strike+冷却/force_fb expiry/claim 需求全部由 Go 决策；
# 本 helper 只做：读 dns.watch_restart / dns.force_fb（数值）→ 传 flags → 严格校验 18 行 KV →
# 写 DNS_STATE_GO_* 临时变量。**不写**全局状态、**不发**事件/日志、**不碰** claim 文件/force_fb/重启。
# 返回 0 时 DNS_STATE_GO_ACTION ∈ grace|watch_restart|fail|ok；其余字段见 docs/60 §1.4。
# 126/127（不可执行）、非 0、超时、缺 key、坏值、自相矛盾 → 返回 1 → 调用方走下面旧 shell 逻辑（原样保留）。
dns_state_go() { # $1=fail|ok $2=now [$3=stopped 0|1]
  local out rc k v result now stopped act ign nstate nfails noks hint hchg first rest rkind claim fb forc fexp nlast lok okev oklog
  local oldstate oldfails oldoks oldhint oldlast oldoklog grace wr ff rafter hafter cool fafter fttl
  local _needc _nlast _okev _oklog _lok
  result="${1:-}"; now="${2:-0}"; stopped="${3:-0}"
  act=""; ign=""; nstate=""; nfails=""; noks=""; hint=""; hchg=""; first=""; rest=""; rkind=""
  claim=""; fb=""; forc=""; fexp=""; nlast=""; lok=""; okev=""; oklog=""
  oldstate="${DNS_PROBE_STATE:-unknown}"
  oldfails="${DNS_PROBE_FAILS:-0}"
  oldoks="${DNS_PROBE_OKS:-0}"
  oldhint="${DNS_PROBE_HINT:-0}"
  oldlast="${LAST_DNS_RESTART:-0}"
  oldoklog="${LAST_DNS_OK_LOG:-0}"
  grace="${DNS_GRACE_UNTIL:-0}"
  rafter="${DNS_RESTART_AFTER:-2}"
  hafter="${DNS_HINT_AFTER:-1}"
  cool="${DNS_RESTART_COOLDOWN:-30}"
  fafter="${DNS_FALLBACK_AFTER:-3}"
  fttl="${DNS_FALLBACK_TTL:-120}"
  case "$result" in fail|ok) ;; *) return 1 ;; esac
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  case "$stopped" in 0|1) ;; *) return 1 ;; esac
  case "$grace" in ''|*[!0-9]*) grace=0 ;; esac
  # 状态/计数/阈值要求规范非负十进制/枚举；任何异常（如 config 写坏）都回落旧逻辑，由旧行为兜底。
  case "$oldstate" in unknown|ok|fail) ;; *) return 1 ;; esac
  case "$oldfails" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$oldoks" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$oldhint" in 0|1) ;; *) return 1 ;; esac
  case "$oldlast" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$oldoklog" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$rafter" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$hafter" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$cool" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$fafter" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$fttl" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  if [ "$result" = "ok" ]; then
    # 成功路径旧 shell 不读 watch_restart/force_fb：只传实际用到的状态。
    out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" dnsstate --result ok --now "$now" \
      --state "$oldstate" --fails "$oldfails" --oks "$oldoks" --hint "$oldhint" \
      --last-ok-log "$oldoklog" 2>/dev/null); rc=$?
  else
    wr=$(cat "${DNS_WATCH_RESTART:-}" 2>/dev/null | tr -d ' \r\n')
    case "$wr" in ''|*[!0-9]*) wr=0 ;; esac
    ff=$(cat "${DNS_FORCE_FB:-}" 2>/dev/null | tr -d ' \r\n')
    case "$ff" in ''|*[!0-9]*) ff=0 ;; esac
    out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" dnsstate --result fail --now "$now" \
      --state "$oldstate" --fails "$oldfails" --oks "$oldoks" --hint "$oldhint" \
      --grace-until "$grace" --watch-restart "$wr" --stopped "$stopped" --last-restart "$oldlast" \
      --restart-after "$rafter" --hint-after "$hafter" --cooldown "$cool" \
      --fallback-after "$fafter" --fallback-ttl "$fttl" --force-fb "$ff" \
      --last-ok-log "$oldoklog" 2>/dev/null); rc=$?
  fi
  case "$rc" in
    0) ;;
    126|127) return 1 ;; # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落旧 shell
    *) return 1 ;;        # Go 自身失败/超时/坏参数 → 回落旧 shell
  esac
  while IFS='=' read -r k v; do
    case "$k" in
      action) act=$v ;;
      ignore) ign=$v ;;
      new_state) nstate=$v ;;
      new_fails) nfails=$v ;;
      new_oks) noks=$v ;;
      hint) hint=$v ;;
      hint_changed) hchg=$v ;;
      first_fail) first=$v ;;
      restart) rest=$v ;;
      restart_kind) rkind=$v ;;
      need_claim) claim=$v ;;
      fallback) fb=$v ;;
      force_fb) forc=$v ;;
      force_fb_exp) fexp=$v ;;
      new_last_restart) nlast=$v ;;
      last_ok_log) lok=$v ;;
      ok_event) okev=$v ;;
      ok_log) oklog=$v ;;
    esac
  done <<EOF
$out
EOF
  # ---- KV 类型/枚举/规范十进制校验（任一失败 → 回落旧逻辑）----
  case "$act" in ok|fail|grace|watch_restart) ;; *) return 1 ;; esac
  case "$ign" in 0|1) ;; *) return 1 ;; esac
  case "$nstate" in unknown|ok|fail) ;; *) return 1 ;; esac
  case "$hint" in 0|1) ;; *) return 1 ;; esac
  case "$hchg" in 0|1) ;; *) return 1 ;; esac
  case "$first" in 0|1) ;; *) return 1 ;; esac
  case "$rest" in 0|1) ;; *) return 1 ;; esac
  case "$rkind" in none|normal|stopped) ;; *) return 1 ;; esac
  case "$claim" in 0|1) ;; *) return 1 ;; esac
  case "$fb" in 0|1) ;; *) return 1 ;; esac
  case "$forc" in 0|1) ;; *) return 1 ;; esac
  case "$okev" in 0|1) ;; *) return 1 ;; esac
  case "$oklog" in 0|1) ;; *) return 1 ;; esac
  case "$nfails" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$noks" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$fexp" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$nlast" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$lok" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  # action 必须与调用方请求的 result 一致（fail 调用只接受 fail/grace/watch_restart；ok 调用只接受 ok）。
  if [ "$result" = "ok" ]; then
    [ "$act" = ok ] || return 1
  else
    case "$act" in fail|grace|watch_restart) ;; *) return 1 ;; esac
  fi
  if [ "$ign" = 1 ]; then
    case "$act" in grace|watch_restart) ;; *) return 1 ;; esac
  else
    case "$act" in fail|ok) ;; *) return 1 ;; esac
  fi
  # ---- 忽略（grace/watch_restart）：不得改状态、不得有动作/事件标志 ----
  if [ "$act" = grace ] || [ "$act" = watch_restart ]; then
    [ "$nstate" = "$oldstate" ] && [ "$nfails" = "$oldfails" ] && [ "$noks" = "$oldoks" ] && [ "$hint" = "$oldhint" ] || return 1
    if [ "$hchg" != 0 ] || [ "$first" != 0 ] || [ "$rest" != 0 ] || [ "$rkind" != none ] || [ "$claim" != 0 ] || \
       [ "$fb" != 0 ] || [ "$forc" != 0 ] || [ "$fexp" != 0 ] || [ "$nlast" != "$oldlast" ] || \
       [ "$lok" != "$oldoklog" ] || [ "$okev" != 0 ] || [ "$oklog" != 0 ]; then
      return 1
    fi
    DNS_STATE_GO_ACTION=$act; DNS_STATE_GO_IGNORE=$ign; DNS_STATE_GO_NEW_STATE=$nstate
    DNS_STATE_GO_NEW_FAILS=$nfails; DNS_STATE_GO_NEW_OKS=$noks; DNS_STATE_GO_HINT=$hint
    DNS_STATE_GO_HINT_CHANGED=$hchg; DNS_STATE_GO_FIRST_FAIL=$first; DNS_STATE_GO_RESTART=$rest
    DNS_STATE_GO_RESTART_KIND=$rkind; DNS_STATE_GO_NEED_CLAIM=$claim; DNS_STATE_GO_FALLBACK=$fb
    DNS_STATE_GO_FORCE_FB=$forc; DNS_STATE_GO_FORCE_FB_EXP=$fexp; DNS_STATE_GO_NEW_LAST_RESTART=$nlast
    DNS_STATE_GO_LAST_OK_LOG=$lok; DNS_STATE_GO_OK_EVENT=$okev; DNS_STATE_GO_OK_LOG=$oklog
    return 0
  fi
  # ---- 成功路径：重置 fail/hint、ok 事件/60s 日志与旧 shell 一致；OKS/LAST_DNS_RESTART 不动 ----
  if [ "$act" = ok ]; then
    [ "$nstate" = ok ] && [ "$nfails" = 0 ] && [ "$noks" = "$oldoks" ] && [ "$hint" = 0 ] || return 1
    if [ "$hchg" != 0 ] || [ "$first" != 0 ] || [ "$rest" != 0 ] || [ "$rkind" != none ] || [ "$claim" != 0 ] || \
       [ "$fb" != 0 ] || [ "$forc" != 0 ] || [ "$fexp" != 0 ] || [ "$nlast" != "$oldlast" ]; then
      return 1
    fi
    _okev=0
    if [ "$oldfails" -gt 0 ] || [ "$oldhint" = 1 ]; then _okev=1; fi
    [ "$okev" = "$_okev" ] || return 1
    _oklog=0; _lok=$oldoklog
    if [ $((now - oldoklog)) -ge 60 ]; then _oklog=1; _lok=$now; fi
    [ "$oklog" = "$_oklog" ] && [ "$lok" = "$_lok" ] || return 1
    DNS_STATE_GO_ACTION=$act; DNS_STATE_GO_IGNORE=$ign; DNS_STATE_GO_NEW_STATE=$nstate
    DNS_STATE_GO_NEW_FAILS=$nfails; DNS_STATE_GO_NEW_OKS=$noks; DNS_STATE_GO_HINT=$hint
    DNS_STATE_GO_HINT_CHANGED=$hchg; DNS_STATE_GO_FIRST_FAIL=$first; DNS_STATE_GO_RESTART=$rest
    DNS_STATE_GO_RESTART_KIND=$rkind; DNS_STATE_GO_NEED_CLAIM=$claim; DNS_STATE_GO_FALLBACK=$fb
    DNS_STATE_GO_FORCE_FB=$forc; DNS_STATE_GO_FORCE_FB_EXP=$fexp; DNS_STATE_GO_NEW_LAST_RESTART=$nlast
    DNS_STATE_GO_LAST_OK_LOG=$lok; DNS_STATE_GO_OK_EVENT=$okev; DNS_STATE_GO_OK_LOG=$oklog
    return 0
  fi
  # ---- 失败路径：与旧 dns_probe_failed 的计数/阈值/claim 需求/预测 LAST 对照 ----
  [ "$nstate" = fail ] && [ "$noks" = 0 ] || return 1
  [ "$nfails" -eq $((oldfails + 1)) ] || return 1
  if [ "$nfails" = 1 ]; then [ "$first" = 1 ] || return 1; else [ "$first" = 0 ] || return 1; fi
  if [ "$hchg" = 1 ]; then
    [ "$oldhint" = 0 ] && [ "$hint" = 1 ] || return 1
  else
    [ "$hint" = "$oldhint" ] || return 1
  fi
  if [ "$stopped" = 1 ]; then
    [ "$rest" = 1 ] && [ "$rkind" = stopped ] || return 1
  else
    [ "$rkind" != stopped ] || return 1
    if [ "$rest" = 1 ]; then [ "$rkind" = normal ] || return 1; else [ "$rkind" = none ] || return 1; fi
  fi
  # 结构关系（不重算 2-strike/冷却/fallback 阈值——阈值决策归 Go；这里只拦自相矛盾的坏 KV）：
  # force_fb ⇒ fallback 且非 T；force_fb ⇒ need_claim；exp 必须 >= now；不写 force_fb 时 exp=0。
  if [ "$stopped" = 1 ] && { [ "$fb" != 0 ] || [ "$forc" != 0 ]; }; then return 1; fi
  if [ "$forc" = 1 ]; then
    [ "$fb" = 1 ] && [ "$fexp" -ge "$now" ] || return 1
  else
    [ "$fexp" = 0 ] || return 1
  fi
  _needc=0
  [ "$rest" = 1 ] && _needc=1
  [ "$forc" = 1 ] && _needc=1
  [ "$claim" = "$_needc" ] || return 1
  _nlast=$oldlast
  if [ "$rest" = 1 ] || [ "$forc" = 1 ]; then _nlast=$now; fi
  [ "$nlast" = "$_nlast" ] || return 1
  [ "$okev" = 0 ] && [ "$oklog" = 0 ] && [ "$lok" = "$oldoklog" ] || return 1
  DNS_STATE_GO_ACTION=$act; DNS_STATE_GO_IGNORE=$ign; DNS_STATE_GO_NEW_STATE=$nstate
  DNS_STATE_GO_NEW_FAILS=$nfails; DNS_STATE_GO_NEW_OKS=$noks; DNS_STATE_GO_HINT=$hint
  DNS_STATE_GO_HINT_CHANGED=$hchg; DNS_STATE_GO_FIRST_FAIL=$first; DNS_STATE_GO_RESTART=$rest
  DNS_STATE_GO_RESTART_KIND=$rkind; DNS_STATE_GO_NEED_CLAIM=$claim; DNS_STATE_GO_FALLBACK=$fb
  DNS_STATE_GO_FORCE_FB=$forc; DNS_STATE_GO_FORCE_FB_EXP=$fexp; DNS_STATE_GO_NEW_LAST_RESTART=$nlast
  DNS_STATE_GO_LAST_OK_LOG=$lok; DNS_STATE_GO_OK_EVENT=$okev; DNS_STATE_GO_OK_LOG=$oklog
  return 0
}

# 一次"彻底失败"（UDP+TCP 都不对）的 DNS 探针结果：
#   - x DNS_HINT_AFTER 次：置 dns_hint=1（decide → dns_failover=1，仅诊断/UI；不再切客户端 DNAT）
#   - x DNS_RESTART_AFTER 次且过了冷却：置 DNS_RESTART_PENDING=1，由主循环在 net.json 写完后
#     统一异步重启 5353（此时 dnsmasq 读到的 fail_open 已是最新，避免拿旧上游白重启）。
#   - 5353 进程状态 T/t（被 SIGSTOP 冻结）：无视冷却立即重启（1.79 冻结恢复 ≤5s）。
dns_probe_failed() { # $1=now
  local now="${1:-0}" _stopped=0
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  dns5353_stopped && _stopped=1
  case "${DNS_GRACE_UNTIL:-0}" in ''|*[!0-9]*) DNS_GRACE_UNTIL=0 ;; esac
  # 1.96（阶段 2g）：纯计数/阈值/决策优先 Go `ah-netd dnsstate`（DNS_STATE_GO=1 默认；=0/不可执行/坏 KV 回落旧逻辑）。
  # Go 只算下一状态 + 本轮动作；事件/日志/claim 文件/force_fb 写入/上下文采集仍在本函数，顺序与旧逐行一致。
  if [ "${DNS_STATE_GO:-1}" = 1 ] && command -v dns_state_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then
    if dns_state_go fail "$now" "$_stopped"; then
      case "$DNS_STATE_GO_ACTION" in
        grace)
          log "DNS probe failed inside post-restart grace (${DNS_RESTART_GRACE}s) → retry next loop, not counted (pid $(cat "$NETMON_DIR/dns.pid" 2>/dev/null))"
          return 0 ;;
        watch_restart)
          log "DNS probe failed while watchdog restart in progress (${DNS_WATCH_RESTART##*/}) → ignore"
          return 0 ;;
      esac
      DNS_PROBE_STATE=$DNS_STATE_GO_NEW_STATE
      DNS_PROBE_FAILS=$DNS_STATE_GO_NEW_FAILS
      DNS_PROBE_OKS=$DNS_STATE_GO_NEW_OKS
      if [ "$DNS_STATE_GO_FIRST_FAIL" = 1 ]; then
        event dns_probe_fail "$DNS_PROBE_NAME"
        dns_probe_fail_context
      fi
      DNS_PROBE_HINT=$DNS_STATE_GO_HINT
      if [ "$DNS_STATE_GO_HINT_CHANGED" = 1 ]; then
        log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 no correct answer) → dns_hint=1 (diagnostic only; client DNS stays on 5353, upstream failover handles it)"
        event dns_probe_fallback "$DNS_PROBE_NAME"
      fi
      case "$LAST_DNS_RESTART" in ''|*[!0-9]*) LAST_DNS_RESTART=0 ;; esac
      if [ "$DNS_STATE_GO_NEED_CLAIM" = 1 ] && ! dns_restart_claim "$now"; then
        log "DNS probe failed x$DNS_PROBE_FAILS ($DNS_PROBE_NAME) → restart already requested within ${DNS_RESTART_CLAIM_WINDOW}s; skip duplicate"
        return 0
      fi
      if [ "$DNS_STATE_GO_RESTART" = 1 ]; then
        LAST_DNS_RESTART=$now
        DNS_RESTART_PENDING=1
        if [ "$DNS_STATE_GO_RESTART_KIND" = stopped ]; then
          log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 process stopped/T) → immediate restart (cooldown bypass; owner: netmon)"
        else
          log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 no correct answer) → restart netmon dnsmasq (owner: netmon)"
        fi
        event dns_probe_restart "$DNS_PROBE_NAME"
      fi
      if [ "$DNS_STATE_GO_FORCE_FB" = 1 ]; then
        # 写前再读一次 dns.force_fb（旧 shell 在 claim 之后也重读）：并发期间已有未过期值 → 不覆盖/不重复事件。
        local _ff _need=0 _exp
        _ff=$(cat "$DNS_FORCE_FB" 2>/dev/null | tr -d ' \r\n')
        case "$_ff" in ''|*[!0-9]*) _need=1 ;; *) [ "$_ff" -le "$now" ] && _need=1 ;; esac
        if [ "$_need" = 1 ]; then
          _exp=$DNS_STATE_GO_FORCE_FB_EXP
          if printf '%s\n' "$_exp" > "$DNS_FORCE_FB.$$" 2>/dev/null && mv -f "$DNS_FORCE_FB.$$" "$DNS_FORCE_FB" 2>/dev/null; then
            log "⚠ DNS probe failed x$DNS_PROBE_FAILS → upstream failover to ${DNS_FALLBACK} for ${DNS_FALLBACK_TTL}s; restart 5353 (owner: netmon)"
            event dns_upstream_fallback "ttl=$DNS_FALLBACK_TTL"
            DNS_RESTART_PENDING=1
            LAST_DNS_RESTART=$now
          else
            rm -f "$DNS_FORCE_FB.$$" 2>/dev/null
          fi
        fi
      fi
      return 0
    fi
  fi
  if [ "$now" -lt "$DNS_GRACE_UNTIL" ]; then
    log "DNS probe failed inside post-restart grace (${DNS_RESTART_GRACE}s) → retry next loop, not counted (pid $(cat "$NETMON_DIR/dns.pid" 2>/dev/null))"
    return 0
  fi
  # 看门狗已触发重启（T 或 S 挂死）的 4s 内：主循环的探针失败是旧 socket 的尾巴，不计数。
  _wr=$(cat "$DNS_WATCH_RESTART" 2>/dev/null | tr -d ' \r\n')
  case "$_wr" in ''|*[!0-9]*) _wr=0 ;; esac
  if [ $((now - _wr)) -lt 4 ]; then
    log "DNS probe failed while watchdog restart in progress (${DNS_WATCH_RESTART##*/}) → ignore"
    return 0
  fi
  DNS_PROBE_STATE=fail
  DNS_PROBE_FAILS=$((DNS_PROBE_FAILS + 1))
  DNS_PROBE_OKS=0
  [ "$DNS_PROBE_FAILS" = 1 ] && event dns_probe_fail "$DNS_PROBE_NAME"
  # 1.95：仅首次计数失败（事件 dns_probe_fail 之后）抓只读上下文并写新事件 + 一行日志；
  # 旧 dns_probe_fail detail 不变，下面 2-strike/冷却/force_fb/重启逻辑完全不动。
  if [ "$DNS_PROBE_FAILS" = 1 ]; then
    dns_probe_fail_context
  fi
  if [ "$DNS_PROBE_FAILS" -ge "$DNS_HINT_AFTER" ] && [ "$DNS_PROBE_HINT" != 1 ]; then
    DNS_PROBE_HINT=1
    log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 no correct answer) → dns_hint=1 (diagnostic only; client DNS stays on 5353, upstream failover handles it)"
    event dns_probe_fallback "$DNS_PROBE_NAME"
  fi
  case "$LAST_DNS_RESTART" in ''|*[!0-9]*) LAST_DNS_RESTART=0 ;; esac
  # 1.82 去重：本轮若会请求重启（T 立即 / 2-strike+冷却 / 需要写 force_fb），先 3s 共享占位；
  # 失败说明主循环 early-T 或看门狗刚请求过 → 不再重复排重启/重复写 force_fb。
  _need_claim=0
  if [ "$_stopped" = 1 ] || { [ "$DNS_PROBE_FAILS" -ge "$DNS_RESTART_AFTER" ] && [ $((now - LAST_DNS_RESTART)) -ge "$DNS_RESTART_COOLDOWN" ]; }; then
    _need_claim=1
  fi
  if [ "$DNS_PROBE_FAILS" -ge "$DNS_FALLBACK_AFTER" ] && [ "$_stopped" != 1 ]; then
    _ff0=$(cat "$DNS_FORCE_FB" 2>/dev/null | tr -d ' \r\n')
    case "$_ff0" in ''|*[!0-9]*) _need_claim=1 ;; *) [ "$_ff0" -le "$now" ] && _need_claim=1 ;; esac
  fi
  if [ "$_need_claim" = 1 ] && ! dns_restart_claim "$now"; then
    log "DNS probe failed x$DNS_PROBE_FAILS ($DNS_PROBE_NAME) → restart already requested within ${DNS_RESTART_CLAIM_WINDOW}s; skip duplicate"
    return 0
  fi
  # T/t 冻结：无视连续次数与 30s 冷却立即重启；普通失败：连续 DNS_RESTART_AFTER(2) 次且过冷却。
  if [ "$_stopped" = 1 ] || { [ "$DNS_PROBE_FAILS" -ge "$DNS_RESTART_AFTER" ] && [ $((now - LAST_DNS_RESTART)) -ge "$DNS_RESTART_COOLDOWN" ]; }; then
    LAST_DNS_RESTART=$now
    DNS_RESTART_PENDING=1
    if [ "$_stopped" = 1 ]; then
      log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 process stopped/T) → immediate restart (cooldown bypass; owner: netmon)"
    else
      log "⚠ DNS probe failed x$DNS_PROBE_FAILS ($ALIAS:5353 no correct answer) → restart netmon dnsmasq (owner: netmon)"
    fi
    event dns_probe_restart "$DNS_PROBE_NAME"
  fi
  # 健康驱动的上游 failover：普通重启（同主上游）x2 仍失败 → 切 VPN_SHARE_DNS_FALLBACK 120s。
  # 只写一次（未过期的 force_fb 存在就不重复写/不重复重启）；TTL 过期后 netmon 下次 tick
  # 会把主上游切回隧道 DNS（dns_upstream 的 up 变化触发一次正常重启）。
  if [ "$DNS_PROBE_FAILS" -ge "$DNS_FALLBACK_AFTER" ] && [ "$_stopped" != 1 ]; then
    # 冻结(T/t) 不走上游 failover：重启同主上游即可恢复；换 223.5.5.5 只会多一次重启+120s TTL。
    local _ff _need=0 _exp
    _ff=$(cat "$DNS_FORCE_FB" 2>/dev/null | tr -d ' \r\n')
    case "$_ff" in ''|*[!0-9]*) _need=1 ;; *) [ "$_ff" -le "$now" ] && _need=1 ;; esac
    if [ "$_need" = 1 ]; then
      _exp=$((now + DNS_FALLBACK_TTL))
      if printf '%s\n' "$_exp" > "$DNS_FORCE_FB.$$" 2>/dev/null && mv -f "$DNS_FORCE_FB.$$" "$DNS_FORCE_FB" 2>/dev/null; then
        log "⚠ DNS probe failed x$DNS_PROBE_FAILS → upstream failover to ${DNS_FALLBACK} for ${DNS_FALLBACK_TTL}s; restart 5353 (owner: netmon)"
        event dns_upstream_fallback "ttl=$DNS_FALLBACK_TTL"
        DNS_RESTART_PENDING=1
        LAST_DNS_RESTART=$now
      else
        rm -f "$DNS_FORCE_FB.$$" 2>/dev/null
      fi
    fi
  fi
}

dns_probe_succeeded() { # $1=now
  local now="${1:-0}"
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  # 1.96（阶段 2g）：成功重置/ok 事件/60s 日志决策优先 Go `ah-netd dnsstate`；=0/不可执行/坏 KV 回落旧逻辑。
  if [ "${DNS_STATE_GO:-1}" = 1 ] && command -v dns_state_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then
    if dns_state_go ok "$now"; then
      DNS_PROBE_STATE=$DNS_STATE_GO_NEW_STATE
      if [ "$DNS_STATE_GO_OK_EVENT" = 1 ]; then
        log "DNS probe: 5353 answers correctly again ($DNS_ANSWER; after $DNS_PROBE_FAILS fails, hint=$DNS_PROBE_HINT, pid=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null))"
        event dns_probe_ok "$DNS_ANSWER"
      fi
      DNS_PROBE_FAILS=$DNS_STATE_GO_NEW_FAILS
      DNS_PROBE_HINT=$DNS_STATE_GO_HINT
      if [ "$DNS_STATE_GO_OK_LOG" = 1 ]; then
        LAST_DNS_OK_LOG=$now
        log "DNS probe ok (5353 answered $DNS_PROBE_NAME → $DNS_ANSWER)"
      fi
      return 0
    fi
  fi
  DNS_PROBE_STATE=ok
  if [ "$DNS_PROBE_FAILS" -gt 0 ] || [ "$DNS_PROBE_HINT" = 1 ]; then
    log "DNS probe: 5353 answers correctly again ($DNS_ANSWER; after $DNS_PROBE_FAILS fails, hint=$DNS_PROBE_HINT, pid=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null))"
    event dns_probe_ok "$DNS_ANSWER"
  fi
  DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
  if [ $((now - LAST_DNS_OK_LOG)) -ge 60 ]; then
    LAST_DNS_OK_LOG=$now
    log "DNS probe ok (5353 answered $DNS_PROBE_NAME → $DNS_ANSWER)"
  fi
}

# fail_open 0↔1：5353 的主上游要在 隧道 DNS ↔ 223.5.5.5 之间切换（dns_upstream()）。
# 不去等 netmon 的 30s tick，尽快请它重启 5353；DNS_FO_DEBOUNCE 秒内至多一次，
# 防止 VPN 抖动时反复重启（被合并的那次最迟由 netmon tick 收敛）。与探针冷却独立。
dns_failopen_switch() { # $1=new fail_open (0|1) [$2=now]
  local now="${2:-}" last
  [ -n "$now" ] || now=$(date +%s)
  last=$LAST_DNS_FO_RESTART
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge "$DNS_FO_DEBOUNCE" ] || return 1
  LAST_DNS_FO_RESTART=$now
  DNS_RESTART_PENDING=1
  # 也让看门狗 3s 内不重复触发（若探针失败已占位则失败，无妨：本次本来就会重启）。
  dns_restart_claim "$now" >/dev/null 2>&1 || :
  log "fail-open=$1 → restart 5353 to switch DNS upstream (owner: netmon, debounce ${DNS_FO_DEBOUNCE}s)"
  event dns_upstream_switch "fail_open=$1"
  return 0
}

# fail-open 退出门（2.05 后续）：decide 的 latch 1→0 不能直接宣告恢复（旧逻辑在 netctl 还没
# 把 20450/2001 装回来时就切回隧道 DNS；pathprobe 仍按 direct 期望 → 恢复后又被判 weak，
# 于是 fail-open 在数秒内来回振荡、反复重启 DNS 并误触 restart storm 告警）。
# 现在分两段：
#   1) pending：FO=0 写入 net.json 让 netctl 恢复隧道路由；但 latch 保持 1、DNS 仍用 223.5.5.5；
#      probe_path 在 FAILOPEN_RECOVERING=1 时改按 relay 期望，确认 20450→sb0 实际生效；
#   2) confirmed：path_ok=1 且 client_path=relay 才清 latch/记录 recovered/重启切回隧道 DNS。
# 若期间 VPN/tunshare/sing-box 又不健康，或超时（默认 120s），回到 fail-open（不重启 DNS）。
# 参数：now raw_fo raw_dnsfo raw_latch raw_note health ts_ok sb_ok path_ok client_path old_latch
# 结果写回全局 FO DNSFO LATCH_NEXT DNOTE FAILOPEN_RECOVERING FAILOPEN_RECOVER_START FAILOPEN_RECOVER_EVENT。
failopen_recovery_gate() {
  local now="$1" rfo="$2" rdnsfo="$3" rlatch="$4" rnote="$5" health="$6" tsok="$7" sbok="$8" pok="$9" cpath="${10}" oldlatch="${11:-0}"
  local timeout="${FAILOPEN_RECOVER_TIMEOUT:-120}"
  case "$timeout" in ''|*[!0-9]*|0) timeout=120 ;; esac
  FO="$rfo"; DNSFO="$rdnsfo"; LATCH_NEXT="$rlatch"; DNOTE="$rnote"
  FAILOPEN_RECOVER_EVENT=""
  if [ "${FAILOPEN_RECOVERING:-0}" = 1 ]; then
    FO=0; DNSFO=1; LATCH_NEXT=1; DNOTE="waiting for tunnel route confirmation"
    if [ "$health" != "up" ] || [ "$tsok" != 1 ] || [ "$sbok" != 1 ]; then
      FO=1; DNSFO=1; LATCH_NEXT=1; FAILOPEN_RECOVERING=0; FAILOPEN_RECOVER_START=0
      DNOTE="tunnel prerequisites lost ($health/$tsok/$sbok)"
      FAILOPEN_RECOVER_EVENT="aborted"
    elif [ "$pok" = 1 ] && [ "$cpath" = "relay" ]; then
      FO="$rfo"; DNSFO="$rdnsfo"; LATCH_NEXT=0
      FAILOPEN_RECOVERING=0; FAILOPEN_RECOVER_START=0
      DNOTE="tunnel route confirmed"
      FAILOPEN_RECOVER_EVENT="confirmed"
    elif [ $((now - ${FAILOPEN_RECOVER_START:-0})) -ge "$timeout" ]; then
      FO=1; DNSFO=1; LATCH_NEXT=1
      FAILOPEN_RECOVERING=0; FAILOPEN_RECOVER_START=0
      DNOTE="tunnel route not confirmed within ${timeout}s"
      FAILOPEN_RECOVER_EVENT="timeout"
    fi
  elif [ "$oldlatch" = 1 ] && [ "$rlatch" = 0 ] && [ "$rfo" = 0 ]; then
    FAILOPEN_RECOVERING=1; FAILOPEN_RECOVER_START="$now"
    FO=0; DNSFO=1; LATCH_NEXT=1
    DNOTE="waiting for tunnel route confirmation"
    FAILOPEN_RECOVER_EVENT="pending"
  fi
  return 0
}

# ---------------- 客户端视角路径探针 ----------------
# 用真实客户端源地址做一次内核路由查询：
#   ip route get 1.1.1.1 from <client> iif <iface> → dev ?
# 这是客户端第一跳实际会走的路由（与 vs_path_ok 同一算法，但状态由决策器记录）。
# 1.93（阶段 2d）：ip 查询执行 + relay/direct/weak 判定优先 Go `ah-netd pathprobe`
# （--ifaces/--health/--tun-ready/--latch，输出 path_ok/client_path/client_src/path_why）；
# 不可执行（126/127）/非 0/输出不合法时回落下面旧 shell 实现（PATH_PROBE_GO=0 强制旧路径）。
# **状态机仍在 shell**：PATH_TS/PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY 落值、PATH_FAILS 计数、
# net.json/日志/事件，以及 IFACES 为空的「no share iface」早退（不改 PATH_FAILS）都留在 probe_path。
path_probe_go() {
  # 调 ah-netd pathprobe 并解析 stdout；rc=0 且 KV 合法 → 写 PATH_GO_OK/CLIENT_PATH/CLIENT_SRC/WHY 并返回 0；
  # 其余（126/127 不可执行、非 0、超时、输出不合法）返回 1 → probe_path 回落旧 shell 实现。
  local out rc k v ok cp cs why pl="${1:-${FAILOPEN_LATCH:-1}}"
  ok=""; cp=""; cs=""; why=""
  out=$(timeout 10 "$MODDIR/bin/ah-netd" pathprobe --ifaces "$IFACES" \
    --health "${HEALTH_STATE:-unknown}" --tun-ready "${P_TUN_READY:-0}" --latch "$pl" 2>/dev/null); rc=$?
  # 上面 latch 缺省 1（不是 0）：旧 shell 只在 latch 恰为 "0" 时期望 relay，空值按 direct 处理。
  case "$rc" in
    0) ;;
    126|127) return 1 ;;  # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落旧 shell
    *) return 1 ;;        # Go 自身失败/超时 → 回落旧 shell
  esac
  while IFS='=' read -r k v; do
    case "$k" in
      path_ok) ok=$v ;;
      client_path) cp=$v ;;
      client_src) cs=$v ;;
      path_why) why=$v ;;
    esac
  done <<EOF
$out
EOF
  case "$ok" in 0|1) ;; *) return 1 ;; esac
  case "$cp" in
    weak) [ "$ok" = 0 ] || return 1 ;;                 # weak ⇔ path_ok=0
    relay|direct|unknown) [ "$ok" = 1 ] || return 1 ;; # 成功/无客户端源 ⇔ path_ok=1
    *) return 1 ;;
  esac
  [ -n "$why" ] || return 1
  PATH_GO_OK=$ok; PATH_GO_CLIENT_PATH=$cp; PATH_GO_CLIENT_SRC=$cs; PATH_GO_WHY=$why
  return 0
}

probe_path() {
  local now ifc src out dev rules has204 weak=0 any=0 expected path word expect_latch
  now=$(date +%s)
  PATH_TS=$now
  PATH_OK=1; PATH_WHY=""; CLIENT_PATH=unknown; CLIENT_SRC=""
  [ -n "$IFACES" ] || { PATH_WHY="no share iface"; return 0; }
  # fail-open 恢复确认期间（FAILOPEN_RECOVERING=1）按 relay 期望探测实际隧道路由；
  # 平时沿用 FAILOPEN_LATCH 的 direct/relay 期望，与原行为一致。
  expect_latch="${FAILOPEN_LATCH:-1}"
  [ "${FAILOPEN_RECOVERING:-0}" = 1 ] && expect_latch=0
  # 1.93（阶段 2d）：Go 优先（ip rule/neigh/addr/route get + relay/direct/weak 判定）。
  # 旧 shell 实现原样保留在下面作回落；Go 正常完成时以它的结论为准（path_ok=0 也是有效结果）。
  if [ -x "$MODDIR/bin/ah-netd" ] && [ "${PATH_PROBE_GO:-1}" = "1" ] && command -v path_probe_go >/dev/null 2>&1; then
    if path_probe_go "$expect_latch"; then
      PATH_OK=$PATH_GO_OK; CLIENT_PATH=$PATH_GO_CLIENT_PATH; CLIENT_SRC=$PATH_GO_CLIENT_SRC; PATH_WHY=$PATH_GO_WHY
      if [ "$PATH_OK" = 1 ]; then PATH_FAILS=0; else PATH_FAILS=$((PATH_FAILS + 1)); fi
      return 0
    fi
  fi
  rules=$(ip -4 rule show 2>/dev/null)
  # 期望：前一拍的决策 + tunshare ready 都为"该走隧道"时，才要求 20450→sb0。
  expected=direct
  if [ "$HEALTH_STATE" = "up" ] && [ "${P_TUN_READY:-0}" = "1" ] && [ "$expect_latch" = "0" ]; then expected=relay; fi
  for ifc in $IFACES; do
    src=$(nl_client_src "$ifc")
    [ -n "$src" ] || continue
    out=$(ip route get 1.1.1.1 from "$src" iif "$ifc" 2>/dev/null | head -1)
    dev=$(printf '%s\n' "$out" | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i+1); exit } }')
    [ -n "$dev" ] || continue
    any=1; CLIENT_SRC=$src
    has204=0
    case "$rules" in
      *"20450:"*"iif $ifc "*) has204=1 ;;
    esac
    if [ "$expected" = "relay" ]; then
      if [ "$has204" = 1 ] && [ "$dev" = "sb0" ]; then
        CLIENT_PATH=relay; PATH_WHY="$ifc: $src → sb0 (20450)"
      else
        weak=1; CLIENT_PATH=weak; PATH_WHY="$ifc: $src → $dev (期望 sb0/20450，实际 20450=$has204)"
      fi
    else
      if [ "$has204" = 0 ] && [ "$dev" != "sb0" ]; then
        CLIENT_PATH=direct; PATH_WHY="$ifc: $src → $dev (直连兜底)"
      else
        weak=1; CLIENT_PATH=weak; PATH_WHY="$ifc: $src → $dev (期望直连，实际 20450=$has204)"
      fi
    fi
    [ "$weak" = 0 ] || break
  done
  if [ "$any" = 0 ]; then
    CLIENT_PATH=unknown; PATH_WHY="no client src"; PATH_OK=1
  elif [ "$weak" = 1 ]; then
    PATH_OK=0
  fi
  if [ "$PATH_OK" = 1 ]; then PATH_FAILS=0; else PATH_FAILS=$((PATH_FAILS + 1)); fi
  return 0
}

# ---------------- VIP 探针 ----------------
# VIP DNAT 规则注释：netctl 迁入后的新注释 ahctl-vip；过渡期仍兼容旧 ah-vip。
# netctl 把新规则放在自定义链 AHCTL_VIP_PRE/OUT/POST（PREROUTING 只有 `-j AHCTL_VIP_PRE`
# 跳转、不带注释），所以查整张 nat 表而不能只看 PREROUTING；旧版 ah-vip 直接规则也在其中。
# 入参是 `iptables -t nat -S` 的输出（调用方已去掉双引号，兼容带引号的输出）。
vip_rule_present() {
  case "$1" in
    *"--comment ahctl-vip"*|*"--comment ah-vip"*) return 0 ;;
  esac
  return 1
}

# 1.93（阶段 2d）：VIP 启用判定 / nat 规则查询 / target 解析 / ping 执行优先 Go `ah-netd vipprobe`
# （--conf/--vip-state，输出 vip_ok/vip_target/vip_why）；不可执行（126/127）/非 0/输出不合法时
# 回落下面旧 shell 实现（VIP_PROBE_GO=0 强制旧路径）。**状态机/日志/事件仍在 shell**：
# VIP_OK/VIP_TARGET/VIP_LAST_OK 更新、vip_ok/vip_degraded 事件与日志都留在 probe_vip。
vip_probe_go() {
  # 调 ah-netd vipprobe 并解析 stdout；rc=0 且 KV 合法 → 写 VIP_GO_OK/VIP_GO_TARGET/VIP_GO_WHY 并返回 0；
  # 其余（126/127 不可执行、非 0、超时、输出不合法）返回 1 → probe_vip 回落旧 shell 实现。
  local out rc k v ok target why
  ok=""; target=""; why=""
  out=$(timeout 10 "$MODDIR/bin/ah-netd" vipprobe --conf "$CONF" --vip-state "$VIP_STATE" 2>/dev/null); rc=$?
  case "$rc" in
    0) ;;
    126|127) return 1 ;;  # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落旧 shell
    *) return 1 ;;        # Go 自身失败/超时 → 回落旧 shell
  esac
  while IFS='=' read -r k v; do
    case "$k" in
      vip_ok) ok=$v ;;
      vip_target) target=$v ;;
      vip_why) why=$v ;;
    esac
  done <<EOF
$out
EOF
  case "$ok" in 0|1) ;; *) return 1 ;; esac
  case "$why" in
    disabled) [ "$ok" = 1 ] || return 1 ;;
    "rule missing") [ "$ok" = 0 ] || return 1 ;;
    ok|"ping failed")
      [ -n "$target" ] || return 1
      case "$target" in *[!0-9.]*) return 1 ;; esac
      if [ "$why" = ok ]; then [ "$ok" = 1 ] || return 1; else [ "$ok" = 0 ] || return 1; fi ;;
    "target invalid") [ "$ok" = 0 ] || return 1 ;;
    *) return 1 ;;
  esac
  VIP_GO_OK=$ok; VIP_GO_TARGET=$target; VIP_GO_WHY=$why
  return 0
}

probe_vip() {
  local now enabled=0 rules target
  now=$(date +%s)
  VIP_TS=$now
  # 1.93（阶段 2d）：Go 优先（enabled / nat 规则 / target / ping）；旧 shell 实现原样保留作回落。
  if [ -x "$MODDIR/bin/ah-netd" ] && [ "${VIP_PROBE_GO:-1}" = "1" ] && command -v vip_probe_go >/dev/null 2>&1; then
    if vip_probe_go; then
      case "$VIP_GO_WHY" in
        disabled)
          # 未启用：旧 shell 置 VIP_OK=1、VIP_TARGET=""，不改 VIP_LAST_OK、不记日志/事件。
          VIP_OK=1; VIP_TARGET=""; return 0 ;;
        "rule missing")
          # 旧 shell 此时不更新 VIP_TARGET（保持上一拍值），只置 VIP_OK=0 并记日志/事件。
          VIP_OK=0
          # 2.00：只在状态从正常→缺失时记一次；旧版每 15s 重复告警（热点关闭时 237 次/2h）。
          if [ "$VIP_LAST_OK" != 0 ]; then
            log "⚠ vip probe: VIP DNAT rule missing (comment ahctl-vip/ah-vip)"
            [ "$VIP_LAST_OK" = 1 ] && event vip_degraded "rule missing"
          fi
          VIP_LAST_OK=0; return 0 ;;
      esac
      VIP_TARGET=$VIP_GO_TARGET; VIP_OK=$VIP_GO_OK
      if [ "$VIP_OK" = 1 ] && [ "$VIP_LAST_OK" != 1 ]; then
        log "· vip probe recovered (target $VIP_TARGET)"; event vip_ok "$VIP_TARGET"
      elif [ "$VIP_OK" != 1 ] && [ "$VIP_LAST_OK" = 1 ]; then
        log "⚠ vip probe failed (target ${VIP_TARGET:-?})"; event vip_degraded "target ${VIP_TARGET:-?}"
      fi
      VIP_LAST_OK=$VIP_OK
      return 0
    fi
  fi
  case "$(sed -n 's/^VIP_FORWARD=//p' "$CONF" 2>/dev/null | tail -1 | tr -d ' \r\"')" in 1) enabled=1 ;; esac
  [ -f "$VIP_STATE" ] && enabled=1
  if [ "$enabled" != 1 ]; then
    VIP_OK=1; VIP_TARGET=""
    return 0
  fi
  rules=$(iptables -w 5 -t nat -S 2>/dev/null | tr -d '"')
  if ! vip_rule_present "$rules"; then
    VIP_OK=0
    if [ "$VIP_LAST_OK" != 0 ]; then
      log "⚠ vip probe: VIP DNAT rule missing (comment ahctl-vip/ah-vip)"
      [ "$VIP_LAST_OK" = 1 ] && event vip_degraded "rule missing"
    fi
    VIP_LAST_OK=0; return 0
  fi
  target=$(head -1 "$VIP_STATE" 2>/dev/null | cut -d'|' -f3)
  VIP_TARGET=$target
  case "$target" in
    ''|*[!0-9.]*) VIP_OK=0 ;;
    *) if ping -c 1 -W 1 "$target" >/dev/null 2>&1; then VIP_OK=1; else VIP_OK=0; fi ;;
  esac
  if [ "$VIP_OK" = 1 ] && [ "$VIP_LAST_OK" != 1 ]; then
    log "· vip probe recovered (target $VIP_TARGET)"; event vip_ok "$VIP_TARGET"
  elif [ "$VIP_OK" != 1 ] && [ "$VIP_LAST_OK" = 1 ]; then
    log "⚠ vip probe failed (target ${VIP_TARGET:-?})"; event vip_degraded "target ${VIP_TARGET:-?}"
  fi
  VIP_LAST_OK=$VIP_OK
  return 0
}

# 主循环节拍睡眠：切成 0.25s 片（1.79；原 0.5s）；若 5354 CPU 重启请求文件或 netwatch 的
# wake 文件出现则提前醒来。wake 由下一轮开头消费（rm -f）并立即重跑 DNS/路径探针 + reconcile
# （VPN 探针最多推迟 2s，见主循环开头）；不在 sleep 里删，避免文件在探针前被删掉后又立刻被写→忙等。
# 0.25s 片让「netmon 重启完成 → wake → 复探」最多再等 0.25s（≤5s 恢复的一环）。
# 1.95（阶段 2f）：Go `ah-netd wakewait` 优先（inotify 等 wake/CELL_CPU_REQ；超时=原切片时长）；
# 不可用/坏 KV/非 0（含旧 bin exit 2、timeout 124）→ 回落下面原 0.25s 循环。rc=0 即本次等待完成。
wakewait_go() {
  local _out _rc _k _v _woke _reason
  # 2.01：直接调用（去掉每轮多 fork 的 `timeout 10` 壳）：Go wakewait 自身有 --timeout "$1"
  #（1–2s，inotify/poll 到点返回）与 --poll-ms 250 上限，旧 timeout 10 只是额外进程/唤醒。
  _out=$("$MODDIR/bin/ah-netd" wakewait --wake-file "$AH_STATE_DIR/wake" \
    --also-file "${CELL_CPU_REQ:-}" --timeout "$1" --poll-ms 250 2>/dev/null); _rc=$?
  [ "$_rc" -eq 0 ] || return 1
  _woke=""; _reason=""
  while IFS='=' read -r _k _v; do
    case "$_k" in
      woke) _woke=$_v ;;
      reason) _reason=$_v ;;
    esac
  done <<EOF
$_out
EOF
  case "${_woke:-}" in 0|1) ;; *) return 1 ;; esac
  case "${_reason:-}" in exists|inotify|poll|also|timeout) ;; *) return 1 ;; esac
  if [ "$_woke" = 0 ] && [ "$_reason" != timeout ]; then return 1; fi
  if [ "$_woke" = 1 ] && [ "$_reason" = timeout ]; then return 1; fi
  WAKE_GO_WOKE=$_woke
  WAKE_GO_REASON=$_reason
  return 0
}

sleep_loop() {
  local _s="${1:-1}" _n=0 _max
  case "$_s" in ''|*[!0-9]*) _s=1 ;; esac
  # 1.95（阶段 2f）：Go 优先（inotify 等 wake/CELL_CPU_REQ；超时=原切片时长）。
  # WAKEWAIT_GO=0 / 无 ah-netd / helper 未定义 / 非 0 / 坏 KV → 回落下面原 0.25s 循环。
  if [ "${WAKEWAIT_GO:-1}" = 1 ] && [ -x "$MODDIR/bin/ah-netd" ] && command -v wakewait_go >/dev/null 2>&1; then
    if wakewait_go "$_s"; then return 0; fi
  fi
  _max=$((_s * 4))
  while [ "$_n" -lt "$_max" ]; do
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
    sleep 0.25 2>/dev/null || sleep 1
    _n=$((_n + 1))
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
  done
  return 0
}

# 5353 冻结/挂死快速看门狗（独立子进程）：主循环本身可能正卡在 VPN curl（--max-time 3 ×2 个
# URL）或 dig 超时里，无法及时看进程状态（14:00 实测拖到 5.6s/7.2s）。
# 1.79：每 0.25s 看 `/proc state T/t`（SIGSTOP）→ 写标记并直接 netmon dns restart。
# 1.80：再加 **S 状态挂死** 检测——12:22 事故是 S 状态 + UDP Recv-Q 177KB、不再读 socket。
#       每 0.5s 采样一次 `ss -lun` 的 192.168.1.1:5353 Recv-Q，连续 4 次(≈2s) ≥512 字节即重启。
#       每 8 拍 (~2s) 还查系统 dns_tether 是否重生 → 调 dhcpdns ensure（先写 DHCP DNS 再停）。
# 主循环的 early-T 处理看到标记（<4s）只设 grace、不再重复排重启（锁本来也会串行）。
# 3s 内共享去重占位：成功(0)=由本调用者发重启；失败(1)=已有路径刚请求过。
# set -C（noclobber）保证并发下只有一个 `>` 能创建成功；陈旧占位先删除再抢。
dns_restart_claim() { # $1=now
  local now="${1:-0}" f="$DNS_RESTART_REQ" last
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  last=$(cat "$f" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last="" ;; esac
  # 1.84：损坏/空占位文件会让 set -C 永远失败 → 视为陈旧，先删再抢（Go 侧同样处理）。
  if [ -z "$last" ] && [ -f "$f" ]; then rm -f "$f" 2>/dev/null; fi
  if [ -n "$last" ] && [ $((now - last)) -lt "$DNS_RESTART_CLAIM_WINDOW" ]; then
    return 1
  fi
  [ -n "$last" ] && rm -f "$f" 2>/dev/null
  if ( set -C; printf '%s\n' "$now" > "$f" ) 2>/dev/null; then
    return 0
  fi
  return 1
}

dns_watch_trigger() { # $1=reason 文案
  local p now
  now=$(date +%s)
  if ! dns_restart_claim "$now"; then
    log "dnsstop-watch: restart already requested within ${DNS_RESTART_CLAIM_WINDOW}s → skip duplicate ($1)"
    return 0
  fi
  p=$(cat "$NETMON_DIR/dns.pid" 2>/dev/null)
  printf '%s\n' "$now" > "$DNS_WATCH_RESTART.$$" 2>/dev/null && mv -f "$DNS_WATCH_RESTART.$$" "$DNS_WATCH_RESTART" 2>/dev/null
  log "⚠ dnsstop-watch: 5353 pid=$p $1 → netmon dns restart (independent of main-loop probes)"
  event dns_stopped_watch "$1 pid=$p"
  ( setsid sh "$NETMON_SH" dns restart >/dev/null 2>&1 </dev/null & ) 2>/dev/null
}

# 192.168.1.1:5353 的 UDP Recv-Q（字节）；读不到输出空。
dns_udp_recvq() {
  ss -lun 2>/dev/null | awk '/192\.168\.1\.1:5353/ { print $2; exit }'
}

# 系统 dns_tether 是否又出现（只认 dnsmasq --user dns_tether / --listen-mark）。
# 1.80 的 bug：pgrep 可用但没匹配时仍落到 `$PROC/[0-9]*` 全扫（每 2s 对 ~1000 进程各 fork
# 一次 cat），设备 load 飙升、看门狗被拖住数秒才看 T/S → T 冻结 drill 由 0.9s 退化到 3.6s。
# 1.81：pgrep 可用时无匹配直接 return 1；只有完全没有 pgrep（本机/极简系统）才扫描，测试用
# DNS_TETHER_SCAN=1 强制扫描假 $PROC。
dns_tether_running() {
  local p c
  if command -v pgrep >/dev/null 2>&1 && [ "${DNS_TETHER_SCAN:-0}" != 1 ]; then
    for p in $(pgrep -f -- '--user dns_tether' 2>/dev/null) $(pgrep -f -- '--listen-mark ' 2>/dev/null); do
      c=$(cat "$PROC/$p/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$c" in */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) return 0 ;; esac
    done
    return 1
  fi
  for p in "$PROC"/[0-9]*; do
    case "${p##*/}" in ''|*[!0-9]*) continue ;; esac
    c=$(cat "$p/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$c" in */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) return 0 ;; esac
  done
  return 1
}

# 1.84：看门狗主体已迁入 Go ah-netd（src/ahnetd/dnswatch.go），它每拍原子写
# $NETMON_DIR/dns.watch_go（epoch）。本 shell 循环变成**兜底**：心跳 ≤3s 新鲜时只
# sleep 不做任何检查；心跳过期/缺失（ah-netd 没跑、回退 shell netwatch、被停）→
# 立即恢复 1.80–1.83 的完整 T/S-hang/tether guard 逻辑。ah-netd 正常时由 Go 触发，
# 共享 dns.restart_req 去重（Go 用 O_EXCL 等效 set -C）。
dns_stop_watch_loop() {
  local now last=0 i=0 q hi=0 tether_last=0 hb
  while :; do
    # 2.00：Go 看门狗心跳新鲜时 shell 兜底 1s 醒来确认即可；心跳过期/缺失才回到 0.25s 细粒度。
    # 旧版无论 Go 是否接管都 4×/s 唤醒（该子进程 19h 累计 ~277s CPU）。
    _hb0=$(cat "$NETMON_DIR/dns.watch_go" 2>/dev/null | tr -d ' \r\n')
    case "$_hb0" in
      ''|*[!0-9]*) sleep 0.25 2>/dev/null || sleep 1 ;;
      # 2.02：心跳新鲜（≤3s）时 shell 兜底改为 2s 醒一次（Go 死掉后最坏 ~4–5s 接管，仍远小于探针/S-hang 窗口）；
      # 旧 1s 仍有 1×/s 基础唤醒。心跳过期/缺失立即回 0.25s 细粒度。
      # 2.03 审计：时钟回拨时 now-hb 为负 → 不能当作“心跳新鲜”而长期不回 0.25s 兜底。
      *) if [ $(( $(date +%s) - _hb0 )) -ge 0 ] && [ $(( $(date +%s) - _hb0 )) -le 3 ]; then sleep 2 2>/dev/null || sleep 1; else sleep 0.25 2>/dev/null || sleep 1; fi ;;
    esac
    hb=$(cat "$NETMON_DIR/dns.watch_go" 2>/dev/null | tr -d ' \r\n')
    case "$hb" in ''|*[!0-9]*) hb=0 ;; esac
    now=$(date +%s)
    # 2.03 审计（audit-review）：时钟回拨时 now<hb（hb 在未来）也必须立刻进入 shell 兜底，
    # 不能因为 now<=hb+3 / now-hb 为负而 continue 跳过 T 冻结/S-hang/tether 检查。
    if [ "$hb" -gt 0 ] && [ "$now" -ge "$hb" ] && [ $((now - hb)) -le 3 ]; then
      # Go 看门狗接管中：shell 退避（保留 last/tether_last，回退后不重置节流状态）。
      i=0; hi=0
      continue
    fi
    # 1.91（docs/44）：后台循环只启动时读过 config；这里每拍读实时 NETMON/NETMON_DNS，
    # 模块 DNS 关闭时不触发 T/S-hang 重启/不碰 tether（否则 shell 兜底会把 5353 又拉回）。
    _dn=$(sed -n 's/^NETMON_DNS=//p' "$CONF" 2>/dev/null | tail -n 1 | tr -d ' \r"')
    _nm=$(sed -n 's/^NETMON=//p' "$CONF" 2>/dev/null | tail -n 1 | tr -d ' \r"')
    if [ "$_dn" = "0" ] || [ "$_nm" = "0" ]; then i=0; hi=0; continue; fi
    i=$((i + 1))
    if dns5353_stopped; then
      # SIGSTOP/T 冻结：立即（2s 内最多一次）
      hi=0
      if [ $((now - last)) -ge 2 ]; then
        dns_watch_trigger "state=T"
        last=$now
      fi
    elif [ $((i % 2)) -eq 0 ]; then
      # S 状态挂死：Recv-Q 持续 ≥阈值（每 0.5s 采样，连续 4 次 ≈ 2s）
      q=$(dns_udp_recvq)
      case "$q" in ''|*[!0-9]*) q=0 ;; esac
      if [ "$q" -ge "${DNS_WATCH_Q_BYTES:-512}" ]; then
        hi=$((hi + 1))
      else
        hi=0
      fi
      if [ "$hi" -ge "${DNS_WATCH_Q_CHECKS:-4}" ] && [ $((now - last)) -ge 2 ]; then
        dns_watch_trigger "recvq=${q}B/${hi}checks (S-hang?)"
        last=$now
        hi=0
      fi
    fi
    # 系统 dns_tether 若重生：~2s 内交给 dhcpdns ensure（先写 DHCP DNS，再停）。
    # NETMON_DNS!=1（模块 DNS 代理关闭）时不碰 dns_tether（dhcpdns ensure 也只 set 不 kill）。
    if [ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ] \
       && [ ! -f /data/local/tmp/ah_dhcpdns.native ] \
       && [ $((i % ${DNS_TETHER_GUARD_EVERY:-8})) -eq 0 ] && [ $((now - tether_last)) -ge 5 ] && dns_tether_running; then
      tether_last=$now
      log "⚠ dnsstop-watch: system dns_tether reappeared → dhcpdns ensure (write DHCP DNS then stop)"
      timeout 15 sh "$MODDIR/tools/dhcpdns.sh" ensure >/dev/null 2>&1
    fi
  done
}

# ---------------- 主循环 ----------------
if [ "${1:-}" = "stop" ]; then
  # 兼容旧调用：停止由 supervisor 统一负责（不再自己写规则/删 12550）。
  echo "stabilityd stop 已废弃：请用 sh $MODDIR/tools/supervisor.sh stop" >&2
  exit 2
fi

if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null)
  if nl_pid_alive "$old" 'stabilityd\.sh'; then exit 0; fi
fi
echo $$ > "$PIDF"
printf '%s\n' -900 > "/proc/$$/oom_score_adj" 2>/dev/null
trap 'stop_cell_dns 2>/dev/null; [ -n "${DNS_WATCH_PID:-}" ] && kill "$DNS_WATCH_PID" 2>/dev/null; rm -f "$PIDF" "$CELL_CPU_REQ_WORK" "$DNS_WATCH_RESTART"; exit 0' TERM INT
log "started (probe=$SB_PATH_PROBE delay=$SB_FAILOPEN_DELAY fallback=$DNS_FALLBACK dns_probe_every=$DNS_PROBE_EVERY dns_restart_after=$DNS_RESTART_AFTER dns_hint_after=$DNS_HINT_AFTER dns_cooldown=$DNS_RESTART_COOLDOWN)"
event stability_start

# 独立 5353 冻结看门狗（子进程；trap 里 kill，supervisor stop 也会收掉后代）
DNS_WATCH_PID=""
dns_stop_watch_loop &
DNS_WATCH_PID=$!

while true; do
  read_cfg
  now=$(date +%s)
  # 1.91（docs/44）：NETMON_DNS=0 时模块 5353 是关的——不能按“5353 挂了”再把它拉起来；
  # 探针/hint/看门狗也全部跳过（否则 stabilityd 每轮 dns_ctl_async on 会无视 NETMON_DNS=0）。
  DNS_ON=0
  [ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ] && DNS_ON=1
  # netwatch/netd（netlink 事件）或 netmon（5353 重启完成）写 wake：消费掉并把
  # DNS/路径/对账定时器清零，立即复探 + reconcile。
  # 1.79：**不立刻重跑 VPN 探针**——把 PROBE_TS 设为 now（最多推迟 2s），否则一次 curl
  # generate_204（0.2~1s）会排在 DNS 复探前面，拖慢「重启完成 → 探针 ok」（≤5s 目标）。
  # 下一轮（1s 后）若 VPN 到期会正常探测；link 事件带来的 VPN 变化最多晚 2s 被发现。
  WOKE=0
  if [ -f "$AH_STATE_DIR/wake" ]; then
    rm -f "$AH_STATE_DIR/wake" 2>/dev/null
    WOKE=1
    PROBE_TS=$now; DNS_PROBE_TS=0; PATH_TS=0; LAST_NC_TS=0
  fi
  DNS_RESTART_PENDING=0
  nl_refresh
  nl_load_state

  # 下面这些是"上一拍"写下的意图/状态（决定路径探针该期待 relay 还是 direct）。
  P_TUN_READY=$S_TUN_READY
  SB_UID=${S_TUN_SB_UID:-0}
  [ -n "$SB_UID" ] || SB_UID=0
  IFACES=$(nl_share_ifaces)
  VIF=$(nl_tun_iface)
  ALIAS_UP=0; nl_alias_up && ALIAS_UP=1

  start_cell_dns
  cell_cpu_request
  cell_cpu_guard

  # ---- 进程存活 ----
  ts_ok=0; tunshare_alive && ts_ok=1
  sb_ok=0; singbox_alive && singbox_api_alive && sb_ok=1
  d53=0; [ "$ALIAS_UP" = 1 ] && dns5353_alive && d53=1
  fallback_alive=0; dns_cell_alive && fallback_alive=1
  DNS_PROC_STOPPED=0
  [ "$d53" = 1 ] && dns5353_stopped && DNS_PROC_STOPPED=1
  # 1.79：发现 5353 被冻结（T/t）→ 在跑 VPN curl 之前就判失败并排重启，并把本轮 VPN 探针
  # 推迟 2s（PROBE_TS=now）。否则「freeze 恰好撞上 VPN 探针」时，curl 的 0.2~2s 会把
  # 「立即重启」拖成 4~6s（13:58 run2 实测 5.5s → 移到此处后 ≤~3s）。
  if [ "$DNS_ON" = 1 ] && [ "$DNS_PROC_STOPPED" = 1 ]; then
    case "$LAST_DNS_RESTART" in ''|*[!0-9]*) LAST_DNS_RESTART=0 ;; esac
    _wr=$(cat "$DNS_WATCH_RESTART" 2>/dev/null | tr -d ' \r\n')
    case "$_wr" in ''|*[!0-9]*) _wr=0 ;; esac
    if [ $((now - _wr)) -lt 4 ]; then
      # 独立冻结看门狗已接手（<4s 内写过标记）：不要重复排重启；跳过本轮 VPN、设 grace，
      # 等 netmon 换新 pid → wake → 复探。若看门狗失败，4s 后这里会走下面的正常重启。
      DNS_PROBE_TS=$now
      PROBE_TS=$now
      DNS_GRACE_UNTIL=$((now + DNS_RESTART_GRACE))
    elif [ "$DNS_PROBE_STATE" != "fail" ] || [ $((now - LAST_DNS_RESTART)) -ge 2 ]; then
      DNS_PROBE_TS=$now
      PROBE_TS=$now
      dns_probe_failed "$now"
    fi
  fi

  # ---- VPN 主动探测（健康 2s 一次；down/absent 降频 5s）----
  probe_iv=2; [ "${HEALTH_STATE:-}" = "up" ] || probe_iv=5
  if [ $((now - PROBE_TS)) -ge "$probe_iv" ]; then probe_vpn; fi
  if [ "$HEALTH_STATE" != "$LAST_HEALTH" ]; then
    event "vpn_$HEALTH_STATE"
    log "VPN health: ${LAST_HEALTH:-unknown} → $HEALTH_STATE (${HEALTH_WHY:-})"
    LAST_HEALTH=$HEALTH_STATE
    [ "$HEALTH_STATE" = "down" ] && maybe_restart_proxy
  fi
  if [ "$HEALTH_STATE" = "down" ]; then
    [ "$DOWN_SINCE" = 0 ] && DOWN_SINCE=$now
  else
    DOWN_SINCE=0
  fi
  down_for=0; [ "$DOWN_SINCE" -gt 0 ] && down_for=$((now - DOWN_SINCE))

  # ---- DNS 代理：挂了就请 netmon 拉起来（唯一 owner）----
  if [ "$DNS_ON" = 1 ] && [ "$ALIAS_UP" = 1 ] && [ "$d53" = 0 ]; then
    if [ $((now - LAST_DNS_ON)) -ge 3 ]; then
      LAST_DNS_ON=$now
      dns_ctl_async on
    fi
  fi
  # ---- DNS 主动探针：客户端实际用的 5353 能不能答对 ----
  if [ "$DNS_ON" != 1 ]; then
    DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
  elif [ "$ALIAS_UP" = 0 ]; then
    DNS_PROBE_STATE=unknown; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
  elif [ "$DNS_PROC_STOPPED" = 1 ]; then
    # 1.79：5353 被 SIGSTOP 冻结（/proc state T）——不等 dig +time=1 的 1s 超时，立即判失败；
    # dns_probe_failed 看到 T 会绕过 30s 冷却，下一拍主循环就异步重启。
    # 已处于 fail 状态时（重启正在进行/pid 还没换）不要重复计数，否则会误触发 force_fb。
    if [ "$DNS_PROBE_STATE" != "fail" ]; then
      DNS_PROBE_TS=$now
      dns_probe_failed "$now"
    fi
  elif [ -x "$DNS_DIG" ] && [ $((now - DNS_PROBE_TS)) -ge "$DNS_PROBE_EVERY" ]; then
    DNS_PROBE_TS=$now
    _probe_ok=0
    # 1.80：非 T 失败先 0.3s 复检一次（两次尝试都失败才算 1 次失败）。
    #  - 仅当 UDP 有响应但答错（投毒/截断/非期望 IP，rc=0）才试 +tcp；UDP 超时(rc!=0)直接进复检；
    #  - 单次上游慢/丢包不再立刻重启（连续 2 次失败才重启；T 冻结由看门狗/early-T 立即处理）。
    for _attempt in 1 2; do
      DNS_PROBE_RAW=""
      if dns_probe_once 5353; then
        _probe_ok=1
        break
      elif [ -n "$DNS_PROBE_RAW" ] && dns_probe_once 5353 "+tcp"; then
        _probe_ok=1
        break
      fi
      [ "$_attempt" = 1 ] && { sleep 0.3 2>/dev/null || sleep 1; }
    done
    if [ "$_probe_ok" = 1 ]; then
      dns_probe_succeeded "$now"
    else
      dns_probe_failed "$now"
    fi
  fi
  # dns_hint 也覆盖"5353 进程/端口不活"的情况（不用等 dig 失败）
  if [ "$DNS_ON" = 1 ] && [ "$ALIAS_UP" = 1 ] && [ "$d53" = 0 ]; then DNS_PROBE_HINT=1; fi
  if [ "$ALIAS_UP" = 1 ] && [ "$d53" = 1 ] && [ "$DNS_PROBE_STATE" = "ok" ]; then :; fi

  # ---- 客户端路径探针 ----
  if [ $((now - PATH_TS)) -ge "$PATH_PROBE_EVERY" ]; then probe_path; fi

  # ---- VIP 探针 ----
  # 2.00：无共享接口（热点/USB 都关）→ VIP 不适用：跳过探测，视为 N/A（安静置 VIP_OK=1）。
  # 旧版热点关闭时仍每 15s 探测并反复刷 "VIP DNAT rule missing"（237 次/2h，且拉起 ah-netd vipprobe）。
  if [ -z "$IFACES" ]; then
    VIP_OK=1; VIP_TARGET=""; VIP_LAST_OK=1
  elif [ $((now - VIP_TS)) -ge "$VIP_PROBE_EVERY" ]; then
    probe_vip
  fi

  # ---- 决策表（纯函数）：fail_open / dns_failover / latch ----
  dns_hint=$DNS_PROBE_HINT
  [ "$ALIAS_UP" = 1 ] || dns_hint=0
  out=$(decide_run vpn="$HEALTH_STATE" down_for="$down_for" delay="$SB_FAILOPEN_DELAY" \
        ts_ok="$ts_ok" sb_ok="$sb_ok" dns_up="$d53" dns_hint="$dns_hint" \
        path_fails="$PATH_FAILS" latch="$FAILOPEN_LATCH" 2>/dev/null)
  FO=0; DNSFO=0; LATCH_NEXT=$FAILOPEN_LATCH; DNOTE=""
  while IFS='=' read -r k v; do
    case "$k" in
      fail_open) FO=$v ;;
      dns_failover) DNSFO=$v ;;
      latch) LATCH_NEXT=$v ;;
      note) DNOTE=$v ;;
    esac
  done <<EOF
$out
EOF
  # fail-open 退出门：decide 允许从 latch=1 退出时先进入恢复确认阶段（见 failopen_recovery_gate）。
  failopen_recovery_gate "$now" "$FO" "$DNSFO" "$LATCH_NEXT" "$DNOTE" \
    "$HEALTH_STATE" "$ts_ok" "$sb_ok" "$PATH_OK" "$CLIENT_PATH" "$FAILOPEN_LATCH"
  FAILOPEN_LATCH=$LATCH_NEXT

  # ---- 写 net.json（唯一 writer；schema 见 conf/schema/net.schema）----
  state_write net \
    vpn="$HEALTH_STATE" vpn_code="$HEALTH_CODE" vpn_fails="$FAILS" vpn_why="$HEALTH_WHY" \
    health_ts="$HEALTH_TS" \
    dns_probe="$DNS_PROBE_STATE" dns_fails="$DNS_PROBE_FAILS" dns_hint="$dns_hint" dns_answer="$DNS_ANSWER" dns_up="$d53" \
    fail_open="$FO" dns_failover="$DNSFO" fallback_dns="$DNS_FALLBACK" fallback_alive="$fallback_alive" \
    path_ok="$PATH_OK" path_why="$PATH_WHY" client_path="$CLIENT_PATH" client_src="$CLIENT_SRC" path_fails="$PATH_FAILS" \
    vip_ok="$VIP_OK" vip_target="$VIP_TARGET" vip_checked="$VIP_TS" probe_ts="$PROBE_TS" 2>/dev/null \
    || log "! state_write net.json failed (schema?)"

  # ---- 状态变化：日志 + JSONL 事件 ----
  case "${FAILOPEN_RECOVER_EVENT:-}" in
    pending) log "fail-open recovery pending: waiting for tunnel route confirmation (fail_open=0 latch=1)" ;;
    aborted|timeout) log "⚠ fail-open recovery aborted: $DNOTE (vpn=$HEALTH_STATE path=$CLIENT_PATH path_fails=$PATH_FAILS)" ;;
  esac
  # 恢复确认中（FAILOPEN_RECOVERING=1）不宣告 recovered、也不切 DNS 上游；net.json 的 fail_open=0
  # 只是请求 netctl 把 20450/2001 装回；确认 tunnel route 后才走下面正常的 1→0 恢复分支。
  if [ "${FAILOPEN_RECOVERING:-0}" = 1 ]; then
    :
  elif [ "$FO" != "$LAST_FAILOPEN" ]; then
    if [ "$FO" = 1 ]; then
      log "⚠ fail-open ON ($DNOTE; vpn=$HEALTH_STATE ts_ok=$ts_ok sb_ok=$sb_ok path=$CLIENT_PATH)"
      event failopen_on "$DNOTE"
    else
      log "VPN/DNS recovered: fail-open off"
      event failopen_off ""
    fi
    LAST_FAILOPEN=$FO
    # 主上游随 fail_open 在隧道 DNS 与 223.5.5.5 间切换：尽快重启 5353（去抖 3s）。
    # 若本轮探针失败也已请求重启，合并成一次（在 net.json 写入之后执行，读到新上游）。
    dns_failopen_switch "$FO" "$now" || :
  fi
  if [ "$DNSFO" != "$LAST_DNSFO" ]; then
    if [ "$DNSFO" = 1 ]; then event dns_fb_on "hint=$dns_hint dns_up=$d53"; else event dns_fb_off ""; fi
    LAST_DNSFO=$DNSFO
  fi
  # 本轮所有"该重启 5353"的理由都已合并到 DNS_RESTART_PENDING；此时 net.json 已写入，
  # 异步重启读到的 fail_open/dns_up 是最新值（探针失败或 fail_open 切换都只重启一次）。
  if [ "$DNS_RESTART_PENDING" = 1 ]; then
    DNS_RESTART_PENDING=0
    DNS_GRACE_UNTIL=$((now + DNS_RESTART_GRACE))
    # 1.80：**不清零 DNS_PROBE_FAILS**——重启后宽限期(5s)内失败不计数；宽限期后首败即可触发
    # force_fb（fails 已 ≥2），上游真死时比「清零后还要再失败 2 次」快很多。
    dns_ctl_async restart
  fi

  # ---- 通知 netctl 对账（它才是规则的唯一 writer）----
  # 意图变化或每 NETCTL_EVERY 秒对一次账（防 tether 重建把链冲掉）。后台跑，不阻塞探针节拍。
  sig="$FO|$DNSFO|$HEALTH_STATE|$fallback_alive|$d53|$ts_ok|$sb_ok|$ALIAS_UP"
  if [ "$sig" != "$LAST_NC_SIG" ] || [ $((now - LAST_NC_TS)) -ge "$NETCTL_EVERY" ]; then
    LAST_NC_SIG=$sig
    LAST_NC_TS=$now
    [ -x "$NETCTL" ] && ( sh "$NETCTL" reconcile >/dev/null 2>&1 </dev/null & ) 2>/dev/null
  fi

  # 全健康时 2 秒一轮；异常/dns_failover 诊断态时 1 秒一轮，不牺牲恢复速度。
  # 1.79：DNS_PROBE_EVERY=1 时健康拍也按 1s 循环（否则 DNS 探针只能每 2s 跑一次，
  #       冻结检测会白等 2s，无法压到 ≤5s）。
  _loop_sleep=2
  case "${DNS_PROBE_EVERY:-2}" in ''|*[!0-9]*) : ;; *) [ "$DNS_PROBE_EVERY" -le 1 ] && _loop_sleep=1 ;; esac
  if [ "$HEALTH_STATE" = "up" ] && [ "$FO" = 0 ] && [ "$DNSFO" = 0 ]; then
    sleep_loop "$_loop_sleep"
  else
    sleep_loop 1
  fi
done
