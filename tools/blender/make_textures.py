"""生成手绘风贴图（每个材质一张无缝贴图）——给 models/medieval 那批建筑用。

用法（用带 numpy + Pillow 的 Python 跑，比如 DSH 的 bundled python）：
    python tools/blender/make_textures.py --out models/medieval/textures --tile 256

和"图集+取模 UV"的旧方案相比，这里每个材质单独一张图：
模型的 UV 用世界坐标直接平铺（不加 clamp/取模），所以 5 米大墙和 0.2 米垛口
上的砖块大小一致，不会被压缩。每张图都是可无缝平铺的周期图案。

风格要点（手绘/绘画感）：
  * 砌块明暗、灰缝、上亮下暗的"画出浮雕"
  * 屋瓦错缝、木纹顺纹笔刷、茅草草茎、布褶、金属刷痕、金箔斑驳
  * 全局一层低频冷暖色差 + 提饱和，模拟水彩笔触的不均匀
"""

import argparse
import math
import os

import numpy as np
from PIL import Image, ImageDraw

# (文件名, sRGB 底色, 图案类型)
TEXTURE_SPECS = [
    ("stone_light", (0.62, 0.59, 0.53), "stone"),
    ("stone_mid", (0.50, 0.47, 0.42), "stone"),
    ("stone_dark", (0.38, 0.35, 0.31), "stone"),
    ("stone_alt", (0.56, 0.52, 0.46), "stone"),
    ("stone_warm", (0.48, 0.44, 0.38), "stone"),
    ("brick", (0.52, 0.28, 0.22), "brick"),
    ("soil", (0.34, 0.24, 0.16), "plaster"),
    ("crop", (0.55, 0.62, 0.26), "thatch"),
    ("team_shingle", (0.88, 0.88, 0.86), "team_shingle"),
    ("team_cloth", (0.90, 0.90, 0.88), "cloth"),
    ("white_stone", (0.76, 0.75, 0.71), "stone"),
    ("marble", (0.86, 0.85, 0.82), "stone"),
    ("wood", (0.38, 0.24, 0.13), "wood"),
    ("wood_dark", (0.22, 0.14, 0.08), "wood"),
    ("roof_slate", (0.23, 0.28, 0.35), "shingle"),
    ("roof_red", (0.50, 0.18, 0.14), "shingle"),
    ("thatch", (0.56, 0.43, 0.22), "thatch"),
    ("leaf", (0.30, 0.50, 0.22), "thatch"),
    ("team_thatch", (0.90, 0.86, 0.78), "thatch"),
    ("plaster", (0.80, 0.75, 0.64), "plaster"),
    ("window", (0.04, 0.05, 0.07), "glass"),
    ("metal", (0.30, 0.31, 0.34), "metal"),
    ("gold", (0.78, 0.58, 0.17), "gold"),
    ("banner_red", (0.58, 0.11, 0.10), "cloth"),
    ("ground", (0.26, 0.27, 0.26), "plaster"),
]


def smoothstep(t):
    return t * t * (3.0 - 2.0 * t)


def periodic_noise(size, fy, fx, rng):
    """周期性值噪声：fy 行频率，fx 列频率（各自取整，保证无缝）。"""
    fy = max(1, int(fy))
    fx = max(1, int(fx))
    grid = rng.random((fy, fx))
    ys = np.arange(size) / float(size) * fy
    xs = np.arange(size) / float(size) * fx
    y0 = np.floor(ys).astype(int) % fy
    y1 = (y0 + 1) % fy
    x0 = np.floor(xs).astype(int) % fx
    x1 = (x0 + 1) % fx
    ty = smoothstep((ys - np.floor(ys)).reshape(-1, 1))
    tx = smoothstep((xs - np.floor(xs)).reshape(1, -1))
    a = grid[np.ix_(y0, x0)]
    b = grid[np.ix_(y0, x1)]
    c = grid[np.ix_(y1, x0)]
    d = grid[np.ix_(y1, x1)]
    top = a * (1.0 - tx) + b * tx
    bot = c * (1.0 - tx) + d * tx
    return top * (1.0 - ty) + bot * ty


def fbm(size, base_freq, octaves, rng, aniso=(1.0, 1.0)):
    out = np.zeros((size, size))
    amp = 0.5
    total = 0.0
    for o in range(octaves):
        f = base_freq * (2 ** o)
        out += amp * periodic_noise(size, round(f * aniso[0]), round(f * aniso[1]), rng)
        total += amp
        amp *= 0.5
    return out / total


def base_field(size, color):
    return np.ones((size, size, 3)) * np.array(color, dtype=float)[None, None, :]


def paint_watercolor(base, rng, amount=1.0):
    """叠一层低频冷暖色差 + 细噪声，做出水彩式的强弱不均。"""
    size = base.shape[0]
    warm = fbm(size, 2, 4, rng) - 0.5
    fine = fbm(size, 8, 4, rng) - 0.5
    out = base.copy()
    out[..., 0] *= 1.0 + warm * 0.07 * amount
    out[..., 2] *= 1.0 - warm * 0.06 * amount
    out *= (1.0 + fine * 0.08 * amount)[..., None]
    return out


def tile_stone(size, color, rng):
    img = base_field(size, color)
    row_h = size // 8
    blk = np.ones((size, size))
    mortar = np.zeros((size, size), dtype=bool)
    light_edge = np.zeros((size, size))
    dark_edge = np.zeros((size, size))
    for r in range(8):
        y0, y1 = r * row_h, (r + 1) * row_h
        n = int(rng.integers(3, 6))
        cuts = np.sort(rng.integers(0, size, size=max(0, n - 1)))
        bounds = np.concatenate(([0], cuts, [size]))
        for bi in range(len(bounds) - 1):
            x0, x1 = int(bounds[bi]), int(bounds[bi + 1])
            if x1 - x0 < 10:
                continue
            blk[y0:y1, x0:x1] = 1.0 + float(rng.normal(0.0, 0.05))
            mortar[y0:y1, x0:min(x0 + 2, x1)] = True
            mortar[y0:y1, max(x1 - 2, x0):x1] = True
            light_edge[y0 + 2:y0 + 5, x0:x1] = 1.0
            dark_edge[y1 - 5:y1 - 2, x0:x1] = 1.0
        mortar[y0:y0 + 2, :] = True
    grain = (fbm(size, 3, 5, rng) - 0.5) * 0.22
    brush = (fbm(size, 2, 3, rng, aniso=(1, 3)) - 0.5) * 0.14
    col = img * (blk + grain + brush)[..., None]
    col += light_edge[..., None] * 0.10
    col -= dark_edge[..., None] * 0.10
    col[mortar] *= 0.78
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.3)


def tile_brick(size, color, rng):
    """红砖：小尺寸错缝砌块 + 浅灰砖缝（炉膛/烟囱/面包炉用）。"""
    img = base_field(size, color)
    row_h = size // 12
    blk = np.ones((size, size))
    mortar = np.zeros((size, size), dtype=bool)
    light_edge = np.zeros((size, size))
    dark_edge = np.zeros((size, size))
    rows = 12
    for r in range(rows):
        y0, y1 = r * row_h, min(size, (r + 1) * row_h)
        off = (row_h // 2) if r % 2 else 0
        n = 6
        for k in range(-1, n + 1):
            x0 = off + k * (size // n)
            x1 = x0 + (size // n) - 2
            idx = np.arange(max(0, x0), min(size, x1)) % size
            if idx.size == 0:
                continue
            blk[y0:y1, idx] = 1.0 + float(rng.normal(0.0, 0.06))
            mortar[y0:y1, idx[:1]] = True
            mortar[y0:y1, idx[-1:]] = True
            light_edge[y0 + 1:y0 + 3, idx] = 1.0
            dark_edge[max(y0, y1 - 3):y1, idx] = 1.0
    grain = (fbm(size, 4, 5, rng) - 0.5) * 0.20
    brush = (fbm(size, 2, 3, rng, aniso=(1, 4)) - 0.5) * 0.14
    col = img * (blk + grain + brush)[..., None]
    col += light_edge[..., None] * 0.09
    col -= dark_edge[..., None] * 0.09
    joint = np.array([0.62, 0.60, 0.56], dtype=float)
    col[mortar] = col[mortar] * 0.45 + joint[None, :] * 0.55
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.2)


def tile_team_shingle(size, color, rng):
    """阵营色屋瓦：中性底 + 灰阶瓦片明暗，运行时整体乘以阵营色。

    底色调成接近白色，ClientRenderer 里对 team_* 材质做全额染色，
    屋顶就会变成干净的阵营主色；瓦片明暗/笔触仍然保留。
    """
    img = base_field(size, color)
    row_h = size // 8
    width = size // 8
    shade = np.zeros((size, size))
    for r in range(8):
        y0, y1 = r * row_h, (r + 1) * row_h
        off = 0 if r % 2 == 0 else width // 2
        for k in range(-1, 9):
            x0 = off + k * width
            idx = (np.arange(width) + x0) % size
            val = 1.0 + float(rng.normal(0.0, 0.05))
            shade[y0:y1, idx] = val
            shade[y1 - 4:y1 - 1, idx] -= 0.13
            shade[y0 + 1:y0 + 3, idx] += 0.08
    grain = (fbm(size, 4, 4, rng) - 0.5) * 0.07
    col = img * (shade + grain)[..., None]
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 0.6)


def tile_crop_placeholder(size, color, rng):
    return base_field(size, color)


def tile_shingle(size, color, rng):
    img = base_field(size, color)
    row_h = size // 8
    width = size // 8
    shade = np.zeros((size, size))
    for r in range(8):
        y0, y1 = r * row_h, (r + 1) * row_h
        off = 0 if r % 2 == 0 else width // 2
        for k in range(-1, 9):
            x0 = off + k * width
            idx = (np.arange(width) + x0) % size
            val = 1.0 + float(rng.normal(0.0, 0.085))
            shade[y0:y1, idx] = val
            shade[y1 - 4:y1 - 1, idx] -= 0.20
            shade[y0 + 1:y0 + 3, idx] += 0.14
    grain = (fbm(size, 4, 4, rng) - 0.5) * 0.10
    col = img * (shade + grain)[..., None]
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.1)


def tile_wood(size, color, rng):
    img = base_field(size, color)
    grain = fbm(size, 3, 4, rng, aniso=(1, 14))
    fine = fbm(size, 12, 3, rng, aniso=(1, 22))
    streak = (grain - 0.5) * 0.34 + (fine - 0.5) * 0.18
    col = img * (1.0 + streak)[..., None]
    canvas = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(canvas)
    for _ in range(3):
        cx = int(rng.integers(0, size))
        cy = int(rng.integers(0, size))
        rr = int(rng.integers(4, 9))
        draw.ellipse([cx - rr, cy - rr * 2, cx + rr, cy + rr * 2], fill=110)
    knots = np.asarray(canvas, dtype=float) / 255.0
    col *= (1.0 - knots[..., None] * 0.22)
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 0.9)


def tile_thatch(size, color, rng):
    img = base_field(size, color)
    strokes = Image.new("L", (size, size), 0)
    sd = ImageDraw.Draw(strokes)
    for _ in range(240):
        x = float(rng.integers(0, size))
        y = float(rng.integers(0, size))
        ln = float(rng.integers(12, 44))
        ang = float(rng.uniform(-0.20, 0.20))
        x2 = x + math.sin(ang) * ln
        y2 = y + math.cos(ang) * ln
        val = int(rng.integers(70, 150))
        w = int(rng.integers(1, 3))
        for dx in (-size, 0, size):
            for dy in (-size, 0, size):
                sd.line([x + dx, y + dy, x2 + dx, y2 + dy], fill=val, width=w)
    strokes_arr = np.asarray(strokes, dtype=float) / 255.0
    col = img * (1.0 + (strokes_arr - 0.36) * 0.55)[..., None]
    band = (fbm(size, 2, 3, rng, aniso=(8, 1)) - 0.5) * 0.14
    col *= (1.0 + band)[..., None]
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.1)


def tile_plaster(size, color, rng):
    img = base_field(size, color)
    big = fbm(size, 2, 5, rng)
    mid = fbm(size, 6, 4, rng)
    stains = (big - 0.5) * 0.22 + (mid - 0.5) * 0.13
    col = img * (1.0 + stains)[..., None]
    canvas = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(canvas)
    for _ in range(70):
        x = float(rng.integers(0, size))
        y = float(rng.integers(0, size))
        rr = float(rng.uniform(0.6, 2.2))
        draw.ellipse([x - rr, y - rr, x + rr, y + rr], fill=int(rng.integers(40, 120)))
    speck = np.asarray(canvas, dtype=float) / 255.0
    col *= (1.0 - speck[..., None] * 0.18)
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.4)


def tile_glass(size, color, rng):
    img = base_field(size, color)
    yy, xx = np.mgrid[0:size, 0:size]
    diag = (xx + yy) / (2.0 * size)
    sheen = np.clip(1.0 - np.abs(diag - 0.35) * 3.2, 0.0, 1.0) * 0.22
    sheen += np.clip(1.0 - np.abs(diag - 0.62) * 5.0, 0.0, 1.0) * 0.12
    noise = (fbm(size, 5, 3, rng) - 0.5) * 0.05
    dark = img * (1.0 + noise)[..., None]
    dark += sheen[..., None] * np.array([0.55, 0.62, 0.72])
    return np.clip(dark, 0.0, 1.0)


def tile_metal(size, color, rng):
    img = base_field(size, color)
    brushed = (fbm(size, 4, 3, rng, aniso=(1, 30)) - 0.5) * 0.26
    col = img * (1.0 + brushed)[..., None]
    yy = np.arange(size).reshape(-1, 1) / size
    col *= (0.92 + 0.16 * yy)[..., None]
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 0.7)


def tile_gold(size, color, rng):
    img = base_field(size, color)
    shimmer = (fbm(size, 8, 3, rng) - 0.5) * 0.30
    col = img * (1.0 + shimmer)[..., None]
    col += np.clip(fbm(size, 16, 2, rng) - 0.72, 0.0, 1.0)[..., None] * 0.35
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 0.9)


def tile_cloth(size, color, rng):
    img = base_field(size, color)
    yy, xx = np.mgrid[0:size, 0:size]
    fold = np.sin(xx / float(size) * math.pi * 5.0) * 0.10
    fold += np.sin(xx / float(size) * math.pi * 11.0 + 1.3) * 0.05
    weave = (fbm(size, 2, 3, rng, aniso=(1, 6)) - 0.5) * 0.10
    col = img * (1.0 + fold + weave)[..., None]
    return paint_watercolor(np.clip(col, 0.0, 1.0), rng, 1.2)


PAINTERS = {
    "stone": tile_stone,
    "brick": tile_brick,
    "team_shingle": tile_team_shingle,
    "shingle": tile_shingle,
    "wood": tile_wood,
    "thatch": tile_thatch,
    "plaster": tile_plaster,
    "glass": tile_glass,
    "metal": tile_metal,
    "gold": tile_gold,
    "cloth": tile_cloth,
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="models/medieval/textures")
    ap.add_argument("--tile", type=int, default=256)
    ap.add_argument("--seed", type=int, default=20261126)
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    rng = np.random.default_rng(args.seed)
    total = 0
    for name, color, kind in TEXTURE_SPECS:
        img = PAINTERS[kind](args.tile, color, rng)
        # 手绘观感收尾：轻微提亮 + 提饱和，避免整体发灰
        gray = img.mean(axis=2, keepdims=True)
        img = gray + (img - gray) * 1.16
        img = np.clip(img * 1.08, 0.0, 1.0)
        rgba = np.concatenate([img, np.ones((args.tile, args.tile, 1))], axis=2)
        image = Image.fromarray((rgba * 255.0 + 0.5).astype(np.uint8), mode="RGBA").convert("RGB")
        path = os.path.join(args.out, name + ".jpg")
        image.save(path, quality=90)
        kb = os.path.getsize(path) // 1024
        total += kb
        print("[tex] %-12s kind=%-7s %3d KB" % (name, kind, kb))
    # 清掉旧版本或 Blender 重复导入留下的 .001/.002 副本，目录只保留规范贴图
    expected = {name + ".jpg" for name, _, _ in TEXTURE_SPECS}
    for f in os.listdir(args.out):
        if (f.endswith(".png") or f.endswith(".jpg")) and f not in expected:
            os.remove(os.path.join(args.out, f))
            print("[tex] removed stale %s" % f)
    print("[tex] wrote %d textures into %s (total %d KB)" % (len(TEXTURE_SPECS), args.out, total))


if __name__ == "__main__":
    main()
