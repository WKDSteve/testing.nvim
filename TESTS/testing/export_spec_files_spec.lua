-- TESTS/testing/export_spec_files_spec.lua -- `spec_files` of a repo document (capability `spec_files`): what is known
-- of each spec file. Green only after a whole green run of the file as it is now; a selection makes a file red, never
-- green; a file that never ran is not listed; `ts` is the start of the whole run.

---@diagnostic disable: need-check-nil, param-type-mismatch, duplicate-set-field

return function(H)
  local ok, eq = H.ok, H.eq
  local state = require("testing.state")
  local export = require("testing.export")
  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-specfiles"
  local T0 = 1793448000 -- 2026-10-31T12:00:00Z

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local serial = 0
  ---A project with these spec files, and its state.
  local function project(files)
    serial = serial + 1
    local root = tmp .. "/" .. serial .. "/p.nvim"
    write(root .. "/.testing.lua", "return { plugin = 'p', minit = false }\n")
    for _, file in ipairs(files) do
      write(root .. "/" .. file, "return function() end\n")
    end
    return state.new(root)
  end

  ---Merge a run: `cases` are { file, name, status, na? }; `whole` the files that ran without a restriction.
  local function run(st, cases, whole, at, over)
    local list, ran = {}, {}
    for i, c in ipairs(cases) do
      list[i] = {
        id = c[1] .. "::" .. c[2],
        file = c[1],
        name = c[2],
        status = c[3],
        na = c[4],
        duration_ms = 1,
      }
    end
    for _, file in ipairs(whole or {}) do
      ran[file] = true
    end
    return state.apply(
      st,
      { run = { id = "r" .. at }, cases = list }, ---@diagnostic disable-line: missing-fields
      vim.tbl_extend(
        "force",
        { ran_files = ran, time = at + 60, known_time = at, partial = whole == nil },
        over or {}
      )
    )
  end

  ---{ [file] = "status stale|proven ts" }
  local function seen(st)
    local out = {}
    for _, f in ipairs(state.file_states(st)) do
      out[f.file] = ("%s %s %s"):format(
        f.status,
        f.stale and "stale" or "proven",
        f.ts and tostring(f.ts - T0) or "-"
      )
    end
    return out
  end

  local A, B, C = "TESTS/a_spec.lua", "TESTS/b_spec.lua", "TESTS/c_spec.lua"

  -- ── a whole run proves a file; one that never ran is not listed ──
  do
    local st = project({ A, B, C })
    run(st, { { A, "one", "pass" }, { A, "two", "pass" }, { B, "one", "fail" } }, { A, B }, T0)
    eq(seen(st), { [A] = "pass proven 0", [B] = "fail proven 0" }, "a whole run")

    -- a selection: the time stays that of the whole run
    run(st, { { A, "one", "pass" } }, nil, T0 + 1000)
    eq(seen(st)[A], "pass proven 0", "a green selection changes nothing")
    run(st, { { A, "one", "error" } }, nil, T0 + 2000)
    eq(seen(st)[A], "error proven 0", "a red one shows at once")
    run(st, { { B, "one", "pass" } }, nil, T0 + 3000)
    eq(seen(st)[B], "pass stale 0", "green after a red whole run is not proven")
    run(st, { { B, "one", "pass" } }, { B }, T0 + 4000)
    eq(seen(st)[B], "pass proven 4000", "until the file ran as a whole")
  end

  -- ── only seen in selections ──
  do
    local st = project({ A, B })
    run(st, { { A, "one", "pass" }, { B, "one", "timeout" } }, nil, T0)
    eq(seen(st), { [B] = "timeout stale -" }, "green is no entry, red is listed without a time")
  end

  -- ── the file changed, or is gone ──
  do
    local st = project({ A, B })
    run(st, { { A, "one", "pass" }, { B, "one", "pass" } }, { A, B }, T0)
    write(st.root .. "/" .. A, "return function() end -- edited\n")
    os.remove(st.root .. "/" .. B)
    eq(seen(st), { [A] = "pass stale 0" }, "edited: stale; deleted: no entry")
  end

  -- ── the worst case counts, one that does not apply here does not ──
  do
    local D = "TESTS/d_spec.lua"
    local st = project({ A, B, C, D })
    run(st, {
      { A, "one", "pass" },
      { A, "two", "skip" },
      { B, "one", "pass" },
      { B, "two", "skip", "no tmux here" },
      { C, "one", "skip", "no tmux here" },
      { D, "one", "pass" },
      { D, "two", "xfail" },
    }, { A, B, C, D }, T0)
    eq(seen(st), {
      [A] = "skip proven 0",
      [B] = "pass proven 0",
      [C] = "skip proven 0",
      [D] = "xfail proven 0",
    }, "skip, n/a, xfail")
    run(st, { { B, "one", "pass" }, { B, "two", "fail", "no tmux here" } }, { B }, T0)
    eq(seen(st)[B], "fail proven 0", "a red case counts, n/a or not")
    st = project({ A })
    run(st, { { A, "one", "pass" } }, { A }, T0, { known_time = -1 })
    eq(seen(st)[A], "pass proven -", "a start nobody knows is not the end of the run")
  end

  -- ── a record of an older engine, and a state that lost cases ──
  do
    local st = project({ A, B })
    run(st, { { A, "one", "pass" }, { A, "two", "pass" }, { B, "one", "pass" } }, { A, B }, T0)
    local raw = vim.json.decode(vim.json.encode({
      v = state.VERSION,
      run = st.run,
      ts = st.ts,
      partial = false,
      files = st.files,
      cases = st.cases,
    }))
    local again = assert(state.validate(st.root, raw))
    eq(
      seen(again),
      { [A] = "pass proven 0", [B] = "pass proven 0" },
      "the record survives its file"
    )
    raw.files[B].ok, raw.files[B].cases, raw.files[B].started = nil, nil, nil
    table.remove(raw.cases, 1)
    again = assert(state.validate(st.root, raw))
    eq(seen(again), { [A] = "pass stale 0", [B] = "pass stale -" }, "a lost case, an older record")
    raw.files[B].ok, raw.files[B].cases, raw.files[B].started = "yes", 0.5, -1
    again = assert(state.validate(st.root, raw))
    eq(seen(again)[B], "pass stale -", "hostile fields are no proof")
  end

  -- ── the document ──
  do
    local fixture = dofile(
      vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
    )
    local base = fixture.base("specfiles")
    local fx = fixture.build(base)
    local restore = fixture.install()
    local function doc_of(dir, extra)
      local bundle, err = export.export(fixture.opts(fx, extra))
      ok(bundle ~= nil, "the export: " .. tostring(err))
      for _, f in ipairs(bundle.files) do
        if f.path:find("repos/" .. dir, 1, true) then
          return vim.json.decode(f.text)
        end
      end
    end
    local alpha = doc_of("alpha.nvim")
    ok(vim.tbl_contains(alpha.capabilities, "spec_files"), "the capability")
    eq(alpha.spec_files, {
      {
        file = "TESTS/a_spec.lua",
        status = "pass",
        stale = false,
        ts = "2026-10-31T10:58:20Z",
      },
      { file = "TESTS/b_spec.lua", status = "pass", stale = true, ts = vim.NIL },
    }, "by name")
    eq(alpha.spec_files_omitted, 0, "nothing left out")
    local rev = alpha.rev
    write(fx.alpha .. "/TESTS/a_spec.lua", "return function(H) end -- edited\n")
    alpha = doc_of("alpha.nvim")
    ok(alpha.spec_files[1].stale, "edited")
    ok(alpha.rev ~= rev, "a new rev, without a new result")

    local blind = doc_of("alpha.nvim", { no_local = true })
    eq({ blind.local_read, blind.spec_files_omitted }, { false, 0 }, "the workstation")
    eq(#blind.spec_files, 0, "lists nothing")

    -- too many: the red one stays
    local st = project({ A, B, C })
    run(st, { { A, "1", "pass" }, { B, "1", "pass" }, { C, "1", "fail" } }, { A, B, C }, T0)
    local max, path_max = export.MAX_SPEC_FILES, export.SPEC_PATH_MAX
    export.MAX_SPEC_FILES = 2
    local list, omitted = export.spec_files_of(st, st.root)
    eq({ #list, list[1].file, list[2].file, omitted }, { 2, A, C, 1 }, "the red file is kept")
    export.MAX_SPEC_FILES, export.SPEC_PATH_MAX = max, 5
    list, omitted = export.spec_files_of(st, st.root)
    eq({ #list, omitted }, { 0, 3 }, "a path that is too long is counted")
    export.SPEC_PATH_MAX = path_max
    restore()
    vim.fn.delete(base, "rf")
  end

  vim.fn.delete(tmp, "rf")
end
