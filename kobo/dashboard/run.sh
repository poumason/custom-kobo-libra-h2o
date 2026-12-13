#!/bin/sh
# Kobo 端：天氣行事曆看板 + 相簿
#   翻頁鍵「下一頁」→ 下一張；「上一頁」→ 上一張
#   順序：看板 → 照片1 → 照片2 → … → 看板
#   停在照片時，每 PHOTO_INTERVAL 秒自動換下一張 (只在照片間輪播)

URL_BASE="http://192.168.1.50:8080"   # ← 樹莓派的 IP (install-kobo.sh 會自動替換)
DASH_INTERVAL=120                     # 看板多久檢查一次有沒有新內容 (秒)；沒變就不重畫
REDRAW_INTERVAL=1800                  # 就算沒變，也每隔這麼久重畫一次 (蓋掉 Kobo 介面殘影)
PHOTO_INTERVAL=300                    # 照片自動換張間隔 (秒)；0 = 不自動換
KEY_NEXT=194                          # Libra 系列翻頁鍵 (KEY_F24)
KEY_PREV=193                          # (KEY_F23)；不對的話用 keytest.sh 查
BATTERY_LOG=1                         # 1 = 每次定時檢查都把電量記到 battery.log (測續航用)

DIR=/mnt/onboard/.adds/dashboard
RUN=/tmp/kobo-dashboard

if [ -x "$DIR/fbink" ]; then FBINK="$DIR/fbink"
elif [ -x /mnt/onboard/.adds/koreader/fbink ]; then FBINK=/mnt/onboard/.adds/koreader/fbink
else echo "fbink not found" > "$DIR/error.log"; exit 1; fi

mkdir -p "$RUN/photos"
if [ -f "$RUN/main.pid" ] && kill -0 "$(cat "$RUN/main.pid")" 2>/dev/null; then
    # 已經在跑 (畫面被 Kobo 原本的介面蓋掉了)：叫它跳回看板並立刻重畫。
    # 先等一下，讓 NickelMenu 關選單、Kobo 重畫完，才不會又被蓋掉。
    sleep 1
    echo "home" >> "$RUN/cmd"
    [ -f "$RUN/sleep.pid" ] && kill "$(cat "$RUN/sleep.pid")" 2>/dev/null
    exit 0
fi
echo $$ > "$RUN/main.pid"
: > "$RUN/cmd"
: > "$RUN/children"

# ---- 找出按鍵輸入裝置 (排除觸控面板)
key_devices() {
    devs=$(awk '
        /^N: Name=/ { name = tolower($0) }
        /^H: Handlers=/ {
            if (name !~ /touch|cyttsp|elan|zforce|_mt/)
                for (i = 1; i <= NF; i++) if ($i ~ /^event[0-9]+$/) print "/dev/input/" $i
        }' /proc/bus/input/devices 2>/dev/null)
    [ -n "$devs" ] && echo "$devs" || ls /dev/input/event*
}

# ---- 監聽一個裝置的翻頁鍵
# 32-bit Kobo 的 input_event = 16 bytes：
#   tv_sec(4) tv_usec(4) type(2) code(2) value(4)
#   用 od 拆成 8 個 u16：第 5 個 = type, 第 6 個 = code, 第 7 個 = value
listen() {
    dev=$1
    while true; do
        set -- $(dd if="$dev" bs=16 count=1 2>/dev/null | od -An -tu2)
        [ $# -ge 7 ] || { sleep 1; continue; }
        [ "$5" = 1 ] && [ "$7" = 1 ] || continue   # EV_KEY 且是按下 (不含長按重複)
        case "$6" in
            "$KEY_NEXT") echo "+1" >> "$RUN/cmd" ;;
            "$KEY_PREV") echo "-1" >> "$RUN/cmd" ;;
            *) continue ;;
        esac
        [ -f "$RUN/sleep.pid" ] && kill "$(cat "$RUN/sleep.pid")" 2>/dev/null   # 叫醒主迴圈
    done
}

cleanup() {
    kill $(cat "$RUN/children") 2>/dev/null
    [ -f "$RUN/sleep.pid" ] && kill "$(cat "$RUN/sleep.pid")" 2>/dev/null
    rm -f "$RUN/main.pid" "$RUN/sleep.pid"
    exit 0
}
trap cleanup TERM INT

for d in $(key_devices); do
    listen "$d" &
    echo $! >> "$RUN/children"
done

# 樹莓派已經把畫面轉成 framebuffer 原始格式 (.raw.gz)，直接寫進螢幕記憶體，
# 再用 fbink 刷新。精簡版 fbink (KOReader 附的，不支援圖片) 也能用。
SCREEN_W=1264
SCREEN_H=1680
show() {
    [ -f "$1" ] || return
    gunzip -c "$1" > /dev/fb0 2>/dev/null
    "$FBINK" -q -f -s top=0,left=0,width=$SCREEN_W,height=$SCREEN_H
}

same_file() {
    if command -v cmp >/dev/null 2>&1; then cmp -s "$1" "$2"
    else [ "$(md5sum < "$1")" = "$(md5sum < "$2")" ]; fi
}

fetch() {   # fetch <url> <dest>：成功才覆蓋，失敗沿用舊檔。回傳 0=有新內容 1=失敗 2=內容沒變
    wget -q -T 10 -O "$2.new" "$1" || { rm -f "$2.new"; return 1; }
    if [ -f "$2" ] && same_file "$2.new" "$2"; then rm -f "$2.new"; return 2; fi
    mv "$2.new" "$2"
}

# ---- 電量紀錄：時間、電量、充電狀態、Wi-Fi、這次抓看板的結果
#   一行像：2026-12-13 21:00:00 bat=87% Discharging wifi=up fetch=same
SYS=${SYS:-/sys}
log_battery() {
    [ "$BATTERY_LOG" = 1 ] || return 0
    cap=-; st=-; wifi=-
    for b in "$SYS"/class/power_supply/*; do
        [ "$(cat "$b/type" 2>/dev/null)" = Battery ] || continue
        cap=$(cat "$b/capacity" 2>/dev/null); st=$(cat "$b/status" 2>/dev/null); break
    done
    for i in wlan0 eth0; do
        [ -f "$SYS/class/net/$i/operstate" ] && { wifi=$(cat "$SYS/class/net/$i/operstate"); break; }
    done
    case "$1" in 0) f=new ;; 1) f=FAIL ;; 2) f=same ;; *) f=- ;; esac
    log="$DIR/battery.log"
    # 超過 300KB (大約 4 週) 就換一個檔，舊的留一份
    [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 300000 ] && mv "$log" "$log.1"
    echo "$(date '+%Y-%m-%d %H:%M:%S') bat=${cap:--}% ${st:--} wifi=$wifi fetch=$f" >> "$log"
}

idx=0          # 0 = 看板，1..n = 第幾張照片
shown=-1       # 目前螢幕上是哪一張
last_draw=0
timed_out=1    # 第一輪當作計時到期，會去抓照片清單
while true; do
    # 計時到期才重抓照片清單 (按按鍵時不等網路，反應比較快)
    [ "$timed_out" = 1 ] && fetch "$URL_BASE/photos/index.txt" "$RUN/index.txt"
    n=$(grep -c . "$RUN/index.txt" 2>/dev/null); n=${n:-0}

    if [ -s "$RUN/cmd" ]; then
        for c in $(cat "$RUN/cmd"); do
            case "$c" in
                home) idx=0; shown=-1 ;;        # 從選單再開一次：回看板、強制重畫
                *) idx=$((idx + c)) ;;
            esac
        done
        : > "$RUN/cmd"
    elif [ "$timed_out" = 1 ] && [ "$idx" -gt 0 ] && [ "$PHOTO_INTERVAL" -gt 0 ] && [ "$n" -gt 0 ]; then
        idx=$((idx % n + 1))   # 自動輪播只在照片之間繞
    fi
    total=$((n + 1))
    idx=$(( (idx % total + total) % total ))
    rc=-

    if [ "$idx" -eq 0 ]; then
        fetch "$URL_BASE/dashboard.raw.gz" "$RUN/dashboard.raw.gz"; rc=$?
        now=$(date +%s)
        # 有新內容、剛從照片切回來、或太久沒重畫，才刷新螢幕 (電子紙全刷會閃)
        if [ "$rc" = 0 ] || [ "$shown" != 0 ] || [ $((now - last_draw)) -ge "$REDRAW_INTERVAL" ]; then
            show "$RUN/dashboard.raw.gz"
            shown=0; last_draw=$now
        fi
        wait_s=$DASH_INTERVAL
    else
        name=$(sed -n "${idx}p" "$RUN/index.txt")
        raw="${name%.png}.raw.gz"
        [ -f "$RUN/photos/$raw" ] || fetch "$URL_BASE/photos/$raw" "$RUN/photos/$raw"
        show "$RUN/photos/$raw"
        shown=$idx
        if [ "$PHOTO_INTERVAL" -gt 0 ]; then wait_s=$PHOTO_INTERVAL; else wait_s=$DASH_INTERVAL; fi
        # /tmp 是 RAM，只留目前清單裡的照片
        for f in "$RUN"/photos/*.raw.gz; do
            [ -f "$f" ] && ! grep -qx "$(basename "$f" .raw.gz).png" "$RUN/index.txt" && rm -f "$f"
        done
    fi

    [ "$timed_out" = 1 ] && log_battery "$rc"   # 只記定時那一次，按鍵不算

    sleep "$wait_s" &
    sp=$!
    echo $sp > "$RUN/sleep.pid"
    [ -s "$RUN/cmd" ] && kill $sp 2>/dev/null   # 剛剛那一瞬間有按鍵就馬上處理
    if wait $sp; then timed_out=1; else timed_out=0; fi
done
