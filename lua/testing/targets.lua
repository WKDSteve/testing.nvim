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
---  - `class`: a table or a factory docmap.nvim reads as a class or an object (`docmap.core.classes`: `T.__index = T`, a
---    `---@class` with methods, a function that returns a table of functions, `-- docmap: class`), and every table with
---    a `---@class` directly above it. `role` says what it is (`class`, `object`, `module`, `type`), `members` its
---    functions. With a docmap.nvim older than that scan only the annotated tables are listed, without a `role`. A
---    function named `T:m` is a `method`; `class` of a function names the class it belongs to.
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

---What this module reads of a `Docmap.ClassInfo`.
---@class Testing.Targets.ClassInfo
---@field name string
---@field var? string
---@field kind "class"|"object"|"type"|"module"
---@field reason "annotation"|"index"|"factory"|"user"
---@field constructor? string
---@field methods { name: string, line: integer, line_end: integer, params: string[], self: boolean }[]
---@field extends string[]
---@field line integer
---@field line_end integer

---@class Testing.Targets.Member
---@field name string As written (`Stack:pop`), of an object the key of the returned table (`close`).
---@field line integer
---@field params string[]
---@field self boolean Called on an instance.
---@field target? string The id of the member when it is a target of its own.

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
---@field class? string Of a function or method: the id of the class it belongs to.
---@field role? "class"|"object"|"module"|"type" Of a class: what the table is.
---@field reason? "annotation"|"index"|"factory"|"user" Of a class: what says so.
---@field constructor? string Of a class: the id of the function that makes one.
---@field extends? string[] Of a class: the names of its parents.
---@field members? Testing.Targets.Member[] Of a class: its functions, in file order.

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

---The classes and objects docmap.nvim reads in a file; none with a docmap.nvim that has no such scan.
---@param path string
---@param rel string
---@return Testing.Targets.ClassInfo[]
local function scanned_classes(path, rel)
  local ok, scanner = pcall(require, "docmap.core.classes")
  return ok and scanner.scan_file(path, rel) or {}
end

---The class entries of a file: the annotated tables, each with what docmap.nvim says about it, then the classes and
---objects only docmap.nvim finds. Data types without a table and plain modules are no targets.
---@param annotated { name: string, var: string, line: integer }[]
---@param scanned Testing.Targets.ClassInfo[]
---@return { name: string, var?: string, line: integer, info?: Testing.Targets.ClassInfo }[]
local function merged(annotated, scanned)
  local out, by_line = {}, {}
  for _, info in ipairs(scanned) do
    by_line[info.line .. " " .. info.name] = info
  end
  local taken = {}
  for _, c in ipairs(annotated) do
    local info = by_line[c.line .. " " .. c.name]
    if info then
      taken[info] = true
    end
    out[#out + 1] = { name = c.name, var = c.var, line = c.line, info = info }
  end
  for _, info in ipairs(scanned) do
    if not taken[info] and (info.kind == "class" or info.kind == "object") then
      out[#out + 1] = { name = info.name, var = info.var, line = info.line, info = info }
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
    local start = testing_paths.below(root) .. dir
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
            file = path:sub(#testing_paths.below(root) + 1),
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

---What docmap.nvim says of a class, put into its target, and the class into the target of each member.
---@param target Testing.Targets.Target
---@param info Testing.Targets.ClassInfo
---@param functions_at table<integer, { target: Testing.Targets.Target }> The functions of the file by their first line.
---@param listed table<string, string> The ids of the file's targets by name.
function M.describe(target, info, functions_at, listed)
  target.role, target.reason = info.kind, info.reason
  target.extends = info.extends
  target.constructor = info.constructor and listed[info.constructor:match("#(.+)$")] or nil
  target.members = {}
  for _, m in ipairs(info.methods) do
    local own = functions_at[m.line] ---@type { target: Testing.Targets.Target }|nil
    -- two functions on one line: only the one of that name is the member
    if own and own.target.name:match("([%w_]+)$") ~= m.name:match("([%w_]+)$") then
      own = nil
    end
    if own then
      own.target.class = target.id
    end
    target.members[#target.members + 1] = {
      name = m.name,
      line = m.line,
      params = m.params,
      self = m.self,
      target = own and own.target.id or nil,
    }
  end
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
  for _, path in ipairs(walk(root, testing_paths.below(root) .. "lua")) do
    path = testing_paths.norm(path)
    local rel = path:sub(#testing_paths.below(root) + 1)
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
    local entries, added, functions_at = {}, {}, {}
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
      functions_at[fn.line] = functions_at[fn.line] or entries[#entries]
    end
    -- What was a target before docmap.nvim read classes keeps its id: the annotated tables come first, and an object is
    -- named like its factory when nothing else names it, so what is new comes last.
    local annotated = classes(lines)
    for i, c in ipairs(merged(annotated, scanned_classes(root .. "/" .. rel, rel))) do
      local info = c.info
      local object = info ~= nil and info.kind == "object"
      local maker = object and functions_at[c.line] or nil
      local entry = {
        kind = "class",
        name = c.name,
        line = c.line,
        line_end = info and info.line_end or c.line,
        params = {},
        info = info,
        public = ret ~= nil and c.var == ret,
        -- a spec names a class by the variable or the last part of the class name, an object by its factory
        bare = c.name:match("([%w_]+)$"),
      }
      if object then
        entry.public = maker ~= nil and maker.public
        entry.bare = maker and maker.bare or entry.bare
      end
      if i <= #annotated then
        table.insert(entries, i, entry)
      else
        added[#added + 1] = entry
      end
    end
    vim.list_extend(entries, added)
    local hit = {}
    for _, spec in ipairs(specs) do
      if spec.requires[module] then
        hit[#hit + 1] = spec
      end
    end
    local listed = {}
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
      e.target = {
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
      targets[#targets + 1] = e.target
      listed[e.name] = listed[e.name] or id
    end
    for _, e in ipairs(entries) do
      if e.info then
        M.describe(e.target, e.info, functions_at, listed)
      end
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
