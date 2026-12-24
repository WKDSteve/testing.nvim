-- TESTS/testing/sheet_not_run_spec.lua -- a sheet that did not run (a live one without `--live` or without its key, one
-- whose `requires` is not met) is never green in `testing sheets report`, neither in the list nor in the block of the
-- task: the state keeps the `n/a` of a case with its reason. A result that proved something is not forgotten when a
-- later run skips the sheet, and it is not made fresh by it. Real sheets, really run; only the vault is a stand-in.

-- the case body is the guard: an assertion before each use proves the value, and a nil raises and fails the case
---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(text, needle, msg)
    return ok(text:find(needle, 1, true) ~= nil, msg .. ": no " .. needle .. " in\n" .. text)
  end
  local function has_not(text, needle, msg)
    return ok(text:find(needle, 1, true) == nil, msg .. ": " .. needle .. " in\n" .. text)
  end
  local sheet = require("testing.sheet")
  local report = require("testing.sheet.report")
  local results = require("testing.sheet.results")
  local tasks = require("testing.sheet.tasks")
  local state = require("testing.state")
  local result = require("testing.core.result")
  local policy = require("testing.policy")

  local base = vim.fs.normalize(vim.fn.tempname())
  local root, sdir = base .. "/proj", { state_dir = base .. "/state" }
  local spec_file = "TESTS/sheets_spec.lua"
  local function write(rel, text)
    local path = root .. "/" .. rel
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  write(spec_file, "return function() end\n")
  write("TESTS/minimal_init.lua", "-- the child of a sheet needs one\n")
  local live = [[return { id = "%s", title = "%s", task = "demo/a",
    live = { env = { "NOT_SET_KEY_OF_THIS_SPEC" }, hosts = { "api.example.com" }, cost = "none" },
    steps = { { keys = "x" } }%s }]]
  write("TESTS/sheets/live.sheet.lua", live:format("live", "Live", ""))
  write(
    "TESTS/sheets/live-hand.sheet.lua",
    live:format(
      "live-hand",
      "Live by hand",
      ', judge = { "reads well" }, manual = { "look at the bill" }'
    )
  )
  -- mixed: its first size runs green, the second does not meet `requires`
  write(
    "TESTS/sheets/needs.sheet.lua",
    [[return { id = "needs", title = "Needs", task = "demo/a", steps = { { expect = "true" } },
      sizes = { { rows = 40, cols = 120 }, { rows = 24, cols = 80 } },
      requires = { { lua = "vim.o.columns > 100", reason = "demo needs the plugin" } } }]]
  )
  write(
    "TESTS/sheets/plain.sheet.lua",
    [[return { id = "plain", title = "Plain", task = "demo/a", steps = { { expect = "true" } } }]]
  )

  ---The finished case of a sheet, as a spec of a repository makes it: `expect` asserts and prints the n/a line.
  ---@param name string
  ---@param run_opts? table
  local function run_case(name, run_opts)
    local s = assert(sheet.load(root .. "/TESTS/sheets/" .. name .. ".sheet.lua"))
    local case = result.new_case({ file = spec_file, name = sheet.spec_name(s) })
    local cap = policy.capture()
    local ran, err = pcall(function()
      sheet.expect(
        function(good, msg)
          case.assertions[#case.assertions + 1] = { ok = good, msg = msg, kind = "ok" }
        end,
        s,
        vim.tbl_extend("force", {
          root = root,
          getenv = function(var)
            return var ~= "CI" and os.getenv(var) or nil
          end,
        }, run_opts or {})
      )
    end)
    local lines, own = cap.stop()
    assert(ran, err)
    result.finish_case(case)
    policy.apply(case, { printed = lines, own = own })
    return case
  end
  ---@param cases table[]
  ---@param time? integer
  local function record(cases, time)
    local res = result.new({ root = root, id = "run" })
    vim.list_extend(res.cases, cases)
    assert(
      state.record(
        root,
        res,
        { ran_files = { [spec_file] = true }, time = time or 4102444000 },
        sdir
      )
    )
  end
  ---The list, the block of the task and its states line, all sheets of the project.
  local function look()
    local entries = report.collect({ root }, sdir)
    local block = tasks.render_block(entries)
    local states = {}
    for id, word in block:match("testing:sheets:states ([^\n]*) %-%->"):gmatch("(%S+)=(%a+)") do
      states[id] = word
    end
    return report.render(entries), block, states, entries
  end

  ---@param id string
  local function entry_of(id)
    for _, e in ipairs(report.collect({ root }, sdir)) do
      if e.sheet.id == id then
        return e
      end
    end
  end

  local without_live, without_key = run_case("live"), run_case("live-hand", { live = true })
  local needs, plain = run_case("needs"), run_case("plain")
  eq(plain.status, "pass", "the sheet that runs is green")
  for _, c in ipairs({ without_live, without_key, needs }) do
    ok(type(c.na) == "string", c.name .. " did not run and says why: " .. vim.inspect(c))
  end
  record({ without_live, without_key, needs, plain })

  -- one sheet is green, the three that did not run are not: neither in the list nor in the task
  local list, block, states = look()
  eq(
    states,
    { live = "never", ["live-hand"] = "never", needs = "never", plain = "green" },
    "the states line, a mixed run"
  )
  has(list, "3 red or not run, 0 to review, 0 manual, 1 automated", "the counts of the list")
  for _, text in ipairs({ list, block }) do
    has(text, "not run: demo needs the plugin", "the reason of `requires`")
    has(text, "not run: NOT_SET_KEY_OF_THIS_SPEC not set", "the reason of the missing key")
    has(text, "runs only with `testing sheets run --live`", "the reason without --live")
    has_not(text, "- [ ] reads well", "nothing to tick")
    has_not(text, "- [ ] look at the bill", "nor by hand")
  end
  has(list, "- **Live** (", "the list names the sheet without a box")
  has(block, "    - reads well", "what a person will judge is still said")
  local kept = tasks.render_block({ entry_of("live-hand") }, { ticked = { ["reads well"] = true } })
  has(kept, "- [x] reads well", "a box a person ticked is kept")

  -- the same from the IR of a run (`--from`), which never says "not run" by its status either
  local ir = { cases = { without_live, without_key, needs, plain } }
  write("ir.json", vim.json.encode(ir))
  local from = report.collect({ root }, {
    cases = assert(report.cases_from_ir(root .. "/ir.json")),
    state_dir = sdir.state_dir,
  })
  eq(vim.tbl_map(tasks.state_word, from), { "never", "never", "never", "green" }, "from an IR")

  -- an entry written before the field existed: a green nobody can trust is not proven, and not green
  local function edit_state(fn)
    local path = state.path(root, sdir)
    local f = assert(io.open(path, "rb"))
    local doc = vim.json.decode(f:read("*a"))
    f:close()
    fn(doc)
    f = assert(io.open(path, "wb"))
    f:write(vim.json.encode(doc))
    f:close()
  end
  edit_state(function(doc)
    for _, c in ipairs(doc.cases) do
      c.na = nil
    end
  end)
  eq(#state.load(root, sdir).cases, 4, "the old entries are still read")
  list, block, states = look()
  eq(states.plain, "stale", "an old green entry is not proven")
  eq(states["live-hand"], "stale", "nor is the old entry of the live sheet")
  has(list, "is not proven", "the list says so")
  has_not(block, "- [ ] reads well", "nothing to tick on an entry that proves nothing")

  ---The list and the states line alone.
  local function seen()
    local text, _, words = look()
    return text, words
  end
  -- a real live run (`testing sheets run --live`) is kept beside a later skip: not "never", not a fresh green
  local function ran(status, at, message)
    local e = entry_of("live-hand")
    e.case = {
      id = e.sheet.id,
      file = e.rel,
      name = "sheet:live-hand",
      status = status,
      message = message,
      duration_ms = 5,
    }
    e.ended_at = at
    eq(results.record({ e }, sdir), nil, "the result of `sheets run` is kept")
  end
  record({ without_live, without_key, needs, plain }, 1000)
  ran("pass", 500)
  list, states = seen()
  eq(states["live-hand"], "stale", "the suite skipped the sheet after the live run")
  has(list, "last result `pass` of 1970-01-01T00:08:20Z is not current", "the live run is named")
  has(list, "NOT_SET_KEY_OF_THIS_SPEC not set", "and why the last run did not repeat it")
  ran("skip", 2000, "runs only with --live")
  list, states = seen()
  eq(states["live-hand"], "stale", "a later `sheets run` without --live does not forget it either")
  has(list, "last result `pass` of 1970-01-01T00:08:20Z", "the same live run")
  -- the same in the task that `sheets run --tasks` writes itself: the skip of this run does not hide the live run
  local ran_entries
  local code = require("testing.sheet.run").main(
    { "--sheet", "live-hand", "--root", root },
    { out = function() end, err = function() end },
    {
      state_dir = sdir.state_dir,
      trust_check = function() end,
      getenv = function()
        return nil
      end,
      on_ran = function(mine)
        ran_entries = mine
      end,
    }
  )
  eq({ code, #(ran_entries or {}) }, { 0, 1 }, "`sheets run` skips the live sheet")
  eq(tasks.state_word(ran_entries[1]), "stale", "and names the live run in the task")
  eq(
    require("testing.finding").from_sheets({ entry_of("live-hand"), entry_of("live") }),
    {},
    "a sheet that is skipped here is no finding"
  )

  -- the live run is the newer one: it is the last result, as long as the sheet did not change since
  local future = 4102444000
  ran("pass", future)
  block, states = select(2, look())
  eq(states["live-hand"], "inbox", "green, waiting for a person")
  has(block, "- [ ] reads well", "now there is something to judge")
  ran("fail", future, "the answer was empty")
  list = look()
  states = select(3, look())
  eq(states["live-hand"], "red", "a live run that failed is red")
  has(list, "the answer was empty", "and says why")
  ran("pass", 3000)
  states = select(3, look())
  eq(states["live-hand"], "stale", "the sheet changed since the live run")

  -- an event of a run that is still going does not say whether the case applied here: what was known is dropped
  record({ plain })
  local st = state.load(root, sdir)
  eq(state.case(st, plain.id).na, false, "a green case without n/a says so")
  local ev = { id = plain.id, file = spec_file, status = "pass", duration_ms = 1 }
  eq(assert(state.apply_case(st, ev)).na, nil, "an event leaves it open")
end
