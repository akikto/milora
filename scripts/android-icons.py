"""Puts the MiLora logo on the Android launcher icon and splash screen.

Run after `npx cap add android`:  python3 scripts/android-icons.py
Source image: assets/icon.png (square, at least 1024 x 1024).
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / 'android' / 'app' / 'src' / 'main' / 'res'
LOGO = Image.open(ROOT / 'assets' / 'icon.png').convert('RGBA')
BRAND_BG = (122, 14, 68)  # #7a0e44, MiLora magenta
SPLASH_BG = (255, 248, 245)  # #fff8f5, app page colour

LEGACY = {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192}


def fit(image: Image.Image, size: int) -> Image.Image:
    return image.resize((size, size), Image.LANCZOS)


def on_canvas(size: int, logo_share: float, background) -> Image.Image:
    canvas = Image.new('RGBA', (size, size), background)
    inner = fit(LOGO, round(size * logo_share))
    offset = (size - inner.width) // 2
    canvas.alpha_composite(inner, (offset, offset))
    return canvas


def write_icons() -> None:
    for density, size in LEGACY.items():
        folder = RES / f'mipmap-{density}'
        folder.mkdir(parents=True, exist_ok=True)
        # Classic icon: the logo itself (it already has rounded corners).
        fit(LOGO, size).save(folder / 'ic_launcher.png')
        fit(LOGO, size).save(folder / 'ic_launcher_round.png')
        # Adaptive icon foreground: 108dp canvas, logo kept inside the 66dp safe zone.
        fg = Image.new('RGBA', (size * 9 // 4, size * 9 // 4), (0, 0, 0, 0))
        inner = fit(LOGO, round(fg.width * 0.66))
        offset = (fg.width - inner.width) // 2
        fg.alpha_composite(inner, (offset, offset))
        fg.save(folder / 'ic_launcher_foreground.png')

    anydpi = RES / 'mipmap-anydpi-v26'
    anydpi.mkdir(parents=True, exist_ok=True)
    adaptive = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@color/milora_icon_background"/>\n'
        '    <foreground android:drawable="@mipmap/ic_launcher_foreground"/>\n'
        '</adaptive-icon>\n'
    )
    for name in ('ic_launcher.xml', 'ic_launcher_round.xml'):
        (anydpi / name).write_text(adaptive, encoding='utf-8')

    values = RES / 'values'
    values.mkdir(parents=True, exist_ok=True)
    (values / 'milora_colors.xml').write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n'
        '    <color name="milora_icon_background">#7A0E44</color>\n</resources>\n',
        encoding='utf-8',
    )


def write_splash() -> None:
    splashes = list(RES.glob('drawable*/splash.png'))
    for path in splashes:
        with Image.open(path) as old:
            width, height = old.size
        side = min(width, height)
        canvas = Image.new('RGB', (width, height), SPLASH_BG)
        inner = fit(LOGO, round(side * 0.45))
        canvas.paste(inner, ((width - inner.width) // 2, (height - inner.height) // 2), inner)
        canvas.save(path)
    print(f'Splash images replaced: {len(splashes)}')


def tint_status_bar() -> None:
    """Older Android versions draw a separate status bar; make it MiLora magenta so the light icons stay readable."""
    styles = RES / 'values' / 'styles.xml'
    if not styles.exists():
        return
    xml = styles.read_text(encoding='utf-8')
    marker = '<style name="AppTheme.NoActionBar"'
    start = xml.find(marker)
    if start == -1 or 'android:statusBarColor' in xml:
        return
    end = xml.find('</style>', start)
    item = '        <item name="android:statusBarColor">#7A0E44</item>\n    '
    styles.write_text(xml[:end] + item + xml[end:], encoding='utf-8')
    print('Status bar colour set.')


if __name__ == '__main__':
    if not RES.exists():
        raise SystemExit('android/ not found. Run `npx cap add android` first.')
    write_icons()
    write_splash()
    tint_status_bar()
    print('MiLora icons written.')
