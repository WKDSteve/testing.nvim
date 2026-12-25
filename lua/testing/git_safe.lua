---@module 'testing.git_safe'
---@brief The arguments of a git call that only looks at a repository nobody vouched for.
---@description
--- The configuration of a repository can name programs git starts while it only reads: `core.fsmonitor` and the hooks
--- (`ls-files`, `diff`, `status`), a filter (`diff`, `status`), `gpg.program` behind `log.showSignature` (`log`,
--- `reflog show`), a textconv, an external diff. A call that runs before or without the workspace trust
--- (`testing.trust`) goes through here. The list of switches is lib.nvim's (`lib.nvim.git.safe`), which reads the
--- configuration from the files and starts nothing. An older lib.nvim has none: then the fixed switches below are
--- used, which cover all of the above but a filter (its name is needed to switch it off).
---
--- What git answers stays the same, but for a repository with a filter of its own: a file whose time stamp changed is
--- compared without the filter, so `diff` may list it as modified.

local M = {}

local SETTINGS = {
  "core.hooksPath=/dev/null",
  "core.fsmonitor=false",
  "log.showSignature=false",
  "protocol.ext.allow=never",
}

local DIFF = { diff = true, log = true, reflog = true, show = true }

---@param args string[]
---@return string[]
local function fixed(args)
  local verb = 1
  while args[verb] == "-C" or args[verb] == "-c" do
    verb = verb + 2
  end
  local name = args[verb]
  local out = {}
  for _, setting in ipairs(SETTINGS) do
    -- `rev-parse --git-path hooks` answers with this one, and it runs no hook
    if not (name == "rev-parse" and setting:find("^core%.hooksPath")) then
      vim.list_extend(out, { "-c", setting })
    end
  end
  vim.list_extend(out, args)
  if DIFF[name] then
    local at = verb + (#out - #args) + (name == "reflog" and args[verb + 1] == "show" and 1 or 0)
    table.insert(out, at + 1, "--no-ext-diff")
    table.insert(out, at + 2, "--no-textconv")
  end
  return out
end

---`args` (what comes after `git`) with the switches. A `-C <dir>` may lead them.
---@param args string[] A reading call; not changed.
---@param cwd? string Where git starts, when `args` name no directory and it is not the working directory.
---@return string[]
function M.args(args, cwd)
  local ok, safe = pcall(require, "lib.nvim.git.safe")
  if ok and type(safe) == "table" and type(safe.args) == "function" then
    local done, out = pcall(safe.args, "read", args, { dir = cwd, untrusted = true })
    if done and type(out) == "table" then
      return out
    end
  end
  return fixed(args)
end

---The whole command line: `git` and `M.args`.
---@param args string[]
---@param cwd? string
---@return string[]
function M.argv(args, cwd)
  return vim.list_extend({ "git" }, M.args(args, cwd))
end

return M
