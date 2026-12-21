#!/system/bin/sh
# tools/portfwd.sh —— 热点内的端口转发（LAN 客户端 → 手机某端口 → 内网某设备）
#
# 规则文件：$MODDIR/portfwd.conf，每行 `协议:监听端口>目标IP:目标端口`
#   tcp:8080>192.168.1.2:80
#   udp:5353>192.168.1.2:53
#
# 本脚本不写 iptables：只把解析后的意图写入 $AH_STATE_DIR/portfwd.json
# （schema: conf/schema/portfwd.schema），然后调用 netctl reconcile。
#   nat PREROUTING  → AHCTL_PFWD（--comment ahctl-pfwd，DNAT）
#   filter FORWARD  → AHCTL_FWD 最前（--comment ahctl-pfwd，ACCEPT；仍在 AH_PAUSE/AH_CLIENTS 之后）
# 旧版写入的无注释规则由 `netctl.sh cleanup-legacy` 按 /data/local/tmp/ah_portfwd.applied 清理。
#
# 使用：portfwd.sh apply | clear | list | add <规则> | del <序号> | test
# 环境变量（离线测试用）：PORTFWD_CONF（默认 $MODDIR/portfwd.conf）、AH_STATE_DIR、
#   STATE_SCHEMA_DIR、AH_LOG、NETCTL_SH。
MODDIR=$(cd "${0%/*}/.." && pwd)
[ -f "$MODDIR/config.conf" ] && . "$MODDIR/config.conf" 2>/dev/null

CONF=${PORTFWD_CONF:-$MODDIR/portfwd.conf}
LOG=${AH_LOG:-/data/local/tmp/auto_hotspot.log}
[ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state
[ -n "${STATE_SCHEMA_DIR:-}" ] || STATE_SCHEMA_DIR="$MODDIR/conf/schema"
NETCTL=${NETCTL_SH:-$MODDIR/tools/netctl.sh}
. "$MODDIR/tools/state.sh"

log() { echo "[$(date '+%m-%d %H:%M:%S')] [portfwd] $*" >> "$LOG"; }

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+): <[^>]*UP' \
    | head -1 | cut -d: -f2 | tr -d ' '
}

rules() { [ -f "$CONF" ] && grep -vE '^[[:space:]]*(#|$)' "$CONF"; }

# 解析一行 -> PROTO LPORT DIP DPORT
parse() {
  echo "$1" | awk -F'[:>]' 'NF>=4 {print $1, $2, $3, $4}'
}

valid_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_ip() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
append_line() {
  local f="$1" line="$2"
  [ -s "$f" ] && [ -n "$(tail -c 1 "$f" 2>/dev/null)" ] && printf '\n' >> "$f"
  printf '%s\n' "$line" >> "$f"
}

# 解析并校验 portfwd.conf，输出规范化后的有效规则（去重，保持顺序）：proto:lp>dip:dp
rule_lines() {
  local line proto lp dip dp
  [ -f "$CONF" ] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$CONF" 2>/dev/null | while IFS= read -r line; do
    set -- $(parse "$line")
    [ $# -lt 4 ] && continue
    proto=$1; lp=$2; dip=$3; dp=$4
    case "$proto" in tcp|udp) ;; *) continue ;; esac
    valid_port "$lp" || continue
    valid_ip "$dip" || continue
    valid_port "$dp" || continue
    printf '%s:%s>%s:%s\n' "$proto" "$lp" "$dip" "$dp"
  done | awk 'NF && !seen[$0]++'
}

# 意图里的 rules 字段：`tcp:8080>192.168.1.2:80;udp:5353>192.168.1.2:53`
collect_rules() {
  rule_lines | awk 'NF { printf "%s%s", (n++ ? ";" : ""), $0 }'
}

# 写意图；意图变化才 --force（否则交给 netctl 的 digest 节流/常规核验）。
write_reconcile() { # want iface rules
  local want="$1" ifc="$2" rl="$3" changed=1 ow="" oi="" orules=""
  if [ -f "$AH_STATE_DIR/portfwd.json" ]; then
    ow=$(state_get "$AH_STATE_DIR/portfwd.json" want 2>/dev/null)
    oi=$(state_get "$AH_STATE_DIR/portfwd.json" iface 2>/dev/null)
    orules=$(state_get "$AH_STATE_DIR/portfwd.json" rules 2>/dev/null)
    [ "$ow" = "$want" ] && [ "$oi" = "$ifc" ] && [ "$orules" = "$rl" ] && changed=0
  fi
  if ! state_write portfwd want="$want" iface="$ifc" rules="$rl"; then
    log "✗ portfwd intent write failed"
    return 1
  fi
  if [ "$changed" = "1" ]; then
    sh "$NETCTL" reconcile --force >/dev/null 2>&1 || { log "✗ netctl reconcile failed"; return 1; }
  else
    # 2.01：意图未变（changed=0）→ 跳过每轮 reconcile（旧版 daemon 每 30s 调 apply，即使
    # portfwd.json want=0 也跑一次 netctl reconcile ~0.6s + 脚本解析 ~0.6s，且与周期对账抢锁）。
    # 防漂移由 stabilityd 周期 reconcile / netwatch 事件兜底；变化时上面 --force 立即生效。
    :
  fi
  return 0
}

apply() {
  local ifc rl
  ifc=$(ap_iface)
  rl=$(collect_rules)
  if [ -z "$ifc" ] || [ -z "$rl" ]; then
    # 没热点接口或没有有效规则：撤掉旧转发（want=0），不留空 want=1 意图。
    write_reconcile 0 "" ""
    return $?
  fi
  write_reconcile 1 "$ifc" "$rl" || return 1
  log "port forwarding applied: $(printf '%s' "$rl" | tr ';' ' ')"
  return 0
}

clear() {
  write_reconcile 0 "" ""
}

list_rules() {
  local i=0 line eff
  if [ ! -f "$CONF" ] || [ -z "$(rules)" ]; then
    echo "（未配置端口转发）"
    echo "添加示例: portfwd.sh add tcp:8080>192.168.1.2:80"
    return 0
  fi
  echo "当前转发规则："
  while read -r line; do
    i=$((i+1)); printf "  %d) %s\n" "$i" "$line"
  done <<IN
$(rules)
IN
  echo
  echo "实际生效（netctl 管理：nat AHCTL_PFWD + filter AHCTL_FWD，需热点开启）："
  # 只读：不写规则，也不触发 reconcile。
  eff=$( { iptables -t nat -S AHCTL_PFWD 2>/dev/null
            iptables -t filter -S AHCTL_FWD 2>/dev/null | grep -F -- '--comment ahctl-pfwd'; } \
          | grep -F -- '--comment ahctl-pfwd' )
  if [ -n "$eff" ]; then
    printf '%s\n' "$eff" | sed 's/^/  /'
  else
    echo "  （无）"
  fi
}

add_rule() {
  [ -z "$1" ] && { echo "用法: portfwd.sh add tcp:8080>192.168.1.2:80" >&2; exit 2; }
  set -- $(parse "$1")
  [ $# -lt 4 ] && { echo "规则格式不对，应为 协议:监听端口>目标IP:目标端口" >&2; exit 2; }
  case "$1" in tcp|udp) ;; *) echo "协议只能是 tcp 或 udp" >&2; exit 2 ;; esac
  valid_port "$2" || { echo "监听端口必须在 1-65535" >&2; exit 2; }
  valid_ip "$3" || { echo "目标 IP 格式不对" >&2; exit 2; }
  valid_port "$4" || { echo "目标端口必须在 1-65535" >&2; exit 2; }
  touch "$CONF"
  grep -qxF "$(echo "$1:$2>$3:$4")" "$CONF" 2>/dev/null || append_line "$CONF" "$1:$2>$3:$4"
  echo "已添加: $1:$2>$3:$4"
  apply
}

del_rule() {
  local n=$1 i=0
  [ -f "$CONF" ] || { echo "没有规则"; return 0; }
  [ -z "$n" ] && { echo "用法: portfwd.sh del <序号>"; list_rules; exit 2; }
  awk -v n="$n" 'BEGIN{i=0} /^[[:space:]]*(#|$)/ {print; next} {i++; if(i!=n) print}' "$CONF" > "$CONF.t" && mv -f "$CONF.t" "$CONF"
  echo "已删除第 $n 条"
  apply
}

case "$1" in
  apply) apply ;;
  clear) clear ;;
  list|status) list_rules ;;
  add)
    shift
    # 支持两种写法：
    #   portfwd.sh add 'tcp:8080>192.168.1.2:80'     （整体加引号）
    #   portfwd.sh add tcp 8080 192.168.1.2 80        （空格分隔，避免 > 被 shell 吃掉）
    if [ $# -ge 4 ]; then add_rule "$1:$2>$3:$4"; else add_rule "$*"; fi ;;
  del) shift; del_rule "$1" ;;
  *)
    echo "用法: portfwd.sh apply|clear|list|add <规则>|del <序号>" >&2
    exit 2 ;;
esac
