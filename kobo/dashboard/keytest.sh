#!/bin/sh
# 按鍵測試：執行後 20 秒內按幾下翻頁鍵，結果寫到 .adds/dashboard/keys.log
LOG=/mnt/onboard/.adds/dashboard/keys.log
cat /proc/bus/input/devices > "$LOG"
echo "---- events (dev type code value) ----" >> "$LOG"
for dev in /dev/input/event*; do
    ( while true; do
        set -- $(dd if="$dev" bs=16 count=1 2>/dev/null | od -An -tu2)
        [ "$5" = 1 ] && echo "$dev type=$5 code=$6 value=$7" >> "$LOG"
      done ) &
done
sleep 20
pkill -f "dd if=/dev/input" 2>/dev/null
kill $(jobs -p) 2>/dev/null
echo "done" >> "$LOG"
