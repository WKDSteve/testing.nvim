---@module 'testing.metrics_days'
---@brief What stays of the metrics after the file was cut: one line per day, machine, repository and kind of run.
---@description
--- `testing.metrics` keeps two files of 8 MB. Before the older one is replaced its lines are folded into
--- `metrics.days.jsonl` next to it, which is never cut:
---
---   { v = 1, day, host, os, machine?, repo, kind, runs, duration_ms, verdicts = { [verdict] = n }, list?, hours? }
---
--- `host` is the machine that started the runs, `machine` the one of the user's list they ran on (`ci commit --on=<id>`)
--- when that is another one.
---
--- `list` names the runs one by one, oldest first, for the kinds that stand for a whole state (`M.WHOLE`: a suite, a
--- pipeline, a checked commit (quick or full), a landing) and for a test sheet (its id is the profile): `{ "<HH:MM:SS>", duration_ms, verdict, sha, profile }`, the
--- sha cut to 12, `""` for what the run did not say. Selections (`suite-partial`) are sums only, of the day and of its
--- hours: `hours = { ["<HH>"] = { runs, duration_ms } }`.
---
--- Days and hours are UTC. A reader that shows days of another time zone moves the runs of `list` and the `hours`.
---
--- The first line, `{ v = 1, folds = { "<id>", ... } }`, names the files folded last: a run that was killed between the
--- fold and the delete of the old file does not count it twice. The file is replaced in one step. A line this version
--- does not know is carried over as it is, never dropped.
---
--- No run is in two places: a line is either still in `metrics.jsonl` / `metrics.1.jsonl` or folded.

local M = {}

M.SCHEMA_V = 1

---The kinds whose runs are kept one by one.
M.WHOLE = {
  suite = true,
  ci = true,
  ["ci-commit"] = true,
  ["ci-commit-quick"] = true,
  land = true,
  sheet = true,
}

---How many folded files the first line names.
M.MAX_FOLDS = 16

---@class Testing.Metrics.Day
---@field v integer
---@field day string `YYYY-MM-DD`, UTC.
---@field host string
---@field os string
---@field machine? string
---@field repo string
---@field kind string
---@field runs integer
---@field duration_ms integer
---@field verdicts table<string, integer>
---@field list? any[][] `{ time, duration_ms, verdict, sha, profile }`
---@field hours? table<string, integer[]> `{ runs, duration_ms }` per hour, for the kinds without a `list`.

---The file that belongs to a metrics file.
---@param path string `.../metrics.jsonl`
---@return string
function M.path_of(path)
  return (path:gsub("%.jsonl$", "")) .. ".days.jsonl"
end

---@param d table
---@return string
local function key_of(d)
  return table.concat({ d.day, d.host, d.os, d.machine or "", d.repo, d.kind }, "\0")
end

---@param v any
---@param default string
---@return string
local function text_of(v, default)
  return type(v) == "string" and v or default
end

---Is it a number JSON can write? `1e999` and `NaN` are read as numbers and end the encoder.
---@param v any
---@return boolean
local function is_number(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

---@param v any
---@param kinds string[]
---@return boolean
local function is_tuple(v, kinds)
  if type(v) ~= "table" then
    return false
  end
  for i, kind in ipairs(kinds) do
    if type(v[i]) ~= kind or kind == "number" and not is_number(v[i]) then
      return false
    end
  end
  return true
end

local RUN = { "string", "number", "string", "string", "string" }
local HOUR = { "number", "number" }

---Is it a line of the days, of this version and with the fields a reader needs, down to each run and each sum? What
---passes can be added to (`M.add`): one broken value would stop every later cut.
---@param doc any
---@return boolean
function M.is_day(doc)
  if type(doc) ~= "table" or doc.v ~= M.SCHEMA_V then
    return false
  end
  for _, field in ipairs({ "day", "host", "os", "repo", "kind" }) do
    if type(doc[field]) ~= "string" then
      return false
    end
  end
  if
    not (doc.machine == nil or type(doc.machine) == "string")
    or not is_number(doc.runs)
    or not is_number(doc.duration_ms)
    or type(doc.verdicts) ~= "table"
    or not (doc.list == nil or type(doc.list) == "table" and vim.islist(doc.list))
    or not (doc.hours == nil or type(doc.hours) == "table")
  then
    return false
  end
  for verdict, n in pairs(doc.verdicts) do
    if type(verdict) ~= "string" or not is_number(n) then
      return false
    end
  end
  for _, run in ipairs(doc.list or {}) do
    if not is_tuple(run, RUN) then
      return false
    end
  end
  for hour, sum in pairs(doc.hours or {}) do
    if type(hour) ~= "string" or not is_tuple(sum, HOUR) then
      return false
    end
  end
  return true
end

---Is it a line of another version of this file or of the metrics? This version cannot read it and keeps it as it is.
---@param doc any
---@return boolean
local function is_other_version(doc)
  return type(doc) == "table" and type(doc.v) == "number" and doc.v ~= M.SCHEMA_V
end

---@param path string
---@return Testing.Metrics.Day[] days
---@return string[] folds
---@return string[] unknown Lines of another version, or broken ones.
---@return string|nil err The file is there and could not be read.
---@return string[] broken The broken ones of them.
local function load(path)
  local days, folds, unknown, broken = {}, {}, {}, {}
  local f, err = io.open(path, "rb")
  if not f then
    return days, folds, unknown, vim.uv.fs_stat(path) and tostring(err) or nil, broken
  end
  for line in f:lines() do
    line = line:gsub("\r$", "")
    local ok, doc = pcall(vim.json.decode, line)
    -- a line is written again: one the encoder refuses (`NaN` in a field of its own) is a broken one
    if ok and M.is_day(doc) and pcall(vim.json.encode, doc) then
      days[#days + 1] = doc
    elseif
      ok
      and type(doc) == "table"
      and doc.v == M.SCHEMA_V
      and type(doc.folds) == "table"
      and #folds == 0
    then
      folds = vim.tbl_filter(function(id)
        return type(id) == "string"
      end, doc.folds)
    elseif line ~= "" then
      unknown[#unknown + 1] = line
      if not (ok and is_other_version(doc)) then
        broken[#broken + 1] = line
      end
    end
  end
  f:close()
  return days, folds, unknown, nil, broken
end

---Put a copy of a file with broken lines next to it, once for the same lines.
---@param path string The file of the days.
---@param broken string[]
---@return string|nil note What to tell; nil when these lines were told before.
local function set_aside(path, broken)
  local id = vim.fn.sha256(table.concat(broken, "\n")):sub(1, 8)
  local copy = ("%s.broken-%s.jsonl"):format((path:gsub("%.jsonl$", "")), id)
  if vim.uv.fs_stat(copy) then
    return nil
  end
  local ok, err = vim.uv.fs_copyfile(path, copy)
  return ("metrics: %d line(s) of %s cannot be read, they do not count and stay as they are (%s)"):format(
    #broken,
    path,
    ok and "a copy of the file: " .. copy or "no copy: " .. tostring(err)
  )
end

---The kept days, as they are in the file: by day, then machine, repository and kind.
---@param path string The metrics file (`metrics.jsonl`).
---@return Testing.Metrics.Day[]
function M.read(path)
  return (load(M.path_of(path)))
end

---Add runs to days: a day that is already there grows.
---@param days Testing.Metrics.Day[]
---@param entries table[] Lines of the metrics file.
---@return Testing.Metrics.Day[] days The same list, sorted.
function M.add(days, entries)
  local metrics = require("testing.metrics")
  local by, grown = {}, {}
  for _, d in ipairs(days) do
    by[key_of(d)] = d
  end
  for _, e in ipairs(entries) do
    local day, time = text_of(e.ts, ""):match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d:%d%d)")
    local new = {
      v = M.SCHEMA_V,
      day = day or "?",
      host = text_of(e.host, "?"),
      os = text_of(e.os, "?"),
      machine = type(e.machine) == "string" and e.machine or nil,
      repo = text_of(e.repo, "?"),
      kind = text_of(e.kind, "?"),
      runs = 0,
      duration_ms = 0,
      verdicts = {},
    }
    local d = by[key_of(new)]
    if not d then
      d = new
      by[key_of(d)] = d
      days[#days + 1] = d
    end
    local ms = metrics.ms(metrics.seconds_of(e, "duration"))
    ms = is_number(ms) and ms or 0
    local verdict = text_of(e.verdict, "?")
    d.runs = d.runs + 1
    d.duration_ms = d.duration_ms + ms
    d.verdicts[verdict] = (d.verdicts[verdict] or 0) + 1
    if M.WHOLE[d.kind] then
      d.list = d.list or {}
      d.list[#d.list + 1] =
        { time or "", ms, verdict, text_of(e.sha, ""):sub(1, 12), text_of(e.profile, "") }
      grown[d] = true
    else
      d.hours = d.hours or {}
      local hour = time and time:sub(1, 2) or "?"
      local sum = d.hours[hour] or { 0, 0 }
      d.hours[hour] = { sum[1] + 1, sum[2] + ms }
    end
  end
  for d in pairs(grown) do
    -- a run is written when it ends, runs in parallel out of order
    table.sort(d.list, function(a, b)
      if a[1] ~= b[1] then
        return a[1] < b[1]
      end
      return a[2] < b[2]
    end)
  end
  table.sort(days, function(a, b)
    return key_of(a) < key_of(b)
  end)
  return days
end

---Fold a metrics file that is about to go into the days.
---@param path string The metrics file (`metrics.jsonl`), which names the file of the days.
---@param old string The file to fold (`metrics.1.jsonl`).
---@return boolean ok true also when it was folded before, or is not there.
---@return string|nil err
---@return string|nil note Broken lines of the days, to be told.
function M.fold(path, old)
  local f, oerr = io.open(old, "rb")
  if not f then
    return vim.uv.fs_stat(old) == nil, oerr
  end
  local text = f:read("*a") or ""
  f:close()
  local id = vim.fn.sha256(text):sub(1, 16)
  local target = M.path_of(path)
  local days, folds, unknown, err, broken = load(target)
  if err then
    return false, err
  end
  if vim.tbl_contains(folds, id) then
    return true
  end
  M.add(days, (require("testing.metrics").parse(text)))
  -- a run that a later version wrote goes along as it is; only what is no line at all is lost
  for line in text:gmatch("[^\r\n]+") do
    local ok, doc = pcall(vim.json.decode, line)
    if ok and is_other_version(doc) then
      unknown[#unknown + 1] = line
    end
  end
  local note = #broken > 0 and set_aside(target, broken) or nil
  folds[#folds + 1] = id
  while #folds > M.MAX_FOLDS do
    table.remove(folds, 1)
  end
  local lines = { vim.json.encode({ v = M.SCHEMA_V, folds = folds }) }
  for _, d in ipairs(days) do
    lines[#lines + 1] = vim.json.encode(d)
  end
  vim.list_extend(lines, unknown)
  local wrote, werr = require("lib.nvim.fs.write.atomic")(
    target,
    table.concat(lines, "\n") .. "\n",
    { mkdirp = true }
  )
  return wrote and true or false, werr, note
end

return M
