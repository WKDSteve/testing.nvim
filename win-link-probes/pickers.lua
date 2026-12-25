-- pickers.nvim, three places:
--   lua/pickers/entry_actions/relative.lua, shortest(): the entry is resolved, the folder of the buffer and getcwd() are not.
--   lua/pickers/browse/init.lua, rename(): the old path is resolved, the name of the buffer is not.
--   lua/pickers/smart/frecency.lua: a visit is stored under the name of the buffer and asked for by the path of the entry.
--   nvim --clean -l win-link-probes/pickers.lua <pickers.nvim> <lib.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("pickers", { branch = "esp/link-named-buffers", sha = "1868152" })

P.run(function(real, link, root)
  local COMBOS = { { real, link }, { link, link }, { real, real }, { link, real } }
  P.write(real .. "/a.md")
  P.write(real .. "/b.md")
  local relative = require("pickers.entry_actions.relative")
  for _, c in ipairs(COMBOS) do
    local _, name = P.open(c[1] .. "/a.md")
    local entry = c[2] .. "/b.md"
    local got = relative.dotted(entry, vim.fn.fnamemodify(name, ":p:h"))
    P.case(got == "./b.md", "a link to the neighbour of the open file is short", name, entry, got)
  end
  for _, c in ipairs(COMBOS) do
    local cwd = P.cd(c[1])
    local entry = c[2] .. "/b.md"
    local got = relative.to_cwd(entry)
    P.case(
      P.slashes(got) == "b.md",
      "an entry below the working directory is short",
      cwd,
      entry,
      got
    )
  end
  local browse = require("pickers.browse")
  for i, c in ipairs(COMBOS) do
    local old, new = ("/old%d.md"):format(i), ("/new%d.md"):format(i)
    P.write(real .. old)
    local buf, name = P.open(c[1] .. old)
    local ok, err = browse.rename(c[2] .. old, c[2] .. new)
    local now = vim.api.nvim_buf_get_name(buf)
    P.case(
      ok and P.slashes(now):sub(-#new) == new,
      "the buffer follows a rename",
      name,
      c[2] .. old,
      err or now
    )
  end
  local frecency = require("pickers.smart.frecency")
  local cfg = { smart = { frecency = { enabled = true, dir = root .. "/store" } } }
  for i, c in ipairs({ { real, link }, { link, real } }) do
    local file = ("/visited%d.md"):format(i)
    P.write(real .. file)
    local cwd = P.cd(c[2])
    local _, name = P.open(c[1] .. file)
    frecency.record(cfg, vim.fs.normalize(name, { expand_env = false }))
    local entry = vim.fs.normalize(cwd, { expand_env = false }) .. file
    local score = frecency.score(cfg, entry)
    P.case(
      score > 0,
      "a visited file ranks higher in the search below the working directory",
      name,
      entry,
      score
    )
  end
end)
