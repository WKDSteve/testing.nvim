-- TESTS/testing/kit_spec.lua -- `testing.kit`, the ground of the optional building blocks of specs: what a block
-- replaces or creates is undone when the case ends (newest first, also after a failed check or an error), and a check
-- of a block lands in the case the runner has open, with the spec's line, under every dialect. Without a runner the
-- kit says so instead of leaving things behind.

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")
  local this = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))
  ---The lines a cleanup wrote, none when it never ran (no file).
  ---@param path string
  ---@return string[]
  local function read(path)
    return vim.fn.filereadable(path) == 1 and vim.fn.readfile(path) or {}
  end

  -- ── the kernel: cleanups of a case, the stack of runner contexts ──
  local outer = assert_mod.host()
  ok(outer ~= nil, "this spec runs under the runner: its context is the host")

  local a = assert_mod.new({ kit = true })
  local log = {}
  a.begin_case({ file = "x", name = "cleanups" })
  eq(assert_mod.host(), a, "a runner context with an open case is the host")
  kit.defer(function()
    log[#log + 1] = "first"
  end)
  a.defer(function()
    log[#log + 1] = "second"
    a.defer(function()
      log[#log + 1] = "deferred by a cleanup"
    end)
  end)
  kit.defer(function()
    error("boom")
  end)
  kit.defer(function()
    log[#log + 1] = "last"
  end)
  local line = debug.getinfo(1, "l").currentline + 1
  kit.check(false, "a check of a block")
  local case = a.end_case()
  eq(
    log,
    { "last", "second", "deferred by a cleanup", "first" },
    "newest first; a cleanup may defer another"
  )
  eq(assert_mod.host(), outer, "the case ended: the host is the runner of this spec again")
  eq(case.status, "fail")
  local by_kind = {}
  for _, e in ipairs(case.assertions) do
    by_kind[e.kind] = e
  end
  local cleanup, check = by_kind.cleanup or {}, by_kind.ok or {}
  eq(cleanup.ok, false, "a cleanup that raises is a failed check")
  has(tostring(cleanup.msg), "cleanup failed: ")
  has(tostring(cleanup.msg), "boom")
  eq(check.msg, "a check of a block")
  eq(check.line, line, "the place of the check is the spec's line, not the kit's")
  eq(check.file and vim.fs.normalize(check.file), this)

  local okd, errd = pcall(a.defer, function() end)
  ok(not okd and tostring(errd):find("without an open case", 1, true), "defer needs an open case")
  okd, errd = pcall(a.defer, "x")
  ok(not okd and tostring(errd):find("takes a function", 1, true))

  -- a context that does not run spec bodies (a helper context of a dialect) is never the host
  local helper = assert_mod.new()
  helper.begin_case({ file = "y", name = "helper" })
  eq(assert_mod.host(), outer, "a context without opts.kit is not the host")
  helper.end_case()

  -- runs inside a case (the runner's own specs): the innermost context is the host, until its case ends
  local first, second = assert_mod.new({ kit = true }), assert_mod.new({ kit = true })
  first.begin_case({ file = "z", name = "outer" })
  second.begin_case({ file = "z", name = "inner" })
  eq(assert_mod.host(), second)
  second.end_case()
  eq(assert_mod.host(), first)
  first.end_case()
  eq(assert_mod.host(), outer)

  -- ── kit.scope ──
  log = {}
  local r1, r2 = kit.scope(function(x)
    kit.defer(function()
      log[#log + 1] = "outer scope"
    end)
    kit.scope(function()
      kit.defer(function()
        log[#log + 1] = "inner scope"
      end)
    end)
    eq(log, { "inner scope" }, "an inner scope undoes its own when it ends")
    return x, x + 1
  end, 1)
  eq({ r1, r2, log }, { 1, 2, { "inner scope", "outer scope" } }, "the values of fn come back")

  log = {}
  local oks, errs = pcall(kit.scope, function()
    kit.defer(function()
      log[#log + 1] = "undone"
    end)
    error({ code = 7 })
  end)
  ok(
    not oks and type(errs) == "table" and errs.code == 7,
    "the error of fn is raised again unchanged"
  )
  eq(log, { "undone" }, "also when fn raised")

  oks, errs = pcall(kit.scope, function()
    kit.defer(function()
      error("cleanup broke")
    end)
    kit.defer(function()
      log[#log + 1] = "still undone"
    end)
  end)
  ok(not oks, "a failed cleanup raises")
  has(tostring(errs), "testing.kit: cleanup failed: ")
  has(tostring(errs), "cleanup broke")
  eq(log[#log], "still undone", "after all cleanups ran")
  ok(not pcall(kit.scope, "x"), "scope takes a function")

  -- ── through the runner: busted (a case that raises too) and the project's own harness.lua ──
  local root = S.new_root()
  local trace = root .. "/trace.txt"
  local function writer(word)
    return ("vim.fn.writefile({ %q }, %q, 'a')"):format(word, trace)
  end
  local busted_spec = table.concat({
    'local kit = require("testing.kit")',
    'describe("kit", function()',
    '  it("defers", function()',
    "    kit.defer(function() " .. writer("one") .. " end)",
    "    assert.is_true(true)",
    "  end)",
    '  it("sees the first one undone", function()',
    "    assert.are.same({ 'one' }, vim.fn.readfile(" .. ("%q"):format(trace) .. "))",
    "    kit.defer(function() " .. writer("two") .. " end)",
    "  end)",
    '  it("raises", function()',
    "    kit.defer(function() " .. writer("three") .. " end)",
    '    error("the case raises")',
    "  end)",
    "end)",
  }, "\n")
  local harness = table.concat({
    "local H = { checks = 0 }",
    "function H.ok(v, msg)",
    "  H.checks = H.checks + 1",
    '  if not v then error("FAIL " .. tostring(msg)) end',
    "end",
    "return H",
  }, "\n")
  local inproc = require("testing.run.inproc")
  local files = S.project(
    root,
    { ["TESTS/a_spec.lua"] = busted_spec },
    { "TESTS/a_spec.lua" },
    "busted"
  )
  local report = inproc.run({ root = root, files = files })
  local statuses = {}
  for _, c in ipairs(report.result.cases) do
    statuses[#statuses + 1] = c.name .. ":" .. c.status
  end
  eq(
    statuses,
    { "defers:pass", "sees the first one undone:pass", "raises:error" },
    vim.inspect(statuses)
  )
  eq(read(trace), { "one", "two", "three" }, "undone after each case, also after an error")

  local hroot = S.new_root()
  trace = hroot .. "/trace.txt"
  S.write(hroot .. "/TESTS/harness.lua", harness)
  local harness_spec = table.concat({
    "return function(H)",
    '  local kit = require("testing.kit")',
    "  kit.defer(function() " .. writer("harness") .. " end)",
    '  H.ok(true, "own check")',
    '  kit.check(false, "a block says no")',
    "end",
  }, "\n")
  files = S.project(hroot, { ["TESTS/b_spec.lua"] = harness_spec }, { "TESTS/b_spec.lua" }, "h")
  report = inproc.run({ root = hroot, files = files })
  local hcase = report.result.cases[1] or {}
  eq(hcase.status, "fail", "the project's own harness: the block's check makes the file red")
  local found
  for _, e in ipairs(hcase.assertions or {}) do
    if e.msg == "a block says no" then
      found = e
    end
  end
  ok(
    found and found.ok == false and found.line == 5,
    "booked with the spec's line: " .. vim.inspect(found)
  )
  eq(read(trace), { "harness" }, "undone at the end of the file")

  -- ── in a child editor (isolated run): the child's runner is the host there ──
  local croot = S.new_root()
  trace = croot .. "/trace.txt"
  local child_spec = table.concat({
    'local kit = require("testing.kit")',
    'describe("child", function()',
    '  it("defers", function()',
    "    kit.defer(function() " .. writer("child") .. " end)",
    "    assert.is_true(true)",
    "  end)",
    "end)",
  }, "\n")
  files = S.project(croot, { ["TESTS/c_spec.lua"] = child_spec }, { "TESTS/c_spec.lua" }, "busted")
  report = S.run(croot, files)
  eq(
    report.result.cases[1] and report.result.cases[1].status,
    "pass",
    vim.inspect(report.result.cases)
  )
  eq(read(trace), { "child" }, "undone in the child")

  -- ── without a runner (`nvim -l`): the kit says so, a scope still works ──
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local ok1, e1 = pcall(kit.defer, function() end)",
      'io.write(tostring(ok1), "|", tostring(e1):find("nothing would undo this", 1, true) and "said" or tostring(e1), "\\n")',
      'local ok2, e2 = pcall(kit.check, false, "standalone")',
      'io.write(tostring(ok2), "|", tostring(e2), "\\n")',
      "local done = {}",
      'local r = kit.scope(function() kit.defer(function() done[#done + 1] = "x" end) return 7 end)',
      'io.write(tostring(r), "|", table.concat(done, ","), "|", tostring(kit.active()), "\\n")',
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  local out = ((res.stdout or "") .. (res.stderr or "")):gsub("\r", "")
  eq(res.code, 0, out)
  has(out, "false|said\n", "defer without a case or a scope says what is missing")
  has(out, "false|FAIL standalone\n", "a failed check raises FAIL without a runner")
  has(out, "7|x|false\n", "a scope undoes its own; nothing is active outside it")

  S.cleanup()
end
