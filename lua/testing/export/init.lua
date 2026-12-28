---@module 'testing.export'
-- @cache-allow env
---@brief The machine contract `testing-export/1`: the documents of the fleet, of one repository and of an export folder.
---@description
--- An app, a web page or a panel reads these documents and nothing else of testing.nvim: no `last.json`, no
--- `runs.jsonl`, no IR. The engine writes them, never the app. Three kinds (`kind`):
---
---   fleet      one row per repository: the last local result, the last green run, the last local pipeline run
---              (`ci.json`), the CI adapter's record (`testing ci remote`), counts
---   repo       one repository: the same row and its red cases (message, expected, actual), redacted
---   manifest   the table of contents of an export folder: `files[{ path, sha256, bytes }]`
---
--- Every document starts with the same head: `schema` ("testing-export/1"), `plugin`, `kind`, `form`,
--- `generated_at`, `engine`, `rev` (what the sources looked like), `digest` (the hash of the content WITHOUT
--- `generated_at` and `engine`: two documents of an unchanged state have the same digest), `capabilities`. The
--- manifest's `rev` and `digest` follow the path and digest of each file, never its bytes (which hold the time).
--- `M.export` with `previous` (the folder as it is) keeps `generated_at` and `engine` of a document whose digest did
--- not change: an unchanged state is the same bytes.
---
--- Two forms. `local` is for a process on this machine (the hub): the head and each row carry `root`, the absolute
--- directory. `export` is for a folder, a web page or a panel: no absolute path anywhere, and the document is refused
--- (an error, never a leaky document) when the detector `M.leaks` still finds a path of this machine, the home
--- directory or the user name in it. Free texts are redacted in BOTH forms the way the IR redacts a message
--- (`testing.run.inproc.redact_text`: `<REPO>`, `<HOME>`, `<TMP>`, `<STATE>`, user, host, `NAME=value` pairs of
--- the environment), the token the CI adapter used (`M.tokens`, whatever its source, `gh auth token` included)
--- becomes `<TOKEN>`, the bare value of a secret of the environment (`M.secrets`) becomes `<ENV>`, then every absolute
--- path left becomes `<PATH>` (`testing.ci.overview.clean`: drive, UNC with either slash, POSIX, `file:` URIs).
---
--- Sources (nothing is written but the CI adapter's ETag cache in the state directory, with `remote`): the repository list (the index of the fleet: the detection of `testing ci overview`, below a
--- `--repos-root`: workflows, a `ci` section or any `.testing.lua`, no vaults, `lib.nvim` included), `last.json`
--- (`testing.state`), `last_green.json` (`testing.run.green`), `ci.json` of the state directory, git for the head and
--- the CI adapter (`testing.ci.remote.collect`). Nothing here runs a suite, a pipeline or a repository's
--- `.testing.lua` (the CI adapter reads its `ci_remote` section, as `testing ci remote` does).
---
--- Rules a reader keeps (`M.read`): a higher `schema` is refused, unknown fields are ignored, a missing or `null`
--- value is unknown (never 0), a document is at most 8 MiB. Additions come without a new version and are announced in
--- `capabilities`; a break is `testing-export/2`. The JSON Schema is `schemas/testing-export/1/`.
---
--- The command `testing call fleet|repo` (`testing.export.call`) prints the documents; `testing export --out`
--- (`testing.export.folder`) writes an export folder from `M.export`, which returns the files and the manifest. Every
--- document in the export form (`M.export`, and `M.fleet`/`M.repo` with `form = "export"`) asks the data classes of
--- this device (`M.release`, `lib.nvim.data_classes`, fail-closed): what leaves the machine is `public` or
--- `internal`, the rest is counted in the fleet's `excluded_by`, never named; the local form does not ask.

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA_VERSION = 1
M.SCHEMA = "testing-export/" .. M.SCHEMA_VERSION
M.PLUGIN = "testing.nvim"
M.ENGINE_VERSION = "0.1.0-dev"

---What this engine writes; sorted.
---@type string[]
M.CAPABILITIES = {
  "ci_commit",
  "data_classes",
  "findings",
  "fleet",
  "fleet_metrics",
  "manifest",
  "metrics",
  "repo",
  "spec_files",
}

---What `testing call hello` says this engine answers: the capabilities of its documents, the findings
---(`testing-finding/1`), the files of `TESTS/cases` not committed yet (`cases`), `testing machines --history` with
---`machines runs` (`machine_history`), `hello` itself and the request on stdin (`--params=-`); sorted.
---@type string[]
M.HELLO_CAPABILITIES = {
  "cases",
  "ci_commit",
  "data_classes",
  "finding",
  "fleet",
  "fleet_metrics",
  "hello",
  "machine_history",
  "manifest",
  "metrics",
  "params",
  "remote_sha",
  "remote_token",
  "repo",
  "spec_files",
  "steps",
  "targets",
  "usage",
}

---The words of `ci_remote.guard_why`: those of the runner guard (`testing.ci.runner_guard.WHY`), `other` and
---`unknown` (`testing.ci.remote`). Written out here: the schema names the same set, a spec holds the three together.
---@type table<string, true>
M.GUARD_WHY = {
  no_facts = true,
  pull_request = true,
  event = true,
  actor = true,
  unreviewed = true,
  no_answer = true,
  other = true,
  unknown = true,
}

---The kinds a reader of this version knows.
---@type table<string, true>
M.KINDS = { fleet = true, repo = true, manifest = true, hello = true, links = true }

---A document is never bigger (`payload_too_large`).
M.MAX_DOC_BYTES = 8 * 1024 * 1024
---Bytes of a failure text (message, expected, actual, a failing assertion) per field.
M.TEXT_MAX = 4096
---Bytes of a note, a title, a name.
M.NOTE_MAX = 300
---Red cases listed in a `repo` document; the rest is counted in `cases_omitted`.
M.MAX_CASES = 500
---Spec files listed in a `repo` document, and the bytes of a path in it; the rest is counted in `spec_files_omitted`.
M.MAX_SPEC_FILES = 5000
M.SPEC_PATH_MAX = 500
---The folder of the test cases of a repository (`testing-case/1`), from its root; `testing call cases` reads its state.
M.CASES_DIR = "TESTS/cases"
---The time a git question of `testing call cases` may take.
M.CASES_GIT_TIMEOUT_MS = 10000
---The name of the manifest in an export folder.
M.MANIFEST = "testing-export.json"
---Where the JSON Schema of this version lives, relative to the plugin.
M.SCHEMA_FILE = "schemas/testing-export/1/testing-export.schema.json"

---The statuses of a case, in the order of the IR.
M.STATUSES = { "pass", "fail", "error", "skip", "xfail", "xpass", "timeout", "crash" }

local CI_VERDICTS =
  { green = true, ["green-partial"] = true, red = true, error = true, infra = true }

---The verdicts of `testing ci commit` that are kept (`testing.ci.commit`): the only ones in `ci_commit`.
local COMMIT_VERDICTS = {
  clean = true,
  flaky = true,
  ["known-red"] = true,
  regression = true,
  unclassified = true,
  ["docs-only"] = true,
  empty = true,
  ["nothing-affected"] = true,
}

local SYSTEMS = { windows = true, linux = true, macos = true }

---How many files of `ci-commit/` and `ci-proofs/` are read at most, the youngest first, to find one that can be used.
M.MAX_KEPT_READS = 8

local NIL = vim.NIL

local plugin_root = vim.fs.dirname(
  vim.fs.dirname(
    vim.fs.dirname(vim.fs.dirname(testing_paths.norm(debug.getinfo(1, "S").source:sub(2))))
  )
)
M.PLUGIN_ROOT = plugin_root

local json = require("lib.nvim.json.canonical")
local findings_of = require("testing.export.findings")

---@type Lib.Contract.Doc|nil
local builder_cache

---Head, seal, canonical bytes and the 8 MiB limit are `lib.nvim.contract.doc`'s; what a document contains is this
---module's.
---@return Lib.Contract.Doc
local function builder()
  if not builder_cache then
    builder_cache = require("lib.nvim.contract.doc").new({
      plugin = M.PLUGIN,
      schema = M.SCHEMA_VERSION,
      scope_key = "source",
      engine_version = M.ENGINE_VERSION,
      plugin_root = plugin_root,
      max_bytes = M.MAX_DOC_BYTES,
    })
  end
  return builder_cache
end

---The time a document is stamped with (UTC, `YYYY-MM-DDTHH:MM:SSZ`). A seam: golden files set a fixed one.
---@return string
function M.clock()
  return builder().clock()
end

---What the head says about the engine (same seam, same reason).
---@return { version: string, git: string, nvim: string }
function M.engine_info()
  return builder().engine_info()
end

---The key of a repository in every document: `<basename>-<12 hex>` of the directory name and the repository's
---identity (`M.deps.identity`), never of its absolute path. The same repository below another folder, in a second
---clone or on another machine has the same key, and the key gives away no path of this machine.
---@param dir string
---@param identity string|nil
---@return string
function M.repo_key(dir, identity)
  local name = vim.fs.basename(dir)
  local safe = name:gsub("[^%w_.%-]", "_")
  return safe .. "-" .. vim.fn.sha256(name .. "\n" .. (identity or "")):sub(1, 12)
end

---The checkout of a repository as `M.deps.head` sees it.
---@class Testing.Export.Head
---@field sha string Lower-case hex.
---@field branch string|nil
---@field dirty boolean|nil nil: unknown.

---The seams of the sources that are no files: git and the CI adapter.
---@class Testing.Export.Deps
---@field identity fun(dir: string): string|nil, string|nil
---@field key fun(dir: string): string
---@field shallow fun(dir: string): boolean
---@field unreadable fun(dir: string): boolean, string|nil
---@field head fun(dir: string): Testing.Export.Head|nil
---@field pushes fun(dir: string): integer[]|nil
---@field remote fun(repos: { dir: string, from_root: boolean }[], opts: { state_dir: string }): table[], table
---@field case_changes fun(dir: string): { file: string, state: string }[]|nil, string|nil

---Why a question to git has no answer: it ran out of time. The next export may get one, so a repository the export
---folder already holds keeps its entry (`earlier_entry`).
M.NO_ANSWER = "git did not answer within its limit (a loaded machine?)"
---The kind of the reason `M.update` gives when the folder has to be exported as a whole.
M.WHOLE = "whole"
---The kind of the reason `M.repo` gives when the checkout does not know the commit of `opts.remote_sha`.
M.UNKNOWN_COMMIT = "unknown_commit"
---How long `git status` of a repository may take in `prefetch` (it reads the whole tree; the other questions: 10 s).
M.STATUS_TIMEOUT_MS = 20000
---How long the export after a run of one repository (`M.update`) asks git for the pushes of the fleet, all of them
---together; those not read by then make the sum unknown.
M.PUSHES_BUDGET_MS = 10000
---When `M.update` stops asking for pushes (milliseconds of `vim.uv.hrtime`); nil: no limit but that of each question.
---@type integer|nil
local push_deadline

---What `prefetch` found per directory (the answers of the five git questions of a repository), or nil: asked one by
---one. Set for the duration of one build only.
---@type table<string, table<string, { code: integer, stdout: string, timed_out?: boolean }>>|nil
local prefetched

---The answer of a prefetched git question as `lib.nvim.git` gives it (trimmed output, nil when it failed or is empty).
---@param dir string
---@param field string
---@return string|nil text
---@return boolean known Whether the question was prefetched.
local function fetched(dir, field)
  local c = prefetched and prefetched[dir]
  local res = c and c[field]
  if not res or res.timed_out then
    return nil, false
  end
  if res.code ~= 0 or type(res.stdout) ~= "string" then
    return nil, true
  end
  local text = vim.trim(res.stdout)
  return text ~= "" and text or nil, true
end

---Whether git ran out of time in the prefetch for a question the entry of a repository needs. Where the export folder
---holds an entry of it, that one stays; asked again one after another, a fleet whose git did not answer took 10 s and
---more per repository (over 13 minutes after a verdict, 2026-12-24).
---@param dir string
---@return boolean
local function unanswered(dir)
  local c = prefetched and prefetched[dir] or {}
  for _, field in ipairs({ "roots", "status" }) do
    if c[field] and c[field].timed_out then
      return true
    end
  end
  return false
end

---Ask the git questions of every repository together instead of one after another: a fleet of 65 repositories
---needed ~14.5 s with 5 synchronous calls each. Three processes per repository (`status --porcelain=v2 --branch` gives
---the commit, the branch and whether the tree is dirty at once; the root commits; the shallow flag), at most
---`WINDOW` of them at a time. The answers are the same ones `M.deps.identity`, `shallow` and `head` give.
---@param dirs string[]
local function prefetch(dirs)
  local git = require("lib.nvim.git")
  local WINDOW = 32
  local cache = {}
  local queue = {}
  local ro = { timeout_ms = 10000, read_only = true, no_lazy_fetch = true }
  local st = { timeout_ms = M.STATUS_TIMEOUT_MS, read_only = true }
  for _, dir in ipairs(dirs) do
    cache[dir] = {}
    queue[#queue + 1] = { dir, "status", { "status", "--porcelain=v2", "--branch" }, st }
    queue[#queue + 1] = { dir, "roots", { "rev-list", "--max-parents=0", "HEAD" }, ro }
    queue[#queue + 1] = { dir, "shallow", { "rev-parse", "--is-shallow-repository" }, ro }
  end
  local next_job, running = 1, 0
  local function pump()
    while running < WINDOW and next_job <= #queue do
      local job = queue[next_job]
      next_job = next_job + 1
      running = running + 1
      local ropts = vim.deepcopy(job[4])
      ropts.dir = job[1]
      local okr = pcall(git.run_async, job[3], ropts, function(res)
        -- a question that failed or ran out of time (a loaded machine) is not an answer. Taken as "no root commit",
        -- it gave the repository another key and its file another name. It is asked again on its own; one that ran
        -- out of time only for a repository the export folder does not hold (`unanswered`)
        if res.code == 0 then
          cache[job[1]][job[2]] = res
        elseif res.timed_out or res.code == 124 then
          cache[job[1]][job[2]] = { code = 124, stdout = "", timed_out = true }
        end
        running = running - 1
        pump()
      end)
      if not okr then
        running = running - 1
      end
    end
  end
  pump()
  vim.wait(300000, function()
    return running <= 0 and next_job > #queue
  end, 2)
  prefetched = cache
end

---Replaced by a spec: the key of a repository, its head and the CI adapter.
---@type Testing.Export.Deps
M.deps = {
  ---The identity of a repository: its root commit (the smallest one when the history has several), nil outside git
  ---or without a commit. The same in every clone of the repository, wherever it lives. nil and why when git did not
  ---answer (its limit, 10 s) or failed for a repository that has a commit: the identity is then unknown, and a key
  ---made of it would be another than the repository's own.
  ---@param dir string
  ---@return string|nil identity
  ---@return string|nil problem
  identity = function(dir)
    local roots_text, known = fetched(dir, "roots")
    if known then
      local roots = {}
      for sha in (roots_text or ""):gmatch("%x+") do
        if #sha >= 40 then
          roots[#roots + 1] = sha:lower()
        end
      end
      table.sort(roots)
      return roots[1]
    end
    local git = require("lib.nvim.git")
    local ro = { dir = dir, timeout_ms = 10000, read_only = true, no_lazy_fetch = true }
    local res = git.run({ "rev-list", "--max-parents=0", "HEAD" }, ro)
    local function timed_out(r)
      return r ~= nil and (r.timed_out == true or r.code == 124)
    end
    if timed_out(res) then
      return nil, M.NO_ANSWER
    end
    if not res or res.code ~= 0 or type(res.stdout) ~= "string" then
      -- no commit yet, or no repository: HEAD does not resolve either, and nil is the answer. A HEAD that does
      -- resolve means git failed to list the roots: the identity is unknown, not absent
      local head = git.run({ "rev-parse", "--verify", "--quiet", "HEAD" }, ro)
      if timed_out(head) then
        return nil, M.NO_ANSWER
      end
      if head and head.code == 0 then
        return nil, "git could not list the root commits"
      end
      return nil
    end
    local roots = {}
    for sha in res.stdout:gmatch("%x+") do
      if #sha >= 40 then
        roots[#roots + 1] = sha:lower()
      end
    end
    table.sort(roots)
    return roots[1]
  end,
  ---The pushes of a checkout (`testing.stats.pushes`: its reflog of origin/main), for the part `metrics`.
  ---nil: git ran out of time (within `push_deadline`, when one is set), they are unknown.
  ---@param dir string
  ---@return integer[]|nil
  pushes = function(dir)
    local left = push_deadline and math.floor(push_deadline - vim.uv.hrtime() / 1e6) or nil
    return require("testing.stats").pushes(dir, nil, left and math.max(left, 0) or nil)
  end,
  ---The files below `TESTS/cases` of a checkout that differ from its last commit (`git status`, read-only, with a
  ---time limit; `M.case_changes` reads it), as `{ file = <path below TESTS/cases>, state = "modified"|"new"|"deleted" }`
  ---sorted by `file`. A directory outside git (or without git on the PATH) has none: an empty list. nil and the reason
  ---when git ran out of time or failed: "nothing changed" would be a claim the engine cannot make then.
  ---@param dir string
  ---@return { file: string, state: string }[]|nil changes
  ---@return string|nil problem
  case_changes = function(dir)
    local git = require("lib.nvim.git")
    local ro =
      { dir = dir, timeout_ms = M.CASES_GIT_TIMEOUT_MS, read_only = true, no_lazy_fetch = true }
    -- `git status --porcelain` names paths from the top of the repository: the prefix of `dir` below it is cut off
    local pre = git.run({ "rev-parse", "--show-prefix" }, ro)
    if pre and pre.timed_out then
      return nil, "git ran out of time"
    end
    if not pre or pre.code ~= 0 or type(pre.stdout) ~= "string" then
      return {}
    end
    -- `--no-renames`: a renamed case is its old file deleted and its new one new, both by their own names
    local res = git.run({
      "status",
      "--porcelain",
      "-z",
      "--untracked-files=all",
      "--no-renames",
      "--",
      M.CASES_DIR,
    }, ro)
    if not res or res.timed_out then
      return nil, "git ran out of time"
    end
    if res.code ~= 0 or type(res.stdout) ~= "string" then
      return nil, "git status failed: " .. vim.trim(((res.stderr or ""):match("^[^\n]*")) or "")
    end
    return M.case_states(git.parse_status(res.stdout), vim.trim(pre.stdout) .. M.CASES_DIR .. "/")
  end,
  ---The key of a repository (`M.repo_key` of its identity).
  ---@param dir string
  ---@return string
  key = function(dir)
    return M.repo_key(dir, M.deps.identity(dir))
  end,
  ---Whether the checkout is a shallow clone (`git rev-parse --is-shallow-repository`): its oldest commit is the
  ---shallow boundary, not the root commit, so its key differs from the key of a full clone. false outside git.
  ---@param dir string
  ---@return boolean
  shallow = function(dir)
    local text, known = fetched(dir, "shallow")
    if known then
      return text == "true"
    end
    local res = require("lib.nvim.git").run(
      { "rev-parse", "--is-shallow-repository" },
      { dir = dir, timeout_ms = 10000, read_only = true, no_lazy_fetch = true }
    )
    return res ~= nil
      and res.code == 0
      and type(res.stdout) == "string"
      and vim.trim(res.stdout) == "true"
  end,
  ---Whether the directory holds a `.git` that git cannot read: git is missing, refuses the repository (WSL2 on
  ---`/mnt/...`: "dubious ownership", `safe.directory`) or does not answer. Its identity is then nil and its key that
  ---of a directory without a commit, another key than the repository's own. false outside git and for a repository
  ---git reads (one without a commit too). The limit is that of the other git questions of the export (10 s, as
  ---`identity`): a git that does not answer `identity` in it gives the wrong key all the same.
  ---@param dir string
  ---@return boolean unreadable
  ---@return string|nil why What git did, for the warning.
  unreadable = function(dir)
    if not vim.uv.fs_stat(dir .. "/.git") then
      return false
    end
    local _, known = fetched(dir, "status")
    if known then
      return false
    end
    local res = require("lib.nvim.git").run(
      { "rev-parse", "--git-dir" },
      { dir = dir, timeout_ms = 10000, read_only = true, no_lazy_fetch = true }
    )
    if res and res.code == 0 then
      return false
    end
    if res and (res.timed_out or res.code == 124) then
      return true, M.NO_ANSWER
    end
    return true, "git missing, or refusing it: dubious ownership, safe.directory"
  end,
  ---The checkout now, nil outside git.
  ---@param dir string
  ---@return Testing.Export.Head|nil
  head = function(dir)
    local st, known = fetched(dir, "status")
    if known then
      -- `# branch.oid <sha>|(initial)`, `# branch.head <name>|(detached)`, then one line per changed path
      local sha, branch, dirty
      dirty = false
      for line in (st or ""):gmatch("[^\r\n]+") do
        local oid = line:match("^# branch%.oid (%x+)$")
        local name = line:match("^# branch%.head (.+)$")
        if oid then
          sha = oid
        elseif name then
          branch = name ~= "(detached)" and name or nil
        elseif line:sub(1, 1) ~= "#" then
          dirty = true
        end
      end
      if not sha then
        return nil
      end
      return { sha = sha:lower(), branch = branch, dirty = dirty }
    end
    local git = require("lib.nvim.git")
    local o = { dir = dir }
    local sha = git.head_hash(o)
    if not sha or not sha:match("^%x+$") then
      return nil
    end
    -- not `git.is_dirty`: it answers false for a status that failed, and "clean" is a claim then
    local res = git.run(
      { "status", "--porcelain" },
      { dir = dir, timeout_ms = 10000, read_only = true }
    )
    local dirty
    if res and res.code == 0 then
      dirty = vim.trim(res.stdout or "") ~= ""
    end
    return { sha = sha:lower(), branch = git.current_branch(o), dirty = dirty }
  end,
  ---The records of the CI adapter.
  ---@param repos { dir: string, from_root: boolean }[]
  ---@param opts { state_dir: string }
  ---@return table[] records
  ---@return table info
  remote = function(repos, opts)
    return require("testing.ci.remote").collect(repos, opts)
  end,
}

---The real seams, to tell a spec's stand-in from them.
local DEFAULT_DEPS = vim.tbl_extend("force", {}, M.deps)

-- ── small helpers ────────────────────────────────────────────────────────────

---@param v any
---@return any
local function nn(v)
  if v == nil then
    return NIL
  end
  return v
end

---@param v any
---@return string|nil
local function str(v)
  return type(v) == "string" and v or nil
end

---@param v any
---@return integer|nil
local function int(v)
  if type(v) == "number" and v == math.floor(v) and v >= 0 and v < 2 ^ 53 then
    return v
  end
  return nil
end

---@param ts any Seconds since the epoch.
---@return string|nil
local function iso(ts)
  if type(ts) ~= "number" or ts ~= ts or ts < 0 or ts > 4102444800 then
    return nil
  end
  return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(ts)) --[[@as string]]
end

---@param s any
---@return string|nil
local function time_text(s)
  if type(s) == "string" and s:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then
    return s
  end
  return nil
end

---@param s any
---@return string|nil
local function hex(s)
  if type(s) == "string" and #s <= 64 and s:match("^%x+$") then
    return s:lower()
  end
  return nil
end

---@param url any
---@return string|nil
local function github_url(url)
  if type(url) == "string" and #url <= 500 and url:match("^https://github%.com/[%w%-_./]+$") then
    return url
  end
  return nil
end

---A free text redacted as the IR redacts a message, every absolute path left `<PATH>`, bounded.
---@param s any
---@param dir string The repository (`<REPO>`).
---@param state_dir? string `<STATE>`.
---@param max? integer Default `NOTE_MAX`.
---@param keep_newlines? boolean
---@return string|nil
function M.clean(s, dir, state_dir, max, keep_newlines)
  if type(s) == "string" then
    s = M.redact_secrets(s)
  end
  return require("testing.ci.overview").clean(
    s,
    dir,
    state_dir,
    { max = max or M.NOTE_MAX, keep_newlines = keep_newlines }
  )
end

---The name of an environment variable whose value is a secret (a token, a password, a key).
local SECRET_NAME =
  { "TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "APIKEY", "AUTH", "CREDENTIAL" }

---A secret this short is no secret worth a placeholder (and would hit ordinary words).
M.SECRET_MIN = 8

---@type string[]|nil
local secrets_cache

---The values of the environment variables that hold a secret (`SECRET_NAME`), longest first. Cached while a document
---is built (`protect`), read fresh otherwise.
---Reading the whole environment here is why the header says `-- @cache-allow env` (as `testing.run.inproc` does for
---the same redaction): the values only become `<ENV>`, they never decide what else a document holds.
---@return string[]
function M.secrets()
  if secrets_cache then
    return secrets_cache
  end
  local out = {}
  for name, value in pairs(vim.fn.environ()) do
    local upper = type(name) == "string" and name:upper() or ""
    if type(value) == "string" and #value >= M.SECRET_MIN then
      for _, part in ipairs(SECRET_NAME) do
        if upper:find(part, 1, true) then
          out[#out + 1] = value
          break
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if #a ~= #b then
      return #a > #b
    end
    return a < b
  end)
  return out
end

---@type string[]|nil
local tokens_cache

---The tokens the CI adapter used while this document is built (`info.token` of `testing.ci.remote.collect`, whatever
---its source: `$TESTING_GITHUB_TOKEN`, `gh auth token`), longest first. Empty outside a document (`protect`).
---@return string[]
function M.tokens()
  return tokens_cache or {}
end

---Remember the token the CI adapter used for the document being built: it is redacted as a value (`<TOKEN>`) and
---the leak detector refuses a document that still holds it. Ignored outside a document and when shorter than
---`M.SECRET_MIN`.
---@param token any
local function note_token(token)
  if not tokens_cache or type(token) ~= "string" or #token < M.SECRET_MIN then
    return
  end
  for _, t in ipairs(tokens_cache) do
    if t == token then
      return
    end
  end
  tokens_cache[#tokens_cache + 1] = token
  table.sort(tokens_cache, function(a, b)
    if #a ~= #b then
      return #a > #b
    end
    return a < b
  end)
end

---A free text with the token of the CI adapter replaced by `<TOKEN>` and every secret of the environment (a bare
---value, not only `NAME=value`) by `<ENV>`.
---@param s string
---@return string
function M.redact_secrets(s)
  for _, v in ipairs(M.tokens()) do
    if s:find(v, 1, true) then
      s = s:gsub(vim.pesc(v), "<TOKEN>")
    end
  end
  for _, v in ipairs(M.secrets()) do
    if s:find(v, 1, true) then
      s = s:gsub(vim.pesc(v), "<ENV>")
    end
  end
  return s
end

---@param path string
---@return string|nil text
local function read_text(path)
  return require("lib.nvim.fs.read_bounded")(path, 16 * 1024 * 1024)
end

---The hash of a source file for `rev`, of its text with the paths of this machine replaced by their placeholders
---(the redaction of the IR): the same state in another checkout, below another home, has the same rev.
---@param text string|nil
---@param dir string
---@param state_dir? string
---@return string
local function sha_or_dash(text, dir, state_dir)
  if not text then
    return "-"
  end
  local redacted = require("testing.run.inproc").redact_text(text, dir, { state = state_dir })
  return vim.fn.sha256(redacted):sub(1, 16)
end

-- ── the sources of one repository ───────────────────────────────────────────

---@class Testing.Export.Sources
---@field st Testing.State
---@field green Testing.Green.Record|nil
---@field ci table|nil
---@field commit table|nil The youngest kept result of `testing ci commit` (`ci-commit/`), decoded.
---@field proof table|nil The youngest proof of a tree (`ci-proofs/`), decoded.
---@field notes string[]
---@field rev string The rev line of this repository.

---The youngest usable file of `<sdir>/<sub>/` (by the time it was written, then by name): its decoded document and its
---text. At most `M.MAX_KEPT_READS` files are read; `usable` decides.
---@param sdir string
---@param sub string
---@param usable fun(name: string, doc: table): boolean
---@return table|nil doc
---@return string|nil text
local function youngest(sdir, sub, usable)
  local dir = sdir .. "/" .. sub
  local ok_dir, iter = pcall(testing_paths.dir, dir)
  if not ok_dir then
    return nil
  end
  local found = {}
  for name, kind in iter do
    if kind == "file" and name:match("%.json$") then
      local st = vim.uv.fs_stat(dir .. "/" .. name)
      if st then
        found[#found + 1] = { name = name, mtime = st.mtime.sec * 1e9 + st.mtime.nsec }
      end
    end
  end
  table.sort(found, function(a, b)
    if a.mtime ~= b.mtime then
      return a.mtime > b.mtime
    end
    return a.name > b.name
  end)
  for i = 1, math.min(#found, M.MAX_KEPT_READS) do
    local text = read_text(dir .. "/" .. found[i].name)
    local okd, doc =
      pcall(vim.json.decode, text or "", { luanil = { object = true, array = true } })
    if okd and type(doc) == "table" and usable(found[i].name, doc) then
      return doc, text
    end
  end
  return nil
end

---A kept result of `testing ci commit` that goes into `ci_commit`.
---@param doc table
---@return boolean
local function usable_commit(_, doc)
  return COMMIT_VERDICTS[doc.verdict] == true and hex(doc.sha) ~= nil
end

---A proof of a tree (`ci-proofs/<tree>-<profile>.json`, green and complete; never a red record `.red.json`).
---@param name string
---@param doc table
---@return boolean
local function usable_proof(name, doc)
  return not name:match("%.red%.json$")
    and doc.verdict == "green"
    and doc.partial ~= true
    and hex(doc.tree) ~= nil
end

---@param dir string
---@param state_dir? string
---@param remote_rec? table
---@param key string
---@param no_local? boolean Read no local source (the workstation: no local runs there).
---@return Testing.Export.Sources
local function sources(dir, state_dir, remote_rec, key, no_local)
  local sopts = { state_dir = state_dir }
  local state = require("testing.state")
  local run = remote_rec and type(remote_rec.run) == "table" and remote_rec.run or {}
  local remote_line = ("remote:%s:%s:%s"):format(
    tostring(remote_rec and remote_rec.overall or "-"),
    tostring(run.id or "-"),
    tostring(run.updated_at or "-")
  )
  if no_local then
    return {
      st = state.new(dir),
      notes = {},
      rev = table.concat({ key, "local:off", remote_line }, "\t"),
    }
  end
  local sdir = require("testing.history").dir(dir, sopts)
  local st = state.load(dir, sopts)
  local notes = vim.list_slice(st.notes or {}, 1)
  local green, green_note = require("testing.run.green").load(dir, sopts)
  if green_note then
    notes[#notes + 1] = green_note
  end
  local ci_text = read_text(sdir .. "/ci.json")
  local ci
  if ci_text then
    local ok, decoded = pcall(vim.json.decode, ci_text)
    if ok and type(decoded) == "table" then
      ci = decoded
    else
      notes[#notes + 1] = sdir .. "/ci.json is not valid JSON: ignored"
    end
  end
  local commit, commit_text = youngest(sdir, "ci-commit", usable_commit)
  local proof, proof_text = youngest(sdir, "ci-proofs", usable_proof)
  local rev = table.concat({
    key,
    "last:" .. sha_or_dash(read_text(state.path(dir, sopts)), dir, state_dir),
    "green:"
      .. sha_or_dash(read_text(require("testing.run.green").path(dir, sopts)), dir, state_dir),
    "ci:" .. sha_or_dash(ci_text, dir, state_dir),
    "commit:" .. sha_or_dash(commit_text, dir, state_dir),
    "proof:" .. sha_or_dash(proof_text, dir, state_dir),
    remote_line,
  }, "\t")
  return {
    st = st,
    green = green,
    ci = ci,
    commit = commit,
    proof = proof,
    notes = notes,
    rev = rev,
  }
end

---@param st Testing.State
---@param green Testing.Green.Record|nil
---@return table|vim.NIL local
---@return table|vim.NIL counts
local function local_part(st, green)
  if not st.run and #st.cases == 0 then
    return NIL, NIL
  end
  local snap = require("testing.state").snapshot(st)
  local summary = json.object({})
  for _, s in ipairs(M.STATUSES) do
    summary[s] = int(snap.summary[s]) or 0
  end
  local verdict = "green"
  if snap.failed > 0 then
    verdict = "red"
  elseif snap.partial or summary.skip > 0 then
    verdict = "green-partial"
  end
  local flaky = 0
  for _, c in ipairs(st.cases) do
    if c.flaky then
      flaky = flaky + 1
    end
  end
  local commit = green and st.run and green.run == st.run and hex(green.sha) or nil
  return {
    run_id = nn(str(st.run)),
    ts = nn(iso(st.ts)),
    verdict = verdict,
    summary = summary,
    cases = snap.cases,
    files = snap.files,
    partial = snap.partial == true,
    stale = snap.stale,
    commit = nn(commit),
  }, { fail = snap.failed, flaky = flaky }
end

---@param doc table|nil The decoded `ci.json`.
---@param dir string
---@param state_dir? string
---@return table|vim.NIL
local function ci_local_part(doc, dir, state_dir)
  if not doc or not CI_VERDICTS[doc.verdict] then
    return NIL
  end
  local function bool(v)
    if type(v) == "boolean" then
      return v
    end
    return NIL
  end
  return {
    verdict = doc.verdict,
    profile = nn(M.clean(str(doc.profile), dir, state_dir)),
    partial = bool(doc.partial),
    commit = nn(hex(doc.commit)),
    tree = nn(hex(doc.tree)),
    dirty = bool(doc.dirty),
    first_red = nn(M.clean(str(doc.first_red), dir, state_dir)),
    time = nn(time_text(doc.time)),
  }
end

---Where a kept result was checked: `wsl` (`ci commit --wsl`, brought back from WSL2), else `snapshot` (a worktree of
---the commit on this system; `ci commit` and `ci --snapshot` never run in the working tree).
---@param doc table
---@return "snapshot"|"wsl"
local function origin_of(doc)
  return doc.from_wsl == true and "wsl" or "snapshot"
end

---@param v any
---@return string|vim.NIL
local function system_of(v)
  return type(v) == "string" and SYSTEMS[v] and v or NIL
end

---The youngest kept result of `testing ci commit` (`ci-commit/`, quick or full, any base, also from WSL2).
---@param doc table|nil
---@param dir string
---@param state_dir? string
---@return table|vim.NIL
local function ci_commit_part(doc, dir, state_dir)
  if not doc then
    return NIL
  end
  local run = type(doc.head) == "table" and doc.head or {}
  return {
    verdict = doc.verdict,
    sha = hex(doc.sha),
    base = nn(hex(doc.base)),
    quick = doc.quick == true,
    profile = nn(M.clean(str(doc.profile), dir, state_dir)),
    origin = origin_of(doc),
    system = system_of(doc.system or (doc.from_wsl == true and "linux" or run.os)),
    time = nn(time_text(run.time)),
  }
end

---The youngest proof of a tree (`ci-proofs/`: a green, complete run of `ci --snapshot`, a clean `ci commit`, WSL2).
---@param doc table|nil
---@param dir string
---@param state_dir? string
---@return table|vim.NIL
local function ci_proof_part(doc, dir, state_dir)
  if not doc then
    return NIL
  end
  return {
    tree = hex(doc.tree),
    commit = nn(hex(doc.commit)),
    profile = nn(M.clean(str(doc.profile), dir, state_dir)),
    origin = origin_of(doc),
    system = system_of(doc.os),
    time = nn(time_text(doc.time)),
  }
end

local REMOTE_STATES = {}
for _, s in ipairs({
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
}) do
  REMOTE_STATES[s] = true
end

---The note of a repository the CI adapter was asked about and gave no record for.
M.NO_RECORD = "the CI adapter gave no record (see remote.error)"

---@param rec table|vim.NIL|nil A record of the CI adapter; `vim.NIL`: asked, no record; nil: not asked.
---@param dir string
---@param state_dir? string
---@return table|vim.NIL
local function ci_remote_part(rec, dir, state_dir)
  if not rec then
    return NIL
  end
  if rec == NIL then
    -- asked, but the adapter gave no record for this directory (it failed, or skipped it): unknown, never "not asked"
    local none = json.object({})
    for _, sys in ipairs({ "ubuntu", "windows", "macos" }) do
      none[sys] = NIL
    end
    return {
      state = "unknown",
      repo = NIL,
      sha = NIL,
      branch = NIL,
      workflow = NIL,
      os = none,
      run = NIL,
      note = M.NO_RECORD,
    }
  end
  local function state_of(s)
    return REMOTE_STATES[s] and s or "unknown"
  end
  local os_ = json.object({})
  for _, sys in ipairs({ "ubuntu", "windows", "macos" }) do
    local cell = type(rec.os) == "table" and rec.os[sys] or nil
    if type(cell) == "table" then
      os_[sys] = {
        state = state_of(cell.state),
        url = nn(github_url(cell.url)),
        job = nn(M.clean(str(cell.job), dir, state_dir)),
      }
    else
      os_[sys] = NIL
    end
  end
  local run = NIL
  if type(rec.run) == "table" then
    local r = rec.run
    run = {
      id = nn(int(r.id)),
      url = nn(github_url(r.url)),
      status = nn(M.clean(str(r.status), dir, state_dir)),
      conclusion = nn(M.clean(str(r.conclusion), dir, state_dir)),
      created_at = nn(time_text(r.created_at)),
      updated_at = nn(time_text(r.updated_at)),
      event = nn(M.clean(str(r.event), dir, state_dir)),
      attempt = nn(int(r.attempt)),
    }
  end
  local repo = str(rec.owner) and str(rec.repo) and (rec.owner .. "/" .. rec.repo) or nil
  if repo and not repo:match("^[%w%-_.]+/[%w%-_.]+$") then
    repo = nil
  end
  return {
    state = state_of(rec.overall),
    repo = nn(repo),
    sha = nn(hex(rec.sha)),
    branch = nn(M.clean(str(rec.branch), dir, state_dir)),
    workflow = nn(M.clean(str(rec.workflow), dir, state_dir)),
    os = os_,
    run = run,
    note = nn(M.clean(str(rec.note), dir, state_dir)),
    -- the runner guard refused every job of the run, no test ran (`testing.ci.remote`): the one word, and only then.
    -- Absent otherwise, so a document without a refusal is the one it was; `state` stays `failure` for a reader that
    -- does not know the key.
    guard = rec.guard == "refused" and "refused" or nil,
    -- why, as the one word the guard wrote into the job's log; `unknown` when that log could not be read. Only
    -- beside `guard`, and only a word of the fixed set: no text of a log travels.
    guard_why = rec.guard == "refused" and M.GUARD_WHY[rec.guard_why] and rec.guard_why or nil,
  }
end

---The row of one repository and what its documents need besides.
---@param dir string Absolute.
---@param ctx { form: "local"|"export", state_dir?: string, remote: table<string, table>|nil, no_local?: boolean }
---@return table row
---@return Testing.Export.Sources src
local function row_of(dir, ctx)
  local rec = ctx.remote and ctx.remote[dir] or nil
  local key = M.deps.key(dir)
  local src = sources(dir, ctx.state_dir, rec, key, ctx.no_local)
  local h = M.deps.head(dir)
  local head = NIL
  if h then
    ---@type boolean|vim.NIL
    local dirty = NIL
    if type(h.dirty) == "boolean" then
      dirty = h.dirty -- `x and false or y` would turn a clean tree into unknown
    end
    head = {
      sha = nn(hex(h.sha)),
      branch = nn(M.clean(str(h.branch), dir, ctx.state_dir)),
      dirty = dirty,
    }
  end
  local loc, counts = local_part(src.st, src.green)
  local green = NIL
  if src.green then
    green = {
      run_id = src.green.run,
      ts = iso(src.green.ts) or "1970-01-01T00:00:00Z",
      sha = nn(hex(src.green.sha)),
    }
  end
  local row = {
    key = key,
    name = vim.fs.basename(dir),
    head = head,
    ["local"] = loc,
    last_green = green,
    ci_local = ci_local_part(src.ci, dir, ctx.state_dir),
    ci_commit = ci_commit_part(src.commit, dir, ctx.state_dir),
    ci_proof = ci_proof_part(src.proof, dir, ctx.state_dir),
    ci_remote = ctx.remote and ci_remote_part(rec or NIL, dir, ctx.state_dir) or NIL,
    counts = counts,
  }
  if ctx.form == "local" then
    row.root = dir
  end
  return row, src
end

-- ── heads, seal, leaks ───────────────────────────────────────────────────────

---@param kind string
---@param form "local"|"export"
---@param root? string Only in the local form.
---@return table
local function head(kind, form, root)
  local h = {
    schema = M.SCHEMA,
    plugin = M.PLUGIN,
    kind = kind,
    form = form,
    generated_at = M.clock(),
    engine = json.object(M.engine_info()),
    capabilities = vim.list_slice(M.CAPABILITIES, 1),
  }
  if form == "local" and root then
    h.root = root
  end
  return h
end

---The document of `testing call hello`: what this engine is, which versions of the contract it speaks (`schemas`, as
---numbers) and what it answers. A hub asks it before its first question (`appkit_hub::engine::probe`). It describes
---the engine, not a state: no `form`, `rev` or `digest`, and it reads nothing.
---@return table
function M.hello()
  return {
    schema = M.SCHEMA,
    plugin = M.PLUGIN,
    kind = "hello",
    generated_at = M.clock(),
    engine = json.object(M.engine_info()),
    schemas = { M.SCHEMA_VERSION },
    capabilities = vim.list_slice(M.HELLO_CAPABILITIES, 1),
  }
end

---Put `rev` and `digest` on a document (`lib.nvim.contract.doc`: the digest leaves out `generated_at` and `engine`).
---@param doc table
---@param lines string[]
---@return table
local function seal(doc, lines)
  local b = builder()
  return b.seal(doc, b.rev_of(lines))
end

---The document of `testing call finding --params`: the findings of one repository (`testing-finding/1`) in one
---document, for a hub that reads one document per question. Findings hold no absolute path, so it is the export form
---for every caller. Never in an export folder.
---@param key string The key of the repository.
---@param findings table[] The documents of `testing.finding`, sorted by `fp`.
---@return table
function M.findings(key, findings)
  local doc = head("findings", "export")
  doc.repo = key
  doc.findings = findings
  local lines = { key }
  for _, f in ipairs(findings) do
    lines[#lines + 1] = f.fp
  end
  return seal(doc, lines)
end

---The document `links.json` of an export folder: which tasks name its findings (`testing.export.findings.links`).
---@param found { answer: string, links: table[] }
---@return table
local function links_doc(found)
  local doc = head("links", "export")
  doc.answer = found.answer
  doc.links = found.links
  local lines = { found.answer }
  for _, e in ipairs(found.links) do
    lines[#lines + 1] = ("%s %d"):format(e.fp, e.private)
    for _, t in ipairs(e.tasks) do
      lines[#lines + 1] = ("%s %s %s"):format(t.id, t.status, t.location)
    end
  end
  return seal(doc, lines)
end

---The state of each file below `base` in a map of `lib.nvim.git.parse_status` (taken with `--no-renames`), against
---the last commit: `new` (not in it: untracked, or added to the index), `deleted` (gone from the worktree or the
---index), `modified` (anything else that differs, a conflict too). A file added and then deleted again is in neither
---the commit nor the worktree: not named. Ignored files are never named.
---@param map table<string, { code: string }>
---@param base string The path of the folder from the top of the repository, with a trailing `/`.
---@return { file: string, state: string }[] sorted by `file`
function M.case_states(map, base)
  local out = {}
  for path, entry in pairs(map) do
    local name = path:sub(1, #base) == base and path:sub(#base + 1) or ""
    local code = entry.code or ""
    local x, y = code:sub(1, 1), code:sub(2, 2)
    local state
    if code == "??" then
      state = "new"
    elseif code == "!!" or (x == "A" and y == "D") then
      state = nil
    elseif x == "A" then
      state = "new"
    elseif x == "D" or y == "D" then
      state = "deleted"
    else
      state = "modified"
    end
    if state and name ~= "" and name:sub(-1) ~= "/" then
      out[#out + 1] = { file = name, state = state }
    end
  end
  table.sort(out, function(a, b)
    return a.file < b.file
  end)
  return out
end

---The document of `testing call cases`: the files of `TESTS/cases` of one repository that differ from its last
---commit, so that an editor can mark them without running git itself. Only names below the folder, so it is the
---export form for every caller. Never in an export folder.
---@param key string The key of the repository.
---@param files { file: string, state: string }[] `M.deps.case_changes`, sorted by `file`.
---@param results? { file: string, id: string, status: string, ts: string, message?: string, duration_ms: integer }[]
---The last result of each case that `testing sheets run` ran (`testing.sheet.results.cases`), sorted by `file`.
---@param features? { id: string, title: string }[] The feature catalog in its order; nil: the repository has none.
---@return table
function M.cases(key, files, results, features)
  local doc = head("cases", "export")
  doc.repo = key
  doc.files = files
  local lines = { key }
  for _, f in ipairs(files) do
    lines[#lines + 1] = f.state .. " " .. f.file
  end
  if results then
    doc.results = results
    for _, r in ipairs(results) do
      lines[#lines + 1] = table.concat({
        "result",
        r.file,
        r.status,
        r.ts,
        tostring(r.duration_ms),
        r.message or "",
      }, " ")
    end
  end
  if features then
    doc.features = features
    for _, f in ipairs(features) do
      lines[#lines + 1] = "feature " .. f.id .. " " .. f.title
    end
  end
  return seal(doc, lines)
end

---@param s string
---@return string
local function slashes(s)
  return (s:gsub("\\", "/"))
end

---Whether `s` holds an absolute path right after a `>` that closes no placeholder (`<nil>/etc/x`, not `<REPO>/x`).
---@param s string
---@return boolean
function M.after_tag(s)
  local placeholders = require("testing.ci.overview").PLACEHOLDERS
  local init = 1
  while true do
    local i = s:find(">/[%w._%-]", init)
    if not i then
      return false
    end
    local tag = s:sub(1, i - 1):match("<([%w_%-]+)$")
    if not (tag and placeholders[tag]) then
      return true
    end
    init = i + 1
  end
end

---Whether `low` holds the directory `root` (both lower case, forward slashes) as a whole path: where a path can
---begin (not the `/root` inside `TESTS/root/x`) and up to the end of a segment (not the `/root` of `/rootless`).
---@param low string
---@param root string
---@return boolean
function M.find_root(low, root)
  local init = 1
  while true do
    local i, j = low:find(root, init, true)
    if not i then
      return false
    end
    local before = i > 1 and low:sub(i - 1, i - 1) or ""
    local after = low:sub(j + 1, j + 1)
    local starts = before == "" or not before:find("[%w._~%-/<>]")
    -- a root that starts with a letter (`c:/users/x`) begins at any character that is no part of a word
    if root:find("^%a") then
      starts = before == "" or not before:find("[%w_]")
    end
    if starts and (after == "" or not after:find("[%w._%-]")) then
      return true
    end
    init = i + 1
  end
end

---The fields that hold a name the user chose and that are never redacted: the name and the key of a repository and
---the path of a file of the export folder (`repos/<key>.json`). The user name is no leak there.
---@param path string Where in the document (`$.repos[0].name`).
---@return boolean
function M.is_name_field(path)
  return path:match("^%$%.repos%[%d+%]%.name$") ~= nil
    or path:match("^%$%.repos%[%d+%]%.key$") ~= nil
    or path == "$.repo.name"
    or path == "$.repo.key"
    or path:match("^%$%.files%[%d+%]%.path$") ~= nil
end

---The things of this machine an export must not contain, found in every string (and key) of a document: a drive
---path, a UNC path, an absolute POSIX path, the home directory, the user name, one of `ctx.roots` (any slash, any
---case). The answer names WHERE (`$.repos[1].ci_remote.note`) and WHAT, never the text itself.
---@param doc any A document (or any decoded value).
---@param ctx? { roots?: string[], home?: string, user?: string, secrets?: string[], tokens?: string[] } `secrets`:
---default `M.secrets()`; `tokens`: default `M.tokens()` (the token the CI adapter used for this document).
---@return { path: string, what: string }[]
function M.leaks(doc, ctx)
  ctx = ctx or {}
  local home = ctx.home or vim.uv.os_homedir()
  local user = ctx.user
  if user == nil then
    local ok, pw = pcall(vim.uv.os_get_passwd)
    user = ok and type(pw) == "table" and pw.username or vim.env.USERNAME or vim.env.USER
  end
  local needles = {}
  local function need(s, what)
    if type(s) == "string" and #s >= 3 then
      needles[#needles + 1] = { text = slashes(s):lower():gsub("/+$", ""), what = what }
    end
  end
  need(home, "the home directory")
  for _, r in ipairs(ctx.roots or {}) do
    need(r, "a root of this machine")
  end
  local user_pat = type(user) == "string"
      and #user >= 3
      and ("%f[%w]" .. vim.pesc(user:lower()) .. "%f[%W]")
    or nil
  local secrets = ctx.secrets or M.secrets()
  local tokens = ctx.tokens or M.tokens()
  local found = {}
  local function check(s, path)
    local function hit(what)
      found[#found + 1] = { path = path, what = what }
    end
    if s:find("%f[%w]%a:[\\/]") then
      return hit("a drive path")
    end
    if s:lower():find("%f[%w]file:/") then
      return hit("a file URI")
    end
    if s:find("\\\\[%w._%-]") or (" " .. s):find("[^%w._~%-/\\<>:]//[%w._%-]") then
      return hit("a UNC path")
    end
    if (" " .. s):find("[^%w._~%-/\\<>]/[%w._%-]") or M.after_tag(s) then
      return hit("an absolute path")
    end
    local low = slashes(s):lower()
    for _, n in ipairs(needles) do
      if M.find_root(low, n.text) then
        return hit(n.what)
      end
    end
    for _, v in ipairs(tokens) do
      if s:find(v, 1, true) then
        return hit("the token of the CI adapter")
      end
    end
    for _, v in ipairs(secrets) do
      if s:find(v, 1, true) then
        return hit("a secret of the environment")
      end
    end
    -- the owner of a GitHub repository may be spelled like the local user: a link or `owner/name` is no leak; the
    -- name and the key of a repository and the path of its file are the names the user chose, never redacted
    if
      user_pat
      and not s:match("^https://github%.com/")
      and not path:match("%.ci_remote%.repo$")
      and not M.is_name_field(path)
    then
      if s:lower():find(user_pat) then
        return hit("the user name")
      end
    end
  end
  local function walk(v, path)
    if type(v) == "string" then
      check(v, path)
    elseif type(v) == "table" and v ~= NIL then
      if vim.islist(v) and next(v) ~= nil then
        for i, x in ipairs(v) do
          walk(x, ("%s[%d]"):format(path, i - 1))
        end
      else
        local keys = vim.tbl_keys(v)
        table.sort(keys, function(a, b)
          return tostring(a) < tostring(b)
        end)
        for _, k in ipairs(keys) do
          local where = path .. "." .. tostring(k)
          if type(k) == "string" then
            check(k, where)
          end
          walk(v[k], where)
        end
      end
    end
  end
  walk(doc, "$")
  return found
end

---Refuse an export document that still holds something of this machine.
---@param doc table
---@param roots string[]
---@param state_dir? string
---@return string|nil problem
local function refuse_leaks(doc, roots, state_dir)
  local all = vim.list_slice(roots, 1)
  if state_dir then
    all[#all + 1] = state_dir
  end
  local leaks = M.leaks(doc, { roots = all })
  if #leaks == 0 then
    return nil
  end
  local shown = {}
  for i = 1, math.min(#leaks, 5) do
    shown[i] = ("%s (%s)"):format(leaks[i].path, leaks[i].what)
  end
  return ("the %s document would leak a path of this machine: %s%s"):format(
    tostring(doc.kind),
    table.concat(shown, ", "),
    #leaks > 5 and (", ... %d more"):format(#leaks - 5) or ""
  )
end

-- ── the repository list (the index of the fleet) ────────────────────────────

---@class Testing.Export.Selection
---@field roots? string[] Repositories named directly.
---@field repos_roots? string[] Every repository below these (the detection of `testing ci overview`).
---@field include? string[] Also these names below a repos root (added to the default `lib.nvim`).
---@field exclude? string[] Leave these names out.
---@field clones? boolean Keep every checkout of a repository (no git is asked which one is the newest).

---The repositories of a selection, sorted by name, and how many were left out (vaults, excludes).
---@param sel Testing.Export.Selection
---@return string[]|nil dirs
---@return { excluded: string[], missing: string[], merged?: string[] }|string info_or_problem
function M.resolve(sel)
  local overview = require("testing.ci.overview")
  local cfg = vim.deepcopy(require("testing.config.DEFAULTS").project.ci_overview)
  -- `resolve` reads the four lists only; the flags of the overview's own command line are off
  local dirs, info = overview.resolve({
    roots = sel.roots or {},
    repos_roots = sel.repos_roots or {},
    include = sel.include or {},
    exclude = sel.exclude or {},
    json = false,
    no_remote = false,
    help = false,
  }, cfg)
  if not dirs or #dirs < 2 or sel.clones then
    return dirs, info
  end
  -- two checkouts of one GitHub repository are one repository (as in `testing ci overview`): the newer one is
  -- exported, git only; a checkout whose origin cannot be read is kept
  local list = {}
  for i, dir in ipairs(dirs) do
    list[i] = { dir = dir, from_root = false }
  end
  local okd, kept = pcall(require("testing.ci.remote").dedupe_clones, list)
  if not okd then
    return dirs, info
  end
  local keep = {}
  for _, r in ipairs(kept) do
    keep[r.dir] = true
  end
  local merged, out = {}, {}
  for _, dir in ipairs(dirs) do
    if keep[dir] then
      out[#out + 1] = dir
    else
      merged[#merged + 1] = vim.fs.basename(dir)
    end
  end
  if type(info) == "table" then
    ---@cast info { excluded: string[], missing: string[], merged?: string[] }
    info.merged = merged
  end
  return out, info
end

---@class Testing.Export.Opts: Testing.Export.Selection
---@field form? "local"|"export" Default "export".
---@field state_dir? string The state directory (default `stdpath('state')`).
---@field remote? boolean Ask the CI adapter (default false).
---@field github_token? string The token the adapter takes before its own sources (a hub's, on stdin).
---@field remote_max_age? integer Seconds the adapter's stored answers are good for, without a request.
---@field remote_sha? string `M.repo` only, with `remote`: the commit `ci_remote` is about, instead of the head of
---`origin/<branch>`. Everything else of the document stays that of the checkout.
---@field previous? fun(path: string): string|nil `export` only: the text of a file of the export folder as it is now
---(nil: none). A document whose digest did not change keeps that file's `generated_at` and `engine`, so an
---unchanged state is the same bytes (no git diff in a results repository).
---@field only? string `testing.export.folder` only: the repository (or a worktree of it) whose entry is made anew; the
---others stay as the folder holds them (`M.update`).
---@field metrics_file? string|false The metrics of the heavy runs (`testing.metrics`) the part `metrics` of each
---repository reads; nil: the user's file (`TESTING_METRICS_FILE`, else the data folder; `TESTING_METRICS=off` reads
---none), false: none (the part is null). A spec always names its own file or false.
---@field no_local? boolean Read no local result (`last.json`, `last_green.json`, `ci.json`): `local`, `last_green`,
---`ci_local`, `counts` are `null`, `cases_red` is 0 and `local_read` is false. The workstation, where nothing runs.
---@field classes? table The export form only: the options of `lib.nvim.data_classes.load` (`path`, `dir`, `env`, `os`);
---nil reads this device's `areas.json`. A spec always names its own file.
---@field lock? { timeout_ms?: integer, stale_ms?: integer } `testing.export.folder` only: the wait for the folder's lock (specs).
---@field blocked? table<string, true> `testing.export.folder` only: the keys of the repositories whose file in the
---export folder is someone else's (in the way, not listed in its manifest): left out of the fleet and counted in
---`excluded_by.selection`.
---@field blocked_findings? table<string, true> `testing.export.folder` only: the findings whose file in the folder is
---someone else's (by `fp`): left out and counted in `findings.omitted`.
---@field find_tasks? fun(refs: string[]): table|nil, string|nil, string|nil The question to the task vault (`tasks call
---find`), asked at most once per export (`testing.export.findings`); nil: no vault. A spec never names a real one.
---@field on_blocked? fun(key: string) Told about each repository `blocked` left out.
---@field warn? fun(msg: string) The export form only: told about what does not go into a document but the user should
---know (a shallow clone, whose key differs from that of a full clone). The commands print it on stderr.

---Shallow clones among the repositories of an export: their key is made of the shallow boundary, not of the root
---commit, so it differs from the key of a full clone of the same repository. Said through `opts.warn`, never in a
---document (the key stays what it is: the decision is to export from full clones).
---@param dirs string[]
---@param opts Testing.Export.Opts
local function warn_shallow(dirs, opts)
  if type(opts.warn) ~= "function" then
    return
  end
  for _, dir in ipairs(dirs) do
    local okc, shallow = pcall(M.deps.shallow, dir)
    if okc and shallow == true then
      opts.warn(
        (
          "%s is a shallow clone: its key %s is made of its oldest fetched commit, not of the root commit, and"
          .. " differs from the key of a full clone of the same repository; export from a full clone"
          .. " (git fetch --unshallow)"
        ):format(vim.fs.basename(dir), M.deps.key(dir))
      )
    end
  end
end

---Why the key of a repository cannot be made (`M.deps.unreadable`, `M.deps.identity`), or nil.
---@param dir string
---@return string|nil why
---@return string what
local function no_key(dir)
  local okc, bad, why = pcall(M.deps.unreadable, dir)
  if okc and bad == true then
    return type(why) == "string" and why or "git missing, not answering, or refusing it",
      "has a .git that git cannot read"
  end
  if vim.uv.fs_stat(dir .. "/.git") then
    -- git reads it, but its root commit did not come (a timeout under load): the same wrong key
    local oki, id, problem = pcall(M.deps.identity, dir)
    if oki and id == nil and type(problem) == "string" then
      return problem, "git gave no root commit"
    end
  end
  return nil, ""
end

---@class Testing.Export.Earlier The export folder as it is now, every file checked against the manifest.
---@field fleet table The decoded `fleet.json`.
---@field paths string[] The files of the manifest.
---@field file fun(path: string): Testing.Export.File|nil, table|nil The bytes and the decoded document; nil: not the ones the manifest lists.
---@field rows table<string, table> The rows of the fleet by repository name.

---The export folder an export replaces, read through `opts.previous`; nil when there is none, when it is of another
---schema or form, or when two rows have one name (a row could not be told from the other).
---@param opts Testing.Export.Opts
---@return Testing.Export.Earlier|nil
local function earlier(opts)
  if not opts.previous then
    return nil
  end
  local function text_of(path)
    local okp, text = pcall(opts.previous, path)
    return okp and type(text) == "string" and text or nil
  end
  local mtext = text_of(M.MANIFEST)
  local manifest = mtext and M.read(mtext)
  if not manifest or manifest.schema ~= M.SCHEMA or manifest.kind ~= "manifest" then
    return nil
  end
  local listed, paths = {}, {}
  for _, f in ipairs(type(manifest.files) == "table" and manifest.files or {}) do
    if type(f) ~= "table" or type(f.path) ~= "string" then
      return nil
    end
    listed[f.path] = f.sha256
    paths[#paths + 1] = f.path
  end
  local function file(path)
    local text = listed[path] and text_of(path)
    local sum = text and vim.fn.sha256(text)
    if not text or sum ~= listed[path] then
      return nil
    end
    if findings_of.fp_of(path) then
      local okj, found = pcall(vim.json.decode, text)
      if not okj or type(found) ~= "table" or found.schema ~= require("testing.finding").SCHEMA then
        return nil
      end
      return { path = path, text = text, sha256 = sum, bytes = #text }, found
    end
    local doc = M.read(text)
    if
      not doc
      or doc.schema ~= M.SCHEMA
      or doc.form ~= "export"
      or type(doc.digest) ~= "string"
    then
      return nil
    end
    return { path = path, text = text, sha256 = sum, bytes = #text }, doc
  end
  local _, fleet = file("fleet.json")
  if not fleet or fleet.kind ~= "fleet" or type(fleet.repos) ~= "table" then
    return nil
  end
  local rows = {}
  for _, row in ipairs(fleet.repos) do
    if type(row) ~= "table" or type(row.name) ~= "string" or type(row.key) ~= "string" then
      return nil
    end
    if rows[row.name] then
      return nil
    end
    rows[row.name] = row
  end
  return { fleet = fleet, paths = paths, file = file, rows = rows }
end

---What the export folder holds of a repository: its row and its document.
---@class Testing.Export.Kept
---@field row table
---@field file Testing.Export.File
---@field doc table
---@field findings table<string, { file: Testing.Export.File, doc: table }> Its findings, by path.

---@param old Testing.Export.Earlier|nil
---@param dir string
---@return Testing.Export.Kept|nil
local function earlier_entry(old, dir)
  local row = old and old.rows[vim.fs.basename(dir)]
  if not old or not row then
    return nil
  end
  local file, doc = old.file("repos/" .. row.key .. ".json")
  if not file or not doc or doc.kind ~= "repo" then
    return nil
  end
  local found = {}
  for _, fp in ipairs(type(doc.findings) == "table" and doc.findings.fps or {}) do
    local path = findings_of.path(tostring(fp))
    local ffile, fdoc = old.file(path)
    if not ffile then
      return nil
    end
    found[path] = { file = ffile, doc = fdoc }
  end
  return { row = row, file = file, doc = doc, findings = found }
end

---@param opts Testing.Export.Opts
---@param dir string
---@param why string
local function warn_kept(opts, dir, why)
  if type(opts.warn) == "function" then
    opts.warn(
      ("%s: %s: its entry stays as the export before wrote it"):format(vim.fs.basename(dir), why)
    )
  end
end

---Leave out of an export form the repositories whose `.git` git cannot read (`M.deps.unreadable`) or whose root
---commit git did not give (`M.deps.identity` with a problem: a timeout under load): their key would
---be made without the root commit and differ from their own, and the export would write a second, orphaned file for
---each beside the real one (ten of them on 2026-12-07, a run whose git answered nothing). Each is said through
---`opts.warn` and counted in `excluded_by.selection`, never named in a document. When git reads none of them, nothing
---is exported: an error.
---@param dirs string[]
---@param opts Testing.Export.Opts
---@param old? Testing.Export.Earlier The export folder: a repository git did not answer for in time, and that is in it,
---keeps its entry instead of being left out.
---@return string[] kept
---@return string[] left The directories left out.
---@return table<string, Testing.Export.Kept> as_before By directory (each is in `kept` too).
local function drop_unreadable(dirs, opts, old)
  local kept, left, as_before = {}, {}, {}
  local n_before = 0
  for _, dir in ipairs(dirs) do
    local entry = unanswered(dir) and earlier_entry(old, dir) or nil
    local why, what
    if not entry then
      why, what = no_key(dir)
      entry = why == M.NO_ANSWER and earlier_entry(old, dir) or nil
    end
    if entry then
      as_before[dir] = entry
      n_before = n_before + 1
      kept[#kept + 1] = dir
      warn_kept(opts, dir, M.NO_ANSWER)
    elseif why then
      left[#left + 1] = dir
      if type(opts.warn) == "function" then
        opts.warn(
          ("%s %s (%s): left out of the export, its key would not be the repository's own"):format(
            vim.fs.basename(dir),
            what,
            why
          )
        )
      end
    else
      kept[#kept + 1] = dir
    end
  end
  if #left > 0 and #kept == n_before then
    error(
      (
        "git cannot read any of the %d repositories (git missing, not answering, or refusing them: dubious"
        .. " ownership, safe.directory): nothing is exported, their keys would not be their own"
      ):format(#left),
      0
    )
  end
  return kept, left, as_before
end

---`info` of `M.resolve` with the directories `drop_unreadable` left out counted as not selected.
---@param info { excluded: string[], missing: string[] }
---@param left string[]
---@return { excluded: string[], missing: string[] }
local function with_left(info, left)
  if #left == 0 then
    return info
  end
  local copy = vim.tbl_extend("force", {}, info)
  copy.excluded = vim.list_extend(vim.list_slice(info.excluded or {}), left)
  return copy
end

---The CI adapter's records by directory, and what the document says about asking it.
---@param dirs string[]
---@param opts Testing.Export.Opts
---@return table<string, table>|nil by_dir nil: not asked.
---@return { asked: boolean, error: string|vim.NIL }
local function ask_remote(dirs, opts)
  if not opts.remote then
    return nil, { asked = false, error = NIL }
  end
  if not pcall(require, "lib.nvim.net.github") then
    return nil, { asked = false, error = "lib.nvim has no net.github" }
  end
  local list = {}
  for i, dir in ipairs(dirs) do
    list[i] = { dir = dir, from_root = false }
  end
  local base = opts.state_dir or vim.fn.stdpath("state")
  local ok, records, info = pcall(M.deps.remote, list, {
    state_dir = base,
    token = opts.github_token,
    max_age = opts.remote_max_age,
    sha = opts.remote_sha,
  })
  -- the token the adapter used is a secret of this document from here on, whatever its source (`gh auth token`
  -- is no environment variable `M.secrets` could find): every text built later is redacted against it
  if ok and type(info) == "table" then
    note_token(info.token)
  end
  local where = dirs[1] or base
  if not ok then
    return {}, {
      asked = true,
      error = nn(M.clean("the CI adapter failed: " .. tostring(records), where, opts.state_dir)),
    }
  end
  local by_dir = {}
  for _, r in ipairs(records or {}) do
    if type(r) == "table" and type(r.dir) == "string" then
      by_dir[r.dir] = r
    end
  end
  local err = type(info) == "table"
      and info.token_error
      and M.clean("no GitHub token: " .. tostring(info.token_error), where, opts.state_dir)
    or nil
  return by_dir, { asked = true, error = nn(err) }
end

-- ── documents ────────────────────────────────────────────────────────────────

---What the data classes left out of a fleet in the export form; nil: not asked (the local form).
---@class Testing.Export.Classed
---@field n_private integer
---@field n_unclassified integer
---@field problem string|nil Why nothing (or less) could be released: no `areas.json`, an unusable one.

---Prefetch for the real git seams only (a spec that replaced one of them keeps its own answers); the answers live
---until the next build.
---@param dirs string[]
---@param one? boolean Also for a single repository.
local function prefetch_real(dirs, one)
  prefetched = nil
  if
    M.deps.identity == DEFAULT_DEPS.identity
    and M.deps.shallow == DEFAULT_DEPS.shallow
    and M.deps.head == DEFAULT_DEPS.head
    and #dirs > (one and 0 or 1)
  then
    pcall(prefetch, dirs)
  end
end

---The lines of the metrics file of one build, read once (reset by `protect`).
---@type { path: string|false, entries: table[] }|nil
local metrics_cache

---The lines of the metrics file an export reads (`opts.metrics_file`), once per build.
---@param opts Testing.Export.Opts
---@return table[]
local function metrics_entries(opts)
  local path = opts.metrics_file
  if path == nil then
    local metrics = require("testing.metrics")
    -- the reading side: a CI service or a heavy run around the export does not stop the reading, `off` does
    local m = metrics.from_env(function(name)
      if name == "CI" or name == require("testing.queue").TOKEN_ENV then
        return nil
      end
      return os.getenv(name)
    end)
    path = m and m.path or false
  end
  if metrics_cache and metrics_cache.path == path then
    return metrics_cache.entries
  end
  local entries = {}
  if path then
    local ok, read = pcall(require("testing.metrics").read, path)
    entries = ok and read or {}
  end
  metrics_cache = { path = path, entries = entries }
  return entries
end

---The part `metrics` of a repository (`testing.stats.export_part`).
---@param dir string
---@param opts Testing.Export.Opts
---@return table|vim.NIL metrics NIL: no line of this repository, or the local results were not read (the workstation).
---@return string line What the `rev` of the document follows.
local function metrics_of(dir, opts)
  if opts.no_local == true then
    return NIL, "metrics:off"
  end
  local part, line = require("testing.stats").export_part(
    metrics_entries(opts),
    -- the name the lines carry: a worktree counts for its main checkout (`metrics.repo_name`)
    require("testing.metrics").repo_name(dir),
    function()
      local ok, list = pcall(M.deps.pushes, dir)
      return ok and type(list) == "table" and list or nil
    end
  )
  return part or NIL, line
end

---The part `metrics` of the fleet: the same part as a repository's, from the lines of every repository of the
---document (one left out is not counted), the pushes summed over their checkouts. `fleet_metrics`.
---@param dirs string[]
---@param opts Testing.Export.Opts
---@return table|vim.NIL metrics NIL: no line of any of them, or the local results were not read (the workstation).
---@return string line What the `rev` of the document follows.
local function fleet_metrics_of(dirs, opts)
  if opts.no_local == true then
    return NIL, "metrics:off"
  end
  local names = {}
  for _, dir in ipairs(dirs) do
    names[require("testing.metrics").repo_name(dir)] = true
  end
  local part, line = require("testing.stats").export_part(metrics_entries(opts), names, function()
    -- one checkout whose pushes cannot be read makes the sum unknown, not smaller
    local all = {}
    for _, dir in ipairs(dirs) do
      local ok, list = pcall(M.deps.pushes, dir)
      if not ok or type(list) ~= "table" then
        return nil
      end
      vim.list_extend(all, list)
    end
    return all
  end)
  return part or NIL, line
end

---@param dirs string[]
---@param info { excluded: string[] }
---@param opts Testing.Export.Opts
---@param remote table<string, table>|nil
---@param remote_info table
---@param classed? Testing.Export.Classed
---@param as_before? table<string, Testing.Export.Kept> The repositories that keep the entry of the export before.
---@return table doc
---@return table<string, { row: table, src: Testing.Export.Sources, dir: string, kept?: Testing.Export.Kept }> by_key
local function build_fleet(dirs, info, opts, remote, remote_info, classed, as_before)
  local form = opts.form or "export"
  local root
  if form == "local" and #(opts.repos_roots or {}) == 1 and #(opts.roots or {}) == 0 then
    root = testing_paths.root(opts.repos_roots[1]):gsub("([^:/])/+$", "%1")
  end
  local doc = head("fleet", form, root)
  local rows, lines, by_key, kept, n_blocked = {}, {}, {}, {}, 0
  for _, dir in ipairs(dirs) do
    local before = as_before and as_before[dir]
    local row, src
    if before then
      row, src = before.row, { rev = before.doc.rev }
    else
      row, src = row_of(
        dir,
        { form = form, state_dir = opts.state_dir, remote = remote, no_local = opts.no_local }
      )
    end
    if opts.blocked and opts.blocked[row.key] then
      -- its file in the export folder is someone else's (`testing.export.folder`): left out, as if not selected
      n_blocked = n_blocked + 1
      if opts.on_blocked then
        opts.on_blocked(row.key)
      end
    elseif by_key[row.key] then
      error(
        (
          "two repositories have the key %s (%s and %s): the key is the directory name and the root commit, so"
          .. " two clones of the same repository (one checkout inside the other, the same repository below two"
          .. " roots) or two directories of that name without a commit cannot be told apart: export only one of"
          .. " them (name just one, or leave one root out)"
        ):format(row.key, by_key[row.key].dir, dir),
        0
      )
    end
    if not (opts.blocked and opts.blocked[row.key]) then
      by_key[row.key] = { row = row, src = src, dir = dir, kept = before }
      rows[#rows + 1] = row
      lines[#lines + 1] = src.rev
      kept[#kept + 1] = dir
    end
  end
  doc.repos = rows
  local metrics, metrics_line = fleet_metrics_of(kept, opts)
  doc.metrics = metrics
  lines[#lines + 1] = metrics_line
  local selection = #(info.excluded or {}) + n_blocked
  doc.excluded = selection + (classed and classed.n_private + classed.n_unclassified or 0)
  -- by reason, never by name; null: the data classes were not asked (a document that stays on this machine)
  doc.excluded_by = {
    selection = selection,
    private = classed and classed.n_private or NIL,
    unclassified = classed and classed.n_unclassified or NIL,
  }
  doc.classes = {
    checked = classed ~= nil,
    problem = nn(classed and M.clean(classed.problem, dirs[1] or ".", opts.state_dir) or nil),
  }
  doc.local_read = opts.no_local ~= true
  doc.remote = remote_info
  return seal(doc, lines), by_key
end

---@param c Testing.State.Case
---@param dir string
---@param state_dir? string
---@return table
local function case_of(c, dir, state_dir)
  local fails = {}
  for i, f in ipairs(c.fails or {}) do
    fails[i] = {
      line = nn(int(f.line)),
      msg = nn(M.clean(f.msg, dir, state_dir, M.TEXT_MAX)),
    }
  end
  local describe = {}
  for _, d in ipairs(c.describe or {}) do
    describe[#describe + 1] = M.clean(d, dir, state_dir) or ""
  end
  return {
    id = M.clean(c.id, dir, state_dir, 1000) or "",
    file = M.clean(c.file, dir, state_dir, 1000) or "",
    line = nn(int(c.line) ~= 0 and int(c.line) or nil),
    status = c.status,
    name = nn(M.clean(c.name, dir, state_dir)),
    describe = describe,
    duration_ms = type(c.duration_ms) == "number" and c.duration_ms >= 0 and c.duration_ms or 0,
    flaky = c.flaky == true,
    message = nn(M.clean(c.message, dir, state_dir, M.TEXT_MAX)),
    expected = nn(M.clean(c.expected, dir, state_dir, M.TEXT_MAX, true)),
    actual = nn(M.clean(c.actual, dir, state_dir, M.TEXT_MAX, true)),
    fails = fails,
    fails_total = nn(int(c.fails_total)),
  }
end

---Runs of a repository a document lists, newest first; `history.runs_omitted` counts the others.
M.MAX_HISTORY = 100

---The part `history` of a repository: its log (`testing.runlog`) as a document holds it. The statistics end at the last
---run, not at the clock: an export without a new run stays the same bytes (no commit in a results repository).
---@param dir string
---@param opts Testing.Export.Opts
---@return table|vim.NIL history NIL: the local results were not read (the workstation).
---@return string line What the `rev` of the document follows.
local function history_of(dir, opts)
  if opts.no_local == true then
    return NIL, "history:off"
  end
  local runlog = require("testing.runlog")
  local base = opts.state_dir and { state_dir = opts.state_dir } or nil
  local entries, days = runlog.read(runlog.path(dir, base))
  local last = entries[#entries]
  local clean = function(id)
    return M.clean(id, dir, opts.state_dir) or ""
  end
  local runs = {}
  for i = #entries, math.max(1, #entries - M.MAX_HISTORY + 1), -1 do
    local e = entries[i]
    local red = {}
    for j, id in ipairs(e.red) do
      red[j] = clean(id)
    end
    runs[#runs + 1] = {
      ts = os.date("!%Y-%m-%dT%H:%M:%SZ", e.ts),
      run = clean(e.run),
      kind = e.kind,
      scope = e.scope,
      verdict = e.verdict,
      ms = nn(e.ms),
      sha = nn(e.sha),
      dirty = e.dirty == nil and NIL or e.dirty,
      profile = nn(e.profile),
      red = red,
      red_more = e.red_more or 0,
    }
    -- optional in the schema: a run from before 2026-12-24, or one where no case ran or none was skipped, has none
    if e.slowest then
      local slowest = {}
      for j, c in ipairs(e.slowest) do
        slowest[j] = { id = clean(c.id), ms = c.ms }
      end
      runs[#runs].slowest = slowest
    end
    if e.skips then
      local skips = {}
      for reason, n in pairs(e.skips) do
        local key = clean(reason)
        key = key ~= "" and key or "other"
        skips[key] = (skips[key] or 0) + n
      end
      runs[#runs].skips = skips
    end
  end
  local s = runlog.stats(entries, days, last and last.ts or 0)
  local flaky, red_top = {}, {}
  for i, id in ipairs(s.flaky) do
    flaky[i] = clean(id)
  end
  for i, r in ipairs(s.red_top) do
    red_top[i] = { id = clean(r.id), n = r.n, n_full = r.n_full }
  end
  return {
    runs = runs,
    runs_omitted = math.max(0, #entries - #runs),
    stats = {
      period_days = s.period_days,
      n = s.n,
      green = s.green,
      red = s.red,
      previous = s.previous,
      ms_median = nn(s.ms_median),
      ms_p90 = nn(s.ms_p90),
      days = s.days,
      flaky = flaky,
      red_top = red_top,
      red_since = s.red_since and os.date("!%Y-%m-%dT%H:%M:%SZ", s.red_since) or NIL,
    },
  },
    ("history:%d:%s"):format(#entries, last and last.run or "-")
end

---`spec_files` of a `repo` document: what is known of each spec file, by name. When there are too many the red ones stay.
---@param st Testing.State
---@param dir string
---@param state_dir? string
---@return table[] list
---@return integer omitted
function M.spec_files_of(st, dir, state_dir)
  local states = require("testing.state").file_states(st)
  local red, rest = {}, {}
  for _, f in ipairs(states) do
    if #f.file <= M.SPEC_PATH_MAX then
      local held = f.status == "pass" or f.status == "xfail" or f.status == "skip"
      local into = held and rest or red
      into[#into + 1] = {
        file = M.clean(f.file, dir, state_dir, 1000) or "",
        status = f.status,
        stale = f.stale,
        ts = f.ts and os.date("!%Y-%m-%dT%H:%M:%SZ", f.ts) or NIL,
      }
    end
  end
  local list = vim.list_slice(vim.list_extend(red, rest), 1, M.MAX_SPEC_FILES)
  table.sort(list, function(a, b)
    return a.file < b.file
  end)
  return list, #states - #list
end

---@param dir string
---@param row table
---@param src Testing.Export.Sources
---@param opts Testing.Export.Opts
---@param remote_info table
---@param found? { docs: table[], omitted: integer }|false The findings beside it in an export folder (false: unknown);
---nil: the document stands alone and says nothing about them.
---@return table
local function build_repo(dir, row, src, opts, remote_info, found)
  local form = opts.form or "export"
  local doc = head("repo", form, dir)
  doc.repo = row
  local red = require("testing.state").failures(src.st)
  local cases = {}
  for i = 1, math.min(#red, M.MAX_CASES) do
    cases[i] = case_of(red[i], dir, opts.state_dir)
  end
  doc.cases = cases
  -- not read (the workstation): no red result was read, so 0; `local_read = false` says it is unknown. These are
  -- required integers of version 1: widening them to null would break a reader of version 1
  doc.cases_red = #red
  doc.cases_omitted = #red - #cases
  doc.spec_files, doc.spec_files_omitted = M.spec_files_of(src.st, dir, opts.state_dir)
  local notes = {}
  for _, n in ipairs(src.notes) do
    notes[#notes + 1] = M.clean(n, dir, opts.state_dir) or ""
  end
  doc.notes = notes
  doc.local_read = opts.no_local ~= true
  doc.remote = remote_info
  local history, history_line = history_of(dir, opts)
  doc.history = history
  local metrics, metrics_line = metrics_of(dir, opts)
  doc.metrics = metrics
  -- a spec that was edited since is stale without a new result
  local seen = {}
  for i, f in ipairs(doc.spec_files) do
    seen[i] = ("%s\t%s\t%s\t%s"):format(f.file, f.status, tostring(f.stale), tostring(f.ts))
  end
  local specs_line = "spec_files:" .. vim.fn.sha256(table.concat(seen, "\n")):sub(1, 16)
  local lines = { src.rev, history_line, metrics_line, specs_line }
  if found ~= nil then
    doc.findings = NIL
    lines[#lines + 1] = "findings:-"
    if found then
      local fps = {}
      for i, f in ipairs(found.docs) do
        fps[i] = f.fp
      end
      doc.findings = { fps = fps, omitted = found.omitted }
      lines[#lines] = ("findings:%d:%s"):format(found.omitted, table.concat(fps, ","))
    end
  end
  return seal(doc, lines)
end

---The document of a repository in an export folder and the documents of its findings, put into `docs`; the paths of the
---findings are new, never kept.
---@param docs table<string, table>
---@param dir string
---@param row table
---@param src Testing.Export.Sources
---@param o Testing.Export.Opts
---@param remote_info table
---@return table doc
local function add_repo(docs, dir, row, src, o, remote_info)
  -- the workstation: no local result was read, so nothing is known about its findings
  local found = o.no_local ~= true and findings_of.of(dir, o) or false
  local doc = build_repo(dir, row, src, o, remote_info, found)
  docs["repos/" .. row.key .. ".json"] = doc
  for _, f in ipairs(found and found.docs or {}) do
    docs[findings_of.path(f.fp)] = f
  end
  return doc
end

---Run `fn` with the secrets of the environment read once; an error becomes `nil, message`.
---@generic T
---@param fn fun(): T|nil, string|nil, string|nil
---@return T|nil
---@return string|nil err
---@return string|nil kind `M.REFUSED` when the data classes refused the document, else nil.
local function protect(fn)
  local outer, outer_tokens = secrets_cache, tokens_cache
  secrets_cache = nil
  secrets_cache = M.secrets()
  tokens_cache = {}
  local outer_metrics = metrics_cache
  metrics_cache = nil
  local ok, res, err, kind = pcall(fn)
  secrets_cache, tokens_cache = outer, outer_tokens
  metrics_cache = outer_metrics
  -- the git answers of a prefetch are the state of this build only
  prefetched, push_deadline = nil, nil
  if not ok then
    return nil, tostring(res)
  end
  return res, err, kind
end

---`protect` for a build that asks git about the directories it was given: a `GIT_DIR` of the environment would
---answer for another repository, one the data classes may not release (`testing.git_env`).
---@generic T
---@param fn fun(): T|nil, string|nil, string|nil
---@return T|nil
---@return string|nil err
---@return string|nil kind
local function build(fn)
  return require("testing.git_env").own_repo(function()
    return protect(fn)
  end)
end

---Run `fn` with the secrets of the environment read once (the redaction of a document built by another module).
---@param fn fun()
function M.with_secrets(fn)
  local _, err = protect(function()
    fn()
    return true
  end)
  if err then
    error(err, 0)
  end
end

---The kind of error of `M.repo` in the export form when the data classes of this device do not release the
---repository: a refusal (exit 2 of `testing call`), not a failure to build.
M.REFUSED = "refused"

---The `fleet` document. The export form holds only the repositories the data classes of this device release
---(`M.release`, as `M.export` does); the local form, which stays on this machine, holds all and does not ask.
---@param opts Testing.Export.Opts
---@return table|nil doc
---@return string|nil err
function M.fleet(opts)
  return build(function()
    local dirs, info = M.resolve(opts)
    if not dirs then
      return nil, tostring(info)
    end
    ---@cast info { excluded: string[], missing: string[] }
    local form = opts.form or "export"
    local released, classed = dirs, nil
    if form == "export" then
      released, classed = M.release(dirs, opts.classes)
    end
    prefetch_real(released)
    if form == "export" then
      local left
      released, left = drop_unreadable(released, opts)
      info = with_left(info, left)
      warn_shallow(released, opts)
    end
    local remote, remote_info = ask_remote(released, opts)
    local doc = build_fleet(released, info, opts, remote, remote_info, classed)
    if form == "export" then
      local problem = refuse_leaks(doc, dirs, opts.state_dir)
      if problem then
        return nil, problem
      end
    end
    return doc
  end)
end

---The `repo` document of one repository. In the export form a repository the data classes of this device do not
---release (`private`, `unclassified`) gives no document: `nil, why, M.REFUSED`.
---@param dir string
---@param opts Testing.Export.Opts
---@return table|nil doc
---@return string|nil err
---@return string|nil kind `M.REFUSED`: refused by the data classes.
function M.repo(dir, opts)
  return build(function()
    dir = testing_paths.root(dir):gsub("([^:/])/+$", "%1")
    if vim.fn.isdirectory(dir) ~= 1 then
      return nil, ("%s is not a directory"):format(dir)
    end
    local form = opts.form or "export"
    if form == "export" then
      local released, classed = M.release({ dir }, opts.classes)
      if #released == 0 then
        local class = classed.n_private > 0 and "private" or "unclassified"
        local why = classed.problem and ("; " .. classed.problem) or ""
        return nil,
          ("the data classes of this device do not release this repository (%s%s): no export form"):format(
            class,
            why
          ),
          M.REFUSED
      end
      drop_unreadable(released, opts)
      warn_shallow(released, opts)
    end
    local remote, remote_info = ask_remote({ dir }, opts)
    if opts.remote_sha and remote and remote[dir] and remote[dir].unknown_commit then
      return nil,
        ("commit %s is not known in this checkout"):format(opts.remote_sha),
        M.UNKNOWN_COMMIT
    end
    local row, src = row_of(
      dir,
      { form = form, state_dir = opts.state_dir, remote = remote, no_local = opts.no_local }
    )
    local doc = build_repo(dir, row, src, opts, remote_info)
    if form == "export" then
      local problem = refuse_leaks(doc, { dir }, opts.state_dir)
      if problem then
        return nil, problem
      end
    end
    return doc
  end)
end

---The note of a fleet whose device has no `areas.json`.
M.NO_AREAS = "no areas.json on this device: every repository is unclassified, none is exported"

---The repositories that may leave this machine, fail-closed (`lib.nvim.data_classes`): only `public` and `internal`;
---`private` and `unclassified` (no entry, no file, a file that cannot be used, a lib.nvim without the reader) stay.
---@param dirs string[]
---@param copts? table The options of `lib.nvim.data_classes.load` (nil: this device's file).
---@return string[] released
---@return Testing.Export.Classed classed
function M.release(dirs, copts)
  local classed = { n_private = 0, n_unclassified = 0 }
  local okl, dc = pcall(require, "lib.nvim.data_classes")
  if not okl then
    classed.n_unclassified = #dirs
    classed.problem = "lib.nvim has no data_classes (older than e1c872d): none is exported"
    return {}, classed
  end
  local classes = dc.load(copts or {})
  if classes.problem then
    -- the kind only: the problem text may name an area, and an area is often named like a repository
    classed.problem = ("areas.json cannot be used (%s): none is exported"):format(
      tostring(classes.kind or "invalid")
    )
  elseif classes.missing then
    classed.problem = M.NO_AREAS
  end
  local out = {}
  for _, dir in ipairs(dirs) do
    local class = classes:class_of_repo(dir)
    if class == "public" or class == "internal" then
      out[#out + 1] = dir
    elseif class == "private" then
      classed.n_private = classed.n_private + 1
    else
      classed.n_unclassified = classed.n_unclassified + 1
    end
  end
  return out, classed
end

---The canonical bytes of a document: compact (the form that is hashed and printed), or with `indent` (the form of
---a file: readable, one line per field, ends in a line feed). Bigger than 8 MiB is an error, never a cut document.
---@param doc table
---@param opts? { indent?: integer }
---@return string|nil text
---@return string|nil err
function M.encode(doc, opts)
  local text, err = builder().encode(doc, opts and opts.indent and { indent = opts.indent } or nil)
  if not text then
    return nil, err and err.message or "cannot encode the document"
  end
  if opts and opts.indent then
    text = text .. "\n"
  end
  return text
end

---A document whose content did not change since the file `path` of the export folder was written keeps that file's
---`generated_at` and `engine`: an unchanged state is then the same bytes. A file that does not read as a document of
---this contract, of the same kind, form and digest, changes nothing.
---@param doc table A sealed document.
---@param path string
---@param previous? fun(path: string): string|nil
local function carry(doc, path, previous)
  if not previous then
    return
  end
  local okp, text = pcall(previous, path)
  if not okp or type(text) ~= "string" then
    return
  end
  local old = M.read(text)
  if
    not old
    or old.schema ~= doc.schema
    or old.kind ~= doc.kind
    or old.form ~= doc.form
    or old.digest ~= doc.digest
    or not time_text(old.generated_at)
    or type(old.engine) ~= "table"
  then
    return
  end
  local e = old.engine
  if type(e.version) ~= "string" or type(e.git) ~= "string" or type(e.nvim) ~= "string" then
    return
  end
  doc.generated_at = old.generated_at
  doc.engine = json.object({ version = e.version, git = e.git, nvim = e.nvim })
end

---@class Testing.Export.File
---@field path string Relative to the export folder.
---@field text string The bytes (canonical, indented, LF).
---@field sha256 string
---@field bytes integer

---@class Testing.Export.Bundle
---@field files Testing.Export.File[] The documents, sorted by path (`fleet.json`, `repos/<key>.json`).
---@field manifest Testing.Export.File `testing-export.json`, to be written LAST.
---@field docs table<string, table> The documents by path (the manifest too).

---The digest of a document of the folder: its own, or for a finding (which has none) that of its canonical bytes.
---@param path string
---@param doc table
---@return string|nil digest
---@return string|nil err
local function digest_of(path, doc)
  if not findings_of.fp_of(path) then
    return doc.digest
  end
  local text, err = M.encode(doc)
  if not text then
    return nil, err
  end
  return "sha256:" .. vim.fn.sha256(text):sub(1, 16)
end

---The files of an export folder from its documents, the manifest over them.
---@param docs table<string, table> By path.
---@param kept table<string, Testing.Export.File> The documents that stay byte for byte as they are.
---@param o Testing.Export.Opts
---@return Testing.Export.Bundle|nil bundle
---@return string|nil err
local function bundle_of(docs, kept, o)
  local paths = vim.tbl_keys(docs)
  table.sort(paths, json.bytes_less)
  local files, entries, lines, contents = {}, {}, {}, {}
  for _, path in ipairs(paths) do
    local file = kept[path]
    if not file then
      carry(docs[path], path, o.previous)
      local text, err = M.encode(docs[path], { indent = 2 })
      if not text then
        return nil, ("%s: %s"):format(path, tostring(err))
      end
      file = { path = path, text = text, sha256 = vim.fn.sha256(text), bytes = #text }
    end
    local digest, derr = digest_of(path, docs[path])
    if not digest then
      return nil, ("%s: %s"):format(path, tostring(derr))
    end
    files[#files + 1] = file
    entries[#entries + 1] = { path = path, sha256 = file.sha256, bytes = file.bytes }
    contents[#contents + 1] = { path = path, digest = digest }
    lines[#lines + 1] = path .. "\t" .. digest
  end
  -- rev and digest of the manifest follow the CONTENT of its files (path and digest of each document), never their
  -- bytes: the bytes hold generated_at and engine, so an unchanged state keeps its manifest digest at any time
  local view = head("manifest", "export")
  view.files = contents
  seal(view, lines)
  local manifest = head("manifest", "export")
  manifest.files = entries
  manifest.rev, manifest.digest = view.rev, view.digest
  carry(manifest, M.MANIFEST, o.previous)
  local mtext, merr = M.encode(manifest, { indent = 2 })
  if not mtext then
    return nil, tostring(merr)
  end
  docs[M.MANIFEST] = manifest
  return {
    files = files,
    manifest = {
      path = M.MANIFEST,
      text = mtext,
      sha256 = vim.fn.sha256(mtext),
      bytes = #mtext,
    },
    docs = docs,
  }
end

---The files of an export folder with the links over its findings: a finding no repository of the folder names leaves (its
---repository left, or the finding is gone), then `links.json` is made and the rest is `bundle_of`.
---@param docs table<string, table>
---@param kept table<string, Testing.Export.File>
---@param o Testing.Export.Opts
---@param roots string[]
---@param old Testing.Export.Earlier|nil
---@return Testing.Export.Bundle|nil bundle
---@return string|nil err
local function finish(docs, kept, o, roots, old)
  local named = {}
  for path, doc in pairs(docs) do
    if path:sub(1, 6) == "repos/" and type(doc.findings) == "table" then
      for _, fp in ipairs(doc.findings.fps) do
        named[findings_of.path(fp)] = true
      end
    end
  end
  local found = {}
  for _, path in ipairs(vim.tbl_keys(docs)) do
    if findings_of.fp_of(path) then
      if named[path] then
        found[#found + 1] = docs[path]
      else
        docs[path], kept[path] = nil, nil
      end
    end
  end
  local before
  if old then
    before = select(2, old.file(findings_of.LINKS))
  end
  local links = links_doc(findings_of.links(found, before, o))
  local problem = refuse_leaks(links, roots, o.state_dir)
  if problem then
    return nil, problem
  end
  docs[findings_of.LINKS], kept[findings_of.LINKS] = links, nil
  return bundle_of(docs, kept, o)
end

---Everything an export folder holds, in the export form: `fleet.json`, `repos/<key>.json` per repository, the findings
---of each (`findings/<fp>.json`), the tasks that name them (`links.json`) and the
---manifest. Nothing is written; `testing export --out` writes the files and the manifest last. Every document passed
---the leak detector.
---@param opts Testing.Export.Opts `form` is always "export".
---@return Testing.Export.Bundle|nil bundle
---@return string|nil err
function M.export(opts)
  return build(function()
    local o = vim.tbl_extend("force", {}, opts or {}, { form = "export" })
    local dirs, info = M.resolve(o)
    if not dirs then
      return nil, tostring(info)
    end
    ---@cast info { excluded: string[], missing: string[] }
    local released, classed = M.release(dirs, o.classes)
    prefetch_real(released)
    local left, as_before
    local old = earlier(o)
    released, left, as_before = drop_unreadable(released, o, old)
    info = with_left(info, left)
    warn_shallow(
      vim.tbl_filter(function(dir)
        return not as_before[dir]
      end, released),
      o
    )
    local remote, remote_info = ask_remote(released, o)
    local fleet, by_key = build_fleet(released, info, o, remote, remote_info, classed, as_before)
    local docs, kept = { ["fleet.json"] = fleet }, {}
    local problem = refuse_leaks(fleet, dirs, o.state_dir)
    if problem then
      return nil, problem
    end
    for key, entry in pairs(by_key) do
      local path = "repos/" .. key .. ".json"
      if entry.kept then
        docs[path], kept[path] = entry.kept.doc, entry.kept.file
        for fpath, f in pairs(entry.kept.findings) do
          docs[fpath], kept[fpath] = f.doc, f.file
        end
      else
        local doc = add_repo(docs, entry.dir, entry.row, entry.src, o, remote_info)
        problem = refuse_leaks(doc, { entry.dir }, o.state_dir)
        if problem then
          return nil, problem
        end
      end
    end
    return finish(docs, kept, o, dirs, old)
  end)
end
---The export folder after a run of one repository (`opts.only`): its row and its document are made anew, every other
---document stays byte for byte as the folder (`opts.previous`) holds it, checked against the manifest. The call belongs
---inside the lock of the folder: read before it, the entry another run wrote meanwhile would be lost.
---
---nil, the reason and `M.WHOLE` when the folder has to be exported as a whole (`M.export`): there is none yet, it is of
---another schema, a file is not the one its manifest lists, a repository in it is gone, the one that ran is new or has
---another key, or local results are read now and were not before. That is never done here: after a verdict it took over
---13 minutes on a full machine (2026-12-24). A repository that is not exported (not released, below no root) changes
---nothing. When git does not answer in time the entry stays as it is.
---
---Fail-closed: a repository in the folder that is no longer released leaves it at once, its row and its document.
---
---`classes` of the fleet are those of the last whole export, and so are `excluded` (but for the repositories that leave
---here) and the CI records (`ci_remote`); the `rev` of the fleet follows from the one before and the new sources.
---@param opts Testing.Export.Opts
---@return Testing.Export.Bundle|nil bundle
---@return string|nil err
---@return string|nil kind `M.WHOLE`: `err` is why the folder has to be exported as a whole.
function M.update(opts)
  return build(function()
    local o = vim.tbl_extend("force", {}, opts, { form = "export", clones = true })
    ---@param why string
    local function whole(why)
      return nil, why, M.WHOLE
    end
    local only, old = o.only, earlier(o)
    if not only or o.remote then
      return whole("the export of one repository without the CI records only")
    elseif not old then
      return whole("there is no export yet that this version reads")
    elseif old.fleet.local_read ~= (o.no_local ~= true) then
      return whole("local results are read now and were not before, or the other way round")
    end
    local dirs, info = M.resolve(o)
    if not dirs then
      return whole(tostring(info))
    end
    local released, classed = M.release(dirs, o.classes)
    if classed.problem then
      return whole(classed.problem)
    end
    local n_dirs, dir_named, by_name = {}, {}, {}
    for _, dir in ipairs(dirs) do
      local name = vim.fs.basename(dir)
      n_dirs[name] = (n_dirs[name] or 0) + 1
      dir_named[name] = dir
    end
    for _, dir in ipairs(released) do
      by_name[vim.fs.basename(dir)] = dir
    end
    local fleet = vim.deepcopy(old.fleet)
    local fleet_dirs, rows, gone, out_paths = {}, {}, {}, {}
    for _, row in ipairs(fleet.repos) do
      if n_dirs[row.name] ~= 1 then
        return whole(
          ("%s: %s below the roots"):format(
            row.name,
            n_dirs[row.name] and "two folders of that name" or "not found"
          )
        )
      end
      if by_name[row.name] then
        rows[#rows + 1] = row
        fleet_dirs[#fleet_dirs + 1] = by_name[row.name]
      else
        -- not released any more: counted under its reason, as a whole export does
        local _, one = M.release({ dir_named[row.name] }, o.classes)
        local by = type(fleet.excluded_by) == "table" and fleet.excluded_by or {}
        local reason = one.n_private > 0 and "private" or "unclassified"
        by[reason] = (type(by[reason]) == "number" and by[reason] or 0) + 1
        fleet.excluded = (type(fleet.excluded) == "number" and fleet.excluded or 0) + 1
        gone[#gone + 1] = row.key
        out_paths["repos/" .. row.key .. ".json"] = true
      end
    end
    fleet.repos = rows
    local docs, kept = {}, {}
    for _, path in ipairs(old.paths) do
      if not out_paths[path] then
        local file, doc = old.file(path)
        if not file then
          return whole(path .. " is not the file its manifest lists")
        end
        docs[path], kept[path] = doc, file
      end
    end
    ---The fleet as it is now, sealed: a new head (who wrote it, when), the content of the one before. Its `rev` stays
    ---when nothing in it changed.
    ---@param lines string[] What the `rev` follows besides the one before.
    ---@return string|nil problem
    local function put_fleet(lines)
      push_deadline = push_deadline or vim.uv.hrtime() / 1e6 + M.PUSHES_BUDGET_MS
      local metrics, metrics_line = fleet_metrics_of(fleet_dirs, o)
      fleet.metrics = metrics
      local b = builder()
      for k, v in pairs(head("fleet", "export")) do
        fleet[k] = v
      end
      fleet.digest = nil
      b.seal(fleet, old.fleet.rev)
      if fleet.digest ~= old.fleet.digest then
        fleet.digest = nil
        local from = vim.list_extend({ old.fleet.rev }, lines)
        b.seal(fleet, b.rev_of(vim.list_extend(from, { metrics_line })))
      end
      docs["fleet.json"], kept["fleet.json"] = fleet, nil
      return refuse_leaks(fleet, dirs, o.state_dir)
    end
    local function as_it_is()
      if #gone > 0 then
        local problem = put_fleet(gone)
        if problem then
          return nil, problem
        end
      end
      return finish(docs, kept, o, dirs, old)
    end
    ---The repository that ran does not fit: a repository that is no longer released still leaves.
    ---@param why string
    local function unfit(why)
      if #gone == 0 then
        return whole(why)
      end
      if type(o.warn) == "function" then
        o.warn(why .. ": its entry is not made anew")
      end
      return as_it_is()
    end

    -- the repository that ran: a linked worktree counts for its main checkout, as in the metrics
    local ran = require("testing.git_worktree").main_checkout(only) or only
    local function same(a, b)
      a, b = vim.uv.fs_realpath(a) or a, vim.uv.fs_realpath(b) or b
      a, b = testing_paths.norm(a), testing_paths.norm(b)
      if require("testing.platform").is_windows() then
        a, b = a:lower(), b:lower()
      end
      return a == b
    end
    local dir
    for _, d in ipairs(released) do
      if same(d, ran) then
        dir = d
      end
    end
    if not dir then
      return as_it_is()
    end
    local before = earlier_entry(old, dir)
    if not before then
      -- which of the two it is only a comparison of all clones tells (git, over the whole fleet)
      return unfit(
        ("%s is not in it: a new repository, or an older clone the fleet does not show"):format(
          vim.fs.basename(dir)
        )
      )
    end

    prefetch_real({ dir }, true)
    -- from here on, not before: a slow `git status` does not use it up
    push_deadline = vim.uv.hrtime() / 1e6 + M.PUSHES_BUDGET_MS
    ---@type string|nil, string
    local why, what = M.NO_ANSWER, ""
    if not unanswered(dir) then
      why, what = no_key(dir)
    end
    if why == M.NO_ANSWER then
      warn_kept(o, dir, M.NO_ANSWER)
      return as_it_is()
    elseif why then
      return unfit(("%s: %s (%s)"):format(vim.fs.basename(dir), what, why))
    end
    local row, src =
      row_of(dir, { form = "export", state_dir = o.state_dir, no_local = o.no_local })
    if row.key ~= before.row.key then
      return unfit(vim.fs.basename(dir) .. " has another key now")
    end
    if row.head == NIL and before.row.head ~= NIL then
      warn_kept(o, dir, "git gave no commit")
      return as_it_is()
    end
    row.ci_remote = before.row.ci_remote
    -- its findings are made anew; one it no longer names leaves in `finish`
    for path in pairs(before.findings) do
      docs[path], kept[path] = nil, nil
    end
    local fresh = {}
    local doc = add_repo(fresh, dir, row, src, o, before.doc.remote)
    for path, d in pairs(fresh) do
      docs[path], kept[path] = d, nil
    end
    for i, r in ipairs(fleet.repos) do
      if r.key == row.key then
        fleet.repos[i] = row
      end
    end
    local lines = vim.list_extend({ src.rev }, gone)
    local problem = put_fleet(lines) or refuse_leaks(doc, { dir }, o.state_dir)
    if problem then
      return nil, problem
    end
    return finish(docs, kept, o, dirs, old)
  end)
end

-- ── the reader side ──────────────────────────────────────────────────────────

---@class Testing.Export.ReadError
---@field code "invalid"|"unsupported_schema"|"unknown_kind"|"payload_too_large"
---@field message string

---Read a document as a client of the contract does: at most 8 MiB, JSON, `schema` "testing-export/<n>" with n not
---higher than this version, a known `kind`. Unknown fields are kept and ignored; nothing else is checked here
---(`M.validate` checks the shape against the JSON Schema).
---@param text string
---@return table|nil doc
---@return Testing.Export.ReadError|nil err
function M.read(text)
  if type(text) ~= "string" then
    return nil, { code = "invalid", message = "no text" }
  end
  if #text > M.MAX_DOC_BYTES then
    return nil,
      {
        code = "payload_too_large",
        message = ("%d bytes, more than %d"):format(#text, M.MAX_DOC_BYTES),
      }
  end
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" then
    return nil, { code = "invalid", message = "not a JSON object" }
  end
  local n = type(doc.schema) == "string" and doc.schema:match("^testing%-export/(%d+)$")
  if not n then
    return nil, { code = "invalid", message = "not a testing-export document" }
  end
  if tonumber(n) > M.SCHEMA_VERSION then
    return nil,
      {
        code = "unsupported_schema",
        message = ("%s is newer than %s: update testing.nvim"):format(doc.schema, M.SCHEMA),
      }
  end
  if not M.KINDS[doc.kind] then
    return nil, { code = "unknown_kind", message = ("unknown kind %s"):format(tostring(doc.kind)) }
  end
  return doc
end

---@type table|nil
local schema_cache

---The decoded JSON Schema of this version.
---@return table
function M.schema()
  if not schema_cache then
    schema_cache = require("testing.export.schema").load(plugin_root .. "/" .. M.SCHEMA_FILE)
  end
  return schema_cache
end

---Validate a document (its text, or the decoded value) against the JSON Schema. A Lua table is encoded and decoded
---first, so that what is checked is what a client reads.
---@param doc string|table
---@return boolean ok
---@return string[] problems
function M.validate(doc)
  ---@type string|nil
  local text
  if type(doc) == "table" then
    local err
    text, err = M.encode(doc)
    if not text then
      return false, { tostring(err) }
    end
  else
    text = doc
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok then
    return false, { "not JSON: " .. tostring(decoded) }
  end
  return require("testing.export.schema").validate(M.schema(), decoded)
end

return M
