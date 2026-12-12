#!/usr/bin/env bash
# 在樹莓派上安裝 Kobo 看板伺服器
#   用法 (在 repo 根目錄或 rpi/ 目錄執行，不要用 sudo)：
#     bash rpi/install.sh
#   重複執行沒關係：會更新程式，但不會覆蓋你的 config.json 和照片。
set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
    echo "請用一般使用者執行（不要加 sudo），需要權限時腳本會自己問。" >&2
    exit 1
fi

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${INSTALL_DIR:-$HOME/kobo-dashboard}"
USER_NAME="$(id -un)"
PORT="${PORT:-8080}"

echo "==> 安裝到 $DEST（使用者 $USER_NAME，HTTP 埠 $PORT）"

# ---- 1. 系統套件
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || {
    echo "需要 Python 3.9 以上，請改裝 Raspberry Pi OS Bookworm 或更新版本。" >&2; exit 1; }
sudo apt-get update
sudo apt-get install -y python3-venv fonts-noto-cjk

# ---- 2. 程式檔
mkdir -p "$DEST/photos" "$DEST/out/photos" "$DEST/systemd"
cp "$SRC"/render.py "$SRC"/photos.py "$SRC"/fbraw.py "$DEST/"

if [ ! -f "$DEST/config.json" ]; then
    sed -e "s#/home/pi/kobo-dashboard#$DEST#g" "$SRC/config.example.json" > "$DEST/config.json"
    echo "==> 已建立 $DEST/config.json，請記得填入 iCloud 行事曆連結和座標"
else
    echo "==> 保留既有的 config.json"
fi
chmod 600 "$DEST/config.json"   # 可能含 App 專用密碼，只給自己讀

# ---- 3. Python 環境
[ -d "$DEST/.venv" ] || python3 -m venv "$DEST/.venv"
"$DEST/.venv/bin/pip" install -q --upgrade pip
"$DEST/.venv/bin/pip" install -q pillow icalendar recurring-ical-events caldav
# HEIC 支援（iPhone 照片）；32 位元系統可能裝不起來，失敗不影響其他功能
"$DEST/.venv/bin/pip" install -q pillow-heif || echo "!! pillow-heif 安裝失敗：HEIC 照片會被略過，其他功能正常"

# ---- 4. 先畫一次測試圖
"$DEST/.venv/bin/python" "$DEST/render.py" --mock
"$DEST/.venv/bin/python" "$DEST/photos.py"

# ---- 5. systemd
for f in "$SRC"/systemd/kobo-dashboard-*; do
    sed -e "s#/home/pi/kobo-dashboard#$DEST#g" \
        -e "s#^User=pi#User=$USER_NAME#" \
        -e "s#http.server 8080#http.server $PORT#" \
        "$f" > "$DEST/systemd/$(basename "$f")"
done
sudo cp "$DEST"/systemd/kobo-dashboard-* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now kobo-dashboard-render.timer kobo-dashboard-http.service
sudo systemctl restart kobo-dashboard-http.service

IP="$(hostname -I | awk '{print $1}')"
cat <<EOF

==> 完成！
   看板預覽 : http://${IP:-<樹莓派IP>}:$PORT/dashboard.png   (目前是假資料)
   設定檔   : $DEST/config.json
   照片資料夾: $DEST/photos

下一步：
   1. nano $DEST/config.json   填入 iCloud 公開行事曆連結、座標
   2. sudo systemctl start kobo-dashboard-render.service   立即用真資料重畫
   3. journalctl -u kobo-dashboard-render -n 5 --no-pager   確認沒有 error
   4. 在 Mac 上執行 kobo/install-kobo.sh ${IP:-<樹莓派IP>}
EOF
