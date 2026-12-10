-- Omarchy: Apple's Touch Bar layout in Omarchy's look.
--
-- Built on base with buttons (a face and an icon) laid out by base.row:
--   media (Fn up)   the Omarchy menu key (About logo + wake sheen), then
--                   Apple's groups: brightness, keyboard light, media, volume
--   fkeys (Fn held) F1..F12 filling the strip, 16 px apart
--
-- Options in opts passed to new(opts):
--   sheen_repeat = true|false  repeat the About sheen every 4 s while lit
--                              (default false: play once per wake)
local base = import("base")
local look = import("omarchy-assets")
local text = import("text")

local M = {}

M.look = look

---@param name string
---@param keys string[]
---@param w? integer
---@return base.Button
function M.button(name, keys, w)
  local icon = look.icons[name]
  assert(icon, "omarchy: no icon " .. tostring(name))
  return base.button{ face = look.face, glyph = icon, keys = keys, label = name, w = w }
end

local MENU_W, KEY_W, GAP = 68, 144, 16

-- The logo key ------------------------------------------------------------
--
-- The sheen crosses the logo at 40 fps (1/40 = 0.025 s/frame), leaning
-- SLANT chars/row (45 degrees for 1x2 cells). Frame index is computed by
-- exact multiplication `floor((now - started) * FPS + 1e-9)` both in draw()
-- and tick(), and next_wake() declares `started + (frame + 1) / FPS` (or
-- `resting`), so layer switches and missed ticks can never freeze or drift it.
local SLANT, HALF, FPS, REST = 2, 2, 40, 8 * 0.5
local FRAME = 1 / FPS

---@param cols integer
---@param rows integer
---@param centre integer?
---@param row integer
---@return integer first, integer last
local function band_of(cols, centre, row)
  if not centre then return 0, -1 end
  local at = centre - row * SLANT
  return math.max(at - HALF, 0), math.min(at + HALF, cols - 1)
end

local function centre_of(cols, rows, n)
  local c = n - HALF
  return c, c > cols + rows * SLANT + HALF
end

-- Draw columns a..b of `row` in `colour` on `bg`, unless they hold no ink.
local function draw_run(self, out, gx, gy, row, a, b, colour, bg)
  if a > b or self.ink[row][b + 1] == self.ink[row][a] then return end
  local cw, ch, s = self.cw, self.ch, self.sprite
  out:mask(s.image, gx + a * cw, gy + row * ch, colour, bg,
    s.sx + a * cw, s.sy + row * ch, (b - a + 1) * cw, ch)
end

-- Advance sweep state to `now`; returns centre (nil if inactive/done).
local function advance_state(self, now)
  if self.resting and now >= self.resting then
    self.started, self.frame, self.resting = now, -1, nil
  end
  if not self.started then return nil end
  local n = math.floor((now - self.started) * FPS + 1e-9)
  if n < 0 then n = 0 end
  local centre, done = centre_of(self.cols, self.rows, n)
  self.frame = n
  if done then
    self.started = nil
    self.resting = self.again and (now + REST) or nil
    return nil
  end
  return centre
end

local function logo_draw(self, out, x, y, w, h, active, now, bg)
  out:fill(x, y, w, h, bg)
  local s = self.sprite
  local gx = x + math.floor((w - s.w) / 2)
  local gy = y + math.floor((h - s.h) / 2)
  self.fg = active and look.about_colors.pressed or look.about_colors.logo
  out:mask(s.image, gx, gy, self.fg, bg, s.sx, s.sy, s.w, s.h)
  local centre = advance_state(self, now)
  self.shown = centre
  if centre then
    for row = 0, self.rows - 1 do
      local a, b = band_of(self.cols, centre, row)
      draw_run(self, out, gx, gy, row, a, b, look.about_colors.glint, bg)
    end
  end
end

local function logo_move_band(self, out, gx, gy, centre, bg)
  local glint, fg, cols = look.about_colors.glint, self.fg, self.cols
  for row = 0, self.rows - 1 do
    local a0, b0 = band_of(cols, self.shown, row)
    local a1, b1 = band_of(cols, centre, row)
    draw_run(self, out, gx, gy, row, a0, math.min(b0, a1 - 1), fg, bg)
    draw_run(self, out, gx, gy, row, math.max(a0, b1 + 1), b0, fg, bg)
    draw_run(self, out, gx, gy, row, a1, math.min(b1, a0 - 1), glint, bg)
    draw_run(self, out, gx, gy, row, math.max(a1, b0 + 1), b1, glint, bg)
  end
  self.shown = centre
end

local function logo_check(self, w, h)
  if self.sprite.w > w or self.sprite.h > h then
    error(("menu: the About logo is %dx%d px, the key %dx%d"):format(self.sprite.w, self.sprite.h, w, h), 0)
  end
end

local function logo_tick(self, now, out, x, y, w, h, _active, bg)
  if self.resting then
    if now < self.resting then return end
    self.started, self.frame, self.resting = now, -1, nil
  end
  if not self.started then return end
  local n = math.floor((now - self.started) * FPS + 1e-9)
  if now >= self.started + (self.frame + 1) * FRAME and n <= self.frame then n = self.frame + 1 end
  if n < 0 then n = 0 end
  if n == self.frame then return end
  self.frame = n
  local centre, done = centre_of(self.cols, self.rows, n)
  if done then
    self.started = nil
    self.resting = self.again and (now + REST) or nil
    centre = nil
  end
  local s = self.sprite
  local gx = x + math.floor((w - s.w) / 2)
  local gy = y + math.floor((h - s.h) / 2)
  logo_move_band(self, out, gx, gy, centre, bg)
end

local function logo_woke(self, now, out, x, y, w, h, active, bg)
  self.started, self.frame, self.resting = now, -1, nil
  logo_tick(self, now, out, x, y, w, h, active, bg)
end

local function logo_next_wake(self)
  if self.started then return self.started + (self.frame + 1) * FRAME end
  return self.resting
end

---@param keys string[]
---@param w integer
---@param sheen_repeat? boolean
---@return base.Key
function M.logo_key(keys, w, sheen_repeat)
  local lines, cols = look.about, 0
  local ink = {}
  for row, l in ipairs(lines) do
    local pre, n, col, i = { [0] = 0 }, 0, 0, 1
    while i <= #l do
      local cp
      cp, i = text.decode(l, i)
      if cp ~= 0x20 then n = n + 1 end
      col = col + 1
      pre[col] = n
    end
    ink[row - 1], cols = pre, math.max(cols, col)
  end
  for _, pre in pairs(ink) do
    for c = #pre + 1, cols do pre[c] = pre[c - 1] end
  end
  local sprite = look.about_image
  local k = base.key{
    w = w, keys = keys, label = "menu",
    draw = logo_draw, check = logo_check,
    woke = logo_woke, tick = logo_tick, next_wake = logo_next_wake,
  } --[[@as any]]
  k.ink, k.sprite, k.cols, k.rows = ink, sprite, cols, #lines
  k.cw, k.ch = math.floor(sprite.w / cols), math.floor(sprite.h / #lines)
  k.fg, k.shown, k.started, k.frame, k.resting = look.about_colors.logo, nil, nil, -1, nil
  k.again = sheen_repeat and true or false
  -- Colour character (col, row) shows as drawn, for tests.
  function k:colour(col, row)
    local a, b = band_of(self.cols, self.shown, row)
    return (col >= a and col <= b) and look.about_colors.glint or self.fg
  end
  return k
end

---@param sheen_repeat? boolean
function M.media(sheen_repeat)
  local b = M.button
  return base.groups{
    key_w = KEY_W, gap = GAP,
    margin_right = MENU_W + GAP,
    look.about and M.logo_key({ "KEY_LEFTMETA", "KEY_SPACE" }, MENU_W, sheen_repeat)
      or b("menu", { "KEY_LEFTMETA", "KEY_SPACE" }, MENU_W),
    base.gap(GAP),
    { b("brightness_down", { "KEY_BRIGHTNESSDOWN" }), b("brightness_up", { "KEY_BRIGHTNESSUP" }) },
    { b("kb_brightness_down", { "KEY_KBDILLUMDOWN" }), b("kb_brightness_up", { "KEY_KBDILLUMUP" }) },
    { b("previous", { "KEY_PREVIOUSSONG" }), b("play", { "KEY_PLAYPAUSE" }), b("next", { "KEY_NEXTSONG" }) },
    { b("mute", { "KEY_MUTE" }), b("volume_down", { "KEY_VOLUMEDOWN" }), b("volume_up", { "KEY_VOLUMEUP" }) },
  }
end

function M.fkeys()
  local row = { gap = GAP }
  for i = 1, 12 do row[i] = M.button("f" .. i, { "KEY_F" .. i }) end
  return base.row(row)
end

function M.new(opts)
  opts = opts or {}
  return base.new{
    opts = opts,
    default = "media",  -- Fn released
    fn = "fkeys",       -- Fn held
    layers = { media = M.media(opts.sheen_repeat), fkeys = M.fkeys() },
  }
end

return M
