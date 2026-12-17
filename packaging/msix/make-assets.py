"""Генерирует PNG-иконки для MSIX-пакета из assets/icon.png.

Запуск из корня репозитория: python packaging/msix/make-assets.py
Нужен Pillow (pip install pillow). Результат лежит в git, на Windows-машине
для сборки пакета Python не нужен — перезапускайте скрипт только при смене иконки.
"""
from pathlib import Path
from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "assets" / "icon.png"
OUT = Path(__file__).resolve().parent / "Assets"
BG = (0, 0, 0, 255)  # фон иконки чёрный — плитки заливаем тем же цветом

SCALES = [100, 125, 150, 200, 400]
# имя -> (ширина, высота, доля высоты под иконку)
TILES = {
    "Square44x44Logo": (44, 44, 1.0),
    "Square71x71Logo": (71, 71, 0.9),
    "Square150x150Logo": (150, 150, 0.8),
    "Wide310x150Logo": (310, 150, 0.8),
    "Square310x310Logo": (310, 310, 0.8),
    "StoreLogo": (50, 50, 1.0),
}
TARGET_SIZES = [16, 20, 24, 30, 32, 36, 40, 48, 60, 64, 72, 80, 96, 256]


def render(src: Image.Image, w: int, h: int, frac: float) -> Image.Image:
    canvas = Image.new("RGBA", (w, h), BG)
    side = max(1, round(min(w, h) * frac))
    icon = src.resize((side, side), Image.LANCZOS)
    canvas.alpha_composite(icon, ((w - side) // 2, (h - side) // 2))
    return canvas


def main() -> None:
    src = Image.open(SRC).convert("RGBA")
    OUT.mkdir(exist_ok=True)
    for old in OUT.glob("*.png"):
        old.unlink()
    for name, (w, h, frac) in TILES.items():
        for s in SCALES:
            pw, ph = round(w * s / 100), round(h * s / 100)
            render(src, pw, ph, frac).save(OUT / f"{name}.scale-{s}.png")
    # Иконки панели задач / меню Пуск / проводника (targetsize, в т.ч. без «подложки»).
    for t in TARGET_SIZES:
        img = render(src, t, t, 1.0)
        img.save(OUT / f"Square44x44Logo.targetsize-{t}.png")
        img.save(OUT / f"Square44x44Logo.targetsize-{t}_altform-unplated.png")
        img.save(OUT / f"Square44x44Logo.targetsize-{t}_altform-lightunplated.png")
    print(f"готово: {len(list(OUT.glob('*.png')))} файлов в {OUT}")


if __name__ == "__main__":
    main()
