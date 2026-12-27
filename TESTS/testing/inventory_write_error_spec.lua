-- TESTS/testing/inventory_write_error_spec.lua -- `testing inventory --json=<file>` on a disk that takes nothing: it
-- fails and names no file as written.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, ok = H.eq, H.ok
  local inv = require("testing.inventory")
  -- a device that refuses every write, as a full disk does; where there is none the case is not checked
  local st = vim.uv.fs_stat("/dev/full")
  if not st or st.type ~= "char" then
    print("n/a  no /dev/full")
    return
  end
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-inventory-full"
  vim.fn.mkdir(root, "p")
  local out = {}
  local done, err = pcall(function()
    local code = inv.main({ "--roots=" .. root, "--json=/dev/full" }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        out[#out + 1] = "ERR " .. s
      end,
      getenv = function() end,
    })
    local said = table.concat(out, "\n")
    eq(code, inv.EXIT_FAILED, "a write that failed is a failure: " .. said)
    ok(not said:find("json: /dev/full", 1, true), "and no file is reported as written")
    ok(said:find("cannot write /dev/full", 1, true), "it is named: " .. said)
  end)
  vim.fn.delete(root, "rf")
  assert(done, err)
end
