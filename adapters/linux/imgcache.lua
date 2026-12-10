-- Decoded-image cache: themes ship PNGs, ljdfr maps raw pixels (see
-- png.decode: premultiplied colour, alpha in the top byte).
--
-- A cache file is a 16-byte header (the bytes "LJIM", then as uint32:
-- bytes per pixel, width, height) and the pixels, in one of two formats:
--   4  ARGB as png.decode gives it
--   1  alpha only, for an image whose every pixel is white with some
--      alpha (premultiplied: r = g = b = a), which is what masks (glyphs,
--      atlases, cap shapes) are.
-- M.open maps one and returns { w, h, px, a8 } for the pixel code.
--
-- Cache filenames are bounded in length (FNV-1a 64 of the real path +
-- mtime + size + format) so deep paths never hit NAME_MAX, while stale
-- entries for the same source path are pruned by prefix.
--
-- Decoding in a child: with M.use_child(argv_of), a miss runs the argv
-- directly via sys.spawn (posix_spawnp, no shell), so the daemon never
-- loads png.lua or libz.
local ffi = require("ffi")
local bit = require("bit")
local sys = require("sys")
local png  -- loaded on the first miss: a warm cache never maps libz

local M = {}

local FORMAT = "img2"
local MAGIC = 0x4d494a4c   -- "LJIM", little-endian
local MAX_DIM = 65536
M.HEADER = 16

function M.default_dir()
  local svc = (os.getenv("CACHE_DIRECTORY") or ""):match("^[^:]+")
  if svc then return svc end
  if sys.C.getuid() == 0 then return "/var/cache/ljdfr" end
  local base = os.getenv("XDG_CACHE_HOME")
  if not base or base == "" then base = (os.getenv("HOME") or "/tmp") .. "/.cache" end
  return base .. "/ljdfr"
end

-- Fixed-length prefix from realpath: FNV-1a 64 hex + short sanitized stem,
-- always well under NAME_MAX (255 B) and unique per source path.
local function path_prefix(real)
  local h = 14695981039346656037ULL
  for i = 1, #real do
    h = bit.bxor(h, real:byte(i)) * 1099511628211ULL
  end
  local base = (real:match("[^/]+$") or "img"):gsub("[^%w._%-]", "_"):sub(1, 32)
  return base .. "-" .. bit.tohex(h) .. "@"
end
M.prefix = path_prefix

-- Remove other cache entries for the same source path.
local function prune(dir, prefix, keep)
  for _, name in ipairs(sys.glob(dir, ".")) do
    if name ~= keep and name:sub(1, #prefix) == prefix then os.remove(dir .. "/" .. name) end
  end
end

-- Width and height from a PNG's IHDR (the first 24 bytes), or nil, err.
function M.png_size(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local head = f:read(24) or ""
  f:close()
  if #head < 24 or head:sub(1, 8) ~= "\137PNG\r\n\26\n" or head:sub(13, 16) ~= "IHDR" then
    return nil, path .. ": not a PNG"
  end
  local function be32(i)
    local a, b, c, d = head:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = be32(17), be32(21)
  if w == 0 or h == 0 or w > MAX_DIM or h > MAX_DIM then
    return nil, ("%s: invalid PNG size %dx%d"):format(path, w, h)
  end
  return w, h
end

---@return string? real
---@return string name  (or the error)
---@return string prefix
---@return string path
local function entry(png_path, dir)
  local real = sys.realpath(png_path)
  local st = real and sys.stat(real)
  if not st then return nil, png_path .. ": not found", "", "" end
  local prefix = path_prefix(real)
  local name = ("%s%d.%09d-%d.%s"):format(prefix, st.mtime, st.mtime_nsec, st.size, FORMAT)
  return real, name, prefix, dir .. "/" .. name
end

local child   -- argv_of (M.use_child), or nil to decode in-process

-- Decode misses in a child process: argv_of(png, dir) returns an argv list
-- executed directly with sys.spawn (posix_spawnp, no shell). nil: in-process.
---@param argv_of (fun(png: string, dir: string): string[])?
function M.use_child(argv_of) child = argv_of end

-- Path of the raw cache file for `png_path`, building it if missing or
-- stale. Returns path, built (true if it decoded now), or nil, error.
function M.get(png_path, dir)
  local real, name, _, path = entry(png_path, dir)
  if not real then return nil, name end
  if sys.stat(path) then return path, false end
  if not child then return M.build(png_path, dir) end
  local code, err = sys.spawn(child(real, dir))
  if code ~= 0 then
    return nil, ("%s: the decoder failed (%s)"):format(png_path,
      code ~= nil and ("status " .. tostring(code)) or tostring(err))
  end
  if not sys.stat(path) then return nil, ("%s: the decoder wrote no %s"):format(png_path, path) end
  return path, true
end

-- Decode `png_path` into the cache now, in this process. Returns path,
-- true, or nil, error.
function M.build(png_path, dir)
  local real, name, prefix, path = entry(png_path, dir)
  if not real then return nil, name end
  local ok, err = sys.mkdir_p(dir)
  if not ok then return nil, "cache: " .. err end
  local data
  data, err = sys.readall(real)
  if not data then return nil, err end
  png = png or require("png")
  local w, h, decoded = png.decode(data, real)
  if not w then return nil, h end
  local px = decoded --[[@as ffi.cdata*]]
  local n = w * h
  -- white with alpha everywhere (r = g = b = a): store the alpha alone
  local mask = true
  for i = 0, n - 1 do
    local v = px[i]
    if v ~= bit.rshift(v, 24) * 0x01010101 then mask = false; break end
  end
  local bytes = mask and 1 or 4
  local body
  if mask then
    local a8 = ffi.new("uint8_t[?]", n)
    for i = 0, n - 1 do a8[i] = bit.rshift(px[i], 24) end
    body = ffi.string(a8, n)
  else
    body = ffi.string(px, n * 4)
  end
  png.free(px)
  local tmp = ("%s.tmp.%d"):format(path, sys.C.getpid())
  local f
  f, err = io.open(tmp, "wb")
  if not f then return nil, "cache: " .. err end
  local wok, werr = f:write(ffi.string(ffi.new("uint32_t[4]", MAGIC, bytes, w, h), M.HEADER), body)
  local cok, cerr = f:close()
  if not wok or not cok then
    os.remove(tmp)
    return nil, "cache: " .. tostring(werr or cerr)
  end
  ok, err = os.rename(tmp, path)
  if not ok then os.remove(tmp); return nil, "cache: " .. err end
  prune(dir, prefix, name)
  return path, true
end

-- Map cache file `path` (from M.get) read-only. Returns { w, h, px, a8 }
-- or nil, error. The mapping lives as long as the process.
function M.open(path)
  local p, size = sys.map_file(path)
  if not p then return nil, size end
  if size < M.HEADER then
    sys.C.munmap(p, size)
    return nil, path .. ": not a cache file in format " .. FORMAT
  end
  local head = ffi.cast("const uint32_t *", p)
  local bytes, w, h = head[1], head[2], head[3]
  if head[0] ~= MAGIC or (bytes ~= 1 and bytes ~= 4)
      or w == 0 or h == 0 or w > MAX_DIM or h > MAX_DIM
      or (size - M.HEADER) ~= w * h * bytes then
    sys.C.munmap(p, size)
    return nil, path .. ": not a cache file in format " .. FORMAT
  end
  local pixels = ffi.cast("const uint8_t *", p) + M.HEADER
  return { w = w, h = h, a8 = bytes == 1,
    px = bytes == 1 and pixels or ffi.cast("const uint32_t *", pixels) }
end

return M
