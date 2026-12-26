-- TESTS/testing/sheet_fakes_spec.lua -- `fakes = { ... }` in an rpc sheet: the child finds recording stand-ins
-- (`testing.fake_programs`) first on its PATH, a step reads the calls through `TESTING_FAKES`, and the field is
-- checked (rpc only, program names, no duplicates).
-- @cache-allow spawn
-- (it starts child editors)
---@diagnostic disable: missing-fields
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
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")
  local function sheet_of(fields)
    return vim.tbl_extend("force", {
      id = "f.sheet",
      minit = S.minit,
      title = "fakes",
      sizes = { { rows = 10, cols = 40 } },
      steps = { { expect = "true" } },
    }, fields)
  end

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  ok(sheet.validate(sheet_of({ fakes = { "open", "xdg-open" } })) ~= nil, "fakes load")
  local function refused(fields, needle, msg)
    local s, err = sheet.validate(sheet_of(fields))
    ok(s == nil, msg .. ": refused")
    has(err, needle, msg)
  end
  refused({ fakes = {} }, "a list of 1 to", "an empty list")
  refused({ fakes = "open" }, "fakes must be a table", "not a list")
  refused({ fakes = { "../open" } }, "fakes[1]: a program name", "a path")
  refused({ fakes = { "open.cmd" } }, "fakes[1]: a program name", "an extension")
  refused({ fakes = { ".exe" } }, "fakes[1]: a program name", "only an extension")
  refused({ fakes = { "a/b.exe" } }, "fakes[1]: a program name", "a path with .exe")
  ok(
    sheet.validate(sheet_of({ fakes = { "powershell.exe", "explorer.exe" } })) ~= nil,
    ".exe is allowed: what WSL calls through Windows interop"
  )
  refused({ fakes = { "open", "open" } }, "fakes[2]: open twice", "twice")
  refused(
    { fakes = { "open" }, engine = "manual", manual = { "look" }, steps = {} },
    "fakes belongs to an rpc sheet",
    "a manual sheet"
  )

  -- names with an answer, alone and mixed with plain names
  ok(sheet.validate(sheet_of({ fakes = { tmux = { stdout = "3.4" } } })) ~= nil, "a map loads")
  ok(sheet.validate(sheet_of({
    fakes = {
      "xdg-open",
      tmux = { stdout = "WezTerm 2024", stderr = "", exit_code = 255, sleep_ms = 60000 },
      ["powershell.exe"] = {},
    },
  })) ~= nil, "both forms mixed")
  refused({ fakes = { ["../tmux"] = {} } }, 'fakes["../tmux"]: a program name', "a path as a key")
  refused({ fakes = { "tmux", tmux = {} } }, 'fakes["tmux"]: tmux twice', "in both forms")
  refused(
    { fakes = { tmux = "3.4" } },
    'fakes["tmux"]: a table with stdout',
    "an answer that is no table"
  )
  refused(
    { fakes = { tmux = { stdin = true } } },
    'fakes["tmux"]: unknown field stdin (stdout, stderr, exit_code, sleep_ms)',
    "a field no sheet has"
  )
  refused({ fakes = { tmux = { stdout = 3 } } }, 'fakes["tmux"].stdout: a text', "stdout")
  refused(
    { fakes = { tmux = { exit_code = 256 } } },
    'fakes["tmux"].exit_code: a whole number',
    "code"
  )
  refused(
    { fakes = { tmux = { exit_code = 1.5 } } },
    'fakes["tmux"].exit_code: a whole number',
    "half"
  )
  refused({ fakes = { tmux = { sleep_ms = 60001 } } }, "from 1 to 60000", "too long")
  refused({ fakes = { [2] = "open" } }, "a list of 1 to", "a list with a hole")
  refused(
    { fakes = { "a", "b", "c", "d", "e", "f", "g", h = {}, i = {} } },
    "a list of 1 to 8",
    "nine, counted over both forms"
  )

  -- a stand-in for `powershell` brings one for `pwsh`, with the same answer; `pwsh = false` keeps the real one
  local programs = require("testing.fake_programs")
  local answer = { stdout = "7" }
  eq(
    programs.with_pwsh({ powershell = answer, "xdg-open" }, true),
    { powershell = answer, pwsh = answer, ["xdg-open"] = {} },
    "pwsh answers as powershell does"
  )
  eq(
    programs.with_pwsh({ "powershell.exe" }, false),
    { ["powershell.exe"] = {}, ["pwsh.exe"] = {} },
    "what WSL calls"
  )
  eq(
    programs.with_pwsh({ "powershell", "pwsh.exe" }, true),
    { powershell = {}, pwsh = {}, ["pwsh.exe"] = {} },
    "a pwsh.exe for WSL does not catch a bare pwsh"
  )
  eq(programs.with_pwsh({ "powershell" }, false), { powershell = {} }, "not without Windows")
  eq(programs.with_pwsh({ "powershell", pwsh = false }, true), { powershell = {} }, "real pwsh")
  eq(
    programs.with_pwsh({ "powershell", pwsh = { exit_code = 1 } }, true),
    { powershell = {}, pwsh = { exit_code = 1 } },
    "an answer of its own stays"
  )
  ok(sheet.validate(sheet_of({ fakes = { "powershell", pwsh = false } })) ~= nil, "opt-out loads")
  ok(sheet.validate(sheet_of({
    fakes = { "a", "b", "c", "d", "e", "f", "g", "powershell", pwsh = false },
  })) ~= nil, "neither the opt-out nor the pwsh that comes along counts")
  refused({ fakes = { pwsh = false } }, "a list of 1 to", "nothing but the opt-out")
  local run = require("testing.perf.run")
  eq(
    { run.split_fakes({ "powershell", pwsh = false }, nil) },
    { { "powershell", pwsh = false }, {} },
    "perf keeps the opt-out"
  )
  eq(
    { run.split_fakes({ "powershell" }, { "pwsh" }) },
    { { "powershell", pwsh = false }, { "pwsh" } },
    "--real pwsh"
  )

  -- 2. a real child calls the stand-in --------------------------------------------------------------------------------
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-fakes"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local s = assert(sheet.validate(sheet_of({
    fakes = { "xdg-open" },
    steps = {
      {
        lua = "_G.fake_code = vim.system({ 'xdg-open', 'https://example.test/a b' }, { text = true }):wait(10000).code",
      },
      { expect = "_G.fake_code == 0", note = "the stand-in ran" },
      {
        expect = "vim.deep_equal(require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'xdg-open')[1].argv, "
          .. "{ 'https://example.test/a b' })",
        note = "the call was recorded with its argument",
      },
      {
        expect = "#require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'open') == 0",
        note = "nothing else",
      },
    },
  })))
  local res = sheet.run(s, { root = root, ci = true })
  eq(
    { res.status, res.failures },
    { "pass", {} },
    "the child found the stand-in and the step read the call"
  )

  -- on Windows the child that stands in for powershell catches `pwsh` too, under that name
  if require("testing.platform").is_windows() then
    local ps = assert(sheet.validate(sheet_of({
      fakes = { "powershell" },
      steps = {
        {
          lua = "_G.fake_code = vim.system({ 'pwsh', '-NoProfile', '-Command', 'exit 3' }, { text = true }):wait(10000).code",
        },
        {
          expect = "_G.fake_code == 0 and #require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'pwsh') == 1",
          note = "pwsh was the stand-in, not the real one",
        },
      },
    })))
    local got = sheet.run(ps, { root = root, ci = true })
    eq({ got.status, got.failures }, { "pass", {} }, "pwsh is faked with powershell")
  end

  -- a name with .exe is a stand-in like any other (WSL calls Windows programs through interop as `powershell.exe`),
  -- and a call of `<name>.exe` reaches the stand-in of the bare name on every system (`testing.fake_redirect`: on
  -- Windows the call does not look for a `.cmd`, and cmd.exe would run the part of an argument after `&`)
  local exe = assert(sheet.validate(sheet_of({
    fakes = { "powershell.exe", "tfopen", "tfmark" },
    steps = {
      {
        lua = "_G.fake_code = vim.system({ 'powershell.exe', '-File', 'x.ps1' }, { text = true }):wait(10000).code",
      },
      {
        expect = "_G.fake_code == 0 and vim.deep_equal(require('testing.fake_programs').read(vim.env.TESTING_FAKES, "
          .. "'powershell.exe')[1].argv, { '-File', 'x.ps1' })",
        note = "powershell.exe was the stand-in",
      },
      {
        lua = "_G.fake_code = vim.system({ 'tfopen.exe', 'http://x.test/?a=1&tfmark=1', 'b|c' }):wait(10000).code",
      },
      {
        expect = "_G.fake_code == 0 and vim.deep_equal(require('testing.fake_programs').read(vim.env.TESTING_FAKES, "
          .. "'tfopen')[1].argv, { 'http://x.test/?a=1&tfmark=1', 'b|c' })",
        note = "tfopen.exe reached the stand-in of tfopen, its arguments whole",
      },
      {
        expect = "#require('testing.fake_programs').read(vim.env.TESTING_FAKES, 'tfmark') == 0",
        note = "no part of an argument ran as a command",
      },
    },
  })))
  local rexe = sheet.run(exe, { root = root, ci = true })
  eq(
    { rexe.status, rexe.failures },
    { "pass", {} },
    "a .exe call and an argument with & reach the stand-in"
  )

  -- what a stand-in answers: its output, its exit code, and one that is still running while the sheet looks
  local answers = assert(sheet.validate(sheet_of({
    fakes = {
      "tfopen",
      tfver = { stdout = "WezTerm 2024 'x' 100%\nzwei", stderr = "warn", exit_code = 7 },
      tfslow = { stdout = "up\n", sleep_ms = 60000 },
    },
    steps = {
      { lua = "_G.r = vim.system({ 'tfver', '-V' }, { text = true }):wait(10000)" },
      {
        expect = [[_G.r.code == 7 and _G.r.stdout == "WezTerm 2024 'x' 100%\nzwei" and _G.r.stderr == "warn"]],
      },
      { lua = "_G.r = vim.system({ 'tfopen' }, { text = true }):wait(10000)" },
      { expect = "_G.r.code == 0 and _G.r.stdout == ''", note = "a plain name beside it" },
      {
        lua = [[_G.out = ''
          _G.p = vim.system({ 'tfslow' }, { text = true, stdout = function(_, d) _G.out = _G.out .. (d or '') end },
            function(r) _G.ended = r end)]],
      },
      -- a stdout handler gets the text as it came: with CRLF on Windows, `text` or not
      { wait = "_G.out:gsub('\\r', '') == 'up\\n'", timeout = 10000, note = "it has printed" },
      { expect = "_G.ended == nil and vim.uv.kill(_G.p.pid, 0) == 0", note = "and still runs" },
      {
        wait = "vim.fn.has('win32') == 1 or #vim.api.nvim_get_proc_children(_G.p.pid) > 0",
        timeout = 10000,
      },
      { lua = "_G.kids = vim.api.nvim_get_proc_children(_G.p.pid) _G.p:kill('sigterm')" },
      { wait = "_G.ended ~= nil", timeout = 10000, note = "killed: gone at once" },
      {
        wait = "#vim.tbl_filter(function(p) return vim.uv.kill(p, 0) == 0 end, _G.kids) == 0",
        timeout = 10000,
        note = "with what it had started",
      },
      {
        expect = "#require('testing.fake_programs').read(vim.env.TESTING_FAKES) == 3",
        note = "every call was recorded",
      },
    },
  })))
  local ranswers = sheet.run(answers, { root = root, ci = true })
  eq({ ranswers.status, ranswers.failures }, { "pass", {} }, "the answers of the stand-ins")

  -- an opener of the system that is not in the list: the start is prevented and the sheet is red, whatever the plugin
  -- does with the error. The `xdg-open` and `open` behind the stand-ins are markers, so nothing opens without the guard
  local bin = root .. "/bin"
  local marker = root .. "/started"
  vim.fn.mkdir(bin, "p")
  for _, name in ipairs({ "xdg-open", "open" }) do
    if vim.fn.has("win32") == 1 then
      vim.fn.writefile(
        { "@echo off", ('>>"%s" echo x'):format(marker:gsub("/", "\\")) },
        bin .. "/" .. name .. ".cmd"
      )
    else
      vim.fn.writefile({ "#!/bin/sh", ("echo x >> '%s'"):format(marker) }, bin .. "/" .. name)
      assert(vim.uv.fs_chmod(bin .. "/" .. name, 493))
    end
  end
  local saved_path = vim.env.PATH
  vim.env.PATH = bin .. (vim.fn.has("win32") == 1 and ";" or ":") .. saved_path
  local START =
    "pcall(function() vim.system({ 'xdg-open', 'https://example.test/' }):wait(10000) end)"
  local function guarded(fields)
    vim.fn.delete(marker)
    local r = sheet.run(assert(sheet.validate(sheet_of(fields))), { root = root, ci = true })
    return r, table.concat(r.failures or {}, "\n"), vim.uv.fs_stat(marker) ~= nil
  end
  local MESSAGE = "the start of xdg-open was prevented, an opener of the system that is not in the sheet's fakes: "
    .. 'add "xdg-open" to fakes'
  local r1, text1, ran1 =
    guarded({ fakes = { "tfopen" }, steps = { { lua = START }, { expect = "true" } } })
  eq({ r1.status, ran1 }, { "fail", false }, "an opener beside the list: red and not started")
  has(text1, "step 1, ", "the step that started it")
  has(text1, MESSAGE, "the program and what to do")
  -- in an editor that was started again, and in a step that fails for another reason too
  local r2, text2, ran2 = guarded({
    fakes = { "tfopen" },
    steps = { { restart = true }, { lua = START .. " error('no window', 0)" } },
  })
  eq({ r2.status, ran2 }, { "fail", false }, "after a restart")
  has(text2, MESSAGE, "after a restart: the program")
  has(text2, "no window", "what else went wrong stays in the line")
  -- outside a step's own call
  local r3, text3, ran3 = guarded({
    fakes = { "tfopen" },
    steps = {
      { lua = "vim.defer_fn(function() " .. START .. " end, 0)" },
      { lua = "vim.wait(50)" },
    },
  })
  eq({ r3.status, ran3 }, { "fail", false }, "from a timer")
  has(text3, MESSAGE, "from a timer: the program")
  local r4, text4, ran4 =
    guarded({ fakes = { "tfopen" }, requires = { { lua = START .. " and false", reason = "x" } } })
  eq({ r4.status, ran4 }, { "fail", false }, "in `requires`: red, no skip")
  has(text4, MESSAGE, "in `requires`: the program")
  -- without `fakes` the sheet is as before: the program starts (the marker)
  local r5, _, ran5 = guarded({ steps = { { lua = START } } })
  eq({ r5.status, ran5 }, { "pass", true }, "without fakes nothing is prevented")
  vim.env.PATH = saved_path
  -- one that comes after the last step is asked for when the size is closed (a driver made up here: no race)
  local rpc = require("testing.sheet.driver_rpc")
  local real_new, closed = rpc.new, false
  ---@diagnostic disable-next-line: duplicate-set-field
  rpc.new = function()
    return {
      open_size = function() end,
      run = function()
        return {}
      end,
      prevented = function()
        return closed and MESSAGE or nil
      end,
      close_size = function()
        closed = true
      end,
      close = function() end,
    }
  end
  local went, r6 = pcall(guarded, { fakes = { "tfopen" } })
  rpc.new = real_new
  ok(went, "a late start: the sheet ran (" .. tostring(r6) .. ")")
  eq({ r6.status, r6.failures }, { "fail", { "40x10: " .. MESSAGE } }, "a late start: red")

  -- a sheet without the field finds no stand-in folder
  local plain =
    assert(sheet.validate(sheet_of({ steps = { { expect = "vim.env.TESTING_FAKES == nil" } } })))
  eq(sheet.run(plain, { root = root, ci = true }).status, "pass", "without fakes: no TESTING_FAKES")

  -- the recorder a start goes to on Windows (a real program, run here too): the same answer, and it runs on as long
  local fake = require("testing.fake_programs").new({
    tfrec = { stdout = "x", exit_code = 3, sleep_ms = 400 },
  })
  local recorder = vim.fs.dirname(vim.fs.dirname(dir)) .. "/scripts/fake_record.lua"
  local began = vim.uv.hrtime()
  local rec = vim
    .system({ "nvim", "--clean", "--headless", "-l", recorder, fake.dir, "tfrec", "a&b" }, { text = true })
    :wait(20000)
  local took = (vim.uv.hrtime() - began) / 1e6
  eq({ rec.code, rec.stdout }, { 3, "x" }, "the recorder answers as the stand-in")
  ok(took >= 400, ("the recorder runs for sleep_ms (%d ms)"):format(took))
  eq(fake:calls("tfrec")[1].argv, { "a&b" }, "and records the call")
  fake:close()

  -- the reader on its own: a folder without a log has no calls
  eq(require("testing.fake_programs").read(root .. "/nothing-here"), {}, "read: no log, no calls")

  vim.fn.delete(root, "rf")
end
