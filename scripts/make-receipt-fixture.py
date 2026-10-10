#!/usr/bin/env python3
"""生成中文小票测试图（供 ReceiptOCRTests 使用）。
用法：python3 scripts/make-receipt-fixture.py [输出路径]
默认写入系统临时目录，与应用测试共用同一路径。
"""
import sys, os, tempfile
from PIL import Image, ImageDraw, ImageFont

out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(tempfile.gettempdir(), "yz_receipt_fixture.png")
W, H = 720, 1000
img = Image.new("RGB", (W, H), "white")
draw = ImageDraw.Draw(img)
font, big = None, None
for fp in ["/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/Supplemental/Songti.ttc"]:
    try:
        font = ImageFont.truetype(fp, 34)
        big = ImageFont.truetype(fp, 44)
        break
    except Exception:
        continue
if font is None:
    font = big = ImageFont.load_default()

lines = [
    ("星巴克咖啡 建国路店", big),
    ("--------------------------------", font),
    ("拿铁 大杯        32.00", font),
    ("燕麦曲奇          18.00", font),
    ("优惠券            -5.00", font),
    ("--------------------------------", font),
    ("合计             45.00", big),
    ("微信支付          45.00", font),
    ("2026-10-10 09:12", font),
    ("感谢光临", font),
]
y = 90
for text, f in lines:
    draw.text((70, y), text, fill="black", font=f)
    y += 78
img.save(out)
print(out)
