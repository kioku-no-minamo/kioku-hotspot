#!/system/bin/sh
# tools/build-netd.sh —— 构建 ah-netd（默认 linux/arm64，CGO_ENABLED=0，纯 Go stdlib）
#
# 用法：
#   sh tools/build-netd.sh                 # 交叉编译 Android aarch64 → bin/ah-netd
#   sh tools/build-netd.sh --host          # 本机 OS/arch → out/ah-netd.host[.exe]（本地检查/单测，不入包）
#   sh tools/build-netd.sh --out PATH      # 指定输出
#   GO=/path/to/go sh tools/build-netd.sh  # 指定 Go（默认 PATH 里的 go）
#
# 环境变量：GO（go 可执行文件）；GOOS/GOARCH 可覆盖默认的 linux/arm64。
# 本机没有 Go 时：下载 https://go.dev/dl/ 的 zip 解压，再
#   GO="$TMP/go/bin/go" sh tools/build-netd.sh
# 产物 bin/ah-netd 是可入库的静态链接 ELF（~2.2MB）；tools/package.sh 的 DIRS 已含 bin/。
# 设备侧不需要 Go：二进制在开发机编好后随模块部署（设备上务必 chmod 755）。
set -u

ROOT=$(cd "${0%/*}/.." 2>/dev/null && pwd) || { echo "!! cannot resolve repo root" >&2; exit 1; }

usage() {
  echo "usage: tools/build-netd.sh [--host] [--out PATH]"
  echo "  default: GOOS=linux GOARCH=arm64 CGO_ENABLED=0 -> bin/ah-netd"
  echo "  --host:  build for this machine -> out/ah-netd.host[.exe] (local --version/tests; out/ 不入包)"
  echo "  --out:   explicit output path"
  echo "  env GO=/path/to/go selects the Go toolchain"
}

OUT=""
HOST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST=1 ;;
    --out)
      shift
      [ $# -gt 0 ] || { echo "!! --out needs a path" >&2; exit 2; }
      OUT=$1
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "!! unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

GO_BIN=${GO:-}
if [ -z "$GO_BIN" ]; then
  GO_BIN=$(command -v go 2>/dev/null || true)
fi
if [ -z "$GO_BIN" ] || [ ! -x "$GO_BIN" ]; then
  echo "!! 找不到 Go 工具链（可用 GO=/path/to/go 指定；下载：https://go.dev/dl/）" >&2
  exit 1
fi

TARGET_OS=${GOOS:-linux}
TARGET_ARCH=${GOARCH:-arm64}
if [ "$HOST" = 1 ]; then
  TARGET_OS=$("$GO_BIN" env GOHOSTOS 2>/dev/null | tr -d ' \r')
  TARGET_ARCH=$("$GO_BIN" env GOHOSTARCH 2>/dev/null | tr -d ' \r')
  [ -n "$TARGET_OS" ] || { echo "!! cannot detect host GOOS via: $GO_BIN env GOHOSTOS" >&2; exit 1; }
  [ -n "$TARGET_ARCH" ] || { echo "!! cannot detect host GOARCH via: $GO_BIN env GOHOSTARCH" >&2; exit 1; }
  if [ -z "$OUT" ]; then
    # 放 out/（.gitignore 已忽略、package.sh 不打包），避免 npm/go 中间产物混进 bin/。
    OUT="$ROOT/out/ah-netd.host"
    [ "$TARGET_OS" = windows ] && OUT="$OUT.exe"
  fi
else
  [ -n "$OUT" ] || OUT="$ROOT/bin/ah-netd"
fi

# --out 相对路径按调用者 cwd 解析成绝对路径（后面要 cd 进模块目录再 go build）。
case "$OUT" in
  /*|[A-Za-z]:[\\/]*) ;;
  *) OUT="$(pwd)/$OUT" ;;
esac

# module.prop 的 version 形如 "1.77 (2026-12-17)"：只取第一个字段（Go 的 -X 值不能带空格）。
VER=$(sed -n 's/^version=//p' "$ROOT/module.prop" 2>/dev/null | head -1 | awk '{print $1}' | tr -d '\r')
[ -n "$VER" ] || VER=dev

mkdir -p "$(dirname "$OUT")" || { echo "!! cannot create output dir: $(dirname "$OUT")" >&2; exit 1; }

echo "- go: $("$GO_BIN" version 2>/dev/null || printf '%s' "$GO_BIN")"
echo "- target: $TARGET_OS/$TARGET_ARCH  CGO_ENABLED=0  trimpath  -s -w  version=$VER"
cd "$ROOT/src/ahnetd" || { echo "!! missing src/ahnetd" >&2; exit 1; }
# GOTOOLCHAIN=local：不让 go 自己联网拉 toolchain（go.mod 只要求 1.21）。
if ! GOTOOLCHAIN=local GOOS="$TARGET_OS" GOARCH="$TARGET_ARCH" CGO_ENABLED=0 \
      "$GO_BIN" build -trimpath -buildvcs=false \
      -ldflags "-s -w -X main.version=$VER" -o "$OUT" .; then
  echo "!! go build failed" >&2
  exit 1
fi
[ -f "$OUT" ] || { echo "!! build produced no output: $OUT" >&2; exit 1; }

SIZE=$(wc -c < "$OUT" | tr -d ' ')
echo "- built: $OUT ($SIZE bytes)"
if [ "$TARGET_OS" = linux ]; then
  if command -v sha256sum >/dev/null 2>&1; then
    echo "- sha256: $(sha256sum "$OUT" | awk '{print $1}')"
  fi
  if command -v readelf >/dev/null 2>&1; then
    echo "- elf: $(readelf -h "$OUT" 2>/dev/null | awk -F: '/Class:|Data:|Machine:/{gsub(/^[ \t]+/,"",$2); printf "%s; ", $2}')"
  fi
fi
exit 0
