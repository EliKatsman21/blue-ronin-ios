#!/usr/bin/env python3
"""The App Store icon (1024x1024 PNG, no alpha): the app icon's sun, road and night sky, drawn as vectors with the
same geometry as the main repo's media/brand/build.py, so it stays sharp at 1024. iOS rounds the corners itself, so the
sky fills the whole square. Needs rsvg-convert and Pillow.
Also writes the launch screen image (Splash.imageset, 2732x2732, the mark small on the night sky; the template's
Capacitor logo must never show). Usage: python3 scripts/make_icon.py   (from ios/)"""
import os, subprocess, tempfile
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
ASSETS = os.path.join(HERE, "..", "native", "App", "App", "Assets.xcassets")
OUT = os.path.join(ASSETS, "AppIcon.appiconset", "AppIcon-512@2x.png")
SPLASH = [os.path.join(ASSETS, "Splash.imageset", n) for n in ("splash-2732x2732.png", "splash-2732x2732-1.png", "splash-2732x2732-2.png")]
ROAD = "M58 331 C95 345 108 382 142 380 C188 377 238 262 300 262 C352 262 396 346 452 362"
def svg(scale, glow=True): return f"""<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512"><defs>
<linearGradient id="sky" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#0A111E"/><stop offset=".45" stop-color="#0A111E"/><stop offset="1" stop-color="#2E2321"/></linearGradient>
<radialGradient id="glow" cx=".5" cy="1.12" r=".72"><stop offset="0" stop-color="#7A4A28" stop-opacity=".95"/><stop offset=".55" stop-color="#5A3A26" stop-opacity=".5"/><stop offset="1" stop-color="#2E2321" stop-opacity="0"/></radialGradient>
</defs>{'<rect width="512" height="512" fill="url(#sky)"/><rect width="512" height="512" fill="url(#glow)"/>' if glow else '<rect width="512" height="512" fill="#0A111E"/>'}
<g transform="translate(256 262) scale({scale}) translate(-256 -256)">
<circle cx="317" cy="184" r="66" fill="#FFA24A"/>
<path d="{ROAD}" fill="none" stroke="#0A111E" stroke-width="56"/>
<path d="{ROAD}" fill="none" stroke="#5C8DFF" stroke-width="38"/></g></svg>"""

def render(svgtext, px, outs):
    with tempfile.TemporaryDirectory() as d:
        src, png = os.path.join(d, "a.svg"), os.path.join(d, "a.png")
        open(src, "w").write(svgtext)
        subprocess.run(["rsvg-convert", "-w", str(px), "-h", str(px), src, "-o", png], check=True)
        im = Image.open(png).convert("RGB")  # App Store: no alpha channel
        for o in outs: im.save(o, "PNG", optimize=True); print(o)

render(svg(0.9), 1024, [OUT])
render(svg(0.34, glow=False), 2732, SPLASH)
