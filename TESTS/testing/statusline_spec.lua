-- TESTS/testing/statusline_spec.lua -- `testing.statusline`: the text of a result and a watch, the cache that reads
-- `last.json` only when its mtime changed, the watch asked only when its module is loaded.
---@diagnostic disable: duplicate-set-field, missing-fields

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  local sl = require("testing.statusline")
  local state = require("testing.state")

  -- ---------------------------------------------------------------- the text

  eq(sl.text(nil, nil), "", "no result, no watch: nothing")
  eq(sl.text({ cases = 0, failed = 0, stale = 0 }, nil), "", "an empty result says nothing")
  eq(
    sl.text({ cases = 42, failed = 0, stale = 0 }, nil),
    "test: ✓ 42",
    "green: the number of cases"
  )
  eq(
    sl.text({ cases = 42, failed = 3, stale = 0 }, nil),
    "test: ✗ 3",
    "red: the number of red cases"
  )
  eq(
    sl.text({ cases = 42, failed = 0, stale = 2 }, nil),
    "test: ✓ 42 stale",
    "a changed spec file: stale"
  )
  eq(sl.text(nil, { running = false }), "test: watch", "a watch without a result")
  eq(
    sl.text({ cases = 5, failed = 1, stale = 0 }, { running = true }),
    "test: … ✗ 1 watch",
    "a watch run goes: the last counts stay"
  )

  -- ---------------------------------------------------------------- the cache

  local real = { load = sl.load, mtime = sl.mtime, watch = sl.watch, after = sl.REFRESH_AFTER }
  local loads, mtime = 0, "1.000000001"
  local function result(statuses)
    local st = state.new("/p")
    for i, s in ipairs(statuses) do
      st.cases[i] = { id = "TESTS/a_spec.lua::c" .. i, status = s, file = "TESTS/a_spec.lua" }
    end
    return st
  end
  local current = result({ "pass", "pass" })
  local ok_cache, cerr = pcall(function()
    sl.reset()
    sl.load = function()
      loads = loads + 1
      return current
    end
    sl.mtime = function()
      return mtime
    end
    sl.watch = function()
      return nil
    end
    sl.REFRESH_AFTER = 1000
    eq(sl.statusline("/p"), "test: ✓ 2", "the first call reads the result")
    eq(loads, 1, "once")
    current = result({ "pass", "fail", "fail" })
    eq(sl.statusline("/p"), "test: ✓ 2", "within REFRESH_AFTER the cache answers")
    eq(loads, 1, "without reading")

    sl.REFRESH_AFTER = 0
    eq(sl.statusline("/p"), "test: ✓ 2", "the same mtime: the file is not read again")
    eq(loads, 1, "still one read")
    mtime = "2.000000000"
    eq(sl.statusline("/p"), "test: ✗ 2", "a new mtime: the new result")
    eq(loads, 2, "read once more")
    -- a failing read keeps the last text and the statusline never throws
    mtime = "3.000000000"
    local real_load = sl.load
    sl.load = function()
      error("boom")
    end
    eq(sl.statusline("/p"), "test: ✗ 2", "a read that fails keeps what was there")
    sl.load = real_load
    current = result({ "pass" })
    eq(sl.statusline("/p"), "test: ✓ 1", "and is tried again at the next refresh")

    mtime = ""
    eq(sl.statusline("/p"), "", "the file is gone: nothing")
    sl.watch = function(root)
      return root == "/p" and { running = true } or nil
    end
    eq(sl.statusline("/p"), "test: … watch", "the watch shows without a result")
  end)
  sl.load, sl.mtime, sl.watch, sl.REFRESH_AFTER = real.load, real.mtime, real.watch, real.after
  sl.reset()
  if not ok_cache then
    error(cerr, 0)
  end

  -- ---------------------------------------------------------------- the real seams

  local loaded = package.loaded["testing.bindings.watch"]
  package.loaded["testing.bindings.watch"] = nil
  eq(sl.watch("/p"), nil, "the watch module is not loaded by the statusline")
  eq(package.loaded["testing.bindings.watch"], nil, "and stays unloaded")
  package.loaded["testing.bindings.watch"] = loaded
  local none = vim.fs.normalize(vim.fn.tempname()) .. "-no-project"
  eq(sl.mtime(none), "", "a project without a result has no mtime")
end
