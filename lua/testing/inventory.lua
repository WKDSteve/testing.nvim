---@module 'testing.inventory'
-- @cache-env REPOS_DIR NVIM_CONFIG_DIR
---@brief `testing inventory`: which kinds of tests the fleet has, per repository, with their files and cases.
---@description
--- ```
--- testing inventory [--roots=<dir>[,<dir>...]] [--json=<file>] [--kind=<kind>[,<kind>...]]
--- ```
---
--- The first step of the analysis of how tests are written across the repositories: the census. Each checkout
--- directly below `$REPOS_DIR` and `$NVIM_CONFIG_DIR` (the fleet of `testing callers`, `testing.callers.fleet`), or
--- the directories of `--roots`, is listed (`git ls-files`, else walked) and every test file is put in one kind:
---
--- | kind | file | a case is |
--- |---|---|---|
--- | `spec` | `*_spec.lua` | an `it(` at the start of a line; the file for `harness` and `script` |
--- | `sheet` | `*.sheet.lua` whose `engine` is not `manual` (`rpc` when it names none) | the sheet |
--- | `manual` | `*.sheet.lua` with `engine = "manual"`: a guided walk for a person | the sheet |
--- | `e2e` | `*.spec.*` / `*.test.*` (js, ts, mjs, cjs, jsx, tsx) that imports `@playwright/test` | a `test(` / `it(` |
--- | `js-unit` | the same names without playwright (vitest, `node:test`, ...) | a `test(` / `it(` |
--- | `rust-it` | `*.rs` below a `tests/` folder | a `#[test]` (also `#[tokio::test]`, ...) |
--- | `rust-unit` | any other `*.rs` with `#[cfg(test)]` | a `#[test]` |
--- | `py` | `test_*.py`, `*_test.py` | a `def test_` |
---
--- Files below a `fixtures`, `__fixtures__` or `testdata` folder are test data, not tests, and are not counted.
--- A spec also gets its dialect: `harness` (`return function(H)` at the top level, testing.nvim's own style),
--- `busted` (`describe` / `it`) or `script` (run from top to bottom, its own bootstrap and `assert`); a sheet its
--- engine, the `engine` key of the table it returns. Text, not a parser: a case written in a loop is one case or none.
---
--- Exit 0, 2 usage, 3 when the JSON file cannot be written. Reads only; allowed on the workstation.

local testing_paths = require("testing.paths")
local M = {}

M.EXIT_OK, M.EXIT_USAGE, M.EXIT_FAILED = 0, 2, 3

---The kinds in the order of the table.
M.KINDS = { "spec", "sheet", "manual", "e2e", "js-unit", "rust-it", "rust-unit", "py" }

M.USAGE = table.concat({
  "usage: testing inventory [--roots=<dir>[,<dir>...]] [--json=<file>] [--kind=<kind>[,<kind>...]]",
  "  --roots=<dirs>   count below these directories instead of the fleet (comma separated)",
  "  --json=<file>    also write every test file (path, kind, cases, dialect or engine) as JSON",
  "  --kind=<kinds>   only these kinds: " .. table.concat(M.KINDS, ", "),
  "  fleet: each checkout below $REPOS_DIR and $NVIM_CONFIG_DIR (the nvim config)",
  "  exit: 0, 2 usage, 3 the JSON file cannot be written",
}, "\n")

---Folders whose files are test data, not tests.
M.DATA_DIRS = { fixtures = true, __fixtures__ = true, testdata = true }

---Files larger than this are not read (generated bundles); they still count, with no cases.
M.MAX_FILE_BYTES = 1024 * 1024

---@param p string
---@return string
local function norm(p)
  return testing_paths.trim(testing_paths.norm(p))
end

---The kind a path names before its text is read: `js` and `rust` are decided by the text (`M.refine`).
---@param rel string Repository-relative, forward slashes.
---@return "spec"|"sheet"|"js"|"rust-it"|"rust"|"py"|nil kind nil: no test file
function M.classify(rel)
  for seg in rel:gmatch("([^/]+)/") do
    if M.DATA_DIRS[seg] then
      return nil
    end
  end
  local base = rel:match("([^/]+)$") or rel
  if base:match("%.sheet%.lua$") then
    return "sheet"
  end
  if base:match("_spec%.lua$") then
    return "spec"
  end
  local ext = base:match("%.spec%.([%a]+)$") or base:match("%.test%.([%a]+)$")
  if ext and (ext:match("^[cm]?[jt]sx?$")) then
    return "js"
  end
  if base:match("%.rs$") then
    if ("/" .. rel):find("/tests/", 1, true) then
      return "rust-it"
    end
    return "rust"
  end
  if base:match("^test_.+%.py$") or base:match("^.+_test%.py$") then
    return "py"
  end
  return nil
end

---Lines of a text, `\r` dropped.
---@param text string
---@return fun(): string|nil
local function lines(text)
  return (text .. "\n"):gmatch("([^\n]*)\r?\n")
end

---@param text string
---@param starts string[] Lua patterns anchored at the start of a line (after the indent).
---@return integer
local function count_starts(text, starts)
  local n = 0
  for line in lines(text) do
    local body = line:match("^%s*(.*)$")
    for _, p in ipairs(starts) do
      if body:match("^" .. p) then
        n = n + 1
        break
      end
    end
  end
  return n
end

local JS_CASE = { "it%s*%(", "it%.only%s*%(", "test%s*%(", "test%.only%s*%(" }
local LUA_CASE = { "it%s*%(" }
local PY_CASE = { "def test_", "async def test_" }

---@param text string
---@return integer
local function rust_cases(text)
  local n = 0
  for line in lines(text) do
    -- `#[test]`, `#[tokio::test]`, `#[rstest]`, `#[test_case(...)]`: an attribute whose last name ends in test
    local attr = line:match("^%s*#%[%s*([%w_:]+)")
    if attr and (attr:match("test$") or attr:match("::test$") or attr == "test_case") then
      n = n + 1
    end
  end
  return n
end

---@class Testing.Inventory.File
---@field path string Repository-relative.
---@field kind string One of `M.KINDS`.
---@field cases integer
---@field dialect? string A spec: `harness`, `busted`, `script`.
---@field engine? string A sheet: its engine (`rpc` when it names none).

---The kind of a file from its path and text, its cases, and its dialect or engine.
---@param rel string
---@param text string|nil nil: not read (too large); counts as a file without cases.
---@return Testing.Inventory.File|nil nil: no test after all (a Rust file without `#[cfg(test)]`)
function M.refine(rel, text)
  local kind = M.classify(rel)
  if not kind then
    return nil
  end
  text = text or ""
  if kind == "spec" then
    -- the file returns the function the harness calls (`return function(H)` at the top level): one case, the file
    if text:match("^return%s+function%s*%(") or text:match("\nreturn%s+function%s*%(") then
      return { path = rel, kind = "spec", cases = 1, dialect = "harness" }
    end
    local cases = count_starts(text, LUA_CASE)
    if cases > 0 or count_starts(text, { "describe%s*%(" }) > 0 then
      return { path = rel, kind = "spec", cases = cases, dialect = "busted" }
    end
    -- a file run from top to bottom (its own bootstrap, `assert`): one case, the file
    return { path = rel, kind = "spec", cases = 1, dialect = "script" }
  end
  if kind == "sheet" then
    -- the engine of the sheet: a key of the table it returns (on the `return {` line, or at the indent of the first
    -- key below it), not an `engine` deeper inside (`setup({ picker = { engine = "select" } })`); the table is
    -- `return { ... }` or `local sheet = { ... }` with `return sheet` at the end
    local engine, inside, indent
    local value = "engine%s*=%s*[\"']([%w_%-]+)[\"']"
    local name = text:match("\nreturn%s+([%a_][%w_]*)%s*$")
      or text:match("\nreturn%s+([%a_][%w_]*)%s*\n")
    local open = name and ("^local%s+" .. name .. "%s*=%s*{") or "^return%s*{"
    for line in lines(text) do
      if not inside then
        if line:match(open) then
          inside = true
          engine = line:match(open .. ".-%f[%w_]" .. value)
        end
      elseif not indent then
        if line:match("%S") and not line:match("^%s*%-%-") then
          indent = line:match("^([ \t]*)")
        end
      end
      if indent and not engine then
        engine = line:match("^" .. indent .. value)
      end
      if engine then
        break
      end
    end
    engine = engine or "rpc"
    return {
      path = rel,
      kind = engine == "manual" and "manual" or "sheet",
      cases = 1,
      engine = engine,
    }
  end
  if kind == "js" then
    local e2e = text:find("@playwright/test", 1, true) ~= nil
    return { path = rel, kind = e2e and "e2e" or "js-unit", cases = count_starts(text, JS_CASE) }
  end
  if kind == "rust" then
    if not text:find("#[cfg(test)]", 1, true) then
      return nil
    end
    return { path = rel, kind = "rust-unit", cases = rust_cases(text) }
  end
  if kind == "rust-it" then
    return { path = rel, kind = "rust-it", cases = rust_cases(text) }
  end
  return { path = rel, kind = "py", cases = count_starts(text, PY_CASE) }
end

---@class Testing.Inventory.Io
---@field git fun(dir: string, args: string[]): string|nil stdout, nil when git fails
---@field read fun(path: string): string|nil

---@type Testing.Inventory.Io
M.io = {
  git = function(dir, args)
    local cmd = require("testing.git_safe").argv(vim.list_extend({ "-C", dir }, args))
    local ok, r = pcall(function()
      return vim.system(cmd, { text = true }):wait()
    end)
    if not ok or r.code ~= 0 then
      return nil
    end
    return r.stdout
  end,
  read = function(path)
    local st = vim.uv.fs_stat(path)
    if not st or st.size > M.MAX_FILE_BYTES then
      return nil
    end
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local s = f:read("*a")
    f:close()
    return s
  end,
}

---The repository-relative paths below a directory that may be tests: `git ls-files` of a checkout (tracked and
---untracked, not ignored), any other folder walked without the directories of `testing.callers.SKIP_DIRS`.
---@param dir string
---@param io_ Testing.Inventory.Io
---@return string[] rels
local function candidates(dir, io_)
  local out = {}
  local listed = vim.uv.fs_stat(dir .. "/.git")
    and io_.git(dir, { "ls-files", "-z", "--cached", "--others", "--exclude-standard" })
  if listed then
    local seen = {}
    for rel in listed:gmatch("[^%z]+") do
      if not seen[rel] and M.classify(rel) then
        seen[rel] = true
        out[#out + 1] = rel
      end
    end
  else
    local skip = require("testing.callers").SKIP_DIRS
    for name, kind in
      testing_paths.dir(dir, {
        depth = math.huge,
        skip = function(d)
          return not skip[vim.fs.basename(d)]
        end,
      })
    do
      if kind == "file" and M.classify(name) then
        out[#out + 1] = name
      end
    end
  end
  table.sort(out)
  return out
end

---@class Testing.Inventory.Repo
---@field name string
---@field root string
---@field sha? string The short HEAD of a checkout: the revision the paths belong to.
---@field kinds table<string, { files: integer, cases: integer }>
---@field dialects table<string, integer> Specs per dialect.
---@field engines table<string, integer> Sheets per engine.
---@field files Testing.Inventory.File[]

---Count the tests below each root.
---@param roots string[]
---@param opts? { io?: Testing.Inventory.Io, kinds?: table<string, boolean>, names?: table<string, string> }
---@return Testing.Inventory.Repo[]
function M.collect(roots, opts)
  opts = opts or {}
  local io_ = opts.io or M.io
  local repos = {}
  for _, root in ipairs(roots) do
    root = norm(root)
    local repo = {
      name = (opts.names and opts.names[root]) or vim.fs.basename(root),
      root = root,
      kinds = {},
      dialects = {},
      engines = {},
      files = {},
    }
    if vim.uv.fs_stat(root .. "/.git") then
      local sha = io_.git(root, { "rev-parse", "--short=12", "HEAD" })
      repo.sha = sha and vim.trim(sha) ~= "" and vim.trim(sha) or nil
    end
    for _, rel in ipairs(candidates(root, io_)) do
      local file = M.refine(rel, io_.read(testing_paths.below(root) .. rel))
      if file and (not opts.kinds or opts.kinds[file.kind]) then
        repo.files[#repo.files + 1] = file
        local k = repo.kinds[file.kind] or { files = 0, cases = 0 }
        k.files, k.cases = k.files + 1, k.cases + file.cases
        repo.kinds[file.kind] = k
        if file.dialect then
          repo.dialects[file.dialect] = (repo.dialects[file.dialect] or 0) + 1
        end
        if file.engine then
          repo.engines[file.engine] = (repo.engines[file.engine] or 0) + 1
        end
      end
    end
    repos[#repos + 1] = repo
  end
  return repos
end

---@param kind { files: integer, cases: integer }|nil
---@return string
local function cell(kind)
  if not kind then
    return "-"
  end
  return ("%d/%d"):format(kind.files, kind.cases)
end

---@param counts table<string, integer>
---@return string
local function spread(counts)
  local keys = vim.tbl_keys(counts)
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = ("%s %d"):format(k, counts[k])
  end
  return table.concat(parts, ", ")
end

---The table: a header, one row per repository with tests (`files/cases` per kind), the totals, and the dialects of
---the specs and the engines of the sheets over all repositories.
---@param repos Testing.Inventory.Repo[]
---@return string[]
function M.render(repos)
  local rows = { vim.list_extend({ "repo" }, M.KINDS) }
  local total = { kinds = {}, dialects = {}, engines = {} }
  local with = 0
  for _, r in ipairs(repos) do
    if #r.files > 0 then
      with = with + 1
      local row = { r.name }
      for _, k in ipairs(M.KINDS) do
        row[#row + 1] = cell(r.kinds[k])
        if r.kinds[k] then
          local t = total.kinds[k] or { files = 0, cases = 0 }
          t.files, t.cases = t.files + r.kinds[k].files, t.cases + r.kinds[k].cases
          total.kinds[k] = t
        end
      end
      rows[#rows + 1] = row
      for d, n in pairs(r.dialects) do
        total.dialects[d] = (total.dialects[d] or 0) + n
      end
      for e, n in pairs(r.engines) do
        total.engines[e] = (total.engines[e] or 0) + n
      end
    end
  end
  local trow = { "TOTAL" }
  for _, k in ipairs(M.KINDS) do
    trow[#trow + 1] = cell(total.kinds[k])
  end
  rows[#rows + 1] = trow
  local width = {}
  for _, row in ipairs(rows) do
    for i, c in ipairs(row) do
      width[i] = math.max(width[i] or 0, #c)
    end
  end
  local out = {
    ("INVENTORY | %d of %d repositories have tests | files/cases per kind"):format(with, #repos),
  }
  for _, row in ipairs(rows) do
    local parts = {}
    for i, c in ipairs(row) do
      parts[#parts + 1] = i == 1 and (c .. (" "):rep(width[i] - #c))
        or ((" "):rep(width[i] - #c) .. c)
    end
    out[#out + 1] = table.concat(parts, "  ")
  end
  if next(total.dialects) then
    out[#out + 1] = "spec dialects: " .. spread(total.dialects)
  end
  if next(total.engines) then
    out[#out + 1] = "sheet engines: " .. spread(total.engines)
  end
  return out
end

---@param argv string[]
---@return { roots?: string[], json?: string, kinds?: table<string, boolean>, help: boolean }|nil
---@return string|nil problem
function M.parse(argv)
  local args = { help = false }
  local known = {}
  for _, k in ipairs(M.KINDS) do
    known[k] = true
  end
  for _, a in ipairs(argv) do
    if a == "-h" or a == "--help" then
      args.help = true
    elseif a:match("^%-%-roots=.+") then
      args.roots = vim.split(a:match("^%-%-roots=(.+)$"), ",", { plain = true, trimempty = true })
    elseif a:match("^%-%-json=.+") then
      args.json = a:match("^%-%-json=(.+)$")
    elseif a:match("^%-%-kind=.+") then
      args.kinds = {}
      for _, k in
        ipairs(vim.split(a:match("^%-%-kind=(.+)$"), ",", { plain = true, trimempty = true }))
      do
        if not known[k] then
          return nil, ("unknown kind %s"):format(k)
        end
        args.kinds[k] = true
      end
    else
      return nil, ("unknown argument %s"):format(a)
    end
  end
  return args
end

---@class Testing.Inventory.Services
---@field out fun(s: string)
---@field err fun(s: string)
---@field getenv? fun(name: string): string|nil
---@field inventory_io? Testing.Inventory.Io

---@param argv string[]
---@param sv Testing.Inventory.Services
---@return integer exit_code
function M.main(argv, sv)
  local args, problem = M.parse(argv)
  if not args then
    sv.err("testing inventory: " .. tostring(problem))
    sv.err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    sv.out(M.USAGE)
    return M.EXIT_OK
  end
  local roots, notes, names = {}, {}, {}
  if args.roots then
    for _, d in ipairs(args.roots) do
      if vim.fn.isdirectory(d) == 1 then
        roots[#roots + 1] = testing_paths.project(d)
      else
        notes[#notes + 1] = ("%s is no directory: not looked at"):format(d)
      end
    end
  else
    local fleet
    fleet, notes = require("testing.callers").fleet(sv.getenv)
    for _, f in ipairs(fleet) do
      roots[#roots + 1] = f.dir
      if f.config then
        names[f.dir] = "nvim-config"
      end
    end
  end
  local repos = M.collect(roots, { io = sv.inventory_io, kinds = args.kinds, names = names })
  for _, line in ipairs(M.render(repos)) do
    sv.out(line)
  end
  for _, n in ipairs(notes) do
    sv.out("  note: " .. n)
  end
  if args.json then
    local doc = { kinds = M.KINDS, repos = {} }
    for _, r in ipairs(repos) do
      if #r.files > 0 then
        doc.repos[#doc.repos + 1] = {
          name = r.name,
          root = r.root,
          sha = r.sha or vim.NIL,
          kinds = r.kinds,
          dialects = next(r.dialects) and r.dialects or vim.empty_dict(),
          engines = next(r.engines) and r.engines or vim.empty_dict(),
          files = r.files,
        }
      end
    end
    -- atomic: the file that was there stays whole when the write fails (a full disk)
    local ok, werr = require("lib.nvim.fs.write.atomic")(args.json, vim.json.encode(doc))
    if not ok then
      sv.err(("testing inventory: cannot write %s: %s"):format(args.json, tostring(werr)))
      return M.EXIT_FAILED
    end
    sv.out(("  json: %s"):format(args.json))
  end
  return M.EXIT_OK
end

return M
