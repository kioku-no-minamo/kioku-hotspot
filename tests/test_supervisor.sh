#!/system/bin/sh
# tests/test_supervisor.sh —— 1.82：supervisor 采用既有 tunshare（单实例 exit 0）而非重启循环
#
# 背景：tunshare.sh 单实例守卫遇到已有实例时 exit 0；旧 supervisor 把 rc=0 当失败，
# 每 60s 拉起→exit 0→再拉起（22:40 实测 restarts=120，真实 tunshare 一直活着）。
# 本测试用最小假 MOD + 假 tunshare（同单实例语义）+ 真 supervisor：
#   1) 先起一个孤儿 tunshare（写入 pidfile）；启动 supervisor 的 __run 后应采用它（不是另起，
#      也不计入 restarts；日志 "adopted existing pid="）；
#   2) `supervisor.sh restart tunshare` 应停掉采用的 pid 并起新 tunshare（pid 改变、旧 pid 消失）；
#   3) 运行 2s 不再出现 "slot tunshare exited rc=0" 的循环日志。
# Windows/MSYS 下没有 flock 也能跑（直接 AH_SUP_INNER=1 __run，绕过 CLI 的锁）；若 /proc 不可用则跳过动态部分。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_supervisor.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
SUP="$ROOT/tools/supervisor.sh"
SRC=$(cat "$SUP")

cleanup() {
  [ -n "${SUP_PID:-}" ] && kill -TERM "$SUP_PID" 2>/dev/null
  for _p in ${ORPHAN_PID:-} ${CUR_PID:-}; do
    [ -n "$_p" ] && kill -TERM "$_p" 2>/dev/null
  done
  sleep 0.2 2>/dev/null || :
  for _p in ${SUP_PID:-} ${ORPHAN_PID:-} ${CUR_PID:-}; do
    [ -n "$_p" ] && kill -KILL "$_p" 2>/dev/null
  done
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

echo "== 1. 源码约束 =="
t_contains 'adopt_tunshare()' "$SRC" "有 adopt_tunshare（采用既有 tunshare）"
t_contains 'TUNSHARE_PIDF=${TUNSHARE_PIDF:-/data/local/tmp/tunshare.pid}' "$SRC" "TUNSHARE_PIDF 可覆盖（测试）"
t_contains 'slot tunshare adopted existing pid=$S_tunshare_pid' "$SRC" "采用日志"
t_contains '*"$MODDIR/tunshare.sh"*' "$SRC" "采用前校验 cmdline 是模块 tunshare.sh"
t_contains 'proc_fields "$_p" || return 1' "$SRC" "采用前校验 /proc 存活"
t_contains 'start_slot() {' "$SRC" "start_slot 存在"
t_contains 'if [ "$s" = "tunshare" ] && adopt_tunshare; then' "$SRC" "start_slot 先尝试采用（避免另起重复实例）"
t_contains 'launch exited rc=$rc; no restart' "$SRC" "handle_exit 对既有 tunshare 采用（不计失败/不重启）"

# 动态测试需要可用 /proc/<pid>/stat 与基础 shell 工具；MSYS /proc 可用时会跑
if [ ! -r /proc/self/stat ] || ! command -v sleep >/dev/null 2>&1 || ! command -v tr >/dev/null 2>&1; then
  t_ok "跳过动态采用测试（本机无 /proc 或基础工具）"
  t_summary
  exit $?
fi

echo "== 2. 动态：采用孤儿 tunshare / restart / 无重启循环 =="
W="$WORK/sup"; MOD="$W/mod"; mkdir -p "$MOD/tools"
cp "$SUP" "$MOD/tools/supervisor.sh"
cat > "$MOD/config.conf" <<'EOF'
CONN_LOG=0
CPU_WATCH=0
PROXY_KEEPALIVE=0
EOF
for s in daemon stabilityd netwatch; do
  cat > "$MOD/$s.sh" <<'EOF'
#!/bin/sh
trap 'exit 0' TERM INT
while :; do sleep 1; done
EOF
  chmod +x "$MOD/$s.sh"
done
cat > "$MOD/tunshare.sh" <<'EOF'
#!/bin/sh
# 假 tunshare：与真实脚本相同的单实例语义（已有实例 → exit 0；否则持锁循环）
LOCK=${TUNSHARE_LOCK:?}
PIDF=${TUNSHARE_PIDF:?}
if ! mkdir "$LOCK" 2>/dev/null; then
  sleep 1
  old=$(cat "$PIDF" 2>/dev/null)
  if [ -n "$old" ] && [ -d "/proc/$old" ]; then exit 0; fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$PIDF"
trap 'rm -rf "$LOCK"; rm -f "$PIDF"; exit 0' TERM INT
while :; do sleep 1; done
EOF
chmod +x "$MOD/tunshare.sh"

export TUNSHARE_LOCK="$W/tunshare.lock" TUNSHARE_PIDF="$W/tunshare.pid"
# 先起孤儿 tunshare（模拟旧 supervisor 遗留/启动竞态）
( cd "$MOD" || exit 1; exec sh "$MOD/tunshare.sh" ) </dev/null >/dev/null 2>&1 &
ORPHAN_PID=$!
i=0
while [ "$i" -lt 30 ]; do
  [ "$(cat "$TUNSHARE_PIDF" 2>/dev/null)" = "$ORPHAN_PID" ] && break
  sleep 0.2 2>/dev/null || sleep 1
  i=$((i + 1))
done
t_eq "$(cat "$TUNSHARE_PIDF" 2>/dev/null)" "$ORPHAN_PID" "孤儿 tunshare 已写 pidfile"

# 直接跑 inner（AH_SUP_INNER=1 绕过 flock；设备上 supervisor.sh run 等价于带锁）
AH_SUP_INNER=1 AH_SUP_DIR="$W/state" AH_SUP_PIDFILE="$W/sup.pid" AH_SUP_LOG="$W/sup.log" \
  AH_SUP_TEST_PATH="$PATH" TUNSHARE_PIDF="$TUNSHARE_PIDF" TUNSHARE_LOCK="$TUNSHARE_LOCK" \
  sh "$MOD/tools/supervisor.sh" __run >/dev/null 2>&1 &
SUP_PID=$!

slot_pid() {
  sed -n 's/^slot tunshare pid=\([0-9][0-9]*\).*/\1/p' "$W/state/state" 2>/dev/null | head -1
}
i=0
while [ "$i" -lt 80 ]; do
  [ -n "$(slot_pid)" ] && break
  sleep 0.2 2>/dev/null || sleep 1
  i=$((i + 1))
done
if [ "${AH_SUP_DEBUG:-0}" = 1 ]; then echo "DBG state:"; cat "$W/state/state" 2>/dev/null; echo "DBG log:"; grep -E 'tunshare|supervisor started' "$W/sup.log" 2>/dev/null | head -12; fi
t_eq "$(slot_pid)" "$ORPHAN_PID" "supervisor 启动即采用既有 tunshare（state pid=孤儿）"
t_eq "$(grep -c 'slot tunshare adopted existing pid=' "$W/sup.log" 2>/dev/null || true)" "1" "日志记录 adopted existing pid（一次）"
t_eq "$(grep -c 'slot tunshare started' "$W/sup.log" 2>/dev/null || true)" "0" "没有另起新的 tunshare 子进程"
sleep 2
t_eq "$(slot_pid)" "$ORPHAN_PID" "2s 后仍采用同一 pid（无重启循环）"
t_eq "$(grep -c 'slot tunshare exited rc=0' "$W/sup.log" 2>/dev/null || true)" "0" "没有 'exited rc=0' 失败循环"

# restart tunshare：停掉采用的孤儿并起新实例
CUR_PID="$ORPHAN_PID"
AH_SUP_DIR="$W/state" AH_SUP_PIDFILE="$W/sup.pid" AH_SUP_LOG="$W/sup.log" \
  AH_SUP_TEST_PATH="$PATH" TUNSHARE_PIDF="$TUNSHARE_PIDF" TUNSHARE_LOCK="$TUNSHARE_LOCK" \
  sh "$MOD/tools/supervisor.sh" restart tunshare >/dev/null 2>&1
i=0; NEW_PID=""
while [ "$i" -lt 100 ]; do
  NEW_PID=$(slot_pid)
  [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$ORPHAN_PID" ] && break
  sleep 0.2 2>/dev/null || sleep 1
  i=$((i + 1))
done
t_ne "$NEW_PID" "$ORPHAN_PID" "restart tunshare → state pid 改变"
t_eq "$([ -d "/proc/$ORPHAN_PID" ] && echo alive || echo gone)" "gone" "旧（被采用的）tunshare 已被 stop_slot 停掉"
t_eq "$([ -n "$NEW_PID" ] && [ -d "/proc/$NEW_PID" ] && echo alive || echo dead)" "alive" "新 tunshare 存活"
CUR_PID="$NEW_PID"

# 清理：TERM supervisor（会 stop_all_slots）并确认采用的槽位也被停掉
kill -TERM "$SUP_PID" 2>/dev/null
i=0
while [ "$i" -lt 40 ]; do
  [ -d "/proc/$SUP_PID" ] || break
  sleep 0.2 2>/dev/null || sleep 1
  i=$((i + 1))
done
t_eq "$([ -d "/proc/$SUP_PID" ] && echo alive || echo gone)" "gone" "supervisor 正常退出"
t_eq "$([ -n "$NEW_PID" ] && [ -d "/proc/$NEW_PID" ] && echo alive || echo gone)" "gone" "supervisor 退出时 adopted 槽位也被停掉"
SUP_PID=""; ORPHAN_PID=""; CUR_PID=""

t_summary
