-- TESTS/testing/proc_start_spec.lua -- when a process started (testing.proc_start): this process and its parent read a
-- start in the past, a pid that does not exist reads none, `later` tells a process that started after a moment from
-- one that started before it, the CPU time grows with work, a started process is a child, and `ps -o etime=` is
-- parsed.

---@diagnostic disable: duplicate-set-field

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

  -- the CPU time of this process grows while it works (Windows and Linux; nil elsewhere). It works until the time
  -- grows, at most 20 s: on a loaded machine a fixed 0.3 s of wall time got no CPU at all.
  local cpu0 = proc_start.cpu(me)
  if cpu0 then
    local x = 0
    ---@type number|nil
    local cpu1 = cpu0
    local t0 = vim.uv.hrtime()
    while cpu1 and cpu1 <= cpu0 and vim.uv.hrtime() - t0 < 2e10 do
      for _ = 1, 1e6 do
        x = x + 1
      end
      cpu1 = proc_start.cpu(me)
    end
    ok(
      cpu1 and cpu1 > cpu0,
      ("the CPU time grows with work: %s -> %s"):format(cpu0, tostring(cpu1))
    )
  end
  eq(proc_start.cpu(2147480000), nil, "a pid that does not exist has no CPU time")
  -- a child this process starts is its child; the children of a pid that does not exist are none
  local job = vim.system({
    vim.v.progpath,
    "--headless",
    "-u",
    "NONE",
    "-i",
    "NONE",
    "-n",
    "--cmd",
    "sleep 5 | qa!",
  })
  local found = false
  vim.wait(3000, function()
    found = vim.tbl_contains(proc_start.children(me) or {}, job.pid)
    return found
  end, 50)
  job:kill(9)
  job:wait()
  ok(found, "a started process is among the children")
  eq(proc_start.children(2147480000) or {}, {}, "a pid that does not exist has no children")

  -- Windows: the `conhost.exe` child of a process without a console of its own is not work (a replaced reader)
  do
    local platform = require("testing.platform")
    local saved_name, saved_get, saved_win =
      proc_start.name, vim.api.nvim_get_proc_children, platform.is_windows
    vim.api.nvim_get_proc_children = function()
      return { 2147480001, 2147480002, 2147480003 }
    end
    proc_start.name = function(pid)
      return ({
        [2147480001] = "conhost.exe",
        [2147480002] = "CONHOST.EXE",
        [2147480003] = "node.exe",
      })[pid]
    end
    platform.is_windows = function()
      return true
    end
    local on_windows = proc_start.children(me)
    platform.is_windows = function()
      return false
    end
    local elsewhere = proc_start.children(me)
    proc_start.name, vim.api.nvim_get_proc_children, platform.is_windows =
      saved_name, saved_get, saved_win
    eq(on_windows, { 2147480003 }, "Windows: conhost.exe (any case) is no child, node.exe is")
    eq(
      elsewhere,
      { 2147480001, 2147480002, 2147480003 },
      "elsewhere a process of that name is a child like any other"
    )
  end

  eq(proc_start.parse_etime("  05:07\n"), 307, "etime mm:ss")
  eq(proc_start.parse_etime("01:00:00"), 3600, "etime hh:mm:ss")
  eq(proc_start.parse_etime("2-01:00:01"), 2 * 86400 + 3601, "etime dd-hh:mm:ss")
  eq(proc_start.parse_etime("x"), nil, "etime garbage")
end
