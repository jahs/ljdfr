-- Golden frames: themes run through the real app (core/app.lua) on memory
-- ports with the real pixel code (adapters/linux/strip.lua on an
-- in-memory buffer). Every step's strip is hashed and compared with
-- test/golden/<scenario>.txt, together with what the step drew and sent,
-- so a refactor must keep every pixel and its timing. LuaJIT only.
--
--   luajit test/golden.lua              check (part of `make test`)
--   luajit test/golden.lua --update     re-baseline after an intended change
--   luajit test/golden.lua --ppm DIR    also write the strip at the first
--                                       differing steps, to look at
--
-- The omarchy scenarios depend on the generated omarchy-assets (palette,
-- About logo): regenerating them with other inputs is an intended change.
local here = (arg and arg[0] or "test/golden.lua"):match("^(.*)/[^/]*$") or "."
local root = here .. "/.."
package.path = root .. "/?.lua;" .. root .. "/adapters/linux/?.lua;" .. package.path

local bit = require("bit")
local themehost = require("themehost")
local Strip = require("strip")
local appletbdrm = require("appletbdrm")
local memory = require("test.memory")

local update, ppm_dir = false, nil
local i = 1
while arg[i] do
  if arg[i] == "--update" then update = true
  elseif arg[i] == "--ppm" then i = i + 1; ppm_dir = arg[i]
  else io.stderr:write("usage: luajit test/golden.lua [--update] [--ppm DIR]\n"); os.exit(2) end
  i = i + 1
end

-- FNV-1a, 64-bit, over the strip's pixels in strip order (row by row,
-- left to right), so it does not depend on how a display lays them out.
-- Only the colour (RGB) counts: the top byte is the X of XRGB8888, which
-- the display ignores (blit copies an image's alpha into it, fill and
-- mask write 0), so two ways of drawing the same picture hash the same.
local function hash(strip)
  local h = 14695981039346656037ULL
  for y = 0, strip.height - 1 do
    for x = 0, strip.len - 1 do
      h = bit.bxor(h, bit.band(strip:pixel(x, y), 0xffffff)) * 1099511628211ULL
    end
  end
  return bit.tohex(h)
end

-- Steps: { t, what, ... } at clock time t, each one loop turn:
--   "turns", t_end, dt   a turn every dt up to t_end (ticks when due)
--   "touch", phase, x    "fn", down    "activity"
local SCENARIOS = {
  {
    name = "omarchy", theme = "omarchy",
    opts = { power = { adaptive = false, dim = 1e6, off = 1e6 } },
    steps = {
      { 0.025, "turns", 1.0, 0.025 },          -- the sheen
      { 1.01, "touch", "down", 30 },            -- press the logo mid-sweep
      { 1.025, "turns", 1.3, 0.025 },
      { 1.31, "touch", "up", 30 },
      { 1.325, "turns", 3.5, 0.025 },           -- the sweep ends
      { 3.6, "fn", true }, { 3.7, "fn", false }, -- full redraws both ways
      { 3.8, "touch", "down", 1126 }, { 3.9, "touch", "up", 1126 },
    },
  },
  {
    name = "omarchy-shift", theme = "omarchy",
    opts = { pixel_shift = true, power = { adaptive = false, dim = 1e6, off = 1e6 } },
    steps = {
      { 0.025, "turns", 0.5, 0.025 },
      { 0.51, "fn", true }, { 0.6, "fn", false },
      { 0.625, "turns", 3.5, 0.025 },
      { 4, "turns", 200, 1 },                    -- pixel shift steps
    },
  },
  {
    name = "apple", theme = "apple",
    opts = { power = { adaptive = false, dim = 5, off = 10 } },
    steps = {
      { 0.1, "touch", "down", 1126 }, { 0.2, "touch", "move", 1300 },  -- slide off play
      { 0.3, "touch", "move", 1130 }, { 0.4, "touch", "up", 1130 },    -- and back
      { 0.5, "fn", true },
      { 0.6, "touch", "down", 100 }, { 0.7, "touch", "up", 100 },      -- F1
      { 0.8, "fn", false },
      { 0.9, "touch", "down", 20 }, { 1.0, "touch", "up", 20 },        -- the empty slot: nothing
      { 1.5, "turns", 12, 0.5 },                                       -- dim, then off
      { 12.1, "touch", "down", 1126 }, { 12.2, "touch", "up", 1126 },  -- a tap only wakes
    },
  },
  {
    -- amigaos13: Workbench 1.3 gadgets in Topaz; a press (complemented),
    -- slide-off, Fn and F1, dim and off
    name = "amigaos13", theme = "amigaos13",
    opts = { power = { adaptive = false, dim = 5, off = 10 } },
    steps = {
      { 0.1, "touch", "down", 1126 }, { 0.2, "touch", "move", 1300 },
      { 0.3, "touch", "move", 1130 }, { 0.4, "touch", "up", 1130 },
      { 0.5, "fn", true },
      { 0.6, "touch", "down", 80 }, { 0.7, "touch", "up", 80 },
      { 0.8, "fn", false },
      { 1.5, "turns", 12, 0.5 },
      { 12.1, "touch", "down", 1126 }, { 12.2, "touch", "up", 1126 },
    },
  },
  {
    -- omarchy-tte: the random build at start (seeded from the start time),
    -- cut short by a press; the Fn row opening both ways; then dark, and
    -- a waking touch plays another build to its end, and the sheen
    name = "omarchy-tte", theme = "omarchy-tte",
    opts = { power = { adaptive = false, dim = 4, off = 5 } },
    steps = {
      { 0.01, "turns", 0.4, 0.01 },
      { 0.405, "touch", "down", 1126 }, { 0.45, "touch", "up", 1126 },
      { 0.46, "turns", 0.6, 0.01 },
      { 0.61, "fn", true }, { 0.62, "turns", 0.8, 0.01 },
      { 0.85, "fn", false }, { 0.86, "turns", 1.05, 0.01 },
      { 1.1, "turns", 6, 0.1 },                  -- dim, then off
      { 6.0, "touch", "down", 1126 }, { 6.005, "touch", "up", 1126 },
      { 6.01, "turns", 7.6, 0.01 },
      { 7.7, "turns", 11, 0.1 },
    },
  },
}

-- layout: "appletbdrm" (the scanout's portrait buffer) or "landscape"
local function run(sc, layout)
  local th = themehost.new({ root .. "/themes" })
  local strip = layout == "landscape" and Strip.memory(2008, 60) or appletbdrm.headless(60, 2008)
  local opts = {}
  for k, v in pairs(sc.opts) do opts[k] = v end
  opts.host, opts.display = th, strip:port(th.pixels)
  local s = memory.session(sc.theme, opts)
  local st = s.state
  local lines, frames = {}, {}
  local seen_effects, seen_keys, h = -1, 0, nil
  local function step(label)
    if st.effects ~= seen_effects then h = hash(strip); seen_effects = st.effects end
    local keys = {}
    for k = seen_keys + 1, #st.keys do keys[#keys + 1] = st.keys[k] end
    seen_keys = #st.keys
    lines[#lines + 1] = ("%-14s %s effects=%d level=%d keys=%s"):format(label, h, st.effects, st.level,
      #keys > 0 and table.concat(keys, " ") or "-")
    frames[#lines] = ppm_dir and strip:ppm() or nil
  end
  s.start(); step("start")
  for _, x in ipairs(sc.steps) do
    local t, what = x[1], x[2]
    if what == "turns" then
      for k = 0, math.floor((x[3] - t) / x[4] + 0.5) do
        s.at(t + k * x[4]).turn(); step(("turn %.3f"):format(t + k * x[4]))
      end
    elseif what == "touch" then
      s.at(t).touch(x[3], x[4]); step(("%s %d"):format(x[3], x[4]))
    elseif what == "fn" then
      s.at(t).fn(x[3]); step("fn " .. (x[3] and "down" or "up"))
    elseif what == "activity" then
      s.at(t).activity(); step("activity")
    end
  end
  return lines, frames
end

local function read_lines(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local t = {}
  for l in f:lines() do t[#t + 1] = l end
  f:close()
  return t
end

local failed = 0

local has_apple = (function()
  local f = io.open(root .. "/themes/apple/theme.lua", "rb")
  if f then f:close(); return true end
  return false
end)()

-- apple must draw Apple's pixels exactly: every key, up and down, on both
-- layers, against Apple's own images' hashes (tools/mktheme_apple.py
-- EXPECTED, carried in the theme as M.expected).
if has_apple then
  local th = themehost.new({ root .. "/themes" })
  local strip = Strip.memory(2008, 60)
  local s = memory.session("apple", { host = th, display = strip:port(th.pixels),
    power = { adaptive = false, dim = 1e6, off = 1e6 } })
  assert(s.start())
  local expected = s.rt.modules.apple.expected
  local function key_hash(p)
    local h = 14695981039346656037ULL
    for y = 0, strip.height - 1 do
      for x = p.x, p.x + p.w - 1 do h = bit.bxor(h, bit.band(strip:pixel(x, y), 0xffffff)) * 1099511628211ULL end
    end
    return bit.tohex(h)
  end
  local t, n, bad = 1, 0, {}
  local function check_key(p, suffix)
    n = n + 1
    local want, got = expected[p.key.label .. suffix], key_hash(p)
    if got ~= want then bad[#bad + 1] = ("%s%s: %s, Apple's %s"):format(p.key.label, suffix, got, tostring(want)) end
  end
  for _, layer in ipairs({ "media", "fkeys" }) do
    if layer == "fkeys" then t = t + 1; s.at(t).fn(true) end
    for _, p in ipairs((s.rt.root --[[@as any]]).bar.layers[layer]) do
      check_key(p, "_u")
      t = t + 0.1; s.at(t).touch("down", p.x + 5, 0)
      check_key(p, "_d")
      t = t + 0.1; s.at(t).touch("up", p.x + 5, 0)
    end
  end
  if #bad == 0 and n == 44 then
    print(("golden apple: all %d key images drawn with Apple's pixel hashes"):format(n))
  else
    failed = failed + 1
    print(("FAIL golden apple: %d of %d key images differ from Apple's"):format(#bad, n))
    for j = 1, math.min(5, #bad) do print("  " .. bad[j]) end
  end
else
  print("golden apple: skipped (themes/apple/ not built)")
end

-- Every omarchy-tte build ends in exactly omarchy's pixels: run each to
-- 6 s (build, then the sheen, both over) and compare with omarchy at 6 s.
do
  local tmp = os.tmpname()
  os.remove(tmp)
  local function final(theme, roots)
    local th = themehost.new(roots)
    local strip = Strip.memory(2008, 60)
    local s = memory.session(theme, { host = th, display = strip:port(th.pixels),
      power = { adaptive = false, dim = 1e6, off = 1e6 } })
    assert(s.start())
    s.run_to(6)
    return hash(strip)
  end
  -- tte wraps any base theme: on amigaos13 its reveal paints the bar's
  -- own background (Workbench blue), and the build ends in its pixels
  os.execute("mkdir -p " .. tmp .. "/tte-amiga")
  local af = assert(io.open(tmp .. "/tte-amiga/theme.lua", "w"))
  af:write([[
    local tte, amiga = import("tte"), import("amigaos13")
    return { new = function(opts)
      return tte.wrap(amiga.new(opts), { settings = { effect = "rain", log = false },
        colors = { palette = import("tui").palette, accent = amiga.colors.orange, glint = amiga.colors.white } })
    end }
  ]])
  af:close()
  local agot, awant = final("tte-amiga", { tmp, root .. "/themes" }), final("amigaos13", { root .. "/themes" })
  if agot == awant then
    print("golden tte on amigaos13: ends in amigaos13's pixels")
  else
    failed = failed + 1
    print(("FAIL golden tte on amigaos13: ends in %s, amigaos13 is %s"):format(agot, awant))
  end
  local want = final("omarchy", { root .. "/themes" })
  for _, e in ipairs({ "decrypt", "rain", "middleout" }) do
    os.execute("mkdir -p " .. tmp .. "/tte-" .. e)
    local f = assert(io.open(tmp .. "/tte-" .. e .. "/theme.lua", "w"))
    f:write(([[
      local t = import("omarchy-tte")
      return { new = function(opts)
        local o = {}; for k, v in pairs(opts or {}) do o[k] = v end
        o.tte = { effect = %q }
        return t.new(o)
      end }
    ]]):format(e))
    f:close()
    local got = final("tte-" .. e, { tmp, root .. "/themes" })
    if got == want then
      print(("golden tte %s: ends in omarchy's pixels"):format(e))
    else
      failed = failed + 1
      print(("FAIL golden tte %s: ends in %s, omarchy is %s"):format(e, got, want))
    end
  end
  os.execute("rm -rf " .. tmp)
end

for _, sc in ipairs(SCENARIOS) do
  if sc.theme == "apple" and not has_apple then
    print("golden apple: skipped (themes/apple/ not built)")
  else
  local path = root .. "/test/golden/" .. sc.name .. ".txt"
  local lines, frames = run(sc, "appletbdrm")
  -- the same pixels whatever the buffer layout
  local other = run(sc, "landscape")
  local same = #other == #lines
  for k = 1, #lines do if other[k] ~= lines[k] then same = false end end
  if not same then
    failed = failed + 1
    print(("FAIL golden %s: the landscape layout draws differently from appletbdrm's"):format(sc.name))
  end
  if update then
    local f = assert(io.open(path, "w"))
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
    print(("golden %s: wrote %d steps"):format(sc.name, #lines))
  else
    local want = read_lines(path)
    local bad = {}
    if not want then
      bad[1] = 0
    else
      for k = 1, math.max(#want, #lines) do
        if want[k] ~= lines[k] then bad[#bad + 1] = k end
      end
    end
    if #bad == 0 then
      print(("golden %s: %d steps match%s"):format(sc.name, #lines, same and ", on both layouts" or ""))
    else
      failed = failed + 1
      if not want then
        print(("FAIL golden %s: no %s (run with --update)"):format(sc.name, path))
      else
        print(("FAIL golden %s: %d of %d steps differ; first at step %d:"):format(sc.name, #bad, #lines, bad[1]))
        print("  want " .. tostring(want[bad[1]]))
        print("  got  " .. tostring(lines[bad[1]]))
        if ppm_dir then
          for n = 1, math.min(5, #bad) do
            local k = bad[n]
            if frames[k] then
              local out = ("%s/%s-%03d.ppm"):format(ppm_dir, sc.name, k)
              local f = assert(io.open(out, "wb"))
              f:write(frames[k])
              f:close()
              print("  wrote " .. out)
            end
          end
        end
      end
    end
  end
  end
end
os.exit(failed == 0 and 0 or 1)
