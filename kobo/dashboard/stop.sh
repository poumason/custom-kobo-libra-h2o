#!/bin/sh
RUN=/tmp/kobo-dashboard
[ -f "$RUN/main.pid" ] && kill "$(cat "$RUN/main.pid")" 2>/dev/null
sleep 1
# 監聽按鍵的 dd 卡在 read 上，順手清掉
pkill -f "dd if=/dev/input" 2>/dev/null
rm -f "$RUN/main.pid" "$RUN/sleep.pid"
