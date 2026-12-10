-- ljdfr command line: argv in, configuration out. Pure Lua (the common
-- subset of Lua 5.1/LuaJIT and Lua 5.5), so it is tested like the rest of
-- core. The configuration is plain data in three parts:
--
--   mode     "run" (the daemon), "render", "probe", "listen" or "decode"
--            (decode one PNG into the image cache: the daemon runs this
--            as a child on a cache miss)
--   app      for core/app.lua: theme, theme_opts (power, pixel_shift,
--            double_fn, passed to the theme's new), debug
--   host     for the adapters: themes (list of theme root directories),
--            cache, card, touch, verbose, raw
--   render   out, fn, tap, at (--render only)
local M = {}

M.USAGE = [[
usage: ljdfr [-v|-vv] [--theme NAME|DIR] [--card PATH] [--touch PATH]
             [--dim S] [--off S] [--no-adaptive] [--cache DIR]
             [--pixel-shift|--no-pixel-shift] [--double-fn MS]
       ljdfr --probe | --listen [-v|-vv]
       ljdfr --render OUT.ppm [--fn] [--tap X] [--at SECONDS] [--theme NAME|DIR]
       ljdfr --decode PNG [--cache DIR]
]]

---@class ljdfr.Config
---@field mode "run"|"render"|"probe"|"listen"|"decode"
---@field app ljdfr.AppConfig
---@field host ljdfr.HostConfig
---@field render { out?: string, fn: boolean, tap?: integer, at?: number }
---@field decode? string  the PNG for --decode

-- For the adapters. fds is set by the platform, not the command line:
-- what the service manager passed (sys.listen_fds), by name.
---@class ljdfr.HostConfig
---@field themes string[]
---@field cache? string
---@field card? string
---@field touch? string
---@field verbose boolean
---@field raw boolean
---@field fds? table<string, integer>

-- Parse args (a list of strings). themes: the default theme directory.
-- Returns the configuration, or nil, a message and an exit code (0 for
-- --help, 2 for a bad command line).
---@param args string[]
---@param themes string
---@return ljdfr.Config? config
---@return string? message
---@return integer? code
function M.parse(args, themes)
  local power = {}
  local c = {
    mode = "run",
    app = { theme = "omarchy", theme_opts = { power = power }, debug = false },
    host = { themes = { themes }, verbose = false, raw = false },
    render = { fn = false },
  }
  local i, bad, mode_flag = 1, nil, nil
  local function set_mode(mode, flag)
    if mode_flag and mode_flag ~= flag then
      bad = flag .. " conflicts with " .. mode_flag
      return
    end
    c.mode, mode_flag = mode, flag
  end
  local function val()
    i = i + 1
    if args[i] == nil then bad = args[i - 1] .. " needs a value" end
    return args[i]
  end
  local function num(min_v, strict, whole)
    local flag = args[i]
    local v = val()
    if v == nil then return nil end
    local n = tonumber(v)
    if not n or n - n ~= 0 then bad = flag .. ": finite number expected, got " .. v; return nil end
    if whole and n ~= math.floor(n) then bad = flag .. ": integer expected, got " .. v; return nil end
    if min_v ~= nil and (strict and n <= min_v or (not strict and n < min_v)) then
      bad = flag .. ": must be " .. (strict and "> " or ">= ") .. tostring(min_v) .. ", got " .. v
      return nil
    end
    return n
  end
  while args[i] ~= nil and not bad do
    local a = args[i]
    if a == "--probe" then set_mode("probe", a)
    elseif a == "--listen" then set_mode("listen", a)
    elseif a == "-v" then c.host.verbose = true
    elseif a == "-vv" then c.host.verbose, c.host.raw = true, true
    elseif a == "--card" then c.host.card = val()
    elseif a == "--touch" then c.host.touch = val()
    elseif a == "--theme" then c.app.theme = val()
    elseif a == "--render" then set_mode("render", a); c.render.out = val()
    elseif a == "--decode" then set_mode("decode", a); c.decode = val()
    elseif a == "--fn" then c.render.fn = true
    elseif a == "--tap" then c.render.tap = num(0, false, true)
    elseif a == "--at" then c.render.at = num(0, false, false)
    elseif a == "--dim" then power.dim = num(0, true, false)
    elseif a == "--off" then power.off = num(0, true, false)
    elseif a == "--no-adaptive" then power.adaptive = false
    elseif a == "--pixel-shift" then c.app.theme_opts.pixel_shift = true
    elseif a == "--no-pixel-shift" then c.app.theme_opts.pixel_shift = false
    elseif a == "--double-fn" then c.app.theme_opts.double_fn = num(0, false, false)
    elseif a == "--cache" then c.host.cache = val()
    elseif a == "-h" or a == "--help" then return nil, M.USAGE, 0
    else bad = "unknown argument " .. a end
    i = i + 1
  end
  if bad then return nil, bad .. "\n" .. M.USAGE, 2 end
  if power.dim and power.off and power.off < power.dim then
    return nil, "--off must be >= --dim\n" .. M.USAGE, 2
  end
  c.app.debug = c.host.verbose
  -- --theme takes a name under the theme directory or a directory path;
  -- a path's parent is searched before the default themes directory so
  -- custom themes can import built-in libraries (base, atlases, tui).
  local theme = c.app.theme
  if theme:find("/", 1, true) then
    local path = theme:gsub("/+$", "")
    if path == "" then return nil, "--theme: no theme name in " .. theme .. "\n" .. M.USAGE, 2 end
    local parent, name = path:match("^(.*)/([^/]+)$")
    if name then
      local dir = parent ~= "" and parent or "/"
      c.app.theme = name
      c.host.themes = dir == themes and { themes } or { dir, themes }
    else
      c.app.theme = path
    end
  end
  return c
end

return M
