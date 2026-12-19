#!/system/bin/sh
# tests/test_guard.sh —— service.d 启动期完整性守卫 + uninstall 发布文件清理 离线测试
# 全部用临时目录 + AH_* 环境覆盖，不碰真实 /data/adb、/data/local/tmp。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
TOOLBIN=""

# 与 tests/test_manifest.sh 相同：本地 Windows/MSYS 只补缺失/不合适的 coreutils。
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

WORK="${TMPDIR:-/tmp}/ah_test_guard.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"; [ -n "$TOOLBIN" ] && rm -rf "$TOOLBIN"' EXIT INT TERM

GUARD="$ROOT/conf/service.d/99-auto-hotspot-integrity.sh"
# 模拟“已安装到 /data/adb/service.d”的副本：从模板复制并 chmod 755。
GUARD_RUN="$WORK/installed/99-auto-hotspot-integrity.sh"
mkdir -p "$WORK/installed"
cp "$GUARD" "$GUARD_RUN" || { echo "!! 缺 conf/service.d/99-auto-hotspot-integrity.sh"; exit 1; }
chmod 755 "$GUARD_RUN"

MOD="$WORK/mod"
mkdir -p "$MOD/webroot"
printf 'id=guard_test\n' > "$MOD/module.prop"
printf '<html>guard</html>\n' > "$MOD/webroot/index.html"
printf 'deadbeef  webroot/index.html\n' > "$MOD/manifest.sha256"

# 全部路径用 env 覆盖（external witness / legacy witness / alert / 模块目录）。
export AH_GUARD_MOD="$MOD"
export AH_MANIFEST_WITNESS="$WORK/adb/auto_hotspot.manifest.expected"
export AH_MANIFEST_BASELINE="$WORK/adb/auto_hotspot.manifest.baseline"
export AH_STATE_DIR="$WORK/tmp/ah_state"
export AH_GUARD_LEGACY="$WORK/tmp/ah_state/manifest.expected"
export AH_GUARD_ALERT="$WORK/alert/auto_hotspot.integrity.alert"
mkdir -p "$WORK/adb" "$WORK/tmp/ah_state"
# 注意：$WORK/alert 故意先不建 —— 验证 alert 父目录由守卫自己 mkdir -p。
BASE="$AH_MANIFEST_BASELINE"
SBASE="$AH_STATE_DIR/manifest.baseline"

_digest() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
_set_ext() { printf '%s\n' "$1" > "$AH_MANIFEST_WITNESS"; }
_set_legacy() { printf '%s\n' "$1" > "$AH_GUARD_LEGACY"; }
_set_base() { printf 'baseline=1 buildId=guard-test ts=1\n' > "$BASE"; }
_rm_base() { rm -f "$BASE" "$SBASE"; }
_rm_alert() { rm -f "$AH_GUARD_ALERT"; }
_alert_lines() {
  if [ -f "$AH_GUARD_ALERT" ]; then wc -l < "$AH_GUARD_ALERT" | tr -d ' '; else echo 0; fi
}
_run_guard() {
  "$SELF_SH" "$GUARD_RUN" > "$WORK/g.out" 2>&1
  G_RC=$?
}

DIG=$(_digest "$MOD/manifest.sha256")
t_eq "${#DIG}" "64" "构造 64 位 sha256 作为 expected witness"

# ---- 模板静态检查：默认路径、logcat tag、不依赖模块代码 ----
t_eq "$("$SELF_SH" -n "$GUARD" >/dev/null 2>&1; echo $?)" "0" "守卫模板 sh -n 通过"
GT=$(cat "$GUARD")
t_contains 'AH_GUARD_MOD:-/data/adb/modules/auto_hotspot' "$GT" "默认模块目录 /data/adb/modules/auto_hotspot"
t_contains 'AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected' "$GT" "默认外部 witness /data/adb/auto_hotspot.manifest.expected"
t_contains 'AH_GUARD_ALERT:-/data/adb/auto_hotspot.integrity.alert' "$GT" "默认 alert /data/adb/auto_hotspot.integrity.alert"
t_contains 'AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline' "$GT" "默认 external 基线标记 /data/adb/auto_hotspot.manifest.baseline"
t_contains 'manifest.baseline' "$GT" "守卫识别 state 镜像基线标记 manifest.baseline"
t_contains 'exit 1' "$GT" "守卫具备 fail-closed 非 0 退出路径"
t_contains '/data/local/tmp/ah_state' "$GT" "默认 legacy witness 在 /data/local/tmp/ah_state"
t_contains 'log -t ah-integrity' "$GT" "logcat tag: ah-integrity"
t_contains 'manifest.sha256' "$GT" "守卫校验 manifest.sha256 自身摘要"
t_contains 'AH_SERVICE_D:-/data/adb/service.d' "$(cat "$ROOT/customize.sh")" "customize 默认把守卫装到 /data/adb/service.d"
t_contains 'conf/service.d/99-auto-hotspot-integrity.sh' "$(cat "$ROOT/customize.sh")" "customize 从 conf/service.d 模板安装守卫"
t_contains '/data/adb/auto_hotspot.manifest.expected' "$(cat "$ROOT/customize.sh")" "customize 默认写 /data/adb external witness"
t_contains 'AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline' "$(cat "$ROOT/customize.sh")" "customize 默认写 /data/adb external 基线标记"
t_contains 'manifest.baseline' "$(cat "$ROOT/customize.sh")" "customize 写 state 镜像基线标记"
t_contains '99-auto-hotspot-integrity.sh' "$(cat "$ROOT/uninstall.sh")" "uninstall 清理 service.d 守卫"
t_contains '/data/adb/auto_hotspot.manifest.expected' "$(cat "$ROOT/uninstall.sh")" "uninstall 清理 external witness"
t_contains 'AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline' "$(cat "$ROOT/uninstall.sh")" "uninstall 清理 external 基线标记"
t_contains 'manifest.baseline' "$(cat "$ROOT/uninstall.sh")" "uninstall 清理 state 镜像基线标记"
t_contains '/data/adb/auto_hotspot.integrity.alert' "$(cat "$ROOT/uninstall.sh")" "uninstall 清理 alert"
t_contains '--cleanup-release-files' "$(cat "$ROOT/uninstall.sh")" "uninstall 提供 --cleanup-release-files 清理模式（测试/手工）"

# ---- 匹配（external witness）：静默 OK、不写 alert、不改模块 ----
_set_ext "$DIG"
_rm_alert
_run_guard
t_zero "$G_RC" "匹配时守卫退出 0"
t_eq "$(_alert_lines)" "0" "匹配时不写 alert"
t_eq "$(cat "$WORK/g.out")" "" "匹配时静默（无输出）"
t_eq "$(_digest "$MOD/manifest.sha256")" "$DIG" "匹配时守卫不改模块 manifest"

# ---- 仅 legacy witness（external 缺失）回退：匹配通过 ----
rm -f "$AH_MANIFEST_WITNESS"
_set_legacy "$DIG"
_run_guard
t_zero "$G_RC" "仅 legacy witness 时守卫退出 0"
t_eq "$(_alert_lines)" "0" "仅 legacy witness 匹配时不写 alert"

# ---- 未设 AH_GUARD_LEGACY 时，legacy 路径跟随 AH_STATE_DIR/manifest.expected ----
ST2="$WORK/tmp2/ah_state"
mkdir -p "$ST2"
printf '%s\n' "$DIG" > "$ST2/manifest.expected"
( AH_GUARD_LEGACY= AH_STATE_DIR="$ST2" "$SELF_SH" "$GUARD_RUN" >/dev/null 2>&1 )
t_zero $? "未设 AH_GUARD_LEGACY 时使用 AH_STATE_DIR/manifest.expected"

# ---- manifest 缺失：manifest_missing（exit 1、写 alert、不动 witness；KernelSU 忽略退出码不阻塞开机）----
_rm_alert
_set_ext "$DIG"
mv "$MOD/manifest.sha256" "$WORK/manifest.bak"
_run_guard
t_nonzero "$G_RC" "manifest 缺失时守卫 exit 1（fail-closed；不阻塞开机）"
t_file "$AH_GUARD_ALERT" "manifest 缺失写 alert（自动建 alert 父目录）"
t_eq "$(_alert_lines)" "1" "manifest 缺失写 1 行 alert"
ALINE=$(cat "$AH_GUARD_ALERT" 2>/dev/null)
t_contains "reason=manifest_missing" "$ALINE" "alert 标明 manifest_missing"
t_contains " ah-integrity " "$ALINE" "alert 带 ah-integrity 标签"
t_contains "mod=$MOD" "$ALINE" "alert 带模块路径"
t_contains "witness=external" "$ALINE" "alert 带 witness 来源"
t_eq "$(printf '%s\n' "$ALINE" | awk '{print $2}')" "ah-integrity" "alert 第 2 列是 ah-integrity"
case "$(printf '%s\n' "$ALINE" | awk '{print $1}')" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*) t_ok "alert 行首是 ISO8601 时间戳" ;;
  *) t_bad "alert 行首不是时间戳: $ALINE" ;;
esac
t_eq "$(cat "$AH_MANIFEST_WITNESS")" "$DIG" "manifest 缺失不改 external witness"
mv "$WORK/manifest.bak" "$MOD/manifest.sha256"

# ---- witness 缺失（external + legacy 都没有）+ 无基线标记：旧安装兼容路径 -> alert、exit 0 ----
_rm_alert
rm -f "$AH_MANIFEST_WITNESS" "$AH_GUARD_LEGACY"
_run_guard
t_zero "$G_RC" "无基线标记的 witness 缺失：守卫仍退出 0（旧安装/升级兼容）"
t_eq "$(_alert_lines)" "1" "witness 缺失写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$AH_GUARD_ALERT" 2>/dev/null)" "alert 标明 witness_missing"
t_contains "witness=none" "$(cat "$AH_GUARD_ALERT" 2>/dev/null)" "witness 缺失时 witness=none"
t_contains "baseline=0" "$(cat "$AH_GUARD_ALERT" 2>/dev/null)" "无基线标记时 alert baseline=0"

# ---- 已建立基线但 witness 缺失：fail-closed exit 1 + alert ----
_set_base
_rm_alert
_run_guard
t_nonzero "$G_RC" "有基线标记而 witness 缺失时守卫 exit 1（fail-closed）"
t_eq "$(_alert_lines)" "1" "有基线标记的 witness_missing 写 1 行 alert"
t_contains "reason=witness_missing" "$(cat "$AH_GUARD_ALERT" 2>/dev/null)" "有基线标记时 alert 仍标明 witness_missing"
t_contains "baseline=1" "$(cat "$AH_GUARD_ALERT" 2>/dev/null)" "有基线标记时 alert 带 baseline=1"

# ---- 仅 state 镜像基线标记（external marker 缺失）：同样算已建立基线 -> exit 1 ----
rm -f "$BASE"
printf 'baseline=1 buildId=guard-test ts=1\n' > "$SBASE"
_rm_alert
_run_guard
t_nonzero "$G_RC" "仅 state 镜像基线标记时 witness_missing 仍 exit 1"
_rm_alert
_set_base

# ---- external 不符（即使 legacy 正确也不回退）：manifest_mismatch ----
_rm_alert
_set_ext "0000deadbeef"
_set_legacy "$DIG"
_run_guard
t_nonzero "$G_RC" "摘要不符时守卫 exit 1（fail-closed）"
t_eq "$(_alert_lines)" "1" "摘要不符写 1 行 alert"
ALINE=$(cat "$AH_GUARD_ALERT" 2>/dev/null)
t_contains "reason=manifest_mismatch" "$ALINE" "alert 标明 manifest_mismatch"
t_contains "witness=external" "$ALINE" "external 存在时不回退 legacy（witness=external）"
t_contains "expected=0000deadbeef" "$ALINE" "alert 带 expected"
t_contains "actual=$DIG" "$ALINE" "alert 带 actual"

# ---- external 正确、legacy 不符：匹配不告警（external 优先），历史 alert 保留 ----
_set_ext "$DIG"
_set_legacy "9999badbadbad"
_run_guard
t_zero "$G_RC" "external 正确时守卫退出 0（external 优先，不因 legacy 旧值告警）"
t_eq "$(_alert_lines)" "1" "成功不新增/不清空历史 alert（append-only）"

# ---- 重复不符：一条一条追加，不覆盖历史 ----
_set_ext "bbbbbbbb"
_run_guard
_set_ext "cccccccc"
_run_guard
t_eq "$(_alert_lines)" "3" "重复不符时追加 alert 行（1 → 3）"
t_eq "$(grep -c 'reason=manifest_mismatch' "$AH_GUARD_ALERT" 2>/dev/null)" "3" "三条都是 manifest_mismatch"

# ---- 仅 legacy witness 且不符：回退 legacy 比较 → manifest_mismatch ----
_rm_alert
rm -f "$AH_MANIFEST_WITNESS"
_set_legacy "dddddddd"
_run_guard
t_nonzero "$G_RC" "仅 legacy 不符时守卫 exit 1（fail-closed）"
ALINE=$(cat "$AH_GUARD_ALERT" 2>/dev/null)
t_contains "reason=manifest_mismatch" "$ALINE" "仅 legacy 不符 → manifest_mismatch"
t_contains "witness=legacy" "$ALINE" "仅 legacy 时 alert 标 witness=legacy"

# ---- md5 回退：32 位 expected → 用 md5sum 校验 manifest.sha256 ----
MOD2="$WORK/mod_md5"
mkdir -p "$MOD2"
printf 'md5 manifest payload\n' > "$MOD2/manifest.sha256"
MD5DIG=$(md5sum "$MOD2/manifest.sha256" 2>/dev/null | awk '{print $1}')
t_eq "${#MD5DIG}" "32" "构造 32 位 md5 witness"
_rm_alert
rm -f "$AH_GUARD_LEGACY"
printf '%s\n' "$MD5DIG" > "$AH_MANIFEST_WITNESS"
( AH_GUARD_MOD="$MOD2" "$SELF_SH" "$GUARD_RUN" >/dev/null 2>&1 )
t_zero $? "32 位 md5 witness 时守卫退出 0"
t_eq "$(_alert_lines)" "0" "md5 witness 匹配时无 alert（md5sum 回退）"

# ---- 损坏 witness（64 位垃圾摘要，external 优先）：manifest_mismatch + exit 1，不覆盖 ----
_rm_alert
_set_ext "0000000000000000000000000000000000000000000000000000000000000000"
_set_legacy "$DIG"
_run_guard
t_nonzero "$G_RC" "损坏的 64 位 witness 时守卫 exit 1"
ALINE=$(cat "$AH_GUARD_ALERT" 2>/dev/null)
t_contains "reason=manifest_mismatch" "$ALINE" "损坏 witness → manifest_mismatch"
t_contains "expected=0000000000000000000000000000000000000000000000000000000000000000" "$ALINE" "alert 带损坏的 expected"
t_eq "$(cat "$AH_MANIFEST_WITNESS")" "0000000000000000000000000000000000000000000000000000000000000000" "损坏 witness 不被覆盖"
_set_ext "$DIG"

# ---- 守卫不修改模块文件：仍只有 3 个文件，manifest 摘要未变 ----
t_eq "$(find "$MOD" -type f | wc -l | tr -d ' ')" "3" "守卫不新增模块文件（仍 3 个）"
t_eq "$(_digest "$MOD/manifest.sha256")" "$DIG" "守卫不改模块 manifest 内容"

# ============================================================================
# uninstall.sh 发布文件清理：独立模式（不碰真实 /data/adb、不停服务）
# ============================================================================
UN="$WORK/uninstall"
mkdir -p "$UN/adb/service.d" "$UN/state"
printf 'external witness\n' > "$UN/adb/auto_hotspot.manifest.expected"
printf 'baseline=1 buildId=uninstall-test ts=1\n' > "$UN/adb/auto_hotspot.manifest.baseline"
printf 'alert line\n' > "$UN/adb/auto_hotspot.integrity.alert"
cp "$GUARD" "$UN/adb/service.d/99-auto-hotspot-integrity.sh"
printf '#!/system/bin/sh\necho other boot script\n' > "$UN/adb/service.d/tunshare-boot.sh"
printf 'unrelated\n' > "$UN/adb/auto_hotspot.other"
printf 'legacy witness\n' > "$UN/state/manifest.expected"
printf 'baseline=1 buildId=uninstall-test ts=1\n' > "$UN/state/manifest.baseline"
printf '{"v":1}\n' > "$UN/state/other.json"

( AH_MANIFEST_WITNESS="$UN/adb/auto_hotspot.manifest.expected" \
  AH_MANIFEST_BASELINE="$UN/adb/auto_hotspot.manifest.baseline" \
  AH_GUARD_ALERT="$UN/adb/auto_hotspot.integrity.alert" \
  AH_SERVICE_D="$UN/adb/service.d" AH_STATE_DIR="$UN/state" \
  "$SELF_SH" "$ROOT/uninstall.sh" --cleanup-release-files > "$WORK/u.out" 2>&1 )
t_zero $? "uninstall.sh --cleanup-release-files 退出 0"
t_eq "$([ -e "$UN/adb/auto_hotspot.manifest.expected" ] && echo exists || echo gone)" "gone" "卸载删除 external witness"
t_eq "$([ -e "$UN/adb/auto_hotspot.manifest.baseline" ] && echo exists || echo gone)" "gone" "卸载删除 external 基线标记"
t_eq "$([ -e "$UN/adb/auto_hotspot.integrity.alert" ] && echo exists || echo gone)" "gone" "卸载删除 alert"
t_eq "$([ -e "$UN/adb/service.d/99-auto-hotspot-integrity.sh" ] && echo exists || echo gone)" "gone" "卸载删除 service.d 守卫"
t_eq "$([ -e "$UN/state/manifest.expected" ] && echo exists || echo gone)" "gone" "卸载删除 legacy witness"
t_eq "$([ -e "$UN/state/manifest.baseline" ] && echo exists || echo gone)" "gone" "卸载删除 state 镜像基线标记"
t_file "$UN/adb/service.d/tunshare-boot.sh" "不删 service.d 其它脚本（如 tunshare-boot.sh）"
t_file "$UN/adb/auto_hotspot.other" "不删 /data/adb 其它文件"
t_file "$UN/state/other.json" "不删 state 其它文件"

# ---- 同名但不像我们模板的守卫文件：不删 ----
UN2="$WORK/uninstall2"
mkdir -p "$UN2/service.d"
printf '#!/system/bin/sh\necho not ours\n' > "$UN2/service.d/99-auto-hotspot-integrity.sh"
printf 'w\n' > "$UN2/ext.expected"
printf 'a\n' > "$UN2/alert"
printf 'b\n' > "$UN2/base.expected"
( AH_MANIFEST_WITNESS="$UN2/ext.expected" AH_GUARD_ALERT="$UN2/alert" \
  AH_MANIFEST_BASELINE="$UN2/base.expected" \
  AH_SERVICE_D="$UN2/service.d" AH_STATE_DIR="$UN2/state" \
  "$SELF_SH" "$ROOT/uninstall.sh" --cleanup-release-files >/dev/null 2>&1 )
t_zero $? "uninstall 清理模式（同名非本模块文件）退出 0"
t_file "$UN2/service.d/99-auto-hotspot-integrity.sh" "不删不像本模块模板的同名守卫文件"
t_eq "$([ -e "$UN2/ext.expected" ] && echo exists || echo gone)" "gone" "仍删 external witness（同名非模板场景）"
t_eq "$([ -e "$UN2/base.expected" ] && echo exists || echo gone)" "gone" "仍删 external 基线标记（同名非模板场景）"
t_eq "$([ -e "$UN2/alert" ] && echo exists || echo gone)" "gone" "仍删 alert（同名非模板场景）"

t_summary
