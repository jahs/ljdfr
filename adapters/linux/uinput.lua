---@diagnostic disable: undefined-field, inject-field
-- (LuaLS cannot see inside FFI cdata: struct fields declared with ffi.cdef
-- look undefined to it. The struct sizes are asserted at load instead.)
-- Virtual keyboard through /dev/uinput.
local ffi = require("ffi")
local sys = require("sys")
require("evdev")  -- struct input_event

ffi.cdef[[
struct uinput_setup {
  uint16_t bustype, vendor, product, version;  /* struct input_id */
  char name[80];
  uint32_t ff_effects_max;
};
]]
assert(ffi.sizeof("struct uinput_setup") == 92)

local UI_DEV_CREATE = sys.IO("U", 1)
local UI_DEV_DESTROY = sys.IO("U", 2)
local UI_DEV_SETUP = sys.IOW("U", 3, 92)
local UI_SET_EVBIT = sys.IOW("U", 100, 4)
local UI_SET_KEYBIT = sys.IOW("U", 101, 4)

local EV_SYN, EV_KEY = 0, 1

local M = {}
M.__index = M

-- Create the device, able to send exactly `codes` (a list of numbers;
-- the host passes core/keycodes.lua). fd: /dev/uinput already open (passed
-- by the service manager), else it is opened here. On failure the fd is
-- closed either way.
function M.new(name, codes_list, fd)
  local err
  if not fd then
    fd, err = sys.open("/dev/uinput", sys.O_RDWR + sys.O_NONBLOCK)
    if not fd then return nil, err end
  end
  local function arg(v) return ffi.cast("long", v) end
  local ok
  ok, err = sys.ioctl(fd, UI_SET_EVBIT, arg(EV_KEY))
  if not ok then sys.C.close(fd); return nil, "UI_SET_EVBIT: " .. err end
  for _, c in ipairs(codes_list) do
    ok, err = sys.ioctl(fd, UI_SET_KEYBIT, arg(c))
    if not ok then sys.C.close(fd); return nil, "UI_SET_KEYBIT: " .. err end
  end
  local s = ffi.new("struct uinput_setup")
  -- BUS_VIRTUAL (0x06), vendor/product 0: synthetic keyboard with no fake
  -- hardware ID that could match hwdb/libinput rules or another project's PID.
  s.bustype, s.vendor, s.product, s.version = 0x06, 0x0000, 0x0000, 1
  ffi.copy(s.name, name, math.min(#name, 79))
  ok, err = sys.ioctl(fd, UI_DEV_SETUP, s)
  if not ok then sys.C.close(fd); return nil, "UI_DEV_SETUP: " .. err end
  ok, err = sys.ioctl(fd, UI_DEV_CREATE, nil)
  if not ok then sys.C.close(fd); return nil, "UI_DEV_CREATE: " .. err end
  return setmetatable({ fd = fd, ev = ffi.new("struct input_event[9]") }, M)
end

local EV_SIZE = ffi.sizeof("struct input_event")

local function write_all(fd, buf, size)
  while true do
    local n = tonumber(sys.C.write(fd, buf, size))
    if n == size then return true end
    if n >= 0 then return false, ("short write: %d of %d bytes"):format(n, size) end
    local e = ffi.errno()
    if e ~= sys.EINTR then return false, sys.errstr(e) end
  end
end

-- Press (1) or release (0) a list of keys in order, then one SYN.
-- Chords longer than 8 keys are sent in chunks of 8 with a single final SYN.
function M:keys(codes, value)
  local total = #codes
  if total == 0 then return true end
  local pos = 1
  while pos <= total do
    local chunk = math.min(8, total - pos + 1)
    local last = (pos + chunk - 1) == total
    local count = last and (chunk + 1) or chunk
    ffi.fill(self.ev, count * EV_SIZE)
    for i = 0, chunk - 1 do
      self.ev[i].type, self.ev[i].code, self.ev[i].value = EV_KEY, codes[pos + i], value
    end
    if last then self.ev[chunk].type = EV_SYN end
    local ok, err = write_all(self.fd, self.ev, count * EV_SIZE)
    if not ok then return false, err end
    pos = pos + chunk
  end
  return true
end

function M:close()
  sys.ioctl(self.fd, UI_DEV_DESTROY, nil)
  sys.C.close(self.fd)
end

return M
