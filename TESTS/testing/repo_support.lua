-- TESTS/testing/repo_support.lua -- repositories for a spec without a process for each: one is made with git, the
-- others are copies of its folder (not a spec itself). Four to six git starts per repository are most of the time of
-- such a spec on Windows.
--
-- Used by hook_runner_spec and ci_hook_spec.

local M = {}

---Copies a folder with everything in it but git's sample hooks. A symlink is an error: a copy without it would be
---another repository.
---@param from string
---@param to string
function M.copy(from, to)
  vim.fn.mkdir(to, "p")
  for name, kind in vim.fs.dir(from) do
    local a, b = from .. "/" .. name, to .. "/" .. name
    if kind == "directory" then
      M.copy(a, b)
    elseif kind ~= "file" then
      error(("%s is a %s, not a file or a folder"):format(a, kind))
    elseif not name:find("%.sample$") then
      assert(vim.uv.fs_copyfile(a, b))
    end
  end
end

---What `git config <section>.<key> <value>` writes, at the end of the configuration of a repository.
---@param git_dir string
---@param section string As it stands in the brackets, e.g. `core` or `remote "origin"`.
---@param key string
---@param value string No backslash and no quote.
function M.set(git_dir, section, key, value)
  assert(not value:find('[\\"\n]'), value)
  local f = assert(io.open(git_dir .. "/config", "ab"))
  f:write(('[%s]\n\t%s = "%s"\n'):format(section, key, value))
  f:close()
end

return M
