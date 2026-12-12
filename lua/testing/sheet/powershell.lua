---@module 'testing.sheet.powershell'
---@brief One Windows PowerShell call with the constant text of a script next to this file as its command.
---@description
--- For the steps that reach the machine itself (`testing.sheet.clipboard`, `testing.sheet.windows`): `powershell.exe
--- -NoProfile -NonInteractive -NoLogo -STA -Command <text of the .ps1>`. No `-File` (no execution policy is asked), no
--- user text on the command line (rule SEC-34): what varies goes through the environment and through files. The text of
--- a script has no double quote (the command line quotes it as one argument).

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
  if vim.fn.executable("powershell.exe") ~= 1 then
    return "powershell.exe is not on the PATH"
  end
  return nil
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
  local ok, obj = pcall(vim.system, {
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-NoLogo",
    "-STA",
    "-Command",
    text,
  }, { text = true, env = env })
  if not ok then
    return nil, "powershell.exe did not start: " .. tostring(obj)
  end
  ---@cast obj vim.SystemObj
  local done = obj:wait(M.CALL_MS)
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
