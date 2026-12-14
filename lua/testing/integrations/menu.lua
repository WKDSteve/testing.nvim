---@module 'testing.integrations.menu'
---@brief The entries of testing.nvim in the context menu of ui.nvim (soft, opt-in integration).
---@description
--- The contract of `ui.menu` (ui.nvim's `lua/ui/menu/README.md`): `enabled()` and `submenu(label)`, the items plain
--- tables (`name`, `cmd`, `rtxt`, `items`), so testing.nvim needs no ui.nvim to load this module. In a spec buffer
--- three entries, each one of the existing commands, no logic of its own. A spec buffer is a file buffer that
--- `:Testing file` and `:Testing nearest` take (`testing.bindings.usrcmds.current_spec`: named `*_spec.lua`, below its
--- project root), so a row is offered exactly where its command runs:
---
---  - "Run the test here": `:Testing nearest` (the case or describe under the cursor);
---  - "Test this file": `:Testing file`;
---  - "Show the last result": `:Testing hover` (the last result of what is under the cursor, in a float).
---
--- In any other buffer nothing (`submenu()` returns nil). `register()` (called from `testing.setup`) hands the module
--- to `ui.menu` once per session, for Lua buffers; without ui.nvim it does nothing. `integrations = { ui_menu = false }`
--- keeps the entries out (`enabled()`, read when the menu opens).

local M = {}

---Whether the user lets testing.nvim take part in the menu.
---@return boolean
function M.enabled()
  local ok, config = pcall(require, "testing.config")
  if not ok then
    return true
  end
  local integrations = config.get().integrations
  return not (type(integrations) == "table" and integrations.ui_menu == false)
end

---Whether `buf` is a spec file `:Testing file` and `:Testing nearest` take: the same check as theirs
---(`current_spec`), so the menu never offers a row its command refuses.
---@param buf integer
---@return boolean
local function is_spec(buf)
  if vim.bo[buf].buftype ~= "" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return false
  end
  local ok, root = pcall(require("testing.bindings.usrcmds").current_spec, name)
  return ok and root ~= nil
end

---A menu row that runs `:<command>`.
---@param name string
---@param command string
---@return table
local function row(name, command)
  return {
    name = name,
    rtxt = ":" .. command,
    cmd = function()
      vim.cmd(command)
    end,
  }
end

---The entries for the current buffer (empty outside a spec buffer).
---@param buf? integer default the current buffer
---@return table[] items
function M.items(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not is_spec(buf) then
    return {}
  end
  return {
    row("Run the test here", "Testing nearest"),
    row("Test this file", "Testing file"),
    row("Show the last result", "Testing hover"),
  }
end

---The submenu ui.nvim composes (nil: nothing to show).
---@param label? string
---@return table|nil
function M.submenu(label)
  if not M.enabled() then
    return nil
  end
  local items = M.items()
  if #items == 0 then
    return nil
  end
  return { name = label or "Testing", items = items }
end

local registered = false

---Hand the module to ui.nvim's menu, once per session (a second `setup` must not add the submenu twice). Without
---ui.nvim, or with an older one that cannot register, nothing happens.
---@return boolean registered  # whether this call registered it
function M.register()
  if registered then
    return false
  end
  local ok, menu = pcall(require, "ui.menu")
  if not ok or type(menu) ~= "table" or type(menu.register_contributor) ~= "function" then
    return false
  end
  registered = pcall(
    menu.register_contributor,
    { name = "testing", module = "testing.integrations.menu", ft = "lua" }
  )
  return registered
end

---Forget the registration (for the specs: a fresh session).
function M._reset()
  registered = false
end

return M
