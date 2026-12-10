---@diagnostic disable: undefined-field, inject-field
-- (LuaLS cannot see inside FFI cdata: struct fields declared with ffi.cdef
-- look undefined to it. The struct sizes are asserted at load instead.)
-- DRM through ioctl: probe (version, connectors) and a single-buffer
-- scanout (dumb buffer, legacy SETCRTC, DIRTYFB), which is all a
-- display-only USB sink like appletbdrm needs.
local ffi = require("ffi")
local bit = require("bit")
local sys = require("sys")

ffi.cdef[[
struct drm_version {
  int version_major, version_minor, version_patchlevel;
  size_t name_len;  char *name;
  size_t date_len;  char *date;
  size_t desc_len;  char *desc;
};
struct drm_mode_card_res {
  uint64_t fb_id_ptr, crtc_id_ptr, connector_id_ptr, encoder_id_ptr;
  uint32_t count_fbs, count_crtcs, count_connectors, count_encoders;
  uint32_t min_width, max_width, min_height, max_height;
};
struct drm_mode_modeinfo {
  uint32_t clock;
  uint16_t hdisplay, hsync_start, hsync_end, htotal, hskew;
  uint16_t vdisplay, vsync_start, vsync_end, vtotal, vscan;
  uint32_t vrefresh, flags, type;
  char name[32];
};
struct drm_mode_get_connector {
  uint64_t encoders_ptr, modes_ptr, props_ptr, prop_values_ptr;
  uint32_t count_modes, count_props, count_encoders;
  uint32_t encoder_id, connector_id, connector_type, connector_type_id;
  uint32_t connection, mm_width, mm_height, subpixel, pad;
};
struct drm_mode_get_encoder {
  uint32_t encoder_id, encoder_type, crtc_id, possible_crtcs, possible_clones;
};
struct drm_mode_crtc {
  uint64_t set_connectors_ptr;
  uint32_t count_connectors, crtc_id, fb_id, x, y, gamma_size, mode_valid;
  struct drm_mode_modeinfo mode;
};
struct drm_mode_create_dumb {
  uint32_t height, width, bpp, flags, handle, pitch;
  uint64_t size;
};
struct drm_mode_map_dumb { uint32_t handle, pad; uint64_t offset; };
struct drm_mode_fb_cmd {
  uint32_t fb_id, width, height, pitch, bpp, depth, handle;
};
struct drm_mode_fb_dirty_cmd {
  uint32_t fb_id, flags, color, num_clips;
  uint64_t clips_ptr;
};
struct drm_clip_rect { uint16_t x1, y1, x2, y2; };
]]

-- Sizes from the uapi headers; a mismatch means a wrong cdef, not a
-- wrong kernel.
local SIZES = {
  drm_version = 64, drm_mode_card_res = 64, drm_mode_modeinfo = 68,
  drm_mode_get_connector = 80, drm_mode_get_encoder = 20, drm_mode_crtc = 104,
  drm_mode_create_dumb = 32, drm_mode_map_dumb = 16, drm_mode_fb_cmd = 28,
  drm_mode_fb_dirty_cmd = 24, drm_clip_rect = 8,
}
for name, size in pairs(SIZES) do
  assert(ffi.sizeof("struct " .. name) == size, name)
end

local IOCTL = {
  VERSION = sys.IOWR("d", 0x00, 64),
  SET_MASTER = sys.IO("d", 0x1e),
  DROP_MASTER = sys.IO("d", 0x1f),
  GETRESOURCES = sys.IOWR("d", 0xA0, 64),
  SETCRTC = sys.IOWR("d", 0xA2, 104),
  GETENCODER = sys.IOWR("d", 0xA6, 20),
  GETCONNECTOR = sys.IOWR("d", 0xA7, 80),
  ADDFB = sys.IOWR("d", 0xAE, 28),
  RMFB = sys.IOWR("d", 0xAF, 4),
  DIRTYFB = sys.IOWR("d", 0xB1, 24),
  CREATE_DUMB = sys.IOWR("d", 0xB2, 32),
  MAP_DUMB = sys.IOWR("d", 0xB3, 16),
  DESTROY_DUMB = sys.IOWR("d", 0xB4, 4),
}

local CONNECTION = { "connected", "disconnected", "unknown" }
local CONNECTOR_TYPE = {
  [0] = "Unknown", "VGA", "DVI-I", "DVI-D", "DVI-A", "Composite", "SVIDEO",
  "LVDS", "Component", "DIN", "DP", "HDMI-A", "HDMI-B", "TV", "eDP",
  "Virtual", "DSI", "DPI", "Writeback", "SPI", "USB",
}

local M = {}

local function ptr(p) return ffi.cast("uint64_t", ffi.cast("uintptr_t", p)) end

local function ids(arr, n)
  local out = {}
  for i = 0, n - 1 do out[#out + 1] = arr[i] end
  return out
end

-- The card whose driver is `driver`, e.g. "appletbdrm" -> "/dev/dri/card2".
function M.find_card(driver)
  for _, name in ipairs(sys.glob("/sys/class/drm", "^card%d+$")) do
    if sys.readlink_base("/sys/class/drm/" .. name .. "/device/driver") == driver then
      return "/dev/dri/" .. name
    end
  end
end

function M.open(path)
  local fd, err = sys.open(path, sys.O_RDWR)
  if not fd then return nil, err end
  return setmetatable({ fd = fd, path = path }, { __index = M })
end

function M:close()
  if self.scan then self:release() end
  sys.C.close(self.fd)
end

function M:version()
  local v = ffi.new("struct drm_version")
  local ok, err = sys.ioctl(self.fd, IOCTL.VERSION, v)  -- lengths first
  if not ok then return nil, err end
  local nlen, dlen, desc_len = v.name_len, v.date_len, v.desc_len
  local name = ffi.new("char[?]", nlen + 1)
  local date = ffi.new("char[?]", dlen + 1)
  local desc = ffi.new("char[?]", desc_len + 1)
  v.name, v.date, v.desc = name, date, desc
  ok, err = sys.ioctl(self.fd, IOCTL.VERSION, v)
  if not ok then return nil, err end
  return {
    name = ffi.string(name, math.min(tonumber(v.name_len), tonumber(nlen))),
    date = ffi.string(date, math.min(tonumber(v.date_len), tonumber(dlen))),
    desc = ffi.string(desc, math.min(tonumber(v.desc_len), tonumber(desc_len))),
    major = v.version_major, minor = v.version_minor,
    patch = v.version_patchlevel,
  }
end

-- { connectors = {...}, crtcs = {...}, encoders = {...} }. Two calls:
-- counts, then arrays.
function M:resources()
  local r = ffi.new("struct drm_mode_card_res")
  local ok, err = sys.ioctl(self.fd, IOCTL.GETRESOURCES, r)
  if not ok then return nil, err end
  local nc, nt, ne = r.count_connectors, r.count_crtcs, r.count_encoders
  local con = ffi.new("uint32_t[?]", math.max(nc, 1))
  local crtc = ffi.new("uint32_t[?]", math.max(nt, 1))
  local enc = ffi.new("uint32_t[?]", math.max(ne, 1))
  ffi.fill(r, SIZES.drm_mode_card_res)
  r.count_connectors, r.connector_id_ptr = nc, ptr(con)
  r.count_crtcs, r.crtc_id_ptr = nt, ptr(crtc)
  r.count_encoders, r.encoder_id_ptr = ne, ptr(enc)
  ok, err = sys.ioctl(self.fd, IOCTL.GETRESOURCES, r)
  if not ok then return nil, err end
  return {
    connectors = ids(con, math.min(nc, r.count_connectors)),
    crtcs = ids(crtc, math.min(nt, r.count_crtcs)),
    encoders = ids(enc, math.min(ne, r.count_encoders)),
  }
end

-- Connector state and modes. As non-master this is a read-only probe:
-- the kernel reports what it has and does not re-probe the sink.
-- `raw_modes` keeps the kernel's modeinfo structs for SETCRTC.
function M:connector(id)
  local c = ffi.new("struct drm_mode_get_connector")
  c.connector_id = id
  local ok, err = sys.ioctl(self.fd, IOCTL.GETCONNECTOR, c)
  if not ok then return nil, err end
  local n, ne = c.count_modes, c.count_encoders
  local modes = ffi.new("struct drm_mode_modeinfo[?]", math.max(n, 1))
  local encs = ffi.new("uint32_t[?]", math.max(ne, 1))
  local count_props = c.count_props
  ffi.fill(c, SIZES.drm_mode_get_connector)
  c.connector_id = id
  c.count_modes, c.modes_ptr = n, ptr(modes)
  c.count_encoders, c.encoders_ptr = ne, ptr(encs)
  ok, err = sys.ioctl(self.fd, IOCTL.GETCONNECTOR, c)
  if not ok then return nil, err end
  local out = {
    id = id,
    name = (CONNECTOR_TYPE[c.connector_type] or "?") .. "-" .. c.connector_type_id,
    connection = CONNECTION[c.connection] or tostring(c.connection),
    mm = { c.mm_width, c.mm_height }, props = count_props,
    encoder_id = c.encoder_id,
    encoders = ids(encs, math.min(ne, c.count_encoders)),
    modes = {}, raw_modes = modes,
  }
  for i = 0, math.min(n, c.count_modes) - 1 do
    local m = modes[i]
    local mlen = 0
    while mlen < 32 and m.name[mlen] ~= 0 do mlen = mlen + 1 end
    out.modes[#out.modes + 1] = {
      w = m.hdisplay, h = m.vdisplay, refresh = m.vrefresh,
      clock = m.clock, name = ffi.string(m.name, mlen),
    }
  end
  return out
end

function M:encoder(id)
  local e = ffi.new("struct drm_mode_get_encoder")
  e.encoder_id = id
  local ok, err = sys.ioctl(self.fd, IOCTL.GETENCODER, e)
  if not ok then return nil, err end
  return { id = id, crtc_id = e.crtc_id, possible_crtcs = e.possible_crtcs }
end

-- A CRTC for connector `c`: the one its encoder drives now, else the
-- first one any of its encoders can drive.
function M:pick_crtc(c, res)
  local cur = c.encoder_id ~= 0 and self:encoder(c.encoder_id)
  if cur and cur.crtc_id ~= 0 then return cur.crtc_id end
  for _, eid in ipairs(c.encoders) do
    local e = self:encoder(eid)
    if e then
      for i, crtc in ipairs(res.crtcs) do
        if bit.band(e.possible_crtcs, bit.lshift(1, i - 1)) ~= 0 then return crtc end
      end
    end
  end
end

-- Become master and show one XRGB8888 dumb buffer on connector `c`
-- (first mode). Returns the scanout: `map` (bytes), `pitch`, `cols` x
-- `rows` pixels, and the mode size `w` x `h`. cols is the mode width
-- rounded up to 64, as tiny-dfr does for the 60 px appletbdrm mode.
function M:scanout(c, res)
  local ok, err = sys.ioctl(self.fd, IOCTL.SET_MASTER, nil)
  if not ok then
    return nil, "SET_MASTER: " .. err .. " (does something else hold the card?)"
  end
  local mode = c.raw_modes[0]
  local crtc = self:pick_crtc(c, res)
  if not crtc then sys.ioctl(self.fd, IOCTL.DROP_MASTER, nil); return nil, "no CRTC for " .. c.name end

  local cols = bit.band(mode.hdisplay + 63, bit.bnot(63))
  local rows = mode.vdisplay
  local d = ffi.new("struct drm_mode_create_dumb")
  d.width, d.height, d.bpp = cols, rows, 32
  ok, err = sys.ioctl(self.fd, IOCTL.CREATE_DUMB, d)
  if not ok then sys.ioctl(self.fd, IOCTL.DROP_MASTER, nil); return nil, "CREATE_DUMB: " .. err end
  local s = { handle = d.handle, pitch = d.pitch, size = tonumber(d.size),
              cols = cols, rows = rows, crtc = crtc, connector = c.id,
              w = mode.hdisplay, h = mode.vdisplay }
  self.scan = s

  local f = ffi.new("struct drm_mode_fb_cmd")
  f.width, f.height, f.pitch, f.bpp, f.depth, f.handle = cols, rows, d.pitch, 32, 24, d.handle
  ok, err = sys.ioctl(self.fd, IOCTL.ADDFB, f)
  if not ok then self:release(); return nil, "ADDFB: " .. err end
  s.fb = f.fb_id

  local m = ffi.new("struct drm_mode_map_dumb")
  m.handle = d.handle
  ok, err = sys.ioctl(self.fd, IOCTL.MAP_DUMB, m)
  if not ok then self:release(); return nil, "MAP_DUMB: " .. err end
  local p = sys.C.mmap(nil, s.size, sys.PROT_READ + sys.PROT_WRITE, sys.MAP_SHARED,
    self.fd, m.offset)
  if p == sys.MAP_FAILED then self:release(); return nil, "mmap: " .. sys.errstr() end
  s.map = ffi.cast("uint8_t *", p)
  ffi.fill(s.map, s.size)

  local cr = ffi.new("struct drm_mode_crtc")
  local conns = ffi.new("uint32_t[1]", c.id)
  s.conns = conns   -- keep alive across SETCRTC (set_connectors_ptr is uint64_t)
  cr.set_connectors_ptr, cr.count_connectors = ptr(conns), 1
  cr.crtc_id, cr.fb_id, cr.mode_valid, cr.mode = crtc, s.fb, 1, mode
  ok, err = sys.ioctl(self.fd, IOCTL.SETCRTC, cr)
  s.conns = nil
  if not ok then self:release(); return nil, "SETCRTC: " .. err end
  return s
end

-- The most clips one DIRTYFB takes (DRM_MODE_FB_DIRTY_MAX_CLIPS; more is
-- EINVAL).
M.MAX_CLIPS = 256

-- Push clips[0..n-1] (a struct drm_clip_rect array the caller keeps, in
-- buffer pixels, end-exclusive) to the sink in one DIRTYFB. The command
-- is made once and points at the caller's array, so a call allocates
-- nothing.
---@param clips ffi.cdata*
---@param n integer
function M:dirty(clips, n)
  local cmd = self.dirty_cmd
  if not cmd then
    cmd = ffi.new("struct drm_mode_fb_dirty_cmd")
    self.dirty_cmd = cmd
  end
  if self.dirty_clips ~= clips then
    self.dirty_clips, cmd.clips_ptr = clips, ptr(clips)
  end
  cmd.fb_id, cmd.num_clips = self.scan.fb, n
  return sys.ioctl(self.fd, IOCTL.DIRTYFB, cmd)
end

-- Undo scanout. Removing the framebuffer turns the CRTC off.
function M:release()
  local s = self.scan
  if not s then return end
  self.scan = nil
  if s.map then sys.C.munmap(s.map, s.size) end
  if s.fb then sys.ioctl(self.fd, IOCTL.RMFB, ffi.new("uint32_t[1]", s.fb)) end
  sys.ioctl(self.fd, IOCTL.DESTROY_DUMB, ffi.new("uint32_t[1]", s.handle))
  sys.ioctl(self.fd, IOCTL.DROP_MASTER, nil)
end

return M
