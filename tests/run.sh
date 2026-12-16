#!/system/bin/sh
# tests/run.sh —— 离线 shell 测试入口：按文件名顺序发现并运行 tests/test_*.sh
#
#   sh tests/run.sh                 # 用 sh 逐个跑
#   TEST_SH=mksh sh tests/run.sh    # 指定被测 shell（Android mksh / dash / ...）
#
# 每个测试自己建临时目录、用 AH_STATE_DIR/STATE_SCHEMA_DIR 隔离，不碰真实状态。
set -u

TESTDIR=$(cd "${0%/*}" && pwd)
TOOLBIN=""

# 本地 Windows/MSYS：默认 PATH 里可能没有 sleep/sha256sum/md5sum/unzip，sort/find 还会
# 命中 C:\Windows\System32 的同名程序（语义不同）。只把缺失/不合适的工具链到临时目录；
# 不把整个 Git/usr/bin 放最前（会换掉 sed，在 DSH 的 shell 下 state.sh 的转义会失败）。
_ah_toolbin() {
  local __g __n __p __need="" __tb
  __g="/c/Program Files/Git/usr/bin"
  [ -d "$__g" ] || return 0
  for __n in sha256sum md5sum sleep sort find unzip; do
    __p=$(command -v "$__n" 2>/dev/null) || __p=""
    case "$__p" in
      ""|/c/[Ww]indows/*) __need="$__need $__n" ;;
    esac
  done
  [ -n "$__need" ] || return 0
  __tb="${TMPDIR:-/tmp}/ah_toolbin.$$"
  mkdir -p "$__tb" || return 0
  for __n in $__need; do
    if [ -x "$__g/$__n" ]; then
      ln -s "$__g/$__n" "$__tb/$__n" 2>/dev/null || cp "$__g/$__n" "$__tb/$__n" 2>/dev/null
    elif [ -x "$__g/$__n.exe" ]; then
      ln -s "$__g/$__n.exe" "$__tb/$__n" 2>/dev/null || cp "$__g/$__n.exe" "$__tb/$__n" 2>/dev/null
    fi
  done
  PATH="$__tb:$PATH"; export PATH
  TOOLBIN="$__tb"
}

_ah_toolbin
trap '[ -n "$TOOLBIN" ] && rm -rf "$TOOLBIN"' EXIT INT TERM

export LC_ALL=C
export TZ=UTC

RUN_SH=${TEST_SH:-sh}
# 给 tests/test_manifest.sh 这类会在内部再启动一个 sh 的测试用（保持同一被测 shell）。
AH_TEST_SH=${AH_TEST_SH:-$RUN_SH}
export AH_TEST_SH

pass=0
fail=0
total=0
failed=""

for t in "$TESTDIR"/test_*.sh; do
  [ -f "$t" ] || continue
  total=$((total + 1))
  name=${t##*/}
  echo "== $name"
  "$RUN_SH" "$t"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    failed="$failed $name"
    echo "FAIL $name (exit $rc)"
  fi
  echo
done

if [ "$total" -eq 0 ]; then
  echo "!! 没有找到 tests/test_*.sh" >&2
  exit 1
fi

echo "汇总: $total 个测试文件，$pass 通过，$fail 失败"
[ "$fail" -eq 0 ] || { echo "失败:$failed"; exit 1; }
exit 0
