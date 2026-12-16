#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 模块重启即退出展示模式（它只该是临时的演示状态）
rm -f /data/local/tmp/ah_demo
# 重启守护：TERM -> 最多等 3s -> 仍存活则 kill -9 -> 拉新实例
# 用法：su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'
MODDIR=$(cd "${0%/*}/.." && pwd)
PIDF=/data/local/tmp/auto_hotspot.pid

# 只认真正跑 daemon.sh 的 PID；PID 文件可能被复用成别的进程
is_daemon() {
  local p="$1"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$p" ] || return 1
  case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'auto_hotspot/daemon.sh'*) true;; *) false;; esac
}

if [ -f "$PIDF" ]; then
  OLD=$(cat "$PIDF" 2>/dev/null)
  if is_daemon "$OLD"; then
    echo "停止旧实例 PID $OLD"
    kill "$OLD" 2>/dev/null
    i=0
    while is_daemon "$OLD" && [ "$i" -lt 3 ]; do sleep 1; i=$((i+1)); done
    if is_daemon "$OLD"; then
      echo "TERM 未及时生效（守护可能正阻塞在 sleep），强制 kill -9"
      kill -9 "$OLD" 2>/dev/null
      sleep 1
    fi
  fi
fi

rm -f "$PIDF"
# 清空状态键与温度历史，让重启后首轮输出一次当前快照
rm -rf /data/local/tmp/auto_hotspot.state
rm -f /data/local/tmp/auto_hotspot.diehist

# 重启也必须加载新的 stabilityd/tunshare/netwatch 代码 —— 但只在代码真的变了的时候。
# 2026-12-15：以前每次重启都杀掉这一串长驻进程 → stabilityd 重新探测之前先 fail-open
# → 客户端断 ~17s。现在按代码指纹判断：没变就只重启 daemon（不触发 fail-open）。
# 想强制把长驻进程也重启：restart.sh --all
CODEFP=/data/local/tmp/auto_hotspot.codefp
fp_now=$(cat "$MODDIR"/*.sh "$MODDIR"/tools/*.sh 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1)
fp_old=$(cat "$CODEFP" 2>/dev/null)
RESTART_LONG=0
[ "$fp_now" != "$fp_old" ] && RESTART_LONG=1
[ "${1:-}" = "--all" ] && RESTART_LONG=1
if [ "$RESTART_LONG" = "1" ]; then
  # 重启也必须加载新的 stabilityd/tunshare/netwatch 代码，而不只是 daemon
  [ -f "$MODDIR/tools/stabilityd-guard.sh" ] && sh "$MODDIR/tools/stabilityd-guard.sh" stop >/dev/null 2>&1
  [ -f "$MODDIR/tools/netwatch.sh" ] && sh "$MODDIR/tools/netwatch.sh" stop >/dev/null 2>&1
  TP=$(cat /data/local/tmp/tunshare.pid 2>/dev/null)
  if [ -n "$TP" ] && case "$(cat "/proc/$TP/cmdline" 2>/dev/null | tr '\0' ' ')" in *"tunshare"*) true;; *) false;; esac; then
    kill "$TP" 2>/dev/null
  fi
  rm -f /data/local/tmp/tunshare.pid
  [ -n "$fp_now" ] && printf '%s\n' "$fp_now" > "$CODEFP"
else
  echo "code unchanged: restarting daemon only (stabilityd/tunshare/netwatch stay up)"
fi

setsid "$MODDIR/daemon.sh" </dev/null >/dev/null 2>&1 &
# 轮询等 pid 文件（最多 10s）。守护启动时要发通知/读状态，3 秒可能不够。
i=0
NEW=""
while [ "$i" -lt 40 ]; do
  NEW=$(cat "$PIDF" 2>/dev/null)
  is_daemon "$NEW" && break
  sleep 0.25
  i=$((i+1))
done
if is_daemon "$NEW"; then
  # 别写成 `[ -x … ] && setsid … &`：&& 和 & 的优先级在 mksh 里容易读错，
  # 一旦 netwatch（常驻循环）落成前台，restart.sh 会永远不返回，
  # 进而把 demo.sh off 和调用它的 ssh 会话一起挂死（实测挂过 15 小时）。
  if [ -x "$MODDIR/tools/netwatch.sh" ]; then
    setsid "$MODDIR/tools/netwatch.sh" </dev/null >/dev/null 2>&1 &
  fi
  echo "已启动，PID $NEW"
else
  echo "启动失败，请查看 /data/local/tmp/auto_hotspot.log"
  exit 1
fi
exit 0
