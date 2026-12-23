-- TESTS/testing/ci_land_queue_spec.lua -- the line of lands (testing.ci.land_queue): lands of one repository and branch on
-- this machine wait for each other (one lane `land-<hash>`, the identity of the repository and not a folder name), the
-- waiting one says on whom, a holder that is gone frees the lane, one that only waits for GitHub is not taken over for
-- idleness, the slot goes back on every way out (exit 3, a thrown error), a commit that landed meanwhile ends the wait,
-- a green one waits only briefly, `--no-queue` skips it all. git, GitHub and the clock are fakes.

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

  -- fresh modules: the run that hosts this spec may hold the real queue in this very process
  local saved_mods = {
    queue = package.loaded["testing.queue"],
    lq = package.loaded["testing.ci.land_queue"],
  }
  package.loaded["testing.queue"], package.loaded["testing.ci.land_queue"] = nil, nil
  local queue = require("testing.queue")
  local lq = require("testing.ci.land_queue")
  local land = require("testing.ci.land")
  local saved_deps = vim.deepcopy(land.deps)
  local proc_start = require("testing.proc_start")
  local saved_ps = { proc_start.started, proc_start.cpu, proc_start.children }
  -- (fakes of the module's functions on purpose, restored at the end) every holder is old, does nothing: no child, no CPU
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.started = function()
    return 0
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.cpu = function()
    return 5
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  proc_start.children = function()
    return {}
  end

  local SHA = ("a"):rep(40)
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-landq"
  vim.fn.mkdir(tmp, "p")
  local heavy = tmp .. "/heavy.lock"
  local parent = vim.uv.os_getppid()
  local URL = "https://github.com/WKDSteve/demo.git"

  -- normalized URLs: one repository however it is spelled
  eq(
    lq.normalize_url("git@github.com:WKDSteve/demo.git"),
    "github.com/wkdsteve/demo",
    "url: scp form"
  )
  eq(lq.normalize_url("https://github.com/WKDSteve/demo"), "github.com/wkdsteve/demo", "url: https")
  eq(
    lq.normalize_url("ssh://git@github.com:22/WKDSteve/demo.git/"),
    "github.com/wkdsteve/demo",
    "url: ssh with a port, a trailing slash"
  )

  ---@type table<string, string> root -> the URL of its remote
  local urls = {}
  local function lane_of(root, branch)
    return (
      lq.lane_name(root, "origin", branch or "main", function(_, a)
        return 0, urls[root] or URL, ""
      end)
    )
  end
  urls["/w/a"], urls["/w/b"], urls["/w/c"] =
    URL, "git@github.com:wkdsteve/demo.git", "https://x/other.git"
  eq(lane_of("/w/a"), lane_of("/w/b"), "lane: two worktrees or clones of one repository meet")
  ok(lane_of("/w/a") ~= lane_of("/w/c"), "lane: another repository has its own")
  ok(lane_of("/w/a") ~= lane_of("/w/a", "dev"), "lane: another target branch has its own")
  ok(lane_of("/w/a"):match("^land%-%x+$") ~= nil, "lane: a plain name the queue accepts")

  local function lock_path(root, branch)
    return queue.lane({ path = heavy, off = false }, lane_of(root, branch)).path
  end
  local function write_lock(path, doc)
    local f = assert(io.open(path, "wb"))
    f:write(vim.json.encode(doc))
    f:close()
  end

  ---One land. `o.root`, `o.holder` (a lock of the lane before: nil, "alive", "dead"), `o.on_sleep(n)`, `o.landed` (the
  ---commit is on main already), `o.green`, `o.fetch` (code of every fetch, default 1: the land ends with exit 3),
  ---`o.boom` (a fetch throws), `o.argv`, `o.wait_min`.
  local function go(o)
    local w = { calls = {}, said = {}, sleeps = 0, revs = {} }
    local clock_s = 10000
    local root = o.root or "/w/a"
    local lock = lock_path(root)
    os.remove(lock)
    vim.fn.delete(queue.waiting_dir(lock), "rf")
    if o.holder then
      write_lock(lock, {
        pid = o.holder == "alive" and parent or 2147480000,
        token = "other",
        started = os.time() - 30,
        what = "land ccccccc on origin/main (demo)",
      })
    end
    land.deps.now = function()
      return clock_s
    end
    land.deps.git = function(_, args)
      local cmd = args[1]
      w.calls[#w.calls + 1] = cmd
      if cmd == "remote" then
        return 0, urls[root] or URL, ""
      elseif cmd == "rev-parse" then
        local rev = args[#args]
        w.revs[#w.revs + 1] = rev
        -- `HEAD` moves on after it was read once (a commit in the worktree during the wait)
        if
          rev == "HEAD^{commit}"
          and #vim.tbl_filter(function(r)
            return r == rev
          end, w.revs) > 1
        then
          return 0, ("d"):rep(40) .. "\n", ""
        end
        return 0, SHA .. "\n", ""
      elseif cmd == "merge-base" then
        if args[3] == SHA then
          return o.landed and 0 or 1, "", "" -- is the commit on main?
        end
        return o.green and 0 or 1, "", "" -- is main an ancestor of the commit?
      elseif cmd == "fetch" then
        w.token_seen = vim.env.TESTING_HEAVY_RUN
        if o.boom then
          error("boom")
        end
        return o.fetch or 1, "", "fake fetch"
      end
      return 0, "", ""
    end
    land.deps.remote = function()
      if o.green then
        return { overall = "success", run = { status = "completed" } }, "t"
      end
      return { overall = "unknown" }, "t"
    end
    local args = assert(land.parse(o.argv or {}))
    args.root = root
    args.queue = { path = heavy, off = false }
    args.queue_wait = o.wait_min
    args.queue_opts = {
      poll_ms = 60000,
      now = function()
        return clock_s * 1000
      end,
      sleep = function(ms)
        w.sleeps = w.sleeps + 1
        clock_s = clock_s + ms / 1000
        if o.on_sleep then
          o.on_sleep(w.sleeps, lock, w)
        end
      end,
    }
    local okrun, code = pcall(land.run, args, function(s)
      w.said[#w.said + 1] = s
    end, tmp)
    w.ok, w.code, w.lock, w.args = okrun, code, lock, args
    w.said_all = table.concat(w.said, "\n")
    return w
  end
  local function exists(p)
    return vim.uv.fs_stat(p) ~= nil
  end

  -- alone: it takes the lane, goes, and the slot is back at the end (exit 3: the fake fetch fails)
  local w = go({})
  eq(w.code, 3, "alone: the land ran (its fetch failed: exit 3)")
  eq(w.sleeps, 0, "alone: no wait")
  eq(
    w.token_seen,
    nil,
    "alone: the land lane's slot gives its git calls no token (they queue as before)"
  )
  ok(not exists(w.lock), "alone: the slot is given back at exit 3, at once")

  -- a holder of the same repository: wait, say on whom, push and fetch nothing meanwhile, then go
  local fetches_while_waiting
  w = go({
    holder = "alive",
    on_sleep = function(n, lock, ww)
      if n == 1 then
        fetches_while_waiting = #vim.tbl_filter(function(c)
          return c == "fetch" or c == "push"
        end, ww.calls)
      end
      if n == 3 then
        os.remove(lock)
      end
    end,
  })
  eq(w.sleeps, 3, "wait: it waited until the holder was gone")
  eq(fetches_while_waiting, 0, "wait: nothing fetched or pushed before its turn")
  has(w.said_all, "waiting for land ccccccc on origin/main (demo)", "wait: says what it waits for")
  has(w.said_all, "pid " .. parent, "wait: ... and who")
  eq(w.code, 3, "wait: then it lands (here: its fetch failed)")
  ok(not exists(w.lock), "wait: the slot is back after it")

  -- the commit that queued is the one that lands: HEAD moving during the wait changes nothing, in every round
  w = go({
    holder = "alive",
    on_sleep = function(n, lock)
      if n == 2 then
        os.remove(lock)
      end
    end,
  })
  eq(w.sleeps, 2, "pinned: it waited")
  eq(#vim.tbl_filter(function(r)
    return r == "HEAD^{commit}"
  end, w.revs), 1, "pinned: HEAD is read once, when the land queues")
  ok(vim.tbl_contains(w.revs, SHA .. "^{commit}"), "pinned: the rounds ask for the queued SHA")
  -- the wait is told apart from the work (the metrics line leaves it out of the duration)
  eq(w.args.queue_wait_s, 120, "metrics: the wait is measured (2 looks of a minute)")
  w = go({})
  eq(w.args.queue_wait_s, 0, "metrics: no wait, none counted")

  -- the other worktree of the same repository meets the holder, another repository does not
  w = go({
    root = "/w/b",
    holder = "alive",
    on_sleep = function(n, lock)
      if n == 1 then
        os.remove(lock)
      end
    end,
  })
  eq(w.sleeps, 1, "worktrees: a worktree of the same repository waits for the holder")
  w = go({ root = "/w/c" })
  eq(w.sleeps, 0, "repositories: another repository goes beside it")
  -- (a lock of /w/a does not stop /w/c)
  write_lock(lock_path("/w/a"), { pid = parent, token = "o", started = os.time(), what = "x" })
  w = go({ root = "/w/c" })
  eq(w.sleeps, 0, "repositories: a holder of /w/a does not hold /w/c")
  os.remove(lock_path("/w/a"))

  -- a holder whose process is gone frees the lane at once
  w = go({ holder = "dead" })
  eq(w.sleeps, 0, "dead holder: no wait")

  -- a holder that only waits for GitHub (no child, no CPU) is not taken over for idleness (the queue's 10 min)
  w = go({ holder = "alive", wait_min = 20 })
  eq(w.code, 3, "no idle takeover: it gave up at its limit (exit 3)")
  ok(w.sleeps >= 15, "no idle takeover: it waited the 20 min out (looks: " .. w.sleeps .. ")")
  ok(exists(w.lock), "no idle takeover: the holder's lock is still there")
  has(w.said_all, "nothing pushed", "limit: says nothing was pushed")
  has(w.said_all, "--queue-wait", "limit: ... and the way out")
  has(w.said_all, "--no-queue", "limit: ... and the other")
  ok(not vim.tbl_contains(w.calls, "push"), "limit: nothing pushed")
  os.remove(w.lock)

  -- its commit is on main already (another land took it): the wait ends, exit 0, nothing pushed
  w = go({ holder = "alive", landed = true })
  eq(w.code, 0, "landed meanwhile: exit 0")
  eq(w.sleeps, 0, "landed meanwhile: it does not wait")
  has(w.said_all, "is on origin/main already", "landed meanwhile: says so")
  os.remove(w.lock)

  -- a green commit waits briefly, then lands beside the holder (a push of main costs the holder a round)
  w = go({ holder = "alive", green = true })
  ok(w.sleeps >= 1 and w.sleeps <= 3, "green: a short wait (looks: " .. w.sleeps .. ")")
  has(w.said_all, "green already", "green: says it lands beside the holder")
  ok(exists(w.lock), "green: the holder's lock is untouched")
  eq(w.code, 3, "green: it went on (here: its fetch failed)")
  os.remove(w.lock)

  -- the slot goes back when the land throws
  w = go({ boom = true })
  ok(not w.ok, "error: the land threw")
  ok(not exists(w.lock), "error: ... and the slot is back")

  -- --no-queue: no wait, no lane
  w = go({ holder = "alive", argv = { "--no-queue" } })
  eq(w.sleeps, 0, "no-queue: lands at once")
  ok(exists(w.lock), "no-queue: the holder's lock is left alone")
  os.remove(w.lock)
  -- a library call without the entry's queue lands as before
  do
    local args = assert(land.parse({}))
    args.root = "/w/a"
    land.deps.git = function(_, a)
      return a[1] == "fetch" and 1 or 0, SHA .. "\n", ""
    end
    eq(land.run(args, function() end, tmp), 3, "library: no queue, no wait")
  end

  -- the options
  local a = assert(land.parse({ "--queue-wait=5", "--no-queue" }))
  eq({ a.queue_wait, a.no_queue }, { 5, true }, "parse: --queue-wait and --no-queue")
  local bad, why = land.parse({ "--queue-wait=0" })
  ok(bad == nil and why:find("queue-wait", 1, true) ~= nil, "parse: --queue-wait=0 is refused")
  eq({ land.metric_times(500, 120) }, { 380, 120 }, "metrics: the wait is not part of the duration")
  eq({ land.metric_times(500, nil) }, { 500 }, "metrics: no wait, no wait figure")
  eq({ land.metric_times(50, 60) }, { 0, 50 }, "metrics: a wait is never longer than the whole")
  -- the limit stays under the age at which the queue drops a ticket (it would lose its place without a word)
  ok(
    lq.WAIT_MAX_MIN * 60 < queue.MAX_WAIT_MS / 1000 + 3600,
    "limit: --queue-wait stays below the lifetime of a ticket"
  )
  ok(land.parse({ "--queue-wait=" .. lq.WAIT_MAX_MIN }) ~= nil, "parse: the limit itself is fine")
  bad, why = land.parse({ "--queue-wait=" .. (lq.WAIT_MAX_MIN + 1) })
  ok(bad == nil and why:find("queue-wait", 1, true) ~= nil, "parse: above the limit is refused")
  has(land.USAGE, "--no-queue", "help: names --no-queue")
  has(land.USAGE, "--queue-wait", "help: names --queue-wait")

  for k, v in pairs(saved_deps) do
    land.deps[k] = v
  end
  proc_start.started, proc_start.cpu, proc_start.children = saved_ps[1], saved_ps[2], saved_ps[3]
  package.loaded["testing.queue"], package.loaded["testing.ci.land_queue"] =
    saved_mods.queue, saved_mods.lq
  vim.fn.delete(tmp, "rf")
end
