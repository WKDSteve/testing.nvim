---@module 'testing.pty_watch'
---@brief Ends what a private tmux server started, also when the editor that opened it is gone.
---@description
--- tmux makes a server a process of its own, below nobody: the kill of a runner's process tree does not reach it, and an
--- editor that is killed or leaves with `os.exit` (what a run does at its end) runs no `VimLeavePre`. And the end of the
--- server is not the end of the programs in it: Neovim runs as two processes, the terminal UI and the editor behind it
--- (`nvim --embed`, a session of its own). An editor that waits for a key while it quits (a hit-enter or more prompt out
--- of an `on_exit` or `VimLeavePre` callback) never gets one once its terminal is gone, and ignores SIGTERM then.
---
--- `start` runs a small shell script beside the server that waits on a pipe of this editor. When the pipe ends (`stop`
--- closes it, or this editor ended, however it did) it ends the server, gives the programs `GRACE_S` to quit and kills
--- the rest.
---
--- What it kills is recognised by its environment only: tmux gives every program `TMUX=<socket>,...`, and the socket lies
--- in a folder with a random name made for this one session. A process list or a name is never used, and the environment
--- is read again right before the kill, so a number that went to another process is no victim. A program that was started
--- without `TMUX` in its environment is not found.
---
--- Linux. Elsewhere (macOS has no `/proc`) only the server is ended. Not used on Windows, where tmux runs in WSL.

local M = {}

---How long the programs may take to quit after the end of the server (seconds).
M.GRACE_S = 2

---How long `stop` waits for the script at most (ms); it goes on by itself after that.
M.STOP_WAIT_MS = 10000

---Arguments: the socket, its folder, the grace. The outer shell ends at once: the inner one is nobody's child then, so
---the kill of this editor's process tree does not take it along. (`<&3`: a background command reads /dev/null otherwise.)
M.SCRIPT = [=[
exec 3<&0
(
  exec <&3 3<&-
  read -r _
  ours() {
    for f in $(grep -lzF -- "TMUX=$1," /proc/[0-9]*/environ 2>/dev/null); do
      f=${f#/proc/}; echo "${f%/environ}"
    done
  }
  # the runner removes the sandbox of a killed child, and the socket in it: the hangup of a closed terminal instead
  tmux -S "$1" kill-server 2>/dev/null || {
    p=$(ours "$1")
    [ -z "$p" ] || kill -s HUP $p 2>/dev/null
  }
  i=0
  while [ -n "$(ours "$1")" ] && [ "$i" -lt "$(($3 * 20))" ]; do i=$((i + 1)); sleep 0.05; done
  i=0
  while p=$(ours "$1"); [ -n "$p" ] && [ "$i" -lt 20 ]; do
    kill -s KILL $p 2>/dev/null
    i=$((i + 1)); sleep 0.05
  done
  rm -rf -- "$2"
) &
]=]

---@class Testing.PtyWatch
---@field pipe uv.uv_pipe_t The script waits for its end.
---@field out uv.uv_pipe_t Ends with the script.
---@field ended boolean
local Watch = {}
Watch.__index = Watch

---May the script have this folder? It removes it with `rm -rf`, so only what `pty_tmux.private_dir` makes will do: an
---absolute path with nothing to resolve in it, a last part `testing-tmux-<random>`, a real folder (no link) that is
---still empty, and the socket directly in it. Anything else is refused.
---@param socket any
---@param dir any
---@return boolean
function M.is_private(socket, dir)
  if type(socket) ~= "string" or type(dir) ~= "string" then
    return false
  end
  if dir:sub(1, 1) ~= "/" or dir:find("%c") or socket:find("%c") then
    return false
  end
  -- `//`, a slash at the end, `.` and `..`
  for part in (dir:sub(2) .. "/"):gmatch("([^/]*)/") do
    if part == "" or part == "." or part == ".." then
      return false
    end
  end
  if not dir:match("/testing%-tmux%-%w+$") then
    return false
  end
  local name = socket:sub(1, #dir + 1) == dir .. "/" and socket:sub(#dir + 2) or ""
  if name == "" or name == "." or name == ".." or name:find("/", 1, true) then
    return false
  end
  local stat = vim.uv.fs_lstat(dir)
  if not stat or stat.type ~= "directory" then
    return false
  end
  local scan = vim.uv.fs_scandir(dir)
  return scan ~= nil and vim.uv.fs_scandir_next(scan) == nil
end

---Watch over the server on `socket`. Start it before the server.
---@param socket string
---@param dir string The private folder of the socket: removed at the end.
---@return Testing.PtyWatch|nil watch nil where the script cannot start (no `sh`) or may not (`is_private`)
function M.start(socket, dir)
  if not M.is_private(socket, dir) then
    return nil
  end
  local uv = vim.uv
  local pipe, out = uv.new_pipe(false), uv.new_pipe(false)
  if not pipe or not out then
    return nil
  end
  local self = setmetatable({ pipe = pipe, out = out, ended = false }, Watch)
  local proc
  local function spawn()
    ---@diagnostic disable-next-line: missing-fields -- uid/gid/verbatim are optional in libuv
    return (
      uv.spawn("sh", {
        args = { "-c", M.SCRIPT, "testing-pty-watch", socket, dir, tostring(M.GRACE_S) },
        cwd = "/", -- this editor's own directory may be deleted before the script ends
        stdio = { pipe, out, nil },
        detached = true,
      }, function()
        if proc and not proc:is_closing() then
          proc:close()
        end
      end)
    )
  end
  -- the driver's process, not the spec's: a guard that is installed does not count it
  local guard = package.loaded["testing.guard"]
  local ok, handle = pcall(function()
    if type(guard) == "table" and guard.suspended then
      return guard.suspended(spawn)
    end
    return spawn()
  end)
  if not ok or not handle then
    pipe:close()
    out:close()
    return nil
  end
  proc = handle
  out:read_start(function(_, data)
    if not data then
      self.ended = true
      if not out:is_closing() then
        out:close()
      end
    end
  end)
  return self
end

---End the server and everything in it, and wait for that. A second call does nothing.
function Watch:stop()
  if self.pipe:is_closing() then
    return
  end
  self.pipe:close()
  vim.wait(M.STOP_WAIT_MS, function()
    return self.ended
  end, 5, true)
  if not self.out:is_closing() then
    self.out:close()
  end
end

return M
