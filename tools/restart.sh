#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 模块重启即退出展示模式（它只该是临时的演示状态）
rm -f /data/local/tmp/ah_demo
# 重启守护：现在只是 tools/supervisor.sh 的薄包装。
#   代码指纹变了 / --all  → supervisor stop + start（supervisor 新代码 + 所有子进程重载）
#   指纹没变            → supervisor restart daemon（只重启 daemon，不触发 fail-open）
#   supervisor 没在跑    → supervisor start
# 用法：su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh [--all]'
MODDIR=$(cd "${0%/*}/.." && pwd)
SUP="$MODDIR/tools/supervisor.sh"
PIDF=/data/local/tmp/auto_hotspot.pid
CODEFP=/data/local/tmp/auto_hotspot.codefp
LOG=/data/local/tmp/auto_hotspot.log

# 只认真正跑 daemon.sh 的 PID；PID 文件可能被复用成别的进程
is_daemon() {
  local p="$1"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$p" ] || return 1
  case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac
}

OLD=$(cat "$PIDF" 2>/dev/null)
is_daemon "$OLD" || OLD=""

# 清空状态键与温度历史，让重启后首轮输出一次当前快照（与旧版一致）
rm -rf /data/local/tmp/auto_hotspot.state
rm -f /data/local/tmp/auto_hotspot.diehist

# 重启也必须加载新的 stabilityd/tunshare/netwatch/cpuwatch 代码 —— 但只在代码真的变了的时候。
# 2026-12-15：以前每次重启都杀掉这一串长驻进程 → stabilityd 重新探测之前先 fail-open
# → 客户端断 ~17s。现在按代码指纹判断：没变就只重启 daemon（不触发 fail-open）。
# 想强制把长驻进程也重启：restart.sh --all
# 1.78：ah-netd（Go 事件守护）也是代码的一部分；只换二进制时也要触发全量重启。
fp_now=$( { cat "$MODDIR"/*.sh "$MODDIR"/tools/*.sh 2>/dev/null; cat "$MODDIR/bin/ah-netd" 2>/dev/null; } | md5sum 2>/dev/null | cut -d' ' -f1)
fp_old=$(cat "$CODEFP" 2>/dev/null)
RESTART_LONG=0
[ "$fp_now" != "$fp_old" ] && RESTART_LONG=1
[ "${1:-}" = "--all" ] && RESTART_LONG=1

if ! sh "$SUP" status >/dev/null 2>&1; then
  echo "supervisor not running; starting it"
  sh "$SUP" start
  [ -n "$fp_now" ] && printf '%s\n' "$fp_now" > "$CODEFP"
elif [ "$RESTART_LONG" = "1" ]; then
  echo "code changed (or --all): restarting supervisor and all children"
  sh "$SUP" stop
  sh "$SUP" start
  [ -n "$fp_now" ] && printf '%s\n' "$fp_now" > "$CODEFP"
else
  echo "code unchanged: restarting daemon only (stabilityd/tunshare/netwatch stay up)"
  sh "$SUP" restart daemon
fi

# 轮询等新的 daemon pid 文件（最多 10s）。守护启动时要发通知/读状态，3 秒可能不够。
i=0
NEW=""
while [ "$i" -lt 40 ]; do
  NEW=$(cat "$PIDF" 2>/dev/null)
  if is_daemon "$NEW" && [ "$NEW" != "$OLD" ]; then break; fi
  sleep 0.25
  i=$((i+1))
done
if is_daemon "$NEW" && [ "$NEW" != "$OLD" ]; then
  echo "已启动，PID $NEW"
else
  echo "启动失败，请查看 $LOG"
  exit 1
fi
exit 0
