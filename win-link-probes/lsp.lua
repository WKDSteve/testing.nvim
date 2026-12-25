-- lsp.nvim: `attach.workspace_diagnostics_projects` / `:LspProject` switch the diagnostics of a project off.
-- lua/lsp/core/workspace_projects.lua, place(): only a project that was named through the link is known under both names;
-- one named by its real folder does not cover a file that is opened through a link to it.
--   nvim --clean -l win-link-probes/lsp.lua <lsp.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("lsp", { branch = "esp/link-named-buffers", sha = "35ba6c4" })

P.run(function(real, link)
  P.write(real .. "/a.md")
  local MODULE = "lsp.core.workspace_projects"
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local _, name = P.open(c[1] .. "/a.md")
    package.loaded[MODULE] = nil
    local projects = require(MODULE)
    projects.seed({ [c[2]] = false })
    local state = projects.state_of(name)
    P.case(state == false, "the project of the file is switched off", name, c[2], state)
    P.case(projects.contains(c[2], name), "the file is in the project", name, c[2], false)
  end
  -- `:LspProject .`
  for _, c in ipairs({ { real, link }, { link, real } }) do
    local _, name = P.open(c[1] .. "/a.md")
    local cwd = P.cd(c[2])
    package.loaded[MODULE] = nil
    local projects = require(MODULE)
    projects.set(assert(projects.resolve(".")), false)
    local state = projects.state_of(name)
    P.case(state == false, "the project of the working directory is switched off", name, cwd, state)
  end
end)
