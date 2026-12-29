---@module 'testing.ci.remote'
-- @cache-env TESTING_GITHUB_TOKEN NVIM_MACHINE_ROLE
---@brief `testing ci remote`: the latest GitHub Actions run of the CI workflow per repository, per system.
---@description
--- ```
--- testing ci remote [<root>...] [--repos-root=<dir>] [--json] [--workflow=<name>] [--state-dir=<dir>] [--wait[=<dauer>]]
--- ```
---
--- Per repository: `owner/repo` from `git remote get-url origin` (https and ssh; any other host is `no_github`), the
--- commit from `git log -1 origin/<branch>` (no fetch: the last fetched state is what is asked about). The runs of THAT
--- commit (`actions/runs?head_sha=`), not of the branch: a fast-forward push of a commit that already ran elsewhere
--- does not always get a second run, and "the newest run of main" is then an older commit's verdict. Of those runs only
--- the workflow with the configured name counts (`ci_remote.workflow`, default "CI"): a path-filtered sibling workflow
--- can be created after the CI run for the same push. Then the jobs of the newest such run, sorted into the cells
--- ubuntu, windows, macos (by the job's name, else its labels) and other (lint, publish, ...); a job whose name
--- contains a `ci_remote.non_gating` text (default "nightly") is listed but never decides.
---
--- States, worst first (the overall state of a repository is the worst of its cells): failure, rejected (a run that
--- failed with zero jobs: GitHub refused the workflow file), cancelled, no_runner (a job cancelled without a runner
--- and without a step: no test ran, a re-run is the first thing to try), unknown (no token, git, network or API error,
--- an unexpected answer, only non-gating jobs: never green), waiting_runner (a queued job on a self-hosted runner for
--- longer than `WAITING_RUNNER_S`), queued, running, success, skipped (every job skipped, or a head commit with
--- `[skip ci]` and no run), no_run (no run of the workflow for the commit), no_github.
---
--- The token: `$TESTING_GITHUB_TOKEN` (a fine-grained read-only token: Actions and Metadata read), else `gh auth
--- token`; never `GITHUB_TOKEN` (`lib.nvim.net.github.token`). On the workstation only
--- `$TESTING_GITHUB_TOKEN` (no `gh auth token`: the account's broad login). It goes to curl through its config on stdin and appears
--- in no output, no document, no cache file and no error text.
---
--- GitHub leaves a run that waits for a runner (none of its labels online: a stopped self-hosted runner) out of the
--- filtered lists (`head_sha=`, `status=`), though the plain list has it. When the filtered list has no run of the
--- workflow, the latest `ALL_PER_PAGE` runs are asked for without a filter and searched by the commit: a run found
--- there is judged like any other (a queued self-hosted job waiting long enough is `waiting_runner`), `no_run` only
--- when that list has none either. A head commit that skips the CI (see `has_skip_marker`) and has no filtered run stays `skipped` without that request.
---
--- Requests are conditional: per checkout the ETag and the last answer live in
--- `<state>/testing/ci-remote/<owner>_<repo>_<dir hash>.json`; a `304` reuses the stored answer (it does not count
--- against the rate limit), and the jobs of a completed run whose `updated_at` did not change are not asked for again.
---
--- `--wait[=<duration>]` (default `WAIT_DEFAULT_S`): asks again every `WAIT_POLL_S` seconds (conditional requests, a
--- `304` is free) until no run of the head commits is still going (status other than `completed`; a commit without a run
--- counts as going for `WAIT_NO_RUN_S` after the start, the run of a fresh push may not be there yet), then prints the
--- table and exits as without `--wait`. Past the limit: the table, `not finished after ...` on stderr, exit 1.
---
--- Exit codes: 0 every repository was fetched and none is red, 1 a repository is failure, rejected, cancelled or no_runner, 2 a
--- usage error, 3 a repository could not be fetched (unknown) and none is red: no token, no network; also when
--- lib.nvim has no `net.github`.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_RED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

M.SCHEMA = "testing-ci-remote/1"

---The environment variable of the dedicated read-only token.
M.TOKEN_ENV = "TESTING_GITHUB_TOKEN"

---A queued job on a self-hosted runner older than this (seconds) is `waiting_runner`: the runner is off.
M.WAITING_RUNNER_S = 120

---Repositories asked about at the same time (each is at most two requests one after the other).
M.PARALLEL = 8

---How long the whole fetch may take before the repositories still open are `unknown`.
M.DEADLINE_MS = 120000

---The cells of the table, in order.
M.OS = { "ubuntu", "windows", "macos" }

---Worst first: the overall state is the first of these that a cell has.
M.ORDER = {
  "failure",
  "rejected",
  "cancelled",
  "no_runner",
  "unknown",
  "waiting_runner",
  "queued",
  "running",
  "success",
  "skipped",
  "no_run",
  "no_github",
}

local RANK = {}
for i, s in ipairs(M.ORDER) do
  RANK[s] = i
end

---What makes the exit code 1.
local RED = { failure = true, rejected = true, cancelled = true, no_runner = true }

---`--wait` without a value: how long to wait at most (seconds).
M.WAIT_DEFAULT_S = 3600

---`--wait`: the pause between two rounds of requests (seconds).
M.WAIT_POLL_S = 30

---`--wait`: how long a head commit without a run counts as "its run is not there yet" (seconds after the start).
M.WAIT_NO_RUN_S = 180

M.USAGE = table.concat({
  "usage: testing ci remote [<root>...] [--repos-root=<dir>] [--json] [--workflow=<name>] [--state-dir=<dir>] [--history[=N]]",
  "                         [--sha=<commit>]",
  "                         [--wait[=<duration>]]",
  "  <root>              a repository (default: the current directory)",
  "  --repos-root=<dir>  every directory directly below <dir> with a GitHub origin and .github/workflows",
  '                      (names containing "vault" are left out; repeatable)',
  "  --json              print the document testing-ci-remote/1 instead of the table",
  '  --workflow=<name>   the workflow of every repository (default: ci_remote.workflow, "CI")',
  "  --state-dir=<dir>   where the ETag cache lives (default: stdpath('state'))",
  "  --history[=N]       the last N push runs (default 30, at most 100) per repository and system instead of the head",
  "                      commit only, and how often macOS (or another system) was red ALONE (docs/CI.md)",
  "  --sha=<commit>      the run of this commit (7 to 40 hex digits, known in the checkout; one repository) instead of",
  "                      the head of origin/<branch>; an unknown commit is exit 2",
  "  --wait[=<duration>] ask again every 30s until no run of the head commits is still going, then the table",
  "                      (default 60m; 90s, 10m, 1h); past the limit: exit 1, not finished",
  "  token: $" .. M.TOKEN_ENV .. " (read-only), else `gh auth token`; never GITHUB_TOKEN",
  "  exit: 0 nothing red, 1 failure/rejected/cancelled/no_runner, 2 usage, 3 a repository could not be fetched",
}, "\n")

---Replaced by a spec: the processes and the network this module uses.
M.deps = {
  ---Start `git -C <dir> <args>`; the handle's `wait()` gives `{ code, stdout, stderr }`.
  ---@param dir string
  ---@param args string[]
  ---@return { wait: fun(self): { code: integer, stdout?: string, stderr?: string } }
  git = function(dir, args)
    local argv = vim.list_extend({ "git", "-C", dir }, args)
    local ok, proc = pcall(require("testing.start"), argv, { text = true })
    if not ok then
      return {
        wait = function()
          return { code = -1, stdout = "", stderr = tostring(proc) }
        end,
      }
    end
    return {
      wait = function()
        ---@cast proc vim.SystemObj
        return proc:wait(30000)
      end,
    }
  end,
  ---@param timeout_ms? integer How long `gh auth token` may take (nil: the limit of lib.nvim).
  ---@return string|nil token
  ---@return string source_or_reason
  token = function(timeout_ms)
    -- the workstation: only the dedicated read-only token; `gh auth token` is the broad login of the account
    if require("testing.machine").is_workstation() then
      local value = vim.trim(vim.uv.os_getenv(M.TOKEN_ENV) or "")
      if value == "" then
        return nil,
          ("$%s is not set (the workstation takes only the read-only token, not `gh auth token`)"):format(
            M.TOKEN_ENV
          )
      end
      return value, "env:" .. M.TOKEN_ENV
    end
    return require("lib.nvim.net.github").token({ env_var = M.TOKEN_ENV, timeout_ms = timeout_ms })
  end,
  ---@type Lib.Net.Github.Transport|nil nil: real curl.
  transport = nil,
  ---@return integer seconds since the epoch
  now = function()
    return os.time()
  end,
  ---`--wait`: pause between two rounds; the event loop keeps running.
  ---@param seconds number
  sleep = function(seconds)
    vim.wait(math.floor(seconds * 1000), function()
      return false
    end, 200)
  end,
}

---@class Testing.Ci.Remote.Args
---@field roots string[]
---@field repos_roots string[]
---@field json boolean
---@field history? integer
---@field wait? number seconds
---@field workflow? string
---@field sha? string
---@field state_dir? string
---@field help boolean

local VALUED = { ["repos-root"] = true, workflow = true, ["state-dir"] = true, sha = true }

---@param argv string[] The arguments after `remote`.
---@return Testing.Ci.Remote.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Remote.Args
  local args = { roots = {}, repos_roots = {}, json = false, help = false }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    key = key or a:match("^%-%-([%w%-]+)$")
    if a == "-h" or key == "help" then
      args.help = true
    elseif key == "json" and value == nil then
      args.json = true
    elseif key == "wait" then
      ---@type number|nil, string|nil
      local seconds, why = M.WAIT_DEFAULT_S, nil
      if value ~= nil then
        seconds, why = require("testing.run.fast").parse_duration(value)
      end
      if not seconds then
        return nil, ("--wait takes a duration like 90s, 10m or 1h (%s)"):format(tostring(why))
      end
      args.wait = seconds
    elseif key == "history" then
      local n = value == nil and require("testing.ci.remote_history").DEFAULT or tonumber(value)
      local max = require("testing.ci.remote_history").MAX
      if not n or n ~= math.floor(n) or n < 1 or n > max then
        return nil,
          ("--history takes a whole number from 1 to %d (got %s)"):format(max, tostring(value))
      end
      args.history = n
    elseif key and VALUED[key] then
      if value == nil then
        i = i + 1
        value = argv[i]
        if value ~= nil and value:sub(1, 1) == "-" then
          return nil, ("--%s needs a value (got the option %s)"):format(key, value)
        end
      end
      if value == nil or value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      if key == "repos-root" then
        args.repos_roots[#args.repos_roots + 1] = value
      elseif key == "state-dir" then
        args.state_dir = value
      elseif key == "sha" then
        if not value:match("^%x+$") or #value < 7 or #value > 40 then
          return nil,
            ("--sha takes 7 to 40 hex digits (got %s)"):format((value:sub(1, 60):gsub("%c", " ")))
        end
        args.sha = value:lower()
      else
        args.workflow = value
      end
    elseif a:sub(1, 1) == "-" then
      return nil, ("unknown argument %s"):format(a)
    else
      args.roots[#args.roots + 1] = a
    end
    i = i + 1
  end
  return args
end

---Text from GitHub or git, fit for a terminal and a document: no control characters, bounded.
---@param s any
---@param max? integer
---@return string|nil
local function text(s, max)
  if type(s) ~= "string" then
    return nil
  end
  s = s:gsub("%c", " ")
  max = max or 300
  return #s > max and s:sub(1, max) or s
end

---`owner`, `repo` of a GitHub remote URL (https, ssh, scp-like); nil for any other host.
---@param url string
---@return string|nil owner
---@return string|nil repo
function M.parse_origin(url)
  url = vim.trim(url or "")
  local host, path = url:match("^%a[%w+.-]*://([^/]+)/(.+)$")
  if not host then
    -- scp-like `git@github.com:owner/repo.git` (a drive letter `E:/x` has a one-letter host, never github.com)
    host, path = url:match("^([^/:]+):(.+)$")
  end
  if not host then
    return nil
  end
  host = host:gsub("^.*@", ""):gsub(":%d*$", ""):lower()
  if host ~= "github.com" and host ~= "www.github.com" then
    return nil
  end
  path = path:gsub("^/+", ""):gsub("/+$", ""):gsub("%.git$", "")
  local owner, repo = path:match("^([%w%-_.]+)/([%w%-_.]+)$")
  if not owner or repo == "." or repo == ".." then
    return nil
  end
  return owner, repo
end

---Seconds since the epoch of a GitHub timestamp `2026-10-31T12:00:00Z` (UTC, without the local zone).
---@param ts any
---@return integer|nil
function M.epoch(ts)
  if type(ts) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = ts:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not y then
    return nil
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  -- days from the civil date (Howard Hinnant's algorithm): no os.time, which reads the local zone
  y = mo <= 2 and y - 1 or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end

---A run as far as this module needs it; nil for anything that is not one (the answer and the cache are untrusted).
---@param raw any
---@return table|nil
local function trim_run(raw)
  if type(raw) ~= "table" or type(raw.id) ~= "number" then
    return nil
  end
  return {
    id = raw.id,
    name = text(raw.name, 200),
    status = text(raw.status, 40),
    conclusion = text(raw.conclusion, 40),
    created_at = text(raw.created_at, 40),
    updated_at = text(raw.updated_at, 40),
    html_url = text(raw.html_url, 500),
    head_sha = text(raw.head_sha, 64),
    head_branch = text(raw.head_branch, 200),
    event = text(raw.event, 40),
    run_attempt = type(raw.run_attempt) == "number" and raw.run_attempt or nil,
  }
end

---Did a job fail in its setup, before any of its own steps? That is how a job the runner guard refused looks (the
---job-started hook exits non-zero: "Set up runner" fails, every later step is skipped), not a red test.
---@param steps any The `steps` of a job of the GitHub API.
---@return boolean
function M.setup_failed(steps)
  if type(steps) ~= "table" or #steps == 0 then
    return false
  end
  local first = steps[1]
  local failed
  for i, step in ipairs(steps) do
    if type(step) ~= "table" then
      return false
    end
    if step.conclusion == "failure" then
      failed = i
      break
    end
    if step.conclusion ~= "success" and step.conclusion ~= nil then
      return false
    end
  end
  if not failed or type(first) ~= "table" then
    return false
  end
  local name = type(steps[failed].name) == "string" and steps[failed].name or ""
  -- Only "Set up runner": that is where the job-started hook runs (real refusals of tasks-desktop, 2026-11-22). "Set up
  -- job" also fails on an outage or an action that cannot be downloaded: that is no refusal.
  if name ~= "Set up runner" then
    return false
  end
  -- Before it only "Set up job" ran. After it anything may show: a step with `if: failure()` or `always()` runs and
  -- succeeds after the refusal (real run 45036883780: "Traces of failed browser tests"), but no step of the workflow ran
  -- its test.
  for i = 1, failed - 1 do
    if steps[i].name ~= "Set up job" then
      return false
    end
  end
  return true
end

---The words `guard_why` can be: those of the runner guard (`runner_guard.WHY`), `other` (a refusal the guard has no
---word for) and `unknown` (the log could not be read, or names no word: nothing is guessed from its text).
---@param word any
---@return string|nil
local function why_word(word)
  if type(word) ~= "string" then
    return nil
  end
  if word == "other" or word == "unknown" or require("testing.ci.runner_guard").WHY[word] then
    return word
  end
  return nil
end

---The most a job's log is read for the guard's word: a refused job's log is a few kB (its setup, the hook's lines).
M.LOG_MAX_BYTES = 256 * 1024

---Why the runner guard refused a job, from the job's log: the word of the line the hook writes for a reader that is
---a program (`runner_guard.why_line`). Only that line counts, whole, after the timestamp GitHub puts before it;
---`nil` when the log has none, or two that differ (never a guess from the text around it).
---@param log any The text of the job's log.
---@return string|nil word A word of `runner_guard.WHY`, or `other`.
function M.refusal_why(log)
  if type(log) ~= "string" then
    return nil
  end
  local mark = require("testing.ci.runner_guard").WHY_MARK
  local found
  for line in (log:sub(1, M.LOG_MAX_BYTES) .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    -- GitHub's line is `<time> <text>`; the hook's own output has no prefix
    local rest = line:match("^%S+Z (.*)$") or line
    if rest:sub(1, #mark) == mark then
      local word = why_word(rest:sub(#mark + 1))
      if not word or word == "unknown" or (found and found ~= word) then
        return nil
      end
      found = word
    end
  end
  return found
end

---@param raw any
---@return table|nil
local function trim_job(raw)
  if type(raw) ~= "table" or type(raw.id) ~= "number" then
    return nil
  end
  local refused = raw.refused == true
  if type(raw.steps) == "table" then
    refused = M.setup_failed(raw.steps)
  end
  local labels = {}
  if type(raw.labels) == "table" then
    for _, l in ipairs(raw.labels) do
      labels[#labels + 1] = text(l, 100)
    end
  end
  return {
    id = raw.id,
    name = text(raw.name, 200) or "",
    status = text(raw.status, 40),
    conclusion = text(raw.conclusion, 40),
    html_url = text(raw.html_url, 500),
    created_at = text(raw.created_at, 40),
    started_at = text(raw.started_at, 40),
    labels = labels,
    -- Only what GitHub said outright: a job from an old cache file, without these fields, stays what it was. A job
    -- from the cache comes through here again and only has the flag by then.
    no_runner = raw.no_runner == true
      or (
        type(raw.steps) == "table"
        and #raw.steps == 0
        and (type(raw.runner_name) ~= "string" or raw.runner_name == "")
      ),
    -- the job-started hook of the runner guard refused it: its setup failed, nothing after it ran (`M.setup_failed`)
    refused = refused or nil,
  }
end

---@param list any
---@param trim fun(raw: any): table|nil
---@return table[]|nil
local function trim_list(list, trim)
  if type(list) ~= "table" then
    return nil
  end
  local out = {}
  for _, raw in ipairs(list) do
    out[#out + 1] = trim(raw)
  end
  return out
end

---The version of a stored runs list: 2 since runs carry `head_branch` (`testing ci land`, `pick_run`).
M.RUNS_V = 2

---Read the log of a job, for the word of the runner guard in it. Two requests: the API answers with a redirect to
---a signed address of the log (the token goes to the API alone, never there; that address is not kept or printed).
---`cb(nil)` for anything else than the log's text: nothing is said about why.
---@param rec { owner: string, repo: string }
---@param job_id integer
---@param token string
---@param cb fun(log: string|nil)
function M.job_log(rec, job_id, token, cb)
  local github = require("lib.nvim.net.github")
  local send = M.deps.transport or require("lib.nvim.net.curl").fetch_raw
  local called = false
  local function deliver(log)
    if called then
      return
    end
    called = true
    vim.schedule(function()
      cb(log)
    end)
  end
  ---@param resp any
  ---@return string|nil
  local function body_of(resp)
    if type(resp) == "table" and resp.status == 200 and type(resp.body) == "string" then
      return resp.body
    end
    return nil
  end
  local limits = { timeout_ms = 15000, max_bytes = M.LOG_MAX_BYTES }
  local url = ("%s/repos/%s/%s/actions/jobs/%d/logs"):format(
    github.API_BASE,
    rec.owner,
    rec.repo,
    job_id
  )
  local sent = pcall(
    send,
    url,
    vim.tbl_extend("force", {
      headers = {
        Accept = "application/vnd.github+json",
        ["X-GitHub-Api-Version"] = github.API_VERSION,
      },
      bearer_token = token,
    }, limits),
    function(ok, resp)
      if not ok or type(resp) ~= "table" then
        return deliver(nil)
      end
      local to = type(resp.headers) == "table" and resp.headers["location"] or nil
      if resp.status ~= 302 or type(to) ~= "string" or not to:find("^https://[%w%.%-]+[/:?]") then
        return deliver(body_of(resp))
      end
      -- the log itself: no token, no header of the API
      local again = pcall(send, to, vim.deepcopy(limits), function(ok2, resp2)
        deliver(ok2 and body_of(resp2) or nil)
      end)
      if not again then
        deliver(nil)
      end
    end
  )
  if not sent then
    deliver(nil)
  end
end

---The version of a stored jobs list: 1 since jobs carry `refused` (the runner guard refused them, `guard`).
M.JOBS_V = 1
---How many runs keep their stored jobs per checkout: the CI and the further workflows `testing ci land` asks about
---in turn (`land.also`), each with its ETag.
M.JOBS_KEEP = 4

---How many of the latest runs the plain (unfiltered) list is asked for, when the list filtered by commit has no run of
---the workflow: GitHub leaves a run that waits for a runner out of the filtered lists.
M.ALL_PER_PAGE = "30"

---The newest run of `workflow` (by `created_at`, then id) that a push started; nil when there is none. The name is
---compared without case: the repositories spell their CI workflow `CI` and `ci`. A pull-request run of the same
---workflow on the same SHA (a fast-forward PR) is not the verdict of the commit on the branch. After `testing ci land`
---the green check run of the commit (branch `ci/**`) wins over main's run without legs, unless that one went red.
---With `head_branch` only the runs of that branch count (`testing ci land` waits for the run of its check branch: a
---run of the same commit on another branch, cancelled as a duplicate there, is not its verdict).
---@param runs table[]
---@param workflow string
---@param head_branch? string
---@return table|nil
function M.pick_run(runs, workflow, head_branch)
  local best, check
  workflow = workflow:lower()
  for _, r in ipairs(runs) do
    if
      r.name
      and r.name:lower() == workflow
      and r.event == "push"
      and (head_branch == nil or r.head_branch == head_branch)
    then
      local key = (r.created_at or "") .. ("%020d"):format(r.id)
      if not best or key > best.key then
        best = { key = key, run = r }
      end
      if
        type(r.head_branch) == "string"
        and r.head_branch:find("^ci/")
        and (not check or key > check.key)
      then
        check = { key = key, run = r }
      end
    end
  end
  -- `testing ci land`: the legs ran on the check branch ci/**, and the later push of the same commit to main skipped
  -- them (already verified); its run alone would show no system at all. The check branch's run then stands for the
  -- commit when it was green, unless the run on main itself went red (a failed publish of ci-verified must stay
  -- visible); a red check run of an earlier land never hides a later run of main.
  if best and check and best.run ~= check.run and check.run.conclusion == "success" then
    local c = best.run.conclusion
    if c ~= "failure" and c ~= "cancelled" and c ~= "timed_out" and c ~= "startup_failure" then
      return check.run
    end
  end
  return best and best.run
end

---@param job table
---@return boolean
local function self_hosted(job)
  for _, l in ipairs(job.labels or {}) do
    if l:lower() == "self-hosted" then
      return true
    end
  end
  return false
end

---The state of one job.
---@param job table
---@param now integer
---@param fallback_ts? string When the job has no `created_at`: the run's.
---@return string
function M.job_state(job, now, fallback_ts)
  local s, c = job.status, job.conclusion
  if s == "completed" then
    if c == "success" then
      return "success"
    elseif c == "cancelled" then
      return job.no_runner and "no_runner" or "cancelled"
    elseif c == "skipped" or c == "neutral" then
      return "skipped"
    elseif c == "failure" or c == "timed_out" or c == "startup_failure" then
      return "failure"
    end
    return "unknown"
  elseif s == "in_progress" then
    return "running"
  elseif s == "queued" or s == "waiting" or s == "pending" or s == "requested" then
    local since = M.epoch(job.created_at) or M.epoch(fallback_ts)
    if self_hosted(job) and since and now - since >= M.WAITING_RUNNER_S then
      return "waiting_runner"
    end
    return "queued"
  end
  return "unknown"
end

---The cell of a job: an OS named in its name, else, on a self-hosted runner, in its labels (`linux` is ubuntu);
---"other" for none. A hosted job without an OS in its name is a gate (stylua, luacheck, publish) whatever image it
---runs on: its `ubuntu-latest` says nothing about the ubuntu leg.
---@param job table
---@return string
function M.job_os(job)
  local name = job.name:lower()
  for _, sys in ipairs(M.OS) do
    if name:find(sys, 1, true) then
      return sys
    end
  end
  if not self_hosted(job) then
    return "other"
  end
  for _, l in ipairs(job.labels or {}) do
    l = l:lower()
    if l:find("ubuntu", 1, true) or l == "linux" then
      return "ubuntu"
    elseif l:find("windows", 1, true) then
      return "windows"
    elseif l:find("macos", 1, true) then
      return "macos"
    end
  end
  return "other"
end

---@param a string|nil
---@param b string|nil
---@return string|nil the worse of the two
local function worse(a, b)
  if a == nil then
    return b
  elseif b == nil then
    return a
  end
  return RANK[a] <= RANK[b] and a or b
end

---Skip markers GitHub honours in a head commit message.
local SKIP = { "[skip ci]", "[ci skip]", "[no ci]", "[skip actions]", "[actions skip]" }

---@param message string|nil
---@return boolean
local function has_skip_marker(message)
  message = (message or ""):lower()
  for _, m in ipairs(SKIP) do
    if message:find(m, 1, true) then
      return true
    end
  end
  return false
end

---Fill `rec` (the record of one repository) from its run and that run's jobs.
---@param rec table
---@param run table
---@param jobs table[]
---@param non_gating string[] Lowercase texts.
---@param now integer
function M.classify(rec, run, jobs, non_gating, now)
  rec.run = {
    id = run.id,
    url = run.html_url,
    status = run.status,
    conclusion = run.conclusion,
    created_at = run.created_at,
    updated_at = run.updated_at,
    event = run.event,
    branch = run.head_branch,
    attempt = run.run_attempt,
  }
  local notes = {}
  if #jobs == 0 then
    if run.status == "completed" then
      if run.conclusion == "skipped" then
        rec.overall = "skipped"
      elseif run.conclusion == "cancelled" then
        -- cancelled while still queued (`cancel-in-progress`: a newer run took over before a job started)
        rec.overall = "cancelled"
        notes[#notes + 1] = "cancelled before any job (0 jobs)"
      elseif
        run.conclusion == nil
        or run.conclusion == "failure"
        or run.conclusion == "startup_failure"
      then
        -- GitHub created the run, found the workflow file invalid and failed it without starting anything: every
        -- per-job query is empty, which reads like "nothing red" when only red jobs are counted
        rec.overall = "rejected"
        notes[#notes + 1] = "WORKFLOW REJECTED (0 jobs)"
      else
        -- action_required (an approval is pending), or anything else without a job: no verdict, never green
        rec.overall = "unknown"
        notes[#notes + 1] = ("run concluded %s without a job"):format(run.conclusion)
      end
    else
      rec.overall = run.status == "in_progress" and "running" or "queued"
      notes[#notes + 1] = "no jobs yet"
    end
    rec.note = table.concat(notes, "; ")
    return
  end

  table.sort(jobs, function(a, b)
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.id < b.id
  end)
  local cells = {}
  local others_red, ng, without_runner = {}, {}, {}
  local refused_all = true
  for _, job in ipairs(jobs) do
    if not (job.refused and job.conclusion == "failure") then
      refused_all = false
    end
    local state = M.job_state(job, now, run.created_at)
    local lname = job.name:lower()
    local gating = true
    for _, t in ipairs(non_gating) do
      if lname:find(t, 1, true) then
        gating = false
        break
      end
    end
    if not gating then
      ng[#ng + 1] = { name = job.name, state = state, url = job.html_url }
    else
      local sys = M.job_os(job)
      local cell = cells[sys]
      if state == "no_runner" and not vim.tbl_contains(without_runner, sys) then
        without_runner[#without_runner + 1] = sys
      end
      if not cell or worse(cell.state, state) ~= cell.state then
        cells[sys] = { state = state, url = job.html_url, job = job.name }
      end
      if sys == "other" and RED[state] then
        others_red[#others_red + 1] = job.name
      end
    end
  end
  if #without_runner > 0 then
    -- with the repository: the row of a `--repos-root` table can be read from anywhere
    notes[#notes + 1] = ("not started, no test ran (%s): `gh run rerun %s -R %s/%s --failed`"):format(
      table.concat(without_runner, ", "),
      tostring(run.id),
      tostring(rec.owner),
      tostring(rec.repo)
    )
  end
  local overall
  for _, cell in pairs(cells) do
    overall = worse(overall, cell.state)
  end
  -- a run that concluded red although no job did (a startup failure after the jobs) is not green
  if
    run.status == "completed"
    and (overall == "success" or overall == "skipped")
    and (
      run.conclusion == "failure"
      or run.conclusion == "startup_failure"
      or run.conclusion == "timed_out"
    )
  then
    overall = "failure"
    notes[#notes + 1] = "run concluded " .. run.conclusion
  end
  -- GitHub said the run completed while a gating job still runs in its list: the list lags behind, asked again
  -- next time (never green before every job is)
  if run.status == "completed" and (overall == "running" or overall == "queued") then
    notes[#notes + 1] = "the run completed, its jobs list not yet: ask again"
  end
  if not overall then
    -- every job is non-gating: nothing decides, which is no verdict (never green), said so
    notes[#notes + 1] = "only non-gating jobs"
  end
  rec.overall = overall or "unknown"
  if refused_all and run.status == "completed" and overall == "failure" then
    -- every job failed in its setup: the runner guard refused the commit, no test ran. `overall` stays red (an old
    -- reader must not read it as green); `guard` tells it apart from a red test.
    rec.guard = "refused"
    -- the ready command with the full id: copied as it is, it releases exactly this commit (a short id could match
    -- another one later, and the reader would have to look the id up first)
    local slug = rec.owner and (rec.owner .. "/" .. rec.repo) or rec.repo
    local full = (rec.sha and rec.sha ~= "") and rec.sha or tostring(run.head_sha or "<sha>")
    rec.trust_command = ("testing ci trust %s %s"):format(slug, full)
    notes[#notes + 1] = (
      "refused by the runner guard, no test ran (the commit is not released): review it, then `%s` and "
      .. "`gh run rerun %s -R %s --failed` (or `testing ci release %s %s` for both)"
    ):format(rec.trust_command, tostring(run.id), slug, slug, full)
  end
  rec.os = require("lib.nvim.json.canonical").object(cells)
  if #others_red > 0 then
    notes[#notes + 1] = "also red: " .. table.concat(vim.list_slice(others_red, 1, 2), ", ")
  end
  if #ng > 0 then
    rec.non_gating = ng
    local red = {}
    for _, j in ipairs(ng) do
      if RED[j.state] then
        red[#red + 1] = j.name
      end
    end
    if #red > 0 then
      notes[#notes + 1] = "non-gating red: " .. table.concat(vim.list_slice(red, 1, 2), ", ")
    end
  end
  if run.status ~= "completed" then
    notes[#notes + 1] = "run " .. tostring(run.status)
  end
  if #notes > 0 then
    rec.note = table.concat(notes, "; ")
  end
end

---Per checkout, not per repository: two checkouts of one repository (a renamed folder) are asked about in parallel,
---often for different commits, and one shared file would trade their ETags back and forth.
---@param state_dir string
---@param rec table
---@return string
local function cache_path(state_dir, rec)
  return ("%s/testing/ci-remote/%s_%s_%s.json"):format(
    state_dir,
    rec.owner,
    rec.repo,
    vim.fn.sha256(rec.dir):sub(1, 8)
  )
end

---The stored answers of a repository (untrusted: bounded, decoded under pcall, every entry trimmed again).
---@param path string
---@return table|nil
local function read_cache(path)
  local raw = require("lib.nvim.fs.read_bounded")(path, 4 * 1024 * 1024)
  if not raw then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, raw)
  if not ok or type(doc) ~= "table" or doc.v ~= 1 then
    return nil
  end
  local out =
    { sha = text(doc.sha, 64), asked_at = type(doc.asked_at) == "number" and doc.asked_at or nil }
  if type(doc.runs) == "table" and type(doc.runs.etag) == "string" then
    local list = trim_list(doc.runs.list, trim_run)
    if list then
      out.runs =
        { etag = doc.runs.etag, list = list, v = doc.runs.v == M.RUNS_V and M.RUNS_V or nil }
    end
  end
  if type(doc.all) == "table" and type(doc.all.etag) == "string" then
    local list = trim_list(doc.all.list, trim_run)
    if list then
      out.all = { etag = doc.all.etag, list = list, v = doc.all.v == M.RUNS_V and M.RUNS_V or nil }
    end
  end
  -- the jobs of several runs (one per workflow asked: `testing ci land` with `land.also` asks CI and the further
  -- workflows of one checkout in turn, and a single entry would always belong to the other run); a file of an older
  -- version holds one entry
  local stored = doc.jobs
  if type(stored) == "table" and type(stored.run_id) == "number" then
    stored = { stored }
  end
  out.jobs = {}
  for _, j in ipairs(type(stored) == "table" and stored or {}) do
    if #out.jobs >= M.JOBS_KEEP then
      break
    end
    if type(j) == "table" and type(j.run_id) == "number" then
      local list = trim_list(j.list, trim_job)
      if list then
        out.jobs[#out.jobs + 1] = {
          run_id = j.run_id,
          run_status = text(j.run_status, 40),
          run_updated_at = text(j.run_updated_at, 40),
          etag = type(j.etag) == "string" and j.etag or nil,
          list = list,
          v = j.v == M.JOBS_V and M.JOBS_V or nil,
          -- what the log of a refused job said (`guard_why`), once it was read
          why = why_word(j.why),
        }
      end
    end
  end
  return out
end

---The stored jobs of run `id`, or nil.
---@param cache table
---@param id integer
---@return table|nil
local function stored_jobs(cache, id)
  for _, j in ipairs(cache.jobs or {}) do
    if j.run_id == id then
      return j
    end
  end
  return nil
end

---The jobs to store: `entry` first, then the stored ones of other runs (at most `M.JOBS_KEEP` in all).
---@param cache table
---@param entry table
---@return table[]
local function keep_jobs(cache, entry)
  local out = { entry }
  for _, j in ipairs(cache.jobs or {}) do
    if #out >= M.JOBS_KEEP then
      break
    end
    if j.run_id ~= entry.run_id then
      out[#out + 1] = j
    end
  end
  return out
end

---@param path string
---@param cache table
local function write_cache(path, cache)
  cache.v = 1
  local ok, enc = pcall(require("lib.nvim.json.canonical").encode, cache)
  if ok then
    -- a convenience, not part of the verdict: a cache that cannot be written only costs a full request next time
    pcall(require("lib.nvim.fs.write.atomic"), path, enc, { mkdirp = true })
  end
end

---Whether every job of a list has completed. GitHub can mark a run completed before its jobs list says so (the jobs
---answer lags behind the run): such a list is no final answer, however the run reads.
---@param jobs table[]|nil
---@return boolean
local function all_completed(jobs)
  for _, job in ipairs(jobs or {}) do
    if job.status ~= "completed" then
      return false
    end
  end
  return true
end

---Ask GitHub about one repository; `done()` once `rec` is filled.
---@param rec table
---@param ctx { token: string, state_dir: string, now: integer, max_age?: integer, non_gating: table<table, string[]>, closed?: boolean }
---@param done fun()
local function fetch(rec, ctx, done)
  local github = require("lib.nvim.net.github")
  local path = cache_path(ctx.state_dir, rec)
  local cache = read_cache(path) or {}
  -- `max_age`: stored answers of this commit that young stand in for a request (a clock that went back: too old)
  local reuse = false
  if ctx.max_age and cache.sha == rec.sha and cache.runs and cache.asked_at then
    local age = ctx.now - cache.asked_at
    reuse = age >= 0 and age < ctx.max_age
  end
  ---A request, or with `reuse` the answer "not modified" for a stored one: the time of the asking stays that of the
  ---request, so that the answers do not stay young by being reused.
  ---@param stored table|nil
  ---@param route string
  ---@param ropts table
  ---@param answer fun(res: table|nil, err: string|nil)
  local function ask(stored, route, ropts, answer)
    if reuse and stored then
      return answer({ not_modified = true, etag = stored.etag })
    end
    return github.request(route, ropts, answer)
  end
  -- the stored jobs of the other runs stay when this asking stores none of its own (no run yet)
  local fresh = {
    sha = rec.sha,
    asked_at = reuse and cache.asked_at or ctx.now,
    jobs = cache.jobs and #cache.jobs > 0 and cache.jobs or nil,
  }
  local finished = false
  local function finish(err)
    -- past the deadline the record is reported already: a late answer changes nothing, writes nothing
    if finished or ctx.closed then
      return
    end
    finished = true
    if err then
      -- an error text never carries the token (lib.nvim.net.github) — and is cut and cleaned here all the same
      rec.overall = "unknown"
      rec.error = text((tostring(err):gsub(vim.pesc(ctx.token), "***")), 300)
      rec.note = rec.error
    else
      write_cache(path, fresh)
    end
    done()
  end
  local function opts(etag, query)
    return { token = ctx.token, etag = etag, query = query, transport = M.deps.transport }
  end

  local base = ("/repos/%s/%s/actions/runs"):format(rec.owner, rec.repo)
  -- the stored ETag belongs to the runs of the stored commit only
  local runs_cache = cache.sha == rec.sha and cache.runs or nil
  -- a list stored before runs carried their branch (no `v`) cannot tell the check run of `testing ci land` from main's:
  -- asked anew, once
  if runs_cache and runs_cache.v ~= M.RUNS_V then
    runs_cache = nil
  end
  ---The commit's runs from the plain, unfiltered list of the latest runs (`ALL_PER_PAGE`): the answer for a commit whose
  ---filtered list is empty. Its own ETag lives in the cache beside the filtered one.
  ---@param got fun(run: table|nil, err: string|nil)
  local function ask_all(got)
    local all_cache = cache.sha == rec.sha and cache.all or nil
    if all_cache and all_cache.v ~= M.RUNS_V then
      all_cache = nil
    end
    ask(
      all_cache,
      base,
      opts(all_cache and all_cache.etag, { per_page = M.ALL_PER_PAGE }),
      function(res, err)
        if ctx.closed then
          return
        end
        local ok, perr = pcall(function()
          if not res then
            return got(nil, err)
          end
          local list
          if res.not_modified and all_cache then
            list = all_cache.list
            fresh.all = { etag = res.etag or all_cache.etag, list = list, v = M.RUNS_V }
          else
            list = trim_list(type(res.data) == "table" and res.data.workflow_runs, trim_run)
            if not list then
              return got(nil, "GitHub answered the runs without a workflow_runs list")
            end
            fresh.all = res.etag and { etag = res.etag, list = list, v = M.RUNS_V } or nil
          end
          local mine = {}
          for _, r in ipairs(list) do
            if r.head_sha == rec.sha then
              mine[#mine + 1] = r
            end
          end
          got(M.pick_run(mine, rec.workflow, rec.head_branch))
        end)
        if not ok then
          finish("internal error: " .. tostring(perr))
        end
      end
    )
  end

  ---The verdict of the repository from the jobs of its run; for a run the runner guard refused, also why
  ---(`guard_why`): from the stored answer, else from the log of the first refused job, read once and stored with
  ---the jobs. A log that cannot be read is `unknown` and asked for again next time.
  ---@param run table
  ---@param entry table The jobs to store (`keep_jobs`).
  local function judge(run, entry)
    fresh.jobs = keep_jobs(cache, entry)
    M.classify(rec, run, vim.deepcopy(entry.list), ctx.non_gating[rec], ctx.now)
    if rec.guard ~= "refused" then
      entry.why = nil
      return finish()
    end
    ---@param word string
    local function say(word)
      rec.guard_why = word
      if word == "no_answer" then
        -- the note of `classify` names a release: here a re-run is enough. First, so that a reader who cuts the
        -- note still sees it
        rec.note = "GitHub did not answer the guard: the re-run alone is enough, no release is needed"
          .. ((rec.note or "") ~= "" and ("; " .. rec.note) or "")
      end
      finish()
    end
    if entry.why then
      return say(entry.why)
    end
    local first
    for _, job in ipairs(entry.list) do
      if job.refused and (not first or job.id < first.id) then
        first = job
      end
    end
    -- stored answers stand in for requests (`max_age`): no request for the log either
    if reuse or not first then
      return say("unknown")
    end
    M.job_log(rec, first.id, ctx.token, function(log)
      if ctx.closed then
        return
      end
      local ok, perr = pcall(function()
        if log == nil then
          return say("unknown")
        end
        entry.why = M.refusal_why(log) or "unknown"
        say(entry.why)
      end)
      if not ok then
        finish("internal error: " .. tostring(perr))
      end
    end)
  end

  ---Judge the run that decided the commit: its jobs, then the verdict of the repository.
  ---@param run table
  local function with_run(run)
    local jc = stored_jobs(cache, run.id)
    -- a list of an older version lacks a field the classification reads: asked afresh, without its ETag
    if jc and jc.v ~= M.JOBS_V then
      jc = nil
    end
    -- a completed run whose stored jobs list lags behind it (a job still running in it) is asked for afresh,
    -- without its ETag: a 304 on that ETag would bring the lagging list back, round after round
    if jc and run.status == "completed" and not all_completed(jc.list) then
      jc = nil
    end
    -- a completed run that did not change since its jobs were stored: no request at all
    if
      jc
      and run.status == "completed"
      and jc.run_status == "completed"
      and jc.run_updated_at == run.updated_at
    then
      return judge(run, jc)
    end
    ask(
      jc,
      ("%s/%d/jobs"):format(base, run.id),
      opts(jc and jc.etag, { per_page = "100" }),
      function(res2, err2)
        if ctx.closed then
          return
        end
        local ok2, perr2 = pcall(function()
          if not res2 then
            return finish(err2)
          end
          local jobs
          if res2.not_modified and jc then
            jobs = jc.list
          else
            jobs = trim_list(type(res2.data) == "table" and res2.data.jobs, trim_job)
            if not jobs then
              return finish("GitHub answered the jobs without a jobs list")
            end
          end
          judge(run, {
            run_id = run.id,
            run_status = run.status,
            run_updated_at = run.updated_at,
            -- the stored ETag only for the stored list: a 200 without an ETag must not pair the old one with
            -- the new list (a later 304 on it would bring the old list back)
            etag = res2.not_modified and (res2.etag or (jc and jc.etag)) or res2.etag,
            list = jobs,
            v = M.JOBS_V,
            -- the stored reason belongs to the stored list: a list that changed is read again
            why = res2.not_modified and jc and jc.why or nil,
          })
        end)
        if not ok2 then
          finish("internal error: " .. tostring(perr2))
        end
      end
    )
  end

  -- an older lib.nvim lets a throwing curl (none on PATH) through: that is this repository's error, not a crash
  local sent, send_err = pcall(
    ask,
    runs_cache,
    base,
    opts(runs_cache and runs_cache.etag, { head_sha = rec.sha, per_page = "20" }),
    function(res, err)
      if ctx.closed then
        return
      end
      local ok, perr = pcall(function()
        if not res then
          return finish(err)
        end
        local runs
        if res.not_modified and runs_cache then
          runs = runs_cache.list
          fresh.runs = { etag = res.etag or runs_cache.etag, list = runs, v = M.RUNS_V }
        else
          runs = trim_list(type(res.data) == "table" and res.data.workflow_runs, trim_run)
          if not runs then
            return finish("GitHub answered the runs without a workflow_runs list")
          end
          fresh.runs = res.etag and { etag = res.etag, list = runs, v = M.RUNS_V } or nil
        end
        local run = M.pick_run(runs, rec.workflow, rec.head_branch)
        if run then
          return with_run(run)
        end
        if has_skip_marker(rec.message) then
          rec.overall = "skipped"
          rec.note = "head commit has [skip ci]"
          return finish()
        end
        -- GitHub leaves a run that waits for a runner out of the filtered lists (`head_sha=`, `status=`) while no
        -- runner of its labels is online, yet the plain list has it: look there, by the commit, before `no_run`
        ask_all(function(found, aerr)
          if aerr then
            return finish(aerr)
          end
          if found then
            return with_run(found)
          end
          rec.overall = "no_run"
          rec.note = ("no %s run for %s"):format(rec.workflow, rec.sha:sub(1, 7))
          finish()
        end)
      end)
      if not ok then
        finish("internal error: " .. tostring(perr))
      end
    end
  )
  if not sent then
    finish("GitHub request failed: " .. tostring(send_err))
  end
end

---The configuration of a repository's `ci_remote` (its `.testing.lua`; the defaults without one or when it cannot be
---loaded, which the record notes).
---@param dir string
---@return Testing.ProjectConfig.CiRemote cfg
---@return string|nil problem
local function repo_config(dir)
  local defaults = require("testing.config.DEFAULTS").project.ci_remote
  if not vim.uv.fs_stat(dir .. "/.testing.lua") then
    return (vim.deepcopy(defaults))
  end
  local ok, loaded = pcall(require("testing.config.project").load, dir)
  if not ok then
    return vim.deepcopy(defaults), ".testing.lua: " .. tostring(loaded)
  end
  if loaded.error then
    local err = tostring(loaded.error)
    if err:find(require("testing.trust").REFUSED, 1, true) then
      -- an untrusted folder is no failure of the CI or of the token: its .testing.lua is only not read, say that short
      return vim.deepcopy(defaults),
        (".testing.lua not read (the folder is not trusted): defaults used (workflow %s, branch %s)"):format(
          defaults.workflow,
          defaults.branch
        )
    end
    return vim.deepcopy(defaults), ".testing.lua: " .. err
  end
  return loaded.config.ci_remote
end

---The repositories of the command line: absolute directories, each marked whether it came from a `--repos-root`.
---@param args Testing.Ci.Remote.Args
---@param left_out? string[] Gets the names below a `--repos-root` that have workflows but are left out (a vault).
---@return { dir: string, from_root: boolean }[]|nil
---@return string|nil problem
function M.resolve(args, left_out)
  local out, seen = {}, {}
  local function add(dir, from_root)
    dir = testing_paths.root(dir):gsub("/$", "")
    if not seen[dir] then
      seen[dir] = true
      out[#out + 1] = { dir = dir, from_root = from_root }
    end
  end
  for _, root in ipairs(args.roots) do
    if vim.fn.isdirectory(root) ~= 1 then
      return nil, ("%s is not a directory"):format(root)
    end
    add(root, false)
  end
  for _, parent in ipairs(args.repos_roots) do
    if vim.fn.isdirectory(parent) ~= 1 then
      return nil, ("--repos-root %s is not a directory"):format(parent)
    end
    parent = testing_paths.root(parent):gsub("/$", "")
    local names = {}
    for name, kind in testing_paths.dir(parent) do
      if
        (kind == "directory" or kind == "link")
        and vim.fn.isdirectory(parent .. "/" .. name .. "/.github/workflows") == 1
      then
        -- the vaults (notes, tasks, rules) are no code repositories, even with a workflow
        if not name:lower():find("vault", 1, true) then
          names[#names + 1] = name
        elseif left_out then
          left_out[#left_out + 1] = name
        end
      end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      add(parent .. "/" .. name, true)
    end
  end
  if #args.roots == 0 and #args.repos_roots == 0 then
    add(".", false)
  end
  return out
end

---The URL of `origin` from the repository's own `.git/config`, without a process; nil when the file cannot be read
---that way (`.git` is a file, a worktree) or git would rewrite the URL (`insteadOf`).
---@param dir string
---@return string|nil
local function config_origin_url(dir)
  local f = io.open(dir .. "/.git/config", "rb")
  if not f then
    return nil
  end
  local body = f:read("*a")
  f:close()
  if type(body) ~= "string" or body:find("insteadOf", 1, true) then
    return nil
  end
  local in_origin = false
  for line in body:gmatch("[^\r\n]+") do
    local section = line:match("^%s*%[(.-)%]%s*$")
    if section then
      in_origin = section:gsub("%s+", " ") == 'remote "origin"'
    elseif in_origin then
      local url = line:match("^%s*url%s*=%s*(.-)%s*$")
      if url and url ~= "" then
        return url
      end
    end
  end
  return nil
end

---Two checkouts of the same GitHub repository (`owner/repo` of `origin`) are one repository: the CI is asked once.
---The checkout whose `origin/<branch>` commit is newer wins (a stale second clone shows an old state); on a tie one
---that was named on the command line (not found below a `--repos-root`), then the one named like the repository (a
---worktree always ties with its checkout, and the row carries the name of what is kept, which is also what its data
---class is looked up by), then the first directory in byte order.
---A checkout whose origin cannot be read, or is not on GitHub, is never merged.
---@param repos { dir: string, from_root: boolean }[]
---@return { dir: string, from_root: boolean }[] kept
---@return table<string, string[]> clones For a kept directory: the names of the other checkouts of its repository.
function M.dedupe_clones(repos)
  -- nothing to merge: no git process at all
  if #repos < 2 then
    return repos, {}
  end
  -- 1. the origin of every checkout: read from `.git/config` (no process); a checkout whose config cannot be read that
  -- way (a worktree, `insteadOf` rewriting) is asked of git, all of them together
  local urls, ask = {}, {}
  for i, r in ipairs(repos) do
    urls[i] = config_origin_url(r.dir)
    if not urls[i] then
      ask[#ask + 1] = i
    end
  end
  local SLICE = 16
  for first = 1, #ask, SLICE do
    local started = {}
    for k = first, math.min(first + SLICE - 1, #ask) do
      started[k] = M.deps.git(repos[ask[k]].dir, { "remote", "get-url", "origin" })
    end
    for k = first, math.min(first + SLICE - 1, #ask) do
      local res = started[k]:wait()
      urls[ask[k]] = res.code == 0 and (res.stdout or "") or false
    end
  end
  local groups, order = {}, {}
  for i, r in ipairs(repos) do
    local owner, repo
    if urls[i] then
      owner, repo = M.parse_origin(urls[i])
    end
    local key = owner and (owner .. "/" .. repo):lower() or ("dir:" .. r.dir)
    if not groups[key] then
      groups[key] = {}
      order[#order + 1] = key
    end
    local g = groups[key]
    g[#g + 1] = {
      r = r,
      ts = 0,
      i = i,
      named_like_repo = repo ~= nil and vim.fs.basename(r.dir):lower() == repo:lower(),
    }
  end
  -- 2. the commit time of `origin/<branch>` only where two checkouts share a repository: the others have nothing to
  -- be compared with
  local contested = {}
  for _, key in ipairs(order) do
    if #groups[key] > 1 then
      vim.list_extend(contested, groups[key])
    end
  end
  for first = 1, #contested, SLICE do
    local started = {}
    for k = first, math.min(first + SLICE - 1, #contested) do
      local dir = contested[k].r.dir
      started[k] = M.deps.git(dir, {
        "log",
        "-1",
        "--no-show-signature",
        "--format=%ct",
        "origin/" .. repo_config(dir).branch,
        "--",
      })
    end
    for k = first, math.min(first + SLICE - 1, #contested) do
      local res = started[k]:wait()
      contested[k].ts = tonumber(vim.trim(res.code == 0 and res.stdout or "")) or 0
    end
  end
  local kept, clones = {}, {}
  for _, key in ipairs(order) do
    local g = groups[key]
    table.sort(g, function(a, b)
      if a.ts ~= b.ts then
        return a.ts > b.ts
      end
      if a.r.from_root ~= b.r.from_root then
        return not a.r.from_root
      end
      if a.named_like_repo ~= b.named_like_repo then
        return a.named_like_repo
      end
      return a.r.dir < b.r.dir
    end)
    kept[#kept + 1] = g[1].r
    for i = 2, #g do
      clones[g[1].r.dir] = clones[g[1].r.dir] or {}
      table.insert(clones[g[1].r.dir], vim.fs.basename(g[i].r.dir))
    end
  end
  return kept, clones
end

---The records of `repos`, sorted by name; the token source (or why there is none).
---@param repos { dir: string, from_root: boolean }[]
---@param opts { workflow?: string, state_dir: string, clones?: table<string, string[]>, token?: string, max_age?: integer, sha?: string, head_branch?: string } `clones`: the result of `M.dedupe_clones` when the caller did it; `token`: the caller's, before the adapter's own sources; `max_age`: stored answers of the commit younger than these seconds stand in for a request; `sha`: this commit instead of the head of `origin/<branch>` (one repository); `head_branch`: only the runs of that branch
---@return table[] records
---@return { token_source?: string, token_error?: string, token?: string } info `token`: the token the adapter used
---(whatever its source, `gh auth token` included), so that a caller that writes documents can redact it as a value
---(`testing.export`). Never printed or written: `M.document` names only its source.
function M.collect(repos, opts)
  local now = M.deps.now()
  local records, non_gating = {}, {}
  local clones = opts.clones
  if not clones then
    repos, clones = M.dedupe_clones(repos)
  end

  -- git facts: two processes per repository, started together in slices and waited for together
  local SLICE = 16
  for first = 1, #repos, SLICE do
    local slice = {}
    for i = first, math.min(first + SLICE - 1, #repos) do
      local r = repos[i]
      local cfg, problem = repo_config(r.dir)
      local branch = cfg.branch
      slice[#slice + 1] = {
        r = r,
        cfg = cfg,
        problem = problem,
        url = M.deps.git(r.dir, { "remote", "get-url", "origin" }),
        -- --no-show-signature: with `log.showSignature` set, gpg's lines would come before the hash
        -- `opts.sha`: one named commit (testing ci land asks about the commit on its check branch)
        head = M.deps.git(r.dir, {
          "log",
          "-1",
          "--no-show-signature",
          "--format=%H%n%B",
          opts.sha or ("origin/" .. branch),
          "--",
        }),
      }
    end
    for _, s in ipairs(slice) do
      local url_res = s.url:wait()
      local head_res = s.head:wait()
      local owner, repo
      if url_res.code == 0 then
        owner, repo = M.parse_origin(url_res.stdout or "")
      end
      -- git itself failed (not a repository, "dubious ownership", no git, a timeout) is not "no origin" (exit 2)
      local git_failed = url_res.code ~= 0 and url_res.code ~= 2
      -- below a --repos-root only GitHub repositories count; a named one, and one git could not read, always is
      if owner or git_failed or not s.r.from_root then
        local rec = {
          repo = repo or vim.fs.basename(s.r.dir),
          owner = owner,
          dir = s.r.dir,
          branch = s.cfg.branch,
          -- `opts.head_branch`: only the runs of that branch (the check branch of `testing ci land`)
          head_branch = opts.head_branch,
          workflow = opts.workflow or s.cfg.workflow,
          config_error = s.problem and text(s.problem, 300),
        }
        if git_failed then
          rec.overall = "unknown"
          rec.error = ("git remote get-url origin failed (exit %s): %s"):format(
            tostring(url_res.code),
            text(vim.trim(url_res.stderr or ""), 240) or ""
          )
          rec.note = rec.error
        elseif not owner then
          rec.overall = "no_github"
          rec.note = url_res.code == 0 and "origin is not on GitHub" or "no origin remote"
        else
          local sha = head_res.code == 0 and (head_res.stdout or ""):match("^(%x+)") or nil
          if head_res.code ~= 0 and head_res.code ~= 128 then
            -- git did not start or ran out of time: that says nothing about the commit (128 does)
            rec.overall = "unknown"
            rec.error = ("git log failed (exit %s): %s"):format(
              tostring(head_res.code),
              text(vim.trim(head_res.stderr or ""), 240) or ""
            )
            rec.note = rec.error
          elseif not sha or #sha < 40 then
            rec.overall = "unknown"
            rec.error = opts.sha and ("commit %s is not known in this checkout"):format(opts.sha)
              or ("no origin/%s (not fetched?)"):format(s.cfg.branch)
            rec.unknown_commit = opts.sha ~= nil or nil
            rec.note = rec.error
          else
            rec.sha = sha
            rec.message = (head_res.stdout or ""):sub(#sha + 2)
          end
        end
        local lowered = {}
        for _, t in ipairs(s.cfg.non_gating) do
          lowered[#lowered + 1] = t:lower()
        end
        non_gating[rec] = lowered
        records[#records + 1] = rec
        if clones[s.r.dir] then
          rec.clones = clones[s.r.dir]
        end
      end
    end
  end

  local info = {}
  local pending = {}
  for _, rec in ipairs(records) do
    if rec.overall == nil then
      pending[#pending + 1] = rec
    end
  end
  if #pending > 0 then
    -- the token of the caller (a hub's, on stdin) comes before the adapter's own sources
    local token, source = opts.token, "the caller"
    if not token then
      token, source = M.token()
    end
    if not token then
      info.token_error = text(source, 300)
      local what = M.token_problem(info.token_error)
      for _, rec in ipairs(pending) do
        rec.overall = "unknown"
        rec.error = what .. ": " .. info.token_error
        rec.note = "could not ask: " .. what
      end
    else
      info.token_source = source
      info.token = token
      local ctx = {
        token = token,
        state_dir = opts.state_dir,
        now = now,
        max_age = opts.max_age,
        non_gating = non_gating,
      }
      local next_i, open = 1, 0
      local function launch()
        while not ctx.closed and open < M.PARALLEL and next_i <= #pending do
          local rec = pending[next_i]
          next_i = next_i + 1
          open = open + 1
          fetch(rec, ctx, function()
            open = open - 1
            launch()
          end)
        end
      end
      launch()
      vim.wait(M.DEADLINE_MS, function()
        return open == 0 and next_i > #pending
      end, 10)
      -- the answers still under way are dropped: no record changes and no new request after this point
      ctx.closed = true
      for _, rec in ipairs(pending) do
        if rec.overall == nil then
          rec.overall = "unknown"
          rec.error = "no answer within the deadline"
          rec.note = rec.error
        end
      end
    end
  end

  for _, rec in ipairs(records) do
    rec.message = nil
    if rec.clones then
      local more = "further clone: " .. table.concat(rec.clones, ", ")
      rec.note = (rec.note and rec.note ~= "") and (rec.note .. "; " .. more) or more
    end
  end
  table.sort(records, function(a, b)
    if a.repo ~= b.repo then
      return a.repo < b.repo
    end
    return a.dir < b.dir
  end)
  return records, info
end

---The document `testing-ci-remote/1`.
M.repo_config = repo_config

---@param records table[]
---@param info table
---@param opts { workflow?: string, state_dir?: string }
---@return table
function M.document(records, info, opts)
  return {
    schema = M.SCHEMA,
    generated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", M.deps.now()),
    workflow = opts.workflow,
    token_source = info.token_source,
    token_error = info.token_error,
    repos = M.redact_records(records, info.token, opts.state_dir),
  }
end

---The keys of a record that hold free text from GitHub (job names, a commit message, an error text).
---@type table<string, true>
local FREE_TEXT = { job = true, name = true, note = true, error = true, message = true }

---A copy of `records` whose free texts are redacted as `testing-export/1` redacts them: the token of the adapter
---(whatever its source) is `<TOKEN>`, a secret of the environment `<ENV>`, a path of this machine a placeholder. The
---texts of a GitHub answer are not trusted: a job name can hold anything. The record's own `owner/repo` stays as it
---is where it stands as a word of its own (it is public in the record anyway): the login of this machine can be the
---owner's name, and a command of the note with `USER/repo` in it is no command. Inside a path (`/home/owner/repo`) it
---is redacted like the rest of the path.
---@param v string
---@param slug string
---@return string v with every stand-alone `slug` replaced by a placeholder that no redaction touches
local function hide_slug(v, slug)
  local out, at = {}, 1
  while true do
    local from, to = v:find(slug, at, true)
    if not from then
      out[#out + 1] = v:sub(at)
      return table.concat(out)
    end
    local before, after = v:sub(from - 1, from - 1), v:sub(to + 1, to + 1)
    local alone = (from == 1 or not before:find("[%w_./\\]")) and not after:find("^[%w_]")
    out[#out + 1] = v:sub(at, from - 1) .. (alone and "__testing_slug__" or slug)
    at = to + 1
  end
end

---@param records table[]
---@param token? string
---@param state_dir? string
---@return table[]
function M.redact_records(records, token, state_dir)
  local export = require("testing.export")
  local overview = require("testing.ci.overview")
  local secrets = export.secrets()
  local function clean(v, dir, slug)
    if type(token) == "string" and #token >= export.SECRET_MIN and v:find(token, 1, true) then
      v = v:gsub(vim.pesc(token), "<TOKEN>")
    end
    for _, sec in ipairs(secrets) do
      if v:find(sec, 1, true) then
        v = v:gsub(vim.pesc(sec), "<ENV>")
      end
    end
    if slug then
      v = hide_slug(v, slug)
    end
    local out = overview.clean(v, dir, state_dir) or ""
    return slug and (out:gsub("__testing_slug__", function()
      return slug
    end)) or out
  end
  local function walk(t, dir, slug)
    for k, v in pairs(t) do
      if type(v) == "table" then
        walk(v, dir, slug)
      elseif type(v) == "string" and FREE_TEXT[k] then
        t[k] = clean(v, dir, slug)
      end
    end
  end
  local out = vim.deepcopy(records)
  for _, rec in ipairs(out) do
    local slug = type(rec.owner) == "string"
      and type(rec.repo) == "string"
      and (rec.owner .. "/" .. rec.repo)
    walk(rec, rec.dir or "", slug or nil)
  end
  return out
end

---@type table<string, string>
local CELL = {
  success = "ok",
  failure = "FAIL",
  cancelled = "cancelled",
  no_runner = "not-started",
  running = "running",
  queued = "queued",
  waiting_runner = "no-runner",
  skipped = "skip",
  unknown = "?",
}

---The exit code of a set of records.
---@param records table[]
---@return integer
function M.exit_code(records)
  local code = M.EXIT_OK
  for _, rec in ipairs(records) do
    if RED[rec.overall] then
      return M.EXIT_RED
    elseif rec.overall == "unknown" then
      code = M.EXIT_INFRA
    end
  end
  return code
end

---The name of a row: the repository, and the directory when that is named otherwise (a checkout of a renamed
---repository: two rows of the same repository are told apart).
---@param rec table
---@return string
local function label(rec)
  local base = vim.fs.basename(rec.dir)
  return base == rec.repo and rec.repo or ("%s (%s)"):format(base, rec.repo)
end

---The table: one row per repository (repo, ubuntu, windows, macos, note).
---@param records table[]
---@return string[]
function M.render(records)
  local width = 24
  for _, rec in ipairs(records) do
    width = math.max(width, #label(rec) + 1)
  end
  local fmt = "%-" .. width .. "s %-10s %-10s %-10s %s"
  local lines = { (fmt:format("REPO", "UBUNTU", "WINDOWS", "MACOS", "NOTE")) }
  local green, no_macos = 0, 0
  for _, rec in ipairs(records) do
    if rec.os and not rec.os.macos then
      no_macos = no_macos + 1
    end
    local cells = {}
    for i, sys in ipairs(M.OS) do
      local cell = rec.os and rec.os[sys]
      if cell then
        cells[i] = CELL[cell.state] or cell.state
      elseif rec.overall == "rejected" then
        cells[i] = "!"
      elseif rec.overall == "unknown" then
        cells[i] = "?"
      else
        cells[i] = "-"
      end
    end
    local note = rec.note or ""
    if rec.overall ~= "success" and not note:find(rec.overall, 1, true) then
      note = note == "" and rec.overall or (rec.overall .. ": " .. note)
    end
    if rec.config_error then
      note = (note == "" and "" or note .. "; ") .. rec.config_error
    end
    if rec.overall == "success" and note == "" then
      green = green + 1
    end
    lines[#lines + 1] = fmt:format(label(rec), cells[1], cells[2], cells[3], note)
  end
  lines[#lines + 1] = ""
  -- green means the jobs that exist: whoever reads only this line must not take macOS for checked
  local without = no_macos > 0 and (" (no macos job: %d)"):format(no_macos) or ""
  lines[#lines + 1] = ("fully green: %d / %d%s"):format(green, #records, without)
  return lines
end

---The rows whose head commit still has a run going: its status is not `completed` (queued, in progress, waiting for
---a runner), or, while `elapsed` is below `WAIT_NO_RUN_S`, there is no run yet (a fresh push).
---@param records table[]
---@param elapsed number seconds since the wait began
---@return string[] labels "repo (state)"
function M.unfinished(records, elapsed)
  local out = {}
  for _, rec in ipairs(records) do
    local going = rec.run ~= nil and rec.run.status ~= "completed"
    -- GitHub did not answer this round (a 502, a secondary rate limit, the deadline): no verdict yet, ask again. Not
    -- a row git could not read (no `sha`): that does not change by waiting.
    if rec.overall == "unknown" and rec.run == nil and rec.sha ~= nil then
      going = true
    end
    if rec.overall == "no_run" and elapsed < M.WAIT_NO_RUN_S then
      going = true
    end
    if going then
      out[#out + 1] = ("%s (%s)"):format(label(rec), tostring(rec.overall))
    end
  end
  return out
end

---A number of seconds as `45s`, `12m` or `1h30m`.
---@param seconds number
---@return string
function M.human(seconds)
  seconds = math.floor(seconds + 0.5)
  if seconds < 60 then
    return seconds .. "s"
  elseif seconds < 3600 then
    local m, s = math.floor(seconds / 60), seconds % 60
    return s == 0 and (m .. "m") or ("%dm%ds"):format(m, s)
  end
  local h, m = math.floor(seconds / 3600), math.floor(seconds % 3600 / 60)
  return m == 0 and (h .. "h") or ("%dh%dm"):format(h, m)
end

---`--wait`: collect, and again every `WAIT_POLL_S` seconds while a run of a head commit is going, at most `limit`
---seconds. Every round asks with the stored ETags (`collect`), so an unchanged answer is a free `304`. A line on stderr
---whenever the set of runs still going changes.
---@param repos table[]
---@param opts table `collect`'s options
---@param limit number seconds
---@param sv { err: fun(s: string) }
---@return table[] records
---@return table info
---@return string[] unfinished empty when every run finished in time
function M.wait(repos, opts, limit, sv)
  local start = M.deps.now()
  local last
  while true do
    local records, info = M.collect(vim.deepcopy(repos), opts)
    local elapsed = M.deps.now() - start
    local going = M.unfinished(records, elapsed)
    -- no token or no repository: waiting changes nothing
    if #going == 0 or info.token_error or #records == 0 then
      return records, info, {}
    end
    if elapsed >= limit then
      return records, info, going
    end
    local now_text = table.concat(going, ", ")
    if now_text ~= last then
      sv.err(("testing ci remote: waiting (%s): %s"):format(M.human(elapsed), now_text))
      -- once, when the waiting begins; never beside a document (`--json`)
      if last == nil and not opts.json then
        require("testing.ci.hint").say(sv.err)
      end
      last = now_text
    end
    M.deps.sleep(math.min(M.WAIT_POLL_S, limit - elapsed))
  end
end

---`testing ci remote --history[=N]` for the resolved `repos`.
---@param args Testing.Ci.Remote.Args
---@param repos table[]
---@param state_dir string
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer exit_code
function M.history_main(args, repos, state_dir, sv)
  local history = require("testing.ci.remote_history")
  local opts = { n = args.history, workflow = args.workflow, state_dir = state_dir }
  local records, info = history.collect(repos, opts)
  if #records == 0 then
    sv.err("testing ci remote: no repository with a GitHub origin and .github/workflows found")
    return M.EXIT_USAGE
  end
  if args.json then
    sv.out(require("lib.nvim.json.canonical").encode(history.document(records, info, opts)))
  else
    for _, line in ipairs(history.render(records)) do
      sv.out(line)
    end
  end
  if info.token_error then
    sv.err(M.token_message(info.token_error))
  end
  return history.exit_code(records)
end

---How often the token is asked for before the run gives up, and the pause before the next try (seconds): a `gh auth
---token` that times out on a busy machine (exit 124) is asked again, it is not a red CI.
M.TOKEN_ATTEMPTS = 3
M.TOKEN_RETRY_S = 2
---How long each of these tries may take: every one more than the last. With one limit for all, a machine on which `gh`
---takes 20 to 40 s (seen 2026-12-24 with a dozen lands side by side) failed every try alike, and a land with green jobs
---asked again and again without ever reading them.
M.TOKEN_WAITS_MS = { 10000, 30000, 90000 }

---The token through `M.deps.token`, asked again while the lookup only timed out.
---@return string|nil token
---@return string source_or_reason
function M.token()
  local token, source
  for attempt = 1, M.TOKEN_ATTEMPTS do
    local ok, t, s = pcall(M.deps.token, M.TOKEN_WAITS_MS[attempt])
    if ok then
      token, source = t, s
    else
      token, source = nil, tostring(t)
    end
    local timed_out = not token
      and (
        tostring(source):find("exit 124", 1, true) ~= nil
        or tostring(source):lower():find("timed out", 1, true) ~= nil
      )
    if token or not timed_out then
      return token, source
    end
    if attempt < M.TOKEN_ATTEMPTS then
      M.deps.sleep(M.TOKEN_RETRY_S * attempt)
    else
      source = ("%s (asked %d times)"):format(source, M.TOKEN_ATTEMPTS)
    end
  end
  return token, source
end

---Did the token lookup only run out of time (`gh auth token` exit 124 on a busy machine)? Then a token may well be
---there, and "no GitHub token" would send the reader to `gh auth login` for nothing.
---@param reason string
---@return boolean
function M.token_timed_out(reason)
  local r = tostring(reason):lower()
  return r:find("exit 124", 1, true) ~= nil
    or r:find("timed out", 1, true) ~= nil
    or r:find("no answer within", 1, true) ~= nil
end

---What went wrong with the token, in the words of a row: `gh did not answer in time` or `no GitHub token`.
---@param reason string
---@return string
function M.token_problem(reason)
  return M.token_timed_out(reason) and "gh did not answer in time" or "no GitHub token"
end

---The line for a run without a token: the CI was not asked, which is not a red CI.
---@param reason string
---@return string
function M.token_message(reason)
  if M.token_timed_out(reason) then
    return ("testing ci remote: could not ask GitHub, this is not a red CI: `gh auth token` did not answer in time (%s), a token may well be there; run it again when the machine is quieter, or set $%s (read-only) so gh is not asked"):format(
      reason,
      M.TOKEN_ENV
    )
  end
  return ("testing ci remote: could not ask GitHub, this is not a red CI: no GitHub token (%s); set $%s (read-only) or run `gh auth login`"):format(
    reason,
    M.TOKEN_ENV
  )
end

---`testing ci remote ...`.
---@param argv string[] The arguments after `remote`.
---@param sv { out: fun(s: string), err: fun(s: string), state_dir?: string }
---@return integer exit_code
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing ci remote: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  if not pcall(require, "lib.nvim.net.github") then
    sv.err("testing ci remote: lib.nvim has no net.github (update lib.nvim)")
    return M.EXIT_INFRA
  end
  local repos, why = M.resolve(args)
  if not repos then
    sv.err("testing ci remote: " .. tostring(why))
    return M.EXIT_USAGE
  end
  local state_dir = args.state_dir or sv.state_dir or vim.fn.stdpath("state")
  if args.sha and (args.history or args.wait or #repos ~= 1) then
    sv.err(
      "testing ci remote: --sha takes exactly one repository, and neither --history nor --wait"
    )
    return M.EXIT_USAGE
  end
  if args.history then
    if args.wait then
      sv.err("testing ci remote: --wait and --history do not go together")
      return M.EXIT_USAGE
    end
    return M.history_main(args, repos, state_dir, sv)
  end
  local records, info, unfinished
  if args.wait then
    records, info, unfinished = M.wait(
      repos,
      { workflow = args.workflow, state_dir = state_dir, json = args.json },
      args.wait,
      sv
    )
  else
    records, info =
      M.collect(repos, { workflow = args.workflow, state_dir = state_dir, sha = args.sha })
  end
  if args.sha and records[1] and records[1].unknown_commit then
    sv.err("testing ci remote: " .. tostring(records[1].error))
    return M.EXIT_USAGE
  end
  if #records == 0 then
    sv.err("testing ci remote: no repository with a GitHub origin and .github/workflows found")
    return M.EXIT_USAGE
  end
  if args.json then
    sv.out(
      require("lib.nvim.json.canonical").encode(
        M.document(records, info, { workflow = args.workflow, state_dir = state_dir })
      )
    )
  else
    for _, line in ipairs(M.render(records)) do
      sv.out(line)
    end
  end
  if info.token_error then
    sv.err(M.token_message(info.token_error))
  end
  if unfinished and #unfinished > 0 then
    sv.err(
      ("testing ci remote: not finished after %s: %s"):format(
        M.human(args.wait),
        table.concat(unfinished, ", ")
      )
    )
    return M.EXIT_RED
  end
  return M.exit_code(records)
end

return M
