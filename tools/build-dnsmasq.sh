#!/system/bin/sh
# tools/build-dnsmasq.sh —— 构建模块内置的新版 dnsmasq（静态 aarch64 / musl）
#
# 为什么：系统 /system/bin/dnsmasq 是 2009 年的 2.51（多 default 上游会卡死、无 SVCB/HTTPS 处理、
# 有空转 bug）。从 dnsmasq 2.93（2026-06）源码构建静态二进制，供 netmon 的 5353 代理使用
# （bin/dnsmasq；找不到时 netmon 自动回退系统 dnsmasq，见 tools/netmon.sh）。
#
# 依赖：curl/tar/sha256sum、GNU make（Windows 下为 mingw32-make）、Zig（作 C 交叉编译器）。
# 没有 zig 且未设置 ZIG 时，脚本会自动下载 Zig 0.17.1（Windows x86_64 zip / Linux x86_64 tar.xz）。
# 构建在临时目录进行，不污染仓库；产物写 bin/dnsmasq。
#
# 用法：
#   sh tools/build-dnsmasq.sh
#   ZIG=/path/to/zig MAKE=/path/to/make sh tools/build-dnsmasq.sh
#   DNSMASQ_VERSION=2.93 sh tools/build-dnsmasq.sh
#
# 编译特性（与上游源码相同，仅编译期开关）：NO_DNSSEC NO_IDN NO_LUASCRIPT NO_DBUS NO_TLS
# NO_INOTIFY NO_NFTSET NO_CONNTRACK NO_UBUS；静态链接 musl；strip。
# 生产参数注意：2.93 在 Android（无 root 用户名的 /etc/passwd）下不能用 --user=root；
# netmon 对内置引擎用 --user=（保持 uid 0），对旧系统 2.51 仍用 --user=root。
set -u

ROOT=$(cd "${0%/*}/.." 2>/dev/null && pwd) || { echo "!! cannot resolve repo root" >&2; exit 1; }
VER=${DNSMASQ_VERSION:-2.93}
SRC_SHA=${DNSMASQ_SHA256:-cc967771abdafeb43d10db18932d6b59fd4bed2c69c22acf8cb96aff6920d55f}
URL=${DNSMASQ_URL:-https://thekelleys.org.uk/dnsmasq/dnsmasq-$VER.tar.gz}
ZIG_VER=${ZIG_VERSION:-0.17.1}
OUT=${OUT:-$ROOT/bin/dnsmasq}
MAKE=${MAKE:-}
ZIG=${ZIG:-}
TMP=${TMPDIR:-/tmp}/ah-dnsmasq-build.$$
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM
mkdir -p "$TMP" || { echo "!! cannot create temp dir $TMP" >&2; exit 1; }

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') ;;
  *) echo "!! unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

# make：make → gmake → mingw32-make → 常见 Windows 绝对路径
if [ -z "$MAKE" ]; then
  for m in make gmake mingw32-make; do
    if command -v "$m" >/dev/null 2>&1; then MAKE=$m; break; fi
  done
fi
if [ -z "$MAKE" ]; then
  for m in /d/mingw64/bin/mingw32-make.exe /c/msys64/usr/bin/make.exe /c/msys64/mingw64/bin/mingw32-make.exe; do
    [ -x "$m" ] && { MAKE=$m; break; }
  done
fi
[ -n "$MAKE" ] || { echo "!! 找不到 make（可设 MAKE=/path/to/make|mingw32-make）" >&2; exit 1; }

# sha256 校验：sha256sum 优先；没有时用 shasum / openssl
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}' | tr -d '\\'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}' | tr -d '\\'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}' | tr -d '\\'
  else
    printf ''
  fi
}

echo "- dnsmasq: $VER ($URL)"
curl -fsSL --retry 2 -o "$TMP/dnsmasq.tar.gz" "$URL" || { echo "!! download dnsmasq failed" >&2; exit 1; }
GOT_SHA=$(sha256_of "$TMP/dnsmasq.tar.gz")
if [ -n "$GOT_SHA" ] && [ "$GOT_SHA" != "$SRC_SHA" ]; then
  echo "!! dnsmasq source sha256 mismatch: got $GOT_SHA want $SRC_SHA" >&2; exit 1
fi
echo "- source sha256: ${GOT_SHA:-unknown}"
tar -xzf "$TMP/dnsmasq.tar.gz" -C "$TMP" || { echo "!! extract dnsmasq failed" >&2; exit 1; }
[ -d "$TMP/dnsmasq-$VER" ] || { echo "!! source dir missing: $TMP/dnsmasq-$VER" >&2; exit 1; }

# Zig（C 交叉编译器）探测 / 自动下载
if [ -z "$ZIG" ] || [ ! -x "$ZIG" ]; then
  if command -v zig >/dev/null 2>&1; then
    ZIG=$(command -v zig)
  fi
fi
if [ -z "$ZIG" ] || [ ! -x "$ZIG" ]; then
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*)
      ZURL="https://ziglang.org/download/$ZIG_VER/zig-x86_64-windows-$ZIG_VER.zip"
      ZSHA="b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e"
      ;;
    Linux)
      ZURL="https://ziglang.org/download/$ZIG_VER/zig-x86_64-linux-$ZIG_VER.tar.xz"
      ZSHA="3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a"
      ;;
    *)
      echo "!! 没有 zig，且当前平台无自动下载；请设 ZIG=/path/to/zig" >&2; exit 1 ;;
  esac
  echo "- downloading Zig $ZIG_VER: $ZURL"
  if ! curl -fsSL --retry 2 -o "$TMP/zig.arc" "$ZURL"; then
    echo "!! 下载 Zig 失败；请手动安装并设 ZIG=/path/to/zig" >&2; exit 1
  fi
  ZGOT=$(sha256_of "$TMP/zig.arc")
  if [ -n "$ZGOT" ] && [ "$ZGOT" != "$ZSHA" ]; then
    echo "!! Zig sha256 mismatch: got $ZGOT want $ZSHA" >&2; exit 1
  fi
  mkdir -p "$TMP/zigtool"
  case "$ZURL" in
    *.zip) tar -xf "$TMP/zig.arc" -C "$TMP/zigtool" || { echo "!! extract zig failed" >&2; exit 1; } ;;
    *) tar -xJf "$TMP/zig.arc" -C "$TMP/zigtool" || { echo "!! extract zig failed" >&2; exit 1; } ;;
  esac
  ZIG=$(find "$TMP/zigtool" -maxdepth 3 -type f \( -name zig -o -name zig.exe \) | head -1)
  [ -n "$ZIG" ] && [ -x "$ZIG" ] || { echo "!! zig binary not found after extract" >&2; exit 1; }
fi
echo "- zig: $("$ZIG" version 2>/dev/null || echo "$ZIG")"
echo "- make: $MAKE"

# 静态 aarch64 musl；关闭可选特性；输出到 bin/dnsmasq
(
  cd "$TMP/dnsmasq-$VER" || exit 1
  "$MAKE" \
    "CC=$ZIG cc -target aarch64-linux-musl" \
    "CFLAGS=-Wall -W -O2 -fno-stack-protector" \
    "LDFLAGS=-static -s" \
    "COPTS=-DNO_DNSSEC -DNO_IDN -DNO_LUASCRIPT -DNO_DBUS -DNO_TLS -DNO_INOTIFY -DNO_NFTSET -DNO_CONNTRACK -DNO_UBUS"
) || { echo "!! dnsmasq build failed" >&2; exit 1; }

BIN="$TMP/dnsmasq-$VER/src/dnsmasq"
[ -f "$BIN" ] || { echo "!! build produced no dnsmasq binary" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")" || exit 1
cp -f "$BIN" "$OUT" || { echo "!! cannot write $OUT" >&2; exit 1; }
chmod 755 "$OUT" 2>/dev/null || true
SIZE=$(wc -c < "$OUT" | tr -d ' ')
echo "- built: $OUT ($SIZE bytes)"
echo "- sha256: $(sha256_of "$OUT")"
if command -v file >/dev/null 2>&1; then
  echo "- file: $(file "$OUT" 2>/dev/null | sed 's/^[^:]*: //')"
fi
if command -v readelf >/dev/null 2>&1; then
  echo "- elf: $(readelf -h "$OUT" 2>/dev/null | awk -F: '/Class:|Data:|Machine:/{gsub(/^[ \t]+/,"",$2); printf "%s; ", $2}')"
fi
exit 0
