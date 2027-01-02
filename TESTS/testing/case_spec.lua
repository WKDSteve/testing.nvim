-- TESTS/testing/case_spec.lua -- the test cases of the editor (`testing-case/1`, `testing.case`): the examples of the
-- schema are valid and canonical, the canonical form is the one docs/SHEETS.md describes, a case runs as the sheet it
-- stands for (its modules resolved, the step numbers of the file), and `testing.sheet` finds cases next to the sheets.
-- @cache-allow spawn
return function(H)
  local eq, ok = H.eq, H.ok
  local case = require("testing.case")
  local sheet = require("testing.sheet")
  local schema = require("testing.export.schema")

  local here = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
  local dir = vim.fs.normalize(here .. "/../../schemas/testing-case/1")
  local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    return text
  end
  local sdoc = vim.json.decode(read(dir .. "/testing-case.schema.json"))
  local function valid(doc)
    local _, problems = schema.validate(sdoc, doc)
    return problems
  end

  -- the examples: valid against the schema, and written back byte for byte
  local examples = {
    "sign-in.case.json",
    "float.case.json",
    "in-tmux.case.json",
    "order.case.json",
    "login.module.json",
    "smoke.list.json",
  }
  for _, name in ipairs(examples) do
    local path = dir .. "/examples/" .. name
    local text = read(path)
    local doc, err = case.decode(text, path)
    ok(doc ~= nil, name .. ": decodes (" .. tostring(err) .. ")")
    eq(valid(doc or {}), {}, name .. ": valid against testing-case/1")
    eq(doc and case.encode(doc), text, name .. ": the canonical form is the file")
  end

  -- a module with targets inside iframes is testing-case/2, with its own schema
  do
    local two = vim.fs.normalize(dir .. "/../2")
    local path = two .. "/examples/embed.module.json"
    local text = read(path)
    local doc, err = case.decode(text, path)
    ok(doc ~= nil, "embed.module.json: decodes (" .. tostring(err) .. ")")
    local sdoc2 = vim.json.decode(read(two .. "/testing-case.schema.json"))
    local _, problems = schema.validate(sdoc2, doc or {})
    eq(problems, {}, "embed.module.json: valid against testing-case/2")
    eq(doc and case.encode(doc), text, "embed.module.json: the canonical form is the file")
  end

  -- what the schema refuses
  local function problems_of(text)
    return #valid(vim.json.decode(text))
  end
  ok(
    problems_of('{"schema":"testing-case/1","kind":"other","id":"a","title":"t"}') > 0,
    "an unknown kind"
  )
  ok(
    problems_of('{"schema":"testing-case/1","kind":"case","id":"a","title":"t","steps":[]}') > 0,
    "a case names its engine"
  )
  ok(
    problems_of(
      '{"schema":"testing-case/1","kind":"case","id":"a","title":"t","engine":"rpc","steps":[{}]}'
    ) > 0,
    "an empty step"
  )
  ok(
    problems_of('{"schema":"testing-case/1","kind":"module","id":"m","engine":"pty","targets":{}}')
      > 0,
    "a module is for an engine that finds elements or functions"
  )
  eq(
    problems_of('{"schema":"testing-case/1","kind":"module","id":"m","engine":"rpc","targets":{}}'),
    0,
    "an rpc module names functions"
  )
  ok(
    problems_of('{"schema":"testing-case/1","kind":"list","id":"l","title":"t","cases":[]}') > 0,
    "a list names a case"
  )
  ok(
    problems_of(
      '{"schema":"testing-case/1","kind":"case","id":"../x","title":"t","engine":"rpc","steps":[]}'
    ) > 0,
    "an id is no path"
  )

  -- the canonical form, from a file written otherwise: fields in their order, unknown ones after them by bytes, a
  -- step's action first and `note` after its fields, nested fields by bytes, strings escaped only where JSON must
  local messy = table.concat({
    '{ "zeta": 1, "steps": [ { "note": "n", "value": "v/ä", "fill": { "role": "textbox", "name": "Name" },',
    ' "extra": true } , {"wait": "x", "timeout": 2000.0} ], "engine": "browser", "alpha": {"b": [], "a": {}},',
    ' "title": "T\\n\\t\\u0001", "id": "x", "kind": "case", "schema": "testing-case/1", "judge": [],',
    ' "sizes": [ {"rows": 700, "cols": 1000} ], "notes": "0.1" }',
  })
  local doc = assert(case.decode(messy, "x.case.json"))
  eq(
    case.encode(doc),
    table.concat({
      "{",
      '  "schema": "testing-case/1",',
      '  "kind": "case",',
      '  "id": "x",',
      '  "title": "T\\n\\t\\u0001",',
      '  "engine": "browser",',
      '  "sizes": [{"cols":1000,"rows":700}],',
      '  "steps": [',
      '    {"fill":{"name":"Name","role":"textbox"},"value":"v/ä","note":"n","extra":true},',
      '    {"wait":"x","timeout":2000}',
      "  ],",
      '  "judge": [],',
      '  "notes": "0.1",',
      '  "alpha": {"a":{},"b":[]},',
      '  "zeta": 1',
      "}",
      "",
    }, "\n"),
    "the canonical form"
  )
  eq(case.compact(0.1), "0.1", "a fraction, shortest")
  eq(case.compact(2500.5), "2500.5", "a fraction")
  eq(case.compact(-3), "-3", "a whole number")
  eq(
    case.encode({
      schema = case.SCHEMA,
      kind = "module",
      id = "m",
      engine = "browser",
      targets = vim.empty_dict(),
    }),
    '{\n  "schema": "testing-case/1",\n  "kind": "module",\n  "id": "m",\n  "engine": "browser",\n  "targets": {}\n}\n',
    "no targets: {} on the line of its field"
  )

  -- reading: a newer schema is refused with what to do, the kind and the file name must agree
  eq(
    select(2, case.decode('{"schema":"testing-case/2","kind":"case","id":"a"}', "a.case.json")),
    "a.case.json: written for testing-case/2, this testing reads testing-case/1 (update testing.nvim)",
    "a newer schema"
  )
  ok(
    (
      select(2, case.decode('{"schema":"testing-case/1","kind":"module","id":"a"}', "a.case.json"))
      or ""
    ):find("a module is a file *.module.json", 1, true) ~= nil,
    "kind and file name"
  )
  eq(
    select(2, case.decode('{"schema":"testing-case/1","kind":"case","id":"b"}', "dir/a.case.json")),
    'dir/a.case.json: id is "b", the file is named "a"',
    "the id is the file name (a list finds a case by it)"
  )
  ok(
    (select(2, case.decode("{ nope", "a.case.json")) or ""):find("not JSON", 1, true) ~= nil,
    "not JSON"
  )

  -- a case runs as its sheet: the modules resolved in place, the steps of the file
  local s, err = sheet.load(dir .. "/examples/sign-in.case.json")
  ok(s ~= nil, "the browser example loads as a sheet (" .. tostring(err) .. ")")
  if s then
    eq(s.engine, "browser", "engine")
    eq(s.steps[2].fill, "#user", "a target of the module: a selector")
    eq(
      s.steps[4].click,
      { name = "Sign in", role = "button" },
      "a target of the module: role and name"
    )
    eq(s.steps[5].wait, { text = "Welcome" }, "a target of the module in a wait")
    eq((s --[[@as table]]).schema, nil, "no field of the file format in the sheet")
    eq(s.path, dir .. "/examples/sign-in.case.json", "the path is the case")
  end
  local fs, ferr = sheet.load(dir .. "/examples/float.case.json")
  local ls = assert(sheet.load_text(
    [[return {
      id = "float",
      title = ":UI option float",
      engine = "rpc",
      sizes = { { rows = 24, cols = 80 } },
      steps = {
        { lua = 'require("ui").setup({ usrcmds = true })' },
        { keys = ":UI<CR>", note = "open the float" },
        { wait = "vim.api.nvim_win_get_config(0).relative ~= ''" },
        { screen = "float", masks = { { row = 24 } } },
        { keys = "q" },
        { expect = "vim.api.nvim_win_get_config(0).relative == ''", note = "the float is gone" },
      },
      judge = { "the rows and texts read well" },
      manual = { "the cheatsheet key <M-h> of the real config opens it" },
    }]],
    "float.sheet.lua"
  ))
  ok(fs ~= nil, "the rpc example loads (" .. tostring(ferr) .. ")")
  if fs then
    fs.path = nil
    eq(fs, ls, "the rpc case is the sheet it stands for")
  end

  -- errors name the file and the step of the file
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-case"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  vim.fn.mkdir(root .. "/TESTS/cases", "p")
  local function write(rel, text)
    local f = assert(io.open(root .. "/" .. rel, "wb"))
    f:write(text)
    f:close()
    return root .. "/" .. rel
  end
  write("TESTS/cases/login.module.json", read(dir .. "/examples/login.module.json"))
  write(
    "TESTS/cases/desk.module.json",
    '{"schema":"testing-case/1","kind":"module","id":"desk","engine":"desktop","targets":{"ok":"OK"}}'
  )
  local function case_with(id, engine, steps)
    return write(
      "TESTS/cases/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"t","engine":"%s","steps":[%s]}'):format(
        id,
        engine,
        steps
      )
    )
  end
  local function load_err(path)
    return select(2, sheet.load(path)) or ""
  end
  -- `touch` of a browser sheet is a field of a case too (a tap needs it)
  local tp = write(
    "TESTS/sheets/touch.case.json",
    '{"schema":"testing-case/1","kind":"case","id":"touch","title":"t","engine":"browser","touch":true,"steps":[{"open":"x"},{"tap":"#b"}]}'
  )
  local ts, terr = sheet.load(tp)
  ok(ts ~= nil and ts.touch == true, "a case with touch loads as a touch sheet: " .. tostring(terr))
  -- ... and a known one: its place in the canonical form is that of `media`, `touch`, `pick_dir` (not after the unknown ones)
  local tdoc = case.decode(
    '{"schema":"testing-case/1","kind":"case","id":"t","title":"t","engine":"browser","zzz":1,"pick_dir":"d","touch":true,"steps":[{"open":"x"}]}',
    "t.case.json"
  )
  local tenc = case.encode(assert(tdoc))
  local at_touch, at_pick, at_zzz =
    tenc:find('"touch"', 1, true), tenc:find('"pick_dir"', 1, true), tenc:find('"zzz"', 1, true)
  ok(
    at_touch and at_pick and at_zzz and at_touch < at_pick and at_pick < at_zzz,
    "touch is written before pick_dir and the unknown fields: " .. tenc
  )
  ok(
    problems_of(
      '{"schema":"testing-case/1","kind":"case","id":"a","title":"t","engine":"browser","touch":"yes","steps":[{"open":"x"}]}'
    ) > 0,
    "touch is a boolean"
  )
  local p = case_with("a", "browser", '{"open":"x"},{"click":{"module":"login","target":"nope"}}')
  eq(load_err(p), p .. ": steps[2].click: module login has no target nope", "an unknown target")
  p = case_with("b", "browser", '{"click":{"module":"desk","target":"ok"}}')
  eq(
    load_err(p),
    p .. ": steps[1].click: module desk is for desktop, the case for browser",
    "another engine"
  )
  p = case_with("c", "browser", '{"click":{"module":"gone","target":"ok"}}')
  ok(load_err(p):find("steps[1].click: cannot read", 1, true) ~= nil, "a module that is not there")
  -- an empty JSON object is no list (vim.json.decode makes `{}` and `[]` both an empty table): refused with the field,
  -- `[]` reads as before
  for _, field in ipairs({
    "sizes",
    "args",
    "media",
    "requires",
    "steps",
    "judge",
    "manual",
  }) do
    local function with(v)
      return ('{"schema":"testing-case/1","kind":"case","id":"e","title":"t","engine":"rpc","%s":%s%s}'):format(
        field,
        v,
        field == "steps" and "" or ',"steps":[{"ask":"ok?"}]'
      )
    end
    eq(
      select(2, case.decode(with("{}"), "e.case.json")),
      ("e.case.json: %s must be a list (a JSON array), not an object"):format(field),
      field .. ": {} is refused"
    )
    ok(case.decode(with("[]"), "e.case.json") ~= nil, field .. ": [] reads as before")
    eq(
      select(2, case.decode(with('{"a":{}}'), "e.case.json")),
      ("e.case.json: %s must be a list (a JSON array), not an object"):format(field),
      field .. ": an object with a field is refused too"
    )
  end
  eq(
    select(
      2,
      case.decode('{"schema":"testing-case/1","kind":"list","id":"e","cases":{}}', "e.list.json")
    ),
    "e.list.json: cases must be a list (a JSON array), not an object",
    "a list: cases {} is refused"
  )
  vim.fn.mkdir(root .. "/empty-object", "p")
  p = write(
    "empty-object/f.case.json",
    '{"schema":"testing-case/1","kind":"case","id":"f","title":"t","engine":"rpc","args":{},"steps":[{"ask":"ok?"}]}'
  )
  ok(load_err(p):find("args must be a list", 1, true) ~= nil, "load_sheet: args {} refused")
  p = write(
    "empty-object/g.case.json",
    '{"schema":"testing-case/1","kind":"case","id":"g","title":"t","engine":"rpc","args":[],"judge":[],"steps":[{"ask":"ok?"}]}'
  )
  eq(load_err(p), "", "load_sheet: args [] and judge [] load as before")
  -- limits: the defaults of the steps, as in a sheet (rpc only), four keys and no other
  local function limits_case(id, limits)
    return write(
      "empty-object/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"t","engine":"rpc","limits":%s,"steps":[{"ask":"ok?"}]}'):format(
        id,
        limits
      )
    )
  end
  p = limits_case("lim", '{"wait":5000,"expect":300}')
  eq(load_err(p), "", "limits: a case with limits.wait loads")
  eq(
    (case.to_sheet(assert(case.read(p)), root .. "/TESTS/cases")).limits,
    { wait = 5000, expect = 300 },
    "limits: the sheet of the case has them"
  )
  eq(#valid(vim.json.decode(read(p))), 0, "limits: valid against testing-case/1")
  p = limits_case("limbad", '{"nap":5}')
  ok(#valid(vim.json.decode(read(p))) > 0, "limits: an unknown key is refused by the schema")
  ok(load_err(p):find("limits.nap", 1, true) ~= nil, "limits: ... and by the loader")
  eq(
    case.encode(assert(case.decode(read(limits_case("canon", '{"wait":5000}')), "canon.case.json"))),
    '{\n  "schema": "testing-case/1",\n  "kind": "case",\n  "id": "canon",\n  "title": "t",\n  "engine": "rpc",\n  "limits": {"wait":5000},\n  "steps": [\n    {"ask":"ok?"}\n  ]\n}\n',
    "limits: written between perf and steps"
  )
  -- `fakes`: a list of names or an object of names with an answer; the schema and the loader agree on both
  local function head_case(id, engine, head)
    local path = write(
      "empty-object/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"t","engine":"%s",%s,"steps":[{"ask":"ok?"}]}'):format(
        id,
        engine,
        head
      )
    )
    return path, #valid(vim.json.decode(read(path))) == 0
  end
  for i, head in ipairs({
    '"fakes":["git","gh"]',
    '"fakes":{"git":{}}',
    '"fakes":{"git":{"stdout":"2.50\\n","stderr":"","exit_code":255,"sleep_ms":60000},"powershell.exe":{}}',
  }) do
    local path, fits = head_case("fk" .. i, "rpc", head)
    eq({ load_err(path), fits }, { "", true }, "loads and fits the schema: " .. head)
  end
  for i, bad in ipairs({
    { '"fakes":{"git":"2.50"}', 'fakes["git"]: a table with stdout' },
    { '"fakes":{"git":{"stdin":true}}', "unknown field stdin" },
    { '"fakes":{"git":{"stdout":1}}', 'fakes["git"].stdout' },
    { '"fakes":{"git":{"exit_code":256}}', 'fakes["git"].exit_code' },
    { '"fakes":{"git":{"exit_code":1.5}}', 'fakes["git"].exit_code' },
    { '"fakes":{"git":{"sleep_ms":0}}', 'fakes["git"].sleep_ms' },
    { '"fakes":{"git":{"sleep_ms":60001}}', 'fakes["git"].sleep_ms' },
    { '"fakes":"git"', "fakes must be a table" },
    { '"tmux":{"passthrough":true}', "tmux: unknown field passthrough", "pty" },
    { '"tmux":{"allow_passthrough":"on"}', "allow_passthrough must be a boolean", "pty" },
    { '"tmux":true', "tmux must be a table", "pty" },
  }) do
    local path, fits = head_case("bad" .. i, bad[3] or "rpc", bad[1])
    ok(load_err(path):find(bad[2], 1, true) ~= nil, bad[1] .. " is refused: " .. load_err(path))
    ok(not fits, bad[1] .. ": the schema refuses it too")
  end
  -- what only the loader checks (the schema cannot say it)
  for i, bad in ipairs({
    { '"fakes":{}', "fakes: a list of 1 to 8 program names" },
    { '"fakes":[]', "fakes: a list of 1 to 8 program names" },
    { '"fakes":{"bin/git":{}}', "a program name" },
    { '"tmux":{}', "tmux belongs to a pty sheet" },
  }) do
    ok(
      load_err((head_case("only" .. i, "rpc", bad[1]))):find(bad[2], 1, true) ~= nil,
      bad[1] .. " is refused by the loader"
    )
  end
  -- written back: an object by the bytes of its names, `tmux` between `limits` and `steps`, unknown fields last
  local mixed = '{"schema":"testing-case/1","kind":"case","id":"w","title":"t","engine":"pty","zzz":1,'
    .. '"tmux":{},"fakes":{"gh":{},"git":{"stdout":"x","exit_code":1}},"steps":[{"ask":"ok?"}]}'
  eq(
    case.encode(assert(case.decode(mixed, "w.case.json"))),
    '{\n  "schema": "testing-case/1",\n  "kind": "case",\n  "id": "w",\n  "title": "t",\n  "engine": "pty",\n'
      .. '  "fakes": {"gh":{},"git":{"exit_code":1,"stdout":"x"}},\n  "tmux": {},\n  "steps": [\n    {"ask":"ok?"}\n  ],\n  "zzz": 1\n}\n',
    "the canonical form of fakes and tmux"
  )
  p = case_with("d", "browser", '{"open":"x"},{"keys":"q"}')
  eq(
    load_err(p),
    p .. ": steps[2]: keys is not a step of a browser sheet",
    "a step the engine does not have"
  )
  p = write(
    "TESTS/cases/m.module.json",
    '{"schema":"testing-case/1","kind":"module","id":"m","engine":"browser","targets":{}}'
  )
  eq(
    select(2, case.to_sheet(assert(case.read(p)), root .. "/TESTS/cases")),
    'kind is "module", a sheet is run from a case',
    "a module is no sheet"
  )

  -- the sheets of a project: the cases come after the sheets, modules and lists are not sheets
  write("TESTS/sheets/z.sheet.lua", 'return { id = "z", title = "z", steps = { { keys = "q" } } }')
  local found = vim.tbl_map(function(f)
    return f:sub(#root + 2)
  end, sheet.files(root .. "/TESTS/sheets"))
  eq(found, {
    "TESTS/sheets/z.sheet.lua",
    "TESTS/cases/a.case.json",
    "TESTS/cases/b.case.json",
    "TESTS/cases/c.case.json",
    "TESTS/cases/d.case.json",
  }, "sheets, then cases")
  eq(#sheet.files(root .. "/TESTS/cases"), 0, "only a sheets folder brings the cases next to it")
  eq(sheet.base_name(root .. "/TESTS/cases/a.case.json"), "a", "the name of a case")
  eq(sheet.base_name("TESTS/sheets/z.sheet.lua"), "z", "the name of a sheet")

  -- a list: its cases in its order, a missing one named
  local lp = write(
    "TESTS/cases/smoke.list.json",
    '{"schema":"testing-case/1","kind":"list","id":"smoke","title":"t","cases":["d","a"]}'
  )
  eq(
    case.list_cases(lp),
    { root .. "/TESTS/cases/d.case.json", root .. "/TESTS/cases/a.case.json" },
    "the cases of a list, in its order"
  )
  lp = write(
    "TESTS/cases/bad.list.json",
    '{"schema":"testing-case/1","kind":"list","id":"bad","title":"t","cases":["a","nope"]}'
  )
  ok((select(2, case.list_cases(lp)) or ""):find("cases[2]: no ", 1, true) ~= nil, "a missing case")

  -- a real run: an rpc case in a child editor, green and red, and the report sees it next to the sheets
  write("TESTS/minimal_init.lua", "vim.o.swapfile = false\n")
  local green = write(
    "TESTS/cases/run.case.json",
    table.concat({
      "{",
      '  "schema": "testing-case/1",',
      '  "kind": "case",',
      '  "id": "run",',
      '  "title": "A case runs",',
      '  "engine": "rpc",',
      '  "steps": [',
      '    {"lua":"vim.g.from_case = 41 + 1"},',
      '    {"expect":"vim.g.from_case == 42","note":"the value is there"}',
      "  ]",
      "}",
      "",
    }, "\n")
  )
  local res = sheet.run(assert(sheet.load(green)), { root = root, ci = true })
  eq({ res.ok, res.status }, { true, "pass" }, "an rpc case runs green")
  local red = write(
    "TESTS/cases/red.case.json",
    '{"schema":"testing-case/1","kind":"case","id":"red","title":"t","engine":"rpc","steps":'
      .. '[{"lua":"vim.g.x = 1"},{"expect":"vim.g.x == 2","note":"wrong on purpose"}]}'
  )
  local rres = sheet.run(assert(sheet.load(red)), { root = root, ci = true })
  ok(not rres.ok, "a failing case is red")
  ok(
    (rres.failures[1] or ""):find("step 2", 1, true) ~= nil
      and (rres.failures[1] or ""):find("wrong on purpose", 1, true) ~= nil,
    "the failure names the step of the file: " .. tostring(rres.failures[1])
  )
  local entries = require("testing.sheet.report").collect({ root }, { cases = {} })
  local rels = {}
  for _, e in ipairs(entries) do
    rels[e.rel] = e.sheet and e.sheet.id or false
  end
  eq(rels["TESTS/cases/run.case.json"], "run", "the report lists the case")
  eq(rels["TESTS/sheets/z.sheet.lua"], "z", "and the sheet")

  vim.fn.delete(root, "rf")
end
