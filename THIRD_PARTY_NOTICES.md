# Third-Party Notices

`ljdfr` itself is licensed under the MIT License (see `LICENSE`). The repository
also includes or derives pre-rasterized font/icon assets from the following
third-party projects:

## Topaz Unicode

- **Files:** `fonts/topaz-unicode/`, `core/topaz.lua`,
  `themes/atlas-topaz-8x16/`, `themes/atlas-topaz-8x16-ascii/`
- **Source:** <https://gitlab.com/Screwtapello/topaz-unicode/> by Screwtapello
  (commit `cd250227581720b52233292763ef5d7379196e11`)
- **License:** ISC (see `fonts/topaz-unicode/LICENSE`)

## JetBrains Mono & Nerd Fonts

- **Files:** Pre-rasterized glyph atlases and masks in
  `themes/atlas-jetbrainsmono-14x33/atlas.png` and
  `themes/omarchy-assets/masks.png`, generated from
  `JetBrainsMonoNerdFont-Regular.ttf`.
- **JetBrains Mono:** Copyright 2020 The JetBrains Mono Project Authors
  (<https://github.com/JetBrains/JetBrainsMono>), licensed under the
  SIL Open Font License 1.1 (text reproduced below).
- **Nerd Fonts:** <https://github.com/ryanoasis/nerd-fonts> (patcher/scripts
  MIT; patched font distributions SIL OFL 1.1).
- **Material Design Icons** (`U+F030C`–`U+F07F8`): Pictogrammers
  (<https://github.com/Templarian/MaterialDesign>), licensed under the
  Apache License 2.0 (<https://www.apache.org/licenses/LICENSE-2.0>).
- **Font Awesome** (`U+EEE8`, `U+F026`–`U+F028`): Fonticons, Inc.
  (<https://fontawesome.com>), licensed under the SIL Open Font License 1.1 /
  CC BY 4.0 (<https://creativecommons.org/licenses/by/4.0/>).

## Omarchy & Tokyo Night

- **Files:** `themes/omarchy-assets/masks.png` (`omarchy.ttf` `U+E900` mark and
  About logo) and `themes/omarchy-assets/theme.lua` (About logo block art and
  Tokyo Night terminal colour values).
- **Omarchy:** <https://github.com/basecamp/omarchy>, MIT License.
- **Tokyo Night:** <https://github.com/enkia/tokyo-night-vscode-theme>,
  MIT License.

## Apple bridgeOS Assets (Not Distributed)

No Apple firmware files or images are included in this repository (`themes/apple/`
is gitignored and excluded from `make install`). `tools/mktheme_apple.py` and
`test/golden/apple.txt` contain only FNV-1a verification hashes; users who want
the `apple` theme generate it locally from Apple's signed bridgeOS `.ipsw`.

---

## SIL Open Font License, Version 1.1

```text
Copyright 2020 The JetBrains Mono Project Authors (https://github.com/JetBrains/JetBrainsMono)

This Font Software is licensed under the SIL Open Font License, Version 1.1.
This license is copied below, and is also available with a FAQ at:
https://openfontlicense.org

-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and derivatives,
however, cannot be released under any other type of license. The
requirement for fonts to remain under this license does not apply
to any document created using the fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components
as distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributed to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the corresponding
Copyright Holder. This restriction only applies to the primary font name as
presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to promote, endorse, or advertise any
Modified Version, except as required in acknowledgment by the copyright
holders or by explicit written permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and shall not be
distributed under any other license. The requirement for fonts to
remain under this license does not apply to any document created
using the Font Software.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```
