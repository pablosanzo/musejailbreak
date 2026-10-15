#!/usr/bin/env python3
"""Generate PNG mockups of the 4 onboarding screens."""
from PIL import Image, ImageDraw, ImageFont
import os

W, H = 480, 420
BG = (245, 245, 247)
FG = (29, 29, 31)
GRAY = (110, 110, 115)
BLUE = (0, 122, 255)
DOT_ON = (0, 122, 255)
DOT_OFF = (209, 209, 214)
GREEN = (52, 199, 89)

def font(size, bold=False):
    # Try system fonts, fall back to default
    for p in [
        "/usr/share/fonts/truetype/dejavu/DejaVuSans%s.ttf" % ("-Bold" if bold else ""),
        "/usr/share/fonts/TTF/DejaVuSans%s.ttf" % ("-Bold" if bold else ""),
    ]:
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

def wrapped(draw, text, fnt, max_w):
    words, lines, cur = text.split(), [], ""
    for w in words:
        t = (cur + " " + w).strip()
        if draw.textlength(t, font=fnt) <= max_w:
            cur = t
        else:
            lines.append(cur); cur = w
    if cur: lines.append(cur)
    return lines

def draw_screen(step_idx, title, title_size, body_items, buttons):
    img = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(img)
    # dots
    cx = W // 2
    for i in range(4):
        x = cx + (i - 1.5) * 22
        d.ellipse([x-5, 40, x+5, 50], fill=DOT_ON if i <= step_idx else DOT_OFF)
    y = 75
    # title
    ft = font(title_size, bold=True)
    for line in wrapped(d, title, ft, W - 90):
        tw = d.textlength(line, font=ft)
        d.text(((W-tw)/2, y), line, fill=FG, font=ft)
        y += title_size + 8
    y += 6
    # body
    for kind, text, size, color, bold in body_items:
        f = font(size, bold=bold)
        for line in wrapped(d, text, f, W - 90):
            tw = d.textlength(line, font=f)
            d.text(((W-tw)/2, y), line, fill=color, font=f)
            y += size + 7
        y += 8
    # buttons at bottom
    by = H - 70
    if len(buttons) == 1:
        label, primary, enabled = buttons[0]
        f = font(15, bold=True)
        tw = d.textlength(label, font=f) + 48
        bx = (W - tw) / 2
        col = BLUE if (primary and enabled) else (DOT_OFF if primary else BG)
        tcol = (255,255,255) if (primary and enabled) else (BLUE if not primary else (255,255,255))
        d.rounded_rectangle([bx, by, bx+tw, by+40], radius=8, fill=col)
        lw = d.textlength(label, font=f)
        d.text((bx+(tw-lw)/2, by+10), label, fill=tcol, font=f)
    else:
        f = font(15)
        # left (plain)
        label, primary, enabled = buttons[0]
        d.text((40, by+10), label, fill=BLUE, font=f)
        # right (primary)
        label, primary, enabled = buttons[1]
        fb = font(15, bold=True)
        tw = d.textlength(label, font=fb) + 48
        col = BLUE if enabled else DOT_OFF
        d.rounded_rectangle([W-40-tw, by, W-40, by+40], radius=8, fill=col)
        lw = d.textlength(label, font=fb)
        d.text((W-40-tw+(tw-lw)/2, by+10), label, fill=(255,255,255), font=fb)
    return img

out = "/home/hatch/workspace/musejailbreak/mockups"
os.makedirs(out, exist_ok=True)

# 1 - Welcome
img = draw_screen(0, "Muse Jailbreak", 30, [
    (None, "Muse will drive your Chrome like it's you: seeing the screen and making real clicks.", 14, GRAY, False),
    (None, "It needs two things, and I only ask once:", 14, GRAY, False),
    (None, "\u25c9 Accessibility permission (for real clicks)", 14, FG, False),
    (None, "\u25c9 A dedicated Chrome for Muse (log in once)", 14, FG, False),
], [("Get started", True, True)])
img.save(f"{out}/01-welcome.png")

# 2 - Accessibility
img = draw_screen(1, "Accessibility Permission", 22, [
    (None, "Muse's clicks are real system clicks, made at the OS level on your Mac. macOS requires this permission for that.", 14, GRAY, False),
    (None, "Enable Muse Jailbreak in the list and come back here.", 12, GRAY, False),
], [("Back", False, True), ("Continue", True, False)])
# overlay the primary button in the middle for the "open settings" state
d = ImageDraw.Draw(img)
f = font(15, bold=True)
label = "Open Accessibility Settings"
tw = d.textlength(label, font=f) + 48
bx = (W - tw) / 2
d.rounded_rectangle([bx, 215, bx+tw, 255], radius=8, fill=BLUE)
lw = d.textlength(label, font=f)
d.text((bx+(tw-lw)/2, 225), label, fill=(255,255,255), font=f)
img.save(f"{out}/02-accessibility.png")

# 3 - Chrome
img = draw_screen(2, "A Chrome just for Muse", 22, [
    (None, "When you turn on the bridge, a dedicated Chrome window will open for Muse, separate from yours.", 14, GRAY, False),
    (None, "While Muse works, it will bring its Chrome to the front automatically. You can keep using your Mac normally; if you need the screen, minimize its window and it will recover on its own.", 13, GRAY, False),
    (None, "Log in to your usual sites in that window. You only need to do it once: sessions are saved.", 14, FG, True),
], [("Back", False, True), ("Continue", True, True)])
img.save(f"{out}/03-chrome.png")

# 4 - Done
img = draw_screen(3, "All set", 30, [
    (None, "\u2713", 55, GREEN, True),
    (None, "Turn on the bridge from the menu bar icon and share the connection details with Muse.", 14, GRAY, False),
], [("Start using", True, True)])
img.save(f"{out}/04-done.png")

print("done", out)
