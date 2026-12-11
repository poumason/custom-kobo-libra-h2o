"""
把灰階圖片轉成 Kobo framebuffer 的原始格式 (.raw.gz)，讓 Kobo 直接寫進 /dev/fb0。
這樣 Kobo 端只需要「沒有圖片支援」的精簡版 fbink 來刷新畫面。

Libra H2O (fbink 偵測結果)：1264x1680, 32bpp BGRA, line length 5120 bytes (= 1280 px)
灰階的 B=G=R，所以通道順序不影響。
"""
import gzip
import os

from PIL import Image


def write_raw_gz(img, path, line_length=5120, bpp=32):
    """img: PIL L 圖片 (已是螢幕大小)。原子寫入 path。"""
    if bpp != 32:
        raise ValueError("only 32bpp framebuffers are supported")
    stride_px = line_length // 4
    W, H = img.size
    if stride_px < W:
        raise ValueError(f"line_length {line_length} is narrower than image width {W}")
    canvas = Image.new("L", (stride_px, H), 255)  # 每行右側的補白
    canvas.paste(img.convert("L"), (0, 0))
    data = canvas.convert("RGBA").tobytes()  # L->RGBA: R=G=B=gray, A=255
    tmp = path + ".tmp"
    with gzip.open(tmp, "wb", compresslevel=6) as fh:
        fh.write(data)
    os.replace(tmp, path)
