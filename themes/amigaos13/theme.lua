-- amigaos13: the Touch Bar as AmigaOS 1.3's Workbench.
--
-- Workbench 1.3's four colours on its blue screen, Topaz text (Topaz
-- Unicode at 8 x 16), and keys drawn as 1.3 drew its gadgets: an outline
-- and a label, no bevels. A pressed gadget is complemented (GADGHCOMP):
-- each pen n becomes pen 3 - n (blue <-> orange, white <-> black).
local base = import("base")
local text = import("text")
local atlas = import("atlas-topaz-8x16-ascii")

local M = {}

-- Workbench 1.3's default palette, pens 0..3.
M.colors = {
  blue = 0x0055AA,    -- 0: the screen, a gadget's face
  white = 0xFFFFFF,   -- 1: text
  black = 0x000022,   -- 2: outlines
  orange = 0xFF8800,  -- 3: highlights
}
local PEN = { [0] = M.colors.blue, M.colors.white, M.colors.black, M.colors.orange }

local FACE, LABEL, OUTLINE = 0, 1, 2
local OUTLINE_PX = 2
local MENU_W, KEY_W, GAP = 68, 144, 16

local function gadget_check(self, w, h)
  if #self.sx * atlas.w > w - 2 * OUTLINE_PX or atlas.h > h - 2 * OUTLINE_PX then
    error(("%s: the label does not fit a %dx%d gadget"):format(self.text, w, h), 0)
  end
end

local function gadget_draw(self, out, x, y, w, h, active)
  local face, label, outline = PEN[FACE], PEN[LABEL], PEN[OUTLINE]
  if active then face, label, outline = PEN[3 - FACE], PEN[3 - LABEL], PEN[3 - OUTLINE] end
  out:fill(x, y, w, h, outline)
  out:fill(x + OUTLINE_PX, y + OUTLINE_PX, w - 2 * OUTLINE_PX, h - 2 * OUTLINE_PX, face)
  local n = #self.sx
  local tx = x + math.floor((w - n * atlas.w) / 2)
  local ty = y + math.floor((h - atlas.h) / 2)
  for i = 1, n do
    out:mask(atlas.image, tx + (i - 1) * atlas.w, ty, label, face, self.sx[i], self.sy[i], atlas.w, atlas.h)
  end
end

---@param label string
---@param keys string[]
---@param w? integer
---@return base.Key
function M.gadget(label, keys, w)
  local sx, sy, i = {}, {}, 1
  while i <= #label do
    local cp
    cp, i = text.decode(label, i)
    local c = text.lookup(atlas, cp)
    sx[#sx + 1] = (c % atlas.cols) * atlas.w
    sy[#sy + 1] = math.floor(c / atlas.cols) * atlas.h
  end
  local g = base.key{
    w = w, keys = keys, label = label,
    draw = gadget_draw, check = gadget_check,
  } --[[@as any]]
  g.text, g.sx, g.sy = label, sx, sy
  return g
end

function M.media()
  local g = M.gadget
  return base.groups{
    key_w = KEY_W, gap = GAP,
    margin_right = MENU_W + GAP,
    g("Menu", { "KEY_LEFTMETA", "KEY_SPACE" }, MENU_W),
    base.gap(GAP),
    { g("Bright -", { "KEY_BRIGHTNESSDOWN" }), g("Bright +", { "KEY_BRIGHTNESSUP" }) },
    { g("Keys -", { "KEY_KBDILLUMDOWN" }), g("Keys +", { "KEY_KBDILLUMUP" }) },
    { g("|<<", { "KEY_PREVIOUSSONG" }), g(">||", { "KEY_PLAYPAUSE" }), g(">>|", { "KEY_NEXTSONG" }) },
    { g("Mute", { "KEY_MUTE" }), g("Vol -", { "KEY_VOLUMEDOWN" }), g("Vol +", { "KEY_VOLUMEUP" }) },
  }
end

function M.fkeys()
  local row = { gap = GAP }
  for i = 1, 12 do row[i] = M.gadget("F" .. i, { "KEY_F" .. i }) end
  return base.row(row)
end

function M.new(opts)
  return base.new{
    opts = opts,
    background = M.colors.blue,
    default = "media",  -- Fn released
    fn = "fkeys",       -- Fn held
    layers = { media = M.media(), fkeys = M.fkeys() },
  }
end

return M
