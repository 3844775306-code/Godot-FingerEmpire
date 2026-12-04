"""准备界面提案用的素材：裁出无 HUD 的战场底图，并把 3D 图标整理成带透明通道的版本。

用法： python build_assets.py
依赖： Pillow
"""
from pathlib import Path
from PIL import Image, ImageEnhance, ImageFilter

ROOT = Path(__file__).parent
ASSETS = ROOT / "assets"


def prep_icon(src: Path, dst: Path) -> None:
    """图标本身已经是 RGBA 就原样保留；万一是不带通道的白底图，才做白底抠除。"""
    im = Image.open(src).convert("RGBA")
    alpha = im.getchannel("A")
    if alpha.getextrema()[0] > 12:          # 没有真正的透明像素 → 视为白底图
        px = im.load()
        w, h = im.size
        for y in range(h):
            for x in range(w):
                r, g, b, _ = px[x, y]
                a = 255 - min(r, g, b)
                px[x, y] = (r, g, b, max(0, min(255, a)))
        im = im.filter(ImageFilter.SMOOTH)
    im.save(dst)


def battle_bg(src: Path, dst: Path) -> None:
    """裁掉旧 HUD（顶部 52px 的条与右上角小地图），调成暖调的暗场。"""
    im = Image.open(src).convert("RGB")
    im = im.crop((0, 52, 1065, 652))          # 1065x600 ≈ 16:9
    im = im.resize((1920, 1073), Image.LANCZOS)
    im = ImageEnhance.Color(im).enhance(0.86)
    im = ImageEnhance.Contrast(im).enhance(1.06)
    im = ImageEnhance.Brightness(im).enhance(0.90)
    im = im.filter(ImageFilter.GaussianBlur(0.6))
    im.save(dst, quality=90)


if __name__ == "__main__":
    for p in sorted(ASSETS.glob("*.png")):
        if p.stem.endswith("_t"):
            continue
        prep_icon(p, p.with_name(p.stem + "_t.png"))
    battle_bg(ASSETS / "battle.png", ASSETS / "battle_bg.jpg")
    print("done")
