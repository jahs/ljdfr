-- PNG to XRGB8888, for the image cache. Decodes 8-bit RGBA or RGB,
-- non-interlaced (what themes use); anything else is an error.
-- zlib through FFI does the inflate, Lua does the chunks and filters.
local ffi = require("ffi")
local bit = require("bit")
require("sys")  -- malloc, free

ffi.cdef[[
int uncompress(uint8_t *dest, unsigned long *destLen, const uint8_t *src, unsigned long srcLen);
]]

local z = ffi.load("libz.so.1")
local band = bit.band
local C = ffi.C

local MAX_DIM = 65536

local M = {}

local function be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

-- Decode `data` (PNG file contents). Returns w, h, pixels where pixels
-- is a malloc'd uint32_t* of w*h little-endian ARGB: the colour flattened
-- onto black (premultiplied by alpha), as blit copies it, and the alpha
-- in the top byte, which the scanout (XRGB8888) ignores and mask reads
-- as coverage. RGB images get alpha 255. The caller frees the pixels
-- with png.free. Or nil, error.
function M.decode(data, name)
  name = name or "png"
  if type(data) ~= "string" or #data < 33 or data:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, name .. ": not a PNG"
  end
  local pos, idat, w, h, bpp = 9, {}, nil, nil, nil
  while pos + 8 <= #data do
    local len, kind = be32(data, pos), data:sub(pos + 4, pos + 7)
    local body = pos + 8
    if body + len > #data then return nil, name .. ": truncated " .. kind .. " chunk" end
    if kind == "IHDR" then
      if len < 13 then return nil, name .. ": truncated IHDR" end
      w, h = be32(data, body), be32(data, body + 4)
      if w == 0 or h == 0 or w > MAX_DIM or h > MAX_DIM then
        return nil, ("%s: invalid PNG size %dx%d"):format(name, w, h)
      end
      local depth, ctype, comp, filt, interlace = data:byte(body + 8, body + 12)
      if depth ~= 8 or (ctype ~= 6 and ctype ~= 2) or comp ~= 0 or filt ~= 0 or interlace ~= 0 then
        return nil, ("%s: need 8-bit RGBA or RGB, non-interlaced (depth %d, color type %d, interlace %d)")
          :format(name, depth, ctype, interlace)
      end
      bpp = ctype == 6 and 4 or 3
    elseif kind == "IDAT" then
      idat[#idat + 1] = data:sub(body, body + len - 1)
    elseif kind == "IEND" then
      break
    end
    pos = body + len + 4  -- skip CRC
  end
  if not w or #idat == 0 then return nil, name .. ": no IHDR or IDAT" end

  local stride = w * bpp
  local rawlen = h * (stride + 1)
  local src = table.concat(idat)
  local rawp = C.malloc(rawlen)
  if rawp == nil then return nil, name .. ": out of memory" end
  local raw = ffi.cast("uint8_t *", rawp)
  local outlen = ffi.new("unsigned long[1]", rawlen)
  local rc = z.uncompress(raw, outlen, ffi.cast("const uint8_t *", src), #src)
  if rc ~= 0 or outlen[0] ~= rawlen then
    C.free(raw)
    return nil, ("%s: inflate failed (zlib %d, %d of %d bytes)"):format(name, rc, tonumber(outlen[0]), rawlen)
  end

  -- Undo the per-line filters in place. Sums wrap at 256 (band: storing
  -- an out-of-range number into a uint8_t is not defined to wrap).
  for y = 0, h - 1 do
    local line = raw + y * (stride + 1)
    local f = line[0]
    local cur = line + 1
    local prev = y > 0 and (raw + (y - 1) * (stride + 1) + 1) or nil
    if f == 1 then
      for i = bpp, stride - 1 do cur[i] = band(cur[i] + cur[i - bpp], 255) end
    elseif f == 2 then
      if prev then for i = 0, stride - 1 do cur[i] = band(cur[i] + prev[i], 255) end end
    elseif f == 3 then
      for i = 0, stride - 1 do
        local a = i >= bpp and cur[i - bpp] or 0
        local b = prev and prev[i] or 0
        cur[i] = band(cur[i] + math.floor((a + b) / 2), 255)
      end
    elseif f == 4 then
      for i = 0, stride - 1 do
        local a = i >= bpp and cur[i - bpp] or 0
        local b = prev and prev[i] or 0
        local c = (prev and i >= bpp) and prev[i - bpp] or 0
        local p = a + b - c
        local pa, pb, pc = math.abs(p - a), math.abs(p - b), math.abs(p - c)
        local pred = (pa <= pb and pa <= pc) and a or (pb <= pc and b or c)
        cur[i] = band(cur[i] + pred, 255)
      end
    elseif f ~= 0 then
      C.free(raw)
      return nil, ("%s: bad filter %d on line %d"):format(name, f, y)
    end
  end

  local pxp = C.malloc(w * h * 4)
  if pxp == nil then C.free(raw); return nil, name .. ": out of memory" end
  local px = ffi.cast("uint32_t *", pxp)
  for y = 0, h - 1 do
    local line = raw + y * (stride + 1) + 1
    for x = 0, w - 1 do
      local s = line + x * bpp
      local r, g, b, a = s[0], s[1], s[2], 255
      if bpp == 4 then
        a = s[3]
        r, g, b = math.floor(r * a / 255), math.floor(g * a / 255), math.floor(b * a / 255)
      end
      px[y * w + x] = bit.bor(bit.lshift(a, 24), bit.lshift(r, 16), bit.lshift(g, 8), b)
    end
  end
  C.free(raw)
  return w, h, px
end

function M.free(px) C.free(px) end

return M
