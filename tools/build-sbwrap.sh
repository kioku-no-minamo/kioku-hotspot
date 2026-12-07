#!/system/bin/sh
# tools/build-sbwrap.sh —— 在设备 / Termux 上编译降权启动器 bin/sbwrap
#
#   sh tools/build-sbwrap.sh
#   CC=clang sh tools/build-sbwrap.sh
#
# 源码只有 src/sbwrap.c；依赖 Linux capability/prctl 头（Bionic 自带），
# 需要 clang 或 gcc：Termux 里 `pkg install clang`。
set -u
ROOT=$(cd "${0%/*}/.." && pwd)
SRC="$ROOT/src/sbwrap.c"
OUT="$ROOT/bin/sbwrap"

[ -f "$SRC" ] || { echo "缺少 $SRC" >&2; exit 1; }

if [ -z "${CC:-}" ]; then
  for c in cc clang gcc; do
    command -v "$c" >/dev/null 2>&1 && { CC=$c; break; }
  done
fi
[ -n "${CC:-}" ] || { echo "找不到 C 编译器（Termux: pkg install clang）" >&2; exit 1; }

mkdir -p "$ROOT/bin"
echo "→ $CC -O2 -Wall -Wextra -o $OUT $SRC"
"$CC" -O2 -Wall -Wextra -o "$OUT" "$SRC" || exit 1
chmod 755 "$OUT"
command -v strip >/dev/null 2>&1 && strip --strip-unneeded "$OUT" 2>/dev/null

# 跑一下 usage（无参数返回 2），确认真的能在本机执行
"$OUT" 2>&1 | head -n 1
ls -l "$OUT"
echo "✓ 已生成 $OUT"
