"""Рисует иконку CMP: стакан попкорна с кнопкой Play, без плитки.

Запуск из корня репозитория: python assets/make_icon.py
Нужен Pillow (pip install pillow). Пишет assets/cmp.ico (16…256 px)
и assets/icon.png (1024 px). Ассеты MSIX собирает packaging/msix/make-assets.py,
он берёт функцию draw() отсюда, чтобы каждый размер рисовался отдельно,
а не уменьшался из большой картинки (иначе мелкие размеры мылятся).

16 px нарисован вручную по пикселям (PIXEL_16), остальные — векторно.
"""
from pathlib import Path

from PIL import Image, ImageDraw

SS = 8  # во сколько раз рисуем крупнее перед уменьшением (сглаживание)
ICO_SIZES = [16, 20, 24, 30, 32, 36, 40, 48, 60, 64, 72, 80, 96, 128, 256]


def _c(h: str):
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4)) + (255,)


CORN = _c("ffe7a3")       # попкорн
CORN_DARK = _c("f6c453")  # тень между зёрнами
RED = _c("e8453c")        # полосы стакана
WHITE = _c("ffffff")
RIM = _c("c7342d")        # ободок
PLAY = _c("ffe7a3")       # кнопка Play (цвет попкорна)

# 'Y'/'y' попкорн, 'D' ободок, 'R' красный, 'W' белый, 'P' Play, ' ' прозрачно
PIXEL_16 = [
    "                ",
    "      yYYy      ",
    "   yYYYYYYYYy   ",
    "  YYYYYYYYYYYY  ",
    "  yYYYYYYYYYYy  ",
    " DDDDDDDDDDDDDD ",
    " RWWRRRRRRRRWWR ",
    " RWWRRRRRRRRWWR ",
    "  RWRRRPRRRRWR  ",
    "  RWRRRPPRRRWR  ",
    "   RWRRPPPRWR   ",
    "   RWRRPPRRWR   ",
    "   RWRRPRRRWR   ",
    "    RWRRRRWR    ",
    "    RWRRRRWR    ",
    "                ",
]


def _pixel16() -> Image.Image:
    colors = {"Y": CORN, "y": CORN_DARK, "D": RIM, "R": RED, "W": WHITE, "P": PLAY,
              " ": (0, 0, 0, 0)}
    im = Image.new("RGBA", (16, 16))
    for y, row in enumerate(PIXEL_16):
        for x, ch in enumerate(row):
            im.putpixel((x, y), colors[ch])
    return im


def draw(size: int) -> Image.Image:
    """Иконка size×size на прозрачном фоне (RGBA)."""
    if size == 16:
        return _pixel16()
    S = size
    small = S < 32
    im = Image.new("RGBA", (S * SS, S * SS), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)

    def p(x, y):
        return (x * S * SS, y * S * SS)

    def poly(pts, col):
        d.polygon([p(*q) for q in pts], fill=col)

    def blob(x, y, r, col):
        d.ellipse((*p(x - r, y - r), *p(x + r, y + r)), fill=col)

    # попкорн шапкой; зёрна симметричны относительно x = 0.5
    if small:
        blobs = [(.30, .33, .17), (.50, .24, .19), (.70, .33, .17)]
    else:
        blobs = [(.27, .36, .13), (.43, .27, .15), (.57, .27, .15), (.73, .36, .13),
                 (.38, .40, .12), (.62, .40, .12)]
    for x, y, r in blobs:
        blob(x, y + .02, r, CORN_DARK)
    for x, y, r in blobs:
        blob(x, y, r * .86, CORN)
    # стакан: белый, две красные полосы по краям и широкая красная по центру
    top, bot = .42, .95
    poly([(.13, top), (.87, top), (.76, bot), (.24, bot)], WHITE)
    edge = .11 if small else .12
    poly([(.13, top), (.13 + edge, top), (.24 + edge * .75, bot), (.24, bot)], RED)
    poly([(.87 - edge, top), (.87, top), (.76, bot), (.76 - edge * .75, bot)], RED)
    poly([(.34, top), (.66, top), (.62, bot), (.38, bot)], RED)
    d.rounded_rectangle((*p(.10, top - .03), *p(.90, top + .04)), radius=.02 * S * SS, fill=RIM)
    # Play: центр тяжести треугольника — по центру стакана под ободком
    cx, cy = .5, (top + .04 + bot) / 2
    h = .26 if small else .20
    w = h * .88
    pts = [p(cx - w / 3, cy - h / 2), p(cx - w / 3, cy + h / 2), p(cx + 2 * w / 3, cy)]
    d.polygon(pts, fill=PLAY)
    d.line(pts + [pts[0]], fill=PLAY, width=round(h * .06 * S * SS), joint="curve")
    return im.resize((S, S), Image.LANCZOS)


def main() -> None:
    here = Path(__file__).resolve().parent
    imgs = [draw(s) for s in ICO_SIZES]
    imgs[-1].save(here / "cmp.ico", format="ICO", sizes=[(s, s) for s in ICO_SIZES],
                  append_images=imgs[:-1])
    draw(1024).save(here / "icon.png")
    print("готово: assets/cmp.ico, assets/icon.png")


if __name__ == "__main__":
    main()
