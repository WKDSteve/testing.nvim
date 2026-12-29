---@module 'testing.ci.snapshot'
-- handrolled-ok: the age of a leftover snapshot directory, not a clock subtraction of a measurement
---@brief The snapshot of one commit: a detached `git worktree` outside the repository, for `testing ci commit`.
---@description
--- `create(root, rev)` checks the commit out with `git worktree add --detach` into a directory of its own below the
--- state directory (`<state>/testing/snap/<sha8>-<random>/tree`, with a throwaway state directory beside it; on Windows
--- below the temp directory instead, `M.in_temp`; the environment variable `TESTING_SNAPSHOT_DIR` puts the base
--- elsewhere, `M.base`). Only
--- objects are read: the working tree, the index and the branches of the checkout stay as they are, so another session
--- may keep editing, committing and rebasing there while the snapshot is tested. The repository's hooks do not run
--- (an empty `core.hooksPath`), submodules are not checked out.
---
--- `remove(snap)` takes the worktree away again (`git worktree remove --force`, the directory as a fallback); `sweep()`
--- removes the snapshots a crashed run left behind (older than `M.MAX_AGE`) and prunes their entries in `root`.
--- Nothing here raises: a failure is `nil` and a message.

local testing_paths = require("testing.paths")
local M = {}

---Seconds after which a leftover snapshot is swept (a run never takes that long).
M.MAX_AGE = 12 * 3600

---@class Testing.Ci.Snapshot
---@field root string The repository the snapshot belongs to.
---@field sha string The full commit id.
---@field dir string The directory of the snapshot (holds `tree` and `state`).
---@field tree string The worktree: the commit's files.
---@field state string A throwaway state directory for the run on the snapshot.
---@field warm? boolean The warm snapshot of the repository (`M.warm`): it stays, `remove` gives its lock back.
---@field lock? string The lock file of a warm snapshot.

---Replaced by a spec: `vim.system`.
---@type function
M.system = require("testing.start")

---How long a git call may take, in milliseconds; `vim.system` ends it after that with code 124.
M.GIT_LIMIT_MS = 120000

---How long `git worktree add` may take: it writes every file of the commit, and a large checkout (tasks-vault, over
---5000 files) on a loaded machine took longer than the limit of the other calls, which ended it with an empty message.
M.WORKTREE_ADD_LIMIT_MS = 300000

---The code of a call that was ended at its limit (`vim.system`).
local TIMED_OUT = 124

---Run git. A call that was ended at its limit gives code 124 and says so on `stderr` when git itself said nothing.
---`wait` returns nil when the program is killed but a process it started keeps its pipes open: a timeout as well (a
---`tostring` of it ended checks as `INFRA nil`, 2026-12-16).
---@param argv string[]
---@param cwd string
---@param limit_ms? integer Default `M.GIT_LIMIT_MS`.
---@return integer code
---@return string stdout
---@return string stderr
function M.git(argv, cwd, limit_ms)
  local ok, res = pcall(function()
    return M.system(vim.list_extend({ "git" }, argv), { cwd = cwd, text = true })
      :wait(limit_ms or M.GIT_LIMIT_MS)
  end)
  if not ok then
    return 127, "", tostring(res)
  end
  local code = res and (res.code or 1) or TIMED_OUT
  local err = res and res.stderr or ""
  if code == TIMED_OUT and vim.trim(err) == "" then
    err = ("timed out after %d s (exit %d)"):format(
      math.floor((limit_ms or M.GIT_LIMIT_MS) / 1000),
      TIMED_OUT
    )
  end
  return code, res and res.stdout or "", err
end
local git = M.git

---What a failed `git worktree add` says: the exit code, a timeout as such (`M.git` names it; an empty message read
---as "git worktree add a3b0cb0bbf10:", UNCLASSIFIED, 2026-12-07), and stdout when stderr is empty.
---@param sha string
---@param code integer
---@param out string
---@param err string
---@return string
local function add_failed(sha, code, out, err)
  local why = vim.trim(err)
  if why == "" then
    why = vim.trim(out)
  end
  local head = ("exit %d"):format(code)
  if code == TIMED_OUT then
    local said = ("timed out after %d s (exit %d)"):format(
      math.floor(M.WORKTREE_ADD_LIMIT_MS / 1000),
      TIMED_OUT
    )
    head, why = said, why ~= said and why or ""
  end
  return ("git worktree add %s: %s%s"):format(
    sha:sub(1, 12),
    head,
    why ~= "" and (": " .. why) or ""
  )
end

---Replaced by a spec: whether snapshots go below the temp directory instead of the state directory (Windows). The
---state directory is below `AppData`, and a packaged app (MSIX, such as the Claude desktop app) writes there into a
---private copy of its own that WSL and a container engine cannot see: a container spec of the snapshot then fails
---with "no such file or directory". The temp directory is not redirected. Elsewhere the state directory stays (the
---podman machine of macOS mounts `/Users`, not the temp directory below `/var/folders`).
---@type boolean
M.in_temp = require("testing.platform").is_windows()

---Replaced by a spec: the temp directory.
---@type fun(): string
M.temp_dir = vim.uv.os_tmpdir

---The environment variable that names the base of all snapshots, for a machine whose default lies on a small or full
---disk (`%TEMP%` on the system drive C:, 2026-12-12). WSL and a container engine must see it: not below `AppData`
---(`M.in_temp`).
M.ENV = "TESTING_SNAPSHOT_DIR"

---Replaced by a spec: the value of `M.ENV`. Read by its literal name: the cache key of a spec finds the variables a
---loaded file reads only by name, and a computed one makes every spec that loads this file uncacheable.
---@type fun(): string|nil
M.env_dir = function()
  return vim.env.TESTING_SNAPSHOT_DIR
end

---The base set by `M.ENV`, absolute and normalized; nil when it is not set.
---@return string|nil
function M.configured()
  local dir = M.env_dir()
  if type(dir) ~= "string" or vim.trim(dir) == "" then
    return nil
  end
  return testing_paths.root(vim.trim(dir))
end

---The base directory of all snapshots: the directory `M.ENV` names when it is set, else `<temp>/testing/snap` on
---Windows and `<state>/testing/snap` elsewhere.
---@param opts? { state_dir?: string }
---@return string
function M.base(opts)
  local set = M.configured()
  if set then
    return set
  end
  local dir = M.in_temp and M.temp_dir() or (opts and opts.state_dir) or vim.fn.stdpath("state")
  return testing_paths.norm(dir) .. "/testing/snap"
end

---A revision as the command line may name it: no leading `-` (an option to git), no blank, no shell character.
---@param rev string
---@return boolean
function M.valid_rev(rev)
  return type(rev) == "string"
    and rev ~= ""
    and #rev <= 200
    and rev:sub(1, 1) ~= "-"
    and not rev:find("[%s%c;&|`$<>\"'\\]")
end

---The suffixes `<rev>@{...}` that lose their braces on the way in (`M.unbrace`).
local BRACED = { u = true, upstream = true, push = true }

---Replaced by a spec: where `M.unbrace` says what it did.
---@type fun(s: string)
M.note = function(s)
  io.stderr:write(s .. "\n")
end

---`rev` as it was meant when its braces were lost: `@upstream`, `main@u` or `@push` that do not name a commit are read
---as `@{upstream}`, `main@{u}`, `@{push}`. Git Bash (`bash.exe`) started by a program that is not itself an MSYS
---program (node's `execFileSync`, Python, PowerShell) expands the braces of its own arguments like a glob before the
---script runs, so `scripts/test.sh ci commit --base=@{upstream}` arrived as `--base=@upstream` (`MSYS=noglob` keeps
---them). Anything else, and a branch that really is called `@upstream`, stays as given.
---@param root string
---@param rev string
---@return string
function M.unbrace(root, rev)
  local before, word = rev:match("^(.-)@(%a+)$")
  if not (before and BRACED[word]) or before:find("[{}]") then
    return rev
  end
  if git({ "rev-parse", "--verify", "--quiet", rev .. "^{commit}" }, root) == 0 then
    return rev
  end
  local meant = ("%s@{%s}"):format(before, word)
  M.note(
    ("testing: note: %s read as %s (the braces were lost: Git Bash started by a program that is not an MSYS one "):format(
      rev,
      meant
    ) .. "expands them in its arguments; MSYS=noglob keeps them)"
  )
  return meant
end

---The full commit id of `rev` in `root`.
---@param root string
---@param rev string
---@return string|nil sha
---@return string|nil problem
function M.resolve(root, rev)
  if not M.valid_rev(rev) then
    return nil, ("not a revision: %q"):format(rev)
  end
  rev = M.unbrace(root, rev)
  local code, out, err = git({ "rev-parse", "--verify", "--quiet", rev .. "^{commit}" }, root)
  local sha = vim.trim(out)
  if code == TIMED_OUT then
    return nil, ("git rev-parse %s: %s"):format(rev, vim.trim(err))
  end
  if code ~= 0 or not sha:match("^%x+$") then
    return nil, ("unknown revision %s%s"):format(rev, err ~= "" and (": " .. vim.trim(err)) or "")
  end
  return sha
end

---The first parent of a commit, nil for a root commit. A git that was ended at its limit is no root commit: it gives
---the problem as well.
---@param root string
---@param sha string
---@return string|nil parent
---@return string|nil problem
function M.parent(root, sha)
  local code, out, err = git({ "rev-parse", "--verify", "--quiet", sha .. "^1^{commit}" }, root)
  if code == TIMED_OUT then
    return nil, ("git rev-parse %s^1: %s"):format(sha:sub(1, 12), vim.trim(err))
  end
  local p = vim.trim(out)
  return code == 0 and p:match("^%x+$") and p or nil
end

---The files a commit changes against `base` (all its files for a root commit), slash separated.
---@param root string
---@param sha string
---@param base? string
---@return string[]|nil files
---@return string|nil problem
function M.changed_files(root, sha, base)
  local argv = base and { "diff", "--name-only", "--no-renames", "-z", base, sha }
    or { "ls-tree", "-r", "--name-only", "-z", sha }
  local code, out, err = git(argv, root)
  if code ~= 0 then
    local why = vim.trim(err)
    return nil, ("git %s: %s"):format(argv[1], why ~= "" and why or ("exit %d"):format(code))
  end
  local files = vim.split(out, "\0", { trimempty = true })
  table.sort(files)
  return files
end

---@param n integer
---@return string
local function random_hex(n)
  local t = {}
  for i = 1, n do
    t[i] = ("%x"):format(math.random(0, 15))
  end
  return table.concat(t)
end

---Check the commit `sha` of `root` out into a snapshot of its own.
---@param root string
---@param sha string A full commit id (`resolve`).
---@param opts? { state_dir?: string }
---@return Testing.Ci.Snapshot|nil snap
---@return string|nil problem
function M.create(root, sha, opts)
  if not sha:match("^%x+$") then
    return nil, "not a commit id: " .. tostring(sha)
  end
  math.randomseed(vim.uv.hrtime() % 2 ^ 31)
  local dir = ("%s/%s-%s"):format(M.base(opts), sha:sub(1, 8), random_hex(6))
  local tree, state, hooks = dir .. "/tree", dir .. "/state", dir .. "/no-hooks"
  if vim.fn.mkdir(state, "p") ~= 1 or vim.fn.mkdir(hooks, "p") ~= 1 then
    return nil, "cannot create " .. dir
  end
  local code, out, err = git({
    "-c",
    "core.hooksPath=" .. hooks,
    "worktree",
    "add",
    "--detach",
    "--quiet",
    tree,
    sha,
  }, root, M.WORKTREE_ADD_LIMIT_MS)
  if code ~= 0 then
    vim.fn.delete(dir, "rf")
    return nil, add_failed(sha, code, out, err)
  end
  return { root = root, sha = sha, dir = dir, tree = tree, state = state }
end

---Seconds after which an unused warm snapshot is swept.
M.WARM_MAX_AGE = 7 * 24 * 3600

---Note the checkout a warm snapshot belongs to (`<dir>/root`): its key is a hash of the path and cannot be read
---back, and the `.git` file of its tree names only the shared repository, not the worktree it was made for.
---@param dir string The warm snapshot's directory.
---@param root string
function M.note_root(dir, root)
  pcall(
    require("lib.nvim.fs.write.atomic"),
    dir .. "/root",
    testing_paths.norm(root) .. "\n",
    { mkdirp = true }
  )
end

---The checkout a warm snapshot belongs to (`M.note_root`); nil for one made before roots were noted.
---@param dir string
---@return string|nil
function M.root_of(dir)
  local text = require("lib.nvim.fs.read")(dir .. "/root")
  -- the line end only: a blank may be the end of the folder's name
  local root = text and text:gsub("\n$", "") or ""
  return root ~= "" and root or nil
end

---Replaced by a spec: the free bytes of the file system that holds `path`, nil when it cannot be told.
---@param path string
---@return integer|nil
M.free_bytes = function(path)
  local ok, st = pcall(vim.uv.fs_statfs, path)
  if not ok or type(st) ~= "table" or not st.bavail or not st.bsize then
    return nil
  end
  return st.bavail * st.bsize
end

---The free space a check needs below the snapshot base before it starts: a snapshot of a large repository takes about
---100 MB, a build in it more, and a full disk ended checks inside the linker (os error 112, 2026-12-08) instead of
---before them.
M.MIN_FREE_BYTES = 2 * 1024 * 1024 * 1024

---Why no check should start for lack of space below the snapshot base, nil when there is enough (or the system cannot
---tell).
---@param opts? { state_dir?: string }
---@return string|nil
function M.space_problem(opts)
  local base = M.base(opts)
  vim.fn.mkdir(base, "p")
  local free = M.free_bytes(base)
  if not free or free >= M.MIN_FREE_BYTES then
    return nil
  end
  local example = require("testing.platform").is_windows() and "<drive>:/testing-snap"
    or "/<disk>/testing-snap"
  return (
    "only %d MB free below %s (needs %d MB): set %s to a directory on a disk with room (for example %s=%s; WSL "
    .. "and containers must see it: not below AppData), remove old snapshots there or free the disk"
  ):format(
    math.floor(free / 1024 / 1024),
    base,
    math.floor(M.MIN_FREE_BYTES / 1024 / 1024),
    M.ENV,
    M.ENV,
    example
  )
end

---The directory of the warm snapshot of a repository (one per repository, its key from the path).
---@param root string
---@param opts? { state_dir?: string }
---@return string dir
---@return string lock
function M.warm_dir(root, opts)
  local key = vim.fn.sha256(testing_paths.norm(root)):sub(1, 12)
  local dir = ("%s/warm-%s"):format(M.base(opts), key)
  return dir, dir .. ".lock"
end

---Is the process alive? (Another user's process answers EPERM: alive.)
---@param pid integer
---@return boolean
local function alive(pid)
  local ok, err = vim.uv.kill(pid, 0)
  return ok == 0 or (type(err) == "string" and err:find("EPERM", 1, true) ~= nil)
end

---Seconds a lock without a readable pid counts as held: the exclusive open and the write of the pid are two steps, and
---on a loaded machine (a virus scan of the new file) the lock is empty for a while. Only a lock that stayed without a
---pid this long is a crash's leftover.
M.LOCK_EMPTY_GRACE_S = 60

---Does a live run hold the lock? A lock whose pid cannot be read yet is held while it is young (`LOCK_EMPTY_GRACE_S`):
---taking it over then put two runs into one tree, and the first saw "HEAD moved during the run".
---@param lock string
---@return boolean
local function lock_held(lock)
  local okd, doc = pcall(vim.json.decode, require("lib.nvim.fs.read")(lock) or "")
  local pid = okd and type(doc) == "table" and tonumber(doc.pid) or nil
  if pid then
    return alive(pid)
  end
  local st = vim.uv.fs_stat(lock)
  return st ~= nil and os.time() - st.mtime.sec <= M.LOCK_EMPTY_GRACE_S
end

---Take the lock of a warm snapshot; a lock whose process is gone is taken over.
---@param lock string
---@return boolean
local function take_lock(lock)
  local create = require("lib.nvim.fs.create_exclusive")
  local body = vim.json.encode({ pid = vim.uv.os_getpid(), started = os.time() })
  if create(lock, body) then
    return true
  end
  if lock_held(lock) then
    return false
  end
  -- a dead holder's lock: only the run that makes the takeover mark may remove it, so two runs that both saw the dead
  -- lock cannot remove each other's new one (that would put two runs into one tree); the other one takes a fresh
  -- snapshot. A mark left by a crash in these few lines is older than a minute and is removed.
  local mark = lock .. ".takeover"
  local st = vim.uv.fs_stat(mark)
  if st and os.time() - st.mtime.sec > 60 then
    os.remove(mark)
  end
  if not create(mark, body) then
    return false
  end
  -- read again under the mark: another run may have taken it over just before
  local taken = false
  if not lock_held(lock) then
    os.remove(lock)
    taken = create(lock, body) and true or false
  end
  os.remove(mark)
  return taken
end

---Check the commit `sha` out into the WARM snapshot of `root`: one worktree per repository that stays between runs and
---is moved to the next commit with `checkout --force --detach` and `clean -ffdx`, so only the files that differ are
---written. A fresh worktree writes every file of the commit, and on Windows the first read of each new file is what costs
---(tasks-vault, 7863 files: the gate took 24.5 s on a fresh worktree and 2.8 s on the second run; a whole run of
---`ci --snapshot` 36 s). The content is the commit's exactly, as with `create`; the throwaway state is emptied each
---time.
---nil while another run holds the warm snapshot (the caller takes a fresh one) or when it cannot be made.
---@param root string
---@param sha string A full commit id.
---@param opts? { state_dir?: string }
---@return Testing.Ci.Snapshot|nil snap `warm = true`, `lock`: `remove` only gives the lock back
---@return string|nil problem
function M.warm(root, sha, opts)
  if not sha:match("^%x+$") then
    return nil, "not a commit id: " .. tostring(sha)
  end
  local dir, lock = M.warm_dir(root, opts)
  if vim.fn.mkdir(M.base(opts), "p") == 0 and vim.fn.isdirectory(M.base(opts)) ~= 1 then
    return nil, "cannot create " .. M.base(opts)
  end
  if not take_lock(lock) then
    return nil, "the warm snapshot is in use"
  end
  local tree, state, hooks = dir .. "/tree", dir .. "/state", dir .. "/no-hooks"
  local function fail(why)
    os.remove(lock)
    return nil, why
  end
  vim.fn.mkdir(hooks, "p")
  local moved = false
  if vim.fn.isdirectory(tree .. "/.git") == 1 or vim.fn.filereadable(tree .. "/.git") == 1 then
    local c1 = git(
      { "-c", "core.hooksPath=" .. hooks, "checkout", "--force", "--detach", "--quiet", sha },
      tree
    )
    local c2 = c1 == 0 and git({ "clean", "-ffdxq" }, tree) or 1
    moved = c1 == 0 and c2 == 0
    if not moved then
      -- a broken warm tree: start it again
      git({ "worktree", "remove", "--force", tree }, root)
      vim.fn.delete(tree, "rf")
      git({ "worktree", "prune" }, root)
    end
  end
  if not moved then
    local code, out, err = git({
      "-c",
      "core.hooksPath=" .. hooks,
      "worktree",
      "add",
      "--detach",
      "--quiet",
      "--force",
      tree,
      sha,
    }, root, M.WORKTREE_ADD_LIMIT_MS)
    if code ~= 0 then
      vim.fn.delete(tree, "rf")
      return fail(add_failed(sha, code, out, err))
    end
  end
  vim.fn.delete(state, "rf")
  if vim.fn.mkdir(state, "p") ~= 1 then
    return fail("cannot create " .. state)
  end
  -- its checkout for `sweep` (gone: the snapshot goes at once), its age (the directory's time is the last use)
  M.note_root(dir, root)
  pcall(vim.uv.fs_utime, dir, os.time(), os.time())
  return {
    root = root,
    sha = sha,
    dir = dir,
    tree = tree,
    state = state,
    warm = true,
    lock = lock,
  }
end

---Take a snapshot away: its worktree entry in the repository and its directory. A warm snapshot stays: only its lock
---is given back.
---@param snap Testing.Ci.Snapshot
---@return boolean ok
---@return string|nil problem
function M.remove(snap)
  if snap.warm then
    os.remove(snap.lock)
    return true
  end
  local code, _, err = git({ "worktree", "remove", "--force", snap.tree }, snap.root)
  vim.fn.delete(snap.dir, "rf")
  if code ~= 0 then
    -- the directory is gone now: prune takes the entry that pointed at it
    git({ "worktree", "prune" }, snap.root)
  end
  if vim.fn.isdirectory(snap.dir) == 1 then
    return false, ("cannot remove %s: %s"):format(snap.dir, vim.trim(err))
  end
  return true
end

---The shared repository of a warm snapshot's tree, from the `.git` file of the tree (`<git dir>/worktrees/<name>`),
---whose checkout may be another than the one swept from. Read before the tree is deleted: `git worktree prune` takes
---only entries whose folder is gone, so it runs after the delete (review of d2cad20).
---@param tree string
---@return string|nil common
local function owner_git_dir(tree)
  local text = require("lib.nvim.fs.read")(tree .. "/.git") or ""
  local gitdir = vim.trim(text):match("^gitdir:%s*(.+)$")
  local common = gitdir and testing_paths.norm(gitdir):match("^(.*)/worktrees/[^/]+$")
  return common and vim.fn.isdirectory(common) == 1 and common or nil
end

---Remove the snapshots older than `M.MAX_AGE` (a crashed run's) and prune the entries they left in `root`. Every
---snapshot below the base is looked at, not only those of `root`. A warm snapshot no run holds goes when its checkout
---(`M.note_root`) is gone, at once: short-lived worktrees (one per vault write) left one each, swept only after a week,
---250 of them filled the disk (24 GB, 2026-12-08); else when nobody used it for `M.WARM_MAX_AGE`. A warm snapshot is
---deleted only under its own lock (`take_lock`), and its age is read again there: deleting a large tree takes seconds,
---and a run that starts meanwhile must not check out into it.
---@param root string
---@param opts? { state_dir?: string, now?: integer }
---@return integer removed
function M.sweep(root, opts)
  local base = M.base(opts)
  local now = (opts and opts.now) or os.time()
  local removed = 0
  local ok_dir, iter = pcall(testing_paths.dir, base)
  if not ok_dir then
    return 0
  end
  for name, kind in iter do
    if kind == "directory" and name:match("^%x+%-%x+$") then
      local st = vim.uv.fs_stat(base .. "/" .. name)
      if st and now - st.mtime.sec > M.MAX_AGE then
        vim.fn.delete(base .. "/" .. name, "rf")
        removed = removed + 1
      end
    elseif kind == "directory" and name:match("^warm%-%x+$") then
      local dir = base .. "/" .. name
      local lock = dir .. ".lock"
      local owner = M.root_of(dir)
      local orphan = owner ~= nil and vim.fn.isdirectory(owner) ~= 1
      local function expired()
        local st = vim.uv.fs_stat(dir)
        return st ~= nil and (orphan or now - st.mtime.sec > M.WARM_MAX_AGE)
      end
      -- not taken: a run holds it
      if expired() and take_lock(lock) then
        -- again: a run may have used it and given the lock back since the look above
        if expired() then
          local common = owner_git_dir(dir .. "/tree")
          vim.fn.delete(dir, "rf")
          if vim.fn.isdirectory(dir) ~= 1 then
            removed = removed + 1
            if common then
              git({ "--git-dir=" .. common, "worktree", "prune" }, vim.fs.dirname(common))
            end
          end
        end
        os.remove(lock)
      end
    end
  end
  if removed > 0 then
    git({ "worktree", "prune" }, root)
  end
  return removed
end

return M
