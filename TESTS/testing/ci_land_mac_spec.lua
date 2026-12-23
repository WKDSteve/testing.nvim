-- TESTS/testing/ci_land_mac_spec.lua -- the open-macOS entries of `testing ci land` (testing.ci.land_mac): one file per
-- entry, so two lands of different repositories at the same moment never lose each other's entry; an entry replaces its
-- own earlier one and goes away on `remove`; an unreadable file is left out.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local mac = require("testing.ci.land_mac")
  local state = vim.fn.tempname() .. "-land-mac"
  local A =
    { repo = "a", slug = "o/a", sha = ("a"):rep(40), branch = "main", since = 1, run_id = 1 }
  local B =
    { repo = "b", slug = "o/b", sha = ("a"):rep(40), branch = "main", since = 2, run_id = 2 }

  eq(mac.read(state), {}, "no directory: nothing open")
  ok(mac.record(state, A), "record A")
  ok(mac.record(state, B), "record B: the same sha of another repository")
  eq(#mac.read(state), 2, "two repositories, one commit: two files, none lost")
  ok(mac.path(state, A) ~= mac.path(state, B), "a file of its own per repository")
  eq(
    vim.tbl_map(function(e)
      return e.repo
    end, mac.read(state)),
    { "a", "b" },
    "oldest first"
  )
  A.run_id = 9
  ok(mac.record(state, A), "record A again")
  local entries = mac.read(state)
  eq(#entries, 2, "the same repository and commit replace their entry")
  eq(entries[1].run_id, 9, "... with the new one")
  local junk = io.open(mac.dir(state) .. "/zzz.json", "wb")
  junk:write("not json")
  junk:close()
  eq(#mac.read(state), 2, "an unreadable file is left out")
  ok(mac.remove(state, A), "remove A")
  eq(
    vim.tbl_map(function(e)
      return e.repo
    end, mac.read(state)),
    { "b" },
    "B stays"
  )
  ok(mac.remove(state, A), "removing it again is fine")
  -- a state path that is a file: the entry cannot be written, and the caller must know
  local blocked = vim.fn.tempname() .. "-blocked"
  local f = io.open(blocked, "wb")
  f:write("x")
  f:close()
  local rec_ok = mac.record(blocked, A)
  eq(rec_ok, false, "no directory possible: record says so")
  vim.fn.delete(state, "rf")
  os.remove(blocked)
end
