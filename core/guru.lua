-- The crash screen: AmigaOS's Guru Meditation, on the strip. Pure Lua
-- (the common subset of Lua 5.1/LuaJIT and Lua 5.5), drawn through the
-- display port (fill, present), so every platform gets it; the platform
-- owns the waiting (what ends the screen: a touch, a signal).
--
--   +--------------------------------------------------------------+
--   |   Software Failure.    Touch the bar to continue.            |
--   |          Guru Meditation #58EF707F.72B68A26                  |
--   +--------------------------------------------------------------+
--
-- Red Topaz (core.topaz) on black inside a red border that blinks. Fills
-- only: no images, no image cache, no theme, so it still works when
-- whatever failed was one of those.
--
-- The meditation number names the failure: FNV-1a (32-bit) of where it
-- happened (the error's "file:line:" prefix), then of the whole message,
-- so the same fault always shows the same number, and the log line with
-- the traceback carries it too.
local topaz = require("core.topaz")

local M = {}

-- What the screen needs of a display port (ljdfr.DisplayPort has more).
---@class guru.Display
---@field len integer
---@field height integer
---@field fill fun(x: integer, y: integer, w: integer, h: integer, color: integer)
---@field present fun(ranges: integer[], n: integer): boolean?

M.RED = 0xff0000
M.BORDER = 4         -- px

-- The blink, as the A500's alert drew it: the alert loop runs LOOPS times
-- with the border red, then as many times black, each pass CYCLES CPU
-- cycles of a PAL A500 (68000 at 28.37516 MHz / 4). LOOPS is from memory
-- of the Kickstart code (unverified); CYCLES is a middle estimate of one
-- pass (400..600). The result, ~0.48 s each way, is the Amiga's ~1 Hz blink.
M.LOOPS, M.CYCLES, M.CPU_HZ = 6809, 500, 7093790
M.HALF = M.LOOPS * M.CYCLES / M.CPU_HZ    -- seconds red, then as long black

-- a xor b for bytes, by arithmetic: core has no bit library.
---@param a integer
---@param b integer
---@return integer
local function xor8(a, b)
  local r, p = 0, 1
  for _ = 1, 8 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + p end
    a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
  end
  return r
end

-- FNV-1a, 32-bit, exactly in doubles (LuaJIT) and integers (Lua 5.5): the
-- multiply by 16777619 = 2^24 + 403 is split so nothing passes 2^53.
---@param s string
---@return integer
local function fnv32(s)
  local h = 2166136261
  for i = 1, #s do
    local low = h % 256
    h = h - low + xor8(low, s:byte(i))
    h = (h * 403 + (h % 256) * 16777216) % 4294967296
  end
  return h
end
M.fnv32 = fnv32

-- The meditation number for error message `err`: "XXXXXXXX.YYYYYYYY".
---@param err string
---@return string
function M.number(err)
  local where = err:match("^[^:]*:%d+:") or ""
  return ("%08X.%08X"):format(fnv32(where), fnv32(err))
end

-- The two lines for error `err`.
---@param err string
---@return string[]
function M.lines(err)
  return { "Software Failure.    Touch the bar to continue.", "Guru Meditation #" .. M.number(err) }
end

-- Draw text with its top-left at (x, y) in `colour`, a run of a glyph row
-- at a time.
---@param display guru.Display
local function text(display, x, y, s, colour)
  local w, h = topaz.w, topaz.h
  for i = 1, #s do
    local c, cx = s:byte(i), x + (i - 1) * w
    for row = 0, h - 1 do
      local bits, run = topaz.row(c, row), nil
      for b = 0, w do
        local on = b < w and math.floor(bits / 2 ^ (w - 1 - b)) % 2 == 1
        if on and not run then run = b
        elseif not on and run then display.fill(cx + run, y + row, b - run, 1, colour); run = nil end
      end
    end
  end
end

-- The whole screen: black, the lines centred, the border on or off.
---@param display guru.Display
---@param lines string[]  one or two
---@param border boolean
function M.draw(display, lines, border)
  local len, height = display.len, display.height
  display.fill(0, 0, len, height, 0x000000)
  if border then
    local b = M.BORDER
    display.fill(0, 0, len, b, M.RED)
    display.fill(0, height - b, len, b, M.RED)
    display.fill(0, 0, b, height, M.RED)
    display.fill(len - b, 0, b, height, M.RED)
  end
  local gap = math.floor((height - 2 * M.BORDER - #lines * topaz.h) / (#lines + 1))
  for k, s in ipairs(lines) do
    local y = M.BORDER + gap + (k - 1) * (topaz.h + gap)
    text(display, math.floor((len - #s * topaz.w) / 2), y, s, M.RED)
  end
end

-- Show the screen for error `err`, blinking, until wait() says why to
-- stop. wait(ms) is the platform's: wait up to ms, and return "touch" (the
-- bar was touched: carry on, i.e. restart), "stop" (a signal) or nil (time
-- to blink). Returns what wait returned.
---@param display guru.Display
---@param wait fun(ms: integer): string?
---@param err string
---@return string
function M.run(display, wait, err)
  local lines, on = M.lines(err), true
  local whole = { 0, display.len }
  local ms = math.floor(M.HALF * 1000 + 0.5)
  while true do
    M.draw(display, lines, on)
    if display.present(whole, 2) == false then return "display" end
    local why = wait(ms)
    if why then return why end
    on = not on
  end
end

return M
