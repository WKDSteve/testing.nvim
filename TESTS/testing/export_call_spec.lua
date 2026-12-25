-- TESTS/testing/export_call_spec.lua -- `testing call fleet|repo`: the dispatcher of `testing-export/1` on the
-- command line (argv, one line of JSON on stdout, the exit codes 0/2/3), the CI adapter through its own fakes (no
-- network), what happens when the adapter fails, and the real key and head of a repository (no fakes).

---@diagnostic disable: duplicate-set-field, missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local cli = require("testing.cli")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )

  local base = fixture.base("call")
  local fx = fixture.build(base)

  -- `extra`: more services of the entry (`env`, `stdin`), as a hub's child gets them
  local function call(args, install, config, extra)
    local out, err = {}, {}
    local restore = fixture.install(install)
    if install and install.after then
      install.after()
    end
    -- the data classes of the fixture's "device" (never the real areas.json of this machine)
    local saved_env = vim.env.TASKS_DESKTOP_CONFIG_DIR
    vim.env.TASKS_DESKTOP_CONFIG_DIR = config or vim.fs.dirname(fx.areas)
    local pass, code = pcall(
      cli.main,
      vim.list_extend({ "call" }, args),
      vim.tbl_extend("force", {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
        state_dir = fx.state,
      }, extra or {})
    )
    vim.env.TASKS_DESKTOP_CONFIG_DIR = saved_env
    restore()
    if not pass then
      error(code, 0)
    end
    local doc
    if #out == 1 then
      local okd, d = pcall(vim.json.decode, out[1])
      doc = okd and d or nil
    end
    return { code = code, out = out, err = table.concat(err, "\n"), doc = doc }
  end

  -- ── fleet, local form (the default) ──
  do
    local r = call({ "fleet", "--repos-root=" .. fx.root })
    eq(r.code, 0, "exit 0: " .. r.err)
    eq(#r.out, 1, "one line on stdout")
    eq(r.doc.kind, "fleet", "kind")
    eq(r.doc.form, "local", "the local form by default")
    eq(r.doc.root, fx.root, "with the repos root")
    local names = {}
    for _, row in ipairs(r.doc.repos) do
      names[#names + 1] = row.name
      eq(row.root, fx.root .. "/" .. row.name, row.name .. ": its root")
      eq(row.ci_remote, vim.NIL, row.name .. ": the CI adapter is not asked without --remote")
    end
    eq(names, { "alpha.nvim", "beta.nvim", "gamma.nvim" }, "the index: sorted, the vault left out")
    eq(r.doc.excluded, 1, "the vault is counted, not named")
    eq(r.doc.remote, { asked = false, error = vim.NIL }, "not asked")
    local valid, problems = export.validate(r.out[1])
    ok(valid, "valid: " .. table.concat(problems, "; "))
    eq(r.out[1]:find("\n"), nil, "compact: one line")
  end

  -- ── fleet, export form, with the CI adapter: the same document as the Lua API gives ──
  do
    local r = call({ "fleet", "--repos-root", fx.root, "--export", "--remote" })
    eq(r.code, 0, "exit 0: " .. r.err)
    eq(r.doc.form, "export", "the export form")
    eq(r.out[1]:find('"root"', 1, true), nil, "no root")
    local restore = fixture.install()
    -- the child reads no metrics file (TESTING_METRICS=off), so neither does the document it is compared with
    local doc = export.fleet(fixture.opts(fx, { metrics_file = false }))
    restore()
    eq(r.out[1], export.encode(doc), "the bytes of testing.export.fleet")
    eq(r.doc.repos[1].ci_remote.state, "success", "alpha: the adapter's record")
    eq(r.doc.repos[2].ci_remote.os.windows.state, "failure", "beta: red on windows")
    eq(r.doc.repos[2].ci_remote.os.macos, vim.NIL, "beta: no job for macos is null")
    eq(r.doc.repos[3].ci_remote.state, "no_github", "gamma: no origin")
    eq(r.doc.remote, { asked = true, error = vim.NIL }, "asked, no error")
  end

  -- ── repo ──
  do
    local r = call({ "repo", fx.beta, "--export", "--remote" })
    eq(r.code, 0, "exit 0: " .. r.err)
    eq(r.doc.kind, "repo", "kind")
    eq(r.doc.cases_red, 2, "the red cases")
    eq(r.doc.cases[1].status, "fail", "by file and line: the fail first")
    eq(r.doc.cases[2].status, "timeout", "then the timeout")
    eq(r.doc.repo.counts, { fail = 2, flaky = 1 }, "counts")
    eq(r.doc.repo["local"].stale, 1, "the file that is gone is stale")
    local valid, problems = export.validate(r.out[1])
    ok(valid, "valid: " .. table.concat(problems, "; "))
    local l = call({ "repo", fx.gamma })
    eq(l.code, 0, "a repository without any result: exit 0")
    eq(l.doc.repo["local"], vim.NIL, "local is null (unknown), not zero")
    eq(l.doc.repo.counts, vim.NIL, "counts too")
    eq(l.doc.cases, {}, "no red case")
    eq(l.doc.root, fx.gamma, "the local form names the root")
  end

  -- ── the CI adapter fails: the document is still there, the failure said, the token never ──
  do
    local r = call(
      { "fleet", "--repos-root=" .. fx.root, "--export", "--remote" },
      { remote_fail = "proxy said: Authorization: Bearer fixture-token refused at " .. fx.root }
    )
    eq(r.code, 0, "exit 0: the adapter is a source, not the verdict")
    eq(
      r.doc.repos[1].ci_remote.state,
      "unknown",
      "a repository that could not be fetched is unknown"
    )
    eq(r.out[1]:find("fixture-token", 1, true), nil, "the token is in no document")
    local saved = export.deps.remote
    export.deps.remote = function()
      error("boom in " .. fx.root .. "/alpha.nvim")
    end
    local r2 = call({ "fleet", "--repos-root=" .. fx.root, "--export", "--remote" })
    export.deps.remote = saved
    eq(r2.code, 0, "an adapter that raises: still exit 0")
    eq(r2.doc.remote.asked, true, "asked")
    has(r2.doc.remote.error, "the CI adapter failed: ", "the failure is said")
    eq(r2.doc.remote.error:find(fx.root, 1, true), nil, "redacted")
    eq(
      r2.doc.repos[1].ci_remote.state,
      "unknown",
      "asked, no record: unknown, not null (null is not asked)"
    )
    eq(r2.doc.repos[1].ci_remote.note, export.NO_RECORD, "and the note says so")
    eq(r2.doc.repos[1].ci_remote.run, vim.NIL, "no run")
    local valid, problems = export.validate(r2.out[1])
    ok(valid, "asked, no record: valid: " .. table.concat(problems, "; "))
    -- a bare token of the environment (not a NAME=value pair) in an error of the adapter: never in a document
    local secret = "ghp_" .. string.rep("Zq9", 12)
    local saved_env = vim.env[require("testing.ci.remote").TOKEN_ENV]
    vim.env[require("testing.ci.remote").TOKEN_ENV] = secret
    export.deps.remote = function()
      error("token " .. secret .. " refused")
    end
    local r3 = call({ "fleet", "--repos-root=" .. fx.root, "--export", "--remote" })
    export.deps.remote = saved
    vim.env[require("testing.ci.remote").TOKEN_ENV] = saved_env
    eq(r3.code, 0, "an adapter that names the token: exit 0")
    eq(r3.out[1]:find(secret, 1, true), nil, "the bare token is in no document")
    has(r3.doc.remote.error, "token <ENV> refused", "it is <ENV>")
  end

  -- ── usage: exit 2 ──
  do
    local cases = {
      { { "nope" }, "unknown method" },
      { { "fleet", "--bogus" }, "unknown argument" },
      { { "fleet", base .. "/does-not-exist" }, "is not a directory" },
      { { "fleet", "--repos-root=" .. base .. "/does-not-exist" }, "is not a directory" },
      { { "fleet", "--include=../x" }, "is not a directory name" },
      { { "fleet", "--state-dir" }, "needs a value" },
      { { "repo", fx.alpha, fx.beta }, "one directory" },
      { { "repo", "--repos-root=" .. fx.root }, "an option of fleet" },
    }
    for _, c in ipairs(cases) do
      local r = call(c[1])
      eq(r.code, 2, table.concat(c[1], " ") .. ": exit 2")
      has(r.err, c[2], table.concat(c[1], " ") .. ": the reason")
      eq(#r.out, 0, table.concat(c[1], " ") .. ": nothing on stdout")
    end
    local h = call({})
    eq(h.code, 0, "no method: the usage, exit 0")
    has(h.out[1], "testing call fleet", "the usage")
    eq(call({ "fleet", "--help" }).code, 0, "--help")
  end

  -- ── a document that would leak: exit 3, nothing on stdout ──
  do
    local saved = export.clean
    export.clean = function(s)
      return type(s) == "string" and s or nil
    end
    local r = call({ "repo", fx.beta, "--export" })
    export.clean = saved
    eq(r.code, 3, "exit 3")
    has(r.err, "would leak", "the reason")
    eq(#r.out, 0, "nothing on stdout")
    -- the fleet document is checked too: a branch named after a path of this machine (no repo document involved)
    local saved_head = export.deps.head
    export.clean = function(s)
      return type(s) == "string" and s or nil
    end
    local rf = call({ "fleet", "--repos-root=" .. fx.root, "--export" }, {
      after = function()
        export.deps.head = function(dir)
          return { sha = string.rep("3", 40), branch = dir .. "/branch", dirty = false }
        end
      end,
    })
    export.clean = saved
    export.deps.head = saved_head
    eq(rf.code, 3, "a fleet that would leak: exit 3")
    has(rf.err, "the fleet document would leak", "the fleet document is refused")
    has(rf.err, "$.repos[0].head.branch", "and where")
    eq(#rf.out, 0, "nothing on stdout")
  end

  -- ── the real key and head (no fakes) ──
  do
    local dir = base .. "/real.nvim"
    fixture.write(dir .. "/a.txt", "a\n")
    local function git(...)
      local res = vim
        .system({
          "git",
          "-c",
          "user.name=t",
          "-c",
          "user.email=t@example.invalid",
          "-c",
          "commit.gpgsign=false",
          "-c",
          "init.defaultBranch=main",
          ...,
        }, { cwd = dir, text = true })
        :wait(30000)
      ok(res.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(res.stderr))
    end
    git("init", "-q")
    git("add", "-A")
    git("commit", "-q", "-m", "init")
    local doc = export.repo(dir, { form = "local", state_dir = fx.state })
    ok(doc.repo.key:match("^real%.nvim%-%x%x%x%x%x%x%x%x%x%x%x%x$"), "<basename>-<12 hex>")
    -- the same repository below another folder (a second clone): the same key, nothing of the path in it
    local other = base .. "/elsewhere/real.nvim"
    vim.fn.mkdir(vim.fs.dirname(other), "p")
    local cl = vim.system({ "git", "clone", "-q", dir, other }, { text = true }):wait(30000)
    ok(cl.code == 0, "git clone: " .. tostring(cl.stderr))
    local cdoc = export.repo(other, { form = "local", state_dir = fx.state })
    eq(cdoc.repo.key, doc.repo.key, "a clone in another folder has the same key")
    ok(
      doc.repo.key ~= vim.fs.basename(require("testing.history").dir(dir, { state_dir = fx.state })),
      "the key is not the state directory's name (that one hashes the absolute path)"
    )
    eq(
      doc.repo.key,
      export.repo_key(dir, export.deps.identity(dir)),
      "the key is the basename and the root commit"
    )
    eq(#export.deps.identity(dir), 40, "the identity is the root commit")
    ok(doc.repo.head ~= vim.NIL and #doc.repo.head.sha == 40, "the head commit")
    eq(doc.repo.head.branch, "main", "the branch")
    eq(doc.repo.head.dirty, false, "a clean tree is dirty = false, not unknown")
    fixture.write(dir .. "/a.txt", "b\n")
    local doc2 = export.repo(dir, { form = "local", state_dir = fx.state })
    eq(doc2.repo.head.dirty, true, "a change makes it dirty")
    local plain = export.repo(fx.gamma, { form = "local", state_dir = fx.state })
    if vim.system({ "git", "-C", fx.gamma, "rev-parse", "HEAD" }):wait().code == 0 then
      print("n/a  the temporary directory is inside a git checkout: no head = null to see")
    else
      eq(plain.repo.head, vim.NIL, "not a checkout: head is null")
    end
  end

  -- ── the data classes: the export form releases what testing export --out releases, the local form all ──
  do
    local cfg = base .. "/classes-call"
    fixture.write(
      cfg .. "/areas.json",
      fixture.areas({ ["alpha.nvim"] = "public", ["beta.nvim"] = "private" })
    )
    local f = call({ "fleet", "--repos-root=" .. fx.root, "--export" }, nil, cfg)
    eq(f.code, 0, "fleet --export: exit 0: " .. f.err)
    local names = {}
    for _, row in ipairs(f.doc.repos) do
      names[#names + 1] = row.name
    end
    eq(names, { "alpha.nvim" }, "fleet --export: only the released repository")
    eq(
      f.doc.excluded_by,
      { selection = 1, private = 1, unclassified = 1 },
      "fleet --export: by reason"
    )
    eq(f.doc.classes.checked, true, "fleet --export: checked")
    eq(f.out[1]:find("beta.nvim", 1, true), nil, "fleet --export: beta is not named")
    eq(f.out[1]:find("gamma.nvim", 1, true), nil, "fleet --export: gamma is not named")

    local p = call({ "repo", fx.beta, "--export" }, nil, cfg)
    eq(p.code, 2, "repo --export of a private repository: exit 2")
    eq(#p.out, 0, "repo --export of a private repository: nothing on stdout")
    has(p.err, "(private)", "repo --export of a private repository: says why")
    local u = call({ "repo", fx.gamma, "--export" }, nil, cfg)
    eq(u.code, 2, "repo --export of an unclassified repository: exit 2")
    eq(#u.out, 0, "repo --export of an unclassified repository: nothing on stdout")
    has(u.err, "(unclassified)", "repo --export of an unclassified repository: says why")
    local a = call({ "repo", fx.alpha, "--export" }, nil, cfg)
    eq(a.code, 0, "repo --export of a public repository: exit 0: " .. a.err)
    -- the refusal names neither the repository nor a path of this machine
    for _, r in ipairs({ p, u }) do
      eq(r.err:find("beta", 1, true), nil, "the refusal does not name beta")
      eq(r.err:find("gamma", 1, true), nil, "the refusal does not name gamma")
      eq(r.err:find(fx.root, 1, true), nil, "the refusal names no path")
    end

    -- the CI adapter is never asked about a repository that is not released (no request about a private one)
    local asked = {}
    local saved_remote = export.deps.remote
    export.deps.remote = function(list)
      for _, item in ipairs(list) do
        asked[#asked + 1] = vim.fs.basename(item.dir)
      end
      return {}, {}
    end
    local fr = call({ "fleet", "--repos-root=" .. fx.root, "--export", "--remote" }, nil, cfg)
    local pr = call({ "repo", fx.beta, "--export", "--remote" }, nil, cfg)
    export.deps.remote = saved_remote
    eq(fr.code, 0, "fleet --export --remote: exit 0: " .. fr.err)
    eq(pr.code, 2, "repo --export --remote of a private repository: exit 2")
    eq(asked, { "alpha.nvim" }, "the adapter is asked about the released repository only")

    local none = base .. "/classes-none"
    vim.fn.mkdir(none, "p")
    local n = call({ "fleet", "--repos-root=" .. fx.root, "--export" }, nil, none)
    eq(n.code, 0, "no areas.json: fleet --export: exit 0")
    eq(n.doc.repos, {}, "no areas.json: fleet --export: no repository")
    eq(n.doc.excluded_by.unclassified, 3, "no areas.json: all unclassified")
    has(n.err, "note: no areas.json", "no areas.json: fleet --export says why on stderr")
    local nr = call({ "repo", fx.alpha, "--export" }, nil, none)
    eq(nr.code, 2, "no areas.json: repo --export: exit 2")
    has(nr.err, "no areas.json", "no areas.json: repo --export: says why")

    local l = call({ "repo", fx.beta }, nil, cfg)
    eq(l.code, 0, "the local form of a private repository: exit 0 (it stays on this machine)")
    eq(
      #call({ "fleet", "--repos-root=" .. fx.root }, nil, none).doc.repos,
      3,
      "the local form: all"
    )
  end

  -- ── the hub's way: `hello`, then the request on stdin, the root in $TESTING_REPOS_ROOT ──
  do
    local none = base .. "/hub-no-areas"
    vim.fn.mkdir(none, "p")
    -- what a hub's child gets: the root in its environment, the request on stdin, no areas.json of its own
    local function hub(method, request, env)
      return call({ method, "--params=-" }, nil, none, {
        env = env or { TESTING_REPOS_ROOT = fx.root },
        stdin = function()
          return request
        end,
      })
    end

    local h = call({ "hello" })
    eq(h.code, 0, "hello: exit 0: " .. h.err)
    eq(#h.out, 1, "hello: one line")
    eq(h.doc.kind, "hello", "hello: kind")
    eq(
      h.doc.schema,
      "testing-export/1",
      "hello: the head names the contract as every document does"
    )
    eq(h.doc.schemas, { 1 }, "hello: the versions as numbers")
    eq(h.doc.capabilities, export.HELLO_CAPABILITIES, "hello: what this engine answers")
    for _, need in ipairs({ "fleet", "repo", "finding", "hello", "params" }) do
      ok(vim.tbl_contains(h.doc.capabilities, need), "hello names " .. need)
    end
    eq(type(h.doc.engine.version), "string", "hello: the engine's build")
    eq(h.doc.form, nil, "hello: no form, it describes no state")
    local valid, problems = export.validate(h.out[1])
    ok(valid, "hello is valid: " .. table.concat(problems, "; "))
    local golden = fixture.read(fixture.HELLO_GOLDEN)
    ok(golden and not golden:find("\r", 1, true), "the golden hello is there, LF only")
    eq(
      h.doc,
      golden and vim.json.decode(golden),
      "hello: the golden document (TESTS/golden/regenerate_export.lua)"
    )
    eq(call({ "hello", "x" }).code, 2, "hello takes no argument")
    eq(call({ "hello", "--params=-" }).code, 2, "hello takes no parameters")

    -- the same document as the switches give, with the data classes named by the request
    local want = call({ "fleet", "--repos-root=" .. fx.root, "--export" })
    local r =
      hub("fleet", vim.json.encode({ export = true, state_dir = fx.state, areas = fx.areas }))
    eq(r.code, 0, "fleet by params: exit 0: " .. r.err)
    eq(r.doc.digest, want.doc.digest, "fleet by params: the document of the switches")
    eq(#r.doc.repos, #want.doc.repos, "fleet by params: the same repositories")
    ok(#r.doc.repos > 0, "fleet by params: the released repositories are there")
    -- without `areas` the child has no data classes: fail-closed, and it says why
    local closed = hub("fleet", vim.json.encode({ export = true, state_dir = fx.state }))
    eq(closed.code, 0, "fleet without areas: exit 0")
    eq(closed.doc.repos, {}, "fleet without areas: nothing is released")
    -- the root comes from the environment only when no root is named
    -- (without either, fleet reads the current directory, as it always did: not the fixture's root)
    local nowhere = hub("fleet", "{}", {})
    local seen = {}
    for _, row in ipairs(nowhere.doc and nowhere.doc.repos or {}) do
      seen[#seen + 1] = row.name
    end
    ok(not vim.tbl_contains(seen, "alpha.nvim"), "without $TESTING_REPOS_ROOT the root is not read")
    local notdir = hub("fleet", "{}", { TESTING_REPOS_ROOT = base .. "/not-there" })
    eq(notdir.code, 2, "$TESTING_REPOS_ROOT that is no directory: exit 2")
    has(notdir.err, "TESTING_REPOS_ROOT", "says which")

    -- a repository by its key of fleet, below the root
    local alpha
    for _, row in ipairs(r.doc.repos) do
      if row.name == "alpha.nvim" then
        alpha = row.key
      end
    end
    ok(type(alpha) == "string", "alpha has a key in fleet")
    local rp = hub(
      "repo",
      vim.json.encode({ repo = alpha, export = true, state_dir = fx.state, areas = fx.areas })
    )
    eq(rp.code, 0, "repo by key: exit 0: " .. rp.err)
    eq(rp.doc.kind, "repo", "repo by key: kind")
    eq(rp.doc.repo.key, alpha, "repo by key: that repository")
    -- the metrics file comes as a parameter too: the hub's child has no LOCALAPPDATA to find it by
    local beta_key
    for _, row in ipairs(r.doc.repos) do
      if row.name == "beta.nvim" then
        beta_key = row.key
      end
    end
    local rm = hub(
      "repo",
      vim.json.encode({
        repo = beta_key,
        export = true,
        state_dir = fx.state,
        areas = fx.areas,
        metrics = fx.metrics,
      })
    )
    eq(rm.code, 0, "repo with metrics: exit 0: " .. rm.err)
    local part = rm.doc and rm.doc.metrics
    eq(type(part), "table", "repo with metrics: the part is there")
    ---@cast part table
    eq(type(part) == "table" and part.runs, 5, "repo with metrics: the lines of beta")
    local rn = hub(
      "repo",
      vim.json.encode({ repo = beta_key, export = true, state_dir = fx.state, areas = fx.areas })
    )
    eq(rn.code, 0, "repo without metrics: exit 0: " .. rn.err)
    eq(
      rn.doc and rn.doc.metrics,
      vim.NIL,
      "repo without metrics: the child finds no file of its own (TESTING_METRICS=off)"
    )
    eq(
      hub("repo", vim.json.encode({ repo = beta_key, metrics = "../x/metrics.jsonl" })).code,
      2,
      "metrics must be a whole path"
    )
    -- the fleet takes the metrics file too: the sum of its repositories (fleet_metrics)
    local fm =
      hub("fleet", vim.json.encode({ export = true, areas = fx.areas, metrics = fx.metrics }))
    eq(fm.code, 0, "fleet with metrics: exit 0: " .. fm.err)
    eq(
      type(fm.doc and fm.doc.metrics) == "table" and fm.doc.metrics.runs,
      part.runs + 1,
      "fleet with metrics: beta's lines and gamma's one"
    )
    eq(
      hub("finding", vim.json.encode({ repo = alpha, metrics = fx.metrics })).code,
      2,
      "finding takes no metrics"
    )
    local fd =
      hub("finding", vim.json.encode({ repo = alpha, state_dir = fx.state, areas = fx.areas }))
    eq(fd.code, 0, "finding by key: exit 0: " .. fd.err)
    eq(#fd.out, 1, "finding by key: one document, whatever the number of findings")
    eq(fd.doc.kind, "findings", "finding by key: its kind")
    eq(fd.doc.schema, "testing-export/1", "finding by key: the head names the contract")
    eq(fd.doc.repo, alpha, "finding by key: that repository")
    local fd_valid, fd_problems = export.validate(fd.out[1])
    ok(fd_valid, "findings is valid: " .. table.concat(fd_problems, "; "))
    -- the document of the repository beta is the golden one
    local beta
    for _, row in ipairs(call({ "fleet", "--repos-root=" .. fx.root }).doc.repos) do
      if row.name == "beta.nvim" then
        beta = row.key
      end
    end
    local beta_doc =
      hub("finding", vim.json.encode({ repo = beta, state_dir = fx.state, areas = fx.areas }))
    local golden_findings = fixture.read(fixture.FINDINGS_GOLDEN)
    ok(
      golden_findings and not golden_findings:find("\r", 1, true),
      "the golden findings are there, LF only"
    )
    eq(
      beta_doc.doc,
      golden_findings and vim.json.decode(golden_findings),
      "findings: the golden document (TESTS/golden/regenerate_export.lua)"
    )
    ok(#beta_doc.doc.findings > 0, "the golden document holds findings")
    -- with --fp, only that one; one that is not there is exit 2, not an empty document
    local one_fp = beta_doc.doc.findings[1].fp
    local one = hub(
      "finding",
      vim.json.encode({ repo = beta, fp = one_fp, state_dir = fx.state, areas = fx.areas })
    )
    eq(#one.doc.findings, 1, "findings with fp: that one")
    eq(one.doc.findings[1].fp, one_fp, "findings with fp: the one asked for")
    eq(
      hub(
        "finding",
        vim.json.encode({
          repo = beta,
          fp = "0000000000000000",
          state_dir = fx.state,
          areas = fx.areas,
        })
      ).code,
      2,
      "findings with an fp that is not there: exit 2"
    )
    -- no finding is an empty list in a document, not an empty answer
    local empty_state = base .. "/empty-state"
    vim.fn.mkdir(empty_state, "p")
    local none_found =
      hub("finding", vim.json.encode({ repo = beta, state_dir = empty_state, areas = fx.areas }))
    eq(none_found.code, 0, "no finding: exit 0: " .. none_found.err)
    eq(#none_found.out, 1, "no finding: still one document")
    eq(none_found.doc.findings, {}, "no finding: an empty list")
    has(none_found.out[1], '"findings":[]', "no finding: a list on the wire, not an object")
    -- a key costs git calls: only the directories of the key's name are asked for theirs
    -- (gamma: the last of the root, so a loop that asked every directory would ask the others first)
    local gamma
    for _, row in ipairs(call({ "fleet", "--repos-root=" .. fx.root }).doc.repos) do
      if row.name == "gamma.nvim" then
        gamma = row.key
      end
    end
    local asked = {}
    local counted = call(
      { "repo", "--params=-" },
      {
        after = function()
          local inner = export.deps.key
          export.deps.key = function(dir)
            asked[#asked + 1] = vim.fs.basename(dir)
            return inner(dir)
          end
        end,
      },
      none,
      {
        env = { TESTING_REPOS_ROOT = fx.root },
        stdin = function()
          return vim.json.encode({ repo = gamma })
        end,
      }
    )
    eq(counted.code, 0, "repo by key, counted: exit 0: " .. counted.err)
    ok(#asked >= 1, "the key of gamma was asked")
    for _, n in ipairs(asked) do
      eq(n, "gamma.nvim", "no key is asked of a directory with another name")
    end
    -- the document of the findings names the key of the request and does not ask for it again
    local asked_finding = {}
    local counted_finding = call(
      { "finding", "--params=-" },
      {
        after = function()
          local inner = export.deps.key
          export.deps.key = function(dir)
            asked_finding[#asked_finding + 1] = vim.fs.basename(dir)
            return inner(dir)
          end
        end,
      },
      none,
      {
        env = { TESTING_REPOS_ROOT = fx.root },
        stdin = function()
          return vim.json.encode({ repo = beta, state_dir = fx.state, areas = fx.areas })
        end,
      }
    )
    eq(counted_finding.code, 0, "finding by key, counted: exit 0: " .. counted_finding.err)
    eq(counted_finding.doc.repo, beta, "finding by key, counted: its key")
    eq(asked_finding, { "beta.nvim" }, "the key is asked once, to find the repository")
    local unknown = hub("repo", vim.json.encode({ repo = "alpha.nvim-000000000000" }))
    eq(unknown.code, 2, "a key below the root that no repository has: exit 2")
    has(unknown.err, "no repository", "says so")
    eq(
      hub("repo", vim.json.encode({ repo = alpha }), {}).code,
      2,
      "repo by key without $TESTING_REPOS_ROOT: exit 2"
    )

    -- every request that is not exactly a request of this method is refused before anything is read
    for _, bad in ipairs({
      { "fleet", "[]", "a list" },
      { "fleet", "not json", "no JSON" },
      { "fleet", "", "nothing on stdin" },
      { "fleet", '{"nope":1}', "an unknown key" },
      { "fleet", '{"export":"yes"}', "a string for a boolean" },
      { "fleet", '{"state_dir":"relative/state"}', "a relative state_dir" },
      { "fleet", vim.json.encode({ state_dir = fx.state .. "/../x" }), "a state_dir that climbs" },
      { "fleet", vim.json.encode({ areas = fx.areas }), "areas without the export form" },
      { "fleet", '{"include":["a/b"]}', "a name with a separator" },
      { "fleet", '{"include":"alpha.nvim"}', "a name that is no list" },
      { "fleet", '{"repo":"' .. alpha .. '"}', "repo is no parameter of fleet" },
      { "repo", '{"repo":"../alpha.nvim-000000000000"}', "a key that climbs" },
      { "repo", '{"repo":"alpha.nvim"}', "a name that is no key" },
      { "repo", '{"include":["alpha.nvim"]}', "include is no parameter of repo" },
      { "finding", '{"fp":"xyz"}', "an fp that is not hex" },
      { "fleet", '{"pad":"' .. string.rep("x", 70 * 1024) .. '"}', "more than 64 KiB" },
    }) do
      local b = hub(bad[1], bad[2])
      eq(b.code, 2, bad[3] .. ": exit 2")
      eq(#b.out, 0, bad[3] .. ": nothing on stdout")
    end
    eq(
      call({ "fleet", "--params=-", "--export" }).code,
      2,
      "--params with a switch: exit 2 (the request is the whole of it)"
    )
    eq(call({ "fleet", "--params={}", "--params={}" }).code, 2, "--params twice: exit 2")
    local inline = call({ "fleet", "--params=" .. vim.json.encode({ export = true }) }, nil, nil, {
      env = { TESTING_REPOS_ROOT = fx.root },
    })
    eq(inline.code, 0, "--params=<json> inline: exit 0: " .. inline.err)
    eq(inline.doc.digest, want.doc.digest, "--params=<json> inline: the same document")

    -- a token: only on stdin, only with `remote`, and no refusal quotes it
    local TOKEN = "github_pat_" .. string.rep("Zq3m", 8)
    local refused = function(request, what)
      local b = hub("fleet", vim.json.encode(request))
      eq(b.code, 2, what .. ": exit 2")
      eq(#b.out, 0, what .. ": nothing on stdout")
      eq(b.err:find(TOKEN, 1, true), nil, what .. ": the refusal does not quote the token")
    end
    refused({ github_token = TOKEN }, "a token without remote")
    refused({ remote_max_age = 60 }, "a max age without remote")
    refused({ remote = true, github_token = TOKEN .. " x" }, "a token with a space")
    refused({ remote = true, github_token = "short" }, "a token too short to be redacted")
    refused({ remote = true, github_token = string.rep("a", 513) }, "a token too long")
    refused({ remote = true, github_token = 7 }, "a token that is no text")
    refused({ remote = true, remote_max_age = 0 }, "a max age of nothing")
    refused({ remote = true, remote_max_age = 1.5 }, "a max age that is not whole")
    refused({ remote = true, remote_max_age = 86401 }, "a max age over a day")
    refused({ remote = true, remote_max_age = "60" }, "a max age that is no number")
    local argv = call(
      { "fleet", "--params=" .. vim.json.encode({ remote = true, github_token = TOKEN }) },
      nil,
      nil,
      { env = { TESTING_REPOS_ROOT = fx.root } }
    )
    eq(argv.code, 2, "a token as an argument: exit 2")
    eq(argv.err:find(TOKEN, 1, true), nil, "a token as an argument: not quoted")
    eq(call({ "fleet", "--github-token=" .. TOKEN }).code, 2, "there is no switch for it")
    eq(
      hub("finding", vim.json.encode({ repo = alpha, github_token = TOKEN })).code,
      2,
      "the findings do not ask GitHub"
    )
    ok(vim.tbl_contains(h.doc.capabilities, "remote_token"), "hello names remote_token")

    -- on stdin the adapter gets it, with the max age, and the document does not hold it
    local handed
    local with_token = call(
      { "fleet", "--params=-" },
      {
        after = function()
          local real = export.deps.remote
          export.deps.remote = function(list, opts)
            handed = opts
            export.deps.remote = real
            return real(list, opts)
          end
        end,
      },
      none,
      {
        env = { TESTING_REPOS_ROOT = fx.root },
        stdin = function()
          return vim.json.encode({
            export = true,
            remote = true,
            github_token = TOKEN,
            remote_max_age = 60,
            state_dir = fx.state,
            areas = fx.areas,
          })
        end,
      }
    )
    eq(with_token.code, 0, "a request with a token: exit 0: " .. with_token.err)
    eq(handed and handed.token, TOKEN, "the adapter gets the token of the request")
    eq(handed and handed.max_age, 60, "and the max age")
    eq(with_token.out[1]:find(TOKEN, 1, true), nil, "the document does not hold it")
    eq(with_token.err:find(TOKEN, 1, true), nil, "stderr does not hold it")

    -- `sha`: `ci_remote` of `repo` is about that commit
    for _, bad in ipairs({
      { "repo", { repo = alpha, sha = "abcdef1" }, "a sha without remote" },
      { "repo", { repo = alpha, remote = true, sha = "abcdef" }, "a sha too short" },
      { "repo", { repo = alpha, remote = true, sha = ("a"):rep(41) }, "a sha too long" },
      { "repo", { repo = alpha, remote = true, sha = "--wait7" }, "a sha that is no hex" },
      { "repo", { repo = alpha, remote = true, sha = 1234567 }, "a sha that is no text" },
      { "fleet", { remote = true, sha = "abcdef1" }, "sha is no parameter of fleet" },
    }) do
      local b = hub(bad[1], vim.json.encode(bad[2]))
      eq(b.code, 2, bad[3] .. ": exit 2")
      eq(#b.out, 0, bad[3] .. ": nothing on stdout")
    end
    ok(vim.tbl_contains(h.doc.capabilities, "remote_sha"), "hello names remote_sha")
    local LONG = "abcdef1" .. ("0"):rep(33)
    ---Ask `repo` about a commit, the adapter answering with `rec` (its `dir` filled in).
    local function of_commit(rec)
      local got
      local answer = call(
        { "repo", "--params=-" },
        {
          after = function()
            export.deps.remote = function(list, opts)
              got = opts
              rec.dir = list[1].dir
              return { rec }, {}
            end
          end,
        },
        nil,
        {
          env = { TESTING_REPOS_ROOT = fx.root },
          stdin = function()
            return vim.json.encode({
              repo = alpha,
              remote = true,
              sha = "ABCDEF1",
              state_dir = fx.state,
            })
          end,
        }
      )
      return answer, got
    end
    local known, got = of_commit({ overall = "no_run", sha = LONG })
    eq(known.code, 0, "a commit the checkout knows: exit 0: " .. known.err)
    eq(got and got.sha, "abcdef1", "the adapter is asked about the commit, in lower case")
    eq(known.doc.repo.ci_remote.sha, LONG, "ci_remote names the long id")
    eq(known.doc.repo.ci_remote.state, "no_run", "and the state of its run")
    local stranger = of_commit({ overall = "unknown", unknown_commit = true })
    eq(stranger.code, 2, "a commit the checkout does not know: exit 2")
    eq(#stranger.out, 0, "and no document")
    has(stranger.err, "abcdef1 is not known in this checkout", "stderr says why")
  end

  vim.fn.delete(base, "rf")
end
