-- TESTS/testing/machines_spec.lua -- `testing machines`: the list of the user, the checks of its entries (nothing that
-- could be read as an ssh option), the probe side by side with a stand-in for ssh, and the document testing-machines/1.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok = H.ok
  local eq = H.eq
  local machines = require("testing.machines")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-machines"
  vim.fn.mkdir(tmp, "p")
  local function write(name, text)
    local path = tmp .. "/" .. name
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
    return path
  end

  -- entries: a good one keeps what it says, defaults fill the rest
  local m = assert(machines.validate({
    id = "box1",
    host = "192.0.2.10",
    user = "tester",
    capabilities = { "linux", "rust" },
    wake = { mac = "02:00:00:00:00:01", broadcast = { "192.0.2.255" } },
  }))
  ok(m and m.kind == "ssh" and m.slots == 1 and m.repos == "repos", "entry: defaults")
  ok(m.wake and m.wake.wait_s == 45 and #m.wake.macs == 1, "entry: wake")

  -- the host never becomes an option
  for _, host in ipairs({
    "-oProxyCommand=touch /tmp/x",
    "-o",
    "a b",
    "host;rm",
    "$(id)",
    "a`b`",
    "",
    "--",
  }) do
    local bad, why = machines.validate({ id = "x1", host = host })
    ok(bad == nil and why ~= nil, "host refused: " .. host)
  end
  ok(machines.validate({ id = "x1", host = "::1" }) ~= nil, "host: an IPv6 address passes")
  ok(
    machines.validate({ id = "x1", host = "box.tail1234.ts.net" }) ~= nil,
    "host: a MagicDNS name passes"
  )
  ok(machines.validate({ id = "x1", host = "h", user = "-oProxyCommand=x" }) == nil, "user refused")
  ok(machines.validate({ id = "x1", host = "h", user = "a b" }) == nil, "user with a blank refused")
  ok(machines.validate({ id = "x1", host = "h", port = 0 }) == nil, "port 0 refused")
  ok(machines.validate({ id = "x1", host = "h", port = "22" }) == nil, "port as text refused")
  ok(machines.validate({ id = "x1", host = "h", repos = "../x" }) == nil, "repos with .. refused")
  ok(machines.validate({ id = "x1", host = "h", repos = "/etc" }) == nil, "repos absolute refused")
  ok(machines.validate({ id = "x1", host = "h", repos = "a;b" }) == nil, "repos with ; refused")
  ok(machines.validate({ id = "pool", host = "h" }) == nil, "id: a name of --on is refused")
  ok(machines.validate({ id = "Box", host = "h" }) == nil, "id: upper case refused")
  ok(machines.validate({ id = "x1", host = "h", wake = { mac = "zz" } }) == nil, "mac refused")
  ok(machines.validate({ id = "x1", host = "h", slots = 0 }) == nil, "slots 0 refused")
  -- the lock of the example in docs/CI.md is the default, written out
  local plain = assert(machines.validate({ id = "x1", host = "h" }))
  local said = machines.validate({ id = "x1", host = "h", lock = plain.lock })
  eq(said and said.lock, plain.lock, "lock: the default may be written out")
  for _, lock in ipairs({
    ".",
    "..",
    "./x",
    "../x",
    ".cache/../x",
    "/x",
    "-x",
    ".-x",
    "a;b",
    "a b",
    5,
  }) do
    ok(machines.validate({ id = "x1", host = "h", lock = lock }) == nil, "lock refused: " .. lock)
  end
  -- the places would share one mirror: two runs at once destroy each other, so more than one is refused for now
  local why_slots = select(2, machines.validate({ id = "x1", host = "h", slots = 2 }))
  ok(
    machines.validate({ id = "x1", host = "h", slots = 2 }) == nil
      and tostring(why_slots):find("share one mirror", 1, true),
    "slots 2 refused: " .. tostring(why_slots)
  )

  ok(require("testing.machine").allowed({ "machines" }, function()
    return "workstation"
  end) == false, "the workstation does not ask machines")

  -- the arguments of ssh: host after `--`, each value its own argument
  local args = machines.ssh_args(m, { "sh", "-s" })
  local dashdash
  for i, a in ipairs(args) do
    if a == "--" then
      dashdash = i
    end
  end
  ok(
    dashdash and args[dashdash + 1] == "192.0.2.10" and args[dashdash + 2] == "sh",
    "ssh args: -- then host"
  )
  ok(vim.tbl_contains(args, "BatchMode=yes"), "ssh args: batch mode")
  ok(
    vim.tbl_contains(args, "tester") and vim.tbl_contains(args, "-l"),
    "ssh args: user as its own argument"
  )

  -- the file: no globals, a bad entry does not take the others
  local path = write(
    "list.lua",
    [[return {
      { id = "box1", host = "192.0.2.10", user = "tester", capabilities = { "linux" },
        wake = { mac = "02:00:00:00:00:01" } },
      { id = "bad", host = "-oProxyCommand=x" },
      { id = "box1", host = "192.0.2.11" },
      { id = "cold", host = "192.0.2.12" },
    }]]
  )
  local list, problems = machines.load(path)
  ok(#list == 2 and list[1].id == "box1" and list[2].id == "cold", "load: the good entries")
  ok(#problems == 2, "load: a problem each for the bad and the doubled entry: " .. #problems)
  local _, p2 = machines.load(write("evil.lua", "return { os.execute('echo hi') }"))
  ok(#p2 == 1, "load: the file has no globals")
  local none, p3 = machines.load(tmp .. "/missing.lua")
  ok(#none == 0 and #p3 == 0, "load: no file is an empty list")
  ok(machines.list_path(function(n)
    return n == "TESTING_MACHINES_FILE" and "C:/x/m.lua" or nil
  end) == "C:/x/m.lua", "list path: the env wins")

  -- the probe: machines are asked side by side; a slow one does not hold the others
  local started = {}
  local real_spawn = machines.spawn
  rawset(machines, "spawn", function(argv, opts, on_exit)
    local host
    for i, a in ipairs(argv) do
      if a == "--" then
        host = argv[i + 1]
      end
    end
    started[#started + 1] = { host = host, stdin = opts.stdin }
    if host == "192.0.2.10" then
      on_exit({
        code = 0,
        signal = 0,
        stdout = "load 1.00 4 4096000\n" .. vim.json.encode({
          what = "ci commit",
          repo = "x.nvim",
          sha = "0123456789abcdef",
          since = "2026-12-23T18:58:00Z",
        }) .. "\n",
      })
    else
      on_exit({ code = 255, signal = 0, stdout = "" })
    end
    return {}
  end)
  local answers = machines.ask(list, { timeout_s = 2 })
  ok(#started == 2, "ask: every ssh machine is asked")
  ok(started[1].stdin == machines.probe_script(list[1]), "ask: the script is fixed text")
  -- the probe looks at the lock itself, read-only: a run that writes no `current.json` still makes the machine busy
  ok(
    started[1].stdin:find('! flock -n "$f" true', 1, true)
      and started[1].stdin:find('[ -e "$f" ]', 1, true),
    "probe: asks the lock without creating it"
  )
  ok(not started[1].stdin:find("192.0.2", 1, true), "probe: no address in the script")
  ok(answers.box1.code == 0 and answers.cold.code == 255, "ask: the answers")
  rawset(machines, "spawn", real_spawn)

  -- a `current.json` that a run which died hard left behind is not told: only while the lock is held
  do
    local text = machines.probe_script(list[1])
    local held_at = text:find("! flock -n", 1, true)
    local cat_at = text:find("current.json", 1, true)
    ok(held_at and cat_at and held_at < cat_at, "probe: current.json is read behind the lock check")
    if vim.fn.executable("flock") == 1 and vim.fn.executable("sh") == 1 then
      local home = tmp .. "/home"
      local lock = home .. "/" .. list[1].lock
      vim.fn.mkdir(home .. "/.cache/testing-remote", "p")
      vim.fn.mkdir(vim.fs.dirname(lock), "p")
      vim.fn.writefile(
        { '{"what":"ci commit","repo":"x.nvim"}' },
        home .. "/.cache/testing-remote/current.json"
      )
      vim.fn.writefile({}, lock)
      local function probe(argv)
        local res = vim
          .system(argv, { text = true, stdin = text, env = { HOME = home }, timeout = 20000 })
          :wait()
        return select(2, machines.parse_answer(res.stdout))
      end
      ok(probe({ "sh", "-s" }) == nil, "probe: a file left behind, no lock held: free")
      local busy = probe({ "flock", lock, "sh", "-s" })
      ok(busy and busy.what == "ci commit", "probe: the lock is held: the run is told")
    end
  end

  -- a held lock without a `current.json` is a run of someone else: busy
  local _, held = machines.parse_answer("load 0.50 4 4096000\nlock busy\n")
  ok(held and held.what == "busy", "parse: a held lock is busy")
  local _, own = machines.parse_answer(
    "load 0.50 4 4096000\n"
      .. vim.json.encode({ what = "ci commit", repo = "x.nvim" })
      .. "\nlock busy\n"
  )
  ok(own and own.what == "ci commit", "parse: the run that says what it is wins over the lock")
  local _, idle = machines.parse_answer("load 0.50 4 4096000\n")
  ok(idle == nil, "parse: no lock held, no run")

  -- a Claude chat: a process named `claude` at a terminal; a fact and a start, nothing else
  do
    local _, chat = machines.parse_answer("load 0.50 4 4096000\nchat 1700000000\n")
    eq(chat, { what = "chat", since = "2023-11-14T22:13:20Z" }, "chat: the fact and its start")
    local _, run = machines.parse_answer(
      "load 0.50 4 4096000\nlock busy\n"
        .. vim.json.encode({ what = "ci commit", repo = "x.nvim" })
        .. "\nchat 1700000000\n"
    )
    ok(run and run.what == "ci commit" and run.repo == "x.nvim", "chat: a run comes first")
    local _, other = machines.parse_answer("load 0.50 4 4096000\nlock busy\nchat 1700000000\n")
    ok(other and other.what == "busy", "chat: a held lock comes first")
    local _, odd = machines.parse_answer("load 0.50 4 4096000\nchat 17 my secret title\n")
    ok(odd == nil, "chat: a line with more than the start is not taken")

    local box = assert(
      machines.validate({ id = "c1", host = "h1", capabilities = { "linux" }, allow = "all" })
    )
    local up = { c1 = { code = 0, stdout = "load 0.50 4 4096000\nchat 1700000000\n" } }
    local taken, state = machines.pick({ box }, up, { names = {} })
    ok(taken == box and state == "free", "chat: the pool still takes the machine")
    local d = machines.document({ box }, { answers = up, entries = {}, now = 1700000100 })
    eq(d.machines[1].current.what, "chat", "chat: in the document")
    ok(
      table.concat(machines.render(d), "\n"):find("chat open since 2023-11-14T22:13:20Z", 1, true),
      "chat: in the table"
    )
    local gone = { c1 = { code = 255, stdout = "chat 1700000000\n", stderr = "" } }
    d = machines.document({ box }, { answers = gone, entries = {}, now = 1700000100 })
    ok(d.machines[1].current == nil, "chat: a machine that does not answer shows none")

    for _, word in ipairs({ "cmdline", "environ", "cwd", "/exe", "/fd", ".claude", "ps " }) do
      ok(not machines.probe_script(box):find(word, 1, true), "chat: the probe never reads " .. word)
    end

    -- the real script over a made up process list
    if vim.fn.executable("sh") == 1 then
      local n = 0
      ---@param procs table<integer, { name: string, ppid?: integer, tty?: integer, start?: integer }>
      ---@return string stdout, table|nil current
      local function look(procs)
        n = n + 1
        local proc = vim.fs.normalize(tmp) .. "/proc" .. n
        vim.fn.mkdir(proc, "p")
        vim.fn.writefile({ "cpu  1 2 3 4", "btime 1700000000", "processes 9" }, proc .. "/stat")
        for pid, p in pairs(procs) do
          local dir = proc .. "/" .. pid
          vim.fn.mkdir(dir, "p")
          vim.fn.writefile({
            ("%d (%s) S %d 1 1 %d -1 4194304 1 0 0 0 5 5 0 0 20 0 9 0 %d 1000 10"):format(
              pid,
              p.name,
              p.ppid or 1,
              p.tty or 0,
              p.start or 1000
            ),
          }, dir .. "/stat")
          vim.fn.writefile(
            { "claude --resume secret-title /home/someone/private" },
            dir .. "/cmdline"
          )
        end
        local res = vim
          .system({ "sh", "-s" }, {
            text = true,
            -- a system without `/proc/loadavg` (macOS) must not make the shell complain either
            stdin = (machines.probe_script(nil, proc):gsub("/proc/loadavg", proc .. "/none")),
            env = { HOME = tmp .. "/nohome" },
            timeout = 20000,
          })
          :wait()
        eq(res.code, 0, "chat: the probe ends with 0")
        eq(res.stderr, "", "chat: the probe says nothing on stderr")
        return res.stdout, (select(2, machines.parse_answer(res.stdout)))
      end
      local ticks = vim
        .system({ "sh", "-c", "getconf CLK_TCK 2>/dev/null || echo 100" }, { text = true })
        :wait()
      local hz = assert(tonumber(vim.trim(ticks.stdout or "")), "the ticks of a second")
      local out, cur = look({
        [1] = { name = "init" },
        [20] = { name = "bash", tty = 34816 },
        [21] = { name = "claude", ppid = 20, tty = 34816, start = 500 * hz },
        [22] = { name = "claude", ppid = 20, tty = 34817, start = 90 * hz },
      })
      eq(
        cur,
        { what = "chat", since = "2023-11-14T22:14:50Z" },
        "chat: the oldest one at a terminal"
      )
      ok(
        not out:find("secret", 1, true) and not out:find("someone", 1, true),
        "chat: no word of the command line"
      )
      _, cur = look({
        [30] = { name = "claude-desktop", tty = 0 },
        [31] = { name = "claude", ppid = 30, tty = 0 },
        [32] = { name = "claude", ppid = 1, tty = 0 },
      })
      ok(cur == nil, "chat: the desktop app and its sessions are none")
      _, cur = look({
        [40] = { name = "claude", tty = 0 },
        [41] = { name = "claude", ppid = 40, tty = 34816 },
      })
      ok(cur == nil, "chat: a child of another claude process is none")
      _, cur = look({
        [50] = { name = "claudette", tty = 34816 },
        [51] = { name = "my (claude) x", tty = 34816 },
        [52] = { name = "vim claude", tty = 34816 },
      })
      ok(cur == nil, "chat: only the exact name")
      _, cur = look({ [1] = { name = "init" } })
      ok(cur == nil, "chat: no process, no chat")
    end
  end

  -- 255 is a login that fails as well as a sleeper: only the first is not woken
  local lp = machines.login_problem
  eq(
    lp({ code = 255, stderr = "tester@192.0.2.10: Permission denied (publickey).\n" }),
    "login refused",
    "login: permission denied is a fixed word"
  )
  eq(
    lp({ code = 255, stderr = "Host key verification failed.\n" }),
    "host key changed",
    "login: a changed host key"
  )
  eq(
    lp({ code = 255, stderr = "# Tailscale SSH requires an additional check.\n" }),
    "tailscale check due",
    "login: the Tailscale check"
  )
  -- the check does not end ssh with 255: it prints its prompt and waits until the probe is stopped
  local prompt =
    "# Tailscale SSH requires an additional check.\n# To authenticate, visit: https://login.tailscale.com/a/abc123\n"
  eq(
    lp({ code = nil, stderr = prompt }),
    "tailscale check due",
    "login: a probe cut short (no code)"
  )
  eq(lp({ code = 124, stderr = prompt }), "tailscale check due", "login: a probe cut short (124)")
  eq(
    lp({ code = 255, stderr = "ssh: connect to host 192.0.2.10 port 22: Connection timed out\n" }),
    nil,
    "login: a timeout is a sleeper"
  )
  eq(lp({ code = 1, stderr = "Permission denied" }), nil, "login: only exit 255 for the plain ones")
  eq(lp({ code = 0, stderr = prompt }), nil, "login: an answer that works")
  do
    local sleeper = assert(machines.validate({
      id = "nap",
      host = "192.0.2.20",
      capabilities = { "linux" },
      allow = "all",
      wake = { mac = "02:00:00:00:00:02" },
    }))
    rawset(machines, "spawn", function(_, opts, on_exit)
      opts.stdin = nil
      on_exit({
        code = 255,
        signal = 0,
        stdout = "",
        stderr = "nap: Permission denied (publickey).\n",
      })
      return {}
    end)
    local woken = 0
    local real_udp = machines.udp_send
    rawset(machines, "udp_send", function()
      woken = woken + 1
      return true
    end)
    local up, why = machines.reach(sleeper, { timeout_s = 1, sleep_ms = 1 })
    ok(
      up == false and tostring(why):find("does not let us in", 1, true) and woken == 0,
      "reach: a refused login is not woken (" .. tostring(why) .. ", " .. woken .. " packets)"
    )
    local asked = machines.ask({ sleeper }, { timeout_s = 1 })
    local pick = machines.pick({ sleeper }, asked, { names = {} })
    ok(pick == nil, "pick: a machine that refuses the login is no sleeper")
    local d = machines.document({ sleeper }, { answers = asked, entries = {}, now = os.time() })
    ok(d.machines[1].state == "unknown", "doc: a refused login is unknown, not asleep")
    -- what ssh printed (account, address, login link) is in no document: only the fixed word is ever kept
    rawset(machines, "spawn", function(_, _, on_exit)
      on_exit({
        code = 255,
        signal = 0,
        stdout = "",
        stderr = "tester@192.0.2.20: Permission denied (publickey).\n# visit https://login.tailscale.com/a/abc123\n",
      })
      return {}
    end)
    local raw = machines.ask({ sleeper }, { timeout_s = 1 })
    local rawdoc = vim.json.encode(
      machines.document({ sleeper }, { answers = raw, entries = {}, now = os.time() })
    )
    ok(
      not rawdoc:find("tester", 1, true)
        and not rawdoc:find("192.0.2", 1, true)
        and not rawdoc:find("tailscale.com", 1, true),
      "doc: nothing of ssh's own line"
    )
    local _, why2 = machines.reach(sleeper, { timeout_s = 1, sleep_ms = 1 })
    ok(
      not tostring(why2):find("tester", 1, true) and not tostring(why2):find("192.0.2", 1, true),
      "reach: the reason has no account or address: " .. tostring(why2)
    )
    rawset(machines, "udp_send", real_udp)
    rawset(machines, "spawn", real_spawn)
  end

  -- the document
  local now = os.time({ year = 2026, month = 12, day = 23, hour = 19, min = 0, sec = 0 }) + 0
  local ts = function(back_s)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", now - back_s)
  end
  local entries = {
    {
      v = 1,
      kind = "ci-commit",
      repo = "x.nvim",
      sha = "aaaaaaaa11",
      verdict = "clean",
      machine = "box1",
      ts = ts(86400 * 20),
      duration_ms = 100000,
    },
    {
      v = 1,
      kind = "ci-commit",
      repo = "x.nvim",
      sha = "bbbbbbbb22",
      verdict = "clean",
      machine = "box1",
      ts = ts(3600),
      duration_ms = 164000,
    },
    {
      v = 1,
      kind = "ci-commit",
      repo = "y.nvim",
      sha = "cccccccc33",
      verdict = "regression",
      machine = "box1",
      ts = ts(1800),
      duration_ms = 60000,
    },
    {
      v = 1,
      kind = "ci-commit",
      repo = "z.nvim",
      sha = "dddddddd44",
      verdict = "clean",
      os = "wsl",
      ts = ts(60),
      duration_ms = 1000,
    },
    { v = 1, kind = "suite", repo = "x.nvim", machine = "box1", ts = ts(60), duration_ms = 1000 },
  }
  local doc = machines.document(list, { answers = answers, entries = entries, now = now })
  ok(doc.schema == "testing-machines/1", "doc: schema")
  local b, c = doc.machines[1], doc.machines[2]
  ok(
    b.state == "online" and b.load.cpu_percent == 25 and b.load.mem_free_mb == 4000,
    "doc: online with its load"
  )
  ok(
    b.current and b.current.what == "ci commit" and b.current.sha == "01234567",
    "doc: the current run"
  )
  ok(b.wake == true and c.wake == false, "doc: wake")
  ok(c.state == "offline", "doc: no answer and no wake is offline")
  ok(
    #b.last == 3 and b.last[1].sha == "cccccccc" and b.last[2].duration_s == 164,
    "doc: last, newest first"
  )
  ok(
    b.stats.runs_7d == 2 and b.stats.green_7d == 1 and b.stats.busy_s_7d == 224,
    "doc: stats of seven days, a suite is no check"
  )
  ok(c.last == nil and c.stats == nil, "doc: no history, no fields")
  -- a sleeper: no answer, can be woken
  local asleep = machines.document(list, { answers = { box1 = { code = 255 } }, now = now })
  ok(asleep.machines[1].state == "asleep", "doc: no answer but weckbar is asleep")
  local unknown = machines.document(list, { probe = false, now = now })
  ok(
    unknown.machines[1].state == "unknown" and unknown.machines[1].checked == nil,
    "doc: --no-probe says unknown"
  )

  -- nothing private leaves
  local text = vim.json.encode(doc)
  for _, secret in ipairs({ "192.0.2", "tester", "02:00:00" }) do
    ok(not text:find(secret, 1, true), "doc: no " .. secret)
  end

  -- main: json and text, an empty list is an empty array
  local out, err = {}, {}
  local sv = {
    out = function(s)
      out[#out + 1] = s
    end,
    err = function(s)
      err[#err + 1] = s
    end,
    list = list,
    answers = answers,
    metrics = { path = tmp .. "/none.jsonl" },
    now = function()
      return now
    end,
    wsl_probe = function()
      return false
    end,
  }
  ok(machines.main({ "--json" }, sv) == 0, "main: exit 0")
  ok(vim.json.decode(out[1]).machines[1].id == "box1", "main: json")
  out = {}
  sv.list, sv.answers = {}, {}
  machines.main({ "--json" }, sv)
  ok(
    out[1]:find('"machines":[]', 1, true) ~= nil,
    "main: an empty list is []: " .. tostring(out[1])
  )
  ok(machines.main({ "--bogus" }, sv) == 2, "main: unknown argument is usage")
  ok(machines.main({ "--timeout=0" }, sv) == 2, "main: timeout out of range")

  -- what of the list could not be read is in the document, without its path
  local function listed(file)
    local lines = {}
    local code = machines.main({ "--json", "--no-probe" }, {
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function() end,
      getenv = function(name)
        return name == "TESTING_MACHINES_FILE" and file or nil
      end,
      metrics = { path = tmp .. "/none.jsonl" },
    })
    eq(code, 0, "unread: exit 0")
    ok(not lines[1]:find(vim.fs.basename(tmp), 1, true), "unread: no path in the document")
    return vim.json.decode(lines[1])
  end
  eq(listed(write("broken.lua", "return {")).unread, { list = true, entries = 0 }, "unread: syntax")
  eq(
    listed(write("bare.lua", 'return { id = "box1", host = "h" }')).unread,
    { list = true, entries = 0 },
    "unread: an entry without the list around it"
  )
  local mixed =
    listed(write("mixed.lua", 'return { { id = "box1", host = "h" }, { id = "box2" }, 7 }'))
  eq(mixed.unread, { list = false, entries = 2 }, "unread: the skipped entries are counted")
  eq(#mixed.machines, 1, "unread: the good entry is there")
  eq(listed(write("empty.lua", "return {}")).unread, nil, "unread: an empty list is read")

  -- a WSL that hangs: its calls share one time, its places are unknown, the others are there
  local spawn_before, waits = machines.spawn, {}
  rawset(machines, "spawn", function()
    return {
      wait = function(_, ms)
        waits[#waits + 1] = ms
        return { code = 124, stdout = "" }
      end,
    }
  end)
  local lines = {}
  local ran, problem = pcall(machines.main, { "--json" }, {
    out = function(s)
      lines[#lines + 1] = s
    end,
    err = function() end,
    list = {
      { id = "w", label = "W", kind = "wsl", capabilities = {}, slots = 1 },
      { id = "here", label = "H", kind = "local", capabilities = {}, slots = 1 },
    },
    answers = {},
    metrics = { path = tmp .. "/none.jsonl" },
    wsl_probe = function()
      return true
    end,
    wsl_lane = function(run)
      if run then
        run({ "wsl.exe", "--list", "--verbose" })
        run({ "wsl.exe", "--list", "--running", "--quiet" })
      end
      return {}, true
    end,
  })
  rawset(machines, "spawn", spawn_before)
  ok(ran, "wsl hangs: " .. tostring(problem))
  local hung = vim.json.decode(lines[1])
  ok(hung.machines[1].busy == nil, "wsl hangs: its places are unknown, never 0")
  eq(#hung.machines, 2, "wsl hangs: the others are named")
  ok(
    #waits == 2 and waits[1] <= machines.WSL_S * 1000 and waits[2] <= waits[1],
    "wsl hangs: one time for all calls: " .. vim.inspect(waits)
  )

  -- a mistyped entry is named by its place, not by its value
  for _, wake in ipairs({
    { mac = { "02:00:00:00:00:01", "02-00-00-00-00-77" } },
    { mac = "02:00:00:00:00:01", broadcast = { "192.0.2.777" } },
  }) do
    local entry, why = machines.validate({ id = "box1", host = "h", wake = wake })
    ok(
      entry == nil and why:find("entry %d is not") and not why:find("77", 1, true),
      "wake: a wrong address is not printed: " .. tostring(why)
    )
  end
end
