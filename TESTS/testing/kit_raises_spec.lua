-- TESTS/testing/kit_raises_spec.lua -- `kit.raises(fn, ...)` (B8): `fn` must raise; the error comes back and a passed
-- check is booked, or a failed check `expected an error, got none` at the spec's line. Built on `a.ask` as `a.error`:
-- a failed check inside `fn` raises there and is the error. Also under the project's own harness.lua.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "raises" })
  local err = kit.raises(function(x)
    error({ code = x })
  end, 7)
  local text = kit.raises(error, "plain message", 0)
  local line = debug.getinfo(1, "l").currentline + 1
  local none = kit.raises(function() end)
  local inner = kit.raises(function()
    a.eq(1, 2, "a check inside")
  end)
  local case = a.end_case()
  eq(err, { code = 7 }, "the error as fn raised it, with the arguments passed on")
  eq(text, "plain message")
  eq(none, nil, "no error: nil")
  has(
    tostring(inner),
    "a check inside",
    "a failed check inside fn raises there and is the error (as a.error)"
  )
  local fails, passes = {}, 0
  for _, e in ipairs(case.assertions) do
    if e.ok then
      passes = passes + 1
    else
      fails[#fails + 1] = e
    end
  end
  eq(passes, 3, "a passed check for each error")
  eq(#fails, 1, "the check inside fn is not booked on its own: " .. vim.inspect(fails))
  eq(fails[1] and fails[1].msg, "expected an error, got none")
  eq(fails[1] and fails[1].line, line, "at the spec's line")
  ok(not pcall(kit.raises, "x"), "fn is a function")

  -- the project's own harness.lua: the block asks through the case of the runner
  local root = S.new_root()
  S.write(
    root .. "/TESTS/harness.lua",
    'local H = {}\nfunction H.ok(v, msg) if not v then error("FAIL " .. tostring(msg)) end end\nreturn H\n'
  )
  local spec = table.concat({
    "return function(H)",
    '  local kit = require("testing.kit")',
    '  local e = kit.raises(function() error("expected boom", 0) end)',
    '  H.ok(e == "expected boom", "the error comes back")',
    "  kit.raises(function() end)",
    "end",
  }, "\n")
  local files = S.project(root, { ["TESTS/r_spec.lua"] = spec }, { "TESTS/r_spec.lua" }, "h")
  local report = require("testing.run.inproc").run({ root = root, files = files })
  local c = report.result.cases[1] or {}
  eq(c.status, "fail", "the missing error makes the file red")
  local found
  for _, e in ipairs(c.assertions or {}) do
    if e.msg == "expected an error, got none" then
      found = e
    end
  end
  ok(found and found.line == 5, "booked with the spec's line: " .. vim.inspect(found))

  -- without a runner: pcall, a missing error raises FAIL
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local e = kit.raises(error, 'x', 0)",
      "local ok1, e1 = pcall(kit.raises, function() end)",
      "io.write(tostring(e), '|', tostring(ok1), '|', tostring(e1), '\\n')",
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
    "x|false|FAIL expected an error, got none\n"
  )
  S.cleanup()
end
