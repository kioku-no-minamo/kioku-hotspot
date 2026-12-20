#!/system/bin/sh
# tests/test_probe_fail_drill.sh —— 1.97 安全 probe-fail 演练脚本的离线测试
#
# 覆盖（全部 fake：PATH 里的 id/iptables/sleep/date + fake netctl + fake 事件时间线；
#       不碰设备、不碰真实 iptables、不联网、不启动 stabilityd）：
#   1) 静态契约：sh -n；trap EXIT/INT/TERM/HUP；detached --cleanup-worker；
#      唯一注入/删除 spec（OUTPUT -o lo -p udp -m udp --dport 5353 + comment + -w 5）；
#      无 INPUT/FORWARD/nat/DNAT/清空/iptables-restore；无 killall/pkill/停止进程；无 grep -q 管道；
#      无 --keep-rule、无 config 修改；默认只读只预检、--run 才注入。
#   2) 只读预检：PASS 时零注入、只 -S 读取；打印 root/iptables/规则/dns pid+上游/stabilityd/
#      net.json/dns.force_fb/audit/events/事件基线；自动选今天/昨天/最近、--events 指定。
#   3) 预检拒绝（退出码 2、零注入）：非 root、缺 dns pid、dns_probe!=ok、fail_open=1、audit 漂移、
#      force_fb 未过期、watch_restart/restart_req 窗口内、已有同 comment 规则、其它 lo→5353 DROP、
#      显式 --events 不存在、锁被占用；--run 预检失败不清理真实状态且释放锁。
#   4) 参数校验（退出码 2，不进入 preflight）：--seconds 2/61/abc/018、--expect 非法、--comment 非法、
#      --events 缺值、未知选项/位置参数、--keep-rule；--help 退出 0。
#   5) --run 运行（fake 时钟）：context/restart/fallback/all 四种期望的成功路径；默认 expect=all；
#      摘要字段（fail/context/restart/fallback/recovery、recvq、ctx_pid、dns pid before/after、
#      耗时、rule_cleanup/rule_count、audit、result）；提前解除；规则计数 0；audit in sync。
#   6) 失败路径：期望未满足（exit 1）、无事件超时（exit 1）、恢复超时（exit 1）、
#      恢复后 audit 漂移（exit 1）、清理失败（exit 3 + 精确人工命令）；EXIT 路径清理。
#   7) 清理双保险：TERM trap 清理（exit 143、规则 0）；kill -9 后 detached sleep+delete 仍按精确
#      spec 删除（规则 0、日志）；stale lock 清理后可再次运行。
#
# 说明：fake sleep 对小数参数（轮询间隔）推进 fake 时钟并触发时间线；对整数参数（detached
#      worker 的 sleep 5）转给真实 sleep，所以 worker 的行为与真实设备一致。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_probe_fail_drill.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
if [ "${KEEP_WORK:-0}" = 1 ]; then
  trap 'printf "KEEP_WORK=%s\n" "$WORK"' EXIT INT TERM
else
  trap 'rm -rf "$WORK"' EXIT INT TERM
fi

DRILL="$ROOT/tools/probe-fail-drill.sh"
DOC="$ROOT/docs/62-probe-fail-drill.md"
TESTFILE="$ROOT/tests/test_probe_fail_drill.sh"
FAKEBIN="$WORK/fakebin"
REALBIN="$WORK/realbin"
TOOLBIN="$WORK/toolbin"
mkdir -p "$FAKEBIN" "$REALBIN" "$TOOLBIN"

_find_tool() {
  local n="$1" p d
  p=$(command -v "$n" 2>/dev/null) || p=""
  case "$p" in
    ""|/c/[Ww]indows/*)
      for d in "/c/Program Files/Git/usr/bin" "/d/Program Files/Git/usr/bin" "/usr/bin" "/bin"; do
        if [ -x "$d/$n" ]; then printf '%s' "$d/$n"; return 0; fi
        if [ -x "$d/$n.exe" ]; then printf '%s' "$d/$n.exe"; return 0; fi
      done ;;
    *) printf '%s' "$p"; return 0 ;;
  esac
  return 1
}

REAL_SLEEP=$(_find_tool sleep 2>/dev/null) || REAL_SLEEP=""
REAL_DATE=$(_find_tool date 2>/dev/null) || REAL_DATE=""
REAL_SH=$(command -v sh 2>/dev/null) || REAL_SH=sh
if [ -n "${AH_TEST_SH:-}" ]; then
  SH_BIN=$(command -v "$AH_TEST_SH" 2>/dev/null) || SH_BIN=""
  [ -n "$SH_BIN" ] || SH_BIN=$(_find_tool "$AH_TEST_SH" 2>/dev/null) || SH_BIN=""
  [ -n "$SH_BIN" ] || SH_BIN=$AH_TEST_SH
else
  SH_BIN=$REAL_SH
fi
if [ -z "$REAL_SLEEP" ]; then
  echo "!! 找不到 sleep，无法运行 test_probe_fail_drill.sh" >&2
  exit 1
fi
ln -s "$REAL_SLEEP" "$TOOLBIN/sleep" 2>/dev/null || cp "$REAL_SLEEP" "$TOOLBIN/sleep" 2>/dev/null
chmod +x "$TOOLBIN/sleep" 2>/dev/null || true
BASE_PATH=$PATH
export REAL_SLEEP REAL_DATE

# ---------------------------------------------------------------------------
# fake 命令
# ---------------------------------------------------------------------------
cat > "$FAKEBIN/id" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_UID:-0}"
EOF

cat > "$FAKEBIN/iptables" <<'EOF'
#!/bin/sh
# fake iptables：只接受 -w 5 -S / -S OUTPUT / -I OUTPUT 1 <spec> / -D OUTPUT <spec>；
# 规则状态存 $FAKE_IPT_STATE（每行 "-A OUTPUT ..."），所有调用逐行记到 $FAKE_IPT_LOG。
args="$*"
printf '%s\n' "$args" >> "${FAKE_IPT_LOG:?}"
verb=""
case " $args " in
  *" -S OUTPUT "*) verb=S ;;
  *" -S "*) verb=S ;;
  *" -I OUTPUT 1 "*) verb=I ;;
  *" -D OUTPUT "*) verb=D ;;
  *) echo "fake iptables: unexpected args: $args" >&2; exit 2 ;;
esac
rc=0
case "$verb" in
  S)
    [ -f "${FAKE_IPT_STATE:-}" ] && cat "$FAKE_IPT_STATE"
    ;;
  I)
    rest=${args#*-I OUTPUT 1 }
    printf -- '-A OUTPUT %s\n' "$rest" >> "${FAKE_IPT_STATE:?}"
    if [ -n "${FAKE_CLOCK_FILE:-}" ] && [ -f "$FAKE_CLOCK_FILE" ]; then
      cat "$FAKE_CLOCK_FILE" > "${FAKE_INJECT_CLOCK:-/dev/null}" 2>/dev/null
    fi
    ;;
  D)
    rest=${args#*-D OUTPUT }
    if [ "${FAKE_DEL_FAIL:-0}" = 1 ]; then
      echo "fake iptables: forced delete failure" >&2
      rc=1
    else
      target="-A OUTPUT $rest"
      tmp="${FAKE_IPT_STATE:?}.tmp.$$"
      awk -v target="$target" 'BEGIN { done = 0 } { if (!done && $0 == target) { done = 1; next } print } END { exit done ? 0 : 1 }' "$FAKE_IPT_STATE" > "$tmp"
      if [ $? = 0 ]; then
        mv -f "$tmp" "$FAKE_IPT_STATE"
      else
        rm -f "$tmp"
        echo "fake iptables: Bad rule (does a matching rule exist?)" >&2
        rc=1
      fi
    fi
    ;;
esac
# 注意：dash 的 `. file args` 不会把 args 设为 $1（MSYS bash 会）→ 用独立 sh 进程传参，跨 shell 一致。
if [ -n "${FAKE_IPT_HOOK:-}" ] && [ -f "$FAKE_IPT_HOOK" ]; then
  sh "$FAKE_IPT_HOOK" "$verb"
fi
exit $rc
EOF

cat > "$FAKEBIN/sleep" <<'EOF'
#!/bin/sh
# 小数参数 → fake 时钟 +1 并触发 tick hook；整数参数 → 真实 sleep（detached worker）。
arg="${1:-}"
case "$arg" in
  *.*|*[!0-9]*)
    c=$(cat "${FAKE_CLOCK_FILE:-/dev/null}" 2>/dev/null)
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    c=$((c + 1))
    printf '%s\n' "$c" > "$FAKE_CLOCK_FILE"
    if [ -n "${FAKE_TICK_HOOK:-}" ] && [ -f "$FAKE_TICK_HOOK" ]; then
      . "$FAKE_TICK_HOOK"
    fi
    exit 0
    ;;
  *)
    exec "${REAL_SLEEP:?}" "$@"
    ;;
esac
EOF

cat > "$FAKEBIN/date" <<'EOF'
#!/bin/sh
case "${1:-}" in
  +%s)
    c=$(cat "${FAKE_CLOCK_FILE:-/dev/null}" 2>/dev/null)
    case "$c" in ''|*[!0-9]*) c="${FAKE_CLOCK_START:-1000}" ;; esac
    printf '%s\n' "$c" ;;
  +%Y-%m-%d) printf '%s\n' "${FAKE_TODAY:-2026-12-20}" ;;
  +%H:%M:%S) printf '00:00:00\n' ;;
  *) exec "${REAL_DATE:?}" "$@" ;;
esac
EOF

cat > "$FAKEBIN/ipt-hook.sh" <<'EOF'
# 由 fake iptables source；$1=verb。删除成功且 FAKE_RECOVER=1 → 模拟 stabilityd 恢复：
# 追加 dns_probe_ok、net.json dns_probe=ok、dns.pid 换成新 pid。
if [ "${1:-}" = "D" ] && [ "${FAKE_DEL_FAIL:-0}" != 1 ] && [ "${FAKE_RECOVER:-1}" = 1 ]; then
  printf '{"v":1,"ts":%s,"event":"dns_probe_ok","detail":"1.1.1.1 1.0.0.1"}\n' "$(date +%s)" >> "${FAKE_EVENTS_FILE:?}"
  printf '{"v":1,"ts":%s,"dns_probe":"ok","dns_failover":"0","fail_open":"0","dns_up":"1","vpn":"up"}\n' "$(date +%s)" > "${FAKE_NET_JSON:?}"
  printf '%s\n' "${FAKE_NEW_PID:-5252}" > "${FAKE_DNS_PIDF:?}"
fi
EOF

cat > "$FAKEBIN/tick-hook.sh" <<'EOF'
# 由 fake sleep source（每次 fake 时钟 +1）。按 $FAKE_TIMELINE（dt|event|detail）写入事件。
clock=$(cat "${FAKE_CLOCK_FILE:-/dev/null}" 2>/dev/null)
inj=$(cat "${FAKE_INJECT_CLOCK:-/dev/null}" 2>/dev/null)
case "$inj" in ''|*[!0-9]*) exit 0 ;; esac
case "$clock" in ''|*[!0-9]*) exit 0 ;; esac
dt=$((clock - inj))
[ "$dt" -ge 0 ] || exit 0
[ -f "${FAKE_TIMELINE:-/dev/null}" ] || exit 0
while IFS='|' read -r at ev detail; do
  case "$at" in ''|*[!0-9]*) continue ;; esac
  [ "$at" = "$dt" ] || continue
  printf '{"v":1,"ts":%s,"event":"%s","detail":"%s"}\n' "$clock" "$ev" "$detail" >> "${FAKE_EVENTS_FILE:?}"
done < "$FAKE_TIMELINE"
EOF

cat > "$FAKEBIN/netctl" <<'EOF'
#!/bin/sh
[ "${1:-}" = "audit" ] || { echo "fake netctl: unexpected: $*" >&2; exit 2; }
n=0
[ -f "${FAKE_AUDIT_COUNT:-/dev/null}" ] && n=$(cat "$FAKE_AUDIT_COUNT" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
printf '%s\n' "$n" > "${FAKE_AUDIT_COUNT:-/dev/null}" 2>/dev/null
mode="${FAKE_AUDIT_MODE:-sync}"
case "$mode" in
  drift) echo "netctl audit: 2 drift group(s)"; exit 1 ;;
  drift_after_first)
    if [ "$n" -ge 2 ]; then echo "netctl audit: 1 drift group(s)"; exit 1; fi ;;
  *) ;;
esac
echo "netctl audit: in sync"
exit 0
EOF

chmod +x "$FAKEBIN/id" "$FAKEBIN/iptables" "$FAKEBIN/sleep" "$FAKEBIN/date" "$FAKEBIN/netctl" 2>/dev/null || true
ln -s "$FAKEBIN/id" "$REALBIN/id" 2>/dev/null || cp "$FAKEBIN/id" "$REALBIN/id" 2>/dev/null
ln -s "$FAKEBIN/iptables" "$REALBIN/iptables" 2>/dev/null || cp "$FAKEBIN/iptables" "$REALBIN/iptables" 2>/dev/null
ln -s "$REAL_SLEEP" "$REALBIN/sleep" 2>/dev/null || cp "$REAL_SLEEP" "$REALBIN/sleep" 2>/dev/null
chmod +x "$REALBIN/id" "$REALBIN/iptables" "$REALBIN/sleep" 2>/dev/null || true

export FAKE_IPT_HOOK="$FAKEBIN/ipt-hook.sh"
export FAKE_TICK_HOOK="$FAKEBIN/tick-hook.sh"
export FAKE_AUDIT_MODE=sync

use_fake_path() { PATH="$FAKEBIN:$TOOLBIN:$BASE_PATH"; export PATH; }
use_real_path() { PATH="$REALBIN:$TOOLBIN:$BASE_PATH"; export PATH; }

# ---------------------------------------------------------------------------
# 用例夹具
# ---------------------------------------------------------------------------
NEW_PID=5252
export NEW_PID

new_case() { # $1=name
  C="$WORK/$1"
  rm -rf "$C"
  mkdir -p "$C/ah_state" "$C/ah_net" "$C/proc/$$" "$C/bin"
  FAKE_IPT_STATE="$C/ipt.state"; : > "$FAKE_IPT_STATE"
  FAKE_IPT_LOG="$C/ipt.log"; : > "$FAKE_IPT_LOG"
  FAKE_CLOCK_FILE="$C/clock"; printf '1000\n' > "$FAKE_CLOCK_FILE"
  FAKE_CLOCK_START=1000
  FAKE_INJECT_CLOCK="$C/inject_clock"; rm -f "$FAKE_INJECT_CLOCK"
  FAKE_TODAY=2026-12-20
  FAKE_TIMELINE="$C/timeline"; : > "$FAKE_TIMELINE"
  FAKE_EVENTS_FILE="$C/ah_state/events-$FAKE_TODAY.jsonl"; : > "$FAKE_EVENTS_FILE"
  FAKE_NET_JSON="$C/ah_state/net.json"
  printf '{"v":1,"ts":1000,"dns_probe":"ok","dns_failover":"0","fail_open":"0","dns_up":"1","vpn":"up"}\n' > "$FAKE_NET_JSON"
  FAKE_DNS_PIDF="$C/ah_net/dns.pid"; printf '%s\n' "$$" > "$FAKE_DNS_PIDF"
  FAKE_SDPIDF="$C/stabilityd.pid"; printf '%s\n' "$$" > "$FAKE_SDPIDF"
  printf 'dnsmasq\0--port=5353\0--listen-address=192.168.1.1\0--server=198.19.255.254#53\0--server=223.5.5.5\0--server=/cn/223.5.5.5#53\0' > "$C/proc/$$/cmdline"
  FAKE_AUDIT_MODE=sync
  FAKE_AUDIT_COUNT="$C/audit.count"; rm -f "$FAKE_AUDIT_COUNT"
  FAKE_UID=0
  FAKE_RECOVER=1
  FAKE_NEW_PID=$NEW_PID
  FAKE_DEL_FAIL=0
  PROBE_DRILL_RECOVER_TIMEOUT=3
  PROBE_DRILL_POLL=0.2
  AH_STATE_DIR="$C/ah_state"
  NETMON_DIR="$C/ah_net"
  STABILITYD_PIDF="$FAKE_SDPIDF"
  PROBE_DRILL_PROC="$C/proc"
  PROBE_DRILL_NETCTL="$FAKEBIN/netctl"
  export FAKE_IPT_STATE FAKE_IPT_LOG FAKE_CLOCK_FILE FAKE_CLOCK_START FAKE_INJECT_CLOCK \
    FAKE_TODAY FAKE_TIMELINE FAKE_EVENTS_FILE FAKE_NET_JSON FAKE_DNS_PIDF FAKE_SDPIDF \
    FAKE_AUDIT_MODE FAKE_AUDIT_COUNT FAKE_UID FAKE_RECOVER FAKE_NEW_PID FAKE_DEL_FAIL \
    PROBE_DRILL_RECOVER_TIMEOUT PROBE_DRILL_POLL AH_STATE_DIR NETMON_DIR STABILITYD_PIDF \
    PROBE_DRILL_PROC PROBE_DRILL_NETCTL
  OUT="$C/out.txt"
  RC=""
  : > "$OUT"
  use_fake_path
}

run_drill() { # args... → $OUT, $RC
  sh_out="$OUT"
  "$SH_BIN" "$DRILL" "$@" > "$sh_out" 2>&1
  RC=$?
  return 0
}

out_has() { t_contains "$1" "$(cat "$OUT")" "$2"; }
out_lacks() { t_not_contains "$1" "$(cat "$OUT")" "$2"; }

ipt_last() { tail -n 1 "$FAKE_IPT_LOG" 2>/dev/null; }
ipt_count_exact() { awk -v s="$1" '$0 == s { n++ } END { print n + 0 }' "$FAKE_IPT_LOG"; }

ADD_SPEC='-w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP'
DEL_SPEC='-w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP'

assert_safe_iptables() { # $1=label
  local bad nw
  bad=$(awk -v a="$ADD_SPEC" -v d="$DEL_SPEC" '$0 != a && $0 != d && $0 != "-w 5 -S OUTPUT" && $0 != "-w 5 -S" { print }' "$FAKE_IPT_LOG")
  t_eq "$bad" "" "$1：iptables 调用仅有允许的 spec 与只读 -S（无 INPUT/清空/其它链）"
  nw=$(awk '$0 !~ /^-w 5 / { n++ } END { print n + 0 }' "$FAKE_IPT_LOG")
  t_eq "$nw" "0" "$1：所有 iptables 调用都带 -w 5"
}

ctx_detail() { # [$1=recvq]
  printf 'dns_probe=fail dns_fails=1 state=S pid=%s recvq=%s wchan=do_sys_poll rchar=111 wchar=222 syscr=3 syscw=4 load1=9.42 load5=9.91 load15=10.00 memavail=5464208 dnslog=352 dnslog_tail=dnsmasq:_query[A]_one.one.one.one_from_192.168.1.1 dns_up=1 fail_open=0 dns_failover=0 vpn=up probe_ts=999' "$$" "${1:-0}"
}

add_event() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$FAKE_TIMELINE"; }
timeline_context() {
  add_event 1 dns_probe_fail one.one.one.one
  add_event 1 dns_probe_fail_context "$(ctx_detail 0)"
  add_event 1 dns_probe_fallback one.one.one.one
}
timeline_restart() {
  timeline_context
  add_event 2 dns_probe_restart one.one.one.one
}
timeline_fallback() {
  timeline_restart
  add_event 3 dns_upstream_fallback ttl=120
}

wait_injected_armed() { # $1=max_iterations：等规则已注入且 detached worker 已打印 armed
  local i=0 logf
  logf="$C/ah_probe_fail_drill_cleanup.log"
  while [ "$i" -lt "$1" ]; do
    if [ -s "$FAKE_IPT_STATE" ] && [ -f "$logf" ] && \
       awk '/cleanup-worker: armed/{ f = 1 } END { exit !f }' "$logf" 2>/dev/null; then
      return 0
    fi
    "$REAL_SLEEP" 0.05
    i=$((i + 1))
  done
  return 1
}

wait_log_has() { # $1=literal $2=logfile $3=max_iterations
  local i=0
  while [ "$i" -lt "$3" ]; do
    if [ -f "$2" ] && awk -v p="$1" 'index($0, p) > 0 { f = 1 } END { exit !f }' "$2" 2>/dev/null; then
      return 0
    fi
    "$REAL_SLEEP" 0.05
    i=$((i + 1))
  done
  return 1
}

# ===========================================================================
echo "== 1. 静态契约 / sh -n =="
for _f in "$DRILL" "$TESTFILE" "$DOC"; do
  t_file "$_f" "存在 ${_f##*/}"
done
"$SH_BIN" -n "$DRILL" 2>/dev/null; t_zero $? "probe-fail-drill.sh sh -n"
"$SH_BIN" -n "$TESTFILE" 2>/dev/null; t_zero $? "test_probe_fail_drill.sh sh -n"

SRC=$(cat "$DRILL")
t_contains "trap 'on_exit \$?' 0" "$SRC" "注册 EXIT trap 清理入口"
t_contains "trap 'exit 129' 1" "$SRC" "HUP trap 经 exit 触发 EXIT 清理"
t_contains "trap 'exit 130' 2" "$SRC" "INT trap 经 exit 触发 EXIT 清理"
t_contains "trap 'exit 143' 15" "$SRC" "TERM trap 经 exit 触发 EXIT 清理"
t_contains "trap '' 0 1 2 15" "$SRC" "on_exit 屏蔽重复信号/重入"
t_contains "--cleanup-worker" "$SRC" "detached 清理 worker 入口"
t_contains "cleanup_worker_main()" "$SRC" "cleanup worker 函数"
t_contains 'sleep "$delay"' "$SRC" "detached 兜底先 sleep 再删除"
t_contains "spawn_safety_cleanup()" "$SRC" "spawn_safety_cleanup 双保险"
t_contains "SAFETY_GRACE=2" "$SRC" "detached 安全余量 2s"
t_contains 'trap '"'"''"'"' HUP' "$SRC" "worker 忽略 HUP；TERM 可被主流程停止"

t_contains '-w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP' "$SRC" "唯一注入 spec：-w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 + comment + DROP"
t_contains '-w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP' "$SRC" "主清理 spec：-w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 + comment + DROP"
t_contains '-D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment "$c" -j DROP' "$SRC" "worker 用同一精确 spec 删除"
t_contains 'count_comment_stdin()' "$SRC" "按 comment 精确计数（不按整链判断）"
t_contains 'count_drop_stdin()' "$SRC" "检测任意 lo→5353 OUTPUT DROP"
t_contains 'iptables -w 5 -S OUTPUT' "$SRC" "预检/清理用 -w 5 -S OUTPUT 读取"
t_contains 'iptables -w 5 -S 2>' "$SRC" "预检查看整个 filter 的同 comment 规则"
t_contains '已有同 comment=' "$SRC" "检测到同 comment 规则时拒绝"
t_contains '已有丢 lo→5353 的 OUTPUT DROP 规则' "$SRC" "检测到其它 lo→5353 DROP 时拒绝"
t_contains 'HOLD_SECONDS=18' "$SRC" "--seconds 默认 18"
t_contains 'EXPECT=all' "$SRC" "--expect 默认 all"
t_contains 'COMMENT=ah-drill-probe-fail' "$SRC" "--comment 默认 ah-drill-probe-fail"
t_contains 'HOLD_SECONDS" -lt 3' "$SRC" "--seconds 下限 3"
t_contains 'HOLD_SECONDS" -gt 60' "$SRC" "--seconds 上限 60"
t_contains 'RUN_MODE" != 1' "$SRC" "默认仅预检；--run 才注入"
t_contains 'acquire_lock' "$SRC" "--run 单实例锁"

for _forbidden in 'INPUT' 'FORWARD' 'PREROUTING' 'AHCTL_DNS' '-t nat' '--to-destination' \
  'iptables-restore' '--flush' '-F OUTPUT' 'killall' 'pkill' 'kill -STOP' 'kill -CONT' 'kill -KILL' \
  'grep -q' '--keep-rule' 'config.conf' 'netmon.sh' 'supervisor' 'cleanup -f'; do
  t_not_contains "$_forbidden" "$SRC" "源码不含禁止项: $_forbidden"
done
case "$SRC" in
  *"iptables -F"*) t_bad "源码不应含 iptables -F（清空链）" ;;
  *) t_ok "源码无 iptables -F（不按链清空）" ;;
esac
case "$SRC" in
  *"iptables -t nat"*) t_bad "源码不应操作 nat 表" ;;
  *) t_ok "源码不操作 nat 表" ;;
esac
t_not_contains "kill -TERM" "$SRC" "不向外部进程发 TERM（只 kill 自己的 cleanup worker）"
t_contains 'kill "$DETACHED_PID"' "$SRC" "仅停止自己的 detached worker"

# ===========================================================================
echo "== 2. 只读预检（默认无 --run；不注入）=="
new_case preflight_ok
run_drill
t_eq "$RC" "0" "无参数预检退出 0（基线健康）"
out_has "预检结果: PASS" "预检 PASS 行"
out_has "只读；未注入" "预检声明只读未注入"
out_has "run=no" "参数显示 run=no"
out_has "uid=0" "显示 root 检查"
out_has "net.json: vpn=up dns_probe=ok dns_failover=0 fail_open=0 dns_up=1" "显示 net.json 当前状态"
out_has "dns pid: $$（alive）" "显示当前 dns pid"
out_has "当前默认上游(cmdline): 198.19.255.254#53 223.5.5.5" "显示当前 dnsmasq 默认上游（不含 CN 分流）"
out_has "stabilityd: pid=$$（alive）" "显示 stabilityd pid"
out_has "OUTPUT 规则: 同 comment=ah-drill-probe-fail 0 条；lo→5353 DROP（任意 comment）0 条" "显示现有规则计数"
out_has "netctl audit: in sync" "预检 audit in sync"
out_has "events: $FAKE_EVENTS_FILE（自动" "自动选中今天的 events 文件"
out_has "事件基线: fail=0 context=0 hint=0 restart=0 upstream_fallback=0 ok=0" "显示事件基线"
out_lacks "已注入" "只读预检不打印已注入"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "只读预检后规则状态仍空"
t_eq "$(awk '$0 != "-w 5 -S OUTPUT" && $0 != "-w 5 -S" { n++ } END { print n + 0 }' "$FAKE_IPT_LOG")" "0" "只读预检只调用 iptables -S（无 -I/-D）"
case " $FAKE_IPT_LOG " in *" -I "*|*" -D "*) t_bad "只读预检不应出现 -I/-D" ;; *) t_ok "只读预检无 -I/-D 调用" ;; esac
[ -d "$C/ah_probe_fail_drill.lock.d" ]; t_nonzero $? "只读预检不创建锁目录"

# ---- 自动选最近一天（今天不存在时）----
new_case preflight_yesterday
EV_OLD="$C/ah_state/events-2026-12-19.jsonl"
printf '{"v":1,"ts":999,"event":"dns_probe_ok","detail":"x"}\n' > "$EV_OLD"
rm -f "$FAKE_EVENTS_FILE"
run_drill
t_eq "$RC" "0" "今天 events 不存在→昨天最近文件，预检仍 PASS"
out_has "events: $EV_OLD（自动" "自动回退到最近一天 events-2026-12-19.jsonl"
out_has "事件基线: fail=0 context=0 hint=0 restart=0 upstream_fallback=0 ok=1" "基线统计读到昨天文件中的 ok=1"

new_case preflight_none
rm -f "$FAKE_EVENTS_FILE"
run_drill
t_eq "$RC" "0" "今天/昨天 events 都不存在：自动选今天路径（允许稍后创建），预检 PASS"
out_has "events: $FAKE_EVENTS_FILE（自动" "无 events 时显示今天的路径"
out_has "事件基线: fail=0 context=0 hint=0 restart=0 upstream_fallback=0 ok=0" "无 events 时基线全 0"

new_case preflight_explicit
EV_CUSTOM="$C/custom-events.jsonl"
printf '{"v":1,"ts":999,"event":"dns_probe_fail","detail":"old"}\n' > "$EV_CUSTOM"
run_drill --events "$EV_CUSTOM"
t_eq "$RC" "0" "--events 指定存在的文件：预检 PASS"
out_has "events: $EV_CUSTOM（--events 指定）" "--events 指定路径被采用"
out_has "事件基线: fail=1 context=0 hint=0 restart=0 upstream_fallback=0 ok=0" "显式文件基线正确"

# ===========================================================================
echo "== 3. 预检拒绝（退出码 2；零注入）=="
new_case pf_nonroot
FAKE_UID=1000
run_drill
t_eq "$RC" "2" "非 root → 退出 2"
out_has "需要 root" "非 root 提示"
out_has "预检结果: FAIL" "非 root 预检 FAIL"
[ -s "$FAKE_IPT_LOG" ]; t_nonzero $? "非 root 不调用 iptables"

new_case pf_no_dns_pid
rm -f "$FAKE_DNS_PIDF"
run_drill
t_eq "$RC" "2" "缺 dns pid → 退出 2"
out_has "dns pid 缺失/非法" "缺 dns pid 提示"
case " $(cat "$FAKE_IPT_LOG") " in *" -I "*|*" -D "*) t_bad "缺 dns pid 不得注入" ;; *) t_ok "缺 dns pid 无 -I/-D" ;; esac

new_case pf_dns_probe_fail
printf '{"v":1,"ts":1000,"dns_probe":"fail","dns_failover":"1","fail_open":"0","dns_up":"1","vpn":"up"}\n' > "$FAKE_NET_JSON"
run_drill
t_eq "$RC" "2" "dns_probe=fail → 退出 2"
out_has "net.json dns_probe=fail（期望 ok" "dns_probe!=ok 提示"
out_has "net.json dns_failover=1（期望 0" "dns_failover!=0 提示"

new_case pf_fail_open
printf '{"v":1,"ts":1000,"dns_probe":"ok","dns_failover":"0","fail_open":"1","dns_up":"1","vpn":"up"}\n' > "$FAKE_NET_JSON"
run_drill
t_eq "$RC" "2" "fail_open=1 → 退出 2"
out_has "net.json fail_open=1（期望 0" "fail_open!=0 提示"

new_case pf_audit_drift
FAKE_AUDIT_MODE=drift
run_drill
t_eq "$RC" "2" "预检 audit 漂移 → 退出 2"
out_has "netctl audit 未通过" "audit 漂移提示"
out_has "2 drift group(s)" "打印 audit 最后一行"

new_case pf_force_fb_active
printf '1100\n' > "$C/ah_net/dns.force_fb"
run_drill
t_eq "$RC" "2" "dns.force_fb 未过期 → 退出 2"
out_has "未过期（上游 fallback 中，剩 100s" "force_fb 剩余时间提示"

new_case pf_watch_recent
printf '998\n' > "$C/ah_net/dns.watch_restart"
run_drill
t_eq "$RC" "2" "看门狗 <4s 内刚重启 → 退出 2"
out_has "now-watch_restart=2s < 4s" "看门狗窗口提示"

new_case pf_proxy_start_recent
printf '{"v":1,"ts":995,"event":"dns_proxy_start","detail":"pid=1234"}\n' >> "$FAKE_EVENTS_FILE"
run_drill
t_eq "$RC" "2" "最近 10s 内有 dns_proxy_start → 退出 2"
out_has "最近 10s 内刚有 dns_proxy_start（age=5s" "最近 proxy_start 宽限期提示"

new_case pf_claim_recent
printf '999\n' > "$C/ah_net/dns.restart_req"
run_drill
t_eq "$RC" "2" "3s 内已有 restart claim → 退出 2"
out_has "3s 内已有重启请求" "claim 窗口提示"

new_case pf_existing_comment
printf -- '-A OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP\n' >> "$FAKE_IPT_STATE"
run_drill --run
t_eq "$RC" "2" "已有同 comment 规则 → --run 退出 2（拒绝注入）"
out_has "已有同 comment=ah-drill-probe-fail 的 OUTPUT 规则（1 条）" "同 comment 拒绝提示"
out_has "iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP" "拒绝时给出精确删除命令"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "0" "同 comment 存在时没有再次 -I"
t_eq "$(cat "$FAKE_IPT_STATE")" "-A OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP" "拒绝时不改动已有规则"
[ -d "$C/ah_probe_fail_drill.lock.d" ]; t_nonzero $? "--run 预检失败释放锁目录"

new_case pf_foreign_drop
printf -- '-A OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment some-other-drill -j DROP\n' >> "$FAKE_IPT_STATE"
run_drill --run
t_eq "$RC" "2" "已有其它 comment 的 lo→5353 DROP → 退出 2"
out_has "已有丢 lo→5353 的 OUTPUT DROP 规则（1 条" "其它 lo→5353 DROP 拒绝提示"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "0" "其它 DROP 存在时不注入"

new_case pf_events_missing
run_drill --events "$C/no-such-events.jsonl"
t_eq "$RC" "2" "显式 --events 不存在 → 退出 2"
out_has "--events 文件不存在或不可读" "--events 缺失提示"

new_case pf_run_audit_drift
FAKE_AUDIT_MODE=drift
run_drill --run
t_eq "$RC" "2" "--run 预检 audit 漂移 → 退出 2"
out_has "拒绝注入" "预检失败声明拒绝注入"
out_lacks "已注入:" "audit 漂移时不注入"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "0" "audit 漂移时无 -I"
[ -d "$C/ah_probe_fail_drill.lock.d" ]; t_nonzero $? "audit 漂移退出后释放锁"

new_case pf_lock_busy
mkdir "$C/ah_probe_fail_drill.lock.d"
printf '%s\n' "$$" > "$C/ah_probe_fail_drill.lock.d/pid"
run_drill --run
t_eq "$RC" "2" "锁被占用 → --run 退出 2"
out_has "另一个 probe-fail drill 正在运行" "锁占用提示"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "0" "锁占用时无 -I"
rm -rf "$C/ah_probe_fail_drill.lock.d"

# ===========================================================================
echo "== 4. 参数校验（退出码 2；不进入 preflight）=="
new_case args_case
run_drill --help
t_eq "$RC" "0" "--help 退出 0"
out_has "--run" "--help 列出 --run"
out_has "--seconds N" "--help 列出 --seconds"
out_has "--comment NAME" "--help 列出 --comment"
out_has "--events FILE" "--help 列出 --events"
out_has "--expect MODE" "--help 列出 --expect"
out_has "context | restart | fallback | all" "--help 列出 expect 取值"
out_has "退出码：0=期望满足且清理成功" "--help 列退出码"
t_eq "$(wc -l < "$FAKE_IPT_LOG" | tr -d ' ')" "0" "--help 不调用 iptables"

for _bad in "--seconds 2" "--seconds 61" "--seconds abc" "--seconds 018" "--seconds" \
            "--expect bogus" "--comment a b" "--comment" "--comment=" "--events" \
            "--bogus" "--keep-rule" "extra-positional"; do
  # shellcheck disable=SC2086
  run_drill $_bad
  t_eq "$RC" "2" "非法参数 [$_bad] → 退出 2"
done
out_has "参数错误" "非法参数打印参数错误"
out_has "用 --help 查看用法" "非法参数提示 --help"
t_eq "$(wc -l < "$FAKE_IPT_LOG" | tr -d ' ')" "0" "参数错误全部在 preflight 前退出（无 iptables 调用）"

# ===========================================================================
echo "== 5. --run 成功路径（fake 时钟/事件时间线）=="

# ---- 5.1 context（短 drill，提前解除）----
new_case run_context
timeline_context
run_drill --run --seconds 3 --expect context
t_eq "$RC" "0" "context 短 drill → 退出 0"
out_has "预检结果: PASS" "run 预检 PASS"
out_has "已注入: iptables $ADD_SPEC" "打印已注入的精确 spec"
out_has "持有 1s（上限 3s；期望事件已达成 → 提前解除）" "context 首败后提前解除（fake dt=1）"
out_has "规则已删除（精确 -D，-w 5）：同 comment OUTPUT 规则数 0" "清理后规则数 0"
out_has "probe-fail-drill summary: result=0 fail=1 context=1 restart=0 fallback=0 recovery=1 hint=1 recvq=0 ctx_pid=$$" "摘要：fail/context/restart/fallback/recovery/recvq/ctx_pid"
out_has "pid=$$->$NEW_PID" "摘要：dns pid before→after"
out_has "expect=context expect_ok=1 pid_ok=1 recovery_ok=1" "摘要：expect=context 命中"
out_has "rule_cleanup=ok rule_count=0 audit=in_sync" "摘要：rule_cleanup/rule_count/audit"
out_has "state=S" "摘要解析 context state=S"
out_has "wchan=do_sys_poll" "摘要解析 context wchan=do_sys_poll"
out_has "recvq=0 (min=0 max=0)" "摘要解析 recvq=0（Recv-Q=0 样本）"
out_has "early_release=yes" "摘要标记 early_release=yes"
out_has "ctx: recvq=0" "ctx 行显示 recvq=0"
out_has "dns pid: before=$$ after=$NEW_PID changed=yes" "pid 前后变化"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "context 成功路径：规则回到 0"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "1" "context 成功路径：恰好 1 次 -I"
t_eq "$(ipt_count_exact "$DEL_SPEC")" "1" "context 成功路径：恰好 1 次精确 -D"
assert_safe_iptables "context"

# ---- 5.2 restart ----
new_case run_restart
timeline_restart
run_drill --run --seconds 5 --expect restart
t_eq "$RC" "0" "restart drill → 退出 0"
out_has "持有 2s（上限 5s；期望事件已达成 → 提前解除）" "restart 于 dt=2 提前解除"
out_has "probe-fail-drill summary: result=0 fail=1 context=1 restart=1 fallback=0 recovery=1 hint=1" "restart 摘要：restart=1 fallback=0"
out_has "expect=restart expect_ok=1 pid_ok=1 recovery_ok=1" "restart 摘要：pid_ok=1"
out_has "rule_cleanup=ok rule_count=0 audit=in_sync" "restart 摘要：清理/审计"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "restart 成功路径：规则回到 0"
assert_safe_iptables "restart"

# ---- 5.3 fallback ----
new_case run_fallback
timeline_fallback
run_drill --run --seconds 5 --expect fallback
t_eq "$RC" "0" "fallback drill → 退出 0"
out_has "持有 3s（上限 5s；期望事件已达成 → 提前解除）" "fallback 于 dt=3 提前解除"
out_has "probe-fail-drill summary: result=0 fail=1 context=1 restart=1 fallback=1 recovery=1 hint=1" "fallback 摘要：fallback=1"
out_has "expect=fallback expect_ok=1 pid_ok=1 recovery_ok=1" "fallback 摘要：expect=fallback 命中"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "fallback 成功路径：规则回到 0"
assert_safe_iptables "fallback"

# ---- 5.4 默认 expect=all ----
new_case run_all_default
timeline_fallback
run_drill --run --seconds 6
t_eq "$RC" "0" "默认 expect=all → 退出 0"
out_has "expect=all" "摘要默认 expect=all"
out_has "probe-fail-drill summary: result=0 fail=1 context=1 restart=1 fallback=1 recovery=1" "all 摘要：x1 context / x2 restart / x3 fallback / 恢复"
out_has "expect=all expect_ok=1 pid_ok=1 recovery_ok=1" "all 摘要：expect_ok/pid_ok/recovery_ok"
out_has "rule_cleanup=ok rule_count=0 audit=in_sync" "all 摘要：清理/审计"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "all 成功路径：规则回到 0"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "1" "all 成功路径：恰好 1 次 -I"
t_eq "$(ipt_count_exact "$DEL_SPEC")" "1" "all 成功路径：恰好 1 次精确 -D"
assert_safe_iptables "all"

# ---- 5.5 --events 指定 + 自定义 comment（精确 spec 跟随 comment）----
new_case run_custom
EV_CUSTOM="$C/custom-events.jsonl"; : > "$EV_CUSTOM"
FAKE_EVENTS_FILE=$EV_CUSTOM
export FAKE_EVENTS_FILE
timeline_context
add_event 2 dns_probe_restart one.one.one.one
run_drill --run --seconds 4 --expect restart --events "$EV_CUSTOM" --comment ah-drill-x
t_eq "$RC" "0" "自定义 --comment/--events → 退出 0"
out_has "events: $EV_CUSTOM（--events 指定）" "自定义 events 生效"
out_has "comment=ah-drill-x" "摘要显示自定义 comment"
ADD_X='-w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-x -j DROP'
DEL_X='-w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-x -j DROP'
out_has "已注入: iptables $ADD_X" "自定义 comment 的精确注入 spec"
t_eq "$(ipt_count_exact "$ADD_X")" "1" "自定义 comment：-I 精确"
t_eq "$(ipt_count_exact "$DEL_X")" "1" "自定义 comment：-D 精确"
t_eq "$(awk -v a="$ADD_X" -v d="$DEL_X" '$0 != a && $0 != d && $0 != "-w 5 -S OUTPUT" && $0 != "-w 5 -S" { n++ } END { print n + 0 }' "$FAKE_IPT_LOG")" "0" "自定义 comment：调用集合仍受限"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "自定义 comment：规则回到 0"

# ===========================================================================
echo "== 6. 期望/恢复/审计/清理 失败路径与退出码 =="

# ---- 6.1 期望未满足（只有 context，但 expect=restart）----
new_case fail_expect
timeline_context
run_drill --run --seconds 3 --expect restart
t_eq "$RC" "1" "只有 context 却 expect=restart → 退出 1"
out_has "持有 3s（上限 3s；到达上限）" "未达成时持有到 --seconds"
out_has "probe-fail-drill summary: result=1 fail=1 context=1 restart=0 fallback=0 recovery=1" "摘要：restart=0 / recovery=1 / result=1"
out_has "expect=restart expect_ok=0 pid_ok=1 recovery_ok=1" "摘要：expect_ok=0"
out_has "rule_cleanup=ok rule_count=0 audit=in_sync" "期望失败仍完成清理与审计"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "期望未满足：规则仍被清理（0 条）"
assert_safe_iptables "expect-unmet"

# ---- 6.2 完全无事件（超时 + 恢复超时）----
new_case fail_timeout
FAKE_RECOVER=0
run_drill --run --seconds 3 --expect context
t_eq "$RC" "1" "无事件/无恢复 → 退出 1"
out_has "持有 3s（上限 3s；到达上限）" "无事件持有到上限"
out_has "恢复: 未达成（等 3s" "恢复超时（RECOVER_TIMEOUT=3）"
out_has "probe-fail-drill summary: result=1 fail=0 context=0 restart=0 fallback=0 recovery=0" "摘要：全部 0，recovery=0，result=1"
out_has "expect=context expect_ok=0 pid_ok=1 recovery_ok=0" "摘要：expect_ok=0 recovery_ok=0"
out_has "rule_cleanup=ok rule_count=0 audit=in_sync" "超时路径仍清理规则/审计通过"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "超时路径：规则回到 0"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "1" "超时路径：只注入一次"
t_eq "$(ipt_count_exact "$DEL_SPEC")" "1" "超时路径：只删除一次"

# ---- 6.3 期望命中但恢复超时 ----
new_case fail_recovery
FAKE_RECOVER=0
timeline_context
run_drill --run --seconds 3 --expect context
t_eq "$RC" "1" "期望命中但恢复超时 → 退出 1"
out_has "probe-fail-drill summary: result=1 fail=1 context=1 restart=0 fallback=0 recovery=0" "摘要：期望命中但 recovery=0"
out_has "expect=context expect_ok=1 pid_ok=1 recovery_ok=0" "摘要：expect_ok=1 recovery_ok=0"
out_has "恢复: 未达成（等 3s" "恢复超时等待 3s"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "恢复超时：规则仍被清理"

# ---- 6.4 恢复后 audit 漂移 ----
new_case fail_audit_after
FAKE_AUDIT_MODE=drift_after_first
timeline_context
run_drill --run --seconds 3 --expect context
t_eq "$RC" "1" "恢复后 audit 漂移 → 退出 1"
out_has "probe-fail-drill summary: result=1 fail=1 context=1 restart=0 fallback=0 recovery=1" "摘要：recovery=1 但 audit 失败"
out_has "expect=context expect_ok=1 pid_ok=1 recovery_ok=1" "摘要：expect/recovery 均 1"
out_has "rule_cleanup=ok rule_count=0 audit=fail" "摘要：audit=fail"
out_has "audit: fail" "打印 audit 失败"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "audit 失败路径：规则仍被清理"

# ---- 6.5 清理失败 → 退出 3 + 紧急人工命令 ----
new_case fail_cleanup
FAKE_DEL_FAIL=1
FAKE_RECOVER=0
timeline_context
# 1.98：detached 兜底 deadline=seconds+2；用 --seconds 8（deadline 10s）让主流程的 5 次清理重试
# 先完成，避免 Windows 慢速 fake iptables 下 detached worker 抢先删除造成计数竞态（5+2=7）。
run_drill --run --seconds 8 --expect context
t_eq "$RC" "3" "精确删除失败 → 退出 3（清理失败）"
out_has "清理失败" "清理失败提示"
out_has "probe-fail-drill summary: result=3" "摘要 result=3"
out_has "rule_cleanup=failed rule_count=1" "摘要：rule_cleanup=failed rule_count=1"
out_has "立即人工执行（精确 spec；不要按链清空）" "紧急人工命令提示"
out_has "iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP" "紧急命令是精确 -D"
t_eq "$(wc -l < "$FAKE_IPT_STATE" | tr -d ' ')" "1" "清理失败时规则确实仍在（fake 强制失败）"
t_eq "$(awk -v s="$DEL_SPEC" '$0 == s { n++ } END { print n + 0 }' "$FAKE_IPT_LOG")" "5" "清理失败前按精确 spec 重试 5 次"
# 主流程清理失败时，detached worker 不应被停掉：等它到点再试一次（同一精确 spec，仍失败），
# 既验证“双保险”会继续尝试，也保证测试结束时没有遗留后台进程。
wait_log_has "规则仍存在 count=1" "$C/ah_probe_fail_drill_cleanup.log" 200
CL=$(cat "$C/ah_probe_fail_drill_cleanup.log" 2>/dev/null || :)
t_contains "cleanup-worker: deadline reached" "$CL" "清理失败后 detached worker 仍到点重试"
t_contains "cleanup-worker: delete attempt 1 rc=1" "$CL" "detached worker 使用同一精确 -D（失败）"
t_contains "cleanup-worker: 规则仍存在 count=1" "$CL" "detached worker 也报告规则仍存在"
t_eq "$(wc -l < "$FAKE_IPT_STATE" | tr -d ' ')" "1" "worker 重试失败后规则仍为 1（等待人工）"

# ===========================================================================
echo "== 7. trap / detached 双保险清理（真实 sleep）=="

# ---- 7.1 TERM → EXIT trap 清理 ----
new_case trap_term
use_real_path
timeline_context
"$SH_BIN" "$DRILL" --run --seconds 10 --expect context > "$OUT" 2>&1 &
bg=$!
wait_injected_armed 200
t_eq "$(wc -l < "$FAKE_IPT_STATE" | tr -d ' ')" "1" "TERM 用例：后台 --run 已注入 1 条规则"
t_contains "cleanup-worker: armed delay=12s" "$(cat "$C/ah_probe_fail_drill_cleanup.log" 2>/dev/null || :)" "TERM 用例：detached worker 已武装（delay=10+2）"
kill -TERM "$bg" 2>/dev/null
wait "$bg"; trc=$?
t_eq "$trc" "143" "TERM 中断 → 退出码 143（清理成功后）"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "TERM trap 精确删除规则（规则数 0）"
out_has "rule_cleanup=ok rule_count=0" "TERM 摘要：rule_cleanup=ok rule_count=0"
out_has "probe-fail-drill summary: result=143" "TERM 摘要 result=143"
t_eq "$(ipt_count_exact "$ADD_SPEC")" "1" "TERM 用例：只注入 1 次"
t_eq "$(ipt_count_exact "$DEL_SPEC")" "1" "TERM 用例：trap 精确删除 1 次"

# ---- 7.2 kill -9 → detached sleep+delete 兜底 ----
new_case trap_kill9
use_real_path
timeline_context
"$SH_BIN" "$DRILL" --run --seconds 3 --expect context > "$OUT" 2>&1 &
bg=$!
wait_injected_armed 200
t_eq "$(wc -l < "$FAKE_IPT_STATE" | tr -d ' ')" "1" "KILL 用例：后台 --run 已注入 1 条规则"
kill -KILL "$bg" 2>/dev/null
wait "$bg" 2>/dev/null || :
t_eq "$(wc -l < "$FAKE_IPT_STATE" | tr -d ' ')" "1" "KILL 后瞬间规则仍在（trap 没机会运行）"
i=0
while [ -s "$FAKE_IPT_STATE" ] && [ "$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=$((i + 1)); done
t_eq "$(cat "$FAKE_IPT_STATE")" "" "kill -9 后 detached sleep+delete 仍把规则删到 0"
wait_log_has "rule count 0 (clean)" "$C/ah_probe_fail_drill_cleanup.log" 100
CL=$(cat "$C/ah_probe_fail_drill_cleanup.log" 2>/dev/null || :)
t_contains "cleanup-worker: armed delay=5s comment=ah-drill-probe-fail" "$CL" "worker 已武装（delay=seconds+2=5s）"
t_contains "cleanup-worker: deadline reached -> exact delete" "$CL" "worker 到点执行删除"
t_contains "cleanup-worker: rule count 0 (clean)" "$CL" "worker 确认规则数 0"
t_eq "$(ipt_count_exact "$DEL_SPEC")" "1" "kill -9 兜底也是精确 -D（-w 5、同 spec）"
assert_safe_iptables "kill-9"

# 7.3 kill -9 留下 stale lock → 下一次 --run 自动清 stale lock 并成功
printf '%s\n' "$$" > "$FAKE_DNS_PIDF"
printf '{"v":1,"ts":1000,"dns_probe":"ok","dns_failover":"0","fail_open":"0","dns_up":"1","vpn":"up"}\n' > "$FAKE_NET_JSON"
: > "$FAKE_EVENTS_FILE"
: > "$FAKE_TIMELINE"
use_fake_path
printf '1000\n' > "$FAKE_CLOCK_FILE"
rm -f "$FAKE_INJECT_CLOCK"
timeline_context
[ -d "$C/ah_probe_fail_drill.lock.d" ]; t_zero $? "kill -9 后 lock 目录仍残留（预期）"
run_drill --run --seconds 3 --expect context
t_eq "$RC" "0" "stale lock 被自动清理，下一次 --run 成功"
t_eq "$(cat "$FAKE_IPT_STATE")" "" "stale-lock 重跑后规则回到 0"
[ -d "$C/ah_probe_fail_drill.lock.d" ]; t_nonzero $? "成功退出后 lock 目录已释放"

echo
t_summary
