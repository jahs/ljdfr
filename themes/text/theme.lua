-- text: strict RFC-3629 UTF-8 codec and binary-search glyph atlas lookup.
-- Shared by tui, omarchy, amigaos13, and tte without pulling in the full
-- cell grid. Pure sandbox Lua (5.1/LuaJIT and 5.5).
local M = {}

local floor = math.floor

-- Decode the UTF-8 code point starting at byte i of s; return cp, next_i.
-- Invalid lead bytes (including 0xC0..0xC1, 0xF5..0xFF), truncated or bad
-- continuations, overlong forms, surrogates (U+D800..U+DFFF), and values
-- above U+10FFFF yield U+FFFD and advance by 1 byte.
---@param s string
---@param i integer
---@return integer cp, integer next_i
function M.decode(s, i)
  local b = s:byte(i)
  if b < 0x80 then return b, i + 1 end
  local n, cp, min_cp
  if b >= 0xC2 and b <= 0xDF then n, cp, min_cp = 1, b - 0xC0, 0x80
  elseif b >= 0xE0 and b <= 0xEF then n, cp, min_cp = 2, b - 0xE0, 0x800
  elseif b >= 0xF0 and b <= 0xF4 then n, cp, min_cp = 3, b - 0xF0, 0x10000
  else return 0xFFFD, i + 1 end
  for k = 1, n do
    local c = s:byte(i + k)
    if not c or c < 0x80 or c >= 0xC0 then return 0xFFFD, i + 1 end
    cp = cp * 64 + (c - 0x80)
  end
  if cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
    return 0xFFFD, i + 1
  end
  return cp, i + n + 1
end

-- Encode one valid Unicode scalar value as UTF-8.
---@param cp integer
---@return string
function M.encode(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
  end
  if cp < 0x10000 then
    return string.char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64,
    0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
end

-- Binary-search sorted atlas.ranges for code point cp.
-- Returns cell index and cell width (1 or 2), or nil if absent.
---@param atlas table
---@param cp integer
---@return integer? cell, integer? width
function M.find(atlas, cp)
  local ranges = atlas.ranges
  local lo, hi = 1, #ranges
  while lo <= hi do
    local mid = floor((lo + hi) / 2)
    local r = ranges[mid]
    if cp < r[1] then hi = mid - 1
    elseif cp > r[2] then lo = mid + 1
    else return r[3] + (cp - r[1]) * r[4], r[4] end
  end
  return nil, nil
end

-- Look up cp in atlas, returning fallback (width 1) when absent.
---@param atlas table
---@param cp integer
---@return integer cell, integer width
function M.lookup(atlas, cp)
  local c, w = M.find(atlas, cp)
  if c then return c, w --[[@as integer]] end
  return atlas.fallback, 1
end

-- Display width in cells of UTF-8 string s in atlas.
---@param atlas table
---@param s string
---@return integer
function M.width(atlas, s)
  local n, i = 0, 1
  while i <= #s do
    local cp
    cp, i = M.decode(s, i)
    local _, w = M.lookup(atlas, cp)
    n = n + w
  end
  return n
end

return M
