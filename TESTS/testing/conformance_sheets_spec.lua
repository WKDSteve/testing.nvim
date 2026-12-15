-- TESTS/testing/conformance_sheets_spec.lua -- K16: every test sheet loads and names a task of the vault (open or
-- finished). The engine of tasks.nvim is replaced by a fake `call`; no child editor, no vault on disk.

---@diagnostic disable: need-check-nil -- the case body is the guard: a nil raises and fails the case
return function(H)
  local ok = H.ok
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/conformance/support.lua")
  local conformance = require("testing.conformance")

  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      ("%s: %q not in %s"):format(msg, needle, tostring(haystack):sub(1, 400))
    )
  end

  local function probe()
    return nil, "no child editor in this spec"
  end

  ---A sheet file of the manual engine (nothing to run) that names `task`.
  local function sheet(root, name, task)
    S.write(
      root .. "/TESTS/sheets/" .. name .. ".sheet.lua",
      ('return { id = %q, title = %q,%s engine = "manual", manual = { "look" } }\n'):format(
        name,
        name,
        task and (" task = %q,"):format(task) or ""
      )
    )
  end

  ---A fake engine: `order` answers the `open` ids, `done[area]` lists the finished ids (pages of `page` items), an
  ---area not in `done` is unknown, `bad[area]` is an area the engine rejects (`invalid_argument`). `fail[method]`
  ---makes that method answer an error that is neither, naming a machine path.
  local function engine(open, done, page, fail, bad)
    local calls = {}
    local function call(method, params)
      calls[#calls + 1] = method .. " " .. (params.area or "") .. " " .. (params.offset or "")
      if fail and fail[method] then
        return nil,
          "tasks.nvim call " .. method .. ": io: disk on fire in C:/secret/tasks-vault/x.md\nstack",
          "io"
      end
      if method == "order" then
        local ids = vim.tbl_keys(open)
        table.sort(ids)
        return { kind = "tasks.order", total = #ids, ids = ids }
      elseif method == "finished" then
        if bad and bad[params.area] then
          return nil, "tasks.nvim call finished: invalid_argument: bad area", "invalid_argument"
        end
        local ids = done[params.area]
        if not ids then
          return nil, "tasks.nvim call finished: not_found: unknown area", "not_found"
        end
        local offset = params.offset or 0
        local items = {}
        for i = offset + 1, math.min(offset + page, #ids) do
          items[#items + 1] = { id = ids[i] }
        end
        local doc = { kind = "tasks.finished", total = #ids, items = items }
        if offset + page < #ids then
          doc.next_offset = offset + page
        end
        return doc
      end
      error("unexpected method " .. method)
    end
    return call, calls
  end

  local function run(root, tasks, gate)
    return conformance.run(
      root,
      { only = { "K16" }, probe = probe, settings = {}, tasks = tasks, gate = gate }
    )
  end

  local function no_missing(r, msg)
    for _, f in ipairs(r.findings) do
      ok(not f.message:find("neither an open task", 1, true), msg .. ": " .. f.message)
    end
  end

  S.run(function()
    -- ===================================================================
    -- 1. the catalog knows K16
    ok(require("testing.conformance.catalog").ids().K16 == true, "K16 is a check id")
    eq(require("testing.conformance.catalog").get("K16").id, "K16", "get finds K16")

    -- ===================================================================
    -- 2. no sheets: n/a, and the engine is never asked
    local bare = S.new_repo()
    local call0, calls0 = engine({}, {}, 10)
    local r0 = S.check(run(bare, { call = call0 }), "K16")
    eq(r0.status, "n/a", "no sheets: n/a")
    has(r0.reason, "no test sheets", "the reason")
    eq(#calls0, 0, "no sheets: the vault is not asked")

    -- ===================================================================
    -- 3. open, finished (second page), unknown, unknown area, rejected id, no task, does not load, loops
    local repo = S.new_repo()
    sheet(repo, "open", "a/open-task")
    sheet(repo, "open-twice", "a/open-task")
    sheet(repo, "done", "a/done-task")
    sheet(repo, "gone", "a/gone-task")
    sheet(repo, "elsewhere", "nowhere/x")
    sheet(repo, "rejected", "../Try_It")
    sheet(repo, "loose", nil)
    sheet(repo, "deep/a/b/c/too-deep", "a/gone-too")
    S.write(repo .. "/TESTS/sheets/broken.sheet.lua", "return { id = \n")
    S.write(repo .. "/TESTS/sheets/loops.sheet.lua", "while true do end\n")
    S.write(repo .. "/TESTS/sheets/not-a-sheet.lua", "return 1\n")
    local call, calls = engine(
      { ["a/open-task"] = true, ["b/other"] = true },
      { a = { "a/other-1", "a/other-2", "a/done-task" } },
      2,
      nil,
      { [".."] = true }
    )
    local report = run(repo, { call = call })
    local r = S.check(report, "K16")
    eq(r.status, "fail", "a missing task fails the check")
    local by = {}
    for _, f in ipairs(r.findings) do
      by[f.file] = f
    end
    eq(by["TESTS/sheets/open.sheet.lua"], nil, "an open task is fine")
    eq(by["TESTS/sheets/open-twice.sheet.lua"], nil, "a second sheet of the same task too")
    eq(
      by["TESTS/sheets/done.sheet.lua"],
      nil,
      "a finished task (second page of the Backlog) is fine"
    )
    eq(by["TESTS/sheets/not-a-sheet.lua"], nil, "a file that is not *.sheet.lua is not a sheet")
    eq(
      by["TESTS/sheets/deep/a/b/c/too-deep.sheet.lua"],
      nil,
      "a sheet deeper than testing.sheet.files looks is not one"
    )
    eq(by["TESTS/sheets/gone.sheet.lua"].level, "error", "an unknown task is an error")
    has(by["TESTS/sheets/gone.sheet.lua"].message, "a/gone-task", "the finding names the task")
    eq(
      by["TESTS/sheets/elsewhere.sheet.lua"].level,
      "error",
      "a task of an unknown area is an error"
    )
    eq(
      by["TESTS/sheets/rejected.sheet.lua"].level,
      "error",
      "an id the engine rejects is a finding of its sheet, not an engine failure"
    )
    eq(by["TESTS/sheets/loose.sheet.lua"].level, "warn", "a sheet without task is a warning")
    eq(by["TESTS/sheets/broken.sheet.lua"].level, "error", "a sheet that does not load is an error")
    has(by["TESTS/sheets/broken.sheet.lua"].message, "does not load", "and says so")
    has(
      by["TESTS/sheets/loops.sheet.lua"].message,
      "takes too long",
      "a sheet that loops ends under the instruction limit"
    )
    eq(#r.findings, 6, "exactly the six findings")
    eq(calls, {
      "order  ",
      "finished .. 0",
      "finished a 0",
      "finished a 2",
      "finished nowhere 0",
    }, "the open ids in one call, each area's Backlog once, page by page")
    eq(conformance.exit_code(report), 0, "report mode: exit 0")
    eq(conformance.exit_code(run(repo, { call = call }, true)), 1, "--gate: exit 1")

    -- ===================================================================
    -- 4. the engine fails: an error (infrastructure), not a missing task; it is asked no more, the reason shows
    -- no path of this machine and no second line
    local call_f, calls_f = engine({}, {}, 10, { order = true })
    local rf = S.check(run(repo, { call = call_f }), "K16")
    eq(rf.status, "error", "an engine that fails is an error")
    has(rf.reason, "disk on fire", "with its message")
    ok(not rf.reason:find("stack", 1, true), "only the first line: " .. rf.reason)
    no_missing(rf, "no task reads as missing")
    eq(#calls_f, 1, "after a failure the engine is asked no more")
    local call_b, calls_b = engine({}, { a = {} }, 10, { finished = true })
    local rb = S.check(run(repo, { call = call_b }), "K16")
    eq(rb.status, "error", "a Backlog that cannot be read is an error")
    no_missing(rb, "not a missing task")
    eq(#calls_b, 2, "the first failing Backlog stops the lookup")

    -- a vault that does not answer in time (exit 124 of the caller's wait) says nothing about the repository: n/a
    -- with the reason, not error; findings of the sheets themselves stay
    local function slow(method)
      return nil, "tasks.nvim call " .. method .. ": the vault did not answer in 60 s", "timeout"
    end
    local timed = S.new_repo()
    sheet(timed, "open", "a/open-task")
    local rt = S.check(run(timed, { call = slow }), "K16")
    eq(rt.status, "n/a", "a vault that times out: n/a, not error")
    has(rt.reason, "did not answer in 60 s", "the reason names the time-out")
    local slow_done_calls = 0
    local rt2 = S.check(
      run(timed, {
        call = function(method)
          if method == "order" then
            return { kind = "tasks.order", ids = {} }
          end
          slow_done_calls = slow_done_calls + 1
          return slow(method)
        end,
      }),
      "K16"
    )
    eq(rt2.status, "n/a", "a Backlog lookup that times out: n/a too")
    eq(slow_done_calls, 1, "and the lookup stops there")
    local rt3 = S.check(run(repo, { call = slow }), "K16")
    eq(rt3.status, "fail", "the sheets' own findings still fail the check")
    no_missing(rt3, "no task reads as missing")
    local slow_root = vim.fs.normalize(vim.fn.tempname()) .. "-k16-slow"
    S.write(slow_root .. "/tasks.lua", "vim.uv.sleep(20000)\n")
    local t0 = vim.uv.hrtime()
    local tdoc, terr, tcode = require("testing.sheet.tasks").caller(
      slow_root .. "/tasks.lua",
      slow_root,
      { timeout_ms = 300 }
    )("order", {})
    eq(tdoc, nil, "a call over its limit gives no document")
    eq(tcode, "timeout", "the caller names the time-out as its code")
    has(terr, "the vault did not answer in 0.3 s", "and says so")
    ok((vim.uv.hrtime() - t0) / 1e6 < 15000, "the call does not wait for the engine")
    vim.fn.delete(slow_root, "rf")

    -- the vault and the engine's checkout are replaced in the reason
    local hide_root = vim.fs.normalize(vim.fn.tempname()) .. "-k16"
    local vault = hide_root .. "/tasks-vault"
    vim.fn.mkdir(vault, "p")
    S.write(
      hide_root .. "/tasks.nvim/scripts/tasks.lua",
      ("io.stdout:write(%q)"):format(vim.json.encode({
        kind = "tasks.error",
        code = "io",
        message = "broken " .. vault .. "/a.md",
      }) .. "\n")
    )
    S.write(hide_root .. "/tasks.nvim/lua/tasks_nvim/init.lua", "return {}\n")
    local rh = S.check(
      run(repo, {
        vault = vault,
        getenv = function()
          return nil
        end,
      }),
      "K16"
    )
    eq(rh.status, "error", "a real caller's error document is an error")
    local tasks_mod = require("testing.sheet.tasks")
    local _, _, code =
      tasks_mod.caller(hide_root .. "/tasks.nvim/scripts/tasks.lua", vault)("order", {})
    eq(code, "io", "the caller hands back the engine's error code")
    has(rh.reason, "<VAULT>/a.md", "the vault path is replaced")
    ok(not rh.reason:find(hide_root, 1, true), "no path of this machine: " .. rh.reason)
    vim.fn.delete(hide_root, "rf")

    -- ===================================================================
    -- 5. no vault: the lookup is skipped (n/a), never a failure; a broken sheet still is one
    local function noenv()
      return nil
    end
    local clean = S.new_repo()
    sheet(clean, "open", "a/open-task")
    local rn = S.check(run(clean, { getenv = noenv }), "K16")
    eq(rn.status, "n/a", "no vault: n/a")
    has(rn.reason, "no vault", "the reason names the missing vault")
    ok(not rn.reason:find(vim.fs.dirname(clean), 1, true), "and no path: " .. rn.reason)
    local rv = S.check(run(clean, { vault = clean .. "/no-such-dir", getenv = noenv }), "K16")
    eq(rv.status, "n/a", "a vault that is not a directory: n/a")
    local rbroken = S.check(run(repo, { getenv = noenv }), "K16")
    eq(rbroken.status, "fail", "no vault, but a sheet that does not load: still a failure")
    local notes = table.concat(rbroken.notes, "\n")
    has(notes, "not looked up", "the note says the tasks were not looked up")

    -- ===================================================================
    -- 6. features: a `feature` the catalog does not know is a warning; without a catalog nothing is said; a catalog
    -- that does not load is an error
    local function feature_sheet(root, name, feature)
      S.write(
        root .. "/TESTS/sheets/" .. name .. ".sheet.lua",
        ('return { id = %q, title = %q, task = "a/open-task", feature = %q, engine = "manual", manual = { "look" } }\n'):format(
          name,
          name,
          feature
        )
      )
    end
    local fr = S.new_repo()
    feature_sheet(fr, "known", "x.view")
    feature_sheet(fr, "typo", "x.veiw")
    local fcall = engine({ ["a/open-task"] = true }, {}, 10)
    local rno = S.check(run(fr, { call = fcall }), "K16")
    eq(#rno.findings, 0, "no catalog: no word about features")
    S.write(
      fr .. "/TESTS/sheets/features.lua",
      'return { { id = "x.view", title = "The view shows the rows" } }\n'
    )
    local rfeat = S.check(run(fr, { call = fcall }), "K16")
    eq(#rfeat.findings, 1, "one finding: the typo")
    eq(rfeat.findings[1].file, "TESTS/sheets/typo.sheet.lua", "on the sheet with the typo")
    eq(rfeat.findings[1].level, "warn", "a warning, not a failure")
    has(
      rfeat.findings[1].message,
      "feature x.veiw is not in TESTS/sheets/features.lua",
      "it names both"
    )
    ok(rfeat.status ~= "fail", "the check does not fail on a typo: " .. tostring(rfeat.status))
    S.write(fr .. "/TESTS/sheets/features.lua", "return { { id = 'x.view' } }\n")
    local rcat = S.check(run(fr, { call = fcall }), "K16")
    eq(rcat.status, "fail", "a catalog that does not load fails the check")
    eq(rcat.findings[1].file, "TESTS/sheets/features.lua", "on the catalog")
    has(rcat.findings[1].message, "[1].title is required", "naming the field")

    -- ===================================================================
    -- 7. a vault checkout behind origin/main (a shared one that no session pulls): what it lacks is looked up in
    -- the part of origin/main its areas need, written into the cache, the vault untouched; not behind: not at all
    local base = vim.fs.normalize(vim.fn.tempname()) .. "-k16o"
    local gv = base .. "/tasks-vault"
    vim.fn.mkdir(gv, "p")
    local function g(...)
      local args = { ... }
      local res = vim.system(vim.list_extend({ "git", "-C", gv }, args), { text = true }):wait()
      ok(res.code == 0, "git " .. table.concat(args, " ") .. ": " .. tostring(res.stderr))
      return vim.trim(res.stdout or "")
    end
    g("init", "-q")
    S.write(gv .. "/README.md", "vault\n")
    S.write(gv .. "/a/ROADMAP/tasks/old-task.md", "x\n")
    g("add", "-A")
    g("commit", "-q", "-m", "one")
    S.write(gv .. "/a/Backlog/FEATURES/2026-12-03_late-task.md", "x\n")
    S.write(gv .. "/a/ROADMAP/tasks/new-open.md", "x\n")
    S.write(gv .. "/big/ROADMAP/tasks/other.md", "x\n")
    g("add", "-A")
    g("commit", "-q", "-m", "two")
    g("update-ref", "refs/remotes/origin/main", "HEAD")
    g("reset", "-q", "--hard", "HEAD~1")

    -- the engine of a vault folder, read from its files: open = ROADMAP/tasks/<slug>.md, finished = Backlog/*/<date>_<slug>.md
    local asked_at = {}
    local function engine_at(folder)
      asked_at[#asked_at + 1] = folder
      return function(method, params)
        if method == "order" then
          local ids = {}
          for _, p in ipairs(vim.fn.glob(folder .. "/*/ROADMAP/tasks/*.md", false, true)) do
            p = vim.fs.normalize(p)
            ids[#ids + 1] = p:match("([^/]+)/ROADMAP/tasks/") .. "/" .. p:match("([^/]+)%.md$")
          end
          return { kind = "tasks.order", ids = ids }
        end
        local items = {}
        for _, p in
          ipairs(vim.fn.glob(folder .. "/" .. params.area .. "/Backlog/*/*.md", false, true))
        do
          local slug = vim.fs.normalize(p):match("/%d+%-%d+%-%d+_([^/]+)%.md$")
          if slug then
            items[#items + 1] = { id = params.area .. "/" .. slug }
          end
        end
        return { kind = "tasks.finished", items = items }
      end
    end
    local behind = S.new_repo()
    sheet(behind, "old", "a/old-task")
    sheet(behind, "late", "a/late-task")
    sheet(behind, "fresh", "a/new-open")
    sheet(behind, "gone", "a/gone-task")
    local here_call = engine({ ["a/old-task"] = true }, { a = {} }, 10)
    local snaps = base .. "/snapshots"
    local rbh = S.check(
      run(behind, { call = here_call, vault = gv, call_at = engine_at, snapshots = snaps }),
      "K16"
    )
    local files = {}
    for _, f in ipairs(rbh.findings) do
      files[#files + 1] = f.file
    end
    eq(files, { "TESTS/sheets/gone.sheet.lua" }, "only the task that is nowhere is missing")
    has(
      table.concat(rbh.notes, "\n"),
      "2 task(s) found only on origin/main",
      "the note says where the others were"
    )
    eq(#asked_at, 1, "the snapshot was asked")
    local snap = asked_at[1] or ""
    ok(vim.startswith(snap, snaps .. "/"), "the snapshot is in the cache: " .. snap)
    ok(vim.fn.filereadable(snap .. "/README.md") == 1, "with the files at the root")
    ok(vim.fn.isdirectory(snap .. "/big") == 0, "and no area that was not looked for")
    eq(g("status", "--porcelain"), "", "the vault checkout is untouched")
    ok(
      vim.fn.filereadable(gv .. "/a/ROADMAP/tasks/new-open.md") == 0,
      "its files stay as they were"
    )
    -- the same commit again: the snapshot is taken as it is
    run(behind, { call = here_call, vault = gv, call_at = engine_at, snapshots = snaps })
    eq(asked_at[2], snap, "the same snapshot the second time")
    -- another set of areas on the same commit: a snapshot of its own, the first one stays
    local vo = require("testing.sheet.vault_origin")
    local other = vo.snapshot(gv, { "big" }, { dir = snaps })
    ok(other ~= nil and other ~= snap, "a snapshot of its own for other areas")
    ok(vim.fn.filereadable((other or "") .. "/big/ROADMAP/tasks/other.md") == 1, "with that area")
    ok(vim.fn.isdirectory(snap) == 1, "the snapshot of the same commit stays")
    -- pulled: nothing is looked up there any more
    g("reset", "-q", "--hard", "origin/main")
    asked_at = {}
    local rpulled = S.check(
      run(behind, { call = here_call, vault = gv, call_at = engine_at, snapshots = snaps }),
      "K16"
    )
    eq(#asked_at, 0, "a checkout that has origin/main needs no snapshot")
    eq(
      #rpulled.findings,
      3,
      "the engine of the checkout alone decides (the fake knows only a/old-task)"
    )
    vim.fn.delete(base, "rf")
  end)
end
