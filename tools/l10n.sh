#!/system/bin/sh
# tools/l10n.sh —— 语言相关的收尾工作
#
#   sh tools/l10n.sh lang   打印当前语言（zh|ja|en）
#   sh tools/l10n.sh desc   让模块卡片描述跟随系统语言（写 override.description）
#
# 语言来源：AH_LANG 环境变量 > persist.sys.locale > ro.product.locale > en
MODDIR=$(cd "${0%/*}/.." && pwd)
CACHE=/data/local/tmp/auto_hotspot.lang
KSUD=/data/adb/ksu/bin/ksud

lng_of() {
  case "${AH_LANG:-}" in
    zh|ja|en) echo "$AH_LANG"; return ;;
  esac
  # Android 13+ 用 system_locales（可能有多条，取第一条）；再退到 sys.locale
  loc=$(settings get system system_locales 2>/dev/null | cut -d, -f1 | tr -d ' ')
  case "$loc" in ''|null) loc="" ;; esac
  [ -n "$loc" ] || loc=$(getprop persist.sys.locale 2>/dev/null)
  [ -n "$loc" ] || loc=$(getprop ro.product.locale 2>/dev/null)
  case "$loc" in
    ja*) echo ja ;;
    zh*) echo zh ;;
    *)   echo en ;;
  esac
}

desc_of() {
  case "$1" in
    zh)
      echo "充电+电量+温度+位置条件满足时自动开热点（TetheringManager 路径）；热点内手机固定 192.168.1.1。含 VPN 共享、Material 3 WebUI、桌面图标、常驻状态通知。"
      ;;
    ja)
      echo "充電・残量・温度・位置の条件が揃うと自動でホットスポットを有効化（TetheringManager 経由）。端末は 192.168.1.1 で固定。VPN 共有 / Material 3 WebUI / ホーム画面アイコン / 常駐通知つき。"
      ;;
    *)
      echo "Opens the hotspot automatically when charging, battery, temperature and location all pass (TetheringManager path). Phone keeps 192.168.1.1 inside the hotspot. Ships VPN sharing, a Material 3 WebUI, a home-screen icon and a persistent status notification."
      ;;
  esac
}

L=$(lng_of)
case "${1:-lang}" in
  lang) echo "$L" ;;
  desc)
    [ "$(cat "$CACHE" 2>/dev/null)" = "$L" ] && exit 0
    [ -x "$KSUD" ] || exit 0
    if KSU_MODULE=auto_hotspot "$KSUD" module config set override.description "$(desc_of "$L")" >/dev/null 2>&1; then
      echo "$L" > "$CACHE"
    fi
    ;;
esac
