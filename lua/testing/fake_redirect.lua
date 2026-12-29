---@module 'testing.fake_redirect'
-- @cache-allow outside
-- (the folders of Windows and of the system are names a start is compared with; nothing in them is read)
---@brief Sends the starts of stood-in programs straight to their stand-in, past cmd.exe and the `.exe` search.
---@description
--- A sheet's `fakes` (`testing.fake_programs`) put a folder of stand-ins first on the child's `PATH`. On Windows that
--- is not enough: a stand-in is a `.cmd` file, cmd.exe parses its command line before the script runs (an argument
--- `x&cursor=1` started the real `cursor`), and a call of `explorer.exe` or a bare `uv.spawn("curl")` does not look
--- for `.cmd` at all and starts the real program. Installed in the child before the minimal init (`job.preload`, so
--- an outer spawn trace still sees the call as the plugin made it), this module rewrites every start whose program
--- is a stand-in (by its bare name, with and without `.exe`, by its path in the folder, or by a full path below the folder of
--- Windows: `C:\Windows\System32\rundll32.exe`, `/mnt/c/Windows/explorer.exe` under WSL):
---
--- * Windows: to `nvim -l <recorder> <dir> <name> <args...>`. nvim is a real program, so the arguments arrive as
---   given and the recorder (`scripts/fake_record.lua`) writes them to the log one by one.
--- * elsewhere: to the stand-in's absolute path (WSL calls Windows programs as `explorer.exe`).
---
--- With `guard = true` (every sheet with `fakes`) a start of an opener of the system that is no stand-in is prevented:
--- `explorer`, `rundll32`, `xdg-open`, `open`, `wslview`, `cmd /c start` and PowerShell with `Start-Process`. The start fails, and the program is noted in the folder
--- (`M.prevented`), which makes the sheet red whatever the plugin does with the error.
---
--- Covered: `vim.system`, `vim.uv.spawn`, `vim.fn.system`/`systemlist`/`jobstart`/`termopen` called from Lua, and
--- the first word of a command string (`io.popen`, `os.execute`, a string to `vim.fn.system`). Not covered: a start
--- from Vimscript (`system()`, `:!`), and one a program makes itself; those still find the `.cmd` on the `PATH`.

local testing_paths = require("testing.paths")
local uv = vim.uv or vim.loop

local M = {}

-- the fields of the standard libraries are replaced on purpose, through a setter (luacheck reads `io.x =` as a mistake)
local function set(t, k, v)
  t[k] = v
end

local WINDOWS = require("testing.platform").is_windows()

---@type table?
local O = nil
---@type { dir: string, names: table<string, string>, recorder: string, nvim: string, guard: boolean }?
local state = nil

---@param s string
---@return string
local function key(s)
  return WINDOWS and s:lower() or s
end

---Whether `p` names something below the folder of Windows: `%SystemRoot%` or `%windir%`, and under WSL
---`/mnt/<drive>/Windows`. Any case, any slash. (`uv.os_getenv`, not `vim.env`: a start may come from a uv callback.)
---@param p string
---@return boolean
local function below_windows(p)
  p = p:gsub("[/\\]+", "/"):lower()
  if vim.list_contains(vim.split(p, "/", { plain = true }), "..") then
    return false
  end
  if p:find("^/mnt/%a/windows/") then
    return true
  end
  for _, folder in ipairs({ uv.os_getenv("SystemRoot") or "", uv.os_getenv("windir") or "" }) do
    local root = folder:gsub("[/\\]+", "/"):gsub("/$", ""):lower()
    if root:find("^%a:/.") and vim.startswith(p, root .. "/") then
      return true
    end
  end
  return false
end

---The stand-in for a program name: `rundll32` and `rundll32.exe` are the same program, whichever of them is in the
---list; with both in it each stands for itself.
---@param base string
---@param any_case boolean
---@return string?
local function listed(base, any_case)
  assert(state)
  local plain = base:gsub("%.[Ee][Xx][Ee]$", "")
  local forms = plain == base and { plain, plain .. ".exe" } or { plain .. ".exe", plain }
  for _, form in ipairs(forms) do
    if state.names[key(form)] then
      return state.names[key(form)]
    end
    if any_case then
      for _, name in pairs(state.names) do
        if name:lower() == form:lower() then
          return name
        end
      end
    end
  end
  return nil
end

---@param p string
---@return string
local function norm(p)
  return key(testing_paths.norm(p))
end

---The stand-in a program name or path means, nil when it is none.
---@param prog any
---@return string?
function M.match(prog)
  if not state or type(prog) ~= "string" or prog == "" then
    return nil
  end
  local p = prog:gsub("\\", "/")
  local base = p:match("([^/]+)$") or p
  if base ~= p then
    -- a path: one into the folder of the stand-ins (`exepath()` of a stand-in), or a program of Windows, which
    -- lib.nvim starts by its full path; any other path is left alone
    if below_windows(p) then
      return listed(base, true)
    end
    if norm(vim.fs.dirname(p)) ~= norm(state.dir) then
      return nil
    end
    base = base:gsub("%.[Cc][Mm][Dd]$", "")
  end
  -- a name with `.exe` is a program of Windows (WSL), where case does not count
  return listed(base, base:lower():find("%.exe$") ~= nil)
end

---The program and the arguments to run instead of `name args...`.
---@param name string
---@return string program
---@return string[] prefix
local function target(name)
  assert(state)
  if WINDOWS then
    return state.nvim,
      { "--clean", "-n", "-i", "NONE", "--headless", "-l", state.recorder, state.dir, name }
  end
  return state.dir .. "/" .. name, {}
end

---A command as a list, rewritten when its program is a stand-in.
---@param cmd any
---@return any
function M.argv(cmd)
  if type(cmd) ~= "table" then
    return cmd
  end
  local name = M.match(cmd[1])
  if not name then
    return cmd
  end
  local prog, prefix = target(name)
  local out = { prog }
  vim.list_extend(out, prefix)
  for i = 2, #cmd do
    out[#out + 1] = cmd[i]
  end
  return out
end

---The kind of shell a command string goes to: `cmd`, `pwsh` (PowerShell) or `sh` (anything else).
---@param shell? string a program name or path; nil: the shell of `io.popen`/`os.execute` (cmd.exe on Windows)
---@return "cmd"|"pwsh"|"sh"
function M.shell_kind(shell)
  if shell == nil then
    return WINDOWS and "cmd" or "sh"
  end
  -- the program's own name: the last part of its path, without arguments (`pwsh -NoLogo`) or `.exe`
  local tail = shell:lower():gsub("\\", "/"):match("([^/]*)$") or ""
  local base = (tail:match('^"?([^%s"]+)') or ""):gsub("%.exe$", "")
  if base == "cmd" then
    return "cmd"
  elseif base == "pwsh" or base == "powershell" then
    return "pwsh"
  end
  return "sh"
end

---@param s string
---@param kind "cmd"|"pwsh"|"sh"
---@return string
local function shell_quote(s, kind)
  -- (cmd.exe: a path with `/` is quoted like one with a backslash, `M.line` puts the pair of `cmd /c` around it)
  if s:match("^[%w%._/:%-]+$") and not (kind == "cmd" and s:find("/", 1, true)) then
    return s -- nothing a shell would split or expand: bare, as a guard that reads the line expects it
  end
  if kind == "cmd" then
    return '"' .. s .. '"'
  end
  return "'" .. s:gsub("'", kind == "pwsh" and "''" or "'\\''") .. "'"
end

---A command string, its first word rewritten when it names a stand-in; the rest goes to the shell as before.
---@param cmd any
---@param shell? string the shell it goes to (`'shell'`); nil: the one of `io.popen`/`os.execute`
---@return any
function M.line(cmd, shell)
  if type(cmd) ~= "string" then
    return cmd
  end
  local lead, word, rest = cmd:match('^(%s*)"([^"]+)"(.*)$')
  if not word then
    lead, word, rest = cmd:match("^(%s*)([^%s]+)(.*)$")
  end
  local name = word and M.match(word)
  if not name then
    return cmd
  end
  local kind = M.shell_kind(shell)
  local prog, prefix = target(name)
  -- PowerShell runs a quoted path only through its call operator
  local parts = { (kind == "pwsh" and "& " or "") .. shell_quote(prog, kind) }
  for _, a in ipairs(prefix) do
    parts[#parts + 1] = shell_quote(a, kind)
  end
  local line = lead .. table.concat(parts, " ") .. rest
  if shell == nil and kind == "cmd" then
    -- `cmd /c` of io.popen/os.execute strips the first and the last quote of a line with more than two
    -- ('shellxquote' does the same for a string to vim.fn.system)
    return '"' .. line .. '"'
  end
  return line
end

---The openers of macOS and Linux, and the one of wslu under WSL.
local OPENERS = { open = true, ["xdg-open"] = true, wslview = true }

---The folders whose `OPENERS` are the ones of the system; in any other folder it is some other program.
local SYSTEM_FOLDERS = {
  ["/bin"] = true,
  ["/usr/bin"] = true,
  ["/usr/local/bin"] = true,
  ["/opt/homebrew/bin"] = true,
}

---Whether a command line for cmd.exe has `start` as a command: the first word, or the first behind `&`, `|` or `(`.
---@param line string
---@return boolean
function M.starts(line)
  -- `cmd /c "start x"`: the quotes around the whole line are cmd's, any other quoted text is an argument
  for _, text in ipairs({ line, (line:gsub('^%s*"', "")) }) do
    text = text:gsub('"[^"]*"', '""')
    for part in text:gmatch("[^&|(\n]+") do
      if (part:match('^[%s@]*([^%s"/<>)]+)') or ""):lower() == "start" then
        return true
      end
    end
  end
  return false
end

---Whether a command line for PowerShell starts a program through `Start-Process`.
---@param line string
---@return boolean
function M.starts_process(line)
  return line:lower():find("%f[%w]start%-process%f[^%w%-]") ~= nil
end

---The line that `cmd` runs for its arguments (`/d /s /c <line>`), nil when it runs none.
---@param args string
---@return string?
local function cmd_line(args)
  local rest = args
  while true do
    local flag, tail = rest:match("^%s*//?(%a)(.*)$")
    if not flag then
      return nil
    end
    if flag:lower() == "c" or flag:lower() == "k" then
      return tail
    end
    rest = tail:gsub("^[^%s/]*", "")
  end
end

---The opener of the system that a program is, nil when it is none. Asked for a program that is no stand-in.
---@param prog any
---@param args string its arguments as one line (only `cmd` and PowerShell are asked for them)
---@return string? name as it belongs into `fakes`
---@return string? shown what was started, when that says more than the name
function M.opener(prog, args)
  if type(prog) ~= "string" then
    return nil
  end
  local p = prog:gsub("\\", "/")
  local base = p:match("([^/]*)$")
  local bare = base == p
  if bare or below_windows(p) then
    local name = base:lower():gsub("%.exe$", "")
    if name == "explorer" or name == "rundll32" then
      return name
    elseif name == "cmd" then
      local line = cmd_line(args)
      if line and M.starts(line) then
        return name, "cmd /c start"
      end
      return nil
    end
  end
  local shell = base:lower():gsub("%.exe$", "")
  if (shell == "powershell" or shell == "pwsh") and M.starts_process(args) then
    -- in any folder: `C:/Program Files/PowerShell/7/pwsh.exe`
    return shell, shell .. " with Start-Process"
  end
  if OPENERS[base] and (bare or SYSTEM_FOLDERS[p:sub(1, -#base - 2)]) then
    return base
  end
  return nil
end

---@param name string
---@param shown? string
---@return string
local function message(name, shown)
  return ("the start of %s was prevented, an opener of the system that is not in the sheet's fakes: add %q to fakes"):format(
    shown or name,
    name
  )
end

---Note a prevented start in the folder of the stand-ins and return the message for it.
---@param name string
---@param shown? string
---@return string
local function prevent(name, shown)
  assert(state)
  local why = message(name, shown)
  local fd = io.open(state.dir .. "/prevented.log", "ab")
  if fd then
    fd:write(why, "\n")
    fd:close()
  end
  return why
end

---The starts that were prevented in a folder of stand-ins, as messages.
---@param dir string
---@return string[]
function M.prevented(dir)
  local fd = io.open(dir .. "/prevented.log", "rb")
  if not fd then
    return {}
  end
  local text = fd:read("*a")
  fd:close()
  return vim.split(text, "\n", { plain = true, trimempty = true })
end

---Raise when a command would start an opener that is no stand-in.
---@param cmd any
---@param shell? string as for `M.line`
local function check(cmd, shell)
  if not (state and state.guard) then
    return
  end
  local name, shown
  if type(cmd) == "table" then
    if M.match(cmd[1]) then
      return
    end
    local args = {}
    for i = 2, #cmd do
      args[#args + 1] = tostring(cmd[i])
    end
    name, shown = M.opener(cmd[1], table.concat(args, " "))
  elseif type(cmd) == "string" then
    local word, rest = cmd:match('^%s*"([^"]+)"(.*)$')
    if not word then
      word, rest = cmd:match("^%s*([^%s]+)(.*)$")
    end
    if not word or M.match(word) then
      return
    end
    name, shown = M.opener(word, rest)
    -- the shell the string goes to: `start x` for cmd.exe, `Start-Process x` for PowerShell
    local kind = M.shell_kind(shell)
    if name then
      kind = "sh"
    end
    if kind == "cmd" and not M.match("cmd") and M.starts(cmd) then
      name, shown = "cmd", "cmd /c start"
    elseif kind == "pwsh" and M.starts_process(cmd) then
      local pwsh = shell and shell:lower():find("pwsh", 1, true) and "pwsh" or "powershell"
      if not M.match(pwsh) then
        name, shown = pwsh, pwsh .. " with Start-Process"
      end
    end
  end
  if name then
    error(prevent(name, shown), 0)
  end
end

---@param cmd any
---@return any
local function either(cmd)
  check(cmd, vim.o.shell)
  return type(cmd) == "table" and M.argv(cmd) or M.line(cmd, vim.o.shell)
end

---Install the rewrite for the stand-ins in `opts.dir` (a folder from `testing.fake_programs.new`).
---@param opts { dir: string, guard?: boolean } `guard`: prevent the start of an opener that is no stand-in
---@return boolean ok
---@return string? why
function M.install(opts)
  local dir = opts and opts.dir
  if type(dir) ~= "string" or dir == "" then
    return false, "fake_redirect: no folder of stand-ins"
  end
  local fd = io.open(dir .. "/specs.json", "rb")
  if not fd then
    return false, "fake_redirect: " .. dir .. " has no specs.json"
  end
  local ok, specs = pcall(vim.json.decode, fd:read("*a"))
  fd:close()
  if not ok or type(specs) ~= "table" then
    return false, "fake_redirect: specs.json does not parse"
  end
  local names = {}
  for name in pairs(specs) do
    names[key(name)] = name
  end
  -- the recorder is a script of the repository, not a module: `<root>/scripts/fake_record.lua`
  local here = vim.fs.dirname(testing_paths.norm(debug.getinfo(1, "S").source:sub(2)))
  local repo = vim.fs.dirname(vim.fs.dirname(here))
  M.uninstall()
  state = {
    dir = testing_paths.norm(dir),
    names = names,
    recorder = repo .. "/scripts/fake_record.lua",
    nvim = vim.v.progpath,
    guard = opts.guard == true,
  }
  O = {
    system = vim.system,
    spawn = uv.spawn,
    fn_system = vim.fn.system,
    fn_systemlist = vim.fn.systemlist,
    jobstart = vim.fn.jobstart,
    termopen = vim.fn.termopen,
    popen = io.popen,
    execute = os.execute,
  }
  local o = O
  vim.system = function(cmd, ...)
    check(cmd)
    return o.system(M.argv(cmd), ...)
  end
  uv.spawn = function(path, sopts, ...)
    local name = M.match(path)
    if name and type(sopts) == "table" then
      local prog, prefix = target(name)
      local args = vim.list_extend(vim.deepcopy(prefix), sopts.args or {})
      sopts = vim.tbl_extend("force", sopts, { args = args })
      path = prog
    elseif not name and state and state.guard then
      local args = type(sopts) == "table" and sopts.args or {}
      local opener, shown = M.opener(path, table.concat(args, " "))
      if opener then
        -- as uv.spawn says it: no handle and the reason
        return nil, prevent(opener, shown), "EPERM"
      end
    end
    return o.spawn(path, sopts, ...)
  end
  set(vim.fn, "system", function(cmd, ...)
    return o.fn_system(either(cmd), ...)
  end)
  set(vim.fn, "systemlist", function(cmd, ...)
    return o.fn_systemlist(either(cmd), ...)
  end)
  set(vim.fn, "jobstart", function(cmd, ...)
    return o.jobstart(either(cmd), ...)
  end)
  set(vim.fn, "termopen", function(cmd, ...)
    return o.termopen(either(cmd), ...)
  end)
  set(io, "popen", function(cmd, ...)
    check(cmd)
    return o.popen(M.line(cmd), ...)
  end)
  set(os, "execute", function(cmd)
    check(cmd)
    return o.execute(M.line(cmd))
  end)
  return true
end

---Put the originals back.
function M.uninstall()
  if not O then
    return
  end
  vim.system = O.system
  uv.spawn = O.spawn
  vim.fn.system = O.fn_system
  vim.fn.systemlist = O.fn_systemlist
  vim.fn.jobstart = O.jobstart
  vim.fn.termopen = O.termopen
  set(io, "popen", O.popen)
  set(os, "execute", O.execute)
  O, state = nil, nil
end

return M
