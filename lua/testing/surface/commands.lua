---@module 'testing.surface.commands'
---@brief The user commands of the editor with their Lua handlers, also where the API does not name them.
---@description
--- `nvim_get_commands()` has the field `callback` since Neovim 0.12. Before, a command made in Lua looks like one without
--- a handler; `:command` lists it as `<Lua 69: <file>:<line>>` (`<Lua 69>` without a file), and the number is the reference of the function in the
--- Lua registry.

local M = {}

---Name -> registry reference, from the listing of `:command` (four columns of flags, `b` for a buffer-local command, then
---the name).
---@param listing string
---@param buffer boolean The buffer-local commands instead of the global ones.
---@return table<string, integer>
function M.parse_refs(listing, buffer)
  local refs = {}
  for line in vim.gsplit(listing, "\n", { plain = true }) do
    local flags, name, ref = line:match("^(....)(%S+)%s.-<Lua (%d+)[:>]")
    if name and (flags:find("b", 1, true) ~= nil) == buffer then
      refs[name] = tonumber(ref)
    end
  end
  return refs
end

---`nvim_get_commands({})`, or `nvim_buf_get_commands(buffer, {})`, each command with its `callback`.
---@param buffer? integer
---@return table<string, table>
function M.get(buffer)
  local cmds = buffer and vim.api.nvim_buf_get_commands(buffer, {}) or vim.api.nvim_get_commands({})
  if vim.fn.has("nvim-0.12") == 1 or next(cmds) == nil then
    return cmds
  end
  local function list()
    return vim.api.nvim_exec2("command", { output = true }).output
  end
  local listing = buffer and vim.api.nvim_buf_call(buffer, list) or list()
  local registry = debug.getregistry()
  for name, ref in pairs(M.parse_refs(listing, buffer ~= nil)) do
    local f = registry[ref]
    if cmds[name] and cmds[name].callback == nil and type(f) == "function" then
      cmds[name].callback = f
    end
  end
  return cmds
end

return M
