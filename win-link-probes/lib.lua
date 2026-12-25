-- lib.nvim: `dev.reload.watch({ lua_dir = "<folder>" })` reloads a module after its file was saved.
-- lua/lib/nvim/dev/reload.lua: the folder is taken as given and resolved, the name of the saved buffer only as it is.
--   nvim --clean -l win-link-probes/lib.lua <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("lib", { branch = "esp/lib-entry-key", sha = "c187267a" })

P.run(function(real, link)
  P.write(real .. "/winlink.lua", { "return 1" })
  local reload = require("lib.nvim.dev.reload")
  local reloaded
  reload.module = function(name)
    reloaded = name
  end
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    reload.watch({ lua_dir = c[2] })
    reloaded = nil
    local _, name = P.open(c[1] .. "/winlink.lua")
    vim.cmd("silent write")
    P.case(reloaded == "winlink", "a saved module is loaded again", name, c[2], reloaded)
  end
end)
