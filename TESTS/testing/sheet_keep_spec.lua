-- TESTS/testing/sheet_keep_spec.lua -- a step keeps a value (`keep`, `as`), the steps after it use it as `${name}`
-- (`testing.sheet.keep`): the texts and the dollars, what loading refuses, a sheet and a test case in the child editor,
-- and the same in a real page where node, playwright-core and chromium exist.
-- @cache-allow time processes spawn
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local eq, ok = H.eq, H.ok
  local sheet = require("testing.sheet")
  local keep = require("testing.sheet.keep")
  local case = require("testing.case")

  local function has(text, part, what)
    ok(tostring(text):find(part, 1, true) ~= nil, ("%s: %s"):format(what, tostring(text)))
  end

  -- 1. the texts ----------------------------------------------------------------------------------------------------
  local vars = { a = "1", price = "5", pct = "%1" }
  for _, row in ipairs({
    { "${a}", "1", "one dollar takes the value" },
    { "x${a}y${a}", "x1y1", "each one" },
    { "$${a}", "${a}", "two write the name itself" },
    { "$$${price}", "$5", "a dollar and the value" },
    { "$$$${a}", "$${a}", "two dollars and the text" },
    { "${none}", "${none}", "a name nothing kept stays" },
    { "${a.b} ${ a } {a} $a", "${a.b} ${ a } {a} $a", "anything else is no name" },
    { "${pct}", "%1", "a value is no pattern" },
  }) do
    eq(keep.expand(row[1], vars), row[2], row[3])
  end
  eq(
    keep.expand_step({ note = "${a}", as = "a", wait = { text = "n ${a}" }, timeout = 5 }, vars),
    { note = "${a}", as = "a", wait = { text = "n 1" }, timeout = 5 },
    "a target too; the note stays as written"
  )
  local object = keep.expand({ x = vim.empty_dict() }, vars)
  eq(vim.json.encode(object), '{"x":{}}', "an empty object stays an object")
  eq({ keep.value(4711, "x") }, { "4711" }, "a number is kept as a text")
  eq({ keep.value(1e15, "x") }, { "1000000000000000" }, "a long whole number too")
  has(select(2, keep.value(vim.NIL, "it gave")), "it gave nil, not a text or a number", "nothing")
  has(select(2, keep.value(("x"):rep(9000), "it gave")), "9000 bytes, at most 8192", "too much")

  -- 2. what loading refuses -------------------------------------------------------------------------------------------
  local function check(steps, extra)
    return sheet.validate(vim.tbl_extend("force", {
      id = "t.keep",
      title = "t",
      steps = steps,
    }, extra or {}))
  end
  local KEEP = { keep = "vim.g.order", as = "order" }
  ok(check({ KEEP, { expect = "'${order}' ~= ''" } }) ~= nil, "a kept name loads")
  has(
    select(2, check({ KEEP, { lua = "x()" }, { expect = "'${oder}' ~= ''" } })),
    "steps[3].expect: no step before keeps ${oder} (kept so far: order)",
    "an unknown name, by step and field"
  )
  has(
    select(2, check({ { expect = "'${order}' ~= ''" }, KEEP })),
    "steps[1].expect: no step before keeps ${order} (nothing is kept yet)",
    "a name kept only later"
  )
  has(
    select(2, check({ KEEP, { call = { require = "m", fn = "f" }, args = { 1, { "${x}" } } } })),
    "steps[2].args[2][1]: no step before keeps ${x}",
    "deep in a value"
  )
  has(
    select(2, check({ { keep = "vim.g.a .. '${order}'", as = "order" } })),
    "steps[1].keep: no step before keeps ${order}",
    "a step does not read its own value"
  )
  ok(check({ KEEP, { lua = "x('$${oder}')", note = "${why}" } }) ~= nil, "two dollars, and a note")
  ok(check({ { lua = "x('${free}')" } }) ~= nil, "a sheet that keeps nothing has no names")
  has(select(2, check({ { keep = "1" } })), "steps[1].as: the name of the value", "without a name")
  has(select(2, check({ { keep = "1", as = "1a" } })), "steps[1].as", "a name starts with a letter")
  has(select(2, check({ { keep = "", as = "a" } })), "keep must not be empty", "nothing to read")
  has(select(2, check({ { lua = "return 1", as = "a" } })), "as belongs to a keep step", "as alone")
  has(
    select(2, check({ KEEP }, { engine = "pty" })),
    "keep is not a step of a pty sheet",
    "an engine without it"
  )
  local page = { engine = "browser" }
  local with_app = { engine = "browser", app = "shop" }
  local steps = { { keep = { text = "4711" }, as = "order" }, { open = "${link}?q=${order}" } }
  ok(check(steps, with_app) ~= nil, "the address of an open may name a value of the app")
  has(
    select(2, check(steps, page)),
    "steps[2].open: no step before keeps ${link}",
    "without an app"
  )
  has(
    select(2, check({ steps[1], { fill = "#q", value = "${link}" } }, with_app)),
    "steps[2].value: no step before keeps ${link}",
    "only an open"
  )
  local two = {
    engine = "multi",
    targets = { editor = { engine = "rpc" }, page = { engine = "browser" } },
  }
  ok(check({
    { on = "editor", keep = "vim.g.order", as = "order" },
    { on = "page", wait = { text = "${order}" } },
  }, two) ~= nil, "one target keeps, another reads")
  has(
    select(
      2,
      check({
        { on = "editor", keep = "vim.g.order", as = "order" },
        { on = "page", wait = { text = "${oder}" } },
      }, two)
    ),
    "steps[2].wait.text: no step before keeps ${oder}",
    "an unknown name on another target"
  )

  -- 3. in the child editor --------------------------------------------------------------------------------------------
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-keep"
  local function put(path, text)
    path = root .. "/" .. path
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
    return path
  end
  put("TESTS/minimal_init.lua", "vim.o.swapfile = false\n")
  local opts = { root = root }
  local function run(list, extra, o)
    return sheet.run(assert(check(list, extra)), o or opts)
  end
  local res = run({
    { lua = "vim.g.n = 4700 + vim.o.columns" },
    { keep = "vim.g.n", as = "n" },
    { lua = "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'order ${n} for $$${n}' })" },
    { keep = "vim.fn.getline(1)", as = "n", note = "the name again" },
    {
      expect = "vim.fn.getline(1) == '${n}' and '${n}' == ('order %d for $%d'):format(vim.g.n, vim.g.n)",
    },
    { expect = "#'$${n}' == 4" },
  }, { sizes = { { rows = 24, cols = 80 }, { rows = 24, cols = 100 } } })
  ok(res.ok, "kept and used, at each size its own: " .. table.concat(res.failures, "; "))
  local red = run({ { keep = "4711", as = "n" }, { expect = "'${n}' == '4712'" } }).failures[1]
  has(red, "expect '${n}' == '4712'", "a red line shows the step as written")
  has(red, "(with n=4711)", "... and the value")
  has(
    run({ { keep = "vim.g.nothing", as = "n" } }).failures[1],
    "as n: the step gave nil, not a text or a number",
    "no value is red"
  )

  -- a test case: the canonical form writes keep first, then as; it runs, and a typo names step and field
  local function case_text(name)
    return table.concat({
      "{",
      '  "schema": "testing-case/1",',
      '  "kind": "case",',
      '  "id": "order",',
      '  "title": "t",',
      '  "engine": "rpc",',
      '  "steps": [',
      '    {"keep":"6 * 7","as":"answer","note":"n"},',
      '    {"expect":"\'${' .. name .. "}' == '42'\"}",
      "  ]",
      "}",
      "",
    }, "\n")
  end
  local path = put("TESTS/cases/order.case.json", case_text("answer"))
  eq(case.encode(assert(case.read(path))), case_text("answer"), "the canonical form")
  local loaded = assert(case.load_sheet(path))
  res = sheet.run(loaded, opts)
  ok(res.ok, "the case runs: " .. table.concat(res.failures, "; "))
  put("TESTS/cases/order.case.json", case_text("anser"))
  has(
    select(2, case.load_sheet(path)),
    "steps[2].expect: no step before keeps ${anser} (kept so far: answer)",
    "an unknown name in a case"
  )

  -- 4. in a real page -------------------------------------------------------------------------------------------------
  local here = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local pw_dir = require("testing.sheet.browser").playwright_dir(
    vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))
  )
  put(
    "page.html",
    [[<!doctype html><title>Orders</title><label>Number <input id="n" value="4711"></label>
<h1>  It's
 order 4711 </h1><label>Search <input id="q"></label><p id="late" hidden>came late</p>
<script>
document.querySelector('#q').addEventListener('input', (e) => { document.title = 'found ' + e.target.value; });
setTimeout(() => { document.querySelector('#late').hidden = false; }, 300);
</script>
]]
  )
  local web = { root = root, playwright_dir = pw_dir }
  local shown = run({
    { open = "page.html" },
    { keep = { role = "textbox", name = "Number" }, as = "number", note = "the value of a field" },
    { keep = { role = "heading" }, as = "title", note = "the text of an element" },
    { keep = { text = "came late" }, as = "late", note = "an element that comes later" },
    { keep = "document.querySelectorAll('input').length", as = "count" },
    { fill = "#q", value = "${number}" },
    { expect = "document.title === `found ${number}` && '${count}' === '2'" },
    { wait = { text = "${title}" } },
    { expect = "'${late}' === 'came late'" },
  }, page, web)
  if shown.status == "skip" then
    print("n/a  " .. tostring(shown.skipped) .. ": the real page is skipped")
    return
  end
  ok(shown.ok, "kept in a page: " .. table.concat(shown.failures, "; "))
  local gone = run({
    { open = "page.html" },
    { keep = { text = "not there" }, as = "x", timeout = 200 },
  }, page, web)
  has(gone.failures[1], "step 2", "an element that does not come is red at its step")
  gone = run({ { open = "page.html" }, { keep = "document.body.dataset.x", as = "x" } }, page, web)
  has(gone.failures[1], "as x: the step gave nil", "undefined is no value")
end
