-- Logging to stderr, and the app's log port.
local M = {}

---@param fmt string
function M.log(fmt, ...) io.stderr:write(("ljdfr: " .. fmt .. "\n"):format(...)) end

-- The log port (core/app.lua): one message, already formatted.
---@param msg string
function M.port(msg) M.log("%s", msg) end

return M
