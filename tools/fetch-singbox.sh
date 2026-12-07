#!/system/bin/sh
# 下载 sing-box 静态二进制到 <模块>/bin/sing-box（不进仓库）
# 用法: sh tools/fetch-singbox.sh [版本号，默认 1.14.8]
set -e
VER="${1:-1.14.8}"
MODDIR=$(cd "$(dirname "$0")/.." && pwd)

case "$(uname -m)" in
  aarch64|arm64) A=arm64 ;;
  armv7l|armv8l) A=armv7 ;;
  x86_64)        A=amd64 ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 1 ;;
esac

URL="https://github.com/SagerNet/sing-box/releases/download/v${VER}/sing-box-${VER}-linux-${A}.tar.gz"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "→ $URL"
curl -fL --retry 3 --connect-timeout 15 -o "$TMP/sb.tar.gz" "$URL"
tar -xzf "$TMP/sb.tar.gz" -C "$TMP"

mkdir -p "$MODDIR/bin"
cp -f "$TMP"/sing-box-*/sing-box "$MODDIR/bin/sing-box"
chmod 755 "$MODDIR/bin/sing-box"

"$MODDIR/bin/sing-box" version | head -2
echo "✓ 已安装: $MODDIR/bin/sing-box ($(du -h "$MODDIR/bin/sing-box" | cut -f1))"
