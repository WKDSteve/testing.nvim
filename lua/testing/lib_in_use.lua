---@module 'testing.lib_in_use'
--- Modules of the lib.nvim in use, read from its files and from nowhere else.
---
--- `require` goes on searching where that checkout does not have a module: in the working directory and on the rest of
--- the runtimepath, and would run a file of that name from a repository nobody has trusted yet. What runs before or
--- without the workspace trust (`testing.git_safe`, `testing.start_argv`) therefore takes its modules from here. What
--- such a module requires of lib.nvim itself, at once or later, comes from the same checkout. Safe in a fast event.

local paths = require("testing.paths")

local M = {}

-- a module every lib.nvim this runner accepts has (`testing.trust` reads its store with it)
local ANCHOR, ANCHOR_FILE = "lib.nvim.json", "/lua/lib/nvim/json/init.lua"

---The checkout the lib.nvim in use was loaded from.
---@return string|nil dir
function M.dir()
  local anchor = package.loaded[ANCHOR]
  -- not loaded yet: only when the runtimepath has it, or the search would end in the working directory
  if anchor == nil and vim.api.nvim_get_runtime_file(ANCHOR_FILE:sub(2), false)[1] then
    local ok, mod = pcall(require, ANCHOR)
    anchor = ok and mod or nil
  end
  if type(anchor) ~= "table" then
    return nil
  end
  for _, fn in pairs(anchor) do
    local source = type(fn) == "function" and debug.getinfo(fn, "S").source or ""
    local file = source:sub(1, 1) == "@" and paths.norm(source:sub(2)) or ""
    if (file:sub(1, 1) == "/" or file:find("^%a:/")) and file:sub(-#ANCHOR_FILE) == ANCHOR_FILE then
      return file:sub(1, -#ANCHOR_FILE - 1)
    end
  end
  return nil
end

local loaded = {} ---@type table<string, { mod: any }> By checkout and module; without `mod`: there is none.

---@param dir string
---@param name string
---@return any mod nil when the checkout has none, or it cannot be loaded.
local function from(dir, name)
  local base = dir .. "/lua/" .. name:gsub("%.", "/")
  local hit = loaded[base]
  if hit then
    return hit.mod
  end
  hit = {}
  loaded[base] = hit
  local chunk = loadfile(base .. ".lua") or loadfile(base .. "/init.lua")
  if not chunk then
    return nil
  end
  local env = {
    require = function(asked)
      if asked ~= "lib.nvim" and asked:sub(1, 9) ~= "lib.nvim." then
        return require(asked)
      end
      local mod = from(dir, asked)
      if mod == nil then
        error(("module '%s' is not in %s"):format(asked, dir), 2)
      end
      return mod
    end,
  }
  setfenv(chunk, setmetatable(env, { __index = _G, __newindex = _G }))
  local ok, mod = pcall(chunk, name)
  hit.mod = ok and mod or nil
  return hit.mod
end

---A module of the lib.nvim in use, nil when that one has none. It is an instance of its own: what it keeps in memory
---is not shared with the one `require` gives.
---@param name string `lib.nvim.git.safe`
---@return any
function M.load(name)
  local dir = M.dir()
  return dir and from(dir, name) or nil
end

return M
