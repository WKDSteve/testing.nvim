-- TESTS/testing/sheet_call_spec.lua -- the step `call` of a sheet and a case: a function of the project is called in
-- the child editor and its first result compared (`returns`, `matcher`), with the targets of a module of the engine
-- rpc. The real run calls `testing.case.compact` of this checkout.
-- @cache-allow spawn
return function(H)
  local eq, ok = H.eq, H.ok
  local case = require("testing.case")
  local sheet = require("testing.sheet")

  local here = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
  local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(here)))

  local function load(step, engine)
    local s = { id = "c", title = "T", engine = engine, steps = { step } }
    return sheet.validate(s)
  end
  local function refused(step, needle, msg)
    local s, why = load(step)
    ok(
      s == nil and tostring(why):find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(why) .. ")"
    )
  end
  local f = { require = "testing.case", fn = "compact" }
  ok(load({ call = f }), "a call without a check loads")
  ok(load({ call = f, args = { 1 }, returns = "1", save = "R" }), "with all fields loads")
  ok(load({ call = f, returns = false }), "a boolean result loads")
  refused({ call = f, expect = "true" }, "two actions", "call and expect are two actions")
  refused({ call = "compact" }, "must be a table", "the function is a table")
  refused({ call = { require = "a" } }, "call.fn", "a function has a name")
  refused({ call = { fn = "a" } }, "call.require", "a function has a module")
  refused(
    { call = { require = "a", fn = "b", extra = 1 } },
    "unknown field extra",
    "no other field"
  )
  refused({ call = f, args = { a = 1 } }, "args", "args is a list")
  refused({ call = f, matcher = "like" }, "matcher", "an unknown matcher")
  refused({ call = f, matcher = "eq", returns = {} }, "identity", "eq on a table never holds")
  refused({ call = f, matcher = "type", returns = "int" }, "Lua type", "type names a Lua type")
  refused({ call = f, matcher = "error", returns = 1 }, "message", "an error is matched by text")
  refused({ call = f, save = "end" }, "keyword", "save is no keyword")
  refused({ call = f, matcher = "error", save = "R" }, "nothing to keep", "no result to save")
  refused({ expect = "true", returns = 1 }, "belong to a call step", "returns without a call")
  refused({ expect = "true", save = "R" }, "belong to a call step", "save without a call")
  local s, why = load({ call = f }, "browser")
  ok(
    s == nil and tostring(why):find("call", 1, true),
    "call is no step of a page: " .. tostring(why)
  )
  eq(sheet.value_text(f), "testing.case.compact", "a function is named")

  -- a module of the engine rpc names functions; the arguments and the result are data, even if they look like a use
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-call"
  vim.fn.mkdir(root .. "/TESTS/cases", "p")
  local function write(rel, text)
    local h = assert(io.open(root .. "/" .. rel, "wb"))
    h:write(text)
    h:close()
    return root .. "/" .. rel
  end
  write(
    "TESTS/cases/enc.module.json",
    '{"schema":"testing-case/1","kind":"module","id":"enc","engine":"rpc","targets":'
      .. '{"compact":{"require":"testing.case","fn":"compact"}}}'
  )
  local function case_file(id, steps)
    return write(
      "TESTS/cases/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"t","engine":"rpc","steps":[%s]}'):format(
        id,
        steps
      )
    )
  end
  local use = '{"module":"enc","target":"compact"}'
  local green = case_file(
    "green",
    table.concat({
      ('{"call":%s,"args":[{"b":2,"a":[1,true]}],"returns":"{\\"a\\":[1,true],\\"b\\":2}"}'):format(
        use
      ),
      ('{"call":%s,"args":[%s],"returns":"{\\"module\\":\\"enc\\",\\"target\\":\\"compact\\"}"}'):format(
        use,
        use
      ),
      ('{"call":%s,"args":[1],"matcher":"type","returns":"string","save":"R"}'):format(use),
      '{"expect":"R == \\"1\\""}',
      '{"call":{"require":"testing.case","fn":"decode"},"args":["{","x.case.json"],"matcher":"type","returns":"nil"}',
    }, ",")
  )
  local loaded, lerr = sheet.load(green)
  ok(loaded ~= nil, "the case loads: " .. tostring(lerr))
  if loaded then
    eq(loaded.steps[2].args, { { module = "enc", target = "compact" } }, "args stay data")
  end
  local function run(path)
    local sh = assert(sheet.load(path))
    return sheet.run(sh, { root = repo, ci = true })
  end
  local res = run(case_file(
    "green2",
    table.concat({
      ('{"call":%s,"args":[{"b":2,"a":[1,true]}],"returns":"{\\"a\\":[1,true],\\"b\\":2}"}'):format(
        use
      ),
      ('{"call":%s,"args":[1],"matcher":"type","returns":"string","save":"R"}'):format(use),
      '{"expect":"R == \\"1\\""}',
      '{"call":{"require":"testing.case","fn":"decode"},"args":["{","x.case.json"],"matcher":"type","returns":"nil"}',
      '{"call":{"require":"testing.case","fn":"step_order"},"args":[1],"matcher":"error","returns":"number"}',
    }, ",")
  ))
  eq({ res.status, res.failures }, { "pass", {} }, "real functions are called and compared")

  local red = run(
    case_file("red", ('{"call":%s,"args":[1],"returns":"2","note":"wrong on purpose"}'):format(use))
  )
  ok(not red.ok, "a wrong expectation is red")
  local msg = red.failures[1] or ""
  ok(
    msg:find('want "2", got "1"', 1, true) ~= nil and msg:find("wrong on purpose", 1, true) ~= nil,
    "the failure says what was wanted and what came: " .. msg
  )
  local quiet = run(case_file("noraise", ('{"call":%s,"args":[1],"matcher":"error"}'):format(use)))
  ok(
    not quiet.ok and (quiet.failures[1] or ""):find("expected an error", 1, true) ~= nil,
    "no error where one is expected: " .. tostring(quiet.failures[1])
  )
  local gone = run(case_file("gone", '{"call":{"require":"testing.case","fn":"nope"}}'))
  ok(
    not gone.ok and (gone.failures[1] or ""):find("no function of that name", 1, true) ~= nil,
    "an unknown function: " .. tostring(gone.failures[1])
  )
  local taken = run(case_file("taken", ('{"call":%s,"args":[1],"save":"string"}'):format(use)))
  ok(
    not taken.ok and (taken.failures[1] or ""):find("exists already", 1, true) ~= nil,
    "save does not take over a global: " .. tostring(taken.failures[1])
  )

  -- "output as .sheet.lua": the same steps as data of a sheet, loaded back without loss
  local doc = assert(case.read(green))
  local resolved = assert(case.to_sheet(doc, root .. "/TESTS/cases"))
  local lua = write("TESTS/cases/green.sheet.lua", "return " .. vim.inspect(resolved) .. "\n")
  local back, berr = sheet.load(lua)
  ok(back ~= nil, "the sheet loads: " .. tostring(berr))
  eq(back and back.steps, loaded and loaded.steps, "the steps are the same")

  vim.fn.delete(root, "rf")
end
