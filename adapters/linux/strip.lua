-- The strip as the theme sees it, on a 32-bit pixel buffer.
--
-- Strip pixels: sx along the bar (0..len-1, left to right as you look
-- at it), sy across it (0..height-1, top to bottom). Where a pixel lives
-- in the buffer is the display adapter's business, given as strides in
-- pixels: index = origin + sx * xstride + sy * ystride. A landscape
-- buffer is xstride 1, ystride len; the appletbdrm scanout is portrait
-- (adapters/linux/appletbdrm.lua). Drawing never blends: fill, blit and
-- mask write every pixel of their rectangle.
local ffi = require("ffi")
local bit = require("bit")

local M = {}
M.__index = M

---@class ljdfr.StripLayout
---@field map ffi.cdata*  the buffer (any pointer; cast to uint32_t *)
---@field len integer     strip length in pixels
---@field height integer  strip height in pixels
---@field origin integer  index of strip pixel (0, 0), in pixels
---@field xstride integer pixels from (sx, sy) to (sx + 1, sy)
---@field ystride integer pixels from (sx, sy) to (sx, sy + 1)

---@param layout ljdfr.StripLayout
function M.new(layout)
  return setmetatable({
    map = layout.map,   -- keeps an ffi.new buffer alive
    px = ffi.cast("uint32_t *", layout.map),
    len = layout.len, height = layout.height,
    origin = layout.origin, xs = layout.xstride, ys = layout.ystride,
  }, M)
end

-- A landscape strip in memory, for tests and simulators.
---@param len integer
---@param height integer
function M.memory(len, height)
  return M.new({ map = ffi.new("uint32_t[?]", len * height), len = len, height = height,
    origin = 0, xstride = 1, ystride = len })
end

-- The pixel at strip (sx, sy), as stored (XRGB, alpha in the top byte).
-- For tests and read-back; not for drawing loops.
function M:pixel(sx, sy) return self.px[self.origin + sx * self.xs + sy * self.ys] end

-- Images (imgcache.open): { w, h, px, a8 }, row-major. px is uint32_t
-- ARGB (premultiplied colour, alpha in the top byte), or with a8 uint8_t
-- alpha alone, for an image that is white with alpha: its pixel is the
-- alpha in all four bytes.

-- Copy the w x h sub-rectangle of img at (sx, sy) to strip (x, y). The
-- runtime has already clipped both rectangles; this clamps again so a
-- bad call can never write outside the buffer.
function M:blit(img, x, y, sx, sy, w, h)
  w = math.min(w, img.w - sx, self.len - x)
  h = math.min(h, img.h - sy, self.height - y)
  if x < 0 or y < 0 or sx < 0 or sy < 0 or w <= 0 or h <= 0 then return end
  local dst, xs, ys, px, iw = self.px, self.xs, self.ys, img.px, img.w
  if img.a8 then
    for ix = 0, w - 1 do
      local d = self.origin + (x + ix) * xs + y * ys
      local base = sy * iw + sx + ix
      for iy = 0, h - 1 do dst[d + iy * ys] = px[base + iy * iw] * 0x01010101 end
    end
    return
  end
  for ix = 0, w - 1 do
    local d = self.origin + (x + ix) * xs + y * ys
    local base = sy * iw + sx + ix
    for iy = 0, h - 1 do dst[d + iy * ys] = px[base + iy * iw] end
  end
end

-- Draw the w x h sub-rectangle of img at (sx, sy) to strip (x, y) as a
-- mask: each pixel becomes bg + (fg - bg) * coverage, the coverage being
-- the image's alpha (the top byte). It writes every pixel of the
-- rectangle and never reads the strip, so like blit it is a copy: the
-- result does not depend on what was there. fg and bg are 0xRRGGBB.
local luts, nluts = {}, 0

-- The 256 colours between bg and fg, one per coverage value; kept per
-- colour pair (a theme uses a handful), dropped all at once past 64.
local function lut(fg, bg)
  local key = fg * 16777216 + bg
  local t = luts[key]
  if t then return t end
  if nluts >= 64 then luts, nluts = {}, 0 end
  t = ffi.new("uint32_t[256]")
  local fr, fgr, fb = bit.band(bit.rshift(fg, 16), 255), bit.band(bit.rshift(fg, 8), 255), bit.band(fg, 255)
  local br, bgr, bb = bit.band(bit.rshift(bg, 16), 255), bit.band(bit.rshift(bg, 8), 255), bit.band(bg, 255)
  for a = 0, 255 do
    local r = math.floor((br * (255 - a) + fr * a) / 255 + 0.5)
    local g = math.floor((bgr * (255 - a) + fgr * a) / 255 + 0.5)
    local b = math.floor((bb * (255 - a) + fb * a) / 255 + 0.5)
    t[a] = bit.bor(bit.lshift(r, 16), bit.lshift(g, 8), b)
  end
  luts[key], nluts = t, nluts + 1
  return t
end

function M:mask(img, x, y, sx, sy, w, h, fg, bg)
  w = math.min(w, img.w - sx, self.len - x)
  h = math.min(h, img.h - sy, self.height - y)
  if x < 0 or y < 0 or sx < 0 or sy < 0 or w <= 0 or h <= 0 then return end
  local colours = lut(fg, bg)
  local dst, xs, ys, px, iw = self.px, self.xs, self.ys, img.px, img.w
  if img.a8 then
    for ix = 0, w - 1 do
      local d = self.origin + (x + ix) * xs + y * ys
      local base = sy * iw + sx + ix
      for iy = 0, h - 1 do dst[d + iy * ys] = colours[px[base + iy * iw]] end
    end
    return
  end
  for ix = 0, w - 1 do
    local d = self.origin + (x + ix) * xs + y * ys
    local base = sy * iw + sx + ix
    for iy = 0, h - 1 do dst[d + iy * ys] = colours[bit.rshift(px[base + iy * iw], 24)] end
  end
end

-- Scratch strip for contiguous-run fills under -joff: avoids per-pixel
-- interpreted FFI stores by filling via C memset (color == 0) or memcpy
-- from a cached 64-pixel colour template.
local FILL_CAP = 64
local fill_buf = ffi.new("uint32_t[?]", FILL_CAP)
local fill_color, fill_len = 0, FILL_CAP

local function prepare_fill(color, n)
  local want = n < FILL_CAP and n or FILL_CAP
  if color ~= fill_color then
    for i = 0, want - 1 do fill_buf[i] = color end
    fill_color, fill_len = color, want
  elseif want > fill_len then
    for i = fill_len, want - 1 do fill_buf[i] = color end
    fill_len = want
  end
end

-- Copy `n` pixels of `fill_buf` (already prepared with `color`) to `dst + off`.
local function copy_run(dst, off, n)
  if n <= FILL_CAP then
    ffi.copy(dst + off, fill_buf, n * 4)
    return
  end
  local done = 0
  while done < n do
    local chunk = n - done
    if chunk > FILL_CAP then chunk = FILL_CAP end
    ffi.copy(dst + off + done, fill_buf, chunk * 4)
    done = done + chunk
  end
end

function M:fill(x, y, w, h, color)
  local x0, x1 = math.max(0, x), math.min(x + w, self.len)
  local y0, y1 = math.max(0, y), math.min(y + h, self.height)
  local nw, nh = x1 - x0, y1 - y0
  if nw <= 0 or nh <= 0 then return end
  local dst, orig, xs, ys = self.px, self.origin, self.xs, self.ys
  if ys == -1 or ys == 1 then
    local ybase = orig + (ys == 1 and y0 or -(y1 - 1))
    if color == 0 then
      local nbytes = nh * 4
      for sx = x0, x1 - 1 do ffi.fill(dst + (ybase + sx * xs), nbytes, 0) end
    else
      prepare_fill(color, nh)
      if nh <= FILL_CAP then
        local nbytes = nh * 4
        for sx = x0, x1 - 1 do ffi.copy(dst + (ybase + sx * xs), fill_buf, nbytes) end
      else
        for sx = x0, x1 - 1 do copy_run(dst, ybase + sx * xs, nh) end
      end
    end
    return
  elseif xs == 1 or xs == -1 then
    local xbase = orig + (xs == 1 and x0 or -(x1 - 1))
    if color == 0 then
      local nbytes = nw * 4
      for sy = y0, y1 - 1 do ffi.fill(dst + (xbase + sy * ys), nbytes, 0) end
    else
      prepare_fill(color, nw)
      for sy = y0, y1 - 1 do copy_run(dst, xbase + sy * ys, nw) end
    end
    return
  end
  for sx = x0, x1 - 1 do
    local d = orig + sx * xs
    for sy = y0, y1 - 1 do dst[d + sy * ys] = color end
  end
end

-- The strip as a binary PPM (len x height).
function M:ppm()
  local out = { ("P6\n%d %d\n255\n"):format(self.len, self.height) }
  local line = ffi.new("uint8_t[?]", self.len * 3)
  for sy = 0, self.height - 1 do
    for sx = 0, self.len - 1 do
      local v = self:pixel(sx, sy)
      line[sx * 3] = bit.band(bit.rshift(v, 16), 0xff)
      line[sx * 3 + 1] = bit.band(bit.rshift(v, 8), 0xff)
      line[sx * 3 + 2] = bit.band(v, 0xff)
    end
    out[#out + 1] = ffi.string(line, self.len * 3)
  end
  return table.concat(out)
end

-- The display port (types/ljdfr.lua) on this strip: fill, blit and mask
-- draw into it; present hands the changed column ranges, as the runtime
-- gives them (ranges[1..n]: x, w pairs), to present(ranges, n) if given
-- (appletbdrm.display sends them to the card). pixels: image id ->
-- { w, h, px } (the theme host's).
---@param pixels table
---@param present? fun(ranges: integer[], n: integer)
---@return ljdfr.DisplayPort
function M:port(pixels, present)
  local strip = self
  return {
    len = strip.len, height = strip.height,
    fill = function(x, y, w, h, color) strip:fill(x, y, w, h, color) end,
    blit = function(image, x, y, sx, sy, w, h) strip:blit(pixels[image], x, y, sx, sy, w, h) end,
    mask = function(image, x, y, sx, sy, w, h, fg, bg)
      strip:mask(pixels[image], x, y, sx, sy, w, h, fg, bg)
    end,
    present = function(ranges, n)
      if present then return present(ranges, n) end
    end,
  }
end

return M
