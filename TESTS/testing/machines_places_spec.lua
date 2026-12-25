-- TESTS/testing/machines_places_spec.lua -- `testing machines`: taken and free places. An ssh machine by the locks of
-- its places, this machine by its queue, WSL2 by the lock of the mirror; what is not known is missing, never 0.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local eq = H.eq
  local machines = require("testing.machines")
  local places = require("testing.machines_places")
  local queue = require("testing.queue")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-places"
  vim.fn.mkdir(tmp, "p")
  local me = vim.uv.os_getpid()
  local now = os.time()
  local stamp = os.date("!%Y-%m-%dT%H:%M:%SZ", now)
  local function write(path, doc)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(vim.json.encode(doc))
    f:close()
  end
  local function part(m)
    return { slots = m.slots, busy = m.busy, free = m.free, waiting = m.waiting }
  end
  local box = assert(
    machines.validate({ id = "box1", host = "192.0.2.10", lock = ".cache/testing-remote/lock" })
  )
  local function asked(stdout, code)
    local answers = { box1 = { code = code or 0, stdout = stdout, stderr = "" } }
    return machines.document({ box }, { answers = answers, now = now }).machines[1]
  end

  -- ssh: the answer of the probe
  eq(part(asked("load 0.5 4 4096000\nplaces 0\n")), { slots = 1, busy = 0, free = 1 }, "ssh: free")
  eq(
    part(asked("load 0.5 4 4096000\nlock busy\nplaces 1\n")),
    { slots = 1, busy = 1, free = 0 },
    "ssh: taken"
  )
  eq(part(asked("lock busy\nplaces 7\n")), { slots = 1, busy = 1, free = 0 }, "ssh: never below 0")
  eq(part(asked("load 0.5 4 4096000\n")), { slots = 1 }, "ssh: a machine that does not say it")
  eq(part(asked("places many\n")), { slots = 1 }, "ssh: a line that is no number")
  eq(part(asked("places 0\n", 255)), { slots = 1 }, "ssh: a machine that does not answer")
  local chat = asked("places 0\nchat 1700000000\n")
  ok(chat.free == 1 and chat.current.what == "chat", "ssh: an open chat takes no place")

  -- the real script against real locks, where there is `flock`
  if vim.fn.executable("sh") == 1 and vim.fn.executable("flock") == 1 then
    local two = vim.tbl_extend("force", box, { slots = 2 })
    local home = tmp .. "/home"
    vim.fn.mkdir(home .. "/.cache/testing-remote", "p")
    local function probe(held)
      local script = machines.probe_script(two, tmp .. "/noproc")
      local argv = { "sh", "-s" }
      for _, name in ipairs(held) do
        local file = home .. "/.cache/testing-remote/" .. name
        vim.fn.writefile({}, file)
        argv = vim.list_extend({ "flock", file }, argv)
      end
      local res = vim
        .system(argv, { text = true, stdin = script, env = { HOME = home }, timeout = 20000 })
        :wait()
      eq(res.code, 0, "probe: exit 0")
      eq(res.stderr, "", "probe: nothing on stderr")
      local _, current, taken = machines.parse_answer(res.stdout)
      return taken, current and current.what
    end
    eq({ probe({}) }, { 0 }, "probe: nobody holds a place")
    eq({ probe({ "lock.2" }) }, { 1, "busy" }, "probe: the second place counts too")
    eq({ probe({ "lock", "lock.2" }) }, { 2, "busy" }, "probe: both are taken")
    local note = assert(io.open(home .. "/.cache/testing-remote/current.json", "wb"))
    note:write('{"what":"ci commit"}')
    note:close()
    eq({ probe({ "lock" }) }, { 1, "ci commit" }, "probe: a note without an end of line")
  else
    print("n/a  the probe against real locks: no sh or no flock here")
  end

  -- this machine: the same list as `testing queue`
  local q = { path = tmp .. "/heavy.lock", off = false, slots = 2 }
  local list = { { id = "here", label = "Here", kind = "local", capabilities = {}, slots = 1 } }
  local function here(o)
    local opts = vim.tbl_extend("force", { now = now, own = places.own(q) }, o or {})
    return machines.document(list, opts).machines[1]
  end
  eq(
    part(here()),
    { slots = 2, busy = 0, free = 2, waiting = 0 },
    "own: an empty queue, with its slots and not those of the list"
  )
  ok(here().current == nil, "own: nothing runs")
  write(queue.lane(q, "quick").path, { pid = me, started = now, what = "ci commit 1234567 in wt" })
  local quick = here()
  ok(
    quick.free == 2 and quick.current.what == "ci commit",
    "own: a quick run is told and takes no place"
  )
  write(q.path, {
    pid = me,
    started = now,
    what = "ci commit 0123abc in secret-folder",
    meta = { repo = "C:\\Users\\someone\\x.nvim\\.git", sha = "0123abcdef012345", profile = "full" },
  })
  for n = 1, 2 do
    write(
      queue.waiting_dir(q.path) .. ("/%d.json"):format(n),
      { pid = me, since = now, what = "the suite of y" }
    )
  end
  local busy = here()
  eq(part(busy), { slots = 2, busy = 1, free = 1, waiting = 2 }, "own: one runs, two wait")
  eq(
    busy.current,
    { what = "ci commit", repo = "x.nvim", sha = "0123abcd", since = stamp },
    "own: the heavy run comes first"
  )
  local text = vim.json.encode(busy)
  for _, word in ipairs({ "secret", "someone", "Users" }) do
    ok(not text:find(word, 1, true), "own: no folder in it: " .. word)
  end
  eq(part(here({ probe = false })), { slots = 1 }, "own: --no-probe knows nothing")
  ok(places.own(nil) == nil, "own: no queue, not known")
  ok(places.own({ path = q.path, off = true, slots = 1 }) == nil, "own: switched off, not known")

  -- the words of a run without the folder
  for what, want in pairs({
    ["testing ci full of wt"] = "testing ci full",
    ["the suite of wt"] = "the suite",
    ["testing ci --on=linux of wt"] = "testing ci --on=linux",
    [""] = "busy",
  }) do
    eq(places.current({ what = what }).what, want, "current: " .. what)
  end

  -- WSL2: a place of its own; an empty list of a WSL that did not answer says nothing
  local wsl = { { id = "w", label = "W", kind = "wsl", capabilities = {}, slots = 1 } }
  local entries = {
    { state = "running", pid = 11, since = now, what = "tasks.nvim@bbbbbbbbcc quick" },
    { state = "waiting", pid = 12, since = now, what = "ui.nvim@cccccccc full" },
  }
  local function linux(got, known, up)
    return machines.document(wsl, {
      now = now,
      wsl_probe = function()
        return up ~= false
      end,
      wsl_places = function()
        return places.wsl(got, known)
      end,
    }).machines[1]
  end
  local w = linux(entries, true)
  eq(part(w), { slots = 1, busy = 1, free = 0, waiting = 1 }, "wsl: one runs, one waits")
  eq(
    w.current,
    { what = "ci commit", repo = "tasks.nvim", sha = "bbbbbbbb", since = stamp },
    "wsl: what runs"
  )
  eq(part(linux({}, true)), { slots = 1, busy = 0, free = 1, waiting = 0 }, "wsl: free")
  eq(part(linux({}, false)), { slots = 1 }, "wsl: no answer, not known")
  eq(part(linux({}, true, false)), { slots = 1 }, "wsl: not there, not known")
  local lane = require("testing.ci.wsl").lane
  eq({ lane(function() end) }, { {}, false }, "wsl: a list that cannot be read is no empty one")
  eq({
    lane(function(argv)
      return argv[3] == "--verbose" and "* Ubuntu   Stopped   2\n" or ""
    end),
  }, { {}, true }, "wsl: it does not run, so nothing runs in it")

  -- the command: the queue and the lane of the entry reach the document, --no-probe asks neither
  local out, lanes = {}, 0
  local sv = {
    out = function(s)
      out[#out + 1] = s
    end,
    err = function() end,
    list = vim.list_extend(vim.list_slice(list), wsl),
    answers = {},
    metrics = { path = tmp .. "/none.jsonl" },
    queue = q,
    wsl_probe = function()
      return true
    end,
    wsl_lane = function()
      lanes = lanes + 1
      return entries, true
    end,
  }
  eq(machines.main({ "--json" }, sv), 0, "main: exit 0")
  local doc = vim.json.decode(out[1])
  eq({ doc.machines[1].free, doc.machines[2].free }, { 1, 0 }, "main: the places of both")
  out = {}
  machines.main({}, sv)
  ok(out[1]:find("1 of 2 free  2 waiting", 1, true), "main: in the table: " .. out[1])
  lanes, out = 0, {}
  machines.main({ "--json", "--no-probe" }, sv)
  doc = vim.json.decode(out[1])
  ok(doc.machines[1].free == nil and lanes == 0, "main: --no-probe asks nobody")

  -- both commands are asked by apps with a time limit: they keep their priority
  local priority = require("testing.priority")
  ok(not priority.heavy({ "queue", "--json" }), "priority: testing queue is not lowered")
  ok(not priority.heavy({ "machines", "--json" }), "priority: testing machines is not lowered")
end
