---@module 'testing.sheet.powershell'
---@brief Windows PowerShell, one call or one process for many questions, with the constant text of a script next to this file as its command.
---@description
--- For the steps that reach the machine itself (`testing.sheet.clipboard`, `testing.sheet.windows`): `powershell.exe
--- -NoProfile -NonInteractive -NoLogo -STA -Command <text of the .ps1>`. No `-File` (no execution policy is asked), no
--- user text on the command line (rule SEC-34): what varies goes through the environment and through files. The text of
--- a script has no double quote (the command line quotes it as one argument).
---
--- A start costs a second and more on a slow machine. A script that is asked again and again within a sheet reads its
--- commands from stdin instead (`M.serve`): one process, which ends when its stdin does.

local M = {}

---How long one call may take (ms): PowerShell starts in about a second.
M.CALL_MS = 30000

local texts = {}

---The text of `<name>.ps1` next to this file, read once.
---@param name string
---@return string|nil text, string|nil err
function M.script(name)
  if texts[name] then
    return texts[name]
  end
  local here = debug.getinfo(1, "S").source:sub(2)
  local path = vim.fs.dirname(here) .. "/" .. name .. ".ps1"
  local f = io.open(path, "rb")
  if not f then
    return nil, "cannot read " .. path
  end
  local text = f:read("*a")
  f:close()
  if text:find('"', 1, true) then
    return nil, path .. " has a double quote: it cannot be one argument of the command line"
  end
  texts[name] = text
  return text
end

---Why the calls cannot run here; nil when they can.
---@param windows? boolean Stand-in for the system (specs).
---@return string|nil
function M.missing(windows)
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  if not windows then
    return "it is built for Windows only so far"
  end
  if vim.fn.executable(require("testing.start_argv")({ "powershell.exe" })[1]) ~= 1 then
    return "powershell.exe is not on the PATH"
  end
  return nil
end

---@param text string
---@return string[]
local function command(text)
  return {
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-NoLogo",
    "-STA",
    "-Command",
    text,
  }
end

---How long a process may take to end after its stdin (ms); then it is killed.
M.STOP_MS = 5000

---@class Testing.Sheet.PowerShellServer
---@field name string
---@field obj? vim.SystemObj The process; nil: not started, or gone.
---@field said { out: string, err: string } What it said and nobody read yet.
local Server = {}
Server.__index = Server

---A process of `<name>.ps1` that answers one command per line. It starts with the first question, and again with the
---next one after it ended or was killed.
---@param name string
---@return Testing.Sheet.PowerShellServer
function M.serve(name)
  return setmetatable({ name = name, said = { out = "", err = "" } }, Server)
end

---@return string|nil err
function Server:start()
  local text, serr = M.script(self.name)
  if not text then
    return serr
  end
  -- of this process alone: what a killed one still says must not answer a question of the next
  local said = { out = "", err = "" }
  self.said = said
  local ok, obj = require("testing.sheet.helper_proc").start(command(text), {
    stdin = true,
    stdout = function(_, data)
      said.out = said.out .. (data or "")
    end,
    stderr = function(_, data)
      said.err = (said.err .. (data or "")):sub(-2000)
    end,
  })
  if not ok then
    return "powershell.exe did not start: " .. tostring(obj)
  end
  self.obj = obj
  return nil
end

---Send a command and wait for its answer: the lines up to `end <code>`.
---@param line string
---@param what string What the call is for, in an error.
---@param timeout_ms? integer
---@return integer|nil code 0 or 3 (3: "not there").
---@return string text The lines of the answer, or the error when there is no code.
function Server:ask(line, what, timeout_ms)
  if self.obj and self.obj:is_closing() then
    self.obj = nil
  end
  if not self.obj then
    local serr = self:start()
    if serr then
      return nil, serr
    end
  end
  local obj = self.obj --[[@as vim.SystemObj]]
  local limit = timeout_ms or M.CALL_MS
  local text, why = "", ""
  local code ---@type integer|nil
  local function answered()
    local all = "\n" .. self.said.out
    local from, to, c, rest = all:find("\nend (%d+)([^\n]*)\n")
    if not from then
      return false
    end
    text, why = all:sub(2, from), vim.trim(rest)
    code = tonumber(c) --[[@as integer]]
    self.said.out = all:sub(to + 1)
    return true
  end
  local wrote = pcall(obj.write, obj, line .. "\n")
  local done = wrote
    and vim.wait(limit, function()
      return answered() or obj:is_closing()
    end, 5)
  if not code then
    -- late or gone: whatever it would still say belongs to no question
    local ended = not wrote or (done and obj:is_closing())
    local said = vim.trim(self.said.err):gsub("%s+", " "):sub(1, 300)
    self:kill()
    return nil,
      ended and ("%s: powershell.exe ended: %s"):format(what, said)
        or ("%s: no answer of powershell.exe in %d ms"):format(what, limit)
  end
  if code ~= 0 and code ~= 3 then
    return nil, ("%s: %s"):format(what, why:sub(1, 300))
  end
  return code, text
end

function Server:kill()
  local obj = self.obj
  self.obj = nil
  if obj and not obj:is_closing() then
    pcall(obj.kill, obj, "sigkill")
  end
end

---End the process: its stdin ends, and it does; one that hangs is killed. Safe to call twice.
function Server:stop()
  local obj = self.obj
  if not obj then
    return
  end
  pcall(obj.write, obj, nil)
  vim.wait(M.STOP_MS, function()
    return obj:is_closing()
  end, 5)
  self:kill()
end

---Run `<name>.ps1` with these variables. Exit 0 and 3 are answers (3: "not there"), anything else an error.
---@param name string
---@param env table<string, string>
---@param what string What the call is for, in an error.
---@return integer|nil code, string|nil err
function M.run(name, env, what)
  local text, serr = M.script(name)
  if not text then
    return nil, serr
  end
  local helper = require("testing.sheet.helper_proc")
  local ok, obj = helper.start(command(text), { text = true, env = env })
  if not ok then
    return nil, "powershell.exe did not start: " .. tostring(obj)
  end
  ---@cast obj vim.SystemObj
  local done = helper.wait(obj, M.CALL_MS)
  if done.signal and done.signal ~= 0 then
    return nil,
      ("powershell.exe ended by signal %d (%s took longer than %d ms?)"):format(
        done.signal,
        what,
        M.CALL_MS
      )
  end
  if done.code ~= 0 and done.code ~= 3 then
    local why = vim.trim((done.stderr or "") .. " " .. (done.stdout or ""))
    return nil, ("%s: powershell.exe exit %d: %s"):format(what, done.code, why:sub(1, 300))
  end
  return done.code
end

return M
