#!/system/bin/sh
# 模块安装钩子：安装「自动热点」组件（点图标 → root 打开 WebUI；顺带持有常驻通知）
# 不会主动弹“添加到主屏幕”，需要桌面图标请从抽屉拖，或手动跑 tools/pin.sh
#
# 组件本身是一个约 17 KB、**无任何权限**的小 APK（companion/AutoHotspot.apk），
# 只做两件事：点图标 → 以 root 打开本模块 WebUI；首次安装时请求钉一个快捷方式。

if ! command -v ui_print >/dev/null 2>&1; then
  ui_print() { echo "$1"; }
fi

MODPATH=${MODPATH:-${0%/*}}

# ---- 运行时文件权限（必须在后续任何 exit 之前执行）----------------------
# 某些打包/解包路径会丢执行位：sing-box 与各路脚本必须可执行，否则共享不生效。
_perm() { [ -e "$1" ] && chmod "$2" "$1" 2>/dev/null; }
# 原子写一行小文件（1.94 基线标记用）：同目录临时文件 + chmod + mv；失败返回 1（不打印）。
_ah_write_line() {
  _awl_path=$1; _awl_line=$2
  case "$_awl_path" in
    */*) _awl_dir=${_awl_path%/*}; [ -n "$_awl_dir" ] || _awl_dir=/ ;;
    *) _awl_dir=. ;;
  esac
  mkdir -p "$_awl_dir" 2>/dev/null
  if printf '%s\n' "$_awl_line" > "$_awl_path.$$" 2>/dev/null \
     && chmod 644 "$_awl_path.$$" 2>/dev/null \
     && mv -f "$_awl_path.$$" "$_awl_path" 2>/dev/null; then
    chmod 644 "$_awl_path" 2>/dev/null
    return 0
  fi
  rm -f "$_awl_path.$$" 2>/dev/null
  return 1
}
[ -d "$MODPATH/bin" ] && chmod 755 "$MODPATH/bin" 2>/dev/null
_perm "$MODPATH/bin/sing-box" 755
_perm "$MODPATH/tunshare.sh" 755
_perm "$MODPATH/service.sh" 755
_perm "$MODPATH/daemon.sh" 755
_perm "$MODPATH/vpnshare.sh" 755
_perm "$MODPATH/post-fs-data.sh" 755
_perm "$MODPATH/uninstall.sh" 755
for _t in "$MODPATH"/tools/*.sh; do [ -f "$_t" ] && chmod 755 "$_t" 2>/dev/null; done
# Magisk / KernelSU 安装器提供的 set_perm_recursive 会一并处理 SELinux 上下文
if command -v set_perm_recursive >/dev/null 2>&1; then
  set_perm_recursive "$MODPATH/bin" 0 0 0755 0755 2>/dev/null
fi
if [ -x "$MODPATH/bin/sing-box" ]; then
  ui_print "- 已设置 sing-box 可执行权限"
else
  ui_print "! 缺少 bin/sing-box：热点共享（tun）功能不可用，其余功能正常"
fi

# ---- 保留上一版的运行时数据 ---------------------------------------------
# 刷入会替换整个模块目录，而这些东西都不在 zip 里（或会被 zip 里的默认版覆盖），
# 不主动保留就是每次升级都重置：热点密码、精确坐标、白名单、端口转发规则。
MODID=${MODID:-auto_hotspot}
PRESERVE="config.conf clients.allow portfwd.conf rules.tsv demo.conf"
# 其中只有 config.conf 会被 sh source，需要语法自检；另外两个是纯数据文件，
# 格式不是 shell（MAC 列表 / 协议:端口>IP:端口），不能拿 sh -n 去判。
SHELL_SOURCED="config.conf"

# ---- 热点中转（sing-box）备份：tunshare.sh 的 heal() 依赖它 ----------------
# 升级会覆盖 bin/conf/tunshare.sh；heal() 在文件丢失时从这里硬链接/复制回来。
# 优先备份**旧版**（仍在 /data/adb/modules/<id>），没有旧版就备份即将安装的版本。
# AH_TBAK 仅供离线测试/排障覆盖，避免测试写真实 /data/adb。
TBAK=${AH_TBAK:-/data/adb/tunshare.bak}
mkdir -p "$TBAK" 2>/dev/null
for _pair in "bin/sing-box:sing-box" "bin/sbwrap:sbwrap" \
             "conf/singbox.json:singbox.json" "tunshare.sh:tunshare.sh"; do
  _rel=${_pair%%:*}; _name=${_pair##*:}; _dst="$TBAK/$_name"; _src=""
  [ -e "$_dst" ] && continue
  [ -e "/data/adb/modules/$MODID/$_rel" ] && _src="/data/adb/modules/$MODID/$_rel"
  [ -e "$_src" ] || _src="$MODPATH/$_rel"
  [ -e "$_src" ] || continue
  ln -f "$_src" "$_dst" 2>/dev/null || cp -f "$_src" "$_dst" 2>/dev/null
done
[ -e "$TBAK/service.sh.orig" ] || cp -f "$MODPATH/service.sh" "$TBAK/service.sh.orig" 2>/dev/null
chmod 755 "$TBAK" "$TBAK/sing-box" "$TBAK/sbwrap" "$TBAK/tunshare.sh" 2>/dev/null
chmod 644 "$TBAK/singbox.json" "$TBAK/service.sh.orig" 2>/dev/null

for _old in "/data/adb/modules/$MODID" "/data/adb/modules_update/$MODID"; do
  [ -d "$_old" ] || continue
  for _f in $PRESERVE; do
    [ -f "$_old/$_f" ] || continue
    if [ "$_f" = "config.conf" ] && ! sh -n "$_old/$_f" 2>/dev/null; then
      ui_print "! 原 $_f 语法异常，跳过保留；稍后会生成默认配置"
      continue
    fi
    if ! cp -f "$_old/$_f" "$MODPATH/$_f" 2>/dev/null; then
      ui_print "! 保留 $_f 失败，本次改用默认"
      continue
    fi
    case " $SHELL_SOURCED " in
      *" $_f "*)
        if ! sh -n "$MODPATH/$_f" 2>/dev/null; then
          rm -f "$MODPATH/$_f"
          ui_print "! 保留后的 $_f 语法异常，稍后会生成默认配置"
          continue
        fi
        ;;
    esac
    chmod 600 "$MODPATH/$_f" 2>/dev/null
    ui_print "- 已保留原 $_f（$(wc -c < "$MODPATH/$_f" | tr -d ' ') 字节）"
  done
  break
done

# 全新安装或旧配置损坏时，必须有 config.conf；否则 daemon 的变量为空，
# sleep "" 会退化成 100% CPU 忙循环。
if [ ! -f "$MODPATH/config.conf" ]; then
  if [ -f "$MODPATH/config.conf.example" ]; then
    cp -f "$MODPATH/config.conf.example" "$MODPATH/config.conf" 2>/dev/null
    chmod 600 "$MODPATH/config.conf" 2>/dev/null
    ui_print "- 已生成默认 config.conf"
  else
    ui_print "! 缺少 config.conf.example，无法生成默认配置"
  fi
fi

# ---- 发布完整性：记录本次安装的 manifest 期望摘要（外部 witness + legacy 镜像 + 基线标记）----
# buildId / manifest.id / manifest.sha256 由 package.sh 只在暂存区生成；PRESERVE 里
# 没有它们，所以安装完成后仍在 $MODPATH，保持原样（不要在这里重写 manifest）。
# 安装是唯一正常的“更新基线”入口（另有人工显式 `tools/manifest.sh bootstrap`）：
#   - 外部 witness：/data/adb/auto_hotspot.manifest.expected（AH_MANIFEST_WITNESS 可覆盖）
#     /data/adb 不随 /data/local/tmp 清理丢失；整目录被 KernelSU 换回旧版时，旧 manifest
#     的摘要仍对不上这份基线；manifest.sh verify 会报 ok=0（witness_mismatch）。
#   - legacy 镜像：$AH_STATE_DIR/manifest.expected（/data/local/tmp/ah_state，兼容旧版脚本）
#   - 1.94 基线标记（docs/53）：外部 /data/adb/auto_hotspot.manifest.baseline（AH_MANIFEST_BASELINE
#     可覆盖）+ state 镜像 $AH_STATE_DIR/manifest.baseline。至少一份 witness 写成功才写标记；
#     之后若双 witness 被删，verify 不再静默 TOFU，而是 fail-closed（witness_missing + alert）。
# 外部写失败只告警、不中止安装；legacy 仍然写。双 witness 都写失败 -> 不写 marker（不假装已建基线）。
if [ -f "$MODPATH/manifest.sha256" ]; then
  _mf_first=$(awk 'NF && $0 !~ /^[[:space:]]*#/ {print $1; exit}' "$MODPATH/manifest.sha256" 2>/dev/null | tr -d '\r')
  _mf_cmd=""
  case "${#_mf_first}" in
    64) command -v sha256sum >/dev/null 2>&1 && _mf_cmd=sha256sum ;;
    32) command -v md5sum >/dev/null 2>&1 && _mf_cmd=md5sum ;;
  esac
  if [ -n "$_mf_cmd" ]; then
    _mf_sha=$($_mf_cmd "$MODPATH/manifest.sha256" 2>/dev/null | awk '{print $1}')
    if [ -n "$_mf_sha" ]; then
      _mf_state=${AH_STATE_DIR:-/data/local/tmp/ah_state}
      _mf_legacy="$_mf_state/manifest.expected"
      _mf_ext=${AH_MANIFEST_WITNESS:-/data/adb/auto_hotspot.manifest.expected}
      _mf_ext_ok=0
      _mf_legacy_ok=0
      # 1) 外部 witness（模块目录之外，/data/adb 下；原子写：同目录临时文件 + mv）
      case "$_mf_ext" in
        */*) _mf_ext_dir=${_mf_ext%/*}; [ -n "$_mf_ext_dir" ] || _mf_ext_dir=/ ;;
        *) _mf_ext_dir=. ;;
      esac
      mkdir -p "$_mf_ext_dir" 2>/dev/null
      if printf '%s\n' "$_mf_sha" > "$_mf_ext.$$" 2>/dev/null \
         && chmod 644 "$_mf_ext.$$" 2>/dev/null \
         && mv -f "$_mf_ext.$$" "$_mf_ext" 2>/dev/null; then
        _mf_ext_ok=1
      else
        rm -f "$_mf_ext.$$" 2>/dev/null
      fi
      # 2) legacy 镜像（/data/local/tmp/ah_state；与旧版 manifest.sh 兼容）
      mkdir -p "$_mf_state" 2>/dev/null
      if printf '%s\n' "$_mf_sha" > "$_mf_legacy.$$" 2>/dev/null \
         && chmod 644 "$_mf_legacy.$$" 2>/dev/null \
         && mv -f "$_mf_legacy.$$" "$_mf_legacy" 2>/dev/null; then
        _mf_legacy_ok=1
      else
        rm -f "$_mf_legacy.$$" 2>/dev/null
      fi
      _mf_build=$(sed -n 's/^buildId=//p' "$MODPATH/module.prop" 2>/dev/null | head -n 1 | tr -d '\r')
      [ -n "$_mf_build" ] || _mf_build=unknown
      # 3) 基线标记：至少一份 witness 写成功才写（双失败不写 marker；verify 会 fail-closed 并告警）
      _mf_base=${AH_MANIFEST_BASELINE:-/data/adb/auto_hotspot.manifest.baseline}
      _mf_base_legacy="$_mf_state/manifest.baseline"
      _mf_base_ok=0
      _mf_base_legacy_ok=0
      if [ "$_mf_ext_ok" -eq 1 ] || [ "$_mf_legacy_ok" -eq 1 ]; then
        _mf_base_line="baseline=1 buildId=$_mf_build ts=$(date +%s 2>/dev/null)"
        _ah_write_line "$_mf_base" "$_mf_base_line" && _mf_base_ok=1
        _ah_write_line "$_mf_base_legacy" "$_mf_base_line" && _mf_base_legacy_ok=1
      fi
      if [ "$_mf_ext_ok" -eq 1 ] && [ "$_mf_legacy_ok" -eq 1 ]; then
        ui_print "- 已记录发布指纹 buildId=$_mf_build"
      elif [ "$_mf_legacy_ok" -eq 1 ]; then
        ui_print "! 外部 witness 写入失败（$_mf_ext）；已写 legacy witness"
      elif [ "$_mf_ext_ok" -eq 1 ]; then
        ui_print "! legacy witness 写入失败（$_mf_legacy）；已写外部 witness"
      else
        ui_print "! 记录 manifest witness 失败；未建立基线（启动校验将 fail-closed: witness_missing）"
      fi
      if [ "$_mf_ext_ok" -eq 1 ] || [ "$_mf_legacy_ok" -eq 1 ]; then
        if [ "$_mf_base_ok" -ne 1 ] || [ "$_mf_base_legacy_ok" -ne 1 ]; then
          ui_print "! 基线标记写入失败（external=$_mf_base state=$_mf_base_legacy）；witness 在，下次 verify 成功会补写"
        fi
      else
        ui_print "  修复写入权限后重新安装，或运行: sh $MODPATH/tools/manifest.sh bootstrap --root $MODPATH"
      fi
      if [ -f "$MODPATH/tools/manifest.sh" ] && [ -f "$MODPATH/tools/state.sh" ]; then
        if sh "$MODPATH/tools/manifest.sh" verify --root "$MODPATH" >/dev/null 2>&1; then
          ui_print "- manifest 校验通过"
        else
          ui_print "! manifest 校验未通过（详见 $_mf_state/integrity.json）"
        fi
      fi
    else
      ui_print "! manifest.sha256 摘要计算失败，跳过安装期校验"
    fi
  else
    ui_print "! 没有 sha256sum/md5sum，跳过安装期 manifest 校验"
  fi
fi

# ---- 独立 boot 完整性守卫：装到 /data/adb/service.d（模块目录之外）----------
# 模板 conf/service.d/99-auto-hotspot-integrity.sh 随包发布；它只依赖 sh/toybox，
# 不 source / 不执行模块代码，所以模块目录被回滚成没有 manifest.sh 的旧版时它仍在。
# 必须放在 companion APK 的 early-exit 之前：没有 APK 的安装也同样装好守卫。
# AH_SERVICE_D 仅供离线测试/排障覆盖。
_ah_svc_d=${AH_SERVICE_D:-/data/adb/service.d}
_ah_guard_src="$MODPATH/conf/service.d/99-auto-hotspot-integrity.sh"
_ah_guard_dst="$_ah_svc_d/99-auto-hotspot-integrity.sh"
if [ -f "$_ah_guard_src" ]; then
  if mkdir -p "$_ah_svc_d" 2>/dev/null \
     && cp -f "$_ah_guard_src" "$_ah_guard_dst.$$" 2>/dev/null \
     && chmod 755 "$_ah_guard_dst.$$" 2>/dev/null \
     && mv -f "$_ah_guard_dst.$$" "$_ah_guard_dst" 2>/dev/null; then
    ui_print "- 已安装独立完整性守卫（$_ah_guard_dst）"
  else
    rm -f "$_ah_guard_dst.$$" 2>/dev/null
    ui_print "! 安装 service.d 完整性守卫失败（$_ah_guard_dst）；启动期仍由 service.sh 校验"
  fi
else
  ui_print "! 缺少 conf/service.d/99-auto-hotspot-integrity.sh，跳过独立完整性守卫"
fi

APK="$MODPATH/companion/AutoHotspot.apk"
PKG=com.kiokunominamo.autohotspot
LEGACY_PKG=com.m.autohotspot

if [ ! -f "$APK" ]; then
  ui_print "! 未找到 companion/AutoHotspot.apk，跳过桌面图标"
  exit 0
fi

# 注意：system_server 读不到 /data/adb（SELinux），必须先拷到 /data/local/tmp 再装
TMPAPK=/data/local/tmp/AutoHotspot.apk
INSTALLED=0
if cp -f "$APK" "$TMPAPK" 2>/dev/null && chmod 644 "$TMPAPK" 2>/dev/null \
   && pm install -r "$TMPAPK" >/dev/null 2>&1; then
  INSTALLED=1
else
  # 签名换过时 pm install -r 必然失败，先卸再装（桌面快捷方式会没，需要重新拖）
  # 管道卫生：pm list packages 输出可能很大，不能 `| grep -q`（写端会被早退的读端卡住）。
  # 先整体读进变量再做 case 匹配（tr 会读完整个输入，不会早退）。
  pml="|$(pm list packages 2>/dev/null | tr '\n' '|')"
  if [ -f "$TMPAPK" ] && case "$pml" in *"|package:$PKG|"*) true ;; *) false ;; esac; then
    ui_print "! 组件签名不一致，先卸载旧组件再安装"
    pm uninstall "$PKG" >/dev/null 2>&1
    pm install "$TMPAPK" >/dev/null 2>&1 && INSTALLED=1
  fi
fi

if [ "$INSTALLED" = "1" ]; then
  rm -f "$TMPAPK"
  # 通知权限（Android 13+ 运行时权限）预授权，省得用户再去设置里点
  pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1
  cmd appops set "$PKG" POST_NOTIFICATION allow >/dev/null 2>&1
  # 别被系统的后台冻结掐掉通知刷新
  dumpsys deviceidle whitelist +"$PKG" >/dev/null 2>&1
  ui_print "- 已安装「kioku hotspot」组件（应用抽屉里的图标即可打开 WebUI）"
  ui_print "  想把图标放到桌面：从抽屉拖出来，或跑 tools/pin.sh"
  ui_print "  首次点图标若提示需要 root：KernelSU → 超级用户 → 给「kioku hotspot」打开开关"
  # 2.04：包名改为 com.kiokunominamo.autohotspot；旧包（com.m.autohotspot）若还在，
  # 升级时清理掉，避免桌面出现两个图标 / 旧通知残留（旧快捷方式会消失，需要重新钉）。
  if [ "$PKG" != "$LEGACY_PKG" ]; then
    lpm="|$(pm list packages 2>/dev/null | tr '\n' '|')"
    case "$lpm" in
      *"|package:$LEGACY_PKG|"*)
        ui_print "- 清理旧包名组件 $LEGACY_PKG"
        am stop-service -n "$LEGACY_PKG/.StatusService" >/dev/null 2>&1
        dumpsys deviceidle whitelist -"$LEGACY_PKG" >/dev/null 2>&1
        pm uninstall "$LEGACY_PKG" >/dev/null 2>&1
        ;;
    esac
  fi
else
  ui_print "! 图标组件安装失败，可手动安装：$APK"
fi
exit 0
