---@module 'testing.stats'
-- @cache-allow env
-- (the reading side resolves the metrics file from the environment; nothing a spec sees depends on it)
---@brief `testing stats`: what the heavy runs of this machine cost, from the lines of `testing.metrics`.
---@description
--- ```
--- testing stats [--since=<YYYY-MM-DD|<n>d>] [--repo=<name>] [--repos-root=<dir> [--pushes]] [--json] [--file=<metrics.jsonl>]
--- ```
---
--- Per kind of run (`suite`, `suite-partial`, `ci`, `ci-commit`, `ci-commit-quick`, `land`): how many, the machine
--- minutes in all, the median duration, the wait in the queue (and, for the checks in WSL, the wait for the lock of
--- their mirror), the verdicts; per day the runs and machine minutes; per
--- repository the same; for the suites the share of spec files that came from the cache; for `land` the median time
--- until landed. With `--repos-root` also the pushes: each repository's reflog of `refs/remotes/origin/main` has an
--- "update by push" entry per push (a `testing ci land` too), so runs per push need no record of their own.
--- `--pushes` checks each of those pushes against the rule of one full run per push: was the state it pushed (its
--- tree, so a rebase with the same tree counts) run fully before (`M.FULL`), and lists the pushes without one.
--- Test sheets (kind `sheet`) are summed up apart (`sheets`) and count in none of these.
--- `--json` prints the document `testing-stats/1` (what the history page of testing-desktop reads). It only reads:
--- allowed on the workstation too.

local M = {}

---A number of files of a line; what is no number JSON can write (`1e999`) counts 0.
---@param v any
---@return number
local function files_n(v)
  return require("testing.metrics").is_number(v) and v or 0
end

M.SCHEMA = "testing-stats/1"

M.USAGE = table.concat({
  "usage: testing stats [--since=<YYYY-MM-DD|<n>d>] [--repo=<name>] [--repos-root=<dir>] [--json] [--file=<metrics.jsonl>]",
  "  --since=<day>|<n>d  only runs from that day (UTC) on, or of the last n days",
  "  --repo=<name>       only runs of one repository (its directory name)",
  "  --repos-root=<dir>  also the pushes of each repository below <dir> (its reflog of origin/main): runs per push",
  "  --pushes            with --repos-root: was each push run fully before (ci commit, ci --profile=full, land)?",
  "                      lists the pushes without such a run (repository, commit, time)",
  "  --json              the document testing-stats/1 instead of the table",
  "  --file=<path>       another metrics file (default: the one the runs write, testing.metrics)",
}, "\n")

---@param list number[]
---@return number|nil
local function median(list)
  if #list == 0 then
    return nil
  end
  local s = vim.deepcopy(list)
  table.sort(s)
  local mid = math.floor((#s + 1) / 2)
  if #s % 2 == 1 then
    return s[mid]
  end
  return (s[mid] + s[mid + 1]) / 2
end

---@param x number
---@return number
local function round1(x)
  return math.floor(x * 10 + 0.5) / 10
end

---@param map table<string, any>
---@return string[]
local function sorted_keys(map)
  local keys = vim.tbl_keys(map)
  table.sort(keys)
  return keys
end

---The kinds whose spec files make the hit rate: whole runs of the suite, alone or as a step of a check. A
---`suite-partial` line (a file, a filter, a selection) is listed by kind and left out of it.
M.CACHE_KINDS = { suite = true, ci = true, ["ci-commit"] = true, ["ci-commit-quick"] = true }

---@param by table<string, { selected: integer, cached: integer, ran: integer }>
---@param kind string
---@param selected integer
---@param cached integer
---@param ran integer
local function add_files(by, total, kind, selected, cached, ran)
  local k = by[kind] or { selected = 0, cached = 0, ran = 0 }
  by[kind] = k
  for _, into in ipairs(M.CACHE_KINDS[kind] and { k, total } or { k }) do
    into.selected, into.cached, into.ran =
      into.selected + selected, into.cached + cached, into.ran + ran
  end
end

---@param by table<string, { selected: integer, cached: integer, ran: integer }>
---@return table[]
local function by_kind_list(by)
  local list = {}
  for _, kind in ipairs(sorted_keys(by)) do
    local k = by[kind]
    list[#list + 1] = { kind = kind, selected = k.selected, cached = k.cached, ran = k.ran }
  end
  return list
end

-- ── the part `metrics` of testing-export/1 ───────────────────────────────────

---Sum up the lines.
---@param entries table[] The lines of `testing.metrics.read`.
---@param opts? { since?: string, repo?: string }
---@return table doc `testing-stats/1`
function M.aggregate(entries, opts)
  opts = opts or {}
  local kinds, days, repos = {}, {}, {}
  local first, last
  local n = 0
  local cache = { selected = 0, cached = 0, ran = 0 }
  local cache_kinds = {}
  local sheets
  for _, e in ipairs(entries) do
    local day = type(e.ts) == "string" and e.ts:sub(1, 10) or "?"
    local wanted = (not opts.since or day >= opts.since) and (not opts.repo or e.repo == opts.repo)
    if wanted and e.kind == "sheet" then
      -- one line per test sheet: a run of the whole folder is a hundred of them, so they are no runs
      sheets = sheets or { n = 0, seconds = 0, verdicts = {} }
      sheets.n = sheets.n + 1
      sheets.seconds = sheets.seconds + require("testing.metrics").seconds_of(e, "duration")
      local v = tostring(e.verdict or "?")
      sheets.verdicts[v] = (sheets.verdicts[v] or 0) + 1
    elseif wanted then
      n = n + 1
      first = (not first or e.ts < first) and e.ts or first
      last = (not last or e.ts > last) and e.ts or last
      local metrics = require("testing.metrics")
      local d = metrics.seconds_of(e, "duration")
      local w = metrics.seconds_of(e, "wait")
      local lw = metrics.seconds_of(e, "lock_wait")
      local k = kinds[e.kind]
      if not k then
        k = {
          runs = 0,
          seconds = 0,
          durations = {},
          wait = 0,
          waited = 0,
          lock_wait = 0,
          lock_waited = 0,
          verdicts = {},
        }
        kinds[e.kind] = k
      end
      if lw > 0 then
        k.lock_wait = k.lock_wait + lw
        k.lock_waited = k.lock_waited + 1
      end
      k.runs = k.runs + 1
      k.seconds = k.seconds + d
      k.durations[#k.durations + 1] = d
      if w > 0 then
        k.wait = k.wait + w
        k.waited = k.waited + 1
      end
      local v = tostring(e.verdict or "?")
      k.verdicts[v] = (k.verdicts[v] or 0) + 1
      local dd = days[day] or { runs = 0, seconds = 0 }
      dd.runs, dd.seconds = dd.runs + 1, dd.seconds + d
      days[day] = dd
      local repo = tostring(e.repo or "?")
      local rr = repos[repo] or { runs = 0, seconds = 0 }
      rr.runs, rr.seconds = rr.runs + 1, rr.seconds + d
      repos[repo] = rr
      if type(e.files) == "table" and (M.CACHE_KINDS[e.kind] or e.kind == "suite-partial") then
        add_files(
          cache_kinds,
          cache,
          e.kind,
          files_n(e.files.selected),
          files_n(e.files.cached),
          files_n(e.files.ran)
        )
      end
    end
  end
  local doc = {
    schema = M.SCHEMA,
    since = opts.since or vim.NIL,
    repo = opts.repo or vim.NIL,
    runs = n,
    first = first or vim.NIL,
    last = last or vim.NIL,
    kinds = {},
    days = {},
    repos = {},
    cache = {
      selected = cache.selected,
      cached = cache.cached,
      ran = cache.ran,
      hit_rate = cache.selected > 0 and round1(100 * cache.cached / cache.selected) or vim.NIL,
      by_kind = by_kind_list(cache_kinds),
    },
  }
  local total = 0
  for name, k in pairs(kinds) do
    total = total + k.seconds
    doc.kinds[name] = {
      runs = k.runs,
      minutes = round1(k.seconds / 60),
      median_s = round1(median(k.durations) or 0),
      wait_minutes = round1(k.wait / 60),
      waited = k.waited,
      -- the wait of the checks in WSL for the lock of their mirror (`lock_wait_ms`; no queue there)
      lock_wait_minutes = round1(k.lock_wait / 60),
      lock_waited = k.lock_waited,
      verdicts = k.verdicts,
    }
  end
  doc.minutes = round1(total / 60)
  doc.sheets = sheets
    and { n = sheets.n, minutes = round1(sheets.seconds / 60), verdicts = sheets.verdicts }
  for day, dd in pairs(days) do
    doc.days[day] = { runs = dd.runs, minutes = round1(dd.seconds / 60) }
  end
  for repo, rr in pairs(repos) do
    doc.repos[repo] = { runs = rr.runs, minutes = round1(rr.seconds / 60) }
  end
  return doc
end

---Start git in a directory (`stdin` for `cat-file --batch-check`).
---@param argv string[]
---@param cwd string
---@param stdin? string
---@return fun(timeout_ms?: integer): integer, string finish Waits (default 30 s): exit code (124: out of time), stdout.
local function start_git(argv, cwd, stdin)
  local cmd = require("testing.git_safe").argv(argv, cwd)
  local started, proc = pcall(vim.system, cmd, { cwd = cwd, text = true, stdin = stdin })
  return function(timeout_ms)
    if not started then
      return 127, ""
    end
    local ok, res = pcall(proc.wait, proc, timeout_ms or 30000)
    if not ok or not res then
      return 127, ""
    end
    return res.code or 1, res.stdout or ""
  end
end

---git in a directory, waited for.
---@param argv string[]
---@param cwd string
---@param stdin? string
---@param timeout_ms? integer Default 30 s.
---@return integer code 124: out of time.
---@return string stdout
local function run_git(argv, cwd, stdin, timeout_ms)
  return start_git(argv, cwd, stdin)(timeout_ms)
end

---The most git processes `--pushes` has running at the same time.
M.GIT_AT_ONCE = 8

---@class Testing.Stats.GitCall
---@field argv string[]
---@field dir string
---@field stdin? string
---@field code? integer Set by `run_all`.
---@field out? string Set by `run_all`.

---Run git calls, a few at a time (one after the other when a spec replaces git).
---@param calls Testing.Stats.GitCall[]
---@param git? fun(argv: string[], dir: string, stdin?: string): integer, string
local function run_all(calls, git)
  if git then
    for _, c in ipairs(calls) do
      c.code, c.out = git(c.argv, c.dir, c.stdin)
    end
    return
  end
  local at_once = math.max(2, math.min(M.GIT_AT_ONCE, vim.uv.available_parallelism()))
  local finish = {}
  for i = 1, #calls + at_once do
    -- the oldest one is waited for before the next one starts
    local done = i - at_once
    if done >= 1 then
      calls[done].code, calls[done].out = finish[done]()
      finish[done] = nil
    end
    local c = calls[i]
    if c then
      finish[i] = start_git(c.argv, c.dir, c.stdin)
    end
  end
end

---The git directory a linked worktree shares with its main checkout (it holds the reflogs of `refs/remotes`).
---@param dir string
---@return string|nil
local function shared_gitdir(dir)
  local function first_line(path)
    local f = io.open(path, "rb")
    local line = f and f:read("*l")
    if f then
      f:close()
    end
    return type(line) == "string" and (line:gsub("\r$", "")) or nil
  end
  local function from(base, path)
    path = path:gsub("\\", "/")
    return (path:match("^/") or path:match("^%a:/")) and path or (base .. "/" .. path)
  end
  local target = (first_line(dir .. "/.git") or ""):match("^gitdir: (.+)$")
  local own = target and from(dir, target)
  local common = own and first_line(own .. "/commondir")
  return common and common ~= "" and from(own, common) or nil
end

---The pushes in the reflog file of a plain checkout, read without git (an export asks it of every repository, and
---108 git processes were 28 % of its time). nil: ask git (a linked worktree, reftable, no file that can be read).
---@param dir string
---@param linked? boolean Read the file of a linked worktree as well (it lies in the main checkout).
---@return { ts: integer, sha?: string }[]|nil
local function reflog_file(dir, linked)
  local gitdir = dir .. "/.git"
  local st = vim.uv.fs_stat(gitdir)
  if linked and st and st.type == "file" then
    gitdir = shared_gitdir(dir)
    st = gitdir and vim.uv.fs_stat(gitdir)
  end
  if not st or st.type ~= "directory" or vim.uv.fs_stat(gitdir .. "/reftable") then
    return nil
  end
  local path = gitdir .. "/logs/refs/remotes/origin/main"
  if not vim.uv.fs_stat(path) then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  if type(text) ~= "string" then
    return nil
  end
  local list = {}
  for line in text:gmatch("[^\n]+") do
    -- `<old> <new> <name> <<mail>> <epoch> <zone>\t<subject>`
    local sha, ts, what = line:match("^%x+ (%x+) .*> (%d+) [%+%-]%d+\t(.-)\r?$")
    if ts and what == "update by push" then
      list[#list + 1] = {
        ts = tonumber(ts) --[[@as integer]],
        sha = sha,
      }
    end
  end
  -- the file is written oldest first
  local newest = {}
  for i = #list, 1, -1 do
    newest[#newest + 1] = list[i]
  end
  return newest
end

local REFLOG_ARGV = {
  "reflog",
  "show",
  "--date=unix",
  "--format=%gd %H %gs",
  "refs/remotes/origin/main",
  "--",
}

---The pushes in the answer of git to `REFLOG_ARGV`, newest first.
---@param code integer
---@param out string
---@return { ts: integer, sha?: string }[]
---@return boolean|nil timed_out
local function parse_reflog(code, out)
  local list = {}
  if code ~= 0 then
    return list, code == 124
  end
  for line in out:gmatch("[^\n]+") do
    local ts, rest = line:match("@{(%d+)} (.*)$")
    -- the commit leads the subject (`%H`); a line without one still counts as a push, only it checks nothing
    local sha, what = (rest or ""):match("^(%x%x%x%x%x%x%x+) (.*)$")
    what = what or rest
    if ts and what == "update by push" then
      list[#list + 1] = {
        ts = tonumber(ts) --[[@as integer]],
        sha = sha,
      }
    end
  end
  return list
end

---The pushes of a checkout, newest first: when (epoch seconds) and which commit, from the "update by push"
---entries in its reflog of `refs/remotes/origin/main` (every `git push` of main writes one, `testing ci land` too).
---@param dir string
---@param git? fun(argv: string[], dir: string, stdin?: string, timeout_ms?: integer): integer, string Replaced by a spec.
---@param timeout_ms? integer How long git may take where it has to be asked (0: it is not asked).
---@return { ts: integer, sha?: string }[]
---@return boolean|nil timed_out git ran out of time: the list says nothing.
function M.push_entries(dir, git, timeout_ms)
  local read = not git and reflog_file(dir) or nil
  if read then
    return read
  end
  if timeout_ms and timeout_ms <= 0 then
    return {}, true
  end
  local code, out = (git or run_git)(REFLOG_ARGV, dir, nil, timeout_ms)
  return parse_reflog(code, out)
end

---The pushes of a checkout: the epoch seconds of `M.push_entries`.
---@param dir string
---@param git? fun(argv: string[], dir: string, stdin?: string, timeout_ms?: integer): integer, string Replaced by a spec.
---@param timeout_ms? integer How long git may take where it has to be asked.
---@return integer[]|nil nil: git ran out of time.
function M.pushes(dir, git, timeout_ms)
  local list = {}
  local entries, timed_out = M.push_entries(dir, git, timeout_ms)
  if timed_out then
    return nil
  end
  for _, p in ipairs(entries) do
    list[#list + 1] = p.ts
  end
  return list
end

---Is a line of `metrics.jsonl` a full run of its state, as the rule of one full run per push means it: `ci commit`
---(not `--quick`) with a verdict that lets the push out, `testing ci --profile=full` green and whole, a landed `land`
---(the hosted CI of every system).
---@param e table
---@return boolean
function M.FULL(e)
  if e.kind == "ci-commit" then
    local v = e.verdict
    return v == "clean" or v == "known-red" or v == "flaky" or v == "docs-only"
  elseif e.kind == "ci" then
    return e.profile == "full" and e.verdict == "green"
  elseif e.kind == "land" then
    return e.verdict == "landed"
  end
  return false
end

---`land` records its line after its own push of main: a landed line this long after the push still covers it.
M.LAND_AFTER_S = 3600

---@class Testing.Stats.Pushed
---@field name string
---@field dir string
---@field pushes { ts: integer, sha: string, at: string, late: string }[] Those of the period, newest first.
---@field from_file boolean Read without git: it has not said yet which of the commits exist.
---@field full table[] The full runs of the repository.
---@field asked string[] The objects of `cat-file`, one per line of its answer.

---When the state of a commit (or of a tree) was first run fully, and when it first landed. ISO times in UTC.
---@alias Testing.Stats.FirstRuns table<string, { any?: string, land?: string }>

---@param first Testing.Stats.FirstRuns
---@param key string A commit or a tree.
---@param e table A full run.
local function add_full(first, key, e)
  local at = first[key] or {}
  first[key] = at
  if not at.any or e.ts < at.any then
    at.any = e.ts
  end
  if e.kind == "land" and (not at.land or e.ts < at.land) then
    at.land = e.ts
  end
end

---Was a state run fully before a push (or landed within `M.LAND_AFTER_S` after it)?
---@param first Testing.Stats.FirstRuns
---@param key string|nil
---@param p { at: string, late: string }
---@return boolean
local function is_covered(first, key, p)
  local at = key and first[key]
  return at ~= nil and (at.any <= p.at or (at.land ~= nil and at.land <= p.late))
end

---The pushes of the period that name their commit (a reflog line without one, of an old git, cannot be checked).
---@param list { ts: integer, sha?: string }[]
---@param since? string
---@return { ts: integer, sha: string, at: string, late: string }[]
local function in_period(list, since)
  local out = {}
  for _, p in ipairs(list) do
    local at = os.date("!%Y-%m-%dT%H:%M:%SZ", p.ts) --[[@as string]]
    if p.sha and (not since or at:sub(1, 10) >= since) then
      local late = os.date("!%Y-%m-%dT%H:%M:%SZ", p.ts + M.LAND_AFTER_S) --[[@as string]]
      out[#out + 1] = { ts = p.ts, sha = p.sha, at = at, late = late }
    end
  end
  return out
end

---What `git cat-file --batch-check` is asked about a repository: the trees of the pushes no full run names by commit
---and of the runs that can cover them, and, when the reflog was read from its file, whether the branch and the pushed
---commits exist (`git reflog show` answers nothing without the branch and leaves out a commit that is gone).
---@param r Testing.Stats.Pushed
---@return string[]
local function objects_to_ask(r)
  local asked, seen = {}, {}
  local function ask(object)
    if not seen[object] then
      seen[object], asked[#asked + 1] = true, object
    end
  end
  if r.from_file then
    ask("refs/remotes/origin/main")
    for _, p in ipairs(r.pushes) do
      ask(p.sha)
    end
  end
  local by_sha = {} ---@type Testing.Stats.FirstRuns
  for _, e in ipairs(r.full) do
    add_full(by_sha, e.sha, e)
  end
  local at, late ---@type string|nil, string|nil
  for _, p in ipairs(r.pushes) do
    if not is_covered(by_sha, p.sha, p) then
      ask(p.sha .. "^{tree}")
      at, late =
        (not at or p.at > at) and p.at or at, (not late or p.late > late) and p.late or late
    end
  end
  if at then
    for _, e in ipairs(r.full) do
      if e.ts <= at or (e.kind == "land" and e.ts <= late) then
        ask(e.sha .. "^{tree}")
      end
    end
  end
  return asked
end

---The answer to `objects_to_ask`: the object (a commit, a tree) by what was asked; what the clone does not have
---(rebased away, never fetched) is not in it.
---@param asked string[]
---@param code integer
---@param out string
---@return table<string, string>
local function found_objects(asked, code, out)
  local found = {}
  if code ~= 0 then
    return found
  end
  local i = 0
  for line in out:gmatch("[^\n]+") do
    i = i + 1
    local id, kind = line:match("^(%x+) (%a+) %d+")
    if id and asked[i] and kind == (asked[i]:find("^", 1, true) and "tree" or "commit") then
      found[asked[i]] = id
    end
  end
  return found
end

---Check each push of the repositories below `root` against the full runs of `entries` (all lines, not only those of
---the period: a full run may lie before it): `doc.push_check` = { checked, without_full, list = { repo, sha, ts } }.
---
---A process costs far more than what it is asked (on Windows most of all), so a repository with pushes in the period
---costs one git, however many pushes and runs it has, and one without costs none; `M.GIT_AT_ONCE` run side by side.
---Only where the reflog cannot be read from its file (reftable) git is asked for it first.
---@param doc table `testing-stats/1`
---@param entries table[] The lines of `testing.metrics.read`.
---@param root string
---@param opts { since?: string, repo?: string }
---@param git? fun(argv: string[], dir: string, stdin?: string): integer, string Replaced by a spec: asked for all.
function M.check_pushes(doc, entries, root, opts, git)
  local names = {}
  for name in pairs(doc.repos) do
    names[name] = true
  end
  -- a repository that pushed without any run in the period is just what this looks for
  local ok_scan, dirs = pcall(require("testing.ci.repos").scan, root)
  for _, d in ipairs(ok_scan and dirs or {}) do
    names[vim.fs.basename(d)] = true
  end
  local full_by_repo = {}
  for _, e in ipairs(entries) do
    -- git is asked one object per line: a commit name that is none must not shift its answers
    local named = type(e.sha) == "string" and e.sha:find("^%x+$") and type(e.repo) == "string"
    if named and type(e.ts) == "string" and M.FULL(e) then
      local list = full_by_repo[e.repo] or {}
      list[#list + 1] = e
      full_by_repo[e.repo] = list
    end
  end

  local repos = {} ---@type Testing.Stats.Pushed[]
  local reflogs = {} ---@type table<Testing.Stats.Pushed, Testing.Stats.GitCall>
  ---@param r Testing.Stats.Pushed
  ---@param calls Testing.Stats.GitCall[]
  local function ask_reflog(r, calls)
    reflogs[r] = { argv = REFLOG_ARGV, dir = r.dir }
    calls[#calls + 1] = reflogs[r]
  end
  local calls = {} ---@type Testing.Stats.GitCall[]
  for _, name in ipairs(sorted_keys(names)) do
    local dir = vim.fs.joinpath(root, name)
    if (not opts.repo or opts.repo == name) and vim.uv.fs_stat(dir .. "/.git") then
      local read = not git and reflog_file(dir, true) or nil
      local r = {
        name = name,
        dir = dir,
        pushes = in_period(read or {}, opts.since),
        from_file = read ~= nil,
        full = full_by_repo[name] or {},
        asked = {},
      }
      repos[#repos + 1] = r
      if not read then
        ask_reflog(r, calls)
      end
    end
  end
  run_all(calls, git)
  for r, call in pairs(reflogs) do
    r.pushes = in_period((parse_reflog(call.code, call.out)), opts.since)
  end

  calls = {}
  local objects = {} ---@type table<Testing.Stats.Pushed, Testing.Stats.GitCall>
  for _, r in ipairs(repos) do
    r.asked = #r.pushes > 0 and objects_to_ask(r) or {}
    if #r.asked > 0 then
      local stdin = table.concat(r.asked, "\n") .. "\n"
      objects[r] = { argv = { "cat-file", "--batch-check" }, dir = r.dir, stdin = stdin }
      calls[#calls + 1] = objects[r]
    end
  end
  run_all(calls, git)

  -- a git that did not answer says nothing about the commits: its reflog is asked, which then fails or answers itself
  calls, reflogs = {}, {}
  for _, r in ipairs(repos) do
    if r.from_file and objects[r] and objects[r].code ~= 0 then
      ask_reflog(r, calls)
    end
  end
  run_all(calls, git)

  local check = { checked = 0, without_full = 0, list = {} }
  for _, r in ipairs(repos) do
    local call = objects[r]
    local found = call and found_objects(r.asked, call.code, call.out) or {}
    local pushes = r.pushes
    if reflogs[r] then
      pushes = in_period((parse_reflog(reflogs[r].code, reflogs[r].out)), opts.since)
    elseif r.from_file then
      pushes = vim.tbl_filter(function(p)
        return found["refs/remotes/origin/main"] ~= nil and found[p.sha] ~= nil
      end, pushes)
    end
    local first = {} ---@type Testing.Stats.FirstRuns
    for _, e in ipairs(r.full) do
      add_full(first, e.sha, e)
      local tree = found[e.sha .. "^{tree}"]
      if tree then
        add_full(first, tree, e)
      end
    end
    for _, p in ipairs(pushes) do
      check.checked = check.checked + 1
      if not (is_covered(first, p.sha, p) or is_covered(first, found[p.sha .. "^{tree}"], p)) then
        check.without_full = check.without_full + 1
        check.list[#check.list + 1] = { repo = r.name, sha = p.sha, ts = p.at }
      end
    end
  end
  table.sort(check.list, function(a, b)
    return a.ts > b.ts
  end)
  doc.push_check = check
end

---Add the pushes of each repository of `doc` (a checkout `<root>/<name>`) to it: `pushes` and `runs_per_push` per
---repository, and in all.
---@param doc table `testing-stats/1`
---@param root string
---@param since? string `YYYY-MM-DD` (UTC)
---@param git? fun(argv: string[], dir: string): integer, string
function M.add_pushes(doc, root, since, git)
  local total, runs = 0, 0
  for name, rr in pairs(doc.repos) do
    local dir = vim.fs.joinpath(root, name)
    if vim.uv.fs_stat(dir .. "/.git") then
      local n = 0
      for _, ts in ipairs(M.pushes(dir, git) or {}) do
        if not since or os.date("!%Y-%m-%d", ts) >= since then
          n = n + 1
        end
      end
      rr.pushes = n
      rr.runs_per_push = n > 0 and round1(rr.runs / n) or vim.NIL
      total, runs = total + n, runs + rr.runs
    end
  end
  doc.pushes = total
  doc.runs_per_push = total > 0 and round1(runs / total) or vim.NIL
end

---The kinds of run a document names; a line of another kind counts as `other` (the file is untrusted).
---@type table<string, true>
M.EXPORT_KINDS = {
  suite = true,
  ["suite-partial"] = true,
  ci = true,
  ["ci-commit"] = true,
  ["ci-commit-quick"] = true,
  land = true,
}

---The most steps the part `metrics` names; the rest is `other`.
M.EXPORT_MAX_STEPS = 20
---Days of the part `metrics` (ending at the last run, not at the clock).
M.EXPORT_DAYS = 90

---The longest run a line may claim; a longer (or negative, or not finite) duration is a broken line and counts 0.
M.EXPORT_MAX_SECONDS = 7 * 86400
---The most spec files a line may claim; more (or a fraction, or not finite) counts 0.
M.EXPORT_MAX_FILES = 100000

---Seconds a document may hold: finite, 0 to `EXPORT_MAX_SECONDS`, else 0 (the canonical encoder refuses `inf`).
---@param x any
---@return number
local function export_seconds(x)
  if type(x) ~= "number" or x ~= x or x < 0 or x > M.EXPORT_MAX_SECONDS then
    return 0
  end
  return x
end

---A count of spec files a document may hold: a whole number, 0 to `EXPORT_MAX_FILES`, else 0.
---@param x any
---@return integer
local function export_files(x)
  x = tonumber(x)
  if not x or x ~= x or x < 0 or x > M.EXPORT_MAX_FILES or x ~= math.floor(x) then
    return 0
  end
  return x --[[@as integer]]
end

---A verdict as a document names it: a short word, else `other`.
---@param v any
---@return string
local function verdict_word(v)
  if type(v) == "string" and #v <= 32 and v:match("^[a-z][a-z0-9%-]*$") then
    return v
  end
  return "other"
end

---The verdicts a day of `metrics.days` counts as green: the run passed (`green`, `green-partial`, `clean`) or landed.
M.GREEN_VERDICTS = { green = true, ["green-partial"] = true, clean = true, landed = true }
---The verdicts a day counts as red: the run failed (`red`) or broke something new (`regression`). Every other verdict
---(`known-red`, `flaky`, `unclassified`, `infra`, `error`, `docs-only`, `nothing-affected`, `empty`, `other`) is in
---neither count, so green + red is at most the runs of the day.
M.RED_VERDICTS = { red = true, regression = true }

---A step name as a document names it: the repository chose it, so a short plain word, else `other`.
---@param name any
---@return string
local function step_word(name)
  if type(name) == "string" and #name <= 40 and name:match("^[%w][%w%._ %-]*$") then
    return name
  end
  return "other"
end

---The steps that cost the most, by name; what is beyond `EXPORT_MAX_STEPS` is added up as `other` (every repository
---names its own steps, so a fleet has many).
---@param sums table<string, { seconds: number, runs: integer }>
---@return table[]
local function step_rows(sums)
  local names = sorted_keys(sums)
  table.sort(names, function(a, b)
    if sums[a].seconds ~= sums[b].seconds then
      return sums[a].seconds > sums[b].seconds
    end
    return a < b
  end)
  local kept = {}
  for i, step in ipairs(names) do
    local into = (i <= M.EXPORT_MAX_STEPS and step ~= "other") and step or "other"
    local k = kept[into] or { seconds = 0, runs = 0 }
    k.seconds, k.runs = k.seconds + sums[step].seconds, k.runs + sums[step].runs
    kept[into] = k
  end
  local list = {}
  for _, step in ipairs(sorted_keys(kept)) do
    local k = kept[step]
    list[#list + 1] = { step = step, minutes = round1(k.seconds / 60), runs = k.runs }
  end
  return list
end

---@param map table<string, integer>
---@param name string
---@return { [string]: any }[]
local function counted(map, name)
  local list = {}
  for _, key in ipairs(sorted_keys(map)) do
    list[#list + 1] = { [name] = key, n = map[key] }
  end
  return list
end

---The part `metrics` of the document of one repository (testing-export/1, capability `metrics`): what its heavy runs on
---this machine cost, from the lines of `testing.metrics` whose `repo` is the repository's directory name. The days end
---at the last run, not at the clock, and the pushes are counted from the day of the first run on: an export without a
---new run or push stays the same bytes.
---@param entries table[] The lines of `testing.metrics.read`.
---@param name string|table<string, true> The directory name of the repository, or a set of them (the fleet).
---@param pushes? fun(): integer[]|nil The epoch seconds of its pushes (`M.pushes`), asked only when there is a line;
---nil or a nil answer: not known.
---@return table|nil part nil: no line of this repository.
---@return string line What the `rev` of the document follows.
function M.export_part(entries, name, pushes)
  local metrics = require("testing.metrics")
  local mine = {}
  for _, e in ipairs(entries) do
    if
      (type(name) == "table" and name[e.repo] == true or e.repo == name)
      -- test sheets are no runs (`M.aggregate`); the document does not name them
      and e.kind ~= "sheet"
      and type(e.ts) == "string"
      and e.ts:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
    then
      mine[#mine + 1] = e
    end
  end
  if #mine == 0 then
    return nil, "metrics:0"
  end
  table.sort(mine, function(a, b)
    return a.ts < b.ts
  end)
  local first, last = mine[1].ts, mine[#mine].ts
  local y, mo, d = last:match("^(%d+)%-(%d+)%-(%d+)")
  local noon = os.time({
    year = tonumber(y) --[[@as integer]],
    month = tonumber(mo) --[[@as integer]],
    day = tonumber(d) --[[@as integer]],
    hour = 12,
  })
  local cut = os.date("!%Y-%m-%d", noon - (M.EXPORT_DAYS - 1) * 86400) --[[@as string]]
  local kinds, days = {}, {}
  local cache = { selected = 0, cached = 0, ran = 0 }
  local cache_kinds, step_sum = {}, {}
  local total, backfilled = 0, 0
  for _, e in ipairs(mine) do
    local kind = M.EXPORT_KINDS[e.kind] and e.kind or "other"
    local dur = export_seconds(metrics.seconds_of(e, "duration"))
    local wait = export_seconds(metrics.seconds_of(e, "wait"))
    local k = kinds[kind]
    if not k then
      k = { runs = 0, seconds = 0, durations = {}, wait = 0, waited = 0, verdicts = {} }
      kinds[kind] = k
    end
    k.runs = k.runs + 1
    k.seconds = k.seconds + dur
    k.durations[#k.durations + 1] = dur
    if wait > 0 then
      k.wait, k.waited = k.wait + wait, k.waited + 1
    end
    local v = verdict_word(e.verdict)
    k.verdicts[v] = (k.verdicts[v] or 0) + 1
    total = total + dur
    local day = e.ts:sub(1, 10)
    if day >= cut then
      local dd = days[day]
        or {
          runs = 0,
          seconds = 0,
          green = 0,
          red = 0,
          wait = 0,
          waited = 0,
          new_red = 0,
          known_red = 0,
          flaky = 0,
        }
      dd.runs, dd.seconds = dd.runs + 1, dd.seconds + dur
      if wait > 0 then
        dd.wait, dd.waited = dd.wait + wait, dd.waited + 1
      end
      -- what the checks said, without the narrow runs: a red file of a developer at work is no red check
      if kind ~= "suite-partial" then
        if M.RED_VERDICTS[v] then
          dd.new_red = dd.new_red + 1
        elseif v == "known-red" then
          dd.known_red = dd.known_red + 1
        elseif v == "flaky" then
          dd.flaky = dd.flaky + 1
        end
      end
      if M.GREEN_VERDICTS[v] then
        dd.green = dd.green + 1
      elseif M.RED_VERDICTS[v] then
        dd.red = dd.red + 1
      end
      days[day] = dd
    end
    if type(e.files) == "table" and (M.CACHE_KINDS[kind] or kind == "suite-partial") then
      -- never more from the cache than selected: the hit rate stays a percentage
      local selected = export_files(e.files.selected)
      add_files(
        cache_kinds,
        cache,
        kind,
        selected,
        math.min(export_files(e.files.cached), selected),
        export_files(e.files.ran)
      )
    end
    if
      (kind == "ci" or kind == "ci-commit" or kind == "ci-commit-quick")
      and type(e.steps) == "table"
    then
      for step_name, ms in pairs(e.steps) do
        local step = step_word(step_name)
        local st = step_sum[step] or { seconds = 0, runs = 0 }
        st.seconds, st.runs = st.seconds + export_seconds((tonumber(ms) or 0) / 1000), st.runs + 1
        step_sum[step] = st
      end
    end
    if type(e.note) == "string" and e.note:find("^backfilled") then
      backfilled = backfilled + 1
    end
  end
  local kind_list = {}
  for _, kind in ipairs(sorted_keys(kinds)) do
    local k = kinds[kind]
    kind_list[#kind_list + 1] = {
      kind = kind,
      runs = k.runs,
      minutes = round1(k.seconds / 60),
      median_s = round1(median(k.durations) or 0),
      wait_minutes = round1(k.wait / 60),
      waited = k.waited,
      verdicts = counted(k.verdicts, "verdict"),
    }
  end
  local day_list = {}
  for _, day in ipairs(sorted_keys(days)) do
    local dd = days[day]
    day_list[#day_list + 1] = {
      day = day,
      runs = dd.runs,
      minutes = round1(dd.seconds / 60),
      green = dd.green,
      red = dd.red,
      wait_minutes = round1(dd.wait / 60),
      waited = dd.waited,
      new_red = dd.new_red,
      known_red = dd.known_red,
      flaky = dd.flaky,
    }
  end
  local step_list = step_rows(step_sum)
  ---@type integer|vim.NIL
  local n_push = vim.NIL
  local push_list = pushes and pushes() or nil
  if push_list then
    local count = 0
    for _, ts in ipairs(push_list) do
      if os.date("!%Y-%m-%d", ts) >= first:sub(1, 10) then
        count = count + 1
      end
    end
    n_push = count
  end
  local part = {
    runs = #mine,
    minutes = round1(total / 60),
    first = first,
    last = last,
    backfilled = backfilled,
    kinds = kind_list,
    days = day_list,
    cache = {
      selected = cache.selected,
      cached = cache.cached,
      ran = cache.ran,
      hit_rate = cache.selected > 0 and round1(100 * cache.cached / cache.selected) or vim.NIL,
      by_kind = by_kind_list(cache_kinds),
    },
    steps = step_list,
    pushes = n_push,
    runs_per_push = (n_push ~= vim.NIL and n_push > 0) and round1(#mine / n_push) or vim.NIL,
  }
  return part,
    ("metrics:%d:%s:%s"):format(#mine, last, n_push == vim.NIL and "-" or tostring(n_push))
end

---The table for a terminal.
---@param doc table
---@return string[]
function M.lines(doc)
  local out = {}
  local function add(s)
    out[#out + 1] = s
  end
  local function add_sheets()
    if doc.sheets then
      local v = {}
      for _, verdict in ipairs(sorted_keys(doc.sheets.verdicts)) do
        v[#v + 1] = ("%s %d"):format(verdict, doc.sheets.verdicts[verdict])
      end
      add(
        ("test sheets: %d, %.1f minute(s), not among the runs (%s)"):format(
          doc.sheets.n,
          doc.sheets.minutes,
          table.concat(v, ", ")
        )
      )
    end
  end
  if doc.runs == 0 then
    add(
      "testing stats: no run recorded" .. (doc.since ~= vim.NIL and (" since " .. doc.since) or "")
    )
    add_sheets()
    return out
  end
  add(
    ("testing stats: %d run(s), %.1f machine minute(s), %s .. %s%s"):format(
      doc.runs,
      doc.minutes,
      tostring(doc.first):sub(1, 16),
      tostring(doc.last):sub(1, 16),
      doc.repo ~= vim.NIL and ("  (repo " .. doc.repo .. ")") or ""
    )
  )
  add("")
  add(
    ("%-16s %5s %9s %9s %10s  %s"):format(
      "kind",
      "runs",
      "minutes",
      "median s",
      "wait min",
      "verdicts"
    )
  )
  for _, name in ipairs(sorted_keys(doc.kinds)) do
    local k = doc.kinds[name]
    local v = {}
    for _, verdict in ipairs(sorted_keys(k.verdicts)) do
      v[#v + 1] = ("%s %d"):format(verdict, k.verdicts[verdict])
    end
    add(
      ("%-16s %5d %9.1f %9.1f %10.1f  %s"):format(
        name,
        k.runs,
        k.minutes,
        k.median_s,
        k.wait_minutes,
        table.concat(v, ", ")
      )
    )
  end
  for _, name in ipairs(sorted_keys(doc.kinds)) do
    local k = doc.kinds[name]
    if (k.lock_waited or 0) > 0 then
      add(
        ("%s: %.1f min waited for the WSL mirror lock in %d run(s) (no queue in WSL; part of the minutes)"):format(
          name,
          k.lock_wait_minutes,
          k.lock_waited
        )
      )
    end
  end
  add_sheets()
  if doc.cache.selected > 0 then
    add("")
    add(
      ("suites and checks: %d spec file(s) selected, %d from the cache (%.1f %%), %d ran"):format(
        doc.cache.selected,
        doc.cache.cached,
        doc.cache.hit_rate,
        doc.cache.ran
      )
    )
  end
  add("")
  add(("%-10s %5s %9s"):format("day", "runs", "minutes"))
  for _, day in ipairs(sorted_keys(doc.days)) do
    add(("%-10s %5d %9.1f"):format(day, doc.days[day].runs, doc.days[day].minutes))
  end
  add("")
  if doc.push_check then
    local c = doc.push_check
    add(
      ("pushes checked: %d, without a full run of their state before: %d"):format(
        c.checked,
        c.without_full
      )
    )
    if #c.list > 0 then
      add(("%-24s %-12s %s"):format("repository", "commit", "pushed (UTC)"))
      for _, p in ipairs(c.list) do
        add(("%-24s %-12s %s"):format(p.repo, p.sha:sub(1, 12), p.ts))
      end
    end
    add("")
  end
  if doc.pushes ~= nil then
    add(
      ("pushes: %d, runs per push: %s (runs of the repositories with a checkout)"):format(
        doc.pushes,
        doc.runs_per_push == vim.NIL and "-" or ("%.1f"):format(doc.runs_per_push)
      )
    )
    add("")
    add(("%-24s %5s %9s %6s %9s"):format("repository", "runs", "minutes", "pushes", "runs/push"))
    for _, repo in ipairs(sorted_keys(doc.repos)) do
      local r = doc.repos[repo]
      add(
        ("%-24s %5d %9.1f %6s %9s"):format(
          repo,
          r.runs,
          r.minutes,
          r.pushes and tostring(r.pushes) or "-",
          (r.runs_per_push == nil or r.runs_per_push == vim.NIL) and "-"
            or ("%.1f"):format(r.runs_per_push)
        )
      )
    end
    return out
  end
  add(("%-24s %5s %9s"):format("repository", "runs", "minutes"))
  for _, repo in ipairs(sorted_keys(doc.repos)) do
    add(("%-24s %5d %9.1f"):format(repo, doc.repos[repo].runs, doc.repos[repo].minutes))
  end
  return out
end

---@class Testing.Stats.Sv
---@field out fun(s: string)
---@field err fun(s: string)
---@field metrics? Testing.Metrics
---@field now? fun(): integer
---@field git? fun(argv: string[], dir: string, stdin?: string): integer, string How `--repos-root` asks git (specs).

---`testing stats ...`
---@param argv string[]
---@param sv Testing.Stats.Sv
---@return integer
function M.main(argv, sv)
  local opts, json, file, check = {}, false, nil, false
  for _, a in ipairs(argv) do
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    if a == "--help" or a == "-h" then
      sv.out(M.USAGE)
      return 0
    elseif a == "--json" then
      json = true
    elseif a == "--pushes" then
      check = true
    elseif key == "since" then
      -- lib.nvim's one calendar: a real day, or `<n>d` as the UTC day n days back.
      local day = require("lib.lua.time.presets").since_utc(value, (sv.now or os.time)())
      if not day then
        sv.err("testing stats: --since: a day (2026-11-09) or a number of days (7d)")
        return 2
      end
      opts.since = day
    elseif key == "repo" and value ~= "" then
      opts.repo = value
    elseif key == "file" and value ~= "" then
      file = value
    elseif key == "repos-root" and value ~= "" then
      opts.repos_root = value
    else
      sv.err("testing stats: unknown argument " .. a)
      sv.err(M.USAGE)
      return 2
    end
  end
  if check and not opts.repos_root then
    sv.err(
      "testing stats: --pushes needs --repos-root=<dir> (the checkouts whose pushes it checks)"
    )
    return 2
  end
  local metrics = require("testing.metrics")
  if not file then
    local m = sv.metrics
      or metrics.from_env(function(name)
        -- the reading side ignores the switches that stop the writing (a child, CI): it reads the user's file
        if name == metrics.OFF_ENV or name == "CI" or name == "TESTING_HEAVY_RUN" then
          return nil
        end
        return os.getenv(name)
      end)
    if not m then
      sv.err("testing stats: no metrics file (set TESTING_METRICS_FILE or --file)")
      return 2
    end
    file = m.path
  end
  local entries, broken = metrics.read(file)
  local doc = M.aggregate(entries, opts)
  if opts.repos_root then
    M.add_pushes(doc, opts.repos_root, opts.since, sv.git)
    if check then
      M.check_pushes(doc, entries, opts.repos_root, opts, sv.git)
    end
  end
  doc.file = file
  doc.broken = broken
  if json then
    sv.out(vim.json.encode(doc))
  else
    for _, line in ipairs(M.lines(doc)) do
      sv.out(line)
    end
    if broken > 0 then
      sv.err(("testing stats: %d line(s) of %s could not be read"):format(broken, file))
    end
  end
  return 0
end

return M
