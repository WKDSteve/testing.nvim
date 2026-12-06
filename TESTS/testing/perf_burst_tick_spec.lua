-- TESTS/testing/perf_burst_tick_spec.lua -- `testing perf`: a burst is starts in one tick of the event loop, not in
-- one sheet step. A `wait` step spans many ticks: a plugin that starts one process per tick (planned with
-- `vim.schedule` before the start, as gitsuite's dashboard does) lets the editor redraw and take keys between them and
-- is no burst. The trace numbers the ticks; the findings count per tick and name the starts of the step as info.
-- The only program it starts is the editor running it (`--version`).
-- @cache-allow spawn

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
  local trace = require("testing.perf.trace")
  local N = report.THRESHOLDS.burst + 2

  -- the findings: N starts of one step, in one tick or over N ticks
  local function bursts(tick_of)
    local spawns = {}
    for i = 1, N do
      spawns[i] =
        { plugin = "p", step = 1, argv = "git -C /r" .. i .. " status", us = i, tick = tick_of(i) }
    end
    return vim.tbl_filter(
      function(f)
        return f.kind == "burst"
      end,
      report.findings(
        "p.nvim",
        { id = "s", steps = { { n = 1, action = "wait" } }, spawns = spawns }
      )
    )
  end
  local one = bursts(function()
    return 7
  end)
  eq(#one, 1, "N starts in one tick: a burst")
  eq(one[1] and one[1].value, N, "... of N starts")
  eq(
    one[1] and one[1].text,
    ("%d starts in one tick (%d in the step)"):format(N, N),
    "... the starts of the step as info"
  )
  eq(#bursts(function(i)
    return i
  end), 0, "the same N over N ticks: none")
  local old = bursts(function()
    return nil
  end)
  eq(#old, 1, "a trace without ticks (an older testing.nvim) still counts per step")
  eq(old[1] and old[1].text, ("%d starts in one step"):format(N), "... and says so")

  -- the trace: starts in one callback share a tick, starts planned one per tick each have their own
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-tick"
  vim.fn.mkdir(tmp, "p")
  local out = tmp .. "/trace.jsonl"
  local schedule = vim.schedule
  assert(trace.install({ out = out }))
  local exe = vim.v.progpath
  for _ = 1, 3 do
    vim.fn.system({ exe, "--version" })
  end
  -- gitsuite's pattern: the next tick is planned before the start
  local left, done = 3, false
  local function next_tick()
    if left == 0 then
      done = true
      return
    end
    left = left - 1
    vim.schedule(next_tick)
    vim.fn.system({ exe, "--version" })
  end
  -- in a callback of its own: a start right here would share the tick of the three above
  vim.schedule(next_tick)
  vim.wait(20000, function()
    return done
  end, 10)
  trace.uninstall()
  ok(vim.schedule == schedule, "uninstall puts vim.schedule back")
  local ticks = {}
  for _, s in ipairs(trace.fold(trace.read(out))) do
    ticks[#ticks + 1] = s.tick
  end
  eq(#ticks, 6, "six starts traced")
  local same = ticks[1] ~= nil and ticks[1] == ticks[2] and ticks[2] == ticks[3]
  ok(same, "three starts in one callback share a tick: " .. vim.inspect(ticks))
  local spread = ticks[4] ~= nil
    and ticks[4] ~= ticks[1]
    and ticks[5] ~= nil
    and ticks[5] ~= ticks[4]
    and ticks[6] ~= nil
    and ticks[6] ~= ticks[5]
  ok(spread, "starts planned one per tick each have a tick of their own: " .. vim.inspect(ticks))
  vim.fn.delete(tmp, "rf")
end
