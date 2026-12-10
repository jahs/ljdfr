#!/usr/bin/env python3
"""Make themes/omarchy-assets: the images and colours the omarchy theme uses.

Everything comes from what Omarchy installs on this machine:

  colours   an Omarchy theme's colors.toml (default: tokyo-night)
  text      JetBrainsMono Nerd Font (Omarchy's font), via fc-match
  icons     the Nerd Font glyphs Omarchy's own on-screen display shows for
            each action (shell/plugins/osd/OsdModel.js iconFor), so a key
            on the bar looks like the OSD that pressing it brings up
  menu      U+E900 from the omarchy font (the mark on Omarchy's menu)
  about     the About logo (~/.config/omarchy/branding/about.txt, else
            Omarchy's icon.txt) as text and as an image at 1 x 2 px a
            character, the proportions of the terminal cell About draws
            it in; and the colours About uses for it
  palette   the 16 ANSI colours Omarchy's terminals get from colors.toml

Output, in --out (default themes/omarchy-assets):

  masks.png   every shape as an alpha mask, packed into one image
              (tools/atlaspack.py; white, so ljdfr stores it as alpha alone):
                cap_l, cap_r   the rounded ends of a button
                <name>         an icon or label (brightness_down, f1, menu, ...)
                about          the About logo at 1 x 2 px a character
  theme.lua   the colours, and the masks as base.sprites, for theme.lua in
              themes/omarchy to import

Buttons are drawn as left cap + fill + right cap, so their width is the
layout's to choose. Nothing is coloured here: ljdfr draws a cap mask in
the face's colour on black and an icon mask in the ink on the face
(mask()), so one shape serves both states and any palette. The colours
come out within a level or so of drawing them onto the face here, as
earlier versions did.

    python3 tools/mktheme_omarchy.py [--palette PATH|NAME] [--out DIR]
"""

import argparse
import subprocess
import sys
import tomllib
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

from atlaspack import pack, save_atlas

HERE = Path(__file__).resolve().parent.parent
OMARCHY = Path("/usr/share/omarchy")

HEIGHT = 60        # the Touch Bar strip
RADIUS = 8         # button corner radius, px
SS = 4             # supersampling for the caps
ICON_PX = 34       # Nerd Font size for icons
MARK_PX = 18       # the small - / + after brightness icons
LABEL_PX = 24      # F1..F12

# The glyph Omarchy's OSD shows for each action (OsdModel.iconFor).
OSD = {
    "brightness": 0xF0379,      # "brightness" / "display"
    "keyboard": 0xF030C,        # "keyboard"
    "media-previous": 0xF04AE,
    "media-play": 0xF040A,
    "media-pause": 0xF03E4,
    "media-next": 0xF04AD,
    "volume-muted": 0xEEE8,
    "volume-medium": 0xF027,    # the OSD's icon below 66 %: one wave
    "volume-high": 0xF028,      # two waves
}
MINUS, PLUS = 0xF0374, 0xF0415  # nf-md-minus, nf-md-plus

# Omarchy's terminal colours (default/themed/alacritty.toml.tpl): ANSI 0..15
ANSI = ["background", "red", "green", "yellow", "blue", "magenta", "cyan", "foreground",
        "muted", "bright_red", "bright_green", "bright_yellow", "bright_blue", "bright_magenta",
        "bright_cyan", "bright_foreground"]

# What the About logo may hold to be drawn at 1 x 2 px a character: full,
# upper half, lower half, space (the block mode of omarchy-transcode-ascii;
# Omarchy's own logo is all full blocks).
ABOUT_CHARS = set(" \u2588\u2580\u2584")
ABOUT_MAX = (68, 30)   # the menu key: 68 px wide, 60 px = 30 rows high
OMARCHY_MARK = 0xE900

# key name -> list of (codepoint, px) drawn side by side. Brightness and
# keyboard light use one OSD icon for both directions, so a small - or +
# tells the two keys apart; volume down/up use the OSD's one- and two-wave
# speakers; play/pause shows both of the OSD's icons.
ICONS = {
    "brightness_down": [(OSD["brightness"], ICON_PX), (MINUS, MARK_PX)],
    "brightness_up": [(OSD["brightness"], ICON_PX), (PLUS, MARK_PX)],
    "kb_brightness_down": [(OSD["keyboard"], ICON_PX), (MINUS, MARK_PX)],
    "kb_brightness_up": [(OSD["keyboard"], ICON_PX), (PLUS, MARK_PX)],
    "previous": [(OSD["media-previous"], ICON_PX)],
    "play": [(OSD["media-play"], ICON_PX), (OSD["media-pause"], ICON_PX)],
    "next": [(OSD["media-next"], ICON_PX)],
    "mute": [(OSD["volume-muted"], ICON_PX)],
    "volume_down": [(OSD["volume-medium"], ICON_PX)],
    "volume_up": [(OSD["volume-high"], ICON_PX)],
}


def fc_match(pattern: str) -> str:
    out = subprocess.run(["fc-match", "-f", "%{file}", pattern], capture_output=True, text=True, check=True)
    return out.stdout.strip()


def rgb(hex_colour: str) -> tuple[int, int, int]:
    h = hex_colour.lstrip("#")
    return int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16)


def lua_hex(c: tuple[int, int, int]) -> str:
    return "0x%02x%02x%02x" % c


def caps() -> tuple[Image.Image, Image.Image]:
    """The left and right rounded ends, RADIUS px wide, as coverage."""
    w = 2 * RADIUS + 2
    big = Image.new("L", (w * SS, HEIGHT * SS), 0)
    ImageDraw.Draw(big).rounded_rectangle(
        (0, 0, w * SS - 1, HEIGHT * SS - 1), radius=RADIUS * SS, fill=255)
    small = big.reduce(SS)  # box filter: the flat middle stays exactly 255
    return small.crop((0, 0, RADIUS, HEIGHT)), small.crop((w - RADIUS, 0, w, HEIGHT))


def glyph(font_path: str, cp: int, px: int) -> Image.Image:
    """One glyph's ink, tightly cropped, as an alpha mask."""
    font = ImageFont.truetype(font_path, px)
    ch = chr(cp)
    if font.getmask(ch).getbbox() is None:
        sys.exit(f"{font_path}: no glyph U+{cp:04X}")
    canvas = Image.new("L", (px * 3, px * 3), 0)
    ImageDraw.Draw(canvas).text((px, px), ch, font=font, fill=255)
    return canvas.crop(canvas.getbbox())


def text_mask(font_path: str, text: str, px: int) -> Image.Image:
    font = ImageFont.truetype(font_path, px)
    canvas = Image.new("L", (px * len(text) * 2, px * 3), 0)
    ImageDraw.Draw(canvas).text((px, px), text, font=font, fill=255)
    return canvas.crop(canvas.getbbox())


def hcat(masks: list[Image.Image], gap: int) -> Image.Image:
    """Masks side by side, centred on each other vertically."""
    w = sum(m.width for m in masks) + gap * (len(masks) - 1)
    h = max(m.height for m in masks)
    out = Image.new("L", (w, h), 0)
    x = 0
    for m in masks:
        out.paste(m, (x, (h - m.height) // 2))
        x += m.width + gap
    return out


# Pixels each About character covers at 1 x 2 px: (top, bottom).
ABOUT_INK = {" ": (0, 0), "\u2588": (1, 1), "\u2580": (1, 0), "\u2584": (0, 1)}


def about_image(lines: list[str], cols: int) -> Image.Image:
    """The About logo at 1 x 2 px a character, as coverage."""
    img = Image.new("L", (cols, 2 * len(lines)), 0)
    for row, line in enumerate(lines):
        for col, ch in enumerate(line):
            for dy, ink in enumerate(ABOUT_INK[ch]):
                if ink:
                    img.putpixel((col, 2 * row + dy), 255)
    return img


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--palette", default="tokyo-night",
                    help="an Omarchy theme name or a colors.toml path (default tokyo-night)")
    ap.add_argument("--font", default=None, help="text and icon font (default: fc-match 'JetBrainsMono Nerd Font')")
    ap.add_argument("--mark-font", default=None, help="font with U+E900 (default: fc-match omarchy)")
    ap.add_argument("--out", default=str(HERE / "themes" / "omarchy-assets"))
    ap.add_argument("--about", default=None,
                    help="About logo text (default ~/.config/omarchy/branding/about.txt, else icon.txt)")
    args = ap.parse_args()

    palette = Path(args.palette)
    if not palette.exists():
        palette = OMARCHY / "themes" / args.palette / "colors.toml"
    colours = tomllib.loads(palette.read_text())
    font = args.font or fc_match("JetBrainsMono Nerd Font")
    mark_font = args.mark_font or fc_match("omarchy")
    if "omarchy" not in Path(mark_font).name.lower():
        sys.exit(f"the omarchy font is not installed (fc-match gave {mark_font})")

    # Up: Omarchy's selection colour with the normal text colour.
    # Pressed: the accent, with the background colour as the ink.
    face = {
        "u": (rgb(colours["selection"]), rgb(colours["foreground"])),
        "d": (rgb(colours["accent"]), rgb(colours["background"])),
    }

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    left, right = caps()
    masks = {name: hcat([glyph(font, cp, px) for cp, px in parts], gap=3) for name, parts in ICONS.items()}
    for i in range(1, 13):
        masks[f"f{i}"] = text_mask(font, f"F{i}", LABEL_PX)
    masks["menu"] = glyph(mark_font, OMARCHY_MARK, ICON_PX)
    names = list(masks)
    masks["cap_l"], masks["cap_r"] = left, right

    # The About logo, if it can be drawn on the menu key
    about_path = Path(args.about) if args.about else Path.home() / ".config/omarchy/branding/about.txt"
    if not about_path.exists():
        about_path = OMARCHY / "icon.txt"
    about_lines = about_path.read_text(encoding="utf-8").rstrip("\n").split("\n")
    about_cols = max(len(l) for l in about_lines)
    bad = sorted(set("".join(about_lines)) - ABOUT_CHARS)
    about_label = about_path.name
    if bad:
        about_note = f"not drawn: {about_label} has characters other than full/half blocks: " + \
            " ".join(f"U+{ord(c):04X}" for c in bad[:8])
        about_lines = None
    elif about_cols > ABOUT_MAX[0] or len(about_lines) > ABOUT_MAX[1]:
        about_note = f"not drawn: {about_label} is {about_cols}x{len(about_lines)}, more than {ABOUT_MAX[0]}x{ABOUT_MAX[1]}"
        about_lines = None
    else:
        about_note = f"{about_cols}x{len(about_lines)} characters, {about_cols}x{2 * len(about_lines)} px"
    print("about: " + about_note)
    if about_lines:
        masks["about"] = about_image(about_lines, about_cols)

    aw, ah, places = pack([(n, m.width, m.height) for n, m in masks.items()])
    changed = save_atlas(out / "masks.png", aw, ah, places,
                         {n: (m.width, m.height, list(m.tobytes())) for n, m in masks.items()})
    stale = [f for f in out.glob("*.png") if f.name != "masks.png"]
    for f in stale:
        f.unlink()

    palette_name = palette.parent.name if palette.name == "colors.toml" else palette.stem
    lines = [
        "-- Generated by tools/mktheme_omarchy.py. Do not edit: run it again.",
        f"-- colours: {palette_name}",
        f"-- font:    {Path(font).name}",
        f"-- mark:    {Path(mark_font).name} U+{OMARCHY_MARK:04X}",
        "-- The masks and face for themes/omarchy; not a theme by itself.",
        'local base = import("base")',
        "",
        "local M = {}",
        "",
        f"-- masks.png ({aw} x {ah}): name -> sprite (white, the shape as alpha)",
        'local atlas = asset("masks")',
        "local masks = {}",
        "local function mask(name, x, y, w, h) masks[name] = base.sprite(atlas, x, y, w, h, name) end",
        *[f'mask("{n}", {places[n][0]}, {places[n][1]}, {masks[n].width}, {masks[n].height})'
          for n in sorted(masks, key=lambda n: places[n][::-1])],
        "",
        f'M.palette = "{palette.parent.name if palette.name == "colors.toml" else palette.stem}"',
        "M.colors = {",
        f"  up = {lua_hex(face['u'][0])}, up_ink = {lua_hex(face['u'][1])},",
        f"  down = {lua_hex(face['d'][0])}, down_ink = {lua_hex(face['d'][1])},",
        "}",
        "",
        "-- caps drawn in the face's colour on black, icons in the ink on the face",
        "M.face = base.face{ masks = true,",
        "  up = { color = M.colors.up, ink = M.colors.up_ink, l = masks.cap_l, r = masks.cap_r },",
        "  down = { color = M.colors.down, ink = M.colors.down_ink, l = masks.cap_l, r = masks.cap_r },",
        "}",
        "",
        "-- name -> sprite, a button's glyph",
        "M.icons = {",
        *[f"  {n} = masks.{n}," for n in names],
        "}",
        "",
        "-- ANSI 0..15 as Omarchy's terminals have them (a tui grid's palette)",
        "M.ansi = {",
        "  [0] = " + ", ".join(lua_hex(rgb(colours[n])) for n in ANSI[:8]) + ",",
        "  " + ", ".join(lua_hex(rgb(colours[n])) for n in ANSI[8:]) + ",",
        "}",
        "",
        f"-- The About logo: {about_note}",
        "-- Drawn as fastfetch does (green), with About's sheen in bright white.",
        "M.about_colors = {",
        f"  logo = {lua_hex(rgb(colours['green']))}, glint = {lua_hex(rgb(colours['bright_foreground']))},",
        f"  pressed = {lua_hex(rgb(colours['accent']))},",
        "}",
        *(["M.about = {", *[f'  "{l}",' for l in about_lines], "}",
           "M.about_image = masks.about"] if about_lines else ["M.about = nil"]),
        "",
        "return M",
        "",
    ]
    (out / "theme.lua").write_text("\n".join(lines))
    used = sum(m.width * m.height for m in masks.values())
    print(f"{out}: {len(masks)} masks in masks.png {aw} x {ah} ({used} of {aw * ah} px used; "
          f"{'written' if changed else 'unchanged'}, {len(stale)} stale removed), palette {palette}")


if __name__ == "__main__":
    main()
