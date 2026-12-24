-- TESTS/testing/guard_window_timeout_spec.lua -- the guard layer's snapshot at the start of a case belongs to the
-- runner: a (persistent) case deadline of the spec must not cut it off ("guard state: snapshot failed:
-- testing: timeout: case exceeded ... ms"), and the time it takes is not the next case's.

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
  local guards = require("testing.run.guards")
  local timeout = require("testing.run.timeout")

  -- The deadlines run on a clock of this spec, which moves in the slow snapshot only: with the real one a stall of the
  -- machine (a loaded macOS runner) ate the window of a case whose body takes a millisecond, and the spec was red
  -- without a charged snapshot.
  local now = 0
  local CASE_MS = 400
  local SLOW_MS = 3 * CASE_MS

  ---A guard layer whose snapshot (`begin_case`) is slow from the second case on.
  local begun = 0
  local mod = {
    install = function()
      local h = {}
      function h:begin_case()
        begun = begun + 1
        if begun >= 2 then
          now = now + SLOW_MS
          for _ = 1, 10 * timeout.HOOK_COUNT do
            -- busy: the count hook of the timeout guard gets its chances
          end
        end
      end
      function h:end_case()
        return { findings = {}, effects = {} }
      end
      function h:collect()
        return { notes = {} }
      end
      function h:uninstall()
        return {}
      end
      return h
    end,
  }

  local root = S.new_root()
  local file = S.project(root, {
    -- each body runs long enough for the count hook: a window that is already over is seen inside the case
    ["TESTS/a_spec.lua"] = table.concat({
      'describe("d", function()',
      '  for _, name in ipairs({ "one", "two" }) do',
      "    it(name, function()",
      ("      for _ = 1, %d do end"):format(10 * timeout.HOOK_COUNT),
      "      assert.is_true(true)",
      "    end)",
      "  end",
      "end)",
      "",
    }, "\n"),
  }, { "TESTS/a_spec.lua" }, "busted")[1]

  local session = guards.install({}, mod)
  local start, started = timeout.start, 0
  ---@diagnostic disable-next-line: duplicate-set-field
  timeout.start = function(o)
    started = started + 1
    return start(vim.tbl_extend("force", o, {
      clock = function()
        return now
      end,
    }))
  end
  local ran, rep = pcall(inproc.run, {
    root = root,
    files = { file },
    guard_session = session,
    timeouts = { case_ms = CASE_MS },
  })
  timeout.start = start
  session:uninstall()
  ok(ran, "the run ended: " .. tostring(rep))
  ok(started >= 1, "the run took its deadlines from the clock of this spec")
  eq(session.error, nil, "the slow snapshot was not cut off by the case deadline")
  eq(
    { rep.result.cases[1].status, rep.result.cases[2].status },
    { "pass", "pass" },
    "and its time was not charged to the case"
  )
  eq(begun, 2, "the layer opened a window per case")
end
