-- TESTS/testing/export_update_spec.lua -- the export after a run of one repository (testing.export.update): only its
-- entry is made anew, the documents of the others stay byte for byte, the result is what a whole export says; two runs
-- keep both entries; a repository git does not answer for keeps its entry; a folder that does not fit is exported whole.

---@diagnostic disable: duplicate-set-field, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local folder = require("testing.export.folder")
  local stats = require("testing.stats")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )
  local base = fixture.base("update")
  local fx = fixture.build(base)
  local out = base .. "/export-update"
  local restore = fixture.install()

  local warned, whole = {}, 0
  local real_export = export.export
  export.export = function(o)
    whole = whole + 1
    return real_export(o)
  end
  ---@param extra? table
  local function write(extra)
    warned, whole = {}, 0
    local o = fixture.opts(fx, vim.tbl_extend("force", { remote = false }, extra or {}))
    o.warn = function(m)
      warned[#warned + 1] = m
    end
    local res, err = folder.write((extra or {}).out or out, o)
    ok(res ~= nil, "written: " .. vim.inspect(err))
    return res
  end
  local function doc(path, dir)
    return export.read(fixture.read((dir or out) .. "/" .. path) or "")
  end
  local function files(dir)
    local t = {}
    for _, f in ipairs(doc(export.MANIFEST, dir).files) do
      t[f.path] = fixture.read((dir or out) .. "/" .. f.path)
      eq(vim.fn.sha256(t[f.path]), f.sha256, "the manifest matches " .. f.path)
    end
    return t
  end
  local function key(dir)
    return export.deps.key(dir)
  end
  local function entry(dir)
    return "repos/" .. key(dir) .. ".json"
  end
  -- a new local run of a repository: its ci.json
  local function ran(dir, time)
    fixture.write(
      require("testing.history").dir(dir, { state_dir = fx.state }) .. "/ci.json",
      vim.json.encode({ schema = "testing-ci/1", verdict = "green", profile = "full", time = time })
    )
  end
  local function time_of(dir)
    for _, r in ipairs(doc("fleet.json").repos) do
      if r.key == key(dir) then
        return r.ci_local ~= vim.NIL and r.ci_local.time or nil
      end
    end
    return "no row"
  end

  -- no folder yet: a run of one repository writes them all
  write({ only = fx.alpha })
  eq(whole, 1, "first: a whole export")
  local first = files()
  eq(vim.tbl_count(first), 4, "first: the fleet and three repositories")

  -- nothing changed: not one byte is touched, and no temporary folder is complained about
  local res = write({ only = fx.alpha })
  eq(whole, 0, "unchanged: no whole export")
  eq({ res.written, res.unchanged }, { 0, 5 }, "unchanged: nothing is written")
  eq(res.warnings, {}, "unchanged: no warning")

  -- alpha and beta ran; the export of alpha takes only alpha
  ran(fx.alpha, "2026-10-31T11:50:00Z")
  ran(fx.beta, "2026-10-31T11:51:00Z")
  res = write({ only = fx.alpha })
  eq(whole, 0, "alpha: no whole export")
  eq(res.written, 3, "alpha: its document, the fleet, the manifest")
  local after = files()
  ok(after[entry(fx.alpha)] ~= first[entry(fx.alpha)], "alpha: its document is new")
  eq(after[entry(fx.beta)], first[entry(fx.beta)], "alpha: beta's document is not touched")
  eq(time_of(fx.alpha), "2026-10-31T11:50:00Z", "alpha: its row is new")
  eq(time_of(fx.beta), "2026-10-31T11:40:00Z", "alpha: beta's row is the one before")
  eq(select(1, export.validate(doc("fleet.json"))), true, "alpha: the fleet fits the schema")

  -- then beta: alpha's entry of the run before is still there, and the folder says what a whole export says
  write({ only = fx.beta })
  eq(time_of(fx.alpha), "2026-10-31T11:50:00Z", "beta: alpha's entry is kept")
  eq(time_of(fx.beta), "2026-10-31T11:51:00Z", "beta: and beta's is new")
  local other = base .. "/export-whole"
  write({ out = other })
  local a, b = files(), files(other)
  eq(a[entry(fx.alpha)], b[entry(fx.alpha)], "same as a whole export: alpha")
  eq(a[entry(fx.beta)], b[entry(fx.beta)], "same as a whole export: beta")
  local fa, fb = doc("fleet.json"), doc("fleet.json", other)
  -- only the fleet's rev is another (it follows from the one before)
  fa.rev, fa.digest, fb.rev, fb.digest = nil, nil, nil, nil
  eq(fa, fb, "same as a whole export: the content of the fleet")

  -- two runs that end together: the second reads the folder only once it holds the lock, so it sees the first's entry
  ran(fx.alpha, "2026-10-31T11:52:00Z")
  ran(fx.beta, "2026-10-31T11:53:00Z")
  local statelock = require("testing.statelock")
  local with = statelock.with
  statelock.with = function(path, fn, lopts)
    statelock.with = with
    write({ only = fx.beta }) -- the other run, while this one waits
    return with(path, fn, lopts)
  end
  write({ only = fx.alpha })
  statelock.with = with
  eq(time_of(fx.alpha), "2026-10-31T11:52:00Z", "together: the entry of the one")
  eq(time_of(fx.beta), "2026-10-31T11:53:00Z", "together: and that of the other")
  files()

  -- git does not answer for a repository: its entry stays, after its own run and in a whole export
  fixture.write(fx.beta .. "/.git/HEAD", "ref: refs/heads/main\n")
  local unreadable = export.deps.unreadable
  export.deps.unreadable = function(dir)
    if dir == fx.beta then
      return true, export.NO_ANSWER
    end
    return false
  end
  local identity = export.deps.identity
  export.deps.identity = function()
    return "id"
  end
  ran(fx.beta, "2026-10-31T11:54:00Z")
  local before = files()
  write({ only = fx.beta })
  eq(whole, 0, "timeout: no whole export")
  eq(files(), before, "timeout: the folder is as it was")
  has(table.concat(warned, "\n"), "its entry stays", "timeout: and it is said")
  res = write()
  eq(#doc("fleet.json").repos, 3, "timeout, whole export: no repository is missing")
  eq(
    files()[entry(fx.beta)],
    before[entry(fx.beta)],
    "timeout, whole export: beta's document stays"
  )
  eq(time_of(fx.beta), "2026-10-31T11:53:00Z", "timeout, whole export: and its row")
  eq(res.removed, 0, "timeout, whole export: nothing is removed")
  has(table.concat(warned, "\n"), "beta.nvim: git did not answer", "timeout, whole export: said")
  -- git refuses the repository: that is no timeout, a whole export leaves it out as before
  export.deps.unreadable = function(dir)
    return dir == fx.beta, "refused"
  end
  write()
  eq(#doc("fleet.json").repos, 2, "refused by git: left out")
  export.deps.unreadable, export.deps.identity = unreadable, identity
  vim.fn.delete(fx.beta .. "/.git", "rf")

  -- beta is not in the folder now: its next run exports the whole
  write({ only = fx.beta })
  eq(whole, 1, "a repository the folder does not hold: a whole export")
  eq(#doc("fleet.json").repos, 3, "... and it is back")

  -- a run of a repository that is not exported changes nothing
  res = write({ only = fx.vault })
  eq({ whole, res.written }, { 0, 0 }, "a vault's run: nothing changes")

  -- a document that is not the one the manifest lists: a whole export puts it right
  local tampered = out .. "/" .. entry(fx.beta)
  fixture.write(tampered, fixture.read(tampered) .. "\n") -- still a document that reads
  write({ only = fx.alpha })
  eq(whole, 1, "a changed file: a whole export")
  files()

  -- fail-closed: a repository that is no longer released leaves the folder with the next run of any other
  fixture.write(
    fx.areas,
    fixture.areas({
      ["alpha.nvim"] = "public",
      ["beta.nvim"] = "private",
      ["gamma.nvim"] = "internal",
    })
  )
  res = write({ only = fx.alpha })
  eq({ whole, res.removed }, { 1, 1 }, "private now: a whole export removes it")
  eq(vim.uv.fs_stat(out .. "/" .. entry(fx.beta)), nil, "private now: its document is gone")

  export.export = real_export
  restore()

  -- the pushes of a checkout come from its reflog file, as `git reflog` gives them
  local repo = base .. "/reflog"
  local log = repo .. "/.git/logs/refs/remotes/origin/main"
  local o1, o2 = string.rep("a", 40), string.rep("b", 40)
  fixture.write(
    log,
    ("%s %s A B <a@b.c> 1700000000 +0100\tupdate by push\n"):format(o1, o1)
      .. ("%s %s A B <a@b.c> 1700000050 +0100\tfetch: fast-forward\n"):format(o1, o1)
      .. ("%s %s A > B <a@b.c> 1700000100 -0330\tupdate by push\n"):format(o1, o2)
  )
  eq(
    stats.push_entries(repo),
    { { ts = 1700000100, sha = o2 }, { ts = 1700000000, sha = o1 } },
    "reflog: the pushes, newest first"
  )
  eq(stats.pushes(repo), { 1700000100, 1700000000 }, "reflog: their times")
  vim.fn.delete(base, "rf")
end
