-- TESTS/testing/run_timeout_reap_spec.lua -- a case that runs out of time never reaches its own cleanup: the RPC
-- editors it started would live to the end of the run, and the state guard would name their `VimLeavePre` reapers
-- (TestingRpcReaper, TestingChildReaper) as the case's leftovers. The runner ends what the case started before the
-- guards close it; an editor the file started before the case (its describe body) is left alone.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local inproc = require("testing.run.inproc")

  -- the editor of the hanging case starts well inside the limit (a loaded machine: a few seconds), and the case
  -- then waits well past it
  local CASE_MS = 6000
  local HANG = "    vim.wait(" .. (CASE_MS * 3) .. ", function() return false end, 20)"
  -- a: the hanging case alone. Its editor is the only one, so the state guard would see both reapers as new.
  local a_spec = table.concat({
    "describe('a', function()",
    "  it('hangs with an editor of its own', function()",
    "    _G.__reap_a = assert(require('testing.rpc').spawn({}))",
    HANG,
    "  end)",
    "  it('the next case', function()",
    "    _G.__reap_a_clean = vim.fn.exists('#TestingRpcReaper') == 0",
    "      and vim.fn.exists('#TestingChildReaper') == 0",
    "    assert.is_true(true)",
    "  end)",
    "end)",
    "",
  }, "\n")
  -- b: an editor the file starts before its cases (its describe body), then a case that hangs with one of its own
  local b_spec = table.concat({
    "_G.__reap_shared = assert(require('testing.rpc').spawn({}))",
    "describe('b', function()",
    "  it('hangs with an editor of its own', function()",
    "    _G.__reap_b = assert(require('testing.rpc').spawn({}))",
    HANG,
    "  end)",
    "  it('the next case', function()",
    "    _G.__reap_shared_in_next = _G.__reap_shared.proc().exited ~= true",
    "    assert.is_true(true)",
    "  end)",
    "end)",
    "",
  }, "\n")

  local root = S.new_root()
  local files = S.project(
    root,
    { ["TESTS/a_spec.lua"] = a_spec, ["TESTS/b_spec.lua"] = b_spec },
    { "TESTS/a_spec.lua", "TESTS/b_spec.lua" },
    "busted"
  )

  for _, k in ipairs({
    "__reap_a",
    "__reap_b",
    "__reap_shared",
    "__reap_a_clean",
    "__reap_shared_in_next",
  }) do
    _G[k] = nil
  end
  -- the project's guard layer with the state guard: what names a reaper as a case's leftover
  local options_mod = require("testing.run.options")
  local o = options_mod.of({ project = { guards = { state = "error" } }, args = {} })
  local rep = inproc.run({
    root = root,
    files = files,
    timeouts = { case_ms = CASE_MS },
    guard_cfg = options_mod.guard_config(o, { root = root }),
  })
  local ended = {}
  for _, k in ipairs({ "__reap_a", "__reap_b", "__reap_shared" }) do
    local child = _G[k]
    ended[k] = child ~= nil and child.proc().exited == true or false
    -- what is still running is the spec's own to end (as an after_all would)
    if child then
      pcall(child.kill)
    end
  end
  -- a killed editor's process settles on the main loop
  vim.wait(5000, function()
    return vim.fn.exists("#TestingChildReaper") == 0 and vim.fn.exists("#TestingRpcReaper") == 0
  end, 10)
  local a_clean, shared_in_next = _G["__reap_a_clean"], _G["__reap_shared_in_next"]
  for _, k in ipairs({
    "__reap_a",
    "__reap_b",
    "__reap_shared",
    "__reap_a_clean",
    "__reap_shared_in_next",
  }) do
    _G[k] = nil
  end

  local cases = rep.result.cases
  local statuses = {}
  for _, c in ipairs(cases) do
    statuses[#statuses + 1] = c.status
  end
  eq(
    statuses,
    { "timeout", "pass", "timeout", "pass" },
    "each hanging case timed out, the next ones ran"
  )
  eq(ended.__reap_a, true, "a: the editor the timed-out case started is ended")
  eq(a_clean, true, "a: no reaper is left when the next case starts")
  local noted = false
  for _, n in ipairs(cases[1].notes or {}) do
    noted = noted or n:find("1 RPC editor(s)", 1, true) ~= nil
  end
  ok(noted, "a: the timed-out case says what was ended: " .. vim.inspect(cases[1].notes))
  local reaper_findings = {}
  for _, g in ipairs(cases[1].guards or {}) do
    if tostring(g.message):find("Reaper", 1, true) then
      reaper_findings[#reaper_findings + 1] = tostring(g.message)
    end
  end
  eq(reaper_findings, {}, "a: the state guard names no reaper as a leftover of the timed-out case")
  eq(ended.__reap_b, true, "b: the editor the timed-out case started is ended")
  eq(ended.__reap_shared, false, "b: the editor the file started before the case is left alone")
  eq(shared_in_next, true, "b: and still runs in the next case")
  eq(vim.fn.exists("#TestingRpcReaper"), 0, "no RPC reaper is left once every editor ended")
  eq(vim.fn.exists("#TestingChildReaper"), 0, "no child reaper is left once every editor ended")
end
