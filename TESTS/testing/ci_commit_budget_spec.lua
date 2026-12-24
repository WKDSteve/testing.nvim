-- TESTS/testing/ci_commit_budget_spec.lua -- `ci commit -- --time-budget <t>`: the spec files the budget left unrun
-- were checked nowhere, so the commit is neither `clean` (a green suite) nor `known-red`: it is `unclassified`, and
-- not kept. A budget that reaches every file changes nothing, and a `regression` stays one.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "cb")
  local eq, has, call = S.eq, S.has, S.call
  local commit = require("testing.ci.commit")

  -- two files that each take longer than the budget: whichever starts first, the other one never does
  local SLOW = "return function(H)\n  vim.wait(5000)\n  H.ok(true, 'fine')\nend\n"
  local BUDGET = "--time-budget=4s"
  local NOT_RUN = "did not run every spec file"

  local root, c1 = S.project("proj", {
    ["gate.txt"] = "green\n",
    ["TESTS/a_spec.lua"] = SLOW,
    ["TESTS/b_spec.lua"] = SLOW,
  })

  do
    -- a root commit: an `unclassified` of one is normally kept, this one depends on the clock
    local r = call(root, c1, "--agent", "--", BUDGET)
    eq(r.code, 1, "green, files left out: exit 1")
    has(r.first, "UNCLASSIFIED", "... not clean")
    has(r.out, NOT_RUN, "... and why")
    local again = call(root, c1, "--agent", "--", BUDGET)
    eq(again.out:find("(kept result)", 1, true), nil, "... and nothing was kept")
  end

  local c2 = S.commit(root, { ["lua/proj/x.lua"] = "return 1\n" }, "a change")
  do
    local r = call(root, c2, "--agent", "--", BUDGET)
    eq(r.code, 1, "green with a base, files left out: exit 1")
    has(r.first, "UNCLASSIFIED", "... not clean either")
    local wide = call(root, c2, "--agent", "--", "--time-budget=10m")
    eq(wide.code, 0, "a budget that reaches every file: exit 0")
    has(wide.first, "CLEAN", "... clean")
  end

  local c3 = S.commit(root, { ["gate.txt"] = "red\n" }, "turn the gate red")
  local c4 = S.commit(root, { ["lua/proj/x.lua"] = "return 2\n" }, "the gate stays red")
  do
    local r = call(root, c4, "--agent", "--", BUDGET)
    eq(r.code, 1, "red at the base too, files left out: exit 1")
    has(r.first, "UNCLASSIFIED", "... not known-red")
    has(r.out, NOT_RUN, "... and why")
    local new = call(root, c3, "--agent", "--", BUDGET)
    has(new.first, "REGRESSION", "a new red step stays a regression")
  end

  -- the rerun of a new finding names its files: a budget there would leave one out, and it would read as flaky
  do
    local run_ci, seen = commit.run_ci, nil
    commit.run_ci = function(_, _, _, suite_args)
      seen = suite_args
      return commit.EXIT_USAGE, nil, ""
    end
    local item = { step = "suite", file = "TESTS/a_spec.lua", text = "boom" }
    for _, words in ipairs({ { "--time-budget", "4s" }, { BUDGET } }) do
      commit.confirm({}, root, nil, { item }, vim.list_extend({ "--cached" }, words))
      eq(seen, { "--cached", "--file", "TESTS/a_spec.lua" }, "the rerun has no " .. words[1])
    end
    commit.run_ci = run_ci
  end

  S.cleanup()
end
