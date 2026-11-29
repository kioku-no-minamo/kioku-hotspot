#!/system/bin/sh
# tools/backup.sh —— 一键备份 / 恢复配置
#
# 备份内容：config.conf、clients.allow、portfwd.conf、module.prop（版本信息）
# 注意：config.conf 含精确坐标与热点密码，备份包请自行妥善保管。
#
# 用法：backup.sh backup [输出路径]     默认 /data/local/tmp/ah_backup_<时间>.tar.gz
#       backup.sh restore <备份文件>
#       backup.sh list
MODDIR=$(cd "${0%/*}/.." && pwd)
LOG=/data/local/tmp/auto_hotspot.log
log() { echo "[$(date '+%m-%d %H:%M:%S')] [backup] $*" >> "$LOG"; }

FILES="config.conf clients.allow portfwd.conf module.prop"

do_backup() {
  local dest="$1"
  [ -n "$dest" ] || dest="/data/local/tmp/ah_backup_$(date +%Y%m%d_%H%M%S).tar.gz"
  local tmp members=""
  tmp=$(mktemp -d 2>/dev/null || echo /data/local/tmp/ah_bk_tmp)
  mkdir -p "$tmp"

  for f in $FILES; do
    [ -f "$MODDIR/$f" ] && { cp -f "$MODDIR/$f" "$tmp/$f"; members="$members $f"; }
  done
  [ -z "$members" ] && { echo "没有可备份的文件" >&2; exit 1; }

  {
    echo "# Auto Hotspot 配置备份"
    echo "date=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "version=$(grep -m1 '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2-)"
    echo "files=$members"
  } > "$tmp/MANIFEST.txt"

  ( cd "$tmp" && tar -czf "$dest" . ) 2>/dev/null || { echo "打包失败" >&2; rm -rf "$tmp"; exit 1; }
  rm -rf "$tmp"
  chmod 600 "$dest" 2>/dev/null
  log "backed up $members -> $dest"
  echo "已备份：$members"
  echo "文件：$dest"
  echo "⚠ 内含精确坐标与热点密码，请妥善保管"
}

do_restore() {
  local src="$1"
  [ -n "$src" ] || { echo "用法: backup.sh restore <备份文件>" >&2; exit 2; }
  [ -f "$src" ] || { echo "找不到文件: $src" >&2; exit 2; }

  local tmp; tmp=$(mktemp -d 2>/dev/null || echo /data/local/tmp/ah_rs_tmp)
  rm -rf "$tmp"; mkdir -p "$tmp"
  tar -xzf "$src" -C "$tmp" 2>/dev/null || { echo "解包失败（不是有效的备份？）" >&2; exit 1; }

  # 只接受白名单文件名，避免压缩包里的意外文件覆盖模块
  local need_restore="" f
  for f in $FILES; do
    [ -f "$tmp/$f" ] && need_restore="$need_restore $f"
  done
  [ -z "$need_restore" ] && { echo "备份里没有可恢复的文件" >&2; rm -rf "$tmp"; exit 1; }

  # 先备份当前配置
  local bak="/data/local/tmp/ah_restore_before_$(date +%Y%m%d_%H%M%S)"
  mkdir -p "$bak"
  for f in $FILES; do [ -f "$MODDIR/$f" ] && cp -f "$MODDIR/$f" "$bak/"; done

  for f in $need_restore; do
    cp -f "$tmp/$f" "$MODDIR/$f"
    case "$f" in
      *.conf|*.allow) chmod 600 "$MODDIR/$f" 2>/dev/null ;;
      *) chmod 644 "$MODDIR/$f" 2>/dev/null ;;
    esac
  done
  rm -rf "$tmp"

  log "restored from $src: $need_restore (previous config saved to $bak)"
  echo "已恢复:$need_restore"
  echo "恢复前的配置已另存: $bak"
  echo
  echo "配置已变更，重启守护后生效："
  echo "  ah restart"
}

do_list() {
  echo "可用的备份文件："
  ls -1t /data/local/tmp/ah_backup_*.tar.gz 2>/dev/null | head -20 | while read -r f; do
    printf "  %-50s %s\n" "$f" "$(du -h "$f" 2>/dev/null | cut -f1)"
  done || echo "  （无）"
}

case "$1" in
  backup)  do_backup "$2" ;;
  restore) do_restore "$2" ;;
  list)    do_list ;;
  *)
    echo "用法: backup.sh backup [路径] | restore <文件> | list" >&2
    exit 2 ;;
esac
