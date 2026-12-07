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
for need in bin/sing-box tunshare.sh conf/singbox.json \
            LICENSES/GPL-3.0.txt LICENSES/sing-box.txt THIRD-PARTY.md; do
  echo "$LIST" | grep -qx "$need" || fail "zip 里缺少 $need"
done
for bad in config.conf clients.allow; do
  echo "$LIST" | grep -qx "$bad" && fail "zip 里混入了敏感文件：$bad"
done
echo "$LIST" | grep -qE '\.(jks|keystore)$' && fail "zip 里混入了签名密钥"

# ---- 4. 校验和 ----------------------------------------------------------
SB_SHA=$(h256 "$BIN")
ZIP_SHA=$(h256 "$ZIP")
{
  echo "# $(basename "$ZIP")   构建于 $(date '+%Y-%m-%d %H:%M:%S')"
  echo "# sing-box v${SB_VER} (linux-arm64-musl, 未修改) © nekohasekai, GPL-3.0-or-later"
  echo "$ZIP_SHA  $(basename "$ZIP")"
  echo "$SB_SHA  bin/sing-box"
} > "$DIST/SHA256SUMS"

echo
echo "=== 产物 ==="
ls -lh "$ZIP" "$DIST/SHA256SUMS" | sed 's/^/  /'
echo
echo "=== 发布说明可直接粘贴 ==="
cat <<BLURB
本 release 内含 sing-box v${SB_VER}（GPL-3.0-or-later，© nekohasekai），
为**未经修改**的官方 linux-arm64-musl 静态构建，仅以独立进程方式调用（聚合分发）。

· 源码：https://github.com/SagerNet/sing-box/tree/v${SB_VER}
· 源码归档：https://github.com/SagerNet/sing-box/archive/refs/tags/v${SB_VER}.tar.gz
· 许可证：LICENSES/GPL-3.0.txt、LICENSES/sing-box.txt
· 校验和：

${ZIP_SHA}  $(basename "$ZIP")
${SB_SHA}  bin/sing-box
BLURB
exit 0
