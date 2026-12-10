-- Core tests: runtime + themes, with a fake host. No ffi, no devices.
-- Run under both interpreters, which is what keeps core/ and themes/
-- inside the common subset of Lua 5.1/LuaJIT and Lua 5.5:
--
--   luajit test/run.lua && lua test/run.lua
local here = (arg and arg[0] or "test/run.lua"):match("^(.*)/[^/]*$") or "."
local root = here .. "/.."
package.path = root .. "/?.lua;" .. package.path

local runtime = require("core.runtime")
local Touch = require("core.touch")
local memory = require("test.memory")

local failures, checks = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then failures = failures + 1; print("FAIL " .. what) end
end
local function eq(a, b, what) check(a == b, ("%s: got %s, want %s"):format(what, tostring(a), tostring(b))) end

-- Fake host: real files, PNG sizes from the IHDR, no pixels.
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- The tests' view of a memory session (test/memory.lua), which runs the
-- app the way the platform does (app:turn) on recording ports: send() is one turn of
-- input and returns what the theme drew in it; keys, level, panel, now,
-- log and flushes read and write the session's state.
local function bar(theme, opts, roots)
  local o = { roots = roots, record = true, panel = 0.95 }
  for k, v in pairs(opts or {}) do o[k] = v end
  local s = memory.session(theme, o)
  local st = s.state
  local h = { s = s, rt = s.rt }
  -- the theme's own objects (bar, power, shift): tests look inside them
  h.root = s.rt.root --[[@as any]]
  local alias = { keys = "keys", level = "level", panel = "panel", now = "t", log = "log", flushes = "presents" }
  setmetatable(h, {
    __index = function(_, k) local f = alias[k]; if f then return st[f] end end,
    __newindex = function(t, k, v) local f = alias[k]; if f then st[f] = v else rawset(t, k, v) end end,
  })
  -- what was drawn since `mark`
  local function since(mark)
    local t = {}
    for i = mark + 1, #st.calls do t[#t + 1] = st.calls[i] end
    return t
  end
  function h.send(ev)
    if ev.now then s.at(ev.now) end
    local mark = #st.calls
    if ev.type == "touch" then s.touch(ev.phase, ev.x, ev.slot)
    elseif ev.type == "fn" then s.fn(ev.down)
    elseif ev.type == "lid" then s.lid(ev.closed)
    elseif ev.type == "activity" then s.activity(ev.source)
    else error("send: " .. tostring(ev.type)) end
    return since(mark)
  end
  function h.at(t) s.at(t); return h end
  function h.run_to(t) s.run_to(t) end
  function h.tap(x, slot) s.tap(x, slot) end
  function h.start(fn, lid)
    local mark = #st.calls
    assert(s.start(fn, lid))
    return since(mark)
  end
  return h
end

local function count(effects, op)
  local n = 0
  for _, e in ipairs(effects) do if e.op == op then n = n + 1 end end
  return n
end

local has_apple = read(root .. "/themes/apple/theme.lua") ~= nil

-- 1. Loading and inheritance ------------------------------------------------
do
  if has_apple then
    local a = bar("apple")
    eq(#a.root.bar.specs.media, 10, "apple media keys")
    eq(#a.root.bar.specs.fkeys, 12, "apple fkeys")
    -- one atlas of cap and glyph masks (tools/mktheme_apple.py), not 44 whole keys
    eq(a.rt:image_count(), 1, "apple images")
  end
  -- asset() resolves in the directory of the theme file that calls it,
  -- however far down the imports: omarchy-tte imports omarchy, which
  -- imports omarchy-assets (the images) and tte, which imports the atlas
  local o = bar("omarchy-tte")
  o.start()                                         -- the rows are placed at start
  eq(#o.root.bar.layers.media, 11, "omarchy-tte media keys")
  local icon = o.root.bar.layers.media[2].key.glyph.image.id
  check(icon:find("/omarchy%-assets/masks%.png$") ~= nil, "icons resolve in omarchy-assets/: " .. icon)
  local logo = o.root.bar.layers.media[1].key.sprite.image.id
  check(logo == icon, "the logo is a sprite of the same atlas: " .. logo)
  local atlas
  for _, meta in pairs(o.rt.images) do
    if meta.id:find("/atlas%-jetbrainsmono%-14x33/atlas%.png$") then atlas = meta.id end
  end
  check(atlas ~= nil, "tte's atlas resolves in its own theme dir")
end

-- 2. Start draws the default layer, one full flush ---------------------------
do
  local a = bar(has_apple and "apple" or "amigaos13")
  local fx = a.start()
  if has_apple then
    -- the strip's fill, then per key (base.button, mask caps): two cap
    -- masks, the face's fill and the glyph mask
    eq(count(fx, "fill"), 11, "start: the strip's fill and one per key")
    eq(count(fx, "mask"), 30, "start: three masks per key")
  else
    check(count(fx, "fill") > 0 and count(fx, "mask") > 0, "start: draws fills and masks")
  end
  eq(count(fx, "blit"), 0, "start: no blits")
  eq(#a.flushes, 1, "start: one flush")
  eq(a.flushes[1][1].x, 0, "start flush x")
  eq(a.flushes[1][1].w, 2008, "start flush w")
  eq(a.level, 2, "start: panel 95% keeps level 2")
end

-- 3. Keys: tap, slide off and back, Fn layer, chords --------------------------
do
  local a = bar(has_apple and "apple" or "amigaos13")
  a.start()
  local play = a.root.bar.layers.media[has_apple and 6 or 7]
  a.flushes = {}
  a.tap(1126)                                       -- play
  eq(a.keys[1], "+164", "play press")
  eq(a.keys[2], "-164", "play release")
  eq(a.flushes[1][1].x, play.x, "press redraws only the key (x)")
  eq(a.flushes[1][1].w, 144, "press redraws only the key (w)")
  a.keys = {}
  a.send({ type = "touch", phase = "down", slot = 1, x = 1126 })
  a.send({ type = "touch", phase = "move", slot = 1, x = 1300 })   -- off play onto next
  a.send({ type = "touch", phase = "move", slot = 1, x = 1100 })   -- back on play
  a.send({ type = "touch", phase = "up", slot = 1, x = 1100 })
  eq(table.concat(a.keys, " "), "+164 -164 +164 -164", "slide off releases, back on presses")
  a.keys = {}
  a.tap(75)                                         -- gap before brightness: nothing
  eq(#a.keys, 0, "tap in a gap sends nothing")
  a.send({ type = "fn", down = true })
  a.tap(75)                                         -- F1 on the fn layer
  eq(a.keys[1], "+59", "Fn layer F1")
  a.send({ type = "fn", down = false })
  a.keys = {}
  a.tap(75)
  eq(#a.keys, 0, "media layer at 75: gap again")

  local o = bar("omarchy")
  o.start()
  o.tap(30)
  eq(table.concat(o.keys, " "), "+125,57 -57,125", "menu chord (the logo key): Meta+Space, released in reverse")

  local f = bar(has_apple and "apple" or "omarchy")
  f.start(true)                                     -- Fn held at start
  f.tap(70)
  eq(f.keys[1], "+59", "Fn held at start shows the fn layer")

  -- Two fingers on the same key keep it held until both leave, and a finger
  -- held across Fn cannot slide back and press a hidden-layer key.
  do
    local o2 = bar("omarchy", { power = { adaptive = false } })
    o2.start()
    local play = o2.root.bar.layers.media[7]
    o2.keys = {}
    o2.send({ type = "touch", phase = "down", slot = 0, x = play.x + 10 })
    o2.send({ type = "touch", phase = "down", slot = 1, x = play.x + 80 })
    eq(table.concat(o2.keys, " "), "+164", "two fingers on one key: one press")
    o2.send({ type = "touch", phase = "up", slot = 0, x = play.x + 10 })
    eq(table.concat(o2.keys, " "), "+164", "lifting first finger keeps key held")
    o2.send({ type = "touch", phase = "up", slot = 1, x = play.x + 80 })
    eq(table.concat(o2.keys, " "), "+164 -164", "lifting second finger releases key")
    -- Hidden-layer slide-back does not re-press hidden key
    o2.keys = {}
    o2.send({ type = "touch", phase = "down", slot = 0, x = play.x + 10 })
    o2.send({ type = "fn", down = true })
    o2.send({ type = "touch", phase = "move", slot = 0, x = play.x + 200 })
    o2.send({ type = "touch", phase = "move", slot = 0, x = play.x + 10 })
    o2.send({ type = "touch", phase = "up", slot = 0, x = play.x + 10 })
    eq(table.concat(o2.keys, " "), "+164 -164", "hidden-layer slide-back does not re-press")
  end
end

-- 4. Power: dim, off, wake-only touch, lid, panel ------------------------------
do
  local a = bar("amigaos13")
  a.start()
  eq(a.rt:next_wake(0), 10000, "active: panel re-read every 10 s")
  a.run_to(29.9)
  eq(a.level, 2, "on before 30 s")
  a.run_to(30.1)
  eq(a.level, 1, "dimmed at 30 s")
  a.run_to(60.1)
  eq(a.level, 0, "off at 60 s")
  eq(a.rt:next_wake(60.1), -1, "no timer while off")
  a.keys = {}
  a.at(61).tap(1126)
  eq(a.level, 2, "touch wakes the bar")
  eq(#a.keys, 0, "the waking touch presses nothing")
  a.at(62).tap(1126)
  eq(#a.keys, 2, "the next touch presses")

  a.at(63).send({ type = "lid", closed = true })
  eq(a.level, 0, "lid closed: off")
  eq(a.rt:next_wake(63), -1, "no timer with the lid closed")
  a.at(70).send({ type = "lid", closed = false })
  eq(a.level, 2, "lid opened: on")

  local p = bar("amigaos13")
  p.start()
  -- Activity at t = 9 must not drift the 10 s panel check to t = 19
  p.at(9).send({ type = "activity", source = "kbd" })
  eq(p.rt:next_wake(9), 1000, "activity does not drift the panel check deadline")
  p.panel = 0.1
  p.run_to(10.5)
  eq(p.level, 1, "panel at 10% -> level 1 after the 10 s re-read")
  p.panel = 0.95
  p.run_to(20.5)
  eq(p.level, 2, "panel back -> level 2")

  local n = bar("amigaos13", { power = { dim = 4, off = 8, adaptive = false } })
  n.start()
  eq(n.rt:next_wake(0), 4000, "--dim 4, not adaptive: first wake at 4 s")
  n.run_to(8.5)
  eq(n.level, 0, "--off 8")

  local ok_bad = pcall(function() bar("amigaos13", { power = { dim = 10, off = 5 } }) end)
  check(not ok_bad, "power: off <= dim refused")
end

-- 4b. Activity may come late only while the bar is lit and active ------------
do
  local s = memory.session("amigaos13", { power = { adaptive = false, dim = 4, off = 8 } })
  assert(s.start())
  local app = s.app
  check(app:activity_late(), "lit at start: activity may come late")
  s.run_to(5)
  eq(s.state.level, 1, "dimmed at 4 s")
  check(not app:activity_late(), "dimmed: activity at once (it brightens the bar)")
  s.at(5.5).activity()
  eq(s.state.level, 2, "activity brightens it")
  check(app:activity_late(), "lit again: late")
  s.run_to(14)
  eq(s.state.level, 0, "off")
  check(not app:activity_late(), "off: at once (it wakes the bar)")
  s.at(14.5).lid(true)
  check(not app:activity_late(), "lid closed: at once")
  local t = memory.session("tui-demo")
  assert(t.start())
  check(not t.app:activity_late(), "a theme that never says: activity at once")
end

-- 5. The runtime refuses what a theme may not do -------------------------------
do
  local tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p " .. tmp)
  local function theme(name, src)
    os.execute("mkdir -p " .. tmp .. "/" .. name)
    local f = assert(io.open(tmp .. "/" .. name .. "/theme.lua", "w"))
    f:write(src)
    f:close()
  end
  local roots = { tmp, root .. "/themes" }
  theme("overlap", [[
    local base = import("base")
    return { new = function(o)
      return base.new{ opts = o, layers = { media = {
        base.key{ x = 84, w = 144, keys = {}, draw = function() end },
        base.key{ x = 100, w = 50, keys = {}, draw = function() end },
      } } }
    end }]])
  theme("cycle", [[ import("cycle2") return {} ]])
  theme("cycle2", [[ import("cycle") return {} ]])
  theme("noio", [[ return { new = function() return io.open("/etc/passwd") end } ]])
  theme("badkey", [[
    local base = import("base")
    return { new = function()
      return base.new{ layers = { m = { base.key{ x = 0, w = 10, keys = { "KEY_POWER" }, draw = function() end } } } }
    end }]])
  theme("badblit", [[
    return { new = function() return { handle = function(_, _, out)
      out:blit({ id = "/etc/shadow", w = 1, h = 1 }, 0, 0)
    end } end }]])
  theme("escape", [[
    local look = import("omarchy-assets")
    return { new = function()
      local saved_root, saved_clip
      return {
        handle = function(_, ev, out)
          if ev.type == "start" then
            assert(out.rt == nil and rawget(out, "rt") == nil, "out.rt leaked")
            assert(getmetatable(out) == false, "sink metatable unlocked")
            assert(not pcall(function() out.cx = 0 end), "sink writable")
            assert(getmetatable(string) == false and getmetatable(table) == false and getmetatable(math) == false,
              "stdlib metatable unlocked")
            assert(not pcall(function() string.evil = 1 end), "string writable")
            assert(not pcall(function() table.evil = 1 end), "table writable")
            assert(not pcall(function() math.evil = 1 end), "math writable")
            assert(not pcall(function() look.icons.f1.image.w = 999 end), "image handle writable")
            assert(not pcall(function() out:keys({ 59 }, true) end), "unparsed chord accepted")
            assert(not pcall(function() out:fill(0, 0, 1/0, 10, 0) end), "inf accepted in fill")
            assert(not pcall(function() out:fill(0, 0, 0/0, 10, 0) end), "nan accepted in fill")
            saved_root = out
            saved_clip = out:clip(0, 10)
          elseif ev.type == "touch" then
            saved_clip:fill(0, 0, 1, 1, 0)   -- expired clipped sink must fail
          end
        end,
        next_wake = function()
          -- root sink must already be expired outside handle()
          if saved_root then assert(not pcall(function() saved_root:fill(0, 0, 1, 1, 0) end), "root sink live") end
          return nil
        end,
      }
    end }]])
  theme("nanwake", [[
    return { new = function() return { handle = function() end, next_wake = function() return 0/0 end } end }]])
  local function load_err(name)
    local rt, err = runtime.load(name, memory.theme_host(roots), {})
    return rt == nil and tostring(err) or nil
  end
  check((load_err("overlap") or ""):find("overlaps") ~= nil,
    "overlapping keys refused: " .. tostring(load_err("overlap")))
  check((load_err("cycle") or ""):find("cycle") ~= nil, "import cycle refused")
  check((load_err("noio") or ""):find("io") ~= nil, "io is not in a theme's environment")
  check((load_err("badkey") or ""):find("unknown key") ~= nil,
    "unknown key refused at load: " .. tostring(load_err("badkey")))
  local ok, err = memory.session("badblit", { roots = roots }).start()
  check(not ok and tostring(err):find("not an image handle") ~= nil, "forged image handle refused at start")
  local esc = memory.session("escape", { roots = roots })
  assert(esc.start())
  esc.touch("down", 10)
  check(tostring(esc.state.log[#esc.state.log]):find("sink is not valid outside handle", 1, true) ~= nil,
    "expired sink refused: " .. tostring(esc.state.log[#esc.state.log]))
  ok, err = memory.session("nanwake", { roots = roots }).start()
  check(not ok and tostring(err):find("finite number", 1, true) ~= nil, "NaN next_wake refused: " .. tostring(err))

  -- mask: clipped like blit, carries fg/bg, refuses bad colours
  theme("masks", [[
    local look = import("omarchy-assets")
    return { new = function() return { handle = function(_, ev, out)
      if ev.type ~= "start" then return end
      local img = look.icons.f1.image            -- the atlas: an image handle
      out:clip(10, 5):mask(img, 8, -1, 0xc0caf5, 0x1a1b26)
      if ev.fn then out:mask(img, 0, 0, 0x1000000, 0) end
    end } end }]])
  local ms = memory.session("masks", { roots = roots, record = true })
  assert(ms.start())
  local fx = ms.state.calls
  local m = fx[1]
  eq(m and m.op, "mask", "mask effect")
  eq(m.x .. "," .. m.y .. "," .. m.sx .. "," .. m.sy .. "," .. m.w, "10,0,2,1,5", "mask clipped like blit")
  eq(m.fg, 0xc0caf5, "mask fg")
  eq(m.bg, 0x1a1b26, "mask bg")
  eq(fx[2] and fx[2].op, "flush", "mask damages its columns")
  eq(fx[2].rects[1].x .. "+" .. fx[2].rects[1].w, "10+5", "flush covers the masked columns")
  ok, err = memory.session("masks", { roots = roots }).start(true)    -- Fn at start: the bad mask
  check(not ok and tostring(err):find("out of range") ~= nil, "mask colour out of range refused: " .. tostring(err))
  os.execute("rm -rf " .. tmp)
end

-- 6. Replay the raw touch capture through core.touch into the bar ------------
do
  local log = read(root .. "/captures/raw-20261113-225055.log")
  if not log then
    print("skip: captures/raw-20261113-225055.log missing")
  else
    local CODES = { REPORT = { 0, 0 }, BTN_TOUCH = { 1, 0x14a }, BTN_TOOL_FINGER = { 1, 0x145 },
      X = { 3, 0 }, MT_SLOT = { 3, 0x2f }, MT_POSITION_X = { 3, 0x35 },
      MT_TRACKING_ID = { 3, 0x39 }, MT_DISTANCE = { 3, 0x3b } }
    local o = bar("omarchy")
    o.start()
    local downs, ups = 0, 0
    local function px(x) return math.floor(x * 2008 / 32768) end
    local contacts = Touch.new({
      down = function(s, c) downs = downs + 1; o.send({ type = "touch", phase = "down", slot = s, x = px(c.x) }) end,
      move = function(s, c) o.send({ type = "touch", phase = "move", slot = s, x = px(c.x) }) end,
      up = function(s, c) ups = ups + 1; o.send({ type = "touch", phase = "up", slot = s, x = px(c.x) }) end,
    })
    for t, _, code, v in log:gmatch("ljdfr:%s+(%d+%.%d+) (%u+) (%S+) (%-?%d+)") do
      o.now = tonumber(t) - 1794610271
      local c = CODES[code]
      if c then contacts:feed(c[1], c[2], tonumber(v) --[[@as integer]]) end
    end
    eq(downs, 8, "capture: 8 contacts")
    eq(ups, 7, "capture: 7 lifted (the last was still down)")
    -- The first contact landed at x 60 (on the menu key) and swiped right
    -- across the whole bar: menu pressed, released when it slid off.
    eq(o.keys[1], "+125,57", "capture: first contact presses the menu key")
    eq(o.keys[2], "-57,125", "capture: sliding off the menu key releases it")
    local presses, releases = 0, 0
    for _, k in ipairs(o.keys) do
      if k:sub(1, 1) == "+" then presses = presses + 1 else releases = releases + 1 end
    end
    -- The last contact, still down at the end, landed on volume-down and
    -- slid right off it, so it holds nothing: every press is released.
    eq(o.keys[#o.keys - 1], "+114", "capture: last contact presses volume-down")
    eq(o.keys[#o.keys], "-114", "capture: and sliding off releases it")
    eq(presses, releases, "capture: no key left held")
  end
  -- core.touch: resync lifts slots omitted from the new snapshot
  local lifted = {}
  local tc = Touch.new({ up = function(s) lifted[#lifted + 1] = s end },
    { slot = 0, slots = { [0] = { id = 1, x = 10 }, [2] = { id = 2, x = 20 } } })
  eq(tc:count(), 2, "touch resync: 2 active slots")
  tc:resync({ slot = 0, slots = { [0] = { id = 1, x = 10 } } })
  eq(tc:count(), 1, "touch resync: omitted slot 2 lifted")
  eq(lifted[1], 2, "touch resync: up handler called for omitted slot 2")
end

-- 7. No garbage on the move path ----------------------------------------------
-- A finger moving over a key is ~60 events/s. From the multitouch decoder
-- (core.touch) through the app, the runtime and the base theme, a move
-- may allocate nothing. Measured with the GC stopped, inside one turn of
-- the real loop.
do
  local o = memory.session("amigaos13", { power = { adaptive = false } })
  assert(o.start())
  local g1, g5, effects
  o.run({ { o.state.t, function(app)
    local function on(phase) return function(slot, c) app:touch(phase, slot, 1060 + c.x % 100) end end
    local contacts = Touch.new({ down = on("down"), move = on("move") })   -- stays on play (1055..1198)
    contacts:feed(3, 0x2f, 0); contacts:feed(3, 0x39, 1); contacts:feed(3, 0x35, 0); contacts:feed(0, 0, 0)
    local i = 0
    local function moves(n)
      for _ = 1, n do i = i + 1; contacts:feed(3, 0x35, i); contacts:feed(0, 0, 0) end
    end
    -- Grows in Lua heap over n moves, GC stopped. Compare two batch sizes:
    -- a fixed cost (JIT traces under LuaJIT, ~0.5 kB of bookkeeping under
    -- Lua 5.5) is the same for both; anything per move is not.
    local function grow(n)
      collectgarbage(); collectgarbage()
      collectgarbage("stop")
      local before = collectgarbage("count")
      moves(n)
      local g = (collectgarbage("count") - before) * 1024
      collectgarbage("restart")
      return g
    end
    moves(500)                                       -- warm up (JIT, table sizes)
    grow(10)                                         -- warm up Lua 5.5's CallInfo stack after GC
    local e0 = o.state.effects
    -- two 5000-move windows: garbage per move grows both, a JIT trace
    -- compiled late (once, a few kB) lands in one at most
    local g5a, g5b
    g1 = grow(1000)
    g5a = grow(5000)
    g5b = grow(5000)
    g5 = math.min(g5a, g5b)
    effects = o.state.effects - e0
  end }, { o.state.t, "stop" } })
  eq(effects, 0, "moves on a key draw nothing")
  check(g5 - g1 < 64, ("moves allocate nothing per event (1000: %d B, 5000: %d B)"):format(g1, g5))
end

-- 7b. Double-press Fn (tiny-dfr's DoublePressSwitchLayers) --------------------
do
  local a = bar("amigaos13", { double_fn = 300 })
  a.start()
  local function fn(t, down) a.at(t).send({ type = "fn", down = down }) end
  fn(1.0, true); fn(1.1, false)
  a.at(1.2).tap(75); eq(a.keys[1], nil, "single Fn tap: media rests (75 is a gap)")
  fn(2.0, true); fn(2.1, false); fn(2.2, true)        -- second press 200 ms later
  eq(a.root.bar.current, "media", "double Fn: holding Fn now shows media")
  fn(2.3, false)
  eq(a.root.bar.current, "fkeys", "double Fn: F-keys now rest")
  a.keys = {}
  a.at(2.4).tap(75); eq(a.keys[1], "+59", "after double Fn, a tap at 75 is F1")
  fn(5.0, true); fn(5.1, false); fn(5.2, true); fn(5.3, false)
  eq(a.root.bar.current, "media", "a second double Fn swaps back")
  fn(9.0, true); fn(9.1, false); fn(9.5, true); fn(9.6, false)   -- 500 ms apart
  eq(a.root.bar.current, "media", "presses further apart than double_fn do not swap")
  local off = bar("amigaos13")
  off.start()
  off.at(1).send({ type = "fn", down = true }); off.at(1.05).send({ type = "fn", down = false })
  off.at(1.1).send({ type = "fn", down = true }); off.at(1.15).send({ type = "fn", down = false })
  eq(off.root.bar.current, "media", "double Fn is off by default")
end

-- 7c. Pixel shift -----------------------------------------------------------------
do
  local tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p " .. tmp .. "/shift_abs")
  local sf = assert(io.open(tmp .. "/shift_abs/theme.lua", "w"))
  sf:write([[
    local base = import("base")
    local function k(x, w, keys)
      return base.key{ x = x, w = w, keys = keys, draw = function(_, out, rx, ry, rw, rh)
        out:fill(rx, ry, rw, rh, 0x363636)
      end }
    end
    return { new = function(opts)
      return base.new{ opts = opts, default = "media", layers = {
        media = { k(84, 144, { "KEY_BRIGHTNESSDOWN" }), k(1054, 144, { "KEY_PLAYPAUSE" }) },
      } }
    end }
  ]])
  sf:close()
  local shift_roots = { tmp, root .. "/themes" }
  -- where the first key was drawn (skipping the full-strip 0..2008 clear)
  local function first_key_x(fx)
    for _, e in ipairs(fx) do if e.op == "fill" and e.w < 2008 then return e.x end end
  end
  local plain = bar("shift_abs", { roots = shift_roots })
  eq(first_key_x(plain.start()), 84, "no pixel shift by default: first key at 84")
  eq(plain.rt:next_wake(0), 10000, "no shift wake by default")

  local s = bar("shift_abs", { roots = shift_roots, pixel_shift = true, power = { adaptive = false } })
  s.now = 0.005                                        -- progress 5 -> dx -6
  local fx = s.start()
  local sh = s.root.shift
  local dx0, dy0 = sh:offset()
  eq(dx0, -6, "start offset from the start time")
  eq(first_key_x(fx), 84 + dx0, "keys drawn shifted")
  check(dy0 >= -2 and dy0 <= 2, "y shift within -2..2: " .. tostring(dy0))
  eq(s.rt:next_wake(0.005), 14000, "next shift step in 14 s")
  s.flushes = {}
  s.run_to(14.1)
  eq(select(1, sh:offset()), dx0 + 1, "one pixel after 14 s")
  eq(#s.flushes, 1, "a shift step is one redraw")
  eq(s.flushes[1][1].w, 2008, "a shift step redraws the whole strip")
  -- play is drawn at 1054-5 = 1049..1192 now; 1050 is on the drawn key
  -- but in the gap before play's real place (1036..1053)
  s.at(14.2).tap(1050)
  eq(#s.keys, 0, "hit test ignores the shift (tap on the drawn, shifted play)")
  s.keys = {}
  s.at(14.3).tap(1126)
  eq(s.keys[1], "+164", "hit test ignores the shift (tap at play's real place)")
  -- the bar goes off at 60 s after the last touch (14.3): no shift wakes then
  s.run_to(80)
  eq(s.level, 0, "bar off")
  eq(s.rt:next_wake(80), -1, "no shift wakes while the bar is off")
  -- range: walk the progress to the end and check it turns back with the long wait
  sh.progress, sh.dir = 21, 1
  s.at(90).tap(500)                                    -- wake; step is overdue
  eq(sh.progress, 22, "reaches the end of the range")
  eq(select(1, sh:offset()), 11, "x shift at most +11")
  eq(sh.dir, -1, "turns back at the end")
  eq(s.rt:next_wake(90), 30000, "power's 30 s dim step comes before the 64 s end wait")
  os.execute("rm -rf " .. tmp)
end

-- 7c2. Glyph atlases (tools/mkatlas.py, tools/mkfont_topaz.py): consistent --------
for _, spec in ipairs({ { "atlas-jetbrainsmono-14x33", "14x33" }, { "atlas-topaz-8x16", "8x16" },
    { "atlas-topaz-8x16-ascii", "8x16" } }) do
  local a = bar("amigaos13")
  local at = a.rt:import(spec[1])
  local eq0, check0 = eq, check
  local function eq(x, y, what) return eq0(x, y, spec[1] .. ": " .. what) end    -- luacheck: ignore 421
  local function check(c, what) return check0(c, spec[1] .. ": " .. what) end    -- luacheck: ignore 421
  eq(at.w .. "x" .. at.h, spec[2], "atlas cell size")
  local img = at.image
  local cells = (img.w / at.w) * (img.h / at.h)
  eq(img.w % at.w + img.h % at.h, 0, "atlas image is whole cells")
  local function cell(cp)
    for _, r in ipairs(at.ranges) do
      if cp >= r[1] and cp <= r[2] then return r[3] + (cp - r[1]) * r[4], r[4] end
    end
  end
  eq(cell(0x41), 33, "'A' is cell 33 (ASCII from space)")
  if spec[1]:find("jetbrains") then eq(select(2, cell(0xF028)), 2, "a wide Nerd Font icon takes two cells") end
  if not spec[1]:find("ascii") then eq(select(2, cell(0x2588)), 1, "the full block takes one cell") end
  local used, ok, prev_last = {}, true, -1
  for _, r in ipairs(at.ranges) do
    if r[1] <= prev_last then ok = false end
    prev_last = r[2]
    for cp = r[1], r[2] do
      local c, wd = cell(cp)
      for k = 0, wd - 1 do
        if used[c + k] or c + k >= cells then ok = false end
        used[c + k] = true
      end
      -- a wide glyph never straddles the end of an atlas row
      if wd == 2 and (c % at.cols) == at.cols - 1 then ok = false end
    end
  end
  check(ok, "atlas ranges are sorted, in the image, and never share a cell")
  check(at.fallback == cell(0x3F), "the fallback cell is '?'")
end

-- 7c2b. core.topaz: printable ASCII at 8 x 16 from 8 x 8 rows --------------------
do
  local topaz = require("core.topaz")
  eq(topaz.w .. "x" .. topaz.h .. "/" .. topaz.baseline, "8x16/14", "topaz: 8 x 16, baseline 14")
  local A = { 0x18, 0x3C, 0x3C, 0x66, 0x7E, 0xC3, 0xC3, 0x00 }   -- Topaz's 'A'
  local ok = true
  for y = 0, 15 do if topaz.row(0x41, y) ~= A[math.floor(y / 2) + 1] then ok = false end end
  check(ok, "topaz: 'A' row by row, each 8 x 8 row shown twice")
  local blank = true
  for y = 0, 15 do if topaz.row(0x20, y) ~= 0 then blank = false end end
  check(blank, "topaz: space is blank")
  local q = true
  for y = 0, 15 do
    if topaz.row(0x0A, y) ~= topaz.row(0x3F, y) or topaz.row(0xE9, y) ~= topaz.row(0x3F, y) then q = false end
  end
  check(q, "topaz: anything but printable ASCII draws as '?'")
end

-- 7c2d. amigaos13: Workbench 1.3 gadgets in Topaz -----------------------------------
do
  local a = bar("amigaos13", { power = { adaptive = false } })
  local fx = a.start()
  local look = a.rt:import("amigaos13")
  local c = look.colors
  eq(fx[1].op .. " " .. fx[1].w .. " " .. fx[1].color, "fill 2008 " .. c.blue, "amigaos13: the bar is Workbench blue")
  eq(count(fx, "blit"), 0, "amigaos13: no images but the Topaz atlas")
  local media = a.root.bar.layers.media
  eq(#media, 11, "amigaos13: Menu and the ten media keys")
  local function centre(layer, label)
    for _, p in ipairs(layer) do if p.key.label == label then return p.x + math.floor(p.w / 2) end end
  end
  a.tap(centre(media, ">||"))
  eq(table.concat(a.keys, " "), "+164 -164", "amigaos13: play")
  a.keys = {}
  a.tap(centre(media, "Menu"))
  eq(table.concat(a.keys, " "), "+125,57 -57,125", "amigaos13: Menu sends Super+Space, Space let go first")
  a.keys = {}
  -- pressed: complemented, pen n -> 3 - n: orange face, black label, white outline
  local k = media[2]
  local down = a.send({ type = "touch", phase = "down", slot = 0, x = k.x + 5 })
  local fills, masks = {}, {}
  for _, e in ipairs(down) do
    if e.op == "fill" then fills[#fills + 1] = e.color end
    if e.op == "mask" then masks[#masks + 1] = e.fg .. "/" .. e.bg end
  end
  eq(table.concat(fills, ","), c.white .. "," .. c.orange, "amigaos13: pressed, a white outline and an orange face")
  eq(masks[1], c.black .. "/" .. c.orange, "amigaos13: and a black label on orange")
  eq(#masks, #"Bright -", "amigaos13: a mask per character")
  local up = a.send({ type = "touch", phase = "up", slot = 0, x = k.x + 5 })
  local ufills = {}
  for _, e in ipairs(up) do if e.op == "fill" then ufills[#ufills + 1] = e.color end end
  eq(table.concat(ufills, ","), c.black .. "," .. c.blue, "amigaos13: released, a black outline on blue")
  a.keys = {}
  a.send({ type = "fn", down = true })
  a.tap(centre(a.root.bar.layers.fkeys, "F1"))
  eq(a.keys[1], "+59", "amigaos13: F1 with Fn held")
end

-- 7c2c. The crash screen (core/guru.lua) ------------------------------------------
do
  local guru = require("core.guru")
  local e1 = "adapters/linux/devices.lua:212: SET_MASTER: Device or resource busy"
  local e2 = "adapters/linux/devices.lua:212: SET_MASTER: Permission denied"
  -- real FNV-1a 32 (checked against Python), the same under both interpreters
  eq(guru.number(e1), "58EF707F.72B68A26", "guru: the meditation number is FNV-1a of place, then message")
  eq(guru.number("SIGUSR1: a test of the crash screen"), "811C9DC5.5CA9A92F", "guru: no place: the empty hash")
  eq(guru.fnv32(("\255"):rep(64)), guru.fnv32(("\255"):rep(64)), "guru: hash is a function")
  eq(guru.number(e1):sub(1, 8), guru.number(e2):sub(1, 8), "guru: the same place, the same first part")
  check(guru.number(e1):sub(10) ~= guru.number(e2):sub(10), "guru: another message, another second part")

  -- a display port on a Lua table of pixels
  local px, presents = {}, {}
  local display = { len = 2008, height = 60 }
  function display.fill(x, y, w, h, c)
    for yy = y, y + h - 1 do for xx = x, x + w - 1 do px[yy * 2008 + xx] = c end end
  end
  function display.present(r, n) presents[#presents + 1] = n == 2 and (r[1] .. "+" .. r[2]) or "?" end
  local function at(x, y) return px[y * 2008 + x] end
  guru.draw(display, guru.lines(e1), true)
  eq(at(0, 0), guru.RED, "guru: border, top left")
  eq(at(2007, 59), guru.RED, "guru: border, bottom right")
  eq(at(guru.BORDER, guru.BORDER), 0, "guru: black inside")
  local x0, x1 = 2008, -1
  for x = guru.BORDER, 2007 - guru.BORDER do
    for y = guru.BORDER, 59 - guru.BORDER do
      if at(x, y) == guru.RED then x0, x1 = math.min(x0, x), math.max(x1, x) end
    end
  end
  check(x1 > x0 and math.abs(x0 - (2007 - x1)) <= 8, ("guru: text centred (%d..%d)"):format(x0, x1))
  guru.draw(display, guru.lines(e1), false)
  eq(at(0, 0), 0, "guru: border off")

  -- run: blinks at the A500's period until wait() says why to stop
  eq(math.floor(guru.HALF * 1000 + 0.5), 480, "guru: half period 6809 x 500 / 7093790 s = 480 ms")
  local borders, waits, script = {}, {}, { false, false, "touch" }
  presents = {}
  local why = guru.run({ len = 2008, height = 60, fill = display.fill,
    present = function(r, n) display.present(r, n); borders[#borders + 1] = at(0, 0) end },
    function(ms) waits[#waits + 1] = ms; return script[#waits] or nil end, e1)
  eq(why, "touch", "guru: run returns what ended it")
  eq(table.concat(borders, ","), ("%d,0,%d"):format(guru.RED, guru.RED), "guru: border on, off, on")
  eq(table.concat(waits, ","), "480,480,480", "guru: each half waits 480 ms")
  eq(table.concat(presents, ","), "0+2008,0+2008,0+2008", "guru: each frame presents the whole strip")
  local disp_fail = guru.run({ len = 2008, height = 60, fill = display.fill,
    present = function() return false end }, function() return "touch" end, e1)
  eq(disp_fail, "display", "guru: stops when display.present fails")
end

-- 7c3. tui: the cell grid ---------------------------------------------------------
do
  local a = bar("omarchy")
  local tui = a.rt:import("tui")
  local text = a.rt:import("text")
  local at = a.rt:import("atlas-jetbrainsmono-14x33")
  -- Strict UTF-8 decoding (0xF8..0xFF, overlongs, surrogates, > U+10FFFF)
  do
    local cp, nxt = text.decode("\xff\x80\x80", 1)
    eq(cp .. "/" .. nxt, 0xFFFD .. "/2", "utf8: 0xFF followed by continuation bytes is U+FFFD, +1")
    cp, nxt = text.decode("\xc0\xaf", 1)
    eq(cp .. "/" .. nxt, 0xFFFD .. "/2", "utf8: overlong 2-byte rejected")
    cp, nxt = text.decode("\xed\xa0\x80", 1)
    eq(cp .. "/" .. nxt, 0xFFFD .. "/2", "utf8: UTF-16 surrogate rejected")
    cp, nxt = text.decode("\xf4\x90\x80\x80", 1)
    eq(cp .. "/" .. nxt, 0xFFFD .. "/2", "utf8: > U+10FFFF rejected")
  end
  local g = tui.grid{ atlas = at, x = 10, y = 13, cols = 8, fg = 0xaaaaaa, bg = 0x111111 }
  eq(g:text(0), "        ", "a new grid is spaces")
  eq(g.ndirty, 8, "and all of it needs drawing")
  eq(g:put(0, 0, "ab"), 2, "put returns the next column")
  eq(g:text(0), "ab      ", "put writes")
  eq(g:put(6, 0, "xyz"), 8, "text past the end is dropped")
  eq(g:text(0), "ab    xy", "and nothing wraps")
  eq(tui.width(at, "é─\u{F028}"), 4, "width: é and ─ one column, the speaker icon two")
  g:put(2, 0, "é\u{F028}")
  eq(g:text(0), "abé\u{F028} xy", "UTF-8 and a wide icon (columns 3 and 4)")
  g:put(4, 0, "Z")
  eq(g:text(0), "abé Z xy", "writing over half a wide character blanks the other half")
  g:put(7, 0, "\u{F028}")
  eq(g:text(0), "abé Z x ", "a wide character at the last column does not fit: a space")
  eq(g:put(0, 0, "\xff!"), 2, "a bad byte is one replacement character")
  check(g:text(0):sub(1, 1) == "?", "and draws as the fallback")

  -- colours, paint, ansi
  g:clear()
  g:put(0, 0, "hi", 0x00ff00)
  eq(select(1, g:colours(0, 0)), 0x00ff00, "put in a colour")
  eq(select(2, g:colours(0, 0)), 0x111111, "on the grid's bg")
  g:paint(1, 0, 3, 0xffffff)
  eq(select(1, g:colours(1, 0)), 0xffffff, "paint recolours")
  eq(g:text(0), "hi      ", "and keeps the characters")
  g:clear()
  g:ansi(0, 0, "\27[32mok\27[0m \27[1;31m!\27[38;2;1;2;3mT\27[48;5;21mU")
  eq(g:text(0), "ok !TU  ", "ansi: escapes are not text")
  eq(select(1, g:colours(0, 0)), tui.palette[2], "ansi 32: palette green")
  eq(select(1, g:colours(2, 0)), 0xaaaaaa, "ansi 0: back to the grid's fg")
  eq(select(1, g:colours(3, 0)), tui.palette[9], "ansi bold red: bright red")
  eq(select(1, g:colours(4, 0)), 0x010203, "ansi 38;2: true colour")
  eq(select(2, g:colours(5, 0)), 0x0000ff, "ansi 48;5;21: the cube's blue")
  g:clear()
  g:ansi(0, 0, "\27[2Ja\27[Kb\27[?25lc\27[1~d\27]0;title\7e")
  eq(g:text(0), "abcde   ", "CSI and OSC escape sequences are skipped")
  g:clear()
  g:ansi(0, 0, "\27[38;5;300mA\27[38;2;999;500;10mB")
  eq(g:text(0), "AB      ", "ansi: out-of-range SGR colors do not break")
  eq(select(1, g:colours(0, 0)), 0xaaaaaa, "ansi 38;5;300 ignored (stays default fg)")
  eq(select(1, g:colours(1, 0)), 0xffff0a, "ansi 38;2 clamps components to 255")

  -- painting either column of a wide character updates both columns in lockstep
  g:clear()
  g:put(0, 0, "\u{F028}")
  g:paint(1, 0, 1, 0x123456, 0x654321)
  eq(select(1, g:colours(0, 0)), 0x123456, "paint wide col 2 updates col 1 fg")
  eq(select(2, g:colours(0, 0)), 0x654321, "paint wide col 2 updates col 1 bg")

  -- drawing: one mask per cell, only changed cells on flush
  local tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p " .. tmp .. "/griddraw")
  local f = assert(io.open(tmp .. "/griddraw/theme.lua", "w"))
  f:write([[
    local tui, at = import("tui"), import("atlas-jetbrainsmono-14x33")
    local g = tui.grid{ atlas = at, x = 10, y = 13, cols = 6, fg = 0xaaaaaa, bg = 0x111111 }
    return { grid = g, new = function()
      local wake
      return {
        next_wake = function() return wake end,
        handle = function(_, ev, out)
          if ev.type == "start" then g:put(0, 0, "A\u{F028}"); g:draw(out, 0, 0); wake = ev.now + 1
          elseif ev.type == "tick" and ev.now == 1 then
            g:put(4, 0, "q"); g:put(0, 0, "A"); g:flush(out, 1, 0); wake = ev.now + 1
          elseif ev.type == "tick" and ev.now == 2 then
            g:paint(4, 0, 1, 0xff0000); g:paint(4, 0, 1, 0xaaaaaa)   -- there and back
            g:paint(5, 0, 1, 0x00ff00)                               -- a blank cell's ink
            g:flush(out, 1, 0); wake = ev.now + 1
          elseif ev.type == "tick" and ev.now == 3 then
            g:paint(4, 0, 2, 0xff0000); g:flush(out, 1, 0); wake = ev.now + 1
          elseif ev.type == "tick" then
            -- painting col 2 of the wide glyph flushes with the new colour
            g:paint(2, 0, 1, 0x223344, 0x556677); g:flush(out, 1, 0); wake = nil
          end
        end,
      }
    end }]])
  f:close()
  local gs = memory.session("griddraw", { roots = { tmp, root .. "/themes" }, record = true })
  assert(gs.start())
  -- the masks drawn by letting time pass to t (from the start if t is nil)
  local function masks_to(t)
    local mark = t and #gs.state.calls or 0
    if t then gs.run_to(t) end
    local list = {}
    for i = mark + 1, #gs.state.calls do
      local e = gs.state.calls[i]
      if e.op == "mask" then list[#list + 1] = e end
    end
    return list
  end
  local masks = masks_to(nil)
  eq(#masks, 5, "draw: one mask per cell, one for the wide icon's two")
  local m1 = masks[1]
  eq(m1.x .. "," .. m1.y .. "," .. m1.w .. "," .. m1.h, "10,13,14,33", "cell 0 at the grid's place")
  eq(masks[1].sx .. "," .. masks[1].sy, (33 % 64 * 14) .. ",0", "'A' from its atlas cell")
  eq(masks[2].x .. "+" .. masks[2].w, "24+28", "the wide icon: two cells in one mask")
  eq(masks[3].x, 52, "the next cell after the wide icon")
  eq(masks[1].fg .. "/" .. masks[1].bg, 0xaaaaaa .. "/" .. 0x111111, "cell colours")
  masks = masks_to(1)
  eq(#masks, 1, "flush: only the changed cell (rewriting 'A' is no change)")
  eq(masks[1] and masks[1].x, 10 + 4 * 14 + 1, "at its place, moved by dx")
  local function nmasks(t) return #masks_to(t) end
  eq(nmasks(2), 0, "flush: a cell set and set back, or a blank cell's ink, draws nothing")
  eq(nmasks(3), 1, "flush: recolouring 'q' and a blank cell draws only 'q'")
  local wm = masks_to(4)
  eq(#wm, 1, "flush: painting col 2 of wide glyph redraws it once")
  eq(wm[1] and (wm[1].fg .. "/" .. wm[1].bg), 0x223344 .. "/" .. 0x556677, "with the new colours")
  os.execute("rm -rf " .. tmp)
end

-- 7c4. Keys that animate: woke and tick ---------------------------------------
do
  local tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p " .. tmp .. "/anim")
  local f = assert(io.open(tmp .. "/anim/theme.lua", "w"))
  f:write([[
    local omarchy = import("omarchy")
    local b = import("base")
    local log = {}
    local function anim(layer)
      local k = omarchy.button("play", { "KEY_PLAYPAUSE" })
      local base_draw = k.draw
      k.layer_name = layer
      k.woke = function(self, now)
        log[#log + 1] = "woke " .. self.layer_name
        self.until_ = now + 0.1
        self.next_at = now + 0.025
      end
      k.tick = function(self, now, out, x, y, w, h, active, bg)
        if not self.until_ or now < self.next_at then return end
        log[#log + 1] = "tick " .. self.layer_name
        if now < self.until_ then self.next_at = now + 0.025 else self.until_, self.next_at = nil, nil end
        base_draw(self, out, x, y, w, h, active, now, bg)
      end
      k.next_wake = function(self) return self.next_at end
      return k
    end
    return { log = log, new = function(opts)
      return b.new{ opts = opts, default = "a", fn = "b",
        layers = { a = b.row{ anim("a") }, b = b.row{ anim("b") } } }
    end }]])
  f:close()
  local a = bar("anim", { power = { adaptive = false } }, { tmp, root .. "/themes" })
  local log = a.rt:import("anim").log
  local function seen(what)
    local n = 0
    for _, l in ipairs(log) do if l == what then n = n + 1 end end
    return n
  end
  a.start()
  eq(seen("woke a"), 1, "start counts as waking: the showing layer's key is told")
  eq(seen("woke b"), 0, "keys on a hidden layer are not")
  a.run_to(1)
  eq(seen("tick a"), 4, "the animation ticks every 25 ms for its 100 ms, then stops")
  eq(a.rt:next_wake(1), 29000, "and asks for no more ticks (power's dim at 30 s is next)")
  a.run_to(40)
  eq(seen("woke a"), 1, "dimming is not going dark: no wake on the way down")
  a.at(40).tap(500)
  eq(seen("woke a"), 1, "dim -> lit is not waking from dark")
  a.run_to(105)
  eq(a.level, 0, "off after 60 s")
  local before = #log
  a.keys = {}
  a.at(106).send({ type = "touch", phase = "down", slot = 0, x = 1000 })
  eq(seen("woke a"), 2, "a touch on the dark bar wakes the keys")
  eq(#a.keys, 0, "and presses nothing")
  a.at(106.01).send({ type = "touch", phase = "up", slot = 0, x = 1000 })
  a.run_to(107)
  check(#log - before >= 4, "the wake animation ran")
  a.run_to(200)
  a.at(201).send({ type = "fn", down = true })
  eq(seen("woke b"), 1, "Fn wakes the bar too: the Fn layer's key is told")
  a.send({ type = "fn", down = false })
  os.execute("rm -rf " .. tmp)
end

-- 7d. Layout: base.row / base.groups against Apple's firmware layout ------------
do
  local a = bar(has_apple and "apple" or "omarchy")
  a.start()
  local apple = { media = {}, fkeys = {} }
  if has_apple then
    for name, layer in pairs(a.root.bar.layers) do
      for i, p in ipairs(layer) do apple[name][i] = p.x end
    end
  end
  local B = a.rt:import("base")
  local function xs(boxes, from)
    local t = {}
    for i = from or 1, #boxes do t[#t + 1] = boxes[i].x end
    return t
  end
  local function maxdiff(p, q)
    local d = 0
    for i = 1, #q do d = math.max(d, math.abs(p[i] - q[i])) end
    return d
  end

  -- F-keys: 12 cells filling the strip, 16 px apart (tiny-dfr's model)
  local cells = { gap = 16 }
  for i = 1, 12 do cells[i] = B.space() end
  local _, fboxes = B.row(cells):place(2008, 0, "fkeys")
  if has_apple then
    check(maxdiff(xs(fboxes), apple.fkeys) <= 1, "12 cells within 1 px of Apple's F-keys")
  end
  eq(fboxes[1].x, 0, "first cell at 0")
  eq(fboxes[12].x + fboxes[12].w, 2008, "last cell ends at the strip's end")
  eq(cells[1].x, nil, "Row:place is pure: does not mutate items")
  local sym = true
  for i = 1, 12 do
    local m = fboxes[13 - i]
    if fboxes[i].x ~= 2008 - (m.x + m.w) then sym = false end
  end
  check(sym, "symmetric rounding: the row mirrors exactly")

  -- media: a 68 px slot, then groups of 144 px keys, the room left between groups
  local sp = B.space()
  local items = {
    key_w = 144, gap = 16, margin_right = 84, B.space{ w = 68 }, B.gap(16),
    { sp, B.space() }, { B.space(), B.space() },
    { B.space(), B.space(), B.space() }, { B.space(), B.space(), B.space() },
  }
  local row = B.groups(items)
  eq(sp.w, nil, "base.groups does not mutate item.w")
  local _, mboxes = row:place(2008, 0, "media")
  local got = {}
  for _, it in ipairs(mboxes) do if it.w == 144 then got[#got + 1] = it.x end end
  eq(#got, 10, "ten media keys placed")
  if has_apple then
    check(maxdiff(got, apple.media) <= 3,
      "media groups within 3 px of Apple's (max " .. maxdiff(got, apple.media) .. ")")
  end

  -- tiny-dfr's Stretch: a stretch-2 item is two cells and the gap between
  local s2 = B.space{ stretch = 2 }
  local _, sboxes = B.row{ gap = 16, B.space(), s2, B.space() }:place(2008, 0, "stretch")
  eq(sboxes[2].w, 2 * 490 + 16, "stretch 2 spans two cells and a gap")
  -- fractional stretch < 1 never yields negative widths
  local _, frac = B.row{ gap = 16, B.space{ stretch = 0.5 }, B.space{ w = 1980 } }:place(2008, 0, "frac")
  check(frac[1].w >= 0, "stretch < 1 stays non-negative (" .. frac[1].w .. ")")
  -- nothing grows: the row is centred
  local lone = B.space{ w = 100 }
  local _, cboxes = B.row{ lone }:place(2008, 0, "centre")
  eq(cboxes[1].x, 954, "a fixed row with room to spare is centred")
  -- pixel shift inset
  local _, iboxes = B.row(cells):place(2008, 11, "inset")
  eq(iboxes[1].x, 11, "inset: first cell starts 11 px in")
  eq(iboxes[12].x + iboxes[12].w, 1997, "inset: last cell ends 11 px early")
  -- too much
  local ok, err = pcall(function() B.row{ B.space{ w = 2000 }, B.space{ w = 100 } }:place(2008, 0, "big") end)
  check(not ok and tostring(err):find("needs 2116 px") ~= nil, "an overfull row is refused: " .. tostring(err))
end

-- 7e. The omarchy theme: buttons in rows ----------------------------------------
do
  local o = bar("omarchy")
  o.start()
  local media = o.root.bar.layers.media
  eq(#media, 11, "omarchy media: menu + 10 keys")
  eq(media[1].x, 0, "menu key at 0")
  eq(media[1].w, 68, "menu key 68 px")
  local function centre(layer, label)
    for _, p in ipairs(layer) do if p.key.label == label then return p.x + math.floor(p.w / 2) end end
  end
  o.tap(centre(media, "play"))
  eq(o.keys[1], "+164", "omarchy: play")
  o.keys = {}
  o.tap(centre(media, "menu"))
  eq(o.keys[1], "+125,57", "omarchy: menu sends Super+Space")
  eq(o.keys[2], "-57,125", "omarchy: and lets go of Space first")
  o.keys = {}
  o.send({ type = "fn", down = true })
  o.tap(centre(o.root.bar.layers.fkeys, "f1"))
  eq(o.keys[1], "+59", "omarchy: F1 with Fn held")
  o.send({ type = "fn", down = false })
  -- drawing a button: left cap, fill, right cap, glyph (masks of one
  -- atlas, coloured as they are drawn); all inside the key
  local k = media[2]
  local fx = o.send({ type = "touch", phase = "down", slot = 0, x = k.x + 5 })
  local ops = {}
  for _, e in ipairs(fx) do
    if e.op == "blit" or e.op == "fill" or e.op == "mask" then
      ops[#ops + 1] = e.op
      check(e.x >= k.x and e.x + e.w <= k.x + k.w, "button draws inside itself: " .. e.op .. " at " .. e.x)
    end
  end
  eq(table.concat(ops, ","), "mask,fill,mask,mask", "button: cap, fill, cap, glyph")
  local look_ = o.rt:import("omarchy-assets")
  eq(fx[#fx - 1].fg .. "/" .. fx[#fx - 1].bg, look_.colors.down_ink .. "/" .. look_.colors.down,
    "pressed: the glyph in the pressed ink on the pressed face")
  o.send({ type = "touch", phase = "up", slot = 0, x = k.x + 5 })

  -- the About logo on the menu key, and its sheen on waking
  local look = o.rt:import("omarchy-assets")
  local menu_p = media[1]
  local menu = menu_p.key
  if look.about then
    eq(menu.rows, #look.about, "the menu key holds every row of the About logo")
    eq(menu.sprite.w .. "x" .. menu.sprite.h, menu.cols .. "x" .. 2 * menu.rows, "as a mask at 1 x 2 px a character")
    o.send({ type = "fn", down = true })
    local sfx = o.send({ type = "fn", down = false })
    local logo_masks = 0
    for _, e in ipairs(sfx) do
      if e.op == "mask" and e.x < menu_p.x + menu_p.w then logo_masks = logo_masks + 1 end
    end
    check(logo_masks >= 1 and logo_masks <= 1 + menu.rows,
      "a full redraw is one mask, plus the band's rows (" .. logo_masks .. ")")
    local a = bar("omarchy", { power = { adaptive = false } })
    a.start()
    local m = a.root.bar.layers.media[1].key
    check(m.started ~= nil, "the sheen starts when the bar appears")
    local glint, logo = look.about_colors.glint, look.about_colors.logo
    a.run_to(0.5)
    local lit = 0
    for col = 0, m.cols - 1 do
      if m:colour(col, 0) == glint then lit = lit + 1 end
    end
    check(lit > 0 and lit <= 5, "mid-sweep: the band lights at most 5 cells of a row (" .. lit .. ")")
    -- Holding Fn across sheen ticks must NOT freeze the sheen on release
    a.at(0.51).send({ type = "fn", down = true })
    a.run_to(0.65)
    a.at(0.66).send({ type = "fn", down = false })
    check(a.rt:next_wake(0.66) > 0 and a.rt:next_wake(0.66) <= 25,
      "fn hold does not drop sheen wake (" .. a.rt:next_wake(0.66) .. " ms)")
    local frames = (m.cols + m.rows * 2 + 4)
    a.run_to(frames * 0.025 + 0.1)
    check(m.started == nil, "the sweep ends after its " .. frames .. " frames")
    local all_logo = true
    for row = 0, m.rows - 1 do
      for col = 0, m.cols - 1 do
        if m:colour(col, row) ~= logo then all_logo = false end
      end
    end
    check(all_logo, "and leaves the logo all green")
    check(a.rt:next_wake(a.now) > 20000, "by default it plays once: no more ticks (power's dim is next)")
    local pfx = a.at(a.now + 0.5).send({ type = "touch", phase = "down", slot = 0, x = 30 })
    eq(m:colour(0, 0), look.about_colors.pressed, "pressed: the logo in the accent colour")
    local masks = 0
    for _, e in ipairs(pfx) do if e.op == "mask" then masks = masks + 1 end end
    eq(masks, 1, "pressing redraws the logo as one mask")
    a.at(a.now + 0.1).send({ type = "touch", phase = "up", slot = 0, x = 30 })
    eq(m:colour(0, 0), logo, "released: green again")
    a.run_to(100)
    eq(a.level, 0, "bar off")
    a.at(101).send({ type = "touch", phase = "down", slot = 0, x = 1000 })
    check(m.started ~= nil, "waking the bar plays the sheen again")

    -- opts.sheen_repeat: rest 4 s after each sweep and sweep again
    local r = bar("omarchy", { power = { adaptive = false }, sheen_repeat = true })
    r.start()
    local rk = r.root.bar.layers.media[1].key
    r.run_to(frames * 0.025 + 0.1)
    local rest = r.rt:next_wake(r.now)
    check(rk.started == nil and rest > 3000 and rest <= 4000, "repeat: it rests 4 s after a sweep (" .. rest .. " ms)")
    local ended = r.now
    r.run_to(ended + 3.5)
    check(rk.started == nil, "repeat: still resting at 3.5 s")
    r.run_to(ended + 4.2)
    check(rk.started ~= nil, "repeat: and sweeps again")
  end

  local s = bar("omarchy", { pixel_shift = true })
  s.start()
  eq(s.root.bar.layers.media[1].x, 11, "with pixel shift, rows leave 11 px at the ends")
  local last = s.root.bar.layers.fkeys[12]
  eq(last.x + last.w, 1997, "and at the right end")
end

-- 7f. Builds on wake (themes/tte, omarchy-tte) ------------------------------
do
  local tmp = os.tmpname()
  os.remove(tmp)
  -- a theme built on omarchy-tte passing explicit opts.tte
  local function theme(name, settings, src)
    os.execute("mkdir -p " .. tmp .. "/" .. name)
    local f = assert(io.open(tmp .. "/" .. name .. "/theme.lua", "w"))
    if src then f:write(src) else
      f:write('local t = import("omarchy-tte")\nreturn { new = function(opts)\n')
      f:write('  local o = {}; for k, v in pairs(opts or {}) do o[k] = v end\n  o.tte = {\n')
      for k, v in pairs(settings) do
        f:write(("    %s = %s,\n"):format(k, type(v) == "string" and ("%q"):format(v) or tostring(v)))
      end
      f:write("  }\n  return t.new(o)\nend }\n")
    end
    f:close()
  end
  local roots = { tmp, root .. "/themes" }
  local lit = { power = { adaptive = false, dim = 1e6, off = 1e6 } }

  for _, e in ipairs({ "decrypt", "rain", "middleout" }) do
    theme("tte-" .. e, { effect = e })
    local a = bar("tte-" .. e, lit, roots)
    local fx = a.start()
    local st, logo = a.root.stage, a.root.bar.layers.media[1].key
    eq(st.effect and st.effect.name, e, e .. ": the bar builds at start")
    check(logo.started == nil, e .. ": the logo's sheen waits for the build")
    eq(a.rt:next_wake(0), 17, e .. ": the next frame in 1/60 s")
    local blank
    for _, c in ipairs(fx) do
      if c.op == "fill" and c.x == 0 and c.w == 2008 and c.h == 60 and c.color == 0 then blank = true end
    end
    check(blank, e .. ": the build starts from a blank strip")
    -- No wasted pre-build bar draw before st:begin blanks the strip
    eq(fx[1] and fx[1].op .. " " .. fx[1].color, "fill 0", e .. ": first draw on start is the black blank")
    local t = 0
    while st.effect and t < 3 do t = t + 0.01; a.run_to(t) end
    check(st.effect == nil, e .. ": done by 3 s")
    check(logo.started ~= nil, e .. ": then the sheen plays")
    local last = tostring(a.log[#a.log])
    check(last:match("^tte " .. e .. ": %d+ frames in") ~= nil, e .. ": logs " .. last)
    eq(st:next_wake(), nil, e .. ": no frame left asked for")
  end

  -- a touch during a build finishes it and presses the key under it
  local a = bar("omarchy-tte", lit)
  local st = a.root.stage
  a.start()
  a.run_to(0.2)
  check(st.effect ~= nil, "touch: building at 0.2 s")
  a.at(0.21).send({ type = "touch", phase = "down", slot = 0, x = 1126 })
  check(st.effect == nil, "touch: a touch finishes the build")
  eq(a.keys[#a.keys], "+164", "touch: and presses the key under it")
  check(a.root.bar.layers.media[1].key.started ~= nil, "touch: the sheen starts")

  -- Fn during a build finishes it, and the Fn row opens
  local b = bar("omarchy-tte", lit)
  st = b.root.stage
  b.start()
  b.run_to(0.2)
  b.at(0.21).send({ type = "fn", down = true })
  eq(b.root.bar.current, "fkeys", "fn: the Fn row shows")
  eq(st.effect and st.effect.name, "open", "fn: and opens")
  b.run_to(0.5)
  check(st.effect == nil, "fn: opened by 0.5 s")
  b.at(0.6).send({ type = "fn", down = false })
  eq(st.effect and st.effect.name, "open", "fn: and back")
  theme("tte-instant-fn", { fn_effect = false })
  local i = bar("tte-instant-fn", lit, roots)
  i.start()
  i.run_to(2)
  local fx = i.at(2.1).send({ type = "fn", down = true })
  check(i.root.stage.effect == nil and count(fx, "flush") == 1, "fn_effect = false: the row switches at once")

  -- Fn waking a dark bar runs a wake build (NOT clobbered by fn_effect open)
  do
    local fd = bar("omarchy-tte", { power = { adaptive = false, dim = 2, off = 3 } })
    fd.start()
    fd.run_to(4)
    eq(fd.level, 0, "fn-from-dark: bar off")
    fd.at(5).send({ type = "fn", down = true })
    local fst = fd.root.stage
    check(fst.effect ~= nil and fst.effect.name ~= "open" and fst.wake == true,
      "fn-from-dark: plays wake build, not clobbered by open (" .. tostring(fst.effect and fst.effect.name) .. ")")
  end

  -- the lid closing (the bar going dark) drops the build
  local c = bar("omarchy-tte", lit)
  c.start()
  c.run_to(0.2)
  c.at(0.21).send({ type = "lid", closed = true })
  check(c.root.stage.effect == nil and c.rt:next_wake(0.21) == -1, "dark: the build stops, no frames asked for")
  c.at(1).send({ type = "lid", closed = false })
  check(c.root.stage.effect ~= nil, "dark: opening the lid builds again")

  -- random: another build each wake; a touch on the dark bar wakes it
  local r = bar("omarchy-tte", { power = { adaptive = false, dim = 2, off = 3 } })
  st = r.root.stage
  r.start()
  local first = st.effect and st.effect.name
  r.run_to(4)
  eq(r.level, 0, "random: the bar went dark")
  r.at(5).send({ type = "touch", phase = "down", slot = 0, x = 1126 })
  local second = st.effect and st.effect.name
  check(second ~= nil and second ~= first, ("random: a different build on wake (%s, then %s)"):format(
    tostring(first), tostring(second)))
  eq(#r.keys, 0, "random: the waking touch presses nothing")

  -- repeat_every: build again
  theme("tte-repeat", { effect = "middleout", repeat_every = 1 })
  local p = bar("tte-repeat", lit, roots)
  p.start()
  p.run_to(0.6)
  check(p.root.stage.effect == nil, "repeat: the first build ended")
  p.run_to(1.7)
  check(p.root.stage.effect ~= nil, "repeat: another a second later")

  -- bad settings and incomplete palette fail the theme at load
  theme("tte-bad", { effect = "nosuch" })
  local rt, err = runtime.load("tte-bad", memory.theme_host(roots))
  check(rt == nil and tostring(err):find("tte: effect must be", 1, true) ~= nil,
    "settings: a bad effect: " .. tostring(err))
  theme("tte-badpal", nil, [[
    local tte, amiga = import("tte"), import("amigaos13")
    return { new = function(opts)
      return tte.wrap(amiga.new(opts), { colors = { palette = {}, accent = 0, glint = 0xffffff } })
    end }]])
  rt, err = runtime.load("tte-badpal", memory.theme_host(roots))
  check(rt == nil and tostring(err):find("palette%[", 1) ~= nil, "bad palette rejected at load: " .. tostring(err))

  -- tte wraps any theme built on base: and a frame allocates nothing.
  local wrap_base = has_apple and "apple" or "amigaos13"
  theme("base-tte", nil, ([[
    local tte, inner = import("tte"), import(%q)
    return { new = function(opts)
      return tte.wrap(inner.new(opts), { settings = { repeat_every = 0.1, log = false },
        colors = { palette = import("tui").palette, accent = 0x7aa2f7, glint = 0xffffff } })
    end }
  ]]):format(wrap_base))
  local App = require("core.app")
  local app = assert(App.new({ theme = "base-tte", theme_opts = lit }, memory.theme_host(roots)))
  local nop = function() end
  local frames = 0
  local ports = {
    display = { len = 2008, height = 60, fill = nop, blit = nop, mask = nop,
      present = function() frames = frames + 1 end },
    keys = { send = nop }, log = nop,
    backlight = { level = 2, max = 2, set = nop, panel = function() return nil end },
  }
  assert(app:start(ports, 0, false, false))
  local now = 0
  local function run_to(t)
    while true do
      local ms = app:next_wake(now)
      if ms < 0 or now + ms / 1000 > t then break end
      now = now + ms / 1000
      app:turn(now, nop)
    end
  end
  local jit_on = jit and jit.status()
  if jit then jit.off() end
  run_to(5)                                   -- every build at least once
  local function grow(secs)
    collectgarbage(); collectgarbage()
    collectgarbage("stop")
    local before, f0 = collectgarbage("count"), frames
    run_to(now + secs)
    local g = (collectgarbage("count") - before) * 1024
    collectgarbage("restart")
    return g, frames - f0
  end
  local g5, n5 = grow(5)
  local g20, n20 = grow(20)
  if jit and jit_on then jit.on() end
  check(n20 > 600, "frames: builds kept playing (" .. n20 .. " presents in 20 s)")
  check(g20 - g5 < 1024, ("frames: a frame allocates nothing (%d B over %d frames, %d B over %d)"):format(
    g5, n5, g20, n20))
  os.execute("rm -rf " .. tmp)
end

-- 8. The app on memory ports (core/app.lua, test/memory.lua) -----------------
do
  -- core/ is pure: it requires only core modules (the lint keeps io, os,
  -- debug and package out of it)
  for _, name in ipairs({ "app", "cli", "guru", "keycodes", "runtime", "topaz", "touch" }) do
    local src = assert(read(root .. "/core/" .. name .. ".lua"))
    for mod in src:gmatch("require%s*%(?%s*[\"']([^\"']+)[\"']") do
      check(mod:find("^core%.") ~= nil, "core/" .. name .. ".lua requires only core modules, not " .. mod)
    end
  end
  local s = memory.session("amigaos13", { panel = 0.95 })
  s.start()
  check((s.state.ops.mask or 0) > 0, "app start: the theme draws through the display port")
  eq(s.state.flushes[1], "0+2008", "app start: one full present")
  eq(s.state.level, 2, "app start: the panel's brightness reaches power (95%: level 2)")
  s.tap(1126)
  eq(table.concat(s.state.keys, " "), "+164 -164", "app: a tap reaches the keys port")

  local dim = memory.session("amigaos13", { panel = 0.1 })
  dim.start()
  eq(dim.state.level, 1, "app: the backlight port's panel (10%) sets the level")

  -- held keys are released when the digitizer goes away
  s.state.keys = {}
  s.touch("down", 1126)
  s.lift()
  eq(table.concat(s.state.keys, " "), "+164 -164", "app: lift_all releases a held key")
  s.lift()
  eq(#s.state.keys, 2, "app: and lifts nothing twice")

  -- a burst of activity in one turn reaches the theme once
  local seen = 0
  local handle = s.rt.handle
  s.rt.handle = function(rt, ev)
    if ev.type == "activity" then seen = seen + 1 end
    return handle(rt, ev)
  end
  s.run({ { s.state.t, function(app) app:activity("a"); app:activity("b"); app:activity("c") end },
    { s.state.t + 0.1, "activity" }, { s.state.t + 0.2, "stop" } })
  eq(seen, 2, "app: back-to-back activity counts once per turn")

  -- wakes: the omarchy sheen runs on ticks the app asks for
  local o = memory.session("omarchy", { power = { adaptive = false } })
  o.start()
  local after_start = o.state.ops.mask or 0
  o.run_to(3)
  check((o.state.ops.mask or 0) > after_start, "app: the sheen's ticks reach the display")

  -- theme errors: at start the app fails; later the runtime logs them,
  -- redraws the whole strip (root:redraw) and the daemon keeps running
  local tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p " .. tmp .. "/boom")
  local f = assert(io.open(tmp .. "/boom/theme.lua", "w"))
  f:write([[ return { new = function() return {
    handle = function(_, ev, out)
      if ev.type == "touch" then out:fill(0, 0, 5, 5, 0xff0000); error("boom", 0) end
      if ev.type == "start" and ev.fn then error("bad start", 0) end
      out:fill(0, 0, 10, 10, 0)
    end,
    redraw = function(_, out) out:fill(0, 0, 2008, 60, 0x123456) end,
  } end } ]])
  f:close()
  local roots = { tmp, root .. "/themes" }
  local sok, serr = memory.session("boom", { roots = roots }).start(true)
  check(not sok and tostring(serr):find("bad start") ~= nil,
    "app: a theme error at start fails start: " .. tostring(serr))
  local b = memory.session("boom", { roots = roots, record = true })
  b.start()
  b.touch("down", 5)
  check(tostring(b.state.log[#b.state.log]):find("theme error on touch: boom", 1, true) ~= nil,
    "app: a later theme error reaches the log port: " .. tostring(b.state.log[#b.state.log]))
  local calls = b.state.calls
  local last = calls[#calls]
  eq(last and last.op, "flush", "app: after a theme error the strip is presented")
  eq(b.state.flushes[#b.state.flushes], "0+2008", "app: whole, because it was redrawn")
  eq(calls[#calls - 1] and calls[#calls - 1].color, 0x123456, "app: by the theme's redraw")
  b.touch("up", 5)
  check(b.stop() == true, "app: and the loop keeps running")
  os.execute("rm -rf " .. tmp)

  -- a whole run: a script of steps, the app's own wakes between them ------
  local r = memory.session("amigaos13", { power = { adaptive = false } })
  local ok = r.run({
    { 0.1, "touch", "down", 1126 }, { 0.2, "touch", "up", 1126 },   -- play
    { 0.5, "touch", "down", 1899, 1 },                              -- volume up, still held at stop
    { 1.0, "stop" },
  })
  check(ok == true, "run: returns true on stop")
  eq(table.concat(r.state.keys, " "), "+164 -164 +115 -115", "run: keys, and a key held at stop is released")
  check(next(r.app.active) == nil, "run: nothing held after stop")
  eq(r.state.t, 1.0, "run: the clock stops at the stop step")

  local fs = memory.session("amigaos13", { power = { adaptive = false } })
  fs.run({ { 0.1, "touch", "down", 100 }, { 0.2, "touch", "up", 100 }, { 0.3, "stop" } }, true)
  eq(table.concat(fs.state.keys, " "), "+59 -59", "run: Fn held at start shows the F-keys")

  -- the loop's turns match driving the steps by hand: the sheen's ticks
  local stepped = memory.session("omarchy", { power = { adaptive = false } })
  stepped.start()
  stepped.run_to(3.0)
  local looped = memory.session("omarchy", { power = { adaptive = false } })
  looped.run({ { 3.0, "stop" } })
  eq(looped.state.ops.mask, stepped.state.ops.mask, "run: the same masks as stepping to 3 s")
  eq(looped.state.effects, stepped.state.effects, "run: the same effects as stepping to 3 s")
  local looped_root = looped.app.rt.root --[[@as any]]
  check(looped_root.bar.layers.media[1].key.started == nil, "run: the sheen's sweep ran to its end")

  local tmp2 = os.tmpname()
  os.remove(tmp2)
  os.execute("mkdir -p " .. tmp2 .. "/boom2")
  local bf = assert(io.open(tmp2 .. "/boom2/theme.lua", "w"))
  bf:write([[ return { new = function() return { handle = function(_, ev)
    if ev.type == "start" then error("bad start", 0) end end } end } ]])
  bf:close()
  local bad2 = memory.session("boom2", { roots = { tmp2, root .. "/themes" } })
  local rok, rerr = bad2.run({ { 1, "stop" } })
  check(not rok and tostring(rerr):find("bad start", 1, true) ~= nil, "run: a theme error at start: " .. tostring(rerr))
  os.execute("rm -rf " .. tmp2)

  -- no garbage per move through the whole loop (wait, wake, read, dispatch).
  -- Heap growth over 1000 moves, then two windows of 5000: garbage per
  -- move grows both 5000-move windows; a JIT trace compiled late (about
  -- 1 kB, once) lands in one at most, so the smaller one is compared.
  local a2 = memory.session("amigaos13", { power = { adaptive = false } })
  local script, marks = {}, {}
  local t = 0.1
  script[1] = { t, "touch", "down", 1126 }
  for k = 1, 11500 do
    t = t + 0.016
    script[#script + 1] = { t, "touch", "move", 1060 + k % 100 }
    if k == 500 or k == 1500 or k == 6500 or k == 11500 then
      script[#script + 1] = { t, function()
        if k == 500 then collectgarbage(); collectgarbage(); collectgarbage("stop") end
        marks[#marks + 1] = collectgarbage("count") * 1024
      end }
    end
  end
  script[#script + 1] = { t + 1, "stop" }
  a2.run(script)
  collectgarbage("restart")
  local m1 = marks[2] - marks[1]
  local m5 = math.min(marks[3] - marks[2], marks[4] - marks[3])
  check(m5 - m1 < 1024,
    ("run: moves through the loop allocate nothing (%d B over 1000, %d B over 5000)"):format(m1, m5))
end

-- 9. The command line (core/cli.lua) and loading (App.new) ------------------
do
  local cli = require("core.cli")
  local App = require("core.app")
  local c = assert(cli.parse({}, "/t"))
  eq(c.mode, "run", "cli: the daemon by default")
  eq(c.app.theme .. " " .. table.concat(c.host.themes, ","), "omarchy /t",
    "cli: default theme in the default directory")
  check(not c.app.debug and not c.host.verbose and not c.host.raw, "cli: quiet by default")
  c = assert(cli.parse({ "-vv", "--theme", "apple", "--dim", "5", "--off", "10", "--no-adaptive",
    "--pixel-shift", "--double-fn", "300", "--card", "/dev/dri/card9", "--cache", "/c" }, "/t"))
  eq(c.app.theme_opts.power.dim .. "/" .. c.app.theme_opts.power.off, "5/10", "cli: --dim, --off")
  check(c.app.theme_opts.power.adaptive == false and c.app.theme_opts.pixel_shift == true
    and c.app.theme_opts.double_fn == 300, "cli: --no-adaptive, --pixel-shift, --double-fn")
  check(c.app.debug and c.host.verbose and c.host.raw, "cli: -vv is verbose, raw and debug")
  eq(c.host.card .. " " .. c.host.cache, "/dev/dri/card9 /c", "cli: device options go to host")
  c = assert(cli.parse({ "--render", "/o.ppm", "--fn", "--tap", "1126", "--at", "0.4", "--theme", "/x/y/mine/" }, "/t"))
  eq(c.mode .. " " .. c.render.out .. " " .. tostring(c.render.fn) .. " " .. c.render.tap .. " " .. c.render.at,
    "render /o.ppm true 1126 0.4", "cli: --render, --fn, --tap, --at")
  eq(table.concat(c.host.themes, ",") .. " " .. c.app.theme, "/x/y,/t mine",
    "cli: a theme path prepends its parent while keeping the default themes dir")
  eq(table.concat(assert(cli.parse({ "--theme", "/solo" }, "/t")).host.themes, ","), "/,/t",
    "cli: a theme at the root")
  c = assert(cli.parse({ "--theme", "omarchy/" }, "/t"))
  eq(c.app.theme .. " " .. table.concat(c.host.themes, ","), "omarchy /t",
    "cli: trailing slash on a relative theme name")
  eq(assert(cli.parse({ "--listen" }, "/t")).mode, "listen", "cli: --listen")
  c = assert(cli.parse({ "--decode", "/a/b.png", "--cache", "/c" }, "/t"))
  eq(c.mode .. " " .. c.decode .. " " .. c.host.cache, "decode /a/b.png /c", "cli: --decode PNG --cache DIR")
  local none, msg, code = cli.parse({ "--bogus" }, "/t")
  check(none == nil and code == 2 and tostring(msg):find("unknown argument --bogus", 1, true) ~= nil,
    "cli: bad argument, 2")
  none, msg, code = cli.parse({ "--dim" }, "/t")
  check(none == nil and code == 2 and tostring(msg):find("needs a value", 1, true) ~= nil, "cli: missing value, 2")
  none, msg, code = cli.parse({ "--dim", "soon" }, "/t")
  check(none == nil and code == 2 and tostring(msg):find("finite number expected", 1, true) ~= nil,
    "cli: not a number, 2")
  none, msg, code = cli.parse({ "--dim", "nan" }, "/t")
  check(none == nil and code == 2, "cli: NaN rejected")
  none, msg, code = cli.parse({ "--dim", "-1" }, "/t")
  check(none == nil and code == 2, "cli: negative --dim rejected")
  none, msg, code = cli.parse({ "--dim", "60", "--off", "30" }, "/t")
  check(none == nil and code == 2, "cli: --off <= --dim rejected")
  none, msg, code = cli.parse({ "--tap", "1.5" }, "/t")
  check(none == nil and code == 2, "cli: fractional --tap rejected")
  none, msg, code = cli.parse({ "--probe", "--listen" }, "/t")
  check(none == nil and code == 2, "cli: conflicting modes rejected")
  none, msg, code = cli.parse({ "-h" }, "/t")
  check(none == nil and code == 0 and msg == cli.USAGE, "cli: --help, 0")

  -- App.new loads the theme and touches nothing else
  local app, err = App.new({ theme = "nosuch" }, memory.theme_host({ root .. "/themes" }))
  check(app == nil and tostring(err):find("theme nosuch not found", 1, true) ~= nil,
    "app: a missing theme: " .. tostring(err))
  local seen
  local host = memory.theme_host({ root .. "/themes" })
  host.loaded = function(name, images) seen = name .. " " .. images end
  app = assert(App.new({ theme = "amigaos13" }, host))
  eq(seen, "amigaos13 1", "app: tells the theme host once the theme is in")
  eq(app.ports, nil, "app: no ports until start")
end

print(("%s: %d checks, %d failed"):format(_VERSION .. (jit and (" / " .. jit.version) or ""), checks, failures))
os.exit(failures == 0 and 0 or 1)
