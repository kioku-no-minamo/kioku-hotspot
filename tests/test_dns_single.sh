#!/system/bin/sh
# tests/test_dns_single.sh —— 1.78 单一客户端解析器 / 5353 上游 failover / P1-8 回归（离线）
#
# 覆盖：
#   1) stabilityd：NETMON=1 不再覆盖 netmon.sh 路径（read_cfg 的 local 影子 + NETMON_SH）；
#      探针失败处理（dns_hint、首次失败即请求重启、30s 冷却、成功后清计数）；
#      fail_open 切换的 5353 换上游重启（3s 去抖）；dns_ctl_async 用固定绝对路径调用；
#      wake 文件：sleep_loop 提前醒 + 主循环开头消费并立即探针/对账。
#   2) netmon（1.81）：内置 dnsmasq 2.93 时 dns_build_args = 主上游 + 直连 fallback(223.5.5.5#53)
#      + --strict-order + CN 分流 + --user=；回退系统 2.51 时仍单主上游 + --user=root（无
#      strict-order，避免 Recv-Q 卡死）。DNSMASQ_BIN / DNSMASQ_MULTI 覆盖；tick_dns 解析新式日志。
#   3) dns_kill/dns_restart 快恢复形状（TERM 等待 ≤1s、fixed sleep 1 换成轮询 ready）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_dnssingle.$$"
rm -rf "$WORK"; mkdir -p "$WORK/ah_net" "$WORK/proc" "$WORK/fakebin" "$WORK/state"
trap 'rm -rf "$WORK"' EXIT INT TERM

NETMON="$ROOT/tools/netmon.sh"
STAB="$ROOT/tools/stabilityd.sh"
NETMON_SRC=$(cat "$NETMON")
STAB_SRC=$(cat "$STAB")
STAB_CODE=$(sed 's/#.*$//' "$STAB")

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { # haystack needle label
  case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac
}
lacks() { # haystack needle label
  case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac
}

# ============================================================ 1. netmon：DNS 引擎 + 上游参数
echo "== 1. netmon dns_build_args：内置 2.93 多上游 / 系统 2.51 回退 =="
eval "$(fn "$NETMON" dns_cell_upstream)"
eval "$(fn "$NETMON" dns_fallback_upstream)"
eval "$(fn "$NETMON" dns_server_args)"
eval "$(fn "$NETMON" dns_split_domains)"
eval "$(fn "$NETMON" dns_split_args)"
eval "$(fn "$NETMON" dns_build_args)"
eval "$(fn "$NETMON" dns_engine_bundled)"
eval "$(fn "$NETMON" dns_engine_modern)"
eval "$(fn "$NETMON" dns_engine_label)"
eval "$(fn "$NETMON" dns_modern_fb)"
eval "$(fn "$NETMON" dns_fb_sig)"

DIR="$WORK/ah_net"
NETMON_PROC="$WORK/proc"
DNS_FALLBACK_PORT=5354
PHONE_ALIAS_IP=192.168.1.1
VPN_SHARE_DNS_FALLBACK=223.5.5.5
VPN_SHARE_DNS_CN=223.5.5.5
NETMON_DNS_PORT=5353
SPLIT_CN_LIST=0
SPLIT_CN_LIST_FILE="$WORK/no-such-cn-list"
SPLIT_DIRECT="example.cn"
MODDIR="$ROOT"
DNSMASQ_BIN="$ROOT/bin/dnsmasq"
DNSMASQ_MULTI=1

cell_proc() { # pid cmdline
  mkdir -p "$NETMON_PROC/$1"
  printf '%s' "$2" > "$NETMON_PROC/$1/cmdline"
}
cell_proc 4321 "dnsmasq --no-daemon --port=5354 --listen-address=192.168.1.1"
printf '4321\n' > "$DIR/dns-cell.pid"

# ---- 1a. 现代引擎（内置 2.93）：primary + 直连 fallback + --strict-order + --user= ----
t_eq "$(dns_engine_label)" "bundled-2.93-failover" "内置 2.93 + multi → bundled-2.93-failover"
A=$(dns_build_args 192.168.1.1 198.19.255.254)
has "$A" "--server=198.19.255.254#53" "现代：主上游 --server=<up>#53"
has "$A" "--server=223.5.5.5#53" "现代：第二 default 上游 = 直连 fallback 223.5.5.5#53"
lacks "$A" "--server=192.168.1.1#5354" "现代：5354 不再作为 5353 上游（少一层进程依赖）"
has "$A" "--strict-order" "现代：--strict-order（主优先，主不可达才落备）"
lacks "$A" "--all-servers" "不用 --all-servers（避免 223.5.5.5 抢先答外域被投毒）"
has "$A" "--no-resolv" "保留 --no-resolv"
has "$A" "--server=/example.cn/223.5.5.5#53" "保留 CN 分流 --server=/domain/223.5.5.5#53"
has "$A" "--listen-address=192.168.1.1 --bind-interfaces" "监听地址/绑定参数仍在"
has "$A" "--cache-size=1000 --log-queries --user=" "现代：--user=（Android /etc/passwd 无 root；--user=root 会启动失败）"
lacks "$A" "--user=root" "现代不再用 --user=root（2.93 实测 unknown user）"
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=' | wc -l | tr -d ' ')" "3" "--server = 主 + 直连 fallback + 1 条 CN 分流"
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=[0-9][^ /]*' | wc -l | tr -d ' ')" "2" "default --server = 主 + fallback（2 个）"
t_eq "$(dns_modern_fb 198.19.255.254)" "223.5.5.5#53" "dns_modern_fb：主≠fallback → 223.5.5.5#53"
t_eq "$(dns_modern_fb 223.5.5.5)" "none" "dns_modern_fb：主=fallback → none（不重复）"
t_eq "$(dns_fb_sig 198.19.255.254)" "223.5.5.5#53" "dns_fb_sig 现代 → fallback IP#53（写入 dns.fallback）"
t_eq "$(dns_fb_sig 223.5.5.5)" "none" "dns_fb_sig：fail_open 主=223.5.5.5 → none"
t_eq "$(dns_fallback_upstream)" "192.168.1.1#5354" "legacy 助手 dns_fallback_upstream 仍保留（5354 活着 → alias#5354）"

# ---- 1b. fail_open 时主上游 = 223.5.5.5：不重复加 fallback ----
A=$(dns_build_args 192.168.1.1 223.5.5.5)
has "$A" "--server=223.5.5.5#53" "fail_open：主上游切换为 223.5.5.5#53"
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=223.5.5.5#53' | wc -l | tr -d ' ')" "1" "主=fallback 时只加一次 223.5.5.5#53"
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=' | wc -l | tr -d ' ')" "2" "fail_open：主 + CN 分流 = 2 个 --server"
has "$A" "--strict-order" "fail_open 仍有 --strict-order"

# ---- 1c. 配置 fallback 写坏 → 回落 223.5.5.5；DNSMASQ_MULTI=0 → 单主上游（仍内置 --user=） ----
VPN_SHARE_DNS_FALLBACK="not-an-ip"
A=$(dns_build_args 192.168.1.1 198.19.255.254)
has "$A" "--server=223.5.5.5#53" "fallback 配置非法 → 回落 223.5.5.5#53"
has "$A" "--strict-order" "fallback 写坏仍保持多上游"
VPN_SHARE_DNS_FALLBACK=223.5.5.5
DNSMASQ_MULTI=0
A=$(dns_build_args 192.168.1.1 198.19.255.254)
lacks "$A" "--strict-order" "DNSMASQ_MULTI=0：单主上游（无 strict-order）"
lacks "$A" "--server=223.5.5.5#53" "DNSMASQ_MULTI=0：不生成 default fallback"
has "$A" "--log-queries --user=" "DNSMASQ_MULTI=0：仍是内置二进制 → --user="
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=[0-9][^ /]*' | wc -l | tr -d ' ')" "1" "DNSMASQ_MULTI=0：仅 1 个 default --server"
DNSMASQ_MULTI=1

# ---- 1c2. 2.05：前台参数不能用 --no-daemon（debug 模式 TCP 会阻塞主循环）----
echo "== 1c2. 2.05 dnsmasq 前台/TCP 参数修复 =="
A=$(dns_build_args 192.168.1.1 198.19.255.254)
has "$A" "--keep-in-foreground" "内置 2.93：--keep-in-foreground（正常前台模式，TCP 由子进程处理）"
lacks "$A" "--no-daemon" "内置 2.93：不再用 --no-daemon（debug 模式同步处理 TCP → S-hang）"
has "$A" "--log-facility=- " "内置 2.93：--log-facility=- 保留 dns.log 查询日志"
has "$A" "--pid-file=$DIR/dnsmasq.pid" "内置 2.93：显式独立 --pid-file（Android 无 /var/run）"
has "$A" "--port=5353 --listen-address=192.168.1.1" "内置 2.93：保留 --port/--listen-address 相邻（dns_procs 按此匹配）"

# ---- 1d. 回退系统 2.51（bin/dnsmasq 缺失 / DNSMASQ_BIN=/system/bin/dnsmasq）：1.77 单上游旧参数 ----
ODD_BIN="$DNSMASQ_BIN"; ODD_MULTI="$DNSMASQ_MULTI"; DNSMASQ_BIN=/system/bin/dnsmasq; DNSMASQ_MULTI=auto
t_eq "$(dns_engine_label)" "system-2.51-single" "系统回退 → system-2.51-single"
A=$(dns_build_args 192.168.1.1 198.19.255.254)
lacks "$A" "--strict-order" "系统 2.51：无 --strict-order（旧行为）"
lacks "$A" "--server=223.5.5.5#53" "系统 2.51：不生成 default fallback（避免 Recv-Q 卡死）"
has "$A" "--log-queries --user=root" "系统 2.51：仍 --user=root"
has "$A" "--keep-in-foreground" "系统 2.51：同样用 --keep-in-foreground 修 TCP 阻塞"
lacks "$A" "--no-daemon" "系统 2.51：不再用 --no-daemon"
lacks "$A" "--log-facility" "系统 2.51 Android 版不支持 --log-facility（不能传）"
has "$A" "--pid-file=$DIR/dnsmasq.pid" "系统 2.51：也传显式 --pid-file"
t_eq "$(printf '%s\n' "$A" | grep -o -- '--server=' | wc -l | tr -d ' ')" "2" "系统 2.51：主 + CN 分流 = 2 个 --server"
t_eq "$(dns_fb_sig 198.19.255.254)" "single" "系统 2.51：dns.fallback=single"
DNSMASQ_BIN="$ODD_BIN"; DNSMASQ_MULTI="$ODD_MULTI"

# 源级：现代/回退分支 + spawn 用 $DNSMASQ_BIN + fallback 状态
has "$NETMON_SRC" 'DNSMASQ_BIN=${DNSMASQ_BIN:-}' "netmon 支持 DNSMASQ_BIN 覆盖"
has "$NETMON_SRC" 'bin/dnsmasq' "netmon 引用内置 bin/dnsmasq"
has "$NETMON_SRC" 'dns_engine_bundled()' "有 dns_engine_bundled 判定"
has "$NETMON_SRC" 'dns_engine_modern()' "有 dns_engine_modern 判定"
has "$NETMON_SRC" '--strict-order ' "dns_build_args 现代分支带 --strict-order"
has "$NETMON_SRC" 'dns_modern_fb()' "有直连 fallback 计算函数"
has "$NETMON_SRC" 'user="--user=root"' "legacy --user=root 保留"
has "$NETMON_SRC" '"$DNSMASQ_BIN" $args 0<>"$DNSFIFO"' "dns_spawn 用 $DNSMASQ_BIN 启动"
lacks "$NETMON_SRC" '/system/bin/dnsmasq $args' "不再硬编码 /system/bin/dnsmasq 启动"
has "$NETMON_SRC" 'oldfb=$(cat "$DNSFB" 2>/dev/null)' "dns_start 读取上次 fallback（dns.fallback）"
has "$NETMON_SRC" '[ "$oldfb" = "$fb" ]' "dns_start 把 fallback 纳入是否重启的比较"
has "$NETMON_SRC" '_aw "$DNSFB" "$(dns_fb_sig "$2")"' "dns_spawn 写 dns.fallback=签名（IP#53 或 single）"
has "$NETMON_SRC" '$1 ~ /^dnsmasq(\[[0-9]+\])?:$/' "tick_dns 解析同时接受 dnsmasq: 与 dnsmasq[pid]:"

# 5354 应急实例：同一 S-hang 根因（--no-daemon debug 模式），必须一起修。
SC_SRC=$(fn "$STAB" start_cell_dns | sed 's/#.*$//')
has "$SC_SRC" "--keep-in-foreground" "stabilityd 5354：--keep-in-foreground"
lacks "$SC_SRC" "--no-daemon" "stabilityd 5354：不再用 --no-daemon"
has "$SC_SRC" '--pid-file="$NETMON_DIR/dnsmasq-cell.pid"' "stabilityd 5354：独立 pid-file"
lacks "$SC_SRC" "--log-facility" "stabilityd 5354：系统 2.51 Android 版不传 --log-facility"
# ---- 1b. netmon dns_upstream：健康 failover 覆盖（dns.force_fb）----
echo "== 1b. netmon dns_upstream：fail_open / dns.force_fb =="
eval "$(fn "$NETMON" dns_upstream)"
AH_STATE_DIR="$WORK/upstate"; mkdir -p "$AH_STATE_DIR"
state_get() {
  case "$1:$2" in
    */net.json:fail_open) echo "${STUB_FO:-0}" ;;
    */net.json:ts) echo "${STUB_TS:-$(date +%s)}" ;;
    */vpn.json:dns) echo "${STUB_VPN_DNS:-198.19.255.254}" ;;
    *) echo "" ;;
  esac
}
STUB_FO=0; STUB_TS=$(date +%s); STUB_VPN_DNS=198.19.255.254
rm -f "$DIR/dns.force_fb"
t_eq "$(dns_upstream)" "198.19.255.254" "无 force_fb/fail_open=0 → 隧道 DNS"
printf '%s\n' "$(( $(date +%s) + 100 ))" > "$DIR/dns.force_fb"
t_eq "$(dns_upstream)" "223.5.5.5" "force_fb 未过期 → 上游 failover 到 223.5.5.5"
printf '%s\n' "$(( $(date +%s) - 5 ))" > "$DIR/dns.force_fb"
t_eq "$(dns_upstream)" "198.19.255.254" "force_fb 过期 → 回隧道 DNS"
STUB_FO=1
t_eq "$(dns_upstream)" "223.5.5.5" "fail_open=1（ts 新鲜）→ 直接 223.5.5.5"
STUB_FO=0
printf 'garbage\n' > "$DIR/dns.force_fb"
t_eq "$(dns_upstream)" "198.19.255.254" "force_fb 非法 → 忽略，回隧道 DNS"
rm -f "$DIR/dns.force_fb"

# ============================================================ 2. stabilityd：P1-8 配置覆盖
echo "== 2. stabilityd read_cfg：config 不能覆盖内部路径/状态 =="
eval "$(fn "$STAB" read_cfg)"

CONF="$WORK/config.conf"
cat > "$CONF" <<'EOF'
# 正常配置键
DNS_PROBE_EVERY=5
DNS_RESTART_AFTER=3
DNS_HINT_AFTER=2
DNS_RESTART_COOLDOWN=45
DNS_FO_DEBOUNCE=7
SB_FAILOPEN_DELAY=7
SB_PATH_PROBE_FAILS=4
PHONE_ALIAS_IP=192.168.1.9
VPN_SHARE_DNS_FALLBACK=9.9.9.9
DNS_FALLBACK_PORT=5454
# 与内部变量同名/近似的键：绝不能覆盖全局
NETMON=1
NETMON_SH=/evil/netmon
NETCTL=/evil/netctl
DECIDE=/evil/decide
LOG=/evil/log
PIDF=/evil/pid
NETMON_DIR=/evil/netmon-dir
CELLPID=/evil/cell.pid
CELLLOG=/evil/cell.log
CELLFIFO=/evil/cell.fifo
CELLPROC=/evil/proc
VIP_STATE=/evil/vip.state
DNS_PROBE_FAILS=99
DNS_PROBE_HINT=1
DNS_PROBE_STATE=ok
HEALTH_STATE=down
LAST_FAILOPEN=1
LAST_DNS_RESTART=999
DNS_RESTART_PENDING=1
WOKE=1
EOF

MODDIR="$ROOT"
LOG="$WORK/stabilityd.log"
PIDF="$WORK/stabilityd.pid"
NETMON_SH="$ROOT/tools/netmon.sh"
NETCTL="$ROOT/tools/netctl.sh"
DECIDE="$ROOT/tools/decide.sh"
NETMON_DIR="$WORK/stab-net"
CELLPID="$NETMON_DIR/dns-cell.pid"
CELLLOG="$NETMON_DIR/dns-cell.log"
CELLFIFO="$NETMON_DIR/dns-cell.fifo"
CELL_PROC=/proc
CELLPORT=5354
VIP_STATE="$WORK/ah_vip.state"
DNS_PROBE_FAILS=2
DNS_PROBE_HINT=0
DNS_PROBE_STATE=fail
HEALTH_STATE=up
LAST_FAILOPEN=0
LAST_DNS_RESTART=0
DNS_RESTART_PENDING=0
WOKE=0

read_cfg
t_eq "$NETMON_SH" "$ROOT/tools/netmon.sh" "NETMON=1 不再覆盖 netmon.sh 路径（NETMON_SH）"
t_eq "$NETCTL" "$ROOT/tools/netctl.sh" "NETCTL 路径不被 config 覆盖"
t_eq "$DECIDE" "$ROOT/tools/decide.sh" "DECIDE 路径不被 config 覆盖"
t_eq "$LOG" "$WORK/stabilityd.log" "LOG 不被 config 覆盖"
t_eq "$PIDF" "$WORK/stabilityd.pid" "PIDF 不被 config 覆盖"
t_eq "$NETMON_DIR" "$WORK/stab-net" "NETMON_DIR 不被 config 覆盖"
t_eq "$CELLPID" "$WORK/stab-net/dns-cell.pid" "CELLPID 不被 config 覆盖"
t_eq "$VIP_STATE" "$WORK/ah_vip.state" "VIP_STATE 不被 config 覆盖"
t_eq "$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_PROBE_STATE" "2|0|fail" "探针运行态不被 config 覆盖"
t_eq "$HEALTH_STATE|$LAST_FAILOPEN|$LAST_DNS_RESTART|$DNS_RESTART_PENDING|$WOKE" "up|0|0|0|0" "决策/冷却/wake 状态不被 config 覆盖"
t_eq "$DNS_PROBE_EVERY|$DNS_RESTART_AFTER|$DNS_HINT_AFTER|$DNS_RESTART_COOLDOWN|$DNS_FO_DEBOUNCE" "5|3|2|45|7" "配置键（DNS_*）正常生效"
t_eq "$SB_FAILOPEN_DELAY|$SB_PATH_PROBE_FAILS" "7|4" "配置键（SB_*）正常生效"
t_eq "$ALIAS|$DNS_FALLBACK|$CELLPORT" "192.168.1.9|9.9.9.9|5454" "配置键驱动 ALIAS/DNS_FALLBACK/CELLPORT"

has "$STAB_SRC" 'NETMON_SH="$MODDIR/tools/netmon.sh"' "stabilityd 定义 NETMON_SH 绝对路径"
lacks "$STAB_CODE" 'NETMON="$MODDIR/tools/netmon.sh"' "不再有会被 config 覆盖的 NETMON 路径变量"
lacks "$STAB_CODE" 'sh "$NETMON"' "不再有 sh \"\$NETMON\" 调用（注释除外）"
has "$STAB_SRC" 'local NETMON NETMON_DIR NETMON_SH NETCTL DECIDE LOG PIDF' "read_cfg 用 local 影子保护内部变量"
has "$STAB_SRC" 'dns_ctl_async restart' "主循环经 dns_ctl_async 请求 restart"
has "$STAB_SRC" 'dns_ctl_async on' "DNS 死掉时经 dns_ctl_async 请求 on"
has "$STAB_SRC" 'DNS_ON=0' "1.91：主循环按 NETMON_DNS 计算 DNS_ON"
has "$STAB_SRC" '[ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ] && DNS_ON=1' "1.91：只有 NETMON=1 且 NETMON_DNS=1 才 DNS_ON=1"
has "$STAB_SRC" 'if [ "$DNS_ON" != 1 ]; then' "1.91：NETMON_DNS=0 时 DNS 探针直接 unknown/跳过"
has "$STAB_SRC" '[ "$DNS_ON" = 1 ] && [ "$ALIAS_UP" = 1 ] && [ "$d53" = 0 ]' "1.91：NETMON_DNS=0 时不再 dns_ctl_async on 拉回 5353"
has "$STAB_SRC" 'if [ "$_dn" = "0" ] || [ "$_nm" = "0" ]' "1.91：shell 看门狗每拍读实时 config，DNS 关闭时不触发 T/S-hang"

# ============================================================ 3. stabilityd：探针失败/恢复/冷却
echo "== 3. stabilityd DNS 探针失败处理 =="
eval "$(fn "$STAB" dns_probe_failed)"
eval "$(fn "$STAB" dns_probe_succeeded)"
eval "$(fn "$STAB" dns_failopen_switch)"
eval "$(fn "$STAB" dns5353_stopped)"
eval "$(fn "$STAB" dns_restart_claim)"
eval "$(fn "$STAB" dns_watch_trigger)"
# 1.95：dns_probe_failed 首次失败会调用 dns_probe_fail_context（只读上下文 helpers）。
eval "$(fn "$ROOT/tools/state.sh" state_get)"
for _ctxfn in dns_ctx_token dns_ctx_pid dns_ctx_proc_state dns_ctx_proc_wchan \
              dns_ctx_proc_io dns_ctx_loadavg dns_ctx_memavail dns_ctx_dnslog_bytes \
              dns_ctx_dnslog_tail dns_ctx_netjson dns_probe_fail_context \
              dns_udp_recvq; do
  eval "$(fn "$STAB" "$_ctxfn")"
done
# 1.96：本文件不 eval dns_state_go → dns_probe_failed/succeeded 的 command -v 守卫命中不到，
# 下面第 3 节继续走 1.95 旧 shell 状态机（与 Go 关闭/坏输出时同一 fallback 路径）。
t_eq "$(command -v dns_state_go 2>/dev/null)" "" "旧 shell fallback：dns_state_go 未 eval（command -v 守卫走旧逻辑）"
PROC="$WORK/noproc"

EV_LOG="$WORK/events.log"
: > "$EV_LOG"
log() { printf '%s\n' "$*" >> "$EV_LOG"; }
event() { printf '%s|%s\n' "$1" "${2:-}" >> "$EV_LOG"; }

DNS_PROBE_STATE=unknown
DNS_PROBE_FAILS=0
DNS_PROBE_OKS=0
DNS_PROBE_HINT=0
DNS_RESTART_PENDING=0
DNS_GRACE_UNTIL=0
DNS_RESTART_GRACE=5
LAST_DNS_RESTART=0
LAST_DNS_FO_RESTART=0
LAST_DNS_OK_LOG=0
DNS_PROBE_NAME=one.one.one.one
ALIAS=192.168.1.1
DNS_HINT_AFTER=1
DNS_RESTART_AFTER=2
DNS_RESTART_COOLDOWN=30
DNS_FO_DEBOUNCE=3
DNS_FALLBACK_AFTER=3
DNS_FALLBACK_TTL=120
DNS_FALLBACK=223.5.5.5
DNS_ANSWER="1.1.1.1 1.0.0.1"
NETMON_DIR="$WORK/stab-net"
mkdir -p "$NETMON_DIR"; printf '7777\n' > "$NETMON_DIR/dns.pid"
DNS_FORCE_FB="$NETMON_DIR/dns.force_fb"
DNS_WATCH_RESTART="$NETMON_DIR/dns.watch_restart"
DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"
DNS_RESTART_CLAIM_WINDOW=3
rm -f "$DNS_RESTART_REQ"
export NETMON_DIR

# ---- 1.80：非 T 失败 2-strike（fail1 只 hint；fail2 才重启，若过冷却）----
# 首次失败：hint=1、不重启（DNS_RESTART_AFTER=2）、不发 restart 事件
dns_probe_failed 1000
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|1|1|0|0" "fail1：hint=1 / fails=1 / 不重启（2-strike）"
has "$(cat "$EV_LOG")" "dns_probe_fail|one.one.one.one" "发 dns_probe_fail 事件"
has "$(cat "$EV_LOG")" "dns_probe_fallback|one.one.one.one" "发 dns_probe_fallback（dns_hint 诊断）事件"
t_eq "$(grep -c 'dns_probe_restart|' "$EV_LOG")" "0" "fail1 不发 dns_probe_restart 事件"
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null || true)" "" "fail1 不写 force_fb"
# 1.95：首败后新增 dns_probe_fail_context（旧事件 detail 不变；缺失字段 "-"；仅首败写一次）。
t_eq "$(grep -c '^dns_probe_fail_context|' "$EV_LOG")" "1" "1.95：首败写新事件 dns_probe_fail_context"
has "$(grep '^dns_probe_fail_context|' "$EV_LOG" | head -n 1)" "dns_probe=fail dns_fails=1 state=- pid=7777 " "1.95：context 记录首败内存态 + pid/state 缺失为 -"
has "$(grep '^dns_probe_fail_context|' "$EV_LOG" | head -n 1)" "dnslog=- dnslog_tail=- " "1.95：缺 dns.log → dnslog/dnslog_tail 均为 -"
# 第 2 次连续失败（过冷却）：重启同主上游；fails=2 < DNS_FALLBACK_AFTER=3 → 不切 force_fb
DNS_RESTART_PENDING=0
dns_probe_failed 1002
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|1|1002" "fail2：过冷却 → 请求重启 5353"
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null || true)" "" "fail2 不切 force_fb（2<3）"
has "$(cat "$EV_LOG")" "restart netmon dnsmasq (owner: netmon)" "失败日志明确 owner=netmon"
has "$(cat "$EV_LOG")" "dns_hint=1 (diagnostic only" "日志说明 hint 仅诊断、不再切顶层"
t_eq "$(grep -c 'dns_probe_restart|' "$EV_LOG")" "1" "fail2 发 dns_probe_restart"
t_eq "$(grep -c 'dns_probe_fail|' "$EV_LOG")" "1" "dns_probe_fail 只在首次失败发一次（不刷屏）"
t_eq "$(grep -c '^dns_probe_fail_context|' "$EV_LOG")" "1" "1.95：dns_probe_fail_context 只在首次失败写一次"

# 重启后宽限（1.80：grace 内任何失败都不计数/不 fallback/不重启；fails 不清零）
DNS_GRACE_UNTIL=1007
DNS_RESTART_PENDING=0
dns_probe_failed 1004
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "fail|2|0|1002" "宽限期内失败：不计数/不重启/状态不变"
has "$(cat "$EV_LOG")" "post-restart grace" "宽限期日志"
t_eq "$(grep -c 'dns_probe_restart|' "$EV_LOG")" "1" "宽限期失败不发 restart"
# 宽限期后（1008）失败：fails=2→3，冷却未到 → fallback 生效 + 强制重启（切 223.5.5.5）
dns_probe_failed 1008
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "3|1|1008" "宽限后首败（fails=3）→ force_fb + 强制重启"
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null)" "1128" "dns.force_fb = now+TTL(120)"
has "$(cat "$EV_LOG")" "dns_upstream_fallback|ttl=120" "发 dns_upstream_fallback 事件"
has "$(cat "$EV_LOG")" "upstream failover to 223.5.5.5" "日志记录上游 failover"
t_eq "$(grep -c 'dns_probe_restart|' "$EV_LOG")" "1" "fallback 重启不算新的 dns_probe_restart 事件"
# force_fb 生效期间再失败（冷却内）：不重复写/不重启
DNS_RESTART_PENDING=0
dns_probe_failed 1010
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "4|0|1008" "force_fb 生效 + 冷却内：不再重启/不重写"
t_eq "$(grep -c 'dns_upstream_fallback|' "$EV_LOG")" "1" "dns_upstream_fallback 只写一次"
# 冷却到期（距 LAST=1008 已 32s）：再次重启（force_fb 仍生效，不重写）
DNS_RESTART_PENDING=0
dns_probe_failed 1040
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "5|1|1040" "冷却到期（32s>=30s）：再次请求重启"
t_eq "$(grep -c 'dns_probe_restart|' "$EV_LOG")" "2" "第二次 dns_probe_restart"
# force_fb 过期后的失败：重新写新 expiry
DNS_RESTART_PENDING=0
dns_probe_failed 1200
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null)" "1320" "force_fb 过期后重写 now+TTL（1200+120）"
t_eq "$(grep -c 'dns_upstream_fallback|' "$EV_LOG")" "2" "第二次 dns_upstream_fallback"

# 成功：清 hint/fail、发 ok、日志带新 pid
DNS_RESTART_PENDING=0; DNS_GRACE_UNTIL=0
DNS_ANSWER="1.1.1.1 1.0.0.1"
dns_probe_succeeded 1202
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_PROBE_HINT" "ok|0|0" "成功后清 dns_probe/dns_fails/dns_hint"
has "$(cat "$EV_LOG")" "dns_probe_ok|1.1.1.1 1.0.0.1" "发 dns_probe_ok 事件"
has "$(cat "$EV_LOG")" "pid=7777" "恢复日志记录新 5353 pid"
dns_probe_succeeded 1203
t_eq "$(grep -c 'dns_probe_ok|' "$EV_LOG")" "1" "已恢复后成功不再重复发 dns_probe_ok"

# 宽限期边界：grace 内即使 fails=0 也忽略；宽限后 fail1 只计数（不重启）
DNS_RESTART_GRACE=5
DNS_GRACE_UNTIL=2005; DNS_PROBE_FAILS=0; DNS_PROBE_STATE=ok; DNS_PROBE_HINT=0; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=2000
dns_probe_failed 2002
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "ok|0|0|2000" "宽限期内首次失败：不计数/不重启/状态不变"
dns_probe_failed 2006
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_RESTART_PENDING" "fail|1|0" "宽限过后首败：只计数（fail1 不重启）"
DNS_GRACE_UNTIL=0; DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=0

# 看门狗重启进行中（<4s 标记）：主循环探针失败忽略（不计数）
_now_real=$(date +%s); printf '%s\n' "$_now_real" > "$DNS_WATCH_RESTART"
dns_probe_failed "$_now_real"
t_eq "$DNS_PROBE_STATE|$DNS_PROBE_FAILS|$DNS_RESTART_PENDING" "ok|0|0" "看门狗标记 <4s：探针失败被忽略（不计数）"
has "$(cat "$EV_LOG")" "watchdog restart in progress" "看门狗重启中忽略日志"
rm -f "$DNS_WATCH_RESTART"

# 5353 被 SIGSTOP 冻结（/proc state T）：无视 2-strike/30s 冷却立即重启
PROC="$WORK/fakeproc"; mkdir -p "$PROC/424242"
printf '424242 (dnsmasq) T 1 1 1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 1 100 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n' > "$PROC/424242/stat"
printf '424242\n' > "$NETMON_DIR/dns.pid"
DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=999999999
dns_probe_failed 1000000000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|1|1000000000" "state T（SIGSTOP）→ 无视 2-strike/30s 冷却立即 pending=1"
has "$(cat "$EV_LOG")" "process stopped/T" "日志说明 stopped/T 冷却绕过"
# T 冻结即使 fails>=2 也不切 force_fb（重启同主上游即可；换 223.5.5.5 只会多一次重启）
FF_BEFORE=$(cat "$DNS_FORCE_FB" 2>/dev/null)
DNS_PROBE_FAILS=1; DNS_PROBE_STATE=fail; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=999999999
dns_probe_failed 1000000020
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING" "2|1" "T 冻结：fails=2 仍立即 pending（冷却绕过）"
t_eq "$(cat "$DNS_FORCE_FB" 2>/dev/null)" "$FF_BEFORE" "T 冻结不写 dns.force_fb（不误切 223.5.5.5）"
# state S（进程活着但可能挂）：普通 2-strike/冷却仍生效
printf '424242 (dnsmasq) S 1 1 1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 1 100 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n' > "$PROC/424242/stat"
DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=999999999
dns_probe_failed 1000000001
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|0|999999999" "state S：fail1 不重启（2-strike）"
printf '7777\n' > "$NETMON_DIR/dns.pid"; PROC="$WORK/noproc"

# ---- 1.82：主循环 early-T 与看门狗共享 3s 占位，避免同秒重复重启 ----
PROC="$WORK/fakeproc"
printf '424242 (dnsmasq) T 1 1 1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 1 100 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n' > "$PROC/424242/stat"
printf '424242\n' > "$NETMON_DIR/dns.pid"
DNS_PROBE_STATE=ok; DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0; DNS_RESTART_PENDING=0; LAST_DNS_RESTART=0; DNS_GRACE_UNTIL=0
rm -f "$DNS_RESTART_REQ"
dns_probe_failed 3000000000
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|1|3000000000" "T fail1 → 占位成功并排重启"
t_eq "$(cat "$DNS_RESTART_REQ" 2>/dev/null)" "3000000000" "DNS_RESTART_REQ 记录请求时间"
DNS_RESTART_PENDING=0
dns_probe_failed 3000000001
t_eq "$DNS_PROBE_FAILS|$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "2|0|3000000000" "3s 内第二次 T 失败 → 占位失败，不重复排重启"
has "$(cat "$EV_LOG")" "skip duplicate" "日志记录 skip duplicate"
DNS_RESTART_PENDING=0
dns_probe_failed 3000000005
t_eq "$DNS_RESTART_PENDING|$LAST_DNS_RESTART" "1|3000000005" "超过 3s 后允许再次请求（真正失败可重试）"
# claim 原子语义：noclobber 创建；窗口内失败；窗口外重新占位
rm -f "$DNS_RESTART_REQ"
dns_restart_claim 4000000000; _c1=$?
dns_restart_claim 4000000001; _c2=$?
dns_restart_claim 4000000003; _c3=$?
t_eq "$_c1|$_c2|$_c3|$(cat "$DNS_RESTART_REQ" 2>/dev/null)" "0|1|0|4000000003" "dns_restart_claim：noclobber 占位 / 3s 内拒绝 / 过期后可再占"
rm -f "$DNS_RESTART_REQ"
printf '7777\n' > "$NETMON_DIR/dns.pid"; PROC="$WORK/noproc"

# fail_open 0↔1：换上游重启，3s 去抖（独立于探针冷却）
DNS_RESTART_PENDING=0
dns_failopen_switch 1 2000; rc=$?
t_eq "$rc|$DNS_RESTART_PENDING|$LAST_DNS_FO_RESTART" "0|1|2000" "fail_open=1 → pending=1，记录切换时间"
has "$(cat "$EV_LOG")" "dns_upstream_switch|fail_open=1" "发 dns_upstream_switch|fail_open=1"
DNS_RESTART_PENDING=0
dns_failopen_switch 0 2001; rc=$?
t_eq "$rc|$DNS_RESTART_PENDING|$LAST_DNS_FO_RESTART" "1|0|2000" "去抖内（1s<3s）的 fail_open 切换被合并，不重复重启"
DNS_RESTART_PENDING=0
dns_failopen_switch 0 2004; rc=$?
t_eq "$rc|$DNS_RESTART_PENDING|$LAST_DNS_FO_RESTART" "0|1|2004" "去抖到期（4s>=3s）后允许换上游重启"

# ============================================================ 4. dns_ctl_async：固定路径真正被执行
echo "== 4. dns_ctl_async 用 NETMON_SH 固定路径 =="
eval "$(fn "$STAB" dns_ctl_async)"
FAKE="$WORK/fakebin/netmon.sh"
cat > "$FAKE" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >> "$WORK/async.calls"
EOF
rm -f "$WORK/async.calls"
NETMON_SH="$FAKE"
# 本地 Git Bash 没有 setsid；用 shell function 顶上（子 shell 继承函数）
setsid() { "$@"; }
dns_ctl_async restart
i=0
while [ "$i" -lt 30 ] && [ ! -s "$WORK/async.calls" ]; do
  sleep 0.1 2>/dev/null || sleep 1
  i=$((i + 1))
done
t_eq "$(cat "$WORK/async.calls" 2>/dev/null)" "dns restart" "dns_ctl_async restart 真的调用 fake netmon.sh dns restart（不是 sh 1）"
rm -f "$WORK/async.calls"
dns_ctl_async on
i=0
while [ "$i" -lt 30 ] && [ ! -s "$WORK/async.calls" ]; do
  sleep 0.1 2>/dev/null || sleep 1
  i=$((i + 1))
done
t_eq "$(cat "$WORK/async.calls" 2>/dev/null)" "dns on" "dns_ctl_async on 同样走固定路径"

# ============================================================ 5. wake 文件
echo "== 5. sleep_loop / wake 文件 =="
eval "$(fn "$STAB" sleep_loop)"
AH_STATE_DIR="$WORK/state"
CELL_CPU_REQ="$WORK/state/no-such-cell-req"

: > "$AH_STATE_DIR/wake"
st=$(date +%s)
sleep_loop 2
en=$(date +%s)
if [ $((en - st)) -le 1 ]; then t_ok "wake 已存在：sleep_loop 2 立即返回（${en}−${st}≤1s）"; else t_bad "wake 已存在但 sleep_loop 仍睡满 $((en - st))s"; fi
rm -f "$AH_STATE_DIR/wake"

( sleep 0.5 2>/dev/null || sleep 1; : > "$AH_STATE_DIR/wake" ) &
st=$(date +%s)
sleep_loop 2
en=$(date +%s)
if [ $((en - st)) -le 1 ]; then t_ok "wake 中途出现：sleep_loop 2 提前醒来（${en}−${st}≤1s）"; else t_bad "wake 中途出现但 sleep_loop 仍睡满 $((en - st))s"; fi
rm -f "$AH_STATE_DIR/wake"
wait 2>/dev/null

has "$STAB_SRC" 'rm -f "$AH_STATE_DIR/wake"' "主循环开头消费 wake（rm -f）"
has "$STAB_SRC" 'WOKE=1' "wake 触发 WOKE=1"
has "$STAB_SRC" 'PROBE_TS=$now; DNS_PROBE_TS=0; PATH_TS=0; LAST_NC_TS=0' "wake 立即触发 DNS/路径探针与对账；VPN 探针推迟≤2s（不挡 DNS 复探）"
has "$STAB_SRC" '_max=$((_s * 4))' "sleep_loop 0.25s 片（1.79；wake 响应 ≤0.25s）"
has "$STAB_SRC" 'sleep 0.25 2>/dev/null || sleep 1' "sleep_loop 用 0.25s sleep"
has "$STAB_SRC" '[ -f "$AH_STATE_DIR/wake" ] && return 0' "sleep_loop 检查 wake 并提前返回"

# ============================================================ 6. dns_kill / dns_restart 快恢复形状
echo "== 6. dns_kill / dns_restart 快恢复 =="
DK=$(fn "$NETMON" dns_kill)
DR=$(fn "$NETMON" dns_restart)
DW=$(fn "$NETMON" dns_wait_ready)
DS=$(fn "$NETMON" dns_start)
has "$DK" "kill -CONT" "dns_kill 先 CONT（SIGSTOP 进程）"
has "$DK" "kill -TERM" "dns_kill 再 TERM"
has "$DK" "kill -KILL" "dns_kill 兜底 KILL"
has "$DK" '"$i" -lt 10' "dns_kill TERM/KILL 等待 ≤10×0.05s=0.5s（1.79 收紧）"
has "$DK" 'sleep 0.05' "dns_kill 用 0.05s 轮询（冻结恢复 ≤5s）"
has "$DK" 'sleep 0.05 2>/dev/null || sleep 0.2' "dns_kill 保留无小数 sleep 的兜底（0.2s）"
lacks "$DR" 'sleep 0.2' "dns_restart 去掉旧 0.2s 空等"
lacks "$DR" 'sleep 1' "dns_restart 不再固定 sleep 1"
has "$DR" 'rm -f "$DNSFIFO" "$DNSFB"' "dns_restart 清 FIFO/fallback 记录"
has "$DW" 'sleep 0.05' "dns_wait_ready 轮询 0.05s（1.79）"
has "$DW" '"$i" -lt 36' "dns_wait_ready 上限仍 36×0.05s=1.8s"
has "$DS" 'dns_wait_ready' "dns_start 用 dns_wait_ready 等端口就绪"
lacks "$DS" 'dns_spawn "$addr" "$up"; sleep 1' "dns_start 不再 dns_spawn 后固定 sleep 1"
has "$DS" 'upstream $up, fallback $fb, engine $(dns_engine_label) [$DNSMASQ_BIN]' "dns_start 日志标明引擎/备上游"

# ---- 1.79：冻结恢复 ≤5s 的四个改动 ----
has "$STAB_SRC" 'DNS_PROBE_EVERY=${DNS_PROBE_EVERY:-1}' "stabilityd 默认 DNS_PROBE_EVERY=1（1s 探针）"
has "$(cat "$ROOT/config.conf.example")" "DNS_PROBE_EVERY=1" "example DNS_PROBE_EVERY=1"
has "$(awk -F '\t' '$1 == "DNS_PROBE_EVERY" { print $1 "=" $4 }' "$ROOT/conf/config.schema.tsv")" "DNS_PROBE_EVERY=1" "schema DNS_PROBE_EVERY 默认 1"
has "$STAB_SRC" 'DNS_PROBE_RAW="$out"' "dns_probe_once 记录原始输出（区分超时/答错）"
has "$STAB_SRC" 'dns5353_stopped()' "有 dns5353_stopped（/proc stat state T/t）"
has "$STAB_SRC" 'DNS_PROC_STOPPED=1' "主循环计算 DNS_PROC_STOPPED"
has "$STAB_SRC" 'elif [ "$DNS_PROC_STOPPED" = 1 ]; then' "state T → 不等 dig 1s 超时，立即 dns_probe_failed"
has "$STAB_SRC" "process stopped/T) → immediate restart (cooldown bypass" "stopped/T 冷却绕过日志"
has "$STAB_SRC" 'DNS_RESTART_GRACE=${DNS_RESTART_GRACE:-5}' "重启后 5s 探针宽限（冷缓存首查 >1s 不误切 force_fb）"
has "$STAB_SRC" 'post-restart grace' "宽限期忽略首次失败日志"
has "$STAB_SRC" 'DNS_GRACE_UNTIL=$((now + DNS_RESTART_GRACE))' "重启时设 grace deadline"
lacks "$STAB_SRC" 'DNS_PROBE_FAILS=0     # 重启后重新计数' "重启不再清零 fails（宽限后首败可触发 force_fb）"
has "$STAB_SRC" '1.80：**不清零 DNS_PROBE_FAILS**' "注释说明不清零原因"
has "$STAB_SRC" 'for _attempt in 1 2; do' "1.80 非 T 失败先 0.3s 复检一次（2 attempts）"
has "$STAB_SRC" '[ "$_attempt" = 1 ] && { sleep 0.3 2>/dev/null || sleep 1; }' "首次失败后 sleep 0.3s 复检"
has "$STAB_SRC" 'if [ "$now" -lt "$DNS_GRACE_UNTIL" ]; then' "grace 内任何失败都忽略（不再要求 fails=0）"
has "$STAB_SRC" 'dns_stop_watch_loop()' "独立 5353 冻结看门狗函数（不阻塞于 VPN curl）"
has "$STAB_SRC" 'dns_stop_watch_loop &' "启动后台冻结看门狗"
has "$STAB_SRC" 'DNS_WATCH_PID=$!' "记录看门狗 pid（trap 清理）"
has "$STAB_SRC" 'dns.watch_restart' "看门狗写 dns.watch_restart 标记，主循环避免重复重启"
has "$STAB_SRC" 'if [ $((now - _wr)) -lt 4 ]; then' "主循环看到看门狗标记（<4s）只设 grace 不重复排重启"
has "$STAB_SRC" 'dns_watch_trigger()' "看门狗统一触发函数（T 与 S 挂死共用）"
has "$STAB_SRC" 'dns_restart_claim()' "1.82：共享 3s 重启占位函数"
has "$STAB_SRC" 'set -C; printf' "1.82：set -C noclobber 原子占位"
has "$STAB_SRC" 'DNS_RESTART_REQ="$NETMON_DIR/dns.restart_req"' "1.82：dns.restart_req 共享占位文件"
has "$STAB_SRC" 'restart already requested within ${DNS_RESTART_CLAIM_WINDOW}s; skip duplicate' "主循环：重复重启请求跳过日志"
has "$STAB_SRC" 'dnsstop-watch: restart already requested within' "看门狗：重复触发跳过日志"
has "$STAB_SRC" 'dns_restart_claim "$now" >/dev/null 2>&1 || :' "fail_open 切换也写占位（防看门狗重复）"
has "$STAB_SRC" 'state=T' "看门狗 T 触发原因"
has "$STAB_SRC" 'recvq=${q}B/${hi}checks (S-hang?)' "看门狗 S 挂死触发原因（Recv-Q）"
has "$STAB_SRC" 'dns_udp_recvq()' "dns_udp_recvq：读 5353 UDP Recv-Q"
has "$STAB_SRC" 'DNS_WATCH_Q_BYTES=${DNS_WATCH_Q_BYTES:-512}' "Recv-Q 阈值默认 512B"
has "$STAB_SRC" 'DNS_WATCH_Q_CHECKS=${DNS_WATCH_Q_CHECKS:-4}' "Recv-Q 连续 4 次（0.5s×4≈2s）"
has "$STAB_SRC" 'hi=$((hi + 1))' "Recv-Q 持续高计数"
has "$STAB_SRC" 'dns_tether_running()' "看门狗检测系统 dns_tether 重生"
has "$STAB_SRC" 'dnsstop-watch: system dns_tether reappeared → dhcpdns ensure' "tether guard 日志"
has "$STAB_SRC" 'DNS_TETHER_GUARD_EVERY=${DNS_TETHER_GUARD_EVERY:-8}' "tether guard 每 ~2s"
has "$STAB_SRC" 'DNS_TETHER_SCAN' "tether 检测：pgrep 可用且无匹配时直接返回，不再全扫 /proc（1.81 修 load 飙升）"
has "$STAB_SRC" 'timeout 15 sh "$MODDIR/tools/dhcpdns.sh" ensure' "tether guard 调 dhcpdns ensure（先写 DHCP DNS 再停）"
has "$STAB_SRC" '[ "${NETMON:-1}" = "1" ] && [ "${NETMON_DNS:-1}" = "1" ]' "tether guard 仅在 NETMON_DNS=1 时生效（关闭代理不碰 tether）"
has "$STAB_SRC" '[ ! -f /data/local/tmp/ah_dhcpdns.native ]' "tether guard 在 native DNS 模式（抑制文件）下跳过"
has "$STAB_SRC" 'dns_probe_fail_context()' "1.95：首次探针失败只读上下文函数"
has "$STAB_SRC" 'event dns_probe_fail_context "$_detail"' "1.95：写新事件 dns_probe_fail_context"
has "$STAB_SRC" 'log "⚠ dns_probe_fail: ctx $_detail"' "1.95：写一行 ctx 日志（与 event 同串）"
# 1.96（阶段 2g）：DNS 探针状态机 Go 优先 + 旧 shell 回落（旧代码保留；本文件第 3 节只覆盖旧分支）。
has "$STAB_SRC" 'dns_state_go()' "1.96：stabilityd 新增 dns_state_go 助手"
has "$STAB_SRC" '"${MODDIR:-}/bin/ah-netd" dnsstate --result fail --now "$now"' "1.96：失败走 ah-netd dnsstate --result fail"
has "$STAB_SRC" '"${MODDIR:-}/bin/ah-netd" dnsstate --result ok --now "$now"' "1.96：成功走 ah-netd dnsstate --result ok"
has "$STAB_SRC" 'timeout 10 "${MODDIR:-}/bin/ah-netd" dnsstate' "1.96：dnsstate 外层 timeout 10 兜底"
has "$STAB_SRC" 'while IFS='"'"'='"'"' read -r k v' "1.96：解析 18 行 KV（IFS='='）"
has "$STAB_SRC" 'if [ "${DNS_STATE_GO:-1}" = 1 ] && command -v dns_state_go >/dev/null 2>&1 && [ -x "${MODDIR:-}/bin/ah-netd" ]; then' "1.96：DNS_STATE_GO 默认 1 + helper/可执行守卫"
has "$STAB_SRC" 'dns_state_go fail "$now" "$_stopped"' "1.96：dns_probe_failed 调 Go 状态机（含 T 状态）"
has "$STAB_SRC" 'dns_state_go ok "$now"' "1.96：dns_probe_succeeded 调 Go 状态机"
has "$STAB_SRC" 'case "$DNS_STATE_GO_ACTION" in' "1.96：按 Go action 分派 grace/watch_restart/fail"
has "$STAB_SRC" 'DNS_PROBE_STATE=$DNS_STATE_GO_NEW_STATE' "1.96：Go new_state 落值"
has "$STAB_SRC" 'DNS_PROBE_FAILS=$DNS_STATE_GO_NEW_FAILS' "1.96：Go new_fails 落值"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_FIRST_FAIL" = 1 ]; then' "1.96：首败事件/context 由 Go first_fail 驱动"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_HINT_CHANGED" = 1 ]; then' "1.96：hint 事件/日志由 Go hint_changed 驱动"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_NEED_CLAIM" = 1 ] && ! dns_restart_claim "$now"; then' "1.96：claim 去重由 Go need_claim 驱动"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_RESTART" = 1 ]; then' "1.96：重启动作由 Go restart 驱动"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_FORCE_FB" = 1 ]; then' "1.96：force_fb 写入由 Go force_fb 驱动"
has "$STAB_SRC" '_exp=$DNS_STATE_GO_FORCE_FB_EXP' "1.96：force_fb expiry 用 Go 输出"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_OK_EVENT" = 1 ]; then' "1.96：dns_probe_ok 事件由 Go ok_event 驱动"
has "$STAB_SRC" 'if [ "$DNS_STATE_GO_OK_LOG" = 1 ]; then' "1.96：60s ok 日志由 Go ok_log 驱动"
has "$STAB_SRC" 'DNS_STATE_GO_FIRST_FAIL' "1.96：临时结果变量 DNS_STATE_GO_*"
has "$STAB_SRC" '126|127) return 1 ;; # 不可执行/找不到（旧 bin、非 Linux 等）→ 回落旧 shell' "1.96：dnsstate 不可执行 126/127 回落"
has "$(cat "$ROOT/src/ahnetd/dnsstate.go")" 'decideDNSState' "1.96：纯 Go 状态机 decideDNSState 存在"
has "$(cat "$ROOT/src/ahnetd/dnsstate.go")" 'force_fb_exp=%d' "1.96：dnsstate 输出 force_fb_exp KV"
has "$(cat "$ROOT/src/ahnetd/main.go")" 'case "dnsstate":' "1.96：main.go 注册 dnsstate 子命令"
has "$STAB_SRC" 'DNS_RESTART_AFTER=${DNS_RESTART_AFTER:-2}' "1.96：DNS_RESTART_AFTER 默认 2 未改"
has "$STAB_SRC" 'DNS_HINT_AFTER=${DNS_HINT_AFTER:-1}' "1.96：DNS_HINT_AFTER 默认 1 未改"
has "$STAB_SRC" 'DNS_FALLBACK_AFTER=${DNS_FALLBACK_AFTER:-3}' "1.96：DNS_FALLBACK_AFTER 默认 3 未改"
has "$STAB_SRC" 'recvq=$_q wchan=$_wchan ' "1.95：context 含 recvq（0 为有效读数）/wchan"
has "$STAB_SRC" 'dnslog=$_dlg dnslog_tail=$_dtail ' "1.95：context 含 dnslog 大小/末尾 dnslog_tail"
has "$STAB_SRC" '[ "$DNS_PROBE_FAILS" = 1 ] && event dns_probe_fail "$DNS_PROBE_NAME"' "1.95：旧 dns_probe_fail 事件/detail 仍原样"
has "$STAB_SRC" 'dns.watch_go' "1.84：shell 看门狗读 Go 心跳文件（ah_net/dns.watch_go）"
has "$STAB_SRC" 'if [ "$hb" -gt 0 ]' "1.84：心跳新鲜时 shell 看门狗退避（只 sleep）"
has "$STAB_SRC" 'i=0; hi=0' "1.84：退避时重置节奏，Go 消失后 shell 立即接管"
has "$STAB_SRC" 'if [ -z "$last" ] && [ -f "$f" ]' "1.84：损坏/空 claim 占位文件视为陈旧并清理（防 set -C 永久失败）"
has "$STAB_SRC" 'decide_run()' "1.85：决策表封装 decide_run（Go 优先、shell 兜底）"
has "$STAB_SRC" '"$MODDIR/bin/ah-netd" decide "$@"' "1.85：优先调用 ah-netd decide"
has "$STAB_SRC" 'DECIDE_GO' "1.85：DECIDE_GO=0 可强制 shell 决策表"
has "$STAB_SRC" 'out=$(decide_run vpn="$HEALTH_STATE"' "1.85：主循环用 decide_run（Go/shell 同结果）"
has "$STAB_SRC" 'if [ "$DNS_PROC_STOPPED" = 1 ]; then' "主循环在 VPN 探针前处理 T 冻结（避免 curl 拖延重启）"
has "$STAB_SRC" '      PROBE_TS=$now' "T 冻结时把本轮 VPN 探针推迟（不挡立即重启）"
has "$STAB_SRC" 'if [ "$DNS_PROBE_FAILS" -ge "$DNS_FALLBACK_AFTER" ] && [ "$_stopped" != 1 ]; then' "T 冻结不触发 force_fb"
has "$STAB_SRC" 'if [ "$_stopped" = 1 ] || { [ "$DNS_PROBE_FAILS" -ge "$DNS_RESTART_AFTER" ] && [ $((now - LAST_DNS_RESTART)) -ge "$DNS_RESTART_COOLDOWN" ]; }; then' "T 冻结无视 2-strike/冷却；普通失败需 ≥2 次且过冷却"
has "$STAB_SRC" 'elif [ -n "$DNS_PROBE_RAW" ] && dns_probe_once 5353 "+tcp"' "UDP 超时不再白等 TCP（仅答错才试 +tcp）"
has "$STAB_SRC" '"$MODDIR/bin/ah-netd" dnsprobe' "1.86：单次探测执行优先 Go ah-netd dnsprobe（阶段 2b）"
has "$STAB_SRC" 'DNS_PROBE_GO' "1.86：DNS_PROBE_GO=0 可强制回落 dig"
has "$STAB_SRC" '126|127) : ;;' "1.86：Go 不可执行（非 Linux/旧 bin）回落 dig"
has "$STAB_SRC" '--timeout 1s $tcpflag' "1.86：Go 探测传 timeout/tcp 标志"
has "$STAB_SRC" 'out=$(timeout 2 "$DNS_DIG"' "1.86：dig 回落路径保留"
has "$STAB_SRC" '[ "$DNS_PROBE_EVERY" -le 1 ] && _loop_sleep=1' "DNS 探针 1s 时健康拍也 1s 循环"
has "$STAB_SRC" 'sleep_loop "$_loop_sleep"' "主循环使用 _loop_sleep"
# 1.95（阶段 2f）：sleep_loop Go wakewait 优先 + 旧 0.25s 循环回落
has "$STAB_SRC" 'wakewait_go()' "sleep_loop 有 wakewait_go 助手"
has "$STAB_SRC" 'wakewait --wake-file "$AH_STATE_DIR/wake"' "wakewait_go 传 --wake-file wake"
has "$STAB_SRC" '--also-file "${CELL_CPU_REQ:-}"' "wakewait_go 传 --also-file CELL_CPU_REQ"
has "$STAB_SRC" 'WAKEWAIT_GO:-1' "WAKEWAIT_GO 默认 1（可 =0 强制旧循环）"
has "$STAB_SRC" 'if wakewait_go "$_s"; then return 0; fi' "sleep_loop Go 成功即 return（不重复等）"
has "$NETMON_SRC" 'dns_wake()' "netmon 有 dns_wake 帮助函数"
has "$NETMON_SRC" 'dns_wake   # 重启完成立刻唤醒 stabilityd 复探' "dns_start 成功后调 dns_wake"
has "$NETMON_SRC" '$wd/wake.$$' "dns_wake 原子写 AH_STATE_DIR/wake"
has "$NETMON_SRC" 'dns_split_domains | awk' "dns_split_args 改 awk 一次输出（去掉 186 次 shell 循环，重启 ~2.5s→~1s）"
has "$NETMON_SRC" '; done` 在 186 个国内域名上' "注释记录 dns_split_args 性能原因"
has "$NETMON_SRC" 'DNS_FAST=1' "dns_restart 标记 DNS_FAST=1（跳过 dedupe/重复 procs 扫描）"
has "$NETMON_SRC" '[ "${DNS_FAST:-0}" = 1 ] || dns_dedupe' "dns_start 快路径跳过 dedupe"

# ---- 7. dns_probe_once：超时(rc!=0) 不设 RAW → 主循环跳过 +tcp；答错(rc=0)才试 TCP ----
echo "== 7. dns_probe_once：超时 vs 答错 的 RAW 语义 =="
eval "$(fn "$STAB" dns_answer_ok)"
eval "$(fn "$STAB" dns_probe_once)"
FAKE_DIG="$WORK/fake-dig"
cat > "$FAKE_DIG" <<'EOF'
#!/bin/sh
echo ";; communications error to 192.168.1.1#5353: timed out"
echo ";; no servers could be reached"
exit 9
EOF
chmod +x "$FAKE_DIG"
DNS_DIG="$FAKE_DIG"; ALIAS=192.168.1.1; DNS_PROBE_NAME=one.one.one.one; DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"
DNS_PROBE_RAW="sentinel"
dns_probe_once 5353; rc=$?
t_ne "$rc" "0" "dig rc=9（超时）→ dns_probe_once 失败"
t_eq "$DNS_PROBE_RAW" "" "超时（rc!=0）→ DNS_PROBE_RAW 为空（主循环跳过 +tcp，省 1s）"
cat > "$FAKE_DIG" <<'EOF'
#!/bin/sh
echo "157.240.7.20"
exit 0
EOF
DNS_PROBE_RAW=""
dns_probe_once 5353; rc=$?
t_ne "$rc" "0" "rc=0 但答错（投毒 IP）→ 失败"
t_eq "$DNS_PROBE_RAW" "157.240.7.20" "答错（rc=0）→ DNS_PROBE_RAW 非空（主循环会再试 +tcp）"

# 配置默认（1.80）：非 T 连续 2 次失败才重启；fallback 3 次
has "$(cat "$ROOT/config.conf.example")" "DNS_RESTART_AFTER=2" "config.conf.example DNS_RESTART_AFTER=2"
has "$(awk -F '\t' '$1 == "DNS_RESTART_AFTER" { print $1 "=" $4 }' "$ROOT/conf/config.schema.tsv")" "DNS_RESTART_AFTER=2" "schema DNS_RESTART_AFTER 默认 2"
has "$STAB_SRC" 'DNS_RESTART_AFTER=${DNS_RESTART_AFTER:-2}' "stabilityd 默认 DNS_RESTART_AFTER=2"
has "$STAB_SRC" 'DNS_FALLBACK_AFTER=${DNS_FALLBACK_AFTER:-3}' "stabilityd 默认 DNS_FALLBACK_AFTER=3（2 次重启后仍失败才切上游）"

# ---- 8. S 挂死 Recv-Q 助手 & tether 重生检测（假 ss / 假 /proc）----
echo "== 8. dns_udp_recvq / dns_tether_running =="
eval "$(fn "$STAB" dns_udp_recvq)"
eval "$(fn "$STAB" dns_tether_running)"
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/ss" <<'EOF'
#!/bin/sh
cat <<'SS'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
UNCONN 0 0 0.0.0.0:5353 0.0.0.0:*
UNCONN 1024 0 192.168.1.1:5353 0.0.0.0:* users:(("dnsmasq",pid=123,fd=5))
SS
EOF
chmod +x "$WORK/fakebin/ss"
_oldpath="$PATH"; PATH="$WORK/fakebin:$PATH"
t_eq "$(dns_udp_recvq)" "1024" "dns_udp_recvq 从 ss -lun 取 192.168.1.1:5353 的 Recv-Q"
cat > "$WORK/fakebin/ss" <<'EOF'
#!/bin/sh
printf '%s\n' 'UNCONN 0 0 192.168.1.1:5353 0.0.0.0:*'
EOF
t_eq "$(dns_udp_recvq)" "0" "Recv-Q 0 → 返回 0"
PATH="$_oldpath"
# tether 重生检测：只认 dnsmasq --user dns_tether / --listen-mark
# 1.81：有 pgrep 时不会走 $PROC 扫描（避免设备每 2s 全扫 ~1000 进程）；测试用 DNS_TETHER_SCAN=1 强制扫描
DNS_TETHER_SCAN=1
PROC="$WORK/tproc"; mkdir -p "$PROC/501" "$PROC/503"
printf '%s\n' '/system/bin/dnsmasq --no-daemon --port=5353 --user=root ' > "$PROC/501/cmdline"
printf '%s\n' '/system/bin/sleep 100 ' > "$PROC/503/cmdline"
t_ne "$(dns_tether_running; echo $?)" "0" "只有 5353/root 时 dns_tether_running 为假"
mkdir -p "$PROC/502"; printf '%s\n' '/system/bin/dnsmasq --listen-mark 0xf0063 ' > "$PROC/502/cmdline"
t_eq "$(dns_tether_running; echo $?)" "0" "--listen-mark 形状 → dns_tether_running 为真"
PROC="$WORK/noproc"
DNS_TETHER_SCAN=0

# ---- 9. tick_dns：旧 2.51 与 2.93 日志格式都入库（query/reply/cached + dnsmasq[pid]:）----
echo "== 9. tick_dns 日志解析（2.51 旧 / 2.93 新）=="
eval "$(fn "$NETMON" _aw)"
eval "$(fn "$NETMON" tick_dns)"
DNST="$WORK/tickdns"; mkdir -p "$DNST"
DIR="$DNST"; DNSLOG="$DNST/dns.log"; DNSOFF="$DNST/dns.off"
cat > "$DNSLOG" <<'EOF'
dnsmasq: query[A] one.one.one.one from 192.168.1.1
dnsmasq: forwarded one.one.one.one to 198.19.255.254
dnsmasq: reply one.one.one.one is 1.0.0.1
dnsmasq: reply one.one.one.one is 1.1.1.1
dnsmasq: cached example.com is 93.184.216.34
dnsmasq: reply www.google.com is 142.251.156.119
dnsmasq[999]: cached dns.google is 8.8.8.8
dnsmasq[999]: reply dns.google is 8.8.4.4
dnsmasq: reply no-ip.example is <CNAME>
EOF
tick_dns
t_eq "$(cat "$DNST/dns.tsv" 2>/dev/null)" "1.0.0.1	one.one.one.one
1.1.1.1	one.one.one.one
93.184.216.34	example.com
142.251.156.119	www.google.com
8.8.8.8	dns.google
8.8.4.4	dns.google" "tick_dns 解析 reply/cached（旧+新+[pid]）；非 IP/CNAME 不入库"
t_eq "$(wc -l < "$DNST/dns.tsv" | tr -d ' ')" "6" "tick_dns 入 6 行"
tick_dns
t_eq "$(wc -l < "$DNST/dns.tsv" | tr -d ' ')" "6" "tick_dns 幂等：offset 生效不重复入库"
t_eq "$(cat "$DNSOFF" 2>/dev/null)" "9" "tick_dns 更新 DNSOFF=9 行"

# ---- 10. 1.82 看门狗触发前占位：3s 内已有重启请求 → 不再调 netmon ----
echo "== 10. 看门狗 dns_watch_trigger 共享占位去重 =="
cat > "$WORK/fakebin/setsid" <<'EOF'
#!/bin/sh
shift
exec "$@"
EOF
chmod +x "$WORK/fakebin/setsid"
cat > "$WORK/fake-netmon.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$WORK/watch-netmon.log"
EOF
chmod +x "$WORK/fake-netmon.sh"
_old_path2="$PATH"; PATH="$WORK/fakebin:$PATH"
_old_netmon_sh="$NETMON_SH"; NETMON_SH="$WORK/fake-netmon.sh"
DNS_WATCH_RESTART="$WORK/watch-marker"; DNS_RESTART_REQ="$WORK/watch-claim"
rm -f "$DNS_WATCH_RESTART" "$DNS_RESTART_REQ" "$WORK/watch-netmon.log"
: > "$WORK/watch-netmon.log"; : > "$EV_LOG"
_now_w=$(date +%s)
printf '%s\n' "$_now_w" > "$DNS_RESTART_REQ"
dns_watch_trigger "state=T"
t_eq "$(grep -c 'dns_stopped_watch' "$EV_LOG")" "0" "看门狗：3s 内已有请求 → 不写 dns_stopped_watch 事件"
t_eq "$(grep -c 'dns restart' "$WORK/watch-netmon.log" 2>/dev/null)" "0" "看门狗：3s 内已有请求 → 不调用 netmon"
has "$(cat "$EV_LOG")" "skip duplicate" "看门狗：日志记录 skip duplicate"
printf '%s\n' "$((_now_w - 5))" > "$DNS_RESTART_REQ"
: > "$EV_LOG"
dns_watch_trigger "state=T"
sleep 0.4
t_eq "$(grep -c 'dns_stopped_watch' "$EV_LOG")" "1" "看门狗：占位过期后可触发（写事件）"
t_eq "$(grep -c 'dns restart' "$WORK/watch-netmon.log" 2>/dev/null)" "1" "看门狗：调用 netmon dns restart 一次"
t_file "$DNS_WATCH_RESTART" "看门狗：触发时写 dns.watch_restart 标记"
PATH="$_old_path2"; NETMON_SH="$_old_netmon_sh"

# ---- 11. 2.05：正常模式 TCP fork 子进程不参与 5353 重复实例判定 ----
echo "== 11. 2.05 dns_procs 排除 TCP fork 子进程 =="
eval "$(fn "$NETMON" dns_procs_all)"
eval "$(fn "$NETMON" dns_procs)"
TCPPROC="$WORK/tcpproc"; mkdir -p "$TCPPROC/100" "$TCPPROC/101" "$TCPPROC/102"
for _tp in 100 101 102; do
  printf '/data/adb/modules/auto_hotspot/bin/dnsmasq\0--keep-in-foreground\0--port=5353\0--listen-address=192.168.1.1\0' > "$TCPPROC/$_tp/cmdline"
done
printf '100 (dnsmasq) S 1 100 100 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n' > "$TCPPROC/100/stat"
printf '101 (dnsmasq) S 100 101 101 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n' > "$TCPPROC/101/stat"
printf '102 (dnsmasq) S 1 102 102 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n' > "$TCPPROC/102/stat"
_dns_port_save="$NETMON_DNS_PORT"; _netmon_proc_save="${NETMON_PROC:-}"
NETMON_DNS_PORT=5353; NETMON_PROC="$TCPPROC"
mkdir -p "$WORK/tcpbin"
cat > "$WORK/tcpbin/pgrep" <<'EOF'
#!/bin/sh
printf '%s\n' 100 101 102
EOF
chmod +x "$WORK/tcpbin/pgrep"
_old_path_tcp="$PATH"; PATH="$WORK/tcpbin:$PATH"
t_eq "$(dns_procs_all | tr '\n' ' ')" "100 101 102 " "dns_procs_all 包含主实例与 TCP 子进程（供收尸）"
t_eq "$(dns_procs | tr '\n' ' ')" "100 102 " "dns_procs 只列主实例：排除 PPID=100 的 TCP 子进程，保留两个真主实例"
PATH="$_old_path_tcp"
NETMON_DNS_PORT="$_dns_port_save"
if [ -n "$_netmon_proc_save" ]; then NETMON_PROC="$_netmon_proc_save"; else unset NETMON_PROC; fi

t_summary
