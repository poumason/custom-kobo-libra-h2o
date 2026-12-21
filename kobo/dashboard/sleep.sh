#!/bin/sh
# Kobo 端：睡覺喚醒版看板 (省電)
#
#   醒來 → 開 Wi-Fi → 抓看板 → 畫到螢幕 → 關 Wi-Fi → 設鬧鐘 → 深度睡眠 → …
#   電子紙斷電後畫面還在，所以睡著時看板照樣看得到。
#
#   執行時會關掉 Kobo 原本的介面 (Nickel)，跟 KOReader 一樣。
#   回到 Kobo 原本介面：按電源鍵 → 螢幕閃一下 (醒了) → 更新完再閃一次 → AWAKE_WINDOW 秒內再按一次電源鍵 → 重開機回 Kobo。
#   卡住時：長按電源鍵 10 秒以上強制關機，再開機就回到 Kobo 原本介面。
#
#   sleep.sh        正常模式
#   sleep.sh test   測試模式：每 1 分鐘醒一次，醒 3 次後自動重開機回 Kobo，詳細紀錄在 sleep.log

URL_BASE="http://192.168.1.50:8080"   # ← 樹莓派的 IP (install-kobo.sh 會自動替換)
WAKE_EVERY=30                         # 幾分鐘醒來更新一次 (對齊整點/半點)
# 作息：平日 (週一～五) 和假日 (週六、日) 各一套。時間格式 HH:MM，空格隔開可多段。
#   ※ 以樹莓派 config.json 的 "sleep_schedule" 為準：Kobo 每次醒來會讀一次 (sleep-schedule.conf)，
#     畫面右下角的「下次更新」也是樹莓派照同一份作息算的。這裡是抓不到時的預設值。
#   *_SKIP   這些時段不醒來 (睡覺、人不在、樹莓派關機)。每一天各自算，不要跨午夜，用 00:00 和 24:00。
#   *_WAKE   一定會醒來的時刻 (不受 SKIP 影響)，例如起床前、回到家後。
#   其餘時間照 WAKE_EVERY 分鐘 (整點、半點) 醒來。SKIP 設成 "" = 整天都醒。
#   預設：睡覺 22:00～05:50；平日 06:10 出門、18:30 回家；假日 08:30 起床、11:00 出門。
WEEKDAY_SKIP="00:00-05:50 06:15-18:40 22:00-24:00"
WEEKDAY_WAKE="05:50 18:40"            # 起床前更新一次；回到家、樹莓派開機後更新
WEEKEND_SKIP="00:00-08:20 11:15-18:40 22:00-24:00"
WEEKEND_WAKE="08:30 18:40"
AWAKE_WINDOW=60                       # 用電源鍵叫醒後，保持清醒幾秒等你再按一次 (= 回 Kobo)
KEY_POWER=116                         # 電源鍵代碼 (KEY_POWER)

DIR=/mnt/onboard/.adds/dashboard
KOR=/mnt/onboard/.adds/koreader       # 借用 KOReader 的 Wi-Fi 腳本和 fbink
RUN=/tmp/kobo-sleep
LOG="$DIR/sleep.log"
SCREEN_W=1264
SCREEN_H=1680
SYS=${SYS:-/sys}

TEST=0
if [ "$1" = test ]; then TEST=1; TEST_CYCLES=3; fi

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

# ---------------------------------------------------------------- 前置檢查 (這裡失敗還不會動到 Kobo 介面)

if [ -x "$DIR/fbink" ]; then FBINK="$DIR/fbink"
elif [ -x "$KOR/fbink" ]; then FBINK="$KOR/fbink"
else echo "fbink not found" > "$DIR/error.log"; exit 1; fi
for f in enable-wifi.sh obtain-ip.sh disable-wifi.sh; do
    [ -f "$KOR/$f" ] || { echo "需要 KOReader 的 $f" > "$DIR/error.log"; exit 1; }
done

mkdir -p "$RUN"
if [ -f "$RUN/main.pid" ] && kill -0 "$(cat "$RUN/main.pid")" 2>/dev/null; then exit 0; fi
echo $$ > "$RUN/main.pid"

# 一般版看板在跑就先停掉
[ -f "$DIR/stop.sh" ] && /bin/sh "$DIR/stop.sh"

# 超過 300KB 就換檔
[ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 300000 ] && mv "$LOG" "$LOG.1"
log "==== start (test=$TEST) WAKE_EVERY=$WAKE_EVERY weekday_skip=[$WEEKDAY_SKIP] weekday_wake=[$WEEKDAY_WAKE] weekend_skip=[$WEEKEND_SKIP] weekend_wake=[$WEEKEND_WAKE]"

# ---- KOReader 的 Wi-Fi 腳本需要的環境變數 (跟 koreader.sh 一樣從 Nickel / udevd 拿)
env_from() {   # env_from <程式名> <變數 regex>：從該程式的環境變數裡抓出來 export
    pid=$(pidof -s "$1" 2>/dev/null)
    [ -n "$pid" ] && [ -r "/proc/$pid/environ" ] || return 0
    vars=$(tr '\0' '\n' < "/proc/$pid/environ" | grep -E "^($2)=")
    # shellcheck disable=SC2086
    [ -n "$vars" ] && export $vars
}
[ -n "$WIFI_MODULE" ] || env_from nickel 'WIFI_MODULE|INTERFACE'
[ -n "$PLATFORM" ] || env_from udevd 'PLATFORM'

[ -n "$INTERFACE" ] || INTERFACE=eth0
export INTERFACE WIFI_MODULE PLATFORM
log "env PLATFORM=$PLATFORM WIFI_MODULE=$WIFI_MODULE INTERFACE=$INTERFACE rtc=$(cat $SYS/class/rtc/rtc0/name 2>/dev/null)"

# ---------------------------------------------------------------- 關掉 Kobo 原本介面

# 從這裡開始，任何方式結束都重開機回 Kobo，不會卡在沒有介面的狀態
leave() {
    trap - EXIT TERM INT
    log "leave: $1 → reboot"
    sync
    [ "$NO_REBOOT" = 1 ] && exit 0   # 只給 Mac 上模擬測試用
    /sbin/reboot
    exit 0
}
trap 'leave "signal"' TERM INT
trap 'leave "exit"' EXIT

sync
killall -q -TERM nickel hindenburg sickel fickel strickel fontickel adobehost foxitpdf iink \
    dhcpcd-dbus dhcpcd bluealsa bluetoothd fmon nanoclock.lua memorylogger QtWebEngineProcess 2>/dev/null
i=0
while pkill -0 nickel 2>/dev/null && [ $i -lt 16 ]; do usleep 250000; i=$((i + 1)); done
rm -f /tmp/nickel-hardware-status
log "nickel stopped"

frontlight_off() {
    for f in "$SYS"/class/backlight/*/brightness; do
        [ -w "$f" ] && echo 0 > "$f" 2>/dev/null
    done
}
frontlight_off

# ---------------------------------------------------------------- 按鍵 (只認電源鍵)

key_devices() {
    devs=$(awk '
        /^N: Name=/ { name = tolower($0) }
        /^H: Handlers=/ {
            if (name !~ /touch|cyttsp|elan|zforce|_mt/)
                for (i = 1; i <= NF; i++) if ($i ~ /^event[0-9]+$/) print "/dev/input/" $i
        }' /proc/bus/input/devices 2>/dev/null)
    [ -n "$devs" ] && echo "$devs" || ls /dev/input/event* 2>/dev/null
}

# 只有 $RUN/armed 存在時才記下按鍵。剛醒來那一刻佇列裡「叫醒用的那一下」會被丟掉。
listen() {
    dev=$1
    while true; do
        set -- $(dd if="$dev" bs=16 count=1 2>/dev/null | od -An -tu2)
        [ $# -ge 7 ] || { sleep 1; continue; }
        [ "$5" = 1 ] && [ "$6" = "$KEY_POWER" ] && [ "$7" = 1 ] || continue
        if [ -f "$RUN/armed" ]; then echo power >> "$RUN/cmd"; log "key power (counts)"
        else log "key power (ignored: not armed)"; fi
    done
}
: > "$RUN/cmd"
rm -f "$RUN/armed"
for d in $(key_devices); do listen "$d" & done

# ---------------------------------------------------------------- Wi-Fi

wifi_on() {   # 成功回傳 0，並把 IP 放在 $IP
    ( cd "$KOR" && ./enable-wifi.sh ) >> "$RUN/wifi.log" 2>&1
    ( cd "$KOR" && ./obtain-ip.sh ) >> "$RUN/wifi.log" 2>&1
    IP=""
    i=0
    while [ $i -lt 30 ]; do
        IP=$(ifconfig "$INTERFACE" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p')
        [ -n "$IP" ] && return 0
        sleep 1; i=$((i + 1))
    done
    return 1
}

wifi_off() {
    ( cd "$KOR" && ./disable-wifi.sh ) >> "$RUN/wifi.log" 2>&1
}

# ---------------------------------------------------------------- 畫面

show() {
    [ -f "$1" ] || return
    gunzip -c "$1" > /dev/fb0 2>/dev/null
    "$FBINK" -q -f -s top=0,left=0,width=$SCREEN_W,height=$SCREEN_H
    sleep 3   # 等電子紙刷完再睡 (Libra 的「等刷新完成」不可靠)
}

same_file() {
    if command -v cmp >/dev/null 2>&1; then cmp -s "$1" "$2"
    else [ "$(md5sum < "$1")" = "$(md5sum < "$2")" ]; fi
}

fetch() {   # 回傳 0=有新內容 1=失敗 2=內容沒變
    wget -q -T 8 -O "$2.new" "$1" || { rm -f "$2.new"; return 1; }
    if [ -f "$2" ] && same_file "$2.new" "$2"; then rm -f "$2.new"; return 2; fi
    mv "$2.new" "$2"
}

battery() {
    for b in "$SYS"/class/power_supply/*; do
        [ "$(cat "$b/type" 2>/dev/null)" = Battery ] || continue
        echo "$(cat "$b/capacity" 2>/dev/null)% $(cat "$b/status" 2>/dev/null)"; return
    done
    echo "-% -"
}

# 讀樹莓派給的作息。只認 KEY="數字、冒號、減號、空格" 這種行，其他一律忽略，不會當程式執行
load_schedule() {
    f="$RUN/schedule.conf"; [ -f "$f" ] || return 0
    for k in WAKE_EVERY WEEKDAY_SKIP WEEKDAY_WAKE WEEKEND_SKIP WEEKEND_WAKE; do
        grep -q "^$k=\"[0-9: -]*\"\$" "$f" || continue
        v=$(sed -n "s/^$k=\"\([0-9: -]*\)\"\$/\1/p" "$f" | head -n 1)
        case "$k" in
            WAKE_EVERY) case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -ge 5 ] && WAKE_EVERY=$v ;; esac ;;
            WEEKDAY_SKIP) WEEKDAY_SKIP=$v ;;
            WEEKDAY_WAKE) WEEKDAY_WAKE=$v ;;
            WEEKEND_SKIP) WEEKEND_SKIP=$v ;;
            WEEKEND_WAKE) WEEKEND_WAKE=$v ;;
        esac
    done
}

# 抓圖失敗時找原因：閘道通不通、樹莓派通不通 (在 Wi-Fi 還開著的時候呼叫)
diagnose() {
    PI_HOST=${URL_BASE#http://}; PI_HOST=${PI_HOST%%[:/]*}
    GW=$(route -n 2>/dev/null | awk '$1 == "0.0.0.0" { print $2; exit }')
    gw=-; pi=-
    if [ -n "$GW" ]; then ping -c 1 -w 3 "$GW" >/dev/null 2>&1 && gw=ok || gw=FAIL; fi
    ping -c 1 -w 3 "$PI_HOST" >/dev/null 2>&1 && pi=ok || pi=FAIL
    echo "gw=${GW:--}:$gw pi=$PI_HOST:$pi"
}

# 醒來一次要做的事：開 Wi-Fi、抓圖、有變才重畫、關 Wi-Fi、記錄
DRAWN=0
update() {
    t0=$(date +%s)
    if wifi_on; then
        wifi="ok($IP)"
        fetch "$URL_BASE/dashboard-sleep.raw.gz" "$RUN/dashboard.raw.gz"; rc=$?
        [ "$rc" = 1 ] && { sleep 3; fetch "$URL_BASE/dashboard-sleep.raw.gz" "$RUN/dashboard.raw.gz"; rc=$?; }
        if [ "$rc" != 1 ]; then   # 樹莓派連得上才順便讀作息 (失敗就沿用上次的)
            fetch "$URL_BASE/sleep-schedule.conf" "$RUN/schedule.conf" >/dev/null 2>&1; load_schedule
        fi
    else
        wifi=FAIL; rc=1
    fi
    why=""
    [ "$rc" = 1 ] && [ "$wifi" != FAIL ] && why=" $(diagnose)"
    wifi_off
    # 有新內容、第一次、或被電源鍵叫醒 (重畫一次 = 告訴你「可以再按電源鍵回 Kobo 了」)
    if [ "$rc" = 0 ] || [ "$DRAWN" = 0 ] || [ "$1" = manual ]; then show "$RUN/dashboard.raw.gz"; DRAWN=1; fi
    case "$rc" in 0) f=new ;; 1) f=FAIL ;; 2) f=same ;; esac
    secs=$(( $(date +%s) - t0 ))
    log "update wake=$1 bat=$(battery) wifi=$wifi fetch=$f took=${secs}s$why"
    echo "$(date '+%Y-%m-%d %H:%M:%S') bat=$(battery | cut -d' ' -f1) $(battery | cut -d' ' -f2) mode=sleep wake=$1 wifi=$wifi fetch=$f took=${secs}s" >> "$DIR/battery.log"
}

# ---------------------------------------------------------------- 排程

num() { echo "$1" | sed 's/^0*//; s/^$/0/'; }
hm2min() { h=$(num "${1%%:*}"); m=$(num "${1##*:}"); echo $((h * 60 + m)); }
in_skip() {   # in_skip <一天中的第幾分鐘> <時段清單>：落在任何一段就回傳 0
    t=$(( $1 % 1440 ))
    for w in $2; do
        ws=$(hm2min "${w%-*}"); we=$(hm2min "${w#*-}")
        [ "$ws" = "$we" ] && continue
        if [ "$ws" -gt "$we" ]; then
            { [ "$t" -ge "$ws" ] || [ "$t" -lt "$we" ]; } && return 0
        else
            { [ "$t" -ge "$ws" ] && [ "$t" -lt "$we" ]; } && return 0
        fi
    done
    return 1
}

# 算出距離下次醒來還有幾秒：取「指定時刻」和「每 WAKE_EVERY 分鐘且不在 SKIP 內」中最早的一個
# (至少 2 分鐘以後；往後最多看 3 天，所以隔天、跨週末都算得到)
seconds_to_next() {
    if [ "$TEST" = 1 ]; then echo "${TEST_INTERVAL:-60}"; return; fi
    set -- $(date '+%H %M %S')
    now=$(( ( $(num "$1") * 60 + $(num "$2") ) * 60 + $(num "$3") ))   # 今天已過幾秒
    wd=$(date '+%u')                                                   # 1=週一 … 7=週日
    best=""
    d=0
    while [ $d -le 3 ]; do
        if [ $(( (wd + d - 1) % 7 + 1 )) -ge 6 ]; then skip=$WEEKEND_SKIP; wake=$WEEKEND_WAKE
        else skip=$WEEKDAY_SKIP; wake=$WEEKDAY_WAKE; fi
        base=$(( d * 86400 - now ))                  # 這一天 00:00 距離現在幾秒
        for w in $wake; do
            c=$(( base + $(hm2min "$w") * 60 ))
            [ "$c" -ge 120 ] && { [ -z "$best" ] || [ "$c" -lt "$best" ]; } && best=$c
        done
        k=0
        while [ $(( k * WAKE_EVERY )) -lt 1440 ]; do
            m=$(( k * WAKE_EVERY )); c=$(( base + m * 60 ))
            if [ "$c" -ge 120 ] && ! in_skip "$m" "$skip"; then
                { [ -z "$best" ] || [ "$c" -lt "$best" ]; } && best=$c
                break
            fi
            k=$((k + 1))
        done
        [ -n "$best" ] && [ "$best" -lt $(( (d + 1) * 86400 - now )) ] && break   # 今天(或這一天)已經有答案
        d=$((d + 1))
    done
    echo "${best:-1800}"
}

# ---------------------------------------------------------------- 睡覺

set_alarm() {   # set_alarm <幾秒後>
    a="$SYS/class/rtc/rtc0/wakealarm"
    if [ -w "$a" ]; then
        echo 0 > "$a" 2>/dev/null
        echo "+$1" > "$a" 2>/dev/null && [ -n "$(cat "$a" 2>/dev/null)" ] && return 0
    fi
    # 沒有 sysfs 介面時改用 KOReader 的 RTC 程式
    ( cd "$KOR" && ./luajit -e "local r=require('ffi/rtc'); assert(r:setWakeupAlarm(os.time()+$1))" ) >> "$RUN/wifi.log" 2>&1
}

# 深度睡眠直到鬧鐘或電源鍵。成功睡著回傳 0；核心拒絕就回傳 1
suspend_now() {
    echo 1 > "$SYS/power/state-extended" 2>/dev/null
    sleep 2
    sync
    echo mem > "$SYS/power/state" 2>/dev/null; ok=$?
    echo 0 > "$SYS/power/state-extended" 2>/dev/null
    return $ok
}

sleep_for() {   # sleep_for <秒>：睡到時間到，回傳 0 = 鬧鐘叫醒、1 = 被電源鍵提早叫醒
    target=$(( $(date +%s) + $1 ))
    tries=0
    while [ "$(date +%s)" -lt $((target - 20)) ]; do
        left=$(( target - $(date +%s) ))
        if ! set_alarm "$left"; then
            log "alarm FAILED, staying awake ${left}s instead"
            sleep "$left"; return 0
        fi
        frontlight_off
        rm -f "$RUN/armed"
        if suspend_now; then
            sleep 2; touch "$RUN/armed"   # 丟掉叫醒那一下，之後的電源鍵才算
            [ "$(date +%s)" -lt $((target - 20)) ] && return 1
            return 0
        fi
        tries=$((tries + 1))
        log "suspend refused (try $tries)"
        if [ $tries -ge 3 ]; then
            log "suspend keeps failing, staying awake ${left}s instead"
            touch "$RUN/armed"; sleep "$left"; return 0
        fi
        sleep 5
    done
    return 0
}

# 被電源鍵叫醒後：更新，然後等 AWAKE_WINDOW 秒，期間再按電源鍵 → 回 Kobo
awake_window() {
    rm -f "$RUN/armed"          # 更新做完之前按的電源鍵不算，避免不小心重開機
    # 先閃一下目前的畫面，讓你知道已經醒了 (接著連網更新要十幾秒)
    "$FBINK" -q -f -s top=0,left=0,width=$SCREEN_W,height=$SCREEN_H
    update manual
    : > "$RUN/cmd"
    touch "$RUN/armed"          # 從這一刻起 (畫面第二次閃完)，再按電源鍵 = 回 Kobo
    end=$(( $(date +%s) + AWAKE_WINDOW ))
    while [ "$(date +%s)" -lt "$end" ]; do
        grep -q power "$RUN/cmd" 2>/dev/null && leave "power button pressed again"
        sleep 1
    done
    rm -f "$RUN/armed"
}

# ---------------------------------------------------------------- 主迴圈

update start
cycles=0
while true; do
    secs=$(seconds_to_next)
    log "sleep ${secs}s"
    if sleep_for "$secs"; then
        log "woke: timer"
        update timer
    else
        log "woke: power button"
        awake_window
    fi
    cycles=$((cycles + 1))
    [ "$TEST" = 1 ] && [ "$cycles" -ge "$TEST_CYCLES" ] && leave "test done"
done
