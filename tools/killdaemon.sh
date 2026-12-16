#!/system/bin/sh
# 兼容入口：daemon 现在由 tools/supervisor.sh 统一监督；单独 kill daemon 会在 1 秒内被
# supervisor 重新拉起。所以这里等价于停止整个 supervisor（daemon 和所有常驻子进程）。
# 不要再按 /proc 扫 cmdline 杀 daemon —— 那既杀不掉 supervisor，也会留下孤儿/竞态。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
MODDIR=$(cd "${0%/*}/.." && pwd)
exec sh "$MODDIR/tools/supervisor.sh" stop
