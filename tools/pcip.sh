#!/system/bin/sh
# 查热点内某台设备（按 MAC）当前的 IP
# 只在"热点自身网段"里找，避免残留 ARP 干扰
[ -z "$1" ] && { echo "用法: pcip.sh <MAC>" >&2; echo "例:   pcip.sh aa:bb:cc:dd:ee:ff" >&2; exit 2; }
MAC="$1"

ap_iface() {
  ip link 2>/dev/null \
    | grep -E '^[0-9]+: (wlan[1-9][0-9]*|ap[0-9]+|softap[0-9]+|swlan[0-9]+|ap_br_[a-z]+[0-9]+):' \
    | grep 'state UP' | head -1 | cut -d: -f2 | tr -d ' '
}

IFACE=$(ap_iface)
[ -z "$IFACE" ] && { echo "热点未开启" >&2; exit 1; }

PREFIX=$(ip -4 addr show dev "$IFACE" 2>/dev/null \
  | awk '/inet /{print $2}' | head -1 | cut -d/ -f1 \
  | awk -F. '{printf "%s.%s.%s", $1,$2,$3}')
[ -z "$PREFIX" ] && { echo "取不到热点网段" >&2; exit 1; }

pick() {
  ip neigh show dev "$IFACE" 2>/dev/null | awk -v mac="$MAC" -v pfx="$PREFIX" '
    {
      line = tolower($0); m = tolower(mac)
      if (index(line, m) == 0) next
      ip = $1
      if (ip ~ /:/) next                       # 跳过 IPv6
      if (index(ip, pfx ".") != 1) next        # 只要热点网段
      st = $NF
      if (st == "FAILED" || st == "INCOMPLETE") next
      if (st == "REACHABLE") { print ip; exit }
      if (last == "") last = ip
    }
    END { if (last != "") print last }'
}

IP=$(pick | head -1)

if [ -z "$IP" ]; then
  # ARP 里没有：扫一遍网段促成 ARP
  i=2
  while [ $i -le 254 ]; do
    (ping -c 1 -W 1 "$PREFIX.$i" >/dev/null 2>&1 &)
    i=$((i+1))
  done
  sleep 4
  IP=$(pick | head -1)
fi

if [ -n "$IP" ]; then
  echo "$IP"
  exit 0
fi
echo "未找到 MAC=$MAC（确认设备已连接热点并产生过流量）" >&2
exit 1
