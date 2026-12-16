#!/system/bin/sh

# 显式给一份 PATH：KernelSU / 开机早期启动的 env 可能完全不带 PATH，那时
# date、setsid、grep 全都找不到——踩过一次 guard/super 因此空时间戳互拉 289 次。
PATH=/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin${PATH:+:$PATH}
export PATH
# tools/connlog.sh —— 最近的连接记录（只读采集，不改任何网络状态）
#
#   数据源：sing-box 的 Clash API（127.0.0.1:9090/connections）。客户端流量经
#   sb0 进 sing-box，所以这里能拿到**嗅探到的域名**、端口、协议、走了哪个出口
#   （chains）、以及双向字节数——比解析 conntrack 完整（短连接不会漏）。
#
#   输出：/data/local/tmp/ah_conn/conns.tsv，按 start 倒序保留最近 N 条。
#   列：id start_iso last_epoch src sport host dst dport proto chain rule up down
#
#   用法：connlog.sh start|stop|status|tick|list [N]|clear
MODDIR=$(cd "${0%/*}/.." && pwd)
DIR=/data/local/tmp/ah_conn
LOG=/data/local/tmp/auto_hotspot.log
PIDF="$DIR/connlog.pid"
LOCKD="$DIR/connlog.lock"
TSV="$DIR/conns.tsv"
API=http://127.0.0.1:9090/connections

: "${CONN_LOG:=1}"            # 0 = 不采集
: "${CONN_LOG_INTERVAL:=3}"   # 秒
: "${CONN_KEEP:=300}"         # 保留多少条

log() { echo "[$(date '+%m-%d %H:%M:%S')] [conn] $*" >> "$LOG"; }

# 把 Clash API 的 JSON 变成 TSV。一个 awk 进程处理完，避免每条连接起一堆 sed。
parse_json() {
  awk -v NOW="$(date +%s)" '
    function jstr(s, k,   p, q) {
      p = index(s, "\"" k "\":\"")
      if (!p) return ""
      q = substr(s, p + length(k) + 4)
      return substr(q, 1, index(q, "\"") - 1)
    }
    function jnum(s, k,   p, q) {
      p = index(s, "\"" k "\":")
      if (!p) return 0
      q = substr(s, p + length(k) + 3)
      if (!match(q, /^[0-9]+/)) return 0
      return substr(q, 1, RLENGTH) + 0
    }
    function chain_of(s,   p, q) {
      p = index(s, "\"chains\":[\"")
      if (!p) return ""
      q = substr(s, p + 11)
      return substr(q, 1, index(q, "\"") - 1)
    }
    BEGIN { now = NOW + 0 }
    {
      gsub(/\{"chains"/, "\n{\"chains\"")
      n = split($0, rec, "\n")
      for (i = 1; i <= n; i++) {
        s = rec[i]
        if (index(s, "\"id\":\"") == 0) continue
        id = jstr(s, "id")
        if (id == "") continue
        host = jstr(s, "host")
        dst = jstr(s, "destinationIP")
        dport = jstr(s, "destinationPort")
        net = jstr(s, "network")
        start = jstr(s, "start")
        rule = jstr(s, "rule"); gsub(/\\u003e/, ">", rule); gsub(/\\u003c/, "<", rule)
        gsub(/\t/, " ", rule)
        if (length(rule) > 60) rule = substr(rule, 1, 60)
        printf "%s\t%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\n", \
          id, start, now, jstr(s, "sourceIP"), jstr(s, "sourcePort"), host, dst, dport, \
          net, chain_of(s), rule, jnum(s, "upload"), jnum(s, "download")
      }
    }'
}

# 合并：同 id 保留最新一行；按 start 倒序；只留 N 条
merge() { # $1=新快照 $2=旧库 $3=输出
  awk -F'\t' -v KEEP="${CONN_KEEP:-300}" '
    FILENAME == ARGV[1] { if (NF >= 13) { if (!(($1) in seen) || $3 + 0 > last[$1] + 0) { row[$1] = $0; last[$1] = $3 + 0; seen[$1] = 1 } } next }
    FILENAME == ARGV[2] { if (NF >= 13) { if (!(($1) in seen) || $3 + 0 > last[$1] + 0) { row[$1] = $0; last[$1] = $3 + 0; seen[$1] = 1 } } next }
    END {
      n = 0
      for (id in row) { n++; order[n] = row[id] }
      # 按 start_iso（第 2 列，UTC 固定格式）降序：用插入排序，量小
      for (i = 2; i <= n; i++) {
        k = order[i]
        ks = split(k, ka, "\t") ? ka[2] : ""
        j = i - 1
        while (j >= 1) {
          split(order[j], ja, "\t")
          if (ja[2] >= ks) break
          order[j + 1] = order[j]
          j--
        }
        order[j + 1] = k
      }
      lim = (n < KEEP) ? n : KEEP
      for (i = 1; i <= lim; i++) print order[i]
    }' "$1" "$2"
}

tick() {
  [ "${CONN_LOG:-1}" = "1" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  mkdir -p "$DIR" 2>/dev/null
  # 只有中转在跑时才有意义（没有 sb0 就没有 sing-box，接口也会连不上）
  ip link show sb0 >/dev/null 2>&1 || return 0
  [ -f "$TSV" ] || : > "$TSV"          # awk 读不存在的文件会返回非零，先把库建出来
  tmp="$DIR/.snap.$$"
  curl -s -m 2 "$API" 2>/dev/null | parse_json > "$tmp" 2>/dev/null
  [ -s "$tmp" ] || { rm -f "$tmp"; return 0; }
  merge "$tmp" "$TSV" > "$DIR/.merge.$$" 2>/dev/null && mv -f "$DIR/.merge.$$" "$TSV"
  rm -f "$tmp"
  chmod 644 "$TSV" 2>/dev/null
}

alive() {
  local p
  p=$(cat "$PIDF" 2>/dev/null)
  [ -n "$p" ] && [ -d "/proc/$p" ] && case "$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ')" in *'connlog.sh'*) true;; *) false;; esac
}

case "${1:-list}" in
  start)
    [ "${CONN_LOG:-1}" = "1" ] || exit 0
    mkdir -p "$DIR"
    if ! mkdir "$LOCKD" 2>/dev/null; then
      if alive; then exit 0; fi
      rm -rf "$LOCKD"; mkdir "$LOCKD" 2>/dev/null || exit 0
    fi
    echo $$ > "$PIDF"
    trap 'rm -rf "$LOCKD"; rm -f "$PIDF"; exit 0' EXIT INT TERM
    log "started (interval ${CONN_LOG_INTERVAL}s, keep ${CONN_KEEP})"
    while true; do
      tick
      sleep "${CONN_LOG_INTERVAL:-3}"
    done
    ;;
  stop)
    p=$(cat "$PIDF" 2>/dev/null)
    [ -n "$p" ] && kill "$p" 2>/dev/null
    sleep 1
    rm -rf "$LOCKD" "$PIDF"
    log "stopped"
    ;;
  status)
    if alive; then echo "state=on"; else echo "state=off"; fi
    echo "rows=$(grep -c . "$TSV" 2>/dev/null || echo 0)"
    echo "keep=${CONN_KEEP:-300}"
    echo "interval=${CONN_LOG_INTERVAL:-3}"
    ;;
  tick) tick ;;
  list)
    n=${2:-${CONN_KEEP:-300}}
    [ -s "$TSV" ] || exit 0
    awk -F'\t' -v N="$n" -v NOW="$(date +%s)" '
      NR <= N {
        state = (NOW - $3 <= 8) ? "open" : "closed"
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", \
          $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, state
      }' "$TSV"
    ;;
  clear)
    : > "$TSV" 2>/dev/null
    echo "cleared"
    ;;
  *) echo "用法: connlog.sh start|stop|status|tick|list [N]|clear" >&2; exit 2 ;;
esac
