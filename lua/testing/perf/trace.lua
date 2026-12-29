---@module 'testing.perf.trace'
-- @cache-env TESTING_PERF_REAL TMPDIR TEMP TMP
---@brief The spawn trace of a `testing perf` child: every process the editor starts, one JSON line each.
---@description
--- Installed by the child's `-u` file before the project's minimal init (`job.preload`, `testing.child.rpc_init`), so
--- that the starts of a plugin's `setup()` are seen too. It wraps the primitives a process can be started through:
---
---   vim.system, vim.fn.system, vim.fn.systemlist, vim.fn.jobstart, vim.fn.termopen, vim.uv.spawn, io.popen, os.execute
---
--- and writes a line per start into `opts.out` (appended, flushed at once, so a child that is killed keeps its lines):
---
---   { ev = "start", id, us, tick, kind, argv, cwd, sync?, pid?, site?, origin?, plugin }
---   { ev = "end", id, us, ms, code? }       -- a process ended (its exit callback) or a synchronous call returned
---   { ev = "wait", id, us, ms }             -- `vim.system(...):wait()` blocked the editor this long
---
--- `us` is `vim.uv.hrtime()` in microseconds: the clock is the machine's monotonic one, so the parent compares it with
--- the bounds of its sheet steps. `vim.system` starts through `uv.spawn`: the two are folded into one start of kind
--- `vim.system` whose end comes from the exit callback of the spawn. `site` is the first frame outside Neovim's own
--- runtime (where the start was asked for, maybe in lib.nvim), `origin` the first frame outside lib.nvim too (the
--- plugin's own line), `plugin` the repository of `origin`. `tick` counts the rounds of the event loop: starts in one
--- callback share it, each callback planned with `vim.schedule` (wrapped while the trace is installed) gets a new one.
--- The argv is redacted (`testing.core.ledger.format_argv`).
---
--- `real(name)` tells a sheet which stand-ins the run wants real (`TESTING_PERF_REAL`, `testing perf --real=...`): a
--- step can skip its network stub with `if not require("testing.perf.trace").real("network") then ... end`.

local text_util = require("testing.report.util")
local testing_paths = require("testing.paths")
local M = {}

---Lines written at most (a feature that starts processes in a loop must not fill the disk).
M.MAX_LINES = 20000
---Characters of an argv kept.
M.MAX_ARGV = 400

local uv = vim.uv or vim.loop
-- the fields of the standard libraries are replaced on purpose, through a setter (luacheck reads `io.x =` as a mistake)
local io_lib, os_lib = io, os
local function set(t, k, v)
  t[k] = v
end

---@class Testing.Perf.TraceState
---@field fd file*
---@field lines integer
---@field next_id integer
---@field jobs table<integer, integer> job id -> trace id (for `jobwait`)
---@field outer? { kind: string, id: integer }
---@field orig table<string, any>
---@field config_dir? string
---@field running table<integer, boolean> the starts nobody waits for yet (a `vim.wait` meanwhile waits for them)
---@field in_wait? integer how deep the trace is in a `wait()` of `vim.system` (its own `vim.wait` is not counted)
---@field tick integer the event-loop tick of this editor (`M.tick`)
---@field tick_armed? boolean a round of the loop is planned to end the current tick
---@field base string the file the children's traces are named after (`<base>.child-<pid>.jsonl`)
---@field terms table<integer, { id: integer, t0: integer }> open terminals by buffer: their trace id and start
---@field augroup? integer the autocommands of the trace
---@field quickfix? { id: integer, t0: integer } the running `:make`/`:grep`
---@type Testing.Perf.TraceState|nil
local S

---Whether `name` (a program of `fakes`, or `network`) is to be real in this run.
---@param name string
---@return boolean
function M.real(name)
  local v = vim.env.TESTING_PERF_REAL or ""
  if v == "" then
    return false
  end
  for part in v:gmatch("[^,]+") do
    part = vim.trim(part):lower()
    if part == "all" or part == tostring(name):lower() then
      return true
    end
  end
  return false
end

local function now_us()
  return math.floor(uv.hrtime() / 1000)
end

local function write(rec)
  if not S or S.lines >= M.MAX_LINES then
    return
  end
  local ok, text = pcall(vim.json.encode, rec)
  if not ok then
    return
  end
  S.lines = S.lines + 1
  if S.lines == M.MAX_LINES then
    text = vim.json.encode({ ev = "truncated", us = now_us(), lines = S.lines })
  end
  pcall(S.fd.write, S.fd, text, "\n")
  pcall(S.fd.flush, S.fd)
end

---@param src string
---@return string
local function norm_source(src)
  return (src:gsub("^@", ""):gsub("\\", "/"))
end

---A frame of Neovim itself (its Lua runtime, compiled in or on disk), or of this file.
---@param src string
local function is_runtime(src)
  if src:sub(1, 1) ~= "@" then
    return true -- C, a string chunk: nothing a plugin wrote down
  end
  local p = norm_source(src)
  return p:match("^vim/") ~= nil
    or p:find("/runtime/lua/vim/", 1, true) ~= nil
    or p:find("/share/nvim/runtime/", 1, true) ~= nil
    or p:find("testing/perf/trace.lua", 1, true) ~= nil
    -- a live sheet's guard is installed after the trace and wraps the starts: the frames of its wrappers are no caller
    -- either. Only that file: the rest of `guard/` is testing.nvim's own code when testing.nvim itself is measured
    or p:find("/lua/testing/guard/process_net.lua", 1, true) ~= nil
    -- runtime-analysis's telemetry wraps the functions it counts (vim.system too, in the user's config): its wrapper
    -- frames are no caller. Only the files that build the wrappers: the rest of `telemetry/` (`command.lua`,
    -- `:RATelemetry open`) starts processes of its own and must count when runtime-analysis.nvim is measured
    or p:find("/lua/runtime-analysis/telemetry/registry.lua", 1, true) ~= nil
    or p:find("/lua/runtime-analysis/telemetry/init.lua", 1, true) ~= nil
end

M._is_runtime = is_runtime

---@param p string
local function is_lib(p)
  return p:find("/lua/lib/nvim/", 1, true) ~= nil
end

---The repository a source file belongs to: `<repo>/lua/...`, `<repo>/plugin/...`, the lazy.nvim folder, the config.
---@param p string
---@return string
function M.repo_of(p)
  if
    S
    and S.config_dir
    and p:sub(1, #S.config_dir + 1):lower() == (S.config_dir .. "/"):lower()
  then
    return "nvim-config"
  end
  local repo = p:match("/lazy/([^/]+)/")
    or p:match("([^/]+)/lua/[^/]+")
    or p:match("([^/]+)/plugin/[^/]+")
  return repo or "?"
end

---Frames kept per start for the coverage (every caller up the stack, innermost first).
M.MAX_STACK = 16

---@return string|nil site, string|nil origin, string plugin, string[] stack
local function callers()
  local site, origin, from_rpc
  local stack, nonlib = {}, 0
  for level = 3, 60 do
    local info = debug.getinfo(level, "Sl")
    if not info then
      break
    end
    local src = info.source or ""
    if src == "<nvim>" then
      -- a chunk sent over RPC (a sheet's `lua` step) asked for it before any plugin frame did
      from_rpc = true
      break
    end
    if not is_runtime(src) then
      local p = norm_source(src)
      local here = ("%s:%d"):format(p, info.currentline or 0)
      site = site or here
      local lib = is_lib(p)
      -- the bound counts the plugin's frames: a deep chain inside lib.nvim must not push the callers out
      if (lib or nonlib < M.MAX_STACK) and #stack < 4 * M.MAX_STACK then
        stack[#stack + 1] = here
        nonlib = nonlib + (lib and 0 or 1)
      end
      if not lib then
        origin = origin or here
      end
    end
  end
  local plugin
  if from_rpc and not origin then
    plugin = "sheet"
  elseif origin and (origin:match("^TESTS/") or origin:find("/TESTS/", 1, true)) then
    -- the sheet's own preparation (a fixture repository, a file), not the plugin
    plugin = "sheet"
  elseif origin then
    plugin = M.repo_of((origin:gsub(":%d+$", "")))
  elseif site then
    plugin = "lib.nvim"
  else
    -- only Neovim's runtime and string chunks on the stack: a sheet's `lua` step, or the runtime itself (LSP)
    plugin = "?"
  end
  return site, origin, plugin, stack
end

---@param cmd any
---@return string
local function argv_text(cmd)
  local ok, text = pcall(require("testing.core.ledger").format_argv, cmd)
  if not ok then
    text = type(cmd) == "table" and table.concat(vim.tbl_map(tostring, cmd), " ") or tostring(cmd)
  end
  text = text:gsub("[%c]", " ")
  -- cut first: the placeholder loop below must not run over an argv of megabytes
  if #text > M.MAX_ARGV * 4 then
    text = text:sub(1, M.MAX_ARGV * 4)
  end
  -- the child's temporary folders (its sandbox) differ on every run: one placeholder keeps lines comparable
  for _, dir in ipairs({
    os.getenv("TMPDIR") or "",
    os.getenv("TEMP") or "",
    os.getenv("TMP") or "",
  }) do
    if #dir > 3 then
      for _, form in ipairs({ dir, (dir:gsub("\\", "/")) }) do
        local at = text:find(form, 1, true)
        while at do
          text = text:sub(1, at - 1) .. "<TMP>" .. text:sub(at + #form)
          at = text:find(form, at + 5, true)
        end
      end
    end
  end
  if #text > M.MAX_ARGV then
    text = text_util.cap(text, M.MAX_ARGV) .. "..."
  end
  return text
end

---A short digest of a text: its length and a 32-bit hash (djb2: every product stays below 2^38, exact in a Lua
---number), `<len>:<hex>`. Runs in a fast callback too (no `vim.fn`); the text is not kept, only whether two inputs
---were the same.
---@param s string
---@return string
function M.digest(s)
  local h = 5381
  for i = 1, #s do
    h = (h * 33 + s:byte(i)) % 4294967296
  end
  return ("%d:%08x"):format(#s, h)
end

---What `stdin` of a `vim.system` call is for the trace: `M.digest` of a text (a list of lines joined as the call
---writes them), `?` when the data is written later (`stdin = true`), nil for none.
---@param stdin any
---@return string|nil
function M.stdin_of(stdin)
  if type(stdin) == "string" then
    return M.digest(stdin)
  elseif type(stdin) == "table" then
    return M.digest(table.concat(vim.tbl_map(tostring, stdin), "\n"))
  elseif stdin == true then
    return "?"
  end
  return nil
end

---@param kind string
---@param cmd any
---@param extra? table
---@return integer id
local function start(kind, cmd, extra)
  ---@cast S -?
  S.next_id = S.next_id + 1
  local id = S.next_id
  local site, origin, plugin, stack = callers()
  -- the directory it ran in (`cwd` of the call, else the editor's): the same command in another project is no repeat
  -- (`rustc --print sysroot` answers per project). `uv.cwd`: a start may come from a callback, where `getcwd` is not
  -- allowed
  local cwd = extra and extra.cwd or uv.cwd()
  -- the tick ends with this round of the loop: a start in a later round counts in another one
  if not S.tick_armed then
    S.tick_armed = true
    S.orig.schedule(function()
      if S then
        S.tick, S.tick_armed = S.tick + 1, false
      end
    end)
  end
  local rec = vim.tbl_extend("force", {
    ev = "start",
    id = id,
    us = now_us(),
    tick = S.tick,
    kind = kind,
    argv = argv_text(cmd),
    cwd = type(cwd) == "string" and (cwd:gsub("\\", "/")) or nil,
    site = site,
    origin = origin,
    plugin = plugin,
    stack = stack,
  }, extra or {})
  write(rec)
  -- a start nobody waits for yet: a `vim.wait` while it runs is the editor waiting for it (`M.install`); not a
  -- language server, which runs the whole session and is waited for by nobody
  if rec.sync ~= true and not require("testing.perf.report").is_lsp(rec.argv) then
    S.running[id] = true
  end
  return id
end

local function finish(id, t0, code, ev)
  if S and (ev or "end") == "end" then
    S.running[id] = nil
  end
  local us = now_us()
  write({ ev = ev or "end", id = id, us = us, ms = (us - t0) / 1000, code = code })
end

---A synchronous primitive: the start, the call, the end with how long the editor waited.
local function timed(kind, orig)
  return function(cmd, ...)
    if not S then
      return orig(cmd, ...)
    end
    local id = start(kind, cmd, { sync = true })
    local t0 = now_us()
    local res = { pcall(orig, M.inject(cmd), ...) }
    finish(id, t0, kind:match("system") and vim.v.shell_error or nil)
    if not res[1] then
      error(res[2], 0)
    end
    return unpack(res, 2, table.maxn(res))
  end
end

---The folder this checkout of testing.nvim is in (`<root>/lua/testing/perf/trace.lua`).
local function own_root()
  local src = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
  return (src:gsub("/lua/testing/perf/trace%.lua$", ""))
end

---The `--cmd` that installs this trace in a child editor before its `-l` script runs: its own file next to the
---measured editor's (one writer per file). This checkout's `testing.*` modules come from a loader at the END of
---`package.loaders`: the plugin's own modules (testing.nvim's among them, through the path its script sets) are
---found first, and the trace still finds what it loads later (`testing.core.ledger`).
---@param base string
---@return string
function M.child_cmd(base)
  local lua_dir = own_root() .. "/lua"
  return table.concat({
    ("lua local d = %q"):format(lua_dir),
    "table.insert(package.loaders, function(n) "
      .. "if n:sub(1, 8) ~= 'testing.' then return nil end "
      .. "local f = package.searchpath(n, d .. '/?.lua;' .. d .. '/?/init.lua') "
      .. "if f then return assert(loadfile(f)) end end)",
    ("pcall(function() require('testing.perf.trace').install({ out = %q .. vim.uv.os_getpid() .. '.jsonl', base = %q }) end)"):format(
      base .. ".child-",
      base
    ),
  }, "; ")
end

---An editor the measured one starts with a script (`nvim ... -l <script>`: testing.nvim's own runs, tasks, rules)
---gets the trace too: `--cmd` before the `-l`. Nothing else is changed; an argv that already has it stays.
---@param argv any a list: the program, then its arguments
---@return any
function M.inject(argv)
  if not S or type(argv) ~= "table" or type(argv[1]) ~= "string" then
    return argv
  end
  local prog = argv[1]:gsub("\\", "/"):match("([^/]+)$") or ""
  if not prog:lower():match("^nvim%.?e?x?e?$") then
    return argv
  end
  local at
  for i = 2, #argv do
    if argv[i] == "-l" then
      at = i
      break
    end
    if
      argv[i] == "--cmd"
      and type(argv[i + 1]) == "string"
      and argv[i + 1]:find("testing.perf.trace", 1, true)
    then
      return argv
    end
  end
  if not at then
    return argv
  end
  local out = {}
  for i = 1, at - 1 do
    out[#out + 1] = argv[i]
  end
  out[#out + 1] = "--cmd"
  out[#out + 1] = M.child_cmd(S.base)
  for i = at, #argv do
    out[#out + 1] = argv[i]
  end
  return out
end

---@param opts? { out: string, base?: string, config_dir?: string, real?: string }
---@return boolean ok, string|nil err
function M.install(opts)
  if S then
    return true, nil
  end
  opts = opts or {}
  if type(opts.out) ~= "string" or opts.out == "" then
    return false, "testing.perf.trace: opts.out is required"
  end
  local fd, err = io.open(opts.out, "ab")
  if not fd then
    return false, ("testing.perf.trace: cannot open %s: %s"):format(opts.out, tostring(err))
  end
  -- the config as this editor sees it (a `config = "user"` child reads it through a link in its sandbox)
  local config_dir = opts.config_dir or vim.fn.stdpath("config") --[[@as string]]
  if type(opts.real) == "string" and opts.real ~= "" then
    vim.env.TESTING_PERF_REAL = opts.real
  end
  S = {
    fd = fd,
    -- the file the children's traces are named after (`<base>.child-<pid>.jsonl`): the measured editor's own file
    base = opts.base or opts.out,
    lines = 0,
    next_id = 0,
    jobs = {},
    running = {},
    tick = 1,
    orig = {},
    term_calls = 0,
    terms = {},
    config_dir = config_dir and (config_dir:gsub("\\", "/"):gsub("/+$", "")) or nil,
  }
  local O = S.orig
  write({ ev = "install", us = now_us(), pid = uv.os_getpid(), config_dir = S.config_dir })

  -- every callback planned with `vim.schedule` (and `schedule_wrap`, `defer_fn`, which go through it) runs in a tick
  -- of its own: a plugin that plans the next start before it starts one (one start per tick) is seen as such
  O.schedule = vim.schedule
  vim.schedule = function(fn)
    if not S or type(fn) ~= "function" then
      return O.schedule(fn)
    end
    return O.schedule(function(...)
      if S then
        S.tick = S.tick + 1
      end
      return fn(...)
    end)
  end

  O.system = vim.system
  vim.system = function(cmd, sopts, on_exit)
    if not S then
      return O.system(cmd, sopts, on_exit)
    end
    local extra = {
      cwd = type(sopts) == "table" and sopts.cwd or nil,
      stdin = type(sopts) == "table" and M.stdin_of(sopts.stdin) or nil,
    }
    if on_exit ~= nil then
      -- with a callback nobody waits; without one, a wait() decides (the `wait` record)
      extra.sync = false
    end
    local id = start("vim.system", cmd, extra)
    S.outer = { kind = "vim.system", id = id }
    local ok, obj = pcall(O.system, M.inject(cmd), sopts, on_exit)
    S.outer = nil
    if not ok then
      finish(id, now_us(), -1)
      error(obj, 0)
    end
    if type(obj) == "table" and type(obj.wait) == "function" then
      local wait = obj.wait
      obj.wait = function(self, ...)
        local t0 = now_us()
        -- `wait()` runs `vim.wait` itself: counted here, as its own record, not again by the `vim.wait` of the trace
        if S then
          S.in_wait = (S.in_wait or 0) + 1
        end
        local r = { wait(self, ...) }
        if S then
          S.in_wait = S.in_wait - 1
        end
        if S then
          -- one clock reading for both: the wait then ends exactly at `us`, never after it
          local us = now_us()
          write({ ev = "wait", id = id, us = us, ms = (us - t0) / 1000 })
        end
        return unpack(r, 1, table.maxn(r))
      end
    end
    return obj
  end

  O.spawn = uv.spawn
  uv.spawn = function(path, sopts, on_exit)
    if not S then
      return O.spawn(path, sopts, on_exit)
    end
    local id
    if S.outer then
      id, S.outer = S.outer.id, nil
    else
      local argv = { path }
      for _, a in ipairs((sopts and sopts.args) or {}) do
        argv[#argv + 1] = a
      end
      id = start("uv.spawn", argv, { sync = false, cwd = sopts and sopts.cwd or nil })
    end
    local t0 = now_us()
    local wrapped = on_exit
        and function(code, signal)
          finish(id, t0, code)
          return on_exit(code, signal)
        end
      or function(code)
        finish(id, t0, code)
      end
    -- an editor with a script gets the trace (`M.inject`; a vim.system has done it already)
    if type(sopts) == "table" then
      local argv = M.inject(vim.list_extend({ path }, sopts.args or {}))
      if #argv ~= #(sopts.args or {}) + 1 then
        sopts = vim.tbl_extend("force", sopts, { args = vim.list_slice(argv, 2) })
      end
    end
    local handle, pid, errname = O.spawn(path, sopts, wrapped)
    if type(pid) == "number" then
      write({ ev = "pid", id = id, pid = pid })
    else
      finish(id, t0, -1)
    end
    return handle, pid, errname
  end

  ---@param lsp table
  local function wrap_lsp(lsp)
    if type(lsp) ~= "table" or type(lsp.start) ~= "function" or O.lsp_start then
      return
    end
    O.lsp, O.lsp_start = lsp, lsp.start
    lsp.start = function(config, ...)
      if S then
        local _, _, _, stack = callers()
        local inproc = type(config) == "table" and type(config.cmd) == "function"
        -- a reach: no process (an in-process server) or one the runtime starts through vim.system; the coverage
        -- counts the line either way
        write({
          ev = "reach",
          us = now_us(),
          kind = inproc and "lsp.start(in-process)" or "lsp.start",
          stack = stack,
        })
      end
      return O.lsp_start(config, ...)
    end
  end
  -- `vim.lsp` is not touched before the minit (reading it loads the whole client, about 20 ms, and the measured
  -- editor would pay that for every plugin): wrapped now when something loaded it, else when it is first required
  local loaded = rawget(vim, "lsp") or package.loaded["vim.lsp"]
  if loaded then
    wrap_lsp(loaded)
  else
    O.lsp_preload_set, O.lsp_preload = true, package.preload["vim.lsp"]
    package.preload["vim.lsp"] = function(name, ...)
      package.preload["vim.lsp"], O.lsp_preload_set = O.lsp_preload, nil
      local mod
      for _, searcher in ipairs(package.loaders) do
        local f = searcher(name)
        if type(f) == "function" then
          mod = f(name, ...)
          break
        end
      end
      wrap_lsp(mod)
      return mod
    end
  end

  O.fn_system = vim.fn.system
  O.fn_systemlist = vim.fn.systemlist
  vim.fn.system = timed("fn.system", O.fn_system)
  vim.fn.systemlist = timed("fn.systemlist", O.fn_systemlist)

  for _, name in ipairs({ "jobstart", "termopen" }) do
    local orig = vim.fn[name]
    if orig then
      O[name] = orig
      vim.fn[name] = function(cmd, jopts)
        if not S then
          return orig(cmd, jopts)
        end
        -- Neovim 0.13 runs `:terminal` through this function: it is the Ex start, which `TermOpen` records. A release
        -- build strips the editor's own modules, their source is `?` then (a plugin's file always has its name)
        local caller = debug.getinfo(2, "S")
        local source = caller and caller.source or ""
        if
          source:find("vim/_core/ex_cmd", 1, true)
          or (source == "?" and type(jopts) == "table" and jopts.term)
        then
          return orig(cmd, jopts)
        end
        local id = start(
          name == "jobstart" and "jobstart" or "termopen",
          cmd,
          { sync = false, cwd = type(jopts) == "table" and jopts.cwd or nil }
        )
        local t0 = now_us()
        jopts = vim.tbl_extend("force", {}, jopts or {})
        local user_exit = jopts.on_exit
        jopts.on_exit = function(job, code, event)
          finish(id, t0, code)
          if user_exit then
            return user_exit(job, code, event)
          end
        end
        -- a terminal job (`termopen`, `jobstart({ term = true })`) fires TermOpen inside the call: counted here, not
        -- again as an Ex start
        S.term_calls = S.term_calls + 1
        local called, job = pcall(orig, M.inject(cmd), jopts)
        S.term_calls = S.term_calls - 1
        if not called then
          finish(id, t0, -1)
          error(job, 0)
        end
        if type(job) == "number" and job > 0 then
          S.jobs[job] = id
          local ok, pid = pcall(vim.fn.jobpid, job)
          if ok then
            write({ ev = "pid", id = id, pid = pid })
          end
        else
          finish(id, t0, -1)
        end
        return job
      end
    end
  end

  M.install_ex()

  O.jobwait = vim.fn.jobwait
  set(vim.fn, "jobwait", function(jobs, ...)
    if not S then
      return O.jobwait(jobs, ...)
    end
    local t0 = now_us()
    local r = { O.jobwait(jobs, ...) }
    local ms = (now_us() - t0) / 1000
    -- the editor waited for the jobs that ended in it (-1: still running, a poll); the wait is counted once
    local results = type(r[1]) == "table" and r[1] or {}
    for i, job in ipairs(type(jobs) == "table" and jobs or { jobs }) do
      local id = S and S.jobs[job]
      if id and results[i] ~= nil and results[i] ~= -1 then
        write({ ev = "wait", id = id, us = now_us(), ms = ms })
        ms = 0
      end
    end
    return unpack(r, 1, table.maxn(r))
  end)

  -- `vim.wait` while a process the editor started runs: the user's keys wait as long as for `:wait()` (insights.nvim
  -- pumps `vim.wait` for the callback of `vim.system`, mdview.nvim for a socket); the time goes to the newest process
  -- that ran in it, as a `wait` record. A `vim.wait` with no process running (a timer) is no process's freeze.
  O.wait = vim.wait
  set(vim, "wait", function(...)
    if not S or (S.in_wait or 0) > 0 then
      return O.wait(...)
    end
    local newest
    for id in pairs(S.running) do
      newest = math.max(newest or 0, id)
    end
    local t0 = now_us()
    local r = { O.wait(...) }
    if S and newest then
      local us = now_us()
      write({
        ev = "wait",
        id = newest,
        us = us,
        ms = (us - t0) / 1000,
        by = "vim.wait",
      })
    end
    return unpack(r, 1, table.maxn(r))
  end)

  -- `io.type` of a popen proxy is the file's ("file"), as without the trace
  O.io_type = io_lib.type
  set(io_lib, "type", function(obj)
    local fh = M.proxied[obj]
    return O.io_type(fh or obj)
  end)
  O.popen = io_lib.popen
  set(io_lib, "popen", function(cmd, mode)
    if not S then
      return O.popen(cmd, mode)
    end
    local id = start("io.popen", cmd, { sync = true })
    local t0 = now_us()
    local fh, perr = O.popen(cmd, mode)
    if not fh then
      finish(id, t0, -1)
      return fh, perr
    end
    -- the editor blocks from here until the handle is read and closed: the close is the end
    return M.popen_proxy(fh, function()
      finish(id, t0, nil)
    end)
  end)
  O.execute = os_lib.execute
  set(os_lib, "execute", function(cmd)
    if not S or cmd == nil then
      return O.execute(cmd)
    end
    local id = start("os.execute", cmd, { sync = true })
    local t0 = now_us()
    local r = { O.execute(cmd) }
    local code = type(r[1]) == "number" and r[1] or nil
    if code and code > 255 and package.config:sub(1, 1) ~= "\\" then
      code = math.floor(code / 256) -- LuaJIT on POSIX returns the raw wait status; Windows the exit code
    end
    finish(id, t0, code)
    return unpack(r, 1, table.maxn(r))
  end)
  return true, nil
end

---The file behind each popen proxy (weak keys), for `io.type`.
M.proxied = setmetatable({}, { __mode = "k" })

---A stand-in for the file of `io.popen` that reports the end of the command once: at its close, at the end of its
---output (a `read("*a")`, a read or a `lines()` that gives nil), or when the handle is collected unclosed. Every
---method is the file's, called on the file. (LuaJIT's close gives no exit code: the end carries none.)
---@param fh file*
---@param on_end fun()
---@return table
function M.popen_proxy(fh, on_end)
  local ended = false
  local function done()
    if not ended then
      ended = true
      on_end()
    end
  end
  local proxy = {}
  -- a userdata with __gc: LuaJIT runs no __gc of a table
  local sentinel = newproxy and newproxy(true) or nil
  if sentinel then
    getmetatable(sentinel).__gc = done
  end
  proxy.__sentinel = sentinel
  M.proxied[proxy] = fh
  return setmetatable(proxy, {
    __index = function(_, key)
      local v = fh[key]
      if type(v) ~= "function" then
        return v
      end
      if key == "close" then
        return function()
          local r = { fh:close() }
          done()
          return unpack(r, 1, table.maxn(r))
        end
      end
      if key == "read" then
        return function(_, ...)
          local r = { fh:read(...) }
          local fmt = select(1, ...)
          if r[1] == nil or fmt == "*a" or fmt == "a" then
            done()
          end
          return unpack(r, 1, table.maxn(r))
        end
      end
      if key == "lines" then
        return function(_, ...)
          local it = fh:lines(...)
          return function()
            local l = it()
            if l == nil then
              done()
            end
            return l
          end
        end
      end
      return function(self, ...)
        if self == proxy then
          self = fh
        end
        return v(self, ...)
      end
    end,
  })
end

---The reach records of a trace (a line that ran without starting a process itself: an in-process LSP client).
---@param records table[]
---@return { kind: string, stack: string[] }[]
function M.reaches(records)
  local out = {}
  for _, r in ipairs(records) do
    if r.ev == "reach" and type(r.stack) == "table" then
      out[#out + 1] = { kind = r.kind, stack = r.stack }
    end
  end
  return out
end

---The Ex commands whose start passes no Lua primitive (`quickfix` names of QuickFixCmdPre); `:grep` only with an
---outside 'grepprg'.
M.EX_QUICKFIX = {
  make = "makeprg",
  lmake = "makeprg",
  grep = "grepprg",
  lgrep = "grepprg",
  grepadd = "grepprg",
  lgrepadd = "grepprg",
}

---Starts through an Ex command (`:terminal`, `:!`, `:{range}!`, `:r !`, `:w !`, `:make`, `:grep`): no Lua primitive is
---called, so their autocmds record them, from inside the command, where the stack still holds the line that ran
---it. `:terminal`: TermOpen to TermClose (not a terminal of `termopen`/`jobstart`, counted there). `:make`/`:grep`:
---QuickFixCmdPre to Post, synchronous. `:!`: ShellCmdPost/ShellFilterPost come after the command only, so it is a
---synchronous start without a duration (`ms = 0`).
function M.install_ex()
  if not S then
    return
  end
  local group = vim.api.nvim_create_augroup("testing_perf_trace_ex", { clear = true })
  S.augroup = group
  vim.api.nvim_create_autocmd("TermOpen", {
    group = group,
    callback = function(ev)
      if not S or S.term_calls > 0 then
        return
      end
      local chan = vim.bo[ev.buf].channel
      local ok, info = pcall(vim.api.nvim_get_chan_info, chan)
      local argv = ok and type(info) == "table" and info.argv or { vim.o.shell }
      local id = start("ex.terminal", argv, { sync = false })
      S.terms[ev.buf] = { id = id, t0 = now_us() }
      local pok, pid = pcall(vim.fn.jobpid, chan)
      if pok then
        write({ ev = "pid", id = id, pid = pid })
      end
    end,
  })
  vim.api.nvim_create_autocmd("TermClose", {
    group = group,
    callback = function(ev)
      local t = S and S.terms[ev.buf]
      if t then
        S.terms[ev.buf] = nil
        finish(t.id, t.t0, vim.v.event and vim.v.event.status or nil)
      end
    end,
  })
  vim.api.nvim_create_autocmd("QuickFixCmdPre", {
    group = group,
    callback = function(ev)
      local opt = S and M.EX_QUICKFIX[ev.match]
      if not opt or (opt == "grepprg" and vim.o.grepprg == "internal") then
        return
      end
      S.quickfix = { id = start("ex." .. ev.match, vim.o[opt], { sync = true }), t0 = now_us() }
    end,
  })
  vim.api.nvim_create_autocmd("QuickFixCmdPost", {
    group = group,
    callback = function()
      local q = S and S.quickfix
      if q then
        S.quickfix = nil
        finish(q.id, q.t0, vim.v.shell_error)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "ShellCmdPost", "ShellFilterPost" }, {
    group = group,
    callback = function()
      -- `:make`/`:grep` run their shell too: counted from QuickFixCmdPre already
      if S and not S.quickfix then
        local id = start("ex.!", vim.o.shell, { sync = true })
        finish(id, now_us(), vim.v.shell_error)
      end
    end,
  })
end

---Put every primitive back and close the file. Safe to call twice.
function M.uninstall()
  if not S then
    return
  end
  local O = S.orig
  vim.schedule = O.schedule
  vim.system = O.system
  uv.spawn = O.spawn
  vim.fn.system = O.fn_system
  vim.fn.systemlist = O.fn_systemlist
  for _, name in ipairs({ "jobstart", "termopen" }) do
    if O[name] then
      vim.fn[name] = O[name]
    end
  end
  vim.fn.jobwait = O.jobwait
  vim.wait = O.wait
  if O.lsp_start then
    O.lsp.start = O.lsp_start
  end
  if O.lsp_preload_set then
    package.preload["vim.lsp"] = O.lsp_preload
  end
  set(io_lib, "type", O.io_type)
  set(io_lib, "popen", O.popen)
  set(os_lib, "execute", O.execute)
  if S.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, S.augroup)
  end
  pcall(S.fd.close, S.fd)
  S = nil
end

---Whether the trace is installed.
function M.installed()
  return S ~= nil
end

---Read a trace file: the records in order (a line that does not decode is skipped).
---@param path string
---@return table[] records
function M.read(path)
  local out = {}
  local f = io.open(path, "rb")
  if not f then
    return out
  end
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(rec) == "table" then
      out[#out + 1] = rec
    end
  end
  f:close()
  return out
end

---The child traces of a trace file (`<path>.child-<pid>.jsonl`, the editors the measured one started with a script).
---@param path string
---@return string[]
function M.child_files(path)
  local dir, name = vim.fs.dirname(path), vim.fs.basename(path)
  local out = {}
  for entry, kind in testing_paths.dir(dir) do
    if kind == "file" and entry:sub(1, #name + 7) == name .. ".child-" then
      out[#out + 1] = dir .. "/" .. entry
    end
  end
  table.sort(out)
  return out
end

---The starts of a trace file and of its children's traces, each folded on its own (ids count per editor), in the
---order they started (one monotonic clock for every process of the machine).
---@param path string
---@return Testing.Perf.Spawn[]
function M.fold_all(path)
  local all = M.fold(M.read(path))
  for _, child in ipairs(M.child_files(path)) do
    for _, s in ipairs(M.fold(M.read(child))) do
      s.child = true
      all[#all + 1] = s
    end
  end
  table.sort(all, function(a, b)
    return (a.us or 0) < (b.us or 0)
  end)
  return all
end

---The starts of a trace with their end, wait and pid folded in: one table per process.
---@param records table[]
---@return Testing.Perf.Spawn[]
function M.fold(records)
  ---@class Testing.Perf.Spawn
  ---@field id integer
  ---@field us integer start, microseconds of the monotonic clock
  ---@field kind string
  ---@field argv string
  ---@field cwd? string the directory it ran in
  ---@field stdin? string what it got on stdin: `M.digest` of the text, `?` written later (not known), nil none
  ---@field sync? boolean
  ---@field pid? integer
  ---@field ms? number how long it ran (nil: still running when the trace ended)
  ---@field blocked_ms? number how long the editor waited for it (sync calls, `wait()`)
  ---@field code? integer
  ---@field site? string
  ---@field origin? string
  ---@field plugin string
  ---@field step? integer|string the step it happened in (`testing.perf.run`)
  ---@field peak? integer bytes, from the process tree
  ---@field cpu? number seconds, from the process tree
  ---@field alive_at_end? boolean
  ---@field stack? string[] every caller up the stack (`file:line`, innermost first)
  ---@field child? boolean started in an editor the measured one started with a script (its own trace file)
  ---@field tick? integer the event-loop tick of its editor it started in (nil: a trace of an older testing.nvim)
  ---@field size? string the size it happened at (`testing.perf.run`)

  local by_id, list, by_id_sync = {}, {}, {}
  for _, r in ipairs(records) do
    if r.ev == "install" then
      -- a new child (the next size, a restart) counts its ids from 1 again: a late end of the old one is not its
      by_id, by_id_sync = {}, {}
    elseif r.ev == "start" and r.id then
      local s = {
        id = r.id,
        us = r.us,
        kind = r.kind,
        argv = r.argv,
        cwd = r.cwd,
        stdin = r.stdin,
        sync = r.sync,
        pid = r.pid,
        site = r.site,
        origin = r.origin,
        plugin = r.plugin or "?",
        stack = r.stack,
        tick = r.tick,
      }
      by_id[r.id] = s
      by_id_sync[r.id] = r.sync == true
      list[#list + 1] = s
    elseif r.id and by_id[r.id] then
      local s = by_id[r.id]
      if r.ev == "end" then
        s.ms, s.code = r.ms, r.code
        -- a call that is synchronous by itself (vim.fn.system, os.execute, io.popen) blocked as long as it ran; a
        -- start a wait() or jobwait() made synchronous blocked only as long as those waited (its own record)
        if by_id_sync[r.id] then
          s.blocked_ms = r.ms
        end
      elseif r.ev == "wait" then
        s.blocked_ms = (s.blocked_ms or 0) + (r.ms or 0)
        s.sync = true
      elseif r.ev == "pid" then
        s.pid = r.pid
      end
    end
  end
  return list
end

return M
