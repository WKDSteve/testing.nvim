-- TESTS/sheets/ci-land-worktree-live.sheet.lua -- `testing ci land` from a linked git worktree with the pre-push hook
-- installed, against the real hosted CI (task testing.nvim/sheet-ci-land-aus-worktree-im-sandbox-repo). In a fresh
-- clone of the public throw-away repository WKDSteve/testing-sandbox a worktree of its own (`.git` is a file there):
--   1. `testing ci hook install` in the worktree, then a land from it: exit 0, main on the commit, and the hook never
--      refused the mark land wrote for its push (the mark sits in the worktree's own git directory);
--   2. main moves before the land (another clone pushes another file): land rebases onto it, names the old and the new
--      SHA and lands the new one;
--   3. main moves while the hosted CI checks the check branch: green, then land rebases the green tip onto the new main
--      and checks it anew in a second round (task testing.nvim/ci-land-nach-gruen-gewandertes-main-rebasen).
-- Trust: only the main checkout of the sandbox clone is trusted (`TESTING_TRUST_ROOTS` is that folder alone, no
-- `TESTING_TRUST`, no `CI`): the worktree, a sibling folder, is trusted only as a worktree of it (`testing trust check`
-- says so), and the hook install, land and the pre-push hook run there without `--root` and without a refusal.
-- The commits carry a `.testing.lua` with a profile fast (one `git --version`): the hook needs a profile to install,
-- and it runs it for a pushed commit that is not HEAD (the rebased ones). Every land moves the sandbox's main: that is
-- what the repository is for. Runs only with `testing sheets run --live --sheet testing.ci-land-worktree-live` (about
-- five minutes: four hosted runs of two workflows each).

local SETUP = [==[
  _G.REPO_URL = "https://github.com/WKDSteve/testing-sandbox"
  local top = vim.fs.normalize(vim.fn.tempname()) .. "-landwt"
  vim.fn.mkdir(top, "p")
  _G.DIR = top .. "/testing-sandbox"
  _G.WT = top .. "/worktree"
  _G.OTHER = top .. "/other"
  _G.STATE = top .. "/state"
  -- the sandbox's .testing.lua is read by land and by the hook: only the main checkout is trusted, the worktree (a
  -- sibling, not below it) inherits that trust (testing.trust, way "worktree")
  vim.env.TESTING_TRUST = nil
  vim.env.CI = nil
  vim.env.TESTING_TRUST_ROOTS = _G.DIR
  function _G.git(dir, args)
    local r = vim.system(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait()
    assert(r.code == 0, ("git %s: %s"):format(table.concat(args, " "), r.stderr))
    return vim.trim(r.stdout or "")
  end
  -- a clone that pushes through gh and the GITHUB_TOKEN the sheet names, commits as `sheet`, unsigned (the child's git
  -- reads a global config of its own; land's rebase commits here too)
  function _G.clone(dir)
    local r = vim.system({ "git", "clone", "-q", _G.REPO_URL, dir }, { text = true }):wait()
    assert(r.code == 0, "git clone: " .. tostring(r.stderr))
    _G.git(dir, { "config", "credential.helper", "" })
    _G.git(dir, { "config", "--add", "credential.helper", "!gh auth git-credential" })
    _G.git(dir, { "config", "user.name", "sheet" })
    _G.git(dir, { "config", "user.email", "sheet@invalid" })
    _G.git(dir, { "config", "commit.gpgsign", "false" })
    _G.git(dir, { "config", "core.autocrlf", "false" })
  end
  -- the remote's branches: name -> sha
  function _G.remote()
    local out = {}
    for line in _G.git(_G.DIR, { "ls-remote", "--heads", "origin" }):gmatch("[^\n]+") do
      local sha, ref = line:match("^(%x+)%s+refs/heads/(.+)$")
      if sha then
        out[ref] = sha
      end
    end
    return out
  end
  function _G.check_branches()
    local n = 0
    for name in pairs(_G.remote()) do
      n = n + (name:find("^ci/") and 1 or 0)
    end
    return n
  end
  local TESTING_LUA = {
    "-- testing ci land waits for the run of the workflow native too (the land sheets of testing.nvim); the profile",
    "-- fast is what the pre-push hook of the worktree land sheet installs with and runs (one git --version)",
    "return {",
    "  ci = {",
    '    default = "fast",',
    '    profiles = { fast = { "ok" } },',
    '    steps = { ok = { run = { "git", "--version" } } },',
    '    workflow = { name = "testing-sandbox", land = { also = { "native" } } },',
    "  },",
    "}",
  }
  -- one commit in `dir` on top of origin/main (fetched now) that writes `word` into `file`; HEAD stays where it is
  -- when `keep` (a commit on a main that is no longer the newest)
  function _G.commit(dir, file, word, keep)
    if not keep then
      _G.git(dir, { "fetch", "-q", "origin" })
      _G.git(dir, { "reset", "-q", "--hard", "origin/main" })
    end
    vim.fn.writefile(TESTING_LUA, dir .. "/.testing.lua")
    vim.fn.writefile({ word }, dir .. "/" .. file)
    _G.git(dir, { "add", "--", ".testing.lua", file })
    _G.git(dir, { "commit", "-q", "-m", "sheet: " .. file .. " " .. word })
    return _G.git(dir, { "rev-parse", "HEAD" })
  end
  -- another session lands meanwhile: a plain push of main from the other clone, another file (no hook there)
  function _G.move()
    local sha = _G.commit(_G.OTHER, "moved", tostring(os.time()))
    _G.git(_G.OTHER, { "push", "-q", "origin", "HEAD:refs/heads/main" })
    return sha
  end
  local program = vim.fn.exepath(vim.fn.has("win32") == 1 and "testing.cmd" or "testing")
  -- testing <args> in the worktree, waited for
  function _G.testing(args)
    local r = vim.system(vim.list_extend({ program }, args), { cwd = _G.WT, text = true }):wait()
    return r.code, (r.stdout or "") .. (r.stderr or "")
  end
  -- testing ci land in the worktree, in the background: its exit code and output land in _G.LAND
  function _G.land()
    _G.LAND = nil
    vim.system(
      { program, "ci", "land", "--ignore-local", "--timeout=10", "--state-dir=" .. _G.STATE },
      { cwd = _G.WT, text = true },
      function(r)
        _G.LAND = { code = r.code, out = (r.stdout or "") .. (r.stderr or "") }
      end
    )
  end
  function _G.landed_ok()
    local L = _G.LAND
    if L.code ~= 0 then
      error(("exit %d, the end of its output: %s"):format(L.code, L.out:sub(-900)))
    end
    -- the hook let every push of land through with its mark, the first time
    for _, s in ipairs({
      "refused the mark",
      "not the one testing ci land announced",
      "no mark for the pre-push hook",
      "is not trusted",
    }) do
      if L.out:find(s, 1, true) then
        error(("%q in the output of land: %s"):format(s, L.out:sub(-900)))
      end
    end
    return true
  end
]==]

return {
  id = "testing.ci-land-worktree-live",
  feature = "testing.ci",
  title = "testing ci land from a linked worktree with the pre-push hook: mark, rebase before and after green (real GitHub)",
  task = "testing.nvim/sheet-ci-land-aus-worktree-im-sandbox-repo",
  engine = "rpc",
  live = {
    env = { "GITHUB_TOKEN" },
    hosts = { "github.com", "api.github.com" },
    programs = { "git", "gh", "testing" },
    cost = "nothing: about eight short runs in a public repository (hosted, free); main of the sandbox moves by six commits",
  },
  steps = {
    { lua = SETUP, note = "the helpers" },
    {
      lua = [[_G.clone(_G.DIR)
      _G.clone(_G.OTHER)
      _G.git(_G.DIR, { "worktree", "add", "-q", "--detach", _G.WT, "origin/main" })]],
      timeout = 120000,
      note = "two clones of the sandbox, a linked worktree of the first",
    },
    {
      expect = [[vim.fn.isdirectory(_G.WT .. "/.git") == 0 and vim.fn.filereadable(_G.WT .. "/.git") == 1]],
      note = "the worktree's .git is a file",
    },
    {
      expect = [[_G.remote().main ~= nil and _G.check_branches() == 0]],
      note = "main is there, no check branch",
    },
    -- 0. trust: the worktree is trusted through its main checkout, nothing else
    {
      lua = [[_G.TRUST_CODE, _G.TRUST_OUT = _G.testing({ "trust", "check" })]],
      timeout = 60000,
      note = "testing trust check in the worktree",
    },
    {
      expect = [[_G.TRUST_CODE == 0 and _G.TRUST_OUT:find("is trusted (worktree of ", 1, true) ~= nil
        and _G.TRUST_OUT:find("testing-sandbox, root)", 1, true) ~= nil
        or error(("exit %d: %s"):format(_G.TRUST_CODE, _G.TRUST_OUT))]],
      note = "trusted as a worktree of the clone (TESTING_TRUST_ROOTS names the clone only)",
    },
    -- 1. the hook, and a land from the worktree
    {
      lua = [[_G.FIRST = _G.commit(_G.WT, "landed-worktree", tostring(os.time()))
      _G.HOOK_CODE, _G.HOOK_OUT = _G.testing({ "ci", "hook", "install" })]],
      timeout = 60000,
      note = "a commit in the worktree, testing ci hook install there",
    },
    {
      expect = [[_G.HOOK_CODE == 0 and not _G.HOOK_OUT:find("is not trusted", 1, true)
        or error(("exit %d: %s"):format(_G.HOOK_CODE, _G.HOOK_OUT))]],
      note = "the hook is installed",
    },
    {
      expect = [[vim.fn.filereadable(_G.DIR .. "/.git/hooks/pre-push") == 1]],
      note = "... in the hooks folder git uses for the worktree (the common one)",
    },
    { lua = [[_G.land()]], note = "land from the worktree" },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    { expect = [[_G.landed_ok()]], note = "exit 0, the hook took every mark" },
    { expect = [[_G.remote().main == _G.FIRST]], note = "main is on the commit" },
    { expect = [[_G.check_branches() == 0]], note = "the check branch is gone" },
    -- 2. main moves before the land
    {
      lua = [[_G.BEFORE = _G.commit(_G.WT, "landed-worktree", tostring(os.time()))
      _G.MOVED = _G.move()
      _G.land()]],
      timeout = 60000,
      note = "a commit in the worktree; main moves (another clone); land",
    },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    { expect = [[_G.landed_ok()]], note = "exit 0, the hook took every mark" },
    {
      expect = [[(function()
        local old, new = _G.LAND.out:match("rebased 1 commit%(s%) onto it, (%x+) %-> (%x+)")
        assert(old, "no rebase line: " .. _G.LAND.out:sub(-900))
        local main = _G.remote().main
        return old == _G.BEFORE:sub(1, 7) and new == main:sub(1, 7) and main ~= _G.BEFORE
          or error(("old %s, new %s, the commit %s, main %s"):format(old, new, _G.BEFORE, main))
      end)()]],
      note = "the old and the new SHA named, main on the new one",
    },
    {
      expect = [[_G.git(_G.DIR, { "fetch", "-q", "origin" }) and _G.git(_G.DIR, { "rev-parse", "origin/main^" }) == _G.MOVED]],
      note = "the new one is on the moved main",
    },
    -- 3. main moves while the hosted CI checks the check branch
    {
      lua = [[_G.DURING = _G.commit(_G.WT, "landed-worktree", tostring(os.time())) _G.land()]],
      timeout = 60000,
      note = "a commit in the worktree; land",
    },
    { wait = [[_G.check_branches() > 0]], timeout = 300000, note = "the check branch is pushed" },
    { lua = [[_G.MOVED2 = _G.move()]], timeout = 60000, note = "main moves while the run goes" },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    { expect = [[_G.landed_ok()]], note = "exit 0, the hook took every mark" },
    {
      expect = [[_G.LAND.out:find("round 2 of 3, it is rebased onto it and checked anew", 1, true) ~= nil
        or error("no second round: " .. _G.LAND.out:sub(-900))]],
      note = "green, main moved: a second round",
    },
    {
      expect = [[_G.git(_G.DIR, { "fetch", "-q", "origin" }) and _G.git(_G.DIR, { "rev-parse", "origin/main^" }) == _G.MOVED2
        and _G.remote().main ~= _G.DURING]],
      note = "main is on the rebased commit, on top of the moved main",
    },
    { expect = [[_G.check_branches() == 0]], note = "no check branch left" },
  },
}
