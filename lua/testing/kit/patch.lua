---@module 'testing.kit.patch'
-- `kit.env` reads a variable by its computed name only to put the outer value back: what a spec sees is the value it
-- set itself, never the outer one (docs/CACHE.md, "@cache-allow env").
-- @cache-allow env
---@brief B2: replace a field, environment variables or a module until the case ends (docs/KIT.md).
---Each function checks that something will undo it before it changes anything, and books the undo first.

local M = {}

---@param what string
local function need_active(what)
  if not require("testing.kit").active() then
    error(
      ("testing.kit: %s needs a case of the runner or a kit.scope(fn) around it, to put the old value back"):format(
        what
      ),
      3
    )
  end
end

---Set `target[key] = value` until the case ends; returns the value it replaced. Patching one field again and again
---puts the first value back in the end (each undo restores the value before its own patch, newest first).
---@param target table A table (or a userdata with fields, such as `vim.o`).
---@param key any
---@param value any
---@return any previous
function M.patch(target, key, value)
  local t = type(target)
  if t ~= "table" and t ~= "userdata" then
    error("testing.kit: patch(target, key, value): target is a table", 2)
  end
  if key == nil then
    error("testing.kit: patch(target, key, value): key is nil", 2)
  end
  need_active("patch")
  local previous = target[key]
  require("testing.kit").defer(function()
    target[key] = previous
  end)
  target[key] = value
  return previous
end

---Set environment variables until the case ends: `{ NAME = "value" }`; `vim.NIL` or `false` removes a variable. A
---variable that was not set is removed again. Returns the previous values (absent: not set).
---@param vars table<string, string|number|false|userdata>
---@return table<string, string> previous
function M.env(vars)
  if type(vars) ~= "table" then
    error("testing.kit: env(vars) takes a table of NAME -> value", 2)
  end
  local names = {}
  for name, value in pairs(vars) do
    if type(name) ~= "string" or name == "" or name:find("=", 1, true) then
      error(("testing.kit: env: %s is no name of a variable"):format(tostring(name)), 2)
    end
    local tv = type(value)
    if not (tv == "string" or tv == "number" or value == false or value == vim.NIL) then
      error(("testing.kit: env: %s is a string, a number, false or vim.NIL"):format(name), 2)
    end
    names[#names + 1] = name
  end
  need_active("env")
  table.sort(names)
  local previous = {}
  for _, name in ipairs(names) do
    previous[name] = vim.env[name]
  end
  local kit = require("testing.kit")
  kit.defer(function()
    for _, name in ipairs(names) do
      vim.env[name] = previous[name]
    end
  end)
  for _, name in ipairs(names) do
    local value = vars[name]
    if value == false or value == vim.NIL then
      vim.env[name] = nil
    else
      vim.env[name] = tostring(value)
    end
  end
  return previous
end

---Put `fake` in `package.loaded[name]` until the case ends, so `require(name)` returns it; `fake = nil` unloads the
---module (the next `require` loads it fresh). The entry that was there before comes back. Returns it.
---@param name string
---@param fake any
---@return any previous
function M.module(name, fake)
  if type(name) ~= "string" or name == "" then
    error("testing.kit: module(name, fake): name is the module name", 2)
  end
  need_active("module")
  local previous = package.loaded[name]
  require("testing.kit").defer(function()
    package.loaded[name] = previous
  end)
  package.loaded[name] = fake
  return previous
end

return M
