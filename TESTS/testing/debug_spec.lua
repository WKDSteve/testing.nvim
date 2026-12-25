-- TESTS/testing/debug_spec.lua -- `--debug` and `:Testing debug`: the option and what it refuses, the timeout guards
-- that install nothing while suspended, `testing.run.debug` (arguments bent, osv missing, the port line), the editor
-- side with a fake child and a fake dap.nvim (attach on the port line, the verdict at the end), and one real
-- round trip where osv is installed: the runner waits, a DAP client attaches, a breakpoint in a spec is hit.
---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, inject-field

-- The real round trip starts this runner as a process and talks to it over a local TCP port.
-- @cache-allow spawn network time outside
-- @timeout file=120000

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 400) .. ")"
    )
  end

  local args_mod = require("testing.args")
  local timeout = require("testing.run.timeout")
  local run_debug = require("testing.run.debug")
  local bdebug = require("testing.bindings.debug")

  -- ---------------------------------------------------------------- the option

  local a = assert(args_mod.parse({ "root", "--debug" }))
  eq(a.debug, true, "--debug alone: a free port")
  a = assert(args_mod.parse({ "root", "--debug=9000" }))
  eq(run_debug.port_of(a.debug), 9000, "--debug=<port>")
  local bad, why = args_mod.parse({ "root", "--debug=80" })
  eq(bad, nil, "a port below 1024 is refused")
  has(why, "1024", "and says the range")
  bad, why = args_mod.parse({ "root", "--debug", "--watch" })
  eq(bad, nil, "--debug with --watch is refused")
  has(why, "--debug", "and names it")
  bad = args_mod.parse({ "root", "--debug", "--isolated", "file" })
  eq(bad, nil, "--debug with a child per file is refused")
  bad = args_mod.parse({ "root", "--debug", "--jobs", "4" })
  eq(bad, nil, "--debug with jobs is refused")

  -- ---------------------------------------------------------------- suspended timeouts

  -- this spec itself runs under the runner's guard: compare with what is there before
  local hook_before, depth_before = { debug.gethook() }, timeout.depth()
  timeout.suspended = true
  local g = timeout.start({ file_ms = 1, case_ms = 1, label = "x" })
  eq({ debug.gethook() }, hook_before, "a suspended guard installs no hook")
  eq(timeout.depth(), depth_before, "and is not active")
  local fine = timeout.run_guarded(g, function()
    local t = vim.uv.hrtime()
    while vim.uv.hrtime() - t < 20e6 do
    end
    return true
  end)
  ok(fine, "a body past its deadline is not stopped")
  timeout.suspended = false
  local g2 = timeout.start({ file_ms = 60000, label = "y" })
  eq(timeout.depth(), depth_before + 1, "not suspended: the guard is active again")
  g2:stop()

  -- ---------------------------------------------------------------- testing.run.debug

  local bent = { isolated = "auto", jobs = 4, no_cache = false }
  local notes = run_debug.prepare(bent)
  eq(
    { bent.isolated, bent.jobs, bent.pool_size, bent.no_cache },
    { "none", 1, 0, true },
    "a debugged run: this process, one job, no pool, no cache"
  )
  eq(timeout.suspended, true, "and the timeouts are suspended")
  timeout.suspended = false
  ok(#notes == 2, "two notes say so: " .. vim.inspect(notes))

  local real_load, real_write = run_debug.load, run_debug.write
  local written = {}
  run_debug.write = function(s)
    written[#written + 1] = s
  end
  run_debug.load = function()
    return false, "module 'osv' not found"
  end
  local launched, lerr = run_debug.launch(nil)
  eq(launched, false, "without osv nothing starts")
  has(lerr, "--rtp", "and the error says how to pass it")
  run_debug.load = function()
    return true,
      {
        launch = function()
          error("Vim:Failed to start server: invalid argument", 0)
        end,
      }
  end
  launched, lerr = run_debug.launch(nil)
  eq(launched, false, "a server that cannot listen: nothing starts")
  has(lerr, "XDG_RUNTIME_DIR", "and the error names the likely cause")

  local seen_opts
  run_debug.load = function()
    return true,
      {
        launch = function(o)
          seen_opts = o
          print("osv", "says", 1)
          print("Server started on port 4711")
          return { host = o.host, port = 4711 }
        end,
      }
  end
  local outer_print, printed = print, {}
  local function recorder(...)
    printed[#printed + 1] = table.concat(vim.tbl_map(tostring, { ... }), " ")
  end
  _G.print = recorder
  local ok_launch, launch_err = pcall(run_debug.launch, nil)
  local wrapped_print = print
  _G.print = outer_print
  if not ok_launch then
    error(launch_err, 0)
  end
  eq(printed, { "osv says 1" }, "other prints still reach print, the port line does not")
  ok(wrapped_print == recorder, "print is restored after the launch")
  written = {}
  launched = run_debug.launch(nil)
  eq(launched, true, "with osv it starts")
  eq(seen_opts.host, "127.0.0.1", "on 127.0.0.1 only")
  eq(seen_opts.blocking, true, "and waits for the debugger")
  eq(written, { "testing debug: listening on 127.0.0.1:4711\n" }, "the port goes to stderr once")
  ok(print ~= nil and written[2] == nil, "print is back afterwards")
  ok(type(run_debug.server) == "table", "the launched osv is kept for finish")

  -- finish: osv says terminated/exited through its helper, whose stop waits so the two events get out
  local stops, waited = 0, nil
  run_debug.server = {
    stop = function()
      stops = stops + 1
      local t = vim.uv.hrtime()
      pcall(vim.fn.jobstop, -1)
      waited = (vim.uv.hrtime() - t) / 1e6
    end,
  }
  local real_ms = run_debug.FINISH_MS
  run_debug.FINISH_MS = 60
  eq(run_debug.finish(), true, "finish stops a launched server")
  run_debug.FINISH_MS = real_ms
  eq(stops, 1, "once")
  ok(
    waited ~= nil and waited >= 50,
    "the helper is stopped only after a wait: " .. tostring(waited)
  )
  local t0 = vim.uv.hrtime()
  pcall(vim.fn.jobstop, -1)
  ok((vim.uv.hrtime() - t0) / 1e6 < 50, "jobstop is itself again afterwards")
  eq(run_debug.finish(), false, "a second finish does nothing")
  run_debug.load, run_debug.write = real_load, real_write

  -- ---------------------------------------------------------------- :Testing debug (fake child, fake dap)

  local real_system, real_dap, real_osv = bdebug.system, bdebug.dap, bdebug.osv_dir
  local real_notify = vim.notify
  vim.notify = function() end
  local runs, dap_calls = {}, {}
  local fake_dap = {
    adapters = {},
    run = function(config)
      dap_calls[#dap_calls + 1] = config
    end,
  }
  bdebug.dap = function()
    return fake_dap
  end
  bdebug.osv_dir = function()
    return "/osv"
  end
  bdebug.system = function(argv, opts, on_exit)
    runs[#runs + 1] = { argv = argv, opts = opts, on_exit = on_exit }
    return {}
  end
  local verdicts = {}
  local ok_editor, eerr = pcall(function()
    local started = bdebug.start(
      { root = "/p", flags = { file = { "TESTS/a_spec.lua" } } },
      "it x",
      function(v)
        verdicts[#verdicts + 1] = v
      end
    )
    ok(started, "the debugged run starts")
    local argv = runs[1].argv
    ok(vim.tbl_contains(argv, "--debug"), "with --debug: " .. vim.inspect(argv))
    ok(vim.tbl_contains(argv, "--rtp=/osv"), "and osv on its runtimepath")
    ok(vim.tbl_contains(argv, "--file=TESTS/a_spec.lua"), "for the file")
    eq(runs[1].opts.timeout, nil, "without a timeout")
    -- the port line arrives in two pieces
    runs[1].opts.stderr(nil, "testing debug: listening on 127.0.")
    runs[1].opts.stderr(nil, "0.1:5123\n")
    ok(
      vim.wait(1000, function()
        return #dap_calls == 1
      end),
      "dap.nvim attaches when the line is complete"
    )
    eq(dap_calls[1], {
      type = "nlua",
      request = "attach",
      name = "testing.nvim --debug",
      host = "127.0.0.1",
      port = 5123,
    }, "to the nlua adapter on that port")
    eq(type(fake_dap.adapters.nlua), "function", "an adapter nlua is set where none was")
    runs[1].opts.stderr(nil, "testing debug: listening on 127.0.0.1:6000\n")
    vim.wait(50)
    eq(#dap_calls, 1, "it attaches once")
    runs[1].on_exit({ code = 3 })
    ok(
      vim.wait(1000, function()
        return #verdicts == 1
      end),
      "the verdict comes when the child ends"
    )
    eq(verdicts[1].level, "error", "exit 3 is an error")

    -- a user adapter is kept
    local mine = function() end
    fake_dap.adapters.nlua = mine
    bdebug.start({ root = "/p", flags = {} }, "file", function() end)
    runs[2].opts.stderr(nil, "testing debug: listening on 127.0.0.1:5200\n")
    vim.wait(1000, function()
      return #dap_calls == 2
    end)
    ok(fake_dap.adapters.nlua == mine, "the user's nlua adapter is kept")

    bdebug.dap = function()
      return nil
    end
    local refused, rerr = bdebug.start({ root = "/p" }, "x")
    eq(refused, false, "without dap.nvim nothing starts")
    has(rerr, "nvim-dap", "and says what is missing")
    bdebug.dap = function()
      return fake_dap
    end
    bdebug.osv_dir = function()
      return nil
    end
    refused, rerr = bdebug.start({ root = "/p" }, "x")
    eq(refused, false, "without osv nothing starts")
    has(rerr, "osv", "and says what is missing")
  end)
  bdebug.system, bdebug.dap, bdebug.osv_dir = real_system, real_dap, real_osv
  vim.notify = real_notify
  if not ok_editor then
    error(eerr, 0)
  end

  -- ---------------------------------------------------------------- the real round trip (needs osv)

  local function find_osv()
    local candidates = {
      os.getenv("TESTING_OSV_DIR"),
      os.getenv("LOCALAPPDATA")
        and (os.getenv("LOCALAPPDATA") .. "/nvim-data/lazy/one-small-step-for-vimkind"),
      os.getenv("HOME")
        and (os.getenv("HOME") .. "/.local/share/nvim/lazy/one-small-step-for-vimkind"),
    }
    for _, dir in pairs(candidates) do
      if dir and vim.uv.fs_stat(dir .. "/lua/osv/init.lua") then
        return vim.fs.normalize(dir)
      end
    end
    return nil
  end
  local osv_dir = find_osv()
  if not osv_dir then
    print("n/a  osv (one-small-step-for-vimkind) is not installed here (TESTING_OSV_DIR names it)")
    return
  end

  local this = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
  local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(this))))
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-debug"
  vim.fn.mkdir(tmp .. "/TESTS", "p")
  -- a breakpoint is set on the file by the name the running code has, whose folders are resolved: the client asks the
  -- same way (the temp folder is reached through a link on macOS)
  tmp = vim.fs.normalize(assert(vim.uv.fs_realpath(tmp)))
  local spec = tmp .. "/TESTS/x_spec.lua"
  vim.fn.writefile({
    "return function(H)",
    "  local a = 1",
    "  local b = a + 1",
    "  H.ok(b == 2, 'two')",
    "end",
  }, spec)

  local errs, port = {}, nil
  local proc = vim.system({
    vim.v.progpath,
    "-n",
    "-i",
    "NONE",
    "--headless",
    "-u",
    "NONE",
    "-l",
    repo .. "/scripts/testing.lua",
    tmp,
    "--debug",
    "--rtp=" .. osv_dir,
    "--no-timings",
  }, {
    cwd = tmp,
    text = true,
    env = { CI = "true" },
    stderr = function(_, data)
      if data then
        errs[#errs + 1] = data
        port = port or tonumber(table.concat(errs):match(bdebug.PATTERN))
      end
    end,
  })
  local finished
  local ok_trip, terr = pcall(function()
    ok(
      vim.wait(30000, function()
        return port ~= nil
      end, 20),
      "the runner names its port: " .. table.concat(errs)
    )
    -- the DAP client is a process of its own: the network stays out of this editor
    local client = vim
      .system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        vim.fs.dirname(this) .. "/dap_client.lua",
        tostring(port),
        spec,
        "3",
      }, { text = true })
      :wait(60000)
    local reason, line, path = (client.stdout or ""):match("STOPPED (%S+) (%S+) (.-)%s*$")
    eq(
      reason,
      "breakpoint",
      "the run stops at a breakpoint: " .. (client.stdout or "") .. table.concat(errs)
    )
    eq(line, "3", "on the line of the breakpoint")
    has(vim.fs.normalize(path or ""), "x_spec.lua", "in the spec")
    finished = proc:wait(60000)
    eq(finished.code, 0, "the run goes on and is green: " .. table.concat(errs))
  end)
  if not finished then
    pcall(proc.kill, proc, 9)
  end
  vim.fn.delete(tmp, "rf")
  if not ok_trip then
    error(terr, 0)
  end
end
