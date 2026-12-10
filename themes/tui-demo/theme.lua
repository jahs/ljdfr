-- tui-demo: one row of the tui grid across the bar, to see the atlas and
-- the grid drawn (ljdfr --theme tui-demo --render out.ppm). Touching a
-- cell turns it to the accent colour until the next touch.
local tui = import("tui")
local atlas = import("atlas-jetbrainsmono-14x33")

local M = {}

local FG, BG, ACCENT = 0xa9b1d6, 0x000000, 0x7aa2f7
-- Tokyo Night's terminal colours, for the ANSI part
local PALETTE = {
  [0] = 0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
  0x414868, 0xff7a93, 0xb9f27c, 0xff9e64, 0x7da6ff, 0xbb9af7, 0x0db9d7, 0xc0caf5,
}

function M.new()
  local root = { grid = nil, lit = nil }
  function root:handle(ev, out)
    if ev.type == "start" then
      local len, height = out:size()
      local len_cols = math.max(1, math.floor(len / atlas.w))
      local g = tui.grid{
        atlas = atlas,
        x = math.floor((len - len_cols * atlas.w) / 2),
        y = math.floor((height - atlas.h) / 2),
        cols = len_cols, fg = FG, bg = BG, palette = PALETTE,
      }
      self.grid = g
      local c = g:put(1, 0, "14:05 ")
      c = g:put(c, 0, "\u{F0379} \u{F030C} \u{F04AE}\u{F040A}\u{F04AD} \u{EEE8}\u{F027}\u{F028} ")
      c = g:put(c, 0, "╭─┬─╮ ┏━┓ ╔═╗ ▀▄█▌▐ ░▒▓ ▁▂▃▄▅▆▇█ ⣿⠿⡇⢸⠁⠂ ")
      c = g:ansi(c, 0, "\27[32mok\27[0m \27[1;33mwarn\27[0m \27[31merr\27[0m ")
      g:put(c, 0, "é ü ß ±", 0xc0caf5)
      g:draw(out)
    elseif ev.type == "touch" and ev.phase == "down" and self.grid then
      local g = self.grid
      local col = math.floor((ev.x - g.x) / atlas.w)
      if self.lit then g:paint(self.lit, 0, 1, FG, BG) end
      g:paint(col, 0, 1, BG, ACCENT)
      self.lit = col
      g:flush(out)
    end
  end
  return root
end

return M
