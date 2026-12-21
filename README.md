# custom-kobo-libra-h2o

把 **Kobo Libra H2O** 變成「天氣 + Apple 行事曆看板」和電子相框。
樹莓派負責抓資料、畫圖；Kobo 只負責定時抓圖、顯示，用側邊翻頁鍵在看板和照片之間切換。不需要 Home Assistant。

<img src="docs/preview-mock.png" width="360" alt="看板預覽（假資料）">

```
Apple 行事曆 (公開 .ics / CalDAV) ┐
Open-Meteo 天氣 API ─────────────┼─> render.py ─> dashboard.png + dashboard.raw.gz   (每 2 分鐘，有變才更新)
photos/ 照片 ─────────────────────┴─> photos.py ─> photos/*.png + *.raw.gz + index.txt
                                       └─ python http.server :8080
                    樹莓派 ▲
                           │ wget (Wi-Fi)
Kobo: NickelMenu → run.sh ─┴─> gunzip > /dev/fb0 → fbink 刷新畫面
                 └─ 翻頁鍵：看板 ⇄ 照片1 ⇄ 照片2 …
```

## 目錄

| 路徑 | 說明 |
|---|---|
| `rpi/install.sh` | 樹莓派一鍵安裝（套件、venv、systemd） |
| `rpi/render.py` | 天氣 + 行事曆畫成 1264×1680 灰階圖 |
| `rpi/photos.py` | 照片轉正、裁切、16 階灰抖動 |
| `rpi/fbraw.py` | 把圖片轉成 Kobo framebuffer 原始格式 |
| `rpi/config.example.json` | 設定範例 |
| `rpi/systemd/` | 定時重畫 + HTTP 服務 |
| `kobo/install-kobo.sh` | 在 Mac 上把看板裝進 Kobo（含備份、NickelMenu、KOReader） |
| `kobo/dashboard/` | Kobo 端腳本：`run.sh` 主程式、`stop.sh`、`diag.sh`、`fbtest.sh`、`keytest.sh` |
| `kobo/nm/dashboard` | NickelMenu 選單設定 |

## 需要的東西

- Kobo Libra H2O，韌體 **4.x**（測試環境 4.38）。NickelMenu 不支援 5.x。
- Raspberry Pi（測試環境 Pi 3 Model B），2.5A 以上電源
- Mac（Kobo 安裝腳本也可在 Linux 上跑）
- iCloud 行事曆：「公開行事曆」連結，或 Apple ID + App 專用密碼（CalDAV，可讀家人／別人分享給你的行事曆）

---

## 一、樹莓派

### 1. 安裝系統

用 **Raspberry Pi Imager**（請先更新到最新版）：

- 裝置：Raspberry Pi 3
- 系統：Raspberry Pi OS (other) → **Raspberry Pi OS Lite (64-bit)**
- 「編輯設定」一定要設：
  - 主機名稱、使用者名稱、密碼（建議先只用英文加數字，之後再用 `passwd` 改）
  - Wi-Fi：**Pi 3B 只支援 2.4GHz**，國家選 `TW`
  - 時區 `Asia/Taipei`、鍵盤 `us`
  - 服務分頁：啟用 SSH（密碼登入）

燒錄完、**插回樹莓派之前**，打開 SD 卡的 `bootfs`：
- `user-data` 裡要看得到你的使用者名稱（`users:` → `name:`）
- `network-config` 裡要看得到你的 Wi-Fi 名稱

第一次開機請等 **3～5 分鐘**再登入（系統會套用設定、可能重開一次）。

> **登入一直 `Login incorrect`？**
> - 帳號是你在 Imager 設定的名字（看 `user-data` 的 `name:`），新版系統**沒有預設的 `pi` / `raspberry`**
> - 太早登入：帳號還沒建立，等幾分鐘或重開機
> - 鍵盤配置不同，符號打錯：在 `login:` 那行先打一次密碼看實際字元
> - 還沒開過機的話，可以直接換掉 `user-data` 裡的密碼：`openssl passwd -6 '新密碼'`，把結果貼到 `passwd:`

> **出現 `hwmon: undervoltage detected`、IP 只有 `127.0.0.1`？**
> 電源不足，Wi-Fi 最先出問題。換 5V/2.5A 以上電源、短粗的線；`vcgencmd get_throttled` 要是 `0x0`。
> Wi-Fi 沒連上可用 `rfkill list`、`nmcli dev wifi list`、`sudo nmcli dev wifi connect "SSID" password "密碼"` 排查。

連上之後：

```bash
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y git
```

建議在路由器幫樹莓派設**固定 IP**，Kobo 是用 IP 連它的。

### 2. 安裝看板伺服器

```bash
git clone -b dev https://github.com/poumason/custom-kobo-libra-h2o.git
cd custom-kobo-libra-h2o
bash rpi/install.sh
```

會安裝到 `~/kobo-dashboard`，並設定兩個 systemd 服務：

| 服務 | 作用 |
|---|---|
| `kobo-dashboard-render.timer` | 每 2 分鐘跑 `render.py` + `photos.py`；看板內容沒變就不覆寫，最多每 `refresh_minutes`（預設 30）分鐘強制更新一次 |
| `kobo-dashboard-http.service` | 在 8080 埠提供 `out/` 資料夾 |

裝完用瀏覽器打開 `http://<樹莓派IP>:8080/dashboard.png`，應該看到假資料的預覽圖。

### 3. 設定天氣和行事曆

行事曆有兩種接法，可以混用：

**A. 公開連結**：iPhone「行事曆」→ 下方「行事曆」→ 要顯示的行事曆旁 ⓘ → 打開「公開行事曆」→ 分享連結（`webcal://…`）。每個行事曆各做一次。
只有行事曆的建立者能打開公開連結；「家人共享」的「家人」行事曆、別人分享給你的行事曆通常沒有這個選項，請用 B。

**B. CalDAV（推薦）**：用你的 Apple ID 直接讀，你在 iPhone 上看得到的行事曆都能顯示，不用公開。
1. 到 [account.apple.com](https://account.apple.com) →「登入與安全性」→「App 專用密碼」→ 產生一組（例如命名 `kobo-dashboard`）。
   它只能讀寫 iCloud 資料，不能登入或修改 Apple 帳號，不用時可以在同一頁撤銷。
2. 在 `config.json` 加上帳號，`calendars` 用 `"caldav": "行事曆名稱"`：
   ```json
   "caldav": {
     "url": "https://caldav.icloud.com",
     "username": "你的 Apple ID",
     "password": "abcd-efgh-ijkl-mnop"
   },
   "calendars": [
     {"name": "家人", "caldav": "家人"},
     {"name": "我的", "caldav": "行事曆"},
     {"name": "工作", "url": "webcal://..."}
   ]
   ```
3. 不確定名稱就列出來看：`~/kobo-dashboard/.venv/bin/python ~/kobo-dashboard/render.py --list-calendars`

某一個行事曆讀不到時，其他的照常顯示，錯誤記在 `journalctl -u kobo-dashboard-render`；全部讀不到才會在畫面上顯示錯誤。

> ⚠️ 公開連結 = 知道網址的人都看得到；App 專用密碼等同 iCloud 資料的鑰匙。`config.json` 已列在 `.gitignore`，**不要 commit 它**，也建議 `chmod 600 ~/kobo-dashboard/config.json`。

```bash
nano ~/kobo-dashboard/config.json
```

| 欄位 | 說明 |
|---|---|
| `location_name` / `latitude` / `longitude` | 地名與座標（Google 地圖右鍵第一行就是座標） |
| `calendars` | 每筆 `{"name": "家庭", "url": "webcal://..."}` 或 `{"name": "家人", "caldav": "家人"}`，`name` 會顯示在行程右側 |
| `caldav` | CalDAV 帳號：`url`（iCloud 是 `https://caldav.icloud.com`）、`username`、`password`（App 專用密碼） |
| `days_ahead` | 一般版顯示幾天內的行程（預設 7） |
| `sleep_days_ahead` | 睡眠版顯示幾天內的行程（預設 14） |
| `show_calendar_name` | 是否顯示 `[家庭]` 標籤 |
| `photo_mode` | `fill` 裁切填滿 / `fit` 完整顯示加邊 |
| `photo_background` | `fit` 模式的邊框顏色，0 黑、255 白 |
| `photo_rotate_landscape` | 橫式照片轉 90° 填滿直式螢幕 |
| `photo_shuffle` | 每天打亂照片順序 |
| `photo_contrast` | 對比加強倍數，建議 1.1～1.3 |
| `fb_line_length` | Kobo framebuffer 每行 bytes，Libra H2O 是 5120 |
| `top_inset` | 看板上方留白（px，預設 90），避開 Kobo 系統狀態列；日期還是被遮就調大 |
| `sleep_top_inset` | 睡眠版圖片上方留白（預設 20）。睡眠版會關掉 Kobo 原本介面，沒有狀態列，所以不用像一般版留 90 |
| `sleep_landscape` | 睡眠版橫放：`"right"`（預設）、`"left"`，或 `false`（維持直放）。值是「把 Kobo 從直放轉成橫放時，原本的上緣轉到哪一邊」：上緣轉到左邊（逆時針轉 90 度）用 `"left"`，轉到右邊用 `"right"`。畫面上下顛倒了就換另一個值，樹莓派 2 分鐘內重畫，Kobo 下次醒來就會換 |
| `landscape_hourly_count` | 橫式的逐時天氣格數（預設 8，每格間隔 `hourly_step` 小時） |
| `sleep_show_hourly` | 睡眠版是否顯示逐時天氣（預設 `true`）。睡眠版沒有時鐘，改看「從下一個整點起」的天氣；一般版用 `show_hourly`（預設 `false`，因為一般版有狀態列的時鐘） |
| `hourly_count` / `hourly_step` | 逐時天氣的格數（預設 6）和每格間隔小時數（預設 2）；跨到隔天的時間前面會加「明」，晚上用月亮圖示 |
| `sleep_schedule` | 睡眠版的作息，見下面「作息排程」。畫面右下角的「下次更新」就是照這個算的 |
| `refresh_minutes` | 內容沒變時，最多隔幾分鐘強制更新一次（預設 30） |

存檔後立即重畫並確認：

```bash
sudo systemctl start kobo-dashboard-render.service
journalctl -u kobo-dashboard-render -n 5 --no-pager    # 不能有 weather error / calendar error
```

### 4. 放照片

把照片放進 `~/kobo-dashboard/photos/`（可以有子資料夾，iPhone 的 HEIC 也可以），最多 2 分鐘後自動轉好：

```bash
scp ~/Pictures/*.jpg <使用者>@<樹莓派IP>:~/kobo-dashboard/photos/
```

照片會被：依 EXIF 轉正 → 裁成 1264×1680 → 灰階、拉對比 → Floyd–Steinberg 抖動成 16 階灰（電子紙的原生灰階數）。刪掉原始照片，輸出也會一起清掉。

> iPhone 直接用「檔案」App 透過 Samba 存進樹莓派，測試時會顯示「唯讀」，暫時沒解決，見 [TODO](#todo)。

---

## 二、Kobo

### 1. 前置確認

- 已完成開機設定、能進主畫面
- 「設定 → Wi-Fi」連過家裡的網路（要跟樹莓派同網段）
- 「設定 → 裝置資訊」韌體是 **4.x**

### 2. 用安裝腳本（Mac）

Kobo 用 USB 接上 Mac，在 Kobo 上按「連線」，然後：

```bash
git clone -b dev https://github.com/poumason/custom-kobo-libra-h2o.git
cd custom-kobo-libra-h2o
bash kobo/install-kobo.sh <樹莓派IP>
```

腳本會依序：
1. 檢查韌體（5.x 直接停止）
2. 備份整個 Kobo 到 `~/kobo-backup-日期`（`--no-backup` 可跳過）
3. 沒有 NickelMenu 就下載 `KoboRoot.tgz` 放進 `.kobo/`
4. 沒有 fbink 就下載 KOReader 放進 `.adds/koreader/`（使用它附的 fbink）
5. 複製看板腳本、NickelMenu 選單，把 `run.sh` 裡的 IP 換成你的
6. 從 Mac 試連樹莓派、清掉 Mac 產生的 `._*` 檔

接著：
1. Finder 退出 KOBOeReader、拔線
2. Kobo 自動安裝 NickelMenu 並重開；如果原本就有 NickelMenu，請**手動重開機**
3. 設定 → 節能與隱私：**自動休眠、自動關機都設「永不」**，並插著電
4. NickelMenu →「看板診斷」：確認 `fbink OK`、有 IP、`wget OK`
5. NickelMenu →「天氣行事曆看板」

<details>
<summary>手動安裝（不用腳本）</summary>

```bash
K=/Volumes/KOBOeReader
# 備份（Spotlight 資料夾讀不到是正常的，排除掉）
rsync -a --exclude='.Spotlight-V100' --exclude='.fseventsd' --exclude='.Trashes' $K/ ~/kobo-backup/
# NickelMenu（用 curl，Safari 會把 .tgz 自動解成 .tar）
curl -L -o /tmp/KoboRoot.tgz https://github.com/pgaskin/NickelMenu/releases/latest/download/KoboRoot.tgz
cp /tmp/KoboRoot.tgz $K/.kobo/
# KOReader：從 releases 下載 koreader-kobo*.zip，把裡面的 koreader/ 放到 $K/.adds/
# 看板
mkdir -p $K/.adds/dashboard $K/.adds/nm
cp kobo/dashboard/*.sh $K/.adds/dashboard/
cp kobo/nm/dashboard $K/.adds/nm/
nano $K/.adds/dashboard/run.sh          # 改 URL_BASE；不要用「文字編輯」App，會把引號變成彎引號
find $K/.kobo $K/.adds -name '._*' -delete
```
</details>

### 3. 使用

| 操作 | 結果 |
|---|---|
| 翻頁鍵「下一頁」 | 看板 → 照片1 → 照片2 → … → 看板 |
| 翻頁鍵「上一頁」 | 反方向 |
| 停在照片 | 每 5 分鐘自動換下一張（只在照片之間輪播） |
| 停在看板 | 每 2 分鐘檢查，有新行程/天氣才重畫（新行程約 2～4 分鐘內出現，另加 iCloud 本身的延遲） |
| 碰到螢幕／用了 Kobo 原本的功能 | Kobo 原本介面會蓋上來；按翻頁鍵，或從 NickelMenu 再點一次「天氣行事曆看板」就回到看板（不用先停止） |
| NickelMenu →「停止看板」 | 回到主畫面，可以正常看書 |

`kobo/dashboard/run.sh` 開頭可調整：

| 變數 | 預設 | 說明 |
|---|---|---|
| `URL_BASE` | — | 樹莓派位址（安裝腳本會填） |
| `DASH_INTERVAL` | 120 | 看板檢查間隔（秒）；內容沒變不會重畫 |
| `REDRAW_INTERVAL` | 1800 | 沒變也強制重畫的間隔（秒），蓋掉 Kobo 介面殘影 |
| `PHOTO_INTERVAL` | 300 | 照片自動換張間隔；`0` = 只用按鍵 |
| `KEY_NEXT` / `KEY_PREV` | 194 / 193 | 翻頁鍵代碼 |

### NickelMenu 選單

| 項目 | 用途 |
|---|---|
| 天氣行事曆看板 | 打開「Wi-Fi 常開」、連上 Wi-Fi 並啟動 `run.sh`；已在跑就跳回看板重畫 |
| 停止看板 | 停止 `run.sh`、關掉「Wi-Fi 常開」，回到主畫面 |
| 看板診斷 | 直接在螢幕上顯示 URL / fbink / IP / 下載測試 / 執行狀態 |
| 看板顯示測試 | 抓一次看板並寫進螢幕，詳細記錄在 `.adds/dashboard/fbink.txt` |
| 看板按鍵測試(20秒) | 記錄按鍵代碼到 `.adds/dashboard/keys.log` |
| 睡眠看板(省電) | 睡覺喚醒版，見下方「睡眠看板」 |
| 睡眠看板測試(3分鐘) | 每 1 分鐘醒一次、醒 3 次後自動重開機回 Kobo，用來確認休眠和喚醒正常 |

**電量紀錄（測續航）**：看板每次定時檢查（約 2 分鐘）會在 `.adds/dashboard/battery.log` 加一行，例如
`2026-12-13 21:00:00 bat=87% Discharging wifi=up fetch=same`（`fetch`：`new` 有新內容、`same` 沒變、`FAIL` 抓不到）。
充飽電後拔掉電源讓看板跑，沒電後接上電腦看這個檔就知道能撐多久、Wi-Fi 有沒有斷。「看板診斷」也會顯示最後 3 筆。
檔案超過 300KB 會改名成 `battery.log.1`；不想記錄就把 `run.sh` 的 `BATTERY_LOG` 改成 `0`。

### 睡眠看板（省電，拔電使用）

一般版每 2 分鐘更新，但 Wi-Fi 和處理器一直開著，實測拔電約 **15%／小時（6～7 小時沒電）**。
睡眠版改成「醒來 → 開 Wi-Fi 抓圖 → 畫到螢幕 → 關 Wi-Fi → 深度睡眠」，電子紙斷電後畫面還在，睡著時看板照樣看得到。

- 需要 KOReader（借用它的 Wi-Fi 腳本和 fbink），`install-kobo.sh` 沒找到會提醒。
- 跟 KOReader 一樣，執行時會關掉 Kobo 原本的介面。
- **作息排程**：平日（週一～五）和假日（週六、日）各一套。`*_skip` 是不醒來的時段（睡覺、人不在、樹莓派關機），`*_wake` 是一定會醒來的時刻，其餘時間每 `wake_every`（預設 30）分鐘醒一次。
  **以樹莓派的 `config.json` 為準**，改一個地方就好：樹莓派會把它輸出成 `sleep-schedule.conf`，Kobo 每次醒來抓圖時順便讀取，畫面右下角的「下次更新」也是照同一份算的。範例：

  ```json
  "sleep_schedule": {
    "wake_every": 30,
    "weekday_skip": "00:00-05:50 06:15-18:40 22:00-24:00",
    "weekday_wake": "05:50 18:40",
    "weekend_skip": "00:00-08:20 11:15-18:40 22:00-24:00",
    "weekend_wake": "08:30 18:40"
  }
  ```

  時段用 `00:00`、`24:00`，不要跨午夜，每一天各自算。沒設的話用上面這組預設值（睡覺 22:00～05:50；平日 06:10 出門、18:30 回家；假日 08:30 起床、11:00 出門）。`kobo/dashboard/sleep.sh` 開頭有同一組預設值，只在 Kobo 抓不到樹莓派設定時使用。
  所以平日一天只醒 05:50、06:00、18:40、19:00～21:30；用電源鍵叫醒不受這些限制。
- **畫面**：樹莓派每次會畫兩張圖：一般版 `dashboard.png`（上方留給狀態列），和睡眠版 `dashboard-sleep.png`（內容上移、有逐時天氣和「下次更新」）。Kobo 的一般版看板抓前者，睡眠版抓後者。
  睡眠版預設是**橫式**（1680×1264）：標頭是「日期　星期　地點」，右上角是「更新於 / 下次更新」；左邊約六成是天氣（現在、逐時 8 格、後 5 天），右邊是窄的行程欄（今天、明天…，每天 1～3 行剛好）。沒有 Kobo 的介面，所以不用留狀態列的空間。
  橫式是樹莓派畫好橫的圖、再轉 90 度寫成螢幕的直式格式，**Kobo 端不用改**。`dashboard-sleep.png`（預覽）保持橫的，`dashboard-sleep.raw.gz`（Kobo 用）是轉過的。一般版看板不受影響，維持直式。
- **回到 Kobo 原本介面**：按一下電源鍵 → 螢幕馬上閃一下（醒了）→ 十幾秒後連網更新完再閃一次 → **第二次閃完後** 60 秒內再按一下電源鍵 → 重開機回 Kobo（更新做完之前按的不算）。
- **卡住時**：長按電源鍵 10 秒以上強制關機，再開機就回到 Kobo 原本介面。
- 每次醒來都會記到 `battery.log`（`mode=sleep wake=timer/manual took=幾秒`），詳細步驟記在 `sleep.log`；「看板診斷」會顯示 `sleep.log` 最後 5 筆。
- 目前只顯示看板，不輪播照片。

第一次請先跑「睡眠看板測試(3分鐘)」：螢幕應該更新一次，接著每分鐘左右醒來更新，3 次後 Kobo 自己重開機。接上電腦把 `sleep.log` 給我看就知道休眠、鬧鐘、Wi-Fi 是否都正常。

---

## 運作原理

**為什麼不用 `fbink -g` 顯示 PNG？**
KOReader 附的 fbink 是精簡版，會出現 `Image support is disabled in this FBInk build!`。
所以改由樹莓派直接產生 framebuffer 原始資料：Libra H2O 是 1264×1680、32bpp BGRA、每行 5120 bytes（= 1280 px，右側 16 px 補白）。
Kobo 端只做：

```sh
gunzip -c dashboard.raw.gz > /dev/fb0
fbink -q -f -s top=0,left=0,width=1264,height=1680     # 只刷新，不畫圖
```

灰階圖 B=G=R，不必處理通道順序；看板壓縮後約 120KB，照片約 300KB。
換成其他 Kobo 機型時，用「看板顯示測試」產生的 `fbink.txt` 查 `Variable fb info` 和 `line length`，調整 `config.json` 的 `fb_line_length` 與 `run.sh` 的 `SCREEN_W` / `SCREEN_H`，以及 `render.py` / `photos.py` 的 `width` / `height`。

**翻頁鍵怎麼讀？**
`run.sh` 從 `/proc/bus/input/devices` 找出非觸控的輸入裝置，每個裝置一個背景迴圈用 `dd bs=16 count=1 | od -tu2` 讀 32-bit `input_event`（type / code / value），只處理 `EV_KEY` 按下事件，寫入命令檔後 `kill` 主迴圈的 `sleep` 讓它立刻換頁。

**樹莓派端**
- 天氣：Open-Meteo（免費、不需 API key），WMO 天氣代碼對應中文與自繪圖示
- 行事曆：`icalendar` + `recurring-ical-events`，正確處理重複行程與全天行程
- 所有輸出都是先寫暫存檔再 `os.replace`，Kobo 不會抓到寫一半的檔案

---

## 疑難排解

| 症狀 | 原因 / 處理 |
|---|---|
| 看板選單點了沒反應 | NickelMenu →「看板診斷」看哪一項失敗 |
| `wget FAILED` | IP 錯、樹莓派服務沒跑、或路由器開了 AP 隔離 |
| 下載成功但畫面不變 | 跑「看板顯示測試」，看 `fbink.txt` |
| `invalid timeout` | NickelMenu `cmd_output` 上限 10000 ms |
| 選單改了沒出現 | Kobo 重開機 |
| 一陣子後不再更新 | 多半是 Kobo 閒置後自己關了 Wi-Fi。「天氣行事曆看板」選單會用 NickelMenu 打開 Kobo 的隱藏設定「Wi-Fi 常開」（`ForceWifiOn`），「停止看板」會關掉它。第一次啟動後要把 Wi-Fi 關掉再打開一次（或重開機）才會生效。不要直接改 `Kobo eReader.conf`，Kobo 關機時會蓋掉。也要確認插電、自動休眠「永不」 |
| 翻頁鍵沒反應 | 跑「看板按鍵測試」，把 `keys.log` 中 `type=1 … value=1` 的 code 填進 `KEY_NEXT` / `KEY_PREV` |
| 中文變方塊 | 樹莓派沒裝 `fonts-noto-cjk` |
| `kobo-dashboard-render.service` 失敗，紀錄有 `UnicodeDecodeError` | `config.json` 的中文存壞了（通常是語系不是 UTF-8 時在 nano 裡刪改中文）。用 `export LANG=C.UTF-8 && nano -l ~/kobo-dashboard/config.json` 重打那一行 |
| 紀錄有 `JSONDecodeError` | `config.json` 少了或多了逗號，錯誤訊息會指出第幾行 |
| 紀錄有 `CalDAV 找不到「…」` | `caldav` 名稱要跟 `render.py --list-calendars` 列出的完全一樣 |
| HEIC 照片被跳過 | `pillow-heif` 沒裝起來（32 位元系統常見） |
| Mac `dot_clean` / `ditto` 出現 `.Spotlight-V100: Operation not permitted` | 正常，那是 Mac 自己的索引；用 `find … -name '._*' -delete` 代替，`sudo mdutil -i off /Volumes/KOBOeReader` 關閉索引 |
| 腳本改壞了 | 用文字編輯 App 存檔會把 `"` 變成 `“”`；改用 `nano` 或 VS Code |

查樹莓派紀錄：

```bash
journalctl -u kobo-dashboard-render -n 20 --no-pager
journalctl -u kobo-dashboard-http -n 20 --no-pager
systemctl list-timers | grep kobo
```

## 移除

**Kobo**：刪除 `.adds/dashboard/`、`.adds/nm/dashboard`。要移除 NickelMenu，在 `.adds/nm/` 建一個名為 `uninstall` 的空檔案後重開機。
**樹莓派**：

```bash
sudo systemctl disable --now kobo-dashboard-render.timer kobo-dashboard-http.service
sudo rm /etc/systemd/system/kobo-dashboard-*
rm -rf ~/kobo-dashboard
```

## TODO

- [ ] iPhone 上傳照片：Samba + 「檔案」App 會顯示唯讀（已試 `fruit` VFS、`force user`、`map to guest = never`）。候選方案：樹莓派上做一個 `/upload` 網頁
- [x] 支援 CalDAV + App 專用密碼（可讀家人／分享的行事曆）
- [ ] Kobo 睡眠 / Wi-Fi 管理，降低耗電（參考 trmnl-kobo 的作法）

## 致謝

- [NickelMenu](https://github.com/pgaskin/NickelMenu) — pgaskin
- [FBInk](https://github.com/NiLuJe/FBInk) — NiLuJe
- [KOReader](https://github.com/koreader/koreader)
- [Open-Meteo](https://open-meteo.com/)
