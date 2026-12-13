#!/usr/bin/env bash
# 在 Mac（或 Linux）上執行：把看板裝到 USB 連線中的 Kobo
#   用法：
#     bash kobo/install-kobo.sh <樹莓派IP> [選項]
#   選項：
#     --port N            樹莓派 HTTP 埠（預設 8080）
#     --no-backup         不備份 Kobo（預設會先備份到 ~/kobo-backup-日期）
#     --nickelmenu        下載並放入 NickelMenu 安裝檔（沒裝過時會自動加上）
#     --koreader          下載並安裝 KOReader（提供 fbink；沒有 fbink 時會自動加上）
#     --no-force-wifi     不要設定 Wi-Fi 常開（預設會設 ForceWifiOn=true，看板才不會斷線）
#   環境變數：
#     KOBO_MOUNT          Kobo 掛載位置（預設 Mac: /Volumes/KOBOeReader）
set -euo pipefail

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

PI_IP=""; PORT=8080; BACKUP=1; WANT_NM=0; WANT_KOR=0; FORCE_WIFI=1
while [ $# -gt 0 ]; do
    case "$1" in
        --port) PORT="$2"; shift 2 ;;
        --no-backup) BACKUP=0; shift ;;
        --nickelmenu) WANT_NM=1; shift ;;
        --koreader) WANT_KOR=1; shift ;;
        --no-force-wifi) FORCE_WIFI=0; shift ;;
        -h|--help) usage ;;
        -*) echo "未知選項 $1"; usage ;;
        *) PI_IP="$1"; shift ;;
    esac
done
[ -n "$PI_IP" ] || usage

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${KOBO_MOUNT:-}" ]; then
    if [ -d /Volumes/KOBOeReader ]; then KOBO_MOUNT=/Volumes/KOBOeReader
    else KOBO_MOUNT=$(ls -d /media/*/KOBOeReader /run/media/*/KOBOeReader 2>/dev/null | head -1 || true); fi
fi
[ -n "${KOBO_MOUNT:-}" ] && [ -d "$KOBO_MOUNT/.kobo" ] || {
    echo "找不到 Kobo。請用 USB 接上，在 Kobo 上按「連線」，或設定 KOBO_MOUNT。" >&2; exit 1; }
K="$KOBO_MOUNT"
echo "==> Kobo：$K"

clean_mac_junk() { find "$K/.kobo" "$K/.adds" -name '._*' -delete 2>/dev/null || true; }

# ---- 1. 韌體檢查（NickelMenu 不支援 5.x）
FW=$(cut -d, -f3 "$K/.kobo/version" 2>/dev/null || echo "unknown")
echo "==> 韌體版本：$FW"
case "$FW" in
    5.*) echo "!! 韌體 5.x 目前不被 NickelMenu 支援，停止安裝。" >&2; exit 1 ;;
    4.*) ;;
    *) echo "!! 讀不到韌體版本，繼續安裝，但請自行確認是 4.x。" ;;
esac

# ---- 2. 備份
if [ "$BACKUP" = 1 ]; then
    B="$HOME/kobo-backup-$(date +%Y%m%d-%H%M%S)"
    echo "==> 備份到 $B（書很多會比較久）"
    rsync -a --exclude='.Spotlight-V100' --exclude='.fseventsd' --exclude='.Trashes' "$K/" "$B/"
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
REBOOT_NEEDED=0

# ---- 3. NickelMenu
if [ "$WANT_NM" = 1 ] || [ ! -d "$K/.adds/nm" ]; then
    echo "==> 下載 NickelMenu"
    curl -fL --progress-bar -o "$TMP/KoboRoot.tgz" \
        https://github.com/pgaskin/NickelMenu/releases/latest/download/KoboRoot.tgz
    tar tzf "$TMP/KoboRoot.tgz" >/dev/null   # 確認真的是 tgz（Safari 常會把它解成 .tar）
    cp "$TMP/KoboRoot.tgz" "$K/.kobo/KoboRoot.tgz"
    REBOOT_NEEDED=1
fi

# ---- 4. fbink（用 KOReader 附的；精簡版就夠）
if [ "$WANT_KOR" = 1 ] || { [ ! -x "$K/.adds/koreader/fbink" ] && [ ! -f "$K/.adds/dashboard/fbink" ]; }; then
    echo "==> 下載 KOReader（提供 fbink）"
    URL=$(curl -fsSL https://api.github.com/repos/koreader/koreader/releases/latest \
          | grep -o '"browser_download_url": *"[^"]*koreader-kobo[^"]*\.zip"' \
          | grep -v -i 'kobov5\|arm64' | head -1 | sed 's/.*"\(https[^"]*\)"/\1/')
    [ -n "$URL" ] || { echo "!! 找不到 KOReader 下載連結，請手動安裝 KOReader 後再執行。" >&2; exit 1; }
    echo "    $URL"
    curl -fL --progress-bar -o "$TMP/koreader.zip" "$URL"
    unzip -q "$TMP/koreader.zip" -d "$TMP/kor"
    mkdir -p "$K/.adds"
    rm -rf "$K/.adds/koreader"
    cp -R "$TMP/kor/koreader" "$K/.adds/"
    [ -f "$K/.adds/koreader/fbink" ] || echo "!! KOReader 裡沒有 fbink，請回報。"
fi

# ---- 5. 看板腳本
echo "==> 安裝看板腳本（樹莓派 http://$PI_IP:$PORT）"
mkdir -p "$K/.adds/dashboard" "$K/.adds/nm"
for f in run.sh stop.sh diag.sh fbtest.sh keytest.sh; do
    cp "$SRC/dashboard/$f" "$K/.adds/dashboard/$f"
done
sed "s|^URL_BASE=.*|URL_BASE=\"http://$PI_IP:$PORT\"   # 樹莓派的 IP|" "$SRC/dashboard/run.sh" > "$K/.adds/dashboard/run.sh"
cp "$SRC/nm/dashboard" "$K/.adds/nm/dashboard"
rm -f "$K/.adds/dashboard/error.log"

# ---- 5b. Wi-Fi 常開：Kobo 預設閒置一陣子就關 Wi-Fi，看板會抓不到圖
#   在 Kobo eReader.conf 的 [DeveloperSettings] 設 ForceWifiOn=true
set_ini() {   # set_ini <檔案> <section> <key> <value>
    awk -v sec="[$2]" -v key="$3" -v val="$4" '
        $0 == sec { print; print key "=" val; insec = 1; seen = 1; next }   # 放在 section 標題下一行
        /^\[/ { insec = 0 }
        insec && index($0, key "=") == 1 { next }                            # 舊的值丟掉
        { print }
        END { if (!seen) { print ""; print sec; print key "=" val } }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
CONF="$K/.kobo/Kobo/Kobo eReader.conf"
if [ "$FORCE_WIFI" = 1 ] && [ -f "$CONF" ]; then
    if grep -qx 'ForceWifiOn=true' "$CONF"; then
        echo "==> Wi-Fi 常開：已經是開啟的"
    else
        [ -f "$CONF.bak-dashboard" ] || cp "$CONF" "$CONF.bak-dashboard"
        set_ini "$CONF" DeveloperSettings ForceWifiOn true
        echo "==> Wi-Fi 常開：已設定 ForceWifiOn=true（原檔備份為 Kobo eReader.conf.bak-dashboard）"
        REBOOT_NEEDED=1
    fi
fi

# ---- 6. 樹莓派連得到嗎？
if curl -fsS -m 5 -o /dev/null "http://$PI_IP:$PORT/dashboard.raw.gz"; then
    echo "==> 樹莓派 http://$PI_IP:$PORT 正常"
else
    echo "!! 從這台電腦連不到 http://$PI_IP:$PORT/dashboard.raw.gz，請確認樹莓派服務有在跑。"
fi

clean_mac_junk
sync

cat <<EOF

==> 完成！接下來：
   1. 在 Finder 退出 KOBOeReader，拔掉 USB
EOF
if [ "$REBOOT_NEEDED" = 1 ]; then
    echo "   2. Kobo 會自動安裝 NickelMenu 並重開機"
else
    echo "   2. 把 Kobo 重開機（讓 NickelMenu 讀到新選單、停掉舊的看板）"
fi
cat <<EOF
   3. 設定 → 節能與隱私：自動休眠、自動關機都設「永不」，並插著電
   4. 連上 Wi-Fi 後：NickelMenu →「看板診斷」確認全部 OK
   5. NickelMenu →「天氣行事曆看板」
EOF
