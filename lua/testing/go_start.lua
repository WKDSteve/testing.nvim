---@module 'testing.go_start'
-- testing.go_start -- `gh` answers in time on a full Windows machine: its Go runtime starts without asynchronous
-- preemption for the commands that ask git and GitHub while somebody waits.

---@brief Set `GODEBUG=asyncpreemptoff=1` for the children of the light `ci` commands, on Windows.
---
--- On a Windows machine with every core busy a Go program took 10 to 37 s for `--version`, while git, curl and node
--- answered in 0.1 to 0.3 s next to it; with asynchronous preemption off the same `gh` took 1 to 7 s (measured
--- 2026-12-25). Go then preempts a goroutine only where it calls a function, which a short command does all the time.
--- `gh` runs for the token, for every fetch and push (its git credential helper) and for `gh api`.
---
--- Only the commands of `priority.LIGHT_CI`: a suite keeps the environment its user gave it. A `GODEBUG` that names
--- the setting itself decides, any other one is kept and gets it appended.

local M = {}

M.ENV = "GODEBUG"
M.KEY = "asyncpreemptoff"

---The value to set, or nil when there is nothing to set.
---@param args string[]
---@param current string|nil The value of `GODEBUG` now.
---@param windows boolean
---@return string|nil value
function M.decide(args, current, windows)
  if not windows then
    return nil
  end
  local priority = require("testing.priority")
  local cmd, sub = priority.command(args)
  if cmd ~= "ci" or not vim.tbl_contains(priority.LIGHT_CI, sub) then
    return nil
  end
  local want = M.KEY .. "=1"
  if not current or current == "" then
    return want
  end
  for _, item in ipairs(vim.split(current, ",", { plain = true })) do
    if vim.startswith(vim.trim(item), M.KEY .. "=") then
      return nil
    end
  end
  return current .. "," .. want
end

---Set it for this process, whose children inherit it, when `decide` says so. Only the command-line entry calls it.
---@param args string[]
---@param lookup fun(name: string): string|nil
---@param set? fun(name: string, value: string) `vim.uv.os_setenv` (a fake in the specs)
---@param windows? boolean whether this is Windows (default: the running system)
---@return boolean set
function M.apply(args, lookup, set, windows)
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  local value = M.decide(args, lookup("GODEBUG"), windows)
  if not value then
    return false
  end
  local put = set or vim.uv.os_setenv
  put(M.ENV, value)
  return true
end

return M
