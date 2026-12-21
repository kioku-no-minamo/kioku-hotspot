#!/data/data/com.termux/files/usr/bin/bash
# 构建 AutoHotspot.apk（Kioku Hotspot 桌面图标组件；APK 文件名沿用历史名，应用名/包名见 AndroidManifest.xml）
# 依赖：aapt2、d8、apksigner、openjdk（pkg install aapt2 d8 apksigner openjdk-17）
set -e
cd "$(dirname "$0")"

SDK="${ANDROID_JAR:-../android.jar}"
[ -f "$SDK" ] || { echo "缺少 android.jar（用 ANDROID_JAR=/path/to/android.jar 指定）"; exit 1; }
KS=keystore.jks
# 口令一律不写进代码：用 KS_PASS 环境变量传入。
if [ -f "$KS" ]; then
    # 已有密钥库 —— 必须由调用者提供口令，否则签名出来的是另一个身份
    : "${KS_PASS:?keystore.jks 已存在，请用 KS_PASS=<口令> 指定（见 docs/05-build.md）}"
else
    # 首次生成 —— 没给口令就随机一个，并打印出来让你自己保存
    if [ -z "${KS_PASS:-}" ]; then
        KS_PASS="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-24)"
        echo "== 首次生成 keystore.jks，随机口令: $KS_PASS"
        echo "== 请立刻保存（重建同一签名时需要）:  export KS_PASS=$KS_PASS"
    fi
    keytool -genkeypair -keystore "$KS" -alias ah -keyalg RSA -keysize 2048 \
        -validity 36500 -storepass "$KS_PASS" -keypass "$KS_PASS" \
        -dname "CN=Kioku Hotspot, OU=module, O=M, C=CN" >/dev/null 2>&1
fi

OUT=build
rm -rf "$OUT"; mkdir -p "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "== 1/6 编译资源"
aapt2 compile --dir res -o "$OUT/res.zip"

echo "== 2/6 链接资源 + manifest"
aapt2 link -o "$OUT/base.apk" -I "$SDK" \
    --manifest AndroidManifest.xml --java "$OUT/gen" \
    --min-sdk-version 26 --target-sdk-version 33 \
    --version-code 2 --version-name 1.1 \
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
    --ks-pass "pass:$KS_PASS" --key-pass "pass:$KS_PASS" \
    --v1-signing-enabled true --v2-signing-enabled true \
    --out AutoHotspot.apk "$OUT/unsigned.apk"

apksigner verify --print-certs AutoHotspot.apk | head -3
echo "== 完成: $(ls -l AutoHotspot.apk | awk '{print $5}') bytes"
