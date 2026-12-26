---@module 'testing.ci.unchecked'
---@brief Whether a red step broke off before it could check anything (pure).
---@description
--- A step of a repository (`cargo deny`, a fetch, an install) that cannot get at its lock or its data says so and
--- exits like a step that found a fault. Compared as a whole it is then red at the commit and at the base alike and
--- counts as `known-red`, though nothing was looked at. The sentences below say that the step did not get that far;
--- such a step is `infra`: no verdict. Only asked of a step whose output names no finding.

local M = {}

---Lower case, plain text. Each is what a tool says when it gives up, not what a check reports.
local SIGNS = {
  -- locks
  "index.lock': file exists",
  "failed to acquire advisory database lock",
  "failed to acquire package cache lock",
  -- the advisory database of `cargo deny` / `cargo audit`
  "failed to fetch advisory database",
  "failed to load advisory database",
  "failed to open advisory database",
  "unable to fetch advisory database",
  -- no network
  "could not resolve host",
  "couldn't resolve host",
  "temporary failure in name resolution",
  "network is unreachable",
  "spurious network error",
  "getaddrinfo enotfound",
  "getaddrinfo eai_again",
}

---The line that says the step did not check, nil when none does.
---@param lines string[] The last lines of the step's output.
---@return string|nil
function M.why(lines)
  for _, line in ipairs(lines) do
    local low = line:lower()
    for _, sign in ipairs(SIGNS) do
      if low:find(sign, 1, true) then
        return vim.trim(line)
      end
    end
  end
  return nil
end

return M
