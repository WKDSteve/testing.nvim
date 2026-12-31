---@module 'testing.ci.main_red'
-- @cache-env TESTING_GITHUB_TOKEN NVIM_MACHINE_ROLE
---@brief Is the hosted CI of `origin/main` red already? The pre-push hook says so before a push goes out.
---@description
--- `testing ci hook guard` (the first step of the pre-push hook) asks GitHub for the last completed run of the CI
--- workflow (`ci_remote.workflow`) on the branch `ci_remote.branch` (default `main`) after its own check passed. When
--- that run is red it prints one line: the run, its commit, the red jobs and the link; the push goes on. Pushes over a
--- red main went on for hours without anyone noticing (tasks-desktop, 21.11.2026: five pushes of two sessions before
--- the third red run showed it was not the own commit).
---
--- It never slows a push down by more than a few seconds and never stops one by itself: without a token (no
--- `$TESTING_GITHUB_TOKEN`, no `gh auth token`; on the workstation only the variable) or without network it says so in
--- one line and the push goes on; each request has its own short limit (`TOKEN_MS`, `RUNS_MS`, `JOBS_MS`). Only
--- `ci_remote.main_red = "refuse"` in the repository's `.testing.lua` turns a red main into a refused push (a red run
--- only; no token, no network or another answer never refuse); `"off"` asks nothing.
---
--- Not asked: a push that names no branch (a tag, a deletion), a push of `testing ci land` (`TESTING_LAND_PUSH`: land
--- checks the hosted CI itself), an origin that is not on GitHub.

local M = {}

---How long `gh auth token` may take (ms): the CLI is the slow part on a busy machine.
M.TOKEN_MS = 1500
---How long the list of runs may take (ms).
M.RUNS_MS = 2500
---How long the jobs of a red run may take (ms).
M.JOBS_MS = 1500
---How many red jobs the line names.
M.MAX_JOBS = 3

---The values of `ci_remote.main_red`.
M.MODES = { note = true, refuse = true, off = true }

---Conclusions of a run that are red.
local RED = { failure = true, startup_failure = true, timed_out = true }

---Replaced by a spec: the processes and the network this module uses.
M.deps = {
  ---@param root string
  ---@param args string[]
  ---@return integer code
  ---@return string stdout
  git = function(root, args)
    local ok, proc =
      pcall(require("testing.start"), vim.list_extend({ "git", "-C", root }, args), { text = true })
    if not ok then
      return -1, ""
    end
    ---@cast proc vim.SystemObj
    local res = proc:wait(5000)
    return res.code, vim.trim(res.stdout or "")
  end,
  ---@return string|nil token
  ---@return string source_or_reason
  token = function()
    local env = require("testing.ci.remote").TOKEN_ENV
    if require("testing.machine").is_workstation() then
      local value = vim.trim(vim.uv.os_getenv(env) or "")
      if value == "" then
        return nil, ("$%s is not set (the workstation takes only that token)"):format(env)
      end
      return value, "env:" .. env
    end
    return require("lib.nvim.net.github").token({ env_var = env, timeout_ms = M.TOKEN_MS })
  end,
  ---@type Lib.Net.Github.Transport|nil nil: real curl.
  transport = nil,
}

---Text from GitHub for one line of a terminal: no control characters, bounded.
---@param s any
---@param max integer
---@return string
local function clean(s, max)
  if type(s) ~= "string" then
    return "?"
  end
  s = s:gsub("%c", " ")
  return #s > max and (require("testing.report.util").cap(s, max) .. "...") or s
end

---Does the push name a branch? `refs` is what git hands the hook (`<local ref> <local sha> <remote ref> <remote sha>`).
---@param refs string
---@return boolean
function M.pushes_branch(refs)
  for line in (refs or ""):gmatch("[^\r\n]+") do
    local _, sha, remote_ref = line:match("^(%S+)%s+(%x+)%s+(%S+)")
    if remote_ref and remote_ref:find("^refs/heads/") and sha:find("[^0]") then
      return true
    end
  end
  return false
end

---The newest completed push run of `workflow` in a list of runs (GitHub sends the newest first; sorted all the same).
---@param runs any
---@param workflow string
---@return table|nil
function M.pick(runs, workflow)
  if type(runs) ~= "table" then
    return nil
  end
  local best
  workflow = workflow:lower()
  for _, r in ipairs(runs) do
    if
      type(r) == "table"
      and type(r.id) == "number"
      and type(r.name) == "string"
      and r.name:lower() == workflow
      and r.status == "completed"
      and (r.event == nil or r.event == "push")
    then
      local key = (type(r.created_at) == "string" and r.created_at or "") .. ("%020d"):format(r.id)
      if not best or key > best.key then
        best = { key = key, run = r }
      end
    end
  end
  return best and best.run
end

---The names of the red jobs of a run, at most `MAX_JOBS`, and how many there are.
---@param jobs any
---@return string[] names
---@return integer count
function M.red_jobs(jobs)
  local names, count = {}, 0
  if type(jobs) ~= "table" then
    return names, 0
  end
  for _, j in ipairs(jobs) do
    if type(j) == "table" and RED[j.conclusion] then
      count = count + 1
      if #names < M.MAX_JOBS then
        names[#names + 1] = clean(j.name, 80)
      end
    end
  end
  return names, count
end

---@class Testing.Ci.MainRed.Result
---@field state "red"|"green"|"unknown"|"skipped"
---@field line? string What the hook prints (stderr); nil: nothing to say.
---@field refuse? boolean `ci_remote.main_red = "refuse"` and the run is red.

---Ask GitHub about the last completed CI run of the branch. Never throws.
---@param root string
---@param refs string The refs git handed the hook.
---@param env table<string, string|nil> `TESTING_LAND_PUSH`.
---@return Testing.Ci.MainRed.Result
function M.check(root, refs, env)
  local ok, res = pcall(function()
    if env.TESTING_LAND_PUSH and env.TESTING_LAND_PUSH ~= "" then
      return { state = "skipped" }
    end
    if not M.pushes_branch(refs) then
      return { state = "skipped" }
    end
    local cfg, problem = require("testing.ci.remote").repo_config(root)
    local mode = cfg.main_red or "note"
    if mode == "off" then
      return { state = "skipped" }
    end
    local code, url = M.deps.git(root, { "remote", "get-url", "origin" })
    local owner, repo = require("testing.ci.remote").parse_origin(code == 0 and url or "")
    if not owner then
      return { state = "skipped" }
    end
    local prefix = ("pre-push: CI of origin/%s"):format(cfg.branch)
    if problem then
      return { state = "unknown", line = ("%s not asked: %s"):format(prefix, clean(problem, 200)) }
    end
    local token, why = M.deps.token()
    if not token then
      return {
        state = "unknown",
        line = ("%s not asked (no GitHub token: %s); the push goes on"):format(
          prefix,
          clean(why, 200)
        ),
      }
    end
    local github = require("lib.nvim.net.github")
    local base = ("/repos/%s/%s/actions/runs"):format(owner, repo)
    local function unknown(err)
      -- an error text of lib.nvim never carries the token; cut out all the same
      local text = clean((tostring(err):gsub(vim.pesc(token), "***")), 200)
      return {
        state = "unknown",
        line = ("%s not asked (%s); the push goes on"):format(prefix, text),
      }
    end
    local got, err = github.request_blocking(base, {
      token = token,
      transport = M.deps.transport,
      timeout_ms = M.RUNS_MS,
      query = { branch = cfg.branch, event = "push", status = "completed", per_page = "20" },
    })
    if not got then
      return unknown(err)
    end
    local run = M.pick(type(got.data) == "table" and got.data.workflow_runs or nil, cfg.workflow)
    if not run then
      return { state = "unknown" }
    end
    if not RED[run.conclusion] then
      return { state = "green" }
    end
    local sha = type(run.head_sha) == "string" and run.head_sha:sub(1, 12) or "?"
    local jobs_text = ""
    local jgot = github.request_blocking(("%s/%d/jobs"):format(base, run.id), {
      token = token,
      transport = M.deps.transport,
      timeout_ms = M.JOBS_MS,
      query = { filter = "latest", per_page = "100" },
    })
    if jgot and type(jgot.data) == "table" then
      local names, count = M.red_jobs(jgot.data.jobs)
      if count > 0 then
        jobs_text = (", red: %s%s"):format(
          table.concat(names, ", "),
          count > #names and (" (+%d)"):format(count - #names) or ""
        )
      end
    end
    local refuse = mode == "refuse"
    local lines = {
      ("%s is red already: run %d on %s (%s)%s"):format(
        prefix,
        run.id,
        sha,
        clean(run.conclusion, 40),
        jobs_text
      ),
      "  " .. clean(run.html_url, 300),
    }
    if refuse then
      lines[#lines + 1] = ('  push refused (ci_remote.main_red = "refuse" in .testing.lua): fix origin/%s first'):format(
        cfg.branch
      )
    else
      lines[#lines + 1] = "  the push goes on; is it your commit that is red, or was it red before?"
    end
    return { state = "red", line = table.concat(lines, "\n"), refuse = refuse }
  end)
  if ok then
    return res
  end
  return {
    state = "unknown",
    line = "pre-push: CI of origin/main not asked (internal error); the push goes on",
  }
end

return M
