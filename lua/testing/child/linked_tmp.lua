---@module 'testing.child.linked_tmp'
-- @cache-allow env
---@brief `testing run --linked-tmp`: every temp folder of the run is reached through a link, and every child proves it.
---@description
--- Neovim resolves the folder of a buffer name, `tempname()` and `$TMPDIR` keep the spelling they were given. Code that
--- compares the two is right on a machine whose temp folder is a plain folder and wrong where it is reached through a
--- link (macOS: `/tmp`, `/var`; a home on another disk; a Windows junction). This mode gives a whole suite such a
--- machine:
---
---   <pair>/r   the real folder
---   <pair>/l   a link to it (Windows: a junction, which needs no privilege); the children's sandboxes go below it
---   <pair>/p   the proofs, one file per started child and one per child that looked
---
--- THE PROOF. A run whose children did not go through the link checked nothing, so it must never look green. Whoever
--- starts a child (`testing.child.spawn`: a spec file, a listing, a pool member, an RPC editor, also inside a child)
--- writes `<id>.want` first; the child writes `<id>.have` when it boots, before the project's minit and any spec, with
--- what its own `tempname()` says. A `.want` without a good `.have` is a child without a proof (`Pair:missing`), and
--- the run ends with exit 3 (`testing.run.project`). Only a child that was killed before it was up is let off: it ran
--- nothing (`M.killed`).
---
--- The pair travels in the environment (`M.ENV`; the prefix `TESTING_OUTER_` is one `testing.child.env` passes on), so
--- the children of children take part without knowing about it. Without that variable nothing here does anything.
---
--- The pair lies below `/tmp` on POSIX: a Unix socket path is short (`testing.child.SOCKET_BASE_MAX`), and the way to
--- the sandbox grows by the pair. A runner that is itself inside a sandbox (a spec) stays in the outermost one.
---
--- `@cache-allow env`: the variables read here name the pair of a run and its temp folder. That there IS a pair is a line
--- of every key (`#linked_tmp=true`, `testing.run.cached`); what it is called decides no result.

local testing_paths = require("testing.paths")

local M = {}

---The variable that names the pair.
M.ENV = "TESTING_OUTER_LINKED_TMP"

---The variable that names the child to itself (the id of its proof).
M.ENV_CHILD = "TESTING_OUTER_LINKED_CHILD"

---The variables a runner whose own temp folder goes through the link gets (Windows reads TEMP and TMP).
M.TMP_VARS = { "TMPDIR", "TEMP", "TMP" }

---@return boolean
local function on_windows()
  return package.config:sub(1, 1) == "\\"
end

---@param s string
---@return string
local function clean(s)
  return (testing_paths.norm(s):gsub("/+$", ""))
end

---@param s string
---@return string
local function native(s)
  return on_windows() and (s:gsub("/", "\\")) or s
end

---The part of `path` below `dir` (`""` for `dir` itself), nil when it is not inside. Windows compares without case.
---@param path string
---@param dir string
---@return string|nil
local function below(path, dir)
  local p, d = path, dir
  if on_windows() then
    p, d = p:lower(), d:lower()
  end
  if p == d then
    return ""
  end
  if p:sub(1, #d + 1) == d .. "/" then
    return path:sub(#dir + 1)
  end
  return nil
end

---@param path string
---@return string|nil
local function real_of(path)
  local real = vim.uv.fs_realpath(path)
  return type(real) == "string" and clean(real) or nil
end

---Run `fn` outside the guards of a spec: the proofs are the runner's own files, no write of the spec.
---@param fn fun(): any, any
---@return any, any
local function unguarded(fn)
  local guard = package.loaded["testing.guard"]
  if type(guard) == "table" and guard.suspended then
    return guard.suspended(fn)
  end
  return fn()
end

---@param path string
---@param data table
---@return boolean ok
---@return string|nil err
local function write_json(path, data)
  local f, err = io.open(path, "wb")
  if not f then
    return false, tostring(err)
  end
  local wrote, werr = f:write(vim.json.encode(data))
  local closed, cerr = f:close()
  if not wrote or not closed then
    return false, tostring(werr or cerr)
  end
  return true, nil
end

---@param path string
---@return table|nil
local function read_json(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  return ok and type(data) == "table" and data or nil
end

---The folders of the pair at `dir`.
---@param dir string
---@return { dir: string, real: string, link: string, proofs: string }
function M.folders(dir)
  dir = clean(dir)
  return { dir = dir, real = dir .. "/r", link = dir .. "/l", proofs = dir .. "/p" }
end

---The pair this process made and has not removed yet (the runner of the mode; nil in its children).
---@type Testing.LinkedTmp.Pair|nil
M.current = nil

---The folder of the pair a child of the run found at its start (`M.prove`).
---@type string|nil
local inherited

---The pair this process belongs to (`M.ENV`), or nil: not a run with `--linked-tmp`. A process that began in one stays
---in it: a spec that cleared the variable must not get children nobody asks for a proof.
---@param environ? table<string, string> default: this process
---@return { dir: string, real: string, link: string, proofs: string }|nil
function M.active(environ)
  local dir
  if environ then
    dir = environ[M.ENV]
  else
    dir = vim.uv.os_getenv(M.ENV) or (M.current and M.current.dir) or inherited
  end
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  return M.folders(dir)
end

---`dir` spelled through the link: a folder that lies in the real one (Windows: `testing.child` takes the long form of a
---base, which resolves the junction) gets the link's spelling, any other one stays as it is.
---@param pair { real: string, link: string }
---@param dir string
---@return string
function M.respell(pair, dir)
  dir = clean(dir)
  if below(dir, pair.link) then
    return dir
  end
  local rest = below(dir, pair.real)
  if not rest then
    local real, root = real_of(dir), real_of(pair.real)
    rest = real and root and below(real, root) or nil
  end
  return rest and (pair.link .. rest) or dir
end

---The folder a sandbox goes below, always through the link except for a base the caller names elsewhere (its child then
---has no proof).
---@param pair { real: string, link: string }
---@param given? string The base the caller names.
---@param parent string The temp folder of this process.
---@param shorten fun(dir: string): string `testing.child.sandbox_base` for the child's name.
---@return string
function M.base(pair, given, parent, shorten)
  if given then
    return M.respell(pair, given)
  end
  local dir = M.respell(pair, parent)
  local rest = below(dir, pair.link)
  if not rest then
    return pair.link -- the runner itself is outside
  end
  local short = shorten(dir)
  if below(short, pair.link) then
    return short
  end
  -- too long, and the short place is /tmp or (the pair is in a sandbox itself) a sandbox around the pair: the outermost
  -- sandbox behind the link, so that a child of a child stays in the one of its parent, else the link
  local outer = rest:match("^(/testing%-child%-[^/]+)/")
  return pair.link .. (outer or "")
end

---Why a child whose variables do name the link has no proof: the editor's own doing, nothing a spec can change.
M.RESOLVED =
  "this Neovim resolves the link in its own temp folder: --linked-tmp cannot check anything with it"

---Is `dir` spelled through the link, and does it lie in the real folder?
---@param pair { real: string, link: string }
---@param dir string An existing folder.
---@return boolean ok
---@return string|nil why
function M.through(pair, dir)
  dir = clean(dir)
  if not below(dir, pair.link) then
    local why = ("its temp folder %s is not below the link %s"):format(dir, pair.link)
    -- Neovim 0.13 on Windows resolves the link when it makes the folder of `tempname()`
    if below(dir, pair.real) and below(clean(vim.uv.os_tmpdir() or ""), pair.link) then
      why = why .. " (" .. M.RESOLVED .. ")"
    end
    return false, why
  end
  local real, root = real_of(dir), real_of(pair.real)
  if not real or not root or not below(real, root) then
    return false, ("its temp folder %s does not lead into %s"):format(dir, pair.real)
  end
  if real == dir then
    return false, ("its temp folder %s is no link"):format(dir)
  end
  return true, nil
end

---The temp folder of this editor: the one `tempname()` hands out names in.
---@return string
local function own_tmp()
  return clean(vim.fs.dirname(vim.fn.tempname()))
end

local seq = 0

---A child of this run is about to start: remember that it owes a proof.
---@param env table<string, string> The environment the child gets.
---@param label string How a message names the child.
---@return string|nil id The value of `M.ENV_CHILD` for the child; nil when the child is not part of such a run.
---@return string|nil err The note could not be written: the child must not start (its proof would never be missed).
function M.expect(env, label)
  local pair = M.active(env)
  if not pair then
    return nil, nil
  end
  seq = seq + 1
  -- the clock: a process id comes back in a long run
  local id = ("%d-%d-%d"):format(vim.uv.os_getpid(), seq, vim.uv.hrtime() % 1000000007)
  local ok, err = unguarded(function()
    return write_json(pair.proofs .. "/" .. id .. ".want", {
      label = label,
      parent = vim.uv.os_getenv(M.ENV_CHILD),
    })
  end)
  if not ok then
    return nil, "--linked-tmp: cannot note the child: " .. tostring(err)
  end
  return id, nil
end

---The child of `M.expect` was never started.
---@param env table<string, string>
---@param id string
function M.drop(env, id)
  local pair = M.active(env)
  if pair then
    unguarded(function()
      return vim.uv.fs_unlink(pair.proofs .. "/" .. id .. ".want")
    end)
  end
end

---The starter is about to kill the child of `M.expect` (a stopped run, a deadline, the end of an RPC editor).
---@param env table<string, string>
---@param id string
---@param how { up: boolean, file: boolean } `up`: it gave a sign of life; `file`: a child that runs a spec file.
function M.killed(env, id, how)
  local pair = M.active(env)
  if pair then
    unguarded(function()
      return write_json(pair.proofs .. "/" .. id .. ".killed", how)
    end)
  end
end

---In a child that boots: look at the own temp folder and leave the proof. Nothing outside such a run.
function M.prove()
  local pair, id = M.active(), vim.uv.os_getenv(M.ENV_CHILD)
  if not pair or not id then
    return
  end
  inherited = pair.dir
  local ok, why = M.through(pair, own_tmp())
  write_json(pair.proofs .. "/" .. id .. ".have", { ok = ok, why = why })
end

---@class Testing.LinkedTmp.Pair
---@field dir string
---@field real string
---@field link string
---@field proofs string
---@field pid integer The process that made the pair: nobody else removes it.
---@field own_ok boolean The temp folder of the runner itself goes through the link (what a spec file in this editor needs).
---@field own_why? string
---@field before table<string, string|false> The variables as they were.
---@field autocmd? integer
---@field closed? boolean
---@field outer? Testing.LinkedTmp.Pair The pair of a run around this one in the same process.
local Pair = {}
Pair.__index = Pair

---Where the pair goes: directly below the outermost sandbox when this process is in one, else `/tmp` (the temp folder
---of a machine can be too long for a socket: macOS), else the temp folder. Windows has no such limit: its temp folder.
---@return string[]
local function places()
  local tmp = clean(vim.uv.os_tmpdir() or "")
  if on_windows() then
    return { real_of(tmp) or tmp }
  end
  local outer = tmp:match("^(.-/testing%-child%-[^/]+)/")
  if outer then
    return { outer }
  end
  return { "/tmp", tmp }
end

---Make the pair and point this process at it. Fails, and leaves nothing behind, where no link can be made: such a run
---would check nothing.
---@param opts? { places?: string[], symlink?: fun(target: string, link: string): boolean|nil, string|nil } for the specs
---@return Testing.LinkedTmp.Pair|nil
---@return string|nil err
function M.start(opts)
  opts = opts or {}
  local uv = vim.uv
  local dir, err
  for _, place in ipairs(opts.places or places()) do
    dir, err = uv.fs_mkdtemp(place .. "/tl-XXXXXX")
    if dir then
      break
    end
  end
  if not dir then
    return nil, "cannot make a folder for the pair: " .. tostring(err)
  end
  local pair = setmetatable(M.folders(dir), Pair) --[[@as Testing.LinkedTmp.Pair]]
  pair.pid = uv.os_getpid()
  pair.before = {}
  local symlink = opts.symlink
    or function(target, link)
      -- a junction (Windows) needs an absolute target and no privilege; elsewhere the flags mean nothing
      return uv.fs_symlink(native(target), native(link), { dir = true, junction = true })
    end
  local ok
  ok, err = uv.fs_mkdir(pair.real, 448)
  if ok then
    ok, err = uv.fs_mkdir(pair.proofs, 448)
  end
  if ok then
    ok, err = symlink(pair.real, pair.link)
    if not ok then
      err = "this machine does not let the runner make a link: " .. tostring(err)
    elseif real_of(pair.link) ~= real_of(pair.real) then
      ok, err = nil, ("%s does not lead to %s"):format(pair.link, pair.real)
    end
  end
  if not ok then
    pair:close()
    return nil, tostring(err)
  end

  for _, name in ipairs(vim.list_extend({ M.ENV, M.ENV_CHILD }, M.TMP_VARS)) do
    pair.before[name] = uv.os_getenv(name) or false
  end
  -- `vim.env`, not `uv.os_setenv`: Neovim 0.11 keeps a copy of a variable it has read, and only its own setter renews it
  vim.env[M.ENV] = pair.dir
  vim.env[M.ENV_CHILD] = nil
  for _, name in ipairs(M.TMP_VARS) do
    if name == "TMPDIR" or on_windows() then
      vim.env[name] = native(pair.link)
    end
  end
  -- Neovim makes its temp folder once: at the start for its server socket, or at the first `tempname()` where
  -- $XDG_RUNTIME_DIR holds the socket. Only in the second case the variable above still decides.
  pair.own_ok, pair.own_why = M.through(pair, own_tmp())

  -- a run that is ended (Ctrl-C, SIGTERM) removes its pair as well; the children go first, they still write below it
  pair.autocmd = vim.api.nvim_create_autocmd("VimLeavePre", {
    callback = function()
      if vim.v.exiting == vim.NIL then
        return
      end
      local child = package.loaded["testing.child"]
      if type(child) == "table" and child.kill_all then
        pcall(child.kill_all)
      end
      pair:close()
    end,
  })
  pair.outer, M.current = M.current, pair
  return pair, nil
end

---The children without a proof, as lines `<child>: <why>` (sorted), and how many proved it. A child its own starter
---killed before it was up ran nothing (`--maxfail` stops the others at their start) and is only counted; so is one whose
---starter was a spec file that was killed itself (that file is red or was not run). One that was up and has no proof is
---missed, however it ended.
---@return string[] missing
---@return integer proven
---@return integer early Killed before they were up.
function Pair:missing()
  local wants, out, proven, early = {}, {}, 0, 0
  local entries = vim.uv.fs_scandir(self.proofs)
  if not entries then
    return { ("the proofs in %s are gone"):format(self.proofs) }, 0, 0
  end
  while true do
    local name = vim.uv.fs_scandir_next(entries)
    if not name then
      break
    end
    local id = name:match("^(.+)%.want$")
    if id then
      wants[id] = read_json(self.proofs .. "/" .. name) or {}
    end
  end
  ---`TESTS/a_spec.lua > an RPC editor`: the way from the runner to the child.
  local function named(id)
    local parts, seen = {}, {}
    while id and wants[id] and not seen[id] do
      seen[id] = true
      table.insert(parts, 1, tostring(wants[id].label or "a child"))
      id = wants[id].parent
    end
    return table.concat(parts, " > ")
  end
  local function died_early(id)
    local own = read_json(self.proofs .. "/" .. id .. ".killed")
    if own and own.up == false then
      return true
    end
    local seen = {}
    id = wants[id].parent
    while id and wants[id] and not seen[id] do
      seen[id] = true
      local killed = read_json(self.proofs .. "/" .. id .. ".killed")
      if killed and killed.file == true then
        return true
      end
      id = wants[id].parent
    end
    return false
  end
  for id in pairs(wants) do
    local have = read_json(self.proofs .. "/" .. id .. ".have")
    if have and have.ok == true then
      proven = proven + 1
    elseif not have and died_early(id) then
      early = early + 1
    else
      out[#out + 1] = ("%s: %s"):format(
        named(id),
        have and tostring(have.why)
          or "it never looked at its temp folder (it ended before it was up)"
      )
    end
  end
  table.sort(out)
  return out, proven, early
end

---Put the environment back and remove the pair, only this one and only from the process that made it. The LINK goes
---first, as a link: nothing below is ever deleted through it, and what the run left in the real folder goes by its own
---name (`delete()` takes a link in there as a link, too).
function Pair:close()
  if self.closed or vim.uv.os_getpid() ~= self.pid then
    return
  end
  self.closed = true
  if M.current == self then
    M.current = self.outer
  end
  if self.autocmd then
    pcall(vim.api.nvim_del_autocmd, self.autocmd)
  end
  for name, value in pairs(self.before) do
    vim.env[name] = value or nil
  end
  local uv = vim.uv
  local stat = uv.fs_lstat(self.link)
  if stat and stat.type == "link" and not uv.fs_unlink(self.link) then
    -- a junction is a folder to some versions of Windows; `rmdir` takes the entry, never what it leads to
    uv.fs_rmdir(self.link)
  end
  for _, dir in ipairs({ self.real, self.proofs }) do
    -- a child that was just killed may still have written a file after the folder was read
    for attempt = 1, 5 do
      local there = uv.fs_lstat(dir)
      if not there or there.type ~= "directory" or vim.fn.delete(dir, "rf") == 0 then
        break
      end
      if attempt < 5 then
        uv.sleep(20 * attempt)
      end
    end
  end
  uv.fs_rmdir(self.dir)
end

return M
