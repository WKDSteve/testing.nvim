-- gopath.nvim: the text of a file that is open and not saved counts, not the one on disk.
-- lua/gopath/util/file_lines.lua, loaded(): the folder of the path is resolved, the name of the buffer only taken as it is.
--   nvim --clean -l win-link-probes/gopath.lua <gopath.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("gopath", { branch = "esp/link-named-buffers", sha = "1253d4a" })

P.run(function(real, link)
  P.write(real .. "/a.md", { "on disk" })
  local file_lines = require("gopath.util.file_lines")
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local buf, name = P.open(c[1] .. "/a.md")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "typed" })
    local path = c[2] .. "/a.md"
    local got = file_lines.read(path)
    P.case(
      got ~= nil and got[1] == "typed",
      "the unsaved text of the open file is read",
      name,
      path,
      got
    )
  end
end)
