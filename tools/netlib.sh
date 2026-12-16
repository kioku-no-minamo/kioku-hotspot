#!/system/bin/sh
# tools/netlib.sh —— 网络发现/配置的唯一实现（被 netctl / vpnshare / tunshare / stabilityd / netmon 共用）
#
# 背景（docs/27 §P0-5）：同一个「共享接口 / VPN 接口 / 路由表 / LAN 网段 / cell 网卡」的探测逻辑
# 原来在 6 个脚本里各抄了一份（ap_iface / usb_ifaces / share_ifaces / vs_lans …），改一处漏一处。
# 这里集中成一份；调用方只做 `MODDIR=…; . "$MODDIR/tools/netlib.sh"`。
#
# 性能：所有函数优先读 nl_refresh 一次性缓存的 NL_LINK / NL_ADDR / NL_RALL / NL_RULES（一次
# 循环只 fork 5 个 ip）。没有刷新过就懒加载一次。实现上只用 grep/awk 解析这些字符串，不再
# 每个查询都 fork 一个 ip —— 这是审计 P2「1–2 秒一圈、每圈 fork 太多」的第一步。
#
# 约定：
#   - 只用 POSIX sh + Android 自带命令；不 source config（调用方先读 config，netlib 只给默认值）。
#   - 测试可通过 NL_RT_TABLES 覆盖 rt_tables 路径；命令从 PATH 找（测试用 mockbin）。
#   - 所有函数都是只读的（不写内核、不写状态）。

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)
[ -n "${STATE_SH_LOADED:-}" ] || . "$MODDIR/tools/state.sh"
STATE_SH_LOADED=1
NL_RT_TABLES=${NL_RT_TABLES:-/data/misc/net/rt_tables}

nl_defaults() {
  : "${PHONE_ALIAS_IP:=192.168.1.1}"
  : "${VPN_SHARE_USB:=1}"
  : "${VPN_SHARE_IFACE:=}"
  : "${VPN_SHARE_DNS:=auto}"
  : "${VPN_SHARE_DNS_FALLBACK:=223.5.5.5}"
  : "${VPN_SHARE_BLOCK_V6:=1}"
  : "${VPN_SHARE_BLOCK_DOH:=0}"
  : "${VPN_SHARE_LAN_SELF:=1}"
  : "${VPN_SHARE_MSS:=1340}"
  : "${VPN_SHARE_DOH_IPS:=223.5.5.5 223.6.6.6 119.29.29.29 120.53.53.53 1.12.12.12 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 208.67.222.222 94.140.14.14 176.103.130.130}"
  : "${NETMON:=1}"
  : "${NETMON_DNS:=1}"
  : "${NETMON_DNS_PORT:=5353}"
  : "${SB_PATH_PROBE:=1}"
  : "${SB_PATH_PROBE_FAILS:=2}"
  : "${SB_PATH_CHECK:=1}"
  : "${SB_REQUIRE_VPN:=0}"
  : "${SB_FAILOPEN_DELAY:=10}"
  : "${DNS_FALLBACK_PORT:=5354}"
  case "${VPN_SHARE_DNS_FALLBACK:-}" in
    ''|*[!0-9.]*|*.*.*.*.*) VPN_SHARE_DNS_FALLBACK=223.5.5.5 ;;
  esac
}

# ---------------- 一次性快照（缓存） ----------------
nl_refresh() {
  NL_LINK=$(ip link 2>/dev/null)
  NL_ADDR=$(ip -4 addr show 2>/dev/null)
  NL_RALL=$(ip -4 route show table all 2>/dev/null)
  NL_RULES=$(ip -4 rule show 2>/dev/null)
  NL_LOADED=1
  return 0
}
nl_ensure() { [ "${NL_LOADED:-0}" = "1" ] || nl_refresh; }

# 地址：输出 `iface|ip|prefix`（兼容真实 ip 的多行块与测试的一行式）
nl_addr_rows() {
  nl_ensure
  printf '%s\n' "$NL_ADDR" | awk '
    /^[0-9]+: [^:]+:/ {
      ifc = $2; sub(/:$/, "", ifc)
      next
    }
    /^[ \t]*inet / {
      b = ifc
      for (i = 1; i <= NF; i++) if ($i == "dev") b = $(i + 1)
      ip = $2; sub(/\/.*/, "", ip); pfx = $2; sub(/^[^\/]*\//, "", pfx)
      if (b != "" && ip != "") print b "|" ip "|" pfx
    }'
}

# ---------------- 接口 ----------------
nl_ap_iface() {
  nl_ensure
  printf '%s\n' "$NL_LINK" \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}
# USB 共享网卡：UP 且拿到 IPv4
nl_usb_ifaces() {
  local i
  nl_ensure
  for i in $(printf '%s\n' "$NL_LINK" \
      | grep -E '^[0-9]+: (rndis[0-9]*|usb[0-9]+|ncm[0-9]+): <[^>]*UP' \
      | cut -d: -f2 | tr -d ' '); do
    [ -n "$i" ] || continue
    case "$(nl_addr_rows)" in *"$i|"*) echo "$i" ;; esac
  done
}
# 客户端入口接口：AP + USB（VPN_SHARE_USB=1 时）
nl_share_ifaces() {
  local list="" i
  i=$(nl_ap_iface); [ -n "$i" ] && list="$i"
  if [ "${VPN_SHARE_USB:-1}" = "1" ]; then
    for i in $(nl_usb_ifaces); do
      case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
    done
  fi
  echo $list
}
# 没有 AP 时的 DNS 代理监听接口：优先 AP，其次第一个有 IPv4 的 USB
nl_dns_iface() {
  local i
  i=$(nl_ap_iface); [ -n "$i" ] && { echo "$i"; return 0; }
  for i in $(nl_usb_ifaces); do echo "$i"; return 0; done
  return 1
}
nl_iface_up() {
  nl_ensure
  printf '%s\n' "$NL_LINK" | grep -qE "^[0-9]+: $1(@[^:]*)?: "
}

# ---------------- VPN / 路由表 ----------------
# 隧道接口：VPN_SHARE_IFACE > vpn.json 记录 > 路由表里的 tun/wg/ppp/tap
nl_tun_iface() {
  local t=""
  nl_ensure
  if [ -n "${VPN_SHARE_IFACE:-}" ]; then
    nl_iface_up "$VPN_SHARE_IFACE" && echo "$VPN_SHARE_IFACE"
    return 0
  fi
  [ -f "$AH_STATE_DIR/vpn.json" ] && t=$(state_get "$AH_STATE_DIR/vpn.json" tun 2>/dev/null)
  t=$(printf '%s' "$t" | tr -d ' \r')
  if [ -n "$t" ] && nl_iface_up "$t"; then echo "$t"; return 0; fi
  # 路由表里的隧道接口：default 路由，或 Astrill 这类"拆分默认路由"（0.0.0.0/1 + 128.0.0.0/2 + 192.0.0.0/3 …）。
  # 旧实现只认 128.0.0.0/1，Astrill 重连后路由变成 /2、/3 就整个找不到 tun0（2026-12-17 实测：
  # 新栈 vpnshare 报 tun=? / stabilityd VPN=absent，6 分钟后回滚）。这里覆盖所有拆分写法。
  t=$(printf '%s\n' "$NL_RALL" | awk '
    function ok(n) { return n ~ /^(tun|wg|ppp|tap)[0-9a-zA-Z_]*$/ }
    $2 == "dev" && $4 == "table" && ok($3) {
      if ($1 == "default" && !dflt) dflt = $3
      if ($1 == "0.0.0.0/1" || $1 == "0.0.0.0/0") lo[$3] = 1
      if ($1 ~ /^(128\.0\.0\.0\/(1|2)|192\.0\.0\.0\/3|128\.0\.0\.0\/1)$/) hi[$3] = 1
      if (!($3 in seen)) { seen[$3] = 1; order[++n] = $3 }
    }
    END {
      if (dflt) { print dflt; exit }
      for (i = 1; i <= n; i++) if (lo[order[i]] && hi[order[i]]) { print order[i]; exit }
    }')
  if [ -n "$t" ]; then echo "$t"; return 0; fi
  # 再退一步：root 的默认出口本身就是隧道接口（最权威；不依赖路由形状）。
  t=$(ip route get 1.1.1.1 uid 0 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i+1); exit } }')
  case "$t" in
    tun*|wg*|ppp*|tap*) echo "$t"; return 0 ;;
  esac
  return 0
}
# VPN 接口的默认路由表（default 或拆分默认路由；Astrill 重连会换表名）
nl_tun_table() {
  nl_ensure
  printf '%s\n' "$NL_RALL" | awk -v t="$1" '
    $3 == t && $4 == "table" {
      tb = $5
      if ($1 == "default") { print $5; done = 1; exit }
      if ($1 == "0.0.0.0/1" || $1 == "0.0.0.0/0") l = 1
      if ($1 ~ /^(128\.0\.0\.0\/(1|2)|192\.0\.0\.0\/3)$/) h = 1
    }
    END {
      if (done) exit
      if (l && h && tb != "") { print tb; exit }
      if (tb != "") print tb
    }'
}
# 表名 → 表号（ip rule add 必须用数字；VPN 重连时表号会变）
nl_tblid() {
  local n="$1" id
  case "$n" in ''|*[!0-9]*) ;; *) echo "$n"; return 0 ;; esac
  if [ -r "$NL_RT_TABLES" ]; then
    id=$(awk -v n="$n" '$2 == n { print $1; exit }' "$NL_RT_TABLES" 2>/dev/null)
    [ -n "$id" ] && { echo "$id"; return 0; }
  fi
  return 1
}
# 非隧道默认路由表（蜂窝/上行）：tunshare 接管时 20500 指向它做直连兜底
nl_direct_tbl() {
  nl_ensure
  printf '%s\n' "$NL_RALL" | awk '
    $1 == "default" {
      dev = ""; tbl = ""
      for (i = 1; i <= NF; i++) {
        if ($i == "dev") dev = $(i+1)
        if ($i == "table") tbl = $(i+1)
      }
      if (dev ~ /^(rmnet|ccmni|wwan|pdp|seth)/ && tbl != "" && tbl !~ /^(tun|wg|ppp|tap)/) {
        print tbl; exit
      }
    }'
}
# 蜂窝网卡：有 IPv4、且默认路由在它自己的表里
nl_cell_iface() {
  nl_ensure
  printf '%s\n' "$NL_RALL" | awk '
    $1 == "default" {
      dev = ""; tbl = ""
      for (i = 1; i <= NF; i++) {
        if ($i == "dev") dev = $(i+1)
        if ($i == "table") tbl = $(i+1)
      }
      if (dev ~ /^(rmnet|ccmni|wwan|pdp|seth)/ && (tbl == dev || tbl ~ /^(rmnet|ccmni|wwan|pdp|seth)/)) {
        print dev; found = 1; exit
      }
    }
    END { if (!found) exit 1 }' 2>/dev/null || :
}

# ---------------- LAN 网段 ----------------
# 热点接口上的全部局域网网段（互访/网关访问要绕过隧道）。
# /32 主机地址不算 LAN：vipmap 会临时 add/del 192.168.1.2/32，进 lans 会触发误重下发。
nl_lans() {
  local ifc="$1"
  nl_ensure
  {
    # connected 路由（任意表里 proto kernel 的网段）
    printf '%s\n' "$NL_RALL" | awk -v d="$ifc" '
      $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ && $0 ~ /proto kernel/ {
        for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) == d) { print $1; break }
      }'
    # 接口地址（/32 跳过；按真实 prefix 算网络地址，不假设 /24）
    nl_addr_rows | awk -F'|' -v d="$ifc" '
      function netof(ip, pfx,   o, v, blk, base) {
        split(ip, o, ".")
        v = o[1] * 16777216 + o[2] * 65536 + o[3] * 256 + o[4]
        if (pfx >= 32) return ""
        blk = 1
        for (i = 0; i < 32 - pfx; i++) blk = blk * 2
        base = int(v / blk) * blk
        return int(base / 16777216) "." int((base % 16777216) / 65536) "." int((base % 65536) / 256) "." (base % 256)
      }
      $1 == d && $3 != "32" && $3 != "" {
        n = netof($2, $3)
        if (n != "") print n "/" $3
      }'
  } | sort -u
}
# 网段集合规范形式：sort -u 去重 + 单空格 + 无尾空格（apply/ensure 必须都走这里）
nl_lans_norm() { printf '%s\n' $1 | sort -u | tr '\n' ' ' | sed 's/ *$//'; }
# 所有共享接口的 LAN 网段集合（规范化）
nl_all_lans() {
  local i nets=""
  for i in $(nl_share_ifaces); do
    for n in $(nl_lans "$i"); do nets="$nets $n"; done
  done
  nl_lans_norm "$nets"
}

# 热点接口上代理要绑的地址：优先固定别名，其次首地址
nl_proxy_addr() {
  local ifc="$1" want="${PHONE_ALIAS_IP:-192.168.1.1}" a addrs
  nl_ensure
  addrs=$(nl_addr_rows | awk -F'|' -v d="$ifc" '$1 == d { print $2 }')
  for a in $addrs; do [ "$a" = "$want" ] && { echo "$a"; return 0; }; done
  echo "$addrs" | head -1
}
nl_alias_up() {
  nl_ensure
  printf '%s\n' "$NL_ADDR" | grep -qE "inet ${PHONE_ALIAS_IP:-192.168.1.1}/"
}

# ---------------- 进程 / 客户端 ----------------
nl_pid_alive() {
  local p="$1" sig="${2:-}"
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  [ -z "$sig" ] && return 0
  case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *"$sig"*) true;; *) false;; esac
}
# 客户端源地址：优先取邻居表里真实在线的客户端（用于「客户端视角」路由探测）
nl_client_src() {
  local ifc="$1" ip4 w
  ip4=$(ip neigh show dev "$ifc" 2>/dev/null | awk '
    $1 ~ /^[0-9.]+$/ && $0 ~ /lladdr/ { print $1; exit }')
  [ -n "$ip4" ] && { echo "$ip4"; return 0; }
  # 没有邻居时退回到"网段里一个非本机地址"（.100）
  w=$(nl_addr_rows | awk -F'|' -v d="$ifc" 'function n(ip,p, o,v,b) { split(ip,o,"."); v=o[1]*16777216+o[2]*65536+o[3]*256+o[4]; b=1; for(i=0;i<32-p;i++) b*=2; return int(v/b)*b }
    $1 == d && $3 != "32" && $3 != "" { b=n($2,$3); print int(b/16777216) "." int((b%16777216)/65536) "." int((b%65536)/256) ".100"; exit }')
  [ -n "$w" ] && echo "$w"
}
# 路径自检：内核视角「从共享接口进来的包去 1.1.1.1 走哪」。
# 返回 0 = 进了 tun 或 sb0 / 无法判断；1 = 明显走错（没进隧道）。
nl_path_ok() {
  local src out
  src=$(nl_client_src "$1")
  [ -z "$src" ] && return 0
  out=$(ip route get 1.1.1.1 from "$src" iif "$1" 2>&1) || return 0
  case "$out" in *"dev $2"*|*"dev sb0"*) return 0 ;; esac
  return 1
}
nl_path_ok_all() {
  local i
  for i in $1; do nl_path_ok "$i" "$2" || return 1; done
  return 0
}

# ---------------- 配置指纹（触发重下发的输入集合）----------------
nl_cfgfp() {
  echo "${VPN_SHARE_DNS:-}/$(printf '%s' "${VPN_SHARE_BLOCK_V6:-}")/$(printf '%s' "${VPN_SHARE_BLOCK_DOH:-}")/$(printf '%s' "${VPN_SHARE_USB:-}")/$(printf '%s' "${VPN_SHARE_LAN_SELF:-}")/$(printf '%s' "${VPN_SHARE_MSS:-}")/$(printf '%s' "${VPN_SHARE_DOH_IPS:-}" | tr ' \t\n' ',,,' | sed 's/,,*/,/g')"
}

# ---------------- 状态读取（一次 awk 读出 netctl 需要的字段，赋到 S_* 变量）----------------
# 用法：nl_load_state   （在当前 shell 里设置 S_* 变量；缺文件时给默认值）
nl_load_state() {
  S_VPN_WANT=0; S_VPN_TUN=""; S_VPN_TABLE=""; S_VPN_TBLID=""; S_VPN_DNS=""
  S_TUN_READY=0; S_TUN_PHASE=down; S_TUN_SB_OK=0; S_TUN_TS=0; S_TUN_SB_UID=0
  S_NET_FAILOPEN=0; S_NET_DNSFO=0; S_NET_FALLBACK=223.5.5.5; S_NET_FALLBACK_ALIVE=0
  S_NET_TS=0; S_NET_VPN=unknown; S_NET_DNS_UP=0; S_NET_DNS_PROBE=unknown
  S_DNS_ALIVE=0; S_DNS_ADDR=""; S_DNS_PORT=5353; S_DNS_TS=0; S_DNS_UPSTREAM=""
  local __out __files="" __n
  for __n in vpn tun net dns; do
    [ -f "$AH_STATE_DIR/$__n.json" ] && __files="$__files $AH_STATE_DIR/$__n.json"
  done
  [ -n "$__files" ] || return 0
  # shellcheck disable=SC2086
  __out=$(awk '
    function jget(s, k,    pat, i, n, c, out) {
      pat = "\"" k "\""
      i = index(s, pat); if (i == 0) return ""
      i += length(pat); n = length(s)
      while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == ":")) i++
      if (substr(s, i, 1) == "\"") {
        i++; out = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == "\\") { i++; c = substr(s, i, 1); out = out c; i++; continue }
          if (c == "\"") break
          out = out c; i++
        }
        return out
      }
      out = ""
      while (i <= n) { c = substr(s, i, 1); if (c == "," || c == "}" || c == " " || c == "\t" || c == "\r") break; out = out c; i++ }
      return out
    }
    {
      f = FILENAME; sub(/.*\//, "", f); sub(/\.json$/, "", f)
      s[f] = s[f] $0
    }
    END {
      if ("vpn" in s) {
        print "S_VPN_WANT=" jget(s["vpn"], "want")
        print "S_VPN_TUN=" jget(s["vpn"], "tun")
        print "S_VPN_TABLE=" jget(s["vpn"], "table")
        print "S_VPN_TBLID=" jget(s["vpn"], "tblid")
        print "S_VPN_DNS=" jget(s["vpn"], "dns")
      }
      if ("tun" in s) {
        print "S_TUN_READY=" jget(s["tun"], "ready")
        print "S_TUN_PHASE=" jget(s["tun"], "phase")
        print "S_TUN_SB_OK=" jget(s["tun"], "sb_ok")
        print "S_TUN_TS=" jget(s["tun"], "ts")
        print "S_TUN_SB_UID=" jget(s["tun"], "sb_uid")
      }
      if ("net" in s) {
        print "S_NET_FAILOPEN=" jget(s["net"], "fail_open")
        print "S_NET_DNSFO=" jget(s["net"], "dns_failover")
        print "S_NET_FALLBACK=" jget(s["net"], "fallback_dns")
        print "S_NET_FALLBACK_ALIVE=" jget(s["net"], "fallback_alive")
        print "S_NET_TS=" jget(s["net"], "ts")
        print "S_NET_VPN=" jget(s["net"], "vpn")
        print "S_NET_DNS_UP=" jget(s["net"], "dns_up")
        print "S_NET_DNS_PROBE=" jget(s["net"], "dns_probe")
      }
      if ("dns" in s) {
        print "S_DNS_ALIVE=" jget(s["dns"], "proxy_alive")
        print "S_DNS_ADDR=" jget(s["dns"], "addr")
        print "S_DNS_PORT=" jget(s["dns"], "port")
        print "S_DNS_TS=" jget(s["dns"], "ts")
        print "S_DNS_UPSTREAM=" jget(s["dns"], "upstream")
      }
    }' $__files 2>/dev/null)
  # 只 eval 形如 S_KEY=安全值 的行（值只允许 token 字符），防止损坏/被写入的奇怪内容进入 eval。
  [ -n "$__out" ] && eval "$(printf '%s\n' "$__out" | awk -F= '
    /^S_[A-Z0-9_]+=/ { v = substr($0, index($0, "=") + 1); if (v ~ /^[A-Za-z0-9_.:\/ -]*$/) print $0 }')" 2>/dev/null
  return 0
}
