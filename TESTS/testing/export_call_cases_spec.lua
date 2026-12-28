-- TESTS/testing/export_call_cases_spec.lua -- `testing call cases`: the files of TESTS/cases that differ from the last
-- commit, for an editor that marks them without running git itself. The states of `git status` (pure), a real
-- repository (changed, new, deleted, renamed, below a folder, outside the folder, ignored), a directory outside git,
-- a repository without the folder, git out of time, the request of a hub by key, and the usage errors.

---@diagnostic disable: duplicate-set-field, need-check-nil

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local export = require("testing.export")
  local cli = require("testing.cli")
  local fixture = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/export_fixture.lua"
  )
  local base = fixture.base("cases")

  local function call(args, extra)
    local out, err = {}, {}
    local code = cli.main(
      vim.list_extend({ "call" }, args),
      vim.tbl_extend("force", {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      }, extra or {})
    )
    local doc
    if #out == 1 then
      local okd, d = pcall(vim.json.decode, out[1])
      doc = okd and d or nil
    end
    return { code = code, out = out, err = table.concat(err, "\n"), doc = doc }
  end

  local function git(dir, ...)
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

  ---@param files { file: string, state: string }[]
  ---@return string
  local function show(files)
    local parts = {}
    for _, f in ipairs(files or {}) do
      parts[#parts + 1] = f.state .. " " .. f.file
    end
    return table.concat(parts, ", ")
  end

  -- ── the states of `git status --porcelain -z --no-renames` (pure) ──
  do
    local p = "TESTS/cases/"
    local got = export.case_states({
      [p .. "u.case.json"] = { code = "??" },
      [p .. "a.case.json"] = { code = "A " },
      [p .. "am.case.json"] = { code = "AM" },
      [p .. "ad.case.json"] = { code = "AD" },
      [p .. "wd.case.json"] = { code = " D" },
      [p .. "id.case.json"] = { code = "D " },
      [p .. "w.case.json"] = { code = " M" },
      [p .. "i.case.json"] = { code = "M " },
      [p .. "mm.case.json"] = { code = "MM" },
      [p .. "t.case.json"] = { code = " T" },
      [p .. "uu.case.json"] = { code = "UU" },
      [p .. "ign.case.json"] = { code = "!!" },
      [p .. "sub/"] = { code = "??" },
      ["TESTS/cases"] = { code = " M" },
      ["TESTS/other/x.case.json"] = { code = " M" },
      ["README.md"] = { code = "??" },
    }, p)
    eq(
      show(got),
      "new a.case.json, new am.case.json, modified i.case.json, deleted id.case.json, modified mm.case.json, "
        .. "modified t.case.json, new u.case.json, modified uu.case.json, modified w.case.json, deleted wd.case.json",
      "each code to its state, by name; added-then-deleted, ignored, a folder and paths outside are not named"
    )
    eq(#export.case_states({}, p), 0, "no change: an empty list")
  end

  -- ── a real repository ──
  local repo = base .. "/real.nvim"
  do
    fixture.write(repo .. "/.testing.lua", "return {}\n")
    fixture.write(repo .. "/.gitignore", "TESTS/cases/*.tmp\n")
    fixture.write(repo .. "/TESTS/cases/sign-in.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/cases/old.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/cases/moved.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/cases/same.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/other.lua", "return 1\n")
    git(repo, "init", "-q")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "init")

    -- nothing changed yet: an empty list on the wire, not an object
    local clean = call({ "cases", repo })
    eq(clean.code, 0, "a clean repository: exit 0: " .. clean.err)
    eq(clean.doc.files, {}, "a clean repository: no file")
    has(clean.out[1], '"files":[]', "no file: a list on the wire")

    fixture.write(repo .. "/TESTS/cases/sign-in.case.json", '{"changed":true}\n')
    vim.fn.delete(repo .. "/TESTS/cases/old.case.json")
    git(repo, "mv", "TESTS/cases/moved.case.json", "TESTS/cases/renamed.case.json")
    fixture.write(repo .. "/TESTS/cases/fresh.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/cases/flows/checkout.case.json", "{}\n")
    fixture.write(repo .. "/TESTS/cases/scratch.tmp", "x\n")
    fixture.write(repo .. "/TESTS/other.lua", "return 2\n")

    local r = call({ "cases", repo })
    eq(r.code, 0, "exit 0: " .. r.err)
    eq(#r.out, 1, "one line on stdout")
    eq(r.doc.kind, "cases", "kind")
    eq(r.doc.form, "export", "the export form: names below the folder only")
    eq(r.doc.schema, "testing-export/1", "the head names the contract")
    ok(
      type(r.doc.repo) == "string" and r.doc.repo:match("^real%.nvim%-%x+$"),
      "the key of the repository"
    )
    eq(
      show(r.doc.files),
      "new flows/checkout.case.json, new fresh.case.json, deleted moved.case.json, deleted old.case.json, "
        .. "new renamed.case.json, modified sign-in.case.json",
      "changed, new, deleted, a rename as deleted and new, a file below a folder; nothing outside, nothing ignored"
    )
    local valid, problems = export.validate(r.out[1])
    ok(valid, "cases is valid against the schema: " .. table.concat(problems or {}, "; "))
    ok(not r.out[1]:find(base, 1, true), "no absolute path in the document")

    -- the feature catalog a case names one of: none, one, one that does not load
    eq(r.doc.features, nil, "no catalog: the field is missing")
    local catalog = repo .. "/TESTS/sheets/features.lua"
    fixture.write(
      catalog,
      ('return { { id = "b.two", title = "Reads %s/x", docs = "d" }, { id = "a", title = "Ä" } }\n'):format(
        repo
      )
    )
    local f = call({ "cases", repo })
    eq(f.code, 0, "with a catalog: exit 0: " .. f.err)
    eq(#f.doc.features, 2, "each functionality")
    eq(f.doc.features[2], { id = "a", title = "Ä" }, "id and title, in the order of the catalog")
    eq(f.doc.features[1].id, "b.two", "the first stays the first")
    ok(not f.out[1]:find(base, 1, true), "no absolute path in a title: " .. f.out[1])
    ok(export.validate(f.out[1]), "valid against the schema")
    ok(f.doc.rev ~= r.doc.rev, "a new catalog is a new revision")
    fixture.write(catalog, "return { { id = 1 } }\n")
    local broken = call({ "cases", repo })
    eq(broken.code, 0, "a catalog that does not load takes nothing else away")
    eq(broken.doc.features, nil, "it is left out")
    has(broken.err, "the feature catalog is left out", "and stderr says why")
    vim.fn.delete(repo .. "/TESTS/sheets", "rf")

    -- the same answer from a hub: the key of the request, the repositories root in the environment
    local hub = call({ "cases", "--params=-" }, {
      env = { TESTING_REPOS_ROOT = base },
      stdin = function()
        return vim.json.encode({ repo = r.doc.repo })
      end,
    })
    eq(hub.code, 0, "by key: exit 0: " .. hub.err)
    eq(hub.doc.repo, r.doc.repo, "by key: that repository")
    eq(show(hub.doc.files), show(r.doc.files), "by key: the same files")
    local stranger = call({ "cases", "--params=-" }, {
      env = { TESTING_REPOS_ROOT = base },
      stdin = function()
        return vim.json.encode({ repo = "real.nvim-000000000000" })
      end,
    })
    eq(stranger.code, 2, "a key that is no repository: exit 2")
  end

  -- ── no git, no folder ──
  do
    local plain = base .. "/plain.nvim"
    fixture.write(plain .. "/TESTS/cases/a.case.json", "{}\n")
    local r = call({ "cases", plain })
    eq(r.code, 0, "a directory outside git: exit 0: " .. r.err)
    eq(r.doc.files, {}, "a directory outside git: an empty list")

    local bare = base .. "/bare.nvim"
    fixture.write(bare .. "/README.md", "x\n")
    git(bare, "init", "-q")
    git(bare, "add", "-A")
    git(bare, "commit", "-q", "-m", "init")
    fixture.write(bare .. "/README.md", "y\n")
    local b = call({ "cases", bare })
    eq(b.code, 0, "a repository without TESTS/cases: exit 0: " .. b.err)
    eq(b.doc.files, {}, "a repository without TESTS/cases: an empty list")
  end

  -- ── git out of time or failing: no claim that nothing changed ──
  do
    local libgit = require("lib.nvim.git")
    local real_run = libgit.run
    local seen
    libgit.run = function(args, opts)
      seen = opts
      if args[1] == "status" then
        return { code = 124, stdout = "", stderr = "", timed_out = true }
      end
      return real_run(args, opts)
    end
    local files, problem = export.deps.case_changes(repo)
    local r = call({ "cases", repo })
    libgit.run = function(args, opts)
      if args[1] == "status" then
        return {
          code = 128,
          stdout = "",
          stderr = "fatal: index file corrupt\nmore",
          timed_out = false,
        }
      end
      return real_run(args, opts)
    end
    local f2, p2 = export.deps.case_changes(repo)
    libgit.run = real_run
    eq(files, nil, "git out of time: no list")
    has(tostring(problem), "out of time", "git out of time: the reason")
    eq(seen and seen.timeout_ms, export.CASES_GIT_TIMEOUT_MS, "git is asked with a time limit")
    eq(seen and seen.read_only, true, "git is asked read-only")
    eq(r.code, 3, "git out of time: exit 3")
    has(r.err, "the state of TESTS/cases is not known", "git out of time: said on stderr")
    eq(#r.out, 0, "git out of time: nothing on stdout")
    eq(f2, nil, "git failing: no list")
    eq(p2, "git status failed: fatal: index file corrupt", "git failing: its first line")
  end

  -- ── usage ──
  do
    eq(call({ "cases", repo, repo }).code, 2, "cases takes one directory")
    eq(call({ "cases", base .. "/nowhere" }).code, 2, "a directory that is not there: exit 2")
    eq(call({ "cases", "--fp=0123456789abcdef" }).code, 2, "--fp is an option of finding")
    eq(call({ "cases", "--repos-root=" .. base }).code, 2, "--repos-root is an option of fleet")
    local sd = call({ "cases", "--params=-" }, {
      env = { TESTING_REPOS_ROOT = base },
      stdin = function()
        return vim.json.encode({ metrics = base .. "/metrics.jsonl" })
      end,
    })
    eq(sd.code, 2, "metrics is no parameter of cases")
    has(sd.err, "metrics is not a parameter of cases", "and says so")
    -- state_dir is one: where the last results of the cases are kept (testing.sheet.results)
    local st = call({ "cases", "--params=-" }, {
      env = { TESTING_REPOS_ROOT = base },
      stdin = function()
        return vim.json.encode({ state_dir = base .. "/state" })
      end,
    })
    ok(st.code ~= 2, "state_dir is a parameter of cases: " .. st.err)
    local h = call({ "hello" })
    ok(vim.tbl_contains(h.doc.capabilities, "cases"), "hello names cases")
    has(call({ "--help" }).out[1] or "", "testing call cases [<dir>]", "the usage names cases")
  end

  vim.fn.delete(base, "rf")
end
