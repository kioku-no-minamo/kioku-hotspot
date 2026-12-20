#!/system/bin/sh
# tests/test_netd.sh —— ah-netd（Go netlink 事件 daemon）与 netwatch 兼容入口的离线测试
#
# 本机（Windows）跑不了 arm64 二进制，所以不执行 bin/ah-netd；这里验证：
#   1) Go 源码 / go.mod / 构建脚本 / bin/ah-netd 存在，关键契约在源码里（NETLINK_ROUTE 组、
#      wake、PID、debounce、nextDue、netctl reconcile --force、stop/--check/--version）；
#   2) bin/ah-netd 是 ELF64 little-endian AArch64（readelf / od / xxd 任一可用时实际校验）；
#   3) tools/build-netd.sh 与 tools/netwatch.sh 通过 sh -n，构建脚本 --help 可用；
#   4) netwatch 的 shell 回退（复制到临时 MODDIR、没有 bin/ah-netd、mock ip/netctl）：
#      事件 → 原子写 wake（unix 秒）+ 调 reconcile --force + 一行日志；退出清理 pid 文件；
#      单实例（重复启动 exit 0）；stop → 进程消失 + pid 文件清理；
#   5) ah-netd / netwatch 都不直接写内核策略（只调 netctl）。
# Go 单测（src/ahnetd/main_test.go）需要 Go 工具链，不在这里强制跑；见交付说明。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"
SELF_SH=${AH_TEST_SH:-sh}
WORK="${TMPDIR:-/tmp}/ah_test_netd.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

# ============================================================================
# 1) 文件与静态契约
# ============================================================================
for f in src/ahnetd/main.go src/ahnetd/netlink_linux.go src/ahnetd/proc_linux.go \
         src/ahnetd/netlink_other.go src/ahnetd/proc_other.go src/ahnetd/go.mod \
         src/ahnetd/main_test.go src/ahnetd/dnswatch.go src/ahnetd/dnswatch_linux.go \
         src/ahnetd/dnswatch_other.go src/ahnetd/dnswatch_test.go \
         src/ahnetd/decide.go src/ahnetd/decide_test.go \
         src/ahnetd/dnsprobe.go src/ahnetd/dnsprobe_test.go \
         src/ahnetd/dnsstate.go src/ahnetd/dnsstate_test.go \
         src/ahnetd/hotpolicy.go src/ahnetd/hotpolicy_test.go \
         src/ahnetd/daphase.go src/ahnetd/daphase_test.go \
         src/ahnetd/pathprobe.go src/ahnetd/pathprobe_test.go \
         src/ahnetd/vipprobe.go src/ahnetd/vipprobe_test.go \
         src/ahnetd/vpnstate.go src/ahnetd/vpnstate_test.go \
         src/ahnetd/wakewait.go src/ahnetd/wakewait_test.go \
         tools/build-netd.sh tools/netwatch.sh bin/ah-netd; do
  t_file "$ROOT/$f" "$f 存在"
done

SRC=$(cat "$ROOT/src/ahnetd/main.go" "$ROOT/src/ahnetd/netlink_linux.go" \
          "$ROOT/src/ahnetd/proc_linux.go" "$ROOT/src/ahnetd/dnswatch.go" \
          "$ROOT/src/ahnetd/dnswatch_linux.go" "$ROOT/src/ahnetd/dnswatch_other.go" \
          "$ROOT/src/ahnetd/decide.go" "$ROOT/src/ahnetd/dnsprobe.go" \
          "$ROOT/src/ahnetd/dnsstate.go" \
          "$ROOT/src/ahnetd/hotpolicy.go" \
          "$ROOT/src/ahnetd/daphase.go" \
          "$ROOT/src/ahnetd/pathprobe.go" "$ROOT/src/ahnetd/vipprobe.go" \
          "$ROOT/src/ahnetd/vpnstate.go" "$ROOT/src/ahnetd/wakewait.go" 2>/dev/null)

t_contains "NETLINK_ROUTE" "$SRC" "使用 NETLINK_ROUTE"
t_contains "rtmgrpLink" "$SRC" "订阅 RTMGRP_LINK"
t_contains "rtmgrpIPv4Ifaddr" "$SRC" "订阅 RTMGRP_IPV4_IFADDR"
t_contains "rtmgrpIPv4Route" "$SRC" "订阅 RTMGRP_IPV4_ROUTE"
t_contains "rtmgrpIPv4Rule" "$SRC" "订阅 RTMGRP_IPV4_RULE"
t_contains "rtmgrpIPv6Ifaddr" "$SRC" "订阅 RTMGRP_IPV6_IFADDR"
t_contains "rtmgrpIPv6Route" "$SRC" "订阅 RTMGRP_IPV6_ROUTE"
t_contains "rtmgrpIPv6Rule" "$SRC" "订阅 RTMGRP_IPV6_RULE"
t_contains "rtmNewLink" "$SRC" "识别 RTM_NEWLINK"
t_contains "rtmDelRule" "$SRC" "识别 RTM_DELRULE"
t_contains "evResync" "$SRC" "ENOBUFS/畸形消息 → resync 全量对账"
t_contains "defaultDebounceMS    = 400" "$SRC" "默认去抖 400ms（0.3–0.5s 区间）"
t_contains "defaultMaxDelayMS    = 1500" "$SRC" "连续事件最长等待 1.5s（防饿死）"
t_contains "defaultMinIntervalMS = 1000" "$SRC" "触发冷却 ≥1s（防日志/对账风暴）"
t_contains "nextDue" "$SRC" "去抖/最长等待/冷却的合并调度"
t_contains "AH_WAKE" "$SRC" "wake 文件可由 AH_WAKE 覆盖"
t_contains "AH_STATE_DIR" "$SRC" "wake 默认跟随 AH_STATE_DIR/ah_state"
t_contains "AH_NETCTL" "$SRC" "netctl 可由 AH_NETCTL 覆盖"
t_contains "AH_MODDIR" "$SRC" "MODDIR 可由 AH_MODDIR 覆盖"
t_contains "NETWATCH_PID" "$SRC" "兼容 NETWATCH_PID"
t_contains "NETWATCH_LOG" "$SRC" "兼容 NETWATCH_LOG"
t_contains '"reconcile", "--force"' "$SRC" "只调用 netctl reconcile --force"
t_contains "writeWakeFile" "$SRC" "原子更新 wake（temp + rename）"
t_contains "runStop" "$SRC" "提供 stop CLI"
t_contains "signal.NotifyContext" "$SRC" "TERM/INT 信号清理"
t_contains "Setpgid" "$SRC" "netctl 子进程独立进程组（可整组终止）"
t_contains "already running" "$SRC" "重复启动检查（pid + cmdline）"
t_contains "oom_score_adj" "$SRC" "OOM score -900（可选）"
t_contains "parseUTCOffset" "$SRC" "日志本地时区：解析 date +%z 的 ±HHMM 偏移"
t_contains '"+%z"' "$SRC" "日志本地时区：启动时用 date +%z 探测（不依赖 zoneinfo）"
t_contains "time.FixedZone" "$SRC" "日志本地时区：time.Local 用固定偏移"
t_contains "applyLocalTimezone()" "$SRC" "常驻启动在写首行 [netd] 日志前应用本地时区"

# 1.84：5353 DNS 看门狗迁入 Go（阶段 1）+ 心跳/shell 兜底。
t_contains "go runDNSWatch" "$SRC" "ah-netd 启动 Go DNS 看门狗 goroutine"
t_contains "AH_DNS_WATCH" "$SRC" "AH_DNS_WATCH=0 可关闭 Go 看门狗（shell 兜底接管）"
t_contains "dns.watch_go" "$SRC" "Go 写心跳 ah_net/dns.watch_go"
t_contains "dns.restart_req" "$SRC" "共享 3s 去重占位 dns.restart_req"
t_contains "dns_stopped_watch" "$SRC" "触发写 dns_stopped_watch 事件"
t_contains "dnsstop-watch: 5353 pid=" "$SRC" "触发日志沿用 stabilityd dnsstop-watch 措辞"
t_contains "system dns_tether reappeared" "$SRC" "tether guard 日志/语义与 shell 一致"
t_contains "(S-hang?)" "$SRC" "S 挂死 reason 文案一致"
t_contains "state=T" "$SRC" "T 冻结 reason 文案一致"
t_contains "readUDPRecvQFrom" "$SRC" "直接读 /proc/net/udp 的 rx_queue（不再 fork ss/awk）"
t_contains 'Join(procRoot, "net", "udp")' "$SRC" "读 fake/real procRoot 的 net/udp（可单测）"
t_contains "tetherRunningInProc" "$SRC" "扫 /proc cmdline 找 dns_tether（不再 fork pgrep）"
t_contains "O_EXCL" "$SRC" "claim 使用 O_EXCL（等效 set -C）"
t_contains "startDetachedProcess" "$SRC" "netmon dns restart 用 setsid detached"
t_contains "dnswatch started" "$SRC" "启动日志 dnswatch started（设备可验证）"
t_contains "dnswatch stopped" "$SRC" "退出清理心跳并打 dnswatch stopped"
t_contains "dnsWatchClaimWindow" "$SRC" "claim 窗口常量与 shell 一致（3s）"
t_contains "dnsWatchHeartbeatFresh" "$SRC" "心跳新鲜阈值常量"
t_contains "noteSHangBurst" "$SRC" "1.87：S-hang 突发（3 次/300s）升级逻辑"
t_contains "S-hang burst" "$SRC" "1.87：突发升级日志"
t_contains "dns.force_fb" "$SRC" "1.87：突发升级写 dns.force_fb（复用既有 force_fb 机制）"
t_contains "reason=shang_burst" "$SRC" "1.87：突发升级事件 detail 标记"
t_contains "dnsWatchSHangBurstCount" "$SRC" "1.87：突发计数常量"
t_contains "dnsWatchSHangBurstCount  = 2" "$SRC" "1.89：突发阈值下调 2 次/5min（docs/42 strict-order lab）"
t_contains "dnsWatchConfigActive" "$SRC" "1.91：Go 看门狗实时 config gate（NETMON_DNS=0 不触发）"
t_contains 'if dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS)' "$SRC" "1.91：每次 tick 重读 config 的 NETMON/NETMON_DNS"
t_contains "dns_watch_context" "$SRC" "1.92：dnswatch 触发写 dns_watch_context 事件"
t_contains "dnslog_tail=" "$SRC" "1.95：dns_watch_context 在既有字段末尾追加 dnslog_tail="
t_contains "readDNSLogTailFrom" "$SRC" "1.95：dnslog_tail 只读读取 helper（空/缺文件 → -）"
t_contains "dnsLogTailTokens" "$SRC" "1.95：dnslog_tail 压缩/截断 helper（最后 3 条 / 160 字节）"
t_contains "dnsWatchLogTailLines" "$SRC" "1.95：dnslog_tail 最多 3 条常量"
t_contains "dnsWatchLogTailMax" "$SRC" "1.95：dnslog_tail 160 字节上限常量"
t_contains 'case "decide":' "$SRC" "1.85：ah-netd decide 子命令（决策表入 Go，阶段 2a）"
t_contains "runDecideCLI" "$SRC" "决策表 CLI 入口"
t_contains '"fail_open=%d' "$SRC" "Go 决策表输出 fail_open（与 decide.sh 同格式）"
t_contains "dns_failover=" "$SRC" "Go 决策表输出 dns_failover"
t_contains "fail_open:vpn_down>=" "$SRC" "Go 决策表 note 文案与 shell 一致"
t_contains "fail_open:latch(vpn=" "$SRC" "Go latch note 文案与 shell 一致"
t_contains 'case "dnsprobe":' "$SRC" "1.86：ah-netd dnsprobe 子命令（探测执行入 Go，阶段 2b）"
t_contains "runDNSProbeCLI" "$SRC" "DNS 探测 CLI 入口"
t_contains "buildDNSQuery" "$SRC" "Go 构造 A/IN DNS 查询"
t_contains "parseDNSResponse" "$SRC" "Go 解析响应 A 记录（含压缩指针/CNAME 跳过）"
t_contains "probeDNS" "$SRC" "Go UDP/TCP 探测"
t_contains '"udp"' "$SRC" "支持 UDP 探测"
t_contains "--tcp" "$SRC" "支持 TCP 重试"
t_contains "--timeout" "$SRC" "可配单次超时（默认 1s）"
t_contains "--rtt" "$SRC" "1.88：dnsprobe --rtt 输出上游 RTT（dns-rtt.sh 采样用）"
t_contains "rtt_ms=" "$SRC" "1.88：rtt_ms=<ms> 写 stderr，不污染 A 记录 stdout"
t_contains 'case "pathprobe":' "$SRC" "1.93：ah-netd pathprobe 子命令（路径探针入 Go，阶段 2d）"
t_contains "runPathProbeCLI" "$SRC" "路径探针 CLI 入口"
t_contains "path_ok=%d" "$SRC" "Go 路径探针输出 path_ok（4 行 KV）"
t_contains 'case "vipprobe":' "$SRC" "1.93：ah-netd vipprobe 子命令（VIP 探针入 Go，阶段 2d）"
t_contains "runVIPProbeCLI" "$SRC" "VIP 探针 CLI 入口"
t_contains "vip_ok=%d" "$SRC" "Go VIP 探针输出 vip_ok（3 行 KV）"
t_contains 'case "vpnstate":' "$SRC" "1.94：ah-netd vpnstate 子命令（VPN 健康状态机入 Go，阶段 2e）"
t_contains "runVPNStateCLI" "$SRC" "VPN 状态机 CLI 入口"
t_contains "health_state=%s" "$SRC" "Go VPN 状态机输出 health_state（3 行 KV）"
t_contains "vpnStateTransition" "$SRC" "VPN 健康状态纯转移函数"
t_contains "vpnstate   VPN health state machine" "$SRC" "usage 说明 vpnstate"
t_contains 'case "wakewait":' "$SRC" "1.95：ah-netd wakewait 子命令（wake 等待入 Go，阶段 2f）"
t_contains "runWakeWaitCLI" "$SRC" "wake 等待 CLI 入口"
t_contains "woke=%d" "$SRC" "Go wakewait 输出 woke KV"
t_contains "wakewait   wait for wake file" "$SRC" "usage 说明 wakewait"
t_contains 'case "dnsstate":' "$SRC" "1.96：ah-netd dnsstate 子命令（DNS 探针状态机入 Go，阶段 2g）"
t_contains "runDNSStateCLI" "$SRC" "DNS 状态机 CLI 入口"
t_contains "decideDNSState" "$SRC" "DNS 探针状态机纯函数"
t_contains "dnsStateDecision" "$SRC" "DNS 状态机决策结构"
t_contains "dnsActionGrace" "$SRC" "Go DNS 状态机 grace 动作"
t_contains "dnsActionWatchRestart" "$SRC" "Go DNS 状态机看门狗忽略动作"
t_contains "dnsRestartStopped" "$SRC" "Go DNS 状态机 T 立即重启类型"
t_contains "defaultDNSRestartAfter" "$SRC" "Go DNS 状态机 2-strike 默认阈值"
t_contains "defaultDNSFallbackAfter" "$SRC" "Go DNS 状态机 fallback 默认阈值"
t_contains "dnsWatchIgnoreWindow" "$SRC" "Go DNS 状态机看门狗 <4s 忽略常量"
t_contains "action=%s" "$SRC" "Go DNS 状态机输出 action KV"
t_contains "new_fails=%d" "$SRC" "Go DNS 状态机输出 new_fails KV"
t_contains "restart_kind=%s" "$SRC" "Go DNS 状态机输出 restart_kind KV"
t_contains "need_claim=%d" "$SRC" "Go DNS 状态机输出 need_claim KV"
t_contains "force_fb_exp=%d" "$SRC" "Go DNS 状态机输出 force_fb_exp KV"
t_contains "dnsstate   DNS probe fail/ok state machine" "$SRC" "usage 说明 dnsstate"
t_contains 'case "hotpolicy":' "$SRC" "1.98：ah-netd hotpolicy 子命令（daemon 热点条件纯决策，Go 阶段 3a）"
t_contains "runHotPolicyCLI" "$SRC" "hotpolicy CLI 入口"
t_contains "decideHotPolicy" "$SRC" "热点条件纯决策函数"
t_contains "hotPolicyState" "$SRC" "hotpolicy 输入结构"
t_contains "hotPolicyDecision" "$SRC" "hotpolicy 决策结构"
t_contains "hotPolicyActionEnable" "$SRC" "hotpolicy 动作枚举 enable"
t_contains "hotPolicyActionDisable" "$SRC" "hotpolicy 动作枚举 disable"
t_contains "hotPolicyActionKeepOurs" "$SRC" "hotpolicy 动作枚举 keep-ours"
t_contains "hotPolicyActionKeepManual" "$SRC" "hotpolicy 动作枚举 keep-manual"
t_contains "hotPolicyActionDebounce" "$SRC" "hotpolicy 动作枚举 debounce"
t_contains "hotPolicyActionSkipManual" "$SRC" "hotpolicy 动作枚举 skip-manual"
t_contains "hotPolicyActionIdleOff" "$SRC" "hotpolicy 动作枚举 idle-off"
t_contains "defaultHotPolicyCloseConfirm = 2" "$SRC" "hotpolicy CLOSE_CONFIRM 默认 2"
t_contains "new_fail_count=%d" "$SRC" "Go hotpolicy 输出 new_fail_count KV"
t_contains "should_close=%d" "$SRC" "Go hotpolicy 输出 should_close KV"
t_contains "action=%s" "$SRC" "Go hotpolicy 输出 action KV"
t_contains "reason=%s" "$SRC" "Go hotpolicy 输出 reason KV"
t_contains "hotpolicy  pure hotspot condition decision" "$SRC" "usage 说明 hotpolicy"
t_contains "decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]" "$SRC" "usage 行插入 hotpolicy（保留既有子命令子串）"
t_contains 'case "daphase":' "$SRC" "1.99：ah-netd daphase 子命令（daemon 优先级/动作纯决策，Go 阶段 3b）"
t_contains "runDaphaseCLI" "$SRC" "daphase CLI 入口"
t_contains "decideDaphase" "$SRC" "daphase 纯决策函数"
t_contains "daphaseState" "$SRC" "daphase 输入结构"
t_contains "daphaseDecision" "$SRC" "daphase 决策结构"
t_contains "daphasePhaseAirplane" "$SRC" "daphase phase 枚举 airplane"
t_contains "daphasePhaseForce" "$SRC" "daphase phase 枚举 force"
t_contains "daphasePhaseSuspendHold" "$SRC" "daphase phase 枚举 suspend_hold"
t_contains "daphasePhaseNormal" "$SRC" "daphase phase 枚举 normal"
for _dkv in phase do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual \
           do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled \
           do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already; do
  t_contains "$_dkv=%" "$SRC" "Go daphase 输出 $_dkv KV"
done
for _dflag in --airplane-on --airplane-guard --airplane-off-hotspot --airplane-off-wifi \
             --airplane-off-bt --airplane-off-data --airplane-restore --airplane-restore-hotspot \
             --ap-state --ap-owner --ap-wifi --ap-bt --ap-data --force --suspend \
             --battery-status --owned --hotspot-on; do
  t_contains "case \"$_dflag\":" "$SRC" "daphase 支持 $_dflag"
done
t_contains "daphase    pre-loop priority decision (airplane>force>suspend>normal)" "$SRC" "usage 说明 daphase"
t_contains "daphase|--version|--check|decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]" "$SRC" "usage 行插入 daphase（保留既有子命令子串）"

# Go 代码里不允许直接写内核策略（去掉 // 注释后搜）。
GOCODE=$(cat "$ROOT/src/ahnetd/main.go" "$ROOT/src/ahnetd/netlink_linux.go" \
              "$ROOT/src/ahnetd/proc_linux.go" "$ROOT/src/ahnetd/dnswatch.go" \
              "$ROOT/src/ahnetd/dnswatch_linux.go" "$ROOT/src/ahnetd/vpnstate.go" \
              "$ROOT/src/ahnetd/dnsstate.go" \
              "$ROOT/src/ahnetd/hotpolicy.go" \
              "$ROOT/src/ahnetd/daphase.go" \
              "$ROOT/src/ahnetd/wakewait.go" 2>/dev/null | sed 's#//.*$##')
for pat in iptables ip6tables "ip rule add" "ip route replace" "ip route add" "ip route del"; do
  t_not_contains "$pat" "$GOCODE" "ah-netd 不直接写内核策略（无 '$pat'）"
done

BUILD=$(cat "$ROOT/tools/build-netd.sh" 2>/dev/null)
t_contains "GOOS:-linux" "$BUILD" "build-netd 默认 GOOS=linux"
t_contains "GOARCH:-arm64" "$BUILD" "build-netd 默认 GOARCH=arm64"
t_contains "CGO_ENABLED=0" "$BUILD" "build-netd 使用 CGO_ENABLED=0"
t_contains "-trimpath" "$BUILD" "build-netd 使用 -trimpath"
t_contains "-s -w" "$BUILD" "build-netd 使用 -s -w"
t_contains "GOTOOLCHAIN=local" "$BUILD" "build-netd 不联网拉 toolchain"
t_contains "--host" "$BUILD" "build-netd 支持 --host 本地构建"
t_contains "bin/ah-netd" "$BUILD" "build-netd 默认产物 bin/ah-netd"
t_contains "GOHOSTOS" "$BUILD" "build-netd --host 自动识别宿主 OS"

"$SELF_SH" -n "$ROOT/tools/build-netd.sh" >"$WORK/build.syn" 2>&1
t_zero $? "tools/build-netd.sh sh -n 通过"
"$SELF_SH" -n "$ROOT/tools/netwatch.sh" >"$WORK/watch.syn" 2>&1
t_zero $? "tools/netwatch.sh sh -n 通过"
"$SELF_SH" "$ROOT/tools/build-netd.sh" --help >"$WORK/build.help" 2>&1
t_zero $? "build-netd.sh --help 退出 0（不依赖 Go）"
t_contains "usage:" "$(cat "$WORK/build.help" 2>/dev/null)" "build-netd.sh --help 打印用法"

WATCH=$(cat "$ROOT/tools/netwatch.sh" 2>/dev/null)
t_contains 'BIN="$MODDIR/bin/ah-netd"' "$WATCH" 'netwatch 指向 $MODDIR/bin/ah-netd（相对模块）'
t_contains "--check" "$WATCH" "优先用 --check 验证 Go 二进制"
t_contains 'exec "$BIN" "$@"' "$WATCH" "可用时 exec ah-netd（supervisor 槽位不变）"
t_contains 'ip monitor $MON_OBJS' "$WATCH" "保留 ip monitor 回退"
t_contains "NETWATCH_MONITOR" "$WATCH" "回退事件源可由 NETWATCH_MONITOR 覆盖（默认 link）"
t_contains "write_wake" "$WATCH" "shell 回退同样写 wake"
t_contains "NETWATCH_PID" "$WATCH" "shell 回退保留 NETWATCH_PID"
t_contains "ah-netd unavailable" "$WATCH" "回退原因写日志（诚实降级）"
t_contains "fallback: ip monitor" "$WATCH" "保留旧 log 措辞-ish"
# 去掉 # 注释后：netwatch 只调 netctl，不写内核。
WCODE=$(sed 's/#.*$//' "$ROOT/tools/netwatch.sh" 2>/dev/null)
t_not_contains "iptables" "$WCODE" "netwatch 无 iptables 写入"
t_not_contains "ip rule add" "$WCODE" "netwatch 无 ip rule add"
t_not_contains "ip route replace" "$WCODE" "netwatch 无 ip route replace"
t_not_contains "ip route add" "$WCODE" "netwatch 无 ip route add"

# ============================================================================
# 2) bin/ah-netd：ELF64 / little-endian / AArch64
# ============================================================================
BIN="$ROOT/bin/ah-netd"
BSIZE=$(wc -c < "$BIN" 2>/dev/null | tr -d ' \r\n')
case "${BSIZE:-0}" in ''|*[!0-9]*) BSIZE=0 ;; esac
if [ "$BSIZE" -gt 100000 ]; then t_ok "bin/ah-netd 非空（$BSIZE bytes）"; else t_bad "bin/ah-netd 太小/缺失（$BSIZE bytes）"; fi
# 1.92：vpnprobe 引入 net/http + crypto/tls；-s -w 后 ~6.4MB（1.91 为 3.4MB）。上限放宽到 8MB。
if [ "$BSIZE" -le 8388608 ]; then t_ok "bin/ah-netd ≤8MB（适合入库，$BSIZE bytes）"; else t_bad "bin/ah-netd 过大（$BSIZE bytes，>8MB）"; fi

elf_checked=0
if command -v readelf >/dev/null 2>&1; then
  ELFH=$(readelf -h "$BIN" 2>/dev/null | tr -d '\r')
  if [ -n "$ELFH" ]; then
    case "$ELFH" in *ELF64*) t_ok "ELF class = ELF64";; *) t_bad "不是 ELF64: $(printf '%s' "$ELFH" | head -2)";; esac
    case "$ELFH" in *"little endian"*) t_ok "ELF data = little endian";; *) t_bad "不是 little endian";; esac
    case "$ELFH" in *AArch64*) t_ok "ELF machine = AArch64";; *) t_bad "不是 AArch64: $(printf '%s' "$ELFH" | grep -i machine | head -1)";; esac
    elf_checked=1
  fi
fi
if [ "$elf_checked" = 0 ] && command -v od >/dev/null 2>&1; then
  HEX=$(od -An -tx1 -N20 "$BIN" 2>/dev/null | tr -d ' \r\n\t')
  if [ "${#HEX}" = 40 ]; then
    case "$HEX" in 7f454c460201*) t_ok "ELF magic + class64 + LE (od)";; *) t_bad "ELF 头异常(od): $HEX";; esac
    MACH=$(printf '%s' "$HEX" | cut -c37-40)
    t_eq "$MACH" "b700" "e_machine=AArch64（od，0xB7 小端）"
    elf_checked=1
  fi
fi
if [ "$elf_checked" = 0 ] && command -v xxd >/dev/null 2>&1; then
  HEX=$(xxd -p -l 20 "$BIN" 2>/dev/null | tr -d '\r\n')
  if [ "${#HEX}" = 40 ]; then
    case "$HEX" in 7f454c460201*) t_ok "ELF magic + class64 + LE (xxd)";; *) t_bad "ELF 头异常(xxd): $HEX";; esac
    MACH=$(printf '%s' "$HEX" | cut -c37-40)
    t_eq "$MACH" "b700" "e_machine=AArch64（xxd，0xB7 小端）"
    elf_checked=1
  fi
fi
if [ "$elf_checked" = 0 ]; then
  t_ok "跳过 ELF 头校验（本机无 readelf/od/xxd；由交付报告里的 file/readelf 证据覆盖）"
fi

# ============================================================================
# 3) netwatch shell 回退：单事件 → wake + reconcile + 日志 + 清理 pid
# ============================================================================
MOD="$WORK/mod"
mkdir -p "$MOD/tools" "$MOD/bin" "$WORK/fakebin" "$WORK/state"
cp "$ROOT/tools/netwatch.sh" "$MOD/tools/netwatch.sh" || t_bad "复制 netwatch.sh 失败"
cat > "$MOD/tools/netctl.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$AH_TEST_RECORD"
exit 0
EOF
cat > "$WORK/fakebin/ip" <<'EOF'
#!/bin/sh
echo "2: wlan2: <BROADCAST,MULTICAST,UP> mtu 1500"
EOF
chmod +x "$MOD/tools/netctl.sh" "$WORK/fakebin/ip" 2>/dev/null || true

(
  unset NETWATCH_LOG AH_WAKE AH_NETCTL AH_MODDIR NETWATCH_MONITOR
  export NETWATCH_PID="$WORK/netwatch.pid" AH_STATE_DIR="$WORK/state" AH_LOG="$WORK/auto.log"
  export AH_NETWATCH_TEST_PATH="$WORK/fakebin" AH_TEST_RECORD="$WORK/record"
  export NETWATCH_MONITOR=link
  sh "$MOD/tools/netwatch.sh"
) >"$WORK/fallback.out" 2>&1
t_zero $? "回退模式运行退出 0（ip monitor 结束）"
t_file "$WORK/state/wake" "回退收到事件 → 写 wake 文件"
wsec=$(cat "$WORK/state/wake" 2>/dev/null | tr -d ' \r\n')
case "$wsec" in
  ''|*[!0-9]*) t_bad "wake 内容是 unix 秒 epoch（got [$wsec]）" ;;
  *) now=$(date +%s)
     if [ "$wsec" -le "$now" ] && [ $((now - wsec)) -le 15 ]; then t_ok "wake 内容为刚写入的 unix 秒 epoch（$wsec）"; else t_bad "wake epoch 不合理（$wsec vs now $now）"; fi ;;
esac
t_eq "$(cat "$WORK/record" 2>/dev/null)" "reconcile --force" "回退事件 → netctl reconcile --force"
WLOG=$(cat "$WORK/auto.log" 2>/dev/null)
t_contains "[netwatch] started (fallback: ip monitor link" "$WLOG" "回退启动日志说明降级（缺 bin/ah-netd）"
t_contains "event → wake + reconcile --force" "$WLOG" "回退事件日志（旧措辞-ish）"
t_contains "ip monitor ended; exiting" "$WLOG" "回退结束日志"
if [ ! -f "$WORK/netwatch.pid" ]; then t_ok "回退正常退出后清理 pid 文件"; else t_bad "回退正常退出后 pid 文件仍在"; fi

# ============================================================================
# 4) netwatch shell 回退：单实例 + stop CLI（需要 sleep；宿主机缺 sleep 时跳过）
# ============================================================================
if command -v sleep >/dev/null 2>&1; then
  mkdir -p "$WORK/fakebin2" "$WORK/state2"
  cat > "$WORK/fakebin2/ip" <<'EOF'
#!/bin/sh
echo $$ > "$AH_TEST_IP_PID"
echo "2: wlan2: <BROADCAST,MULTICAST,UP> mtu 1500"
trap 'exit 0' TERM INT
while :; do sleep 1; done
EOF
  chmod +x "$WORK/fakebin2/ip" 2>/dev/null || true

  (
    unset NETWATCH_LOG AH_WAKE AH_NETCTL AH_MODDIR NETWATCH_MONITOR
    export NETWATCH_PID="$WORK/netwatch2.pid" AH_STATE_DIR="$WORK/state2" AH_LOG="$WORK/auto2.log"
    export AH_NETWATCH_TEST_PATH="$WORK/fakebin2" AH_TEST_IP_PID="$WORK/ip.pid"
    exec sh "$MOD/tools/netwatch.sh"
  ) >"$WORK/running.out" 2>&1 &
  BG=$!

  i=0
  while [ "$i" -lt 60 ]; do
    if [ -f "$WORK/netwatch2.pid" ]; then
      case "$(cat "$WORK/auto2.log" 2>/dev/null)" in
        *"event → wake + reconcile --force"*) break ;;
      esac
    fi
    sleep 0.1
    i=$((i + 1))
  done
  pidf=$(cat "$WORK/netwatch2.pid" 2>/dev/null | tr -d ' \r\n')
  t_eq "$pidf" "$BG" "回退进程写 NETWATCH_PID（pid=$BG）"
  t_contains "[netwatch] event → wake + reconcile --force" "$(cat "$WORK/auto2.log" 2>/dev/null)" "长跑回退处理首个事件"

  # 重复启动：应被 pid+cmdline 单实例检查挡下，立刻 exit 0 且不覆盖 pid 文件。
  (
    unset NETWATCH_LOG AH_WAKE AH_NETCTL AH_MODDIR NETWATCH_MONITOR
    export NETWATCH_PID="$WORK/netwatch2.pid" AH_STATE_DIR="$WORK/state2" AH_LOG="$WORK/auto2.log"
    export AH_NETWATCH_TEST_PATH="$WORK/fakebin2" AH_TEST_IP_PID="$WORK/ip.pid"
    sh "$MOD/tools/netwatch.sh"
  ) >"$WORK/dup.out" 2>&1 &
  DUP=$!
  j=0
  while [ "$j" -lt 30 ] && kill -0 "$DUP" 2>/dev/null; do sleep 0.1; j=$((j + 1)); done
  if kill -0 "$DUP" 2>/dev/null; then
    t_bad "重复启动未在 3s 内退出（单实例检查失效）"
    kill -KILL "$DUP" 2>/dev/null
    kill -KILL "$BG" 2>/dev/null
  else
    wait "$DUP" 2>/dev/null
    t_eq "$?" "0" "重复启动 exit 0"
    t_eq "$(cat "$WORK/netwatch2.pid" 2>/dev/null | tr -d ' \r\n')" "$BG" "重复启动不覆盖现有 pid 文件"
  fi

  # stop CLI：应结束回退进程并清理 pid 文件（子 ip monitor 在设备上由 pgrep 一并杀；host 无 pgrep 时测试手动清理）。
  (
    unset NETWATCH_LOG AH_WAKE AH_NETCTL AH_MODDIR
    export NETWATCH_PID="$WORK/netwatch2.pid" AH_STATE_DIR="$WORK/state2" AH_LOG="$WORK/auto2.log"
    sh "$MOD/tools/netwatch.sh" stop
  ) >"$WORK/stop.out" 2>&1
  t_zero $? "netwatch.sh stop 退出 0"
  wait "$BG" 2>/dev/null
  t_zero $? "stop 后回退进程已退出（wait rc=0）"

  i=0
  while [ "$i" -lt 30 ] && [ -f "$WORK/netwatch2.pid" ]; do sleep 0.1; i=$((i + 1)); done
  if [ ! -f "$WORK/netwatch2.pid" ]; then t_ok "stop 清理 pid 文件"; else t_bad "stop 后 pid 文件未清理"; fi
  if [ -f "$WORK/ip.pid" ]; then
    ipid=$(cat "$WORK/ip.pid" 2>/dev/null | tr -d ' \r\n')
    case "$ipid" in ''|*[!0-9]*) ;; *) kill "$ipid" 2>/dev/null; kill -KILL "$ipid" 2>/dev/null ;; esac
  fi
else
  t_ok "跳过后台回退/stop 用例（宿主机无 sleep；可经 tests/run.sh 运行）"
fi

echo "  结果: $TESTS_PASS 通过, $TESTS_FAIL 失败"
[ "$TESTS_FAIL" -eq 0 ]
