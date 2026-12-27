-- TESTS/testing/dropped_options_spec.lua -- `testing sheets`, `testing perf` and `:Testing sheet step` do not drop a
-- word or an option of the command line while they write or start something: a value option given twice with two values
-- (the last one won), a value option whose value is the next option (`--out --dry-run`), a root that is no directory
-- beside one that is, and `perf --all` with no root below (the current folder ran instead). Nothing real starts: the
-- runs, scans and sessions are stubs, every file is below a temp directory made here.
-- `testing perf` starts its process tree sampler around the (stubbed) runs.
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-dropped"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function exists(path)
    return vim.uv.fs_stat(path) ~= nil
  end

  local root = base .. "/repo"
  local function sheet(id, task)
    return ([[return { id = "%s", title = "T", task = "%s", engine = "rpc", steps = { { keys = "x" } } }]]):format(
      id,
      task
    ) .. "\n"
  end
  write(root .. "/TESTS/sheets/one.sheet.lua", sheet("one", "area/one"))
  write(root .. "/TESTS/sheets/two.sheet.lua", sheet("two", "area/two"))
  write(
    root .. "/TESTS/sheets/features.lua",
    'return { { id = "demo.a", title = "A" }, { id = "demo.b", title = "B" } }\n'
  )
  local missing = base .. "/surplus"

  local function no_env()
    return nil
  end

  ---Run `main(argv, sv, deps)` and say what it did.
  local function call(main, argv, deps, sv_more)
    local out, err = {}, {}
    local sv = vim.tbl_extend("force", {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, sv_more or {})
    local ran, code = pcall(main, argv, sv, deps)
    return ran and code or ("raised: " .. tostring(code)), table.concat(err, "\n")
  end

  ---The command must be refused, say `needle`, and `done` (what it would have done) must stay empty.
  local function refused(label, main, argv, deps, needle, done, sv_more)
    local code, err = call(main, argv, deps, sv_more)
    eq(done(), {}, label .. ": nothing written or started")
    eq(code, 2, label .. ": usage error")
    ok(err:find(needle, 1, true) ~= nil, ("%s: %q not in %s"):format(label, needle, err))
  end
  local function files(...)
    local paths = { ... }
    return function()
      return vim.tbl_filter(exists, paths)
    end
  end

  local twice = "given twice"

  -- ------------------------------------------------------------------ sheets report

  local report = require("testing.sheet.report").main
  local r1, r2 = base .. "/r1.md", base .. "/r2.md"
  refused(
    "sheets report --out twice",
    report,
    { "report", root, "--out", r1, "--out", r2 },
    nil,
    twice,
    files(r1, r2)
  )
  refused(
    "sheets report <root> surplus --out",
    report,
    { "report", root, missing, "--out", r1 },
    nil,
    "not a directory",
    files(r1)
  )
  local synced = {}
  local vault_call = function(cmd)
    synced[#synced + 1] = cmd
    return nil, "stub"
  end
  refused(
    "sheets report <root> surplus --tasks",
    report,
    { "report", root, missing, "--tasks", base .. "/vault" },
    { call = vault_call },
    "not a directory",
    function()
      return synced
    end
  )
  refused(
    "sheets report --out --dry-run",
    report,
    { "report", root, "--out", "--dry-run" },
    nil,
    "needs a value",
    files(vim.fn.getcwd() .. "/--dry-run")
  )
  eq(
    (call(report, { "report", root, "--out", r1, "--out", r1 })),
    0,
    "the same value twice drops nothing"
  )

  -- ------------------------------------------------------------------ sheets new

  local new = require("testing.sheet.new").main
  refused(
    "sheets new --feature twice",
    new,
    { "--repo", root, "--feature", "demo.a", "--feature", "demo.b" },
    { getenv = no_env },
    twice,
    files(root .. "/TESTS/sheets/demo-a.sheet.lua", root .. "/TESTS/sheets/demo-b.sheet.lua")
  )

  -- ------------------------------------------------------------------ sheets run

  local run = require("testing.sheet.run").main
  local started = {}
  local run_deps = {
    getenv = no_env,
    state_dir = base .. "/state",
    trust_check = no_env,
    run = function(s)
      started[#started + 1] = s.id
      return { status = "pass", ok = true, failures = {}, snapshots = {} }
    end,
    call = vault_call,
  }
  local j1, j2 = base .. "/j1.json", base .. "/j2.json"
  for _, case in ipairs({
    { "--task", { "--root", root, "--task", "area/one", "--task", "area/two" } },
    { "--json", { "--root", root, "--all", "--json", j1, "--json", j2 } },
    { "--engine", { "--root", root, "--all", "--engine", "browser", "--engine", "rpc" } },
    { "--repeat", { "--root", root, "--all", "--repeat=2", "--repeat", "3" } },
    {
      "--state-dir",
      { "--root", root, "--all", "--state-dir", base .. "/s1", "--state-dir", base .. "/s2" },
    },
  }) do
    started = {}
    refused("sheets run " .. case[1] .. " twice", run, case[2], run_deps, twice, function()
      return started
    end)
  end
  started, synced = {}, {}
  refused(
    "sheets run --json --dry-run --tasks",
    run,
    { "--root", root, "--task", "area/one", "--tasks", base .. "/vault", "--json", "--dry-run" },
    run_deps,
    "needs a value",
    function()
      return vim.list_extend(vim.list_slice(started), synced)
    end
  )
  started = {}
  eq(
    (call(run, { "--root", root, "--sheet", "one", "--sheet", "two" }, run_deps)),
    0,
    "--sheet and --root may repeat"
  )
  eq(started, { "one", "two" }, "... both sheets run")

  -- ------------------------------------------------------------------ sheets step, scan

  local step = require("testing.sheet.step").main
  local gated = {}
  local gate = function(r)
    gated[#gated + 1] = r
    return "stub: stop before the session"
  end
  refused(
    "sheets step --root twice",
    step,
    { "one", "--root", missing, "--root", root },
    { getenv = no_env, trust_check = gate },
    twice,
    function()
      return gated
    end
  )

  local scan = require("testing.sheet.scan").main
  local scanned = {}
  refused(
    "sheets scan --open twice",
    scan,
    { "--root", root, "--open", "http://127.0.0.1:1/a", "--open=http://127.0.0.1:1/b" },
    {
      trust_check = no_env,
      scan = function(_, o)
        scanned[#scanned + 1] = o.open
        return { elements = {} }
      end,
    },
    twice,
    function()
      return scanned
    end
  )

  -- ------------------------------------------------------------------ sheets accept, prompt

  local prompt = require("testing.sheet.prompt")
  write(base .. "/answer.md", "```lua\n" .. sheet("drafted", "area/two") .. "```\n")
  refused(
    "sheets accept --task twice",
    prompt.accept,
    { "--task", "area/one", "--task", "area/two", "--from", base .. "/answer.md", "--repo", root },
    { getenv = no_env },
    twice,
    files(root .. "/TESTS/sheets/drafted.sheet.lua")
  )

  write(base .. "/cases.md", "```json\n" .. vim.json.encode({
    {
      schema = "testing-case/1",
      kind = "case",
      id = "sum",
      title = "sum",
      engine = "rpc",
      steps = { { call = { require = "demo.math", fn = "add" }, args = { 1, 2 }, returns = 3 } },
    },
  }) .. "\n```\n")
  local case_root = base .. "/cases-repo"
  vim.fn.mkdir(case_root, "p")
  refused(
    "sheets accept --cases --from twice",
    require("testing.sheet.report").main,
    { "accept", "--cases", "--from", missing, "--from", base .. "/cases.md", "--root", case_root },
    nil,
    twice,
    files(case_root .. "/TESTS/cases/sum.case.json")
  )

  local asked = {}
  local d1, d2 = base .. "/d1.md", base .. "/d2.md"
  refused("sheets prompt draft --out twice", prompt.draft, {
    "--from-task",
    "area/one",
    "--repo",
    root,
    "--vault",
    base .. "/vault",
    "--out",
    d1,
    "--out",
    d2,
  }, {
    getenv = no_env,
    call = function()
      return { task = { title = "T" }, body = "" }
    end,
  }, twice, files(d1, d2))
  started = {}
  refused(
    "sheets prompt explain --task twice",
    prompt.explain,
    { "--task", "area/one", "--task", "area/two", "--root", root },
    run_deps,
    twice,
    function()
      return started
    end
  )
  refused(
    "sheets prompt cases --root twice",
    require("testing.sheet.prompt_cases").prompt,
    { "--target", "demo.math#M.add", "--root", missing, "--root", root },
    {
      getenv = no_env,
      document = function(r)
        asked[#asked + 1] = r
        return { targets = {} }
      end,
    },
    twice,
    function()
      return asked
    end
  )

  -- ------------------------------------------------------------------ perf

  local perf = require("testing.perf").main
  local measured = {}
  local function perf_sv()
    measured = {}
    return {
      trust_check = no_env,
      getenv = no_env,
      run_root = function(r)
        measured[#measured + 1] = r
        return { root = r, repo = "r", sheets = {}, unloadable = {}, sites = {}, coverage = {} }
      end,
    }
  end
  local function ran_roots()
    return measured
  end
  local empty = base .. "/empty"
  vim.fn.mkdir(empty, "p")
  -- the current folder is what ran instead: the sheets of whatever repository that is
  refused(
    "perf --all <no such dir>",
    perf,
    { "--all", missing },
    nil,
    "not a directory",
    ran_roots,
    perf_sv()
  )
  refused(
    "perf --all <no root below>",
    perf,
    { "--all=" .. empty },
    nil,
    "no root",
    ran_roots,
    perf_sv()
  )
  refused(
    "perf <root> --all <no root below>",
    perf,
    { root, "--all", empty },
    nil,
    "no root",
    ran_roots,
    perf_sv()
  )
  refused(
    "perf <root> surplus",
    perf,
    { root, missing },
    nil,
    "not a directory",
    ran_roots,
    perf_sv()
  )
  local m1, m2 = base .. "/m1.json", base .. "/m2.json"
  for _, case in ipairs({
    { "--json", { root, "--json", m1, "--json", m2 } },
    { "--markdown", { root, "--markdown", m1, "--markdown=" .. m2 } },
    { "--real", { root, "--real", "git", "--real", "all" } },
    { "--all", { "--all", empty, "--all", base } },
    { "--interval", { root, "--interval", "500", "--interval", "600" } },
    { "--baseline", { root, "--baseline", m1, "--baseline", m2 } },
  }) do
    refused("perf " .. case[1] .. " twice", perf, case[2], nil, twice, ran_roots, perf_sv())
    eq(vim.tbl_filter(exists, { m1, m2 }), {}, "perf " .. case[1] .. " twice: no report")
  end

  -- ------------------------------------------------------------------ :Testing sheet step

  local usrcmds = require("testing.bindings.usrcmds")
  local tree = require("lib.nvim.bindings.usercmd.composer.tree")
  local parse = require("lib.nvim.bindings.usercmd.composer.parse")
  local panel = require("testing.sheet.panel")
  local notify = require("testing.notify")
  local real_open, real_get = panel.open, notify.get
  local opened, errors = {}, {}
  local ran, problem = pcall(function()
    ok(usrcmds.register(), "the argument types are registered")
    panel.open = function(r, target)
      opened[#opened + 1] = target .. " in " .. r
    end
    local quiet = function() end
    notify.get = function()
      return {
        info = quiet,
        warn = quiet,
        debug = quiet,
        error = function(msg)
          errors[#errors + 1] = msg
        end,
      }
    end
    local routes = usrcmds.routes()
    local built = tree.build(routes)
    local function command(line)
      opened, errors = {}, {}
      parse.dispatch(
        "Testing",
        { routes = routes },
        built,
        { fargs = vim.split(line, " ", { trimempty = true }), args = line, range = 0, bang = false },
        {
          error = function(msg)
            errors[#errors + 1] = msg
          end,
          info = quiet,
        }
      )
    end
    for _, line in ipairs({
      "sheet step one --root " .. empty .. " --root " .. root,
      "sheet step one --root=" .. empty .. " --root=" .. root,
      "sheet step one --delay 5000 --delay 0 --root " .. root,
    }) do
      command(line)
      eq(opened, {}, ":Testing " .. line .. " opens nothing")
      ok(
        (errors[1] or ""):find(twice, 1, true) ~= nil,
        ":Testing " .. line .. ": " .. vim.inspect(errors)
      )
    end
    command("sheet step one --delay 5 --root " .. root)
    eq(#opened, 1, ":Testing sheet step with one of each opens")
  end)
  panel.open, notify.get = real_open, real_get
  pcall(vim.api.nvim_del_user_command, "Testing")
  assert(ran, problem)

  vim.fn.delete(base, "rf")
end
