---@module 'testing.sheet.scan_window'
---@brief A window that is open already, for `testing sheets scan`: the list of them, and the tree of one.
---@description
--- `testing sheets scan --windows` and `--window <id> [--pick-ms <n>]` ask `sheet-driver` (`testing-sheet-driver/1`,
--- commands `windows` and `attach`) in place of starting an app: nothing of the project runs, its `.testing.lua` is not
--- read. The id of a window is `<process>:<handle>`: a handle alone may belong to another program by now, and the driver
--- refuses it then. The window is read as it is, neither sized nor focused; with `--pick-ms` the person points at an
--- element and a click takes it, which the program does not get.
---
--- Never on the workstation, also not with `TESTING_ALLOW_WORKSTATION=1`: reading other programs' windows is what an
--- EDR watches for.

local M = {}

M.SCHEMA = "testing-windows/1"

---The longest time a person may point (ms).
M.PICK_MAX = 60000

---The process and the handle in the id of a window, nil for another text.
---@param id string
---@return integer|nil pid, string|nil handle
function M.split(id)
  local pid, handle = id:match("^(%d+):(%d+)$")
  if not pid or #pid > 10 or #handle > 20 then
    return nil
  end
  return tonumber(pid), handle
end

---Why this machine reads no running window, nil when it may.
---@param getenv? fun(name: string): string|nil
---@return string|nil
function M.refused(getenv)
  local workstation, problem = require("testing.machine").is_workstation(getenv)
  if workstation == false then
    return nil
  end
  return problem
    or "the windows of running programs are not read on the workstation (NVIM_MACHINE_ROLE=workstation)"
end

---@param answer table|nil
---@param why string|nil
---@return table|nil answer, string|nil failure, string|nil skip
local function judged(answer, why)
  if not answer then
    return nil, why
  end
  if answer.skip then
    return nil, nil, tostring(answer.skip)
  end
  if not answer.ok then
    local said = tostring(answer.error or answer.reason)
    if said:find("unknown command", 1, true) then
      said = said
        .. " (this driver knows no running windows yet: build sheet-driver of a newer appkit)"
    end
    return nil, said
  end
  return answer
end

---Runs `body` with a driver that opened nothing; it is closed afterwards.
---@param root string
---@param deps Testing.Sheet.ScanDeps
---@param body fun(ask: fun(msg: table, ms?: integer): table|nil, string|nil, string|nil): table|nil, string|nil, string|nil
---@return table|nil data, string|nil failure, string|nil skip
local function with_driver(root, deps, body)
  local s = { id = "scan", title = "scan", engine = "desktop", steps = {} }
  local ctx = {
    root = root,
    cancelled = function()
      return false
    end,
  }
  local make = deps.driver or require("testing.sheet.desktop").driver
  local drv = make(s, vim.tbl_extend("force", { root = root }, deps.driver_opts or {}), ctx)
  local ok, data, failure, skip = pcall(function()
    local res = drv.begin()
    if res then
      return nil, res.failure, res.skip
    end
    return body(function(msg, ms)
      return judged(drv.ask(msg, ms))
    end)
  end)
  drv.close()
  if not ok then
    return nil, tostring(data)
  end
  return data, failure, skip
end

---The windows of the running programs, as `testing-windows/1`.
---@param root string
---@param deps Testing.Sheet.ScanDeps
---@return table|nil doc, string|nil failure, string|nil skip
function M.list(root, deps)
  return with_driver(root, deps, function(ask)
    local answer, failure, skip = ask({ cmd = "windows" })
    if not answer then
      return nil, failure, skip
    end
    local windows = {}
    for _, w in ipairs(type(answer.windows) == "table" and answer.windows or {}) do
      windows[#windows + 1] = {
        id = ("%d:%s"):format(w.pid, w.id),
        title = tostring(w.title),
        program = type(w.program) == "string" and w.program or "",
        minimized = w.minimized == true,
      }
    end
    return { schema = M.SCHEMA, windows = windows }
  end)
end

---The tree of one of them, as the driver's `scan` gives it, with `size` (the window's) and what was pointed at.
---@param o { window: string, max?: integer, pick_ms?: integer, wait_ms?: integer }
---@param root string
---@param deps Testing.Sheet.ScanDeps
---@return table|nil data, string|nil failure, string|nil skip
function M.read(o, root, deps)
  local pid, handle = M.split(o.window)
  return with_driver(root, deps, function(ask)
    local at, failure, skip = ask({ cmd = "attach", id = handle, pid = pid })
    if not at then
      return nil, failure, skip
    end
    if o.wait_ms and o.wait_ms > 0 then
      vim.wait(o.wait_ms)
    end
    local data
    data, failure, skip =
      ask({ cmd = "scan", max = o.max or 500, pick_ms = o.pick_ms }, 60000 + (o.pick_ms or 0))
    if not data then
      return nil, failure, skip
    end
    data.size = at.size
    return data
  end)
end

return M
