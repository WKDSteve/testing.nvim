---@module 'testing.kit.wait'
---@brief B5: wait with a purpose (docs/KIT.md): `wait_until` checks, `settle` sleeps on purpose.

local M = {}

M.DEFAULT_MS = 2000
M.MAX_MS = 600000

---@param ms any
---@param what string
---@return integer
local function ms_of(ms, what)
  if type(ms) ~= "number" or ms < 0 or ms > M.MAX_MS or ms % 1 ~= 0 then
    error(("testing.kit: %s: a whole number of ms from 0 to %d"):format(what, M.MAX_MS), 3)
  end
  return ms
end

---Wait until `pred()` is truthy and return its value; if it is not within `opts.timeout` ms (default 2000), a failed
---check `<what>: not true after <ms> ms` in the open case (without a runner: an error `FAIL ...`), and `nil`.
---@class Testing.Kit.WaitOpts
---@field timeout? integer Milliseconds, default 2000.
---@field what? string What is waited for, in the failure.
---@field interval? integer Milliseconds between the checks.

---@param pred fun(): any
---@param opts? Testing.Kit.WaitOpts
---@return any value
function M.wait_until(pred, opts)
  if type(pred) ~= "function" then
    error("testing.kit: wait_until(pred, opts) takes a function", 2)
  end
  opts = opts or {}
  local timeout = ms_of(opts.timeout or M.DEFAULT_MS, "wait_until timeout")
  local interval = ms_of(opts.interval or 10, "wait_until interval")
  local value
  local done = vim.wait(timeout, function()
    value = pred()
    return value and true or false
  end, interval)
  local kit = require("testing.kit")
  local what = opts.what or "the condition"
  if done then
    kit.check(true, what)
    return value
  end
  kit.fail(("%s: not true after %d ms"):format(what, timeout))
  return nil
end

---Sleep `ms` on purpose (the event loop runs meanwhile): what `vim.wait(ms, function() return false end)` means.
---@param ms integer
function M.settle(ms)
  vim.wait(ms_of(ms, "settle"), function()
    return false
  end)
end

return M
