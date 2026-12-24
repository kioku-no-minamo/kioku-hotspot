#!/system/bin/sh
# tests/test_cache_ui.sh —— 1.94 dnsmasq 缓存/TTL 指标：stability 透传 + status 行 + WebUI/i18n/构建产物
#
# 覆盖：
#   1) 真数据路径（离线 fixture）：dns.log + cmdline → dns-report 8 键；api.sh stability 白名单透传
#      非零值（queries=4 queries_a=2 cached=3 forwarded=2 hit_pct=60 size=1000 ttl=600 min_ttl=30），
#      旧 17 键仍在且恰一次；dns_pid 仍不进 stability；dnshealth 仍与 dns-report 逐字相等；
#   2) 向后兼容：假“旧模块”（只有 21 个旧键的 dns-report）→ stability rc 0、不出现 dns_cache_*，
#      status.sh 不输出缓存行、旧输出不变；
#   3) tools/status.sh：真实 fixture 下追加缓存/TTL 行（命中率/cached/forwarded/查询/size/TTL）；
#   4) WebUI 静态：app.js 用 8 个键 + ttl=0→未限制 + size=0/缺失→- + 旧后端不渲染缓存块；
#      i18n en/ja 词条存在（node 实测 t/tf 与词条一致、en 无中文、ja 不被短键二次改写）；
#      webroot/assets 构建产物已重建且含新词条；有 happy-dom 时做 en/ja 实渲染断言；
#   5) 无 grep -q 管道 + sh -n。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

export TZ=UTC
export LC_ALL=C
export STATE_SCHEMA_DIR="$ROOT/conf/schema"

WORK="${TMPDIR:-/tmp}/ah_test_cache_ui.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

DNSREPORT="$ROOT/tools/dns-report.sh"
API="$ROOT/webroot/api.sh"
STATUS="$ROOT/tools/status.sh"
APP="$ROOT/webui/src/app.js"
I18N="$ROOT/webui/src/lib/i18n.js"

CACHE_KEYS8='dns_cache_queries dns_cache_queries_a dns_cache_cached dns_cache_forwarded dns_cache_hit_pct dns_cache_size dns_cache_ttl dns_cache_min_ttl'
OLD_KEYS17='dns_engine dns_engine_path dns_upstream dns_fallback dns_uptime dns_restarts_today dns_restarts_1h dns_last_restart_ts dns_last_restart_reason dns_force_fb_left dns_tether dns_log_bytes dns_alert dns_alert_reason dns_strict_order dns_user_mode dns_watchdog_last'

rv() { # <key>：从 $ST 取单行 KV 值（纯 shell，不启 sed）
  local k="$1" line
  while IFS= read -r line; do
    case "$line" in
      "$k="*) printf '%s' "${line#"$k="}"; return 0 ;;
    esac
  done <<EOF
$ST
EOF
  return 0
}

rq() { # <key> <want> <label>
  t_eq "$(rv "$1")" "$2" "$3"
}

has_line() { # <text> <line> <label>
  case "
$1
" in
    *"
$2
"*) t_ok "$3" ;;
    *) t_bad "$3 (缺行 [$2])" ;;
  esac
}

has_text() { # <text> <needle> <label>
  case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac
}

# ============================================================================
echo "== 1. 真数据 fixture：dns-report → api.sh stability 透传 8 键（非零值）+ 旧键不变 =="
# ============================================================================
CASE="$WORK/live"; STATE="$CASE/state"; NET="$CASE/net"; PROC="$CASE/proc"
mkdir -p "$STATE" "$NET" "$PROC"
NOW=$(date +%s)
export AH_STATE_DIR="$STATE" DNS_NET_DIR="$NET" DNS_REPORT_NOW="$NOW"
export DNS_REPORT_PROC="$PROC" DNS_REPORT_TETHER=stopped
unset AH_NET_DIR 2>/dev/null || true
unset DNS_RESTART_ALERT_PER_HOUR 2>/dev/null || true
. "$ROOT/tools/state.sh"
state_write net vpn=up vpn_code=204 vpn_fails=0 vpn_why=generate_204=204 health_ts="$NOW" \
  dns_probe=ok dns_fails=0 dns_hint=0 dns_answer=1.1.1.1 dns_up=1 \
  fail_open=0 dns_failover=0 fallback_dns=223.5.5.5 fallback_alive=1 \
  path_ok=1 path_why=ok client_path=relay client_src=10.0.0.5 path_fails=0 \
  vip_ok=1 vip_target=10.0.0.9 vip_checked=1 probe_ts="$NOW" >/dev/null 2>&1

printf '4321\n' > "$NET/dns.pid"
mkdir -p "$PROC/4321"
printf '%s' '/data/adb/modules/auto_hotspot/bin/dnsmasq --no-daemon --port=5353 --listen-address=192.168.1.1 --strict-order --server=198.19.255.254#53 --server=223.5.5.5#53 --cache-size=1000 --max-cache-ttl=600 --min-cache-ttl=30 --log-queries --user= ' > "$PROC/4321/cmdline"
printf '198.19.255.254\n' > "$NET/dns.up"
printf '223.5.5.5#53\n' > "$NET/dns.fallback"
cat > "$NET/dns.log" <<'EOF'
dnsmasq[4321]: started, version 2.93 cachesize 1000
dnsmasq[4321]: query[A] one.one.one.one from 192.168.1.10
dnsmasq[4321]: forwarded one.one.one.one to 198.19.255.254
dnsmasq[4321]: reply one.one.one.one is 1.1.1.1
dnsmasq[4321]: query[A] example.com from 192.168.1.10
dnsmasq[4321]: cached example.com is 93.184.216.34
dnsmasq[4321]: cached example.com is <CNAME>
dnsmasq[4321]: query[AAAA] example.com from 192.168.1.10
dnsmasq[4321]: cached example.com is 2606:2800:220:1:248:1893:25c8:1946
dnsmasq[4321]: query[HTTPS] example.com from 192.168.1.10
dnsmasq[4321]: forwarded example.com to 198.19.255.254
EOF
LOGBYTES=$(wc -c < "$NET/dns.log" 2>/dev/null | tr -d ' \r\n')

RPT=$(sh "$DNSREPORT" 2>/dev/null); RRC=$?
t_zero "$RRC" "dns-report 退出 0（fixture）"
for _kv in 'dns_cache_queries=4' 'dns_cache_queries_a=2' 'dns_cache_cached=3' \
           'dns_cache_forwarded=2' 'dns_cache_hit_pct=60' 'dns_cache_size=1000' \
           'dns_cache_ttl=600' 'dns_cache_min_ttl=30'; do
  has_line "$RPT" "$_kv" "dns-report：$_kv"
done

ST=$(sh "$API" stability 2>/dev/null); SRC=$?
t_zero "$SRC" "api.sh stability 退出 0（fixture）"
for _kv in 'dns_cache_queries=4' 'dns_cache_queries_a=2' 'dns_cache_cached=3' \
           'dns_cache_forwarded=2' 'dns_cache_hit_pct=60' 'dns_cache_size=1000' \
           'dns_cache_ttl=600' 'dns_cache_min_ttl=30'; do
  has_line "$ST" "$_kv" "stability 透传 $_kv"
done
for k in $CACHE_KEYS8; do
  t_eq "$(printf '%s\n' "$ST" | grep -c "^$k=")" 1 "stability 中 $k 恰出现一次（不重复）"
done
# 旧 17 键（1.83 白名单）每个仍恰出现一次；旧键值/旧接口不变
for k in $OLD_KEYS17; do
  t_eq "$(printf '%s\n' "$ST" | grep -c "^$k=")" 1 "stability 中旧键 $k 仍恰出现一次"
done
for _kv in 'health=up' "health_ts=$NOW" 'failopen=0' 'dns_probe=ok' 'client_path=relay' 'path_ok=1' \
           'dns_engine=bundled-2.93-failover' \
           'dns_engine_path=/data/adb/modules/auto_hotspot/bin/dnsmasq' \
           'dns_upstream=198.19.255.254' 'dns_fallback=223.5.5.5#53' 'dns_uptime=0' \
           'dns_restarts_today=0' 'dns_restarts_1h=0' 'dns_last_restart_ts=0' \
           'dns_last_restart_reason=' 'dns_force_fb_left=0' 'dns_tether=stopped' \
           "dns_log_bytes=$LOGBYTES" 'dns_alert=0' 'dns_alert_reason=' \
           'dns_strict_order=1' 'dns_user_mode=empty' 'dns_watchdog_last=0'; do
  has_line "$ST" "$_kv" "stability 旧值不变：$_kv"
done
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_pid=')" 0 "dns_pid 仍不进 stability（旧契约）"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_probe=')" 1 "dns_probe 仍只出现一次"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_failover=')" 1 "dns_failover 仍只出现一次"
t_eq "$(printf '%s\n' "$ST" | grep -c '^dns_log_bytes=')" 1 "dns_log_bytes 仍恰出现一次"

OUT=$(sh "$API" dnshealth 2>/dev/null); ARC=$?
t_zero "$ARC" "api.sh dnshealth 退出 0"
t_eq "$OUT" "$RPT" "api.sh dnshealth 仍原样输出 dns-report（含 8 个缓存键）"
has_line "$OUT" 'dns_cache_hit_pct=60' "dnshealth 输出含 dns_cache_hit_pct=60"
has_line "$OUT" 'dns_cache_ttl=600' "dnshealth 输出含 dns_cache_ttl=600"

# ============================================================================
echo "== 2. tools/status.sh：缓存/TTL 行（真实 fixture） =="
# ============================================================================
run_status() { # <moddir> <state> <net> <proc>
  STATUS_OUT=$(MODDIR="$1" AH_STATE_DIR="$2" DNS_NET_DIR="$3" DNS_REPORT_NOW="$NOW" \
    DNS_REPORT_PROC="$4" DNS_REPORT_TETHER=stopped \
    STATUS_PROC="$PROC" STATUS_PIDF="$CASE/no-daemon.pid" STATUS_LOG="$CASE/no.log" \
    AH_SUP_DIR="$CASE/nosup" AH_SUP_PIDFILE="$CASE/nosup.pid" sh "$STATUS" 2>/dev/null)
  STATUS_RC=$?
}
run_status "$ROOT" "$STATE" "$NET" "$PROC"
t_zero "$STATUS_RC" "status.sh 退出 0（fixture）"
has_text "$STATUS_OUT" '缓存: 命中率 60% (cached=3 / forwarded=2)  查询 4 (A 2)  size=1000  TTL 上限=600s 下限=30s' \
  "status 输出缓存/TTL 行（非零值：60% / 查询 4 / size 1000 / 600s / 30s）"
# 旧行仍按原样存在（只追加一行，不改旧输出）
for _want in '== DNS / 看门狗 ==' '引擎: bundled-2.93-failover' 'PID: 4321' \
             '重启: 今日 0 次 / 近 1 小时 0 次 (意外失败 0 / 正常上游切换 0)' '告警: 无 (alert=0)'; do
  has_text "$STATUS_OUT" "$_want" "status 旧输出保留：[$_want]"
done

# ttl=0 / size=0 场景（无 cmdline、空日志）：ttl=0 → 未限制；size=0 → -
EMPTY="$WORK/empty"; mkdir -p "$EMPTY/state" "$EMPTY/net" "$EMPTY/proc"
printf '0\n' > "$EMPTY/net/dns.pid"
: > "$EMPTY/net/dns.log"
EMPTY_OUT=$(MODDIR="$ROOT" AH_STATE_DIR="$STATE" DNS_NET_DIR="$EMPTY/net" DNS_REPORT_NOW="$NOW" \
  DNS_REPORT_PROC="$EMPTY/proc" DNS_REPORT_TETHER=stopped \
  STATUS_PROC="$EMPTY/proc" STATUS_PIDF="$EMPTY/no.pid" STATUS_LOG="$EMPTY/no.log" \
  AH_SUP_DIR="$EMPTY/nosup" AH_SUP_PIDFILE="$EMPTY/nosup.pid" sh "$STATUS" 2>/dev/null); EMPTY_RC=$?
t_zero "$EMPTY_RC" "status.sh 退出 0（空缓存场景）"
has_text "$EMPTY_OUT" '缓存: 命中率 0% (cached=0 / forwarded=0)  查询 0 (A 0)  size=-  TTL 上限=未限制 下限=未限制' \
  "status：ttl=0 显示未限制、size=0/未知显示 -"

# ============================================================================
echo "== 3. 向后兼容：旧 dns-report（只有 21 个旧键）→ stability/status 旧输出不变 =="
# ============================================================================
OLD="$WORK/oldmod"
mkdir -p "$OLD/tools" "$OLD/webroot"
cp "$API" "$OLD/webroot/api.sh" || t_bad "复制 api.sh 失败"
cp "$ROOT/tools/state.sh" "$OLD/tools/state.sh" || t_bad "复制 state.sh 失败"
cat > "$OLD/tools/dns-report.sh" <<'EOF'
#!/bin/sh
printf '%s\n' \
  'dns_pid=0' 'dns_uptime=0' 'dns_engine=system-2.51-single' 'dns_engine_path=/system/bin/dnsmasq' \
  'dns_upstream=' 'dns_fallback=' 'dns_strict_order=0' 'dns_user_mode=unknown' 'dns_probe=unknown' \
  'dns_fail_open=0' 'dns_failover=0' 'dns_restarts_today=0' 'dns_restarts_1h=0' 'dns_last_restart_ts=0' \
  'dns_last_restart_reason=' 'dns_force_fb_left=0' 'dns_tether=unknown' 'dns_log_bytes=0' 'dns_alert=0' \
  'dns_alert_reason=' 'dns_watchdog_last=0'
EOF
OLD_ST=$(sh "$OLD/webroot/api.sh" stability 2>/dev/null); OLD_SRC=$?
t_zero "$OLD_SRC" "旧 dns-report（无缓存键）时 stability 仍退出 0"
has_line "$OLD_ST" 'health=up' "旧 dns-report：stability 仍有 health=up"
has_line "$OLD_ST" 'dns_engine=system-2.51-single' "旧 dns-report：旧键 dns_engine 正常透传"
has_line "$OLD_ST" 'dns_alert=0' "旧 dns-report：旧键 dns_alert 正常透传"
t_eq "$(printf '%s\n' "$OLD_ST" | grep -c '^dns_cache_')" 0 "旧 dns-report：stability 不出现任何 dns_cache_* 行（输出与新增前一致）"
t_eq "$(printf '%s\n' "$OLD_ST" | grep -c '^dns_engine=')" 1 "旧 dns-report：dns_engine 恰一次"
OLD_OUT=$(sh "$OLD/webroot/api.sh" dnshealth 2>/dev/null)
t_contains 'dns_engine=system-2.51-single' "$OLD_OUT" "旧 dns-report：dnshealth 原样输出（仍可用）"

run_status "$OLD" "$STATE" "$NET" "$PROC"
t_zero "$STATUS_RC" "旧 dns-report：status.sh 仍退出 0"
has_text "$STATUS_OUT" '引擎: system-2.51-single' "旧 dns-report：status 旧 DNS 行正常"
t_eq "$(printf '%s\n' "$STATUS_OUT" | grep -c '缓存:')" 0 "旧 dns-report：status 不输出缓存行（旧输出不变）"

# ============================================================================
echo "== 4. WebUI 静态：app.js / i18n.js / 构建产物 =="
# ============================================================================
APP_SRC=$(cat "$APP")
I18N_SRC=$(cat "$I18N")
API_SRC=$(cat "$API")
STATUS_SRC=$(cat "$STATUS")

for k in $CACHE_KEYS8; do
  t_contains "$k" "$API_SRC" "api.sh DNS_REPORT_KEYS 含 $k"
  t_contains "$k" "$APP_SRC" "app.js 使用 $k"
done

# ttl=0 → 未限制；缺失/非法 → -；size=0 → -；旧后端无键不渲染缓存块；接进稳定性卡
t_contains 'DNS_CACHE_KEYS' "$APP_SRC" "app.js：缓存键清单 DNS_CACHE_KEYS"
t_contains 'DNS_CACHE_KEYS.some((k) => k in s)' "$APP_SRC" "app.js：旧后端无缓存键时不渲染缓存块"
t_contains "v === 0 ? t('未限制')" "$APP_SRC" "app.js：ttl=0 → 未限制"
t_contains "return '-'" "$APP_SRC" "app.js：未知值回退 -"
t_contains 'size === null || size === 0' "$APP_SRC" "app.js：size 未知/0 → -"
t_contains "t('缓存命中率')" "$APP_SRC" "app.js：展示缓存命中率"
t_contains "t('查询数')" "$APP_SRC" "app.js：展示查询数"
t_contains "t('缓存大小')" "$APP_SRC" "app.js：展示 cache size"
t_contains "t('缓存 TTL')" "$APP_SRC" "app.js：展示 TTL"
t_contains 'DNS 缓存' "$APP_SRC" "app.js：DNS 缓存小节标题"
t_contains '${dnsCacheBlock(s)}' "$APP_SRC" "app.js：稳定性卡 DNS 块渲染 dnsCacheBlock"
t_contains "dns_cache_queries=128" "$APP_SRC" "app.js：演示数据含缓存指标（smoke 可渲染）"
t_contains 'dns_cache_ttl=0' "$APP_SRC" "app.js：演示数据含 ttl=0（未限制分支）"
t_contains 'dns_cache_hit_pct=34' "$APP_SRC" "app.js：演示数据含命中率"

for k in 'DNS 缓存' '缓存命中率' '日志行级近似' '查询数' '缓存大小' '缓存 TTL' '未限制' 'TTL 上限 / 下限（0 = 未限制）'; do
  t_contains "'$k': [" "$I18N_SRC" "i18n.js 有 en/ja 词条：$k"
done

if command -v node >/dev/null 2>&1; then
  NODE_CHK=$(cd "$ROOT/webui" && node --input-type=module -e '
    import { DICT, setLang, t, tf } from "./src/lib/i18n.js";
    const keys = ["DNS 缓存","缓存命中率","日志行级近似","查询数","缓存大小","缓存 TTL","未限制","TTL 上限 / 下限（0 = 未限制）"];
    const bad = [];
    for (const k of keys) {
      const v = DICT[k];
      if (!Array.isArray(v) || v.length < 2) { bad.push(k + ":missing"); continue; }
      if (!v[0] || !v[1]) bad.push(k + ":empty");
      if (v[0] === k) bad.push(k + ":en-same");
      if (v[1] === k) bad.push(k + ":ja-same");
      if (/[\u4e00-\u9fff]/.test(v[0])) bad.push(k + ":en-cjk");
      for (const [lang, col] of [["en", 0], ["ja", 1]]) {
        setLang(lang);
        if (t(k) !== v[col]) bad.push(k + ":" + lang + ":t=" + t(k) + "!=" + v[col]);
        if (tf(k) !== v[col]) bad.push(k + ":" + lang + ":tf=" + tf(k) + "!=" + v[col]);
      }
    }
    setLang("auto");
    if (bad.length) { console.error("bad: " + bad.join(" | ")); process.exit(1); }
    console.log("ok " + keys.length);
  ' 2>&1); NODE_RC=$?
  if [ "$NODE_RC" -eq 0 ]; then
    t_ok "缓存/TTL i18n 词条 en/ja 非空、en 无中文、t()/tf() 与词条一致（node 实测 $NODE_CHK）"
  else
    t_bad "缓存/TTL i18n 深检失败: $NODE_CHK"
  fi
else
  t_ok "跳过 node i18n 深检（无 node）"
fi

ASSET=$(ls "$ROOT"/webroot/assets/*.js 2>/dev/null | sed -n '1p')
t_file "$ASSET" "webroot/assets 有构建 JS 产物"
if [ -n "$ASSET" ]; then
  for s in 'dns_cache_hit_pct' 'dns_cache_queries_a' 'dns_cache_size' 'dns_cache_ttl' 'dns_cache_min_ttl' \
           'DNS 缓存' '缓存命中率' '查询数' '缓存大小' '缓存 TTL' '日志行级近似' '未限制' \
           'TTL 上限 / 下限（0 = 未限制）'; do
    if grep -qF -- "$s" "$ASSET" 2>/dev/null; then t_ok "构建产物含 [$s]（已重建）"; else t_bad "构建产物缺 [$s]（未重建？）"; fi
  done
fi

# 有 node + happy-dom 时做真实 DOM 渲染断言（en / ja）：演示数据应渲染出缓存块与新词条，en 下不残留中文
if command -v node >/dev/null 2>&1 && [ -d "$ROOT/webui/node_modules/happy-dom" ] && [ -n "$ASSET" ]; then
  for DOM_LANG in en ja; do
    DOM_OUT=$(cd "$ROOT/webui" && AH_DOM_LANG="$DOM_LANG" node --input-type=module <<'NODE' 2>&1
import { Window } from 'happy-dom';
import { readdirSync } from 'node:fs';
const lang = process.env.AH_DOM_LANG || 'en';
const win = new Window({ url: 'http://127.0.0.1:5174/' });
for (const k of Object.getOwnPropertyNames(win)) {
  if (k in globalThis) continue;
  try { const v = win[k]; if (typeof v === 'function' || (v && typeof v === 'object')) Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true }); } catch {}
}
for (const k of ['window', 'document', 'customElements', 'Element', 'Node', 'Document', 'CSSStyleSheet', 'requestAnimationFrame', 'getComputedStyle', 'navigator']) {
  try { Object.defineProperty(globalThis, k, { value: win[k], configurable: true, writable: true }); } catch {}
}
if (!win.Element.prototype.attachInternals) {
  win.Element.prototype.attachInternals = function () {
    return { setFormValue() {}, setValidity() {}, checkValidity() { return true; }, reportValidity() { return true; },
      get form() { return null; }, get labels() { return []; }, get validity() { return { valid: true }; },
      get willValidate() { return false; }, get validationMessage() { return ''; },
      states: { add() {}, delete() {}, has() { return false; } } };
  };
}
try { win.localStorage.setItem('ah.lang', lang); } catch {}
win.document.body.innerHTML = '<div id="app"></div>';
process.on('unhandledRejection', () => {});
const entry = readdirSync('../webroot/assets').find((f) => f.endsWith('.js'));
await import('../webroot/assets/' + entry);
await new Promise((r) => setTimeout(r, 800));
const text = document.getElementById('app')?.textContent || '';
const want = lang === 'ja'
  ? ['DNS キャッシュ', 'キャッシュヒット率', '34%', 'cached 37', 'forwarded 71', 'クエリ数', 'キャッシュサイズ', '1000', 'キャッシュ TTL', '無制限', 'TTL 上限 / 下限（0 = 無制限）']
  : ['DNS cache', 'Cache hit rate', '34%', 'cached 37', 'forwarded 71', 'Queries', 'Cache size', '1000', 'Cache TTL', 'Unlimited', 'TTL max / min (0 = unlimited)'];
const miss = want.filter((s) => !text.includes(s));
const leaks = lang === 'en' ? ['DNS 缓存', '缓存命中率', '查询数', '缓存大小', '未限制'].filter((s) => text.includes(s)) : [];
if (miss.length || leaks.length) {
  console.error('DOM ' + lang + ' miss=' + JSON.stringify(miss) + ' leaks=' + JSON.stringify(leaks));
  process.exit(1);
}
console.log('DOM ' + lang + ' ok (' + want.length + ' strings)');
NODE
); DOM_RC=$?
    if [ "$DOM_RC" -eq 0 ]; then t_ok "happy-dom 实渲染（$DOM_LANG）：缓存/TTL 块 + i18n — $DOM_OUT"; else t_bad "happy-dom 实渲染（$DOM_LANG）失败: $DOM_OUT"; fi
  done
else
  t_ok "跳过 happy-dom 实渲染（无 node / webui/node_modules 未安装 / 没有构建产物）"
fi

# ============================================================================
echo "== 5. 管道卫生 + sh -n =="
# ============================================================================
PIPE_BAD=$(grep -hE '\|[[:space:]]*grep -[a-zA-Z]*q' "$API" "$STATUS" "$TESTDIR/test_cache_ui.sh" 2>/dev/null | wc -l | tr -d ' \r\n')
t_eq "$PIPE_BAD" 0 "api.sh / status.sh / test_cache_ui.sh 没有 grep -q 提前退出管道"
for f in "$API" "$STATUS" "$TESTDIR/test_cache_ui.sh"; do
  sh -n "$f" 2>/dev/null
  t_zero $? "sh -n ${f##*/}"
done

t_summary
