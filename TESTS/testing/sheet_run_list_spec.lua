-- TESTS/testing/sheet_run_list_spec.lua -- `testing sheets run --list <file>`: the cases of an execution list
-- (`*.list.json`, `testing-case/1`) run in the order of the list, not in the order of their files, each its own result
-- `sheet:<id>` (the Result-IR of `--json`, the document of `--result`). A list that does not read ends with exit 2
-- and the reason, and no case starts.

return function(H)
  local eq, ok = H.eq, H.ok
  local run = require("testing.sheet.run")
  local base = vim.fs.normalize(vim.fn.tempname())
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function case(id)
    return vim.json.encode({
      schema = "testing-case/1",
      kind = "case",
      id = id,
      title = id:upper(),
      engine = "rpc",
      sizes = { { cols = 80, rows = 24 } },
      steps = { { keys = "x" } },
    })
  end
  -- the id is the file's name: a list is found by it
  local function list(ids, id, kind)
    return vim.json.encode({
      schema = "testing-case/1",
      kind = kind or "list",
      id = id or "smoke",
      title = "The quick checks",
      cases = ids,
    })
  end

  local repo = base .. "/x"
  local cases = repo .. "/TESTS/cases"
  for _, id in ipairs({ "a", "b", "c" }) do
    write(cases .. "/" .. id .. ".case.json", case(id))
  end
  -- a sheet of the same root the list does not name: it must not run
  write(
    repo .. "/TESTS/sheets/z.sheet.lua",
    'return { id = "z", title = "Z", steps = { { keys = "x" } } }\n'
  )
  -- the reverse of the order of the files, and one case twice
  write(cases .. "/smoke.list.json", list({ "c", "a", "c" }))

  local pass = { ok = true, status = "pass", failures = {}, snapshots = {} }
  local fail =
    { ok = false, status = "fail", failures = { "80x24 step 1: not truthy" }, snapshots = {} }

  ---Run `argv`; the exit code, the ids that ran in their order, stdout and stderr.
  local function go(argv, by_id)
    local out, err, ran = {}, {}, {}
    local code = run.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, {
      getenv = function()
        return nil
      end,
      trust_check = function()
        return nil
      end,
      run = function(s)
        ran[#ran + 1] = s.id
        return (by_id or {})[s.id] or pass
      end,
    })
    return code, ran, out, table.concat(err, "\n")
  end

  -- the order of the list, each case once, the sheet it does not name left out
  local ir = base .. "/ir.json"
  local code, ran, out =
    go({ "--list", cases .. "/smoke.list.json", "--root", repo, "--json", ir, "--result" })
  eq(code, 0, "a green list: exit 0")
  eq(ran, { "c", "a" }, "the cases run in the order of the list, a case named twice once")
  local doc = vim.json.decode(out[#out])
  eq(
    doc.sheets,
    { { id = "c", status = "pass" }, { id = "a", status = "pass" } },
    "the --result document names each case in the order of the list"
  )
  local f = assert(io.open(ir, "rb"))
  local result = vim.json.decode(f:read("*a"))
  f:close()
  local names = {}
  for _, c in ipairs(result.cases or {}) do
    names[#names + 1] = c.name
  end
  eq(names, { "sheet:c", "sheet:a" }, "each case is its own result sheet:<id> in the export")

  -- without --root: the project whose TESTS/cases holds the list; a red case makes the run red
  code, ran = go({ "--list", cases .. "/smoke.list.json" }, { a = fail })
  eq({ code, ran }, { 1, { "c", "a" } }, "the root comes from the list, a red case is exit 1")

  -- Windows: a root written in another case than the list is the same folder
  if require("testing.child").platform.windows then
    code, ran = go({ "--list", cases .. "/smoke.list.json", "--root", repo:upper() })
    eq({ code, ran }, { 0, { "c", "a" } }, "a root in another case holds the cases of the list")
  else
    print("n/a  the case of a path matters on this system")
  end

  -- a list that does not read: exit 2, its reason, nothing started
  -- (a file not named *.json: one that is would be refused for its name before its kind is read)
  local broken = {
    { "kind.list", list({ "a" }, "kind", "case"), 'kind must be "list"' },
    { "empty.list.json", list({}, "empty"), "cases: a list of case ids" },
    { "unknown.list.json", list({ "a", "nope" }, "unknown"), "cases[2]: no " },
    { "badid.list.json", list({ "a", "no/way" }, "badid"), "cases[2]: an id" },
  }
  for _, b in ipairs(broken) do
    local path = cases .. "/" .. b[1]
    write(path, b[2])
    local c, r, _, err = go({ "--list", path, "--root", repo })
    eq({ c, r }, { 2, {} }, b[1] .. ": exit 2 and no case started")
    local _, why = require("testing.case").list_cases(path)
    ok(why and why:find(b[3], 1, true) ~= nil, b[1] .. ": list_cases says " .. tostring(why))
    ok(err:find(tostring(why), 1, true) ~= nil, b[1] .. ": and the run says the same: " .. err)
  end
  local c2, r2, _, err2 = go({ "--list", cases .. "/missing.list.json", "--root", repo })
  eq({ c2, r2 }, { 2, {} }, "a missing list: exit 2, nothing started")
  ok(err2:find("missing.list.json", 1, true) ~= nil, "and names the file: " .. err2)

  -- a list whose cases are not in the roots: exit 2, nothing started
  local other = base .. "/elsewhere"
  write(other .. "/a.case.json", case("a"))
  write(other .. "/far.list.json", list({ "a" }, "far"))
  local c3, r3, _, err3 = go({ "--list", other .. "/far.list.json", "--root", repo })
  eq({ c3, r3 }, { 2, {} }, "cases outside the roots: exit 2, nothing started")
  ok(err3:find("not a case of", 1, true) ~= nil, "and says so: " .. err3)

  -- --list picks the cases itself: with --sheet, --all, --engine or a task it is a usage error
  for _, extra in ipairs({
    { "--sheet", "a" },
    { "--all" },
    { "--engine", "rpc" },
    { "--task", "x/live" },
  }) do
    local argv = vim.list_extend({ "--list", cases .. "/smoke.list.json", "--root", repo }, extra)
    local c, r, _, err = go(argv)
    eq({ c, r }, { 2, {} }, "--list with " .. extra[1] .. ": exit 2, nothing started")
    ok(err:find("--list runs the cases the list names", 1, true) ~= nil, "and says why: " .. err)
  end
  ok(run.USAGE:find("--list <file.list.json>", 1, true) ~= nil, "the usage names --list")

  vim.fn.delete(base, "rf")
end
