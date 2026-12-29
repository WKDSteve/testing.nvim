---@module 'testing.git_safe'
---@brief The arguments of a git call that only looks at a repository nobody vouched for.
---@description
--- The configuration of a repository can name programs git starts while it only reads: `core.fsmonitor` and the hooks
--- (`ls-files`, `diff`, `status`), a filter (`diff`, `status`), `gpg.program` behind `log.showSignature` (`log`,
--- `reflog show`), a textconv, an external diff. A call that runs before or without the workspace trust
--- (`testing.trust`) goes through here. The list of switches is lib.nvim's (`lib.nvim.git.safe`), which reads the
--- configuration from the files and starts nothing. It is taken from the lib.nvim in use only
--- (`testing.lib_in_use`). An older one has none: then the fixed switches below are used, which cover all of the above
--- but a filter (its name is needed to switch it off).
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

---`lib.nvim.git.safe` of the lib.nvim in use, nil when that one has none. Read from its file and not with `require`,
---which could run a file of that name from the repository nobody has trusted yet (`testing.lib_in_use`).
---@return table|nil
local function lib_safe()
  local mod = require("testing.lib_in_use").load("lib.nvim.git.safe")
  return type(mod) == "table" and type(mod.args) == "function" and mod or nil
end

---`args` (what comes after `git`) with the switches. A `-C <dir>` may lead them.
---@param args string[] A reading call; not changed.
---@param cwd? string Where git starts, when `args` name no directory and it is not the working directory.
---@return string[]
function M.args(args, cwd)
  local safe = lib_safe()
  if safe then
    local done, out = pcall(safe.args, "read", args, { dir = cwd, untrusted = true })
    if done and type(out) == "table" then
      return out
    end
  end
  return fixed(args)
end

---The whole command line, to be started here: git and `M.args`. On Windows its program is the full path of the git on
---$PATH, never a `git.exe` of the repository or of the current folder (`testing.start_argv`).
---@param args string[]
---@param cwd? string
---@return string[]
function M.argv(args, cwd)
  return require("testing.start_argv")(vim.list_extend({ "git" }, M.args(args, cwd)))
end

---The filter `.gitattributes` names for a file, nil when there is none. It is off here, so what git says about the file
---can differ from what it says to the user.
---@param root string
---@param rel string
---@return string|nil
function M.filter_of(root, rel)
  local ok, res = pcall(function()
    return vim
      .system(M.argv({ "-C", root, "check-attr", "-z", "filter", "--", rel }), { text = true })
      :wait()
  end)
  local name = ok and res.code == 0 and (res.stdout or ""):match("^%Z*%zfilter%z(%Z+)") or nil
  if name == "unspecified" or name == "unset" or name == "set" then
    return nil
  end
  return name
end

return M
