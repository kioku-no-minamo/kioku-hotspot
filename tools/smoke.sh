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

# 状态工具（--live 用 state_valid/state_get；静态检查时只 source 不执行）
MODDIR=$ROOT
[ -f "$ROOT/tools/state.sh" ] && STATE_SCHEMA_DIR="$ROOT/conf/schema" . "$ROOT/tools/state.sh"

# ---------------------------------------------------------------- 静态检查
echo "== 静态检查: $ROOT"

for f in module.prop daemon.sh service.sh post-fs-data.sh vpnshare.sh \
         customize.sh uninstall.sh config.conf.example; do
  if [ -f "$ROOT/$f" ]; then ok "$f"; else bad "缺 $f"; fi
done

for f in webroot/index.html webroot/api.sh portal/index.html \
         getloc/classes.dex getbeacon/classes.dex setsoftap/classes.dex tether/classes.dex \
         conf/cn-domains.txt conf/config.schema.tsv conf/service.d/99-auto-hotspot-integrity.sh \
         docs/28-net-policy-ownership.md; do
  if [ -f "$ROOT/$f" ]; then ok "$f"; else bad "缺 $f"; fi
done

# 状态 schema（版本化 JSON 快照的契约；state_write 按它校验）
for s in daemon vpn tun net dns netctl integrity portfwd vip; do
  if [ -f "$ROOT/conf/schema/$s.schema" ]; then ok "conf/schema/$s.schema"; else bad "缺 conf/schema/$s.schema"; fi
done

if [ -f "$ROOT/conf/cn-domains.txt" ]; then
  n=$(grep -vcE '^[[:space:]]*(#|$)' "$ROOT/conf/cn-domains.txt" 2>/dev/null)
  [ "${n:-0}" -ge 50 ] && ok "国内域名库 $n 条" || bad "国内域名库条目过少（$n）"
fi

for t in ah restart status netmon vpn clients forceap portal stats backup proxy_keepalive \
         stabilityd netwatch stability-test netctl netlib state decide supervisor cpuwatch drill manifest \
         vipmap portfwd config-validate; do
  if [ -f "$ROOT/tools/$t.sh" ]; then ok "tools/$t.sh"; else bad "缺 tools/$t.sh"; fi
done

# 旧的三层 stabilityd 监督脚本已被 supervisor 取代；还留着说明升级不完整
for t in stabilityd-super stabilityd-guard; do
  if [ -f "$ROOT/tools/$t.sh" ]; then bad "旧监督脚本 tools/$t.sh 仍在（应由 tools/supervisor.sh 取代）"; else ok "旧监督脚本 tools/$t.sh 已移除"; fi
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

# 配置 schema（docs/27 P2 / docs/29 §5.4）：example 全量 strict；运行时 config 缺键允许。
# 运行时可能带用户追加的键/重复键（CPU_WATCH），所以只用 --quiet（error 才失败，warning 不阻塞）。
if [ -f "$ROOT/tools/config-validate.sh" ] && [ -f "$ROOT/conf/config.schema.tsv" ]; then
  _cfgv_out=$(sh "$ROOT/tools/config-validate.sh" --example --strict --quiet 2>&1); _cfgv_rc=$?
  if [ "$_cfgv_rc" -eq 0 ]; then
    ok "config.conf.example 通过 config schema（strict）"
  else
    bad "config.conf.example 未通过 config schema（sh tools/config-validate.sh --example --strict）"
    [ -n "$_cfgv_out" ] && printf '%s\n' "$_cfgv_out" | head -n 8 | sed 's/^/      /'
  fi
  if [ -f "$ROOT/config.conf" ]; then
    _cfgv_out=$(sh "$ROOT/tools/config-validate.sh" --file "$ROOT/config.conf" --quiet 2>&1); _cfgv_rc=$?
    if [ "$_cfgv_rc" -eq 0 ]; then
      ok "config.conf 通过 config schema（运行时；缺键/未知键不阻塞）"
    else
      bad "config.conf 未通过 config schema（sh tools/config-validate.sh --quiet）"
      [ -n "$_cfgv_out" ] && printf '%s\n' "$_cfgv_out" | head -n 8 | sed 's/^/      /'
    fi
  fi
else
  bad "缺 tools/config-validate.sh 或 conf/config.schema.tsv"
fi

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
# 整改后探测/规范化统一在 tools/netlib.sh（nl_lans_norm / nl_all_lans），vpnshare/tunshare/
# stabilityd/netctl 共用同一份；这里只验证规范形式仍稳定且确实只此一处实现。
lans_norm_src=$(sed -n '/^nl_lans_norm()/,/^}/p' "$ROOT/tools/netlib.sh" 2>/dev/null)
lans_norm_ok=0
if [ -n "$lans_norm_src" ]; then
  a=$(sh -c "$lans_norm_src
nl_lans_norm '10.216.160.0/24 192.168.1.0/24 10.46.198.0/24'")
  b=$(sh -c "$lans_norm_src
nl_lans_norm '10.216.160.0/24 10.46.198.0/24 192.168.1.0/24'")
  c=$(sh -c "$lans_norm_src
nl_lans_norm '10.46.198.0/24 10.216.160.0/24 192.168.1.0/24 10.46.198.0/24'")
  [ -n "$a" ] && [ "$a" = "$b" ] && [ "$a" = "$c" ] && lans_norm_ok=1
fi
n_old_norm=$(grep -l 'vs_lans_norm' "$ROOT"/*.sh "$ROOT"/tools/*.sh 2>/dev/null | grep -v 'tools/smoke.sh' | wc -l | tr -d ' ')
if [ "$lans_norm_ok" = 1 ] && [ "${n_old_norm:-0}" = 0 ]; then
  ok "lans 规范化回归：多接口乱序/重复 → 同一结果；实现统一在 netlib（无旧 vs_lans_norm 副本）"
else
  bad "lans 规范化回归：结果不一致，或仍有旧 vs_lans_norm 副本（ok=$lans_norm_ok old=$n_old_norm）"
fi

# 单一写入者门禁（docs/27 P0-1 / docs/28）：客户端网络策略只由 netctl 写。
# 这些文件里不允许出现 iptables 的 A/I/D/F/N/X、ip rule add/del、ip route replace/flush/add/del。
# portfwd/vipmap 已收口为写意图 JSON（portfwd.json/vip.json）+ netctl reconcile，也在门禁内。
write_bad=""
for f in vpnshare.sh tunshare.sh tools/stabilityd.sh tools/netmon.sh tools/netwatch.sh tools/vipmap.sh tools/portfwd.sh; do
  [ -f "$ROOT/$f" ] || continue
  # 只看真正的命令段：管道/分号/&& 之后的内容不算这条命令的参数
  # （否则 `iptables -S X | grep -F ...` 会把 grep -F 误判成 iptables -F）。
  hit=$(sed 's/#.*$//' "$ROOT/$f" 2>/dev/null | awk '
    { seg = $0; sub(/\|.*/, "", seg); sub(/;.*/, "", seg); sub(/&&.*/, "", seg); sub(/\|\|.*/, "", seg)
      h = 0
      if (seg ~ /(^|[[:space:]])(iptables|ip6tables)[[:space:]]/ && seg ~ /[[:space:]]-(A|I|D|F|N|X)([[:space:]]|$)/) h = 1
      if (seg ~ /(^|[[:space:]])ip([[:space:]]+-[46])?[[:space:]]+rule[[:space:]]+(add|del)([[:space:]]|$)/) h = 1
      if (seg ~ /(^|[[:space:]])ip([[:space:]]+-[46])?[[:space:]]+route[[:space:]]+(replace|flush|add|del)([[:space:]]|$)/) h = 1
      if (h) print FNR
    }' | head -3)
  [ -n "$hit" ] && write_bad="$write_bad $f($(printf '%s' "$hit" | head -1))"
done
if [ -z "$write_bad" ]; then
  ok "网络策略单一写入者：vpnshare/tunshare/stabilityd/netmon/netwatch/portfwd/vipmap 无直接 iptables/ip rule/route 写入"
else
  bad "发现 netctl 之外的策略写入者:$write_bad（应改为写 state + netctl reconcile）"
fi

# 旧状态文件（存在即信号）不应再被核心组件读写（被删/迁移）
legacy_bad=""
for f in vpnshare.sh tunshare.sh tools/stabilityd.sh tools/netmon.sh tools/netwatch.sh; do
  [ -f "$ROOT/$f" ] || continue
  code=$(sed 's/#.*$//' "$ROOT/$f" 2>/dev/null)
  hit=$(printf '%s\n' "$code" | grep -nE 'vpn\.health|tunshare\.failopen|auto_hotspot\.vpn([^.]|$)' | head -1)
  [ -n "$hit" ] && legacy_bad="$legacy_bad $f($(printf '%s' "$hit" | cut -d: -f1))"
done
if [ -z "$legacy_bad" ]; then
  ok "旧状态文件已退场：核心组件不读写 vpn.health / tunshare.failopen / auto_hotspot.vpn"
else
  bad "核心组件仍引用旧状态文件:$legacy_bad（应为 ah_state/*.json）"
fi

# 监督层收敛：service.sh 直接 exec supervisor；旧 guard/super/daemon guard 不再存在
if grep -qE 'exec .*tools/supervisor\.sh"? run' "$ROOT/service.sh" 2>/dev/null; then
  ok "service.sh → exec tools/supervisor.sh run（单层监督）"
else
  bad "service.sh 没有 exec tools/supervisor.sh run"
fi
if grep -qE '^[[:space:]]*(stabilityd_guard|tunshare_guard|proxyka_guard|connlog_guard)\(\)' "$ROOT/daemon.sh" 2>/dev/null; then
  bad "daemon.sh 仍定义旧 *_guard()（应只由 supervisor 管进程）"
else
  ok "daemon.sh 不再包含 *_guard() 进程看护"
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
if [ -f "$ROOT/bin/dnsmasq" ]; then
  _dmsize=$(wc -c < "$ROOT/bin/dnsmasq" 2>/dev/null | tr -d ' \r\n')
  ok "内置 bin/dnsmasq（${_dmsize:-?} bytes；2.93 静态 arm64，优先于系统 2.51）"
else
  [ -x /system/bin/dnsmasq ] && warn "没有内置 bin/dnsmasq：回退系统 dnsmasq（旧 2.51，仅单主上游）" \
    || warn "没有 bin/dnsmasq 也没有 /system/bin/dnsmasq：域名统计的 DNS 代理起不来"
fi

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

    # ---- 监督层：唯一 supervisor ----
    sup=$(cat /data/local/tmp/ah_supervisor.pid 2>/dev/null)
    if [ -n "$sup" ] && [ -d "/proc/$sup" ] \
       && case "$(cat "/proc/$sup/cmdline" 2>/dev/null | tr '\0' ' ')" in *"supervisor.sh"*) true;; *) false;; esac; then
      ok "supervisor 运行中 (pid=$sup)"
    else
      warn "supervisor 未运行（pid 文件: ${sup:-空}）"
    fi

    # ---- 版本化状态快照（schema 校验；state.sh 已 source）----
    for st in vpn tun net dns netctl; do
      if [ -f "$AH_STATE_DIR/$st.json" ]; then
        if state_valid "$st" >/dev/null 2>&1; then ok "状态 $st.json 通过 schema 校验"
        else bad "状态 $st.json 不符合 conf/schema/$st.schema"; fi
      else
        warn "缺 $st.json（$st 组件可能未运行/未写入）"
      fi
    done

    # ---- netctl 单一写入者对账 ----
    if [ -f "$ROOT/tools/netctl.sh" ]; then
      if ncout=$(sh "$ROOT/tools/netctl.sh" audit 2>&1); then
        ok "netctl audit：期望=现状"
      else
        bad "netctl audit 有漂移：$(printf '%s' "$ncout" | tail -1)"
        printf '%s\n' "$ncout" | head -8 | sed 's/^/      /'
      fi
    fi

    # ---- 旧版本规则残留（迁移完整性）----
    legacy_rules=$( { for t in filter nat mangle; do iptables -w 5 -t $t -S 2>/dev/null; done; ip6tables -w 5 -S 2>/dev/null; } \
      | grep -E -- '--comment (autohs-vpn|tunshare|ahs-dns-fb)( |$)' | head -3)
    if [ -z "$legacy_rules" ]; then ok "无 autohs-vpn/tunshare/ahs-dns-fb 旧规则残留"
    else bad "仍有旧规则残留（应跑 netctl.sh cleanup-legacy）"; fi
    untagged53=$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null | grep -E -- '--dport 53 .*-j DNAT' | grep -vc -- '--comment ')
    if [ "${untagged53:-0}" = "0" ]; then ok "无旧版无注释 53 DNAT 残留"
    else bad "还有 $untagged53 条无注释 53 DNAT（netmon 旧规则）"; fi

    # ---- DNS 劫持目标 ↔ 实际监听（netctl 的 AHCTL_DNS；1.78 单一客户端解析器）----
    DNSPID=/data/local/tmp/ah_net/dns.pid
    target=$(iptables -w 5 -t nat -S AHCTL_DNS 2>/dev/null | sed -n 's/.*--to-destination \([^ ]*\).*/\1/p' | head -1)
    [ -n "$target" ] && ok "DNS 劫持目标 $target（单一客户端解析器 AHCTL_DNS）" \
      || warn "AHCTL_DNS 里没有 DNS 劫持目标（客户端 DNS 可能走系统解析器）"
    legacy_top=$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null | grep -F -- '-j AHCTL_DNS_TOP' | head -1)
    if [ -z "$legacy_top" ]; then ok "无旧 AHCTL_DNS_TOP 顶层兜底（1.78 单解析器，客户端 DNS 只走 AHCTL_DNS）"
    else bad "仍有旧 AHCTL_DNS_TOP 顶层钩子（应跑 netctl.sh cleanup-legacy）"; fi

    # 5353 代理：pid 活着 + 命令行对 + 真的在 listen + 不空转
    # 1.81 引擎：内置 dnsmasq 2.93（静态 arm64）优先；回退系统 2.51 时仅单主上游。
    if [ -x "$ROOT/bin/dnsmasq" ]; then
      _dmver=$("$ROOT/bin/dnsmasq" --version 2>/dev/null | head -1 | tr -d '\r')
      case "$_dmver" in
        *"Dnsmasq version 2.9"*) ok "内置 dnsmasq 版本：$_dmver" ;;
        *) bad "内置 dnsmasq 版本异常：${_dmver:-无输出}（应 2.9x）" ;;
      esac
      case "$(head -20 /data/local/tmp/ah_net/dns.log 2>/dev/null)" in
        *"version 2.9"*) ok "dns.log 记录内置 dnsmasq 2.9 启动" ;;
        *) warn "dns.log 未见 2.9 启动行（若刚回退系统 2.51 会显示 version 2.51）" ;;
      esac
    else
      warn "未安装/不可执行 bin/dnsmasq：5353 回退系统 dnsmasq 2.51（单主上游）"
    fi
    d53ok=0
    p=""
    [ -f "$DNSPID" ] && p=$(cat "$DNSPID" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
       && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'dnsmasq'*'--port=5353'*) true;; *) false;; esac; then
      ok "dns.pid → 5353 dnsmasq (pid=$p)"
      _cmd53=$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$_cmd53" in
        *"/bin/dnsmasq "*) ok "5353 使用模块内置 bin/dnsmasq" ;;
        *) warn "5353 使用系统 dnsmasq（旧 2.51 回退；内置 bin/dnsmasq 缺失/不可执行）" ;;
      esac
      case "$_cmd53" in
        *"--strict-order"*) ok "5353 启用 --strict-order 多上游（主 → 223.5.5.5 直连 fallback）" ;;
        *) warn "5353 未启用 --strict-order（旧单主上游或 DNSMASQ_MULTI=0）" ;;
      esac
      case "$_cmd53" in
        *"--user= "*) ok "5353 以 --user=（uid 0）运行（Android 无 root passwd 条目）" ;;
        *"--user=root"*) warn "5353 使用 --user=root（仅系统 2.51 回退路径）" ;;
      esac
      if command -v ss >/dev/null 2>&1; then
        case "$(ss -lun 2>/dev/null)" in *':5353 '*) d53ok=1; ok "5353 正在监听" ;; *) bad "5353 没有监听（客户端 DNS 会被黑洞）" ;; esac
      elif grep -qi ':14F1 ' /proc/net/udp 2>/dev/null; then
        d53ok=1; ok "5353 正在监听"
      else
        bad "5353 没有监听（客户端 DNS 会被黑洞）"
      fi
      a=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null)
      sleep 2
      b=$(awk '{print $14 + $15}' "/proc/$p/stat" 2>/dev/null)
      if [ -n "$a" ] && [ -n "$b" ]; then
        d=$((b - a))
        if [ "$d" -lt 100 ]; then ok "5353 dnsmasq CPU ${d} ticks/2s"
        else bad "5353 dnsmasq CPU ${d} ticks/2s（疑似 stdin 空转）"; fi
      fi
    else
      warn "5353 dnsmasq 未运行（dns.pid: ${p:-空}；客户端 DNS 会失败：5354 只作应急 base，不再接常规客户端 DNAT）"
    fi

    # 5354 应急 base：常驻 + 不空转（1.78 起只在 dns.json proxy_alive=0 时作客户端 base；不作第二上游）
    c54ok=0
    cp=$(cat /data/local/tmp/ah_net/dns-cell.pid 2>/dev/null)
    if [ -n "$cp" ] && [ -d "/proc/$cp" ] \
       && case "$(cat "/proc/$cp/cmdline" 2>/dev/null | tr '\0' ' ')" in *'port=5354'*) true;; *) false;; esac; then
      c54ok=1; ok "DNS 应急 base 5354 运行中 (pid=$cp)"
      a=$(awk '{print $14 + $15}' "/proc/$cp/stat" 2>/dev/null)
      sleep 1
      b=$(awk '{print $14 + $15}' "/proc/$cp/stat" 2>/dev/null)
      if [ -n "$a" ] && [ -n "$b" ]; then
        d=$((b - a))
        if [ "$d" -lt 50 ]; then ok "5354 CPU ${d} ticks/1s"
        else bad "5354 CPU ${d} ticks/1s（疑似 stdin 空转/耗电）"; fi
      fi
    else
      warn "DNS 应急 base 5354 未运行（5353 单上游不受影响；proxy 不在时没有 5354 应急 base）"
    fi

    # 系统 dns_tether 必须已停（1.79 单解析器；dhcpdns ensure 先写 DHCP DNS 再 kill）
    tether_n=0
    for _d in /proc/[0-9]*; do
      _c=$(cat "$_d/cmdline" 2>/dev/null | tr '\0' ' ')
      case "$_c" in *dnsmasq*"--user dns_tether"*|*dnsmasq*"--listen-mark "*) tether_n=$((tether_n + 1)) ;; esac
    done
    l53=$(ss -lunp 2>/dev/null | grep ':53 ' | grep -c dnsmasq)
    if [ "$tether_n" = 0 ] && [ "${l53:-0}" = 0 ]; then
      ok "系统 dns_tether 已停（无 :53 dnsmasq；客户端 DNS 只走 5353）"
    else
      bad "系统 dns_tether 仍在（procs=$tether_n, :53 dnsmasq=${l53:-?}）"
    fi

    # 目标与 listener 对齐
    case "$target" in
      *:5353) [ "$d53ok" = 1 ] && ok "DNS 目标 5353 确实在监听" || bad "DNS 目标指向 5353，但代理没在监听" ;;
      *:5354) [ "$c54ok" = 1 ] && ok "DNS 目标 5354 确实在运行（应急 base）" || bad "DNS 目标指向 5354，但应急实例不在" ;;
      '') ;;
      *) ok "DNS 目标 $target（直连隧道 DNS，无本机实例可查）" ;;
    esac

    # ---- stabilityd 健康/决策/探针（结构化 net.json 为准）----
    sp=$(cat /data/local/tmp/stabilityd.pid 2>/dev/null)
    if [ -n "$sp" ] && [ -d "/proc/$sp" ] \
       && case "$(cat "/proc/$sp/cmdline" 2>/dev/null | tr '\0' ' ')" in *"stabilityd"*) true;; *) false;; esac; then
      ok "stabilityd 运行中 (pid=$sp)"
    else
      warn "stabilityd 未运行（客户端视角探针/决策器不可用）"
    fi
    if [ -f "$AH_STATE_DIR/net.json" ]; then
      hs=$(state_get "$AH_STATE_DIR/net.json" vpn 2>/dev/null)
      fo=$(state_get "$AH_STATE_DIR/net.json" fail_open 2>/dev/null)
      dp=$(state_get "$AH_STATE_DIR/net.json" dns_probe 2>/dev/null)
      cp=$(state_get "$AH_STATE_DIR/net.json" client_path 2>/dev/null)
      df=$(state_get "$AH_STATE_DIR/net.json" dns_failover 2>/dev/null)
      case "$hs" in
        up) ok "VPN 健康探测 vpn=up" ;;
        *)  warn "VPN 健康探测 vpn=${hs:-?}" ;;
      esac
      if [ "$fo" = "1" ]; then warn "fail-open 生效（客户端直连；DNS 仍走 5353，上游由 fail_open 切到 223.5.5.5）"; else ok "fail-open 未触发"; fi
      if [ "$dp" = "ok" ]; then ok "DNS 主动探针：5353 答对（one.one.one.one → 1.1.1.1/1.0.0.1）"; else warn "DNS 主动探针=$dp"; fi
      [ -n "$cp" ] && { if [ "$cp" = "weak" ]; then bad "客户端路径探针：weak（客户端第一跳走错）"; else ok "客户端路径探针：$cp"; fi; }
      [ "$df" = "1" ] && warn "dns_failover=1（诊断：DNS 探针失败/兜底；客户端 DNS 仍是 5353，无顶层切换）" || ok "dns_failover=0"
    else
      warn "缺 net.json（stabilityd 可能未运行）"
    fi

    # ---- ip rule 摘要（netctl audit 已逐项对账；这里只报关键状态）----
    mode=$(state_get "$AH_STATE_DIR/netctl.json" mode 2>/dev/null)
    case "$mode" in
      tun)
        case "$(ip rule 2>/dev/null)" in *"20450:"*) ok "ip rule 20450（进 tunshare）" ;; *) bad "netctl mode=tun 但缺 ip rule 20450" ;; esac
        case "$(ip rule 2>/dev/null)" in *"20500:"*) ok "ip rule 20500（直连兜底）" ;; *) warn "缺 ip rule 20500（20450 撤除时客户端无兜底）" ;; esac
        ;;
      direct) warn "netctl mode=direct（fail-open/中转未 ready：20450 已撤、20500 直连）" ;;
      *)      warn "netctl mode=${mode:-?}（没有 VPN 共享策略）" ;;
    esac
    case "$(ip rule 2>/dev/null)" in *"20400:"*) ok "ip rule 20400（LAN 例外）" ;; *) warn "缺 ip rule 20400" ;; esac

    # ---- 事件 JSONL / 发布指纹（有则查）----
    if ls "$AH_STATE_DIR"/events-*.jsonl >/dev/null 2>&1; then ok "事件 JSONL 存在"; else warn "还没有事件 JSONL（ah_state/events-*.jsonl）"; fi
    if [ -f "$ROOT/manifest.sha256" ] && [ -f "$ROOT/tools/manifest.sh" ]; then
      if sh "$ROOT/tools/manifest.sh" verify >/dev/null 2>&1; then ok "发布指纹校验通过（manifest.sha256 + buildId）"
      else bad "发布指纹校验失败（模块文件与 manifest 不符 / 被回滚）"; fi
    else
      warn "无 manifest.sha256（源码/手工部署无发布指纹；打包安装才会有）"
    fi
    # ---- 外部 witness / service.d 独立完整性守卫（docs/29 §5.6）----
    if [ -f "$ROOT/manifest.sha256" ]; then
      _mh=$(awk 'NF && $0 !~ /^[[:space:]]*#/ {print $1; exit}' "$ROOT/manifest.sha256" 2>/dev/null)
      _hc=sha256sum; [ "${#_mh}" -eq 32 ] && _hc=md5sum
      _dig=$($_hc "$ROOT/manifest.sha256" 2>/dev/null | awk '{print $1}')
      _extw=/data/adb/auto_hotspot.manifest.expected
      _guard=/data/adb/service.d/99-auto-hotspot-integrity.sh
      _alertf=/data/adb/auto_hotspot.integrity.alert
      if [ -s "$_extw" ] && [ "$(tr -d ' \r\n' < "$_extw" 2>/dev/null)" = "$_dig" ]; then ok "外部 witness 与 manifest 一致（/data/adb/auto_hotspot.manifest.expected）"
      else warn "外部 witness 缺失/不一致：$_extw"; fi
      if [ -x "$_guard" ]; then ok "service.d 完整性守卫已安装"; else warn "service.d 完整性守卫未安装：$_guard"; fi
      if [ -s "$_alertf" ]; then warn "存在完整性告警：$(tail -1 "$_alertf" 2>/dev/null | cut -c1-120)"; else ok "无 integrity 告警文件"; fi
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
