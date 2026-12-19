#!/system/bin/sh
# tools/shang-correlate.sh —— S-hang 关联报告（events + context/tail + dns-rtt + dns-rtt-direct），只读（1.96；1.97 加 --probe-fails）
#
# 背景：docs/56 的手工对拍（每个 dns_stopped_watch 前 45s 最近 RTT）已脚本化；1.95 起
# dns_watch_context 末尾带 dnslog_tail（docs/57），另有直连主上游 dns-rtt-direct.tsv（docs/58，9 列）。
# 本工具把 events / context / tail 域名 / RTT / direct / 随后 force_fb+dns_proxy_start 一次对齐，
# 并输出自然 S-hang 汇总。只读：不改/不删/不创建任何文件；输出只到 stdout/stderr；不 SSH、不触发重启。
# 1.97：--probe-fails 追加 probe-fail 分节（dns_probe_fail + dns_probe_fail_context 21 字段 / recvq=0 候选 /
# 后续 dns_probe_fallback / dns_probe_restart / dns_upstream_fallback / dns_proxy_start / dns_probe_ok 恢复），
# 默认不输出该分节；旧事件块与旧 summary 字段/顺序/数值完全不变。
#
# 用法：
#   shang-correlate.sh [--date YYYY-MM-DD | --events FILE]
#                      [--rtt FILE] [--direct FILE]
#                      [--since TS] [--until TS] [--last N]
#                      [--test-window START-END]... [--top N] [--probe-fails] [--help]
#
# 默认输入（env 可覆盖目录）：
#   events  = ${AH_STATE_DIR:-/data/local/tmp/ah_state}/events-<date>.jsonl（date 默认今天，date +%Y-%m-%d）
#   dns-rtt = ${AH_NET_DIR:-/data/local/tmp/ah_net}/dns-rtt.tsv（8 列，见 docs/46/56）
#   direct  = ${AH_NET_DIR:-/data/local/tmp/ah_net}/dns-rtt-direct.tsv（9 列，见 docs/58）
#
# 选项：
#   --date DATE         选择 events-YYYY-MM-DD.jsonl（与 --events 互斥）
#   --events FILE       直接指定事件 JSONL
#   --rtt FILE          覆盖 dns-rtt.tsv
#   --direct FILE       覆盖 dns-rtt-direct.tsv
#   --since TS          只看 ts >= TS 的 dns_stopped_watch（epoch 秒，含边界）
#   --until TS          只看 ts <= TS 的 dns_stopped_watch（epoch 秒，含边界）
#   --last N            在 --since/--until 过滤后只取最后 N 个 dns_stopped_watch（N>=1）
#   --test-window A-B   可重复；ts 落在 [A,B] 的事件标 scope=test（不计入“自然 S-hang”）；epoch 秒
#   --top N             tail Top 输出前 N 个域名（默认 5；0=全部）
#   --probe-fails       追加 probe-fail 分节（旧 blocks/summary 不变）：每个 dns_probe_fail 锚点 1 块 +
#                       dns_probe_fail_context（21 字段；recvq=0 有效/recvq=- 不可读，recvq_zero=1/0）+
#                       后续 fallback/restart/upstream_fallback/proxy_start/下一 dns_probe_ok（到恢复）；
#                       再输出 probe_fail_* 汇总；不传该选项时输出与 1.96 完全一致（无该分节）。
#   -h, --help          本帮助
#
# 口径（细节见 docs/61）：
#   kind：detail 有 recvq= → S；否则 state=T → T；否则 O。
#   scope：在 --test-window 内 → test；否则 S → natural；T → T；其它 → other。
#          无 --test-window 时所有 S 都算自然（低阈值压测/演练请显式传 --test-window）。
#   context：同 ts、紧随 dns_stopped_watch 之后的 dns_watch_context（dns_probe_fail_context 不配）。
#   tail：dnslog_tail 按 | 分段，取最后一条 query[...] 的域名；reply 域名另给。
#   rtt：前 45s（含 ts-45 与 ts）内 ts 最大的一条 dns-rtt.tsv；base=第 4 列，extras=第 8 列；数值 >=200 记 ge200。
#   direct：同窗口/同法取 dns-rtt-direct.tsv；primary 的 base/extras 任一 >=200 记 direct_any_ge200；
#           ctrl 列单独统计；rc!=0 但 ms>=200（如超时 1000/1）仍计 ge200（与 dns-rtt-direct report 一致）。
#   follow：随后 10s = [ts, ts+10]（含边界）；force_fb 用 dns_upstream_fallback 事件（含同 ts 先写出的
#           shang_burst fallback），dns_proxy_start 单列；dns_upstream_switch 不算 force_fb。
#   summary：自然 S-hang = kind=S 且 scope=natural；RTT/direct/tail Top 均只统计自然 S-hang。
#           force_fb 数 = events 文件（受 --since/--until 过滤、不受 --last 影响）里的 dns_upstream_fallback 数；
#           follow_* 是选中事件随后 10s 实际出现的事件数。
#   probe-fail（仅 --probe-fails）：锚点 = dns_probe_fail（只在 fails 0→1 写，fails 恒 1）；配紧随其后同 ts 或
#           +1s 内（未占用）的 dns_probe_fail_context；recvq=0 有效（recvq_zero=1）、recvq=- 不可读（recvq_zero=0）；
#           follow 到首个 dns_probe_ok（锚点→恢复）或下一个 dns_probe_fail 前/EOF；dns_proxy_start 只认
#           dns_probe_restart 后 10s 内（[restart.ts, restart.ts+10]）；two_strike=1 表示有 restart 且 state!=T；
#           --since/--until 同样筛 probe_fail 锚点；--last 对 stopped_watch 与 probe_fail 锚点各自取最后 N 个；
#           --test-window 给 probe_fail 锚点标 scope=test|natural；probe_fail_total 仍是全文件锚点数。
#   缺文件：events 缺失/不可读 → 仍打印报告与零汇总，stderr 提示，rc=1；events 存在但为空 → rc=0。
#           dns-rtt/direct 缺失或为空 → 对应字段 -/miss、比例 0.0，rc 仍 0。
#   time：用 date -d "@ts" 转本地时间 YYYY-MM-DDTHH:MM:SS（不依赖 gawk 时间函数；date 失败则 -）。
#   不使用会提前退出的读端管道；events/TSV 由 awk 全量读取（见 docs/24）。
set -u

AH_STATE_DIR=${AH_STATE_DIR:-/data/local/tmp/ah_state}
AH_NET_DIR=${AH_NET_DIR:-/data/local/tmp/ah_net}

DATE_ARG=""
EVENTS=""
RTT=""
DIRECT=""
SINCE=""
UNTIL=""
LAST=""
TOP="5"
TEST_WINDOWS=""
PROBE_FAILS=0

help() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}
die() { printf 'shang-correlate: %s\n' "$*" >&2; exit 2; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --date)
      [ "$#" -ge 2 ] || die "--date 需要 YYYY-MM-DD"
      DATE_ARG=$2; shift 2 ;;
    --events)
      [ "$#" -ge 2 ] || die "--events 需要 FILE"
      EVENTS=$2; shift 2 ;;
    --rtt)
      [ "$#" -ge 2 ] || die "--rtt 需要 FILE"
      RTT=$2; shift 2 ;;
    --direct)
      [ "$#" -ge 2 ] || die "--direct 需要 FILE"
      DIRECT=$2; shift 2 ;;
    --since)
      [ "$#" -ge 2 ] || die "--since 需要 epoch 秒"
      is_uint "$2" || die "invalid --since (want epoch seconds): $2"
      SINCE=$2; shift 2 ;;
    --until)
      [ "$#" -ge 2 ] || die "--until 需要 epoch 秒"
      is_uint "$2" || die "invalid --until (want epoch seconds): $2"
      UNTIL=$2; shift 2 ;;
    --last)
      [ "$#" -ge 2 ] || die "--last 需要正整数 N"
      is_uint "$2" || die "invalid --last (want N>=1): $2"
      [ "$2" -ge 1 ] || die "invalid --last (want N>=1): $2"
      LAST=$2; shift 2 ;;
    --test-window)
      [ "$#" -ge 2 ] || die "--test-window 需要 START-END（epoch 秒）"
      _w=$2
      case "$_w" in *-*-*) die "invalid --test-window (want START-END): $_w" ;; *-*) ;; *) die "invalid --test-window (want START-END): $_w" ;; esac
      _ws=${_w%%-*}; _we=${_w#*-}
      is_uint "$_ws" || die "invalid --test-window start: $_w"
      is_uint "$_we" || die "invalid --test-window end: $_w"
      [ "$_ws" -le "$_we" ] || die "invalid --test-window (start > end): $_w"
      TEST_WINDOWS="${TEST_WINDOWS:+$TEST_WINDOWS,}$_ws-$_we"
      shift 2 ;;
    --top)
      [ "$#" -ge 2 ] || die "--top 需要非负整数 N"
      is_uint "$2" || die "invalid --top (want N>=0): $2"
      TOP=$2; shift 2 ;;
    --probe-fails)
      PROBE_FAILS=1; shift ;;
    -h|--help)
      help; exit 0 ;;
    *) die "未知参数: $1（用 --help 看用法）" ;;
  esac
done

[ -z "$EVENTS" ] || [ -z "$DATE_ARG" ] || die "--date 与 --events 不能同时指定"
if [ -z "$EVENTS" ]; then
  if [ -z "$DATE_ARG" ]; then DATE_ARG=$(date +%Y-%m-%d 2>/dev/null); fi
  [ -n "$DATE_ARG" ] || die "无法确定今天日期（date +%Y-%m-%d 失败）"
  case "$DATE_ARG" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) die "invalid --date (want YYYY-MM-DD): $DATE_ARG" ;;
  esac
  EVENTS="$AH_STATE_DIR/events-$DATE_ARG.jsonl"
fi
[ -n "$RTT" ] || RTT="$AH_NET_DIR/dns-rtt.tsv"
[ -n "$DIRECT" ] || DIRECT="$AH_NET_DIR/dns-rtt-direct.tsv"

E_EXISTS=0; [ -f "$EVENTS" ] && E_EXISTS=1
E_NONEMPTY=0; [ -f "$EVENTS" ] && [ -s "$EVENTS" ] && E_NONEMPTY=1
R_EXISTS=0; [ -f "$RTT" ] && R_EXISTS=1
R_NONEMPTY=0; [ -f "$RTT" ] && [ -s "$RTT" ] && R_NONEMPTY=1
D_EXISTS=0; [ -f "$DIRECT" ] && D_EXISTS=1
D_NONEMPTY=0; [ -f "$DIRECT" ] && [ -s "$DIRECT" ] && D_NONEMPTY=1

[ "$E_EXISTS" = 1 ] || printf 'shang-correlate: events file missing: %s\n' "$EVENTS" >&2
[ "$R_EXISTS" = 1 ] || printf 'shang-correlate: dns-rtt TSV missing: %s\n' "$RTT" >&2
[ "$D_EXISTS" = 1 ] || printf 'shang-correlate: dns-rtt-direct TSV missing: %s\n' "$DIRECT" >&2

SC_EVENTS_FILE="$EVENTS" SC_RTT_FILE="$RTT" SC_DIRECT_FILE="$DIRECT" \
awk -v E_EXISTS="$E_EXISTS" -v E_NONEMPTY="$E_NONEMPTY" \
    -v R_EXISTS="$R_EXISTS" -v R_NONEMPTY="$R_NONEMPTY" \
    -v D_EXISTS="$D_EXISTS" -v D_NONEMPTY="$D_NONEMPTY" \
    -v SINCE="$SINCE" -v UNTIL="$UNTIL" -v LAST="$LAST" -v TOP="$TOP" \
    -v TEST_WINDOWS="$TEST_WINDOWS" -v PROBE_FAILS="$PROBE_FAILS" \
    -v BEFORE_S=45 -v AFTER_S=10 '
function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function dash(s) { return (s == "") ? "-" : s }

function kv_get(detail, key,   n, a, i) {
  n = split(detail, a, " ")
  for (i = 1; i <= n; i++) {
    if (a[i] == "") continue
    if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
  }
  return "-"
}

function json_num(line, key,   re, s) {
  re = "\"" key "\"[ \t]*:[ \t]*[0-9]+"
  if (!match(line, re)) return ""
  s = substr(line, RSTART, RLENGTH)
  sub(/^.*:[ \t]*/, "", s)
  return s
}

function json_str(line, key,   re, p, i, c, out, esc, n) {
  re = "\"" key "\"[ \t]*:[ \t]*\""
  if (!match(line, re)) return ""
  p = RSTART + RLENGTH
  n = length(line); out = ""; esc = 0
  for (i = p; i <= n; i++) {
    c = substr(line, i, 1)
    if (esc) {
      if (c == "n") out = out "\n"
      else if (c == "t") out = out "\t"
      else if (c == "r") out = out "\r"
      else out = out c
      esc = 0
    } else if (c == "\\") {
      esc = 1
    } else if (c == "\"") {
      break
    } else {
      out = out c
    }
  }
  return out
}

function fmt_time(t,   key, cmd, s) {
  key = t ""
  if (key in tm_cache) return tm_cache[key]
  s = ""
  cmd = "date -d \"@" t "\" \"+%Y-%m-%dT%H:%M:%S\" 2>/dev/null"
  cmd | getline s
  close(cmd)
  sub(/\r$/, "", s)
  if (s == "") {
    cmd = "date -r " t " \"+%Y-%m-%dT%H:%M:%S\" 2>/dev/null"
    cmd | getline s
    close(cmd)
    sub(/\r$/, "", s)
  }
  if (s == "") s = "-"
  tm_cache[key] = s
  return s
}

# 解析 extras=`name=ms/rc;...`；结果放全局 EX_*：
#   EX_PRESENT=1/0  EX_OBS=1/0（有数值 ms 或 rc）  EX_ANY=1/0/-  EX_LIST=name=ms/rc,...|none|-
function extras_scan(raw,   em, k, it, eq, evv, sl, ms, rc) {
  EX_PRESENT = 0; EX_OBS = 0; EX_ANY = "-"; EX_LIST = "-"
  raw = trim(raw)
  if (raw == "" || raw == "-") return
  EX_PRESENT = 1; EX_ANY = 0; EX_LIST = "none"
  em = split(raw, exa, ";")
  for (k = 1; k <= em; k++) {
    it = trim(exa[k])
    if (it == "") continue
    eq = index(it, "=")
    if (eq <= 1) continue
    evv = substr(it, eq + 1)
    sl = index(evv, "/")
    if (sl > 0) { ms = substr(evv, 1, sl - 1); rc = substr(evv, sl + 1) } else { ms = evv; rc = "" }
    if (ms ~ /^[0-9]+$/ || rc ~ /^[0-9]+$/) EX_OBS = 1
    if (ms ~ /^[0-9]+$/ && ms + 0 >= 200) {
      EX_ANY = 1
      if (EX_LIST == "none") EX_LIST = it; else EX_LIST = EX_LIST "," it
    }
  }
}

# 解析 dnslog_tail：| 分段；TQ=最后 query[...] 域名，TR=最后 reply 域名，TN=段数，TL=最后一段类型（query/reply/other/none）。
function tail_parse(tail,   n, a, i, seg, p, rest, e, c) {
  TQ = ""; TR = ""; TN = 0; TL = "none"
  if (tail == "" || tail == "-") return
  n = split(tail, a, "|")
  for (i = 1; i <= n; i++) {
    seg = a[i]
    if (seg == "") continue
    TN++
    if (index(seg, "query[") > 0) TL = "query"
    else if (index(seg, "reply") > 0) TL = "reply"
    else TL = "other"
    p = index(seg, "query[")
    if (p > 0) {
      rest = substr(seg, p + 6)
      e = index(rest, "]")
      if (e > 0) {
        rest = substr(rest, e + 1)
        sub(/^[_ ]+/, "", rest)
        sub(/[_ ]from[_ ].*$/, "", rest)
        sub(/[_ ].*$/, "", rest)
        if (rest != "") TQ = rest
      }
    }
    p = index(seg, "reply")
    if (p > 0) {
      rest = substr(seg, p + 5)
      c = substr(rest, 1, 1)
      if (c == "_" || c == " ") {
        sub(/^[_ ]+/, "", rest)
        sub(/[_ ]is[_ ].*$/, "", rest)
        sub(/[_ ].*$/, "", rest)
        if (rest != "") TR = rest
      }
    }
  }
}

BEGIN {
  eOK = E_EXISTS + 0; eData = E_NONEMPTY + 0
  rOK = R_EXISTS + 0; rData = R_NONEMPTY + 0
  dOK = D_EXISTS + 0; dData = D_NONEMPTY + 0
  beforeS = BEFORE_S + 0; afterS = AFTER_S + 0; topN = TOP + 0
  lastN = (LAST == "") ? 0 : LAST + 0
  evPath = ENVIRON["SC_EVENTS_FILE"]
  rttPath = ENVIRON["SC_RTT_FILE"]
  dirPath = ENVIRON["SC_DIRECT_FILE"]

  twN = 0
  if (TEST_WINDOWS != "") {
    tn = split(TEST_WINDOWS, tw, ",")
    for (i = 1; i <= tn; i++) {
      if (tw[i] == "") continue
      p = index(tw[i], "-")
      twN++
      twS[twN] = substr(tw[i], 1, p - 1) + 0
      twE[twN] = substr(tw[i], p + 1) + 0
    }
  }

  # ---- read events JSONL ----
  evN = 0; bad = 0; eErr = 0; st = 0
  if (eOK && eData) {
    while ((st = (getline line < evPath)) > 0) {
      sub(/\r$/, "", line)
      if (line ~ /^[ \t]*$/) continue
      ts = json_num(line, "ts")
      nm = json_str(line, "event")
      if (ts == "" || nm == "") { bad++; continue }
      dt = json_str(line, "detail")
      evN++
      ev_ts[evN] = ts + 0
      ev_name[evN] = nm
      ev_detail[evN] = dt
    }
    close(evPath)
    if (st < 0) eErr = 1
  }

  # ---- read dns-rtt.tsv ----
  rN = 0; rErr = 0; st = 0
  if (rOK && rData) {
    while ((st = (getline line < rttPath)) > 0) {
      sub(/\r$/, "", line)
      if (line == "") continue
      nf = split(line, f, "\t")
      if (nf < 1 || f[1] !~ /^[0-9]+$/) continue
      rN++
      r_ts[rN] = f[1] + 0
      r_primary[rN] = (nf >= 2) ? dash(f[2]) : "-"
      r_base[rN] = (nf >= 4) ? dash(f[4]) : "-"
      raw = (nf >= 8) ? f[8] : ""
      r_extras_raw[rN] = (raw == "" || raw == "-") ? "-" : raw
      extras_scan(raw)
      r_extras_present[rN] = EX_PRESENT
      r_extras_any[rN] = EX_ANY
      r_extras_ge_list[rN] = EX_LIST
      r_base_ge200[rN] = (r_base[rN] ~ /^[0-9]+$/) ? ((r_base[rN] + 0 >= 200) ? 1 : 0) : "-"
    }
    close(rttPath)
    if (st < 0) rErr = 1
  }

  # ---- read dns-rtt-direct.tsv ----
  dN = 0; dErr = 0; st = 0
  if (dOK && dData) {
    while ((st = (getline line < dirPath)) > 0) {
      sub(/\r$/, "", line)
      if (line == "") continue
      nf = split(line, f, "\t")
      if (nf < 1 || f[1] !~ /^[0-9]+$/) continue
      dN++
      d_ts[dN] = f[1] + 0
      d_primary[dN] = (nf >= 2) ? dash(f[2]) : "-"
      d_base[dN] = (nf >= 3) ? dash(f[3]) : "-"
      d_base_rc[dN] = (nf >= 4) ? dash(f[4]) : "-"
      raw = (nf >= 5) ? f[5] : ""
      d_extras_raw[dN] = (raw == "" || raw == "-") ? "-" : raw
      extras_scan(raw)
      d_extras_present[dN] = EX_PRESENT
      d_extras_any[dN] = EX_ANY
      d_extras_ge_list[dN] = EX_LIST
      extra_obs = EX_OBS
      d_ctrl[dN] = (nf >= 6) ? dash(f[6]) : "-"
      d_ctrl_base[dN] = (nf >= 7) ? dash(f[7]) : "-"
      d_ctrl_base_rc[dN] = (nf >= 8) ? dash(f[8]) : "-"
      raw = (nf >= 9) ? f[9] : ""
      d_ctrl_extras_raw[dN] = (raw == "" || raw == "-") ? "-" : raw
      extras_scan(raw)
      ctrl_extra_obs = EX_OBS
      d_ctrl_extras_present[dN] = EX_PRESENT
      d_ctrl_extras_any[dN] = EX_ANY
      d_ctrl_extras_ge_list[dN] = EX_LIST
      d_base_ge200[dN] = (d_base[dN] ~ /^[0-9]+$/) ? ((d_base[dN] + 0 >= 200) ? 1 : 0) : "-"
      base_obs = (d_base[dN] ~ /^[0-9]+$/ || d_base_rc[dN] ~ /^[0-9]+$/) ? 1 : 0
      d_prim_obs[dN] = (base_obs == 1 || extra_obs == 1) ? 1 : 0
      if (d_base_ge200[dN] == "-" && d_extras_any[dN] == "-") d_any[dN] = "-"
      else if (d_base_ge200[dN] == 1 || d_extras_any[dN] == 1) d_any[dN] = 1
      else d_any[dN] = 0
      ctrl_base_obs = (d_ctrl_base[dN] ~ /^[0-9]+$/ || d_ctrl_base_rc[dN] ~ /^[0-9]+$/) ? 1 : 0
      d_ctrl_obs[dN] = (ctrl_base_obs == 1 || ctrl_extra_obs == 1) ? 1 : 0
      d_ctrl_base_ge200[dN] = (d_ctrl_base[dN] ~ /^[0-9]+$/) ? ((d_ctrl_base[dN] + 0 >= 200) ? 1 : 0) : "-"
      if (d_ctrl_base_ge200[dN] == "-" && d_ctrl_extras_any[dN] == "-") d_ctrl_any[dN] = "-"
      else if (d_ctrl_base_ge200[dN] == 1 || d_ctrl_extras_any[dN] == 1) d_ctrl_any[dN] = 1
      else d_ctrl_any[dN] = 0
    }
    close(dirPath)
    if (st < 0) dErr = 1
  }

  # ---- pair stopped_watch with following same-ts dns_watch_context ----
  for (i = 1; i <= evN; i++) {
    ctx_of[i] = 0
    if (ev_name[i] != "dns_stopped_watch") continue
    for (j = i + 1; j <= evN; j++) {
      if (ev_ts[j] != ev_ts[i]) continue
      if (ev_name[j] == "dns_watch_context" && !ctx_used[j]) {
        ctx_of[i] = j; ctx_used[j] = 1; break
      }
    }
  }

  # ---- select stopped_watch events ----
  selN = 0; stoppedTotal = 0
  for (i = 1; i <= evN; i++) {
    if (ev_name[i] != "dns_stopped_watch") continue
    stoppedTotal++
    if (SINCE != "" && ev_ts[i] < SINCE + 0) continue
    if (UNTIL != "" && ev_ts[i] > UNTIL + 0) continue
    selN++; sel[selN] = i
  }
  if (lastN > 0 && selN > lastN) {
    drop = selN - lastN
    for (k = 1; k <= selN - drop; k++) sel[k] = sel[k + drop]
    selN -= drop
  }

  # ---- per-event correlation ----
  for (k = 1; k <= selN; k++) {
    i = sel[k]; ts = ev_ts[i]; detail = ev_detail[i]
    rqv = kv_get(detail, "recvq")
    kvstate = kv_get(detail, "state")
    if (rqv != "-") { kind = "S" } else { rqv = "-"; kind = (kvstate == "T" || kvstate == "t") ? "T" : "O" }
    pidv = kv_get(detail, "pid")
    inTest = 0
    for (w = 1; w <= twN; w++) if (ts >= twS[w] && ts <= twE[w]) inTest = 1
    if (inTest) scope = "test"
    else if (kind == "T") scope = "T"
    else if (kind == "S") scope = "natural"
    else scope = "other"
    kind_of[k] = kind; scope_of[k] = scope; rq_of[k] = rqv; pid_of[k] = pidv
    ts_of[k] = ts; evi_of[k] = i; ctxsel[k] = ctx_of[i]

    if (ctx_of[i] > 0) {
      tail_parse(kv_get(ev_detail[ctx_of[i]], "dnslog_tail"))
      tq_of[k] = TQ; tr_of[k] = TR; tn_of[k] = TN
    } else {
      tq_of[k] = ""; tr_of[k] = ""; tn_of[k] = 0
    }

    br = 0
    for (j = 1; j <= rN; j++) {
      if (r_ts[j] <= ts && r_ts[j] >= ts - beforeS) {
        if (br == 0 || r_ts[j] >= r_ts[br]) br = j
      }
    }
    rtt_of[k] = br

    bd = 0
    for (j = 1; j <= dN; j++) {
      if (d_ts[j] <= ts && d_ts[j] >= ts - beforeS) {
        if (bd == 0 || d_ts[j] >= d_ts[bd]) bd = j
      }
    }
    dir_of[k] = bd

    fb = 0; px = 0
    for (j = 1; j <= evN; j++) {
      et = ev_ts[j]
      if (et < ts || et > ts + afterS) continue
      if (ev_name[j] == "dns_upstream_fallback") {
        if (fb == 0 || et < ev_ts[fb]) fb = j
      } else if (ev_name[j] == "dns_proxy_start") {
        if (px == 0 || et < ev_ts[px]) px = j
      }
    }
    fb_of[k] = fb; px_of[k] = px
  }

  # ---- header ----
  print "# shang-correlate: S-hang correlation report (read-only)"
  printf "events_file=%s\n", evPath
  estat = (!eOK) ? "missing" : (eErr ? "unreadable" : ((evN > 0) ? "ok" : "empty"))
  rstat = (!rOK) ? "missing" : (rErr ? "unreadable" : ((rN > 0) ? "ok" : "empty"))
  dstat = (!dOK) ? "missing" : (dErr ? "unreadable" : ((dN > 0) ? "ok" : "empty"))
  printf "events_status=%s\n", estat
  printf "events_lines=%d malformed=%d\n", evN, bad
  printf "dns_rtt_file=%s\n", rttPath
  printf "dns_rtt_status=%s\n", rstat
  printf "dns_rtt_samples=%d\n", rN
  printf "dns_rtt_direct_file=%s\n", dirPath
  printf "dns_rtt_direct_status=%s\n", dstat
  printf "dns_rtt_direct_samples=%d\n", dN
  printf "filters=since=%s until=%s last=%s test_windows=%s top=%d\n", (SINCE == "" ? "-" : SINCE), (UNTIL == "" ? "-" : UNTIL), ((LAST == "") ? "all" : LAST), ((twN > 0) ? TEST_WINDOWS : "none"), topN
  printf "lookup=before_s=%d after_s=%d\n", beforeS, afterS

  # ---- per-event blocks ----
  for (k = 1; k <= selN; k++) {
    i = evi_of[k]; ts = ts_of[k]
    print ""
    printf "event=%d/%d time=%s ts=%d kind=%s scope=%s\n", k, selN, fmt_time(ts), ts, kind_of[k], scope_of[k]
    printf "detail=%s\n", ev_detail[i]
    printf "recvq=%s pid=%s\n", rq_of[k], pid_of[k]

    ci = ctxsel[k]
    if (ci > 0) {
      cd = ev_detail[ci]
      printf "context=present state=%s wchan=%s load1=%s memavail=%s dnslog=%s dns_probe=%s dns_fails=%s dns_up=%s fail_open=%s dns_failover=%s vpn=%s probe_ts=%s\n", kv_get(cd, "state"), kv_get(cd, "wchan"), kv_get(cd, "load1"), kv_get(cd, "memavail"), kv_get(cd, "dnslog"), kv_get(cd, "dns_probe"), kv_get(cd, "dns_fails"), kv_get(cd, "dns_up"), kv_get(cd, "fail_open"), kv_get(cd, "dns_failover"), kv_get(cd, "vpn"), kv_get(cd, "probe_ts")
      printf "dnslog_tail=%s\n", kv_get(cd, "dnslog_tail")
      printf "tail_last_query=%s tail_last_reply=%s tail_lines=%d\n", dash(tq_of[k]), dash(tr_of[k]), tn_of[k]
    } else {
      printf "context=missing state=- wchan=- load1=- memavail=- dnslog=- dns_probe=- dns_fails=- dns_up=- fail_open=- dns_failover=- vpn=- probe_ts=-\n"
      printf "dnslog_tail=-\n"
      printf "tail_last_query=- tail_last_reply=- tail_lines=0\n"
    }

    ri = rtt_of[k]
    if (ri > 0) {
      if (r_base_ge200[ri] == "-" && r_extras_any[ri] == "-") rany = "-"
      else if (r_base_ge200[ri] == 1 || r_extras_any[ri] == 1) rany = 1
      else rany = 0
      printf "rtt=hit rtt_ts=%d rtt_age_s=%d rtt_primary=%s rtt_base_ms=%s rtt_base_ge200=%s rtt_extras=%s rtt_extras_ge200=%s rtt_any_ge200=%s\n", r_ts[ri], ts - r_ts[ri], r_primary[ri], r_base[ri], r_base_ge200[ri], r_extras_raw[ri], r_extras_ge_list[ri], rany
    } else {
      printf "rtt=miss rtt_ts=- rtt_age_s=- rtt_primary=- rtt_base_ms=- rtt_base_ge200=- rtt_extras=- rtt_extras_ge200=- rtt_any_ge200=-\n"
    }

    di = dir_of[k]
    if (di > 0) {
      printf "direct=hit direct_ts=%d direct_age_s=%d direct_primary=%s direct_primary_observed=%d direct_base_ms=%s direct_base_rc=%s direct_base_ge200=%s direct_extras=%s direct_extras_ge200=%s direct_any_ge200=%s\n", d_ts[di], ts - d_ts[di], d_primary[di], d_prim_obs[di], d_base[di], d_base_rc[di], d_base_ge200[di], d_extras_raw[di], d_extras_ge_list[di], d_any[di]
      printf "direct_ctrl=%s direct_ctrl_base_ms=%s direct_ctrl_base_rc=%s direct_ctrl_base_ge200=%s direct_ctrl_extras=%s direct_ctrl_extras_ge200=%s direct_ctrl_any_ge200=%s direct_ctrl_observed=%d\n", d_ctrl[di], d_ctrl_base[di], d_ctrl_base_rc[di], d_ctrl_base_ge200[di], d_ctrl_extras_raw[di], d_ctrl_extras_ge_list[di], d_ctrl_any[di], d_ctrl_obs[di]
    } else {
      printf "direct=miss direct_ts=- direct_age_s=- direct_primary=- direct_primary_observed=- direct_base_ms=- direct_base_rc=- direct_base_ge200=- direct_extras=- direct_extras_ge200=- direct_any_ge200=-\n"
      printf "direct_ctrl=- direct_ctrl_base_ms=- direct_ctrl_base_rc=- direct_ctrl_base_ge200=- direct_ctrl_extras=- direct_ctrl_extras_ge200=- direct_ctrl_any_ge200=- direct_ctrl_observed=-\n"
    }

    fbi = fb_of[k]
    if (fbi > 0) {
      printf "follow_force_fb=1 follow_force_fb_ts=%d follow_force_fb_reason=%s follow_force_fb_ttl=%s\n", ev_ts[fbi], kv_get(ev_detail[fbi], "reason"), kv_get(ev_detail[fbi], "ttl")
    } else {
      printf "follow_force_fb=0 follow_force_fb_ts=- follow_force_fb_reason=- follow_force_fb_ttl=-\n"
    }
    pxi = px_of[k]
    if (pxi > 0) {
      printf "follow_proxy_start=1 follow_proxy_start_ts=%d follow_proxy_start_pid=%s\n", ev_ts[pxi], kv_get(ev_detail[pxi], "pid")
    } else {
      printf "follow_proxy_start=0 follow_proxy_start_ts=- follow_proxy_start_pid=-\n"
    }
  }

  # ---- summary ----
  natural = 0; testS = 0; tN = 0; otherN = 0
  withCtx = 0; natWithCtx = 0
  tailQ = 0; rttM = 0; rttBN = 0; rttBG = 0; rttEM = 0; rttEG = 0
  dirM = 0; dirPMiss = 0; dirG = 0; dirCtrlM = 0; dirCtrlG = 0
  followFb = 0; natFollowFb = 0; followPx = 0; natFollowPx = 0

  for (k = 1; k <= selN; k++) {
    kind = kind_of[k]; scope = scope_of[k]
    if (kind == "S" && scope == "natural") natural++
    else if (kind == "S" && scope == "test") testS++
    else if (kind == "T") tN++
    else otherN++
    if (ctxsel[k] > 0) {
      withCtx++
      if (kind == "S" && scope == "natural") natWithCtx++
    }
    if (fb_of[k] > 0) {
      followFb++
      if (kind == "S" && scope == "natural") natFollowFb++
    }
    if (px_of[k] > 0) {
      followPx++
      if (kind == "S" && scope == "natural") natFollowPx++
    }
    if (kind == "S" && scope == "natural") {
      if (tq_of[k] != "") { tailQ++; domCnt[tq_of[k]]++ }
      ri = rtt_of[k]
      if (ri > 0) {
        rttM++
        if (r_base[ri] ~ /^[0-9]+$/) rttBN++
        if (r_base_ge200[ri] == 1) rttBG++
        if (r_extras_present[ri] == 1) {
          rttEM++
          if (r_extras_any[ri] == 1) rttEG++
        }
      }
      di = dir_of[k]
      if (di > 0) {
        dirM++
        if (d_prim_obs[di] == 0) dirPMiss++
        if (d_any[di] == 1) dirG++
        if (d_ctrl_obs[di] == 1) {
          dirCtrlM++
          if (d_ctrl_any[di] == 1) dirCtrlG++
        }
      }
    }
  }

  fbTotal = 0; fbBurst = 0; fbOther = 0; pxTotal = 0
  for (j = 1; j <= evN; j++) {
    if (SINCE != "" && ev_ts[j] < SINCE + 0) continue
    if (UNTIL != "" && ev_ts[j] > UNTIL + 0) continue
    if (ev_name[j] == "dns_upstream_fallback") {
      fbTotal++
      if (index(ev_detail[j], "reason=shang_burst") > 0) fbBurst++; else fbOther++
    } else if (ev_name[j] == "dns_proxy_start") {
      pxTotal++
    }
  }

  print ""
  print "# --- summary ---"
  printf "stopped_watch_total=%d\n", stoppedTotal
  printf "selected=%d\n", selN
  printf "natural_s_hang=%d\n", natural
  printf "test_s_hang=%d\n", testS
  printf "t_events=%d\n", tN
  printf "other_events=%d\n", otherN
  printf "with_context=%d\n", withCtx
  printf "without_context=%d\n", selN - withCtx
  printf "natural_with_context=%d\n", natWithCtx
  printf "tail_query_natural=%d\n", tailQ
  nd = 0
  for (dom in domCnt) { nd++; doms[nd] = dom }
  for (a = 1; a <= nd; a++) {
    for (b = a + 1; b <= nd; b++) {
      if (domCnt[doms[b]] > domCnt[doms[a]] || (domCnt[doms[b]] == domCnt[doms[a]] && doms[b] < doms[a])) {
        tmp = doms[a]; doms[a] = doms[b]; doms[b] = tmp
      }
    }
  }
  printf "tail_top_n=%d\n", nd
  lim = nd
  if (topN > 0 && topN < nd) lim = topN
  for (a = 1; a <= lim; a++) {
    d = doms[a]; c = domCnt[d]
    printf "tail_top=%d domain=%s count=%d pct=%.1f\n", a, d, c, (tailQ > 0 ? 100 * c / tailQ : 0)
  }
  if (nd == 0) print "tail_top=none"
  printf "rtt_matched=%d\n", rttM
  printf "rtt_base_numeric=%d\n", rttBN
  printf "rtt_base_ge200_events=%d\n", rttBG
  printf "rtt_base_ge200_pct=%.1f\n", (rttM > 0 ? 100 * rttBG / rttM : 0)
  printf "rtt_extras_matched=%d\n", rttEM
  printf "rtt_extras_ge200_events=%d\n", rttEG
  printf "rtt_extras_ge200_pct=%.1f\n", (rttEM > 0 ? 100 * rttEG / rttEM : 0)
  printf "direct_matched=%d\n", dirM
  printf "direct_primary_missing=%d\n", dirPMiss
  printf "direct_ge200_events=%d\n", dirG
  printf "direct_ge200_pct=%.1f\n", (dirM > 0 ? 100 * dirG / dirM : 0)
  printf "direct_ctrl_matched=%d\n", dirCtrlM
  printf "direct_ctrl_ge200_events=%d\n", dirCtrlG
  printf "direct_ctrl_ge200_pct=%.1f\n", (dirCtrlM > 0 ? 100 * dirCtrlG / dirCtrlM : 0)
  printf "force_fb=%d\n", fbTotal
  printf "force_fb_shang_burst=%d\n", fbBurst
  printf "force_fb_other=%d\n", fbOther
  printf "follow_force_fb_events=%d\n", followFb
  printf "natural_follow_force_fb=%d\n", natFollowFb
  printf "proxy_start_total=%d\n", pxTotal
  printf "follow_proxy_start_events=%d\n", followPx
  printf "natural_follow_proxy_start=%d\n", natFollowPx

  # ==========================================================================
  # 1.97 probe-fail 分节（仅 --probe-fails；默认不输出，旧输出逐字节不变）
  # ==========================================================================
  if (PROBE_FAILS + 0 == 1) {
    # ---- 配对：dns_probe_fail → 紧随其后、同 ts 或 +1s 内、未占用的 dns_probe_fail_context ----
    # （docs/57 §2.1：shell 每个事件各自 date +%s，通常同秒，context 抓取跨秒时 ≤1s；按相邻行顺序更稳。）
    for (i = 1; i <= evN; i++) {
      pf_ctx_of[i] = 0
      if (ev_name[i] != "dns_probe_fail") continue
      for (j = i + 1; j <= evN; j++) {
        if (ev_name[j] == "dns_probe_fail") break
        if (ev_ts[j] < ev_ts[i]) continue
        if (ev_ts[j] > ev_ts[i] + 1) break
        if (ev_name[j] == "dns_probe_fail_context" && !pf_ctx_used[j]) {
          pf_ctx_of[i] = j; pf_ctx_used[j] = 1; break
        }
      }
    }

    # ---- 选锚点：--since/--until 过滤；--last N 与 stopped_watch 一样只取最后 N 个 ----
    pfTotal = 0; pfSelN = 0
    for (i = 1; i <= evN; i++) {
      if (ev_name[i] != "dns_probe_fail") continue
      pfTotal++
      if (SINCE != "" && ev_ts[i] < SINCE + 0) continue
      if (UNTIL != "" && ev_ts[i] > UNTIL + 0) continue
      pfSelN++; pfSel[pfSelN] = i
    }
    if (lastN > 0 && pfSelN > lastN) {
      drop = pfSelN - lastN
      for (k = 1; k <= pfSelN - drop; k++) pfSel[k] = pfSel[k + drop]
      pfSelN -= drop
    }

    # ---- 逐锚点：context 字段 + episode（到首个 dns_probe_ok / 下一锚点前 / EOF）follow ----
    for (k = 1; k <= pfSelN; k++) {
      i = pfSel[k]; aTs = ev_ts[i]
      cj = pf_ctx_of[i]; pf_ctx[k] = cj
      if (cj > 0) {
        cd = ev_detail[cj]
        pf_state[k] = kv_get(cd, "state")
        pf_wchan[k] = kv_get(cd, "wchan")
        pf_recvq[k] = kv_get(cd, "recvq")
        pf_pid[k] = kv_get(cd, "pid")
        pf_dnsfails[k] = kv_get(cd, "dns_fails")
        pf_load1[k] = kv_get(cd, "load1")
        pf_load5[k] = kv_get(cd, "load5")
        pf_load15[k] = kv_get(cd, "load15")
        pf_memavail[k] = kv_get(cd, "memavail")
        pf_dnslog[k] = kv_get(cd, "dnslog")
        pf_rchar[k] = kv_get(cd, "rchar")
        pf_wchar[k] = kv_get(cd, "wchar")
        pf_syscr[k] = kv_get(cd, "syscr")
        pf_syscw[k] = kv_get(cd, "syscw")
        pf_tail[k] = kv_get(cd, "dnslog_tail")
        pf_dnsprobe[k] = kv_get(cd, "dns_probe")
        pf_dnsup[k] = kv_get(cd, "dns_up")
        pf_failopen[k] = kv_get(cd, "fail_open")
        pf_dnsfailover[k] = kv_get(cd, "dns_failover")
        pf_vpn[k] = kv_get(cd, "vpn")
        pf_probets[k] = kv_get(cd, "probe_ts")
        tail_parse(pf_tail[k])
        pf_tq[k] = TQ; pf_tr[k] = TR; pf_tn[k] = TN; pf_tl[k] = TL
        if (pf_recvq[k] == "0") { pf_rqzero[k] = 1; pf_rqkind[k] = "zero" }
        else if (pf_recvq[k] ~ /^[0-9]+$/) { pf_rqzero[k] = 0; pf_rqkind[k] = "positive" }
        else { pf_rqzero[k] = 0; pf_rqkind[k] = "unreadable" }
      } else {
        pf_state[k] = "-"; pf_wchan[k] = "-"; pf_recvq[k] = "-"; pf_pid[k] = "-"; pf_dnsfails[k] = "-"
        pf_load1[k] = "-"; pf_load5[k] = "-"; pf_load15[k] = "-"; pf_memavail[k] = "-"; pf_dnslog[k] = "-"
        pf_rchar[k] = "-"; pf_wchar[k] = "-"; pf_syscr[k] = "-"; pf_syscw[k] = "-"
        pf_tail[k] = "-"; pf_dnsprobe[k] = "-"; pf_dnsup[k] = "-"; pf_failopen[k] = "-"; pf_dnsfailover[k] = "-"
        pf_vpn[k] = "-"; pf_probets[k] = "-"
        pf_tq[k] = ""; pf_tr[k] = ""; pf_tn[k] = 0; pf_tl[k] = "none"; pf_rqzero[k] = 0; pf_rqkind[k] = "missing"
      }

      ptest = 0
      for (w = 1; w <= twN; w++) if (aTs >= twS[w] && aTs <= twE[w]) ptest = 1
      pf_scope[k] = ptest ? "test" : "natural"

      okIdx = 0; epEnd = evN
      for (j = i + 1; j <= evN; j++) {
        if (ev_name[j] == "dns_probe_fail") { epEnd = j - 1; break }
        if (ev_name[j] == "dns_probe_ok" && ev_ts[j] >= aTs) { okIdx = j; epEnd = j; break }
      }

      hIdx = 0; hCnt = 0; rCnt = 0; uIdx = 0; uCnt = 0; pCnt = 0; pFirst = 0; pPids = ""; pArs = ""
      for (j = i + 1; j <= epEnd; j++) {
        if (ev_ts[j] < aTs) continue
        if (ev_name[j] == "dns_probe_fallback") { hCnt++; if (hIdx == 0) hIdx = j }
        else if (ev_name[j] == "dns_probe_restart") { rCnt++; tmp_rst[rCnt] = j }
        else if (ev_name[j] == "dns_upstream_fallback") { uCnt++; if (uIdx == 0) uIdx = j }
      }
      # proxy_start 只认 dns_probe_restart 之后 10s 内（[restart.ts, restart.ts+10]，含边界）的第一条未占用事件。
      for (r = 1; r <= rCnt; r++) {
        rj = tmp_rst[r]; rts = ev_ts[rj]
        for (j = rj + 1; j <= epEnd; j++) {
          if (ev_ts[j] < rts) continue
          if (ev_ts[j] > rts + afterS) break
          if (ev_name[j] == "dns_proxy_start" && !pf_pxused[j]) {
            pf_pxused[j] = 1
            pCnt++
            if (pFirst == 0) pFirst = j
            pp = kv_get(ev_detail[j], "pid")
            pPids = (pPids == "" ? pp : pPids "," pp)
            ars = ev_ts[j] - rts
            pArs = (pArs == "" ? ars "" : pArs "," ars)
            break
          }
        }
      }

      pf_hint_cnt[k] = hCnt
      if (hIdx > 0) { pf_hint_ts[k] = ev_ts[hIdx]; pf_hint_delta[k] = ev_ts[hIdx] - aTs }
      else { pf_hint_ts[k] = "-"; pf_hint_delta[k] = "-" }

      pf_rst_cnt[k] = rCnt
      if (rCnt > 0) {
        pf_rst_ts[k] = ev_ts[tmp_rst[1]]; pf_rst_delta[k] = ev_ts[tmp_rst[1]] - aTs
        deltas = ""
        for (r = 1; r <= rCnt; r++) {
          dd = ev_ts[tmp_rst[r]] - aTs
          deltas = (deltas == "" ? dd "" : deltas "," dd)
        }
        pf_rst_deltas[k] = deltas
      } else { pf_rst_ts[k] = "-"; pf_rst_delta[k] = "-"; pf_rst_deltas[k] = "-" }

      pf_uf_cnt[k] = uCnt
      if (uIdx > 0) {
        pf_uf_ts[k] = ev_ts[uIdx]; pf_uf_delta[k] = ev_ts[uIdx] - aTs
        pf_uf_ttl[k] = kv_get(ev_detail[uIdx], "ttl"); pf_uf_reason[k] = kv_get(ev_detail[uIdx], "reason")
      } else { pf_uf_ts[k] = "-"; pf_uf_delta[k] = "-"; pf_uf_ttl[k] = "-"; pf_uf_reason[k] = "-" }

      pf_px_cnt[k] = pCnt
      if (pCnt > 0) {
        pf_px_ts[k] = ev_ts[pFirst]; pf_px_delta[k] = ev_ts[pFirst] - aTs
        pf_px_pids[k] = pPids; pf_px_ars[k] = pArs
      } else { pf_px_ts[k] = "-"; pf_px_delta[k] = "-"; pf_px_pids[k] = "-"; pf_px_ars[k] = "-" }

      if (okIdx > 0) { pf_ok[k] = 1; pf_ok_ts[k] = ev_ts[okIdx]; pf_ok_delta[k] = ev_ts[okIdx] - aTs }
      else { pf_ok[k] = 0; pf_ok_ts[k] = "-"; pf_ok_delta[k] = "-" }

      # two_strike：有 dns_probe_restart 且 context state 不是 T（T 是首败立即重启，不算 2-strike）；
      # context 缺失时无法区分 T 立即 vs 2-strike → "-"。
      # fails_min：由 episode 事件推断的“已计数失败次数”下界（dns_probe_fail 只在 0→1 写，锚点=1；
      # 每个 restart 至少再 +1；出现 upstream_fallback 至少 3；T 立即时为 1）。
      if (rCnt > 0) {
        if (cj > 0) {
          if (pf_state[k] == "T") { pf_two[k] = 0; pf_fmin[k] = 1 }
          else { pf_two[k] = 1; pf_fmin[k] = 1 + rCnt; if (uCnt > 0 && pf_fmin[k] < 3) pf_fmin[k] = 3 }
        } else {
          pf_two[k] = "-"; pf_fmin[k] = (uCnt > 0 ? 3 : 1)
        }
      } else {
        pf_two[k] = 0; pf_fmin[k] = (uCnt > 0 ? 3 : 1)
      }
    }

    # ---- 打印 probe-fail blocks ----
    print ""
    print "# --- probe-fails ---"
    for (k = 1; k <= pfSelN; k++) {
      i = pfSel[k]; ts = ev_ts[i]
      print ""
      printf "probe_fail=%d/%d time=%s ts=%d probe=%s scope=%s fails=1\n", k, pfSelN, fmt_time(ts), ts, dash(ev_detail[i]), pf_scope[k]
      printf "probe_fail_detail=%s\n", dash(ev_detail[i])
      printf "context=%s recvq_zero=%d recvq_kind=%s state=%s wchan=%s recvq=%s pid=%s dns_fails=%s\n", ((pf_ctx[k] > 0) ? "present" : "missing"), pf_rqzero[k], pf_rqkind[k], pf_state[k], pf_wchan[k], pf_recvq[k], pf_pid[k], pf_dnsfails[k]
      printf "load1=%s load5=%s load15=%s memavail=%s dnslog=%s\n", pf_load1[k], pf_load5[k], pf_load15[k], pf_memavail[k], pf_dnslog[k]
      printf "rchar=%s wchar=%s syscr=%s syscw=%s\n", pf_rchar[k], pf_wchar[k], pf_syscr[k], pf_syscw[k]
      printf "dns_probe=%s dns_up=%s fail_open=%s dns_failover=%s vpn=%s probe_ts=%s\n", pf_dnsprobe[k], pf_dnsup[k], pf_failopen[k], pf_dnsfailover[k], pf_vpn[k], pf_probets[k]
      printf "dnslog_tail=%s\n", pf_tail[k]
      printf "tail_last_query=%s tail_last_reply=%s tail_lines=%d tail_last_kind=%s\n", dash(pf_tq[k]), dash(pf_tr[k]), pf_tn[k], pf_tl[k]
      printf "probe_fail_follow_fallback=%d probe_fail_follow_fallback_ts=%s probe_fail_follow_fallback_delta_s=%s probe_fail_follow_fallback_count=%d\n", ((pf_hint_cnt[k] > 0) ? 1 : 0), pf_hint_ts[k], pf_hint_delta[k], pf_hint_cnt[k]
      printf "probe_fail_follow_restart=%d probe_fail_follow_restart_ts=%s probe_fail_follow_restart_delta_s=%s probe_fail_follow_restart_count=%d probe_fail_follow_restart_deltas=%s\n", ((pf_rst_cnt[k] > 0) ? 1 : 0), pf_rst_ts[k], pf_rst_delta[k], pf_rst_cnt[k], pf_rst_deltas[k]
      printf "probe_fail_follow_upstream_fallback=%d probe_fail_follow_upstream_fallback_ts=%s probe_fail_follow_upstream_fallback_delta_s=%s probe_fail_follow_upstream_fallback_count=%d probe_fail_follow_upstream_fallback_ttl=%s probe_fail_follow_upstream_fallback_reason=%s\n", ((pf_uf_cnt[k] > 0) ? 1 : 0), pf_uf_ts[k], pf_uf_delta[k], pf_uf_cnt[k], pf_uf_ttl[k], pf_uf_reason[k]
      printf "probe_fail_follow_proxy_start=%d probe_fail_follow_proxy_start_ts=%s probe_fail_follow_proxy_start_delta_s=%s probe_fail_follow_proxy_start_count=%d probe_fail_follow_proxy_start_pids=%s probe_fail_follow_proxy_start_after_restart_s=%s\n", ((pf_px_cnt[k] > 0) ? 1 : 0), pf_px_ts[k], pf_px_delta[k], pf_px_cnt[k], pf_px_pids[k], pf_px_ars[k]
      printf "probe_fail_follow_ok=%d probe_fail_follow_ok_ts=%s probe_fail_follow_ok_delta_s=%s\n", pf_ok[k], pf_ok_ts[k], pf_ok_delta[k]
      printf "two_strike=%s fails_min=%d\n", pf_two[k], pf_fmin[k]
    }

    # ---- 汇总（只统计选中锚点；total 例外=全文件） ----
    pfTes = 0; pfNat = 0; pfCtxN = 0; pfNoCtx = 0
    pfRZ = 0; pfRZCtx = 0; pfRZPos = 0; pfRZUnr = 0; pfRZMiss = 0
    pfRZReply = 0; pfRZQuery = 0; pfRZRestart = 0; pfRZUf = 0; pfRZRec = 0
    pfHintB = 0; pfHintE = 0; pfRstB = 0; pfRstE = 0; pfTwoB = 0
    pfUfB = 0; pfUfE = 0; pfPxB = 0; pfPxE = 0
    pfRec = 0; pfRecMax = 0; pfRecSum = 0
    pfHintRec = 0; pfHintRecMax = 0; pfHintRecSum = 0
    pfUfRec = 0; pfUfRecMax = 0; pfUfRecSum = 0
    pfTailQ = 0; pfTailKR = 0; pfTailKQ = 0; pfTailKN = 0
    for (k = 1; k <= pfSelN; k++) {
      if (pf_scope[k] == "test") pfTes++; else pfNat++
      if (pf_ctx[k] > 0) pfCtxN++; else pfNoCtx++
      if (pf_rqkind[k] == "zero") {
        pfRZ++; if (pf_ctx[k] > 0) pfRZCtx++
        pf_zs[pf_state[k]]++
        if (pf_tl[k] == "reply") pfRZReply++
        if (pf_tl[k] == "query") pfRZQuery++
        if (pf_rst_cnt[k] > 0) pfRZRestart++
        if (pf_uf_cnt[k] > 0) pfRZUf++
        if (pf_ok[k] == 1) pfRZRec++
      } else if (pf_rqkind[k] == "positive") pfRZPos++
      else if (pf_rqkind[k] == "unreadable") pfRZUnr++
      else pfRZMiss++
      if (pf_hint_cnt[k] > 0) { pfHintB++; pfHintE += pf_hint_cnt[k] }
      if (pf_rst_cnt[k] > 0) { pfRstB++; pfRstE += pf_rst_cnt[k] }
      if (pf_two[k] == 1) pfTwoB++
      if (pf_uf_cnt[k] > 0) { pfUfB++; pfUfE += pf_uf_cnt[k] }
      if (pf_px_cnt[k] > 0) { pfPxB++; pfPxE += pf_px_cnt[k] }
      if (pf_ok[k] == 1) {
        pfRec++
        dd = pf_ok_delta[k]
        if (dd > pfRecMax) pfRecMax = dd
        pfRecSum += dd
        if (pf_hint_cnt[k] > 0) {
          dd = pf_ok_ts[k] - pf_hint_ts[k]
          pfHintRec++
          if (dd > pfHintRecMax) pfHintRecMax = dd
          pfHintRecSum += dd
        }
        if (pf_uf_cnt[k] > 0) {
          dd = pf_ok_ts[k] - pf_uf_ts[k]
          pfUfRec++
          if (dd > pfUfRecMax) pfUfRecMax = dd
          pfUfRecSum += dd
        }
      }
      if (pf_tq[k] != "") pfTailQ++
      if (pf_tl[k] == "reply") pfTailKR++
      else if (pf_tl[k] == "query") pfTailKQ++
      else pfTailKN++
    }
    zsN = 0
    for (st in pf_zs) { zsN++; zsA[zsN] = st }
    for (a = 1; a <= zsN; a++) {
      for (b = a + 1; b <= zsN; b++) {
        if (pf_zs[zsA[b]] > pf_zs[zsA[a]] || (pf_zs[zsA[b]] == pf_zs[zsA[a]] && zsA[b] < zsA[a])) {
          tmp = zsA[a]; zsA[a] = zsA[b]; zsA[b] = tmp
        }
      }
    }
    zsStr = ""
    for (a = 1; a <= zsN; a++) zsStr = (zsStr == "" ? zsA[a] "=" pf_zs[zsA[a]] : zsStr "," zsA[a] "=" pf_zs[zsA[a]])
    if (zsN == 0) zsStr = "none"

    print ""
    print "# --- probe-fail summary ---"
    printf "probe_fail_total=%d\n", pfTotal
    printf "probe_fail_selected=%d\n", pfSelN
    printf "probe_fail_test=%d\n", pfTes
    printf "probe_fail_natural=%d\n", pfNat
    printf "probe_fail_with_context=%d\n", pfCtxN
    printf "probe_fail_without_context=%d\n", pfNoCtx
    printf "probe_fail_recvq_zero=%d\n", pfRZ
    printf "probe_fail_recvq_zero_context=%d\n", pfRZCtx
    printf "probe_fail_recvq_zero_states=%s\n", zsStr
    printf "probe_fail_recvq_zero_tail_reply=%d\n", pfRZReply
    printf "probe_fail_recvq_zero_tail_query=%d\n", pfRZQuery
    printf "probe_fail_recvq_zero_restart=%d\n", pfRZRestart
    printf "probe_fail_recvq_zero_upstream_fallback=%d\n", pfRZUf
    printf "probe_fail_recvq_zero_recovered=%d\n", pfRZRec
    printf "probe_fail_recvq_positive=%d\n", pfRZPos
    printf "probe_fail_recvq_unreadable=%d\n", pfRZUnr
    printf "probe_fail_recvq_missing=%d\n", pfRZMiss
    printf "probe_fail_fallback=%d\n", pfHintB
    printf "probe_fail_fallback_events=%d\n", pfHintE
    printf "probe_fail_restart=%d\n", pfRstB
    printf "probe_fail_restart_events=%d\n", pfRstE
    printf "probe_fail_two_strike=%d\n", pfTwoB
    printf "probe_fail_upstream_fallback=%d\n", pfUfB
    printf "probe_fail_upstream_fallback_events=%d\n", pfUfE
    printf "probe_fail_proxy_start=%d\n", pfPxB
    printf "probe_fail_proxy_start_events=%d\n", pfPxE
    printf "probe_fail_recovered=%d\n", pfRec
    printf "probe_fail_recovery_delay_max=%d\n", pfRecMax
    printf "probe_fail_recovery_delay_avg=%.1f\n", (pfRec > 0 ? pfRecSum / pfRec : 0)
    printf "probe_fail_fallback_recovered=%d\n", pfHintRec
    printf "probe_fail_fallback_recovery_delay_max=%d\n", pfHintRecMax
    printf "probe_fail_fallback_recovery_delay_avg=%.1f\n", (pfHintRec > 0 ? pfHintRecSum / pfHintRec : 0)
    printf "probe_fail_upstream_fallback_recovered=%d\n", pfUfRec
    printf "probe_fail_upstream_fallback_recovery_delay_max=%d\n", pfUfRecMax
    printf "probe_fail_upstream_fallback_recovery_delay_avg=%.1f\n", (pfUfRec > 0 ? pfUfRecSum / pfUfRec : 0)
    printf "probe_fail_tail_query=%d\n", pfTailQ
    printf "probe_fail_tail_last_reply=%d\n", pfTailKR
    printf "probe_fail_tail_last_query=%d\n", pfTailKQ
    printf "probe_fail_tail_none=%d\n", pfTailKN
  }

  exit ((eOK && !eErr) ? 0 : 1)
}
'
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"
[ "$E_EXISTS" = 1 ] || exit 1
exit 0
