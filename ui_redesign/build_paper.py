# ui_redesign/build_paper.py
# 生成可平铺的纸纹噪点（给游戏 UI 当羊皮纸纹理叠层用）
# 输出：../assets/ui/paper_grain.png（96×96，RGBA，噪点稀疏、低对比）
from PIL import Image
import random

random.seed(7)
SIZE = 96
img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
px = img.load()

for y in range(SIZE):
    for x in range(SIZE):
        r = random.random()
        if r < 0.55:
            continue                       # 大部分像素透明，避免糊成灰雾
        if r < 0.80:
            v = random.randint(150, 235)   # 亮斑：纸纤维受光
            px[x, y] = (v, v - 10, v - 30, random.randint(20, 46))
        else:
            v = random.randint(0, 40)      # 暗斑：纤维阴影
            px[x, y] = (v, v, v, random.randint(16, 40))

img.save(r"C:\Users\18749\Documents\finger-empire-\assets\ui\paper_grain.png")
print("paper_grain.png", img.size)
