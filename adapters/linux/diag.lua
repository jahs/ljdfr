-- Diagnostics with no app: --probe and --listen.
local sys = require("sys")
local devices = require("devices")
local Touch = require("core.touch")
local log = require("log").log

local M = {}

-- Card, connector and digitizer, then exit. Read-only, so it is safe
-- next to a running tiny-dfr.
function M.probe(opt)
  local cardinfo, err = devices.open_card(opt)
  if not cardinfo then return nil, err end
  local touch
  touch, err = devices.open_touch(opt)
  if not touch then cardinfo.card:close(); return nil, err end
  if opt.raw then devices.describe_touch(touch) end
  local rss, anon = sys.mem()
  log("ready: rss %d kB, private %d kB", rss, anon)
  touch:close()
  cardinfo.card:close()
  return true
end

-- Log touches until a signal: no display, no keys.
function M.listen(opt)
  local touch, err = devices.open_touch(opt)
  if not touch then return nil, err end
  if opt.raw then devices.describe_touch(touch) end
  local function show(what)
    return function(slot, c)
      if opt.verbose then
        log("%-4s slot %-2d id %-5d x %5d%s", what, slot, c.id, c.x, c.dist ~= 0 and " light" or "")
      end
    end
  end
  local contacts = Touch.new({ down = show("down"), move = show("move"), up = show("up") },
    devices.touch_snapshot(touch))
  local sigfd, serr = sys.signalfd({ sys.SIGINT, sys.SIGTERM })
  if not sigfd then touch:close(); return nil, "signalfd: " .. serr end
  local rss, anon = sys.mem()
  log("ready: rss %d kB, private %d kB", rss, anon)
  local fds, ready = { touch.fd, sigfd }, {}
  local function on_raw(typ, code, value, sec, usec)
    if opt.raw then devices.rawlog(typ, code, value, sec, usec) end
    if contacts:feed(typ, code, value) == "resync" then contacts:resync(devices.touch_snapshot(touch)) end
  end
  while true do
    sys.wait(fds, -1, ready)
    if ready[sigfd] then sys.C.close(sigfd); touch:close(); return true end
    if ready[touch.fd] then
      local ok, derr = touch:drain(on_raw)
      if not ok then sys.C.close(sigfd); touch:close(); return nil, derr end
    end
  end
end

return M
