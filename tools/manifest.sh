#!/system/bin/sh
# tools/manifest.sh —— 发布指纹：buildId + manifest.sha256 的生成与校验
#
# 用法：
#   sh tools/manifest.sh generate <dir>        只在打包暂存区跑：写 buildId/manifest.id/manifest.sha256
#   sh tools/manifest.sh verify [--root DIR]   校验当前模块文件；写 integrity.json、维护 witness
#   sh tools/manifest.sh bootstrap [--root DIR] 显式（重新）建立基线：自检通过才写双 witness + 双 marker
#   sh tools/manifest.sh guard [--root DIR]    运行期复核：成功静默；失败写 integrity + alert、exit 1
#   sh tools/manifest.sh watch [--root DIR] [--interval SEC]
#                                              周期复核循环（service.sh 后台用；失败写 integrity + alert）
#   sh tools/manifest.sh status                打印 integrity.json 摘要（exit 0 当且仅当 ok=1）
#
# manifest.sha256：每行 "<hash>  <相对路径>"（两个空格），LC_ALL=C 排序。
#   不包含运行时会变/私有/生成的文件：config.conf clients.allow portfwd.conf rules.tsv
#   demo.conf manifest.sha256 manifest.id，以及 backups/。docs/ 会打包，所以也纳入。
#   算法：生成时优先 sha256sum，没有就用 md5sum；verify 按 manifest 的哈希长度（64/32）
#   选同一个算法。注意 MSYS 的 sha256sum 可能输出 "hash *path"，生成/校验统一按标准格式解析。
#
# buildId：BUILD_ID 环境变量优先；否则 <versionCode>-<UTC yyyymmddTHHMMSSZ>-<git短sha|nogit>。
#   只在暂存区改 module.prop 并写 manifest.id；仓库里的 module.prop 只有占位 buildId=dev。
#
# 外部 witness 存“期望的 manifest.sha256 自身摘要”（不是 buildId），在模块目录之外：
#   - 首选：$AH_MANIFEST_WITNESS（默认 /data/adb/auto_hotspot.manifest.expected，/data/adb 下
#     不随 /data/local/tmp 清理而丢失，KernelSU 整目录回滚也动不到它）；
#   - 兼容/镜像：$AH_STATE_DIR/manifest.expected（默认 /data/local/tmp/ah_state）。
#   整目录被换成另一版（旧版回滚）时 manifest 摘要会与 witness 不符。
#   读取顺序：external 非空就用 external，否则回退 legacy；external 存在时以它为准
#   （即便 legacy 是别的值）。不符 -> ok=0 / witness_mismatch，两份都不覆盖。
#   只有 legacy（升级路径）且通过 -> 补写 external；external 命中而 legacy 缺失 -> 补写 legacy。
#   只有安装（customize.sh）或显式 `bootstrap` 能更新基线；verify 只在“缺一份镜像”时补写。
#
# 1.94 去 TOFU（docs/53-witness-hardening.md）：
#   - verify 在“双 witness 都缺失/为空”时不再把当前 manifest 当新基线（旧行为），而是
#     ok=0 / reason=witness_missing：写 integrity.json（ok=0、expected 为空）+ 追加 alert；
#     不写任何 witness / marker。首次部署由 customize.sh 安装期写 witness，或显式运行
#     `manifest.sh bootstrap`（先本地自检，通过才覆盖双 witness + 双 marker）。
#   - “已建立基线”标记（external: /data/adb/auto_hotspot.manifest.baseline，AH_MANIFEST_BASELINE
#     可覆盖；state 镜像: $AH_STATE_DIR/manifest.baseline）：安装 / bootstrap / verify 成功补写时
#     写入；verify 通过但 marker 缺失 -> 补回（升级/标记丢失自愈，不改 ok=1）。
#     marker + witness 全丢也 fail-closed（不会把当前树当首装）。只看 marker 是否存在（guard 用），
#     marker 只是“基线建立过”的标记，不是秘密/签名，不防同机 root。
#   - witness 不符（witness_mismatch）仍两份都不覆盖；旧安装仅 legacy witness 仍按升级路径补
#     external 并补 marker。alert 与 service.d 守卫同文件、同格式（AH_GUARD_ALERT 可覆盖）。
#   - witness 写失败只告警（bootstrap 两份都写不了时 ok=0 / witness_write_failed）。
#
# 退出码：verify/bootstrap/guard/status ok=1 时 0，否则 1；用法错误 2。
set -u

case "$0" in
  */*) SELF_DIR=$(cd "${0%/*}" 2>/dev/null && pwd) ;;
  *)   SELF_DIR=$(pwd) ;;
esac
SELF_ROOT=$(cd "$SELF_DIR/.." 2>/dev/null && pwd)

usage() {
  echo "用法: manifest.sh generate <dir> | verify [--root DIR] | bootstrap [--root DIR] | guard [--root DIR] | watch [--root DIR] [--interval SEC] | status" >&2
}

# 生成端/校验端共用的哈希命令探测（生成时优先 sha256sum，退而 md5sum）。
_manifest_detect_hasher() {
  if command -v sha256sum >/dev/null 2>&1; then printf 'sha256sum'; return 0; fi
  if command -v md5sum >/dev/null 2>&1; then printf 'md5sum'; return 0; fi
  return 1
}

# 从 manifest 第一行哈希长度判断算法；语法不对/命令不存在都返回 1（fail closed）。
_manifest_pick_hasher() {
  local __line __h __cmd
  __line=$(awk 'NF && $0 !~ /^[[:space:]]*#/ {print; exit}' "$1" 2>/dev/null | tr -d '\r')
  __h=${__line%% *}
  case "${#__h}" in
    64) __cmd=sha256sum ;;
    32) __cmd=md5sum ;;
    *) return 1 ;;
  esac
  command -v "$__cmd" >/dev/null 2>&1 || return 1
  printf '%s' "$__cmd"
}

# 解析 manifest 行 -> MANIFEST_HASH / MANIFEST_PATH。
# 接受 "hash  path"（标准）与 "hash *path"（MSYS sha256sum 的 binary 标记）。
_manifest_parse() {
  local __line="$1" __rest
  MANIFEST_HASH=""; MANIFEST_PATH=""
  case "$__line" in *' '*) ;; *) return 1 ;; esac
  MANIFEST_HASH=${__line%% *}
  __rest=${__line#* }
  case "$__rest" in
    ' '*|'*'*) __rest=${__rest#?} ;;
  esac
  MANIFEST_PATH=$__rest
  [ -n "$MANIFEST_HASH" ] && [ -n "$MANIFEST_PATH" ]
}

# 列出应纳入 manifest 的文件（相对路径，LC_ALL=C 排序）。
_manifest_list() {
  ( cd "$1" 2>/dev/null || exit 1
    find . -type f 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r _f; do
      case "$_f" in
        config.conf|clients.allow|portfwd.conf|rules.tsv|demo.conf|manifest.sha256|manifest.id) continue ;;
        # 1.86：WebUI do_save / config-migrate 在模块目录留下的配置备份（用户保存即产生）不纳入发布指纹，
        # 否则“保存一次 → manifest 多几项；之后清理备份 → verify missing”或重新生成把备份打进包。
        config.conf.bak.*|config.conf.bak) continue ;;
        backups|backups/*) continue ;;
        .git|.git/*) continue ;;
        .manifest.sha256.*|manifest.sha256.*|.manifest.id.*|.module.prop.*) continue ;;
      esac
      printf '%s\n' "$_f"
    done )
}

# 统计不在 manifest 里、也不是已知可变/生成文件的"额外文件"；仅信息性，不参与 ok。
_manifest_extra() {
  ( cd "$1" 2>/dev/null || exit 1
    find . -type f 2>/dev/null | sed 's|^\./||' | awk -v mf="$2" '
      BEGIN {
        while ((getline line < mf) > 0) {
          sub(/\r$/, "", line)
          if (line == "" || line ~ /^#/) continue
          pos = index(line, " ")
          if (pos == 0) continue
          rest = substr(line, pos + 1)
          if (substr(rest, 1, 1) == " " || substr(rest, 1, 1) == "*") rest = substr(rest, 2)
          man[rest] = 1
        }
        close(mf)
      }
      {
        p = $0; sub(/\r$/, "", p)
        if (p == "" || p in man) next
        if (p == "config.conf" || p == "clients.allow" || p == "portfwd.conf" || p == "rules.tsv" || p == "demo.conf" || p == "manifest.sha256" || p == "manifest.id") next
        if (p ~ /^config\.conf\.bak\./) next
        if (p ~ /^backups\// || p ~ /^\.git\//) next
        n++
      }
      END { print n + 0 }
    ' )
}

manifest_generate() {
  local __dir="$1" __hasher __build __vc __ts __sha __tmp __n
  [ -d "$__dir" ] || { echo "manifest: 目录不存在: $__dir" >&2; return 1; }
  [ -f "$__dir/module.prop" ] || { echo "manifest: 缺少 $__dir/module.prop" >&2; return 1; }
  __hasher=$(_manifest_detect_hasher) || { echo "manifest: 需要 sha256sum 或 md5sum" >&2; return 1; }

  # ---- buildId ----
  __build=${BUILD_ID:-}
  __build=$(printf '%s' "$__build" | tr -d '\r\n')
  if [ -z "$__build" ]; then
    __vc=$(sed -n 's/^versionCode=//p' "$__dir/module.prop" 2>/dev/null | head -n 1 | tr -d '\r')
    [ -n "$__vc" ] || __vc=dev
    __ts=$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null)
    [ -n "$__ts" ] || __ts=$(date +%Y%m%dT%H%M%SZ 2>/dev/null)
    [ -n "$__ts" ] || __ts=unknown
    __sha=""
    if command -v git >/dev/null 2>&1; then
      __sha=$(git -C "$SELF_ROOT" rev-parse --short HEAD 2>/dev/null | tr -d '\r\n')
    fi
    [ -n "$__sha" ] || __sha=nogit
    __build="${__vc}-${__ts}-${__sha}"
  fi
  case "$__build" in
    *[!A-Za-z0-9._+-]*) echo "manifest: 非法 buildId: [$__build]" >&2; return 1 ;;
  esac

  # ---- 1) 只改暂存区 module.prop：删掉所有旧 buildId= 再追加一行 ----
  __tmp="$__dir/.module.prop.$$"
  awk '!/^buildId=/' "$__dir/module.prop" > "$__tmp" 2>/dev/null || { rm -f "$__tmp"; return 1; }
  printf 'buildId=%s\n' "$__build" >> "$__tmp" || { rm -f "$__tmp"; return 1; }
  mv -f "$__tmp" "$__dir/module.prop" || { rm -f "$__tmp"; return 1; }

  # ---- 2) manifest.id：一行 buildId（便于对照，不参与 manifest 自身的哈希）----
  __tmp="$__dir/.manifest.id.$$"
  printf '%s\n' "$__build" > "$__tmp" || { rm -f "$__tmp"; return 1; }
  mv -f "$__tmp" "$__dir/manifest.id" || { rm -f "$__tmp"; return 1; }

  # ---- 3) manifest.sha256：必须在 buildId 落盘之后算（module.prop 也被覆盖）----
  __tmp="$__dir/.manifest.sha256.$$"
  (
    cd "$__dir" || exit 1
    _manifest_list . | while IFS= read -r _f; do
      _h=$("$__hasher" "$_f" 2>/dev/null) || exit 1
      _h=${_h%% *}
      [ -n "$_h" ] || exit 1
      printf '%s  %s\n' "$_h" "$_f"
    done
  ) > "$__tmp" || { rm -f "$__tmp"; echo "manifest: 生成 manifest.sha256 失败" >&2; return 1; }
  __n=$(wc -l < "$__tmp" 2>/dev/null | tr -d ' ')
  case "$__n" in ''|*[!0-9]*) __n=0 ;; esac
  if [ "$__n" -le 0 ]; then
    rm -f "$__tmp"
    echo "manifest: 没有可纳入 manifest 的文件" >&2
    return 1
  fi
  mv -f "$__tmp" "$__dir/manifest.sha256" || { rm -f "$__tmp"; return 1; }
  echo "manifest: buildId=$__build algo=$__hasher files=$__n -> $__dir/manifest.sha256"
  return 0
}

# 兼容旧 build 没有 tools/state.sh 的回退：尽量用脚本自己旁边的 state.sh。
# 返回 1 表示找不到 state.sh（调用方仍可告警，但不写 integrity.json；周期复核遇到整目录回滚时用）。
_manifest_load_state() {
  local __root="$1"
  MODDIR="$__root"
  if [ -f "$__root/tools/state.sh" ]; then
    . "$__root/tools/state.sh"
    return 0
  fi
  if [ -f "$SELF_DIR/state.sh" ]; then
    . "$SELF_DIR/state.sh"
    return 0
  fi
  return 1
}

# 外部 witness 路径（默认 /data/adb 下；离线测试可用 AH_MANIFEST_WITNESS 改到临时目录）。
_manifest_ext_witness() {
  printf '%s' "${AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected}"
}

# 原子写 witness：同目录临时文件 + mv。成功返回 0；失败清掉临时文件并返回 1。
# 不做 mkdir（调用方用 _manifest_mkdir_parent）。
_manifest_write_witness() {
  local __p="$1" __d="$2" __t
  __t="$__p.$$"
  if printf '%s\n' "$__d" > "$__t" 2>/dev/null && mv -f "$__t" "$__p" 2>/dev/null; then
    chmod 644 "$__p" 2>/dev/null
    return 0
  fi
  rm -f "$__t" 2>/dev/null
  return 1
}

# 建 witness 的父目录（/data/adb 或测试临时目录可能还不存在）。
_manifest_mkdir_parent() {
  local __p="$1" __d
  case "$__p" in
    */*)
      __d=${__p%/*}
      [ -n "$__d" ] || __d=/
      [ -d "$__d" ] || mkdir -p "$__d" 2>/dev/null
      ;;
  esac
  return 0
}

# “已建立基线”标记：external 主副本（默认 /data/adb 下，不随模块目录替换丢失）
# + state 镜像（$AH_STATE_DIR/manifest.baseline）。任一非空即视为建立过基线。
_manifest_baseline_ext() {
  printf '%s' "${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}"
}

# 告警文件：与 conf/service.d/99-auto-hotspot-integrity.sh 同一路径/格式（AH_GUARD_ALERT 覆盖）。
_manifest_alert_path() {
  printf '%s' "${AH_GUARD_ALERT:-/data/adb/auto_hotspot.integrity.alert}"
}

# 追加一行 integrity 告警（append-only；写不进去也绝不影响 verify 的退出码/结果）。
# 格式与 service.d 守卫一致：<ts> ah-integrity reason=... mod=... witness=... expected=... actual=... baseline=...
_manifest_alert() {
  local __reason="$1" __root="$2" __wsrc="$3" __expected="$4" __actual="$5" __base="$6"
  local __alert __ats __aline __adir
  __alert=$(_manifest_alert_path)
  __ats=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null)
  [ -n "$__ats" ] || __ats=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  [ -n "$__ats" ] || __ats=unknown-time
  __aline="$__ats ah-integrity reason=$__reason mod=$__root witness=${__wsrc:-none} expected=${__expected:--} actual=${__actual:--} baseline=${__base:-0}"
  case "$__alert" in
    */*) __adir=${__alert%/*}; [ -n "$__adir" ] || __adir=/ ;;
    *) __adir=. ;;
  esac
  [ -d "$__adir" ] || mkdir -p "$__adir" 2>/dev/null
  printf '%s\n' "$__aline" >> "$__alert" 2>/dev/null
  if command -v log >/dev/null 2>&1; then
    log -t ah-integrity "$__aline" >/dev/null 2>&1
  fi
  return 0
}

_manifest_marker_line() {
  printf 'baseline=1 buildId=%s ts=%s' "${1:-unknown}" "${2:-0}"
}

# verify 通过时补写缺失的 marker（已有就不动；失败只告警，不影响 ok）。
_manifest_ensure_baseline() {
  local __build="$1" __now="$2" __ext __leg __line
  __ext=$(_manifest_baseline_ext)
  __leg="$AH_STATE_DIR/manifest.baseline"
  __line=$(_manifest_marker_line "$__build" "$__now")
  if [ ! -s "$__ext" ]; then
    _manifest_mkdir_parent "$__ext"
    _manifest_write_witness "$__ext" "$__line" || echo "manifest: 警告: 写入基线标记失败: $__ext" >&2
  fi
  if [ ! -s "$__leg" ]; then
    mkdir -p "$AH_STATE_DIR" 2>/dev/null
    _manifest_write_witness "$__leg" "$__line" || echo "manifest: 警告: 写入基线标记失败: $__leg" >&2
  fi
  return 0
}

# bootstrap 显式重建：无论旧 marker 在不在都重写两份（失败只告警；witness 写入成功才调用）。
_manifest_write_baseline() {
  local __build="$1" __now="$2" __ext __leg __line
  __ext=$(_manifest_baseline_ext)
  __leg="$AH_STATE_DIR/manifest.baseline"
  __line=$(_manifest_marker_line "$__build" "$__now")
  _manifest_mkdir_parent "$__ext"
  _manifest_write_witness "$__ext" "$__line" || echo "manifest: 警告: 写入基线标记失败: $__ext" >&2
  mkdir -p "$AH_STATE_DIR" 2>/dev/null
  _manifest_write_witness "$__leg" "$__line" || echo "manifest: 警告: 写入基线标记失败: $__leg" >&2
  return 0
}

manifest_verify() {
  local __root="$1" __mode="${2:-verify}" __manifest __witness_legacy __witness_ext __witness_src __expected __actual="" __hasher __line __tmp
  local __missing=0 __changed=0 __extra=0 __total=0 __hash_err=0 __witness_ok=1 __ok=0
  local __build __now __hlen __cr __changed_awk __reason="" __wrote_ext __wrote_legacy
  local __baseline_ext __baseline_legacy __baseline=0 __have_state=0

  __root=$(cd "$__root" 2>/dev/null && pwd) || { echo "manifest: 目录不存在: $1" >&2; return 1; }
  if _manifest_load_state "$__root"; then __have_state=1; fi
  [ -n "${AH_STATE_DIR:-}" ] || AH_STATE_DIR=/data/local/tmp/ah_state

  __manifest="$__root/manifest.sha256"
  __witness_legacy="$AH_STATE_DIR/manifest.expected"
  __witness_ext=$(_manifest_ext_witness)
  __baseline_ext=$(_manifest_baseline_ext)
  __baseline_legacy="$AH_STATE_DIR/manifest.baseline"
  __witness_src=""
  __expected=""
  # “已建立过基线”标记：external 或 state 镜像任一非空（双 witness 被删时区分首次与丢失）。
  if [ -s "$__baseline_ext" ] || [ -s "$__baseline_legacy" ]; then __baseline=1; fi
  # witness 读取顺序：external 优先；external 缺失/为空才回退 legacy state witness。
  if [ -s "$__witness_ext" ]; then
    __expected=$(tr -d ' \t\r\n' < "$__witness_ext" 2>/dev/null)
    [ -n "$__expected" ] && __witness_src=external
  fi
  if [ -z "$__expected" ] && [ -s "$__witness_legacy" ]; then
    __expected=$(tr -d ' \t\r\n' < "$__witness_legacy" 2>/dev/null)
    [ -n "$__expected" ] && __witness_src=legacy
  fi
  __now=$(date +%s)
  __build=$(sed -n 's/^buildId=//p' "$__root/module.prop" 2>/dev/null | head -n 1 | tr -d '\r')
  [ -n "$__build" ] || __build=unknown
  mkdir -p "$AH_STATE_DIR" 2>/dev/null

  if [ -f "$__manifest" ]; then
    __hasher=$(_manifest_pick_hasher "$__manifest" 2>/dev/null) || __hasher=""
  else
    __hasher=""
  fi

  if [ -z "$__hasher" ]; then
    # 缺 manifest（旧 build）或 manifest 损坏/算法不认识：记 changed=1 作为哨兵。
    __changed=1
    if [ -f "$__manifest" ]; then __reason=invalid_manifest; else __reason=missing_manifest; fi
  else
    __actual=$("$__hasher" "$__manifest" 2>/dev/null) || __actual=""
    __actual=${__actual%% *}
    [ -n "$__actual" ] || __hash_err=1
    case "$__hasher" in
      sha256sum) __hlen=64 ;;
      *) __hlen=32 ;;
    esac
    __cr=$(printf '\r')

    # 一行一次 parse；存在的路径收集到位置参数，最后一次哈希批量算完。
    set --
    while IFS= read -r __line || [ -n "$__line" ]; do
      __line=${__line%"$__cr"}
      case "$__line" in ''|'#'*) continue ;; esac
      if ! _manifest_parse "$__line"; then __changed=$((__changed + 1)); continue; fi
      __total=$((__total + 1))
      case "$MANIFEST_HASH" in *[!0-9a-f]*) __changed=$((__changed + 1)); continue ;; esac
      [ "${#MANIFEST_HASH}" -eq "$__hlen" ] || { __changed=$((__changed + 1)); continue; }
      case "$MANIFEST_PATH" in /*) __changed=$((__changed + 1)); continue ;; esac
      case "/$MANIFEST_PATH/" in */../*) __changed=$((__changed + 1)); continue ;; esac
      if [ -f "$__root/$MANIFEST_PATH" ]; then
        set -- "$@" "$MANIFEST_PATH"
      else
        __missing=$((__missing + 1))
      fi
    done < "$__manifest"

    __tmp="$AH_STATE_DIR/.manifest.verify.$$"
    if : > "$__tmp" 2>/dev/null; then
      if [ "$#" -gt 0 ]; then
        if ! ( cd "$__root" && "$__hasher" "$@" ) > "$__tmp" 2>/dev/null; then
          __hash_err=1
        fi
      fi
      __changed_awk=$(awk '
        function clean(s) { sub(/\r$/, "", s); return s }
        NR == FNR {
          line = clean($0)
          pos = index(line, " ")
          if (pos > 0) {
            rest = substr(line, pos + 1)
            if (substr(rest, 1, 1) == " " || substr(rest, 1, 1) == "*") rest = substr(rest, 2)
            act[rest] = substr(line, 1, pos - 1)
          }
          next
        }
        {
          line = clean($0)
          if (line == "" || line ~ /^#/) next
          pos = index(line, " ")
          if (pos == 0) next
          rest = substr(line, pos + 1)
          if (substr(rest, 1, 1) == " " || substr(rest, 1, 1) == "*") rest = substr(rest, 2)
          e = substr(line, 1, pos - 1)
          if ((rest in act) && act[rest] != e) bad++
        }
        END { print bad + 0 }
      ' "$__tmp" "$__manifest" 2>/dev/null)
      rm -f "$__tmp"
    else
      __changed_awk=0
      __hash_err=1
    fi
    case "$__changed_awk" in ''|*[!0-9]*) __changed_awk=0; __hash_err=1 ;; esac
    __changed=$((__changed + __changed_awk))

    __extra=$(_manifest_extra "$__root" "$__manifest" 2>/dev/null)
    case "$__extra" in ''|*[!0-9]*) __extra=0 ;; esac
  fi

  __witness_ok=1
  if [ "$__mode" = "verify" ] && [ -n "$__expected" ] && [ "$__expected" != "$__actual" ]; then __witness_ok=0; fi
  __ok=1
  [ -n "$__actual" ] || __ok=0
  [ "$__hash_err" -eq 0 ] || __ok=0
  [ "$__missing" -eq 0 ] || __ok=0
  [ "$__changed" -eq 0 ] || __ok=0
  [ "$__witness_ok" -eq 1 ] || __ok=0
  # 1.94：verify 双 witness 缺失/为空 -> 即使文件自洽也 fail-closed（不再静默 TOFU）。
  if [ "$__mode" = "verify" ] && [ -z "$__expected" ]; then __ok=0; fi

  if [ "$__ok" -eq 1 ]; then
    if [ "$__mode" = "bootstrap" ]; then
      # 显式重建基线：自检通过后覆盖双 witness + 双 marker（bootstrap 是明确恢复入口）。
      if [ -n "$__expected" ] && [ "$__expected" != "$__actual" ]; then
        echo "manifest: 注意: bootstrap 忽略旧 witness（expected=$__expected actual=$__actual），按当前自洽树重建基线" >&2
      fi
      __wrote_ext=0; __wrote_legacy=0
      _manifest_mkdir_parent "$__witness_ext"
      _manifest_write_witness "$__witness_ext" "$__actual" && __wrote_ext=1
      mkdir -p "$AH_STATE_DIR" 2>/dev/null
      _manifest_write_witness "$__witness_legacy" "$__actual" && __wrote_legacy=1
      if [ "$__wrote_ext" -eq 1 ] || [ "$__wrote_legacy" -eq 1 ]; then
        __expected="$__actual"
        # 只写成功一份也建立基线（下次 verify 会补另一份）；缺哪份就告警到 stderr。
        [ "$__wrote_ext" -eq 1 ] || echo "manifest: 警告: 外部 witness 写入失败: $__witness_ext" >&2
        [ "$__wrote_legacy" -eq 1 ] || echo "manifest: 警告: legacy witness 写入失败: $__witness_legacy" >&2
        _manifest_write_baseline "$__build" "$__now"
      else
        # 两份都落不了盘：不假装建立了基线（fail closed）。
        __ok=0
        __reason=witness_write_failed
        echo "manifest: 警告: witness 写入失败（external=$__witness_ext legacy=$__witness_legacy）" >&2
      fi
    elif [ "$__witness_src" = "legacy" ] && [ "$__witness_ok" -eq 1 ]; then
      # 升级路径：只有 legacy witness；通过后补写 external（失败只告警，下次 verify 再试）。
      _manifest_mkdir_parent "$__witness_ext"
      _manifest_write_witness "$__witness_ext" "$__actual" \
        || echo "manifest: 警告: 补写外部 witness 失败: $__witness_ext" >&2
    elif [ "$__witness_src" = "external" ] && [ "$__witness_ok" -eq 1 ] && [ ! -s "$__witness_legacy" ]; then
      # external 命中但 legacy 镜像缺失：补写 legacy（best-effort；已有旧值不覆盖）。
      mkdir -p "$AH_STATE_DIR" 2>/dev/null
      _manifest_write_witness "$__witness_legacy" "$__actual" \
        || echo "manifest: 警告: 补写 legacy witness 失败: $__witness_legacy" >&2
    fi
    if [ "$__ok" -eq 1 ]; then
      # 校验通过：补写缺失的基线标记（升级/标记丢失自愈；失败只告警）。
      _manifest_ensure_baseline "$__build" "$__now"
    fi
  fi

  if [ "$__mode" = "verify" ] && [ -z "$__expected" ]; then
    # 1.94：双 witness 缺失/为空 -> 不再静默 TOFU；reason 固定 witness_missing。
    __reason=witness_missing
  elif [ "$__ok" -ne 1 ] && [ -z "$__reason" ]; then
    if [ "$__witness_ok" -ne 1 ]; then
      __reason=witness_mismatch
    elif [ "$__missing" -gt 0 ]; then
      __reason=files_missing
    elif [ "$__changed" -gt 0 ]; then
      __reason=files_changed
    elif [ "$__hash_err" -ne 0 ]; then
      __reason=hash_error
    else
      __reason=verify_failed
    fi
  fi

  if [ "$__ok" -ne 1 ]; then
    _manifest_alert "$__reason" "$__root" "${__witness_src:-none}" "$__expected" "$__actual" "$__baseline"
    if [ "$__reason" = "witness_missing" ]; then
      echo "manifest: 未找到可用 witness：不再自动重建基线（首次部署/恢复请显式运行: sh tools/manifest.sh bootstrap）" >&2
    fi
  fi

  if [ "$__have_state" -eq 1 ] && command -v state_write >/dev/null 2>&1; then
    state_write integrity "ok=$__ok" "expected=$__expected" "actual=$__actual" \
      "missing=$__missing" "changed=$__changed" "extra=$__extra" "checked_ts=$__now" >/dev/null 2>&1
  else
    echo "manifest: 警告: 缺少 tools/state.sh，未写 integrity.json" >&2
  fi

  if [ "$__ok" -eq 1 ]; then
    printf 'manifest %s: ok=1 buildId=%s expected=%s actual=%s missing=0 changed=0 extra=%s total=%s\n' \
      "$__mode" "$__build" "$__expected" "$__actual" "$__extra" "$__total"
    return 0
  fi
  printf 'manifest %s: ok=0 buildId=%s expected=%s actual=%s missing=%s changed=%s extra=%s reason=%s\n' \
    "$__mode" "$__build" "$__expected" "$__actual" "$__missing" "$__changed" "$__extra" "$__reason"
  return 1
}

manifest_status() {
  local __f __ok
  if ! _manifest_load_state "$SELF_ROOT"; then
    echo "integrity: 缺少 tools/state.sh，无法读取状态" >&2
    return 1
  fi
  __f="$AH_STATE_DIR/integrity.json"
  [ -f "$__f" ] || { echo "integrity: 无状态文件 $__f（先运行 manifest.sh verify）" >&2; return 1; }
  __ok=$(state_get "$__f" ok)
  printf 'integrity: ok=%s expected=%s actual=%s missing=%s changed=%s extra=%s checked_ts=%s\n' \
    "$__ok" "$(state_get "$__f" expected)" "$(state_get "$__f" actual)" \
    "$(state_get "$__f" missing)" "$(state_get "$__f" changed)" \
    "$(state_get "$__f" extra)" "$(state_get "$__f" checked_ts)"
  [ "$__ok" = "1" ]
}

# 运行期复核（一次性，供 supervisor / 手工 / watch 用）：成功静默 exit 0；
# 失败时把 verify 的结论打到 stderr（verify 已写 integrity.json + alert）并 exit 1。
manifest_guard() {
  local __root="$1" __out __rc
  __out=$(manifest_verify "$__root" verify 2>&1); __rc=$?
  if [ "$__rc" -ne 0 ]; then printf '%s\n' "$__out" >&2; fi
  return "$__rc"
}

# 周期复核循环（service.sh 后台拉起）：每 interval 秒跑一次 verify；失败由 verify 写
# integrity.json + alert。模块目录消失或卸载标记（默认 /data/local/tmp/auto_hotspot.service.stop）
# 出现后退出。interval<=0 / 非法 -> 立即退出（AH_INTEGRITY_RECHECK_S=0 关闭）。
manifest_watch() {
  local __root="$1" __int="${2:-${AH_INTEGRITY_RECHECK_S:-1800}}"
  local __stop="${AH_INTEGRITY_RECHECK_STOP:-/data/local/tmp/auto_hotspot.service.stop}"
  case "$__int" in ''|*[!0-9]*) return 0 ;; esac
  [ "$__int" -gt 0 ] || return 0
  while :; do
    sleep "$__int" || return 0
    [ -d "$__root" ] || return 0
    [ -e "$__stop" ] && return 0
    manifest_verify "$__root" verify >/dev/null 2>&1 || :
  done
}

# 解析 verify/bootstrap/guard 的 [--root DIR] 到 MANIFEST_ROOT（默认 SELF_ROOT）。
_manifest_parse_root() {
  MANIFEST_ROOT="$SELF_ROOT"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || return 2
        MANIFEST_ROOT="$2"; shift 2 ;;
      --root=*) MANIFEST_ROOT=${1#--root=}; shift ;;
      *) echo "manifest: 未知参数 $1" >&2; return 2 ;;
    esac
  done
  return 0
}

case "${1:-}" in
  generate)
    [ "$#" -eq 2 ] || { usage; exit 2; }
    manifest_generate "$2"; exit $? ;;
  verify)
    shift
    _manifest_parse_root "$@" || { usage; exit 2; }
    manifest_verify "$MANIFEST_ROOT" verify; exit $? ;;
  bootstrap)
    shift
    _manifest_parse_root "$@" || { usage; exit 2; }
    manifest_verify "$MANIFEST_ROOT" bootstrap; exit $? ;;
  guard)
    shift
    _manifest_parse_root "$@" || { usage; exit 2; }
    manifest_guard "$MANIFEST_ROOT"; exit $? ;;
  watch)
    shift
    __root="$SELF_ROOT"; __int=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --root)
          [ "$#" -ge 2 ] || { usage; exit 2; }
          __root="$2"; shift 2 ;;
        --root=*) __root=${1#--root=}; shift ;;
        --interval)
          [ "$#" -ge 2 ] || { usage; exit 2; }
          __int="$2"; shift 2 ;;
        --interval=*) __int=${1#--interval=}; shift ;;
        *) echo "manifest: 未知参数 $1" >&2; usage; exit 2 ;;
      esac
    done
    manifest_watch "$__root" "$__int"; exit $? ;;
  status)
    manifest_status; exit $? ;;
  -h|--help|help)
    usage; exit 0 ;;
  *)
    usage; exit 2 ;;
esac
