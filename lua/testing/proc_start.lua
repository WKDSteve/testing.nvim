---@module 'testing.proc_start'
-- @cache-allow outside
-- (`/proc/<pid>/stat` and `/proc/stat` are the live process table, read for the start of a process the queue or a
-- timed-out child names; no spec's verdict hangs on them: specs replace `started` or compare it with itself)
---@brief When a process started: the guard against a pid that went to another process.
---@description
--- A pid names a process only while it lives; once it has ended, the system may give the number to the next process
--- that starts (Windows does so within minutes). Whoever kept a pid (a ticket and a lock of the queue, a parent in a
--- process tree) and asks "is it still alive" with `kill(pid, 0)` then finds a stranger and takes it for the process
--- it kept. On 2026-12-13 a dead run's ticket held the whole heavy queue for 95 min: its pid had become
--- `RuntimeBroker.exe`. The answer is the start time: a process that started after the moment the pid was written down
--- is not the one that wrote it.
---
---   started(pid)  seconds since the epoch (fractional), or nil when it cannot be read (gone, no access, a system
---                 without a way): Windows `GetProcessTimes` (FFI, `PROCESS_QUERY_LIMITED_INFORMATION`), Linux
---                 `/proc/<pid>/stat` with the boot time of `/proc/stat`, elsewhere `ps -o etime=`
---   later(pid, t) the process started more than `SLACK_S` after `t`: it is not the one of `t`; false when the start
---                 cannot be read (the caller keeps its old answer)
---   cpu(pid)      the CPU seconds the process has used (user and kernel), or nil (Windows and Linux only)
---   children(pid) the pids of its live children (not a Windows `conhost.exe`): the parent id is `pid` and the child did not start before it (a
---                 parent id can name an ended process whose pid went to `pid`); nil when the table cannot be read
---
--- The queue asks `cpu` and `children` of a holder that may hang: a live process without a child whose CPU time does
--- not grow does no work (`testing.queue`).
---
--- `started`, `cpu` and `children` are fields: a spec replaces them to fake a process.

local platform = require("testing.platform")

local uv = vim.uv or vim.loop

local M = {}

---Seconds a start may lie after the time it is compared with and still count as before it: `os.time()` cuts to the
---second, the Linux boot time is a whole second, `ps` says seconds.
M.SLACK_S = 2

-- 100-ns ticks from 1601-01-01 to 1970-01-01
local FILETIME_EPOCH = 116444736000000000
-- PROCESS_QUERY_LIMITED_INFORMATION: granted for processes of other users and most protected ones
local QUERY_LIMITED = 0x1000

---@type (fun(pid: integer): number|nil, number|nil)|false|nil
local windows_impl

---@return (fun(pid: integer): number|nil, number|nil)|nil The start and the CPU seconds of a process.
local function build_windows()
  local has_ffi, ffi = pcall(require, "ffi")
  if not has_ffi or ffi.os ~= "Windows" or not ffi.abi("64bit") then
    return nil
  end
  -- names of their own, redirected to the real symbols (see testing.child.winproc: another plugin may have declared
  -- the same functions with other types)
  for _, d in ipairs({
    "struct testing_procstart_filetime { uint32_t lo; uint32_t hi; };",
    'void *testing_procstart_OpenProcess(uint32_t access, int inherit, uint32_t pid) asm("OpenProcess");',
    "int testing_procstart_GetProcessTimes(void *h, struct testing_procstart_filetime *c,"
      .. " struct testing_procstart_filetime *e, struct testing_procstart_filetime *k,"
      .. ' struct testing_procstart_filetime *u) asm("GetProcessTimes");',
    'int testing_procstart_CloseHandle(void *h) asm("CloseHandle");',
  }) do
    pcall(ffi.cdef, d)
  end
  local C = {}
  if
    not pcall(function()
      C.OpenProcess = ffi.C.testing_procstart_OpenProcess
      C.GetProcessTimes = ffi.C.testing_procstart_GetProcessTimes
      C.CloseHandle = ffi.C.testing_procstart_CloseHandle
    end)
  then
    return nil
  end
  return function(pid)
    local ok_open, h = pcall(C.OpenProcess, QUERY_LIMITED, 0, pid)
    if not ok_open or h == nil then
      return nil
    end
    local ok, ticks, used = pcall(function()
      local t = ffi.new("struct testing_procstart_filetime[4]")
      if C.GetProcessTimes(h, t, t + 1, t + 2, t + 3) == 0 then
        return nil
      end
      local function n(ft)
        return ffi.cast("uint64_t", ft.hi) * 4294967296 + ft.lo
      end
      -- creation, exit, kernel, user: the CPU is kernel + user (100-ns ticks)
      return tonumber(n(t[0]) - FILETIME_EPOCH), tonumber(n(t[2]) + n(t[3]))
    end)
    pcall(C.CloseHandle, h)
    if not ok or type(ticks) ~= "number" or ticks <= 0 then
      return nil
    end
    return ticks / 1e7, type(used) == "number" and used / 1e7 or nil
  end
end

---@param path string
---@return string|nil
local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---@type integer|nil
local clk_tck

---Clock ticks per second of `/proc/<pid>/stat` (`sysconf(_SC_CLK_TCK)`, 100 on every common Linux).
---@return integer
local function ticks_per_s()
  if clk_tck then
    return clk_tck
  end
  clk_tck = 100
  local has_ffi, ffi = pcall(require, "ffi")
  if has_ffi and ffi.os == "Linux" then
    pcall(ffi.cdef, 'long testing_procstart_sysconf(int name) asm("sysconf");')
    local ok, n = pcall(function()
      return tonumber(ffi.C.testing_procstart_sysconf(2)) -- _SC_CLK_TCK
    end)
    if ok and n and n > 0 then
      clk_tck = n
    end
  end
  return clk_tck
end

---@param pid integer
---@return number|nil start
---@return number|nil cpu
local function linux(pid)
  local stat = read(("/proc/%d/stat"):format(pid))
  local proc = read("/proc/stat")
  if not stat or not proc then
    return nil
  end
  -- the name in parentheses may hold spaces and parentheses: the fields start after the last `)`
  local rest = stat:match("^.*%)%s+(.*)$")
  local btime = tonumber(proc:match("\nbtime%s+(%d+)") or proc:match("^btime%s+(%d+)") or "")
  if not rest or not btime then
    return nil
  end
  local fields = vim.split(vim.trim(rest), "%s+")
  -- field 22 of the line (starttime) is field 20 after the name
  local start_ticks = tonumber(fields[20] or "")
  if not start_ticks then
    return nil
  end
  -- fields 14 and 15 (utime, stime) are 12 and 13 after the name
  local utime, stime = tonumber(fields[12] or ""), tonumber(fields[13] or "")
  local cpu = utime and stime and (utime + stime) / ticks_per_s() or nil
  return btime + start_ticks / ticks_per_s(), cpu
end

---`[[dd-]hh:]mm:ss` in seconds.
---@param s string
---@return integer|nil
function M.parse_etime(s)
  s = vim.trim(s or "")
  local days, rest = s:match("^(%d+)%-(.+)$")
  rest = rest or s
  local parts = vim.split(rest, ":", { plain = true })
  if #parts < 2 or #parts > 3 then
    return nil
  end
  local total = 0
  for _, p in ipairs(parts) do
    local n = tonumber(p)
    if not n then
      return nil
    end
    total = total * 60 + n
  end
  return total + (tonumber(days or "0") or 0) * 86400
end

---@param pid integer
---@return number|nil
local function ps(pid)
  local ok, res = pcall(function()
    return vim.system({ "ps", "-o", "etime=", "-p", tostring(pid) }, { text = true }):wait(2000)
  end)
  if not ok or not res or res.code ~= 0 then
    return nil
  end
  local elapsed = M.parse_etime(res.stdout or "")
  return elapsed and (os.time() - elapsed) or nil
end

---The start and the CPU seconds of `pid` (each nil when it cannot be read).
---@param pid integer
---@return number|nil start
---@return number|nil cpu
local function times(pid)
  if type(pid) ~= "number" or pid <= 0 then
    return nil, nil
  end
  if platform.is_windows() then
    if windows_impl == nil then
      local ok, impl = pcall(build_windows)
      windows_impl = ok and impl or false
    end
    if not windows_impl then
      return nil, nil
    end
    return windows_impl(pid)
  end
  if uv.fs_stat("/proc/self/stat") then
    return linux(pid)
  end
  return ps(pid), nil
end

---When the process `pid` started (seconds since the epoch), or nil when that cannot be read.
---@param pid integer
---@return number|nil
function M.started(pid)
  return (times(pid))
end

---Did the process `pid` start clearly after `t` (seconds since the epoch)? Then the pid went to another process after
---whoever wrote it down at `t`. False when the start cannot be read, or `t` is not a number.
---@param pid integer
---@param t number|nil
---@return boolean
function M.later(pid, t)
  t = tonumber(t)
  if not t then
    return false
  end
  local s = M.started(pid)
  return s ~= nil and s > t + M.SLACK_S
end

---The CPU seconds `pid` has used, user and kernel (nil where that cannot be read: gone, no access, macOS).
---@param pid integer
---@return number|nil
function M.cpu(pid)
  return select(2, times(pid))
end

---The program name of a process (`nvim_get_proc`), nil when it cannot be read. A field: a spec replaces it.
---@param pid integer
---@return string|nil
function M.name(pid)
  local ok, p = pcall(vim.api.nvim_get_proc, pid)
  return ok and type(p) == "table" and type(p.name) == "string" and p.name or nil
end

---Windows gives a process that was started without a console of its own (by a service, an editor, a Claude session)
---a `conhost.exe` child: it is the console, not work, and it lives as long as the process does. A holder that only
---sleeps would never be "without a child" with it.
---@param pid integer
---@return boolean
local function is_console_host(pid)
  local name = M.name(pid)
  return name ~= nil and name:lower() == "conhost.exe"
end

---The live children of `pid`: a process counts when its parent id is `pid` and it did not start before `pid` (a
---parent id can name an ended process whose number went to `pid`). Nil when the process table cannot be read.
---@param pid integer
---@return integer[]|nil
function M.children(pid)
  local ok, kids = pcall(vim.api.nvim_get_proc_children, pid)
  if not ok or type(kids) ~= "table" then
    return nil
  end
  local mine = M.started(pid)
  local out = {}
  local windows = platform.is_windows()
  for _, k in ipairs(kids) do
    local s = M.started(k)
    if not (mine and s and s < mine) and not (windows and is_console_host(k)) then
      out[#out + 1] = k
    end
  end
  return out
end

return M
