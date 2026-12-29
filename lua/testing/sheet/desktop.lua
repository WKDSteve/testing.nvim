-- @cache-env TESTING_DESKTOP_DRIVER
---@module 'testing.sheet.desktop'
---@brief Engine "desktop" of a test sheet: the real window of a program, the way a screen reader goes.
---@description
--- The steps go by accessible name to `sheet-driver` (appkit), a process that speaks `testing-sheet-driver/1`; on
--- Windows it uses UI Automation. The driver is `$TESTING_DESKTOP_DRIVER`, else `sheet-driver` on the PATH; without one
--- the sheet is a reported skip, never green. The program comes from `sheets.apps` of `.testing.lua`, the driver gets
--- its process and `window` (a part of the title). A driver whose `level` (command `version`) is below `M.LEVEL` is
--- older than what testing.nvim expects (shots with a frame, missing steps): the run warns once per driver file and
--- goes on. A sheet with a step of `M.STEP_LEVELS` (`press`) or a question of `M.WANT_LEVELS` (`focus`, a fold) is a
--- reported skip on a driver that is too old for it.
--- The step `exit` is not the driver's: this process started the app and sees it end (`testing.sheet.driver_proc`).

local M = {}

---The level of `sheet-driver` this engine expects (appkit `crates/sheet-driver/src/protocol.rs`, `LEVEL`). 1: a shot
---of the client area to its bottom edge (appkit@8e32a85), `scan`, `fill`, `contains`, `close`.
M.LEVEL = 1

---The steps that need a newer driver than `M.LEVEL`, with the level that knows them: a sheet with such a step is a
---reported skip on an older driver. Not a reason to raise `M.LEVEL`, which would warn about every other sheet too. 2:
---`press` (appkit@5c6a2ff). 4: `tray`, `notice`.
---@type table<string, integer>
M.STEP_LEVELS = { press = 2, tray = 4, notice = 4 }

---The same for what a `wait` or `expect` asks: a field of it, or `field=value` for one value. 3: `focus` and the states
---of what folds. An older driver answers `state = "expanded"` with a red step and passes over `focus` in silence, which
---would be a green step that looked at nothing.
---@type table<string, integer>
M.WANT_LEVELS = { focus = 3, ["state=expanded"] = 3, ["state=collapsed"] = 3 }

---The level that knows an app without a window (`window = false` in its entry): an older driver waits for the window
---that never comes, a red sheet that says nothing about the app.
M.NO_WINDOW_LEVEL = 4

---What a driver can: its `level`, 0 for one from before the command `version`; nil and why when it gave no answer.
---@param argv string[]
---@param ms? integer
---@return integer|nil level, string|nil why
function M.level(argv, ms)
  local ok, obj =
    pcall(vim.system, argv, { stdin = '{"cmd":"version"}\n{"cmd":"close"}\n', text = true })
  if not ok then
    return nil, tostring(obj)
  end
  ---@cast obj vim.SystemObj
  local done = obj:wait(ms or 10000)
  local first = (done.stdout or ""):match("[^\r\n]+")
  local dok, answer = pcall(vim.json.decode, first or "")
  if not dok or type(answer) ~= "table" then
    return nil, "no answer to the command version"
  end
  if answer.ok ~= true then
    return 0
  end
  return math.floor(tonumber(answer.level) or 0)
end

---The warning for a driver below `M.LEVEL`, nil for a current one (or one that does not answer: the run says why).
---@param argv string[]
---@param label? string What the warning calls the driver (its path).
---@return string|nil
function M.stale(argv, label)
  local level = M.level(argv)
  if not level or level >= M.LEVEL then
    return nil
  end
  return (
    "warning: the desktop driver %s is older than this testing.nvim expects (level %d, needs %d): shots may show a "
    .. "frame and steps may be missing; install it anew (cargo install --path crates/sheet-driver in appkit on "
    .. "origin/main) or point $TESTING_DESKTOP_DRIVER at a new build"
  ):format(label or argv[1], level, M.LEVEL)
end

---Why a sheet cannot run with this driver: it has a step, or an app without a window, the driver is too old for. Nil
---when it can, and for a driver that does not answer (the run says why). The driver is asked only when the sheet has
---one of these.
---@param s Testing.Sheet
---@param argv string[]
---@param windowless? boolean The app of the sheet shows no window.
---@return string|nil
function M.lacks(s, argv, windowless)
  local action, need
  if windowless then
    action, need = "an app without a window", M.NO_WINDOW_LEVEL
  end
  for _, step in ipairs(s.steps or {}) do
    for a, level in pairs(M.STEP_LEVELS) do
      if step[a] ~= nil and level > (need or 0) then
        action, need = "the step " .. a, level
      end
    end
    local want = step.wait or step.expect
    if type(want) == "table" then
      for asked, level in pairs(M.WANT_LEVELS) do
        local field, value = asked:match("^(%w+)=?(%w*)$")
        local has = want[field] ~= nil and (value == "" or want[field] == value)
        if has and level > (need or 0) then
          action, need = asked .. " in a wait or expect", level
        end
      end
    end
  end
  if not need then
    return nil
  end
  local level = M.level(argv)
  if not level or level >= need then
    return nil
  end
  return (
    "the desktop driver %s does not know %s (level %d, needs %d): build sheet-driver of appkit anew and "
    .. "install it, or point $TESTING_DESKTOP_DRIVER at the new build"
  ):format(argv[#argv], action, level, need)
end

---The drivers already looked at in this editor, by argv and the time of change of the program: one warning each.
---@type table<string, boolean>
local looked = {}

---Warn once about a driver below `M.LEVEL` (`vim.notify`, on stderr in a headless run).
---@param argv string[]
---@param notify? fun(msg: string, level: integer)
---@return string|nil warning
function M.warn_if_stale(argv, notify)
  local stat = vim.uv.fs_stat(argv[1])
  local key = table.concat(argv, "\0") .. "|" .. tostring(stat and stat.mtime.sec or "")
  if looked[key] then
    return nil
  end
  looked[key] = true
  local warning = M.stale(argv, argv[#argv])
  if warning then
    (notify or vim.notify)(warning, vim.log.levels.WARN)
  end
  return warning
end

---@param s Testing.Sheet
---@param opts table As `testing.sheet.driver_proc`, and `desktop_driver` (a path, for specs).
---@param ctx Testing.Sheet.DriverContext
---@return table driver See `testing.sheet.driver_rpc`.
function M.driver(s, opts, ctx)
  return require("testing.sheet.driver_proc").new(s, opts, ctx, {
    label = "desktop driver",
    prepare = function()
      local exe = opts.desktop_driver or vim.uv.os_getenv("TESTING_DESKTOP_DRIVER")
      if not exe or exe == "" then
        exe = vim.fn.exepath(require("testing.start_argv")({ "sheet-driver" })[1])
      end
      if not exe or exe == "" then
        return nil,
          "sheet-driver is not installed (cargo build -p sheet-driver in appkit, $TESTING_DESKTOP_DRIVER)"
      end
      if vim.fn.executable(exe) ~= 1 then
        return nil, ("$TESTING_DESKTOP_DRIVER %s cannot be run"):format(exe)
      end
      M.warn_if_stale({ exe })
      return { exe }, nil
    end,
    lacks = function(argv)
      local apps = s.app and require("testing.sheet.app").config(ctx.root).apps
      local spec = type(apps) == "table" and apps[s.app]
      return M.lacks(s, argv, type(spec) == "table" and spec.window == false)
    end,
    options = function(app)
      return {
        pid = app and app.pid,
        window = app and app.window,
        window_ms = app and app.window_ms,
      }
    end,
  })
end

return M
