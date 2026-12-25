---@module 'testing.machines_history'
-- @cache-allow env outside
-- (reads the user's own metrics file and what it kept of the machines, asks the machines over ssh; nothing a spec sees
-- depends on them: specs hand in the file, the list, the clock and a stand-in for ssh)
---@brief What ran on each machine: `testing machines --history` and the runs one by one, `testing machines runs`.
---@description
--- Two questions, two fields: a run is counted on the machine it RAN on, `started_from` names the one its command was
--- given on (missing: the same one).
---
--- Two sources: the metrics of this machine (`testing.metrics`, the days of cut files included), which also hold what it
--- started on others (`ci commit --on=<id>`), and the metrics of each ssh machine, for what was started there. A run that
--- was sent there writes no line over there, so none is in both. The second source is only asked with `--refresh`, with
--- one read-only script over the ssh way of the list and its time limit; the answer is kept beside the metrics file
--- (`machines/<id>.json`) and used until the next one.
---
--- A machine appears with the id and label of the list and nothing else. The name a computer gives itself is compared,
--- never printed and never kept: a run under a name that is neither this machine's nor the asked one's is `unknown`.
---
--- Days are those of the machine that answers (`tz`); points in time are UTC.

local M = {}

M.RUNS_SCHEMA = "testing-machine-runs/1"
M.KEPT_V = 1
---The ids of machines the list has no entry for: this one, its WSL2, and runs of nobody knows where.
M.THIS, M.THIS_WSL, M.UNKNOWN = "this", "this-wsl", "unknown"
M.DEFAULT_DAYS, M.MAX_DAYS = 30, 3660
M.LIMIT, M.MAX_LIMIT = 50, 200
---How much of the lines of a machine is fetched; the days of its cut files come on top.
M.FETCH_BYTES = 4 * 1024 * 1024
---A run longer than this is no run but a broken line.
local MAX_MS = 30 * 86400 * 1000

M.GREEN = { green = true, clean = true, ["known-red"] = true, flaky = true, ["docs-only"] = true }
M.RED = { red = true, regression = true }

---A word of a metrics line as it is printed, and as it can be given back in a filter: other characters are `_`.
---@param v any
---@param max? integer
---@return string|nil nil for no text.
function M.word(v, max)
  if type(v) ~= "string" or v == "" or v == "?" then
    return nil
  end
  return (v:gsub("[\194-\244][\128-\191]*", "_"):gsub("[^%w._-]", "_"):sub(1, max or 80))
end

---Is it a value `--machine` and `--repo` take?
---@param v string
---@return boolean
local function is_word(v)
  return #v <= 80 and v:match("^[%w._-]+$") ~= nil
end

---Seconds since 1970 of a date taken as UTC (`os.time` takes it as local time).
---@param y integer
---@param mo integer
---@param d integer
---@param h? integer
---@param mi? integer
---@param s? integer
---@return integer
local function utc(y, mo, d, h, mi, s)
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + (h or 0) * 3600 + (mi or 0) * 60 + (s or 0)
end

---Midnight UTC of the days seen: thousands of lines share a day. `false`: no day.
---@type table<string, integer|false>
local midnight = {}

---@param v any `YYYY-MM-DDTHH:MM:SSZ`
---@return integer|nil
function M.epoch(v)
  if type(v) ~= "string" then
    return nil
  end
  local day, h, mi, s = v:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d):(%d%d):(%d%d)Z$")
  if not day or h > "23" or mi > "59" or s > "59" then
    return nil
  end
  local start = midnight[day]
  if start == nil then
    local y, mo, d = day:match("^(%d+)%-(%d+)%-(%d+)$")
    local t = utc(
      tonumber(y) --[[@as integer]],
      tonumber(mo) --[[@as integer]],
      tonumber(d) --[[@as integer]]
    )
    -- the 31st of February is another day: a broken line
    start = t >= 0 and os.date("!%Y-%m-%d", t) == day and t or false
    midnight[day] = start
  end
  if not start then
    return nil
  end
  return start + (tonumber(h) or 0) * 3600 + (tonumber(mi) or 0) * 60 + (tonumber(s) or 0)
end

---@param t integer
---@return string
local function iso(t)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", t) --[[@as string]]
end

---The day of a point in time here. Replaced by a spec: its zone must not depend on the machine.
---@param t integer
---@return string
M.local_day = function(t)
  return os.date("%Y-%m-%d", t) --[[@as string]]
end

---What this machine is ahead of UTC at a point in time, in seconds.
---@param t integer
---@return integer
M.offset = function(t)
  local d = os.date("*t", t) --[[@as osdate]]
  return utc(
    d.year --[[@as integer]],
    d.month --[[@as integer]],
    d.day --[[@as integer]],
    d.hour --[[@as integer]],
    d.min --[[@as integer]],
    d.sec --[[@as integer]]
  ) - t
end

---@param now integer
---@return string `+01:00`
local function tz(now)
  local off = M.offset(now)
  local abs = math.abs(off)
  return ("%s%02d:%02d"):format(off < 0 and "-" or "+", math.floor(abs / 3600), abs % 3600 / 60)
end

---@param v any
---@param max number
---@return integer
local function number(v, max)
  if type(v) ~= "number" or v ~= v or v < 0 then
    return 0
  end
  return math.floor(math.min(v, max) + 0.5)
end

---@class Testing.Machines.Item
---@field t integer When it ended (Unix time); of a sum of selections: its hour.
---@field ms integer
---@field kind string
---@field repo string
---@field verdict string
---@field sha? string
---@field profile? string
---@field n? integer A sum of selections: how many. Else one run.
---@field os? string
---@field machine? string The id of the user's list the run was sent to.
---@field stranger? boolean Written under another computer name than that of the file's machine.

---The runs of metrics lines and of folded days.
---@param entries table[] Lines of `metrics.jsonl`.
---@param days table[] Lines of `metrics.days.jsonl`.
---@param host string|nil The name the file's machine gives itself.
---@return Testing.Machines.Item[]
function M.items(entries, days, host)
  local whole = require("testing.metrics_days").WHOLE
  local seconds_of = require("testing.metrics").seconds_of
  local out = {}
  -- the same few words in every line
  local words = {}
  local function word(v, max)
    if type(v) ~= "string" then
      return nil
    end
    local seen = words[max] or {}
    words[max] = seen
    if seen[v] == nil then
      seen[v] = M.word(v, max) or false
    end
    return seen[v] or nil
  end
  local function add(line, t, ms, item)
    if not t then
      return
    end
    item.t = t
    item.ms = number(ms, MAX_MS * (item.n or 1))
    item.kind = word(line.kind, 40) or "unknown"
    item.repo = word(line.repo, 80) or "unknown"
    item.verdict = (word(item.verdict, 40) or "unknown"):lower()
    item.sha = word(item.sha, 12)
    item.profile = word(item.profile, 80)
    item.os = word(line.os, 20)
    item.machine = word(line.machine, 32)
    item.stranger = not host or host == "?" or line.host ~= host or nil
    out[#out + 1] = item
  end
  for _, e in ipairs(entries) do
    add(e, M.epoch(e.ts), seconds_of(e, "duration") * 1000, {
      verdict = e.verdict,
      sha = e.sha,
      profile = e.profile,
      n = not whole[e.kind] and 1 or nil,
    })
  end
  for _, d in ipairs(days) do
    for _, r in ipairs(d.list or {}) do
      if type(r) == "table" then
        local time = type(r[1]) == "string" and r[1] ~= "" and r[1] or "12:00:00"
        add(d, M.epoch(("%sT%sZ"):format(d.day, time)), r[2], {
          verdict = r[3],
          sha = r[4],
          profile = r[5],
        })
      end
    end
    for hour, sum in pairs(d.hours or {}) do
      if type(sum) == "table" then
        add(
          d,
          M.epoch(("%sT%s:00:00Z"):format(d.day, hour == "?" and "12" or tostring(hour))),
          sum[2],
          { n = number(sum[1], 1e6) }
        )
      end
    end
  end
  return out
end

---The script that reads the metrics of a machine: fixed text, it only reads. The first line carries the name the machine
---gives itself (compared, then dropped), the last one says that nothing is missing.
M.FETCH_SCRIPT = table.concat({
  'f="${TESTING_METRICS_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/testing/metrics.jsonl}"',
  'b="${f%.jsonl}"',
  "echo",
  'echo "testing-history begin $(uname -n)"',
  'cat "$b.days.jsonl" 2>/dev/null',
  "echo",
  'c=$(cat "$b.1.jsonl" "$f" 2>/dev/null | wc -c)',
  ('[ "$c" -gt %d ] && echo "testing-history cut"'):format(M.FETCH_BYTES),
  ('cat "$b.1.jsonl" "$f" 2>/dev/null | tail -c %d'):format(M.FETCH_BYTES),
  "echo",
  'echo "testing-history end"',
  "exit 0",
}, "\n") .. "\n"

---What a machine answered to the script; nil when it is not a whole answer.
---@param stdout string
---@return { items: Testing.Machines.Item[], cut: boolean }|nil
function M.parse_fetched(stdout)
  -- the login shell of the machine may greet before the script and say goodbye after it
  local host, rest = ("\n" .. stdout):match("\ntesting%-history begin ([^\r\n]*)\r?\n(.*)$")
  local stop = rest and ("\n" .. rest .. "\n"):find("\ntesting%-history end\r?\n")
  if not host or not stop then
    return nil
  end
  stdout = rest:sub(1, stop - 1)
  local is_day = require("testing.metrics_days").is_day
  local entries, days, cut = {}, {}, false
  for line in stdout:gmatch("[^\r\n]+") do
    if line == "testing-history cut" then
      cut = true
    elseif line:sub(1, 1) == "{" then
      local ok, doc = pcall(vim.json.decode, line)
      if ok and is_day(doc) then
        days[#days + 1] = doc
      elseif ok and type(doc) == "table" and doc.v == 1 and type(doc.kind) == "string" then
        entries[#entries + 1] = doc
      end
    end
  end
  local items = M.items(entries, days, host)
  for _, item in ipairs(items) do
    -- an id in the lines of another machine is one of its list, which says nothing here
    item.machine = item.machine and M.UNKNOWN
  end
  return { items = items, cut = cut }
end

---@param metrics_path string
---@param id string A checked id of the list.
---@return string
function M.kept_path(metrics_path, id)
  return ("%s/machines/%s.json"):format(vim.fs.dirname(metrics_path), id)
end

---@param v any
---@param max integer
---@return boolean
local function is_count(v, max)
  return type(v) == "number" and v >= 0 and v <= max and v == math.floor(v)
end

---The latest point in time that is taken: every `os.date` knows it.
local MAX_T = 32503680000

---Is it a run as `refresh` keeps it? A file changed by hand must not end the command.
---@param i any
---@return boolean
local function is_item(i)
  if type(i) ~= "table" or not is_count(i.t, MAX_T) or not is_count(i.ms, 2 ^ 53) then
    return false
  end
  for _, field in ipairs({ "kind", "repo", "verdict" }) do
    if type(i[field]) ~= "string" then
      return false
    end
  end
  for _, field in ipairs({ "sha", "profile", "os", "machine" }) do
    if i[field] ~= nil and type(i[field]) ~= "string" then
      return false
    end
  end
  return (i.n == nil or is_count(i.n, 2 ^ 53))
    and (i.stranger == nil or type(i.stranger) == "boolean")
end

---What was kept of a machine.
---@param metrics_path string
---@param id string
---@return { at: integer, cut: boolean, items: Testing.Machines.Item[] }|nil
function M.load_kept(metrics_path, id)
  local f = io.open(M.kept_path(metrics_path, id), "rb")
  if not f then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, f:read("*a") or "")
  f:close()
  if not ok or type(doc) ~= "table" or doc.v ~= M.KEPT_V or not is_count(doc.at, MAX_T) then
    return nil
  end
  local items = {}
  for _, i in ipairs(type(doc.items) == "table" and doc.items or {}) do
    if is_item(i) then
      items[#items + 1] = i
    end
  end
  return { at = doc.at, cut = doc.cut == true, items = items }
end

---Ask the ssh machines of the list for their metrics and keep what they say.
---@param list table[]
---@param o { metrics_path: string, now: integer, timeout_s: number, getenv: function }
---@return table<string, "read"|"failed"> states by id; a machine that did not answer has none.
function M.refresh(list, o)
  local answers = require("testing.machines").ask(list, {
    timeout_s = o.timeout_s,
    getenv = o.getenv,
    script = function()
      return M.FETCH_SCRIPT
    end,
  })
  local states = {}
  for id, a in pairs(answers) do
    if a.code == 0 then
      local got = M.parse_fetched(a.stdout or "")
      local wrote = got
        and require("lib.nvim.fs.write.atomic")(
          M.kept_path(o.metrics_path, id),
          vim.json.encode({ v = M.KEPT_V, at = o.now, cut = got.cut, items = got.items }),
          { mkdirp = true }
        )
      states[id] = wrote and "read" or "failed"
    end
  end
  return states
end

---@class Testing.Machines.Ran: Testing.Machines.Item
---@field where string The machine it ran on.
---@field from string|nil The machine it was started on, when that is another one.

---Every known run with the machine it ran on.
---@param list table[]
---@param o { items: Testing.Machines.Item[], kept: table<string, { items: Testing.Machines.Item[] }>, windows: boolean }
---@return Testing.Machines.Ran[]
function M.place(list, o)
  local this, wsl = M.THIS, M.THIS_WSL
  for _, m in ipairs(list) do
    if m.kind == "local" then
      this = m.id
    elseif m.kind == "wsl" then
      wsl = m.id
    end
  end
  local out = {}
  local function add(item, own)
    local ran = vim.tbl_extend("force", {}, item)
    local from = item.stranger and M.UNKNOWN or own
    if item.machine then
      ran.where = item.machine
    elseif item.stranger then
      ran.where = M.UNKNOWN
    elseif own == this and (item.os == "wsl" or (o.windows and item.os == "linux")) then
      -- `ci commit --wsl` writes `wsl`; a suite started inside WSL2 says linux under the same computer name
      ran.where = wsl
      from = item.os == "wsl" and own or wsl
    else
      ran.where = own
    end
    ran.from = from ~= ran.where and from or nil
    out[#out + 1] = ran
  end
  for _, item in ipairs(o.items) do
    add(item, this)
  end
  for id, kept in pairs(o.kept) do
    for _, item in ipairs(kept.items) do
      add(item, id)
    end
  end
  return out
end

---`M.local_day` with a memory: a quarter of an hour lies in one day in every zone.
---@return fun(t: integer): string
local function day_of()
  local seen = {}
  return function(t)
    local slot = math.floor(t / 900)
    seen[slot] = seen[slot] or M.local_day(slot * 900)
    return seen[slot]
  end
end

---The history of one machine.
---@param ran Testing.Machines.Ran[] Its runs.
---@param o { id: string, now: integer, days: integer, day: fun(t: integer): string }
---@return table
function M.summary(ran, o)
  local noon = o.now - (o.now + M.offset(o.now)) % 86400 + 43200
  local first = M.local_day(noon - (o.days - 1) * 86400)
  local last_day = M.local_day(o.now)
  local function sums()
    return {
      runs = 0,
      partial_runs = 0,
      busy = 0,
      verdicts = { green = 0, red = 0, other = 0 },
    }
  end
  local totals, days, repos, from, since = sums(), {}, {}, {}, nil
  local function count(s, r)
    if r.kind == "land" then
      -- the hosted CI does the work, this machine only waits
      s.landings = (s.landings or 0) + 1
      return
    end
    s.busy = s.busy + r.ms
    if r.kind == "sheet" then
      -- a run of the whole folder is a hundred of them: they do not count as runs
      s.sheets = (s.sheets or 0) + 1
      return
    end
    if r.n then
      s.partial_runs = s.partial_runs + r.n
      return
    end
    s.runs = s.runs + 1
    local v = M.GREEN[r.verdict] and "green" or M.RED[r.verdict] and "red" or "other"
    s.verdicts[v] = s.verdicts[v] + 1
  end
  for _, r in ipairs(ran) do
    local day = o.day(r.t)
    since = (not since or day < since) and day or since
    if day >= first and day <= last_day then
      days[day] = days[day] or sums()
      repos[r.repo] = repos[r.repo] or sums()
      repos[r.repo].last = math.max(repos[r.repo].last or 0, r.t)
      count(totals, r)
      count(days[day], r)
      count(repos[r.repo], r)
      if not r.n and r.kind ~= "land" and r.kind ~= "sheet" then
        local id = r.from or o.id
        from[id] = (from[id] or 0) + 1
      end
    end
  end
  local function out(s, head)
    head.runs, head.partial_runs, head.verdicts = s.runs, s.partial_runs, s.verdicts
    head.busy_s = math.floor(s.busy / 1000 + 0.5)
    head.landings = s.landings
    head.sheets = s.sheets
    head.last = s.last and iso(s.last) or nil
    return head
  end
  local doc = { since = since, totals = out(totals, {}), days = {}, repos = {}, started_from = {} }
  for day, s in pairs(days) do
    doc.days[#doc.days + 1] = out(s, { day = day })
  end
  table.sort(doc.days, function(a, b)
    return a.day > b.day
  end)
  for repo, s in pairs(repos) do
    doc.repos[#doc.repos + 1] = out(s, { repo = repo })
  end
  table.sort(doc.repos, function(a, b)
    if a.runs ~= b.runs then
      return a.runs > b.runs
    elseif a.partial_runs ~= b.partial_runs then
      return a.partial_runs > b.partial_runs
    end
    return a.repo < b.repo
  end)
  for id, n in pairs(from) do
    doc.started_from[#doc.started_from + 1] = { machine = id, runs = n }
  end
  table.sort(doc.started_from, function(a, b)
    if a.runs ~= b.runs then
      return a.runs > b.runs
    end
    return a.machine < b.machine
  end)
  return doc
end

---@param ran Testing.Machines.Ran[]
---@return table<string, Testing.Machines.Ran[]>
local function by_machine(ran)
  local out = {}
  for _, r in ipairs(ran) do
    out[r.where] = out[r.where] or {}
    table.insert(out[r.where], r)
  end
  return out
end

---What is known, from the files here (and from the machines `refresh` names): every run with its machine.
---@param list table[]
---@param o { metrics?: { path?: string, host?: string }, entries: table[], now: integer, refresh?: table[], timeout_s?: number, getenv?: function, windows?: boolean }
---@return { ran: Testing.Machines.Ran[], kept: table, states: table<string, string> }
function M.gather(list, o)
  local path = o.metrics and o.metrics.path
  local states, kept, items = {}, {}, {}
  if path then
    if o.refresh then
      states = M.refresh(o.refresh, {
        metrics_path = path,
        now = o.now,
        timeout_s = o.timeout_s or require("testing.machines").TIMEOUT_S,
        getenv = o.getenv or os.getenv,
      })
    end
    for _, m in ipairs(list) do
      if m.kind == "ssh" then
        kept[m.id] = M.load_kept(path, m.id)
      end
    end
    items = M.items(o.entries, require("testing.metrics_days").read(path), o.metrics.host)
  end
  local windows = o.windows
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  return {
    ran = M.place(list, { items = items, kept = kept, windows = windows }),
    kept = kept,
    states = states,
  }
end

---The list with an entry for this machine, and for its WSL2 when something ran there: a history needs a place to stand,
---also for someone who keeps no list.
---@param list table[]
---@param ran Testing.Machines.Ran[]
---@return table[]
function M.with_this(list, ran)
  local out, has = {}, {}
  for _, m in ipairs(list) do
    has[m.kind] = true
    out[#out + 1] = m
  end
  local function add(id, kind, label)
    table.insert(out, { id = id, kind = kind, label = label, capabilities = {}, slots = 1 })
  end
  if not has["local"] then
    add(M.THIS, "local", "This machine")
  end
  if not has.wsl then
    for _, r in ipairs(ran) do
      if r.where == M.THIS_WSL then
        add(M.THIS_WSL, "wsl", "WSL2 of this machine")
        break
      end
    end
  end
  return out
end

---Put the history into a document `testing-machines/1`.
---@param doc table
---@param list table[] The list the document was made of.
---@param got table What `gather` returned.
---@param o { now: integer, days: integer }
function M.extend(doc, list, got, o)
  local per, day, now = by_machine(got.ran), day_of(), iso(o.now)
  local function history(id, kind)
    local h = M.summary(per[id] or {}, { id = id, now = o.now, days = o.days, day = day })
    per[id] = nil
    h.sources = { { what = "here", state = "read", at = now } }
    h.gaps = { "unrecorded-scripts" }
    if kind == "wsl" then
      table.insert(h.gaps, "inside-wsl")
    elseif kind == "ssh" then
      local kept, state = got.kept[id], got.states[id]
      table.insert(h.gaps, "other-accounts")
      if kept and kept.cut then
        table.insert(h.gaps, "older-runs")
      end
      table.insert(h.sources, {
        what = "machine",
        state = state or (kept and "kept" or "never"),
        at = kept and iso(kept.at) or nil,
      })
    end
    return h
  end
  doc.tz = tz(o.now)
  for i, m in ipairs(list) do
    doc.machines[i].history = history(m.id, m.kind)
  end
  if per[M.UNKNOWN] then
    doc.unknown = history(M.UNKNOWN)
  end
  local former = vim.tbl_keys(per)
  table.sort(former)
  for _, id in ipairs(former) do
    doc.former = doc.former or {}
    table.insert(doc.former, { id = id, label = id, history = history(id) })
  end
end

---@class Testing.Machines.RunsArgs
---@field machine? string
---@field repo? string
---@field day? string
---@field limit integer
---@field t? integer The point in time the last page ended at.
---@field seen integer How many runs of that second it had shown.

---@param argv string[] The arguments after `machines runs`, `--json` taken out.
---@return Testing.Machines.RunsArgs|nil
---@return string|nil problem
function M.parse_runs(argv)
  local a = { limit = M.LIMIT, seen = 0 }
  for _, arg in ipairs(argv) do
    local name, value = arg:match("^%-%-(%l+)=(.*)$")
    if name == "machine" or name == "repo" then
      if not is_word(value) then
        return nil, ("--%s takes letters, digits, . _ and -, up to 80"):format(name)
      end
      a[name] = value
    elseif name == "day" then
      if #value ~= 10 or not M.epoch(value .. "T00:00:00Z") then
        return nil, "--day is a day, YYYY-MM-DD"
      end
      a.day = value
    elseif name == "limit" then
      local n = value:match("^%d+$") and #value < 9 and tonumber(value) --[[@as integer]]
      if not n or n < 1 or n > M.MAX_LIMIT then
        return nil, ("--limit is from 1 to %d"):format(M.MAX_LIMIT)
      end
      a.limit = n
    elseif name == "cursor" then
      local t, seen = value:match("^(%d+)%-(%d+)$")
      if not t or #t > 12 or #seen > 9 then
        return nil, "--cursor is the `next` of the page before"
      end
      a.t = tonumber(t) --[[@as integer]]
      a.seen = tonumber(seen) --[[@as integer]]
    else
      return nil, "unknown argument " .. arg
    end
  end
  if not (a.machine or a.repo) then
    return nil, "runs needs --machine=<id> or --repo=<name>"
  end
  return a
end

---One page of the runs, newest first (`testing-machine-runs/1`). The cursor names the second the page ended in and how
---many runs of it were shown: a run that ends meanwhile is newer and moves nothing.
---@param ran Testing.Machines.Ran[]
---@param a Testing.Machines.RunsArgs
---@param now integer
---@return table
function M.runs(ran, a, now)
  local day, hits = day_of(), {}
  for _, r in ipairs(ran) do
    if
      not r.n
      and (not a.machine or r.where == a.machine)
      and (not a.repo or r.repo == a.repo)
      and (not a.day or day(r.t) == a.day)
      and (not a.t or r.t <= a.t)
    then
      hits[#hits + 1] = r
    end
  end
  -- the same order whether a run is still a line or already in a folded day
  local function rest(r)
    return ("%012d\0%s\0%s\0%s\0%s\0%s"):format(
      r.ms,
      r.repo,
      r.kind,
      r.sha or "",
      r.where,
      r.verdict
    )
  end
  table.sort(hits, function(x, y)
    if x.t ~= y.t then
      return x.t > y.t
    end
    return rest(x) < rest(y)
  end)
  local start = 1
  while a.t and start <= a.seen and hits[start] and hits[start].t == a.t do
    start = start + 1
  end
  local doc = { schema = M.RUNS_SCHEMA, generated = iso(now), tz = tz(now), runs = {} }
  for i = start, math.min(#hits, start + a.limit - 1) do
    local r = hits[i]
    local secs = math.floor(r.ms / 1000 + 0.5)
    doc.runs[#doc.runs + 1] = {
      started = iso(math.max(0, r.t - secs)),
      at = iso(r.t),
      machine = r.where,
      started_from = r.from,
      kind = r.kind,
      repo = r.repo,
      sha = r.sha,
      profile = r.profile,
      verdict = r.verdict,
      duration_s = secs,
    }
  end
  local stop = start + #doc.runs - 1
  if #doc.runs > 0 and hits[stop + 1] then
    local t, n = hits[stop].t, 0
    for i = 1, stop do
      n = n + (hits[i].t == t and 1 or 0)
    end
    doc.next = ("%d-%d"):format(t, n)
  end
  return doc
end

---The lines of a history for a reader at a terminal.
---@param doc table
---@param days integer
---@return string[]
function M.render(doc, days)
  local lines = {}
  local function line(id, h)
    local t = h.totals
    lines[#lines + 1] = ("%-10s %d day(s): %d runs (%d green, %d red, %d other), %d selections, %.1f h busy%s"):format(
      id,
      days,
      t.runs,
      t.verdicts.green,
      t.verdicts.red,
      t.verdicts.other,
      t.partial_runs,
      t.busy_s / 3600,
      h.since and (", known since " .. h.since) or ", nothing known"
    )
    if t.sheets then
      lines[#lines + 1] = ("  %d test sheets"):format(t.sheets)
    end
    for i = 1, math.min(5, #h.repos) do
      local r = h.repos[i]
      lines[#lines + 1] = ("  %-28s %d runs, %d selections, %.1f h"):format(
        r.repo,
        r.runs,
        r.partial_runs,
        r.busy_s / 3600
      )
    end
    local own = h.sources[2]
    if own and own.state ~= "read" then
      lines[#lines + 1] = own.at
          and ("  its own runs as of %s (--refresh asks again)"):format(own.at)
        or "  its own runs were never read (--refresh asks it)"
    end
  end
  for _, m in ipairs(doc.machines) do
    line(m.id, m.history)
  end
  for _, m in ipairs(doc.former or {}) do
    line(m.id, m.history)
  end
  if doc.unknown then
    line(M.UNKNOWN, doc.unknown)
  end
  return lines
end

---@param doc table
---@return string[]
function M.render_runs(doc)
  local lines = {}
  for _, r in ipairs(doc.runs) do
    lines[#lines + 1] = ("%s  %-10s %-24s %-16s %-12s %6d s  %s%s"):format(
      r.at,
      r.machine,
      r.repo,
      r.kind,
      r.verdict,
      r.duration_s,
      r.sha or "-",
      r.started_from and ("  from " .. r.started_from) or ""
    )
  end
  if #lines == 0 then
    lines[1] = "no runs"
  elseif doc.next then
    lines[#lines + 1] = "more: --cursor=" .. doc.next
  end
  return lines
end

return M
