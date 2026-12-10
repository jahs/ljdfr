#!/usr/bin/env python3
"""Make a glyph atlas: one alpha PNG of character cells, for mask().

A grid of text on the bar (themes/tui) draws each cell as a fill of its
background plus a mask of its glyph in the foreground colour. This makes
the glyphs: every character in one image, one cell each (two for wide
icons), white with the glyph's coverage as alpha, and a Lua module that
says which cell holds which character.

    python3 tools/mkatlas.py [--size PX | --cell WxH] [--sets ...]

  --font PATH      default: fc-match "JetBrainsMono Nerd Font"
  --size PX        font size; the cell is the font's advance x line height
  --cell WxH       the cell size instead; the font is sized to fit it
  --sets LIST      comma-separated, default ascii,latin1,box,blocks,braille,icons
                   (a space is always included)
                     ascii    U+0020..U+007E
                     latin1   U+00A0..U+00FF
                     box      U+2500..U+257F box drawing
                     blocks   U+2580..U+259F block elements
                     braille  U+2800..U+28FF
                     icons    the Nerd Font glyphs Omarchy's OSD uses
  --chars TEXT     more characters, as text or U+XXXX[-U+YYYY] ranges
  --braille STYLE  dots (round dots with gaps, as a terminal draws them)
                   or solid (each dot fills its part of the cell: pixel art)
  --out DIR        default themes/atlas-<font>-<W>x<H>

Block elements, braille, and box drawing lines and corners (light, heavy
and rounded) are drawn from their bit patterns, not taken from the font:
their edges fall exactly on the cell's, so they join up across cells
whatever the rounding of the cell size. Other box drawing characters
(double lines, dashes, diagonals) come from the font. Everything else
comes from the font, placed on a common baseline.

Wide characters: a glyph whose ink is wider than one cell (many Nerd
Font icons) gets two cells. The module records the width.

Output, in DIR (an importable theme module):

  atlas.png   the cells, `cols` to a row, white + alpha
  theme.lua   cell size, the image, and ranges mapping code points to
              cells: { first, last, cell, width } where the code point
              cp is at cell + (cp - first) * width
"""

import argparse
import math
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent.parent
COLS = 64      # cells per atlas row
SS = 4         # supersampling for dots and arcs

# The OSD glyphs (see mktheme_omarchy.py) and the - / + marks.
OSD_ICONS = [0xF0379, 0xF030C, 0xF04AE, 0xF040A, 0xF03E4, 0xF04AD, 0xEEE8, 0xF026, 0xF027, 0xF028,
             0xF036D, 0xF036C, 0xF07F8, 0xF0741, 0xF0709, 0xF0425, 0xF0343, 0xF075A, 0xF0374, 0xF0415]

SETS = {
    "ascii": list(range(0x20, 0x7F)),
    "latin1": list(range(0xA0, 0x100)),
    "box": list(range(0x2500, 0x2580)),
    "blocks": list(range(0x2580, 0x25A0)),
    "braille": list(range(0x2800, 0x2900)),
    "icons": OSD_ICONS,
}


def fc_match(pattern: str) -> str:
    out = subprocess.run(["fc-match", "-f", "%{file}", pattern], capture_output=True, text=True, check=True)
    return out.stdout.strip()


def parse_chars(text: str) -> list[int]:
    cps = []
    for part in text.split(","):
        m = re.fullmatch(r"\s*U\+([0-9A-Fa-f]+)(?:-U\+([0-9A-Fa-f]+))?\s*", part)
        if m:
            a = int(m.group(1), 16)
            b = int(m.group(2), 16) if m.group(2) else a
            cps.extend(range(a, b + 1))
        else:
            cps.extend(ord(c) for c in part)
    return cps


# Cell geometry ---------------------------------------------------------

def split(n: int, parts: int) -> list[int]:
    """Edges dividing n px into `parts` as evenly as possible."""
    return [round(i * n / parts) for i in range(parts + 1)]


# Block elements: rectangles in eighths / halves -------------------------

def block_rects(cp: int, w: int, h: int) -> list[tuple[int, int, int, int]] | float | None:
    """Rectangles (x0, y0, x1, y1) for a block element, or an alpha for shades.

    Every edge is one of the cell's eighths (X[k], Y[k]), so pieces that
    should meet do: the upper half ends on the row the lower half starts."""
    X, Y = split(w, 8), split(h, 8)
    hx, hy = X[4], Y[4]
    if cp == 0x2580:
        return [(0, 0, w, hy)]
    if 0x2581 <= cp <= 0x2588:
        k = cp - 0x2580
        return [(0, Y[8 - k], w, h)]
    if 0x2589 <= cp <= 0x258F:
        k = 0x2590 - cp
        return [(0, 0, X[k], h)]
    if cp == 0x2590:
        return [(hx, 0, w, h)]
    if cp in (0x2591, 0x2592, 0x2593):
        return {0x2591: 0.25, 0x2592: 0.5, 0x2593: 0.75}[cp]
    if cp == 0x2594:
        return [(0, 0, w, Y[1])]
    if cp == 0x2595:
        return [(X[7], 0, w, h)]
    quads = {"UL": (0, 0, hx, hy), "UR": (hx, 0, w, hy), "LL": (0, hy, hx, h), "LR": (hx, hy, w, h)}
    names = {0x2596: "LL", 0x2597: "LR", 0x2598: "UL", 0x2599: "UL LL LR", 0x259A: "UL LR",
             0x259B: "UL UR LL", 0x259C: "UL UR LR", 0x259D: "UR", 0x259E: "UR LL", 0x259F: "UR LL LR"}
    if cp in names:
        return [quads[q] for q in names[cp].split()]
    return None


def draw_block(cp: int, w: int, h: int) -> Image.Image | None:
    spec = block_rects(cp, w, h)
    if spec is None:
        return None
    img = Image.new("L", (w, h), 0)
    if isinstance(spec, float):
        img.paste(round(255 * spec), (0, 0, w, h))
    else:
        for r in spec:
            img.paste(255, r)
    return img


# Braille: 2 x 4 dots ---------------------------------------------------------

# bit -> (column, row), per the Unicode braille pattern numbering
BRAILLE = [(0, 0), (0, 1), (0, 2), (1, 0), (1, 1), (1, 2), (0, 3), (1, 3)]


def draw_braille(cp: int, w: int, h: int, style: str) -> Image.Image:
    bits = cp - 0x2800
    xs, ys = split(w, 2), split(h, 4)
    if style == "solid":
        img = Image.new("L", (w, h), 0)
        for bit, (c, r) in enumerate(BRAILLE):
            if bits >> bit & 1:
                img.paste(255, (xs[c], ys[r], xs[c + 1], ys[r + 1]))
        return img
    big = Image.new("L", (w * SS, h * SS), 0)
    d = ImageDraw.Draw(big)
    # round dots of one size, centred in their part of the cell
    dot = min(w / 2, h / 4) * 0.6 * SS
    for bit, (c, r) in enumerate(BRAILLE):
        if bits >> bit & 1:
            cx = (xs[c] + xs[c + 1]) / 2 * SS
            cy = (ys[r] + ys[r + 1]) / 2 * SS
            d.ellipse((cx - dot / 2, cy - dot / 2, cx + dot / 2, cy + dot / 2), fill=255)
    return big.reduce(SS)


# Box drawing: arms from the centre, by weight --------------------------------

DIRS = {"UP": ["U"], "DOWN": ["D"], "LEFT": ["L"], "RIGHT": ["R"],
        "HORIZONTAL": ["L", "R"], "VERTICAL": ["U", "D"]}
WEIGHTS = {"LIGHT": 1, "SINGLE": 1, "HEAVY": 2, "DOUBLE": 3}


def box_arms(cp: int) -> tuple[dict[str, int], bool] | None:
    """{arm: weight} and whether the corner is an arc, from the character's
    name, or None to take it from the font (dashed, diagonal). Weights:
    1 light, 2 heavy, 3 double."""
    name = unicodedata.name(chr(cp), "")
    if not name.startswith("BOX DRAWINGS "):
        return None
    words = name[len("BOX DRAWINGS "):].split()
    arc = "ARC" in words
    if arc:
        words.remove("ARC")
    arms: dict[str, int] = {}
    prefix = None
    pending: list[str] = []
    for word in words:
        if word == "AND":
            continue
        if word in WEIGHTS:
            if pending:          # "DOWN HEAVY": the weight follows
                for a in pending:
                    arms[a] = WEIGHTS[word]
                pending = []
            else:                # "HEAVY DOWN": the weight leads
                prefix = WEIGHTS[word]
        elif word in DIRS:
            if prefix is not None:
                for a in DIRS[word]:
                    arms[a] = prefix
            else:
                pending.extend(DIRS[word])
        else:
            return None          # DASH, DIAGONAL, ...
    if pending or not arms:
        return None
    return arms, arc


def draw_box(cp: int, w: int, h: int) -> Image.Image | None:
    spec = box_arms(cp)
    if spec is None:
        return None
    arms, arc = spec
    light = max(1, round(w / 9))
    if 3 in arms.values():
        return draw_double(arms, w, h, light)
    thick = {1: light, 2: max(light + 1, 2 * light)}
    img = Image.new("L", (w, h), 0)
    # each line is centred on the cell's middle column / row
    def band(n: int, t: int) -> tuple[int, int]:
        a = (n - t) // 2
        return a, a + t
    if arc:
        # a quarter circle joining the two arms' centre lines
        (a1, a2) = sorted(arms)
        t = thick[arms[a1]]
        big = Image.new("L", (w * SS, h * SS), 0)
        d = ImageDraw.Draw(big)
        vx0, vx1 = band(w, t)
        hy0, hy1 = band(h, t)
        cx, cy = (vx0 + vx1) / 2, (hy0 + hy1) / 2
        r = min(w, h) / 2
        dx = 1 if "R" in arms else -1
        dy = 1 if "D" in arms else -1
        # the circle's centre sits r into the corner the arc opens towards
        ox, oy = cx + dx * r, cy + dy * r
        d.ellipse(((ox - r - t / 2) * SS, (oy - r - t / 2) * SS, (ox + r + t / 2) * SS, (oy + r + t / 2) * SS), fill=255)
        d.ellipse(((ox - r + t / 2) * SS, (oy - r + t / 2) * SS, (ox + r - t / 2) * SS, (oy + r - t / 2) * SS), fill=0)
        small = big.reduce(SS)
        # keep only the quarter between the centre lines and the circle's
        # centre: the part of the ring that joins the two arms
        mask = Image.new("L", (w, h), 0)
        x0, x1 = (round(cx - t / 2), round(ox)) if dx > 0 else (round(ox), round(cx + t / 2))
        y0, y1 = (round(cy - t / 2), round(oy)) if dy > 0 else (round(oy), round(cy + t / 2))
        mask.paste(255, (x0, y0, x1, y1))
        img.paste(small, (0, 0), mask)
        # straight stubs to the cell edges where the arc ends short of them
        if dx > 0:
            img.paste(255, (round(ox), hy0, w, hy1))
        else:
            img.paste(255, (0, hy0, round(ox), hy1))
        if dy > 0:
            img.paste(255, (vx0, round(oy), vx1, h))
        else:
            img.paste(255, (vx0, 0, vx1, round(oy)))
        return img
    # the widest crossing arm sets how far into the middle each arm reaches
    vt = max([thick[arms[a]] for a in "UD" if a in arms] or [0])
    ht = max([thick[arms[a]] for a in "LR" if a in arms] or [0])
    for a, weight in arms.items():
        t = thick[weight]
        if a in "LR":
            y0, y1 = band(h, t)
            vx0, vx1 = band(w, vt) if vt else band(w, t)
            if a == "L":
                img.paste(255, (0, y0, vx1, y1))
            else:
                img.paste(255, (vx0, y0, w, y1))
        else:
            x0, x1 = band(w, t)
            hy0, hy1 = band(h, ht) if ht else band(h, t)
            if a == "U":
                img.paste(255, (x0, 0, x1, hy1))
            else:
                img.paste(255, (x0, hy0, x1, h))
    return img


def draw_double(arms: dict[str, int], w: int, h: int, t: int) -> Image.Image:
    """Box drawing with double lines (and single ones meeting them).

    Across the cell's middle there are three bands of t px: a double line
    is the two outer ones, a single line the middle one (the same place
    as a light line, so they join up across cells). Each stroke runs from
    its edge of the cell towards the middle and stops where it meets the
    perpendicular arms: at their near stroke on its own side (an inner
    corner, or a T), at their far stroke if they are only on the other
    side (an outer corner), and at the middle if there are none. A single
    line stops at a double line's near stroke where it crosses into a T
    (╟), and at its far stroke where they make a corner (╓)."""
    img = Image.new("L", (w, h), 0)
    a0, b0 = (w - 3 * t) // 2, (h - 3 * t) // 2
    xs = [a0, a0 + t, a0 + 2 * t, a0 + 3 * t]   # columns: left, middle, right bands
    ys = [b0, b0 + t, b0 + 2 * t, b0 + 3 * t]   # rows: top, middle, bottom bands
    for arm, weight in arms.items():
        horizontal = arm in "LR"
        lo, hi = ("U", "D") if horizontal else ("L", "R")   # the sides of this arm
        across, along = (ys, xs) if horizontal else (xs, ys)
        n = w if horizontal else h
        towards_start = arm in "RD"     # the arm runs from the middle to the far edge
        strokes = [(0, lo), (2, hi)] if weight == 3 else [(1, None)]
        for band, side in strokes:
            other = hi if side == lo else lo
            if side is None:            # a single line
                perp = [arms[a] for a in (lo, hi) if a in arms]
                if not perp:
                    reach = None
                elif len(perp) == 2:    # a T into a double line: its near stroke
                    reach = 2 if max(perp) == 3 else 1
                else:                   # a corner: round it to the far stroke
                    reach = 0 if perp[0] == 3 else 1
            elif side in arms:          # same side: stop at its near stroke
                reach = 2 if arms[side] == 3 else 1
            elif other in arms:         # other side only: round the outer corner
                reach = 0 if arms[other] == 3 else 1
            else:
                reach = None
            if towards_start:
                start = along[reach] if reach is not None else n // 2
                end = n
            else:
                start = 0
                end = along[3 - reach] if reach is not None else n // 2
            c0, c1 = across[band], across[band + 1]
            box = (start, c0, end, c1) if horizontal else (c0, start, c1, end)
            img.paste(255, box)
    return img


# Font glyphs -------------------------------------------------------------------

def font_glyph(font: ImageFont.FreeTypeFont, cp: int, w: int, h: int, baseline: int, x_off: int) -> tuple[Image.Image, int] | None:
    """The glyph in a cell of height h, on the baseline; wide glyphs get
    two cells. Returns (image, width in cells), or None if missing."""
    ch = chr(cp)
    mask = font.getmask(ch)
    # spaces and invisible format characters (soft hyphen) are blank cells
    if mask.getbbox() is None and not ch.isspace() and unicodedata.category(ch) not in ("Zs", "Cf"):
        return None
    left, _, right, _ = font.getbbox(ch, anchor="ls")
    cells = 2 if right - min(left, 0) > w * 1.25 else 1
    img = Image.new("L", (w * cells, h), 0)
    d = ImageDraw.Draw(img)
    if cells == 2:
        # centre a wide icon in its two cells
        x = (w * 2 - (right - left)) / 2 - left
    else:
        x = x_off
    d.text((x, baseline), ch, font=font, fill=255, anchor="ls")
    return img, cells


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--font")
    ap.add_argument("--size", type=int)
    ap.add_argument("--cell")
    ap.add_argument("--sets", default="ascii,latin1,box,blocks,braille,icons")
    ap.add_argument("--chars", default="")
    ap.add_argument("--braille", choices=("dots", "solid"), default="dots")
    ap.add_argument("--out")
    args = ap.parse_args()

    font_path = args.font or fc_match("JetBrainsMono Nerd Font")
    if args.size and args.cell:
        sys.exit("--size or --cell, not both")

    def metrics(size: int) -> tuple[int, int, int]:
        f = ImageFont.truetype(font_path, size)
        ascent, descent = f.getmetrics()
        return round(f.getlength("M")), ascent + descent, ascent

    if args.cell:
        m = re.fullmatch(r"(\d+)x(\d+)", args.cell)
        if not m:
            sys.exit("--cell WxH")
        w, h = int(m.group(1)), int(m.group(2))
        # the biggest size whose cell fits
        size = 1
        while True:
            cw, ch, _ = metrics(size + 1)
            if cw > w or ch > h:
                break
            size += 1
        _, fh, ascent = metrics(size)
        baseline = (h - fh) // 2 + ascent
    else:
        size = args.size or 24
        w, h, baseline = metrics(size)
    font = ImageFont.truetype(font_path, size)

    cps: list[int] = []
    for s in filter(None, args.sets.split(",")):
        if s not in SETS:
            sys.exit(f"unknown set {s}; sets: {', '.join(SETS)}")
        cps.extend(SETS[s])
    cps.extend(parse_chars(args.chars) if args.chars else [])
    cps.append(0x20)   # every atlas has a space: a grid starts out as spaces
    cps = sorted(set(cps))

    small = w < 4 or h < 8
    glyphs: list[tuple[int, Image.Image, int]] = []   # cp, image, cells
    missing = []
    for cp in cps:
        img = None
        cells = 1
        if cp == 0x20:
            img = Image.new("L", (w, h), 0)
        elif 0x2580 <= cp <= 0x259F:
            img = draw_block(cp, w, h)
        elif 0x2800 <= cp <= 0x28FF:
            if w < 2 or h < 4:
                sys.exit(f"braille needs a cell of at least 2x4 (this is {w}x{h})")
            img = draw_braille(cp, w, h, args.braille)
        elif 0x2500 <= cp <= 0x257F:
            img = draw_box(cp, w, h)
        if img is None:
            if small:
                missing.append(cp)
                continue
            got = font_glyph(font, cp, w, h, baseline, 0)
            if got is None:
                missing.append(cp)
                continue
            img, cells = got
        glyphs.append((cp, img, cells))

    # place the cells: wide glyphs never straddle the end of a row
    slots = []
    cell = 0
    for cp, img, cells in glyphs:
        if cells == 2 and cell % COLS == COLS - 1:
            cell += 1
        slots.append((cp, cell, cells))
        cell += cells
    rows = math.ceil(cell / COLS)
    atlas = Image.new("RGBA", (COLS * w, rows * h), (255, 255, 255, 0))
    white = Image.new("RGBA", (w * 2, h), (255, 255, 255, 255))
    for (cp, img, cells), (_, at, _) in zip(glyphs, slots):
        x, y = at % COLS * w, at // COLS * h
        atlas.paste(white.crop((0, 0, w * cells, h)), (x, y), img)

    # ranges: runs of consecutive code points in consecutive cells, same width
    ranges = []
    for cp, at, cells in slots:
        if ranges:
            first, last, start, width = ranges[-1]
            if cp == last + 1 and width == cells and at == start + (cp - first) * width:
                ranges[-1][1] = cp
                continue
        ranges.append([cp, cp, at, cells])

    family = Path(font_path).stem.split("-")[0].lower().replace("nerdfont", "")
    out = Path(args.out) if args.out else HERE / "themes" / f"atlas-{family}-{w}x{h}"
    out.mkdir(parents=True, exist_ok=True)
    atlas.save(out / "atlas.png", optimize=True)
    # '?' for a character the atlas lacks, else a space
    fallback = next((at for cp, at, _ in slots if cp == ord("?")),
                    next(at for cp, at, _ in slots if cp == 0x20))
    lines = [
        "-- Generated by tools/mkatlas.py. Do not edit: run it again.",
        f"-- font: {Path(font_path).name} at {size} px; braille: {args.braille}",
        "-- A glyph atlas for mask(): cell n is at column n % cols, row",
        "-- n // cols of the image, w x h px, white with the glyph as alpha.",
        "-- ranges: { first, last, cell, width }: code point cp in",
        "-- first..last is at cell + (cp - first) * width, width cells wide.",
        "return {",
        f"  w = {w}, h = {h}, cols = {COLS}, baseline = {baseline}, size = {size},",
        f'  image = asset("atlas"),',
        f"  fallback = {fallback},  -- the cell for a character not in the atlas",
        "  ranges = {",
        *[f"    {{ 0x{a:04X}, 0x{b:04X}, {c}, {wd} }}," for a, b, c, wd in ranges],
        "  },",
        "}",
        "",
    ]
    (out / "theme.lua").write_text("\n".join(lines))
    wide = sum(1 for _, _, c in slots if c == 2)
    print(f"{out}: {len(slots)} glyphs ({wide} wide) in {cell} cells of {w}x{h}, "
          f"{atlas.width}x{atlas.height} px, {len(ranges)} ranges, font {size} px")
    if missing:
        print("not in the font: " + " ".join(f"U+{cp:04X}" for cp in missing))


if __name__ == "__main__":
    main()
