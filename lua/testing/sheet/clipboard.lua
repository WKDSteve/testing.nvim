---@module 'testing.sheet.clipboard'
---@brief The `copy` and `clipboard` steps of a test sheet: the real clipboard of the system, set and read, and given
---back afterwards.
---@description
--- Copy and paste with other programs is no hand run any more: `copy` puts a text (with `html`, `image` besides) on the
--- clipboard the way another program copies it; `clipboard` reads a format (`text`, `html`, `image`) and checks it with
--- `match`, as long as `timeout` allows (a copy may land a moment later).
---
--- It writes the clipboard of the person at the machine, so it runs only where the sheet says so (`clipboard = "real"`)
--- and never on CI (a shared machine whose runs go in parallel). Anything else is a reported skip, never green. Before
--- the first size, but after `requires` and the gate of a live sheet, the session saves what the clipboard holds, and
--- `close` puts it back, after an abort and a time limit too (a killed harness cannot). What was saved lies outside the
--- temp folder of this process (`M.keep_home`) and is deleted only when it is back: else the message names the folder.
---
--- Only one run of this machine holds the clipboard at a time: two at once would save each other's content, and the
--- one that ends last would leave that behind instead of the person's. From `save` to `restore` a lock file beside the
--- saved clipboards says who has it (pid, host, since when). Another run waits `M.LOCK_WAIT_MS` and then fails naming
--- the holder. A lock whose process is gone (a run killed hard) is taken over.
---
--- Windows: one `powershell.exe` per operation, with the constant text of `clipboard.ps1` as its command
--- (`testing.sheet.powershell`). What varies goes through the environment and through files in a folder of the run.
--- Linux: `wl-copy`/`wl-paste` or `xclip`, one format at a time (`testing.sheet.clipboard_linux`). On macOS the step is a
--- reported skip.

local M = {}

M.FORMATS = { "text", "html", "image" }
---How long a `read` waits for its format by default (ms).
M.DEFAULT_WAIT_MS = 5000
---The part of a time limit that is kept for putting the clipboard back (ms): one start of PowerShell took 3 s on a busy
---machine, and a run in a process of its own is killed 2 s after its limit.
M.RESTORE_MS = 8000
---How long a saved clipboard that never came back stays on the disk (days): it may hold a password.
M.KEEP_DAYS = 7
---How long `save` waits for another run to give the clipboard back (ms): half of a case's default limit.
M.LOCK_WAIT_MS = 30000
---A lock nobody can read (its writer was killed between making and writing it) is taken over after this long (s).
M.LOCK_UNREADABLE_S = 10

---@class Testing.Sheet.ClipboardBackend
---@field save fun(dir: string): string|nil Everything the clipboard holds into `dir`; an error or nil.
---@field restore fun(dir: string): string|nil What `save` left in `dir` back into the clipboard.
---@field set fun(what: { text?: string, html?: string, image?: string }): string|nil `html` is the whole CF_HTML,
---`image` the path of a PNG.
---@field read fun(format: "text"|"html"|"image"): string|nil, string|nil The value (the text, the CF_HTML, the size
---`<w>x<h>` of the image), nil when the format is not there; or nil and an error.

---Whether a sheet has a `copy` or a `clipboard` step.
---@param s Testing.Sheet
---@return boolean
function M.uses(s)
  for _, step in ipairs(s.steps or {}) do
    if type(step) == "table" and (step.clipboard ~= nil or step.copy ~= nil) then
      return true
    end
  end
  return false
end

---Why the clipboard steps of a sheet do not run here; nil when they do. The second value is `"ci"` when the reason
---is CI itself (a gate the sheet means to be closed there, `testing sheets run --strict` does not count it).
---@param s Testing.Sheet
---@param opts? { getenv?: (fun(name: string): string|nil), windows?: boolean, linux?: boolean, executable?: (fun(name: string): boolean), backend?: table } `windows` and `linux` stand in for the system (specs).
---@return string|nil why, "ci"|nil kind
function M.gate(s, opts)
  opts = opts or {}
  if s.clipboard ~= "real" then
    return 'a clipboard step writes the real clipboard of this machine: the sheet says clipboard = "real"'
  end
  if require("testing.sheet.session").under_ci(opts.getenv) then
    return "the real clipboard is never used on CI (a shared machine, runs in parallel)", "ci"
  end
  if opts.backend then
    return nil
  end
  local windows = opts.windows
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  local missing
  if windows then
    missing = require("testing.sheet.powershell").missing(true)
  elseif opts.linux or (opts.linux == nil and M.is_linux()) then
    local linux = require("testing.sheet.clipboard_linux")
    local _, why = linux.way(opts)
    missing = why or linux.too_many(s)
  else
    missing = "it is built for Windows and Linux only so far"
  end
  return missing and ("the real clipboard: " .. missing) or nil
end

---@return boolean
function M.is_linux()
  return vim.uv.os_uname().sysname == "Linux"
end

---The whole CF_HTML of a fragment: the header counts bytes of the UTF-8 text (the format of Windows, also what
---browsers and Office read).
---@param fragment string
---@return string
function M.cf_html(fragment)
  local head_fmt =
    "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n"
  local head_len = #head_fmt:format(0, 0, 0, 0)
  local pre = "<html><body>\r\n<!--StartFragment-->"
  local post = "<!--EndFragment-->\r\n</body></html>"
  local start_html = head_len
  local start_frag = start_html + #pre
  local end_frag = start_frag + #fragment
  local end_html = end_frag + #post
  return head_fmt:format(start_html, end_html, start_frag, end_frag) .. pre .. fragment .. post
end

---The fragment of a CF_HTML: by the byte offsets of its header, else between the comments, else all of it.
---@param cf string
---@return string
function M.fragment(cf)
  local s = tonumber(cf:match("StartFragment:%s*(%d+)"))
  local e = tonumber(cf:match("EndFragment:%s*(%d+)"))
  if s and e and s >= 0 and e >= s and e <= #cf then
    return cf:sub(s + 1, e)
  end
  local inner = cf:match("<!%-%-StartFragment%-%->(.*)<!%-%-EndFragment%-%->")
  if inner then
    return inner
  end
  return cf
end

---@param op string
---@param dir string
---@param format? string
---@return integer|nil code, string|nil err
local function ps(op, dir, format)
  return require("testing.sheet.powershell").run("clipboard", {
    TESTING_CLIP_OP = op,
    TESTING_CLIP_DIR = (dir:gsub("/", "\\")),
    TESTING_CLIP_FORMAT = format or "",
  }, op)
end

---@param path string
---@return string|nil
local function read_file(path)
  return (require("lib.nvim.fs.read")(path))
end

---Atomic: the script never sees half of a text.
---@param path string
---@param text string
---@return string|nil err
local function write_file(path, text)
  local ok, err = require("lib.nvim.fs.write.atomic")(path, text)
  return not ok and tostring(err) or nil
end

---The backend of Windows.
---@return Testing.Sheet.ClipboardBackend
function M.windows_backend()
  local B = {}
  function B.save(dir)
    local _, err = ps("save", dir)
    return err
  end
  function B.restore(dir)
    local _, err = ps("restore", dir)
    return err
  end
  function B.set(what)
    local dir = vim.fn.tempname() .. "-clip-set"
    vim.fn.mkdir(dir, "p")
    local werr
    if what.text then
      werr = write_file(dir .. "/text.txt", what.text)
    end
    if not werr and what.html then
      werr = write_file(dir .. "/html.txt", what.html)
    end
    if not werr and what.image then
      if not vim.uv.fs_copyfile(what.image, dir .. "/image.png") then
        werr = "cannot copy " .. what.image
      end
    end
    local err = werr
    if not err then
      local _
      _, err = ps("set", dir)
    end
    vim.fn.delete(dir, "rf")
    return err
  end
  function B.read(format)
    local dir = vim.fn.tempname() .. "-clip-read"
    vim.fn.mkdir(dir, "p")
    local code, err = ps("read", dir, format)
    local value = code == 0 and read_file(dir .. "/out.txt") or nil
    vim.fn.delete(dir, "rf")
    if err then
      return nil, err
    end
    return value
  end
  return B
end

---The backend of this system.
---@return Testing.Sheet.ClipboardBackend
function M.backend()
  if M.is_linux() then
    return require("testing.sheet.clipboard_linux").backend()
  end
  return M.windows_backend()
end

---Where the saved clipboards lie: in the state folder of the user, also while a suite runs with a throwaway one. Not
---below `tempname()`, which Neovim empties when it ends.
---@param getenv? fun(name: string): string|nil
---@param home? string
---@return string
function M.keep_home(getenv, home)
  return require("testing.queue").state_home(getenv, home) .. "/testing/clipboard-kept"
end

---The error of a run that raised, with why the clipboard is not back: nobody sees the result of such a run.
---@param err any
---@param why string|nil `clipboard_error` of the session.
---@return any
function M.with_error(err, why)
  return why and (tostring(err) .. "\n" .. why) or err
end

---The lock file of this machine in `home`. The host is in the name: a state folder on a share holds the locks of
---several machines, and each has a clipboard of its own.
---@param home string
---@return string
function M.lock_path(home)
  return ("%s/lock-%s"):format(home, (vim.uv.os_gethostname():gsub("[^%w._-]", "_")))
end

---Who holds the lock at `path`: nil when nobody does (no file, its process is gone, or it stayed unreadable), else a
---sentence that names the holder, and its pid when it is known.
---@param path string
---@return string|nil holder, integer|nil pid
local function holder_of(path)
  local st = vim.uv.fs_stat(path)
  if not st then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, read_file(path) or "")
  if not ok or type(doc) ~= "table" or type(doc.pid) ~= "number" then
    if os.time() - st.mtime.sec > M.LOCK_UNREADABLE_S then
      return nil
    end
    return "a run that is just taking it"
  end
  if not require("testing.queue").alive(doc.pid, doc.at) then
    return nil
  end
  return ("the run with pid %d on %s, since %s"):format(
    doc.pid,
    tostring(doc.host),
    os.date("%H:%M:%S", doc.at)
  ),
    doc.pid
end

---Remove a lock nobody holds. One waiter at a time (a guard file beside it), and it is judged again inside: a second
---waiter would else delete the lock the first has just made.
---@param path string
local function take_over(path)
  local create = require("lib.nvim.fs.create_exclusive")
  local guard = path .. ".takeover"
  if create(guard, "") then
    if not holder_of(path) then
      pcall(vim.uv.fs_unlink, path)
    end
    pcall(vim.uv.fs_unlink, guard)
    return
  end
  local st = vim.uv.fs_stat(guard)
  if st and os.time() - st.mtime.sec > M.LOCK_UNREADABLE_S then
    pcall(vim.uv.fs_unlink, guard)
  end
end

---@param home string
---@param wait_ms integer
---@return string|nil lock The lock file, nil when it was not got.
---@return string|nil err
local function acquire(home, wait_ms)
  local create = require("lib.nvim.fs.create_exclusive")
  local path = M.lock_path(home)
  local mine = vim.json.encode({
    pid = vim.uv.os_getpid(),
    host = vim.uv.os_gethostname(),
    at = os.time(),
  })
  local deadline = vim.uv.hrtime() + wait_ms * 1e6
  while true do
    local made, err = create(path, mine)
    if made then
      return path
    end
    local holder, pid = holder_of(path)
    if pid == vim.uv.os_getpid() then
      -- waiting would block the very sheet that has to give it back
      return nil, "another sheet of this editor holds it"
    end
    if vim.uv.hrtime() >= deadline then
      return nil,
        holder and ("%s holds it (waited %d s; %s)"):format(holder, wait_ms / 1000, path)
          or ("the lock cannot be made: %s (%s)"):format(tostring(err), path)
    end
    if not holder then
      take_over(path)
    end
    vim.wait(50)
  end
end

---@class Testing.Sheet.Clipboard
---@field lock string|nil The lock file this run holds.
---@field lock_wait_ms integer
---@field backend Testing.Sheet.ClipboardBackend
---@field keep_in string The folder the saved clipboard gets a folder of its own in.
---@field dir string|nil Where the saved clipboard lies until `restore`.
---@field release? fun() Gives the grant of the fs guard back (`hold_open`).
local Clip = {}
Clip.__index = Clip

---@param opts? { backend?: Testing.Sheet.ClipboardBackend, keep_in?: string, lock_wait_ms?: integer } A stand-in
---keeps in the temp folder.
---@return Testing.Sheet.Clipboard
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    backend = opts.backend or M.backend(),
    keep_in = opts.keep_in or (opts.backend and vim.fn.tempname() .. "-clip-kept" or M.keep_home()),
    lock_wait_ms = opts.lock_wait_ms or M.LOCK_WAIT_MS,
  }, Clip)
end

---Delete what earlier runs left in `home` more than `KEEP_DAYS` ago.
---@param home string
local function forget_old(home)
  if not vim.uv.fs_stat(home) then
    return
  end
  for name, kind in require("testing.paths").dir(home) do
    local at = kind == "directory" and tonumber(name:match("^clip%-(%d+)%-%d+%-%d+$"))
    if at and os.time() - at > M.KEEP_DAYS * 86400 then
      vim.fn.delete(home .. "/" .. name, "rf")
    end
  end
end

---Give the lock back, when this run holds it.
function Clip:unlock()
  if self.lock then
    pcall(vim.uv.fs_unlink, self.lock)
    self.lock = nil
  end
  if self.release then
    self.release()
    self.release = nil
  end
end

---A run of a suite is watched by the fs guard, and `keep_home` is in the state folder of the user: this one folder is
---held open from `save` until the clipboard is back. A folder of the caller's own (`keep_in`) is not.
function Clip:hold_open()
  local guard = package.loaded["testing.guard"] --[[@as table|nil]]
  if guard and not self.release and self.keep_in == M.keep_home() then
    self.release = guard.allow_dir(self.keep_in)
  end
end

---Keep what the clipboard holds now. The clipboard is this run's alone from here until `restore`.
---@return string|nil err
function Clip:save()
  self:hold_open()
  forget_old(self.keep_in)
  local dir = ("%s/clip-%d-%d-%d"):format(
    self.keep_in,
    os.time(),
    vim.uv.os_getpid(),
    vim.uv.hrtime() % 1e9
  )
  -- for this user alone
  local made, merr = pcall(vim.fn.mkdir, dir, "p", tonumber("700", 8))
  if not made then
    self:unlock()
    return tostring(merr)
  end
  local lock, lerr = acquire(self.keep_in, self.lock_wait_ms)
  if not lock then
    vim.fn.delete(dir, "rf")
    self:unlock()
    return lerr
  end
  self.lock = lock
  local ran, err = pcall(self.backend.save, dir)
  if not ran or err then
    self:unlock()
    -- the clipboard still holds it all: half of it is worth nothing
    vim.fn.delete(dir, "rf")
    if not ran then
      error(err, 0)
    end
    return err
  end
  self.dir = dir
  return nil
end

---Put back what `save` kept; a second call does nothing. It tries twice (another program may hold the clipboard for a
---moment); when both fail, the folder stays, and the error names it.
---@return string|nil err
function Clip:restore()
  local dir = self.dir
  if not dir then
    return nil
  end
  self.dir = nil
  local why
  for _ = 1, 2 do
    local ran, err = pcall(self.backend.restore, dir)
    if ran and not err then
      vim.fn.delete(dir, "rf")
      self:unlock()
      return nil
    end
    why = tostring(err)
  end
  self:unlock()
  return ("%s; what it held lies in %s (deleted after %d days)"):format(why, dir, M.KEEP_DAYS)
end

---What a read gives for `match`: the text, the fragment of the HTML, the size of the image.
---@param format string
---@param raw string
---@return string
function M.value_of(format, raw)
  if format == "html" then
    return M.fragment(raw)
  end
  if format == "text" then
    -- Windows keeps line ends as CR LF; a sheet writes "\n"
    return (raw:gsub("\r\n", "\n"))
  end
  return raw
end

---Run one `copy` or `clipboard` step.
---@param step Testing.Sheet.Step
---@param root string The project root (an `image` lies below it).
---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return { reason?: string }
function Clip:run(step, root, opts)
  opts = opts or {}
  if step.copy ~= nil then
    local what = { text = step.copy ~= "" and step.copy or nil }
    if step.html then
      what.html = M.cf_html(step.html)
    end
    if step.image then
      what.image = root .. "/" .. step.image
      if vim.fn.filereadable(what.image) ~= 1 then
        return { reason = ("image %s is not a file below the project root"):format(step.image) }
      end
    end
    local err = self.backend.set(what)
    return { reason = err and ("copy: " .. err) or nil }
  end
  -- not a copy step: a clipboard step (the session sends only these two here)
  local format = assert(step.clipboard, "a copy or a clipboard step")
  local limit = step.timeout or M.DEFAULT_WAIT_MS
  local now = opts.now or function()
    return vim.uv.hrtime() / 1e6
  end
  local sleep = opts.sleep or function(ms)
    vim.wait(ms)
  end
  local start = now()
  local last
  while true do
    local raw, err = self.backend.read(format)
    if err then
      return { reason = "read: " .. err }
    end
    if raw and raw ~= "" then
      last = M.value_of(format, raw)
      if not step.match or last:find(step.match) then
        return {}
      end
    end
    if now() - start >= limit then
      break
    end
    sleep(100)
  end
  if last == nil then
    return { reason = ("the clipboard holds no %s (waited %d ms)"):format(format, limit) }
  end
  ---One line: control characters written out, long text cut.
  local function line(t)
    t = t:gsub("\n", "\\n"):gsub("%c", " ")
    if vim.fn.strchars(t) > 120 then
      t = vim.fn.strcharpart(t, 0, 117) .. "..."
    end
    return t
  end
  return {
    reason = ('the %s of the clipboard does not match "%s": %s'):format(
      format,
      line(step.match),
      line(last)
    ),
  }
end

return M
