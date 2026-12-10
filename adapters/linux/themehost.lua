-- The theme host (types/ljdfr.lua ljdfr.Host): theme files from disk,
-- images decoded once into the image cache and mapped read-only.
local sys = require("sys")
local imgcache = require("imgcache")
local log = require("log").log

local M = {}

-- roots: theme directories. Images: PNG -> imgcache -> mmap; `pixels`
-- maps the runtime's image id (the PNG path) to { w, h, px, a8 }, for
-- the display (strip:port). The app calls loaded() once the theme is in.
---@param roots string[]
---@param cache_dir? string
function M.new(roots, cache_dir)
  local h = { roots = roots, cache_dir = cache_dir or imgcache.default_dir(), pixels = {}, built = 0 }
  function h.read(path) return sys.readall(path) end
  function h.image(path)
    local cpath, built = imgcache.get(path, h.cache_dir)
    if not cpath then return nil, built end
    if built then h.built = h.built + 1 end
    local img, err = imgcache.open(cpath)
    if not img then return nil, err end
    h.pixels[path] = img
    return img.w, img.h
  end
  function h.loaded(name, images)
    collectgarbage()
    collectgarbage()
    sys.C.malloc_trim(0)
    log("theme %s: %d images, %d decoded into %s", name, images, h.built, h.cache_dir)
  end
  return h
end

return M
