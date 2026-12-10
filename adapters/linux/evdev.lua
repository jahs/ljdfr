---@diagnostic disable: undefined-field, inject-field
-- (LuaLS cannot see inside FFI cdata: struct fields declared with ffi.cdef
-- look undefined to it. The struct sizes are asserted at load instead.)
-- evdev reader for the Touch Bar digitizer. No grab, no libinput.
local ffi = require("ffi")
local bit = require("bit")
local sys = require("sys")

ffi.cdef[[
struct input_event {
  int64_t tv_sec, tv_usec;     /* struct timeval, 64-bit */
  uint16_t type, code;
  int32_t value;
};
struct input_absinfo {
  int32_t value, minimum, maximum, fuzz, flat, resolution;
};
struct input_mask {
  uint32_t type, codes_size;
  uint64_t codes_ptr;
};
]]
assert(ffi.sizeof("struct input_event") == 24)
assert(ffi.sizeof("struct input_absinfo") == 24)
assert(ffi.sizeof("struct input_mask") == 16)

local M = {}

M.EV_SYN, M.EV_KEY, M.EV_REL, M.EV_ABS, M.EV_SW = 0, 1, 2, 3, 5
M.KEY_FN, M.SW_LID = 0x1d0, 0
M.BTN_TOUCH = 0x14a
M.ABS_MT_SLOT, M.ABS_MT_POSITION_X, M.ABS_MT_POSITION_Y = 0x2f, 0x35, 0x36
M.ABS_MT_TRACKING_ID, M.ABS_MT_DISTANCE = 0x39, 0x3b

local function EVIOCGNAME(len) return sys.IOR("E", 0x06, len) end
local function EVIOCGBIT(ev, len) return sys.IOR("E", 0x20 + ev, len) end
local function EVIOCGABS(abs) return sys.IOR("E", 0x40 + abs, 24) end
local function EVIOCGMTSLOTS(len) return sys.IOR("E", 0x0a, len) end
local function EVIOCGKEY(len) return sys.IOR("E", 0x18, len) end
local function EVIOCGSW(len) return sys.IOR("E", 0x1b, len) end
local EVIOCSMASK = sys.IOW("E", 0x93, 16)
local EVIOCSCLOCKID = sys.IOW("E", 0xa0, 4)

-- /dev/input/eventN whose device name is `name`.
function M.find(name)
  for _, ev in ipairs(sys.glob("/sys/class/input", "^event%d+$")) do
    if sys.slurp("/sys/class/input/" .. ev .. "/device/name") == name then
      return "/dev/input/" .. ev
    end
  end
end

-- Single shared drain and bitmask buffers: drain(), has(), key_down() and
-- switch_on() are synchronous and non-reentrant, so open readers share one
-- 1536 B event buffer instead of pinning one per fd.
local DRAIN_COUNT = 64
local DRAIN_SIZE = ffi.sizeof("struct input_event")
local DRAIN_BUF = ffi.new("struct input_event[?]", DRAIN_COUNT)
local BIT_CAP = 0x300 / 8
local BIT_BUF = ffi.new("uint8_t[?]", BIT_CAP)

function M.open(path)
  local fd, err = sys.open(path, sys.O_RDONLY + sys.O_NONBLOCK)
  if not fd then return nil, err end
  local dev = setmetatable({ fd = fd, path = path }, { __index = M })
  local slot = dev:absinfo(M.ABS_MT_SLOT)
  dev.nslots = slot and slot.max + 1 or nil
  return dev
end

function M:close() sys.C.close(self.fd) end

function M:name()
  local b = ffi.new("char[256]")
  local ok, err = sys.ioctl(self.fd, EVIOCGNAME(256), b)
  if not ok then return nil, err end
  return ffi.string(b)
end

function M:absinfo(code)
  local a = ffi.new("struct input_absinfo")
  local ok, err = sys.ioctl(self.fd, EVIOCGABS(code), a)
  if not ok then return nil, err end
  return { value = a.value, min = a.minimum, max = a.maximum, res = a.resolution }
end

-- Current value of MT axis `code` in each of `n` slots, 0-based.
function M:mt_slots(code, n)
  local b = ffi.new("int32_t[?]", n + 1)
  b[0] = code
  local ok, err = sys.ioctl(self.fd, EVIOCGMTSLOTS(4 * (n + 1)), b)
  if not ok then return nil, err end
  local out = {}
  for s = 0, n - 1 do out[s] = b[s + 1] end
  return out
end

-- Codes of event type `ev` the device supports (EVIOCGBIT), sorted.
function M:codes(ev, max)
  local nbytes = math.floor(max / 8) + 1
  local b = ffi.new("uint8_t[?]", nbytes)
  local ok, err = sys.ioctl(self.fd, EVIOCGBIT(ev, nbytes), b)
  if not ok then return nil, err end
  local out = {}
  for code = 0, max do
    if bit.band(b[math.floor(code / 8)], bit.lshift(1, code % 8)) ~= 0 then
      out[#out + 1] = code
    end
  end
  return out
end

-- Whether the device supports event type `ev` / code `code` (EVIOCGBIT).
-- Tests the bit directly without materialising a code table or caching caps.
function M:has(ev, code)
  local idx = math.floor(code / 8)
  local nbytes = bit.band(idx + 8, bit.bnot(7))
  local b = nbytes <= BIT_CAP and BIT_BUF or ffi.new("uint8_t[?]", nbytes)
  ffi.fill(b, nbytes, 0)
  if not sys.ioctl(self.fd, EVIOCGBIT(ev, nbytes), b) then return false end
  return bit.band(b[idx], bit.lshift(1, code % 8)) ~= 0
end

-- Current state of a key (EVIOCGKEY) or switch (EVIOCGSW): true if down
-- / on, nil on error.
local function state(self, req, code)
  ffi.fill(BIT_BUF, BIT_CAP, 0)
  if not sys.ioctl(self.fd, req(BIT_CAP), BIT_BUF) then return nil end
  return bit.band(BIT_BUF[math.floor(code / 8)], bit.lshift(1, code % 8)) ~= 0
end
function M:key_down(code) return state(self, EVIOCGKEY, code) end
function M:switch_on(code) return state(self, EVIOCGSW, code) end

-- Event types the device sends (EVIOCGBIT 0), as a set.
function M:types()
  local out = {}
  for _, t in ipairs(self:codes(0, 0x1f) or {}) do out[t] = true end
  return out
end

-- Pass only these events to this reader (EVIOCSMASK): allow[type] =
-- { codes... }; every other type is dropped. The kernel also drops a
-- report left empty, so masked-out input does not wake a poll at all.
---@param allow table<integer, integer[]>
---@return boolean ok, string? err
function M:set_mask(allow)
  local m = ffi.new("struct input_mask")
  -- bitmaps are read in longs: their size must be a multiple of 8 bytes
  -- (bits_from_user returns EINVAL otherwise), so the 32 type bits take 8
  local types = ffi.new("uint8_t[8]")      -- EV_CNT = 32 bits
  local keep = { types }                   -- keep cdata alive past uint64_t pointer casts
  for t, codes in pairs(allow) do
    types[math.floor(t / 8)] = bit.bor(types[math.floor(t / 8)], bit.lshift(1, t % 8))
    local nbytes = 0x300 / 8               -- KEY_CNT bits covers every type (96: a multiple of 8)
    local b = ffi.new("uint8_t[?]", nbytes)
    keep[#keep + 1] = b
    for _, c in ipairs(codes) do b[math.floor(c / 8)] = bit.bor(b[math.floor(c / 8)], bit.lshift(1, c % 8)) end
    m.type, m.codes_size, m.codes_ptr = t, nbytes, ffi.cast("uint64_t", ffi.cast("uintptr_t", b))
    local ok, err = sys.ioctl(self.fd, EVIOCSMASK, m)
    if not ok then return false, err end
  end
  m.type, m.codes_size, m.codes_ptr = 0, 8, ffi.cast("uint64_t", ffi.cast("uintptr_t", types))
  local ok, err = sys.ioctl(self.fd, EVIOCSMASK, m)
  if not keep[1] then return false, "unreachable" end
  return ok, err
end

-- Stamp this reader's events with `clock` (EVIOCSCLOCKID; 1 =
-- CLOCK_MONOTONIC, the clock sys.now reads).
---@return boolean ok, string? err
function M:set_clock(clock)
  return sys.ioctl(self.fd, EVIOCSCLOCKID, ffi.new("int[1]", clock))
end

-- Event and code names for logging raw events.
M.TYPE_NAME = { [0] = "SYN", [1] = "KEY", [3] = "ABS", [4] = "MSC" }
M.CODE_NAME = {
  [0] = { [0] = "REPORT", [2] = "MT_REPORT", [3] = "DROPPED" },
  [1] = { [0x14a] = "BTN_TOUCH", [0x145] = "BTN_TOOL_FINGER",
          [0x14d] = "BTN_TOOL_DOUBLETAP", [0x14e] = "BTN_TOOL_TRIPLETAP",
          [0x14f] = "BTN_TOOL_QUADTAP", [0x148] = "BTN_TOOL_QUINTTAP" },
  [3] = { [0x00] = "X", [0x01] = "Y", [0x2f] = "MT_SLOT",
          [0x30] = "MT_TOUCH_MAJOR", [0x31] = "MT_TOUCH_MINOR",
          [0x32] = "MT_WIDTH_MAJOR", [0x33] = "MT_WIDTH_MINOR",
          [0x34] = "MT_ORIENTATION", [0x35] = "MT_POSITION_X",
          [0x36] = "MT_POSITION_Y", [0x37] = "MT_TOOL_TYPE",
          [0x39] = "MT_TRACKING_ID", [0x3a] = "MT_PRESSURE",
          [0x3b] = "MT_DISTANCE" },
  [4] = { [0x05] = "TIMESTAMP" },
}
function M.code_name(typ, code)
  local t = M.CODE_NAME[typ]
  return (t and t[code]) or ("0x%x"):format(code)
end

-- Drain pending events, calling fn(type, code, value, sec, usec) for each.
-- Returns false on EOF or a read error (device gone).
function M:drain(fn)
  while true do
    -- read() returns long, which FFI boxes as int64 cdata.
    local n = tonumber(sys.C.read(self.fd, DRAIN_BUF, DRAIN_SIZE * DRAIN_COUNT))
    if n < 0 then
      local e = ffi.errno()
      if e == sys.EAGAIN then return true end
      if e ~= sys.EINTR then return false, sys.errstr(e) end
    elseif n == 0 then
      return false, "eof"
    else
      for i = 0, math.floor(n / DRAIN_SIZE) - 1 do  -- evdev reads whole events
        local ev = DRAIN_BUF[i]
        fn(ev.type, ev.code, ev.value, tonumber(ev.tv_sec), tonumber(ev.tv_usec))
      end
    end
  end
end

return M
