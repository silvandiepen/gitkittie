#!/usr/bin/env python3
"""Draws the pictures the snapshot fixtures use (real PNG files, checked in next to this script).
Run again only to change them: python3 make-images.py"""
from PIL import Image, ImageDraw, ImageFont
import os

HERE = os.path.dirname(os.path.abspath(__file__))

def font(size, bold=False):
    for path in ("/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/SFNS.ttf"):
        try:
            return ImageFont.truetype(path, size, index=1 if bold else 0)
        except Exception:
            continue
    return ImageFont.load_default()

def desktop(name, accent, headline, button, extra=False):
    w, h = 1280, 800
    im = Image.new("RGB", (w, h), (246, 247, 250))
    d = ImageDraw.Draw(im)
    d.rectangle([0, 0, w, 44], fill=(228, 230, 236))
    for i, c in enumerate([(255, 95, 86), (255, 189, 46), (39, 201, 63)]):
        d.ellipse([16 + i * 24, 14, 30 + i * 24, 28], fill=c)
    d.rectangle([0, 44, 260, h], fill=(236, 238, 244))
    for i, label in enumerate(["Home", "Boards", "Reviews", "Settings", "Help"]):
        y = 80 + i * 52
        if i == 2:
            d.rounded_rectangle([14, y - 8, 246, y + 34], 10, fill=accent)
        d.text((34, y), label, font=font(22), fill=(255, 255, 255) if i == 2 else (60, 64, 80))
    d.text((320, 100), headline, font=font(54, True), fill=(24, 26, 36))
    d.text((320, 180), "Pick a board to start, or create a new one.", font=font(26), fill=(100, 104, 120))
    for i in range(3):
        x = 320 + i * 300
        d.rounded_rectangle([x, 260, x + 270, 470], 18, fill=(255, 255, 255), outline=(214, 217, 226), width=2)
        d.rectangle([x + 20, 282, x + 120, 296], fill=(200, 204, 216))
        d.rectangle([x + 20, 316, x + 230, 328], fill=(226, 228, 236))
        d.rectangle([x + 20, 344, x + 190, 356], fill=(226, 228, 236))
    d.rounded_rectangle([320, 530, 320 + (330 if extra else 260), 600], 16, fill=accent)
    d.text((350, 548), button, font=font(30, True), fill=(255, 255, 255))
    if extra:
        d.ellipse([1040, 540, 1200, 700], outline=(235, 87, 87), width=6)
    d.text((24, h - 40), name, font=font(20), fill=(140, 144, 160))
    im.save(os.path.join(HERE, name + ".png"))

def phone(name, accent, headline, button):
    w, h = 780, 1688
    im = Image.new("RGB", (w, h), (250, 250, 252))
    d = ImageDraw.Draw(im)
    d.rectangle([0, 0, w, 120], fill=(238, 239, 245))
    d.text((40, 60), "9:41", font=font(34, True), fill=(30, 32, 44))
    d.text((40, 190), headline, font=font(66, True), fill=(24, 26, 36))
    for i in range(4):
        y = 360 + i * 240
        d.rounded_rectangle([40, y, w - 40, y + 200], 28, fill=(255, 255, 255), outline=(216, 219, 228), width=3)
        d.ellipse([70, y + 50, 170, y + 150], fill=accent)
        d.rectangle([200, y + 62, 520, y + 86], fill=(200, 204, 216))
        d.rectangle([200, y + 112, 440, y + 130], fill=(228, 230, 238))
    d.rounded_rectangle([40, h - 260, w - 40, h - 150], 36, fill=accent)
    d.text((w // 2 - 130, h - 232), button, font=font(46, True), fill=(255, 255, 255))
    im.save(os.path.join(HERE, name + ".png"))

BLUE, GREEN, ORANGE = (52, 120, 246), (46, 160, 90), (240, 140, 40)
desktop("hero-v1", BLUE, "Welcome to Pets", "Get started")
desktop("hero", BLUE, "Welcome to Pets", "Get started")
desktop("badge-v1", BLUE, "Your pets, together", "Download")
desktop("badge", GREEN, "Your pets, together", "Download the app", extra=True)
desktop("settings-panel-v1", BLUE, "Settings", "Save")
desktop("settings-panel", ORANGE, "Settings", "Save changes", extra=True)
phone("welcome-screen-v1", BLUE, "Welcome", "Continue")
phone("welcome-screen", GREEN, "Welcome back", "Continue")
phone("phone-home", ORANGE, "Your pets", "Add a pet")
