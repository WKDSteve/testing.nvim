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
  -- a Windows Neovim polls a file (`fs_poll`), every other one waits for events
  local start = {
    fs_event = function(path)
      local handle = assert(uv.new_fs_event())
      assert(handle:start(path, {}, function() end))
      return handle
    end,
    fs_poll = function(path)
      local handle = assert(uv.new_fs_poll())
      assert(handle:start(path, 60000, function() end))
      return handle
    end,
  }

  ---@param kind "fs_event"|"fs_poll"
  local function check(kind)
    local function watch(path)
      handles[#handles + 1] = start[kind](path)
    end
    local function count()
      return (boot.settle_state().handles or {})[kind]
    end
    boot.rebaseline()
    local buf = vim.api.nvim_get_current_buf()
    -- what `nvim.autoread` answers on 0.13: the watched file of a buffer
    package.loaded["nvim.autoread"] = {
      _watched_path = function(b)
        return b == buf and dir .. "/a.txt" or nil
      end,
    }
    watch(dir .. "/a.txt")
    local counted = count()
    ok(
      counted == nil,
      kind .. ": the watcher of a buffer's file is not counted: " .. vim.inspect(counted)
    )
    watch(dir .. "/b.txt")
    counted = count()
    ok(counted == 1, kind .. ": every other watcher is: " .. vim.inspect(counted))
    watch(dir .. "/a.txt")
    counted = count()
    ok(
      counted == 2,
      kind .. ": a second watcher on the buffer's file counts: " .. vim.inspect(counted)
    )

    package.loaded["nvim.autoread"] = {
      _watched_path = function()
        error("gone")
      end,
    }
    local answered, state = pcall(boot.settle_state)
    ok(answered, kind .. ": a failing internal function does not break settle: " .. tostring(state))
    ok(answered and state.handles[kind] == 3, kind .. ": and every watcher counts then")
  end

  -- one watcher per file is Neovim's: those of the first kind must be gone before the second is looked at
  local function close_all()
    for _, handle in ipairs(handles) do
      handle:close()
    end
    handles = {}
  end

  local done, why = pcall(function()
    check("fs_event")
    close_all()
    check("fs_poll")
  end)

  package.loaded["nvim.autoread"] = real
  close_all()
  vim.fn.delete(dir, "rf")
  ok(done, tostring(why))
end
