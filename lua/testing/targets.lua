---@module 'testing.targets'
---@brief `testing call targets`: the functions, methods and classes of a repository that a test can name, as the
---document `testing-targets/1`, with the specs that touch each one and their last result.
---@description
--- The source of the functions is docmap.nvim (`docmap.core.functions.scan_file`, the extraction behind its module map),
--- so a function the map lists is a target here. docmap.nvim is optional for testing.nvim: without it this command
--- fails, it never answers with an empty list.
---
--- Read only: no spec, no pipeline and no `.testing.lua` of the repository runs. Lua only (the sources below `lua/`,
--- `@types` folders left out).
---
---  - `public`: the function belongs to the table the module returns (`M.foo`, `M:foo`) and is not `---@internal`;
---    everything else (`local function`, functions of other tables) is internal.
---  - `class`: a `---@class` annotation directly above the table that holds it. A function named `T:m` is a `method`.
---  - A spec (`*_spec.lua` below `TESTS`, `tests` or `spec`) touches a target when it requires the module and names the
---    function; `last` is the state of that file from the last local run (`testing.state`), absent when it never ran.

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA = "testing-targets/1"

---The folders specs are looked for in.
M.SPEC_DIRS = { "TESTS", "tests", "spec" }

---What this module reads of a `Docmap.FunctionInfo` (docmap.nvim's types are not in the check of this repository).
---@class Testing.Targets.Fn
---@field name string
---@field signature? string
---@field line integer
---@field line_end integer
---@field params? { name: string, type?: string, optional?: boolean }[]

---@class Testing.Targets.Spec
---@field file string
---@field last? { status: "pass"|"fail"|"skip", ts?: integer, stale: boolean }

---@class Testing.Targets.Target
---@field id string `<module>#<name>`, with `:<line>` when a module defines a name twice.
---@field file string Relative to the root.
---@field line integer
---@field line_end integer
---@field kind "function"|"method"|"class"
---@field language "lua"
---@field module string The name `require` takes.
---@field name string As written (`M.add`, `M:push`, a class name).
---@field public boolean
---@field params { name: string, type?: string, optional: boolean }[]
---@field specs Testing.Targets.Spec[]

---The module name of a source file below `lua/`.
---@param rel string `lua/a/b.lua`
---@return string
function M.module_of(rel)
  local name = rel:gsub("^lua/", ""):gsub("%.lua$", ""):gsub("/init$", "")
  return (name:gsub("/", "."))
end

---The table a module returns: the name after its last `return` at the start of a line.
---@param lines string[]
---@return string|nil
local function returned(lines)
  for i = #lines, 1, -1 do
    local name = lines[i]:match("^return%s+setmetatable%(%s*([%a_][%w_]*)")
      or lines[i]:match("^return%s+([%a_][%w_]*)%s*$")
    if name then
      return name
    end
  end
  return nil
end

---The classes of a file: `---@class X` above `local T = {` (or `T = {`).
---@param lines string[]
---@return { name: string, var: string, line: integer }[]
local function classes(lines)
  local out = {}
  local pending
  for i, line in ipairs(lines) do
    local class = line:match("^%s*%-%-%-@class%s+([%a_][%w_.]*)")
    if class then
      pending = class
    elseif pending and not line:match("^%s*%-%-") then
      local var = line:match("^%s*local%s+([%a_][%w_]*)%s*=%s*{")
        or line:match("^%s*([%a_][%w_.]*)%s*=%s*{")
        or line:match("^%s*local%s+([%a_][%w_]*)%s*=%s*setmetatable%(")
      if var then
        out[#out + 1] = { name = pending, var = var, line = i }
      end
      pending = nil
    end
  end
  return out
end

---The parameters of a signature, with type and optional flag from the annotations where they name them.
---@param fn Testing.Targets.Fn
---@return { name: string, type?: string, optional: boolean }[]
local function params_of(fn)
  local documented = {}
  for _, p in ipairs(fn.params or {}) do
    documented[p.name] = p
  end
  local out = {}
  local inner = (fn.signature or ""):match("%((.*)%)%s*$") or ""
  for name in inner:gmatch("[^,%s]+") do
    local p = documented[name]
    local type_ = p and p.type ~= "" and p.type or nil
    out[#out + 1] = { name = name, type = type_, optional = p and p.optional == true or false }
  end
  return out
end

---The files below `start` that docmap.nvim's walk includes; none when it cannot read them.
---@param root string
---@param start string
---@return string[]
local function walk(root, start)
  local ok, files = pcall(require("docmap.core.scan").walk_included, root, start)
  return ok and files or {}
end

---The specs of a repository with what each one requires and names (docmap.nvim is loaded: `M.load_docmap`).
---@param root string
---@param every? boolean Every Lua file of the spec folders (helpers too), not only `*_spec.lua` (`testing.usage`).
---@return { file: string, requires: table<string, true>, names: table<string, boolean> }[]
function M.specs_of(root, every)
  local spec_scan = require("docmap.core.spec_scan")
  local out, seen = {}, {}
  for _, dir in ipairs(M.SPEC_DIRS) do
    local start = root .. "/" .. dir
    if vim.fn.isdirectory(start) == 1 then
      for _, path in ipairs(walk(root, start)) do
        path = testing_paths.norm(path)
        -- `TESTS` and `tests` are one folder on a case-insensitive file system
        local real = vim.uv.fs_realpath(path) or path
        local key = require("testing.platform").is_windows() and real:lower() or real
        if path:match(every and "%.lua$" or "_spec%.lua$") and not seen[key] then
          seen[key] = true
          local f = io.open(path, "rb")
          local src = f and f:read("*a") or ""
          if f then
            f:close()
          end
          local requires = {}
          for name in src:gmatch("require%s*%(?%s*[\"']([%w_.%-]+)[\"']") do
            requires[name] = true
          end
          local facts = spec_scan.facts(path)
          out[#out + 1] = {
            file = path:sub(#root + 2),
            requires = requires,
            names = facts and facts.names or {},
          }
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return a.file < b.file
  end)
  return out
end

---The last result of a spec file from the project's state.
---@param state table
---@param st table
---@param file string
---@return table|nil
function M.last_of(state, st, file)
  local sum = state.file_summary(st, file)
  if not sum then
    return nil
  end
  local status = #sum.failed > 0 and "fail" or (sum.counts.pass and "pass" or "skip")
  return { status = status, ts = sum.ts, stale = sum.stale == true }
end

---Put docmap.nvim on the runtimepath: `$DOCMAP_NVIM_DIR`, else the checkout beside this runner. Never a path below
---the repository that is looked at: its `.deps/docmap.nvim` would run code of that repository.
---@return boolean ok, string|nil err
function M.load_docmap()
  if package.loaded["docmap.core.functions"] then
    return true
  end
  local deps = require("testing.deps")
  local resolved, failures = deps.resolve_all(
    { "docmap.nvim" },
    deps.self_dir(),
    { fallback = false }
  )
  if resolved[1] then
    -- first: a `docmap/` folder of the current directory must not win through `package.path`
    deps.add_to_rtp(resolved[1].dir, true)
  end
  if pcall(require, "docmap.core.functions") then
    return true
  end
  return false, failures[1] or "docmap.nvim could not be loaded"
end

---The targets of the Lua repository at `root` (normalized, absolute).
---@param root string
---@param opts? { state_dir?: string, docmap?: boolean } `docmap = false`: as if docmap.nvim were not there (specs).
---@return table|nil doc, string|nil err
function M.document(root, opts)
  opts = opts or {}
  if opts.docmap == false then
    return nil, "testing call targets needs docmap.nvim, which is not there"
  end
  local ok, why = M.load_docmap()
  if not ok then
    return nil, "testing call targets needs docmap.nvim: " .. tostring(why)
  end
  if vim.fn.isdirectory(root .. "/lua") ~= 1 then
    return nil, ("testing call targets: no lua/ folder in %s (Lua repositories only)"):format(root)
  end
  local functions = require("docmap.core.functions")
  local state = require("testing.state")

  local st = state.load(root, { state_dir = opts.state_dir })
  -- one summary per spec file: `file_summary` walks every case of the state
  local lasts = {}
  local function last(file)
    if lasts[file] == nil then
      lasts[file] = M.last_of(state, st, file) or false
    end
    return lasts[file] or nil
  end
  local specs = M.specs_of(root)
  local targets = {}

  local files = {}
  for _, path in ipairs(walk(root, root .. "/lua")) do
    path = testing_paths.norm(path)
    local rel = path:sub(#root + 2)
    if rel:match("%.lua$") and not rel:match("/@types/") then
      files[#files + 1] = rel
    end
  end
  table.sort(files)

  local seen_ids = {}
  for _, rel in ipairs(files) do
    local module = M.module_of(rel)
    local lines = vim.fn.readfile(root .. "/" .. rel)
    local ret = returned(lines)
    local found = classes(lines)
    local entries = {}
    for _, c in ipairs(found) do
      entries[#entries + 1] = {
        kind = "class",
        name = c.name,
        line = c.line,
        line_end = c.line,
        public = ret ~= nil and c.var == ret,
        params = {},
        -- a spec names a class by the variable or the last part of the class name
        bare = c.name:match("([%w_]+)$"),
      }
    end
    for _, fn in ipairs((functions.scan_file(root .. "/" .. rel))) do
      local owner, sep = fn.name:match("^(.+)([.:])[%w_]+$")
      entries[#entries + 1] = {
        kind = sep == ":" and "method" or "function",
        name = fn.name,
        line = fn.line,
        line_end = fn.line_end,
        public = not fn.internal and ret ~= nil and owner == ret,
        params = params_of(fn),
        bare = fn.name:match("([%w_]+)$"),
      }
    end
    local hit = {}
    for _, spec in ipairs(specs) do
      if spec.requires[module] then
        hit[#hit + 1] = spec
      end
    end
    for _, e in ipairs(entries) do
      local id = module .. "#" .. e.name
      if seen_ids[id] then
        id = id .. ":" .. e.line
      end
      seen_ids[id] = true
      local named = {}
      for _, spec in ipairs(hit) do
        if e.bare and spec.names[e.bare] then
          named[#named + 1] = { file = spec.file, last = last(spec.file) }
        end
      end
      targets[#targets + 1] = {
        id = id,
        file = rel,
        line = e.line,
        line_end = e.line_end,
        kind = e.kind,
        language = "lua",
        module = module,
        name = e.name,
        public = e.public,
        params = e.params,
        specs = named,
      }
    end
  end
  table.sort(targets, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.id < b.id
  end)
  return {
    schema = M.SCHEMA,
    plugin = "testing.nvim",
    root = root,
    languages = { "lua" },
    targets = targets,
    spec_files = #specs,
  }
end

---The document as one line of canonical JSON (an empty Lua table is an empty list there).
---@param doc table
---@return string
function M.encode(doc)
  return require("lib.nvim.json.canonical").encode(doc)
end

return M
