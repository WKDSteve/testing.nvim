-- TESTS/sheets/ci-land-also-live.sheet.lua -- `testing ci land` with `ci.workflow.land.also` against the real hosted CI
-- (task testing.nvim/abnahme-land-also-haelt-main-bei-rotem-zusatz-workflow-ci-wo, the red, the green and the silent
-- case). In a fresh clone of the public throw-away repository WKDSteve/testing-sandbox (workflows CI and native, .testing.lua
-- with land.also = { "native" }):
--   red:   a commit that makes only native red -> exit 1, "is red in the workflow native", last line
--          "land: red (native: ...)", main stays, the check branch is gone;
--   green: a commit that keeps both green -> exit 0, main is on the commit, the check branch is gone;
--   silent: a commit whose native.yml no longer runs on ci/** -> after 5 minutes "no run of the workflow native ...
--          ci/**?", exit 3, main stays, the check branch is gone.
-- The green land moves the sandbox's main by one commit: that is what the repository is for.
-- Runs only with `testing sheets run --live --sheet testing.ci-land-also-live` (about 8 minutes).

local SETUP = [==[
  _G.REPO_URL = "https://github.com/WKDSteve/testing-sandbox"
  _G.DIR = vim.fs.normalize(vim.fn.tempname()) .. "-land/testing-sandbox"
  vim.fn.mkdir(vim.fs.dirname(_G.DIR), "p")
  _G.STATE = vim.fs.dirname(_G.DIR) .. "/state"
  -- the sandbox's .testing.lua is read by land: trusted for this run
  vim.env.TESTING_TRUST = "1"
  function _G.git(args)
    local r = vim.system(vim.list_extend({ "git", "-C", _G.DIR }, args), { text = true }):wait()
    assert(r.code == 0, ("git %s: %s"):format(table.concat(args, " "), r.stderr))
    return vim.trim(r.stdout or "")
  end
  -- the remote's branches: name -> sha
  function _G.remote()
    local out = {}
    for line in _G.git({ "ls-remote", "--heads", "origin" }):gmatch("[^\n]+") do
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
  -- one commit on top of origin/main that writes `word` into `file`
  function _G.commit(file, word)
    _G.git({ "fetch", "-q", "origin" })
    _G.git({ "reset", "-q", "--hard", "origin/main" })
    _G.git({ "checkout", "-q", "-B", "main", "origin/main" })
    vim.fn.writefile({ word }, _G.DIR .. "/" .. file)
    vim.fn.writefile({ tostring(os.time()) }, _G.DIR .. "/landed")
    _G.git({ "add", "--", file, "landed" })
    _G.git({ "-c", "user.name=sheet", "-c", "user.email=sheet@invalid", "commit", "-q", "-m", "sheet: " .. file .. " " .. word })
    return _G.git({ "rev-parse", "HEAD" })
  end
  -- a commit whose native.yml runs on main only
  function _G.commit_silent()
    _G.commit("native-verdict", "green")
    local path = _G.DIR .. "/.github/workflows/native.yml"
    local lines, cut = vim.fn.readfile(path), 0
    for i, line in ipairs(lines) do
      local head = line:match("^(%s*branches: )%[")
      if head then
        lines[i], cut = head .. "[main]", cut + 1
      end
    end
    assert(cut == 1, "native.yml of the sandbox has one line `branches: [...]`")
    vim.fn.writefile(lines, path)
    _G.git({ "add", "--", ".github/workflows/native.yml" })
    _G.git({ "-c", "user.name=sheet", "-c", "user.email=sheet@invalid", "commit", "-q", "--amend", "-m", "sheet: native runs on main only" })
    return _G.git({ "rev-parse", "HEAD" })
  end
  -- testing ci land in the background: its exit code and output land in _G.LAND
  function _G.land()
    _G.LAND = nil
    vim.system(
      -- on Windows the program is testing.cmd (exepath("testing") finds the shell script beside it)
      { vim.fn.exepath(vim.fn.has("win32") == 1 and "testing.cmd" or "testing"), "ci", "land", "--ignore-local", "--timeout=10", "--state-dir=" .. _G.STATE },
      { cwd = _G.DIR, text = true },
      function(r)
        _G.LAND = { code = r.code, out = (r.stdout or "") .. (r.stderr or "") }
      end
    )
  end
]==]

return {
  id = "testing.ci-land-also-live",
  feature = "testing.ci",
  title = "testing ci land holds main on a red or silent extra workflow and lands on green (land.also, real GitHub)",
  task = "testing.nvim/abnahme-land-also-haelt-main-bei-rotem-zusatz-workflow-ci-wo",
  engine = "rpc",
  live = {
    env = { "GITHUB_TOKEN" },
    hosts = { "github.com", "api.github.com" },
    programs = { "git", "gh", "testing" },
    cost = "nothing: five short runs in a public repository (hosted, free); main of the sandbox moves by one commit",
  },
  steps = {
    { lua = SETUP, note = "the helpers" },
    {
      lua = [[vim.system({ "git", "clone", "-q", _G.REPO_URL, _G.DIR }, { text = true }):wait()
      -- the child's git reads a global config of its own (no credential helper): the push goes through gh and the
      -- GITHUB_TOKEN the sheet names, set for this clone only
      _G.git({ "config", "credential.helper", "" })
      _G.git({ "config", "--add", "credential.helper", "!gh auth git-credential" })
      _G.MAIN = _G.remote().main]],
      note = "a fresh clone of the sandbox",
    },
    {
      expect = [[_G.MAIN ~= nil and _G.check_branches() == 0]],
      note = "main is there, no check branch",
    },
    {
      lua = [[_G.RED = _G.commit("native-verdict", "red") _G.land()]],
      note = "red: only native fails",
    },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    {
      expect = [[_G.LAND.code == 1 or error(("exit %d, the end of its output: %s"):format(_G.LAND.code, _G.LAND.out:sub(-700)))]],
      note = "exit 1",
    },
    {
      expect = [[_G.LAND.out:find("is red in the workflow native", 1, true) ~= nil]],
      note = "native named",
    },
    {
      expect = [[(vim.trim(_G.LAND.out):match("[^\n]*$") or ""):find("^land: red %(native: ") ~= nil]],
      note = "last line: land: red (native: ...)",
    },
    { expect = [[_G.remote().main == _G.MAIN]], note = "main did not move" },
    { expect = [[_G.check_branches() == 0]], note = "the check branch is gone" },
    {
      lua = [[_G.GREEN = _G.commit("native-verdict", "green") _G.land()]],
      note = "green: both pass",
    },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    {
      expect = [[_G.LAND.code == 0 or error(("exit %d, the end of its output: %s"):format(_G.LAND.code, _G.LAND.out:sub(-700)))]],
      note = "exit 0",
    },
    { expect = [[_G.remote().main == _G.GREEN]], note = "main is on the green commit" },
    { expect = [[_G.check_branches() == 0]], note = "the check branch is gone" },
    {
      lua = [[_G.SILENT = _G.commit_silent() _G.land()]],
      note = "silent: native does not run on ci/**",
    },
    { wait = [[_G.LAND ~= nil]], timeout = 600000, note = "land ends" },
    {
      expect = [[_G.LAND.code == 3 or error(("exit %d, the end of its output: %s"):format(_G.LAND.code, _G.LAND.out:sub(-700)))]],
      note = "exit 3",
    },
    {
      expect = [[_G.LAND.out:find("land: no run of the workflow native for " .. _G.SILENT:sub(1, 7) .. " after 300 s: does the pushed workflow run on ci/**?", 1, true) ~= nil or error(_G.LAND.out:sub(-700))]],
      note = "native named, and the question",
    },
    { expect = [[_G.remote().main == _G.GREEN]], note = "main did not move" },
    { expect = [[_G.check_branches() == 0]], note = "the check branch is gone" },
  },
}
