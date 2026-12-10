-- The Touch Bar's display as the appletbdrm driver presents it: the
-- strip's layout in the scanout buffer and how to report damage. The
-- pixel code (strip.lua) knows neither.
--
-- Layout: the driver's mode is portrait (60 x 2008), so the buffer is
-- the strip turned 90 degrees: buffer row = strip x, buffer column =
-- height-1 - strip y. That is tiny-dfr's cairo transform
-- (translate(height, 0), rotate(90 deg)). Rows are padded to 64 pixels
-- (the dumb buffer's width, drm.lua).
--
-- Damage: one DIRTYFB per present, with every changed column range as a
-- clip. The driver packs all the clips of one commit into one USB
-- request (appletbdrm_flush_damage: a frame header and the pixels per
-- clip, then a footer) and waits for the device's reply, so a frame
-- costs one round trip however many ranges changed. The request is
--
--   ALIGN16(128 + sum over clips of (12 + 3 * w * h)) bytes
--
-- (48 request header, 12 per frame header, 3 bytes per pixel, 80 footer).
-- The stock driver hangs the strip when that is an exact multiple of 512
-- (the bulk endpoint never sees a short packet without ZLP),
-- so then a clip is widened by a column into the gap beside it. A full
-- frame (361584 B) is safe.
local ffi = require("ffi")
local drm = require("drm")   -- struct drm_clip_rect, MAX_CLIPS
local Strip = require("strip")

local M = {}

-- The strip on a scanout: map (bytes), pitch (bytes per buffer row),
-- w (the mode's width: the strip's height), rows (the mode's height: the
-- strip's length).
---@param scan { map: ffi.cdata*, pitch: integer, w: integer, rows: integer }
function M.strip(scan)
  return Strip.new({
    map = scan.map, len = scan.rows, height = scan.w,
    origin = scan.w - 1, xstride = scan.pitch / 4, ystride = -1,
  })
end

-- A buffer in memory with the same geometry, for --render and tests.
---@param height integer
---@param len integer
function M.headless(height, len)
  local cols = math.ceil(height / 64) * 64
  return M.strip({ map = ffi.new("uint8_t[?]", cols * 4 * len), pitch = cols * 4, w = height, rows = len })
end

local REQUEST, FRAME = 128, 12   -- bytes around the pixels: per request, per clip

-- Clips are handled through a flat uint16_t view of the struct
-- drm_clip_rect array (x1, y1, x2, y2 at 4j .. 4j+3): indexing it gives
-- numbers, where indexing the struct array makes a reference object
-- each time when the JIT is off. Y1, Y2: the clip's run along the strip.
local Y1, Y2 = 1, 3

-- A clip array of n and the view of it that M.clips takes.
---@param n integer
---@return ffi.cdata* clips, ffi.cdata* view
function M.clip_array(n)
  local clips = ffi.new("struct drm_clip_rect[?]", n)
  return clips, ffi.cast("uint16_t *", clips)
end

-- The size of the USB request the driver sends for clips 0..k-1 (v: the
-- view from clip_array).
---@param height integer
---@param v ffi.cdata*
---@param k integer
---@return integer
function M.request_size(height, v, k)
  local raw = REQUEST
  for j = 0, k - 1 do raw = raw + FRAME + 3 * height * (v[4 * j + Y2] - v[4 * j + Y1]) end
  return math.ceil(raw / 16) * 16
end

-- Widen one clip by a column into free space beside it: the first with
-- room on its right, else the last with room on its left. False if
-- there is none (the clips cover the strip).
---@param len integer
---@param v ffi.cdata*
---@param k integer
---@return boolean
local function widen(len, v, k)
  for j = 0, k - 1 do
    local right = j + 1 < k and v[4 * (j + 1) + Y1] or len
    if v[4 * j + Y2] < right then v[4 * j + Y2] = v[4 * j + Y2] + 1; return true end
  end
  for j = k - 1, 0, -1 do
    local left = j > 0 and v[4 * (j - 1) + Y2] or 0
    if v[4 * j + Y1] > left then v[4 * j + Y1] = v[4 * j + Y1] - 1; return true end
  end
  return false
end

-- The DIRTYFB clips (buffer pixels, end-exclusive: x across the strip's
-- height, y along it) for strip column ranges ranges[1..n] (x, w pairs,
-- sorted and disjoint, as the runtime presents them), written through
-- v (the view of a clip array of at least `max`, from clip_array). More
-- ranges than `max` become one clip spanning them all. Returns the count.
---@param len integer
---@param height integer
---@param ranges integer[]
---@param n integer
---@param v ffi.cdata*
---@param max integer
---@return integer
function M.clips(len, height, ranges, n, v, max)
  local k, over = 0, false
  for i = 1, n - 1, 2 do
    local x0, x1 = math.max(0, ranges[i]), math.min(len, ranges[i] + ranges[i + 1])
    if x1 > x0 then
      if over or k == max then
        v[Y2], k, over = x1, 1, true   -- too many: one clip from the first to the last
      else
        local o = 4 * k
        v[o], v[o + Y1], v[o + 2], v[o + Y2] = 0, x0, height, x1
        k = k + 1
      end
    end
  end
  while k > 0 and M.request_size(height, v, k) % 512 == 0 do
    if not widen(len, v, k) then break end
  end
  return k
end

-- The display port: draw on the strip; present sends one DIRTYFB with a
-- clip per changed column range (card = nil: a strip in memory, nothing
-- to push). The clip array is made once: presenting allocates nothing.
---@param strip table  from M.strip / M.headless
---@param card? table  drm.lua card with a scanout
---@param pixels table image id -> { w, h, px }
---@param log? fun(fmt: string, ...)
---@return ljdfr.DisplayPort
function M.display(strip, card, pixels, log)
  if not card then return strip:port(pixels) end
  local len, height = strip.len, strip.height
  local clips, view = M.clip_array(drm.MAX_CLIPS)
  return strip:port(pixels, function(ranges, n)
    local k = M.clips(len, height, ranges, n, view, drm.MAX_CLIPS)
    if k == 0 then return true end
    local ok, err = card:dirty(clips, k)
    if not ok then
      if log then log("dirty: %s", err) end
      return false
    end
    return true
  end)
end

return M
