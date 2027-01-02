---@module 'testing.case'
---@brief The test cases of the editor as files: `testing-case/1` (schemas/testing-case/1), read, written, run as sheets.
---@description
--- A case (`TESTS/cases/<id>.case.json`) is a sheet as data: the fields of a `.sheet.lua`, the steps of
--- `testing-sheet-steps/1`, written as JSON in one canonical form, so that an editor writes it back byte for byte and a
--- diff shows the one step that changed. A module (`<id>.module.json`) names the targets of one engine; a step takes
--- one with `{ "module": "<id>", "target": "<name>" }` in place of the target. A list (`<id>.list.json`) names cases to
--- run in order.
---
--- The canonical form (`M.encode`), docs/SHEETS.md "Test cases":
---  - UTF-8, LF, one LF at the end; an object of one field per line, indented by two blanks;
---  - the fields in the order of `M.ORDER` for their kind, then fields this version does not know, sorted by bytes;
---  - `steps`, `cases` and `targets` one item per line (indented by four), every other value on the line of its field;
---  - a step: its action first, the fields of the action in the order of the catalog, `note`, then the rest by bytes;
---  - a value on one line is compact JSON: no blank, the fields of an object sorted by bytes, `/` and non-ASCII as they
---    are, a whole number without a fraction.

local M = {}

M.SCHEMA = "testing-case/1"
-- A module whose targets may lie inside iframes (`{ frames, target }`). Cases and lists stay `testing-case/1`.
M.SCHEMA_FRAMES = "testing-case/2"
---The most bytes of a case, a module or a list (as of a sheet).
M.MAX_BYTES = 1024 * 1024

---The fields of each kind, in the order the canonical form writes them.
M.ORDER = {
  case = {
    "schema",
    "kind",
    "id",
    "title",
    "task",
    "feature",
    "engine",
    "app",
    "attach",
    "minit",
    "config",
    "sizes",
    "args",
    "prompts",
    "ui",
    "fakes",
    "extension",
    "chromium",
    "native_host",
    "media",
    "touch",
    "pick_dir",
    "device",
    "clipboard",
    "requires",
    "files",
    "setup",
    "live",
    "perf",
    "limits",
    "tmux",
    "steps",
    "judge",
    "manual",
    "notes",
  },
  module = { "schema", "kind", "id", "title", "engine", "targets" },
  list = { "schema", "kind", "id", "title", "cases" },
}

---The fields written one item per line.
local ITEM_LINES = { steps = true, cases = true, targets = true }

---The file name ending of each kind.
M.SUFFIX = { case = ".case.json", module = ".module.json", list = ".list.json" }

local EMPTY_DICT = getmetatable(vim.empty_dict())

---@param v any
---@return boolean
local function is_object(v)
  if type(v) ~= "table" then
    return false
  end
  if getmetatable(v) == EMPTY_DICT then
    return true
  end
  return next(v) ~= nil and not vim.islist(v)
end

-- The fields of each kind whose value is a JSON array (`schemas/testing-case/1`). `vim.json.decode` makes `{}` and
-- `[]` both an empty table; only `{}` carries the metatable of `vim.empty_dict()`, and an object is no value of these.
-- `fakes` is none of them: a list of names, or an object of names with what each stand-in answers.
local LIST_FIELDS = {
  case = { "sizes", "args", "media", "requires", "steps", "judge", "manual" },
  list = { "cases" },
}

---Keys of a table sorted by their bytes.
---@param t table
---@return string[]
local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = tostring(k)
  end
  table.sort(keys)
  return keys
end

local ESC = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

---@param s string
---@return string
local function quote(s)
  return '"'
    .. s:gsub('[%c"\\]', function(c)
      return ESC[c] or ("\\u%04x"):format(c:byte())
    end)
    .. '"'
end

---@param n number
---@return string
local function number(n)
  if n ~= n or n == math.huge or n == -math.huge then
    error("testing.case: a number must be finite", 0)
  end
  if n == math.floor(n) and math.abs(n) < 2 ^ 53 then
    return ("%d"):format(n)
  end
  for p = 1, 17 do
    local s = ("%." .. p .. "g"):format(n)
    if tonumber(s) == n then
      return s
    end
  end
  return ("%.17g"):format(n)
end

---A value as compact canonical JSON (no blank, fields sorted by bytes).
---@param v any
---@return string
function M.compact(v)
  local t = type(v)
  if v == nil or v == vim.NIL then
    return "null"
  elseif t == "boolean" then
    return tostring(v)
  elseif t == "number" then
    return number(v)
  elseif t == "string" then
    return quote(v)
  elseif t == "table" then
    if is_object(v) then
      local parts = {}
      for _, k in ipairs(sorted_keys(v)) do
        parts[#parts + 1] = quote(k) .. ":" .. M.compact(v[k])
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
    local parts = {}
    for _, item in ipairs(v) do
      parts[#parts + 1] = M.compact(item)
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  error("testing.case: cannot write a " .. t, 0)
end

---The order of the fields of a step: its action, the action's fields in the catalog's order, `note`, the rest by bytes.
---@param step table
---@return string[]
function M.step_order(step)
  local catalog = require("testing.sheet.catalog")
  local entry
  for _, s in ipairs(catalog.STEPS) do
    if step[s.action] ~= nil then
      entry = s
      break
    end
  end
  local out, seen = {}, {}
  local function add(k)
    if step[k] ~= nil and not seen[k] then
      seen[k] = true
      out[#out + 1] = k
    end
  end
  if entry then
    add(entry.action)
    for _, f in ipairs(entry.fields) do
      add(f.name)
    end
  end
  add("note")
  for _, k in ipairs(sorted_keys(step)) do
    add(k)
  end
  return out
end

---A step on one line.
---@param step table
---@return string
function M.step_line(step)
  if not is_object(step) then
    return M.compact(step)
  end
  local parts = {}
  for _, k in ipairs(M.step_order(step)) do
    parts[#parts + 1] = quote(k) .. ":" .. M.compact(step[k])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

---The value of a field written one item per line.
---@param field string
---@param v any
---@return string
local function item_lines(field, v)
  if type(v) ~= "table" or next(v) == nil then
    return M.compact(v)
  end
  local lines = {}
  if is_object(v) then
    for _, k in ipairs(sorted_keys(v)) do
      lines[#lines + 1] = "    " .. quote(k) .. ": " .. M.compact(v[k])
    end
    return "{\n" .. table.concat(lines, ",\n") .. "\n  }"
  end
  for _, item in ipairs(v) do
    lines[#lines + 1] = "    " .. (field == "steps" and M.step_line(item) or M.compact(item))
  end
  return "[\n" .. table.concat(lines, ",\n") .. "\n  ]"
end

---A case, a module or a list in the canonical form (the bytes of its file).
---@param doc table
---@return string
function M.encode(doc)
  local order = M.ORDER[doc.kind] or M.ORDER.case
  local keys, seen = {}, {}
  for _, k in ipairs(order) do
    if doc[k] ~= nil then
      keys[#keys + 1] = k
      seen[k] = true
    end
  end
  for _, k in ipairs(sorted_keys(doc)) do
    if not seen[k] then
      keys[#keys + 1] = k
    end
  end
  local lines = {}
  for _, k in ipairs(keys) do
    local v = doc[k]
    lines[#lines + 1] = "  "
      .. quote(k)
      .. ": "
      .. (ITEM_LINES[k] and item_lines(k, v) or M.compact(v))
  end
  return "{\n" .. table.concat(lines, ",\n") .. "\n}\n"
end

---Read a case, a module or a list from its text: JSON of this schema (a higher version is refused, not guessed).
---@param text string
---@param name string the file, for messages
---@return table|nil doc, string|nil err
function M.decode(text, name)
  if #text > M.MAX_BYTES then
    return nil, ("%s is larger than %d bytes"):format(name, M.MAX_BYTES)
  end
  local ok, doc = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if not ok then
    return nil, ("%s: not JSON (%s)"):format(name, tostring(doc))
  end
  if type(doc) ~= "table" or vim.islist(doc) and next(doc) ~= nil then
    return nil, name .. ": a case file is a JSON object"
  end
  if doc.schema ~= M.SCHEMA and not (doc.schema == M.SCHEMA_FRAMES and doc.kind == "module") then
    local version = type(doc.schema) == "string"
      and tonumber(doc.schema:match("^testing%-case/(%d+)$"))
    if version and version > (doc.kind == "module" and 2 or 1) then
      return nil,
        ("%s: written for %s, this testing reads %s (update testing.nvim)"):format(
          name,
          doc.schema,
          M.SCHEMA
        )
    end
    return nil, ("%s: schema must be %q"):format(name, M.SCHEMA)
  end
  if not M.ORDER[doc.kind] then
    return nil, name .. ': kind must be "case", "module" or "list"'
  end
  for _, field in ipairs(LIST_FIELDS[doc.kind] or {}) do
    if is_object(doc[field]) then
      return nil, ("%s: %s must be a list (a JSON array), not an object"):format(name, field)
    end
  end
  local sheet = require("testing.sheet")
  if type(doc.id) ~= "string" or not doc.id:match(sheet.ID_PATTERN) then
    return nil, name .. ": id: letters, digits, '_', '-', '.'"
  end
  local suffix = M.SUFFIX[doc.kind]
  if name:sub(-#suffix) ~= suffix and name:match("%.json$") then
    return nil, ("%s: a %s is a file *%s"):format(name, doc.kind, suffix)
  end
  -- a list and a step find a case or a module by its id: the file is named after it
  local base = vim.fs.basename(name)
  if base:sub(-#suffix) == suffix and base:sub(1, -#suffix - 1) ~= doc.id then
    return nil,
      ("%s: id is %q, the file is named %q"):format(name, doc.id, base:sub(1, -#suffix - 1))
  end
  return doc, nil
end

---Read a file of this schema.
---@param path string
---@return table|nil doc, string|nil err
function M.read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil, "cannot read " .. path
  end
  local text = f:read(M.MAX_BYTES + 1) or ""
  f:close()
  return M.decode(text, path)
end

---Whether a value names a target of a module: `{ module = <id>, target = <name> }`, nothing else.
---@param v any
---@return boolean
function M.is_use(v)
  if type(v) ~= "table" or type(v.module) ~= "string" or type(v.target) ~= "string" then
    return false
  end
  for k in pairs(v) do
    if k ~= "module" and k ~= "target" then
      return false
    end
  end
  return true
end

-- What is wrong with the targets inside iframes of a module, if anything.
---@param doc table
---@return string|nil problem
local function frames_problem(doc)
  for name, t in pairs(doc.targets) do
    if type(t) == "table" and t.frames ~= nil then
      local at = "targets." .. tostring(name)
      if doc.schema ~= M.SCHEMA_FRAMES then
        return ("%s: a target with frames needs schema %s"):format(at, M.SCHEMA_FRAMES)
      end
      if doc.engine ~= "browser" and doc.engine ~= "webview" then
        return at .. ": frames are for a browser or webview module"
      end
      for k in pairs(t) do
        if k ~= "frames" and k ~= "target" then
          return ("%s: unknown field %s (frames and target)"):format(at, tostring(k))
        end
      end
      local frames = t.frames
      local selectors = type(frames) == "table" and vim.islist(frames) and #frames > 0
      for _, selector in ipairs(selectors and frames or {}) do
        selectors = selectors and type(selector) == "string" and selector ~= ""
      end
      if not selectors then
        return at .. ".frames: a list of CSS selectors of iframes, the outermost first"
      end
      if t.target == nil or (type(t.target) == "table" and t.target.frames ~= nil) then
        return at .. ".target: the target inside the innermost frame"
      end
    end
  end
  return nil
end

---A module next to a case, read once per load.
---@param dir string
---@param id string
---@param engine string
---@param cache table<string, table|string>
---@return table|nil module, string|nil err
local function module_of(dir, id, engine, cache)
  if cache[id] == nil then
    if not id:match(require("testing.sheet").ID_PATTERN) then
      cache[id] = ("module %q: letters, digits, '_', '-', '.'"):format(id)
    else
      local path = dir .. "/" .. id .. M.SUFFIX.module
      local doc, err = M.read(path)
      if not doc then
        cache[id] = err
      elseif doc.kind ~= "module" then
        cache[id] = path .. ': kind must be "module"'
      elseif doc.id ~= id then
        cache[id] = ("%s: id is %q, the file says %q"):format(path, tostring(doc.id), id)
      elseif
        type(doc.targets) ~= "table" or vim.islist(doc.targets) and next(doc.targets) ~= nil
      then
        cache[id] = path .. ": targets must be an object"
      else
        local bad = frames_problem(doc)
        cache[id] = bad and (path .. ": " .. bad) or doc
      end
    end
  end
  local m = cache[id]
  if type(m) == "string" then
    return nil, m
  end
  if m.engine ~= engine then
    return nil, ("module %s is for %s, the case for %s"):format(id, tostring(m.engine), engine)
  end
  return m, nil
end

---Replace every target of a module in a value by the target itself.
---@param v any
---@param at string
---@param ctx { dir: string, engine: string, cache: table, frames?: string[] }
---@return any value, string|nil err
local function resolve(v, at, ctx)
  if M.is_use(v) then
    local m, err = module_of(ctx.dir, v.module, ctx.engine, ctx.cache)
    if not m then
      return nil, ("%s: %s"):format(at, err)
    end
    local target = m.targets[v.target]
    if target == nil then
      return nil, ("%s: module %s has no target %s"):format(at, v.module, v.target)
    end
    if type(target) == "table" and target.frames ~= nil then
      -- an element inside iframes: the step carries the way there
      if ctx.frames and not vim.deep_equal(ctx.frames, target.frames) then
        return nil, ("%s: one step, two different ways into iframes"):format(at)
      end
      ctx.frames = vim.deepcopy(target.frames)
      target = target.target
    end
    return vim.deepcopy(target), nil
  end
  if type(v) ~= "table" then
    return v, nil
  end
  local out = setmetatable({}, getmetatable(v))
  for k, item in pairs(v) do
    local r, err =
      resolve(item, type(k) == "number" and ("%s[%d]"):format(at, k) or (at .. "." .. k), ctx)
    if err then
      return nil, err
    end
    out[k] = r
  end
  return out, nil
end

---A case as the table of a sheet: its modules resolved, `schema` and `kind` left out. The steps keep their numbers,
---so an error of the sheet names the step of the file.
---@param doc table a decoded case
---@param dir string the folder of the case (its modules are there)
---@return table|nil sheet, string|nil err
function M.to_sheet(doc, dir)
  if doc.kind ~= "case" then
    return nil, ('kind is "%s", a sheet is run from a case'):format(tostring(doc.kind))
  end
  local ctx = { dir = dir, engine = doc.engine or "rpc", cache = {} }
  local s = {}
  for k, v in pairs(doc) do
    if k ~= "schema" and k ~= "kind" then
      s[k] = v
    end
  end
  if type(doc.steps) == "table" then
    local steps = {}
    for i, step in ipairs(doc.steps) do
      local at = ("steps[%d]"):format(i)
      local r, err
      ctx.frames = nil
      if type(step) == "table" and step.call ~= nil then
        -- only the function of a call names a module: its arguments and what it returns are data, whatever their shape
        r = vim.deepcopy(step)
        r.call, err = resolve(step.call, at .. ".call", ctx)
      else
        r, err = resolve(step, at, ctx)
      end
      if err then
        return nil, err
      end
      if ctx.frames then
        if r.frames ~= nil and not vim.deep_equal(r.frames, ctx.frames) then
          return nil, ("%s: the step names other frames than the target of its module"):format(at)
        end
        r.frames = ctx.frames
      end
      steps[i] = r
    end
    s.steps = steps
  end
  return s, nil
end

---Read a case file and validate it as a sheet.
---@param path string
---@return Testing.Sheet|nil sheet, string|nil err
function M.load_sheet(path)
  local doc, err = M.read(path)
  if not doc then
    return nil, err
  end
  local raw, rerr = M.to_sheet(doc, vim.fs.dirname(path))
  if not raw then
    return nil, ("%s: %s"):format(path, rerr)
  end
  local s, verr = require("testing.sheet").validate(raw)
  if not s then
    return nil, ("%s: %s"):format(path, verr)
  end
  s.path = path
  return s, nil
end

---The cases of a list, in its order: the files `<id>.case.json` next to it.
---@param path string
---@return string[]|nil paths, string|nil err
function M.list_cases(path)
  local doc, err = M.read(path)
  if not doc then
    return nil, err
  end
  if doc.kind ~= "list" then
    return nil, path .. ': kind must be "list"'
  end
  if type(doc.cases) ~= "table" or #doc.cases == 0 then
    return nil, path .. ": cases: a list of case ids"
  end
  local dir, out = vim.fs.dirname(path), {}
  for i, id in ipairs(doc.cases) do
    if type(id) ~= "string" or not id:match(require("testing.sheet").ID_PATTERN) then
      return nil, ("%s: cases[%d]: an id"):format(path, i)
    end
    local case = dir .. "/" .. id .. M.SUFFIX.case
    if not vim.uv.fs_stat(case) then
      return nil, ("%s: cases[%d]: no %s"):format(path, i, case)
    end
    out[#out + 1] = case
  end
  return out, nil
end

return M
