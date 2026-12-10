-- omarchy-tte: the omarchy theme, built up on screen each time the bar
-- lights up (decrypt, rain or middleout), in the Omarchy theme's colours.
--
-- Pass settings via opts.tte to new(opts), e.g.:
--   local base_t = import("omarchy-tte")
--   return { new = function(opts)
--     local o = {}; for k, v in pairs(opts or {}) do o[k] = v end
--     o.tte = { effect = "rain" }
--     return base_t.new(o)
--   end }
local omarchy = import("omarchy")
local tte = import("tte")

local M = {}

M.defaults = {
  effect = "random",     -- "decrypt", "rain", "middleout", or "random": another each wake
  fn_effect = "open",    -- the row Fn switches to opens from the middle; false: at once
  fps = 60,
  speed = 1,             -- > 1 plays faster
  repeat_every = false,  -- seconds: build again that long after a build ends (a demo)
  log = true,            -- log each build's frames and fps
}

M.omarchy = omarchy

function M.new(opts)
  opts = opts or {}
  local settings = {}
  for k, v in pairs(M.defaults) do settings[k] = v end
  for k, v in pairs(opts.tte or {}) do settings[k] = v end
  local look = omarchy.look
  return tte.wrap(omarchy.new(opts), {
    settings = settings,
    colors = { palette = look.ansi, accent = look.colors.down, glint = look.about_colors.glint },
  })
end

return M
