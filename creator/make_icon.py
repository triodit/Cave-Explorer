"""Draws icon.png and icon.ico: a cave mouth with a tag in it. Run once, or after changing the drawing."""
from pathlib import Path
from PIL import Image, ImageDraw

S = 1024
im = Image.new("RGBA", (S, S))
d = ImageDraw.Draw(im)
d.rounded_rectangle((32, 32, S - 32, S - 32), 200, fill=(25, 94, 92, 255))
d.polygon([(120, 850), (170, 560), (260, 380), (330, 250), (470, 180), (600, 170), (740, 260), (810, 400), (880, 580), (910, 850)], fill=(8, 16, 18, 255))
for x, w, h in [(360, 60, 170), (640, 80, 210), (740, 46, 120)]:          # stalactites
    y = 215 if x != 740 else 270
    d.polygon([(x - w // 2, y), (x + w // 2, y), (x, y + h)], fill=(25, 94, 92, 255))
d.ellipse((372, 420, 632, 680), fill=(97, 209, 199, 255))                 # the tag: a map pin
d.polygon([(392, 610), (612, 610), (502, 810)], fill=(97, 209, 199, 255))
d.ellipse((447, 495, 557, 605), fill=(8, 16, 18, 255))
here = Path(__file__).parent
im.resize((256, 256), Image.LANCZOS).save(here / "icon.png")
im.save(here / "icon.ico", sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)])
