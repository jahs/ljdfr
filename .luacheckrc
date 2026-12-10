-- luacheck config: run `luacheck --no-default-config --config .luacheckrc . ljdfr`
-- (or `make lint`). Each layer is checked against the runtime it must run on.

-- What a theme sees: exactly the environment core/runtime.lua builds
-- (M:env). Anything else (io, os, require, ffi, ...) is an error.
stds.theme = {
  read_globals = {
    "assert", "error", "ipairs", "next", "pairs", "pcall", "rawequal", "rawget",
    "rawset", "select", "setmetatable", "getmetatable", "tonumber", "tostring",
    "type", "xpcall", "unpack", "_G",
    "string", "table", "math",
    "import", "asset", "chord",
  },
}

max_line_length = 120

-- core/: pure Lua that must run on LuaJIT (5.1) and Lua 5.5, and touch
-- nothing outside itself: the globals every Lua version has, minus io, os,
-- debug, package, dofile/loadfile and collectgarbage. `require` stays for
-- core modules; test/run.lua checks core requires only core.*.
stds.core = {
  read_globals = {
    "assert", "error", "ipairs", "next", "pairs", "pcall", "rawequal", "rawget",
    "rawset", "select", "setmetatable", "getmetatable", "tonumber", "tostring",
    "type", "xpcall", "load", "require", "_G", "_VERSION",
    "string", "table", "math",
  },
}
files["core/"] = { std = "core" }

-- themes/: the sandbox, nothing more. apple is generated: one key per line.
files["themes/"] = { std = "theme" }
files["themes/apple/theme.lua"] = { std = "theme", max_line_length = false }

-- adapters/linux/ and the CLI: LuaJIT only (bit and jit are in the luajit standard;
-- ffi is always required as a module, never used as a global).
files["adapters/linux/"] = { std = "luajit" }
files["ljdfr"] = { std = "luajit" }

-- Tests run under both interpreters; `jit` is only read when present.
files["test/"] = { std = "min", read_globals = { "jit" } }
files["test/linux.lua"] = { std = "luajit" }
files["test/golden.lua"] = { std = "luajit" }

-- types/ is LuaCATS declarations for the type checker, never run.
exclude_files = { "captures/", "tools/", "types/" }
