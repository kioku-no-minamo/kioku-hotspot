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
# 本脚本不再写 ip rule / 路由表 / 防火墙链（20450 / 2001 等全部归 tools/netctl.sh）。
# 它只负责 sing-box 生命周期 + 写意图 /data/local/tmp/ah_state/tun.json + 调 netctl reconcile。
#
# 可配置项（config.conf，WebUI 的「热点中转」页可直接改）：
#   SB_UID=0          sing-box 运行 uid。0 = root（默认）；非 0 会用 bin/sbwrap 降权，
#                     便于在上游 VPN 的分应用列表里勾选，但要求该 uid 在其放行列表内。
#   SB_PATH_CHECK=1   每轮自检该 uid 的出口是否真的落在上游 VPN 接口上；不在就暂停共享
#                     （ready=0 → netctl 撤 20450，客户端走 20500 直连兜底）。
#                     0 = 跳过健康/路径检查，只按 sing-box 自身存活决定 ready。
#   SB_REQUIRE_VPN=0  1 = VPN absent 时明确按"宁可断网也不直连"暂停（默认两种取值都暂停）。
MODDIR=$(cd "$(dirname "$0")" && pwd)
CONF="$MODDIR/conf/singbox.json"          # 基础配置（无分流时原样使用）
TPLCONF="$MODDIR/conf/singbox.template.json"  # 有分流时用来生成运行配置
RULES_TSV="$MODDIR/rules.tsv"             # 用户分流规则（WebUI 维护）
RULES_SH="$MODDIR/tools/rules.sh"         # 把 rules.tsv 渲染成 sing-box 规则
STAGE=${TUNSHARE_STAGE:-/data/local/tmp/tunshare}
RUNCONF="$STAGE/singbox.json"
BIN=${TUNSHARE_BIN:-"$MODDIR/bin/sing-box"}
WRAP="$MODDIR/bin/sbwrap"
BAK=${TUNSHARE_BAK:-/data/adb/tunshare.bak}
LOG=${TUNSHARE_LOG:-/data/local/tmp/tunshare.log}
PIDF=${TUNSHARE_PIDF:-/data/local/tmp/tunshare.pid}
LOCKDIR=${TUNSHARE_LOCKDIR:-/data/local/tmp/tunshare.lock.d}
NETCTL=${TUNSHARE_NETCTL:-"$MODDIR/tools/netctl.sh"}
IFACES=""
VIF=""
ALIAS=""
SB_UID=0
SB_PATH_CHECK=1
SB_PATH_PROBE=1
SB_REQUIRE_VPN=0
FORCE_ROOT=0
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
# 上次 publish 的意图（仅变更时 reconcile --force）
LAST_READY=""
LAST_PHASE=""
LAST_SB_OK=""
LAST_IFACES=""
LAST_CFG=""

. "$MODDIR/tools/state.sh"
. "$MODDIR/tools/netlib.sh"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null; }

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

# ---- tun.json（writer: tunshare.sh；全部字段必填，空字符串合法）----
tun_state_write() { # ready phase sb_ok sb_uid sb_pid ifaces paused
  state_write tun want=1 "ready=$1" "phase=$2" "sb_ok=$3" "sb_uid=$4" "sb_pid=$5" \
    "ifaces=$6" "paused=$7" 2>/dev/null
}

tun_cfg_sig() {
  echo "$(nl_cfgfp 2>/dev/null)|$SB_UID|$SB_PATH_CHECK|$SB_REQUIRE_VPN|$SB_PATH_PROBE|$VPN_SHARE_IFACE|$VPN_SHARE_USB|$SPLIT_DIRECT|$SPLIT_CELL_IFACE|$SPLIT_CN_LIST|$CN_LIST_FILE|$FORCE_ROOT"
}

# 写心跳（每轮都写，ts=now）；只有意图（ready/phase/sb_ok/ifaces/配置）变化才立即 reconcile --force，
# 其余时间由 stabilityd 的周期 reconcile 兜底（不在 2s 循环里每轮 fork netctl）。
tun_publish() { # ready phase sb_ok paused
  local ready="$1" phase="$2" sbok="$3" paused="$4" pid="" cfg=""
  pid=$(sb_pid 2>/dev/null) || pid=""
  if ! tun_state_write "$ready" "$phase" "$sbok" "$SB_UID" "$pid" "$IFACES" "$paused"; then
    log "! state_write tun.json failed (ready=$ready phase=$phase)"
  fi
  cfg=$(tun_cfg_sig)
  if [ "$ready" != "$LAST_READY" ] || [ "$phase" != "$LAST_PHASE" ] || [ "$sbok" != "$LAST_SB_OK" ] \
     || [ "$IFACES" != "$LAST_IFACES" ] || [ "$cfg" != "$LAST_CFG" ]; then
    LAST_READY=$ready; LAST_PHASE=$phase; LAST_SB_OK=$sbok; LAST_IFACES=$IFACES; LAST_CFG=$cfg
    if sh "$NETCTL" reconcile --force >/dev/null 2>&1; then
      log "· tun intent: ready=$ready phase=$phase sb_ok=$sbok sb_uid=$SB_UID ifaces=${IFACES:-none} paused=$paused"
    else
      log "! netctl reconcile --force failed (ready=$ready phase=$phase)"
    fi
  fi
}

# 退出：写 ready=0 / sb_ok=0 / phase=down 并尽力 reconcile --force
tun_on_exit() {
  local p=""
  [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ] || return 0
  p=$(sb_pid 2>/dev/null) || p=""
  tun_state_write 0 down 0 "$SB_UID" "$p" "$IFACES" "tunshare exiting"
  sh "$NETCTL" reconcile --force >/dev/null 2>&1
  rm -f "$PIDF"
  rmdir "$LOCKDIR" 2>/dev/null
  return 0
}

# ---- 读配置（每轮重读，WebUI 改完最多 10 秒生效）----
load_cfg() {
  # 先恢复默认值：WebUI 删除某个键后，不能继续沿用上一轮全局变量里的旧值。
  SB_UID_RAW=0
  SB_UID=0
  SB_COMPANION_PKG=com.kiokunominamo.autohotspot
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
  [ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
  nl_defaults
  # SB_UID 三种写法：0 = root；companion = 自动取模块自带 App 的 uid；其它数字直接用
  SB_COMPANION_PKG=${SB_COMPANION_PKG:-com.kiokunominamo.autohotspot}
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
  ALIAS=${PHONE_ALIAS_IP:-192.168.1.1}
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

# ---- 自愈：只恢复缺失的 bin/sing-box、bin/sbwrap、conf/singbox.json ----
# 每次都用当前文件刷新备份（避免旧版本备份反过来覆盖新版本）；
# 绝不从备份恢复 tunshare.sh（代码只信模块目录里的当前版本），也不碰 service.sh。
heal() {
  local _pair _rel _name
  [ -d "$MODDIR/bin" ]  || mkdir -p "$MODDIR/bin"  2>/dev/null
  [ -d "$MODDIR/conf" ] || mkdir -p "$MODDIR/conf" 2>/dev/null
  [ -d "$BAK" ] || mkdir -p "$BAK" 2>/dev/null
  for _pair in "bin/sing-box:sing-box" "bin/sbwrap:sbwrap" \
               "conf/singbox.json:singbox.json" "tunshare.sh:tunshare.sh"; do
    _rel=${_pair%%:*}; _name=${_pair##*:}
    [ -e "$MODDIR/$_rel" ] || continue
    ln -f "$MODDIR/$_rel" "$BAK/$_name" 2>/dev/null || cp -f "$MODDIR/$_rel" "$BAK/$_name" 2>/dev/null
  done
  if [ ! -s "$BIN" ] && [ -s "$BAK/sing-box" ]; then
    ln -f "$BAK/sing-box" "$BIN" 2>/dev/null || cp -f "$BAK/sing-box" "$BIN" 2>/dev/null
    if [ -s "$BIN" ]; then chmod 755 "$BIN" 2>/dev/null; log "sing-box binary restored"; fi
  fi
  if [ ! -s "$WRAP" ] && [ -s "$BAK/sbwrap" ]; then
    ln -f "$BAK/sbwrap" "$WRAP" 2>/dev/null || cp -f "$BAK/sbwrap" "$WRAP" 2>/dev/null
    chmod 755 "$WRAP" 2>/dev/null
  fi
  if [ ! -s "$CONF" ] && [ -s "$BAK/singbox.json" ]; then
    cp -f "$BAK/singbox.json" "$CONF" 2>/dev/null
  fi
}

# 只要还有任一共享接口（哪怕热点关了、只剩 USB）就继续中转。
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
  sb_up && ip link show sb0 >/dev/null 2>&1 && return 0
  if [ "$SB_UID" != 0 ]; then
    [ -x "$WRAP" ] || { log "! bin/sbwrap missing; falling back to root"; SB_UID=0; }
  fi
  if [ "$SB_UID" != 0 ]; then
    if ! stage_for_uid; then log "! failed to stage for the run uid; falling back to root"; SB_UID=0; fi
  fi
  # 启动前先写 starting 心跳，别让上一轮的 ready=1 在启动等待期间继续作数
  tun_state_write 0 starting 0 "$SB_UID" "" "$IFACES" "sing-box starting"
  if [ "$SB_UID" != 0 ]; then
    setsid "$STAGE/sbwrap" "$SB_UID" "$STAGE/sing-box" run -c "$RUNCONF" >/dev/null 2>&1 &
  else
    setsid "$BIN" run -c "$RUNCONF" >/dev/null 2>&1 &
  fi
  echo "$SB_UID" > "$STAGE/sb.uid" 2>/dev/null
  local i=0 p=""
  while [ $i -lt 15 ]; do
    sleep 1; i=$((i+1))
    if ip link show sb0 >/dev/null 2>&1 && sb_up; then
      log "sing-box started (uid $SB_UID, pid $(sb_pid))"
      return 0
    fi
    # 最长 15s 的启动等待里也要保持 tun.json 心跳（<=10s 一轮）
    case "$i" in
      3|6|9|12)
        p=$(sb_pid 2>/dev/null) || p=""
        tun_state_write 0 starting 0 "$SB_UID" "$p" "$IFACES" "sing-box starting"
        ;;
    esac
  done
  log "sing-box failed to start (uid $SB_UID)"
  return 1
}

# 中继准入门（原 path_gate，改读 net.json / vpn.json）：
#   返回 0 = 可以 ready=1；1 = 暂停，原因写在 PAUSE_WHY。
#   SB_PATH_CHECK=0 → 跳过健康/路径检查，只按 sing-box 自身存活决定 ready。
path_gate() {
  PAUSE_WHY=""
  if [ "${SB_PATH_CHECK:-1}" != "1" ]; then
    return 0
  fi
  local f="$AH_STATE_DIR/net.json" nv nts nfail nwhy now age out
  if [ ! -f "$f" ]; then
    PAUSE_WHY="VPN 健康状态缺失（net.json 未写）→ 先走直连兜底"
    return 1
  fi
  nv=$(state_get "$f" vpn 2>/dev/null)
  nts=$(state_get "$f" ts 2>/dev/null)
  nfail=$(state_get "$f" fail_open 2>/dev/null)
  nwhy=$(state_get "$f" vpn_why 2>/dev/null)
  case "$nts" in ''|*[!0-9]*) nts=0 ;; esac
  now=$(date +%s)
  age=$((now - nts))
  if [ "$nts" -le 0 ] || [ "$age" -gt 15 ]; then
    PAUSE_WHY="VPN 健康状态缺失/过期（${age:-?}s，stabilityd 未写/已停）→ 先走直连兜底"
    return 1
  fi
  if [ "$nfail" = "1" ]; then
    PAUSE_WHY="stabilityd fail-open（VPN=$nv）→ 先走直连兜底"
    return 1
  fi
  case "$nv" in
    up)
      ;;
    down)
      # fail_open=0：stabilityd 还在迟滞窗口里，先保持中转（避免每几秒切断）
      ;;
    absent)
      if [ "${SB_REQUIRE_VPN:-0}" = "1" ]; then
        PAUSE_WHY="上游 VPN ${VIF:-<无>} 未连接（absent；SB_REQUIRE_VPN=1，宁可断网也不静默直连）"
      else
        PAUSE_WHY="上游 VPN ${VIF:-<无>} 未连接（absent）→ 客户端走 20500 直连兜底"
      fi
      return 1
      ;;
    unknown|'')
      PAUSE_WHY="VPN 健康状态未知（${nv:-无}${nwhy:+：$nwhy}）→ 先走直连兜底"
      return 1
      ;;
    *)
      PAUSE_WHY="VPN 健康状态异常（$nv${nwhy:+：$nwhy}）→ 先走直连兜底"
      return 1
      ;;
  esac
  # 健康快照说 up/down（迟滞中）还不够：VIF 必须存在，且该 uid 的出口真的在 VIF 上。
  if [ -z "$VIF" ] || ! nl_iface_up "$VIF"; then
    PAUSE_WHY="上游 VPN 接口 ${VIF:-<无>} 不存在 → 先走直连兜底"
    return 1
  fi
  out=$(ip route get 1.1.1.1 uid "$SB_UID" 2>/dev/null | head -1)
  case "$out" in
    *"dev $VIF"*) ;;
    *)
      PAUSE_WHY="uid $SB_UID 的出口不在 $VIF（可能在上游 VPN 的分应用列表里被排除）：${out:-无路由}"
      return 1
      ;;
  esac
  return 0
}

# ---- 启动：单实例锁 / pid / 退出落状态 ----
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
trap 'tun_on_exit' EXIT
trap 'exit 0' INT TERM

log "tunshare started (embedded mode, MODDIR=$MODDIR)"
load_cfg
heal
state=""
last_ifaces=""
while true; do
  load_cfg
  heal
  nl_refresh
  IFACES=$(nl_share_ifaces)
  VIF=$(nl_tun_iface 2>/dev/null)
  conf_changed=0
  build_conf && conf_changed=1

  if [ "$IFACES" != "$last_ifaces" ]; then
    [ "$state" = up ] && log "shared interfaces changed: ${last_ifaces:-none} → ${IFACES:-none}"
    last_ifaces=$IFACES
    state=""
  fi

  if [ -n "$IFACES" ]; then
    # sing-box 已经不在了 / sb0 不见了：先把 ready 降下来，再（必要时）重启
    if ! sb_up || ! ip link show sb0 >/dev/null 2>&1; then
      if sb_up; then
        log "· sing-box running but sb0 missing; restarting"
        p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null
        sleep 1
      fi
      tun_publish 0 starting 0 "sing-box starting"
    fi
    if [ "$conf_changed" = 1 ] && sb_up; then
      log "· split config changed; restarting sing-box"
      tun_publish 0 starting 0 "sing-box restarting (split config changed)"
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null; sleep 2
    fi
    if sb_up && [ "$(cur_uid)" != "$SB_UID" ]; then
      log "· run uid changed ($(cur_uid) → $SB_UID); restarting sing-box"
      tun_publish 0 starting 0 "sing-box restarting (uid changed)"
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null; sleep 2
    fi
    if start_sb; then
      PAUSE_WHY=""
      if ! ip link show sb0 >/dev/null 2>&1; then
        PAUSE_WHY="sb0 不存在（sing-box 未建立 TUN）"
      fi
      if [ -z "$PAUSE_WHY" ] && path_gate; then
        tun_publish 1 up 1 ""
        if [ "$state" != up ]; then
          log "sharing active ($IFACES)"
          state=up
        fi
      else
        [ -n "$PAUSE_WHY" ] || PAUSE_WHY="VPN 路径检查失败"
        tun_publish 0 paused 1 "$PAUSE_WHY"
        if [ "$state" != paused ]; then
          log "⚠ sharing paused: $PAUSE_WHY"
          log "  it resumes automatically once fixed"
          state=paused
        fi
      fi
    else
      # 起不来绝不能把 ready 留在 1：netctl 会撤 20450，客户端走直连兜底
      tun_publish 0 down 0 "sing-box failed to start"
      state=""
      if [ "$SB_UID" != 0 ] && [ "$FORCE_ROOT" != 1 ]; then
        log "! start failed as uid $SB_UID: that uid lacks INTERNET or cannot create a tun; falling back to root"
        FORCE_ROOT=1
      fi
    fi
  else
    if [ "$state" != down ]; then
      p=$(sb_pid); [ -n "$p" ] && kill "$p" 2>/dev/null
      state=down
    fi
    tun_publish 0 down 0 ""
  fi
  # 共享生效时 2 秒一轮；空闲时 10 秒（tun.json 心跳必须 <=10s，netctl TTL 20s）
  if [ "$state" = up ]; then sleep 2; else sleep 10; fi
done
