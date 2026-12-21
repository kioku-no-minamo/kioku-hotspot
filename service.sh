#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# 模块重启即退出展示模式（它只该是临时的演示状态）
rm -f /data/local/tmp/ah_demo
MODDIR=${0%/*}

until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 3; done
sleep 20

# 2.03：ColorOS 热点通知/流量统计轮询降载（softap.notify.freq；高级配置 SOFTAP_NOTIFY_OPT，默认开）。
# 必须在热点与客户端连接前设置：Oplus 的 mFreq 只在客户端数量变化/热点重启时读取并缓存。
if [ -f "$MODDIR/tools/softap-notify.sh" ]; then sh "$MODDIR/tools/softap-notify.sh" apply >/dev/null 2>&1 || true; fi

# 重新准备定位 dex 与运行环境（/data/local/tmp 可能被清）
cp -f "$MODDIR/getloc/classes.dex" /data/local/tmp/getloc.dex 2>/dev/null
chmod 644 /data/local/tmp/getloc.dex 2>/dev/null

SS=$(pidof system_server)
if [ -n "$SS" ]; then
  {
    for k in BOOTCLASSPATH DEX2OATBOOTCLASSPATH ANDROID_ROOT ANDROID_DATA ANDROID_ART_ROOT; do
      v=$(tr '\0' '\n' < /proc/$SS/environ | grep -m1 "^$k=" | cut -d= -f2-)
      [ -n "$v" ] && echo "export $k=\"$v\""
    done
    echo 'export ANDROID_ROOT=${ANDROID_ROOT:-/system}'
    echo 'export ANDROID_DATA=${ANDROID_DATA:-/data}'
  } > /data/local/tmp/getloc_env.sh
  chmod 644 /data/local/tmp/getloc_env.sh
fi

cat > /data/local/tmp/getloc.sh <<'INNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/getloc.dex
export CLASSPATH
exec app_process /system/bin GetLoc
INNER
chmod 755 /data/local/tmp/getloc.sh

# BLE 信标扫描器（与 getloc 共用 getloc_env.sh 的 BOOTCLASSPATH）
cp -f "$MODDIR/getbeacon/classes.dex" /data/local/tmp/getbeacon.dex 2>/dev/null
chmod 644 /data/local/tmp/getbeacon.dex 2>/dev/null
cat > /data/local/tmp/getbeacon.sh <<'BEACONINNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/getbeacon.dex
export CLASSPATH
exec app_process /system/bin GetBeacon "$@"
BEACONINNER
chmod 755 /data/local/tmp/getbeacon.sh

# Android 16 的 SoftAP 自动关闭开关（SoftApConfiguration.autoShutdownEnabled）
cp -f "$MODDIR/setsoftap/classes.dex" /data/local/tmp/setsoftap.dex 2>/dev/null
chmod 644 /data/local/tmp/setsoftap.dex 2>/dev/null
cat > /data/local/tmp/setsoftap.sh <<'SOFTAPINNER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/setsoftap.dex
export CLASSPATH
exec app_process /system/bin SetSoftAp "$@"
SOFTAPINNER
chmod 755 /data/local/tmp/setsoftap.sh

# 准备 TetheringManager 启停器（热点走设置同一条路径）
cp -f "$MODDIR/tether/classes.dex" /data/local/tmp/tether.dex 2>/dev/null
chmod 644 /data/local/tmp/tether.dex 2>/dev/null
cat > /data/local/tmp/tether.sh <<'TETHER'
#!/system/bin/sh
. /data/local/tmp/getloc_env.sh
CLASSPATH=/data/local/tmp/tether.dex
export CLASSPATH
exec app_process /system/bin StartTether "$@"
TETHER
chmod 755 /data/local/tmp/tether.sh

# 清掉上次的状态键，保证本轮启动能正常记录首条状态
rm -rf /data/local/tmp/auto_hotspot.state
rm -f /data/local/tmp/auto_hotspot.diehist
# 关机前写下的 VPN-off 标记与 supervisor 遗留的命令文件不能带到新会话
rm -f /data/local/tmp/auto_hotspot.vpn.off
rm -f /data/local/tmp/ah_supervisor/cmd
# /data/local/tmp 跨重启保留：suspend/idle/airplane 快照不能带到新会话，
# 否则旧 suspend 可能让开机后永远不开热点，旧 owned 会把用户热点误认成模块的。
rm -f /data/local/tmp/auto_hotspot.suspend \
      /data/local/tmp/auto_hotspot.idle \
      /data/local/tmp/auto_hotspot.airplane \
      /data/local/tmp/auto_hotspot.owned \
      /data/local/tmp/auto_hotspot.alias \
      /data/local/tmp/auto_hotspot.alias.skip \
      /data/local/tmp/auto_hotspot.channel \
      /data/local/tmp/auto_hotspot.service.stop 2>/dev/null

# 让模块卡片描述跟随系统语言（zh/ja/en）
[ -f "$MODDIR/tools/l10n.sh" ] && AH_LANG="${AH_LANG:-}" sh "$MODDIR/tools/l10n.sh" desc >/dev/null 2>&1

# 启动时校验模块文件完整性（tools/manifest.sh 由发布链路提供；缺失时直接跳过）
# 1.94：verify 不再在双 witness 缺失时静默 TOFU 重建基线；失败会写 integrity.json + alert
# （reason=witness_missing / witness_mismatch / files_* 等；首次部署/恢复用 manifest.sh bootstrap）。
[ -x "$MODDIR/tools/manifest.sh" ] && sh "$MODDIR/tools/manifest.sh" verify >/dev/null 2>&1

# 1.94：运行期周期复核（docs/53-witness-hardening.md）。默认每 1800s 跑一次 verify（成功静默；
# 失败更新 integrity.json 并追加 alert）；AH_INTEGRITY_RECHECK_S=0 关闭。循环在模块目录消失或
# uninstall 留下的 /data/local/tmp/auto_hotspot.service.stop 出现后自行退出；只读复核、不杀进程。
# 在 service.sh 末尾 exec supervisor 之前拉起（后台子进程随本轮开机存活）。
[ -x "$MODDIR/tools/manifest.sh" ] && sh "$MODDIR/tools/manifest.sh" watch >/dev/null 2>&1 &

# 尽早把 DHCP option6 指到模块 DNS；此时 Tethering 还没起也能先设置 netd forwarder
[ -x "$MODDIR/tools/dhcpdns.sh" ] && sh "$MODDIR/tools/dhcpdns.sh" ensure >/dev/null 2>&1
[ -x "$MODDIR/tools/vipmap.sh" ] && sh "$MODDIR/tools/vipmap.sh" ensure >/dev/null 2>&1

# 1.85：24h 长稳采样自动续跑（独立于 supervisor；重启后继续写 ah_soak/soak-YYYY-MM-DD.tsv）。
# 手动 `soak.sh start` 已运行时 start 会检测到并跳过，不会重复采集。
[ -f "$MODDIR/tools/soak.sh" ] && sh "$MODDIR/tools/soak.sh" start 60 >/dev/null 2>&1 &

# 1.88：上游 DNS RTT 采样（主/备，30s 一行，写 ah_net/dns-rtt.tsv；用于与 S-hang 事件对齐，见 docs/40 §5）
# 1.96：默认额外域名加客户端 query tail 实际出现的 config/ai.immersivetranslate.com（docs/57/58）。
[ -f "$MODDIR/tools/dns-rtt.sh" ] && DNS_RTT_NAMES="${DNS_RTT_NAMES:-www.msftconnecttest.com www.google.com www.youtube.com config.immersivetranslate.com ai.immersivetranslate.com}" sh "$MODDIR/tools/dns-rtt.sh" start 30 >/dev/null 2>&1 &

# 1.95：直连主上游 RTT 采样（绕过 5353 缓存，223 对照，30s 一行，写 ah_net/dns-rtt-direct.tsv；
# 与 dns-rtt 并行，量化“上游慢查询率”，见 docs/58）。同样后台启动，不阻塞 boot。
[ -f "$MODDIR/tools/dns-rtt-direct.sh" ] && DNS_RTT_NAMES="${DNS_RTT_NAMES:-www.msftconnecttest.com www.google.com www.youtube.com config.immersivetranslate.com ai.immersivetranslate.com}" sh "$MODDIR/tools/dns-rtt-direct.sh" start 30 >/dev/null 2>&1 &

# 唯一监督层：service.sh 直接把 PID 交给 supervisor（exec 不换 PID）。
# supervisor 负责 daemon/tunshare/stabilityd/netwatch/connlog/proxy_keepalive/cpuwatch
# 的启动、wait 回收、退避重启、TERM→KILL；这里不再有 daemon 轮询或额外 guard 层。
exec "$MODDIR/tools/supervisor.sh" run
