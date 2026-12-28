---@module 'testing.sheet.case_to_sheet'
---@brief `testing sheets lua <file.case.json>`: a test case of the editor as a hand-written sheet, `<id>.sheet.lua`.
---@description
--- One direction, once: the sheet has the fields and the steps of the case and belongs to the hand that edits it from
--- then on; the editor does not read it (docs/SHEETS.md, `A case as a sheet`). The targets of modules are resolved, as
--- a sheet has no modules.
---
--- What is written is read back as a sheet and compared with the case: a case the text would not say in full has no
--- sheet form, and nothing is written.

local to_lua = require("testing.sheet.case_to_lua")
local M = {}

M.USAGE = "usage: testing sheets lua <file.case.json> [--out <file>.sheet.lua]"

---A text of several lines as a long string, so that it reads as what it is; nil when it cannot be one.
---@param s string
---@return string|nil
local function long_string(s)
  -- a long string turns every line end into "\n", and a control character in it cannot be seen
  if not s:find("\n", 1, true) or s:find("[%z\1-\8\11-\31\127]") then
    return nil
  end
  local eq = ""
  while s:find("]" .. eq .. "]", 1, true) or s:sub(-1 - #eq) == "]" .. eq do
    eq = eq .. "="
  end
  return "[" .. eq .. "[\n" .. s .. "]" .. eq .. "]"
end

---A value of the case as a Lua expression, the keys of an object in the order of `order`, else sorted.
---@param v any
---@param order? string[]
---@return string
local function data(v, order)
  if type(v) == "string" then
    return long_string(v) or to_lua.quote(v)
  elseif type(v) ~= "table" then
    return require("testing.case").compact(v)
  elseif next(v) == nil then
    return "{}"
  end
  local parts = {}
  if vim.islist(v) then
    for _, item in ipairs(v) do
      parts[#parts + 1] = data(item)
    end
  else
    if not order then
      order = vim.tbl_keys(v)
      table.sort(order)
    end
    for _, k in ipairs(order) do
      local name = to_lua.is_name(k) and k or "[" .. to_lua.quote(k) .. "]"
      parts[#parts + 1] = name .. " = " .. data(v[k])
    end
  end
  return "{ " .. table.concat(parts, ", ") .. " }"
end

---Is there an empty JSON object in the value? A sheet is read as plain data and has only the empty list.
---@param v any
---@return boolean
local function has_empty_object(v)
  if type(v) ~= "table" then
    return false
  elseif next(v) == nil then
    return getmetatable(v) ~= nil
  end
  for _, item in pairs(v) do
    if has_empty_object(item) then
      return true
    end
  end
  return false
end

---The sheet of a case.
---@param s table The case as the table of a sheet, its modules resolved (`testing.case.to_sheet`).
---@param file string The name of the case file, for the header.
---@param valid table The same, as `testing.sheet.validate` returns it.
---@return string|nil text, string[] problems, string[] told `text` is nil when `problems` is not empty.
function M.render(s, file, valid)
  local case = require("testing.case")
  for i, step in ipairs(s.steps) do
    if step.call and has_empty_object(step.args) then
      return nil,
        {
          ("steps[%d].args: an empty JSON object (vim.empty_dict()) reaches the function as a list from a sheet"):format(
            i
          ),
        },
        {}
    end
  end
  local out = {
    ("-- Written once by `testing sheets lua` from %s; it is a sheet like any other now, edit it freely."):format(
      vim.trim((file:gsub("[%s%c]+", " ")))
    ),
    "return {",
  }
  local seen = {}
  local function field(k)
    if s[k] == nil or seen[k] then
      return
    end
    seen[k] = true
    local name = to_lua.is_name(k) and k or "[" .. to_lua.quote(k) .. "]"
    if k ~= "steps" or next(s.steps) == nil then
      out[#out + 1] = ("  %s = %s,"):format(name, data(s[k]))
      return
    end
    out[#out + 1] = "  steps = {"
    for _, step in ipairs(s.steps) do
      out[#out + 1] = "    " .. data(step, case.step_order(step)) .. ","
    end
    out[#out + 1] = "  },"
  end
  for _, k in ipairs(case.ORDER.case) do
    field(k)
  end
  local rest = vim.tbl_keys(s)
  table.sort(rest)
  for _, k in ipairs(rest) do
    field(k)
  end
  out[#out + 1] = "}"
  local text = table.concat(out, "\n") .. "\n"

  local back, err = require("testing.sheet").load_text(text, "sheet")
  if not back then
    return nil, { "the sheet does not load: " .. tostring(err) }, {}
  end
  for k in pairs(vim.tbl_extend("keep", {}, back, valid)) do
    -- where the file lies is no part of what it says
    if k ~= "path" and not vim.deep_equal(back[k], valid[k]) then
      return nil, { k .. ": a sheet cannot say it as the case does" }, {}
    end
  end
  return text, {}, {}
end

---`testing sheets lua`: the exit codes of `testing.sheet.case_to_lua.command`.
---@param argv string[] The arguments after `lua`.
---@param sv { out: fun(s: string), err: fun(s: string) }
---@return integer
function M.main(argv, sv)
  local code, written = to_lua.command(argv, sv, {
    usage = M.USAGE,
    out = "%.sheet%.lua$",
    out_error = "a sheet is a file *.sheet.lua, no other one is run",
    name = "sheet",
    render = M.render,
  })
  if written then
    sv.out(
      "testing sheets: both have the same id now: delete the case, or a run of all sheets runs both"
    )
  end
  return code
end

return M
