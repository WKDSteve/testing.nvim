-- TESTS/testing/ci_commit_false_green_spec.lua -- the ways `ci commit` could say more than its runs showed: a commit
-- run that exits 0 without a document is not clean. The pipeline and the snapshots are stand-ins: no process starts.

---@diagnostic disable: need-check-nil, missing-fields, duplicate-set-field

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local commit = require("testing.ci.commit")
  local snapshot = require("testing.ci.snapshot")

  -- (short: the kept results lie below it, and Windows ends a path at 260 characters)
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-fg"
  vim.fn.mkdir(tmp, "p")
  local saved = {
    create = snapshot.create,
    remove = snapshot.remove,
    parent = snapshot.parent,
    changed = snapshot.changed_files,
    run_ci = commit.run_ci,
    runner_key = commit.runner_key,
  }
  snapshot.parent = function()
    return ("b"):rep(40)
  end
  snapshot.changed_files = function()
    return { "lua/x.lua" }
  end
  snapshot.create = function(_, sha)
    return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
  end
  snapshot.remove = function()
    return true
  end
  commit.runner_key = function()
    return "runner-1"
  end
  local sha = ("a"):rep(40)
  local function parse(...)
    local args = commit.parse({ sha, ... })
    args.state_dir = tmp
    return args
  end

  -- exit 0 and no document: nothing says that anything ran
  commit.run_ci = function()
    return 0, nil, "", "", "testing ci ended with exit 0 and wrote no readable document (x.json)"
  end
  local r = commit.check(tmp, sha, parse(), function() end)
  eq(r.verdict, "infra", "exit 0 without a document is no verdict")
  eq(r.exit, commit.EXIT_INFRA, "... and exit 3")
  ok(
    table.concat(r.problems, "\n"):find("no readable document", 1, true) ~= nil,
    "... with the reason"
  )
  r = commit.check(tmp, sha, parse(), function() end)
  eq(r.reused, false, "... and nothing was kept: it is asked again")

  -- LuaLS could not check the base: every finding counts, but the base is asked again next time
  local land = require("testing.ci.land")
  local saved_land = {
    step = land.deps.luals_step,
    base = land.deps.luals_base,
    conditions = land.luals_conditions,
    lint = land.luals_lint,
    findings = land.luals_findings,
  }
  land.deps.luals_step = function()
    return "luals"
  end
  land.luals_conditions = function()
    return nil
  end
  land.luals_lint = function()
    return 1, "out"
  end
  land.luals_findings = function()
    return { { line = "lua/x.lua:1:1: an old warning" } }
  end
  local asked = 0
  land.deps.luals_base = function()
    asked = asked + 1
    return 3, "no verdict"
  end
  local args = parse()
  r = commit.check(tmp, ("c"):rep(40), args, function() end)
  eq(r.verdict, "regression", "base not checked: every finding counts")
  r = commit.check(tmp, ("c"):rep(40), args, function() end)
  eq({ r.reused, asked }, { false, 2 }, "... and nothing was kept: the base is asked again")
  land.deps.luals_step, land.deps.luals_base = saved_land.step, saved_land.base
  land.luals_conditions, land.luals_lint = saved_land.conditions, saved_land.lint
  land.luals_findings = saved_land.findings

  snapshot.create, snapshot.remove = saved.create, saved.remove
  snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
  commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
  vim.fn.delete(tmp, "rf")
end
