#!/system/bin/sh
# tests/test_companion_rebrand.sh —— 2.04：桌面组件包名/应用名/About 品牌
#   package com.m.autohotspot → com.kiokunominamo.autohotspot；应用名 kioku hotspot；
#   About：kioku hotspot / 副标题 An Auto Hotspot Trigger.
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

MAN="$ROOT/companion/AndroidManifest.xml"
MC=$(cat "$MAN"); APPC=$(cat "$ROOT/webui/src/app.js"); APIC=$(cat "$ROOT/webroot/api.sh")
NOTIFY=$(cat "$ROOT/tools/notify.sh"); PIN=$(cat "$ROOT/tools/pin.sh")
CUST=$(cat "$ROOT/customize.sh"); UNIN=$(cat "$ROOT/uninstall.sh")
TUN=$(cat "$ROOT/tunshare.sh"); PROXY=$(cat "$ROOT/tools/proxy_keepalive.sh"); STAB=$(cat "$ROOT/tools/stabilityd.sh")

echo "== 1. AndroidManifest / 源码包路径 =="
t_contains 'package="com.kiokunominamo.autohotspot"' "$MC" "manifest package 新包名"
t_contains 'com.kiokunominamo.autohotspot.STATUS' "$MC" "STATUS action 新包名"
t_contains 'com.kiokunominamo.autohotspot.CANCEL' "$MC" "CANCEL action 新包名"
t_not_contains 'com.m.autohotspot' "$MC" "manifest 无旧包名"
t_file "$ROOT/companion/src/com/kiokunominamo/autohotspot/OpenUiActivity.java" "Java 源目录迁到 com/kiokunominamo/autohotspot"
t_eq "$([ -d "$ROOT/companion/src/com/m" ] && echo old || echo none)" "none" "旧 com/m 目录已移除"
for j in ActionReceiver Notify OpenUiActivity PinActivity PinHelper Shell StatusReceiver StatusService; do
  t_contains 'package com.kiokunominamo.autohotspot;' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/$j.java")" "$j package 新包名"
done
t_contains 'ACTION_STATUS = "com.kiokunominamo.autohotspot.STATUS"' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/StatusReceiver.java")" "StatusReceiver 常量新包名"
t_contains 'ACTION_CANCEL = "com.kiokunominamo.autohotspot.CANCEL"' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/StatusReceiver.java")" "CANCEL 常量新包名"
t_contains 'MODULE_NAME = "kioku hotspot"' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/Shell.java")" "Shell MODULE_NAME = kioku hotspot"

echo "== 2. 应用名 / 快捷方式名 / 构建 =="
for loc in values values-zh values-ja; do
  SC=$(cat "$ROOT/companion/res/$loc/strings.xml")
  t_contains '<string name="app_name">kioku hotspot</string>' "$SC" "$loc app_name=kioku hotspot"
  t_contains '<string name="shortcut_short">kioku hotspot</string>' "$SC" "$loc shortcut_short"
  t_contains '<string name="shortcut_long">kioku hotspot WebUI</string>' "$SC" "$loc shortcut_long"
done
t_contains '-dname "CN=kioku hotspot' "$(cat "$ROOT/companion/build.sh")" "keytool dname 新品牌"
t_not_contains '自动热点' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/OpenUiActivity.java")" "OpenUi toast 无旧中文名"
t_not_contains '自动热点' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/PinActivity.java")" "PinActivity 无旧中文名"
t_contains 'kioku hotspot' "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/OpenUiActivity.java")" "OpenUi toast 用新名"

echo "== 3. 模块侧包名消费方（通知/固定/共享/过滤/卸载） =="
t_contains 'PKG=com.kiokunominamo.autohotspot' "$NOTIFY" "notify.sh PKG 新包名"
t_not_contains 'com.m.autohotspot' "$NOTIFY" "notify.sh 无旧包名"
t_contains 'com.kiokunominamo.autohotspot/.PinActivity' "$PIN" "pin.sh 新包名"
t_not_contains 'com.m.autohotspot' "$PIN" "pin.sh 无旧包名"
t_contains 'SB_COMPANION_PKG=com.kiokunominamo.autohotspot' "$TUN" "tunshare 默认 companion 新包名"
t_contains 'SB_COMPANION_PKG=${SB_COMPANION_PKG:-com.kiokunominamo.autohotspot}' "$TUN" "tunshare fallback 新包名"
t_contains 'com.kiokunominamo.autohotspot' "$PROXY" "proxy_keepalive 过滤新包名"
t_contains 'com.kiokunominamo.autohotspot' "$STAB" "stabilityd 过滤新包名"
t_contains 'package:com.kiokunominamo.autohotspot' "$(cat "$ROOT/tests/test_vpn_absent.sh")" "test_vpn_absent 假 pm 输出新包名"
t_contains 'PKG=com.kiokunominamo.autohotspot' "$CUST" "customize PKG 新包名"
t_contains 'LEGACY_PKG=com.m.autohotspot' "$CUST" "customize 保留旧包 legacy 清理"
t_contains 'pm uninstall "$LEGACY_PKG"' "$CUST" "customize 升级时卸载旧包"
t_contains 'for _ah_pkg in com.kiokunominamo.autohotspot com.m.autohotspot; do' "$UNIN" "uninstall 清理新旧两包"
t_not_contains 'com.m.autohotspot' "$TUN" "tunshare 无旧包名"

echo "== 4. About：kioku hotspot + 副标题 An Auto Hotspot Trigger. =="
t_contains 'name=kioku hotspot' "$(cat "$ROOT/module.prop")" "module.prop name=kioku hotspot"
t_contains 'kv tagline "An Auto Hotspot Trigger."' "$APIC" "api about 返回 tagline"
t_contains "a.name || 'kioku hotspot'" "$APPC" "About 名称回退 kioku hotspot"
t_contains "a.tagline || 'An Auto Hotspot Trigger.'" "$APPC" "About 副标题回退 An Auto Hotspot Trigger."
t_contains "name: 'kioku hotspot', tagline: 'An Auto Hotspot Trigger.'" "$APPC" "DEMO_ABOUT 新 name/tagline"
t_not_contains '充电 + 电量 + 温度 + 围栏全满足才开热点' "$APPC" "About 旧中文描述已替换为副标题"
BUNDLE=$(ls "$ROOT"/webroot/assets/index-*.js 2>/dev/null | head -1)
t_contains 'An Auto Hotspot Trigger.' "$(cat "$BUNDLE" 2>/dev/null)" "构建 bundle 含副标题"
t_contains 'kioku hotspot' "$(cat "$BUNDLE" 2>/dev/null)" "构建 bundle 含新名"
t_contains 'kioku hotspot' "$(cat "$ROOT/tools/ui.sh")" "tools/ui.sh 名称回退"

echo "== 5. 语法 / 旧包只在 legacy 清理处 =="
for f in customize.sh uninstall.sh tools/notify.sh tools/pin.sh tools/ui.sh tools/proxy_keepalive.sh tools/stabilityd.sh tunshare.sh webroot/api.sh; do
  sh -n "$ROOT/$f" 2>/dev/null; t_eq "$?" "0" "sh -n $f"
done
t_eq "$(printf '%s\n' "$CUST" "$UNIN" "$PROXY" "$STAB" | grep -c 'com\.m\.autohotspot')" "5" "旧包名只保留在 legacy 清理/过滤（customize 2 + uninstall 1 + proxy 1 + stabilityd 1）"
t_eq "$(ls "$ROOT"/webroot/assets/index-*.js 2>/dev/null | wc -l | tr -d ' \t\r')" "1" "webroot 只保留一个当前 bundle"

t_summary
