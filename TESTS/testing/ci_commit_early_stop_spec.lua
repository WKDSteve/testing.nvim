-- TESTS/testing/ci_commit_early_stop_spec.lua -- `ci commit -- -x` (or `--maxfail`): the suite ends at its first
-- failures, so a red run says nothing about the files behind the stop and is neither `known-red` nor `flaky`. The
-- pipeline and the snapshots are stand-ins: no process starts.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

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
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-es"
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

  -- the same red step at the commit and at the base: nothing is new
  local red_step
  commit.run_ci = function()
    local finding = { file = "TESTS/a_spec.lua", spec = "TESTS/a_spec.lua", text = "boom" }
    return 1, { steps = { { name = red_step, state = "red", findings = { finding } } } }, ""
  end
  local function check(...)
    local args = commit.parse({ sha, ... })
    args.state_dir = tmp
    return commit.check(tmp, sha, args, function() end)
  end

  red_step = "suite"
  eq(check().verdict, "known-red", "every file ran: known-red")
  for _, option in ipairs({ "-x", "--maxfail=1", "--maxfail=3" }) do
    local r = check("--", option)
    eq({ r.verdict, r.exit }, { "unclassified", commit.EXIT_FAILED }, option .. ": no verdict")
    ok(
      table.concat(r.problems, "\n"):find("stopped early", 1, true) ~= nil,
      option .. ": ... and why"
    )
    eq(check("--", option).reused, false, option .. ": ... and nothing was kept")
  end

  -- red elsewhere: the suite was green, so it ran every file
  red_step = "gate"
  eq(check("--", "-x").verdict, "known-red", "-x with a green suite: known-red")

  -- --recall does not repeat a known-red another runner said
  do
    eq(#commit.recall(tmp, { sha }, tmp).commits > 0, true, "recall: the same runner")
    commit.runner_key = function()
      return "runner-2"
    end
    local other = commit.recall(tmp, { sha }, tmp)
    eq({ #other.commits, other.unknown }, { 0, { sha } }, "recall: another runner")
    commit.runner_key = function()
      return "runner-1"
    end
  end

  -- a step ended at its time limit at the base found nothing there: the red step at the commit is not "known"
  commit.run_ci = function(snap)
    local step = { name = "gate", state = "red", findings = {} }
    if snap.sha ~= sha then
      step.reason = "timed out after 5 ms"
    end
    return 1, { steps = { step } }, ""
  end
  local slow = check("--force")
  eq({ slow.verdict, #slow.known }, { "unclassified", 0 }, "base at its time limit: not known")
  ok(
    table.concat(slow.problems, "\n"):find("or at the base: gate", 1, true) ~= nil,
    "base at its time limit: named: " .. vim.inspect(slow.problems)
  )
  eq(slow.exit ~= 0, true, "base at its time limit: not green")

  -- the other way round: ended at the commit after it had printed what the base has too
  commit.run_ci = function(snap)
    local step =
      { name = "gate", state = "red", findings = { { file = "lua/x.lua", text = "boom" } } }
    if snap.sha == sha then
      step.reason = "timed out after 5 ms"
    end
    return 1, { steps = { step } }, ""
  end
  -- (nothing kept from the cases before)
  vim.fn.delete(tmp, "rf")
  vim.fn.mkdir(tmp, "p")
  local cut_off = check()
  eq(
    { cut_off.verdict, #cut_off.known, #cut_off.fixed },
    { "infra", 0, 0 },
    "commit at its time limit"
  )
  ok(cut_off.exit ~= 0, "commit at its time limit: not green")
  eq(check().reused, false, "commit at its time limit: not kept")

  ok(
    table.concat(cut_off.problems, "\n"):find("not compared: lua/x.lua boom", 1, true) ~= nil,
    "commit at its time limit: what it found is named: " .. vim.inspect(cut_off.problems)
  )
  -- the base green in it: still not compared, and nothing of it is kept as a regression
  commit.run_ci = function(snap)
    local step = { name = "gate", state = "green", findings = {} }
    if snap.sha == sha then
      step = { name = "gate", state = "red", reason = "timed out after 5 ms", findings = {} }
    end
    return snap.sha == sha and 1 or 0, { steps = { step } }, ""
  end
  vim.fn.delete(tmp, "rf")
  vim.fn.mkdir(tmp, "p")
  local alone = check()
  eq({ alone.verdict, #alone.new }, { "infra", 0 }, "commit at its time limit, base green")
  ok(alone.exit ~= 0, "commit at its time limit, base green: not green")

  -- a spec file red at a time limit or a dead editor at both ends was not run to the end there: not "known"
  for _, status in ipairs({ "timeout", "crash" }) do
    commit.run_ci = function()
      local finding =
        { file = "TESTS/a_spec.lua", spec = "TESTS/a_spec.lua", text = status .. " a: gone" }
      return 1, { steps = { { name = "suite", state = "red", findings = { finding } } } }, ""
    end
    vim.fn.delete(tmp, "rf")
    vim.fn.mkdir(tmp, "p")
    local half = check()
    eq(
      { half.verdict, #half.known, #half.new },
      { "unclassified", 0, 0 },
      status .. " at both ends"
    )
    ok(half.exit ~= 0, status .. " at both ends: not green")
    local said = table.concat(half.problems, "\n")
    ok(
      said:find("did not run to the end", 1, true) ~= nil
        and said:find("not compared: TESTS/a_spec.lua " .. status, 1, true) ~= nil,
      status .. " at both ends: file and reason are named: " .. said
    )
  end

  -- a list longer than what is named says how much is left out
  do
    local many, problems = {}, {}
    for i = 1, commit.MAX_UNCHECKED_LISTED + 3 do
      many[i] = { step = "suite", spec = "TESTS/a_spec.lua", text = "timeout " .. i }
    end
    commit.name_unseen(problems, many)
    eq(#problems, commit.MAX_UNCHECKED_LISTED + 2, "head line, the listed ones, the rest")
    eq(problems[#problems], "... and 3 more not listed", "the rest is counted")
  end

  snapshot.create, snapshot.remove = saved.create, saved.remove
  snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
  commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
  vim.fn.delete(tmp, "rf")
end
