-- TESTS/testing/kit_wait_spec.lua -- `kit.wait_until(pred, opts)` and `kit.settle(ms)` (B5): waiting with a purpose. A
-- condition that never becomes true is a failed check that says what and how long, at the spec's line; one that does
-- gives its value back. `settle` sleeps on purpose while the event loop runs.

-- The spec times short waits; every check reads a value or a message, not the clock.
-- @cache-allow time

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  -- ── in a case of its own, so the failed checks are read, not booked on this spec ──
  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "wait" })
  local n = 0
  local got = kit.wait_until(function()
    n = n + 1
    return n >= 3 and { ready = n }
  end, { timeout = 1000, what = "the server attaches", interval = 1 })
  local line = debug.getinfo(1, "l").currentline + 1
  local never = kit.wait_until(function()
    return false
  end, { timeout = 30, what = "the float opens" })
  local scheduled = false
  vim.schedule(function()
    scheduled = true
  end)
  kit.settle(20)
  local case = a.end_case()

  eq(got, { ready = 3 }, "the value of the predicate comes back")
  eq(never, nil, "nil after a timeout")
  ok(scheduled, "settle runs the event loop")
  local passed, failed
  for _, e in ipairs(case.assertions) do
    if e.ok then
      passed = e
    else
      failed = e
    end
  end
  eq(passed and passed.msg, "the server attaches", "a condition that became true is a passed check")
  eq(failed and failed.msg, "the float opens: not true after 30 ms", "what and how long")
  eq(failed and failed.line, line, "at the spec's line")
  eq(case.status, "fail")

  -- default name of the condition, arguments refused
  local b = assert_mod.new({ kit = true })
  b.begin_case({ file = "x", name = "default" })
  kit.wait_until(function()
    return nil
  end, { timeout = 1 })
  local c2 = b.end_case()
  eq(c2.assertions[1] and c2.assertions[1].msg, "the condition: not true after 1 ms")
  ok(not pcall(kit.wait_until, "x"), "pred is a function")
  ok(not pcall(kit.wait_until, function() end, { timeout = -1 }), "a timeout is not negative")
  ok(not pcall(kit.wait_until, function() end, { timeout = 1.5 }), "a timeout is whole ms")
  ok(not pcall(kit.wait_until, function() end, { timeout = 600001 }), "at most 10 minutes")
  ok(not pcall(kit.settle, "x"), "settle takes ms")

  -- an error in the predicate is not swallowed
  local okp, errp = pcall(kit.wait_until, function()
    error("pred broke")
  end, { timeout = 50 })
  ok(not okp)
  has(tostring(errp), "pred broke")

  -- without a runner: a timeout raises FAIL
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local root = S.new_root()
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local ok1, e1 = pcall(kit.wait_until, function() return false end, { timeout = 5, what = 'x' })",
      "local v = kit.wait_until(function() return 7 end)",
      "io.write(tostring(ok1), '|', tostring(e1), '|', tostring(v), '\\n')",
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(
    ((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""),
    "false|FAIL x: not true after 5 ms|7\n"
  )
  S.cleanup()
end
