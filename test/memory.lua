-- In-memory adapters for core/app.lua: a theme host on real files and the
-- ports with no devices, for tests and for agents driving the daemon's
-- logic. Pure Lua (the common subset of Lua 5.1/LuaJIT and Lua 5.5).
--
-- A session is the platform layer in memory: it owns the clock and gives
-- the app its turns, the same calls ljdfr's loop makes on the bar.
--
--   local memory = require("test.memory")
--   local s = memory.session("omarchy", { power = { adaptive = false } })
--   s.start()                -- the first draw
--   s.tap(1126)              -- down + up at strip x 1126, a turn each
--   s.run_to(3.0)            -- let time pass to 3 s: a turn at every wake
--   s.state.keys             -- { "+164", "-164" }
--   s.state.ops.mask         -- masks drawn so far
--   s.stop()                 -- app:stop(): no key left held
--
--   -- or a whole script (steps are data, so a long one costs nothing per
--   -- turn): the app's own wakes run between the steps
--   s.run({ { 0.1, "touch", "down", 1126 }, { 0.2, "touch", "up", 1126 }, { 3, "stop" } })
--
-- Ports:
--   display    len x height (2008 x 60); counts calls by op (state.ops,
--              state.effects; present counts as "flush") and records
--              presented ranges as "x+w" (state.flushes); with
--              opts.record, every call as a table in state.calls (and
--              presents' ranges in state.presents); opts.display: a
--              display to draw on as well (strip:port, for pixels)
--   keys       state.keys: "+125,57" / "-57,125"
--   backlight  state.level (starts at max), panel() is state.panel
--   log        state.log
-- The clock is state.t. The theme host defaults to real theme files with
-- PNG sizes read from their headers and no pixels (opts.host replaces it:
-- themehost.new() in adapters/linux/ has the pixels).
local App = require("core.app")

local M = {}

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- PNG size from the IHDR chunk, as host.image answers it.
local function png_size(path)
  local s = read(path)
  if not s or #s < 24 or s:sub(1, 8) ~= "\137PNG\r\n\26\n" or s:sub(13, 16) ~= "IHDR" then
    return nil, path .. ": no PNG"
  end
  local function be32(i)
    local a, b, c, d = s:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = be32(17), be32(21)
  if w == 0 or h == 0 then return nil, path .. ": empty PNG" end
  return w, h
end

-- A theme host on real files, without pixels.
---@param roots string[]
---@return ljdfr.Host
function M.theme_host(roots) return { roots = roots, read = read, image = png_size } end

-- The ports, and the state they record into.
---@param opts? { display?: ljdfr.DisplayPort, len?: integer, height?: integer, max?: integer,
---  panel?: number, record?: boolean }
---@return ljdfr.Ports ports, table state
function M.ports(opts)
  opts = opts or {}
  local st = { t = 0, keys = {}, log = {}, flushes = {}, ops = {}, effects = 0,
    level = opts.max or 2, panel = opts.panel,
    calls = opts.record and {} or nil, presents = opts.record and {} or nil }
  local inner = opts.display
  local function count(op)
    st.effects = st.effects + 1
    st.ops[op] = (st.ops[op] or 0) + 1
  end
  local display = {
    len = inner and inner.len or opts.len or 2008,
    height = inner and inner.height or opts.height or 60,
  }
  function display.fill(x, y, w, h, color)
    count("fill")
    if st.calls then st.calls[#st.calls + 1] = { op = "fill", x = x, y = y, w = w, h = h, color = color } end
    if inner then inner.fill(x, y, w, h, color) end
  end
  function display.blit(image, x, y, sx, sy, w, h)
    count("blit")
    if st.calls then
      st.calls[#st.calls + 1] = { op = "blit", image = image, x = x, y = y, sx = sx, sy = sy, w = w, h = h }
    end
    if inner then inner.blit(image, x, y, sx, sy, w, h) end
  end
  function display.mask(image, x, y, sx, sy, w, h, fg, bg)
    count("mask")
    if st.calls then
      st.calls[#st.calls + 1] = { op = "mask", image = image, x = x, y = y, sx = sx, sy = sy, w = w, h = h,
        fg = fg, bg = bg }
    end
    if inner then inner.mask(image, x, y, sx, sy, w, h, fg, bg) end
  end
  function display.present(ranges, n)
    count("flush")
    for i = 1, n - 1, 2 do st.flushes[#st.flushes + 1] = ranges[i] .. "+" .. ranges[i + 1] end
    if st.calls then
      local rects = {}
      for i = 1, n - 1, 2 do rects[#rects + 1] = { x = ranges[i], w = ranges[i + 1] } end
      st.calls[#st.calls + 1] = { op = "flush", rects = rects }
      st.presents[#st.presents + 1] = rects
    end
    if inner then inner.present(ranges, n) end
  end
  local ports = {
    display = display,
    keys = { send = function(codes, down)
      st.keys[#st.keys + 1] = (down and "+" or "-") .. table.concat(codes, ",")
    end },
    backlight = {
      level = st.level, max = opts.max or 2,
      set = function(level) st.level = level end,
      panel = function() return st.panel end,
    },
    log = function(msg) st.log[#st.log + 1] = msg end,
  }
  return ports, st
end

---@class ljdfr.MemorySession
---@field app ljdfr.App
---@field rt ljdfr.Runtime
---@field state table
---@field start fun(fn_held?: boolean, lid_closed?: boolean): boolean?, string?  app:start: the first draw
---@field at fun(t: number): ljdfr.MemorySession  set the clock (input that follows happens then)
---@field turn fun()  a turn with no input (a tick if one is due)
---@field touch fun(phase: "down"|"move"|"up", x: integer, slot?: integer)
---@field tap fun(x: integer, slot?: integer)
---@field fn fun(down: boolean)
---@field lid fun(closed: boolean)
---@field activity fun(source?: string)
---@field lift fun()  the digitizer went away: app:lift_all()
---@field run_to fun(t: number)  let time pass to t, a turn at every wake on the way
---@field stop fun(): boolean  app:stop()
---@field run fun(script: table[], fn_held?: boolean, lid_closed?: boolean): boolean?, string?

-- A theme in the app on memory ports. opts: passed to the theme (power,
-- pixel_shift, double_fn), plus roots, host, display, panel, record,
-- debug.
--
-- Script steps, in time order: { t, "touch", phase, x [, slot] },
-- { t, "fn", down }, { t, "lid", closed }, { t, "activity" [, source] },
-- { t, "lift" }, { t, "turn" }, { t, "stop" }, or { t, function(app) end }
-- (returning "stop" ends the run).
---@param theme string
---@param opts? table
---@return ljdfr.MemorySession
function M.session(theme, opts)
  opts = opts or {}
  local here = (debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".")
  local host = opts.host or M.theme_host(opts.roots or { here .. "/../themes" })
  local app = assert(App.new({
    theme = theme, debug = opts.debug,
    theme_opts = {
      power = opts.power, pixel_shift = opts.pixel_shift, double_fn = opts.double_fn,
      sheen_repeat = opts.sheen_repeat, tte = opts.tte,
    },
  }, host))
  ---@cast app ljdfr.App
  local ports, st = M.ports({ display = opts.display, panel = opts.panel, record = opts.record })
  local s = { app = app, rt = app.rt, state = st }
  local started = false

  function s.start(fn, lid)
    started = true
    return app:start(ports, st.t, fn, lid)
  end
  function s.at(t) st.t = t; return s end

  -- One turn now, reporting `step` (a script step, or nil for none).
  local step
  local function reader(a)
    local p = step
    if not p then return end
    local what = p[2]
    if type(what) == "function" then return what(a)
    elseif what == "touch" then a:touch(p[3], p[5] or 0, p[4])
    elseif what == "fn" then a:fn(p[3])
    elseif what == "lid" then a:lid(p[3])
    elseif what == "activity" then a:activity(p[3] or "script")
    elseif what == "lift" then a:lift_all()
    elseif what == "stop" then return "stop"
    elseif what ~= "turn" then error("memory: unknown step " .. tostring(what))
    end
  end
  local function turn(p)
    step = p
    local r = app:turn(st.t, reader)
    step = nil
    return r
  end
  -- Turns at every wake due before t (or at t too, if inclusive). A wake
  -- still due after its turn means the app is not consuming its wakes:
  -- fail loudly rather than loop forever.
  local function wakes_until(t, inclusive)
    while true do
      local ms = app:next_wake(st.t)
      if ms < 0 then return end
      local at = st.t + ms / 1000
      if at > t or (at == t and not inclusive) then return end
      st.t = at
      turn(nil)
      if app:next_wake(st.t) == 0 then error("memory: a wake is still due after its turn at " .. st.t, 2) end
    end
  end

  local scratch = { 0, "turn" }
  local function now_step(what, a, b, c)
    scratch[1], scratch[2], scratch[3], scratch[4], scratch[5] = st.t, what, a, b, c
    return turn(scratch)
  end
  function s.turn() turn(nil) end
  function s.touch(phase, x, slot) now_step("touch", phase, x, slot) end
  function s.tap(x, slot) s.touch("down", x, slot); s.touch("up", x, slot) end
  function s.fn(down) now_step("fn", down) end
  function s.lid(closed) now_step("lid", closed) end
  function s.activity(source) now_step("activity", source) end
  function s.lift() now_step("lift") end
  function s.run_to(t)
    wakes_until(t, true)
    if st.t < t then st.t = t end
  end
  function s.stop()
    app:stop()
    return true
  end
  function s.run(script, fn, lid)
    if not started then
      local ok, err = s.start(fn, lid)
      if not ok then return nil, err end
    end
    for _, p in ipairs(script) do
      wakes_until(p[1], false)
      if p[1] > st.t then st.t = p[1] end
      if turn(p) == "stop" then return s.stop() end
    end
    return s.stop()
  end
  return s
end

return M
