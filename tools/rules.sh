#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# tools/rules.sh —— 分流规则库（增删改 + 渲染成 sing-box route 规则）
#
#   存储：<模块目录>/rules.tsv，一行一条，用 TAB 分隔：
#     id  enabled  action  domain  suffix  port  proto  note
#   action: vpn（强制走 VPN，出口 vpn）| direct（绕过 VPN 走蜂窝，出口 cn）| block（拒绝）
#   匹配：domain 精确域名 / suffix 域名后缀 / port（单值或逗号列表）/ proto（tcp|udp）
#   空字段 = 不限制，多个字段同时填 = 与关系。
#
#   本脚本只改 rules.tsv 与打印渲染结果，**不碰任何网络状态**；
#   真正下发由 tunshare 在渲染 sing-box 配置时完成（改完 2 秒内自动生效）。
#
#   用法：rules.sh list|count|json [cell]|add <action> <domain> <suffix> <port> <proto> <note>
#                  |del <id>|toggle <id>
set -u
MODDIR=$(cd "${0%/*}/.." && pwd)
F="$MODDIR/rules.tsv"
LOCK="$MODDIR/.rules.lock"

die() { echo "ERR $*" >&2; exit 2; }

lock() {
  local i=0
  while ! mkdir "$LOCK" 2>/dev/null; do
    i=$((i + 1)); [ "$i" -gt 20 ] && { rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null || die "lock busy"; }
    sleep 0.1
  done
}
unlock() { rmdir "$LOCK" 2>/dev/null; }
trap 'unlock' EXIT INT TERM

valid_host() { echo "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'; }
valid_ports() {
  [ -z "$1" ] && return 0
  echo "$1" | grep -Eq '^[0-9]{1,5}(,[0-9]{1,5}){0,4}$' || return 1
  local p
  for p in $(echo "$1" | tr ',' ' '); do
    [ "$p" -ge 1 ] 2>/dev/null && [ "$p" -le 65535 ] || return 1
  done
  return 0
}

# TSV → sing-box 规则 JSON（不含外层数组的方括号）。
# 第二个参数是蜂窝网卡名：没有它时 direct 规则无法表达，整条跳过。
render_json() {
  local cell="$1"
  [ -s "$F" ] || return 0
  awk -F'\t' -v CELL="$cell" '
    function q(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
    function portjson(p,   n, i, a, out) {
      if (p == "") return ""
      n = split(p, a, ",")
      if (n == 1) return "\"port\":" a[1] ","
      out = "\"port\":["
      for (i = 1; i <= n; i++) out = out (i > 1 ? "," : "") a[i]
      return out "],"
    }
    {
      if ($2 != "1") next
      act = $3
      if (act == "direct" && CELL == "") { skipped++; next }
      cond = ""
      if ($5 != "") cond = cond "\"domain_suffix\":[\"" q($5) "\"],"
      if ($4 != "") cond = cond "\"domain\":[\"" q($4) "\"],"
      cond = cond portjson($6)
      if ($7 != "") cond = cond "\"network\":\"" q($7) "\","
      if (cond == "") next                      # 没有任何匹配条件 = 不写（否则命中一切）
      sub(/,$/, "", cond)
      if (act == "block") obj = "{" cond ",\"action\":\"reject\"}"
      else obj = "{" cond ",\"outbound\":\"" (act == "direct" ? "cn" : "vpn") "\"}"
      out = out (out == "" ? "" : ",") obj
    }
    END { printf "%s", out }' "$F"
}

case "${1:-list}" in
  list)  [ -f "$F" ] && cat "$F"; exit 0 ;;
  count) [ -f "$F" ] && grep -c . "$F" || echo 0; exit 0 ;;
  json)  render_json "${2:-}"; exit 0 ;;
  add)
    action="${2:-}"; domain="${3:-}"; suffix="${4:-}"; ports="${5:-}"; proto="${6:-}"; note="${7:-}"
    case "$action" in vpn|direct|block) ;; *) die "action 只能是 vpn/direct/block" ;; esac
    [ -n "$domain$suffix$ports" ] || die "至少要有一个匹配条件（域名/后缀/端口）"
    [ -n "$domain" ] && { valid_host "$domain" || die "域名格式不对"; }
    [ -n "$suffix" ] && { valid_host "$suffix" || die "后缀格式不对"; }
    valid_ports "$ports" || die "端口格式不对（1-65535，最多 5 个，逗号分隔）"
    case "$proto" in ''|tcp|udp) ;; *) die "协议只能是 tcp/udp/空" ;; esac
    note=$(printf '%s' "$note" | tr '\t\n' '  ')
    lock
    [ -f "$F" ] || : > "$F"
    # 用 pid 保证同一秒内连加多条也不撞号（srand() 以秒为种子，不能用它）
    id="r$(date +%s)$$"
    printf '%s\t1\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$action" "$domain" "$suffix" "$ports" "$proto" "$note" >> "$F"
    unlock
    echo "$id"
    ;;
  del)
    id="${2:-}"; [ -n "$id" ] || die "缺少 id"
    lock
    [ -f "$F" ] && awk -F'\t' -v OFS='\t' -v ID="$id" '$1 != ID' "$F" > "$F.new" && mv -f "$F.new" "$F"
    unlock
    echo OK
    ;;
  toggle)
    id="${2:-}"; [ -n "$id" ] || die "缺少 id"
    lock
    awk -F'\t' -v OFS='\t' -v ID="$id" '$1 == ID { $2 = ($2 == "1" ? "0" : "1") } { print }' "$F" > "$F.new" \
      && mv -f "$F.new" "$F"
    unlock
    echo OK
    ;;
  *) echo "用法: rules.sh list|count|json [cell]|add ...|del <id>|toggle <id>" >&2; exit 2 ;;
esac
