---@module 'testing.isolation.idle_hook'
---@brief Is an autocmd the editor's own one-shot idle hook (matchparen's `SafeState`), not a spec's?
---@description
--- The runtime's matchparen registers a `once` autocmd on `SafeState` whenever a buffer enters a window, and it
--- removes itself at the next idle moment, which a case that does not return to the main loop has not reached yet.
--- Every spec that opens a buffer would be named for it. How it looks depends on the version:
---   * up to Neovim 0.12 (`plugin/matchparen.vim`): registered while the autocmd runs, so it has NO group; a Vimscript
---     command for every pattern;
---   * from Neovim 0.13 (`lua/nvim/matchparen.lua`): in the group `matchparen`, with a Lua callback of that file.
--- The first form is recognised by that very command: a `once` autocmd on `SafeState` without a group that a spec makes
--- (a Lua callback, another command) is a leftover like any other. The second form is recognised by where its callback comes from, not by the name of the group alone: an autocmd a
--- spec puts into the group `matchparen` stays a finding, and so does every other event of the group. A callback that
--- the surface layer wrapped counts as the function it wraps (found 2026-12-23: every spec of a project whose suite
--- tracks its surface, such as lsp.nvim, was named for the hook).

local M = {}

---The file of the runtime whose callback marks the hook (the end of the path, `/` separators).
M.SOURCE = "/lua/nvim/matchparen.lua"

---The command of the hook up to Neovim 0.12, as `nvim_get_autocmds` gives it.
M.COMMAND = "call s:Highlight_Matching_Pair()"

---@param callback any
---@return boolean
local function from_runtime(callback)
  if type(callback) ~= "function" then
    return false
  end
  -- the surface layer (`testing.surface.track`) wraps the callback of every autocmd created while it is installed: the
  -- source of the wrapper is that layer's file, so the function behind it is the one to ask
  callback = require("testing.surface.track").unwrap(callback)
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
    return a.callback == nil and a.command == M.COMMAND and a.pattern == "*"
  end
  return a.group_name == "matchparen" and from_runtime(a.callback)
end

return M
