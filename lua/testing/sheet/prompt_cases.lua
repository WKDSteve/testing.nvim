---@module 'testing.sheet.prompt_cases'
-- @cache-env NVIM_MACHINE_ROLE
---@brief Hand a code target over to an AI: a prompt for test cases of a function, and the way back through the check
--- of a case.
---@description
--- Like `testing sheets prompt draft` (`testing.sheet.prompt`), for one function of a repository instead of a task. No
--- model is called here: the command writes a Markdown document a person (or a program) hands to one, and takes the
--- answer back only through the check of `testing.case`.
---
--- * `testing sheets prompt cases --target <id> [--root <dir>] [--out <file>]`: the target (`testing call targets`), its
---   source, the cases and specs that touch it already and the format of the step `call`; the answer asked for is one
---   ```json block with cases. Only a public function: a method, a class or a local function cannot be called by a case.
--- * `testing sheets accept --cases --from <file> [--root <dir>]`: the cases of the answer become
---   `TESTS/cases/<id>.case.json`, all or none: every one must pass the check of a case, and no file of that name may
---   exist. A case is a draft a person reads before it is committed: its steps run code.
---
--- A root whose path names `tricentis` is refused, and `prompt cases` is refused on the workstation: the source of the
--- function goes to the model.

local text_util = require("testing.report.util")
local testing_paths = require("testing.paths")
local M = {}

M.USAGE = table.concat({
  "       testing sheets prompt cases --target <id> [--root <dir>] [--out <file>]",
  "       testing sheets accept --cases --from <file> [--root <dir>]",
}, "\n")

M.MAX_SOURCE = 32768
---Most existing cases quoted in the document, and the most bytes of one.
M.MAX_CASES = 10
M.MAX_CASE_BYTES = 8192
---Most bytes of an answer that are read.
M.MAX_ANSWER = 1024 * 1024
M.CASES_DIR = "TESTS/cases"

---@class Testing.SheetPromptCases.Deps
---@field document? fun(root: string): table|nil, string|nil Replaces `testing.targets.document` (specs).
---@field getenv? fun(name: string): string|nil

local FORMAT = [[
A case is one JSON object:

```json
{
  "schema": "testing-case/1",
  "kind": "case",
  "id": "math-add",
  "title": "add returns the sum",
  "engine": "rpc",
  "steps": [
    { "call": { "require": "demo.math", "fn": "add" }, "args": [1, 2], "returns": 3 }
  ]
}
```

`id`: letters, digits, `_`, `-`, `.`; it names the file, so it must be new. A step `call`:

* `call`: `{ "require": "<module>", "fn": "<name below what require returns, dots allowed>" }`.
* `args`: the arguments as a JSON list of plain values (no `null` inside the list). Left out: no argument.
* `returns`: the expected first result, compared by `matcher`.
* `matcher`: `deep_eq` (default, tables by value), `eq` (`==`, not for tables), `error` (the call raises; `returns`
  is a plain substring of the message), `type` (`returns` is a Lua type name such as `table` or `nil`).
* `save`: a Lua identifier: the result is kept in that global of the child editor, for a later step (not with
  `error`).

Each case stands on its own: no state from another case. Test behaviour the source shows, the edge cases first; do
not invent functions or options.]]

---@param sv { out: fun(s: string), err: fun(s: string) }
---@param text string
---@return integer
local function usage(sv, text)
  sv.err("testing sheets: " .. text .. "\n" .. M.USAGE)
  return 2
end

---@param argv string[]
---@param keys table<string, string>
---@return table|nil o, string|nil err
local function parse(argv, keys)
  local takes = {}
  for name in pairs(keys) do
    takes[name] = "once"
  end
  local dropped = require("testing.optspec").dropped(argv, takes)
  if dropped then
    return nil, dropped
  end
  local o, i = {}, 1
  while i <= #argv do
    local key = keys[argv[i]]
    if not key then
      return nil, "unknown argument " .. tostring(argv[i])
    end
    if not argv[i + 1] then
      return nil, argv[i] .. " needs a value"
    end
    o[key] = argv[i + 1]
    i = i + 2
  end
  return o
end

---@param dir string|nil
---@return string
local function root_of(dir)
  return (testing_paths.root(dir or vim.fn.getcwd()):gsub("([^:/])/+$", "%1"))
end

---A fence that the text inside cannot close.
---@param text string
---@param lang string
---@return string
local function fenced(text, lang)
  local longest = 2
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  local f = ("`"):rep(longest + 1)
  return f .. lang .. "\n" .. text:gsub("\n$", "") .. "\n" .. f
end

---@param s string
---@param max integer
---@return string
local function cap(s, max)
  if #s <= max then
    return s
  end
  return text_util.cap(s, max) .. ("\n... (cut at %d bytes)"):format(max)
end

---The name a case calls: what follows the table the module returns (`M.sub.add` is `sub.add`).
---@param name string
---@return string
function M.fn_of(name)
  return (name:gsub("^[%w_]+%.", ""))
end

---Why a case cannot call this target, or nil.
---@param target table
---@return string|nil why
function M.not_callable(target)
  if target.kind == "class" then
    return "a class is no function; name one of its functions"
  end
  if target.kind == "method" then
    return "a method needs its object, which the step call cannot pass"
  end
  if not target.public then
    return "it is internal: require of the module does not give it"
  end
  return nil
end

---The function with the annotation block above it.
---@param root string
---@param target table
---@return string
local function source_of(root, target)
  local lines = vim.fn.readfile(root .. "/" .. target.file)
  local first = target.line
  while first > 1 and lines[first - 1]:match("^%s*%-%-") do
    first = first - 1
  end
  return table.concat(vim.list_slice(lines, first, target.line_end), "\n")
end

---The case files of the root that call the function.
---@param root string
---@param module string
---@param fn string
---@return { file: string, text: string }[]
local function cases_of(root, module, fn)
  local case = require("testing.case")
  local dir = root .. "/" .. M.CASES_DIR
  local paths = {}
  for name in testing_paths.dir(dir) do
    if name:sub(1, 1) ~= "." and vim.endswith(name, case.SUFFIX.case) then
      paths[#paths + 1] = dir .. "/" .. name
    end
  end
  table.sort(paths)
  local out = {}
  for _, path in ipairs(paths) do
    local doc = case.read(path)
    local sheet = doc and case.to_sheet(doc, dir)
    local hit = false
    for _, step in ipairs(sheet and type(sheet.steps) == "table" and sheet.steps or {}) do
      local call = type(step) == "table" and step.call
      hit = hit or type(call) == "table" and call.require == module and call.fn == fn
    end
    if hit then
      local f = io.open(path, "rb")
      if f then
        out[#out + 1] = {
          file = M.CASES_DIR .. "/" .. vim.fs.basename(path),
          text = f:read(M.MAX_CASE_BYTES + 1) or "",
        }
        f:close()
      end
    end
  end
  return out
end

---`testing sheets prompt cases`: 0 written, 2 bad usage, refused or no such target, 3 the targets could not be read.
---@param argv string[] The arguments after `prompt cases`.
---@param sv { out: fun(s: string), err: fun(s: string), state_dir?: string }
---@param deps? Testing.SheetPromptCases.Deps
---@return integer
function M.prompt(argv, sv, deps)
  deps = deps or {}
  local o, perr = parse(argv, { ["--target"] = "target", ["--root"] = "root", ["--out"] = "out" })
  if not o then
    return usage(sv, perr --[[@as string]])
  end
  if not o.target then
    return usage(sv, "--target <id> is required (testing call targets lists the ids)")
  end
  local workstation, wprob = require("testing.machine").is_workstation(deps.getenv)
  if workstation ~= false then
    sv.err(
      "testing sheets: refused: "
        .. (wprob or "on the workstation no source is handed to an AI (NVIM_MACHINE_ROLE)")
    )
    return 2
  end
  local root = root_of(o.root)
  local refusal = require("testing.sheet.prompt").confidential(nil, { root })
  if refusal then
    sv.err("testing sheets: refused: " .. refusal)
    return 2
  end
  local document = deps.document
    or function(r)
      return require("testing.targets").document(r, { state_dir = sv.state_dir })
    end
  local okd, doc, derr = pcall(document, root)
  if not okd or not doc then
    sv.err("testing sheets: " .. tostring(okd and derr or doc))
    return 3
  end
  local target
  for _, t in ipairs(doc.targets) do
    if t.id == o.target then
      target = t
      break
    end
  end
  if not target then
    sv.err(("testing sheets: no target %s (testing call targets lists the ids)"):format(o.target))
    return 2
  end
  local why = M.not_callable(target)
  if why then
    sv.err(("testing sheets: %s cannot be tested by a case: %s"):format(o.target, why))
    return 2
  end
  local fn = M.fn_of(target.name)
  local params = {}
  for _, p in ipairs(target.params or {}) do
    params[#params + 1] = p.name
      .. (p.optional and "?" or "")
      .. (p.type and (": " .. p.type) or "")
  end
  local out = {
    "# Draft test cases for " .. target.id,
    "",
    "You write test cases for testing.nvim: data that a machine runs in a child Neovim. Every case calls the function",
    "below and says what it must return.",
    "",
    "## The target",
    "",
    ('`%s` in `%s`, line %d. A case calls it as `{ "require": "%s", "fn": "%s" }`.'):format(
      target.name,
      target.file,
      target.line,
      target.module,
      fn
    ),
    "Parameters: " .. (#params > 0 and table.concat(params, ", ") or "none") .. ".",
    "",
    "## The source",
    "",
    fenced(cap(source_of(root, target), M.MAX_SOURCE), "lua"),
    "",
    "## What tests it already",
    "",
  }
  local cases = cases_of(root, target.module, fn)
  local specs = target.specs or {}
  if #cases == 0 and #specs == 0 then
    out[#out + 1] = "No case and no spec calls it."
  end
  for i, c in ipairs(cases) do
    if i > M.MAX_CASES then
      out[#out + 1] = ("... %d more case(s)"):format(#cases - M.MAX_CASES)
      break
    end
    out[#out + 1] = "Case `" .. c.file .. "` (do not repeat it, do not reuse its id):"
    out[#out + 1] = ""
    out[#out + 1] = fenced(cap(c.text, M.MAX_CASE_BYTES), "json")
    out[#out + 1] = ""
  end
  for _, s in ipairs(specs) do
    out[#out + 1] = ("* spec `%s`%s"):format(
      s.file,
      s.last and (" (last run: " .. s.last.status .. ")") or ""
    )
  end
  vim.list_extend(out, {
    "",
    "## The format",
    "",
    FORMAT,
    "",
    "## Answer with",
    "",
    "Exactly one ```json block that holds a list of cases (one object per case), then at most five lines on what a",
    "person should check by hand.",
  })
  local text = table.concat(out, "\n") .. "\n"
  if o.out then
    local ok, err = require("lib.nvim.fs.write.atomic")(o.out, text, { mkdirp = true })
    if not ok then
      sv.err("testing sheets: cannot write " .. o.out .. ": " .. tostring(err))
      return 3
    end
    sv.err("testing sheets: wrote " .. o.out)
    return 0
  end
  sv.out(text)
  return 0
end

---The cases of an answer: its last ```json block, or the whole text; a list, one case, or `{ "cases": [...] }`.
---@param text string
---@return table[]|nil cases, string|nil err
function M.cases_in(text)
  text = "\n" .. text:gsub("\r\n?", "\n") .. "\n"
  local last
  for _, body in text:gmatch("\n(```+)[Jj][Ss][Oo][Nn][ \t]*\n(.-)\n%1[ \t]*\n") do
    last = body
  end
  local ok, doc = pcall(vim.json.decode, last or text)
  if not ok or type(doc) ~= "table" then
    return nil, "the answer holds no ```json block with cases (not JSON)"
  end
  if doc.schema ~= nil then
    doc = { doc }
  elseif type(doc.cases) == "table" then
    doc = doc.cases
  end
  if not vim.islist(doc) or #doc == 0 then
    return nil, "the answer holds no list of cases"
  end
  return doc
end

---One case of an answer, checked as a case file is: its canonical text and what it does.
---@param raw any
---@param dir string
---@return { id: string, text: string, actions: string[], calls: string[] }|nil, string|nil err
local function checked(raw, dir)
  local case = require("testing.case")
  local sheet = require("testing.sheet")
  if type(raw) ~= "table" or type(raw.id) ~= "string" or not raw.id:match(sheet.ID_PATTERN) then
    return nil, "every case needs an id of letters, digits, '_', '-', '.'"
  end
  if raw.kind ~= "case" then
    return nil, raw.id .. ': kind must be "case"'
  end
  local notes = raw.notes
  if notes == nil or notes == vim.NIL then
    raw.notes = "DRAFT from an AI: read the steps before committing."
  elseif type(notes) == "string" and not notes:match("^DRAFT") then
    raw.notes = "DRAFT from an AI: " .. notes
  end
  local oke, text = pcall(case.encode, raw)
  if not oke then
    return nil, raw.id .. ": " .. tostring(text)
  end
  local name = dir .. "/" .. raw.id .. case.SUFFIX.case
  local doc, derr = case.decode(text, name)
  if not doc then
    return nil, derr
  end
  local table_, serr = case.to_sheet(doc, dir)
  if not table_ then
    return nil, raw.id .. ": " .. tostring(serr)
  end
  local s, verr = sheet.validate(table_)
  if not s then
    return nil, raw.id .. ": " .. tostring(verr)
  end
  local actions, calls, seen = {}, {}, {}
  local catalog = require("testing.sheet.catalog")
  for _, step in ipairs(table_.steps) do
    for _, def in ipairs(catalog.STEPS) do
      if step[def.action] ~= nil then
        if not seen[def.action] then
          seen[def.action] = true
          actions[#actions + 1] = def.action
        end
        break
      end
    end
    local call = step.call
    if type(call) == "table" then
      calls[#calls + 1] = tostring(call.require) .. "." .. tostring(call.fn)
    end
  end
  return { id = raw.id, text = text, actions = actions, calls = calls }
end

---`testing sheets accept --cases`: 0 written, 2 bad usage, refused, a case that does not pass the check or a file that
---exists, 3 a file could not be written. All or none.
---@param argv string[] The arguments after `accept`, `--cases` left out.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
function M.accept(argv, sv)
  local o, perr = parse(argv, { ["--from"] = "from", ["--root"] = "root" })
  if not o then
    return usage(sv, perr --[[@as string]])
  end
  if not o.from then
    return usage(sv, "--from <file> is required")
  end
  local root = root_of(o.root)
  local refusal = require("testing.sheet.prompt").confidential(nil, { root })
  if refusal then
    sv.err("testing sheets: refused: " .. refusal)
    return 2
  end
  if vim.fn.isdirectory(root) ~= 1 then
    sv.err("testing sheets: " .. root .. " is not a directory")
    return 2
  end
  local f = io.open(o.from, "rb")
  if not f then
    sv.err("testing sheets: cannot read " .. o.from)
    return 2
  end
  local answer = f:read(M.MAX_ANSWER) or ""
  f:close()
  local raws, aerr = M.cases_in(answer)
  if not raws then
    sv.err("testing sheets: " .. tostring(aerr))
    return 2
  end
  local dir = root .. "/" .. M.CASES_DIR
  local suffix = require("testing.case").SUFFIX.case
  local cases, ids = {}, {}
  for _, raw in ipairs(raws) do
    local c, why = checked(raw, dir)
    if not c then
      sv.err("testing sheets: nothing written, a case does not pass the check: " .. tostring(why))
      return 2
    end
    local key = c.id:lower()
    if ids[key] then
      sv.err("testing sheets: nothing written, two cases are called " .. c.id)
      return 2
    end
    ids[key] = true
    if vim.uv.fs_lstat(dir .. "/" .. c.id .. suffix) then
      sv.err(
        ("testing sheets: nothing written, %s/%s%s exists; a case is never overwritten"):format(
          M.CASES_DIR,
          c.id,
          suffix
        )
      )
      return 2
    end
    cases[#cases + 1] = c
  end
  vim.fn.mkdir(dir, "p")
  local written = {}
  local function undo()
    for _, path in ipairs(written) do
      os.remove(path)
    end
  end
  for _, c in ipairs(cases) do
    local path = dir .. "/" .. c.id .. suffix
    -- exclusively: a file that appeared since the check is left alone
    local fd, oerr = vim.uv.fs_open(path, "wx", 420)
    if not fd then
      undo()
      sv.err("testing sheets: cannot write " .. path .. ": " .. tostring(oerr))
      return 3
    end
    written[#written + 1] = path
    local n = vim.uv.fs_write(fd, c.text)
    vim.uv.fs_close(fd)
    if n ~= #c.text then
      undo()
      sv.err("testing sheets: cannot write " .. path)
      return 3
    end
  end
  for _, c in ipairs(cases) do
    sv.out(
      ("testing sheets: wrote %s/%s%s (draft; steps: %s%s)"):format(
        M.CASES_DIR,
        c.id,
        suffix,
        table.concat(c.actions, ", "),
        #c.calls > 0 and ("; calls " .. table.concat(c.calls, ", ")) or ""
      )
    )
  end
  return 0
end

return M
