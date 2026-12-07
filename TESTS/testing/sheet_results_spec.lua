-- TESTS/testing/sheet_results_spec.lua -- `testing sheets run` keeps the last result of each case it ran in the state
-- directory of the project (`testing.sheet.results`), and `testing call cases`, asked in a new process, answers it
-- (field `results`): status, when it ended, the first failure line (redacted) and the duration. A later run replaces
-- the result of what it ran and keeps the others; a sheet that is no case is kept but not answered; a store that
-- does not read is empty, and the next run writes it anew.

return function(H)
  local eq, ok = H.eq, H.ok
  local run = require("testing.sheet.run")
  local results = require("testing.sheet.results")
  local plugin = vim.fs.dirname(
    vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
  )
  local base = vim.fs.normalize(vim.fn.tempname())
  vim.fn.mkdir(base, "p")
  base = (vim.uv.fs_realpath(base) or base):gsub("\\", "/")
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function case(id)
    return vim.json.encode({
      schema = "testing-case/1",
      kind = "case",
      id = id,
      title = id:upper(),
      engine = "rpc",
      sizes = { { cols = 80, rows = 24 } },
      steps = { { keys = "x" } },
    })
  end

  local repo = base .. "/proj"
  local state = base .. "/state"
  local cases = repo .. "/TESTS/cases"
  write(cases .. "/a.case.json", case("a"))
  write(cases .. "/b.case.json", case("b"))
  write(
    cases .. "/smoke.list.json",
    vim.json.encode({
      schema = "testing-case/1",
      kind = "list",
      id = "smoke",
      title = "Smoke",
      cases = { "a", "b" },
    })
  )
  -- a sheet: its result is kept, but `call cases` answers only the cases
  write(
    repo .. "/TESTS/sheets/z.sheet.lua",
    'return { id = "z", title = "Z", steps = { { keys = "x" } } }\n'
  )

  local pass = { ok = true, status = "pass", failures = {}, snapshots = {} }
  local function fail(line)
    return { ok = false, status = "fail", failures = { line }, snapshots = {} }
  end

  ---Run `testing sheets run` with the sheets' results stubbed; the exit code and stderr.
  local function go(argv, by_id, delay_ms)
    local err = {}
    local code = run.main(argv, {
      out = function() end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, {
      getenv = function()
        return nil
      end,
      trust_check = function()
        return nil
      end,
      run = function(s)
        local wait = (delay_ms or {})[s.id]
        if wait then
          vim.wait(wait)
        end
        return (by_id or {})[s.id] or pass
      end,
      state_dir = state,
    })
    return code, table.concat(err, "\n")
  end

  ---`testing call cases <repo> --state-dir=<state>` in a new process: the decoded document.
  local function ask()
    local res = vim
      .system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        plugin .. "/scripts/testing.lua",
        "call",
        "cases",
        repo,
        "--state-dir=" .. state,
      }, { text = true, env = { TESTING_AGENT = "0" } })
      :wait(60000)
    eq(res.code, 0, "call cases: exit 0\n" .. tostring(res.stderr))
    local okd, doc = pcall(vim.json.decode, res.stdout or "")
    ok(okd and type(doc) == "table", "call cases: one JSON document: " .. tostring(res.stdout))
    return doc
  end

  ---The results of a document without their time, which the clock decides.
  local function shape(doc)
    local out = {}
    for _, r in ipairs(doc.results or {}) do
      ok(
        type(r.ts) == "string" and r.ts:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil,
        "ts: " .. tostring(r.ts)
      )
      ok(
        type(r.duration_ms) == "number" and r.duration_ms >= 0,
        "duration_ms: " .. tostring(r.duration_ms)
      )
      out[#out + 1] = { file = r.file, id = r.id, status = r.status, message = r.message }
    end
    return out
  end

  -- nothing ran yet: an empty list, not a missing field
  eq(ask().results, {}, "before any run: no result")

  -- a run of the list: each case its result; the failure line is redacted (no absolute path leaves)
  local code, err = go(
    { "--list", cases .. "/smoke.list.json", "--root", repo },
    { b = fail("80x24 step 1: " .. repo .. "/TESTS/cases/b.case.json differs\nsecond line") }
  )
  eq(code, 1, "a red case: exit 1: " .. err)
  eq(err, "", "nothing said on stderr: " .. err)
  local first = ask()
  eq(shape(first), {
    { file = "a.case.json", id = "a", status = "pass" },
    {
      file = "b.case.json",
      id = "b",
      status = "fail",
      message = "80x24 step 1: <REPO>/TESTS/cases/b.case.json differs",
    },
  }, "the last result of each case, in a new process, sorted by file")

  -- the sheet runs too: it is kept, and the cases keep theirs
  code = go({ "--sheet", "z", "--root", repo })
  eq(code, 0, "the sheet alone: green")
  local kept = results.read(repo, { state_dir = state })
  ok(kept["TESTS/sheets/z.sheet.lua"] ~= nil, "the sheet's result is kept by its file")
  eq(#ask().results, 2, "but call cases answers only the cases")

  -- a later run of b alone replaces its result, a keeps its own (also its time)
  code = go({ "--sheet", "b", "--root", repo }, { b = pass })
  eq(code, 0, "b green now")
  local second = ask()
  eq(shape(second), {
    { file = "a.case.json", id = "a", status = "pass" },
    { file = "b.case.json", id = "b", status = "pass" },
  }, "the later run replaced b's result")
  eq(second.results[1].ts, first.results[1].ts, "a's result is the one of the first run")

  -- a skip is kept with its reason
  code = go(
    { "--sheet", "a", "--root", repo },
    { a = { ok = true, status = "skip", skipped = "no chromium", failures = {}, snapshots = {} } }
  )
  eq(code, 0, "a skip is not red")
  eq(
    shape(ask())[1],
    { file = "a.case.json", id = "a", status = "skip", message = "no chromium" },
    "a skip with its reason"
  )

  -- a store that does not read is empty; the next run writes it anew
  write(results.path(repo, { state_dir = state }), "{ not json")
  eq(results.read(repo, { state_dir = state }), {}, "a broken store reads as empty")
  code = go({ "--sheet", "b", "--root", repo })
  eq(code, 0, "b runs")
  eq(shape(ask()), {
    { file = "b.case.json", id = "b", status = "pass" },
  }, "written anew with what ran")

  -- each case keeps the time its own run ended, not the end of the whole run
  code = go({ "--list", cases .. "/smoke.list.json", "--root", repo }, nil, { b = 1100 })
  eq(code, 0, "the list again, b a second later")
  local timed = ask().results
  ok(
    timed[1].file == "a.case.json" and timed[1].ts < timed[2].ts,
    "a ended before b: " .. tostring(timed[1].ts) .. " < " .. tostring(timed[2].ts)
  )

  -- `--state-dir <dir>` (and `--state-dir=<dir>`): the results go to that folder, as `testing run --state-dir` and
  -- `call cases --state-dir=` take it (a hub with a state folder of its own), not to the default one
  local other = base .. "/hub-state"
  code = go({ "--sheet", "a", "--root", repo, "--state-dir=" .. other }, { a = pass })
  eq(code, 0, "--state-dir=: runs")
  local there = results.read(repo, { state_dir = other })
  eq(
    there["TESTS/cases/a.case.json"] and there["TESTS/cases/a.case.json"].status,
    "pass",
    "--state-dir=: kept there"
  )
  eq(shape(ask()), {
    { file = "a.case.json", id = "a", status = "pass" },
    { file = "b.case.json", id = "b", status = "pass" },
  }, "--state-dir=: the default folder is untouched (a stays as the list left it)")
  code = go({ "--list", cases .. "/smoke.list.json", "--root", repo, "--state-dir", other })
  eq(code, 0, "--state-dir <dir> with --list: runs")
  there = results.read(repo, { state_dir = other })
  ok(there["TESTS/cases/b.case.json"] ~= nil, "--state-dir <dir>: the list's cases kept there too")
  code = go({ "--all", "--root", repo, "--state-dir" })
  eq(code, 2, "--state-dir without a folder: a usage error")
  code = go({ "--all", "--root", repo, "--state-dir=" })
  eq(code, 2, "--state-dir= without a folder: a usage error")

  -- never in the repository
  eq(
    vim.fn.glob(repo .. "/**/sheet-results.json", true, true),
    {},
    "no result file in the repository"
  )
  vim.fn.delete(base, "rf")
end
