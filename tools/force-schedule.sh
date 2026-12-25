#!/system/bin/sh
# tools/force-schedule.sh —— 强制模式定时开启 + 倒计时自动关闭（2.08）
#
# 由 daemon 主循环每轮调用 `tick`（在 daphase 判定之前）：
#   - `FORCE_SCHEDULE_ENABLE=1` 且当前本地时间命中 `FORCE_SCHEDULE_RANGES` 的任一时段
#     → 自动创建 FORCE 标记（source=schedule）；离开时段后只撤销 source=schedule 的强制。
#   - `forceap.sh on <seconds>` 写的 `force_until` 到期 → 删除 FORCE/until/src，自动退出强制模式。
#   - 手动强制（source=manual 或缺 source 的旧标记）不受时段结束影响。
#
# 时间格式：HH:MM-HH:MM，多个用英文/中文逗号或分号分隔；支持跨午夜（22:00-02:00）；
# 24:00 可作为结束；使用手机本地时间。非法项被忽略；UI 保存前会拦截常见格式错误。
#
# 用法：
#   sh tools/force-schedule.sh tick
#   sh tools/force-schedule.sh match <ranges> <HH:MM>   # 调试/测试：命中打印时段并 exit 0
#
# 测试覆盖：AH_TMP_DIR 指定临时目录；FORCE_NOW_EPOCH / FORCE_NOW_HM 可覆盖当前时间。
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)
[ -n "$MODDIR" ] || MODDIR=.
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null
: "${FORCE_SCHEDULE_ENABLE:=0}"
: "${FORCE_SCHEDULE_RANGES:=}"

T=${AH_TMP_DIR:-/data/local/tmp}
FORCE="$T/auto_hotspot.force"
UNTIL="$T/auto_hotspot.force_until"
SRC="$T/auto_hotspot.force_src"
SCHED_LAST="$T/auto_hotspot.force_sched_last"
LOG="$T/auto_hotspot.log"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [force-schedule] $*" >> "$LOG"; }

range_match() { # $1=ranges $2=HH:MM；命中打印该时段并返回 0，无命中 1，格式问题 2
  local ranges="$1" hm="$2" norm
  norm=$(printf '%s' "$ranges" | sed 's/，/,/g; s/；/;/g; s/[[:space:]]//g' 2>/dev/null)
  awk -v hm="$hm" -v rs="$norm" '
    function tomin(s, allow24,   a, n, h, m) {
      n = split(s, a, ":")
      if (n != 2) return -1
      if (a[1] !~ /^[0-9][0-9]?$/ || a[2] !~ /^[0-9][0-9]$/) return -1
      h = a[1] + 0; m = a[2] + 0
      if (m > 59) return -1
      if (h == 24 && m == 0 && allow24) return 1440
      if (h > 23) return -1
      return h * 60 + m
    }
    BEGIN {
      nt = tomin(hm)
      if (nt < 0) exit 2
      n = split(rs, arr, /[,;]/)
      invalid = 0
      for (i = 1; i <= n; i++) {
        if (arr[i] == "") continue
        m = split(arr[i], p, "-")
        if (m != 2) { invalid = 1; continue }
        s = tomin(p[1]); e = tomin(p[2], 1)
        if (s < 0 || e < 0 || s == e) { invalid = 1; continue }
        if (s < e) {
          if (nt >= s && nt < e) { print arr[i]; found = 1; exit 0 }
        } else {
          if (nt >= s || nt < e) { print arr[i]; found = 1; exit 0 }
        }
      }
      exit invalid ? 2 : 1
    }'
}

cmd=${1:-tick}
if [ "$cmd" = "match" ]; then
  range_match "${2:-}" "${3:-}"
  exit $?
fi
[ "$cmd" = "tick" ] || { echo "用法: force-schedule.sh tick | match <ranges> <HH:MM>" >&2; exit 2; }

now=${FORCE_NOW_EPOCH:-$(date +%s)}
hm=${FORCE_NOW_HM:-$(date +%H:%M)}
case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac

# 1) 倒计时到期：自动退出强制模式（不直接 stop AP；交回守护正常判定，和 forceap off 一致）。
if [ -f "$FORCE" ]; then
  u=0; [ -f "$UNTIL" ] && u=$(tr -d ' \r\n' < "$UNTIL" 2>/dev/null)
  case "$u" in ''|*[!0-9]*) u=0 ;; esac
  if [ "$u" -gt 0 ] && [ "$now" -ge "$u" ]; then
    rm -f "$FORCE" "$UNTIL" "$SRC" 2>/dev/null
    log "force mode auto-disabled (countdown expired)"
  fi
fi

# 2) 按时间段自动开启/退出（只操作 source=schedule 的标记）。
enabled=0
[ "$FORCE_SCHEDULE_ENABLE" = "1" ] && enabled=1
active=0
matched=""
if [ "$enabled" = "1" ] && [ -n "$FORCE_SCHEDULE_RANGES" ]; then
  matched=$(range_match "$FORCE_SCHEDULE_RANGES" "$hm" 2>/dev/null)
  [ $? -eq 0 ] && active=1
fi
src=""; [ -f "$SRC" ] && src=$(tr -d ' \r\n' < "$SRC" 2>/dev/null)
if [ "$active" = "1" ]; then
  # 只在“进入时段”的边沿自动开启一次：如果用户在本时段内手动退出/倒计时结束，
  # 不每轮反复强拉起来；离开时段后清状态，下一个时段会再次自动开启。
  if [ -f "$FORCE" ]; then
    printf '1\n' > "$SCHED_LAST" 2>/dev/null
  else
    last=0; [ -f "$SCHED_LAST" ] && last=$(tr -d ' \r\n' < "$SCHED_LAST" 2>/dev/null)
    if [ "$last" != "1" ]; then
      printf 'schedule\n' > "$SRC" 2>/dev/null
      : > "$FORCE" 2>/dev/null
      rm -f "$UNTIL" 2>/dev/null
      if [ -f "$FORCE" ]; then
        printf '1\n' > "$SCHED_LAST" 2>/dev/null
        log "force schedule: auto-enabled during $matched"
      else
        rm -f "$SRC" 2>/dev/null
      fi
    fi
  fi
else
  rm -f "$SCHED_LAST" 2>/dev/null
  if [ -f "$FORCE" ] && [ "$src" = "schedule" ]; then
    rm -f "$FORCE" "$UNTIL" "$SRC" 2>/dev/null
    log "force schedule: auto-disabled (outside configured ranges)"
  fi
fi
exit 0
