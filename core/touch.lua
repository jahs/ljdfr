-- Multitouch state from evdev triples, as contacts: down, move, up.
-- Pure Lua (common subset of Lua 5.1 / LuaJIT and Lua 5.5): the host
-- reads the device and feeds (type, code, value) here.
--
-- What the Touch Bar digitizer sends (captures/raw-20261113-225055.log):
--   - MT_POSITION_X 0..32767 along the strip, at ~60 Hz while touched.
--   - No Y in practice: MT_POSITION_Y and Y are advertised (0..127) but
--     never sent, so a contact is a point on a line.
--   - MT_DISTANCE 0/1 flips during a contact: 1 at the edges of a touch
--     (light contact as the finger lands and lifts), 0 when pressed. A
--     contact is still the tracking id, as in tiny-dfr (libinput down /
--     up); distance is only reported.
--   - Each new contact takes a new slot (0..10), and the kernel sends a
--     slot's values only when they change, so state persists per slot.
--   - BTN_TOUCH / BTN_TOOL_* mirror the contacts and are ignored.

local EV_SYN, EV_ABS = 0, 3
local SYN_REPORT, SYN_DROPPED = 0, 3
local SLOT, TID, MX, MY, DIST = 0x2f, 0x39, 0x35, 0x36, 0x3b

---A contact as handed to the handlers, in raw device units. Reused per
---slot: handlers must not retain it across calls.
---@class ljdfr.Contact
---@field id integer
---@field x integer
---@field y integer
---@field dist integer

---@class ljdfr.TouchHandlers
---@field down? fun(slot: integer, c: ljdfr.Contact)
---@field move? fun(slot: integer, c: ljdfr.Contact)
---@field up? fun(slot: integer, c: ljdfr.Contact)

---@class ljdfr.TouchSnapshot
---@field slot? integer
---@field slots? table<integer, { id?: integer, x?: integer, y?: integer, dist?: integer }>

---@class ljdfr.Touch
---@field h ljdfr.TouchHandlers
---@field slot integer
---@field slots table<integer, ljdfr.Contact>
---@field active table<integer, ljdfr.Contact>
---@field pool table<integer, ljdfr.Contact>
---@field changed table<integer, boolean>
---@field dropped boolean
local M = {}
M.__index = M

-- handlers: down(slot, c), move(slot, c), up(slot, c), each optional;
-- c is { id, x, y, dist } in raw device units (reused per slot). `snapshot`
-- is the kernel's current state ({ slot = n, slots = { [s] = { id, x, y, dist } } }),
-- or nil to start empty.
---@param handlers ljdfr.TouchHandlers
---@param snapshot? ljdfr.TouchSnapshot
---@return ljdfr.Touch
function M.new(handlers, snapshot)
  local self = setmetatable({
    h = handlers or {},
    slot = 0, slots = {},       -- slot -> { id, x, y, dist }
    active = {},                -- slot -> contact table while down
    pool = {},                  -- slot -> reusable contact table (zero alloc on down)
    changed = {}, dropped = false,
  }, M)
  if snapshot then self:resync(snapshot) end
  return self
end

local function state(self, s)
  local st = self.slots[s]
  if not st then st = { id = -1, x = 0, y = 0, dist = 0 }; self.slots[s] = st end
  return st
end

local function contact(self, s)
  local c = self.pool[s]
  if not c then c = { id = -1, x = 0, y = 0, dist = 0 }; self.pool[s] = c end
  return c
end

-- Replace the slot state with a snapshot read from the kernel (start-up,
-- after SYN_DROPPED) and report what changed. Slots omitted from the
-- snapshot are lifted (id = -1).
---@param snapshot ljdfr.TouchSnapshot
function M:resync(snapshot)
  self.slot = snapshot.slot or 0
  for _, st in pairs(self.slots) do st.id = -1 end
  for s, v in pairs(snapshot.slots or {}) do
    local st = state(self, s)
    st.id, st.x, st.y, st.dist = v.id or -1, v.x or 0, v.y or 0, v.dist or 0
  end
  self.dropped = false
  self:commit(true)
end

-- Turn slot state into down / move / up calls. Called on SYN_REPORT.
---@param all boolean
function M:commit(all)
  local h = self.h
  for s, st in pairs(self.slots) do
    if all or self.changed[s] then
      local c = self.active[s] ---@type ljdfr.Contact?
      if st.id >= 0 then
        if c and c.id ~= st.id then          -- new id in the same frame
          self.active[s] = nil
          if h.up then h.up(s, c) end
          c = nil
        end
        if not c then
          c = contact(self, s)
          c.id, c.x, c.y, c.dist = st.id, st.x, st.y, st.dist
          self.active[s] = c
          if h.down then h.down(s, c) end
        elseif c.x ~= st.x or c.dist ~= st.dist or c.y ~= st.y then
          c.x, c.y, c.dist = st.x, st.y, st.dist
          if h.move then h.move(s, c) end
        end
      elseif c then
        self.active[s] = nil
        if h.up then h.up(s, c) end
      end
    end
  end
  -- Clear in place: a fresh table per SYN_REPORT (~60 Hz) is garbage.
  local changed = self.changed
  for s in pairs(changed) do changed[s] = nil end
end

-- Feed one event. Returns "resync" after a SYN_DROPPED frame ends: the
-- caller must read the kernel state and call resync().
---@param typ integer
---@param code integer
---@param value integer
---@return "resync"?
function M:feed(typ, code, value)
  if typ == EV_SYN then
    if code == SYN_DROPPED then
      self.dropped = true
    elseif code == SYN_REPORT then
      if self.dropped then return "resync" end
      self:commit(false)
    end
    return
  end
  if self.dropped or typ ~= EV_ABS then return end
  if code == SLOT then self.slot = value; return end
  local st = state(self, self.slot)
  if code == TID then st.id = value
  elseif code == MX then st.x = value
  elseif code == MY then st.y = value
  elseif code == DIST then st.dist = value
  else return end
  self.changed[self.slot] = true
end

-- Number of contacts down.
---@return integer
function M:count()
  local n = 0
  for _ in pairs(self.active) do n = n + 1 end
  return n
end

return M
