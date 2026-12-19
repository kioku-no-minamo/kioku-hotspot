#!/system/bin/sh
# tests/test_manifest.sh —— tools/manifest.sh 离线测试（临时目录，不碰真实模块/状态）
# 覆盖：manifest 生成/校验、external+legacy witness 优先级与升级/镜像规则、
#       customize.sh 安装期双 witness 更新与 service.d 守卫安装（沙箱 env 覆盖）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
# 先记下调用本测试的 sh：本地 MSYS 的 PATH 补上 Git usr/bin 后，裸 `sh` 会换成
# 另一个 MSYS sh（在 DSH 的 shell 下它会拿不到刚 export 的变量）。用它启动被测脚本。
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
TOOLBIN=""

# 本地 Windows/MSYS 直接跑本文件时可能没有 coreutils（或 sort/find 命中 Windows 自带版）。
# 只做一个装缺失工具的临时目录，不把整个 Git/usr/bin 放前面：那会把 sed 也换掉，
# 在 DSH 的 shell 下 state.sh 的转义会因参数传递差异失败。
_ah_toolbin() {
  local __g __n __p __need="" __tb
  __g="/c/Program Files/Git/usr/bin"
  [ -d "$__g" ] || return 0
  for __n in sha256sum md5sum sleep sort find unzip; do
    __p=$(command -v "$__n" 2>/dev/null) || __p=""
    case "$__p" in
      ""|/c/[Ww]indows/*) __need="$__need $__n" ;;
    esac
  done
  [ -n "$__need" ] || return 0
  __tb="${TMPDIR:-/tmp}/ah_toolbin.$$"
  mkdir -p "$__tb" || return 0
  for __n in $__need; do
    if [ -x "$__g/$__n" ]; then
      ln -s "$__g/$__n" "$__tb/$__n" 2>/dev/null || cp "$__g/$__n" "$__tb/$__n" 2>/dev/null
    elif [ -x "$__g/$__n.exe" ]; then
      ln -s "$__g/$__n.exe" "$__tb/$__n" 2>/dev/null || cp "$__g/$__n.exe" "$__tb/$__n" 2>/dev/null
    fi
  done
  PATH="$__tb:$PATH"; export PATH
  TOOLBIN="$__tb"
}
_ah_toolbin

. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_manifest.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"; [ -n "$TOOLBIN" ] && rm -rf "$TOOLBIN"' EXIT INT TERM

export AH_STATE_DIR="$WORK/state"
# 外部 witness 默认在 /data/adb；测试用 AH_MANIFEST_WITNESS 指到临时目录（$WORK/adb 先不建，
# 顺带验证 bootstrap 会自己 mkdir -p 父目录）。1.94：基线标记与 alert 也都指到临时目录。
export AH_MANIFEST_WITNESS="$WORK/adb/auto_hotspot.manifest.expected"
export AH_MANIFEST_BASELINE="$WORK/adb/auto_hotspot.manifest.baseline"
export AH_GUARD_ALERT="$WORK/alert/auto_hotspot.integrity.alert"
M="$WORK/mod"
mkdir -p "$M/tools" "$M/conf/schema" "$M/conf/service.d" "$M/webroot" "$M/docs" "$M/backups"
export STATE_SCHEMA_DIR="$M/conf/schema"
cp "$ROOT/tools/manifest.sh" "$M/tools/manifest.sh" || { echo "!! 缺 tools/manifest.sh"; exit 1; }
cp "$ROOT/tools/state.sh" "$M/tools/state.sh" || { echo "!! 缺 tools/state.sh"; exit 1; }
cp "$ROOT/conf/schema/integrity.schema" "$M/conf/schema/integrity.schema" || { echo "!! 缺 integrity.schema"; exit 1; }
cp "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh" "$M/conf/service.d/99-auto-hotspot-integrity.sh" || {
  echo "!! 缺 conf/service.d/99-auto-hotspot-integrity.sh"; exit 1; }
cp "$ROOT/module.prop" "$M/module.prop"
printf '<html>ok</html>\n' > "$M/webroot/index.html"
printf '# doc\n' > "$M/docs/readme.md"
printf 'TOKEN="private"\n' > "$M/config.conf"
printf 'old config\n' > "$M/config.conf.bak.1218130203"
printf 'aa:bb\n' > "$M/clients.allow"
printf 'tcp:1>2.2.2.2:2\n' > "$M/portfwd.conf"
printf 'x\n' > "$M/rules.tsv"
printf 'demo\n' > "$M/demo.conf"
printf 'old backup\n' > "$M/backups/old.tar.gz"

export BUILD_ID="76-test-0001"
"$SELF_SH" "$M/tools/manifest.sh" generate "$M" > "$WORK/gen.out" 2>&1
t_zero $? "generate 成功"
t_file "$M/manifest.sha256" "生成 manifest.sha256"
t_file "$M/manifest.id" "生成 manifest.id"
t_contains "buildId=76-test-0001" "$(cat "$M/module.prop")" "module.prop 写入 buildId"
t_eq "$(grep -c '^buildId=' "$M/module.prop")" "1" "module.prop 只有一个 buildId 行（替换 dev 占位）"
t_eq "$(cat "$M/manifest.id")" "76-test-0001" "manifest.id 是 buildId"

MS=$(cat "$M/manifest.sha256")
t_contains "  module.prop" "$MS" "manifest 覆盖 module.prop"
t_contains "  tools/state.sh" "$MS" "manifest 覆盖 tools/state.sh"
t_contains "  tools/manifest.sh" "$MS" "manifest 覆盖 tools/manifest.sh"
t_contains "  webroot/index.html" "$MS" "manifest 覆盖 webroot"
t_contains "  docs/readme.md" "$MS" "manifest 覆盖 docs（随包发布）"
t_contains "  conf/schema/integrity.schema" "$MS" "manifest 覆盖 schema"
t_contains "  conf/service.d/99-auto-hotspot-integrity.sh" "$MS" "manifest 覆盖 service.d 守卫模板（随 conf/ 打包）"
for _x in config.conf config.conf.bak.1218130203 clients.allow portfwd.conf rules.tsv demo.conf manifest.sha256 manifest.id backups/old.tar.gz; do
  t_not_contains "  $_x" "$MS" "manifest 不含 $_x"
done
MP=$(sed 's/^[0-9a-f]*  //' "$M/manifest.sha256")
t_eq "$(printf '%s\n' "$MP" | LC_ALL=C sort)" "$MP" "manifest 按路径 LC_ALL=C 排序"
t_eq "$(awk '{ if (length($1) != 64 || substr($0, 65, 2) != "  ") n++ } END { print n + 0 }' "$M/manifest.sha256")" "0" "manifest 行格式：<64hex>␠␠<path>"

# 读取 integrity.json 用仓库里的 state.sh（tests 只读它）
. "$ROOT/tools/state.sh"

EXT="$AH_MANIFEST_WITNESS"
LEG="$AH_STATE_DIR/manifest.expected"
BASE="$AH_MANIFEST_BASELINE"
SBASE="$AH_STATE_DIR/manifest.baseline"
ALERT="$AH_GUARD_ALERT"
HERE=$(sha256sum "$M/manifest.sha256" | awk '{print $1}')
DIG="$HERE"

# ---- 1.94：未建立基线/无 witness 的 verify 不再 TOFU：fail-closed（witness_missing + alert）----
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "无 witness/无 marker 的 verify 失败（不再静默 TOFU）"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "无基线 verify 输出 reason=witness_missing"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "fail-closed 写 integrity.json ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "" "fail-closed 时 expected 为空"
if [ ! -e "$EXT" ] && [ ! -e "$LEG" ]; then t_ok "fail-closed 不自动创建 witness"; else t_bad "fail-closed 不应创建 witness"; fi
t_file "$ALERT" "witness_missing 追加 alert"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "alert 标明 witness_missing"
t_contains "baseline=0" "$(cat "$ALERT")" "未建基线时 alert baseline=0"

# ---- 显式 bootstrap：自检通过才写双 witness + 双 marker（首次部署/恢复入口）----
"$SELF_SH" "$M/tools/manifest.sh" bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "bootstrap 建立初始基线成功"
t_contains "manifest bootstrap: ok=1" "$(cat "$WORK/b.out")" "bootstrap 输出 ok=1"
t_file "$EXT" "bootstrap 创建外部 witness（自动建父目录）"
t_eq "$(cat "$EXT")" "$DIG" "外部 witness 内容 = manifest 摘要"
t_file "$LEG" "bootstrap 创建 legacy witness"
t_eq "$(cat "$LEG")" "$DIG" "legacy witness 内容 = manifest 摘要"
t_file "$BASE" "bootstrap 写 external 基线标记"
t_file "$SBASE" "bootstrap 写 state 镜像基线标记"
t_contains "baseline=1" "$(cat "$BASE")" "基线标记内容 baseline=1"
t_contains "buildId=76-test-0001" "$(cat "$BASE")" "基线标记内容带 buildId"

# ---- 首次 verify：ok ----
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "初始 verify 通过"
t_file "$AH_STATE_DIR/integrity.json" "verify 写 integrity.json"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "1" "integrity.json ok=1"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "初始 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "初始 changed=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" extra)" "0" "初始 extra=0"
DIG=$(state_get "$AH_STATE_DIR/integrity.json" actual)
t_eq "$DIG" "$HERE" "actual 是 manifest.sha256 自身的 sha256"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "首次校验后 expected=actual"
t_eq "$(state_valid integrity >/dev/null 2>&1; echo $?)" "0" "integrity.json 仍符合 integrity.schema（schema 未加字段）"
t_contains "AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected" \
  "$(cat "$ROOT/tools/manifest.sh")" "manifest.sh 外部 witness 默认路径在 /data/adb"
t_contains "AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline" \
  "$(cat "$ROOT/tools/manifest.sh")" "manifest.sh 基线标记默认路径在 /data/adb"

ST=$("$SELF_SH" "$M/tools/manifest.sh" status 2>&1)
t_zero $? "status 退出 0"
t_contains "ok=1" "$ST" "status 输出 integrity 摘要"

# ---- 可变/私有文件变化、新增备份：不算进 manifest，也不影响 ok / extra ----
printf 'TOKEN="changed"\n' >> "$M/config.conf"
printf 'aa:cc\n' >> "$M/clients.allow"
printf 'new\n' > "$M/backups/new.bin"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "改动/新增可变文件后 verify 仍通过"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "可变文件改动不计 missing"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "可变文件改动不计 changed"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" extra)" "0" "可变文件/备份不计 extra"

# 未列入 manifest 的额外文件只是信息性 extra，不影响 ok
printf 'unexpected\n' > "$M/extra.txt"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "额外文件不使 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" extra)" "1" "未列出的额外文件计入 extra"
rm -f "$M/extra.txt"

# ---- 篡改已覆盖文件 ----
cp "$M/webroot/index.html" "$WORK/index.orig"
printf 'tampered\n' >> "$M/webroot/index.html"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "篡改文件后 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "篡改后 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "1" "篡改后 changed=1"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "篡改后 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "篡改时 expected 仍为 witness"
cp "$WORK/index.orig" "$M/webroot/index.html"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复篡改文件后 verify 通过"

# ---- 删除已覆盖文件 ----
mv "$M/docs/readme.md" "$WORK/readme.bak"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "删除文件后 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "删文件后 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "1" "删除文件计入 missing=1"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "删除文件不计 changed"
mv "$WORK/readme.bak" "$M/docs/readme.md"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复删除文件后 verify 通过"

# ---- manifest 缺失（旧 build 没有 manifest）：ok=0 且 changed 记哨兵 1 ----
mv "$M/manifest.sha256" "$WORK/manifest.bak"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "manifest 缺失时 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "manifest 缺失时 ok=0"
t_ne "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "manifest 缺失时 changed 非 0"
t_file "$LEG" "manifest 缺失不清 legacy witness"
t_file "$EXT" "manifest 缺失不清外部 witness"
mv "$WORK/manifest.bak" "$M/manifest.sha256"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复 manifest 后 verify 通过"

# ---- 只有 external witness：通过，并补写 legacy 镜像 ----
rm -f "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "仅 external witness 时 verify 通过"
t_file "$LEG" "external 命中且 legacy 缺失时补写 legacy 镜像"
t_eq "$(cat "$LEG")" "$DIG" "补写的 legacy 镜像 = external 摘要"
t_eq "$(cat "$EXT")" "$DIG" "external witness 保持不变"

# ---- 只有 legacy witness（升级路径）：通过，并补写 external ----
rm -f "$EXT"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "仅 legacy witness（升级路径）时 verify 通过"
t_file "$EXT" "legacy 通过后补写 external witness"
t_eq "$(cat "$EXT")" "$DIG" "补写的 external = manifest 摘要"
t_eq "$(cat "$LEG")" "$DIG" "legacy witness 保持不变"

# ---- external 优先：external 不符时即便 legacy 正确也失败，且两份都不覆盖 ----
printf '0000deadbeef\n' > "$EXT"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "external 不符时 verify 失败（external 优先于 legacy）"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "external 不符时 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "0000deadbeef" "external 不符时 expected=external"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" actual)" "$DIG" "external 不符时 actual=当前 manifest 摘要"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "external 不符时 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "external 不符时 changed=0"
t_eq "$(cat "$EXT")" "0000deadbeef" "external 不符不覆盖 external"
t_eq "$(cat "$LEG")" "$DIG" "external 不符不覆盖 legacy（也不回退 legacy）"
t_contains "witness_mismatch" "$(cat "$WORK/v.out")" "输出标明 witness_mismatch"
printf '%s\n' "$DIG" > "$EXT"

# ---- 两份都不符：失败，witness_mismatch，两份都不覆盖 ----
printf '1111badbadbad\n' > "$EXT"
printf '2222badbadbad\n' > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "两份 witness 都不符时 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "两份不符时 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "1111badbadbad" "两份不符时 expected 取 external"
t_eq "$(cat "$EXT")" "1111badbadbad" "两份不符不覆盖 external"
t_eq "$(cat "$LEG")" "2222badbadbad" "两份不符不覆盖 legacy"
t_contains "witness_mismatch" "$(cat "$WORK/v.out")" "两份不符输出 witness_mismatch"
printf '%s\n' "$DIG" > "$EXT"
printf '%s\n' "$DIG" > "$LEG"

# ---- external 正确、legacy 不符：external 优先 → 通过，不覆盖已有 legacy ----
printf '3333badbadbad\n' > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "external 正确而 legacy 不符时 verify 通过（external 优先）"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "1" "external 优先时 ok=1"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "external 优先时 expected=external"
t_eq "$(cat "$LEG")" "3333badbadbad" "external 命中而 legacy 存在旧值时不覆盖 legacy"
printf '%s\n' "$DIG" > "$LEG"

# ---- 仅 legacy 且不符：失败，且绝不把当前 manifest 写成 external 基线 ----
rm -f "$EXT"
printf '4444badbadbad\n' > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "仅 legacy 且不符时 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "仅 legacy 不符时 ok=0"
t_contains "witness_mismatch" "$(cat "$WORK/v.out")" "仅 legacy 不符输出 witness_mismatch"
if [ ! -e "$EXT" ]; then t_ok "仅 legacy 不符时不创建 external（不把回滚版写成基线）"; else t_bad "仅 legacy 不符时不应创建 external"; fi
t_eq "$(cat "$LEG")" "4444badbadbad" "仅 legacy 不符不覆盖 legacy"
printf '%s\n' "$DIG" > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复 legacy 后 verify 通过并用升级路径补写 external"
t_eq "$(cat "$EXT")" "$DIG" "恢复后 external 已补写为当前摘要"

# ---- 模拟整目录被换成另一个自洽的 build：文件全匹配新 manifest，但 witness 还是旧的 ----
printf 'another build\n' > "$M/webroot/index.html"
"$SELF_SH" "$M/tools/manifest.sh" generate "$M" > /dev/null 2>&1
t_zero $? "为另一版重新 generate"
NEWDIG=$(sha256sum "$M/manifest.sha256" | awk '{print $1}')
t_ne "$NEWDIG" "$DIG" "另一版 manifest 摘要不同"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "文件匹配自己的 manifest 但 witness 不符时 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "换版后 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "换版后 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "换版后 changed=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "换版后 expected=旧 external witness"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" actual)" "$NEWDIG" "换版后 actual=新 manifest 摘要"
t_eq "$(cat "$EXT")" "$DIG" "换版失败不更新 external witness（只有安装可更新基线）"
t_eq "$(cat "$LEG")" "$DIG" "换版失败不更新 legacy witness（只有安装可更新基线）"
t_contains "witness_mismatch" "$(cat "$WORK/v.out")" "换版失败输出 witness_mismatch"

# 安装新包时 customize.sh 会更新 witness；这里模拟两份都更新后应通过
printf '%s\n' "$NEWDIG" > "$EXT"
printf '%s\n' "$NEWDIG" > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "witness 更新到新 build 后 verify 通过"

# external 已更新为新版、legacy 还是旧版：external 优先 → 通过（legacy 不覆盖）
printf '%s\n' "$DIG" > "$LEG"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "external 为新版、legacy 为旧版时以 external 为准通过"
t_eq "$(cat "$LEG")" "$DIG" "external 为新版时不覆盖 legacy 旧值"
printf '%s\n' "$NEWDIG" > "$LEG"

# ---- 双 witness 被删（已建基线）：不再静默 TOFU；verify fail-closed（witness_missing + alert）----
rm -f "$EXT" "$LEG" "$ALERT"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "双 witness 缺失时 verify 失败（不再静默重建基线）"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "witness 缺失后 integrity ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "" "witness 缺失时 expected 为空"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" actual)" "$NEWDIG" "witness 缺失时 actual=当前 manifest 摘要"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "输出标明 reason=witness_missing"
if [ ! -e "$EXT" ] && [ ! -e "$LEG" ]; then t_ok "verify 不自动重建 witness"; else t_bad "verify 不应自动重建 witness"; fi
t_file "$BASE" "witness 缺失时 external 基线标记保留"
t_file "$SBASE" "witness 缺失时 state 基线标记保留"
t_file "$ALERT" "witness 缺失追加 alert"
t_eq "$(wc -l < "$ALERT" | tr -d ' ')" "1" "witness 缺失写 1 行 alert"
ALINE=$(cat "$ALERT")
t_contains "reason=witness_missing" "$ALINE" "alert 标明 witness_missing"
t_contains "witness=none" "$ALINE" "alert 标明 witness=none"
t_contains "baseline=1" "$ALINE" "alert 带 baseline=1"

# ---- 标记也全部丢失 + 双 witness 缺失：仍 fail-closed（不会把当前树当首装）----
rm -f "$BASE" "$SBASE"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "marker + witness 全缺时 verify 仍失败（不 TOFU）"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "全缺时仍 reason=witness_missing"
if [ ! -e "$EXT" ] && [ ! -e "$LEG" ]; then t_ok "全缺时不自动创建 witness"; else t_bad "全缺时不应自动创建 witness"; fi
t_eq "$(wc -l < "$ALERT" | tr -d ' ')" "2" "第二次 fail-closed 追加第 2 行 alert"
t_contains "baseline=0" "$(tail -n 1 "$ALERT")" "第二次 alert 带 baseline=0"

# ---- 显式 bootstrap 恢复基线：写回双 witness + 双 marker，随后 verify 通过 ----
"$SELF_SH" "$M/tools/manifest.sh" bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "bootstrap 恢复基线成功"
t_contains "manifest bootstrap: ok=1" "$(cat "$WORK/b.out")" "bootstrap 恢复输出 ok=1"
t_eq "$(cat "$EXT")" "$NEWDIG" "bootstrap 恢复 external witness=当前摘要"
t_eq "$(cat "$LEG")" "$NEWDIG" "bootstrap 恢复 legacy witness=当前摘要"
t_file "$BASE" "bootstrap 恢复 external marker"
t_file "$SBASE" "bootstrap 恢复 state marker"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "1" "bootstrap 后 integrity ok=1"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "bootstrap 后 verify 通过"
t_eq "$(wc -l < "$ALERT" | tr -d ' ')" "2" "bootstrap/成功后不新增 alert（历史 2 行保留）"

# ---- 两份 witness 都写不进去：bootstrap fail closed（witness_write_failed），不破坏已有 witness ----
# 用一个 sh -c 包装：先按 $$ 把两份 witness 的原子写临时路径（*.$$）预建成目录（写不进去），
# 再 exec 同一个 PID 跑 manifest.sh bootstrap，这样真正的“两份都写失败”路径才会命中。
BLK="$WORK/blkin"
mkdir -p "$BLK"
BLK_OUT=$( "$SELF_SH" -c '
p=$$
mkdir -p "$1/state" "$1/ext"
mkdir -p "$1/state/manifest.expected.$p" "$1/ext/manifest.expected.$p"
AH_STATE_DIR="$1/state" AH_MANIFEST_WITNESS="$1/ext/manifest.expected" \
AH_MANIFEST_BASELINE="$1/baseline" AH_GUARD_ALERT="$1/alert" \
exec "$2" "$3" bootstrap --root "$4"
' ahblk "$BLK" "$SELF_SH" "$M/tools/manifest.sh" "$M" 2>&1 )
t_nonzero $? "bootstrap 两份 witness 都写失败时失败（fail closed）"
t_contains "witness_write_failed" "$BLK_OUT" "输出标明 witness_write_failed"
t_eq "$(cat "$EXT")" "$NEWDIG" "witness 写失败不破坏已有 external witness"
t_eq "$(cat "$LEG")" "$NEWDIG" "witness 写失败不破坏已有 legacy witness"
t_file "$BASE" "witness 写失败不破坏已有 external marker"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复环境后 verify 仍通过"

# ============================================================================
# customize.sh 安装期（沙箱）：external + legacy 同时更新、service.d 守卫安装。
# 用独立暂存目录 + AH_* env 覆盖（AH_STATE_DIR/AH_MANIFEST_WITNESS/AH_SERVICE_D/AH_TBAK），
# 不碰真实 /data/adb、/data/local/tmp；暂存区没有 companion APK → 走 early-exit 路径。
# ============================================================================
INS="$WORK/install"
mkdir -p "$INS/mod/tools" "$INS/mod/conf/schema" "$INS/mod/conf/service.d" \
         "$INS/mod/webroot" "$INS/adb/service.d" "$INS/state" "$INS/backup"
cp "$ROOT/customize.sh" "$INS/mod/customize.sh"
cp "$ROOT/tools/manifest.sh" "$INS/mod/tools/manifest.sh"
cp "$ROOT/tools/state.sh" "$INS/mod/tools/state.sh"
cp "$ROOT/conf/schema/integrity.schema" "$INS/mod/conf/schema/integrity.schema"
cp "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh" "$INS/mod/conf/service.d/99-auto-hotspot-integrity.sh"
cp "$ROOT/config.conf.example" "$INS/mod/config.conf.example"
cp "$ROOT/module.prop" "$INS/mod/module.prop"
printf '<html>install-1</html>\n' > "$INS/mod/webroot/index.html"

INS_EXT="$INS/adb/auto_hotspot.manifest.expected"
INS_LEG="$INS/state/manifest.expected"
INS_BASE="$INS/adb/auto_hotspot.manifest.baseline"
INS_SBASE="$INS/state/manifest.baseline"
INS_ALERT="$INS/alert/auto_hotspot.integrity.alert"
INS_GUARD="$INS/adb/service.d/99-auto-hotspot-integrity.sh"

_ins_generate() {
  BUILD_ID="$1" "$SELF_SH" "$INS/mod/tools/manifest.sh" generate "$INS/mod" >/dev/null 2>&1
}
_ins_run() {
  ( cd "$INS/mod" && MODID="ah_witness_test_$$" \
      AH_STATE_DIR="$INS/state" AH_MANIFEST_WITNESS="$INS_EXT" \
      AH_MANIFEST_BASELINE="$INS_BASE" AH_GUARD_ALERT="$INS_ALERT" \
      AH_SERVICE_D="$INS/adb/service.d" AH_TBAK="$INS/backup" \
      STATE_SCHEMA_DIR="$INS/mod/conf/schema" \
      "$SELF_SH" "$INS/mod/customize.sh" 2>&1 )
}

_ins_generate "76-install-0001"
t_zero $? "安装暂存区 manifest generate 成功"
INS_DIG1=$(sha256sum "$INS/mod/manifest.sha256" | awk '{print $1}')

OUT=$(_ins_run); rc=$?
t_zero "$rc" "customize.sh（无 APK early-exit 路径）退出 0"
t_eq "$(cat "$INS_EXT" 2>/dev/null)" "$INS_DIG1" "安装写入 external witness"
t_eq "$(cat "$INS_LEG" 2>/dev/null)" "$INS_DIG1" "安装同时写 legacy witness"
t_file "$INS_BASE" "首次安装写 external 基线标记"
t_file "$INS_SBASE" "首次安装写 state 镜像基线标记"
t_contains "baseline=1 buildId=76-install-0001" "$(cat "$INS_BASE" 2>/dev/null)" "基线标记带 install-1 buildId"
t_contains "已记录发布指纹" "$OUT" "安装输出记录发布指纹"
t_contains "manifest 校验通过" "$OUT" "安装期 verify 通过"
t_file "$INS_GUARD" "安装把守卫装到 service.d"
t_eq "$(cat "$INS_GUARD" 2>/dev/null)" "$(cat "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh")" "安装的守卫内容 = 模板"
t_eq "$([ -x "$INS_GUARD" ] && echo yes || echo no)" "yes" "安装的守卫可执行（chmod 755）"
t_contains "已安装独立完整性守卫" "$OUT" "安装输出提示已安装守卫"
t_contains "未找到 companion/AutoHotspot.apk" "$OUT" "无 APK 时走 early-exit（发生在 witness/守卫之后）"

# ---- 第二次安装（新 build）：两份 witness 都更新到新摘要，守卫仍在 ----
printf '<html>install-2</html>\n' > "$INS/mod/webroot/index.html"
_ins_generate "76-install-0002"
t_zero $? "第二次安装暂存区 manifest generate 成功"
INS_DIG2=$(sha256sum "$INS/mod/manifest.sha256" | awk '{print $1}')
t_ne "$INS_DIG2" "$INS_DIG1" "第二次安装摘要不同"
OUT=$(_ins_run); rc=$?
t_zero "$rc" "第二次 customize.sh 退出 0"
t_eq "$(cat "$INS_EXT" 2>/dev/null)" "$INS_DIG2" "重装更新 external witness"
t_eq "$(cat "$INS_LEG" 2>/dev/null)" "$INS_DIG2" "重装更新 legacy witness"
t_contains "baseline=1 buildId=76-install-0002" "$(cat "$INS_BASE" 2>/dev/null)" "重装更新基线标记到新 buildId"
t_contains "baseline=1 buildId=76-install-0002" "$(cat "$INS_SBASE" 2>/dev/null)" "重装更新 state 镜像基线标记"
t_file "$INS_GUARD" "重装后 service.d 守卫仍在"
( cd "$INS/mod" && AH_STATE_DIR="$INS/state" AH_MANIFEST_WITNESS="$INS_EXT" \
    AH_MANIFEST_BASELINE="$INS_BASE" AH_GUARD_ALERT="$INS_ALERT" \
    STATE_SCHEMA_DIR="$INS/mod/conf/schema" "$SELF_SH" tools/manifest.sh verify --root "$INS/mod" >/dev/null 2>&1 )
t_zero $? "重装后按新基线 verify 通过"

# ---- external witness / service.d 写失败：只告警，不中止安装；legacy 仍更新 ----
printf '<html>install-3</html>\n' > "$INS/mod/webroot/index.html"
_ins_generate "76-install-0003"
INS_DIG3=$(sha256sum "$INS/mod/manifest.sha256" | awk '{print $1}')
: > "$INS/blocker"
OUT=$( cd "$INS/mod" && MODID="ah_witness_test_$$" \
    AH_STATE_DIR="$INS/state" AH_MANIFEST_WITNESS="$INS/blocker/ext.expected" \
    AH_MANIFEST_BASELINE="$INS_BASE" AH_GUARD_ALERT="$INS_ALERT" \
    AH_SERVICE_D="$INS/blocker/service.d" AH_TBAK="$INS/backup" \
    STATE_SCHEMA_DIR="$INS/mod/conf/schema" "$SELF_SH" "$INS/mod/customize.sh" 2>&1 ); rc=$?
t_zero "$rc" "external witness / 守卫写失败时 customize.sh 仍退出 0（不中止安装）"
t_contains "外部 witness 写入失败" "$OUT" "external witness 写失败有告警"
t_contains "安装 service.d 完整性守卫失败" "$OUT" "守卫安装失败有告警"
t_eq "$(cat "$INS_LEG" 2>/dev/null)" "$INS_DIG3" "external 写失败时 legacy 仍更新到新摘要"
t_contains "baseline=1 buildId=76-install-0003" "$(cat "$INS_BASE" 2>/dev/null)" "external 写失败但 legacy 成功仍更新基线标记"
t_contains "manifest 校验通过" "$OUT" "external 写失败时安装期 verify 仍通过（legacy 基线）"
t_eq "$(state_get "$INS/state/integrity.json" ok)" "1" "external 写失败时 integrity.json ok=1"
t_file "$INS_GUARD" "失败的重装不清掉之前装好的 service.d 守卫"

t_summary
