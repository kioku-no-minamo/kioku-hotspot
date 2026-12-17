#!/system/bin/sh
# tests/test_cpuwatch.sh —— tools/cpuwatch.sh 离线测试（伪 /proc 根 + 环境覆盖）
#   覆盖：持续高 CPU 判定（连续 N 次、回差、启动 grace、采样间隔跳变重置）、
#         身份分类 / 动作 / 冷却时间、冷却门（不重复动作）、CLI classify/decide。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_cpuwatch.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

CPUWATCH="$ROOT/tools/cpuwatch.sh"
export CPUWATCH_PROC="$WORK/proc"
export CPUWATCH_UPTIME_FILE="$WORK/uptime"
export CPUWATCH_TMP="$WORK/cw"
export CPUWATCH_HZ=100
export CPU_HIGH_PCT=70
export CPU_LOW_PCT=50
export CPU_SAMPLE_IV=2
export CPU_SAMPLES=5
export CPU_GRACE=20

# 写一个 Linux 形状的 /proc/<pid>/stat：括号后的第 14/15/20 个字段是
# utime/stime/starttime（awk 在 ")" 之后从 1 开始数）。其余字段填占位值。
set_stat() { # pid comm state ppid starttime utime stime
  mkdir -p "$CPUWATCH_PROC/$1"
  printf '%s (%s) %s %s 1 1 0 -1 4194560 0 0 0 0 %s %s 0 0 20 0 1 0 %s 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' \
    "$1" "$2" "$3" "$4" "$6" "$7" "$5" > "$CPUWATCH_PROC/$1/stat"
}
uptime_set() { printf '%s.00 0.00\n' "$1" > "$CPUWATCH_UPTIME_FILE"; }
reset_scene() {
  rm -rf "$CPUWATCH_PROC" "$CPUWATCH_TMP.prev" "$CPUWATCH_TMP.cand"
  mkdir -p "$CPUWATCH_PROC"
}
sample() { sh "$CPUWATCH" once 2>/dev/null; }

# ---------- 1. 持续 5 次 ≥70% 才出候选（第 5 次才出，之前为空） ----------
reset_scene
set_stat 1234 dnsmasq R 1 100 1000 0
uptime_set 100
OUT=$(sample)
t_eq "$OUT" "" "首个样本只建立基线（无候选）"
i=1
while [ "$i" -le 5 ]; do
  uptime_set $((100 + i * 2))
  set_stat 1234 dnsmasq R 1 100 $((1000 + i * 200)) 0
  OUT=$(sample)
  if [ "$i" -lt 5 ]; then
    t_eq "$OUT" "" "高 CPU 第 $i 次（阈值 5）尚未触发"
  else
    t_contains "1234 100 5 100" "$OUT" "连续第 5 次高 CPU 触发候选（pct=100 streak=5）"
  fi
  i=$((i + 1))
done
# 回落到阈值以下（0% < low 50）→ streak 清零，重新计数
uptime_set 112
set_stat 1234 dnsmasq R 1 100 2000 0
OUT=$(sample)
t_eq "$OUT" "" "CPU 回落后不触发"
uptime_set 114
set_stat 1234 dnsmasq R 1 100 2200 0
OUT=$(sample)
t_eq "$OUT" "" "回落一次后重新累计（1/5 不触发）"

# ---------- 2. 回差：在 low..high 之间不累加也不清零 ----------
reset_scene
set_stat 2000 worker R 1 100 1000 0
uptime_set 100
sample >/dev/null
i=1
while [ "$i" -le 3 ]; do
  uptime_set $((100 + i * 2))
  set_stat 2000 worker R 1 100 $((1000 + i * 200)) 0
  sample >/dev/null
  i=$((i + 1))
done
uptime_set 108
set_stat 2000 worker R 1 100 1710 0       # +110 ticks / 2s / 100Hz = 55%
OUT=$(sample)
t_eq "$OUT" "" "中段 55% 不直接触发"
uptime_set 110
set_stat 2000 worker R 1 100 1910 0       # 再 +200 → 满阈值，streak 应为 4
OUT=$(sample)
t_eq "$OUT" "" "中段不打断回差（streak=4 仍不触发）"
uptime_set 112
set_stat 2000 worker R 1 100 2110 0       # streak=5 → 候选
OUT=$(sample)
t_contains "2000 100 5 100" "$OUT" "回差不打断计数：第 5 次高样本触发（streak=5）"
# 跌破 low → 清零
uptime_set 114
set_stat 2000 worker R 1 100 2160 0       # +50 ticks → 25%
OUT=$(sample)
t_eq "$OUT" "" "跌破 low 后清零"
i=1
while [ "$i" -le 4 ]; do
  uptime_set $((114 + i * 2))
  set_stat 2000 worker R 1 100 $((2160 + i * 200)) 0
  OUT=$(sample)
  t_eq "$OUT" "" "清零后第 $i 次高样本（<5）不触发"
  i=$((i + 1))
done
uptime_set 124
set_stat 2000 worker R 1 100 3360 0
OUT=$(sample)
t_contains "2000 200 5 100" "$OUT" "清零后重新凑满 5 次才触发"

# ---------- 3. 启动 grace=20s：新进程不参与判定 ----------
reset_scene
# t=100 时进程只启动了 5s（starttime=9500 ticks=95s）
set_stat 3000 dnsmasq R 1 9500 1000 0
uptime_set 100
sample >/dev/null
i=1
while [ "$i" -le 5 ]; do
  uptime_set $((100 + i * 2))               # 到 t=110，age=15s < 20
  set_stat 3000 dnsmasq R 1 9500 $((1000 + i * 200)) 0
  OUT=$(sample)
  t_eq "$OUT" "" "grace 内（第 $i 次高样本）不触发"
  i=$((i + 1))
done
# t=116 时 age=21 >= 20 → 从 0 开始重新累计；到 t=122 只到 streak=4，不触发
i=1
while [ "$i" -le 6 ]; do
  t=$((110 + i * 2))
  uptime_set "$t"
  set_stat 3000 dnsmasq R 1 9500 $((2000 + i * 200)) 0
  OUT=$(sample)
  t_eq "$OUT" "" "grace 结束后第 $i 次（<5）不触发"
  i=$((i + 1))
done
uptime_set 124
set_stat 3000 dnsmasq R 1 9500 3400 0
OUT=$(sample)
t_contains "3000 100 5 9500" "$OUT" "grace 结束后凑满 5 次才触发"

# ---------- 4. 采样间隔 > 3×interval：重置基线，不可用长间隔算假高 CPU ----------
reset_scene
set_stat 4000 worker R 1 100 1000 0
uptime_set 100
sample >/dev/null
i=1
while [ "$i" -le 4 ]; do
  uptime_set $((100 + i * 2))
  set_stat 4000 worker R 1 100 $((1000 + i * 200)) 0
  OUT=$(sample)
  t_eq "$OUT" "" "跳变前第 $i 次高样本（<5）不触发"
  i=$((i + 1))
done
uptime_set 130
set_stat 4000 worker R 1 100 6000 0           # dt=22s > 3*2
OUT=$(sample)
t_eq "$OUT" "" "间隔过大（设备睡眠）的样本不触发并重置"
i=1
while [ "$i" -le 4 ]; do
  uptime_set $((130 + i * 2))
  set_stat 4000 worker R 1 100 $((6000 + i * 200)) 0
  OUT=$(sample)
  t_eq "$OUT" "" "重置后第 $i 次高样本（<5）不触发"
  i=$((i + 1))
done
uptime_set 140
set_stat 4000 worker R 1 100 7000 0
OUT=$(sample)
t_contains "4000 100 5 100" "$OUT" "重置后重新凑满 5 次才触发"

# ---------- 5. 分类（comm / cmdline / ppid comm / 模块父链 / DIY）----------
CLASSIFY="sh $CPUWATCH classify"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --port=5353 --listen-address=192.168.1.1' init 0 0)" "dns5353" "5353 dnsmasq 归 dns5353"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --port=5354 --listen-address=192.168.1.1' init 0 0)" "dns5354" "5354 dnsmasq 归 dns5354"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --interface=wlan2' netd 0 0)" "dns_tether" "netd 子进程 dnsmasq 归 dns_tether"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --listen-mark 0xf0063 --user dns_tether' 'Binder:netd' 0 0)" "dns_tether" "实机形状：父 comm=Binder:netd 的 tether dnsmasq → dns_tether"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --user dns_tether' init 0 0)" "dns_tether" "--user dns_tether 兜底识别（父进程 comm 非 netd）"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --interface=wlan2' init 0 0)" "unknown" "非 netd 父进程的 dnsmasq 只算 unknown"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --interface=wlan2' netd 0 1)" "unknown" "DIY 状态存在时不算 dns_tether"
t_eq "$($CLASSIFY dnsmasq '/system/bin/dnsmasq --keep-in-foreground --interface=ap0' netd 0 0)" "unknown" "DIY 的 --interface=ap0 不算 dns_tether"
t_eq "$($CLASSIFY tr 'tr \0  ' sh 1 0)" "tr" "模块父链下的 tr 归 tr"
t_eq "$($CLASSIFY tr 'tr \0  ' sh 0 0)" "unknown" "非模块父链的 tr 只算 unknown"
t_eq "$($CLASSIFY sh 'sh /data/adb/modules/auto_hotspot/tools/restart.sh' init 0 0)" "module_shell" "模块路径 shell 归 module_shell"
t_eq "$($CLASSIFY sh 'sh /data/adb/modules/auto_hotspot/tools/supervisor.sh __run' init 0 0)" "protected" "supervisor 自身是 protected"
t_eq "$($CLASSIFY sh 'sh /data/adb/modules/auto_hotspot/tools/cpuwatch.sh run' init 0 0)" "protected" "cpuwatch 自身是 protected"
t_eq "$($CLASSIFY sh '/system/bin/sh -c echo hi' init 0 0)" "unknown" "无关 shell 归 unknown"
for c in iptables-restore ip6tables-restore iptables ip6tables netd init zygote64 sshd surfaceflinger system_server networkstack; do
  t_eq "$($CLASSIFY "$c" "$c" init 0 0)" "protected" "保护名单：$c → protected（绝不发信号）"
done
t_eq "$($CLASSIFY foo 'foo' init 0 0)" "unknown" "未知进程只记日志"

# ---------- 6. 动作 / 冷却时间 ----------
OUT=$(sh "$CPUWATCH" decide dns5353)
t_contains "action=netmon_restart" "$OUT" "dns5353 动作是请求 netmon 重启"
t_contains "cooldown=300" "$OUT" "dns5353 默认冷却 300s（≥180）"
OUT=$(CPU_COOLDOWN=60 sh "$CPUWATCH" decide dns5353)
t_contains "cooldown=180" "$OUT" "CPU_COOLDOWN 小于 180 时 dns 类仍至少 180s"
OUT=$(sh "$CPUWATCH" decide dns_tether)
t_contains "action=tether_stop" "$OUT" "dns_tether 动作是 dhcpdns ensure 停掉（1.80 退役旧 tether 重建）"
t_contains "cooldown=900" "$OUT" "dns_tether 默认冷却 900s"
# 1.80：旧 tether.sh stop/start 路径必须已退役；自旋 → dhcpdns ensure（先写 DHCP DNS 再停）
CPUW_SRC=$(cat "$CPUWATCH")
t_contains 'dhcpdns.sh" ensure' "$CPUW_SRC" "act_dns_tether 调 dhcpdns ensure"
t_not_contains '/data/local/tmp/tether.sh stop' "$CPUW_SRC" "不再调用 tether.sh stop（不掉 AP）"
t_not_contains 'tether_record_attempt' "$CPUW_SRC" "旧 tether 重建计数/锁已移除"
t_contains 'action=tether_stop' "$CPUW_SRC" "cpu_recover_start 事件 action=tether_stop"
t_contains 'no tether restart' "$CPUW_SRC" "日志明确不再 tether 重启"
t_contains 'ah_dhcpdns.native' "$CPUW_SRC" "1.83：native DNS 模式（ah_dhcpdns.native）下不杀系统 tether"
t_contains 'reason=native_mode' "$CPUW_SRC" "1.83：native 模式跳过事件"
OUT=$(CPU_COOLDOWN=1200 sh "$CPUWATCH" decide dns_tether)
t_contains "cooldown=1200" "$OUT" "CPU_COOLDOWN 更大时 dns_tether 用更大的值"
OUT=$(sh "$CPUWATCH" decide dns5354)
t_contains "action=stabilityd_cell_restart" "$OUT" "dns5354 动作是请求 stabilityd 重启"
t_contains "cooldown=300" "$OUT" "dns5354 默认冷却 300s（≥180）"
OUT=$(sh "$CPUWATCH" decide unknown)
t_contains "action=log_only" "$OUT" "unknown 只记日志"
OUT=$(sh "$CPUWATCH" decide protected)
t_contains "action=log_only" "$OUT" "protected 只记日志"
OUT=$(sh "$CPUWATCH" decide tr)
t_contains "action=kill_tr" "$OUT" "tr 动作为只杀该 tr"
OUT=$(sh "$CPUWATCH" decide module_shell)
t_contains "action=module_shell_action" "$OUT" "module_shell 归 supervisor/孤儿分支"

# ---------- 7. 冷却门：冷却内不重复动作，冷却过后才允许 ----------
export CPUWATCH_STATE_DIR="$WORK/coolstate"
C="sh $CPUWATCH cool"
[ ! -d "$CPUWATCH_STATE_DIR" ] && t_ok "冷却状态目录初始不存在（无候选不写 /data）"
OUT=$($C key1 300 1000); RC=$?
t_eq "$OUT" "allow" "冷却门：首次允许"
t_zero "$RC" "首次允许退出码 0"
OUT=$($C key1 300 1200); RC=$?
t_eq "$OUT" "block" "冷却 300s：+200s 被拦"
t_nonzero "$RC" "被拦退出码非 0"
OUT=$($C key1 300 1299); RC=$?
t_eq "$OUT" "block" "冷却 300s：+299s 仍被拦"
OUT=$($C key1 300 1300); RC=$?
t_eq "$OUT" "allow" "冷却 300s：满 300s 重新允许（不永久锁死）"
OUT=$($C key2 300 1001); RC=$?
t_eq "$OUT" "allow" "不同 key 的冷却互不影响"
OUT=$(CPU_COOLDOWN=5 $C key3 5 100); RC=$?
t_eq "$OUT" "allow" "冷却值来自调用参数（可配置）"
OUT=$($C key3 5 104); RC=$?
t_eq "$OUT" "block" "未到冷却值被拦"
OUT=$($C key3 5 105); RC=$?
t_eq "$OUT" "allow" "到点允许"

# ---------- 8. dns5354 处置路径：stabilityd 请求优先；仅旧版无处理器才 kill 回退 ----------
ACT_NET="$WORK/act_net"
ACT_PROC="$WORK/act_proc"
ACT_STATE="$WORK/act_state"
ACT_LOG="$WORK/act.log"
export CPUWATCH_PROC="$ACT_PROC"
export CPUWATCH_STATE_DIR="$WORK/act_cool"
export CPUWATCH_LOG="$ACT_LOG"
export AH_STATE_DIR="$ACT_STATE"
export CPUWATCH_HZ=100

cat > "$WORK/stab_handler.sh" <<'EOF'
#!/system/bin/sh
# 形状同 tools/stabilityd.sh：有 cell_cpu_request() 处理器 + 请求文件路径
CELL_CPU_REQ="$NETMON_DIR/dns-cell.cpu-restart"
cell_cpu_request() {
  : consumed
}
EOF
cat > "$WORK/stab_legacy.sh" <<'EOF'
#!/system/bin/sh
# 旧版 stabilityd：注释里有 cpu-restart / dns-cell.cpu-restart 字样，但没有 cell_cpu_request() 处理器。
# 旧 cpuwatch 的 grep -q 'cpu-restart' 会被这种注释误判成“支持请求”。
EOF

act_seed() { # $1=pidfile内容 $2=candidate pid $3=starttime $4=cmdline
  rm -rf "$ACT_PROC" "$ACT_NET" "$ACT_STATE" "$WORK/act_cool" "$ACT_LOG"
  mkdir -p "$ACT_PROC" "$ACT_NET" "$ACT_STATE"
  : > "$ACT_LOG"
  [ -n "${1:-}" ] && printf '%s\n' "$1" > "$ACT_NET/dns-cell.pid"
  set_stat "$2" dnsmasq R 1 "$3" 1000 0
  printf '%s\n' "$4" > "$ACT_PROC/$2/cmdline"
}
act_events() { cat "$ACT_STATE"/events-*.jsonl 2>/dev/null; }
run_act() { # $1=pid $2=start $3=cmdline $4=stabilityd 文件
  CPUWATCH_STABILITYD="$4" CPUWATCH_NET_DIR="$ACT_NET" sh "$CPUWATCH" act-dns5354 "$1" "$2" "$3" 2>&1
}
CMDLINE_5354='dnsmasq --no-daemon --port=5354 --listen-address=192.168.1.1'

# a) 真 stabilityd 带 handler → 写原子请求文件，不杀进程
sleep 30 &
VICTIM=$!
act_seed "$VICTIM" "$VICTIM" 100 "$CMDLINE_5354"
OUT=$(CPUWATCH_NET_DIR="$ACT_NET" sh "$CPUWATCH" act-dns5354 "$VICTIM" 100 "$CMDLINE_5354" 2>&1); RC=$?
t_zero "$RC" "dns5354 请求路径：真 stabilityd（有 cell_cpu_request）退出码 0"
t_eq "$(cat "$ACT_NET/dns-cell.cpu-restart" 2>/dev/null)" "$VICTIM" "dns5354 请求路径：写请求文件（内容=候选 pid）"
if [ -z "$(ls "$ACT_NET"/dns-cell.cpu-restart.* 2>/dev/null)" ]; then
  t_ok "dns5354 请求路径：原子写后无临时文件残留"
else
  t_bad "dns5354 请求路径：残留请求临时文件"
fi
if kill -0 "$VICTIM" 2>/dev/null; then
  t_ok "dns5354 请求路径：请求优先，不 kill 5354 进程"
else
  t_bad "dns5354 请求路径：不应 kill 5354 进程"
fi
kill -TERM "$VICTIM" 2>/dev/null; wait "$VICTIM" 2>/dev/null
t_contains '"event":"cpu_restart"' "$(act_events)" "dns5354 请求路径：发 cpu_restart 事件"
t_contains "class=dns5354 pid=$VICTIM action=stabilityd_restart_request" "$(act_events)" "dns5354 请求路径：事件 action=stabilityd_restart_request"
t_contains "requested 5354 restart via stabilityd request file (pid=$VICTIM)" "$(cat "$ACT_LOG")" "dns5354 请求路径：日志记录请求文件"
t_not_contains "action=kill_cell_dns" "$(act_events)" "dns5354 请求路径：不出现 kill 回退事件"

# b) 请求路径也校验 pidfile：候选 != dns-cell.pid → 忽略不写请求、不杀
act_seed 9999 1234 100 "$CMDLINE_5354"
OUT=$(run_act 1234 100 "$CMDLINE_5354" "$WORK/stab_handler.sh"); RC=$?
t_nonzero "$RC" "dns5354 请求校验：pidfile 不符返回非 0"
if [ ! -e "$ACT_NET/dns-cell.cpu-restart" ]; then t_ok "dns5354 请求校验：pidfile 不符不写请求文件"; else t_bad "dns5354 请求校验：pidfile 不符仍写了请求文件"; fi
t_contains "class=dns5354 pid=1234 action=stabilityd_restart_request reason=pidfile_mismatch" "$(act_events)" "dns5354 请求校验：pidfile 不符发 cpu_action_fail"
t_contains "skip 5354 stabilityd_restart_request: pidfile=[9999]" "$(cat "$ACT_LOG")" "dns5354 请求校验：pidfile 不符有日志"

# c) 请求路径也校验 cmdline：不是 :5354 dnsmasq → 忽略
act_seed 1234 1234 100 'dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1'
OUT=$(run_act 1234 100 'dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1' "$WORK/stab_handler.sh"); RC=$?
t_nonzero "$RC" "dns5354 请求校验：cmdline 非 :5354 返回非 0"
if [ ! -e "$ACT_NET/dns-cell.cpu-restart" ]; then t_ok "dns5354 请求校验：cmdline 不符不写请求文件"; else t_bad "dns5354 请求校验：cmdline 不符仍写了请求文件"; fi
t_contains "reason=cmdline_mismatch" "$(act_events)" "dns5354 请求校验：cmdline 不符发 cpu_action_fail"

# d) handler 在但请求写失败 → 绝不回退 kill（杀回退只属于无 handler 的旧版）
act_seed 1234 1234 100 "$CMDLINE_5354"
mkdir -p "$ACT_NET/dns-cell.cpu-restart"   # 目标路径是目录 → mv 失败
OUT=$(run_act 1234 100 "$CMDLINE_5354" "$WORK/stab_handler.sh"); RC=$?
t_nonzero "$RC" "dns5354 请求路径：请求文件写失败返回非 0"
t_contains "reason=request_write_failed" "$(act_events)" "dns5354 请求路径：写失败发 cpu_action_fail"
t_contains "handler present, not killing" "$(cat "$ACT_LOG")" "dns5354 请求路径：写失败也不回退 kill"
t_not_contains "action=kill_cell_dns" "$(act_events)" "dns5354 请求路径：写失败事件里没有 kill 回退"

# e) 旧版 stabilityd（注释含 cpu-restart 字样，但无 cell_cpu_request()）→ 才走 TERM→KILL
sleep 30 &
VICTIM=$!
act_seed "$VICTIM" "$VICTIM" 100 "$CMDLINE_5354"
OUT=$(run_act "$VICTIM" 100 "$CMDLINE_5354" "$WORK/stab_legacy.sh"); RC=$?
t_zero "$RC" "dns5354 回退路径：旧版 stabilityd 退出码 0"
if [ ! -e "$ACT_NET/dns-cell.cpu-restart" ]; then t_ok "dns5354 回退路径：旧版不写请求文件"; else t_bad "dns5354 回退路径：旧版不应写请求文件"; fi
t_contains "class=dns5354 pid=$VICTIM action=kill_cell_dns" "$(act_events)" "dns5354 回退路径：事件 action=kill_cell_dns"
t_contains "killed spinning 5354 dnsmasq pid=$VICTIM" "$(cat "$ACT_LOG")" "dns5354 回退路径：日志记录已 kill"
i=0
while kill -0 "$VICTIM" 2>/dev/null && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$VICTIM" 2>/dev/null; then
  t_bad "dns5354 回退路径：旧版应 TERM→KILL 该 5354 进程"
  kill -KILL "$VICTIM" 2>/dev/null
else
  t_ok "dns5354 回退路径：旧版下 TERM→KILL 该 5354 进程"
fi
wait "$VICTIM" 2>/dev/null

# f) stabilityd 文件不存在 → 同样按旧版回退（仅 kill）
act_seed 1234 1234 100 "$CMDLINE_5354"
OUT=$(run_act 1234 100 "$CMDLINE_5354" "$WORK/no-such-stabilityd.sh"); RC=$?
t_zero "$RC" "dns5354 回退路径：stabilityd 文件不存在时走 kill 分支"
t_contains "action=kill_cell_dns" "$(act_events)" "dns5354 回退路径：文件不存在也发 kill 事件"

t_summary
