#!/system/bin/sh
# tools/state.sh —— 版本化 JSON 状态快照与事件日志（Android mksh，无 jq / python）
#
# 设计（docs/27 §P0-3 / P0-5）：
#   - 每个状态文件只有一个 writer（daemon / vpnshare / tunshare / stabilityd / netmon / netctl）。
#   - 文件是单行、扁平的 JSON：{"v":1,"ts":...,"key":"value",...}；原子写（先写 .$$ 再 mv）。
#   - 写之前按 conf/schema/<name>.schema 校验：缺字段 / 未知字段 / 类型不对都拒绝写入。
#   - 读方统一用 state_get，不再各自 cut -d'|'，也不再靠"文件存在"当控制信号。
#   - 事件写 JSONL，按天分文件，保留 2 天；旧 `ts|event|detail` 格式由 API 现算兼容 WebUI。
#
# 用法（source 后调用；也可直接 `sh tools/state.sh get ...`）：
#   . "$MODDIR/tools/state.sh"
#   state_write net vpn=up fail_open=0 ...
#   state_get   "$AH_STATE_DIR/net.json" vpn
#   state_valid net
#   state_event dns_probe_fail "no answer from 192.168.1.1:5353"
#   state_snapshot           # 把全部状态文件合成一个 JSON
#
# 注意：环境变量 AH_STATE_DIR 可覆盖目录（离线测试用），STATE_SCHEMA_DIR 可覆盖 schema 目录。

[ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
[ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR=${MODDIR:-}/conf/schema
STATE_SH_LOADED=1

state_dir() { printf '%s' "$AH_STATE_DIR"; }

# 原子写的小工具：先写 .$$ 再 mv（同目录 rename 是原子的）
state_file() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *.json) printf '%s/%s' "$AH_STATE_DIR" "$1" ;;
    *) printf '%s/%s.json' "$AH_STATE_DIR" "$1" ;;
  esac
}

_state_esc() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# 从扁平 JSON 中取一个 key 的值（字符串反转义；数字/布尔原样返回）。
# 2.02：原实现每次 state_get 都 fork 一个 awk（vpnshare ensure 一轮 ~25 次 ≈ 0.5s CPU，
# clients/dhcpdns/netmon/stabilityd 也大量调用）。快速路径用纯 shell 读 state_write 的
# 紧凑单行 JSON（无 fork）；遇到带空格/转义/缺 key 的旧格式/手写 JSON 自动回退原 awk。
_state_get_awk() {
  local __f="$1" __k="$2"
  [ -f "$__f" ] || return 1
  awk -v key="$__k" '
    function jget(s, k,    pat, i, n, c, out) {
      pat = "\"" k "\""
      i = index(s, pat)
      if (i == 0) return ""
      i += length(pat)
      n = length(s)
      while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == ":")) i++
      if (substr(s, i, 1) == "\"") {
        i++; out = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == "\\") {
            i++; c = substr(s, i, 1)
            if (c == "n") out = out "\n"; else out = out c
            i++; continue
          }
          if (c == "\"") break
          out = out c; i++
        }
        return out
      }
      out = ""
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "," || c == "}" || c == " " || c == "\t" || c == "\r") break
        out = out c; i++
      }
      return out
    }
    { s = s $0 }
    END { printf "%s", jget(s, key) }
  ' "$__f"
}

state_get() {
  local __f="$1" __k="$2" __s="" __line __pat __rest __val
  [ -f "$__f" ] || return 1
  while IFS= read -r __line || [ -n "$__line" ]; do __s=$__s$__line; done < "$__f" 2>/dev/null
  __pat='"'"$__k"'":'
  case "$__s" in *"$__pat"*) ;; *) _state_get_awk "$__f" "$__k"; return ;; esac
  __rest=${__s#*"$__pat"}
  while :; do
    case "$__rest" in
      [[:space:]]*) __rest=${__rest#?} ;;
      *) break ;;
    esac
  done
  case "$__rest" in
    \"*)
      __rest=${__rest#\"}
      __val=${__rest%%\"*}
      case "$__val" in *'\'*) _state_get_awk "$__f" "$__k"; return ;; esac
      printf '%s' "$__val"
      ;;
    *)
      # 非字符串标量（数字/true/false）：取到首个非 [A-Za-z0-9_.+-] 字符为止。
      # 不用 `[,}]` 字符类：bash/mksh 的 ${var%%…} 会把未转义的 `}` 当展开结束符。
      __val=${__rest%%[!A-Za-z0-9_.+-]*}
      printf '%s' "$__val"
      ;;
  esac
}

# 校验一个 JSON 状态文件：schema 里的必填 key 都在，类型对；不允许 schema 之外的 key。
# schema 行格式：  key type [arg]      （key 前加 ? 表示可选；type: str|int|uint|bool|ipv4|enum）
# 自动字段 v / ts 永远允许。
state_check_file() {
  local __f="$1" __schema="$2"
  [ -f "$__f" ] || { echo "state: 缺文件 $__f" >&2; return 1; }
  grep -Eq '^\{.*\}$' "$__f" || { echo "state: 不是单行 JSON 对象: $__f" >&2; return 1; }
  [ -f "$__schema" ] || { echo "state: 缺 schema $__schema" >&2; return 1; }
  awk -v schema="$__schema" '
    function jget(s, k,    pat, i, n, c, out) {
      pat = "\"" k "\""
      i = index(s, pat)
      if (i == 0) return ""
      i += length(pat)
      n = length(s)
      while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == ":")) i++
      if (substr(s, i, 1) == "\"") {
        i++; out = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == "\\") { i++; c = substr(s, i, 1); out = out c; i++; continue }
          if (c == "\"") break
          out = out c; i++
        }
        return out
      }
      out = ""
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "," || c == "}" || c == " " || c == "\t" || c == "\r") break
        out = out c; i++
      }
      return out
    }
    BEGIN {
      while ((getline line < schema) > 0) {
        sub(/#.*/, "", line)
        gsub(/^[ \t]+|[ \t]+$/, "", line)
        if (line == "") continue
        n = split(line, a, /[ \t]+/)
        k = a[1]; opt = 0
        if (substr(k, 1, 1) == "?") { opt = 1; k = substr(k, 2) }
        skey[++ns] = k; stype[k] = a[2]; sarg[k] = a[3]; sopt[k] = opt
      }
    }
    { json = json $0 }
    END {
      ok = 1
      for (i = 1; i <= ns; i++) {
        k = skey[i]; v = jget(json, k); present = (index(json, "\"" k "\":") > 0)
        if (!present) {
          if (sopt[k]) continue
          print "state: 缺少字段 " k; ok = 0; continue
        }
        t = stype[k]
        if (t == "int" && v !~ /^-?[0-9]+$/) { print "state: " k " 不是 int: [" v "]"; ok = 0 }
        else if (t == "uint" && v !~ /^[0-9]+$/) { print "state: " k " 不是 uint: [" v "]"; ok = 0 }
        else if (t == "bool" && v !~ /^[01]$/) { print "state: " k " 不是 0/1: [" v "]"; ok = 0 }
        else if (t == "ipv4" && v != "" && v !~ /^([0-9]{1,3}[.]){3}[0-9]{1,3}$/) { print "state: " k " 不是 IPv4: [" v "]"; ok = 0 }
        else if (t == "enum" && index("|" sarg[k] "|", "|" v "|") == 0) { print "state: " k " 不在枚举 [" sarg[k] "]: [" v "]"; ok = 0 }
      }
      rest = json
      while (match(rest, /"[A-Za-z0-9_]+"[ \t]*:/)) {
        k = substr(rest, RSTART + 1, RLENGTH - 1)
        gsub(/[^A-Za-z0-9_]/, "", k)
        if (k != "v" && k != "ts" && !(k in stype)) { print "state: 未知字段 " k; ok = 0 }
        rest = substr(rest, RSTART + RLENGTH)
      }
      exit ok ? 0 : 1
    }
  ' "$__f"
}

# 原子写状态：state_write <name> key=value ...  （name 可为 net 或 net.json）
state_write() {
  local __name="$1"; shift
  local __f __schema __tmp __kv __k __v __body __ts
  __f=$(state_file "$__name")
  __schema="$STATE_SCHEMA_DIR/${__name%.json}.schema"
  mkdir -p "$AH_STATE_DIR" 2>/dev/null || return 1
  __tmp="$__f.$$"
  __ts=$(date +%s)
  __body="\"v\":1,\"ts\":$__ts"
  for __kv in "$@"; do
    case "$__kv" in
      *=*) ;;
      *) echo "state_write: 参数必须是 key=value: $__kv" >&2; rm -f "$__tmp"; return 1 ;;
    esac
    __k=${__kv%%=*}; __v=${__kv#*=}
    case "$__k" in
      ''|*[!A-Za-z0-9_]*) echo "state_write: 非法 key: $__k" >&2; rm -f "$__tmp"; return 1 ;;
    esac
    __body="$__body,\"$__k\":\"$(_state_esc "$__v")\""
  done
  printf '{%s}\n' "$__body" > "$__tmp" || { rm -f "$__tmp"; return 1; }
  if [ -n "${STATE_SCHEMA_DIR:-}" ] && [ -f "$__schema" ]; then
    if ! state_check_file "$__tmp" "$__schema"; then
      rm -f "$__tmp"; return 1
    fi
  fi
  mv -f "$__tmp" "$__f" || { rm -f "$__tmp"; return 1; }
  return 0
}

state_valid() {
  local __name="$1" __f __schema
  __f=$(state_file "$__name")
  __schema="$STATE_SCHEMA_DIR/${__name%.json}.schema"
  state_check_file "$__f" "$__schema"
}

# 追加一条 JSONL 事件。detail 可含空格；换行/引号会被转义。
state_event() {
  local __ev="$1" __detail="${2-}"
  local __d __f __n
  __d=$(state_dir)
  mkdir -p "$__d" 2>/dev/null || return 0
  __f="$__d/events-$(date +%Y-%m-%d).jsonl"
  printf '{"v":1,"ts":%s,"event":"%s","detail":"%s"}\n' \
    "$(date +%s)" "$(_state_esc "$__ev")" "$(_state_esc "$__detail")" >> "$__f" 2>/dev/null || return 0
  __n=$(wc -l < "$__f" 2>/dev/null | tr -d ' ')
  case "$__n" in ''|*[!0-9]*) __n=0 ;; esac
  if [ "$__n" -gt 5000 ]; then
    tail -n 2500 "$__f" > "$__f.$$" 2>/dev/null && mv -f "$__f.$$" "$__f" 2>/dev/null
  fi
  find "$__d" -name 'events-*.jsonl' -mtime +2 -delete 2>/dev/null
  return 0
}

# 最新一条事件（JSON 原文）；没有则返回 1
state_last_event_json() {
  local __d __f
  __d=$(state_dir)
  __f=$(ls "$__d"/events-*.jsonl 2>/dev/null | sort | tail -1)
  [ -n "$__f" ] && [ -s "$__f" ] || return 1
  tail -n 1 "$__f"
}

# 最近 N 条事件，输出旧的 `ts|event|detail` 纯文本格式（WebUI 现有契约）。
state_events_legacy() {
  local __n="${1:-20}" __d
  __d=$(state_dir)
  cat "$__d"/events-*.jsonl 2>/dev/null | tail -n "$__n" | awk '
    {
      ts = ""; ev = ""; de = ""
      if (match($0, /"ts":[0-9]+/)) ts = substr($0, RSTART + 5, RLENGTH - 5)
      if (match($0, /"event":"([^"\\]|\\.)*"/)) {
        ev = substr($0, RSTART + 9, RLENGTH - 10)
        gsub(/\\"/, "\"", ev); gsub(/\\\\/, "\\", ev)
      }
      if (match($0, /"detail":"([^"\\]|\\.)*"/)) {
        de = substr($0, RSTART + 10, RLENGTH - 11)
        gsub(/\\"/, "\"", de); gsub(/\\\\/, "\\", de)
      }
      printf "%s|%s|%s\n", ts, ev, de
    }'
}

# 把全部状态文件合成一个 JSON（给 API / 调试 / 测试用）。
state_snapshot() {
  local __d __f __n __ev
  __d=$(state_dir)
  printf '{"v":1,"ts":%s' "$(date +%s)"
  for __n in daemon vpn tun net dns netctl integrity; do
    __f="$__d/$__n.json"
    [ -f "$__f" ] || continue
    printf ',"%s":%s' "$__n" "$(cat "$__f" 2>/dev/null)"
  done
  __ev=$(cat "$__d"/events-*.jsonl 2>/dev/null | tail -n 20 | awk '
    BEGIN { first = 1 }
    NF { if (!first) printf ","; first = 0; printf "%s", $0 }')
  if [ -n "$__ev" ]; then
    printf ',"events":[%s]' "$__ev"
  fi
  printf '}\n'
}

# 直接执行时的最小 CLI（方便测试/排查）
if [ "${0##*/}" = "state.sh" ] && [ "$#" -gt 0 ]; then
  case "$1" in
    get)    shift; state_get "$(state_file "$1")" "$2" ;;
    valid)  shift; state_valid "$1" ;;
    write)  shift; state_write "$@" ;;
    event)  shift; state_event "$@" ;;
    events) shift; state_events_legacy "${1:-20}" ;;
    snapshot) state_snapshot ;;
    *) echo "用法: state.sh get NAME KEY | valid NAME | write NAME k=v... | event EV [DETAIL] | events [N] | snapshot" >&2; exit 2 ;;
  esac
fi
