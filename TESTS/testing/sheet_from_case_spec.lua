-- TESTS/testing/sheet_from_case_spec.lua -- `testing sheets lua`: a test case of the editor as a hand-written sheet. The
-- sheet says what the case says (each example of the schema), ends as the case ends, green and red, and a case it
-- cannot say is named and refused. A file that exists stays as it is.
return function(H)
  local eq, ok = H.eq, H.ok
  local cli = require("testing.cli")
  local sheet = require("testing.sheet")

  local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local repo = vim.fs.dirname(vim.fs.dirname(here))
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-as-sheet"
  local function write(rel, text)
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. rel), "p")
    local f = assert(io.open(root .. "/" .. rel, "wb"))
    f:write(text)
    f:close()
    return root .. "/" .. rel
  end
  local function read(path)
    local f = io.open(path, "rb")
    local text = f and f:read("*a")
    if f then
      f:close()
    end
    return text
  end
  local function lua(...)
    local out, err = {}, {}
    local code = cli.main({ "sheets", "lua", ... }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    })
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end
  local function has(text, needle, msg)
    ok(
      type(text) == "string" and text:find(needle, 1, true) ~= nil,
      ("%s: %q in %s"):format(msg, needle, tostring(text))
    )
  end
  ---What a sheet says, without where it lies.
  local function said(s)
    s.path = nil
    return s
  end
  ---@param id string
  ---@param steps string[]
  ---@param head? string
  local function case_file(id, steps, head)
    return write(
      "TESTS/cases/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"T","engine":"rpc"%s,"steps":[%s]}'):format(
        id,
        head and "," .. head or "",
        table.concat(steps, ",")
      )
    )
  end

  -- 1. every example of the schema, whatever its engine ----------------------------------------------------------------
  local seen = 0
  for name in vim.fs.dir(repo .. "/schemas/testing-case/1/examples") do
    if name:sub(-#".case.json") == ".case.json" then
      seen = seen + 1
      local path = repo .. "/schemas/testing-case/1/examples/" .. name
      local r = lua(path)
      eq({ r.code, r.err }, { 0, "" }, name .. " is printed whole")
      local back = sheet.load_text(r.out, name)
      ok(
        back ~= nil and vim.deep_equal(said(back), said(assert(sheet.load(path)))),
        name .. ": the same sheet"
      )
      ok(
        not r.out:find('"module"', 1, true) and not r.out:find("module = ", 1, true),
        name .. ": no module left"
      )
    end
  end
  ok(seen >= 2, "the examples were found: " .. seen)

  -- 2. the same result as the case, green and red -----------------------------------------------------------------------
  write("TESTS/minimal_init.lua", "vim.opt.rtp:prepend(vim.fn.getcwd())\n")
  local steps = {
    '{"lua":"vim.g.a = 1\\nvim.g.b = \\"x]]y\\\\\\\\\\"\\n","note":"two lines, \\"quoted\\""}',
    '{"expect":"vim.g.a == 1 and vim.g.b == \\"x]]y\\\\\\\\\\""}',
  }
  local function outcome(path)
    local s, why = sheet.load(path)
    ok(s ~= nil, "loads: " .. tostring(why))
    local res = s and sheet.run(s, { root = root, ci = true }) or {}
    return { res.status, res.failures }
  end
  local green =
    case_file("green", steps, '"feature":"demo.values","files":{"a b.txt":["one","two"],"end":"x"}')
  local target = root .. "/TESTS/sheets/green.sheet.lua"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local wrote = lua(green, "--out", target)
  eq({ wrote.code, wrote.err }, { 0, "" }, "written")
  has(wrote.out, "delete the case", "says that both are there now")
  local text = read(target)
  has(text, '  feature = "demo.values",', "the feature stays")
  has(text, "lua = [=[\nvim.g.a = 1\n", "a chunk of several lines reads as one")
  has(
    text,
    'files = { ["a b.txt"] = { "one", "two" }, ["end"] = "x" },',
    "names that need it are quoted"
  )
  eq(outcome(green), { "pass", {} }, "the case is green")
  eq(outcome(target), { "pass", {} }, "and so is the sheet")

  steps[#steps + 1] = '{"expect":"vim.g.a == 2","note":"wrong"}'
  local red = case_file("red", steps)
  local red_sheet = root .. "/TESTS/sheets/red.sheet.lua"
  eq(lua(red, "--out", red_sheet).code, 0, "a red case is written too")
  local was = outcome(red)
  eq(was[1], "fail", "the case is red")
  eq(outcome(red_sheet), was, "the sheet is red with the same failure")

  -- 3. what is refused ---------------------------------------------------------------------------------------------------
  local again = lua(green, "--out", target)
  eq(again.code, 2, "a file that exists is not written over")
  has(again.err, "never overwritten", "and it says so")
  eq(read(target), text, "it is what it was")
  local call = '{"call":{"require":"vim.fs","fn":"basename"},"args":[%s]}'
  local empty = case_file("empty", { call:format('{"a":{}}') })
  local r = lua(empty, "--out", root .. "/TESTS/sheets/empty.sheet.lua")
  eq(r.code, 2, "an empty object among the arguments has no form in a sheet")
  has(r.err, "steps[1].args", "it is named")
  eq(read(root .. "/TESTS/sheets/empty.sheet.lua"), nil, "nothing was written")
  eq(lua(case_file("list", { call:format('"a",[]') })).code, 0, "an empty list has one")
  local wrong = lua(green, "--out", root .. "/TESTS/sheets/green.lua")
  eq(wrong.code, 2, "only a *.sheet.lua is run as a sheet")
  has(wrong.err, "*.sheet.lua", "says which name")
  has(lua().err, "usage: testing sheets lua", "without a file: the usage")
  eq(lua(case_file("bad", { '{"nope":1}' })).code, 2, "a case that does not load")

  vim.fn.delete(root, "rf")
end
