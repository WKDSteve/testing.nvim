-- TESTS/testing/perf_repeat_command_spec.lua -- `testing perf`: the same start from two commands of the user is no
-- `repeat`. A sheet types `:Tasks list` (step 2) and `:Tasks plan` (step 7) right after each other, and each starts
-- the same `git log` once; in use minutes lie between them. A second start in the same operation (the same step, or
-- no new `keys` / `input` / `click` ... step between) is still one.

---@diagnostic disable: missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local report = require("testing.perf.report")
  local LOG = "git -C /r/lib.nvim log --relative --name-only"

  ---The repeat findings of a sheet with `actions` (one per step, from 1) and the same start in `at` (steps).
  local function repeats(actions, at)
    local steps, spawns = {}, {}
    for n, a in ipairs(actions) do
      steps[n] = { n = n, action = a }
    end
    for i, n in ipairs(at) do
      spawns[i] =
        { plugin = "tasks.nvim", step = n, argv = LOG, cwd = "/r", us = 1000 + i * 150000 }
    end
    return #vim.tbl_filter(function(f)
      return f.kind == "repeat"
    end, report.findings("tasks.nvim", { id = "stale-refs", steps = steps, spawns = spawns }))
  end

  local sheet = { "lua", "keys", "wait", "screen", "keys", "keys", "keys" }
  eq(repeats(sheet, { 2, 7 }), 0, "two commands of the user, one start each: no repeat")
  eq(repeats(sheet, { 2, 2 }), 1, "two starts in the step of one command: a repeat")
  eq(
    repeats(sheet, { 2, 4 }),
    1,
    "a second start without a new command between (wait, screen): a repeat"
  )
  eq(
    repeats({ "keys", "wait", "input" }, { 1, 3 }),
    0,
    "an answer typed into a prompt is a command of the user too"
  )
  eq(repeats({ "click", "wait", "click" }, { 1, 3 }), 0, "and a click in a page")
  eq(
    repeats({ "keys", "lua", "wait" }, { 1, 3 }),
    1,
    "a lua step of the sheet is no command of the user"
  )

  eq(
    report.new_command(2, 7, { { n = 5, action = "keys" } }),
    true,
    "new_command: a keys step between"
  )
  eq(report.new_command(7, 2, { { n = 5, action = "keys" } }), false, "... not backwards")
  eq(
    report.new_command("start", 2, { { n = 1, action = "keys" } }),
    false,
    "... not from the start of a size"
  )
end
