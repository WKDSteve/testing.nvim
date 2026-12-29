---@module 'testing.sheet.case_to_lua'
---@brief `testing sheets spec <file.case.json>`: the `call` steps of a test case as a spec in dialect a.
---@description
--- One direction, once: the spec makes the same calls with the same expectations and belongs to the project from then on
--- (docs/SHEETS.md, `A case as a spec`). `call` and `expect` steps have a spec form. Everything else is named, never
--- left out in silence: what the calls depend on (another step, `minit`, `files`, `fakes`, ...) refuses the case, what
--- they do not (`sizes`, `timeout`, `judge`, ...) is reported and stands as a comment in the spec.
---
--- A failed check stops a sheet and is recorded in a spec, which goes on: the verdict is the same.

local text_util = require("testing.report.util")
local testing_paths = require("testing.paths")
local M = {}

M.USAGE = "usage: testing sheets spec <file.case.json> [--out <file>_spec.lua]"

-- Fields of a case the calls do not depend on: reported, written as a comment.
local TOLD = {
  sizes = "a spec runs at one size, the editor's",
  limits = "a spec has the time limit of its case (timeouts.case_ms)",
  perf = "a mark for testing perf",
  task = "the link to a task stays with a sheet",
  feature = "the link to a feature stays with a sheet",
  judge = "a person decides",
  manual = "a person does it",
  notes = "a remark",
}
-- Fields that need no word: they are in the spec, or name the document.
local TAKEN = { id = true, title = true, engine = true, steps = true }
-- The fields of the two steps that have a spec form.
local STEP_FIELDS = {
  call = { call = true, args = true, returns = true, matcher = true, save = true, note = true },
  expect = { expect = true, note = true },
}
-- The names the generated code uses itself.
local OWN_NAMES = { H = true, got = true, fn = true, ran = true, err = true }

---A text on one line, for a comment.
---@param s any
---@return string
local function one_line(s)
  return vim.trim((tostring(s):gsub("[%s%c]+", " ")))
end

---A string as a Lua literal on one line.
---@param s string
---@return string
function M.quote(s)
  return '"'
    .. s:gsub('[%c"\\\127]', function(c)
      local short =
        { ["\n"] = "\\n", ["\t"] = "\\t", ["\r"] = "\\r", ['"'] = '\\"', ["\\"] = "\\\\" }
      return short[c] or ("\\%03d"):format(c:byte())
    end)
    .. '"'
end
local quote = M.quote

---A name that needs no brackets as a field.
---@param name string
---@return boolean
function M.is_name(name)
  return name:match("^[%a_][%w_]*$") ~= nil and loadstring("local " .. name) ~= nil
end
local is_name = M.is_name

---A value of a case as a Lua expression. An empty JSON object stays one (`vim.empty_dict()`).
---@param v any
---@return string
function M.literal(v)
  if type(v) == "string" then
    return quote(v)
  elseif type(v) ~= "table" then
    return v == nil and "nil" or require("testing.case").compact(v)
  elseif next(v) == nil then
    return getmetatable(v) ~= nil and "vim.empty_dict()" or "{}"
  end
  local parts = {}
  if vim.islist(v) then
    for _, item in ipairs(v) do
      parts[#parts + 1] = M.literal(item)
    end
  else
    local keys = vim.tbl_keys(v)
    table.sort(keys)
    for _, k in ipairs(keys) do
      parts[#parts + 1] = (is_name(k) and k or "[" .. quote(k) .. "]") .. " = " .. M.literal(v[k])
    end
  end
  return "{ " .. table.concat(parts, ", ") .. " }"
end

---The lines of a `call` step, inside its `do` block.
---@param step table
---@param msg string
---@return string[]
local function call_lines(step, msg)
  local fn = ("require(%s)"):format(quote(step.call.require))
  for part in step.call.fn:gmatch("[^.]+") do
    fn = fn .. (is_name(part) and "." .. part or "[" .. quote(part) .. "]")
  end
  local args = {}
  for _, a in ipairs(step.args or {}) do
    args[#args + 1] = M.literal(a)
  end
  local matcher = step.matcher or (step.returns ~= nil and "deep_eq" or nil)
  if matcher == "error" then
    table.insert(args, 1, "fn")
    local lines = {
      "local fn = " .. fn,
      ('H.eq(type(fn), "function", %s)'):format(quote(msg .. ": the function is there")),
      ("local ran, err = pcall(%s)"):format(table.concat(args, ", ")),
      ("H.ok(not ran, %s)"):format(quote(msg .. ": raises")),
    }
    if step.returns ~= nil then
      lines[#lines + 1] = ("H.ok(tostring(err):find(%s, 1, true), %s .. tostring(err))"):format(
        quote(step.returns),
        quote(msg .. ": the message, got ")
      )
    else
      lines[3] = lines[3]:gsub("^local ran, err", "local ran")
    end
    return lines
  end
  local lines = { ("local got = %s(%s)"):format(fn, table.concat(args, ", ")) }
  local want = M.literal(step.returns)
  if matcher == nil then
    -- it only must not raise: a raise ends the spec as an error before this line
    lines[2] = ("H.ok(true, %s)"):format(quote(msg .. ": does not raise"))
    if not step.save then
      lines[1] = lines[1]:gsub("^local got = ", "")
    end
  elseif matcher == "type" then
    lines[2] = ("H.eq(type(got), %s, %s)"):format(want, quote(msg))
  elseif type(step.returns) == "table" then
    lines[2] = ("H.ok(vim.deep_equal(got, %s), %s .. vim.inspect(got))"):format(
      want,
      quote(msg .. ": got ")
    )
  else
    lines[2] = ("H.eq(got, %s, %s)"):format(want, quote(msg))
  end
  if step.save then
    lines[#lines + 1] = step.save .. " = got"
  end
  return lines
end

---The spec of a case.
---@param s table The case as the table of a sheet, its modules resolved (`testing.case.to_sheet`), valid.
---@param file string The name of the case file, for the header.
---@return string|nil text, string[] problems, string[] told `text` is nil when `problems` is not empty.
function M.render(s, file)
  local problems, told = {}, {}
  if s.engine ~= "rpc" then
    problems[#problems + 1] = ("engine: a %s case drives a window, a spec calls functions"):format(
      s.engine
    )
  end
  local fields = vim.tbl_keys(s)
  table.sort(fields)
  for _, k in ipairs(fields) do
    if TOLD[k] then
      told[#told + 1] = ("%s: %s (%s)"):format(k, one_line(M.literal(s[k])), TOLD[k])
    elseif not TAKEN[k] then
      problems[#problems + 1] = k .. ": the calls may depend on it, a spec has no such field"
    end
  end
  local body, saved, calls = {}, {}, 0
  for i, step in ipairs(s.steps) do
    local at = ("steps[%d]"):format(i)
    local action = step.call and "call" or step.expect and "expect" or nil
    if not action then
      local step_line = require("testing.case").step_line(step)
      problems[#problems + 1] = ("%s: %s: only call and expect have a spec form"):format(
        at,
        #step_line > 100 and text_util.cap(step_line, 100) .. "..." or step_line
      )
    else
      local keys = vim.tbl_keys(step)
      table.sort(keys)
      for _, k in ipairs(keys) do
        if k == "timeout" then
          told[#told + 1] = ("%s.timeout: %s (%s)"):format(at, step.timeout, TOLD.limits)
        elseif not STEP_FIELDS[action][k] then
          problems[#problems + 1] = ("%s.%s: has no spec form"):format(at, k)
        end
      end
      local msg = ("step %d"):format(i) .. (step.note and ", " .. one_line(step.note) or "")
      body[#body + 1] = ""
      if action == "call" then
        calls = calls + 1
        if step.save then
          if OWN_NAMES[step.save] then
            problems[#problems + 1] = ("%s.save: the spec uses the name %s itself"):format(
              at,
              step.save
            )
          elseif rawget(_G, step.save) ~= nil then
            problems[#problems + 1] = ("%s.save: the global %s exists already"):format(
              at,
              step.save
            )
          elseif not vim.tbl_contains(saved, step.save) then
            saved[#saved + 1] = step.save
          end
        end
        body[#body + 1] = "  do"
        for _, line in
          ipairs(call_lines(step, msg .. ": " .. step.call.require .. "." .. step.call.fn))
        do
          body[#body + 1] = "    " .. line
        end
        body[#body + 1] = "  end"
      else
        if not loadstring("return (" .. step.expect .. ")") then
          problems[#problems + 1] = at .. ".expect: is no Lua expression"
        end
        body[#body + 1] = ("  H.ok((%s), %s)"):format(
          step.expect,
          quote(msg .. ": " .. one_line(step.expect))
        )
      end
    end
  end
  if calls == 0 then
    problems[#problems + 1] = "steps: no call step"
  end
  if #problems > 0 then
    return nil, problems, told
  end
  local out = {
    ("-- %s"):format(one_line(s.title)),
    ("-- Written once by `testing sheets spec` from %s; it is a spec like any other now, edit it freely."):format(
      one_line(file)
    ),
  }
  for i, line in ipairs(told) do
    out[#out + 1] = (i == 1 and "-- Not carried over: " or "--   ") .. line
  end
  out[#out + 1] = "return function(H)"
  if #saved > 0 then
    out[#out + 1] = "  local " .. table.concat(saved, ", ")
  else
    table.remove(body, 1)
  end
  vim.list_extend(out, body)
  out[#out + 1] = "end"
  local text = table.concat(out, "\n") .. "\n"
  local chunk, lerr = loadstring(text, "=spec")
  if not chunk then
    return nil, { "the spec does not load: " .. tostring(lerr) }, told
  end
  return text, {}, told
end

---What the commands that write a case as a Lua file have in common: read `<file.case.json> [--out <file>]`, check the
---case, print or write the text. Exit 0 printed or written, 2 bad usage, the case does not load, has no such form or
---the file exists, 3 the file could not be written.
---@param argv string[]
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param form { usage: string, out: string, out_error: string, name: string, render: fun(s: table, file: string, valid: table): string|nil, string[], string[] }
---@return integer code, string|nil written The file, when one was written.
function M.command(argv, sv, form)
  local path, out
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "--out" and argv[i + 1] and not out then
      out, i = argv[i + 1], i + 1
    elseif a:sub(1, 1) ~= "-" and not path then
      path = a
    else
      sv.err(
        "testing sheets: "
          .. (a == "--out" and not out and "--out needs a value" or "unexpected argument " .. a)
          .. "\n"
          .. form.usage
      )
      return 2
    end
    i = i + 1
  end
  if not path or path:sub(-#".case.json") ~= ".case.json" then
    sv.err("testing sheets: a file <id>.case.json is required\n" .. form.usage)
    return 2
  end
  if out and not out:match(form.out) then
    sv.err("testing sheets: --out: " .. form.out_error)
    return 2
  end
  path = testing_paths.root(path)
  -- checked as a sheet, then rendered from what the file says (a loaded sheet has the defaults filled in)
  local case = require("testing.case")
  local valid, lerr = case.load_sheet(path)
  local s, serr
  if valid then
    s, serr = case.to_sheet(assert(case.read(path)), vim.fs.dirname(path))
  end
  if not valid or not s then
    sv.err("testing sheets: " .. tostring(lerr or serr))
    return 2
  end
  local name = vim.fs.basename(path)
  local text, problems, told = form.render(s, name, valid)
  for _, line in ipairs(told) do
    sv.err(("testing sheets: %s: not carried over: %s"):format(name, line))
  end
  if not text then
    for _, line in ipairs(problems) do
      sv.err(("testing sheets: %s: %s"):format(name, line))
    end
    sv.err(("testing sheets: %s has no %s form, nothing written"):format(name, form.name))
    return 2
  end
  if not out then
    sv.out((text:gsub("\n$", "")))
    return 0
  end
  -- created exclusively: a file that exists (or appears meanwhile, or is a link) is never written over
  local fd, oerr, code = vim.uv.fs_open(out, "wx", 420)
  if not fd then
    if code == "EEXIST" then
      sv.err("testing sheets: " .. out .. " exists; a file is never overwritten")
      return 2
    end
    sv.err("testing sheets: cannot write " .. out .. ": " .. tostring(oerr))
    return 3
  end
  local n, werr = vim.uv.fs_write(fd, text)
  vim.uv.fs_close(fd)
  if n ~= #text then
    os.remove(out)
    sv.err("testing sheets: cannot write " .. out .. ": " .. tostring(werr))
    return 3
  end
  sv.out("testing sheets: wrote " .. out)
  return 0, out
end

---`testing sheets spec`: the exit codes of `M.command`.
---@param argv string[] The arguments after `spec`.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
function M.main(argv, sv)
  return (
    M.command(argv, sv, {
      usage = M.USAGE,
      out = "_spec%.lua$",
      out_error = "a spec is a file *_spec.lua, no other one is run",
      name = "spec",
      render = M.render,
    })
  )
end

return M
