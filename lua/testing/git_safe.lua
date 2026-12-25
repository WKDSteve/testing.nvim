---@module 'testing.git_safe'
---@brief The arguments of a git call that only looks at a repository nobody vouched for.
---@description
--- The configuration of a repository can name programs git starts while it only reads: `core.fsmonitor` and the hooks
--- (`ls-files`, `diff`, `status`), a filter (`diff`, `status`), `gpg.program` behind `log.showSignature` (`log`,
--- `reflog show`), a textconv, an external diff. A call that runs before or without the workspace trust
--- (`testing.trust`) goes through here. The list of switches is lib.nvim's (`lib.nvim.git.safe`), which reads the
--- configuration from the files and starts nothing. It is taken from the lib.nvim in use only (`lib_safe`). An older
--- one has none: then the fixed switches below are used, which cover all of the above but a filter (its name is
--- needed to switch it off).
---
--- What git answers stays the same, but for a repository with a filter of its own: a file whose time stamp changed is
--- compared without the filter, so `diff` may list it as modified.

local paths = require("testing.paths")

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

-- a module every lib.nvim this runner accepts has (`testing.trust` reads its store with it)
local ANCHOR, ANCHOR_FILE = "lib.nvim.json", "/lua/lib/nvim/json/init.lua"

---The checkout the lib.nvim in use was loaded from.
---@return string|nil dir
local function lib_dir()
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

local loaded = {} ---@type table<string, table|false> By file.

---`lib.nvim.git.safe` of the lib.nvim in use, nil when that one has none. It is read from its file and not with
---`require`: that would go on searching, in the working directory and on the rest of the runtimepath, and run a file
---of that name from the repository nobody has trusted yet.
---@return table|nil
local function lib_safe()
  local dir = lib_dir()
  if not dir then
    return nil
  end
  local file = dir .. "/lua/lib/nvim/git/safe.lua"
  if loaded[file] == nil then
    local chunk = loadfile(file)
    local ok, mod = pcall(chunk or error)
    loaded[file] = ok and type(mod) == "table" and type(mod.args) == "function" and mod or false
  end
  return loaded[file] or nil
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

---The whole command line: `git` and `M.args`.
---@param args string[]
---@param cwd? string
---@return string[]
function M.argv(args, cwd)
  return vim.list_extend({ "git" }, M.args(args, cwd))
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
