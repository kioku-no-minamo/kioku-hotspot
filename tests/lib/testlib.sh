# tests/lib/testlib.sh —— 离线测试的最小断言库（POSIX sh，Android mksh 也能跑）
TESTS_PASS=0
TESTS_FAIL=0

t_ok()  { TESTS_PASS=$((TESTS_PASS + 1)); printf '  ✓ %s\n' "$*"; }
t_bad() { TESTS_FAIL=$((TESTS_FAIL + 1)); printf '  ✗ %s\n' "$*"; }
t_eq() {
  if [ "$1" = "$2" ]; then t_ok "$3"; else t_bad "$3 (got [$1], want [$2])"; fi
}
t_ne() {
  if [ "$1" != "$2" ]; then t_ok "$3"; else t_bad "$3 (both [$1])"; fi
}
t_zero() {
  if [ "$1" -eq 0 ] 2>/dev/null; then t_ok "$2"; else t_bad "$2 (rc=$1)"; fi
}
t_nonzero() {
  if [ "$1" -ne 0 ] 2>/dev/null; then t_ok "$2"; else t_bad "$2 (rc=$1)"; fi
}
t_contains() {
  case "$2" in
    *"$1"*) t_ok "$3" ;;
    *) t_bad "$3 (未找到 [$1] in: $(printf '%s' "$2" | head -c 400))" ;;
  esac
}
t_not_contains() {
  case "$2" in
    *"$1"*) t_bad "$3 (不应出现 [$1])" ;;
    *) t_ok "$3" ;;
  esac
}
t_file() {
  if [ -f "$1" ]; then t_ok "$2"; else t_bad "$2 (缺文件 $1)"; fi
}
t_summary() {
  echo "  结果: $TESTS_PASS 通过, $TESTS_FAIL 失败"
  [ "$TESTS_FAIL" -eq 0 ]
}
