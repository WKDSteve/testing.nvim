-- TESTS/testing/perf_cli_sheet_spec.lua -- `testing perf`: a sheet that measures a headless way (`perf = "cli"`: it
-- calls a CLI in the driven editor, because the trace does not follow into `nvim -l` children) waits for it on
-- purpose. Its starts are counted apart (starts, how long they ran), never as a freeze or a burst, and not in the
-- repository's starts and blocked milliseconds. Without the field the same starts are findings as before.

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
  local sheet = require("testing.sheet")

  -- the sheet field: only "cli"
  local base = { id = "tasks.cli-ci", title = "tasks ci", steps = { { lua = "x" } } }
  ok(sheet.validate(vim.tbl_extend("force", base, { perf = "cli" })) ~= nil, 'perf = "cli" loads')
  local _, err = sheet.validate(vim.tbl_extend("force", base, { perf = "headless" }))
  ok(
    tostring(err):find('perf is "cli"', 1, true) ~= nil,
    "another value is refused: " .. tostring(err)
  )

  ---A sheet run: one synchronous start of 177 ms and 7 more in the same tick, in a `keys` step.
  local function run(perf)
    local spawns = {
      {
        plugin = "tasks.nvim",
        step = 1,
        argv = "nvim -l scripts/tasks.lua ci",
        us = 1,
        tick = 1,
        sync = true,
        blocked_ms = 177,
        ms = 177,
      },
    }
    for i = 1, 7 do
      spawns[#spawns + 1] = {
        plugin = "tasks.nvim",
        step = 1,
        argv = "git -C /v" .. i .. " log",
        us = 10 + i,
        tick = 1,
        ms = 8,
      }
    end
    return {
      id = "tasks.cli-ci",
      feature = "tasks.cli-ci",
      perf = perf,
      status = "pass",
      steps = { { n = 1, action = "keys" } },
      spawns = spawns,
    }
  end
  local function kinds(sh)
    local out = {}
    for _, f in ipairs(report.findings("tasks.nvim", sh)) do
      out[#out + 1] = f.kind
    end
    table.sort(out)
    return out
  end
  eq(kinds(run(nil)), { "burst", "freeze" }, "without the field: a freeze and a burst")
  eq(kinds(run("cli")), {}, "a headless way: neither")

  local function summary(perf)
    return report.summary({ repo = "tasks.nvim", sheets = { run(perf) } })
  end
  local plain, cli = summary(nil), summary("cli")
  eq(
    { plain.starts, plain.blocked_ms, plain.cli_starts },
    { 8, 177, 0 },
    "without: in starts and blocked ms"
  )
  eq(
    { cli.starts, cli.blocked_ms, cli.cli_starts, cli.cli_ms },
    { 0, 0, 8, 233 },
    "a headless way: counted apart, with how long its starts ran"
  )
  local names = {}
  for _, p in ipairs(report.programs({ run("cli") })) do
    names[#names + 1] = p.program
  end
  table.sort(names)
  eq(names, { "git (cli)", "nvim (cli)" }, "the programs of a headless way say so")

  local md = report.markdown(report.document({
    started = "2026-12-06T00:00:00Z",
    machine = { host = "h", os = "o" },
    interval_ms = 100,
    roots = { { repo = "tasks.nvim", root = "/r", sheets = { run("cli") } } },
  }))
  ok(
    md:find("- tasks.nvim: 8 Starts, 233 ms", 1, true) ~= nil,
    "the report names them apart:\n" .. md
  )
end
