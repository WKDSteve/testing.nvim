---@module 'testing.git_worktree'
---@brief The main checkout of a linked git worktree, read from the files git writes.
---@description
--- A linked worktree (`git worktree add`, the app worktrees under `D:\ClaudeWorktrees\...`) has a `.git` **file**
--- `gitdir: <main>/.git/worktrees/<name>`; that directory holds `commondir` (the shared `.git`, usually `../..`) and
--- `gitdir` (the back link to `<worktree>/.git`). Relative paths in these files (`worktree.useRelativePaths`) are
--- relative to the directory of the file that holds them.
---
---   main_checkout   a lookup: the files alone, no process (where to find a neighbour's folder; a wrong answer only
---                   misses a folder)
---   linked_main     a decision (workspace trust): the files and the back link must agree, without a process;
---   git_agrees      then git must read them the same (started only for a trusted main checkout); else nil (fail closed)

local testing_paths = require("testing.paths")
local M = {}

local uv = vim.uv or vim.loop

---Largest link file read (`.git`, `commondir`, `gitdir`; a real one is a line).
M.MAX_LINK_BYTES = 4096

---Longest path accepted from a link file.
M.MAX_PATH = 1024

---@param p string
---@return boolean
local function is_abs(p)
  return p:match("^/") ~= nil or p:match("^%a:[/\\]") ~= nil
end

---The first line of a small link file; nil when it is no regular file, too large or unreadable.
---@param path string
---@return string|nil
local function read_line(path)
  local st = uv.fs_stat(path)
  if not st or st.type ~= "file" or st.size > M.MAX_LINK_BYTES then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a") or ""
  f:close()
  return text:match("^([^\r\n]*)")
end

---A path a link file holds, made absolute against `base` (the directory of that file) and normalized; nil when empty,
---too long or with control characters. Purely lexical (`..` is folded by `vim.fs.normalize`, no symlink is resolved):
---a caller that compares paths resolves both sides the same way (`linked_main` keys every side with `o.key`), so a
---symlinked temp folder (macOS `/var` -> `/private/var`) or a junction never makes one side differ from the other.
---@param base string
---@param p string|nil
---@return string|nil
local function resolve(base, p)
  p = p and vim.trim(p) or ""
  if p == "" or #p > M.MAX_PATH or p:find("%c") then
    return nil
  end
  if not is_abs(p) then
    if not is_abs(base) then
      base = (uv.cwd() or "") .. "/" .. base
    end
    p = base .. "/" .. p
  end
  local n = testing_paths.norm(p)
  if #n > 1 and not n:match("^%a:/$") then
    n = n:gsub("/+$", "")
  end
  return n
end

---The links of `root`: the worktree's git dir (from `<root>/.git`) and the shared git dir (from its `commondir`); nil
---when `<root>/.git` is no `gitdir:` file (a main checkout, a plain folder) or the links are unreadable.
---@param root string
---@return string|nil gitdir
---@return string|nil common
function M.links(root)
  local line = read_line(root .. "/.git")
  local named = line and line:match("^gitdir:[ \t]*(.-)[ \t]*$")
  local gitdir = named and resolve(root, named)
  if not gitdir then
    return nil, nil
  end
  local common = resolve(gitdir, read_line(gitdir .. "/commondir"))
  return gitdir, common
end

---The checkout a linked worktree belongs to (the folder of its common `.git`), from the files alone; nil in a main
---checkout, outside git, for a bare repository (no checkout of its own) or when the links cannot be read.
---@param root string
---@return string|nil
function M.main_checkout(root)
  local _, common = M.links(root)
  if not common or vim.fs.basename(common) ~= ".git" then
    return nil
  end
  return vim.fs.dirname(common)
end

---@class Testing.GitWorktree.Paths
---@field same fun(a: string, b: string): boolean Are two paths the same (resolved, with the file system's case rule)?
---@field key fun(p: string): string The canonical key of a path (symlinks resolved).
---@field git? fun(dir: string, args: string[]): string|nil, string|nil stdout of `git -C <dir> <args...>`; nil and how it failed (a
---timeout, an exit code and what git said, "could not start") when it fails (`git_agrees`).

---@class Testing.GitWorktree.Link
---@field main string The resolved main checkout.
---@field gitdir string The resolved git dir of the worktree (`<common>/worktrees/<name>`).
---@field common string The resolved shared git dir (`<main>/.git`).

---The main checkout of the linked worktree `root`, from the files alone (no process: nothing of `root` runs): the
---`.git` file names `<common>/worktrees/<name>`, that directory's `gitdir` names `<root>/.git` back (a `.git` file
---alone, unpacked from an archive, borrows no repository), its `commondir` names `<common>`, and `<common>` is the
---`.git` directory of a main checkout. Returns nil, nil when `root` is no linked worktree; nil and the reason when it
---looks like one but the files do not agree. A decision confirms the link with `git_agrees` afterwards, and only once
---it has decided that the main checkout may run code at all (workspace trust).
---@param root string A resolved root.
---@param o Testing.GitWorktree.Paths
---@return string|nil main The resolved main checkout.
---@return string|nil why
---@return Testing.GitWorktree.Link|nil link
function M.linked_main(root, o)
  local gitdir, common = M.links(root)
  if not gitdir then
    local line = read_line(root .. "/.git")
    if line and line:match("^gitdir:") then
      return nil, "its .git file names no directory"
    end
    return nil, nil
  end
  gitdir = o.key(gitdir)
  local back = resolve(gitdir, read_line(gitdir .. "/gitdir"))
  if not back or not o.same(o.key(back), o.key(root .. "/.git")) then
    return nil, ("%s/gitdir does not name it back"):format(gitdir)
  end
  if not common then
    return nil, ("%s/commondir names no directory"):format(gitdir)
  end
  common = o.key(common)
  if not o.same(vim.fs.dirname(gitdir), common .. "/worktrees") then
    return nil, ("its git directory is not below %s/worktrees"):format(common)
  end
  local main = vim.fs.dirname(common)
  local main_git = uv.fs_stat(main .. "/.git")
  if
    not o.same(vim.fs.basename(common), ".git")
    or not main_git
    or main_git.type ~= "directory"
    or not o.same(o.key(main .. "/.git"), common)
  then
    return nil, ("its repository %s has no main checkout"):format(common)
  end
  if o.same(main, root) then
    return nil, nil
  end
  return main, nil, { main = main, gitdir = gitdir, common = common }
end

---Does git read the link of `root` as `linked_main` did (`git rev-parse --git-dir --git-common-dir`)? Starts git in
---`root`: call it only for a worktree whose main checkout is trusted (its `.git` is the shared one git reads).
---@param root string
---@param link Testing.GitWorktree.Link
---@param o Testing.GitWorktree.Paths
---@return boolean ok
---@return string|nil why
function M.git_agrees(root, link, o)
  local function ask()
    if not o.git then
      return nil, "no git to ask"
    end
    return o.git(root, { "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir" })
  end
  local out, how = ask()
  if not out and type(how) == "string" and how:find("timed out", 1, true) then
    -- a machine under full load starts a process late: once more (the same limit), before refusing
    out, how = ask()
  end
  if not out then
    local late = type(how) == "string" and how:find("timed out", 1, true)
    return false,
      ("git rev-parse --git-common-dir %s%s"):format(
        tostring(how or "failed"),
        late
            and " twice: the machine is too busy to ask git, which says nothing about this worktree; run again later, or use --trust-once for this run"
          or ""
      )
  end
  local lines = vim.split(vim.trim(out), "\n", { trimempty = true })
  if #lines ~= 2 then
    return false,
      ("git rev-parse --git-common-dir printed %d line(s), expected 2: %s"):format(
        #lines,
        vim.inspect(vim.trim(out):sub(1, 200))
      )
  end
  local git_dir, common = o.key(vim.trim(lines[1])), o.key(vim.trim(lines[2]))
  if not o.same(git_dir, link.gitdir) then
    return false, ("git names another git directory (%s)"):format(git_dir)
  end
  if not o.same(common, link.common) then
    return false, ("git names another common git directory (%s)"):format(common)
  end
  return true, nil
end

return M
