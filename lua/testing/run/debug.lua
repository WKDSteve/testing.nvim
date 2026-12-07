---@module 'testing.run.debug'
---@brief `--debug[=<port>]`: the run waits for a debugger (osv) and then runs in this process, without timeouts.
---@description
--- osv (one-small-step-for-vimkind) is a DAP server for the Lua of a Neovim: `osv.launch` starts it in an
--- embedded helper nvim and puts a hook (`debug.sethook`) into this one. With `blocking = true` the call returns only
--- when a client (dap.nvim, adapter `nlua`) has attached and sent its breakpoints. So a debugged run is:
---
---   1. `prepare(args)`: the run goes into this process (`--isolated none`, one job, no warm pool), never reads or
---      writes the result cache (a cached file would not run, its breakpoints would never be hit), and the timeout
---      guards are suspended (`testing.run.timeout.suspended`): their count hook would replace the debugger's, and a
---      case that stands at a breakpoint must not time out;
---   2. `launch(port)`: osv must load (`require("osv")`: on the runtimepath of this process, e.g. through `--rtp`);
---      it listens on 127.0.0.1 only, on `<port>` or a free port the system picks. The line
---      `testing debug: listening on 127.0.0.1:<port>` goes to stderr (flushed) once the server is up: that is
---      what an editor waits for before it attaches (`testing.bindings.debug`). osv prints the same fact through
---      `print`, which `nvim -l` buffers on stdout; that print is caught for the launch and only the stderr line is
---      written. Then the call blocks until the client is configured;
---   3. the run goes on as usual;
---   4. `finish()`: osv says `terminated` and `exited` to the debugger and stops its helper. Without it the process
---      ends under the debugger and its connection breaks (dap.nvim keeps a dead session and says ECONNRESET):
---      osv does this itself only at `VimLeavePre`, which a runner that ends with `os.exit` never reaches.
---
--- Security (D.8): only with `--debug`, only on 127.0.0.1, a fresh port by default. osv has no authentication: any
--- process of this machine that connects first is the debugger, as with every local debug port. The window is
--- short (from the line above to the attach) and the process runs code of a project you trust anyway.

local M = {}

---The line on stderr that names the port; `%d` is the port.
M.LINE = "testing debug: listening on 127.0.0.1:%d"

---Where the line goes (flushed: an editor reads it while this process blocks); a spec replaces it.
---@type fun(s: string)
M.write = function(s)
  io.stderr:write(s)
  io.stderr:flush()
end

---How osv is loaded; a spec replaces it.
---@type fun(): boolean, any
M.load = function()
  return pcall(require, "osv")
end

---The port of `--debug[=<port>]`: nil for `--debug` alone (a free one).
---@param value boolean|string
---@return integer|nil
function M.port_of(value)
  if type(value) == "string" then
    return tonumber(value) --[[@as integer]]
  end
  return nil
end

---Bend the arguments of a debugged run: this process, one job, no pool, no cache; suspend the timeouts.
---@param args Testing.Args
---@return string[] notes What changed, one line each (for stderr).
function M.prepare(args)
  local notes = {}
  args.isolated = "none"
  args.jobs = 1
  args.pool_size = 0
  if not args.no_cache then
    args.no_cache = true
    notes[#notes + 1] = "testing debug: the result cache is off (a cached file would not run)"
  end
  require("testing.run.timeout").suspended = true
  notes[#notes + 1] =
    "testing debug: the specs run in this process, without timeouts (a case at a breakpoint waits)"
  return notes
end

---Start osv on 127.0.0.1 and wait for the debugger.
---@param port integer|nil nil: a free port.
---@return boolean ok
---@return string|nil err
function M.launch(port)
  local loaded, osv = M.load()
  if not loaded or type(osv) ~= "table" or type(osv.launch) ~= "function" then
    return false,
      "--debug needs osv (one-small-step-for-vimkind) on the runtimepath: pass its directory with --rtp=<dir>"
  end
  local real_print = print
  local announced = false
  -- osv says "Server started on port N" through print, which stays in the stdout buffer of `nvim -l`
  _G.print = function(...)
    local parts = {}
    for i = 1, select("#", ...) do
      parts[#parts + 1] = tostring((select(i, ...)))
    end
    local got = table.concat(parts, " "):match("Server started on port (%d+)")
    if got then
      announced = true
      M.write(M.LINE:format(tonumber(got)) .. "\n")
    else
      real_print(...)
    end
  end
  local ok, server = pcall(osv.launch, { host = "127.0.0.1", port = port, blocking = true })
  _G.print = real_print
  M.server = ok and osv or nil
  if not ok then
    local why = tostring(server)
    if why:find("Failed to start server", 1, true) then
      -- osv's helper editor listens on a socket below the runtime directory, which a Unix socket path limits
      why = why
        .. " (a socket path that is too long? osv's helper listens below $XDG_RUNTIME_DIR or $TMPDIR: try a shorter one)"
    end
    return false, "the debug server did not start: " .. why
  end
  if not announced and type(server) == "table" and type(server.port) == "number" then
    M.write(M.LINE:format(server.port) .. "\n")
    announced = true
  end
  if not announced then
    return false, "the debug server did not start (osv named no port)"
  end
  return true
end

---The osv of a launched server (what `finish` stops); nil before a launch or after `finish`.
---@type table|nil
M.server = nil

---How long the helper of osv gets to pass the last events on before it is stopped (ms).
M.FINISH_MS = 300

---Tell the debugger that the run is over and stop the server. Nothing when no server runs.
---@return boolean stopped
function M.finish()
  local osv = M.server
  M.server = nil
  if not osv or type(osv.stop) ~= "function" then
    return false
  end
  -- osv hands the two events to its helper asynchronously and stops the helper right after: the stop waits
  -- FINISH_MS first, so the helper can pass them on to the debugger
  local jobstop = vim.fn.jobstop
  rawset(vim.fn, "jobstop", function(...)
    vim.wait(M.FINISH_MS)
    return jobstop(...)
  end)
  local ok = pcall(osv.stop)
  vim.fn.jobstop = jobstop
  return ok
end

return M
