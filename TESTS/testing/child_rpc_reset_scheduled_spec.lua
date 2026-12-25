-- TESTS/testing/child_rpc_reset_scheduled_spec.lua -- `reset()` of a REAL child editor and callbacks of `vim.schedule`: what
-- the wiping itself schedules (Neovim 0.13 does) is no leak, what the project leaves waiting is one and is named.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(list, needle, msg)
    local text = table.concat(list, "\n")
    return ok(text:find(needle, 1, true) ~= nil, msg .. " (got " .. text:sub(1, 500) .. ")")
  end
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/child/support.lua")

  S.run(function()
    -- stand-in for the editor: autocmds that are there from the start and schedule a callback per event, as
    -- `nvim/autoread.lua` of Neovim 0.13 does
    local minit = S.new_dir() .. "/minit.lua"
    vim.fn.writefile({
      ("dofile(%q)"):format(S.minit),
      "_G.RAN = 0",
      "vim.api.nvim_create_autocmd({ 'BufUnload', 'BufWipeout', 'WinClosed' }, { callback = function()",
      "  vim.schedule(function() RAN = RAN + 1; if ON_WIPE then ON_WIPE() end end)",
      "end })",
    }, minit)
    local c = S.spawn({ minit = minit })

    c.cmd("enew")
    c.lua("vim.cmd('vsplit'); vim.cmd('tabnew'); vim.cmd('split')")
    c.cmd("silent! normal! ihello")
    c.lua("RAN = 0")
    -- the count is read in the request of the reset: the main loop has no turn in between
    local got =
      c.lua("local l = require('testing.child.rpc_boot').reset(); return { leaks = l, ran = RAN }")
    eq(got.leaks, {}, "callbacks the wiping scheduled are no leak")
    ok(got.ran > 0, "they ran before the reset answered (got " .. tostring(got.ran) .. ")")
    eq(c.reset(), {}, "a second reset is clean as well")

    -- such a callback changes the editor after the wiping: named, the reset is not repeated
    c.lua("ON_WIPE = function() ON_WIPE = nil; vim.cmd('split') end")
    c.cmd("enew | vsplit")
    c.lua("ON_WIPE = function() ON_WIPE = nil; vim.cmd('split') end")
    has(c.reset(), "2 windows are open", "what a late callback opened is named")
    eq(c.reset(), {}, "and gone with the next reset")

    -- a callback from before the reset runs meanwhile, and is still named, with its place
    local early = c.lua([[
      vim.schedule(function() _G.EARLY = true end)
      return require('testing.child.rpc_boot').reset()
    ]])
    has(early, "1 scheduled callback(s) from before the reset (", "a callback from before is named")
    eq(c.lua_get("_G.EARLY"), true, "it ran")
    eq(c.reset(), {}, "and is not named again")

    -- a callback that schedules itself for ever: the wait has an end, and it is named with its place
    local loop = S.new_dir() .. "/again.lua"
    vim.fn.writefile({
      "local function again()",
      "  if not STOP then vim.schedule(again) end",
      "end",
      "again()",
    }, loop)
    c.lua("dofile(...)", loop)
    local leaks = c.reset()
    has(leaks, "scheduled callback(s) that have not run", "an endless callback is named")
    has(leaks, "again.lua:2", "with the place that scheduled it")
    c.lua("_G.STOP = true")
    eq(c.reset(), {}, "clean once it stopped")
  end)
end
