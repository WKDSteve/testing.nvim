-- TESTS/testing/queue_create_retry_spec.lua -- a lock file that cannot be created for a moment (Windows: the delete of
-- the last one is still pending, EPERM) does not start the run outside the queue.

---@diagnostic disable: need-check-nil, missing-fields

-- The lock files are in a temp folder of this spec; the refusals are a stand-in of the create.
return function(H)
  local ok = H.ok
  local function eq(a, b, msg)
    return ok(
      vim.deep_equal(a, b),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(b), vim.inspect(a))
    )
  end

  local CREATE = "lib.nvim.fs.create_exclusive"
  local real = require(CREATE)
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-qc"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"

  local refusals = 0
  -- a fresh module with the stand-in: the run that hosts this spec may hold the real queue in this very process
  local saved_mod = package.loaded["testing.queue"]
  local saved_token = vim.env.TESTING_HEAVY_RUN
  package.loaded[CREATE] = setmetatable({ is_exists = real.is_exists }, {
    __call = function(_, path, content)
      if path == lock and refusals > 0 then
        refusals = refusals - 1
        return false, "open failed: EPERM: operation not permitted: " .. path
      end
      return real(path, content)
    end,
  })
  package.loaded["testing.queue"] = nil
  local queue = require("testing.queue")
  package.loaded[CREATE] = real
  vim.env[queue.TOKEN_ENV] = nil

  local said, slept = {}, 0
  local function acquire()
    said, slept = {}, 0
    return queue.acquire({ path = lock, off = false }, "suite", function(s)
      said[#said + 1] = s
    end, {
      sleep = function()
        slept = slept + 1
      end,
    })
  end

  refusals = 3
  local h = acquire()
  ok(h and h.held, "refused for a moment: the run still takes the queue")
  eq(said, {}, "... without a word")
  eq(slept, 3, "... after it asked again")
  queue.release(h)

  -- a folder that never takes the file: the run goes on without the queue, after a bounded while
  refusals = math.huge
  h = acquire()
  eq(h, { noop = true }, "refused for good: the run goes on")
  ok((said[1] or ""):find("no lock file", 1, true) ~= nil, "... and says so")
  ok(slept > 0 and slept <= 100, "... after a bounded wait, not " .. slept .. " looks")

  package.loaded["testing.queue"] = saved_mod
  vim.env.TESTING_HEAVY_RUN = saved_token
  vim.fn.delete(tmp, "rf")
end
