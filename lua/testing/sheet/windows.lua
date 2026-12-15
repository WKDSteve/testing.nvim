---@module 'testing.sheet.windows'
---@brief The `window` step of a test sheet, and `close` outside a desktop sheet: a window of another program comes up,
---is checked and closed again.
---@description
--- What "opens in the default program" really does: `window = "<a part of the title>"` waits until a window of one of
--- the programs in `process` shows that title, in the state `state` (`"visible"`, the default; `"front"`;
--- `"minimized"`). Which program is the default depends on the machine, so the sheet names the ones it allows.
---
--- A window that was open before the run does not count, unless its title changed since (a browser that opens a page
--- in a tab of a window it had). `close = "<a part of the title>"` asks the one window of that title that came up
--- during the run to close, as its close button does (UI Automation, never a kill), and waits until it is gone; a
--- window that was open before the run is never closed.
---
--- The steps open real programs on the screen of the person at the machine: never on CI (a reported skip, no failure
--- of a feature sheet), and Windows only so far (`windows.ps1` through `testing.sheet.powershell`). In a desktop
--- sheet `close` stays the driver's (the window of its own app); `window` is this module's in every engine.

local M = {}

M.STATES = { "visible", "front", "minimized" }
---How long a `window` waits by default (ms): a program that starts cold (a PDF reader) takes seconds.
M.DEFAULT_WAIT_MS = 15000
---How long a closed window may take to go (ms).
M.GONE_MS = 5000

---@class Testing.Sheet.Window
---@field handle string
---@field pid integer
---@field process string
---@field state string `Normal`, `Maximized`, `Minimized` or "" (no window pattern).
---@field offscreen boolean
---@field front boolean
---@field title string

---@class Testing.Sheet.WindowsBackend
---@field list fun(): Testing.Sheet.Window[]|nil, string|nil
---@field close fun(handle: string): boolean|nil, string|nil True when asked; false when there is no such window.

---Whether this step is one of this module's in a sheet of this engine (`close` of a desktop target is the driver's).
---@param step table
---@param engine string The sheet's engine.
---@return boolean
function M.owns(step, engine)
  if step.window ~= nil then
    return true
  end
  if step.close == nil then
    return false
  end
  return engine == "rpc" or (engine == "multi" and step.on == nil)
end

---Whether a sheet has a step of this module.
---@param s Testing.Sheet
---@return boolean
function M.uses(s)
  for _, step in ipairs(s.steps or {}) do
    if type(step) == "table" and M.owns(step, s.engine) then
      return true
    end
  end
  return false
end

---Why the steps do not run here; nil when they do. The second value is `"ci"` when the reason is CI itself.
---@param opts? { getenv?: (fun(name: string): string|nil), windows?: boolean, backend?: table }
---@return string|nil why, "ci"|nil kind
function M.gate(opts)
  opts = opts or {}
  if require("testing.sheet.session").under_ci(opts.getenv) then
    return "a window step opens real programs: never on CI", "ci"
  end
  if opts.backend then
    return nil
  end
  local missing = require("testing.sheet.powershell").missing(opts.windows)
  return missing and ("the windows of other programs: " .. missing) or nil
end

---The lines of `windows.ps1 list` as windows.
---@param text string
---@return Testing.Sheet.Window[]
function M.parse(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    local handle, pid, process, state, offscreen, front, title =
      line:match("^(%d+)\t(%d+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([01])\t(.*)$")
    if handle and handle ~= "0" then
      out[#out + 1] = {
        handle = handle,
        pid = tonumber(pid) --[[@as integer]],
        process = process,
        state = state,
        offscreen = offscreen == "True",
        front = front == "1",
        title = title,
      }
    end
  end
  return out
end

---The backend of Windows.
---@return Testing.Sheet.WindowsBackend
function M.windows_backend()
  local ps = require("testing.sheet.powershell")
  local B = {}
  function B.list()
    local file = vim.fn.tempname() .. "-windows.tsv"
    local code, err = ps.run("windows", {
      TESTING_WIN_OP = "list",
      TESTING_WIN_OUT = (file:gsub("/", "\\")),
    }, "list the windows")
    if err then
      return nil, err
    end
    local f = code == 0 and io.open(file, "rb")
    if not f then
      return nil, "the list of windows was not written"
    end
    local text = f:read("*a")
    f:close()
    os.remove(file)
    return M.parse(text:gsub("^\239\187\191", ""))
  end
  function B.close(handle)
    local code, err = ps.run("windows", {
      TESTING_WIN_OP = "close",
      TESTING_WIN_HANDLE = handle,
    }, "close a window")
    if err then
      return nil, err
    end
    return code == 0
  end
  return B
end

---A process name as a sheet writes it: without `.exe`, lower case.
---@param name string
---@return string
local function bare(name)
  return (name:lower():gsub("%.exe$", ""))
end

---@class Testing.Sheet.Windows
---@field backend Testing.Sheet.WindowsBackend
---@field before table<string, string> The windows open when the run began: handle -> title.
local W = {}
W.__index = W

---@param opts? { backend?: Testing.Sheet.WindowsBackend }
---@return Testing.Sheet.Windows
function M.new(opts)
  opts = opts or {}
  return setmetatable({ backend = opts.backend or M.windows_backend(), before = {} }, W)
end

---Remember the windows open now: they do not count, unless their title changes.
---@return string|nil err
function W:baseline()
  local list, err = self.backend.list()
  if not list then
    return err
  end
  self.before = {}
  for _, w in ipairs(list) do
    self.before[w.handle] = w.title
  end
  return nil
end

---Whether a window came up in the run (new, or an old one with another title now).
---@param w Testing.Sheet.Window
---@return boolean
function W:fresh(w)
  local was = self.before[w.handle]
  return was == nil or was ~= w.title
end

---@param w Testing.Sheet.Window
---@param state string
---@return boolean
local function in_state(w, state)
  if state == "minimized" then
    return w.state == "Minimized"
  end
  local visible = w.state ~= "Minimized" and not w.offscreen
  if state == "front" then
    return visible and w.front
  end
  return visible
end

---One line about a window, for a reason.
---@param w Testing.Sheet.Window
---@return string
local function describe(w)
  local state = w.state ~= "" and w.state or "no state"
  return ("%s %q (%s%s)"):format(w.process, w.title, state:lower(), w.front and ", in front" or "")
end

---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return fun(ms: integer), fun(): number
local function clock(opts)
  opts = opts or {}
  local sleep = opts.sleep or function(ms)
    vim.wait(ms)
  end
  local now = opts.now or function()
    return vim.uv.hrtime() / 1e6
  end
  return sleep, now
end

---Wait for the window of a `window` step.
---@param step table
---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return { reason?: string }
function W:wait_window(step, opts)
  local sleep, now = clock(opts)
  local allowed = {}
  for _, p in ipairs(step.process) do
    allowed[bare(p)] = true
  end
  local part = step.window:lower()
  local state = step.state or "visible"
  local limit = step.timeout or M.DEFAULT_WAIT_MS
  local start = now()
  local near
  while true do
    local list, err = self.backend.list()
    if not list then
      return { reason = "windows: " .. tostring(err) }
    end
    near = nil
    for _, w in ipairs(list) do
      if allowed[bare(w.process)] and w.title:lower():find(part, 1, true) and self:fresh(w) then
        if in_state(w, state) then
          return {}
        end
        near = w
      end
    end
    if now() - start >= limit then
      break
    end
    sleep(250)
  end
  if near then
    return {
      reason = ("the window is there but not %s: %s"):format(state, describe(near)),
    }
  end
  return {
    reason = ("no new window of %s with %q in its title in %d ms"):format(
      table.concat(step.process, ", "),
      step.window,
      limit
    ),
  }
end

---Close the one window of a `close` step that came up during the run.
---@param step table
---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return { reason?: string }
function W:close_window(step, opts)
  local sleep, now = clock(opts)
  local part = step.close:lower()
  local limit = step.timeout or M.GONE_MS
  local list, err = self.backend.list()
  if not list then
    return { reason = "windows: " .. tostring(err) }
  end
  local mine, old = {}, nil
  for _, w in ipairs(list) do
    if w.title:lower():find(part, 1, true) then
      if self.before[w.handle] == nil then
        mine[#mine + 1] = w
      else
        old = old or w
      end
    end
  end
  if #mine == 0 then
    if old then
      return {
        reason = ("%s was open before the run: it is not closed"):format(describe(old)),
      }
    end
    return { reason = ("no window with %q in its title came up in the run"):format(step.close) }
  end
  if #mine > 1 then
    return {
      reason = ("%d windows with %q in their title came up (%s): which one?"):format(
        #mine,
        step.close,
        describe(mine[1])
      ),
    }
  end
  local target = mine[1]
  local asked, cerr = self.backend.close(target.handle)
  if asked == nil then
    return { reason = "close: " .. tostring(cerr) }
  end
  if not asked then
    return { reason = ("%s cannot be asked to close"):format(describe(target)) }
  end
  local start = now()
  while true do
    local now_list, lerr = self.backend.list()
    if not now_list then
      return { reason = "windows: " .. tostring(lerr) }
    end
    local still = false
    for _, w in ipairs(now_list) do
      still = still or w.handle == target.handle
    end
    if not still then
      return {}
    end
    if now() - start >= limit then
      return {
        reason = ("%s is still open %d ms after it was asked to close (does it ask something?)"):format(
          describe(target),
          limit
        ),
      }
    end
    sleep(250)
  end
end

---Run a step of this module.
---@param step table
---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return { reason?: string }
function W:run(step, opts)
  if step.window ~= nil then
    return self:wait_window(step, opts)
  end
  return self:close_window(step, opts)
end

return M
