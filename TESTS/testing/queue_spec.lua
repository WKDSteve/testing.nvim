-- TESTS/testing/queue_spec.lua -- one heavy run at a time per machine (testing.queue): a second one waits and says
-- for what, a lock whose process is gone is taken over, the holder's children and nested calls never wait for it, a
-- light run (a selected suite, a run without the suite step) never queues, and a library call without the entry's
-- queue never touches the lock.

---@diagnostic disable: need-check-nil, missing-fields

-- The lock files are in a temp folder of this spec; the holder that is alive is this process's parent.
return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end

  -- a fresh module: the run that hosts this spec may hold the real queue in this very process
  local saved_mod = package.loaded["testing.queue"]
  package.loaded["testing.queue"] = nil
  local queue = require("testing.queue")
  local saved_env = { token = vim.env[queue.TOKEN_ENV], off = vim.env[queue.OFF_ENV] }
  -- every live process here started long ago (the parent of this spec may have started a second before a lock this spec
  -- dates 30 s back); the block on a reused pid below makes one start late
  local proc_start = require("testing.proc_start")
  local saved_started = proc_start.started
  -- (the field is set once; the blocks below swap what it answers)
  ---@type fun(pid: integer): number|nil
  local fake_start = function()
    return 0
  end
  -- (a fake of the module's function on purpose, restored at the end)
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.started = function(pid)
    return fake_start(pid)
  end
  -- every holder here works (a live child, CPU that grows) unless a block below says it does nothing
  local saved_cpu, saved_children = proc_start.cpu, proc_start.children
  ---@type fun(pid: integer): number|nil
  local fake_cpu = function()
    return 5
  end
  ---@type fun(pid: integer): integer[]|nil
  local fake_children = function()
    return { 1 }
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.cpu = function(pid)
    return fake_cpu(pid)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.children = function(pid)
    return fake_children(pid)
  end
  vim.env[queue.TOKEN_ENV] = nil

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-queue"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"
  local function q(extra)
    return vim.tbl_extend("force", { path = lock, off = false }, extra or {})
  end
  local function read()
    local f = io.open(lock, "rb")
    if not f then
      return nil
    end
    local doc = vim.json.decode(f:read("*a"))
    f:close()
    return doc
  end
  local function write_lock(doc)
    local f = assert(io.open(lock, "wb"))
    f:write(vim.json.encode(doc))
    f:close()
  end
  local said = {}
  local function say(s)
    said[#said + 1] = s
  end

  -- the entry's queue
  local from = queue.from_env(function(name)
    return ({ TESTING_QUEUE = "off", TESTING_HEAVY_RUN = "tok", TESTING_QUEUE_FILE = "/x.lock" })[name]
  end)
  eq(from, {
    path = "/x.lock",
    token = "tok",
    off = true,
    slots = queue.DEFAULT_SLOTS,
    max_hold_s = queue.MAX_HOLD_S,
  }, "from_env: the variables")
  for value, want in pairs({ ["3"] = 3, ["0"] = queue.DEFAULT_SLOTS, ["x"] = queue.DEFAULT_SLOTS }) do
    eq(
      queue.from_env(function(name)
        return name == "TESTING_QUEUE_SLOTS" and value or nil
      end).slots,
      want,
      "from_env: TESTING_QUEUE_SLOTS=" .. value
    )
  end
  eq(queue.slot_path("/t/q.lock", 1), "/t/q.lock", "slot 1 is the file itself")
  eq(queue.slot_path("/t/q.lock", 2), "/t/q-2.lock", "slot 2 beside it")
  has(
    queue.from_env(function() end).path,
    "/testing/heavy-run-",
    "from_env: the default file in the state directory"
  )

  -- the place does not hang on TEMP (2026-12-13: sessions with TEMP=D:\testing-tmp and runs with the default TEMP were
  -- two queues): two runs with different temp directories wait in the same queue; it is $XDG_STATE_HOME/testing, never
  -- the throwaway state of scripts/test.sh, never %LOCALAPPDATA%; the old place in temp is only read
  do
    local env = { XDG_STATE_HOME = "D:/state", LOCALAPPDATA = "C:/Users/u/AppData/Local" }
    local function getenv(name)
      return env[name]
    end
    local saved_tmp = { TEMP = vim.env.TEMP, TMP = vim.env.TMP, TMPDIR = vim.env.TMPDIR }
    local paths = {}
    for i, t in ipairs({ tmp .. "/temp-a", tmp .. "/temp-b" }) do
      vim.env.TEMP, vim.env.TMP, vim.env.TMPDIR = t, t, t
      local qq = queue.from_env(getenv)
      paths[i] = qq.path
      has(
        qq.legacy,
        "/temp-" .. (i == 1 and "a" or "b") .. "/testing/heavy-run-",
        "place: the old place is in temp"
      )
    end
    vim.env.TEMP, vim.env.TMP, vim.env.TMPDIR = saved_tmp.TEMP, saved_tmp.TMP, saved_tmp.TMPDIR
    eq(paths[1], paths[2], "place: two TEMP values, one queue")
    ok(
      vim.startswith(paths[1], "D:/state/testing/heavy-run-"),
      "place: below $XDG_STATE_HOME: " .. paths[1]
    )
    eq(queue.state_home(getenv, "C:/Users/u"), "D:/state", "place: $XDG_STATE_HOME")
    env.TESTING_THROWAWAY_STATE = "D:/state"
    eq(
      queue.state_home(getenv, "C:/Users/u"),
      "C:/Users/u/.local/state",
      "place: not the throwaway of scripts/test.sh"
    )
    env.TESTING_OUTER_XDG_STATE_HOME = "E:/real"
    eq(
      queue.state_home(getenv, "C:/Users/u"),
      "E:/real",
      "place: the parent's $XDG_STATE_HOME of a sandbox first"
    )
    env = { XDG_STATE_HOME = "D:/testing-tmp/tmp.Ab12/state", TEMP = "D:/testing-tmp" }
    eq(
      queue.state_home(getenv, "C:/Users/u"),
      "C:/Users/u/.local/state",
      "place: not a throwaway below temp (the test.sh of a fleet repository, without the marker)"
    )
    env = {
      XDG_STATE_HOME = "c:/users/u/appdata/local/nvim-data",
      LOCALAPPDATA = "C:/Users/u/AppData/Local",
    }
    eq(
      queue.state_home(getenv, "C:/Users/u"),
      "C:/Users/u/.local/state",
      "place: never below %LOCALAPPDATA%"
    )
    eq(
      queue.from_env(function(name)
        return name == "TESTING_QUEUE_FILE" and "/x.lock" or nil
      end).legacy,
      nil,
      "place: an explicit file has no old place"
    )
  end

  -- a CI job (`CI=true`) queues in a lane of its own, never behind a local run; an explicit file stays as it is
  local ci_env = function(extra)
    return function(name)
      return extra[name] or (name == "CI" and "true" or nil)
    end
  end
  local local_path = queue.from_env(function() end).path
  eq(
    queue.from_env(ci_env({})).path,
    (local_path:gsub("%.lock$", "")) .. "-ci.lock",
    "from_env: CI=true has a lane of its own"
  )
  eq(
    queue.from_env(ci_env({ TESTING_QUEUE_FILE = "/x.lock" })).path,
    "/x.lock",
    "from_env: an explicit file wins"
  )

  -- take, nest, give back
  local h = queue.acquire(q(), "suite A", say)
  ok(h and h.held, "acquire: taken")
  eq(read().what, "suite A", "acquire: the lock names the run")
  eq(read().pid, vim.uv.os_getpid(), "acquire: ... and its pid")
  eq(vim.env[queue.TOKEN_ENV], read().token, "acquire: the token goes to the children")
  local nested = queue.acquire(q(), "ci in the same process", say)
  ok(nested and nested.held == h.held, "acquire: a nested call shares the hold")
  queue.release(nested)
  ok(read() ~= nil, "release: the nested release keeps the lock")
  queue.release(h)
  eq(read(), nil, "release: the last release removes it")
  eq(vim.env[queue.TOKEN_ENV], nil, "release: and the token")
  eq(#said, 0, "nothing to say without a wait")

  -- off, and a child of the holder
  eq(queue.acquire(q({ off = true }), "x", say), { noop = true }, "off: nothing taken")
  eq(
    queue.acquire(q({ token = "t" }), "x", say),
    { noop = true },
    "a child of the holder does not wait"
  )
  eq(queue.acquire(nil, "x", say), { noop = true }, "a library call (no queue) does not wait")
  eq(read(), nil, "... and none of them made a lock")

  -- a holder that is alive: wait, say so once, go when it is gone
  local parent = vim.uv.os_getppid()
  write_lock({
    pid = parent,
    token = "other",
    started = os.time() - 30,
    what = "ci commit of 3 commit(s) in x",
  })
  local slept = 0
  local saved_time, clock_s = queue.time, 7000
  queue.time = function()
    return clock_s
  end
  h = queue.acquire(q(), "suite B", say, {
    poll_ms = 1,
    sleep = function()
      slept = slept + 1
      clock_s = clock_s + 1
      if slept == 3 then
        os.remove(lock) -- the other run ends
      end
    end,
  })
  queue.time = saved_time
  ok(h and h.held, "wait: taken after the other run ended")
  eq(slept, 3, "wait: it waited until then")
  eq(read().started, 7003, "wait: started is when the lock was taken, not when the wait began")
  has(said[1], "waiting for ci commit of 3 commit(s) in x", "wait: says what it waits for")
  has(said[1], "pid " .. parent, "wait: ... and the holder")
  eq(#vim.tbl_filter(function(s)
    return s:find("waiting for", 1, true) ~= nil
  end, said), 1, "wait: once, not on every look")
  has(said[#said], "your turn", "wait: says when it starts")
  queue.release(h)

  -- fair: a free slot goes to the oldest live waiter, not to whoever looks first (terminal.nvim waited an hour on
  -- 2026-11-14 while later runs went through)
  do
    local dir = queue.waiting_dir(lock)
    local function tickets()
      local out = {}
      for name in vim.fs.dir(dir) do
        out[#out + 1] = name
      end
      table.sort(out)
      return out
    end
    local function ticket(name, doc)
      vim.fn.mkdir(dir, "p")
      local f = assert(io.open(dir .. "/" .. name, "wb"))
      f:write(vim.json.encode(doc))
      f:close()
    end
    local saved_clock = queue.clock_ms
    local function late_clock()
      return 2000
    end
    queue.clock_ms = late_clock
    said = {}
    write_lock({ pid = parent, token = "holder", started = os.time(), what = "the holder" })
    -- an earlier waiter (alive), and one whose process is gone
    ticket("000000000001000-earlier.json", { pid = parent, token = "earlier", what = "earlier" })
    ticket("000000000000500-dead.json", { pid = 2147480000, token = "dead", what = "dead" })
    local looks = 0
    h = queue.acquire(q(), "suite F", say, {
      poll_ms = 1,
      sleep = function()
        looks = looks + 1
        if looks == 1 then
          eq(
            #tickets(),
            2,
            "fair: the dead ticket is gone, this run's is there beside the earlier one"
          )
        elseif looks == 2 then
          os.remove(lock) -- the holder ends; the earlier waiter has not looked yet
        elseif looks == 3 then
          -- the earlier waiter takes its turn and leaves the line
          write_lock({ pid = parent, token = "earlier", started = os.time(), what = "earlier" })
          os.remove(dir .. "/000000000001000-earlier.json")
        elseif looks == 5 then
          os.remove(lock)
        end
      end,
    })
    ok(h and h.held, "fair: taken in the end")
    eq(looks, 5, "fair: a free slot with an earlier live waiter is left to it")
    eq(read().what, "suite F", "fair: ... then the lock is this run's")
    has(said[1], "1 run(s) waiting before this one", "fair: says how many wait before it")
    eq(tickets(), {}, "fair: the ticket is gone once the run has its turn")
    queue.release(h)

    -- a newcomer finds the slot free but a live waiter in the line: it waits too (and gives up here), without a
    -- ticket left behind
    ticket("000000000001000-earlier.json", { pid = parent, token = "earlier", what = "earlier" })
    local clk = 0
    local late, late_why = queue.acquire(q(), "suite G", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return clk
      end,
      sleep = function(ms)
        clk = clk + ms
      end,
    })
    eq(late, nil, "fair: a newcomer does not overtake a waiting run")
    has(late_why, "given up", "fair: ... and gives up at its deadline")
    eq(tickets(), { "000000000001000-earlier.json" }, "fair: the newcomer's ticket goes with it")

    -- a ticket older than any wait can be is a crashed run's whose pid another process has now: it holds nobody
    os.remove(dir .. "/000000000001000-earlier.json")
    ticket("000000000000900-reused.json", {
      pid = parent,
      token = "reused",
      what = "crashed long ago",
      since = os.time() - math.floor(queue.MAX_WAIT_MS / 1000) - 7200,
    })
    local fresh_h = queue.acquire(q(), "suite H", say, { max_wait_ms = 100, poll_ms = 50 })
    ok(fresh_h and fresh_h.held, "fair: an expired ticket of a live pid does not hold the line")
    eq(tickets(), {}, "fair: ... and is removed")
    queue.release(fresh_h)
    vim.fn.delete(dir, "rf")
    queue.clock_ms = saved_clock
  end

  -- two slots: a second run goes at once while the first one runs; a third waits for either
  said = {}
  write_lock({ pid = parent, token = "other", started = os.time(), what = "first" })
  local two = queue.acquire(q({ slots = 2 }), "second", say, { max_wait_ms = 200, poll_ms = 20 })
  ok(two and two.held, "two slots: the second run goes at once")
  eq(two and two.held.path, queue.slot_path(lock, 2), "two slots: ... in slot 2")
  eq(#said, 0, "two slots: without a wait")
  queue.release(two)
  eq(io.open(queue.slot_path(lock, 2)) == nil, true, "two slots: the release removes slot 2")
  local f2 = assert(io.open(queue.slot_path(lock, 2), "wb"))
  f2:write(vim.json.encode({ pid = parent, token = "o2", started = os.time(), what = "second" }))
  f2:close()
  local clk = 0
  local third, third_why = queue.acquire(q({ slots = 2 }), "third", say, {
    max_wait_ms = 100,
    poll_ms = 50,
    now = function()
      return clk
    end,
    sleep = function(ms)
      clk = clk + ms
    end,
  })
  eq(third, nil, "two slots full: the third waits (and gives up here)")
  has(third_why, "first", "two slots full: ... names a holder")
  has(said[1] or "", "and 1 more", "two slots full: ... and that there is one more")
  os.remove(queue.slot_path(lock, 2))
  os.remove(lock)

  -- a holder that is gone: taken over
  said = {}
  write_lock({ pid = 2147480000, token = "dead", started = os.time() - 3600, what = "old" })
  h = queue.acquire(q(), "suite C", say, { max_wait_ms = 200, poll_ms = 20 })
  ok(h and h.held, "stale: taken over")
  has(said[1], "left over", "stale: says so")
  eq(read().what, "suite C", "stale: the lock is now this run's")
  queue.release(h)
  write_lock({ garbage = true })
  h = queue.acquire(q(), "suite D", say, { max_wait_ms = 200, poll_ms = 20 })
  ok(h and h.held, "stale: a file that is no lock is taken over too")
  queue.release(h)

  -- waiting has an end
  write_lock({ pid = parent, token = "other", started = os.time(), what = "the long one" })
  local clock = 0
  local none, why = queue.acquire(q(), "suite E", say, {
    max_wait_ms = 100,
    poll_ms = 50,
    now = function()
      return clock
    end,
    sleep = function(ms)
      clock = clock + ms
    end,
  })
  eq(none, nil, "deadline: no handle")
  has(why, "given up", "deadline: says so")
  has(why, "the long one", "deadline: ... and for what")
  eq(read().token, "other", "deadline: the other run's lock stays")

  -- a holder that keeps the slot for hours (a fleet run held it 2.5 h on 2026-11-28, every ci commit waited until it
  -- was ended by hand): the waiters see it again and again, with what it is at, and take the slot over after the limit
  do
    said = {}
    write_lock({
      pid = parent,
      token = "fleet",
      started = os.time() - 60,
      what = "run_all_tests (every personal plugin)",
      doing = "markdown.nvim",
    })
    local t = 0
    local held_h = queue.acquire(q({ max_hold_s = 3600 }), "suite H", say, {
      max_wait_ms = 30 * 60 * 1000,
      poll_ms = 60 * 1000,
      remind_ms = 10 * 60 * 1000,
      now = function()
        return t
      end,
      sleep = function(ms)
        t = t + ms
      end,
    })
    eq(held_h, nil, "hold, within the limit: the holder keeps its slot until the wait ends")
    local lines = table.concat(said, "\n")
    has(lines, "waiting for run_all_tests (every personal plugin)", "hold: the wait is said")
    has(lines, "now: markdown.nvim", "hold: ... with what the holder is at")
    has(lines, "still waiting for run_all_tests", "hold: and said again while it lasts")
    eq(read().token, "fleet", "hold: the holder's lock stays within the limit")

    said = {}
    write_lock({
      pid = parent,
      token = "fleet",
      started = os.time() - 2 * 3600 - 60,
      what = "run_all_tests (every personal plugin)",
    })
    local taken = queue.acquire(q({ max_hold_s = 2 * 3600 }), "suite I", say, {
      max_wait_ms = 200,
      poll_ms = 20,
    })
    ok(taken and taken.held, "hold, beyond the limit: the waiter takes the slot over")
    has(
      table.concat(said, "\n"),
      "longer than the 120 min a run may: taken over",
      "hold: and says so"
    )
    queue.release(taken)
    eq(read(), nil, "hold: released afterwards")

    write_lock({ pid = parent, token = "fleet", started = os.time() - 99999, what = "no limit" })
    local none_h = queue.acquire(q({ max_hold_s = false }), "suite J", say, {
      max_wait_ms = 100,
      poll_ms = 50,
    })
    eq(none_h, nil, "hold, no limit: the holder keeps its slot")
    eq(read().token, "fleet", "hold, no limit: its lock stays")
    os.remove(lock)

    eq(
      queue.from_env(function(name)
        return ({ TESTING_QUEUE_MAX_HOLD = "off" })[name]
      end).max_hold_s,
      false,
      "max hold: off from the environment"
    )
    eq(
      queue.from_env(function(name)
        return ({ TESTING_QUEUE_MAX_HOLD = "900" })[name]
      end).max_hold_s,
      900,
      "max hold: seconds from the environment"
    )
    eq(queue.from_env(function() end).max_hold_s, queue.MAX_HOLD_S, "max hold: the default")

    -- the holder says what it is at
    local mine = queue.acquire(q(), "suite K", say)
    queue.note(mine, "repo 7 of 50: images.nvim")
    eq(read().doing, "repo 7 of 50: images.nvim", "note: in the holder's lock")
    eq(read().what, "suite K", "note: the rest of the lock stays")
    queue.release(mine)
    eq(read(), nil, "note: released afterwards")
    queue.note(mine, "after the end")
    eq(read(), nil, "note: nothing once the slot is given back")
  end

  -- a release never removes the lock of a successor (one that took over meanwhile)
  os.remove(lock)
  h = queue.acquire(q(), "suite F", say)
  write_lock({ pid = parent, token = "successor", started = os.time(), what = "next" })
  queue.release(h)
  eq(read().token, "successor", "release: the successor's lock stays")
  os.remove(lock)

  -- the processes a suite starts never queue
  vim.env[queue.OFF_ENV] = nil
  local inside = queue.quiet_children(function()
    return vim.env[queue.OFF_ENV]
  end)
  eq(inside, "off", "quiet_children: off while the suite runs")
  eq(vim.env[queue.OFF_ENV], nil, "quiet_children: restored after")

  -- the wiring: a whole suite waits, a selected one does not; a `testing ci` with the suite waits, with a selected
  -- suite not. MAX_WAIT_MS = 0: a run that would wait ends at once with exit 3 and says why.
  local proj = tmp .. "/proj"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  put(proj .. "/TESTS/a_spec.lua", "return function(H)\n  H.ok(true, 'a')\nend\n")
  -- a Lua project: `testing ci` derives its pipeline (the suite step among it)
  put(proj .. "/lua/proj/init.lua", "return {}\n")
  put(
    proj .. "/.testing.lua",
    "return { plugin = 'proj', minit = false, guards = { fs = 'off' } }\n"
  )
  write_lock({
    pid = parent,
    token = "other",
    started = os.time(),
    what = "another session's suite",
  })
  local saved_max = queue.MAX_WAIT_MS
  queue.MAX_WAIT_MS = 0
  local cli = require("testing.cli")
  local function main(argv)
    local lines = {}
    local function sink(s)
      lines[#lines + 1] = tostring(s)
    end
    local code = cli.main(argv, {
      out = sink,
      err = sink,
      state_dir = tmp .. "/state",
      cache_dir = tmp .. "/cache",
      color = false,
      queue = q(),
      affected = { getenv = function() end, provider = false },
    })
    return code, table.concat(lines, "\n")
  end
  local code, text = main({ proj, "--no-cache" })
  eq(code, 3, "wiring: the whole suite waits (and gives up at once here)")
  has(text, "another session's suite", "wiring: ... and names what it waited for")
  code, text = main({ proj, "--no-cache", "--file", "TESTS/a_spec.lua" })
  eq(code, 0, "wiring: a selected suite does not wait (" .. text:sub(1, 300) .. ")")
  code, text = main({ "ci", "--root=" .. proj, "--step=suite", "--no-agent" })
  eq(code, 3, "wiring: testing ci with the whole suite waits")
  has(text, "queue:", "wiring: ... and says so")
  code, text = main({
    "ci",
    "--root=" .. proj,
    "--step=suite",
    "--no-agent",
    "--",
    "--file",
    "TESTS/a_spec.lua",
  })
  ok(
    code ~= 3,
    "wiring: testing ci with a selected suite does not wait (exit "
      .. code
      .. ": "
      .. text:sub(1, 300)
      .. ")"
  )
  eq(read().token, "other", "wiring: the other session's lock is untouched")
  queue.MAX_WAIT_MS = saved_max

  -- overtaking (ci commit --no-supersede): a waiting run sees what the others are (`meta`) and leaves when `give_up`
  -- answers; a run that gets its turn at once is never asked
  do
    os.remove(lock)
    vim.fn.delete(queue.waiting_dir(lock), "rf")
    local asked = 0
    h = queue.acquire(q(), "free", say, {
      meta = { sha = "aaa" },
      give_up = function()
        asked = asked + 1
        return "never"
      end,
    })
    ok(h and h.held, "give_up: a free queue is taken")
    eq(asked, 0, "give_up: ... and give_up is never asked")
    eq(read().meta, { sha = "aaa" }, "meta: the lock keeps what the run is")
    eq(queue.others(q()), {}, "others: this process's own lock is not another run")
    queue.release(h)

    write_lock({
      pid = parent,
      token = "holder",
      started = os.time(),
      what = "B",
      meta = { sha = "bbb" },
    })
    local dir = queue.waiting_dir(lock)
    vim.fn.mkdir(dir, "p")
    local f = assert(io.open(dir .. "/000000000000001-dead.json", "wb"))
    f:write(vim.json.encode({ pid = 2147480000, token = "dead", meta = { sha = "ddd" } }))
    f:close()
    eq(
      queue.others(q()),
      { { sha = "bbb" } },
      "others: the live holder's meta, not a dead waiter's"
    )
    eq(queue.others(nil), {}, "others: no queue, nobody")

    local looks, seen = 0, nil
    local h2, reason, overtaken = queue.acquire(q(), "A", say, {
      poll_ms = 1,
      meta = { sha = "aaa" },
      sleep = function() end,
      give_up = function()
        looks = looks + 1
        if looks == 1 then
          for name in vim.fs.dir(dir) do
            if name:find("aaa", 1, true) == nil and name:find("dead", 1, true) == nil then
              seen = name
            end
          end
          return nil
        end
        return "bbb covers it"
      end,
    })
    eq(h2, nil, "give_up: the waiting run gets no turn")
    eq(reason, "bbb covers it", "give_up: ... says the reason give_up gave")
    eq(overtaken, true, "give_up: ... and that it was overtaken, not too long a wait")
    eq(looks, 2, "give_up: asked at every look until it answers")
    ok(seen ~= nil, "give_up: the run had its place in the line while it waited")
    local left = {}
    for name in vim.fs.dir(dir) do
      left[#left + 1] = name
    end
    eq(left, {}, "give_up: its place in the line is gone (and the dead one with it)")
    eq(read().token, "holder", "give_up: the holder's lock is untouched")
    os.remove(lock)
  end

  -- the old place (a run of an older version locks <tmp>/testing/): a live holder there holds the slot, a dead one is
  -- ignored, and neither file is touched
  do
    local legacy = tmp .. "/legacy.lock"
    local function write_legacy(doc)
      local f = assert(io.open(legacy, "wb"))
      f:write(vim.json.encode(doc))
      f:close()
    end
    write_legacy({
      pid = parent,
      token = "old-version",
      started = os.time(),
      what = "a run of an older version",
    })
    said = {}
    local tick = 0
    local waited_h, waited_why = queue.acquire(q({ legacy = legacy }), "suite L", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return tick
      end,
      sleep = function(ms)
        tick = tick + ms
      end,
    })
    eq(waited_h, nil, "old place: a live holder there holds the slot")
    has(waited_why, "a run of an older version", "old place: ... and is named")
    eq(read(), nil, "old place: no lock at the new place meanwhile")
    write_legacy({
      pid = 2147480000,
      token = "old-dead",
      started = os.time(),
      what = "a dead old run",
    })
    local legacy_h =
      queue.acquire(q({ legacy = legacy }), "suite M", say, { max_wait_ms = 100, poll_ms = 50 })
    ok(legacy_h and legacy_h.held, "old place: a dead holder there holds nothing")
    ok(io.open(legacy) ~= nil, "old place: ... and its file is left alone")
    queue.release(legacy_h)
    os.remove(legacy)

    -- an older run waiting at the old place is ahead of a later one at the new place; a dead one there is not, and is
    -- left where it is
    local old_dir = queue.waiting_dir(legacy)
    vim.fn.mkdir(old_dir, "p")
    local function old_ticket(name, doc)
      local f = assert(io.open(old_dir .. "/" .. name, "wb"))
      f:write(vim.json.encode(doc))
      f:close()
    end
    old_ticket(
      "000000000000001-old.json",
      { pid = parent, token = "old-waiter", what = "an older waiter" }
    )
    old_ticket(
      "000000000000000-gone.json",
      { pid = 2147480000, token = "old-gone", what = "a gone waiter" }
    )
    local tick2 = 0
    local behind, behind_why = queue.acquire(q({ legacy = legacy }), "suite N", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return tick2
      end,
      sleep = function(ms)
        tick2 = tick2 + ms
      end,
    })
    eq(behind, nil, "old place: a free slot is left to an older waiter there")
    has(behind_why, "an older waiter", "old place: ... who is named")
    ok(
      io.open(old_dir .. "/000000000000000-gone.json") ~= nil,
      "old place: a gone waiter there is left alone"
    )
    vim.fn.delete(old_dir, "rf")
  end

  -- a pid that went to another process (2026-12-13: a dead run's ticket held the queue 95 min, its pid had become
  -- RuntimeBroker.exe): the process with that pid started after the ticket or lock was written, so it is not their run
  do
    local dir = queue.waiting_dir(lock)
    local late = os.time() - 600
    fake_start = function(pid)
      return pid == parent and late + 300 or 0
    end
    vim.fn.mkdir(dir, "p")
    local f = assert(io.open(dir .. "/000000000000100-reused.json", "wb"))
    f:write(vim.json.encode({
      pid = parent,
      token = "reused",
      what = "the suite of beta.nvim",
      since = late,
    }))
    f:close()
    said = {}
    local reused_h = queue.acquire(q(), "suite R", say, { max_wait_ms = 100, poll_ms = 50 })
    ok(
      reused_h and reused_h.held,
      "reused pid: a ticket whose pid started later does not hold the line"
    )
    has(
      said[1],
      ("the ticket of pid %d is left over (the pid now belongs to a process started later): dropped"):format(
        parent
      ),
      "reused pid: the queue line says so"
    )
    eq(
      io.open(dir .. "/000000000000100-reused.json") == nil,
      true,
      "reused pid: ... and the ticket is gone"
    )
    queue.release(reused_h)

    said = {}
    write_lock({ pid = parent, token = "reused-lock", started = late, what = "a crashed holder" })
    reused_h = queue.acquire(q(), "suite S", say, { max_wait_ms = 100, poll_ms = 50 })
    ok(reused_h and reused_h.held, "reused pid: a lock whose pid started later is taken over")
    has(
      said[1],
      "the lock of pid "
        .. parent
        .. " is left over (the pid now belongs to a process started later)",
      "reused pid: ... and says why"
    )
    queue.release(reused_h)

    -- the same pid, started before the lock: its run, it holds the slot
    fake_start = function()
      return late - 5
    end
    write_lock({ pid = parent, token = "live", started = late, what = "a live holder" })
    local tick = 0
    local kept = queue.acquire(q(), "suite T", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return tick
      end,
      sleep = function(ms)
        tick = tick + ms
      end,
    })
    eq(kept, nil, "reused pid: a holder that started before its lock keeps the slot")
    -- a start that cannot be read: only the pid counts, as before
    fake_start = function()
      return nil
    end
    eq(queue.others(q())[1], nil, "reused pid: others lists only runs with a meta (none here)")
    eq(
      queue.alive(parent, late),
      true,
      "reused pid: a start that cannot be read leaves the pid alive"
    )
    os.remove(lock)
    vim.fn.delete(dir, "rf")
  end

  -- a holder that lives but does nothing (2026-12-13: pid 21424, a `ci commit --quick`, held the quick lane for over
  -- 75 min with no child and 1 s of CPU): after IDLE_S without a child and without CPU its slot is taken over, the
  -- holder runs on; a holder with a child, or whose CPU grows, keeps it
  do
    local idle_clock = 0
    local function fake_clock(extra)
      return vim.tbl_extend("force", {
        max_wait_ms = 30 * 60 * 1000,
        poll_ms = 60 * 1000,
        now = function()
          return idle_clock
        end,
        sleep = function(ms)
          idle_clock = idle_clock + ms
        end,
      }, extra or {})
    end
    fake_children = function()
      return {}
    end
    fake_cpu = function()
      return 1
    end
    write_lock({
      pid = parent,
      token = "stuck",
      started = os.time(),
      what = "ci commit db9aa10 in tn-land2",
    })
    said = {}
    local idle_h = queue.acquire(q(), "suite I", say, fake_clock())
    ok(idle_h and idle_h.held, "idle: a holder without a child and without CPU loses its slot")
    eq(idle_clock, queue.IDLE_S * 1000, "idle: ... after IDLE_S, not before")
    local line = vim.tbl_filter(function(x)
      return x:find("has done nothing", 1, true) ~= nil
    end, said)[1]
    has(
      line,
      ("ci commit db9aa10 in tn-land2 (pid %d) has done nothing for 10 min (no child process"):format(
        parent
      ),
      "idle: the queue line says why"
    )
    has(line, "it runs on beside this one", "idle: ... and that the holder is not ended")
    queue.release(idle_h)

    -- a live child: it works, the slot stays
    fake_children = function()
      return { 4242 }
    end
    write_lock({ pid = parent, token = "busy", started = os.time(), what = "a run with a child" })
    idle_clock = 0
    local kept_h = queue.acquire(q(), "suite J", say, fake_clock())
    eq(kept_h, nil, "idle: a holder with a live child keeps its slot")
    eq(read().token, "busy", "idle: ... its lock stays")

    -- no child, but CPU that grows: it works too
    fake_children = function()
      return {}
    end
    local used = 0
    fake_cpu = function()
      used = used + 2
      return used
    end
    idle_clock = 0
    local cpu_h = queue.acquire(q(), "suite K", say, fake_clock())
    eq(cpu_h, nil, "idle: a holder whose CPU grows keeps its slot")
    eq(read().token, "busy", "idle: ... its lock stays")

    -- no CPU to read (macOS): nothing is taken over
    fake_cpu = function()
      return nil
    end
    idle_clock = 0
    eq(
      queue.acquire(q(), "suite L", say, fake_clock()),
      nil,
      "idle: a CPU that cannot be read changes nothing"
    )
    -- idle_s = false: off
    fake_cpu = function()
      return 1
    end
    idle_clock = 0
    eq(
      queue.acquire(q({ idle_s = false }), "suite M", say, fake_clock()),
      nil,
      "idle: idle_s = false turns it off"
    )
    os.remove(lock)
    fake_cpu = function()
      return 5
    end
    fake_children = function()
      return { 1 }
    end
  end

  -- the waiting line names the run that really holds the slot, never a lock its run left behind (2026-12-13: a new
  -- run said for 40 min "still waiting for ci commit 6206c86 (pid 22584)", a run that had been ended, while a run of
  -- an older version held the slot at the old place)
  do
    local legacy = tmp .. "/legacy-line.lock"
    local f = assert(io.open(legacy, "wb"))
    f:write(vim.json.encode({
      pid = parent,
      token = "old",
      started = os.time(),
      what = "ci commit e39c6a8 in tn-sheets2",
    }))
    f:close()
    write_lock({
      pid = 2147480000,
      token = "ended",
      started = os.time(),
      what = "ci commit 6206c86 in tn-queue",
    })
    local dir = queue.waiting_dir(lock)
    vim.fn.mkdir(dir, "p")
    local t = assert(io.open(dir .. "/000000000000001-ahead.json", "wb"))
    t:write(vim.json.encode({ pid = parent, token = "ahead", what = "an earlier waiter" }))
    t:close()
    said = {}
    local tick = 0
    queue.acquire(q({ legacy = legacy }), "suite N", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return tick
      end,
      sleep = function(ms)
        tick = tick + ms
      end,
    })
    has(said[1], "waiting for ci commit e39c6a8 in tn-sheets2", "line: names the real holder")
    ok(
      said[1] and not said[1]:find("6206c86", 1, true),
      "line: ... not the lock of the ended run: " .. tostring(said[1])
    )
    for _, case in ipairs({ { 10, true }, { 0, false } }) do
      said, tick = {}, 0
      queue.acquire(q({ legacy = legacy }), "suite N", say, {
        max_wait_ms = 100,
        poll_ms = 50,
        now = function()
          return tick
        end,
        sleep = function(ms)
          tick = tick + ms
        end,
        priority = function()
          return case[1]
        end,
      })
      eq(
        said[1] ~= nil and said[1]:find("at low CPU priority", 1, true) ~= nil,
        case[2],
        "line: says when the holder runs low: " .. tostring(said[1])
      )
    end
    os.remove(legacy)
    os.remove(lock)
    vim.fn.delete(dir, "rf")
  end

  proc_start.started = saved_started
  proc_start.cpu, proc_start.children = saved_cpu, saved_children
  vim.env[queue.TOKEN_ENV], vim.env[queue.OFF_ENV] = saved_env.token, saved_env.off
  package.loaded["testing.queue"] = saved_mod
  vim.fn.delete(tmp, "rf")
end
