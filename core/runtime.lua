-- ljdfr core runtime. Pure Lua: the common subset of Lua 5.1 (LuaJIT)
-- and Lua 5.5, no ffi, no bit, no io/os. It loads a theme into a
-- sandbox, feeds it events, and gives it a capability-isolated sink `out`
-- that checks what the theme asks for and passes it to the app's ports.
--
-- The contract (events, the sink, the ports, components, themes) is
-- specified once, in types/ljdfr.lua.
local keycodes = require("core.keycodes")

-- 5.2+ has table.unpack, 5.1/LuaJIT the global unpack; rawget keeps
-- the lookup valid for a linter that knows only the common subset.
local unpack = rawget(table, "unpack") or rawget(_G, "unpack")

---@class ljdfr.ImageMeta
---@field id string
---@field w integer
---@field h integer

---@class ljdfr.ChordMeta
---@field down integer[]
---@field up integer[]
---@field n integer

---@class ljdfr.SinkState
---@field cx integer
---@field cw integer
---@field gen integer

---@class ljdfr.Runtime
---@field host ljdfr.Host
---@field root ljdfr.Component
---@field name string
---@field modules table<string, any>
---@field images table<ljdfr.Image, ljdfr.ImageMeta>
---@field images_by_path table<string, ljdfr.Image>
---@field chords table<ljdfr.Chord, ljdfr.ChordMeta>
---@field wake_at number?
---@field now number
---@field strip { len: integer, height: integer }?
---@field backlight_max integer
---@field started boolean
---@field debug boolean
---@field ports ljdfr.Ports
---@field sinks ljdfr.Sink[]
---@field sink_id table<ljdfr.Sink, integer>
---@field scx integer[]
---@field scw integer[]
---@field sgen integer[]
---@field sink_mt table
---@field nsinks integer
---@field gen integer
---@field damage integer[]
---@field ndamage integer
---@field activity_late boolean  the theme can hear of activity late (out:activity_late)
local M = {}
M.__index = M

local NAME = "^[%w_%-]+$"

local function is_finite(v) return type(v) == "number" and v - v == 0 end

-- level: where the error points, counted from int's caller (default:
-- that caller's caller, the theme calling a sink method).
local function int(v, what, level)
  if type(v) ~= "number" or v - v ~= 0 or v ~= math.floor(v) then
    error(what .. ": finite integer expected, got " .. tostring(v), (level or 2) + 1)
  end
  return v
end

local function readonly(what)
  return function() error(what .. " is read-only", 2) end
end

local function proxy(pub, what)
  return setmetatable({}, { __index = pub, __newindex = readonly(what), __metatable = false })
end

-- Shared read-only stdlib proxies and string-safe getmetatable: reused
-- across every theme module instead of cloning stdlib tables per import().
local STD_STRING = proxy(string, "string")
local STD_TABLE = proxy(table, "table")
local STD_MATH = proxy(math, "math")

-- strings share one metatable with the runtime: do not hand it out
local function safe_getmetatable(v)
  if type(v) == "string" then return nil end
  return getmetatable(v)
end

-- Sink ------------------------------------------------------------------

-- Record columns x .. x+w-1 as changed (a flat x, w list, no tables).
---@param rt ljdfr.Runtime
---@param x integer
---@param w integer
local function damage(rt, x, w)
  local n = rt.ndamage
  rt.damage[n + 1], rt.damage[n + 2] = x, w
  rt.ndamage = n + 2
end

-- Sinks are pooled per runtime and bound to private parallel arrays
-- (no rt/ports/clip fields on the proxy table, protected metatable, and a
-- generation counter so a saved sink expires as soon as handle() returns).
---@param rt ljdfr.Runtime
---@param cx integer
---@param cw integer
---@return ljdfr.Sink
local function sink(rt, cx, cw)
  local n = rt.nsinks + 1
  rt.nsinks = n
  local s = rt.sinks[n]
  if not s then
    s = setmetatable({}, rt.sink_mt)
    rt.sinks[n] = s
    rt.sink_id[s] = n
  end
  rt.scx[n], rt.scw[n], rt.sgen[n] = cx, cw, rt.gen
  return s
end

-- Build the locked Sink metatable for one runtime. `rt` and the parallel
-- clip/gen arrays are private upvalues: themes cannot reach rt, ports,
-- host, or clip bounds.
---@param rt ljdfr.Runtime
---@return table
local function make_sink_mt(rt)
  local sink_id, scx, scw, sgen = rt.sink_id, rt.scx, rt.scw, rt.sgen

  ---@param self any
  ---@return integer
  local function id_of(self)
    local id = sink_id[self]
    if not id or sgen[id] ~= rt.gen then error("sink is not valid outside handle()", 3) end
    return id
  end

  -- The part of image img (its sub-rectangle sx, sy, w, h) that lands
  -- inside this sink's clip and the strip when drawn at (x, y). Returns
  -- meta, x, y, sx, sy, w, h, or nil if nothing does.
  local function place(id, what, img, x, y, sx, sy, w, h)
    local meta = rt.images[img]
    if not meta then error(what .. ": not an image handle", 3) end
    int(x, what .. " x", 3); y = int(y or 0, what .. " y", 3)
    sx, sy = int(sx or 0, what .. " sx", 3), int(sy or 0, what .. " sy", 3)
    w, h = int(w or meta.w, what .. " w", 3), int(h or meta.h, what .. " h", 3)
    if sx < 0 then w, x, sx = w + sx, x - sx, 0 end
    if sy < 0 then h, y, sy = h + sy, y - sy, 0 end
    w, h = math.min(w, meta.w - sx), math.min(h, meta.h - sy)
    local cx, cw = scx[id], scw[id]
    if x < cx then local d = cx - x; x, sx, w = cx, sx + d, w - d end
    if y < 0 then sy, h, y = sy - y, h + y, 0 end
    w = math.min(w, cx + cw - x)
    h = math.min(h, rt.strip.height - y)
    if w <= 0 or h <= 0 then return nil, 0, 0, 0, 0, 0, 0 end
    return meta, x, y, sx, sy, w, h
  end

  ---What a theme draws and acts through. Only valid during the handle()
  ---call that passed it.
  ---@class ljdfr.Sink
  local Sink = {}

  -- A sink that can only draw in columns x .. x+w-1 (inside this one's).
  ---@param x integer
  ---@param w integer
  ---@return ljdfr.Sink
  function Sink:clip(x, w)
    local id = id_of(self)
    int(x, "clip x"); int(w, "clip w")
    local cx, cw = scx[id], scw[id]
    local x0 = math.max(x, cx)
    local x1 = math.min(x + w, cx + cw)
    return sink(rt, x0, math.max(0, x1 - x0))
  end

  -- Strip size: len along the bar, height across it.
  ---@return integer len, integer height
  function Sink:size()
    id_of(self)
    return rt.strip.len, rt.strip.height
  end

  ---@param x integer
  ---@param y integer
  ---@param w integer
  ---@param h integer
  ---@param color integer 0xRRGGBB
  function Sink:fill(x, y, w, h, color)
    local id = id_of(self)
    int(x, "fill x"); int(y, "fill y"); int(w, "fill w"); int(h, "fill h")
    int(color, "fill color")
    if color < 0 or color > 0xffffff then error("fill color out of range", 2) end
    local cx, cw = scx[id], scw[id]
    local x0, x1 = math.max(x, cx), math.min(x + w, cx + cw)
    local y0, y1 = math.max(y, 0), math.min(y + h, rt.strip.height)
    if x1 <= x0 or y1 <= y0 then return end
    rt.ports.display.fill(x0, y0, x1 - x0, y1 - y0, color)
    damage(rt, x0, x1 - x0)
  end

  -- Draw image (a handle from asset()) with its top-left at (x, y),
  -- optionally only its sub-rectangle sx, sy, w, h.
  ---@param img ljdfr.Image
  ---@param x integer
  ---@param y? integer
  ---@param sx? integer
  ---@param sy? integer
  ---@param w? integer
  ---@param h? integer
  function Sink:blit(img, x, y, sx, sy, w, h)
    local id = id_of(self)
    local meta, px, py, psx, psy, pw, ph = place(id, "blit", img, x, y, sx, sy, w, h)
    if not meta then return end
    rt.ports.display.blit(meta.id, px, py, psx, psy, pw, ph)
    damage(rt, px, pw)
  end

  -- Draw image img as a mask in colour fg on colour bg: every pixel of the
  -- rectangle becomes bg + (fg - bg) * the image's alpha there.
  ---@param img ljdfr.Image
  ---@param x integer
  ---@param y integer
  ---@param fg integer 0xRRGGBB where the image is opaque
  ---@param bg integer 0xRRGGBB where it is transparent
  ---@param sx? integer
  ---@param sy? integer
  ---@param w? integer
  ---@param h? integer
  function Sink:mask(img, x, y, fg, bg, sx, sy, w, h)
    local id = id_of(self)
    int(fg, "mask fg"); int(bg, "mask bg")
    if fg < 0 or fg > 0xffffff or bg < 0 or bg > 0xffffff then error("mask colour out of range", 2) end
    local meta, px, py, psx, psy, pw, ph = place(id, "mask", img, x, y, sx, sy, w, h)
    if not meta then return end
    rt.ports.display.mask(meta.id, px, py, psx, psy, pw, ph, fg, bg)
    damage(rt, px, pw)
  end

  -- Press (down = true) or release a parsed chord handle (from chord()).
  -- Release sends keys in reverse order. O(1) lookup, zero allocation.
  ---@param ch ljdfr.Chord
  ---@param down boolean
  function Sink:keys(ch, down)
    id_of(self)
    local c = rt.chords[ch]
    if not c then error("keys: not a chord handle", 2) end
    if c.n > 0 then
      local press = down and true or false
      rt.ports.keys.send(press and c.down or c.up, press)
    end
  end

  ---@param level integer
  function Sink:backlight(level)
    id_of(self)
    int(level, "backlight")
    if level < 0 or level > rt.backlight_max then error("backlight level out of range", 2) end
    rt.ports.backlight.set(level)
  end

  -- Whether activity (input on the machine's other devices) may reach the
  -- theme late: true lets the platform leave keyboards and pointers unread
  -- and report their last input, with its own time, at the theme's next
  -- wake; false (the default) asks for it at once.
  ---@param late boolean
  function Sink:activity_late(late)
    id_of(self)
    if type(late) ~= "boolean" then error("activity_late: boolean expected", 2) end
    rt.activity_late = late
  end

  -- The panel's brightness, 0..1, or nil if there is no panel backlight.
  ---@return number?
  function Sink:panel()
    id_of(self)
    local f = rt.ports.backlight.panel()
    if not is_finite(f) then return nil end
    return f
  end

  ---@param fmt string
  ---@param ... any
  function Sink:log(fmt, ...)
    id_of(self)
    rt.ports.log(string.format(fmt, ...))
  end

  -- Debug messages are formatted only when the host asked for them
  -- (host.debug), so they cost nothing otherwise.
  ---@param fmt string
  ---@param ... any
  function Sink:debug(fmt, ...)
    id_of(self)
    if rt.debug then rt.ports.log(string.format(fmt, ...)) end
  end

  return { __index = Sink, __newindex = readonly("sink"), __metatable = false }
end

-- Loading --------------------------------------------------------------

local LOADING = {}

---@param dir string
---@param name string
---@return ljdfr.Image
function M:asset(dir, name)
  if type(name) ~= "string" or not name:match(NAME) then
    error(("asset %q: letters, digits, _ and - only"):format(tostring(name)), 3)
  end
  local path = dir .. "/" .. name .. ".png"
  local img = self.images_by_path[path]
  if img then return img end
  local w, h = self.host.image(path)
  if not w then error(h or (path .. ": cannot load"), 3) end
  local ih = h --[[@as integer]]
  img = proxy({ id = path, w = w, h = ih, name = name }, "image handle") --[[@as ljdfr.Image]]
  self.images_by_path[path] = img
  self.images[img] = { id = path, w = w, h = ih }
  return img
end

-- Parse a list of key names from core/keycodes.lua once into an opaque,
-- read-only chord handle holding press and reversed release orders.
---@param names string[]
---@return ljdfr.Chord
function M:chord(names)
  if type(names) ~= "table" then error("chord: table of key names expected", 3) end
  local n = #names
  local down, up = {}, {}
  for i = 1, n do
    local name = names[i]
    local c = type(name) == "string" and keycodes[name] or nil
    if not c then error("chord: unknown key " .. tostring(name), 3) end
    down[i] = c
    up[n + 1 - i] = c
  end
  local ch = proxy({ label = table.concat(names, "+"), n = n }, "chord handle") --[[@as ljdfr.Chord]]
  self.chords[ch] = { down = down, up = up, n = n }
  return ch
end

---@param dir string
---@return table
function M:env(dir)
  local env = {
    assert = assert, error = error, ipairs = ipairs, next = next, pairs = pairs,
    pcall = pcall, rawequal = rawequal, rawget = rawget, rawset = rawset,
    select = select, setmetatable = setmetatable, tonumber = tonumber,
    tostring = tostring, type = type, xpcall = xpcall, unpack = unpack,
    getmetatable = safe_getmetatable,
    string = STD_STRING, table = STD_TABLE, math = STD_MATH,
    chord = self._chord, import = self._import,
    asset = function(name) return self:asset(dir, name) end,
  }
  env._G = env
  return env
end

---@param name string
---@return any
function M:import(name)
  if type(name) ~= "string" or not name:match(NAME) then
    error(("theme name %q: letters, digits, _ and - only"):format(tostring(name)), 2)
  end
  local mod = self.modules[name]
  if mod == LOADING then error("theme " .. name .. ": import cycle", 2) end
  if mod ~= nil then return mod end
  local src, path, dir
  for _, root in ipairs(self.host.roots) do
    dir = root .. "/" .. name
    path = dir .. "/theme.lua"
    src = self.host.read(path)
    if src then break end
  end
  if not src then error("theme " .. name .. " not found in " .. table.concat(self.host.roots, ", "), 0) end
  self.modules[name] = LOADING
  local chunk, err = load(src, "@" .. path, "t", self:env(dir))
  if not chunk then self.modules[name] = nil; error(err, 0) end
  local ok, res = pcall(chunk)
  if not ok then self.modules[name] = nil; error(res, 0) end
  if res == nil then res = true end
  self.modules[name] = res
  return res
end

-- Load theme `name` and build its root component. Returns the runtime,
-- or nil, error.
---@param name string
---@param host ljdfr.Host
---@param opts? table
---@return ljdfr.Runtime? rt
---@return string? err
function M.load(name, host, opts)
  local rt = setmetatable({
    host = host, modules = {}, images = {}, images_by_path = {}, chords = {},
    wake_at = nil, now = 0,
    strip = nil, backlight_max = 0, started = false, debug = host.debug and true or false,
    ports = nil, sinks = {}, sink_id = {}, scx = {}, scw = {}, sgen = {}, sink_mt = nil, nsinks = 0, gen = 0,
    damage = {}, ndamage = 0, activity_late = false,
  }, M)
  rt.sink_mt = make_sink_mt(rt)
  rt._chord = function(names) return rt:chord(names) end
  rt._import = function(mod_name) return rt:import(mod_name) end
  local ok, err = pcall(function()
    local mod = rt:import(name)
    if type(mod) ~= "table" or type(mod.new) ~= "function" then
      error("theme " .. name .. ": must return a table with new(opts)", 0)
    end
    rt.root = mod.new(opts or {})
    if type(rt.root) ~= "table" or type(rt.root.handle) ~= "function" then
      error("theme " .. name .. ": new() must return a component with handle(ev, out)", 0)
    end
    if rt.root.validate then rt.root:validate() end
  end)
  if not ok then return nil, err end
  rt.name = name
  return rt
end

-- Bind the ports the sink acts through (core/app.lua does this).
---@param ports ljdfr.Ports
function M:attach(ports) self.ports = ports end

function M:image_count()
  local n = 0
  for _ in pairs(self.images) do n = n + 1 end
  return n
end

-- Events ---------------------------------------------------------------

-- Sort the flat damage list (x, w pairs) by x and merge overlapping or
-- touching runs, in place. Returns the number of entries now in use (two
-- per run). Allocates nothing.
---@param d integer[]
---@param n integer
---@return integer
local function merge(d, n)
  for i = 3, n - 1, 2 do                -- insertion sort on pairs
    local x, w, j = d[i], d[i + 1], i - 2
    while j >= 1 and d[j] > x do
      d[j + 2], d[j + 3] = d[j], d[j + 1]
      j = j - 2
    end
    d[j + 2], d[j + 3] = x, w
  end
  local used = 0
  for i = 1, n - 1, 2 do
    local x, w = d[i], d[i + 1]
    if used > 0 and x <= d[used - 1] + d[used] then
      d[used] = math.max(d[used], x + w - d[used - 1])
    else
      d[used + 1], d[used + 2] = x, w
      used = used + 2
    end
  end
  return used
end

-- Query the theme's declarative deadline (nil = +inf, never).
---@param self ljdfr.Runtime
---@param is_start boolean
---@return boolean ok, string? err
local function refresh_wake(self, is_start)
  local nw = self.root.next_wake
  if not nw then self.wake_at = nil; return true end
  local wok, wt = pcall(nw, self.root)
  if not wok then
    self.wake_at = nil
    if is_start then return false, tostring(wt) end
    self.ports.log("theme error on next_wake: " .. tostring(wt))
    return true
  end
  if wt ~= nil and not is_finite(wt) then
    self.wake_at = nil
    local msg = "next_wake: finite number or nil expected, got " .. tostring(wt)
    if is_start then return false, msg end
    self.ports.log("theme error on " .. msg)
    return true
  end
  self.wake_at = wt
  return true
end

-- Feed one event to the theme. What it draws goes to the display port as
-- it draws, and the columns it changed are presented once at the end. A
-- theme error during start is returned as nil, err (the app stops);
-- later errors are logged, and the strip is redrawn whole (root:redraw)
-- so nothing half-drawn stays on it.
---@param ev ljdfr.Event
---@return boolean? ok
---@return string? err
function M:handle(ev)
  if type(ev) ~= "table" or type(ev.type) ~= "string" or not is_finite(ev.now) then
    return nil, "event needs type and finite now"
  end
  if not self.ports then return nil, "no ports attached" end
  local is_start = ev.type == "start"
  if is_start then
    self.strip = { len = ev.len, height = ev.height }
    self.backlight_max = ev.backlight_max or 0
    self.started = true
  elseif not self.started then
    return nil, "event before start"
  end
  self.now = ev.now
  self.nsinks, self.ndamage = 0, 0
  self.gen = self.gen + 1
  local ok, err = pcall(self.root.handle, self.root, ev, sink(self, 0, self.strip.len))
  if not ok then
    self.gen = self.gen + 1
    if is_start then return nil, tostring(err) end
    self.ports.log(("theme error on %s: %s"):format(ev.type, tostring(err)))
    if self.root.redraw then
      self.nsinks = 0
      self.gen = self.gen + 1
      local rok, rerr = pcall(self.root.redraw, self.root, sink(self, 0, self.strip.len), ev.now)
      if rok then damage(self, 0, self.strip.len)
      else self.ports.log("theme error on redraw: " .. tostring(rerr)) end
    end
  end
  self.gen = self.gen + 1
  local wok, werr = refresh_wake(self, is_start)
  if not wok then return nil, werr end
  if self.ndamage > 0 then
    self.ports.display.present(self.damage, merge(self.damage, self.ndamage))
  end
  return true
end

---@param now number
---@return integer ms  -1 if nothing is scheduled
function M:next_wake(now)
  local t = self.wake_at
  if not t then return -1 end
  return math.max(0, math.ceil((t - now) * 1000))
end

return M
