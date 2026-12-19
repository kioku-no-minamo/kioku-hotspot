#!/system/bin/sh
# tests/test_soak.sh —— 1.83 长稳采样工具 tools/soak.sh（离线）
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_soak.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM
S="$ROOT/tools/soak.sh"
SRC=$(cat "$S")

echo "== 1. 静态 / 用法 =="
sh -n "$S" 2>/dev/null
t_eq "$?" "0" "soak.sh 语法正确"
HELP=$(sh "$S" --help 2>&1)
t_contains "24h" "$HELP" "--help 说明 24h 采样"
t_contains "soak.sh start" "$HELP" "--help 说明 start"
for k in dns_cpu_ticks dns_rss_kb dns_fds stabilityd_cpu_ticks dns_restarts_today dns_log_bytes dns_recvq tether; do
  t_contains "$k" "$SRC" "源码采集 $k"
done
t_contains "setsid" "$SRC" "start 用 setsid 后台"
t_contains "SOAK_PIDFILE" "$SRC" "可覆盖 pidfile（测试/部署）"
t_contains 'soak.sh" start 60' "$(cat "$ROOT/service.sh")" "1.85：service.sh 开机自动续跑 soak（重启不自启已修）"
sh -n "$ROOT/service.sh" 2>/dev/null
t_eq "$?" "0" "service.sh 语法正确"
t_contains "soak.sh sample" "$HELP" "--help 说明 sample"

echo "== 2. sample：25 列 TSV =="
SAMPLE=$(SOAK_DIR="$WORK" AH_STATE_DIR="$WORK/state" AH_NET_DIR="$WORK/net" sh "$S" sample 2>/dev/null)
t_eq "$(printf '%s\n' "$SAMPLE" | wc -l | tr -d ' ')" "1" "sample 输出一行"
t_eq "$(printf '%s\n' "$SAMPLE" | awk -F'\t' '{print NF}')" "25" "sample 恰好 25 列"
t_eq "$(printf '%s\n' "$SAMPLE" | awk -F'\t' '{print $8}')" "0" "无 dns.pid → dns_pid=0"
t_contains "stopped" "$SAMPLE" "无 tether → stopped"

echo "== 3. report：CPU%/RSS/fd/重启/日志汇总 =="
H='ts	uptime_s	load1	mem_avail_kb	mem_free_kb	swap_used_kb	procs	dns_pid	dns_uptime_s	dns_cpu_ticks	dns_rss_kb	dns_fds	stabilityd_cpu_ticks	stabilityd_rss_kb	sup_pid	tunshare_pid	tunshare_restarts	dns_restarts_today	dns_log_bytes	dns_tsv_lines	dns_recvq	vpn	fail_open	dns_probe	tether'
{
  printf '%s\n' "$H"
  printf '1000\t1000\t2.0\t300000\t100000\t2000\t900\t123\t100\t1000\t8000\t12\t2000\t5000\t4000\t5000\t1\t3\t10000\t12000\t0\tup\t0\tok\tstopped\n'
  printf '1060\t1060\t3.5\t290000\t90000\t3000\t910\t123\t160\t1500\t8500\t13\t2600\t5200\t4000\t5000\t1\t5\t10400\t12150\t1024\tup\t0\tok\tstopped\n'
  printf '1120\t1120\t1.2\t310000\t110000\t1500\t905\t0\t0\t0\t0\t0\t3000\t5100\t4000\t5000\t2\t5\t10500\t12160\t0\tup\t1\tfail\trunning\n'
} > "$WORK/soak-test.tsv"
R=$(sh "$S" report "$WORK/soak-test.tsv" 2>&1)
t_contains "samples=3 span_s=120" "$R" "report 样本数/跨度"
t_contains "dns_cpu_avg_pct=8.33" "$R" "dns CPU 平均 8.33%（仅算 2 个 up 样本：(1500-1000)/100/60）"
t_contains "stabilityd_cpu_avg_pct=8.33" "$R" "stabilityd CPU 平均 8.33%"
t_contains "dns_rss_kb_first=8000 dns_rss_kb_max=8500" "$R" "dns RSS 首值/峰值"
t_contains "dns_fds_first=12 dns_fds_max=13" "$R" "dns fd 首值/峰值"
t_contains "min_memavail_kb=290000" "$R" "最小 MemAvailable"
t_contains "max_load1=3.50" "$R" "最大 load1"
t_contains "max_recvq=1024" "$R" "最大 Recv-Q"
t_contains "dns_restarts_delta=2" "$R" "dns 重启增量"
t_contains "tunshare_restarts_delta=1" "$R" "tunshare restarts 增量"
t_contains "dns_log_bytes_first=10000 last=10500 max=10500" "$R" "dns.log 增长"
t_contains "dns_tsv_delta=160" "$R" "dns.tsv 行增长"
t_contains "dns_down_samples=1" "$R" "dns pid=0 样本数"
t_contains "tether_ever_running=yes" "$R" "tether 曾经 running"
t_contains "max_dns_uptime_s=160" "$R" "dns 最长 uptime"

echo "== 4. 边界 =="
sh "$S" report "$WORK/no-such.tsv" >/dev/null 2>&1; t_nonzero $? "report 缺文件 → 非 0"
sh "$S" bogus >/dev/null 2>&1; t_nonzero $? "未知子命令 → 非 0"

echo "== 5. 跨午夜：今日重启计数 reset（1.86 修） =="
awk -F'\t' 'BEGIN{OFS="\t"} NR==1{print;next} {$18=(NR==2?5:1); print}' "$WORK/soak-test.tsv" > "$WORK/soak-roll.tsv"
R=$(sh "$S" report "$WORK/soak-roll.tsv" 2>&1)
t_contains "dns_restarts_delta=0" "$R" "跨午夜（5→1）不输出负 delta"
t_contains "dns_restarts_today_first=5 last=1 reset=1" "$R" "report 标出今日计数跨日重置（reset=1）"
t_not_contains "dns_restarts_delta=-4" "$R" "不再输出 -4 误导"

echo "== 6. 进程重启：CPU 平均只算同进程有效区间（1.88 修负值/虚假均值） =="
awk -F'\t' 'BEGIN{OFS="\t"} NR==1{print;next} NR==3{$8=999;$9=5;$10=10; print; next} {print}' "$WORK/soak-test.tsv" > "$WORK/soak-restart.tsv"
R=$(sh "$S" report "$WORK/soak-restart.tsv" 2>&1)
t_contains "dns_cpu_avg_pct=0.00 (over 0s, 0 intervals)" "$R" "dns 进程切换区间被跳过（0 个有效区间 → 0.00%，不是 -8.33 等负均值）"
t_not_contains "dns_cpu_avg_pct=-" "$R" "dns CPU 平均不再为负"
t_contains "stabilityd_cpu_avg_pct=8.33 (over 120s, 2 intervals)" "$R" "stabilityd 无回退区间照常累加（2 区间/120s）"
t_contains "up_samples=2" "$R" "up_samples 仍统计 dns 存活样本（2）"

t_summary
