-- TESTS/testing/ci_commit_skip_uncacheable_spec.lua -- `ci commit -- --cached --skip-uncacheable`: the spec files
-- without a cache key were checked nowhere, so the commit is neither `clean` nor `known-red`: it is `unclassified`,
-- and not kept. A `regression` stays one, and the rerun of a new finding drops the option.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "su")
  local eq, has, call = S.eq, S.has, S.call
  local commit = require("testing.ci.commit")

  -- the option is for a machine of one's own: a run with CI set refuses it, and this spec runs in the CI too
  local ci = vim.env.CI
  vim.env.CI = nil

  local OPTS = { "--", "--cached", "--skip-uncacheable" }
  local LEFT_OUT = "on purpose (--skip-uncacheable)"

  -- b reads the clock: it has no cache key, and it would fail if it ran
  local root = S.project("proj", {
    ["gate.txt"] = "green\n",
    ["TESTS/b_spec.lua"] = "return function(H)\n  H.ok(os.time() < 0, 'b fails')\nend\n",
  })
  local c2 = S.commit(root, { ["lua/proj/x.lua"] = "return 1\n" }, "a change")
  do
    local r = call(root, c2, "--agent", unpack(OPTS))
    eq(r.code, 1, "green, a file left out: exit 1")
    has(r.first, "UNCLASSIFIED", "... not clean")
    has(r.out, LEFT_OUT, "... and why")
    local again = call(root, c2, "--agent", unpack(OPTS))
    eq(again.out:find("(kept result)", 1, true), nil, "... and nothing was kept")
  end

  local c3 = S.commit(root, { ["gate.txt"] = "red\n" }, "turn the gate red")
  local c4 = S.commit(root, { ["lua/proj/x.lua"] = "return 2\n" }, "the gate stays red")
  do
    local r = call(root, c4, "--agent", unpack(OPTS))
    has(r.first, "UNCLASSIFIED", "red at the base too, a file left out: not known-red")
    has(r.out, LEFT_OUT, "... and why")
    local new = call(root, c3, "--agent", unpack(OPTS))
    has(new.first, "REGRESSION", "a new red step stays a regression")
  end

  -- the rerun names its files: one without a key would be left out there and read as flaky
  do
    local run_ci, seen = commit.run_ci, nil
    commit.run_ci = function(_, _, _, suite_args)
      seen = suite_args
      return commit.EXIT_USAGE, nil, ""
    end
    local item = { step = "suite", file = "TESTS/a_spec.lua", text = "boom" }
    commit.confirm({}, root, nil, { item }, { "--cached", "--skip-uncacheable" })
    eq(seen, { "--cached", "--file", "TESTS/a_spec.lua" }, "the rerun has no --skip-uncacheable")
    commit.run_ci = run_ci
  end

  vim.env.CI = ci
  S.cleanup()
end
