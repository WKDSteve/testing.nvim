-- TESTS/testing/metrics_spec.lua -- one line per heavy run (testing.metrics) and `testing stats` over them: where the
-- file lives (never below a throwaway stdpath), the switches that stop writing (off, a child of a heavy run, CI), the
-- line itself, the move aside at the size limit, broken lines, the sums of `testing stats`, and that a suite run and a
-- `testing ci` with its suite write one line each (never a second line for the suite inside the pipeline).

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
  local metrics = require("testing.metrics")
  local stats = require("testing.stats")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-metrics"
  vim.fn.mkdir(tmp, "p")

  -- where, and when not
  local function env(map)
    return function(name)
      return map[name]
    end
  end
  eq(
    metrics.from_env(env({ LOCALAPPDATA = "C:/U/AppData/Local" })).path,
    "C:/U/AppData/Local/testing/metrics.jsonl",
    "where: LOCALAPPDATA on Windows"
  )
  eq(
    metrics.from_env(env({ XDG_DATA_HOME = "/x" })).path,
    "/x/testing/metrics.jsonl",
    "where: XDG_DATA_HOME"
  )
  eq(
    metrics.from_env(env({ HOME = "/h" })).path,
    "/h/.local/share/testing/metrics.jsonl",
    "where: ~/.local/share"
  )
  eq(
    metrics.from_env(env({ TESTING_METRICS_FILE = "/f.jsonl", HOME = "/h" })).path,
    "/f.jsonl",
    "where: TESTING_METRICS_FILE"
  )
  eq(metrics.from_env(env({ HOME = "/h", TESTING_METRICS = "off" })), nil, "off by hand")
  eq(metrics.from_env(env({ HOME = "/h", CI = "true" })), nil, "off in CI")
  eq(
    metrics.from_env(env({ HOME = "/h", TESTING_HEAVY_RUN = "tok" })),
    nil,
    "off in a child of a heavy run (its line is the parent's)"
  )
  eq(metrics.from_env(env({})), nil, "nowhere to write: off")

  -- a line, and nothing without the entry's metrics
  local m = { path = tmp .. "/m.jsonl", host = "h1" }
  ok(not metrics.record(nil, { kind = "suite" }), "record: no metrics, no line")
  ok(
    metrics.record(m, {
      kind = "ci-commit",
      repo = "r",
      sha = "abc",
      duration_s = 70.1,
      wait_s = 3,
      verdict = "clean",
      steps = { suite = 61.6 },
    }),
    "record: written"
  )
  local entries, broken = metrics.read(m.path)
  eq(#entries, 1, "read: one line")
  eq(broken, 0, "read: nothing broken")
  local e = entries[1]
  eq(
    { e.v, e.kind, e.repo, e.host, e.duration_ms, e.wait_ms, e.steps.suite, e.duration_s },
    { 1, "ci-commit", "r", "h1", 70100, 3000, 61600, nil },
    "the line: whole milliseconds"
  )
  local rf = assert(io.open(m.path, "rb"))
  local raw = rf:read("*a")
  rf:close()
  has(raw, '"duration_ms":70100', "the line: no 70.09999999999999 in the file")
  eq(
    metrics.seconds_of({ duration_s = 12.5 }, "duration"),
    12.5,
    "an older line with duration_s is still read"
  )
  eq(metrics.seconds_of({ duration_ms = 1500 }, "duration"), 1.5, "a line with duration_ms")
  ok(type(e.ts) == "string" and e.ts:match("^%d%d%d%d%-%d%d%-%d%dT") ~= nil, "the line: a UTC time")
  ok(e.os == "windows" or e.os == "linux" or e.os == "macos", "the line: the system")

  -- broken lines are skipped and counted
  local f = assert(io.open(m.path, "ab"))
  f:write("not json\n", '{"v":99,"kind":"x"}\n')
  f:close()
  entries, broken = metrics.read(m.path)
  eq({ #entries, broken }, { 1, 2 }, "read: a broken line and another version are skipped")

  -- the move aside at the limit
  local saved_max = metrics.MAX_BYTES
  metrics.MAX_BYTES = 10
  metrics.record(m, { kind = "land", repo = "r", duration_s = 1, verdict = "landed" })
  metrics.MAX_BYTES = saved_max
  ok(vim.uv.fs_stat(tmp .. "/m.1.jsonl") ~= nil, "limit: the old file moved aside")
  entries = metrics.read(m.path)
  eq(#entries, 2, "limit: both parts are read")

  -- the sums
  local doc = stats.aggregate({
    {
      ts = "2026-11-08T10:00:00Z",
      kind = "ci-commit",
      repo = "a",
      duration_s = 600,
      verdict = "clean",
    },
    {
      ts = "2026-11-09T10:00:00Z",
      kind = "ci-commit",
      repo = "a",
      duration_s = 720,
      wait_s = 120,
      verdict = "regression",
    },
    {
      ts = "2026-11-09T11:00:00Z",
      kind = "suite",
      repo = "b",
      duration_s = 60,
      verdict = "green",
      files = { selected = 10, cached = 4, ran = 6 },
    },
    {
      ts = "2026-11-09T12:00:00Z",
      kind = "land",
      repo = "a",
      duration_s = 300,
      verdict = "landed",
    },
  })
  eq(doc.runs, 4, "stats: runs")
  eq(doc.minutes, 28, "stats: machine minutes (1680 s)")
  eq(doc.kinds["ci-commit"].runs, 2, "stats: per kind")
  eq(doc.kinds["ci-commit"].median_s, 660, "stats: the median of a kind")
  eq(doc.kinds["ci-commit"].wait_minutes, 2, "stats: the wait")
  -- a check in WSL takes no turn in the queue: its wait for the mirror lock is a field of its own
  local ldoc = stats.aggregate({
    {
      ts = "2026-11-22T10:00:00Z",
      kind = "ci-commit-quick",
      repo = "a",
      os = "wsl",
      duration_ms = 400000,
      lock_wait_ms = 360000,
      verdict = "clean",
    },
    {
      ts = "2026-11-22T11:00:00Z",
      kind = "ci-commit-quick",
      repo = "a",
      os = "wsl",
      duration_ms = 40000,
    },
  })
  local lk = ldoc.kinds["ci-commit-quick"]
  eq(
    { lk.wait_minutes, lk.lock_wait_minutes, lk.lock_waited },
    { 0, 6, 1 },
    "stats: the lock wait apart"
  )
  H.has(
    table.concat(stats.lines(ldoc), "\n"),
    "ci-commit-quick: 6.0 min waited for the WSL mirror lock in 1 run(s)",
    "stats: the text names it"
  )
  ok(
    not table.concat(stats.lines(doc), "\n"):find("mirror lock", 1, true),
    "stats: and says nothing without it"
  )
  local lm = { path = vim.fn.tempname() .. "-lock.jsonl", host = "h" }
  metrics.record(lm, { kind = "ci-commit-quick", repo = "a", duration_s = 4, lock_wait_s = 1.5 })
  local lrec = metrics.read(lm.path)[1] or {}
  eq({ lrec.lock_wait_ms, lrec.lock_wait_s }, { 1500, nil }, "record: the lock wait in whole ms")
  os.remove(lm.path)
  eq(doc.kinds["ci-commit"].verdicts, { clean = 1, regression = 1 }, "stats: the verdicts")
  eq(doc.cache.hit_rate, 40, "stats: the cache share of the suites")
  eq(doc.days["2026-11-09"], { runs = 3, minutes = 18 }, "stats: per day")
  eq(doc.repos.a.runs, 3, "stats: per repository")
  eq(
    stats.aggregate({ { ts = "2026-11-08T10:00:00Z", kind = "x" } }, { since = "2026-11-09" }).runs,
    0,
    "stats: --since"
  )
  eq(
    stats.aggregate({ { ts = "2026-11-09T10:00:00Z", kind = "x", repo = "a" } }, { repo = "b" }).runs,
    0,
    "stats: --repo"
  )

  -- the command
  local out, err = {}, {}
  local function sv()
    out, err = {}, {}
    return {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      now = function()
        return os.time({ year = 2026, month = 11, day = 10, hour = 12 })
      end,
    }
  end
  eq(stats.main({ "--file=" .. m.path }, sv()), 0, "stats main: exit 0")
  has(table.concat(out, "\n"), "ci-commit", "stats main: the table names the kinds")
  has(table.concat(err, "\n"), "could not be read", "stats main: says that lines were broken")
  eq(stats.main({ "--file=" .. m.path, "--json" }, sv()), 0, "stats main --json")
  local jdoc = vim.json.decode(out[1])
  eq(jdoc.schema, "testing-stats/1", "stats main --json: the document")
  eq(stats.main({ "--since=x" }, sv()), 2, "stats main: a bad --since")
  eq(stats.main({ "--since=2026-02-30" }, sv()), 2, "stats main: --since checks the calendar")
  eq(stats.main({ "--file=" .. m.path, "--json", "--since=7d" }, sv()), 0, "stats main --since=7d")
  eq(
    vim.json.decode(out[1]).since,
    "2026-11-03",
    "stats main: --since=7d is the UTC day 7 days back"
  )
  eq(stats.main({ "--frob" }, sv()), 2, "stats main: an unknown argument")

  -- the wiring: a suite run writes one line; `testing ci` with its suite one `ci` line, no second `suite` line
  local proj = tmp .. "/proj"
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local fh = assert(io.open(path, "wb"))
    fh:write(text)
    fh:close()
  end
  put(proj .. "/TESTS/a_spec.lua", "return function(H)\n  H.ok(true, 'a')\nend\n")
  put(proj .. "/lua/proj/init.lua", "return {}\n")
  put(
    proj .. "/.testing.lua",
    "return { plugin = 'proj', minit = false, guards = { fs = 'off' } }\n"
  )
  local wired = { path = tmp .. "/wired.jsonl", host = "h" }
  local cli = require("testing.cli")
  local function main(argv)
    return cli.main(argv, {
      out = function() end,
      err = function() end,
      state_dir = tmp .. "/state",
      cache_dir = tmp .. "/cache",
      color = false,
      metrics = wired,
      affected = { getenv = function() end, provider = false },
    })
  end
  main({ proj, "--no-cache" })
  entries = metrics.read(wired.path)
  eq(#entries, 1, "wiring: a suite run writes one line")
  eq(entries[1] and entries[1].kind, "suite", "wiring: ... of kind suite")
  eq(
    entries[1] and entries[1].files and entries[1].files.ran,
    1,
    "wiring: ... with the spec files that ran"
  )
  main({ "ci", "--root=" .. proj, "--step=suite", "--no-agent" })
  entries = metrics.read(wired.path)
  eq(#entries, 2, "wiring: testing ci writes one more line, not two")
  eq(entries[2] and entries[2].kind, "ci", "wiring: ... of kind ci")
  ok(
    entries[2] and type(entries[2].steps) == "table" and entries[2].steps.suite ~= nil,
    "wiring: ... with its steps"
  )
  main({ "stats", "--file=" .. wired.path })
  main({ proj, "--no-cache", "--file", "TESTS/a_spec.lua" })
  entries = metrics.read(wired.path)
  eq(entries[3] and entries[3].kind, "suite-partial", "wiring: a selected suite is suite-partial")

  -- pushes: the "update by push" entries of a checkout's reflog of origin/main, nothing else (a fetch, a reset)
  local reflog = table.concat({
    "origin/main@{1794265010} update by push",
    "origin/main@{1794218239} fetch: fast-forward",
    "origin/main@{1794075456} update by push",
    "origin/main@{1700000000} update by push",
    "",
  }, "\n")
  local asked
  local function fake_git(argv, dir)
    asked = { argv = argv, dir = dir }
    return 0, reflog
  end
  eq(
    stats.pushes("/r", fake_git),
    { 1794265010, 1794075456, 1700000000 },
    "pushes: only the pushes, as epoch seconds"
  )
  ok(vim.tbl_contains(asked.argv, "refs/remotes/origin/main"), "pushes: the reflog of origin/main")
  eq(
    stats.pushes("/r", function()
      return 128, ""
    end),
    {},
    "pushes: no reflog, no pushes"
  )
  -- per repository below a root; only a directory with .git counts, --since cuts the old ones
  local root = tmp .. "/repos"
  vim.fn.mkdir(root .. "/a.nvim/.git", "p")
  local pdoc = stats.aggregate({
    { ts = "2026-11-10T01:00:00Z", kind = "ci-commit", repo = "a.nvim", duration_ms = 1000 },
    { ts = "2026-11-10T02:00:00Z", kind = "land", repo = "a.nvim", duration_ms = 1000 },
    { ts = "2026-11-10T03:00:00Z", kind = "land", repo = "a.nvim", duration_ms = 1000 },
    { ts = "2026-11-10T03:00:00Z", kind = "ci", repo = "gone.nvim", duration_ms = 1000 },
  })
  stats.add_pushes(pdoc, root, "2026-11-01", fake_git)
  eq(pdoc.repos["a.nvim"].pushes, 2, "pushes: --since leaves the push of 2023 out")
  eq(pdoc.repos["a.nvim"].runs_per_push, 1.5, "pushes: runs per push of a repository")
  eq(pdoc.repos["gone.nvim"].pushes, nil, "pushes: a repository without a checkout has none")
  eq(pdoc.pushes, 2, "pushes: in all")
  eq(pdoc.runs_per_push, 1.5, "pushes: runs per push counts only repositories with a checkout")
  local ptext = table.concat(stats.lines(pdoc), "\n")
  ok(ptext:find("pushes: 2, runs per push: 1.5", 1, true) ~= nil, "pushes: the table says it")
  ok(
    not table.concat(stats.lines(stats.aggregate(pdoc and {} or {})), "\n"):find("pushes", 1, true),
    "pushes: without --repos-root nothing about pushes"
  )

  -- --pushes: was the state of each push run fully before? A full ci commit of the commit, or of a commit with the same
  -- tree (rebased), a full green testing ci, a landed land (its line follows its own push, within LAND_AFTER_S); not
  -- a quick run, not a full run after the push, not a red one. A reflog line without its commit is not checked.
  local croot = tmp .. "/repos-check"
  vim.fn.mkdir(croot .. "/b.nvim/.git", "p")
  -- a repository without a run at all is still checked when it has a ci section (it is the one that skipped it)
  vim.fn.mkdir(croot .. "/c.nvim/.git", "p")
  local cf = assert(io.open(croot .. "/c.nvim/.testing.lua", "wb"))
  cf:write("return { ci = { profiles = {} } }\n")
  cf:close()
  local T0 = 1794304800 -- 2026-11-10T10:00:00Z
  local function iso(s)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", s)
  end
  local sha = function(c)
    return c:rep(40)
  end
  local reflogs = {
    ["b.nvim"] = table.concat({
      ("origin/main@{%d} %s update by push"):format(T0 + 6 * 3600, sha("f")),
      ("origin/main@{%d} %s update by push"):format(T0 + 4 * 3600, sha("e")),
      ("origin/main@{%d} %s update by push"):format(T0 + 3 * 3600, sha("d")),
      ("origin/main@{%d} %s update by push"):format(T0 + 2 * 3600, sha("c")),
      ("origin/main@{%d} %s fetch: fast-forward"):format(T0 + 3600 + 60, sha("9")),
      ("origin/main@{%d} %s update by push"):format(T0 + 3600, sha("b")),
      ("origin/main@{%d} %s update by push"):format(T0, sha("a")),
      ("origin/main@{%d} update by push"):format(T0 + 60),
      ("origin/main@{%d} %s update by push"):format(T0 - 40 * 86400, sha("8")),
      "",
    }, "\n"),
    ["c.nvim"] = ("origin/main@{%d} %s update by push\n"):format(T0 + 30, sha("7")),
  }
  -- b and 0 (b before its rebase) share a tree; the rest each their own
  local tree_of = { [sha("b")] = sha("1"), [sha("0")] = sha("1") }
  local asked_trees = {}
  local function check_git(argv, dir, stdin)
    local name = vim.fs.basename(dir)
    if argv[1] == "reflog" then
      return 0, reflogs[name] or ""
    end
    if argv[1] == "cat-file" then
      local lines = {}
      for line in (stdin or ""):gmatch("[^\n]+") do
        asked_trees[#asked_trees + 1] = line
        local c = line:match("^(%x+)")
        local tr = tree_of[c] or (c and c:gsub("%x", "2", 1):sub(1, 40))
        lines[#lines + 1] = tr .. " tree 1"
      end
      return 0, table.concat(lines, "\n") .. "\n"
    end
    return 1, ""
  end
  local runs = {
    -- a: a full ci commit of it before
    { ts = iso(T0 - 600), kind = "ci-commit", repo = "b.nvim", sha = sha("a"), verdict = "clean" },
    -- b: a full ci commit of 0, which the rebase made b (same tree)
    {
      ts = iso(T0 + 1800),
      kind = "ci-commit",
      repo = "b.nvim",
      sha = sha("0"),
      verdict = "known-red",
    },
    -- c: only its land, whose line follows the push
    {
      ts = iso(T0 + 2 * 3600 + 600),
      kind = "land",
      repo = "b.nvim",
      sha = sha("c"),
      verdict = "landed",
    },
    -- d: a quick run before, a full one after, a red one before: none counts
    {
      ts = iso(T0 + 3 * 3600 - 60),
      kind = "ci-commit-quick",
      repo = "b.nvim",
      sha = sha("d"),
      verdict = "clean",
    },
    {
      ts = iso(T0 + 3 * 3600 - 30),
      kind = "ci-commit",
      repo = "b.nvim",
      sha = sha("d"),
      verdict = "regression",
    },
    {
      ts = iso(T0 + 3 * 3600 + 60),
      kind = "ci-commit",
      repo = "b.nvim",
      sha = sha("d"),
      verdict = "clean",
    },
    -- e: a land, but long after the push (it is not the land of that push)
    {
      ts = iso(T0 + 4 * 3600 + 2 * 3600),
      kind = "land",
      repo = "b.nvim",
      sha = sha("e"),
      verdict = "landed",
    },
    -- f: a full green testing ci of it before; and a red full one, which would not count
    {
      ts = iso(T0 + 5 * 3600),
      kind = "ci",
      repo = "b.nvim",
      sha = sha("f"),
      profile = "full",
      verdict = "green",
    },
    {
      ts = iso(T0 + 5 * 3600),
      kind = "ci",
      repo = "b.nvim",
      sha = sha("6"),
      profile = "full",
      verdict = "red",
    },
  }
  local cdoc = stats.aggregate(runs, { since = "2026-11-01" })
  stats.check_pushes(cdoc, runs, croot, { since = "2026-11-01" }, check_git)
  local pc = cdoc.push_check
  eq(
    pc and pc.checked,
    7,
    "--pushes: 6 pushes of b and 1 of c (not the old one, not the line without a commit)"
  )
  eq(pc and pc.without_full, 3, "--pushes: d, e and c's push lack a full run")
  eq(
    vim.tbl_map(function(p)
      return p.repo .. " " .. p.sha:sub(1, 1) .. " " .. p.ts
    end, pc and pc.list or {}),
    {
      "b.nvim e " .. iso(T0 + 4 * 3600),
      "b.nvim d " .. iso(T0 + 3 * 3600),
      "c.nvim 7 " .. iso(T0 + 30),
    },
    "--pushes: the pushes without a full run, newest first"
  )
  ok(
    vim.tbl_contains(asked_trees, sha("0") .. "^{tree}"),
    "--pushes: the tree of the run's commit is asked"
  )
  local only_c = stats.aggregate(runs, {})
  stats.check_pushes(only_c, runs, croot, { repo = "c.nvim" }, check_git)
  eq(only_c.push_check.checked, 1, "--pushes: --repo checks that repository only")
  local ctext = table.concat(stats.lines(cdoc), "\n")
  has(
    ctext,
    "pushes checked: 7, without a full run of their state before: 3",
    "--pushes: the table says it"
  )
  has(
    ctext,
    "b.nvim                   eeeeeeeeeeee",
    "--pushes: a row per push without, the commit short"
  )
  eq(
    stats.main({ "--pushes", "--file=" .. tmp .. "/none.jsonl" }, sv()),
    2,
    "--pushes without --repos-root: 2"
  )
  has(
    table.concat(err, "\n"),
    "--pushes needs --repos-root",
    "--pushes without --repos-root: says why"
  )

  vim.fn.delete(tmp, "rf")
end
