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

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-commit-false-green"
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

  snapshot.create, snapshot.remove = saved.create, saved.remove
  snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
  commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
  vim.fn.delete(tmp, "rf")
end
