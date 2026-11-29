#!/system/bin/sh
# tools/stats.sh —— 热点功耗/使用统计（按天累计）
#
# 记录：开启时长、会话数、客户端峰值、耗电(mAh)、最高机身温度
# 数据：/data/local/tmp/ah_stats/YYYY-MM-DD.tsv
# 用法：stats.sh tick | stats.sh report [天数=7] | stats.sh reset
MODDIR=$(cd "${0%/*}/.." && pwd)
. "$MODDIR/config.conf"

DIR=/data/local/tmp/ah_stats
STATE=/data/local/tmp/ah_stats.state
LOG=/data/local/tmp/auto_hotspot.log

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' | head -1 | cut -d: -f2 | tr -d ' '
}
hs_on() { [ -n "$(ap_iface)" ]; }

read_cc() { dumpsys battery 2>/dev/null | awk -F': ' '/Charge counter/ {gsub(/[^0-9-]/,"",$2); print $2; exit}'; }
read_status() { dumpsys battery 2>/dev/null | awk -F': ' '/^[[:space:]]*status:/ {gsub(/[^0-9]/,"",$2); print $2; exit}'; }
read_skin() {
  dumpsys thermalservice 2>/dev/null | awk '
    /^Current temperatures from HAL:/ {hal=1; next}
    /^[A-Za-z].*:$/ {hal=0}
    hal && /mName=skin/ && !/shell_skin/ {
      if (match($0,/mValue=[0-9.]+/)) {print substr($0,RSTART+7,RLENGTH-7); exit} }'
}
count_clients() { iw dev "$(ap_iface)" station dump 2>/dev/null | grep -c '^Station'; }

# 今日文件：字段 seconds sessions peak mah maxtemp
read_day() {  # $1=file
  [ -f "$1" ] && cat "$1" || echo "0 0 0 0 0"
}
write_day() { printf '%s %s %s %s %s\n' "$2" "$3" "$4" "$5" "$6" > "$1"; }

tick() {
  local day file sec ses peak mah maxt st on prev_on prev_ts now cc delta cur_skin
  day=$(date +%Y-%m-%d); file="$DIR/$day.tsv"
  mkdir -p "$DIR"
  read_day "$file" | { read sec ses peak mah maxt; echo "$sec|$ses|$peak|$mah|$maxt"; } > /dev/null 2>&1
  set -- $(read_day "$file"); sec=$1; ses=$2; peak=$3; mah=$4; maxt=$5

  on=0; hs_on && on=1
  now=$(date +%s)
  cc=$(read_cc); st=$(read_status)

  prev_on=0; prev_ts=$now
  if [ -f "$STATE" ]; then
    set -- $(cat "$STATE" 2>/dev/null); prev_on=$1; prev_cc=$2; prev_ts=$3
  fi
  [ -z "$prev_cc" ] && prev_cc=$cc

  # 时长与会话
  if [ "$on" = "1" ]; then
    delta=$(( now - prev_ts ))
    [ "$delta" -gt 0 ] && [ "$delta" -le 300 ] && sec=$(( sec + delta ))
    [ "$prev_on" = "0" ] && ses=$(( ses + 1 ))
    cur_skin=$(read_skin)
    if [ -n "$cur_skin" ]; then
      maxt=$(awk -v a="$maxt" -v b="$cur_skin" 'BEGIN{print (b+0>a+0)?b:a}')
    fi
    local c; c=$(count_clients 2>/dev/null); [ -z "$c" ] && c=0
    [ "$c" -gt "$peak" ] && peak=$c
  fi

  # 耗电：Charge counter 下降即视为放电（µAh）
  if [ -n "$cc" ] && [ -n "$prev_cc" ]; then
    delta=$(( prev_cc - cc ))
    # 单次间隔内超过 20mAh 视为异常读数，跳过（避免统计被抖动污染）
    if [ "$delta" -gt 0 ] && [ "$delta" -lt 20000 ]; then
      mah=$(awk -v a="$mah" -v d="$delta" 'BEGIN{printf "%.1f", a + d/1000}')
    fi
  fi

  write_day "$file" "$sec" "$ses" "$peak" "$mah" "$maxt"
  printf '%s %s %s\n' "$on" "${cc:-0}" "$now" > "$STATE"
}

report() {
  local days=${1:-7} i=0 f
  printf '%-12s %10s %8s %8s %10s %8s\n' 日期 开启时长 会话 客户端峰 耗电mAh 最高温
  ls -1 "$DIR"/*.tsv 2>/dev/null | sort | tail -n "$days" | while read -r f; do
    set -- $(cat "$f"); 
    printf '%-12s %10s %8s %8s %10s %8s\n' "$(basename "$f" .tsv)" \
      "$(awk -v s="$1" 'BEGIN{printf "%dh%02dm", s/3600, (s%3600)/60}')" \
      "$2" "$3" "$4" "$(awk -v t="$5" 'BEGIN{printf "%.1f", t}')℃"
  done
  echo
  echo "（数据目录 $DIR）"
}

case "$1" in
  tick) tick ;;
  report) shift; report "$1" ;;
  reset) rm -rf "$DIR" "$STATE"; echo "统计已清空" ;;
  *) echo "用法: stats.sh tick|report [天数]|reset" >&2; exit 2 ;;
esac
