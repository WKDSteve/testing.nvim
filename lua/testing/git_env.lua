---@module 'testing.git_env'
-- @cache-allow env
-- (which variables point git at another repository is taken out for the call and put back; nothing here decides by one)
---@brief Git questions about a directory the caller named, answered for that directory.
---@description
--- `GIT_DIR` and its friends win over `git -C <dir>`: with one of them in the environment, the answer is about
--- another repository (its head, its changes, its index). lib.nvim drops them only for a process git itself started
--- (`GIT_PREFIX`), so a `GIT_DIR` set by hand, by a script or by a tool still counts there.

local M = {}

---The variables that point git at another repository.
M.PLACE = {
  GIT_DIR = true,
  GIT_WORK_TREE = true,
  GIT_INDEX_FILE = true,
  GIT_PREFIX = true,
  GIT_COMMON_DIR = true,
  GIT_OBJECT_DIRECTORY = true,
  GIT_NAMESPACE = true,
}

---Run `fn` with those variables taken out of the environment of this Neovim; they are put back when it ends, also
---with an error.
---@param fn fun(): ...
---@return any ... What `fn` returns.
function M.own_repo(fn)
  local saved = {}
  for name, value in pairs(vim.fn.environ()) do
    -- Windows does not tell the cases of a name apart
    if M.PLACE[name:upper()] then
      saved[name] = value
    end
  end
  for name in pairs(saved) do
    vim.uv.os_unsetenv(name)
  end
  local res = vim.F.pack_len(pcall(fn))
  for name, value in pairs(saved) do
    vim.uv.os_setenv(name, value)
  end
  if not res[1] then
    error(res[2], 0)
  end
  return unpack(res, 2, res.n)
end

return M
