-- TESTS/testing/sheet_prompt_cases_spec.lua -- `testing sheets prompt cases` and `testing sheets accept --cases`
-- (`testing.sheet.prompt_cases`): what the document for a code target holds, what is refused, and that the cases of an
-- answer become files only when every one passes the check of a case and no file is in the way.

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields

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
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 2000) .. ")"
    )
  end
  local prompt_cases = require("testing.sheet.prompt_cases")
  local case = require("testing.case")
  local cli = require("testing.cli")

  -- the root is taken as it is named, whatever characters it has
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-prompt-cases a`b`[c] $d'e"
  local root = base .. "/demo"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  write(root .. "/lua/demo/math.lua", table.concat({
    "local M = {}",
    "",
    "---The sum of two numbers.",
    "---@param a number",
    "function M.add(a, b)",
    "  return a + (b or 0)",
    "end",
    "",
    "return M",
  }, "\n") .. "\n")
  local function case_file(id, fn)
    write(
      root .. "/TESTS/cases/" .. id .. ".case.json",
      case.encode({
        schema = case.SCHEMA,
        kind = "case",
        id = id,
        title = id,
        steps = { { call = { require = "demo.math", fn = fn }, returns = 1 } },
      })
    )
  end
  case_file("old-add", "add")
  case_file("old-other", "other")

  local function target(over)
    return vim.tbl_extend("force", {
      id = "demo.math#M.add",
      file = "lua/demo/math.lua",
      line = 5,
      line_end = 7,
      kind = "function",
      module = "demo.math",
      name = "M.add",
      public = true,
      params = { { name = "a", type = "number", optional = false }, { name = "b" } },
      specs = { { file = "TESTS/math_spec.lua", last = { status = "pass" } } },
    }, over or {})
  end
  local deps = {
    getenv = function()
      return nil
    end,
    document = function()
      return {
        targets = {
          target(),
          target({ id = "demo.math#M:push", name = "M:push", kind = "method" }),
          target({ id = "demo.math#Demo", name = "Demo", kind = "class" }),
          target({ id = "demo.math#helper", name = "helper", public = false }),
        },
      }
    end,
  }
  local function run(fn, argv, d)
    local out, err = {}, {}
    local code = fn(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, d)
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end

  eq(prompt_cases.fn_of("M.add"), "add", "the name below the returned table")
  eq(prompt_cases.fn_of("M.sub.add"), "sub.add", "... dots below it stay")

  do
    local code, doc, err =
      run(prompt_cases.prompt, { "--target", "demo.math#M.add", "--root", root }, deps)
    eq(code, 0, "prompt cases: exit 0 (" .. err .. ")")
    has(doc, '{ "require": "demo.math", "fn": "add" }', "how a case calls it")
    has(doc, "a: number, b", "the parameters")
    has(doc, "---The sum of two numbers.", "the annotation above the function")
    has(doc, "return a + (b or 0)", "the source")
    has(doc, "TESTS/cases/old-add.case.json", "the case that calls it")
    ok(not doc:find("old-other", 1, true), "a case of another function is not quoted")
    has(doc, "spec `TESTS/math_spec.lua` (last run: pass)", "the spec and its last result")
    has(doc, "`matcher`", "the format of the step")
    has(doc, "one ```json block", "the answer asked for")
  end

  local function refused(argv, needle, d, msg)
    local code, doc, err = run(prompt_cases.prompt, argv, d or deps)
    eq(code, 2, msg .. ": exit 2")
    eq(doc, "", msg .. ": no document")
    has(err, needle, msg)
  end
  local at = { "--root", root }
  local function with(id)
    return vim.list_extend({ "--target", id }, at)
  end
  refused(with("demo.math#M:push"), "needs its object", nil, "a method")
  refused(with("demo.math#Demo"), "no function", nil, "a class")
  refused(with("demo.math#helper"), "internal", nil, "a local function")
  refused(with("demo.math#nothing"), "no target", nil, "an unknown id")
  refused(at, "--target", nil, "no target given")
  refused(
    { "--target", "demo.math#M.add", "--root", base .. "/tricentis-x" },
    "tricentis",
    nil,
    "a tricentis root"
  )
  local function role(value)
    return vim.tbl_extend("force", deps, {
      getenv = function(name)
        return name == "NVIM_MACHINE_ROLE" and value or nil
      end,
    })
  end
  refused(with("demo.math#M.add"), "workstation", role("workstation"), "on the workstation")
  refused(with("demo.math#M.add"), "typo", role("workstaton"), "a role that is neither")

  -- the way back
  local answer = base .. "/answer.md"
  local function case_json(id, returns, extra)
    return vim.tbl_extend("force", {
      schema = "testing-case/1",
      kind = "case",
      id = id,
      title = id,
      engine = "rpc",
      steps = {
        { call = { require = "demo.math", fn = "add" }, args = { 1, 2 }, returns = returns },
      },
    }, extra or {})
  end
  local function answers(list)
    write(answer, "Here:\n\n```json\n" .. vim.json.encode(list) .. "\n```\n\nCheck the rest.\n")
  end
  local function accept(dir)
    local out, err = {}, {}
    local code = cli.main(
      { "sheets", "accept", "--cases", "--from", answer, "--root", dir or root },
      {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      }
    )
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end
  local function files()
    local names = {}
    for name in vim.fs.dir(root .. "/TESTS/cases") do
      names[#names + 1] = name
    end
    table.sort(names)
    return names
  end
  local before = files()

  answers({ case_json("sum", 3), case_json("old-add", 3) })
  local code, _, err = accept()
  eq(code, 2, "an answer with an id that exists: exit 2")
  has(err, "never overwritten", "... and why")
  eq(files(), before, "... and nothing is written, also not the first")
  answers({
    case_json("sum", 3),
    case_json("bad", { 1 }, {
      steps = { { call = { require = "demo.math", fn = "add" }, returns = { 1 }, matcher = "eq" } },
    }),
  })
  code, _, err = accept()
  eq(code, 2, "a case that does not pass the check: exit 2")
  has(err, "does not pass the check", "... said")
  eq(files(), before, "... nothing is written")
  answers({ case_json("sum", 3), case_json("Sum", 4) })
  eq(accept(), 2, "two cases of one name: exit 2")
  answers({ case_json("../out", 3) })
  eq(accept(), 2, "an id that is a path: exit 2")
  answers({})
  eq(accept(), 2, "an empty list: exit 2")
  write(answer, "no block here")
  eq(accept(), 2, "no JSON: exit 2")
  answers({ case_json("sum", 3) })
  eq(accept(base .. "/tricentis-x"), 2, "a tricentis root: exit 2")
  eq(files(), before, "nothing was written by any of them")

  answers({ case_json("sum", 3), case_json("sum-none", 1, { notes = "one argument" }) })
  local out
  code, out, err = accept()
  eq(code, 0, "two good cases: exit 0 (" .. err .. ")")
  has(out, "TESTS/cases/sum.case.json", "the first file")
  has(out, "steps: call; calls demo.math.add", "what it does")
  eq(
    files(),
    { "old-add.case.json", "old-other.case.json", "sum-none.case.json", "sum.case.json" },
    "both files"
  )
  local loaded, lerr = case.load_sheet(root .. "/TESTS/cases/sum.case.json")
  ok(loaded ~= nil, "a written case loads: " .. tostring(lerr))
  local first = case.read(root .. "/TESTS/cases/sum.case.json")
  has(first.notes, "DRAFT", "marked as a draft")
  local second = case.read(root .. "/TESTS/cases/sum-none.case.json")
  eq(second.notes, "DRAFT from an AI: one argument", "a note of the answer is kept behind the mark")
  local fh = assert(io.open(root .. "/TESTS/cases/sum.case.json", "rb"))
  local text = fh:read("*a")
  fh:close()
  eq(text, case.encode(first), "written in the canonical form")

  vim.fn.delete(base, "rf")
end
