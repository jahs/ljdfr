#!/usr/bin/env python3
"""Build ljdfr's "apple" theme from Apple's signed bridgeOS restore (.ipsw).

Input: either a downloaded bridgeOS .ipsw (--ipsw FILE, or fetched directly
from Apple's official bridgeOS catalog with --download) or an already-unpacked
DFR directory containing keyboard.plist and assets/*.png (--dfr DIR).
Output: themes/apple/theme.lua and themes/apple/masks.png.

Apple ships each key as two whole images (up and down), 144-154 x 60 px.
Every one of them is a flat grey face with 12 px rounded caps, anti-aliased
against black, and white ink in the middle. So the theme draws each key as a
base.button instead: two cap masks drawn in the face's colour, a fill, and a
glyph mask drawn in white on the face colour, all alpha masks that one state
or several share, packed into one image (masks.png, white with the masks as
alpha: ljdfr stores it as alpha alone) and addressed as base.sprites. The
masks are solved under ljdfr's exact arithmetic (png.lua flattens a pixel to
floor(c * a / 255); strip:mask draws floor((bg * (255 - a) + fg * a) / 255 + 0.5)),
and every key is re-rendered here in both states and compared with Apple's
pixels: the output must be identical, or nothing is written.

The output is derived from Apple's firmware and is not redistributable.
Unpacking a .ipsw requires 7-Zip >= 22 (7zz or 7z, for UDIF/LZFSE + APFS)
or macOS hdiutil; no Python third-party packages are required.

    python3 tools/mktheme_apple.py --download [--ipsw CACHE.ipsw] [--out DIR]
    python3 tools/mktheme_apple.py --ipsw iBridge2_Restore.ipsw [--out DIR]
    python3 tools/mktheme_apple.py --dfr DIR [--out DIR]
"""

import argparse
import hashlib
import math
import plistlib
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from collections import Counter
from pathlib import Path

from atlaspack import pack, read_png_rgba, save_atlas

HERE = Path(__file__).resolve().parent.parent
CATALOG_URL = "https://mesu.apple.com/assets/bridgeos/com_apple_bridgeOSIPSW/com_apple_bridgeOSIPSW.xml"

# Layout group 1: 2008 px Touch Bar with physical Escape (e.g. MacBookPro16,1).
GROUP = 1
# plist layout index -> theme layer name. Fn released shows the media
# row, Fn held shows F1-F12.
LAYERS = {2: "media", 1: "fkeys"}
DEFAULT, FN = "media", "fkeys"
HEIGHT = 60

# The plist sends F-key HID usages (58-69) on both rows and macOS remaps
# them. Linux needs the semantic key, so map by asset name.
KEYS = {
    "brightness_down": "KEY_BRIGHTNESSDOWN",
    "brightness_up": "KEY_BRIGHTNESSUP",
    "kb_brightness_down": "KEY_KBDILLUMDOWN",
    "kb_brightness_up": "KEY_KBDILLUMUP",
    "previous": "KEY_PREVIOUSSONG",
    "play": "KEY_PLAYPAUSE",
    "next": "KEY_NEXTSONG",
    "mute": "KEY_MUTE",
    "volume_down": "KEY_VOLUMEDOWN",
    "volume_up": "KEY_VOLUMEUP",
    "esc": "KEY_ESC",
    **{f"f{n}": f"KEY_F{n}" for n in range(1, 13)},
}


# Apple's key images as ljdfr draws them: FNV-1a 64 over the flattened
# pixels (0xRRGGBB, row by row), the hash test/golden.lua uses. They pin
# the bridgeOS assets this generator was verified against: a download
# that differs fails here, and the generated theme carries them so the
# tests can check every key ljdfr draws, up and down, against Apple's.
EXPECTED = {
    "brightness_down_d": "0f2e251499fe984a",
    "brightness_down_u": "14ae66194f4ccef2",
    "brightness_up_d": "c9e165576c5aa4b2",
    "brightness_up_u": "cf2da3f04715b9de",
    "f10_d": "a06eaa352ab5aab5",
    "f10_u": "d64f55f372ac8f15",
    "f11_d": "bdd2de9815a8b9f2",
    "f11_u": "5d56cb7d15343b6c",
    "f12_d": "4d06c22bdaa36fcc",
    "f12_u": "c972ed204028765c",
    "f1_d": "08c4aa4f728e6e39",
    "f1_u": "931920c47550e7aa",
    "f2_d": "98aeb0851ebe3189",
    "f2_u": "9b848cc4c2d0f1aa",
    "f3_d": "0af6c206fe066393",
    "f3_u": "47c36e39529a9a8b",
    "f4_d": "9ffca096a44a4f37",
    "f4_u": "0756ce6f4ce9dd34",
    "f5_d": "7f09646fdd7a10bb",
    "f5_u": "9abbb368bd6d5422",
    "f6_d": "0b319a8d711d140d",
    "f6_u": "57eaf9806f30f943",
    "f7_d": "47388d77a4672533",
    "f7_u": "a60348dd8cd4cf0d",
    "f8_d": "73c57c07e1e4ba4e",
    "f8_u": "06180b76473bc758",
    "f9_d": "b5ef68e20df71f0d",
    "f9_u": "6f4845235ff700ea",
    "kb_brightness_down_d": "539b598577b3b65c",
    "kb_brightness_down_u": "2a0eea875331914e",
    "kb_brightness_up_d": "8538ca45404253fb",
    "kb_brightness_up_u": "71257e234d838c4d",
    "mute_d": "ce6b15837305aee8",
    "mute_u": "ba56453121448455",
    "next_d": "f091b3f9ad6271e2",
    "next_u": "285c0796521c4772",
    "play_d": "4f4e6cce52f85afe",
    "play_u": "c58dcdd408801b46",
    "previous_d": "55d89c9cd185e4e2",
    "previous_u": "6d7795491d945aa2",
    "volume_down_d": "28264205b84691b9",
    "volume_down_u": "d15628e46f004d87",
    "volume_up_d": "b0b079debfaba4c1",
    "volume_up_u": "ef7514e86d9aece1",
}


# BridgeOS IPSW catalog, download, and unpack --------------------------------

def parse_catalog(xml_bytes: bytes) -> tuple[str, str, str, str]:
    """Return (url, sha1, build, version) for the universal iBridge2 restore."""
    pl = plistlib.loads(xml_bytes)
    by_ver = pl.get("MobileDeviceSoftwareVersionsByVersion", {})
    found: list[tuple[str, str, str, str]] = []
    for bucket in by_ver.values():
        devs = bucket.get("MobileDeviceSoftwareVersions", {})
        # Prefer iBridge2,14 (16-inch T2 MacBook Pro), else any iBridge2 device.
        order = sorted(devs.keys(), key=lambda d: (d != "iBridge2,14", not d.startswith("iBridge2,"), d))
        for dev in order:
            if not dev.startswith("iBridge2,"):
                continue
            entries = devs[dev]
            # Prefer Unknown -> Universal -> Restore when present.
            univ = entries.get("Unknown", {}).get("Universal", {}).get("Restore")
            if isinstance(univ, dict) and univ.get("FirmwareURL"):
                return (
                    univ["FirmwareURL"],
                    univ.get("FirmwareSHA1", ""),
                    univ.get("BuildVersion", ""),
                    univ.get("ProductVersion", ""),
                )
            for item in entries.values():
                if not isinstance(item, dict):
                    continue
                restore = item.get("Restore")
                if isinstance(restore, dict) and restore.get("FirmwareURL"):
                    found.append((
                        restore["FirmwareURL"],
                        restore.get("FirmwareSHA1", ""),
                        restore.get("BuildVersion", ""),
                        restore.get("ProductVersion", ""),
                    ))
    if not found:
        raise SystemExit("bridgeOS catalog contained no iBridge2 FirmwareURL")
    found.sort(key=lambda r: (r[3], r[2]), reverse=True)
    return found[0]


def sha1_file(path: Path) -> str:
    h = hashlib.sha1()
    with path.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def download_ipsw(dest: Path) -> Path:
    """Fetch the current signed bridgeOS IPSW from Apple's catalog into dest."""
    print(f"fetching catalog {CATALOG_URL} ...", file=sys.stderr)
    with urllib.request.urlopen(CATALOG_URL, timeout=30) as resp:
        xml_bytes = resp.read()
    url, expected_sha1, build, version = parse_catalog(xml_bytes)
    if dest.exists() and expected_sha1:
        print(f"checking existing {dest} ...", file=sys.stderr)
        if sha1_file(dest).lower() == expected_sha1.lower():
            print(f"reusing verified {dest} (bridgeOS {version} {build})", file=sys.stderr)
            return dest
    print(f"downloading bridgeOS {version} ({build}) from {url} ...", file=sys.stderr)
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.part")
    h = hashlib.sha1()
    with urllib.request.urlopen(url, timeout=60) as resp, tmp.open("wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        done = 0
        last_pct = -1
        while chunk := resp.read(1 << 20):
            out.write(chunk)
            h.update(chunk)
            done += len(chunk)
            if total > 0:
                pct = done * 100 // total
                if pct >= last_pct + 5:
                    print(f"  {done // (1 << 20)} / {total // (1 << 20)} MiB ({pct}%)", file=sys.stderr)
                    last_pct = pct
    got_sha1 = h.hexdigest()
    if expected_sha1 and got_sha1.lower() != expected_sha1.lower():
        tmp.unlink(missing_ok=True)
        raise SystemExit(f"download SHA-1 mismatch: got {got_sha1}, expected {expected_sha1}")
    tmp.replace(dest)
    print(f"saved {dest} (SHA-1 {got_sha1})", file=sys.stderr)
    return dest


def find_os_dmg_in_ipsw(zf: zipfile.ZipFile) -> str:
    """Locate the OS rootfs .dmg inside a bridgeOS IPSW via BuildManifest.plist."""
    if "BuildManifest.plist" in zf.namelist():
        bm = plistlib.loads(zf.read("BuildManifest.plist"))
        paths = sorted({
            bi["Manifest"]["OS"]["Info"]["Path"]
            for bi in bm.get("BuildIdentities", [])
            if "OS" in bi.get("Manifest", {}) and "Info" in bi["Manifest"]["OS"]
            and "Path" in bi["Manifest"]["OS"]["Info"]
        })
        for p in paths:
            if p in zf.namelist():
                return p
    dmgs = [i for i in zf.infolist() if i.filename.endswith(".dmg")]
    if not dmgs:
        raise SystemExit("IPSW contains no .dmg files")
    return max(dmgs, key=lambda i: i.file_size).filename


def _list_7z_paths(sevenzip: str, archive: Path) -> list[str]:
    proc = subprocess.run([sevenzip, "l", "-slt", str(archive)], capture_output=True, text=True)
    if proc.returncode != 0:
        return []
    paths = []
    for line in proc.stdout.splitlines():
        if line.startswith("Path = "):
            paths.append(line[7:].strip())
    # First Path = entry in -slt output is the archive itself.
    return paths[1:] if paths else []


def _copy_dfr_tree(found_plist: Path, dst: Path) -> Path:
    src_assets = found_plist.parent / "assets"
    if not src_assets.is_dir():
        raise SystemExit(f"found {found_plist} but no sibling assets/ directory")
    dst_assets = dst / "assets"
    dst_assets.mkdir(parents=True, exist_ok=True)
    shutil.copy2(found_plist, dst / "keyboard.plist")
    for png in src_assets.glob("*.png"):
        shutil.copy2(png, dst_assets / png.name)
    return dst


def _require_dmg_tool() -> tuple[str, str]:
    """Return ('hdiutil', path) on macOS or ('7z', path) for 7-Zip >= 22."""
    hdiutil = shutil.which("hdiutil")
    if hdiutil:
        return "hdiutil", hdiutil
    sevenzip = shutil.which("7zz") or shutil.which("7z")
    if sevenzip:
        return "7z", sevenzip
    raise SystemExit(
        "unpacking a bridgeOS .ipsw requires 7-Zip >= 22 (7zz or 7z; "
        "e.g. `pacman -S 7zip`, `apt install 7zip`, or `brew install sevenzip`) "
        "or macOS hdiutil"
    )


def unpack_dmg_dfr(dmg_path: Path, out_dfr: Path, work_dir: Path) -> Path:
    """Extract System/Library/DFR/{keyboard.plist,assets/*.png} from an OS .dmg."""
    kind, tool = _require_dmg_tool()
    if kind == "hdiutil":
        mnt = work_dir / "mnt"
        mnt.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [tool, "attach", "-nobrowse", "-readonly", "-mountpoint", str(mnt), str(dmg_path)],
            check=True, stdout=subprocess.DEVNULL,
        )
        try:
            pl = mnt / "System" / "Library" / "DFR" / "keyboard.plist"
            if not pl.exists():
                matches = list(mnt.rglob("System/Library/DFR/keyboard.plist"))
                if not matches:
                    raise SystemExit(f"{dmg_path.name}: System/Library/DFR/keyboard.plist not found")
                pl = matches[0]
            return _copy_dfr_tree(pl, out_dfr)
        finally:
            subprocess.run([tool, "detach", str(mnt)], check=False, stdout=subprocess.DEVNULL)

    sevenzip = tool

    def extract_dfr_from(archive: Path, target: Path) -> Path | None:
        target.mkdir(parents=True, exist_ok=True)
        # 7z may exit non-zero (code 2) on unrelated APFS symlink warnings even
        # when all matched DFR files extracted cleanly; verify by checking output.
        subprocess.run(
            [
                sevenzip, "x", "-y", f"-o{target}", str(archive),
                "-ir!System/Library/DFR/keyboard.plist",
                "-ir!System/Library/DFR/assets/*.png",
            ],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
        )
        matches = list(target.rglob("keyboard.plist"))
        return matches[0] if matches else None

    entries = _list_7z_paths(sevenzip, dmg_path)
    # Single-layer case (if 7z exposes filesystem paths directly):
    if any(p.endswith("System/Library/DFR/keyboard.plist") for p in entries):
        pl = extract_dfr_from(dmg_path, work_dir / "fs")
        if pl:
            return _copy_dfr_tree(pl, out_dfr)

    # Standard UDIF -> APFS/HFS partition two-pass extraction:
    parts = [p for p in entries if p.lower().endswith((".apfs", ".hfs", ".hfsx"))]
    if not parts:
        raise SystemExit(
            f"{sevenzip} could not find an APFS/HFS partition inside {dmg_path.name} "
            "(ensure 7-Zip >= 22.00 is installed, not legacy p7zip 16/17)"
        )
    part_dir = work_dir / "part"
    part_dir.mkdir(parents=True, exist_ok=True)
    for part in parts:
        proc = subprocess.run(
            [sevenzip, "e", "-y", f"-o{part_dir}", str(dmg_path), part],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
        )
        part_file = part_dir / Path(part).name
        if not part_file.exists():
            raise SystemExit(f"{sevenzip} failed extracting {part} from {dmg_path.name}: {proc.stderr.strip()}")
        pl = extract_dfr_from(part_file, work_dir / "apfs")
        part_file.unlink(missing_ok=True)
        if pl:
            return _copy_dfr_tree(pl, out_dfr)

    raise SystemExit(
        f"{sevenzip} extracted APFS partition from {dmg_path.name} but could not read "
        "System/Library/DFR/keyboard.plist (ensure 7-Zip >= 22.00)"
    )


def unpack_ipsw_dfr(ipsw_path: Path, out_dfr: Path, work_dir: Path) -> Path:
    """Extract System/Library/DFR/{keyboard.plist,assets/*.png} from a .ipsw."""
    _require_dmg_tool()
    print(f"opening {ipsw_path} ...", file=sys.stderr)
    with zipfile.ZipFile(ipsw_path, "r") as zf:
        dmg_name = find_os_dmg_in_ipsw(zf)
        dmg_path = work_dir / Path(dmg_name).name
        print(f"extracting OS image {dmg_name} ...", file=sys.stderr)
        with zf.open(dmg_name) as src, dmg_path.open("wb") as dst:
            shutil.copyfileobj(src, dst, length=1 << 20)
    try:
        print("extracting System/Library/DFR from OS image ...", file=sys.stderr)
        return unpack_dmg_dfr(dmg_path, out_dfr, work_dir)
    finally:
        dmg_path.unlink(missing_ok=True)


# ljdfr's arithmetic ---------------------------------------------------------

def flatten(path: Path) -> tuple[int, int, list[list[int]]]:
    """The image as ljdfr draws it with blit: png.lua's floor(c * a / 255)
    per channel. Apple's keys are grey, so one value per pixel."""
    w, h, rgba = read_png_rgba(path)
    rows = []
    for y in range(h):
        row = []
        base = y * w * 4
        for x in range(w):
            i = base + x * 4
            r, g, b, a = rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]
            r, g, b = r * a // 255, g * a // 255, b * a // 255
            if not r == g == b:
                raise ValueError(f"{path}: ({x}, {y}) is not grey; the mask model needs grey keys")
            row.append(r)
        rows.append(row)
    return w, h, rows


def pixel_hash(rows: list[list[int]]) -> str:
    """EXPECTED's hash of grey pixels."""
    h = 0xCBF29CE484222325
    for row in rows:
        for v in row:
            h = ((h ^ (v << 16 | v << 8 | v)) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{h:016x}"


def mix(bg: int, fg: int, a: int) -> int:
    """strip:mask's colour for coverage a (one channel)."""
    return math.floor((bg * (255 - a) + fg * a) / 255 + 0.5)


_solutions: dict[tuple[int, int], dict[int, frozenset[int]]] = {}


def coverages(bg: int, fg: int, v: int) -> frozenset[int]:
    """Every coverage a that draws v between bg and fg."""
    table = _solutions.get((bg, fg))
    if table is None:
        sets: dict[int, set[int]] = {}
        for a in range(256):
            sets.setdefault(mix(bg, fg, a), set()).add(a)
        table = {k: frozenset(s) for k, s in sets.items()}
        _solutions[bg, fg] = table
    return table.get(v, frozenset())


# Masks shared between uses ------------------------------------------------------

class Mask:
    """An alpha image some uses share: per pixel, the coverages every one
    of them accepts."""

    def __init__(self, kind: str, w: int, h: int, allowed: list[frozenset[int]]):
        self.kind, self.w, self.h, self.allowed = kind, w, h, allowed
        self.name = ""

    def joined(self, allowed: list[frozenset[int]]) -> list[frozenset[int]] | None:
        out = []
        for a, b in zip(self.allowed, allowed):
            c = a & b
            if not c:
                return None
            out.append(c)
        return out

    def alpha(self) -> list[int]:
        # the middle of the allowed range: any of them draws the same
        return [sorted(s)[len(s) // 2] for s in self.allowed]


class Masks:
    def __init__(self):
        self.all: list[Mask] = []

    def use(self, kind: str, w: int, h: int, bg: int, fg: int, target: list[int]) -> Mask:
        """A mask that draws target (w x h values) between bg and fg."""
        allowed = [coverages(bg, fg, v) for v in target]
        if any(not s for s in allowed):
            raise ValueError(f"{kind}: no coverage draws these pixels between {bg} and {fg}")
        for m in self.all:
            if m.kind == kind and (m.w, m.h) == (w, h):
                joined = m.joined(allowed)
                if joined is not None:
                    m.allowed = joined
                    return m
        m = Mask(kind, w, h, allowed)
        self.all.append(m)
        return m


def block(rows: list[list[int]], x0: int, y0: int, w: int, h: int) -> list[int]:
    return [rows[y][x] for y in range(y0, y0 + h) for x in range(x0, x0 + w)]


# One key --------------------------------------------------------------------------

class Key:
    def __init__(self, name: str, x: int, keycode: int, up: Path, down: Path):
        self.name, self.x, self.keycode = name, x, keycode
        self.w, h, self.up = flatten(up)
        w2, h2, self.down = flatten(down)
        for path, rows in ((up, self.up), (down, self.down)):
            want, got = EXPECTED.get(path.stem), pixel_hash(rows)
            if got != want:
                raise SystemExit(f"{path}: pixel hash {got}, expected {want}: not the bridgeOS image this "
                                 "generator was verified against; nothing written")
        if (w2, h2) != (self.w, h) or h != HEIGHT:
            raise ValueError(f"{name}: sizes {self.w}x{h} and {w2}x{h2}")
        self.faces = (self.face_colour(self.up), self.face_colour(self.down))
        self.ink = max(max(r) for r in self.up + self.down)

    def face_colour(self, rows: list[list[int]]) -> int:
        return Counter(rows[HEIGHT // 2][x] for x in range(self.w)).most_common(1)[0][0]

    def flat(self, x: int) -> bool:
        """Column x is the face colour top to bottom, in both states."""
        return all(self.up[y][x] == self.faces[0] and self.down[y][x] == self.faces[1] for y in range(HEIGHT))

    def caps(self) -> tuple[int, int]:
        flat = [x for x in range(self.w) if self.flat(x)]
        return min(flat), self.w - 1 - max(flat)

    def glyph_box(self, cap: int) -> tuple[int, int, int, int]:
        """The smallest box between the caps holding every non-face pixel."""
        pts = [(x, y) for y in range(HEIGHT) for x in range(cap, self.w - cap)
               if self.up[y][x] != self.faces[0] or self.down[y][x] != self.faces[1]]
        xs, ys = [p[0] for p in pts], [p[1] for p in pts]
        return min(xs), min(ys), max(xs) - min(xs) + 1, max(ys) - min(ys) + 1


def render(key: Key, state: int, cap: int, l: list[int], r: list[int], box, glyph: list[int]) -> list[list[int]]:
    """The key as base.button draws it (Button:draw with face.masks)."""
    face = key.faces[state]
    rows = [[face] * key.w for _ in range(HEIGHT)]
    for y in range(HEIGHT):
        for x in range(cap):
            rows[y][x] = mix(0, face, l[y * cap + x])
            rows[y][key.w - cap + x] = mix(0, face, r[y * cap + x])
    gx, gy, gw, gh = box
    for y in range(gh):
        for x in range(gw):
            rows[gy + y][gx + x] = mix(face, key.ink, glyph[y * gw + x])
    return rows


# Output ------------------------------------------------------------------------

def colour(v: int) -> str:
    return f"0x{v:02x}{v:02x}{v:02x}"


def build_theme(dfr_dir: Path, out_dir: Path) -> None:
    plist = plistlib.loads((dfr_dir / "keyboard.plist").read_bytes())
    layouts = plist["layout-group"][GROUP]["layouts"]

    keys: dict[str, list[Key]] = {}
    for index, layer in LAYERS.items():
        keys[layer] = []
        for k in layouts[index]:
            up, down = Path(k["up"]).stem, Path(k["down"]).stem
            name = up.removesuffix("_u")
            keys[layer].append(Key(name, int(k["x"]), k["keyCode"],
                                   dfr_dir / "assets" / f"{up}.png", dfr_dir / "assets" / f"{down}.png"))

    every = [k for layer in keys.values() for k in layer]
    caps = {c for k in every for c in k.caps()}
    if len(caps) != 1:
        raise ValueError(f"caps of different widths: {sorted(caps)}; base.face needs one")
    cap = caps.pop()

    # Solve every mask, sharing one between uses wherever one alpha image
    # draws all of them exactly.
    masks = Masks()
    plan = {}
    for k in every:
        box = k.glyph_box(cap)
        gx, gy, gw, gh = box
        p = {"box": box, "l": [], "r": [], "g": []}
        for state, rows in enumerate((k.up, k.down)):
            face = k.faces[state]
            p["l"].append(masks.use("cap_l", cap, HEIGHT, 0, face, block(rows, 0, 0, cap, HEIGHT)))
            p["r"].append(masks.use("cap_r", cap, HEIGHT, 0, face, block(rows, k.w - cap, 0, cap, HEIGHT)))
            p["g"].append(masks.use(k.name, gw, gh, face, k.ink, block(rows, gx, gy, gw, gh)))
        plan[k.name] = p

    # Name the masks: a glyph is its key's name, "_d" for a pressed one of
    # its own; caps are cap_l, cap_l2, ...
    seen: Counter = Counter()
    for k in every:
        for state in (0, 1):
            for part in ("l", "r", "g"):
                m = plan[k.name][part][state]
                if m.name:
                    continue
                if part == "g":
                    m.name = k.name if state == 0 else f"{k.name}_d"
                else:
                    seen[m.kind] += 1
                    m.name = m.kind if seen[m.kind] == 1 else f"{m.kind}{seen[m.kind]}"
    alphas = {id(m): m.alpha() for m in masks.all}

    # Every key, both states, against Apple's pixels.
    for k in every:
        p = plan[k.name]
        for state, rows in enumerate((k.up, k.down)):
            got = render(k, state, cap, alphas[id(p["l"][state])], alphas[id(p["r"][state])], p["box"],
                         alphas[id(p["g"][state])])
            if got != rows:
                bad = sum(a != b for ra, rb in zip(got, rows) for a, b in zip(ra, rb))
                raise SystemExit(f"{k.name} {'down' if state else 'up'}: {bad} pixels differ; nothing written")

    # Faces: one per distinct (colours, caps).
    faces: dict[tuple, str] = {}
    for k in every:
        p = plan[k.name]
        sig = (k.faces, k.ink, p["l"][0].name, p["r"][0].name, p["l"][1].name, p["r"][1].name)
        if sig not in faces:
            faces[sig] = f"face{len(faces) + 1}"

    out_dir.mkdir(parents=True, exist_ok=True)
    aw, ah, by_name = pack([(m.name, m.w, m.h) for m in masks.all])
    places = {id(m): by_name[m.name] for m in masks.all}
    changed = save_atlas(out_dir / "masks.png", aw, ah, by_name,
                         {m.name: (m.w, m.h, alphas[id(m)]) for m in masks.all})
    stale = [f for f in out_dir.glob("*.png") if f.name != "masks.png"]
    for f in stale:
        f.unlink()

    lines = [
        "-- Generated by tools/mktheme_apple.py from bridgeOS DFR keyboard.plist",
        f"-- (layout group {GROUP}) and assets. Do not edit or redistribute.",
        "-- The firmware layout on base: Fn released shows the media row, Fn",
        "-- held shows F1-F12. Themes built on this one call new() and edit it.",
        "-- Each key is a base.button: cap masks in the face's grey, a fill, and",
        "-- a glyph mask in white, solved so every key draws Apple's pixels",
        "-- exactly, up and down. The masks are sprites of one image.",
        'local base = import("base")',
        "",
        "local M = {}",
        "",
        f"-- masks.png ({aw} x {ah}): name -> sprite",
        'local atlas = asset("masks")',
        "local masks = {}",
        "local function mask(name, x, y, w, h) masks[name] = base.sprite(atlas, x, y, w, h, name) end",
    ]
    for m in sorted(masks.all, key=lambda m: places[id(m)][::-1]):
        mx, my = places[id(m)]
        lines.append(f'mask("{m.name}", {mx}, {my}, {m.w}, {m.h})')
    lines += [
        "",
        "-- face: grey up / down, white ink, caps",
        "local faces = {}",
        "local function face(name, up, down, ink, l_up, r_up, l_down, r_down)",
        "  faces[name] = base.face{ masks = true,",
        "    up = { color = up, ink = ink, l = masks[l_up], r = masks[r_up] },",
        "    down = { color = down, ink = ink, l = masks[l_down], r = masks[r_down] } }",
        "end",
    ]
    for sig, name in faces.items():
        (fu, fd), ink, lu, ru, ld, rd = sig
        lines.append(f'face("{name}", {colour(fu)}, {colour(fd)}, {colour(ink)}, "{lu}", "{ru}", "{ld}", "{rd}")')
    lines += [
        "",
        "function M.new(opts)",
        "  return base.new{",
        "    opts = opts,",
        f'    default = "{DEFAULT}",  -- Fn released',
        f'    fn = "{FN}",  -- Fn held',
        "    layers = {",
    ]
    for layer, row in keys.items():
        lines.append(f"      {layer} = {{")
        for k in row:
            p = plan[k.name]
            gx, gy, _, _ = p["box"]
            sig = (k.faces, k.ink, p["l"][0].name, p["r"][0].name, p["l"][1].name, p["r"][1].name)
            down = p["g"][1].name
            glyph_down = f", glyph_down = masks.{down}" if down != p["g"][0].name else ""
            lines.append(
                f'        base.button{{ x = {k.x}, w = {k.w}, face = faces.{faces[sig]}, '
                f'glyph = masks.{p["g"][0].name}{glyph_down}, glyph_x = {gx}, glyph_y = {gy}, '
                f'keys = {{ "{KEYS[k.name]}" }}, label = "{k.name}" }},  -- plist keyCode {k.keycode}'
            )
        lines.append("      },")
    lines += ["    },", "  }", "end", ""]
    lines += [
        "-- Apple's pixels for each key (<label>_u, <label>_d): FNV-1a 64 of the",
        "-- key's w x 60 rectangle, 0xRRGGBB row by row (tools/mktheme_apple.py",
        "-- EXPECTED). test/golden.lua draws every key, up and down, and checks.",
        "M.expected = {",
    ]
    for k in every:
        for suffix in ("_u", "_d"):
            lines.append(f'  {k.name}{suffix} = "{EXPECTED[k.name + suffix]}",')
    lines += ["}", "", "return M", ""]
    (out_dir / "theme.lua").write_text("\n".join(lines))

    used = sum(m.w * m.h for m in masks.all)
    print(f"{out_dir}: {len(every)} keys exact in both states; {len(masks.all)} masks in masks.png "
          f"{aw} x {ah} ({used} of {aw * ah} px used; {'written' if changed else 'unchanged'}, "
          f"{len(stale)} stale removed); {len(faces)} faces; layers {', '.join(LAYERS.values())}")


def main() -> None:
    ap = argparse.ArgumentParser(
        description="Build ljdfr's apple theme from a bridgeOS .ipsw restore image or unpacked DFR directory."
    )
    ap.add_argument("--download", action="store_true",
                    help="download the current signed iBridge2 .ipsw from Apple's catalog and unpack it")
    ap.add_argument("--ipsw", type=Path, default=None,
                    help="path to a local bridgeOS .ipsw (with --download: save/reuse cache path)")
    ap.add_argument("--dfr", type=Path, default=None,
                    help="path to an already-unpacked DFR directory (keyboard.plist + assets/*.png)")
    ap.add_argument("--save-dfr", type=Path, default=None,
                    help="also keep the extracted DFR files (keyboard.plist + assets/) in this directory")
    ap.add_argument("--out", type=Path, default=HERE / "themes" / "apple",
                    help="output theme directory (default: themes/apple)")
    args = ap.parse_args()

    if args.dfr and (args.download or args.ipsw):
        ap.error("--dfr cannot be combined with --download or --ipsw")
    if not (args.download or args.ipsw or args.dfr):
        ap.error("pass --download, --ipsw FILE.ipsw, or --dfr DIR")

    if args.dfr:
        build_theme(args.dfr, args.out)
        return

    _require_dmg_tool()
    with tempfile.TemporaryDirectory(prefix="ljdfr-ipsw-") as tmp:
        work = Path(tmp)
        ipsw_path = args.ipsw if args.ipsw else work / "bridgeOS_Restore.ipsw"
        if args.download:
            download_ipsw(ipsw_path)
        elif not ipsw_path.exists():
            raise SystemExit(f"{ipsw_path}: file not found")
        dfr_dir = args.save_dfr if args.save_dfr else work / "DFR"
        unpack_ipsw_dfr(ipsw_path, dfr_dir, work)
        build_theme(dfr_dir, args.out)


if __name__ == "__main__":
    main()
