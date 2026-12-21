#!/system/bin/sh
# tests/test_config_validate.sh —— conf/config.schema.tsv + tools/config-validate.sh 离线测试
#
# 覆盖：schema 行数/列/类型/规则/去重；schema 与 config.conf.example 的键覆盖 + default 一致；
#       --example --strict；默认目标/--file/位置参数；退出码 0/1/2；bool/int/range/enum/ip/mac/list；
#       未知键 warning（--strict error、--quiet 静默）；缺失键仅 --strict error；重复键 warning→strict error；
#       引号/转义/行内注释/空格/空值/逗号列表/export/CRLF；secret 不回显；不 source 不执行配置。
#       --missing（example=0 / subset 行数/键名/默认值 / --summary / --json / --strict / --quiet / 默认目标跳过）。
set -u
TESTDIR=$(cd "${0%/*}" && pwd)
ROOT=$(cd "$TESTDIR/.." && pwd)
SELF_SH=${AH_TEST_SH:-$(command -v sh)}
. "$TESTDIR/lib/testlib.sh"

WORK="${TMPDIR:-/tmp}/ah_test_config.$$"
rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

CV="$ROOT/tools/config-validate.sh"
SCHEMA="$ROOT/conf/config.schema.tsv"
EXAMPLE="$ROOT/config.conf.example"

OUT=""
RC=0
run_cv_at() {
  _cv=$1; shift
  OUT=$("$SELF_SH" "$_cv" "$@" 2>&1); RC=$?
}
run_cv() { run_cv_at "$CV" "$@"; }

# 取 schema 某键的某列：$1=key $2=列号（1=key 2=type 3=rule 4=default 5=allow_empty 6=secret 7=desc）
sf() { awk -F '\t' -v k="$1" -v f="$2" '$1 == k { print $f }' "$SCHEMA"; }

# ---------------------------------------------------------------- schema 自检
t_file "$SCHEMA" "conf/config.schema.tsv 存在"
t_file "$CV" "tools/config-validate.sh 存在"
t_file "$EXAMPLE" "config.conf.example 存在"
"$SELF_SH" -n "$CV" > "$WORK/syn.out" 2>&1
t_zero $? "config-validate.sh sh -n 通过"

ROWS=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" && NF > 0 { n++ } END { print n + 0 }' "$SCHEMA")
t_eq "$ROWS" "114" "schema 数据行 = 114（覆盖全部活跃键）"

BADCOLS=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" && NF > 0 {
  if (NF != 7 || $1 == "" || $2 == "" || $3 == "" || $4 == "" || $5 == "" || $6 == "" || $7 == "") bad++
} END { print bad + 0 }' "$SCHEMA")
t_eq "$BADCOLS" "0" "schema 每行 7 列且必填列非空"

DUPKEYS=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" { if (seen[$1]++) bad++ } END { print bad + 0 }' "$SCHEMA")
t_eq "$DUPKEYS" "0" "schema 键无重复"

BADFLAGS=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" {
  if (($5 != "0" && $5 != "1") || ($6 != "0" && $6 != "1")) bad++
} END { print bad + 0 }' "$SCHEMA")
t_eq "$BADFLAGS" "0" "allow_empty / secret 只能是 0 或 1"

BADTYPES=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" {
  if ($2 !~ /^(bool|int|num|enum|string|ipv4|ipv4list|mac|maclist|macset|mfrlist|maplist|domainlist|iface|pkg|host|uid|vpn_dns|vipaddr)$/) bad++
} END { print bad + 0 }' "$SCHEMA")
t_eq "$BADTYPES" "0" "schema 类型均在已知类型表内"

BADRULES=$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" {
  if ($2 == "bool" && $3 != "0|1") bad++
  else if (($2 == "int" || $2 == "num") && $3 !~ /^-?[0-9.]+\.\.-?[0-9.]+$/) bad++
  else if ($2 == "enum" && $3 == "") bad++
} END { print bad + 0 }' "$SCHEMA")
t_eq "$BADRULES" "0" "bool/int/num/enum 的 rule 形状合法"

# 覆盖：schema 键集 == config.conf.example 的活跃键集（无缺、无多）。
COV=$(awk -F '\t' '
  FNR == NR {
    if ($1 !~ /^#/ && $1 != "key" && NF >= 7) s[$1] = 1
    next
  }
  /^[A-Za-z_][A-Za-z0-9_]*=/ {
    k = $0; sub(/=.*/, "", k); e[k] = 1
  }
  END {
    miss = 0; extra = 0
    for (k in s) if (!(k in e)) miss++
    for (k in e) if (!(k in s)) extra++
    print miss, extra
  }' "$SCHEMA" "$EXAMPLE")
t_eq "$COV" "0 0" "schema 与 example 活跃键完全一致（schema=114 / example=114）"

# default 列 == config.conf.example 的值（去引号；空值记为 -）。
DEFAULTS=$(awk -F '\t' '
  FNR == NR {
    if ($1 !~ /^#/ && $1 != "key" && NF >= 7) d[$1] = $4
    next
  }
  /^[A-Za-z_][A-Za-z0-9_]*=/ {
    k = $0; sub(/=.*/, "", k)
    v = $0; sub(/^[A-Za-z_][A-Za-z0-9_]*=/, "", v)
    sub(/[ \t]+$/, "", v)
    if (length(v) >= 2 && substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") v = substr(v, 2, length(v) - 2)
    if (v == "") v = "-"
    if (!(k in d) || d[k] != v) bad++
  }
  END { print bad + 0 }' "$SCHEMA" "$EXAMPLE")
t_eq "$DEFAULTS" "0" "schema default 列与 example 值一致（去引号；空=-）"

# 抽查语义（范围/枚举/bool/秘密标记；任务里点名的规则）。
t_eq "$(sf MAX_CLIENTS 2)" "int" "MAX_CLIENTS 是 int"
t_eq "$(sf MAX_CLIENTS 3)" "0..10000" "MAX_CLIENTS 范围含 0（>=0）"
t_eq "$(sf POLL_INTERVAL 3)" "1..86400" "POLL_INTERVAL 最小 1"
t_eq "$(sf VIP_LOST_CONFIRM 3)" "1..10000" "VIP_LOST_CONFIRM 最小 1"
t_eq "$(sf PORTAL_PORT 3)" "1..65535" "PORTAL_PORT 范围 1-65535"
t_eq "$(sf VPN_SHARE 3)" "auto|on|off" "VPN_SHARE 枚举含 auto/on/off"
t_eq "$(sf BEACON_ENABLE 2)" "bool" "BEACON_ENABLE 是 bool"
t_eq "$(sf HOTSPOT_PASSWORD 6)" "1" "HOTSPOT_PASSWORD 标为 secret"
t_eq "$(awk -F '\t' '$1 !~ /^#/ && $1 != "key" && $6 == "1" { print $1 }' "$SCHEMA")" \
     "HOTSPOT_PASSWORD" "schema 中仅 HOTSPOT_PASSWORD 为 secret"
t_eq "$(sf HOTSPOT_PASSWORD 4)" "CHANGE_ME" "secret 的 default 只是示例占位（非真实密码）"
t_eq "$(sf HOTSPOT_SSID 5)" "0" "HOTSPOT_SSID 必须非空"
t_eq "$(sf HOTSPOT_CHANNEL_FREQ 5)" "1" "HOTSPOT_CHANNEL_FREQ 允许空（不强制）"

# ---------------------------------------------------------------- example / CLI
run_cv --example --strict
t_zero "$RC" "--example --strict 通过（example 覆盖全部 114 键）"
t_eq "$OUT" "" "example strict 无输出"

run_cv --example --strict --summary
t_zero "$RC" "--example --strict --summary 通过"
t_contains "keys=114 errors=0 warnings=0" "$OUT" "summary 计数：114 keys / 0 errors / 0 warnings"

run_cv --example --strict --quiet
t_zero "$RC" "--example --strict --quiet 通过"
t_eq "$OUT" "" "example strict quiet 无输出"

run_cv --help
t_zero "$RC" "--help 退出 0"
t_contains "用法" "$OUT" "--help 打印用法"

run_cv --bogus-option
t_eq "$RC" "2" "未知选项 exit 2"
run_cv --example "$EXAMPLE"
t_eq "$RC" "2" "同时给 --example 与位置参数 exit 2"
run_cv --file "$WORK/no-such-file.conf"
t_eq "$RC" "2" "显式文件不存在 exit 2"
run_cv --file
t_eq "$RC" "2" "--file 缺少 PATH exit 2"

# 默认目标：$MODDIR/config.conf（不存在则跳过；用拷贝出来的临时模块验证路径解析）。
M="$WORK/mod"
mkdir -p "$M/tools" "$M/conf"
cp "$CV" "$M/tools/config-validate.sh" || { echo "!! 拷贝 config-validate.sh 失败"; exit 1; }
cp "$SCHEMA" "$M/conf/config.schema.tsv" || { echo "!! 拷贝 schema 失败"; exit 1; }
cp "$EXAMPLE" "$M/config.conf.example" || { echo "!! 拷贝 example 失败"; exit 1; }

run_cv_at "$M/tools/config-validate.sh" --quiet
t_zero "$RC" "默认目标 config.conf 不存在时跳过并 exit 0"
t_eq "$OUT" "" "默认目标不存在时 --quiet 无输出"

run_cv_at "$M/tools/config-validate.sh" --missing --summary
t_zero "$RC" "默认目标不存在时 --missing 仍跳过 exit 0（不列缺键）"
t_contains "not found (skipped)" "$OUT" "--missing + 默认目标缺失：summary 显示 skipped"
t_not_contains "MISSING" "$OUT" "--missing + 默认目标缺失：不输出 MISSING 行"

cp "$EXAMPLE" "$M/config.conf"
run_cv_at "$M/tools/config-validate.sh" --quiet
t_zero "$RC" "默认目标读取模块内 config.conf 并通过"
t_eq "$OUT" "" "默认目标通过时 --quiet 无输出"
run_cv_at "$M/tools/config-validate.sh" --example --strict --quiet
t_zero "$RC" "临时模块内 --example 使用自己的 MODDIR/config.conf.example"

run_cv --file "$EXAMPLE" --strict --quiet
t_zero "$RC" "--file PATH 校验 example 通过"
run_cv "$EXAMPLE" --strict --quiet
t_zero "$RC" "位置参数 PATH 校验 example 通过"
run_cv "--file=$EXAMPLE" --strict --quiet
t_zero "$RC" "--file=PATH 形式通过"

# ---------------------------------------------------------------- 合法配置
# 设备上可能把 CPU_WATCH 追加在末尾；去掉原行再追加，仍是 114 键；密码带 $ / 反引号 / #。
grep -v -e '^CPU_WATCH=' -e '^HOTSPOT_PASSWORD=' "$EXAMPLE" > "$WORK/runtime.conf"
printf '%s\n' 'HOTSPOT_PASSWORD="p@ss$w0rd `tick` #hash"' 'CPU_WATCH=1' >> "$WORK/runtime.conf"
run_cv --file "$WORK/runtime.conf" --strict --quiet
t_zero "$RC" "合法运行时配置（114 键，含特殊字符密码、CPU_WATCH 在末尾）通过 strict"
t_eq "$OUT" "" "合法运行时配置 --quiet 无输出"

# 引号 / 行内注释 / export / 空格 / 空值 / 逗号与空格列表 / 分号映射 / IP 列表。
cat > "$WORK/quoted.conf" <<'EOF'
# quoted / commented / export / empty / list cases

  HOTSPOT_SSID="My # WiFi"   # trailing comment
HOTSPOT_SECURITY=wpa2
HOTSPOT_PASSWORD='p@ss$word`x#y'
HOTSPOT_BAND="5"
HOTSPOT_CHANNEL_FREQ=""
HOTSPOT_CHANNEL_WIDTH=""
POLL_INTERVAL = "30"   # lenient spaces around = and quoted value
BEACON_MAC=aa:bb:cc:dd:ee:ff,11:22:33:44:55:66
BEACON_MFR=FFFE:48656c6c6f
SPLIT_DIRECT="deepseek.com example.cn"
VIP_PC_MAC="aa:bb:cc:dd:ee:ff, 11:22:33:44:55:66"
VIP_MAP="aa:bb:cc:dd:ee:ff=192.168.1.3;11:22:33:44:55:66=192.168.1.4"
DNS_PROBE_EXPECT="1.1.1.1 1.0.0.1"
VPN_SHARE=on
export NOTIFY="0"
EOF
run_cv --file "$WORK/quoted.conf" --quiet
t_zero "$RC" "引号/注释/空格/空值/逗号列表/export 的配置通过（非 strict 允许缺失键）"
t_eq "$OUT" "" "quoted 配置 --quiet 无输出"

# POSIX 单引号拼接：'Bob'\''s WiFi' -> Bob's WiFi
cat > "$WORK/squotes.conf" <<'EOF'
HOTSPOT_SSID='Bob'\''s WiFi'
HOTSPOT_PASSWORD='p@ss$word`x#y'
EOF
run_cv --file "$WORK/squotes.conf" --quiet
t_zero "$RC" "单引号拼接值可解析（'\'' 转义）"

# CRLF：逐行加 \r；strict 下应完全通过。
awk '{ printf "%s\r\n", $0 }' "$EXAMPLE" > "$WORK/crlf.conf"
run_cv --file "$WORK/crlf.conf" --strict --quiet
t_zero "$RC" "CRLF 配置在 strict 下通过"
t_eq "$OUT" "" "CRLF 配置 --quiet 无输出"

# ---------------------------------------------------------------- 非法类型 / 范围 / 枚举
sed 's/^NETMON=1$/NETMON=yes/' "$EXAMPLE" > "$WORK/bad_bool.conf"
NETMON_LINE=$(grep -n '^NETMON=' "$EXAMPLE" | cut -d: -f1)
run_cv --file "$WORK/bad_bool.conf" --quiet
t_nonzero "$RC" "非法 bool 失败（exit 1）"
t_contains "$NETMON_LINE: NETMON: invalid bool" "$OUT" "诊断带行号，指出 invalid bool"
t_contains "value=yes" "$OUT" "诊断显示非法值"
t_contains "expected=0|1" "$OUT" "诊断显示 bool 期望 0|1"
t_contains "[error]" "$OUT" "error 行带 [error] 标记"

sed 's/^POLL_INTERVAL=30$/POLL_INTERVAL=abc/' "$EXAMPLE" > "$WORK/bad_int.conf"
run_cv --file "$WORK/bad_int.conf" --quiet
t_nonzero "$RC" "非法 int 失败"
t_contains "POLL_INTERVAL: invalid int" "$OUT" "诊断指出 invalid int"
t_contains "value=abc; expected=1..86400" "$OUT" "诊断带 int 范围"

sed -e 's/^PORTAL_PORT=8088$/PORTAL_PORT=70000/' \
    -e 's/^MAX_CLIENTS=0$/MAX_CLIENTS=-1/' \
    -e 's/^VIP_LOST_CONFIRM=3$/VIP_LOST_CONFIRM=0/' \
    -e 's/^POLL_INTERVAL=30$/POLL_INTERVAL=0/' "$EXAMPLE" > "$WORK/bad_range.conf"
run_cv --file "$WORK/bad_range.conf" --quiet --summary
t_nonzero "$RC" "越界范围失败"
t_contains "PORTAL_PORT: out of range (value=70000; expected=1..65535)" "$OUT" "PORTAL_PORT 越界诊断"
t_contains "MAX_CLIENTS: out of range (value=-1; expected=0..10000)" "$OUT" "MAX_CLIENTS 负值诊断"
t_contains "VIP_LOST_CONFIRM: out of range (value=0; expected=1..10000)" "$OUT" "VIP_LOST_CONFIRM=0 诊断"
t_contains "POLL_INTERVAL: out of range (value=0; expected=1..86400)" "$OUT" "POLL_INTERVAL=0 诊断"
t_contains "errors=4 warnings=0" "$OUT" "4 个越界项合计 4 error"

sed -e 's/^VPN_SHARE=auto$/VPN_SHARE=banana/' \
    -e 's/^HOTSPOT_SECURITY="wpa2"$/HOTSPOT_SECURITY="wpa"/' \
    -e 's/^HOTSPOT_BAND="5"$/HOTSPOT_BAND="7"/' "$EXAMPLE" > "$WORK/bad_enum.conf"
run_cv --file "$WORK/bad_enum.conf" --quiet
t_nonzero "$RC" "非法枚举失败"
t_contains "VPN_SHARE: invalid enum (value=banana; expected=auto|on|off)" "$OUT" "VPN_SHARE 枚举诊断"
t_contains "HOTSPOT_SECURITY: invalid enum" "$OUT" "HOTSPOT_SECURITY 枚举诊断"
t_contains "HOTSPOT_BAND: invalid enum" "$OUT" "HOTSPOT_BAND 枚举诊断"

sed -e 's/^BEACON_MAC=$/BEACON_MAC=aa:bb:cc:dd:ee:ff,zz:22:33:44:55:66/' \
    -e 's/^PHONE_ALIAS_IP=""$/PHONE_ALIAS_IP="999.1.1.1"/' \
    -e 's/^VIP_MAP=$/VIP_MAP=bad/' \
    -e 's/^PROXY_PKG=""$/PROXY_PKG="notapkg"/' \
    -e 's/^SB_UID=0$/SB_UID=100000/' "$EXAMPLE" > "$WORK/bad_types.conf"
run_cv --file "$WORK/bad_types.conf" --quiet
t_nonzero "$RC" "非法 IPv4/MAC/list/pkg/uid 失败"
t_contains "BEACON_MAC: invalid mac list" "$OUT" "非法 MAC 列表诊断"
t_contains "PHONE_ALIAS_IP: invalid ipv4" "$OUT" "非法 IPv4 诊断"
t_contains "VIP_MAP: invalid vip map" "$OUT" "非法 VIP_MAP 诊断"
t_contains "PROXY_PKG: invalid package name" "$OUT" "非法包名诊断"
t_contains "SB_UID: invalid uid" "$OUT" "非法 uid 诊断"

# a.b.c.d 每段 0-255；VIP 不允许占用 192.168.1.1；VIP_MAP 的 VIP 同样。
sed -e 's/^VIP_ADDR=192.168.1.2$/VIP_ADDR=192.168.1.1/' "$EXAMPLE" > "$WORK/bad_vip.conf"
run_cv --file "$WORK/bad_vip.conf" --quiet
t_nonzero "$RC" "VIP_ADDR=192.168.1.1 被拒"
t_contains "VIP_ADDR: invalid vip address" "$OUT" "VIP 地址诊断"

sed 's/^BEACON_ENABLE=0$/BEACON_ENABLE=2/' "$EXAMPLE" > "$WORK/bad_bool2.conf"
run_cv --file "$WORK/bad_bool2.conf" --quiet
t_nonzero "$RC" "bool 只接受 0/1（2 被拒）"

# ---------------------------------------------------------------- 未知键 / 缺失键
cp "$EXAMPLE" "$WORK/unknown.conf"
printf '\nZZ_UNKNOWN_KNOB=42\n' >> "$WORK/unknown.conf"
run_cv --file "$WORK/unknown.conf" --summary
t_zero "$RC" "未知键默认只 warning，exit 0"
t_contains "ZZ_UNKNOWN_KNOB: warning: unknown key (value=42)" "$OUT" "未知键默认 warning 并显示值"
t_contains "warnings=1" "$OUT" "summary 计入 1 warning"
t_not_contains "[error]" "$OUT" "warning 行不带 [error]"
run_cv --file "$WORK/unknown.conf" --strict --quiet
t_nonzero "$RC" "--strict 下未知键是 error"
t_contains "ZZ_UNKNOWN_KNOB: unknown key" "$OUT" "--strict 未知键输出（无 warning 前缀）"
t_contains "[error]" "$OUT" "--strict 未知键带 [error]"
t_not_contains "warning:" "$OUT" "--strict 未知键不再标 warning"
run_cv --file "$WORK/unknown.conf" --quiet
t_zero "$RC" "--quiet 下未知键 warning 不影响 exit 0"
t_eq "$OUT" "" "--quiet 抑制未知键 warning"
run_cv --file "$WORK/unknown.conf" --quiet --json
t_zero "$RC" "--quiet --json 下未知键 warning 不影响 exit 0"
t_not_contains "ZZ_UNKNOWN_KNOB" "$OUT" "--quiet --json 不输出 warning issue"
t_contains '"warnings":0' "$OUT" "--quiet --json 的 warning 计数归零"

grep -v '^NETMON_SNIFF=' "$EXAMPLE" > "$WORK/missing.conf"
run_cv --file "$WORK/missing.conf" --quiet
t_zero "$RC" "缺失文档键默认允许（缺键=脚本默认）"
t_eq "$OUT" "" "缺失键非 strict 无输出"
run_cv --file "$WORK/missing.conf" --strict --summary
t_nonzero "$RC" "--strict 把缺失文档键当 error"
t_contains "NETMON_SNIFF: missing documented key" "$OUT" "缺失键诊断（无行号）"
t_contains "keys=113 errors=1 warnings=0" "$OUT" "缺失 1 键 summary：113 keys / 1 error"

# ---------------------------------------------------------------- 重复键
cp "$EXAMPLE" "$WORK/dup.conf"
printf '\nCPU_WATCH=1\n' >> "$WORK/dup.conf"
CPU_LINE=$(grep -n '^CPU_WATCH=' "$EXAMPLE" | cut -d: -f1)
run_cv --file "$WORK/dup.conf" --summary
t_zero "$RC" "重复键默认只 warning，exit 0"
t_contains "CPU_WATCH: warning: duplicate key, first at line $CPU_LINE (value=1)" "$OUT" "重复键指向首次行号"
t_contains "warnings=1" "$OUT" "重复键计入 1 warning"
run_cv --file "$WORK/dup.conf" --strict --quiet
t_nonzero "$RC" "--strict 下重复键是 error"
t_contains "CPU_WATCH: duplicate key, first at line $CPU_LINE" "$OUT" "--strict 重复键诊断"
run_cv --file "$WORK/dup.conf" --quiet
t_zero "$RC" "重复键 warning 在 --quiet 下 exit 0"
t_eq "$OUT" "" "--quiet 抑制重复键 warning"

# ---------------------------------------------------------------- 秘密值不回显
cp "$EXAMPLE" "$WORK/secret.conf"
printf '\nHOTSPOT_PASSWORD="LeakMe-9f3a"\nMY_API_TOKEN=TopSecretToken42\n' >> "$WORK/secret.conf"
run_cv --file "$WORK/secret.conf" --summary
t_zero "$RC" "重复 HOTSPOT_PASSWORD + 未知 token 仍只 warning"
t_contains "HOTSPOT_PASSWORD: warning: duplicate key" "$OUT" "secret 重复键被诊断"
t_contains "MY_API_TOKEN: warning: unknown key" "$OUT" "未知 token 键被诊断"
t_contains "value=***" "$OUT" "secret 值显示为 ***"
t_not_contains "LeakMe-9f3a" "$OUT" "文本输出不泄露 HOTSPOT_PASSWORD 值"
t_not_contains "TopSecretToken42" "$OUT" "文本输出不泄露疑似 secret 的未知键值"
run_cv --file "$WORK/secret.conf" --json
t_not_contains "LeakMe-9f3a" "$OUT" "--json 输出不泄露 HOTSPOT_PASSWORD 值"
t_not_contains "TopSecretToken42" "$OUT" "--json 输出不泄露未知 token 值"
t_contains '"value":"***"' "$OUT" "--json 里 secret 值为 ***"

# ---------------------------------------------------------------- 不 source / 不执行
PWN="$WORK/pwned"
cat > "$WORK/unsafe.tmpl" <<'EOF'
HOTSPOT_SSID="$(touch __PWN__)"
HOTSPOT_PASSWORD="`touch __PWN__`"
HOTSPOT_SSID=$(touch __PWN__)
HOTSPOT_PASSWORD=`touch __PWN__`
EOF
sed "s#__PWN__#$PWN#g" "$WORK/unsafe.tmpl" > "$WORK/unsafe.conf"
run_cv --file "$WORK/unsafe.conf" --quiet
t_zero "$RC" "值里的 \$() / 反引号按字面量接受（不执行）"
if [ -e "$PWN" ]; then t_bad "config-validate 执行了 config 里的命令替换"; else t_ok "config-validate 未执行 config 里的命令替换"; fi

printf 'POLL_INTERVAL=30\ntouch %s/cmd_pwned\n' "$WORK" > "$WORK/cmd.conf"
run_cv --file "$WORK/cmd.conf" --quiet
t_nonzero "$RC" "非赋值的 shell 命令行按语法错误拒绝"
t_contains "invalid syntax" "$OUT" "非赋值行诊断 invalid syntax"
if [ -e "$WORK/cmd_pwned" ]; then t_bad "config-validate 执行了 config 里的命令行"; else t_ok "config-validate 未执行 config 里的命令行"; fi

# ---------------------------------------------------------------- --json
run_cv --example --strict --json
t_zero "$RC" "--example --strict --json 退出 0"
t_contains '"ok":true' "$OUT" "json ok=true"
t_contains '"keys":114' "$OUT" "json keys=114"
t_contains '"errors":0' "$OUT" "json errors=0"
t_contains '"warnings":0' "$OUT" "json warnings=0"
if command -v node >/dev/null 2>&1; then
  printf '%s' "$OUT" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))' 2>/dev/null
  t_zero $? "example --json 是合法 JSON（node 校验）"
else
  t_ok "跳过 node JSON 语法校验（无 node）"
fi

run_cv --file "$WORK/bad_bool.conf" --json
t_nonzero "$RC" "json 模式非法配置仍 exit 1"
t_contains '"ok":false' "$OUT" "json ok=false"
t_contains '"errors":1' "$OUT" "json errors=1"
t_contains '"key":"NETMON"' "$OUT" "json issue 带 key"
if command -v node >/dev/null 2>&1; then
  printf '%s' "$OUT" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))' 2>/dev/null
  t_zero $? "错误 --json 是合法 JSON（node 校验）"
else
  t_ok "跳过 node JSON 语法校验（无 node）"
fi

# ---------------------------------------------------------------- --missing 报告
run_cv --example --missing
t_zero "$RC" "--example --missing 退出 0（缺键本身不算 error）"
t_eq "$OUT" "missing=0" "--missing 在 114 键 example 上输出 missing=0（无 MISSING 行）"

run_cv --example --missing --summary
t_zero "$RC" "--example --missing --summary 退出 0"
t_contains "keys=114 errors=0 warnings=0 missing=0" "$OUT" "--missing --summary 在 summary 行追加 missing=0"

run_cv --example --missing --json
t_zero "$RC" "--example --missing --json 退出 0"
t_contains '"missing":0' "$OUT" "--missing --json 顶层含 missing=0"
t_contains '"missing_keys":[]' "$OUT" "--missing --json 无缺键时 missing_keys 为空数组"
if command -v node >/dev/null 2>&1; then
  printf '%s' "$OUT" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))' 2>/dev/null
  t_zero $? "--missing --json（无缺键）是合法 JSON（node 校验）"
else
  t_ok "跳过 node JSON 语法校验（无 node）"
fi

# 只含 3 键的临时文件：缺 111 键；列出键名/类型/默认值，已有键不列。
cat > "$WORK/few.conf" <<'EOF'
HOTSPOT_SSID="My WiFi"
POLL_INTERVAL=30
VPN_SHARE=auto
EOF
run_cv --file "$WORK/few.conf" --missing --summary
t_zero "$RC" "subset 缺 111 键非 strict 仍 exit 0（--missing --summary）"
t_contains "keys=3 errors=0 warnings=0 missing=111" "$OUT" "--missing --summary: keys=3 / missing=111"
t_eq "$(printf '%s\n' "$OUT" | grep -c '^MISSING')" "111" "--missing 每行一个缺失键（111 行）"
t_eq "$(printf '%s\n' "$OUT" | grep '^MISSING' | sed -n '1p' | cut -f1-4)" \
     "$(printf 'MISSING\tMIN_BATTERY_LEVEL\tint\t50')" \
     "MISSING 首行按 schema 顺序且 key/type/default 列正确"
t_contains "$(printf 'MISSING\tBEACON_MAC\tmaclist\t-\t')" "$OUT" "空默认值在 MISSING 行显示为 -"
t_contains "$(printf 'MISSING\tDNS_PROBE_EXPECT\tipv4list\t1.1.1.1 1.0.0.1\t')" "$OUT" "含空格默认值按 TAB 列原样输出"
t_not_contains "$(printf 'MISSING\tPOLL_INTERVAL\t')" "$OUT" "已有键不列入 MISSING"

run_cv --file "$WORK/few.conf" --missing --json
t_zero "$RC" "subset --missing --json 退出 0"
t_contains '"missing":111' "$OUT" "--missing --json 含 missing=111"
t_contains '"key":"MIN_BATTERY_LEVEL"' "$OUT" "--missing --json missing_keys 含键名"
if command -v node >/dev/null 2>&1; then
  printf '%s' "$OUT" | node -e 'JSON.parse(require("fs").readFileSync(0,"utf8"))' 2>/dev/null
  t_zero $? "--missing --json（111 缺键）是合法 JSON（node 校验）"
else
  t_ok "跳过 node JSON 语法校验（无 node）"
fi

# --strict 兼容原行为：缺键仍是 error（exit 1），同时 --missing 仍给出报告。
run_cv --file "$WORK/few.conf" --missing --strict --summary
t_nonzero "$RC" "--missing --strict：缺键仍按 error 处理（exit 1）"
t_contains "NETMON_SNIFF: missing documented key" "$OUT" "--strict 缺键诊断保持原样"
t_contains "errors=111" "$OUT" "--strict 下 errors=111"
t_contains "missing=111" "$OUT" "--strict 与 --missing 同用：summary 仍含 missing=111"

# --quiet 只抑制 warning，不抑制显式请求的 --missing 报告。
run_cv --file "$WORK/few.conf" --missing --quiet
t_zero "$RC" "--missing --quiet 退出 0"
t_contains "$(printf 'MISSING\tMIN_BATTERY_LEVEL\tint\t50\t')" "$OUT" "--quiet 不抑制 --missing 报告"

# --missing 不吞掉原有 error，也不改退出码：bad_bool 仍是 114 键 → missing=0。
run_cv --file "$WORK/bad_bool.conf" --missing --summary
t_nonzero "$RC" "--missing 不改原有 error 的退出码（bad_bool 仍 exit 1）"
t_contains "keys=114 errors=1 warnings=0 missing=0" "$OUT" "--missing + error：summary 仍 errors=1 / missing=0"

t_summary
