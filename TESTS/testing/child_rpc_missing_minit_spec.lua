-- TESTS/testing/child_rpc_missing_minit_spec.lua -- a child of the rpc driver (`testing.rpc`) whose init file is not
-- there says which file, relative to the root, instead of dying with an exit code.

return function(H)
  local ok = H.ok
  local dir = vim.fs.normalize(vim.fn.tempname()) .. "-nominit"
  vim.fn.mkdir(dir, "p")

  local child, err = require("testing.rpc").spawn({
    root = dir,
    minit = dir .. "/TESTS/minimal_init.lua",
    guard = false,
    call_timeout_ms = 20000,
  })
  if child then
    child.kill()
  end
  ok(not child, "no child without its init file")
  ok(
    tostring(err):find("the init file TESTS/minimal_init.lua is not there", 1, true) ~= nil,
    "the message names the file: " .. tostring(err)
  )
end
