-- TESTS/testing/ci_commit_prereq_spec.lua -- `testing ci commit` on a pipeline of process steps where a later step needs
-- what an earlier one leaves in the tree (an install before a check): the base runs the steps before a red one first,
-- so a check that turns red is a regression rather than "known" because it cannot run alone at the base; and when such
-- a step does not pass at the base, the comparison is unclassified instead of known.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "ci-commit-prereq")
  local eq, has, call = S.eq, S.has, S.call
  local commit = require("testing.ci.commit")

  -- the unit: which steps the base runs first
  do
    local pipeline = {
      steps = {
        fmt = {},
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
      "the process steps before the last red process step, not skipped, not red, not in process"
    )
    eq(
      commit.prereq_steps({ "suite" }, doc, pipeline),
      {},
      "a red in-process step alone needs nothing before it"
    )
    eq(commit.prereq_steps({ "check" }, doc, nil), {}, "an unreadable pipeline: nothing is added")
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

  S.cleanup()
end
