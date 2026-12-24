#!/system/bin/sh
# tests/test_license.sh —— 2.05 后续：自有代码 MIT + 第三方组件保留原许可证
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

echo "== 1. 仓库根 LICENSE：自有代码 MIT =="
LIC=$(cat "$ROOT/LICENSE" 2>/dev/null || true)
t_contains "MIT License" "$LIC" "根 LICENSE 为 MIT 文本"
t_contains "Copyright (c) 2026 kioku-no-minamo" "$LIC" "MIT 版权人/年份正确"
t_not_contains "GNU GENERAL PUBLIC LICENSE" "$LIC" "根 LICENSE 不再是 GPL 全文"
t_not_contains "GNU General Public License v3.0" "$LIC" "根 LICENSE 无旧 GPL 表述"

echo "== 2. 多语言 README 明确混合许可 =="
for _r in README.md README.zh.md README.ja.md; do
  _t=$(cat "$ROOT/$_r" 2>/dev/null || true)
  t_contains "MIT License" "$_t" "$_r：自有代码 MIT"
  t_contains "THIRD-PARTY.md" "$_t" "$_r：指向 THIRD-PARTY.md"
  t_contains "sing-box" "$_t" "$_r：说明第三方 sing-box 保留 GPL"
  t_contains "dnsmasq" "$_t" "$_r：说明第三方 dnsmasq 保留 GPL"
done
for _r in README.es.md README.la.md; do
  _t=$(cat "$ROOT/$_r" 2>/dev/null || true)
  t_contains "MIT" "$_t" "$_r：自有代码 MIT"
  t_contains "THIRD-PARTY.md" "$_t" "$_r：指向 THIRD-PARTY.md"
  t_contains "sing-box" "$_t" "$_r：说明第三方 sing-box 保留 GPL"
  t_contains "dnsmasq" "$_t" "$_r：说明第三方 dnsmasq 保留 GPL"
done

echo "== 3. THIRD-PARTY.md：第三方组件/前端运行时依赖一次补齐 =="
THIRD=$(cat "$ROOT/THIRD-PARTY.md" 2>/dev/null || true)
t_contains "MIT License" "$THIRD" "THIRD-PARTY 声明自有代码 MIT"
t_contains "GPL-3.0-or-later" "$THIRD" "sing-box 仍 GPL-3.0-or-later"
t_contains "GPL-2.0-or-later" "$THIRD" "dnsmasq 仍 GPL-2.0-or-later"
t_contains "不属于 MIT 授权范围" "$THIRD" "明确第三方不在 MIT 授权范围"
for _c in lit lit-element lit-html @lit/reactive-element @lit/context @lit-labs/ssr-dom-shim \
          @material/web @material-design-icons/svg qrcode-generator tslib @types/trusted-types; do
  t_contains "$_c" "$THIRD" "THIRD-PARTY 列出前端依赖 $_c"
done
for _v in "lit | 3.3.3" "lit-element | 4.2.2" "lit-html | 3.3.3" "@lit/reactive-element | 2.1.2" \
          "@lit/context | 1.1.6" "@lit-labs/ssr-dom-shim | 1.6.0" "@material/web | 2.5.0" \
          "@material-design-icons/svg | 0.14.15" "qrcode-generator | 2.0.4" "tslib | 2.9.1" \
          "@types/trusted-types | 2.0.7"; do
  t_contains "$_v" "$THIRD" "THIRD-PARTY 版本与 package-lock 一致：$_v"
done
t_contains "BSD-3-Clause" "$THIRD" "Lit 族为 BSD-3-Clause"
t_contains "Apache-2.0" "$THIRD" "Material 包为 Apache-2.0"
t_contains "0BSD" "$THIRD" "tslib 为 0BSD"

echo "== 4. 许可证全文随仓库保存（含 GPL 第三方与前端）=="
for _f in LICENSES/GPL-3.0.txt LICENSES/sing-box.txt LICENSES/dnsmasq-GPL-2.0.txt \
          LICENSES/lit-BSD-3-Clause.txt LICENSES/Apache-2.0.txt \
          LICENSES/qrcode-generator-MIT.txt LICENSES/tslib-0BSD.txt \
          LICENSES/trusted-types-MIT.txt; do
  t_file "$ROOT/$_f" "存在 $_f"
done
t_contains "GNU GENERAL PUBLIC LICENSE" "$(cat "$ROOT/LICENSES/GPL-3.0.txt" 2>/dev/null)" "sing-box 的 GPL-3.0 文本保留"
t_contains "Version 2, June 1991" "$(cat "$ROOT/LICENSES/dnsmasq-GPL-2.0.txt" 2>/dev/null)" "dnsmasq 的 GPL-2.0 文本保留"
t_contains "Apache License" "$(cat "$ROOT/LICENSES/Apache-2.0.txt" 2>/dev/null)" "Apache-2.0 全文"
t_contains "Copyright (c) 2021 Google LLC" "$(cat "$ROOT/LICENSES/lit-BSD-3-Clause.txt" 2>/dev/null)" "Lit BSD 文本含 2021 版权行"
t_contains "Copyright (c) 2017 Google LLC" "$(cat "$ROOT/LICENSES/lit-BSD-3-Clause.txt" 2>/dev/null)" "Lit BSD 文本含 2017 版权行"
t_contains "Kazuhiko Arase" "$(cat "$ROOT/LICENSES/qrcode-generator-MIT.txt" 2>/dev/null)" "qrcode MIT 版权"
t_contains "Microsoft Corporation" "$(cat "$ROOT/LICENSES/tslib-0BSD.txt" 2>/dev/null)" "tslib 0BSD 版权"
t_contains "Microsoft Corporation" "$(cat "$ROOT/LICENSES/trusted-types-MIT.txt" 2>/dev/null)" "trusted-types MIT 版权"

echo "== 5. 发布包白名单/发布校验包含 LICENSE 与新增第三方许可 =="
PACK=$(cat "$ROOT/tools/package.sh" 2>/dev/null || true)
REL=$(cat "$ROOT/tools/build-release.sh" 2>/dev/null || true)
t_contains 'FILES="LICENSE module.prop' "$PACK" "package.sh 的 FILES 纳入根 LICENSE"
t_contains "README.es.md README.la.md" "$PACK" "package.sh 纳入 Español / Latina README"
for _f in LICENSE LICENSES/lit-BSD-3-Clause.txt LICENSES/Apache-2.0.txt \
          LICENSES/qrcode-generator-MIT.txt LICENSES/tslib-0BSD.txt \
          LICENSES/trusted-types-MIT.txt THIRD-PARTY.md; do
  t_contains "$_f" "$REL" "build-release.sh 校验 $_f 在 zip 中"
done
t_contains "own code: MIT" "$REL" "build-release 校验和注释写入自有代码 MIT"
t_contains "THIRD-PARTY.md" "$REL" "build-release 发布说明指向 THIRD-PARTY"

t_summary
