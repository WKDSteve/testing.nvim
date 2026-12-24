---@module 'testing.bindings.debug'
---@brief `:Testing debug`: run the case under the cursor in a child that waits for dap.nvim, then attach.
---@description
--- The child is the usual headless runner with `--debug` (`testing.run.debug`): it loads osv
--- (one-small-step-for-vimkind), listens on 127.0.0.1 on a free port and blocks until a debugger is configured. The
--- directory of osv is the one this editor has on its runtimepath (`lua/osv/init.lua`); the child gets it as `--rtp`.
---
--- The child names the port on stderr (`testing debug: listening on 127.0.0.1:<port>`); the moment that line
--- arrives, dap.nvim attaches with `{ type = "nlua", request = "attach", host = "127.0.0.1", port = <port> }`. The
--- adapter `nlua` is the user's (dap.nvim's `wkddap.languages.lua` defines it); when none is defined, a plain server
--- adapter for that host and port is set. Breakpoints set before (`:DapToggleBreakpoint` in the spec) are sent by
--- dap.nvim on attach; the run goes on when the configuration is done and stops at them.
---
--- When the child ends, its verdict shows like any run (notification, quickfix, diagnostics). No timeout: a session
--- at a breakpoint takes as long as it takes. Nothing here loads dap.nvim before the command is used.

local testing_paths = require("testing.paths")
local M = {}

---The line the child writes on stderr; the port is its capture.
M.PATTERN = "testing debug: listening on 127%.0%.0%.1:(%d+)"

---How the child is started; a spec replaces it. Same contract as `vim.system` with `stdout`/`stderr` callbacks.
---@type fun(argv: string[], opts: table, on_exit: fun(res: { code: integer, signal?: integer })): any
M.system = function(argv, opts, on_exit)
  return vim.system(argv, opts, on_exit)
end

---How dap.nvim is reached; a spec replaces it. nil when dap.nvim is not installed.
---@type fun(): table|nil
M.dap = function()
  local ok, dap = pcall(require, "dap")
  return ok and dap or nil
end

---The directory of osv on this editor's runtimepath, or nil.
---@return string|nil
function M.osv_dir()
  local hit = vim.api.nvim_get_runtime_file("lua/osv/init.lua", false)[1]
  if not hit then
    return nil
  end
  -- <dir>/lua/osv/init.lua -> <dir>
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(testing_paths.norm(hit))))
end

---The attach configuration of a port.
---@param port integer
---@return table
function M.config(port)
  return {
    type = "nlua",
    request = "attach",
    name = "testing.nvim --debug",
    host = "127.0.0.1",
    port = port,
  }
end

---Attach dap.nvim to the child on `port`.
---@param dap table
---@param port integer
function M.attach(dap, port)
  dap.adapters = dap.adapters or {}
  if dap.adapters.nlua == nil then
    dap.adapters.nlua = function(callback, config)
      callback({ type = "server", host = config.host or "127.0.0.1", port = config.port })
    end
  end
  dap.run(M.config(port))
end

---Start a debugged run.
---@param opts Testing.Child.Opts
---@param label string What runs, for the notification.
---@param on_done? fun(verdict: Testing.Child.Verdict) Default: the notification, the quickfix list, the diagnostics.
---@return boolean started
---@return string|nil err
function M.start(opts, label, on_done)
  local child = require("testing.bindings.child")
  local notify = require("testing.notify").get()
  local dap = M.dap()
  if not dap then
    return false, ":Testing debug needs nvim-dap (dap.nvim): it is not installed"
  end
  local osv = M.osv_dir()
  if not osv then
    return false,
      ":Testing debug needs osv (one-small-step-for-vimkind) on the runtimepath: it is not installed"
  end
  opts = vim.deepcopy(opts)
  opts.flags = opts.flags or {}
  local rtp = vim.list_slice(opts.flags.rtp or {}, 1)
  rtp[#rtp + 1] = osv
  opts.flags.rtp = rtp
  opts.flags.raw = vim.list_extend(vim.list_slice(opts.flags.raw or {}, 1), { "--debug" })
  opts.json = opts.json or (vim.fn.tempname() .. ".testing-ir.json")
  local argv, err = child.build_argv("run", opts)
  if err then
    return false, err
  end

  local out, errs = {}, {}
  local attached = false
  local pending = ""
  local function on_stderr(_, data)
    if not data then
      return
    end
    errs[#errs + 1] = data
    if attached then
      return
    end
    pending = pending .. data
    local port = pending:match(M.PATTERN)
    if port then
      attached = true
      pending = ""
      vim.schedule(function()
        local ok_attach, aerr = pcall(M.attach, dap, tonumber(port))
        if ok_attach then
          notify.info(("testing debug: attached on port %s (%s)"):format(port, label))
        else
          notify.error("testing debug: dap.nvim could not attach: " .. tostring(aerr))
        end
      end)
    end
  end
  local finish = on_done or function(verdict)
    child.show(verdict, "testing debug")
  end
  local t0 = vim.uv.hrtime()
  local ok, started = pcall(M.system, argv, {
    cwd = opts.root,
    text = true,
    stdout = function(_, data)
      if data then
        out[#out + 1] = data
      end
    end,
    stderr = on_stderr,
  }, function(res)
    vim.schedule(function()
      local verdict_ok, verdict = pcall(child.interpret, "run", {
        code = res.code,
        signal = res.signal,
        stdout = table.concat(out),
        stderr = table.concat(errs),
      }, opts)
      pcall(os.remove, opts.json)
      if not verdict_ok then
        verdict =
          { level = "error", message = "cannot read the result: " .. tostring(verdict), items = {} }
      end
      if not attached then
        verdict.message = "testing debug: the child never listened for a debugger\n"
          .. verdict.message
      end
      local announce = require("testing.bindings.announce")
      announce.done("run", opts.root, announce.of_run(res), t0)
      finish(verdict)
    end)
  end)
  if not ok then
    return false, tostring(started)
  end
  notify.info(("testing debug: %s waits for dap.nvim (%s)"):format(opts.root, label))
  return true
end

return M
