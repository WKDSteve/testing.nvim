---@module 'testing.ci.land'
---@brief `testing ci land`: the hosted CI checks a commit on a branch of its own; main moves to it only when it is green.
---@description
--- ```
--- testing ci land [<rev>] [--root=<dir>] [--branch=main] [--remote=origin] [--timeout=<minutes>] [--keep]
--- ```
---
--- For a public repository whose generated workflow has `ci.workflow.land = true` (docs/WORKFLOW-CI.md). The machine
--- does not run the long suite: the commit goes to a check branch `ci/<repo>-<sha>`, the hosted runners check it on
--- every system (`testing ci remote` for exactly that commit), and only a green run moves `<branch>` to it, as a plain
--- fast-forward push. `<branch>` is therefore never red. On main the workflow's `already-verified` job sees the green run
--- and skips the legs: `publish-ci-verified` runs alone.
---
--- 1. `<remote>/<branch>` (fetched) must be an ancestor of the commit. One that moved meanwhile (another session landed)
---    is not merged: the commits of `<merge-base>..<sha>` are rebased onto it in a detached worktree of their own (the
---    checkout and its branch stay as they are), signed as git signs any commit here, and the new tip lands (a new
---    run: the rebased state is unchecked). A conflict, a merge in the range or a signed commit whose rebased one is
---    not `G` stops it (exit 1) and changes nothing; `--no-rebase` stops at a moved `<branch>` as before.
--- 1a. The local `ci commit` verdicts of `<remote>/<branch>..<sha>` (the newest of each commit, kept below every project
---    of the state directory, WSL2 checks included) must not leave the tip red (`M.still_red`: oldest first, a
---    `regression` or `unclassified` commit makes it red, a later `clean` one green again): the quick run of each commit
---    (`CI-01`) holds the land even when a pipe hid its exit code. `--ignore-local` lands anyway; a commit that was never
---    checked locally does not hold it (the hosted CI still checks it).
--- 2. The workflow file of the commit must run on `ci/**` (else: set `land = true`, regenerate).
--- 3. A commit whose push runs are green and completed already (every awaited workflow) lands at once, no check branch.
---    Is that check branch there already (an earlier land of the commit) and its run still going, that run is waited
---    for, nothing is pushed. Else push to `refs/heads/ci/<repo>-<sha12>`, then wait for the run of the CI workflow for
---    that commit (and of every workflow of `ci.workflow.land.also` / `--also`: a red one holds `<branch>` as well).
---    Every system green:
---    fetch again, push `<sha>:<branch>` (no force: a branch that moved meanwhile refuses it). Red: `<branch>` stays, the
---    report names the systems. The check branch is deleted either way (`--keep` leaves it).
---    Green, but `<branch>` moved while the run went: the green tip is rebased onto it as in 1. and checked anew (a new
---    check branch, a new hosted run), at most `M.ROUNDS` rounds in all; then exit 1. `--no-rebase` stops at once.
---    A push of `<branch>` refused because it moved in the moment before (`cannot lock ref`, `fetch first`) is the same
---    case: the next round.
---    At the start, check branches of this repository whose commit is on `<branch>` already go (an earlier land killed
---    before its cleanup left them); `--keep` leaves them too.
---
--- Before anything is pushed it takes its turn: lands of one repository and branch on this machine go one after the
--- other (`testing.ci.land_queue`; `--no-queue`, `--queue-wait=<minutes>`), so they no longer overtake each other.
---
--- It waits (default up to 90 minutes, a look every 30 s) and is meant to run in the background: the machine stays free.
--- Exit codes: 0 landed (or already there), 1 red or `<branch>` moved, 2 usage (no land in the workflow), 3 git, GitHub
--- or the wait failed (no run appeared, the deadline passed, no GitHub token: said at once, without the wait).

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_RED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3
---The code of a LuaLS check that was ended at its time limit (`testing.lint`); `land` itself ends with 3 then.
M.EXIT_TIMEOUT = 124

---Seconds between two looks at the run.
M.POLL_S = 30
---Default minutes to wait for the run.
M.TIMEOUT_MIN = 90
---A pushed check branch without any run of the commit (or only an older red one) after this many seconds: the pushed
---workflow does not run on `ci/**`, or GitHub started no new run. A queued or running run is waited for.
M.NO_RUN_S = 300
---Hosted runs one land starts at most: a green run whose `<branch>` moved meanwhile is rebased and checked anew, up
---to this many rounds in all (decided for the task ci-land-nach-gruen-gewandertes-main-rebasen, 2026-12-13).
M.ROUNDS = 3

---Minutes a macOS job may wait for a runner before a land with `mac_later` goes on without it (`--mac-wait`,
---`ci.workflow.land.mac_wait`; decided 2026-12-24).
M.MAC_WAIT_MIN = require("testing.ci.workflow").MAC_WAIT_MIN
---Seconds a land with macOS open waits for the branch's own run to show its macOS job before it leaves the check run be.
M.MAC_RUN_S = 300

---The job of the generated workflow that moves `ci-verified`. It never runs on a check branch: there it is skipped, or
---cancelled without a runner when the run is cancelled (testing.nvim, run 51549810548), which says nothing.
M.PUBLISH_JOB = "publish ci-verified branch"

M.USAGE = table.concat({
  "usage: testing ci land [<rev>] [--root=<dir>] [--branch=main] [--remote=origin] [--timeout=<minutes>] [--keep] [--also=<name>] [--ignore-local] [--no-rebase] [--no-check] [--no-luals] [--no-queue] [--queue-wait=<minutes>] [--mac-later] [--mac-wait=<minutes>] [--open-mac [--rerun]]",
  "  <rev>             the commit to land (default HEAD); a <remote>/<branch> that moved meanwhile is",
  "                    rebased onto (in a worktree of its own; a conflict stops it, nothing changes)",
  "  --branch=<name>   the branch that moves to it when the hosted CI is green (default main)",
  "  --remote=<name>   default origin",
  "  --timeout=<min>   how long to wait for the run (default 90)",
  "  --keep            leave the check branch ci/<repo>-<sha> on the remote, and landed ones of earlier lands",
  "  --also=<name>     wait for this workflow too (its name; repeatable, comma-separated), besides",
  "                    ci.workflow.land = { also = { ... } } of .testing.lua",
  "  --ignore-local    land although the newest local `ci commit` verdict of a commit is regression",
  "                    or unclassified (by default that holds the land before anything is pushed)",
  "  --no-rebase       stop when <remote>/<branch> moved meanwhile instead of rebasing (the SHA stays),",
  "                    before the push and after a green run (by default that is rebased and checked anew,",
  "                    at most 3 rounds)",
  "  --no-queue        land without waiting for the lands before it (other sessions of this machine, same repository and branch)",
  "  --queue-wait=<min> how long to wait for those lands at most (default 240, at most 270; then exit 3, nothing pushed)",
  "  --mac-later       land when Linux and Windows are green and only the macOS job got no runner: it waited --mac-wait",
  "                    minutes in vain, or GitHub cancelled it twice (land starts it once more itself). A macOS job that",
  "                    runs is waited for, a red one holds. It is made up on main, `--open-mac` lists what is open.",
  "                    Also ci.workflow.land = { mac_later = true } in .testing.lua. Never for tags and releases",
  ("  --mac-wait=<min>  with --mac-later: how long the macOS job may wait for a runner, all attempts of the run together (default %d,"):format(
    M.MAC_WAIT_MIN
  ),
  "                    or ci.workflow.land = { mac_later = true, mac_wait = <min> })",
  "  --open-mac        list the commits landed with macOS open (asks the hosted CI; drops the ones green now, or",
  "                    whose descendant on the branch is green on every system); a macOS job that ran and is red",
  "                    shows as RED. Exit 1 while something is open or red",
  "  --rerun           with --open-mac: start the runs whose macOS job still has no runner again",
  "  --no-check        push the check branch without the quick steps and LuaLS on the commit first (testing ci commit",
  "                    --before-land: format, lint, conformance, generated files, steps with before_land = true)",
  "  --no-luals        push the check branch without running the pipeline's LuaLS step on the commit first",
  "                    (it runs when the hosted CI has a luals stage: ci.workflow.luals)",
  "needs ci.workflow.land = true in .testing.lua and the regenerated workflow (docs/WORKFLOW-CI.md)",
  "exit: 0 landed, 1 red or the branch moved, 2 usage, 3 no verdict (git/GitHub/timeout, a job without a runner)",
}, "\n")

---What the hosted run's overall state means here.
local GREEN = { success = true, skipped = true }
local RED = { failure = true, rejected = true, cancelled = true, no_runner = true }

---A record whose run is completed and green: a verdict (not a run whose jobs are green so far, not a skip by marker).
---@param rec table
---@return boolean
local function done_green(rec)
  return type(rec) == "table"
    and rec.overall == "success"
    and type(rec.run) == "table"
    and rec.run.status == "completed"
end

---Is the macOS cell of a run in `state` and everything else green, Linux and Windows both there?
---@param rec table A record of `testing ci remote`.
---@param state string
---@return boolean
local function all_but_mac(rec, state)
  local cells = type(rec) == "table" and type(rec.os) == "table" and rec.os or {}
  if not (cells.macos and cells.macos.state == state) then
    return false
  end
  for _, sys in ipairs({ "ubuntu", "windows" }) do
    if not (cells[sys] and cells[sys].state == "success") then
      return false
    end
  end
  for sys, cell in pairs(cells) do
    -- (a gate without a runner beside the publish job shares its cell: `M.mac_history` looks at each job)
    local publish = sys == "other" and cell.state == "no_runner" and cell.job == M.PUBLISH_JOB
    if sys ~= "macos" and not GREEN[cell.state] and not publish then
      return false
    end
  end
  return true
end

---Is the only thing missing in this run that its macOS job never got a runner (no step ran)? Linux and Windows must both
---be there and green, every other cell green too; a macOS job that ran and is red is not this (`M.RED` holds the land).
---@param rec table A record of `testing ci remote`.
---@return boolean
function M.mac_only(rec)
  return all_but_mac(rec, "no_runner")
end

---Does this run wait for nothing but a runner for its macOS job? One that has its runner is `running`, not this.
---@param rec table A record of `testing ci remote`.
---@return boolean
function M.mac_waits(rec)
  local run = type(rec) == "table" and type(rec.run) == "table" and rec.run or {}
  return run.id ~= nil and run.status ~= "completed" and all_but_mac(rec, "queued")
end

---What the attempts of a run say about its macOS job: in how many it never got a runner while nothing else of that
---attempt failed (`vain`), and whether it ran and was red in any (`red`). An attempt in which Linux or Windows failed
---does not count as vain (fail-fast cancels the macOS job then: it never had its chance). Nothing and the reason when
---an attempt cannot be read: land then gives no verdict, as without the switch.
---`waited`: the seconds the macOS job waited for a runner, over those attempts and the one that still waits (of several
---macOS jobs the one that waited least). `busy`: a macOS job of the newest attempt has (or had) its runner. `idle`: another job of the newest
---attempt that got no runner either (a gate: nothing checked what it checks).
---@param d table `M.deps`
---@param rec table The record of the run (`run.id`, `run.attempt`, `owner`, `repo`).
---@param now? integer
---@return { vain: integer, red: boolean, waited: integer, busy: boolean, idle: string|nil }|nil
---@return string? err
function M.mac_history(d, rec, now)
  local remote = require("testing.ci.remote")
  local run = type(rec.run) == "table" and rec.run or {}
  local attempts = math.max(1, tonumber(run.attempt) or 1)
  local vain, red, waited, busy, idle = 0, false, 0, false, nil
  for n = 1, attempts do
    local jobs, err = d.attempt_jobs(rec.owner, rec.repo, run.id, n)
    if not jobs then
      return nil,
        ("attempt %d of run %s cannot be read: %s"):format(n, tostring(run.id), tostring(err))
    end
    local mac, other_failed, least = {}, false, nil
    for _, job in ipairs(jobs) do
      local state = remote.job_state(job, 0)
      if remote.job_os(job) == "macos" then
        mac[state] = true
        if state == "no_runner" or state == "queued" then
          local from = remote.epoch(job.created_at)
          local to = state == "queued" and now or remote.epoch(job.completed_at)
          local s = from and to and math.max(0, to - from) or 0
          least = math.min(least or s, s)
        end
      elseif state == "failure" or state == "cancelled" then
        other_failed = true
      elseif state == "no_runner" and n == attempts and job.name ~= M.PUBLISH_JOB then
        idle = job.name
      end
    end
    if mac.failure or mac.cancelled then
      red = true
    elseif (mac.no_runner or mac.queued) and not other_failed then
      vain = vain + (mac.no_runner and 1 or 0)
      waited = waited + (least or 0)
    end
    busy = n == attempts and (mac.running or not (mac.queued or mac.no_runner)) or false
  end
  return { vain = vain, red = red, waited = waited, busy = busy, idle = idle }
end

---` on <branch>` of a run record, or nothing.
---@param run? table
---@return string
local function on_branch(run)
  return type(run) == "table" and type(run.branch) == "string" and (" on " .. run.branch) or ""
end

---Was the CI not asked because there is no GitHub token at all (`testing ci remote` puts it in the record's `error`)?
---A `gh auth token` that only ran out of time is another word (`gh did not answer in time`): a token may well be there.
---@param rec table A record of `testing ci remote`.
---@return boolean
function M.no_token(rec)
  return type(rec) == "table"
    and type(rec.error) == "string"
    and vim.startswith(rec.error, "no GitHub token:")
end

---How long a git call of land may take: a push runs the pre-push hook (the fast pipeline of the commit), which may
---wait in the queue of testing.nvim behind heavy runs. A push that takes longer is not taken as failed blindly: land
---asks the remote where the ref is (`arrived`).
M.GIT_TIMEOUT_MS = 600000
---What the child of a LuaLS check gets beside the time limit of its step: the step ends LuaLS itself and says so.
M.LUALS_GRACE_MS = 120000

---How long `lua-language-server --version` may take.
M.LUALS_VERSION_MS = 10000

---Replaced by a spec: processes, GitHub and the clock.
M.deps = {
  ---The proof of each push for the pre-push hook (`testing.ci.land_mark`).
  mark = {
    write = function(root, mark)
      return require("testing.ci.land_mark").write(root, mark)
    end,
    clear = function(root, nonce)
      require("testing.ci.land_mark").clear(root, nonce)
    end,
  },
  ---@param dir string
  ---@param args string[]
  ---@param env? table<string, string> Added to the environment (the push of main after green).
  ---@return integer code
  ---@return string stdout
  ---@return string stderr
  git = function(dir, args, env)
    local ok, res = pcall(function()
      -- a push runs the pre-push hook (the fast pipeline of the commit): minutes, not seconds
      return require("testing.start")(
        vim.list_extend({ "git", "-C", dir }, args),
        { text = true, env = env }
      ):wait(M.GIT_TIMEOUT_MS)
    end)
    if not ok then
      return 127, "", tostring(res)
    end
    -- killed at the limit (124), or no result at all: a process of the hook kept the pipes open after the kill
    if not res or res.code == 124 then
      return 124,
        res and res.stdout or "",
        ("git %s did not finish within %d min"):format(
          tostring(args[1]),
          math.floor(M.GIT_TIMEOUT_MS / 60000)
        )
    end
    return res.code or 1, res.stdout or "", res.stderr or ""
  end,
  ---The record of `testing ci remote` for one commit of the repository.
  ---@param dir string
  ---@param sha string
  ---@param state_dir string
  ---@param workflow? string Another workflow's name (`ci.workflow.land.also`); nil: the CI workflow.
  ---@param token? string The token an earlier round of this land used (before the adapter's own sources).
  ---@param head_branch? string Only the runs of this branch (the check branch); nil: every push run of the commit.
  ---@return table rec
  ---@return string|nil token The token this round used, for the next one.
  remote = function(dir, sha, state_dir, workflow, token, head_branch)
    local recs, info = require("testing.ci.remote").collect({ { dir = dir, from_root = false } }, {
      state_dir = state_dir,
      sha = sha,
      workflow = workflow,
      token = token,
      head_branch = head_branch,
    })
    return recs[1] or { overall = "unknown", note = "no record" }, info and info.token or token
  end,
  ---The other workflows a land waits for: `ci.workflow.land.also` of the checkout's `.testing.lua`.
  ---@param dir string
  ---@return string[]|nil names
  ---@return string|nil problem
  also = function(dir)
    local loaded = require("testing.config.project").load(dir)
    if loaded.error then
      return nil, loaded.error
    end
    local ci = loaded.config.ci
    local wf = type(ci) == "table" and ci.workflow or nil
    if wf == nil then
      return {}
    end
    local cfg, problems = require("testing.ci.workflow").validate(wf)
    if not cfg then
      return nil, table.concat(problems, "; ")
    end
    return cfg.land_also
  end,
  ---Rebase the commits of a land onto a `<remote>/<branch>` that moved (`M.rebase`, with the git of these deps).
  ---@param root string
  ---@param onto string
  ---@param sha string
  rebase = function(root, onto, sha)
    return M.rebase(root, onto, sha, M.deps.git)
  end,
  ---`ci.workflow.land = { mac_later = true }` of the checkout's `.testing.lua`.
  ---@param dir string
  ---@return boolean
  mac_later = function(dir)
    local loaded = require("testing.config.project").load(dir)
    local ci = not loaded.error and loaded.config.ci or nil
    local wf = type(ci) == "table" and ci.workflow or nil
    if wf == nil then
      return false
    end
    local cfg = require("testing.ci.workflow").validate(wf)
    return cfg ~= nil and cfg.land_mac_later == true
  end,
  ---`ci.workflow.land = { mac_wait = <minutes> }` of the checkout's `.testing.lua`, nil without it.
  ---@param dir string
  ---@return integer|nil
  mac_wait = function(dir)
    local loaded = require("testing.config.project").load(dir)
    local ci = not loaded.error and loaded.config.ci or nil
    local wf = type(ci) == "table" and ci.workflow or nil
    local cfg = wf ~= nil and require("testing.ci.workflow").validate(wf) or nil
    return cfg and cfg.land_mac_wait or nil
  end,
  ---The tip an earlier land of `sha` got when it rebased onto `onto` (`M.rebased_tip`, `M.keep_rebased`): each rebase
  ---gives new commits, so without it a second land would not find the hosted run of the first one.
  rebased = {
    read = function(root, state_dir, sha, onto)
      return M.rebased_tip(root, state_dir, sha, onto, M.deps.git)
    end,
    write = function(state_dir, sha, onto, done)
      return M.keep_rebased(state_dir, sha, onto, done)
    end,
  },
  ---Start the failed jobs of a run again (`gh run rerun <id> --failed`).
  ---@param owner string
  ---@param repo string
  ---@param id any
  ---@return integer code
  ---@return string err
  rerun = function(owner, repo, id)
    local ok, res = pcall(function()
      return require("testing.start")(
        { "gh", "run", "rerun", tostring(id), "--failed", "-R", ("%s/%s"):format(owner, repo) },
        { text = true }
      ):wait(60000)
    end)
    if not ok or not res then
      return 127, tostring(res)
    end
    return res.code or 1, (res.stderr or "") .. (res.stdout or "")
  end,
  ---Cancel a run (`gh run cancel <id>`): the check run whose macOS job is made up on the branch anyway.
  ---@param owner string
  ---@param repo string
  ---@param id any
  ---@return integer code
  ---@return string err
  cancel = function(owner, repo, id)
    local ok, res = pcall(function()
      return require("testing.start")(
        { "gh", "run", "cancel", tostring(id), "-R", ("%s/%s"):format(owner, repo) },
        { text = true }
      ):wait(60000)
    end)
    if not ok or not res then
      return 127, tostring(res)
    end
    return res.code or 1, (res.stderr or "") .. (res.stdout or "")
  end,
  ---The jobs of one attempt of a run (`gh api repos/<o>/<r>/actions/runs/<id>/attempts/<n>/jobs`), trimmed to what
  ---`testing.ci.remote.job_state` reads. Nothing and the reason when GitHub does not say.
  ---@param owner string
  ---@param repo string
  ---@param id any
  ---@param n integer
  ---@return table[]|nil jobs
  ---@return string? err
  attempt_jobs = function(owner, repo, id, n)
    local ok, res = pcall(function()
      return require("testing.start")({
        "gh",
        "api",
        ("repos/%s/%s/actions/runs/%s/attempts/%d/jobs?per_page=100"):format(
          owner,
          repo,
          tostring(id),
          n
        ),
      }, { text = true }):wait(60000)
    end)
    if not ok or not res then
      return nil, tostring(res)
    end
    if res.code ~= 0 then
      return nil, vim.trim((res.stderr or "") .. (res.stdout or ""))
    end
    local dok, doc = pcall(vim.json.decode, res.stdout or "")
    if not dok or type(doc) ~= "table" or type(doc.jobs) ~= "table" then
      return nil, "GitHub answered the attempt without a jobs list"
    end
    local jobs = {}
    for _, j in ipairs(doc.jobs) do
      if type(j) == "table" then
        jobs[#jobs + 1] = {
          name = tostring(j.name or ""),
          status = j.status,
          conclusion = j.conclusion,
          created_at = j.created_at,
          completed_at = j.completed_at,
          labels = type(j.labels) == "table" and j.labels or {},
          no_runner = type(j.steps) == "table"
            and #j.steps == 0
            and (type(j.runner_name) ~= "string" or j.runner_name == ""),
        }
      end
    end
    return jobs
  end,
  ---The list of commits landed with macOS open (`testing.ci.land_mac`).
  mac = require("testing.ci.land_mac"),
  ---The step of the pipeline that runs LuaLS here (preset `luals`), when the hosted CI has a luals stage
  ---(`ci.workflow.luals`) and lua-language-server is on PATH; nil and why not (nil, nil: no luals stage, nothing to say).
  ---@param root string
  ---@return string|nil step
  ---@return string|nil why
  ---@return string|nil pinned The version of lua-language-server the hosted luals stage installs (`ci.workflow.luals`).
  luals_step = function(root)
    local loaded = require("testing.config.project").load(root)
    local ci = not loaded.error and loaded.config.ci or nil
    local wf = type(ci) == "table" and ci.workflow or nil
    local cfg = type(wf) == "table" and require("testing.ci.workflow").validate(wf) or nil
    if not (cfg and cfg.luals) then
      return nil
    end
    local pipeline = require("testing.ci.schema").load(root)
    local steps = pipeline and pipeline.steps or {}
    local names = vim.tbl_keys(steps)
    table.sort(names)
    local step
    for _, name in ipairs(names) do
      if steps[name].preset == "luals" then
        step = name
        break
      end
    end
    if not step then
      if steps.luals and steps.luals.before_land then
        return nil -- a step of the repository's own: it ran with the quick steps
      end
      return nil,
        "the pipeline has no step with the luals preset; a step of its own runs here with `before_land = true`"
    end
    if vim.fn.executable(require("testing.start_argv")({ "lua-language-server" })[1]) ~= 1 then
      return nil, "lua-language-server is not on PATH"
    end
    return step, nil, cfg.luals.version
  end,
  ---The quick steps on the commit, compared with the base (`testing ci commit <sha> --before-land`, without LuaLS: `land`
  ---runs that itself, after them). The trust gate is that of `luals_run`.
  ---@param root string
  ---@param sha string
  ---@param base string
  ---@param o { state_dir: string, no_luals: boolean }
  ---@param say fun(s: string)
  ---@return table result One entry of `testing-ci-commit/1`.
  before_land = function(root, sha, base, o, say)
    local commit = require("testing.ci.commit")
    local trust = require("testing.trust")
    local refusal = trust.check(root)
      or trust.check_commit_file(root, commit.testing_lua_at(root, sha))
    if refusal then
      return { sha = sha, verdict = "error", problems = { refusal } }
    end
    local args = assert(commit.parse({ sha, "--before-land", "--base=" .. base, "--include-docs" }))
    args.state_dir, args.no_luals, args.skip_own_luals = o.state_dir, true, o.no_luals
    return commit.check(root, sha, args, say)
  end,
  ---The version of the lua-language-server on PATH (`3.19.1`), nil when it does not say.
  ---@return string|nil
  luals_version = function()
    local ok, obj = pcall(
      require("testing.start"),
      { "lua-language-server", "--version" },
      { text = true }
    )
    if not (ok and obj) then
      return nil
    end
    local res = obj:wait(M.LUALS_VERSION_MS)
    return res.code == 0 and (res.stdout or ""):match("%d+%.%d+%.%d+") or nil
  end,
  ---Run the LuaLS check of the pipeline on the commit (`testing lint <step> --all` in a detached worktree of it; not
  ---`testing ci --snapshot --step`, which refuses a partial run): 0 clean, 1 findings, anything else no verdict (3: a
  ---dependency of the library that the worktree in the temp directory does not find).
  ---@param root string
  ---@param sha string
  ---@param step string
  ---@return integer code
  ---@return string output
  luals_run = function(root, sha, step)
    local driver = testing_paths.norm(
      vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h:h:h:h")
    ) .. "/scripts/testing.lua"
    -- the worktree is trusted as `ci commit` trusts its snapshots: only when the repository itself passed the gate
    -- and the commit's `.testing.lua` is the one it was trusted with; then the child gets `TESTING_TRUST=1` and the
    -- dependencies of the real repository (`testing.ci.commit.child_env`)
    local trust = require("testing.trust")
    local commit = require("testing.ci.commit")
    local refusal = trust.check(root)
      or trust.check_commit_file(root, commit.testing_lua_at(root, sha))
    if refusal then
      return 2, refusal
    end
    local tmp, problem = M.worktree(root, sha, M.deps.git)
    if not tmp then
      return 3, tostring(problem)
    end
    local code, out = M.luals_lint(root, tmp, step, driver)
    M.drop_worktree(root, tmp, M.deps.git)
    return code, out
  end,
  ---The LuaLS check of the base of a land (`luals_run` on it), kept per base commit and step below the state directory:
  ---the base is the same for every land until <branch> moves, so most lands run LuaLS once. Only a verdict (0, 1) is
  ---kept.
  ---@param root string
  ---@param base string
  ---@param step string
  ---@param state_dir string
  ---@return integer code
  ---@return string output
  luals_base = function(root, base, step, state_dir)
    -- `all-`: what was kept before `testing lint` listed every finding holds the first 200 of them, and the others
    -- would read as new
    local file = ("%s/testing/land-luals/all-%s-%s.json"):format(
      state_dir,
      base,
      step:gsub("[^%w_-]", "_")
    )
    local f = io.open(file, "rb")
    if f then
      local ok, doc = pcall(vim.json.decode, f:read("*a") or "")
      f:close()
      if
        ok
        and type(doc) == "table"
        and (doc.code == 0 or doc.code == 1)
        and type(doc.out) == "string"
      then
        return doc.code, doc.out
      end
    end
    local code, out = M.deps.luals_run(root, base, step)
    if code == 0 or code == 1 then
      vim.fn.mkdir(vim.fs.dirname(file), "p")
      pcall(require("lib.nvim.fs.write.atomic"), file, vim.json.encode({ code = code, out = out }))
    end
    return code, out
  end,
  ---The number of old findings when a `ci commit` kept "LuaLS: nothing new" for the tree of `sha` against `base`
  ---(`M.luals_kept`), else nil.
  ---@param root string
  ---@param sha string
  ---@param base string
  ---@param step string
  ---@param state_dir string
  ---@return integer|nil
  luals_kept = function(root, sha, base, step, state_dir)
    local code, tree = M.deps.git(root, { "rev-parse", "--verify", "--quiet", sha .. "^{tree}" })
    tree = vim.trim(tree or "")
    if code ~= 0 or tree == "" then
      return nil
    end
    return M.luals_kept(state_dir, tree, base, step)
  end,
  ---@param s integer
  sleep = function(s)
    vim.wait(s * 1000)
  end,
  ---@return integer
  now = function()
    return os.time()
  end,
  ---The latest local `ci commit` verdict of a commit: its kept results below every project of the state directory (a
  ---worktree is a project of its own, and a check in WSL2 is kept on this side too), the newest file wins.
  ---@param state_dir string
  ---@param sha string
  ---@return { verdict: string, quick: boolean, path: string }|nil
  local_verdict = function(state_dir, sha)
    local best, best_t
    -- by listing, not `glob`: a folder name with `[`, `{` or `,` is a pattern to `glob`
    local paths = {}
    local root = state_dir .. "/testing"
    local ok_root, projects = pcall(testing_paths.dir, root)
    for project, kind in ok_root and projects or function() end do
      if kind == "directory" then
        local dir = root .. "/" .. project .. "/ci-commit"
        local ok_dir, files = pcall(testing_paths.dir, dir)
        for name, fkind in ok_dir and files or function() end do
          if fkind == "file" and name:sub(1, #sha + 1) == sha .. "-" and name:match("%.json$") then
            paths[#paths + 1] = dir .. "/" .. name
          end
        end
      end
    end
    for _, path in ipairs(paths) do
      local st = vim.uv.fs_stat(path)
      local t = st and (st.mtime.sec * 1e9 + (st.mtime.nsec or 0)) or 0
      if not best_t or t > best_t then
        local okd, r = pcall(
          vim.json.decode,
          require("lib.nvim.fs.read")(path) or "",
          { luanil = { object = true } }
        )
        if okd and type(r) == "table" and r.sha == sha and type(r.verdict) == "string" then
          best, best_t = { verdict = r.verdict, quick = r.quick == true, path = path }, t
        end
      end
    end
    return best
  end,
}

---The repository part of a check branch name `ci/<repo>-<sha12>`, valid as a ref for every folder name
---(`git check-ref-format`): characters outside `[%w._-]` become `-`, a run of dots (`..` is refused anywhere in a ref)
---and leading dots (no component may start with one: `.tmp-<name>` clones) are dropped, and nothing left is `repo`.
---An ordinary name comes back unchanged, so the check branches of earlier lands are still found.
---@param name string
---@return string
function M.check_repo(name)
  local repo = tostring(name):gsub("[^%w._-]", "-"):gsub("%.%.+", "."):gsub("^%.+", "")
  return repo == "" and "repo" or repo
end

---A detached worktree of a commit in the temp directory, for work on the commit that must not touch the checkout.
---@param root string
---@param sha string
---@param git fun(dir: string, args: string[]): integer, string, string
---@return string|nil dir
---@return string|nil problem
function M.worktree(root, sha, git)
  local tmp = testing_paths.norm(vim.fn.tempname()) .. "-land-wt"
  local c, _, e = git(root, { "worktree", "add", "--detach", "--quiet", tmp, sha })
  if c ~= 0 then
    return nil, "git worktree add: " .. vim.trim(e or "")
  end
  return tmp
end

---Remove a worktree of `M.worktree`, and what git keeps of it.
---@param root string
---@param tmp string
---@param git fun(dir: string, args: string[]): integer, string, string
function M.drop_worktree(root, tmp, git)
  git(root, { "worktree", "remove", "--force", tmp })
  if vim.fn.isdirectory(tmp) == 1 then
    vim.fn.delete(tmp, "rf")
  end
  git(root, { "worktree", "prune" })
end

---Rebase the commits of `<merge-base>..<sha>` onto `onto`, in a detached worktree of their own: the checkout land
---runs in (its working tree, its branch, another session's edits) is never touched, and a conflict leaves nothing
---behind. git signs the new commits as it signs any commit here (`commit.gpgsign`, the device key); when one of the
---old commits carries a signature, every new one must be `G` (`%G?`), else the rebase counts as failed.
---@param root string
---@param onto string The fetched `<remote>/<branch>`.
---@param sha string
---@param git fun(dir: string, args: string[]): integer, string, string
---@return { sha: string, fork: string, count: integer }|nil done The new tip, the old merge-base, how many commits.
---@return { conflict?: string[], problem?: string }|nil failed The files of a conflict, or what else stopped it.
function M.rebase(root, onto, sha, git)
  local function trim(x)
    return vim.trim(x or "")
  end
  local oc, onto_sha = git(root, { "rev-parse", "--verify", "--quiet", onto .. "^{commit}" })
  onto_sha = trim(onto_sha)
  local fc, fork = git(root, { "merge-base", onto_sha, sha })
  fork = trim(fork)
  if oc ~= 0 or onto_sha == "" or fc ~= 0 or fork == "" then
    return nil, { problem = ("no common ancestor of %s and %s"):format(onto, sha:sub(1, 7)) }
  end
  -- one format, not `fork .. ".." .. sha`: the cache scanner reads a bare ".." as a path out of the project
  local range = ("%s..%s"):format(fork, sha)
  local mc, merges = git(root, { "rev-list", "--merges", range })
  if mc ~= 0 or trim(merges) ~= "" then
    return nil, { problem = "the commits to land contain a merge; rebase them by hand" }
  end
  local sc, signs = git(root, { "log", "--format=%G?", range })
  local signed = sc == 0 and trim(signs):find("[^N%s]") ~= nil
  local lc, list = git(root, { "rev-list", range })
  local count = lc == 0 and #vim.split(trim(list), "%s+", { trimempty = true }) or 0
  local tmp, werr = M.worktree(root, sha, git)
  if not tmp then
    return nil, { problem = werr }
  end
  local function drop()
    M.drop_worktree(root, tmp, git)
  end
  local rc, ro, re = git(tmp, { "rebase", "--no-autostash", onto_sha })
  if rc ~= 0 then
    local _, unmerged = git(tmp, { "diff", "--name-only", "--diff-filter=U" })
    local files = vim.split(trim(unmerged), "%s*\n%s*", { trimempty = true })
    git(tmp, { "rebase", "--abort" })
    drop()
    if #files > 0 then
      return nil, { conflict = files }
    end
    local said = trim(re) ~= "" and trim(re) or trim(ro)
    return nil, { problem = ("git rebase: %s"):format(said ~= "" and said or ("exit " .. rc)) }
  end
  local hc, new = git(tmp, { "rev-parse", "HEAD" })
  new = trim(new)
  if hc ~= 0 or not new:match("^%x+$") then
    drop()
    return nil, { problem = "no HEAD after the rebase" }
  end
  if signed then
    local nc, now = git(tmp, { "log", "--format=%G?", ("%s..%s"):format(onto_sha, new) })
    if nc ~= 0 or trim(now):find("[^G%s]") then
      drop()
      return nil,
        {
          problem = ("the rebased commits are not all signed with a good signature (%%G?: %s)"):format(
            (trim(now):gsub("%s+", " "))
          ),
        }
    end
  end
  drop()
  return { sha = new, fork = fork, count = count }
end

---@param state_dir string
---@param sha string
---@param onto string
---@return string
local function rebased_path(state_dir, sha, onto)
  return ("%s/testing/land-rebased/%s-%s.json"):format(state_dir, sha:sub(1, 20), onto:sub(1, 20))
end

---Keep what `M.rebase` made of `sha` on `onto`, for a second land of the same commit.
---@param state_dir string
---@param sha string
---@param onto string The commit it was rebased onto.
---@param done { sha: string, fork: string, count: integer }
function M.keep_rebased(state_dir, sha, onto, done)
  local path = rebased_path(state_dir, sha, onto)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  pcall(
    require("lib.nvim.fs.write.atomic"),
    path,
    vim.json.encode({
      from = sha,
      onto = onto,
      sha = done.sha,
      fork = done.fork,
      count = done.count,
    })
  )
end

---The rebased tip an earlier land kept, when the repository still has it and it stands on `onto`.
---@param root string
---@param state_dir string
---@param sha string
---@param onto string
---@param git fun(dir: string, args: string[]): integer, string, string
---@return { sha: string, fork: string, count: integer }|nil
function M.rebased_tip(root, state_dir, sha, onto, git)
  local f = io.open(rebased_path(state_dir, sha, onto), "rb")
  if not f then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, f:read("*a") or "")
  f:close()
  if
    not ok
    or type(doc) ~= "table"
    or doc.from ~= sha
    or doc.onto ~= onto
    or type(doc.sha) ~= "string"
    or not doc.sha:match("^%x+$")
    or #doc.sha ~= #sha
    or type(doc.fork) ~= "string"
    or not doc.fork:match("^%x+$")
    or type(doc.count) ~= "number"
  then
    return nil
  end
  if
    git(root, { "cat-file", "-e", doc.sha .. "^{commit}" }) ~= 0
    or git(root, { "merge-base", "--is-ancestor", onto, doc.sha }) ~= 0
  then
    return nil
  end
  return { sha = doc.sha, fork = doc.fork, count = doc.count }
end

---How a LuaLS check here differs from the hosted luals stage (`scripts/luals-ci.sh`): the version, and always the
---place, a worktree of the commit instead of the hosted checkout. Which type LuaLS infers for a field assigned in
---several files can hang on the order it reads them in (2026-12-13: a fake `usrcmds.ask` clean in the land worktree,
---a finding in the session's worktree and on the hosted stage, the same LuaLS 3.19.1 in both local runs). Nil
---without a pinned version (no luals stage).
---@param pinned string|nil
---@param here string|nil
---@return string|nil
function M.luals_conditions(pinned, here)
  if not pinned then
    return nil
  end
  local version
  if here == pinned then
    version = ("LuaLS %s as on the hosted luals stage"):format(here)
  else
    version = ("LuaLS %s here, %s on the hosted luals stage"):format(
      here or "of unknown version",
      pinned
    )
  end
  return version
    .. ", a worktree instead of its checkout: a type LuaLS infers from the order it reads files in can come out"
    .. " otherwise there (docs/CI.md)"
end

---Run the LuaLS step of the pipeline on a tree that is already there (a worktree of land, a snapshot of `ci commit`):
---`testing lint <step> --all` in a child with the dependencies of the real repository (`testing.ci.commit.child_env`).
---The caller has passed the trust gate for it. 0 clean, 1 findings, 124 ended at its time limit, anything else no verdict.
---@param root string The repository.
---@param tree string The checked-out tree.
---@param step string
---@param driver? string `scripts/testing.lua` of this checkout (default: found from this file).
---@return integer code
---@return string output
function M.luals_lint(root, tree, step, driver)
  driver = driver
    or testing_paths.norm(
        vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h:h:h:h")
      )
      .. "/scripts/testing.lua"
  local commit = require("testing.ci.commit")
  local env = commit.child_env(root, tree)
  local limit = (commit.step_timeout_ms(tree, step) or M.GIT_TIMEOUT_MS) + M.LUALS_GRACE_MS
  local ok, res = pcall(function()
    return require("testing.start")({
      vim.v.progpath,
      "-n",
      "-i",
      "NONE",
      "--headless",
      "-u",
      "NONE",
      "-l",
      driver,
      "lint",
      step,
      "--all",
      "--no-agent",
      "--root=" .. tree,
    }, { text = true, env = env }):wait(limit)
  end)
  if not ok or not res then
    return 127, tostring(res)
  end
  local code = res.code or 3
  -- POSIX reports a process a signal ended as exit code 0 plus the signal: that is no "clean"
  if code == 0 and (res.signal or 0) ~= 0 then
    code = 128 + res.signal
  end
  return code, (res.stdout or "") .. (res.stderr or "")
end

---The file that keeps "LuaLS found nothing new in this tree against this base": written by `ci commit` (its LuaLS step
---before the suite), read by `ci land`, which then skips its own LuaLS run for the same tree and base. `tree-all-`: one
---kept before every finding was compared (`luals_base`) does not count.
---@param state_dir string
---@param tree string The tree object of the commit (`<sha>^{tree}`).
---@param base string The base commit the findings were compared with.
---@param step string
---@return string
function M.luals_kept_path(state_dir, tree, base, step)
  return ("%s/testing/land-luals/tree-all-%s-%s-%s.json"):format(
    state_dir,
    tree,
    base,
    step:gsub("[^%w_-]", "_")
  )
end

---Keep that LuaLS found nothing new in `tree` against `base` (`old`: findings the base has as well).
---@param state_dir string
---@param tree string
---@param base string
---@param step string
---@param old integer
---@return boolean kept
---@return string|nil why Why it could not be written.
function M.luals_keep(state_dir, tree, base, step, old)
  local file = M.luals_kept_path(state_dir, tree, base, step)
  local okp, ok, why = pcall(
    require("lib.nvim.fs.write.atomic"),
    file,
    vim.json.encode({ tree = tree, base = base, step = step, old = old }),
    { mkdirp = true }
  )
  if okp and ok then
    return true
  end
  return false, tostring(okp and why or ok)
end

---Did a `ci commit` find nothing new by LuaLS in `tree` against `base`? The number of old findings, or nil.
---@param state_dir string
---@param tree string
---@param base string
---@param step string
---@return integer|nil old
function M.luals_kept(state_dir, tree, base, step)
  local text = require("lib.nvim.fs.read")(M.luals_kept_path(state_dir, tree, base, step))
  local ok, doc = pcall(vim.json.decode, text or "")
  if ok and type(doc) == "table" and doc.tree == tree and doc.base == base then
    return tonumber(doc.old) or 0
  end
  return nil
end

---The findings in the output of a LuaLS check (`testing lint luals`): each with its line as printed and a key without
---the position (file, message, code), so a finding whose line moved is the same finding.
---@param out string|nil
---@return { line: string, key: string }[]
function M.luals_findings(out)
  local list = {}
  for line in (out or ""):gmatch("[^\r\n]+") do
    local file, rest = line:match("^%s*(%S-%.lua):%d+:%d+:?%s+(%[.*)$")
    if file then
      list[#list + 1] =
        { line = vim.trim(line), key = file:gsub("\\", "/") .. " " .. vim.trim(rest) }
    end
  end
  return list
end

---The findings of a land that its base does not have, counted by key (a second equal finding in the same file is new
---when the base has only one).
---@param mine { line: string, key: string }[]
---@param base { line: string, key: string }[]
---@return string[] new The lines of the new findings.
---@return integer old How many of the land's findings the base has.
function M.luals_new(mine, base)
  local left = {}
  for _, f in ipairs(base) do
    left[f.key] = (left[f.key] or 0) + 1
  end
  local new, old = {}, 0
  for _, f in ipairs(mine) do
    if (left[f.key] or 0) > 0 then
      left[f.key] = left[f.key] - 1
      old = old + 1
    else
      new[#new + 1] = f.line
    end
  end
  return new, old
end

---Local verdicts that make the state red: what `ci commit` found new or could not compare (exit 1 there).
M.HOLDING = { regression = true, unclassified = true }

---The commits whose red local verdict is still red at the tip. Read oldest first: a `regression` or `unclassified`
---commit makes the state red, a `clean` one makes it green again (the run at that commit was green), and any other
---verdict (`known-red`, `flaky`, `nothing-affected`, `docs-only`) or none leaves it as it was.
---@param verdicts { sha: string, kept: { verdict: string, quick?: boolean, path?: string }|nil }[] Oldest first.
---@return { sha: string, kept: table }[] red The red commits since the last clean one; empty: the tip is not red.
function M.still_red(verdicts)
  local red = {}
  for _, it in ipairs(verdicts) do
    local v = it.kept and it.kept.verdict
    if v and M.HOLDING[v] then
      red[#red + 1] = it
    elseif v == "clean" then
      red = {}
    end
  end
  return red
end

---@class Testing.Ci.Land.Args
---@field rev string
---@field root string
---@field branch string
---@field remote string
---@field timeout integer Minutes.
---@field keep boolean
---@field also string[] More workflows (`--also=<name>`) besides `ci.workflow.land.also`.
---@field ignore_local boolean Land although a local `ci commit` verdict of a commit is red (`--ignore-local`).
---@field no_rebase boolean Stop at a `<remote>/<branch>` that moved instead of rebasing onto it (`--no-rebase`).
---@field no_check boolean Push the check branch without the quick steps and LuaLS (`--no-check`).
---@field no_luals boolean Push the check branch without the local LuaLS check (`--no-luals`).
---@field mac_later boolean Land when only the macOS job never got a runner (`--mac-later`; or `ci.workflow.land.mac_later`).
---@field mac_wait? integer Minutes the macOS job may wait for a runner (`--mac-wait`; or `ci.workflow.land.mac_wait`).
---@field rerun boolean With `--open-mac`: start the runs with a macOS job without a runner again.
---@field open_mac boolean List the commits landed with macOS open (`--open-mac`).
---@field no_queue boolean Land without the line of lands of this machine (`--no-queue`).
---@field queue_wait? integer Minutes to wait for the lands before this one (`--queue-wait`; default `land_queue.WAIT_MIN`).
---@field queue? Testing.Queue The queue of testing.nvim (the command-line entry arms it; a library call has none).
---@field queue_opts? table `queue.acquire` options (specs).
---@field queue_wait_s? number Seconds `M.run` waited for its turn (set by it; not part of `duration_s` of the metrics line).
---@field state_dir? string
---@field help boolean

---After a land with macOS open two runs wait for a macOS runner for the same commit: the check branch's and the one
---the push of the branch started. The check run is cancelled once the branch's run shows a macOS job of its own, and
---only while nothing but that job is open in it (a macOS job that has its runner stays). `ci remote` and `--open-mac`
---read the newest run of the commit, the branch's, so the cancelled one is not a red. The open entry then names the
---branch's run.
---@param d table `M.deps`
---@param say fun(s: string)
---@param ctx { root: string, state_dir: string, sha: string, check: string, branch: string, workflow: string|nil, token: string|nil, entry: table }
function M.cancel_check_run(d, say, ctx)
  local deadline = d.now() + M.MAC_RUN_S
  local token = ctx.token
  local main
  while true do
    local rec
    rec, token = d.remote(ctx.root, ctx.sha, ctx.state_dir, ctx.workflow, token, ctx.branch)
    local mac = type(rec.os) == "table" and rec.os.macos or nil
    -- only a job that still checks something: one that was cancelled or got no runner there makes nothing up
    local live = mac and (mac.state == "queued" or mac.state == "running" or mac.state == "success")
    if type(rec.run) == "table" and rec.run.id ~= nil and live then
      main = rec
      break
    end
    if d.now() >= deadline then
      say(
        ("land: %s has no run with a macOS job yet: the check run %s stays"):format(
          ctx.branch,
          tostring(ctx.entry.run_id)
        )
      )
      return
    end
    d.sleep(M.POLL_S)
  end
  local check = d.remote(ctx.root, ctx.sha, ctx.state_dir, ctx.workflow, token, ctx.check)
  -- only the run this land waited for, and only one that still waits for nothing but a macOS runner
  if
    type(check.run) ~= "table"
    or check.run.id ~= ctx.entry.run_id
    or check.run.id == main.run.id
    or not (M.mac_waits(check) or (M.mac_only(check) and check.run.status ~= "completed"))
  then
    return
  end
  local code, err = d.cancel(check.owner, check.repo, check.run.id)
  if code ~= 0 then
    say(
      ("land: the check run %s could not be cancelled (%s): its macOS job waits beside the one of %s"):format(
        tostring(check.run.id),
        vim.trim(err or ""),
        ctx.branch
      )
    )
    return
  end
  say(
    ("land: the check run %s is cancelled: its macOS job is made up by run %s on %s"):format(
      tostring(check.run.id),
      tostring(main.run.id),
      ctx.branch
    )
  )
  ctx.entry.run_id, ctx.entry.run_url = main.run.id, main.run.url
  local ok, rerr = d.mac.record(ctx.state_dir, ctx.entry)
  if not ok then
    say("land: the open macOS entry keeps the cancelled run: " .. tostring(rerr))
  end
end

local VALUED = {
  root = true,
  branch = true,
  remote = true,
  timeout = true,
  also = true,
  ["state-dir"] = true,
  ["queue-wait"] = true,
  ["mac-wait"] = true,
}

---@param argv string[] The arguments after `land`.
---@return Testing.Ci.Land.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Land.Args
  local args = {
    rev = "HEAD",
    root = ".",
    branch = "main",
    remote = "origin",
    timeout = M.TIMEOUT_MIN,
    keep = false,
    also = {},
    ignore_local = false,
    no_rebase = false,
    no_check = false,
    no_luals = false,
    no_queue = false,
    mac_later = false,
    open_mac = false,
    rerun = false,
    help = false,
  }
  local revs = {}
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    key = key or a:match("^%-%-([%w%-]+)$")
    if a == "-h" or key == "help" then
      args.help = true
    elseif key == "keep" and value == nil then
      args.keep = true
    elseif key == "ignore-local" and value == nil then
      args.ignore_local = true
    elseif key == "no-rebase" and value == nil then
      args.no_rebase = true
    elseif key == "no-check" and value == nil then
      args.no_check = true
    elseif key == "no-luals" and value == nil then
      args.no_luals = true
    elseif key == "no-queue" and value == nil then
      args.no_queue = true
    elseif key == "mac-later" and value == nil then
      args.mac_later = true
    elseif key == "open-mac" and value == nil then
      args.open_mac = true
    elseif key == "rerun" and value == nil then
      args.rerun = true
    elseif key and VALUED[key] then
      if value == nil then
        i = i + 1
        value = argv[i]
      end
      if value == nil or value == "" or value:sub(1, 1) == "-" then
        return nil, ("--%s needs a value"):format(key)
      end
      if key == "timeout" then
        local n = tonumber(value)
        if not n or n ~= math.floor(n) or n < 1 or n > 600 then
          return nil, "--timeout: minutes, a whole number from 1 to 600"
        end
        args.timeout = n
      elseif key == "mac-wait" then
        local n = tonumber(value)
        if not require("testing.ci.workflow").is_mac_wait(n) then
          return nil, "--mac-wait: minutes, a whole number from 1 to 600"
        end
        args.mac_wait = n
      elseif key == "queue-wait" then
        local n = tonumber(value)
        local max = require("testing.ci.land_queue").WAIT_MAX_MIN
        if not n or n ~= math.floor(n) or n < 1 or n > max then
          return nil, ("--queue-wait: minutes, a whole number from 1 to %d"):format(max)
        end
        args.queue_wait = n
      elseif key == "state-dir" then
        args.state_dir = value
      elseif key == "also" then
        for name in value:gmatch("[^,]+") do
          if not require("testing.ci.workflow").is_workflow_name(name) then
            return nil, ("--also: %s is no workflow name"):format(name)
          end
          args.also[#args.also + 1] = name
        end
      else
        args[key] = value
      end
    elseif a:sub(1, 1) == "-" then
      return nil, ("unknown argument %s"):format(a)
    else
      revs[#revs + 1] = a
    end
    i = i + 1
  end
  if #revs > 1 then
    return nil, "land one commit at a time"
  end
  if args.rerun and not args.open_mac then
    return nil, "--rerun belongs to --open-mac"
  end
  args.rev = revs[1] or args.rev
  local snapshot = require("testing.ci.snapshot")
  for _, name in ipairs({ args.rev, args.branch, args.remote }) do
    if not snapshot.valid_rev(name) then
      return nil, ("not a revision or a branch: %s"):format(name)
    end
  end
  return args
end

---The cells of a red record, one line each.
---@param rec table
---@return string[]
local function cells(rec)
  local out = {}
  local names = vim.tbl_keys(type(rec.os) == "table" and rec.os or {})
  table.sort(names)
  for _, sys in ipairs(names) do
    local c = rec.os[sys]
    out[#out + 1] = ("  %-8s %s%s"):format(sys, tostring(c.state), c.url and ("  " .. c.url) or "")
  end
  return out
end

---One round of a land: the commit (rebased onto a `<remote>/<branch>` that moved before), its check branch, the hosted
---run, main. A green run whose `<branch>` moved meanwhile returns `EXIT_RED` and the green tip: `M.run` rebases it in
---a round of its own (`--no-rebase`: it stops here, as before).
---@param args Testing.Ci.Land.Args
---@param say fun(s: string)
---@param state_dir string
---@return integer code
---@return { sha: string, base: string }|nil again Green, but `<branch>` moved meanwhile: land this tip once more.
local function land_once(args, say, state_dir)
  local d = M.deps
  local root = testing_paths.root(args.root):gsub("/$", "")
  local function git(...)
    return d.git(root, { ... })
  end
  local hook = require("testing.ci.hook")
  ---Every push of land (the check branch, main after green, a deletion) says so to the pre-push hook of this checkout,
  ---with a proof: a mark in the git directory that names exactly this push (`testing.ci.land_mark`), whose nonce the
  ---push carries in `TESTING_LAND_PUSH`. The guard lets only that push through (main only after green), `ci verify`
  ---answers `landed`, `trust --pushed` releases only main after green. Without a mark the hook checks as usual.
  ---@param mark { ref: string, sha?: string, main?: boolean }
  local function push(mark, ...)
    local nonce, merr = d.mark.write(root, mark)
    if not nonce then
      say(
        ("land: no mark for the pre-push hook (%s): it checks this push as usual"):format(
          tostring(merr)
        )
      )
      return d.git(root, { "push", ... })
    end
    local c, o, e = d.git(root, { "push", ... }, { [hook.LAND_PUSH_ENV] = nonce })
    d.mark.clear(root, nonce)
    -- The hook refused the mark: once more with a new one, saying why. A second land after a red one was refused
    -- this way while a third one, a minute later, went through (2026-12-07); the hook's reason is in the line.
    if c ~= 0 and tostring(e):find("not the one testing ci land announced", 1, true) then
      local why = tostring(e):match("why: ([^\r\n]+)") or vim.trim(tostring(e))
      say(
        ("land: the pre-push hook refused the mark of this push (%s); once more with a new mark"):format(
          why
        )
      )
      nonce = d.mark.write(root, mark)
      if nonce then
        c, o, e = d.git(root, { "push", ... }, { [hook.LAND_PUSH_ENV] = nonce })
        d.mark.clear(root, nonce)
      end
    end
    return c, o, e
  end
  local code, out = git("rev-parse", "--verify", "--quiet", args.rev .. "^{commit}")
  local _, err
  local sha = code == 0 and vim.trim(out) or nil
  if not sha or not sha:match("^%x+$") then
    say(("land: %s is no commit of %s"):format(args.rev, root))
    return M.EXIT_USAGE
  end
  local short = sha:sub(1, 7)
  local upstream = args.remote .. "/" .. args.branch
  -- The GitHub token of the first round that had one, for every later round of this land: `gh auth token` is asked
  -- once, and a lookup that fails in the middle of the wait (seen under load, and in a session where it stayed empty)
  -- no longer turns a round into `unknown (could not ask: no GitHub token)`.
  ---@type string|nil
  local token
  ---Did a push that failed or ran out of time arrive anyway? The ref on the remote names the commit, or a commit
  ---after it: a parallel push may have moved the branch on between our push and this look (`FALLEN-07`).
  ---@param ref string A branch name.
  ---@return boolean
  local function arrived(ref)
    local c, o = git("ls-remote", args.remote, "refs/heads/" .. ref)
    local tip = c == 0 and (o or ""):match("^(%x+)") or nil
    if not tip then
      return false
    end
    if tip == sha then
      return true
    end
    -- fetched, the tip is a local object: does it contain the commit?
    return git("fetch", "--quiet", args.remote, "refs/heads/" .. ref) == 0
      and git("merge-base", "--is-ancestor", sha, tip) == 0
  end
  ---The reason of a failed git call, never empty: a push that ends non-zero without a word names its exit code.
  ---@param c integer
  ---@param e string|nil
  ---@return string
  local function reason(c, e)
    local text = vim.trim(e or "")
    return text ~= "" and text or ("exit %s without a message"):format(tostring(c))
  end

  ---Is `<remote>/<branch>` (fetched now) an ancestor of the commit? "same", "ancestor", "moved" or nil, problem.
  local function where()
    local c, _, e = git("fetch", "--quiet", args.remote, args.branch)
    if c ~= 0 then
      return nil, ("git fetch %s %s failed: %s"):format(args.remote, args.branch, vim.trim(e))
    end
    local c2, base = git("rev-parse", "--verify", "--quiet", upstream .. "^{commit}")
    base = vim.trim(base)
    if c2 ~= 0 or base == "" then
      return nil, ("%s does not exist"):format(upstream)
    end
    if base == sha then
      return "same"
    end
    return git("merge-base", "--is-ancestor", base, sha) == 0 and "ancestor" or "moved", base
  end

  local pos, base = where()
  if not pos then
    say("land: " .. tostring(base))
    return M.EXIT_INFRA
  end
  -- the commits whose local verdicts hold the land (1a): of the commit as given, also after a rebase (the rebased
  -- ones were never checked here; a commit rewritten with the same tree keeps its verdict, `CI-11`)
  local verdict_range, verdict_sha = ("%s..%s"):format(tostring(base), sha), sha

  -- another session landed meanwhile: rebase onto it (in a worktree of its own) and land the new tip
  if pos == "moved" and not args.no_rebase then
    local onto = tostring(base)
    local done, failed = d.rebased.read(root, state_dir, sha, onto), nil
    local kept = done ~= nil
    if not done then
      done, failed = d.rebase(root, upstream, sha)
      -- (another session's fetch may have moved the ref since: then the tip stands on another commit)
      local oc, now_at = git("rev-parse", "--verify", "--quiet", upstream .. "^{commit}")
      if done and oc == 0 and vim.trim(now_at or "") == onto then
        d.rebased.write(state_dir, sha, onto, done)
      end
    end
    if not done then
      failed = failed or {}
      if failed.conflict then
        say(
          ("land: %s moved meanwhile (%s), and rebasing %s onto it conflicts in %s; nothing changed here. Rebase onto %s by hand and land again"):format(
            upstream,
            tostring(base):sub(1, 7),
            short,
            table.concat(failed.conflict, ", "),
            upstream
          )
        )
      else
        say(
          ("land: %s moved meanwhile (%s), and %s could not be rebased onto it: %s. Rebase onto %s and land again"):format(
            upstream,
            tostring(base):sub(1, 7),
            short,
            tostring(failed.problem),
            upstream
          )
        )
      end
      return M.EXIT_RED
    end
    say(
      ("land: %s moved meanwhile (%s): %s %d commit(s) onto it, %s -> %s; landing %s (the branch here still points at %s: git rebase %s)"):format(
        upstream,
        tostring(base):sub(1, 7),
        kept and "an earlier land rebased" or "rebased",
        done.count,
        short,
        done.sha:sub(1, 7),
        done.sha:sub(1, 7),
        short,
        upstream
      )
    )
    verdict_range = ("%s..%s"):format(done.fork, sha)
    sha = done.sha
    short = sha:sub(1, 7)
    pos = "ancestor"
  end

  -- the repository's name, also from a linked worktree of it (`testing.metrics.repo_name`), not the folder's
  local repo = M.check_repo(require("testing.metrics").repo_name(root))
  local check = ("ci/%s-%s"):format(repo, sha:sub(1, 12))

  -- check branches an earlier land left behind (killed before its cleanup: 2026-11-30, an outer `timeout` ended a land
  -- while the hosted CI ran) go once their commit is on main; a branch whose commit is not there (a land still waiting,
  -- a red one) stays. A commit missing here is not on the fetched main either, so it stays too.
  if not args.keep then
    local prefix = ("refs/heads/ci/%s-"):format(repo)
    local lc, lout = git("ls-remote", args.remote, prefix .. "*")
    for line in (lc == 0 and lout or ""):gmatch("[^\n]+") do
      local tip, ref = line:match("^(%x+)%s+(%S+)$")
      local tail = ref and ref:sub(1, #prefix) == prefix and ref:sub(#prefix + 1) or nil
      if
        tip
        and tail
        and tail:match("^%x+$")
        and git("merge-base", "--is-ancestor", tip, upstream) == 0
      then
        local name = ref:sub(#"refs/heads/" + 1)
        local dc, _, de = push({ ref = ref }, "--quiet", args.remote, "--delete", ref)
        if dc == 0 then
          say(("land: %s is on %s already, its check branch goes"):format(name, upstream))
        else
          say(
            ("land: the landed check branch %s could not be deleted: %s"):format(
              name,
              reason(dc, de)
            )
          )
        end
      end
    end
  end

  if pos == "same" then
    say(("land: %s is %s already"):format(short, upstream))
    return M.EXIT_OK
  elseif pos == "moved" then
    say(
      ("land: %s (%s) is not an ancestor of %s: it moved meanwhile (--no-rebase). Rebase onto %s and land again"):format(
        upstream,
        tostring(base):sub(1, 7),
        short,
        upstream
      )
    )
    return M.EXIT_RED
  end

  -- the local verdicts of what goes out: a `ci commit` that found something new (a quick run per commit, `CI-01`) holds
  -- the land, whatever the shell made of its exit code (a pipe such as `| tail` hides it: 2026-11-21, a red quick run
  -- went on to land). The commits are read oldest first (`M.still_red`): a later clean commit is the fix of an earlier
  -- red one, a later known-red one is not. Only the newest verdict of each commit counts.
  if not args.ignore_local then
    -- one format, not `base .. ".." .. sha`: the cache scanner reads a bare ".." as a path out of the project
    local rc, list = git("rev-list", "--reverse", verdict_range)
    local shas = rc == 0 and vim.split(vim.trim(list), "%s+", { trimempty = true })
      or { verdict_sha }
    local verdicts = {}
    for i, c in ipairs(shas) do
      verdicts[i] = { sha = c, kept = d.local_verdict(state_dir, c) }
    end
    local held = {}
    for _, it in ipairs(M.still_red(verdicts)) do
      held[#held + 1] = ("  %s %s%s  %s"):format(
        it.sha:sub(1, 7),
        it.kept.verdict:upper(),
        it.kept.quick and " quick" or "",
        it.kept.path or ""
      )
    end
    if #held > 0 then
      say(
        ("land: %d commit(s) of %s..%s are red in their local ci commit verdict; %s does not move"):format(
          #held,
          tostring(base):sub(1, 7),
          short,
          upstream
        )
      )
      for _, line in ipairs(held) do
        say(line)
      end
      say(
        "land: fix them, or check again (testing ci commit <sha> --force); --ignore-local lands anyway"
      )
      return M.EXIT_RED
    end
  end

  local wc, wtext = git("show", sha .. ":.github/workflows/ci.yml")
  if wc ~= 0 or not wtext:find('"ci/**"', 1, true) then
    say(
      ("land: the workflow of %s does not run on ci/**: set ci.workflow.land = true in .testing.lua and regenerate it (testing init --workflow=public --force)"):format(
        short
      )
    )
    return M.EXIT_USAGE
  end

  -- the other workflows main waits for (ci.workflow.land.also, --also): read before anything is pushed, and an
  -- unreadable .testing.lua stops here, it must not land without the workflows it names
  local also, why_not = d.also(root)
  if not also then
    say(("land: cannot read ci.workflow.land of %s: %s"):format(root, tostring(why_not)))
    return M.EXIT_USAGE
  end
  ---@type (string|false)[] false: the CI workflow (the default of `testing ci remote`)
  local workflows = { false }
  local seen = {}
  for _, name in ipairs(vim.list_extend(vim.deepcopy(also), args.also)) do
    if not seen[name:lower()] then
      seen[name:lower()] = true
      workflows[#workflows + 1] = name
    end
  end

  -- the runs of the commit before its check branch is pushed: one that is green and completed already (an earlier land
  -- that gave up, or whose push of main failed) is the verdict, nothing is checked twice; any other is told apart from
  -- the run of this push by its id, not by the clocks of the machine and of GitHub
  ---@type table[]
  local before = {}
  local all_green_before = true
  for i, wf in ipairs(workflows) do
    before[i], token = d.remote(root, sha, state_dir, wf or nil, token)
    if not done_green(before[i]) then
      all_green_before = false
    end
  end

  local pushed = false
  local function drop_check()
    if not pushed then
      return
    end
    if args.keep then
      say(("land: the check branch %s stays (--keep)"):format(check))
      return
    end
    local c, _, e = push(
      { ref = "refs/heads/" .. check },
      "--quiet",
      args.remote,
      "--delete",
      "refs/heads/" .. check
    )
    if c ~= 0 then
      say(("land: the check branch %s could not be deleted: %s"):format(check, vim.trim(e)))
    end
  end

  local recs = {}
  if all_green_before then
    recs = before
    local run = before[1].run
    say(
      ("land: %s is green already on the hosted CI%s: no new run, %s moves to it"):format(
        short,
        on_branch(run),
        upstream
      )
    )
  end
  -- The check branch of an earlier land of this commit is still there at the commit (killed, `--keep`, or given up on a
  -- job without a runner): while its run goes (the rerun land itself asked for), that run is the verdict, waited for
  -- like one of this land. A new push would start a second full run and make the first one count for nothing
  -- (2026-12-22, rules.nvim@fd66459). Every awaited workflow has to go or be green there: a completed run that is not
  -- green, or none, needs the new push below.
  local left_here, waits = false, false
  if not all_green_before then
    local lc, lout = git("ls-remote", args.remote, "refs/heads/" .. check)
    left_here = lc == 0 and (lout or ""):match("^(%x+)") == sha
    -- a run goes on when its check branch is gone (a land that gave up at its deadline once deleted it): asked for when
    -- the commit has a run that still goes
    local brun = type(before[1].run) == "table" and before[1].run or {}
    waits = left_here or (lc == 0 and brun.status ~= nil and brun.status ~= "completed")
    for _, wf in ipairs(waits and workflows or {}) do
      local r
      r, token = d.remote(root, sha, state_dir, wf or nil, token, check)
      local run = type(r.run) == "table" and r.run or nil
      if not (done_green(r) or (run and run.status and run.status ~= "completed")) then
        waits = false
        break
      end
    end
  end
  local red_wf
  ---@type { run: table, attempt: integer }|nil Set when the land goes on although macOS never got a runner.
  local mac_open
  ---@type table|nil The entry of `mac_open`, written before the push of the branch.
  local mac_entry
  -- The quick steps before the check branch goes out: 40 of 170 red hosted runs of three days were a wrong format, a
  -- lint warning or a generated file somebody had not made anew (2026-12-25), all of it told here in seconds. The same
  -- rule as for LuaLS below: only what the base does not have holds.
  if not all_green_before and not waits and args.no_check then
    say(
      "land: the quick steps and LuaLS are not checked here (--no-check); the hosted CI checks them"
    )
  elseif not all_green_before and not waits then
    local bl = d.before_land(root, sha, tostring(base), {
      state_dir = state_dir,
      no_luals = args.no_luals,
    }, function(s)
      say("land: " .. s)
    end)
    local green = bl.verdict == "clean" or bl.verdict == "known-red" or bl.verdict == "empty"
    if green then
      local names = vim.list_extend({}, bl.kept_steps or {})
      for _, s in ipairs(bl.steps_head or {}) do
        if s.state ~= "skipped" then
          names[#names + 1] = s.name
        end
      end
      if #names > 0 then
        say(
          ("land: nothing new in %s (%s%s)"):format(
            short,
            table.concat(names, ", "),
            #(bl.known or {}) > 0 and ("; %d finding(s) %s has already"):format(#bl.known, upstream)
              or ""
          )
        )
      end
    elseif #(bl.new or {}) > 0 or bl.late then
      say(
        bl.late and ("land: %s; nothing pushed"):format(tostring((bl.problems or {})[1]))
          or ("land: %d new finding(s) in %s that %s does not have; nothing pushed:"):format(
            #bl.new,
            short,
            upstream
          )
      )
      for i = 1, math.min(#(bl.new or {}), 30) do
        local it = bl.new[i]
        local at = it.file ~= vim.NIL and it.file or nil
        if at and it.line ~= vim.NIL and it.line then
          at = at .. ":" .. it.line
        end
        say(("  [%s] %s%s"):format(it.step, at and (at .. ": ") or "", tostring(it.text)))
      end
      if #(bl.new or {}) > 30 then
        say(("  ... and %d more"):format(#bl.new - 30))
      end
      say(
        ("land: fix them and land again (testing ci commit %s --before-land shows them); --no-check lands anyway"):format(
          short
        )
      )
      return bl.late and M.EXIT_INFRA or M.EXIT_RED
    else
      say(
        ("land: the quick steps gave no verdict here (%s); the hosted CI checks them"):format(
          tostring((bl.problems or {})[1] or bl.verdict):gsub("\n", " ")
        )
      )
    end
  end
  -- LuaLS before the check branch goes out: the hosted luals stage of a land once found what no local quick run had
  -- looked at (2026-12-07, two `duplicate-set-field` and a type warning outside the diff), and each round cost ~15 min
  -- of hosted CI. The commit itself, in a worktree of it, the whole workspace. A finding holds the land when the base
  -- (<remote>/<branch>) does not have it already, in whatever file (decided 2026-12-12): a change can make LuaLS
  -- report in a file it does not touch, and a main that is red already must not hold every land.
  if not all_green_before and not waits and not args.no_luals and not args.no_check then
    local step, why, pinned = d.luals_step(root)
    if not step then
      if why then
        say("land: LuaLS not checked here (" .. why .. "); the hosted CI checks it")
      end
    elseif d.luals_kept(root, sha, tostring(base), step, state_dir) then
      say(
        ("land: LuaLS: ci commit found nothing new in this tree against %s (kept), not run again"):format(
          tostring(base):sub(1, 7)
        )
      )
    else
      say(("land: LuaLS on %s before the push (step %s; --no-luals skips it)"):format(short, step))
      local differs = M.luals_conditions(pinned, pinned and d.luals_version() or nil)
      if differs then
        say("land: " .. differs)
      end
      local lc, lout = d.luals_run(root, sha, step)
      if lc == 0 then
        say(("land: LuaLS clean on %s"):format(short))
      elseif lc == M.EXIT_TIMEOUT then
        -- no result is not "nothing found": a full machine must not let a finding through
        say(
          ("land: LuaLS on %s was ended at its time limit (is the machine full?): no result, nothing pushed"):format(
            short
          )
        )
        say("land: land again when it is quieter; --no-luals lands without the check")
        return M.EXIT_INFRA
      elseif lc ~= 1 then
        say(
          ("land: LuaLS could not check %s here (exit %s); the hosted CI checks it"):format(
            short,
            tostring(lc)
          )
        )
      else
        local mine = M.luals_findings(lout)
        local base_sha = tostring(base)
        local bc, bout = d.luals_base(root, base_sha, step, state_dir)
        local held, old = {}, 0
        if #mine == 0 then
          -- red without a finding this can read: hold it, with the end of the run
          held = vim.split(vim.trim(lout or ""), "\n", { plain = true })
          held = vim.list_slice(held, math.max(1, #held - 29))
        elseif bc ~= 0 and bc ~= 1 then
          -- the base could not be checked: nothing to compare with, every finding holds
          say(
            ("land: LuaLS could not check the base %s (exit %s): every finding counts"):format(
              base_sha:sub(1, 7),
              tostring(bc)
            )
          )
          for _, f in ipairs(mine) do
            held[#held + 1] = f.line
          end
        else
          held, old = M.luals_new(mine, bc == 1 and M.luals_findings(bout) or {})
        end
        if #held > 0 then
          say(
            ("land: LuaLS finds %d new finding(s) in %s that %s does not have; nothing pushed:"):format(
              #held,
              short,
              upstream
            )
          )
          for i = 1, math.min(#held, 30) do
            say("  " .. held[i])
          end
          if #held > 30 then
            say(("  ... and %d more"):format(#held - 30))
          end
          say(
            ("land: fix them and land again (testing lint %s --all on it shows them); --no-luals lands anyway"):format(
              step
            )
          )
          return M.EXIT_RED
        end
        say(
          ("land: LuaLS: no new finding in %s; %d on %s already (the hosted luals stage sees them too)"):format(
            short,
            old,
            upstream
          )
        )
      end
    end
  end
  if not all_green_before then
    if waits then
      say(
        (
          left_here
            and "land: %s is there already from an earlier land and its run still goes: waiting for it, no new run"
          or "land: the run of an earlier land on %s still goes: waiting for it, no new run"
        ):format(check)
      )
    else
      -- the check branch of an earlier land is still at the commit, without a run to wait for: a push of it changes
      -- nothing, git hands the pre-push hook no refs, the hook refuses, and no new run starts (2026-12-07). It goes
      -- first, and the push below makes it anew for a run of this land.
      if left_here then
        local dc, _, de = push(
          { ref = "refs/heads/" .. check },
          "--quiet",
          args.remote,
          "--delete",
          "refs/heads/" .. check
        )
        if dc == 0 then
          say(
            ("land: %s is there already from an earlier land: it goes and is pushed anew, for a new run"):format(
              check
            )
          )
        else
          say(
            ("land: %s is there already, and could not be deleted: %s"):format(
              check,
              reason(dc, de)
            )
          )
        end
      end
      say(("land: %s -> %s, the hosted CI checks it"):format(short, check))
      code, _, err = push(
        { ref = "refs/heads/" .. check, sha = sha },
        "--quiet",
        args.remote,
        sha .. ":refs/heads/" .. check
      )
      if code ~= 0 and arrived(check) then
        say(
          ("land: the push of %s reported %s, but %s is there: the hosted CI checks it"):format(
            check,
            reason(code, err),
            short
          )
        )
      elseif code ~= 0 then
        say(("land: the push of %s failed: %s"):format(check, reason(code, err)))
        return M.EXIT_INFRA
      end
    end
    pushed = left_here or not waits
    -- the hosted CI takes minutes: rule CI-10, the next small task meanwhile
    require("testing.ci.hint").say(say)

    local pushed_at = d.now()
    local deadline = pushed_at + args.timeout * 60
    ---Is `run` (the newest run of the commit now) one from before this push, not the run of the check branch?
    ---@param run table
    ---@param b table The record of the look before the push.
    ---@return boolean
    local function earlier(run, b)
      local brun = type(b) == "table" and type(b.run) == "table" and b.run or nil
      if brun and brun.id ~= nil and run.id ~= nil then
        return run.id == brun.id
      end
      if not brun and type(b) == "table" and b.overall ~= nil and b.overall ~= "unknown" then
        -- the commit had no run before the push: every run now is this push's
        return false
      end
      -- the look before told nothing (GitHub unreachable, a record without ids): the clocks, a minute of slack
      local created = require("testing.ci.remote").epoch(run.created_at)
      return created ~= nil and created < pushed_at - 60
    end
    ---One look at the run of `wf` (false: the CI workflow) for the commit: its state and record.
    ---@param wf string|false
    ---@param i integer
    ---@return string state
    ---@return table rec
    local function look(wf, i)
      local rec
      -- the run of the check branch only: the same commit pushed to another branch at the same time (a run cancelled
      -- there as a duplicate) is not the verdict of this land
      rec, token = d.remote(root, sha, state_dir, wf or nil, token, check)
      local state = rec.overall or "unknown"
      local run = type(rec.run) == "table" and rec.run or nil
      -- (a run of the check branch this land waits for instead of pushing is its own run, whatever its age)
      if run and not waits and earlier(run, before[i]) then
        -- a run of the same commit from before this push: green and completed it is the verdict (the same commit, the
        -- same workflow file); still going, it is waited for (no `no_run`: the commit is being checked); red, it is no
        -- answer for this push (an earlier land that was red) until the run of the check branch exists
        if done_green(rec) then
          return "success",
            vim.tbl_extend(
              "force",
              rec,
              { note = ("an earlier run of this commit%s is green"):format(on_branch(run)) }
            )
        end
        if run.status ~= "completed" and not RED[state] then
          return "running",
            vim.tbl_extend("force", rec, {
              overall = "running",
              note = ("an earlier run of this commit%s still runs"):format(on_branch(run)),
            })
        end
        return "no_run",
          {
            overall = "no_run",
            earlier = run,
            note = ("only an older run of this commit so far: %s%s"):format(state, on_branch(run)),
          }
      end
      -- every job created so far is green, but the run is not completed: a job that GitHub creates later (`needs:`)
      -- or the run's own conclusion could still be red, so this is no verdict yet
      if GREEN[state] and run and run.status and run.status ~= "completed" then
        return "running",
          vim.tbl_extend(
            "force",
            rec,
            { overall = "running", note = "jobs green, the run is not completed yet" }
          )
      end
      -- a job without a runner while other jobs of the run still go: one of them can still fail, so no answer yet
      if state == "no_runner" and run and run.status and run.status ~= "completed" then
        return "running",
          vim.tbl_extend(
            "force",
            rec,
            { overall = "running", note = "a job got no runner, the run is not completed yet" }
          )
      end
      return state, rec
    end
    ---`ci/x` for the CI workflow (as before), `ci/x (native)` for another one.
    local function where_of(wf)
      return wf and ("%s (%s)"):format(check, wf) or check
    end
    local last = {}
    local mac_allowed = args.mac_later or d.mac_later(root)
    local mac_wait = args.mac_wait or d.mac_wait(root) or M.MAC_WAIT_MIN
    if args.mac_wait and not mac_allowed then
      say(
        "land: --mac-wait counts only with --mac-later (or ci.workflow.land.mac_later): macOS is waited for"
      )
    end
    -- when to ask next how long the macOS job has waited: the attempts are a request each
    local mac_ask_at, mac_said = 0, nil
    local rerun_done = false
    while true do
      local all_green = true
      local others_green = true
      -- the first workflow whose job got no runner: no verdict, but only once no other workflow is red or still runs
      -- (a red later workflow wins, whatever the order; review-welle7b, 2026-12-08)
      local idle_wf
      local settled = true
      for i, wf in ipairs(workflows) do
        local state, rec = look(wf, i)
        recs[i] = rec
        -- without a token the run can never be read: waiting out the deadline would learn nothing. The check branch
        -- stays (the hosted CI goes on there and a later land takes its verdict)
        if M.no_token(rec) then
          local slug = rec.owner and (rec.owner .. "/" .. rec.repo) or "<owner>/<repo>"
          say(("land: no verdict: %s; not waiting, %s does not move"):format(rec.error, upstream))
          say(
            ("land: the check branch %s stays; read its run with `gh run list -R %s --branch %s`, or set $%s (read-only) and land again"):format(
              check,
              slug,
              check,
              require("testing.ci.remote").TOKEN_ENV
            )
          )
          return M.EXIT_INFRA
        end
        if state ~= last[i] then
          say(
            ("land: %s on %s: %s%s"):format(
              short,
              where_of(wf),
              state,
              rec.note and ("  (" .. rec.note .. ")") or ""
            )
          )
          last[i] = state
        end
        if state == "no_runner" then
          idle_wf = idle_wf or i
        elseif RED[state] then
          red_wf = i
          break
        elseif not GREEN[state] then
          settled = false
        end
        if not GREEN[state] then
          all_green = false
          others_green = others_green and i == 1
        end
        -- `no_run` only while no run of this push exists: a queued or running one (also an earlier one of the same
        -- commit) is waited for until the deadline
        if state == "no_run" and d.now() - pushed_at >= M.NO_RUN_S then
          local old = rec.earlier
          if old then
            say(
              ("land: GitHub started no run of %s for %s on %s within %d s; the only run of the commit is an older one (%s%s): rerun it (gh run rerun %s) or land again"):format(
                wf and ("the workflow " .. wf) or "the CI workflow",
                short,
                check,
                M.NO_RUN_S,
                tostring(old.conclusion or old.status),
                old.url and (", " .. old.url) or "",
                tostring(old.id)
              )
            )
          else
            say(
              ("land: no run of %s for %s after %d s: does the pushed workflow run on ci/**?"):format(
                wf and ("the workflow " .. wf) or "the CI workflow",
                short,
                M.NO_RUN_S
              )
            )
          end
          drop_check()
          return M.EXIT_INFRA
        end
      end
      -- macOS never got a runner and nothing else is missing: the job is started once more, and a second vain attempt
      -- does not hold the land (only with `mac_later`; a macOS job that ran and is red is red above)
      if mac_allowed and not red_wf and idle_wf == 1 and settled and M.mac_only(recs[1]) then
        local mrun = type(recs[1].run) == "table" and recs[1].run or {}
        local attempt = tonumber(mrun.attempt) or 1
        local hist, herr = M.mac_history(d, recs[1], d.now())
        if not hist then
          say(("land: %s: no verdict as without --mac-later"):format(herr))
          mac_allowed = false
        elseif hist.red then
          say(
            "land: the macOS job ran and was red in an earlier attempt: that is no missing runner, no verdict as without --mac-later"
          )
          mac_allowed = false
        elseif hist.idle then
          say(
            ("land: the job %s got no runner either, nothing checked it: no verdict as without --mac-later"):format(
              hist.idle
            )
          )
          mac_allowed = false
        elseif hist.vain >= 2 or hist.waited >= mac_wait * 60 then
          mac_open = { run = mrun, attempt = attempt, vain = hist.vain, waited = hist.waited }
          idle_wf = nil
          all_green = true
        else
          if not rerun_done then
            local rc, rerr = d.rerun(recs[1].owner, recs[1].repo, mrun.id)
            if rc == 0 then
              rerun_done = true
              say(
                ("land: macOS got no runner for %s (run %s): its job is started once more, the wait goes on"):format(
                  short,
                  tostring(mrun.id)
                )
              )
            else
              say(
                ("land: the macOS job could not be started again (%s): no verdict as without --mac-later"):format(
                  vim.trim(rerr or "")
                )
              )
              mac_allowed = false
            end
          end
          if mac_allowed then
            settled = false
          end
        end
      end
      -- everything else is green and the macOS job still waits for a runner: after `mac_wait` minutes the land goes on
      -- without it (decided 2026-12-24). The jobs are read anew right before that: one that has its runner is waited for
      if
        mac_allowed
        and not red_wf
        and others_green
        and M.mac_waits(recs[1])
        and d.now() >= mac_ask_at
      then
        local now = d.now()
        local mrun = recs[1].run
        local hist, herr = M.mac_history(d, recs[1], now)
        local note
        if not hist then
          note = ("land: %s: macOS is waited for"):format(herr)
          mac_ask_at = now + 300
        elseif hist.red then
          note =
            "land: the macOS job ran and was red in an earlier attempt: it is waited for, as without --mac-later"
          mac_allowed = false
        elseif hist.busy then
          mac_ask_at = now
        elseif hist.waited >= mac_wait * 60 then
          mac_open = {
            run = mrun,
            attempt = tonumber(mrun.attempt) or 1,
            vain = hist.vain,
            waited = hist.waited,
          }
          all_green = true
        else
          mac_ask_at = now + mac_wait * 60 - hist.waited
          note = ("land: only macOS is missing, it waits for a runner (%d min so far); without one the land goes on after %d min"):format(
            math.floor(hist.waited / 60),
            mac_wait
          )
        end
        if note and note ~= mac_said then
          say(note)
          mac_said = note
        end
      end
      if not red_wf and idle_wf and settled then
        red_wf = idle_wf
      end
      if red_wf or all_green then
        break
      end
      if d.now() >= deadline then
        local states = {}
        local going = false
        for i, wf in ipairs(workflows) do
          local run = type(recs[i].run) == "table" and recs[i].run or {}
          going = going or (run.status ~= nil and run.status ~= "completed")
          states[i] = wf and (wf .. " " .. tostring(last[i])) or tostring(last[i])
        end
        say(
          ("land: no verdict within %d min (last: %s); %s does not move"):format(
            args.timeout,
            table.concat(states, ", "),
            upstream
          )
        )
        if idle_wf then
          -- a job got no runner: the check branch stays for its rerun and a second land, as below
          say(("land: a job got no runner; the check branch %s stays"):format(check))
        elseif going then
          say(
            ("land: its run still goes, the check branch %s stays: land %s again and it waits for that run, no new one"):format(
              check,
              short
            )
          )
        else
          drop_check()
        end
        return M.EXIT_INFRA
      end
      d.sleep(M.POLL_S)
    end
  end

  local rec = recs[1]
  local url = type(rec.run) == "table" and rec.run.url or nil
  if red_wf and recs[red_wf].overall == "no_runner" then
    -- Nothing failed: a job got no runner and GitHub cancelled it (decided 2026-12-07: no verdict, not red). The check
    -- branch stays, so a rerun of that run and a second land, which waits for the rerun of the same commit, can
    -- still give the verdict; a red end once deleted it and the suggested rerun ran with no land waiting for it.
    local wf = workflows[red_wf]
    rec = recs[red_wf]
    local run = type(rec.run) == "table" and rec.run or {}
    local idle = {}
    for _, sys in ipairs(vim.tbl_keys(type(rec.os) == "table" and rec.os or {})) do
      if rec.os[sys].state == "no_runner" then
        idle[#idle + 1] = sys
      end
    end
    table.sort(idle)
    say(
      ("land: no verdict for %s%s: no runner for %s, nothing failed; %s does not move, the check branch %s stays"):format(
        short,
        wf and (" in the workflow " .. wf) or "",
        #idle > 0 and table.concat(idle, ", ") or "a job",
        upstream,
        check
      )
    )
    if run.url then
      say("  run: " .. run.url)
    end
    say(
      ("land: rerun it (gh run rerun %s --failed), then land again: it waits for that run while it goes and lands once it is green (without the rerun it starts a new run)"):format(
        tostring(run.id or "<run id>")
      )
    )
    return M.EXIT_INFRA
  end
  if red_wf then
    local wf = workflows[red_wf]
    rec = recs[red_wf]
    local red_url = type(rec.run) == "table" and rec.run.url or nil
    say(
      ("land: %s is red %s; %s does not move"):format(
        short,
        wf and ("in the workflow " .. wf) or "on the hosted CI",
        upstream
      )
    )
    for _, line in ipairs(cells(rec)) do
      say(line)
    end
    if red_url then
      say("  run: " .. red_url)
    end
    -- the verdict once more as the last line: a red system ends the wait while others still run, and a reader of
    -- the tail (`windows running`, `run: ...`) took that for land giving up (m1-review, 2026-11-13)
    local red = {}
    for _, sys in ipairs(vim.tbl_keys(type(rec.os) == "table" and rec.os or {})) do
      if RED[rec.os[sys].state] then
        red[#red + 1] = ("%s %s"):format(sys, rec.os[sys].state)
      end
    end
    table.sort(red)
    say(
      ("land: red (%s%s); %s does not move, nothing landed"):format(
        wf and (wf .. ": ") or "",
        #red > 0 and table.concat(red, ", ") or tostring(rec.overall),
        upstream
      )
    )
    drop_check()
    return M.EXIT_RED
  end

  local unchecked = false
  pos, base = where()
  if not pos then
    say("land: green, but " .. tostring(base))
    drop_check()
    return M.EXIT_INFRA
  elseif pos == "moved" then
    drop_check()
    if args.no_rebase then
      say(
        ("land: %s is green, but %s moved meanwhile (%s) (--no-rebase): rebase and land again"):format(
          short,
          upstream,
          tostring(base):sub(1, 7)
        )
      )
      return M.EXIT_RED
    end
    return M.EXIT_RED, { sha = sha, base = tostring(base) }
  elseif pos == "ancestor" then
    -- a workflow without a run that is `skipped`: GitHub skipped the push by the marker in the commit text, so nothing
    -- was checked. That may land only when the commit changes documentation and nothing else (`commit.is_doc`, as
    -- `ci commit` reads DOCS-ONLY); a code change with the marker (often a quoted one) stops here
    for _, r in ipairs(recs) do
      if r.overall == "skipped" and type(r.run) ~= "table" then
        unchecked = true
      end
    end
    if unchecked then
      local dcode, dout, derr = git("diff", "--name-only", "--no-renames", "-z", base, sha)
      local only_docs = dcode == 0
      local commit_mod = require("testing.ci.commit")
      local as_code = dcode == 0 and commit_mod.docs_as_code(root, sha) or {}
      local n = 0
      for _, f in ipairs(vim.split(dout or "", "\0", { trimempty = true })) do
        n = n + 1
        only_docs = only_docs and commit_mod.is_doc(f, as_code)
      end
      if dcode ~= 0 then
        say(
          ("land: %s was skipped by the CI and its files cannot be read: %s"):format(
            short,
            vim.trim(derr or "")
          )
        )
        drop_check()
        return M.EXIT_INFRA
      end
      if not only_docs or n == 0 then
        local what = n == 0 and "and the commit changes no file: nothing to land"
          or "but code changed"
        say(
          ("land: %s: skipped by marker in the commit text, %s: %s stays; reword the commit and land again"):format(
            short,
            what,
            upstream
          )
        )
        drop_check()
        return M.EXIT_RED
      end
    end
    -- macOS open: the entry is written BEFORE the branch moves; without it nothing lands (a landed commit with an open
    -- macOS that nobody knows of is the one thing this must not give)
    if mac_open then
      local mrun = mac_open.run
      mac_entry = {
        repo = vim.fs.basename(root),
        slug = ("%s/%s"):format(tostring(recs[1].owner), tostring(recs[1].repo)),
        sha = sha,
        branch = args.branch,
        remote = args.remote,
        root = root,
        run_id = mrun.id,
        run_url = mrun.url,
        attempt = mac_open.attempt,
        since = os.time(),
      }
      local rok, rerr = d.mac.record(state_dir, mac_entry)
      if not rok then
        say(
          ("land: %s is green except macOS, but the open macOS check cannot be written down (%s): not landed, the check branch stays"):format(
            short,
            tostring(rerr)
          )
        )
        return M.EXIT_INFRA
      end
    end
    -- no force: a branch that moved between the fetch and this push refuses it. The pre-push hook refuses a direct
    -- push of main in a land repository; this is the push after green, said so (`testing.ci.hook.guard`)
    code, _, err = push(
      { ref = "refs/heads/" .. args.branch, sha = sha, main = true },
      "--quiet",
      args.remote,
      sha .. ":refs/heads/" .. args.branch
    )
    if code ~= 0 and arrived(args.branch) then
      say(
        ("land: the push to %s reported %s, but %s is there"):format(
          args.branch,
          reason(code, err),
          short
        )
      )
    elseif code ~= 0 then
      if mac_entry then
        d.mac.remove(state_dir, mac_entry)
      end
      -- main moved between the last look and the push (GitHub: "cannot lock ref ... is at X but expected Y", git:
      -- "fetch first" / non-fast-forward): the same case as a main that moved while the run went, the next round
      local now, moved_to = where()
      if now == "moved" then
        say(
          ("land: %s is green, but the push to %s was refused, %s moved meanwhile (%s): %s"):format(
            short,
            args.branch,
            upstream,
            tostring(moved_to):sub(1, 7),
            reason(code, err)
          )
        )
        drop_check()
        if args.no_rebase then
          return M.EXIT_RED
        end
        return M.EXIT_RED, { sha = sha, base = tostring(moved_to) }
      end
      say(
        ("land: %s is green, but the push to %s failed: %s"):format(
          short,
          args.branch,
          reason(code, err)
        )
      )
      drop_check()
      return M.EXIT_RED
    end
  end
  if unchecked then
    say(
      ("land: %s landed on %s WITHOUT a hosted run (docs only, skipped by marker)"):format(
        short,
        args.branch
      )
    )
  elseif mac_open then
    local mrun = mac_open.run
    say(
      ("land: %s landed on %s, macOS OPEN: Linux and Windows are green, the macOS job got no runner %s (run %s%s)"):format(
        short,
        args.branch,
        mac_open.waited > 0 and ("in %d min"):format(math.floor(mac_open.waited / 60))
          or ("in %d attempts"):format(mac_open.vain),
        tostring(mrun.id),
        mrun.url and (", " .. mrun.url) or ""
      )
    )
    say(
      "land: the push of the commit to the branch runs the legs again, so macOS is made up there; `ci-verified` moves only when it is green too; `testing ci land --open-mac` lists what is open; a tag or release needs macOS green"
    )
    if check and mac_entry then
      M.cancel_check_run(d, say, {
        root = root,
        state_dir = state_dir,
        sha = sha,
        check = check,
        branch = args.branch,
        workflow = workflows[1] or nil,
        token = token,
        entry = mac_entry,
      })
    end
  else
    say(
      ("land: %s landed on %s (green on the hosted CI%s)"):format(
        short,
        args.branch,
        url and (": " .. url) or ""
      )
    )
  end
  drop_check()
  return M.EXIT_OK
end

---Land one commit. A green run whose `<branch>` moved meanwhile (another session landed while the hosted CI ran) does
---not end the land: the green tip is rebased onto the moved `<branch>` (as before the push: a worktree of its own,
---signed, a conflict stops it) and the new state gets a hosted run of its own, at most `M.ROUNDS` rounds in all. The
---rebased state never lands on the verdict of the state before it (`CI-11`: a rebase changes the tree).
---@param args Testing.Ci.Land.Args
---@param say fun(s: string)
---@param state_dir string
---@return integer code
local function run_rounds(args, say, state_dir)
  local round = 1
  while true do
    local code, again = land_once(args, say, state_dir)
    if not again then
      return code
    end
    local upstream = args.remote .. "/" .. args.branch
    if round >= M.ROUNDS then
      say(
        ("land: %s is green, but %s moved meanwhile (%s) again, after %d rounds: %s does not hold still, nothing landed; land again when it does"):format(
          again.sha:sub(1, 7),
          upstream,
          again.base:sub(1, 7),
          round,
          upstream
        )
      )
      return code
    end
    round = round + 1
    say(
      ("land: %s is green, but %s moved meanwhile (%s): round %d of %d, it is rebased onto it and checked anew"):format(
        again.sha:sub(1, 7),
        upstream,
        again.base:sub(1, 7),
        round,
        M.ROUNDS
      )
    )
    -- the next round lands the green tip; the local verdicts of the commits as given held it in the first round
    -- already, its rebased commits were never checked here
    args = vim.tbl_extend("force", args, { rev = again.sha, ignore_local = true })
  end
end

---Land one commit in its turn: the lands of one repository and branch on this machine go one after the other
---(`testing.ci.land_queue`), the slot is kept through all rounds and given back on every way out.
---@param args Testing.Ci.Land.Args
---@param say fun(s: string)
---@param state_dir string
---@return integer code
function M.run(args, say, state_dir)
  local d = M.deps
  local root = testing_paths.root(args.root):gsub("/$", "")
  local lq = require("testing.ci.land_queue")
  local turn = {}
  if args.queue and not args.queue.off and not args.no_queue then
    local c, out = d.git(root, { "rev-parse", "--verify", "--quiet", args.rev .. "^{commit}" })
    local sha = vim.trim(out or "")
    if c == 0 and sha ~= "" then
      local asked = d.now()
      turn = lq.take(args, say, {
        root = root,
        sha = sha,
        git = d.git,
        now = d.now,
        -- green and completed already, and main still an ancestor (no rebase): it lands without a run
        green = function()
          local upstream = args.remote .. "/" .. args.branch
          if d.git(root, { "merge-base", "--is-ancestor", upstream, sha }) ~= 0 then
            return false
          end
          local rec = d.remote(root, sha, state_dir, nil, nil)
          return done_green(rec)
        end,
      })
      args.queue_wait_s = d.now() - asked
      if turn.code then
        return turn.code
      end
      -- the commit that was queued is the one that lands: `HEAD` of the worktree may move during a wait of hours
      args = vim.tbl_extend("force", args, { rev = sha })
    end
  end
  local ok, code = pcall(run_rounds, args, say, state_dir)
  lq.release(turn)
  if not ok then
    error(code, 0)
  end
  return code
end

---The two figures of a land's metrics line: the work (without the wait for its turn) and the wait (nil: none).
---@param total number Seconds from the start of the command to its end.
---@param waited? number Seconds spent waiting for the lands before it.
---@return number duration_s
---@return number|nil wait_s
function M.metric_times(total, waited)
  waited = math.max(0, math.min(waited or 0, total))
  return total - waited, waited > 0 and waited or nil
end

---`testing ci land --open-mac`: the commits landed with macOS open, asked again, one line each:
--- `closed` (green on every system, or a descendant on the branch is: the run of the older commit is overtaken by
--- `concurrency` and its macOS job never runs, so the descendant's run is the one that counts, and the line names it),
--- `RED` (the macOS job ran and failed: no missing runner, a failure to fix), `restarted` (`--rerun`: the run's
--- macOS job still had no runner) or `OPEN`. Exit 0 when nothing is open or red, 1 otherwise (a script can wait on it).
---@param args Testing.Ci.Land.Args
---@param say fun(s: string)
---@param state_dir string
---@return integer code
function M.open_mac(args, say, state_dir)
  local d = M.deps
  local entries = d.mac.read(state_dir)
  if #entries == 0 then
    say("land: no commit is open on macOS")
    return M.EXIT_OK
  end
  local bad = 0
  local token
  ---@param rec table
  local function green(rec)
    local mac = type(rec.os) == "table" and rec.os.macos or nil
    return rec.overall == "success" and mac ~= nil and mac.state == "success"
  end
  for _, e in ipairs(entries) do
    local root = e.root or args.root
    local rec
    rec, token = d.remote(root, e.sha, state_dir, nil, token)
    local mac = type(rec.os) == "table" and rec.os.macos or nil
    local short = tostring(e.sha):sub(1, 7)
    -- `slug` is owner/repo; `repo` is the folder the land ran in, a linked worktree's name there
    local label = ("%s (%s, landed on %s)"):format(
      short,
      tostring(e.slug or e.repo),
      tostring(e.branch)
    )
    local closed_by
    if green(rec) then
      closed_by = "green on every system"
    else
      -- a descendant on the branch that is green everywhere covers it (newest first, a bounded number of looks)
      local upstream = ("%s/%s"):format(e.remote or args.remote, e.branch or args.branch)
      d.git(root, { "fetch", "--quiet", e.remote or args.remote, e.branch or args.branch })
      local c, out = d.git(root, { "rev-list", "--ancestry-path", upstream, "^" .. e.sha })
      if c == 0 then
        local looked = 0
        for desc in vim.gsplit(out or "", "\n", { plain = true, trimempty = true }) do
          looked = looked + 1
          if looked > 20 then
            break
          end
          local drec
          drec, token = d.remote(root, desc, state_dir, nil, token)
          if green(drec) then
            closed_by = ("its descendant %s is green on every system (the run of %s was overtaken)"):format(
              desc:sub(1, 7),
              short
            )
            break
          end
        end
      end
    end
    if closed_by then
      d.mac.remove(state_dir, e)
      say(("land: %s: closed, %s"):format(label, closed_by))
    elseif mac and mac.state == "cancelled" then
      -- cancelled with steps (overtaken by `concurrency`, stopped by hand): no finding, still open
      bad = bad + 1
      local started = ""
      if args.rerun and type(rec.run) == "table" then
        local rc = d.rerun(rec.owner, rec.repo, rec.run.id)
        started = rc == 0 and (", run %s restarted"):format(tostring(rec.run.id))
          or ", the restart failed"
      end
      say(
        ("land: %s: macOS was cancelled (not a finding, still open%s%s)"):format(
          label,
          mac.url and (", " .. mac.url) or "",
          started
        )
      )
    elseif mac and mac.state == "success" then
      -- macOS is made up, the run as a whole is not green (still going, or another system): open
      bad = bad + 1
      say(
        ("land: %s: macOS is OPEN: the macOS job is green, the run is not (%s%s)"):format(
          label,
          tostring(rec.overall),
          mac.url and (", " .. mac.url) or ""
        )
      )
    elseif
      mac
      and mac.state ~= "no_runner"
      and mac.state ~= "queued"
      and mac.state ~= "running"
    then
      bad = bad + 1
      say(
        ("land: %s: macOS is RED (%s%s): the job ran, that is a failure to fix, not a missing runner"):format(
          label,
          tostring(mac.state),
          mac.url and (", " .. mac.url) or ""
        )
      )
    elseif args.rerun and mac and mac.state == "no_runner" and type(rec.run) == "table" then
      bad = bad + 1
      local rc, rerr = d.rerun(rec.owner, rec.repo, rec.run.id)
      if rc == 0 then
        say(
          ("land: %s: macOS still has no runner: run %s restarted"):format(
            label,
            tostring(rec.run.id)
          )
        )
      else
        say(
          ("land: %s: macOS still has no runner, the restart of run %s failed: %s"):format(
            label,
            tostring(rec.run.id),
            vim.trim(rerr or "")
          )
        )
      end
    else
      bad = bad + 1
      say(
        ("land: %s: macOS is OPEN: now %s%s%s"):format(
          label,
          tostring(mac and mac.state or rec.overall),
          mac and mac.url and (", " .. mac.url) or "",
          e.run_id and (" (landed with run %s)"):format(tostring(e.run_id)) or ""
        )
      )
    end
  end
  return bad > 0 and M.EXIT_RED or M.EXIT_OK
end

---`testing ci land ...`
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string), state_dir?: string }
---@return integer
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci land: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  local state_dir = args.state_dir and testing_paths.root(args.state_dir)
    or sv.state_dir
    or vim.fn.stdpath("state")
  if args.open_mac then
    return M.open_mac(args, sv.out, state_dir --[[@as string]])
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  local c, out = M.deps.git(root, { "rev-parse", "--verify", "--quiet", args.rev .. "^{commit}" })
  local started = M.deps.now()
  args.queue = (sv --[[@as table]]).queue
  local code = M.run(args, sv.out, state_dir --[[@as string]])
  local duration, wait = M.metric_times(M.deps.now() - started, args.queue_wait_s)
  -- one line of `testing stats`: how long until landed (only when the entry armed the metrics)
  require("testing.metrics").record((sv --[[@as table]]).metrics, {
    kind = "land",
    repo = require("testing.metrics").repo_name(root),
    sha = c == 0 and vim.trim(out) or nil,
    -- the wait for the turn is a figure of its own: how long a land takes is not how long the lands before it took
    duration_s = duration,
    wait_s = wait,
    verdict = code == M.EXIT_OK and "landed"
      or code == M.EXIT_RED and "red"
      or code == M.EXIT_USAGE and "error"
      or "infra",
  })
  return code
end

return M
