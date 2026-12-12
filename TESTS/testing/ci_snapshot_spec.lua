-- TESTS/testing/ci_snapshot_spec.lua -- testing.ci.snapshot without a run: what a failed `git worktree add` says
-- (a timeout under load was an empty message and an UNCLASSIFIED verdict) and the limit of that call.

---@diagnostic disable: need-check-nil, duplicate-set-field

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end
  local snapshot = require("testing.ci.snapshot")
  local saved = {
    system = snapshot.system,
    in_temp = snapshot.in_temp,
    temp_dir = snapshot.temp_dir,
  }
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-snapshot"
  vim.fn.mkdir(tmp, "p")
  snapshot.in_temp = false
  local opts = { state_dir = tmp .. "/state" }
  local sha = ("a"):rep(40)

  -- a `git worktree add` that git ends with a code and nothing on stderr: the message says the code, a timeout as such,
  -- and stdout when stderr is empty; the call gets its own limit, other git calls keep theirs
  do
    local waits = {}
    local answer
    local function fake_system(argv)
      return {
        wait = function(_, ms)
          waits[#waits + 1] = { argv[2] == "-c" and argv[4] or argv[2], ms }
          return answer
        end,
      }
    end
    snapshot.system = fake_system
    answer = { code = 124, stdout = "", stderr = "" }
    local snap, why = snapshot.create(tmp .. "/repo", sha, opts)
    eq(snap, nil, "create: a timed-out worktree add gives no snapshot")
    has(why, "git worktree add aaaaaaaaaaaa:", "create: the message names the call")
    has(
      why,
      ("timed out after %d s"):format(snapshot.WORKTREE_ADD_LIMIT_MS / 1000),
      "create: ... and a timeout as such"
    )
    eq(
      waits[#waits],
      { "worktree", snapshot.WORKTREE_ADD_LIMIT_MS },
      "create: worktree add waits its own limit"
    )
    answer = { code = 128, stdout = "fatal-ish on stdout\n", stderr = "" }
    why = select(2, snapshot.create(tmp .. "/repo", sha, opts))
    has(why, "exit 128", "create: another failure names the exit code")
    has(why, "fatal-ish on stdout", "create: ... and stdout when stderr is empty")
    answer = { code = 128, stdout = "noise", stderr = "fatal: invalid reference\n" }
    why = select(2, snapshot.create(tmp .. "/repo", sha, opts))
    has(why, "fatal: invalid reference", "create: stderr when there is one")
    ok(not why:find("noise", 1, true), "create: ... and then not stdout")
    -- the warm snapshot's worktree add says the same
    answer = { code = 124, stdout = "", stderr = "" }
    local wsnap, wwhy = snapshot.warm(tmp .. "/repo", sha, opts)
    eq(wsnap, nil, "warm: a timed-out worktree add gives no snapshot")
    has(wwhy, "timed out after", "warm: ... and says it timed out")
    eq(waits[#waits][2], snapshot.WORKTREE_ADD_LIMIT_MS, "warm: worktree add waits its own limit")
    answer = { code = 0, stdout = ("b"):rep(40) .. "\n", stderr = "" }
    snapshot.parent(tmp .. "/repo", sha)
    eq(
      waits[#waits],
      { "rev-parse", snapshot.GIT_LIMIT_MS },
      "other git calls keep the short limit"
    )
    snapshot.system = saved.system
  end

  snapshot.system, snapshot.in_temp, snapshot.temp_dir = saved.system, saved.in_temp, saved.temp_dir
  vim.fn.delete(tmp, "rf")
end
