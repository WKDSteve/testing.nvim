-- TESTS/testing/metrics_days_spec.lua -- what stays of the metrics after the file was cut (testing.metrics_days): the
-- part that is replaced is folded into one line per day, machine, repository and kind, whole runs one by one,
-- selections as a sum; nothing is lost or counted twice (a killed cut, a second run that saw the full file too, a file
-- that cannot be written).

---@diagnostic disable: need-check-nil, param-type-mismatch, duplicate-set-field

return function(H)
  local ok, eq = H.ok, H.eq
  local metrics = require("testing.metrics")
  local days = require("testing.metrics_days")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-days"
  vim.fn.mkdir(tmp, "p")

  local function write(path, lines)
    local f = assert(io.open(path, "wb"))
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
  end
  local function run(ts, kind, over)
    return vim.json.encode(vim.tbl_extend("force", {
      v = 1,
      ts = ts,
      kind = kind,
      host = "h1",
      os = "linux",
      repo = "a",
      duration_ms = 1000,
      verdict = "green",
    }, over or {}))
  end
  local function exists(path)
    return vim.uv.fs_stat(path) ~= nil
  end

  local path, older = tmp .. "/m.jsonl", tmp .. "/m.1.jsonl"
  local m = { path = path, host = "h1" }
  eq(days.path_of(path), tmp .. "/m.days.jsonl", "the file next to the metrics")
  local saved_max = metrics.MAX_BYTES
  metrics.MAX_BYTES = 10

  -- the first cut replaces nothing: the lines are in the second file, not in the days
  write(path, {
    run("2026-01-02T10:00:09Z", "ci", { sha = ("ab"):rep(20), profile = "full", duration_ms = 5 }),
    run("2026-01-02T10:00:01Z", "ci", { verdict = "red" }),
    run("2026-01-02T11:00:00Z", "suite-partial"),
    run("2026-01-02T12:00:00Z", "suite-partial", { verdict = "red", duration_ms = 500 }),
    run("2026-01-02T12:00:00Z", "suite-partial", { host = "h2" }),
    run("2026-01-02T12:00:00Z", "suite-partial", { machine = "box1" }),
    run("2026-01-03T00:00:00Z", "ci", { duration_ms = vim.NIL, duration_s = 2 }),
    "broken",
  })
  ok(metrics.record(m, { kind = "ci", repo = "b", verdict = "green" }), "the line is written")
  ok(exists(older), "the full file is moved aside")
  ok(not exists(days.path_of(path)), "nothing is folded that is still there")

  -- the second one replaces it
  local first = assert(io.open(older, "rb"))
  local first_text = first:read("*a")
  first:close()
  metrics.record(m, { kind = "ci", repo = "b", verdict = "green" })
  local got = days.read(path)
  eq(#got, 5, "one line per day, machine, repository and kind")
  eq(got[1], {
    v = 1,
    day = "2026-01-02",
    host = "h1",
    os = "linux",
    repo = "a",
    kind = "ci",
    runs = 2,
    duration_ms = 1005,
    verdicts = { green = 1, red = 1 },
    list = {
      { "10:00:01", 1000, "red", "", "" },
      { "10:00:09", 5, "green", "abababababab", "full" },
    },
  }, "whole runs one by one, oldest first")
  eq(
    { got[2].kind, got[2].runs, got[2].duration_ms, got[2].verdicts, got[2].list },
    { "suite-partial", 2, 1500, { green = 1, red = 1 }, nil },
    "selections as a sum"
  )
  eq(
    got[2].hours,
    { ["11"] = { 1, 1000 }, ["12"] = { 1, 500 } },
    "and per hour, for days of another zone"
  )
  eq(got[1].hours, nil, "a listed run has its time already")
  eq({ got[3].host, got[3].machine, got[3].runs }, { "h1", "box1", 1 }, "ran on another machine")
  eq({ got[4].host, got[4].runs }, { "h2", 1 }, "started on another machine")
  eq({ got[5].day, got[5].duration_ms }, { "2026-01-03", 2000 }, "an older line with seconds")

  -- a cut that was killed after the fold: the same file again
  local real = assert(io.open(days.path_of(path), "rb"))
  local kept = real:read("*a")
  real:close()
  write(older, { (first_text:gsub("\n$", "")) })
  ok(days.fold(path, older), "folded before")
  eq(days.read(path), got, "is not counted twice")

  -- the same day again: it grows; a line of a later version stays
  local later = '{"v":9,"day":"2026-01-02","new":true}'
  write(days.path_of(path), { (kept:gsub("\n$", "")), later })
  write(older, { run("2026-01-02T09:00:00Z", "ci"), run("2026-01-02T12:30:00Z", "suite-partial") })
  ok(days.fold(path, older), "a second file")
  got = days.read(path)
  eq({ #got, got[1].runs, got[1].list[1][1] }, { 5, 3, "09:00:00" }, "the day grows, in order")
  eq(got[2].hours["12"], { 2, 1500 }, "and so does the hour")
  local f = assert(io.open(days.path_of(path), "rb"))
  local text = f:read("*a")
  f:close()
  ok(text:find(later, 1, true) ~= nil, "a line this version does not know is carried over")

  -- the days cannot be written: nothing goes, the run's line is written all the same
  do
    local dir = tmp .. "/x"
    vim.fn.mkdir(dir .. "/m.days.jsonl", "p")
    write(dir .. "/m.jsonl", { run("2026-01-05T00:00:00Z", "ci") })
    write(dir .. "/m.1.jsonl", { run("2026-01-04T00:00:00Z", "ci") })
    ok(
      metrics.record({ path = dir .. "/m.jsonl", host = "h1" }, { kind = "ci", repo = "a" }),
      "the line is written"
    )
    eq(#(metrics.read(dir .. "/m.jsonl")), 3, "nothing is lost when the fold fails")
    local said = {}
    local fold = days.fold
    for i, broken in ipairs({
      fold,
      function()
        error("raised")
      end,
    }) do
      rawset(days, "fold", broken)
      metrics.record({
        path = dir .. "/m.jsonl",
        host = "h1",
        say = function(s)
          said[i] = s
        end,
      }, { kind = "ci", repo = "a" })
    end
    rawset(days, "fold", fold)
    ok((said[1] or ""):find("was not cut", 1, true) ~= nil, "a cut that fails is told")
    ok((said[2] or ""):find("raised", 1, true) ~= nil, "... also one that raises")
  end

  -- broken lines of the days stop no cut: they stay, are told once, and the file as it was is kept; a run that a later
  -- version wrote goes along, what is no line at all does not
  do
    local p = tmp .. "/bad.jsonl"
    local function day(over)
      return vim.json.encode(vim.tbl_extend("force", {
        v = 1,
        day = "2026-01-07",
        host = "h1",
        os = "linux",
        repo = "a",
        kind = "ci",
        runs = 1,
        duration_ms = 1,
        verdicts = { green = 1 },
      }, over))
    end
    local bad = {
      day({ list = { 5 } }),
      day({ list = { { vim.NIL, 1, "green", "", "" } } }),
      day({ verdicts = { green = "x" } }),
      day({ verdicts = { green = vim.NIL } }),
      day({ kind = "suite-partial", hours = { ["10"] = { "x", 1 } } }),
      (day({}):gsub('"runs":1', '"runs":1e999')),
      (day({ verdicts = vim.empty_dict() }):gsub("}$", ',"own":NaN}')),
      "no line",
    }
    local good = day({ list = { { "09:00:00", 1, "green", "", "" } } })
    local v2 = '{"v":2,"kind":"ci","new":[1]}'
    write(days.path_of(p), vim.list_extend({ good }, bad))
    local before = table.concat(vim.list_extend({ good }, bad), "\n") .. "\n"
    local told = {}
    local arm = {
      path = p,
      host = "h1",
      say = function(s)
        told[#told + 1] = s
      end,
    }
    local function all()
      local h = assert(io.open(days.path_of(p), "rb"))
      local s = h:read("*a")
      h:close()
      return s
    end
    local endless =
      run("2026-01-07T11:00:00Z", "ci"):gsub('"duration_ms":1000', '"duration_ms":1e999')
    write(p, { run("2026-01-07T10:00:00Z", "ci"), endless, v2, "{broken" })
    for i = 1, 3 do
      metrics.record(arm, { kind = "ci", repo = "a", verdict = "green" })
      ok(#(metrics.read(p)) <= 3, "the file is cut, run " .. i)
    end
    local now = all()
    for _, l in ipairs(bad) do
      ok(now:find(l, 1, true) ~= nil, "the broken line is still there: " .. l)
    end
    local grown = vim.tbl_filter(function(d)
      return d.day == "2026-01-07"
    end, days.read(p))
    eq(
      { #grown, grown[1] and grown[1].runs, grown[1] and grown[1].duration_ms },
      { 1, 3, 1001 },
      "the readable day grows, the broken ones do not count"
    )
    eq(select(2, now:gsub(vim.pesc(v2), "")), 1, "the run of a later version is kept, once")
    ok(not now:find("{broken", 1, true), "what is no line goes")
    eq(#told, 1, "told once")
    ok(told[1]:find("8 line(s)", 1, true), "... with the number: " .. told[1])
    local copy = told[1]:match("a copy of the file: (.-)%)$")
    local h = assert(io.open(copy, "rb"))
    eq(h:read("*a"), before, "the copy is the file as it was")
    h:close()
  end

  -- the copy of the broken lines is made before the days are written: when that write fails, both are told, for the
  -- next run finds the copy there and says nothing of them
  do
    local p = tmp .. "/busy.jsonl"
    write(p, { run("2026-01-06T00:00:00Z", "ci"), run("2026-01-06T00:00:01Z", "ci") })
    write(tmp .. "/busy.1.jsonl", { run("2026-01-05T00:00:00Z", "ci") })
    write(days.path_of(p), { "{no day" })
    local told, atomic = {}, "lib.nvim.fs.write.atomic"
    local write_atomic = require(atomic)
    package.loaded[atomic] = function()
      return false, "disk busy"
    end
    metrics.record({
      path = p,
      host = "h1",
      say = function(s)
        told[#told + 1] = s
      end,
    }, { kind = "ci", repo = "a" })
    package.loaded[atomic] = write_atomic
    local heard = table.concat(told, "\n")
    ok(heard:find("disk busy", 1, true) ~= nil, "why it was not cut: " .. heard)
    ok(heard:find("1 line(s)", 1, true) ~= nil, "... and the broken line: " .. heard)
  end

  -- two runs saw the full file: the second one finds it cut under the lock, and leaves the part alone
  do
    local p = tmp .. "/two.jsonl"
    write(p, { run("2026-01-06T00:00:00Z", "ci"), run("2026-01-06T00:00:01Z", "ci") })
    local lock = require("testing.statelock")
    local with = lock.with
    lock.with = function(at, fn, opts)
      lock.with = with
      -- another run was faster
      os.rename(p, tmp .. "/two.1.jsonl")
      return with(at, fn, opts)
    end
    metrics.record({ path = p, host = "h1" }, { kind = "ci", repo = "a" })
    lock.with = with
    eq(#(metrics.read(p)), 3, "the part that was just moved aside is still there")
    ok(not exists(days.path_of(p)), "and nothing was folded")
  end

  metrics.MAX_BYTES = saved_max
  vim.fn.delete(tmp, "rf")
end
