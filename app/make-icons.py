#!/usr/bin/env python3
"""Muse Jailbreak — regenera los iconos desde el SVG oficial de la M de Muse.

Todo con código (cairosvg + Pillow). Sin modelos de imagen.

Genera:
  - app/Sources/MuseJailbreak/Resources/MenuBarIcon.png      (33x22, template)
  - app/Sources/MuseJailbreak/Resources/MenuBarIcon@2x.png   (66x44, template)
  - app/AppIcon.icns  (+ iconset PNGs intermedios en /tmp)
  - dist/icon-previews/menubar@2x.png , appicon-256.png

Uso: python3 make-icons.py   (desde ~/workspace/musejailbreak/app/)
"""
import io
import os
import struct
import sys

import cairosvg
from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SVG = os.path.expanduser("~/workspace/user/files/muse-menubar-icon.svg")
RES = os.path.join(HERE, "Sources", "MuseJailbreak", "Resources")

GRAY_M = (0x73, 0x73, 0x73)          # gris medio de la M del icono de app
TILE_FILL = (0xF4, 0xF4, 0xF4)       # gris muy clarito de la baldosa
TILE_BORDER = (0xD9, 0xD9, 0xD9)     # borde sutil


def render_glyph(px: int) -> Image.Image:
    """Rasteriza el SVG a un cuadrado de px y recorta al bbox del glifo."""
    raw = cairosvg.svg2png(url=SVG, output_width=px, output_height=px)
    im = Image.open(io.BytesIO(raw)).convert("RGBA")
    bbox = im.getchannel("A").getbbox()
    if not bbox:
        raise RuntimeError("el SVG no produjo ningún glifo visible")
    return im.crop(bbox)


def fit_height(im: Image.Image, target_h: int) -> Image.Image:
    w, h = im.size
    scale = target_h / h
    return im.resize((round(w * scale), target_h), Image.LANCZOS)


def tint(im: Image.Image, rgb) -> Image.Image:
    solid = Image.new("RGBA", im.size, rgb + (255,))
    solid.putalpha(im.getchannel("A"))
    return solid


def paste_center(canvas: Image.Image, im: Image.Image) -> Image.Image:
    x = (canvas.width - im.width) // 2
    y = (canvas.height - im.height) // 2
    canvas.alpha_composite(im, (x, y))
    return canvas


# ---------------------------------------------------------------- menu bar
def menubar_icons():
    glyph = render_glyph(720)  # negro, recortado
    # @2x: 66x44, glifo con pad vertical de 4px
    g2 = fit_height(glyph, 44 - 2 * 4)
    c2 = Image.new("RGBA", (66, 44), (0, 0, 0, 0))
    paste_center(c2, g2)
    # @1x: downscale del @2x para consistencia + limpieza de halo residual
    c1 = c2.resize((33, 22), Image.LANCZOS)
    a = c1.getchannel("A").point(lambda v: 0 if v < 10 else v)
    c1.putalpha(a)
    c2.save(os.path.join(RES, "MenuBarIcon@2x.png"))
    c1.save(os.path.join(RES, "MenuBarIcon.png"))
    c2.save(os.path.join(REPO, "dist", "icon-previews", "menubar@2x.png"))
    print(f"menu bar: {c1.size} {c1.mode}, {c2.size} {c2.mode}")


# ---------------------------------------------------------------- app icon
def rounded_rect_layer(size, rect, radius, fill):
    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    ImageDraw.Draw(layer).rounded_rectangle(rect, radius=radius, fill=fill)
    return layer


def app_icon_master() -> Image.Image:
    S = 1024
    tile = (96, 96, 928, 928)
    radius = 190
    base = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # sombra suave detrás de la baldosa
    shadow = rounded_rect_layer(S, tile, radius, (0, 0, 0, 70))
    shadow = shadow.filter(ImageFilter.GaussianBlur(45))
    base.alpha_composite(shadow, (0, 20))

    # baldosa gris muy clarita
    base.alpha_composite(rounded_rect_layer(S, tile, radius, TILE_FILL + (255,)))

    # bordecito sutil (2px a escala 1024 ~= hairline)
    d = ImageDraw.Draw(base)
    d.rounded_rectangle((tile[0] + 1, tile[1] + 1, tile[2] - 1, tile[3] - 1),
                       radius=radius - 1, outline=TILE_BORDER + (255,), width=2)

    # M en gris medio, centrada
    glyph = tint(render_glyph(1440), GRAY_M)
    glyph = fit_height(glyph, 430)
    paste_center(base, glyph)
    return base


def write_icns(master: Image.Image, out_path: str):
    """Empaqueta un .icns multi-tamaño a mano (PNG por entrada)."""
    # (tipo icns, tamaño px)
    entries = [("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
               ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512)]
    body = b""
    for otype, size in entries:
        im = master.resize((size, size), Image.LANCZOS)
        buf = io.BytesIO()
        im.save(buf, format="PNG")
        data = buf.getvalue()
        body += otype.encode("ascii") + struct.pack(">I", 8 + len(data)) + data
    with open(out_path, "wb") as f:
        f.write(b"icns" + struct.pack(">I", 8 + len(body)) + body)
    print(f"icns: {out_path} ({os.path.getsize(out_path)} bytes)")


def main():
    os.makedirs(os.path.join(REPO, "dist", "icon-previews"), exist_ok=True)
    menubar_icons()
    master = app_icon_master()
    master.save(os.path.join(REPO, "dist", "icon-previews", "appicon-1024.png"))
    master.resize((256, 256), Image.LANCZOS).save(
        os.path.join(REPO, "dist", "icon-previews", "appicon-256.png"))
    write_icns(master, os.path.join(HERE, "AppIcon.icns"))

    # verificación
    for p in [os.path.join(RES, "MenuBarIcon.png"),
              os.path.join(RES, "MenuBarIcon@2x.png")]:
        im = Image.open(p)
        alpha = im.getchannel("A")
        assert im.mode == "RGBA" and alpha.getbbox(), f"glifo vacío en {p}"
        print(f"OK {os.path.basename(p)}: {im.size} {im.mode}")
    ic = Image.open(os.path.join(HERE, "AppIcon.icns"))
    print(f"OK AppIcon.icns: sizes={sorted(ic.info.get('sizes', []))}")


if __name__ == "__main__":
    sys.exit(main())
