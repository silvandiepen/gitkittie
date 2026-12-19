#!/usr/bin/env python3
"""Draw the Shelf icon and write AppIcon and AppIconDev (DEV ribbon, Debug builds) into Assets.xcassets.

Same family style as GitKittie Terminal: a flat colour, one white rounded card with an offset dark
shadow, a light glyph. The glyph is a shelf: a board with three books standing on it.
Needs Pillow (pip install pillow). Run from anywhere: scripts/generate-icons.py
"""
import json
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

S = 1024
BG = (217, 130, 43, 255)        # amber, distinct from Terminal's violet
CARD = (250, 250, 251, 255)
SHADOW = (38, 26, 20, 255)
GLYPH = (196, 194, 192, 255)
SCALE = 4                        # supersample for smooth edges


def art() -> Image.Image:
    big = S * SCALE
    img = Image.new("RGBA", (big, big), BG)
    d = ImageDraw.Draw(img)
    k = SCALE
    left, top, right, bottom, radius = 250 * k, 300 * k, 775 * k, 690 * k, 95 * k
    d.rounded_rectangle((left + 48 * k, top + 54 * k, right + 48 * k, bottom + 54 * k), radius, fill=SHADOW)
    d.rounded_rectangle((left, top, right, bottom), radius, fill=CARD)
    # The shelf board and three books of different heights standing on it.
    board_y = 585 * k
    d.rounded_rectangle((312 * k, board_y, 713 * k, (board_y + 36 * k)), 18 * k, fill=GLYPH)
    for x, w, h in ((345, 62, 150), (425, 62, 190), (505, 62, 120)):
        d.rounded_rectangle((x * k, board_y - h * k, (x + w) * k, board_y - 6 * k), 14 * k, fill=GLYPH)
    d.rounded_rectangle((590 * k, board_y - 170 * k, 640 * k, board_y - 6 * k), 14 * k, fill=GLYPH)
    return img.resize((S, S), Image.LANCZOS)


def ribbon(img: Image.Image) -> Image.Image:
    out = img.copy()
    layer = Image.new("RGBA", out.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    d.polygon([(348, 0), (634, 0), (S, 390), (S, 676)], fill=(18, 16, 24, 235))
    text = Image.new("RGBA", (400, 160), (0, 0, 0, 0))
    font = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 120, index=1)
    ImageDraw.Draw(text).text((200, 80), "DEV", font=font, fill="white", anchor="mm")
    text = text.rotate(-45, expand=True, resample=Image.BICUBIC)
    layer.alpha_composite(text, (int(S * 0.735) - text.width // 2, int(S * 0.265) - text.height // 2))
    out.alpha_composite(layer)
    return out


def mac(img: Image.Image) -> Image.Image:
    """The Mac icon sits in a rounded square with a margin, like the system template."""
    inner = 824
    tile = img.resize((inner, inner), Image.LANCZOS)
    mask = Image.new("L", (inner * 4, inner * 4), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, inner * 4 - 1, inner * 4 - 1), 185 * 4, fill=255)
    tile.putalpha(mask.resize((inner, inner), Image.LANCZOS))
    out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    out.alpha_composite(tile, ((S - inner) // 2, (S - inner) // 2))
    return out


def write(name: str, img: Image.Image) -> None:
    folder = Path(__file__).resolve().parent.parent / "Assets.xcassets" / f"{name}.appiconset"
    folder.mkdir(parents=True, exist_ok=True)
    img.convert("RGB").save(folder / "ios-1024.png")
    m = mac(img)
    sizes = [16, 32, 64, 128, 256, 512, 1024]
    for size in sizes:
        m.resize((size, size), Image.LANCZOS).save(folder / f"mac-{size}.png")
    images = [{"filename": "ios-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}]
    for points in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            images.append({"idiom": "mac", "size": f"{points}x{points}", "scale": f"{scale}x", "filename": f"mac-{points * scale}.png"})
    (folder / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")


base = art()
write("AppIcon", base)
write("AppIconDev", ribbon(base))
(Path(__file__).resolve().parent.parent / "Assets.xcassets" / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
print("icons written")
