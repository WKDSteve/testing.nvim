---@module 'testing.state'
---@brief The last result of a project: one shared state for explorer, hover, quickfix, diagnostics and statusline.
---@description
--- `runs.jsonl` (`testing.history`) keeps only the ids of the red cases. A UI needs more: the counters, the
--- duration, which cases are green, the message of a red one, and whether the file has changed since the case
--- ran. This module is that state, a pure data module: no window, no buffer, no keymap.
---
---   stdpath('state')/testing/<project>/last.json   the last result per case, merged over partial runs
---   stdpath('state')/testing/<project>/prev.json   the one before it (the marker "newly red since the last run")
---
--- **Merged, not replaced.** `testing --file a_spec.lua` must not make the results of `b_spec.lua` disappear: a
--- run replaces the cases it produced (by id) and keeps the others. A file that ran COMPLETELY forgets the ids it
--- no longer produces; a file that no longer exists is dropped.
---
--- **Stale.** Per spec file the store keeps `{ mtime_ns, size }` of the file from when its result was recorded,
--- not in the IR. `is_stale` compares that with `uv.fs_stat`: a file changed since the run, or gone, has an
--- outdated result and must never be shown as a current green. `mtime_ns` is a DECIMAL STRING: nanoseconds since
--- the epoch do not fit a double, and a number that went through JSON would compare unequal to itself.
---
--- **Untrusted input (SEC-32/33/45).** `last.json` is read back like `runs.jsonl`: a size cap before decoding,
--- `pcall` around the decode, every field validated, a case that fails is dropped and counted in `notes`, a file
--- that is not usable at all is ignored with a note. The words of the project under test (titles, messages) lose
--- their control characters and are cut, so no terminal sequence in a test title reaches a window. Nothing from
--- the file is ever used as a path: files are compared with the ones the runner knows.
---
--- It is written atomically (`lib.nvim.fs.write.atomic`) under the lock of `testing.statelock`, bounded in
--- bytes, cases and string lengths. A store is a convenience, not part of the verdict: a failing read or write is
--- returned to the caller, which prints a note and carries on.

local M = {}

---@type integer
M.VERSION = 1
---@type integer
M.MAX_BYTES = 16 * 1024 * 1024
---@type integer
M.MAX_CASES = 100000
---@type integer
M.MAX_FILES = 20000
---@type integer
M.MAX_ID_BYTES = 500
---@type integer
M.MAX_TEXT = 2000
---@type integer
M.MAX_DESCRIBE = 20
---Failing assertions kept per case (`fails`).
---@type integer
M.MAX_FAILS = 20
---Largest `fails_total` taken from a result file or a run (the count of ALL failing assertions of a case).
---@type integer
M.MAX_FAILS_TOTAL = 1000000

local STATUS = {
  pass = true,
  fail = true,
  error = true,
  skip = true,
  xfail = true,
  xpass = true,
  timeout = true,
  crash = true,
}
-- what makes a run red
local BAD = { fail = true, error = true, timeout = true, crash = true, xpass = true }

---The statuses of a case, the worst first: the status of a file is the worst of its cases.
local RANK = {
  crash = 1,
  timeout = 2,
  error = 3,
  fail = 4,
  xpass = 5,
  skip = 6,
  xfail = 7,
  pass = 8,
}
local HELD = { pass = true, xfail = true }

local uv = vim.uv or vim.loop

---@class Testing.State.Fail
---@field line? integer  Source line of the assertion call.
---@field msg? string

---@class Testing.State.Case
---@field id string
---@field file string
---@field line? integer
---@field status Testing.Status
---@field duration_ms number
---@field flaky? boolean
---@field describe? string[]
---@field name? string
---@field na? string|false  Its `n/a` line: the case (or the rest of it) did not apply here. `false`: a green case that had none; absent on a green one: an entry from before this field, nobody knows.
---@field message? string  First failing assertion (or the error, or the skip reason), first line.
---@field unstarted? true  A sheet's case: every failure is a child that did not start in time (`testing.sheet.run`).
---@field expected? string
---@field actual? string
---@field fails? Testing.State.Fail[]  Every failing assertion with its source line (at most `MAX_FAILS`), for a case that is a whole file.
---@field fails_total? integer  How many assertions failed in all; set only when that is more than `#fails` (capped at `MAX_FAILS_TOTAL`).

---@class Testing.State.File
---@field mtime_ns string  Decimal string, nanoseconds since the epoch.
---@field size integer
---@field run string  Id of the run that recorded it.
---@field ts integer
---@field started? integer  When that run discovered its files, before it looked at an input (Unix time). This and the two below are missing in a record from before 2026-12-25.
---@field ok? boolean  Every case of the file that applies here passed in that run (`pass`, `xfail`), and there was one.
---@field cases? integer  How many cases the file had in that run.

---@class Testing.State
---@field root string
---@field run? string  Id of the run that wrote `last.json` last.
---@field ts? integer
---@field partial boolean  The last run did not cover every file or stopped early.
---@field summary table<string, integer>
---@field files table<string, Testing.State.File>
---@field specs? string[]  Every spec file the last run discovered (sorted), whether it ran or not. nil: no run recorded one.
---@field specs_ts? integer  When that list was made (Unix time): a spec file written later is not in it.
---@field cases Testing.State.Case[]
---@field notes string[]
---@field package _by_id table<string, Testing.State.Case> Only this module (its functions take the state, they are no methods).
---@field package _subs (fun(state: Testing.State, event: string))[]

-- =========================================================
-- Text
-- =========================================================

---A word of the project under test, safe to show: control characters replaced, cut to `max` bytes.
---@param s any
---@param max? integer
---@param keep_newlines? boolean
---@return string|nil
local function clean(s, max, keep_newlines)
  if type(s) ~= "string" then
    return nil
  end
  max = max or M.MAX_TEXT
  if #s > max then
    s = s:sub(1, max)
    -- do not leave half a UTF-8 sequence at the cut
    local cut = #s
    while cut > 0 and s:byte(cut) >= 0x80 and s:byte(cut) < 0xC0 do
      cut = cut - 1
    end
    if cut > 0 and s:byte(cut) >= 0xC0 then
      s = s:sub(1, cut - 1)
    end
  end
  if keep_newlines then
    return (s:gsub("[%z\1-\8\11\12\14-\31\127]", "?"))
  end
  return (s:gsub("[%z\1-\31\127]", "?"))
end

---A case or describe title the way the store keeps it (control characters replaced, cut to 300 bytes): what a
---title read from a spec file's text must become before it is compared with a stored `name` or `describe` entry.
---@param s any
---@return string|nil
function M.title(s)
  return clean(s, 300)
end

---@param s any
---@return string|nil
local function first_line(s)
  if type(s) ~= "string" then
    return nil
  end
  return (s:match("^[^\r\n]*"))
end

-- =========================================================
-- Paths and files
-- =========================================================

---Spec file names as the IR spells them: forward slashes.
---@param file string
---@return string
local function norm_file(file)
  return (file:gsub("\\", "/"))
end

---Whether a file name from a result file stays inside the project: relative, no drive, no `..` segment. The
---name is stat'ed (`is_stale`, `snapshot`), so a hostile `last.json` must not be able to point it elsewhere.
---@param file string  Already normalised.
---@return boolean
local function inside(file)
  if file:sub(1, 1) == "/" or file:match("^%a:") then
    return false
  end
  -- a `..` segment, written as a pattern (a literal would read as a path outside the project to the cache key)
  return not (file == ".." or file:find("^%.%./") or file:find("/%.%./") or file:find("/%.%.$"))
end

---Whether a spec file name that came from outside (a result file, the events of a run) may be used: relative to
---the project, no drive, no `..` segment, not longer than an id. Whoever stats or shows such a name asks first.
---@param file any
---@return boolean
function M.inside(file)
  return type(file) == "string"
    and file ~= ""
    and #file <= M.MAX_ID_BYTES
    and inside(norm_file(file))
end

---Where the state of a project lives. A named class, not an inline `{ state_dir?: string }`: LuaLS cannot pass a
---parameter of an inline type with an optional key on to a parameter of the same inline type.
---@class Testing.State.Opts
---@field state_dir? string Replaces `stdpath('state')`.

---The state directory of a project (the one `runs.jsonl` is in).
---@param root string
---@param opts? Testing.State.Opts
---@return string
function M.dir(root, opts)
  return require("testing.history").dir(root, opts)
end

---@param root string
---@param opts? Testing.State.Opts
---@return string
function M.path(root, opts)
  return M.dir(root, opts) .. "/last.json"
end

---@param root string
---@param opts? Testing.State.Opts
---@return string
function M.prev_path(root, opts)
  return M.dir(root, opts) .. "/prev.json"
end

---`{ mtime_ns, size }` of a file now, or nil when it is gone.
---@param root string
---@param file string
---@return { mtime_ns: string, size: integer }|nil
function M.stat(root, file)
  local st = uv.fs_stat(root .. "/" .. file)
  if not st or st.type ~= "file" then
    return nil
  end
  local mt = st.mtime or { sec = 0, nsec = 0 }
  return { mtime_ns = ("%d%09d"):format(mt.sec or 0, mt.nsec or 0), size = st.size or 0 }
end

-- =========================================================
-- The state object
-- =========================================================

---An empty state.
---@param root string
---@return Testing.State
function M.new(root)
  return {
    root = root,
    partial = false,
    summary = {},
    files = {},
    cases = {},
    notes = {},
    _by_id = {},
    _subs = {},
  }
end

---@param st Testing.State
local function reindex(st)
  st._by_id = {}
  for _, c in ipairs(st.cases) do
    st._by_id[c.id] = c
  end
end

---@param st Testing.State
local function recount(st)
  local summary = {}
  for status in pairs(STATUS) do
    summary[status] = 0
  end
  for _, c in ipairs(st.cases) do
    summary[c.status] = summary[c.status] + 1
  end
  st.summary = summary
end

-- =========================================================
-- Validation (the file is untrusted)
-- =========================================================

---@param raw any
---@return Testing.State.Case|nil
---@return string|nil why
local function validate_case(raw)
  if type(raw) ~= "table" then
    return nil, "not an object"
  end
  if type(raw.id) ~= "string" or raw.id == "" or #raw.id > M.MAX_ID_BYTES then
    return nil, "bad id"
  end
  if type(raw.file) ~= "string" or raw.file == "" or #raw.file > M.MAX_ID_BYTES then
    return nil, "bad file"
  end
  if not STATUS[raw.status] then
    return nil, "bad status"
  end
  if
    type(raw.duration_ms) ~= "number"
    or raw.duration_ms ~= raw.duration_ms
    or raw.duration_ms < 0
    or raw.duration_ms > 1e12
  then
    return nil, "bad duration"
  end
  local line = raw.line
  if
    line ~= nil and (type(line) ~= "number" or line ~= math.floor(line) or line < 1 or line > 1e7)
  then
    line = nil
  end
  local describe
  if type(raw.describe) == "table" and #raw.describe <= M.MAX_DESCRIBE then
    describe = {}
    for _, d in ipairs(raw.describe) do
      local t = clean(d, 300)
      if t then
        describe[#describe + 1] = t
      end
    end
  end
  if not inside(norm_file(raw.file)) then
    return nil, "file outside the project"
  end
  local fails, fails_total
  if type(raw.fails) == "table" then
    local kept = 0
    for _, f in ipairs(raw.fails) do
      if kept >= M.MAX_FAILS then
        break
      end
      if type(f) == "table" then
        local fl = f.line
        if type(fl) ~= "number" or fl ~= math.floor(fl) or fl < 1 or fl > 1e7 then
          fl = nil
        end
        fails = fails or {}
        kept = kept + 1
        fails[kept] = { line = fl, msg = clean(first_line(f.msg), M.MAX_TEXT) }
      end
    end
    -- the true count only counts when it is a whole number above what is kept; never trusted beyond the cap
    local ft = raw.fails_total
    if
      fails
      and type(ft) == "number"
      and ft == math.floor(ft)
      and ft > #fails
      and ft <= M.MAX_FAILS_TOTAL
    then
      fails_total = ft
    end
  end
  -- absent stays absent: an entry from before this field does not say whether the case applied here
  local na
  if raw.na == false then
    na = false
  elseif type(raw.na) == "string" then
    na = clean(first_line(raw.na), M.MAX_TEXT)
  end
  return {
    id = raw.id,
    file = norm_file(raw.file),
    line = line,
    status = raw.status,
    duration_ms = raw.duration_ms,
    flaky = raw.flaky == true or nil,
    describe = describe,
    name = clean(raw.name, 300),
    na = na,
    message = clean(first_line(raw.message), M.MAX_TEXT),
    expected = clean(raw.expected, M.MAX_TEXT, true),
    actual = clean(raw.actual, M.MAX_TEXT, true),
    fails = fails,
    fails_total = fails_total,
  }
end

---@param raw any
---@return Testing.State.File|nil
local function validate_file(raw)
  if type(raw) ~= "table" then
    return nil
  end
  if type(raw.mtime_ns) ~= "string" or not raw.mtime_ns:match("^%d+$") or #raw.mtime_ns > 25 then
    return nil
  end
  if type(raw.size) ~= "number" or raw.size ~= math.floor(raw.size) or raw.size < 0 then
    return nil
  end
  if type(raw.run) ~= "string" or #raw.run > 100 then
    return nil
  end
  local ts = raw.ts
  if type(ts) ~= "number" or ts ~= ts or ts < 0 or ts > 4102444800 then
    ts = 0
  end
  local function count(n, max)
    local fine = type(n) == "number" and n == math.floor(n) and n >= 0 and n <= max
    return fine and n or nil
  end
  local ok
  if type(raw.ok) == "boolean" then
    ok = raw.ok
  end
  return {
    mtime_ns = raw.mtime_ns,
    size = raw.size,
    run = raw.run,
    ts = ts,
    started = count(raw.started, 4102444800),
    ok = ok,
    cases = count(raw.cases, 2 ^ 31),
  }
end

---Validate a decoded `last.json` into a state. Never raises.
---@param root string
---@param raw any
---@return Testing.State|nil
---@return string[] notes
function M.validate(root, raw)
  local notes = {}
  if type(raw) ~= "table" then
    return nil, { "not an object" }
  end
  if raw.v ~= M.VERSION then
    return nil, { "unknown version" }
  end
  if type(raw.cases) ~= "table" or #raw.cases > M.MAX_CASES then
    return nil, { "bad case list" }
  end
  local st = M.new(root)
  if type(raw.run) == "string" and #raw.run <= 100 then
    st.run = raw.run
  end
  if type(raw.ts) == "number" and raw.ts == raw.ts and raw.ts >= 0 and raw.ts <= 4102444800 then
    st.ts = raw.ts
  end
  st.partial = raw.partial == true
  local dropped, seen = 0, {}
  for _, rc in ipairs(raw.cases) do
    local c = validate_case(rc)
    if c and not seen[c.id] then
      seen[c.id] = true
      st.cases[#st.cases + 1] = c
    else
      dropped = dropped + 1
    end
  end
  if dropped > 0 then
    notes[#notes + 1] = ("%d unusable case(s) ignored"):format(dropped)
  end
  if type(raw.files) == "table" then
    local n, bad = 0, 0
    for file, rf in pairs(raw.files) do
      n = n + 1
      local f = type(file) == "string"
        and #file <= M.MAX_ID_BYTES
        and n <= M.MAX_FILES
        and inside(norm_file(file))
        and validate_file(rf)
      if f then
        st.files[norm_file(file)] = f
      else
        bad = bad + 1
      end
    end
    if bad > 0 then
      notes[#notes + 1] = ("%d unusable file record(s) ignored"):format(bad)
    end
  end
  if type(raw.specs) == "table" and #raw.specs <= M.MAX_FILES then
    local specs, seen_spec, bad = {}, {}, 0
    for _, file in ipairs(raw.specs) do
      local rel = M.inside(file) and norm_file(file) or nil
      if rel and not seen_spec[rel] then
        seen_spec[rel] = true
        specs[#specs + 1] = rel
      else
        bad = bad + 1
      end
    end
    if bad > 0 then
      notes[#notes + 1] = ("%d unusable spec file name(s) ignored"):format(bad)
    end
    table.sort(specs)
    st.specs = specs
    local sts = raw.specs_ts
    st.specs_ts = (type(sts) == "number" and sts == sts and sts >= 0 and sts <= 4102444800)
        and math.floor(sts)
      or 0
  end
  reindex(st)
  recount(st)
  return st, notes
end

-- =========================================================
-- Load
-- =========================================================

---Read a state file.
---@param root string
---@param path string
---@return Testing.State|nil state  nil: no file, or not usable (then `notes` says why)
---@return string[] notes
local function read_file(root, path)
  local stat = uv.fs_stat(path)
  if not stat then
    return nil, {}
  end
  if stat.type ~= "file" then
    return nil, { ("%s is not a regular file: ignored"):format(path) }
  end
  if stat.size > M.MAX_BYTES then
    return nil, { ("%s is larger than %d bytes: ignored"):format(path, M.MAX_BYTES) }
  end
  local text, err = require("lib.nvim.fs.read")(path)
  if not text then
    return nil, { ("%s cannot be read: %s"):format(path, tostring(err)) }
  end
  local ok, decoded = pcall(require("lib.nvim.json").decode, text)
  if not ok or type(decoded) ~= "table" then
    return nil, { ("%s is not valid JSON: ignored"):format(path) }
  end
  local st, notes = M.validate(root, decoded)
  if not st then
    return nil, { ("%s is not a result file (%s): ignored"):format(path, notes[1] or "?") }
  end
  for i, n in ipairs(notes) do
    notes[i] = ("%s: %s"):format(path, n)
  end
  return st, notes
end

---Load the last result of a project. Always returns a state: an empty one when there is no file or it is not
---usable, with the reason in `notes`.
---@param root string
---@param opts? Testing.State.Opts
---@return Testing.State
function M.load(root, opts)
  local ok, st, notes = pcall(read_file, root, M.path(root, opts))
  if not ok then
    local empty = M.new(root)
    empty.notes = { ("%s cannot be read: %s"):format(M.path(root, opts), tostring(st)) }
    return empty
  end
  st = st or M.new(root)
  st.notes = notes
  return st
end

---The result before the last one, or nil.
---@param root string
---@param opts? Testing.State.Opts
---@return Testing.State|nil
function M.load_prev(root, opts)
  local ok, st = pcall(read_file, root, M.prev_path(root, opts))
  return ok and st or nil
end

-- =========================================================
-- Queries
-- =========================================================

---Counters of the state, a copy.
---@param st Testing.State
---@return { run?: string, ts?: integer, partial: boolean, summary: table<string, integer>, cases: integer, files: integer, failed: integer, stale: integer }
function M.snapshot(st)
  local failed, stale = 0, 0
  for _, c in ipairs(st.cases) do
    if BAD[c.status] then
      failed = failed + 1
    end
  end
  for file in pairs(st.files) do
    if M.is_stale(st, file) then
      stale = stale + 1
    end
  end
  local files = 0
  for _ in pairs(st.files) do
    files = files + 1
  end
  return {
    run = st.run,
    ts = st.ts,
    partial = st.partial,
    summary = vim.deepcopy(st.summary),
    cases = #st.cases,
    files = files,
    failed = failed,
    stale = stale,
  }
end

---The case with this id.
---@param st Testing.State
---@param id string
---@return Testing.State.Case|nil
function M.case(st, id)
  return st._by_id[id]
end

---The case a line belongs to: the case of `file` with the largest definition line at or before `line`. With
---`opts.exact` only a case defined on that very line.
---@param st Testing.State
---@param file string
---@param line integer
---@param opts? { exact?: boolean }
---@return Testing.State.Case|nil
function M.case_at(st, file, line, opts)
  file = norm_file(file)
  local best
  for _, c in ipairs(st.cases) do
    if c.file == file and c.line and c.line <= line then
      if not best or c.line > best.line then
        best = c
      end
    end
  end
  if best and opts and opts.exact and best.line ~= line then
    return nil
  end
  return best
end

---Whether the result of a spec file is outdated: the file changed since the result was recorded, is gone, or has
---no record at all. Never a current green for an old result.
---@param st Testing.State
---@param file string
---@return boolean stale
---@return string|nil reason  `changed`, `gone` or `no result`
function M.is_stale(st, file)
  file = norm_file(file)
  local rec = st.files[file]
  if not rec then
    return true, "no result"
  end
  local now = M.stat(st.root, file)
  if not now then
    return true, "gone"
  end
  if now.mtime_ns ~= rec.mtime_ns or now.size ~= rec.size then
    return true, "changed"
  end
  return false
end

---@class Testing.State.FileSummary
---@field file string
---@field total integer
---@field counts table<string, integer>
---@field failed string[]  ids of the red cases
---@field duration_ms number
---@field ts? integer
---@field stale boolean
---@field stale_reason? string

---Summary of one spec file, or nil when the store knows no case of it.
---@param st Testing.State
---@param file string
---@return Testing.State.FileSummary|nil
function M.file_summary(st, file)
  file = norm_file(file)
  local out = { file = file, total = 0, counts = {}, failed = {}, duration_ms = 0 }
  for _, c in ipairs(st.cases) do
    if c.file == file then
      out.total = out.total + 1
      out.counts[c.status] = (out.counts[c.status] or 0) + 1
      out.duration_ms = out.duration_ms + c.duration_ms
      if BAD[c.status] then
        out.failed[#out.failed + 1] = c.id
      end
    end
  end
  if out.total == 0 then
    return nil
  end
  local rec = st.files[file]
  out.ts = rec and rec.ts or nil
  out.stale, out.stale_reason = M.is_stale(st, file)
  return out
end

---The worst status per spec file. A case that does not apply here (`na`) does not count, unless it is red; a file with
---nothing else is `skip`.
---@param cases Testing.State.Case[]
---@return table<string, { status: string, cases: integer }>
local function worst_of(cases)
  local by = {}
  for _, c in ipairs(cases) do
    local f = by[c.file] or { cases = 0 }
    by[c.file] = f
    f.cases = f.cases + 1
    local counts = type(c.na) ~= "string" or BAD[c.status]
    if counts and (not f.status or (RANK[c.status] or 1) < (RANK[f.status] or 1)) then
      f.status = c.status
    end
  end
  for _, f in pairs(by) do
    f.status = f.status or "skip"
  end
  return by
end

---@class Testing.State.FileState
---@field file string
---@field status string  The worst status of its cases.
---@field stale boolean  Not proven for the file as it is now.
---@field ts? integer  When the last run that ran the whole file started (Unix time).

---What is known of each spec file that is still there, by name. A file that never ran is not in the list, and a green
---one without `stale` is one whose last WHOLE run was green: a run of a selection of its cases can make a file red, never
---green. A file that only ran in selections is listed when it is red.
---@param st Testing.State
---@return Testing.State.FileState[]
function M.file_states(st)
  local out = {}
  for file, f in pairs(worst_of(st.cases)) do
    local rec = st.files[file]
    if (rec or BAD[f.status]) and M.stat(st.root, file) then
      local stale = M.is_stale(st, file)
      if rec and HELD[f.status] then
        -- fewer cases than the whole run had: some were dropped, one of them may have been red
        stale = stale or rec.ok ~= true or not rec.cases or f.cases < rec.cases
      end
      out[#out + 1] = { file = file, status = f.status, stale = stale, ts = rec and rec.started }
    end
  end
  table.sort(out, function(a, b)
    return a.file < b.file
  end)
  return out
end

---The red cases, by file and line.
---@param st Testing.State
---@return Testing.State.Case[]
function M.failures(st)
  local out = {}
  for _, c in ipairs(st.cases) do
    if BAD[c.status] then
      out[#out + 1] = c
    end
  end
  table.sort(out, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    if (a.line or 0) ~= (b.line or 0) then
      return (a.line or 0) < (b.line or 0)
    end
    return a.id < b.id
  end)
  return out
end

---Ids that are red now and were not red in `prev` (the marker "newly red since the last run").
---@param st Testing.State
---@param prev? Testing.State
---@return table<string, true>
function M.newly_failed(st, prev)
  local was = {}
  if prev then
    for _, c in ipairs(prev.cases) do
      if BAD[c.status] then
        was[c.id] = true
      end
    end
  end
  local out = {}
  for _, c in ipairs(st.cases) do
    if BAD[c.status] and not was[c.id] then
      out[c.id] = true
    end
  end
  return out
end

-- =========================================================
-- Subscribe
-- =========================================================

---Call `fn(state, event)` whenever the state changes (`apply`, `reload`). A callback that raises is dropped from
---the call, not from the list, and cannot hurt the others.
---@param st Testing.State
---@param fn fun(state: Testing.State, event: string)
---@return fun() unsubscribe
function M.subscribe(st, fn)
  st._subs[#st._subs + 1] = fn
  return function()
    for i, f in ipairs(st._subs) do
      if f == fn then
        table.remove(st._subs, i)
        return
      end
    end
  end
end

---@param st Testing.State
---@param event string
local function emit(st, event)
  for _, fn in ipairs(vim.list_slice(st._subs)) do
    pcall(fn, st, event)
  end
end

-- =========================================================
-- Apply a run
-- =========================================================

---The state entry of one IR case.
---@param c Testing.Result.Case
---@return Testing.State.Case
local function from_ir(c)
  local message, expected, actual
  local fails, failed = nil, 0
  for _, a in ipairs(c.assertions or {}) do
    if a.ok == false then
      if not message then
        message = first_line(a.msg)
        expected, actual = a.expected, a.actual
      end
      fails = fails or {}
      failed = failed + 1
      if #fails < M.MAX_FAILS then
        fails[#fails + 1] = { line = a.line, msg = clean(first_line(a.msg), M.MAX_TEXT) }
      end
    end
  end
  -- the list is cut at MAX_FAILS; the count of all of them is kept apart so a report never says "20" for 32
  local fails_total = (fails and failed > #fails) and math.min(failed, M.MAX_FAILS_TOTAL) or nil
  if not message and c.error then
    message = first_line(c.error.message)
  end
  if not message and c.reason then
    message = first_line(c.reason)
  end
  local describe
  if type(c.describe) == "table" then
    describe = {}
    for i = 1, math.min(#c.describe, M.MAX_DESCRIBE) do
      describe[#describe + 1] = clean(c.describe[i], 300)
    end
  end
  -- said for every green case, also that it had none: an entry without the field is an old one, not a proven one
  local na
  if type(c.na) == "string" then
    na = clean(first_line(c.na), M.MAX_TEXT)
  elseif c.status == "pass" then
    na = false
  end
  return {
    id = c.id,
    file = norm_file(c.file),
    line = c.line,
    status = c.status,
    duration_ms = c.duration_ms,
    flaky = c.flaky == true or nil,
    describe = describe,
    name = clean(c.name, 300),
    na = na,
    message = clean(message, M.MAX_TEXT),
    expected = clean(expected, M.MAX_TEXT, true),
    actual = clean(actual, M.MAX_TEXT, true),
    fails = fails,
    fails_total = fails_total,
  }
end

---@class Testing.State.ApplyInfo
---@field ran_files? table<string, true>  Files that ran WITHOUT a case restriction: they forget ids they no longer produce and their file record is renewed.
---@field known_files? table<string, true>  Every discovered file; records and cases of other files are dropped, and the list is kept as `specs`. nil = keep all.
---@field known_time? integer  When `known_files` were discovered (Unix time; default: the time of the record).
---@field partial? boolean  The run covered a selection or stopped early.
---@field time? integer  Unix time (tests).
---@field stat? fun(root: string, file: string): { mtime_ns: string, size: integer }|nil  Replaces `M.stat` (tests).

---Merge a finished run into the state: the cases it produced replace the ones with the same id, the others stay.
---Emits `apply`.
---@param st Testing.State
---@param res Testing.Result
---@param info? Testing.State.ApplyInfo
---@return Testing.State
function M.apply(st, res, info)
  info = info or {}
  local ran_files = info.ran_files or {}
  local known = info.known_files
  local produced, now = {}, {}
  for _, c in ipairs(res.cases) do
    produced[c.id] = from_ir(c)
    now[#now + 1] = produced[c.id]
  end
  local kept = {}
  for _, c in ipairs(st.cases) do
    local gone = known ~= nil and not known[c.file]
    if not (produced[c.id] or ran_files[c.file] or gone) then
      kept[#kept + 1] = c
    end
  end
  vim.list_extend(kept, now)
  -- bounded: the newest results stay
  while #kept > M.MAX_CASES do
    table.remove(kept, 1)
  end
  st.cases = kept
  reindex(st)
  recount(st)

  local stat = info.stat or M.stat
  local ts = info.time or os.time()
  -- the moment of the discovery, not of the record: a spec written while the run went is newer than the list
  local started = info.known_time
  if type(started) ~= "number" or started ~= started or started < 0 or started > ts then
    started = nil
  end
  local at = math.floor(started or ts)
  local worst = worst_of(now)
  for file in pairs(ran_files) do
    local rec = stat(st.root, file)
    local f = worst[norm_file(file)]
    if rec then
      st.files[norm_file(file)] = {
        mtime_ns = rec.mtime_ns,
        size = rec.size,
        run = res.run.id,
        ts = ts,
        started = started and at or nil, -- never the end of the run in its place
        ok = f ~= nil and HELD[f.status] == true,
        cases = f and f.cases or 0,
      }
    end
  end
  if known then
    for file in pairs(st.files) do
      if not known[file] then
        st.files[file] = nil
      end
    end
    -- what the run discovered, for a reader that must not run the discovery itself (a tree view)
    local specs = {}
    for file in pairs(known) do
      if M.inside(file) and #specs < M.MAX_FILES then
        specs[#specs + 1] = norm_file(file)
      end
    end
    table.sort(specs)
    st.specs, st.specs_ts = specs, at
  end
  st.run, st.ts, st.partial = res.run.id, ts, info.partial == true
  emit(st, "apply")
  return st
end

---One case of a run that is still going (an event of `testing.run.events`): its status and duration replace the
---ones of the case with that id, a case the state does not know is added. The cost does not grow with the state.
---The words of a failure (message, expected, actual, the failing assertions) are not in an event: they are kept
---while the status stays what it was and dropped when it changes, so a case never shows the text of another
---outcome. The file records are left alone: only a finished run (`apply`) says a file ran. Emits `case`.
---@param st Testing.State
---@param ev { id: string, file: string, status: string, duration_ms: number }  Untrusted like a result file.
---@return Testing.State.Case|nil case  nil: the event is not usable and nothing changed
function M.apply_case(st, ev)
  if type(ev) ~= "table" then
    return nil
  end
  local case = validate_case({
    id = ev.id,
    file = ev.file,
    status = ev.status,
    duration_ms = ev.duration_ms,
  })
  if not case then
    return nil
  end
  local known = st._by_id[case.id]
  if known then
    if known.file ~= case.file then
      return nil
    end
    if known.status ~= case.status then
      st.summary[known.status] = math.max(0, (st.summary[known.status] or 0) - 1)
      st.summary[case.status] = (st.summary[case.status] or 0) + 1
      known.status = case.status
      known.message, known.expected, known.actual = nil, nil, nil
      known.fails, known.fails_total = nil, nil
    end
    -- an event does not say whether the case applied here; the finished run (`apply`) does
    known.na = nil
    known.duration_ms = case.duration_ms
    case = known
  else
    if #st.cases >= M.MAX_CASES then
      return nil
    end
    case.name = clean(case.id:match(".*::(.*)$"), 300)
    st.cases[#st.cases + 1] = case
    st._by_id[case.id] = case
    st.summary[case.status] = (st.summary[case.status] or 0) + 1
  end
  emit(st, "case")
  return case
end

-- =========================================================
-- Save
-- =========================================================

---@param st Testing.State
---@return table
local function to_json(st)
  local cases = {}
  for _, c in ipairs(st.cases) do
    cases[#cases + 1] = {
      id = c.id,
      file = c.file,
      line = c.line,
      status = c.status,
      duration_ms = c.duration_ms,
      flaky = c.flaky,
      describe = c.describe,
      name = c.name,
      na = c.na,
      message = c.message,
      expected = c.expected,
      actual = c.actual,
      fails = c.fails,
      fails_total = c.fails_total,
    }
  end
  return {
    v = M.VERSION,
    run = st.run,
    ts = st.ts,
    partial = st.partial,
    files = st.files,
    specs = st.specs,
    specs_ts = st.specs_ts,
    cases = cases,
  }
end

---Write the state (and keep the previous one as `prev.json`). Call it while the lock of `last.json` is held.
---@param st Testing.State
---@param opts? Testing.State.Opts
---@return boolean ok
---@return string|nil err
function M.write_locked(st, opts)
  local path = M.path(st.root, opts)
  local text, err = require("lib.nvim.json").encode(to_json(st))
  if not text then
    return false, "cannot encode the result: " .. tostring(err)
  end
  if #text > M.MAX_BYTES then
    return false, ("the result is larger than %d bytes: not stored"):format(M.MAX_BYTES)
  end
  local atomic = require("lib.nvim.fs.write.atomic")
  local old = uv.fs_stat(path)
  if old and old.type == "file" and old.size <= M.MAX_BYTES then
    local prev_text = require("lib.nvim.fs.read")(path)
    if prev_text then
      -- losing the previous copy only loses the "newly red" marker
      atomic(M.prev_path(st.root, opts), prev_text, { mkdirp = true })
    end
  end
  local wrote, werr = atomic(path, text, { mkdirp = true })
  if not wrote then
    return false, ("cannot write %s: %s"):format(path, tostring(werr))
  end
  return true
end

---Merge a finished run into `last.json`: read it again under the lock (a run that finished meanwhile keeps its
---cases), apply, write. This is what the run driver calls.
---@param root string
---@param res Testing.Result
---@param info? Testing.State.ApplyInfo
---@param opts? Testing.State.Opts
---@return boolean ok
---@return string|nil err
---@return Testing.State|nil state
function M.record(root, res, info, opts)
  local path = M.path(root, opts)
  local result_state
  local locked, ok, err = require("testing.statelock").with(path, function()
    local st = M.load(root, opts)
    M.apply(st, res, info)
    result_state = st
    return M.write_locked(st, opts)
  end)
  if not locked then
    return false, tostring(ok)
  end
  if ok then
    -- the marker that lets `testing state prune` tell this folder's project (a convenience: never fails the record)
    pcall(require("testing.state_prune").mark, M.dir(root, opts), root)
  end
  return ok, err, result_state
end

return M
