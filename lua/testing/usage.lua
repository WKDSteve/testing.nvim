---@module 'testing.usage'
---@brief `testing call usage`: how often each function of a repository ran, per machine, and which specs name it, as the
---document `testing-usage/1`.
---@description
--- The counts are those of runtime-analysis.nvim: its store on this machine and, with a telemetry folder, the newest
--- export of every other machine in it. Which function a telemetry key means says docmap.nvim
--- (`docmap.core.telemetry_join.resolve`); there is no second mapping here, and a key it cannot place is counted and
--- named with its reason, never shown as a function without calls.
---
--- Read only. The store is read from its file: runtime-analysis.nvim's own `paths.dir()` moves the data of old folders
--- and its loader keeps a copy of a file it cannot decode, and looking must do neither.
---
---  - Nothing is summed over machines: their periods differ. Every number stands beside its host and period, so zero
---    calls say "not in this period", never "unused".
---  - `no_spec_names`: the name of the function is in no Lua file of the spec folders. `no_spec_loads_and_names`: no
---    `*_spec.lua` requires its module and names it (the reading of `testing call targets`). Neither says "untested": a
---    function a spec reaches through another one is in both.
---  - Personal numbers: this document stays on the machine. `testing export` never asks this module.

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA = "testing-usage/1"

---The envelope of an export of runtime-analysis.nvim; exports before it named their schema have none.
M.EXPORT_SCHEMA = "runtime-telemetry-export/1"

---Which functions a document lists (`only`).
---@type table<string, true>
M.ONLY = { all = true, unnamed = true, ["unnamed-strict"] = true }

---How deep an export may lie below the telemetry folder (`<host>/<date>/<namespace>.json`, one more to spare).
M.DEPTH = 4
---A telemetry file larger than this is not read.
M.MAX_BYTES = 64 * 1024 * 1024

---@class Testing.Usage.Counts
---@field host string
---@field calls integer
---@field per_session number
---@field mean_ms number|vim.NIL Not measured: null.
---@field max_ms number|vim.NIL
---@field from string `YYYY-MM-DD`
---@field to string
---@field sessions integer

---@class Testing.Usage.Spec: Testing.Targets.Spec
---@field loads boolean It is a spec that requires the module of the function.
---@field flaky boolean A case of the file was flaky in its last run.

---@class Testing.Usage.Function
---@field id string As in `testing-targets/1`.
---@field file string
---@field line integer
---@field module string
---@field name string
---@field no_spec_names boolean
---@field no_spec_loads_and_names boolean
---@field specs Testing.Usage.Spec[]
---@field machines Testing.Usage.Counts[]

---@class Testing.Usage.Source One machine's telemetry of the repository.
---@field host string
---@field source "store"|"export"
---@field data table `RA.Telemetry.Data`, checked by `data_of`.
---@field exported_at? integer
---@field read_at integer When the counts were written: the end of the period where no day is recorded.

---@param n number
---@param digits integer
---@return number
local function round(n, digits)
  local f = 10 ^ digits
  return math.floor(n * f + 0.5) / f
end

---A finite number that is not negative, else nil: the files come from other machines.
---@param v any
---@return number|nil
local function count(v)
  return type(v) == "number" and v >= 0 and v < math.huge and v or nil
end

---@param ts number A time `is_time` accepts.
---@return string
local function day_of(ts)
  return os.date("%Y-%m-%d", math.floor(ts)) --[[@as string]]
end

---A Unix time with a day of its own (a four-digit year): `os.date` has none for a number out of range.
---@param v any
---@return boolean
local function is_time(v)
  return count(v) ~= nil and v < 253402214400
end

---@param v any
---@return boolean
local function is_day(v)
  return type(v) == "string" and v:match("^%d%d%d%d%-%d%d%-%d%d$") ~= nil
end

---@param path string
---@return table|nil value
---@return string|nil err
local function read_json(path)
  local raw = require("lib.nvim.fs.read_bounded")(path, M.MAX_BYTES)
  if not raw then
    return nil, "could not be read"
  end
  local ok, value = pcall(vim.json.decode, raw, { luanil = { object = true, array = true } })
  if not ok or type(value) ~= "table" then
    return nil, "is not a JSON object"
  end
  return value
end

---The counts of a store file or an export as docmap.nvim's join and this module read them: a wrong type is dropped.
---@param raw any
---@param version integer The layout runtime-analysis.nvim writes (`store.VERSION`).
---@return table|nil data
---@return string|nil err
local function data_of(raw, version)
  if type(raw) ~= "table" or raw.version ~= version then
    return nil, "has another data version than this runtime-analysis.nvim"
  end
  if not is_time(raw.started_at) then
    return nil, "does not say when the counting began"
  end
  local out = {
    started_at = raw.started_at,
    sessions = math.floor(count(raw.sessions) or 0),
    functions = {},
    modules = {},
    days = {},
    since = {},
  }
  for key, stats in pairs(type(raw.functions) == "table" and raw.functions or {}) do
    if type(key) == "string" and type(stats) == "table" and count(stats.calls) then
      local t = type(stats.timing) == "table" and stats.timing or {}
      out.functions[key] = {
        calls = math.floor(stats.calls),
        timing = { n = count(t.n) or 0, total_ms = count(t.total_ms), max_ms = count(t.max_ms) },
      }
    end
  end
  for key, module in pairs(type(raw.modules) == "table" and raw.modules or {}) do
    if type(key) == "string" and type(module) == "string" then
      out.modules[key] = module
    end
  end
  for day in pairs(type(raw.days) == "table" and raw.days or {}) do
    if is_day(day) then
      out.days[#out.days + 1] = day
    end
  end
  table.sort(out.days)
  for key, day in pairs(type(raw.since) == "table" and raw.since or {}) do
    if is_day(day) then
      out.since[key] = day
    end
  end
  return out
end

---The first and the last day the counts of a machine cover.
---@param src Testing.Usage.Source
---@return string from
---@return string to
local function period(src)
  local from = day_of(src.data.started_at)
  local days = src.data.days
  local to = days[#days] or day_of(src.read_at)
  return from, to < from and from or to
end

---Put runtime-analysis.nvim on the runtimepath, found as docmap.nvim is: never from the repository that is looked at.
---@return table|nil store `runtime-analysis.telemetry.store`
---@return string|nil err
local function load_runtime()
  local function get()
    local ok, store = pcall(require, "runtime-analysis.telemetry.store")
    return ok and store or nil
  end
  if package.loaded["runtime-analysis.telemetry.store"] then
    return get()
  end
  local deps = require("testing.deps")
  local resolved, failures = deps.resolve_all(
    { "runtime-analysis.nvim" },
    deps.self_dir(),
    { fallback = false }
  )
  if resolved[1] then
    -- first, as for docmap.nvim: an installed copy further back may be older
    deps.add_to_rtp(resolved[1].dir, true)
  end
  local store = get()
  if store then
    return store
  end
  return nil, failures[1] or "it does not load"
end

---The newest export per host below `folder`, and the files of this namespace that are none.
---@param folder string
---@param file_name string `<namespace>.json`
---@param version integer
---@return table<string, Testing.Usage.Source> by_host Keyed by the host in lower case.
---@return { file: string, reason: string }[] skipped
local function exports_of(folder, file_name, version)
  local by_host, skipped = {}, {}
  local files = {}
  for name, kind in testing_paths.dir(folder, { depth = M.DEPTH }) do
    if kind == "file" and vim.fs.basename(name) == file_name then
      files[#files + 1] = name
    end
  end
  table.sort(files)
  for _, name in ipairs(files) do
    local raw, err = read_json(folder .. "/" .. name)
    local data
    if raw then
      if raw.schema ~= nil and raw.schema ~= M.EXPORT_SCHEMA then
        err = "is not " .. M.EXPORT_SCHEMA
      elseif type(raw.host) ~= "string" or raw.host == "" or not is_time(raw.exported_at) then
        err = "is no export: it names no host or no time"
      else
        data, err = data_of(raw.data, version)
      end
    end
    if raw and data then
      local host = raw.host:lower()
      local known = by_host[host]
      if not known or raw.exported_at > known.exported_at then
        by_host[host] = {
          host = raw.host,
          source = "export",
          data = data,
          exported_at = math.floor(raw.exported_at),
          read_at = raw.exported_at,
        }
      end
    else
      skipped[#skipped + 1] = { file = testing_paths.norm(name), reason = tostring(err) }
    end
  end
  return by_host, skipped
end

---The telemetry of `namespace`: the store of this machine, then the exports of the others, by host.
---@param namespace string
---@param opts Testing.Usage.Opts
---@return Testing.Usage.Source[]|nil sources
---@return { file: string, reason: string }[] skipped
---@return string|nil reason Why there is none.
local function sources_of(namespace, opts)
  if opts.runtime == false then
    return nil, {}, "runtime-analysis.nvim is not there"
  end
  local store, err = load_runtime()
  if not store then
    return nil, {}, "runtime-analysis.nvim is not there: " .. tostring(err)
  end
  -- `DIR`, never `dir()`: that one moves files
  local dir = opts.state_dir and opts.state_dir .. "/runtime-analysis.nvim"
    or require("runtime-analysis.telemetry.paths").DIR
  local out, by_host, skipped = {}, {}, {}
  local path = store.data_path(namespace, { dir = dir })
  local file_name = vim.fs.basename(path)
  if opts.telemetry then
    by_host, skipped = exports_of(opts.telemetry, file_name, store.VERSION)
  end
  local stat = vim.uv.fs_stat(path)
  if stat then
    local raw, rerr = read_json(path)
    local data
    if raw then
      data, rerr = data_of(raw.data, store.VERSION)
    end
    if data then
      local host = opts.host or vim.uv.os_gethostname()
      by_host[host:lower()] =
        { host = host, source = "store", data = data, read_at = stat.mtime.sec }
    else
      table.insert(skipped, 1, { file = file_name, reason = "the store " .. tostring(rerr) })
    end
  end
  for _, src in pairs(by_host) do
    out[#out + 1] = src
  end
  if #out == 0 then
    return nil, skipped, ("no telemetry of %s"):format(namespace)
  end
  table.sort(out, function(a, b)
    if (a.source == "store") ~= (b.source == "store") then
      return a.source == "store"
    end
    return a.host:lower() < b.host:lower()
  end)
  return out, skipped
end

---The name runtime-analysis.nvim counts this repository under: what `.docmap.json` says, as docmap.nvim's own join asks
---it, else the directory name (of the main checkout, for a worktree).
---@param root string
---@return string
local function namespace_of(root)
  local ok, conf = pcall(function()
    return require("docmap.config.file").load(root)
  end)
  local named = ok and conf and require("docmap.core.telemetry_join").namespace(conf)
  return type(named) == "string" and named ~= "" and named
    or require("testing.metrics").repo_name(root)
end

---What the spec folders say about a function; each spec file is summed up once.
---@param root string
---@param state_dir? string
---@return fun(module: string, name: string): Testing.Usage.Spec[] specs_for
---@return integer spec_files
local function spec_index(root, state_dir)
  local targets = require("testing.targets")
  local state = require("testing.state")
  local st = state.load(root, { state_dir = state_dir })
  local flaky = {}
  for _, c in ipairs(st.cases or {}) do
    if c.flaky then
      flaky[c.file] = true
    end
  end
  local files = targets.specs_of(root, true)
  local n = 0
  local is_spec, last = {}, {}
  for _, f in ipairs(files) do
    if f.file:match("_spec%.lua$") then
      n = n + 1
      is_spec[f.file] = true
      last[f.file] = targets.last_of(state, st, f.file)
    end
  end
  return function(module, name)
    local bare = name:match("([%w_]+)$")
    local out = {}
    for _, f in ipairs(files) do
      if bare and f.names[bare] then
        out[#out + 1] = {
          file = f.file,
          loads = is_spec[f.file] == true and f.requires[module] == true,
          last = last[f.file],
          flaky = flaky[f.file] == true,
        }
      end
    end
    return out
  end,
    n
end

---Add the counts of one more key of the same function: every call went through exactly one of them.
---@param sum { calls: integer, n: number, total_ms: number, max_ms?: number, from?: string }
---@param stats table|nil nil: wrapped, never called.
---@param since string|nil
local function add_key(sum, stats, since)
  if stats then
    sum.calls = sum.calls + stats.calls
    local t = stats.timing
    if t.n > 0 and t.total_ms then
      sum.n, sum.total_ms = sum.n + t.n, sum.total_ms + t.total_ms
      sum.max_ms = t.max_ms and math.max(sum.max_ms or 0, t.max_ms) or sum.max_ms
    end
  end
  if since and (not sum.from or since < sum.from) then
    sum.from = since
  end
end

---Give the functions the ids `testing-targets/1` has for them: of `a.lua` and `a/init.lua`, one module name, the second
---gets its line where both have a function of the name, whether the other one was measured or not.
---@param root string
---@param functions Testing.Usage.Function[]
local function set_ids(root, functions)
  table.sort(functions, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    return a.line < b.line
  end)
  local names = {}
  ---@param file string
  ---@return table<string, true>
  local function names_of(file)
    if not names[file] then
      names[file] = {}
      if vim.uv.fs_stat(root .. "/" .. file) then
        for _, fn in ipairs((require("docmap.core.functions").scan_file(root .. "/" .. file))) do
          names[file][fn.name] = true
        end
      end
    end
    return names[file]
  end
  local taken = {}
  for _, fn in ipairs(functions) do
    local id = fn.module .. "#" .. fn.name
    local folder = fn.file:match("^(.+)/init%.lua$")
    if taken[id] or folder and names_of(folder .. ".lua")[fn.name] then
      id = id .. ":" .. fn.line
    end
    taken[id] = true
    fn.id = id
  end
end

---The busiest machine decides the place of a function: a sum over machines would mix periods.
---@param fn Testing.Usage.Function
---@return number
local function busiest(fn)
  local top = 0
  for _, m in ipairs(fn.machines) do
    top = math.max(top, m.per_session)
  end
  return top
end

---@class Testing.Usage.Opts
---@field state_dir? string Replaces `stdpath('state')`, for the store and the results of the specs.
---@field telemetry? string A folder with exports of runtime-analysis.nvim (`:RATelemetry export-all`).
---@field namespace? string
---@field only? "all"|"unnamed"|"unnamed-strict"
---@field host? string The name of this machine (specs).
---@field runtime? boolean `false`: as if runtime-analysis.nvim were not there (specs).
---@field docmap? boolean `false`: as if docmap.nvim were not there (specs).

---The usage of the Lua repository at `root` (normalized, absolute). Without telemetry a document that says so.
---@param root string
---@param opts? Testing.Usage.Opts
---@return table|nil doc
---@return string|nil err
function M.document(root, opts)
  opts = opts or {}
  local targets = require("testing.targets")
  if opts.docmap == false then
    return nil, "testing call usage needs docmap.nvim, which is not there"
  end
  local ok, why = targets.load_docmap()
  if not ok then
    return nil, "testing call usage needs docmap.nvim: " .. tostring(why)
  end
  local join = require("docmap.core.telemetry_join")
  if type(join.resolve) ~= "function" then
    return nil, "testing call usage needs a newer docmap.nvim (telemetry_join.resolve)"
  end
  if vim.fn.isdirectory(root .. "/lua") ~= 1 then
    return nil, ("testing call usage: no lua/ folder in %s (Lua repositories only)"):format(root)
  end

  local namespace = opts.namespace or namespace_of(root)
  local doc = {
    schema = M.SCHEMA,
    plugin = "testing.nvim",
    root = root,
    namespace = namespace,
  }
  local sources, skipped, reason = sources_of(namespace, opts)
  doc.skipped = skipped
  if not sources then
    doc.available, doc.reason = false, reason
    return doc
  end
  doc.available = true

  local ir = require("docmap.core.scan").scan({ root = root, source = "lua", cache = false })
  local specs_for, spec_files = spec_index(root, opts.state_dir)
  ---@type table<string, Testing.Usage.Function>
  local by_place = {}
  local functions, machines = {}, {}
  for _, src in ipairs(sources) do
    local data = src.data
    local from, to = period(src)
    local found = join.resolve(ir, data)
    local unplaced = { keys = {}, calls = 0 }
    local function leave(entry, why_not)
      unplaced.calls = unplaced.calls + entry.calls
      unplaced.keys[#unplaced.keys + 1] = { key = entry.key, calls = entry.calls, reason = why_not }
    end
    for _, e in ipairs(found.unresolved) do
      leave(e, e.reason)
    end
    local resolved = {}
    for _, e in ipairs(found.resolved) do
      -- a place without a file or a line is none
      if e.file and e.line then
        resolved[#resolved + 1] = e
      else
        leave(e, "function-not-in-map")
      end
    end
    for _, e in ipairs(found.ambiguous) do
      leave(e, "ambiguous")
    end
    table.sort(unplaced.keys, function(a, b)
      if a.calls ~= b.calls then
        return a.calls > b.calls
      end
      return a.key < b.key
    end)
    machines[#machines + 1] = {
      host = src.host,
      source = src.source,
      from = from,
      to = to,
      sessions = data.sessions,
      exported_at = src.exported_at,
      placed = #resolved,
      unplaced = unplaced,
    }

    local sums, order = {}, {}
    for _, e in ipairs(resolved) do
      local place = ("%s:%d:%s"):format(e.file, e.line, e.fn)
      if not sums[place] then
        sums[place] = { calls = 0, n = 0, total_ms = 0, at = e }
        order[#order + 1] = place
      end
      add_key(sums[place], data.functions[e.key], data.since[e.key])
    end
    for _, place in ipairs(order) do
      local sum = sums[place]
      local fn = by_place[place]
      if not fn then
        local module = targets.module_of(sum.at.file)
        local specs = specs_for(module, sum.at.fn)
        fn = {
          id = "", -- `set_ids`
          file = sum.at.file,
          line = sum.at.line,
          module = module,
          name = sum.at.fn,
          specs = specs,
          no_spec_names = #specs == 0,
          no_spec_loads_and_names = not vim.iter(specs):any(function(s)
            return s.loads
          end),
          machines = {},
        }
        by_place[place] = fn
        functions[#functions + 1] = fn
      end
      fn.machines[#fn.machines + 1] = {
        host = src.host,
        calls = sum.calls,
        per_session = round(sum.calls / math.max(data.sessions, 1), 2),
        mean_ms = sum.n > 0 and round(sum.total_ms / sum.n, 3) or vim.NIL,
        max_ms = sum.n > 0 and sum.max_ms and round(sum.max_ms, 3) or vim.NIL,
        from = sum.from and sum.from > from and sum.from <= to and sum.from or from,
        to = to,
        sessions = data.sessions,
      }
    end
  end

  set_ids(root, functions)
  table.sort(functions, function(a, b)
    local ta, tb = busiest(a), busiest(b)
    if ta ~= tb then
      return ta > tb
    end
    if a.file ~= b.file then
      return a.file < b.file
    end
    return a.line < b.line
  end)

  local only = opts.only or "all"
  local totals = { functions = #functions, called = 0, unnamed = 0, unnamed_strict = 0 }
  local listed = {}
  for _, fn in ipairs(functions) do
    -- "used and no spec names it": a function without a call in any period is not in these two
    local called = vim.iter(fn.machines):any(function(m)
      return m.calls > 0
    end)
    local unnamed, strict = called and fn.no_spec_names, called and fn.no_spec_loads_and_names
    totals.called = totals.called + (called and 1 or 0)
    totals.unnamed = totals.unnamed + (unnamed and 1 or 0)
    totals.unnamed_strict = totals.unnamed_strict + (strict and 1 or 0)
    if
      only == "all"
      or (only == "unnamed" and unnamed)
      or (only == "unnamed-strict" and strict)
    then
      listed[#listed + 1] = fn
    end
  end
  doc.only = only
  doc.spec_files = spec_files
  doc.machines = machines
  doc.totals = totals
  doc.functions = listed
  return doc
end

---The source of the finding of one function of a document (`testing.finding.from_usage`).
---@param doc table
---@param id string
---@return Testing.Finding.Source|nil source
---@return string|nil err
function M.finding_source(doc, id)
  if not doc.available then
    return nil, tostring(doc.reason)
  end
  for _, fn in ipairs(doc.functions) do
    if fn.id == id then
      return require("testing.finding").from_usage(fn)
    end
  end
  return nil, ("no measured function %s"):format(id)
end

---The document as one line of canonical JSON (an empty Lua table is an empty list there).
---@param doc table
---@return string
function M.encode(doc)
  return require("lib.nvim.json.canonical").encode(doc)
end

return M
