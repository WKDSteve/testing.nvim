---@module 'testing.sheet.attach'
---@brief A desktop sheet in a window that is open already: `attach = { title = "Notes", program = "notes.exe" }`.
---@description
--- In place of an app of `sheets.apps` the sheet names a running program: a part of the title of its window, the file
--- name of the program, or both. The run starts and ends nothing. It asks `sheet-driver` for the open windows, takes the
--- one that fits, as it is (neither sized nor focused), and says in its notes that it ran in a program that was running
--- already: what that program had open is part of the result.
---
--- No such window, or a minimized one: a reported skip, as for any other thing a sheet needs and does not find. More
--- than one: a failure, for no step may go to a window nobody named. Never on CI, and never on the workstation, also not
--- with `TESTING_ALLOW_WORKSTATION=1`: an EDR watches for a program that operates other programs' windows.

local M = {}

local FORM = "attach: { title = <part of the title>, program = <file name> }, one of them at least"

---The steps that need a program this harness started.
local OWN_APP = { "exit", "procs", "control" }

---@class Testing.Sheet.Attach
---@field title? string A part of the title of the window.
---@field program? string The file name of the program (`notes.exe`; the case and a missing `.exe` do not count).

---Why `attach` is wrong in this sheet, nil when it is right.
---@param s table A sheet whose fields have their types, before its default size is set.
---@return string|nil
function M.check(s)
  local spec = s.attach
  if s.engine ~= "desktop" then
    return "attach belongs to a desktop sheet"
  end
  if s.app then
    return "attach names a program that is running: no app beside it"
  end
  if s.sizes then
    return "attach takes the window as it is: no sizes"
  end
  for k, v in pairs(spec) do
    if (k ~= "title" and k ~= "program") or type(v) ~= "string" or vim.trim(v) == "" then
      return FORM
    end
  end
  if next(spec) == nil then
    return FORM
  end
  if spec.program and spec.program:find("[/\\]") then
    return "attach.program: a file name, not a path"
  end
  for i, step in ipairs(s.steps or {}) do
    for _, action in ipairs(OWN_APP) do
      if type(step) == "table" and step[action] ~= nil then
        return ("steps[%d].%s needs an app the sheet starts, not attach"):format(i, action)
      end
    end
  end
  return nil
end

---@param name string
---@return string
local function plain(name)
  return (name:lower():gsub("%.exe$", ""))
end

---What the sheet asks for, in words.
---@param spec Testing.Sheet.Attach
---@return string
function M.words(spec)
  local parts = {}
  if spec.title then
    parts[#parts + 1] = ("%q in its title"):format(spec.title)
  end
  if spec.program then
    parts[#parts + 1] = "the program " .. spec.program
  end
  return table.concat(parts, " and ")
end

---The windows that fit.
---@param windows table[] As the driver lists them (`windows`).
---@param spec Testing.Sheet.Attach
---@return table[]
function M.fitting(windows, spec)
  local out = {}
  for _, w in ipairs(windows) do
    local title = type(w.title) == "string" and w.title or ""
    local program = type(w.program) == "string" and w.program or ""
    if
      (not spec.title or title:find(spec.title, 1, true))
      and (not spec.program or plain(program) == plain(spec.program))
    then
      out[#out + 1] = w
    end
  end
  return out
end

---Why no sheet attaches here, nil when it may.
---@param getenv? fun(name: string): string|nil
---@return string|nil skip, boolean|nil ci
function M.gate(getenv)
  local refused = require("testing.sheet.scan_window").refused(getenv)
  if refused then
    return refused
  end
  if require("testing.sheet.session").under_ci(getenv) then
    return "a sheet with attach works in a program of the person at the machine: never on CI", true
  end
  return nil
end

---Take the window the sheet names.
---@param s Testing.Sheet
---@param sheet table What an `open` command says of the sheet (`id`, `root`, `out_dir`).
---@param request fun(msg: table): table|nil, string|nil As in `testing.sheet.driver_proc`.
---@return Testing.Sheet.OpenResult
function M.open(s, sheet, request)
  local spec = s.attach --[[@as Testing.Sheet.Attach]]
  ---@param msg table
  ---@return table|nil answer, Testing.Sheet.OpenResult|nil failed
  local function ask(msg)
    local answer, why = request(msg)
    if not answer then
      return nil, { failure = "attach: " .. tostring(why) }
    end
    if answer.skip then
      return nil, { skip = tostring(answer.skip) }
    end
    if answer.ok then
      return answer
    end
    local said = tostring(answer.error or answer.reason)
    if said:find("unknown command", 1, true) then
      return nil,
        {
          skip = "the desktop driver knows no running windows yet: build sheet-driver of a newer appkit",
        }
    end
    return nil, { failure = "attach: " .. said }
  end
  local listed, failed = ask({ cmd = "windows" })
  if not listed then
    return failed --[[@as Testing.Sheet.OpenResult]]
  end
  local fit = M.fitting(type(listed.windows) == "table" and listed.windows or {}, spec)
  if #fit == 0 then
    return { skip = ("no open window has %s"):format(M.words(spec)) }
  end
  if #fit > 1 then
    -- how many, not which: the titles are the person's
    return {
      failure = ("attach: %d open windows have %s: name one alone"):format(#fit, M.words(spec)),
    }
  end
  local w = fit[1]
  if w.minimized then
    return { skip = ("the window with %s is minimized: show it first"):format(M.words(spec)) }
  end
  local at
  at, failed = ask({ cmd = "attach", id = w.id, pid = w.pid, sheet = sheet })
  if not at then
    return failed --[[@as Testing.Sheet.OpenResult]]
  end
  local size = type(at.size) == "table" and at.size or {}
  return {
    tag = size.cols and size.rows and ("%dx%d"):format(size.cols, size.rows) or nil,
    note = ("ran in a window that was open already (%s), not in an app the sheet started"):format(
      M.words(spec)
    ),
  }
end

return M
