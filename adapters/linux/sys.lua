---@diagnostic disable: undefined-field, inject-field
-- (LuaLS cannot see inside FFI cdata: struct fields declared with ffi.cdef
-- look undefined to it. The struct sizes are asserted at load instead.)
-- libc through LuaJIT FFI: just the calls the daemon needs.
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
int open(const char *path, int flags, ...);
int close(int fd);
int ioctl(int fd, unsigned long req, ...);
long read(int fd, void *buf, size_t n);
int poll(struct pollfd *fds, unsigned long nfds, int timeout);
char *strerror(int errnum);
void *malloc(size_t n);
void free(void *p);
long readlink(const char *path, char *buf, size_t n);
long write(int fd, const void *buf, size_t n);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, int64_t off);
int munmap(void *addr, size_t len);
int64_t lseek(int fd, int64_t off, int whence);
int mkdir(const char *path, uint32_t mode);
char *realpath(const char *path, char *resolved);
unsigned getuid(void);
int getpid(void);
int malloc_trim(size_t pad);
int fcntl(int fd, int cmd, ...);
int unsetenv(const char *name);
int kill(int pid, int sig);

extern char **environ;
int posix_spawnp(int *pid, const char *file, const void *file_actions, const void *attrp,
  char *const argv[], char *const envp[]);
int waitpid(int pid, int *status, int options);

typedef struct { unsigned long val[16]; } sigset_t;
int sigemptyset(sigset_t *set);
int sigaddset(sigset_t *set, int sig);
int sigprocmask(int how, const sigset_t *set, sigset_t *old);
int signalfd(int fd, const sigset_t *mask, int flags);
struct signalfd_siginfo { uint32_t ssi_signo; uint8_t pad[124]; };

struct timespec { int64_t tv_sec; long tv_nsec; };
int clock_gettime(int clk, struct timespec *ts);

typedef struct DIR DIR;
struct dirent {                 /* glibc, 64-bit */
  uint64_t d_ino; int64_t d_off;
  unsigned short d_reclen; unsigned char d_type; char d_name[256];
};
DIR *opendir(const char *name);
struct dirent *readdir(DIR *d);
int closedir(DIR *d);

struct pollfd { int fd; short events; short revents; };

int inotify_init1(int flags);
int inotify_add_watch(int fd, const char *path, uint32_t mask);
]]

if ffi.arch == "x64" then
  ffi.cdef[[
  struct stat {                    /* glibc, x86_64 */
    uint64_t st_dev, st_ino, st_nlink;
    uint32_t st_mode, st_uid, st_gid; int pad0;
    uint64_t st_rdev; int64_t st_size, st_blksize, st_blocks;
    struct { int64_t tv_sec; long tv_nsec; } st_atim, st_mtim, st_ctim;
    int64_t reserved[3];
  };
  int stat(const char *path, struct stat *st);
  ]]
  assert(ffi.sizeof("struct stat") == 144)
elseif ffi.arch == "arm64" then
  ffi.cdef[[
  struct stat {                    /* glibc, asm-generic aarch64 */
    uint64_t st_dev, st_ino;
    uint32_t st_mode, st_nlink, st_uid, st_gid;
    uint64_t st_rdev, pad1;
    int64_t st_size;
    int32_t st_blksize, pad2;
    int64_t st_blocks;
    struct { int64_t tv_sec; long tv_nsec; } st_atim, st_mtim, st_ctim;
    int32_t unused[2];
  };
  int stat(const char *path, struct stat *st);
  ]]
  assert(ffi.sizeof("struct stat") == 128)
else
  error("sys.lua: unsupported arch for struct stat: " .. tostring(ffi.arch))
end

local C = ffi.C
local M = { C = C }

M.O_RDONLY, M.O_WRONLY, M.O_RDWR = 0, 1, 2
M.O_NONBLOCK, M.O_CLOEXEC = 0x800, 0x80000
M.POLLIN = 0x1
M.ENOENT, M.EINTR, M.EAGAIN, M.ENODEV = 2, 4, 11, 19
M.PROT_READ, M.PROT_WRITE, M.MAP_SHARED = 1, 2, 1
M.MAP_FAILED = ffi.cast("void *", -1)
M.SIGINT, M.SIGUSR1, M.SIGTERM, M.SIG_BLOCK = 2, 10, 15, 0

-- asm-generic ioctl encoding (x86_64, arm64). Plain arithmetic, not
-- bit.*: the request is unsigned long and 3 << 30 overflows int32.
local function ioc(dir, typ, nr, size)
  return dir * 2^30 + size * 2^16 + typ:byte() * 2^8 + nr
end
function M.IO(t, nr)          return ioc(0, t, nr, 0) end
function M.IOR(t, nr, size)   return ioc(2, t, nr, size) end
function M.IOW(t, nr, size)   return ioc(1, t, nr, size) end
function M.IOWR(t, nr, size)  return ioc(3, t, nr, size) end

function M.errstr(e) return ffi.string(C.strerror(e or ffi.errno())) end

function M.open(path, flags)
  local fd = C.open(path, flags + M.O_CLOEXEC)
  if fd < 0 then return nil, path .. ": " .. M.errstr() end
  return fd
end

-- ioctl that retries EINTR and returns ok, err. Success is any
-- non-negative result: some ioctls (EVIOCGNAME) return a length.
function M.ioctl(fd, req, arg)
  while true do
    if C.ioctl(fd, req, arg) >= 0 then return true end
    local e = ffi.errno()
    if e ~= M.EINTR then return false, M.errstr(e) end
  end
end

-- First line of a sysfs file, or nil.
function M.slurp(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*l")
  f:close()
  return s
end

-- Sorted entries of a directory matching a Lua pattern.
function M.glob(dir, pat)
  local out = {}
  local d = C.opendir(dir)
  if d == nil then return out end
  while true do
    local e = C.readdir(d)
    if e == nil then break end
    local name = ffi.string(e.d_name)
    if name:match(pat) then out[#out + 1] = name end
  end
  C.closedir(d)
  table.sort(out)
  return out
end

-- A symlink's target, and its last component (driver names in sysfs).
local linkbuf = ffi.new("char[4096]")
function M.readlink(path)
  local n = tonumber(C.readlink(path, linkbuf, 4096))
  if n < 0 then return nil end
  return ffi.string(linkbuf, n)
end
function M.readlink_base(path)
  local s = M.readlink(path)
  return s and s:match("[^/]+$")
end

-- A signalfd for `signals`, which are blocked so they arrive only here.
-- Lets the poll loop shut down cleanly on SIGINT/SIGTERM.
function M.signalfd(signals)
  local set = ffi.new("sigset_t")
  C.sigemptyset(set)
  for _, s in ipairs(signals) do C.sigaddset(set, s) end
  if C.sigprocmask(M.SIG_BLOCK, set, nil) ~= 0 then return nil, M.errstr() end
  local fd = C.signalfd(-1, set, M.O_NONBLOCK + M.O_CLOEXEC)
  if fd < 0 then return nil, M.errstr() end
  return fd
end

-- Monotonic clock in seconds.
local ts = ffi.new("struct timespec")
function M.now()
  C.clock_gettime(1, ts)  -- CLOCK_MONOTONIC
  return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
end

-- Wait for input on `fds` (a list of fds) for up to timeout_ms (-1 =
-- forever). Fills and returns `ready` (a set: ready[fd] = true), which
-- the caller can reuse; it is cleared first. EINTR returns it empty.
local pollcap = 16
local pollbuf = ffi.new("struct pollfd[?]", pollcap)
function M.wait(fds, timeout_ms, ready)
  local n = #fds
  if n > pollcap then pollbuf, pollcap = ffi.new("struct pollfd[?]", n), n end
  for i = 1, n do
    pollbuf[i - 1].fd, pollbuf[i - 1].events, pollbuf[i - 1].revents = fds[i], M.POLLIN, 0
  end
  ready = ready or {}
  for fd in pairs(ready) do ready[fd] = nil end
  local r = C.poll(pollbuf, n, timeout_ms)
  if r < 0 then
    if ffi.errno() == M.EINTR then return ready end
    error("poll: " .. M.errstr())
  end
  for i = 1, n do
    if pollbuf[i - 1].revents ~= 0 then ready[fds[i]] = true end
  end
  return ready
end

-- An inotify fd watching `dir` for new entries (IN_CREATE). Used to
-- notice input devices that appear after start (resume, replug).
function M.watch_dir(dir)
  local fd = C.inotify_init1(M.O_NONBLOCK + M.O_CLOEXEC)
  if fd < 0 then return nil, "inotify: " .. M.errstr() end
  if C.inotify_add_watch(fd, dir, 0x100) < 0 then  -- IN_CREATE
    local err = M.errstr()
    C.close(fd)
    return nil, dir .. ": " .. err
  end
  return fd
end

-- Read and discard everything pending on a non-blocking fd.
local drainbuf = ffi.new("uint8_t[4096]")
function M.drain_fd(fd)
  while tonumber(C.read(fd, drainbuf, 4096)) > 0 do end
end

-- Read one signal from a signalfd; returns its number, or nil if none/error.
local siginfo = ffi.new("struct signalfd_siginfo")
function M.read_signal(fd)
  local want = ffi.sizeof(siginfo)
  while true do
    local n = tonumber(C.read(fd, siginfo, want))
    if n == want then return siginfo.ssi_signo end
    if n < 0 and ffi.errno() == M.EINTR then -- retry
    else return nil end
  end
end

-- Write a string to an open sysfs attribute: from offset 0, in one
-- write(), retrying EINTR. Returns true, or nil, message, errno.
function M.write_fd(fd, s)
  if C.lseek(fd, 0, 0) < 0 then  -- SEEK_SET
    local e = ffi.errno()
    return nil, "lseek: " .. M.errstr(e), e
  end
  local n
  while true do
    n = tonumber(C.write(fd, s, #s))
    if n >= 0 or ffi.errno() ~= M.EINTR then break end
  end
  if n ~= #s then
    local e = n < 0 and ffi.errno() or 0
    return nil, n < 0 and M.errstr(e) or ("short write: %d of %d bytes"):format(n, #s), e
  end
  return true
end

-- Spawn a child directly via posix_spawnp (no shell) and wait for it.
-- Returns exit code (0 on normal success), or nil, error message.
---@param argv string[]
---@return integer? code, string? err
function M.spawn(argv)
  local n = #argv
  if n < 1 then return nil, "spawn: empty argv" end
  local cargv = ffi.new("char *[?]", n + 1)
  local keep = {}
  for i = 1, n do
    local s = tostring(argv[i])
    local buf = ffi.new("char[?]", #s + 1)
    ffi.copy(buf, s, #s)
    keep[i] = buf
    cargv[i - 1] = buf
  end
  cargv[n] = nil
  local pid = ffi.new("int[1]")
  local rc = C.posix_spawnp(pid, argv[1], nil, nil, cargv, C.environ)
  if rc ~= 0 then return nil, "posix_spawnp: " .. M.errstr(rc) end
  local status = ffi.new("int[1]")
  while true do
    local w = C.waitpid(pid[0], status, 0)
    if w == pid[0] then break end
    if ffi.errno() ~= M.EINTR then return nil, "waitpid: " .. M.errstr() end
  end
  -- Keep `keep` and `cargv` alive past posix_spawnp.
  if not keep[1] then return nil, "unreachable" end
  local st = status[0]
  if bit.band(st, 0x7f) == 0 then
    return bit.band(bit.rshift(st, 8), 0xff)
  end
  return nil, ("killed by signal %d"):format(bit.band(st, 0x7f))
end

-- File descriptors passed by the service manager (sd_listen_fds(3):
-- OpenFile=, sockets), as { name = fd }. Taken only if LISTEN_PID is
-- this process. Each is made close-on-exec, so children (the PNG decoder)
-- do not inherit it, and the three variables are removed from the
-- environment either way. An fd without a name is "fd<N>".
local LISTEN_FDS_START = 3
function M.listen_fds()
  local pid, count, names = os.getenv("LISTEN_PID"), os.getenv("LISTEN_FDS"), os.getenv("LISTEN_FDNAMES")
  for _, v in ipairs({ "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES" }) do C.unsetenv(v) end
  local fds = {}
  local n = tonumber(count)
  if tonumber(pid) ~= C.getpid() or not n then return fds end
  local list = {}
  for name in ((names or "") .. ":"):gmatch("([^:]*):") do list[#list + 1] = name end
  for i = 1, n do
    local fd = LISTEN_FDS_START + i - 1
    C.fcntl(fd, 2, ffi.cast("int", 1))  -- F_SETFD, FD_CLOEXEC
    local name = list[i]
    fds[(name and name ~= "") and name or ("fd" .. fd)] = fd
  end
  return fds
end

-- Ask this process to stop, through the same signalfd path as SIGTERM
-- from outside: a clean shutdown, after which a service restarts it.
function M.terminate_self() C.kill(C.getpid(), M.SIGTERM) end

-- Map a whole file read-only. Returns pointer, size.
function M.map_file(path)
  local fd, err = M.open(path, M.O_RDONLY)
  if not fd then return nil, err end
  local size = tonumber(C.lseek(fd, 0, 2))  -- SEEK_END
  if size <= 0 then C.close(fd); return nil, path .. ": empty or unseekable" end
  local p = C.mmap(nil, size, M.PROT_READ, M.MAP_SHARED, fd, 0)
  local e = ffi.errno()
  C.close(fd)  -- the mapping keeps its own reference
  if p == M.MAP_FAILED then return nil, path .. ": mmap: " .. M.errstr(e) end
  return p, size
end

-- { size, mtime, mtime_nsec, is_dir } of a file, or nil.
local stbuf = ffi.new("struct stat")
function M.stat(path)
  if C.stat(path, stbuf) ~= 0 then return nil end
  return {
    size = tonumber(stbuf.st_size),
    mtime = tonumber(stbuf.st_mtim.tv_sec),
    mtime_nsec = tonumber(stbuf.st_mtim.tv_nsec),
    is_dir = bit.band(stbuf.st_mode, 0xF000) == 0x4000,
  }
end

-- mkdir -p.
function M.mkdir_p(path, mode)
  local sofar = path:sub(1, 1) == "/" and "" or "."
  for part in path:gmatch("[^/]+") do
    sofar = sofar .. "/" .. part
    if C.mkdir(sofar, mode or 493) ~= 0 and ffi.errno() ~= 17 then  -- 0755, EEXIST
      return nil, sofar .. ": " .. M.errstr()
    end
  end
  return true
end

function M.realpath(path)
  local p = C.realpath(path, nil)
  if p == nil then return nil end
  local s = ffi.string(p)
  ffi.C.free(p)
  return s
end

-- Whole file as a string.
function M.readall(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local s = f:read("*a")
  f:close()
  return s
end

-- VmRSS and RssAnon of this process, in kB.
function M.mem()
  local rss, anon
  for line in io.lines("/proc/self/status") do
    rss = rss or tonumber(line:match("^VmRSS:%s+(%d+)"))
    anon = anon or tonumber(line:match("^RssAnon:%s+(%d+)"))
  end
  return rss, anon
end

return M
