-- Linux input for the platform loop (ljdfr): wait() blocks on the devices
-- with poll; catch_up(app) reports activity read late; read(app) is the
-- reader app:turn calls, reporting what arrived through the app's methods.
--
--   digitizer  evdev multitouch -> core.touch -> app:touch(phase, slot, x)
--              with x scaled to strip pixels
--   inputs     any key / motion -> app:activity; KEY_FN -> app:fn;
--              SW_LID -> app:lid
--   /dev/input something appeared: open new inputs, reopen the digitizer
--   signals    SIGINT / SIGTERM -> "stop"; SIGUSR1 -> an error, to test the
--              crash screen (systemctl kill -s USR1 <unit>)
--
-- Activity, read late: keyboards and pointers send ~20 reports a second
-- while in use, and the theme needs them only to move its dim deadline.
-- While app:activity_late() is true their activity readers are left out of
-- the poll (Fn and the lid come through a second reader the kernel filters
-- down to them, devices.lua), and before every turn catch_up drains them
-- and reports the last input in a turn at that input's own time (monotonic,
-- not before the last turn), so the deadline comes out as if it had been
-- reported at once. When the theme wants activity at once (the bar is
-- dimmed or dark) they are polled again.
local sys = require("sys")
local evdev = require("evdev")
local devices = require("devices")
local Touch = require("core.touch")
local log = require("log").log

local M = {}

---@class ljdfr.LinuxInput
---@field begin fun(app: ljdfr.App)  report contacts already down
---@field wait fun(ms: integer)  block until input or ms pass (-1: no timeout)
---@field catch_up fun(app: ljdfr.App)  report activity read late, in a turn at its time
---@field read fun(app: ljdfr.App): string?  report what arrived; "stop" on a signal
---@field crash_wait fun(ms: integer): string?  after a crash: "touch", "stop", or nil after ms
---@field close fun()  close the signalfd

-- Input on `dev` (devices.open). Blocks SIGINT, SIGTERM and SIGUSR1 to
-- read them from a signalfd instead.
---@param dev ljdfr.LinuxDevices
---@param opt { verbose?: boolean, raw?: boolean, touch?: string }
---@return ljdfr.LinuxInput? input, string? err
function M.new(dev, opt)
  local sigfd, err = sys.signalfd({ sys.SIGINT, sys.SIGTERM, sys.SIGUSR1 })
  if not sigfd then return nil, "signalfd: " .. err end

  local inputs, open_paths = dev.inputs, dev.open_paths
  local strip_len = dev.strip.len
  ---@type table?
  local touch = dev.touch
  local xmin = dev.touch.xmin or 0
  local xrange = dev.touch.xrange or dev.touch.xmax or 32768
  local app                     -- the app being reported to (begin / read)
  local late = false            -- activity readers left out of the poll
  local last_turn = -math.huge  -- the time of the last turn: catch-up never goes back
  -- Per-keyboard Fn state so unplugging one keyboard never drops Fn held on another.
  local fn_down = {}
  local fn_state = dev.fn_held and true or false
  for _, dv in ipairs(inputs) do
    if dv.fn and devices.input_state(dv, "fn") then fn_down[dv] = true; fn_state = true end
  end
  local function sync_fn()
    local any = false
    for _, v in pairs(fn_down) do if v then any = true; break end end
    if any ~= fn_state then
      fn_state = any
      app:fn(any)
    end
  end

  local function px(x) return math.floor((x - xmin) * strip_len / xrange) end
  local function on_contact(phase)
    return function(slot, c)
      if opt.verbose then
        log("%-4s slot %-2d id %-5d x %5d px %4d%s", phase, slot, c.id, c.x, px(c.x),
          c.dist ~= 0 and " light" or "")
      end
      app:touch(phase, slot, px(c.x))
    end
  end
  local handlers = { down = on_contact("down"), move = on_contact("move"), up = on_contact("up") }
  local contacts

  local fds, ready = {}, {}
  local function rebuild_fds()
    for j = #fds, 1, -1 do fds[j] = nil end
    if sigfd then fds[#fds + 1] = sigfd end
    if dev.devwatch then fds[#fds + 1] = dev.devwatch end
    if touch then fds[#fds + 1] = touch.fd end
    for _, dv in ipairs(inputs) do
      if dv.watch then fds[#fds + 1] = dv.watch.fd end
      if dv.act and dv.act ~= dv.watch and (dv.always or not late) then fds[#fds + 1] = dv.act.fd end
    end
  end
  rebuild_fds()

  -- Something appeared in /dev/input: open new devices; reopen the
  -- digitizer if it was lost.
  local function rescan()
    local added = devices.scan_inputs(open_paths, touch and touch.path)
    for _, dv in ipairs(added) do
      log("input %s (%s) added%s%s", dv.path, dv.label, dv.fn and ", Fn" or "", dv.lid and ", lid" or "")
      if dv.fn and devices.input_state(dv, "fn") then fn_down[dv] = true; sync_fn() end
      if dv.lid then
        local closed = devices.input_state(dv, "lid")
        if closed ~= nil then app:lid(closed) end
      end
      inputs[#inputs + 1] = dv
      open_paths[dv.path] = true
    end
    if not touch then
      local back = devices.open_touch(opt, true)
      if back then
        touch, xmin, xrange = back, back.xmin or 0, back.xrange or back.xmax or 32768
        dev.touch = back
        contacts = Touch.new(handlers, devices.touch_snapshot(back))
        log("touch %s back", back.path)
      end
    end
    rebuild_fds()
  end

  local current, current_dv  -- device being drained, for activity logging & Fn tracking
  -- a watch reader (Fn, lid), or a device read whole (always)
  local function on_input(typ, code, value)
    if typ == evdev.EV_KEY or typ == evdev.EV_REL or typ == evdev.EV_ABS then
      app:activity(current)
      if typ == evdev.EV_KEY and code == evdev.KEY_FN and value ~= 2 then
        fn_down[current_dv] = (value == 1)
        sync_fn()
      end
    elseif typ == evdev.EV_SW and code == evdev.SW_LID then
      app:lid(value == 1)
    end
  end
  -- an activity reader read at once (Fn and the lid come from the watch)
  local function on_activity(typ)
    if typ == evdev.EV_KEY or typ == evdev.EV_REL or typ == evdev.EV_ABS then app:activity(current) end
  end
  -- an activity reader read late: remember when the last input was
  local late_at, late_source = nil, nil
  local function on_late(typ, _, _, sec, usec)
    if typ == evdev.EV_KEY or typ == evdev.EV_REL or typ == evdev.EV_ABS then
      local t = sec + usec * 1e-6
      if not late_at or t > late_at then late_at, late_source = t, current end
    end
  end
  local function report_late(a) a:activity(late_source) end
  local function on_touch_raw(typ, code, value, sec, usec)
    if opt.raw then devices.rawlog(typ, code, value, sec, usec) end
    if contacts:feed(typ, code, value) == "resync" then contacts:resync(devices.touch_snapshot(touch)) end
  end

  -- Drain reader r of device dv with fn; a read error marks dv lost.
  local function drain(dv, r, fn)
    current, current_dv = dv.source, dv
    local ok, derr = r:drain(fn)
    if not ok then dv.lost = derr end
  end

  local port = {}

  -- Contacts already down are reported as the decoder starts.
  function port.begin(a)
    app = a
    contacts = Touch.new(handlers, devices.touch_snapshot(touch))
    local rss, anon = sys.mem()
    log("ready: rss %d kB, private %d kB", rss, anon)
  end

  function port.wait(ms)
    local want = app ~= nil and app:activity_late()
    if want ~= late then
      late = want
      rebuild_fds()
      if opt.verbose then log("activity: %s", late and "read late" or "watched") end
    end
    sys.wait(fds, ms, ready)
  end

  -- Before a turn: activity that waited in the unread readers, reported in
  -- a turn of its own at the time of the last input. Skipped if a signal is
  -- ready (so shutdown does not run a spurious activity turn).
  function port.catch_up(a)
    app = a
    if not late or (sigfd and ready[sigfd]) then return end
    late_at = nil
    for _, dv in ipairs(inputs) do
      if dv.act and not dv.always and not dv.lost then drain(dv, dv.act, on_late) end
    end
    if late_at then
      local t = math.max(late_at, last_turn)
      if opt.verbose then
        log("activity read late: last input %.3f s before now (%s)", sys.now() - late_at, late_source)
      end
      last_turn = t
      a:turn(t, report_late)
    end
  end

  function port.read(a)
    app = a
    last_turn = a.now
    if sigfd and ready[sigfd] then
      local sig = sys.read_signal(sigfd)
      if sig == sys.SIGUSR1 then error("SIGUSR1: a test of the crash screen", 0) end
      if sig then
        log("signal %d, exiting", sig)
        return "stop"
      end
    end
    -- Inputs before touch, so a touch that arrives with an Fn change
    -- sees the new layer.
    for j = #inputs, 1, -1 do
      local dv = inputs[j]
      if dv.watch and ready[dv.watch.fd] then drain(dv, dv.watch, on_input) end
      if dv.act and dv.act ~= dv.watch and ready[dv.act.fd] and not dv.lost then
        drain(dv, dv.act, dv.always and on_input or on_activity)
      end
      if dv.lost then
        log("%s (%s): %s; no longer reading it", dv.path, dv.label, dv.lost)
        if dv.fn then fn_down[dv] = nil; sync_fn() end
        devices.input_close(dv)
        open_paths[dv.path] = nil
        table.remove(inputs, j)
        rebuild_fds()
      end
    end
    if touch and ready[touch.fd] then
      local tok, terr = touch:drain(on_touch_raw)
      if not tok then
        log("%s: %s; waiting for the digitizer to come back", touch.path, terr)
        app:lift_all()
        contacts.active = {}
        touch:close()
        touch = nil
        dev.touch = nil
        rebuild_fds()
      end
    end
    if dev.devwatch and ready[dev.devwatch] then
      sys.drain_fd(dev.devwatch)
      rescan()
    end
  end

  -- After a crash (ljdfr's crash screen): wait up to ms for a signal or a
  -- new touch on the bar, waiting out the full deadline if non-matching
  -- events (finger release, SIGUSR1, EINTR) arrive early.
  local crash_fds = {}
  local touched = false
  local function on_crash_touch(typ, code, value)
    if (typ == evdev.EV_KEY and code == evdev.BTN_TOUCH and value == 1)
        or (typ == evdev.EV_ABS and code == evdev.ABS_MT_TRACKING_ID and value >= 0) then
      touched = true
    end
  end
  function port.crash_wait(ms)
    local deadline = sys.now() + ms / 1000
    while true do
      crash_fds[1], crash_fds[2] = sigfd, touch and touch.fd or nil
      local rem = math.max(0, math.ceil((deadline - sys.now()) * 1000))
      sys.wait(crash_fds, rem, ready)
      if sigfd and ready[sigfd] then
        local sig = sys.read_signal(sigfd)
        if sig and sig ~= sys.SIGUSR1 then log("signal %d, exiting", sig); return "stop" end
      end
      if touch and ready[touch.fd] then
        touched = false
        if not touch:drain(on_crash_touch) then touch = nil end
        if touched then return "touch" end
      end
      if sys.now() >= deadline then return nil end
    end
  end

  function port.close()
    if sigfd then sys.C.close(sigfd); sigfd = nil end
  end

  return port
end

return M
