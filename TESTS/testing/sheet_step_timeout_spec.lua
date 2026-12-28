-- TESTS/testing/sheet_step_timeout_spec.lua -- the RPC limit of an rpc sheet's steps. A `lua` step whose code computes
-- before it returns (`:checkhealth` in testing.commands: 7 s alone) gets `timeout` as the limit of that one call, and
-- a poll of a `wait` may take as long as the wait itself: a child still busy with the step before answers it only
-- then; keys that run a command that computes take a `timeout` too. The spec lowers the RPC limit to 500 ms, so a call of 1.5 s stands for the busy child under load.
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
  local sheet = require("testing.sheet")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-step-timeout"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write("vim.o.swapfile = false\n")
  f:close()

  -- a loop, not `vim.wait`: an editor in `vim.wait` still answers RPC calls, a computing one does not
  local BUSY = "local t0 = vim.uv.hrtime(); while vim.uv.hrtime() - t0 < 1.5e9 do end"
  local function run(steps)
    local s = assert(sheet.validate({
      id = "t.timeout",
      title = "T",
      sizes = { { rows = 12, cols = 50 } },
      steps = steps,
    }))
    return sheet.run(s, { root = root, ci = true, spawn = { call_timeout_ms = 500 } })
  end

  -- 1. the RPC limit holds without `timeout` (else the cases below prove nothing) --------------------------------------
  eq(run({ { lua = BUSY } }).status, "fail", "a lua step past the RPC limit fails")

  -- 2. a lua step with its own timeout waits for the call ---------------------------------------------------------------
  local res =
    run({ { lua = BUSY .. "; vim.g.done = 1", timeout = 5000 }, { expect = "vim.g.done == 1" } })
  eq(
    res.status,
    "pass",
    "a lua step with timeout = 5000 outlives the RPC limit: " .. vim.inspect(res.failures)
  )

  -- 3. a poll of a wait may take as long as the wait ------------------------------------------------------------------
  res = run({
    { lua = "function _G.busy() " .. BUSY .. "; vim.g.done = 1 end" },
    { input = ":lua _G.busy()<CR>", note = "the child is busy for 1.5 s" },
    { wait = "vim.g.done == 1", timeout = 5000 },
  })
  eq(res.status, "pass", "a wait of 5 s on a busy child is green: " .. vim.inspect(res.failures))

  -- 4. keys that run a command that computes (`:checkhealth`): the feed answers once the typeahead is empty, so they
  -- ran into the RPC limit under load (cmdlog.nvim, 2026-11-29: `RPC call nvim_feedkeys timed out after 10000 ms`);
  -- a keys step has a limit of its own (`KEYS_TIMEOUT_MS`, 60 s: 21 sheets in 10 repositories ran `:checkhealth` as
  -- keys) and takes `timeout` like a lua step ---------------------------------------------------------------------------
  local driver = require("testing.sheet.driver_rpc")
  local define = { lua = "function _G.busy() " .. BUSY .. "; vim.g.done = 1 end" }
  res = run({ define, { keys = ":lua _G.busy()<CR>" }, { expect = "vim.g.done == 1" } })
  eq(
    res.status,
    "pass",
    "keys outlive the RPC limit of the child without a timeout: " .. vim.inspect(res.failures)
  )
  local saved_keys = driver.KEYS_TIMEOUT_MS
  driver.KEYS_TIMEOUT_MS = 300
  eq(
    run({ define, { keys = ":lua _G.busy()<CR>" } }).status,
    "fail",
    "keys past their own limit fail"
  )
  res = run({
    define,
    { keys = ":lua _G.busy()<CR>", timeout = 5000 },
    { expect = "vim.g.done == 1" },
  })
  driver.KEYS_TIMEOUT_MS = saved_keys
  eq(
    res.status,
    "pass",
    "keys with timeout = 5000 outlive that limit: " .. vim.inspect(res.failures)
  )
  ok(
    sheet.validate({ id = "a", title = "T", steps = { { lua = "x()", timeout = 100 } } }) ~= nil,
    "lua takes a timeout"
  )
  ok(
    sheet.validate({ id = "a", title = "T", steps = { { keys = "x", timeout = 100 } } }) ~= nil,
    "keys take a timeout"
  )
  local _, err =
    sheet.validate({ id = "a", title = "T", steps = { { input = "x", timeout = 100 } } })
  ok(
    tostring(err):find(
      "timeout belongs to a wait, prompt, close, exit, lua, keys, steady, measure, expect, keep, call, control, clipboard, window, tray or notice step",
      1,
      true
    ) ~= nil,
    "input: " .. tostring(err)
  )

  -- 5. a measure's timeout is the RPC limit of each reading -------------------------------------------------------------
  local slow = "(function() " .. BUSY .. "; return 7 end)()"
  eq(
    run({ { measure = slow, name = "slow" } }).status,
    "fail",
    "a reading past the RPC limit fails"
  )
  res = run({ { measure = slow, name = "slow", runs = 2, timeout = 5000 } })
  eq(
    { res.status, res.measures and res.measures[1].values },
    { "pass", { 7, 7 } },
    "a measure with timeout = 5000 outlives the RPC limit, each reading: "
      .. vim.inspect(res.failures)
  )

  -- a reading of nil is asked once: the step is red, not green with the answer of a second call
  local first_nil = "(function() vim.g.reads = (vim.g.reads or 0) + 1; "
    .. "if vim.g.reads == 1 then return nil end; return 5 end)()"
  res = run({ { measure = first_nil, name = "once", timeout = 5000 } })
  eq(res.status, "fail", "a reading of nil with a timeout is red: " .. vim.inspect(res.measures))

  vim.fn.delete(root, "rf")
end
