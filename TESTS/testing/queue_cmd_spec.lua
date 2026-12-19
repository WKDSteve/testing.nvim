-- TESTS/testing/queue_cmd_spec.lua -- `testing queue`: the live heavy runs of the machine, running and waiting; an empty
-- queue says so, a lock of a dead process is never shown as alive.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end
  local function lacks(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) == nil,
      ("%s: %s must not be in %s"):format(msg, part, vim.inspect(s))
    )
  end

  local queue = require("testing.queue")
  local cmd = require("testing.queue_cmd")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-queue-cmd"
  vim.fn.mkdir(tmp, "p")
  local lock = tmp .. "/heavy.lock"
  local q = { path = lock, off = false, slots = 1 }
  local me = vim.uv.os_getpid()
  local t0 = os.time()
  local function write(path, doc)
    local f = assert(io.open(path, "wb"))
    f:write(vim.json.encode(doc))
    f:close()
  end
  local function run(argv, queue_arg)
    local out, err = {}, {}
    local code = cmd.main(argv, {
      queue = queue_arg,
      now = function()
        return t0 + 120
      end,
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    })
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end

  -- positive: nothing there says so explicitly
  local code, out = run({}, q)
  ok(code == 0, "empty: exit 0")
  has(out, "empty", "empty: the queue says it is empty")

  -- one holder and one live waiter (ticket) and a dead waiter
  write(lock, {
    pid = me,
    token = "h",
    started = t0,
    what = "ci commit abc",
    meta = { repo = "E:/repos/lib.nvim/.git", sha = "0123456789abcdef", profile = "full" },
  })
  local dir = queue.waiting_dir(lock)
  vim.fn.mkdir(dir, "p")
  write(
    dir .. "/000000000000002-live.json",
    { pid = me, token = "w", since = t0, what = "waiting run" }
  )
  write(
    dir .. "/000000000000001-dead.json",
    { pid = 2147480000, token = "d", since = t0, what = "dead run" }
  )
  code, out = run({}, q)
  ok(code == 0, "list: exit 0")
  has(out, "1 running, 1 waiting", "list: counts only live runs")
  has(out, "running  slot 1", "list: the holder")
  has(out, "repo lib.nvim", "list: the repository of the holder")
  has(out, "sha 01234567", "list: the commit")
  has(out, "for 2 min", "list: how long it runs")
  has(out, "waiting  #1", "list: the waiting run, first in line")
  has(out, "waited 2 min", "list: how long it waits")
  lacks(out, "dead run", "list: a dead process is not shown")

  -- --json
  local _, jout = run({ "--json" }, q)
  local list = vim.json.decode(jout)
  ok(
    #list == 2 and list[1].state == "running" and list[2].state == "waiting",
    "json: holder first, then waiter"
  )
  ok(list[2].waited_s == 120, "json: waited_s")

  -- off, usage
  local _, offout = run({}, { path = lock, off = true })
  has(offout, "switched off", "off: said")
  code = run({ "--bogus" }, q)
  ok(code == 2, "usage: an unknown argument is exit 2")

  vim.fn.delete(tmp, "rf")
end
