-- TESTS/testing/proc_start_spec.lua -- when a process started (testing.proc_start): this process and its parent read a
-- start in the past, a pid that does not exist reads none, `later` tells a process that started after a moment from
-- one that started before it, and `ps -o etime=` is parsed.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local proc_start = require("testing.proc_start")
  local uv = vim.uv or vim.loop

  local me = uv.os_getpid()
  local mine = proc_start.started(me)
  ok(type(mine) == "number", "this process has a start: " .. vim.inspect(mine))
  if mine then
    ok(mine <= os.time() + 1, "... that is not in the future")
    -- (a spec process lives seconds; an hour is room for a loaded machine)
    ok(mine > os.time() - 3600, "... and is this process's, not the system's")
    eq(proc_start.later(me, mine - 60), true, "a start a minute after a moment is later than it")
    eq(proc_start.later(me, mine), false, "a start at the moment is not later")
    eq(proc_start.later(me, mine - 1), false, "... nor within the slack")
  end
  local parent = proc_start.started(uv.os_getppid())
  if mine and parent then
    ok(parent <= mine + proc_start.SLACK_S, "the parent started before its child")
  end
  eq(proc_start.started(2147480000), nil, "a pid that does not exist has no start")
  eq(proc_start.started(0), nil, "nor has pid 0")
  eq(proc_start.later(2147480000, 0), false, "a start that cannot be read is never later")
  eq(proc_start.later(me, nil), false, "nor without a moment")

  eq(proc_start.parse_etime("  05:07\n"), 307, "etime mm:ss")
  eq(proc_start.parse_etime("01:00:00"), 3600, "etime hh:mm:ss")
  eq(proc_start.parse_etime("2-01:00:01"), 2 * 86400 + 3601, "etime dd-hh:mm:ss")
  eq(proc_start.parse_etime("x"), nil, "etime garbage")
end
