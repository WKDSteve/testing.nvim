-- TESTS/testing/sheet_as_spec_spec.lua -- `testing sheets spec`: the `call` steps of a case as a spec in dialect a. The
-- spec is run by the real runner on a project of its own: green, and red with a wrong expectation, as the case. What
-- has no spec form is named and refuses the case, a file that exists stays as it is.
-- @cache-allow spawn time
return function(H)
  local eq, ok = H.eq, H.ok
  local cli = require("testing.cli")
  local sheet = require("testing.sheet")
  local sniff = require("testing.discover.sniff")

  local here = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local repo = vim.fs.dirname(vim.fs.dirname(here))
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-as-spec"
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
  write(
    "lua/demo/init.lua",
    [[
local M = { deep = { ["end"] = function() return "odd" end } }
function M.add(a, b) return a + b, "second" end
function M.parse(line) local k, v = line:match("^(%w+)=(.*)$") return { [k] = v, list = { 1, { true } } } end
function M.kind(v) return vim.json.encode(v) end
function M.nothing() end
return M
]]
  )
  write("TESTS/minimal_init.lua", "vim.opt.rtp:prepend(vim.fn.getcwd())\n")
  write(
    "TESTS/cases/demo.module.json",
    '{"schema":"testing-case/1","kind":"module","id":"demo","engine":"rpc","targets":'
      .. '{"add":{"require":"demo","fn":"add"}}}'
  )
  ---@param id string
  ---@param steps string[]
  ---@param head? string
  local function case_file(id, steps, head)
    return write(
      "TESTS/cases/" .. id .. ".case.json",
      ('{"schema":"testing-case/1","kind":"case","id":"%s","title":"T\\nerror(1) %s","engine":"rpc"%s,"steps":[%s]}'):format(
        id,
        id,
        head and "," .. head or "",
        table.concat(steps, ",")
      )
    )
  end
  local function spec(...)
    local out, err = {}, {}
    local code = cli.main({ "sheets", "spec", ... }, {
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
  ---The runner on one spec file of the project: exit code and output.
  local function run(name)
    local res = vim
      .system({
        vim.v.progpath,
        "-n",
        "-i",
        "NONE",
        "--headless",
        "-u",
        "NONE",
        "-l",
        repo .. "/scripts/testing.lua",
        "run",
        ".",
        "--rtp=.",
        "--no-cache",
        "--state-dir",
        root .. "/state",
        "--file",
        name,
      }, { cwd = root, text = true, env = { TESTING_TRUST = "1", TESTING_PLAIN = "1" } })
      :wait(60000)
    return res.code, (res.stdout or "") .. (res.stderr or "")
  end

  local add = '{"module":"demo","target":"add"}'
  local STEPS = {
    ('{"call":%s,"args":[2,3],"returns":5,"save":"SUM","note":"sum \\"it\\"\\n up"}'):format(add),
    '{"expect":"SUM == 5"}',
    ('{"call":%s,"args":[2,3],"returns":5,"matcher":"eq"}'):format(add),
    ('{"call":%s,"args":[2,"x"],"matcher":"error","returns":"arithmetic"}'):format(add),
    ('{"call":%s,"args":[],"matcher":"error"}'):format(add),
    '{"call":{"require":"demo","fn":"parse"},"args":["a=ü\\"\\\\1"],"returns":{"a":"ü\\"\\\\1","list":[1,[true]]},"save":"P"}',
    '{"expect":"P.a ~= nil and\\n #P.list == 2"}',
    '{"call":{"require":"demo","fn":"kind"},"args":[{}],"returns":"{}"}',
    '{"call":{"require":"demo","fn":"kind"},"args":[[]],"returns":"[]"}',
    '{"call":{"require":"demo","fn":"kind"},"args":[0.5],"matcher":"type","returns":"string"}',
    '{"call":{"require":"demo","fn":"nothing"},"matcher":"deep_eq"}',
    '{"call":{"require":"demo","fn":"nothing"},"note":"only must not raise"}',
    '{"call":{"require":"demo","fn":"deep.end"},"returns":"odd"}',
    ('{"call":%s,"args":[1,1],"returns":2,"save":"SUM"}'):format(add),
  }

  -- 1. the same verdict as the case ------------------------------------------------------------------------------------
  local function verdict_of(path)
    local s, why = sheet.load(path)
    ok(s ~= nil, "loads: " .. tostring(why):sub(-160))
    return s and sheet.run(s, { root = root, ci = true }) or {}
  end
  local green = case_file("green", STEPS)
  local rgreen = verdict_of(green)
  eq({ rgreen.status, rgreen.failures }, { "pass", {} }, "the case is green")
  local printed = spec(green)
  eq({ printed.code, printed.err }, { 0, "" }, "a case of calls and expects is printed whole")
  eq(sniff.sniff(printed.out).dialect, "a", "it is dialect a")
  local target = root .. "/TESTS/green_spec.lua"
  local wrote = spec(green, "--out", target)
  eq(wrote.code, 0, "written: " .. wrote.err)
  eq(read(target), printed.out .. "\n", "the file is what is printed")
  local code, out = run("green_spec")
  eq(code, 0, "the spec is green: " .. out)
  has(out, "1 pass", "and it ran")

  -- every expectation counts: each made wrong on its own turns the spec red, as the case
  local wrong = {
    ('{"call":%s,"args":[2,3],"returns":6}'):format(add),
    ('{"call":%s,"args":[2,3],"returns":6,"matcher":"eq"}'):format(add),
    ('{"call":%s,"args":[2,3],"matcher":"error"}'):format(add),
    ('{"call":%s,"args":[2,"x"],"matcher":"error","returns":"other text"}'):format(add),
    '{"call":{"require":"demo","fn":"gone"},"matcher":"error"}',
    '{"call":{"require":"demo","fn":"parse"},"args":["a=1"],"returns":{"a":"2"}}',
    '{"call":{"require":"demo","fn":"kind"},"args":[1],"matcher":"type","returns":"number"}',
    '{"call":{"require":"demo","fn":"add"},"matcher":"deep_eq","args":[1,1]}',
    '{"call":{"require":"demo","fn":"add"}}',
  }
  for i, step in ipairs(wrong) do
    local path = case_file("wrong" .. i, { step })
    eq(verdict_of(path).ok, false, "the case is red: " .. step)
    eq(spec(path, "--out", ("%s/TESTS/wrong%d_spec.lua"):format(root, i)).code, 0, "written")
  end
  local rcode, rout = run("wrong")
  eq(rcode, 1, "wrong expectations are red")
  has(rout, " 0 pass", "each of them: " .. rout)
  local late = case_file("late", { STEPS[1], '{"expect":"SUM == 6","note":"wrong on purpose"}' })
  eq(spec(late, "--out", root .. "/TESTS/late_spec.lua").code, 0, "written")
  rcode, rout = run("late_spec")
  eq(rcode, 1, "a wrong expect is red")
  has(rout, "wrong on purpose", "with the note of the step")

  -- 2. what has no spec form is named, and nothing is written -----------------------------------------------------------
  local no = root .. "/TESTS/no_spec.lua"
  local mixed = case_file(
    "mixed",
    { '{"lua":"vim.g.x = 1"}', STEPS[1], '{"keys":"q"}' },
    '"fakes":["git"],"minit":"TESTS/minimal_init.lua"'
  )
  local r = spec(mixed, "--out", no)
  eq({ r.code, r.out, read(no) }, { 2, "", nil }, "refused, nothing written")
  for _, needle in ipairs({
    'steps[1]: {"lua":"vim.g.x = 1"}: only call and expect',
    'steps[3]: {"keys":"q"}',
    "fakes:",
    "minit:",
  }) do
    has(r.err, needle, "every point is named")
  end
  ok(not r.err:find("steps[2]", 1, true), "only what has none: " .. r.err)
  r = spec(case_file("unknown", { STEPS[1] }, '"zzz":1'))
  eq(r.code, 2, "a field nobody knows")
  has(r.err, "unknown field zzz", "is named too")
  has(
    spec(case_file("nocall", { '{"expect":"true"}' })).err,
    "no call step",
    "a case without a call"
  )
  has(
    spec(case_file("own", { ('{"call":%s,"args":[1,1],"save":"got"}'):format(add) })).err,
    "steps[1].save",
    "a name of the spec itself"
  )
  has(
    spec(case_file("taken", { ('{"call":%s,"args":[1,1],"save":"string"}'):format(add) })).err,
    "exists already",
    "a global, as in the case"
  )

  -- 3. what the calls do not depend on is told, on stderr and in the spec ------------------------------------------------
  r = spec(
    case_file(
      "told",
      { ('{"call":%s,"args":[1,1],"returns":2,"timeout":900}'):format(add) },
      '"sizes":[{"cols":90,"rows":20}],"limits":{"lua":500},"judge":["reads\\n well"],"notes":"n"'
    )
  )
  eq(r.code, 0, "told, not refused")
  for _, needle in ipairs({ "sizes:", "limits:", "judge:", "notes:", "steps[1].timeout: 900" }) do
    has(r.err, needle, "on stderr")
    has(r.out, needle, "in the spec")
  end
  ok(loadstring(r.out) ~= nil, "a text of several lines stays in its comment")

  -- 4. a file that exists, and the usage -------------------------------------------------------------------------------
  local before = write("TESTS/mine_spec.lua", "-- mine\n")
  r = spec(green, "--out", before)
  eq({ r.code, read(before) }, { 2, "-- mine\n" }, "never overwritten")
  has(r.err, "never overwritten", "and says so")
  eq(spec(green, "--out", root .. "/gone/x_spec.lua").code, 3, "a folder that is not there")
  eq(spec(green, "--out", root .. "/TESTS/x.lua").code, 2, "a file no runner would take")
  eq(spec().code, 2, "no file")
  eq(spec(green, green).code, 2, "two files")
  eq(spec(green, "--out").code, 2, "--out without a value")
  eq(spec(root .. "/TESTS/cases/gone.case.json").code, 2, "a case that is not there")

  vim.fn.delete(root, "rf")
end
