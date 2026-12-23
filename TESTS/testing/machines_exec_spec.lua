-- TESTS/testing/machines_exec_spec.lua -- `testing.machines_exec`: a script sent to a machine, the lines it says handed on
-- (also when a block of output ends inside a line), the exit code, the wait for the lock, the machine that does not answer.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok, eq = H.ok, H.eq
  local machines = require("testing.machines")
  local exec = require("testing.machines_exec")
  local SAY = exec.SAY
  local m =
    assert(machines.validate({ id = "box1", host = "192.0.2.10", user = "tester", allow = "all" }))

  ---A stand-in for ssh: the blocks of stderr it prints, then its end.
  local function ssh(blocks, result)
    return function(_, opts, on_exit)
      for _, b in ipairs(blocks) do
        opts.stderr(nil, b)
      end
      on_exit(
        vim.tbl_extend("force", { code = 0, signal = 0, stdout = "out", stderr = "" }, result or {})
      )
      return {}
    end
  end
  local function run(blocks, result)
    local said = {}
    local res, problem = exec.exec(m, "echo hi\n", {
      reach = false,
      spawn = ssh(blocks, result),
      say = function(l)
        said[#said + 1] = l
      end,
    })
    return res, problem, said
  end

  -- two lines and the start of a third in one block, the rest in the next: none is lost, none is cut
  local res, _, said = run({ "a\nb\n" .. SAY .. "remo", "te: x\n" })
  ok(res ~= nil, "exec: a result")
  eq(said, { SAY .. "remote: x" }, "exec: a line split over two blocks is said once, whole")
  _, _, said = run({ SAY .. "one\n" .. SAY .. "two\n" .. SAY .. "thr", "ee\n" .. SAY .. "four\n" })
  eq(
    said,
    { SAY .. "one", SAY .. "two", SAY .. "three", SAY .. "four" },
    "exec: every line of a block comes, in order"
  )
  _, _, said = run({ "plain\n", SAY .. "x", "" })
  eq(said, {}, "exec: a line that never ends is not said, other lines are not echoed")

  -- the exit code, the output and the wait for the lock
  res = run(
    { SAY .. "waiting for a free place on the machine\n", SAY .. "lock waited 7 s\n" },
    { code = 3, stdout = "doc" }
  )
  eq(
    { res.code, res.stdout, res.lock_ms },
    { 3, "doc", 7000 },
    "exec: exit code, output, lock wait"
  )
  ok(res.elapsed_ms >= 0, "exec: the time it took")

  -- the script goes in on stdin, never into the command line
  local seen
  exec.exec(m, "echo secret-script\n", {
    reach = false,
    spawn = function(argv, opts, on_exit)
      seen = { argv = argv, stdin = opts.stdin }
      on_exit({ code = 0, signal = 0, stdout = "", stderr = "" })
      return {}
    end,
  })
  ok(seen.stdin == "echo secret-script\n", "exec: the script is the stdin")
  ok(
    not table.concat(seen.argv, " "):find("secret-script", 1, true),
    "exec: ... and not in the arguments"
  )
  ok(seen.argv[#seen.argv] == "-s" and seen.argv[#seen.argv - 1] == "bash", "exec: bash -s")

  -- a machine that does not answer: nothing is sent, and the caller is told it may go elsewhere
  local real_spawn, real_udp = machines.spawn, machines.udp_send
  rawset(machines, "spawn", function(_, _, on_exit)
    on_exit({ code = 255, signal = 0, stdout = "", stderr = "ssh: connect: Connection timed out\n" })
    return {}
  end)
  rawset(machines, "udp_send", function()
    return true
  end)
  local sent = false
  local r, problem, unreached = exec.exec(m, "x\n", {
    spawn = function()
      sent = true
      return {}
    end,
  })
  rawset(machines, "spawn", real_spawn)
  rawset(machines, "udp_send", real_udp)
  ok(
    r == nil and unreached == true and problem:find("unreachable", 1, true),
    "exec: unreachable: " .. tostring(problem)
  )
  ok(not sent, "exec: nothing is started on a machine that does not answer")

  -- the lock lines: the places of the entry, held on fd 9
  local lock = table.concat(exec.lock_lines(m), "\n")
  ok(
    lock:find('L="$HOME/', 1, true) and lock:find("flock -n 9", 1, true),
    "lock lines: the lock of the entry"
  )
  ok(lock:find(SAY .. "lock waited", 1, true), "lock lines: say how long it waited")
end
