#!/usr/bin/env python3
"""Generates the KileDefract app icon: a flat, geometric 'arrow into tray'
mark on a near-black background. No gradients, no gloss."""

from PIL import Image, ImageDraw
import os

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(REPO_ROOT, "Assets.xcassets", "AppIcon.appiconset", "icon1024.png")
os.makedirs(os.path.dirname(OUT), exist_ok=True)

S = 1024
BG = (12, 12, 16, 255)
FG = (245, 245, 248, 255)
STROKE = 56

img = Image.new("RGBA", (S, S), BG)
d = ImageDraw.Draw(img)

# Tray: an open rounded rectangle at the bottom of the glyph.
tray_left, tray_top, tray_right, tray_bottom = 272, 640, 752, 792
d.rounded_rectangle(
    [tray_left, tray_top, tray_right, tray_bottom],
    radius=48,
    outline=FG,
    width=STROKE,
)
# Open the tray at the top by painting over the top edge segments.
overpaint = (STROKE // 2 + 4)
gap_left = tray_left + 168
gap_right = tray_right - 168
d.rectangle(
    [gap_left, tray_top - overpaint, gap_right, tray_top + overpaint],
    fill=BG,
)
# Round the two exposed top corners of the tray opening.
d.line(
    [(tray_left + STROKE // 2, tray_top - overpaint - 1), (gap_left + 2, tray_top - overpaint - 1)],
    fill=BG,
    width=overpaint * 2,
)
d.line(
    [(gap_right - 2, tray_top - overpaint - 1), (tray_right - STROKE // 2, tray_top - overpaint - 1)],
    fill=BG,
    width=overpaint * 2,
)

# Arrow pointing into the tray.
ax = S // 2
arrow_top = 300
arrow_bottom = 560
d.line([(ax, arrow_top), (ax, arrow_bottom)], fill=FG, width=STROKE)
head_span = 108
head_top = 428
# Left head stroke
d.line([(ax - head_span, head_top), (ax, arrow_bottom)], fill=FG, width=STROKE)
# Right head stroke
d.line([(ax, arrow_bottom), (ax + head_span, head_top)], fill=FG, width=STROKE)

# Soften stroke ends with round caps drawn as filled circles.
cap = STROKE // 2
for (cx, cy) in [
    (tray_left + cap, tray_top - overpaint - 1),
    (tray_right - cap, tray_top - overpaint - 1),
    (tray_left + cap, tray_bottom - cap),
    (tray_right - cap, tray_bottom - cap),
    (ax, arrow_top + cap),
]:
    d.ellipse([cx - cap, cy - cap, cx + cap, cy + cap], fill=FG)
# Re-open the tray top after cap painting.
d.rectangle([gap_left, tray_top - overpaint, gap_right, tray_top + overpaint], fill=BG)

img = img.convert("RGB")
img.save(OUT, "PNG")
print("icon written:", OUT, img.size)
