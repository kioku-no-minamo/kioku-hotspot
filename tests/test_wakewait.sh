#!/system/bin/sh
# tests/test_wakewait.sh —— 1.95 Go 阶段 2f：wake 等待入 Go（ah-netd wakewait）
#
# 覆盖：
#   1) 源码 / 静态契约：wakewait.go（flags、inotify 三掩码、poll fallback、固定 KV、不删文件、
#      只用标准库、非 Linux 可编译）、wakewait_test.go、main.go 子命令/usage、docs/59；
#      stabilityd 的 sleep_loop / 主循环 wake 消费仍在（lead 接入点；本轮不改 stabilityd）。
#   2) fake ah-netd + 拟接入的 sleep_loop 模型（不依赖 Go）：
#      - wake 已存在 / wake 中途出现 / CELL_CPU_REQ 中途出现 → 提前返回，且不删除文件；
#      - 无文件 → 等满 timeout；Go 正常返回 woke=0 reason=timeout（rc0）→ 不再重复等；
#      - Go 非 0 / 126 / 127 / 坏输出 / 不自洽 KV → 回落旧 0.25s sleep_loop（仍提前醒/仍等满）；
#      - WAKEWAIT_GO=0 → 不调用 ah-netd，走旧 loop；默认 1；
#      - 传给 wakewait 的参数（--wake-file/--also-file/--timeout/--poll-ms）与当前状态一致；
#      - 主循环开头 rm -f wake / cell_cpu_request_take 原子 mv 的消费契约未被 sleep_loop 破坏。
#   3) 可选：AH_WAKEWAIT_REAL_BIN=<host ah-netd> 时用真实 Go 二进制跑同一套契约 + 直接命令断言
#      （exists / 创建 / rename / also / timeout / --mode poll / 坏参数 / 不删除）。
#      不设置则整段跳过（设备/CI 不依赖 Go）。Linux 二进制（WSL）走 inotify；Windows exe 走 poll。
#
# 注意：本轮不改 tools/stabilityd.sh —— 第 2 节的 wakewait_go/sleep_loop_go 是**拟接入模型**
# （与 docs/59 §2 的 lead 接入代码一致）；lead 把同样的逻辑搬进 stabilityd 的 sleep_loop 后，
# 这里的契约用例即可作为接入验收参考。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_wakewait.$$"
rm -rf "$WORK"; mkdir -p "$WORK/mod/bin" "$WORK/state" "$WORK/net" "$WORK/bin"
trap 'rm -rf "$WORK"' EXIT INT TERM

SELF="$ROOT/tests/test_wakewait.sh"
STAB="$ROOT/tools/stabilityd.sh"
WWGO="$ROOT/src/ahnetd/wakewait.go"
WWGOT="$ROOT/src/ahnetd/wakewait_test.go"
MAIN="$ROOT/src/ahnetd/main.go"
DOCS="$ROOT/docs/59-wakewait-go.md"

# 本机 Windows/MSYS：PATH 里的 timeout/sleep 可能是 Windows 自带或不提供小数 sleep。
# 只把可用的 GNU timeout / sleep 放进临时目录提前，不把整个 Git usr/bin 提前（避免换掉 sed）。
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
  echo "!! 需要可用的 GNU/coreutils timeout 才能跑 test_wakewait.sh" >&2
  exit 1
fi
if ! sleep 0.05 2>/dev/null; then
  for _t in "/c/Program Files/Git/usr/bin/sleep" "/d/Program Files/Git/usr/bin/sleep" "/usr/bin/sleep" "/bin/sleep"; do
    if [ -x "$_t" ]; then
      mkdir -p "$WORK/gintools"
      ln -s "$_t" "$WORK/gintools/sleep" 2>/dev/null || cp "$_t" "$WORK/gintools/sleep" 2>/dev/null
      if [ -x "$WORK/gintools/sleep" ]; then PATH="$WORK/gintools:$PATH"; export PATH; fi
      break
    fi
  done
fi
if ! sleep 0.05 2>/dev/null; then
  echo "!! 需要支持小数秒的 sleep 才能跑 test_wakewait.sh" >&2
  exit 1
fi

fn() { sed -n "/^$2()/,/^}/p" "$1"; }
has() { case "$1" in *"$2"*) t_ok "$3" ;; *) t_bad "$3 (未找到 [$2])" ;; esac; }
lacks() { case "$1" in *"$2"*) t_bad "$3 (不应出现 [$2])" ;; *) t_ok "$3" ;; esac; }
want_kv() { printf 'woke=%s\nreason=%s\n' "$1" "$2"; }

echo "== 1. 源码 / 静态契约 =="
for f in "$WWGO" "$WWGOT" "$MAIN" "$STAB" "$DOCS" "$SELF"; do
  t_file "$f" "${f##*/} 存在"
done
sh -n "$STAB" 2>/dev/null; t_zero $? "stabilityd.sh sh -n 通过"
sh -n "$SELF" 2>/dev/null; t_zero $? "test_wakewait.sh sh -n 通过"

WW_SRC=$(cat "$WWGO")
WWT_SRC=$(cat "$WWGOT")
MAIN_SRC=$(cat "$MAIN")
STAB_SRC=$(cat "$STAB")
DOC_SRC=$(cat "$DOCS")
WW_CODE=$(sed 's#//.*$##' "$WWGO")
SL_SRC=$(fn "$STAB" sleep_loop)

# ---- wakewait.go：flags / 输出 / 退出码 / reason ----
has "$WW_SRC" '--wake-file' "wakewait 支持 --wake-file"
has "$WW_SRC" '--timeout' "wakewait 支持 --timeout"
has "$WW_SRC" '--poll-ms' "wakewait 支持 --poll-ms"
has "$WW_SRC" '--also-file' "wakewait 支持 --also-file（第二唤醒文件）"
has "$WW_SRC" '--mode' "wakewait 支持 --mode auto|poll"
has "$WW_SRC" 'AH_WAKEWAIT_MODE' "默认 mode 可由 AH_WAKEWAIT_MODE 覆盖"
has "$WW_SRC" 'defaultWakePollMS = 250' "默认轮询粒度 250ms（旧 0.25s 片）"
has "$WW_SRC" 'runWakeWaitCLI' "wakewait CLI 入口 runWakeWaitCLI"
has "$WW_SRC" 'parseWakeWaitArgs' "参数解析 parseWakeWaitArgs"
has "$WW_SRC" 'parseWakeTimeout' "小数秒解析 parseWakeTimeout"
has "$WW_SRC" 'parseWakePollMS' "轮询毫秒解析 parseWakePollMS"
has "$WW_SRC" 'formatWakeWaitResult' "固定 KV 格式化 formatWakeWaitResult"
has "$WW_SRC" 'woke=%d\nreason=%s\n' "stdout 固定 2 行 KV（woke=/reason=）"
has "$WW_SRC" 'wakeReasonExists  = "exists"' "reason 枚举 exists（入口已存在）"
has "$WW_SRC" 'wakeReasonInotify = "inotify"' "reason 枚举 inotify（inotify 发现）"
has "$WW_SRC" 'wakeReasonPoll    = "poll"' "reason 枚举 poll（轮询降级发现）"
has "$WW_SRC" 'wakeReasonAlso    = "also"' "reason 枚举 also（--also-file 触发）"
has "$WW_SRC" 'wakeReasonTimeout = "timeout"' "reason 枚举 timeout（超时）"
has "$WW_SRC" 'defaultWakeWaitMode' "默认 mode 逻辑（auto；env 可设 poll）"

# ---- wakewait.go：inotify / poll 降级 / 不删文件 / 只用标准库 ----
has "$WW_SRC" 'inotifyCreate     = 0x00000100' "IN_CREATE 掩码（0x100）"
has "$WW_SRC" 'inotifyMovedTo    = 0x00000080' "IN_MOVED_TO 掩码（0x80）"
has "$WW_SRC" 'inotifyCloseWrite = 0x00000008' "IN_CLOSE_WRITE 掩码（0x8）"
has "$WW_SRC" 'inotifyWatchMask  = inotifyCreate | inotifyMovedTo | inotifyCloseWrite' "watch mask = CREATE|MOVED_TO|CLOSE_WRITE"
has "$WW_SRC" 'inotifyQOverflow  = 0x00004000' "IN_Q_OVERFLOW 处理（重扫目标）"
has "$WW_SRC" 'inotifyIgnored    = 0x00008000' "IN_IGNORED 处理（watch 失效 → 轮询）"
has "$WW_SRC" 'inotifyNonblock = 0x00000800' "inotify_init1 IN_NONBLOCK"
has "$WW_SRC" 'inotifyCloexec  = 0x00080000' "inotify_init1 IN_CLOEXEC"
has "$WW_SRC" 'inotifySyscallNumbers' "各架构 inotify syscall 号表"
has "$WW_SRC" 'linuxSyscall' "Linux 原始 syscall 适配"
has "$WW_SRC" 'any(syscall.Syscall)' "不新增 build-tag 文件：运行时取 Linux syscall.Syscall 签名"
has "$WW_SRC" 'runtime.GOOS != "linux"' "非 Linux 直接 inotify 不可用 → poll fallback"
has "$WW_SRC" 'errWakeInotifyUnsupported' "inotify 不可用错误（触发轮询降级）"
has "$WW_SRC" 'wakeWaitOpenInotify' "inotify 打开钩子（单测可注入模拟无 inotify）"
has "$WW_SRC" 'waitForWake' "等待主函数 waitForWake"
has "$WW_SRC" 'waitWakeInotify' "inotify 等待 waitWakeInotify"
has "$WW_SRC" 'waitWakePoll' "轮询降级 waitWakePoll"
has "$WW_SRC" 'openWakeInotify' "打开 inotify 监听 openWakeInotify"
has "$WW_SRC" 'SetReadDeadline' "inotify fd 用 Go deadline 等待（os.File）"
has "$WW_SRC" 'os.NewFile' "inotify fd 包成 *os.File"
has "$WW_SRC" 'os.ErrDeadlineExceeded' "deadline 超时判定"
has "$WW_SRC" 'parseWakeInotifyEvents' "inotify 事件流解析"
has "$WW_SRC" 'handleWakeInotifyEvents' "事件批处理（wd+name 精确匹配目标）"
has "$WW_SRC" 'wakeEventFallback' "watch 全失效/读错误 → 剩余时间轮询"
has "$WW_SRC" 'os.Stat(path)' "入口/事件命中用 stat 判 [ -f ]"
has "$WW_SRC" 'st.Mode().IsRegular()' "只认普通文件（目录不算；与 [ -f ] 对齐）"
has "$WW_SRC" 'runtime.KeepAlive(pathBytes)' "syscall 路径指针保活"
has "$WW_SRC" 'unsafe.Pointer(pathBytes)' "inotify_add_watch 路径指针"
has "$WW_SRC" 'inotify_init1: errno' "inotify_init1 失败信息"
has "$WW_SRC" 'inotify_add_watch(%q): errno' "inotify_add_watch 失败信息"
has "$WW_SRC" 'IN_CREATE' "注释/常量含 IN_CREATE"
has "$WW_SRC" 'IN_MOVED_TO' "注释/常量含 IN_MOVED_TO"
has "$WW_SRC" 'IN_CLOSE_WRITE' "注释/常量含 IN_CLOSE_WRITE"
lacks "$WW_CODE" 'golang.org/x' "只用标准库（无 golang.org/x/sys）"
lacks "$WW_CODE" 'github.com/' "只用标准库（无第三方包）"
lacks "$WW_CODE" 'os/exec' "wakewait 不 exec 子进程"
lacks "$WW_CODE" 'exec.Command' "无 exec.Command"
lacks "$WW_CODE" 'net/http' "wakewait 不联网"
lacks "$WW_CODE" 'import "C"' "无 cgo"
lacks "$WW_CODE" 'os.Remove' "不删除任何文件（无 os.Remove）"
lacks "$WW_CODE" 'os.RemoveAll' "不删除任何目录（无 os.RemoveAll）"
lacks "$WW_CODE" 'os.Rename' "不移动/替换文件（无 os.Rename）"
lacks "$WW_CODE" 'os.WriteFile' "不写文件（无 os.WriteFile）"
lacks "$WW_CODE" 'os.Create' "不创建文件（无 os.Create）"
lacks "$WW_CODE" 'OpenFile' "不以写方式打开文件"
lacks "$WW_CODE" 'unlink' "无 unlink"
lacks "$WW_CODE" 'inotify_rm_watch' "不显式移除 watch（关闭 fd 即释放）"

# ---- wakewait_test.go：Go 测试覆盖点 ----
has "$WWT_SRC" 'TestParseWakeWaitArgs' "Go 测试：参数解析（含小数秒/坏参数）"
has "$WWT_SRC" 'TestParseWakeInotifyEvents' "Go 测试：inotify 事件流解析"
has "$WWT_SRC" 'TestWakeInotifyEventBatch' "Go 测试：事件批处理/优先级/overflow/ignored"
has "$WWT_SRC" 'TestWakeWaitExisting' "Go 测试：wake 已存在（exists）"
has "$WWT_SRC" 'TestWakeWaitCreate' "Go 测试：创建唤醒（inotify/poll）"
has "$WWT_SRC" 'TestWakeWaitRenameToWake' "Go 测试：rename 到 wake（IN_MOVED_TO）"
has "$WWT_SRC" 'TestWakeWaitAlsoFile' "Go 测试：--also-file（跨目录/同目录/缺目录/优先）"
has "$WWT_SRC" 'TestWakeWaitTimeout' "Go 测试：超时（含目录缺失/零超时）"
has "$WWT_SRC" 'TestWakeWaitIgnoresUnrelated' "Go 测试：无关文件/目录不误触发"
has "$WWT_SRC" 'TestWakeWaitNoInotifyFallback' "Go 测试：注入无 inotify → poll fallback"
has "$WWT_SRC" 'TestWakeWaitDoesNotDelete' "Go 测试：不删除/不改写文件"
has "$WWT_SRC" 'TestRunWakeWaitCLI' "Go 测试：CLI stdout/退出码"
has "$WWT_SRC" 'TestWakeWaitInotifyLinux' "Go 测试：Linux 真 inotify（非 Linux skip）"
has "$WWT_SRC" 't.TempDir()' "Go 测试使用 t.TempDir"
has "$WWT_SRC" 'wakeWaitOpenInotify = func' "Go 测试：注入「无 inotify」钩子"
has "$WWT_SRC" 'os.Rename' "Go 测试：rename 到 wake"
has "$WWT_SRC" 'AlsoFile:' "Go 测试：--also-file 选项"
has "$WWT_SRC" '--also-file' "Go 测试：解析 --also-file"
has "$WWT_SRC" '--mode' "Go 测试：解析 --mode"
has "$WWT_SRC" 't.Setenv("AH_WAKEWAIT_MODE"' "Go 测试：AH_WAKEWAIT_MODE 默认值"
has "$WWT_SRC" 'os.SameFile' "Go 测试：已存在文件 inode 不变"
has "$WWT_SRC" 'wakeModePoll' "Go 测试：--mode poll 强制轮询"

# ---- main.go：子命令 / usage ----
has "$MAIN_SRC" 'case "wakewait":' "main.go 新增 wakewait 分支"
has "$MAIN_SRC" 'runWakeWaitCLI(args[1:])' "main.go 调 runWakeWaitCLI"
has "$MAIN_SRC" 'vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]' "usage 行追加 wakewait（保留既有子命令子串）"
has "$MAIN_SRC" 'wakewait   wait for wake' "usage 说明 wakewait"

# ---- stabilityd：本轮未改；lead 接入点（sleep_loop 与主循环 wake 消费）仍在 ----
has "$STAB_SRC" 'sleep_loop()' "stabilityd 仍有 sleep_loop"
has "$SL_SRC" '_max=$((_s * 4))' "sleep_loop 保留 0.25s 片（旧 loop / 回落路径）"
has "$SL_SRC" 'sleep 0.25 2>/dev/null || sleep 1' "sleep_loop 保留 0.25s sleep（旧 loop / 回落路径）"
has "$SL_SRC" '[ -f "$AH_STATE_DIR/wake" ] && return 0' "sleep_loop 保留 wake 提前返回（旧 loop / 回落路径）"
has "$SL_SRC" '[ -f "$CELL_CPU_REQ" ] && return 0' "sleep_loop 保留 CELL_CPU_REQ 提前返回（旧 loop / 回落路径）"
has "$STAB_SRC" 'rm -f "$AH_STATE_DIR/wake"' "主循环开头消费 wake（rm -f）不变"
has "$STAB_SRC" 'WOKE=1' "wake 触发 WOKE=1 不变"
has "$STAB_SRC" 'PROBE_TS=$now; DNS_PROBE_TS=0; PATH_TS=0; LAST_NC_TS=0' "wake 后立即复探/对账的不变"
has "$STAB_SRC" 'sleep_loop "$_loop_sleep"' "主循环仍调用 sleep_loop"
has "$STAB_SRC" 'CELL_CPU_REQ_WORK="$NETMON_DIR/dns-cell.cpu-restart.take.$$"' "CELL_CPU_REQ 仍由 cell_cpu_request_take 原子消费"
lacks "$STAB_SRC" '| grep -q' "未新增提前退出 grep -q 管道（smoke 门禁）"

# ---- docs/59 ----
has "$DOC_SRC" 'wakewait' "docs/59 记录 wakewait"
has "$DOC_SRC" '--wake-file' "docs/59 记录 --wake-file"
has "$DOC_SRC" '--also-file' "docs/59 记录 --also-file"
has "$DOC_SRC" '--timeout' "docs/59 记录 --timeout"
has "$DOC_SRC" '--poll-ms' "docs/59 记录 --poll-ms"
has "$DOC_SRC" '--mode' "docs/59 记录 --mode"
has "$DOC_SRC" 'reason=exists' "docs/59 记录 reason 枚举"
has "$DOC_SRC" 'reason=inotify' "docs/59 记录 inotify reason"
has "$DOC_SRC" 'reason=poll' "docs/59 记录 poll reason"
has "$DOC_SRC" 'reason=also' "docs/59 记录 also reason"
has "$DOC_SRC" 'reason=timeout' "docs/59 记录 timeout reason"
has "$DOC_SRC" 'sleep_loop' "docs/59 写明 lead 接入点 sleep_loop"
has "$DOC_SRC" 'WAKEWAIT_GO' "docs/59 记录 WAKEWAIT_GO 开关"
has "$DOC_SRC" 'tests/test_wakewait.sh' "docs/59 指向本测试"
has "$DOC_SRC" '1.95' "docs/59 标目标版本 1.95"

echo "== 2. fake ah-netd + sleep_loop 接入模型（不依赖 Go） =="
cat > "$WORK/mod/bin/ah-netd" <<'EOF'
#!/bin/sh
# fake ah-netd：用 shell 轮询模拟 wakewait 契约（供 sleep_loop 接入模型测试；不依赖 Go）
LOG=${FAKE_WW_LOG:-/dev/null}
printf '%s\n' "$*" >> "$LOG" 2>/dev/null
wake=""; also=""; to=""; pm="250"
while [ $# -gt 0 ]; do
  case "$1" in
    --wake-file) wake=${2:-}; shift 2 ;;
    --also-file) also=${2:-}; shift 2 ;;
    --timeout) to=${2:-}; shift 2 ;;
    --poll-ms) pm=${2:-}; shift 2 ;;
    *) shift ;;
  esac
done
case "${FAKE_WW_MODE:-ok}" in
  err) echo "fake wakewait: injected internal error" >&2; exit 1 ;;
  exit1) exit 1 ;;
  exit126) exit 126 ;;
  exit127) exit 127 ;;
  garbage) echo "garbage output"; exit 0 ;;
  badwoke) printf 'woke=2\nreason=exists\n'; exit 0 ;;
  badreason) printf 'woke=1\nreason=bogus\n'; exit 0 ;;
  badpair) printf 'woke=0\nreason=exists\n'; exit 0 ;;
  silent) exit 0 ;;
  immediate-timeout) printf 'woke=0\nreason=timeout\n'; exit 0 ;;
esac
[ -f "$wake" ] && { printf 'woke=1\nreason=exists\n'; exit 0; }
[ -n "$also" ] && [ -f "$also" ] && { printf 'woke=1\nreason=also\n'; exit 0; }
case "$to" in ''|*[!0-9]*) to=1 ;; esac
case "$pm" in ''|*[!0-9]*|0) pm=250 ;; esac
iters=$(( to * 1000 / pm ))
[ "$iters" -ge 1 ] || iters=1
i=0
while [ "$i" -lt "$iters" ]; do
  sleep 0.25 2>/dev/null || sleep 1
  i=$((i + 1))
  [ -f "$wake" ] && { printf 'woke=1\nreason=poll\n'; exit 0; }
  [ -n "$also" ] && [ -f "$also" ] && { printf 'woke=1\nreason=also\n'; exit 0; }
done
printf 'woke=0\nreason=timeout\n'
exit 0
EOF
chmod +x "$WORK/mod/bin/ah-netd" 2>/dev/null || :

# ---- 拟接入 stabilityd.sleep_loop 的模型（lead 参考实现，与 docs/59 §2 一致） ----
# 进入 Go 的条件：WAKEWAIT_GO=1（默认）且 bin/ah-netd 可执行且 wakewait_go 已定义。
# rc=0 ⇔ 等待已完成（woke=1 或 woke=0/timeout 都算完成）→ 直接 return 0，不再跑旧 loop。
# 126/127/其它非 0/坏 KV/不自洽 → wakewait_go 返回 1 → 回落旧 0.25s loop（原样保留）。
wakewait_go() {
  local _out _rc _k _v _woke _reason
  _out=$(timeout 10 "$MODDIR/bin/ah-netd" wakewait --wake-file "$AH_STATE_DIR/wake" \
    --also-file "${CELL_CPU_REQ:-}" --timeout "$1" --poll-ms 250 2>/dev/null); _rc=$?
  [ "$_rc" -eq 0 ] || return 1
  _woke=""; _reason=""
  while IFS='=' read -r _k _v; do
    case "$_k" in
      woke) _woke=$_v ;;
      reason) _reason=$_v ;;
    esac
  done <<EOF
$_out
EOF
  case "${_woke:-}" in 0|1) ;; *) return 1 ;; esac
  case "${_reason:-}" in exists|inotify|poll|also|timeout) ;; *) return 1 ;; esac
  if [ "$_woke" = 0 ] && [ "$_reason" != timeout ]; then return 1; fi
  if [ "$_woke" = 1 ] && [ "$_reason" = timeout ]; then return 1; fi
  WAKE_GO_WOKE=$_woke
  WAKE_GO_REASON=$_reason
  return 0
}

sleep_loop_go() {
  local _s="${1:-1}" _n=0 _max
  case "$_s" in ''|*[!0-9]*) _s=1 ;; esac
  if [ "${WAKEWAIT_GO:-1}" = 1 ] && [ -x "$MODDIR/bin/ah-netd" ]; then
    if wakewait_go "$_s"; then return 0; fi
  fi
  _max=$((_s * 4))
  while [ "$_n" -lt "$_max" ]; do
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
    sleep 0.25 2>/dev/null || sleep 1
    _n=$((_n + 1))
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
  done
  return 0
}

MODDIR="$WORK/mod"
AH_STATE_DIR="$WORK/state"
CELL_CPU_REQ="$WORK/net/dns-cell.cpu-restart"
FAKE_WW_LOG="$WORK/fake.log"
export FAKE_WW_LOG
WAKEWAIT_GO=1; export WAKEWAIT_GO

ww_reset() {
  rm -f "$AH_STATE_DIR/wake" "$CELL_CPU_REQ" "$FAKE_WW_LOG"
  : > "$FAKE_WW_LOG"
  FAKE_WW_MODE=ok; export FAKE_WW_MODE
  WAKEWAIT_GO=1; export WAKEWAIT_GO
  WAKE_GO_WOKE=""; WAKE_GO_REASON=""
  return 0
}
ww_calls() { wc -l < "$FAKE_WW_LOG" 2>/dev/null | tr -d ' '; }
ww_exists() { [ -f "$1" ] && printf yes || printf no; }

# 2.1 wake 已存在：立即返回 exists，不删除。
ww_reset
: > "$AH_STATE_DIR/wake"
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_zero "$rc" "fake：wake 已存在 → sleep_loop 返回 0"
if [ $((en - st)) -le 1 ]; then t_ok "wake 已存在：sleep_loop 2 提前返回（${en}−${st}≤1s）"; else t_bad "wake 已存在但 sleep_loop 仍睡满 $((en - st))s"; fi
t_eq "$(ww_exists "$AH_STATE_DIR/wake")" "yes" "sleep_loop 不删除已存在的 wake（仍由主循环 rm -f 消费）"
t_eq "$(ww_calls)" "1" "wake 已存在：调用 ah-netd wakewait 一次（不再跑旧 loop）"
t_contains "wakewait --wake-file $AH_STATE_DIR/wake --also-file $CELL_CPU_REQ --timeout 2 --poll-ms 250" "$(cat "$FAKE_WW_LOG")" "传给 wakewait 的参数：--wake-file/--also-file/--timeout/--poll-ms 与 sleep_loop 状态一致"
t_eq "$WAKE_GO_WOKE|$WAKE_GO_REASON" "1|exists" "wakewait_go 解析出 woke=1 reason=exists"

# 2.2 wake 中途出现：提前返回，不删除。
ww_reset
( sleep 0.35 2>/dev/null || sleep 1; : > "$AH_STATE_DIR/wake" ) &
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_file "$AH_STATE_DIR/wake" "wake 中途出现：返回时 wake 已存在（旧 loop/Go 等到它出现才返回）"
wait 2>/dev/null
t_zero "$rc" "fake：wake 中途出现 → sleep_loop 返回 0"
if [ $((en - st)) -le 1 ]; then t_ok "wake 中途出现：sleep_loop 2 提前醒来（${en}−${st}≤1s）"; else t_bad "wake 中途出现但 sleep_loop 仍睡满 $((en - st))s"; fi
t_eq "$(ww_exists "$AH_STATE_DIR/wake")" "yes" "返回后 wake 仍在（sleep_loop 不消费）"
t_eq "$WAKE_GO_WOKE|$WAKE_GO_REASON" "1|poll" "fake 轮询模拟：wake 出现 → woke=1 reason=poll（模型同时接受 inotify/poll）"
rm -f "$AH_STATE_DIR/wake"

# 2.3 CELL_CPU_REQ 中途出现：提前返回；不删 CELL_CPU_REQ、不碰 wake。
ww_reset
( sleep 0.35 2>/dev/null || sleep 1; : > "$CELL_CPU_REQ" ) &
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_file "$CELL_CPU_REQ" "CELL_CPU_REQ 中途出现：返回时文件已存在（旧 loop/Go 等到它出现）"
wait 2>/dev/null
t_zero "$rc" "fake：CELL_CPU_REQ 中途出现 → sleep_loop 返回 0"
if [ $((en - st)) -le 1 ]; then t_ok "CELL_CPU_REQ 中途出现：sleep_loop 2 提前醒来（${en}−${st}≤1s）"; else t_bad "CELL_CPU_REQ 中途出现但 sleep_loop 仍睡满 $((en - st))s"; fi
t_eq "$(ww_exists "$CELL_CPU_REQ")|$(ww_exists "$AH_STATE_DIR/wake")" "yes|no" "CELL_CPU_REQ 唤醒：文件保留且不触碰 wake"
t_eq "$WAKE_GO_WOKE|$WAKE_GO_REASON" "1|also" "fake：--also-file 命中 → woke=1 reason=also"
rm -f "$CELL_CPU_REQ"

# 2.4 无文件：等满 timeout（1s）后返回 0（woke=0 不是错误）。
ww_reset
st=$(date +%s)
sleep_loop_go 1; rc=$?
en=$(date +%s)
t_zero "$rc" "fake：无文件等满 timeout → sleep_loop 返回 0"
if [ $((en - st)) -ge 1 ] && [ $((en - st)) -le 4 ]; then t_ok "无文件：sleep_loop 1 等满 ~1s 才返回（${en}−${st}s）"; else t_bad "无文件：sleep_loop 1 耗时异常（${en}−${st}s，期望 1~4s）"; fi
t_eq "$(ww_exists "$AH_STATE_DIR/wake")|$(ww_exists "$CELL_CPU_REQ")" "no|no" "超时后不创建任何唤醒文件"
t_eq "$WAKE_GO_WOKE|$WAKE_GO_REASON" "0|timeout" "fake 超时输出被识别：woke=0 reason=timeout（rc 仍 0）"
t_eq "$(ww_calls)" "1" "超时：wakewait 调用一次"
t_contains "wakewait --wake-file $AH_STATE_DIR/wake --also-file $CELL_CPU_REQ --timeout 1 --poll-ms 250" "$(cat "$FAKE_WW_LOG")" "timeout=1 传给 wakewait（_s=1 拍）"

# 2.5 WAKEWAIT_GO=0：完全不调 Go，走旧 shell loop（提前醒）。
ww_reset
WAKEWAIT_GO=0; export WAKEWAIT_GO
( sleep 0.35 2>/dev/null || sleep 1; : > "$AH_STATE_DIR/wake" ) &
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_file "$AH_STATE_DIR/wake" "WAKEWAIT_GO=0：旧 loop 等到 wake 出现"
wait 2>/dev/null
t_zero "$rc" "WAKEWAIT_GO=0：sleep_loop 返回 0"
t_eq "$(ww_calls)" "0" "WAKEWAIT_GO=0：不调用 ah-netd"
if [ $((en - st)) -le 1 ]; then t_ok "WAKEWAIT_GO=0：旧 loop 仍提前醒来（${en}−${st}≤1s）"; else t_bad "WAKEWAIT_GO=0：旧 loop 未提前醒（${en}−${st}s）"; fi
rm -f "$AH_STATE_DIR/wake"

# 2.6 Go 失败/坏输出 → 回落旧 0.25s loop（必须真的等到 wake 出现，不是立即返回）。
for _mode in err exit1 exit126 exit127 garbage badwoke badreason badpair silent; do
  ww_reset
  FAKE_WW_MODE=$_mode; export FAKE_WW_MODE
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$AH_STATE_DIR/wake" ) &
  st=$(date +%s)
  sleep_loop_go 2; rc=$?
  en=$(date +%s)
  _seen=$(ww_exists "$AH_STATE_DIR/wake")
  wait 2>/dev/null
  t_eq "$rc|$_seen|$(ww_calls)" "0|yes|1" "FAKE_WW_MODE=$_mode：尝试 Go 1 次 → 回落旧 loop，等到 wake 出现才返回"
  if [ $((en - st)) -le 1 ]; then :; else t_bad "FAKE_WW_MODE=$_mode：回落后仍应提前醒（${en}−${st}s）"; fi
  rm -f "$AH_STATE_DIR/wake"
done

# 2.7 Go 失败 + 无唤醒：回落旧 loop 等满 ~1s，不是立即返回。
ww_reset
FAKE_WW_MODE=exit127; export FAKE_WW_MODE
st=$(date +%s)
sleep_loop_go 1; rc=$?
en=$(date +%s)
t_zero "$rc" "fake：Go 127 + 无唤醒 → sleep_loop 返回 0"
t_eq "$(ww_calls)" "1" "Go 127：尝试 wakewait 一次"
if [ $((en - st)) -ge 1 ] && [ $((en - st)) -le 4 ]; then t_ok "Go 127 无唤醒：回落旧 loop 等满 ~1s（${en}−${st}s）"; else t_bad "Go 127 无唤醒：耗时异常（${en}−${st}s）"; fi
t_eq "$(ww_exists "$AH_STATE_DIR/wake")" "no" "Go 127 无唤醒：不创建 wake"

# 2.8 Go 正常返回 woke=0 reason=timeout（rc0）→ sleep_loop 信任 Go 已等完，不重复等旧 loop。
ww_reset
FAKE_WW_MODE=immediate-timeout; export FAKE_WW_MODE
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_zero "$rc" "fake：Go timeout 结果（rc0）→ sleep_loop 返回 0"
t_eq "$(ww_calls)" "1" "Go timeout（rc0）：只调用 wakewait 一次"
if [ $((en - st)) -le 1 ]; then t_ok "Go 返回 woke=0 reason=timeout（rc0）：sleep_loop 直接返回，不重复等旧 loop（${en}−${st}≤1s）"; else t_bad "Go timeout 后 sleep_loop 仍重复等待（${en}−${st}s）"; fi

echo "== 3. 主循环消费契约（fake；sleep_loop 不消费，主循环原样 rm -f / mv） =="
ww_reset
( sleep 0.35 2>/dev/null || sleep 1; : > "$AH_STATE_DIR/wake" ) &
sleep_loop_go 2
wait 2>/dev/null
t_file "$AH_STATE_DIR/wake" "返回时 wake 仍在（sleep_loop/Go 不删）"
WOKE=0
if [ -f "$AH_STATE_DIR/wake" ]; then
  rm -f "$AH_STATE_DIR/wake" 2>/dev/null
  WOKE=1
fi
t_eq "$WOKE|$(ww_exists "$AH_STATE_DIR/wake")" "1|no" "主循环开头 rm -f 消费 wake → WOKE=1（与 stabilityd 现有段一致）"

# CELL_CPU_REQ：主循环 cell_cpu_request_take 用 mv 原子取走；sleep_loop 不删。
ww_reset
printf '1234\n' > "$CELL_CPU_REQ"
st=$(date +%s)
sleep_loop_go 2; rc=$?
en=$(date +%s)
t_eq "$rc|$(ww_exists "$CELL_CPU_REQ")|$(ww_exists "$AH_STATE_DIR/wake")" "0|yes|no" "CELL_CPU_REQ 已存在：sleep_loop 立即返回，文件保留"
if [ $((en - st)) -le 1 ]; then t_ok "CELL_CPU_REQ 已存在：sleep_loop 2 立即返回（${en}−${st}≤1s）"; else t_bad "CELL_CPU_REQ 已存在却仍睡满 $((en - st))s"; fi
t_eq "$WAKE_GO_WOKE|$WAKE_GO_REASON" "1|also" "CELL_CPU_REQ 已存在 → woke=1 reason=also"
mv -f "$CELL_CPU_REQ" "$WORK/net/take.$$" 2>/dev/null
_req=$(head -1 "$WORK/net/take.$$" 2>/dev/null)
t_eq "$_req|$(ww_exists "$CELL_CPU_REQ")" "1234|no" "主循环 cell_cpu_request_take 原子 mv 消费 CELL_CPU_REQ（不丢内容）"
rm -f "$WORK/net/take.$$"

echo "== 4. 可选：真实 Go 主机二进制（AH_WAKEWAIT_REAL_BIN） =="
REAL_SRC="${AH_WAKEWAIT_REAL_BIN:-}"
if [ -n "$REAL_SRC" ] && [ -x "$REAL_SRC" ]; then
  mkdir -p "$WORK/realmod/bin" "$WORK/realcase/state" "$WORK/realcase/net"
  cp "$REAL_SRC" "$WORK/realmod/bin/ah-netd.real" 2>/dev/null
  chmod +x "$WORK/realmod/bin/ah-netd.real" 2>/dev/null || :
  REAL_CALLS="$WORK/real.calls"
  export REAL_CALLS
  cat > "$WORK/realmod/bin/ah-netd" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$REAL_CALLS"
exec "$(dirname "$0")/ah-netd.real" "$@"
EOF
  chmod +x "$WORK/realmod/bin/ah-netd" 2>/dev/null || :
  REALBIN="$WORK/realmod/bin/ah-netd"
  REALCASE="$WORK/realcase"
  RW="$REALCASE/state/wake"
  RA="$REALCASE/net/cell.req"
  : > "$REAL_CALLS"

  # Linux 主机二进制（WSL）auto 走 inotify；Windows exe（MSYS）auto 走 poll。
  _AUTO_REASON=poll
  case "$(uname -s 2>/dev/null)" in Linux*) _AUTO_REASON=inotify ;; esac

  real_ww() { timeout 10 "$REALBIN" wakewait "$@" 2>"$WORK/real.err"; }

  out=$("$REALBIN" --help 2>/dev/null)
  t_contains "wakewait" "$out" "真机二进制 --help 列出 wakewait"

  # 4.1 已存在 → exists，立即返回；不删除。
  rm -f "$RW" "$RA"
  printf '1700000000\n' > "$RW"
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 2); rc=$?
  en=$(date +%s)
  t_eq "$rc" "0" "真实 Go：wake 已存在 → rc=0"
  t_eq "$out" "$(want_kv 1 exists)" "真实 Go：已存在 → woke=1 reason=exists"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：已存在立即返回（${en}−${st}≤1s）"; else t_bad "真实 Go：已存在却耗时 $((en - st))s"; fi
  t_eq "$(cat "$RW" 2>/dev/null)" "1700000000" "真实 Go：已存在 wake 内容不变"
  rm -f "$RW"

  # 4.2 等待期间创建 → inotify（Linux）/ poll（Windows exe）；提前醒；不删除。
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RW" ) &
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 3); rc=$?
  en=$(date +%s)
  t_file "$RW" "真实 Go：wake 中途出现，返回时文件存在"
  wait 2>/dev/null
  t_eq "$rc" "0" "真实 Go：中途创建 → rc=0"
  t_eq "$out" "$(want_kv 1 "$_AUTO_REASON")" "真实 Go：auto 中途创建 → woke=1 reason=$_AUTO_REASON（Linux=inotify / 非 Linux=poll）"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：中途创建提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go：中途创建未提前醒（${en}−${st}s）"; fi
  t_eq "$(ww_exists "$RW")" "yes" "真实 Go：创建的 wake 不被删除"
  rm -f "$RW"

  # 4.3 rename（temp → wake）→ inotify（IN_MOVED_TO）/ poll；文件保留、temp 消失。
  printf 'epoch\n' > "$RW.tmp"
  ( sleep 0.35 2>/dev/null || sleep 1; mv -f "$RW.tmp" "$RW" ) &
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 3); rc=$?
  en=$(date +%s)
  wait 2>/dev/null
  t_eq "$rc|$out" "0|$(want_kv 1 "$_AUTO_REASON")" "真实 Go：rename 到 wake → woke=1 reason=$_AUTO_REASON"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：rename 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go：rename 未提前醒（${en}−${st}s）"; fi
  t_eq "$(cat "$RW" 2>/dev/null)|$(ww_exists "$RW.tmp")" "epoch|no" "真实 Go：rename 后 wake 内容正确、temp 已不在"
  rm -f "$RW" "$RW.tmp"

  # 4.4 --also-file（不同目录）中途出现 → also；不删 also、不触碰 wake。
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RA" ) &
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --also-file "$RA" --timeout 3); rc=$?
  en=$(date +%s)
  t_file "$RA" "真实 Go：--also-file 中途出现，返回时文件存在"
  wait 2>/dev/null
  t_eq "$rc|$out" "0|$(want_kv 1 also)" "真实 Go：--also-file 中途出现 → woke=1 reason=also"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：--also-file 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go：--also-file 未提前醒（${en}−${st}s）"; fi
  t_eq "$(ww_exists "$RW")|$(ww_exists "$RA")" "no|yes" "真实 Go：also 唤醒不创建 wake、不删除 also"
  rm -f "$RA"

  # 4.5 --also-file 已存在（主 wake 不存在）→ 立即 also。
  : > "$RA"
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --also-file "$RA" --timeout 2); rc=$?
  en=$(date +%s)
  t_eq "$rc|$out" "0|$(want_kv 1 also)" "真实 Go：--also-file 已存在 → woke=1 reason=also"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：also 已存在立即返回（${en}−${st}≤1s）"; else t_bad "真实 Go：also 已存在却耗时 $((en - st))s"; fi
  t_eq "$(ww_exists "$RA")" "yes" "真实 Go：已存在的 also 不被删除"
  rm -f "$RA"

  # 4.6 超时 → woke=0 reason=timeout，rc=0；等满 ~1s；不创建文件。
  rm -f "$RW" "$RA"
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 1 --poll-ms 50); rc=$?
  en=$(date +%s)
  t_eq "$rc|$out" "0|$(want_kv 0 timeout)" "真实 Go：超时 → rc=0 woke=0 reason=timeout"
  if [ $((en - st)) -ge 1 ] && [ $((en - st)) -le 4 ]; then t_ok "真实 Go：超时等满 ~1s（${en}−${st}s）"; else t_bad "真实 Go：超时耗时异常（${en}−${st}s）"; fi
  t_eq "$(ww_exists "$RW")|$(ww_exists "$RA")" "no|no" "真实 Go：超时不创建文件"

  # 4.7 小数秒 --timeout 0.25：可解析、约 0.25s 后 timeout（不报参数错）。
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 0.25 --poll-ms 20); rc=$?
  en=$(date +%s)
  t_eq "$rc|$out" "0|$(want_kv 0 timeout)" "真实 Go：小数秒 --timeout 0.25 → 正常 timeout（rc0）"
  if [ $((en - st)) -le 2 ]; then t_ok "真实 Go：--timeout 0.25 在 2s 内返回（${en}−${st}s）"; else t_bad "真实 Go：--timeout 0.25 耗时过长（${en}−${st}s）"; fi

  # 4.8 --mode poll：Linux 上也强制轮询 → reason=poll。
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RW" ) &
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --timeout 3 --poll-ms 50 --mode poll); rc=$?
  en=$(date +%s)
  wait 2>/dev/null
  t_eq "$rc|$out" "0|$(want_kv 1 poll)" "真实 Go：--mode poll → woke=1 reason=poll（Linux 也不走 inotify）"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go：--mode poll 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go：--mode poll 未提前醒（${en}−${st}s）"; fi
  rm -f "$RW"

  # 4.9 --also-file 的父目录缺失 → 轮询降级；目录稍后建好并写 also → reason=also。
  rm -rf "$REALCASE/late"
  ( sleep 0.3 2>/dev/null || sleep 1; mkdir -p "$REALCASE/late"; : > "$REALCASE/late/cell.req" ) &
  st=$(date +%s)
  out=$(real_ww --wake-file "$RW" --also-file "$REALCASE/late/cell.req" --timeout 3 --poll-ms 50); rc=$?
  en=$(date +%s)
  wait 2>/dev/null
  t_eq "$rc|$out" "0|$(want_kv 1 also)" "真实 Go：--also-file 目录缺失 → 轮询降级仍能 also"
  if [ $((en - st)) -le 2 ]; then t_ok "真实 Go：缺目录降级后提前醒（${en}−${st}≤2s）"; else t_bad "真实 Go：缺目录降级响应过慢（${en}−${st}s）"; fi
  t_eq "$(ww_exists "$REALCASE/late/cell.req")" "yes" "真实 Go：降级路径不删除 also"
  rm -rf "$REALCASE/late"

  # 4.10 坏参数 → rc=2 且无 stdout；stderr 含原因（shell 据此回落旧 loop）。
  _bad_rc=""
  for _args in \
    "--wake-file $RW --timeout abc" \
    "--wake-file $RW --timeout 1 --poll-ms 0" \
    "--wake-file $RW --timeout 1 --mode bogus" \
    "--wake-file $RW --timeout 1 --bogus" \
    "--timeout 1" \
    "--wake-file $RW" \
    "--wake-file . --timeout 1"; do
    # shellcheck disable=SC2086
    out=$(real_ww $_args); rc=$?
    t_eq "$rc|$out" "2|" "真实 Go 坏参数 [$_args] → rc=2、无 stdout（回落旧 loop）"
  done
  out=$(real_ww --wake-file "$RW" --timeout abc 2>/dev/null); rc=$?
  t_contains "invalid --timeout" "$(cat "$WORK/real.err" 2>/dev/null)" "真实 Go 坏参数：stderr 有原因"
  t_eq "$rc" "2" "真实 Go 坏参数：rc=2"

  # 4.11 用真实 Go 二进制跑 sleep_loop 接入模型：参数/early wake/also/timeout/开关。
  rm -f "$REAL_CALLS"
  MODDIR="$WORK/realmod"; AH_STATE_DIR="$REALCASE/state"; CELL_CPU_REQ="$RA"
  WAKEWAIT_GO=1; export WAKEWAIT_GO
  : > "$RW"
  st=$(date +%s)
  sleep_loop_go 2; rc=$?
  en=$(date +%s)
  t_eq "$rc|$WAKE_GO_WOKE|$WAKE_GO_REASON" "0|1|exists" "真实 Go sleep_loop：已存在 wake → exists"
  t_eq "$(wc -l < "$REAL_CALLS" | tr -d ' ')" "1" "真实 Go sleep_loop：调用 ah-netd wakewait 一次"
  t_contains "wakewait --wake-file $RW --also-file $RA --timeout 2 --poll-ms 250" "$(cat "$REAL_CALLS")" "真实 Go sleep_loop：参数与原 sleep_loop 状态一致"
  t_eq "$(ww_exists "$RW")" "yes" "真实 Go sleep_loop：已存在 wake 不被删除"
  rm -f "$RW"

  : > "$REAL_CALLS"
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RW" ) &
  st=$(date +%s)
  sleep_loop_go 2; rc=$?
  en=$(date +%s)
  t_file "$RW" "真实 Go sleep_loop：wake 中途出现，返回时存在"
  wait 2>/dev/null
  t_eq "$rc|$WAKE_GO_WOKE|$WAKE_GO_REASON" "0|1|$_AUTO_REASON" "真实 Go sleep_loop：wake 中途出现 → $_AUTO_REASON，提前返回"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go sleep_loop：wake 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go sleep_loop：wake 未提前醒（${en}−${st}s）"; fi
  rm -f "$RW"

  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RA" ) &
  st=$(date +%s)
  sleep_loop_go 2; rc=$?
  en=$(date +%s)
  t_file "$RA" "真实 Go sleep_loop：CELL_CPU_REQ 中途出现，返回时存在"
  wait 2>/dev/null
  t_eq "$rc|$WAKE_GO_WOKE|$WAKE_GO_REASON" "0|1|also" "真实 Go sleep_loop：CELL_CPU_REQ 中途出现 → also，提前返回"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go sleep_loop：CELL_CPU_REQ 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go sleep_loop：CELL_CPU_REQ 未提前醒（${en}−${st}s）"; fi
  t_eq "$(ww_exists "$RW")" "no" "真实 Go sleep_loop：also 唤醒不创建 wake"
  rm -f "$RA"

  st=$(date +%s)
  sleep_loop_go 1; rc=$?
  en=$(date +%s)
  t_eq "$rc|$WAKE_GO_WOKE|$WAKE_GO_REASON" "0|0|timeout" "真实 Go sleep_loop：无文件等满 → timeout"
  if [ $((en - st)) -ge 1 ] && [ $((en - st)) -le 4 ]; then t_ok "真实 Go sleep_loop：无文件等满 ~1s（${en}−${st}s）"; else t_bad "真实 Go sleep_loop：无文件耗时异常（${en}−${st}s）"; fi

  # WAKEWAIT_GO=0：真实二进制一次也不调，旧 loop 仍工作。
  : > "$REAL_CALLS"
  WAKEWAIT_GO=0; export WAKEWAIT_GO
  ( sleep 0.35 2>/dev/null || sleep 1; : > "$RW" ) &
  st=$(date +%s)
  sleep_loop_go 2; rc=$?
  en=$(date +%s)
  t_file "$RW" "真实 Go sleep_loop：WAKEWAIT_GO=0 旧 loop 等到 wake"
  wait 2>/dev/null
  t_eq "$rc|$(wc -l < "$REAL_CALLS" | tr -d ' ')" "0|0" "真实 Go sleep_loop：WAKEWAIT_GO=0 不调 ah-netd"
  if [ $((en - st)) -le 1 ]; then t_ok "真实 Go sleep_loop：WAKEWAIT_GO=0 旧 loop 提前醒（${en}−${st}≤1s）"; else t_bad "真实 Go sleep_loop：WAKEWAIT_GO=0 旧 loop 未提前醒（${en}−${st}s）"; fi
  rm -f "$RW"
  WAKEWAIT_GO=1; export WAKEWAIT_GO
else
  t_ok "跳过真实 Go 主机二进制段（未设 AH_WAKEWAIT_REAL_BIN 或不可执行；fake/静态用例已覆盖）"
fi

t_summary
