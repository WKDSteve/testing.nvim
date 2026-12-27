-- TESTS/testing/guard_fs_grant_spec.lua -- the real clipboard of a sheet keeps what it held in the state folder of the
-- user, outside every temp folder. The fs guard holds exactly that folder open while the sheet has the clipboard, and
-- nothing beside it. No real clipboard: a stand-in, and `keep_home` pointed at a folder of this run.

return function(H)
  local ok, eq = H.ok, H.eq
  local guard = require("testing.guard") --[[@as table]]
  local clipboard = require("testing.sheet.clipboard") --[[@as table]]

  -- a folder outside every allowed root; nothing is ever written there, the guard is only asked to judge it
  local outside = (vim.fn.has("win32") == 1 and "C:" or "") .. "/testing-guard-grant-nowhere"
  local h = guard.install({ fs = "warn" })
  local fs = h.guards.fs
  h:enter({ id = "grant" })

  ---How many findings a write on `path` adds.
  local function judged(path)
    local before = #h:collect().effects.fs_outside_tmp
    fs:note("io.open(w)", path)
    return #h:collect().effects.fs_outside_tmp - before
  end

  eq(judged(outside .. "/before.txt"), 1, "outside is a finding")

  local release = guard.allow_dir(outside .. "/kept")
  eq(judged(outside .. "/kept/clip-1/index"), 0, "the folder that is held open takes writes")
  eq(judged(outside .. "/beside.txt"), 1, "a write beside it stays a finding")
  eq(judged(outside .. "/kept-not/x"), 1, "so does a name that only starts like it")
  release()
  release()
  eq(judged(outside .. "/kept/after.txt"), 1, "released: a finding again")

  -- the session: open from `save` to the end of `restore`, only for its own `keep_home`
  local real_home, real_allow = clipboard.keep_home, guard.allow_dir
  local home = vim.fn.tempname() .. "-keep-home"
  local held = {}
  clipboard.keep_home = function()
    return home
  end
  guard.allow_dir = function(dir)
    held[#held + 1] = "open " .. dir
    return function()
      held[#held + 1] = "close"
    end
  end
  local backend = {
    save = function() end,
    restore = function() end,
  }
  local ran, err = pcall(function()
    local session = clipboard.new({ backend = backend, keep_in = home })
    eq(session:save(), nil, "the stand-in saves")
    eq(held, { "open " .. home }, "held open while the sheet has the clipboard")
    eq(session:restore(), nil, "and restores")
    eq(held, { "open " .. home, "close" }, "and given back")

    held = {}
    local elsewhere = clipboard.new({ backend = backend, keep_in = home .. "-own" })
    eq(elsewhere:save(), nil, "a folder of the caller's own")
    elsewhere:restore()
    eq(held, {}, "is not held open")
  end)
  clipboard.keep_home, guard.allow_dir = real_home, real_allow
  h:uninstall()
  ok(ran, tostring(err))
end
