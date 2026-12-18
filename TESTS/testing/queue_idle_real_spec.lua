-- TESTS/testing/queue_idle_real_spec.lua -- the idle takeover of testing.queue with REAL holder processes (queue_spec
-- checks the rule with replaced `proc_start.cpu` / `proc_start.children`): a holder that only sleeps loses its slot to
-- the waiting run, a holder with a live child keeps it. `idle_s` is a few seconds, the CPU threshold stays as it is.

---@diagnostic disable: need-check-nil, missing-fields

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

  local proc_start = require("testing.proc_start")
  -- the CPU of a process cannot be read everywhere (macOS): then the rule does not apply and nothing is asked
  local uv = vim.uv or vim.loop
  if proc_start.cpu(uv.os_getpid()) == nil then
    print("n/a  the CPU time of a process cannot be read on this system")
    return
  end

  -- on Windows every console process has a conhost.exe child: a sleeper never counts as "without a child" there
  if vim.fn.has("win32") == 1 then
    print(
      "n/a  a process that only sleeps has a child on Windows (conhost.exe): the rule cannot apply"
    )
    return
  end

  -- a fresh module: the run that hosts this spec may hold the real queue in this very process
  local saved_mod = package.loaded["testing.queue"]
  package.loaded["testing.queue"] = nil
  local queue = require("testing.queue")
  local saved_env = { token = vim.env[queue.TOKEN_ENV], off = vim.env[queue.OFF_ENV] }
  vim.env[queue.TOKEN_ENV] = nil

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-queue-idle-real"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"
  local IDLE_S = 3
  local function q()
    return { path = lock, off = false, idle_s = IDLE_S }
  end
  local said = {}
  local function say(s)
    said[#said + 1] = s
  end

  local SLEEP = "lua while true do vim.uv.sleep(200) end"
  local started = {}
  ---A nvim that does nothing but sleep; `with_child`: it first starts a second one, which sleeps too.
  ---@param with_child boolean
  ---@return integer pid
  local function start_holder(with_child)
    local code = SLEEP
    if with_child then
      code = ("lua vim.system({ vim.v.progpath, '-n', '-i', 'NONE', '--headless', '-u', 'NONE', '-c', %q }); %s"):format(
        SLEEP,
        (SLEEP:gsub("^lua ", ""))
      )
    end
    local proc =
      vim.system({ vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-c", code })
    started[#started + 1] = proc
    return proc.pid
  end
  ---Ends the processes this spec started: the holder and the children it has.
  local function stop_all()
    for _, proc in ipairs(started) do
      for _, kid in ipairs(proc_start.children(proc.pid) or {}) do
        pcall(uv.kill, kid, "sigkill")
      end
      pcall(proc.kill, proc, 9)
    end
    started = {}
  end

  local passed, err = pcall(function()
    -- 1. a holder that only sleeps: taken over after idle_s, the line says why
    local pid = start_holder(false)
    ok(
      vim.wait(10000, function()
        return proc_start.cpu(pid) ~= nil
      end, 50),
      "the holder is running"
    )
    local f = assert(io.open(lock, "wb"))
    f:write(vim.json.encode({
      pid = pid,
      token = "sleeper",
      started = os.time(),
      what = "a holder that sleeps",
    }))
    f:close()
    local t0 = vim.uv.hrtime()
    local handle = queue.acquire(q(), "suite waiting", say, { max_wait_ms = 25000, poll_ms = 500 })
    local took = (vim.uv.hrtime() - t0) / 1e9
    ok(handle and handle.held, "sleeping holder: the waiting run takes the slot over")
    ok(took >= IDLE_S - 0.5, "sleeping holder: not before idle_s: " .. took)
    local line = vim.tbl_filter(function(x)
      return x:find("has done nothing", 1, true) ~= nil
    end, said)[1]
    has(
      line,
      ("(pid %d) has done nothing for"):format(pid),
      "sleeping holder: the queue line says why"
    )
    queue.release(handle)
    stop_all()
    os.remove(lock)

    -- 2. a holder with a live child (which sleeps too): it works, the slot stays within a wait of more than idle_s
    said = {}
    pid = start_holder(true)
    ok(
      vim.wait(10000, function()
        return #(proc_start.children(pid) or {}) > 0
      end, 50),
      "the holder has started its child"
    )
    f = assert(io.open(lock, "wb"))
    f:write(vim.json.encode({
      pid = pid,
      token = "parent",
      started = os.time(),
      what = "a holder with a child",
    }))
    f:close()
    handle = queue.acquire(
      q(),
      "suite waiting 2",
      say,
      { max_wait_ms = (IDLE_S + 3) * 1000, poll_ms = 500 }
    )
    eq(handle, nil, "holder with a child: the slot is not taken over")
    eq(#vim.tbl_filter(function(x)
      return x:find("has done nothing", 1, true) ~= nil
    end, said), 0, "holder with a child: nothing is said about idleness")
    eq(
      vim.json.decode(vim.fn.readfile(lock)[1]).token,
      "parent",
      "holder with a child: its lock stays"
    )
  end)

  stop_all()
  vim.env[queue.TOKEN_ENV], vim.env[queue.OFF_ENV] = saved_env.token, saved_env.off
  package.loaded["testing.queue"] = saved_mod
  vim.fn.delete(tmp, "rf")
  if not passed then
    error(err, 0)
  end
end
