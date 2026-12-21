#!/usr/bin/env python3
"""
把天氣 (Open-Meteo) + Apple 行事曆 (iCloud 公開 .ics 或 CalDAV) 畫成一張灰階 PNG，
給 Kobo Libra H2O (1264x1680 直式) 顯示。

用法:
    python3 render.py            # 讀 config.json，輸出到 config 裡的 output
    python3 render.py --mock     # 不連網，用假資料畫一張測試圖
    python3 render.py --list-calendars   # 列出 CalDAV 帳號裡的行事曆名稱
"""
import datetime as dt
import json
import os
import sys
import urllib.parse
import urllib.request
from zoneinfo import ZoneInfo

from PIL import Image, ImageChops, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.environ.get("DASH_CONFIG", os.path.join(HERE, "config.json"))

WEEKDAYS = "一二三四五六日"

# WMO weather code -> (中文描述, 圖示類別)
WMO = {
    0: ("晴", "sun"), 1: ("大致晴朗", "sun"), 2: ("多雲時晴", "partly"), 3: ("陰", "cloud"),
    45: ("霧", "fog"), 48: ("霧", "fog"),
    51: ("毛毛雨", "rain"), 53: ("毛毛雨", "rain"), 55: ("毛毛雨", "rain"),
    56: ("凍毛毛雨", "rain"), 57: ("凍毛毛雨", "rain"),
    61: ("小雨", "rain"), 63: ("中雨", "rain"), 65: ("大雨", "rain"),
    66: ("凍雨", "rain"), 67: ("凍雨", "rain"),
    71: ("小雪", "snow"), 73: ("中雪", "snow"), 75: ("大雪", "snow"), 77: ("霰", "snow"),
    80: ("陣雨", "rain"), 81: ("陣雨", "rain"), 82: ("強陣雨", "rain"),
    85: ("陣雪", "snow"), 86: ("陣雪", "snow"),
    95: ("雷雨", "storm"), 96: ("雷雨夾冰雹", "storm"), 99: ("雷雨夾冰雹", "storm"),
}

BLACK, DARK, MID, LIGHT, WHITE = 0, 0x44, 0x88, 0xCC, 0xFF
FOOTER_H = 70  # 頁尾 (更新時間) 高度


# ---------------------------------------------------------------- data

def http_get(url, timeout=20):
    req = urllib.request.Request(url, headers={"User-Agent": "kobo-dashboard/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def fetch_weather(cfg):
    q = urllib.parse.urlencode({
        "latitude": cfg["latitude"],
        "longitude": cfg["longitude"],
        "current": "temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,is_day",
        "hourly": "temperature_2m,precipitation_probability,weather_code,is_day",
        "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max",
        "timezone": cfg["timezone"],
        "forecast_days": 6,   # 今天 + 後面 5 天 (直式只用 4 天，橫式用 5 天)
    })
    data = json.loads(http_get("https://api.open-meteo.com/v1/forecast?" + q))
    cur, d = data["current"], data["daily"]
    hours = []
    h = data.get("hourly") or {}
    for i, t in enumerate(h.get("time", [])):
        hours.append({
            "time": dt.datetime.fromisoformat(t),   # 當地時間，沒有時區
            "code": h["weather_code"][i],
            "temp": h["temperature_2m"][i],
            "rain": h["precipitation_probability"][i],
            "is_day": h["is_day"][i],
        })
    days = []
    for i in range(len(d["time"])):
        days.append({
            "date": dt.date.fromisoformat(d["time"][i]),
            "code": d["weather_code"][i],
            "max": d["temperature_2m_max"][i],
            "min": d["temperature_2m_min"][i],
            "rain": d["precipitation_probability_max"][i],
        })
    return {
        "temp": cur["temperature_2m"],
        "feels": cur["apparent_temperature"],
        "humidity": cur["relative_humidity_2m"],
        "code": cur["weather_code"],
        "is_day": cur.get("is_day", 1),
        "hours": hours,
        "days": days,
    }


def caldav_calendars(cfg):
    """用 CalDAV 登入 (iCloud 要用 App 專用密碼)，回傳 {顯示名稱: calendar}"""
    import caldav

    acc = cfg["caldav"]
    client = caldav.DAVClient(url=acc.get("url", "https://caldav.icloud.com"),
                              username=acc["username"], password=acc["password"], timeout=30)
    cals = {}
    for c in client.principal().calendars():
        cals[c.get_display_name() or c.name or str(c.url)] = c
    return cals


def ical_sources(cfg, start, end):
    """依 config 的 calendars 逐一產生 (名稱, icalendar.Calendar 或錯誤)。

    每一筆可以是：
      {"name": "家庭", "url": "webcal://..."}     iCloud 公開連結 (.ics)
      {"name": "家人", "caldav": "家人"}           CalDAV 帳號裡、顯示名稱為「家人」的行事曆
    """
    import icalendar

    dav = None
    for c in cfg["calendars"]:
        label = c.get("name", "")
        try:
            if "caldav" in c:
                if dav is None:
                    try:
                        dav = caldav_calendars(cfg)
                    except Exception as e:  # noqa: BLE001  登入失敗只試一次
                        dav = e
                if isinstance(dav, Exception):
                    raise dav
                cal = dav.get(c["caldav"])
                if cal is None:
                    raise LookupError(f"CalDAV 找不到「{c['caldav']}」，可用的有：{'、'.join(dav)}")
                # 只抓區間內的事件；重複事件由下面 recurring_ical_events 展開
                for obj in cal.search(start=start, end=end, event=True):
                    yield label, obj.icalendar_instance
            else:
                url = c["url"].replace("webcal://", "https://", 1)
                yield label, icalendar.Calendar.from_ical(http_get(url))
        except Exception as e:  # noqa: BLE001  某一個行事曆壞掉，其他照常顯示
            yield label, RuntimeError(" ".join(f"{type(e).__name__}: {e}".split()))


def fetch_events(cfg, tz, now):
    import recurring_ical_events

    start = now.replace(hour=0, minute=0, second=0, microsecond=0)
    # 各版面要看幾天不同 (橫式睡眠版比較寬)，這裡先抓最長的，畫的時候再依版面截斷
    days = max(cfg.get("days_ahead", 7), cfg.get("sleep_days_ahead", 14))
    end = start + dt.timedelta(days=days)
    events, errors, seen = [], [], set()
    for label, cal in ical_sources(cfg, start, end):
        if isinstance(cal, Exception):
            errors.append(f"{label}: {cal}")
            continue
        for ev in recurring_ical_events.of(cal).between(start, end):
            s = ev.get("DTSTART").dt
            e = ev.get("DTEND").dt if ev.get("DTEND") else s
            all_day = not isinstance(s, dt.datetime)
            if all_day:
                s_local = dt.datetime.combine(s, dt.time(), tz)
                e_local = dt.datetime.combine(e, dt.time(), tz)
            else:
                s_local = (s if s.tzinfo else s.replace(tzinfo=tz)).astimezone(tz)
                e_local = (e if e.tzinfo else e.replace(tzinfo=tz)).astimezone(tz)
            # 已經結束的今天行程就不顯示
            if e_local <= now and not all_day:
                continue
            # 同一個行程出現在兩個來源 (例如公開連結和 CalDAV 都設了) 只顯示一次
            key = (str(ev.get("UID", "")), s_local)
            if ev.get("UID") and key in seen:
                continue
            seen.add(key)
            events.append({
                "title": str(ev.get("SUMMARY", "(無標題)")).strip(),
                "start": s_local,
                "end": e_local,
                "all_day": all_day,
                "cal": label,
            })
    if errors:
        print("calendar errors: " + " | ".join(errors), file=sys.stderr)
        if not events:
            raise RuntimeError("; ".join(errors))
    events.sort(key=lambda x: (x["start"].date(), not x["all_day"], x["start"]))
    return events


def list_calendars(cfg):
    """python3 render.py --list-calendars：列出 CalDAV 帳號裡所有行事曆的名稱"""
    if "caldav" not in cfg:
        sys.exit("config.json 裡沒有 caldav 帳號設定")
    for name in caldav_calendars(cfg):
        print(name)


def mock_data(tz, now):
    today = now.date()
    weather = {
        "temp": 18.4, "feels": 16.9, "humidity": 78, "code": 2,
        "days": [
            {"date": today + dt.timedelta(days=i), "code": c, "max": mx, "min": mn, "rain": r}
            for i, (c, mx, mn, r) in enumerate([(2, 21, 15, 10), (61, 19, 14, 70), (3, 18, 13, 30),
                                                (0, 22, 14, 0), (95, 20, 16, 80), (1, 23, 16, 20)])
        ],
    }

    import math
    hours = []
    codes = [3, 3, 3, 2, 2, 61, 61, 61, 80, 3, 3, 2, 2, 1, 0, 0, 1, 2, 3, 3, 61, 61, 3, 3]
    for i in range(72):
        t = dt.datetime.combine(today, dt.time()) + dt.timedelta(hours=i)
        hr = t.hour
        hours.append({
            "time": t, "code": codes[hr], "is_day": 1 if 6 <= hr < 18 else 0,
            "temp": 18 + 4 * math.sin((hr - 9) / 24 * 2 * math.pi) + (i // 24),
            "rain": [10, 10, 10, 20, 20, 60, 70, 70, 50, 30, 20, 20, 20, 10, 0, 0, 10, 20, 30, 30, 60, 70, 40, 30][hr],
        })
    weather["hours"] = hours
    weather["is_day"] = 1 if 6 <= now.hour < 18 else 0

    def at(days, h, m=0):
        return dt.datetime.combine(today + dt.timedelta(days=days), dt.time(h, m), tz)

    events = [
        {"title": "家庭聚餐", "start": at(0, 0), "end": at(1, 0), "all_day": True, "cal": "家庭"},
        {"title": "週會 / Sprint review", "start": at(0, 22), "end": at(0, 23), "all_day": False, "cal": "工作"},
        {"title": "牙醫回診", "start": at(1, 10, 30), "end": at(1, 11, 30), "all_day": False, "cal": "家庭"},
        {"title": "公園散步", "start": at(1, 15), "end": at(1, 17), "all_day": False, "cal": "家庭"},
        {"title": "Code review 會議：這是一個很長很長的標題，用來測試超出寬度時的截斷效果",
         "start": at(3, 14), "end": at(3, 15), "all_day": False, "cal": "工作"},
        {"title": "繳信用卡費", "start": at(4, 0), "end": at(5, 0), "all_day": True, "cal": "家庭"},
        {"title": "旅遊行程確認", "start": at(5, 20), "end": at(5, 21), "all_day": False, "cal": "家庭"},
    ]
    return weather, events


# ---------------------------------------------------------------- drawing

class Fonts:
    def __init__(self, cfg):
        self.reg_path = cfg.get("font_regular", "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc")
        self.bold_path = cfg.get("font_bold", "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc")
        self.index = cfg.get("font_index", 3)  # 3 = Noto Sans CJK TC
        self._cache = {}

    def __call__(self, size, bold=False):
        key = (size, bold)
        if key not in self._cache:
            path = self.bold_path if bold else self.reg_path
            self._cache[key] = ImageFont.truetype(path, size, index=self.index)
        return self._cache[key]


def fit(text, font, width):
    """超過寬度就截斷加 …"""
    if font.getlength(text) <= width:
        return text
    while text and font.getlength(text + "…") > width:
        text = text[:-1]
    return text + "…"


def draw_icon(d, kind, cx, cy, s):
    """用簡單幾何畫天氣圖示，s = 大小基準 (半徑)"""
    w = max(3, s // 12)

    def sun(x, y, r):
        d.ellipse([x - r, y - r, x + r, y + r], outline=BLACK, width=w)
        import math
        for i in range(8):
            a = i * math.pi / 4
            x1, y1 = x + math.cos(a) * r * 1.4, y + math.sin(a) * r * 1.4
            x2, y2 = x + math.cos(a) * r * 1.85, y + math.sin(a) * r * 1.85
            d.line([x1, y1, x2, y2], fill=BLACK, width=w)

    def cloud(x, y, r, fill=WHITE):
        parts = [(x - r * 0.9, y + r * 0.1, r * 0.55), (x - r * 0.2, y - r * 0.3, r * 0.75),
                 (x + r * 0.7, y + r * 0.05, r * 0.6)]
        for px, py, pr in parts:
            d.ellipse([px - pr, py - pr, px + pr, py + pr], fill=BLACK)
        d.rounded_rectangle([x - r * 1.45, y, x + r * 1.3, y + r * 0.65], radius=r * 0.32, fill=BLACK)
        for px, py, pr in parts:
            pr2 = pr - w
            d.ellipse([px - pr2, py - pr2, px + pr2, py + pr2], fill=fill)
        inner_h = r * 0.65 - 2 * w
        d.rounded_rectangle([x - r * 1.45 + w, y + w, x + r * 1.3 - w, y + r * 0.65 - w],
                            radius=max(1, min(r * 0.3 - w, inner_h / 2 - 1)), fill=fill)

    def moon(x, y, r):
        d.ellipse([x - r, y - r, x + r, y + r], fill=BLACK)
        r2 = r * 0.82   # 蓋掉一塊，剩下月牙
        ox, oy = x + r * 0.5, y - r * 0.28
        d.ellipse([ox - r2, oy - r2, ox + r2, oy + r2], fill=WHITE)

    if kind == "sun":
        sun(cx, cy, s * 0.5)
    elif kind == "moon":
        moon(cx, cy, s * 0.5)
    elif kind == "partly_night":
        moon(cx + s * 0.3, cy - s * 0.3, s * 0.34)
        cloud(cx - s * 0.1, cy + s * 0.15, s * 0.55)
    elif kind == "partly":
        sun(cx + s * 0.35, cy - s * 0.35, s * 0.35)
        cloud(cx - s * 0.1, cy + s * 0.15, s * 0.55)
    elif kind == "cloud":
        cloud(cx, cy, s * 0.6, fill=LIGHT)
    elif kind == "fog":
        for i in range(4):
            y = cy - s * 0.45 + i * s * 0.3
            d.line([cx - s * 0.8, y, cx + s * 0.8, y], fill=BLACK, width=w)
    elif kind in ("rain", "snow", "storm"):
        cloud(cx, cy - s * 0.3, s * 0.55, fill=LIGHT)
        base = cy + s * 0.25
        for i in range(3):
            x = cx - s * 0.45 + i * s * 0.45
            if kind == "snow":
                r = s * 0.08
                d.ellipse([x - r, base + s * 0.15 - r, x + r, base + s * 0.15 + r], fill=BLACK)
            elif kind == "storm" and i == 1:
                d.line([x + s * 0.1, base, x - s * 0.1, base + s * 0.25, x + s * 0.1, base + s * 0.25,
                        x - s * 0.1, base + s * 0.5], fill=BLACK, width=w)
            else:
                d.line([x + s * 0.08, base, x - s * 0.08, base + s * 0.35], fill=BLACK, width=w)


def icon_kind(code, is_day=1):
    """WMO 代碼 -> 圖示；晚上的晴天用月亮"""
    kind = WMO.get(code, ("—", "cloud"))[1]
    if not is_day:
        kind = {"sun": "moon", "partly": "partly_night"}.get(kind, kind)
    return kind


def draw_hourly(d, F, hours, now, y, M, W, count=6, step=2, label_f=36):
    """逐時天氣：從下一個整點開始，每 step 小時一格，共 count 格。隔天的時間前面加「明」。回傳高度"""
    start = now.replace(minute=0, second=0, microsecond=0, tzinfo=None) + dt.timedelta(hours=1)
    sel = [h for h in hours if h["time"] >= start][::step][:count]
    if not sel:
        return 0
    col_w = (W - 2 * M) / len(sel)
    for i, h in enumerate(sel):
        cx = M + col_w * i + col_w / 2
        t = h["time"]
        label = f"{'明 ' if t.date() != now.date() else ''}{t.hour:02d}時"
        d.text((cx, y), label, font=F(label_f, True), fill=BLACK, anchor="ma")
        draw_icon(d, icon_kind(h["code"], h["is_day"]), cx, y + 92, 46)
        d.text((cx, y + 142), f"{round(h['temp'])}°", font=F(42, True), fill=BLACK, anchor="ma")
        d.text((cx, y + 192), f"{h['rain']}%" if h["rain"] is not None else "", font=F(30), fill=MID, anchor="ma")
    return 235


def draw_events(d, F, cfg, events, now, x0, x1, y, y_limit, compact=False):
    """行事曆：依日期分組，每組一個「今天/明天/…」標題。放不下就寫「還有更多行程」。
    compact=True 是橫式的窄欄：時間和標題字小一點、不顯示行事曆名稱。"""
    if compact:
        time_f, chip_w, chip_f, title_dx, title_f, row_h, show_tag = 36, 104, 28, 134, 38, 60, False
    else:
        time_f, chip_w, chip_f, title_dx, title_f, row_h, show_tag = 42, 150, 32, 180, 42, 66, True
    cur_day = None
    for ev in events:
        day = ev["start"].date()
        if ev["all_day"] and day < now.date():
            day = now.date()  # 跨日全天行程
        need = (78 if day != cur_day else 0) + row_h
        if y + need > y_limit:
            d.text((x0, y), "⋯ 還有更多行程", font=F(34), fill=MID)
            break
        if day != cur_day:
            cur_day = day
            delta = (day - now.date()).days
            rel = {0: "今天", 1: "明天", 2: "後天"}.get(delta, f"週{WEEKDAYS[day.weekday()]}")
            y += 10
            d.text((x0, y), f"{rel}", font=F(46, True), fill=BLACK)
            d.text((x0 + F(46, True).getlength(rel) + 20, y + 10), f"{day.month}/{day.day}",
                   font=F(36), fill=MID)
            y += 68
        if ev["all_day"]:
            d.rounded_rectangle([x0, y + 6, x0 + chip_w, y + 6 + (chip_f + 14)], radius=10, fill=BLACK)
            d.text((x0 + chip_w / 2, y + 6 + (chip_f + 14) / 2), "全天", font=F(chip_f, True), fill=WHITE, anchor="mm")
        else:
            d.text((x0, y), ev["start"].strftime("%H:%M"), font=F(time_f, True), fill=BLACK)
        tag = f"  [{ev['cal']}]" if show_tag and ev["cal"] and cfg.get("show_calendar_name", True) else ""
        title_x = x0 + title_dx
        avail = x1 - title_x - F(32).getlength(tag)
        d.text((title_x, y), fit(ev["title"], F(title_f), avail), font=F(title_f), fill=BLACK)
        if tag:
            d.text((x1, y + 10), tag.strip(), font=F(32), fill=MID, anchor="ra")
        y += row_h


def render(cfg, weather, events, now, weather_err=None, cal_err=None, next_update=None):
    W, H = cfg.get("width", 1264), cfg.get("height", 1680)
    M = 64  # 左右邊界
    img = Image.new("L", (W, H), WHITE)
    d = ImageDraw.Draw(img)
    F = Fonts(cfg)

    # ---- 標頭：日期
    # Kobo 的系統狀態列 (時間、電量、Wi-Fi) 會蓋住最上面一條，內容整個往下移
    y = 48 + cfg.get("top_inset", 90)
    d.text((M, y), f"{now.month}月{now.day}日", font=F(96, True), fill=BLACK)
    date_w = F(96, True).getlength(f"{now.month}月{now.day}日")
    d.text((M + date_w + 28, y + 40), f"星期{WEEKDAYS[now.weekday()]}", font=F(52), fill=DARK)
    loc = cfg.get("location_name", "")
    d.text((W - M, y + 54), loc, font=F(40), fill=MID, anchor="ra")
    y += 150
    d.line([M, y, W - M, y], fill=BLACK, width=4)

    # ---- 目前天氣 (睡眠版看板沒有時鐘，這裡是「更新當下」的天氣)
    y += 30
    if weather:
        desc, _ = WMO.get(weather["code"], ("—", "cloud"))
        draw_icon(d, icon_kind(weather["code"], weather.get("is_day", 1)), M + 100, y + 92, 120)
        temp = f"{round(weather['temp'])}°"
        d.text((M + 270, y - 22), temp, font=F(160, True), fill=BLACK)
        tx = M + 270 + F(160, True).getlength(temp) + 32
        d.text((tx, y + 10), desc, font=F(58, True), fill=BLACK)
        today = weather["days"][0]
        d.text((tx, y + 88), f"{round(today['min'])}° / {round(today['max'])}°   降雨 {today['rain']}%",
               font=F(40), fill=DARK)
        d.text((tx, y + 140), f"體感 {round(weather['feels'])}°   濕度 {weather['humidity']}%", font=F(34), fill=DARK)
        y += 215

        # ---- 逐時天氣
        if cfg.get("show_hourly", False) and weather.get("hours"):
            d.line([M, y, W - M, y], fill=LIGHT, width=2)
            y += 22
            y += draw_hourly(d, F, weather["hours"], now, y, M, W,
                             cfg.get("hourly_count", 6), cfg.get("hourly_step", 2))
            d.line([M, y, W - M, y], fill=LIGHT, width=2)
            y += 22

        # ---- 未來四天
        days = weather["days"][1:5]
        col_w = (W - 2 * M) / max(1, len(days))
        for i, day in enumerate(days):
            cx = M + col_w * i + col_w / 2
            dd = day["date"]
            label = "明天" if i == 0 else f"週{WEEKDAYS[dd.weekday()]}"
            d.text((cx, y), label, font=F(40, True), fill=BLACK, anchor="ma")
            draw_icon(d, icon_kind(day["code"]), cx, y + 100, 54)
            d.text((cx, y + 152), WMO.get(day["code"], ("—", ""))[0], font=F(32), fill=DARK, anchor="ma")
            d.text((cx, y + 196), f"{round(day['min'])}°–{round(day['max'])}°", font=F(36, True), fill=BLACK,
                   anchor="ma")
            d.text((cx, y + 240), f"降雨 {day['rain']}%" if day["rain"] is not None else "", font=F(30), fill=MID,
                   anchor="ma")
        y += 285
    else:
        d.text((M, y), f"天氣資料取得失敗：{weather_err or ''}"[:60], font=F(36), fill=DARK)
        y += 80

    d.line([M, y, W - M, y], fill=BLACK, width=4)
    y += 28

    # ---- 行事曆
    footer_y = H - FOOTER_H
    if cal_err:
        d.text((M, y), fit(f"行事曆取得失敗：{cal_err}", F(36), W - 2 * M), font=F(36), fill=DARK)
    elif not events:
        d.text((M, y + 20), "接下來沒有行程", font=F(48), fill=MID)
    else:
        draw_events(d, F, cfg, events, now, M, W - M, y, footer_y - 50)

    # ---- 頁尾
    d.line([M, footer_y, W - M, footer_y], fill=LIGHT, width=2)
    foot = f"更新於 {now:%m/%d %H:%M}"
    if next_update:
        foot += f"　下次更新 {when_label(next_update, now)}"
    d.text((W - M, footer_y + 14), foot, font=F(30), fill=MID, anchor="ra")
    return img


LAND_W, LAND_H = 1680, 1264      # 橫放時的畫面大小 (Libra H2O 直式 1264x1680 轉 90 度)
LAND_LEFT_W = 1000               # 左欄 (天氣) 寬度；右欄 (行程) 約 490


def land_header_h(cfg):
    """橫式標頭 (含分隔線) 的底部 y；更新時間在標頭右上，比對內容有沒有變時要排除這一塊"""
    return 40 + cfg.get("top_inset", 20) + 130


def render_landscape(cfg, weather, events, now, weather_err=None, cal_err=None, next_update=None):
    """橫式版面：左邊約六成是天氣 (現在、逐時、後幾天)，右邊是窄的行程欄。
    沒有頁尾：「更新於 / 下次更新」放在標頭右上角。"""
    W, H = LAND_W, LAND_H
    M = 64
    img = Image.new("L", (W, H), WHITE)
    d = ImageDraw.Draw(img)
    F = Fonts(cfg)
    LW = LAND_LEFT_W
    RX0, RX1 = M + LW + 64, W - M     # 右欄 (行程)

    # ---- 標頭：日期　星期　地點　……　更新於 / 下次更新
    y = 40 + cfg.get("top_inset", 20)
    date_txt = f"{now.month}月{now.day}日"
    d.text((M, y), date_txt, font=F(84, True), fill=BLACK)
    x = M + F(84, True).getlength(date_txt) + 48
    wd = f"星期{WEEKDAYS[now.weekday()]}"
    d.text((x, y + 34), wd, font=F(44), fill=DARK)
    x += F(44).getlength(wd) + 48
    loc = cfg.get("location_name", "")
    if loc:
        d.text((x, y + 42), loc, font=F(38), fill=MID)
    upd = f"更新於 {now:%m/%d %H:%M}"
    if next_update:
        upd += f"　下次更新 {when_label(next_update, now)}"
    d.text((W - M, y + 46), upd, font=F(32), fill=MID, anchor="ra")
    y_h = land_header_h(cfg)
    d.line([M, y_h, W - M, y_h], fill=BLACK, width=4)

    bottom = H - 50
    top = y_h + 30
    # 右欄和左欄中間的直線
    d.line([M + LW + 32, top - 6, M + LW + 32, bottom], fill=LIGHT, width=2)

    # ---- 右欄：行程
    if cal_err:
        d.text((RX0, top), fit(f"行事曆取得失敗：{cal_err}", F(34), RX1 - RX0), font=F(34), fill=DARK)
    elif not events:
        d.text((RX0, top + 10), "接下來沒有行程", font=F(44), fill=MID)
    else:
        draw_events(d, F, cfg, events, now, RX0, RX1, top, bottom, compact=True)

    # ---- 左欄：天氣
    if not weather:
        d.text((M, top), f"天氣資料取得失敗：{weather_err or ''}"[:60], font=F(36), fill=DARK)
        return img
    today = weather["days"][0]
    desc, _ = WMO.get(weather["code"], ("—", "cloud"))
    h_cur, h_hour, h_day = 215, 235, 310
    show_hourly = cfg.get("show_hourly", True) and weather.get("hours")
    blocks = h_cur + (h_hour if show_hourly else 0) + h_day
    gaps = 2 if show_hourly else 1
    g = max(36, (bottom - top - blocks) / (gaps + 0.5))

    # 現在天氣
    y = top
    draw_icon(d, icon_kind(weather["code"], weather.get("is_day", 1)), M + 96, y + 100, 120)
    temp = f"{round(weather['temp'])}°"
    d.text((M + 250, y - 16), temp, font=F(150, True), fill=BLACK)
    tx = M + 250 + F(150, True).getlength(temp) + 40
    d.text((tx, y + 4), desc, font=F(56, True), fill=BLACK)
    d.text((tx, y + 76), f"{round(today['min'])}° / {round(today['max'])}°", font=F(42), fill=DARK)
    d.text((tx, y + 130), f"降雨 {today['rain']}%　濕度 {weather['humidity']}%", font=F(34), fill=DARK)
    d.text((tx, y + 174), f"體感 {round(weather['feels'])}°", font=F(34), fill=DARK)
    y += h_cur

    # 逐時天氣
    if show_hourly:
        y += g / 2
        d.line([M, y, M + LW, y], fill=LIGHT, width=2)
        y += g / 2
        draw_hourly(d, F, weather["hours"], now, y, M, LW + 2 * M, cfg.get("landscape_hourly_count", 8),
                    cfg.get("hourly_step", 2), label_f=28)
        y += h_hour

    # 後幾天
    y += g / 2
    d.line([M, y, M + LW, y], fill=LIGHT, width=2)
    y += g / 2 + 6
    days = weather["days"][1:6]
    col_w = LW / max(1, len(days))
    for i, day in enumerate(days):
        cx = M + col_w * i + col_w / 2
        label = "明天" if i == 0 else f"週{WEEKDAYS[day['date'].weekday()]}"
        d.text((cx, y), label, font=F(42, True), fill=BLACK, anchor="ma")
        draw_icon(d, icon_kind(day["code"]), cx, y + 118, 62)
        d.text((cx, y + 180), WMO.get(day["code"], ("—", ""))[0], font=F(32), fill=DARK, anchor="ma")
        d.text((cx, y + 226), f"{round(day['min'])}–{round(day['max'])}°", font=F(40, True), fill=BLACK, anchor="ma")
        d.text((cx, y + 276), f"降雨 {day['rain']}%" if day["rain"] is not None else "", font=F(30), fill=MID,
               anchor="ma")
    return img


def fb_rotate(img, landscape):
    """橫式圖轉成螢幕 (直式 framebuffer) 的方向。
    landscape="left"：直放時的上緣轉到左邊 (裝置逆時針轉 90 度) -> 內容順時針轉 90 度寫進螢幕；
    landscape="right"：上緣轉到右邊 -> 逆時針轉 90 度。"""
    return img.rotate(-90 if landscape == "left" else 90, expand=True)


# ---------------------------------------------------------------- 睡眠版的作息 (要跟 Kobo 的 sleep.sh 一致)

# 預設值和 kobo/dashboard/sleep.sh 開頭一樣；在 config.json 的 "sleep_schedule" 裡改，
# 樹莓派會把它輸出成 sleep-schedule.conf，Kobo 每次醒來都會讀，所以只要改這一個地方。
SLEEP_SCHEDULE = {
    "wake_every": 30,
    "weekday_skip": "00:00-05:50 06:15-18:40 22:00-24:00",
    "weekday_wake": "05:50 18:40",
    "weekend_skip": "00:00-08:20 11:15-18:40 22:00-24:00",
    "weekend_wake": "08:30 18:40",
}


def hm2min(hm):
    h, m = hm.split(":")
    return int(h) * 60 + int(m)


def in_windows(minute, windows):
    for w in windows.split():
        a, b = (hm2min(x) for x in w.split("-"))
        if a == b:
            continue
        if (a > b and (minute >= a or minute < b)) or (a < b and a <= minute < b):
            return True
    return False


def next_wake(t, sched):
    """t 之後 Kobo 睡眠版第一次醒來的時間 (跟 sleep.sh 的 seconds_to_next 同一套規則)"""
    best = None
    every = int(sched["wake_every"])
    for d in range(4):
        day = (t + dt.timedelta(days=d)).date()
        weekend = day.weekday() >= 5
        skip = sched["weekend_skip" if weekend else "weekday_skip"]
        wake = sched["weekend_wake" if weekend else "weekday_wake"]
        base = dt.datetime.combine(day, dt.time(), tzinfo=t.tzinfo)
        cands = [base + dt.timedelta(minutes=hm2min(w)) for w in wake.split()]
        cands += [base + dt.timedelta(minutes=m) for m in range(0, 1440, every) if not in_windows(m, skip)]
        for c in cands:
            if c > t and (best is None or c < best):
                best = c
        if best is not None and best < base + dt.timedelta(days=1):
            break
    return best


def displayed_next_update(now, sched):
    """這張圖被 Kobo 抓到時，畫面上該寫的「下次更新」。
    Kobo 醒來後約 1 分鐘內會抓圖，所以剛過的那次醒來 (90 秒內) 算「正在抓這張」，下次要再往後一次。"""
    this_fetch = next_wake(now - dt.timedelta(seconds=90), sched)
    return next_wake(this_fetch, sched) if this_fetch else None


def when_label(t, now):
    delta = (t.date() - now.date()).days
    hm = f"{t:%H:%M}"
    if delta <= 0:
        return hm
    if delta == 1:
        return f"明天 {hm}"
    return f"週{WEEKDAYS[t.weekday()]} {hm}"


def schedule_conf(sched):
    """輸出給 Kobo 讀的設定檔 (只有 KEY="值" 這種行，Kobo 端會逐行檢查，不會當程式執行)"""
    return "".join(f'{k.upper()}="{sched[k]}"\n' for k in SLEEP_SCHEDULE)


# ---------------------------------------------------------------- main

def same_content(img, path, footer_y, ignore=None):
    """跟上一張比，頁尾以上 (footer_y 之前) 是否完全一樣。ignore=(x0,y0,x1,y1) 這一塊不比 (橫式標頭右上的更新時間)"""
    try:
        with Image.open(path) as old:
            old = old.convert("L")
    except (OSError, ValueError):
        return False
    if old.size != img.size:
        return False
    box = (0, 0, img.width, footer_y)
    a, b = old.crop(box), img.crop(box)
    if ignore:
        for im in (a, b):
            ImageDraw.Draw(im).rectangle(ignore, fill=WHITE)
    return ImageChops.difference(a, b).getbbox() is None


def main():
    cfg = json.load(open(CONFIG_PATH, encoding="utf-8"))
    tz = ZoneInfo(cfg.get("timezone", "Asia/Taipei"))
    now = dt.datetime.now(tz)
    if "--list-calendars" in sys.argv:
        list_calendars(cfg)
        return

    weather = events = None
    weather_err = cal_err = None
    if "--mock" in sys.argv:
        weather, events = mock_data(tz, now)
    else:
        try:
            weather = fetch_weather(cfg)
        except Exception as e:  # noqa: BLE001
            weather_err = str(e)
        try:
            events = fetch_events(cfg, tz, now)
        except Exception as e:  # noqa: BLE001
            cal_err = str(e)

    out = cfg.get("output", os.path.join(HERE, "out", "dashboard.png"))
    out_dir = os.path.dirname(out)
    os.makedirs(out_dir, exist_ok=True)
    sched = {**SLEEP_SCHEDULE, **cfg.get("sleep_schedule", {})}
    errs = (" (weather error: %s)" % weather_err if weather_err else "") + (
        " (calendar error: %s)" % cal_err if cal_err else "")

    # 一般版 (Kobo 介面還在，上方要留給狀態列) 和睡眠版 (介面關掉了，不用留；沒有時鐘所以加逐時天氣和下次更新)
    nxt = displayed_next_update(now, sched)
    variants = [
        (out, {**cfg}, None),
        (os.path.join(out_dir, "dashboard-sleep.png"),
         {**cfg, "top_inset": cfg.get("sleep_top_inset", 20), "show_hourly": cfg.get("sleep_show_hourly", True),
          # 橫放：直放時的上緣轉到哪一邊 ("left" / "right")；false = 直放
          "landscape": cfg.get("sleep_landscape", "right")}, nxt),
    ]
    for path, vcfg, next_update in variants:
        horizon = now.replace(hour=0, minute=0, second=0, microsecond=0) + dt.timedelta(
            days=vcfg.get("sleep_days_ahead", 14) if next_update is not None else vcfg.get("days_ahead", 7))
        shown = [e for e in events or [] if e["start"] < horizon]
        write_variant(path, vcfg, weather, shown, now, weather_err, cal_err, next_update, errs)

    # 給 Kobo 睡眠版讀的作息 (內容沒變就不動檔案)
    conf_path = os.path.join(out_dir, "sleep-schedule.conf")
    conf = schedule_conf(sched)
    if not os.path.exists(conf_path) or open(conf_path, encoding="utf-8").read() != conf:
        with open(conf_path + ".tmp", "w", encoding="utf-8") as fh:
            fh.write(conf)
        os.replace(conf_path + ".tmp", conf_path)


def write_variant(out, vcfg, weather, events, now, weather_err, cal_err, next_update, errs):
    land = vcfg.get("landscape") if vcfg.get("landscape") in ("left", "right") else None
    if land:
        img = render_landscape(vcfg, weather, events, now, weather_err, cal_err, next_update)
        # 比對時排除標頭右上的更新時間；整張 (沒有頁尾) 都要比
        same_args = (img.height, (img.width // 2, 0, img.width, land_header_h(vcfg) - 4))
    else:
        img = render(vcfg, weather, events, now, weather_err, cal_err, next_update)
        same_args = (vcfg.get("height", 1680) - FOOTER_H, None)
    raw_path = os.path.splitext(out)[0] + ".raw.gz"
    sig_path = out + ".sig"
    sig = (when_label(next_update, now) if next_update else "") + ("|" + land if land else "")
    old_sig = open(sig_path, encoding="utf-8").read() if os.path.exists(sig_path) else ""
    # 內容 (頁尾/更新時間以外) 和「下次更新」都沒變就不覆寫，Kobo 會以為沒更新而不重畫、不閃屏。
    # 但至少每 refresh_minutes 分鐘還是覆寫一次，讓更新時間不會停太久。
    max_age = vcfg.get("refresh_minutes", 30) * 60
    if ("--force" not in sys.argv and os.path.exists(raw_path) and sig == old_sig
            and dt.datetime.now().timestamp() - os.path.getmtime(out) < max_age
            and same_content(img, out, *same_args)):
        print(f"unchanged {out}")
        return
    tmp = out + ".tmp"
    img.save(tmp, format="PNG")      # 預覽 PNG 保持「看起來正的」(橫式就是橫的)
    os.replace(tmp, out)  # 原子替換，Kobo 不會抓到寫一半的檔
    # Kobo 用的原始 framebuffer 版本 (*.raw.gz)：螢幕是直式的，橫式圖要先轉 90 度
    from fbraw import write_raw_gz
    write_raw_gz(fb_rotate(img, land) if land else img, raw_path, vcfg.get("fb_line_length", 5120))
    with open(sig_path, "w", encoding="utf-8") as fh:
        fh.write(sig)
    print(f"wrote {out}{errs}")


if __name__ == "__main__":
    main()
