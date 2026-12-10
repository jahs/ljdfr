# Topaz Unicode

The 8×16 bitmap font ljdfr uses for text: the Amiga Kickstart 1.3 "Topaz"
(Topaz 8, 1985), doubled in height for square pixels and extended with box
drawing, block elements, Greek, Cyrillic, symbols for legacy computing and
more (1003 glyphs).

- Source: <https://gitlab.com/Screwtapello/topaz-unicode/>, by Screwtapello
- File: `src/regular-glyphs.bdf` at commit
  `cd250227581720b52233292763ef5d7379196e11` (2024-12-30), unmodified
- SHA-256 of `regular-glyphs.bdf`:
  `2100c1b66a8e74866e7358d658bb3f2b41225125a7a74587b8b24e9a1042c720`
- Licence: `LICENSE` (the author's note, and the ISC licence offered "to be
  safe")

Built from it by `tools/mkfont_topaz.py`:

- `core/topaz.lua`: the 95 printable ASCII glyphs as 8×8 rows (every ASCII
  glyph in the font is its 8×8 original with each row doubled), for text
  that must draw without the image cache, such as the crash screen
- `themes/atlas-topaz-8x16/`: a glyph atlas for `mask()` and the `tui` grid,
  in the format `tools/mkatlas.py` writes
