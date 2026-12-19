#!/system/bin/sh
# tests/test_witness_hardening.sh —— 1.94 witness 加固验收（docs/53-witness-hardening.md）
# 覆盖：去静默 TOFU（双 witness 缺失 fail-closed + alert）、基线标记（external + state 镜像）、
#       首次/恢复 bootstrap（自检、拒绝、写失败）、标记丢失/升级/legacy-only 自愈、损坏/空 witness、
#       guard fail-closed 退出码、manifest.sh guard 一次性复核、manifest.sh watch 周期复核。
# 全部用临时目录 + AH_* env 覆盖，不碰真实 /data/adb、/data/local/tmp。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
TOOLBIN=""

# 与 test_manifest.sh 相同：本地 Windows/MSYS 只补缺失/不合适的 coreutils（CI/WSL 无影响）。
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

WORK="${TMPDIR:-/tmp}/ah_test_witness_hardening.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
WATCH_PID=""
trap '[ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null; rm -rf "$WORK"; [ -n "$TOOLBIN" ] && rm -rf "$TOOLBIN"' EXIT INT TERM

M="$WORK/mod"
mkdir -p "$M/tools" "$M/conf/schema" "$M/conf/service.d" "$M/webroot" "$M/docs"
export AH_STATE_DIR="$WORK/state"
export AH_MANIFEST_WITNESS="$WORK/adb/auto_hotspot.manifest.expected"
export AH_MANIFEST_BASELINE="$WORK/adb/auto_hotspot.manifest.baseline"
export AH_GUARD_ALERT="$WORK/alert/auto_hotspot.integrity.alert"
export AH_GUARD_MOD="$M"
export AH_GUARD_LEGACY="$AH_STATE_DIR/manifest.expected"
export STATE_SCHEMA_DIR="$M/conf/schema"

cp "$ROOT/tools/manifest.sh" "$M/tools/manifest.sh" || { echo "!! 缺 tools/manifest.sh"; exit 1; }
cp "$ROOT/tools/state.sh" "$M/tools/state.sh" || { echo "!! 缺 tools/state.sh"; exit 1; }
cp "$ROOT/conf/schema/integrity.schema" "$M/conf/schema/integrity.schema" || { echo "!! 缺 integrity.schema"; exit 1; }
cp "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh" "$M/conf/service.d/99-auto-hotspot-integrity.sh" || {
  echo "!! 缺 conf/service.d/99-auto-hotspot-integrity.sh"; exit 1; }
cp "$ROOT/module.prop" "$M/module.prop"
printf '<html>hardening</html>\n' > "$M/webroot/index.html"
printf '# doc\n' > "$M/docs/readme.md"

# 模拟“已安装到 /data/adb/service.d”的守卫副本（模板原样，755）。
GUARD_RUN="$WORK/installed/99-auto-hotspot-integrity.sh"
mkdir -p "$WORK/installed"
cp "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh" "$GUARD_RUN"
chmod 755 "$GUARD_RUN"

BUILD_ID="94-hardening-0001" "$SELF_SH" "$M/tools/manifest.sh" generate "$M" > "$WORK/gen.out" 2>&1
t_zero $? "generate 成功"
DIG=$(sha256sum "$M/manifest.sha256" | awk '{print $1}')
t_eq "${#DIG}" "64" "构造 64 位 sha256 作为基线摘要"

. "$ROOT/tools/state.sh"
EXT="$AH_MANIFEST_WITNESS"
LEG="$AH_STATE_DIR/manifest.expected"
BASE="$AH_MANIFEST_BASELINE"
SBASE="$AH_STATE_DIR/manifest.baseline"
ALERT="$AH_GUARD_ALERT"

mf() { "$SELF_SH" "$M/tools/manifest.sh" "$@"; }
iget() { state_get "$AH_STATE_DIR/integrity.json" "$1" 2>/dev/null; }
_alert_lines() {
  if [ -f "$ALERT" ]; then wc -l < "$ALERT" | tr -d ' '; else echo 0; fi
}
_reset_alert() { rm -f "$ALERT"; }
_run_guard() {
  "$SELF_SH" "$GUARD_RUN" > "$WORK/g.out" 2>&1
  G_RC=$?
}
_witness_gone() { [ ! -e "$EXT" ] && [ ! -e "$LEG" ]; }
_markers_gone() { [ ! -e "$BASE" ] && [ ! -e "$SBASE" ]; }

# ============================================================================
# 1) 无 marker/无 witness：verify 不再静默 TOFU（fail-closed）+ alert
# ============================================================================
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "无基线 verify 失败（不再自动建基线）"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "输出 reason=witness_missing"
t_eq "$(iget ok)" "0" "fail-closed 写 integrity ok=0"
t_eq "$(iget expected)" "" "fail-closed expected 为空"
t_eq "$(iget actual)" "$DIG" "fail-closed actual=当前 manifest 摘要"
if _witness_gone; then t_ok "fail-closed 不创建任何 witness"; else t_bad "fail-closed 不应创建 witness"; fi
t_file "$ALERT" "fail-closed 追加 alert"
t_eq "$(_alert_lines)" "1" "写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "alert 带 reason=witness_missing"
t_contains "witness=none" "$(cat "$ALERT")" "alert 带 witness=none"
t_contains "baseline=0" "$(cat "$ALERT")" "alert 带 baseline=0"

# ============================================================================
# 2) 显式 bootstrap 建立基线：双 witness + 双 marker；之后 verify 正常
# ============================================================================
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "bootstrap 建立初始基线成功"
t_contains "manifest bootstrap: ok=1" "$(cat "$WORK/b.out")" "bootstrap 输出 manifest bootstrap: ok=1"
t_eq "$(cat "$EXT")" "$DIG" "bootstrap 写 external witness=当前摘要"
t_eq "$(cat "$LEG")" "$DIG" "bootstrap 写 legacy witness=当前摘要"
t_file "$BASE" "bootstrap 写 external 基线标记"
t_file "$SBASE" "bootstrap 写 state 镜像基线标记"
t_contains "baseline=1" "$(cat "$BASE")" "external marker 内容 baseline=1"
t_contains "buildId=94-hardening-0001" "$(cat "$BASE")" "external marker 带 buildId"
t_contains "baseline=1" "$(cat "$SBASE")" "state marker 内容 baseline=1"
t_eq "$(_alert_lines)" "1" "bootstrap 成功不新增 alert（历史 1 行保留）"

mf verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "bootstrap 后 verify 通过"
t_contains "manifest verify: ok=1" "$(cat "$WORK/v.out")" "verify 输出 ok=1"
t_eq "$(iget ok)" "1" "正常 verify integrity ok=1"
t_eq "$(_alert_lines)" "1" "正常 verify 不写 alert"

GOUT=$(mf guard --root "$M" 2>&1); GRC=$?
t_zero "$GRC" "manifest.sh guard 正常时 exit 0"
t_eq "$GOUT" "" "manifest.sh guard 正常时静默（无输出）"
t_eq "$(_alert_lines)" "1" "guard 成功不写 alert"

# ============================================================================
# 3) 双 witness 被删（marker 仍在）：fail-closed witness_missing，不重建基线
# ============================================================================
rm -f "$EXT" "$LEG"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "双 witness 删除后 verify 失败（不再静默 TOFU）"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "输出 reason=witness_missing"
t_eq "$(iget ok)" "0" "双 witness 删除后 integrity ok=0"
t_eq "$(iget expected)" "" "双 witness 删除后 expected 为空"
t_eq "$(iget actual)" "$DIG" "双 witness 删除后 actual=当前摘要"
if _witness_gone; then t_ok "verify 不重建被删的双 witness"; else t_bad "verify 不应重建双 witness"; fi
t_file "$BASE" "external 基线标记仍保留"
t_file "$SBASE" "state 基线标记仍保留"
t_eq "$(_alert_lines)" "1" "双 witness 删除写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "alert reason=witness_missing"
t_contains "baseline=1" "$(cat "$ALERT")" "alert baseline=1"
t_contains "witness=none" "$(cat "$ALERT")" "alert witness=none"

# 再跑一次仍失败（不会第二次偷偷建基线）
mf verify --root "$M" > /dev/null 2>&1
t_nonzero $? "重复 verify 仍失败（无 TOFU 后门）"
if _witness_gone; then t_ok "重复 verify 仍不重建 witness"; else t_bad "重复 verify 不应重建 witness"; fi
t_eq "$(_alert_lines)" "2" "每次失败各追加 1 行 alert"

# 空白/空文件也算缺失（external 空 -> 回退 legacy；两者都空 -> witness_missing）
printf ' \n' > "$EXT"
printf '\n' > "$LEG"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "空白 witness 文件时 verify 失败"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "空白 witness -> reason=witness_missing"
t_eq "$(_alert_lines)" "1" "空白 witness 也写 alert（baseline=1）"
t_contains "baseline=1" "$(cat "$ALERT")" "空白 witness alert baseline=1"

# 显式 bootstrap 恢复
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "bootstrap 从 witness_missing 恢复成功"
t_eq "$(cat "$EXT")" "$DIG" "恢复后 external witness=当前摘要"
t_eq "$(cat "$LEG")" "$DIG" "恢复后 legacy witness=当前摘要"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复后 verify 通过"
t_eq "$(iget ok)" "1" "恢复后 integrity ok=1"
t_eq "$(_alert_lines)" "1" "恢复成功不新增 alert（历史保留）"

# ============================================================================
# 4) 标记丢失但 witness 仍在：verify 通过并补回双 marker（升级/标记丢失自愈）
# ============================================================================
rm -f "$BASE" "$SBASE"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "仅 marker 丢失（witness 在）时 verify 通过"
t_contains "ok=1" "$(cat "$WORK/v.out")" "输出 ok=1"
t_file "$BASE" "verify 补回 external marker"
t_file "$SBASE" "verify 补回 state marker"
t_contains "baseline=1" "$(cat "$BASE")" "补回的 marker 内容正确"
t_eq "$(_alert_lines)" "0" "成功自愈不写 alert"

# ============================================================================
# 5) 升级/legacy-only：只有 legacy witness、无 external、无 marker -> 通过并补镜像 + marker
# ============================================================================
rm -f "$EXT" "$BASE" "$SBASE"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_zero $? "legacy-only 升级路径 verify 通过"
t_eq "$(cat "$EXT")" "$DIG" "legacy-only 通过后补写 external witness"
t_file "$BASE" "legacy-only 通过后补 external marker"
t_file "$SBASE" "legacy-only 通过后补 state marker"
t_eq "$(_alert_lines)" "0" "legacy-only 成功不写 alert"

# external-only（external 在、legacy 缺、marker 缺）：通过并补 legacy + marker
rm -f "$LEG" "$BASE" "$SBASE"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "external-only verify 通过"
t_eq "$(cat "$LEG")" "$DIG" "external-only 通过后补写 legacy witness"
t_file "$BASE" "external-only 通过后补 external marker"

# ============================================================================
# 6) 损坏 witness（64 位垃圾，external 优先）：witness_mismatch，exit 1，不覆盖
# ============================================================================
BAD64="0000000000000000000000000000000000000000000000000000000000000000"
printf '%s\n' "$BAD64" > "$EXT"
printf '%s\n' "$DIG" > "$LEG"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "损坏的 64 位 external witness 时 verify 失败"
t_contains "reason=witness_mismatch" "$(cat "$WORK/v.out")" "损坏 witness -> reason=witness_mismatch"
t_eq "$(iget ok)" "0" "损坏 witness 时 integrity ok=0"
t_eq "$(iget expected)" "$BAD64" "损坏 witness 时 expected=external 垃圾值"
t_eq "$(iget actual)" "$DIG" "损坏 witness 时 actual=当前摘要"
t_eq "$(cat "$EXT")" "$BAD64" "损坏 witness 不被覆盖"
t_eq "$(cat "$LEG")" "$DIG" "损坏 witness 时不覆盖 legacy（也不回退 legacy）"
t_contains "baseline=1" "$(cat "$ALERT")" "损坏 witness alert 带 baseline=1"
t_contains "reason=witness_mismatch" "$(cat "$ALERT")" "损坏 witness alert reason=witness_mismatch"
printf '%s\n' "$DIG" > "$EXT"

# 截断/非 hex 的 witness 同样 fail-closed（不符，不覆盖）
printf 'deadbeef\n' > "$EXT"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "截断 witness 时 verify 失败"
t_contains "reason=witness_mismatch" "$(cat "$WORK/v.out")" "截断 witness -> witness_mismatch"
t_eq "$(cat "$EXT")" "deadbeef" "截断 witness 不被覆盖"
printf '%s\n' "$DIG" > "$EXT"

# ============================================================================
# 7) marker + witness 全丢：仍 fail-closed（不把当前树当首装）；bootstrap 可恢复
# ============================================================================
rm -f "$EXT" "$LEG" "$BASE" "$SBASE"
_reset_alert
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "marker+witness 全丢时 verify 仍失败（不 TOFU）"
t_contains "reason=witness_missing" "$(cat "$WORK/v.out")" "全丢时 reason=witness_missing"
if _witness_gone && _markers_gone; then t_ok "全丢时未自动创建任何 witness/marker"; else t_bad "全丢时不应自动创建 witness/marker"; fi
t_contains "baseline=0" "$(cat "$ALERT")" "全丢时 alert baseline=0"

mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "bootstrap 从全丢状态恢复成功"
t_eq "$(cat "$EXT")" "$DIG" "恢复后 external witness=当前摘要"
t_eq "$(cat "$LEG")" "$DIG" "恢复后 legacy witness=当前摘要"
t_file "$BASE" "恢复后 external marker 存在"
t_file "$SBASE" "恢复后 state marker 存在"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "全丢恢复后 verify 通过"

# ============================================================================
# 8) bootstrap 先自检：文件不符/缺失时不写 witness（拒绝把坏树当基线）
# ============================================================================
cp "$M/webroot/index.html" "$WORK/index.orig"
printf 'tampered\n' >> "$M/webroot/index.html"
_reset_alert
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_nonzero $? "模块文件不符时 bootstrap 拒绝成功"
t_contains "reason=files_changed" "$(cat "$WORK/b.out")" "bootstrap 拒绝原因 files_changed"
t_eq "$(cat "$EXT")" "$DIG" "bootstrap 被拒时 external witness 仍是旧基线（未写坏树）"
t_eq "$(cat "$LEG")" "$DIG" "bootstrap 被拒时 legacy witness 仍是旧基线"
t_eq "$(iget ok)" "0" "bootstrap 被拒时 integrity ok=0"
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "坏树 verify 失败"
t_contains "reason=files_changed" "$(cat "$WORK/v.out")" "坏树 verify reason=files_changed"
cp "$WORK/index.orig" "$M/webroot/index.html"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复文件后 verify 通过"

mv "$M/docs/readme.md" "$WORK/readme.bak"
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_nonzero $? "缺文件时 bootstrap 拒绝成功"
t_contains "reason=files_missing" "$(cat "$WORK/b.out")" "bootstrap 拒绝原因 files_missing"
t_eq "$(cat "$EXT")" "$DIG" "缺文件 bootstrap 不更新 external witness"
mv "$WORK/readme.bak" "$M/docs/readme.md"

mv "$M/manifest.sha256" "$WORK/manifest.bak"
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_nonzero $? "manifest 缺失时 bootstrap 拒绝成功"
t_contains "reason=missing_manifest" "$(cat "$WORK/b.out")" "bootstrap 拒绝原因 missing_manifest"
t_eq "$(cat "$EXT")" "$DIG" "manifest 缺失 bootstrap 不更新 witness"
mv "$WORK/manifest.bak" "$M/manifest.sha256"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "恢复后 verify 通过"

# ============================================================================
# 9) bootstrap 是显式“重新锚定”：旧 witness 不符时也能重置到当前自洽树
# ============================================================================
printf 'old-garbage\n' > "$EXT"
printf 'old-garbage\n' > "$LEG"
mf verify --root "$M" > "$WORK/v.out" 2>&1
t_nonzero $? "旧 witness 不符时 verify 失败"
t_contains "reason=witness_mismatch" "$(cat "$WORK/v.out")" "旧 witness 不符 reason=witness_mismatch"
mf bootstrap --root "$M" > "$WORK/b.out" 2>&1
t_zero $? "显式 bootstrap 在旧 witness 不符时成功重置"
t_eq "$(cat "$EXT")" "$DIG" "bootstrap 重置 external witness=当前摘要"
t_eq "$(cat "$LEG")" "$DIG" "bootstrap 重置 legacy witness=当前摘要"
mf verify --root "$M" > /dev/null 2>&1
t_zero $? "bootstrap 重置后 verify 通过"

# ============================================================================
# 10) bootstrap 两份 witness 都写失败：witness_write_failed，不破坏已有 witness/marker
# ============================================================================
BLK="$WORK/blkin"
mkdir -p "$BLK"
BLK_OUT=$( "$SELF_SH" -c '
p=$$
mkdir -p "$1/state" "$1/ext"
mkdir -p "$1/state/manifest.expected.$p" "$1/ext/manifest.expected.$p"
AH_STATE_DIR="$1/state" AH_MANIFEST_WITNESS="$1/ext/manifest.expected" \
AH_MANIFEST_BASELINE="$1/base" AH_GUARD_ALERT="$1/alert" \
exec "$2" "$3" bootstrap --root "$4"
' ahblk "$BLK" "$SELF_SH" "$M/tools/manifest.sh" "$M" 2>&1 ); BR=$?
t_nonzero "$BR" "bootstrap 双 witness 写失败时 exit 1"
t_contains "witness_write_failed" "$BLK_OUT" "bootstrap 写失败输出 witness_write_failed"
t_eq "$(cat "$EXT")" "$DIG" "bootstrap 写失败不破坏已有 external witness"
t_eq "$(cat "$LEG")" "$DIG" "bootstrap 写失败不破坏已有 legacy witness"
t_file "$BASE" "bootstrap 写失败不破坏已有 external marker"
if [ ! -e "$BLK/ext/manifest.expected" ] && [ ! -e "$BLK/state/manifest.expected" ]; then t_ok "写失败时不留下半成品 witness"; else t_bad "写失败时不应有 witness 落盘"; fi
if [ ! -e "$BLK/base" ] && [ ! -e "$BLK/state/manifest.baseline" ]; then t_ok "写失败时不写 marker（不假装已建基线）"; else t_bad "写失败时不应写 marker"; fi
t_contains "reason=witness_write_failed" "$(cat "$BLK/alert" 2>/dev/null)" "写失败 alert reason=witness_write_failed"

# ============================================================================
# 11) service.d guard：fail-closed 退出码 + baseline 语义 + 损坏/空 witness
# ============================================================================
# (a) 有 marker + 双 witness 缺失 -> exit 1 + alert
rm -f "$EXT" "$LEG"
_reset_alert
_run_guard
t_nonzero "$G_RC" "有基线标记 + witness 缺失：守卫 exit 1（fail-closed）"
t_eq "$(_alert_lines)" "1" "守卫 witness_missing 写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "守卫 alert reason=witness_missing"
t_contains "baseline=1" "$(cat "$ALERT")" "守卫 alert baseline=1"
t_contains "witness=none" "$(cat "$ALERT")" "守卫 alert witness=none"
if _witness_gone; then t_ok "守卫不创建 witness"; else t_bad "守卫不应创建 witness"; fi
t_file "$BASE" "守卫不改 marker"

# (b) 无 marker + 双 witness 缺失 -> 旧安装兼容：警戒 alert，但仍 exit 0
rm -f "$BASE" "$SBASE"
_reset_alert
_run_guard
t_zero "$G_RC" "无基线标记 + witness 缺失：守卫 exit 0（旧安装/升级兼容）"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "兼容路径仍写 witness_missing alert"
t_contains "baseline=0" "$(cat "$ALERT")" "兼容路径 alert baseline=0"

# (c) 只有 state 镜像 marker 也算已建立基线 -> exit 1
printf 'baseline=1 buildId=94-hardening-0001 ts=1\n' > "$SBASE"
_reset_alert
_run_guard
t_nonzero "$G_RC" "仅 state 镜像 marker 时 witness 缺失仍 exit 1"
_reset_alert
printf 'baseline=1 buildId=94-hardening-0001 ts=1\n' > "$BASE"

# (d) 损坏/截断 witness -> manifest_mismatch + exit 1，不覆盖
printf 'deadbeef\n' > "$EXT"
printf '%s\n' "$DIG" > "$LEG"
_reset_alert
_run_guard
t_nonzero "$G_RC" "守卫遇到截断 witness exit 1"
t_contains "reason=manifest_mismatch" "$(cat "$ALERT")" "守卫截断 witness -> manifest_mismatch"
t_contains "witness=external" "$(cat "$ALERT")" "守卫 external 优先（不回退 legacy）"
t_eq "$(cat "$EXT")" "deadbeef" "守卫不覆盖损坏 witness"

# (e) 空白 witness（external 空）+ 正确 legacy：external 为空才回退 legacy -> 匹配通过
printf ' \n' > "$EXT"
printf '%s\n' "$DIG" > "$LEG"
_reset_alert
_run_guard
t_zero "$G_RC" "external 空白时回退 legacy 匹配 -> 守卫 exit 0"
t_eq "$(_alert_lines)" "0" "守卫匹配时不写 alert"

# (f) 匹配（双 witness 一致）-> exit 0 静默
printf '%s\n' "$DIG" > "$EXT"
_reset_alert
_run_guard
t_zero "$G_RC" "守卫匹配 exit 0"
t_eq "$(_alert_lines)" "0" "守卫匹配不写 alert"
t_eq "$(cat "$WORK/g.out")" "" "守卫匹配静默（无输出）"

# (g) manifest 缺失（即使 baseline 存在）-> exit 1
mv "$M/manifest.sha256" "$WORK/manifest.bak"
_reset_alert
_run_guard
t_nonzero "$G_RC" "baseline 存在但 manifest 缺失：守卫 exit 1"
t_contains "reason=manifest_missing" "$(cat "$ALERT")" "守卫 manifest_missing alert"
mv "$WORK/manifest.bak" "$M/manifest.sha256"

# (h) manifest.sh guard 失败：exit 1 + stderr 有结论 + alert
rm -f "$EXT" "$LEG"
_reset_alert
GOUT=$(mf guard --root "$M" 2>&1); GRC=$?
t_nonzero "$GRC" "manifest.sh guard 失败时 exit 1"
t_contains "reason=witness_missing" "$GOUT" "guard 失败输出 reason=witness_missing"
t_eq "$(_alert_lines)" "1" "guard 失败写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$ALERT")" "guard 失败 alert 正确"

# 恢复基线，准备周期复核测试
mf bootstrap --root "$M" > /dev/null 2>&1
t_zero $? "周期复核前 bootstrap 恢复基线"
_reset_alert

# ============================================================================
# 12) 运行期周期复核：manifest.sh watch（service.sh 开机后台拉起）
# ============================================================================
STOP="$WORK/recheck.stop"
rm -f "$STOP"
AH_INTEGRITY_RECHECK_S=1 AH_INTEGRITY_RECHECK_STOP="$STOP" \
  "$SELF_SH" "$M/tools/manifest.sh" watch --root "$M" > "$WORK/watch.out" 2>&1 &
WATCH_PID=$!

# 正常基线时：至少经过一个周期仍 ok=1、无 alert
sleep 2
t_eq "$(iget ok)" "1" "周期复核正常基线：integrity 仍 ok=1"
t_eq "$(_alert_lines)" "0" "周期复核正常基线：不写 alert"

# 运行中删掉双 witness：下一周期应发现并写 integrity ok=0 + alert
rm -f "$EXT" "$LEG"
_i=0
while [ "$_i" -lt 20 ]; do
  [ "$(iget ok)" = "0" ] && break
  sleep 1
  _i=$((_i + 1))
done
t_eq "$(iget ok)" "0" "周期复核发现双 witness 缺失：integrity ok=0"
t_contains "reason=witness_missing" "$(tail -n 1 "$ALERT" 2>/dev/null)" "周期复核 alert reason=witness_missing"
t_contains "baseline=1" "$(tail -n 1 "$ALERT" 2>/dev/null)" "周期复核 alert baseline=1"
if [ "$(_alert_lines)" -ge 1 ]; then t_ok "周期复核追加 alert（≥1 行）"; else t_bad "周期复核未追加 alert"; fi
if _witness_gone; then t_ok "周期复核不重建 witness（仍 fail-closed）"; else t_bad "周期复核不应重建 witness"; fi

# 卸载标记出现 -> 循环退出；退出后不再追加 alert
: > "$STOP"
_i=0
while [ "$_i" -lt 15 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 1
  _i=$((_i + 1))
done
if kill -0 "$WATCH_PID" 2>/dev/null; then
  t_bad "watch 在 stop 标记后未退出"
  kill "$WATCH_PID" 2>/dev/null
else
  t_ok "watch 在 stop 标记后退出"
fi
wait "$WATCH_PID" 2>/dev/null
WATCH_PID=""
_after=$(_alert_lines)
sleep 2
t_eq "$(_alert_lines)" "$_after" "watch 退出后不再追加 alert"

# watch 关闭开关：interval=0 立即退出
mf watch --root "$M" --interval 0 > /dev/null 2>&1
t_zero $? "watch --interval 0 立即退出（可关闭周期复核）"

# ============================================================================
# 13) service.sh / 静态接线
# ============================================================================
SV=$(cat "$ROOT/service.sh")
t_contains 'tools/manifest.sh" verify' "$SV" "service.sh 保留开机 verify"
t_contains 'tools/manifest.sh" watch' "$SV" "service.sh 后台拉起周期复核 watch"
t_contains 'AH_INTEGRITY_RECHECK_S' "$(cat "$ROOT/tools/manifest.sh")" "watch 支持 AH_INTEGRITY_RECHECK_S 开关/间隔"
t_contains 'AH_INTEGRITY_RECHECK_STOP' "$(cat "$ROOT/tools/manifest.sh")" "watch 识别卸载停止标记"
t_contains 'manifest.sh bootstrap' "$(cat "$ROOT/customize.sh")" "customize 提示 bootstrap 恢复入口"
t_contains 'bootstrap)' "$(cat "$ROOT/tools/manifest.sh")" "manifest.sh 提供 bootstrap 子命令"
t_contains 'witness_missing' "$(cat "$ROOT/tools/manifest.sh")" "manifest.sh 输出 witness_missing"
t_contains 'AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline' "$(cat "$ROOT/tools/manifest.sh")" "manifest.sh 默认基线标记路径"
t_contains 'AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline' "$(cat "$ROOT/conf/service.d/99-auto-hotspot-integrity.sh")" "guard 默认基线标记路径"
t_eq "$("$SELF_SH" -n "$ROOT/service.sh" >/dev/null 2>&1; echo $?)" "0" "service.sh sh -n 通过"
t_eq "$("$SELF_SH" -n "$ROOT/tools/manifest.sh" >/dev/null 2>&1; echo $?)" "0" "manifest.sh sh -n 通过"
t_eq "$("$SELF_SH" -n "$ROOT/customize.sh" >/dev/null 2>&1; echo $?)" "0" "customize.sh sh -n 通过"
t_eq "$("$SELF_SH" -n "$ROOT/uninstall.sh" >/dev/null 2>&1; echo $?)" "0" "uninstall.sh sh -n 通过"

t_summary
