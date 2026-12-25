-- open.nvim: `:Open viewer` shows a target below the working directory relative to it.
-- lua/open/viewer/init.lua, display_target: the target is taken as given and resolved, getcwd() only as it is.
--   nvim --clean -l win-link-probes/open.lua <open.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("open", { branch = "esp/link-named-buffers", sha = "5bcbae4" })

P.run(function(real, link)
  P.write(real .. "/sub/a.md")
  local viewer = require("open.viewer")
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local cwd = P.cd(c[1])
    local target = c[2] .. "/sub/a.md"
    local got = viewer.display_target({ target = target })
    P.case(
      got == "sub/a.md",
      "a target below the working directory is shown short",
      cwd,
      target,
      got
    )
  end
end)
