#!/system/bin/sh
# tests/test_observability.sh —— 1.83 DNS 可观测性（离线）
#
# 覆盖：
#   1) tools/dns-report.sh 动态：today / 1h 计数、last reason 选择（15s 窗口 / 触发类 /
#      回落 dns_proxy_start / 引号转义）、force_fb left/过期、tether stopped/running、
#      alert 阈值与优先级（restarts_1h > force_fb > tether）、引擎/严格顺序/用户模式推断、
#      缺失目录/文件不报错。
#   2) netmon dns_proxy_start / dns_restart_storm：从源码提取 helper 实跑（阈值默认/覆盖、
#      当前事件计入、同一 1h 不重复 storm、过期 storm 不抑制、事件文件不存在不报错）；
#      静态断言成功路径末尾才发事件、失败路径不命中。
#   3) webroot/api.sh：dnshealth 原样透传 dns-report；stability 旧键不变 + 追加约定字段
#      （dns_probe/dns_failover 不重复），且旧键值正确。
#   4) tools/status.sh：== DNS / 看门狗 == 与 == 监督 == 动态输出（env 隔离）与源码断言。
#   5) WebUI：app.js 使用全部新字段、dns_alert 纳入 ok 判定、过滤 dns_proxy_start；
#      i18n.js 新词条 zh/en/ja（en 无中文）；webroot/assets 构建产物已重建。
#   6) 1.94：stability 白名单透传 dns_cache_* 8 键、status.sh 缓存行、WebUI 缓存/TTL 展示
#      （迁移到 tests/test_cache_ui.sh 的更完整覆盖：非零值 + 旧后端兼容 + DOM）。
#   7) sh -n 所有改动脚本。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

export TZ=UTC
export LC_ALL=C

WORK="${TMPDIR:-/tmp}/ah_test_observability.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

DNSREPORT="$ROOT/tools/dns-report.sh"
NETMON="$ROOT/tools/netmon.sh"
API="$ROOT/webroot/api.sh"
STATUS="$ROOT/tools/status.sh"
APP="$ROOT/webui/src/app.js"
I18N="$ROOT/webui/src/lib/i18n.js"

# state.sh（state_write/state_event）供伪造 net.json 与 netmon helper 实跑使用。
BOOT="$WORK/_boot"
mkdir -p "$BOOT"
export AH_STATE_DIR="$BOOT"
export STATE_SCHEMA_DIR="$ROOT/conf/schema"
. "$ROOT/tools/state.sh"

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has_line() { # <text> <line> <label>
  case "
$1
" in
    *"
$2
"*) t_ok "$3" ;;
    *) t_bad "$3 (缺行 [$2])" ;;
  esac
}
has_text() { # <text> <needle> <label>
  case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac
}

CASE=""; STATE=""; NET=""; PROC=""; NOW=0; DAY=""; EVT=""; RPT=""
new_case() { # <name>: 建立隔离目录并导出 dns-report 环境
  CASE="$WORK/$1"
  rm -rf "$CASE"; mkdir -p "$CASE/state" "$CASE/net" "$CASE/proc"
  STATE="$CASE/state"; NET="$CASE/net"; PROC="$CASE/proc"
  NOW=$(date +%s)
  DAY=$(date -d "@$NOW" +%Y-%m-%d 2>/dev/null)
  case "$DAY" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) DAY=$(date +%Y-%m-%d) ;;
  esac
  EVT="$STATE/events-$DAY.jsonl"
  export AH_STATE_DIR="$STATE" DNS_NET_DIR="$NET" DNS_REPORT_NOW="$NOW"
  export DNS_REPORT_PROC="$PROC" DNS_REPORT_TETHER=stopped
  unset DNS_RESTART_ALERT_PER_HOUR 2>/dev/null || true
}

ev() { # <ts> <event> <detail>：追加到“今天”的事件文件
  printf '{"v":1,"ts":%s,"event":"%s","detail":"%s"}\n' "$1" "$2" "$3" >> "$EVT"
}

fake_proc() { # <pid> <cmdline（空格分隔即可；真实 /proc 是 NUL）>
  mkdir -p "$PROC/$1"
  printf '%s' "$2" > "$PROC/$1/cmdline"
}

set_net() { # <dns_probe> <fail_open> <dns_failover>
  state_write net vpn=up vpn_code=204 vpn_fails=0 vpn_why=generate_204=204 health_ts="$NOW" \
    dns_probe="$1" dns_fails=0 dns_hint=0 dns_answer=1.1.1.1 dns_up=1 \
    fail_open="$2" dns_failover="$3" fallback_dns=223.5.5.5 fallback_alive=1 \
    path_ok=1 path_why=ok client_path=relay client_src=10.0.0.5 path_fails=0 \
    vip_ok=1 vip_target=10.0.0.9 vip_checked=1 probe_ts="$NOW" >/dev/null 2>&1
}

run_report() { RPT=$(sh "$DNSREPORT" 2>/dev/null); RC=$?; }

rv() { # <key>：从 $RPT 取单行 KV 值（纯 shell，不启 sed）
  local k="$1" line
  while IFS= read -r line; do
    case "$line" in
      "$k="*) printf '%s' "${line#"$k="}"; return 0 ;;
    esac
  done <<EOF
$RPT
EOF
  return 0
}

rq() { # <key> <want> <label>
  t_eq "$(rv "$1")" "$2" "$3"
}

# ============================================================================
echo "== 1. dns-report：运行中引擎 / 计数 / 最近原因 / force_fb / alert =="
# ============================================================================
new_case A
set_net ok 0 1
printf '4321\n' > "$NET/dns.pid"
fake_proc 4321 '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1 --strict-order --server=198.19.255.254#53 --server=223.5.5.5#53 --user= '
printf '%s\n' "$((NOW - 3600))" > "$NET/dns.start"
printf '198.19.255.254\n' > "$NET/dns.up"
printf '223.5.5.5#53\n' > "$NET/dns.fallback"
printf '%s\n' "$((NOW + 95))" > "$NET/dns.force_fb"
printf '12345\n' > "$NET/dns.log"
printf '%s\n' "$((NOW - 30))" > "$NET/dns.watch_restart"

# 今天 4 次 dns_proxy_start（其中 2 次在 1h 内）；老文件 1 次（不在 1h 内 / 不计今日）。
ev $((NOW - 5000)) dns_proxy_start 'pid=4000 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53'
ev $((NOW - 4001)) dns_probe_restart 'one.one.one.one'
ev $((NOW - 4000)) dns_proxy_start 'pid=4001 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53'
ev $((NOW - 122)) dns_probe_restart 'one.one.one.one'
ev $((NOW - 120)) dns_proxy_start 'pid=4002 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53'
ev $((NOW - 51)) dns_stopped_watch 'state=T pid=4321'
ev $((NOW - 50)) dns_proxy_start 'pid=4321 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53'
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"pid=3000 engine=x"}\n' "$((NOW - 7200))" > "$STATE/events-2000-01-01.jsonl"

run_report
t_zero "$RC" "dns-report 退出 0（有状态）"
rq dns_pid 4321 "dns_pid 读 dns.pid"
rq dns_uptime 3600 "dns_uptime = now - dns.start"
rq dns_engine bundled-2.93-failover "dns_engine：内置 bin/dnsmasq + --strict-order → failover"
rq dns_engine_path /data/adb/modules/auto_hotspot/bin/dnsmasq "dns_engine_path 取 cmdline argv0"
rq dns_upstream 198.19.255.254 "dns_upstream 读 dns.up"
rq dns_fallback '223.5.5.5#53' "dns_fallback 读 dns.fallback（IP#53）"
rq dns_strict_order 1 "dns_strict_order：cmdline 有 --strict-order"
rq dns_user_mode empty "dns_user_mode：--user=（空）→ empty"
rq dns_probe ok "dns_probe 读 net.json"
rq dns_fail_open 0 "dns_fail_open 读 net.json fail_open"
rq dns_failover 1 "dns_failover 读 net.json"
rq dns_restarts_today 4 "dns_restarts_today 只数今日文件（4）"
rq dns_restarts_1h 2 "dns_restarts_1h 只数近 1h（2；今日更早 + 老文件不计）"
rq dns_last_restart_ts "$((NOW - 50))" "dns_last_restart_ts = 最后一条 dns_proxy_start"
rq dns_last_restart_reason 'dns_stopped_watch:state=T pid=4321' "last reason：start 前 1s 的 dns_stopped_watch:detail"
rq dns_force_fb_left 95 "dns_force_fb_left = 过期时间 - now"
rq dns_tether stopped "dns_tether：DNS_REPORT_TETHER=stopped"
rq dns_log_bytes 6 "dns_log_bytes = dns.log 字节数"
rq dns_alert 1 "dns_alert=1（force_fb 生效）"
rq dns_alert_reason 'force_fb=95s' "force_fb 生效 → alert_reason=force_fb=95s"
rq dns_watchdog_last "$((NOW - 30))" "dns_watchdog_last 读 dns.watch_restart"
RPT_A="$RPT"; RC_A="$RC"

# ============================================================================
echo "== 2. webroot/api.sh：dnshealth + stability 追加字段（旧键不变） =="
# ============================================================================
OUT=$(sh "$API" dnshealth 2>/dev/null); ARC=$?
t_zero "$ARC" "api.sh dnshealth 退出 0"
t_eq "$OUT" "$RPT_A" "api.sh dnshealth 原样输出 dns-report 的全部 KV"

ST=$(sh "$API" stability 2>/dev/null); SRC=$?
t_zero "$SRC" "api.sh stability 退出 0"
# 旧键保持
has_line "$ST" 'health=up' "stability 旧键 health"
has_line "$ST" "health_ts=$NOW" "stability 旧键 health_ts"
has_line "$ST" 'failopen=0' "stability 旧键 failopen"
has_line "$ST" 'last_event=dns_proxy_start' "stability 旧键 last_event"
has_line "$ST" 'dns_probe=ok' "stability 旧键 dns_probe"
has_line "$ST" 'dns_failover=1' "stability 旧键 dns_failover"
has_line "$ST" 'client_path=relay' "stability 旧键 client_path"
has_line "$ST" 'path_ok=1' "stability 旧键 path_ok"
# 追加的新字段
for kv in \
  'dns_engine=bundled-2.93-failover' \
  'dns_engine_path=/data/adb/modules/auto_hotspot/bin/dnsmasq' \
  'dns_upstream=198.19.255.254' \
  'dns_fallback=223.5.5.5#53' \
  "dns_uptime=3600" \
  'dns_restarts_today=4' \
  'dns_restarts_1h=2' \
  'dns_restarts_unexpected_1h=2' \
  'dns_restarts_switch_1h=0' \
  "dns_last_restart_ts=$((NOW - 50))" \
  'dns_last_restart_reason=dns_stopped_watch:state=T pid=4321' \
  'dns_force_fb_left=95' \
  'dns_tether=stopped' \
  'dns_log_bytes=6' \
  'dns_alert=1' \
  'dns_alert_reason=force_fb=95s' \
  'dns_strict_order=1' \
  'dns_user_mode=empty' \
  "dns_watchdog_last=$((NOW - 30))"; do
  has_line "$ST" "$kv" "stability 追加 $kv"
done
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_probe=')" 1 "stability 中 dns_probe 只出现一次（不重复追加）"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_failover=')" 1 "stability 中 dns_failover 只出现一次（不重复追加）"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_alert=')" 1 "stability 中 dns_alert 出现一次"
# 1.94：dns-report 1.92 的 8 个 dns_cache_* 键也经白名单透传（本场景无缓存日志/参数 → 全 0）。
CACHE_KEYS8='dns_cache_queries dns_cache_queries_a dns_cache_cached dns_cache_forwarded dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl'
for kv in \
  'dns_cache_queries=0' \
  'dns_cache_queries_a=0' \
  'dns_cache_cached=0' \
  'dns_cache_forwarded=0' \
  'dns_cache_hit_pct=0' \
  'dns_cache_size=0' \
  'dns_cache_ttl=0' \
  'dns_cache_min_ttl=0'; do
  has_line "$ST" "$kv" "stability 透传新键 $kv"
done
for k in $CACHE_KEYS8; do
  t_eq "$(printf '%s\n' "$ST" | grep -c "^$k=")" 1 "stability 中 $k 恰出现一次（不重复）"
done
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_engine=')" 1 "stability 中 dns_engine 仍只出现一次"

# ============================================================================
echo "== 3. tools/status.sh：DNS / 看门狗 + 监督 段（离线动态） =="
# ============================================================================
mkdir -p "$CASE/sup" "$PROC/555" "$PROC/777"
printf 'slot tunshare pid=777 start_ticks=123 since=100 restarts=2 rc=0 next_try=0 enabled=1\nslot daemon pid=888 start_ticks=123 since=100 restarts=0 rc=0 next_try=0 enabled=1\n' > "$CASE/sup/state"
printf '555\n' > "$CASE/sup.pid"
printf '/data/adb/modules/auto_hotspot/tools/supervisor.sh run\n' > "$PROC/555/cmdline"
printf '/data/adb/modules/auto_hotspot/tunshare.sh\n' > "$PROC/777/cmdline"

run_status() { # <sup_dir> <sup_pidfile>
  STATUS_OUT=$(AH_STATE_DIR="$STATE" DNS_NET_DIR="$NET" DNS_REPORT_NOW="$NOW" \
    DNS_REPORT_PROC="$PROC" DNS_REPORT_TETHER=stopped \
    STATUS_PROC="$PROC" STATUS_PIDF="$CASE/no-daemon.pid" STATUS_LOG="$CASE/no.log" \
    AH_SUP_DIR="$1" AH_SUP_PIDFILE="$2" sh "$STATUS" 2>/dev/null)
  STATUS_RC=$?
}
run_status "$CASE/sup" "$CASE/sup.pid"
t_zero "$STATUS_RC" "status.sh 退出 0（env 覆盖，未碰真实 /data）"
has_text "$STATUS_OUT" '== DNS / 看门狗 ==' "status 有 == DNS / 看门狗 == 段"
has_text "$STATUS_OUT" '== 监督 ==' "status 有 == 监督 == 段"
for want in \
  '引擎: bundled-2.93-failover' \
  '/data/adb/modules/auto_hotspot/bin/dnsmasq' \
  'PID: 4321' \
  '运行: 3600s' \
  '主上游: 198.19.255.254' \
  '备上游: 223.5.5.5#53' \
  'strict_order=1' \
  'user_mode=empty' \
  '重启: 今日 4 次 / 近 1 小时 2 次 (意外失败 2 / 正常上游切换 0)' \
  '原因=dns_stopped_watch:state=T pid=4321' \
  'force_fb 剩余: 95s' \
  'tether: stopped' \
  '告警: force_fb=95s (alert=1)' \
  'supervisor: pid=555 alive=1' \
  'tunshare: pid=777 alive=1 restarts=2 rc=0 enabled=1'; do
  has_text "$STATUS_OUT" "$want" "status 输出 [$want]"
done
# 1.94：DNS 段末尾追加缓存/TTL 行（本场景全 0、无 cache-size → size 显示 -，ttl=0 → 未限制）
has_text "$STATUS_OUT" '缓存: 命中率 0% (cached=0 / forwarded=0)  查询 0 (A 0)  size=-  TTL 上限=未限制 下限=未限制' "status 输出缓存/TTL 行（ttl=0→未限制；size=0→-）"
has_text "$STATUS_OUT" '== 实例 ==' "status 保留原有 == 实例 == 段"
has_text "$STATUS_OUT" '== VPN 共享 ==' "status 保留原有 == VPN 共享 == 段"
has_text "$STATUS_OUT" '== 定位缓存 ==' "status 保留原有 == 定位缓存 == 段"
has_text "$STATUS_OUT" '== 最近日志 ==' "status 保留原有 == 最近日志 == 段"

# supervisor pid 不存活（pidfile 指向不存在的进程）→ alive=0；state 仍能读 tunshare
run_status "$CASE/sup" "$CASE/no-sup.pid"
t_zero "$STATUS_RC" "status.sh 退出 0（无 supervisor pidfile）"
has_text "$STATUS_OUT" 'supervisor: pid=0 alive=0' "status：supervisor pid 不存活 → alive=0"
has_text "$STATUS_OUT" 'tunshare: pid=777 alive=1 restarts=2 rc=0 enabled=1' "status：无 pidfile 仍读 state 的 tunshare"

STATUS_SRC=$(cat "$STATUS")
t_contains '== DNS / 看门狗 ==' "$STATUS_SRC" "status.sh 源码含 DNS 段"
t_contains '== 监督 ==' "$STATUS_SRC" "status.sh 源码含 监督 段"
t_contains 'tools/dns-report.sh' "$STATUS_SRC" "status.sh 复用 dns-report.sh"
t_contains 'ah_supervisor' "$STATUS_SRC" "status.sh 默认读 ah_supervisor 目录"
t_contains 'tunshare' "$STATUS_SRC" "status.sh 输出 tunshare pid/restarts"
t_contains 'dns_cache_hit_pct' "$STATUS_SRC" "status.sh 源码读取缓存命中率"
t_contains 'dns_cache_size' "$STATUS_SRC" "status.sh 源码读取 cache size"
t_contains '未限制' "$STATUS_SRC" "status.sh 源码：ttl=0 显示未限制"

# ============================================================================
echo "== 4. dns-report：告警阈值 / 优先级 / tether / force_fb 过期 =="
# ============================================================================
new_case B
set_net ok 0 0
export DNS_REPORT_TETHER='running:7788'
printf '%s\n' "$((NOW + 40))" > "$NET/dns.force_fb"
for i in 1 2 3 4 5 6; do
  ev $((NOW - i * 10)) dns_proxy_start "pid=$((100 + i)) engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53"
done
run_report
rq dns_restarts_today 6 "阈值场景：今日 6 次"
rq dns_restarts_1h 6 "阈值场景：1h 6 次"
rq dns_restarts_unexpected_1h 6 "阈值场景：6 次都是无触发事件的意外失败重启"
rq dns_restarts_switch_1h 0 "阈值场景：正常上游切换 0 次"
rq dns_engine unknown "无 pid → dns_engine=unknown"
rq dns_pid 0 "无 dns.pid → dns_pid=0"
rq dns_force_fb_left 40 "force_fb 剩余 40s"
rq dns_tether running:7788 "dns_tether 归一化 running:7788"
rq dns_alert 1 "6 次 ≥ 默认阈值 6 → dns_alert=1"
rq dns_alert_reason 'unexpected_restarts_1h=6>=6' "优先级 1：意外失败重启 6>=6 压过 force_fb 与 tether"

new_case B2
set_net ok 0 0
export DNS_RESTART_ALERT_PER_HOUR=3
for i in 1 2 3; do ev $((NOW - i * 10)) dns_proxy_start "pid=$((200 + i)) engine=x"; done
run_report
rq dns_alert 1 "DNS_RESTART_ALERT_PER_HOUR=3：3 次即告警"
rq dns_alert_reason 'unexpected_restarts_1h=3>=3' "阈值覆盖后 reason=unexpected_restarts_1h=3>=3"
unset DNS_RESTART_ALERT_PER_HOUR
run_report
rq dns_alert 0 "同一事件在默认阈值 6 下不告警"
rq dns_alert_reason '' "未告警时 alert_reason 为空"
RPT_B2_DEFAULT="$RPT"

# 2.05 后续：正常上游切换（dns_upstream_switch 触发）不计入告警；总数≥阈值但意外失败<阈值不告警。
new_case B3
set_net ok 0 0
export DNS_REPORT_TETHER=stopped
for i in 5 4 3 2 1; do
  ev $((NOW - i * 20 - 1)) dns_upstream_switch "fail_open=$((i % 2))"
  ev $((NOW - i * 20)) dns_proxy_start "pid=$((500 + i)) engine=x"
done
ev $((NOW - 5)) dns_probe_restart 'one.one.one.one'
ev $((NOW - 4)) dns_proxy_start 'pid=600 engine=x'
run_report
rq dns_restarts_1h 6 "B3：总数 6（正常切换 5 + 意外失败 1）"
rq dns_restarts_switch_1h 5 "B3：dns_restarts_switch_1h=5（dns_upstream_switch 触发）"
rq dns_restarts_unexpected_1h 1 "B3：dns_restarts_unexpected_1h=1（dns_probe_restart 触发）"
rq dns_alert 0 "B3：1h 总数 6 但意外失败只有 1 → 不告警"
rq dns_alert_reason '' "B3：正常上游切换不触发 DNS 告警"

new_case B4
set_net ok 0 0
export DNS_REPORT_TETHER=stopped
for i in 6 5 4 3 2 1; do
  ev $((NOW - i * 20 - 1)) dns_upstream_switch 'fail_open=1'
  ev $((NOW - i * 20)) dns_proxy_start "pid=$((700 + i)) engine=x"
done
run_report
rq dns_restarts_1h 6 "B4：6 次全是正常上游切换"
rq dns_restarts_switch_1h 6 "B4：switch=6"
rq dns_restarts_unexpected_1h 0 "B4：unexpected=0"
rq dns_alert 0 "B4：正常上游切换达到 6 次也不触发 DNS 告警"

new_case C
set_net ok 0 0
export DNS_REPORT_TETHER='running:999'
printf '%s\n' "$((NOW + 42))" > "$NET/dns.force_fb"
ev $((NOW - 10)) dns_proxy_start 'pid=301 engine=x'
run_report
rq dns_force_fb_left 42 "C：force_fb 剩余 42s"
rq dns_tether running:999 "C：tether running:999"
rq dns_alert_reason 'force_fb=42s' "优先级 2：force_fb 压过 tether"

rm -f "$NET/dns.force_fb"
run_report
rq dns_force_fb_left 0 "C：无 force_fb → left=0"
rq dns_alert 1 "C：tether running → 仍告警"
rq dns_alert_reason 'tether=running' "优先级 3：tether=running"

new_case D
set_net ok 0 0
export DNS_REPORT_TETHER=stopped
printf '%s\n' "$((NOW - 5))" > "$NET/dns.force_fb"
ev $((NOW - 10)) dns_proxy_start 'pid=401 engine=x'
run_report
rq dns_force_fb_left 0 "force_fb 过期 → left=0"
rq dns_alert 0 "过期 force_fb + tether stopped + 1 次重启 → 无告警"
rq dns_alert_reason '' "无告警时 reason 为空"

# ============================================================================
echo "== 5. dns-report：最近重启原因的窗口 / 触发类 / 回落 / 转义 =="
# ============================================================================
new_case C1
set_net ok 0 0
ev $((NOW - 130)) dns_proxy_start 'pid=1 engine=x'
ev $((NOW - 131)) dns_probe_restart 'old-trigger'
ev $((NOW - 116)) dns_probe_restart 'too-old'          # 16s 前：超出窗口
ev $((NOW - 110)) dns_upstream_switch 'fail_open=1'    # 窗口内更早
ev $((NOW - 101)) dns_upstream_fallback 'ttl=120'      # 窗口内最新 → 应选中
ev $((NOW - 100)) dns_proxy_start 'pid=2 engine=x upstream=y fallback=z'
ev $((NOW - 99)) dns_stopped_watch 'state=T pid=9'     # start 之后：不算
ev $((NOW - 95)) dns_stopped_watch 'state=T pid=10'    # start 之后：不算
run_report
rq dns_last_restart_ts "$((NOW - 100))" "C1：最后一条 start 是 NOW-100"
rq dns_last_restart_reason 'dns_upstream_fallback:ttl=120' "C1：窗口内最新触发事件 = dns_upstream_fallback:ttl=120（忽略 start 之后与 16s 前）"

new_case C2
set_net ok 0 0
ev $((NOW - 115)) dns_stopped_watch 'state=T pid=55'   # 恰好 15s 前 → 含
ev $((NOW - 100)) dns_proxy_start 'pid=77 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=none'
run_report
rq dns_last_restart_reason 'dns_stopped_watch:state=T pid=55' "C2：15s 边界含（≤15s）"

new_case C3
set_net ok 0 0
ev $((NOW - 116)) dns_stopped_watch 'state=T pid=old'  # 16s 前 → 窗口外
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"pid=88 note=\\"a b\\" path=c\\\\d"}\n' "$((NOW - 100))" >> "$EVT"
run_report
rq dns_last_restart_reason 'dns_proxy_start:pid=88 note="a b" path=c\d' "C3：无窗口内触发类 → 回落 dns_proxy_start:<detail>，引号/反斜杠反转义"

new_case C4
set_net ok 0 0
run_report
rq dns_last_restart_ts 0 "C4：无重启事件 → last_ts=0"
rq dns_last_restart_reason '' "C4：无重启事件 → reason 为空"
rq dns_restarts_today 0 "C4：无事件文件 → today=0"
rq dns_restarts_1h 0 "C4：无事件文件 → 1h=0"

# ============================================================================
echo "== 6. dns-report：引擎变体 / 缺失目录容错 =="
# ============================================================================
new_case E
set_net ok 0 0
printf '555\n' > "$NET/dns.pid"
fake_proc 555 '/system/bin/dnsmasq --no-daemon --port=5353 --user=root --server=198.19.255.254#53 '
run_report
rq dns_engine system-2.51-single "系统 /system/bin/dnsmasq、无 strict-order → system-2.51-single"
rq dns_engine_path /system/bin/dnsmasq "系统引擎路径"
rq dns_strict_order 0 "系统 2.51：strict_order=0"
rq dns_user_mode root "系统 2.51：--user=root → root"

printf '556\n' > "$NET/dns.pid"
fake_proc 556 '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --server=198.19.255.254#53 --user= '
run_report
rq dns_engine bundled-2.93-single "内置 2.93、无 strict-order → bundled-2.93-single"
rq dns_strict_order 0 "内置单上游：strict_order=0"
rq dns_user_mode empty "内置：--user= → empty"

# pid 文件在但进程不存在 → 引擎 unknown、uptime 0、路径回落默认二进制
printf '99999\n' > "$NET/dns.pid"
printf '%s\n' "$((NOW - 500))" > "$NET/dns.start"
run_report
rq dns_pid 99999 "陈旧 dns.pid 仍原样报告"
rq dns_uptime 0 "进程不存活 → uptime=0（不拿陈旧 dns.start 充数）"
rq dns_engine unknown "pid 不存活 → engine=unknown"
rq dns_engine_path "$ROOT/bin/dnsmasq" "无 cmdline → engine_path 回落模块 bin/dnsmasq"

new_case F
rm -rf "$STATE" "$NET"
run_report
t_zero "$RC" "状态/网络目录都不存在时 dns-report 仍退出 0"
rq dns_pid 0 "缺目录：dns_pid=0"
rq dns_uptime 0 "缺目录：dns_uptime=0"
rq dns_engine unknown "缺目录：dns_engine=unknown"
rq dns_restarts_today 0 "缺目录：today=0"
rq dns_restarts_1h 0 "缺目录：1h=0"
rq dns_last_restart_ts 0 "缺目录：last_ts=0"
rq dns_last_restart_reason '' "缺目录：reason 为空"
rq dns_force_fb_left 0 "缺目录：force_fb_left=0"
rq dns_log_bytes 0 "缺目录：log_bytes=0"
rq dns_alert 0 "缺目录：alert=0"
rq dns_alert_reason '' "缺目录：alert_reason 为空"

# ============================================================================
echo "== 7. netmon：dns_proxy_start / dns_restart_storm 事件 + 阈值 =="
# ============================================================================
NETMON_SRC=$(cat "$NETMON")
t_contains 'DNS_RESTART_ALERT_PER_HOUR=${DNS_RESTART_ALERT_PER_HOUR:-6}' "$NETMON_SRC" "netmon：阈值 env 默认 6"
t_contains 'state_event dns_proxy_start "pid=' "$NETMON_SRC" "netmon：dns_proxy_start 事件（pid/engine/upstream/fallback）"
t_contains 'dns_note_proxy_start' "$NETMON_SRC" "netmon：成功启动后调用 dns_note_proxy_start"
t_contains 'state_event dns_restart_storm "unexpected_1h=$un switch_1h=$sw total_1h=$n threshold=$thr"' "$NETMON_SRC" "netmon：dns_restart_storm detail 含意外/正常切换/总数"
t_contains 'DNS unexpected restart storm' "$NETMON_SRC" "netmon：只对意外失败重启发风暴日志"
t_contains 'dns_recent_event_count dns_restart_storm' "$NETMON_SRC" "netmon：近 1h 已有 storm 则不再发"
t_contains '. "$MODDIR/tools/state.sh"' "$NETMON_SRC" "netmon 已 source state.sh（state_event 可用）"

# 成功路径：dns_start 中事件调用恰一次，且在所有失败 return / dns_wake / 日志之后。
DS=$(fn "$NETMON" dns_start)
t_eq "$(printf '%s\n' "$DS" | grep -c 'dns_note_proxy_start')" 1 "dns_start 成功路径只调一次 dns_note_proxy_start"
POS_OK=$(printf '%s\n' "$DS" | awk '/dns proxy failed to/{f=NR} /^  dns_wake /{w=NR} /dns_note_proxy_start/{n=NR} END{print (n>f && n>w && n>0) ? "ok" : "bad"}')
t_eq "$POS_OK" "ok" "dns_proxy_start 在所有失败 return 与 dns_wake/日志之后（失败启动不发）"

eval "$(fn "$NETMON" dns_restart_alert_threshold)"
eval "$(fn "$NETMON" dns_recent_event_count)"
eval "$(fn "$NETMON" dns_restart_split)"
eval "$(fn "$NETMON" dns_note_proxy_start)"
log() { printf '%s\n' "$*" >> "$NMLOG"; }
dns_engine_label() { printf 'bundled-2.93-failover\n'; }

unset DNS_RESTART_ALERT_PER_HOUR
t_eq "$(dns_restart_alert_threshold)" 6 "阈值默认 6"
DNS_RESTART_ALERT_PER_HOUR=abc
t_eq "$(dns_restart_alert_threshold)" 6 "阈值非法 → 6"
DNS_RESTART_ALERT_PER_HOUR=2
t_eq "$(dns_restart_alert_threshold)" 2 "阈值 env 覆盖 2"

NM="$WORK/nm1"; NMLOG="$NM/log"; mkdir -p "$NM/state"
AH_STATE_DIR="$NM/state"; export AH_STATE_DIR
NM_EVT="$NM/state/events-$(date +%Y-%m-%d).jsonl"
t_eq "$(dns_recent_event_count dns_proxy_start "$(date +%s)" 3600)" 0 "无事件文件 → 计数 0（不报错）"
dns_note_proxy_start 101 198.19.255.254 '223.5.5.5#53'
t_zero $? "dns_note_proxy_start 第 1 次退出 0"
t_eq "$(dns_recent_event_count dns_proxy_start "$(date +%s)" 3600)" 1 "第 1 次后 1h 计数=1"
t_contains '"event":"dns_proxy_start"' "$(cat "$NM_EVT" 2>/dev/null)" "写出 dns_proxy_start 事件"
t_contains '"detail":"pid=101 engine=bundled-2.93-failover upstream=198.19.255.254 fallback=223.5.5.5#53"' "$(cat "$NM_EVT" 2>/dev/null)" "dns_proxy_start detail：pid/engine/upstream/fallback"
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 0 "低于阈值 2：尚无 storm"
dns_note_proxy_start 102 198.19.255.254 '223.5.5.5#53'
t_eq "$(dns_recent_event_count dns_proxy_start "$(date +%s)" 3600)" 2 "第 2 次后 1h 计数=2（含当前这条）"
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 1 "达到阈值 2：写 1 条 dns_restart_storm"
t_contains '"detail":"unexpected_1h=2 switch_1h=0 total_1h=2 threshold=2"' "$(cat "$NM_EVT" 2>/dev/null)" "storm detail 列出意外/正常切换/总数（当前事件计入）"
t_contains 'DNS unexpected restart storm: 2 unexpected + 0 normal upstream switches in 1h (total=2, threshold=2)' "$(cat "$NMLOG" 2>/dev/null)" "风暴日志只统计意外失败重启并列出正常切换"
dns_note_proxy_start 103 198.19.255.254 '223.5.5.5#53'
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 1 "1h 内已有 storm → 第 3 次不重复发"
t_eq "$(dns_recent_event_count dns_proxy_start "$(date +%s)" 3600)" 3 "第 3 次后计数=3"
t_eq "$(printf '%s\n' "$(cat "$NMLOG" 2>/dev/null)" | grep -c 'DNS unexpected restart storm')" 1 "风暴日志也只 1 条"
t_eq "$(printf '%s\n' "$(cat "$NMLOG" 2>/dev/null)" | grep -c 'DNS restart storm')" 0 "旧的总重启风暴日志不再输出"

# 2.05 后续：dns_upstream_switch（fail-open 正常切上游）不计入 storm；意外失败仍单独计数。
NMS="$WORK/nm_split"; NMLOG="$NMS/log"; mkdir -p "$NMS/state"
AH_STATE_DIR="$NMS/state"; export AH_STATE_DIR
NMSPLIT_EVT="$NMS/state/events-$(date +%Y-%m-%d).jsonl"
DNS_RESTART_ALERT_PER_HOUR=2
state_event dns_upstream_switch 'fail_open=1'
dns_note_proxy_start 401 223.5.5.5 none
state_event dns_upstream_switch 'fail_open=0'
dns_note_proxy_start 402 198.19.255.254 '223.5.5.5#53'
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 0 "两次正常上游切换（总数=阈值2）不触发 storm"
t_eq "$(dns_restart_split "$(date +%s)" 3600)" "0 2 2" "dns_restart_split：意外0 / 正常切换2 / 总数2"
state_event dns_probe_restart 'one.one.one.one'
dns_note_proxy_start 403 198.19.255.254 '223.5.5.5#53'
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 0 "意外 1 + 切换 2 = 总数3，但意外<阈值2 → 仍不 storm"
state_event dns_probe_restart 'one.one.one.one'
dns_note_proxy_start 404 198.19.255.254 '223.5.5.5#53'
t_eq "$(dns_restart_split "$(date +%s)" 3600)" "2 2 4" "达到意外阈值2：split=2 2 4"
t_eq "$(dns_recent_event_count dns_restart_storm "$(date +%s)" 3600)" 1 "意外失败达到阈值2 → 发 storm"
t_contains '"detail":"unexpected_1h=2 switch_1h=2 total_1h=4 threshold=2"' "$(cat "$NMSPLIT_EVT" 2>/dev/null)" "storm detail 同时记录 2 次正常切换与 2 次意外失败"

# 1h 窗口与边界：now-3600 含、now-3601 不含、未来不含
NM2="$WORK/nm_window"; mkdir -p "$NM2/state"
NM2_EVT="$NM2/state/events-$(date +%Y-%m-%d).jsonl"
T0=$(date +%s)
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"a"}\n' "$((T0 - 3601))" >> "$NM2_EVT"
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"b"}\n' "$((T0 - 3600))" >> "$NM2_EVT"
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"c"}\n' "$T0" >> "$NM2_EVT"
printf '{"v":1,"ts":%s,"event":"dns_proxy_start","detail":"d"}\n' "$((T0 + 30))" >> "$NM2_EVT"
AH_STATE_DIR="$NM2/state"
t_eq "$(dns_recent_event_count dns_proxy_start "$T0" 3600)" 2 "1h 计数：now-3600 含、now-3601 与未来不含"

# 过期 storm 不抑制新 storm；事件文件不存在不报错
NM3="$WORK/nm3"; NMLOG="$NM3/log"; mkdir -p "$NM3/state"
NM3_EVT="$NM3/state/events-$(date +%Y-%m-%d).jsonl"
printf '{"v":1,"ts":%s,"event":"dns_restart_storm","detail":"old"}\n' "$(($(date +%s) - 4000))" > "$NM3_EVT"
AH_STATE_DIR="$NM3/state"; DNS_RESTART_ALERT_PER_HOUR=1
dns_note_proxy_start 201 198.19.255.254 '223.5.5.5#53'
t_eq "$(printf '%s\n' "$(cat "$NM3_EVT" 2>/dev/null)" | grep -c 'dns_restart_storm')" 2 "1h 外的旧 storm 不抑制新 storm（共 2 条）"
AH_STATE_DIR="$WORK/no_such_state"
DNS_RESTART_ALERT_PER_HOUR=6
dns_note_proxy_start 301 198.19.255.254 '223.5.5.5#53'
t_zero $? "事件目录不存在时 dns_note_proxy_start 不报错"
t_eq "$(dns_recent_event_count dns_proxy_start "$(date +%s)" 3600)" 1 "缺失目录自动创建并写入 1 条"
t_file "$WORK/no_such_state/events-$(date +%Y-%m-%d).jsonl" "缺失目录的事件文件已创建"

# ============================================================================
echo "== 8. WebUI：app.js 新字段 / alert / 事件过滤 + i18n 词条 + 构建产物 =="
# ============================================================================
APP_SRC=$(cat "$APP")
I18N_SRC=$(cat "$I18N")
for f in dns_alert dns_engine dns_engine_path dns_upstream dns_fallback dns_uptime \
         dns_restarts_today dns_restarts_1h dns_restarts_unexpected_1h dns_restarts_switch_1h \
         dns_last_restart_ts dns_last_restart_reason \
         dns_force_fb_left dns_tether dns_strict_order dns_user_mode \
         dns_cache_queries dns_cache_queries_a dns_cache_cached dns_cache_forwarded \
         dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl; do
  t_contains "$f" "$APP_SRC" "app.js 使用 $f"
done
t_contains "s.dns_alert === '1'" "$APP_SRC" "app.js：dns_alert==='1' 判定"
t_contains '!dnsAlert' "$APP_SRC" "app.js：ok 判定考虑 dns_alert"
t_contains 'note warn' "$APP_SRC" "app.js：DNS 告警用 note warn 提示条"
t_contains "ln.split('|')[1] !== 'dns_proxy_start'" "$APP_SRC" "app.js：最近事件过滤 dns_proxy_start"
t_contains 'DNS 可观测性' "$APP_SRC" "app.js：DNS 状态块标题"
t_contains 'DNS 告警' "$APP_SRC" "app.js：DNS 告警文案"
t_contains 'unexpected_restarts_1h=' "$APP_SRC" "app.js：新告警原因 unexpected_restarts_1h"
t_contains '意外失败重启' "$APP_SRC" "app.js：展示意外失败重启分类"
t_contains '正常上游切换' "$APP_SRC" "app.js：展示正常上游切换分类"
# 1.94 缓存/TTL：旧后端无键不渲染；ttl=0→未限制；size=0/缺失→-；展示块接进稳定性卡
t_contains 'DNS_CACHE_KEYS' "$APP_SRC" "app.js：缓存键清单"
t_contains 'DNS_CACHE_KEYS.some((k) => k in s)' "$APP_SRC" "app.js：旧后端无缓存键时不渲染缓存块"
t_contains "v === 0 ? t('未限制')" "$APP_SRC" "app.js：ttl=0 → 未限制"
t_contains 'size === null || size === 0' "$APP_SRC" "app.js：size 未知/0 → -"
t_contains 'DNS 缓存' "$APP_SRC" "app.js：DNS 缓存小节标题"
t_contains '${dnsCacheBlock(s)}' "$APP_SRC" "app.js：稳定性卡渲染缓存块"

for k in 'DNS 可观测性' 'DNS 告警' 'DNS 状态异常' '引擎' '已运行' '严格顺序' '运行用户' \
         '主上游 / 备上游' '重启统计' '重启分类' '意外失败重启' '正常上游切换' '今日' '近 1 小时' '最近重启' '暂无重启记录' \
         'force_fb 剩余' '未生效' '已停止' '系统 dns_tether' '系统 dns_tether 正在运行' \
         '近 1 小时重启次数达到阈值' '近 1 小时意外失败重启达到阈值' 'force_fb 生效中：已切到备用上游，剩余' \
         'DNS 缓存' '缓存命中率' '日志行级近似' '查询数' '缓存大小' '缓存 TTL' '未限制' \
         'TTL 上限 / 下限（0 = 未限制）'; do
  t_contains "'$k': [" "$I18N_SRC" "i18n.js 有词条：$k"
done

if command -v node >/dev/null 2>&1; then
  NODE_CHK=$(cd "$ROOT/webui" && node --input-type=module -e '
    import { DICT } from "./src/lib/i18n.js";
   const keys = ["DNS 可观测性","DNS 告警","DNS 状态异常","引擎","已运行","严格顺序","运行用户","主上游 / 备上游","重启统计","重启分类","意外失败重启","正常上游切换","今日","近 1 小时","最近重启","暂无重启记录","force_fb 剩余","未生效","已停止","系统 dns_tether","系统 dns_tether 正在运行","近 1 小时重启次数达到阈值","近 1 小时意外失败重启达到阈值","force_fb 生效中：已切到备用上游，剩余","dns_proxy_start","dns_stopped_watch","dns_restart_storm","DNS 缓存","缓存命中率","日志行级近似","查询数","缓存大小","缓存 TTL","未限制","TTL 上限 / 下限（0 = 未限制）"];
    const bad = keys.filter((k) => {
      const v = DICT[k];
      if (!Array.isArray(v) || v.length < 2) return true;
      if (!v[0] || !v[1] || v[0] === k) return true;
      if (/[\u4e00-\u9fff]/.test(v[0])) return true;
      return false;
    });
    if (bad.length) { console.error("bad: " + bad.join(" | ")); process.exit(1); }
    console.log("ok " + keys.length);
  ' 2>&1); NODE_RC=$?
  if [ "$NODE_RC" -eq 0 ]; then t_ok "i18n 新词条 en/ja 非空、en 无中文（node 实测）"; else t_bad "i18n 新词条检查失败: $NODE_CHK"; fi
else
  t_ok "跳过 node i18n 深检（无 node）"
fi

ASSET=$(ls "$ROOT"/webroot/assets/*.js 2>/dev/null | sed -n '1p')
t_file "$ASSET" "webroot/assets 有构建 JS 产物"
if [ -n "$ASSET" ]; then
  for s in dns_alert dns_engine dns_restarts_1h dns_last_restart_reason dns_force_fb_left dns_tether 'DNS 可观测性' \
           'dns_restarts_unexpected_1h' 'dns_restarts_switch_1h' '重启分类' '意外失败重启' '正常上游切换' \
           'dns_cache_hit_pct' 'dns_cache_min_ttl' 'DNS 缓存' '缓存命中率' '日志行级近似' '未限制'; do
    if grep -qF -- "$s" "$ASSET" 2>/dev/null; then t_ok "构建产物含 [$s]（已重建）"; else t_bad "构建产物缺 [$s]（未重建？）"; fi
  done
fi

# ============================================================================
echo "== 9. sh -n 语法 =="
# ============================================================================
for f in "$DNSREPORT" "$NETMON" "$API" "$STATUS" "$TESTDIR/test_observability.sh" "$TESTDIR/test_cache_ui.sh"; do
  [ -f "$f" ] || continue
  sh -n "$f" 2>/dev/null
  t_zero $? "sh -n ${f##*/}"
done

t_summary
