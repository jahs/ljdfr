-- ljdfr core app: the daemon's behaviour. Pure Lua (the common subset of
-- Lua 5.1/LuaJIT and Lua 5.5): no ffi, no io/os. It loads the theme
-- through a theme host and acts through ports (types/ljdfr.lua), and it
-- owns no device and no loop: a platform calls it, the way a game's
-- platform layer calls the game each frame.
--
--   local app = assert(App.new(config.app, themes))   -- load the theme
--   assert(app:start(ports, now, fn_held, lid_closed))  -- the first draw
--   repeat
--     wait for input, or until app:next_wake(now) ms pass (-1: no timeout)
--     (if app:activity_late(): activity found since the last turn is
--      reported in a turn of its own, at its time)
--   until app:turn(now, read) == "stop"
--   app:stop()                                         -- no key left held
--
-- A turn: the time is set once (everything in the turn carries it),
-- read(app) reports input through app:touch / fn / lid / activity /
-- lift_all (each handled at once; Fn and lid before touches from the same
-- wait, so a touch that arrives with an Fn change sees the new layer),
-- then a tick if a wake is due. read returning "stop" ends the run.
--
-- Nothing is allocated per event: one event table per type, reused; the
-- runtime keeps neither the event nor the sink after handling it.
local runtime = require("core.runtime")

local M = {}

---@class ljdfr.App
---@field rt ljdfr.Runtime
---@field ports ljdfr.Ports?  set by start
---@field now number  the time of the current turn
---@field active table<integer, boolean>  slots the theme has seen go down and not up
---@field seen_activity boolean  activity already handled this turn
---@field ev table<string, ljdfr.Event>  one reusable event per type
local App = {}
App.__index = App

-- Load the theme through `themes` (the theme host). Returns the app, or
-- nil, err if the theme does not load. Touches no device.
---@param config ljdfr.AppConfig
---@param themes ljdfr.Host
---@return ljdfr.App? app
---@return string? err
function M.new(config, themes)
  local rt, err = runtime.load(config.theme, themes, config.theme_opts or {})
  if not rt then return nil, "theme: " .. tostring(err) end
  rt.debug = config.debug and true or false
  if themes.loaded then themes.loaded(config.theme, rt:image_count()) end
  local app = setmetatable({
    rt = rt, ports = nil, now = 0, active = {}, seen_activity = false,
    ev = {
      start = { type = "start", now = 0, len = 0, height = 0, backlight = 0, backlight_max = 0,
        fn = false, lid = false },
      touch = { type = "touch", now = 0, phase = "down", slot = 0, x = 0 },
      fn = { type = "fn", now = 0, down = false },
      lid = { type = "lid", now = 0, closed = false },
      activity = { type = "activity", now = 0, source = "" },
      tick = { type = "tick", now = 0 },
    },
  }, App)
  return app --[[@as ljdfr.App]], nil
end

-- Hand one event to the runtime. After start, theme errors are logged by
-- the runtime; anything it still returns is a bug, logged here.
---@param self ljdfr.App
---@param ev ljdfr.Event
local function handle(self, ev)
  ev.now = self.now
  local ok, err = self.rt:handle(ev)
  if not ok then self.ports.log("event " .. ev.type .. ": " .. tostring(err)) end
end

-- Attach the ports and draw the theme for the first time. Returns true,
-- or nil, err if the theme fails at start.
---@param ports ljdfr.Ports
---@param now number
---@param fn_held? boolean
---@param lid_closed? boolean
---@return boolean? ok
---@return string? err
function App:start(ports, now, fn_held, lid_closed)
  self.ports, self.now = ports, now
  self.rt:attach(ports)
  local ev, d, bl = self.ev.start, ports.display, ports.backlight
  ev.now, ev.len, ev.height = now, d.len, d.height
  ev.backlight, ev.backlight_max = bl.level, bl.max
  ev.fn, ev.lid = fn_held and true or false, lid_closed and true or false
  local ok, err = self.rt:handle(ev)
  if not ok then return nil, "theme: " .. tostring(err) end
  return true
end

-- Milliseconds from `now` until the app needs a turn even without input,
-- or -1 for never.
---@param now number
---@return integer
function App:next_wake(now) return self.rt:next_wake(now) end

-- Whether the theme can hear of activity late (out:activity_late). Then
-- the platform may stop reading keyboards and pointers for activity and,
-- before each turn, report their last input in a turn at that input's
-- time (never earlier than the last turn), so the theme's timers come out
-- the same as if it had been reported at once.
---@return boolean
function App:activity_late() return self.rt.activity_late end

-- One turn at time `now`: read(app) reports input (if given), then a tick
-- if a wake is due. Returns "stop" if read did.
---@param now number
---@param read? fun(app: ljdfr.App): string?
---@return string?
function App:turn(now, read)
  self.now, self.seen_activity = now, false
  if read and read(self) == "stop" then return "stop" end
  if self.rt:next_wake(now) == 0 then handle(self, self.ev.tick) end
end

-- The end: lift every contact so no key is left held.
function App:stop() self:lift_all() end

---@param phase "down"|"move"|"up"
---@param slot integer
---@param x integer  strip pixels
function App:touch(phase, slot, x)
  local ev = self.ev.touch
  ev.phase, ev.slot, ev.x = phase, slot, x
  if phase == "up" then self.active[slot] = nil else self.active[slot] = true end
  handle(self, ev)
end

---@param down boolean
function App:fn(down)
  local ev = self.ev.fn
  ev.down = down
  handle(self, ev)
end

---@param closed boolean
function App:lid(closed)
  local ev = self.ev.lid
  ev.closed = closed
  handle(self, ev)
end

-- Input from any real device. Only the first report in a turn counts (a
-- trackpad sends ~100 a second).
---@param source? string  what it came from, for the backlight's log
function App:activity(source)
  if self.seen_activity then return end
  self.seen_activity = true
  local ev = self.ev.activity
  ev.source = source or ""
  handle(self, ev)
end

-- Lift every contact the theme still sees (shutdown, digitizer lost), so
-- held keys are released.
function App:lift_all()
  for slot in pairs(self.active) do self:touch("up", slot, -1) end
end

return M
