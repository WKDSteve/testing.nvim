-- TESTS/testing/ci_commit_base_unrun_spec.lua -- `ci commit -- -x` / `--maxfail` / `--time-budget`: the options hold
-- for the run at the base too. A finding whose spec file did not run to the end there is not known to be new: the
-- commit is `unclassified`, not a `regression`. A finding in a file the base did run stays one.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

return function(H)
  local S = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
      .. "/ci_commit_support.lua"
  ).new(H, "cu")
  local eq, has, call = S.eq, S.has, S.call
  local commit = require("testing.ci.commit")

  do
    local function item(step, file)
      return { step = step, file = file, spec = file, text = "boom" }
    end
    local items = { item("suite", "TESTS/a_spec.lua"), item("suite", "TESTS/b_spec.lua") }
    local function split(step)
      local compared, unchecked = commit.split_unchecked(items, { steps = { step } })
      return { #compared, #unchecked }
    end
    eq(split({ name = "suite" }), { 2, 0 }, "a complete base: all compared")
    eq(
      split({ name = "suite", unrun = 1, incomplete = { "TESTS/b_spec.lua" } }),
      { 1, 1 },
      "only the file the base did not finish is unchecked"
    )
    eq(split({ name = "suite", unrun = 1 }), { 0, 2 }, "unrun files without names: none is sure")
  end

  -- a.txt, a2.txt and b.txt make their case red without the specs being touched
  local CHECK = "local function green(path)\n  local f = assert(io.open(path, 'rb'))\n"
    .. "  local t = f:read('*a')\n  f:close()\n  return not t:find('red')\nend\n"
  local A = CHECK
    .. "describe('a', function()\n  it('one', function()\n    assert(green('a.txt'), 'one fails')\n  end)\n"
    .. "  it('two', function()\n    assert(green('a2.txt'), 'two fails')\n  end)\nend)\n"
  local B = CHECK
    .. "describe('b', function()\n  it('one', function()\n    assert(green('b.txt'), 'b fails')\n  end)\nend)\n"
  local root = S.project("proj", {
    ["a.txt"] = "red\n",
    ["a2.txt"] = "red\n",
    ["b.txt"] = "green\n",
    ["TESTS/a_spec.lua"] = A,
    ["TESTS/b_spec.lua"] = B,
  })
  local c2 = S.commit(root, { ["a2.txt"] = "green\n", ["b.txt"] = "red\n" }, "fix one, break b")
  do
    local full = call(root, c2, "--agent")
    has(full.first, "REGRESSION 1 new", "without a limit: b is a regression")
  end

  -- two failures allowed: at the commit they are a and b, at the base both are in a, and b never starts there
  do
    local r = call(root, c2, "--agent", "--force", "--", "--maxfail=2")
    eq(r.code, 1, "b did not run at the base: exit 1")
    has(r.first, "UNCLASSIFIED", "... not a regression")
    has(r.out, "not compared: TESTS/b_spec.lua", "... and the finding is named")
    local again = call(root, c2, "--agent", "--", "--maxfail=2")
    eq(again.out:find("(kept result)", 1, true), nil, "... and nothing was kept")
  end

  -- a file the base did run keeps its regression, whatever else the limit left out
  do
    local r = call(root, c2, "--agent", "--force", "--", "--maxfail=5")
    has(r.first, "REGRESSION", "b ran at the base: a regression stays one")
  end

  S.cleanup()
end
