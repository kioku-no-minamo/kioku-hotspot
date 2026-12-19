#!/system/bin/sh
# 99-auto-hotspot-integrity.sh —— KernelSU service.d 开机完整性守卫（独立于模块目录）
#
# customize.sh 把本模板从模块 conf/service.d/ 复制到 /data/adb/service.d/ 并 chmod 755。
# 它不 source、不执行 /data/adb/modules/auto_hotspot 里的任何代码：即使模块目录被
# KernelSU 整目录换回旧版（没有 tools/manifest.sh）或 manifest.sha256 被删，这份脚本
# 仍会在开机时运行，把当前 manifest.sha256 的摘要和外部 witness 对比并留痕。
#
# 判定（witness = manifest.sha256 文件自身的摘要，与 tools/manifest.sh / customize.sh 一致）：
#   - witness 读取顺序：$EXT（首选 /data/adb/auto_hotspot.manifest.expected）
#                       → $LEGACY（回退 /data/local/tmp/ah_state/manifest.expected）
#     $EXT 只要有非空内容就只看 $EXT，不会因为对不上而回退 $LEGACY（external 优先）。
#   - 期望缺失          -> witness_missing
#   - 模块 manifest 缺失 -> manifest_missing
#   - 摘要不一致         -> manifest_mismatch
#   - 一致              -> 静默退出 0（不写 alert；历史告警保留，不清空）
#
# 1.94 fail-closed（docs/53-witness-hardening.md）：
#   - 退出码：manifest_missing / manifest_mismatch / hasher_missing / “已建立过基线但
#     witness 缺失” -> exit 1；无基线标记的 witness_missing（旧安装/升级迁移路径）-> 仍写
#     alert、exit 0。KernelSU service.d 属 late_start 非阻塞阶段（与启动并行），exit≠0 预期
#     不阻塞开机；退出码供调用方/测试/人工识别（未真机实测，见 docs/53 §6）。
#   - 基线标记（任一非空即视为“已建立过基线”）：
#       external ${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}
#       state 镜像 ${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.baseline
#     customize.sh / manifest.sh bootstrap / verify 通过时写入；uninstall.sh 清理。
#     没有标记 + 双 witness 缺失 = 旧版本升级/尚未安装期建立基线的兼容路径（只告警）。
#     标记只是“基线建立过”的旗标，不是秘密/签名，不防同机 root（root 可把 marker+witness 一起删）。
#
# 告警：一行带时间戳的记录追加到 $ALERT（默认 /data/adb/auto_hotspot.integrity.alert），
#   并尽量 log -t ah-integrity。告警/日志/目录创建失败全部忽略；永不修改模块文件、
#   不杀进程、不阻塞开机。
#
# 环境覆盖（测试/排障用，避免碰 /data/adb）：
#   AH_GUARD_MOD=模块目录            默认 /data/adb/modules/auto_hotspot
#   AH_MANIFEST_WITNESS=外部 witness  默认 /data/adb/auto_hotspot.manifest.expected
#   AH_MANIFEST_BASELINE=外部基线标记 默认 /data/adb/auto_hotspot.manifest.baseline
#   AH_GUARD_LEGACY=legacy witness    未设时用 ${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.expected
#   AH_GUARD_ALERT=告警文件           默认 /data/adb/auto_hotspot.integrity.alert
#   AH_STATE_DIR=state 目录           默认 /data/local/tmp/ah_state（也用于基线标记 state 镜像）

MOD=${AH_GUARD_MOD:-/data/adb/modules/auto_hotspot}
EXT=${AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected}
if [ -n "${AH_GUARD_LEGACY:-}" ]; then
  LEGACY=$AH_GUARD_LEGACY
else
  LEGACY=${AH_STATE_DIR:-/data/local/tmp/ah_state}/manifest.expected
fi
BASE=${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}
if [ -n "${AH_STATE_DIR:-}" ]; then
  BASE_LEGACY=$AH_STATE_DIR/manifest.baseline
elif [ -n "${AH_GUARD_LEGACY:-}" ]; then
  BASE_LEGACY=${AH_GUARD_LEGACY%/*}/manifest.baseline
else
  BASE_LEGACY=/data/local/tmp/ah_state/manifest.baseline
fi
ALERT=${AH_GUARD_ALERT:-/data/adb/auto_hotspot.integrity.alert}
MANIFEST=$MOD/manifest.sha256

WSRC=none
EXPECTED=""
ACTUAL=""
BASELINE=0
if [ -s "$BASE" ] || [ -s "$BASE_LEGACY" ]; then BASELINE=1; fi

# 只追加告警 + 尽量写 logcat；不返回失败，告警写不进去也不影响退出码。
_ah_alert() {
  _ar=$1
  _ats=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null)
  [ -n "$_ats" ] || _ats=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  [ -n "$_ats" ] || _ats=unknown-time
  _aline="$_ats ah-integrity reason=$_ar mod=$MOD witness=$WSRC expected=${EXPECTED:--} actual=${ACTUAL:--} baseline=$BASELINE"
  _adir=${ALERT%/*}
  [ "$_adir" = "$ALERT" ] && _adir=.
  [ -d "$_adir" ] || mkdir -p "$_adir" 2>/dev/null
  # 单行、单次 O_APPEND 写入（< PIPE_BUF）；多进程并发也不至于互相覆盖。
  printf '%s\n' "$_aline" >> "$ALERT" 2>/dev/null
  if command -v log >/dev/null 2>&1; then
    log -t ah-integrity "$_aline" >/dev/null 2>&1
  fi
  return 0
}

# ---- 1) 期望 witness：EXT 优先，空/缺失才回退 LEGACY ----
if [ -s "$EXT" ]; then
  EXPECTED=$(tr -d ' \t\r\n' < "$EXT" 2>/dev/null)
  [ -n "$EXPECTED" ] && WSRC=external
fi
if [ -z "$EXPECTED" ] && [ -s "$LEGACY" ]; then
  EXPECTED=$(tr -d ' \t\r\n' < "$LEGACY" 2>/dev/null)
  [ -n "$EXPECTED" ] && WSRC=legacy
fi
if [ -z "$EXPECTED" ]; then
  _ah_alert witness_missing
  # 只有“已建立过基线”才 fail-closed；无标记的旧安装/升级路径保持 exit 0（仍留 alert）。
  if [ "$BASELINE" = "1" ]; then exit 1; fi
  exit 0
fi

# ---- 2) 模块 manifest.sha256 是否还在 ----
if [ ! -f "$MANIFEST" ]; then
  _ah_alert manifest_missing
  exit 1
fi

# ---- 3) 选哈希命令：期望是 32 位 md5 摘要就用 md5sum，否则 sha256sum 优先、md5sum 兜底 ----
HASHER=""
if [ ${#EXPECTED} -eq 32 ]; then
  for _h in md5sum sha256sum; do
    if command -v "$_h" >/dev/null 2>&1; then HASHER=$_h; break; fi
  done
else
  for _h in sha256sum md5sum; do
    if command -v "$_h" >/dev/null 2>&1; then HASHER=$_h; break; fi
  done
fi
if [ -z "$HASHER" ]; then
  _ah_alert hasher_missing
  exit 1
fi

ACTUAL=$("$HASHER" "$MANIFEST" 2>/dev/null)
ACTUAL=${ACTUAL%% *}
ACTUAL=$(printf '%s' "$ACTUAL" | tr -d ' \t\r\n')

if [ -n "$ACTUAL" ] && [ "$ACTUAL" = "$EXPECTED" ]; then
  exit 0
fi

_ah_alert manifest_mismatch
exit 1
