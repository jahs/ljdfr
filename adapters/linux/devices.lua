-- The Touch Bar's devices on Linux: finding and opening them, the ports
-- they provide to the app (display, keys, backlight), and closing them.
-- Reading them into the app is input.lua.
local sys = require("sys")
local drm = require("drm")
local evdev = require("evdev")
local uinput = require("uinput")
local appletbdrm = require("appletbdrm")
local keycodes = require("core.keycodes")
local log = require("log").log

local DRIVER = "appletbdrm"
local TOUCH_NAME = "Apple Inc. Touch Bar Display Touchpad"
local UINPUT_NAME = "ljdfr Virtual Input Device"
local TOUCHBAR_BL = { "appletb_backlight", "display-pipe", "228600000.dsi.0" }
local PANEL_BL = { "apple-panel-bl", "gmux_backlight", "intel_backlight", "acpi_video0" }

local M = {}

-- Backlight (sysfs) ---------------------------------------------------------

local function find_backlight(names)
  for _, entry in ipairs(sys.glob("/sys/class/backlight", ".")) do
    for _, n in ipairs(names) do
      if entry:find(n, 1, true) then return "/sys/class/backlight/" .. entry end
    end
  end
end

local function read_num(path) return tonumber(sys.slurp(path) or "") end

-- A panel backlight that is not there at start (its driver loads late) is
-- looked for again at most this often, so adaptive brightness starts when
-- it appears.
local PANEL_RETRY = 5

-- The Touch Bar backlight, written through one fd: `fd` if the service
-- manager passed one (OpenFile=), else `brightness` opened here. If the
-- device is re-created under us (a USB reset), writes fail with ENODEV:
-- reopen if this process may, else stop the daemon so its service
-- restarts it with a new fd.
local function backlight(fd)
  local path = find_backlight(TOUCHBAR_BL)
  if not path then
    if fd then sys.C.close(fd) end
    return nil, "no Touch Bar backlight in /sys/class/backlight"
  end
  local passed = fd ~= nil
  if not fd then
    local err
    fd, err = sys.open(path .. "/brightness", sys.O_WRONLY)
    if not fd then return nil, err end
  end
  local panel, panel_tried = find_backlight(PANEL_BL), sys.now()
  local b = {
    path = path, panel = panel, passed = passed,
    max = read_num(path .. "/max_brightness") or 1,
    initial = read_num(path .. "/brightness"),
  }
  local gone = false
  local function write(level)
    local ok, werr, e = sys.write_fd(fd, tostring(level))
    if ok then return end
    if e ~= sys.ENODEV and e ~= sys.ENOENT then log("backlight: %s", tostring(werr)); return end
    local nfd = sys.open(path .. "/brightness", sys.O_WRONLY)
    if nfd then
      sys.C.close(fd)
      fd = nfd
      log("backlight %s: %s; reopened it", path, werr)
      ok, werr = sys.write_fd(fd, tostring(level))
      if ok then return end
    end
    if not gone then
      gone = true
      log("backlight %s: %s; exiting for a restart", path, tostring(werr))
      sys.terminate_self()
    end
  end
  function b.set(level) write(level) end
  function b.panel_fraction()
    if not panel then
      local now = sys.now()
      if now - panel_tried < PANEL_RETRY then return nil end
      panel_tried = now
      panel = find_backlight(PANEL_BL)
      if not panel then return nil end
      log("panel backlight %s appeared: adaptive brightness on", panel)
    end
    local v, max = read_num(panel .. "/brightness"), read_num(panel .. "/max_brightness")
    if not v or not max or max == 0 then return nil end
    return v / max
  end
  function b.restore()
    -- on the way out: a device already gone is no reason for a restart
    if b.initial and not gone then
      local ok, werr = sys.write_fd(fd, tostring(b.initial))
      if not ok then log("backlight %s: not restored: %s", path, tostring(werr)) end
    end
  end
  function b.close() sys.C.close(fd) end
  return b
end

-- Input devices ---------------------------------------------------------------

-- Real input devices other than the digitizer: keyboards (Fn, activity),
-- pointers (activity), the lid switch. Virtual devices (ours, tiny-dfr's)
-- are skipped so our own key presses do not count as activity.
--
-- Each is a record with up to two readers of the same device:
--   act     every event, stamped on CLOCK_MONOTONIC (sys.now's clock), for
--           activity; nil for a device that only has switches
--   watch   a reader the kernel filters down to Fn and the lid (EVIOCSMASK),
--           nil if the device has neither; typing and pointing never wake
--           it, so act can be left unread while the theme takes activity
--           late (input.lua)
--   always  the filter could not be set: act carries Fn or the lid itself
--           and is read at once, as it was before readers were split
-- plus path, label, source (the activity log label), fn, lid. Returns the
-- devices not already in `open` (a set of paths) or `skip`.
---@class ljdfr.InputDevice
---@field path string
---@field label string
---@field source string
---@field fn boolean
---@field lid boolean
---@field act table?
---@field watch table?
---@field always boolean
---@field lost string?  why reading it failed; input.lua drops it

---@return ljdfr.InputDevice[]
function M.scan_inputs(open, skip)
  local out = {}
  for _, ev in ipairs(sys.glob("/sys/class/input", "^event%d+$")) do
    local path = "/dev/input/" .. ev
    local target = sys.readlink("/sys/class/input/" .. ev) or ""
    if not open[path] and path ~= skip and not target:find("/devices/virtual/", 1, true)
        and sys.slurp("/sys/class/input/" .. ev .. "/device/name") ~= TOUCH_NAME then
      local d = evdev.open(path)
      if d then
        local label = sys.slurp("/sys/class/input/" .. ev .. "/device/name") or ev
        local rec = {
          path = path, label = label, source = ("%s %s"):format(path, label),
          fn = d:has(evdev.EV_KEY, evdev.KEY_FN), lid = d:has(evdev.EV_SW, evdev.SW_LID), always = false,
        }
        local types = d:types()
        if types[evdev.EV_KEY] or types[evdev.EV_REL] or types[evdev.EV_ABS] then
          -- EVIOCSCLOCKID must succeed for late-activity timestamps to match
          -- CLOCK_MONOTONIC; otherwise fall back to always-polled mode.
          if not d:set_clock(1) then rec.always = true end
          rec.act = d
        end
        if rec.fn or rec.lid then
          local allow = {}
          if rec.fn then allow[evdev.EV_KEY] = { evdev.KEY_FN } end
          if rec.lid then allow[evdev.EV_SW] = { evdev.SW_LID } end
          local w = rec.act and evdev.open(path) or d   -- a switch-only device: its reader is the watch
          if w and w:set_mask(allow) then
            rec.watch = w
          else
            if w and w ~= d then w:close() end
            rec.act, rec.always = d, true
          end
        end
        if rec.act or rec.watch then out[#out + 1] = rec else d:close() end
      end
    end
  end
  return out
end

-- Fn held / lid closed now, read from whichever reader the device has.
---@param rec ljdfr.InputDevice
function M.input_state(rec, what)
  local r = (rec.watch or rec.act) --[[@as table]]   -- a record always has one (scan_inputs)
  if what == "fn" then return r:key_down(evdev.KEY_FN) end
  return r:switch_on(evdev.SW_LID)
end

---@param rec ljdfr.InputDevice
function M.input_close(rec)
  if rec.act then rec.act:close() end
  if rec.watch and rec.watch ~= rec.act then rec.watch:close() end
end

-- The kernel's multitouch state, for core.touch's resync.
function M.touch_snapshot(dev)
  local n = dev.nslots or 11
  local cur = dev:absinfo(evdev.ABS_MT_SLOT)
  local snap = { slot = cur and cur.value or 0, slots = {} }
  local ids = dev:mt_slots(evdev.ABS_MT_TRACKING_ID, n)
  local xs = dev:mt_slots(evdev.ABS_MT_POSITION_X, n)
  local ds = dev:mt_slots(evdev.ABS_MT_DISTANCE, n)
  for s = 0, n - 1 do
    snap.slots[s] = { id = ids and ids[s] or -1, x = xs and xs[s] or 0, dist = ds and ds[s] or 0 }
  end
  return snap
end

function M.rawlog(typ, code, value, sec, usec)
  log("  %d.%06d %s %s %d", sec, usec, evdev.TYPE_NAME[typ] or tostring(typ),
    evdev.code_name(typ, code), value)
end

-- Card and digitizer --------------------------------------------------------

---@return table? cardinfo, string? err
function M.open_card(opt)
  local card_path = opt.card or drm.find_card(DRIVER)
  if not card_path then return nil, ("no %s card (Touch Bar not in display mode?)"):format(DRIVER) end
  local card, err = drm.open(card_path)
  if not card then return nil, tostring(err) end
  local v, verr = card:version()
  if not v then return nil, ("%s: DRM_IOCTL_VERSION: %s"):format(card_path, verr) end
  log("card %s: %s %d.%d.%d (%s)", card_path, v.name, v.major, v.minor, v.patch, v.desc)
  local res
  res, err = card:resources()
  if not res then
    log("card %s: no mode resources: %s", card_path, err)
    res = { connectors = {}, crtcs = {}, encoders = {} }
  end
  local conn
  for _, id in ipairs(res.connectors) do
    local c, cerr = card:connector(id)
    if not c then
      log("connector %d: %s", id, cerr)
    else
      local modes = {}
      for _, m in ipairs(c.modes) do modes[#modes + 1] = ("%dx%d@%d"):format(m.w, m.h, m.refresh) end
      if not conn and c.connection == "connected" and c.modes[1] then conn = c end
      log("connector %s (id %d): %s, %dx%d mm, modes %s", c.name, c.id, c.connection,
        c.mm[1], c.mm[2], #modes > 0 and table.concat(modes, " ") or "none")
    end
  end
  return { card = card, path = card_path, res = res, conn = conn }
end

-- The digitizer at opt.touch, or found by name; quiet = no log line (a
-- reopen after it was lost).
---@return table? dev, string? err
function M.open_touch(opt, quiet)
  local path = opt.touch or evdev.find(TOUCH_NAME)
  if not path then return nil, ("no input device named %q"):format(TOUCH_NAME) end
  local dev, err = evdev.open(path)
  if not dev then return nil, err end
  local ax = dev:absinfo(evdev.ABS_MT_POSITION_X)
  if not quiet then
    local ay = dev:absinfo(evdev.ABS_MT_POSITION_Y)
    log("touch %s: %s, x %s, y %s", path, dev:name() or "?",
      ax and ("%d..%d"):format(ax.min, ax.max) or "?", ay and ("%d..%d"):format(ay.min, ay.max) or "?")
  end
  local xmin = ax and ax.min or 0
  local xmax = ax and ax.max or 32767
  dev.xmin = xmin
  dev.xrange = math.max(1, xmax - xmin + 1)
  return dev
end

function M.describe_touch(dev)
  for _, code in ipairs(dev:codes(evdev.EV_ABS, 0x3f) or {}) do
    local a = dev:absinfo(code)
    log("  abs %-16s %s", evdev.code_name(evdev.EV_ABS, code),
      a and ("%d..%d res %d"):format(a.min, a.max, a.res) or "?")
  end
  local keys = {}
  for _, code in ipairs(dev:codes(evdev.EV_KEY, 0x2ff) or {}) do
    keys[#keys + 1] = evdev.code_name(evdev.EV_KEY, code)
  end
  log("  keys %s", table.concat(keys, " "))
end

-- Everything the daemon needs ---------------------------------------------

---@class ljdfr.LinuxDevices
---@field ports { display: ljdfr.DisplayPort, keys: ljdfr.KeysPort, backlight: ljdfr.BacklightPort }
---@field fn_held boolean     Fn is down now
---@field lid_closed boolean  the lid is closed now
---@field strip table         the scanout strip
---@field touch table?        the digitizer (nil while it is gone)
---@field inputs ljdfr.InputDevice[]  keyboards, pointers, the lid switch
---@field open_paths table<string, boolean>
---@field devwatch integer?   inotify fd on /dev/input
---@field close fun(self: ljdfr.LinuxDevices)

-- Open the card (and show a scanout), the digitizer, a uinput keyboard,
-- the backlight and the other input devices. pixels: the theme host's
-- images, for the display. opt.fds (sys.listen_fds): `uinput` and
-- `backlight` already open, passed by the service manager, used instead
-- of opening those here. On failure, closes what it opened.
---@return ljdfr.LinuxDevices? dev, string? err
function M.open(opt, pixels)
  local cardinfo, err = M.open_card(opt)
  if not cardinfo then return nil, err end
  local card, conn = cardinfo.card, cardinfo.conn
  if not conn then card:close(); return nil, "no connected connector on " .. cardinfo.path end
  local touch
  touch, err = M.open_touch(opt)
  if not touch then card:close(); return nil, err end
  if opt.raw then M.describe_touch(touch) end

  local scan
  scan, err = card:scanout(conn, cardinfo.res)
  if not scan then touch:close(); card:close(); return nil, err end
  local strip = appletbdrm.strip(scan)
  log("scanout %s: %dx%d, buffer %dx%d pitch %d, crtc %d", conn.name,
    scan.w, scan.h, scan.cols, scan.rows, scan.pitch, scan.crtc)

  local codes = {}
  for _, c in pairs(keycodes) do codes[#codes + 1] = c end
  local keyboard
  local fds = opt.fds or {}
  keyboard, err = uinput.new(UINPUT_NAME, codes, fds.uinput)
  if not keyboard then touch:close(); card:close(); return nil, "uinput: " .. err end

  local bl
  bl, err = backlight(fds.backlight)
  if not bl then keyboard:close(); touch:close(); card:close(); return nil, err end
  log("backlight %s%s (max %d, now %s)%s", bl.path, bl.passed and " (fd passed in)" or "", bl.max,
    tostring(bl.initial), bl.panel and (", panel " .. bl.panel) or ", no panel backlight yet")

  local dev = {
    strip = strip, touch = touch, inputs = {}, open_paths = {},
    fn_held = false, lid_closed = false,
    ports = {
      display = appletbdrm.display(strip, card, pixels, log),
      keys = { send = function(keys, down)
        local kok, kerr = keyboard:keys(keys, down and 1 or 0)
        if not kok then log("uinput: %s", tostring(kerr)) end
      end },
      backlight = { level = bl.initial, max = bl.max, set = bl.set, panel = bl.panel_fraction },
    },
  }
  for _, dv in ipairs(M.scan_inputs(dev.open_paths, touch.path)) do
    dev.inputs[#dev.inputs + 1] = dv
    dev.open_paths[dv.path] = true
  end
  local fn_names, lid_names, acts, unmasked = {}, {}, 0, 0
  for _, dv in ipairs(dev.inputs) do
    if dv.fn then
      fn_names[#fn_names + 1] = dv.path
      if M.input_state(dv, "fn") then dev.fn_held = true end  -- Fn may already be held
    end
    if dv.lid then
      lid_names[#lid_names + 1] = dv.path
      if M.input_state(dv, "lid") then dev.lid_closed = true end
    end
    if dv.act then acts = acts + 1 end
    if dv.always then unmasked = unmasked + 1 end
  end
  log("fn from %s; lid from %s; activity from %d devices%s",
    #fn_names > 0 and table.concat(fn_names, " ") or "nothing (fn layer unreachable)",
    #lid_names > 0 and table.concat(lid_names, " ") or "nothing", acts + 1,
    unmasked > 0 and (" (%d read at once: no event mask)"):format(unmasked) or "")

  -- Devices come and go: resume re-creates the internal keyboard and
  -- trackpad, and a USB reset can re-create the digitizer. input.lua
  -- watches /dev/input and picks up whatever appears.
  local werr
  dev.devwatch, werr = sys.watch_dir("/dev/input")
  if not dev.devwatch then log("%s; input devices added later will be missed", werr) end

  -- Close in this order: the keyboard (the app has released its keys:
  -- app:stop() lifts every contact), the backlight back
  -- to where it was, the inputs, and last the card, which drops the
  -- framebuffer and master.
  function dev.close(self)
    keyboard:close()
    bl.restore()
    bl.close()
    for _, dv in ipairs(self.inputs) do M.input_close(dv) end
    if self.touch then self.touch:close() end
    if self.devwatch then sys.C.close(self.devwatch) end
    card:close()
  end
  return dev
end

return M
