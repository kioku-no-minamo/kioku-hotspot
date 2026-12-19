#!/system/bin/sh
# tests/test_vpnprobe.sh —— 1.92 Go 阶段 2c：VPN HTTP 探针执行入 Go（ah-netd vpnprobe）
#
# 覆盖：
#   1) 源码/静态契约：vpnprobe.go / vpnprobe_test.go / main.go 子命令+usage /
#      stabilityd.probe_vpn（Go 优先、VPN_PROBE_GO=0、126/127 或失败回落旧 curl、
#      FAILS/OKS/HEALTH_STATE/EDGE_OKS 与 iface/route 检查仍 shell、无 grep -q 管道）；
#   2) 运行时（fake ah-netd + fake curl + stub iface/route，不碰真机）：
#      - Go ok=1 → HEALTH_STATE/CODE/WHY/FAILS/OKS 由 shell 状态机处理；curl 不调用；
#      - Go ok=0（exit 0）是有效探测失败：不回落 curl；2-strike/EDGE_OKS 恢复仍 shell；
#      - Go 非 0 / 126 / 127 / 输出不合法 / 无 bin → 回落旧 curl 循环（首败次成）；
#      - VPN_PROBE_GO=0 → 强制旧 curl；
#      - VIF down / 路由不对 → absent，不调用 Go/curl；SB_PATH_CHECK=0、SB_PATH_PROBE=0；
#      - 无 curl → route-only 旧降级：保留由静态断言覆盖（Windows 受限 PATH 不单测）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_vpnprobe.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/bin"
trap 'rm -rf "$WORK"' EXIT INT TERM

SELF="$ROOT/tests/test_vpnprobe.sh"
STAB="$ROOT/tools/stabilityd.sh"
GOF="$ROOT/src/ahnetd/vpnprobe.go"
GOT="$ROOT/src/ahnetd/vpnprobe_test.go"
MAIN="$ROOT/src/ahnetd/main.go"

# 本机 Windows/MSYS：PATH 里的 timeout 可能是 Windows 自带（不接受 `timeout 10 cmd` 用法）。
# 只把可用的 GNU timeout 放进临时目录提前，不把整个 Git usr/bin 提前（避免换掉 sed）。
if ! timeout 1 true >/dev/null 2>&1; then
  for _t in "/c/Program Files/Git/usr/bin/timeout" "/d/Program Files/Git/usr/bin/timeout" "/usr/bin/timeout"; do
    if [ -x "$_t" ]; then
      mkdir -p "$WORK/gintools"
      ln -s "$_t" "$WORK/gintools/timeout" 2>/dev/null || cp "$_t" "$WORK/gintools/timeout" 2>/dev/null
      if [ -x "$WORK/gintools/timeout" ]; then PATH="$WORK/gintools:$PATH"; export PATH; fi
      break
    fi
  done
fi
if ! timeout 1 true >/dev/null 2>&1; then
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_vpnprobe.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }

echo "== 1. 源码 / 静态契约 =="
for f in "$GOF" "$GOT" "$MAIN" "$STAB" "$SELF"; do
  t_file "$f" "${f##*/} 存在"
done
sh -n "$STAB" 2>/dev/null; t_zero $? "stabilityd.sh sh -n 通过"
sh -n "$SELF" 2>/dev/null; t_zero $? "test_vpnprobe.sh sh -n 通过"

VP_SRC=$(cat "$GOF")
VPT_SRC=$(cat "$GOT")
MAIN_SRC=$(cat "$MAIN")
STAB_SRC=$(cat "$STAB")
PV_SRC=$(fn "$STAB" probe_vpn)
GV_SRC=$(fn "$STAB" vpn_probe_http_go)

has "$VP_SRC" 'https://www.gstatic.com/generate_204' "默认 URL1 = gstatic generate_204"
has "$VP_SRC" 'https://ipinfo.io/' "默认 URL2 = ipinfo.io/"
has "$VP_SRC" '--url' "支持 --url"
has "$VP_SRC" '--timeout' "支持 --timeout"
has "$VP_SRC" '3 * time.Second' "timeout 默认 3s"
has "$VP_SRC" 'vpnProbeStatusAccepted' "2xx/3xx/401/403/404 判定函数"
has "$VP_SRC" 'code >= 200 && code < 400' "接受 2xx/3xx"
has "$VP_SRC" 'code == 401' "接受 401"
has "$VP_SRC" 'code == 403' "接受 403"
has "$VP_SRC" 'code == 404' "接受 404"
has "$VP_SRC" 'http.ErrUseLastResponse' "不跟随重定向（与 curl 默认一致，3xx 直接成功）"
has "$VP_SRC" 'ok=%d\ncode=%03d\nwhy=%s\n' "stdout 三行 KV 格式 ok=/code=/why="
has "$VP_SRC" 'runVPNProbeCLI' "vpnprobe CLI 入口"
has "$VP_SRC" 'vpnProbeAppendPEMDir' "Android 系统 CA 目录加载（GOOS=linux 构建）"
has "$VP_SRC" '/system/etc/security/cacerts' "补读 /system/etc/security/cacerts"
has "$VP_SRC" '/apex/com.android.conscrypt/cacerts' "补读 Android 14+ apex cacerts"
has "$VP_SRC" 'dns.up' "未显式 --dns 时读模块 dns.up（Android 无 /etc/resolv.conf）"
has "$VP_SRC" 'AH_VPN_PROBE_DNS' "支持 AH_VPN_PROBE_DNS 覆盖"
has "$VP_SRC" 'resolvConfHasNameserver' "linux 无 resolv.conf 时判无可用解析器 → exit 1 回落 curl"
lacks "$VP_SRC" 'golang.org/x' "只用标准库（无 golang.org/x）"
lacks "$VP_SRC" 'github.com/' "只用标准库（无第三方包）"

has "$VPT_SRC" 'httptest.NewServer' "Go 测试用 httptest.NewServer"
has "$VPT_SRC" 'httptest.NewTLSServer' "Go 测试用 httptest.NewTLSServer"
has "$VPT_SRC" 'http.StatusInternalServerError' "覆盖 500"
has "$VPT_SRC" 'http.StatusNoContent' "覆盖 204"
has "$VPT_SRC" 'FirstFailsSecondSucceeds' "覆盖首 URL 失败第二成功"
has "$VPT_SRC" 'TestVPNProbeTimeout' "覆盖 timeout"

has "$MAIN_SRC" 'case "vpnprobe":' "main.go 新增 vpnprobe 分支"
has "$MAIN_SRC" 'runVPNProbeCLI' "main.go 调 runVPNProbeCLI"
has "$MAIN_SRC" 'vpnprobe   HTTP 2-URL probe' "usage 说明 vpnprobe"

has "$STAB_SRC" 'vpn_probe_http_go()' "stabilityd 新增 Go 探针执行助手"
has "$STAB_SRC" '"$MODDIR/bin/ah-netd" vpnprobe --timeout 3s' "优先调 ah-netd vpnprobe --timeout 3s"
has "$STAB_SRC" 'VPN_PROBE_GO:-1' "VPN_PROBE_GO 默认 1（可 =0 强制旧 curl）"
has "$STAB_SRC" '126|127) return 1' "Go 不可执行（126/127）→ 回落"
has "$STAB_SRC" 'timeout 10 "$MODDIR/bin/ah-netd" vpnprobe' "Go 调用外层 timeout 10 兜底"
has "$GV_SRC" "while IFS='=' read -r k v" "stabilityd 解析三行 KV（IFS='=' read）"
has "$GV_SRC" "case \"\$code\" in 000|[1-5][0-9][0-9])" "stabilityd 校验 code=000/3 位状态码"
lacks "$GV_SRC" 'HEALTH_STATE' "Go 执行助手不碰 HEALTH_STATE（状态机不在它里面）"
lacks "$GV_SRC" 'FAILS=' "Go 执行助手不碰 FAILS（状态机不在它里面）"

has "$PV_SRC" 'vpn_probe_http_go' "probe_vpn 先走 Go 执行助手"
has "$PV_SRC" 'code=$(curl -4 -sS -o /dev/null' "旧 curl 循环保留（回落路径）"
has "$PV_SRC" '--max-time 3 "$url"' "旧 curl --max-time 3 保留"
has "$PV_SRC" '2??|3??|401|403|404) ok=1; break ;;' "旧 curl 成功判定保留"
has "$PV_SRC" 'FAILS=$((FAILS + 1))' "FAILS 状态机仍在 shell"
has "$PV_SRC" '[ "$FAILS" -ge "$SB_PATH_PROBE_FAILS" ] && HEALTH_STATE=down' "2-strike → down 仍在 shell"
has "$PV_SRC" 'OKS=$((OKS + 1))' "OKS 状态机仍在 shell"
has "$PV_SRC" '[ "$OKS" -ge "$EDGE_OKS" ] && HEALTH_STATE=up' "EDGE_OKS 恢复迟滞仍在 shell"
has "$PV_SRC" 'nl_iface_up "$VIF"' "VIF link 检查保留"
has "$PV_SRC" 'ip route get 1.1.1.1 uid "$probe_uid"' "uid 路由检查保留"
has "$PV_SRC" 'SB_PATH_CHECK' "SB_PATH_CHECK 跳过开关保留"
has "$PV_SRC" 'SB_PATH_PROBE' "SB_PATH_PROBE route-only 开关保留"
has "$PV_SRC" 'no curl, route-only' "无 curl 降级（no curl, route-only）保留"
lacks "$STAB_SRC" '| grep -q' "未新增提前退出 grep -q 管道（smoke 门禁）"

echo "== 2. fake ah-netd / fake curl / stub iface+route =="
cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
case "${FAKE_MODE:-ok}" in
  ok) printf 'ok=1\ncode=204\nwhy= generate_204=204\n'; exit 0 ;;
  fail) printf 'ok=0\ncode=000\nwhy= generate_204=000 ipinfo.io=000\n'; exit 0 ;;
  fail500) printf 'ok=0\ncode=500\nwhy= generate_204=500 ipinfo.io=503\n'; exit 0 ;;
  err) exit 1 ;;
  exec126) exit 126 ;;
  exec127) exit 127 ;;
  garbage) printf 'not-a-vpnprobe-result\n'; exit 0 ;;
  badok) printf 'ok=1\ncode=oops\nwhy= x=204\n'; exit 0 ;;
  ok1only) printf 'ok=1\n'; exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/mod/bin/ah-netd"

cat > "$WORK/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
n=$(wc -l < "$FAKE_CURL_LOG" | tr -d ' ')
val=""
i=0
for c in ${FAKE_CURL_CODES:-204}; do
  i=$((i + 1))
  [ "$i" = "$n" ] && val=$c
done
[ -n "$val" ] || val=204
printf '%s' "$val"
exit 0
EOF
chmod +x "$WORK/bin/curl"
export PATH="$WORK/bin:$PATH"

FAKE_LOG="$WORK/go.log"; FAKE_CURL_LOG="$WORK/curl.log"; IP_LOG="$WORK/ip.log"
export FAKE_LOG FAKE_CURL_LOG
FAKE_MODE=ok; FAKE_CURL_CODES=204; export FAKE_MODE FAKE_CURL_CODES
IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
MODDIR="$WORK/mod"

nl_iface_up() { [ "${FAKE_IFACE_UP:-1}" = "1" ]; }
ip() { printf '%s\n' "$*" >> "$IP_LOG"; printf '%s\n' "$IP_ROUTE_OUT"; }

# 从 stabilityd.sh 抠出两个纯函数（脚本会进主循环，不能直接 source）。
eval "$(fn "$STAB" vpn_probe_http_go)"
eval "$(fn "$STAB" probe_vpn)"

reset_case() {
  VIF=tun0; SB_PATH_CHECK=1; SB_PATH_PROBE=1; SB_UID=0
  SB_PATH_PROBE_FAILS=2; EDGE_OKS=2
  FAILS=0; OKS=0
  HEALTH_STATE=up; HEALTH_CODE=""; HEALTH_WHY=""; HEALTH_TS=0; PROBE_TS=0
  FAKE_MODE=ok; FAKE_CURL_CODES=204; FAKE_IFACE_UP=1
  IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
  VPN_PROBE_GO=1
  : > "$FAKE_LOG"; : > "$FAKE_CURL_LOG"; : > "$IP_LOG"
}
go_calls() { wc -l < "$FAKE_LOG" | tr -d ' '; }
# 1.94（阶段 2e）：probe_vpn 一次成功探测会调 vpnprobe + vpnstate 两个 Go 子进程；
# 这里按子命令统计（状态机行为由 tests/test_vpnstate.sh 覆盖，本文件只看 HTTP 执行）。
vpnprobe_calls() { awk '$1 == "vpnprobe" { n++ } END { print n + 0 }' "$FAKE_LOG"; }
curl_calls() { wc -l < "$FAKE_CURL_LOG" | tr -d ' '; }

echo "== 3. Go ok=1：结果交给 shell 状态机 =="
reset_case
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "Go ok=1 → up/code=204/why（前导空格与旧 why 一致）/FAILS=0/OKS=0"
t_eq "$(vpnprobe_calls)" "1" "vpnprobe 被调用一次（另有 1 次 vpnstate 状态机调用，见 test_vpnstate.sh）"
t_contains 'vpnprobe --timeout 3s' "$(cat "$FAKE_LOG")" "调用参数 vpnprobe --timeout 3s"
t_eq "$(curl_calls)" "0" "Go 成功时不调用 curl"
t_ne "$PROBE_TS" "0" "PROBE_TS 更新"
t_ne "$HEALTH_TS" "0" "HEALTH_TS 更新"

echo "== 4. Go ok=0（exit 0）是有效结果：不回落 curl；2-strike/EDGE_OKS 状态机仍在 shell =="
reset_case; FAKE_MODE=fail
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|000| generate_204=000 ipinfo.io=000|1|0" "Go ok=0 code=000 → FAILS=1 但未到 2，仍 up"
t_eq "$(curl_calls)" "0" "Go ok=0 不回落 curl（避免 2× 超时）"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "down|000| generate_204=000 ipinfo.io=000|2|0" "第 2 次失败 → down（SB_PATH_PROBE_FAILS=2）"
FAKE_MODE=ok
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "down|0|1" "down 后首次成功：FAILS=0、OKS=1、仍 down"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|2" "第 2 次成功（EDGE_OKS=2）才回 up"
probe_vpn
t_eq "$HEALTH_STATE|$FAILS|$OKS" "up|0|0" "up 状态成功会清 OKS=0"
t_eq "$(curl_calls)" "0" "整个失败/恢复序列均未调用 curl"

reset_case; FAKE_MODE=fail500
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|500| generate_204=500 ipinfo.io=503|1|0" "Go 两个 URL 都失败：code=最后一个状态码、why 两项都保留"

echo "== 5. Go 失败/不可执行/坏输出 → 回落旧 curl 循环（首败次成） =="
for _mode in err exec126 exec127 garbage badok ok1only; do
  reset_case; FAKE_MODE=$_mode; FAKE_CURL_CODES="500 204"
  probe_vpn
  t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=500 =204|0|0" "FAKE_MODE=$_mode → 回落 curl：首 500 次 204 → up/code=204/旧 why"
  t_eq "$(curl_calls)" "2" "FAKE_MODE=$_mode：curl 尝试 2 个 URL"
  t_contains 'generate_204' "$(cat "$FAKE_CURL_LOG")" "FAKE_MODE=$_mode：curl 调用含 gstatic URL"
  t_contains 'ipinfo.io' "$(cat "$FAKE_CURL_LOG")" "FAKE_MODE=$_mode：curl 调用含 ipinfo URL"
done

reset_case; FAKE_CURL_CODES="500 500"; : > "$FAKE_CURL_LOG"
mv "$WORK/mod/bin/ah-netd" "$WORK/mod/bin/ah-netd.off"
probe_vpn
mv "$WORK/mod/bin/ah-netd.off" "$WORK/mod/bin/ah-netd"
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|500| generate_204=500 =500|1|0" "无 ah-netd（-x 失败）→ 回落 curl，两 URL 均 500 → FAILS=1"
t_eq "$(curl_calls)" "2" "无 ah-netd：curl 尝试 2 个 URL"

echo "== 6. VPN_PROBE_GO=0 强制旧 curl =="
reset_case; VPN_PROBE_GO=0; FAKE_MODE=ok; FAKE_CURL_CODES="204"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|204| generate_204=204|0|0" "VPN_PROBE_GO=0：curl 首 URL 204 → up"
t_eq "$(go_calls)" "0" "VPN_PROBE_GO=0：不调用 ah-netd"
t_eq "$(curl_calls)" "1" "VPN_PROBE_GO=0：走 curl"
reset_case; VPN_PROBE_GO=0; FAKE_CURL_CODES="500 401"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up|401| generate_204=500 =401|0|0" "VPN_PROBE_GO=0：curl 首 500 次 401 → 401 也算成功"
t_eq "$(go_calls)" "0" "VPN_PROBE_GO=0：即使要回落也不调用 ah-netd"

echo "== 7. iface / 路由检查完全保留（不调用 Go/curl） =="
reset_case; FAKE_IFACE_UP=0; FAILS=3; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||no tun0|3|1" "VIF link down → absent（不重置 FAILS/OKS，同旧逻辑）"
t_eq "$(go_calls)|$(curl_calls)" "0|0" "VIF down 不调用 Go/curl"

reset_case; VIF=""; FAILS=3; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY" "absent||no vpn" "VIF 为空 → absent / no vpn"
t_eq "$(go_calls)|$(curl_calls)" "0|0" "VIF 为空不调用 Go/curl"

reset_case; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; SB_UID=1017; FAILS=3; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "absent||uid 1017 not via tun0|0|0" "路由不经 VIF → absent + FAILS/OKS 清零（同旧逻辑）"
t_contains 'route get 1.1.1.1 uid 1017' "$(cat "$IP_LOG")" "路由检查用 SB_UID=1017"
t_eq "$(go_calls)|$(curl_calls)" "0|0" "路由不对不调用 Go/curl"

reset_case; SB_UID=1017; IP_ROUTE_OUT="1.1.1.1 dev tun0 src 10.0.0.2"
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE" "up|204" "路由 dev tun0（uid 1017）→ 继续探测 → up"
t_contains 'route get 1.1.1.1 uid 1017' "$(cat "$IP_LOG")" "路由正确路径也查 SB_UID"

reset_case; IP_ROUTE_OUT="1.1.1.1 dev rmnet_data1 src 10.0.0.1"; SB_PATH_CHECK=0
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY" "up|204| generate_204=204" "SB_PATH_CHECK=0：跳过 uid 路由检查（VIF link 仍在）→ Go 探测"
t_eq "$(vpnprobe_calls)" "1" "SB_PATH_CHECK=0 仍走 Go 探测（vpnprobe 调用 1 次）"

reset_case; SB_PATH_PROBE=0; FAILS=2; OKS=1
probe_vpn
t_eq "$HEALTH_STATE|$HEALTH_CODE|$HEALTH_WHY|$FAILS|$OKS" "up||route-only|0|0" "SB_PATH_PROBE=0 → route-only（同旧逻辑）"
t_eq "$(go_calls)|$(curl_calls)" "0|0" "route-only 不调用 Go/curl"

t_summary
