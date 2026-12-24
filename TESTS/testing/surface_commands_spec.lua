-- TESTS/testing/surface_commands_spec.lua -- testing.surface.commands: every user command with its Lua handler, also in
-- Neovim 0.11, whose `nvim_get_commands()` does not name it.

return function(H)
  local eq = H.eq
  local commands = require("testing.surface.commands")

  local function global() end
  local function described() end
  local function shadowed() end
  local function local_one() end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_create_user_command("TscPlain", global, {})
  vim.api.nvim_create_user_command(
    "TscDescribed",
    described,
    { desc = "<Lua 1: no.lua:1>", bang = true, nargs = "*", range = true, complete = "file" }
  )
  local no_file = assert(loadstring("return function() end"))()
  vim.api.nvim_create_user_command("TscNoFile", no_file, {})
  vim.api.nvim_create_user_command("TscString", "let g:tsc = 1", {})
  vim.api.nvim_create_user_command("TscBoth", shadowed, {})
  vim.api.nvim_buf_create_user_command(buf, "TscBoth", local_one, { bar = true })

  local all = commands.get()
  eq(all.TscPlain.callback == global, true, "a command made in Lua has its function")
  eq(
    all.TscDescribed.callback == described,
    true,
    "one with a description, flags and arguments too"
  )
  eq(all.TscNoFile.callback == no_file, true, "and one whose code is in no file")
  eq(all.TscString.callback, nil, "a command given as a string has none")
  eq(all.TscBoth.callback == shadowed, true, "a global command is not the buffer's of that name")
  local own = commands.get(buf)
  eq(own.TscBoth.callback == local_one, true, "nor the other way round")
  eq(vim.tbl_keys(own), { "TscBoth" }, "a buffer has its own only")

  for _, name in ipairs({ "TscPlain", "TscDescribed", "TscNoFile", "TscString", "TscBoth" }) do
    vim.api.nvim_del_user_command(name)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end
