---@module 'testing.sheet.pty_tmux'
---@brief A tmux of its own around the terminal UI of a pty sheet (`tmux = { allow_passthrough = true }`).
---@description
--- `open` starts a tmux server on a socket in a fresh private folder, with a configuration of its own (never the
--- user's `~/.tmux.conf`, never the user's server), and one session with one pane. The pane waits until the sheet's
--- child editor is up; `run` then starts the terminal UI in it, and `attach` is the command the terminal of the sheet
--- runs. So the sheet's `stream` is what tmux writes to the terminal outside, not what the program wrote to tmux.
---
--- The server is there before the child starts, so the child gets the `TMUX` and `TMUX_PANE` a program in tmux has
--- (`vars`): a plugin that looks for tmux while it loads finds it, and `tmux show -gv allow-passthrough` answers.
---
---   local t = assert(require("testing.sheet.pty_tmux").open({ cols = 80, rows = 24, allow_passthrough = true, env = env }))
---   t:run({ "nvim", "--clean" })
---   require("testing.sheet.pty_term").open({ argv = t:attach(), cols = 80, rows = 24, env = env, clear_env = true })
---   t:close()

local M = {}

---The first tmux that has the option `allow-passthrough`; an older one always passes through.
M.MIN_VERSION = { 3, 3 }

---How long one call of tmux may take (ms).
M.CALL_TIMEOUT_MS = 15000

---The pane's program until the terminal UI replaces it. It ends by itself: a runner that dies in between leaves no
---server behind.
M.PLACEHOLDER = { "sleep", "600" }

---The longest path of a socket (`sun_path`: 104 bytes on macOS, 108 on Linux, with the closing NUL).
M.SOCKET_MAX = 100

---@class Testing.Sheet.PtyTmux.Opts
---@field cols integer
---@field rows integer
---@field allow_passthrough boolean
---@field env table<string, string> The whole environment of the server and of the pane.
---@field cwd? string Where the pane's program starts.

---@class Testing.Sheet.PtyTmux
---@field dir string The private folder of the socket and the configuration.
---@field socket string
---@field env table<string, string>
---@field cwd? string
---@field vars table<string, string> What a program in the pane has: `TMUX`, `TMUX_PANE`, `TERM`.
---@field closed boolean
local Tmux = {}
Tmux.__index = Tmux

---Run a command (a spec replaces it).
---@param argv string[]
---@param opts table
---@return { code: integer, stdout: string, stderr: string }
function M.system(argv, opts)
  local ok, done = pcall(function()
    return vim.system(argv, opts):wait(M.CALL_TIMEOUT_MS)
  end)
  if not ok then
    return { code = 127, stdout = "", stderr = tostring(done) }
  end
  return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
end

---Why a sheet cannot run in tmux here, nil when it can. Starts one short process.
---@return string|nil reason
function M.missing()
  if require("testing.platform").is_windows() then
    return "tmux: not on Windows (ConPTY drops the DCS sequences of its passthrough): Linux and macOS"
  end
  local res = M.system({ "tmux", "-V" }, { text = true })
  if res.code ~= 0 then
    return "needs tmux (not found on PATH, or tmux -V fails)"
  end
  -- `tmux 3.4`, `tmux 3.3a`, `tmux next-3.6`; `tmux master` has no number and is newer than any
  local major, minor = res.stdout:match("(%d+)%.(%d+)")
  if major and vim.version.lt({ tonumber(major), tonumber(minor), 0 }, M.MIN_VERSION) then
    return ("needs tmux 3.3 or later for allow-passthrough (here: %s)"):format(vim.trim(res.stdout))
  end
  return nil
end

---The configuration of the server.
---@param allow_passthrough boolean
---@return string[]
function M.config(allow_passthrough)
  return {
    "set -g allow-passthrough " .. (allow_passthrough and "on" or "off"),
    -- the pane has the size of the terminal, and the screen shows nothing but the program
    "set -g status off",
    -- every key of the sheet is the program's: no prefix, no binding
    "set -g prefix None",
    "set -g prefix2 None",
    "unbind-key -a",
    "unbind-key -a -T root",
    -- a lone <Esc> goes on well before the next key comes (`pty_term.ESC_GAP_MS`), else tmux reads both as one
    "set -s escape-time 20",
    'set -g default-terminal "tmux-256color"',
    -- the title of the pane reaches the terminal: the mark of the sheet that the terminal UI is ready goes this way,
    -- tmux drops the OSC the sheet uses without tmux. Off again once it is seen (`Tmux:ready`)
    "set -g set-titles on",
    'set -g set-titles-string "#T"',
  }
end

---A private folder short enough for a socket: the temporary folder of a sandbox can be too long.
---@return string|nil dir
---@return string|nil err
local function private_dir()
  local why
  for _, base in ipairs({ vim.uv.os_tmpdir(), "/tmp" }) do
    if base and #base + #"/testing-tmux-XXXXXX/s" <= M.SOCKET_MAX then
      local dir, err = vim.uv.fs_mkdtemp(base .. "/testing-tmux-XXXXXX")
      if dir then
        return dir
      end
      why = err
    end
  end
  return nil, tostring(why or "no temporary folder with a short path")
end

---@param args string[]
---@return { code: integer, stdout: string, stderr: string }
function Tmux:call(args)
  return M.system(
    vim.list_extend({ "tmux", "-S", self.socket }, args),
    { text = true, env = self.env, clear_env = true, cwd = self.cwd }
  )
end

---Start the server with its session.
---@param opts Testing.Sheet.PtyTmux.Opts
---@return Testing.Sheet.PtyTmux|nil tmux
---@return string|nil err
function M.open(opts)
  local dir, derr = private_dir()
  if not dir then
    return nil, "no folder for the socket of tmux: " .. tostring(derr)
  end
  local t = setmetatable({
    dir = dir,
    socket = dir .. "/s",
    env = opts.env,
    cwd = opts.cwd,
    vars = {},
    closed = false,
  }, Tmux)
  local conf = dir .. "/tmux.conf"
  local f, ferr = io.open(conf, "wb")
  if not f then
    t:close()
    return nil, tostring(ferr)
  end
  f:write(table.concat(M.config(opts.allow_passthrough), "\n") .. "\n")
  f:close()
  local args = { "-f", conf, "new-session", "-d", "-s", "testing" }
  vim.list_extend(args, { "-x", tostring(opts.cols), "-y", tostring(opts.rows) })
  vim.list_extend(args, { "-P", "-F", "#{socket_path},#{pid},#{session_id}|#{pane_id}", "--" })
  local res = t:call(vim.list_extend(args, M.PLACEHOLDER))
  -- the value tmux itself gives a pane: `<socket>,<pid of the server>,<number of the session>`
  local where, id, pane = res.stdout:match("^(.-,%d+,)%$(%d+)|(%%%d+)")
  if res.code ~= 0 or not where then
    t:close()
    return nil, ("tmux new-session failed: %s%s"):format(res.stderr, res.stdout)
  end
  t.vars = { TMUX = where .. id, TMUX_PANE = pane, TERM = "tmux-256color" }
  return t
end

---Start `argv` in the pane, in place of the placeholder; the session ends with it.
---@param argv string[]
---@return string|nil err
function Tmux:run(argv)
  local args = { "respawn-pane", "-k", "-t", self.vars.TMUX_PANE }
  if self.cwd then
    -- tmux reads the folder as a format, where `##` is a plain `#`
    vim.list_extend(args, { "-c", (self.cwd:gsub("#", "##")) })
  end
  args[#args + 1] = "--"
  -- several words are run as they are, without a shell (one word alone would go through `sh -c`)
  local res = self:call(vim.list_extend(args, argv))
  return res.code ~= 0 and ("tmux respawn-pane failed: " .. res.stderr) or nil
end

---The terminal UI is ready: from now on tmux keeps the title of the pane to itself, as it does by default. It takes an
---APC without the envelope (an image of the kitty graphics protocol) for a title: handed on, the sequence tmux
---swallows would be in the stream after all.
---@return string|nil err
function Tmux:ready()
  local res = self:call({ "set", "-g", "set-titles", "off", ";", "select-pane", "-T", "" })
  return res.code ~= 0 and ("tmux set-titles failed: " .. res.stderr) or nil
end

---The command that shows the session in a terminal.
---@return string[]
function Tmux:attach()
  return { "tmux", "-S", self.socket, "attach-session", "-t", "testing" }
end

---End the server with everything in it and remove its folder; a second call does nothing.
function Tmux:close()
  if self.closed then
    return
  end
  self.closed = true
  if vim.uv.fs_stat(self.socket) then
    self:call({ "kill-server" })
  end
  vim.fn.delete(self.dir, "rf")
end

return M
