-- TESTS/testing/priority_spec.lua -- a heavy run of the command line lowers its CPU priority (testing.priority):
-- `run` and `ci` do, the light commands and sheets do not, `CI` and `TESTING_PRIORITY=normal` keep it, a process
-- that already runs lower is never raised, and the child editor of a sheet goes back to normal on Windows.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local priority = require("testing.priority")
  local function env(t)
    return function(name)
      return t[name]
    end
  end

  -- what is heavy
  for _, args in ipairs({
    {},
    { "." },
    { "E:/repos/x", "--profile=fast" },
    { "--profile=fast" },
    { "run", "." },
    { "ci", "commit", "HEAD" },
    { "ci", "--snapshot" },
  }) do
    eq(priority.heavy(args), true, "heavy: " .. table.concat(args, " "))
  end
  for _, args in ipairs({
    { "--help" },
    { ".", "--list" },
    -- chosen files: the small run somebody waits for keeps its priority (under Windows a BelowNormal run got no CPU
    -- at all while normal processes filled every core: 167 s without a line for a spec of 1.8 s)
    { "E:/repos/x", "--file", "a" },
    { ".", "--file=TESTS/a_spec.lua" },
    { "list", "." },
    { "doctor" },
    { "stats" },
    { "trust", "add", "." },
    -- a sheet checks a child editor against real time: lowered next to normal load it ran 15 to 30 times slower
    -- and failed its limits on the scheduler (Stefan's decision a, 2026-12-12)
    { "sheets", "run", "--all" },
    { "sheets", "step", "a.sheet.lua" },
    { "sheets", "report" },
    { "call", "status" },
    -- they wait on GitHub and somebody waits on them: BelowNormal under a full machine starved the `gh auth token`
    -- they start past its 5 s limit, and `ci land` waited for hours on a run that was long green
    { "ci", "land", "abc1234", "--root=." },
    { "ci", "land-branch", "claude/x" },
    { "ci", "train", "status" },
    { "ci", "remote", ".", "--sha=abc1234" },
    -- a few git calls somebody waits on: lowered on a full machine they hit their 10 s limit (2026-12-08)
    { "ci", "hook", "status", "--root=." },
    { "ci", "hook", "install" },
    { "ci", "release", "--repos", "--json" },
    { "ci", "commit", "HEAD", "--before-land" },
    -- the quick lane holds one run at a time and the others wait for it: lowered it starved (30 s of CPU in 56 min)
    { "ci", "commit", "HEAD", "--quick", "--", "--cached" },
    { "ci", "trust", "--list" },
    { "ci", "runner-guard", "status" },
  }) do
    eq(priority.heavy(args), false, "light: " .. table.concat(args, " "))
  end
  eq(
    { priority.command({ "sheets", "--root", "x", "run" }) },
    { "sheets" },
    "an option is no sub-command"
  )

  -- the decision
  eq(
    { priority.decide({ "ci" }, env({})) },
    { priority.BELOW_NORMAL },
    "heavy and no switch: lowered"
  )
  eq({ priority.decide({ "ci" }, env({ CI = "true" })) }, { nil, "CI" }, "never under CI")
  eq(
    { priority.decide({ "ci" }, env({ CI = "false" })) },
    { priority.BELOW_NORMAL },
    "CI=false is no CI"
  )
  eq(
    { priority.decide({ "ci" }, env({ TESTING_PRIORITY = "Normal" })) },
    { nil, "TESTING_PRIORITY" },
    "TESTING_PRIORITY=normal keeps it"
  )
  eq({ priority.decide({ "stats" }, env({})) }, { nil, "light" }, "a light command keeps it")

  -- applying it, with a fake libuv
  local function fake(current, set_result)
    local calls = {}
    return {
      os_getpriority = function(pid)
        calls[#calls + 1] = { "get", pid }
        return current
      end,
      os_setpriority = function(pid, prio)
        calls[#calls + 1] = { "set", pid, prio }
        if set_result == "raise" then
          error("EACCES")
        end
        return set_result
      end,
    },
      calls
  end
  local uv, calls = fake(0, true)
  eq(priority.apply({ "ci" }, env({}), uv), true, "a normal process is lowered")
  eq(calls[2], { "set", 0, priority.BELOW_NORMAL }, "this process, below normal")
  uv, calls = fake(19, true)
  eq(priority.apply({ "ci" }, env({}), uv), false, "an idle process is not raised")
  eq(#calls, 1, "no set call for a process that already runs lower")
  uv = fake(0, "raise")
  eq(priority.apply({ "ci" }, env({}), uv), false, "a refused set is no error")
  uv, calls = fake(0, true)
  eq(priority.apply({ "ci" }, env({ CI = "1" }), uv), false, "under CI nothing is touched")
  eq(#calls, 0, "under CI libuv is not even asked")

  -- raising a sheet's child: Windows only, only when this process runs lowered, only a lowered child
  local function fake_raise(own, child, set_result)
    local log = {}
    return {
      os_getpriority = function(pid)
        log[#log + 1] = { "get", pid }
        return pid == 0 and own or child
      end,
      os_setpriority = function(pid, prio)
        log[#log + 1] = { "set", pid, prio }
        if set_result == "raise" then
          error("EACCES")
        end
        return set_result
      end,
    },
      log
  end
  uv, calls = fake_raise(priority.BELOW_NORMAL, priority.BELOW_NORMAL, true)
  eq(priority.raise(4242, uv, true), true, "windows: a lowered run raises its sheet's child")
  eq(calls[#calls], { "set", 4242, 0 }, "the child, to normal")
  uv, calls = fake_raise(priority.BELOW_NORMAL, priority.BELOW_NORMAL, true)
  eq(priority.raise(4242, uv, false), false, "posix: nice cannot go down again, nothing is touched")
  eq(#calls, 0, "posix: libuv is not even asked")
  uv, calls = fake_raise(0, 0, true)
  eq(priority.raise(4242, uv, true), false, "a run at normal priority leaves its child alone")
  eq(#calls, 1, "no set call when this process is not lowered")
  uv, calls = fake_raise(priority.BELOW_NORMAL, 0, true)
  eq(priority.raise(4242, uv, true), false, "a child already at normal is not set again")
  eq(calls[#calls][1], "get", "no set call for a child at normal")
  uv = fake_raise(priority.BELOW_NORMAL, priority.BELOW_NORMAL, "raise")
  eq(priority.raise(4242, uv, true), false, "a refused set is no error")
  eq(priority.raise(nil, nil, true), false, "no pid, nothing to raise")

  -- the real libuv has both calls, and reads a number for this process
  eq(type(vim.uv.os_getpriority(0)), "number", "vim.uv.os_getpriority answers")
  eq(type(vim.uv.os_setpriority), "function", "vim.uv.os_setpriority exists")
end
