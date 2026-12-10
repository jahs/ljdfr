"""Pack alpha masks into one image (an atlas), for themes that draw them
as base.sprites: one file and one mapping instead of one per mask, and
no partial 4 kB page per small file.

    from atlaspack import pack, save_atlas
    w, h, places = pack([(name, w, h), ...])      # places[name] = (x, y)
    save_atlas(path, w, h, places, {name: (mw, mh, [alpha, ...])})

Shelf packing, tallest first, at the width (from the widest mask up to
1024, in steps of 4) that gives the least area. Deterministic: the same
masks give the same atlas, so a rebuild that changes nothing rewrites
nothing (save_atlas compares pixels first).

Uses only the Python standard library (struct + zlib) so generators that
do not rasterise TrueType fonts need no third-party packages.
"""

import os
import struct
import zlib
from pathlib import Path

_PNG_SIG = b"\x89PNG\r\n\x1a\n"


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def read_png_rgba(path: Path) -> tuple[int, int, bytes]:
    """Decode a non-interlaced 8-bit PNG (G, RGB, indexed, GA, or RGBA) into
    tightly packed RGBA bytes (w * h * 4), using only the standard library."""
    data = path.read_bytes()
    if len(data) < 33 or data[:8] != _PNG_SIG:
        raise ValueError(f"{path}: not a PNG")
    pos = 8
    w = h = depth = ctype = interlace = 0
    idat = bytearray()
    plte = b""
    trns = b""
    while pos + 12 <= len(data):
        length = struct.unpack_from(">I", data, pos)[0]
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            w, h, depth, ctype, comp, filt, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or comp != 0 or filt != 0 or interlace != 0:
                raise ValueError(f"{path}: unsupported PNG format (depth={depth}, interlace={interlace})")
        elif kind == b"PLTE":
            plte = body
        elif kind == b"tRNS":
            trns = body
        elif kind == b"IDAT":
            idat.extend(body)
        elif kind == b"IEND":
            break
    if w <= 0 or h <= 0:
        raise ValueError(f"{path}: missing or empty IHDR")

    bpp_map = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
    if ctype not in bpp_map:
        raise ValueError(f"{path}: unsupported PNG colour type {ctype}")
    bpp = bpp_map[ctype]
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    if len(raw) < h * (1 + stride):
        raise ValueError(f"{path}: truncated PNG image data")

    prev = bytearray(stride)
    rows = bytearray(h * stride)
    src = 0
    for y in range(h):
        ftype = raw[src]
        src += 1
        cur = bytearray(raw[src:src + stride])
        src += stride
        if ftype == 1:
            for i in range(bpp, stride):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                cur[i] = (cur[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + _paeth(a, b, c)) & 0xFF
        elif ftype != 0:
            raise ValueError(f"{path}: unknown PNG filter {ftype}")
        rows[y * stride:(y + 1) * stride] = cur
        prev = cur

    if ctype == 6:
        return w, h, bytes(rows)
    out = bytearray(w * h * 4)
    if ctype == 2:
        for i in range(w * h):
            out[4 * i:4 * i + 3] = rows[3 * i:3 * i + 3]
            out[4 * i + 3] = 255
    elif ctype == 0:
        for i, v in enumerate(rows):
            out[4 * i:4 * i + 4] = (v, v, v, 255)
    elif ctype == 4:
        for i in range(w * h):
            v, a = rows[2 * i], rows[2 * i + 1]
            out[4 * i:4 * i + 4] = (v, v, v, a)
    elif ctype == 3:
        for i, idx in enumerate(rows):
            out[4 * i:4 * i + 3] = plte[3 * idx:3 * idx + 3]
            out[4 * i + 3] = trns[idx] if idx < len(trns) else 255
    return w, h, bytes(out)


def _png_chunk(kind: bytes, body: bytes) -> bytes:
    crc = zlib.crc32(kind)
    crc = zlib.crc32(body, crc) & 0xFFFFFFFF
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", crc)


def write_png_rgba(w: int, h: int, rgba: bytes) -> bytes:
    """Encode tightly packed 8-bit RGBA bytes (w * h * 4) as a PNG."""
    stride = w * 4
    scanlines = bytearray(h * (1 + stride))
    for y in range(h):
        dst = y * (1 + stride)
        scanlines[dst] = 0
        scanlines[dst + 1:dst + 1 + stride] = rgba[y * stride:(y + 1) * stride]
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return _PNG_SIG + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", zlib.compress(bytes(scanlines), 9)) + _png_chunk(b"IEND", b"")


def pack(sizes: list[tuple[str, int, int]]) -> tuple[int, int, dict[str, tuple[int, int]]]:
    order = sorted(sizes, key=lambda s: (-s[2], -s[1], s[0]))
    widest = max(w for _, w, _ in sizes)
    best = None
    for width in range(widest, max(1024, widest) + 1, 4):
        places, x, y, shelf = {}, 0, 0, 0
        for name, w, h in order:
            if x + w > width:
                x, y, shelf = 0, y + shelf, 0
            places[name] = (x, y)
            x, shelf = x + w, max(shelf, h)
        height = y + shelf
        if best is None or width * height < best[0] * best[1]:
            best = (width, height, places)
    return best


def save_atlas(path: Path, w: int, h: int, places: dict[str, tuple[int, int]],
               masks: dict[str, tuple[int, int, list[int]]]) -> bool:
    """Write the atlas: white, each mask (w, h, alpha row-major) as alpha at
    its place. Rewrites the file only when its pixels change (so its mtime,
    and ljdfr's cache key, survive), via temp + rename (never under a
    reader). Returns whether it wrote."""
    rgba = bytearray(b"\xff\xff\xff\x00" * (w * h))
    for name, (x, y) in places.items():
        mw, mh, a = masks[name]
        for row in range(mh):
            base = ((y + row) * w + x) * 4 + 3
            for col in range(mw):
                rgba[base + col * 4] = a[row * mw + col]
    raw = bytes(rgba)
    if path.exists():
        try:
            ow, oh, old = read_png_rgba(path)
            if (ow, oh) == (w, h) and old == raw:
                return False
        except ValueError:
            pass
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_bytes(write_png_rgba(w, h, raw))
    os.replace(tmp, path)
    return True
