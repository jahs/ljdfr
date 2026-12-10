-- base: the behaviour every Touch Bar theme builds on.
--
--   base.key{ keys, label, draw, ... }   a key: product of geometry, parsed
--                                        chord, and explicit view morphism
--   base.button{ face, glyph, keys, ... } a key drawn from mask caps + fill
--                                        + centred alpha glyph
--   base.face{ up = { color, ink, l, r }, down = ... }  a button's face
--   base.sprite(image, sx, sy, w, h)     a sub-rectangle of an image (atlas)
--   base.row{ gap, margin, items... }    pure 1D flexbox layout morphism
--   base.groups{ key_w, gap, group_gap, {..}, {..} }  groups of fixed keys
--   base.space{ w | stretch }, base.gap(len)  empty slot; gap override
--   base.bar{ layers, default, fn }      rows of keys; Fn layers, hit test,
--                                        multi-touch hold refcounts, slide-off
--   base.power{ dim, off, adaptive }     backlight policy
--   base.shift()                         pixel shift against burn-in
--   base.new(spec)                       the root: power + bar (+ shift)
--   base.soonest(a, b)                   tropical min-monoid op for next_wake
--
-- View & animation protocol on a base.Key:
--   draw(self, out, x, y, w, h, active, now, bg)
--   check?(self, w, h)
--   woke?(self, now, out, x, y, w, h, active, bg)
--   tick?(self, now, out, x, y, w, h, active, bg)
--   next_wake?(self): number?
--
-- Layout is pure: Row:place(len, inset, name) returns Placed[] without
-- mutating keys or discarding the Row. Deadlines compose via base.soonest
-- (nil = +infinity); there is no mutable timer registry.
---@class base
local M = {}

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

local function is_finite(v) return type(v) == "number" and v - v == 0 end
local function is_colour(c) return is_finite(c) and c >= 0 and c <= 0xffffff and c % 1 == 0 end

-- Tropical min-monoid operation on optional monotonic deadlines (nil = +inf).
---@param a number?
---@param b number?
---@return number?
function M.soonest(a, b)
  if not a then return b end
  if not b or a < b then return a end
  return b
end

-- Keys -----------------------------------------------------------------

---@alias base.DrawFn fun(base.Key, ljdfr.Sink, integer, integer, integer, integer, boolean, number, integer)
---@alias base.AnimFn fun(base.Key, number, ljdfr.Sink, integer, integer, integer, integer, boolean, integer)

---@class base.Key
---@field x integer?
---@field w integer?
---@field stretch number?
---@field chord ljdfr.Chord
---@field label string
---@field draw base.DrawFn
---@field check? fun(self: base.Key, w: integer, h: integer)
---@field woke? base.AnimFn
---@field tick? base.AnimFn
---@field next_wake? fun(self: base.Key): number?
local Key = {}
Key.__index = Key
M.Key = Key

local function is_key(k) return type(k) == "table" and getmetatable(k) == Key end

---@class base.KeySpec
---@field keys? string[]|ljdfr.Chord
---@field label? string
---@field x? integer
---@field w? integer
---@field stretch? number
---@field draw base.DrawFn
---@field check? fun(self: base.Key, w: integer, h: integer)
---@field woke? base.AnimFn
---@field tick? base.AnimFn
---@field next_wake? fun(self: base.Key): number?

local function parse_chord(keys)
  if keys == nil then return chord({}) end
  if type(keys) == "table" and type(keys.label) == "string" and type(keys.n) == "number" then
    return keys --[[@as ljdfr.Chord]]
  end
  return chord(keys)
end

-- Construct a key: product of optional geometry (x, w, stretch), a parsed
-- chord, and explicit view/animation morphisms.
---@param spec base.KeySpec
---@return base.Key
function M.key(spec)
  assert(type(spec) == "table", "key: spec table expected")
  assert(spec.x == nil or (is_finite(spec.x) and spec.x % 1 == 0), "key: x must be a finite integer")
  assert(spec.w == nil or (is_finite(spec.w) and spec.w >= 0 and spec.w % 1 == 0), "key: w must be a whole px")
  assert(spec.stretch == nil or (is_finite(spec.stretch) and spec.stretch > 0), "key: stretch must be > 0")
  assert(type(spec.draw) == "function", "key: draw function expected")
  local ch = parse_chord(spec.keys)
  local k = setmetatable({
    x = spec.x, w = spec.w, stretch = spec.stretch,
    chord = ch, label = spec.label or (ch.label ~= "" and ch.label or "key"),
    draw = spec.draw, check = spec.check,
    woke = spec.woke, tick = spec.tick, next_wake = spec.next_wake,
  }, Key)
  return k --[[@as base.Key]]
end

-- Sprites, faces, buttons ----------------------------------------------

---@class base.Sprite
---@field image ljdfr.Image
---@field sx integer
---@field sy integer
---@field w integer
---@field h integer
---@field name string

---@param image ljdfr.Image
---@param sx integer
---@param sy integer
---@param w integer
---@param h integer
---@param name? string
---@return base.Sprite
function M.sprite(image, sx, sy, w, h, name)
  assert(type(image) == "table" and image.id, "sprite: an image expected (asset(...))")
  for _, v in ipairs({ sx, sy, w, h }) do
    assert(is_finite(v) and v >= 0 and v % 1 == 0, "sprite: whole px")
  end
  assert(sx + w <= image.w and sy + h <= image.h,
    ("sprite %s: %dx%d at %d,%d is outside the %dx%d image"):format(name or image.name, w, h, sx, sy, image.w, image.h))
  return { image = image, sx = sx, sy = sy, w = w, h = h, name = name or image.name }
end

---@param v (ljdfr.Image|base.Sprite)?
---@return base.Sprite?
local function sprite_of(v)
  if v == nil or v.image then return v --[[@as base.Sprite?]] end
  return M.sprite(v --[[@as ljdfr.Image]], 0, 0, v.w, v.h)
end

---@class base.FaceState
---@field color integer 0xRRGGBB, the colour between the caps
---@field l base.Sprite  left cap (alpha mask)
---@field r base.Sprite  right cap (alpha mask)
---@field ink integer 0xRRGGBB, a glyph's colour

---@class base.Face
---@field up base.FaceState
---@field down base.FaceState
---@field r integer  cap width
---@field h integer

---@param spec { up: table, down?: table, masks?: boolean }
---@return base.Face
function M.face(spec)
  assert(type(spec) == "table" and type(spec.up) == "table", "face: { up = { color, ink, l, r } } expected")
  assert(spec.masks ~= false, "face: caps must be alpha masks")
  local states = {}
  for i, s in ipairs({ spec.up, spec.down or spec.up }) do
    assert(is_colour(s.color), "face: color 0xRRGGBB expected")
    assert(s.ink == nil or is_colour(s.ink), "face: ink must be 0xRRGGBB")
    assert(type(s.l) == "table" and type(s.r) == "table", "face: l and r caps expected (images or sprites)")
    states[i] = { color = s.color, ink = s.ink, l = sprite_of(s.l), r = sprite_of(s.r) }
  end
  local cap = states[1].l
  for _, s in ipairs(states) do
    assert(s.l.w == cap.w and s.r.w == cap.w and s.l.h == cap.h and s.r.h == cap.h,
      "face: all caps must be the same size")
  end
  return { up = states[1], down = states[2], r = cap.w, h = cap.h }
end

---@param self base.Button
---@param out ljdfr.Sink
---@param x integer
---@param y integer
---@param w integer
---@param h integer
---@param active boolean
---@param _now number
---@param bg integer
local function button_draw(self, out, x, y, w, h, active, _now, bg)
  local f = self.face
  local s = active and f.down or f.up
  local l, r = s.l, s.r
  out:mask(l.image, x, y, s.color, bg, l.sx, l.sy, l.w, l.h)
  out:fill(x + f.r, y, w - 2 * f.r, h, s.color)
  out:mask(r.image, x + w - f.r, y, s.color, bg, r.sx, r.sy, r.w, r.h)
  local g = active and self.glyph_down or self.glyph
  if g then
    local gx = self.glyph_x or floor((w - g.w) / 2)
    local gy = self.glyph_y or floor((h - g.h) / 2)
    out:mask(g.image, x + gx, y + gy, s.ink, s.color, g.sx, g.sy, g.w, g.h)
  end
end

---@param self base.Button
---@param w integer
---@param h integer
local function button_check(self, w, h)
  local f = self.face
  if f.h ~= h then error(("%s: face is %d px high, the strip is %d"):format(self.label, f.h, h), 0) end
  if w < 2 * f.r then error(("%s: %d px is narrower than its two caps"):format(self.label, w), 0) end
  local g = self.glyph
  if g then
    local gx = self.glyph_x or floor((w - g.w) / 2)
    local gy = self.glyph_y or floor((h - g.h) / 2)
    if gx < 0 or gy < 0 or gx + g.w > w or gy + g.h > h then
      error(("%s: glyph %dx%d at %d,%d does not fit a %dx%d button"):format(
        self.label, g.w, g.h, gx, gy, w, h), 0)
    end
  end
end

---@class base.Button: base.Key
---@field face base.Face
---@field glyph base.Sprite?
---@field glyph_down base.Sprite?
---@field glyph_x integer?
---@field glyph_y integer?

---@class base.ButtonSpec
---@field face base.Face
---@field glyph? ljdfr.Image|base.Sprite  an alpha image drawn in the face's ink
---@field glyph_down? ljdfr.Image|base.Sprite  the glyph when pressed (default: glyph)
---@field glyph_x? integer  the glyph's place in the button (default: centred)
---@field glyph_y? integer
---@field keys? string[]|ljdfr.Chord
---@field label? string
---@field x? integer  absolute place; or leave x out and put it in a row
---@field w? integer  fixed width; or leave it out and the row sizes it
---@field stretch? number  in a row without w: cells to span (default 1)

---@param spec base.ButtonSpec
---@return base.Button
function M.button(spec)
  assert(type(spec) == "table", "button: spec table expected")
  assert(type(spec.face) == "table" and spec.face.up, "button: face expected (base.face{...})")
  assert(spec.x == nil or spec.w ~= nil, "button: an absolute button (x) needs w")
  local glyph = sprite_of(spec.glyph)
  local glyph_down = sprite_of(spec.glyph_down) or glyph
  if glyph then
    assert(spec.face.up.ink and spec.face.down.ink, "button: a glyph needs the face's ink (up and down)")
    if glyph_down and (glyph.w ~= glyph_down.w or glyph.h ~= glyph_down.h) then
      error(("%s: up and down glyphs differ in size"):format(spec.label or glyph.name), 0)
    end
  end
  local k = M.key{
    x = spec.x, w = spec.w, stretch = spec.stretch,
    keys = spec.keys,
    label = spec.label or (glyph and glyph.name) or "button",
    draw = button_draw, check = button_check,
  } --[[@as base.Button]]
  k.face, k.glyph, k.glyph_down = spec.face, glyph, glyph_down
  k.glyph_x, k.glyph_y = spec.glyph_x, spec.glyph_y
  return k
end

-- Layout (pure morphism Row -> len, inset -> Placed[]) --------------------

---@class base.Space
---@field w number?
---@field stretch number?
local Space = {}
Space.__index = Space

---@class base.Gap
---@field w number
---@field grow number
local Gap = {}
Gap.__index = Gap

-- Non-mutating width wrapper used by base.groups so keys are never mutated.
---@class base.Sized
---@field item base.Key|base.Space
---@field w integer
local Sized = {}
Sized.__index = Sized

---@class base.Placed
---@field key base.Key
---@field x integer
---@field w integer
---@field holds integer

---@class base.Row
---@field spacing number[]  { w, grow }
---@field left number[]
---@field right number[]
local Row = {}
Row.__index = Row

---@alias base.Length number|{ w?: number, grow?: number }

---@param v base.Length
---@param what string
---@return number[]
local function length(v, what)
  if type(v) == "number" then
    assert(is_finite(v) and v >= 0, what .. ": must be finite >= 0")
    return { v, 0 }
  end
  assert(type(v) == "table", what .. ": a number or { w = px, grow = weight } expected")
  local w, g = v.w or 0, v.grow or 0
  assert(is_finite(w) and w >= 0 and is_finite(g) and g >= 0, what .. ": w and grow must be finite >= 0")
  return { w, g }
end

-- An empty slot: fixed { w = px } or growing { stretch = n } (default 1).
---@param spec? { w?: number, stretch?: number }
---@return base.Space
function M.space(spec)
  spec = spec or {}
  return setmetatable({ w = spec.w, stretch = spec.stretch }, Space)
end

-- The space between the two items either side of it, instead of the row's gap.
---@param len base.Length
---@return base.Gap
function M.gap(len)
  local l = length(len, "gap")
  return setmetatable({ w = l[1], grow = l[2] }, Gap)
end

---@class base.RowSpec
---@field gap? base.Length
---@field margin? base.Length
---@field margin_left? base.Length
---@field margin_right? base.Length

---@param spec base.RowSpec|table  options, and the items in order
---@return base.Row
function M.row(spec)
  assert(type(spec) == "table", "row: spec table expected")
  local row = setmetatable({}, Row)
  for i, item in ipairs(spec) do row[i] = item end
  row.spacing = length(spec.gap or 16, "row gap")
  local margin = spec.margin or 0
  row.left = length(spec.margin_left or margin, "row margin_left")
  row.right = length(spec.margin_right or margin, "row margin_right")
  return row
end

-- Groups of fixed-size keys: key_w applies to group items without their own w
-- via a non-mutating Sized wrapper.
---@param spec table
---@return base.Row
function M.groups(spec)
  assert(type(spec) == "table", "groups: spec table expected")
  local items, group_gap = {}, spec.group_gap or { grow = 1 }
  local prev
  for _, entry in ipairs(spec) do
    local is_group = type(entry) == "table" and getmetatable(entry) == nil
    if prev ~= nil and getmetatable(prev) ~= Gap and getmetatable(entry) ~= Gap then
      items[#items + 1] = M.gap(group_gap)
    end
    if is_group then
      for _, k in ipairs(entry) do
        if spec.key_w and k.w == nil then
          items[#items + 1] = setmetatable({ item = k, w = spec.key_w }, Sized)
        else
          items[#items + 1] = k
        end
      end
    else
      items[#items + 1] = entry
    end
    prev = entry
  end
  items.gap, items.margin = spec.gap, spec.margin
  items.margin_left, items.margin_right = spec.margin_left, spec.margin_right
  return M.row(items)
end

local function unwrap(it)
  if getmetatable(it) == Sized then return it.item, it.w end
  return it, it.w
end

---@param name string
function Row:validate(name)
  local n = #self
  for i, raw in ipairs(self) do
    local mt = getmetatable(raw)
    if mt == Gap then
      if i == 1 or i == n then error(("row %s: a gap at the end (use margin)"):format(name), 0) end
      if getmetatable(self[i - 1]) == Gap then error(("row %s: two gaps in a row"):format(name), 0) end
    else
      local it, w = unwrap(raw)
      local imt = getmetatable(it)
      if imt == Space or is_key(it) then
        if is_key(it) and it.x ~= nil then
          error(("row %s: %s has an x; the row places it"):format(name, it.label), 0)
        end
        if w ~= nil and (not is_finite(w) or w < 0 or w % 1 ~= 0) then
          error(("row %s: item %d: w must be a whole number of px"):format(name, i), 0)
        end
        if w == nil and it.stretch ~= nil and (not is_finite(it.stretch) or it.stretch <= 0) then
          error(("row %s: item %d: stretch must be > 0"):format(name, i), 0)
        end
      else
        error(("row %s: item %d is not a key, button, base.space or base.gap"):format(name, i), 0)
      end
    end
  end
end

-- Pure layout morphism: place the row in len px with inset px at each end.
-- Never mutates any item. Returns placed keys (Placed[]) and all placed
-- boxes ({ item, x, w }[], including spaces).
---@param len integer
---@param inset integer
---@param name string
---@return base.Placed[] keys, { item: base.Key|base.Space, x: integer, w: integer }[] boxes
function Row:place(len, inset, name)
  local gap = self.spacing
  local segs = { { self.left[1], self.left[2] } }
  local prev, over = false, nil
  for _, raw in ipairs(self) do
    if getmetatable(raw) == Gap then
      over = raw
    else
      if prev then
        segs[#segs + 1] = over and { over.w, over.grow } or { gap[1], gap[2] }
      end
      over = nil
      local it, w = unwrap(raw)
      if w then
        segs[#segs + 1] = { w, 0, it }
      else
        local s = it.stretch or 1
        -- A span >= 1 absorbs the (s - 1) internal gaps it spans;
        -- fractional weights < 1 have no internal gaps (never negative).
        segs[#segs + 1] = { gap[1] * max(0, s - 1), s, it }
      end
      prev = true
    end
  end
  segs[#segs + 1] = { self.right[1], self.right[2] }

  local fixed, grow = 0, 0
  for _, s in ipairs(segs) do fixed, grow = fixed + s[1], grow + s[2] end
  local spare = len - 2 * inset - fixed
  if spare < 0 then
    error(("row %s: needs %d px, the strip has %d"):format(name, ceil(fixed), len - 2 * inset), 0)
  end
  if grow == 0 then  -- nothing grows: centre the row
    segs[1][2], segs[#segs][2], grow = 1, 1, 2
  end

  local function snap(e)
    if e * 2 <= len then return floor(e + 0.5) end
    return len - floor(len - e + 0.5)
  end
  local keys, boxes, e = {}, {}, inset
  for _, s in ipairs(segs) do
    local w = s[1] + spare * s[2] / grow
    local it = s[3]
    if it then
      local x0, x1
      if s[2] ~= 0 then
        x0, x1 = snap(e), snap(e + w)
      elseif (e + w / 2) * 2 <= len then
        x0 = snap(e); x1 = x0 + s[1]
      else
        x1 = snap(e + w); x0 = x1 - s[1]
      end
      local pw = x1 - x0
      boxes[#boxes + 1] = { item = it, x = x0, w = pw }
      if is_key(it) then
        keys[#keys + 1] = { key = it, x = x0, w = pw, holds = 0 }
      end
    end
    e = e + w
  end
  return keys, boxes
end

-- Bar: layers of keys, Fn, touch -----------------------------------------

---@class base.Held
---@field placed base.Placed
---@field layer string
---@field inside boolean

---@class base.Bar
---@field specs table<string, base.Key[]|base.Row>  immutable layer specs
---@field layers table<string, base.Placed[]>       placed keys per layer (set at start)
---@field default string
---@field fn string?
---@field current string
---@field held table<integer, base.Held>
---@field held_pool table<integer, base.Held>
---@field dx integer
---@field dy integer
---@field double_fn number?
---@field last_fn number?
---@field inset integer  px kept free at each end for rows (pixel shift)
---@field background integer  0xRRGGBB behind the keys
---@field height integer  strip height (set at start)
local Bar = {}
Bar.__index = Bar

---@param spec { layers: table<string, base.Key[]|base.Row>, default?: string, fn?: string, double_fn?: number,
---  background?: integer }
---@return base.Bar
function M.bar(spec)
  assert(type(spec.layers) == "table", "bar: layers expected")
  assert(spec.background == nil or is_colour(spec.background), "bar: background must be 0xRRGGBB")
  local default = spec.default or next(spec.layers)
  return setmetatable({
    specs = spec.layers, layers = {}, default = default, fn = spec.fn,
    current = default, held = {}, held_pool = {}, dx = 0, dy = 0,
    double_fn = spec.double_fn, last_fn = nil, inset = 0,
    background = spec.background or 0x000000, height = 0,
  }, Bar)
end

-- Validate and sort a list of placed keys by x, refusing overlaps.
---@param name string
---@param placed base.Placed[]
local function check_placed(name, placed)
  table.sort(placed, function(a, b) return a.x < b.x end)
  for i, p in ipairs(placed) do
    local prev = placed[i - 1]
    if prev and p.x < prev.x + prev.w then
      error(("bar: layer %s: %s (x %d) overlaps %s (x %d..%d)"):format(
        name, p.key.label, p.x, prev.key.label, prev.x, prev.x + prev.w - 1), 0)
    end
  end
end

-- Build a Placed[] from a raw list of absolute keys.
---@param name string
---@param raw base.Key[]
---@return base.Placed[]
local function place_abs(name, raw)
  local placed = {}
  for i, k in ipairs(raw) do
    if not is_key(k) then error(("bar: layer %s item %d is not a key"):format(name, i), 0) end
    if type(k.x) ~= "number" or type(k.w) ~= "number" then
      error(("bar: layer %s: %s needs x and w (or put it in a base.row)"):format(name, k.label), 0)
    end
    placed[i] = { key = k, x = k.x, w = k.w, holds = 0 }
  end
  check_placed(name, placed)
  return placed
end

function Bar:validate()
  if not self.specs[self.default] then error("bar: no layer " .. tostring(self.default), 0) end
  if self.fn and not self.specs[self.fn] then error("bar: no layer " .. tostring(self.fn), 0) end
  for name, spec in pairs(self.specs) do
    if getmetatable(spec) == Row then
      (spec --[[@as base.Row]]):validate(name)
    else
      place_abs(name, spec --[[@as base.Key[] ]])
    end
  end
end

---@param len integer
---@param height integer
function Bar:place_all(len, height)
  self.height = height
  for name, spec in pairs(self.specs) do
    local placed
    if getmetatable(spec) == Row then
      placed = (spec --[[@as base.Row]]):place(len, self.inset, name)
      check_placed(name, placed)
    else
      placed = place_abs(name, spec --[[@as base.Key[] ]])
    end
    for _, p in ipairs(placed) do
      if p.key.check then
        local ok, err = pcall(p.key.check, p.key, p.w, height)
        if not ok then error(("bar: layer %s: %s"):format(name, tostring(err)), 0) end
      end
    end
    self.layers[name] = placed
  end
end

---@param p base.Placed
---@param x integer
---@return boolean
local function contains(p, x) return x >= p.x and x < p.x + p.w end

-- Draw the current layer restricted to strip columns rx .. rx+rw-1.
-- Avoids creating a clipped sink when no key straddles the range boundary.
---@param out ljdfr.Sink
---@param rx integer
---@param rw integer
---@param now number
function Bar:draw_range(out, rx, rw, now)
  local bg, dx, dy, h = self.background, self.dx, self.dy, self.height
  out:fill(rx, 0, rw, h, bg)
  local o = nil
  for _, p in ipairs(self.layers[self.current]) do
    local px = p.x + dx
    if px < rx + rw and px + p.w > rx then
      if px >= rx and px + p.w <= rx + rw then
        p.key:draw(out, px, dy, p.w, h, p.holds > 0, now, bg)
      else
        if not o then o = out:clip(rx, rw) end
        p.key:draw(o, px, dy, p.w, h, p.holds > 0, now, bg)
      end
    end
  end
end

---@param out ljdfr.Sink
---@param now number
function Bar:draw(out, now)
  local len = out:size()
  self:draw_range(out, 0, len, now)
end

-- Move everything by (dx, dy); redraws if that changes anything.
---@param dx integer
---@param dy integer
---@param out ljdfr.Sink
---@param now number
function Bar:shift(dx, dy, out, now)
  if dx == self.dx and dy == self.dy then return end
  self.dx, self.dy = dx, dy
  self:draw(out, now)
end

-- Tell the showing layer's keys the bar has just lit up.
---@param now number
---@param out ljdfr.Sink
function Bar:woke(now, out)
  local dx, dy, h, bg = self.dx, self.dy, self.height, self.background
  for _, p in ipairs(self.layers[self.current]) do
    if p.key.woke then p.key:woke(now, out, p.x + dx, dy, p.w, h, p.holds > 0, bg) end
  end
end

-- Apply an Fn event to layer selection; returns whether the showing layer changed.
---@param ev ljdfr.Event
---@param out ljdfr.Sink
---@return boolean changed
function Bar:apply_fn(ev, out)
  if ev.down and self.fn and self.double_fn and self.double_fn > 0 then
    if self.last_fn and (ev.now - self.last_fn) * 1000 < self.double_fn then
      self.default, self.fn = self.fn, self.default
      out:debug("double Fn: %s now rests", self.default)
    end
    self.last_fn = ev.now
  end
  local target = (ev.down and self.fn) or self.default
  if target == self.current then return false end
  self.current = target
  out:debug("layer %s", target)
  return true
end

-- Reference-counted press/release on a placed key (two fingers on one key
-- keep it held until both leave).
---@param h base.Held
---@param down boolean
---@param out ljdfr.Sink
---@param now number
function Bar:set(h, down, out, now)
  local p = h.placed
  local k = p.key
  if down then
    p.holds = p.holds + 1
    if p.holds ~= 1 then return end
  else
    if p.holds <= 0 then return end
    p.holds = p.holds - 1
    if p.holds ~= 0 then return end
  end
  if h.layer == self.current then
    k:draw(out, p.x + self.dx, self.dy, p.w, self.height, down, now, self.background)
  end
  out:keys(k.chord, down)
  out:debug("key %s %s (%s)", k.label, down and "down" or "up", k.chord.label)
end

---@return number?
function Bar:next_wake()
  local layer = self.layers[self.current]
  if not layer then return nil end
  local t = nil
  for _, p in ipairs(layer) do
    if p.key.next_wake then t = M.soonest(t, p.key:next_wake()) end
  end
  return t
end

---@param ev ljdfr.Event
---@param out ljdfr.Sink
function Bar:handle_touch(ev, out)
  local slot = ev.slot
  local h = self.held[slot]
  if ev.phase == "down" then
    if h then
      self.held[slot] = nil
      if h.inside then self:set(h, false, out, ev.now) end
    end
    for _, p in ipairs(self.layers[self.current]) do
      if contains(p, ev.x) then
        local rec = self.held_pool[slot]
        if not rec then rec = {}; self.held_pool[slot] = rec end
        rec.placed, rec.layer, rec.inside = p, self.current, true
        self.held[slot] = rec
        self:set(rec, true, out, ev.now)
        break
      end
    end
  elseif h and ev.phase == "move" then
    -- A finger from a previous layer may release on slide-off, never re-press
    -- a hidden key while another layer is showing.
    local inside = h.layer == self.current and contains(h.placed, ev.x)
    if inside ~= h.inside then
      h.inside = inside
      self:set(h, inside, out, ev.now)
    end
  elseif h and ev.phase == "up" then
    self.held[slot] = nil
    if h.inside then self:set(h, false, out, ev.now) end
  end
end

---@param now number
---@param out ljdfr.Sink
function Bar:tick(now, out)
  local dx, dy, h, bg = self.dx, self.dy, self.height, self.background
  for _, p in ipairs(self.layers[self.current]) do
    if p.key.tick then p.key:tick(now, out, p.x + dx, dy, p.w, h, p.holds > 0, bg) end
  end
end

-- Power: backlight policy (after tiny-dfr's BacklightManager) ------------

---@class base.Power
---@field dim_after number
---@field off_after number
---@field adaptive boolean
---@field max integer
---@field level integer?
---@field lid_closed boolean
---@field last_active number
---@field fraction number?
---@field panel_at number?
---@field state string?
---@field source string?
---@field woke boolean  set when the level goes from 0 to lit; Root clears it
local Power = {}
Power.__index = Power

local PANEL_EVERY = 10

---@param cfg? { dim?: number, off?: number, adaptive?: boolean }
---@return base.Power
function M.power(cfg)
  cfg = cfg or {}
  local dim_after = cfg.dim ~= nil and cfg.dim or 30
  local off_after = cfg.off ~= nil and cfg.off or 60
  assert(is_finite(dim_after) and dim_after > 0, "power: dim must be > 0")
  assert(is_finite(off_after) and off_after >= dim_after, "power: off must be >= dim")
  return setmetatable({
    dim_after = dim_after, off_after = off_after,
    adaptive = cfg.adaptive ~= false,
    max = 1, level = nil, lid_closed = false, last_active = 0,
    fraction = nil, panel_at = nil, state = nil, source = nil, woke = false,
  }, Power)
end

function Power:is_off() return self.level == 0 end

function Power:active_level()
  if not self.adaptive or not self.fraction then return self.max end
  local level = ceil(math.sqrt(self.fraction) * self.max)
  return max(1, min(self.max, level))
end

-- Target level and the state that gives it: "lid", "active", "dim", "off".
-- Uses the same `last_active + duration` expressions as next_wake() so IEEE-754
-- rounding between wake time and state transition is strictly consistent.
---@param now number
---@return integer level, string state
function Power:target(now)
  if self.lid_closed then return 0, "lid" end
  if now < self.last_active + self.dim_after then return self:active_level(), "active" end
  if now < self.last_active + self.off_after then return min(1, self.max), "dim" end
  return 0, "off"
end

-- Pure declarative deadline in the tropical min-monoid (nil = never).
---@return number?
function Power:next_wake()
  if self.lid_closed or self.state == "off" or self.state == nil then return nil end
  if self.state == "dim" then return self.last_active + self.off_after end
  local dim_at = self.last_active + self.dim_after
  if self.adaptive and self.panel_at then
    return min(dim_at, self.panel_at + PANEL_EVERY)
  end
  return dim_at
end

---@param now number
---@param out ljdfr.Sink
function Power:update(now, out)
  local want, state = self:target(now)
  if state == "active" and self.adaptive and (not self.panel_at or now >= self.panel_at + PANEL_EVERY) then
    self.fraction, self.panel_at = out:panel(), now
    want = self:active_level()
  end
  local woke = state == "active" and self.state ~= nil and self.state ~= "active"
  local prev_state = self.state
  self.state = state
  if want ~= self.level then
    local why
    if state ~= "active" then why = state
    elseif woke then why = prev_state == "lid" and "lid opened" or ("input: " .. tostring(self.source))
    elseif self.adaptive and self.fraction then why = ("panel %d%%"):format(floor(100 * self.fraction + 0.5))
    else why = "active" end
    out:log("backlight %s -> %d (%s)", tostring(self.level), want, why)
    out:backlight(want)
    if self.level == 0 and want > 0 then self.woke = true end
    self.level = want
  end
  out:activity_late(state == "active")
end

---@param ev ljdfr.Event
---@param out ljdfr.Sink
function Power:handle(ev, out)
  local t, now = ev.type, ev.now
  if t == "start" then
    self.max = ev.backlight_max or 1
    self.level = ev.backlight
    self.lid_closed = ev.lid and true or false
    self.last_active = now
    out:log("power: dim after %ds, off after %ds, %s", self.dim_after, self.off_after,
      self.adaptive and "following the panel" or "not adaptive")
  elseif t == "touch" then
    self.last_active, self.source = now, "Touch Bar"
  elseif t == "activity" or t == "fn" then
    self.last_active, self.source = now, ev.source or "keyboard"
  elseif t == "lid" then
    local closed = ev.closed and true or false
    if closed ~= self.lid_closed then
      self.lid_closed = closed
      out:log("lid %s", closed and "closed" or "open")
      if not closed then self.last_active = now end
    end
  elseif t ~= "tick" then
    return
  end
  self:update(now, out)
end

-- Pixel shift ----------------------------------------------------------------

---@class base.Shift
---@field progress integer
---@field dir integer
---@field phase integer
---@field next_at number
local Shift = {}
Shift.__index = Shift

local SHIFT_W, SHIFT_H = 22, 4
local HALF_W, HALF_H = 11, 2
local SHIFT_EVERY, SHIFT_END_WAIT = 14, 64

---@return base.Shift
function M.shift()
  return setmetatable({ progress = 0, dir = 1, phase = 0, next_at = 0 }, Shift)
end

---@param now number
function Shift:start(now)
  self.progress = floor(now * 1000) % SHIFT_W
  self.phase = floor(now * 7919) % (SHIFT_H * 2)
  self.dir = 1
  self.next_at = now + SHIFT_EVERY
end

---@return integer dx, integer dy
function Shift:offset()
  local y = (self.progress + self.phase) % (SHIFT_H * 2)
  if y > SHIFT_H then y = SHIFT_H * 2 - y end
  return self.progress - HALF_W, y - HALF_H
end

---@param now number
function Shift:step(now)
  self.progress = self.progress + self.dir
  if self.progress <= 0 or self.progress >= SHIFT_W then
    self.dir = -self.dir
    self.next_at = now + SHIFT_END_WAIT
  else
    self.next_at = now + SHIFT_EVERY
  end
end

---@return number
function Shift:next_wake() return self.next_at end

-- Root -----------------------------------------------------------------

---@class base.Root: ljdfr.Component
---@field power base.Power
---@field bar base.Bar
---@field shift base.Shift?
---@field waking table<integer, boolean>
---@field on_woke? fun(now: number, out: ljdfr.Sink)  optional transition override (e.g. tte)
---@field on_layer? fun(now: number, out: ljdfr.Sink)  optional layer-switch draw override (e.g. tte)
local Root = {}
Root.__index = Root

---@class base.Spec
---@field layers? table<string, base.Key[]|base.Row>
---@field default? string
---@field fn? string
---@field background? integer  0xRRGGBB behind the keys (default black)
---@field power? { dim?: number, off?: number, adaptive?: boolean }
---@field pixel_shift? boolean
---@field double_fn? number
---@field opts? table

---@param spec? base.Spec
---@return base.Root
function M.new(spec)
  spec = spec or {}
  local power = {}
  for k, v in pairs(spec.power or {}) do power[k] = v end
  local opts = spec.opts or {}
  for k, v in pairs(opts.power or {}) do power[k] = v end
  local pixel_shift = spec.pixel_shift
  if opts.pixel_shift ~= nil then pixel_shift = opts.pixel_shift end
  local double_fn = spec.double_fn
  if opts.double_fn ~= nil then double_fn = opts.double_fn end
  local bar = M.bar{
    layers = spec.layers or {}, default = spec.default, fn = spec.fn,
    double_fn = double_fn, background = spec.background,
  }
  if pixel_shift then bar.inset = HALF_W end
  return setmetatable({
    power = M.power(power),
    bar = bar,
    shift = pixel_shift and M.shift() or nil,
    waking = {},
    on_woke = nil,
    on_layer = nil,
  }, Root)
end

---@param now number
---@param out ljdfr.Sink
function Root:shift_tick(now, out)
  local s = self.shift
  if not s or self.power:is_off() then return end
  if now >= s.next_at then
    s:step(now)
    local dx, dy = s:offset()
    out:debug("pixel shift: x %+d, y %+d", dx, dy)
    self.bar:shift(dx, dy, out, now)
  end
end

function Root:validate() self.bar:validate() end

---@param out ljdfr.Sink
---@param now? number
function Root:redraw(out, now) self.bar:draw(out, now or 0) end

---@return number?
function Root:next_wake()
  local t = self.power:next_wake()
  if not self.power:is_off() then
    t = M.soonest(t, self.bar:next_wake())
    if self.shift then t = M.soonest(t, self.shift:next_wake()) end
  end
  return t
end

---@param now number
---@param out ljdfr.Sink
function Root:woke_tick(now, out)
  if self.power.woke then
    self.power.woke = false
    if self.on_woke then self.on_woke(now, out) else self.bar:woke(now, out) end
  end
end

---@param ev ljdfr.Event
---@param out ljdfr.Sink
function Root:handle(ev, out)
  local t = ev.type
  if t == "touch" then
    local dark = self.power:is_off()
    self.power:handle(ev, out)
    if ev.phase == "down" and dark then
      self.waking[ev.slot] = true
      if not self.power:is_off() then out:debug("touch wakes the backlight") end
    elseif self.waking[ev.slot] then
      if ev.phase == "up" then self.waking[ev.slot] = nil end
    else
      self.bar:handle_touch(ev, out)
    end
    self:shift_tick(ev.now, out)
    -- Plain call (not tail call): avoids LuaJIT "NYI: return to lower frame".
    self:woke_tick(ev.now, out)
    return
  end

  if t == "start" then
    self.power:handle(ev, out)
    if self.shift then
      self.shift:start(ev.now)
      self.bar.dx, self.bar.dy = self.shift:offset()
      out:log("pixel shift: x %+d, y %+d", self.bar.dx, self.bar.dy)
    end
    local len, height = out:size()
    self.bar:place_all(len, height)
    self.bar.current = (ev.fn and self.bar.fn) or self.bar.default
    if ev.fn and self.bar.fn then out:debug("layer %s (Fn held at start)", self.bar.current) end
    if not self.power:is_off() then
      self.power.woke = false
      if self.on_woke then
        self.on_woke(ev.now, out)
      else
        self.bar:draw(out, ev.now)
        self.bar:woke(ev.now, out)
      end
    else
      self.bar:draw(out, ev.now)
    end
    self:shift_tick(ev.now, out)
    return
  end

  if t == "fn" then
    self.power:handle(ev, out)
    local changed = self.bar:apply_fn(ev, out)
    self:shift_tick(ev.now, out)
    if self.power.woke then
      self.power.woke = false
      if self.on_woke then
        self.on_woke(ev.now, out)
      else
        if changed then self.bar:draw(out, ev.now) end
        self.bar:woke(ev.now, out)
      end
    elseif changed then
      if self.on_layer and not self.power:is_off() then
        self.on_layer(ev.now, out)
      else
        self.bar:draw(out, ev.now)
      end
    end
    return
  end

  self.power:handle(ev, out)
  if t == "tick" and not self.power:is_off() then
    self.bar:tick(ev.now, out)
  end
  self:shift_tick(ev.now, out)
  self:woke_tick(ev.now, out)
end

return M
