-- TESTS/testing/ci_commit_spec.lua -- `testing ci commit`, the pure parts: the arguments, what counts as
-- documentation, the dependency names a commit declares, the report lines, and `testing.ci.baseline` (new, known
-- and fixed as a multiset, a red step without findings as a whole, a cut list is inexact). The runs on fixture
-- repositories are in ci_commit_run_spec.lua.

---@diagnostic disable: cast-local-type, duplicate-set-field, missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end

  local commit = require("testing.ci.commit")
  local baseline = require("testing.ci.baseline")
  local snapshot = require("testing.ci.snapshot")

  -- the arguments
  do
    local a =
      commit.parse({ "HEAD", "abc123", "--base=main", "--keep", "--force", "--", "--jobs", "2" })
    eq(a.revs, { "HEAD", "abc123" }, "args: revisions")
    eq({ a.base, a.keep, a.force, a.include_docs }, { "main", true, true, false }, "args: options")
    eq(a.suite_args, { "--jobs", "2" }, "args: suite options after --")
    a = commit.parse({ "--range", "main~3..main", "--profile=fast", "--include-docs", "--agent" })
    eq(
      { a.range, a.profile, a.include_docs, a.agent },
      { "main~3..main", "fast", true, true },
      "args: range"
    )
    local none, why = commit.parse({})
    eq(none, nil, "args: nothing named")
    has(why, "name a commit", "args: ... says what is missing")
    none, why = commit.parse({ "HEAD", "--range=a..b" })
    eq(none, nil, "args: commits and a range")
    has(why, "not both", "args: ... is refused")
    none, why = commit.parse({ "HEAD", "--frobnicate" })
    eq(none, nil, "args: an unknown option")
    has(why, "--frobnicate", "args: ... is named")
    none, why = commit.parse({ "HEAD", "--base", "--keep" })
    eq(none, nil, "args: a valued option without its value")
    has(why, "--base needs a value", "args: ... is named")
    eq(commit.parse({ "--help" }).help, true, "args: --help needs no commit")
  end

  -- revisions the command line may name
  do
    eq(snapshot.valid_rev("HEAD~2"), true, "rev: HEAD~2")
    eq(snapshot.valid_rev("v1.0^{commit}"), true, "rev: a peeled tag")
    eq(snapshot.valid_rev("--output=x"), false, "rev: an option is no revision")
    eq(snapshot.valid_rev("a b"), false, "rev: a blank")
    eq(snapshot.valid_rev("a;rm"), false, "rev: a shell character")
    eq(snapshot.valid_rev(""), false, "rev: empty")
  end

  -- where the snapshots go: below the temp directory on Windows (a packaged app writes AppData into a private copy
  -- that a container engine cannot see), below the state directory elsewhere
  do
    local saved_in, saved_temp = snapshot.in_temp, snapshot.temp_dir
    local saved_env = snapshot.env_dir
    -- the default is what holds without the variable; this machine may set it
    local set
    snapshot.env_dir = function()
      return set
    end
    eq(
      snapshot.in_temp,
      require("testing.platform").is_windows(),
      "snap base: temp on Windows only"
    )
    snapshot.temp_dir = function()
      -- slashes: vim.fs.normalize turns a backslash into a slash on Windows only
      return "C:/Users/u/AppData/Local/Temp"
    end
    snapshot.in_temp = true
    eq(
      snapshot.base({ state_dir = "C:/Users/u/AppData/Local/nvim-data" }),
      "C:/Users/u/AppData/Local/Temp/testing/snap",
      "snap base: Windows takes the temp directory, not the state directory"
    )
    snapshot.in_temp = false
    eq(
      snapshot.base({ state_dir = "/home/u/.local/state/nvim" }),
      "/home/u/.local/state/nvim/testing/snap",
      "snap base: elsewhere the state directory"
    )
    -- TESTING_SNAPSHOT_DIR goes before both defaults
    set = vim.fs.normalize(vim.fn.tempname()) .. "-snap-base"
    for _, in_temp in ipairs({ true, false }) do
      snapshot.in_temp = in_temp
      eq(
        snapshot.base({ state_dir = "/home/u/.local/state/nvim" }),
        set,
        "snap base: the directory of the variable, in_temp " .. tostring(in_temp)
      )
    end
    snapshot.in_temp, snapshot.temp_dir, snapshot.env_dir = saved_in, saved_temp, saved_env
  end

  -- documentation
  do
    for _, f in ipairs({
      "README.md",
      "docs/CI.md",
      "doc/testing.txt",
      "LICENSE",
      "sub/CHANGELOG.md",
    }) do
      eq(commit.is_doc(f), true, "docs: " .. f)
    end
    for _, f in ipairs({
      "lua/x.lua",
      ".testing.lua",
      "scripts/test.sh",
      "TESTS/a_spec.lua",
      "md.lua",
    }) do
      eq(commit.is_doc(f), false, "not docs: " .. f)
    end
  end

  -- the dependency names of a commit: its .testing.lua and TESTS/minimal_init.lua, read as text
  do
    local tree = vim.fs.normalize(vim.fn.tempname()) .. "-ci-commit-deps"
    vim.fn.mkdir(tree .. "/TESTS", "p")
    local function write(rel, text)
      local f = assert(io.open(tree .. "/" .. rel, "wb"))
      f:write(text)
      f:close()
    end
    write(".testing.lua", "return { plugin = 'x', deps = { 'lib.nvim', \"plenary.nvim\" } }\n")
    write("TESTS/minimal_init.lua", "local DEPS = { 'testing.nvim', 'ui.nvim', '../evil' }\n")
    eq(
      commit.dep_names(tree),
      { "testing.nvim", "lib.nvim", "plenary.nvim", "ui.nvim" },
      "deps: runner, lib, .testing.lua, minimal_init (an invalid name is dropped)"
    )
    vim.fn.delete(tree, "rf")
  end

  -- what --wsl mirrors as testing.nvim when the project does not declare it: the checkout, not its lua/ folder
  -- (from the nvim config: "/mnt/e/repos/testing.nvim/lua does not appear to be a git repository")
  do
    local own = commit.own_dir()
    ok(
      vim.uv.fs_stat(own .. "/scripts/testing.lua") ~= nil,
      "own_dir is the checkout (got " .. own .. ")"
    )
    ok(vim.uv.fs_stat(own .. "/lua/testing/ci/commit.lua") ~= nil, "... with lua/ below it")
  end

  -- the comparison
  local function step(name, state, findings, total)
    return {
      name = name,
      state = state,
      findings = findings or {},
      findings_total = total or #(findings or {}),
    }
  end
  local function f(file, line, text)
    return { file = file, line = line, col = 1, text = text }
  end

  do
    local head = {
      steps = {
        step("lint", "red", {
          f("lua/a.lua", 10, "unused variable x"),
          f("lua/a.lua", 20, "unused variable x"),
          f("lua/b.lua", 3, "line is too long"),
        }),
        step("suite", "red", { f("TESTS/a_spec.lua", 7, "a_spec.lua:7: boom") }),
        step("fmt", "green"),
      },
    }
    local base = {
      steps = {
        -- moved lines are the same finding; the second unused x is new (a multiset)
        step("lint", "red", { f("lua/a.lua", 12, "unused variable x"), f("lua/c.lua", 1, "gone") }),
        step("suite", "red", { f("TESTS/a_spec.lua", 9, "a_spec.lua:9: boom") }),
      },
    }
    local r = baseline.classify(head, base)
    eq(r.red_steps, { "lint", "suite" }, "classify: the red steps, in order")
    eq(#r.new, 2, "classify: two new")
    eq({ r.new[1].file, r.new[2].file }, { "lua/a.lua", "lua/b.lua" }, "classify: ... which")
    eq(#r.known, 2, "classify: two known (a moved line, a position in the text)")
    eq(#r.fixed, 1, "classify: one fixed")
    eq(r.fixed[1].file, "lua/c.lua", "classify: ... which")
    eq(r.exact, true, "classify: exact")
    eq(baseline.by_step(r.new), { { step = "lint", n = 2 } }, "by_step: counted per step")
  end

  do
    -- the snapshot path in a message differs between head and base and must not tell two equal findings apart
    local head = {
      steps = {
        step("suite", "red", {
          f(
            "TESTS/v_spec.lua",
            97,
            "...nap/55f79695-12b9d4/tree/TESTS/v_spec.lua:101: Invalid 'buffer'"
          ),
          f(
            "TESTS/v_spec.lua",
            98,
            [[C:\x\testing\snap\55f79695-12b9d4\tree\TESTS\w_spec.lua:5: boom]]
          ),
          -- cut right after the snapshot directory (no `tree` left): a WSL path as PowerShell prints it
          f(
            "TESTS/ps_path_spec.lua",
            40,
            [[FAIL Set-Content : Ein Teil des Pfades "\\wsl.localhost\archlinux\home\<USER>\.local\state\nvim\testing\snap\55f79695-9fb4]]
          ),
          -- below the snapshot's own state directory
          f(
            "TESTS/x_spec.lua",
            3,
            "/home/u/.local/state/nvim/testing/snap/55f79695-9fb4c1/state/tmp/x: denied"
          ),
        }),
      },
    }
    local base = {
      steps = {
        step("suite", "red", {
          f(
            "TESTS/v_spec.lua",
            97,
            "...nap/a316102b-77aa01/tree/TESTS/v_spec.lua:101: Invalid 'buffer'"
          ),
          f(
            "TESTS/v_spec.lua",
            98,
            [[C:\x\testing\snap\a316102b-77aa01\tree\TESTS\w_spec.lua:5: boom]]
          ),
          f(
            "TESTS/ps_path_spec.lua",
            40,
            [[FAIL Set-Content : Ein Teil des Pfades "\\wsl.localhost\archlinux\home\<USER>\.local\state\nvim\testing\snap\a316102b-44bd]]
          ),
          f(
            "TESTS/x_spec.lua",
            3,
            "/home/u/.local/state/nvim/testing/snap/a316102b-44bd07/state/tmp/x: denied"
          ),
        }),
      },
    }
    local r = baseline.classify(head, base)
    eq(
      { #r.new, #r.known, #r.fixed },
      { 0, 4, 0 },
      "snapshot paths: the same red spec is known, not new and fixed"
    )
    -- only the directory is made equal: another message below it is still another finding
    eq(
      baseline.key(
        "suite",
        { file = "x", text = "/s/testing/snap/55f79695-9fb4c1/state/a: denied" }
      )
        == baseline.key(
          "suite",
          { file = "x", text = "/s/testing/snap/a316102b-44bd07/state/b: denied" }
        ),
      false,
      "snapshot paths: what follows the snapshot directory still tells findings apart"
    )
  end

  do
    -- Neovim's temp folder (`tempname()`) is new for every editor: the same failure under two of them is known
    local function gio(dir, win)
      return {
        steps = {
          step("suite", "red", {
            f(
              "TESTS/file_spec.lua",
              183,
              "trash failed: gio: file:///tmp/nvim.<USER>/"
                .. dir
                .. "/deletable.lua: not supported"
            ),
            f("TESTS/file_spec.lua", 190, [[C:\Temp\nvim.0\]] .. win .. [[\x.lua: locked]]),
          }),
        },
      }
    end
    local r = baseline.classify(gio("pnjAMs/22", [[ab12CD\3]]), gio("k63ORx/5", [[zz99yy\41]]))
    eq({ #r.new, #r.known, #r.fixed }, { 0, 2, 0 }, "temp folders: the same red spec is known")
    local other = baseline.classify(gio("pnjAMs/22", [[ab12CD\3]]), {
      steps = { step("suite", "red", { f("TESTS/file_spec.lua", 183, "trash failed: another") }) },
    })
    -- (the file is red at the base with another message: one of the two is known with another failure, the other
    -- one is new)
    eq(
      { #other.new, #other.known, other.known[1] and other.known[1].other },
      { 1, 1, "trash failed: another" },
      "temp folders: another message is not the same finding"
    )
  end

  do
    -- a red step without findings is compared as a whole
    local head = { steps = { step("gate", "red"), step("other", "red") } }
    local base = { steps = { step("gate", "red") } }
    local r = baseline.classify(head, base)
    eq(#r.known, 1, "whole: known when red at the base too")
    eq(r.known[1].whole, true, "whole: ... marked")
    eq(#r.new, 1, "whole: new when the base has no such red step")
    eq(r.new[1].step, "other", "whole: ... which")
    r = baseline.classify(head, nil)
    eq(#r.new, 2, "no base: everything red is new")
  end

  do
    -- a cut list: what is left over is new, and the comparison says it is not exact
    local head = { steps = { step("lint", "red", { f("a", 1, "x"), f("b", 1, "y") }, 500) } }
    local base = { steps = { step("lint", "red", { f("a", 1, "x") }, 400) } }
    local r = baseline.classify(head, base)
    eq(r.exact, false, "cut: inexact")
    eq({ #r.new, #r.known, #r.fixed }, { 1, 1, 0 }, "cut: the rest is new, nothing is called fixed")
    eq(
      r.cut,
      { { step = "lint", n = 498 } },
      "cut: how many findings of the commit nobody compared"
    )
    r = baseline.classify({ steps = { step("lint", "red", { f("a", 1, "x") }) } }, base)
    eq(
      { r.exact, r.cut },
      { false, {} },
      "cut at the base only: inexact, the commit's list is whole"
    )
  end

  do
    -- a flaky suite red at both ends: the same text is known; another text in the same spec file is known "with
    -- another failure" (filetree.nvim's adapter_lines.lua, 2026-11-14: was one new and one fixed, REGRESSION); a
    -- spec file red only at the head is new, and so is a second failure in a file that was red already
    local function suite(list)
      return { steps = { step("suite", "red", list) } }
    end
    local same = baseline.classify(
      suite({ f("TESTS/a.lua", 3, "FAIL two-live: x") }),
      suite({ f("TESTS/a.lua", 3, "FAIL two-live: x") })
    )
    eq({ #same.new, #same.known, #same.fixed }, { 0, 1, 0 }, "flaky suite: the same text is known")
    eq(same.known[1].other, nil, "flaky suite: ... with nothing else to say")
    local another = baseline.classify(
      suite({ f("TESTS/a.lua", 5, "FAIL filter-tab: no placeholder") }),
      suite({ f("TESTS/a.lua", 3, "FAIL two-live: x") })
    )
    eq(
      { #another.new, #another.known, #another.fixed },
      { 0, 1, 0 },
      "flaky suite: another text in the same file is one known, not new plus fixed"
    )
    eq(another.known[1].other, "FAIL two-live: x", "flaky suite: ... carrying the base's text")
    local only_head = baseline.classify(
      suite({ f("TESTS/a.lua", 5, "FAIL x"), f("TESTS/b.lua", 1, "FAIL y") }),
      suite({ f("TESTS/a.lua", 5, "FAIL x") })
    )
    eq(
      { #only_head.new, #only_head.known, only_head.new[1] and only_head.new[1].file },
      { 1, 1, "TESTS/b.lua" },
      "flaky suite: a spec file red only at the head is new"
    )
    local second = baseline.classify(
      suite({ f("TESTS/a.lua", 5, "FAIL x"), f("TESTS/a.lua", 9, "FAIL z") }),
      suite({ f("TESTS/a.lua", 5, "FAIL x") })
    )
    eq(
      { #second.new, #second.known },
      { 1, 1 },
      "flaky suite: a second failure in a red file is new"
    )
    local lint = baseline.classify(
      { steps = { step("lint", "red", { f("lua/a.lua", 1, "unused y") }) } },
      { steps = { step("lint", "red", { f("lua/a.lua", 1, "unused x") }) } }
    )
    eq(
      { #lint.new, #lint.fixed },
      { 1, 1 },
      "flaky suite: only the suite pairs, lint stays by text"
    )
    -- the report names them, with the base's text
    local lines = commit.lines({
      sha = "abcdef1234567890",
      verdict = "known-red",
      exit = 0,
      exact = true,
      new = {},
      known = another.known,
      fixed = { { step = "suite", file = "TESTS/c.lua", text = "FAIL gone" } },
      problems = {},
      rerun = "x",
    }, true)
    eq(
      lines[1],
      "ci commit abcdef1 KNOWN-RED 0 new, 1 known (1 with another failure), 1 fixed exit 0",
      "flaky suite: the verdict line counts them"
    )
    eq(
      lines[2],
      "  known suite TESTS/a.lua:5:1 FAIL filter-tab: no placeholder  (red at the base with another failure: FAIL two-live: x)",
      "flaky suite: the known line names the suite, both texts"
    )
    eq(lines[3], "  fixed suite TESTS/c.lua FAIL gone", "flaky suite: fixed is named too")
    -- the agent report lists the first few, then counts
    local many = {}
    for i = 1, commit.AGENT_LISTED + 2 do
      many[i] = { step = "lint", file = "f" .. i, text = "w" }
    end
    lines = commit.lines({
      sha = "abcdef1234567890",
      verdict = "known-red",
      exit = 0,
      exact = true,
      new = {},
      known = many,
      fixed = {},
      problems = {},
      rerun = "x",
    }, true)
    eq(
      lines[#lines],
      "  known lint: 2 more (red at the base too)",
      "agent report: the rest of the known items counted"
    )
  end

  -- the report
  do
    local r = {
      sha = "abcdef1234567890",
      verdict = "regression",
      exit = 1,
      exact = true,
      new = { { step = "lint", file = "lua/a.lua", line = 3, col = 5, text = "unused x" } },
      known = { { step = "suite", text = "red", whole = true } },
      fixed = {},
      problems = {},
      rerun = "testing ci commit abcdef123456 --force --keep",
    }
    local lines = commit.lines(r, true)
    eq(
      lines[1],
      "ci commit abcdef1 REGRESSION 1 new, 1 known (1 compared as a whole), 0 fixed (lint 1) exit 1",
      "report: the verdict line"
    )
    eq(lines[2], "  new   lint lua/a.lua:3:5 unused x", "report: the new finding")
    eq(
      lines[3],
      "  known suite: red" .. commit.WHOLE_NOTE,
      "report: known by name (agent), as new is"
    )
    eq(lines[4], "  rerun " .. r.rerun, "report: how to reproduce")
    local term = commit.lines(r, false)
    eq(term[3], "  known suite: red" .. commit.WHOLE_NOTE, "report: known in full (terminal)")
    eq(
      commit.headline({
        sha = "abcdef1234",
        verdict = "docs-only",
        exit = 0,
        changed_files = { "README.md" },
      }),
      "ci commit abcdef1 DOCS-ONLY 1 files, not run exit 0",
      "report: docs-only"
    )
  end

  -- a base that did not run: unclassified, and not kept (the next call asks again)
  do
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-keep"
    vim.fn.mkdir(tmp, "p")
    local saved = { create = snapshot.create, remove = snapshot.remove, run_ci = commit.run_ci }
    local saved_parent, saved_changed = snapshot.parent, snapshot.changed_files
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local runs = 0
    commit.run_ci = function(snap)
      runs = runs + 1
      if snap.sha:sub(1, 1) == "a" then
        return 1,
          { profile = "full", steps = { { name = "gate", state = "red", findings = {} } } },
          ""
      end
      return 3, nil, "the base hung"
    end
    local args = commit.parse({ ("a"):rep(40), "--state-dir=" .. tmp })
    args.state_dir = tmp
    local r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq(r.verdict, "unclassified", "base did not run: unclassified")
    has(r.problems[1] or "", "the base did not run (exit 3)", "base did not run: ... and why")
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.reused, runs }, { false, 4 }, "base did not run: not kept, asked again")
    local removed = 0
    snapshot.remove = function()
      removed = removed + 1
      return true
    end
    commit.run_ci = function()
      error("boom in the child")
    end
    local okc, why = pcall(
      commit.check,
      tmp,
      ("a"):rep(40),
      vim.tbl_extend("force", args, { force = true }),
      function() end
    )
    eq(okc, false, "an internal failure: raised")
    has(tostring(why), "boom in the child", "an internal failure: ... the message")
    eq(removed, 1, "an internal failure: the snapshot is removed")
    snapshot.create, snapshot.remove, commit.run_ci = saved.create, saved.remove, saved.run_ci
    snapshot.parent, snapshot.changed_files = saved_parent, saved_changed
    vim.fn.delete(tmp, "rf")
  end

  -- LuaLS before the suite (fail fast): a finding the base does not have ends the check as a regression and the suite
  -- never runs; findings the base has too let the suite run, and "nothing new" is kept for the tree and the base, so
  -- `ci land` does not run LuaLS again; a repository without the luals stage runs as before
  do
    local land = require("testing.ci.land")
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-luals"
    vim.fn.mkdir(tmp, "p")
    local SHA, BASE, TREE = ("a"):rep(40), ("b"):rep(40), ("e"):rep(40)
    local saved = {
      create = snapshot.create,
      remove = snapshot.remove,
      run_ci = commit.run_ci,
      parent = snapshot.parent,
      changed = snapshot.changed_files,
      step = land.deps.luals_step,
      version = land.deps.luals_version,
      base = land.deps.luals_base,
      git = land.deps.git,
      lint = land.luals_lint,
    }
    snapshot.parent = function()
      return BASE
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local runs, linted, said = 0, {}, {}
    commit.run_ci = function()
      runs = runs + 1
      return 0, { profile = "full", steps = { { name = "suite", state = "green" } } }, ""
    end
    local FINDING = "lua/x.lua:3:7: [Warning] Duplicate field `f`. (duplicate-set-field)"
    local OLD = "lua/y.lua:9:1: [Warning] Undefined global `z`. (undefined-global)"
    local answer = { 1, "  " .. FINDING .. "\n  " .. OLD }
    land.deps.luals_step = function()
      return "luals", nil, "3.18.2"
    end
    land.deps.luals_version = function()
      return "3.19.1"
    end
    land.luals_lint = function(_, tree, which)
      linted[#linted + 1] = which .. " " .. tree
      return answer[1], answer[2]
    end
    land.deps.luals_base = function()
      return 1, "  " .. OLD
    end
    land.deps.git = function(_, argv)
      if argv[1] == "rev-parse" then
        return 0, TREE .. "\n", ""
      end
      return 1, "", "unexpected"
    end
    local args = commit.parse({ SHA, "--state-dir=" .. tmp, "--force" })
    args.state_dir = tmp
    local say = function(line)
      said[#said + 1] = line
    end
    local ok_run, r = pcall(commit.check, tmp, SHA, args, say)
    local text = table.concat(said, "\n")
    local runs1 = runs
    local ok_run2, r2, ok_run3, r3, kept, runs2
    if ok_run then
      -- only findings the base has too: the suite runs, and the check is kept for land
      answer = { 1, "  " .. OLD }
      ok_run2, r2 = pcall(commit.check, tmp, SHA, args, say)
      kept = land.luals_kept(tmp, TREE, BASE, "luals")
      runs2 = runs
      -- no luals stage: nothing LuaLS, the suite runs
      land.deps.luals_step = function()
        return nil
      end
      ok_run3, r3 = pcall(commit.check, tmp, SHA, args, say)
    end
    -- a result that cannot be written (here: a file where its folder would be) changes no verdict, and it is said
    local ok_run4, r4, unkept
    if ok_run3 then
      answer = { 0, "" }
      land.deps.luals_step = function()
        return "luals"
      end
      local blocked = tmp .. "/blocked"
      vim.fn.writefile({ "x" }, blocked)
      local before = #said
      local args4 = vim.tbl_extend("force", args, { state_dir = blocked })
      ok_run4, r4 = pcall(commit.check, tmp, SHA, args4, say)
      unkept = table.concat(vim.list_slice(said, before + 1), "\n")
      runs = runs - 1
      linted[#linted] = nil
    end
    snapshot.create, snapshot.remove, commit.run_ci = saved.create, saved.remove, saved.run_ci
    snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
    land.deps.luals_step, land.deps.luals_base, land.deps.git = saved.step, saved.base, saved.git
    land.deps.luals_version = saved.version
    land.luals_lint = saved.lint
    assert(ok_run, r)
    eq(
      { r.verdict, r.exit, r.luals },
      { "regression", 1, true },
      "luals first: a new finding is a regression"
    )
    eq(runs1, 0, "luals first: ... and the suite never runs (fail fast)")
    eq(linted[1], "luals " .. tmp .. "/a", "luals first: LuaLS ran on the snapshot of the commit")
    has(
      text,
      "ci commit aaaaaaa: LuaLS 3.19.1 here, 3.18.2 on the hosted luals stage, a worktree",
      "luals first: where the check here differs from the hosted stage"
    )
    eq(#r.new, 1, "luals first: only the finding the base does not have")
    eq(
      { r.new[1].step, r.new[1].file, r.new[1].line, r.new[1].col },
      { "luals", "lua/x.lua", 3, 7 },
      "luals first: the finding as an item (step, file, line, col)"
    )
    has(
      text,
      "LuaLS finds 1 new finding(s) against bbbbbbb; the suite does not run",
      "luals first: says so"
    )
    has(commit.headline(r), "REGRESSION 1 new", "luals first: the headline")
    assert(ok_run2, r2)
    eq({ r2.verdict, runs2 }, { "clean", 1 }, "luals old only: the suite runs, clean")
    eq(kept, 1, "luals old only: kept for the tree and the base (one finding on the base already)")
    has(
      table.concat(said, "\n"),
      "LuaLS: nothing new against bbbbbbb (1 on the base already)",
      "luals old only: says so"
    )
    assert(ok_run3, r3)
    eq(
      { r3.verdict, runs, #linted },
      { "clean", 2, 2 },
      "no luals stage: the suite runs, LuaLS does not"
    )
    assert(ok_run4, r4)
    eq(r4.verdict, "clean", "not written: the verdict stands")
    has(unkept, "the LuaLS result is not kept", "not written: the LuaLS result is said")
    has(unkept, "aaaaaaa: the result is not kept", "not written: the result of the commit is said")
    local n_kept, why_not =
      commit.keep_wsl_results(tmp, tmp .. "/blocked", { { sha = SHA, verdict = "clean" } })
    eq({ n_kept, type(why_not) }, { 0, "string" }, "not written: a result from WSL2 names why")
    vim.fn.delete(tmp, "rf")
  end

  -- a new suite finding is run once more at the commit: green again is flaky, red again a regression;
  -- a kept result belongs to one runner
  do
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-flaky"
    vim.fn.mkdir(tmp, "p")
    local saved = {
      create = snapshot.create,
      remove = snapshot.remove,
      parent = snapshot.parent,
      changed = snapshot.changed_files,
      run_ci = commit.run_ci,
      runner_key = commit.runner_key,
    }
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local red_again = false
    local confirm_args
    local function suite(state, findings)
      return { profile = "full", steps = { { name = "suite", state = state, findings = findings } } }
    end
    local BOOM = { { file = "TESTS/x_spec.lua", line = 3, text = "x_spec.lua:3: slow" } }
    commit.run_ci = function(snap, _, extra, suite_args)
      if snap.sha:sub(1, 1) == "b" then
        return 0, suite("green", {}), ""
      end
      if vim.tbl_contains(suite_args, "--file") then
        confirm_args = { extra = extra, suite = suite_args }
        if red_again == "measured" then
          -- the same spec red again, its message with another measured number
          return 1,
            suite("red", { { file = "TESTS/x_spec.lua", line = 3, text = "took 312 ms" } }),
            ""
        elseif red_again == "whole" then
          return 1, suite("red", {}), ""
        elseif red_again then
          return 1, suite("red", BOOM), ""
        end
        return 0, suite("green", {}), ""
      end
      return 1, suite("red", BOOM), ""
    end
    commit.runner_key = function()
      return "runner-1"
    end
    local args = commit.parse({ ("a"):rep(40), "--force" })
    args.state_dir = tmp
    local r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, #r.new, #r.flaky }, { "flaky", 0, 1 }, "flaky: green when run again")
    eq(confirm_args.extra, { "--profile=full", "--step=suite" }, "flaky: only the step ...")
    eq(confirm_args.suite, { "--file", "TESTS/x_spec.lua" }, "flaky: ... and the spec file")
    r.exit = 0
    has(commit.headline(r), "FLAKY 0 new, 0 known, 0 fixed, 1 flaky", "flaky: the verdict line")
    has(
      table.concat(commit.lines(r, true), "\n"),
      "  flaky suite TESTS/x_spec.lua:3",
      "flaky: listed"
    )
    red_again = true
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, #r.new, #r.flaky }, { "regression", 1, 0 }, "red again: a regression")
    red_again = "measured"
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq(r.verdict, "regression", "red again with another text: still a regression (by file)")
    red_again = "whole"
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq(r.verdict, "regression", "the step red again without findings: still a regression")

    -- a cut list of the commit: what is behind the cut may be new, so nothing new before it is no `known-red`
    local plain, listed = commit.run_ci, { { file = "lua/a.lua", line = 1, text = "unused x" } }
    local head_total, head_list = 201, listed
    commit.run_ci = function(snap)
      local at_base = snap.sha:sub(1, 1) == "b"
      return 1,
        {
          profile = "full",
          steps = {
            {
              name = "lint",
              state = "red",
              findings = at_base and listed or head_list,
              findings_total = at_base and 1 or head_total,
            },
          },
        },
        ""
    end
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, r.exit, #r.known }, { "unclassified", 1, 1 }, "cut: not known-red")
    has(
      table.concat(commit.lines(r, true), "\n"),
      "note  lint: 200 more finding(s) at the commit are not listed and were not compared",
      "cut: the report says why"
    )
    head_total = 1
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, r.exit }, { "known-red", 0 }, "cut: a whole list with nothing new is known-red")
    head_total = 201
    head_list = { listed[1], { file = "lua/b.lua", line = 1, text = "unused y" } }
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq(r.verdict, "regression", "cut: something new before the cut is a regression")
    commit.run_ci = plain

    -- more red spec files than a command line takes: the base runs the whole suite, nothing is run again
    local many = {}
    for i = 1, commit.MAX_FILE_ARGS + 1 do
      many[i] = { step = "suite", file = ("TESTS/f%d_spec.lua"):format(i), text = "boom" }
      vim.fn.mkdir(tmp .. "/many/TESTS", "p")
      vim.fn.writefile({}, tmp .. "/many/" .. many[i].file)
    end
    local sel, narrowed = commit.base_suite_args(many, { "--cached" }, tmp .. "/many")
    eq({ sel, narrowed }, { { "--cached" }, false }, "many files: the base runs the whole suite")
    confirm_args = nil
    local still, flaky = commit.confirm({ sha = "a" }, tmp, "full", many, {})
    eq({ #still, #flaky, confirm_args }, { #many, 0, nil }, "many files: not run again, all new")
    many[#many] = nil
    sel, narrowed = commit.base_suite_args(many, {}, tmp .. "/many")
    eq({ #sel, narrowed }, { 2 * #many, true }, "many files: one less is still a selection")

    local mem = commit.internal.memory_path
    local p1 = mem(tmp, ("a"):rep(40), args, ("b"):rep(40))
    commit.runner_key = function()
      return "runner-2"
    end
    ok(mem(tmp, ("a"):rep(40), args, ("b"):rep(40)) ~= p1, "kept: another runner, another key")
    eq(type(saved.runner_key()), "string", "runner_key: a string for this checkout")

    snapshot.create, snapshot.remove = saved.create, saved.remove
    snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
    commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
    vim.fn.delete(tmp, "rf")
  end

  -- confirm retries up to CONFIRM_ATTEMPTS times: red, red, green on the last attempt is still flaky (load
  -- that took more than one rerun to ease), and a spec red on every attempt stays a regression -- never
  -- retried once more than that
  do
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-retry"
    vim.fn.mkdir(tmp, "p")
    local saved = {
      create = snapshot.create,
      remove = snapshot.remove,
      parent = snapshot.parent,
      changed = snapshot.changed_files,
      run_ci = commit.run_ci,
      runner_key = commit.runner_key,
    }
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local function suite(state, findings)
      return { profile = "full", steps = { { name = "suite", state = state, findings = findings } } }
    end
    local BOOM = { { file = "TESTS/x_spec.lua", line = 3, text = "x_spec.lua:3: slow" } }
    commit.runner_key = function()
      return "runner-1"
    end
    local args = commit.parse({ ("a"):rep(40), "--force" })
    args.state_dir = tmp

    local confirm_calls = 0
    commit.run_ci = function(snap, _, _, suite_args)
      if snap.sha:sub(1, 1) == "b" then
        return 0, suite("green", {}), ""
      end
      if vim.tbl_contains(suite_args, "--file") then
        confirm_calls = confirm_calls + 1
        -- Green only on the LAST attempt production actually takes (3, fixed here rather than read from
        -- commit.CONFIRM_ATTEMPTS): were that constant ever lowered, this mock must still demand the same
        -- number of reruns the fix exists to provide, so a regression in the retry count fails this assertion
        -- instead of trivially tracking it.
        if confirm_calls >= 3 then
          return 0, suite("green", {}), ""
        end
        return 1, suite("red", BOOM), ""
      end
      return 1, suite("red", BOOM), ""
    end
    local r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, #r.new, #r.flaky }, { "flaky", 0, 1 }, "flaky: green on the 3rd attempt")
    eq(confirm_calls, commit.CONFIRM_ATTEMPTS, "flaky: exactly CONFIRM_ATTEMPTS reruns, not fewer")

    confirm_calls = 0
    commit.run_ci = function(snap, _, _, suite_args)
      if snap.sha:sub(1, 1) == "b" then
        return 0, suite("green", {}), ""
      end
      if vim.tbl_contains(suite_args, "--file") then
        confirm_calls = confirm_calls + 1
      end
      return 1, suite("red", BOOM), ""
    end
    r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, #r.new, #r.flaky }, { "regression", 1, 0 }, "regression: red on every attempt")
    eq(
      confirm_calls,
      commit.CONFIRM_ATTEMPTS,
      "regression: stops after CONFIRM_ATTEMPTS, never retried more"
    )

    snapshot.create, snapshot.remove = saved.create, saved.remove
    snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
    commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
    vim.fn.delete(tmp, "rf")
  end

  -- confirm with two pending files in the same step: one goes flaky on the first attempt, the other only on
  -- the third -- and once the first is resolved, every later attempt's `--file` selection drops it, never
  -- rerunning a file whose verdict is already final
  do
    local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-multi"
    vim.fn.mkdir(tmp, "p")
    local saved = {
      create = snapshot.create,
      remove = snapshot.remove,
      parent = snapshot.parent,
      changed = snapshot.changed_files,
      run_ci = commit.run_ci,
      runner_key = commit.runner_key,
    }
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tmp .. "/" .. sha:sub(1, 1), state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local function suite(state, findings)
      return { profile = "full", steps = { { name = "suite", state = state, findings = findings } } }
    end
    local A = { file = "TESTS/a_spec.lua", line = 3, text = "a_spec.lua:3: slow" }
    local B = { file = "TESTS/b_spec.lua", line = 5, text = "b_spec.lua:5: slow" }
    commit.runner_key = function()
      return "runner-1"
    end
    local args = commit.parse({ ("a"):rep(40), "--force" })
    args.state_dir = tmp

    -- Sorted: `pending` is keyed by item table, so the order `--file` arguments are added in is not
    -- guaranteed by Lua's `pairs`; only the SET of still-pending files matters here.
    local function files_of(suite_args)
      local out = {}
      for i, v in ipairs(suite_args) do
        if v == "--file" then
          out[#out + 1] = suite_args[i + 1]
        end
      end
      table.sort(out)
      return out
    end

    local confirm_calls = 0
    local requested = {}
    commit.run_ci = function(snap, _, _, suite_args)
      if snap.sha:sub(1, 1) == "b" then
        return 0, suite("green", {}), ""
      end
      if vim.tbl_contains(suite_args, "--file") then
        confirm_calls = confirm_calls + 1
        requested[confirm_calls] = files_of(suite_args)
        -- a_spec.lua resolves on attempt 1, b_spec.lua only on attempt 3
        if confirm_calls < 3 then
          return 1, suite("red", { B }), ""
        end
        return 0, suite("green", {}), ""
      end
      return 1, suite("red", { A, B }), ""
    end
    local r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq({ r.verdict, #r.new, #r.flaky }, { "flaky", 0, 2 }, "both files eventually flaky")
    eq(confirm_calls, 3, "three attempts: b_spec.lua needed every one of them")
    eq(requested[1], { "TESTS/a_spec.lua", "TESTS/b_spec.lua" }, "attempt 1 asks for both files")
    eq(
      requested[2],
      { "TESTS/b_spec.lua" },
      "attempt 2 drops a_spec.lua: its verdict (flaky) is already final"
    )
    eq(requested[3], { "TESTS/b_spec.lua" }, "attempt 3 still asks only for b_spec.lua")

    snapshot.create, snapshot.remove = saved.create, saved.remove
    snapshot.parent, snapshot.changed_files = saved.parent, saved.changed
    commit.run_ci, commit.runner_key = saved.run_ci, saved.runner_key
    vim.fn.delete(tmp, "rf")
  end

  -- the base runs only the red spec files of the suite, and the commit and its base share one cache folder
  do
    local tree = vim.fs.normalize(vim.fn.tempname()) .. "-narrow"
    vim.fn.mkdir(tree .. "/TESTS", "p")
    for _, name in ipairs({ "a_spec.lua", "b_spec.lua" }) do
      vim.fn.writefile({ "return function() end" }, tree .. "/TESTS/" .. name)
    end
    local function red(file)
      return { step = "suite", file = file, text = "boom" }
    end
    local out, narrowed = commit.base_suite_args(
      { red("TESTS/b_spec.lua"), red("TESTS/a_spec.lua"), red("TESTS/a_spec.lua") },
      { "--jobs", "2" },
      tree
    )
    eq(
      { out, narrowed },
      { { "--jobs", "2", "--file", "TESTS/a_spec.lua", "--file", "TESTS/b_spec.lua" }, true },
      "base: the red files, once each, sorted"
    )
    out, narrowed = commit.base_suite_args({ red("TESTS\\a_spec.lua") }, {}, tree)
    eq(
      { out, narrowed },
      { { "--file", "TESTS/a_spec.lua" }, true },
      "base: a backslash path is the same file"
    )
    -- the finding of a spec whose assertion sits in a helper: the base runs the spec file, not the helper
    -- (`--file lua/testing/sheet/init.lua` selects no spec, the base ended with exit 2 and the verdict was unclassified)
    out, narrowed = commit.base_suite_args({
      {
        step = "suite",
        file = "lua/testing/sheet/init.lua",
        spec = "TESTS/b_spec.lua",
        text = "boom",
      },
    }, {}, tree)
    eq(
      { out, narrowed },
      { { "--file", "TESTS/b_spec.lua" }, true },
      "base: the spec file of a finding in a helper"
    )
    out, narrowed = commit.base_suite_args(
      { red("TESTS/a_spec.lua"), red("TESTS/renamed_spec.lua") },
      {},
      tree
    )
    eq(
      { out, narrowed },
      { {}, false },
      "base: a red file that is not at the base (a rename) runs the whole suite"
    )
    narrowed = select(
      2,
      commit.base_suite_args(
        { red("TESTS/a_spec.lua"), { step = "suite", text = "red", whole = true } },
        {},
        tree
      )
    )
    eq(narrowed, false, "base: the suite step red as a whole runs the whole suite")
    narrowed = select(
      2,
      commit.base_suite_args(
        { red("TESTS/a_spec.lua"), { step = "suite", text = "no file" } },
        {},
        tree
      )
    )
    eq(narrowed, false, "base: a finding without a file runs the whole suite")
    narrowed = select(
      2,
      commit.base_suite_args({ { step = "stylua", file = "lua/x.lua", text = "diff" } }, {}, tree)
    )
    eq(narrowed, false, "base: no red suite finding: nothing to narrow")
    for _, sel in ipairs({ { "--file", "x" }, { "--file=x" }, { "--changed" }, { "--only", "x" } }) do
      out, narrowed = commit.base_suite_args({ red("TESTS/a_spec.lua") }, sel, tree)
      eq(
        { out, narrowed },
        { sel, false },
        "base: options that select already are kept: " .. sel[1]
      )
    end

    -- a red surface gate reads the hits of the suite of the same run: alone at the base it is an error (exit 2) and the
    -- verdict would be unclassified, so the suite runs with it (reposcope.nvim@c443a50 under `--quick`)
    local head_doc = { steps = { { name = "stylua" }, { name = "suite" }, { name = "surface" } } }
    eq(
      { commit.base_steps({ "surface" }, head_doc) },
      { { "suite", "surface" }, true },
      "base steps: a red surface gate brings the suite"
    )
    eq(
      { commit.base_steps({ "suite", "surface" }, head_doc) },
      { { "suite", "surface" }, true },
      "base steps: a red suite is not added twice"
    )
    eq(
      { commit.base_steps({ "stylua" }, head_doc) },
      { { "stylua" }, false },
      "base steps: without the surface gate only the red steps"
    )
    eq(
      { commit.base_steps({ "surface" }, { steps = { { name = "surface" } } }) },
      { { "surface" }, true },
      "base steps: a pipeline without a suite step adds none"
    )

    -- through `check`: the commit runs everything, the base only the red file; the cache folder is not passed (the
    -- snapshots are worktrees and share the main checkout's, `cache_repo_key_spec`)
    local tmp = tree .. "-state"
    vim.fn.mkdir(tmp, "p")
    local saved = { create = snapshot.create, remove = snapshot.remove, run_ci = commit.run_ci }
    local saved_parent, saved_changed = snapshot.parent, snapshot.changed_files
    snapshot.parent = function()
      return ("b"):rep(40)
    end
    snapshot.changed_files = function()
      return { "lua/x.lua" }
    end
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = tree, state = tmp }
    end
    snapshot.remove = function()
      return true
    end
    local seen = {}
    commit.run_ci = function(snap, _, extra, suite_args)
      seen[#seen + 1] = { sha = snap.sha:sub(1, 1), extra = extra, suite = suite_args }
      return 1,
        {
          profile = "full",
          steps = {
            {
              name = "suite",
              state = "red",
              findings = { { file = "TESTS/a_spec.lua", text = "boom" } },
            },
          },
        },
        ""
    end
    local args = commit.parse({ ("a"):rep(40), "--state-dir=" .. tmp, "--", "--cached" })
    args.state_dir = tmp
    local r = commit.check(tmp, ("a"):rep(40), args, function() end)
    eq(r.verdict, "known-red", "narrowed base: red at both: known")
    eq(seen[1].suite, { "--cached" }, "the commit's run gets the suite options as given")
    ok(
      not table.concat(seen[2].suite, " "):find("--cache-dir", 1, true),
      "the base gets no folder of its own"
    )
    eq(
      vim.list_slice(seen[2].suite, #seen[2].suite - 1),
      { "--file", "TESTS/a_spec.lua" },
      "the base runs only the red file"
    )
    ok(
      not table.concat(seen[1].suite, " "):find("--file", 1, true),
      "the commit's run is not narrowed"
    )

    -- --quick: the commit runs what the diff to the base reaches; the base takes the red files, never the empty diff
    -- of the base to itself; a clean quick run is no proof of the tree
    local base_sha = ("b"):rep(40)
    seen = {}
    local quick_args = commit.parse({ ("a"):rep(40), "--quick", "--", "--cached" })
    quick_args.state_dir = tmp
    r = commit.check(tmp, ("a"):rep(40), quick_args, function() end)
    eq(r.verdict, "known-red", "quick: red at both: known")
    eq(r.quick, true, "quick: the result says so")
    eq(
      seen[1].suite,
      { "--cached", "--affected=" .. base_sha },
      "quick: the commit runs what the diff reaches"
    )
    ok(
      not table.concat(seen[2].suite, " "):find("--affected", 1, true),
      "quick: the base gets no --affected (its diff to itself is empty)"
    )
    eq(
      vim.list_slice(seen[2].suite, #seen[2].suite - 1),
      { "--file", "TESTS/a_spec.lua" },
      "quick: the base runs the red file"
    )
    has(commit.headline(r), "KNOWN-RED quick", "quick: the headline says so")
    local snapshot_run = require("testing.ci.snapshot_run")
    local saved_keep, kept = snapshot_run.keep, 0
    snapshot_run.keep = function()
      kept = kept + 1
      return true
    end
    commit.run_ci = function(snap, _, extra, suite_args)
      seen[#seen + 1] = { sha = snap.sha:sub(1, 1), extra = extra, suite = suite_args }
      return 0, { profile = "full", steps = { { name = "suite", state = "green" } } }, ""
    end
    r = commit.check(tmp, ("c"):rep(40), quick_args, function() end)
    eq(r.verdict, "clean", "quick: clean")
    eq(kept, 0, "quick: a clean quick run keeps no proof of the tree")
    has(commit.headline(r), "CLEAN quick", "quick: the clean headline says so")
    r = commit.check(tmp, ("d"):rep(40), args, function() end)
    eq({ r.verdict, r.quick }, { "clean", nil }, "a full run is no quick one")
    eq(kept, 1, "a clean full run keeps its proof")
    -- a quick run whose diff reaches no spec file (a workflow-only commit): lint green, the suite skipped as
    -- `nothing affected` by `testing ci` -> its own verdict, exit 0, not infra and not clean
    commit.run_ci = function(snap, _, extra, suite_args)
      seen[#seen + 1] = { sha = snap.sha:sub(1, 1), extra = extra, suite = suite_args }
      return 0,
        {
          profile = "full",
          steps = {
            { name = "luacheck", state = "green" },
            {
              name = "suite",
              state = "skipped",
              reason = require("testing.ci").NOTHING_AFFECTED
                .. ": the selection reached no spec file",
            },
          },
        },
        ""
    end
    kept = 0
    r = commit.check(tmp, ("e"):rep(40), quick_args, function() end)
    eq(
      { r.verdict, r.exit },
      { "nothing-affected", 0 },
      "quick, nothing affected: its own verdict, exit 0"
    )
    eq(kept, 0, "quick, nothing affected: no proof of the tree")
    has(
      commit.headline(r),
      "NOTHING-AFFECTED quick full 2 steps, the suite reached no spec file exit 0",
      "quick, nothing affected: the headline says so"
    )
    eq(
      commit.nothing_affected({
        steps = { { name = "x", state = "skipped", reason = "skipped by the step" } },
      }),
      false,
      "a step skipped for another reason is no nothing-affected run"
    )

    -- a pipeline of process steps only (a native app, tasks-desktop): --quick has no spec file to select, so the
    -- profile runs whole, without the --affected that `testing ci` refuses when no suite step takes it
    local native = vim.fs.normalize(vim.fn.tempname()) .. "-ci-commit-native"
    vim.fn.mkdir(native, "p")
    vim.fn.writefile({
      "return { ci = {",
      '  default = "full",',
      '  profiles = { quick = { "fmt" }, full = { "quick", "test" }, lua = { "fmt", "suite" } },',
      "  steps = {",
      '    fmt = { run = { "cargo", "fmt", "--check" } },',
      '    test = { run = { "cargo", "test" } },',
      '    suite = { preset = "suite" },',
      "  },",
      "} }",
    }, native .. "/.testing.lua")
    eq(commit.profile_has_suite(native, nil), false, "native: the default profile has no suite")
    eq(commit.profile_has_suite(native, "quick"), false, "native: nor has quick")
    eq(commit.profile_has_suite(native, "lua"), true, "native: a profile with the suite has one")
    eq(commit.profile_has_suite(native, "nope"), nil, "native: an unknown profile: the child says")
    local create_before, run_ci_before = snapshot.create, commit.run_ci
    snapshot.create = function(_, sha)
      return { root = tmp, sha = sha, dir = tmp, tree = native, state = tmp }
    end
    commit.run_ci = function(snap, _, extra, suite_args)
      seen[#seen + 1] = { sha = snap.sha:sub(1, 1), extra = extra, suite = suite_args }
      return 0,
        {
          profile = "full",
          steps = { { name = "fmt", state = "green" }, { name = "test", state = "green" } },
        },
        ""
    end
    seen, kept = {}, 0
    local native_said = {}
    r = commit.check(tmp, ("f"):rep(40), quick_args, function(line)
      native_said[#native_said + 1] = line
    end)
    eq(seen[1].suite, { "--cached" }, "native quick: no --affected, the suite options as given")
    eq({ r.verdict, r.quick }, { "clean", true }, "native quick: clean, still a quick run")
    eq(kept, 0, "native quick: no proof of the tree")
    has(
      table.concat(native_said, "\n"),
      "no suite step, all of its steps run",
      "native quick: says so"
    )
    seen = {}
    local lua_args = commit.parse({ ("0"):rep(40), "--quick", "--profile=lua" })
    lua_args.state_dir = tmp
    commit.check(tmp, ("0"):rep(40), lua_args, function() end)
    eq(
      seen[1].suite,
      { "--affected=" .. base_sha },
      "native quick, a profile with the suite: --affected"
    )

    -- a run of `testing ci` that gives no verdict of its own is infra WITH the reason, not the last build lines only
    -- (td-w5, 2026-12-15: the browser profile ended at the deadline during `playwright test`, the problems held only
    -- the cargo output before it)
    commit.run_ci = saved.run_ci
    local system_before = snapshot.system
    local child = {}
    snapshot.system = function()
      return {
        wait = function()
          return child
        end,
      }
    end
    local full_args = assert(commit.parse({ ("1"):rep(40) }))
    full_args.state_dir = tmp
    child = {
      code = 124,
      signal = 0,
      stdout = "== web-build: pnpm --dir ui web:build\n-- web-build: green (110 s)\n== web-e2e: pnpm --dir ui web:e2e\n",
      stderr = "    Finished `wasm` profile\n$ playwright test -c playwright.web.config.ts\n",
    }
    r = commit.check(tmp, ("1"):rep(40), full_args, function() end)
    eq(r.verdict, "infra", "deadline: infra")
    has(r.problems[1], "ended after 60 min", "deadline: the reason comes first")
    has(r.problems[1], "during the step web-e2e", "deadline: and names the step that ran")
    has(table.concat(r.problems, "\n"), "$ playwright test", "deadline: the last output stays")
    child = { code = 1, signal = 0, stdout = "", stderr = "" }
    r = commit.check(tmp, ("2"):rep(40), full_args, function() end)
    eq(r.verdict, "infra", "no document: infra")
    has(r.problems[1], "wrote no readable document", "no document: says so")
    child = { code = 1, signal = 9, stdout = "== e2e: x\n", stderr = "" }
    r = commit.check(tmp, ("3"):rep(40), full_args, function() end)
    has(r.problems[1], "killed (signal 9), during the step e2e", "signal: says so")

    -- `wait` gives nil when the killed run leaves a process that holds its pipes open: the verdict read `INFRA nil`
    -- (2026-12-16, a loaded machine)
    child = nil
    r = commit.check(tmp, ("4"):rep(40), full_args, function() end)
    eq(r.verdict, "infra", "no result of wait: infra")
    has(r.problems[1], "ended after 60 min", "no result of wait: names the deadline")
    has(r.problems[1], "holds its output open", "no result of wait: and why there is none")
    snapshot.system = function()
      error("ENOENT: no such file")
    end
    r = commit.check(tmp, ("5"):rep(40), full_args, function() end)
    has(r.problems[1], "could not be started", "a run that does not start: says so")
    has(r.problems[1], "ENOENT", "a run that does not start: and why")

    -- whatever ends a check without a reason: the step is named
    for _, problems in ipairs({ {}, { "nil" }, { " " } }) do
      local bare = { verdict = "infra", problems = problems, stage = "the snapshot of the commit" }
      commit.ensure_reason(bare)
      eq(
        bare.problems,
        { "no reason was given; it failed at: the snapshot of the commit" },
        "ensure_reason: " .. vim.inspect(problems)
      )
      eq(bare.stage, nil, "ensure_reason: the stage leaves the result")
    end
    local told = { verdict = "infra", problems = { "disk full" }, stage = "x" }
    commit.ensure_reason(told)
    eq(told.problems, { "disk full" }, "ensure_reason: a reason stays as it is")
    local judged = { verdict = "regression", problems = {} }
    commit.ensure_reason(judged)
    eq(judged.problems, {}, "ensure_reason: a verdict needs none")
    snapshot.system = system_before
    eq(
      commit.running_step("== a: x\n-- a: green\n== b: y\n-- b: red (1 s)\n"),
      nil,
      "running_step: every step ended"
    )
    eq(
      commit.running_step("== a: x\n-- a: green\n== b-c: y\nout\n"),
      "b-c",
      "running_step: the open one"
    )
    snapshot.create, commit.run_ci = create_before, run_ci_before
    vim.fn.delete(native, "rf")

    snapshot_run.keep = saved_keep
    local bad, why = commit.parse({ "HEAD", "--quick", "--", "--file", "x" })
    eq(bad, nil, "quick: refuses a selection of its own")
    has(why, "--quick selects by the diff itself", "quick: ... and says why")
    eq(
      commit.parse({ "HEAD", "--quick", "--", "--jobs", "2" }).quick,
      true,
      "quick: other options pass"
    )

    -- where a check runs: --quick goes to WSL2 by itself on Windows with wsl.exe, nothing else does
    local saved_probe, saved_missing = commit.wsl_probe, commit.wsl_missing
    local missing_says = { {} }
    local function where(argv, env, windows, wsl)
      commit.wsl_probe = function()
        return windows, wsl
      end
      commit.wsl_missing = function()
        return missing_says[1], missing_says[2]
      end
      local a = assert(commit.parse(argv))
      return { commit.choose_wsl(a, env) }
    end
    -- a WSL2 without the tools of the steps, or one that does not start, keeps quick on Windows with a line: it ended
    -- INFRA there with no verdict (`step fmt needs cargo`, 2026-12-07; a distribution whose disk is gone, 2026-12-12)
    missing_says = { { "cargo", "cmake" } }
    local lacks = where({ "HEAD", "--quick" }, {}, true, true)
    eq(lacks[1], false, "wsl: tools missing in WSL2, quick stays on Windows ...")
    has(lacks[2], "WSL2 lacks cargo, cmake", "wsl: ... and names them")
    missing_says = { nil, "exit 1: the disk was not found" }
    local broken = where({ "HEAD", "--quick" }, {}, true, true)
    eq(broken[1], false, "wsl: a WSL2 that does not start keeps quick on Windows ...")
    has(broken[2], "WSL2 does not start (exit 1: the disk was not found)", "wsl: ... and says why")
    missing_says = { { "cargo" } }
    eq(
      where({ "HEAD", "--quick", "--wsl" }, {}, true, true),
      { true },
      "wsl: --wsl as given stays WSL2 (main_wsl ends it, never Windows by itself)"
    )
    missing_says = { {} }
    do
      local proj = vim.fs.normalize(vim.fn.tempname()) .. "-wsltools"
      vim.fn.mkdir(proj, "p")
      local tf = assert(io.open(proj .. "/.testing.lua", "wb"))
      tf:write([[return { ci = {
  default = "full",
  profiles = { full = { "fmt", "web", "gui", "sh" }, other = { "fmt" } },
  steps = {
    fmt = { run = { "cargo", "fmt", "--check" }, needs = { "cmake" } },
    web = { run = { "pnpm.cmd", "lint" } },
    gui = { run = { "winonly.exe" }, when = { os = { "windows" } } },
    sh = { run = { "scripts/x.sh" } },
  },
} }
]])
      tf:close()
      eq(
        commit.wsl_tools(proj, nil),
        { "bash", "cargo", "cmake", "git", "nvim", "pnpm" },
        "wsl_tools: needs, programs (pnpm.cmd as pnpm, .sh as bash), not a Windows-only step"
      )
      eq(
        commit.wsl_tools(proj, "other"),
        { "cargo", "cmake", "git", "nvim" },
        "wsl_tools: per profile"
      )
      eq(
        commit.wsl_tools(proj .. "/nowhere", nil),
        { "git", "nvim" },
        "wsl_tools: without a pipeline nvim and git"
      )
      vim.fn.delete(proj, "rf")
    end
    eq(
      where({ "HEAD", "--quick" }, {}, true, true),
      { true },
      "wsl: quick on Windows with WSL2 goes there"
    )
    eq(where({ "HEAD" }, {}, true, true), { false }, "wsl: a full check stays where it was asked")
    eq(where({ "HEAD", "--wsl" }, {}, true, true), { true }, "wsl: --wsl as given")
    eq(
      where({ "HEAD", "--quick", "--no-wsl" }, {}, true, true),
      { false },
      "wsl: --no-wsl keeps quick on Windows"
    )
    eq(
      where({ "HEAD", "--quick" }, { CI = "true" }, true, true),
      { false },
      "wsl: never under a CI service"
    )
    eq(
      where({ "HEAD", "--quick" }, {}, false, false),
      { false },
      "wsl: not on Linux or macOS, silently"
    )
    local no_wsl = where({ "HEAD", "--quick" }, {}, true, false)
    eq(no_wsl[1], false, "wsl: Windows without wsl.exe stays on Windows ...")
    has(no_wsl[2], "no WSL2 here", "wsl: ... and says so")
    eq(
      where({ "--repos-root=x", "--since=1.day.ago", "--quick" }, {}, true, true),
      { false },
      "wsl: not with --repos-root"
    )
    commit.wsl_probe, commit.wsl_missing = saved_probe, saved_missing
    -- `CI` comes from the trust environment of the entry (scripts/testing.lua does not put it into sv.env)
    eq(
      commit.wsl_env({ env = {}, trust = { env = { CI = "true" } } }),
      { CI = "true" },
      "wsl: CI from the entry's trust environment"
    )
    eq(
      commit.wsl_env({ env = { CI = "1" } }),
      { CI = "1" },
      "wsl: CI from sv.env (a caller of main)"
    )
    eq(commit.wsl_env({}), {}, "wsl: no environment, no CI")

    -- the queue (testing.queue): a commit that runs takes its turn, a kept result waits for nobody. A fresh module:
    -- the run that hosts this spec may hold the real queue in this process.
    local saved_queue = package.loaded["testing.queue"]
    package.loaded["testing.queue"] = nil
    local fresh = require("testing.queue")
    fresh.MAX_WAIT_MS = 0
    local lock = tmp .. "/heavy.lock"
    local lf = assert(io.open(lock, "wb"))
    lf:write(vim.json.encode({
      pid = vim.uv.os_getppid(),
      token = "other",
      started = os.time(),
      what = "another session's suite",
    }))
    lf:close()
    local said = {}
    local qargs = commit.parse({ ("e"):rep(40), "--", "--cached" })
    qargs.state_dir = tmp
    qargs.queue = { path = lock, off = false }
    qargs.queue_say = function(s)
      said[#said + 1] = s
    end
    r = commit.check(tmp, ("e"):rep(40), qargs, function() end)
    eq(r.verdict, "infra", "queue: a commit that has to run waits (and gives up at once here)")
    has(r.problems[1], "queue:", "queue: ... and says why")
    has(r.problems[1], "another session's suite", "queue: names what it waited for")
    -- the clean full result of ("d"):rep(40) above is kept: it needs no turn
    r = commit.check(tmp, ("d"):rep(40), qargs, function() end)
    eq({ r.verdict, r.reused }, { "clean", true }, "queue: a kept result waits for nobody")
    -- `--quick` has a lane of its own: the full run holding the heavy lock does not hold it up ...
    local q_args = commit.parse({ ("1"):rep(40), "--quick", "--", "--cached" })
    q_args.state_dir = tmp
    q_args.queue = { path = lock, off = false }
    q_args.queue_say = qargs.queue_say
    r = commit.check(tmp, ("1"):rep(40), q_args, function() end)
    eq(r.verdict, "nothing-affected", "queue: a quick run passes a held heavy lock")
    -- ... another quick run does
    local quick_lock = fresh.lane(q_args.queue, "quick").path
    eq(
      quick_lock,
      tmp .. "/heavy-quick.lock",
      "queue: the quick lane is a lock file beside the heavy one"
    )
    local ql = assert(io.open(quick_lock, "wb"))
    ql:write(vim.json.encode({
      pid = vim.uv.os_getppid(),
      token = "other-quick",
      started = os.time(),
      what = "another session's quick run",
    }))
    ql:close()
    r = commit.check(tmp, ("2"):rep(40), q_args, function() end)
    eq(r.verdict, "infra", "queue: a quick run waits for another quick run")
    has(r.problems[1], "another session's quick run", "queue: ... and names it")
    eq(fresh.lane(nil, "quick"), nil, "queue: a library call without a queue has no lane")
    os.remove(quick_lock)
    package.loaded["testing.queue"] = saved_queue
    os.remove(lock)

    snapshot.create, snapshot.remove, commit.run_ci = saved.create, saved.remove, saved.run_ci
    snapshot.parent, snapshot.changed_files = saved_parent, saved_changed
    vim.fn.delete(tree, "rf")
    vim.fn.delete(tmp, "rf")
  end

  -- a time limit or a crash: compared neither as known nor as a partner
  do
    local function doc(...)
      local findings = {}
      for _, text in ipairs({ ... }) do
        findings[#findings + 1] =
          { file = "TESTS/a_spec.lua", spec = "TESTS/a_spec.lua", text = text }
      end
      return { steps = { { name = "suite", state = "red", findings = findings } } }
    end
    local function counts(head, base)
      local r = baseline.classify(head, base)
      return { #r.new, #r.known, #r.unseen }
    end
    eq(counts(doc("timeout a: slow"), doc("timeout a: slow")), { 0, 0, 1 }, "abort: at both ends")
    eq(counts(doc("crash a: gone"), doc("fail b: no")), { 1, 0, 0 }, "abort: new at the commit")
    eq(counts(doc("fail b: no"), doc("timeout a: slow")), { 0, 0, 1 }, "abort: at the base only")
    eq(
      counts(doc("fail b: no", "crash a: gone"), doc("fail b: no", "crash a: gone")),
      { 0, 1, 1 },
      "abort: what ran before it at both ends is known"
    )
    eq(
      counts(doc("fail c: other"), doc("fail b: no")),
      { 0, 1, 0 },
      "abort: none, the pairing stays"
    )
  end
end
