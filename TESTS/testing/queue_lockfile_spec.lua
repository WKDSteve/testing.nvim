-- TESTS/testing/queue_lockfile_spec.lua -- the lock file of the queue while it is not (yet) readable: one that is being
-- written is not a left-over one.

---@diagnostic disable: need-check-nil, missing-fields

-- The lock files are in a temp folder of this spec.
return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  -- a fresh module: the run that hosts this spec may hold the real queue in this very process
  local saved_mod = package.loaded["testing.queue"]
  local saved_token = vim.env.TESTING_HEAVY_RUN
  package.loaded["testing.queue"] = nil
  local queue = require("testing.queue")
  vim.env[queue.TOKEN_ENV] = nil

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ql"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"
  local said = {}
  local function say(s)
    said[#said + 1] = s
  end
  local function write(text)
    local f = assert(io.open(lock, "wb"))
    f:write(text)
    f:close()
  end
  local function content()
    local f = io.open(lock, "rb")
    if not f then
      return nil
    end
    local text = f:read("*a")
    f:close()
    return text
  end
  local function acquire()
    local clock = 0
    return queue.acquire({ path = lock, off = false }, "suite", say, {
      max_wait_ms = 100,
      poll_ms = 50,
      now = function()
        return clock
      end,
      sleep = function(ms)
        clock = clock + ms
      end,
    })
  end

  -- created and not written yet (another run is between the two), or written half
  for _, text in ipairs({ "", '{"pid":' }) do
    write(text)
    local h = acquire()
    eq(h, nil, "a fresh unreadable lock holds the slot: " .. vim.inspect(text))
    eq(content(), text, "... and stays: " .. vim.inspect(text))
    queue.release(h)
  end

  -- old enough that no write can still be going on: a left-over one
  write("")
  local then_s = os.time() - 3600
  assert(vim.uv.fs_utime(lock, then_s, then_s))
  local h = acquire()
  ok(h and h.held, "an old unreadable lock is taken over")
  queue.release(h)

  package.loaded["testing.queue"] = saved_mod
  vim.env.TESTING_HEAVY_RUN = saved_token
  vim.fn.delete(tmp, "rf")
end
