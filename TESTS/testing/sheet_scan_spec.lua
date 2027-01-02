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
  eq(o, nil, "parse: the desktop engine scans an app, not a page")
  has(why, "--app <id>, no --open", "parse: ... and says so")
  o = scan.parse({ "--app", "a", "--open", "x", "--engine", "webview" })
  eq(o, nil, "parse: nor does webview take --open")
  o, why = scan.parse({ "--app", "a", "--engine", "pty" })
  eq(o, nil, "parse: an engine scan does not know")
  has(why, "browser, desktop or webview", "parse: ... names the ones it knows")
  o = scan.parse({ "--app", "a", "--engine", "desktop" })
  eq(o and { o.app, o.engine }, { "a", "desktop" }, "parse: desktop with an app")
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
    { role = "button", name = "Save draft", testid = "294061392" },
    { role = "edit", testid = "294061393" },
    { role = "row", testid = "row-7" },
  }
  scan.suggest(els)
  eq(
    vim.tbl_map(function(e)
      return e.suggested
    end, els),
    {
      "save",
      "save_2",
      "user_name",
      "list",
      "uenicode_more",
      "button",
      "save_draft",
      "edit",
      "row_7",
    },
    "suggest: from test id (no bare number), name, text, role; unique; only [a-z0-9_]"
  )
  local long = {
    { role = "text", text = "Dieser Tab ist nicht mit dem Hub gekoppelt, bitte neu verbinden" },
    { role = "text", text = "Dieser Tab ist nicht mehr da" },
    { role = "text", text = ("x"):rep(45) .. " und mehr" },
    { role = "button", name = "Größe ändern für Übersicht" },
    { role = "button", testid = "the-very-long-test-id-of-the-save-button-in-the-dialog" },
  }
  scan.suggest(long)
  local names = vim.tbl_map(function(e)
    return e.suggested
  end, long)
  eq(
    names,
    {
      "dieser_tab_ist_nicht",
      "dieser_tab_ist_nicht_2",
      ("x"):rep(40),
      "groesse_aendern_fuer_uebersicht",
      "the_very_long_test_id_of_the_save_button",
    },
    "suggest: a sentence gives its first words, whole; umlauts written out; a test id cut at a word"
  )
  for _, n in ipairs(names) do
    ok(n:match("^[a-z0-9_]+$") ~= nil and #n <= 42, "testing-scan/1: " .. n)
  end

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

  -- the engines of a driver process (desktop, webview): open as a sheet does, then the command scan; closed always
  local function fake_driver(script)
    local seen = { closed = 0 }
    return seen,
      function(s, opts)
        seen.sheet, seen.opts = s, opts
        return {
          open_size = function(size)
            seen.size = size
            return script.open
          end,
          ask = function(msg)
            seen.asked = msg
            if script.raise then
              error(script.raise)
            end
            return script.answer, script.why
          end,
          close = function()
            seen.closed = seen.closed + 1
          end,
        }
      end
  end
  local seen, drv = fake_driver({
    answer = {
      ok = true,
      title = "pult",
      elements = {
        {
          id = 1,
          depth = 0,
          role = "window",
          name = "pult",
          target = vim.NIL,
          unique = false,
          matches = 0,
        },
        {
          id = 2,
          parent = 1,
          depth = 1,
          role = "checkbox",
          name = "Mute",
          testid = "mute",
          target = "Mute",
          unique = true,
          matches = 1,
        },
      },
      problems = {},
    },
  })
  code, out, err = main(
    { "--app", "pult", "--engine", "desktop", "--max", "40", "--root", base },
    { driver = drv, driver_opts = { driver_argv = { "x" } } }
  )
  eq(code, 0, "desktop: written: " .. err)
  doc = vim.json.decode(out)
  valid, problems = schema.validate(sdoc, doc)
  ok(valid, "desktop: testing-scan/1: " .. vim.inspect(problems))
  eq(
    { doc.engine, doc.app, doc.url, doc.title },
    { "desktop", "pult", "pult", "pult" },
    "desktop: a window's title stands for its address"
  )
  eq(
    { seen.sheet.app, seen.sheet.engine, seen.size, seen.asked },
    { "pult", "desktop", scan.DEFAULT_SIZE, { cmd = "scan", max = 40 } },
    "desktop: the driver opens the app at the size and is asked for at most --max elements"
  )
  eq(seen.opts.driver_argv, { "x" }, "desktop: the driver's options")
  eq(doc.elements[2].target, "Mute", "desktop: the target is the whole name")
  eq(doc.elements[2].suggested, "mute", "desktop: suggested names")
  eq(seen.closed, 1, "desktop: the driver is closed")

  seen, drv = fake_driver({ open = { skip = "sheet-driver is not installed" } })
  code, _, err = main({ "--app", "pult", "--engine", "desktop", "--root", base }, { driver = drv })
  eq(code, 3, "desktop: no driver is a skip")
  has(err, "skip: sheet-driver is not installed", "desktop: ... with its reason")
  eq({ seen.asked, seen.closed }, { nil, 1 }, "desktop: ... nothing asked, closed")
  _, drv = fake_driver({ open = { failure = "1280x800: process 7 shows no window" } })
  code, _, err = main({ "--app", "pult", "--engine", "desktop", "--root", base }, { driver = drv })
  eq(code, 1, "desktop: a window that does not show is exit 1")
  has(err, "shows no window", "desktop: ... with its reason")
  _, drv = fake_driver({ answer = { ok = false, error = "the window does not answer" } })
  code, _, err = main({ "--app", "pult", "--engine", "webview", "--root", base }, { driver = drv })
  eq(code, 1, "webview: a scan the driver could not do is exit 1")
  has(err, "does not answer", "webview: ... with its reason")
  _, drv = fake_driver({ answer = { ok = false, error = 'unknown command Some("scan")' } })
  code, _, err = main({ "--app", "pult", "--engine", "desktop", "--root", base }, { driver = drv })
  eq(code, 1, "desktop: a driver without scan is exit 1")
  has(err, "build sheet-driver of a newer appkit", "desktop: ... and says what to do")
  _, drv = fake_driver({ why = "the desktop driver ended (exit 3)" })
  code, _, err = main({ "--app", "pult", "--engine", "desktop", "--root", base }, { driver = drv })
  eq(code, 1, "desktop: no answer is exit 1")
  has(err, "ended (exit 3)", "desktop: ... with its reason")
  seen, drv = fake_driver({ raise = "boom" })
  code, _, err = main({ "--app", "pult", "--engine", "desktop", "--root", base }, { driver = drv })
  eq({ code, seen.closed }, { 1, 1 }, "desktop: an error is exit 1, and the driver is closed")
  has(err, "boom", "desktop: ... with the error")

  -- --app without --engine (the hub of testing-desktop asks so): the engine follows from the app, a page stays browser
  eq(scan.parse({ "--app", "a" }).engine, nil, "engine: --app alone leaves it to the app")
  eq(scan.parse({ "--open", "x" }).engine, "browser", "engine: a page is scanned in a browser")
  eq(
    scan.parse({ "--app", "a", "--engine", "browser" }).engine,
    "browser",
    "engine: a named engine stays"
  )
  local eroot = base .. "/engines"
  vim.fn.mkdir(eroot .. "/TESTS/sheets", "p")
  local function write(path, text)
    local fh = assert(io.open(eroot .. "/" .. path, "wb"))
    fh:write(text)
    fh:close()
  end
  write(
    ".testing.lua",
    [[return { sheets = { apps = {
  win = { run = { "x" }, window = "x" },
  wv = { run = { "x" } },
  page = { run = { "x" } },
  both = { run = { "x" }, window = "x" },
} } }]]
  )
  local function sheet_text(id, engine, app_name)
    return ('return { id = %q, title = "t", engine = %q, app = %q, steps = { { click = "Save" } } }'):format(
      id,
      engine,
      app_name
    )
  end
  write("TESTS/sheets/wv.sheet.lua", sheet_text("t.wv", "webview", "wv"))
  write("TESTS/sheets/both-a.sheet.lua", sheet_text("t.ba", "desktop", "both"))
  write("TESTS/sheets/both-b.sheet.lua", sheet_text("t.bb", "browser", "both"))
  local untrusted = function()
    return nil
  end
  eq({ scan.engine_of("wv", eroot) }, { "webview" }, "engine: the one the app's sheets take")
  eq(
    { scan.engine_of("win", eroot) },
    { "desktop" },
    "engine: an app with a window and no sheet is desktop"
  )
  eq({ scan.engine_of("page", eroot) }, { "browser" }, "engine: an app without a window is browser")
  local eng, eproblem = scan.engine_of("both", eroot)
  eq(eng, nil, "engine: sheets that disagree name no engine")
  has(eproblem, "browser and desktop: name one with --engine", "engine: ... and say so")

  for _, case in ipairs({ { "win", "desktop" }, { "wv", "webview" } }) do
    seen, drv = fake_driver({ answer = { ok = true, title = "w", elements = {}, problems = {} } })
    code, out, err = main(
      { "--app", case[1], "--root", eroot },
      { driver = drv, trust_check = untrusted }
    )
    eq(code, 0, "engine: the app " .. case[1] .. " is scanned: " .. err)
    eq(
      { seen.sheet and seen.sheet.engine, vim.json.decode(out).engine },
      { case[2], case[2] },
      "engine: the app " .. case[1] .. " goes through the " .. case[2] .. " driver"
    )
  end
  local page_stops = 0
  code, out, err = main({ "--app", "page", "--root", eroot }, {
    trust_check = untrusted,
    start = function()
      return {
        vars = { link = "http://127.0.0.1:9/" },
        stop = function()
          page_stops = page_stops + 1
        end,
      }
    end,
    scan = fake_scan,
  })
  eq(code, 0, "engine: the app page is scanned: " .. err)
  eq(
    { vim.json.decode(out).engine, asked.opts.open, page_stops },
    { "browser", "http://127.0.0.1:9/", 1 },
    "engine: the app page goes through the browser at its link"
  )
  code, _, err = main({ "--app", "both", "--root", eroot }, { trust_check = untrusted })
  eq(code, 2, "engine: sheets that disagree are bad usage")
  has(err, "name one with --engine", "engine: ... with what to do")
  seen, drv = fake_driver({ answer = { ok = true, title = "w", elements = {}, problems = {} } })
  code = main(
    { "--app", "both", "--engine", "desktop", "--root", eroot },
    { driver = drv, trust_check = untrusted }
  )
  eq({ code, seen.sheet.engine }, { 0, "desktop" }, "engine: --engine decides for such an app")

  -- a window that is open already ---------------------------------------------------------------------------------------
  o = scan.parse({ "--windows", "--out", "w.json" })
  eq(
    o and { o.windows, o.out },
    { true, "w.json" },
    "windows: a flag, the next argument is its own"
  )
  o = scan.parse({ "--window", "7:42", "--pick-ms", "5000", "--max=9" })
  eq(o and { o.window, o.pick_ms, o.max }, { "7:42", 5000, 9 }, "window: with a time to point")
  for _, case in ipairs({
    { { "--window", "42" }, "an id of" },
    { { "--window", "7:x" }, "an id of" },
    { { "--window", "7:42", "--app", "a" }, "stand alone" },
    { { "--window", "7:42", "--size", "10x10" }, "stand alone" },
    { { "--windows", "--window", "7:42" }, "stand alone" },
    { { "--windows", "--pick-ms", "5" }, "only lists" },
    { { "--app", "a", "--pick-ms", "5" }, "--window <id>" },
    { { "--window", "7:42", "--pick-ms", "0" }, "a whole number" },
    { { "--window", "7:42", "--pick-ms", "60001" }, "at most 60000" },
  }) do
    o, why = scan.parse(case[1])
    eq(o, nil, "window: refused: " .. table.concat(case[1], " "))
    has(why, case[2], "window: ... and says why")
  end

  local function running(answers)
    local got = { asked = {}, closed = 0 }
    return got,
      function(s)
        got.app = s.app
        return {
          begin = function()
            return answers.begin
          end,
          ask = function(msg, ms)
            got.asked[#got.asked + 1] = msg
            got.ms = ms
            return answers[msg.cmd]
          end,
          close = function()
            got.closed = got.closed + 1
          end,
        }
      end
  end
  -- a project that is not trusted: nothing of it is read
  local private = function()
    return nil
  end
  f = assert(io.open(base .. "/.testing.lua", "wb"))
  f:write("error('read')\n")
  f:close()
  local function win(argv, driver, getenv)
    vim.list_extend(argv, { "--root", base })
    return main(argv, {
      driver = driver,
      getenv = getenv or private,
      trust_check = function()
        return "not trusted"
      end,
    })
  end
  local got
  got, drv = running({
    windows = {
      ok = true,
      windows = {
        {
          id = "9007199254740993",
          pid = 7,
          title = "Notes",
          program = "notes.exe",
          minimized = false,
        },
      },
    },
  })
  code, out, err = win({ "--windows" }, drv)
  eq(code, 0, "windows: listed: " .. err)
  doc = vim.json.decode(out)
  valid, problems = schema.validate(
    schema.load(plugin .. "/schemas/testing-windows/1/testing-windows.schema.json"),
    doc
  )
  ok(valid, "windows: testing-windows/1: " .. vim.inspect(problems))
  eq(
    doc.windows[1].id,
    "7:9007199254740993",
    "windows: the id holds the process and the whole handle"
  )
  eq({ got.app, got.closed }, { nil, 1 }, "windows: no app is started, the driver is closed")
  _, drv = running({ windows = { ok = true, windows = {} } })
  code, out = win({ "--windows" }, drv)
  eq({ code, vim.json.decode(out).windows }, { 0, {} }, "windows: none is an empty list")
  has(out, '"windows":[]', "windows: ... and no object")

  local tree = {
    ok = true,
    title = "Notes",
    problems = {},
    elements = {
      { id = 1, depth = 0, role = "window", name = "Notes", unique = false, matches = 0 },
      {
        id = 2,
        parent = 1,
        depth = 1,
        role = "button",
        name = "Save",
        target = "Save",
        unique = true,
        matches = 1,
      },
    },
    picked = 2,
    pick_end = "taken",
  }
  got, drv = running({ attach = { ok = true, size = { cols = 640, rows = 480 } }, scan = tree })
  code, out, err = win({ "--window", doc.windows[1].id, "--pick-ms", "5000" }, drv)
  eq(code, 0, "window: read: " .. err)
  eq(got.asked, {
    { cmd = "attach", id = "9007199254740993", pid = 7 },
    { cmd = "scan", max = 500, pick_ms = 5000 },
  }, "window: attached, not opened, then read and pointed at")
  ok(got.ms > 5000, "window: the driver is waited for longer than the person may point")
  doc = vim.json.decode(out)
  valid, problems = schema.validate(sdoc, doc)
  ok(valid, "window: testing-scan/1: " .. vim.inspect(problems))
  eq(
    { doc.engine, doc.app, doc.url, doc.size, doc.picked, doc.pick_end, doc.elements[2].suggested },
    { "desktop", vim.NIL, "Notes", { cols = 640, rows = 480 }, 2, "taken", "save" },
    "window: its title, its own size and the element pointed at"
  )
  tree.picked, tree.pick_end = vim.NIL, "left"
  _, drv = running({ attach = { ok = true, size = { cols = 640, rows = 480 } }, scan = tree })
  _, out = win({ "--window", "7:42", "--pick-ms", "5000" }, drv)
  doc = vim.json.decode(out)
  eq({ doc.picked, doc.pick_end }, { vim.NIL, "left" }, "window: none taken is null, and why")
  tree.picked, tree.pick_end = nil, nil
  _, drv = running({ attach = { ok = true, size = { cols = 640, rows = 480 } }, scan = tree })
  _, out = win({ "--window", "7:42" }, drv)
  doc = vim.json.decode(out)
  eq({ doc.picked, doc.pick_end }, { nil, nil }, "window: without --pick-ms nothing is said of it")

  got, drv = running({ attach = { ok = false, error = "the window is gone" } })
  code, _, err = win({ "--window", "7:42" }, drv)
  eq({ code, #got.asked, got.closed }, { 1, 1, 1 }, "window: one that is gone is exit 1")
  has(err, "the window is gone", "window: ... with the reason")
  _, drv = running({ windows = { ok = false, error = 'unknown command Some("windows")' } })
  code, _, err = win({ "--windows" }, drv)
  eq(code, 1, "windows: an older driver is exit 1")
  has(err, "build sheet-driver of a newer appkit", "windows: ... and says what to do")
  _, drv = running({ begin = { skip = "sheet-driver is not installed" } })
  code, _, err = win({ "--windows" }, drv)
  eq(code, 3, "windows: no driver is a skip")
  has(err, "sheet-driver is not installed", "windows: ... with its reason")

  -- never on the workstation, whatever allows the other runs there
  for _, argv in ipairs({ { "--windows" }, { "--window", "7:42" } }) do
    got, drv = running({})
    code, _, err = win(argv, drv, function(name)
      return ({ NVIM_MACHINE_ROLE = "workstation ", TESTING_ALLOW_WORKSTATION = "1" })[name]
    end)
    eq({ code, got.closed }, { 2, 0 }, "workstation: refused, no driver is made")
    has(err, "workstation", "workstation: ... and says so")
  end
  os.remove(base .. "/.testing.lua")

  -- 4. for real: a page in a headless browser -------------------------------------------------------------------------
  local page = base .. "/page.html"
  f = assert(io.open(page, "wb"))
  f:write([[<!doctype html><html><head><title>Scan me</title></head><body>
<header><h1>Demo</h1><nav><a href="#a">Home</a><a href="#b">Docs</a></nav></header>
<main><form><label>Name <input data-testid="name"></label>
<button>Save</button><button data-testid="save2">Save</button><button>Cancel</button>
<input type="checkbox" aria-label="Agree"></form>
<div data-testid="plain">Just text</div><ul><li>one</li><li>two</li><li><span>alone</span></li></ul>
<section id="more-482913"><a href="#x">More</a><a href="#y">More</a></section>
<iframe data-testid="inner" srcdoc="<button>Save</button><button>Deep</button><iframe title='nest' srcdoc='<button>Deep</button>'></iframe>"></iframe>
<div id="host"><template shadowrootmode="open"><button>In</button><button>In</button></template></div></main></body></html>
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
    -- (the frames repeat names of the page: they are looked at by their way below)
    if not e.frames then
      by[key] = e
    end
  end
  local function at(key)
    local e = by[key]
    ok(e ~= nil, "real: there is " .. key .. " in " .. vim.inspect(vim.tbl_keys(by)))
    return e or {}
  end
  -- every unique element carries its checked stages, the target first; one that is not has none
  local odd = vim.tbl_filter(function(e)
    if e.unique then
      return type(e.stages) ~= "table" or not vim.deep_equal(e.stages[1], e.target)
    end
    return e.stages ~= nil
  end, doc.elements)
  eq(odd, {}, "real: stages")
  eq(#(at("heading:Demo:vim.NIL").stages or {}) > 1, true, "real: role and then a path")
  eq(
    { at("heading:Demo:vim.NIL").target, at("heading:Demo:vim.NIL").unique },
    { { role = "heading", name = "Demo" }, true },
    "real: a heading by role and name"
  )
  -- in a frame: the way there (one `frame` step each) and a target that holds inside it
  local framed = {}
  for _, e in ipairs(doc.elements) do
    if e.frames then
      framed[#framed + 1] = { e.frames, e.target, e.unique }
    end
  end
  local inner = '[data-testid="inner"]'
  eq(framed, {
    { { inner }, { role = "button", name = "Save" }, true },
    { { inner }, { role = "button", name = "Deep" }, true },
    { { inner }, "iframe", true },
    { { inner, "iframe" }, { role = "button", name = "Deep" }, true },
  }, "real: the elements of the frames")
  local first_save = at("button:Save:vim.NIL")
  eq(
    { first_save.target, first_save.unique, first_save.matches, first_save.fragile },
    { "form > button:nth-of-type(1)", true, 1, true },
    "real: two buttons Save: the one without a test id by its place, marked fragile"
  )
  -- the twins: every one has a path of its own, a generated id is no anchor, a shadow root goes behind its host
  local paths = {}
  for _, e in ipairs(doc.elements) do
    eq(e.unique, true, "real: every element has a unique target: " .. vim.inspect(e))
    if e.fragile then
      paths[#paths + 1] = e.target
    end
  end
  eq(
    vim.tbl_filter(function(t)
      return t:find("section", 1, true) ~= nil or t:find("#host", 1, true) ~= nil
    end, paths),
    {
      "section > a:nth-of-type(1)",
      "section > a:nth-of-type(2)",
      "#host button:nth-of-type(1)",
      "#host button:nth-of-type(2)",
    },
    "real: the paths of the twins"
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
    { alone.target, alone.unique, alone.fragile },
    { "li:nth-of-type(3)", true, true },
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
