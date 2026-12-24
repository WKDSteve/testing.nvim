---@module 'testing.bindings.announce'
---@brief `User TestingRunDone`: tell the rest of the editor that a run started from it has ended.
---@description
--- A statusline or a tree reads the result again when it hears this event instead of looking every few seconds.
--- Called where a child of the editor ends (`testing.bindings.child`, `testing.bindings.debug`, `testing.ci.editor`);
--- the driver itself (`scripts/testing.lua`: a terminal, the CI, the hub) never comes here, so nothing changes there.
---
--- `data` of the event (a contract, described in docs/BINDINGS.md):
---   root     string                             the project, absolute, forward slashes
---   kind     "run"|"ci"                         a run of specs, or the pipeline (`:Testing ci`)
---   verdict  "green"|"partial"|"red"|"none"     `partial`: a green pipeline that left steps out; `none`: no verdict
---   ms       integer                            how long the child ran

local testing_paths = require("testing.paths")
local M = {}

---@alias Testing.Announce.Verdict "green"|"partial"|"red"|"none"

---@class Testing.Announce.Data
---@field root string
---@field kind "run"|"ci"
---@field verdict Testing.Announce.Verdict
---@field ms integer

---The verdict of a run of specs: the exit code of the driver (0 green, 1 red, anything else says nothing).
---@param res { code?: integer, signal?: integer }
---@return Testing.Announce.Verdict
function M.of_run(res)
  if res.signal and res.signal ~= 0 then
    return "none"
  end
  return res.code == 0 and "green" or res.code == 1 and "red" or "none"
end

local OF_CI = { green = "green", ["green-partial"] = "partial", red = "red" }

---The verdict of a pipeline run: the one of its document (`testing-ci/1`), nil when there is none.
---@param doc table|nil
---@return Testing.Announce.Verdict
function M.of_ci(doc)
  return type(doc) == "table" and doc.schema == "testing-ci/1" and OF_CI[doc.verdict] or "none"
end

---Send the event, later on the main loop: the caller goes on first, and an autocommand that raises cannot stop it.
---@param kind "run"|"ci"
---@param root string
---@param verdict Testing.Announce.Verdict
---@param t0 integer `vim.uv.hrtime()` at the start of the child.
function M.done(kind, root, verdict, t0)
  local data = {
    root = (testing_paths.norm(root):gsub("(.)/+$", "%1")),
    kind = kind,
    verdict = verdict,
    ms = math.floor((vim.uv.hrtime() - t0) / 1e6 + 0.5),
  }
  vim.schedule(function()
    -- the component answers from its cache for a few seconds: who draws on this event wants the new result
    local statusline = package.loaded["testing.statusline"]
    if kind == "run" and statusline then
      pcall(statusline.expire, data.root)
    end
    pcall(vim.api.nvim_exec_autocmds, "User", {
      pattern = "TestingRunDone",
      modeline = false,
      data = data,
    })
  end)
end

return M
