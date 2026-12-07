-- TESTS/testing/kit_patch_spec.lua -- `kit.patch`, `kit.env`, `kit.module` (B2): replace a field, environment
-- variables or a module until the case (or the kit.scope) ends, also when it raised; patching one field again and
-- again puts the first value back. Nothing is changed when nothing would put it back.

-- The spec sets and removes its own environment variables (TESTING_KIT_PATCH_*), and checks the process sees them.
-- @cache-env TESTING_KIT_PATCH_A TESTING_KIT_PATCH_B TESTING_KIT_PATCH_C

---@diagnostic disable: need-check-nil, param-type-mismatch

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/child_support.lua")
  local assert_mod = require("testing.core.assert")
  local kit = require("testing.kit")

  -- ── kit.patch ──
  local t = { f = "orig", n = 1 }
  kit.scope(function()
    eq(kit.patch(t, "f", "one"), "orig", "returns the value it replaced")
    eq(t.f, "one")
    eq(kit.patch(t, "f", "two"), "one")
    kit.patch(t, "f", nil)
    eq(t.f, nil, "a field can be patched to nil")
    kit.patch(t, "new", true)
  end)
  eq(t, { f = "orig", n = 1 }, "patched again and again: the first value is back, a new field gone")

  local select = vim.ui.select
  local okr = pcall(kit.scope, function()
    kit.patch(vim.ui, "select", function(_, _, on_choice)
      on_choice(nil)
    end)
    ok(vim.ui.select ~= select)
    error("the case raises")
  end)
  ok(not okr)
  ok(vim.ui.select == select, "vim.ui.select is back after the error")

  local a = assert_mod.new({ kit = true })
  a.begin_case({ file = "x", name = "patch" })
  kit.patch(t, "n", 2)
  eq(t.n, 2)
  a.end_case()
  eq(t.n, 1, "the case ended: the field is back")

  ok(not pcall(kit.patch, "x", "k", 1), "the target is a table")
  ok(not pcall(kit.patch, {}, nil, 1), "the key is not nil")

  -- ── kit.env ──
  vim.env.TESTING_KIT_PATCH_A = "was"
  vim.env.TESTING_KIT_PATCH_B = nil
  vim.env.TESTING_KIT_PATCH_C = "gone soon"
  kit.scope(function()
    local prev = kit.env({
      TESTING_KIT_PATCH_A = "now",
      TESTING_KIT_PATCH_B = 42,
      TESTING_KIT_PATCH_C = vim.NIL,
    })
    eq(
      prev,
      { TESTING_KIT_PATCH_A = "was", TESTING_KIT_PATCH_C = "gone soon" },
      "the previous values"
    )
    eq(vim.env.TESTING_KIT_PATCH_A, "now")
    eq(vim.env.TESTING_KIT_PATCH_B, "42", "a number is set as text")
    eq(vim.env.TESTING_KIT_PATCH_C, nil, "vim.NIL removes a variable")
    eq(
      os.getenv("TESTING_KIT_PATCH_A"),
      "now",
      "the process environment, what a child process inherits"
    )
    kit.env({ TESTING_KIT_PATCH_A = false })
    eq(vim.env.TESTING_KIT_PATCH_A, nil, "false removes a variable")
  end)
  eq(vim.env.TESTING_KIT_PATCH_A, "was", "back")
  eq(vim.env.TESTING_KIT_PATCH_B, nil, "a variable that was not set is removed again")
  eq(vim.env.TESTING_KIT_PATCH_C, "gone soon", "a removed variable is back")
  eq(os.getenv("TESTING_KIT_PATCH_B"), nil)
  vim.env.TESTING_KIT_PATCH_A = nil
  vim.env.TESTING_KIT_PATCH_C = nil

  ok(not pcall(kit.env, "x"), "vars is a table")
  ok(not pcall(kit.env, { ["A=B"] = "x" }), "a name has no =")
  -- a wrong value on purpose
  ---@type any
  local a_table = {}
  ok(
    not pcall(kit.env, { TESTING_KIT_PATCH_A = a_table }),
    "a value is a string, a number, false or vim.NIL"
  )
  eq(vim.env.TESTING_KIT_PATCH_A, nil, "nothing set for refused vars")

  -- ── kit.module ──
  local name = "testing_kit_patch_fixture_module"
  package.loaded[name] = { real = true }
  kit.scope(function()
    local fake = { fake = true }
    eq(kit.module(name, fake), { real = true }, "returns the entry it replaced")
    ok(require(name) == fake, "require gives the fake")
    kit.module(name, nil)
    eq(package.loaded[name], nil, "nil unloads")
  end)
  eq(package.loaded[name], { real = true }, "the real entry is back")
  package.loaded[name] = nil
  kit.scope(function()
    kit.module(name, { only = "now" })
  end)
  eq(package.loaded[name], nil, "a module that was not loaded is unloaded again")
  ok(not pcall(kit.module, "", {}), "a name is needed")

  -- ── through the runner: a case that raises does not leave its patch behind ──
  local root = S.new_root()
  local spec = table.concat({
    'local kit = require("testing.kit")',
    "_G.KIT_PATCH_FIXTURE = { value = 'orig' }",
    'describe("patch", function()',
    '  it("raises with a patch", function()',
    '    kit.patch(_G.KIT_PATCH_FIXTURE, "value", "patched")',
    '    kit.env({ TESTING_KIT_PATCH_A = "in case 1" })',
    '    error("boom")',
    "  end)",
    '  it("sees everything back", function()',
    '    assert.are.equal("orig", _G.KIT_PATCH_FIXTURE.value)',
    "    assert.is_nil(vim.env.TESTING_KIT_PATCH_A)",
    "  end)",
    "end)",
  }, "\n")
  local files = S.project(root, { ["TESTS/p_spec.lua"] = spec }, { "TESTS/p_spec.lua" }, "busted")
  local report = require("testing.run.inproc").run({ root = root, files = files })
  local statuses = {}
  for _, c in ipairs(report.result.cases) do
    statuses[#statuses + 1] = c.name .. ":" .. c.status
  end
  eq(
    statuses,
    { "raises with a patch:error", "sees everything back:pass" },
    vim.inspect(report.result.cases)
  )
  _G.KIT_PATCH_FIXTURE = nil

  -- ── without a runner and without a scope: refused, nothing changed ──
  local script = root .. "/standalone.lua"
  S.write(
    script,
    table.concat({
      ("local repo = %q"):format(S.repo),
      'package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path',
      'local kit = require("testing.kit")',
      "local t = { f = 1 }",
      "local ok1, e1 = pcall(kit.patch, t, 'f', 2)",
      "local ok2 = pcall(kit.env, { TESTING_KIT_PATCH_A = 'x' })",
      "local ok3 = pcall(kit.module, 'm', {})",
      "io.write(tostring(ok1), '|', tostring(t.f), '|', tostring(e1):find('needs a case', 1, true) and 'said' or tostring(e1),",
      "  '|', tostring(ok2), '|', tostring(vim.env.TESTING_KIT_PATCH_A), '|', tostring(ok3), '|', tostring(package.loaded.m), '\\n')",
    }, "\n")
  )
  local res = vim
    .system(
      { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
      { text = true }
    )
    :wait()
  has(
    ((res.stdout or "") .. (res.stderr or "")):gsub("\r", ""),
    "false|1|said|false|nil|false|nil\n"
  )

  S.cleanup()
end
