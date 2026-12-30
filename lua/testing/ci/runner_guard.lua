---@module 'testing.ci.runner_guard'
---@brief Protection of the local self-hosted runner from foreign code: the job-started hook and the list of reviewed commits.
---@description
--- ```
--- testing ci runner-guard check                     (the hook: decides from GITHUB_*; exit 0 = run, 1 = refuse)
--- testing ci runner-guard install|remove|status [--runners=<dir>]
--- testing ci trust [<owner/repo>] [<sha>] [--show] [--note=<text>] [--runners=<dir>]
--- testing ci trust --list | --revoke [<owner/repo>] [<sha>] | --mode=auto|always|off|solo [<owner/repo>|--all]
--- ```
---
--- A runner executes what a job says with the rights of its user. Foreign code reaches it by a pull request that
--- changes the workflow, and by a push to the default branch after a merge (specs, `.testing.lua` and scripts run
--- then). A check inside the workflow or `scripts/ci.sh` is no barrier, the change can edit it. So the check lives on
--- the machine of the runner: the runner starts `ACTIONS_RUNNER_HOOK_JOB_STARTED` before each job, and a non-zero
--- exit cancels the job. The hook script (`<runners>/_guard/job-started.ps1`, outside every work folder) only calls
--- `testing ci runner-guard check`; the rules are here, so a spec can run them.
---
--- Rules, in this order (`decide`):
---   1. mode `off` for the repository: run (`solo` behaves as `auto` here and below, except that rules 5 and 6 are
---      skipped while nobody but the owner collaborates, contributes or opens a pull request; see `M.solo_clear`)
---   2. event `pull_request` / `pull_request_target`: refuse (their code is never trusted)
---   3. actor or triggering actor is not the owner of the repository (the maintainer): refuse
---   4. repository private (and mode not `always`): run
---   5. the commit (`GITHUB_SHA`) is on the list of reviewed commits: run
---   6. every commit since a reviewed ancestor carries an SSH signature by a key of the device registry
---      (`$TESTING_ALLOWED_SIGNERS`, else `<runners>/allowed_signers`): run, and the commit goes on the list;
---      else refuse and name `testing ci trust`
---
--- Review is per commit id, never per author (the author field is free text). The list is
--- `<runners>/reviewed.json`, read as untrusted data: a file that is not ours is an empty list (nothing is trusted
--- from it), never an error that lets a job through. Anything that cannot be decided (no `GITHUB_*` variables, no
--- `gh`) refuses.
---
--- Limit: this stops foreign code the maintainer did not release. It does not stop code the maintainer
--- released after a careless review, and not an attacker who can already write to the runner folder.

local testing_paths = require("testing.paths")
local M = {}

M.VERSION = 1
M.MAX_BYTES = 1024 * 1024
M.MAX_SHAS = 50
M.MAX_REPOS = 200
M.HOOK_VAR = "ACTIONS_RUNNER_HOOK_JOB_STARTED"
M.ENV_ROOT = "TESTING_RUNNER_ROOT"
M.ENV_SIGNERS = "TESTING_ALLOWED_SIGNERS"
M.MAX_SIGNERS_BYTES = 64 * 1024
M.MAX_SIGNED = 250 -- the compare API lists at most 250 commits without paging
M.MAX_LISTED = 30 -- `ci trust` asks GitHub for the files of at most so many commits, one request each
M.MAX_BASES = 3
M.MODES = { auto = true, always = true, off = true, solo = true }
M.DEFAULT_MODE = "solo" -- a repository without an entry: the owner alone needs no release (see `solo_clear`)
M.SOLO_TTL_S = 600 -- the most a run's jobs share one answer "no other party" (they start within seconds)
M.SOLO_PAGE = 100 -- the entries of one page the detection asks for
M.SOLO_PAGES = 10 -- the most pages of one list it reads; a longer list is "unknown" (the guard stays on)
M.EVENTS =
  { push = true, workflow_dispatch = true, workflow_run = true, schedule = true, release = true }

M.USAGE = table.concat({
  "usage: testing ci runner-guard check",
  "       testing ci runner-guard install|remove|status [--runners=<dir>]",
  "       testing ci runner-guard solo-ignore list | add <login> | remove <login> [--runners=<dir>]",
  "       testing ci runner-guard solo-check <owner/repo> [--json] [--runners=<dir>]   (a look, writes nothing)",
  "       testing ci trust [<owner/repo>] [<sha>] [--show] [--note=<text>] [--runners=<dir>]",
  "       testing ci trust --pushed   (the pre-push hook: git's lines on stdin; own local commits only)",
  "       testing ci trust --list | --revoke [<owner/repo>] [<sha>] | --mode=auto|always|off|solo [<owner/repo>|--all]",
  "  The runner folder is $TESTING_RUNNER_ROOT, else `actions-runners` in your home folder (docs/RUNNER-GUARD.md).",
}, "\n")

local uv = vim.uv or vim.loop

---@class Testing.RunnerGuard.Ctx A seam for specs; the CLI passes none.
---@field env? table<string, string|nil>
---@field gh? fun(args: string[]): string|nil, string|nil
---@field now? integer
---@field root? string
---@field nvim? string
---@field script? string
---@field ssh_keygen? string

---The variables this module reads, by literal names (a computed name makes a spec that loads the module
---unkeyable for the result cache).
---@return table<string, string|nil>
local function real_env()
  return {
    GITHUB_EVENT_NAME = os.getenv("GITHUB_EVENT_NAME"),
    GITHUB_ACTOR = os.getenv("GITHUB_ACTOR"),
    GITHUB_TRIGGERING_ACTOR = os.getenv("GITHUB_TRIGGERING_ACTOR"),
    GITHUB_REPOSITORY = os.getenv("GITHUB_REPOSITORY"),
    GITHUB_REPOSITORY_OWNER = os.getenv("GITHUB_REPOSITORY_OWNER"),
    GITHUB_SHA = os.getenv("GITHUB_SHA"),
    GITHUB_RUN_ID = os.getenv("GITHUB_RUN_ID"),
    GITHUB_RUN_ATTEMPT = os.getenv("GITHUB_RUN_ATTEMPT"),
    TESTING_RUNNER_ROOT = os.getenv("TESTING_RUNNER_ROOT"),
    TESTING_ALLOWED_SIGNERS = os.getenv("TESTING_ALLOWED_SIGNERS"),
    USERPROFILE = os.getenv("USERPROFILE"),
    HOME = os.getenv("HOME"),
  }
end

---@param ctx? Testing.RunnerGuard.Ctx
---@param name string
---@return string|nil
local function read_var(ctx, name)
  return (ctx and ctx.env or real_env())[name]
end

---The folder of the runners (one sub folder per repository).
---@param ctx? Testing.RunnerGuard.Ctx
---@param given? string `--runners=`
---@return string
function M.root(ctx, given)
  local r = given or (ctx and ctx.root) or read_var(ctx, M.ENV_ROOT)
  if not r or r == "" then
    local home = read_var(ctx, "USERPROFILE") or read_var(ctx, "HOME") or vim.fn.expand("~")
    r = home .. "/actions-runners"
  end
  return (vim.fs.normalize(r, { expand_env = true }):gsub("/+$", ""))
end

---@param root string
---@return string
function M.store_path(root)
  return root .. "/reviewed.json"
end

---@param s any
---@return boolean
local function is_sha(s)
  return type(s) == "string" and #s == 40 and s:match("^%x+$") ~= nil and s:lower() == s
end

---@param s any
---@return string|nil
local function repo_key(s)
  -- GitHub: an owner is alphanumeric with hyphens; a name may hold dots but is never `.` or `..` (they would
  -- walk out of `repos/<owner>/<name>` in an API path)
  if type(s) ~= "string" or #s > 140 then
    return nil
  end
  local owner, name = s:match("^(%w[%w%-]*)/([%w%-_.]+)$")
  if not owner or name == "." or name == ".." then
    return nil
  end
  return s:lower()
end
M.repo_key = repo_key

---@class Testing.RunnerGuard.Entry
---@field mode string auto|always|off|solo
---@field shas { sha: string, at: integer, note?: string }[]
---@field flipped? string why `solo` turned into `auto` by itself (a foreign party was found)

-- the labels of `solo_sources` in a recorded `flipped`, and the word a document has for each
local FOUND_AS = {
  { "^collaborator ", "collaborator" },
  { "^contributor ", "contributor" },
  { "^pull request by ", "pull_request" },
}

---@class Testing.RunnerGuard.SoloEnd
---@field by string[] What was found: `collaborator`, `contributor`, `pull_request`, each once; empty: not told.
---@field day string|nil `YYYY-MM-DD` (UTC).

---Why solo mode ended by itself, without the accounts the list names: only the known words and the day leave it.
---@param flipped string|nil the `flipped` of an entry
---@return Testing.RunnerGuard.SoloEnd|nil
function M.solo_end(flipped)
  if not flipped then
    return nil
  end
  local by, seen = {}, {}
  for _, part in ipairs(vim.split(flipped, ", ", { plain = true })) do
    for _, as in ipairs(FOUND_AS) do
      if part:find(as[1]) and not seen[as[2]] then
        seen[as[2]] = true
        by[#by + 1] = as[2]
      end
    end
  end
  return { by = by, day = flipped:match("%((%d%d%d%d%-%d%d%-%d%d)%)$") }
end

---Read the list. Never raises. `keep`: the file may hold more than this reader sees, so a writer must not replace it.
---@param path string
---@return table<string, Testing.RunnerGuard.Entry> repos
---@return string|nil note
---@return boolean|nil keep
function M.read(path)
  local st = uv.fs_stat(path)
  if not st then
    return {}, nil
  end
  if st.type ~= "file" or st.size > M.MAX_BYTES then
    return {},
      ("%s is not a regular file or larger than %d bytes: nothing is trusted from it"):format(
        path,
        M.MAX_BYTES
      ),
      true
  end
  local text, rerr = require("lib.nvim.fs.read")(path)
  if not text then
    return {}, ("%s cannot be read: %s"):format(path, tostring(rerr)), true
  end
  local ok, doc = pcall(require("lib.nvim.json").decode, text)
  if not ok or type(doc) ~= "table" or doc.v ~= M.VERSION or type(doc.repos) ~= "table" then
    return {},
      ("%s is not a list of version %d: nothing is trusted from it"):format(path, M.VERSION),
      ok and type(doc) == "table"
  end
  local out, n, truncated = {}, 0, false
  for k, e in pairs(doc.repos) do
    local key = repo_key(k)
    if key and type(e) == "table" and n >= M.MAX_REPOS then
      truncated = true
    elseif key and type(e) == "table" then
      local entry = { mode = M.MODES[e.mode] and e.mode or "auto", shas = {} }
      if type(e.flipped) == "string" then
        entry.flipped = e.flipped:gsub("%c", " "):sub(1, 300)
      end
      if type(e.shas) == "table" then
        for _, s in ipairs(e.shas) do
          if type(s) == "table" and is_sha(s.sha) and #entry.shas >= M.MAX_SHAS then
            truncated = true
          elseif type(s) == "table" and is_sha(s.sha) then
            local at = type(s.at) == "number"
                and s.at == s.at
                and s.at >= 0
                and s.at < 9e15
                and math.floor(s.at)
              or 0
            local note = type(s.note) == "string" and s.note:sub(1, 200):gsub("%c", " ") or nil
            entry.shas[#entry.shas + 1] = { sha = s.sha, at = at, note = note }
          end
        end
      end
      out[key] = entry
      n = n + 1
    end
  end
  if truncated then
    -- a writer would drop the rest for good
    return out,
      ("%s holds more than %d repositories or %d commits per repository: the rest is ignored"):format(
        path,
        M.MAX_REPOS,
        M.MAX_SHAS
      ),
      true
  end
  return out, nil
end

---@param path string
---@param fn fun(repos: table<string, Testing.RunnerGuard.Entry>)
---@return boolean ok
---@return string|nil err
local function update(path, fn)
  local repos, note, keep = M.read(path)
  if keep then
    return false, note .. "; it is left as it is (move it away to start a new list)"
  end
  fn(repos)
  local text, eerr = require("lib.nvim.json").encode({ v = M.VERSION, repos = repos })
  if not text then
    return false, "cannot encode the list: " .. tostring(eerr)
  end
  local ok, werr = require("lib.nvim.fs.write.atomic")(path, text, { mkdirp = true })
  if not ok then
    return false, ("cannot write %s: %s"):format(path, tostring(werr))
  end
  return true
end

-- --------------------------------------------------------------------------------------------------- the decision

---@class Testing.RunnerGuard.Facts
---@field event? string
---@field actor? string
---@field triggering_actor? string
---@field repo? string `owner/name`
---@field owner? string
---@field sha? string
---@field is_private? boolean|nil nil: unknown (treated as public)
---@field entry? Testing.RunnerGuard.Entry
---@field solo? fun(): boolean|nil, string, boolean|nil `solo` mode: is the owner alone (true), is somebody else here (false) or is it unknown (nil)? then the signals or the failure, and whether the answer came from the cache. Asked lazily, only when nothing else decided
---@field solo_found? string set by `decide`: the signals of a foreign party, when it found one (a writer records it)

---@param s string|nil
---@return string
local function lc(s)
  return (s or ""):lower()
end

---Why the hook refused a job, as the one word it writes into the job's log (`M.why_line`): what `testing ci remote`
---reads there and hands on. A fixed set, so that no text of a log travels into a contract.
---   no_facts      the hook got no GITHUB_* to decide on
---   pull_request  the event is a pull request: its code never runs here
---   event         an event this runner does not take
---   actor         the actor or the triggering actor is not the maintainer
---   unreviewed    the commit is not on the list and no signature released it: a release helps
---   no_answer     GitHub did not answer the question about the signatures: a re-run helps, a release does not
---@type table<string, true>
M.WHY = {
  no_facts = true,
  pull_request = true,
  event = true,
  actor = true,
  unreviewed = true,
  no_answer = true,
}

---The marker of the line that names the word.
M.WHY_MARK = "runner-guard: refused-because: "

---The line of the job's log that names why the job was refused.
---@param why string|nil A word of `M.WHY`; anything else is written as `other`.
---@return string
function M.why_line(why)
  return M.WHY_MARK .. ((why and M.WHY[why]) and why or "other")
end

---Pure decision.
---@param f Testing.RunnerGuard.Facts
---@return boolean run
---@return string reason
---@return string|nil why For a refusal, a word of `M.WHY`; `unreviewed`: only the list was missing (rule 6 may still
---release it)
function M.decide(f)
  local mode = f.entry and f.entry.mode or "auto"
  if mode == "off" then
    return true, "guard is off for this repository"
  end
  if
    (f.event or "") == ""
    or (f.repo or "") == ""
    or (f.sha or "") == ""
    or (f.actor or "") == ""
  then
    return false,
      "the hook got no GITHUB_EVENT_NAME / GITHUB_REPOSITORY / GITHUB_SHA / GITHUB_ACTOR: nothing to decide on",
      "no_facts"
  end
  if f.event == "pull_request" or f.event == "pull_request_target" then
    return false,
      ("event %s: the code of a pull request never runs on this runner"):format(f.event),
      "pull_request"
  end
  -- an allowlist: events that run the code of a ref the maintainer pushed or chose (pull_request_review and
  -- the like run the merge ref of a pull request)
  if not M.EVENTS[f.event] then
    return false,
      ("event %s is not one this runner takes (push, workflow_dispatch, workflow_run, schedule, release)"):format(
        f.event
      ),
      "event"
  end
  local owner = lc(f.owner ~= "" and f.owner or (f.repo or ""):match("^([^/]+)/"))
  if lc(f.actor) ~= owner then
    return false, ("actor %s is not the maintainer (%s)"):format(f.actor, owner), "actor"
  end
  if f.triggering_actor and f.triggering_actor ~= "" and lc(f.triggering_actor) ~= owner then
    return false,
      ("triggering actor %s is not the maintainer (%s)"):format(f.triggering_actor, owner),
      "actor"
  end
  if f.is_private == true and mode ~= "always" then
    return true, "private repository, maintainer"
  end
  for _, s in ipairs(f.entry and f.entry.shas or {}) do
    if s.sha == lc(f.sha) then
      return true, "commit " .. f.sha:sub(1, 12) .. " is on the list of reviewed commits"
    end
  end
  local solo_note = ""
  if mode == "solo" and f.solo then
    -- rules 2, 2b and 3 are behind us: a pull request or a foreign actor never got here. Alone, the owner's own
    -- commits are the owner's code; with a foreign party (or no answer) the guard is on as in `auto`
    local clear, detail = f.solo()
    if clear == true then
      return true, "solo: the owner is the only contributor (" .. tostring(detail) .. ")"
    end
    if clear == false then
      f.solo_found = tostring(detail)
    end
    solo_note = ("solo mode is not in force (%s); "):format(tostring(detail))
  end
  return false,
    solo_note
      .. ("commit %s of %s is not reviewed (unreviewed commits since the last release)"):format(
        f.sha:sub(1, 12),
        f.repo
      ),
    "unreviewed"
end

local GH_TIMEOUT_MS = 30000
-- a machine at 100 % CPU (several suites at once) lets `gh` run out of its first wait although GitHub answers:
-- one more start with a longer wait before the caller is told "has no commit"
local GH_RETRY_TIMEOUT_MS = 90000

---One start of `gh`.
---@param args string[]
---@param ms integer
---@return vim.SystemCompleted|nil r
---@return string|nil err
local function gh_once(args, ms)
  local ok, proc = pcall(require("testing.start"), vim.list_extend({ "gh" }, args), { text = true })
  if not ok then
    return nil, "gh cannot be started: " .. tostring(proc)
  end
  ---@cast proc vim.SystemObj
  return proc:wait(ms)
end

---@param ctx? Testing.RunnerGuard.Ctx
---@param args string[]
---@return string|nil out
---@return string|nil err
local function gh(ctx, args)
  if ctx and ctx.gh then
    return ctx.gh(args)
  end
  local r, serr = gh_once(args, GH_TIMEOUT_MS)
  local timed_out = r ~= nil and r.code == 124 and (r.stderr or ""):match("%S") == nil
  if timed_out then
    r, serr = gh_once(args, GH_RETRY_TIMEOUT_MS)
  end
  if not r then
    return nil, serr
  end
  if r.code ~= 0 then
    -- a timeout (code 124) or a silent failure has no stderr: the reason is never empty
    local why = (r.stderr or ""):gsub("%s+$", ""):sub(1, 300)
    if why == "" then
      if r.code == 124 then
        why = timed_out
            and ("gh timed out after %d s and again after %d s"):format(
              GH_TIMEOUT_MS / 1000,
              GH_RETRY_TIMEOUT_MS / 1000
            )
          or ("gh timed out after %d s"):format(GH_TIMEOUT_MS / 1000)
      else
        why = ("gh exited %s without a message"):format(tostring(r.code))
      end
    end
    return nil, why
  end
  return r.stdout or ""
end

---Why a `gh` call gave no usable answer: never empty (an empty `err` is what a timeout or a silent exit leaves,
---an answer that is no commit id is quoted).
---@param raw string|nil The answer, when there was one.
---@param err string|nil
---@return string
function M.gh_reason(raw, err)
  local text = M.clean(err, 300)
  if text ~= "" then
    return text
  end
  if raw ~= nil and raw:gsub("%s+", "") ~= "" then
    return ("the answer is not what was expected: %s"):format(M.clean(raw, 80))
  end
  return raw == nil and "gh gave no answer and no reason" or "gh gave an empty answer"
end

-- --------------------------------------------------------------------------------------------------- signed commits

---The device registry (an `allowed_signers` file of ssh-keygen), or nil when there is none.
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string
---@return string|nil path
---@return string|nil note why a registry that is named cannot be used
function M.signers_path(ctx, root)
  local given = read_var(ctx, M.ENV_SIGNERS)
  local path = (given and given ~= "") and vim.fs.normalize(given, { expand_env = true })
    or (root .. "/allowed_signers")
  local st = uv.fs_stat(path)
  if not st then
    return nil, (given and given ~= "") and (path .. " does not exist") or nil
  end
  if st.type ~= "file" or st.size == 0 or st.size > M.MAX_SIGNERS_BYTES then
    return nil, ("%s is not a regular file of 1 to %d bytes"):format(path, M.MAX_SIGNERS_BYTES)
  end
  return path
end

---@param ctx? Testing.RunnerGuard.Ctx
---@return string|nil
local function keygen(ctx)
  if ctx and ctx.ssh_keygen then
    return ctx.ssh_keygen
  end
  -- PATH only (Windows has its OpenSSH in the system PATH): a fixed path here would be a file outside the
  -- project that the result cache cannot key
  local p = vim.fn.exepath(require("testing.start_argv")({ "ssh-keygen" })[1])
  return p ~= "" and p or nil
end

---@param cmd string[]
---@param stdin? string
---@return integer code
---@return string stdout
local function exec(cmd, stdin)
  local ok, proc = pcall(require("testing.start"), cmd, { text = true, stdin = stdin })
  if not ok then
    return -1, ""
  end
  ---@cast proc vim.SystemObj
  local r = proc:wait(15000)
  return r.code, r.stdout or ""
end

---Check one SSH signature of git (namespace `git`) against the registry.
---@param kg string ssh-keygen
---@param signers string the registry
---@param payload string the signed text (the commit object without its signature)
---@param signature string the armored SSH signature
---@return string|nil principal the first principal of the registry line whose key signed, nil: not valid
function M.verify_signature(kg, signers, payload, signature)
  local sig = vim.fn.tempname()
  local f = io.open(sig, "wb")
  if not f then
    return nil
  end
  f:write(signature)
  f:close()
  local principal
  local code, out = exec({ kg, "-Y", "find-principals", "-s", sig, "-f", signers })
  local first = code == 0 and out:match("^%s*([^\r\n]+)") or nil
  if first then
    -- find-principals only matches the key; verify checks the signature over the payload
    local vcode =
      exec({ kg, "-Y", "verify", "-f", signers, "-I", first, "-n", "git", "-s", sig }, payload)
    principal = vcode == 0 and first or nil
  end
  pcall(uv.fs_unlink, sig)
  return principal
end

local SSH_ARMOR = "-----BEGIN SSH SIGNATURE-----"

---Why a request to GitHub failed, said for a person: the error and, for an exhausted rate limit (HTTP 403 or 429, or
---the words "rate limit"), how long until it resets (`rate_limit` itself does not count against it).
---@param ctx? Testing.RunnerGuard.Ctx
---@param err string|nil
---@return string
local function query_failure(ctx, err)
  local text = tostring(err or "no answer"):gsub("%c", " "):sub(1, 200)
  local lower = text:lower()
  if
    lower:find("rate limit", 1, true)
    or text:find("HTTP 403", 1, true)
    or text:find("HTTP 429", 1, true)
  then
    local out = gh(ctx, { "api", "rate_limit", "--jq", ".resources.core.reset" })
    local reset = tonumber(out and out:match("%d+"))
    if reset then
      local left = math.max(0, reset - ((ctx and ctx.now) or os.time()))
      text = ("%s; the rate limit resets in %d min"):format(text, math.ceil(left / 60))
    end
  end
  return text
end

---Who of the device registry signed a commit, as the compare API lists it.
---@param c any
---@param kg string ssh-keygen
---@param signers string the registry
---@return string|nil who
---@return string|nil why there is none
local function commit_signer(c, kg, signers)
  local id = type(c) == "table" and type(c.sha) == "string" and c.sha:sub(1, 12) or "?"
  local v = type(c) == "table" and type(c.commit) == "table" and c.commit.verification or nil
  local sig = type(v) == "table" and v.signature or nil
  local payload = type(v) == "table" and v.payload or nil
  if type(sig) ~= "string" or type(payload) ~= "string" or sig:sub(1, #SSH_ARMOR) ~= SSH_ARMOR then
    return nil, ("commit %s has no SSH signature"):format(id)
  end
  if #payload > M.MAX_BYTES or #sig > 16 * 1024 then
    return nil, ("commit %s: signature or payload too large"):format(id)
  end
  local who = M.verify_signature(kg, signers, payload, sig)
  if not who then
    return nil, ("commit %s is not signed by a key of the device registry"):format(id)
  end
  return who
end

---Rule 6: may `sha` run because every commit it adds to a reviewed ancestor is signed by a registered device?
---@param repo string `owner/name`
---@param sha string
---@param entry Testing.RunnerGuard.Entry|nil
---@param signers string the registry
---@param ctx? Testing.RunnerGuard.Ctx
---@return boolean ok
---@return string why the signers when ok, else the reason
---@return boolean|nil failed true: GitHub gave no answer (rate limit, network), not "no ancestor"
function M.signed_release(repo, sha, entry, signers, ctx)
  local kg = keygen(ctx)
  if not kg then
    return false, "no ssh-keygen to check signatures"
  end
  local shas = entry and entry.shas or {}
  if #shas == 0 then
    return false, "no reviewed commit to start from (release one with testing ci trust)"
  end
  local doc, tried, failed = nil, 0, nil
  for i = #shas, 1, -1 do
    if tried >= M.MAX_BASES then
      break
    end
    tried = tried + 1
    local text, err =
      gh(ctx, { "api", ("repos/%s/compare/%s...%s"):format(repo, shas[i].sha, sha) })
    local ok, d = pcall(vim.json.decode, text or "")
    if ok and type(d) == "table" and d.status == "ahead" then
      doc = d
      break
    elseif not text and not tostring(err):find("HTTP 404", 1, true) then
      -- no answer at all (an exhausted rate limit, the network): that is no "not an ancestor" (a 404 is GitHub's
      -- answer for a commit it does not know or a range without a common ancestor)
      failed = failed or err or "no answer"
    elseif text and not (ok and type(d) == "table" and type(d.status) == "string") then
      failed = failed or "GitHub answered the comparison with no status"
    end
  end
  if not doc and failed then
    return false,
      ("the comparison with GitHub failed (%s): no answer, which says nothing about the history"):format(
        query_failure(ctx, failed)
      ),
      true
  end
  if not doc then
    return false,
      ("none of the last %d reviewed commits is an ancestor of %s"):format(tried, sha:sub(1, 12))
  end
  local commits = type(doc.commits) == "table" and doc.commits or {}
  if #commits == 0 or #commits > M.MAX_SIGNED or doc.total_commits ~= #commits then
    return false,
      ("%s commit(s) since the last reviewed one: more than can be checked (%d)"):format(
        tostring(doc.total_commits),
        M.MAX_SIGNED
      )
  end
  local seen, names = {}, {}
  for _, c in ipairs(commits) do
    local who, why = commit_signer(c, kg, signers)
    if not who then
      return false, tostring(why)
    end
    if not seen[who] then
      seen[who] = true
      names[#names + 1] = who
    end
  end
  return true, table.concat(names, ", "):gsub("%c", " "):sub(1, 120)
end

-- --------------------------------------------------------------------------------------------------- one answer per run

M.SHARE_WAIT_MS = 120000 -- how long a job waits for the job of its run that asks GitHub (3 bases, 30 s each, slack)
M.SHARE_POLL_MS = 200
M.SHARE_KEEP_S = 2 * 86400 -- answers of older runs are removed

---Remove the answers and locks of runs older than `M.SHARE_KEEP_S` (best effort).
---@param dir string
local function prune_answers(dir)
  local now = os.time()
  for name, kind in testing_paths.dir(dir) do
    local path = dir .. "/" .. name
    local st = kind == "file" and uv.fs_stat(path) or nil
    if st and now - st.mtime.sec > M.SHARE_KEEP_S then
      os.remove(path)
    end
  end
end

---Rule 6 once per run: the jobs of one run (`GITHUB_RUN_ID`, `GITHUB_SHA`) start at the same time and would each ask
---GitHub the same comparison (six jobs of a run, three sessions beside them: the rate limit ran dry on 2026-11-14 and
---every job was refused). The first job takes `<root>/_answers/<run>-<attempt>-<sha>.lock` and asks, then writes the answer
---next to it; the others wait for that answer (at most `M.SHARE_WAIT_MS`, then they ask themselves). A lock older than
---the wait is a job that died: it is taken over. The answer is read as untrusted data like the list (whoever can
---write the runner folder can write the list too). Without a run id each job asks for itself. The attempt
---(`GITHUB_RUN_ATTEMPT`) is part of the key: a re-run (`gh run rerun --failed`, the advice after a failed query)
---keeps the run id and must ask again, not read the refusal of the attempt before.
---@param repo string
---@param sha string
---@param entry Testing.RunnerGuard.Entry|nil
---@param signers string
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string
---@return boolean ok
---@return string why
---@return boolean|nil failed
function M.shared_release(repo, sha, entry, signers, ctx, root)
  local run_id = read_var(ctx, "GITHUB_RUN_ID")
  if not (run_id and #run_id <= 20 and run_id:match("^%d+$")) then
    return M.signed_release(repo, sha, entry, signers, ctx)
  end
  local attempt = read_var(ctx, "GITHUB_RUN_ATTEMPT")
  attempt = (attempt and #attempt <= 10 and attempt:match("^%d+$")) and attempt or "1"
  local dir = root .. "/_answers"
  -- the jobs of a run start together: another hook may make the folder in the same moment, which `mkdir()` reports as
  -- E739 on macOS. Made or there is all that counts; else each job asks for itself.
  pcall(vim.fn.mkdir, root, "p")
  uv.fs_mkdir(dir, 448)
  local made = uv.fs_stat(dir)
  if not (made and made.type == "directory") then
    return M.signed_release(repo, sha, entry, signers, ctx)
  end
  local base = ("%s/%s-%s-%s"):format(dir, run_id, attempt, sha)
  local answer_path, lock_path = base .. ".json", base .. ".lock"
  local function read_answer()
    local f = io.open(answer_path, "rb")
    if not f then
      return nil
    end
    local text = f:read(4096)
    f:close()
    local ok, d = pcall(vim.json.decode, text or "")
    if ok and type(d) == "table" and type(d.good) == "boolean" and type(d.why) == "string" then
      return d.good, (d.why:gsub("%c", " "):sub(1, 400)), d.failed == true or nil
    end
  end
  local deadline = uv.hrtime() + M.SHARE_WAIT_MS * 1e6
  while true do
    local good, why, failed = read_answer()
    if good ~= nil then
      -- read_answer gives a reason with every answer
      ---@cast why string
      return good, why, failed
    end
    local fd = uv.fs_open(lock_path, "wx", 420)
    if fd then
      uv.fs_close(fd)
      -- the job that asked may have written its answer and freed the lock between the look above and this lock: the
      -- lock is then free, but the answer is there; without this look a second job asked GitHub (hosted ubuntu,
      -- 2026-12-07: "six jobs of one run ask GitHub once: expected 1, got 2")
      good, why, failed = read_answer()
      if good ~= nil then
        os.remove(lock_path)
        ---@cast why string
        return good, why, failed
      end
      good, why, failed = M.signed_release(repo, sha, entry, signers, ctx)
      local text = vim.json.encode({ good = good, why = why, failed = failed == true })
      require("lib.nvim.fs.write.atomic")(answer_path, text, { mkdirp = true })
      os.remove(lock_path)
      pcall(prune_answers, dir)
      return good, why, failed
    end
    local st = uv.fs_stat(lock_path)
    if st and os.time() - st.mtime.sec > M.SHARE_WAIT_MS / 1000 then
      os.remove(lock_path) -- its job died while it asked: take the lock over
    elseif uv.hrtime() >= deadline then
      return M.signed_release(repo, sha, entry, signers, ctx)
    else
      uv.sleep(M.SHARE_POLL_MS)
    end
  end
end

-- --------------------------------------------------------------------------------------------------- working alone

---@param root string
---@param key string `owner/name`, lower case
---@return string
local function solo_cache_path(root, key)
  return root .. "/_solo/" .. key:gsub("/", "__") .. ".json"
end

M.SOLO_IGNORE_FILE = "solo_ignore"
M.MAX_IGNORE = 100

---A GitHub login as the ignore list takes it: letters, digits and hyphens, or a bot (`name[bot]`).
---@param s any
---@return boolean
function M.valid_login(s)
  return type(s) == "string"
    and #s <= 100
    and (s:match("^%w[%w%-]*$") ~= nil or s:match("^%w[%w%-]*%[bot%]$") ~= nil)
end

---The accounts the owner said are not "somebody else" (`<runners>/solo_ignore`, one login per line, `#` starts a
---comment). Read as untrusted data: a line that is no login is skipped, at most `M.MAX_IGNORE` count.
---@param root string
---@return table<string, true> set
---@return string[] list in file order
function M.solo_ignore(root)
  local set, list = {}, {}
  local fh = io.open(root .. "/" .. M.SOLO_IGNORE_FILE, "rb")
  if not fh then
    return set, list
  end
  local text = fh:read(8192)
  fh:close()
  for line in (text or ""):gmatch("[^\r\n]+") do
    local name = vim.trim((line:gsub("#.*$", ""))):lower()
    if M.valid_login(name) and not set[name] and #list < M.MAX_IGNORE then
      set[name] = true
      list[#list + 1] = name
    end
  end
  return set, list
end

---The logins one `gh api ... --jq` call printed, lower case, or nil and why it failed.
---@param ctx? Testing.RunnerGuard.Ctx
---@param endpoint string
---@param jq string
---@return string[]|nil logins
---@return string|nil err
---@return integer|nil entries the lines printed (one per entry of the page, also those without a login)
local function logins(ctx, endpoint, jq)
  local out, err = gh(ctx, { "api", endpoint, "--jq", jq })
  if not out then
    return nil, query_failure(ctx, err)
  end
  local list, n = {}, 0
  for line in out:gmatch("[^\r\n]+") do
    n = n + 1 -- every entry prints one line (`null` for a missing login), so `n` is the size of the page
    local name = vim.trim(line):lower()
    if name ~= "" and name ~= "null" and #name <= 100 then
      list[#list + 1] = name
    end
  end
  return list, nil, n
end

---All the logins of a list GitHub hands out in pages of `M.SOLO_PAGE`: page after page until one is short. A list that
---fills `M.SOLO_PAGES` pages is not read to its end, so it gives nil (unknown): a foreign account may sit beyond.
---@param ctx? Testing.RunnerGuard.Ctx
---@param endpoint string with a query (`?per_page=...`)
---@param jq string
---@return string[]|nil logins
---@return string|nil err
local function all_logins(ctx, endpoint, jq)
  local all = {}
  for page = 1, M.SOLO_PAGES do
    local list, err, n = logins(ctx, endpoint .. (page > 1 and ("&page=" .. page) or ""), jq)
    if not list then
      return nil, err
    end
    vim.list_extend(all, list)
    if n < M.SOLO_PAGE then
      return all
    end
  end
  return nil, ("more than %d entries, not read to the end"):format(M.SOLO_PAGE * M.SOLO_PAGES)
end

---The three lists `solo` mode asks GitHub for, each read to its end: `{ label, logins }` per source, or nil and why one
---failed. The one place that knows the questions: `solo_clear` (the hook, which records) and `solo_survey` (a look, which
---never writes) both read them here.
---@param repo string `owner/name`
---@param ctx? Testing.RunnerGuard.Ctx
---@return { label: string, logins: string[] }[]|nil
---@return string|nil err
local function solo_sources(repo, ctx)
  local per = "?per_page=" .. M.SOLO_PAGE
  local sources = {
    { "collaborator", ("repos/%s/collaborators%s"):format(repo, per), ".[].login" },
    { "contributor", ("repos/%s/contributors%s"):format(repo, per), ".[].login" },
    {
      "pull request by",
      ("repos/%s/pulls%s&state=all"):format(repo, per),
      ".[].user.login",
    },
  }
  local out = {}
  for _, s in ipairs(sources) do
    local list, err = all_logins(ctx, s[2], s[3])
    if not list then
      return nil, ("%s: %s"):format(s[1], err)
    end
    out[#out + 1] = { label = s[1], logins = list }
  end
  return out
end

---`solo` mode: is the owner the only party of the repository? "Somebody else" is any other account that is a
---collaborator, a contributor (bots too: their commits are not the owner's code) or the author of a pull request,
---read page by page (`all_logins`; a list longer than `M.SOLO_PAGES` pages is unknown). An account the owner put
---on the ignore list (`M.solo_ignore`, e.g. the account Claude's commits are linked to) does not count. Commits whose
---author GitHub cannot link to any account list nobody.
---Fail closed: a question GitHub does not answer gives `nil` (the guard stays on for that job, but nothing is
---recorded: a rate limit says nothing about the repository). Only "alone" is kept, for the jobs of the same run.
---@param repo string `owner/name`
---@param owner string
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string
---@return boolean|nil alone true: only the owner; false: somebody else; nil: unknown
---@return string detail the signals, or why it is unknown, or what the answer rests on
function M.solo_clear(repo, owner, ctx, root)
  local key = repo_key(repo)
  if not key then
    return nil, "not a repository name"
  end
  owner = lc(owner ~= "" and owner or repo:match("^([^/]+)/"))
  local now = ctx and ctx.now or os.time()
  -- The answer is kept for the jobs of ONE run (a run's jobs start together and would each ask the same three
  -- things), never for the time: a pull request opened and merged within minutes must not be waved through by an
  -- answer from before it. Without a run id nothing is kept.
  local run_id = read_var(ctx, "GITHUB_RUN_ID")
  local attempt = read_var(ctx, "GITHUB_RUN_ATTEMPT")
  local stamp = (run_id and #run_id <= 20 and run_id:match("^%d+$"))
      and ("%s-%s-%s"):format(
        run_id,
        (attempt and #attempt <= 10 and attempt:match("^%d+$")) and attempt or "1",
        lc(read_var(ctx, "GITHUB_SHA"))
      )
    or nil
  local cache = solo_cache_path(root, key)
  local fh = stamp and io.open(cache, "rb")
  if fh then
    local text = fh:read(2048)
    fh:close()
    local ok, d = pcall(vim.json.decode, text or "")
    if
      ok
      and type(d) == "table"
      and d.clear == true
      and d.owner == owner
      and d.run == stamp
      and type(d.at) == "number"
      and now >= d.at
      and now - d.at < M.SOLO_TTL_S
    then
      return true, "asked GitHub for this run " .. (now - d.at) .. " s ago"
    end
  end
  local sources, serr = solo_sources(repo, ctx)
  if not sources then
    return nil, serr or "no answer"
  end
  local found, seen = {}, {}
  local ignored = M.solo_ignore(root)
  for _, s in ipairs(sources) do
    for _, name in ipairs(s.logins) do
      if name ~= owner and not ignored[name] and not seen[s.label .. name] then
        seen[s.label .. name] = true
        found[#found + 1] = ("%s %s"):format(s.label, name)
      end
    end
  end
  if #found > 0 then
    table.sort(found)
    local text = table.concat(vim.list_slice(found, 1, 5), ", "):gsub("%c", " ")
    if #found > 5 then
      text = text .. (" and %d more"):format(#found - 5)
    end
    return false, text
  end
  if stamp then
    require("lib.nvim.fs.write.atomic")(
      cache,
      vim.json.encode({ clear = true, owner = owner, at = now, run = stamp }),
      { mkdirp = true }
    )
    pcall(prune_answers, vim.fs.dirname(cache))
  end
  return true, "no other collaborator, contributor or pull request author"
end

M.SOLO_CHECK_SCHEMA = "testing-solo-check/1"

---What the solo detection finds for a repository, as a look: every account of the three lists with the lists it came
---from, which ones the ignore list takes out, and what the guard would do. It asks GitHub the same three questions as
---`solo_clear` and writes NOTHING: no answer for the run (`_solo/`), no `reviewed.json`, no flip to `auto`.
---@param repo string `owner/name`
---@param owner? string The repository's owner (default: the part of `repo` before the slash).
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string The runner folder (only its ignore list is read).
---@return table|nil doc `testing-solo-check/1`
---@return string|nil err Why GitHub gave no answer (the verdict would be `unknown`).
function M.solo_survey(repo, owner, ctx, root)
  local key = repo_key(repo)
  if not key then
    return nil, "not a repository name"
  end
  owner = lc(owner and owner ~= "" and owner or repo:match("^([^/]+)/"))
  local sources, err = solo_sources(repo, ctx)
  if not sources then
    return nil, err
  end
  local ignored = M.solo_ignore(root)
  local by, order = {}, {}
  for _, src in ipairs(sources) do
    for _, name in ipairs(src.logins) do
      if name ~= owner then
        local a = by[name]
        if not a then
          a = { login = name, from = {}, ignored = ignored[name] == true }
          by[name] = a
          order[#order + 1] = a
        end
        if not vim.tbl_contains(a.from, src.label) then
          a.from[#a.from + 1] = src.label
        end
      end
    end
  end
  table.sort(order, function(x, y)
    return x.login < y.login
  end)
  local signals = {}
  for _, a in ipairs(order) do
    if not a.ignored then
      for _, label in ipairs(a.from) do
        signals[#signals + 1] = ("%s %s"):format(label, a.login)
      end
    end
  end
  table.sort(signals)
  return {
    schema = M.SOLO_CHECK_SCHEMA,
    repo = repo,
    owner = owner,
    accounts = order,
    verdict = #signals == 0 and "solo" or "foreign",
    would = #signals == 0 and "solo: runs"
      or ("would end solo mode: %s"):format((table.concat(signals, ", "):gsub("%c", " "))),
  }
end

---`testing ci runner-guard solo-check <owner/repo> [--json] [--runners=<dir>]`: a look at what the solo detection finds,
---which writes nothing (`check` is the hook, it decides AND records). Exit 0 with an answer, 1 without one (GitHub or
---`gh` did not answer: the reason), 2 usage.
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
local function solo_check_cmd(argv, sv, ctx)
  local repo, given, json
  for _, x in ipairs(argv) do
    if x:match("^%-%-runners=") then
      given = x:sub(11)
    elseif x == "--json" then
      json = true
    elseif not repo and not x:match("^%-") then
      repo = x
    else
      sv.err(
        "testing ci runner-guard solo-check: unexpected argument " .. x:sub(1, 40):gsub("%c", "?")
      )
      return 2
    end
  end
  if not repo or not repo_key(repo) then
    sv.err("usage: testing ci runner-guard solo-check <owner/repo> [--json] [--runners=<dir>]")
    return 2
  end
  local doc, err = M.solo_survey(repo, nil, ctx, M.root(ctx, given))
  if not doc then
    sv.err(("testing ci runner-guard solo-check: unknown: %s"):format(tostring(err)))
    return 1
  end
  if json then
    sv.out(vim.json.encode(doc))
    return 0
  end
  sv.out(("%s (owner %s)"):format(doc.repo, doc.owner))
  for _, a in ipairs(doc.accounts) do
    sv.out(
      ("  %s: %s%s"):format(
        a.login,
        table.concat(a.from, ", "),
        a.ignored and " (ignored: on the solo-ignore list)" or ""
      )
    )
  end
  if #doc.accounts == 0 then
    sv.out("  nobody but the owner collaborates, contributes or opened a pull request")
  end
  sv.out(doc.would)
  sv.out("(a look only: nothing was written; `check` is the hook, it records)")
  return 0
end

---@type fun(ctx?: Testing.RunnerGuard.Ctx): string, string
local tools

---`testing ci runner-guard check`: the hook.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
local function check(sv, ctx)
  local repo = read_var(ctx, "GITHUB_REPOSITORY")
  local key = repo_key(repo)
  local facts = {
    event = read_var(ctx, "GITHUB_EVENT_NAME"),
    actor = read_var(ctx, "GITHUB_ACTOR"),
    triggering_actor = read_var(ctx, "GITHUB_TRIGGERING_ACTOR"),
    repo = key and repo or "",
    owner = read_var(ctx, "GITHUB_REPOSITORY_OWNER"),
    sha = read_var(ctx, "GITHUB_SHA"),
  }
  local repos, note = M.read(M.store_path(M.root(ctx)))
  if note then
    sv.err("runner-guard: note: " .. note)
  end
  facts.entry = key and (repos[key] or { mode = M.DEFAULT_MODE, shas = {} }) or nil
  if key and (facts.entry and facts.entry.mode or "auto") ~= "off" then
    local out = gh(ctx, { "api", "repos/" .. repo, "--jq", ".private" })
    local v = out and out:gsub("%s+", "")
    facts.is_private = v == "true" and true or (v == "false" and false or nil)
  end
  if facts.entry and facts.entry.mode == "solo" then
    facts.solo = function()
      return M.solo_clear(facts.repo, facts.owner or "", ctx, M.root(ctx))
    end
  end
  local allowed, reason, why = M.decide(facts)
  if facts.solo_found and key then
    -- somebody else is here: the guard stays on from now on, also when that account is gone again (a person
    -- turns `solo` on again by hand, after looking)
    local found = facts.solo_found
    local done, err = update(M.store_path(M.root(ctx)), function(rs)
      -- a repository without an entry was `solo` by default: it gets one now, as `auto`
      local e = rs[key] or { mode = M.DEFAULT_MODE, shas = {} }
      if e.mode == "solo" then
        rs[key] = e
        e.mode = "auto"
        e.flipped = ("%s (%s)"):format(found, os.date("!%Y-%m-%d", ctx and ctx.now or os.time()))
      end
    end)
    pcall(os.remove, solo_cache_path(M.root(ctx), key))
    sv.err(
      "runner-guard: note: solo mode ended, the guard is on for this repository: "
        .. found
        .. (done and "" or (" (not recorded: " .. tostring(err) .. ")"))
    )
  end
  if allowed then
    sv.out("runner-guard: allowed: " .. reason)
    return 0
  end
  ---@type boolean|nil
  local query_failed = false
  if why == "unreviewed" and key and is_sha(facts.sha:lower()) then
    local root = M.root(ctx)
    local signers, snote = M.signers_path(ctx, root)
    if snote then
      sv.err("runner-guard: note: device registry: " .. snote)
    end
    if signers then
      local sha = facts.sha:lower()
      local good, who
      good, who, query_failed = M.shared_release(facts.repo, sha, facts.entry, signers, ctx, root)
      if good then
        local done, err = update(M.store_path(root), function(rs)
          local e = rs[key] or { mode = M.DEFAULT_MODE, shas = {} }
          rs[key] = e
          -- two jobs of one push (one per system) both release it: one entry
          e.shas = vim.tbl_filter(function(x)
            return x.sha ~= sha
          end, e.shas)
          e.shas[#e.shas + 1] =
            { sha = sha, at = ctx and ctx.now or os.time(), note = "signed: " .. who }
          while #e.shas > M.MAX_SHAS do
            table.remove(e.shas, 1)
          end
        end)
        if not done then
          sv.err("runner-guard: note: not recorded: " .. tostring(err))
        end
        sv.out(
          "runner-guard: allowed: every new commit is signed by a registered device (" .. who .. ")"
        )
        return 0
      end
      reason = reason .. "; not released by signature: " .. who
    end
  end
  sv.err("runner-guard: JOB REFUSED: " .. reason)
  -- the same in one word, for a reader of the log that is a program (`testing ci remote`)
  sv.err(M.why_line(query_failed and "no_answer" or why))
  if query_failed then
    -- a release would not help: the commits may well be signed, GitHub only did not say so
    local run_id = read_var(ctx, "GITHUB_RUN_ID")
    sv.err(
      ("runner-guard: restart the job once GitHub answers again: gh run rerun %s --failed -R %s"):format(
        (run_id and run_id:match("^%d+$")) and run_id or "<run id>",
        repo
      )
    )
  elseif
    facts.sha
    and facts.sha:match("^%x+$")
    and key
    and facts.event ~= "pull_request"
    and facts.event ~= "pull_request_target"
  then
    -- the short form first; then, for a machine without `testing` on the PATH, the call that works from anywhere.
    -- A path with a blank is quoted; PowerShell then needs a leading `&` before the quoted program, said in the line.
    local nvim, script = tools(ctx)
    local function arg(p)
      return p:find("[%s]") and ('"%s"'):format(p) or p
    end
    local quoted = nvim:find("[%s]") ~= nil
    sv.err(
      ("runner-guard: review and release it: testing ci release %s %s   (shows, asks, re-runs the job)"):format(
        repo,
        facts.sha
      )
    )
    sv.err(
      ("runner-guard: without `testing` on the PATH: %s%s -n -i NONE --headless -u NONE -l %s ci release %s %s%s"):format(
        quoted and "& " or "",
        arg(nvim),
        arg(script),
        repo,
        facts.sha,
        quoted and "   [the leading & is PowerShell syntax; drop it in bash]" or ""
      )
    )
  end
  sv.err("runner-guard: switch off: testing ci runner-guard remove (docs/RUNNER-GUARD.md)")
  return 1
end

-- --------------------------------------------------------------------------------------------------- trust

local SENSITIVE = {
  { "^%.github/", ".github" },
  { "^scripts/", "scripts" },
  { "%.sh$", "shell" },
  { "%.ps1$", "powershell" },
  { "%.cmd$", "cmd" },
  { "%.bat$", "cmd" },
  { "%.testing%.lua$", ".testing.lua" },
  { "^makefile$", "makefile" },
  { "dockerfile", "dockerfile" },
  { "%.py$", "python" },
  { "%.[cm]?[jt]s$", "javascript" },
  { "%.npmrc$", ".npmrc" },
  { "%.envrc$", ".envrc" },
  { "^%.cargo/", ".cargo" },
  { "^tests/", "specs" },
  { "package%.json$", "package.json" },
  { "package%-lock%.json$", "lockfile" },
  { "pnpm%-lock%.yaml$", "lockfile" },
  { "cargo%.lock$", "lockfile" },
  { "cargo%.toml$", "Cargo.toml" },
  { "build%.rs$", "build.rs" },
  { "%.deps/", ".deps" },
}

---Why a changed file deserves a close look (nil: ordinary).
---@param path string
---@return string|nil
function M.flag(path)
  path = path:lower() -- Windows and macOS file systems do not tell `Scripts/` from `scripts/`
  for _, r in ipairs(SENSITIVE) do
    if path:find(r[1]) then
      return r[2]
    end
  end
  return nil
end

---@param argv string[]
---@return table|nil args
---@return string|nil problem
function M.parse_trust(argv)
  ---@type table<string, any>
  local a = { positional = {} }
  for _, x in ipairs(argv) do
    if x == "--show" or x == "--list" or x == "--revoke" or x == "--pushed" or x == "--all" then
      a[x:sub(3)] = true
    elseif x:match("^%-%-mode=") then
      a.mode = x:sub(8)
      if not M.MODES[a.mode] then
        return nil, "--mode is auto, always, off or solo"
      end
    elseif x:match("^%-%-note=") then
      a.note = x:sub(8):gsub("%c", " "):sub(1, 200)
    elseif x:match("^%-%-runners=") then
      a.runners = x:sub(11)
    elseif x:sub(1, 1) == "-" then
      return nil, "unknown option " .. x:sub(1, 40):gsub("%c", "?")
    else
      a.positional[#a.positional + 1] = x
    end
  end
  for _, p in ipairs(a.positional) do
    if not (repo_key(p) or p:match("^%x+$") and #p >= 7 and #p <= 40) then
      return nil, "not a repository (owner/name) or a commit id: " .. p:sub(1, 40):gsub("%c", "?")
    end
  end
  if #a.positional > 2 then
    return nil, "at most a repository and a commit id"
  end
  if a.all and (not a.mode or #a.positional > 0) then
    return nil, "--all goes with --mode=<mode> and no repository"
  end
  return a
end

---How long `repo_of_cwd` waits for git: the first wait, and the one more when the first ran out (a machine at 100 %
---CPU, a pre-push hook among many processes: a git start alone took longer than 10 s).
M.ORIGIN_WAITS_MS = { 10000, 60000 }

---@param ctx? Testing.RunnerGuard.Ctx
---@param cwd? string
---@return string|nil repo `owner/name`
---@return string|nil why `timeout` when git did not answer in time (not even on the longer wait), else nil
local function repo_of_cwd(ctx, cwd)
  local r
  for _, ms in ipairs(M.ORIGIN_WAITS_MS) do
    local ok, proc = pcall(
      require("testing.start"),
      { "git", "-C", cwd or ".", "remote", "get-url", "origin" },
      { text = true }
    )
    if not ok then
      return nil
    end
    ---@cast proc vim.SystemObj
    r = proc:wait(ms)
    -- `SystemObj:wait` kills a process past its time (SIGKILL): code 124 with a signal
    if not (r.code == 124 and (r.signal or 0) ~= 0) then
      break
    end
  end
  if r.code == 124 and (r.signal or 0) ~= 0 then
    return nil, "timeout"
  end
  if r.code ~= 0 then
    return nil
  end
  local o, n = require("testing.ci.remote").parse_origin(r.stdout or "")
  return o and n and (o .. "/" .. n) or nil
end

---Free text from GitHub (titles, names, file names) without control characters, at most `max` bytes.
---@param v any
---@param max integer
---@return string
local function clean(v, max)
  local s = (type(v) == "string" or type(v) == "number") and tostring(v) or ""
  return (s:gsub("%c", " "):sub(1, max))
end
M.clean = clean

---@class Testing.RunnerGuard.Compare
---@field prev string|nil The last reviewed commit (nil: none, review the whole tree).
---@field compared boolean GitHub answered the comparison.
---@field problem string|nil Why it did not.
---@field status string|nil `ahead`, `behind`, `diverged`, `identical`.
---@field total_commits integer|nil
---@field commits { sha: string, author: string, title: string }[]
---@field files { path: string, previous: string|nil, status: string, flag: string|nil }[]
---@field files_total integer
---@field truncated boolean The API lists at most 300 files.

---What changed between the last reviewed commit and `sha`, as data (`summary` prints it).
---@param repo string
---@param prev string|nil
---@param sha string
---@param ctx? Testing.RunnerGuard.Ctx
---@return Testing.RunnerGuard.Compare
---@return table|nil doc GitHub's answer as it came, for `M.commit_facts`.
function M.compare(repo, prev, sha, ctx)
  ---@type Testing.RunnerGuard.Compare
  local r =
    { prev = prev, compared = false, commits = {}, files = {}, files_total = 0, truncated = false }
  if not prev then
    return r
  end
  local text, err = gh(ctx, { "api", ("repos/%s/compare/%s...%s"):format(repo, prev, sha) })
  local ok, doc = pcall(vim.json.decode, text or "")
  if not text or not ok or type(doc) ~= "table" then
    r.problem = clean(err or "not JSON", 300)
    return r
  end
  r.compared = true
  r.status = type(doc.status) == "string" and clean(doc.status, 20) or nil
  r.total_commits = type(doc.total_commits) == "number" and doc.total_commits or nil
  for _, c in ipairs(type(doc.commits) == "table" and doc.commits or {}) do
    if type(c) == "table" then
      local info = type(c.commit) == "table" and c.commit or {}
      local author = type(info.author) == "table" and info.author or {}
      r.commits[#r.commits + 1] = {
        sha = clean(c.sha, 64),
        author = clean(author.name or "?", 100),
        title = clean(tostring(info.message or ""):match("^[^\n]*"), 200),
      }
    end
  end
  r.total_commits = r.total_commits or #r.commits
  for _, f in ipairs(type(doc.files) == "table" and doc.files or {}) do
    if type(f) == "table" then
      local path = clean(f.filename, 500)
      local previous = f.previous_filename and clean(f.previous_filename, 500) or nil
      r.files[#r.files + 1] = {
        path = path,
        previous = previous,
        status = clean(f.status, 20),
        flag = M.flag(path) or (previous and M.flag(previous)) or nil,
      }
    end
  end
  r.files_total = #r.files
  r.truncated = r.files_total >= 300
  return r, doc
end

---@class Testing.RunnerGuard.CommitFacts
---@field sha any
---@field signer string|nil The device of the registry whose key signed the commit.
---@field signature string What is known of its signature, for a person.
---@field flags string[]|nil Why its files deserve a close look (`M.flag`), each once; nil: not read (`problem`).
---@field problem string|nil

---What a person wants to know of each commit of a range before a release: who signed it, and whether it touches
---workflows, scripts or dependencies. The files are asked per commit: what one commit adds and a later one takes back is
---in no diff of the range. Commits without a registered signer are asked first, when there are more than `MAX_LISTED`.
---@param repo string
---@param commits any `commits` of GitHub's compare answer.
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string The folder of the runners (the device registry).
---@return Testing.RunnerGuard.CommitFacts[] facts In the order of `commits`, which `M.compare` keeps.
function M.commit_facts(repo, commits, ctx, root)
  local kg = keygen(ctx)
  local signers = M.signers_path(ctx, root)
  local facts, order = {}, {}
  for _, c in ipairs(type(commits) == "table" and commits or {}) do
    if type(c) == "table" then
      local v = type(c.commit) == "table" and c.commit.verification or nil
      v = type(v) == "table" and v or {}
      local fact = { sha = c.sha }
      if kg and signers then
        fact.signer = commit_signer(c, kg, signers)
      end
      if fact.signer then
        fact.signature = "signed by " .. clean(fact.signer, 60)
      elseif type(v.signature) ~= "string" or v.signature == "" then
        fact.signature = "NOT SIGNED"
      elseif not (kg and signers) then
        fact.signature = kg and "signature not checked (no device registry)"
          or "signature not checked (no ssh-keygen)"
      else
        fact.signature = v.verified == true
            and "signed, but by no registered device (GitHub knows the key)"
          or "signed, but by no registered device"
      end
      facts[#facts + 1] = fact
      order[#order + 1] = fact
    end
  end
  local place = {}
  for i, fact in ipairs(order) do
    place[fact] = i
  end
  table.sort(order, function(a, b)
    if (a.signer == nil) ~= (b.signer == nil) then
      return a.signer == nil
    end
    return place[a] < place[b]
  end)
  local stopped
  for i, fact in ipairs(order) do
    if stopped then
      fact.problem = stopped
    elseif i > M.MAX_LISTED then
      fact.problem = ("more than %d commits"):format(M.MAX_LISTED)
    elseif not is_sha(fact.sha) then
      fact.problem = "no commit id"
    else
      local text, err = gh(ctx, {
        "api",
        ("repos/%s/commits/%s"):format(repo, fact.sha),
        "--jq",
        "[.files[]? | {filename, previous_filename}]",
      })
      local ok, files = pcall(vim.json.decode, text or "")
      if not text or not ok or type(files) ~= "table" then
        -- one failure ends the asking: a network that is gone would cost a timeout per commit
        fact.problem = M.gh_reason(text, err)
        stopped = fact.problem
      else
        fact.flags = {}
        local seen = {}
        for _, f in ipairs(files) do
          for _, path in ipairs(type(f) == "table" and { f.filename, f.previous_filename } or {}) do
            local why = type(path) == "string" and M.flag(path) or nil
            if why and not seen[why] then
              seen[why] = true
              fact.flags[#fact.flags + 1] = why
            end
          end
        end
        table.sort(fact.flags)
        if #files >= 300 then
          fact.problem = "GitHub lists at most 300 files"
        end
      end
    end
  end
  return facts
end

---@param sv table
---@param repo string
---@param prev string|nil
---@param sha string
---@param ctx? Testing.RunnerGuard.Ctx
---@param root string
local function summary(sv, repo, prev, sha, ctx, root)
  local r, doc = M.compare(repo, prev, sha, ctx)
  if not prev then
    sv.out(
      ("no earlier reviewed commit of %s on the list: review the whole tree at %s"):format(
        repo,
        sha:sub(1, 12)
      )
    )
    return
  end
  if not r.compared then
    sv.out(
      ("cannot compare %s...%s (%s): review the tree yourself"):format(
        prev:sub(1, 12),
        sha:sub(1, 12),
        tostring(r.problem)
      )
    )
    return
  end
  sv.out(
    ("since %s: %s commit(s), status %s"):format(
      prev:sub(1, 12),
      tostring(r.total_commits),
      tostring(r.status)
    )
  )
  if r.status ~= "ahead" then
    sv.out(
      "  note: the new commit is not a plain successor of the last reviewed one (history rewritten or other branch)"
    )
  end
  local facts = M.commit_facts(repo, doc and doc.commits, ctx, root)
  local unknown = 0
  for i, c in ipairs(r.commits) do
    sv.out(
      ("  commit %s  %-20s %s"):format(c.sha:sub(1, 10), c.author:sub(1, 20), c.title:sub(1, 70))
    )
    local fact = facts[i]
    local parts = { fact.signature }
    if fact.flags and #fact.flags > 0 then
      parts[#parts + 1] = "changes " .. table.concat(fact.flags, ", ")
    end
    if fact.problem then
      parts[#parts + 1] = (fact.flags and "not every file read (%s)" or "files not read (%s)"):format(
        fact.problem
      )
    end
    sv.out("    " .. table.concat(parts, "; "))
    unknown = unknown + (fact.signer and 0 or 1)
  end
  if r.total_commits > #r.commits then
    sv.out(("  only %d of %d commits are listed"):format(#r.commits, r.total_commits))
  end
  if unknown > 0 then
    sv.out(
      ("  %d of %d commit(s) not shown to come from a registered device"):format(
        unknown,
        #r.commits
      )
    )
  end
  sv.out(
    ("  %d file(s) changed%s"):format(
      r.files_total,
      r.truncated and " (the API lists at most 300)" or ""
    )
  )
  for _, f in ipairs(r.files) do
    if f.flag then
      sv.out(("  look closely [%s] %s (%s)"):format(f.flag, f.path, f.status))
    end
  end
end

---Run git in `cwd`; the lines of its output, or nil when it fails.
---@param cwd string
---@param args string[]
---@return string[]|nil
---@return string|nil why `timeout` when git did not answer in time (a busy machine), else nil
local function git_lines(cwd, args)
  local ok, proc =
    pcall(require("testing.start"), vim.list_extend({ "git", "-C", cwd }, args), { text = true })
  if not ok then
    return nil
  end
  ---@cast proc vim.SystemObj
  local r = proc:wait(30000)
  if r.code == 124 and (r.signal or 0) ~= 0 then
    return nil, "timeout"
  end
  if r.code ~= 0 then
    return nil
  end
  return vim.split(vim.trim(r.stdout or ""), "\n", { plain = true, trimempty = true })
end

---Is every commit that `local_sha` adds to `remote_sha` one that was made here? Made here means: no merge, and
---not reachable from any remote-tracking ref (a fetched foreign commit, also one merged in, is reachable from the
---remote it came from or arrives as a merge). Git cannot prove who wrote a commit; this is a convenience of the
---maintainer, not a review (docs/RUNNER-GUARD.md, "Limits").
---@param cwd string
---@param local_sha string
---@param remote_sha string
---@return boolean
---@return string|nil why
local function made_here(cwd, local_sha, remote_sha)
  local new_branch = remote_sha:match("^0+$") ~= nil
  local base = new_branch and {} or { remote_sha }
  local added = vim.list_extend({ "rev-list", local_sha, "--not" }, base)
  if new_branch then
    added[#added + 1] = "--remotes"
  end
  local mine, mine_why = git_lines(cwd, added)
  if not mine then
    -- a git that did not answer is not a range that is missing here
    return false,
      mine_why == "timeout" and "the range could not be read (git did not answer)"
        or "the range is not known here (fetch first)"
  end
  if #mine == 0 then
    return false, "nothing new to release"
  end
  local local_only = {}
  for _, c in ipairs(git_lines(cwd, { "rev-list", local_sha, "--not", "--remotes" }) or {}) do
    local_only[c] = true
  end
  for _, c in ipairs(mine) do
    if not local_only[c] then
      return false, "commit " .. c:sub(1, 12) .. " came from a remote"
    end
  end
  local merges =
    git_lines(cwd, vim.list_extend({ "rev-list", "--merges", local_sha, "--not" }, base))
  if not merges then
    -- git did not answer (a machine at 100 % CPU): that is not a merge in the range
    return false, "the range could not be read (git did not answer)"
  end
  if #merges > 0 then
    return false, "the range holds a merge commit"
  end
  return true
end
M._made_here = made_here

---`testing ci trust --pushed`: the pre-push hook releases the tip of every branch it pushes when all of what it
---adds was made here. Anything else is left to `testing ci trust`. Never fails the push (exit 0).
---@param stdin string The lines git gives a pre-push hook: `<local ref> <local sha> <remote ref> <remote sha>`.
---@param sv { out: fun(s: string), err: fun(s: string), cwd?: string, land_push?: string|false, read_mark?: fun(root: string, value: string): table|nil }
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
function M.trust_pushed(stdin, sv, ctx)
  local cwd = sv.cwd or "."
  -- a push of `testing ci land` passed the hook without a local check: its commits go to the runner only with the push
  -- of main after the hosted CI was green (the mark says so, `testing.ci.land_mark`), never with the check branch,
  -- whose commits nobody has checked yet. The name as a literal (the cache key of a spec loading this module).
  local land = sv.land_push
  if land == nil then
    land = vim.uv.os_getenv("TESTING_LAND_PUSH")
  end
  if type(land) == "string" and land ~= "" then
    local lm = require("testing.ci.land_mark")
    local mark = (sv.read_mark or lm.read)(cwd, land)
    if not (mark and mark.main == true and lm.covers(mark, stdin or "")) then
      sv.out(
        "not released: a push of testing ci land before the hosted CI was green (its check branch, a deletion, or no mark): the commits go to the runner with the push of main after green"
      )
      return 0
    end
  end
  local repo, origin_why = repo_of_cwd(ctx, cwd)
  local key = repo_key(repo)
  if not key then
    sv.err(
      origin_why == "timeout"
          and "testing ci trust --pushed: git did not answer in time (busy machine?), the origin is not known: nothing released; push again or name the commit to `testing ci trust` when the machine is idle"
        or "testing ci trust --pushed: no origin to name a repository: nothing released"
    )
    return 0
  end
  local path = M.store_path(M.root(ctx))
  for line in (stdin or ""):gmatch("[^\r\n]+") do
    local lref, lsha, rref, rsha = line:match("^(%S+) (%x+) (%S+) (%x+)$")
    if
      lsha
      and #lsha == 40
      and #rsha == 40
      and not lsha:match("^0+$")
      and rref:match("^refs/heads/")
    then
      lsha, rsha = lsha:lower(), rsha:lower()
      local good, why = made_here(cwd, lsha, rsha)
      if not good then
        sv.out(
          ("not released (%s): %s; after a review: testing ci release %s %s"):format(
            lref,
            why,
            repo,
            lsha:sub(1, 12)
          )
        )
      else
        local now = ctx and ctx.now or os.time()
        local done, err = update(path, function(rs)
          local e = rs[key] or { mode = M.DEFAULT_MODE, shas = {} }
          rs[key] = e
          e.shas = vim.tbl_filter(function(x)
            return x.sha ~= lsha
          end, e.shas)
          e.shas[#e.shas + 1] = { sha = lsha, at = now, note = "pre-push: made here, no merge" }
          while #e.shas > M.MAX_SHAS do
            table.remove(e.shas, 1)
          end
        end)
        if done then
          sv.out(("released: %s %s (made here)"):format(key, lsha))
        else
          sv.err("testing ci trust --pushed: " .. tostring(err))
        end
      end
    end
  end
  return 0
end

---@class Testing.RunnerGuard.Sv Where `testing ci trust` writes, and the folder it runs in.
---@field out fun(s: string)
---@field err fun(s: string)
---@field cwd? string

---`testing ci trust ...`.
---@param argv string[]
---@param sv Testing.RunnerGuard.Sv
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
function M.trust_main(argv, sv, ctx)
  local a, problem = M.parse_trust(argv)
  if not a then
    sv.err("testing ci trust: " .. problem)
    sv.err(M.USAGE)
    return 2
  end
  if #argv == 0 then
    -- no repository, no sha, no flag: silently trusting the default branch tip of whatever
    -- repository the cwd happens to name is the trap that wrote two unwanted entries (see the
    -- vault task); refuse instead of guessing.
    sv.err("testing ci trust: no arguments: this would trust the default branch tip, unasked")
    sv.err(M.USAGE)
    return 2
  end
  if a.pushed then
    return M.trust_pushed(io.read("*a"), sv, ctx)
  end
  local path = M.store_path(M.root(ctx, a.runners))
  if a.list then
    local repos, note = M.read(path)
    if note then
      sv.err("testing ci trust: note: " .. note)
    end
    local keys = vim.tbl_keys(repos)
    table.sort(keys)
    for _, k in ipairs(keys) do
      local e = repos[k]
      sv.out(
        ("%s  mode=%s  %d reviewed%s"):format(
          k,
          e.mode,
          #e.shas,
          e.flipped and ("  (solo ended: " .. e.flipped .. ")") or ""
        )
      )
      for _, s in ipairs(e.shas) do
        sv.out(("  %s  %s  %s"):format(s.sha:sub(1, 12), os.date("!%Y-%m-%d", s.at), s.note or ""))
      end
    end
    if #keys == 0 then
      sv.out("(the list of reviewed commits is empty: " .. path .. ")")
    end
    return 0
  end
  if a.all then
    -- every repository on the list; one that was never released has no entry and is `auto` (the guard on)
    local names = {}
    local ok, err = update(path, function(repos)
      for k, e in pairs(repos) do
        names[#names + 1] = k
        e.mode = a.mode
        e.flipped = nil
      end
    end)
    if not ok then
      sv.err("testing ci trust: " .. tostring(err))
      return 3
    end
    table.sort(names)
    sv.out(("mode %s for %d repositor%s"):format(a.mode, #names, #names == 1 and "y" or "ies"))
    for _, k in ipairs(names) do
      sv.out("  " .. k)
    end
    return 0
  end
  local repo, sha
  for _, p in ipairs(a.positional) do
    if repo_key(p) then
      repo = p
    else
      sha = p:lower()
    end
  end
  repo = repo or repo_of_cwd(ctx, sv.cwd)
  local key = repo_key(repo)
  if not key or not repo then
    sv.err("testing ci trust: no repository given and none found at origin of the current folder")
    return 2
  end
  if a.mode then
    local ok, err = update(path, function(repos)
      repos[key] = repos[key] or { mode = M.DEFAULT_MODE, shas = {} }
      repos[key].mode = a.mode
      repos[key].flipped = nil
    end)
    if not ok then
      sv.err("testing ci trust: " .. tostring(err))
      return 3
    end
    sv.out(("%s: mode %s"):format(key, a.mode))
    return 0
  end
  if a.revoke then
    local ok, err = update(path, function(repos)
      local e = repos[key]
      if not e then
        return
      end
      if sha then
        e.shas = vim.tbl_filter(function(s)
          return s.sha:sub(1, #sha) ~= sha
        end, e.shas)
      else
        e.shas = {}
      end
    end)
    if not ok then
      sv.err("testing ci trust: " .. tostring(err))
      return 3
    end
    sv.out(("%s: %s revoked"):format(key, sha or "every reviewed commit"))
    return 0
  end
  -- resolve to the full id at GitHub: this checks that the commit exists in THIS repository
  local ref = sha
  if not ref then
    local branch, berr = gh(ctx, { "api", "repos/" .. repo, "--jq", ".default_branch" })
    branch = branch and branch:gsub("%s+", "")
    if not branch or branch == "" then
      sv.err(
        ("testing ci trust: cannot read the default branch of %s at GitHub: %s"):format(
          repo,
          M.gh_reason(branch, berr)
        )
      )
      return 3
    end
    ref = branch
  end
  local full, ferr = gh(ctx, { "api", ("repos/%s/commits/%s"):format(repo, ref), "--jq", ".sha" })
  full = full and full:gsub("%s+", "")
  if not is_sha(full) then
    -- asked at GitHub, never in a local clone: a diverged `main`, a missing fetch refspec or a worktree of the
    -- checkout play no part; nothing is recorded
    sv.err(
      ("testing ci trust: %s has no commit %s at GitHub (gh api repos/%s/commits/%s): %s; nothing recorded"):format(
        repo,
        ref,
        repo,
        ref,
        M.gh_reason(full, ferr)
      )
    )
    return 3
  end
  ---@cast full string
  local repos = M.read(path)
  local entry = repos[key]
  local prev = entry and entry.shas[#entry.shas] and entry.shas[#entry.shas].sha or nil
  local already = false
  for _, s in ipairs(entry and entry.shas or {}) do
    already = already or s.sha == full
  end
  if already then
    -- say it as it is: a "no earlier reviewed commit" line for a commit that IS on the list misleads
    sv.out(
      ("%s: commit %s is already on the list of reviewed commits"):format(repo, full:sub(1, 12))
    )
    if a.show then
      sv.out("(--show: nothing recorded)")
      return 0
    end
  else
    summary(sv, repo, prev, full, ctx, M.root(ctx, a.runners))
  end
  if a.show then
    sv.out("(--show: nothing recorded)")
    return 0
  end
  local now = ctx and ctx.now or os.time()
  local ok, err = update(path, function(rs)
    local e = rs[key] or { mode = M.DEFAULT_MODE, shas = {} }
    rs[key] = e
    e.shas = vim.tbl_filter(function(s)
      return s.sha ~= full
    end, e.shas)
    e.shas[#e.shas + 1] = { sha = full, at = now, note = a.note }
    while #e.shas > M.MAX_SHAS do
      table.remove(e.shas, 1)
    end
  end)
  if not ok then
    sv.err("testing ci trust: " .. tostring(err))
    return 3
  end
  sv.out(
    ("reviewed: %s %s  (re-run the refused job: gh run rerun <id> -R %s)"):format(key, full, repo)
  )
  return 0
end

-- --------------------------------------------------------------------------------------------------- install

---@param s string
---@return string
local function psq(s)
  return "'" .. s:gsub("'", "''") .. "'"
end

---The registry a hook script names (its `$env:TESTING_ALLOWED_SIGNERS = '...'` line), or nil.
---@param text string
---@return string|nil
function M.hook_signers(text)
  for line in text:gmatch("[^\r\n]+") do
    local quoted = line:match("^%$env:" .. M.ENV_SIGNERS .. " = '(.*)'%s*$")
    if quoted then
      return (quoted:gsub("''", "'"))
    end
  end
  return nil
end

---The hook script. It decides nothing; no nvim or script: the job is refused.
---@param nvim string
---@param script string
---@param signers? string the device registry: a runner started before the variable was set does not see it
---@return string
function M.hook_text(nvim, script, signers)
  local lines = {
    "# generated by `testing ci runner-guard install`; do not edit (install rewrites it, remove deletes it)",
    "$nvim = " .. psq(nvim),
    "$script = " .. psq(script),
    "if (-not (Test-Path -LiteralPath $nvim) -or -not (Test-Path -LiteralPath $script)) {",
    "  [Console]::Error.WriteLine('runner-guard: nvim or testing.lua is missing: job refused (testing ci runner-guard install, or remove)')",
    "  exit 1",
    "}",
    -- a nvim that cannot start leaves $LASTEXITCODE empty, and `exit $null` is 0: the job would run
    "$global:LASTEXITCODE = $null",
    "$code = 1",
    "try {",
    "  & $nvim --headless -u NONE -l $script ci runner-guard check",
    "  if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }",
    "} catch {",
    "  [Console]::Error.WriteLine('runner-guard: the check could not run: ' + $_)",
    "}",
    "exit $code",
    "",
  }
  if signers then
    table.insert(lines, 4, "$env:" .. M.ENV_SIGNERS .. " = " .. psq(signers))
  end
  return table.concat(lines, "\r\n")
end

---@param root string
---@return string[] names runner folders
local function runner_dirs(root)
  local out = {}
  for name, t in testing_paths.dir(root) do
    if
      t == "directory"
      and not name:match("^[_.]")
      and uv.fs_stat(root .. "/" .. name .. "/run.cmd")
    then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

---@param ctx? Testing.RunnerGuard.Ctx
---@return string nvim
---@return string script
function tools(ctx)
  local nvim = ctx and ctx.nvim or vim.v.progpath
  local script = ctx and ctx.script
  if not script then
    local src = debug.getinfo(1, "S").source:gsub("^@", "")
    script = testing_paths.norm(vim.fn.fnamemodify(src, ":p:h:h:h:h") .. "/scripts/testing.lua")
  end
  return nvim, script
end

---Text of a `.env` ("" when there is none); nil and the reason when it exists but cannot be read.
---@param path string
---@return string|nil text
---@return string|nil err
local function read_env(path)
  if not uv.fs_stat(path) then
    return ""
  end
  return require("lib.nvim.fs.read")(path)
end

---The value of a hook line (name compared without regard to case, as Windows does), else nil.
---@param line string
---@return string|nil
local function hook_value(line)
  local name, v = line:match("^%s*([%w_]+)=(.*)$")
  if name and name:upper() == M.HOOK_VAR then
    return v
  end
  return nil
end

---Rewrite the `.env` of a runner without the hook line; with `value`, add it.
---@param env_path string
---@param value string|nil
---@param ours fun(v: string): boolean
---@return boolean ok
---@return string|nil err_or_state "foreign" when a hook of someone else is there and nothing was changed
local function edit_env(env_path, value, ours)
  local text, rerr = read_env(env_path)
  if not text then
    return false, "cannot read .env: " .. tostring(rerr)
  end
  local keep = {}
  for line in text:gmatch("[^\r\n]+") do
    local v = hook_value(line)
    if v == nil then
      keep[#keep + 1] = line
    elseif not ours(v) then
      return true, "foreign"
    end
  end
  if value then
    keep[#keep + 1] = M.HOOK_VAR .. "=" .. value
  end
  local ok, err = require("lib.nvim.fs.write.atomic")(
    env_path,
    table.concat(keep, "\r\n") .. (#keep > 0 and "\r\n" or ""),
    {}
  )
  if not ok then
    return false, tostring(err)
  end
  return true
end

---@param action string
---@param argv string[]
---@param sv table
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
local function manage(action, argv, sv, ctx)
  local given
  for _, x in ipairs(argv) do
    if x:match("^%-%-runners=") then
      given = x:sub(11)
    else
      sv.err("testing ci runner-guard: unexpected argument " .. x:sub(1, 40):gsub("%c", "?"))
      return 2
    end
  end
  local root = M.root(ctx, given)
  if vim.fn.isdirectory(root) ~= 1 then
    sv.err("testing ci runner-guard: no runner folder: " .. root)
    return 2
  end
  local nvim, script = tools(ctx)
  local hook = (root .. "/_guard/job-started.ps1"):gsub("/", "\\")
  local function ours(v)
    return testing_paths.norm(v):lower() == testing_paths.norm(hook):lower()
  end
  local code = 0
  local signers, snote = M.signers_path(ctx, root)
  local kept = false
  if not signers and not snote then
    -- no variable here (a shell started before it was set, or one that cannot see it): a reinstall keeps the
    -- registry the hook script already names, rather than switching the signed release off without a word
    local old = M.hook_signers(read_env(root .. "/_guard/job-started.ps1") or "")
    if old and uv.fs_stat(old) then
      signers, kept = old, true
    end
  end
  if action == "install" then
    local ok, err = require("lib.nvim.fs.write.atomic")(
      root .. "/_guard/job-started.ps1",
      M.hook_text(nvim, script, signers),
      { mkdirp = true }
    )
    if not ok then
      sv.err("testing ci runner-guard: cannot write the hook: " .. tostring(err))
      return 3
    end
  end
  local dirs = runner_dirs(root)
  if #dirs == 0 then
    sv.err("testing ci runner-guard: no runner folder (with a run.cmd) in " .. root)
    return 1
  end
  for _, name in ipairs(dirs) do
    local env_path = root .. "/" .. name .. "/.env"
    local text = read_env(env_path)
    local values = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
      values[#values + 1] = hook_value(line)
    end
    local state = not text and "unreadable .env"
      or (#values == 0 and "not guarded")
      or (#values == 1 and ours(values[1]) and "guarded" or "foreign hook")
    if action == "status" then
      sv.out(("%-16s %s"):format(name, state))
    else
      local ok, res = edit_env(env_path, action == "install" and hook or nil, ours)
      if not ok then
        sv.err(("%-16s cannot write .env: %s"):format(name, tostring(res)))
        code = 3
      elseif res == "foreign" then
        sv.err(("%-16s has a hook of its own: left alone"):format(name))
        code = 1
      else
        sv.out(
          ("%-16s %s (a running runner reads .env after stop and start)"):format(
            name,
            action == "install" and "guarded" or "not guarded"
          )
        )
      end
    end
  end
  if action == "remove" then
    pcall(uv.fs_unlink, root .. "/_guard/job-started.ps1")
  end
  if action == "status" then
    local repos, note = M.read(M.store_path(root))
    sv.out(
      ("hook script: %s"):format(
        uv.fs_stat(root .. "/_guard/job-started.ps1") and "present" or "missing"
      )
    )
    sv.out(
      ("reviewed list: %d repositor%s%s"):format(
        vim.tbl_count(repos),
        vim.tbl_count(repos) == 1 and "y" or "ies",
        note and (" (" .. note .. ")") or ""
      )
    )
  end
  if action == "status" then
    sv.out(("a repository without an entry: %s"):format(M.DEFAULT_MODE))
    local _, ignored = M.solo_ignore(root)
    if #ignored > 0 then
      sv.out("solo mode ignores: " .. table.concat(ignored, ", "))
    end
    local repos = M.read(M.store_path(root))
    local keys = vim.tbl_keys(repos)
    table.sort(keys)
    for _, k in ipairs(keys) do
      local e = repos[k]
      if e.mode == "solo" then
        sv.out(("%s: solo (the owner alone; guard on when somebody else appears)"):format(k))
      elseif e.flipped then
        sv.out(("%s: guarded, solo ended: %s"):format(k, e.flipped))
      end
    end
  end
  if action ~= "remove" then
    sv.out(
      ("device registry: %s%s"):format(
        kept and "kept from the hook script, $" .. M.ENV_SIGNERS .. " is not set here: " or "",
        signers
          or (snote and ("unusable: " .. snote))
          or ("none ($" .. M.ENV_SIGNERS .. " or " .. root .. "/allowed_signers)")
      )
    )
  end
  return code
end

---`testing ci runner-guard solo-ignore list | add <login> | remove <login> [--runners=<dir>]`.
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
local function solo_ignore_cmd(argv, sv, ctx)
  local action, login, given
  for _, x in ipairs(argv) do
    if x:match("^%-%-runners=") then
      given = x:sub(11)
    elseif not action then
      action = x
    elseif not login then
      login = x:lower()
    else
      sv.err(
        "testing ci runner-guard solo-ignore: unexpected argument " .. x:sub(1, 40):gsub("%c", "?")
      )
      return 2
    end
  end
  if
    not ((action == "list" and not login) or ((action == "add" or action == "remove") and login))
  then
    sv.err(
      "usage: testing ci runner-guard solo-ignore list | add <login> | remove <login> [--runners=<dir>]"
    )
    return 2
  end
  local root = M.root(ctx, given)
  local _, list = M.solo_ignore(root)
  if action == "list" then
    for _, name in ipairs(list) do
      sv.out(name)
    end
    if #list == 0 then
      sv.out("(no account is ignored by solo mode: " .. root .. "/" .. M.SOLO_IGNORE_FILE .. ")")
    end
    return 0
  end
  if not M.valid_login(login) then
    sv.err(
      "testing ci runner-guard solo-ignore: not a GitHub login: "
        .. tostring(login):sub(1, 40):gsub("%c", "?")
    )
    return 2
  end
  local keep = vim.tbl_filter(function(n)
    return n ~= login
  end, list)
  if action == "add" then
    if #keep >= M.MAX_IGNORE then
      sv.err("testing ci runner-guard solo-ignore: at most " .. M.MAX_IGNORE .. " accounts")
      return 2
    end
    keep[#keep + 1] = login
  end
  local text = "# Accounts solo mode does not count as somebody else (docs/RUNNER-GUARD.md). One login per line.\n"
    .. table.concat(keep, "\n")
    .. (#keep > 0 and "\n" or "")
  local ok, err =
    require("lib.nvim.fs.write.atomic")(root .. "/" .. M.SOLO_IGNORE_FILE, text, { mkdirp = true })
  if not ok then
    sv.err("testing ci runner-guard solo-ignore: cannot write the list: " .. tostring(err))
    return 3
  end
  sv.out(
    ("%s: %s (%d ignored)"):format(
      login,
      action == "add" and "ignored by solo mode" or "counts again",
      #keep
    )
  )
  return 0
end

---`testing ci runner-guard ...`.
---@param argv string[]
---@param sv table
---@param ctx? Testing.RunnerGuard.Ctx
---@return integer
function M.main(argv, sv, ctx)
  local sub = argv[1]
  if sub == "check" and #argv == 1 then
    return check(sv, ctx)
  end
  if sub == "solo-ignore" then
    return solo_ignore_cmd(vim.list_slice(argv, 2), sv, ctx)
  end
  if sub == "solo-check" then
    return solo_check_cmd(vim.list_slice(argv, 2), sv, ctx)
  end
  if sub == "install" or sub == "remove" or sub == "status" then
    return manage(sub, vim.list_slice(argv, 2), sv, ctx)
  end
  sv.err(M.USAGE)
  return 2
end

-- the pieces `testing ci release` (testing.ci.release) builds on
M.call_gh = gh
M.repo_of_cwd = repo_of_cwd
M.repo_key = repo_key
M.is_sha = is_sha

return M
