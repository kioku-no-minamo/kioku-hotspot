#!/system/bin/sh
# tools/netctl.sh —— 客户端网络策略的唯一写入者（docs/27 §P0-1）
#
# 它持有一张「期望状态」表，并把期望翻译成内核里的三条东西：
#   1. 我们自己的 iptables / ip6tables 链 + 固定跳转（只写这些链，不再直接往系统链里塞规则）
#        filter FORWARD              → AHCTL_FWD（端口转发 ACCEPT 在最前，随后 sb0 放行 / DoH）
#        filter FORWARD (IPv6)       → AHCTL_FWD6
#        nat PREROUTING              → AHCTL_VIP_PRE（VIP DNAT，最优先）、AHCTL_DNS（53 劫持，
#                                      单一客户端 DNS 目标）、AHCTL_PFWD（端口转发）
#        nat OUTPUT                  → AHCTL_VIP_OUT（本机发往 VIP 的 DNAT）
#        nat POSTROUTING             → AHCTL_VIP_POST（VIP 反向 SNAT）
#        mangle FORWARD              → AHCTL_MANGLE（MSS clamp）
#   2. 我们自己拥有的 ip rule 优先级：12500（LAN self）、12550（蜂窝上游 223.5.5.5 走蜂窝）、
#      20400（LAN 例外）、20450（进 sb0 / table 2001）、20500（直连兜底 / VPN 表）
#   3. 路由表 2001（0.0.0.0/1 + 128.0.0.0/1 → sb0）
#
# 其他脚本（vpnshare / tunshare / stabilityd / netmon / netwatch / portfwd / vipmap）
# 只写「意图」到 /data/local/tmp/ah_state/{vpn,tun,net,dns,portfwd,vip}.json，然后调用
# `netctl.sh reconcile`；它们不再直接写 iptables / ip rule。这样：
#   - 期望规则只有这一处生成（原 vs_apply / vs_apply_inc 两套代码消失）；
#   - 变更用 `iptables-restore --noflush` 整链原子替换（不再逐条 -I/-D 抢顺序）；
#   - ip rule 按 pref 集合 diff（先删该 pref 的旧条目，再按期望重建）；
#   - 同一时刻只有一个 reconcile 在跑（flock；无 flock 时 mkdir 锁兜底）。
#
# 功能模块里 portfwd.sh / vipmap.sh 的规则已收进 netctl（portfwd.json / vip.json 意图；
# 规则注释 ahctl-pfwd / ahctl-vip）。客户端访问控制也协议化：clients.sh 写
# clients.json（白名单/暂停/门户意图），netctl 据此生成 AH_CLIENTS（v4+v6）/
# AH_PAUSE / AH_PORTAL，并保证 FORWARD 头部顺序 AH_PAUSE → AH_CLIENTS → AHCTL_FWD、
# PREROUTING 头部 AH_PORTAL → AHCTL_VIP_PRE → AHCTL_DNS → AHCTL_PFWD。
# 注意：**clients.json 不存在时** netctl 完全沿用旧行为（不碰 AH_PAUSE/AH_CLIENTS/
# AH_PORTAL，只把它们当锚点），以便兼容旧版 clients.sh / 滚动升级。
# 1.93 起 diy.sh 的防火墙也协议化：diy.sh 写 diy.json（want/iface/ip/prefix/subnet/
# upstream），netctl 据此生成 AH_DIY_FWD（filter，AH_DIY_FWD 挂在 AH_PAUSE/AH_CLIENTS
# 之后、AHCTL_FWD 之前）与 AH_DIY_NAT（nat POSTROUTING，排在 AHCTL_VIP_POST 之前）。
# **diy.json 不存在时** netctl 仍把 AH_DIY_* 当外部 owner，不生成/不删除/不审计，
# 兼容旧版 diy.sh。local_network 路由、TERMUX_SSHD 白名单、hostapd/dnsmasq/网卡地址
# 仍留在 diy.sh，不进 netctl；详见 docs/28-net-policy-ownership.md、docs/48、docs/51。
#
# 用法：
#   netctl.sh reconcile [--force]   # 让内核等于期望状态（幂等；默认 digest 未变且 5s 内验过就跳过）
#   netctl.sh plan                  # 只打印期望规则（不碰内核；测试/排障用）
#   netctl.sh audit                 # 对比期望与现状；有漂移则 exit 1
#   netctl.sh status                # 人读摘要
#   netctl.sh cleanup-legacy        # 清掉旧版本（autohs-vpn/tunshare/ahs-dns-fb/无注释 53/
#                                    #   ah-vip/旧 portfwd + ah_portfwd.applied）写入的规则；
#                                    #   1.77→1.78 还会删旧的 AHCTL_DNS_TOP 顶层 DNS 链/钩子
#   netctl.sh flush                 # 撤掉 netctl 自己的全部链/钩子/ip rule/路由（卸载用）
#
# 环境变量（离线测试用）：AH_STATE_DIR、STATE_SCHEMA_DIR、AH_LOG、NETCTL_VERIFY_EVERY、
#   AH_LEGACY_PORTFWD_STATE（旧 portfwd 状态文件，默认 /data/local/tmp/ah_portfwd.applied）。

PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH

case "$0" in */*) MODDIR=$(cd "${0%/*}/.." && pwd) ;; *) MODDIR=$(pwd) ;; esac
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
[ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
[ -n "${AH_LOG:-}" ] || AH_LOG=/data/local/tmp/auto_hotspot.log
[ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR="$MODDIR/conf/schema"
. "$MODDIR/tools/state.sh"
. "$MODDIR/tools/netlib.sh"
nl_defaults

NETCTL_VERIFY_EVERY=${NETCTL_VERIFY_EVERY:-5}
NC_STATE_TTL=${NETCTL_STATE_TTL:-15}   # net.json / tun.json 心跳多旧就不可信（秒；与 tunshare gate 一致）
NC_DNS_TTL=${NETCTL_DNS_TTL:-120}      # dns.json 多旧就不再用它的 proxy 目标（秒）
IPT="iptables -w 5"
IPT6="ip6tables -w 5"
IPT_RESTORE="iptables-restore --noflush -w 5"
IPT6_RESTORE="ip6tables-restore --noflush -w 5"

# netctl 自己的链（顺序即 restore 时的重建顺序）
NC_CHAINS_4_FILTER="AHCTL_FWD"
NC_CHAINS_4_NAT="AHCTL_VIP_PRE AHCTL_DNS AHCTL_PFWD AHCTL_VIP_OUT AHCTL_VIP_POST"
NC_CHAINS_4_MANGLE="AHCTL_MANGLE"
NC_CHAINS_6_FILTER="AHCTL_FWD6"

nc_log() { echo "[$(date '+%m-%d %H:%M:%S')] [netctl] $*" >> "$AH_LOG" 2>/dev/null; }

# ---------------- 期望状态 ----------------
# 输出行（字段用 | 分隔，稳定排序；测试直接对这份 plan 做断言）：
#   RULE4|<pref>|<spec...>
#   ROUTE4|<table>|<dest>|<dev>
#   CHAIN|<4|6>|<table>|<chain>|<iptables 规则参数...>
# 固定钩子不在这里（见 nc_hook_defs / nc_ensure_hooks）。

# 功能组意图（portfwd / vip）：缺文件 = 无规则；字段由 state_write 按 schema 校验。
# 这里再按各字段类型/格式做一层防御（state 文件可能被手工/旧版本写坏）。
nc_load_features() {
  NC_PFWD_WANT=0; NC_PFWD_IFACE=""; NC_PFWD_RULES=""
  NC_VIP_WANT=0; NC_VIP_MAP=""
  if [ -f "$AH_STATE_DIR/portfwd.json" ]; then
    NC_PFWD_WANT=$(state_get "$AH_STATE_DIR/portfwd.json" want 2>/dev/null)
    NC_PFWD_IFACE=$(state_get "$AH_STATE_DIR/portfwd.json" iface 2>/dev/null)
    NC_PFWD_RULES=$(state_get "$AH_STATE_DIR/portfwd.json" rules 2>/dev/null)
  fi
  [ "$NC_PFWD_WANT" = "1" ] || NC_PFWD_WANT=0
  if [ -f "$AH_STATE_DIR/vip.json" ]; then
    NC_VIP_WANT=$(state_get "$AH_STATE_DIR/vip.json" want 2>/dev/null)
    NC_VIP_MAP=$(state_get "$AH_STATE_DIR/vip.json" mappings 2>/dev/null)
  fi
  [ "$NC_VIP_WANT" = "1" ] || NC_VIP_WANT=0
}

# 客户端管控意图（clients.json）：协议标记，clients.sh 用它判断 netctl 是否支持意图路径。
# 缺文件 = 不接管 AH_CLIENTS/AH_PAUSE/AH_PORTAL（旧版直写/外部 owner，行为与 1.91 完全一致）。
nc_clients_protocol=1

nc_mac_list() { # 输入任意空白分隔 MAC → 小写、去重、保序的合法 MAC 列表
  printf '%s\n' $1 | tr 'A-Z' 'a-z' | awk '
    function okmac(s) { return s ~ /^([0-9a-f][0-9a-f]:){5}[0-9a-f][0-9a-f]$/ }
    okmac($0) && !seen[$0]++ { printf "%s%s", (n++ ? " " : ""), $0 }'
}

nc_is_ipv4() {
  case "$1" in ''|*[!0-9.]*) return 1 ;; esac
  printf '%s\n' "$1" | awk -F. '
    NF == 4 { ok = 1; for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i + 0 > 255) ok = 0 }
    END { exit (NF == 4 && ok) ? 0 : 1 }'
}

nc_is_cidr() {
  local ip pfx
  case "$1" in */*) ;; *) return 1 ;; esac
  ip=${1%/*}; pfx=${1#*/}
  nc_is_ipv4 "$ip" || return 1
  case "$pfx" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pfx" -ge 0 ] 2>/dev/null && [ "$pfx" -le 32 ] 2>/dev/null || return 1
  return 0
}

nc_load_clients() {
  NC_CL_FILE=0; NC_CL_WANT=0; NC_CL_IFACE=""
  NC_CL_ALLOWED=""; NC_CL_BLOCKED=""; NC_CL_PAUSED=""
  NC_CL_PORTAL=0; NC_CL_PORTAL_IP=""; NC_CL_PORTAL_PORT=8088; NC_CL_SUBNET=""
  NC_CL_ACL=0; NC_CL_PAUSE=0
  [ -f "$AH_STATE_DIR/clients.json" ] || return 0
  NC_CL_FILE=1
  NC_CL_WANT=$(state_get "$AH_STATE_DIR/clients.json" want 2>/dev/null)
  NC_CL_IFACE=$(state_get "$AH_STATE_DIR/clients.json" iface 2>/dev/null)
  NC_CL_ALLOWED=$(nc_mac_list "$(state_get "$AH_STATE_DIR/clients.json" allowed 2>/dev/null)")
  NC_CL_BLOCKED=$(nc_mac_list "$(state_get "$AH_STATE_DIR/clients.json" blocked 2>/dev/null)")
  NC_CL_PAUSED=$(nc_mac_list "$(state_get "$AH_STATE_DIR/clients.json" paused 2>/dev/null)")
  NC_CL_PORTAL_IP=$(state_get "$AH_STATE_DIR/clients.json" portal_ip 2>/dev/null)
  NC_CL_PORTAL_PORT=$(state_get "$AH_STATE_DIR/clients.json" portal_port 2>/dev/null)
  NC_CL_SUBNET=$(state_get "$AH_STATE_DIR/clients.json" subnet 2>/dev/null)
  [ "$NC_CL_WANT" = "1" ] || NC_CL_WANT=0
  case "$NC_CL_IFACE" in ''|*[!A-Za-z0-9_.-]*) NC_CL_IFACE="" ;; esac
  case "$NC_CL_PORTAL_PORT" in ''|*[!0-9]*) NC_CL_PORTAL_PORT=8088 ;; esac
  if [ "$NC_CL_PORTAL_PORT" -lt 1 ] 2>/dev/null || [ "$NC_CL_PORTAL_PORT" -gt 65535 ] 2>/dev/null; then
    NC_CL_PORTAL_PORT=8088
  fi
  [ "$NC_CL_WANT" = "1" ] && [ -n "$NC_CL_IFACE" ] && NC_CL_ACL=1
  if [ -n "$NC_CL_PAUSED" ] && [ -n "$NC_CL_IFACE" ] && nc_is_cidr "$NC_CL_SUBNET"; then
    NC_CL_PAUSE=1
  fi
  # portal 只有在 ACL 生效、确有 blocked 设备、目标 IP 合法时才建（与旧 clients.sh 相同）
  if [ "$NC_CL_ACL" = "1" ] && [ "$(state_get "$AH_STATE_DIR/clients.json" portal 2>/dev/null)" = "1" ] \
     && [ -n "$NC_CL_BLOCKED" ] && nc_is_ipv4 "$NC_CL_PORTAL_IP"; then
    NC_CL_PORTAL=1
  fi
  return 0
}

# DIY 应急 AP 防火墙意图（diy.json）：协议标记，diy.sh 用它判断 netctl 是否支持意图路径。
# 缺文件 = 不接管 AH_DIY_FWD/AH_DIY_NAT（旧版 diy.sh 直写 / 外部 owner，行为不变）。
# 只生成两条链，不动 local_network 路由 / TERMUX_SSHD / 进程与网卡 plumbing（仍归 diy.sh）。
nc_diy_protocol=1

nc_load_diy() {
  NC_DIY_FILE=0; NC_DIY_WANT=0; NC_DIY_IFACE=""
  NC_DIY_IP=""; NC_DIY_PREFIX=""; NC_DIY_SUBNET=""; NC_DIY_UPSTREAM=""
  NC_DIY_ACTIVE=0
  [ -f "$AH_STATE_DIR/diy.json" ] || return 0
  NC_DIY_FILE=1
  NC_DIY_WANT=$(state_get "$AH_STATE_DIR/diy.json" want 2>/dev/null)
  NC_DIY_IFACE=$(state_get "$AH_STATE_DIR/diy.json" iface 2>/dev/null)
  NC_DIY_IP=$(state_get "$AH_STATE_DIR/diy.json" ip 2>/dev/null)
  NC_DIY_PREFIX=$(state_get "$AH_STATE_DIR/diy.json" prefix 2>/dev/null)
  NC_DIY_SUBNET=$(state_get "$AH_STATE_DIR/diy.json" subnet 2>/dev/null)
  NC_DIY_UPSTREAM=$(state_get "$AH_STATE_DIR/diy.json" upstream 2>/dev/null)
  [ "$NC_DIY_WANT" = "1" ] || NC_DIY_WANT=0
  case "$NC_DIY_IFACE" in ''|*[!A-Za-z0-9_.-]*) NC_DIY_IFACE="" ;; esac
  case "$NC_DIY_UPSTREAM" in ''|*[!A-Za-z0-9_.-]*) NC_DIY_UPSTREAM="" ;; esac
  [ "$NC_DIY_UPSTREAM" = "$NC_DIY_IFACE" ] && NC_DIY_UPSTREAM=""
  case "$NC_DIY_PREFIX" in ''|*[!0-9]*) NC_DIY_PREFIX="" ;; esac
  if [ -n "$NC_DIY_PREFIX" ] && { [ "$NC_DIY_PREFIX" -lt 1 ] 2>/dev/null || [ "$NC_DIY_PREFIX" -gt 32 ] 2>/dev/null; }; then
    NC_DIY_PREFIX=""
  fi
  # 只有四元组完整（want=1 + 合法 iface/ipv4/prefix/CIDR）才激活；upstream 可空（旧版空链语义）。
  if [ "$NC_DIY_WANT" = "1" ] && [ -n "$NC_DIY_IFACE" ] && nc_is_ipv4 "$NC_DIY_IP" \
     && [ -n "$NC_DIY_PREFIX" ] && nc_is_cidr "$NC_DIY_SUBNET"; then
    NC_DIY_ACTIVE=1
  fi
  return 0
}

nc_compute() {
  nl_refresh
  nl_load_state
  NC_NOW=$(date +%s)
  NC_IFACES=$(nl_share_ifaces | tr ' ' '\n' | grep -E '^[A-Za-z0-9_]+$' | sort -u | tr '\n' ' ' | sed 's/ *$//')
  NC_LANS=$(nl_all_lans)
  NC_ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
  NC_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
  NC_FBPORT=${DNS_FALLBACK_PORT:-5354}
  NC_MSS_TUN=${SB_MSS:-1300}

  # ---- VPN 共享意图 ----
  NC_WANT=0
  [ "$S_VPN_WANT" = "1" ] && NC_WANT=1
  NC_TUN=$S_VPN_TUN
  NC_TUN_LIVE=0
  if [ "$NC_WANT" = "1" ] && [ -n "$NC_TUN" ] && nl_iface_up "$NC_TUN"; then NC_TUN_LIVE=1; fi
  NC_TBLNAME=""; NC_TBLID=""
  if [ "$NC_TUN_LIVE" = "1" ]; then
    NC_TBLNAME=$(nl_tun_table "$NC_TUN")
    [ -n "$NC_TBLNAME" ] || NC_TBLNAME=$S_VPN_TABLE
    [ -n "$NC_TBLNAME" ] && NC_TBLID=$(nl_tblid "$NC_TBLNAME" 2>/dev/null)
    [ -n "$NC_TBLID" ] || NC_TBLID=$S_VPN_TBLID
  fi
  NC_DIRECT_TBL=$(nl_direct_tbl)
  NC_DIRECT_ID=""
  [ -n "$NC_DIRECT_TBL" ] && NC_DIRECT_ID=$(nl_tblid "$NC_DIRECT_TBL" 2>/dev/null)
  # 表名本身就是数字 / rt_tables 里没有映射时，直接用表名（ip rule 能接受数字表名）
  if [ -n "$NC_DIRECT_TBL" ] && [ -z "$NC_DIRECT_ID" ]; then
    case "$NC_DIRECT_TBL" in *[!0-9]*) NC_DIRECT_ID="" ;; *) NC_DIRECT_ID=$NC_DIRECT_TBL ;; esac
  fi
  NC_CELL_IFACE=$(nl_cell_iface)
  NC_CELL_ID=""
  [ -n "$NC_CELL_IFACE" ] && NC_CELL_ID=$(nl_tblid "$NC_CELL_IFACE" 2>/dev/null)
  [ -n "$NC_CELL_IFACE" ] && [ -z "$NC_CELL_ID" ] && NC_CELL_ID=$NC_CELL_IFACE

  # ---- stabilityd 的心跳/决策（缺失或过期 = 不信任：不装 20450）----
  NC_NET_FRESH=0
  case "$S_NET_TS" in ''|*[!0-9]*) S_NET_TS=0 ;; esac
  [ "$S_NET_TS" -gt 0 ] && [ $((NC_NOW - S_NET_TS)) -le "$NC_STATE_TTL" ] && NC_NET_FRESH=1
  NC_FAILOPEN=1
  if [ "$NC_NET_FRESH" = 1 ] && [ "$S_NET_FAILOPEN" = "0" ]; then NC_FAILOPEN=0; fi
  NC_FALLBACK_ALIVE=0
  if [ "$NC_NET_FRESH" = 1 ]; then
    [ "$S_NET_FALLBACK_ALIVE" = "1" ] && NC_FALLBACK_ALIVE=1
  else
    # 决策器失联（stabilityd 死/冻住）时 net.json 不可信：保守 fail-open（撤 20450）。
    # DNS 不额外切顶层（1.78 起没有 AHCTL_DNS_TOP）：目标仍按下面的 base 优先级——
    # 5353 代理活着就继续用 5353；代理不在时 5354 才作为应急 base。
    __cp=$(cat "${NETCTL_CELLPID:-/data/local/tmp/ah_net/dns-cell.pid}" 2>/dev/null)
    case "$__cp" in
      ''|*[!0-9]*) ;;
      *) [ -d "/proc/$__cp" ] && NC_FALLBACK_ALIVE=1 ;;
    esac
  fi
  # 注意：net.json 的 dns_failover 只作诊断/UI，**不再参与 DNAT**（不再生成顶层规则）。

  # ---- tunshare 是否真正 ready（tun.json 新鲜 + sb0 真的在）----
  NC_TUN_READY=0
  case "$S_TUN_TS" in ''|*[!0-9]*) S_TUN_TS=0 ;; esac
  if [ "$NC_TUN_LIVE" = 1 ] && [ "$S_TUN_READY" = "1" ] && [ "$S_TUN_SB_OK" = "1" ] \
     && [ "$S_TUN_TS" -gt 0 ] && [ $((NC_NOW - S_TUN_TS)) -le "$NC_STATE_TTL" ] \
     && nl_iface_up sb0; then
    NC_TUN_READY=1
  fi
  NC_TUN_ACTIVE=0
  if [ "$NC_TUN_READY" = 1 ] && [ "$NC_FAILOPEN" = "0" ]; then NC_TUN_ACTIVE=1; fi

  # ---- 模式：tun = 20450 生效；direct = 20500 直连兜底；none = 有 VPN 意图但隧道不在；off = 未启用 ----
  if [ "$NC_TUN_ACTIVE" = 1 ]; then NC_MODE=tun
  elif [ "$NC_WANT" = 1 ] && [ "$NC_TUN_LIVE" = 1 ]; then NC_MODE=direct
  elif [ "$NC_WANT" = 1 ]; then NC_MODE=none
  else NC_MODE=off; fi

  # ---- DNS 目标（单一客户端目标，1.78）----
  # 优先级不变：5353 代理活着 → 5353；否则 tunnel 模式用隧道 DNS；再否则 5354（应急 base）。
  # 5354 不再是"常规客户端目标"，也不再叠加在 5353 之上；DNS 故障由 5353 自身的上游
  # failover（5354/223.5.5.5）+ stabilityd watchdog 重启处理。
  NC_DNS_ADDR=$NC_ALIAS
  [ -n "$S_DNS_ADDR" ] && NC_DNS_ADDR=$S_DNS_ADDR
  NC_PROXY_OK=0
  case "$S_DNS_TS" in ''|*[!0-9]*) S_DNS_TS=0 ;; esac
  if [ "$S_DNS_ALIVE" = "1" ] && [ -n "$S_DNS_ADDR" ] && [ "$S_DNS_TS" -gt 0 ] \
     && [ $((NC_NOW - S_DNS_TS)) -le "$NC_DNS_TTL" ]; then
    NC_PROXY_OK=1
  fi
  NC_DNS_BASE=""
  if [ "$NC_PROXY_OK" = 1 ]; then
    NC_DNS_BASE="$S_DNS_ADDR:${S_DNS_PORT:-5353}"
  elif [ "$NC_MODE" = "tun" ] && [ -n "$S_VPN_DNS" ]; then
    NC_DNS_BASE="$S_VPN_DNS:53"
  elif [ "$NC_FALLBACK_ALIVE" = 1 ]; then
    NC_DNS_BASE="$NC_DNS_ADDR:$NC_FBPORT"
  fi
  [ -n "$NC_IFACES" ] || NC_DNS_BASE=""

  # ---- 功能组意图（端口转发 / VIP）----
  nc_load_features
  # ---- 客户端管控意图（clients.json；缺文件 = 旧版外部 owner，保持原行为）----
  nc_load_clients
  # ---- DIY 应急 AP 防火墙意图（diy.json；缺文件 = 旧版外部 owner，保持原行为）----
  nc_load_diy
}

# 功能组规则（portfwd + VIP）：只从意图 JSON 生成，注释 ahctl-pfwd / ahctl-vip。
# 输出与 nc_desired 相同的 CHAIN| 行。
#   - VIP：nat PREROUTING/OUTPUT/POSTROUTING 三处（AHCTL_VIP_PRE/OUT/POST）；PREROUTING
#     的 `! -s <target> -d <vip> -i <ifc>` 保持旧版形状（VIP:53 仍先于 DNS 劫持命中）。
#   - portfwd：nat PREROUTING（AHCTL_PFWD）+ filter FORWARD（AHCTL_FWD 最前）。调用方必须
#     在 tun 段之前调用本函数，保证 FORWARD ACCEPT 排在 sb0/DoH 之前；但 FORWARD 钩子仍在
#     AH_PAUSE/AH_CLIENTS 锚点之后（不像旧版插在 FORWARD 1，会绕过客户端管控）。
# 参数顺序按 iptables -S 规范输出：`[!] -s` → `-d` → `-i` → `-o` → `-p` → `-m` → comment → target。
nc_emit_feature_rules() {
  [ "$NC_VIP_WANT" = "1" ] && [ -n "$NC_VIP_MAP" ] && \
    printf '%s\n' "$NC_VIP_MAP" | tr ';' '\n' | awk -F'|' '
      function ipv4(s) { return s ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ }
      NF == 3 {
        gsub(/[ \t\r]/, "", $1); gsub(/[ \t\r]/, "", $2); gsub(/[ \t\r]/, "", $3)
        ifc = $1; vip = $2; tg = $3
        if (ifc !~ /^[A-Za-z0-9_.-]+$/) next
        if (!ipv4(vip) || !ipv4(tg)) next
        if (vip == tg || vip == "192.168.1.1") next
        if (seen[vip]++) next
        print "CHAIN|4|nat|AHCTL_VIP_PRE|! -s " tg "/32 -d " vip "/32 -i " ifc " -m comment --comment ahctl-vip -j DNAT --to-destination " tg
        print "CHAIN|4|nat|AHCTL_VIP_OUT|-d " vip "/32 -m comment --comment ahctl-vip -j DNAT --to-destination " tg
        print "CHAIN|4|nat|AHCTL_VIP_POST|-s " tg "/32 -o " ifc " -m conntrack --ctstate DNAT -m comment --comment ahctl-vip -j SNAT --to-source " vip
      }'
  [ "$NC_PFWD_WANT" = "1" ] && [ -n "$NC_PFWD_IFACE" ] && [ -n "$NC_PFWD_RULES" ] && \
    printf '%s\n' "$NC_PFWD_RULES" | tr ';' '\n' | awk -v ifc="$NC_PFWD_IFACE" -F'[:>]' '
      function ipv4(s) { return s ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ }
      function port(s) { return s ~ /^[0-9]+$/ && (s + 0) >= 1 && (s + 0) <= 65535 }
      BEGIN { gsub(/[ \t\r]/, "", ifc); if (ifc !~ /^[A-Za-z0-9_.-]+$/) exit }
      {
        for (i = 1; i <= NF; i++) gsub(/[ \t\r]/, "", $i)
        if (NF != 4) next
        proto = $1; lp = $2; dip = $3; dp = $4
        if (proto != "tcp" && proto != "udp") next
        if (!port(lp) || !port(dp) || !ipv4(dip)) next
        key = proto ":" lp ">" dip ":" dp
        if (seen[key]++) next
        print "CHAIN|4|nat|AHCTL_PFWD|-i " ifc " -p " proto " -m " proto " --dport " lp " -m comment --comment ahctl-pfwd -j DNAT --to-destination " dip ":" dp
        print "CHAIN|4|filter|AHCTL_FWD|-d " dip "/32 -i " ifc " -o " ifc " -p " proto " -m " proto " --dport " dp " -m comment --comment ahctl-pfwd -j ACCEPT"
      }'
  return 0
}

# 客户端管控规则（clients.json 存在时）：只从意图生成。
# 规则形状必须与真实 `iptables -S` / `ip6tables -S` 的规范输出逐字一致（audit 是精确比较）：
#   - MAC 为小写（xtables 1.8 的 xtables_print_mac 输出小写）；
#   - `-p ... -m mac ... -m <proto> --dport ...`：核心字段 `-p` 在 matches 之前，
#     matches 按添加顺序 mac → udp/tcp（与旧 clients.sh 的 `-m mac ... -p udp --dport` 存储顺序相同）；
#   - AH_PAUSE 的 `! -d` 属于核心字段，在 matches 之前；
#   - AH_PORTAL 用 `-p tcp -m mac ... -m tcp --dport 80 -j DNAT --to-destination IP:PORT`。
# 调用方：nc_desired（nc_compute 已加载 NC_CL_*）。
nc_emit_client_rules() {
  [ "${NC_CL_FILE:-0}" = "1" ] || return 0
  local m p
  p=$NC_CL_PORTAL_PORT
  if [ "$NC_CL_ACL" = "1" ]; then
    for m in $NC_CL_ALLOWED; do
      echo "CHAIN|4|filter|AH_CLIENTS|-m mac --mac-source $m -j RETURN"
    done
    if [ "$NC_CL_PORTAL" = "1" ]; then
      for m in $NC_CL_BLOCKED; do
        echo "CHAIN|4|filter|AH_CLIENTS|-p udp -m mac --mac-source $m -m udp --dport 67 -j RETURN"
        echo "CHAIN|4|filter|AH_CLIENTS|-p udp -m mac --mac-source $m -m udp --dport 53 -j RETURN"
        echo "CHAIN|4|filter|AH_CLIENTS|-p tcp -m mac --mac-source $m -m tcp --dport 53 -j RETURN"
        echo "CHAIN|4|filter|AH_CLIENTS|-p tcp -m mac --mac-source $m -m tcp --dport $p -j RETURN"
      done
    fi
    echo "CHAIN|4|filter|AH_CLIENTS|-j DROP"
    # IPv6 镜像：被拒设备在 v6 上直接 DROP（不能 DNAT 到 v4 提示页）
    for m in $NC_CL_ALLOWED; do
      echo "CHAIN|6|filter|AH_CLIENTS|-m mac --mac-source $m -j RETURN"
    done
    echo "CHAIN|6|filter|AH_CLIENTS|-j DROP"
  fi
  if [ "$NC_CL_PAUSE" = "1" ]; then
    for m in $NC_CL_PAUSED; do
      echo "CHAIN|4|filter|AH_PAUSE|! -d $NC_CL_SUBNET -m mac --mac-source $m -j DROP"
    done
  fi
  if [ "$NC_CL_PORTAL" = "1" ]; then
    for m in $NC_CL_BLOCKED; do
      echo "CHAIN|4|nat|AH_PORTAL|-p tcp -m mac --mac-source $m -m tcp --dport 80 -j DNAT --to-destination $NC_CL_PORTAL_IP:$p"
    done
  fi
  return 0
}

# DIY 应急 AP 防火墙规则（diy.json 存在且有效时）：只从意图生成，沿用 1.91 旧规则语义。
#   - AH_DIY_FWD：ap→up ACCEPT、up→ap 的 RELATED,ESTABLISHED ACCEPT、链尾 RETURN；
#     即使 upstream 为空也保留 RETURN（旧版 on 在无上游时同样建链/钩子）。
#   - AH_DIY_NAT：-s <subnet> -o <upstream> -j MASQUERADE；upstream 空则不建规则（空链）。
# 规范形状按真实 `iptables -S`：conntrack 的 state 位序打印为 RELATED 在 ESTABLISHED 之前
# （libxt_conntrack print_state；旧 diy.sh 写的 ESTABLISHED,RELATED 在 -S 里同样显示为
#  RELATED,ESTABLISHED），核心字段 -i/-o/-s 在 matches 之前。
nc_emit_diy_rules() {
  [ "${NC_DIY_ACTIVE:-0}" = "1" ] || return 0
  if [ -n "$NC_DIY_UPSTREAM" ]; then
    echo "CHAIN|4|filter|AH_DIY_FWD|-i $NC_DIY_IFACE -o $NC_DIY_UPSTREAM -j ACCEPT"
    echo "CHAIN|4|filter|AH_DIY_FWD|-i $NC_DIY_UPSTREAM -o $NC_DIY_IFACE -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  fi
  echo "CHAIN|4|filter|AH_DIY_FWD|-j RETURN"
  if [ -n "$NC_DIY_UPSTREAM" ]; then
    echo "CHAIN|4|nat|AH_DIY_NAT|-s $NC_DIY_SUBNET -o $NC_DIY_UPSTREAM -j MASQUERADE"
  fi
  return 0
}

nc_desired() {
  nc_compute
  local ifc net dohip
  local ipt_comment

  # ⓪ 客户端管控（AH_CLIENTS/AH_PAUSE/AH_PORTAL）：clients.json 存在时由 netctl 生成
  nc_emit_client_rules
  # ⓪b DIY 应急 AP 防火墙（AH_DIY_FWD/AH_DIY_NAT）：diy.json 存在且有效时由 netctl 生成
  nc_emit_diy_rules

  # ① 常驻：蜂窝 DNS 上游（5353 的 5354/223.5.5.5 fallback）走蜂窝表 12550 —— 只在这个表存在时
  if [ -n "$NC_CELL_ID" ]; then
    echo "RULE4|12550|from all to $NC_FALLBACK lookup $NC_CELL_ID"
  fi

  # ② LAN 例外 + 直连兜底 + 中转（仅当隧道接口真的存在且 VPN 共享启用）
  if [ "$NC_MODE" = "tun" ] || [ "$NC_MODE" = "direct" ]; then
    # LAN 例外：每个共享接口各一套（iif），手机自己方向一套（12500）
    for ifc in $NC_IFACES; do
      for net in $(nl_lans "$ifc"); do
        echo "RULE4|20400|from all to $net iif $ifc lookup local_network"
      done
    done
    if [ "${VPN_SHARE_LAN_SELF:-1}" = "1" ]; then
      for net in $NC_LANS; do
        echo "RULE4|12500|from all to $net lookup local_network"
      done
    fi
    # 20500：tunshare 接管时固定指向直连表做兜底；20450 撤掉时客户端直接回落蜂窝
    if [ -n "$NC_DIRECT_ID" ]; then
      for ifc in $NC_IFACES; do
        echo "RULE4|20500|from all iif $ifc lookup $NC_DIRECT_ID"
      done
    fi
  fi

  # ②b 功能组（portfwd + VIP）：portfwd 的 FORWARD ACCEPT 必须在 AHCTL_FWD 最前，
  #     所以要在下面的 tun 段（sb0 放行 / DoH）之前输出。
  nc_emit_feature_rules

  if [ "$NC_MODE" = "tun" ]; then
    # 20450 + table 2001 → sb0
    for ifc in $NC_IFACES; do
      echo "RULE4|20450|from all iif $ifc lookup 2001"
    done
    echo "ROUTE4|2001|0.0.0.0/1|sb0"
    echo "ROUTE4|2001|128.0.0.0/1|sb0"

    # filter：放行 iface↔sb0
    for ifc in $NC_IFACES; do
      echo "CHAIN|4|filter|AHCTL_FWD|-i $ifc -o sb0 -m comment --comment ahctl-fwd -j ACCEPT"
      echo "CHAIN|4|filter|AHCTL_FWD|-i sb0 -o $ifc -m comment --comment ahctl-fwd -j ACCEPT"
    done
    # mangle：客户端 → sb0 的 SYN 压 MSS（sb0 MTU 1340）
    for ifc in $NC_IFACES; do
      echo "CHAIN|4|mangle|AHCTL_MANGLE|-i $ifc -o sb0 -p tcp -m tcp --tcp-flags SYN,RST SYN -m comment --comment ahctl-mss -j TCPMSS --set-mss $NC_MSS_TUN"
    done
    # ip6：阻断客户端 IPv6 转发（否则 v6 绕开隧道直出）
    if [ "${VPN_SHARE_BLOCK_V6:-1}" = "1" ]; then
      for ifc in $NC_IFACES; do
        echo "CHAIN|6|filter|AHCTL_FWD6|-i $ifc -m comment --comment ahctl-v6 -j REJECT --reject-with icmp6-adm-prohibited"
      done
    fi
    # DoH：BLOCK=1 时 REJECT，=0 时只挂计数规则（不拦）
    for ifc in $NC_IFACES; do
      for dohip in $VPN_SHARE_DOH_IPS; do
        # 注意参数顺序：iptables -S 会把 -d 排在 -i 前面（-d x/32 -i ifc -p tcp …）；
        # 期望行必须与 -S 的规范输出完全一致，否则 audit 每轮都会误报漂移。
        if [ "${VPN_SHARE_BLOCK_DOH:-0}" = "1" ]; then
          echo "CHAIN|4|filter|AHCTL_FWD|-d $dohip/32 -i $ifc -p tcp -m tcp --dport 443 -m comment --comment ahctl-doh -j REJECT --reject-with tcp-reset"
        else
          echo "CHAIN|4|filter|AHCTL_FWD|-d $dohip/32 -i $ifc -p tcp -m tcp --dport 443 -m comment --comment ahctl-doh"
        fi
      done
    done
  fi

  # ③ DNS 劫持：单一客户端目标（5353 代理 / 隧道 DNS / 应急 5354）。
  #    1.78 起没有 AHCTL_DNS_TOP：不再把客户端切到 5354；DNS 故障由 5353 内上游 failover
  #    + stabilityd watchdog 重启处理。
  if [ -n "$NC_DNS_BASE" ]; then
    for ifc in $NC_IFACES; do
      echo "CHAIN|4|nat|AHCTL_DNS|-i $ifc -p udp -m udp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination $NC_DNS_BASE"
      echo "CHAIN|4|nat|AHCTL_DNS|-i $ifc -p tcp -m tcp --dport 53 -m comment --comment ahctl-dns -j DNAT --to-destination $NC_DNS_BASE"
    done
  fi
}

# ---------------- 工具 ----------------
nc_digest() {
  if command -v md5sum >/dev/null 2>&1; then
    md5sum "$1" 2>/dev/null | cut -d' ' -f1
  elif command -v cksum >/dev/null 2>&1; then
    cksum "$1" 2>/dev/null | cut -d' ' -f1
  else
    awk '{ h = h * 31 + length($0); n += length($0) } END { printf "%d-%d\n", n + 0, h % 2147483647 }' "$1"
  fi
}

# ip rule 规范化的公共 awk 片段：折叠空格；lookup <name> → lookup <id>（按 rt_tables）。
# 比较时当前/期望两侧都走同一份规范化，避免「显示名 vs 数字表号」误判成漂移。
# 注意：所有规范化都放在单个 awk 里做，不再用 while-read + 命令替换逐行 fork
# （MSYS 上这种嵌套管道会卡死；Android 上也能省掉大量 fork）。
NC_NORM_AWK='
  function norm(s,   m, i, t, v, out) {
    gsub(/[ \t]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
    m = split(s, t, / /); out = ""
    for (i = 1; i <= m; i++) {
      v = t[i]
      if (i > 1 && t[i-1] == "lookup" && (v in nunmap)) v = nunmap[v]
      out = (out == "" ? v : out " " v)
    }
    return out
  }
  function loadmap(rt,   l, a, n) {
    while ((getline l < rt) > 0) { n = split(l, a, /[ \t]+/); if (n >= 2 && a[1] != "" && a[2] != "") nunmap[a[2]] = a[1] }
    close(rt)
  }
'
NC_MANAGED_PREFS="12500 12550 20400 20450 20500"

# 从 `ip -4 rule show` 文本里取出我们拥有的 pref 的 key（规范形式）
nc_rules_from_text() {
  awk -v rt="$NL_RT_TABLES" -v m="$NC_MANAGED_PREFS" "$NC_NORM_AWK"'
    BEGIN { loadmap(rt); n = split(m, a, / /); for (i = 1; i <= n; i++) ok[a[i]] = 1 }
    {
      if (match($0, /^[0-9]+:/)) {
        p = substr($0, 1, RLENGTH - 1)
        if (p in ok) {
          spec = substr($0, RLENGTH + 1)
          print p "|" norm(spec)
        }
      }
    }' | sort -t'|' -k1,1n -k2,2
}

# 从 netctl 的期望文件（RULE4|pref|spec）生成同一套 key
nc_desired_rule_keys() { # desired file
  awk -F'|' -v rt="$NL_RT_TABLES" "$NC_NORM_AWK"'
    BEGIN { loadmap(rt) }
    $1 == "RULE4" { print $2 "|" norm($3) }' "$1" 2>/dev/null | sort -t'|' -k1,1n -k2,2
}

nc_route_key4() {
  awk '$1 ~ /^\// || $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/ {
    dev = ""; for (i = 1; i <= NF; i++) if ($i == "dev") dev = $(i + 1)
    if (dev != "") print $1 "|" dev
  }' | sort -u
}

# ---------------- 当前内核状态 ----------------
# 读一次 iptables 全表快照到 $NC_TMP/{filter,nat,mangle,filter6}，供 diff / 钩子检查复用。
nc_snapshot_now() {
  [ -n "${NC_TMP:-}" ] || NC_TMP="$AH_STATE_DIR/tmp.netctl.$$"
  mkdir -p "$NC_TMP" 2>/dev/null || return 1
  $IPT -t filter -S > "$NC_TMP/filter" 2>/dev/null || : > "$NC_TMP/filter"
  $IPT -t nat -S > "$NC_TMP/nat" 2>/dev/null || : > "$NC_TMP/nat"
  $IPT -t mangle -S > "$NC_TMP/mangle" 2>/dev/null || : > "$NC_TMP/mangle"
  NC_HAVE_IP6=0
  if $IPT6 -t filter -S > "$NC_TMP/filter6" 2>/dev/null; then NC_HAVE_IP6=1; else : > "$NC_TMP/filter6"; fi
  ip -4 rule show > "$NC_TMP/rules4" 2>/dev/null || : > "$NC_TMP/rules4"
  ip route show table 2001 > "$NC_TMP/route2001" 2>/dev/null || : > "$NC_TMP/route2001"
  return 0
}
nc_cleanup_tmp() { [ -n "${NC_TMP:-}" ] && rm -rf "$NC_TMP"; NC_TMP=""; }

nc_dump_file() { # fam table
  case "$1:$2" in
    4:filter) echo "$NC_TMP/filter" ;;
    4:nat)    echo "$NC_TMP/nat" ;;
    4:mangle) echo "$NC_TMP/mangle" ;;
    6:filter) echo "$NC_TMP/filter6" ;;
    *) echo "" ;;
  esac
}
nc_chains_for() {
  case "$1:$2" in
    4:filter)
      echo "$NC_CHAINS_4_FILTER"
      # clients.json 存在时这些链归 netctl 管（只列当前应存在的；不在意图里的由 prune 清掉）
      if [ "${NC_CL_FILE:-0}" = "1" ]; then
        [ "${NC_CL_ACL:-0}" = "1" ] && echo "AH_CLIENTS"
        [ "${NC_CL_PAUSE:-0}" = "1" ] && echo "AH_PAUSE"
      fi
      # diy.json 存在时这两条链归 netctl 管（只列当前应存在的；不活跃的由 prune 清掉）
      [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "AH_DIY_FWD" ;;
    4:nat)
      echo "$NC_CHAINS_4_NAT"
      [ "${NC_CL_FILE:-0}" = "1" ] && [ "${NC_CL_PORTAL:-0}" = "1" ] && echo "AH_PORTAL"
      [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "AH_DIY_NAT" ;;
    4:mangle) echo "$NC_CHAINS_4_MANGLE" ;;
    6:filter)
      echo "$NC_CHAINS_6_FILTER"
      [ "${NC_CL_FILE:-0}" = "1" ] && [ "${NC_CL_ACL:-0}" = "1" ] && echo "AH_CLIENTS" ;;
  esac
}
nc_cl_chain_active() { # fam table chain（clients.json 存在时才可调用）
  case "$1:$2:$3" in
    4:filter:AH_CLIENTS) [ "${NC_CL_ACL:-0}" = "1" ] ;;
    6:filter:AH_CLIENTS) [ "${NC_CL_ACL:-0}" = "1" ] ;;
    4:filter:AH_PAUSE)   [ "${NC_CL_PAUSE:-0}" = "1" ] ;;
    4:nat:AH_PORTAL)     [ "${NC_CL_PORTAL:-0}" = "1" ] ;;
    *) return 1 ;;
  esac
}
nc_diy_chain_active() { # fam table chain（diy.json 存在时才可调用）
  case "$1:$2:$3" in
    4:filter:AH_DIY_FWD) [ "${NC_DIY_ACTIVE:-0}" = "1" ] ;;
    4:nat:AH_DIY_NAT)    [ "${NC_DIY_ACTIVE:-0}" = "1" ] ;;
    *) return 1 ;;
  esac
}
nc_chain_exists() { # fam table chain  (uses snapshot)
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || return 1
  grep -Eq "^-N $3\$" "$f"
}
# 当前某条链的规则，输出格式与期望的 CHAIN| 行完全一致
nc_chain_current() { # fam table chain
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || return 1
  awk -v fam="$1" -v tbl="$2" -v c="$3" '
    $1 == "-A" && $2 == c {
      line = $0
      sub(/^-A /, "", line); sub(/^[^ ]+ /, "", line)
      print "CHAIN|" fam "|" tbl "|" c "|" line
    }' "$f"
}
nc_chain_desired() { # fam table chain < desired file
  local fam="$1" tbl="$2" c="$3" d="$4"
  grep -F "CHAIN|$fam|$tbl|$c|" "$d" 2>/dev/null
}

# ---------------- 钩子 ----------------
# 输出行：fam|table|builtin|chain|anchors|after
#   anchors: 允许排在这些客户端管控链之后的锚点（空格分隔）；after: 必须排在该 netctl 钩子之后（@name）
# nat PREROUTING 顺序契约（VIP 必须先于 DNS，DNS 必须先于端口转发）：
#   AHCTL_VIP_PRE(1) → AHCTL_DNS → AHCTL_PFWD
# 1.78：AHCTL_DNS_TOP 已删除（旧版升级时由 nc_cleanup_legacy_dns_top / reconcile 自动清理）。
# clients.json 存在时，客户端管控链也归 netctl 管，头部分布契约见 nc_hook_order：
#   filter FORWARD:  [AH_PAUSE] [AH_CLIENTS] AHCTL_FWD
#   filter INPUT:    [AH_CLIENTS]
#   nat PREROUTING:  [AH_PORTAL] AHCTL_VIP_PRE AHCTL_DNS AHCTL_PFWD
#   filter6 FORWARD: [AH_CLIENTS] AHCTL_FWD6
#   filter6 INPUT:   [AH_CLIENTS]
# diy.json 存在且 want=1 时，AH_DIY_FWD / AH_DIY_NAT 也归 netctl 管（diy 是人工应急模式）：
#   filter FORWARD:  [AH_PAUSE] [AH_CLIENTS] AH_DIY_FWD AHCTL_FWD
#   nat POSTROUTING: AH_DIY_NAT AHCTL_VIP_POST
# 即 diy 转发仍受客户端管控（AH_PAUSE/AH_CLIENTS）约束，且排在 AHCTL_FWD 之前；
# AH_DIY_NAT 保持 1.91 的 POSTROUTING 第 1 条（在 VIP_POST 之前）。钩子沿用旧 diy 的裸 -j。
nc_hook_defs() {
  local diy_after="" diy_nat_after=""
  [ "${NC_DIY_ACTIVE:-0}" = "1" ] && diy_after="@AH_DIY_FWD"
  [ "${NC_DIY_ACTIVE:-0}" = "1" ] && diy_nat_after="@AH_DIY_NAT"
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    # 只输出“当前意图需要存在”的客户端钩子；不再需要的由 nc_clients_prune_stale 清掉。
    [ "${NC_CL_ACL:-0}" = "1" ] && echo "4|filter|INPUT|AH_CLIENTS||"
    [ "${NC_CL_PAUSE:-0}" = "1" ] && echo "4|filter|FORWARD|AH_PAUSE||"
    [ "${NC_CL_ACL:-0}" = "1" ] && echo "4|filter|FORWARD|AH_CLIENTS||"
    [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "4|filter|FORWARD|AH_DIY_FWD|AH_PAUSE AH_CLIENTS|"
    echo "4|filter|FORWARD|AHCTL_FWD|AH_PAUSE AH_CLIENTS|$diy_after"
    if [ "${NC_HAVE_IP6:-0}" = "1" ]; then
      [ "${NC_CL_ACL:-0}" = "1" ] && echo "6|filter|INPUT|AH_CLIENTS||"
      [ "${NC_CL_ACL:-0}" = "1" ] && echo "6|filter|FORWARD|AH_CLIENTS||"
      echo "6|filter|FORWARD|AHCTL_FWD6|AH_PAUSE AH_CLIENTS|"
    fi
    [ "${NC_CL_PORTAL:-0}" = "1" ] && echo "4|nat|PREROUTING|AH_PORTAL||"
    echo "4|nat|PREROUTING|AHCTL_VIP_PRE||"
    echo "4|nat|PREROUTING|AHCTL_DNS||@AHCTL_VIP_PRE"
    echo "4|nat|PREROUTING|AHCTL_PFWD||@AHCTL_DNS"
    echo "4|nat|OUTPUT|AHCTL_VIP_OUT||"
    [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "4|nat|POSTROUTING|AH_DIY_NAT||"
    echo "4|nat|POSTROUTING|AHCTL_VIP_POST||$diy_nat_after"
    echo "4|mangle|FORWARD|AHCTL_MANGLE||"
    return 0
  fi
  # 仅 diy（无 clients.json）：AH_DIY_FWD 用 anchors 排在外部头部锚点之后；
  # AHCTL_FWD 用 after=@AH_DIY_FWD 保证排在它之后（与之同时 anchors 仍保留兼容）。
  [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "4|filter|FORWARD|AH_DIY_FWD|AH_PAUSE AH_CLIENTS|"
  echo "4|filter|FORWARD|AHCTL_FWD|AH_PAUSE AH_CLIENTS|$diy_after"
  echo "4|nat|PREROUTING|AHCTL_VIP_PRE||"
  echo "4|nat|PREROUTING|AHCTL_DNS||@AHCTL_VIP_PRE"
  echo "4|nat|PREROUTING|AHCTL_PFWD||@AHCTL_DNS"
  echo "4|nat|OUTPUT|AHCTL_VIP_OUT||"
  [ "${NC_DIY_ACTIVE:-0}" = "1" ] && echo "4|nat|POSTROUTING|AH_DIY_NAT||"
  echo "4|nat|POSTROUTING|AHCTL_VIP_POST||$diy_nat_after"
  echo "4|mangle|FORWARD|AHCTL_MANGLE||"
  if [ "${NC_HAVE_IP6:-0}" = "1" ]; then
    echo "6|filter|FORWARD|AHCTL_FWD6|AH_PAUSE AH_CLIENTS|"
  fi
}

# clients.json 模式下的头部顺序（空格分隔；缺省/未激活的链不出现）。
# diy.json 激活时 AH_DIY_FWD 插在客户端管控链之后、AHCTL_FWD 之前。
# 返回 1 表示该 builtin 没有 netctl 管理的头部顺序约束（走旧版 anchors/after 逻辑）。
nc_hook_order() { # fam table builtin
  local o=""
  [ "${NC_CL_FILE:-0}" = "1" ] || return 1
  case "$1:$2:$3" in
    4:filter:FORWARD)
      [ "${NC_CL_PAUSE:-0}" = "1" ] && o="$o AH_PAUSE"
      [ "${NC_CL_ACL:-0}" = "1" ] && o="$o AH_CLIENTS"
      [ "${NC_DIY_ACTIVE:-0}" = "1" ] && o="$o AH_DIY_FWD"
      echo $o AHCTL_FWD; return 0 ;;
    4:filter:INPUT)
      [ "${NC_CL_ACL:-0}" = "1" ] || return 1
      echo "AH_CLIENTS"; return 0 ;;
    6:filter:FORWARD)
      [ "${NC_HAVE_IP6:-0}" = "1" ] || return 1
      [ "${NC_CL_ACL:-0}" = "1" ] && o="$o AH_CLIENTS"
      echo $o AHCTL_FWD6; return 0 ;;
    6:filter:INPUT)
      [ "${NC_HAVE_IP6:-0}" = "1" ] && [ "${NC_CL_ACL:-0}" = "1" ] || return 1
      echo "AH_CLIENTS"; return 0 ;;
    4:nat:PREROUTING)
      [ "${NC_CL_PORTAL:-0}" = "1" ] && o="$o AH_PORTAL"
      echo $o AHCTL_VIP_PRE AHCTL_DNS AHCTL_PFWD; return 0 ;;
  esac
  return 1
}

# 完整前缀校验：builtin 的前 nw 条必须正好是顺序表（且每条只出现一次）。
nc_order_state() { # fam table builtin "ordered chains"
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || { echo missing; return 0; }
  awk -v b="$3" -v want="$4" -v ifc="${NC_CL_IFACE:-}" '
    function isclient(t) { return t == "AH_CLIENTS" || t == "AH_PAUSE" || t == "AH_PORTAL" }
    function okhook(i, k,   tg) {
      tg = tgts[i]
      if (tg != w[k]) return 0
      if (isclient(tg)) {
        if (ifc == "" || index(rules[i], "-i " ifc " ") == 0) return 0
      }
      return 1
    }
    BEGIN { nw = split(want, w, / /) }
    $1 == "-A" && $2 == b {
      idx++
      tg = ""; for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && i < NF) { tg = $(i + 1); break }
      tgts[idx] = tg
      r = $0; sub(/^-A [^ ]+ /, "", r); rules[idx] = r
    }
    END {
      if (idx < nw) { print "fix"; exit }
      for (i = 1; i <= nw; i++) if (!okhook(i, i)) { print "fix"; exit }
      for (i = 1; i <= nw; i++) {
        c = 0; for (j = 1; j <= idx; j++) if (tgts[j] == w[i]) c++
        if (c != 1) { print "fix"; exit }
      }
      print "ok"
    }' "$f"
}

# 单链成员校验（ensure 用）：只要求到本链为止的前缀正确；后面的链由各自 def 负责补齐，
# 避免“后面的钩子还没装 → 前面的钩子被反复删插”。
nc_order_member_state() { # fam table builtin target "ordered chains"
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || { echo missing; return 0; }
  awk -v b="$3" -v target="$4" -v want="$5" -v ifc="${NC_CL_IFACE:-}" '
    function isclient(t) { return t == "AH_CLIENTS" || t == "AH_PAUSE" || t == "AH_PORTAL" }
    function okhook(i, k,   tg) {
      tg = tgts[i]
      if (tg != w[k]) return 0
      if (isclient(tg)) {
        if (ifc == "" || index(rules[i], "-i " ifc " ") == 0) return 0
      }
      return 1
    }
    BEGIN { nw = split(want, w, / /); k = 0; for (i = 1; i <= nw; i++) if (w[i] == target) k = i }
    $1 == "-A" && $2 == b {
      idx++
      tg = ""; for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && i < NF) { tg = $(i + 1); break }
      tgts[idx] = tg
      r = $0; sub(/^-A [^ ]+ /, "", r); rules[idx] = r
    }
    END {
      if (k == 0 || idx < k) { print "fix"; exit }
      for (i = 1; i <= k; i++) if (!okhook(i, i)) { print "fix"; exit }
      for (i = 1; i <= k; i++) {
        c = 0; for (j = 1; j <= idx; j++) if (tgts[j] == w[i]) c++
        if (c != 1) { print "fix"; exit }
      }
      print "ok"
    }' "$f"
}

# 分析某个 builtin 链里 netctl 钩子的位置；输出 "ok" 或者 "fix"
# $1=fam $2=table $3=builtin $4=chain $5=anchors $6=after
nc_hook_state() {
  local f ord
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    ord=$(nc_hook_order "$1" "$2" "$3" 2>/dev/null)
    case " $ord " in
      *" $4 "*) nc_order_state "$1" "$2" "$3" "$ord"; return 0 ;;
    esac
  fi
  f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || { echo missing; return 0; }
  awk -v b="$3" -v c="$4" -v anchors="$5" -v after="$6" '
    BEGIN { na = split(anchors, a, / /); for (i = 1; i <= na; i++) if (a[i] != "") isanchor[a[i]] = 1 }
    $1 == "-A" && $2 == b {
      idx++
      tg = ""; for (i = 1; i <= NF; i++) if ($i == "-j" || $i == "-g") tg = $(i + 1)
      tgts[idx] = tg
    }
    END {
      hookcount = 0; hookidx = 0; afteridx = 0
      for (i = 1; i <= idx; i++) {
        if (tgts[i] == c) { hookcount++; if (hookidx == 0) hookidx = i }
        if (after != "" && after ~ /^@/ && tgts[i] == substr(after, 2)) afteridx = i
      }
      if (hookcount != 1) { print "fix"; exit }
      if (after != "" && after ~ /^@/) {
        if (afteridx == 0) { print "fix"; exit }
        if (hookidx <= afteridx) { print "fix"; exit }
        print "ok"; exit
      }
      # anchors：只对「头部锚点」有约束（客户端管控链必须排在 netctl 之前）
      if (na > 0) {
        anchorcount = 0
        for (i = 1; i <= idx; i++) {
          if (i == hookidx) continue
          if (tgts[i] in isanchor) { anchorcount++; continue }
          # 遇到非锚点、非本 hook 的规则就停：只统计头部锚点
          break
        }
        # 若 hook 在头部锚点之前，则 hook 之前的锚点数为 0，说明顺序错
        if (anchorcount > 0 && hookidx <= anchorcount) { print "fix"; exit }
      }
      print "ok"
    }' "$f"
}

# ensure 用的单步状态：clients 模式按头部顺序逐链校验，否则与旧版 nc_hook_state 一致。
nc_hook_member_state() { # fam table builtin chain anchors after
  local ord
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    ord=$(nc_hook_order "$1" "$2" "$3" 2>/dev/null)
    case " $ord " in
      *" $4 "*) nc_order_member_state "$1" "$2" "$3" "$4" "$ord"; return 0 ;;
    esac
  fi
  nc_hook_state "$1" "$2" "$3" "$4" "${5:-}" "${6:-}"
}

# 当前 builtin 里第 $4 个链的钩子规则（-A 之后的部分）
nc_hook_rules() { # fam table builtin chain
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || return 0
  awk -v b="$3" -v c="$4" '
    $1 == "-A" && $2 == b {
      for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && $(i + 1) == c) { sub(/^-A /, ""); sub(/^[^ ]+ /, ""); print; exit }
    }' "$f"
}

# 计算要插入的锚点后位置（当前 builtin 的规则数）
nc_anchor_pos() { # fam table builtin anchors
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || { echo 1; return 0; }
  awk -v b="$3" -v anchors="$4" '
    BEGIN { na = split(anchors, a, / /); for (i = 1; i <= na; i++) if (a[i] != "") isanchor[a[i]] = 1 }
    $1 == "-A" && $2 == b {
      idx++; tg = ""; for (i = 1; i <= NF; i++) if ($i == "-j" || $i == "-g") tg = $(i + 1)
      tgts[idx] = tg
    }
    END {
      nxt = 1
      for (i = 1; i <= idx; i++) {
        if (tgts[i] in isanchor) { nxt = i + 1; continue }
        if (tgts[i] ~ /^AHCTL_/) { continue }
        break
      }
      print nxt
    }' "$f"
}

# 确保钩子存在且顺序正确。只在我们自己的钩子缺失/错位时才动；稳态零开销。
nc_ensure_hooks() {
  local defs def fam table builtin chain anchors after st loop rule args pos ord prev c hip
  defs=$(nc_hook_defs)
  printf '%s\n' "$defs" | while IFS='|' read -r fam table builtin chain anchors after; do
    [ -n "$chain" ] || continue
    loop=0
    while [ "$loop" -lt 6 ]; do
      loop=$((loop + 1))
      # 用最新快照分析（fix 之后重新拉一次表）
      st=$(nc_hook_member_state "$fam" "$table" "$builtin" "$chain" "$anchors" "$after")
      [ "$st" = "ok" ] && break
      # 先删掉该钩子的所有副本（重复 / 错位）
      while rule=$(nc_hook_rules "$fam" "$table" "$builtin" "$chain"); do
        [ -n "$rule" ] || break
        case "$fam" in 6) $IPT6 -t "$table" -D "$builtin" $rule 2>/dev/null ;; *) $IPT -t "$table" -D "$builtin" $rule 2>/dev/null ;; esac
        nc_refresh_builtin "$fam" "$table" "$builtin"
        # 删到没有为止
        if [ -z "$(nc_hook_rules "$fam" "$table" "$builtin" "$chain")" ]; then break; fi
      done
      # 计算插入位置
      ord=""
      if [ "${NC_CL_FILE:-0}" = "1" ]; then
        ord=$(nc_hook_order "$fam" "$table" "$builtin" 2>/dev/null)
        case " $ord " in *" $chain "*) ;; *) ord="" ;; esac
      fi
      if [ -n "$ord" ]; then
        # clients 模式：插到顺序表里前一个（当前已存在）钩子的后面；没有前驱则头部
        prev=""
        for c in $ord; do [ "$c" = "$chain" ] && break; prev="$c"; done
        if [ -n "$prev" ]; then
          pos=$(nc_hook_index "$fam" "$table" "$builtin" "$prev")
          if [ -n "$pos" ] && [ "$pos" -gt 0 ] 2>/dev/null; then pos=$((pos + 1)); else pos=1; fi
        else
          pos=1
        fi
      elif [ -n "$after" ]; then
        case "$after" in
          @*)
            pos=$(nc_hook_index "$fam" "$table" "$builtin" "${after#@}")
            if [ -n "$pos" ] && [ "$pos" -gt 0 ] 2>/dev/null; then pos=$((pos + 1)); else pos=1; fi
            ;;
          *) pos=1 ;;
        esac
      elif [ -n "$anchors" ]; then
        pos=$(nc_anchor_pos "$fam" "$table" "$builtin" "$anchors")
      else
        pos=1
      fi
      [ -z "$pos" ] && pos=1
      case "$chain" in
        AH_CLIENTS|AH_PAUSE|AH_PORTAL) hip="-i $NC_CL_IFACE" ;;
        *) hip="" ;;
      esac
      case "$fam" in
        6) $IPT6 -t "$table" -I "$builtin" "$pos" $hip -j "$chain" 2>/dev/null ;;
        *) $IPT -t "$table" -I "$builtin" "$pos" $hip -j "$chain" 2>/dev/null ;;
      esac
      nc_refresh_builtin "$fam" "$table" "$builtin"
    done
  done
}

# 重新读某个 builtin 链到临时文件，供钩子修正循环用
nc_refresh_builtin() { # fam table builtin
  local f tmp
  f=$(nc_dump_file "$1" "$2"); [ -n "$f" ] || return 0
  tmp="$NC_TMP/.refresh"
  case "$1" in
    6) $IPT6 -t "$2" -S "$3" > "$tmp" 2>/dev/null ;;
    *) $IPT -t "$2" -S "$3" > "$tmp" 2>/dev/null ;;
  esac
  # 只替换该 builtin 的行，保留快照里其它链（简单起见：把整张表重读）
  case "$1:$2" in
    4:filter) $IPT -t filter -S > "$f" 2>/dev/null ;;
    4:nat)    $IPT -t nat -S > "$f" 2>/dev/null ;;
    4:mangle) $IPT -t mangle -S > "$f" 2>/dev/null ;;
    6:filter) $IPT6 -t filter -S > "$f" 2>/dev/null ;;
  esac
  rm -f "$tmp"
}

# builtin 链里指定目标（-j chain）的序号（1-based 规则序号）；没有输出空
nc_hook_index() { # fam table builtin chain
  local f; f=$(nc_dump_file "$1" "$2"); [ -f "$f" ] || return 0
  awk -v b="$3" -v c="$4" '
    $1 == "-A" && $2 == b {
      idx++
      for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && $(i + 1) == c) { print idx; exit }
    }' "$f"
}

# ---------------- 应用 ----------------
nc_table_expected_block() { # fam table desired
  local fam="$1" tbl="$2" d="$3" chain
  for chain in $(nc_chains_for "$fam" "$tbl"); do
    nc_chain_desired "$fam" "$tbl" "$chain" "$d"
  done
}
nc_table_current_block() { # fam table
  local fam="$1" tbl="$2" chain any=0
  for chain in $(nc_chains_for "$fam" "$tbl"); do
    if nc_chain_exists "$fam" "$tbl" "$chain"; then
      nc_chain_current "$fam" "$tbl" "$chain"
    else
      echo "CHAIN|$fam|$tbl|$chain|__MISSING__"
    fi
  done
}
nc_table_changed() { # fam table desired
  local fam="$1" tbl="$2" d="$3"
  nc_table_expected_block "$fam" "$tbl" "$d" > "$NC_TMP/exp"
  nc_table_current_block "$fam" "$tbl" > "$NC_TMP/cur"
  ! cmp -s "$NC_TMP/exp" "$NC_TMP/cur"
}

nc_apply_table() { # fam table desired
  local fam="$1" tbl="$2" d="$3" chain rest line file="$NC_TMP/restore.$1.$2"
  # 先确保链存在
  for chain in $(nc_chains_for "$fam" "$tbl"); do
    if ! nc_chain_exists "$fam" "$tbl" "$chain"; then
      case "$fam" in 6) $IPT6 -t "$tbl" -N "$chain" 2>/dev/null ;; *) $IPT -t "$tbl" -N "$chain" 2>/dev/null ;; esac
    fi
  done
  {
    echo "*$tbl"
    for chain in $(nc_chains_for "$fam" "$tbl"); do
      echo "-F $chain"
    done
    for chain in $(nc_chains_for "$fam" "$tbl"); do
      grep -F "CHAIN|$fam|$tbl|$chain|" "$d" 2>/dev/null | while IFS='|' read -r _k _f _t _c rest; do
        echo "-A $chain $rest"
      done
    done
    echo "COMMIT"
  } > "$file"
  case "$fam" in
    6) $IPT6_RESTORE < "$file" 2>>"$AH_LOG" ;;
    *) $IPT_RESTORE < "$file" 2>>"$AH_LOG" ;;
  esac
}

nc_ensure_chains() {
  local tbl fam chain
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    [ "$fam" = "6" ] && [ "${NC_HAVE_IP6:-0}" != "1" ] && continue
    for chain in $(nc_chains_for "$fam" "$tbl"); do
      if ! nc_chain_exists "$fam" "$tbl" "$chain"; then
        case "$fam" in 6) $IPT6 -t "$tbl" -N "$chain" 2>/dev/null ;; *) $IPT -t "$tbl" -N "$chain" 2>/dev/null ;; esac
      fi
    done
  done
}

nc_apply_rules() { # desired
  local d="$1" p spec curpf despf
  for p in $NC_MANAGED_PREFS; do
    curpf=$(grep -E "^$p\|" "$NC_TMP/currules" 2>/dev/null | cut -d'|' -f2- | sort)
    despf=$(grep -E "^$p\|" "$NC_TMP/desrules" 2>/dev/null | cut -d'|' -f2- | sort)
    [ "$curpf" = "$despf" ] && continue
    # 该 pref 完全归 netctl 所有：整组替换（避免按显示名删不到旧表号的条目）
    while ip rule del pref "$p" 2>/dev/null; do :; done
    grep -F "RULE4|$p|" "$d" 2>/dev/null | while IFS='|' read -r _k _p spec; do
      ip rule add pref "$p" $spec </dev/null 2>/dev/null || nc_log "✗ ip rule add failed: $p $spec"
    done
    nc_log "· ip rule $p: $(printf '%s' "$curpf" | grep -c .) → $(printf '%s' "$despf" | grep -c .)"
  done
}

nc_apply_routes() { # desired
  local d="$1" cur des
  cur=$(awk '{ dev=""; for (i=1;i<=NF;i++) if ($i=="dev") dev=$(i+1); if (dev!="") print $1"|"dev }' "$NC_TMP/route2001" 2>/dev/null | sort -u)
  des=$(grep -F 'ROUTE4|2001|' "$d" 2>/dev/null | awk -F'|' '{ print $3 "|" $4 }' | sort -u)
  [ "$cur" = "$des" ] && return 0
  ip route flush table 2001 2>/dev/null
  grep -F 'ROUTE4|2001|' "$d" 2>/dev/null | while IFS='|' read -r _k _t dest dev; do
    ip route replace table 2001 "$dest" dev "$dev" 2>/dev/null || nc_log "✗ ip route replace failed: $dest dev $dev"
  done
  nc_log "· route table 2001: $(printf '%s' "$cur" | grep -c .) → $(printf '%s' "$des" | grep -c .)"
}

# ---------------- clients.json 接管：清 stale / 审计 ----------------
# 删除某个 builtin 里所有指向 target 的跳转；有删到返回 0，否则返回 1。
# 用 awk 读完整 `-S` 输出（不提前退出、不用 grep -q 管道），避免大表下的互等问题。
nc_delete_hook_target() { # fam table builtin target
  local ipt line n=0
  case "$1" in 6) ipt="$IPT6" ;; *) ipt="$IPT" ;; esac
  while line=$($ipt -t "$2" -S "$3" 2>/dev/null | awk -v tg="$4" '
      $1 == "-A" {
        t = ""; for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && i < NF) { t = $(i + 1); break }
        if (t == tg && !done) { done = 1; sub(/^-A /, ""); print }
      }'); do
    [ -n "$line" ] || break
    $ipt -t "$2" -D $line 2>/dev/null || break
    n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}

# clients.json 存在时，netctl 拥有 AH_CLIENTS(v4/v6)/AH_PAUSE/AH_PORTAL。
# 清掉“意图里已不需要”的链/钩子；参数 all 用于 flush（不管意图，全清）。
nc_clients_prune_stale() { # [all]
  local mode="${1:-stale}" spec fam table chain bs b ipt changed=0
  NC_CL_PRUNE_CHANGED=0
  [ "${NC_CL_FILE:-0}" = "1" ] || return 0
  for spec in "4:filter:AH_CLIENTS:INPUT FORWARD" "6:filter:AH_CLIENTS:INPUT FORWARD" \
              "4:filter:AH_PAUSE:FORWARD" "4:nat:AH_PORTAL:PREROUTING"; do
    fam=${spec%%:*}; spec=${spec#*:}
    table=${spec%%:*}; spec=${spec#*:}
    chain=${spec%%:*}; bs=${spec#*:}
    if [ "$mode" != "all" ] && nc_cl_chain_active "$fam" "$table" "$chain"; then continue; fi
    for b in $bs; do
      if nc_delete_hook_target "$fam" "$table" "$b" "$chain"; then changed=1; fi
    done
    case "$fam" in 6) ipt="$IPT6" ;; *) ipt="$IPT" ;; esac
    if $ipt -t "$table" -F "$chain" 2>/dev/null; then
      changed=1
      $ipt -t "$table" -X "$chain" 2>/dev/null
    fi
  done
  NC_CL_PRUNE_CHANGED=$changed
  return 0
}

# 只读审计：意图里未激活的客户端链/钩子若还在 → 报漂移（reconcile 会 prune）。
nc_clients_stale_audit() {
  local spec fam table chain bs b f line
  [ "${NC_CL_FILE:-0}" = "1" ] || return 0
  for spec in "4:filter:AH_CLIENTS:INPUT FORWARD" "6:filter:AH_CLIENTS:INPUT FORWARD" \
              "4:filter:AH_PAUSE:FORWARD" "4:nat:AH_PORTAL:PREROUTING"; do
    fam=${spec%%:*}; spec=${spec#*:}
    table=${spec%%:*}; spec=${spec#*:}
    chain=${spec%%:*}; bs=${spec#*:}
    [ "$fam" = "6" ] && [ "${NC_HAVE_IP6:-0}" != "1" ] && continue
    nc_cl_chain_active "$fam" "$table" "$chain" && continue
    f=$(nc_dump_file "$fam" "$table")
    for b in $bs; do
      line=$(awk -v b="$b" -v c="$chain" '
        $1 == "-A" && $2 == b {
          t = ""; for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && i < NF) { t = $(i + 1); break }
          if (t == c && !done) { done = 1; print $0 }
        }' "$f" 2>/dev/null)
      [ -n "$line" ] && echo "DRIFT clients stale hook $fam/$table $b -> $chain: $line"
    done
    if [ -f "$f" ] && grep -Eq "^-N $chain\$" "$f" 2>/dev/null; then
      echo "DRIFT clients stale chain $fam/$table $chain"
    fi
  done
  return 0
}

# diy.json 存在时，netctl 拥有 AH_DIY_FWD（filter FORWARD）与 AH_DIY_NAT（nat POSTROUTING）。
# 清掉“意图里已不需要”的链/钩子；参数 all 用于 flush（不管意图，全清）。
nc_diy_prune_stale() { # [all]
  local mode="${1:-stale}" spec fam table chain bs b ipt changed=0
  NC_DIY_PRUNE_CHANGED=0
  [ "${NC_DIY_FILE:-0}" = "1" ] || return 0
  for spec in "4:filter:AH_DIY_FWD:FORWARD" "4:nat:AH_DIY_NAT:POSTROUTING"; do
    fam=${spec%%:*}; spec=${spec#*:}
    table=${spec%%:*}; spec=${spec#*:}
    chain=${spec%%:*}; bs=${spec#*:}
    if [ "$mode" != "all" ] && nc_diy_chain_active "$fam" "$table" "$chain"; then continue; fi
    for b in $bs; do
      if nc_delete_hook_target "$fam" "$table" "$b" "$chain"; then changed=1; fi
    done
    case "$fam" in 6) ipt="$IPT6" ;; *) ipt="$IPT" ;; esac
    if $ipt -t "$table" -F "$chain" 2>/dev/null; then
      changed=1
      $ipt -t "$table" -X "$chain" 2>/dev/null
    fi
  done
  NC_DIY_PRUNE_CHANGED=$changed
  return 0
}

# 只读审计：意图里未激活的 DIY 链/钩子若还在 → 报漂移（reconcile 会 prune）。
nc_diy_stale_audit() {
  local spec fam table chain bs b f line
  [ "${NC_DIY_FILE:-0}" = "1" ] || return 0
  for spec in "4:filter:AH_DIY_FWD:FORWARD" "4:nat:AH_DIY_NAT:POSTROUTING"; do
    fam=${spec%%:*}; spec=${spec#*:}
    table=${spec%%:*}; spec=${spec#*:}
    chain=${spec%%:*}; bs=${spec#*:}
    nc_diy_chain_active "$fam" "$table" "$chain" && continue
    f=$(nc_dump_file "$fam" "$table")
    for b in $bs; do
      line=$(awk -v b="$b" -v c="$chain" '
        $1 == "-A" && $2 == b {
          t = ""; for (i = 1; i <= NF; i++) if (($i == "-j" || $i == "-g") && i < NF) { t = $(i + 1); break }
          if (t == c && !done) { done = 1; print $0 }
        }' "$f" 2>/dev/null)
      [ -n "$line" ] && echo "DRIFT diy stale hook $fam/$table $b -> $chain: $line"
    done
    if [ -f "$f" ] && grep -Eq "^-N $chain\$" "$f" 2>/dev/null; then
      echo "DRIFT diy stale chain $fam/$table $chain"
    fi
  done
  return 0
}

# 写 netctl.json（单一 writer）；状态 schema 见 conf/schema/netctl.schema
nc_write_state() { # status changed digest mode ip4 ipt dns_target failopen
  local status="$1" changed="$2" digest="$3" mode="$4" ip4="$5" ipt="$6" dnst="$7" fo="$8"
  local old_change=0 old
  old=$(state_get "$AH_STATE_DIR/netctl.json" last_change_ts 2>/dev/null)
  case "$old" in ''|*[!0-9]*) old_change=0 ;; *) old_change=$old ;; esac
  [ "$changed" = "1" ] && old_change=$(date +%s)
  state_write netctl \
    status="$status" mode="$mode" digest="$digest" \
    ip4_rules="$ip4" ipt_rules="$ipt" ip4_expected="$ip4" ipt_expected="$ipt" \
    changed="$changed" last_change_ts="$old_change" last_verify_ts="$(date +%s)" \
    dns_target="$dnst" fail_open="$fo" 2>/dev/null \
    || nc_log "! state_write netctl.json failed"
}

# reconcile：比较期望 vs 现状，必要时原子应用
nc_reconcile() {
  local force="${1:-0}" old_digest old_verify now age
  local d prefs changed=0 tbl fam cl_pruned=0 diy_pruned=0
  mkdir -p "$AH_STATE_DIR" 2>/dev/null
  [ -n "${NC_TMP:-}" ] || NC_TMP="$AH_STATE_DIR/tmp.netctl.$$"
  mkdir -p "$NC_TMP" 2>/dev/null || { nc_log "✗ cannot create temp dir"; return 1; }
  d="$NC_TMP/desired.txt"
  nc_desired > "$d" || { nc_log "✗ desired generation failed"; nc_cleanup_tmp; return 1; }
  local digest; digest=$(nc_digest "$d")
  old_digest=$(state_get "$AH_STATE_DIR/netctl.json" digest 2>/dev/null)
  old_verify=$(state_get "$AH_STATE_DIR/netctl.json" last_verify_ts 2>/dev/null)
  case "$old_verify" in ''|*[!0-9]*) old_verify=0 ;; esac
  now=$(date +%s)
  if [ "$force" != "1" ] && [ "$digest" = "$old_digest" ] && [ $((now - old_verify)) -lt "$NETCTL_VERIFY_EVERY" ]; then
    nc_cleanup_tmp; return 0
  fi

  nc_snapshot_now || { nc_log "✗ snapshot failed"; nc_cleanup_tmp; return 1; }

  # 1.77→1.78 升级自愈：nat 里还留着旧 AHCTL_DNS_TOP 钩子/链就先清掉（不用等 cleanup-legacy）。
  if grep -qF -- 'AHCTL_DNS_TOP' "$NC_TMP/nat" 2>/dev/null; then
    nc_log "· removing legacy AHCTL_DNS_TOP hook/chain (single-resolver upgrade)"
    nc_cleanup_legacy_dns_top
    nc_snapshot_now || { nc_log "✗ snapshot failed after legacy cleanup"; nc_cleanup_tmp; return 1; }
  fi

  # clients.json 接管后：意图里已不需要的客户端链/钩子先清掉（例如白名单关闭/清零暂停）。
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    nc_clients_prune_stale
    if [ "${NC_CL_PRUNE_CHANGED:-0}" = "1" ]; then
      cl_pruned=1
      nc_log "· clients: stale chain(s)/hook(s) pruned"
      nc_snapshot_now || { nc_log "✗ snapshot failed after clients prune"; nc_cleanup_tmp; return 1; }
    fi
  fi
  # diy.json 接管后：意图里已不需要的 DIY 链/钩子先清掉（diy off / want=0 / 非法意图）。
  if [ "${NC_DIY_FILE:-0}" = "1" ]; then
    nc_diy_prune_stale
    if [ "${NC_DIY_PRUNE_CHANGED:-0}" = "1" ]; then
      diy_pruned=1
      nc_log "· diy: stale chain(s)/hook(s) pruned"
      nc_snapshot_now || { nc_log "✗ snapshot failed after diy prune"; nc_cleanup_tmp; return 1; }
    fi
  fi
  [ "$diy_pruned" = "1" ] && cl_pruned=1

  # ---- 计算是否需要变更 ----
  local table_changed=0 hooks_need=1 hook_st
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    [ "$fam" = "6" ] && [ "$NC_HAVE_IP6" != "1" ] && continue
    if nc_table_changed "$fam" "$tbl" "$d"; then table_changed=1; fi
  done
  # 钩子是否都 OK
  hooks_need=0
  nc_hook_defs | while IFS='|' read -r fam tbl builtin chain anchors after; do
    [ -n "$chain" ] || continue
    st=$(nc_hook_state "$fam" "$tbl" "$builtin" "$chain" "$anchors" "$after")
    [ "$st" = "ok" ] || { echo "NEED"; break; }
  done > "$NC_TMP/hooksneed"
  [ -s "$NC_TMP/hooksneed" ] && hooks_need=1

  # ip rule / route 差异
  nc_rules_from_text < "$NC_TMP/rules4" > "$NC_TMP/currules"
  nc_desired_rule_keys "$d" > "$NC_TMP/desrules"
  local rules_changed=0
  if ! cmp -s "$NC_TMP/currules" "$NC_TMP/desrules"; then rules_changed=1; fi
  local curroutes desroutes routes_changed=0
  curroutes=$(awk '{ dev=""; for (i=1;i<=NF;i++) if ($i=="dev") dev=$(i+1); if (dev!="") print $1"|"dev }' "$NC_TMP/route2001" 2>/dev/null | sort -u)
  desroutes=$(grep -F 'ROUTE4|' "$d" | awk -F'|' '{ print $3 "|" $4 }' | sort -u)
  [ "$curroutes" = "$desroutes" ] || routes_changed=1

  local ip4_n ipt_n
  ip4_n=$(grep -c -F 'RULE4|' "$d" 2>/dev/null); ipt_n=$(grep -c -F 'CHAIN|' "$d" 2>/dev/null)

  if [ "$table_changed" = "0" ] && [ "$hooks_need" = "0" ] && [ "$rules_changed" = "0" ] && [ "$routes_changed" = "0" ]; then
    # 内核已经等于期望：只更新校验时间（digest 也许变了——比如规则集语义没变）
    nc_write_state ok "$cl_pruned" "$digest" "$NC_MODE" "$ip4_n" "$ipt_n" "$NC_DNS_BASE" "$NC_FAILOPEN"
    nc_cleanup_tmp; return 0
  fi

  # ---- 应用：先建链、钩子，再 ip rule / 路由 ----
  if [ "$hooks_need" = "1" ] || [ "$table_changed" = "1" ]; then nc_ensure_chains; fi
  if [ "$hooks_need" = "1" ]; then nc_ensure_hooks; fi
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    [ "$fam" = "6" ] && [ "$NC_HAVE_IP6" != "1" ] && continue
    if nc_table_changed "$fam" "$tbl" "$d"; then
      if nc_apply_table "$fam" "$tbl" "$d"; then
        nc_log "· iptables $fam/$tbl replaced"
      else
        nc_log "✗ iptables $fam/$tbl restore failed"
      fi
    fi
  done
  nc_apply_rules "$d"
  nc_apply_routes "$d"

  # 应用后复核一次（失败则记 error，但不回滚旧状态）
  nc_snapshot_now
  local bad=0
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    [ "$fam" = "6" ] && [ "$NC_HAVE_IP6" != "1" ] && continue
    nc_table_changed "$fam" "$tbl" "$d" && bad=1
  done
  nc_rules_from_text < "$NC_TMP/rules4" > "$NC_TMP/currules2"
  cmp -s "$NC_TMP/currules2" "$NC_TMP/desrules" || bad=1
  local curroutes2
  curroutes2=$(awk '{ dev=""; for (i=1;i<=NF;i++) if ($i=="dev") dev=$(i+1); if (dev!="") print $1"|"dev }' "$NC_TMP/route2001" 2>/dev/null | sort -u)
  [ "$curroutes2" = "$desroutes" ] || bad=1

  if [ "$bad" = "1" ]; then
    nc_log "✗ reconcile applied but audit still sees drift (will retry)"
    nc_write_state drift 1 "$digest" "$NC_MODE" "$ip4_n" "$ipt_n" "$NC_DNS_BASE" "$NC_FAILOPEN"
    state_event netctl_error "drift remains after apply"
  else
    nc_log "✓ applied: mode=$NC_MODE iprule=$ip4_n iptable=$ipt_n dns=${NC_DNS_BASE:-none}"
    nc_write_state ok 1 "$digest" "$NC_MODE" "$ip4_n" "$ipt_n" "$NC_DNS_BASE" "$NC_FAILOPEN"
    state_event netctl_apply "mode=$NC_MODE iprule=$ip4_n iptable=$ipt_n dns=${NC_DNS_BASE:-none}"
  fi
  nc_cleanup_tmp
  return 0
}

# ---------------- audit / status / legacy cleanup / flush ----------------
nc_audit() {
  local d drift=0 out="" fam tbl chain spec st p
  mkdir -p "$AH_STATE_DIR" 2>/dev/null
  [ -n "${NC_TMP:-}" ] || NC_TMP="$AH_STATE_DIR/tmp.netctl.$$"
  mkdir -p "$NC_TMP" 2>/dev/null || return 2
  d="$NC_TMP/desired.txt"
  nc_desired > "$d" || { echo "desired generation failed" >&2; nc_cleanup_tmp; return 2; }
  nc_snapshot_now || return 2
  # 1.78：旧版 AHCTL_DNS_TOP（客户端 DNS 顶层兜底）必须已不存在；还在就报漂移
  # （reconcile / cleanup-legacy 会清）。否则旧顶层会抢在 AHCTL_DNS 之前截走 DNS。
  if grep -qF -- 'AHCTL_DNS_TOP' "$NC_TMP/nat" 2>/dev/null; then
    drift=$((drift + 1))
    echo "DRIFT legacy nat AHCTL_DNS_TOP (removed in 1.78; run cleanup-legacy): $(grep -F -- 'AHCTL_DNS_TOP' "$NC_TMP/nat" | head -1)"
  fi
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    nc_clients_stale_audit > "$NC_TMP/clstale"
    if [ -s "$NC_TMP/clstale" ]; then
      cat "$NC_TMP/clstale"
      drift=$((drift + 1))
    fi
  fi
  if [ "${NC_DIY_FILE:-0}" = "1" ]; then
    nc_diy_stale_audit > "$NC_TMP/diystale"
    if [ -s "$NC_TMP/diystale" ]; then
      cat "$NC_TMP/diystale"
      drift=$((drift + 1))
    fi
  fi
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    [ "$fam" = "6" ] && [ "$NC_HAVE_IP6" != "1" ] && continue
    nc_table_expected_block "$fam" "$tbl" "$d" > "$NC_TMP/exp"
    nc_table_current_block "$fam" "$tbl" > "$NC_TMP/cur"
    if ! cmp -s "$NC_TMP/exp" "$NC_TMP/cur"; then
      drift=$((drift + 1))
      echo "DRIFT iptables $fam/$tbl:"
      diff "$NC_TMP/cur" "$NC_TMP/exp" 2>/dev/null | sed 's/^/  /' | head -20
    fi
  done
  nc_hook_defs | while IFS='|' read -r fam tbl builtin chain anchors after; do
    [ -n "$chain" ] || continue
    st=$(nc_hook_state "$fam" "$tbl" "$builtin" "$chain" "$anchors" "$after")
    [ "$st" = "ok" ] || echo "DRIFT hook $fam/$tbl $builtin -> $chain ($st)"
  done > "$NC_TMP/hookdrift"
  if [ -s "$NC_TMP/hookdrift" ]; then cat "$NC_TMP/hookdrift"; drift=$((drift + 1)); fi
  nc_rules_from_text < "$NC_TMP/rules4" > "$NC_TMP/currules"
  nc_desired_rule_keys "$d" > "$NC_TMP/desrules"
  if ! cmp -s "$NC_TMP/currules" "$NC_TMP/desrules"; then
    drift=$((drift + 1)); echo "DRIFT ip rule:"; diff "$NC_TMP/currules" "$NC_TMP/desrules" 2>/dev/null | sed 's/^/  /' | head -20
  fi
  local curroutes desroutes
  curroutes=$(awk '{ dev=""; for (i=1;i<=NF;i++) if ($i=="dev") dev=$(i+1); if (dev!="") print $1"|"dev }' "$NC_TMP/route2001" 2>/dev/null | sort -u)
  desroutes=$(grep -F 'ROUTE4|' "$d" | awk -F'|' '{ print $3 "|" $4 }' | sort -u)
  if [ "$curroutes" != "$desroutes" ]; then
    drift=$((drift + 1)); echo "DRIFT route table 2001:"; echo "  cur: $curroutes"; echo "  exp: $desroutes"
  fi
  nc_cleanup_tmp
  if [ "$drift" = "0" ]; then echo "netctl audit: in sync"; return 0; fi
  echo "netctl audit: $drift drift group(s)"; return 1
}

nc_status() {
  local mode ip4 ipt dnst fo ts st
  mode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)
  ip4=$(state_get "$AH_STATE_DIR/netctl.json" ip4_rules 2>/dev/null)
  ipt=$(state_get "$AH_STATE_DIR/netctl.json" ipt_rules 2>/dev/null)
  dnst=$(state_get "$AH_STATE_DIR/netctl.json" dns_target 2>/dev/null)
  fo=$(state_get "$AH_STATE_DIR/netctl.json" fail_open 2>/dev/null)
  ts=$(state_get "$AH_STATE_DIR/netctl.json" ts 2>/dev/null)
  st=$(state_get "$AH_STATE_DIR/netctl.json" status 2>/dev/null)
  echo "netctl 状态  ${st:-init}  mode=${mode:-?}  iprule=${ip4:-?} iptable=${ipt:-?}  dns=${dnst:-none} fail_open=${fo:-?}  ts=${ts:-0}"
  echo "当前钩子/规则数: $(ip -4 rule show 2>/dev/null | grep -cE '^(12500|12550|20400|20450|20500):') 条 ip rule，$(ip route show table 2001 2>/dev/null | grep -c .) 条 table 2001 路由"
  ip -4 rule show 2>/dev/null | grep -E '^(12500|12550|20400|20450|20500):' | sed 's/^/  /'
}

# 旧版 portfwd.sh 留下的无注释规则：从旧状态文件（默认 /data/local/tmp/ah_portfwd.applied，
# 格式 ifc|proto|lp|dip|dp）逐条按旧命令形状删除，然后删除该状态文件。
nc_cleanup_legacy_portfwd() {
  local f="${AH_LEGACY_PORTFWD_STATE:-/data/local/tmp/ah_portfwd.applied}" ifc proto lp dip dp
  [ -f "$f" ] || return 0
  while IFS='|' read -r ifc proto lp dip dp; do
    [ -n "$ifc" ] && [ -n "$proto" ] && [ -n "$lp" ] && [ -n "$dip" ] && [ -n "$dp" ] || continue
    case "$proto" in tcp|udp) ;; *) continue ;; esac
    case "$ifc" in *[!A-Za-z0-9_.-]*) continue ;; esac
    case "$lp" in ''|*[!0-9]*) continue ;; esac
    case "$dp" in ''|*[!0-9]*) continue ;; esac
    case "$dip" in ''|*[!0-9.]*) continue ;; esac
    # 旧版 apply：nat PREROUTING -i ifc -p proto --dport lp -j DNAT --to-destination dip:dp
    #             filter FORWARD -i ifc -o ifc -p proto -d dip --dport dp -j ACCEPT
    # 不能拿"简写参数"直接 -D：真实 iptables 会把 `-p tcp --dport` 规范成 `-m tcp --dport`，
    # 而离线 mock 是逐字比较；统一按当前 `-S` 输出挑出匹配行再 `sed s/^-A /-D /`（与 ah-vip 同法），
    # 同时跳过带 --comment 的新规则，绝不误删 netctl 自己生成的 ahctl-pfwd 规则。
    $IPT -t nat -S PREROUTING 2>/dev/null | awk -v ifc="$ifc" -v proto="$proto" -v lp="$lp" -v dip="$dip" -v dp="$dp" '
      $1 == "-A" && $2 == "PREROUTING" {
        hi = hp = hl = hd = hc = 0
        for (i = 1; i <= NF; i++) {
          if ($i == "-i" && $(i + 1) == ifc) hi = 1
          if ($i == "-p" && $(i + 1) == proto) hp = 1
          if ($i == "--dport" && $(i + 1) == lp) hl = 1
          if ($i == "--to-destination" && $(i + 1) == dip ":" dp) hd = 1
          if ($i == "--comment") hc = 1
        }
        if (hi && hp && hl && hd && !hc) { sub(/^-A /, "-D "); print }
      }' | while IFS= read -r line; do $IPT -t nat $line 2>/dev/null; done
    $IPT -S FORWARD 2>/dev/null | awk -v ifc="$ifc" -v proto="$proto" -v dip="$dip" -v dp="$dp" '
      $1 == "-A" && $2 == "FORWARD" {
        hi = ho = hp = hl = hd = hc = hj = 0
        for (i = 1; i <= NF; i++) {
          if ($i == "-i" && $(i + 1) == ifc) hi = 1
          if ($i == "-o" && $(i + 1) == ifc) ho = 1
          if ($i == "-p" && $(i + 1) == proto) hp = 1
          if ($i == "-d" && ($(i + 1) == dip || $(i + 1) == dip "/32")) hd = 1
          if ($i == "--dport" && $(i + 1) == dp) hl = 1
          if ($i == "-j" && $(i + 1) == "ACCEPT") hj = 1
          if ($i == "--comment") hc = 1
        }
        if (hi && ho && hp && hl && hd && hj && !hc) { sub(/^-A /, "-D "); print }
      }' | while IFS= read -r line; do $IPT $line 2>/dev/null; done
  done < "$f"
  rm -f "$f"
  nc_log "· legacy portfwd rules cleaned ($f)"
}

# 1.77→1.78 升级：旧版客户端 DNS 顶层兜底链 AHCTL_DNS_TOP（PREROUTING → 链内 DNAT 5354）。
# 单解析器后不再有顶层；旧钩子/链若留着会抢在 AHCTL_DNS 之前把客户端 DNS 切到 5354。
# 先删所有 `-j AHCTL_DNS_TOP` 跳转，再 flush/delete 链本身；幂等（不存在时失败被忽略）。
nc_cleanup_legacy_dns_top() {
  local line
  $IPT -t nat -S PREROUTING 2>/dev/null \
    | grep -F -- '-j AHCTL_DNS_TOP' \
    | sed 's/^-A /-D /' \
    | while IFS= read -r line; do $IPT -t nat $line 2>/dev/null; done
  $IPT -t nat -F AHCTL_DNS_TOP 2>/dev/null
  $IPT -t nat -X AHCTL_DNS_TOP 2>/dev/null
  return 0
}

# 旧版本写过的规则（autohs-vpn / tunshare / ahs-dns-fb / netmon 无注释 53 DNAT /
# 旧 ah-vip / 旧 portfwd / 旧 ip rule / 1.77 的 AHCTL_DNS_TOP 顶层 DNS）
nc_cleanup_legacy() {
  local spec t c line alias="${PHONE_ALIAS_IP:-192.168.1.1}" ifc p
  for spec in "filter tetherctrl_FORWARD" "filter FORWARD" "nat tetherctrl_nat_POSTROUTING" "nat PREROUTING" "mangle FORWARD"; do
    t=${spec%% *}; c=${spec##* }
    $IPT -t "$t" -S "$c" 2>/dev/null \
      | grep -E -- '--comment (autohs-vpn|tunshare|ahs-dns-fb)( |$)' \
      | sed 's/^-A /-D /' \
      | while IFS= read -r line; do $IPT -t "$t" $line 2>/dev/null; done
  done
  # netmon 旧版的无注释 53 DNAT（目标 :5353 / :5354）
  $IPT -t nat -S PREROUTING 2>/dev/null \
    | grep -E -- '--dport 53 .*-j DNAT --to-destination [0-9.]+:(5353|5354)$' \
    | grep -v -- '--comment ' \
    | sed 's/^-A /-D /' \
    | while IFS= read -r line; do $IPT -t nat $line 2>/dev/null; done
  # 1.78：旧的客户端 DNS 顶层兜底链/钩子
  nc_cleanup_legacy_dns_top
  # ip6tables 旧阻断
  $IPT6 -S FORWARD 2>/dev/null | grep -F -- '--comment autohs-vpn' | sed 's/^-A /-D /' \
    | while IFS= read -r line; do $IPT6 $line 2>/dev/null; done
  # 旧版去掉注释的 tunshare FORWARD 兼容规则
  for ifc in wlan2 rndis0 usb0 ncm0; do
    $IPT -D FORWARD -i "$ifc" -o sb0 -j ACCEPT 2>/dev/null
    $IPT -D FORWARD -i sb0 -o "$ifc" -j ACCEPT 2>/dev/null
  done
  # 旧 VIP：nat PREROUTING/OUTPUT/POSTROUTING 的 --comment ah-vip（含重复 OUTPUT 规则）。
  # 只按 comment 匹配（不假设 -i/-d 顺序）；新链注释是 ahctl-vip，不会误伤。
  for c in PREROUTING OUTPUT POSTROUTING; do
    $IPT -t nat -S "$c" 2>/dev/null \
      | grep -E -- '--comment ah-vip( |$)' \
      | sed 's/^-A /-D /' \
      | while IFS= read -r line; do $IPT -t nat $line 2>/dev/null; done
  done
  # 旧 portfwd（无 comment，只能按旧状态文件精确删）
  nc_cleanup_legacy_portfwd
  # 旧 ip rule（新 netctl 会按期望重建）
  for p in 12500 12550 20400 20450 20500; do
    while ip rule del pref "$p" 2>/dev/null; do :; done
    while ip -6 rule del pref "$p" 2>/dev/null; do :; done
  done
  ip route flush table 2001 2>/dev/null
  nc_log "· legacy rules cleaned (autohs-vpn/tunshare/ahs-dns-fb/netmon-53/ah-vip/portfwd/old ip rules/old AHCTL_DNS_TOP)"
}

nc_flush() {
  local tbl chain line fam defs ipt
  nc_load_clients
  nc_load_diy
  nc_cleanup_legacy
  NC_HAVE_IP6=0
  $IPT6 -t filter -S FORWARD >/dev/null 2>&1 && NC_HAVE_IP6=1
  # clients.json 存在时客户端管控链也归 netctl，flush（卸载/demo）须一并撤掉；
  # 缺 clients.json 时保持旧行为：AH_PAUSE/AH_CLIENTS/AH_PORTAL 是外部 owner，不动。
  if [ "${NC_CL_FILE:-0}" = "1" ]; then
    nc_clients_prune_stale all
  fi
  # diy.json 存在时 DIY 防火墙链也归 netctl；缺 diy.json 时 AH_DIY_* 是外部 owner，不动。
  if [ "${NC_DIY_FILE:-0}" = "1" ]; then
    nc_diy_prune_stale all
  fi
  defs=$(nc_hook_defs 2>/dev/null)
  printf '%s\n' "$defs" | while IFS='|' read -r fam tbl builtin chain anchors after; do
    [ -n "$chain" ] || continue
    case "$fam" in 6) ipt="$IPT6" ;; *) ipt="$IPT" ;; esac
    while line=$($ipt -t "$tbl" -S "$builtin" 2>/dev/null | grep -F -- "-j $chain" | head -1 | sed 's/^-A //'); do
      [ -n "$line" ] || break
      $ipt -t "$tbl" -D $line 2>/dev/null || break
    done
  done
  for tbl in 4:filter 4:nat 4:mangle 6:filter; do
    fam=${tbl%%:*}; tbl=${tbl#*:}
    for chain in $(nc_chains_for "$fam" "$tbl"); do
      case "$fam" in
        6) $IPT6 -t "$tbl" -F "$chain" 2>/dev/null; $IPT6 -t "$tbl" -X "$chain" 2>/dev/null ;;
        *) $IPT -t "$tbl" -F "$chain" 2>/dev/null; $IPT -t "$tbl" -X "$chain" 2>/dev/null ;;
      esac
    done
  done
  rm -f "$AH_STATE_DIR/netctl.json"
  nc_log "· flush complete"
}

# ---------------- CLI ----------------
nc_locked() { # command args...
  local lock="$AH_STATE_DIR/netctl.lock" tries=0
  mkdir -p "$AH_STATE_DIR" 2>/dev/null
  if command -v flock >/dev/null 2>&1; then
    ( flock -n 9 || { nc_log "· reconcile lock busy, skipped"; exit 0; }; "$@" ) 9>"$lock"
    return $?
  fi
  while ! mkdir "$lock.d" 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -ge 40 ]; then rm -rf "$lock.d"; continue; fi
    sleep 0.1 2>/dev/null || sleep 1
  done
  "$@"; local rc=$?
  rmdir "$lock.d" 2>/dev/null
  return $rc
}

case "${1:-status}" in
  reconcile)
    shift
    force=0
    [ "${1:-}" = "--force" ] && force=1
    nc_locked nc_reconcile "$force"
    ;;
  plan)
    nc_desired
    ;;
  audit)
    nc_audit
    ;;
  status)
    nc_status
    ;;
  cleanup-legacy)
    nc_cleanup_legacy
    ;;
  flush)
    nc_flush
    ;;
  *)
    echo "用法: netctl.sh reconcile [--force] | plan | audit | status | cleanup-legacy | flush" >&2
    exit 2
    ;;
esac
exit $?
