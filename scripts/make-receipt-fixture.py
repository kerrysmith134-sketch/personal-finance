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

# MARK: 10 道菜的真实版式小票（用户真机报的问题：只识别出第一道菜）
# 两个变体：
#   yz_receipt_ten_dish.png   —— 有合计行，且合计用小字标签 + 大字号金额（考验行合并）
#   yz_receipt_no_total.png   —— 完全没有合计关键字（考验明细求和兜底）

def render(path, lines, title_big=True):
    img = Image.new("RGB", (W, 90 + 78 * len(lines) + 40), "white")
    d = ImageDraw.Draw(img)
    y = 60
    for text, f in lines:
        d.text((60, y), text, fill="black", font=f)
        y += 78
    img.save(path)

dishes = [
    "宫保鸡丁", "水煮牛肉", "干煸四季豆", "麻婆豆腐", "酸辣汤",
    "蒜泥白肉", "番茄炒蛋", "清炒时蔬", "米饭", "酸梅汤",
]
prices = ["38.00", "68.00", "26.00", "22.00", "18.00", "42.00", "16.00", "14.00", "4.00", "12.00"]
total = sum(float(x) for x in prices)  # 260.00

base = [("川味小馆（建国路店）", big), ("------------------------------", font)]
base += [(f"{d}          {p}", font) for d, p in zip(dishes, prices)]

tmp = tempfile.gettempdir()
# 变体一：合计行 = 小字"合计" + 大字号金额（不同字号，考验行合并）
render(os.path.join(tmp, "yz_receipt_ten_dish.png"),
       base + [("合计", font), (f"{total:.2f}", big), ("2026-10-10 19:32", font)])
# 变体二：整张票没有任何合计关键字
render(os.path.join(tmp, "yz_receipt_no_total.png"),
       base + [("2026-10-10 19:32", font), ("感谢光临", font)])
print("已生成：")
for name in ["yz_receipt_fixture.png", "yz_receipt_ten_dish.png", "yz_receipt_no_total.png"]:
    path = os.path.join(tmp, name)
    print(" -", path, os.path.exists(path))

# MARK: 餐厅长票版式（复现真实失败：标签行与折扣列同高、总额单独一行且字号最大）
# 账目自洽：88 + 68 + 61.90 = 217.90；原价 233.20 − 会员价 15.30 = 217.90
huge = None
for fp in ["/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/Supplemental/Songti.ttc"]:
    try:
        huge = ImageFont.truetype(fp, 92)
        mid = ImageFont.truetype(fp, 30)
        break
    except Exception:
        continue
if huge is None:
    huge = mid = font

restaurant = [
    ("川味小馆（建国路店）", big),
    ("------------------------------", font),
    ("宫保鸡丁                    88.00", font),
    ("水煮牛肉                    68.00", font),
    ("干煸四季豆                  61.90", font),
    ("菜品原价                    233.20", mid),
    ("会员价                      -15.30", mid),
    ("------------------------------", font),
    ("应付金额", big),
    ("217.90", huge),
]
render(os.path.join(tmp, "yz_receipt_restaurant.png"), restaurant)
print(" -", os.path.join(tmp, "yz_receipt_restaurant.png"))
