-- TESTS/testing/export_unreadable_spec.lua -- a repository whose `.git` git cannot read (git missing, not answering,
-- or refusing it: WSL2 dubious ownership) has no identity, and its key would be that of a directory without a commit:
-- the export wrote a second, orphaned file for each beside the real one (2026-12-07). Such a repository is left out of
-- the export form with a warning on stderr and counted as not selected; when git reads none, nothing is exported.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local cli = require("testing.cli")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )

  local base = fixture.base("unreadable")
  local fx = fixture.build(base)

  local function git(cwd, ...)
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
      }, { cwd = cwd, text = true })
      :wait(30000)
    ok(res.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(res.stderr))
  end

  -- ── the real seam: only a .git that git cannot read counts ──
  do
    local good = base .. "/seam/good.nvim"
    fixture.write(good .. "/a.txt", "a\n")
    git(good, "init", "-q")
    git(good, "add", "-A")
    git(good, "commit", "-q", "-m", "one")
    local empty = base .. "/seam/empty.nvim"
    vim.fn.mkdir(empty, "p")
    git(empty, "init", "-q")
    -- a .git file that points nowhere: git refuses the directory, as it does a repository of another owner
    local broken = base .. "/seam/broken.nvim"
    fixture.write(broken .. "/.git", "gitdir: " .. base .. "/seam/nowhere/.git\n")
    local id, problem = export.deps.identity(good)
    ok(
      type(id) == "string" and #id >= 40 and problem == nil,
      "identity: a repository with a commit has one"
    )
    id, problem = export.deps.identity(empty)
    eq(
      { id, problem },
      {},
      "identity: a repository without a commit has none, and that is no problem"
    )
    eq(export.deps.unreadable(good), false, "a repository git reads: readable")
    eq(export.deps.unreadable(empty), false, "a repository without a commit: readable")
    eq(export.deps.unreadable(fx.gamma), false, "a directory outside git: not unreadable")
    local bad, why = export.deps.unreadable(broken)
    eq(bad, true, "a .git git cannot read: unreadable")
    has(why, "dubious ownership", "... and the warning names the likely cause")
    eq(export.deps.identity(broken), nil, "... has no identity (the cause of the other key)")
  end

  -- ── `testing export` and `testing call --export` ──
  local unreadable = {}
  -- the repositories whose root commit git does not give in time (a loaded machine): identity says why
  local slow = {}
  local function run(args)
    local out, err = {}, {}
    local restore = fixture.install()
    local saved = export.deps.unreadable
    local saved_identity = export.deps.identity
    export.deps.identity = function(dir)
      local why = slow[vim.fs.basename(dir)]
      if why then
        return nil, why
      end
      return saved_identity(dir)
    end
    export.deps.unreadable = function(dir)
      local why = unreadable[vim.fs.basename(dir)]
      return why ~= nil, why or nil
    end
    local saved_env = vim.env.TASKS_DESKTOP_CONFIG_DIR
    vim.env.TASKS_DESKTOP_CONFIG_DIR = vim.fs.dirname(fx.areas)
    local pass, code = pcall(cli.main, args, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
      state_dir = fx.state,
    })
    vim.env.TASKS_DESKTOP_CONFIG_DIR = saved_env
    export.deps.unreadable = saved
    export.deps.identity = saved_identity
    restore()
    if not pass then
      error(code, 0)
    end
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end
  local function fleet_of(dir)
    return vim.json.decode(fixture.read(dir .. "/fleet.json"))
  end

  local clean = base .. "/clean"
  local c = run({ "export", "--out", clean, "--repos-root=" .. fx.root })
  eq(c.code, 0, "export, git reads all: exit 0: " .. c.err)
  eq(c.err:find("cannot read", 1, true), nil, "... and no warning")
  local all_files = #vim.fn.readdir(clean .. "/repos")
  local all_selection = fleet_of(clean).excluded_by.selection

  unreadable = { ["alpha.nvim"] = "git did not answer within 10 s (a loaded machine?)" }
  local out = base .. "/one"
  local e = run({ "export", "--out", out, "--repos-root=" .. fx.root })
  eq(e.code, 0, "export, one unreadable: exit 0: " .. e.err)
  has(
    e.err,
    "testing export: warning: alpha.nvim has a .git that git cannot read",
    "export: the unreadable one is said"
  )
  has(e.err, "left out of the export", "export: ... and that it is left out")
  has(e.err, "(git did not answer within 10 s", "export: ... and what git did")
  local names = vim.fn.readdir(out .. "/repos")
  eq(#names, all_files - 1, "export: no file for it")
  for _, name in ipairs(names) do
    eq(name:find("^alpha%.nvim"), nil, name .. ": not the unreadable one")
  end
  local fleet = fleet_of(out)
  eq(fleet.excluded_by.selection, all_selection + 1, "fleet: it counts as not selected")
  for _, row in ipairs(fleet.repos) do
    eq(tostring(row.key):find("^alpha%.nvim"), nil, "fleet: not listed")
  end
  eq(fixture.read(out .. "/fleet.json"):find("cannot read", 1, true), nil, "fleet: no warning text")

  local f = run({ "call", "fleet", "--repos-root=" .. fx.root, "--export" })
  eq(f.code, 0, "call fleet --export: exit 0: " .. f.err)
  has(f.err, "alpha.nvim has a .git that git cannot read", "call fleet --export: said")
  ok(not f.out:find('"alpha.nvim%-'), "call fleet --export: not in the document")
  local r = run({ "call", "repo", fx.alpha, "--export" })
  ok(r.code ~= 0, "call repo --export of an unreadable repository: no document")
  has(r.err, "git cannot read", "call repo --export: ... and why")

  -- git reads the repository but does not give its root commit in time: left out the same way, not exported under the
  -- key of a directory without a commit
  unreadable = {}
  slow = { ["beta.nvim"] = "git did not answer within 10 s (a loaded machine?)" }
  -- only a directory with a .git is asked (the fixture's repositories have none)
  fixture.write(fx.beta .. "/.git/HEAD", "ref: refs/heads/main\n")
  local late = base .. "/late"
  local l = run({ "export", "--out", late, "--repos-root=" .. fx.root })
  eq(l.code, 0, "export, one root commit too late: exit 0: " .. l.err)
  has(
    l.err,
    "testing export: warning: beta.nvim git gave no root commit (git did not answer within 10 s",
    "export: the late one is said"
  )
  eq(#vim.fn.readdir(late .. "/repos"), all_files - 1, "export: no file for it")
  for _, name in ipairs(vim.fn.readdir(late .. "/repos")) do
    eq(name:find("^beta%.nvim"), nil, name .. ": not the late one")
  end
  eq(fleet_of(late).excluded_by.selection, all_selection + 1, "fleet: it counts as not selected")
  slow = {}
  vim.fn.delete(fx.beta .. "/.git", "rf")

  unreadable =
    { ["alpha.nvim"] = true, ["beta.nvim"] = true, ["gamma.nvim"] = true, ["notes-vault"] = true }
  local none = base .. "/none"
  local n = run({ "export", "--out", none, "--repos-root=" .. fx.root })
  ok(n.code ~= 0, "export, git reads none: not exit 0")
  has(n.err, "git cannot read any of the", "export, git reads none: said")
  has(n.err, "nothing is exported", "export, git reads none: ... and that nothing is written")
  eq(vim.uv.fs_stat(none .. "/fleet.json"), nil, "export, git reads none: no fleet.json")
  unreadable = {}
end
