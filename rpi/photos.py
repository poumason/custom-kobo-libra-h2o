#!/usr/bin/env python3
"""
把 photos/ 資料夾裡的照片轉成 Kobo Libra H2O 好看的格式：
  - 依 EXIF 轉正
  - 裁切 / 補邊成 1264x1680
  - 轉灰階、自動拉對比、抖動成 16 階灰 (電子紙原生灰階數)
輸出到 out/photos/，並產生 out/photos/index.txt 給 Kobo 讀。

只會處理新增或修改過的照片；刪掉的照片，輸出也會一起清掉。
iPhone 的 HEIC 需要另外裝 pillow-heif。
"""
import datetime as dt
import hashlib
import json
import os
import random

from PIL import Image, ImageEnhance, ImageOps

from fbraw import write_raw_gz

try:
    from pillow_heif import register_heif_opener
    register_heif_opener()
except ImportError:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.environ.get("DASH_CONFIG", os.path.join(HERE, "config.json"))
EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif"}


def gray16_palette():
    pal = Image.new("P", (1, 1))
    levels = [i * 17 for i in range(16)]  # 0, 17, ... 255
    pal.putpalette([v for lv in levels for v in (lv, lv, lv)] + [0] * (768 - 48))
    return pal


def convert(src, dst, cfg, W, H, pal):
    im = ImageOps.exif_transpose(Image.open(src))
    im = im.convert("L")
    if cfg.get("photo_rotate_landscape", False) and im.width > im.height:
        im = im.rotate(90, expand=True)
    if cfg.get("photo_mode", "fill") == "fit":
        bg = cfg.get("photo_background", 255)
        im.thumbnail((W, H), Image.LANCZOS)
        canvas = Image.new("L", (W, H), bg)
        canvas.paste(im, ((W - im.width) // 2, (H - im.height) // 2))
        im = canvas
    else:
        # 重心略偏上，人像比較不會被切到頭
        im = ImageOps.fit(im, (W, H), Image.LANCZOS, centering=(0.5, 0.4))
    im = ImageOps.autocontrast(im, cutoff=1)
    im = ImageEnhance.Contrast(im).enhance(cfg.get("photo_contrast", 1.15))
    im = im.convert("RGB").quantize(palette=pal, dither=Image.Dither.FLOYDSTEINBERG).convert("L")
    tmp = dst + ".tmp"
    im.save(tmp, format="PNG")
    os.replace(tmp, dst)
    write_raw_gz(im, dst[:-4] + ".raw.gz", cfg.get("fb_line_length", 5120))


def main():
    cfg = json.load(open(CONFIG_PATH, encoding="utf-8"))
    W, H = cfg.get("width", 1264), cfg.get("height", 1680)
    src_dir = cfg.get("photos_dir", os.path.join(HERE, "photos"))
    out_root = os.path.dirname(cfg.get("output", os.path.join(HERE, "out", "dashboard.png")))
    out_dir = os.path.join(out_root, "photos")
    os.makedirs(out_dir, exist_ok=True)
    os.makedirs(src_dir, exist_ok=True)

    # 影響輸出的設定也算進 hash，改設定會自動重轉
    settings = json.dumps({k: cfg.get(k) for k in
                           ("photo_mode", "photo_background", "photo_rotate_landscape", "photo_contrast")},
                          sort_keys=True)
    pal = gray16_palette()
    names, made, failed = [], 0, 0
    for root, _, files in os.walk(src_dir):
        for f in sorted(files):
            if f.startswith(".") or os.path.splitext(f)[1].lower() not in EXTS:
                continue
            src = os.path.join(root, f)
            st = os.stat(src)
            key = f"{os.path.relpath(src, src_dir)}|{st.st_mtime_ns}|{st.st_size}|{W}x{H}|{settings}"
            name = hashlib.sha1(key.encode()).hexdigest()[:16] + ".png"
            dst = os.path.join(out_dir, name)
            if not os.path.exists(dst) or not os.path.exists(dst[:-4] + ".raw.gz"):
                try:
                    convert(src, dst, cfg, W, H, pal)
                    made += 1
                except Exception as e:  # noqa: BLE001
                    print(f"skip {src}: {e}")
                    failed += 1
                    continue
            names.append(name)

    # 清掉已不存在的照片
    keep = set(names)
    for f in os.listdir(out_dir):
        base = f[:-7] + ".png" if f.endswith(".raw.gz") else f
        if (f.endswith(".png") or f.endswith(".raw.gz")) and base not in keep:
            os.remove(os.path.join(out_dir, f))

    if cfg.get("photo_shuffle", False):
        random.Random(dt.date.today().toordinal()).shuffle(names)  # 每天換一次順序

    tmp = os.path.join(out_dir, "index.txt.tmp")
    with open(tmp, "w") as fh:
        fh.write("".join(n + "\n" for n in names))
    os.replace(tmp, os.path.join(out_dir, "index.txt"))
    print(f"photos: {len(names)} total, {made} new, {failed} failed")


if __name__ == "__main__":
    main()
