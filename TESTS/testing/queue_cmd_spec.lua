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
  local function run(argv, queue_arg, wsl_lane)
    local out, err = {}, {}
    local code = cmd.main(argv, {
      queue = queue_arg,
      wsl_lane = wsl_lane,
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

  ---UTF-16LE, as `wsl.exe --list` writes it
  ---@param text string
  ---@return string
  local function u16(text)
    return "\255\254" .. text:gsub(".", "%0\0")
  end

  -- the checks in WSL2 stand beside the queue, with no number: the lock goes to any of them
  local lane = function()
    return require("testing.ci.wsl").lane(function(argv)
      if argv[2] == "--list" then
        return argv[3] == "--verbose"
            and u16("  NAME   STATE   VERSION\r\n* Ubuntu   Running   2\r\n")
          or u16("Ubuntu\r\n")
      end
      return ("wait 12 %d lib.nvim@aaaaaaaa full\nhold 11 %d tasks.nvim@bbbbbbbb quick\n"):format(
        t0 + 60,
        t0
      ) .. ("wait 13 %d ui.nvim@cccccccc quick\nwait 14  \n"):format(t0 + 30)
    end)
  end
  _, out = run({}, q, lane)
  has(out, "1 running, 1 waiting", "wsl: the queue's own count stays")
  has(
    out,
    "checks in WSL2: 1 running, 2 waiting\n"
      .. "running  pid 11 in WSL2  for 2 min  tasks.nvim@bbbbbbbb quick\n"
      .. "waiting  pid 13 in WSL2  waited 2 min  ui.nvim@cccccccc quick\n"
      .. "waiting  pid 12 in WSL2  waited 60 s  lib.nvim@aaaaaaaa full",
    "wsl: the running check, then the waiting ones, the longest wait first"
  )
  _, jout = run({ "--json" }, q, lane)
  list = vim.json.decode(jout)
  ok(
    #list == 5 and list[3].lane == "wsl" and list[3].waited_s == 120 and list[1].lane == nil,
    "wsl: in the JSON behind the queue, marked: " .. jout
  )
  local asked = {}
  H.eq(
    require("testing.ci.wsl").lane(function(argv)
      asked[#asked + 1] = argv[2]
      return argv[3] == "--verbose" and u16("* Ubuntu   Stopped   2\r\n") or "\r\0\n\0"
    end),
    {},
    "wsl: no distribution runs, no check"
  )
  H.eq(asked, { "--list", "--list" }, "wsl: and none is started to ask")
  -- only docker-desktop runs, the default distribution (where the mirror lives) does not: `wsl.exe -e` would start it
  asked = {}
  H.eq(
    require("testing.ci.wsl").lane(function(argv)
      asked[#asked + 1] = argv[2]
      return argv[3] == "--verbose"
          and u16(
            "  NAME   STATE   VERSION\r\n* Ubuntu   Stopped   2\r\n  docker-desktop   Running   2\r\n"
          )
        or u16("docker-desktop\r\n")
    end),
    {},
    "wsl: another distribution runs, the default one does not: no check"
  )
  H.eq(asked, { "--list", "--list" }, "wsl: ... and the default one is not started to ask")

  -- off, usage
  local _, offout = run({}, { path = lock, off = true })
  has(offout, "switched off", "off: said")
  code = run({ "--bogus" }, q)
  ok(code == 2, "usage: an unknown argument is exit 2")

  vim.fn.delete(tmp, "rf")
end
