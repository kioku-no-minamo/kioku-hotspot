#!/system/bin/sh
# 下载 sing-box 静态二进制到 <模块>/bin/sing-box（二进制不入仓库）
#
#   sh tools/fetch-singbox.sh [版本号，默认 1.14.8]
#
# 必须用 -musl 变体：官方 linux-arm64 普通包是 glibc 动态链接，Android 的 Bionic
# 没有 /lib/ld-linux-aarch64.so.1，解出来会报 "not found"。musl 是静态的，可直接跑。
set -e
VER="${1:-1.14.8}"
MODDIR=$(cd "$(dirname "$0")/.." && pwd)

case "$(uname -m)" in
  aarch64|arm64) A=arm64 ;;
  armv7l|armv8l) A=armv7 ;;
  x86_64)        A=amd64 ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac

URL="https://github.com/SagerNet/sing-box/releases/download/v${VER}/sing-box-${VER}-linux-${A}-musl.tar.gz"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "→ $URL"
curl -fL --retry 3 --connect-timeout 15 -o "$TMP/sb.tar.gz" "$URL"
tar -xzf "$TMP/sb.tar.gz" -C "$TMP"

SRC=$(ls -1 "$TMP"/sing-box-*/sing-box 2>/dev/null | head -1)
[ -x "$SRC" ] || { echo "压缩包里没找到 sing-box" >&2; exit 1; }

mkdir -p "$MODDIR/bin"
OUT="$MODDIR/bin/sing-box"
cp -f "$SRC" "$OUT"
chmod 755 "$OUT"

# 可选瘦身：strip 后体积约减半；失败或跑不起来就回退
if command -v strip >/dev/null 2>&1; then
  strip --strip-unneeded "$OUT" 2>/dev/null || true
  "$OUT" version >/dev/null 2>&1 || { cp -f "$SRC" "$OUT"; chmod 755 "$OUT"; }
fi

# 硬校验：必须真的能在这台设备上执行
if ! "$OUT" version >/dev/null 2>&1; then
  echo "✗ 二进制无法在本机运行（架构或 libc 不匹配）" >&2
  echo "  可尝试 Termux 包：pkg install sing-box" >&2
  exit 1
fi

"$OUT" version | head -2
echo "✓ 已安装: $OUT ($(du -h "$OUT" | cut -f1))"
