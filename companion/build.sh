#!/data/data/com.termux/files/usr/bin/bash
# 构建 AutoHotspot.apk（桌面图标组件）
# 依赖：aapt2、d8、apksigner、openjdk（pkg install aapt2 d8 apksigner openjdk-17）
set -e
cd "$(dirname "$0")"

SDK="${ANDROID_JAR:-../android.jar}"
[ -f "$SDK" ] || { echo "缺少 android.jar（用 ANDROID_JAR=/path/to/android.jar 指定）"; exit 1; }
KS=keystore.jks
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -alias ah -keyalg RSA -keysize 2048 \
    -validity 36500 -storepass autohotspot -keypass autohotspot \
    -dname "CN=Auto Hotspot, OU=module, O=M, C=CN" >/dev/null 2>&1

OUT=build
rm -rf "$OUT"; mkdir -p "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "== 1/6 编译资源"
aapt2 compile --dir res -o "$OUT/res.zip"

echo "== 2/6 链接资源 + manifest"
aapt2 link -o "$OUT/base.apk" -I "$SDK" \
    --manifest AndroidManifest.xml --java "$OUT/gen" \
    --min-sdk-version 26 --target-sdk-version 33 \
    --version-code 1 --version-name 1.0 \
    "$OUT/res.zip"

echo "== 3/6 javac"
javac --release 8 -nowarn -encoding UTF-8 -cp "$SDK" -d "$OUT/classes" \
    $(find src "$OUT/gen" -name '*.java')

echo "== 4/6 d8"
d8 --release --min-api 26 --lib "$SDK" --output "$OUT/dex" \
    $(find "$OUT/classes" -name '*.class')

echo "== 5/6 打包"
cp -f "$OUT/base.apk" "$OUT/unsigned.apk"
(cd "$OUT" && zip -q -j unsigned.apk dex/classes.dex >/dev/null && mv -f unsigned.apk unsigned2.apk 2>/dev/null || true)
# 上一步 zip 会把路径写成 dex/classes.dex，这里重来一遍，确保是根目录下的 classes.dex
cp -f "$OUT/base.apk" "$OUT/unsigned.apk"
(cd "$OUT" && cp dex/classes.dex . && zip -q unsigned.apk classes.dex)

echo "== 6/6 签名"
apksigner sign --ks "$KS" --ks-key-alias ah \
    --ks-pass pass:autohotspot --key-pass pass:autohotspot \
    --v1-signing-enabled true --v2-signing-enabled true \
    --out AutoHotspot.apk "$OUT/unsigned.apk"

apksigner verify --print-certs AutoHotspot.apk | head -3
echo "== 完成: $(ls -l AutoHotspot.apk | awk '{print $5}') bytes"
