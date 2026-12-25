-- TESTS/testing/machines_history_spec.lua -- `testing machines --history` and `machines runs`: a run is counted where it
-- ran, its command's machine is a field of its own, one of nobody knows where counts nowhere, a machine taken off the
-- list keeps its runs; the days are those of the zone here, the pages lose and repeat nothing, no computer name or
-- address gets out; the ssh machines are asked with --refresh only.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok, eq = H.ok, H.eq
  local machines = require("testing.machines")
  local history = require("testing.machines_history")
  local days_mod = require("testing.metrics_days")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-machhist"
  local HOST, FAR_HOST = "DESK-SECRET", "attic-secret"
  local NOW = 1768046400 -- 2026-01-10T12:00:00Z

  local real = { day = history.local_day, offset = history.offset, spawn = machines.spawn }
  -- a zone ten hours ahead: 14:00 UTC and later is the next day there
  rawset(history, "offset", function()
    return 36000
  end)
  rawset(history, "local_day", function(t)
    return os.date("!%Y-%m-%d", t + 36000)
  end)

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function line(ts, over)
    return vim.tbl_extend("force", {
      v = 1,
      ts = ts,
      kind = "ci-commit",
      repo = "x.nvim",
      host = HOST,
      os = "windows",
      verdict = "clean",
      duration_ms = 60000,
    }, over or {})
  end
  local function jsonl(list)
    local out = {}
    for i, e in ipairs(list) do
      out[i] = vim.json.encode(e)
    end
    return table.concat(out, "\n") .. "\n"
  end

  local serial = 0
  ---A metrics file with these lines, `folded` ones already as days.
  local function metrics_of(lines, folded)
    serial = serial + 1
    local path = ("%s/%d/metrics.jsonl"):format(tmp, serial)
    write(path, jsonl(lines))
    if folded then
      write(days_mod.path_of(path), jsonl(days_mod.add({}, folded)))
    end
    return { path = path, host = HOST }
  end

  local box = assert(machines.validate({
    id = "box1",
    label = "Old laptop",
    host = "192.0.2.10",
    user = "tester",
  }))
  ---`testing machines <argv>`: the exit code, the text of stdout, the decoded document.
  local function call(m, argv, over)
    local out, err = {}, {}
    local code = machines.main(
      argv,
      vim.tbl_extend("force", {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
        getenv = function() end,
        now = function()
          return NOW
        end,
        list = { box },
        metrics = m,
        wsl_probe = function()
          return true
        end,
      }, over or {})
    )
    local text = table.concat(out, "\n")
    local okd, doc = pcall(vim.json.decode, text)
    return { code = code, out = text, err = table.concat(err, "\n"), doc = okd and doc or nil }
  end
  local function hist(m, days, over)
    return call(m, { "--json", "--no-probe", "--history=" .. days }, over)
  end
  local function machine(doc, id)
    for _, m in ipairs(doc.machines) do
      if m.id == id then
        return m
      end
    end
  end

  local schema = require("testing.export.schema")
  local root = require("testing.export").PLUGIN_ROOT
  local function valid(doc, name, msg)
    local rules = schema.load(("%s/schemas/%s/1/%s.schema.json"):format(root, name, name))
    local fine, problems = schema.validate(rules, doc)
    ok(fine, ("%s keeps %s: %s"):format(msg, name, vim.inspect(problems)))
  end

  -- ── where it ran, where it was started, what counts ──
  local lines = {
    line("2025-12-20T10:00:00Z", { repo = "old.nvim" }),
    line("2026-01-09T13:59:00Z"),
    line("2026-01-09T14:30:00Z", { verdict = "regression", sha = ("ab"):rep(20) }), -- the 10th in the zone here
    line("2026-01-10T01:00:00Z", { kind = "suite", verdict = "infra", duration_ms = 30000 }),
    line("2026-01-10T02:00:00Z", { kind = "suite-partial", verdict = "green-partial" }),
    line("2026-01-10T02:10:00Z", { kind = "land", verdict = "landed", duration_ms = 900000 }),
    line("2026-01-10T03:00:00Z", { machine = "box1", os = "linux" }),
    line("2026-01-10T04:00:00Z", { os = "wsl" }),
    line("2026-01-10T04:30:00Z", { os = "linux", kind = "suite", verdict = "green" }),
    line("2026-01-10T05:00:00Z", { machine = "sold", repo = "ümlaut repo" }),
    line("2026-01-10T06:00:00Z", { host = "OTHER-SECRET" }),
  }
  local base = metrics_of(lines)
  local windows = require("testing.platform").is_windows
  rawset(require("testing.platform"), "is_windows", function()
    return true
  end)
  local r = hist(base, 2)
  eq(r.code, 0, "history: " .. r.err)
  valid(r.doc, "testing-machines", "the document with history")
  local this = machine(r.doc, "this")
  eq(this.label, "This machine", "without a local entry this machine gets one")
  eq(this.history.totals, {
    runs = 3,
    partial_runs = 1,
    busy_s = 210,
    landings = 1,
    verdicts = { green = 1, red = 1, other = 1 },
  }, "this machine: neither the run of box1 nor that of WSL2, a landing apart")
  eq(this.history.since, "2025-12-20", "since: also from before the asked days")
  local by_day = {}
  for _, d in ipairs(this.history.days) do
    by_day[#by_day + 1] = d.day .. " " .. d.runs
  end
  eq(by_day, { "2026-01-10 2", "2026-01-09 1" }, "the days of the zone here, newest first")
  eq(r.doc.tz, "+10:00", "tz")
  eq(this.history.started_from, { { machine = "this", runs = 3 } }, "started here")
  eq(#hist(base, 1).doc.machines[2].history.days, 1, "--history=1 is today only")
  eq(machine(hist(base, 60).doc, "this").history.totals.runs, 4, "a longer time")

  local far = machine(r.doc, "box1")
  eq(far.label, "Old laptop", "the label of the list")
  eq(far.history.totals.runs, 1, "--on: counted where it ran")
  eq(far.history.started_from, { { machine = "this", runs = 1 } }, "... and says where it started")
  eq(far.history.sources[2], { what = "machine", state = "never" }, "its own runs were never read")
  local wsl = machine(r.doc, "this-wsl")
  eq(wsl.history.totals.runs, 2, "WSL2: ci commit --wsl and a suite started inside")
  eq(#wsl.history.started_from, 2, "WSL2: one from here, one from inside")
  eq(r.doc.unknown.totals.runs, 1, "another computer name: unknown")
  eq(r.doc.unknown.started_from, { { machine = "unknown", runs = 1 } }, "... and its start as well")
  eq({ #r.doc.former, r.doc.former[1].id }, { 1, "sold" }, "a machine off the list keeps its runs")
  eq(r.doc.former[1].history.repos[1].repo, "_mlaut_repo", "a repository name can be a filter")

  -- ── nothing changes for a reader that does not ask ──
  local plain = call(base, { "--json", "--no-probe" })
  eq(#plain.doc.machines, 1, "without --history: the list as it is")
  eq(plain.doc.machines[1].history, nil, "... no history")
  eq({ plain.doc.tz, plain.doc.former, plain.doc.unknown }, {}, "... nothing beside it")

  -- ── folded days say the same as the lines did ──
  local folded = metrics_of(vim.list_slice(lines, 7), vim.list_slice(lines, 1, 6))
  local a, b = hist(base, 60).doc, hist(folded, 60).doc
  for i, m in ipairs(a.machines) do
    eq(b.machines[i].history, m.history, "a cut file changes nothing: " .. m.id)
  end
  eq({ b.former, b.unknown }, { a.former, a.unknown }, "the former of a cut file, and the unknown")

  -- ── test sheets: listed, but no runs ──
  local sheet_line = line("2026-01-10T05:30:00Z", {
    kind = "sheet",
    profile = "x.a-sheet-with-a-long-id-that-is-longer-than-forty",
    verdict = "red",
  })
  for what, m in pairs({
    open = metrics_of({ line("2026-01-10T01:00:00Z"), sheet_line }),
    folded = metrics_of({ line("2026-01-10T01:00:00Z") }, { sheet_line }),
  }) do
    local h = machine(hist(m, 1).doc, "this").history
    eq(h.totals, {
      runs = 1,
      partial_runs = 0,
      sheets = 1,
      busy_s = 120,
      verdicts = { green = 1, red = 0, other = 0 },
    }, "a sheet has a number of its own, " .. what)
    eq(h.started_from, { { machine = "this", runs = 1 } }, "... and is no start of a run, " .. what)
    local listed = call(m, { "runs", "--json", "--machine=this" }).doc.runs
    eq(
      { #listed, listed[1].kind, listed[1].profile },
      { 2, "sheet", sheet_line.profile },
      "... it is listed, " .. what
    )
  end

  -- ── the runs, page by page ──
  local many = {}
  for i = 1, 7 do
    -- three of them end in the same second
    many[i] = line(("2026-01-10T08:00:%02dZ"):format(math.min(i, 5)), { sha = ("%07d"):format(i) })
  end
  many[8] = line("2026-01-10T08:00:03Z", { kind = "suite-partial" })
  local paged = metrics_of(vim.list_slice(many, 4), vim.list_slice(many, 1, 3))
  local function pages(limit, extra)
    local shas, cursor, n = {}, nil, 0
    repeat
      local argv = { "runs", "--json", "--machine=this", "--limit=" .. limit }
      argv[#argv + 1] = cursor and "--cursor=" .. cursor or nil
      local p = call(paged, argv)
      eq(p.code, 0, "runs: " .. p.err)
      valid(p.doc, "testing-machine-runs", "a page")
      for _, run in ipairs(p.doc.runs) do
        shas[#shas + 1] = run.sha
      end
      cursor, n = p.doc.next, n + 1
      if extra and n == 1 then
        write(paged.path, jsonl(vim.list_extend(vim.list_slice(many, 4), { extra })))
      end
    until not cursor or n > 20
    return shas
  end
  local all = { "0000005", "0000006", "0000007", "0000004", "0000003", "0000002", "0000001" }
  for limit = 1, 8 do
    eq(pages(limit), all, "each run once, newest first, limit " .. limit)
  end
  eq(pages(2, line("2026-01-10T09:00:00Z", { sha = "9999999" })), all, "a new run moves no page")

  local one = call(base, { "runs", "--json", "--machine=box1" }).doc.runs[1]
  eq(one, {
    started = "2026-01-10T02:59:00Z",
    at = "2026-01-10T03:00:00Z",
    machine = "box1",
    started_from = "this",
    kind = "ci-commit",
    repo = "x.nvim",
    verdict = "clean",
    duration_s = 60,
  }, "one run")
  local function count(...)
    return #call(base, { "runs", "--json", ... }).doc.runs
  end
  eq(count("--repo=x.nvim"), 8, "--repo alone: every machine")
  eq(count("--repo=x.nvim", "--day=2026-01-10"), 7, "--day: a day of the zone here")
  eq(count("--repo=x.nvim", "--machine=this-wsl"), 2, "both filters")
  eq(count("--repo=_mlaut_repo"), 1, "a name as it was printed finds its runs")
  eq(count("--machine=sold"), 1, "a former machine")
  eq(count("--machine=nobody"), 0, "a machine nobody knows has no runs")
  for _, bad in ipairs({
    { "runs", "--json" },
    { "runs", "--json", "--machine=a b" },
    { "runs", "--json", "--machine=" .. ("a"):rep(81) },
    { "runs", "--json", "--repo=" },
    { "runs", "--json", "--repo=x", "--day=2026-02-31" },
    { "runs", "--json", "--repo=x", "--limit=0" },
    { "runs", "--json", "--repo=x", "--limit=201" },
    { "runs", "--json", "--repo=x", "--cursor=1;2" },
    { "--json", "--history=0" },
    { "--json", "--history=x" },
    { "--json", "--refresh" },
    { "--json", "--history", "--refresh", "--no-probe" },
  }) do
    local said = call(base, bad)
    eq({ said.code, said.out }, { 2, "" }, "refused, nothing on stdout: " .. table.concat(bad, " "))
  end

  -- ── the machine's own runs: only with --refresh, read-only, kept ──
  local asked = {}
  local far_lines = {
    line(
      "2026-01-10T07:00:00Z",
      { host = FAR_HOST, os = "linux", kind = "suite", repo = "y.nvim" }
    ),
    line("2026-01-10T07:10:00Z", { host = FAR_HOST, os = "linux", machine = "attic-list-id" }),
    line("2026-01-10T07:20:00Z", { host = "THIRD-SECRET", os = "linux" }),
  }
  local answer = "testing-history begin "
    .. FAR_HOST
    .. "\n"
    .. jsonl(days_mod.add({}, { line("2026-01-08T07:00:00Z", { host = FAR_HOST, os = "linux" }) }))
    .. "\ntesting-history cut\n"
    .. '1,"kind":"half a line"}\n'
    .. jsonl(far_lines)
    .. "\ntesting-history end\n"
  local reply = { code = 0, stdout = answer }
  rawset(machines, "spawn", function(_, o, done)
    local fetch = o.stdin == history.FETCH_SCRIPT
    asked[#asked + 1] = fetch and "fetch" or "probe"
    done(fetch and reply or { code = 0, stdout = "load 0.1 4 1000\n" })
  end)
  local m2 = metrics_of(lines)
  call(m2, { "--json", "--history=7" })
  eq(asked, { "probe" }, "without --refresh only the state is asked")
  asked = {}
  local fresh = call(m2, { "--json", "--history=7", "--refresh" })
  eq(asked, { "probe", "fetch" }, "--refresh asks the machine")
  valid(fresh.doc, "testing-machines", "the refreshed document")
  far = machine(fresh.doc, "box1")
  eq(far.history.totals.runs, 3, "what was sent there and what was started there")
  eq(
    far.history.started_from,
    { { machine = "box1", runs = 2 }, { machine = "this", runs = 1 } },
    "... told apart"
  )
  eq(
    far.history.sources[2],
    { what = "machine", state = "read", at = "2026-01-10T12:00:00Z" },
    "read just now"
  )
  ok(vim.tbl_contains(far.history.gaps, "older-runs"), "more lines than an answer carries: said")
  eq(fresh.doc.unknown.totals.runs, 3, "an id of its own list and a third name are unknown")
  eq(#fresh.doc.former, 1, "... and no former machine")

  asked = {}
  local later = call(m2, { "--json", "--history=7", "--no-probe" })
  eq(asked, {}, "--no-probe asks nobody")
  far = machine(later.doc, "box1")
  eq({ far.history.totals.runs, far.history.sources[2].state }, { 3, "kept" }, "the answer is kept")

  reply = { code = 0, stdout = answer:sub(1, -10) }
  far = machine(call(m2, { "--json", "--history=7", "--refresh" }).doc, "box1")
  eq(far.history.sources[2].state, "failed", "half an answer is none")
  eq(far.history.totals.runs, 3, "... and what was kept stays")
  reply = { code = 0, stdout = "Welcome!\r\n\n" .. answer .. "bye\n" }
  far = machine(call(m2, { "--json", "--history=7", "--refresh" }).doc, "box1")
  eq(
    { far.history.sources[2].state, far.history.totals.runs },
    { "read", 3 },
    "a login shell that greets and says goodbye"
  )

  -- a kept file with broken values: what cannot be used is left out, the rest counts
  do
    local kept_at = history.kept_path(m2.path, "box1")
    local h = assert(io.open(kept_at, "rb"))
    local whole = h:read("*a")
    h:close()
    local function kept_as(change)
      local doc = vim.json.decode(whole)
      change(doc)
      local w = assert(io.open(kept_at, "wb"))
      w:write(vim.json.encode(doc))
      w:close()
      local got = call(m2, { "--json", "--history=7", "--no-probe" })
      return machine(got.doc, "box1").history
    end
    local total = #vim.json.decode(whole).items
    for field, value in pairs({
      n = "x",
      t = 1e30,
      ms = -1,
      kind = 1,
      sha = {},
      profile = 7,
      os = false,
      machine = 1,
      stranger = "x",
    }) do
      kept_as(function(doc)
        doc.items[1][field] = value
      end)
      eq(#history.load_kept(m2.path, "box1").items, total - 1, "a run with a broken " .. field)
    end
    for _, at in ipairs({ "x", 1e30, -5 }) do
      eq(
        kept_as(function(doc)
          doc.at = at
        end).sources[2].state,
        "never",
        "without a time it is no answer: " .. tostring(at)
      )
    end
    local w = assert(io.open(kept_at, "wb"))
    w:write(whole)
    w:close()
  end

  reply = { code = 124, stdout = answer }
  far = machine(call(m2, { "--json", "--history=7", "--refresh" }).doc, "box1")
  eq(far.history.sources[2].state, "kept", "no answer in time")

  asked = {}
  rawset(machines, "spawn", function(_, _, done)
    asked[#asked + 1] = "probe"
    done({ code = 255, stdout = "" })
  end)
  call(m2, { "--json", "--history=7", "--refresh" })
  eq(asked, { "probe" }, "a machine that did not answer is not asked twice")

  -- ── no name of a computer, no address, in any output or in what is kept ──
  local kept_file = assert(io.open(history.kept_path(m2.path, "box1"), "rb"))
  local kept_text = kept_file:read("*a")
  kept_file:close()
  local texts = {
    r.out,
    fresh.out,
    later.out,
    kept_text,
    call(m2, { "--history=60", "--no-probe" }).out,
    call(m2, { "runs", "--machine=unknown" }).out,
    call(m2, { "runs", "--json", "--machine=unknown" }).out,
    call(m2, { "runs", "--json", "--repo=x.nvim" }).out,
  }
  for i, text in ipairs(texts) do
    ok(text ~= "", "text " .. i)
    for _, secret in ipairs({ "SECRET", "secret", "192.0.2", "tester", "attic-list-id" }) do
      ok(not text:find(secret, 1, true), ("text %d does not hold %s"):format(i, secret))
    end
  end
  ok(answer:find("secret", 1, true) ~= nil, "(the names were there to be found)")

  -- ── hostile lines ──
  local odd = metrics_of({
    line("not a time"),
    line("2026-02-31T00:00:00Z"),
    line("2026-01-10T01:00:00Z", { duration_ms = -5, verdict = { 1 }, repo = 7 }),
  })
  local h = machine(hist(odd, 7).doc, "this").history
  eq({ h.totals.runs, h.totals.busy_s, h.repos[1].repo }, { 1, 0, "unknown" }, "hostile lines")

  for _, no in ipairs({ "2026-01-10T24:00:00Z", "2026-01-10T01:60:00Z", "2026-13-01T00:00:00Z", 7 }) do
    eq(history.epoch(no), nil, "no point in time: " .. tostring(no))
  end
  for _ = 1, 2 do
    eq(history.epoch("2026-01-10T12:00:00Z"), NOW, "a point in time, and again from the known day")
    eq(history.epoch("2026-02-31T12:00:00Z"), nil, "no such day, and again")
  end
  eq(history.epoch("2024-02-29T23:59:59Z"), 1709251199, "a leap day")

  -- ── the script itself, in a real shell ──
  if vim.fn.executable("sh") == 1 then
    local own = metrics_of({ line("2026-01-10T07:00:00Z") }, { line("2026-01-09T07:00:00Z") })
    local before = vim.fn.readdir(vim.fs.dirname(own.path))
    local res = vim
      .system({ "sh", "-s" }, {
        text = true,
        -- a greeting without a line end before it
        stdin = "printf Welcome\n" .. history.FETCH_SCRIPT,
        env = { TESTING_METRICS_FILE = own.path },
      })
      :wait(20000)
    local got = history.parse_fetched(res.stdout or "")
    eq(got and { #got.items, got.cut }, { 2, false }, "the script: both files, whole")
    eq(vim.fn.readdir(vim.fs.dirname(own.path)), before, "the script writes nothing")
  end

  rawset(require("testing.platform"), "is_windows", windows)
  rawset(history, "local_day", real.day)
  rawset(history, "offset", real.offset)
  rawset(machines, "spawn", real.spawn)

  -- the clock of this machine: the day and the offset say the same
  eq(os.date("!%Y-%m-%d", NOW + history.offset(NOW)), history.local_day(NOW), "the zone here")
  vim.fn.delete(tmp, "rf")
end
