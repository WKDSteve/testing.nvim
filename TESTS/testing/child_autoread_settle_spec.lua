-- TESTS/testing/child_autoread_settle_spec.lua -- the watchers Neovim 0.13 keeps for 'autoread' are no unfinished work.

---@diagnostic disable: need-check-nil, duplicate-set-field

return function(H)
  local ok = H.ok
  local uv = vim.uv
  local boot = require("testing.child.rpc_boot")

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "x" }, dir .. "/a.txt")
  vim.fn.writefile({ "y" }, dir .. "/b.txt")

  local real = package.loaded["nvim.autoread"]
  local handles = {}
  local function watch(path)
    local handle = assert(uv.new_fs_event())
    assert(handle:start(path, {}, function() end))
    handles[#handles + 1] = handle
  end

  local done, why = pcall(function()
    boot.rebaseline()
    local buf = vim.api.nvim_get_current_buf()
    -- what `nvim.autoread` answers on 0.13: the watched file of a buffer
    package.loaded["nvim.autoread"] = {
      _watched_path = function(b)
        return b == buf and dir .. "/a.txt" or nil
      end,
    }
    watch(dir .. "/a.txt")
    local counted = (boot.settle_state().handles or {}).fs_event
    ok(counted == nil, "the watcher of a buffer's file is not counted: " .. vim.inspect(counted))
    watch(dir .. "/b.txt")
    counted = (boot.settle_state().handles or {}).fs_event
    ok(counted == 1, "every other watcher is: " .. vim.inspect(counted))
    watch(dir .. "/a.txt")
    counted = (boot.settle_state().handles or {}).fs_event
    ok(counted == 2, "a second watcher on the buffer's file counts: " .. vim.inspect(counted))

    package.loaded["nvim.autoread"] = {
      _watched_path = function()
        error("gone")
      end,
    }
    local answered, state = pcall(boot.settle_state)
    ok(answered, "a failing internal function does not break settle: " .. tostring(state))
    ok(answered and state.handles.fs_event == 3, "and every watcher counts then")
  end)

  package.loaded["nvim.autoread"] = real
  for _, handle in ipairs(handles) do
    handle:close()
  end
  vim.fn.delete(dir, "rf")
  ok(done, tostring(why))
end
