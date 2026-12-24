#!/system/bin/sh
# tools/package.sh —— 打成可直接刷入的模块 zip（开发侧工具，在 Termux 仓库里跑）
#
# 为什么需要它：手工 zip 整个目录很容易把不该进包的东西一起带走 ——
# config.conf（精确坐标 + 热点密码）、clients.allow（白名单）、
# companion/keystore.jks（签名私钥）。历史上就发生过 keystore.jks
# 被整目录拷进 /data/adb/modules/auto_hotspot/ 的情况：模块目录是所有
# root 脚本的兵家必争之地，私钥躺在那儿毫无必要。
#
# 所以这里走**白名单**：只收集下面 FILES / DIRS 列出的运行时文件，
# 打包前再扫一遍暂存区，发现敏感文件就直接失败，绝不产出带密钥的包。
#
# 用法：sh tools/package.sh [输出路径]
#   默认 <仓库根>/auto_hotspot.zip（已被 .gitignore 忽略）
#
# 依赖：zip（Termux: pkg install zip）；unzip 仅用于最后打印统计
set -u

ROOT=$(cd "${0%/*}/.." && pwd)
OUT=${1:-$ROOT/auto_hotspot.zip}

ID=$(sed -n 's/^id=//p' "$ROOT/module.prop" 2>/dev/null | head -1)
VER=$(sed -n 's/^version=//p' "$ROOT/module.prop" 2>/dev/null | head -1)
[ -n "$ID" ] || { echo "!! 读不到 module.prop 的 id" >&2; exit 1; }

command -v zip >/dev/null 2>&1 || { echo "!! 需要 zip：pkg install zip" >&2; exit 1; }

STAGE=$(mktemp -d 2>/dev/null) || STAGE="${TMPDIR:-/data/local/tmp}/ah_pkg.$$"
mkdir -p "$STAGE" || { echo "!! 无法创建暂存目录" >&2; exit 1; }
trap 'rm -rf "$STAGE"' EXIT INT TERM

# ---- 运行时文件白名单 ----------------------------------------------------
# README 与 docs 一起装进去：模块目录里能直接翻文档（用户反馈过"没 readme"）
FILES="LICENSE module.prop post-fs-data.sh daemon.sh vpnshare.sh service.sh customize.sh uninstall.sh
config.conf.example portfwd.conf README.md README.zh.md README.ja.md README.es.md README.la.md
tunshare.sh THIRD-PARTY.md"
DIRS="tools webroot portal getloc getbeacon setsoftap tether docs bin conf LICENSES"

for f in $FILES; do
  [ -f "$ROOT/$f" ] || { echo "!! 缺少 $f" >&2; exit 1; }
  cp -f "$ROOT/$f" "$STAGE/$f" || exit 1
done
for d in $DIRS; do
  [ -d "$ROOT/$d" ] || { echo "!! 缺少目录 $d/" >&2; exit 1; }
  cp -R "$ROOT/$d" "$STAGE/$d" || exit 1
done

# ---- 外部二进制：必须在打包前就位（不入 git，靠 fetch 脚本下载）---------
if [ ! -x "$ROOT/bin/sing-box" ]; then
  echo "!! 缺少 bin/sing-box" >&2
  echo "   先执行：sh tools/fetch-singbox.sh   （约 29 MB 下载）" >&2
  exit 1
fi
# ---- companion：有 APK 就带上，没有就按 README 的约定跳过 ---------------
if [ -f "$ROOT/companion/AutoHotspot.apk" ]; then
  mkdir -p "$STAGE/companion"
  cp -f "$ROOT/companion/AutoHotspot.apk" "$STAGE/companion/" || exit 1
  echo "- 已包含 companion/AutoHotspot.apk"
else
  echo "! 没有 companion/AutoHotspot.apk —— 刷入后桌面图标会静默跳过"
  echo "  需要就先去编译：cd companion && ./build.sh（见 docs/05 §9）"
fi

# ---- 安全闸：宁可失败，也不产出带密钥/密码的包 -------------------------
BAD=$(find "$STAGE" \( -name 'config.conf' -o -name 'clients.allow' \
      -o -name '*.jks' -o -name '*.keystore' -o -name '.git' \) 2>/dev/null)
if [ -n "$BAD" ]; then
  echo "!! 暂存区里出现敏感文件，已中止打包：" >&2
  echo "$BAD" | sed 's/^/     /' >&2
  exit 1
fi

# ---- WebUI 必须是「源码 + 构建产物」都在的状态 -------------------------
[ -f "$STAGE/webroot/index.html" ] || { echo "!! webroot/index.html 缺失" >&2; exit 1; }
if [ ! -d "$STAGE/webroot/assets" ]; then
  echo "!! webroot/assets 缺失 —— 先 cd webui && npm run build:mod" >&2
  exit 1
fi
if ! grep -q 'assets/' "$STAGE/webroot/index.html" 2>/dev/null; then
  echo "! 警告：webroot/index.html 里没有 assets/ 引用，可能是旧的单文件版界面" >&2
fi

# ---- 发布指纹：buildId + manifest（只写暂存区；绝不改仓库的 module.prop）----
# manifest.sh generate 会：替换暂存区 module.prop 的 buildId=、写 manifest.id、
# 并给除可变/私有文件外的所有暂存文件生成 manifest.sha256（zip 根目录）。
[ -f "$ROOT/tools/manifest.sh" ] || { echo "!! 缺少 tools/manifest.sh" >&2; exit 1; }
sh "$ROOT/tools/manifest.sh" generate "$STAGE" || { echo "!! 生成 buildId/manifest 失败" >&2; exit 1; }
BUILD_ID=$(sed -n 's/^buildId=//p' "$STAGE/module.prop" 2>/dev/null | head -1)
[ -n "$BUILD_ID" ] || { echo "!! 暂存区 module.prop 没有 buildId" >&2; exit 1; }
if grep -Eq '  (config\.conf|clients\.allow|portfwd\.conf|rules\.tsv|demo\.conf|manifest\.sha256|manifest\.id)$' "$STAGE/manifest.sha256" 2>/dev/null; then
  echo "!! manifest.sha256 里混入了可变/私有/生成文件" >&2
  exit 1
fi

# ---- 打包 ---------------------------------------------------------------
rm -f "$OUT"
( cd "$STAGE" && zip -rq9 "$OUT" . ) || { echo "!! 打包失败" >&2; exit 1; }

COUNT=$(unzip -l "$OUT" 2>/dev/null | tail -1 | awk '{print $2}')
SIZE=$(wc -c < "$OUT" | tr -d ' ')
echo "- 完成：$OUT"
echo "- 模块：$ID  $VER"
echo "- 构建：buildId=$BUILD_ID  manifest.sha256（$(wc -l < "$STAGE/manifest.sha256" | tr -d ' ') 个文件）"
echo "- 内容：${COUNT:-?} 个文件，$SIZE 字节"
echo "- 已排除：config.conf / clients.allow / *.jks / *.keystore / src / webui / legacy / backups / dist"
echo "- 刷入：su -c '/data/adb/ksu/bin/ksud module install $OUT'"
echo "  （KernelSU Next 会先暂存到 modules_update，重启后才生效）"
exit 0
