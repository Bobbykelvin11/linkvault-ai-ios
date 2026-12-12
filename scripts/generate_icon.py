#!/usr/bin/env python3
"""Draws the LinkVault AI app icon (1024x1024, no alpha)."""
import os
from PIL import Image, ImageDraw

S = 1024
out = os.path.join(os.path.dirname(__file__), "..", "LinkVaultAI", "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png")
img = Image.new("RGB", (S, S))
px = img.load()
top, bottom = (108, 76, 246), (30, 160, 255)
for y in range(S):
    t = y / (S - 1)
    c = tuple(int(top[i] * (1 - t) + bottom[i] * t) for i in range(3))
    for x in range(S):
        px[x, y] = c
d = ImageDraw.Draw(img)
# vault ring
d.ellipse([172, 172, 852, 852], outline=(255, 255, 255), width=46)
# download arrow
d.rectangle([462, 300, 562, 560], fill=(255, 255, 255))
d.polygon([(352, 540), (672, 540), (512, 720)], fill=(255, 255, 255))
d.rectangle([352, 740, 672, 784], fill=(255, 255, 255))
# AI sparkle
cx, cy, r = 760, 250, 92
d.polygon([(cx, cy - r), (cx + 22, cy - 22), (cx + r, cy), (cx + 22, cy + 22), (cx, cy + r), (cx - 22, cy + 22), (cx - r, cy), (cx - 22, cy - 22)], fill=(255, 236, 140))
img.save(out, "PNG")
print("wrote", os.path.abspath(out))
