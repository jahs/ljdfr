---@meta
-- The ljdfr contracts: the one place they are specified. lua-language-
-- server checks the code against them (`make typecheck`); nothing here is
-- loaded at run time. Module headers describe their own behaviour and
-- point here for the shapes.
--
--   platform (ljdfr, test/memory.lua): config, theme host, ports, the loop
--     App.new(config.app, themes) -> app:start(ports, now, fn, lid)
--     -> app:turn(now, read) ... -> app:stop()
--   app --events--> core/runtime.lua --> theme
--   theme --sink `out`--> runtime (checks, clips) --ports--> adapters
--
-- The platform owns time and the loop, as a game's platform layer does:
-- it waits on its inputs or until app:next_wake(now), then gives the app
-- a turn. read(app), passed to turn, reports input through app:touch /
-- fn / lid / activity / lift_all, Fn and lid before touches from the same
-- wait (a touch that arrives with an Fn change must see the new layer),
-- and returns "stop" to end. Themes never see a port: they act only
-- through an isolated, turn-scoped sink, so a theme cannot tell a real
-- device from a simulated one.

-- Ports: what an adapter set provides --------------------------------------
--
-- The runtime calls display, keys, backlight and log while a theme is
-- handling an event: they must return quickly, must not call back into
-- the app, and must not keep the tables they are given.
--
-- Activity: the app reports input on the machine's other devices to the
-- theme ("activity"). While app:activity_late() is true the platform may
-- leave those devices unread and, before a turn, report their last input
-- in a turn of its own at that input's time (not before the last turn).

---The strip, in strip pixels: x along the bar (0..len-1), y across it
---(0..height-1). Drawing never blends: fill, blit and mask write every
---pixel of their rectangle. Arguments arrive validated and clipped.
---@class ljdfr.DisplayPort
---@field len integer
---@field height integer
---@field fill fun(x: integer, y: integer, w: integer, h: integer, color: integer)  color 0xRRGGBB
---@field blit fun(image: string, x: integer, y: integer, sx: integer, sy: integer, w: integer, h: integer)  copy the image's (sx, sy, w, h) to (x, y); image: an id from the theme host
---@field mask fun(image: string, x: integer, y: integer, sx: integer, sy: integer, w: integer, h: integer, fg: integer, bg: integer)  each pixel becomes bg + (fg - bg) * the image's alpha
---@field present fun(ranges: integer[], n: integer): boolean?  show what changed: ranges[1..n] are x, w pairs of columns, sorted and merged; once per event that drew; false if the display failed

---@class ljdfr.KeysPort
---@field send fun(codes: integer[], down: boolean)  press or release a chord of Linux key codes (core/keycodes.lua)

---@class ljdfr.BacklightPort
---@field level integer?  the level at start
---@field max integer
---@field set fun(level: integer)
---@field panel fun(): number?  the panel's brightness 0..1, or nil if there is none

---@class ljdfr.Ports
---@field display ljdfr.DisplayPort
---@field keys ljdfr.KeysPort
---@field backlight ljdfr.BacklightPort
---@field log fun(msg: string)

-- The app's configuration: plain data (core/cli.lua makes it) ----------

---@class ljdfr.AppConfig
---@field theme string  a theme name in the theme host's roots
---@field theme_opts? { power?: { dim?: number, off?: number, adaptive?: boolean }, pixel_shift?: boolean, double_fn?: number, sheen_repeat?: boolean, tte?: table }  passed to the theme's new()
---@field debug? boolean  format out:debug messages

-- Theme host: how the app loads a theme (App.new) ---------------------------

---@class ljdfr.Host
---@field roots string[]  theme directories: <root>/<name>/theme.lua
---@field read fun(path: string): string?
---@field image fun(path: string): integer?, integer|string?  w, h; or nil, err
---@field loaded? fun(name: string, images: integer)  called once the theme is in
---@field debug? boolean

-- Events: app -> runtime -> theme ---------------------------------------------

---One event. `type` says which fields are set; every event has `now`. The
---app reuses event tables: a theme must not keep one. "tick": the theme's
---next_wake() deadline is due.
---@class ljdfr.Event
---@field type "start"|"touch"|"fn"|"lid"|"activity"|"tick"
---@field now number                  monotonic seconds
---@field len? integer                start: strip length in pixels
---@field height? integer             start: strip height in pixels
---@field backlight? integer          start: current level
---@field backlight_max? integer      start
---@field fn? boolean                 start: Fn held
---@field lid? boolean                start: lid closed
---@field phase? "down"|"move"|"up"   touch
---@field slot? integer               touch: the contact
---@field x? integer                  touch: strip pixels
---@field down? boolean               fn
---@field closed? boolean             lid
---@field source? string              activity: the device, for logs

-- Themes --------------------------------------------------------------------

---An immutable image handle a theme got from asset().
---@class ljdfr.Image
---@field id string   path of the PNG
---@field w integer
---@field h integer
---@field name string

---An immutable parsed key-chord handle from chord().
---@class ljdfr.Chord
---@field label string  names joined by "+"
---@field n integer     number of keys in the chord

---A theme component: the root returned by a theme's new(). The runtime
---calls handle for every event with an isolated sink `out` (ljdfr.Sink, in
---core/runtime.lua: fill, blit, mask, clip, size, keys, backlight, panel,
---activity_late, log, debug), valid only during that call. next_wake()
---returns the earliest monotonic timestamp at which the component wants a
---tick, or nil (+infinity); components compose it by min. A theme error at
---start fails app:start; later, the error is logged and redraw (if any)
---repaints the whole strip.
---@class ljdfr.Component
---@field handle fun(self: ljdfr.Component, ev: ljdfr.Event, out: ljdfr.Sink)
---@field next_wake? fun(self: ljdfr.Component): number?  earliest tick deadline (monotonic s), or nil
---@field validate? fun(self: ljdfr.Component)  checked once after new()
---@field redraw? fun(self: ljdfr.Component, out: ljdfr.Sink, now: number)  draw everything as it is now

---What themes/<name>/theme.lua returns at the top level.
---@class ljdfr.Theme
---@field new fun(opts: table): ljdfr.Component

-- The theme sandbox: copies of string, table and math, the safe base
-- functions, and these three (core/runtime.lua M:env).

---Load another theme module by name (a sibling directory). Cached.
---@param name string
---@return any
function import(name) end

---An immutable image handle for <this theme's dir>/<name>.png.
---@param name string
---@return ljdfr.Image
function asset(name) end

---Parse a list of Linux key names from core/keycodes.lua ("KEY_F1") into
---an opaque chord handle for out:keys(ch, down).
---@param names string[]
---@return ljdfr.Chord
function chord(names) end
