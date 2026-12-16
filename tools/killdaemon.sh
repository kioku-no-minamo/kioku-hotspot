#!/system/bin/sh
# 精确匹配 daemon.sh 的 cmdline，杀掉所有实例（不会误杀执行本脚本的 shell）
for d in /proc/[0-9]*; do
  p=${d#/proc/}
  [ "$p" = "$$" ] && continue
  cmd=$(cat "$d/cmdline" 2>/dev/null | tr '\0' ' ') || continue
  case "$cmd" in
    *auto_hotspot/daemon.sh*)
      echo "kill -9 $p"
      kill -9 "$p" 2>/dev/null
      ;;
  esac
done
rm -f /data/local/tmp/auto_hotspot.pid
