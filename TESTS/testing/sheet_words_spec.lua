-- TESTS/testing/sheet_words_spec.lua -- the shared check words of a sheet's child editor (`testing.sheet.words`): each
-- word of the catalog (`testing.sheet.catalog` WORDS, `testing call steps`) is a function of the module and back, and
-- in a real child, set up by `setup = { module = "testing.sheet.words" }`, each does what its description says. A
-- global the child already has (a repository's own `_helpers.lua`) is left alone.
-- It starts child editors in the temp directory.
-- @cache-allow spawn
return function(H)
  local eq, ok = H.eq, H.ok
  local sheet = require("testing.sheet")
  local catalog = require("testing.sheet.catalog")
  local words = require("testing.sheet.words")

  -- the catalog and the module: one list
  local named = {}
  for _, w in ipairs(catalog.WORDS) do
    named[w.name] = true
    eq(type(words[w.name]), "function", "the word " .. w.name .. " of the catalog is in the module")
  end
  for name, v in pairs(words) do
    if type(v) == "function" and name ~= "setup" and name ~= "names" then
      ok(named[name], "the module's word " .. name .. " is in the catalog")
    end
  end
  for _, need in ipairs({
    "noted",
    "forget",
    "text",
    "line",
    "on_screen",
    "floats",
    "float_text",
    "fresh",
  }) do
    ok(named[need], "the catalog has " .. need)
  end
  local doc = catalog.document()
  eq(#doc.words, #catalog.WORDS, "testing call steps names the words")

  -- in a child
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-sheet-words"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local minit = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  minit:write("-- nothing: the words come with testing.nvim on the child's runtimepath\n")
  minit:close()
  local function run(steps, extra)
    local s = { id = "w", title = "T", sizes = { { rows = 20, cols = 60 } }, steps = steps }
    s.setup = { module = "testing.sheet.words" }
    for k, v in pairs(extra or {}) do
      s[k] = v
    end
    return sheet.run(assert(sheet.validate(s)), { root = root, ci = false, update = false })
  end
  local res = run({
    { lua = "vim.notify('saved it')" },
    { expect = "noted('saved') and not noted('lost')" },
    { lua = "forget()" },
    { expect = "not noted('saved')" },
    { lua = "fresh('alpha one', 'beta two')" },
    {
      expect = "text() == 'alpha one\\nbeta two' and line() == 'alpha one' and line(2) == 'beta two'",
    },
    { wait = "on_screen('beta two')", timeout = 3000 },
    { expect = "not on_screen('gamma')" },
    { expect = "floats() == 0 and float_text() == ''" },
    {
      lua = "local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'in float' }) "
        .. "vim.api.nvim_open_win(b, false, { relative = 'editor', row = 1, col = 1, width = 10, height = 1 })",
    },
    { expect = "floats() == 1 and float_text() == 'in float'" },
    { expect = "has(text(), 'alpha') and eq({ 1 }, { 1 })" },
  })
  eq({ res.status, res.failures }, { "pass", {} }, "every word does what it says in a child")

  local red = run({ { lua = "fresh('x')" }, { expect = "eq(line(), 'y')" } })
  eq(red.status, "fail", "eq that does not hold fails the step")
  ok(
    (red.failures[1] or ""):find('got "x", wanted "y"', 1, true) ~= nil,
    "... and says what came: " .. tostring(red.failures[1])
  )

  -- a global of the child's own (a repository's `_helpers.lua`) is left alone
  local own = run({ { expect = "noted == 'mine' and type(text) == 'function'" } }, {
    requires = { { lua = "(function() _G.noted = 'mine' return true end)()", reason = "never" } },
  })
  eq(
    { own.status, own.failures },
    { "pass", {} },
    "an own global keeps its value, the others are set"
  )

  vim.fn.delete(root, "rf")
end
