-- TESTS/testing/pty_leftovers_spec.lua -- a terminal of `testing.pty` leaves no process behind, with real editors in it:
-- one that waits for a key while it quits (nobody can press it once the terminal is gone, and it ignores SIGTERM), and
-- a session whose owner was killed before it could close it.
-- @spawn
-- @cache-allow outside time processes
-- (`/proc/<pid>/environ` finds the processes of the session by its socket, as the module does)

return function(H)
  local ok = H.ok
  if not vim.uv.fs_stat("/proc/self/environ") then
    print("n/a  no /proc on this system: what a terminal left behind is not looked for")
    return
  end
  local pty = require("testing.pty")
  if not pty.available() then
    print("n/a  tmux is not usable here")
    return
  end

  ---The processes tmux started for the server on `socket`.
  ---@param socket string
  ---@return integer[]
  local function processes(socket)
    local out = {}
    for name in vim.fs.dir("/proc") do
      local f = name:match("^%d+$") and io.open("/proc/" .. name .. "/environ", "rb")
      if f then
        local env = "\0" .. (f:read("*a") or "")
        f:close()
        if env:find("\0TMUX=" .. socket .. ",", 1, true) then
          out[#out + 1] = tonumber(name)
        end
      end
    end
    return out
  end

  ---Wait until none is left; what is still there then is ended by this spec.
  ---@param socket string
  ---@param ms integer
  ---@return integer left
  local function left(socket, ms)
    vim.wait(ms, function()
      return #processes(socket) == 0
    end, 50)
    local pids = processes(socket)
    if vim.uv.fs_stat(socket) then
      vim.system({ "tmux", "-S", socket, "kill-server" }):wait(15000)
    end
    for _, pid in ipairs(processes(socket)) do
      pcall(vim.uv.kill, pid, "sigkill")
    end
    return #pids
  end

  local stuck = "autocmd VimLeavePre * call getchar()"
  local editor =
    { vim.v.progpath, "--clean", "-n", "-i", "NONE", "-c", stuck, "-c", "echo 'READY'" }

  -- 1. close() with an editor that never quits by itself
  do
    local s = assert(pty.open(editor, { cols = 80, rows = 20 }))
    ok(s:wait_for("READY", 30000), "the editor runs in the terminal")
    ok(#processes(s.socket) >= 2, "Neovim is two processes: the terminal UI and the editor")
    s:close()
    ok(left(s.socket, 0) == 0, "close() leaves no process behind")
    ok(vim.uv.fs_stat(s.dir) == nil, "... and no folder")
  end

  -- 2. the owner is killed: nothing of it runs any more
  do
    local note = vim.fn.tempname()
    local script = note .. ".lua"
    vim.fn.writefile({
      ("vim.opt.rtp:prepend(%q)"):format(
        vim.fs.dirname(
          vim.fs.dirname(
            vim.fs.dirname(vim.api.nvim_get_runtime_file("lua/testing/pty.lua", false)[1])
          )
        )
      ),
      ("package.path = %q"):format(package.path),
      ("local s = assert(require('testing.pty').open(vim.json.decode(%q), { cols = 80, rows = 20 }))"):format(
        vim.json.encode(editor)
      ),
      "local up = s:wait_for('READY', 30000)",
      ("vim.fn.writefile({ s.socket, tostring(up) }, %q)"):format(note .. ".tmp"),
      ("vim.uv.fs_rename(%q, %q)"):format(note .. ".tmp", note),
      "vim.wait(60000)",
    }, script)
    local owner =
      vim.system({ vim.v.progpath, "--clean", "-n", "-i", "NONE", "--headless", "-l", script })
    local up = vim.wait(40000, function()
      return vim.uv.fs_stat(note) ~= nil
    end, 50)
    local told = up and vim.fn.readfile(note) or {}
    ok(told[2] == "true", "the owner opened its terminal: " .. vim.inspect(told))
    owner:kill("sigkill")
    owner:wait(10000)
    if told[1] then
      ok(left(told[1], 20000) == 0, "a killed owner leaves no process behind")
      local dir = vim.fs.dirname(told[1])
      ok(
        vim.wait(5000, function()
          return vim.uv.fs_stat(dir) == nil
        end, 50),
        "... and no folder"
      )
      vim.fn.delete(dir, "rf")
    end
    vim.fn.delete(script)
    vim.fn.delete(note)
  end
end
