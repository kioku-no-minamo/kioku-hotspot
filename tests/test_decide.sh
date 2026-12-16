#!/system/bin/sh
# tests/test_decide.sh —— 决策表：vpn × dns × path × latch 的期望动作
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

D="sh $ROOT/tools/decide.sh"

# r = "fail_open,dns_failover,latch"
r() {
  local out
  out=$($D "$@" 2>/dev/null)
  printf '%s' "$out" | awk -F= '
    $1 == "fail_open" { fo = $2 }
    $1 == "dns_failover" { df = $2 }
    $1 == "latch" { la = $2 }
    END { printf "%s,%s,%s", fo, df, la }'
}
expect() { # name expected args...
  local name="$1" exp="$2"; shift 2
  local got; got=$(r "$@")
  t_eq "$got" "$exp" "$name"
}

# 健康：vpn up + 一切正常 → 不 fail-open，不切 DNS
expect "健康 up → 0,0,0" "0,0,0" vpn=up ts_ok=1 sb_ok=1 dns_up=1 dns_hint=0 path_fails=0 latch=0 down_for=0

# down 迟滞：未到 delay → 数据面不动，DNS 立刻切 5354
expect "down 5s<10s → 0,1,0（迟滞）" "0,1,0" vpn=down down_for=5 delay=10 ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=0
expect "down 10s>=10s → 1,1,1（fail-open）" "1,1,1" vpn=down down_for=10 delay=10 ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=0

# absent / unknown：立即 fail-open
expect "absent → 1,1,1" "1,1,1" vpn=absent ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=0
expect "unknown → 1,1,1" "1,1,1" vpn=unknown ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=0

# 进程死亡：立即 fail-open
expect "tunshare 死 → 1,1,1" "1,1,1" vpn=up ts_ok=0 sb_ok=1 dns_up=1 path_fails=0 latch=0
expect "sing-box 死 → 1,1,1" "1,1,1" vpn=up ts_ok=1 sb_ok=0 dns_up=1 path_fails=0 latch=0

# DNS 故障：数据面不动，DNS 切 5354
expect "dns_hint → 0,1,0" "0,1,0" vpn=up ts_ok=1 sb_ok=1 dns_up=1 dns_hint=1 path_fails=0 latch=0
expect "5353 不活 → 0,1,0" "0,1,0" vpn=up ts_ok=1 sb_ok=1 dns_up=0 dns_hint=0 path_fails=0 latch=0

# 客户端路径失败 ≥2 → fail-open
expect "path 失败 1 次 → 暂不切" "0,0,0" vpn=up ts_ok=1 sb_ok=1 dns_up=1 path_fails=1 latch=0
expect "path 失败 2 次 → 1,1,1" "1,1,1" vpn=up ts_ok=1 sb_ok=1 dns_up=1 path_fails=2 latch=0

# latch 迟滞：fail-open 后只有完全恢复才退出；down 未超时 + latch → 保持 fail-open
expect "latch=1 + up 全好 → 恢复 0,0,0" "0,0,0" vpn=up ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=1
expect "latch=1 + down 3s → 保持 1,1,1" "1,1,1" vpn=down down_for=3 delay=10 ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=1
expect "latch=1 + path 失败 → 保持 1,1,1" "1,1,1" vpn=up ts_ok=1 sb_ok=1 dns_up=1 path_fails=1 latch=1
expect "latch=1 + dns_hint（vpn up）→ 恢复数据面 0,1,0" "0,1,0" vpn=up ts_ok=1 sb_ok=1 dns_up=1 dns_hint=1 path_fails=0 latch=1

# 边界：非法数字被清洗（不崩、保守）
expect "非法 down_for → 0,1,0" "0,1,0" vpn=down down_for=abc delay=10 ts_ok=1 sb_ok=1 dns_up=1 path_fails=0 latch=0

t_summary
