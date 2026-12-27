---@module 'testing.sheet.helper_proc'
---@brief The helper programs of the harness itself (PowerShell, xclip, wl-copy): started outside the guard of a suite,
---and gone when the wait for them is cut short.
---@description
--- A sheet runs as a case of a suite too, and there `testing.guard` counts what a case starts. What reads the clipboard
--- or lists the windows is the harness at work, not the code under test: no project has to allow it.

local M = {}

---Run `fn` outside a guard that is installed (`testing.guard.suspended`), or as it is without one.
---@param fn fun(): any, any
---@return any, any
function M.unguarded(fn)
  local guard = package.loaded["testing.guard"]
  if type(guard) == "table" and guard.suspended then
    return guard.suspended(fn)
  end
  return fn()
end

---`vim.system` for a helper, never with a program of the current folder (`testing.start_argv`).
---@param argv string[]
---@param opts table
---@return boolean ok
---@return vim.SystemObj|any obj The process, or the error.
function M.start(argv, opts)
  return M.unguarded(function()
    return pcall(vim.system, require("testing.start_argv")(argv), opts)
  end)
end

---Wait for a helper. The time limit of a case raises out of this wait: the helper is killed then, or it would still
---write the clipboard after the session has put the old content back.
---@param obj vim.SystemObj
---@param ms integer
---@return vim.SystemCompleted
function M.wait(obj, ms)
  local ok, done = pcall(obj.wait, obj, ms)
  if not ok then
    pcall(obj.kill, obj, "sigkill")
    error(done, 0)
  end
  return done
end

return M
