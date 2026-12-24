#!/system/bin/sh
# tools/build-release.sh —— 产出可直接发布的模块 zip
#
#   sh tools/build-release.sh [sing-box 版本]
#   SB_VER=1.14.8 sh tools/build-release.sh
#
# 四步：确保二进制就位 → 调 package.sh 白名单打包 → 校验包内容 → 生成 SHA256SUMS
# 二进制不入 git（.gitignore 的 bin/sing-box），每次构建前会自动下载。
set -u

ROOT=$(cd "${0%/*}/.." && pwd)
SB_VER=${1:-${SB_VER:-1.14.8}}
DIST="$ROOT/dist"
BIN="$ROOT/bin/sing-box"

ID=$(sed -n 's/^id=//p' "$ROOT/module.prop" | head -1)
VER=$(sed -n 's/^version=//p' "$ROOT/module.prop" | head -1)
VERNUM=$(echo "$VER" | grep -oE '^[0-9]+(\.[0-9]+)*')
[ -n "$VERNUM" ] || VERNUM=dev
ZIP="$DIST/$( [ "$ID" = auto_hotspot ] && echo kioku-hotspot || echo "$ID" )-v${VERNUM}.zip"

h256() { sha256sum "$1" | cut -d' ' -f1; }

# 发布 buildId：与 manifest.sh 默认规则一致（versionCode-UTC-git短sha）。
# 显式传入的 BUILD_ID 优先（package.sh -> manifest.sh 原样写入暂存区）。
if [ -z "${BUILD_ID:-}" ]; then
  _vc=$(sed -n 's/^versionCode=//p' "$ROOT/module.prop" | head -1 | tr -d '\r')
  [ -n "$_vc" ] || _vc=dev
  _gitsha=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null | tr -d '\r\n')
  [ -n "$_gitsha" ] || _gitsha=nogit
  BUILD_ID="${_vc}-$(date -u +%Y%m%dT%H%M%SZ)-${_gitsha}"
fi
export BUILD_ID

mkdir -p "$DIST" || exit 1

# ---- 1. 二进制 ----------------------------------------------------------
if ! "$BIN" version >/dev/null 2>&1; then
  echo "→ bin/sing-box 不存在或不可用，开始下载 v${SB_VER}"
  sh "$ROOT/tools/fetch-singbox.sh" "$SB_VER" || exit 1
fi
GOT=$("$BIN" version 2>/dev/null | awk 'NR==1{print $3}')
[ "$GOT" = "$SB_VER" ] || {
  echo "!! 现有二进制 v${GOT} 与目标 v${SB_VER} 不一致" >&2
  echo "   删掉 bin/sing-box 后重跑，或显式传版本：sh tools/build-release.sh $SB_VER" >&2
  exit 1
}
echo "- sing-box v$GOT ✓"

# ---- 2. 打包 ------------------------------------------------------------
sh "$ROOT/tools/package.sh" "$ZIP" || exit 1

# ---- 3. 内容校验（宁可失败，也不发一个装不上的包）-----------------------
LIST=$(unzip -Z1 "$ZIP" 2>/dev/null)
fail() { echo "!! $1" >&2; exit 1; }
for need in bin/sing-box bin/dnsmasq tunshare.sh conf/singbox.json \
            manifest.sha256 manifest.id tools/manifest.sh tools/state.sh conf/schema/integrity.schema \
            getbeacon/classes.dex setsoftap/classes.dex \
            LICENSE LICENSES/GPL-3.0.txt LICENSES/sing-box.txt LICENSES/dnsmasq-GPL-2.0.txt \
            LICENSES/lit-BSD-3-Clause.txt LICENSES/Apache-2.0.txt LICENSES/qrcode-generator-MIT.txt \
            LICENSES/tslib-0BSD.txt LICENSES/trusted-types-MIT.txt THIRD-PARTY.md; do
  echo "$LIST" | grep -qx "$need" || fail "zip 里缺少 $need"
done
for bad in config.conf clients.allow; do
  echo "$LIST" | grep -qx "$bad" && fail "zip 里混入了敏感文件：$bad"
done
echo "$LIST" | grep -qE '\.(jks|keystore)$' && fail "zip 里混入了签名密钥"

# buildId 必须在 zip 的 module.prop / manifest.id 中一致，且不是占位 dev
ZIP_BUILD=$(unzip -p "$ZIP" module.prop 2>/dev/null | sed -n 's/^buildId=//p' | head -1 | tr -d '\r')
[ -n "$ZIP_BUILD" ] && [ "$ZIP_BUILD" != dev ] || fail "zip 的 module.prop 没有有效 buildId"
[ "$ZIP_BUILD" = "$BUILD_ID" ] || fail "zip buildId ($ZIP_BUILD) 与本次构建 BUILD_ID ($BUILD_ID) 不一致"
ID_BUILD=$(unzip -p "$ZIP" manifest.id 2>/dev/null | head -1 | tr -d '\r')
[ "$ID_BUILD" = "$ZIP_BUILD" ] || fail "manifest.id ($ID_BUILD) 与 module.prop buildId ($ZIP_BUILD) 不一致"

# 解压到临时目录，用包内工具自校验 manifest（离线，AH_STATE_DIR 用临时目录）
VDIR=$(mktemp -d 2>/dev/null) || fail "无法创建临时校验目录"
trap 'rm -rf "$VDIR"' EXIT INT TERM
unzip -q "$ZIP" -d "$VDIR" || fail "无法解压 zip 做 manifest 校验"
if ! AH_STATE_DIR="$VDIR/.ah_state" sh "$VDIR/tools/manifest.sh" verify --root "$VDIR" >/dev/null 2>&1; then
  fail "解压后的文件与 manifest.sha256 不一致"
fi
echo "- 发布指纹：buildId=$ZIP_BUILD，manifest.sha256 自校验通过"

# ---- 4. 校验和 ----------------------------------------------------------
SB_SHA=$(h256 "$BIN")
DM_SHA=$(h256 "$ROOT/bin/dnsmasq")
ZIP_SHA=$(h256 "$ZIP")
{
  echo "# $(basename "$ZIP")   构建于 $(date '+%Y-%m-%d %H:%M:%S')"
  echo "# buildId: $ZIP_BUILD"
  echo "# own code: MIT (LICENSE); third-party components keep their licenses (THIRD-PARTY.md)"
  echo "# sing-box v${SB_VER} (linux-arm64-musl, 未修改) © nekohasekai, GPL-3.0-or-later"
  echo "# dnsmasq v2.93 (aarch64-linux-musl, 未改源码; 编译期关可选特性) © Simon Kelley, GPL-2.0-or-later"
  echo "$ZIP_SHA  $(basename "$ZIP")"
  echo "$SB_SHA  bin/sing-box"
  echo "$DM_SHA  bin/dnsmasq"
} > "$DIST/SHA256SUMS"

echo
echo "=== 产物 ==="
ls -lh "$ZIP" "$DIST/SHA256SUMS" | sed 's/^/  /'
echo
echo "=== 发布说明可直接粘贴 ==="
cat <<BLURB
本 release 内含 sing-box v${SB_VER}（GPL-3.0-or-later，© nekohasekai），
为**未经修改**的官方 linux-arm64-musl 静态构建，仅以独立进程方式调用（聚合分发）。
另含 dnsmasq v2.93（GPL-2.0-or-later，© 2000-2026 Simon Kelley），由本模块从上游源码用
Zig 0.17.1 交叉编译的 aarch64-linux-musl 静态构建（未改源码；只关可选特性）。
本模块自有代码以 MIT License 发布（LICENSE）；上述第三方组件保留各自许可证，
WebUI 内打包的前端库同样保留其许可证（BSD-3-Clause / Apache-2.0 / MIT / 0BSD）。

· buildId：${ZIP_BUILD}
· 源码：https://github.com/SagerNet/sing-box/tree/v${SB_VER}
· 源码归档：https://github.com/SagerNet/sing-box/archive/refs/tags/v${SB_VER}.tar.gz
· dnsmasq 源码归档：https://thekelleys.org.uk/dnsmasq/dnsmasq-2.93.tar.gz（sha256 cc967771…）
· 自有代码许可证：LICENSE（MIT）
· 第三方许可证/声明：THIRD-PARTY.md、LICENSES/（GPL-3.0、GPL-2.0、BSD-3-Clause、Apache-2.0、MIT、0BSD）
· 校验和：

${ZIP_SHA}  $(basename "$ZIP")
${SB_SHA}  bin/sing-box
${DM_SHA}  bin/dnsmasq
BLURB
exit 0
