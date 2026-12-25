-- TESTS/testing/export_findings_spec.lua -- the findings of an export folder (`findings/<fp>.json`) and the way back to
-- their tasks (`links.json`): only of released repositories, redacted, limited with the rest counted, gone with their
-- repository; one question to the vault per export with a time limit, none after a run of one repository; a task in an
-- area that is not released is counted, never named. The vault is a function here, never a real one.

---@diagnostic disable: duplicate-set-field, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local folder = require("testing.export.folder")
  local findings = require("testing.export.findings")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )
  local base = fixture.base("findings")
  local fx = fixture.build(base)
  local restore = fixture.install()
  local n_out = 0
  local function fresh()
    n_out = n_out + 1
    return ("%s/export-%d"):format(base, n_out)
  end
  local function write(out, extra)
    local warned = {}
    local o = fixture.opts(fx, vim.tbl_extend("force", { remote = false }, extra or {}))
    o.warn = function(m)
      warned[#warned + 1] = m
    end
    local res, err = folder.write(out, o)
    return res, err, warned
  end
  local function doc(out, path)
    return vim.json.decode(fixture.read(out .. "/" .. path))
  end
  local function files(out)
    local t = {}
    for name, kind in vim.fs.dir(out, { depth = 3 }) do
      if kind == "file" and name:match("^findings/") then
        t[#t + 1] = name
      end
    end
    table.sort(t)
    return t
  end
  local function repo_doc(out, dir)
    return doc(out, "repos/" .. export.deps.key(dir) .. ".json")
  end
  local function state_of(dir)
    return require("testing.history").dir(dir, { state_dir = fx.state }) .. "/last.json"
  end
  -- a result of `dir` with these red cases (`{ name, message }`)
  local function result(dir, cases)
    local out = {}
    for i, c in ipairs(cases) do
      out[i] = {
        id = "TESTS/x_spec.lua::" .. c[1],
        file = "TESTS/x_spec.lua",
        line = i,
        status = "fail",
        duration_ms = 1,
        name = c[1],
        message = c[2],
      }
    end
    fixture.write(
      state_of(dir),
      vim.json.encode({
        v = 1,
        run = "2026-10-31T11:45:00Z-cccc",
        ts = fixture.TS,
        partial = false,
        files = vim.empty_dict(),
        cases = out,
      })
    )
  end
  local beta_before = fixture.read(state_of(fx.beta))

  -- ── what a released repository gives: a file per finding, named by its document and the manifest ──
  do
    local out = fresh()
    local res, err = write(out)
    ok(res, "written: " .. vim.inspect(err))
    local fps = repo_doc(out, fx.beta).findings.fps
    eq(#fps, 4, "two red cases, a flaky one, a red pipeline")
    eq(files(out), vim.tbl_map(findings.path, fps), "exactly the files the repository names")
    local listed = {}
    for _, f in ipairs(doc(out, export.MANIFEST).files) do
      listed[f.path] = f.sha256
    end
    for _, path in ipairs(files(out)) do
      eq(listed[path], vim.fn.sha256(fixture.read(out .. "/" .. path)), path .. " in the manifest")
      eq(doc(out, path).schema, "testing-finding/1", path)
    end
    eq(repo_doc(out, fx.alpha).findings, { fps = {}, omitted = 0 }, "a green repository: none")
    eq(select(1, export.validate(doc(out, "links.json"))), true, "links.json fits the schema")
    local again = write(out)
    eq(again.written, 0, "an unchanged state: not one byte")
  end

  -- ── a repository that is not released gives no file, no name anywhere ──
  for class, areas in pairs({
    private = { ["alpha.nvim"] = "public", ["beta.nvim"] = "private", ["gamma.nvim"] = "internal" },
    unclassified = { ["alpha.nvim"] = "public", ["gamma.nvim"] = "internal" },
  }) do
    local out = fresh()
    ok(write(out), class .. ": written while beta is released")
    eq(#files(out), 4, class .. ": the positive control, its findings are there")
    local path = base .. "/config/" .. class .. ".json"
    fixture.write(path, fixture.areas(areas))
    local asked
    local res = write(out, {
      classes = { path = path },
      find_tasks = function(refs)
        asked = refs
      end,
    })
    ok(res, class .. ": written")
    eq(files(out), {}, class .. ": no file of it stays")
    eq(asked, nil, class .. ": the vault is not asked about it")
    for name, kind in vim.fs.dir(out, { depth = 3 }) do
      if kind == "file" then
        local text = fixture.read(out .. "/" .. name)
        ok(not text:find("beta", 1, true), ("%s: %s names it"):format(class, name))
        ok(
          not text:find(fixture.known_fp(), 1, true),
          ("%s: %s names a finding"):format(class, name)
        )
      end
    end
    -- the same after a run of another repository only
    local one = fresh()
    ok(write(one), class .. ": the folder before")
    ok(write(one, { classes = { path = path }, only = fx.alpha }), class .. ": alpha ran")
    eq(files(one), {}, class .. ": gone after a run of another repository too")
    eq(doc(one, "links.json").links, {}, class .. ": and so are its links")
  end

  -- ── the text: the home folder, the temp folder and the repository are redacted ──
  do
    local home = vim.fs.normalize(vim.uv.os_homedir())
    local temp = vim.fs.normalize(vim.uv.os_tmpdir())
    local user = vim.fs.basename(home)
    result(fx.beta, {
      { "home", "cannot open " .. home .. "/notes/a.txt" },
      {
        "temp",
        "cannot open " .. temp .. "/run-1/b.txt and " .. temp:gsub("/", "\\") .. "\\c.txt",
      },
      { "repo", fx.beta .. "/lua/x.lua:3: boom" },
      { "in the name " .. home .. "/z", "short" },
    })
    local out = fresh()
    ok(write(out), "written")
    local fps = repo_doc(out, fx.beta).findings.fps
    eq(#fps, 5, "the four red cases and the pipeline")
    local all = {}
    for _, path in ipairs(files(out)) do
      local text = fixture.read(out .. "/" .. path)
      for _, value in pairs(vim.json.decode(text)) do
        all[#all + 1] = vim.fs.normalize(tostring(value), { expand_env = false })
      end
      eq(
        export.leaks(vim.json.decode(text), { roots = { fx.root, temp } }),
        {},
        path .. ": no path"
      )
    end
    local text = table.concat(all, "\n")
    ok(#export.leaks({ x = "cannot open " .. home .. "/a" }) > 0, "the detector sees such a path")
    ok(not text:find(home, 1, true) and not text:find(temp, 1, true), "neither folder is in a file")
    ok(#user < 3 or not text:lower():find("/" .. user:lower() .. "/", 1, true), "nor the user name")
    has(text, "<REPO>/lua/x.lua:3: boom", "what is left is still useful")
  end

  -- ── a finding that still leaks after the redaction is left out and counted, the export goes on ──
  do
    local real = export.clean
    export.clean = function(s, ...)
      if s == "fail: a" then
        return "C:/Users/someone/x"
      end
      return real(s, ...)
    end
    result(fx.beta, { { "a", "red" }, { "b", "red" } })
    local out = fresh()
    local pass, res = pcall(write, out)
    export.clean = real
    ok(pass and res, "written: " .. tostring(res))
    local f = repo_doc(out, fx.beta).findings
    eq({ #f.fps, f.omitted }, { 2, 1 }, "the pipeline and b; a is counted")
  end

  -- ── the limits: number and bytes per repository, the rest is a number; the red pipeline stays ──
  do
    local many = {}
    for i = 1, findings.MAX + 7 do
      many[i] = { "case " .. i, "red" }
    end
    result(fx.beta, many)
    local out = fresh()
    local asked = {}
    ok(write(out, {
      find_tasks = function(refs)
        asked[#asked + 1] = #refs
        return { matches = {} }
      end,
    }))
    local f = repo_doc(out, fx.beta).findings
    eq({ #f.fps, f.omitted }, { findings.MAX, 8 }, "at most MAX, the rest counted")
    eq(#files(out), findings.MAX, "and no more files")
    local kinds = {}
    for _, path in ipairs(files(out)) do
      kinds[doc(out, path).kind] = true
    end
    ok(kinds["ci-run"], "the red pipeline is among them")
    eq(asked, { findings.MAX }, "one question, not one per finding")

    local big = {}
    for i = 1, 45 do
      big[i] = { "big " .. i, ("x y "):rep(1000) }
    end
    result(fx.beta, big)
    out = fresh()
    ok(write(out))
    f = repo_doc(out, fx.beta).findings
    local bytes = 0
    for _, path in ipairs(files(out)) do
      bytes = bytes + #fixture.read(out .. "/" .. path)
    end
    ok(bytes <= findings.MAX_BYTES, ("%d bytes"):format(bytes))
    ok(#f.fps > 10 and f.omitted > 0, "some stay, the rest is counted")
    eq(#f.fps + f.omitted, 46, "none is lost without a word")
  end
  fixture.write(state_of(fx.beta), beta_before)

  -- ── the way back: one question; a task in an area that is not released is a number ──
  local known = fixture.known_fp()
  local function link(out, fp)
    for _, e in ipairs(doc(out, "links.json").links) do
      if e.fp == fp then
        return e
      end
    end
  end
  do
    local out = fresh()
    ok(write(out))
    eq(doc(out, "links.json").answer, "vault", "the vault answered")
    eq(link(out, known), {
      fp = known,
      private = 1,
      tasks = {
        { id = "beta.nvim/an-older-one", location = "done", status = "done" },
        { id = "beta.nvim/the-parser-opens-the-file", location = "open", status = "doing" },
      },
    }, "two tasks by name, one as a number")
    local text = fixture.read(out .. "/links.json")
    ok(not text:find("customer", 1, true) and not text:find("secret", 1, true), "nothing of it")
    ok(not text:find("a title", 1, true), "no title")

    -- the vault does not answer: the export is written, the links before stay, the word says it
    for kind, want in pairs({ timeout = "timeout", other = "failed" }) do
      local res = write(out, {
        find_tasks = function()
          return nil, "C:/a/path the vault did not answer", kind
        end,
      })
      ok(res, kind .. ": written")
      eq(doc(out, "links.json").answer, want, kind)
      eq(#link(out, known).tasks, 2, kind .. ": the links before stay")
      ok(not fixture.read(out .. "/links.json"):find("C:/", 1, true), kind .. ": no error text")
    end
    local res = write(out, {
      find_tasks = function()
        error("boom")
      end,
    })
    ok(res, "a question that raises: written")
    eq(doc(out, "links.json").answer, "failed", "and said")
    write(out, { find_tasks = false })
    eq(doc(out, "links.json").answer, "no_vault", "no vault is named")

    -- a first export without a vault: every finding is without an entry (never asked), not "no task"
    local first = fresh()
    ok(write(first, { find_tasks = false }))
    eq(doc(first, "links.json").links, {}, "never asked: no entry")

    -- the area of the tasks became private since: the kept links do not name them any more
    local areas = base .. "/config/area-gone.json"
    fixture.write(
      areas,
      vim.json.encode({
        schema = 1,
        areas = {
          ["alpha.nvim"] = { class = "public", repo = "alpha.nvim" },
          code = { class = "internal", repo = "beta.nvim" },
          ["gamma.nvim"] = { class = "internal", repo = "gamma.nvim" },
        },
      })
    )
    ok(write(out, { find_tasks = false, classes = { path = areas } }))
    eq(link(out, known), { fp = known, private = 3, tasks = {} }, "counted, not named")
  end

  -- ── after a run of one repository: the vault is not asked, its findings are new, the others' stay ──
  do
    local out = fresh()
    ok(write(out))
    local before = files(out)
    result(fx.beta, { { "parser::another", "red" } })
    local asked = 0
    local res = write(out, {
      only = fx.beta,
      find_tasks = function()
        asked = asked + 1
      end,
    })
    ok(res, "written")
    eq(asked, 0, "the vault is not asked")
    eq(doc(out, "links.json").answer, "vault", "the word of the last whole export stays")
    eq(link(out, known), nil, "the finding is gone, its link too")
    local fps = repo_doc(out, fx.beta).findings.fps
    eq(files(out), vim.tbl_map(findings.path, fps), "exactly the new findings")
    ok(not vim.deep_equal(files(out), before), "not those of the run before")
    fixture.write(state_of(fx.beta), beta_before)

    -- another repository ran: beta's findings stay byte for byte
    out = fresh()
    ok(write(out))
    local text = fixture.read(out .. "/" .. findings.path(known))
    ok(write(out, { only = fx.alpha }))
    eq(fixture.read(out .. "/" .. findings.path(known)), text, "beta's finding stays")
    eq(#link(out, known).tasks, 2, "and its tasks")
    eq(write(out, { only = fx.alpha }).written, 0, "nothing new: not one file is written")

    -- the first finding of a folder that had none comes with a run of one repository: nobody was asked about it
    fixture.write(state_of(fx.beta), "{}")
    out = fresh()
    local ci = state_of(fx.beta):gsub("last%.json$", "ci.json")
    local ci_before = fixture.read(ci)
    fixture.write(ci, "{}")
    ok(write(out))
    eq(doc(out, "links.json").answer, "nothing", "no finding, no question")
    fixture.write(state_of(fx.beta), beta_before)
    ok(write(out, { only = fx.beta }))
    eq(doc(out, "links.json").answer, "not_asked", "not asked yet")
    eq(doc(out, "links.json").links, {}, "and no entry")
    fixture.write(ci, ci_before)

    -- git does not answer for beta: its entry stays, with its findings
    local real = export.deps.unreadable
    export.deps.unreadable = function(dir)
      if dir == fx.beta then
        return true, export.NO_ANSWER
      end
      return real(dir)
    end
    local held = files(out)
    fixture.write(state_of(fx.beta), "{}")
    local kept = write(out)
    fixture.write(state_of(fx.beta), beta_before)
    export.deps.unreadable = real
    ok(kept, "written")
    ok(#held > 0, "beta has findings")
    eq(files(out), held, "the findings of a repository git gave no answer for stay")
  end

  -- ── files in the way and the rest of a crashed write ──
  do
    local out = fresh()
    ok(write(out, { exclude = { "beta.nvim" } }))
    fixture.write(out .. "/" .. findings.path(known), "someone else's")
    local res, err = write(out)
    ok(res, "a finding in the way does not stop the export: " .. vim.inspect(err))
    eq(fixture.read(out .. "/" .. findings.path(known)), "someone else's", "it is not touched")
    local f = repo_doc(out, fx.beta).findings
    eq({ #f.fps, f.omitted }, { 3, 1 }, "that finding is left out and counted")
    has(table.concat(res.warnings, "\n"), findings.path(known), "and named")

    local tmp = out .. "/.tmp-999999-abcdef12"
    fixture.write(tmp .. "/new/" .. findings.path(known), "{}")
    fixture.write(tmp .. "/old/links.json", "{}")
    local alive = folder.deps.alive
    folder.deps.alive = function()
      return false
    end
    res, err = write(out)
    folder.deps.alive = alive
    ok(res, "the rest of a crashed write is its own: " .. vim.inspect(err))
    eq(vim.uv.fs_stat(tmp), nil, "and goes")

    local blocked = fresh()
    ok(write(blocked))
    fixture.write(blocked .. "/findings/readme.md", "mine")
    ok(write(blocked), "a file of another shape is no concern of the export")
    eq(fixture.read(blocked .. "/findings/readme.md"), "mine", "it stays")
  end

  -- ── the workstation: no local result is read, so the findings are unknown, not none ──
  do
    local out = fresh()
    ok(write(out, { no_local = true }))
    eq(repo_doc(out, fx.beta).findings, vim.NIL, "null")
    eq(files(out), {}, "no file")
    eq(doc(out, "links.json").answer, "nothing", "nothing to ask")
  end

  -- ── the document of one repository alone says nothing about files it does not have ──
  eq(export.repo(fx.beta, fixture.opts(fx, { remote = false })).findings, nil, "testing call repo")

  -- ── the vault of the command line: only outside a CI and outside the processes of a suite ──
  do
    local function from(env)
      return findings.vault_from_env(function(name)
        return env[name]
      end)
    end
    eq(from({ TASKS_VAULT = "/v" }), "/v", "TASKS_VAULT")
    eq(from({}), nil, "unset")
    eq(from({ TASKS_VAULT = "" }), nil, "empty")
    eq(from({ TASKS_VAULT = "/v", CI = "true" }), nil, "never under a CI")
    eq(from({ TASKS_VAULT = "/v", TESTING_QUEUE = "off" }), nil, "never in a suite's processes")
    eq(findings.finder(nil), nil, "no vault, no question")
    local tasks = require("testing.sheet.tasks")
    local locate, caller = tasks.locate, tasks.caller
    local seen
    tasks.locate = function()
      return "/cli"
    end
    tasks.caller = function(cli, vault, o)
      return function(method, params)
        seen = { cli, vault, o.timeout_ms, method, params }
        return { matches = {} }
      end
    end
    findings.finder("/v")({ "testing-finding:0" })
    tasks.locate, tasks.caller = locate, caller
    eq(
      seen,
      { "/cli", "/v", findings.VAULT_TIMEOUT_MS, "find", { refs = { "testing-finding:0" } } },
      "one call with the time limit of an export"
    )
  end

  restore()
  vim.fn.delete(base, "rf")
end
