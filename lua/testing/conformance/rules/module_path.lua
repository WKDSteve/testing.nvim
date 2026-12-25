---@module 'testing.conformance.rules.module_path'
---@brief Static rule: the lines that take the working directory out of the module search are the same everywhere.
---@description
--- A script of `scripts/` that starts in a repository of somebody else must not load a module from there
--- (`testing.module_path`). The lines that see to it run before any module can be loaded, so each script carries them:
--- `scaffold/templates/module_path.lua.tpl` is the original, copied in before the first `require`. This rule compares
--- a copy with it and looks where it stands.
---
--- A script without the lines is not reported: whether it needs them depends on where it is started.
---
--- A warning in every repository (K15), so that a new version of the lines makes no gate red before they are copied.

local lua_text = require("testing.discover.lua_text")

local M = {}

---How the code of the lines starts, whatever became of the rest.
local START = "local search = { path = package.path"

---@return string
function M.template()
  local dir = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
  local file = assert(io.open(dir .. "/../../scaffold/templates/module_path.lua.tpl", "rb"))
  local text = file:read("*a"):gsub("\r\n", "\n")
  file:close()
  return text
end

---@param text string A script.
---@param template string
---@return { line: integer, kind: "differs"|"late" }|nil hit nil when the script has no such lines, or good ones.
function M.scan(text, template)
  text = text:gsub("\r\n", "\n")
  local start = text:find(START, 1, true)
  if not start then
    return nil
  end
  local function line_of(at)
    return select(2, text:sub(1, at - 1):gsub("\n", "")) + 1
  end
  local from = text:find(template, 1, true)
  if not from then
    return { line = line_of(start), kind = "differs" }
  end
  local loads = lua_text.code_only(text):find("%f[%w_]require%f[^%w_]")
  if loads and loads < from then
    return { line = line_of(loads), kind = "late" }
  end
  return nil
end

---@type Testing.Conformance.Rule[]
M.rules = {
  {
    id = "MODPATH-01",
    title = "the lines that take the working directory out of the module search are those of testing.nvim",
    gate = "REVIEW",
    severity = "recommended",
    run = function(ctx)
      local items, template = {}, M.template()
      for _, src in ipairs(ctx.sources("scripts")) do
        local hit = M.scan(src.text, template)
        if hit then
          items[#items + 1] = {
            message = hit.kind == "late"
                and "a module is loaded before the lines that take the working directory out of the search"
              or "the lines that take the working directory out of the module search differ from testing.nvim's lua/testing/scaffold/templates/module_path.lua.tpl: copy them again",
            file = src.rel,
            line = hit.line,
            level = "warn",
          }
        end
      end
      return items
    end,
  },
}

return M
