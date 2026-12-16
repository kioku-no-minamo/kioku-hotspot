#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 热点透明共享（内嵌 auto_hotspot）：客户端 -> sb0 -> 本机 socket -> 上游 VPN
#
# 为什么要中转：上游 VPN 的引擎按"流的归属 uid"过滤，热点转发的包没有 uid 会被丢弃。
# 所以客户端流量先进 sb0（sing-box），由 sing-box 以本机 socket 重新发起。
#
# 可配置项（config.conf，WebUI 的「热点中转」页可直接改）：
#   SB_UID=0          sing-box 运行 uid。0 = root（默认）；非 0 会用 bin/sbwrap 降权，
#                     便于在上游 VPN 的分应用列表里勾选，但要求该 uid 在其放行列表内。
#   SB_PATH_CHECK=1   每轮自检该 uid 的出口是否真的落在上游 VPN 接口上；不在就告警并
#                     暂停共享（fail-closed），避免"静默直连"。
MODDIR=$(cd "$(dirname "$0")" && pwd)
CONF="$MODDIR/conf/singbox.json"          # 基础配置（无分流时原样使用）
TPLCONF="$MODDIR/conf/singbox.template.json"  # 有分流时用来生成运行配置
RULES_TSV="$MODDIR/rules.tsv"             # 用户分流规则（WebUI 维护）
RULES_SH="$MODDIR/tools/rules.sh"         # 把 rules.tsv 渲染成 sing-box 规则
RUNCONF=/data/local/tmp/tunshare/singbox.json
BIN="$MODDIR/bin/sing-box"
WRAP="$MODDIR/bin/sbwrap"
BAK=/data/adb/tunshare.bak
LOG=/data/local/tmp/tunshare.log
PIDF=/data/local/tmp/tunshare.pid
LOCKDIR=/data/local/tmp/tunshare.lock.d
STAGE=/data/local/tmp/tunshare
IFACES=""
ALIAS=""
TABLE=2001
PREF=20450
SB_UID=0
SB_PATH_CHECK=1
SB_PATH_PROBE=1
FORCE_ROOT=0
VIF=""
DNS_FALLBACK=223.5.5.5
PREF_DNS_FALLBACK=12550
FAILOPEN=/data/local/tmp/tunshare.failopen
HEALTH=/data/local/tmp/vpn.health
PROBE_TS=0
PROBE_OK=1
PROBE_FAILS=0
PROBE_WHY=""
SPLIT_DIRECT=""
SPLIT_CELL_IFACE=""
CELL_WARNED=0
LAST_SPLIT=""
SPLIT_CN_LIST=1
CN_LIST_FILE="$MODDIR/conf/cn-domains.txt"
SPLIT_JSON=""
SPLIT_COUNT=0
SPLIT_SIG=""
CN_DB_WARNED=0

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# ---- 单实例守卫 ----
# 原子目录锁；PID 文件跨重启可能被复用，不能只靠它。
tunshare_proc_running() {
  local d p
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" = "$$" ] && continue
    case "$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/tunshare.sh'*) true;; *) false;; esac && return 0
  done
  return 1
}
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  sleep 1
  old=$(cat "$PIDF" 2>/dev/null)
  if tunshare_proc_running || { [ -n "$old" ] && case "$(cat "/proc/$old/cmdline" 2>/dev/null | tr '\0' ' ')" in *"tunshare"*) true;; *) false;; esac; }; then
    exit 0
  fi
  rm -rf "$LOCKDIR"
  mkdir "$LOCKDIR" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$PIDF.$$" 2>/dev/null && mv -f "$PIDF.$$" "$PIDF" 2>/dev/null
trap '[ "$(cat "$PIDF" 2>/dev/null)" = "$$" ] && { rm -f "$PIDF"; rmdir "$LOCKDIR" 2>/dev/null; }' EXIT
trap 'exit 0' INT TERM

# ---- 读配置（每轮重读，WebUI 改完最多 10 秒生效）----
load_cfg() {
  # 先恢复默认值：WebUI 删除某个键后，不能继续沿用上一轮全局变量里的旧值。
  SB_UID_RAW=0
  SB_UID=0
  SB_COMPANION_PKG=com.m.autohotspot
  CN_LIST_FILE="$MODDIR/conf/cn-domains.txt"
  SB_PATH_CHECK=1
  SB_PATH_PROBE=1
  SB_REQUIRE_VPN=0
  VPN_SHARE_IFACE=""
  VPN_SHARE_USB=1
  SPLIT_DIRECT=""
  SPLIT_CELL_IFACE=""
  SPLIT_CN_LIST=1
  ALIAS=192.168.1.1
  DNS_FALLBACK=223.5.5.5
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  # SB_UID 三种写法：0 = root；companion = 自动取模块自带 App 的 uid；其它数字直接用
  SB_COMPANION_PKG=${SB_COMPANION_PKG:-com.m.autohotspot}
  SB_UID_RAW=${SB_UID:-0}
  case "$SB_UID_RAW" in
    0|companion) : ;;
    ''|*[!0-9]*) SB_UID_RAW=0 ;;
    *) [ "$SB_UID_RAW" -gt 99999 ] 2>/dev/null && SB_UID_RAW=0 ;;
  esac
  SB_UID=$(resolve_uid "$SB_UID_RAW")
  [ "$FORCE_ROOT" = "1" ] && SB_UID=0
  SB_PATH_CHECK=${SB_PATH_CHECK:-1}
  SB_PATH_PROBE=${SB_PATH_PROBE:-1}
  SB_REQUIRE_VPN=${SB_REQUIRE_VPN:-0}
  DNS_FALLBACK=${VPN_SHARE_DNS_FALLBACK:-223.5.5.5}
  case "$DNS_FALLBACK" in
    ''|*[!0-9.]*|*.*.*.*.*) DNS_FALLBACK=223.5.5.5 ;;
  esac
  ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
  # 空 = 自动：优先 vpnshare 记录的隧道，其次路由表里的 tun/wg/ppp/tap。
  if [ -n "${VPN_SHARE_IFACE:-}" ]; then
    VIF=$VPN_SHARE_IFACE
  else
    VIF=$(cut -d'|' -f2 /data/local/tmp/auto_hotspot.vpn 2>/dev/null | tr -d ' \r')
    [ -n "$VIF" ] || VIF=$(ip route show table all 2>/dev/null \
      | awk '$1 == "default" { for (i = 1; i <= NF; i++) if ($i == "dev" && $(i+1) ~ /^(tun|wg|ppp|tap)[0-9]*$/) { print $(i+1); exit } }')
  fi
  VIF=$(printf '%s' "$VIF" | tr -d ' \r')
  SPLIT_DIRECT=${SPLIT_DIRECT:-}
  SPLIT_CELL_IFACE=${SPLIT_CELL_IFACE:-}
  SPLIT_CN_LIST=${SPLIT_CN_LIST:-1}
  CN_LIST_FILE=${SPLIT_CN_LIST_FILE:-$MODDIR/conf/cn-domains.txt}
  build_split_cache
}

# 把手动 SPLIT_DIRECT + 内置 conf/cn-domains.txt 合并成 sing-box 用的
# JSON 后缀数组。只在配置或库文件变化时重算，避免每 2 秒跑一遍 sed/sort。
build_split_cache() {
  local sig d list db
  sig="$SPLIT_DIRECT|$SPLIT_CN_LIST|$(stat -c '%Y:%s' "$CN_LIST_FILE" 2>/dev/null)"
  [ "$sig" = "$SPLIT_SIG" ] && return 0
  SPLIT_SIG=$sig

  list=""
  for d in $(printf '%s' "$SPLIT_DIRECT" | tr ',' ' '); do
    d=$(printf '%s' "$d" | tr -d '\r' | tr 'A-Z' 'a-z' | sed 's/^\*\.//; s/^\.//')
    [ -n "$d" ] && list="${list}${d}
"
  done

  if [ "$SPLIT_CN_LIST" = "1" ]; then
    if [ -f "$CN_LIST_FILE" ]; then
      db=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e 's/^\*\.//' -e 's/^\.//' "$CN_LIST_FILE" 2>/dev/null \
        | tr 'A-Z' 'a-z' | grep -v '^$')
      [ -n "$db" ] && list="${list}${db}
"
      CN_DB_WARNED=0
    elif [ "$CN_DB_WARNED" = 0 ]; then
      log "! SPLIT_CN_LIST=1 but $CN_LIST_FILE not found; using SPLIT_DIRECT only"
      CN_DB_WARNED=1
    fi
  fi

  list=$(printf '%s' "$list" | grep -E '^[a-z0-9._-]+$' | grep -vE '^\.|\.\.|\.$' | sort -u)
  SPLIT_COUNT=0
  SPLIT_JSON=""
  if [ -n "$list" ]; then
    SPLIT_COUNT=$(printf '%s\n' "$list" | grep -c .)
    SPLIT_JSON=$(printf '%s\n' "$list" | awk 'BEGIN { sep="" } { printf "%s\"%s\"", sep, $0; sep="," }')
  fi
}

# companion = 模块自带 App 的 uid。重装/恢复出厂后 uid 会变，所以每次现查并缓存。
CUID=""
resolve_uid() {
  local now
  case "$1" in
    companion)
      now=$(date +%s)
      if [ -z "$CUID" ] || [ "$CUID_PKG" != "$SB_COMPANION_PKG" ] \
         || [ $((now - CUID_TS)) -ge 300 ]; then
        CUID=$(pm list packages -U 2>/dev/null | sed -n "s|^package:${SB_COMPANION_PKG} uid:\([0-9]*\)$|\1|p" | head -1)
        case "$CUID" in ''|*[!0-9]*) CUID="" ;; esac
        CUID_TS=$now
        CUID_PKG=$SB_COMPANION_PKG
        if [ -n "$CUID" ]; then
          log "companion app ($SB_COMPANION_PKG) uid = $CUID"
        else
          log "! companion app ($SB_COMPANION_PKG) uid not found; falling back to root"
        fi
      fi
      echo "${CUID:-0}" ;;
    *) echo "$1" ;;
  esac
}

# ---- 开机钩子（service.sh 的 exec 之前插入）----
hook_service() {
  S="$MODDIR/service.sh"
  [ -f "$S" ] || return 0
  grep -q "tunshare-hook" "$S" 2>/dev/null && return 0
  line='[ -x "$MODDIR/tunshare.sh" ] && setsid "$MODDIR/tunshare.sh" >/dev/null 2>&1 &  # tunshare-hook'
  awk -v L="$line" '/tunshare-hook/{next} /^exec .*daemon\.sh/ && !d {print L; d=1} {print}' "$S" > "$S.new" 2>/dev/null \
    && mv -f "$S.new" "$S" && chmod 755 "$S" && log "service.sh start hook written"
}

# ---- 自愈：模块目录被升级覆盖后从备份恢复 ----
heal() {
  [ -d "$MODDIR/bin" ]  || mkdir -p "$MODDIR/bin"  2>/dev/null
  [ -d "$MODDIR/conf" ] || mkdir -p "$MODDIR/conf" 2>/dev/null
  # 备份目录可能不存在（老版本升级上来、或手工删过）：先用当前文件补一份，
  # 否则下面的“从备份恢复”永远没东西可恢复。
  [ -d "$BAK" ] || mkdir -p "$BAK" 2>/dev/null
  for _pair in "bin/sing-box:sing-box" "bin/sbwrap:sbwrap" \
               "conf/singbox.json:singbox.json" "tunshare.sh:tunshare.sh"; do
    _rel=${_pair%%:*}; _name=${_pair##*:}
    [ -e "$BAK/$_name" ] && continue
    [ -e "$MODDIR/$_rel" ] || continue
    ln -f "$MODDIR/$_rel" "$BAK/$_name" 2>/dev/null || cp -f "$MODDIR/$_rel" "$BAK/$_name" 2>/dev/null
  done
  [ -e "$BAK/service.sh.orig" ] || cp -f "$MODDIR/service.sh" "$BAK/service.sh.orig" 2>/dev/null
  if [ ! -s "$BIN" ]; then
    ln -f "$BAK/sing-box" "$BIN" 2>/dev/null || cp -f "$BAK/sing-box" "$BIN" 2>/dev/null && {
      chmod 755 "$BIN"; log "sing-box binary restored"; }
  fi
  [ -s "$WRAP" ] || { ln -f "$BAK/sbwrap" "$WRAP" 2>/dev/null || cp -f "$BAK/sbwrap" "$WRAP" 2>/dev/null; chmod 755 "$WRAP" 2>/dev/null; }
  [ -s "$CONF" ] || cp -f "$BAK/singbox.json" "$CONF" 2>/dev/null
  [ -s "$MODDIR/tunshare.sh" ] || { cp -f "$BAK/tunshare.sh" "$MODDIR/tunshare.sh" 2>/dev/null; chmod 755 "$MODDIR/tunshare.sh"; log "script restored"; }
  hook_service
}

# 共享接口：Wi-Fi 热点 + USB 网络共享（与 vpnshare 的检测规则一致）
# 用 IFF_UP 标志判断，不看 operstate：Android 的 rndis0 常见是 state UNKNOWN。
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
  local list="" i a
  a=$(ap_iface); [ -n "$a" ] && list="$a"
  if [ "${VPN_SHARE_USB:-1}" = "1" ]; then
    for i in $(usb_ifaces); do
      case " $list " in *" $i "*) ;; *) list="$list $i" ;; esac
    done
  fi
  echo $list
}
# 只要还有任一共享接口（哪怕热点关了、只剩 USB）就继续中转。
# 以前要求热点别名存在，AP 一消失就把 USB 也一起停掉了。
share_up() {
  [ -n "$IFACES" ]
}

sb_up()      { [ -n "$(sb_pid)" ]; }
# 只认本模块启动的 sing-box；用户自己跑的 sing-box 不能让 relay 误判为已启动，
# 也不能在配置变更时被 killall 误杀。
sb_pid() {
  local p cmd
  for p in $(pidof sing-box 2>/dev/null); do
    cmd=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
    case "$cmd" in
      *"$BIN run"*|*"$STAGE/sing-box run"*|*"$STAGE/sbwrap"*) echo "$p"; return 0 ;;
    esac
  done
  return 1
}
cur_uid()    { cat "$STAGE/sb.uid" 2>/dev/null || echo 0; }

# 当前蜂窝网卡：优先找「有 IPv4 且自己的路由表里有 default」的 rmnet/ccmni。
# 表名通常和接口同名（Android netd 的 rt_tables）；找不到就退回默认路由里的 dev。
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

# 把 conf/singbox.template.json 渲染成运行配置：
#   SPLIT_DIRECT 非空 + 找到蜂窝网卡 → 加 cn 出口（bind_interface=蜂窝）+ 域名规则
#   否则原样使用 conf/singbox.json（全部走 final=vpn）
# 返回 0 表示配置变了（调用方需要重启 sing-box）。
build_conf() {
  local cell outbounds rules tmp src user
  mkdir -p "$STAGE" 2>/dev/null
  chmod 755 "$STAGE" 2>/dev/null
  tmp="$STAGE/.singbox.json.new"
  cell=${SPLIT_CELL_IFACE:-$(cell_iface)}
  # 用户分流规则（WebUI 里按连接模板创建的）。没有蜂窝网卡时 direct 规则无法表达，
  # rules.sh 会跳过它们并把其余规则照常渲染。
  user=""
  if [ -f "$RULES_TSV" ] && [ -f "$RULES_SH" ]; then
    user=$(sh "$RULES_SH" json "$cell" 2>/dev/null)
  fi
  # 只要「有分流后缀」或「有用户规则」就走模板渲染；否则保持原来的静态配置不动。
  if [ -f "$TPLCONF" ] && { [ -n "$user" ] || { [ -n "$SPLIT_JSON" ] && [ -n "$cell" ]; }; }; then
    outbounds='{"type":"direct","tag":"vpn"}'
    [ -n "$cell" ] && outbounds="$outbounds"',{"type":"direct","tag":"cn","bind_interface":"'"$cell"'"}'
    rules='{"action":"sniff"}'
    [ -n "$user" ] && rules="$rules,$user"
    [ -n "$SPLIT_JSON" ] && [ -n "$cell" ] && rules="$rules"',{"domain_suffix":['"$SPLIT_JSON"'],"outbound":"cn"}'
    sed -e "s|__OUTBOUNDS__|$outbounds|" -e "s|__RULES__|$rules|" "$TPLCONF" > "$tmp" 2>/dev/null || return 1
    if [ -n "$SPLIT_JSON" ] && [ "$SPLIT_JSON" != "$LAST_SPLIT" ]; then
      src="SPLIT_DIRECT"
      [ "$SPLIT_CN_LIST" = "1" ] && src="内置库 + SPLIT_DIRECT"
      log "direct domains: ${SPLIT_COUNT} suffixes ($src) → $cell"
      LAST_SPLIT=$SPLIT_JSON
    fi
  else
    cp -f "$CONF" "$tmp" 2>/dev/null || return 1
    if [ -n "$LAST_SPLIT" ]; then
      log "direct domains off (SPLIT_DIRECT/built-in list empty, or no cellular iface)"
      LAST_SPLIT=""
    fi
    if [ "$SPLIT_COUNT" -gt 0 ] && [ "$CELL_WARNED" = 0 ]; then
      log "! ${SPLIT_COUNT} direct suffixes configured but no cellular iface; direct domains off for now"
      CELL_WARNED=1
    fi
  fi
  if cmp -s "$tmp" "$RUNCONF" 2>/dev/null; then rm -f "$tmp"; return 1; fi
  mv -f "$tmp" "$RUNCONF" && chmod 644 "$RUNCONF" 2>/dev/null
  return 0
}

# 降权运行需要一份目标 uid 能读到的副本：/data/adb 是 root 专属，进不去
stage_for_uid() {
  mkdir -p "$STAGE" 2>/dev/null || return 1
  chmod 755 "$STAGE" 2>/dev/null
  # /data/adb 与 /data/local/tmp 常是不同挂载点，硬链接会失败；83 MB 不能每次重启都拷，
  # 所以用「大小+mtime」做签名，源没变就复用已有副本。
  sig=$(ls -l "$BIN" 2>/dev/null | awk '{print $5"_"$6"_"$7"_"$8}')
  if [ -x "$STAGE/sing-box" ] && [ "$(cat "$STAGE/.sig" 2>/dev/null)" = "$sig" ]; then
    :
  else
    cp -f "$BIN" "$STAGE/sing-box" 2>/dev/null || return 1
    echo "$sig" > "$STAGE/.sig" 2>/dev/null
  fi
  cp -f "$WRAP" "$STAGE/sbwrap" 2>/dev/null || return 1
  [ -s "$RUNCONF" ] || cp -f "$CONF" "$RUNCONF" 2>/dev/null
  chmod 755 "$STAGE/sing-box" "$STAGE/sbwrap"
  [ -f "$RUNCONF" ] && chmod 644 "$RUNCONF"
  : > /data/local/tmp/singbox.log 2>/dev/null; chmod 666 /data/local/tmp/singbox.log 2>/dev/null
  return 0
}

start_sb() {
  sb_up && return 0
  if [ "$SB_UID" != 0 ]; then
    [ -x "$WRAP" ] || { log "! bin/sbwrap missing; falling back to root"; SB_UID=0; }
  fi
  if [ "$SB_UID" != 0 ]; then
    if ! stage_for_uid; then log "! failed to stage for the run uid; falling back to root"; SB_UID=0; fi
  fi
  if [ "$SB_UID" != 0 ]; then
    setsid "$STAGE/sbwrap" "$SB_UID" "$STAGE/sing-box" run -c "$RUNCONF" >/dev/null 2>&1 &
  else
    setsid "$BIN" run -c "$RUNCONF" >/dev/null 2>&1 &
  fi
  echo "$SB_UID" > "$STAGE/sb.uid" 2>/dev/null
  local i=0
  while [ $i -lt 15 ]; do
    sleep 1; i=$((i+1))
    ip link show sb0 >/dev/null 2>&1 && sb_up && { log "sing-box started (uid $SB_UID, pid $(sb_pid))"; return 0; }
  done
  log "sing-box failed to start (uid $SB_UID)"
  return 1
}

apply_rules() {
  [ -n "$IFACES" ] || return 1
  ip link show sb0 >/dev/null 2>&1 || return 1
  ip route replace table $TABLE 0.0.0.0/1   dev sb0 2>/dev/null
  ip route replace table $TABLE 128.0.0.0/1 dev sb0 2>/dev/null
  local i
  for i in $IFACES; do
case "$(ip rule 2>/dev/null)" in *"iif $i lookup $TABLE"*) true;; *) false;; esac \
      || { ip rule add pref $PREF from all iif "$i" lookup $TABLE; log "ip rule $PREF installed (iif $i)"; }
    iptables -w 5 -C FORWARD -i "$i" -o sb0 -m comment --comment tunshare -j ACCEPT 2>/dev/null \
      || iptables -w 5 -I FORWARD 1 -i "$i" -o sb0 -m comment --comment tunshare -j ACCEPT
    iptables -w 5 -C FORWARD -i sb0 -o "$i" -m comment --comment tunshare -j ACCEPT 2>/dev/null \
      || iptables -w 5 -I FORWARD 1 -i sb0 -o "$i" -m comment --comment tunshare -j ACCEPT
    # 客户端 → sb0 的 SYN 必须压 MSS：sb0 MTU 1340，客户端按 1500 发的
    # 大 TLS 包会被丢，表现为 TCP 443 能连、TLS 卡死。
    iptables -w 5 -t mangle -C FORWARD -i "$i" -o sb0 -p tcp \
      --tcp-flags SYN,RST SYN -m comment --comment tunshare -j TCPMSS --set-mss 1300 2>/dev/null \
      || iptables -w 5 -t mangle -I FORWARD 1 -i "$i" -o sb0 -p tcp \
        --tcp-flags SYN,RST SYN -m comment --comment tunshare -j TCPMSS --set-mss 1300 2>/dev/null
  done
  return 0
}

clear_rules() {
  local had=0 line i
case "$(ip rule 2>/dev/null)" in *"$PREF:"*) true;; *) false;; esac && had=1
  while ip rule del pref $PREF 2>/dev/null; do :; done
  [ "$had" = 1 ] && log "ip rule $PREF removed"
  ip route flush table $TABLE 2>/dev/null
  # 按注释清，接口名变了/USB 拔了也能收干净
  iptables -w 5 -S FORWARD 2>/dev/null | grep -F -- "--comment tunshare" | sed 's/^-A /-D /' \
    | while read -r line; do iptables -w 5 $line 2>/dev/null; done
  iptables -w 5 -t mangle -S FORWARD 2>/dev/null | grep -F -- "--comment tunshare" | sed 's/^-A /-D /' \
    | while read -r line; do iptables -w 5 -t mangle $line 2>/dev/null; done
  # 兼容 1.45 及以前的无注释规则（只在升级/接口变化时命中，失败无所谓）
  for i in $IFACES wlan2 rndis0 usb0 ncm0; do
    [ -n "$i" ] || continue
    iptables -w 5 -D FORWARD -i "$i" -o sb0 -j ACCEPT 2>/dev/null
    iptables -w 5 -D FORWARD -i sb0 -o "$i" -j ACCEPT 2>/dev/null
  done
}

set_failopen() {
  local cell
  [ -f "$FAILOPEN" ] && return 0
  cell=$(cell_iface)
  if [ -n "$cell" ] && case "$(ip route show table "$cell" 2>/dev/null)" in *"default"*) true;; *) false;; esac; then
    ip rule del pref $PREF_DNS_FALLBACK 2>/dev/null
    if ip rule add pref $PREF_DNS_FALLBACK to "$DNS_FALLBACK" lookup "$cell" 2>/dev/null; then
      printf 'dns=%s cell=%s\n' "$DNS_FALLBACK" "$cell" > "$FAILOPEN.$$" 2>/dev/null && mv -f "$FAILOPEN.$$" "$FAILOPEN" 2>/dev/null
      log "⚠ VPN data plane unhealthy: DNS fallback $DNS_FALLBACK via $cell (pref $PREF_DNS_FALLBACK)"
      FAILOPEN_WARNED=0
      return 0
    fi
  fi
  [ "${FAILOPEN_WARNED:-0}" = "1" ] || {
    log "! VPN unhealthy but no usable cellular table; DNS fallback not enabled"
    FAILOPEN_WARNED=1
  }
  return 1
}

clear_failopen() {
  [ -f "$FAILOPEN" ] || return 0
  # 12550 现在由 stabilityd 常驻维护，供 5354 备用 DNS 实例使用；这里只撤标记，
  # 不删规则，避免把备用 DNS 的蜂窝出口一起拆掉。
  rm -f "$FAILOPEN"
  FAILOPEN_WARNED=0
  log "VPN data plane recovered: fail-open marker cleared"
}

# 真实数据面探测：只验路由不够，Astrill 这类隧道可能“tun0 在、包全丢”。
# 连续两次失败才判死，避免一次抖动就切直连。
vpn_probe() {
  local now code url why
  [ "${SB_PATH_PROBE:-1}" = "1" ] || { PROBE_OK=1; return 0; }
  command -v curl >/dev/null 2>&1 || { PROBE_OK=1; return 0; }
  now=$(date +%s)
  if [ $((now - PROBE_TS)) -lt 20 ]; then
    [ "$PROBE_OK" = "1" ]
    return $?
  fi
  PROBE_TS=$now
  code=""
  why=""
  for url in "https://www.gstatic.com/generate_204" "https://ipinfo.io/"; do
    code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null)
    why="$why ${url##*/}=${code:-timeout}"
    case "$code" in
      2??|3??|401|403|404) PROBE_OK=1; PROBE_FAILS=0; PROBE_WHY=""; return 0 ;;
    esac
  done
  PROBE_FAILS=$((PROBE_FAILS + 1))
  PROBE_WHY="probe failed:$why"
  [ "$PROBE_FAILS" -ge 2 ] && PROBE_OK=0
  [ "$PROBE_OK" = "1" ]
}

# 出口自检：该 uid 的默认路由是否真的落在上游 VPN 接口上
#   返回 0 = 正常；返回 1 = 需要暂停共享，原因写在 PAUSE_WHY
path_gate() {
  PAUSE_WHY=""
  if [ "${SB_PATH_CHECK:-1}" != "1" ]; then
    clear_failopen
    return 0
  fi
  if [ -z "$VIF" ] || ! ip link show "$VIF" >/dev/null 2>&1; then
    set_failopen
    if [ "${SB_REQUIRE_VPN:-0}" = 1 ]; then
      PAUSE_WHY="上游 VPN $VIF 未连接（SB_REQUIRE_VPN=1，宁可断网也不静默直连）"
      return 1
    fi
    # 2026-12-16：以前这里 return 0，主循环继续 apply_rules → 20450 还挂着，
    # 客户端仍被塞进 sb0 → sing-box → 已经不在的隧道（实测断网 30+ 秒）。
    # 现在一律先 pause（撤 20450），客户端掉到 20500 直连兜底，VPN 回来再恢复。
    PAUSE_WHY="上游 VPN $VIF 未连接（absent）→ 客户端走 20500 直连兜底"
    return 1
  fi
  out=$(ip route get 1.1.1.1 uid "$SB_UID" 2>/dev/null | head -1)
  case "$out" in
    *"dev $VIF"*)
      # 数据面健康由 stabilityd 的 1 秒守护异步探测，tunshare 不再同步 curl，
      # 避免一轮探测最长阻塞 4 秒。
      hstate=$(sed -n 's/^state=//p' "$HEALTH" 2>/dev/null | tail -1)
      hts=$(sed -n 's/^ts=//p' "$HEALTH" 2>/dev/null | tail -1)
      hwhy=$(sed -n 's/^why=//p' "$HEALTH" 2>/dev/null | tail -1)
      # stabilityd 可能因 sing-box/TUN 异常写了 FAILOPEN，但健康文件仍是旧 up；
      # 只信 fail-open 标记，立即暂停，避免把客户端继续塞进死路径。
      # 但标记必须配一个**新鲜的**健康文件才作数：stabilityd 自己卡死时没人会清它，
      # 那会把客户端永久钉在直连上（实测：健康文件停在 21 分钟前，PC 打不开 YouTube）。
      if [ -f "$FAILOPEN" ] && [ -n "$hstate" ] && [ "$hstate" != "absent" ]; then
        if [ -n "$hts" ] && [ $(( $(date +%s) - hts )) -le "${FAILOPEN_MAX_AGE:-90}" ]; then
          PAUSE_WHY="stabilityd fail-open 标记存在（$hstate）"
          return 1
        fi
        rm -f "$FAILOPEN"
        log "⚠ fail-open marker was stale ($(( $(date +%s) - ${hts:-0} ))s, stabilityd not running?); ignored"
      fi
      if [ -n "$hstate" ] && [ -n "$hts" ] && [ $(( $(date +%s) - hts )) -le 10 ]; then
        case "$hstate" in
          up) clear_failopen; return 0 ;;
          down)
            # 慢速隧道短暂 down 时先保留中转；stabilityd 超过延迟会写
            # FAILOPEN，届时这里才暂停，避免 PC 被每几秒切断。
            if [ -f "$FAILOPEN" ]; then
              PAUSE_WHY="VPN 已持续异常（fail-open）"
              return 1
            fi
            return 0
            ;;
          *)
            set_failopen
            PAUSE_WHY="VPN 健康状态=$hstate（${hwhy:-无详情}）"
            return 1
            ;;
        esac
      fi
      # health 文件缺失或过期（>10s）：不能默认放行！开机时 stabilityd 可能还没写出第一份
      # 健康，或它卡住（2026-12-16 18:58 的教训：health 已不新鲜却走了这里 → 20450 装回 →
      # 客户端又被塞进没通的隧道）。保守：set_failopen + pause → 走 20500 直连兜底，
      # 等 health 新鲜且 up 再恢复。
      set_failopen
      PAUSE_WHY="VPN 健康文件缺失或过期（stabilityd 未写/已停）→ 先走直连兜底"
      return 1
      ;;
  esac
  set_failopen
  PAUSE_WHY="uid $SB_UID 的出口不在 $VIF（可能在上游 VPN 的分应用列表里被排除）：$out"
  return 1
}

log "tunshare started (embedded mode, MODDIR=$MODDIR)"
load_cfg
heal
state=""
last_ifaces=""
while true; do
  load_cfg
  heal
  IFACES=$(share_ifaces)
  conf_changed=0
  build_conf && conf_changed=1
  if [ "$IFACES" != "$last_ifaces" ]; then
    [ "$state" = up ] && log "shared interfaces changed: ${last_ifaces:-none} → ${IFACES:-none}"
    clear_rules
    last_ifaces=$IFACES
    state=""
  fi
  if share_up; then
    # sing-box 已经不在了：先把客户端从 sb0 摘出去再尝试重启，
    # 否则 15 秒启动等待期间客户端会一直往死 sb0 里送包（黑网）。
    if ! sb_up || ! ip link show sb0 >/dev/null 2>&1; then
      clear_rules
      state=""
    fi
    if [ "$conf_changed" = 1 ] && sb_up; then
      log "· split config changed; restarting sing-box"
      clear_rules
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null; sleep 2
    fi
    if [ "$(cur_uid)" != "$SB_UID" ]; then
      log "· run uid changed ($(cur_uid) → $SB_UID); restarting sing-box"
      clear_rules
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null; sleep 2
    fi
    if start_sb; then
      if path_gate; then
        if apply_rules; then
          [ "$state" != up ] && { log "sharing active ($IFACES)"; state=up; }
        fi
      else
        if [ "$state" != paused ]; then
          clear_rules
          log "⚠ sharing paused: $PAUSE_WHY"
          log "  it resumes automatically once fixed"
          state=paused
        fi
      fi
    else
      # 起不来绝不能留着 20450/2001：客户端会一直往一个没有 sing-box 的
      # sb0 里送包，表现就是「热点连着但没有网络」。
      clear_rules
      state=""
      if [ "$SB_UID" != 0 ] && [ "$FORCE_ROOT" != 1 ]; then
        log "! start failed as uid $SB_UID: that uid lacks INTERNET or cannot create a tun; falling back to root"
        FORCE_ROOT=1
      fi
    fi
  else
    if [ "$state" != down ]; then
      clear_rules
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null
      state=down
    fi
  fi
  # 共享生效时 2 秒一轮，sing-box 挂掉最迟 2 秒就撤规则；空闲时 10 秒够用。
  if [ "$state" = up ]; then sleep 2; else sleep 10; fi
done
