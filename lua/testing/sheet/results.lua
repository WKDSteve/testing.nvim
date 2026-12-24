---@module 'testing.sheet.results'
---@brief The last result of each sheet and test case that `testing sheets run` ran, kept in the project's state
---directory, so that a program shows it after the run that made it is gone (`testing call cases`, field `results`).
---@description
--- One JSON file per project, `<state dir of the project>/sheet-results.json` (`testing.state.dir`; never in the
--- repository). It maps the file of a sheet or case, relative to the root with `/` (`TESTS/cases/a.case.json`,
--- `TESTS/sheets/x.sheet.lua`), to its last result: `id` (the sheet's id), `status` (`pass`, `fail`, `skip`), `ts` (UTC,
--- when the run of it ended), `message` (the first failure line, or why it was skipped) and `duration_ms`. A later run
--- replaces the results of what it ran and keeps the others. Two runs at once take turns (`lib.nvim.fs.with_lock`). A
--- file that does not read is a store without results; the next run writes it anew. A skip proves nothing, so it does
--- not take the last result that did with it: `proven` keeps that one (`status`, `ts`, `message`) beside the skip.

local M = {}

---The version of the file; another one reads as empty.
M.VERSION = 1

---At most this many results are kept per project (the newest win).
M.MAX = 5000

---@class Testing.SheetResults.Result
---@field id string The sheet's id.
---@field status "pass"|"fail"|"skip"
---@field ts string When the run of it ended, `YYYY-MM-DDTHH:MM:SSZ`.
---@field message? string The first failure line, or why it was skipped.
---@field duration_ms integer
---@field proven? Testing.SheetResults.Proof Of a skip: the last result before it that was none.

---@class Testing.SheetResults.Proof
---@field status "pass"|"fail"
---@field ts string
---@field message? string

---@param root string
---@param opts? Testing.State.Opts
---@return string
function M.path(root, opts)
  return require("testing.state").dir(root, opts) .. "/sheet-results.json"
end

---@param raw any
---@return Testing.SheetResults.Proof|nil
local function read_proof(raw)
  if
    type(raw) ~= "table"
    or not (raw.status == "pass" or raw.status == "fail")
    or type(raw.ts) ~= "string"
  then
    return nil
  end
  return {
    status = raw.status,
    ts = raw.ts,
    message = type(raw.message) == "string" and raw.message or nil,
  }
end

---The last run of a sheet that did more than skip it.
---@param r? Testing.SheetResults.Result
---@return Testing.SheetResults.Proof|nil
function M.proof(r)
  if not r then
    return nil
  end
  return r.status == "skip" and r.proven or read_proof(r)
end

---The results kept for the project, by file relative to the root.
---@param root string
---@param opts? Testing.State.Opts
---@return table<string, Testing.SheetResults.Result>
function M.read(root, opts)
  local text = require("lib.nvim.fs.read")(M.path(root, opts))
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" or doc.version ~= M.VERSION or type(doc.results) ~= "table" then
    return {}
  end
  local out = {}
  for file, r in pairs(doc.results) do
    if
      type(file) == "string"
      and type(r) == "table"
      and type(r.id) == "string"
      and (r.status == "pass" or r.status == "fail" or r.status == "skip")
      and type(r.ts) == "string"
    then
      out[file] = {
        id = r.id,
        status = r.status,
        ts = r.ts,
        message = type(r.message) == "string" and r.message or nil,
        duration_ms = math.max(0, math.floor(tonumber(r.duration_ms) or 0)),
        proven = r.status == "skip" and read_proof(r.proven) or nil,
      }
    end
  end
  return out
end

---The file of an entry relative to its root, with `/`.
---@param root string
---@param rel string
---@return string
function M.key(root, rel)
  local r = (tostring(rel):gsub("\\", "/"))
  local base = (root:gsub("\\", "/"):gsub("/+$", "")) .. "/"
  if r:sub(1, #base):lower() == base:lower() then
    r = r:sub(#base + 1)
  end
  return (r:gsub("^%./", ""))
end

---The record of one entry that ran.
---@param e Testing.SheetReport.Entry
---@param now integer When the results are kept: the time of an entry that does not say when its run ended.
---@return Testing.SheetResults.Result
local function result_of(e, now)
  local c = e.case --[[@as Testing.State.Case]]
  local message = c.message and (tostring(c.message):match("^[^\r\n]*")) or nil
  return {
    id = e.sheet.id,
    status = (c.status == "fail" or c.status == "skip") and c.status or "pass",
    ts = os.date("!%Y-%m-%dT%H:%M:%SZ", e.ended_at or now) --[[@as string]],
    message = message and message:sub(1, 500) or nil,
    duration_ms = math.max(0, math.floor(tonumber(c.duration_ms) or 0)),
  }
end

---Merge the results of one root into its store and write it.
---@param root string
---@param list Testing.SheetReport.Entry[]
---@param now integer
---@param sopts? Testing.State.Opts
---@return boolean ok
---@return string|nil err
local function store(root, list, now, sopts)
  local results = M.read(root, sopts)
  for _, e in ipairs(list) do
    local key = M.key(root, e.rel)
    local new, old = result_of(e, now), results[key]
    if new.status == "skip" and old and old.id == new.id then
      new.proven = M.proof(old)
    end
    results[key] = new
  end
  local files = vim.tbl_keys(results)
  if #files > M.MAX then
    -- the oldest go first
    table.sort(files, function(a, b)
      return results[a].ts > results[b].ts
    end)
    for i = M.MAX + 1, #files do
      results[files[i]] = nil
    end
  end
  local text = vim.json.encode({ version = M.VERSION, results = results })
  return require("lib.nvim.fs.write.atomic")(M.path(root, sopts), text .. "\n", { mkdirp = true })
end

---Keep the results of entries that just ran (`e.sheet` and the `e.case` that `testing sheets run` set), per root. A store that cannot be written is said in the answer; the run itself is not changed by it.
---@param entries Testing.SheetReport.Entry[]
---@param opts? { state_dir?: string, now?: fun(): integer }
---@return string|nil err The first store that could not be written.
function M.record(entries, opts)
  opts = opts or {}
  local by_root, order = {}, {}
  for _, e in ipairs(entries) do
    if e.sheet and e.case then
      if not by_root[e.root] then
        by_root[e.root] = {}
        order[#order + 1] = e.root
      end
      table.insert(by_root[e.root], e)
    end
  end
  local now = opts.now and opts.now() or os.time()
  local sopts = opts.state_dir and { state_dir = opts.state_dir } or nil
  for _, root in ipairs(order) do
    local path = M.path(root, sopts)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local ok, err = require("lib.nvim.fs.with_lock")(path, function()
      return store(root, by_root[root], now, sopts)
    end)
    if not ok then
      return ("cannot keep the results of %s: %s"):format(root, tostring(err))
    end
  end
  return nil
end

---The results of the test cases (`TESTS/cases/*.case.json`) of the project, sorted by `file`: the path below
---`TESTS/cases`, as `testing call cases` names its files.
---@param root string
---@param opts? Testing.State.Opts
---@return { file: string, id: string, status: string, ts: string, message?: string, duration_ms: integer }[]
function M.cases(root, opts)
  local out = {}
  for file, r in pairs(M.read(root, opts)) do
    local below = file:match("^TESTS/cases/(.+%.case%.json)$")
    if below then
      out[#out + 1] = {
        file = below,
        id = r.id,
        status = r.status,
        ts = r.ts,
        message = r.message,
        duration_ms = r.duration_ms,
      }
    end
  end
  table.sort(out, function(a, b)
    return a.file < b.file
  end)
  return out
end

return M
