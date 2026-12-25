---@module 'testing.module_path'
---@brief Where `require` may look while nobody has decided about the repository in the working directory.
---@description
--- `package.path` and `package.cpath` start with the working directory (`./?.lua`, `./?.so`), and the environment can
--- add more relative entries to them and to the runtimepath. A script of `scripts/` starts in any repository, so its
--- first lines take them out: a module that is not there must not be looked for in that repository. These lines run
--- before any module can be loaded, which is why they stand in each script and not here.
---
--- What this module does is the way back. A trusted project may use `./?.lua` (a spec that runs in this editor, the key
--- of a file that requires a helper that way), so `package.path` and `package.cpath` are as before once the gate let
--- the root through and the working directory is in it. A child editor starts with the paths of its own.

local M = {}

---@param path string
---@return string|nil
local function real(path)
  local found = vim.uv.fs_realpath(path)
  return found and (require("testing.paths").norm(found):gsub("/+$", "")) or nil
end

---What the trust gate calls with a root it let through (`Testing.Trust.Ctx.released`).
---@param search { path: string, cpath: string } The values before the relative entries were taken out.
---@return fun(root: string): boolean restored
function M.releaser(search)
  return function(root)
    local dir, cwd = real(root), real(vim.uv.cwd() or "")
    -- the relative entries mean the working directory, whatever root was asked about
    if not dir or not cwd or (cwd .. "/"):sub(1, #dir + 1) ~= dir .. "/" then
      return false
    end
    package.path, package.cpath = search.path, search.cpath
    return true
  end
end

return M
