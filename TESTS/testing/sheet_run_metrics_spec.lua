-- TESTS/testing/sheet_run_metrics_spec.lua -- `testing sheets run` writes one line of the metrics per sheet that ran: its
-- id, verdict, time, repository and commit, and nothing a sheet says; a skipped sheet and one that waits for a person
-- ran nothing; without armed metrics nothing is written.

return function(H)
  local eq, ok = H.eq, H.ok
  local run = require("testing.sheet.run")
  local metrics = require("testing.metrics")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-sheetmetrics"
  local repo = base .. "/x.nvim"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local by_id = {
    good = { ok = true, status = "pass", failures = {}, snapshots = {} },
    bad = { ok = false, status = "fail", failures = { "SECRET-FAILURE" }, snapshots = {} },
    late = {
      ok = false,
      status = "fail",
      unstarted = true,
      failures = { "SECRET-FAILURE" },
      snapshots = {},
    },
    gone = { ok = true, status = "skip", skipped = "no", failures = {}, snapshots = {} },
    asks = { ok = true, status = "manual", failures = {}, snapshots = {} },
  }
  for id in pairs(by_id) do
    write(
      ("%s/TESTS/sheets/%s.sheet.lua"):format(repo, id),
      ('return { id = "%s", title = "SECRET-TITLE", steps = { { keys = "x" } } }\n'):format(id)
    )
  end
  local function git(...)
    local done = vim
      .system({
        "git",
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "-C",
        repo,
        ...,
      }, { text = true })
      :wait(20000)
    return vim.trim(done.stdout or "")
  end
  git("init", "-q")
  git("commit", "-q", "--allow-empty", "--no-verify", "-m", "one")
  local sha = git("rev-parse", "HEAD")
  ok(sha:match("^%x+$"), "the repository has a commit: " .. sha)

  local function go(argv, m)
    local ran = 0
    local code = run.main(argv, {
      out = function() end,
      err = function() end,
      metrics = m,
    }, {
      getenv = function() end,
      trust_check = function() end,
      run = function(s)
        ran = ran + 1
        return by_id[s.id]
      end,
      state_dir = base .. "/state",
    })
    return code, ran
  end
  local m = { path = base .. "/metrics.jsonl", host = "h" }
  local code, ran = go({ "--all", "--root", repo }, m)
  eq({ code, ran }, { 1, 5 }, "five sheets, one is red")
  local by = {}
  local lines = metrics.read(m.path)
  for _, e in ipairs(lines) do
    by[e.profile] = e
  end
  eq(#lines, 3, "a line for each that ran")
  eq(
    { by.good.verdict, by.bad.verdict, by.late.verdict },
    { "green", "red", "infra" },
    "a child that did not start is no red sheet"
  )
  eq(
    { by.good.kind, by.good.repo, by.good.sha, by.good.host, type(by.good.duration_ms) },
    { "sheet", "x.nvim", sha, "h", "number" },
    "the fields"
  )
  local f = assert(io.open(m.path, "rb"))
  local text = f:read("*a")
  f:close()
  ok(not text:find("SECRET", 1, true), "no text of a sheet: " .. text)

  go({ "--sheet", "good", "--root", repo, "--repeat", "3" }, m)
  eq(#metrics.read(m.path), 4, "--repeat is one line")

  -- in `testing stats` and in the export: no runs
  local stats = require("testing.stats")
  local doc = stats.aggregate((metrics.read(m.path)))
  eq({ doc.runs, doc.minutes, doc.kinds, doc.days, doc.repos }, { 0, 0, {}, {}, {} }, "no runs")
  eq({ doc.sheets.n, doc.sheets.verdicts.red }, { 4, 1 }, "a number of their own")
  local said = table.concat(stats.lines(doc), "\n")
  ok(said:find("test sheets: 4, ", 1, true) ~= nil, "... also without a run: " .. said)
  eq((stats.export_part((metrics.read(m.path)), "x.nvim")), nil, "the export has no run of them")
  local suite = { v = 1, ts = "2026-01-01T00:00:00Z", kind = "suite", repo = "x.nvim" }
  suite.duration_ms, suite.verdict = 60000, "green"
  local both = vim.list_extend({ suite }, (metrics.read(m.path)))
  doc = stats.aggregate(both)
  eq({ doc.runs, doc.minutes, doc.sheets.n }, { 1, 1, 4 }, "next to a run")
  eq(stats.aggregate({ suite }).sheets, nil, "without sheets there is no such field")
  -- a number JSON cannot write ends no document
  for _, kind in ipairs({ "suite", "sheet" }) do
    local e = vim.json.decode(
      ('{"ts":"2026-01-07T10:00:00Z","repo":"a","kind":"%s","verdict":"green","duration_ms":1e999,"files":{"selected":1e999,"cached":1e999,"ran":NaN}}'):format(
        kind
      )
    )
    ok(pcall(vim.json.encode, stats.aggregate({ e })), "stats of a line with 1e999: " .. kind)
  end
  local part = stats.export_part(both, "x.nvim")
  eq(
    part and { part.runs, #part.kinds, part.last },
    { 1, 1, "2026-01-01T00:00:00Z" },
    "the export names the run alone"
  )

  go({ "--all", "--root", repo }, nil)
  eq(#metrics.read(m.path), 4, "not armed: nothing")
  vim.fn.delete(base, "rf")
end
