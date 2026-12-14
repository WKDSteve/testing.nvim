-- TESTS/sheets/_act_fixture.lua -- the fixture of the `:Testing act` sheets (act, act-tasks-live), loaded in the child
-- editor with `dofile`: a project with two red cases in one spec, a throwaway `areas.json` that releases it, a
-- clipboard of the child, recorders for process starts, scripted answers for the questions of `testing.bindings.act`
-- and recording engines. `opts.real_tasks`: no tasks recorder (the sheet sets up a throwaway vault for the real CLI);
-- `opts.late_verdict_ms`: the verdict of `:Testing file` comes that late (`_G.verdict_shown` once it is there).
-- Not a sheet (no `.sheet.lua`), not a spec.
---@diagnostic disable: duplicate-set-field, undefined-field -- the seams of testing.bindings.act and lib.nvim.data_classes are replaced on purpose; `_G` carries the sheet state
---@param opts? { real_tasks?: boolean, late_verdict_ms?: integer }
return function(opts)
  opts = opts or {}
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-act-sheet"
  vim.fn.mkdir(root .. "/TESTS", "p")
  vim.fn.writefile({
    'describe("demo", function()',
    '  it("first breaks", function()',
    '    assert(1 == 2, "first is red")',
    "  end)",
    "",
    '  it("second breaks", function()',
    '    assert(false, "second is red")',
    "  end)",
    "",
    '  it("passes", function()',
    "    assert(true)",
    "  end)",
    "end)",
  }, root .. "/TESTS/demo_spec.lua")
  vim.env.TESTING_TRUST = "1"
  vim.cmd.cd(vim.fn.fnameescape(root))
  _G.sheet_root = root

  -- the data classes of this child: a throwaway areas.json that releases the fixture project (never the real one)
  local areas = root .. "-areas.json"
  vim.fn.writefile({
    vim.json.encode({
      schema = 1,
      areas = { [vim.fs.basename(root)] = { class = "internal", repo = vim.fs.basename(root) } },
    }),
  }, areas)
  local dc = require("lib.nvim.data_classes")
  local real_load = dc.load
  dc.load = function(o)
    return real_load(vim.tbl_extend("force", { path = areas }, o or {}))
  end

  _G.noted = {}
  vim.notify = function(msg)
    _G.noted[#_G.noted + 1] = tostring(msg)
  end
  ---Whether a notification since `from` contains `s` (plain).
  function _G.noted_has(s, from)
    for i = (from or 1), #_G.noted do
      if _G.noted[i]:find(s, 1, true) then
        return true
      end
    end
    return false
  end

  -- a clipboard of this child that keeps what is copied (a headless editor has no provider)
  _G.clip = {}
  vim.g.clipboard = {
    name = "act-sheet",
    copy = {
      ["+"] = function(lines)
        _G.clip["+"] = table.concat(lines, "\n")
      end,
      ["*"] = function(lines)
        _G.clip["*"] = table.concat(lines, "\n")
      end,
    },
    paste = {
      ["+"] = function()
        return vim.split(_G.clip["+"] or "", "\n")
      end,
      ["*"] = function()
        return vim.split(_G.clip["*"] or "", "\n")
      end,
    },
  }

  -- the verdict of `:Testing file`: the run records the state in its child process, the editor shows the verdict
  -- (notification, the quickfix list "testing: failures") only after that process has ended. A step that goes on as
  -- soon as the state is there races the quickfix list: arriving later, its current entry (the first red case) wins
  -- over the cursor of `:Testing act` (hosted Windows run 49153735417 wrote the hand-over of the first case).
  -- `_G.verdict_shown` says the run is over; `opts.late_verdict_ms` holds the verdict back that long, as a slow host
  -- does, and a verdict still held when `_G.act_at` starts arrives right then: a sheet that does not wait for it is
  -- red every time.
  local child = require("testing.bindings.child")
  local real_show = child.show
  local held
  _G.verdict_shown = false
  local function deliver()
    if held then
      local v = held
      held = nil
      real_show(v[1], v[2])
      _G.verdict_shown = true
    end
  end
  child.show = function(verdict, title)
    held = { verdict, title }
    vim.defer_fn(deliver, opts.late_verdict_ms or 0)
  end

  -- nothing may be started: every process start of the act steps is recorded
  _G.started = {}
  local real_system, real_jobstart = vim.system, vim.fn.jobstart
  function _G.watch_starts(on)
    if on then
      vim.system = function(cmd, ...)
        _G.started[#_G.started + 1] = vim.inspect(cmd)
        return real_system(cmd, ...)
      end
      vim.fn.jobstart = function(cmd, ...)
        _G.started[#_G.started + 1] = vim.inspect(cmd)
        return real_jobstart(cmd, ...)
      end
    else
      vim.system, vim.fn.jobstart = real_system, real_jobstart
    end
  end

  -- the questions answer from a script; every prompt is kept
  local ui = require("testing.bindings.act")
  _G.prompts, _G.asked, _G.inputs = {}, {}, {}
  _G.picks, _G.answers, _G.typed = {}, {}, {}
  ui.select = function(items, o, cb)
    _G.prompts[#_G.prompts + 1] = { prompt = o.prompt, n = #items }
    local pick = table.remove(_G.picks, 1)
    if type(pick) == "function" then
      pick = pick(items, o)
    end
    cb(pick and items[pick] or nil, pick)
  end
  ui.ask = function(q, _, cb)
    _G.asked[#_G.asked + 1] = q
    cb(table.remove(_G.answers, 1) or 1, false)
  end
  ui.input = function(o, cb)
    _G.inputs[#_G.inputs + 1] = o.prompt
    cb(table.remove(_G.typed, 1))
  end
  -- the tasks engine: a dry run says what it would create, yes creates, a finding with a task is "exists"
  _G.task_calls, _G.made = {}, {}
  _G.rule_calls = {}
  ui.engines = {
    tasks = not opts.real_tasks and function(method, params)
      _G.task_calls[#_G.task_calls + 1] = { method = method, yes = params.yes }
      local fp = params.intent.finding.fp
      if _G.made[fp] then
        return { kind = "tasks.intent", outcome = "exists", id = _G.made[fp], status = "open" }
      end
      if params.yes then
        _G.made[fp] = "act-sheet/fix-" .. fp:sub(1, 6)
        return { kind = "tasks.intent", outcome = "created", id = _G.made[fp] }
      end
      return {
        kind = "tasks.intent",
        outcome = "would_create",
        area = "act-sheet",
        title = params.intent.finding.title,
      }
    end or nil,
    rules = function(intent, o)
      _G.rule_calls[#_G.rule_calls + 1] = { family = o.family, yes = o.yes, fp = intent.finding.fp }
      return {
        dry_run = not o.yes,
        document = { results = { { id = (o.family or "?") .. "-99" } } },
      }
    end,
  }

  ---`:Testing act` at a row of the spec (row 0: no cursor move), with picks for the questions; the prompts it made.
  function _G.act_at(row, picks)
    deliver()
    _G.prompts, _G.picks = {}, picks or {}
    vim.api.nvim_set_current_win(_G.spec_win)
    if row > 0 then
      vim.api.nvim_win_set_cursor(0, { row, 0 })
    end
    vim.cmd("Testing act")
    return _G.prompts
  end
  ---Whether prompt `i` of the last act exists and contains `s` (plain).
  function _G.prompt_has(i, s)
    local p = _G.prompts[i]
    return p ~= nil and p.prompt:find(s, 1, true) ~= nil
  end
end
