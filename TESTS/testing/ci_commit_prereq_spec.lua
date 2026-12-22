-- TESTS/testing/ci_commit_prereq_spec.lua -- `testing ci commit` on a pipeline of process steps where a later step needs
-- what an earlier one leaves in the tree (an install before a check): the base runs the steps before a red one first,
-- so a check that turns red is a regression rather than "known" because it cannot run alone at the base; and when such
-- a step does not pass at the base, the comparison is unclassified instead of known.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-commit-prereq")
  local ok, eq, has, call = H.ok, S.eq, S.has, S.call
  local commit = require("testing.ci.commit")

  -- the unit: which steps the base runs first
  do
    local pipeline = {
      steps = {
        fmt = {},
        stylua = { preset = "stylua" },
        install = {},
        suite = { inprocess = "run" },
        check = {},
        after = {},
        gone = {},
      },
    }
    local doc = {
      steps = {
        { name = "fmt", state = "green" },
        { name = "stylua", state = "green" },
        { name = "gone", state = "skipped" },
        { name = "suite", state = "red" },
        { name = "install", state = "green" },
        { name = "check", state = "red" },
        { name = "after", state = "green" },
      },
    }
    eq(
      commit.prereq_steps({ "suite", "check" }, doc, pipeline),
      { "fmt", "install" },
      "the process steps before the last red step: not skipped, not red, not in process, no linter"
    )
    eq(
      commit.prereq_steps({ "suite" }, doc, pipeline),
      { "fmt" },
      "a red suite: the process steps before it (mdview.nvim@a9927d3: its sheets need what `relay` builds)"
    )
    eq(commit.prereq_steps({ "check" }, doc, nil), {}, "an unreadable pipeline: nothing is added")

    -- the presets that start the apps of the tree run in process too
    for _, preset in ipairs({ "sheets", "check-start" }) do
      eq(
        commit.prereq_steps({ preset }, {
          steps = {
            { name = "install", state = "green" },
            { name = "suite", state = "green" },
            { name = preset, state = "red" },
          },
        }, {
          steps = {
            install = {},
            suite = { inprocess = "run" },
            [preset] = { inprocess = preset },
          },
        }),
        { "install" },
        preset .. ": the process steps before it"
      )
    end

    -- a base that lacks a preparation of the commit runs those of its own profile
    local base = {
      default = "app",
      profiles = { app = { "old-install", "suite", "fmt", "check", "after" } },
      steps = {
        ["old-install"] = {},
        suite = { inprocess = "run" },
        fmt = {},
        check = {},
        after = {},
      },
    }
    eq(
      commit.base_own_prereqs({ "check" }, { "fmt", "install" }, base, "app"),
      { "old-install" },
      "base_own_prereqs: a preparation is missing: the base's own, not those named already"
    )
    eq(
      commit.base_own_prereqs({ "check" }, { "fmt" }, base, nil),
      {},
      "base_own_prereqs: the base has them all: nothing more"
    )
    eq(
      commit.base_own_prereqs({ "check" }, { "install" }, nil, "app"),
      {},
      "base_own_prereqs: an unreadable pipeline: nothing"
    )
    eq(
      commit.base_own_prereqs({ "check" }, { "install" }, base, "nope"),
      {},
      "base_own_prereqs: a profile the base does not have: nothing"
    )
    eq(
      commit.in_run_order({ "old", "install", "fmt", "check" }, doc),
      { "old", "fmt", "install", "check" },
      "in_run_order: the order of the commit's run, unknown steps first"
    )
  end

  local nvim = vim.v.progpath
  local INSTALL = "local root = _G.arg[1]\n"
    .. "local f = assert(io.open(root .. '/install.txt', 'rb'))\n"
    .. "local t = f:read('*a')\nf:close()\n"
    .. "if t:find('red') then io.stderr:write('install is red\\n') os.exit(1) end\n"
    .. "local o = assert(io.open(root .. '/built.txt', 'wb'))\no:write('built\\n')\no:close()\n"
  local CHECK = "local root = _G.arg[1]\n"
    .. "if not io.open(root .. '/built.txt', 'rb') then io.stderr:write('not built\\n') os.exit(1) end\n"
    .. "local f = assert(io.open(root .. '/gate.txt', 'rb'))\n"
    .. "local t = f:read('*a')\nf:close()\n"
    .. "if t:find('red') then io.stderr:write('check is red\\n') os.exit(1) end\n"
  local function step(script)
    return ("{ run = { %q, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', %q, '${root}' } }"):format(
      nvim,
      script
    )
  end
  local CFG = (
    "return { plugin = 'proj', minit = false, guards = { fs = 'off' }, ci = { default = 'app', "
    .. "profiles = { app = { 'install', 'check' } }, steps = { install = %s, check = %s } } }\n"
  ):format(step("install.lua"), step("check.lua"))
  local function project(name, install)
    return S.project(name, {
      [".testing.lua"] = CFG,
      ["install.lua"] = INSTALL,
      ["check.lua"] = CHECK,
      ["install.txt"] = install .. "\n",
      ["gate.txt"] = "green\n",
    })
  end

  do
    local root, c1 = project("proj", "green")
    local r1 = call(root, c1, "--agent")
    eq(r1.code, 0, "install then check, both green: exit 0 (" .. r1.out .. ")")
    local c2 = S.commit(root, { ["gate.txt"] = "red\n" }, "turn the check red")
    local r2 = call(root, c2, "--agent")
    eq(r2.code, 1, "the check turns red: exit 1, the base installs first (" .. r2.out .. ")")
    has(r2.first, "REGRESSION 1 new", "... a regression, not known")
    has(r2.out, "  new   check: red", "... the check is new")
    local c3 =
      S.commit(root, { ["lua/proj/x.lua"] = "return 1\n" }, "a change, the check stays red")
    local r3 = call(root, c3, "--agent")
    eq(r3.code, 0, "the check stays red: exit 0 (" .. r3.out .. ")")
    has(r3.first, "KNOWN-RED 0 new, 1 known", "... known-red")
  end

  do
    local root = project("broken", "red")
    local c2 = S.commit(
      root,
      { ["install.txt"] = "green\n", ["gate.txt"] = "red\n" },
      "install fixed, check red"
    )
    local r = call(root, c2, "--agent")
    eq(r.code, 1, "an install red at the base: exit 1 (" .. r.out .. ")")
    has(r.first, "UNCLASSIFIED", "... the red check cannot be compared")
    has(
      r.out,
      "a step before the red ones did not pass at the base: install (red)",
      "... and the report says why"
    )
  end

  -- a commit that renames the preparation: the base prepares with its own step, and the check that turns red is new
  do
    local run_ci = commit.run_ci
    local root = project("renamed", "green")
    local renamed = CFG:gsub("'install', 'check'", "'setup', 'check'")
      :gsub("install = {", "['setup-more'] = { run = { 'git', '--version' } }, setup = {")
      :gsub("'setup', 'check'", "'setup', 'setup-more', 'check'")
    ok(renamed ~= CFG, "the fixture renames the step")
    local c2 = S.commit(
      root,
      { [".testing.lua"] = renamed, ["gate.txt"] = "red\n" },
      "rename install to setup, turn the check red"
    )
    local asked = {}
    commit.run_ci = function(snap, _, extra)
      if snap.sha == c2 then
        return 1,
          {
            profile = "app",
            steps = {
              { name = "setup", state = "green" },
              { name = "setup-more", state = "green" },
              { name = "check", state = "red" },
            },
          },
          ""
      end
      local names = vim.split(extra[#extra]:match("^%-%-step=(.+)$"), ",")
      asked[#asked + 1] = table.concat(names, ",")
      -- as `testing ci`: only the first unknown step is named
      for _, name in ipairs({ "setup", "setup-more" }) do
        if vim.tbl_contains(names, name) then
          return 2, { problems = { ("unknown step %s (steps: check, install)"):format(name) } }, ""
        end
      end
      local prepared = names[1] == "install"
      local steps = { { name = "check", state = prepared and "green" or "red" } }
      if prepared then
        table.insert(steps, 1, { name = "install", state = "green" })
      end
      return prepared and 0 or 1, { profile = "app", steps = steps }, ""
    end
    local r = call(root, c2, "--agent")
    commit.run_ci = run_ci
    eq(asked[#asked], "install,check", "a renamed preparation: the base runs its own first")
    has(r.first, "REGRESSION 1 new", "... a regression, not known")
    has(r.out, "not at the base: setup", "... and the report names the step the base lacks")
    has(r.out, "not at the base: setup-more", "... and the second one, found by a run of its own")
  end

  -- the preset `sheets` runs in process, but its apps need the tree the steps before it prepared
  -- (testing-desktop@af5c896, 2026-12-21: the base ran `sheets` alone, was red for want of node_modules: KNOWN-RED)
  do
    local run_ci = commit.run_ci
    local cfg = CFG:gsub("'install', 'check'", "'install', 'sheets'")
    local root = S.project("sheets", {
      [".testing.lua"] = cfg,
      ["install.lua"] = INSTALL,
      ["install.txt"] = "green\n",
      ["gate.txt"] = "green\n",
    })
    local c2 = S.commit(root, { ["gate.txt"] = "red\n" }, "break a sheet")
    local base_install, asked = "green", ""
    commit.run_ci = function(snap, _, extra)
      if snap.sha == c2 then
        return 1,
          {
            profile = "app",
            steps = {
              { name = "install", state = "green" },
              { name = "sheets", state = "red", findings = {} },
            },
          },
          ""
      end
      local steps = {}
      for _, a in ipairs(extra) do
        asked = a:match("^%-%-step=(.+)$") or asked
      end
      local prepared = asked:find("install", 1, true) ~= nil and base_install == "green"
      if asked:find("install", 1, true) then
        steps[1] = { name = "install", state = base_install }
      end
      steps[#steps + 1] = { name = "sheets", state = prepared and "green" or "red", findings = {} }
      return prepared and 0 or 1, { profile = "app", steps = steps }, ""
    end
    local r = call(root, c2, "--agent")
    eq(asked, "install,sheets", "sheets: the base installs first")
    has(r.first, "REGRESSION 1 new", "sheets: red at the commit only: a regression")
    base_install = "red"
    r = call(root, c2, "--agent", "--force")
    has(r.first, "UNCLASSIFIED", "sheets: the base could not be prepared: not known-red")
    has(r.out, "install (red)", "sheets: ... and says which step")
    commit.run_ci = run_ci
  end

  S.cleanup()
end
