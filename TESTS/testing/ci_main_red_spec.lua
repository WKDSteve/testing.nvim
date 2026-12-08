-- TESTS/testing/ci_main_red_spec.lua -- the pre-push hook names a red CI run of origin/main (`testing.ci.main_red`):
-- green says nothing, red says run, commit, red jobs and link and lets the push go on, `ci_remote.main_red = "refuse"`
-- refuses it, "off" asks nothing; no token, no network, a tag, a push of land or an origin off GitHub never stop a push.
-- Through a fake git, a fake token lookup (no real `gh`) and a fake GitHub (the transport of lib.nvim.net.github): no
-- real process and no network call.

---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has

  local mr = require("testing.ci.main_red")
  local hook = require("testing.ci.hook")
  local saved = vim.deepcopy(mr.deps, true)
  local TOKEN = "ghp_fake_token_for_the_spec"
  local SHA = ("a1b2c3d4"):rep(5)
  local HEAD = ("e5f6"):rep(10)

  local function refs(remote_ref, sha)
    return ("refs/heads/x %s %s %s\n"):format(sha or HEAD, remote_ref, ("0"):rep(40))
  end

  -- what the fake GitHub answers, by path; every request is recorded
  local API, requests, transport_fail = {}, {}, nil
  local function transport(url, copts, done)
    local path = url:gsub("^https://api%.github%.com", "")
    requests[#requests + 1] =
      { path = path, query = copts.query, token = copts.bearer_token, timeout = copts.timeout_ms }
    if transport_fail then
      return done(false, transport_fail)
    end
    local body = API[path]
    if not body then
      return done(true, { status = 404, headers = {}, body = '{"message":"Not Found"}' })
    end
    return done(true, { status = 200, headers = {}, body = vim.json.encode(body) })
  end

  local origin = "https://github.com/owner/proj.git"
  local token_calls = 0
  local token_answer = { TOKEN, "env:TESTING_GITHUB_TOKEN" }
  mr.deps.git = function(_, args)
    eq(args, { "remote", "get-url", "origin" }, "git: only the origin is asked")
    return 0, origin
  end
  mr.deps.token = function()
    token_calls = token_calls + 1
    return token_answer[1], token_answer[2]
  end
  mr.deps.transport = transport

  local root = vim.fn.tempname() .. "-main-red"
  vim.fn.mkdir(root, "p")
  local function config(lua)
    if lua then
      vim.fn.writefile(vim.split(lua, "\n"), root .. "/.testing.lua")
    else
      os.remove(root .. "/.testing.lua")
    end
  end
  local RUNS = "/repos/owner/proj/actions/runs"
  local function run(id, conclusion, name, created)
    return {
      id = id,
      name = name or "CI",
      status = "completed",
      conclusion = conclusion,
      event = "push",
      head_sha = SHA,
      created_at = created or "2026-12-07T10:00:00Z",
      html_url = "https://github.com/owner/proj/actions/runs/" .. id,
    }
  end
  local function reset()
    requests, transport_fail, token_calls = {}, nil, 0
    token_answer = { TOKEN, "env:TESTING_GITHUB_TOKEN" }
    origin = "https://github.com/owner/proj.git"
    config(nil)
    API = {}
  end

  -- the parts
  do
    eq(mr.pushes_branch(refs("refs/heads/main")), true, "pushes_branch: a branch")
    eq(mr.pushes_branch(refs("refs/tags/v1")), false, "pushes_branch: a tag is no branch")
    eq(
      mr.pushes_branch(refs("refs/heads/main", ("0"):rep(40))),
      false,
      "pushes_branch: a deletion pushes nothing"
    )
    eq(mr.pushes_branch(""), false, "pushes_branch: nothing at all")
    local picked = mr.pick({
      run(1, "failure", "CI", "2026-12-07T09:00:00Z"),
      run(2, "success", "Docs", "2026-12-07T11:00:00Z"),
      run(3, "success", "ci", "2026-12-07T10:00:00Z"),
      { id = 4, name = "CI", status = "in_progress", created_at = "2026-12-07T12:00:00Z" },
    }, "CI")
    eq(
      picked and picked.id,
      3,
      "pick: the newest completed run of the workflow (name without case), another workflow and a running run left out"
    )
    eq(mr.pick("not a list", "CI"), nil, "pick: an answer that is no list is no run")
    local names, count = mr.red_jobs({
      { name = "ubuntu", conclusion = "failure" },
      { name = "lint", conclusion = "success" },
      { name = "windows", conclusion = "timed_out" },
      { name = "macos", conclusion = "failure" },
      { name = "e2e", conclusion = "startup_failure" },
    })
    eq(
      { names, count },
      { { "ubuntu", "windows", "macos" }, 4 },
      "red_jobs: at most three, counted all"
    )
  end

  -- green: nothing to say, one request, the short limit
  reset()
  API[RUNS] = { workflow_runs = { run(10, "success") } }
  local res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.line, res.refuse }, { "green", nil, nil }, "green: nothing said")
  eq(#requests, 1, "green: one request, no jobs asked for")
  eq(
    requests[1].query,
    { branch = "main", event = "push", status = "completed", per_page = "20" },
    "green: the completed push runs of main"
  )
  ok(requests[1].timeout <= mr.RUNS_MS, "green: the request has the short limit of the hook")

  -- red: run, commit, red jobs, link; the push goes on
  reset()
  API[RUNS] = { workflow_runs = { run(44952025298, "failure") } }
  API[RUNS .. "/44952025298/jobs"] = {
    jobs = {
      { id = 1, name = "test (ubuntu)", conclusion = "success" },
      { id = 2, name = "e2e (windows)", conclusion = "failure" },
    },
  }
  res = mr.check(root, refs("refs/heads/feature"), {})
  eq({ res.state, res.refuse }, { "red", false }, "red: said, not refused")
  has(res.line, "CI of origin/main is red already", "red: names the branch")
  has(res.line, "run 44952025298 on " .. SHA:sub(1, 12), "red: names run and commit")
  has(res.line, "red: e2e (windows)", "red: names the red job")
  has(res.line, "https://github.com/owner/proj/actions/runs/44952025298", "red: the link")
  has(res.line, "the push goes on", "red: the push goes on")
  ok(not res.line:find("test (ubuntu)", 1, true), "red: a green job is not named")
  ok(not res.line:find(TOKEN, 1, true), "red: the token is in no output")
  eq(requests[1].token, TOKEN, "red: the token went to GitHub")

  -- red, but the jobs do not answer: still said, without jobs
  reset()
  API[RUNS] = { workflow_runs = { run(7, "startup_failure") } }
  res = mr.check(root, refs("refs/heads/main"), {})
  eq(res.state, "red", "red without jobs: still red")
  has(res.line, "run 7 on", "red without jobs: the run is named")

  -- "refuse" in .testing.lua: a red run refuses the push; a green one or no answer does not
  reset()
  config('return { ci_remote = { main_red = "refuse" } }')
  API[RUNS] = { workflow_runs = { run(8, "failure") } }
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.refuse }, { "red", true }, "refuse: a red run refuses")
  has(res.line, 'ci_remote.main_red = "refuse"', "refuse: says why")
  transport_fail = "curl: (6) Could not resolve host: api.github.com"
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.refuse }, { "unknown", nil }, "refuse: no network never refuses")
  transport_fail = nil
  token_answer = { nil, "$TESTING_GITHUB_TOKEN is not set" }
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.refuse }, { "unknown", nil }, "refuse: no token never refuses")

  -- another branch and workflow from .testing.lua
  reset()
  config('return { ci_remote = { branch = "trunk", workflow = "Build" } }')
  API[RUNS] = { workflow_runs = { run(9, "failure", "Build") } }
  res = mr.check(root, refs("refs/heads/trunk"), {})
  eq(res.state, "red", "config: the workflow of .testing.lua")
  eq(requests[1].query.branch, "trunk", "config: the branch of .testing.lua")
  has(res.line, "origin/trunk", "config: the line names that branch")

  -- "off": nothing asked
  reset()
  config('return { ci_remote = { main_red = "off" } }')
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, #requests, token_calls }, { "skipped", 0, 0 }, "off: no token, no request")

  -- no token: one line, no request, the push goes on
  reset()
  token_answer = { nil, "`gh auth token` failed (exit 1)" }
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, #requests, res.refuse }, { "unknown", 0, nil }, "no token: no request")
  has(res.line, "not asked (no GitHub token", "no token: said in one line")

  -- no network: one line, the push goes on
  reset()
  transport_fail = "curl: (6) Could not resolve host: api.github.com"
  res = mr.check(root, refs("refs/heads/main"), {})
  eq(res.state, "unknown", "no network: unknown")
  has(res.line, "not asked (", "no network: said in one line")
  has(res.line, "the push goes on", "no network: the push goes on")

  -- not asked at all: a tag, a deletion, a push of land, an origin off GitHub, a malformed answer
  reset()
  eq(mr.check(root, refs("refs/tags/v1"), {}).state, "skipped", "a tag: not asked")
  eq(
    mr.check(root, refs("refs/heads/main"), { TESTING_LAND_PUSH = "nonce" }).state,
    "skipped",
    "a push of land: not asked"
  )
  origin = "https://gitlab.com/owner/proj.git"
  eq(mr.check(root, refs("refs/heads/main"), {}).state, "skipped", "not on GitHub: not asked")
  eq({ #requests, token_calls }, { 0, 0 }, "not asked: no token, no request")
  reset()
  API[RUNS] = { workflow_runs = "nonsense" }
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.line }, { "unknown", nil }, "a malformed answer: nothing said")
  reset()
  mr.deps.token = function()
    error("boom")
  end
  res = mr.check(root, refs("refs/heads/main"), {})
  eq({ res.state, res.refuse }, { "unknown", nil }, "an internal error: unknown, never refused")
  mr.deps.token = function()
    token_calls = token_calls + 1
    return token_answer[1], token_answer[2]
  end

  -- through `testing ci hook guard`: the line on stderr after the guard; exit 0, or 1 with "refuse"
  do
    local saved_read = hook.read_refs
    local function guard(stdin)
      local out, err = {}, {}
      hook.read_refs = function()
        return stdin
      end
      local code = hook.main({ "guard", "--root=" .. root }, {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      })
      hook.read_refs = saved_read
      return code, table.concat(err, "\n")
    end
    reset()
    API[RUNS] = { workflow_runs = { run(11, "failure") } }
    local code, err = guard(refs("refs/heads/feature"))
    eq(code, 0, "guard: a red main lets the push go on")
    has(err, "is red already: run 11", "guard: says it")
    reset()
    config('return { ci_remote = { main_red = "refuse" } }')
    API[RUNS] = { workflow_runs = { run(12, "failure") } }
    code = guard(refs("refs/heads/feature"))
    eq(code, hook.EXIT_REFUSED, "guard: refuse in .testing.lua refuses")
    reset()
    API[RUNS] = { workflow_runs = { run(13, "success") } }
    code, err = guard(refs("refs/heads/feature"))
    eq({ code, err }, { 0, "" }, "guard: green, nothing said")

    -- through `testing ci hook main-red`, the step of the hook of `testing init --hooks` (hook_pre_push.tpl): the same
    -- line, no land guard (a direct push of main is not its business), refused only with "refuse"
    local function main_red(stdin)
      local said = {}
      hook.read_refs = function()
        return stdin
      end
      local c = hook.main({ "main-red", "--root=" .. root }, {
        out = function() end,
        err = function(s)
          said[#said + 1] = s
        end,
      })
      hook.read_refs = saved_read
      return c, table.concat(said, "\n")
    end
    reset()
    API[RUNS] = { workflow_runs = { run(21, "failure") } }
    code, err = main_red(refs("refs/heads/main"))
    eq(code, 0, "main-red: a red main lets the push go on")
    has(err, "is red already: run 21", "main-red: names the run")
    has(err, "the push goes on", "main-red: and says the push goes on")
    reset()
    config('return { ci_remote = { main_red = "refuse" } }')
    API[RUNS] = { workflow_runs = { run(22, "failure") } }
    code, err = main_red(refs("refs/heads/main"))
    eq(code, hook.EXIT_REFUSED, "main-red: refuse in .testing.lua refuses")
    has(err, "push refused", "main-red: says it refuses")
    reset()
    API[RUNS] = { workflow_runs = { run(23, "success") } }
    code, err = main_red(refs("refs/heads/main"))
    eq({ code, err }, { 0, "" }, "main-red: green, nothing said")
    reset()
    config('return { ci_remote = { main_red = "refuse" } }')
    token_answer = { nil, "gh: not logged in" }
    code, err = main_red(refs("refs/heads/main"))
    eq(code, 0, "main-red: no token never refuses, not even with refuse")
    has(err, "not asked (no GitHub token", "main-red: says it was not asked")
    eq(#requests, 0, "main-red: without a token GitHub is not asked")
    reset()
    transport_fail = "curl: (6) Could not resolve host"
    API[RUNS] = { workflow_runs = { run(24, "failure") } }
    code, err = main_red(refs("refs/heads/main"))
    eq(code, 0, "main-red: no network goes on")
    has(err, "the push goes on", "main-red: and says so")
    reset()
    API[RUNS] = { workflow_runs = { run(25, "failure") } }
    code, err = main_red(("refs/tags/v1 %s refs/tags/v1 %s\n"):format(HEAD, ("0"):rep(40)))
    eq({ code, err, #requests }, { 0, "", 0 }, "main-red: a tag asks nothing")
    -- an error inside the step (a bug, an answer nobody expected) is no refusal: the hook refuses on exit 1 only
    local real_check = mr.check
    mr.check = function()
      error("boom in check")
    end
    local fine
    fine, code, err = pcall(main_red, refs("refs/heads/main"))
    mr.check = real_check
    hook.read_refs = saved_read
    ok(fine, "main-red: an error in the step does not escape: " .. tostring(code))
    eq(code, hook.EXIT_INFRA, "main-red: an error is exit 3, never the exit 1 of a refusal")
    has(err, "internal error", "main-red: says so")
    has(err, "the push goes on", "main-red: and that the push goes on")
  end

  for k, v in pairs(saved) do
    mr.deps[k] = v
  end
  vim.fn.delete(root, "rf")
end
