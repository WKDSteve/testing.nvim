-- TESTS/testing/surface_view_edit_spec.lua -- the jump of the matrix view opens the file it names, also one whose name
-- or folder a command line would read (`(group)`, `&`, a backtick, `$HOME`), from a path with backslashes on Windows.

return function(t)
  local eq = t.eq
  local view = require("testing.surface.view")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-edit"
  local names =
    { "(group)/a.lua", "&b.lua", "`c.lua", ";d.lua", "^e.lua", "$HOME.lua", "f g#%.lua" }
  local before = vim.api.nvim_get_current_buf()
  local scratch = vim.api.nvim_create_buf(false, true)
  -- an empty unnamed buffer would be reused (renamed) by `:edit`
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "before the jump" })
  vim.api.nvim_set_current_buf(scratch)
  local passed, err = pcall(function()
    for i, name in ipairs(names) do
      local path = root .. "/" .. name
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      local f = assert(io.open(path, "wb"))
      f:write("file " .. i .. "\n")
      f:close()
      if vim.fn.has("win32") == 1 then
        path = (path:gsub("/", "\\"))
      end
      view.edit(path)
      eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "file " .. i }, "the file itself: " .. name)
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_set_current_buf(scratch)
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end)
  if vim.api.nvim_buf_is_valid(before) then
    vim.api.nvim_set_current_buf(before)
  end
  vim.api.nvim_buf_delete(scratch, { force = true })
  vim.fn.delete(root, "rf")
  if not passed then
    error(err, 0)
  end
end
