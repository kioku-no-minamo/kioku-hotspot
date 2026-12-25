#!/system/bin/sh
# tests/test_force_controls.sh —— 2.08：Force Mode 定时 / 倒计时 / 通知节流 / WebUI
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_force208.$$"
rm -rf "$WORK"; mkdir -p "$WORK/tmp" "$WORK/mod/tools" "$WORK/mod/webroot" "$WORK/bin"
trap 'rm -rf "$WORK"' EXIT INT TERM

FS="$ROOT/tools/force-schedule.sh"
FA="$ROOT/tools/forceap.sh"
N="$ROOT/tools/notify.sh"
APP="$ROOT/webui/src/app.js"

echo "== 1. force-schedule.sh：时段匹配 =="
_m=$(sh "$FS" match "07:00-09:00,22:00-23:30" "08:00"); _r=$?
t_eq "$_r|$_m" "0|07:00-09:00" "多时段命中第一段"
_m=$(sh "$FS" match "07:00-09:00,22:00-23:30" "22:30"); _r=$?
t_eq "$_r|$_m" "0|22:00-23:30" "多时段命中第二段"
sh "$FS" match "07:00-09:00,22:00-23:30" "12:00" >/dev/null 2>&1
t_eq "$?" "1" "时段外不命中"
sh "$FS" match "07:00-09:00,22:00-23:30" "09:00" >/dev/null 2>&1
t_eq "$?" "1" "结束边界不含（09:00 已结束）"
sh "$FS" match "07:00-09:00,22:00-23:30" "07:00" >/dev/null 2>&1
t_eq "$?" "0" "开始边界包含（07:00 已开始）"
_m=$(sh "$FS" match "22:00-02:00" "01:00"); _r=$?
t_eq "$_r|$_m" "0|22:00-02:00" "跨午夜：01:00 命中"
sh "$FS" match "22:00-02:00" "12:00" >/dev/null 2>&1
t_eq "$?" "1" "跨午夜：中午不命中"
sh "$FS" match "00:00-24:00" "23:59" >/dev/null 2>&1
t_eq "$?" "0" "00:00-24:00 全天命中"
_m=$(sh "$FS" match "07:00-09:00，12:00-13:00" "12:30"); _r=$?
t_eq "$_r|$_m" "0|12:00-13:00" "支持中文逗号分隔"
_m=$(sh "$FS" match "07:00-09:00 12:00-13:00" "08:15"); _r=$?
t_eq "$_r|$_m" "0|07:00-09:00" "支持空白分隔（与前端口径一致）"
sh "$FS" match "07:00-09:00" "25:00" >/dev/null 2>&1
t_eq "$?" "2" "非法当前时间 → exit 2"
sh "$FS" match "25:00-26:00" "12:00" >/dev/null 2>&1
t_eq "$?" "2" "非法时段 → exit 2"
sh "$FS" match "08:00-08:00" "12:00" >/dev/null 2>&1
t_eq "$?" "2" "起止相同非法"
sh "$FS" match "" "12:00" >/dev/null 2>&1
t_eq "$?" "1" "空时段不命中"

echo "== 2. force-schedule.sh tick：自动开/关 / 手动不干扰 / 倒计时到期 =="
T="$WORK/tmp/sched"; mkdir -p "$T"
tick_sched() { # epoch hm enable ranges
  AH_TMP_DIR="$T" FORCE_NOW_EPOCH="$1" FORCE_NOW_HM="$2" FORCE_SCHEDULE_ENABLE="$3" FORCE_SCHEDULE_RANGES="$4" \
    sh "$FS" tick >/dev/null 2>&1
}
tick_sched 1000 08:00 1 "07:00-09:00,22:00-23:30"
t_file "$T/auto_hotspot.force" "时段内：自动创建 FORCE 标记"
t_eq "$(cat "$T/auto_hotspot.force_src" 2>/dev/null)" "schedule" "来源写入 schedule"
t_not_contains "$(ls "$T" 2>/dev/null)" "force_until" "定时开启不写倒计时"
t_contains "force schedule: auto-enabled during 07:00-09:00" "$(cat "$T/auto_hotspot.log" 2>/dev/null)" "日志记录定时开启"
# 同一时段内手动退出后不每轮重拉（只在进入时段边沿自动开启）
rm -f "$T/auto_hotspot.force" "$T/auto_hotspot.force_src"
tick_sched 1002 08:30 1 "07:00-09:00,22:00-23:30"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)" "0" "同一时段内手动退出后不每轮重新拉起"
tick_sched 1010 09:00 1 "07:00-09:00,22:00-23:30"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)" "0" "离开时段：不创建 schedule 强制"
tick_sched 1011 22:05 1 "07:00-09:00,22:00-23:30"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)|$(cat "$T/auto_hotspot.force_src" 2>/dev/null)" "1|schedule" "进入下一个时段：再次自动开启"
tick_sched 1012 23:40 1 "07:00-09:00,22:00-23:30"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)" "0" "离开时段：自动删除 schedule 强制"
t_contains "force schedule: auto-disabled" "$(cat "$T/auto_hotspot.log" 2>/dev/null)" "日志记录定时退出"

# 手动强制不受时段结束影响
tick_sched 2000 08:00 1 "07:00-09:00"
t_eq "$(cat "$T/auto_hotspot.force_src" 2>/dev/null)" "schedule" "重新进入时段=schedule"
: > "$T/auto_hotspot.force"; printf 'manual\n' > "$T/auto_hotspot.force_src"
tick_sched 2010 12:00 1 "07:00-09:00"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)|$(cat "$T/auto_hotspot.force_src" 2>/dev/null)" "1|manual" "时段外：手动强制保留"

# 关闭计划功能：schedule 强制退出
tick_sched 2020 08:00 1 "07:00-09:00"
: > "$T/auto_hotspot.force"; printf 'schedule\n' > "$T/auto_hotspot.force_src"
tick_sched 2030 08:00 0 "07:00-09:00"
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)" "0" "关闭 FORCE_SCHEDULE_ENABLE：schedule 强制退出"

# 倒计时：未到期保留，到期自动退出
T="$WORK/tmp/until"; mkdir -p "$T"
: > "$T/auto_hotspot.force"; printf 'manual\n' > "$T/auto_hotspot.force_src"; printf '2000\n' > "$T/auto_hotspot.force_until"
tick_sched 1999 12:00 0 ""
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)" "1" "倒计时未到期：仍强制"
tick_sched 2000 12:00 0 ""
t_eq "$(test -f "$T/auto_hotspot.force" && echo 1 || echo 0)|$(test -f "$T/auto_hotspot.force_until" && echo 1 || echo 0)" "0|0" "倒计时到期：删除 force/until"
t_contains "force mode auto-disabled (countdown expired)" "$(cat "$T/auto_hotspot.log" 2>/dev/null)" "日志记录倒计时到期"

echo "== 3. 后端接线与配置键（静态） =="
DM=$(cat "$ROOT/daemon.sh")
t_contains 'force-schedule.sh" tick' "$DM" "daemon 每轮在 daphase 前调用 force-schedule tick"
_p=$(printf '%s\n' "$DM" | grep -n 'force-schedule.sh" tick' | head -1 | cut -d: -f1)
_d=$(printf '%s\n' "$DM" | grep -n '^  # daphase-begin' | head -1 | cut -d: -f1)
[ "$_p" -lt "$_d" ] 2>/dev/null
t_zero $? "force-schedule tick 在 daphase-begin 之前"
t_contains 'FORCE_UNTIL' "$(cat "$FA")" "forceap 写 force_until"
t_contains 'on [seconds]' "$(cat "$FA")" "forceap 用法含 on [seconds]"
t_contains 'force_until' "$(cat "$ROOT/webroot/api.sh")" "api status 暴露 force_until"
t_contains 'force_left' "$(cat "$ROOT/webroot/api.sh")" "api status 暴露 force_left"
t_contains 'FORCE_DURATION_PICKER	bool	0|1	0	' "$(cat "$ROOT/conf/config.schema.tsv")" "TSV：FORCE_DURATION_PICKER 默认关"
t_contains 'FORCE_SCHEDULE_ENABLE	bool	0|1	0	' "$(cat "$ROOT/conf/config.schema.tsv")" "TSV：FORCE_SCHEDULE_ENABLE 默认关"
t_contains 'FORCE_SCHEDULE_RANGES	string	-' "$(cat "$ROOT/conf/config.schema.tsv")" "TSV：FORCE_SCHEDULE_RANGES 为空默认"
t_contains 'FORCE_DURATION_PICKER=0' "$(cat "$ROOT/config.conf.example")" "example：询问默认关"
t_contains 'FORCE_SCHEDULE_ENABLE=0' "$(cat "$ROOT/config.conf.example")" "example：定时默认关"
t_contains 'FORCE_SCHEDULE_RANGES=""' "$(cat "$ROOT/config.conf.example")" "example：时段默认空"

echo "== 4. notify.sh：倒计时文案 + 热点关不刷新 + 热点开节流 =="
cp "$N" "$WORK/mod/tools/notify.sh"
cat > "$WORK/mod/tools/l10n.sh" <<'EOF'
#!/bin/sh
case "${1:-}" in
  lang) printf '%s\n' "${FAKE_LANG:-zh}" ;;
  desc) : ;;
esac
EOF
cat > "$WORK/mod/webroot/api.sh" <<'EOF'
#!/bin/sh
cat "$FAKE_STATUS"
EOF
chmod +x "$WORK/mod/tools/l10n.sh" "$WORK/mod/webroot/api.sh"
printf 'NOTIFY=1\nNOTIFY_HIDE_SYSTEM=0\n' > "$WORK/mod/config.conf"
cat > "$WORK/bin/pm" <<'EOF'
#!/bin/sh
[ "${1:-}" = "list" ] && [ "${2:-}" = "packages" ] && printf 'package:com.kiokunominamo.autohotspot\n'
exit 0
EOF
cat > "$WORK/bin/am" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$AM_LOG"
exit 0
EOF
cat > "$WORK/bin/cmd" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$WORK/bin/pm" "$WORK/bin/am" "$WORK/bin/cmd"
NT="$WORK/tmp/notify"
write_status() { # ap force until src clients
  printf 'alive=1\nforce=%s\nforce_until=%s\nforce_src=%s\nap=%s\nclients=%s\nbatt_level=80\nbatt_temp=35\nvpn_rules=0\nvpn_iface=\nvpn_off=1\nvpn_state=\n' \
    "$2" "$3" "$4" "$1" "${5:-2}" > "$WORK/status"
}
run_notify() { # lang : writes AM log to $WORK/am.out
  AM_LOG="$WORK/am.log" FAKE_LANG="${1:-en}" FAKE_STATUS="$WORK/status" AH_TMP_DIR="$NT" \
    PATH="$WORK/bin:$PATH" sh "$WORK/mod/tools/notify.sh" tick >/dev/null 2>&1
  cp "$WORK/am.log" "$WORK/am.out" 2>/dev/null || : > "$WORK/am.out"
}
am_n() { grep -o 'start-foreground-service' "$WORK/am.log" 2>/dev/null | wc -l | tr -d ' '; }

rm -rf "$NT"; mkdir -p "$NT"
: > "$WORK/am.log"
write_status "" 0 0 "" 2
run_notify en
t_eq "$(am_n)" "1" "待机首次：发 1 次"
t_contains "Hotspot standby" "$(cat "$WORK/am.out")" "待机标题"
t_contains "--es b1 Open WebUI" "$(cat "$WORK/am.out")" "待机仍带 Open WebUI 按钮"
t_contains "--es b2 Force on" "$(cat "$WORK/am.out")" "待机仍带 Force on 按钮"
t_contains "--es standby 1" "$(cat "$WORK/am.out")" "待机通知标记 standby=1（前台服务不按 10 分钟过期）"
t_not_contains "Battery 80%" "$(cat "$WORK/am.out")" "待机不再带电量（无动态数据）"
run_notify en
t_eq "$(am_n)" "1" "同一待机状态：第二次完全不刷新通知"
# 仅电量变化也不应刷新待机
printf 'alive=1\nforce=0\nforce_until=0\nforce_src=\nap=\nclients=2\nbatt_level=12\nbatt_temp=40\nvpn_rules=0\nvpn_iface=\nvpn_off=1\nvpn_state=\n' > "$WORK/status"
run_notify en
t_eq "$(am_n)" "1" "热点关闭时电量变化仍不刷新待机"
# 强制状态变化（即使热点未开）才允许刷新一次按钮状态
write_status "" 1 0 "manual" 2
run_notify en
t_eq "$(am_n)" "2" "待机→强制按钮状态变化：允许刷新一次"
t_contains "--es b2 Exit force" "$(cat "$WORK/am.out")" "强制时待机按钮变 Exit force"

# 热点开启：首次发送，随后同状态 60s 内不重复
rm -rf "$NT"; mkdir -p "$NT"; rm -f "$NT/auto_hotspot.net"
: > "$WORK/am.log"
write_status "wlan2" 0 0 "" 2
run_notify en
t_eq "$(am_n)" "1" "热点开启首次：发通知"
t_contains "Hotspot on" "$(cat "$WORK/am.out")" "热点开启标题"
t_contains "--es standby 0" "$(cat "$WORK/am.out")" "热点开启通知标记 standby=0"
run_notify en
t_eq "$(am_n)" "1" "相同状态 < NOTIFY_REFRESH_SEC：跳过 am"
# 把状态文件的时间戳改老 61 秒，应恢复周期刷新
_old=$(($(date +%s) - 61))
{ printf '%s\n' "$_old"; sed -n '2p' "$NT/auto_hotspot.notify.state"; } > "$NT/st.s" && mv "$NT/st.s" "$NT/auto_hotspot.notify.state"
run_notify en
t_eq "$(am_n)" "2" "周期刷新：改老时间戳后发送"

# 倒计时：标题/正文含剩余分钟；分钟桶变化立即刷新
: > "$WORK/am.log"
_now=$(date +%s)
write_status "wlan2" 1 "$((_now + 3600))" "manual" 2
run_notify en
t_eq "$(am_n)" "1" "倒计时强制的首次通知"
t_contains "Force mode · 2 · 60m left" "$(cat "$WORK/am.out")" "标题含倒计时（60m left）"
t_contains "Auto-off in ~60 min" "$(cat "$WORK/am.out")" "正文含倒计时说明"
write_status "wlan2" 1 "$((_now + 3540))" "manual" 2
run_notify en
t_eq "$(am_n)" "2" "倒计时分钟桶变化（60→59）立即刷新"
t_contains "Force mode · 2 · 59m left" "$(cat "$WORK/am.out")" "倒计时标题更新 59m left"

echo "== 5. WebUI：端口转发嵌入 / Force 弹窗 / 倒计时 / 校验 =="
_app=$(cat "$APP")
t_contains "pfOn ? portfwdEditor() : nothing" "$_app" "端口转发编辑器嵌在 force/portfwd 高级组内"
t_not_contains "portfwdCard" "$_app" "不再有独立 portfwdCard"
t_contains "String(editedVal('PORTFWD_ENABLE', '0')).trim() === '1'" "$_app" "PORTFWD_ENABLE 关闭时不显示规则编辑器"
t_contains "function portfwdEditor()" "$_app" "内嵌 portfwdEditor 存在"
t_contains "function forceDurationDlg()" "$_app" "Force 时长弹窗函数存在"
t_contains 'name="force-duration"' "$_app" "弹窗有 4 个同组 radio 选项"
t_contains 'value="manual"' "$_app" "选项1：直到手动关闭"
t_contains 'value="1h"' "$_app" "选项2：1h"
t_contains 'value="3h"' "$_app" "选项3：3h"
t_contains 'value="custom"' "$_app" "选项4：自定义"
t_contains 'md-checkbox id="force-noask"' "$_app" "小复选框：不再询问"
t_contains "persistForcePickerOff" "$_app" "勾选后永久关闭设置"
t_contains "FORCE_DURATION_PICKER" "$_app" "WebUI 读取询问设置"
t_contains "forceDurationDlg" "$_app" "doForce 走弹窗"
t_contains "fmtCountdown(fleft)" "$_app" "Status 显示倒计时"
t_contains "ensureForceTicker" "$_app" "倒计时每秒更新 ticker"
t_contains "自动关闭倒计时" "$_app" "倒计时标签"
t_contains "forceRangesError" "$_app" "时段格式前端校验"
t_contains "FORCE_SCHEDULE_RANGES" "$_app" "WebUI 支持定时设置"
t_contains "FORCE_SCHEDULE_ENABLE" "$_app" "WebUI 支持定时开关"
t_contains "@material/web/checkbox/checkbox.js" "$(cat "$ROOT/webui/src/main.js")" "引入 md-checkbox"
t_contains "@material/web/radio/radio.js" "$(cat "$ROOT/webui/src/main.js")" "引入 md-radio"
t_contains "timer: timerIco" "$(cat "$ROOT/webui/src/icons.js")" "引入计时器图标"
t_contains ".force-countdown" "$(cat "$ROOT/webui/src/ui.css")" "倒计时样式"
t_contains ".force-option" "$(cat "$ROOT/webui/src/ui.css")" "弹窗选项样式"
t_contains "standby" "$(cat "$ROOT/companion/src/com/kiokunominamo/autohotspot/StatusService.java")" "StatusService 支持 standby 常驻不超时"
t_contains "version-code 3 --version-name 1.2" "$(cat "$ROOT/companion/build.sh")" "companion 版本 1.2 / vc3"

echo "== 6. Node：fmtCountdown / forceRangesError =="
if command -v node >/dev/null 2>&1; then
  _o=$(cd "$ROOT/webui" && node --input-type=module -e '
    import { fmtCountdown, forceRangesError } from "./src/lib/pure.js";
    const bad = [];
    const eq = (a, b) => { if (a !== b) bad.push(JSON.stringify(a) + " != " + JSON.stringify(b)); };
    eq(fmtCountdown(0), "00:00"); eq(fmtCountdown(59), "00:59"); eq(fmtCountdown(60), "01:00");
    eq(fmtCountdown(3599), "59:59"); eq(fmtCountdown(3600), "1:00:00"); eq(fmtCountdown(3661), "1:01:01");
    eq(fmtCountdown(-5), "00:00");
    eq(forceRangesError(""), ""); eq(forceRangesError("07:00-09:00,22:00-23:30"), "");
    eq(forceRangesError("22:00-02:00"), ""); eq(forceRangesError("00:00-24:00"), "");
    eq(forceRangesError("07:00-09:00，12:00-13:00"), "");
    if (!forceRangesError("25:00-26:00")) bad.push("25:00 未拦截");
    if (!forceRangesError("08:00-08:00")) bad.push("起止相同未拦截");
    if (!forceRangesError("7am-9am")) bad.push("非 HH:MM 未拦截");
    if (bad.length) { console.error(bad.join(" | ")); process.exit(1); }
    console.log("ok");
  ' 2>&1); _rc=$?
  t_zero "$_rc" "Node：倒计时格式 / 时段校验纯函数"
  t_contains "ok" "$_o" "Node 纯函数输出 ok"
else
  t_ok "跳过 Node 纯函数检查（无 node）"
fi

t_summary
