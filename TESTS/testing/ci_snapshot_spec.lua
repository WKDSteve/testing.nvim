-- TESTS/testing/ci_snapshot_spec.lua -- testing.ci.snapshot without a run: what a failed `git worktree add` says
-- (a timeout under load was an empty message and an UNCLASSIFIED verdict), the limit of that call, `sweep` of warm
-- snapshots whose checkout is gone (short-lived worktrees filled the disk with them, 2026-12-08) and the space check.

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
    env_dir = snapshot.env_dir,
  }
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-snapshot"
  vim.fn.mkdir(tmp, "p")
  snapshot.in_temp = false
  -- the machine's own TESTING_SNAPSHOT_DIR does not count here
  snapshot.env_dir = function()
    return nil
  end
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
    -- decided 2026-12-12: 300 s for worktree add (a large checkout under load took longer than 120 s), 120 s for the rest
    eq(
      { snapshot.WORKTREE_ADD_LIMIT_MS, snapshot.GIT_LIMIT_MS },
      { 300000, 120000 },
      "limits: worktree add gets more time than the other git calls"
    )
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

    -- `wait` gives nil when git was killed at the limit but a process it started keeps the pipes open; its `tostring`
    -- was the whole reason once ("INFRA nil", 2026-12-16). A timeout, said as one
    snapshot.system = function()
      return { wait = function() end }
    end
    local none
    none, why = snapshot.changed_files(tmp .. "/repo", sha, ("c"):rep(40))
    eq(none, nil, "no result of wait: no files")
    eq(why, "git diff: timed out after 120 s (exit 124)", "no result of wait: a timeout")
    none, why = snapshot.resolve(tmp .. "/repo", "main")
    eq(none, nil, "no result of wait: no commit")
    eq(
      why,
      "git rev-parse main: timed out after 120 s (exit 124)",
      "resolve: a timeout is no unknown revision"
    )
    none, why = snapshot.parent(tmp .. "/repo", sha)
    eq(none, nil, "no result of wait: no parent")
    eq(
      why,
      "git rev-parse aaaaaaaaaaaa^1: timed out after 120 s (exit 124)",
      "parent: a timeout is no root commit"
    )
    local commit = require("testing.ci.commit")
    local args = assert(commit.parse({ sha }))
    args.state_dir = opts.state_dir
    local res = commit.check(tmp .. "/repo", sha, args, function() end)
    eq(
      { res.verdict, res.problems[1] },
      { "infra", why },
      "ci commit: a parent that cannot be read ends the check with that reason"
    )
    none, why = snapshot.create(tmp .. "/repo", sha, opts)
    eq(none, nil, "no result of wait: no snapshot")
    eq(
      why,
      "git worktree add aaaaaaaaaaaa: timed out after 300 s (exit 124)",
      "create: the timeout is said once"
    )
    snapshot.system = saved.system
  end

  -- sweep: a warm snapshot whose checkout is gone is removed at once, not after a week; one whose checkout is there
  -- stays, and so does one a run holds; a warm leftover without a tree is removed when it is old enough
  do
    local base = snapshot.base(opts)
    vim.fn.mkdir(base, "p")
    local function warm_of(root, with_tree)
      local dir = snapshot.warm_dir(root, opts)
      vim.fn.mkdir(dir .. "/state", "p")
      if with_tree then
        vim.fn.mkdir(dir .. "/tree", "p")
        local f = assert(io.open(dir .. "/tree/.git", "wb"))
        f:write("gitdir: " .. tmp .. "/nowhere/.git/worktrees/tree\n")
        f:close()
      end
      snapshot.note_root(dir, root)
      return dir
    end
    local live = tmp .. "/live-checkout"
    vim.fn.mkdir(live, "p")
    local gone = tmp .. "/gone-checkout"
    local held_gone = tmp .. "/held-gone"
    local d_live = warm_of(live, true)
    local d_gone = warm_of(gone, true)
    local d_held = warm_of(held_gone, true)
    local lf = assert(io.open(d_held .. ".lock", "wb"))
    lf:write(vim.json.encode({ pid = vim.uv.os_getpid() }))
    lf:close()
    -- an old warm snapshot from before roots were noted: no `root` file; it keeps its week
    local d_old = snapshot.warm_dir(tmp .. "/unnoted", opts)
    vim.fn.mkdir(d_old .. "/tree", "p")
    snapshot.system = saved.system
    local removed = snapshot.sweep(tmp .. "/whatever", opts)
    eq(
      vim.fn.isdirectory(d_gone),
      0,
      "sweep: the warm snapshot of a checkout that is gone is removed"
    )
    eq(vim.fn.isdirectory(d_live), 1, "sweep: one whose checkout is there stays")
    eq(vim.fn.isdirectory(d_held), 1, "sweep: one a run holds stays, checkout or not")
    eq(vim.fn.isdirectory(d_old), 1, "sweep: one without a noted root keeps its week")
    eq(removed, 1, "sweep: counts what it removed")
    eq(snapshot.root_of(d_live), live, "note_root: the checkout is read back")
    snapshot.note_root(d_live, live .. " ")
    eq(snapshot.root_of(d_live), live .. " ", "note_root: ... with a blank its name ends in")
    os.remove(d_held .. ".lock")
  end

  -- sweep and a run that starts while it works: what it looked at before is not what it may delete
  do
    snapshot.system = saved.system
    local own = { state_dir = tmp .. "/state-race" }
    local function old_warm(root)
      local dir = snapshot.warm_dir(root, own)
      vim.fn.mkdir(dir .. "/tree", "p")
      snapshot.note_root(dir, root)
      local past = os.time() - snapshot.WARM_MAX_AGE - 3600
      assert(vim.uv.fs_utime(dir, past, past))
      return dir
    end
    local root = tmp .. "/race-checkout"
    vim.fn.mkdir(root, "p")
    local root_of, delete = snapshot.root_of, vim.fn.delete
    local function sweep_with(meanwhile)
      snapshot.root_of = function(dir)
        local owner = root_of(dir)
        meanwhile(dir)
        return owner
      end
      local done, res = pcall(snapshot.sweep, tmp .. "/whatever", own)
      snapshot.root_of = root_of
      assert(done, res)
      return res
    end

    -- a run takes the lock between the look and the delete
    local dir = old_warm(root)
    local removed = sweep_with(function(d)
      local f = assert(io.open(d .. ".lock", "wb"))
      f:write(vim.json.encode({ pid = vim.uv.os_getpid() }))
      f:close()
    end)
    eq(vim.fn.isdirectory(dir), 1, "sweep: a snapshot a run took meanwhile stays")
    eq(removed, 0, "sweep: ... and is not counted")
    eq(vim.fn.filereadable(dir .. ".lock"), 1, "sweep: ... and the run keeps its lock")
    os.remove(dir .. ".lock")

    -- a run used it and gave the lock back between the look and the delete
    sweep_with(function(d)
      assert(vim.uv.fs_utime(d, os.time(), os.time()))
    end)
    eq(vim.fn.isdirectory(dir), 1, "sweep: a snapshot used meanwhile stays")
    eq(vim.fn.filereadable(dir .. ".lock"), 0, "sweep: ... and no lock is left behind")

    -- while the tree is being deleted the lock is held, so no run can take it
    local past = os.time() - snapshot.WARM_MAX_AGE - 3600
    assert(vim.uv.fs_utime(dir, past, past))
    local locked
    vim.fn.delete = function(path, flags)
      if path == dir then
        locked = vim.fn.filereadable(dir .. ".lock") == 1
      end
      return delete(path, flags)
    end
    local done, res = pcall(snapshot.sweep, tmp .. "/whatever", own)
    vim.fn.delete = delete
    assert(done, res)
    eq(locked, true, "sweep: it deletes a warm snapshot under its lock")
    eq(vim.fn.isdirectory(dir), 0, "sweep: ... and it is gone")
    eq(vim.fn.filereadable(dir .. ".lock"), 0, "sweep: ... with the lock given back")
  end

  -- the entry a swept warm snapshot left in its repository is pruned (after the tree is gone: prune takes only entries
  -- whose folder is missing; review of d2cad20)
  do
    snapshot.system = saved.system
    local owner = tmp .. "/owner"
    vim.fn.mkdir(owner, "p")
    local function g(...)
      local res = vim
        .system({
          "git",
          "-C",
          owner,
          "-c",
          "user.name=t",
          "-c",
          "user.email=t@t",
          "-c",
          "commit.gpgsign=false",
          ...,
        }, { text = true })
        :wait()
      return vim.trim(res.stdout or "")
    end
    g("init", "-q")
    g("commit", "-q", "--allow-empty", "-m", "one")
    local checkout = tmp .. "/short-lived"
    vim.fn.mkdir(checkout, "p")
    local snap = assert(snapshot.warm(owner, g("rev-parse", "HEAD"), opts))
    snapshot.remove(snap)
    snapshot.note_root(snap.dir, checkout)
    vim.fn.delete(checkout, "rf")
    ok(
      g("worktree", "list"):find("/tree", 1, true) ~= nil,
      "prune: the warm tree is registered first"
    )
    snapshot.sweep(tmp .. "/elsewhere", opts)
    eq(vim.fn.isdirectory(snap.dir), 0, "prune: the warm snapshot of the gone checkout is removed")
    ok(
      not g("worktree", "list"):find("/tree", 1, true),
      "prune: ... and its entry in the repository it came from is pruned"
    )

    -- TESTING_SNAPSHOT_DIR: the base the variable names is taken by create, warm, sweep and the space check (the
    -- default lay on a full system drive, 2026-12-12)
    local custom = tmp .. "/custom-base"
    local env = {}
    snapshot.env_dir = function()
      return env.TESTING_SNAPSHOT_DIR
    end
    env.TESTING_SNAPSHOT_DIR = custom .. "/"
    eq(snapshot.ENV, "TESTING_SNAPSHOT_DIR", "base: the name of the variable")
    eq(snapshot.base(opts), custom, "base: the variable names the base, without a trailing slash")
    local head = g("rev-parse", "HEAD")
    local fresh = assert(snapshot.create(owner, head, opts))
    eq(vim.fs.dirname(fresh.dir), custom, "base: create puts the snapshot below it")
    snapshot.remove(fresh)
    local warm = assert(snapshot.warm(owner, head, opts))
    eq(vim.fs.dirname(warm.dir), custom, "base: warm puts the warm snapshot below it")
    snapshot.remove(warm)
    local old = custom .. "/abcdef12-abcdef"
    vim.fn.mkdir(old, "p")
    local past = os.time() - snapshot.MAX_AGE - 60
    vim.uv.fs_utime(old, past, past)
    snapshot.sweep(owner, opts)
    eq(vim.fn.isdirectory(old), 0, "base: sweep removes an old snapshot below it")
    local saved_free = snapshot.free_bytes
    local asked
    snapshot.free_bytes = function(path)
      asked = path
      return 1
    end
    local why = snapshot.space_problem(opts)
    eq(asked, custom, "base: the space check asks the disk of the set base")
    has(why, custom, "base: ... names it")
    has(why, "set TESTING_SNAPSHOT_DIR", "base: ... and says how to put it elsewhere")
    has(why, "for example TESTING_SNAPSHOT_DIR=", "base: ... with an example")
    snapshot.free_bytes = saved_free
    env.TESTING_SNAPSHOT_DIR = "  "
    eq(snapshot.base(opts), tmp .. "/state/testing/snap", "base: a blank variable is not set")
    snapshot.env_dir = function()
      return nil
    end
  end

  -- the free space below the base: a check stops when it is short, and says how much there is
  do
    local saved_free = snapshot.free_bytes
    snapshot.free_bytes = function()
      return 28 * 1024
    end
    local why = snapshot.space_problem(opts)
    has(why, "only 0 MB free below", "space: a full disk is said with what is free")
    has(
      why,
      ("needs %d MB"):format(snapshot.MIN_FREE_BYTES / 1024 / 1024),
      "space: ... and what is needed"
    )
    snapshot.free_bytes = function()
      return snapshot.MIN_FREE_BYTES + 1
    end
    eq(snapshot.space_problem(opts), nil, "space: enough is no problem")
    snapshot.free_bytes = function()
      return nil
    end
    eq(
      snapshot.space_problem(opts),
      nil,
      "space: a system that cannot tell does not stop the check"
    )
    snapshot.free_bytes = saved_free
  end

  snapshot.system, snapshot.in_temp, snapshot.temp_dir = saved.system, saved.in_temp, saved.temp_dir
  snapshot.env_dir = saved.env_dir
  vim.fn.delete(tmp, "rf")
end
