-- TESTS/testing/sheet_scan_spec.lua -- `testing sheets scan` (testing.sheet.scan): the accessibility tree of a page as
-- testing-scan/1, each element with the target a step takes. The command with stand-ins (usage, exit codes, the app's
-- link, the document against its schema), then for real: a page in a headless browser, whose targets are checked
-- against the elements themselves (a role and name shared by two buttons is not unique, a test id or a text is).

return function(H)
  local eq, ok = H.eq, H.ok
  local function has(s, part, msg)
    return ok(
      type(s) == "string" and s:find(part, 1, true) ~= nil,
      ("%s: %s not in %s"):format(msg, part, vim.inspect(s))
    )
  end
  local scan = require("testing.sheet.scan")
  local browser = require("testing.sheet.browser")
  local schema = require("testing.export.schema")
  local plugin = vim.fs.dirname(
    vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
  )
  local sdoc = schema.load(plugin .. "/schemas/testing-scan/1/testing-scan.schema.json")
  local base = vim.fs.normalize(vim.fn.tempname()) .. "-scan"
  vim.fn.mkdir(base, "p")

  -- 1. arguments ------------------------------------------------------------------------------------------------------
  local o, why = scan.parse({})
  eq(o, nil, "parse: nothing to scan")
  has(why, "--app or --open", "parse: ... says what is missing")
  o, why = scan.parse({ "--open", "x.html", "--engine", "desktop" })
  eq(o, nil, "parse: the desktop engine is not there yet")
  has(why, "sheet-driver", "parse: ... and says why")
  o = scan.parse({
    "--open=x.html",
    "--size",
    "640x480",
    "--wait-ms=200",
    "--max",
    "9",
    "--out",
    "a.json",
  })
  eq(o and o.size, { cols = 640, rows = 480 }, "parse: --size")
  eq(
    o and { o.open, o.wait_ms, o.max, o.out },
    { "x.html", 200, 9, "a.json" },
    "parse: both forms of a value"
  )
  eq(scan.parse({ "--open", "x", "--size", "640" }), nil, "parse: a bad size")
  eq(scan.parse({ "--open" }), nil, "parse: a flag without its value")
  eq(scan.parse({ "--open", "x", "--frob" }), nil, "parse: an unknown argument")

  -- 2. suggested names ------------------------------------------------------------------------------------------------
  local els = {
    { role = "button", name = "Save" },
    { role = "button", name = "Save" },
    { role = "textbox", name = "Name", testid = "user-name" },
    { role = "list" },
    { role = "listitem", text = "Ünïcode & more!" },
    { role = "button", name = "!!!" },
  }
  scan.suggest(els)
  eq(
    vim.tbl_map(function(e)
      return e.suggested
    end, els),
    { "save", "save_2", "user_name", "list", "n_code_more", "button" },
    "suggest: from test id, name, text, role; unique; only [a-z0-9_]"
  )

  -- 3. the command with stand-ins -------------------------------------------------------------------------------------
  local function main(argv, deps)
    local out, err = {}, {}
    local code = scan.main(argv, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    }, deps)
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end
  local asked, _
  local data = {
    url = "http://x/page",
    title = "Page",
    elements = {
      {
        id = 1,
        depth = 0,
        role = "button",
        name = "Save",
        target = { role = "button", name = "Save" },
        unique = true,
        matches = 1,
      },
      {
        id = 2,
        parent = 1,
        depth = 1,
        role = "generic",
        testid = "x",
        target = '[data-testid="x"]',
        unique = true,
        matches = 1,
      },
    },
    problems = {},
  }
  local function fake_scan(root, opts)
    asked = { root = root, opts = opts }
    return vim.deepcopy(data)
  end
  local code, out, err = main({ "--open", "http://x/page", "--root", base }, {
    scan = fake_scan,
    now = function()
      return 1794304800
    end,
  })
  eq(code, 0, "main: written: " .. err)
  local doc = vim.json.decode(out)
  local valid, problems = schema.validate(sdoc, doc)
  ok(valid, "main: the document is testing-scan/1: " .. vim.inspect(problems))
  eq(doc.scanned_at, "2026-11-10T10:00:00Z", "main: scanned_at in UTC")
  eq(doc.app, vim.NIL, "main: no app")
  eq(doc.elements[1].parent, vim.NIL, "main: the top element has parent null")
  eq(doc.elements[2].suggested, "x", "main: suggested names")
  eq(asked.opts.size, scan.DEFAULT_SIZE, "main: the default size")
  eq(asked.opts.open, "http://x/page", "main: the page")

  code, _, err = main({ "--open", "x", "--root", base }, {
    scan = function()
      return nil, nil, "chromium cannot be started"
    end,
  })
  eq(code, 3, "main: a skip is exit 3")
  has(err, "skip: chromium cannot be started", "main: ... with its reason")
  code, _, err = main({ "--open", "x", "--root", base }, {
    scan = function()
      return nil, "net::ERR_FILE_NOT_FOUND"
    end,
  })
  eq(code, 1, "main: a failed scan is exit 1")
  has(err, "ERR_FILE_NOT_FOUND", "main: ... with its reason")

  -- an app: its ${link} is the page, `--open` may name it; it stops afterwards, also when the scan fails
  local stopped = 0
  local function start_with(vars)
    return function()
      return {
        vars = vars,
        stop = function()
          stopped = stopped + 1
        end,
      }
    end
  end
  code = main(
    { "--app", "demo", "--root", base },
    { scan = fake_scan, start = start_with({ link = "http://127.0.0.1:9/" }) }
  )
  eq(code, 0, "app: scanned")
  eq(asked.opts.open, "http://127.0.0.1:9/", "app: its link is the page")
  code, out = main(
    { "--app", "demo", "--open", "${link}settings", "--root", base },
    { scan = fake_scan, start = start_with({ link = "http://127.0.0.1:9/" }) }
  )
  eq(code, 0, "app: scanned with --open")
  eq(asked.opts.open, "http://127.0.0.1:9/settings", "app: --open with ${link}")
  eq(vim.json.decode(out).app, "demo", "app: named in the document")
  code, _, err = main(
    { "--app", "demo", "--root", base },
    { scan = fake_scan, start = start_with({}) }
  )
  eq(code, 2, "app: no link and no --open is a usage error")
  has(err, "--open", "app: ... says what to do")
  code = main({ "--app", "demo", "--root", base }, {
    scan = function()
      return nil, "boom"
    end,
    start = start_with({ link = "http://x/" }),
  })
  eq(code, 1, "app: a failed scan")
  eq(stopped, 4, "app: stopped every time")
  code, _, err = main({ "--app", "demo", "--root", base }, {
    start = function()
      return nil, "build failed"
    end,
  })
  eq(code, 1, "app: an app that does not start is exit 1")
  has(err, "build failed", "app: ... with the reason")

  -- --out: the file, a line on stderr, nothing on stdout
  local file = base .. "/out/scan.json"
  code, out, err = main({ "--open", "x", "--root", base, "--out", file }, { scan = fake_scan })
  eq(code, 0, "out: written")
  eq(out, "", "out: nothing on stdout")
  has(err, "2 element(s)", "out: says how many")
  eq(
    vim.json.decode(table.concat(vim.fn.readfile(file), "\n")).schema,
    "testing-scan/1",
    "out: the file"
  )

  -- an untrusted project runs nothing
  local f = assert(io.open(base .. "/.testing.lua", "wb"))
  f:write("return {}\n")
  f:close()
  code, _, err = main({ "--open", "x", "--root", base }, {
    scan = fake_scan,
    trust_check = function()
      return "not trusted"
    end,
  })
  eq(code, 2, "trust: refused")
  has(err, "not trusted", "trust: ... says so")
  os.remove(base .. "/.testing.lua")

  -- 4. for real: a page in a headless browser -------------------------------------------------------------------------
  local page = base .. "/page.html"
  f = assert(io.open(page, "wb"))
  f:write([[<!doctype html><html><head><title>Scan me</title></head><body>
<header><h1>Demo</h1><nav><a href="#a">Home</a><a href="#b">Docs</a></nav></header>
<main><form><label>Name <input data-testid="name"></label>
<button>Save</button><button data-testid="save2">Save</button><button>Cancel</button>
<input type="checkbox" aria-label="Agree"></form>
<div data-testid="plain">Just text</div><ul><li>one</li><li>two</li><li><span>alone</span></li></ul></main></body></html>
]])
  f:close()
  local pw_dir = browser.playwright_dir(plugin)
  code, out, err = main({ "--open", "page.html", "--root", base }, {
    scan = function(root, opts)
      opts.playwright_dir = pw_dir
      return browser.scan(root, opts)
    end,
  })
  if code == 3 then
    print("n/a  " .. err .. ": the real page is not scanned")
    vim.fn.delete(base, "rf")
    return
  end
  eq(code, 0, "real: scanned: " .. err)
  doc = vim.json.decode(out)
  valid, problems = schema.validate(sdoc, doc)
  ok(valid, "real: testing-scan/1: " .. vim.inspect(problems))
  eq(doc.title, "Scan me", "real: the title")
  local by = {}
  for _, e in ipairs(doc.elements) do
    local key = e.role
      .. ":"
      .. tostring(e.name ~= vim.NIL and e.name or e.text)
      .. ":"
      .. tostring(e.testid)
    by[key] = e
  end
  local function at(key)
    local e = by[key]
    ok(e ~= nil, "real: there is " .. key .. " in " .. vim.inspect(vim.tbl_keys(by)))
    return e or {}
  end
  eq(
    { at("heading:Demo:vim.NIL").target, at("heading:Demo:vim.NIL").unique },
    { { role = "heading", name = "Demo" }, true },
    "real: a heading by role and name"
  )
  local first_save = at("button:Save:vim.NIL")
  eq(
    { first_save.target, first_save.unique, first_save.matches },
    { { role = "button", name = "Save" }, false, 2 },
    "real: two buttons Save: not unique, and says how many"
  )
  local second = at("button:Save:save2")
  eq(
    { second.target, second.unique },
    { '[data-testid="save2"]', true },
    "real: the second Save is found by its test id"
  )
  eq(
    at("textbox:Name:name").target,
    { role = "textbox", name = "Name" },
    "real: role and name before the test id"
  )
  local plain = at("generic:Just text:plain")
  eq(
    { plain.target, plain.unique },
    { '[data-testid="plain"]', true },
    "real: a div with a test id"
  )
  local one = at("listitem:one:vim.NIL")
  eq({ one.target, one.unique }, { { text = "one" }, true }, "real: a list item by its text")
  -- a text that finds another element (the span inside the item) is not this element's target
  local alone = at("listitem:alone:vim.NIL")
  eq(
    { alone.target, alone.unique, alone.matches },
    { { role = "listitem" }, false, 3 },
    "real: a text that finds the span inside is no target of the item"
  )
  local link = at("link:Home:vim.NIL")
  local nav = doc.elements[link.parent]
  eq(nav and nav.role, "navigation", "real: the parent of a link is its navigation")
  eq(link.depth, nav.depth + 1, "real: one level deeper")
  for _, e in ipairs(doc.elements) do
    ok(e.role ~= "generic" or e.testid ~= vim.NIL, "real: a generic element only with a test id")
  end
  vim.fn.delete(base, "rf")
end
