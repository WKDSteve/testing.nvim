---@module 'testing.sheet.model'
---@brief The model a sheet or a step recommends for an AI step, and what the rule of this machine says about it.
---@description
--- `model = "opus"` on a sheet or a step is a hint, written as the `model` of a task (tasks.nvim): one word, a full
--- model name stands for its family. It never changes what a run does or how it ends. An order to an agent names it
--- (`testing sheets prompt explain`). The general rule of the machine (`lib.nvim.model_rule`) goes first where it says
--- "off" or "only"; a "prefer" does not.

local M = {}

M.MAX_WORD = 64

---@return table|nil rules `lib.lua.model_rule`, nil with an older lib.nvim
local function rules()
  local ok, mod = pcall(require, "lib.lua.model_rule")
  return ok and mod or nil
end

---The word as it is compared: lower case, a full model name as its family; nil when it is none.
---@param s any
---@return string|nil
function M.word(s)
  if type(s) ~= "string" then
    return nil
  end
  local word = vim.trim(s):lower()
  if word == "none" or #word > M.MAX_WORD or not word:match("^[a-z0-9._:%-]+$") then
    return nil
  end
  local mod = rules()
  return mod and mod.family(word) or word
end

---@return table|nil state `lib.nvim.model_rule.read()`
function M.read_rule()
  local ok, file = pcall(require, "lib.nvim.model_rule")
  if not ok then
    return nil
  end
  return file.read()
end

---The recommendations of a sheet, one per place that names one.
---@param s Testing.Sheet
---@return { at: string, model: string }[]
function M.of_sheet(s)
  local out = {}
  if s.model then
    out[#out + 1] = { at = "the sheet", model = M.word(s.model) }
  end
  for i, step in ipairs(s.steps or {}) do
    if step.model then
      out[#out + 1] = { at = "step " .. i, model = M.word(step.model) }
    end
  end
  return out
end

---One line for an order: the recommendation and, when the rule forbids it, what goes instead.
---@param model string
---@param state table|nil the rule file as read
---@return string
function M.line(model, state)
  local mod = rules()
  local rule = state and state.state ~= "none" and state.rule or nil
  if not (mod and rule) then
    return ("`%s` (a hint, no rule of this machine speaks against it)"):format(model)
  end
  local family = mod.family(model)
  local verdict = mod.decide(rule, family)
  if verdict == "ok" then
    return ("`%s` (a hint, the rule of this machine allows it)"):format(model)
  end
  local text = state and state.text
  local said = text and (' ("%s")'):format((text:gsub("%s+", " "))) or ""
  if verdict == "ask" then
    return ("`%s`, but ask the person before you start it: the rule of this machine%s is not clear about it"):format(
      model,
      said
    )
  end
  local other = mod.choose(rule, { recommended = family })
  return ("`%s` is recommended, but the rule of this machine%s turns it off: %s"):format(
    model,
    said,
    other and ("use `" .. other .. "`") or "start no model, ask the person"
  )
end

return M
