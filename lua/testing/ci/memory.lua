---@module 'testing.ci.memory'
---@brief Free memory before a check, and memory named as the cause of a run that died of it.
---
--- A full suite starts many child editors at once. On a machine that other sessions and their runs share, the run of
--- 2026-12-12 (OHANA, 2.1 GB of 15.8 GB physical and 1.9 GB virtual memory free) ended INFRA with a line of Neovim
--- errors (`E484 ... state`, `vim.schedule callback: not enough memory`, `E41`) that did not say why. `problem` is asked
--- before a check starts (as `snapshot.space_problem` for the disk); `cause` reads the output of a run that died anyway.
---
--- Windows counts two limits: the physical memory that is available, and the commit charge against the commit limit
--- (RAM plus page file; Task Manager's "committed", `FreeVirtualMemory` of `Win32_OperatingSystem`). A process that
--- cannot commit fails to allocate even with physical memory left, which is what the run above met. Elsewhere only the
--- available physical memory is read (libuv).

local M = {}

---Free physical memory a check needs before it starts. Set from the full suite of testing.nvim, see the commit.
M.MIN_FREE_PHYSICAL = 1024 * 1024 * 1024

---Free virtual memory (Windows: commit limit minus commit charge) a check needs before it starts.
M.MIN_FREE_VIRTUAL = 1024 * 1024 * 1024

---@class Testing.Ci.Memory
---@field physical? number Available physical memory in bytes
---@field physical_total? number
---@field virtual? number Windows: what may still be committed (commit limit minus commit charge), in bytes
---@field virtual_total? number Windows: the commit limit

local win_status ---@type fun(): Testing.Ci.Memory|nil

---The C struct MEMORYSTATUSEX as LuaJIT hands it out (the fields this module reads).
---@class Testing.Ci.MemoryStatusEx
---@field ullTotalPhys number
---@field ullAvailPhys number
---@field ullTotalPageFile number
---@field ullAvailPageFile number

---Windows: GlobalMemoryStatusEx (kernel32), read through LuaJIT's ffi; nil where that is not there.
---@return Testing.Ci.Memory|nil
local function windows_status()
  if not win_status then
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi then
      return nil
    end
    local ok_def = pcall(
      ffi.cdef,
      [[
      typedef struct {
        uint32_t dwLength;
        uint32_t dwMemoryLoad;
        uint64_t ullTotalPhys;
        uint64_t ullAvailPhys;
        uint64_t ullTotalPageFile;
        uint64_t ullAvailPageFile;
        uint64_t ullTotalVirtual;
        uint64_t ullAvailVirtual;
        uint64_t ullAvailExtendedVirtual;
      } testing_memorystatusex;
      int GlobalMemoryStatusEx(testing_memorystatusex *lpBuffer);
    ]]
    )
    -- a second load of this module (a spec that reloads it) finds the type already declared: that is fine
    local ok_t = ok_def or pcall(ffi.typeof, "testing_memorystatusex")
    if not ok_t then
      return nil
    end
    win_status = function()
      local raw =
        ffi.new("testing_memorystatusex", { dwLength = ffi.sizeof("testing_memorystatusex") })
      if ffi.C.GlobalMemoryStatusEx(raw) == 0 then
        return nil
      end
      local st = raw --[[@as Testing.Ci.MemoryStatusEx]]
      return {
        physical = tonumber(st.ullAvailPhys),
        physical_total = tonumber(st.ullTotalPhys),
        virtual = tonumber(st.ullAvailPageFile),
        virtual_total = tonumber(st.ullTotalPageFile),
      }
    end
  end
  local ok, res = pcall(win_status)
  return ok and res or nil
end

---The free memory of this machine now; fields the system cannot tell are nil. Replaced in specs.
---@return Testing.Ci.Memory
M.query = function()
  if require("testing.platform").is_windows() then
    local st = windows_status()
    if st then
      return st
    end
  end
  local uv = vim.uv
  local avail = uv.get_available_memory and uv.get_available_memory() or uv.get_free_memory()
  return { physical = avail, physical_total = uv.get_total_memory() }
end

---@param bytes number
---@return integer
local function mb(bytes)
  return math.floor(bytes / 1024 / 1024)
end

---How `problem` begins, and how `cause` begins: a result that starts with either is not named twice.
M.PROBLEM_PREFIX = "not enough memory:"
M.CAUSE_PREFIX = "the run ran out of memory"

---Why no check should start for lack of memory, nil when there is enough (or the system cannot tell).
---@return string|nil
function M.problem()
  local ok, m = pcall(M.query)
  if not ok or type(m) ~= "table" then
    return nil
  end
  local short = {}
  if m.physical and m.physical < M.MIN_FREE_PHYSICAL then
    short[#short + 1] = ("%d MB physical memory free%s (needs %d MB)"):format(
      mb(m.physical),
      m.physical_total and (" of %d MB"):format(mb(m.physical_total)) or "",
      mb(M.MIN_FREE_PHYSICAL)
    )
  end
  if m.virtual and m.virtual < M.MIN_FREE_VIRTUAL then
    short[#short + 1] = ("%d MB virtual memory free%s (needs %d MB)"):format(
      mb(m.virtual),
      m.virtual_total and (" of %d MB"):format(mb(m.virtual_total)) or "",
      mb(M.MIN_FREE_VIRTUAL)
    )
  end
  if #short == 0 then
    return nil
  end
  return (
    M.PROBLEM_PREFIX
    .. " only %s; the suite starts many child editors at once: let fewer runs go in parallel, "
  ):format(table.concat(short, " and ")) .. "check with --profile=fast, or try again later"
end

---Signs in the output of Neovim that it ran out of memory.
M.SIGNS = { "not enough memory", "E41:", "E41 ", "E342:", "out of memory" }

---The cause to name when a run's output shows that it ran out of memory, nil otherwise.
---@param texts string[]
---@return string|nil
function M.cause(texts)
  for _, t in ipairs(texts) do
    local low = type(t) == "string" and t:lower() or ""
    for _, sign in ipairs(M.SIGNS) do
      if low:find(sign:lower(), 1, true) then
        local m = select(2, pcall(M.query))
        local now = ""
        if type(m) == "table" and m.physical then
          now = (" (free now: %d MB physical%s)"):format(
            mb(m.physical),
            m.virtual and (", %d MB virtual"):format(mb(m.virtual)) or ""
          )
        end
        return (M.CAUSE_PREFIX .. " (%q in its output)%s: let fewer runs go in parallel, "):format(
          sign:gsub("[: ]$", ""),
          now
        ) .. "check with --profile=fast, or try again later"
      end
    end
  end
  return nil
end

return M
