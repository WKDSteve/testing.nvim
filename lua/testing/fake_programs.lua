---@module 'testing.fake_programs'
-- @cache-allow env
-- (`cmd_problem` asks whether the `%NAME%` in an argument is set: it decides a refusal on Windows, never an answer)
---@brief Stand-ins for platform programs (`open`, `osascript`, `trash`, `xdg-open`) that record how they were called.
---
--- A spec that wants to know WHICH command a feature would run on macOS or Linux (`open -R <file>`, `trash <paths>`)
--- puts a folder of stand-ins first on the `PATH`, runs the feature, and reads the recorded calls. It proves what
--- would be called, not what the system does with it; it never replaces a real run on that system.
---
---   local fake = require("testing.fake_programs").new({ "open", "osascript" })
---   fake:as("macos", function()          -- `testing.platform` answers "macOS" inside
---     fake:with_path(function()          -- `PATH` of this process starts with the stand-ins
---       feature.reveal("/tmp/a.txt")     -- runs `open -R /tmp/a.txt`
---     end)
---   end)
---   eq(fake:calls()[1].argv, { "-R", "/tmp/a.txt" })
---   fake:close()
---
--- A child editor gets the folder through `fake:path()` (the value for its `PATH`). Stand-ins are `.cmd` files on
--- Windows and `sh` scripts elsewhere. Known limits on Windows: cmd itself parses the command line before a `.cmd`
--- stand-in runs, so an argument without blanks that holds `&`, `|`, `<`, `>` or `^` does not arrive as given (and the
--- part after `&` runs as a command), and a call of `<name>.exe` or a bare `uv.spawn` does not find a `.cmd` at all.
--- `fake:with_path()` refuses such a start there with an error (`M.cmd_problem`); a start by another process is not seen.
--- A sheet's child is past both: `testing.fake_redirect` sends its starts to a recorder that is a real program.

local testing_paths = require("testing.paths")
local uv = vim.uv or vim.loop

---@class Testing.FakeProgram
---@field exit_code? integer Exit code of the stand-in (default 0).
---@field stdout? string Text the stand-in prints (default none).
---@field stderr? string Text the stand-in prints on stderr (default none).
---@field sleep_ms? integer How long the stand-in goes on running after it has printed (ms, default 0).
---@field stdin? boolean Record standard input too (POSIX only; off by default, because reading an inherited terminal blocks).

---@class Testing.FakePrograms.Call
---@field program string Name the stand-in was called by.
---@field argv string[] Arguments, without the program.
---@field cwd string Working directory of the call.
---@field stdin? string Recorded standard input (only with `stdin = true`).

---@class Testing.FakePrograms
---@field dir string Folder that holds the stand-ins and the log.
---@field names string[] Programs that were stood in for.
---@field _log string The file the stand-ins append their calls to.
local Fake = {}
Fake.__index = Fake

local M = {}

---The system the stand-ins run on, fixed when this module loads: `Fake:as()` changes what `testing.platform` answers
---for the feature under test, and the stand-ins (`.cmd` or `sh`, `;` or `:` in the PATH) must not follow it. An
---`as()` needs an instance, so the module is always loaded before one is active.
local HOST_WINDOWS = require("testing.platform").is_windows()

---@return boolean
local function windows()
  return HOST_WINDOWS
end

local function sep()
  return windows() and ";" or ":"
end

---@param path string
---@param text string
local function write(path, text)
  local fd = assert(io.open(path, "wb"))
  fd:write(text)
  fd:close()
end

---Escape text for a single-quoted POSIX shell word.
---@param s string
---@return string
local function sq(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

---@param name string
---@param spec Testing.FakeProgram
---@param log string
---@return string
local function posix_script(name, spec, log)
  -- The whole record is put together first and appended with ONE printf (one write to a file opened for appending):
  -- a printf per line let calls at the same time mix their lines into each other's records.
  local stdin = spec.stdin
      and ' while IFS= read -r l || [ -n "$l" ]; do printf \'stdin=%s\\n\' "$l"; done;'
    or ""
  local lines = {
    "#!/bin/sh",
    ("log=%s"):format(sq(log)),
    ("rec=$(printf 'program=%%s\\n' %s; printf 'cwd=%%s\\n' \"$(pwd)\"; for a in \"$@\"; do printf 'arg=%%s\\n' \"$a\"; done;%s printf 'end')"):format(
      sq(name),
      stdin
    ),
    -- `>>` alone is not atomic on every file system (a network or 9p folder mixed two records): a lock folder that
    -- holds the pid of its holder. A stand-in killed while it held the lock (a cancelled run, a terminal buffer
    -- wiped) cannot release it, and a trap does not run on SIGKILL: a waiter takes over a lock whose holder is gone,
    -- or one that still has no pid after 25 looks (the holder died between mkdir and writing it). Given up after
    -- about 20 s; only a stand-in whose pid the lock still holds releases it (a lock taken over meanwhile is the
    -- other's). The pid is read with the builtin `read`, not `cat`: a process per look made 50 looks take 2.4 s on
    -- the macOS runner.
    "got=0; i=0",
    'pid_of() { p=""; [ -f "$log.lock/pid" ] && read -r p 2>/dev/null < "$log.lock/pid"; }',
    'while [ "$i" -le 2000 ]; do',
    '  if mkdir "$log.lock" 2>/dev/null; then got=1; echo $$ > "$log.lock/pid"; break; fi',
    "  i=$((i+1))",
    "  pid_of; seen=$p",
    '  if [ -n "$seen" ]; then',
    '    if ! kill -0 "$seen" 2>/dev/null; then',
    '      pid_of; [ "$p" = "$seen" ] && { rm -f "$log.lock/pid"; rmdir "$log.lock" 2>/dev/null; continue; }',
    "    fi",
    '  elif [ "$i" -gt 25 ]; then',
    '    rmdir "$log.lock" 2>/dev/null && continue',
    "  fi",
    "  sleep 0.01 2>/dev/null || sleep 1",
    "done",
    'printf \'%s\\n\' "$rec" >> "$log"',
    "pid_of",
    'if [ "$got" = 1 ] && [ "$p" = "$$" ]; then',
    '  rm -f "$log.lock/pid"; rmdir "$log.lock" 2>/dev/null',
    "fi",
  }
  if spec.stdout and spec.stdout ~= "" then
    lines[#lines + 1] = ("printf '%%s' %s"):format(sq(spec.stdout))
  end
  if spec.stderr and spec.stderr ~= "" then
    lines[#lines + 1] = ("printf '%%s' %s >&2"):format(sq(spec.stderr))
  end
  if spec.sleep_ms then
    -- the `sleep` holds no pipe of the caller and ends with the stand-in: a killed one is gone at once
    vim.list_extend(lines, {
      ("sleep %.3f </dev/null >/dev/null 2>&1 &"):format(spec.sleep_ms / 1000),
      "trap 'kill $! 2>/dev/null; exit 143' TERM INT HUP",
      "wait $!",
    })
  end
  lines[#lines + 1] = ("exit %d"):format(spec.exit_code or 0)
  return table.concat(lines, "\n") .. "\n"
end

---@param name string
---@param spec Testing.FakeProgram
---@param log string
---@return string
local function cmd_script(name, spec, log)
  local win_log = log:gsub("/", "\\")
  local function echo_lines(text, to_err)
    local out = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
      -- `^` escapes the characters cmd treats as operators, and the quote: between two quotes a `^` is text and was
      -- printed. A `%` is doubled: `^` does not escape it, and `50% of 100%` lost what stood between the two.
      local text_line = line:gsub('[&|<>^"]', "^%0"):gsub("%%", "%%%%")
      out[#out + 1] = ("echo %s%s"):format(text_line, to_err and " 1>&2" or "")
    end
    return out
  end
  -- The arguments as one raw line (`%*`), split by `M.split_cmdline` when read: `%1` and `shift` split at `=`, `,`
  -- and `;` too, and `if "%~1"==""` ended the list at an empty argument. Read back through delayed expansion, so
  -- what the line holds is not parsed by cmd a second time.
  -- The record goes out in ONE block (`(...)>>log`, the file opened once): line by line, a call at the same time lost
  -- its lines to the lock of the other ("the process cannot access the file") or mixed them into the other's record.
  -- A block that finds the log locked is tried again; `call ... 2>nul` keeps that message off the stand-in's stderr.
  local lines = {
    "@echo off",
    "setlocal DisableDelayedExpansion",
    'set "TESTING_FAKE_ARGS="',
    "set TESTING_FAKE_ARGS=%*",
    "setlocal EnableDelayedExpansion",
    "set /a TESTING_FAKE_TRY=0",
    ":testing_fake_write",
    "call :testing_fake_record 2>nul && goto testing_fake_written",
    "set /a TESTING_FAKE_TRY+=1",
    "if !TESTING_FAKE_TRY! lss 2000 goto testing_fake_write",
    ":testing_fake_written",
    "endlocal",
  }
  vim.list_extend(lines, echo_lines(spec.stdout))
  vim.list_extend(lines, echo_lines(spec.stderr, true))
  if spec.sleep_ms then
    -- in whole seconds; a sheet's child starts the recorder instead, which keeps the milliseconds
    lines[#lines + 1] = ("ping -n %d 127.0.0.1 >nul"):format(math.ceil(spec.sleep_ms / 1000) + 1)
  end
  lines[#lines + 1] = ("exit /b %d"):format(spec.exit_code or 0)
  vim.list_extend(lines, {
    ":testing_fake_record",
    "(",
    ("echo(program=%s"):format(name),
    "echo(cwd=!CD!",
    "echo(args=!TESTING_FAKE_ARGS!",
    "echo(end",
    -- a redirection that fails sets no ERRORLEVEL, but `||` sees it
    (')>>"%s" || exit /b 1'):format(win_log),
    "exit /b 0",
  })
  return table.concat(lines, "\r\n") .. "\r\n"
end

---Create stand-ins in a fresh temporary folder.
---@param programs table<integer|string, string|Testing.FakeProgram> Names (default behaviour), `name = spec`, or both.
---@return Testing.FakePrograms
function M.new(programs)
  local specs = {}
  for k, v in pairs(programs) do
    if type(k) == "number" then
      specs[v] = {}
    else
      specs[k] = v
    end
  end
  local dir = testing_paths.norm(vim.fn.tempname())
  assert(vim.fn.mkdir(dir, "p") == 1, "fake_programs: cannot create " .. dir)
  local log = dir .. "/calls.log"
  write(log, "")
  local names = vim.tbl_keys(specs)
  table.sort(names)
  -- what `testing.fake_redirect` and its recorder need: the names, and what each stand-in answers
  write(dir .. "/specs.json", vim.json.encode(vim.tbl_isempty(specs) and vim.empty_dict() or specs))
  for _, name in ipairs(names) do
    if windows() then
      write(dir .. "/" .. name .. ".cmd", cmd_script(name, specs[name], log))
    else
      local path = dir .. "/" .. name
      write(path, posix_script(name, specs[name], log))
      assert(uv.fs_chmod(path, 493)) -- 0755
    end
  end
  return setmetatable({ dir = dir, names = names, _log = log }, Fake)
end

---A sheet that stands in for `powershell` on Windows means PowerShell, and code that prefers PowerShell 7 starts
---`pwsh`: without a stand-in of that name the real one runs and may open a window. So `pwsh` answers as `powershell`
---does (`powershell.exe`, what WSL calls, gives `pwsh.exe`), and a call is recorded under the name that was called.
---`pwsh = false` in `fakes` keeps the real `pwsh`.
---@param fakes table<integer|string, string|Testing.FakeProgram|false>
---@param is_windows? boolean Default: this system.
---@return table<string, Testing.FakeProgram> specs
function M.with_pwsh(fakes, is_windows)
  if is_windows == nil then
    is_windows = HOST_WINDOWS
  end
  local specs = {} ---@type table<string, Testing.FakeProgram>
  local real = false
  for k, v in pairs(fakes) do
    if type(k) == "number" then
      local name = v --[[@as string]]
      specs[name] = specs[name] or {}
    elseif v == false then
      real = real or k == "pwsh" or k == "pwsh.exe"
    else
      specs[k] = v --[[@as Testing.FakeProgram]]
    end
  end
  if real then
    return specs
  end
  -- a stand-in of a bare name catches `<name>.exe` too, not the other way round: a sheet that lists `pwsh.exe` for WSL
  -- still needs `pwsh`
  if is_windows and specs["powershell"] and not specs["pwsh"] then
    specs["pwsh"] = vim.deepcopy(specs["powershell"])
  end
  if specs["powershell.exe"] and not specs["pwsh.exe"] and not specs["pwsh"] then
    specs["pwsh.exe"] = vim.deepcopy(specs["powershell.exe"])
  end
  return specs
end

---`PATH` with the stand-ins first: the value for a child editor's environment.
---@param base? string The `PATH` to put them in front of (default: this process's).
---@return string
function Fake:path(base)
  base = base or vim.env.PATH or ""
  local dir = windows() and self.dir:gsub("/", "\\") or self.dir
  return dir .. sep() .. base
end

---The arguments as the one command line Windows starts a program with, quoted as libuv does it: an argument gets
---quotes only when it is empty or holds a blank, a tab or a quote, so `a&b` stands there bare.
---@param args string[]
---@return string
function M.cmd_line(args)
  local out = {}
  for i, a in ipairs(args) do
    if a == "" or a:find('[ \t"]') then
      a = a:gsub('(\\*)"', '%1%1\\"'):gsub("(\\+)$", "%1%1")
      a = '"' .. a .. '"'
    end
    out[i] = a
  end
  return table.concat(out, " ")
end

---Why a `.cmd` would not get these arguments as given, nil when it would. cmd.exe parses the line before the first
---line of the `.cmd` runs, so the stand-in itself cannot tell: `&`, `|`, `<`, `>` and `^` outside quotes (a `"` inside
---an argument ends them for cmd), `%NAME%` of a variable that is set, quotes or not, and a line break. A `!` is safe:
---the stand-ins read their arguments with delayed expansion off.
---@param args string[] The arguments, without the program.
---@return string?
function M.cmd_problem(args)
  local line = M.cmd_line(args)
  local quoted = false
  for c in line:gmatch(".") do
    if c == '"' then
      quoted = not quoted
    elseif c == "\n" or c == "\r" then
      return "a line break ends the command line: " .. vim.inspect(line)
    elseif not quoted and c:find("[&|<>^]") then
      return ("cmd.exe reads `%s` as an operator in: %s"):format(c, line)
    end
  end
  local from = 1
  while true do
    local s, e, name = line:find("%%([^%%:]+)[^%%]*%%", from)
    if not s then
      return nil
    end
    if vim.env[name] ~= nil then
      return ("cmd.exe puts the value of %%%s%% into: %s"):format(name, line)
    end
    from = e --[[@as integer]] -- the closing `%` may open the next name
  end
end

---Refuse, until the returned function is called, every start from this process that hands a stand-in arguments
---a `.cmd` does not get as given. A start `testing.fake_redirect` sends past cmd.exe is left alone.
---@param fake Testing.FakePrograms
---@return fun(): string? undo Gives the first refusal, for a caller whose code under test swallowed the error.
local function guard(fake)
  local redirect = require("testing.fake_redirect")
  local refused
  local function check(prog, args)
    if type(prog) ~= "string" or redirect.match(prog) then
      return
    end
    local path = testing_paths.norm(prog)
    local base = path:match("([^/]+)$") or path
    if base ~= path and vim.fs.dirname(path):lower() ~= fake.dir:lower() then
      return
    end
    local name = base:gsub("%.[Cc][Mm][Dd]$", "")
    local why = vim.tbl_contains(fake.names, name) and M.cmd_problem(args)
    if why then
      why = ("fake_programs: the stand-in for `%s` would not get this call as given: %s"):format(
        name,
        why
      )
      refused = refused or why
      error(why, 0)
    end
  end
  local spawn, fns = uv.spawn, {}
  uv.spawn = function(prog, opts, ...)
    check(prog, type(opts) == "table" and opts.args or {})
    return spawn(prog, opts, ...)
  end
  for _, name in ipairs({ "system", "systemlist", "jobstart", "termopen" }) do
    local orig = vim.fn[name]
    fns[name] = orig
    vim.fn[name] = function(cmd, ...)
      if type(cmd) == "table" then
        check(cmd[1], vim.list_slice(cmd, 2))
      end
      return orig(cmd, ...)
    end
  end
  return function()
    uv.spawn = spawn
    for name, orig in pairs(fns) do
      vim.fn[name] = orig
    end
    return refused
  end
end

---Run `fn` with the stand-ins first on this process's `PATH`; the old `PATH` comes back afterwards. Where the stand-ins
---are `.cmd` files, a start whose arguments cmd.exe would change is an error, also when `fn` swallowed it.
---@generic T
---@param fn fun(): T?
---@param cmd? boolean Check the starts as for a `.cmd` (default: on Windows).
---@return T
function Fake:with_path(fn, cmd)
  if cmd == nil then
    cmd = windows()
  end
  local saved = vim.env.PATH
  vim.env.PATH = self:path(saved)
  local undo = cmd and guard(self)
  local ok, res = pcall(fn)
  local refused = undo and undo()
  vim.env.PATH = saved
  if refused then
    error(refused, 0)
  end
  if not ok then
    error(res, 0)
  end
  return res
end

---Run `fn` while `testing.platform` (and so `lib.nvim.cross.platform`'s `is_*` answers) says `system`.
---@generic T
---@param system "windows"|"macos"|"linux"
---@param fn fun(): T?
---@return T
function Fake:as(system, fn)
  assert(
    system == "windows" or system == "macos" or system == "linux",
    "fake_programs: system is windows, macos or linux"
  )
  local names = {
    is_windows = "lib.nvim.cross.platform.is_windows",
    is_macos = "lib.nvim.cross.platform.is_macos",
    is_linux = "lib.nvim.cross.platform.is_linux",
  }
  local saved = {}
  for key, module in pairs(names) do
    saved[module] = package.loaded[module]
    local answer = key == "is_" .. system
    package.loaded[module] = function()
      return answer
    end
  end
  local ok, res = pcall(fn)
  for module, value in pairs(saved) do
    package.loaded[module] = value
  end
  if not ok then
    error(res, 0)
  end
  return res
end

---The arguments of a Windows command line, split as a program's C runtime splits them (`CommandLineToArgvW`):
---blanks separate outside quotes, `"` toggles quoting, `""` inside quotes is one `"`, and backslashes are literal
---except before a `"` (2n of them give n and a toggle, 2n+1 give n and a literal `"`).
---@param s string
---@return string[]
function M.split_cmdline(s)
  local args, cur, quoted, any = {}, {}, false, false
  local i, n = 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" then
      local j = i
      while s:sub(j, j) == "\\" do
        j = j + 1
      end
      local count = j - i
      if s:sub(j, j) == '"' then
        cur[#cur + 1] = ("\\"):rep(math.floor(count / 2))
        if count % 2 == 1 then
          cur[#cur + 1] = '"'
          j = j + 1
        end
      else
        cur[#cur + 1] = ("\\"):rep(count)
      end
      any, i = true, j
    elseif c == '"' then
      any = true
      if quoted and s:sub(i + 1, i + 1) == '"' then
        cur[#cur + 1] = '"'
        i = i + 2
      else
        quoted, i = not quoted, i + 1
      end
    elseif (c == " " or c == "\t") and not quoted then
      if any then
        args[#args + 1] = table.concat(cur)
        cur, any = {}, false
      end
      i = i + 1
    else
      cur[#cur + 1] = c
      any, i = true, i + 1
    end
  end
  if any then
    args[#args + 1] = table.concat(cur)
  end
  return args
end

---The text of a `.cmd` stand-in, for a spec on a system without cmd.exe.
---@param name string
---@param spec Testing.FakeProgram
---@return string
function M._cmd_script(name, spec)
  return cmd_script(name, spec, "calls.log")
end

---The recorded calls, oldest first.
---@param program? string Only the calls of this stand-in.
---@return Testing.FakePrograms.Call[]
function Fake:calls(program)
  local out, cur = {}, nil
  local fd = io.open(self._log, "rb")
  if not fd then
    return out
  end
  for line in fd:lines() do
    line = line:gsub("\r$", "")
    local key, value = line:match("^(%w+)=(.*)$")
    if key == "program" then
      cur = { program = value, argv = {}, cwd = "" }
    elseif cur and key == "cwd" then
      cur.cwd = value
    elseif cur and key == "arg" then
      cur.argv[#cur.argv + 1] = value
    elseif cur and key == "argq" then
      -- one argument as a JSON string (`scripts/fake_record.lua`): any character, a line break too
      local ok, a = pcall(vim.json.decode, value)
      cur.argv[#cur.argv + 1] = ok and type(a) == "string" and a or value
    elseif cur and key == "args" then
      cur.argv = M.split_cmdline(value)
    elseif cur and key == "stdin" then
      cur.stdin = (cur.stdin and cur.stdin .. "\n" or "") .. value
    elseif cur and line == "end" then
      if not program or cur.program == program then
        out[#out + 1] = cur
      end
      cur = nil
    end
  end
  fd:close()
  return out
end

---Forget the recorded calls.
function Fake:reset()
  write(self._log, "")
end

---Remove the folder.
function Fake:close()
  vim.fn.delete(self.dir, "rf")
end

---The calls recorded in a folder of stand-ins that another process made (a sheet's `fakes`: the child editor reads
---`vim.env.TESTING_FAKES`). Same shape as `Fake:calls`; a folder without a log gives no calls.
---@param dir string
---@param program? string Only the calls of this program.
---@return Testing.FakePrograms.Call[]
function M.read(dir, program)
  return Fake.calls(setmetatable({ dir = dir, _log = dir .. "/calls.log" }, Fake), program)
end

return M
