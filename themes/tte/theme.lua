-- tte: build the bar up on screen the way TerminalTextEffects (tte)
-- builds text: decrypt, rain, middleout, and open (on Fn switch).
--
-- Composes with base.Root via explicit hooks (root.on_woke, root.on_layer)
-- and base.soonest for declarative next_wake(), with zero monkey-patching
-- and zero per-frame allocations.
local base = import("base")
local text = import("text")
local atlas = import("atlas-jetbrainsmono-14x33")

local M = {}

M.defaults = {
  effect = "random",     -- "decrypt", "rain", "middleout", or "random"
  fn_effect = "open",    -- "open": the row Fn switches to opens; false: at once
  fps = 60,              -- frames per second asked for
  speed = 1,             -- > 1 plays faster
  repeat_every = false,  -- seconds: play another build that long after one ends
  log = true,            -- log each finished build: frames, fps, longest gap
}

local floor, min = math.floor, math.min

local function is_colour(c) return type(c) == "number" and c - c == 0 and c >= 0 and c <= 0xffffff and c % 1 == 0 end

-- Random numbers (Park-Miller, exact in doubles and 64-bit ints) -----------

---@class tte.Rng
---@field s integer
local Rng = {}
Rng.__index = Rng

---@param seed number
---@return tte.Rng
function M.rng(seed)
  local r = setmetatable({ s = 1 }, Rng)
  r:seed(seed)
  return r
end

---@param n number
function Rng:seed(n) self.s = floor(n) % 2147483646 + 1 end

---@return number
function Rng:next()
  self.s = self.s * 16807 % 2147483647
  return (self.s - 1) / 2147483646
end

---@param n integer
---@return integer
function Rng:int(n) return floor(self:next() * n) end

---@param a number
---@param b number
---@return number
function Rng:range(a, b) return a + (b - a) * self:next() end

-- Glyphs for decrypt -------------------------------------------------------

local GX, GY = {}, {}

do
  local function add(first, last, step)
    for cp = first, last, step or 1 do
      local c, w = text.find(atlas, cp)
      if c and w == 1 then
        GX[#GX + 1] = (c % atlas.cols) * atlas.w
        GY[#GY + 1] = floor(c / atlas.cols) * atlas.h
      end
    end
  end
  add(0x21, 0x7E)          -- keyboard
  add(0x2591, 0x2593)      -- shades
  add(0x2596, 0x259F)      -- quadrants
  add(0x2500, 0x254B, 3)   -- box drawing
  add(0x2801, 0x28FF, 5)   -- Braille
end
local NGLYPHS = #GX

-- The stage: one build at a time -------------------------------------------

local HIDDEN, SHOWN, DONE = 0, 1, 2

---@class tte.Colors
---@field accent integer
---@field glint integer
---@field dim integer
---@field cipher integer[]
---@field rain integer[]

---@class tte.Effect
---@field name string
---@field cell_w? integer
---@field fn? boolean
---@field begin fun(st: tte.Stage, rng: tte.Rng)
---@field frame fun(st: tte.Stage, t: number, now: number, out: ljdfr.Sink): boolean

---@class tte.Stage
---@field bar base.Bar
---@field colors tte.Colors
---@field settings table
---@field rng tte.Rng
---@field effect tte.Effect?
---@field started number
---@field last number
---@field next_at number?
---@field frames integer
---@field gap number
---@field wake boolean
---@field next_repeat number|false
---@field pick integer
---@field len integer
---@field height integer
---@field cw integer
---@field n integer
---@field a number[]
---@field r number[]
---@field nx number[]
---@field g integer[]
---@field c integer[]
---@field state integer[]
---@field half integer
---@field dx integer
---@field dy integer
local Stage = {}
Stage.__index = Stage

---@param bar base.Bar
---@param colors tte.Colors
---@param settings table
---@return tte.Stage
local function stage(bar, colors, settings)
  return setmetatable({
    bar = bar, colors = colors, settings = settings, rng = M.rng(1),
    effect = nil, started = 0, last = 0, next_at = nil, frames = 0, gap = 0,
    wake = false, next_repeat = false, pick = 0,
    len = 0, height = 0, cw = 1, n = 0, a = {}, r = {}, nx = {}, g = {}, c = {}, state = {}, half = 0,
    dx = 0, dy = 0,
  }, Stage)
end

-- Draw the bar in columns x .. x+w-1 via Bar's explicit draw_range morphism.
---@param out ljdfr.Sink
---@param x integer
---@param w integer
---@param now number
function Stage:show(out, x, w, now)
  self.bar:draw_range(out, x, w, now)
end

-- Reveal every cell whose time (r) has come, one contiguous run at a time.
---@param out ljdfr.Sink
---@param t number
---@param now number
---@return integer
function Stage:reveal_due(out, t, now)
  local r, state, cw, n = self.r, self.state, self.cw, self.n
  local first, left = nil, 0
  for i = 0, n - 1 do
    if state[i] ~= DONE and t >= r[i] then
      state[i] = DONE
      if not first then first = i end
    else
      if first then self:show(out, first * cw, (i - first) * cw, now); first = nil end
      if state[i] ~= DONE then left = left + 1 end
    end
  end
  if first then self:show(out, first * cw, (n - first) * cw, now) end
  return left
end

---@param effect tte.Effect
---@param now number
---@param out ljdfr.Sink
---@param wake boolean
function Stage:begin(effect, now, out, wake)
  local len, height = out:size()
  self.len, self.height = len, height
  self.effect, self.started, self.last, self.next_at = effect, now, now, nil
  self.frames, self.gap = 0, 0
  self.wake, self.next_repeat = wake, false
  self.dx, self.dy = self.bar.dx, self.bar.dy
  self.cw = effect.cell_w or len
  self.n = floor((len + self.cw - 1) / self.cw)
  self.rng:seed(now * 1000 + 1)
  out:fill(0, 0, len, height, 0x000000)
  effect.begin(self, self.rng)
  self:frame(now, out)
end

---@param now number
---@param out ljdfr.Sink
---@param wake boolean
function Stage:play(now, out, wake)
  local name = self.settings.effect
  if name == "random" then
    local n = #M.builds
    self.rng:seed(now * 1000)
    local i
    if self.pick == 0 then i = self.rng:int(n) + 1
    else
      i = self.rng:int(n - 1) + 1
      if i >= self.pick then i = i + 1 end
    end
    self.pick, name = i, M.builds[i]
  end
  self:begin(M.effects[name], now, out, wake)
end

---@param now number
---@param out ljdfr.Sink
function Stage:frame(now, out)
  local gap = now - self.last
  if gap > self.gap then self.gap = gap end
  self.last, self.frames = now, self.frames + 1
  local e = self.effect --[[@as tte.Effect]]
  if e.frame(self, (now - self.started) * self.settings.speed, now, out) then
    self:done(now, out, true, false)
  else
    self.next_at = now + 1 / self.settings.fps
  end
end

---@param now number
---@param out ljdfr.Sink
function Stage:tick(now, out)
  if self.next_at and now < self.next_at then return end
  self:frame(now, out)
end

-- End the build. complete: the effect finished on its own. redraw_bar: draw
-- the bar now (false when complete, or when the caller already/will redraw).
---@param now number
---@param out ljdfr.Sink
---@param complete boolean
---@param redraw_bar boolean
function Stage:done(now, out, complete, redraw_bar)
  local e = self.effect --[[@as tte.Effect]]
  self.effect, self.next_at = nil, nil
  if redraw_bar then self.bar:draw(out, now) end
  local s = self.settings
  if complete and s.log then
    local secs = now - self.started
    out:log("tte %s: %d frames in %.2f s (%.0f fps), longest gap %.0f ms", e.name, self.frames, secs,
      secs > 0 and (self.frames - 1) / secs or 0, self.gap * 1000)
  end
  if self.wake then
    self.wake = false
    self.bar:woke(now, out)
  end
  if complete and s.repeat_every and not e.fn then
    self.next_repeat = now + s.repeat_every
  end
end

function Stage:abort()
  self.effect, self.next_at, self.wake, self.next_repeat = nil, nil, false, false
end

---@return number?
function Stage:next_wake()
  if self.effect then return self.next_at end
  return self.next_repeat or nil
end

-- Effects ------------------------------------------------------------------

---@param x number
---@return number
local function ease(x) x = 1 - x; return 1 - x * x * x end

---@type table<string, tte.Effect>
M.effects = {}

local TYPING = 0.35
M.effects.decrypt = {
  name = "decrypt", cell_w = atlas.w,
  begin = function(st, rng)
    for i = 0, st.n - 1 do
      st.a[i] = rng:range(0, TYPING)
      st.r[i] = rng:range(0.55, 1.25)
      st.nx[i] = st.a[i]
      st.state[i] = HIDDEN
    end
  end,
  frame = function(st, t, now, out)
    local left = st:reveal_due(out, t, now)
    local y, cw, rng = floor((st.height - atlas.h) / 2), st.cw, st.rng
    local cipher, ncipher = st.colors.cipher, #st.colors.cipher
    for i = 0, st.n - 1 do
      if st.state[i] ~= DONE and t >= st.nx[i] then
        local k = rng:int(NGLYPHS) + 1
        local fg = t < TYPING and st.colors.dim or cipher[rng:int(ncipher) + 1]
        out:mask(atlas.image, i * cw, y, fg, 0x000000, GX[k], GY[k], cw, atlas.h)
        st.state[i] = SHOWN
        st.nx[i] = t + rng:range(0.03, 0.1)
      end
    end
    return left == 0
  end,
}

local DROP, HEAD, TAIL = 14, 4, 10
M.effects.rain = {
  name = "rain", cell_w = 8,
  begin = function(st, rng)
    local ncolors = #st.colors.rain
    for i = 0, st.n - 1 do
      st.a[i] = rng:range(0, 0.6)
      st.nx[i] = rng:range(0.16, 0.32)
      st.r[i] = st.a[i] + st.nx[i]
      st.g[i] = -1000
      st.c[i] = rng:int(ncolors - 1) + 2
      st.state[i] = HIDDEN
    end
  end,
  frame = function(st, t, now, out)
    local left = st:reveal_due(out, t, now)
    local h, cw, colors = st.height, st.cw, st.colors
    for i = 0, st.n - 1 do
      if st.state[i] ~= DONE and t >= st.a[i] then
        local y = floor((t - st.a[i]) / st.nx[i] * (h + DROP)) - DROP
        if y ~= st.g[i] then
          st.g[i] = y
          local x = i * cw
          out:fill(x, 0, cw, h, 0x000000)
          out:fill(x + 1, y - TAIL, cw - 2, TAIL, colors.rain[1])
          out:fill(x + 1, y, cw - 2, DROP - HEAD, colors.rain[st.c[i]])
          out:fill(x + 1, y + DROP - HEAD, cw - 2, HEAD, colors.glint)
          st.state[i] = SHOWN
        end
      end
    end
    return left == 0
  end,
}

---@param st tte.Stage
---@param out ljdfr.Sink
---@param f number
---@param now number
local function open(st, out, f, now)
  local len, h = st.len, st.height
  local mid = floor(h / 2)
  local o = min(floor(mid * f + 0.5), mid - 1)
  st.bar:draw(out, now)
  out:fill(0, 0, len, mid - o - 1, 0x000000)
  out:fill(0, mid + o + 1, len, h - mid - o - 1, 0x000000)
  out:fill(0, mid - o - 1, len, 1, st.colors.glint)
  out:fill(0, mid + o, len, 1, st.colors.glint)
end

local LINE, OPEN, TIP = 0.32, 0.22, 8
M.effects.middleout = {
  name = "middleout",
  begin = function(st) st.half = 0 end,
  frame = function(st, t, now, out)
    if t < LINE then
      local c, y = floor(st.len / 2), floor(st.height / 2) - 1
      local half, was = floor(c * ease(t / LINE)), st.half
      local accent, glint = st.colors.accent, st.colors.glint
      if was > 0 then
        out:fill(c - was, y, TIP, 2, accent)
        out:fill(c + was - TIP, y, TIP, 2, accent)
      end
      out:fill(c - half, y, half - was, 2, accent)
      out:fill(c + was, y, half - was, 2, accent)
      out:fill(c - half, y, min(TIP, half), 2, glint)
      out:fill(c + half - min(TIP, half), y, min(TIP, half), 2, glint)
      st.half = half
      return false
    end
    local p = (t - LINE) / OPEN
    if p >= 1 then st.bar:draw(out, now); return true end
    open(st, out, ease(p), now)
    return false
  end,
}

local FN_OPEN = 0.14
M.effects.open = {
  name = "open", fn = true,
  begin = function() end,
  frame = function(st, t, now, out)
    local p = t / FN_OPEN
    if p >= 1 then st.bar:draw(out, now); return true end
    open(st, out, ease(p), now)
    return false
  end,
}

M.builds = { "decrypt", "rain", "middleout" }

-- The wrapped root ---------------------------------------------------------

---@class tte.Root: ljdfr.Component
---@field inner base.Root
---@field bar base.Bar
---@field power base.Power
---@field stage tte.Stage
local Root = {}
Root.__index = Root

---@param given table?
---@return table
local function settings_of(given)
  local s = {}
  for k, v in pairs(M.defaults) do s[k] = v end
  for k, v in pairs(given or {}) do
    if M.defaults[k] == nil then error("tte: unknown setting " .. tostring(k), 3) end
    s[k] = v
  end
  if s.effect ~= "random" and not (M.effects[s.effect] and not M.effects[s.effect].fn) then
    error("tte: effect must be random, " .. table.concat(M.builds, ", "), 3)
  end
  if s.fn_effect and not M.effects[s.fn_effect] then error("tte: unknown fn_effect " .. tostring(s.fn_effect), 3) end
  if type(s.fps) ~= "number" or s.fps - s.fps ~= 0 or s.fps < 1 or s.fps > 240 then
    error("tte: fps must be 1..240", 3)
  end
  if type(s.speed) ~= "number" or s.speed - s.speed ~= 0 or s.speed <= 0 then
    error("tte: speed must be > 0", 3)
  end
  if s.repeat_every and (type(s.repeat_every) ~= "number" or s.repeat_every - s.repeat_every ~= 0
      or s.repeat_every <= 0) then
    error("tte: repeat_every must be false or seconds > 0", 3)
  end
  return s
end

---@class tte.Spec
---@field settings? table  see M.defaults
---@field colors { palette: table<integer, integer>, accent: integer, glint: integer }  palette: ANSI 0..15

-- Wrap the root of a theme built on base (base.new's result).
---@param root base.Root
---@param spec tte.Spec
---@return tte.Root
function M.wrap(root, spec)
  assert(type(root) == "table" and root.bar and root.power, "tte.wrap: the root of a theme built on base expected")
  assert(type(spec) == "table" and type(spec.colors) == "table", "tte.wrap: colors expected")
  local p = assert(spec.colors.palette, "tte.wrap: colors.palette expected (ANSI 0..15)")
  assert(is_colour(spec.colors.accent), "tte.wrap: colors.accent 0xRRGGBB expected")
  assert(is_colour(spec.colors.glint), "tte.wrap: colors.glint 0xRRGGBB expected")
  for _, idx in ipairs({ 2, 4, 6, 8, 10, 12, 14 }) do
    assert(is_colour(p[idx]), "tte.wrap: palette[" .. idx .. "] 0xRRGGBB expected")
  end
  ---@type tte.Colors
  local colors = {
    accent = spec.colors.accent, glint = spec.colors.glint, dim = p[8],
    cipher = { p[2], p[10], p[2], p[6], p[14] },
    rain = { p[4], p[12], p[14], p[6], p[12] },
  }
  local s = settings_of(spec.settings)
  local st = stage(root.bar, colors, s)
  -- Explicit hooks on base.Root: no monkey-patching, no wasted pre-build draws,
  -- and Fn waking a dark bar runs on_woke rather than being clobbered by fn_effect.
  root.on_woke = function(now, out) st:play(now, out, true) end
  if s.fn_effect then
    local fn_eff = M.effects[s.fn_effect]
    root.on_layer = function(now, out) st:begin(fn_eff, now, out, false) end
  end
  return setmetatable({ inner = root, bar = root.bar, power = root.power, stage = st }, Root)
end

function Root:validate() self.inner:validate() end

---@param out ljdfr.Sink
---@param now? number
function Root:redraw(out, now)
  self.stage:abort()
  self.inner:redraw(out, now)
end

---@return number?
function Root:next_wake()
  if self.power:is_off() then return self.inner:next_wake() end
  return base.soonest(self.inner:next_wake(), self.stage:next_wake())
end

---@param ev ljdfr.Event
---@param out ljdfr.Sink
function Root:handle(ev, out)
  local st, t = self.stage, ev.type
  local cut_fn = false
  if st.effect and (t == "fn" or (t == "touch" and ev.phase == "down")) then
    if t == "fn" then
      -- Defer bar redraw until we know whether Fn changed layer (or woke).
      cut_fn = true
      st:done(ev.now, out, false, false)
    else
      st:done(ev.now, out, false, true)
    end
  end
  local layer = self.bar.current
  self.inner:handle(ev, out)
  if self.power:is_off() then st:abort(); return end
  if cut_fn and not st.effect and self.bar.current == layer then
    self.bar:draw(out, ev.now)
  end
  if st.effect then
    if self.bar.dx ~= st.dx or self.bar.dy ~= st.dy then
      -- shift_tick already redrew the bar at the new offset
      st:done(ev.now, out, false, false)
    elseif t == "tick" then
      st:tick(ev.now, out)
    end
  elseif t == "tick" and st.next_repeat and ev.now >= st.next_repeat then
    st:play(ev.now, out, false)
  end
end

return M
