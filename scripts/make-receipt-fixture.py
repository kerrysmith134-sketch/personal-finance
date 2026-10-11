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

def render(path, lines, title_big=True, width=W):
    img = Image.new("RGB", (width, 90 + 78 * len(lines) + 40), "white")
    d = ImageDraw.Draw(img)
    y = 60
    for text, f in lines:
        d.text((60, y), text, fill="black", font=f)
        # 行距按字号算：固定 78px 会让「应付金额」那个大号数字和下一行叠在一起
        # （实测叠了之后 Vision 直接读不出这一行——夹具自身的缺陷，会被误当成识别 bug）
        y += max(78, int(getattr(f, "size", 34) * 1.7))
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
        small = ImageFont.truetype(fp, 26)
        break
    except Exception:
        continue
if huge is None:
    huge = mid = small = font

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

# MARK: 烧烤长票（复刻用户真机照片的版式：单价/数量/小计三列 + 商品名折行 + 每项「会员价」负数穿插）
# 版式与用户拍的那张一致（表头三列、名字折行、会员价行插在商品之间、末尾 菜品原价/会员价/应付金额 三行）。
# 数字保持自洽：原价 233.20 − 会员价 15.30 = 应付 217.90。
bbq = [
    ("菜品                单价    数量     小计", mid),
    ("红烧黄鱼（不能        18.00          1/份     18.00", font),
    ("免辣）", font),
    ("-会员价                                -1.10", mid),
    ("纯烤·招牌肉筋         3.50   10/串    35.00", font),
    ("-会员价                                 -2.00", mid),
    ("纯烤·鲜切盐筋          22.00          1/份     22.00", font),
    ("（10串）", font),
    ("-会员价                                 -2.10", mid),
    ("纯烤·鲜切牛肉          3.90   10/串    39.00", font),
    ("（纯瘦）", font),
    ("-会员价                                 -2.10", mid),
    ("鱿鱼（甜辣）           7.00   2/串     14.00", font),
    ("-会员价                                 -1.40", mid),
    ("招牌·包浆豆腐          2.80   4/串     11.20", font),
    ("-会员价                                 -0.20", mid),
    ("豆皮撕面筋            19.00          1/份     19.00", font),
    ("-会员价                                 -1.00", mid),
    ("纯烤·招牌薄饼          28.00          1/份     28.00", font),
    ("-会员价                                 -1.50", mid),
    ("蒜包鸡肉串             8.00   1/份      8.00", font),
    ("-会员价                                 -0.50", mid),
    ("娃哈哈AD钙             3.50   6/串     21.00", font),
    ("-做法：冰", mid),
    ("汉斯小木屋（荔          6.00   1/瓶      6.00", font),
    ("枝味）", font),
    ("-做法：冰", mid),
    ("青岛白啤               6.00   1/瓶      6.00", font),
    ("-做法：冰", mid),
    ("青岛白啤              12.00   1/瓶     12.00", font),
    ("菜品原价                              233.20", mid),
    ("整单备注：烧烤 半辣 半免辣", mid),
    ("会员价                                -15.30", mid),
    ("应付金额", big),
    ("217.90", huge),
    ("操作员：18993352509", mid),
    ("打印时间：2026/09/22 19:46:47", mid),
    ("单号：11260922190803539300034", mid),
]
render(os.path.join(tmp, "yz_receipt_bbq.png"), bbq)
print(" -", os.path.join(tmp, "yz_receipt_bbq.png"))

# MARK: 芙蓉堂版式（用户第二张实拍票：六列表格 + 分区表头 + 五段汇总）
#
# 三个新特点（与前面几张都不同）：
#   ① 六列 品项/数量/单位/单价/小计/注 —— 菜名与单价容易被 OCR 打碎成多行；
#   ② 分区表头（凉菜/热菜/面点/酒水）**本身没有金额**，是表头不是菜品；
#   ③ 底部五段汇总：应收 697 / 优惠 88 / 实收 609 / 收款 0 / 找零 -609。
#
# 数字自洽：明细 58+88+88+48+128+138+10+139 = 697 = 应收；
#           应收 697 − 优惠 88 = 实收 609；找零 = 收款 0 − 实收 609 = -609。
# **正确答案是实收 609.00**（真正付掉的钱），不是应收 697（折扣前）。
# 真实照片上 Vision 把汇总标签全丢了，因此这条链路还靠「汇总区（应收−优惠）」兜底（见 ReceiptSummaryBlockTests）。
furongtang = [
    ("芙蓉堂·中国菜", big),
    ("预结单", big),
    ("NO: YY000102-260514-0003", font),
    ("厅： 二楼包间    客位：301-陆", font),
    ("人数：3    席数：1", font),
    ("开始时间： 2026/5/14 星期四 上午 11:19:36", font),
    ("--------------------------------", font),
    ("品项费： 697.00      最低消费补齐： 0.00", font),
    ("服务费： 0.00", font),
    ("品项        数量  单位   单价     小计    注", small),
    ("凉菜", mid),
    ("捞汁河虾仁空心  1.00   例   58.00   58.00", small),
    ("五香秦川牛肉    1.00   例   88.00   88.00    赠", small),
    ("大果盘          1.00   例   88.00   88.00", small),
    ("热菜", mid),
    ("白灼西兰苔      1.00   例   48.00   48.00", small),
    ("芦笋酿酸羊肚菌  1.00   例  128.00  128.00", small),
    ("蒜蓉粉丝虾球    1.00   例  138.00  138.00", small),
    ("面点", mid),
    ("米饭            2.00   位    5.00   10.00", small),
    ("酒水", mid),
    ("汉中仙毫        1.00   壶  139.00  139.00", small),
    ("--------------------------------", font),
    ("优惠信息", mid),
    ("赠送优惠                          88.00", small),
    ("--------------------------------", font),
    ("应收：                           697.00", small),
    ("优惠：                            88.00", small),
    ("实收：                           609.00", small),
    ("收款：                             0.00", small),
    ("找零：                          -609.00", small),
    ("********************************", font),
    ("收款员： 安相相", small),
    ("地址： 陕西省西安市长安区东长安街660号", small),
]
render(os.path.join(tmp, "yz_receipt_furongtang.png"), furongtang, width=900)
print(" -", os.path.join(tmp, "yz_receipt_furongtang.png"))

def _perspective_coefficients(ul, ur, lr, ll, xul, xur, xlr, xll):
    """四点透视变换系数（PIL transform 需要 8 个系数）。
    不依赖 numpy：手写 8×8 高斯消元（脚本要能在最小环境里跑）。"""
    pairs = list(zip([ul, ur, lr, ll], [xul, xur, xlr, xll]))
    A, B = [], []
    for (x, y), (u, v) in pairs:
        A.append([x, y, 1, 0, 0, 0, -u * x, -u * y]); B.append(u)
        A.append([0, 0, 0, x, y, 1, -v * x, -v * y]); B.append(v)

    n = 8
    for col in range(n):
        pivot = max(range(col, n), key=lambda r: abs(A[r][col]))
        A[col], A[pivot] = A[pivot], A[col]
        B[col], B[pivot] = B[pivot], B[col]
        if abs(A[col][col]) < 1e-12:
            raise ValueError("透视变换矩阵奇异")
        for row in range(n):
            if row == col:
                continue
            factor = A[row][col] / A[col][col]
            for k in range(col, n):
                A[row][k] -= factor * A[col][k]
            B[row] -= factor * B[col]
    return tuple(B[i] / A[i][i] for i in range(n))


# MARK: 「手机实拍」变体：透视畸变 + 模糊 + 暗背景 + JPEG 压缩
# 干净的渲染图好读，真机照片不好读（倾斜、手抖、光线差、压缩）。
# 用同一张票做一份"拍歪了"的版本，逼管线在真实成像条件下也给对总额。
try:
    from PIL import ImageFilter
    src = Image.open(os.path.join(tmp, "yz_receipt_bbq.png")).convert("RGB")
    w, h = src.size
    # 轻微梯形畸变（上窄下宽，模拟手持角度）
    inset = int(w * 0.06)
    warped = src.transform(
        (w, h), Image.PERSPECTIVE,
        _perspective_coefficients((0, 0), (w, 0), (w, h), (0, h),
                                  (inset, 0), (w - inset, int(h * 0.02)), (w - inset // 2, h), (inset // 2, h - int(h * 0.02))),
        resample=Image.BICUBIC,
    )
    warped = warped.filter(ImageFilter.GaussianBlur(0.8))
    # 贴到暗背景（瓷砖地面）上，留出边距
    pad = int(w * 0.14)
    canvas = Image.new("RGB", (w + pad * 2, h + pad * 2), (52, 50, 54))
    canvas.paste(warped, (pad, pad))
    out = os.path.join(tmp, "yz_receipt_bbq_photo.jpg")
    canvas.save(out, quality=62)          # 压缩到接近微信转发的画质
    print(" -", out)
except Exception as exc:                   # 生成失败要说出来，不能静默少一张
    print(" ! 实拍变体生成失败：", exc)
