#!/system/bin/sh
# tools/config-validate.sh —— config.conf 的离线校验器（docs/27 P2 / docs/29 §5.4）
#
# 契约在 conf/config.schema.tsv（校验 / 默认 / 文档一条链）。本脚本只读：
#   - 不 source、不 eval、不执行 config.conf；用 awk 逐行解析 shell 赋值语法。
#   - 值里的 $ / 反引号 / # / 引号按字面量处理；不展开变量、不执行命令。
#   - 未知键默认 warning（--strict 才 error）；重复键默认 warning（--strict error）；
#     缺失文档键仅 --strict 报 error；语法/类型/范围/枚举错误始终 error。
#   - --missing 额外报告 schema 中缺失的键（只报告，不改 error/warning 逻辑；缺键本身
#     在非 strict 下仍不是 error）。默认目标不存在时仍沿用跳过语义，不列缺键。
#   - 秘密值（schema secret=1，如 HOTSPOT_PASSWORD）在诊断里只显示 value=***。
#   - 空值 = 未设置（沿用脚本回退/默认；与 WebUI 留空约定一致），不参与类型检查。
#   - 仅解析单行赋值；行尾续行 \、裸 export KEY、数组/函数/if 等 shell 结构按语法错误拒绝。
#
# 用法：
#   sh tools/config-validate.sh                # 校验 $MODDIR/config.conf（不存在则跳过）
#   sh tools/config-validate.sh --file PATH    # 校验指定文件
#   sh tools/config-validate.sh PATH           # 同上（位置参数）
#   sh tools/config-validate.sh --example      # 校验 $MODDIR/config.conf.example
#   sh tools/config-validate.sh --strict       # 未知键 / 重复键 / 缺失文档键也按 error
#   sh tools/config-validate.sh --missing      # 追加报告 schema 缺失键（每行 MISSING<TAB>...；末尾 missing=N）
#   sh tools/config-validate.sh --missing --summary  # 计数行追加 missing=N
#   sh tools/config-validate.sh --missing --json     # JSON 顶层加 "missing":N 与 "missing_keys":[...]
#   sh tools/config-validate.sh --quiet        # 只输出 error（抑制 warning）
#   sh tools/config-validate.sh --summary      # 追加计数行
#   sh tools/config-validate.sh --json         # 输出 JSON（全部 issue；值已脱敏/截断）
#
# --missing 输出契约（稳定、可脚本消费）：
#   文本: 按 schema 顺序每个缺失键一行 "MISSING\t<key>\t<type>\t<default>\t<desc>"；
#         default 是 schema 原值（"-" 表示空），desc 不含 TAB（可能含空格）；最后一行
#         "missing=N"（与 --summary 同用时改为在 summary 行末尾追加 " missing=N"）。
#         缺键为 0 且无 --summary 时只输出 "missing=0"；--quiet 不抑制缺键报告。
#   JSON: 顶层追加 "missing":N 与 "missing_keys":[{key,type,rule,default,allow_empty,secret,desc},...]。
#   缺键本身不改变 error/warning 与退出码；--strict 仍按原逻辑把缺键记 error（exit 1）。
#
# 退出码：0 = 通过（非 strict 时 warning 允许）；1 = 有 error；2 = 用法/文件/schema 错。
set -u
LC_ALL=C
export LC_ALL

case "$0" in
  */*) SELF=${0%/*} ;;
  *) SELF=. ;;
esac
MODDIR=$(cd "$SELF/.." 2>/dev/null && pwd) || {
  echo "config-validate: cannot locate module directory" >&2
  exit 2
}
# 测试/打包可覆盖 schema 路径；默认用模块内契约。
SCHEMA=${CONFIG_SCHEMA:-$MODDIR/conf/config.schema.tsv}

usage() {
  cat <<'USAGE'
用法: config-validate.sh [选项] [PATH]

  (无目标)                 校验 $MODDIR/config.conf；文件不存在则跳过并 exit 0
  --file PATH, PATH        校验指定配置文件
  --example                校验 $MODDIR/config.conf.example
  --missing                追加报告 schema 中缺失的键（缺键本身不算 error；不改 error/warning 逻辑）
  --strict                 未知键 / 重复键 / 缺失文档键也按 error（默认仅 warning）
  --quiet, -q              只输出 error（抑制 warning；不抑制 --missing 报告）
  --summary                追加计数行：keys=N errors=N warnings=N（--missing 时再追加 missing=N）
  --json                   输出 JSON（含全部 issue；--missing 时加 missing/missing_keys；secret 始终为 ***）
  -h, --help               显示本帮助

输出: FILE:LINE: KEY: problem (value=...; expected=...)；缺失键没有行号。
--missing（文本）: 按 schema 顺序每个缺失键一行
  MISSING<TAB><key><TAB><type><TAB><default><TAB><说明>
  default 为 schema 原值（"-" 表示空）；末尾输出 missing=N；与 --summary 同用时改为在
  summary 行追加 missing=N。缺键为 0 且无 --summary 时只输出 missing=0。
--missing --json: 顶层追加 "missing":N 与 "missing_keys":[{key,type,rule,default,allow_empty,secret,desc},...]。
默认目标不存在时沿用原跳过语义（exit 0；--summary 显示 not found (skipped)；--missing 不列缺键）。
退出码: 0 通过（非 strict 允许 warning/缺键）；1 有 error；2 用法/文件/schema 错误。
不 source、不执行 config.conf；$ / 反引号 / # 在值里按字面量处理。
USAGE
}

MODE=default
TARGET=""
HAVE_TARGET=0
STRICT=0
QUIET=0
SUMMARY=0
JSON=0
MISSING=0

while [ $# -gt 0 ]; do
  case "$1" in
    --file)
      [ "$HAVE_TARGET" = 0 ] || { echo "config-validate: 只能指定一个配置目标" >&2; exit 2; }
      [ $# -ge 2 ] || { echo "config-validate: --file 需要 PATH" >&2; exit 2; }
      [ -n "$2" ] || { echo "config-validate: --file 的 PATH 不能为空" >&2; exit 2; }
      TARGET=$2; MODE=file; HAVE_TARGET=1; shift 2 ;;
    --file=*)
      [ "$HAVE_TARGET" = 0 ] || { echo "config-validate: 只能指定一个配置目标" >&2; exit 2; }
      TARGET=${1#--file=}
      [ -n "$TARGET" ] || { echo "config-validate: --file 的 PATH 不能为空" >&2; exit 2; }
      MODE=file; HAVE_TARGET=1; shift ;;
    --example)
      [ "$HAVE_TARGET" = 0 ] || { echo "config-validate: 只能指定一个配置目标" >&2; exit 2; }
      MODE=example; HAVE_TARGET=1; shift ;;
    --strict) STRICT=1; shift ;;
    --quiet|-q) QUIET=1; shift ;;
    --summary) SUMMARY=1; shift ;;
    --json) JSON=1; shift ;;
    --missing) MISSING=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        [ "$HAVE_TARGET" = 0 ] || { echo "config-validate: 只能指定一个配置目标" >&2; exit 2; }
        TARGET=$1; MODE=file; HAVE_TARGET=1; shift
      done ;;
    -*)
      echo "config-validate: 未知选项: $1" >&2
      exit 2 ;;
    *)
      [ "$HAVE_TARGET" = 0 ] || { echo "config-validate: 只能指定一个配置目标" >&2; exit 2; }
      TARGET=$1; MODE=file; HAVE_TARGET=1; shift ;;
  esac
done

case "$MODE" in
  default) FILE="$MODDIR/config.conf" ;;
  example) FILE="$MODDIR/config.conf.example" ;;
  file)    FILE="$TARGET" ;;
esac

[ -f "$SCHEMA" ] || { echo "config-validate: 找不到 schema: $SCHEMA" >&2; exit 2; }
if [ ! -f "$FILE" ]; then
  if [ "$MODE" = default ]; then
    if [ "$JSON" = 1 ]; then
      if [ "$STRICT" = 1 ]; then _st=true; else _st=false; fi
      printf '{"file":null,"ok":true,"skipped":true,"strict":%s,"keys":0,"errors":0,"warnings":0,"issues":[]}\n' "$_st"
    elif [ "$SUMMARY" = 1 ]; then
      printf '%s: not found (skipped)\n' "$FILE"
    fi
    exit 0
  fi
  echo "config-validate: 找不到配置文件: $FILE" >&2
  exit 2
fi

awk -v schema="$SCHEMA" -v fname="$FILE" -v strict="$STRICT" -v quiet="$QUIET" \
    -v summary="$SUMMARY" -v jsonout="$JSON" -v missing="$MISSING" -F '\t' '
# ------------------------------------------------------------------ 通用工具
function trim(s,    c) {
  while (length(s) > 0 && (substr(s, 1, 1) == " " || substr(s, 1, 1) == "\t")) s = substr(s, 2)
  while (length(s) > 0) {
    c = substr(s, length(s), 1)
    if (c != " " && c != "\t") break
    s = substr(s, 1, length(s) - 1)
  }
  return s
}

function is_hexstr(s, mn, mx,    i, n, c, h) {
  n = length(s)
  if (n < mn || n > mx) return 0
  h = "0123456789abcdefABCDEF"
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (index(h, c) == 0) return 0
  }
  return 1
}

function is_ipv4(s,    a, n, i, x) {
  n = split(s, a, "[.]")
  if (n != 4) return 0
  for (i = 1; i <= 4; i++) {
    if (a[i] !~ /^[0-9]+$/ || length(a[i]) > 3) return 0
    x = a[i] + 0
    if (x < 0 || x > 255) return 0
  }
  return 1
}

function is_mac(s,    a, n, i) {
  if (length(s) != 17) return 0
  n = split(s, a, ":")
  if (n != 6) return 0
  for (i = 1; i <= 6; i++) if (!is_hexstr(a[i], 2, 2)) return 0
  return 1
}

function is_mfr_token(tok,    p, hi, lo) {
  p = index(tok, ":")
  if (p == 0) return is_hexstr(tok, 1, 4)
  hi = substr(tok, 1, p - 1)
  lo = substr(tok, p + 1)
  if (!is_hexstr(hi, 1, 4)) return 0
  if (!is_hexstr(lo, 2, 1000)) return 0
  return 1
}

function is_host(s,    t, a, n, i, j, lab, c) {
  t = s
  if (substr(t, length(t), 1) == ".") t = substr(t, 1, length(t) - 1)
  if (length(t) == 0 || length(t) > 253) return 0
  n = split(t, a, "[.]")
  for (i = 1; i <= n; i++) {
    lab = a[i]
    if (length(lab) < 1 || length(lab) > 63) return 0
    if (substr(lab, 1, 1) == "-" || substr(lab, length(lab), 1) == "-") return 0
    for (j = 1; j <= length(lab); j++) {
      c = substr(lab, j, 1)
      if (index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-", c) == 0) return 0
    }
  }
  return 1
}

function is_domain_token(s,    t, a, n, i, j, lab, c) {
  t = s
  if (substr(t, 1, 2) == "*.") t = substr(t, 3)
  else if (substr(t, 1, 1) == ".") t = substr(t, 2)
  if (length(t) == 0) return 0
  n = split(t, a, "[.]")
  for (i = 1; i <= n; i++) {
    lab = a[i]
    if (length(lab) == 0) return 0
    for (j = 1; j <= length(lab); j++) {
      c = substr(lab, j, 1)
      if (index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-", c) == 0) return 0
    }
  }
  return 1
}

function is_iface(s,    i, c) {
  if (length(s) < 1 || length(s) > 15) return 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:@-", c) == 0) return 0
  }
  return 1
}

function is_pkg(s,    a, n, i, j, seg, c) {
  n = split(s, a, "[.]")
  if (n < 2) return 0
  for (i = 1; i <= n; i++) {
    seg = a[i]
    if (length(seg) == 0) return 0
    for (j = 1; j <= length(seg); j++) {
      c = substr(seg, j, 1)
      if (i == 1 && j == 1) {
        if (index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", c) == 0) return 0
      } else if (index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_", c) == 0) {
        return 0
      }
    }
  }
  return 1
}

function enum_has(rule, v,    a, n, i) {
  n = split(rule, a, "|")
  for (i = 1; i <= n; i++) if (a[i] == v) return 1
  return 0
}

function split_ws(s, a,    t) {
  t = s
  gsub(/\t/, " ", t)
  gsub(/ +/, " ", t)
  t = trim(t)
  if (t == "") return 0
  return split(t, a, " ")
}

# 未知键名是否像秘密（保守：避免把未知 token 打进日志）。
function looks_secret(k,    u) {
  u = toupper(k)
  if (u ~ /(PASS|SECRET|TOKEN|KEY|AUTH|CREDENTIAL|PRIVATE)/) return 1
  return 0
}

# 仅用于展示：secret 键 / 疑似秘密的未知键 → ***；空 → <empty>；过长截断。
function showval(k, v,    s) {
  if (ssecret[k] == "1") return "***"
  if (!(k in stype) && looks_secret(k)) return "***"
  s = trim(v)
  gsub(/\t/, " ", s)
  gsub(/\n/, " ", s)
  if (s == "") return "<empty>"
  if (length(s) > 120) s = substr(s, 1, 117) "..."
  return s
}

function add(line, key, sev, prob, val, expt) {
  nrec++
  R_line[nrec] = line
  R_key[nrec] = key
  R_sev[nrec] = sev
  R_prob[nrec] = prob
  R_val[nrec] = val
  R_exp[nrec] = expt
  if (sev == "error") nerr++
  else nwarn++
}

function jesc(s,    out, i, n, c) {
  out = ""
  n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\") out = out "\\\\"
    else if (c == "\"") out = out "\\\""
    else if (c == "\t") out = out "\\t"
    else if (c == CR) out = out "\\r"
    else if (c == "\n") out = out "\\n"
    else if (c < " ") out = out " "
    else out = out c
  }
  return out
}

# ------------------------------------------------------------------ 逐行解析
# 解析 shell 赋值行，不执行任何东西。返回 0=空白/注释，1=成功，-1=语法错误。
# 支持: KEY=value / KEY='...' / KEY="..." / 引号拼接（如 '\''）/ export KEY=... /
#       行尾空白+注释 / 首尾空白 / 行内空白（宽松，不要求 shell 那么严）。
function parse_line(s, out,    n, i, kc, c, key, val, j, closed, c2, hadws, depth) {
  out["key"] = ""
  out["val"] = ""
  out["err"] = ""
  s = trim(s)
  if (s == "" || substr(s, 1, 1) == "#") return 0
  if (substr(s, 1, 6) == "export" && (length(s) == 6 || substr(s, 7, 1) == " " || substr(s, 7, 1) == "\t")) {
    s = substr(s, 7)
    while (length(s) > 0 && (substr(s, 1, 1) == " " || substr(s, 1, 1) == "\t")) s = substr(s, 2)
    if (s == "") { out["err"] = "export without assignment"; return -1 }
  }
  n = length(s)
  kc = substr(s, 1, 1)
  if (!(kc ~ /[A-Za-z_]/)) { out["err"] = "not a KEY=value assignment"; return -1 }
  i = 2
  while (i <= n) {
    c = substr(s, i, 1)
    if (c ~ /[A-Za-z0-9_]/) i++
    else break
  }
  key = substr(s, 1, i - 1)
  while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
  if (i > n || substr(s, i, 1) != "=") { out["err"] = "not a KEY=value assignment"; return -1 }
  i++
  hadws = 0
  while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) { i++; hadws = 1 }
  val = ""
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == SQ) {
      i++
      j = index(substr(s, i), SQ)
      if (j == 0) { out["key"] = key; out["err"] = "unterminated single quote"; return -1 }
      val = val substr(s, i, j - 1)
      i += j
      continue
    }
    if (c == "\"") {
      i++
      closed = 0
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "\"") { closed = 1; i++; break }
        if (c == "\\") {
          i++
          c2 = substr(s, i, 1)
          if (c2 == "\"" || c2 == "\\" || c2 == "$" || c2 == "`") { val = val c2; i++ }
          else if (i <= n) { val = val "\\" }
          else { i++ }
        } else {
          val = val c
          i++
        }
      }
      if (!closed) { out["key"] = key; out["err"] = "unterminated double quote"; return -1 }
      continue
    }
    if (c == "\\") {
      i++
      if (i <= n) { val = val substr(s, i, 1); i++ }
      else { val = val "\\"; i++ }
      continue
    }
    # 未加引号的命令替换 / 反引号：按字面量吞进值里（含空格），绝不执行。
    # 这样含 $(...) / `...` 的配置不会因空格被误判成 trailing text。
    if (c == "$" && substr(s, i + 1, 1) == "(") {
      val = val "$("
      i += 2
      depth = 1
      while (i <= n && depth > 0) {
        c = substr(s, i, 1)
        if (c == "\\") {
          val = val c
          i++
          if (i <= n) { val = val substr(s, i, 1); i++ }
          continue
        }
        if (c == SQ) {
          val = val c
          i++
          while (i <= n && substr(s, i, 1) != SQ) { val = val substr(s, i, 1); i++ }
          if (i <= n) { val = val SQ; i++ }
          continue
        }
        if (c == "\"") {
          val = val c
          i++
          while (i <= n) {
            c2 = substr(s, i, 1)
            if (c2 == "\\") {
              val = val c2
              i++
              if (i <= n) { val = val substr(s, i, 1); i++ }
              continue
            }
            val = val c2
            i++
            if (c2 == "\"") break
          }
          continue
        }
        if (c == "(") depth++
        else if (c == ")") depth--
        val = val c
        i++
      }
      if (depth > 0) { out["key"] = key; out["err"] = "unterminated command substitution"; return -1 }
      continue
    }
    if (c == "`") {
      val = val c
      i++
      closed = 0
      while (i <= n) {
        c2 = substr(s, i, 1)
        if (c2 == "\\") {
          val = val c2
          i++
          if (i <= n) { val = val substr(s, i, 1); i++ }
          continue
        }
        val = val c2
        i++
        if (c2 == "`") { closed = 1; break }
      }
      if (!closed) { out["key"] = key; out["err"] = "unterminated backtick"; return -1 }
      continue
    }
    if (c == " " || c == "\t") break
    if (c == ";") { i++; break }
    if (c == "#" && hadws == 1 && val == "") { i = n + 1; break }
    val = val c
    i++
  }
  while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
  if (i <= n && substr(s, i, 1) == ";") {
    i++
    while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
  }
  if (i <= n) {
    if (substr(s, i, 1) == "#") {
      i = n + 1
    } else {
      out["key"] = key
      out["val"] = val
      out["err"] = "unexpected text after value"
      return -1
    }
  }
  out["key"] = key
  out["val"] = val
  return 1
}

# ------------------------------------------------------------------ 类型校验
# 成功返回 1；失败返回 0 并设置 VP（问题）/ VE（期望）。
function validate(k, v,    t, r, p, lo, hi, x, tmp, a, n, i, ok, tok, mac, vip) {
  t = stype[k]
  r = srule[k]
  if (v == "") {
    if (sallow[k] == "1") return 1
    VP = "empty value not allowed"
    VE = "non-empty"
    return 0
  }
  if (t == "bool") {
    if (v == "0" || v == "1") return 1
    VP = "invalid bool"; VE = "0|1"; return 0
  }
  if (t == "int" || t == "num") {
    if (t == "int") ok = (v ~ /^[+-]?[0-9]+$/)
    else ok = (v ~ /^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)$/)
    if (!ok) { VP = "invalid " t; VE = r; return 0 }
    p = index(r, "..")
    if (p == 0) return 1
    lo = substr(r, 1, p - 1) + 0
    hi = substr(r, p + 2) + 0
    x = v + 0
    if (x < lo || x > hi) { VP = "out of range"; VE = r; return 0 }
    return 1
  }
  if (t == "enum") {
    if (enum_has(r, v)) return 1
    VP = "invalid enum"; VE = r; return 0
  }
  if (t == "ipv4") {
    if (is_ipv4(v)) return 1
    VP = "invalid ipv4"; VE = "a.b.c.d"; return 0
  }
  if (t == "ipv4list") {
    n = split_ws(v, a)
    if (n == 0) { VP = "invalid ipv4 list"; VE = "space-separated IPv4"; return 0 }
    for (i = 1; i <= n; i++) {
      if (!is_ipv4(a[i])) { VP = "invalid ipv4 list"; VE = "space-separated IPv4"; return 0 }
    }
    return 1
  }
  if (t == "mac") {
    if (is_mac(v)) return 1
    VP = "invalid mac"; VE = "aa:bb:cc:dd:ee:ff"; return 0
  }
  if (t == "maclist") {
    n = split(v, a, ",")
    if (n == 0) { VP = "invalid mac list"; VE = "comma-separated MAC"; return 0 }
    for (i = 1; i <= n; i++) {
      if (!is_mac(trim(a[i]))) { VP = "invalid mac list"; VE = "comma-separated MAC"; return 0 }
    }
    return 1
  }
  if (t == "macset") {
    tmp = v
    gsub(/[,;]/, " ", tmp)
    n = split_ws(tmp, a)
    if (n == 0) { VP = "invalid mac list"; VE = "comma/space/semicolon separated MAC"; return 0 }
    for (i = 1; i <= n; i++) {
      if (!is_mac(a[i])) { VP = "invalid mac list"; VE = "comma/space/semicolon separated MAC"; return 0 }
    }
    return 1
  }
  if (t == "mfrlist") {
    n = split(v, a, ",")
    if (n == 0) { VP = "invalid manufacturer list"; VE = "FFFF or FFFF:hex[,..]"; return 0 }
    for (i = 1; i <= n; i++) {
      tok = trim(a[i])
      if (!is_mfr_token(tok)) { VP = "invalid manufacturer list"; VE = "FFFF or FFFF:hex[,..]"; return 0 }
    }
    return 1
  }
  if (t == "maplist") {
    tmp = v
    gsub(/;/, ",", tmp)
    n = split(tmp, a, ",")
    if (n == 0) { VP = "invalid vip map"; VE = "MAC=VIP[,..]"; return 0 }
    for (i = 1; i <= n; i++) {
      tok = trim(a[i])
      p = index(tok, "=")
      if (p == 0) { VP = "invalid vip map"; VE = "MAC=VIP[,..]"; return 0 }
      mac = trim(substr(tok, 1, p - 1))
      vip = trim(substr(tok, p + 1))
      if (!is_mac(mac) || !is_ipv4(vip) || vip == "192.168.1.1") {
        VP = "invalid vip map"; VE = "MAC=VIP[,..] (VIP != 192.168.1.1)"; return 0
      }
    }
    return 1
  }
  if (t == "domainlist") {
    tmp = v
    gsub(/,/, " ", tmp)
    n = split_ws(tmp, a)
    if (n == 0) { VP = "invalid domain list"; VE = "space/comma-separated suffixes"; return 0 }
    for (i = 1; i <= n; i++) {
      if (!is_domain_token(a[i])) { VP = "invalid domain list"; VE = "space/comma-separated suffixes"; return 0 }
    }
    return 1
  }
  if (t == "iface") {
    if (is_iface(v)) return 1
    VP = "invalid interface name"; VE = "1-15 chars [A-Za-z0-9_.:@-]"; return 0
  }
  if (t == "pkg") {
    if (is_pkg(v)) return 1
    VP = "invalid package name"; VE = "com.example.app"; return 0
  }
  if (t == "host") {
    if (is_host(v)) return 1
    VP = "invalid hostname"; VE = "DNS hostname"; return 0
  }
  if (t == "uid") {
    if (v == "companion") return 1
    if (v ~ /^[0-9]+$/ && (v + 0) <= 99999) return 1
    VP = "invalid uid"; VE = "0..99999 or companion"; return 0
  }
  if (t == "vpn_dns") {
    if (v == "auto" || v == "off" || is_ipv4(v)) return 1
    VP = "invalid VPN_SHARE_DNS"; VE = "auto|off|IPv4"; return 0
  }
  if (t == "vipaddr") {
    if (is_ipv4(v) && v != "192.168.1.1") return 1
    VP = "invalid vip address"; VE = "IPv4 != 192.168.1.1"; return 0
  }
  if (t == "string") return 1
  VP = "internal: unknown schema type"; VE = t; return 0
}

# ------------------------------------------------------------------ 主流程
BEGIN {
  CR = sprintf("%c", 13)
  SQ = sprintf("%c", 39)
  nrec = 0; nerr = 0; nwarn = 0; ndistinct = 0; lineno = 0
  schema_bad = 0; nschema = 0
  if (schema == "") { print "config-validate: schema path empty" > "/dev/stderr"; schema_bad = 1 }
  if (!schema_bad) {
    while ((getline line < schema) > 0) {
      while (length(line) > 0 && substr(line, length(line), 1) == CR) line = substr(line, 1, length(line) - 1)
      if (line == "" || substr(line, 1, 1) == "#") continue
      nf = split(line, COLS, "\t")
      if (COLS[1] == "key") continue
      if (nf < 7) {
        print "config-validate: schema 行列数不足 (" nf "): " line > "/dev/stderr"
        schema_bad = 1; continue
      }
      k = COLS[1]
      if (k in stype) { print "config-validate: schema 重复键: " k > "/dev/stderr"; schema_bad = 1 }
      t = COLS[2]
      if (t !~ /^(bool|int|num|enum|string|ipv4|ipv4list|mac|maclist|macset|mfrlist|maplist|domainlist|iface|pkg|host|uid|vpn_dns|vipaddr)$/) {
        print "config-validate: schema 未知类型: " k " type=" t > "/dev/stderr"
        schema_bad = 1
      }
      if (COLS[5] != "0" && COLS[5] != "1") { print "config-validate: schema allow_empty 非 0/1: " k > "/dev/stderr"; schema_bad = 1 }
      if (COLS[6] != "0" && COLS[6] != "1") { print "config-validate: schema secret 非 0/1: " k > "/dev/stderr"; schema_bad = 1 }
      order[++nschema] = k
      stype[k] = t
      srule[k] = COLS[3]
      sdef[k] = COLS[4]
      sallow[k] = COLS[5]
      ssecret[k] = COLS[6]
      sdesc[k] = COLS[7]
    }
    close(schema)
  }
  if (!schema_bad && nschema == 0) { print "config-validate: schema 为空: " schema > "/dev/stderr"; schema_bad = 1 }
  if (schema_bad) exit 2
}

{
  raw = $0
  while (length(raw) > 0 && substr(raw, length(raw), 1) == CR) raw = substr(raw, 1, length(raw) - 1)
  lineno++

  pr = parse_line(raw, P)
  if (pr == 0) next
  if (pr < 0) {
    pk = P["key"]; if (pk == "") pk = "-"
    # 语法错误行可能含有秘密，一律不回显值。
    add(lineno, pk, "error", "invalid syntax: " P["err"], "***", "")
    next
  }

  k = P["key"]
  v = P["val"]
  tv = trim(v)

  if (k in firstline) {
    sev = (strict == "1") ? "error" : "warning"
    add(lineno, k, sev, "duplicate key, first at line " firstline[k], showval(k, tv), "")
  } else {
    firstline[k] = lineno
  }
  if (!(k in seen)) { seen[k] = 1; ndistinct++ }

  if (!(k in stype)) {
    sev = (strict == "1") ? "error" : "warning"
    add(lineno, k, sev, "unknown key", showval(k, tv), "")
    next
  }

  if (!validate(k, tv)) add(lineno, k, "error", VP, showval(k, tv), VE)
}

END {
  if (schema_bad) exit 2

  if (strict == "1") {
    for (i = 1; i <= nschema; i++) {
      k = order[i]
      if (!(k in seen)) add(0, k, "error", "missing documented key", "<unset>", "")
    }
  }

  # --missing: 按 schema 顺序收集缺失键（缺键本身不是 error；只是报告）。
  nmiss = 0
  for (i = 1; i <= nschema; i++) {
    k = order[i]
    if (!(k in seen)) { nmiss++; missorder[nmiss] = k }
  }

  if (jsonout == "1") {
    jwarn = (quiet == "1") ? 0 : nwarn
    printf "{\"file\":\"%s\",\"strict\":%s,\"ok\":%s,\"keys\":%d,\"errors\":%d,\"warnings\":%d,\"issues\":[", jesc(fname), (strict == "1" ? "true" : "false"), (nerr == 0 ? "true" : "false"), ndistinct, nerr, jwarn
    firstjson = 1
    for (i = 1; i <= nrec; i++) {
      if (quiet == "1" && R_sev[i] == "warning") continue
      if (!firstjson) printf ","
      firstjson = 0
      if (R_line[i] > 0) lval = R_line[i]
      else lval = "null"
      printf "{\"line\":%s,\"key\":\"%s\",\"severity\":\"%s\",\"problem\":\"%s\",\"value\":\"%s\",\"expected\":\"%s\"}", lval, jesc(R_key[i]), R_sev[i], jesc(R_prob[i]), jesc(R_val[i]), jesc(R_exp[i])
    }
    printf "]"
    if (missing == "1") {
      printf ",\"missing\":%d,\"missing_keys\":[", nmiss
      for (i = 1; i <= nmiss; i++) {
        k = missorder[i]
        if (i > 1) printf ","
        printf "{\"key\":\"%s\",\"type\":\"%s\",\"rule\":\"%s\",\"default\":\"%s\",\"allow_empty\":\"%s\",\"secret\":\"%s\",\"desc\":\"%s\"}", jesc(k), jesc(stype[k]), jesc(srule[k]), jesc(sdef[k]), sallow[k], ssecret[k], jesc(sdesc[k])
      }
      printf "]"
    }
    printf "}\n"
    exit (nerr > 0 ? 1 : 0)
  }

  for (i = 1; i <= nrec; i++) {
    if (quiet == "1" && R_sev[i] == "warning") continue
    if (R_line[i] > 0) head = fname ":" R_line[i] ": " R_key[i] ": "
    else head = fname ": " R_key[i] ": "
    if (R_sev[i] == "warning") head = head "warning: "
    body = R_prob[i] " (value=" R_val[i]
    if (R_exp[i] != "") body = body "; expected=" R_exp[i]
    body = body ")"
    if (R_sev[i] == "error") body = body " [error]"
    printf "%s%s\n", head, body
  }
  if (missing == "1") {
    for (i = 1; i <= nmiss; i++) {
      k = missorder[i]
      printf "MISSING\t%s\t%s\t%s\t%s\n", k, stype[k], sdef[k], sdesc[k]
    }
  }
  if (summary == "1") {
    if (missing == "1") printf "%s: keys=%d errors=%d warnings=%d missing=%d\n", fname, ndistinct, nerr, nwarn, nmiss
    else printf "%s: keys=%d errors=%d warnings=%d\n", fname, ndistinct, nerr, nwarn
  } else if (missing == "1") {
    printf "missing=%d\n", nmiss
  }
  exit (nerr > 0 ? 1 : 0)
}
' "$FILE"
exit $?
