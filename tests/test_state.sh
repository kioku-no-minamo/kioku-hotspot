#!/system/bin/sh
# tests/test_state.sh —— tools/state.sh：原子 JSON 状态、schema 校验、事件日志
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_state.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

export AH_STATE_DIR="$WORK/state"
export STATE_SCHEMA_DIR="$ROOT/conf/schema"
. "$ROOT/tools/state.sh"

NET_ARGS='vpn=up vpn_code=204 vpn_fails=0 vpn_why=generate_204=204 health_ts=123 dns_probe=ok dns_fails=0 dns_hint=0 dns_answer=1.1.1.1 dns_up=1 fail_open=0 dns_failover=0 fallback_dns=223.5.5.5 fallback_alive=1 path_ok=1 path_why=ok client_path=relay client_src=10.0.0.5 path_fails=0 vip_ok=1 vip_target=10.0.0.9 vip_checked=1 probe_ts=123'

# shellcheck disable=SC2086
state_write net $NET_ARGS; t_zero $? "合法 net.json 可写入"
t_file "$AH_STATE_DIR/net.json" "net.json 已生成"

t_eq "$(state_get "$AH_STATE_DIR/net.json" vpn)" "up" "state_get 取字符串"
t_eq "$(state_get "$AH_STATE_DIR/net.json" fail_open)" "0" "state_get 取数字/布尔"
t_eq "$(state_get "$AH_STATE_DIR/net.json" vpn_why)" "generate_204=204" "state_get 保留 = 与空格"
t_eq "$(state_get "$AH_STATE_DIR/net.json" v)" "1" "自动字段 v=1"
if state_valid net; then t_ok "state_valid 合法文件"; else t_bad "state_valid 合法文件"; fi

# 非法枚举：必须拒绝写入，且旧文件保持原值
cp "$AH_STATE_DIR/net.json" "$WORK/net.before"
state_write net ${NET_ARGS%%vpn=up*}vpn=bogus ${NET_ARGS#*vpn=up } >/dev/null 2>&1
t_nonzero $? "非法枚举被 schema 拒绝"
t_eq "$(state_get "$AH_STATE_DIR/net.json" vpn)" "up" "拒绝写入后旧状态不变"
cmp -s "$WORK/net.before" "$AH_STATE_DIR/net.json" && t_ok "拒绝写入是原子回滚（字节不变）" || t_bad "拒绝写入后文件被改"

# 未知字段 / 缺字段 / 类型错
state_write net vpn=up vpn_code=204 extra_field=1 >/dev/null 2>&1
t_nonzero $? "未知字段被拒绝"
state_write net vpn=up >/dev/null 2>&1
t_nonzero $? "缺少字段被拒绝"
state_write vpn want=1 state=on tun=tun0 table=tun0 tblid=1052 dns=198.19.255.254 ifaces=wlan2 lans=192.168.1.0/24 cfgfp=x mode=proxy reason= >/dev/null 2>&1
t_zero $? "vpn.json 可写入"
state_write vpn want=2 state=on tun=tun0 table=tun0 tblid=1052 dns=198.19.255.254 ifaces=wlan2 lans=192.168.1.0/24 cfgfp=x mode=proxy reason= >/dev/null 2>&1
t_nonzero $? "bool 字段只接受 0/1"

# 引号/反斜杠转义后仍能取回；JSON 语法合法（有 node 时）
state_write integrity ok=1 expected='a"b\c' actual=x missing=0 changed=0 extra=0 checked_ts=1 >/dev/null 2>&1
t_zero $? "含引号的值仍可写入"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" 'a"b\c' "引号/反斜杠往返一致"
if command -v node >/dev/null 2>&1; then
  node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' "$AH_STATE_DIR/integrity.json" 2>/dev/null
  t_zero $? "状态文件是合法 JSON（node 校验）"
else
  t_ok "跳过 node JSON 语法校验（无 node）"
fi

# 事件 JSONL + 旧格式兼容 + snapshot
state_event vpn_up "code=204 ok"
state_event 'dns_probe_fail' 'no answer from 192.168.1.1:5353'
state_event 'quote' 'a="b" c'
t_file "$AH_STATE_DIR/events-$(date +%Y-%m-%d).jsonl" "事件写入 JSONL"
LEG=$(state_events_legacy 5)
t_contains "|vpn_up|code=204 ok" "$LEG" "legacy events 保留旧 ts|event|detail 形状"
t_contains '|quote|a="b" c' "$LEG" "legacy events 正确反转义引号"
LAST=$(state_last_event_json)
t_contains '"event":"quote"' "$LAST" "state_last_event_json 返回最新事件"
SNAP=$(state_snapshot)
t_contains '"net":{' "$SNAP" "snapshot 内含 net 状态"
t_contains '"events":[' "$SNAP" "snapshot 内含最近事件"
t_contains '"vpn":"up"' "$SNAP" "snapshot 是合并后的单 JSON"
if command -v node >/dev/null 2>&1; then
  printf '%s' "$SNAP" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))' 2>/dev/null
  t_zero $? "snapshot 是合法 JSON"
fi

# 损坏文件必须被 state_valid 拒绝
printf 'not-json\n' > "$AH_STATE_DIR/net.json"
if state_valid net >/dev/null 2>&1; then t_bad "损坏 JSON 被 state_valid 拒绝"; else t_ok "损坏 JSON 被 state_valid 拒绝"; fi

t_summary
