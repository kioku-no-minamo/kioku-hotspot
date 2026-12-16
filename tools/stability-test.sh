#!/system/bin/sh
# tools/stability-test.sh —— 兼容入口：老名字，薄包装到 tools/drill.sh（docs/27 §P1-9）
#
# 旧的 9 项检查（killall sing-box 等）已全部迁移到 tools/drill.sh：
#   - 不再 killall sing-box；只操作 cmdline/starttime 校验过的模块 pid；
#   - 增加客户端视角 DNS/路由/HTTP 断言、SIGSTOP 场景与全局 trap 恢复。
#
# 用法与 drill.sh 完全一致：
#   sh tools/stability-test.sh --list
#   sh tools/stability-test.sh --yes                 # 全部场景（含 vpn-absent）
#   sh tools/stability-test.sh --yes dns-freeze      # 指定场景
#
# 没有 --yes 会被 drill.sh 拒绝（退出码 2）并打印场景列表 —— 这里不再有第二套门禁。

case "$0" in
  */*) MODDIR=$(cd "${0%/*}/.." && pwd) ;;
  *)   MODDIR=$(cd .. 2>/dev/null && pwd) ;;
esac
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/auto_hotspot

exec sh "$MODDIR/tools/drill.sh" "$@"
