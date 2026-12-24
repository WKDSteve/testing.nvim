-- TESTS/testing/queue_release_retry_spec.lua -- a lock or a ticket another process reads just then (Windows refuses the
-- delete) is removed at the next try: left behind, it held the queue as long as the process lived, long after its verdict.

---@diagnostic disable: need-check-nil, missing-fields, duplicate-set-field
-- luacheck: globals os.remove

-- The files are in a temp folder of this spec; the refusals are a stand-in of `os.remove`.
return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-qr"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"

  -- a fresh module: the run that hosts this spec may hold the real queue in this very process
  local saved_mod = package.loaded["testing.queue"]
  local saved_token = vim.env.TESTING_HEAVY_RUN
  package.loaded["testing.queue"] = nil
  local queue = require("testing.queue")
  vim.env[queue.TOKEN_ENV] = nil

  local real, refusals, refused = os.remove, 0, {}
  local slept = 0
  local function sleep()
    slept = slept + 1
  end
  local function acquire()
    return queue.acquire({ path = lock, off = false }, "suite", function() end, { sleep = sleep })
  end
  local function there(path)
    return vim.uv.fs_stat(path) ~= nil
  end

  local ran, err = pcall(function()
    os.remove = function(path)
      if refusals > 0 and vim.startswith(vim.fs.normalize(path), tmp) then
        refusals = refusals - 1
        refused[#refused + 1] = vim.fs.basename(path)
        return nil, path .. ": Permission denied", 13
      end
      return real(path)
    end

    local h = acquire()
    ok(h and h.held, "the queue is taken")
    refusals, slept = 3, 0
    queue.release(h, sleep)
    eq(refused, { "heavy.lock", "heavy.lock", "heavy.lock" }, "release: refused three times")
    ok(not there(lock), "release: the lock is gone all the same")
    eq(slept, 3, "release: a pause before each new try")
    refusals = 0
    real(lock)

    -- refused for good: bounded, and the process goes on
    h = acquire()
    refusals, slept = math.huge, 0
    queue.release(h, sleep)
    refusals = 0
    ok(slept > 0 and slept <= 250, "release: a bounded wait, not " .. slept .. " tries")
    eq(vim.env[queue.TOKEN_ENV], nil, "release: the token is given back")

    -- another run took the slot over between two tries: its lock stays
    real(lock)
    h = acquire()
    refusals = 1
    queue.release(h, function()
      vim.fn.writefile({ vim.json.encode({ pid = vim.uv.os_getpid(), token = "another" }) }, lock)
    end)
    ok(there(lock), "release: the lock of another run is not removed")
    real(lock)

    -- the ticket of a run that waited: left in the line, it would hold back every run behind it
    vim.fn.writefile(
      { vim.json.encode({ pid = vim.uv.os_getppid(), token = "first", started = os.time() }) },
      lock
    )
    refused = {}
    local looks = 0
    h = queue.acquire({ path = lock, off = false }, "suite", function() end, {
      max_wait_ms = 20000,
      sleep = function()
        looks = looks + 1
        if looks == 1 then
          real(lock)
          refusals = 2
        end
      end,
    })
    ok(h and h.held, "waited, then taken")
    eq(#refused, 2, "ticket: refused twice")
    eq(vim.fn.readdir(queue.waiting_dir(lock)), {}, "ticket: it is gone all the same")
    queue.release(h, sleep)
  end)

  os.remove = real
  package.loaded["testing.queue"] = saved_mod
  vim.env.TESTING_HEAVY_RUN = saved_token
  vim.fn.delete(tmp, "rf")
  ok(ran, tostring(err))
end
