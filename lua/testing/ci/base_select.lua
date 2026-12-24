---@module 'testing.ci.base_select'
---@brief The arguments that let `ci commit` run only the red Playwright tests of a step at the base.
---@description
--- A red browser step takes minutes, and at the base only its red tests are asked about (the base answers "known" or
--- "new" for the findings of the commit, nothing else). Playwright takes `<file>[:<line>]` arguments, so the base step
--- gets one per red test, plus `--shard=1/1`: a shard set by the configuration would split the selection again and
--- leave red tests out.
---
--- A line is only used when the spec file is byte for byte the same at the base and at the commit; else the whole file
--- runs, since the line of a test moves with the code above it. Whenever the red tests cannot be named for sure, the
--- step is not narrowed and runs whole at the base, as before. A narrowed step can only leave a finding of the commit
--- without a partner at the base (read as new), never make a test that did not run count as fixed.

local testing_paths = require("testing.paths")
local M = {}

---What every narrowed step gets after its tests.
M.SHARD_ALL = "--shard=1/1"

---The command names that start a package script.
local RUNNERS = { pnpm = true, npm = true, yarn = true }

---Options of a package runner that take the directory of the package as their value.
local DIR_OPTIONS = { ["--dir"] = true, ["-C"] = true, ["--prefix"] = true, ["--cwd"] = true }

---@param word string
---@return string name The command without directory and extension, lowercase.
local function command_name(word)
  local base = (word:gsub("\\", "/"):match("[^/]*$") or word):lower()
  return (base:gsub("%.cmd$", ""):gsub("%.exe$", ""):gsub("%.bat$", ""))
end

---@param path string
---@return string|nil
local function read(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local text = fh:read("*a")
  fh:close()
  return text
end

---How the command of a step takes Playwright arguments: `dir` is the folder of its package (relative to the root,
---"" for the root itself), `sep` the words to put before the arguments (`--` for npm).
---@param argv string[] The command of the step, as `.testing.lua` names it.
---@param tree string The base's snapshot (`package.json` is read there).
---@return { dir: string, sep: string[] }|nil how
---@return string|nil why Why it takes none.
function M.playwright_command(argv, tree)
  if type(argv) ~= "table" or type(argv[1]) ~= "string" then
    return nil, "the step has no command"
  end
  for i = 1, #argv - 1 do
    if command_name(argv[i]) == "playwright" and argv[i + 1] == "test" then
      return { dir = "", sep = {} }
    end
  end
  local runner = command_name(argv[1])
  if not RUNNERS[runner] then
    return nil, ("%s is not known to pass arguments on to Playwright"):format(runner)
  end
  local dir, script, separated = "", nil, false
  local i = 2
  while i <= #argv do
    local a = argv[i]
    if a == "--" then
      separated = true
    elseif script == nil then
      local key, value = a:match("^(%-%-[%w%-]+)=(.*)$")
      if DIR_OPTIONS[a] then
        dir, i = argv[i + 1] or "", i + 1
      elseif key and DIR_OPTIONS[key] then
        dir = value
      elseif a:sub(1, 1) == "-" then
        return nil, ("the option %s of %s is not known"):format(a, runner)
      elseif a ~= "run" then
        script = a
      end
    end
    i = i + 1
  end
  if not script then
    return nil, ("%s names no script"):format(runner)
  end
  dir = dir:gsub("\\", "/"):gsub("^%./", ""):gsub("/+$", "")
  if dir == "." then
    dir = ""
  end
  local manifest = tree .. "/" .. (dir == "" and "" or (dir .. "/")) .. "package.json"
  local ok, doc = pcall(vim.json.decode, read(manifest) or "")
  local line = ok and type(doc) == "table" and type(doc.scripts) == "table" and doc.scripts[script]
  if type(line) ~= "string" then
    return nil, ("the script %s is not in package.json at the base"):format(script)
  end
  -- the arguments go to the end of the script: only its last command may be Playwright
  local last = line:match("([^;&|]*)$") or ""
  if not last:find("playwright%s+test") or line:find("||", 1, true) then
    return nil, ("the script %s does not end in `playwright test`"):format(script)
  end
  return { dir = dir, sep = (runner == "npm" and not separated) and { "--" } or {} }
end

---Is this a finding of the Playwright summary (a test file with a line and a column)?
---@param item Testing.Ci.Baseline.Item
---@return boolean
function M.is_browser_item(item)
  if item.whole or not item.file or not item.line or not item.col then
    return false
  end
  local file = item.file:lower()
  return file:match("%.[cm]?[jt]sx?$") ~= nil
    and (file:find("%.spec%.") ~= nil or file:find("%.test%.") ~= nil)
end

---The files of `tree` the path `file` of a finding names (it is relative to Playwright's `testDir`, not to the root),
---those below `dir` when there are any there. Relative to the tree, sorted.
---@param tree string
---@param dir string
---@param file string
---@return string[]
local function files_named(tree, dir, file)
  local root = testing_paths.norm(tree)
  local found = {}
  -- listed, not globbed: the names are taken as they are
  local function enter(sub)
    local name = vim.fs.basename(sub)
    return name ~= "node_modules" and name:sub(1, 1) ~= "."
  end
  for rel in testing_paths.dir(root, { depth = 100, skip = enter, follow = true }) do
    if rel == file or vim.endswith(rel, "/" .. file) then
      found[#found + 1] = rel
    end
  end
  if dir ~= "" then
    local below = vim.tbl_filter(function(rel)
      return vim.startswith(rel, dir .. "/")
    end, found)
    if #below > 0 then
      found = below
    end
  end
  table.sort(found)
  return found
end

---The Playwright arguments of one step.
---@param items Testing.Ci.Baseline.Item[] The findings of the step at the commit.
---@param dir string The folder of the step's package.
---@param head_tree string
---@param base_tree string
---@return string[]|nil args
---@return string|nil why
local function arguments(items, dir, head_tree, base_tree)
  local seen, out = {}, {}
  for _, it in ipairs(items) do
    if not M.is_browser_item(it) then
      return nil, "a red finding of it names no test"
    end
    local file = it.file:gsub("\\", "/"):gsub("^%./", "")
    -- the argument is a regular expression for Playwright and may pass cmd.exe: plain names only
    if not file:match("^[%w%._%-/]+$") then
      return nil, ("the file name %s cannot be passed as an argument"):format(file)
    end
    local found = files_named(base_tree, dir, file)
    if #found == 0 then
      return nil, ("%s is not at the base"):format(file)
    end
    for _, rel in ipairs(found) do
      if not rel:match("^[%w%._%-/]+$") then
        return nil, ("the file name %s cannot be passed as an argument"):format(rel)
      end
      local arg = rel
      local here = read(base_tree .. "/" .. rel)
      if #found == 1 and here ~= nil and here == read(head_tree .. "/" .. rel) then
        arg = ("%s:%d"):format(rel, it.line)
      end
      if not seen[arg] then
        seen[arg] = true
        out[#out + 1] = arg
      end
    end
  end
  table.sort(out)
  return out
end

---The arguments of the red browser steps at the base, and why the others run whole.
---@param items Testing.Ci.Baseline.Item[] The findings of the red steps at the commit.
---@param head_doc table The `testing-ci/1` document of the commit's run.
---@param pipeline table|nil The pipeline of the commit (`testing.ci.schema`).
---@param head_tree string
---@param base_tree string
---@return table<string, string[]> args Per step: what its command gets appended.
---@return table<string, string[]> selected Per step: the tests named, for the report.
---@return { step: string, why: string }[] whole The browser steps that are not narrowed.
function M.plan(items, head_doc, pipeline, head_tree, base_tree)
  local args, selected, whole = {}, {}, {}
  local defs = type(pipeline) == "table" and type(pipeline.steps) == "table" and pipeline.steps
    or {}
  for _, s in ipairs(type(head_doc.steps) == "table" and head_doc.steps or {}) do
    local def = defs[s.name]
    local mine = vim.tbl_filter(function(it)
      return it.step == s.name
    end, items)
    if type(def) == "table" and not def.inprocess and #mine > 0 then
      local how, why = M.playwright_command(def.argv, base_tree)
      local browser = vim.iter(mine):any(M.is_browser_item)
      -- a step that is neither: not a browser step, nothing to say
      if browser or how then
        local tests
        if how then
          local listed = type(s.findings) == "table" and #s.findings or 0
          if (tonumber(s.findings_total) or listed) > listed then
            why = "its list of findings was cut"
          else
            tests, why = arguments(mine, how.dir, head_tree, base_tree)
          end
        end
        if how and tests and #tests > 0 then
          selected[s.name] = tests
          args[s.name] = vim.list_extend(vim.list_extend(vim.deepcopy(how.sep), tests), {
            M.SHARD_ALL,
          })
        else
          whole[#whole + 1] = { step = s.name, why = why or "it names no red test" }
        end
      end
    end
  end
  return args, selected, whole
end

return M
