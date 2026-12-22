---@module 'testing.isolation.idle_hook'
---@brief Is an autocmd the editor's own one-shot idle hook (matchparen's `SafeState`), not a spec's?
---@description
--- The runtime's matchparen registers a `once` autocmd on `SafeState` whenever a buffer enters a window, and it
--- removes itself at the next idle moment, which a case that does not return to the main loop has not reached yet.
--- Every spec that opens a buffer would be named for it. How it looks depends on the version:
---   * up to Neovim 0.12 (`plugin/matchparen.vim`): registered while the autocmd runs, so it has NO group;
---   * from Neovim 0.13 (`lua/nvim/matchparen.lua`): in the group `matchparen`, with a Lua callback of that file.
--- The second form is recognised by where its callback comes from, not by the name of the group alone: an autocmd a
--- spec puts into the group `matchparen` stays a finding, and so does every other event of the group.

local M = {}

---The file of the runtime whose callback marks the hook (the end of the path, `/` separators).
M.SOURCE = "/lua/nvim/matchparen.lua"

---@param callback any
---@return boolean
local function from_runtime(callback)
  if type(callback) ~= "function" then
    return false
  end
  local source = debug.getinfo(callback, "S").source:gsub("\\", "/")
  return source:sub(-#M.SOURCE) == M.SOURCE
end

---@param a table One entry of `nvim_get_autocmds`.
---@return boolean
function M.is(a)
  if a.once ~= true or a.event ~= "SafeState" then
    return false
  end
  if not a.group_name then
    return true
  end
  return a.group_name == "matchparen" and from_runtime(a.callback)
end

return M
