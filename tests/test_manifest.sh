#!/system/bin/sh
# tests/test_manifest.sh —— tools/manifest.sh 离线测试（临时目录，不碰真实模块/状态）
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
M="$WORK/mod"
mkdir -p "$M/tools" "$M/conf/schema" "$M/webroot" "$M/docs" "$M/backups"
export STATE_SCHEMA_DIR="$M/conf/schema"
cp "$ROOT/tools/manifest.sh" "$M/tools/manifest.sh" || { echo "!! 缺 tools/manifest.sh"; exit 1; }
cp "$ROOT/tools/state.sh" "$M/tools/state.sh" || { echo "!! 缺 tools/state.sh"; exit 1; }
cp "$ROOT/conf/schema/integrity.schema" "$M/conf/schema/integrity.schema" || { echo "!! 缺 integrity.schema"; exit 1; }
cp "$ROOT/module.prop" "$M/module.prop"
printf '<html>ok</html>\n' > "$M/webroot/index.html"
printf '# doc\n' > "$M/docs/readme.md"
printf 'TOKEN="private"\n' > "$M/config.conf"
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
for _x in config.conf clients.allow portfwd.conf rules.tsv demo.conf manifest.sha256 manifest.id backups/old.tar.gz; do
  t_not_contains "  $_x" "$MS" "manifest 不含 $_x"
done
MP=$(sed 's/^[0-9a-f]*  //' "$M/manifest.sha256")
t_eq "$(printf '%s\n' "$MP" | LC_ALL=C sort)" "$MP" "manifest 按路径 LC_ALL=C 排序"
t_eq "$(awk '{ if (length($1) != 64 || substr($0, 65, 2) != "  ") n++ } END { print n + 0 }' "$M/manifest.sha256")" "0" "manifest 行格式：<64hex>␠␠<path>"

# 读取 integrity.json 用仓库里的 state.sh（tests 只读它）
. "$ROOT/tools/state.sh"

# ---- 首次 verify：ok，创建 witness ----
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "初始 verify 通过"
t_file "$AH_STATE_DIR/integrity.json" "verify 写 integrity.json"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "1" "integrity.json ok=1"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "初始 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "初始 changed=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" extra)" "0" "初始 extra=0"
DIG=$(state_get "$AH_STATE_DIR/integrity.json" actual)
HERE=$(sha256sum "$M/manifest.sha256" | awk '{print $1}')
t_eq "$DIG" "$HERE" "actual 是 manifest.sha256 自身的 sha256"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "首次校验后 expected=actual"
t_file "$AH_STATE_DIR/manifest.expected" "首次校验创建 witness"
t_eq "$(cat "$AH_STATE_DIR/manifest.expected")" "$DIG" "witness 内容 = manifest 摘要"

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
t_file "$AH_STATE_DIR/manifest.expected" "manifest 缺失不清 witness"
mv "$WORK/manifest.bak" "$M/manifest.sha256"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复 manifest 后 verify 通过"

# ---- witness 被改成别的摘要：文件都匹配自己的 manifest，仍必须 ok=0 ----
printf '0000deadbeef\n' > "$AH_STATE_DIR/manifest.expected"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "witness 摘要不符时 verify 失败"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" ok)" "0" "witness 不符时 ok=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "0000deadbeef" "witness 不符时 expected=witness"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" actual)" "$DIG" "witness 不符时 actual=当前 manifest 摘要"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" missing)" "0" "witness 不符时 missing=0"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" changed)" "0" "witness 不符时 changed=0"
t_eq "$(cat "$AH_STATE_DIR/manifest.expected")" "0000deadbeef" "verify 失败不覆盖 witness"
t_contains "witness_mismatch" "$(cat "$WORK/v.out")" "输出标明 witness_mismatch"
printf '%s\n' "$DIG" > "$AH_STATE_DIR/manifest.expected"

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
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$DIG" "换版后 expected=旧 witness"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" actual)" "$NEWDIG" "换版后 actual=新 manifest 摘要"
t_eq "$(cat "$AH_STATE_DIR/manifest.expected")" "$DIG" "换版失败不更新 witness（只有安装可更新基线）"

# 安装新包时 customize.sh 会更新 witness；这里手动模拟后应通过
printf '%s\n' "$NEWDIG" > "$AH_STATE_DIR/manifest.expected"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "witness 更新到新 build 后 verify 通过"

# ---- 无 witness 的首次运行：只有本次通过才创建 ----
rm -f "$AH_STATE_DIR/manifest.expected"
"$SELF_SH" "$M/tools/manifest.sh" verify --root "$M" > /dev/null 2>&1
t_zero $? "无 witness 时 verify 通过"
t_eq "$(cat "$AH_STATE_DIR/manifest.expected")" "$NEWDIG" "无 witness 的首次成功校验创建 witness"
t_eq "$(state_get "$AH_STATE_DIR/integrity.json" expected)" "$NEWDIG" "创建后 integrity expected=actual"

t_summary
