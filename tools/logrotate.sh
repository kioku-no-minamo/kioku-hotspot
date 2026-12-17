#!/system/bin/sh
# tools/logrotate.sh —— 主日志归档 + 24h 保留 + 结构化轮转事件
#
# 背景（docs/27 P2「可观测性」/ docs/30 §8.3）：主日志 auto_hotspot.log 到 512KB
# 就被原地截成末尾 400 行，峰值现场随轮转一起消失；events-*.jsonl 只有事件，
# 不含主日志。本脚本把轮转前的完整主日志归档到 AH_LOG_DIR（默认 ah_logs，保留
# 24h），活跃日志仍按旧语义截成末尾 LOG_KEEP_LINES 行 + 一行轮转标记，并把
# log_rotate / log_archive_pruned 写进 state.sh 的 24h 事件流。
#
# 用法：
#   sh tools/logrotate.sh             # 超过 LOG_MAX_KB 才轮转；每次都清理过期归档
#   sh tools/logrotate.sh --force     # 跳过大小阈值（日志不存在时仍是无操作）
#   sh tools/logrotate.sh --help
#
# 环境变量：
#   AH_LOG                主日志（默认 /data/local/tmp/auto_hotspot.log）
#   AH_LOG_DIR            归档目录（默认 /data/local/tmp/ah_logs；首次轮转时创建）
#   LOG_MAX_KB            轮转阈值 KB（默认 512；非法值回落 512；下限 64，旧语义）
#   LOG_KEEP_LINES        轮转后保留的末尾行数（默认 400；非法值回落 400；下限 50）
#   LOG_ARCHIVE_KEEP_MIN  归档保留分钟数（默认 1440=24h；按 mtime 清理）
#   LOG_ARCHIVE_MAX_KB    归档总量上限 KB（默认 32768=32MB；0=不限制；超出按
#                         最旧 mtime 先删）
#
# 归档命名：auto_hotspot-YYYYmmdd-HHMMSS-<pid>.log；同名已存在则追加 -1/-2…。
# 归档先写同目录临时文件再 mv（原子），失败绝不截断活跃日志。
# 活跃日志：沿用旧的 tail -n KEEP → tmp → mv 替换，随后追加一行
#   [mm-dd HH:MM:SS] (log rotated: exceeded <max> KB, kept the last <keep> lines)
# （--force 也写同一行旧文案，保持 WebUI i18n / 既有解析兼容；触发原因记在事件里）。
#
# 事件（走同目录 tools/state.sh 的 state_event，写 AH_STATE_DIR/events-*.jsonl）：
#   log_rotate          archive=<名> bytes=<归档字节> kept=<保留行数> max_kb=<阈值> trigger=size|force
#   log_archive_pruned  count=<n> age_removed=<n> cap_removed=<n> freed_bytes=<n> keep_min=<m> max_kb=<cap>
# state.sh 缺失或状态目录不可写时静默跳过，不影响轮转。
#
# 退出码：0=轮转成功或无操作；1=归档/截断失败（活跃日志尽量保持原样）；2=用法错误。
# 并发说明：沿用单写入者假设；copy → 截断窗口内恰好并发追加的行可能落在归档之外
# （与旧 log_rotate 的 tail → mv 窗口同类风险），归档本身先落盘保证不丢旧现场。

SELF=${0%/*}
[ "$SELF" = "$0" ] && SELF=.
[ -n "${AH_LOG_STATE_SH:-}" ] && STATE_SH=$AH_LOG_STATE_SH || STATE_SH="$SELF/state.sh"

AH_LOG=${AH_LOG:-/data/local/tmp/auto_hotspot.log}
AH_LOG_DIR=${AH_LOG_DIR:-/data/local/tmp/ah_logs}

usage() {
  cat <<'EOF'
用法: sh tools/logrotate.sh [--force] [--help]

  --force, -f   忽略 LOG_MAX_KB，只要主日志存在就轮转
  --help, -h    显示本帮助

环境: AH_LOG AH_LOG_DIR LOG_MAX_KB LOG_KEEP_LINES
      LOG_ARCHIVE_KEEP_MIN LOG_ARCHIVE_MAX_KB
EOF
}

FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --force|-f) FORCE=1 ;;
    --help|-h) usage; exit 0 ;;
    --) shift; break ;;
    *) echo "logrotate: 未知参数 '$1'" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
[ $# -eq 0 ] || { echo "logrotate: 多余参数 '$1'" >&2; usage >&2; exit 2; }

# ---- 参数归一化（与旧 daemon.sh log_rotate 相同：非法回落默认，max≥64，keep≥50）----
MAX_KB=${LOG_MAX_KB:-512}
case "$MAX_KB" in ''|*[!0-9]*) MAX_KB=512 ;; esac
[ "$MAX_KB" -lt 64 ] && MAX_KB=64
KEEP=${LOG_KEEP_LINES:-400}
case "$KEEP" in ''|*[!0-9]*) KEEP=400 ;; esac
[ "$KEEP" -lt 50 ] && KEEP=50
KEEP_MIN=${LOG_ARCHIVE_KEEP_MIN:-1440}
case "$KEEP_MIN" in ''|*[!0-9]*) KEEP_MIN=1440 ;; esac
CAP_KB=${LOG_ARCHIVE_MAX_KB:-32768}
case "$CAP_KB" in ''|*[!0-9]*) CAP_KB=32768 ;; esac

LIMIT=$(( MAX_KB * 1024 ))
CAP_BYTES=$(( CAP_KB * 1024 ))

# 临时文件统一由 trap 兜底清理；各函数在成功后置空对应变量。
_arch_tmp=""
_log_tmp=""
_list_tmp=""
cleanup() {
  [ -n "$_arch_tmp" ] && rm -f "$_arch_tmp" 2>/dev/null
  [ -n "$_log_tmp" ] && rm -f "$_log_tmp" 2>/dev/null
  [ -n "$_list_tmp" ] && rm -f "$_list_tmp" 2>/dev/null
  return 0
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# 发一条事件；state.sh / 状态目录缺失或失败都静默忽略（轮转不受影响）。
emit_event() {
  [ -f "$STATE_SH" ] || return 0
  sh "$STATE_SH" event "$1" "$2" >/dev/null 2>&1 || true
  return 0
}

# ------------------------------------------------------------------ 清理过期归档
# 结果写入：_pruned_age / _freed_age
_prune_age() {
  _pruned_age=0
  _freed_age=0
  [ -d "$AH_LOG_DIR" ] || return 0
  _list_tmp="$AH_LOG_DIR/.prune.$$"
  if find "$AH_LOG_DIR" -maxdepth 1 -type f -name 'auto_hotspot-*.log' \
       -mmin "+$KEEP_MIN" -print > "$_list_tmp" 2>/dev/null; then
    while IFS= read -r _f; do
      [ -n "$_f" ] || continue
      _s=$(wc -c < "$_f" 2>/dev/null | tr -d ' ')
      case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
      if rm -f "$_f" 2>/dev/null; then
        _pruned_age=$(( _pruned_age + 1 ))
        _freed_age=$(( _freed_age + _s ))
      fi
    done < "$_list_tmp"
  else
    # 老 toybox / 精简 find 没有 -mmin（或本地 Windows find 抢了名字）时的回退：
    # 先试 stat -c %Y 逐文件看 mtime；stat 也没有就用 cutoff 参考文件 + test -ot
    # （POSIX 之外的常见扩展，mksh/bash/dash 都支持），touch 也不支持 -d @ 就跳过。
    # 绝不因为清理失败而影响轮转。
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    _ref=""
    _have_ref=0
    if [ "$_now" -gt 0 ]; then
      _cutoff=$(( _now - KEEP_MIN * 60 ))
      _ref="$AH_LOG_DIR/.cutoff.$$"
      if touch -d "@$_cutoff" "$_ref" 2>/dev/null; then
        _have_ref=1
      else
        _stamp=$(date -d "@$_cutoff" '+%Y%m%d%H%M.%S' 2>/dev/null)
        if [ -n "$_stamp" ] && touch -t "$_stamp" "$_ref" 2>/dev/null; then _have_ref=1; fi
      fi
    fi
    for _f in "$AH_LOG_DIR"/auto_hotspot-*.log; do
      [ -f "$_f" ] || continue
      _old=0
      if [ "$_now" -gt 0 ]; then
        _m=$(stat -c %Y "$_f" 2>/dev/null) || _m=""
        case "$_m" in
          ''|*[!0-9]*) ;;
          *) [ $(( (_now - _m) / 60 )) -gt "$KEEP_MIN" ] && _old=1 ;;
        esac
        if [ "$_old" = 0 ] && [ "$_have_ref" = 1 ] && [ "$_f" -ot "$_ref" ]; then
          _old=1
        fi
      fi
      if [ "$_old" = 1 ]; then
        _s=$(wc -c < "$_f" 2>/dev/null | tr -d ' ')
        case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
        if rm -f "$_f" 2>/dev/null; then
          _pruned_age=$(( _pruned_age + 1 ))
          _freed_age=$(( _freed_age + _s ))
        fi
      fi
    done
    [ -n "$_ref" ] && rm -f "$_ref" 2>/dev/null
  fi
  rm -f "$_list_tmp" 2>/dev/null
  _list_tmp=""
  return 0
}

# 归档总量上限（32MB 默认）：按 mtime 最旧优先删到 <= CAP_KB；0=关闭。
# 结果写入：_pruned_cap / _freed_cap
_prune_cap() {
  _pruned_cap=0
  _freed_cap=0
  [ "$CAP_BYTES" -gt 0 ] || return 0
  [ -d "$AH_LOG_DIR" ] || return 0
  _list_tmp="$AH_LOG_DIR/.cap.$$"
  # ls -1tr：最旧（mtime）在前；失败（如极端精简环境）退回按归档名时间序。
  if ! ls -1tr -- "$AH_LOG_DIR"/auto_hotspot-*.log > "$_list_tmp" 2>/dev/null; then
    : > "$_list_tmp"
    for _f in "$AH_LOG_DIR"/auto_hotspot-*.log; do
      [ -f "$_f" ] && printf '%s\n' "$_f" >> "$_list_tmp"
    done
  fi
  _total=0
  while IFS= read -r _f; do
    [ -n "$_f" ] || continue
    [ -f "$_f" ] || continue
    _s=$(wc -c < "$_f" 2>/dev/null | tr -d ' ')
    case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
    _total=$(( _total + _s ))
  done < "$_list_tmp"
  if [ "$_total" -gt "$CAP_BYTES" ]; then
    while IFS= read -r _f; do
      [ -n "$_f" ] || continue
      [ -f "$_f" ] || continue
      [ "$_total" -gt "$CAP_BYTES" ] || break
      _s=$(wc -c < "$_f" 2>/dev/null | tr -d ' ')
      case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
      if rm -f "$_f" 2>/dev/null; then
        _total=$(( _total - _s ))
        _freed_cap=$(( _freed_cap + _s ))
        _pruned_cap=$(( _pruned_cap + 1 ))
      fi
    done < "$_list_tmp"
  fi
  rm -f "$_list_tmp" 2>/dev/null
  _list_tmp=""
  return 0
}

# ------------------------------------------------------------------ 轮转本体
# 成功返回 0，并设置 _arch_name / _arch_bytes；失败返回 1（活跃日志保持原样）。
_rotate() {
  _arch_name=""
  _arch_bytes=0
  if [ ! -d "$AH_LOG_DIR" ]; then
    if ! mkdir -p "$AH_LOG_DIR" 2>/dev/null; then
      echo "logrotate: 无法创建归档目录 $AH_LOG_DIR" >&2
      return 1
    fi
    chmod 700 "$AH_LOG_DIR" 2>/dev/null || true
  fi

  _ts=$(date '+%Y%m%d-%H%M%S' 2>/dev/null)
  case "$_ts" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) _ts=$(date +%s 2>/dev/null) ;;
  esac
  [ -n "$_ts" ] || _ts=0
  _base="auto_hotspot-${_ts}-$$"
  _name="$_base.log"
  _n=0
  while [ -e "$AH_LOG_DIR/$_name" ]; do
    _n=$(( _n + 1 ))
    _name="$_base-$_n.log"
  done

  # 1) 归档：同目录临时文件 → mv（原子）；cp 失败绝不截断活跃日志。
  _arch_tmp="$AH_LOG_DIR/.auto_hotspot-${_ts}-$$.tmp"
  if ! cp "$AH_LOG" "$_arch_tmp" 2>/dev/null; then
    echo "logrotate: 复制主日志到归档临时文件失败，跳过本次轮转" >&2
    rm -f "$_arch_tmp" 2>/dev/null
    _arch_tmp=""
    return 1
  fi
  if ! mv -f "$_arch_tmp" "$AH_LOG_DIR/$_name" 2>/dev/null; then
    echo "logrotate: 归档原子改名失败，跳过本次轮转" >&2
    rm -f "$_arch_tmp" 2>/dev/null
    _arch_tmp=""
    return 1
  fi
  _arch_tmp=""
  _arch_name=$_name
  _arch_bytes=$(wc -c < "$AH_LOG_DIR/$_name" 2>/dev/null | tr -d ' ')
  case "$_arch_bytes" in ''|*[!0-9]*) _arch_bytes=0 ;; esac

  # 2) 活跃日志：与旧实现一致，tail 末尾 KEEP 行 → 同目录 tmp → mv 替换。
  #    若主日志在归档后被并发删除/改名，退而从归档取尾部，尽量避免丢现场。
  _log_tmp="$AH_LOG.tmp.$$"
  if tail -n "$KEEP" "$AH_LOG" > "$_log_tmp" 2>/dev/null; then
    :
  elif tail -n "$KEEP" "$AH_LOG_DIR/$_name" > "$_log_tmp" 2>/dev/null; then
    :
  else
    echo "logrotate: 读取主日志尾部失败，未截断活跃日志" >&2
    rm -f "$_log_tmp" 2>/dev/null
    _log_tmp=""
    return 1
  fi

  # 3) 旧文案的轮转标记（只写这一次；daemon 不再另写，避免重复）。
  #    时间戳格式与 daemon.sh 的 log() 完全一致：[mm-dd HH:MM:SS] ...
  if ! printf '[%s] (log rotated: exceeded %s KB, kept the last %s lines)\n' \
        "$(date '+%m-%d %H:%M:%S')" "$MAX_KB" "$KEEP" >> "$_log_tmp" 2>/dev/null; then
    echo "logrotate: 写入轮转标记失败，未截断活跃日志" >&2
    rm -f "$_log_tmp" 2>/dev/null
    _log_tmp=""
    return 1
  fi
  if ! mv -f "$_log_tmp" "$AH_LOG" 2>/dev/null; then
    echo "logrotate: 替换活跃日志失败（旧日志仍在）" >&2
    rm -f "$_log_tmp" 2>/dev/null
    _log_tmp=""
    return 1
  fi
  _log_tmp=""
  return 0
}

# ------------------------------------------------------------------ 主流程
_size=0
if [ -f "$AH_LOG" ]; then
  _size=$(wc -c < "$AH_LOG" 2>/dev/null | tr -d ' ')
  case "$_size" in ''|*[!0-9]*) _size=0 ;; esac
fi

_do=0
_trigger=""
if [ "$FORCE" = 1 ]; then
  if [ -f "$AH_LOG" ]; then _do=1; _trigger=force; fi
elif [ "$_size" -gt "$LIMIT" ]; then
  _do=1
  _trigger=size
fi

_rotated=0
_rc=0
if [ "$_do" = 1 ]; then
  if _rotate; then
    _rotated=1
  else
    _rc=1
  fi
fi

# 保留策略：每次调用都清理（即使没轮转 / 日志暂时缺失），daemon 每轮都调本脚本。
_prune_age
_prune_cap

# 事件顺序与操作一致：先 log_rotate，再 log_archive_pruned（若有清理）。
if [ "$_rotated" = 1 ]; then
  emit_event log_rotate "archive=$_arch_name bytes=$_arch_bytes kept=$KEEP max_kb=$MAX_KB trigger=$_trigger"
fi
_pruned_total=$(( _pruned_age + _pruned_cap ))
if [ "$_pruned_total" -gt 0 ]; then
  emit_event log_archive_pruned "count=$_pruned_total age_removed=$_pruned_age cap_removed=$_pruned_cap freed_bytes=$(( _freed_age + _freed_cap )) keep_min=$KEEP_MIN max_kb=$CAP_KB"
fi

# 摘要（stdout；daemon 包装函数重定向到 /dev/null）。
if [ "$_rotated" = 1 ]; then
  printf 'logrotate: archived %s (%s bytes) -> %s; kept last %s lines + marker; pruned %s archive(s)\n' \
    "$_arch_name" "$_arch_bytes" "$AH_LOG_DIR" "$KEEP" "$_pruned_total"
elif [ "$_do" = 1 ]; then
  printf 'logrotate: rotation failed; active log left intact; pruned %s archive(s)\n' "$_pruned_total"
elif [ "$_size" -eq 0 ]; then
  printf 'logrotate: nothing to rotate (%s missing or empty); pruned %s archive(s)\n' "$AH_LOG" "$_pruned_total"
else
  printf 'logrotate: no rotation (%s bytes <= %s bytes, LOG_MAX_KB=%s); pruned %s archive(s)\n' \
    "$_size" "$LIMIT" "$MAX_KB" "$_pruned_total"
fi

exit "$_rc"
