---@module 'testing.conformance.checks.k11_globals'
---@brief K11: loading and setting up the plugin creates no new global (PRIN-10).
---@description
--- A key that is in `_G` after `plugin/` was sourced, the plugin required and `setup()` run twice and was
--- not there before. State belongs in a module (getter and setter), not in a global (PRIN-10; the
--- state guard's `lua_globals` category, here as an exact `_G` difference). `vim.g` variables are
--- not globals in this sense.
---
--- A global that a dependency creates (lib.nvim keeps the guards of its autocommands in one, so that they outlive a
--- reload) is a note, not a finding: the plugin never names it and the source of lib.nvim or of one of its `deps`
--- does. A name that nobody spells (put together at run time) stays a finding.
---
--- A global that a Lua module of the editor's own runtime makes while it loads is a note too (Neovim 0.13: `vim.health`
--- and `vim.pack` load one that makes two). What counts is the file that made it (`probe.facts`), never the name: the
--- same name made by the plugin, or given another value by it, is a finding. Do not spell those names in `lua/`:
--- testing.nvim is on the child's runtimepath, and `dependency_of` would take it for the source of them.

local util = require("testing.conformance.util")
local testing_paths = require("testing.paths")
local common = require("testing.conformance.checks.common")

local M = {
  id = "K11",
  title = "no new global",
  rules = { "PRIN-10" },
  kind = "runtime",
  level = "error",
}

---The dependency whose source names `name`: its folder name; nil when none does.
---@param ctx Testing.Conformance.Ctx
---@param name string
---@return string|nil
local function dependency_of(ctx, name)
  local root = testing_paths.norm(ctx.root):lower()
  for _, dir in ipairs((require("testing.conformance.runtime").environment(ctx))) do
    if dir:lower() ~= root then
      for _, sub in ipairs({ "lua", "plugin" }) do
        for rel, kind in testing_paths.dir(dir .. "/" .. sub, { depth = 32 }) do
          local f = kind ~= "directory"
            and rel:sub(-4) == ".lua"
            and io.open(dir .. "/" .. sub .. "/" .. rel, "rb")
          if f then
            local text = f:read("*a") or ""
            f:close()
            if text:find(name, 1, true) then
              return vim.fs.basename(dir)
            end
          end
        end
      end
    end
  end
end

---@param ctx Testing.Conformance.Ctx
---@return Testing.Conformance.Outcome
function M.run(ctx)
  local data, out = common.main(ctx)
  if not data then
    return out --[[@as Testing.Conformance.Outcome]]
  end
  local facts = data.facts2 or data.facts1
  if type(facts) ~= "table" or facts.err then
    return { error = "the child editor reported no facts" }
  end
  local findings, notes = {}, {}
  local own = common.owned(ctx)
  local by_runtime = facts.runtime_globals or {}
  for _, name in ipairs(facts.globals or {}) do
    local dep = not by_runtime[name] and not own(name) and dependency_of(ctx, name)
    if by_runtime[name] then
      notes[#notes + 1] = ("`_G.%s` is a global of Neovim's own runtime (%s)"):format(
        name,
        by_runtime[name]
      )
    elseif dep then
      notes[#notes + 1] = ("`_G.%s` is a global of the dependency %s"):format(name, dep)
    else
      findings[#findings + 1] = util.finding(
        "K11",
        "PRIN-10",
        "error",
        ("the plugin created the global `_G.%s`"):format(name)
      )
    end
  end
  return { findings = findings, notes = notes }
end

return M
