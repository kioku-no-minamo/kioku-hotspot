#!/system/bin/sh
# tests/test_dns_engine.sh —— 1.81 内置 dnsmasq 2.93 静态 arm64 引擎（离线）
#
# 覆盖：
#   1) bin/dnsmasq 是 ELF64 LE AArch64 静态（无 INTERP/动态段）、~710KB、sha256 固定；
#      二进制含 Dnsmasq version / 2.93 / no-DNSSEC / no-IDN 等编译特性串；
#   2) LICENSES/dnsmasq-GPL-2.0.txt（GPLv2）与构建脚本 tools/build-dnsmasq.sh
#      （2.93 源码 sha、Zig 0.17.1 sha、aarch64-linux-musl 静态构建、最小特性开关）；
#   3) netmon 引擎选择（DNSMASQ_BIN 默认 bin/dnsmasq、modern/legacy、strict-order、--user=）、
#      smoke 的引擎检查、build-release 的随包校验、THIRD-PARTY 的 dnsmasq 声明、docs/34。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_dnsengine.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

BIN="$ROOT/bin/dnsmasq"
NETMON_SRC=$(cat "$ROOT/tools/netmon.sh")
SMOKE_SRC=$(cat "$ROOT/tools/smoke.sh")
RELEASE_SRC=$(cat "$ROOT/tools/build-release.sh")
BUILD_SRC=$(cat "$ROOT/tools/build-dnsmasq.sh")
THIRD=$(cat "$ROOT/THIRD-PARTY.md" 2>/dev/null || true)

# ============================================================================ 1) 文件
echo "== 1. 文件与许可 =="
t_file "$BIN" "bin/dnsmasq 存在"
t_file "$ROOT/LICENSES/dnsmasq-GPL-2.0.txt" "LICENSES/dnsmasq-GPL-2.0.txt 存在"
t_file "$ROOT/tools/build-dnsmasq.sh" "tools/build-dnsmasq.sh 存在"
t_file "$ROOT/docs/34-round6-2026-12-17.md" "docs/34（第六轮）存在"
GPL=$(cat "$ROOT/LICENSES/dnsmasq-GPL-2.0.txt" 2>/dev/null)
t_contains "GNU GENERAL PUBLIC LICENSE" "$GPL" "dnsmasq 许可为 GPL"
t_contains "Version 2, June 1991" "$GPL" "GPL 版本 2（dnsmasq 为 GPL-2.0-or-later）"

# ============================================================================ 2) 二进制
echo "== 2. bin/dnsmasq 二进制 =="
BSIZE=$(wc -c < "$BIN" 2>/dev/null | tr -d ' \r\n')
case "${BSIZE:-0}" in ''|*[!0-9]*) BSIZE=0 ;; esac
if [ "$BSIZE" -gt 500000 ]; then t_ok "bin/dnsmasq 大小 ${BSIZE}B（>500KB）"; else t_bad "bin/dnsmasq 太小/缺失（$BSIZE）"; fi
if [ "$BSIZE" -le 2000000 ]; then t_ok "bin/dnsmasq ≤2MB（适合入库，${BSIZE}B）"; else t_bad "bin/dnsmasq 过大（$BSIZE）"; fi
if command -v sha256sum >/dev/null 2>&1; then
  t_eq "$(sha256sum "$BIN" 2>/dev/null | awk '{print $1}' | tr -d '\\')" \
       "cc01926cb7f6a07ad2a8305b8e45a2b32944679eba1fb15d67de45fc64cfd7b1" \
       "bin/dnsmasq sha256 与构建产物一致（2.93，Zig 0.17.1，可复现）"
else
  t_ok "跳过 sha256（本机无 sha256sum）"
fi

elf_checked=0
if command -v readelf >/dev/null 2>&1; then
  ELFH=$(readelf -h "$BIN" 2>/dev/null | tr -d '\r')
  ELFL=$(readelf -l "$BIN" 2>/dev/null | tr -d '\r')
  ELFD=$(readelf -d "$BIN" 2>/dev/null | tr -d '\r')
  if [ -n "$ELFH" ]; then
    case "$ELFH" in *ELF64*) t_ok "ELF class = ELF64";; *) t_bad "不是 ELF64";; esac
    case "$ELFH" in *"little endian"*) t_ok "ELF data = little endian";; *) t_bad "不是 little endian";; esac
    case "$ELFH" in *AArch64*) t_ok "ELF machine = AArch64";; *) t_bad "不是 AArch64";; esac
    case "$ELFH" in *"EXEC"*|*"DYN"*) t_ok "ELF type = 可执行";; esac
    case "$ELFL" in *INTERP*) t_bad "仍有 INTERP（非静态）";; *) t_ok "无 INTERP（静态链接）";; esac
    case "$ELFD" in *"no dynamic section"*|'') t_ok "无动态段（readelf -d）";; *) t_bad "有动态段（非静态）";; esac
    elf_checked=1
  fi
fi
if [ "$elf_checked" = 0 ] && command -v od >/dev/null 2>&1; then
  HEX=$(od -An -tx1 -N20 "$BIN" 2>/dev/null | tr -d ' \r\n\t')
  case "$HEX" in 7f454c460201*) t_ok "ELF magic + class64 + LE (od)";; *) t_bad "ELF 头异常: $HEX";; esac
  t_eq "$(printf '%s' "$HEX" | cut -c37-40)" "b700" "e_machine=AArch64（od，0xB7 小端）"
  elf_checked=1
fi
if [ "$elf_checked" = 0 ]; then t_ok "跳过 ELF 头校验（无 readelf/od；交付报告有 file/readelf 证据）"; fi

for s in "Dnsmasq version" "2.93" "no-DNSSEC" "no-IDN" "no-DBus" "no-UBus" "no-Lua" "no-conntrack" "no-nftset" "no-inotify" "IPv6 GNU-getopt"; do
  if grep -a -q -- "$s" "$BIN" 2>/dev/null; then t_ok "二进制含 [$s]"; else t_bad "二进制缺少 [$s]"; fi
done

# ============================================================================ 3) 构建脚本
echo "== 3. tools/build-dnsmasq.sh =="
sh -n "$ROOT/tools/build-dnsmasq.sh" 2>/dev/null
t_eq "$?" "0" "build-dnsmasq.sh 语法正确"
HELP=$(sh "$ROOT/tools/build-dnsmasq.sh" --help 2>&1)
case "$HELP" in *"ZIG"*|*"zig"*) t_ok "build-dnsmasq --help 提到 ZIG";; *) t_bad "--help 未说明 ZIG";; esac
case "$HELP" in *"bin/dnsmasq"*) t_ok "build-dnsmasq --help 说明输出 bin/dnsmasq";; *) t_bad "--help 未说明输出";; esac
t_contains "2.93" "$BUILD_SRC" "构建脚本默认版本 2.93"
t_contains "cc967771abdafeb43d10db18932d6b59fd4bed2c69c22acf8cb96aff6920d55f" "$BUILD_SRC" "构建脚本内置源码 sha256（2.93 tar.gz）"
t_contains "thekelleys.org.uk/dnsmasq/dnsmasq-" "$BUILD_SRC" "构建脚本源码来自 thekelleys.org.uk"
t_contains "b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e" "$BUILD_SRC" "构建脚本内置 Zig 0.17.1 Windows sha256"
t_contains "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a" "$BUILD_SRC" "构建脚本内置 Zig 0.17.1 Linux sha256"
t_contains "aarch64-linux-musl" "$BUILD_SRC" "目标 aarch64-linux-musl（静态 musl）"
t_contains "LDFLAGS=-static -s" "$BUILD_SRC" "静态链接 + strip"
for f in NO_DNSSEC NO_IDN NO_LUASCRIPT NO_DBUS NO_TLS NO_INOTIFY NO_NFTSET NO_CONNTRACK NO_UBUS; do
  t_contains "$f" "$BUILD_SRC" "编译特性关闭 $f"
done
t_contains "bin/dnsmasq" "$BUILD_SRC" "输出路径默认 bin/dnsmasq"

# ============================================================================ 4) netmon 引擎选择
echo "== 4. netmon 引擎选择 =="
for s in 'DNSMASQ_BIN=${DNSMASQ_BIN:-}' 'DNSMASQ_MULTI=${DNSMASQ_MULTI:-auto}' \
         'dns_engine_bundled()' 'dns_engine_modern()' 'dns_engine_label()' 'dns_modern_fb()' \
         'dns_fb_sig()' 'bin/dnsmasq' '--strict-order ' 'user="--user=root"' '--user=' \
         '"$DNSMASQ_BIN" $args 0<>"$DNSFIFO"' 'dnsmasq(\[[0-9]+\])?:' \
         'fallback $fb, engine $(dns_engine_label) [$DNSMASQ_BIN]'; do
  t_contains "$s" "$NETMON_SRC" "netmon 含 [$s]"
done
t_not_contains '/system/bin/dnsmasq $args' "$NETMON_SRC" "netmon 不再硬编码 /system/bin/dnsmasq 启动"
t_not_contains 'fb=single' "$NETMON_SRC" "dns_start 不再写死 fb=single（用 dns_fb_sig）"
t_contains 'oldfb=$(cat "$DNSFB" 2>/dev/null)' "$NETMON_SRC" "dns_start 比较 fallback 签名"
t_contains 'dns_engine_label' "$NETMON_SRC" "dns_status 显示引擎"

# ============================================================================ 5) smoke / release / THIRD-PARTY
echo "== 5. smoke / build-release / THIRD-PARTY =="
for s in '内置 bin/dnsmasq' 'Dnsmasq version 2.9' '--strict-order' '5353 使用模块内置 bin/dnsmasq' '--user= '; do
  t_contains "$s" "$SMOKE_SRC" "smoke 含 [$s]"
done
t_contains 'bin/dnsmasq' "$RELEASE_SRC" "build-release 校验 zip 含 bin/dnsmasq"
t_contains 'LICENSES/dnsmasq-GPL-2.0.txt' "$RELEASE_SRC" "build-release 校验 zip 含 dnsmasq 许可"
t_contains '## dnsmasq' "$THIRD" "THIRD-PARTY 有 dnsmasq 段"
t_contains '2.93' "$THIRD" "THIRD-PARTY 记录版本 2.93"
t_contains 'cc01926cb7f6a07ad2a8305b8e45a2b32944679eba1fb15d67de45fc64cfd7b1' "$THIRD" "THIRD-PARTY 记录二进制 sha256"
t_contains 'thekelleys.org.uk/dnsmasq/dnsmasq-2.93.tar.gz' "$THIRD" "THIRD-PARTY 记录对应源码地址"
t_contains 'LICENSES/dnsmasq-GPL-2.0.txt' "$THIRD" "THIRD-PARTY 链接许可证全文"
t_contains 'aarch64-linux-musl' "$THIRD" "THIRD-PARTY 记录构建目标"
t_contains 'Zig' "$THIRD" "THIRD-PARTY 记录 Zig 构建工具链"

t_summary
