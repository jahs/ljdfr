-- tui: a grid of character cells drawn from a glyph atlas.
--
--   local tui = import("tui")
--   local g = tui.grid{ atlas = import("atlas-jetbrainsmono-14x33"),
--                       x = 0, y = 0, cols = 20, rows = 1,
--                       fg = 0xc0caf5, bg = 0x000000 }
--   g:put(0, 0, "14:05")             -- text at column 0, row 0
--   g:put(6, 0, "ok", 0x9ece6a)      -- in a colour
--   g:ansi(0, 0, "\27[32mgreen\27[0m plain")
--   g:draw(out, dx, dy)              -- every cell
--   g:flush(out, dx, dy)             -- only the cells that changed
--
-- Columns and rows count from 0, like strip pixels. Each cell is drawn
-- as one mask of its glyph in its fg on its bg, which writes every pixel
-- of the cell, so a cell can be redrawn on its own at any time. A
-- character whose glyph is two cells wide (many Nerd Font icons) takes
-- two columns; both columns share one colour pair invariant.
--
-- Text is UTF-8 (via themes/text). A character the atlas lacks is drawn
-- as its fallback glyph. Nothing wraps: text past the last column is
-- dropped.
--
-- Colours are 0xRRGGBB. In ansi(), SGR codes pick from the grid's
-- 16-colour palette (30-37, 90-97 and the 40s/100s for backgrounds), from
-- the 256-colour cube (38;5;n) or as true colour (38;2;r;g;b); 39 and 49
-- go back to the grid's own fg and bg, and 0 to both. Bold makes the
-- eight normal colours bright. Other CSI and OSC sequences are skipped.
local text = import("text")

local M = {}

M.decode = text.decode
M.width = text.width

-- The xterm defaults. A theme passes its own (Omarchy's from colors.toml).
M.palette = {
  [0] = 0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
  0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
}

local CONT = -1   -- the second column of a wide character

local function clamp255(n)
  if n < 0 then return 0 end
  if n > 255 then return 255 end
  return math.floor(n)
end

-- Atlas lookup ----------------------------------------------------------

-- code point -> cell * 4 + width, per atlas, filled as characters are seen
local memo = setmetatable({}, { __mode = "k" })

---@param atlas table
---@param cp integer
---@return integer cell, integer width
local function glyph(atlas, cp)
  local m = memo[atlas]
  if not m then m = {}; memo[atlas] = m end
  local v = m[cp]
  if not v then
    local c, w = text.lookup(atlas, cp)
    v = c * 4 + w
    m[cp] = v
  end
  return math.floor(v / 4), v % 4
end

-- Grid ------------------------------------------------------------------

---@class tui.Grid
---@field atlas table
---@field x integer
---@field y integer
---@field cols integer
---@field rows integer
---@field fg integer
---@field bg integer
---@field palette table<integer, integer>
---@field cell integer[]   atlas cell per grid cell, or CONT
---@field wide integer[]   glyph width (1 or 2) per grid cell
---@field cfg integer[]
---@field cbg integer[]
---@field dirty boolean[]   set since the last draw or flush
---@field ndirty integer
---@field blank integer?     the atlas's space cell (no ink), if it has one
---@field dcell table<integer, integer>  what each cell last went to the strip as
---@field dwide table<integer, integer>
---@field dfg table<integer, integer>
---@field dbg table<integer, integer>
local Grid = {}
Grid.__index = Grid

---@class tui.GridSpec
---@field atlas table  an imported atlas module (tools/mkatlas.py)
---@field x? integer
---@field y? integer
---@field cols integer
---@field rows? integer
---@field fg? integer
---@field bg? integer
---@field palette? table<integer, integer>  ANSI colours 0..15

---@param spec tui.GridSpec
---@return tui.Grid
function M.grid(spec)
  assert(type(spec) == "table" and type(spec.atlas) == "table", "tui.grid: atlas expected (import an atlas)")
  assert(type(spec.cols) == "number" and spec.cols >= 1 and spec.cols % 1 == 0, "tui.grid: cols expected")
  local rows = spec.rows or 1
  assert(type(rows) == "number" and rows >= 1 and rows % 1 == 0, "tui.grid: rows must be a positive integer")
  local g = setmetatable({
    atlas = spec.atlas, x = spec.x or 0, y = spec.y or 0,
    cols = spec.cols, rows = rows,
    fg = spec.fg or 0xffffff, bg = spec.bg or 0x000000,
    palette = spec.palette or M.palette,
    cell = {}, wide = {}, cfg = {}, cbg = {}, dirty = {}, ndirty = 0,
    dcell = {}, dwide = {}, dfg = {}, dbg = {},
  }, Grid)
  g.blank = text.find(g.atlas, 0x20)
  local space = glyph(g.atlas, 0x20)
  for i = 0, g.cols * g.rows - 1 do
    g.cell[i], g.wide[i], g.cfg[i], g.cbg[i], g.dirty[i] = space, 1, g.fg, g.bg, true
  end
  g.ndirty = g.cols * g.rows
  return g
end

-- Pixel size of the grid.
---@return integer w, integer h
function Grid:size() return self.cols * self.atlas.w, self.rows * self.atlas.h end

---@param i integer
local function touch(g, i)
  if not g.dirty[i] then g.dirty[i] = true; g.ndirty = g.ndirty + 1 end
end

-- Set cell i; marks it dirty only if something changed.
local function set(g, i, cell, wide, fg, bg)
  if g.cell[i] ~= cell or g.wide[i] ~= wide or g.cfg[i] ~= fg or g.cbg[i] ~= bg then
    g.cell[i], g.wide[i], g.cfg[i], g.cbg[i] = cell, wide, fg, bg
    touch(g, i)
  end
end

-- Write one character at (col, row); returns the column after it.
local function put_cp(g, col, row, cp, fg, bg)
  if col >= g.cols then return col end
  local cell, w = glyph(g.atlas, cp)
  if w == 2 and col == g.cols - 1 then cell, w = glyph(g.atlas, 0x20) end  -- no room
  local i = row * g.cols + col
  local space = glyph(g.atlas, 0x20)
  -- writing over half of a wide character leaves its other half a space
  if g.cell[i] == CONT and col > 0 then set(g, i - 1, space, 1, g.cfg[i - 1], g.cbg[i - 1]) end
  if g.wide[i] == 2 and col + 1 < g.cols and w == 1 then
    set(g, i + 1, space, 1, g.cfg[i + 1], g.cbg[i + 1])
  end
  set(g, i, cell, w, fg, bg)
  if w == 2 then
    if g.wide[i + 1] == 2 and col + 2 < g.cols then set(g, i + 2, space, 1, g.cfg[i + 2], g.cbg[i + 2]) end
    set(g, i + 1, CONT, 1, fg, bg)
  end
  return col + w
end

-- Write text at (col, row) in fg on bg (default: the grid's). Returns the
-- column after the last character written.
---@param col integer
---@param row integer
---@param s string
---@param fg? integer
---@param bg? integer
---@return integer
function Grid:put(col, row, s, fg, bg)
  if row < 0 or row >= self.rows then return col end
  fg, bg = fg or self.fg, bg or self.bg
  local i = 1
  while i <= #s and col < self.cols do
    local cp
    cp, i = text.decode(s, i)
    if col >= 0 then
      col = put_cp(self, col, row, cp, fg, bg)
    else
      col = col + select(2, glyph(self.atlas, cp))
    end
  end
  return col
end

-- Recolour n cells from (col, row) without changing their characters.
-- Wide glyphs share one colour pair across both columns, so painting
-- either column updates both together. nil keeps that colour.
---@param col integer
---@param row integer
---@param n integer
---@param fg? integer
---@param bg? integer
function Grid:paint(col, row, n, fg, bg)
  if row < 0 or row >= self.rows then return end
  local base = row * self.cols
  for c = math.max(col, 0), math.min(col + n, self.cols) - 1 do
    local i = base + c
    if self.cell[i] == CONT and c > 0 then i = i - 1 end
    local nfg, nbg = fg or self.cfg[i], bg or self.cbg[i]
    set(self, i, self.cell[i], self.wide[i], nfg, nbg)
    if self.wide[i] == 2 and (i - base) + 1 < self.cols then
      set(self, i + 1, CONT, 1, nfg, nbg)
    end
  end
end

-- Every cell a space in the grid's colours (or fg, bg).
---@param fg? integer
---@param bg? integer
function Grid:clear(fg, bg)
  local space = glyph(self.atlas, 0x20)
  fg, bg = fg or self.fg, bg or self.bg
  for i = 0, self.cols * self.rows - 1 do set(self, i, space, 1, fg, bg) end
end

-- The 256-colour palette: 0-15 the grid's, 16-231 the cube, 232-255 grey.
-- Returns nil for out-of-range indices.
local function colour256(g, n)
  if n < 0 or n > 255 then return nil end
  if n < 16 then return g.palette[n] end
  if n >= 232 then
    local v = 8 + (n - 232) * 10
    return v * 65536 + v * 256 + v
  end
  n = n - 16
  local function level(k) return k == 0 and 0 or 55 + k * 40 end
  return level(math.floor(n / 36)) * 65536 + level(math.floor(n / 6) % 6) * 256 + level(n % 6)
end

-- Write text with ANSI colour codes at (col, row). Returns the column
-- after the last character.
---@param col integer
---@param row integer
---@param s string
---@return integer
function Grid:ansi(col, row, s)
  local fg, bg, bold, fgn = self.fg, self.bg, false, nil
  local function apply(params)
    -- colon sub-parameters (e.g. 38:2::r:g:b) are not SGR semicolon codes
    if params:find("[^%d;]") then return end
    local codes = {}
    -- "a;b;" + gmatch("([^;]*);"): the same fields in Lua 5.1 and 5.4+
    -- ("[^;]*" alone also matches an empty field at the end in 5.1)
    for p in ((params == "" and "0" or params) .. ";"):gmatch("([^;]*);") do codes[#codes + 1] = tonumber(p) or 0 end
    local k = 1
    while k <= #codes do
      local c = codes[k]
      if c == 0 then fg, bg, bold, fgn = self.fg, self.bg, false, nil
      elseif c == 1 then bold = true
      elseif c == 22 then bold = false
      elseif c >= 30 and c <= 37 then fgn = c - 30
      elseif c >= 90 and c <= 97 then fgn = nil; fg = self.palette[c - 90 + 8]
      elseif c == 39 then fg, fgn = self.fg, nil
      elseif c >= 40 and c <= 47 then bg = self.palette[c - 40]
      elseif c >= 100 and c <= 107 then bg = self.palette[c - 100 + 8]
      elseif c == 49 then bg = self.bg
      elseif (c == 38 or c == 48) and codes[k + 1] == 5 then
        local v = colour256(self, codes[k + 2] or 0)
        if v then
          if c == 38 then fg, fgn = v, nil else bg = v end
        end
        k = k + 2
      elseif (c == 38 or c == 48) and codes[k + 1] == 2 then
        local r = clamp255(codes[k + 2] or 0)
        local gr = clamp255(codes[k + 3] or 0)
        local b = clamp255(codes[k + 4] or 0)
        local v = r * 65536 + gr * 256 + b
        if c == 38 then fg, fgn = v, nil else bg = v end
        k = k + 4
      end
      k = k + 1
    end
    if fgn then fg = self.palette[bold and fgn + 8 or fgn] end
  end
  local i = 1
  while i <= #s do
    local esc = s:find("\27", i, true)
    local plain = s:sub(i, (esc or #s + 1) - 1)
    if plain ~= "" then col = self:put(col, row, plain, fg, bg) end
    if not esc then break end
    -- ECMA-48 CSI: ESC [ params(0x30-0x3F) intermediates(0x20-0x2F) final(0x40-0x7E)
    local params, inter, final, stop = s:match("^%[([0-9:;<=>?]*)([ -/]*)([@-~])()", esc + 1)
    if params then
      if final == "m" and inter == "" then apply(params) end
      i = stop
    elseif s:sub(esc + 1, esc + 1) == "]" then
      -- OSC: terminated by BEL (\7) or ST (\27\\)
      local bel = s:find("\7", esc + 2, true)
      local st = s:find("\27\\", esc + 2, true)
      if bel and (not st or bel < st) then i = bel + 1
      elseif st then i = st + 2
      else break end
    else
      i = esc + 1   -- a lone escape: skip it
    end
  end
  return col
end

-- Remember cell i as drawn the way it is now.
local function drawn(g, i)
  g.dcell[i], g.dwide[i], g.dfg[i], g.dbg[i] = g.cell[i], g.wide[i], g.cfg[i], g.cbg[i]
end

-- Whether cell i would look the same as when it was last drawn. A blank
-- cell has no ink, so its fg does not show.
local function unchanged(g, i)
  local cell = g.cell[i]
  return g.dcell[i] == cell and g.dwide[i] == g.wide[i] and g.dbg[i] == g.cbg[i]
    and (cell == g.blank or g.dfg[i] == g.cfg[i])
end

-- Draw cell i at the grid's place moved by (dx, dy).
local function draw_cell(g, out, i, dx, dy)
  local cell = g.cell[i]
  if cell == CONT then return end
  local a = g.atlas
  local col, row = i % g.cols, math.floor(i / g.cols)
  out:mask(a.image, g.x + col * a.w + dx, g.y + row * a.h + dy, g.cfg[i], g.cbg[i],
    (cell % a.cols) * a.w, math.floor(cell / a.cols) * a.h, a.w * g.wide[i], a.h)
  drawn(g, i)
  if g.wide[i] == 2 then drawn(g, i + 1) end
end

-- Draw every cell.
---@param out ljdfr.Sink
---@param dx? integer
---@param dy? integer
function Grid:draw(out, dx, dy)
  dx, dy = dx or 0, dy or 0
  for i = 0, self.cols * self.rows - 1 do
    draw_cell(self, out, i, dx, dy)
    self.dirty[i] = false
  end
  self.ndirty = 0
end

-- Draw only the cells that look different from when they were last
-- drawn. Setting a cell and setting it back, or recolouring a blank
-- cell's ink, draws nothing. Draw at the same place as the last draw.
---@param out ljdfr.Sink
---@param dx? integer
---@param dy? integer
function Grid:flush(out, dx, dy)
  if self.ndirty == 0 then return end
  dx, dy = dx or 0, dy or 0
  local last = -1   -- the last cell drawn by this flush
  for i = 0, self.cols * self.rows - 1 do
    if self.dirty[i] then
      self.dirty[i] = false
      if not unchanged(self, i) then
        if self.cell[i] ~= CONT then
          draw_cell(self, out, i, dx, dy)
          last = i
        else
          if i > 0 and last ~= i - 1 then draw_cell(self, out, i - 1, dx, dy); last = i - 1 end
          drawn(self, i)
        end
      end
    end
  end
  self.ndirty = 0
end

-- The text of row `row`, for tests and logs.
---@param row integer
---@return string
function Grid:text(row)
  -- invert the atlas ranges once per call: cell -> code point
  local a, back = self.atlas, {}
  for _, r in ipairs(a.ranges) do
    for cp = r[1], r[2] do back[r[3] + (cp - r[1]) * r[4]] = cp end
  end
  local chars = {}
  for c = 0, self.cols - 1 do
    local cell = self.cell[row * self.cols + c]
    if cell ~= CONT then
      chars[#chars + 1] = text.encode(back[cell] or 0x3F)
    end
  end
  return table.concat(chars)
end

-- The colours of cell (col, row), for tests.
---@return integer fg, integer bg
function Grid:colours(col, row)
  local i = row * self.cols + col
  return self.cfg[i], self.cbg[i]
end

return M
