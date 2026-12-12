-- TESTS/testing/sheet_limits_spec.lua -- `limits` of a sheet: the default limits of its wait, lua, settle and expect
-- steps, for a sheet that runs under load as a whole (cmdlog.nvim had a `patient` helper in each of its 15 sheets for
-- it). A `timeout` of the step goes first; `expect` takes one too; a step that raises names its number and kind. The
-- spec lowers the RPC limit to 500 ms, so a call of 1.5 s stands for the busy child under load.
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
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-limits"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write("vim.o.swapfile = false\n")
  f:close()

  -- a loop, not `vim.wait`: an editor in `vim.wait` still answers RPC calls, a computing one does not
  local BUSY = "local t0 = vim.uv.hrtime(); while vim.uv.hrtime() - t0 < 1.5e9 do end"
  local function validate(steps, limits, extra)
    return sheet.validate(vim.tbl_extend("force", {
      id = "t.limits",
      title = "T",
      sizes = { { rows = 12, cols = 50 } },
      limits = limits,
      steps = steps,
    }, extra or {}))
  end
  local function run(steps, limits)
    local s = assert(validate(steps, limits))
    return sheet.run(s, { root = root, ci = true, spawn = { call_timeout_ms = 500 } })
  end

  -- 1. the field: which limits, which values, which sheets ----------------------------------------------------------
  ok(
    validate({ { lua = "x()" } }, { wait = 15000, lua = 15000, settle = 15000, expect = 15000 })
      ~= nil,
    "all four"
  )
  local _, bad = validate({ { lua = "x()" } }, { keys = 100 })
  has(bad, "limits.keys: not a limit", "an unknown limit is refused")
  _, bad = validate({ { lua = "x()" } }, { wait = 0 })
  has(bad, "limits.wait: milliseconds", "a limit is a whole number of ms")
  _, bad = validate({ { expect = "1" } }, { wait = 100 }, { engine = "browser" })
  has(bad, "limits belongs to an rpc sheet", "not for a browser sheet")
  ok(validate({ { expect = "true", timeout = 100 } }) ~= nil, "expect takes a timeout")
  local multi = assert(sheet.validate({
    id = "t.multi",
    title = "T",
    engine = "multi",
    limits = { wait = 9000 },
    targets = { editor = { engine = "rpc" } },
    steps = { { on = "editor", wait = "true" } },
  }))
  eq(
    require("testing.sheet.multi").target_sheet(multi, "editor").limits,
    { wait = 9000 },
    "a multi sheet hands its limits to its rpc targets"
  )

  -- 2. lua: the limit of the sheet holds where the step has none, the step's own goes first ---------------------------
  local res = run({ { lua = BUSY } })
  eq(
    res.status,
    "fail",
    "without limits a lua step past the RPC limit fails (else the cases below prove nothing)"
  )
  has(res.failures[1], "step 1, lua ", "... and the line names the step that raised")
  res = run(
    { { lua = BUSY .. "; vim.g.done = 1" }, { expect = "vim.g.done == 1" } },
    { lua = 5000 }
  )
  eq(res.status, "pass", "limits.lua = 5000 outlives the RPC limit: " .. vim.inspect(res.failures))
  res = run({ { lua = BUSY, timeout = 300 } }, { lua = 5000 })
  eq(res.status, "fail", "the timeout of the step goes before limits.lua")

  -- 3. expect: its RPC limit, from the step or the sheet ---------------------------------------------------------------
  local slow = "(function() " .. BUSY .. " return true end)()"
  res = run({ { expect = slow } })
  eq(res.status, "fail", "an expect past the RPC limit fails")
  has(res.failures[1], "step 1, expect ", "... the line names its number and kind")
  eq(run({ { expect = slow } }, { expect = 5000 }).status, "pass", "limits.expect raises it")
  eq(run({ { expect = slow, timeout = 5000 } }).status, "pass", "so does the timeout of the step")

  -- 4. wait: the default timeout --------------------------------------------------------------------------------------
  res = run({ { wait = "false" } }, { wait = 50 })
  has(res.failures[1], "still false after 50 ms", "limits.wait is the default timeout of a wait")
  res = run({ { wait = "false", timeout = 300 } }, { wait = 50 })
  has(res.failures[1], "still false after 300 ms", "the timeout of the step goes first")

  -- 5. settle: the least it waits for the child to go idle ------------------------------------------------------------
  local busy_for = { lua = "vim.defer_fn(function() vim.g.quiet = 1 end, 800)" }
  eq(
    run({ busy_for, { settle = 100 } }).status,
    "fail",
    "a settle shorter than a pending timer fails"
  )
  res = run({ busy_for, { settle = 100 }, { expect = "vim.g.quiet == 1" } }, { settle = 5000 })
  eq(res.status, "pass", "limits.settle lets it wait for the timer: " .. vim.inspect(res.failures))

  vim.fn.delete(root, "rf")
end
