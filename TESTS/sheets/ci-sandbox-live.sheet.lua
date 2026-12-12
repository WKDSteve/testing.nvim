-- TESTS/sheets/ci-sandbox-live.sheet.lua -- a real CI run on GitHub as a sheet (live.programs): in the public
-- throw-away repository WKDSteve/testing-sandbox a commit on a branch `sheet-*` says `red`, the run of its workflow
-- `verdict` has to fail; a second commit says `green`, its run has to pass. Old `sheet-*` branches are removed first
-- (the reset), the branch of this run last; main is never touched. All through `gh` (no git credentials).
-- Runs only with `testing sheets run --live --sheet testing.ci-sandbox-live`.

-- What the steps share: a `gh` call that ends in a JSON value (or nil and the error), in the child.
local GH = [==[
  _G.REPO = "WKDSteve/testing-sandbox"
  function _G.gh(args, input)
    local r = vim.system(vim.list_extend({ "gh" }, args), { text = true, stdin = input }):wait()
    if r.code ~= 0 then
      return nil, ("gh %s: %s"):format(table.concat(args, " "), vim.trim(r.stderr or ""))
    end
    local out = vim.trim(r.stdout or "")
    if out == "" then
      return true
    end
    return vim.json.decode(out)
  end
  -- the conclusion of the run of `verdict` for a commit, nil while there is none or it runs
  function _G.verdict_of(sha)
    local runs = _G.gh({ "api", ("repos/%s/actions/runs?head_sha=%s"):format(_G.REPO, sha) })
    local run = runs and runs.workflow_runs and runs.workflow_runs[1]
    if run and run.status == "completed" then
      return run.conclusion
    end
    return nil
  end
  -- a commit on the branch that sets the file `verdict`: its sha
  function _G.commit_verdict(word)
    local file = assert(_G.gh({ "api", ("repos/%s/contents/verdict?ref=%s"):format(_G.REPO, _G.BRANCH) }))
    local done = assert(_G.gh({
      "api", "-X", "PUT", ("repos/%s/contents/verdict"):format(_G.REPO),
      "-f", "message=sheet: verdict " .. word,
      "-f", "content=" .. vim.base64.encode(word .. "\n"),
      "-f", "sha=" .. file.sha,
      "-f", "branch=" .. _G.BRANCH,
    }))
    return done.commit.sha
  end
]==]

return {
  id = "testing.ci-sandbox-live",
  title = "A real CI run on GitHub: a red and a green commit in the sandbox repository",
  task = "testing.nvim/live-blaetter-erlaubte-programme-gh-git-und-ein-wegwerf-repo",
  engine = "rpc",
  live = {
    env = { "GITHUB_TOKEN" },
    hosts = { "api.github.com", "github.com" },
    programs = { "gh" },
    cost = "nothing: two runs of under a minute in a public repository (hosted, free), two commits on a branch",
  },
  steps = {
    { lua = GH, note = "the gh helpers" },
    {
      lua = [==[
        local refs = _G.gh({ "api", ("repos/%s/git/matching-refs/heads/sheet-"):format(_G.REPO) }) or {}
        for _, ref in ipairs(refs) do
          assert(_G.gh({ "api", "-X", "DELETE", ("repos/%s/git/%s"):format(_G.REPO, ref.ref) }))
        end
        local main = assert(_G.gh({ "api", ("repos/%s/git/ref/heads/main"):format(_G.REPO) }))
        _G.MAIN = main.object.sha
        _G.BRANCH = ("sheet-%d"):format(os.time())
        assert(_G.gh({
          "api", "-X", "POST", ("repos/%s/git/refs"):format(_G.REPO),
          "-f", "ref=refs/heads/" .. _G.BRANCH, "-f", "sha=" .. _G.MAIN,
        }))
      ]==],
      note = "reset: old sheet branches removed, a new branch from main",
    },
    { lua = [[_G.RED = _G.commit_verdict("red")]], note = "a commit that says red" },
    {
      wait = [[_G.verdict_of(_G.RED) ~= nil]],
      timeout = 240000,
      note = "its run of verdict ends",
    },
    { expect = [[_G.verdict_of(_G.RED) == "failure"]], note = "red: the run failed" },
    { lua = [[_G.GREEN = _G.commit_verdict("green")]], note = "a commit that says green" },
    {
      wait = [[_G.verdict_of(_G.GREEN) ~= nil]],
      timeout = 240000,
      note = "its run of verdict ends",
    },
    { expect = [[_G.verdict_of(_G.GREEN) == "success"]], note = "green: the run passed" },
    {
      lua = [==[assert(_G.gh({ "api", "-X", "DELETE", ("repos/%s/git/refs/heads/%s"):format(_G.REPO, _G.BRANCH) }))]==],
      note = "the branch is removed",
    },
    {
      expect = [[_G.gh({ "api", ("repos/%s/git/ref/heads/main"):format(_G.REPO) }).object.sha == _G.MAIN]],
      note = "main is where it was",
    },
  },
}
