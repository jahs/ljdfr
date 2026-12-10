-- FFI adapter tests: PNG decode, the image cache, and the strip's pixel
-- operations (blit, mask, fill) on a headless buffer. LuaJIT only; no
-- devices, no root.
--
--   luajit test/linux.lua
local here = (arg and arg[0] or "test/linux.lua"):match("^(.*)/[^/]*$") or "."
local root = here .. "/.."
package.path = root .. "/?.lua;" .. root .. "/adapters/linux/?.lua;" .. package.path

local ffi = require("ffi")
local bit = require("bit")
local png = require("png")
local strip = require("strip")
local imgcache = require("imgcache")
local sys = require("sys")

local failures, checks = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then failures = failures + 1; print("FAIL " .. what) end
end
local function hex(v) return ("0x%08x"):format(tonumber(v) % 4294967296) end
local function eq(a, b, what) check(a == b, ("%s: got %s, want %s"):format(what, hex(a), hex(b))) end

local function decode(path)
  local data = assert(sys.readall(path))
  local w, h, px = png.decode(data, path)
  assert(w, h)
  return { w = w, h = h, px = px }
end

-- 1. Decode: premultiplied colour, alpha in the top byte ---------------------
-- alpha.png row 0: (255,0,0,a0) (255,255,255,a128) (0,255,0,a255) (10,20,30,a255)
local img = decode(root .. "/test/fixtures/alpha.png")
eq(img.px[0], 0x00000000, "alpha 0: no colour, no coverage")
eq(img.px[1], 0x80808080, "alpha 128: colour premultiplied, coverage 128")
eq(img.px[2], 0xff00ff00, "opaque green")
eq(img.px[3], 0xff0a141e, "opaque (10,20,30)")
local rgb = decode(root .. "/test/fixtures/rgb.png")
local opaque = true
for i = 0, rgb.w * rgb.h - 1 do
  if bit.rshift(rgb.px[i], 24) ~= 255 then opaque = false; break end
end
check(opaque, "an RGB PNG decodes with alpha 255 everywhere")

-- 2. The strip: blit copies, mask mixes fg and bg by coverage ------------------
local function px(s, x, y) return s:pixel(x, y) end
local s = strip.memory(8, 2)
s:fill(0, 0, 8, 2, 0x123456)
s:blit(img, 0, 0, 0, 0, 4, 2)
eq(bit.band(px(s, 1, 0), 0xffffff), 0x808080, "blit copies the premultiplied colour")
eq(bit.band(px(s, 0, 0), 0xffffff), 0x000000, "blit does not blend: alpha 0 is black, not the fill")
local ppm = s:ppm()
check(ppm:byte(#"P6\n8 2\n255\n" + 4) == 128, "ppm ignores the alpha byte (pixel 1 red = 128)")

s:fill(0, 0, 8, 2, 0xffffff)
s:mask(img, 2, 0, 0, 0, 4, 1, 0x102030, 0x405060)
eq(px(s, 2, 0), 0x405060, "mask: coverage 0 is bg")
eq(px(s, 3, 0), bit.bor(bit.lshift(math.floor((0x40 * 127 + 0x10 * 128) / 255 + 0.5), 16),
  bit.lshift(math.floor((0x50 * 127 + 0x20 * 128) / 255 + 0.5), 8),
  math.floor((0x60 * 127 + 0x30 * 128) / 255 + 0.5)), "mask: coverage 128 is halfway")
eq(px(s, 4, 0), 0x102030, "mask: coverage 255 is fg")
eq(px(s, 1, 0), 0xffffff, "mask leaves pixels outside its rectangle")
eq(px(s, 2, 1), 0xffffff, "mask leaves rows outside its rectangle")
-- the same mask twice gives the same pixels: it never reads the strip
local before = px(s, 3, 0)
s:mask(img, 2, 0, 0, 0, 4, 1, 0x102030, 0x405060)
eq(px(s, 3, 0), before, "mask is idempotent")
-- sub-rectangle and clamping
s:mask(img, 7, 0, 2, 0, 4, 1, 0xabcdef, 0)
eq(px(s, 7, 0), 0xabcdef, "mask sub-rectangle: source x 2 (opaque) lands at 7")
s:mask(img, -1, 0, 0, 0, 4, 1, 0, 0)  -- off the strip: ignored, no write
eq(px(s, 0, 0), 0xffffff, "mask off the strip is dropped")

-- 2a. appletbdrm: the portrait layout and the damage rule ---------------------
do
  local appletbdrm = require("appletbdrm")
  local function streq(x, y, what) check(x == y, ("%s: got %s, want %s"):format(what, tostring(x), tostring(y))) end
  local p = appletbdrm.headless(2, 8)          -- 2 px high, padded to 64 per buffer row
  local l = strip.memory(8, 2)
  for _, t in ipairs({ p, l }) do
    t:fill(0, 0, 8, 2, 0xffffff)
    t:blit(img, 0, 0, 0, 0, 4, 2)
    t:mask(img, 2, 0, 0, 0, 4, 1, 0x102030, 0x405060)
    t:fill(6, 1, 2, 1, 0x00ff00)
  end
  local same = true
  for y = 0, 1 do for x = 0, 7 do if p:pixel(x, y) ~= l:pixel(x, y) then same = false end end end
  check(same, "appletbdrm portrait and landscape draw the same strip")
  local raw = ffi.cast("uint32_t *", p.map)
  eq(raw[7 * 64 + (2 - 1 - 1)], 0x00ff00, "appletbdrm: strip (7, 1) is buffer row 7, column height-1-1")
  check(p:ppm() == l:ppm(), "appletbdrm and landscape read back the same PPM")

  -- strip:fill fast paths: portrait (ys=-1), landscape (xs=1), >64 runs,
  -- colour=0, uniform gray (top byte must stay 0x00), arbitrary RGB, and
  -- growing same-colour cache length, checked against a general-stride strip.
  local p60 = appletbdrm.headless(60, 128)
  local l60 = strip.memory(128, 60)
  local tall = strip.new({ map = ffi.new("uint32_t[?]", 16 * 80), len = 16, height = 80,
    origin = 79, xstride = 80, ystride = -1 })
  local tall_l = strip.memory(16, 80)
  local gen = strip.new({ map = ffi.new("uint32_t[?]", 128 * 60 * 2), len = 128, height = 60,
    origin = 0, xstride = 2, ystride = 256 })
  local ops = {
    { 0, 0, 128, 60, 0x363636 },   -- uniform gray (top byte must stay 0x00)
    { 5, 4, 10, 4, 0x1e2e3e },     -- short run populates fill_buf(4)
    { 20, 0, 90, 60, 0x1e2e3e },   -- longer run with SAME colour grows fill_buf(60)
    { 30, 10, 40, 20, 0x000000 },  -- zero fill (ffi.fill)
    { -4, -3, 12, 10, 0xabcdef },  -- clamped negative origin
    { 120, 55, 20, 20, 0x7aa2f7 }, -- clamped far corner
  }
  for _, op in ipairs(ops) do
    p60:fill(op[1], op[2], op[3], op[4], op[5])
    l60:fill(op[1], op[2], op[3], op[4], op[5])
    gen:fill(op[1], op[2], op[3], op[4], op[5])
  end
  local fill_ok = true
  for y = 0, 59 do
    for x = 0, 127 do
      local g = gen:pixel(x, y)
      if p60:pixel(x, y) ~= g or l60:pixel(x, y) ~= g then fill_ok = false; break end
    end
    if not fill_ok then break end
  end
  check(fill_ok, "strip:fill fast paths match general stride across portrait, landscape and all colours")
  eq(p60:pixel(0, 59), 0x00363636, "strip:fill uniform gray keeps top byte 0x00")
  -- padding pixels beyond height=60 on portrait scanout stay untouched (0)
  local p60raw = ffi.cast("uint32_t *", p60.map)
  local pad_ok = true
  for sx = 0, 127 do
    for py = 60, 63 do if p60raw[sx * 64 + py] ~= 0 then pad_ok = false end end
  end
  check(pad_ok, "strip:fill portrait never writes into row padding pixels")
  -- >64-pixel contiguous column fill
  tall:fill(2, 3, 10, 74, 0x123456)
  tall_l:fill(2, 3, 10, 74, 0x123456)
  tall:fill(4, 5, 6, 70, 0x000000)
  tall_l:fill(4, 5, 6, 70, 0x000000)
  check(tall:ppm() == tall_l:ppm(), "strip:fill handles contiguous runs longer than 64 pixels")

  -- one DIRTYFB per present, a clip per column range; the 512-byte rule
  -- holds for the whole request
  local drm = require("drm")
  local clips, view = appletbdrm.clip_array(8)
  local function clip_list(k)
    local t = {}
    for j = 0, k - 1 do t[#t + 1] = ("%d,%d,%d,%d"):format(clips[j].x1, clips[j].y1, clips[j].x2, clips[j].y2) end
    return table.concat(t, " ")
  end
  local k = appletbdrm.clips(2008, 60, { 10, 5, 100, 20 }, 4, view, 8)
  streq(clip_list(k), "0,10,60,15 0,100,60,120", "clips: one per range, buffer coordinates")
  eq(appletbdrm.request_size(60, view, k), 16 * math.ceil((128 + 12 + 900 + 12 + 3600) / 16),
    "clips: request size, as appletbdrm_begin_fb_access sums it")
  eq(appletbdrm.request_size(60, view, 1), 16 * math.ceil((140 + 900) / 16), "clips: one clip is 140 + 3wh")

  -- a range width that lands on 512 alone, and a pair that does together
  local function bytes(w) return math.ceil((140 + 3 * 60 * w) / 16) * 16 end
  local bad
  for w = 1, 2008 do if bytes(w) % 512 == 0 then bad = w; break end end
  check(bad ~= nil, "some width hits the 512-byte rule (" .. tostring(bad) .. ")")
  k = appletbdrm.clips(2008, 60, { 100, bad }, 2, view, 8)
  streq(clip_list(k), ("0,100,60,%d"):format(100 + bad + 1), "clips: widened by one column to the right")
  k = appletbdrm.clips(2008, 60, { 2008 - bad, bad }, 2, view, 8)
  streq(clip_list(k), ("0,%d,60,2008"):format(2008 - bad - 1), "clips: at the end, widened to the left")
  local pair
  for a = 1, 400 do
    for b = 1, 400 do
      if math.ceil((128 + 24 + 180 * (a + b)) / 16) * 16 % 512 == 0 then pair = { a, b }; break end
    end
    if pair then break end
  end
  k = appletbdrm.clips(2008, 60, { 0, pair[1], 1000, pair[2] }, 4, view, 8)
  check(appletbdrm.request_size(60, view, k) % 512 ~= 0,
    ("clips: two ranges (%d + %d px) that sum to a multiple of 512 are widened"):format(pair[1], pair[2]))
  streq(clip_list(k), ("0,0,60,%d 0,1000,60,%d"):format(pair[1] + 1, 1000 + pair[2]),
    "clips: the first clip with room on its right")
  k = appletbdrm.clips(2008, 60, { 0, 2008 }, 2, view, 8)
  streq(clip_list(k), "0,0,60,2008", "clips: a full frame is left alone")
  eq(appletbdrm.request_size(60, view, k), 361584, "clips: a full frame is 361584 B")

  -- more ranges than one DIRTYFB takes: one clip over them all
  local many = {}
  for j = 0, 9 do many[#many + 1], many[#many + 2] = j * 20, 5 end
  k = appletbdrm.clips(2008, 60, many, #many, view, 8)
  streq(clip_list(k), "0,0,60,185", "clips: past max, one clip from the first range to the last")

  -- the display port: one dirty() per present, with every range, and no
  -- allocation per present
  local calls, last = 0, nil
  local card = { dirty = function(_, c, n)
    calls = calls + 1
    last = {}
    for j = 0, n - 1 do last[#last + 1] = c[j].y1 .. "-" .. c[j].y2 end
    last = table.concat(last, " ")
    return true
  end }
  local d = appletbdrm.display(appletbdrm.headless(60, 2008), card, {})
  check(d.present({ 10, 5, 100, 20, 300, 1 }, 6) == true, "display: present returns true on success")
  eq(calls, 1, "display: one DIRTYFB per present")
  streq(last, "10-15 100-120 300-301", "display: with a clip per range")
  local failing = appletbdrm.display(appletbdrm.headless(60, 2008),
    { dirty = function() return false, "No such device" end }, {})
  check(failing.present({ 10, 5 }, 2) == false, "display: present returns false when card:dirty fails")
  check(drm.MAX_CLIPS == 256, "drm: DRM_MODE_FB_DIRTY_MAX_CLIPS is 256")
  local quiet = appletbdrm.display(appletbdrm.headless(60, 2008), { dirty = function() return true end }, {})
  local r = { 10, 5, 100, 20, 300, 1 }
  for _ = 1, 500 do quiet.present(r, 6) end
  -- growth over two batch sizes, GC stopped: a fixed cost (traces being
  -- compiled) is the same for both, anything per present is not
  local function grow(n)
    collectgarbage(); collectgarbage()
    collectgarbage("stop")
    local heap0 = collectgarbage("count")
    for _ = 1, n do quiet.present(r, 6) end
    local g = (collectgarbage("count") - heap0) * 1024
    collectgarbage("restart")
    return g
  end
  local g1, g5 = grow(1000), grow(5000)
  check(g5 - g1 < 1024, ("display: presenting allocates nothing (%d B over 1000, %d B over 5000)"):format(g1, g5))
end

-- 2b. The glyph atlas: drawn cells tile exactly -------------------------------
do
  local src = assert(sys.readall(root .. "/themes/atlas-jetbrainsmono-14x33/theme.lua"))
  local cw, ch, cols = src:match("w = (%d+), h = (%d+), cols = (%d+)")
  cw, ch, cols = tonumber(cw), tonumber(ch), tonumber(cols)
  local ranges = {}
  for a, b, c, w in src:gmatch("{ 0x(%x+), 0x(%x+), (%d+), (%d+) }") do
    ranges[#ranges + 1] = { tonumber(a, 16), tonumber(b, 16), tonumber(c), tonumber(w) }
  end
  local atlas = decode(root .. "/themes/atlas-jetbrainsmono-14x33/atlas.png")
  local function alpha(cp, x, y)
    for _, r in ipairs(ranges) do
      if cp >= r[1] and cp <= r[2] then
        local c = r[3] + (cp - r[1]) * r[4]
        local ax, ay = (c % cols) * cw + x, math.floor(c / cols) * ch + y
        return bit.rshift(atlas.px[ay * atlas.w + ax], 24)
      end
    end
  end
  local function all(cp, x0, y0, x1, y1, want)
    for y = y0, y1 - 1 do
      for x = x0, x1 - 1 do if alpha(cp, x, y) ~= want then return false end end
    end
    return true
  end
  -- the generator's half: round(h * 4 / 8), Python's round (half to even)
  local function pyround(v)
    local f = math.floor(v)
    if v - f == 0.5 then return f % 2 == 0 and f or f + 1 end
    return math.floor(v + 0.5)
  end
  local hy = pyround(ch * 4 / 8)
  check(all(0x2588, 0, 0, cw, ch, 255), "full block: every pixel covered")
  check(all(0x20, 0, 0, cw, ch, 0), "space: nothing covered")
  check(all(0x2580, 0, 0, cw, hy, 255) and all(0x2580, 0, hy, cw, ch, 0), "upper half: rows 0.." .. hy - 1)
  check(all(0x2584, 0, hy, cw, ch, 255) and all(0x2584, 0, 0, cw, hy, 0), "lower half: the rest")
  check(all(0x2592, 0, 0, cw, ch, 128), "medium shade: alpha 128 throughout")
  -- each lower k/8 block starts where the upper (8-k)/8 would end: no gap, no overlap
  local tiled = true
  for k = 1, 8 do
    local top = pyround(ch * (8 - k) / 8)
    if not (all(0x2580 + k, 0, top, cw, ch, 255) and all(0x2580 + k, 0, 0, cw, top, 0)) then tiled = false end
  end
  check(tiled, "lower eighths start on the eighth rows")
  -- light horizontal and vertical lines reach the cell edges, so they join
  local mid = math.floor(ch / 2)
  check(alpha(0x2500, 0, mid) == 255 and alpha(0x2500, cw - 1, mid) == 255, "─ reaches both side edges")
  local vm = math.floor(cw / 2)
  check(alpha(0x2502, vm, 0) == 255 and alpha(0x2502, vm, ch - 1) == 255, "│ reaches top and bottom")
  check(alpha(0x253C, 0, mid) == 255 and alpha(0x253C, vm, 0) == 255, "┼ reaches all four edges")
  png.free(atlas.px)
end

-- 2c. Mask images stored as alpha alone draw exactly as their ARGB --------------
-- (a white-with-alpha image: every pixel r = g = b = a)
do
  local m = decode(root .. "/themes/atlas-jetbrainsmono-14x33/atlas.png")
  local a8 = ffi.new("uint8_t[?]", m.w * m.h)
  local white = true
  for i = 0, m.w * m.h - 1 do
    a8[i] = bit.rshift(m.px[i], 24)
    if m.px[i] ~= a8[i] * 0x01010101 then white = false end
  end
  check(white, "the glyph atlas is white with alpha")
  local alpha = { w = m.w, h = m.h, px = a8, a8 = true }
  local s1, s2 = strip.memory(m.w + 4, m.h + 2), strip.memory(m.w + 4, m.h + 2)
  s1:mask(m, 2, 1, 0, 0, m.w, m.h, 0xffffff, 0x363636)
  s2:mask(alpha, 2, 1, 0, 0, m.w, m.h, 0xffffff, 0x363636)
  check(s1:ppm() == s2:ppm(), "mask: alpha-only and ARGB draw the same")
  s1:blit(m, 1, 0, 3, 2, m.w - 5, m.h - 4)
  s2:blit(alpha, 1, 0, 3, 2, m.w - 5, m.h - 4)
  local same = true
  for y = 0, m.h + 1 do for x = 0, m.w + 3 do if s1:pixel(x, y) ~= s2:pixel(x, y) then same = false end end end
  check(same, "blit: alpha-only and ARGB write the same pixels, alpha byte included")
  png.free(m.px)
end

-- 2d. Input: activity read late, Fn at once (input.lua on pipes) ----------------
-- A real app (apple theme, memory ports) and the real input.lua, with
-- pipes standing in for a keyboard's two readers (activity, and the watch
-- filtered to Fn) and the digitizer. Events carry the times written here,
-- as evdev stamps them on CLOCK_MONOTONIC.
do
  local evdev = require("evdev")
  local input = require("input")
  local App = require("core.app")
  local memory = require("test.memory")
  ffi.cdef[[ int pipe2(int fds[2], int flags); long write(int fd, const void *buf, unsigned long n); ]]
  local function pipe()
    local p = ffi.new("int[2]")
    assert(ffi.C.pipe2(p, 0x800) == 0)                -- O_NONBLOCK
    return setmetatable({ fd = p[0], wfd = p[1], path = "pipe" },
      { __index = evdev })
  end
  local ev = ffi.new("struct input_event[2]")
  local function send(dev, t, typ, code, value)
    ev[0].tv_sec, ev[0].tv_usec = math.floor(t), math.floor((t % 1) * 1e6 + 0.5)
    ev[0].type, ev[0].code, ev[0].value = typ, code, value
    ev[1].tv_sec, ev[1].tv_usec, ev[1].type, ev[1].code, ev[1].value = ev[0].tv_sec, ev[0].tv_usec, 0, 0, 0
    ffi.C.write(dev.wfd, ev, ffi.sizeof(ev))
  end
  local function same(a, b, what) check(a == b, ("%s: got %s, want %s"):format(what, tostring(a), tostring(b))) end
  local act, watch, digitizer = pipe(), pipe(), pipe()
  digitizer.xmax = 32768
  local kbd = { path = "kbd", label = "keyboard", source = "kbd keyboard", fn = true, lid = false,
    always = false, act = act, watch = watch }
  local kbd2_watch = pipe()
  local kbd2 = { path = "kbd2", label = "ext kbd", source = "kbd2 ext", fn = true, lid = false,
    always = false, act = nil, watch = kbd2_watch }
  local dev = { strip = { len = 2008 }, touch = digitizer, inputs = { kbd, kbd2 },
    open_paths = { kbd = true, kbd2 = true } }
  local app = assert(App.new({ theme = "omarchy", theme_opts = { power = { adaptive = false, dim = 30, off = 60 } } },
    memory.theme_host({ root .. "/themes" })))
  local ports, st = memory.ports({})
  local t0 = 1000
  assert(app:start(ports, t0, false, false))
  local inp = assert(input.new(dev, {}))
  inp.begin(app)
  local function turn(t)
    inp.wait(0)
    inp.catch_up(app)
    app:turn(t, inp.read)
  end
  turn(t0)
  check(app:activity_late(), "input: lit, activity read late")
  -- typing at t0 + 5: left unread, it does not even end a wait (no wakeup)
  send(act, t0 + 5, evdev.EV_KEY, 30, 1)
  local w0 = sys.now()
  inp.wait(150)
  check(sys.now() - w0 >= 0.12, ("input: lit, pending activity does not wake the poll (%.0f ms)"):format(
    (sys.now() - w0) * 1000))
  local power = app.rt.root.power --[[@as any]]
  turn(t0 + 6)
  same(power.last_active, t0 + 5, "input: unread activity is reported before the next turn, at its own time")
  -- two inputs while lit, then nothing until the old dim deadline
  send(act, t0 + 12, evdev.EV_REL, 0, 3)
  send(act, t0 + 14, evdev.EV_REL, 0, -2)
  turn(t0 + 35)                                       -- the old dim deadline (5 + 30)
  same(power.last_active, t0 + 14, "input: at the deadline, the last input's own time")
  same(st.level, 2, "input: so the bar does not dim")
  same(app:next_wake(t0 + 35), 9000, "input: the dim deadline moves to 30 s after that input")
  -- Multi-keyboard Fn: unplugging kbd2 does not release Fn held on kbd
  send(watch, t0 + 36, evdev.EV_KEY, evdev.KEY_FN, 1)
  turn(t0 + 36)
  same((app.rt.root --[[@as any]]).bar.current, "fkeys", "input: Fn held on kbd")
  sys.C.close(kbd2_watch.wfd)   -- EOF on kbd2 -> device lost
  turn(t0 + 36.1)
  same((app.rt.root --[[@as any]]).bar.current, "fkeys", "input: losing kbd2 keeps Fn held from kbd")
  send(watch, t0 + 36.2, evdev.EV_KEY, evdev.KEY_FN, 0)
  turn(t0 + 36.2)
  same((app.rt.root --[[@as any]]).bar.current, "media", "input: releasing kbd releases Fn")

  -- Fn comes through the watch at once
  send(watch, t0 + 37, evdev.EV_KEY, evdev.KEY_FN, 1)
  turn(t0 + 37)
  same((app.rt.root --[[@as any]]).bar.current, "fkeys", "input: Fn through the watch reader, at once")
  send(watch, t0 + 37.5, evdev.EV_KEY, evdev.KEY_FN, 0)
  turn(t0 + 37.5)
  same((app.rt.root --[[@as any]]).bar.current, "media", "input: and released")
  -- Fn counts as activity: the deadline is now 30 s after it
  turn(t0 + 68)
  same(st.level, 1, "input: dimmed 30 s after the last input (Fn at 37.5)")
  check(not app:activity_late(), "input: dimmed, activity watched")
  turn(t0 + 68.1)                                     -- the poll now includes the activity reader
  send(act, t0 + 69, evdev.EV_KEY, 30, 1)
  local w1 = sys.now()
  inp.wait(150)
  check(sys.now() - w1 < 0.05, ("input: dimmed, activity ends the wait at once (%.0f ms)"):format(
    (sys.now() - w1) * 1000))
  turn(t0 + 69)
  same(st.level, 2, "input: activity brightens it at once")
  same(power.last_active, t0 + 69, "input: at the turn's time")

  -- after a crash: only a new touch or a signal ends the wait, and stray
  -- non-matching events wait out the full deadline instead of returning early
  same(inp.crash_wait(30), nil, "crash: nothing happens, the wait times out (a blink)")
  send(act, t0 + 70, evdev.EV_KEY, 30, 1)
  same(inp.crash_wait(30), nil, "crash: typing does not end it")
  send(digitizer, t0 + 70.5, evdev.EV_KEY, evdev.BTN_TOUCH, 0)   -- finger release: not a new touch
  local cw0 = sys.now()
  same(inp.crash_wait(60), nil, "crash: finger release does not end it")
  check(sys.now() - cw0 >= 0.045, ("crash: waits out full deadline on non-touch event (%.0f ms)"):format(
    (sys.now() - cw0) * 1000))
  send(digitizer, t0 + 71, evdev.EV_ABS, evdev.ABS_MT_TRACKING_ID, 7)
  same(inp.crash_wait(30), "touch", "crash: a new touch on the bar ends it")
  ffi.cdef[[ int kill(int pid, int sig); int getpid(void); ]]
  ffi.C.kill(ffi.C.getpid(), sys.SIGUSR1)
  local cw1 = sys.now()
  same(inp.crash_wait(50), nil, "crash: SIGUSR1 (the test crash) is ignored on the crash screen")
  check(sys.now() - cw1 >= 0.035, ("crash: waits out deadline after SIGUSR1 (%.0f ms)"):format(
    (sys.now() - cw1) * 1000))
  ffi.C.kill(ffi.C.getpid(), sys.SIGTERM)
  same(inp.crash_wait(30), "stop", "crash: SIGTERM stops it")
  inp.close()
  for _, p in ipairs({ act, watch, digitizer }) do sys.C.close(p.fd); sys.C.close(p.wfd) end
end

-- 2e. The Topaz atlas and core.topaz draw the same ASCII ------------------------
do
  local topaz = require("core.topaz")
  -- the atlas and core.topaz draw the same printable ASCII
  local at = decode(root .. "/themes/atlas-topaz-8x16/atlas.png")
  local agree = true
  for c = 0x20, 0x7E do
    local cell = c - 0x20                                  -- ASCII is cells 0..94
    local ox, oy = (cell % 64) * 8, math.floor(cell / 64) * 16
    for y = 0, 15 do
      local bits = 0
      for x = 0, 7 do
        if bit.rshift(at.px[(oy + y) * at.w + ox + x], 24) > 127 then bits = bit.bor(bits, bit.rshift(0x80, x)) end
      end
      if bits ~= topaz.row(c, y) then agree = false end
    end
  end
  check(agree, "topaz: the atlas and core.topaz draw the same ASCII")
  png.free(at.px)
end

-- 2f. Passed fds (sys.listen_fds) and sysfs writes (sys.write_fd) ----------------
do
  local tmp = os.tmpname()
  local f = assert(io.open(tmp, "w")); f:write("5"); f:close()
  local fd = assert(sys.open(tmp, sys.O_RDWR))
  check(sys.write_fd(fd, "10") == true, "write_fd: writes")
  check(sys.write_fd(fd, "20") == true, "write_fd: writes again")
  sys.C.close(fd)
  check(sys.readall(tmp) == "20", "write_fd: each write starts at offset 0, no append: " .. tostring(sys.readall(tmp)))
  local bad, berr, e = sys.write_fd(-1, "1")
  check(bad == nil and e == 9 and berr ~= nil, "write_fd: a failure returns nil, message, errno (EBADF)")

  -- A child started as systemd starts a service: fds 3 and 4 open, not
  -- close-on-exec, and LISTEN_* naming them. It takes them, then lists
  -- what its own child (as the PNG decoder would be) inherited.
  local exe = assert(sys.readlink("/proc/self/exe"))
  local script = os.tmpname()
  f = assert(io.open(script, "w"))
  f:write(([[
    package.path = %q .. "/adapters/linux/?.lua;" .. package.path
    local fds = require("sys").listen_fds()
    local env = (os.getenv("LISTEN_PID") and "P" or "") .. (os.getenv("LISTEN_FDS") and "F" or "")
      .. (os.getenv("LISTEN_FDNAMES") and "N" or "")
    local p = io.popen("for f in /proc/$$/fd/*; do readlink $f; done")
    local leaks = 0
    for target in p:lines() do if target == %q then leaks = leaks + 1 end end
    p:close()
    print(tostring(fds.uinput) .. " " .. tostring(fds.backlight) .. " env[" .. env .. "] leaks " .. leaks)
  ]]):format(root, tmp))
  f:close()
  local function child(pid)
    local p = assert(io.popen(("exec 3<%q 4<%q; LISTEN_PID=%s LISTEN_FDS=2 LISTEN_FDNAMES=uinput:backlight exec %q %q")
      :format(tmp, tmp, pid, exe, script)))
    local out = p:read("*a"):gsub("%s+$", "")
    p:close()
    return out
  end
  local out = child("$$")
  check(out == "3 4 env[] leaks 0", "listen_fds: takes the named fds, unsets LISTEN_*, nothing leaks to a child: "
    .. out)
  out = child("1")
  check(out == "nil nil env[] leaks 2", "listen_fds: another LISTEN_PID: takes nothing, still unsets: " .. out)
  os.remove(script)
  os.remove(tmp)

  -- the image cache follows a service's CacheDirectory=
  local p = assert(io.popen(("CACHE_DIRECTORY=/var/cache/a:/var/cache/b %q -e %q"):format(exe,
    ("package.path = %q .. '/adapters/linux/?.lua;' .. package.path; print(require('imgcache').default_dir())")
      :format(root))))
  out = p:read("*a"):gsub("%s+$", "")
  p:close()
  check(out == "/var/cache/a", "imgcache: CACHE_DIRECTORY (the first) is the default cache: " .. out)
end

-- 3. The cache: format in the name, old entries pruned ------------------------
local dir = os.tmpname()
os.remove(dir)
assert(sys.mkdir_p(dir))
local src = dir .. "/x.png"
local f = assert(io.open(src, "wb"))
f:write(assert(sys.readall(root .. "/test/fixtures/alpha.png")))
f:close()
local real = assert(sys.realpath(src))
local prefix = imgcache.prefix(real)
local stale = dir .. "/" .. prefix .. "1.000000000-88.argb1"
assert(io.open(stale, "wb")):close()
local path, built = imgcache.get(src, dir)
check(path ~= nil and built, "cache builds the entry")
check(path and path:match("%.img2$") ~= nil, "cache entry is in the current format: " .. tostring(path))
check(sys.stat(stale) == nil, "an entry in the old format is pruned")
local again, rebuilt = imgcache.get(src, dir)
check(again == path and not rebuilt, "a second load hits the cache")
local c = assert(imgcache.open(path))
check(not c.a8 and c.w == img.w and c.h == img.h, "a coloured image is cached as ARGB")
local same = true
for i = 0, img.w * img.h - 1 do if c.px[i] ~= img.px[i] then same = false end end
check(same, "the cached ARGB pixels are png.decode's")
eq(sys.stat(path).size, imgcache.HEADER + img.w * img.h * 4, "ARGB cache file: header + 4 bytes a pixel")
-- a mask (white with alpha) is cached as alpha alone
local msrc = dir .. "/m.png"
f = assert(io.open(msrc, "wb"))
f:write(assert(sys.readall(root .. "/themes/atlas-jetbrainsmono-14x33/atlas.png")))
f:close()
local mpath = assert(imgcache.get(msrc, dir))
local mc = assert(imgcache.open(mpath))
local md = decode(msrc)
check(mc.a8, "a white-with-alpha image is cached as alpha alone")
eq(sys.stat(mpath).size, imgcache.HEADER + md.w * md.h, "alpha cache file: header + 1 byte a pixel")
same = true
for i = 0, md.w * md.h - 1 do if mc.px[i] * 0x01010101 ~= md.px[i] then same = false end end
check(same, "its alpha gives back png.decode's pixels exactly")
png.free(md.px)
-- a file that is not a cache file (including < 16 bytes) is refused
local junk = dir .. "/junk"
f = assert(io.open(junk, "wb")); f:write(("x"):rep(64)); f:close()
check(imgcache.open(junk) == nil, "a file without the header is refused")
local tiny = dir .. "/tiny"
f = assert(io.open(tiny, "wb")); f:write("LJ"); f:close()
check(imgcache.open(tiny) == nil, "a truncated <16 B cache file is refused")

-- truncated PNG IHDR returns nil, err instead of crashing
local badpng, baderr = png.decode("\137PNG\r\n\26\n\0\0\0\5IHDR\0\0\0\1\0\0\0\1\0\0\0\0\0\0\0\0\0\0\0\0", "trunc")
check(badpng == nil and tostring(baderr):find("truncated", 1, true) ~= nil,
  "png: truncated IHDR returns nil, err: " .. tostring(baderr))

-- deep path (> 255 B total) caches cleanly without hitting NAME_MAX
do
  local deep = dir .. ("/abcdefghij1234567890"):rep(14)
  assert(sys.mkdir_p(deep))
  local dsrc = deep .. "/deep.png"
  local df = assert(io.open(dsrc, "wb"))
  df:write(assert(sys.readall(root .. "/test/fixtures/alpha.png")))
  df:close()
  local dpath = imgcache.get(dsrc, dir)
  check(dpath ~= nil and sys.stat(dpath) ~= nil, "cache: deep >255 B source path caches cleanly")
end

-- sys.spawn executes directly without a shell (metacharacters stay literal)
do
  local code, serr = sys.spawn({ "/bin/true", "; false", "$(exit 9)" })
  check(code == 0 and serr == nil, "sys.spawn: runs directly without shell interpretation")
end

-- decoding in a child (the daemon's way): the same entry as in-process,
-- a child that fails is an error, and the parent never loads the decoder
do
  local exe = assert(sys.readlink("/proc/self/exe"))
  local ljdfr = root .. "/ljdfr"
  local cdir = dir .. "/child"
  imgcache.use_child(function(png_path, cache) return { exe, ljdfr, "--decode", png_path, "--cache", cache } end)
  local cpath, cbuilt = imgcache.get(src, cdir)
  check(cpath ~= nil and cbuilt, "child: builds the entry (" .. tostring(cpath) .. ")")
  check(cpath and sys.readall(cpath) == sys.readall(path), "child: the same file as an in-process build")
  local again2, rebuilt2 = imgcache.get(src, cdir)
  check(again2 == cpath and not rebuilt2, "child: a second load hits the cache")
  imgcache.use_child(function() return { "false" } end)
  local none, cerr = imgcache.get(msrc, dir .. "/fails")
  check(none == nil and tostring(cerr):find("decoder failed", 1, true) ~= nil, "child: a failing decoder is an error: "
    .. tostring(cerr))
  imgcache.use_child(nil)
  local probe = assert(io.popen(("%q -e %q 2>&1"):format(exe, ([[
    package.path = %q .. "/?.lua;" .. %q .. "/adapters/linux/?.lua;" .. package.path
    local sys, imgcache = require("sys"), require("imgcache")
    imgcache.use_child(function(p, c) return { %q, %q, "--decode", p, "--cache", c } end)
    local th = require("themehost").new({ %q .. "/themes" }, %q)
    assert(require("core.app").new({ theme = "omarchy" }, th))
    print(th.built, package.loaded.png and "png loaded" or "png not loaded")
  ]]):format(root, root, exe, ljdfr, root, dir .. "/fresh"))))
  local said = probe:read("*a")
  probe:close()
  check(said:find("png not loaded", 1, true) ~= nil and said:match("^(%d+)") ~= "0",
    "child: a cold theme load decodes, and the process never loads png.lua: " .. said:gsub("%s+$", ""))
end
os.execute("rm -rf " .. dir)

png.free(img.px)
png.free(rgb.px)
print(("linux adapters (%s): %d checks, %d failed"):format(jit.version, checks, failures))
os.exit(failures == 0 and 0 or 1)
