#!/system/bin/sh
# tools/decide.sh —— VPN/DNS 决策表（纯函数，无副作用；docs/27 §P0-2）
#
# 把原来散在 stabilityd / tunshare 里的 if 链条收敛成一张可测试的表：
#   vpn ∈ {up, down, absent, unknown}   ×   DNS/hint/path 状态
#   → { fail_open, dns_failover, latch, note }
#
# 规则（与 docs/28-net-policy-ownership.md 的决策表一致）：
#   - hard（立刻 fail-open）：vpn=absent|unknown、tunshare 不活（ts_ok=0）、sing-box 不活
#     （sb_ok=0）、客户端路径连续失败（path_fails>=2）。
#   - vpn=down：先给 SB_FAILOPEN_DELAY 秒迟滞（数据面继续走 sb0），超时才 fail-open；
#     DNS 故障不迟滞（DNS 探针失败立即置 dns_failover 诊断位；1.78 起客户端 DNS 仍是 5353，
#     由 5353 内部上游 failover + stabilityd watchdog 重启处理，没有顶层 5354 规则）。
#   - latch：一旦 fail-open，必须等 vpn 回到 up 且 ts_ok/sb_ok/path 都恢复才清除，
#     避免边缘隧道 1 秒内来回抖。
#   - dns_failover：fail_open、vpn≠up、DNS 探针连续失败（hint）、5353 不活、路径失败，
#     任一成立就置 1。**仅诊断/UI**：1.78 起 netctl 不再据此生成 AHCTL_DNS_TOP，客户端
#     唯一 DNS 目标仍是 AHCTL_DNS→5353（proxy 不在时才由 netctl 按 base 优先级应急）。
#
# 用法：sh tools/decide.sh vpn=up down_for=0 delay=10 ts_ok=1 sb_ok=1 dns_up=1 dns_hint=0 path_fails=0 latch=0
# 输出：fail_open=0|1 / dns_failover=0|1 / latch=0|1 / note=...

vpn=unknown
down_for=0
delay=10
ts_ok=0
sb_ok=0
dns_up=0
dns_hint=0
path_fails=0
latch=0

for arg in "$@"; do
  case "$arg" in
    vpn=*)        vpn=${arg#vpn=} ;;
    down_for=*)   down_for=${arg#down_for=} ;;
    delay=*)      delay=${arg#delay=} ;;
    ts_ok=*)      ts_ok=${arg#ts_ok=} ;;
    sb_ok=*)      sb_ok=${arg#sb_ok=} ;;
    dns_up=*)     dns_up=${arg#dns_up=} ;;
    dns_hint=*)   dns_hint=${arg#dns_hint=} ;;
    path_fails=*) path_fails=${arg#path_fails=} ;;
    latch=*)      latch=${arg#latch=} ;;
    *) echo "decide.sh: 未知参数: $arg" >&2; exit 2 ;;
  esac
done

# 数字清洗：非法值按保守默认
case "$down_for" in ''|*[!0-9]*) down_for=0 ;; esac
case "$delay" in ''|*[!0-9]*) delay=10 ;; esac
case "$path_fails" in ''|*[!0-9]*) path_fails=0 ;; esac
case "$dns_hint" in 0|1) ;; *) dns_hint=0 ;; esac
case "$latch" in 0|1) ;; *) latch=0 ;; esac
case "$ts_ok" in 0|1) ;; *) ts_ok=0 ;; esac
case "$sb_ok" in 0|1) ;; *) sb_ok=0 ;; esac
case "$dns_up" in 0|1) ;; *) dns_up=0 ;; esac

hard=0
hard_why=""
case "$vpn" in
  absent)  hard=1; hard_why="vpn=absent" ;;
  unknown) hard=1; hard_why="vpn=unknown" ;;
  up|down) ;;
  *)       hard=1; hard_why="vpn=${vpn:-?}(invalid)"; vpn=unknown ;;
esac
if [ "$hard" = 0 ] && [ "$ts_ok" != 1 ]; then hard=1; hard_why="tunshare_dead"; fi
if [ "$hard" = 0 ] && [ "$sb_ok" != 1 ]; then hard=1; hard_why="singbox_dead"; fi
if [ "$hard" = 0 ] && [ "$path_fails" -ge 2 ]; then hard=1; hard_why="client_path_wrong($path_fails)"; fi

timed=0
if [ "$hard" = 0 ] && [ "$vpn" = "down" ] && [ "$down_for" -ge "$delay" ]; then timed=1; fi

if [ "$hard" = 1 ]; then
  fo=1; latch_next=1; note="fail_open:$hard_why"
elif [ "$timed" = 1 ]; then
  fo=1; latch_next=1; note="fail_open:vpn_down>=${delay}s"
elif [ "$latch" = 1 ]; then
  if [ "$vpn" = "up" ] && [ "$ts_ok" = 1 ] && [ "$sb_ok" = 1 ] && [ "$path_fails" -lt 1 ]; then
    fo=0; latch_next=0; note="recovered"
  else
    fo=1; latch_next=1; note="fail_open:latch(vpn=$vpn path_fails=$path_fails)"
  fi
else
  fo=0; latch_next=0
  if [ "$vpn" = "down" ]; then note="hold:vpn_down(${down_for}/${delay}s)"; else note="ok"; fi
fi

dnsfo=0
if [ "$fo" = 1 ] || [ "$vpn" != "up" ] || [ "$dns_hint" = 1 ] || [ "$dns_up" != 1 ] || [ "$path_fails" -ge 2 ]; then
  dnsfo=1
fi

printf 'fail_open=%s\n' "$fo"
printf 'dns_failover=%s\n' "$dnsfo"
printf 'latch=%s\n' "$latch_next"
printf 'note=%s\n' "$note"
exit 0
