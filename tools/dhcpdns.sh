#!/system/bin/sh
# tools/dhcpdns.sh —— 给热点/USB 客户端下发模块 DNS（DHCP option 6）+ 停掉系统 dns_tether
#
# Android 16 的 Java DhcpServer 使用 netd 的 tether DNS 作为 option 6。
# ndc tether dns set 是系统支持的入口；模块只改这一项，不接管 67 端口。
# 关闭时恢复下发前的 upstream DNS，系统 DHCP 立即回到原状态。
#
# 1.79（docs/32，docs/27 P1-8）：模块 5353 是唯一客户端解析器（netctl AHCTL_DNS 对客户端
# 所有 :53 做 DNAT；即使 DHCP 下发的是别的 DNS，查询仍被劫持到 5353）。系统 netd 的
# dns_tether（:53 上所有地址的 dnsmasq，--listen-mark/--user dns_tether）只会抢监听 +
# 有已知空转缺陷，必须停掉：
#   ensure: 若 dns_tether 还活着 → 先 ndc tether dns set 写入模块 DNS（netd 保留 forwarders，
#           DHCP 继续下发 192.168.1.1/223.5.5.5；实测 lease renew 仍生效）→ 立刻 TERM/KILL
#           dns_tether；之后它已停就不再调 ndc（否则返回 400）。
#   tether 若被系统重建，daemon/cpuwatch 的 ensure 会再执行同一流程（set → kill）。
#   NETMON_DNS!=1（模块 DNS 代理关闭）时不碰系统 dns_tether，保留原生解析路径；
#   1.83：若 tether 之前被模块停过 → ensure 会把它拉回（native_restore）并恢复 upstream；
#   `dhcpdns.sh native` 显式恢复原生 DNS（重启系统 dns_tether + 恢复 saved upstream），
#   并写 ah_dhcpdns.native 抑制文件，使 daemon/cpuwatch/看门狗 ensure 不再把它停掉，直到
#   `dhcpdns.sh start`（回到模块 DNS）或 `stop|off`（退出原生模式）。
#
# 用法：dhcpdns.sh ensure|start|stop|off|native|status
MODDIR=$(cd "${0%/*}/.." && pwd)
CONF="$MODDIR/config.conf"
LOG=${DHCPDNS_LOG:-/data/local/tmp/auto_hotspot.log}
MARK=${DHCPDNS_MARK:-/data/local/tmp/ah_dhcpdns.on}
NATIVE_MARK=${DHCPDNS_NATIVE_MARK:-/data/local/tmp/ah_dhcpdns.native}
NDC=${DHCPDNS_NDC:-/system/bin/ndc}
PROC=${DHCPDNS_PROC:-/proc}              # 测试可指向假 /proc
TETHER_KILL_WAIT=${DHCPDNS_KILL_WAIT:-20} # 0.1s 步数（默认最多 2s）
TETHER_SH=${DHCPDNS_TETHER_SH:-/data/local/tmp/tether.sh}
TETHER_START_WAIT=${DHCPDNS_TETHER_START_WAIT:-100} # 0.2s 步数（默认最多 20s）
REBUILD_MARK=${DHCPDNS_REBUILD_MARK:-/data/local/tmp/ah_dhcpdns.rebuild}
REBUILD_STALE=${DHCPDNS_REBUILD_STALE:-180}
DUMPSYS=${DHCPDNS_DUMPSYS:-dumpsys}

[ -f "$CONF" ] && . "$CONF" 2>/dev/null
: "${DHCP_DNS:=1}"
: "${DHCP_DNS_ADDR:=192.168.1.1}"
: "${DHCP_DNS_EXTRA:=223.5.5.5}"
: "${VPN_SHARE_USB:=1}"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [dhcpdns] $*" >> "$LOG"; }

# 只认系统 dns_tether：cmdline 是 dnsmasq 且带 --user dns_tether 或 --listen-mark。
# 绝不按名字杀：5353/5354 是 --user=root，不匹配。
# 1.81：设备 /proc 有 ~1000 进程，逐进程 fork cat 的全扫要数秒（load 高时更久，导致 ensure
# 卡住/看门狗迟滞）。有 pgrep 时先用 pgrep -f 缩小候选再复核 cmdline；只有没有 pgrep 的
# 环境（本机测试/极简 shell）才全扫。测试可用 DHCPDNS_SCAN=1 强制走假 /proc 扫描。
tether_pids() {
  local d p c
  if command -v pgrep >/dev/null 2>&1 && [ "${DHCPDNS_SCAN:-0}" != 1 ]; then
    for p in $(pgrep -f -- '--user dns_tether' 2>/dev/null) $(pgrep -f -- '--listen-mark ' 2>/dev/null); do
      c=$(cat "$PROC/$p/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$c" in
        */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) echo "$p" ;;
      esac
    done
    return 0
  fi
  for d in "$PROC"/[0-9]*; do
    p=${d##*/}
    case "$p" in ''|*[!0-9]*) continue ;; esac
    [ "$p" = "$$" ] && continue
    # 用 cat|tr 而不是 `< file`：/proc 里进程可能瞬间消失，`< file` 的失败发生在
    # 2>/dev/null 生效之前，会在 mksh 里刷 "can't open /proc/N/cmdline" 噪音。
    c=$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$c" in
      */dnsmasq*"--user dns_tether"*|*/dnsmasq*"--listen-mark "*) echo "$p" ;;
    esac
  done
}

# 停掉系统 dns_tether（先 CONT 再 TERM，最多 ~2s，再 KILL）。幂等：不在时静默。
# 停掉后客户端 DNS 全部由 AHCTL_DNS→5353 应答（DHCP option6 仍按 netd 保留的 forwarders）。
tether_stop() {
  local pids p i=0
  pids=$(tether_pids)
  [ -n "$pids" ] || return 0
  for p in $pids; do kill -CONT "$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; done
  while [ "$i" -lt "$TETHER_KILL_WAIT" ]; do
    [ -z "$(tether_pids)" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  for p in $(tether_pids); do kill -KILL "$p" 2>/dev/null; done
  log "system dns_tether stopped (pid $(printf '%s' "$pids" | tr '\n' ' ' | sed 's/ *$//')); clients DNS -> module 5353 (AHCTL_DNS DNAT)"
  return 0
}

dns_hijack_active() {
  [ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ]
}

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
share_iface() {
  local i
  i=$(ap_iface); [ -n "$i" ] && { echo "$i"; return 0; }
  for i in $(usb_ifaces); do echo "$i"; return 0; done
  return 1
}

# 取当前系统 tether DNS（IPv4，最多两个），只在下发前记录一次。
upstream_dns() {
  local list
  list=$($NDC tether dns list 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -2)
  if [ -z "$list" ]; then
    list=$(dumpsys tethering 2>/dev/null | grep 'SET DNS forwarders' | tail -1 \
      | sed 's/.*dnsServers=\[//; s/\].*//' | tr ',' ' ' \
      | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -2)
  fi
  printf '%s ' $list
}

dns_set() {
  local addrs="$*"
  [ -x "$NDC" ] || { log "! ndc not found; cannot advertise DHCP DNS"; return 1; }
  out=$($NDC tether dns set 0 $addrs 2>&1)
  case "$out" in
    200*) return 0 ;;
    *) log "! ndc tether dns set failed: ${out:-no output}"; return 1 ;;
  esac
}

# 拉起系统 dns_tether（优先用 /data/local/tmp/tether.sh start，uid 1000；旧 cpuwatch 同路径）。
# 1.92（docs/49）：tethering 已是 TetheredState 但 dns_tether 不在时，单发 tether.sh start 只会
# ERR:onTetheringFailed(18)（2026-12-19 复发）；必须 detached worker：tether stop → start。
# 这些 helper 让 ensure 只“调度一次 + 短退避”，不再每轮阻塞 daemon 20s。
tethering_on() {
  "$DUMPSYS" tethering 2>/dev/null | grep -c 'TetheredState' >/dev/null 2>&1
}

native_rebuild_pending() {
  local ts now age
  [ -f "$REBUILD_MARK" ] || return 1
  ts=$(cat "$REBUILD_MARK" 2>/dev/null | tr -d ' \r\n')
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  age=$((now - ts))
  [ "$age" -ge 0 ] && [ "$age" -lt "$REBUILD_STALE" ]
}

schedule_native_rebuild() {
  if native_rebuild_pending; then
    log "native: rebuild already pending (since $(cat "$REBUILD_MARK" 2>/dev/null)); skip duplicate"
    return 0
  fi
  printf '%s\n' "$(date +%s)" > "$REBUILD_MARK.$$" 2>/dev/null && mv -f "$REBUILD_MARK.$$" "$REBUILD_MARK" 2>/dev/null
  log "native: tethering already on but dns_tether absent → scheduling detached rebuild (stop→start; AP blip ~5-15s)"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$0" _native-worker >/dev/null 2>&1 </dev/null &
  else
    sh "$0" _native-worker >/dev/null 2>&1 </dev/null &
  fi
  return 0
}

# 只拉起；不写 NATIVE_MARK（自动 native 恢复不抑制之后的 ensure）。测试可用
# DHCPDNS_TETHER_RUNNER="sh -c" + DHCPDNS_TETHER_SH=<fake>。
tether_start() {
  local _i=0
  [ -n "$(tether_pids)" ] && return 0
  [ -x "$TETHER_SH" ] || { log "! native: tether helper missing: $TETHER_SH"; return 1; }
  log "native: starting system dns_tether ($TETHER_SH start)"
  if [ -n "${DHCPDNS_TETHER_RUNNER:-}" ]; then
    # shellcheck disable=SC2086
    timeout 30 $DHCPDNS_TETHER_RUNNER "$TETHER_SH start" >/dev/null 2>&1
    while [ "$_i" -lt "$TETHER_START_WAIT" ]; do
      [ -n "$(tether_pids)" ] && return 0
      sleep 0.2 2>/dev/null || sleep 1
      _i=$((_i + 1))
    done
    log "! native: system dns_tether did not start within $((TETHER_START_WAIT * 2 / 10))s (helper=$TETHER_SH)"
    return 1
  fi
  # 1) 旧路径 uid 1000（部分 ROM 的 StartTether 只有 system uid 能改 tethering）。可能返回
  #    ERR:onTetheringFailed(18) 但 tether 已在起来；只以是否出现 dns_tether 进程为准，最多等 3s。
  timeout 8 su 1000 -c "$TETHER_SH start" >/dev/null 2>&1
  while [ "$_i" -lt 15 ]; do
    [ -n "$(tether_pids)" ] && return 0
    sleep 0.2 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done
  # 2) 2026-12-17 设备实测：uid 1000 只回 ERR:onTetheringFailed(18) 且无 dnsmasq；改以 root 调
  #    tether.sh start 后 dns_tether 出现（同样回 ERR 18，但 tether 实际已起）。所以 fallback 到 root。
  log "native: uid 1000 start gave no tether; retrying as root"
  timeout 20 sh "$TETHER_SH start" >/dev/null 2>&1
  _i=0
  while [ "$_i" -lt "$TETHER_START_WAIT" ]; do
    [ -n "$(tether_pids)" ] && return 0
    sleep 0.2 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done
  log "! native: system dns_tether did not start within $((TETHER_START_WAIT * 2 / 10))s (helper=$TETHER_SH)"
  return 1
}

# 恢复原生 DNS 路径：确保系统 dns_tether 在跑；若 MARK 有保存的 upstream，用 ndc set 恢复
# （tether 活着时才成功），否则 clear；移除 MARK。不写 NATIVE_MARK、不碰模块 5353/5354。
native_restore() {
  local saved
  if [ -z "$(tether_pids)" ]; then
    tether_start || return 1
  fi
  saved=$(sed -n 's/^dns=//p' "$MARK" 2>/dev/null)
  if [ -f "$MARK" ]; then
    if [ -n "$saved" ]; then
      if dns_set $saved; then
        log "native: upstream DNS restored: $saved"
      else
        $NDC tether dns clear >/dev/null 2>&1
        log "! native: restore upstream failed; tether DNS cleared"
      fi
    else
      $NDC tether dns clear >/dev/null 2>&1
      log "native: tether DNS cleared"
    fi
    rm -f "$MARK"
  else
    log "native: no saved MARK; tether DNS left as-is"
  fi
  log "native: system dns_tether running (pid $(tether_pids | tr '\n' ' ')); native DNS path restored"
  return 0
}

# 停掉 tethering（重建 dns_tether 用；会短暂断 AP/客户端）。uid 1000 优先，失败再 root。
tether_off() {
  if [ -n "${DHCPDNS_TETHER_RUNNER:-}" ]; then
    # shellcheck disable=SC2086
    timeout 20 $DHCPDNS_TETHER_RUNNER "$TETHER_SH stop" >/dev/null 2>&1
    return 0
  fi
  timeout 15 su 1000 -c "$TETHER_SH stop" >/dev/null 2>&1 || :
  sleep 1
  if [ -n "$(tether_pids)" ]; then
    timeout 15 sh "$TETHER_SH stop" >/dev/null 2>&1 || :
  fi
  return 0
}

# 内部模式（detached）：tether stop → 等 AP 停 → tether start → 确认 dns_tether 起来 →
# 恢复 saved upstream → 写抑制文件。仅当 tethering 已 on 但 dns_tether 被模块停掉时用
# （StartTether start 在已 tethering 状态下只回 ERR:onTetheringFailed(18)，不会重造 dnsmasq）。
native_worker() {
  printf '%s\n' "$(date +%s)" > "$REBUILD_MARK.$$" 2>/dev/null && mv -f "$REBUILD_MARK.$$" "$REBUILD_MARK" 2>/dev/null
  log "native worker: rebuilding system dns_tether (tether stop → start; AP will blip)"
  tether_off
  sleep 3
  if tether_start && native_restore; then
    printf '%s\n' "$(date +%s)" > "$NATIVE_MARK" 2>/dev/null
    rm -f "$REBUILD_MARK" 2>/dev/null
    log "native worker: system dns_tether rebuilt and upstream restored (inhibit=$NATIVE_MARK)"
    return 0
  fi
  rm -f "$NATIVE_MARK" "$REBUILD_MARK" 2>/dev/null
  log "! native worker: failed to rebuild system dns_tether (manual hotspot toggle may be needed)"
  return 1
}

restore() {
  local saved
  [ -f "$MARK" ] || return 0
  saved=$(sed -n 's/^dns=//p' "$MARK" 2>/dev/null)
  if [ -n "$saved" ]; then
    if dns_set $saved; then
      log "tether DNS restored: $saved"
    else
      $NDC tether dns clear >/dev/null 2>&1
      log "failed to restore upstream; tether DNS cleared"
    fi
  else
    $NDC tether dns clear >/dev/null 2>&1
    log "tether DNS cleared"
  fi
  rm -f "$MARK"
}

status() {
  local st=off
  [ -f "$MARK" ] && st=on
  echo "state=$st"
  echo "addr=$DHCP_DNS_ADDR"
  echo "extra=$DHCP_DNS_EXTRA"
  echo "iface=$(share_iface)"
  echo "saved=$(sed -n 's/^dns=//p' "$MARK" 2>/dev/null)"
  echo "tether=$( [ -n "$(tether_pids)" ] && echo "running:$(printf '%s' "$(tether_pids)" | tr '\n' ',')" || echo stopped )"
  echo "hijack=$(dns_hijack_active && echo on || echo off)"
  echo "native=$( [ -f "$NATIVE_MARK" ] && echo on || echo off )"
}

ensure() {
  local saved
  if [ -f "$NATIVE_MARK" ] && [ "${DHCPDNS_FORCE_ENSURE:-0}" != 1 ]; then
    return 0
  fi
  [ "${DHCPDNS_FORCE_ENSURE:-0}" = 1 ] && rm -f "$NATIVE_MARK"
  if [ "$DHCP_DNS" != "1" ]; then
    if dns_hijack_active; then
      # 单解析器仍要停 tether；tether 停着时 ndc set 会 400 → upstream 无法恢复（只提示显式 native）。
      [ -f "$MARK" ] && log "DHCP_DNS=0 with hijack active: upstream restore needs tether running; run 'dhcpdns.sh native' to restart dns_tether"
      restore
      tether_stop
    else
      # NETMON_DNS=0：保留/拉回系统 dns_tether 作原生解析器，并恢复 saved upstream。
      if [ -z "$(tether_pids)" ]; then
        if native_rebuild_pending; then
          return 1
        fi
        if tethering_on; then
          schedule_native_rebuild
          return 1
        fi
        native_restore || { log "! DHCP_DNS=0 & NETMON_DNS=0: could not start native dns_tether; DNS clients may fail until tether returns"; return 1; }
      else
        restore
      fi
    fi
    return 0
  fi
  echo "$DHCP_DNS_ADDR" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || {
    log "! invalid DHCP DNS address: $DHCP_DNS_ADDR"; return 1; }
  if dns_hijack_active; then
    # 系统 dns_tether 还活着时：先写 netd forwarders（=DHCP option6 的模块 DNS，netd 会保留），
    # 再把它停掉。已停则不再调 ndc（dns_tether 不在时 ndc tether dns set 返回 400）。
    if [ -n "$(tether_pids)" ]; then
      if [ -f "$MARK" ] && [ "$(sed -n 's/^addr=//p' "$MARK")" = "$DHCP_DNS_ADDR" ]; then
        # 已下发且地址没变：Tethering 重建后重放一次，防止 forwarder 被覆盖回 upstream。
        dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA || log "! ndc tether dns set failed (will still stop system dns_tether)"
      else
        saved=$(upstream_dns)
        if dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA; then
          printf 'addr=%s\ndns=%s\n' "$DHCP_DNS_ADDR" "$saved" > "$MARK.$$" && mv -f "$MARK.$$" "$MARK"
          log "DHCP DNS advertised: option6=$DHCP_DNS_ADDR${DHCP_DNS_EXTRA:+ + $DHCP_DNS_EXTRA} (iface $(share_iface), upstream=$saved)"
        else
          log "! ndc tether dns set failed (will still stop system dns_tether; DNAT 5353 still serves clients)"
        fi
      fi
    fi
    tether_stop
    return 0
  fi
  # NETMON_DNS 关闭：保留系统 dns_tether 作原生解析器，只做原来的 DHCP DNS 下发。
  # 1.83：若 tether 之前被停过（旧 NETMON_DNS=1 状态遗留）→ 拉回，否则没有解析器可用。
  if [ -z "$(tether_pids)" ]; then
    if native_rebuild_pending; then
      return 1
    fi
    if tethering_on; then
      schedule_native_rebuild
      return 1
    fi
    native_restore || log "! NETMON_DNS=0: system dns_tether not running; cannot advertise native DHCP DNS"
  fi
  if [ -f "$MARK" ] && [ "$(sed -n 's/^addr=//p' "$MARK")" = "$DHCP_DNS_ADDR" ]; then
    dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA && return 0
  fi
  saved=$(upstream_dns)
  if dns_set "$DHCP_DNS_ADDR" $DHCP_DNS_EXTRA; then
    printf 'addr=%s\ndns=%s\n' "$DHCP_DNS_ADDR" "$saved" > "$MARK.$$" && mv -f "$MARK.$$" "$MARK"
    log "DHCP DNS advertised: option6=$DHCP_DNS_ADDR${DHCP_DNS_EXTRA:+ + $DHCP_DNS_EXTRA} (iface $(share_iface), upstream=$saved)"
    return 0
  fi
  return 1
}

case "${1:-ensure}" in
  ensure) ensure ;;
  start) rm -f "$NATIVE_MARK"; DHCP_DNS=1; DHCPDNS_FORCE_ENSURE=1; ensure ;;
  stop|off) rm -f "$NATIVE_MARK"; DHCP_DNS=0; DHCPDNS_FORCE_ENSURE=1; ensure ;;
  native|restore-native|native-dns)
    # 先写抑制文件：daemon/cpuwatch/看门狗 ensure 不再把 tether 停掉（即使 rebuild 期间短暂掉线）
    printf '%s\n' "$(date +%s)" > "$NATIVE_MARK" 2>/dev/null
    if [ -n "$(tether_pids)" ]; then
      if native_restore; then
        log "native mode enabled: system dns_tether kept running; ensure will NOT stop it until 'dhcpdns.sh start' or 'stop'. NETMON_DNS=1 时模块 5353/DNAT 仍会接管客户端 DNS；要完全走原生请同时把 NETMON_DNS=0；DHCP option6 由系统 DHCP 服务缓存（1.85 实测重建 tether 两次仍是模块 DNS，彻底切需关开热点）。"
        echo "native=on tether=running"
        exit 0
      fi
      rm -f "$NATIVE_MARK" 2>/dev/null
      echo "native restore failed (see log)" >&2
      exit 1
    fi
    # tether 不在：若 tethering 已经是 on，单靠 tether.sh start 不会重造 dns_tether（设备实测 ERR 18）→
    # 只能 stop→start 重建（AP 会短暂消失/重连）；用 detached worker，避免 SSH/WebUI 调用随断线被杀。
    # 不用 grep -q：dumpsys 输出很大，早退的读端会卡住写端（smoke 管道卫生会报）；-c 读完整流。
    if tethering_on; then
      schedule_native_rebuild
      echo "native=rebuilding (tether stop→start; AP blip ~5-15s; see log; poll: dhcpdns.sh status)"
      exit 0
    fi
    if tether_start && native_restore; then
      log "native mode enabled: system dns_tether started; ensure will NOT stop it until 'dhcpdns.sh start' or 'stop'."
      echo "native=on tether=running"
    else
      rm -f "$NATIVE_MARK" 2>/dev/null
      echo "native restore failed (see log)" >&2
      exit 1
    fi ;;
  _native-worker) native_worker ;;
  status) status ;;
  *) echo "用法: dhcpdns.sh ensure|start|stop|off|native|status" >&2; exit 2 ;;
esac
