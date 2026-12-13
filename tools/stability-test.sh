#!/system/bin/sh
# 稳定性门禁（P1）：注入单点故障，验证恢复时间。
# 会短暂断网，只在明确执行 --yes 时运行。
#
# 用法：sh tools/stability-test.sh --yes

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ✓ %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$*"; }
warn(){ printf '  ! %s\n' "$*"; }

[ "${1:-}" = "--yes" ] || { echo "会短暂断网；确认请用: sh $0 --yes"; exit 2; }
[ -f /data/local/tmp/stabilityd.pid ] || { echo "stabilityd 未运行，先启动模块"; exit 1; }

wait_gone() { # pattern timeout
  local pat="$1" t="${2:-5}" i=0
  while [ "$i" -lt "$t" ]; do
case "$(ip rule 2>/dev/null)" in *"$pat"*) true;; *) false;; esac || { echo "$i"; return 0; }
    i=$((i+1)); sleep 1
  done
  echo "$i"; return 1
}
wait_present() {
  local pat="$1" t="${2:-10}" i=0
  while [ "$i" -lt "$t" ]; do
case "$(ip rule 2>/dev/null)" in *"$pat"*) true;; *) false;; esac && { echo "$i"; return 0; }
    i=$((i+1)); sleep 1
  done
  echo "$i"; return 1
}
wait_pid() { # pidfile timeout
  local f="$1" t="${2:-8}" i=0 p
  while [ "$i" -lt "$t" ]; do
    p=$(cat "$f" 2>/dev/null)
    if [ -n "$p" ] && [ -d "/proc/$p" ]; then echo "$i"; return 0; fi
    i=$((i+1)); sleep 1
  done
  echo "$i"; return 1
}

echo "== 1. kill sing-box =="
killall sing-box 2>/dev/null
if t=$(wait_gone '^20450:' 3); then ok "20450 撤销 ${t}s（目标 ≤3s）"; else bad "20450 未在 3s 内撤销"; fi
if t=$(wait_present '^20450:' 15); then ok "20450 恢复 ${t}s（目标 ≤15s）"; else bad "20450 未在 15s 内恢复"; fi

echo "== 2. kill tunshare =="
p=$(cat /data/local/tmp/tunshare.pid 2>/dev/null)
[ -n "$p" ] && kill -9 "$p" 2>/dev/null
rm -f /data/local/tmp/tunshare.pid
if t=$(wait_gone '^20450:' 3); then ok "20450 撤销 ${t}s（目标 ≤3s）"; else bad "20450 未在 3s 内撤销"; fi
if t=$(wait_present '^20450:' 8); then ok "tunshare 恢复 ${t}s（目标 ≤8s）"; else bad "tunshare 未在 8s 内恢复"; fi

echo "== 3. kill dnsmasq 5353 =="
p=$(cat /data/local/tmp/ah_net/dns.pid 2>/dev/null)
[ -n "$p" ] && kill -9 "$p" 2>/dev/null
i=0; top=0
while [ "$i" -lt 4 ]; do
case "$(iptables -t nat -S PREROUTING 2>/dev/null)" in *'--comment ahs-dns-fb'*) true;; *) false;; esac && { top=1; break; }
  i=$((i+1)); sleep 1
done
[ "$top" = 1 ] && ok "DNS 备用 DNAT 生效 ${i}s（目标 ≤3s）" || bad "DNS 备用 DNAT 未生效"
if t=$(wait_pid /data/local/tmp/ah_net/dns.pid 20); then ok "5353 恢复 ${t}s（目标 ≤20s）"; else bad "5353 未在 20s 内恢复"; fi
i=0; while [ "$i" -lt 5 ]; do
case "$(iptables -t nat -S PREROUTING 2>/dev/null)" in *'--comment ahs-dns-fb'*) true;; *) false;; esac || { ok "备用 DNAT 撤销 ${i}s"; break; }
  i=$((i+1)); sleep 1
done
[ "$i" -ge 5 ] && warn "备用 DNAT 仍未撤销（检查 health/5353）"

echo "== 4. kill stabilityd 子进程 =="
p=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
old="$p"
[ -n "$p" ] && kill -9 "$p" 2>/dev/null
i=0; new=""
while [ "$i" -lt 5 ]; do
  new=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
  [ -n "$new" ] && [ "$new" != "$old" ] && [ -d "/proc/$new" ] && break
  i=$((i+1)); sleep 1
done
[ -n "$new" ] && [ "$new" != "$old" ] && ok "stabilityd 重启 ${i}s（目标 ≤3s）" || bad "stabilityd 未在 3s 内重启"

echo "== 5. kill stabilityd-super =="
old=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
[ -n "$old" ] && kill -9 "$old" 2>/dev/null
i=0; new=""
while [ "$i" -lt 5 ]; do
  new=$(cat /data/local/tmp/stabilityd.super.pid 2>/dev/null)
  [ -n "$new" ] && [ "$new" != "$old" ] && [ -d "/proc/$new" ] && break
  i=$((i+1)); sleep 1
done
[ -n "$new" ] && [ "$new" != "$old" ] && ok "super 重启 ${i}s（目标 ≤3s）" || bad "super 未在 3s 内重启"

echo "== 结果：通过 $PASS，失败 $FAIL =="
[ "$FAIL" = 0 ]
