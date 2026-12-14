---@module 'testing.bindings.nearest'
---@brief `:Testing nearest`: the case (or describe) under the cursor as a `--filter` of a run of its file.
---@description
--- The positions come from `testing.discover.positions` (tree-sitter where the Lua parser loads, the line
--- scanner otherwise), the same scan the hover uses. The nearest position is the innermost `it`/`describe`
--- that contains the cursor row; the regex backend knows no end of a call, so there it is the last
--- position that starts at or above the cursor.
---
--- A case id is `file::describe::...::name[#param]` (`testing.core.result.case_id`), and `--filter` keeps the
--- cases whose id contains the text. So a case becomes `::<describes>::<name>` and a describe
--- `::<describes>::<name>::`; the run gets the file as `--file` too. A substring can catch a sibling whose
--- name starts with the same text (`adds` also runs `adds two`): it runs more, never less.
---
--- A name that is not a string literal (`it("x " .. n)`) cannot be matched: the nearest describe with a
--- literal name above it is taken instead, and without one the whole file runs. A file without
--- describe/it calls (dialects A to D: one case per file) runs as a whole as well. Pure: no editor state.

local M = {}

---@class Testing.Nearest.Target
---@field filter? string The `--filter` text; nil runs the whole file.
---@field label string What runs, for the notification (`describe A > it b`, `the whole file`).
---@field line? integer 1-based line of the position that was taken.

---@param pos Testing.Position
---@param row integer
---@return boolean
local function contains(pos, row)
  return pos.line <= row and (pos.end_line == nil or pos.end_line >= row)
end

---The filter text of a position, or nil when a name on its path is dynamic.
---@param pos Testing.Position
---@return string|nil
function M.filter_of(pos)
  if pos.dynamic or not pos.name then
    return nil
  end
  for _, part in ipairs(pos.path) do
    if part == "<dynamic>" then
      return nil
    end
  end
  local parts = vim.list_extend(vim.list_slice(pos.path, 1, #pos.path), { pos.name })
  local text = "::" .. table.concat(parts, "::")
  if pos.kind == "describe" then
    text = text .. "::"
  end
  return text
end

---@param pos Testing.Position
---@return string
local function label_of(pos)
  local parts = vim.list_extend(vim.list_slice(pos.path, 1, #pos.path), { pos.name or "<dynamic>" })
  return ("%s %s"):format(pos.kind, table.concat(parts, " > "))
end

---The target of the cursor row in the text of a spec file.
---@param text string
---@param row integer 1-based cursor row.
---@param opts? { backend: "treesitter"|"regex" } Handed to `testing.discover.positions.scan`.
---@return Testing.Nearest.Target
function M.target(text, row, opts)
  local scan = require("testing.discover.positions").scan(text, opts)
  ---@type Testing.Position[]
  local around = {}
  for _, pos in ipairs(scan.positions) do
    if contains(pos, row) then
      around[#around + 1] = pos
    end
  end
  if scan.backend == "regex" and #around > 0 then
    -- no end lines: only the last position that starts above the cursor counts, plus its describes
    local last = around[#around]
    around = { last }
  end
  local pos = around[#around]
  if not pos then
    return { label = "the whole file" }
  end
  -- `pending` does not run: its describe is the useful target
  local filter = pos.kind ~= "pending" and M.filter_of(pos) or nil
  if filter then
    return { filter = filter, label = label_of(pos), line = pos.line }
  end
  local why = pos.group and "the group under the cursor is skipped (xdescribe)"
    or pos.kind == "pending" and "the case under the cursor is pending"
    or "the case under the cursor has no literal name"
  -- the closest describe whose path has literal names only
  for depth = #pos.path, 1, -1 do
    local outer = {
      kind = "describe",
      name = pos.path[depth],
      dynamic = pos.path[depth] == "<dynamic>",
      line = pos.line,
      path = vim.list_slice(pos.path, 1, depth - 1),
    }
    local outer_filter = M.filter_of(outer)
    if outer_filter then
      return { filter = outer_filter, label = ("%s (%s)"):format(label_of(outer), why) }
    end
  end
  return { label = ("the whole file (%s)"):format(why) }
end

return M
