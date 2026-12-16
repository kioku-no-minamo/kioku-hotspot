#!/system/bin/sh
# tools/smoke.sh —— 部署前后的冒烟测试（只读，不改任何东西）
#
# 用法：
#   sh tools/smoke.sh                # 静态检查当前模块目录
#   sh tools/smoke.sh --root DIR     # 静态检查一个暂存目录（部署前）
#   sh tools/smoke.sh --live         # 静态 + 运行时一致性检查（部署后，需 root）
#
# 背景：2026-12-06 的热点断网事故是「dns.pid 跨重启被别的进程复用」导致的，
# 语法检查完全发现不了；所以除了 sh -n / 文件完整性，--live 还会核对
# pid ↔ cmdline、DNS 劫持目标 ↔ 实际监听、dnsmasq 是否在空转。
# 退出码：0 = 全部通过，1 = 有失败项。
set -u

SELF=${0%/*}
ROOT=$(cd "$SELF/.." 2>/dev/null && pwd)
LIVE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT=${2:-}; shift 2 ;;
    --live) LIVE=1; shift ;;
    *) echo "用法: smoke.sh [--root DIR] [--live]" >&2; exit 2 ;;
  esac
done

pass=0
fail=0
ok()   { pass=$((pass + 1)); printf '  ✓ %s\n' "$*"; }
bad()  { fail=$((fail + 1)); printf '  ✗ %s\n' "$*"; }
warn() { printf '  ! %s\n' "$*"; }

[ -n "${ROOT:-}" ] && [ -d "$ROOT" ] || { echo "!! 目录不存在: ${ROOT:-<空>}"; exit 1; }

# ---------------------------------------------------------------- 静态检查
echo "== 静态检查: $ROOT"

for f in module.prop daemon.sh service.sh post-fs-data.sh vpnshare.sh \
         customize.sh uninstall.sh config.conf.example; do
  if [ -f "$ROOT/$f" ]; then ok "$f"; else bad "缺 $f"; fi
done

for f in webroot/index.html webroot/api.sh portal/index.html \
         getloc/classes.dex tether/classes.dex conf/cn-domains.txt; do
  if [ -f "$ROOT/$f" ]; then ok "$f"; else bad "缺 $f"; fi
done

if [ -f "$ROOT/conf/cn-domains.txt" ]; then
  n=$(grep -vcE '^[[:space:]]*(#|$)' "$ROOT/conf/cn-domains.txt" 2>/dev/null)
  [ "${n:-0}" -ge 50 ] && ok "国内域名库 $n 条" || bad "国内域名库条目过少（$n）"
fi

for t in ah restart status netmon vpn clients forceap portal stats backup proxy_keepalive stabilityd stabilityd-super stabilityd-guard netwatch stability-test; do
  if [ -f "$ROOT/tools/$t.sh" ]; then ok "tools/$t.sh"; else bad "缺 tools/$t.sh"; fi
done

# 所有 shell 脚本过一遍语法（部署前最便宜的一关）
for f in "$ROOT"/*.sh "$ROOT"/tools/*.sh "$ROOT"/webroot/*.sh; do
  [ -f "$f" ] || continue
  name=${f#$ROOT/}
  if sh -n "$f" 2>/dev/null; then
    ok "sh -n $name"
  else
    bad "sh -n $name（语法错误）"
  fi
done

# 配置能被 source（不校验业务值，只看有没有把 shell 写坏）
for c in config.conf config.conf.example; do
  [ -f "$ROOT/$c" ] || continue
  if ( . "$ROOT/$c" ) >/dev/null 2>&1; then
    ok "$c 可解析"
  else
    bad "$c 无法被 sh source"
  fi
done

# WebUI 构建产物：index.html 引用的 assets 必须都在
if [ -f "$ROOT/webroot/index.html" ]; then
  refs=$(grep -o 'assets/[A-Za-z0-9._-]*' "$ROOT/webroot/index.html" 2>/dev/null | sort -u)
  if [ -z "$refs" ]; then
    bad "webroot/index.html 没有 assets/ 引用（可能是旧单文件版）"
  else
    missing=0
    for a in $refs; do
      [ -f "$ROOT/webroot/$a" ] || { bad "index.html 引用了不存在的 webroot/$a"; missing=1; }
    done
    [ "$missing" = 0 ] && ok "webroot 资源引用完整"
  fi
fi

# 管道卫生：`… | grep -q` 的读端会提前退出，写端大（4KB+ cmdline、dumpsys、pm list）
# 时可能在真机上互等——stabilityd 因此停摆过 21 分钟，客户端被永久钉在直连。
# 统一用 case 匹配（或读文件），见 docs/24-pipe-sweep.md。
# 允许 -x / -E：写端是 echo/printf 的单次小写入，塞得进管道缓冲，不会互等。
pipe_bad=$(grep -hE '\|[[:space:]]*grep -[a-zA-Z]*q' "$ROOT"/*.sh "$ROOT"/tools/*.sh "$ROOT"/webroot/*.sh 2>/dev/null \
  | grep -vE '\|[[:space:]]*grep -[a-zA-Z]*[xE]' | grep -vE '^[[:space:]]*#' | wc -l | tr -d ' ')
if [ "$pipe_bad" = 0 ]; then
  ok "没有提前退出的 grep -q 管道（统一用 case 匹配）"
else
  bad "还有 $pipe_bad 处提前退出的 grep -q 管道，写端可能被互等"
fi

# 回归（2026-12-15）：lans 的规范形式。多接口（wlan2 + rndis0）时两个来源的顺序不同，
# 顺序敏感比较会判成 "lans changed" → 每 30s 全量重下发 → 客户端反复断流。
# 要求：同样一组网段（乱序/重复）规范化后结果一致，且 apply / ensure 共用 vs_lans_norm。
lans_norm_src=$(sed -n '/^vs_lans_norm()/,/^}/p' "$ROOT/vpnshare.sh" 2>/dev/null)
lans_norm_ok=0
if [ -n "$lans_norm_src" ]; then
  a=$(sh -c "$lans_norm_src
vs_lans_norm '10.216.160.0/24 192.168.1.0/24 10.46.198.0/24'")
  b=$(sh -c "$lans_norm_src
vs_lans_norm '10.216.160.0/24 10.46.198.0/24 192.168.1.0/24'")
  c=$(sh -c "$lans_norm_src
vs_lans_norm '10.46.198.0/24 10.216.160.0/24 192.168.1.0/24 10.46.198.0/24'")
  [ -n "$a" ] && [ "$a" = "$b" ] && [ "$a" = "$c" ] && lans_norm_ok=1
fi
n_norm=$(grep -c 'vs_lans_norm' "$ROOT/vpnshare.sh" 2>/dev/null)
if [ "$lans_norm_ok" = 1 ] && [ "${n_norm:-0}" -ge 4 ]; then
  ok "lans 规范化回归：多接口乱序/重复 → 同一结果，且 apply/ensure 共用 vs_lans_norm"
else
  bad "lans 规范化回归：多接口乱序结果不一致或没共用 vs_lans_norm（ok=$lans_norm_ok n=${n_norm:-0}）"
fi

# 宽屏适配：底栏在 ≥600px 要变成左侧导航栏，样式表里必须有这条媒体查询
wide_css=$(ls "$ROOT"/webroot/assets/style-*.css 2>/dev/null | head -1)
if [ -n "$wide_css" ] && grep -q 'min-width:600px' "$wide_css" && grep -q -- '--rail-width' "$wide_css"; then
  ok "宽屏媒体查询在（底部导航栏 → 侧边导航栏）"
else
  bad "样式里缺少宽屏媒体查询（平板/横屏会挤成手机布局）"
fi

for b in /system/bin/iptables /system/bin/ip; do
  [ -x "$b" ] && ok "$b" || bad "缺 $b（模块运行时依赖）"
done
[ -x /system/bin/dnsmasq ] && ok "/system/bin/dnsmasq" \
  || warn "没有 /system/bin/dnsmasq：域名统计的 DNS 代理起不来（L0/域名日志不受影响）"

# ---------------------------------------------------------------- 运行时检查
if [ "$LIVE" = "1" ]; then
  echo "== 运行时检查"
  if [ "$(id -u 2>/dev/null)" != "0" ]; then
    warn "非 root，跳过运行时检查（用 su 跑 --live）"
  else
    PIDF=/data/local/tmp/auto_hotspot.pid
    DPID=""
    if [ -f "$PIDF" ]; then DPID=$(cat "$PIDF" 2>/dev/null); fi
    if [ -n "$DPID" ] && kill -0 "$DPID" 2>/dev/null \
       && case "$(cat "/proc/$DPID/cmdline" 2>/dev/null | tr '\0' ' ')" in *'daemon.sh'*) true;; *) false;; esac; then
      ok "守护运行中 pid=$DPID"
    else
      bad "守护没在跑（pid 文件: ${DPID:-空}）"
    fi

    # DNS 劫持目标 ↔ 实际监听
    DNSPID=/data/local/tmp/ah_net/dns.pid
    target=$(iptables -t nat -S PREROUTING 2>/dev/null \
      | grep -F -- '--comment autohs-vpn' | grep 'dport 53' \
      | sed -n 's/.*--to-destination \([^ ]*\).*/\1/p' | head -1)
    if [ -z "$target" ]; then
      warn "PREROUTING 里没有 DNS 劫持规则（VPN 共享可能没下发）"
    else
      ok "DNS 劫持目标 $target"
      case "$target" in
        *:5353)
          # 指向本机代理时，代理必须真的活着且真的在监听
          p=""
          [ -f "$DNSPID" ] && p=$(cat "$DNSPID" 2>/dev/null)
          if [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
             && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'dnsmasq'*) true;; *) false;; esac; then
            ok "dns.pid → dnsmasq (pid=$p)"
            port_hex=$(printf '%04X' 5353)
            if command -v ss >/dev/null 2>&1; then
case "$(ss -lun 2>/dev/null)" in *':5353 '*) true;; *) false;; esac && ok "5353 正在监听" || bad "5353 没有监听（客户端 DNS 会被黑洞）"
            elif grep -qi ":$port_hex " /proc/net/udp 2>/dev/null; then
              ok "5353 正在监听"
            else
              bad "5353 没有监听（客户端 DNS 会被黑洞）"
            fi
            a=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null)
            sleep 2
            b=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null)
            if [ -n "$a" ] && [ -n "$b" ]; then
              d=$((b - a))
              if [ "$d" -lt 100 ]; then ok "dnsmasq CPU ${d} ticks/2s"
              else bad "dnsmasq CPU ${d} ticks/2s（疑似 stdin 空转）"; fi
            fi
          else
            bad "DNS 指向本机代理，但 dns.pid 不是活着的 dnsmasq（${p:-空}）"
          fi
          ;;
        *)
          warn "DNS 直连模式（$target），本机代理未参与"
          ;;
      esac
    fi

    # stabilityd：1 秒守护 + 蜂窝 DNS 备用实例
    sp=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
    if [ -n "$sp" ] && [ -d "/proc/$sp" ] \
       && case "$(cat "/proc/$sp/cmdline" 2>/dev/null | tr '\0' ' ')" in *"stabilityd"*) true;; *) false;; esac; then
      ok "stabilityd 运行中 (pid=$sp)"
    else
      warn "stabilityd 未运行（1 秒级 fail-open 不可用）"
    fi
    cp=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
    if [ -n "$cp" ] && [ -d "/proc/$cp" ] \
       && case "$(cat "/proc/$cp/cmdline" 2>/dev/null | tr '\0' ' ')" in *'port=5354'*) true;; *) false;; esac; then
      ok "DNS 备用实例 5354 运行中"
      a=$(awk '{print $14 + $15}' "/proc/$cp/stat" 2>/dev/null)
      sleep 1
      b=$(awk '{print $14 + $15}' "/proc/$cp/stat" 2>/dev/null)
      if [ -n "$a" ] && [ -n "$b" ]; then
        d=$((b - a))
        if [ "$d" -lt 50 ]; then ok "5354 CPU ${d} ticks/1s"
        else bad "5354 CPU ${d} ticks/1s（疑似 stdin 空转/耗电）"; fi
      fi
    else
      warn "DNS 备用实例 5354 未运行"
    fi
    if [ -f /data/local/tmp/vpn.health ]; then
      hs=$(sed -n 's/^state=//p' /data/local/tmp/vpn.health | tail -1)
      case "$hs" in
        up) ok "VPN 健康探测 state=up" ;;
        *)  warn "VPN 健康探测 state=${hs:-?}" ;;
      esac
    else
      warn "缺 vpn.health（stabilityd 可能未运行）"
    fi

    if case "$(iptables -t nat -S PREROUTING 2>/dev/null)" in *'--comment autohs-vpn'*) true;; *) false;; esac; then
      ok "VPN 共享规则存在"
case "$(ip rule 2>/dev/null)" in *"20400:"*) true;; *) false;; esac && ok "ip rule 20400（LAN 例外）" || warn "缺 ip rule 20400"
      if [ -f /data/local/tmp/tunshare.failopen ]; then
        warn "VPN 数据面假死：fail-open 生效（客户端直连 + DNS 兜底）"
      fi
case "$(ip rule 2>/dev/null)" in *"20450:"*) true;; *) false;; esac && ok "ip rule 20450（进 tunshare）" || warn "缺 ip rule 20450（fail-open 或未接管）"
      if ip link 2>/dev/null | grep -qE ': (tun|wg|ppp|tap)[0-9a-zA-Z_]*:'; then
case "$(ip rule 2>/dev/null)" in *"20500:"*) true;; *) false;; esac && ok "ip rule 20500（兜底/进隧道）" || bad "缺 ip rule 20500（客户端流量不进隧道）"
      else
        # VPN 未连接时 20500 本来就不该在；客户端由 tunshare/直连兜底
        warn "VPN 未连接：20500 未下发（客户端走直连）"
      fi
    else
      warn "没有 autohs-vpn 规则（VPN 共享未开启或未下发）"
    fi
  fi
fi

# ---------------------------------------------------------------- 汇总
echo
if [ "$fail" -eq 0 ]; then
  echo "结果: 通过 $pass 项，失败 0 项 ✓"
  exit 0
fi
echo "结果: 通过 $pass 项，失败 $fail 项 ✗"
exit 1
