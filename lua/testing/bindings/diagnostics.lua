---@module 'testing.bindings.diagnostics'
---@brief The red cases of a run from the editor as diagnostics at the failing assertion (namespace `testing`).
---@description
--- A run started from this editor (`:Testing run|file|nearest|failed|last|watch`) reads the result IR of the
--- child (`testing.bindings.child.interpret`). Its quickfix items already point at the first failing assertion of
--- each red case (`assertions[].file`/`line`, else the line of the case); the same items become diagnostics here,
--- severity ERROR, source `testing`.
---
--- Every file the run touched (each file a case of the IR names, and each file an item points at) is set anew:
--- the diagnostics of a file that is green now go away, the ones of files the run did not touch stay (a
--- `:Testing nearest` does not wipe what the last full run found elsewhere). A buffer that is not loaded is
--- added (`bufadd`, not loaded), so the diagnostics show when it is opened.
---
--- `setup({ diagnostics = false })` turns it off; `clear()` removes every diagnostic of this namespace.

local testing_paths = require("testing.paths")
local M = {}

---The diagnostic namespace of the run results.
---@return integer
function M.ns()
  return vim.api.nvim_create_namespace("testing")
end

---@param file string
---@return string
local function norm(file)
  return (testing_paths.norm(file):gsub("\\", "/"))
end

---The diagnostics per file of a verdict.
---@param verdict Testing.Child.Verdict
---@return table<string, table[]> by_file Absolute file -> diagnostics (an empty list clears it).
function M.collect(verdict)
  ---@type table<string, table[]>
  local by_file = {}
  for _, file in ipairs(verdict.files or {}) do
    by_file[norm(file)] = by_file[norm(file)] or {}
  end
  for _, item in ipairs(verdict.items or {}) do
    if type(item.filename) == "string" and item.filename ~= "" then
      local file = norm(item.filename)
      local list = by_file[file] or {}
      list[#list + 1] = {
        lnum = math.max((tonumber(item.lnum) or 1) - 1, 0),
        col = 0,
        severity = vim.diagnostic.severity.ERROR,
        source = "testing",
        message = item.text or "failed",
      }
      by_file[file] = list
    end
  end
  return by_file
end

---Set the diagnostics of a verdict (a `run` verdict; others have neither files nor items and change nothing).
---@param verdict Testing.Child.Verdict
---@return integer files How many files were set.
function M.apply(verdict)
  local cfg = require("testing.config").get()
  if cfg.diagnostics == false then
    return 0
  end
  local ns = M.ns()
  local n = 0
  for file, list in pairs(M.collect(verdict)) do
    -- a file without red cases only clears a buffer that exists: a run over hundreds of green specs must not
    -- create a buffer for each of them
    local bufnr = #list > 0 and vim.fn.bufadd(file) or vim.fn.bufnr(file)
    if bufnr ~= -1 then
      -- a line past the end of a loaded buffer (the file changed since) is moved to its last line
      if vim.api.nvim_buf_is_loaded(bufnr) then
        local last = math.max(vim.api.nvim_buf_line_count(bufnr) - 1, 0)
        for _, d in ipairs(list) do
          d.lnum = math.min(d.lnum, last)
        end
      end
      vim.diagnostic.set(ns, bufnr, list)
      n = n + 1
    end
  end
  return n
end

---Remove every diagnostic of the namespace.
function M.clear()
  vim.diagnostic.reset(M.ns())
end

return M
