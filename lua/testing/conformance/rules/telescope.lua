---@module 'testing.conformance.rules.telescope'
---@brief Static rule: a Telescope action reads the selection of its own picker, not the last one of the editor.
---@description
--- `require("telescope.actions.state").get_selected_entry()` is one value for all pickers. Until the list of a new
--- picker is there it still names the entry of the picker before: a key pressed that early opens, inserts or deletes
--- something this picker never showed. What belongs to the picker is
---
---   * `action_state.get_current_picker(prompt_bufnr):get_selection()` -- nil until there is a selection; read it before
---     `actions.close`;
---   * `get_multi_selection()` of the same picker for several.
---
--- `-- telescope-selection: <reason>` on the line of the call, or in the comment right above it, keeps a call that
--- means the shared value (say what Telescope's own default action opens).
---
--- Only files that load Telescope are read. A name counts by what it was last assigned: the module
--- `telescope.actions.state`, or what a loader of the plugin returned for a name `action_state`; one the file never
--- assigns (a parameter, a field) counts when it is called `...state`. It is a scan of the text without comments and
--- strings, no parser.
---
--- A warning in every repository (K15).

local lua_text = require("testing.discover.lua_text")
local util = require("testing.conformance.util")

local M = {}

---Most items the rule returns before it summarizes the rest (as in `testing.conformance.rules.hygiene`).
local MAX_ITEMS = 20

local MARK = "%-%-+%s*telescope%-selection:%s*(.-)%s*$"

local MODULE = "telescope.actions.state"
---Stands for the string `MODULE` in the scanned text: as long as it, and a name nobody uses.
local TOKEN = "telescope_actions_state"

---@class Testing.Conformance.Telescope.Hit
---@field line integer
---@field kind "use"|"unreasoned" The shared selection is used, or exempt without a reason.

---The text without comments and strings, `MODULE` as `TOKEN`; nil when it does not load Telescope.
---@param text string
---@return string|nil
local function scannable(text)
  local code = lua_text.code_only(text)
  local loads, parts, from = false, {}, 1
  for _, str in ipairs(lua_text.strings(text)) do
    if str.content == MODULE then
      loads = true
      local s = text:find(MODULE, str.s, true)
      parts[#parts + 1] = code:sub(from, s - 1) .. TOKEN
      from = s + #MODULE
    elseif str.content:match("^telescope%f[%.%z]") then
      loads = loads
        or code:sub(math.max(1, str.s - 40), str.s - 1):match("require%s*[%(,]?%s*$") ~= nil
    end
  end
  return loads and table.concat(parts) .. code:sub(from) or nil
end

---What the name `name` was last assigned before `at`; nil when the text assigns it nowhere before.
---@param code string
---@param name string
---@param at integer
---@return string|nil
local function assigned(code, name, at)
  local value
  local before = code:sub(1, at - 1)
  for from, behind in before:gmatch("()%f[%w_]" .. name .. "%f[^%w_]()") do
    local rest, stop = before:match("^([%s%w_,]-)=()", behind)
    local member = code:sub(1, from - 1):match("[%.:]%s*$")
    if
      rest
      and not member
      and (rest:match("^%s*$") or rest:match("^%s*,"))
      and not code:match("^=", stop)
    then
      -- up to the next statement, as far as a scan can tell
      local expr = code:sub(stop, stop + 300)
      value = expr:match("^(.-)\n%s*[%a_][%w_%.]*%s*[=%(,%s]") or expr
      if value:match("^%s*$") then
        value = expr -- the value begins on a line of its own
      end
    end
  end
  return value
end

---Is what stands before `.get_selected_entry` (up to `at`) Telescope's module?
---@param code string
---@param at integer Offset of the dot.
---@return boolean
local function is_state(code, at)
  local before = code:sub(math.max(1, at - 200), at - 1)
  if before:match(TOKEN .. "[\"'%]]+%s*%)?%s*$") then
    return true -- require("telescope.actions.state").get_selected_entry
  end
  local chain = before:match("([%a_][%w_%.]*)%s*$")
  if not chain then
    return false
  end
  if not chain:find(".", 1, true) then
    local value = assigned(code, chain, at)
    if value then
      -- behind a loader of the plugin (`actions, action_state = load_telescope()`) only the name is left to go by
      return value:find(TOKEN, 1, true) ~= nil
        or (
          chain:match("^actions?_state$") ~= nil
          and not value:find("%f[%w_]require%f[^%w_]")
          and not value:match("^%s*{")
        )
    end
  end
  return chain:lower():match("state$") ~= nil
end

---The reason of the exemption for line `n`: on the line itself or in the comment right above it.
---@param lines string[]
---@param n integer
---@return string|nil reason `""` when the mark gives none
local function exemption(lines, n)
  local reason = lines[n]:match(MARK)
  while not reason and n > 1 and util.is_comment(lines[n - 1]) do
    n = n - 1
    reason = lines[n]:match(MARK)
  end
  return reason
end

---The places of a Lua text that use the selection all Telescope pickers share.
---@param text string
---@param lines? string[] The lines of `text`.
---@return Testing.Conformance.Telescope.Hit[]
function M.scan(text, lines)
  local out = {}
  if not (text:find("get_selected_entry", 1, true) and text:find("telescope", 1, true)) then
    return out
  end
  local code = scannable(text)
  if not code then
    return out
  end
  lines = lines or vim.split(text, "\n", { plain = true })
  local line, counted = 1, 1
  for dot, at, stop in code:gmatch("()%.%s*()get_selected_entry%f[^%w_]()") do
    local _, breaks = code:sub(counted, at - 1):gsub("\n", "")
    line, counted = line + breaks, at
    -- `x.get_selected_entry = f` and `function x.get_selected_entry()` make one
    local made = code:match("^%s*=[^=]", stop)
      or code:sub(math.max(1, dot - 200), dot - 1):match("%f[%w_]function%s+[%w_%.]+%s*$")
    if
      not made and is_state(code, dot --[[@as integer]])
    then
      local reason = exemption(lines, line)
      if not reason or reason == "" then
        out[#out + 1] = { line = line, kind = reason and "unreasoned" or "use" }
      end
    end
  end
  return out
end

---@type Testing.Conformance.Rule[]
M.rules = {
  {
    id = "PICK-01",
    title = "a Telescope action reads its own picker's selection, not get_selected_entry() (scan)",
    gate = "REVIEW",
    severity = "recommended",
    run = function(ctx)
      local items, total = {}, 0
      for _, dir in ipairs({ "lua", "plugin", "scripts" }) do
        for _, src in ipairs(ctx.sources(dir)) do
          for _, hit in ipairs(M.scan(src.text, src.lines)) do
            total = total + 1
            if #items < MAX_ITEMS then
              local why = hit.kind == "unreasoned"
                  and "`-- telescope-selection:` needs a reason behind it: "
                or "get_selected_entry() can still name the last picker's entry, take get_current_picker(prompt_bufnr):get_selection() (or mark the line `-- telescope-selection: <reason>`): "
              items[#items + 1] = {
                message = why .. util.show(vim.trim(src.lines[hit.line]), 80),
                file = src.rel,
                line = hit.line,
                level = "warn",
              }
            end
          end
        end
      end
      if total > MAX_ITEMS then
        items[#items + 1] =
          { message = ("... and %d more"):format(total - MAX_ITEMS), level = "warn" }
      end
      return items
    end,
  },
}

return M
