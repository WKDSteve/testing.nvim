-- @cache-env TESTING_WSL_DISTRO
---@module 'testing.pty'
---@brief Tier 2.5: a command in a real terminal (tmux in WSL, or tmux on Linux), its screen and its raw byte stream.
---@description
--- `open()` starts a detached tmux session of a fixed size running a command. `send()` types keys into it,
--- `screen()` is `tmux capture-pane -p -e` (the grid with its escape sequences) and `raw()` is everything the
--- program wrote to the terminal, recorded with `pipe-pane` (the OSC-1337 images of images.nvim, kitty graphics,
--- title sequences). Nothing is compared to a pixel image: what is checked is the byte stream.
---
--- Every session has a tmux server of its own, on a socket in a fresh private folder and without a configuration file:
--- the user's server, its sessions and `~/.tmux.conf` are never touched, also where `$TMUX` is set. A program in the
--- session that calls tmux itself (fzf-tmux) finds this server through the `$TMUX` tmux gives it. `close()` ends the
--- server and the programs in it; one still open when this editor ends, however it does, is ended then
--- (`testing.pty_watch`; through WSL only the server, and only when this editor leaves in order).
---
--- Every call is an argument vector, never a shell string. On Windows tmux runs in WSL (`wsl [-d <distro>] --exec
--- tmux ...`, the distro from `$TESTING_WSL_DISTRO` or `opts.distro`); on Linux it runs directly. The process
--- runner is injectable (`opts.run(argv, stdin) -> { code, stdout, stderr }`) for specs.

local M = {}

---@class Testing.Pty.Result
---@field code integer
---@field stdout string
---@field stderr string

---@class Testing.Pty.Opts
---@field distro? string WSL distribution (default: `$TESTING_WSL_DISTRO`, else the default one).
---@field run? fun(argv: string[], stdin: string|nil, binary: boolean|nil): Testing.Pty.Result
---@field cols? integer Default 100.
---@field rows? integer Default 30.
---@field timeout_ms? integer Per tmux call (default 15000).

---The words that run a program on the host of tmux: `wsl [-d <distro>] --exec` on Windows (no shell: the words stay as they are), nothing on Linux.
---@param opts Testing.Pty.Opts
---@return string[]
local function host(opts)
  if not require("testing.platform").is_windows() then
    return {}
  end
  local distro = opts.distro or vim.uv.os_getenv("TESTING_WSL_DISTRO")
  local argv = { "wsl" }
  if distro and distro ~= "" then
    vim.list_extend(argv, { "-d", distro })
  end
  argv[#argv + 1] = "--exec"
  return argv
end

---@param opts Testing.Pty.Opts
---@return string[] prefix
local function prefix(opts)
  local argv = host(opts)
  argv[#argv + 1] = "tmux"
  return argv
end

---@param opts Testing.Pty.Opts
---@return fun(argv: string[], stdin: string|nil, binary: boolean|nil): Testing.Pty.Result
local function runner(opts)
  if opts.run then
    return opts.run
  end
  return function(argv, stdin, binary)
    -- `text` turns CRLF into LF (on Windows); the raw stream of a terminal is full of CRLF and must stay as it is
    local done = require("testing.start")(argv, { text = not binary, stdin = stdin }):wait(
      opts.timeout_ms or 15000
    )
    return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
  end
end

---A tmux session, the only one of its server.
---@class Testing.Pty.Session
---@field name string
---@field dir string Private folder of the socket, on the host of tmux.
---@field socket string
---@field closed boolean
---@field watch? Testing.PtyWatch Not through WSL.
---@field raw_path string File of the recording, on the host of tmux.
---@field _opts Testing.Pty.Opts
local Session = {}
Session.__index = Session

---@param self Testing.Pty.Session
---@param args string[]
---@param stdin? string
---@return Testing.Pty.Result
local function tmux(self, args, stdin)
  local argv = prefix(self._opts)
  -- `-S` goes before `$TMUX` and `$TMUX_TMPDIR`
  vim.list_extend(argv, { "-S", self.socket })
  vim.list_extend(argv, args)
  return runner(self._opts)(argv, stdin)
end

---Is tmux usable here (WSL with tmux on Windows)? Starts one short process.
---@param opts? Testing.Pty.Opts
---@return boolean ok, string reason
function M.available(opts)
  opts = opts or {}
  local argv = prefix(opts)
  argv[#argv + 1] = "-V"
  local ok, res = pcall(runner(opts), argv)
  if not ok or res.code ~= 0 then
    return false, "tmux is not available (WSL with tmux, or tmux on Linux)"
  end
  return true, (select(1, (res.stdout or ""):gsub("%s+$", "")))
end

---A private folder on the host of tmux (`mktemp` in the distribution on Windows).
---@param opts Testing.Pty.Opts
---@return string|nil dir
---@return string|nil err
local function private_dir(opts)
  local argv = host(opts)
  if #argv == 0 then
    return require("testing.sheet.pty_tmux").private_dir()
  end
  vim.list_extend(argv, { "mktemp", "-d", "/tmp/testing-tmux-XXXXXX" })
  local res = runner(opts)(argv)
  local dir = res.stdout:match("^(/tmp/testing%-tmux%-%w+)%s*$")
  if res.code ~= 0 or not dir then
    return nil, "mktemp failed: " .. res.stderr
  end
  return dir
end

local counter = 0

---Sessions not closed yet, by name.
---@type table<string, Testing.Pty.Session>
local open_sessions = {}
local leave_autocmd ---@type integer|nil

---A server of its own is seen by nobody: what a failed spec left open ends with this editor. The autocmd is there only
---while a session is open (a spec that closed its sessions leaves nothing behind).
local function watch_leave()
  if next(open_sessions) == nil then
    if leave_autocmd then
      vim.api.nvim_del_autocmd(leave_autocmd)
      leave_autocmd = nil
    end
  elseif not leave_autocmd then
    leave_autocmd = vim.api.nvim_create_autocmd("VimLeavePre", {
      desc = "testing.pty: end the tmux servers still open",
      callback = function()
        leave_autocmd = nil
        for _, s in pairs(vim.tbl_extend("force", {}, open_sessions)) do
          pcall(s.close, s)
        end
      end,
    })
  end
end

---Start `argv` in a new detached session on a server of its own. The raw stream is recorded from the first byte.
---@param command string[] The program and its arguments (run by tmux through `sh -c` with each word quoted).
---@param opts? Testing.Pty.Opts
---@return Testing.Pty.Session|nil session, string|nil err
function M.open(command, opts)
  opts = opts or {}
  counter = counter + 1
  local dir, derr = private_dir(opts)
  if not dir then
    return nil, "no folder for the socket of tmux: " .. tostring(derr)
  end
  local self = setmetatable({
    name = ("testing-pty-%d-%d"):format(vim.uv.os_getpid(), counter),
    dir = dir,
    socket = dir .. "/s",
    closed = false,
    _opts = opts,
  }, Session)
  -- on this machine the recording lives in this editor's temp folder (a spec may write there, its guard allows it);
  -- through WSL in the private folder
  self.raw_path = #host(opts) == 0 and (vim.fn.tempname() .. "-" .. self.name .. ".raw")
    or (dir .. "/raw")
  open_sessions[self.name] = self
  watch_leave()
  if #host(opts) == 0 and not opts.run then
    self.watch = require("testing.pty_watch").start(self.socket, self.dir)
  end
  local quoted = {}
  for _, word in ipairs(command) do
    quoted[#quoted + 1] = "'" .. word:gsub("'", "'" .. string.char(92) .. "''") .. "'"
  end
  -- Hold the program until the recorder is attached: `read` waits for the line `go` sent after pipe-pane.
  local script = ("read _; exec %s"):format(table.concat(quoted, " "))
  local res = tmux(self, {
    "-f",
    "/dev/null",
    "new-session",
    "-d",
    "-s",
    self.name,
    "-x",
    tostring(opts.cols or 100),
    "-y",
    tostring(opts.rows or 30),
    "sh",
    "-c",
    script,
  })
  if res.code ~= 0 then
    self:close()
    return nil, "tmux new-session failed: " .. res.stderr
  end
  res = tmux(self, { "pipe-pane", "-t", self.name, "-o", "cat >> '" .. self.raw_path .. "'" })
  if res.code ~= 0 then
    self:close()
    return nil, "tmux pipe-pane failed: " .. res.stderr
  end
  tmux(self, { "send-keys", "-t", self.name, "Enter" })
  return self
end

---Type keys (tmux key names: `Enter`, `M-n`, `C-c`; a literal text with `opts.literal`).
---@param keys string[]
---@param literal? boolean
---@return boolean ok, string|nil err
function Session:send(keys, literal)
  local args = { "send-keys", "-t", self.name }
  if literal then
    args[#args + 1] = "-l"
  end
  vim.list_extend(args, keys)
  local res = tmux(self, args)
  return res.code == 0, res.code ~= 0 and res.stderr or nil
end

---The screen grid with its escape sequences (`capture-pane -p -e`).
---@return string
function Session:screen()
  return tmux(self, { "capture-pane", "-p", "-e", "-t", self.name }).stdout
end

---Everything the program wrote to the terminal so far.
---@return string
function Session:raw()
  local argv = host(self._opts)
  vim.list_extend(argv, { "cat", self.raw_path })
  return runner(self._opts)(argv, nil, true).stdout
end

---Wait until the screen or the raw stream holds `needle` (plain text).
---@param needle string
---@param timeout_ms? integer
---@param what? "screen"|"raw"
---@return boolean found
function Session:wait_for(needle, timeout_ms, what)
  local deadline = vim.uv.hrtime() + (timeout_ms or 5000) * 1e6
  repeat
    local text = what == "raw" and self:raw() or self:screen()
    if text:find(needle, 1, true) then
      return true
    end
    vim.wait(100)
  until vim.uv.hrtime() > deadline
  return false
end

---End the server with its session, remove its folder and the recording; a second call does nothing.
function Session:close()
  if self.closed then
    return
  end
  self.closed = true
  open_sessions[self.name] = nil
  watch_leave()
  tmux(self, { "kill-server" })
  if self.watch then
    self.watch:stop()
  end
  local argv = host(self._opts)
  if #argv == 0 then
    -- the recording is a file of this machine, in this editor's temp folder: removed without a process (a spec's
    -- process guard blocks an `rm` it was not told about, images.nvim's pty_osc1337_spec on Linux)
    os.remove(self.raw_path)
    vim.fn.delete(self.dir, "rf")
    return
  end
  vim.list_extend(argv, { "rm", "-rf", self.dir })
  runner(self._opts)(argv)
end

return M
