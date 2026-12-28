-- TESTS/testing/ci_snapshot_run_spec.lua -- `testing ci --snapshot`: the pipeline runs on the snapshot of HEAD, the proof
-- lands in the state of the real repository and `testing ci verify` takes it for its tree. Another session's uncommitted
-- work is not part of the run and is not touched; a dirty tree, a new commit and a red run are not proven; `--step` and
-- `--reuse` are refused; the pre-push hook can run the profile that way.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local ok = H.ok
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-snapshot")
  local eq, has = S.eq, S.has

  -- the environment the command sees (this suite may itself run in CI)
  local env = {}
  local function ci(...)
    local out, err = {}, {}
    local code = S.cli.main(vim.list_extend({ "ci" }, { ... }), {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = S.state_dir,
      color = false,
      getenv = function(name)
        return env[name]
      end,
    })
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end

  local root = S.project("proj", { ["gate.txt"] = "green\n", ["README.md"] = "# proj\n" })
  local base = { "--root=" .. root, "--state-dir=" .. S.state_dir }
  local function with(...)
    return vim.list_extend(vim.list_slice(base), { ... })
  end

  local r = ci("verify", unpack(base))
  eq(r.code, 1, "before any run: not proven")

  -- another session's work in the tree: not part of the run, not touched
  S.write(root .. "/untracked.txt", "mine\n")
  r = ci(unpack(with("--snapshot", "--profile=full")))
  eq(r.code, 0, "snapshot run: green (" .. r.out .. r.err .. ")")
  has(r.out, "ci --snapshot", "snapshot run: the summary line")
  has(r.out, "TESTING_CI_OK", "snapshot run: the sentinel of a whole green profile")
  eq(S.worktrees(root), 2, "snapshot run: only the warm snapshot stays registered")
  eq(
    S.git_out(root, "status", "--porcelain"),
    "?? untracked.txt",
    "snapshot run: the tree is as it was"
  )
  os.remove(root .. "/untracked.txt")

  local state = require("testing.state").dir(root, { state_dir = S.state_dir })
  local doc = vim.json.decode(require("lib.nvim.fs.read")(state .. "/ci-full.json") or "{}")
  eq(doc.snapshot, true, "the proof document says it comes from a snapshot")
  eq(
    doc.tree,
    S.git_out(root, "rev-parse", "HEAD^{tree}"),
    "... and names the tree of HEAD (" .. r.err .. ")"
  )
  ok(vim.uv.fs_stat(state .. "/ci.json") ~= nil, "ci.json is written too")

  -- a green run is kept per tree: the same commit again, and another commit with the same tree, are not run again
  r = ci(unpack(with("--snapshot", "--profile=full")))
  eq(r.code, 0, "kept: the same commit again is green (" .. r.out .. r.err .. ")")
  has(r.out, "kept: tree", "kept: ... from the record, not from a run")
  has(r.out, "TESTING_CI_OK", "kept: ... with the sentinel")
  r = ci(unpack(with("--snapshot", "--profile=full", "--force")))
  eq(r.code, 0, "--force: runs again (" .. r.out .. r.err .. ")")
  ok(not r.out:find("kept", 1, true), "--force: ... and says nothing about a kept run")
  S.git_out(root, "commit", "--allow-empty", "-q", "-m", "same tree, another message")
  r = ci(unpack(with("--snapshot", "--profile=full")))
  has(r.out, "kept: tree", "kept: another commit with the same tree")
  r = ci(unpack(with("--force")))
  eq(r.code, 2, "--force without --snapshot: usage")
  has(r.err, "--snapshot", "--force without --snapshot: said why")

  -- the space check of `ci commit` holds here too (and so in the pre-push hook): a full disk below the snapshots stops
  -- the run before a snapshot is made, and the message says where to put them
  do
    local snapshot = require("testing.ci.snapshot")
    local saved_free = snapshot.free_bytes
    snapshot.free_bytes = function()
      return 1024
    end
    local before = S.worktrees(root)
    r = ci(unpack(with("--snapshot", "--profile=full", "--force")))
    snapshot.free_bytes = saved_free
    eq(r.code, 3, "space: a full disk is INFRA (" .. r.out .. r.err .. ")")
    has(r.err, "only 0 MB free below", "space: ... said with what is free")
    has(r.err, "TESTING_SNAPSHOT_DIR", "space: ... and the setting that moves the snapshots")
    eq(S.worktrees(root), before, "space: no snapshot was made")
  end

  -- --with: the commit plus MY paths. Another session's broken spec lies in the tree and does not count; my own red change does
  do
    local proofs = require("testing.state").dir(root, { state_dir = S.state_dir }) .. "/ci-proofs"
    local function count_proofs()
      local n = 0
      for _ in vim.fs.dir(proofs) do
        n = n + 1
      end
      return n
    end
    local before = count_proofs()
    S.write(
      root .. "/TESTS/foreign_spec.lua",
      "return function(H)\n  H.ok(false, 'someone else')\nend\n"
    )
    r = ci(unpack(with("--snapshot", "--profile=full", "--with=gate.txt", "--force")))
    eq(r.code, 0, "--with: a foreign broken spec does not count (" .. r.out .. r.err .. ")")
    has(
      r.out,
      "+ 1 file(s) of the working tree",
      "--with: the answer says what came from the working tree"
    )
    has(r.out, "no proof", "--with: ... and that it is no proof")
    ok(not r.out:find("TESTING_CI_OK", 1, true), "--with: no sentinel")
    eq(count_proofs(), before, "--with: nothing is kept")
    S.write(root .. "/gate.txt", "red\n")
    r = ci(unpack(with("--snapshot", "--profile=full", "--with=gate.txt")))
    eq(r.code, 1, "--with: my own red change makes the run red")
    S.git_out(root, "checkout", "--", "gate.txt")
    os.remove(root .. "/TESTS/foreign_spec.lua")
    r = ci(unpack(with("--snapshot", "--profile=full", "--with=../outside")))
    eq(r.code, 2, "--with: a path outside the root is a usage error")
    r = ci(unpack(with("--with=gate.txt")))
    eq(r.code, 2, "--with without --snapshot: usage")
    local overlay = require("testing.ci.overlay")
    eq(overlay.clean("lua/a.lua"), "lua/a.lua", "overlay.clean: a plain path")
    eq(overlay.clean("./lua/"), "lua", "overlay.clean: dot and slash go")
    eq((overlay.clean("../x")), nil, "overlay.clean: not above the root")
    eq((overlay.clean("/etc/passwd")), nil, "overlay.clean: not absolute")
    eq((overlay.clean("C:/x")), nil, "overlay.clean: not a drive path")
    eq((overlay.clean("a/.git/config")), nil, "overlay.clean: not below .git")
    eq((overlay.clean(".testing.lua")), nil, "overlay.clean: not the pipeline definition")
    r = ci(unpack(with("--snapshot", "--profile=full", "--with=.testing.lua")))
    eq(r.code, 2, "--with .testing.lua: refused, the pipeline comes from the commit")
    has(r.err, "comes from the commit", "--with .testing.lua: said why")

    -- a directory overlay without .testing.lua in it still walks and copies normally
    local ok_tree = S.state_dir .. "/overlay-walk-ok-tree"
    vim.fn.mkdir(ok_tree, "p")
    local copied, apply_problem = overlay.apply(root, ok_tree, { "TESTS" })
    eq(apply_problem, nil, "overlay.apply: a directory without .testing.lua: no problem")
    eq(copied, 1, "overlay.apply: ... copies every file beneath it")
    eq(
      require("lib.nvim.fs.read")(ok_tree .. "/TESTS/a_spec.lua"),
      require("lib.nvim.fs.read")(root .. "/TESTS/a_spec.lua"),
      "overlay.apply: ... with the same content"
    )
    vim.fn.delete(ok_tree, "rf")

    -- a directory overlay walks into the very same .testing.lua; the walk must refuse it too, not just a path
    -- named directly, or the trust check is a bypassable formality
    local walk_tree = S.state_dir .. "/overlay-walk-tree"
    vim.fn.mkdir(walk_tree, "p")
    local walked, walk_problem = overlay.apply(root, walk_tree, { "." })
    eq(walked, nil, "overlay.apply: a directory overlay still refuses .testing.lua")
    has(walk_problem, "comes from the commit", "overlay.apply: ... said why")
    ok(
      vim.uv.fs_stat(walk_tree .. "/.testing.lua") == nil,
      "overlay.apply: ... and never wrote it into the tree"
    )
    vim.fn.delete(walk_tree, "rf")
  end

  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 0, "verify takes the snapshot proof: " .. r.out .. r.err)
  has(r.out, "ci verify: verified", "verify: verified")
  has(r.out, "suite stamp snapshot", "verify: ... saying where the suite's answer comes from")

  -- in CI a proof is the stamp CI wrote on a trusted ref: a local snapshot document is not one
  env.CI = "true"
  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 1, "in CI: the snapshot proof does not hold: " .. r.out .. r.err)
  env.CI = nil

  -- the working tree is dirty: not proven (the snapshot is HEAD, the tree is something else)
  S.write(root .. "/README.md", "# proj\n\nedited\n")
  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 1, "dirty tree: not proven")
  has(r.out, "dirty", "dirty tree: said so")
  has(r.out, "HEAD is proven by a snapshot run", "dirty tree: ... and that HEAD itself is proven")
  S.git_out(root, "checkout", "--", "README.md")

  -- the warm snapshot: one worktree per repository, moved to the next commit; only changed files are written
  do
    local snapshot = require("testing.ci.snapshot")
    local opts = { state_dir = S.state_dir }
    local head = S.git_out(root, "rev-parse", "HEAD")
    local a = assert(snapshot.warm(root, head, opts))
    eq(a.warm, true, "warm: the snapshot says so")
    eq(snapshot.warm(root, head, opts), nil, "warm: a second run while it is held gets none")
    S.write(a.tree .. "/left-behind.txt", "x\n")
    S.write(a.tree .. "/README.md", "changed by the last run\n")
    S.write(a.state .. "/old-state.txt", "x\n")
    local stat_before = vim.uv.fs_stat(a.tree .. "/gate.txt")
    eq(select(1, snapshot.remove(a)), true, "warm: remove gives the lock back")
    eq(vim.fn.isdirectory(a.tree), 1, "warm: ... and the tree stays")
    S.commit(root, { ["lua/proj/w.lua"] = "return 2\n" }, "a commit for the warm snapshot")
    local next_sha = S.git_out(root, "rev-parse", "HEAD")
    local b = assert(snapshot.warm(root, next_sha, opts))
    eq(b.tree, a.tree, "warm: the same tree again")
    eq(S.git_out(b.tree, "rev-parse", "HEAD"), next_sha, "warm: ... moved to the next commit")
    eq(S.git_out(b.tree, "status", "--porcelain"), "", "warm: ... exactly the commit's files")
    eq(vim.fn.filereadable(b.tree .. "/left-behind.txt"), 0, "warm: what the last run left is gone")
    eq(
      require("lib.nvim.fs.read")(b.tree .. "/README.md"),
      "# proj\n",
      "warm: a file the last run changed is the commit's again"
    )
    eq(vim.fn.filereadable(b.state .. "/old-state.txt"), 0, "warm: the throwaway state is empty")
    eq(
      vim.uv.fs_stat(b.tree .. "/gate.txt").mtime.sec,
      stat_before.mtime.sec,
      "warm: an unchanged file is not written again"
    )
    snapshot.remove(b)
    -- a lock whose process is gone is taken over
    local _, lock = snapshot.warm_dir(root, opts)
    S.write(lock, vim.json.encode({ pid = 999999, started = 0 }))
    -- ... but not while another run is taking it over (two runs in one tree would test each other's files)
    S.write(lock .. ".takeover", "{}")
    eq(snapshot.warm(root, next_sha, opts), nil, "warm: a takeover under way is left alone")
    os.remove(lock .. ".takeover")
    local c = snapshot.warm(root, next_sha, opts)
    ok(c ~= nil, "warm: a dead holder's lock is taken over")
    eq(vim.fn.filereadable(lock .. ".takeover"), 0, "warm: the takeover mark is gone afterwards")
    snapshot.remove(c)
    -- a lock without a pid yet (created, its pid not written: a loaded machine) is held, never taken over: two runs
    -- in one tree, and the first one saw "HEAD moved during the run"
    S.write(lock, "")
    eq(snapshot.warm(root, next_sha, opts), nil, "warm: a young lock without a pid is held")
    eq(vim.fn.filereadable(lock), 1, "warm: ... and stays")
    -- ... until it is older than the grace: a crash between the open and the write left it
    local old = os.time() - snapshot.LOCK_EMPTY_GRACE_S - 5
    vim.uv.fs_utime(lock, old, old)
    local d = snapshot.warm(root, next_sha, opts)
    ok(d ~= nil, "warm: an old lock without a pid is taken over")
    snapshot.remove(d)
  end

  -- a new commit: another tree, the proof is for the old one
  S.commit(root, { ["lua/proj/x.lua"] = "return 1\n" }, "a change")
  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 1, "a new commit: the old proof does not hold")

  -- a red run is not a proof
  S.commit(root, { ["gate.txt"] = "red\n" }, "turn the gate red")
  r = ci(unpack(with("--snapshot", "--profile=full")))
  eq(r.code, 1, "a red snapshot run: exit 1")
  has(r.out, "ci --snapshot", "a red snapshot run: the summary line")
  ok(not r.out:find("TESTING_CI_OK", 1, true), "a red snapshot run: no sentinel")
  has(r.out, "== ", "a red snapshot run: prints what the run printed, not only the verdict")
  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 1, "a red snapshot run: not proven")

  -- a red run of a tree answers for that tree a while (a shared checkout's sessions push it again and again)
  do
    local snapshot_run = require("testing.ci.snapshot_run")
    local saved_now = snapshot_run.now
    local clock = os.time()
    snapshot_run.now = function()
      return clock
    end
    local created = 0
    local snap_mod = require("testing.ci.snapshot")
    local saved_create, saved_warm = snap_mod.create, snap_mod.warm
    local function counting_create(...)
      created = created + 1
      return saved_create(...)
    end
    snap_mod.create = counting_create
    local function counting_warm(...)
      created = created + 1
      return saved_warm(...)
    end
    snap_mod.warm = counting_warm
    r = ci(unpack(with("--snapshot", "--profile=full")))
    eq(r.code, 1, "red kept: the same tree again is red")
    has(r.out, "kept: tree", "red kept: ... from the record")
    has(r.out, "was red", "red kept: ... says it was red")
    has(r.out, "in gate", "red kept: ... names the red step")
    has(r.out, "--force", "red kept: ... and how to run it again")
    has(r.out, "== ", "red kept: ... with what the run printed then")
    eq(created, 0, "red kept: no snapshot was made")
    r = ci(unpack(with("--snapshot", "--profile=full", "--force")))
    eq({ r.code, created }, { 1, 1 }, "red kept: --force runs again")
    ok(not r.out:find("kept", 1, true), "red kept: --force says nothing about a kept run")
    clock = clock + snapshot_run.RED_KEEP_S + 1
    r = ci(unpack(with("--snapshot", "--profile=full")))
    eq({ r.code, created }, { 1, 2 }, "red kept: an old record does not answer, the run runs")
    -- a red suite is never kept: it can be red from load alone
    eq(
      snapshot_run.keep_red(S.state_dir .. "/x.json", {
        verdict = "red",
        tree = "ab",
        profile = "full",
        steps = { { name = "gate", state = "green" }, { name = "suite", state = "red" } },
      }),
      false,
      "red kept: not for a red suite"
    )
    eq(
      snapshot_run.keep_red(S.state_dir .. "/x.json", {
        verdict = "red",
        tree = "ab",
        profile = "full",
        steps = { { name = "gate", state = "red", reason = "timed out after 10 ms" } },
      }),
      false,
      "red kept: not for a step that ran out of time"
    )
    -- a red step that reads state outside the tree (a claims folder) is never kept: the next push asks again
    eq(
      snapshot_run.keep_red(S.state_dir .. "/x.json", {
        verdict = "red",
        tree = "ab",
        profile = "full",
        steps = { { name = "gate", state = "red", volatile = true } },
      }),
      false,
      "red kept: not for a volatile step"
    )
    eq(
      snapshot_run.keep_red(S.state_dir .. "/x.json", {
        verdict = "red",
        tree = "ab",
        profile = "full",
        steps = { { name = "gate", state = "red" } },
      }),
      true,
      "red kept: a plain red step is kept"
    )
    eq(
      snapshot_run.keep_red(S.state_dir .. "/x.json", {
        verdict = "red",
        partial = true,
        tree = "ab",
        profile = "full",
        steps = { { name = "gate", state = "red" } },
      }),
      false,
      "red kept: not for a partial run"
    )
    -- the whole path: a red volatile step is not remembered, the same tree runs again (no `kept:`, a new snapshot)
    do
      local vol = S.project("vol", { ["gate.txt"] = "red\n" })
      local vcfg = S.CFG:gsub("gate = { run =", "gate = { volatile = true, run =")
      ok(vcfg ~= S.CFG, "volatile: the fixture's gate is volatile now")
      S.commit(vol, { [".testing.lua"] = vcfg }, "a volatile gate")
      local function vci(...)
        return ci("--root=" .. vol, "--state-dir=" .. S.state_dir, ...)
      end
      created = 0
      r = vci("--snapshot", "--profile=full")
      eq(r.code, 1, "volatile: the first run is red")
      eq(created, 1, "volatile: the first run made a snapshot")
      r = vci("--snapshot", "--profile=full")
      eq(r.code, 1, "volatile: the same tree again is red")
      ok(
        not r.out:find("kept", 1, true),
        "volatile: a red volatile step is not answered from the record"
      )
      eq(created, 2, "volatile: the second run ran again (a new snapshot)")
    end
    snap_mod.create, snap_mod.warm = saved_create, saved_warm
    snapshot_run.now = saved_now
  end

  -- --rev: the commit that is pushed, not HEAD. HEAD is red here, its parent green, and the other way round
  local red = S.git_out(root, "rev-parse", "HEAD")
  local green = S.git_out(root, "rev-parse", "HEAD~1")
  r = ci(unpack(with("--snapshot", "--profile=full", "--rev=" .. green)))
  eq(r.code, 0, "--rev: a green parent under a red HEAD is green (" .. r.out .. r.err .. ")")
  has(r.out, "ci --snapshot " .. green:sub(1, 7), "--rev: names the commit it ran on")
  eq(S.worktrees(root), 2, "--rev: only the warm snapshot stays registered")
  r = ci("verify", unpack(with("--profile=full")))
  eq(r.code, 1, "--rev: the proof of another commit does not prove HEAD")
  r = ci(unpack(with("--snapshot", "--profile=full", "--rev=" .. red)))
  eq(r.code, 1, "--rev: the red commit is red")
  r = ci(unpack(with("--snapshot", "--profile=full", "--rev=no-such-commit")))
  eq(r.code, 2, "--rev: an unknown commit is a usage error, never a pass")
  r = ci(unpack(with("--rev=" .. red)))
  eq(r.code, 2, "--rev without --snapshot: usage")
  has(r.err, "--snapshot", "--rev without --snapshot: said why")

  -- a problem of the run itself reaches only stderr of the child: it must not get lost because a document exists
  do
    local commit = require("testing.ci.commit")
    local saved = commit.run_ci
    local function fake_run_ci()
      return 3,
        { verdict = "infra", profile = "full", partial = true, steps = {} },
        "dep is missing",
        ""
    end
    commit.run_ci = fake_run_ci
    -- --force: the red record of HEAD's tree (above) would answer before the run
    r = ci(unpack(with("--snapshot", "--profile=full", "--force")))
    commit.run_ci = saved
    eq(r.code, 3, "a run that could not start: its exit code")
    has(r.err, "dep is missing", "a run that could not start: says why")
  end

  -- refused forms
  r = ci(unpack(with("--snapshot", "--step=gate")))
  eq(r.code, 2, "--step with --snapshot: usage")
  has(r.err, "partial run", "--step with --snapshot: said why")
  r = ci(unpack(with("--snapshot", "--reuse")))
  eq(r.code, 2, "--reuse with --snapshot: usage")

  -- a green run of a profile proves every profile it covers (the same pipeline, each of its steps green), and a green
  -- `ci commit` is such a run: the pre-push hook asking `fast` does not run a tree `ci commit` already checked
  do
    local cov = S.project("cov", { ["gate.txt"] = "green\n" })
    local cfg = require("lib.nvim.fs.read")(cov .. "/.testing.lua")
    local with_fast =
      cfg:gsub("full = { 'suite', 'gate' }", "full = { 'suite', 'gate' }, fast = { 'gate' }")
    ok(with_fast ~= cfg, "cover: the fixture has a fast profile now")
    S.commit(cov, { [".testing.lua"] = with_fast }, "a fast profile")
    local function cov_ci(...)
      return ci("--root=" .. cov, "--state-dir=" .. S.state_dir, ...)
    end

    r = S.call(cov, "HEAD")
    eq(r.code, 0, "cover: ci commit is clean (" .. r.out .. r.err .. ")")
    r = cov_ci("--snapshot", "--profile=full")
    has(r.out, "kept: tree", "cover: ci commit kept the proof of the tree")
    r = cov_ci("--snapshot", "--profile=fast")
    eq(r.code, 0, "cover: fast is green (" .. r.out .. r.err .. ")")
    has(r.out, "kept: tree", "cover: ... from the full run, not from a run of its own")
    has(r.out, "in profile full", "cover: ... and says which profile proved it")
    has(r.out, "TESTING_CI_OK", "cover: ... with the sentinel")

    -- the other way round: a part does not prove the whole
    S.commit(cov, { ["lua/cov/y.lua"] = "return 2\n" }, "another tree")
    r = cov_ci("--snapshot", "--profile=fast")
    eq(r.code, 0, "cover: fast on the new tree is green (" .. r.out .. r.err .. ")")
    ok(not r.out:find("kept", 1, true), "cover: ... after a run of its own")
    r = cov_ci("--snapshot", "--profile=full")
    eq(r.code, 0, "cover: full is green (" .. r.out .. r.err .. ")")
    ok(not r.out:find("kept", 1, true), "cover: fast does not prove full")

    -- another pipeline in the working tree: the profiles may mean other steps, the proof does not cover them
    S.commit(cov, { ["lua/cov/z.lua"] = "return 3\n" }, "a third tree")
    r = cov_ci("--snapshot", "--profile=full")
    eq(r.code, 0, "cover: full on the third tree (" .. r.out .. r.err .. ")")
    S.write(
      cov .. "/.testing.lua",
      (with_fast:gsub("fast = { 'gate' }", "fast = { 'gate', 'suite' }"))
    )
    r = cov_ci("--snapshot", "--profile=fast")
    eq(r.code, 0, "cover: another pipeline, fast still runs green (" .. r.out .. r.err .. ")")
    ok(not r.out:find("kept", 1, true), "cover: ... and is not taken from the full run")
    S.git_out(cov, "checkout", "--", ".testing.lua")

    -- a red ci commit keeps nothing
    S.commit(cov, { ["gate.txt"] = "red\n" }, "red gate")
    r = S.call(cov, "HEAD")
    ok(r.code ~= 0 or not r.first:find("CLEAN", 1, true), "cover: a red commit is not clean")
    r = cov_ci("--snapshot", "--profile=fast")
    eq(r.code, 1, "cover: no proof of a red tree: fast runs and is red")
  end

  -- a proof from WSL2 (`ci commit --wsl`) counts on Windows for a profile without a Windows-specific step
  do
    local snapshot_run = require("testing.ci.snapshot_run")
    local commit = require("testing.ci.commit")
    local internal = require("testing.ci").internal
    local saved_os = internal.this_os
    local wroot = S.project("wslproof", { ["gate.txt"] = "green\n" })
    local function wci(...)
      local argv = { ... }
      vim.list_extend(argv, { "--root=" .. wroot, "--state-dir=" .. S.state_dir })
      return ci(unpack(argv))
    end
    -- a real green run gives the document a run in WSL2 brings back; then this side forgets it
    r = wci("--snapshot", "--profile=full")
    eq(r.code, 0, "wsl proof: a green run to take the document from (" .. r.out .. r.err .. ")")
    local wstate = require("testing.state").dir(wroot, { state_dir = S.state_dir })
    local wdoc = vim.json.decode(require("lib.nvim.fs.read")(wstate .. "/ci-full.json") or "{}")
    vim.fn.delete(wstate .. "/ci-proofs", "rf")
    os.remove(wstate .. "/ci-full.json")
    os.remove(wstate .. "/ci.json")
    wdoc.os, wdoc.nvim = "linux", "v0.0.0-wsl"
    local whead = S.git_out(wroot, "rev-parse", "HEAD")
    local function on_windows()
      return "windows"
    end
    internal.this_os = on_windows
    eq(
      commit.keep_wsl_proofs(wroot, S.state_dir, {
        { sha = whead, verdict = "clean", quick = true, head = wdoc },
        { sha = whead, verdict = "regression", head = wdoc },
      }, whead),
      0,
      "wsl proof: a quick or a red run is not kept"
    )
    r = wci("verify", "--profile=full")
    eq(r.code, 1, "wsl proof: nothing kept, not proven")
    eq(
      commit.keep_wsl_proofs(
        wroot,
        S.state_dir,
        { { sha = whead, verdict = "clean", head = wdoc } },
        whead
      ),
      1,
      "wsl proof: a clean run is kept"
    )
    r = wci("verify", "--profile=full")
    eq(r.code, 0, "wsl proof: ci verify takes it on Windows (" .. r.out .. r.err .. ")")
    has(r.out, "proven in WSL2", "wsl proof: ... and says so")
    r = wci("--snapshot", "--profile=full")
    eq(
      r.code,
      0,
      "wsl proof: the snapshot of the pre-push hook is green (" .. r.out .. r.err .. ")"
    )
    has(r.out, "kept: tree", "wsl proof: ... from the kept proof, not from a run")
    local function on_linux()
      return "linux"
    end
    internal.this_os = on_linux
    r = wci("verify", "--profile=full")
    eq(r.code, 1, "wsl proof: on Linux it is no proof (another Neovim)")
    internal.this_os = saved_os

    -- --recall: what is kept about commits, never a run
    do
      local saved_run = commit.run_ci
      local function refuse_run()
        error("--recall must not run anything")
      end
      commit.run_ci = refuse_run
      eq(
        commit.keep_wsl_results(wroot, S.state_dir, {
          {
            sha = whead,
            verdict = "clean",
            quick = true,
            base = "b",
            profile = "full",
            exact = true,
            new = {},
            known = {},
            fixed = {},
            problems = {},
            rerun = {},
          },
          { sha = whead, verdict = "infra", problems = { "x" } },
        }),
        1,
        "recall: a kept verdict from WSL2 is kept here, an infrastructure failure is not"
      )
      local rdoc = commit.recall(wroot, { whead }, S.state_dir)
      eq(rdoc.recall, true, "recall: the document says so")
      eq(rdoc.schema, "testing-ci-commit/1", "recall: the document of ci commit")
      eq(
        { #rdoc.commits, rdoc.commits[1].verdict, rdoc.commits[1].quick, rdoc.commits[1].from_wsl },
        { 1, "clean", true, true },
        "recall: the kept quick result from WSL2"
      )
      eq(rdoc.commits[1].system, "linux", "recall: ... names its system")
      eq(
        { #rdoc.proofs, rdoc.proofs[1] and rdoc.proofs[1].from_wsl },
        { 1, true },
        "recall: and the proof of the tree"
      )
      S.commit(wroot, { ["lua/proj/r.lua"] = "return 3\n" }, "a commit nothing is kept about")
      local other = S.git_out(wroot, "rev-parse", "HEAD")
      rdoc = commit.recall(wroot, { other }, S.state_dir)
      eq(rdoc.unknown, { other }, "recall: a commit nothing is kept about is unknown")
      local jfile = S.state_dir .. "/recall.json"
      r = ci(
        "commit",
        whead,
        other,
        "--recall",
        "--json=" .. jfile,
        "--root=" .. wroot,
        "--state-dir=" .. S.state_dir
      )
      eq(r.code, 0, "recall: exit 0, also for an unknown commit (" .. r.out .. r.err .. ")")
      has(r.out, "CLEAN (kept, quick, wsl, linux)", "recall: one line per kept result")
      has(r.out, "(from WSL2)", "recall: ... and per proof")
      has(r.out, other:sub(1, 7) .. " none", "recall: ... and none for the unknown one")
      local jdoc = vim.json.decode(require("lib.nvim.fs.read")(jfile) or "{}")
      eq({ jdoc.recall, #jdoc.unknown }, { true, 1 }, "recall: --json writes the document")
      r = ci("commit", "--recall", "--root=" .. wroot)
      eq(r.code, 2, "recall: without a commit it is a usage error")
      commit.run_ci = saved_run
    end
    -- a Windows-specific step (its `os` names windows, not linux) cannot be proven in WSL2
    local function pipe(os_b)
      return { profiles = { full = { "a", "b" } }, steps = { a = {}, b = { os = os_b } } }
    end
    eq(snapshot_run.wsl_can_prove(pipe(nil), "full"), true, "wsl proof: steps for every system")
    eq(
      snapshot_run.wsl_can_prove(pipe({ windows = true }), "full"),
      false,
      "wsl proof: not with a Windows-only step"
    )
    eq(
      snapshot_run.wsl_can_prove(pipe({ windows = true, linux = true }), "full"),
      true,
      "wsl proof: a step for Windows and Linux runs in WSL2 too"
    )
    eq(
      snapshot_run.wsl_can_prove(pipe(nil), "nope"),
      false,
      "wsl proof: not for an unknown profile"
    )
    eq(
      snapshot_run.wsl_cannot_prove(pipe({ windows = true }), "full"),
      "step b runs on Windows only",
      "wsl proof: the reason names the Windows-only step"
    )
    -- a profile with a Windows-only step keeps no proof from WSL2, and the line says why instead of promising one to
    -- ci verify and the pre-push hook (wkd's `browser`, 2026-12-08)
    do
      local schema = require("testing.ci.schema")
      local saved_load = schema.load
      local function windows_pipeline()
        return pipe({ windows = true })
      end
      schema.load = windows_pipeline
      vim.fn.delete(wstate .. "/ci-proofs", "rf")
      local kept, refused = commit.keep_wsl_proofs(
        wroot,
        S.state_dir,
        { { sha = whead, verdict = "clean", profile = "full", head = wdoc } },
        nil
      )
      schema.load = saved_load
      eq(kept, 0, "wsl proof: nothing kept for a profile with a Windows-only step")
      eq(
        refused,
        { { sha = whead, profile = "full", why = "step b runs on Windows only" } },
        "wsl proof: ... the run is refused with the step"
      )
      local lines = commit.wsl_proof_lines(kept, refused)
      eq(#lines, 1, "wsl proof: one line for the refused run, no 'kept here'")
      has(
        lines[1],
        "no proof from WSL2 kept for "
          .. whead:sub(1, 7)
          .. " (profile full): step b runs on Windows only",
        "wsl proof: ... which names the step"
      )
      has(
        commit.wsl_proof_lines(2, {})[1],
        "2 proof(s) from WSL2 kept here",
        "wsl proof: kept proofs are still counted"
      )
    end
  end

  -- the pre-push hook runs the profile that way by default
  local hook = require("testing.ci.hook")
  local snap_text = hook.text({ run = "fast", driver_dir = "/opt/testing.nvim", snapshot = true })
  has(snap_text, '--profile=fast --snapshot --rev="$sha" ||', "hook --snapshot: the pushed commit")
  has(snap_text, 'refs="$(cat)"', "hook --snapshot: reads what is pushed")
  ok(not snap_text:find("\\", 1, true), "hook --snapshot: no backslash")
  has(
    hook.text({ run = "fast", driver_dir = "/opt/testing.nvim" }),
    "--profile=fast --reuse ||",
    "hook --no-snapshot: the working tree"
  )
  eq(hook.parse({ "install", "--snapshot" }).snapshot, true, "hook --snapshot: parsed")
  eq(hook.parse({ "install" }).snapshot, true, "hook: on by default")
  eq(hook.parse({ "install", "--no-snapshot" }).snapshot, false, "hook --no-snapshot: off")

  S.cleanup()
end
