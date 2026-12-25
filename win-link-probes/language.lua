-- language.nvim: `native.scan_scope({ kind = "path" })` and `{ kind = "cwd" }` look through the open buffers of a folder.
-- lua/language/spell/providers/native.lua, collect_loaded_under: the folder is taken as given and resolved, the name of
-- the buffer only as it is.
--   nvim --clean -l win-link-probes/language.lua <language.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("language", { branch = "esp/link-named-buffers", sha = "49f637d" })

P.run(function(real, link)
  P.write(real .. "/a.md", { "zzqxa" })
  local native = require("language.spell.providers.native")
  local function found(scope)
    local n = 0
    for _, issue in ipairs(native.scan_scope(scope, {})) do
      n = n + (issue.word == "zzqxa" and 1 or 0)
    end
    return n
  end
  for _, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local _, name = P.open(c[1] .. "/a.md")
    local n = found({ kind = "path", path = c[2] })
    P.case(n == 1, "the open file of a folder is scanned", name, c[2], n)
  end
  for _, c in ipairs({ { real, link }, { link, real } }) do
    local _, name = P.open(c[1] .. "/a.md")
    local cwd = P.cd(c[2])
    local n = found({ kind = "cwd" })
    P.case(n == 1, "the open file of the working directory is scanned", name, cwd, n)
  end
end)
