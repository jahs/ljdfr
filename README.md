# ljdfr

A lightweight Touch Bar daemon for Intel T2 MacBooks (`appletbdrm`), written in
LuaJIT as an alternative to [tiny-dfr](https://github.com/AsahiLinux/tiny-dfr).
It drives the Touch Bar DRM display, reads the multitouch digitizer, emits keys
through uinput, manages dimming/sleep and adaptive brightness, and gets its
layout and appearance from sandboxed Lua themes.

It requires no compiled code and no libraries beyond LuaJIT and libc (plus libz
in a short-lived child process the first time a PNG is cached). Running in
interpreter mode (`-joff`) with strict systemd sandboxing
(`DynamicUser=yes`, `MemoryDenyWriteExecute=yes`), it uses ~720–800 kB private
RAM (~3.7–3.9 MB RSS, ~2 MiB cgroup) and wakes 0 times while the bar is off.

Tested on 2008×60 Intel T2 MacBooks with a physical Escape key (e.g.
`MacBookPro16,1`). Apple Silicon (`adp`) is not yet supported, and the bundled
themes do not include a virtual Escape key for older 2170×60 Touch Bars.

## Installing

```sh
sudo make install              # PREFIX=/usr/local; DESTDIR= for staging
sudo make uninstall
```

This installs:

- `/usr/local/bin/ljdfr` — symlink to `/usr/local/share/ljdfr/ljdfr`
- `/usr/local/share/ljdfr` — daemon, core runtime, and tracked themes
- `/usr/local/lib/systemd/system/ljdfr.service` — unprivileged systemd service
- `/usr/local/lib/udev/rules.d/`:
  - `72-touchbar-ljdfr-seat.rules` — keeps the Touch Bar card and touchpad off `seat0`
  - `99-zz-touchbar-ljdfr-mode.rules` — switches the Touch Bar (`05ac:8302`) to display mode on plug
  - `99-zz-touchbar-ljdfr.rules` — aliases the display/backlight devices and starts `ljdfr.service`

Nothing needs enabling: udev starts `ljdfr.service` automatically when the
Touch Bar appears.

- **Without `tiny-dfr` installed:** mask systemd's backlight save/restore unit
  so it does not restore brightness `0` on boot:
  ```sh
  sudo systemctl mask systemd-backlight@backlight:appletb_backlight.service
  ```
- **With `tiny-dfr` also installed:** mask whichever daemon you are not using
  (`sudo systemctl mask tiny-dfr` or `sudo systemctl mask ljdfr`).

## Themes

| Theme | Description |
|---|---|
| `omarchy` *(default)* | Apple's Touch Bar layout in Omarchy's palette and OSD icons, with the About logo menu key and wake sheen |
| `omarchy-tte` | `omarchy` with TerminalTextEffects-style wake animations (`decrypt`, `rain`, `middleout`) and Fn-switch `open` |
| `amigaos13` | AmigaOS 1.3 Workbench styling with Topaz labels |
| `tui-demo` | Single-row character-grid demo |
| `apple` *(local only)* | Pixel-exact Apple bridgeOS layout; not shipped due to firmware assets (build locally from Apple's signed bridgeOS `.ipsw` with `python3 tools/mktheme_apple.py --download` or `--ipsw FILE.ipsw`; requires `7zip` >= 22 on Linux or `hdiutil` on macOS) |

To change the installed service's theme or flags, add a systemd drop-in:

```sh
sudo systemctl edit ljdfr
```

```ini
[Service]
ExecStart=
ExecStart=/usr/bin/env luajit -joff /usr/local/share/ljdfr/ljdfr --theme omarchy-tte
```

```sh
sudo systemctl restart ljdfr
```

## Running by Hand

Stop or mask any running Touch Bar daemon first so the DRM card is unheld, then
run `ljdfr` as root:

```sh
sudo ./ljdfr -v --theme omarchy-tte       # Ctrl-C to stop
```

### CLI Options

```
ljdfr [-v|-vv] [--theme NAME|DIR] [--card PATH] [--touch PATH]
      [--dim S] [--off S] [--no-adaptive] [--cache DIR]
      [--pixel-shift|--no-pixel-shift] [--double-fn MS]
ljdfr --probe                 inspect card, connector and digitizer (read-only)
ljdfr --listen [-v|-vv]       log touches only; no display, no keys
ljdfr --render OUT.ppm [--fn] [--tap X] [--at S] [--theme NAME|DIR]
                              render a theme to a PPM file (no hardware, no root)
```

- `-v` logs touches, keys, layer switches and backlight changes; `-vv` logs raw input events.
- `--dim S` / `--off S` set idle dim/off timeouts in seconds (defaults: `30` / `60`).
- `--double-fn MS` enables double-tap Fn layer lock; `--pixel-shift` enables burn-in pixel shifting.

## Testing

```sh
make test         # core, Linux adapter and golden-frame tests
make check        # lint (luacheck) + typecheck (lua-language-server) + test
```

## License

MIT — see [LICENSE](LICENSE). Pre-rasterized font and icon assets carry their
upstream notices in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
