-- TESTS/testing/sheet_prepare_spec.lua -- when a sheet touches the machine (testing.sheet.session `prepare`, `close`):
-- a sheet that `requires` or its live gate skips saves no clipboard and lists no windows; one that runs saves before its
-- `setup`; the old content comes back when the time limit of the case ends the run; the helper programs start outside
-- the guard of the suite and are killed when the wait for them is cut short. Stand-ins only: neither the clipboard nor
-- a window of the machine is touched, no PowerShell starts.
-- @cache-allow time processes spawn
---@diagnostic disable: missing-fields, need-check-nil, duplicate-set-field

return function(H)
  local eq, ok = H.eq, H.ok
  local sheet = require("testing.sheet")
  local session_mod = require("testing.sheet.session")
  local timeout = require("testing.run.timeout")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-prepare"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write([[
vim.o.swapfile = false
package.preload.prep_demo = function()
  return { setup = function(o) vim.fn.writefile({}, o.marker) end }
end
]])
  f:close()
  local marker = root .. "/setup-ran"
  local function none() end

  local calls
  ---@param restore_ms? integer How long the clipboard takes to put its content back.
  local function clip(restore_ms)
    local B = { state = "mine" }
    function B.save()
      calls[#calls + 1] = vim.uv.fs_stat(marker) and "save after setup" or "save"
      B.kept = B.state
    end
    function B.restore()
      if restore_ms then
        vim.wait(restore_ms)
      end
      calls[#calls + 1] = "restore"
      B.state = B.kept
    end
    function B.set(what)
      calls[#calls + 1] = "set"
      B.state = what.text
    end
    function B.read()
      return B.state
    end
    return B
  end
  local function desk()
    return {
      list = function()
        calls[#calls + 1] = vim.uv.fs_stat(marker) and "list after setup" or "list"
        return {}
      end,
      close = none,
      stop = none,
    }
  end
  local STEPS = {
    { copy = "of the sheet" },
    { window = "x", process = { "p" }, timeout = 1 },
  }
  local function valid(fields)
    local s, err = sheet.validate(vim.tbl_extend("force", {
      id = "prep.s",
      title = "the machine",
      engine = "rpc",
      clipboard = "real",
      -- each target of a multi sheet has its own
      sizes = fields.engine ~= "multi" and { { rows = 12, cols = 50 } } or nil,
      steps = STEPS,
    }, fields))
    return assert(s, err)
  end
  local function run(s, more)
    calls = {}
    return sheet.run(
      s,
      vim.tbl_extend("force", {
        root = root,
        ci = true,
        getenv = none,
        clipboard_backend = clip(),
        windows_backend = desk(),
      }, more or {})
    )
  end

  -- 1. a skipped sheet touches nothing ----------------------------------------------------------------------------------
  local r = run(valid({ requires = { { lua = "false", reason = "not here" } } }))
  eq(r.status, "skip", "requires is not met: " .. table.concat(r.failures, "; "))
  eq(r.skipped, "not here", "its reason")
  eq(calls, {}, "requires is not met: no clipboard, no windows")

  local LIVE = { hosts = { "example.test" }, cost = "nothing" }
  for _, engine in ipairs({ "rpc", "browser" }) do
    r = run(valid({
      engine = engine,
      live = LIVE,
      steps = engine == "browser" and { STEPS[1] } or STEPS,
    }))
    eq(r.status, "skip", engine .. ": a live sheet without --live")
    eq(calls, {}, engine .. ": a live sheet without --live: no clipboard, no windows")
  end

  -- both ways a sheet of a repo runs: its case in the suite (`sheet.check`: `sheet.run` and a line about a skip) and
  -- `testing sheets run --all`. They take the backends of the machine, which are replaced here
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local path = root .. "/TESTS/sheets/live.sheet.lua"
  local sf = assert(io.open(path, "wb"))
  sf:write([[return {
  id = "prep.live",
  title = "a live sheet with the real clipboard",
  engine = "rpc",
  clipboard = "real",
  live = { hosts = { "example.test" }, cost = "nothing" },
  steps = { { copy = "of the sheet" } },
}]])
  sf:close()
  local clipboard = require("testing.sheet.clipboard")
  local gate, backend, keep_home = clipboard.gate, clipboard.backend, clipboard.keep_home
  clipboard.keep_home = function()
    return root .. "/kept"
  end
  clipboard.gate = none
  clipboard.backend = function()
    return clip()
  end
  local lines = {}
  local function sheets_run(...)
    calls, lines = {}, {}
    local function line(l)
      lines[#lines + 1] = l
    end
    return require("testing.sheet.run").main(
      { "--all", "--root", root, ... },
      { out = line, err = line },
      { getenv = none, trust_check = none, state_dir = root .. "/state" }
    )
  end
  local fine_ways, ways_err = pcall(function()
    local code = sheets_run()
    local said = table.concat(lines, "\n")
    eq(code, 0, "sheets run --all: " .. said)
    ok(said:find("prep.live: skip", 1, true) ~= nil, "sheets run --all: a skip: " .. said)
    eq(calls, {}, "sheets run --all without --live: no clipboard")
    sheets_run("--live")
    eq(calls, {}, "sheets run --all --live without --real-desktop: no clipboard")
    sheets_run("--live", "--real-desktop")
    eq(
      calls,
      { "save", "set", "restore" },
      "sheets run --all --live uses it: " .. table.concat(lines, "\n")
    )
    calls = {}
    sheet.run(assert(sheet.load(path)), { root = root })
    eq(calls, {}, "the case of the suite: no clipboard")
    calls = {}
    sheet.run(
      assert(sheet.load(path)),
      { root = root, live = true, real_desktop = true, getenv = none }
    )
    eq(calls, { "save", "set", "restore" }, "... which reaches it when the sheet runs")
  end)
  clipboard.gate, clipboard.backend, clipboard.keep_home = gate, backend, keep_home
  ok(fine_ways, "both ways ran: " .. tostring(ways_err))

  -- a multi sheet: the target with `requires` opens first, whatever its name
  local opened = {}
  local function target(name, answer)
    return {
      open_size = function()
        opened[#opened + 1] = name
        return answer
      end,
      run = function()
        return {}
      end,
      close_size = none,
      close = none,
    }
  end
  local multi = valid({
    engine = "multi",
    requires = { { lua = "false", reason = "not here" } },
    targets = { a = { engine = "browser" }, b = { engine = "rpc" } },
  })
  r = run(multi, { drivers = { a = target("a"), b = target("b", { skip = "not here" }) } })
  eq({ r.status, opened }, { "skip", { "b" } }, "multi: the target that may skip opens first")
  eq(calls, {}, "multi: no clipboard, no windows")

  -- 2. a sheet that runs: before its setup ------------------------------------------------------------------------------
  local setup = { module = "prep_demo", opts = { marker = marker } }
  for _, c in ipairs({
    { "without requires", nil },
    { "with requires met", { { lua = "true", reason = "never" } } },
  }) do
    os.remove(marker)
    r = run(valid({ requires = c[2], setup = setup, steps = { STEPS[1] } }))
    eq(r.status, "pass", c[1] .. ": " .. table.concat(r.failures, "; "))
    ok(vim.uv.fs_stat(marker) ~= nil, c[1] .. ": the setup ran")
    eq(calls, { "save", "set", "restore" }, c[1] .. ": saved before the setup, put back")
    os.remove(marker)
    run(valid({ requires = c[2], setup = setup, steps = { STEPS[2] } }))
    eq(calls[1], "list", c[1] .. ": the windows are listed before the setup")
  end
  os.remove(marker)

  -- a clipboard that cannot be saved ends the run at the first size
  local broken = clip()
  broken.save = function()
    calls[#calls + 1] = "save"
    return "locked"
  end
  local two = { { rows = 12, cols = 50 }, { rows = 13, cols = 50 } }
  r = run(
    valid({ sizes = two, requires = { { lua = "true", reason = "never" } } }),
    { clipboard_backend = broken }
  )
  eq(r.failures, { "the clipboard could not be saved, nothing ran: locked" }, "said once")
  eq(calls, { "save" }, "asked once, nothing set, nothing put back")

  -- 3. the time limit of a case -----------------------------------------------------------------------------------------
  local endless = valid({
    engine = "multi",
    targets = { a = { engine = "rpc" } },
    steps = {
      { copy = "of the sheet" },
      { clipboard = "text", match = "^never$", timeout = 20000 },
    },
  })
  for _, limit in ipairs({ "case_ms", "file_ms" }) do
    calls = {}
    -- slower than a check of the limit: a deadline that stays armed would end the putting back too
    local mine = clip(60)
    local guard = timeout.start({ label = "prep", [limit] = 300 })
    local done, err = timeout.run_guarded(guard, function()
      return sheet.run(endless, {
        root = root,
        getenv = none,
        clipboard_backend = mine,
        drivers = { a = target("a") },
      })
    end)
    ok(
      not done and timeout.is_timeout(err),
      limit .. ": the limit still ends the case: " .. tostring(err)
    )
    eq(calls, { "save", "set", "restore" }, limit .. ": the clipboard is put back")
    eq(mine.state, "mine", limit .. ": with what it held")
  end

  -- the limit comes early enough to put the clipboard back before the process of the file is killed, and only while a
  -- sheet holds it
  local now = 0
  local g = timeout.start({
    label = "prep",
    case_ms = 60000,
    file_ms = 10000,
    clock = function()
      return now
    end,
  })
  timeout.run_guarded(g, function()
    calls = {}
    local held = session_mod.open(endless, {
      root = root,
      getenv = none,
      clipboard_backend = clip(),
      drivers = { a = target("a") },
    })
    eq(
      { g.case_deadline, g.file_deadline },
      { 60000, 10000 },
      "not held yet: the limits as they are"
    )
    held:peek()
    eq({ g.case_deadline, g.file_deadline }, { 52000, 5000 }, "held: 8 s earlier, at most the half")
    held:close()
    eq({ g.case_deadline, g.file_deadline }, { 60000, 10000 }, "given back: the limits are back")
    -- one that has fired stays: the case is over, the file is not run on
    local release = timeout.reserve(8000)
    now = 5000
    pcall(vim.wait, 1)
    release()
    eq({ g.fired_file, g.file_deadline }, { true, 5000 }, "a limit that has passed stays passed")
    now = 0
    g.file_deadline = nil
  end)

  -- a step that raises for another reason: the same
  calls = {}
  local mine = clip()
  mine.read = function()
    error("boom", 0)
  end
  local fine, why = pcall(sheet.run, endless, {
    root = root,
    getenv = none,
    clipboard_backend = mine,
    drivers = { a = target("a") },
  })
  eq({ fine, why }, { false, "boom" }, "the error goes on")
  eq(mine.state, "mine", "after an error: the old content")

  -- `testing perf` opens its sessions itself: the same
  vim.fn.mkdir(root .. "/perf/TESTS/sheets", "p")
  local pf = assert(io.open(root .. "/perf/TESTS/sheets/p.sheet.lua", "wb"))
  pf:write('return { id = "prep.perf", title = "t", steps = { { lua = "return 1" } } }')
  pf:close()
  ---@param restore? fun(): string|nil
  ---@return boolean fine, string why
  local function perf_raises(restore)
    calls = {}
    mine = clip()
    mine.read = function()
      error("boom", 0)
    end
    mine.restore = restore
        and function()
          calls[#calls + 1] = "restore"
          return restore()
        end
      or mine.restore
    local done, err = pcall(require("testing.perf.run").run_root, root .. "/perf", {
      dir = root .. "/perfdir",
      settle_ms = 0,
      lib_root = root .. "/nolib",
      tree = {
        count = function()
          return 0
        end,
        done = true,
      },
      session = {
        open = function()
          return session_mod.open(endless, {
            root = root,
            getenv = none,
            clipboard_backend = mine,
            drivers = { a = target("a") },
          })
        end,
      },
    })
    return done, tostring(err)
  end
  local perf_fine, said = perf_raises()
  eq({ perf_fine, said }, { false, "boom" }, "perf: the error goes on")
  eq({ calls, mine.state }, { { "save", "set", "restore" }, "mine" }, "perf: the old content")

  -- the clipboard does not take it back: tried twice, the content stays, and the error of the run says where
  local function locked()
    return "locked"
  end
  local function kept_in(text)
    return tostring(text):match("what it held lies in (.-) %(deleted after 7 days%)")
  end
  perf_fine, said = perf_raises(locked)
  eq(calls, { "save", "set", "restore", "restore" }, "tried twice")
  ok(
    not perf_fine and vim.startswith(said, "boom\n"),
    "perf: the first line is the error: " .. said
  )
  ok(vim.fn.isdirectory(kept_in(said) or "") == 1, "perf: the folder is there: " .. said)
  mine = clip()
  mine.restore = locked
  mine.read = function()
    error("boom", 0)
  end
  fine, why = pcall(sheet.run, endless, {
    root = root,
    getenv = none,
    clipboard_backend = mine,
    drivers = { a = target("a") },
  })
  ok(
    not fine and vim.fn.isdirectory(kept_in(why) or "") == 1,
    "sheet.run: the same: " .. tostring(why)
  )

  -- the folder itself
  local keep = root .. "/kept-by-user"
  local tries, seen = 0, ""
  local function saved(restore)
    local c = clipboard.new({
      keep_in = keep,
      backend = {
        save = function(dir)
          seen = dir
          vim.fn.writefile({ "mine" }, dir .. "/text")
        end,
        restore = function()
          tries = tries + 1
          return restore()
        end,
      },
    })
    tries = 0
    eq(c:save(), nil, "kept")
    return c:restore()
  end
  eq({ saved(none), vim.fn.isdirectory(seen) }, { nil, 0 }, "back: the folder is deleted")
  local half = clipboard.new({
    keep_in = keep,
    backend = {
      save = function(dir)
        seen = dir
        error("limit", 0)
      end,
    },
  })
  eq({ pcall(half.save, half) }, { false, "limit" }, "a limit in the middle of the saving goes on")
  eq({ vim.fn.isdirectory(seen), half:restore() }, { 0, nil }, "... and leaves nothing")
  local first = true
  local back = saved(function()
    if first then
      first = false
      return "locked"
    end
  end)
  eq({ back, tries, vim.fn.isdirectory(seen) }, { nil, 2, 0 }, "the second try puts it back")
  back = saved(function()
    error("gone", 0)
  end)
  eq({ tries, kept_in(back) }, { 2, seen }, "a backend that raises: the same")
  eq(vim.fn.readfile(seen .. "/text"), { "mine" }, "... with the content")
  local left = seen
  local old = ("%s/clip-%d-1-1"):format(keep, os.time() - 8 * 86400)
  vim.fn.mkdir(old, "p")
  vim.fn.mkdir(keep .. "/of-somebody", "p")
  saved(none)
  eq({
    vim.fn.isdirectory(left),
    vim.fn.isdirectory(old),
    vim.fn.isdirectory(keep .. "/of-somebody"),
  }, { 1, 0, 1 }, "after 7 days it is deleted, and nothing else")
  local vars = { XDG_STATE_HOME = vim.fn.tempname() .. "/state", TEMP = vim.uv.os_tmpdir() }
  eq(
    clipboard.keep_home(function(name)
      return vars[name]
    end, "/home/x"),
    "/home/x/.local/state/testing/clipboard-kept",
    "a throwaway state folder is not the place"
  )

  -- `close` itself, called while a deadline is over
  calls = {}
  mine = clip(60)
  local session = session_mod.open(endless, {
    root = root,
    getenv = none,
    clipboard_backend = mine,
    drivers = { a = target("a") },
  })
  session:step()
  eq(mine.state, "of the sheet", "the step wrote it")
  local guard = timeout.start({ label = "prep", file_ms = 1 })
  timeout.run_guarded(guard, function()
    pcall(vim.wait, 20)
    session:close()
  end)
  eq(mine.state, "mine", "closed after the deadline: the old content")

  -- 4. the helper programs and the guard of a suite ---------------------------------------------------------------------
  local real_system = vim.system
  -- the names as they are written, whichever lib.nvim answers (planted_program_spec has the lookup)
  local real_start_argv = package.loaded["testing.start_argv"]
  package.loaded["testing.start_argv"] = function(argv)
    return argv
  end
  local started, killed = {}, 0
  ---@param wait fun(): table
  local function stub(wait)
    started, killed = {}, 0
    vim.system = function(argv, o)
      started[#started + 1] = argv[1]
      return {
        wait = wait,
        write = function(_, data)
          if data then
            o.stdout(nil, "end 0\n")
          end
        end,
        is_closing = function()
          return false
        end,
        kill = function()
          killed = killed + 1
        end,
      }
    end
  end
  local powershell = require("testing.sheet.powershell")
  local linux = require("testing.sheet.clipboard_linux")
  local xclip = linux.backend({
    getenv = function(name)
      return name == "DISPLAY" and ":0" or nil
    end,
    executable = function(name)
      return name == "xclip"
    end,
  })
  local uses = {
    {
      "one call",
      "powershell.exe",
      function()
        return powershell.run("clipboard", {}, "save")
      end,
    },
    {
      "the server",
      "powershell.exe",
      function()
        return powershell.serve("windows"):ask("list", "look")
      end,
    },
    {
      "a tool of Linux",
      "xclip",
      function()
        return xclip.read("text")
      end,
    },
  }
  -- (a fixture has a module of this name too)
  local guards = require("testing.guard") --[[@as table]]
  for _, u in ipairs(uses) do
    stub(function()
      return { code = 0, signal = 0, stdout = "", stderr = "" }
    end)
    local stubbed = vim.system
    local h = guards.install({ guards = { process_net = { mode = "error" } } })
    h:begin_case({ id = "prep", name = "prep" })
    local blocked = not pcall(vim.system, { "powershell.exe" })
    local n = #started
    local went, got = pcall(u[3])
    h:end_case()
    h:uninstall()
    ok(blocked, u[1] .. ": the guard is on, a case may not start it")
    ok(went and got ~= nil or u[2] == "xclip" and went, u[1] .. ": let through: " .. tostring(got))
    eq({ n, started[1] }, { 0, u[2] }, u[1] .. ": the helper started")
    ok(vim.system == stubbed, u[1] .. ": the guard is off again")
    vim.system = real_system
  end

  -- a wait that is cut short ends the helper: it would write the clipboard after the old content is back
  for _, u in ipairs({ uses[1], uses[3] }) do
    stub(function()
      error(timeout.MARKER .. " cut short", 0)
    end)
    local went, got = pcall(u[3])
    vim.system = real_system
    ok(not went and timeout.is_timeout(got), u[1] .. ": the limit goes on: " .. tostring(got))
    eq(killed, 1, u[1] .. ": the helper is killed")
  end
  package.loaded["testing.start_argv"] = real_start_argv
  vim.fn.delete(root, "rf")
end
