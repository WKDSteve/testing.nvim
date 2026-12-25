-- replacer.nvim: `:ReplaceFNames` renames folders and takes the open buffers along.
-- lua/replacer/fnames.lua, apply(): for a folder the old path and the names of the buffers are compared as they are.
--   nvim --clean -l win-link-probes/replacer.lua <replacer.nvim> <lib.nvim> <ui.nvim>

local P = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/common.lua")
P.load("replacer", { branch = "esp/link-named-buffers", sha = "1412078" }, { "ui" })

P.run(function(real, link)
  local fnames = require("replacer.fnames")
  for i, c in ipairs({ { real, link }, { link, link }, { real, real }, { link, real } }) do
    local cwd = P.slashes(P.cd(c[2]))
    for _, is_dir in ipairs({ true, false }) do
      local old, new =
        ("/old%d%s"):format(i, is_dir and "d" or ""), ("/new%d%s"):format(i, is_dir and "d" or "")
      local tail = is_dir and "/a.txt" or ""
      P.write(real .. old .. tail)
      local buf, name = P.open(c[1] .. old .. tail)
      local _, errors =
        fnames.apply({ { old_path = cwd .. old, new_path = cwd .. new, is_dir = is_dir } })
      local now = P.slashes(vim.api.nvim_buf_get_name(buf))
      local want = new .. tail
      P.case(
        now:sub(-#want) == want,
        is_dir and "the buffer follows the rename of its folder"
          or "the buffer follows the rename of its file",
        name,
        cwd .. old,
        errors[1] or now
      )
    end
  end
  -- the key of the later comparisons (:ReplaceHistory, :ReplaceBatch, :Surround)
  local ok, key = pcall(require, "replacer.util.file_key")
  P.write(real .. "/k.txt")
  for _, c in ipairs(ok and { { real, link }, { link, real } } or {}) do
    local _, name = P.open(c[1] .. "/k.txt")
    P.case(
      key.same_as(name)(c[2] .. "/k.txt"),
      "the asked file is recognised",
      name,
      c[2] .. "/k.txt",
      false
    )
  end
end)
