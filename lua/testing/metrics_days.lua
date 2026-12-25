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

---Is it a line of the days, of this version and with the fields a reader needs?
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
  return (doc.machine == nil or type(doc.machine) == "string")
    and type(doc.runs) == "number"
    and type(doc.duration_ms) == "number"
    and type(doc.verdicts) == "table"
    and (doc.list == nil or type(doc.list) == "table")
    and (doc.hours == nil or type(doc.hours) == "table")
end

---@param path string
---@return Testing.Metrics.Day[] days
---@return string[] folds
---@return string[] unknown Lines of another version, or broken ones.
---@return string|nil err The file is there and could not be read.
local function load(path)
  local days, folds, unknown = {}, {}, {}
  local f, err = io.open(path, "rb")
  if not f then
    return days, folds, unknown, vim.uv.fs_stat(path) and tostring(err) or nil
  end
  for line in f:lines() do
    line = line:gsub("\r$", "")
    local ok, doc = pcall(vim.json.decode, line)
    if ok and M.is_day(doc) then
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
    end
  end
  f:close()
  return days, folds, unknown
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
    local ms = metrics.ms(metrics.seconds_of(e, "duration")) or 0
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
function M.fold(path, old)
  local f, oerr = io.open(old, "rb")
  if not f then
    return vim.uv.fs_stat(old) == nil, oerr
  end
  local text = f:read("*a") or ""
  f:close()
  local id = vim.fn.sha256(text):sub(1, 16)
  local target = M.path_of(path)
  local days, folds, unknown, err = load(target)
  if err then
    return false, err
  end
  if vim.tbl_contains(folds, id) then
    return true
  end
  M.add(days, (require("testing.metrics").parse(text)))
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
  return wrote and true or false, werr
end

return M
