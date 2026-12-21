#!/bin/sh
# 診斷：顯示 URL、fbink、IP、能不能抓到圖、看板是否在跑
D=/mnt/onboard/.adds/dashboard
URL=$(grep '^URL_BASE=' $D/run.sh | cut -d'"' -f2)
echo "URL: $URL"
for f in $D/fbink /mnt/onboard/.adds/koreader/fbink; do [ -x "$f" ] && echo "fbink OK: $f"; done
echo "IP: $(ifconfig 2>/dev/null | grep 'inet addr' | grep -v 127.0.0.1)"
if wget -q -T 6 -O /tmp/t.raw.gz "$URL/dashboard.raw.gz"; then echo "wget OK: $(wc -c < /tmp/t.raw.gz) bytes"; else echo "wget FAILED"; fi
[ -f /tmp/kobo-dashboard/main.pid ] && echo "running: $(cat /tmp/kobo-dashboard/main.pid)" || echo "not running"
[ -f $D/error.log ] && echo "error.log: $(cat $D/error.log)"
[ -f $D/battery.log ] && echo "battery.log 最後 3 筆:" && tail -n 3 $D/battery.log
[ -f $D/sleep.log ] && echo "sleep.log 最後 5 筆:" && tail -n 5 $D/sleep.log
