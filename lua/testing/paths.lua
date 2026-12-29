---@module 'testing.paths'
-- @cache-allow env outside
---@brief One place where a path is resolved: what somebody typed once, what the disk holds never.
---@description
--- `vim.fs.normalize` replaces `$NAME` by the variable and a leading `~` by the home directory, in every path it is
--- given. A directory may really be called `$NAME`: a run started in it normalized its working directory and went on
--- in another repository. `vim.fs.dir`, `find`, `root` and `relpath` normalize their argument the same way.
---
---   root   a directory somebody typed or configured (`--root`, an argument, an option): `~` and `$NAME` are resolved
---          exactly once. No value and `.` are the working directory, taken as it is; a relative value is joined to it.
---   norm   a path that came from the disk, from git or from another program: only its spelling changes (`/` for the
---          separators of Windows, no `.`/`..`/double separators, a capital drive letter).
---   rtp    a real directory as an entry of `runtimepath`, which resolves `$NAME` too.
---   project  `root` for a directory that is used as one: no slash at its end, except where it is the root of a drive or
---          of the disk. `C:/` without its slash is the working directory of that drive, another directory.
---   trim   that spelling of a directory that is normalized already; `below` is what the paths in it start with.
---   dir    the entries of a directory that is a real name (what `vim.fs.dir` does, without resolving).
---
--- `~name` (the home of another user) is not resolved. This module must work before `lib.nvim` is on the runtimepath
--- (`testing.deps` runs then), so it uses plain `vim.*` only.

local M = {}

local uv = vim.uv or vim.loop

local WINDOWS = package.config:sub(1, 1) == "\\"

---@class Testing.Paths.Opts
---@field win? boolean Read the path as one of Windows (default: the system this runs on).

---@param opts? Testing.Paths.Opts
---@return boolean
local function is_win(opts)
  if opts and opts.win ~= nil then
    return opts.win
  end
  return WINDOWS
end

---The spelling of a real path; nothing in it is resolved.
---@param path string
---@param opts? Testing.Paths.Opts
---@return string
function M.norm(path, opts)
  if path:sub(1, 1) == "~" then
    -- `expand_env = false` still takes a leading tilde for the home directory; behind `./` it is a name
    path = "./" .. path
  end
  return vim.fs.normalize(path, { expand_env = false, win = is_win(opts) })
end

---@param path string Normalized.
---@param win boolean
---@return boolean
local function is_abs(path, win)
  return path:sub(1, 1) == "/" or (win and path:match("^%a:/") ~= nil)
end

---@class Testing.Paths.RootOpts : Testing.Paths.Opts
---@field cwd? string The directory a relative value starts from (default: the working directory).
---@field home? string Default: `uv.os_homedir()`.
---@field getenv? fun(name: string): string|nil Default: `uv.os_getenv`.
---@field exists? fun(path: string): boolean Default: a `stat`.

---`~` and `$NAME` of a typed value, each once: a value that holds a `$` itself is not read again.
---@param input string
---@param win boolean
---@param opts Testing.Paths.RootOpts
---@return string
local function resolve(input, win, opts)
  local head, rest = "", input
  if input == "~" or input:sub(1, 2) == "~/" or (win and input:sub(1, 2) == "~\\") then
    head, rest = opts.home or uv.os_homedir() or "~", input:sub(2)
  end
  local getenv = opts.getenv or uv.os_getenv
  return head .. rest:gsub("%$([%w_]+)", function(name)
    return (getenv(name))
  end)
end

---The absolute directory a typed value names.
---
---An absolute value that exists as it is written is taken as it is: the shell (`--root="$PWD"`) or this program
---(the child of `testing ci --repos`) has resolved it already, a second time would lead somewhere else.
---@param input? string
---@param opts? Testing.Paths.RootOpts
---@return string
function M.root(input, opts)
  opts = opts or {}
  local win = is_win(opts)
  local cwd = M.norm(opts.cwd or uv.cwd() or ".", opts)
  if input == nil or input == "" or input == "." then
    return cwd
  end
  local literal = M.norm(input, opts)
  local exists = opts.exists or function(path)
    return uv.fs_stat(path) ~= nil
  end
  if is_abs(literal, win) and exists(literal) then
    return literal
  end
  local path = M.norm(resolve(input, win, opts), opts)
  if win and path:match("^%a:") and not is_abs(path, win) then
    -- `C:name` starts from the working directory of that drive, which only the system knows
    return M.norm(vim.fn.fnamemodify(path, ":p"), opts)
  end
  if win and path:sub(1, 1) == "/" and path:sub(1, 2) ~= "//" then
    return (cwd:match("^%a:") or "") .. path
  end
  if is_abs(path, win) then
    return path
  end
  return M.norm(cwd .. "/" .. path, opts)
end

---A normalized directory without the slash at its end. A root keeps it: `C:` is the working directory of the drive and
---an empty text is no directory at all.
---@param dir string Normalized (`norm`, `root`).
---@return string
function M.trim(dir)
  return (dir:gsub("([^:/])/+$", "%1"))
end

---The directory of a project somebody typed or configured: `root`, spelled as `trim` does.
---@param input? string
---@param opts? Testing.Paths.RootOpts
---@return string
function M.project(input, opts)
  return M.trim(M.root(input, opts))
end

---What every path in `dir` starts with: `dir` with exactly one slash behind it.
---@param dir string Normalized.
---@return string
function M.below(dir)
  return dir:sub(-1) == "/" and dir or dir .. "/"
end

---The entry of `runtimepath` for a real directory: Neovim puts the variable for `$NAME` into that option as well, and
---`require` then loads from another checkout; behind a backslash the `$` is a plain one. Not on Windows, where a
---backslash separates names (an entry with a set `$NAME` still resolves there).
---@param dir string
---@param opts? Testing.Paths.Opts
---@return string
function M.rtp(dir, opts)
  return is_win(opts) and dir or (dir:gsub("%$", "\\$"))
end

---The directory an entry of `runtimepath` (split at the commas) names: the way back of `rtp`.
---@param entry string
---@param opts? Testing.Paths.Opts
---@return string
function M.rtp_dir(entry, opts)
  return is_win(opts) and entry or (entry:gsub("\\%$", "$"))
end

---@class Testing.Paths.DirOpts
---@field depth? integer How deep to go (default 1).
---@field skip? fun(rel: string): boolean? `false` for a directory that is not entered.
---@field follow? boolean Enter a link to a directory too (default: it is only listed).

---Iterate over the entries of `path`: the name (relative to `path`) and its type, as `vim.fs.dir` yields them. A
---directory that cannot be read has none; a link is a `link` and is entered with `follow` only.
---@param path string
---@param opts? Testing.Paths.DirOpts
---@return fun(): string?, string?
function M.dir(path, opts)
  local depth = opts and opts.depth or 1
  local skip = opts and opts.skip
  local follow = opts and opts.follow
  local base = M.norm(path)
  ---@type { rel: string, level: integer }[]
  local queue = {}
  local prefix, level = "", 1
  local handle = uv.fs_scandir(base)
  return function()
    while handle or #queue > 0 do
      if handle then
        local name, kind = uv.fs_scandir_next(handle)
        if name then
          local rel = prefix .. name
          local enter = level < depth
            and (
              kind == "directory"
              or (
                kind == "link"
                and follow
                and (uv.fs_stat(vim.fs.joinpath(base, rel)) or {}).type == "directory"
              )
            )
          if enter and not (skip and skip(rel) == false) then
            queue[#queue + 1] = { rel = rel, level = level + 1 }
          end
          return rel, kind
        end
        handle = nil
      else
        local nxt = table.remove(queue, 1)
        prefix, level = nxt.rel .. "/", nxt.level
        handle = uv.fs_scandir(vim.fs.joinpath(base, nxt.rel))
      end
    end
  end
end

return M
