-- mdview.nvim: `browser.buffer_colors = { "<folder>" }` groups the open files by the folders below it.
-- lua/mdview/core/buffer_groups.lua, by_folders: the listed folder is taken as given and resolved, the name of the buffer
-- only as it is.
--   nvim --clean -l win-link-probes/mdview.lua <mdview.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("mdview", { branch = "esp/link-named-buffers-2", sha = "6aba0b5" })

P.run(function(real, link)
  P.write(real .. "/one/a.md")
  local groups = require("mdview.core.buffer_groups")
  local defaults = require("mdview.config.browser").defaults
  defaults.buffer_bar, defaults.group_bar = true, true
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local _, name = P.open(c[1] .. "/one/a.md")
    defaults.buffer_colors = { c[2] }
    groups._reset()
    local group = groups.of(name)
    P.case(
      group ~= nil and group.label == "one",
      "a file below the listed folder has its group",
      name,
      c[2],
      group
    )
  end
  -- one folder is one group, whichever way its files were opened
  defaults.buffer_colors = "project"
  vim.fn.mkdir(real .. "/.git", "p")
  groups._reset()
  local _, by_real = P.open(real .. "/one/a.md")
  local a = groups.of(by_real)
  local _, by_link = P.open(link .. "/one/a.md")
  local b = groups.of(by_link)
  P.case(
    a ~= nil and b ~= nil and a.key == b.key,
    "one project is one group",
    by_link,
    by_real,
    { a, b }
  )
end)
