-- TESTS/testing/sheet_browser_spec.lua -- the "browser" engine of test sheets (testing.sheet.browser): the shape
-- check per engine, the skip when a prerequisite is missing, the runner's answer with a fake runner and, where
-- node, playwright-core and chromium exist, one real page (Tab moves the focus, a failed expectation is red).
-- @cache-allow time processes
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local sheet = require("testing.sheet")
  local browser = require("testing.sheet.browser")

  -- 1. the shape ----------------------------------------------------------------------------------------------------
  local s, err = sheet.validate({
    id = "page.tab",
    title = "Tab order",
    engine = "browser",
    steps = {
      { open = "page.html" },
      { press = "Tab" },
      { expect = "document.activeElement.id === 'a'" },
    },
  })
  ok(s ~= nil, "a browser sheet loads: " .. tostring(err))
  eq(s.sizes, { { rows = 700, cols = 1000 } }, "its default size is a viewport in pixels")

  local _, e1 =
    sheet.validate({ id = "x", title = "x", engine = "browser", steps = { { keys = "x" } } })
  ok(
    tostring(e1):find("keys is not a step of a browser sheet", 1, true) ~= nil,
    "an rpc step in a browser sheet is refused: " .. tostring(e1)
  )
  local _, e2 = sheet.validate({ id = "x", title = "x", steps = { { press = "Tab" } } })
  ok(
    tostring(e2):find("press is not a step of a rpc sheet", 1, true) ~= nil,
    "a browser step in an rpc sheet is refused: " .. tostring(e2)
  )
  local _, e3 = sheet.validate({ id = "x", title = "x", engine = "browser", steps = {} })
  ok(tostring(e3):find("browser sheet needs steps", 1, true) ~= nil, "a browser sheet needs steps")

  for _, bad in ipairs({
    { shot = "../../escape" },
    { shot = "a/b" },
    { shot = "" },
    { open = "" },
    { press = "" },
    { click = "" },
    { hover = "" },
    { focus = "" },
    { blur = false },
    { blur = "#k" },
    { scheme = "blue" },
    { scheme = "" },
    { drag = {} },
    { drag = { from = "#a" } },
    { drag = { from = "#a", to = "" } },
    { drag = { from = "#a", to = 3 } },
    { drag = { from = "#a", to = "#b", via = "#c" } },
    { frame = "" },
    { frame = true },
    { frame = 3 },
  }) do
    local _, why = sheet.validate({ id = "x", title = "x", engine = "browser", steps = { bad } })
    ok(why ~= nil, "a step with an unusable value is refused at load: " .. vim.inspect(bad))
  end

  -- 2. skips and the runner's answer, with a fake runner -------------------------------------------------------------
  local pw_dir = browser.playwright_dir(
    vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.dirname(
          vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
        )
      )
    )
  )
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-browser-sheet"
  vim.fn.mkdir(root, "p")
  local function run(answer)
    return sheet.run(s, {
      root = root,
      node = "node",
      playwright_dir = root,
      run = function()
        return answer
      end,
    })
  end
  local skipped = run({ code = 77, stdout = "SKIP: chromium cannot be started\n", stderr = "" })
  ok(skipped.ok and skipped.status == "skip", "exit 77 is a reported skip, not a pass")
  eq(skipped.skipped, "chromium cannot be started", "... with the reason")
  local failed = run({
    code = 0,
    stdout = '{"failures":["1000x700 step 2, press Tab: boom"],"shots":[]}\n',
    stderr = "",
  })
  ok(not failed.ok and failed.status == "fail", "a failure of the runner's answer is red")
  eq(failed.failures, { "1000x700 step 2, press Tab: boom" }, "... with its line")
  local broken = run({ code = 1, stdout = "", stderr = "SyntaxError" })
  ok(
    not broken.ok and broken.failures[1]:find("SyntaxError", 1, true) ~= nil,
    "a runner that crashes is red, never green"
  )

  -- 2a. playwright-core from a linked worktree (an app's D:\ClaudeWorktrees\...): it has no node_modules and no
  -- mdview.nvim beside it, its main checkout has playwright-core; without one anywhere the skip names where it looked
  do
    local saved = vim.env.TESTING_PLAYWRIGHT_DIR
    vim.env.TESTING_PLAYWRIGHT_DIR = nil
    local base = vim.fs.normalize(vim.fn.tempname()) .. "-pw-worktree"
    local main, wt = base .. "/repos/proj", base .. "/worktrees/proj-wt"
    vim.fn.mkdir(main .. "/.git/worktrees/proj-wt", "p")
    vim.fn.mkdir(wt, "p")
    local function put(path, text)
      local w = assert(io.open(path, "wb"))
      w:write(text)
      w:close()
    end
    put(wt .. "/.git", "gitdir: " .. main .. "/.git/worktrees/proj-wt\n")
    put(main .. "/.git/worktrees/proj-wt/commondir", "../..\n")
    eq(browser.main_checkout(wt), main, "a linked worktree knows its main checkout")
    eq(browser.main_checkout(main), nil, "a main checkout has none")

    local found, looked = browser.playwright_dir(wt)
    eq(found, nil, "no playwright-core anywhere: nil")
    eq(
      looked,
      { wt, base .. "/worktrees/mdview.nvim", main, base .. "/repos/mdview.nvim" },
      "... it looked in the worktree, beside it, in the main checkout and beside that"
    )
    local miss = sheet.run(s, {
      root = wt,
      node = "node",
      run = function()
        error("the runner must not start without playwright-core")
      end,
    })
    ok(miss.status == "skip", "without playwright-core the sheet is a skip")
    ok(
      tostring(miss.skipped):find("looked in " .. wt .. ", ", 1, true) ~= nil
        and tostring(miss.skipped):find(main, 1, true) ~= nil
        and tostring(miss.skipped):find("TESTING_PLAYWRIGHT_DIR", 1, true) ~= nil,
      "... whose reason names the folders and the way out: " .. tostring(miss.skipped)
    )

    vim.fn.mkdir(main .. "/node_modules/playwright-core", "p")
    put(main .. "/node_modules/playwright-core/package.json", '{"name":"playwright-core"}')
    eq(browser.playwright_dir(wt), main, "playwright-core of the main checkout serves its worktree")

    vim.fn.delete(main .. "/node_modules", "rf")
    local beside = base .. "/repos/mdview.nvim"
    vim.fn.mkdir(beside .. "/node_modules/playwright-core", "p")
    put(beside .. "/node_modules/playwright-core/package.json", '{"name":"playwright-core"}')
    eq(browser.playwright_dir(wt), beside, "... else mdview.nvim beside the main checkout")
    vim.env.TESTING_PLAYWRIGHT_DIR = saved
    vim.fn.delete(base, "rf")
  end

  -- 2b. a browser slow to close (Chrome on Windows takes half a minute and more): the answer is out at once, and the
  -- runner leaves after its bound instead of waiting for it (it used to run into the plan's limit, exit 124)
  if vim.fn.executable("node") == 1 then
    local fake = root .. "/slow-close"
    vim.fn.mkdir(fake .. "/node_modules/playwright-core", "p")
    local function put(path, text)
      local w = assert(io.open(path, "wb"))
      w:write(text)
      w:close()
    end
    put(fake .. "/package.json", "{}")
    put(
      fake .. "/node_modules/playwright-core/package.json",
      '{"name":"playwright-core","main":"index.js"}'
    )
    put(
      fake .. "/node_modules/playwright-core/index.js",
      "exports.chromium = { launch: async () => ({ close: () => new Promise(() => {}) }) };"
    )
    -- no size: the plan is only the start and the end of the browser
    put(
      fake .. "/plan.json",
      ('{"playwright_dir":%s,"sizes":[],"steps":[],"id":"slow"}'):format(vim.json.encode(fake))
    )
    local repo = vim.fs.dirname(
      vim.fs.dirname(
        vim.fs.dirname(
          vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
        )
      )
    )
    local runner = repo .. "/lua/testing/sheet/browser_runner.mjs"
    local done = vim.system({ "node", runner, fake .. "/plan.json" }, { text = true }):wait(30000)
    ok(
      done.code == 0,
      ("a browser that never closes does not keep the runner (exit %s)"):format(tostring(done.code))
    )
    ok(
      (done.stdout or ""):find('"failures":[]', 1, true) ~= nil,
      "... with its answer out: " .. tostring(done.stdout)
    )

    -- an extension's profile closes as slowly: the clean-up after it (the profile, a native host's key) still runs
    put(
      fake .. "/node_modules/playwright-core/index.js",
      "exports.chromium = { launchPersistentContext: async () => ({ close: () => new Promise(() => {}) }) };"
    )
    vim.fn.mkdir(fake .. "/ext", "p")
    put(fake .. "/ext/manifest.json", '{"name":"x","version":"1","manifest_version":3}')
    put(
      fake .. "/plan-ext.json",
      ('{"playwright_dir":%s,"extension":%s,"sizes":[],"steps":[],"id":"slow"}'):format(
        vim.json.encode(fake),
        vim.json.encode(fake .. "/ext")
      )
    )
    local tmp = fake .. "/tmp"
    vim.fn.mkdir(tmp, "p")
    local ext = vim
      .system(
        { "node", runner, fake .. "/plan-ext.json" },
        { text = true, env = { TEMP = tmp, TMP = tmp, TMPDIR = tmp } }
      )
      :wait(30000)
    ok(ext.code == 0, ("the extension's run leaves too (exit %s)"):format(tostring(ext.code)))
    eq(
      vim.fn.glob(tmp .. "/testing-sheet-profile-*", false, true),
      {},
      "... and its profile is gone"
    )

    -- 2c. the address an `open` of a file loads: a query and a fragment stay as written instead of becoming part of
    -- the file's name (`#` was sent as %23, so the page was not found); a file really named with `#` still loads
    put(
      fake .. "/node_modules/playwright-core/index.js",
      "const fs = require('fs');\n"
        .. "const page = { goto: async (url) => fs.appendFileSync(process.env.TESTING_SPEC_GOTO, url + '\\n'), close: async () => {} };\n"
        .. "exports.chromium = { launch: async () => ({ newPage: async () => page, close: async () => {} }) };\n"
    )
    vim.fn.mkdir(fake .. "/pages", "p")
    put(fake .. "/pages/a.html", "<p>a</p>")
    put(fake .. "/pages/b#c.html", "<p>b</p>")
    local opens = {
      "pages/a.html#tab",
      "pages/a.html?x=1",
      "pages/a.html?x=1&y=a/b#tab",
      "pages/b#c.html",
      "pages/b#c.html#tab",
      "pages/a.html",
      fake .. "/pages/a.html#tab",
      "https://example.test/p?q=1#f",
      "pages/none.html#tab",
    }
    local steps = {}
    for _, value in ipairs(opens) do
      steps[#steps + 1] = { open = value }
    end
    put(
      fake .. "/plan-open.json",
      vim.json.encode({
        playwright_dir = fake,
        root = fake,
        id = "open",
        sizes = { { cols = 800, rows = 600 } },
        steps = steps,
      })
    )
    local log = fake .. "/goto.log"
    local went = vim
      .system(
        { "node", runner, fake .. "/plan-open.json" },
        { text = true, env = { TESTING_SPEC_GOTO = log } }
      )
      :wait(30000)
    ok(
      went.code == 0 and (went.stdout or ""):find('"failures":[]', 1, true) ~= nil,
      ("the plan of opens runs (exit %s): %s"):format(tostring(went.code), tostring(went.stdout))
    )
    local urls = vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
    eq(#urls, #opens, "every open reaches the page")
    -- the address of the plain file, as node writes it: every other one is this one and what the sheet added
    local plain = urls[6] or ""
    ok(
      plain:find("^file:///") ~= nil and plain:sub(-#"/pages/a.html") == "/pages/a.html",
      "a file below the root: " .. plain
    )
    eq(urls[1], plain .. "#tab", "a fragment stays a fragment")
    eq(urls[2], plain .. "?x=1", "a query stays a query")
    eq(urls[3], plain .. "?x=1&y=a/b#tab", "both, as written")
    local named = plain:gsub("a%.html$", "b%%23c.html")
    eq(urls[4], named, "a file really named with # is that file")
    eq(urls[5], named .. "#tab", "... with a fragment of its own")
    eq(urls[7], plain .. "#tab", "an absolute path takes a fragment too")
    eq(urls[8], "https://example.test/p?q=1#f", "a URL is left alone")
    eq(
      urls[9],
      (plain:gsub("a%.html$", "none.html#tab")),
      "a file that is not there ends at the first sign"
    )
  end

  -- 3. a real page, where node, playwright-core and chromium exist --------------------------------------------------
  local f = assert(io.open(root .. "/page.html", "wb"))
  f:write(
    '<!doctype html><button id="a">A</button><button id="b">B</button><button id="c">C</button>'
  )
  f:close()
  local real = sheet.run(
    assert(sheet.validate({
      id = "page.tab",
      title = "Tab order",
      engine = "browser",
      steps = {
        { open = "page.html" },
        { press = "Tab" },
        { expect = "document.activeElement.id === 'a'", note = "first Tab: A" },
        { press = "Tab" },
        { press = "Tab" },
        { wait = "document.activeElement.id === 'c'" },
        { press = "Shift+Tab" },
        { expect = "document.activeElement.id === 'b'", note = "Shift+Tab goes back" },
        { click = "#a" },
        { expect = "document.activeElement.id === 'a'" },
        { shot = "focus" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  if real.status == "skip" then
    print("n/a  " .. tostring(real.skipped) .. ": the real page is skipped")
    return
  end
  ok(real.ok, "the real page: " .. table.concat(real.failures, "; "))
  ok(
    vim.uv.fs_stat(root .. "/TESTS/sheets/out/page.tab.focus.1000x700.png") ~= nil,
    "the screenshot is an artifact"
  )

  local red = sheet.run(
    assert(sheet.validate({
      id = "page.red",
      title = "Wrong focus",
      engine = "browser",
      steps = {
        { open = "page.html" },
        { press = "Tab" },
        { expect = "document.activeElement.id === 'c'", note = "wrong on purpose" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    not red.ok and red.failures[1]:find("wrong on purpose", 1, true) ~= nil,
    "a wrong expectation is red and names its note"
  )

  -- 3b. a form by role, name and text, as an E2E test finds it: fill a field, press a button, wait for a text
  local form = assert(io.open(root .. "/form.html", "wb"))
  form:write(table.concat({
    "<!doctype html>",
    '<label for="n">Name</label><input id="n">',
    "<button id=\"save\" onclick=\"document.getElementById('out').textContent = 'Saved ' + n.value\">Save</button>",
    '<button aria-label="Close dialog">x</button><a href="#top">Top</a><h2>Settings</h2>',
    '<p id="out"></p>',
  }, "\n"))
  form:close()
  local filled = sheet.run(
    assert(sheet.validate({
      id = "page.form",
      title = "Fill and save",
      engine = "browser",
      steps = {
        { open = "form.html" },
        { fill = { role = "textbox", name = "Name" }, value = "Ada" },
        {
          expect = "document.getElementById('n').value === 'Ada'",
          note = "the field holds the text",
        },
        { fill = "#n", value = "Grace" },
        {
          expect = "document.getElementById('n').value === 'Grace'",
          note = "filled again by a selector",
        },
        { click = { role = "button", name = "Save" } },
        { wait = { text = "Saved Grace" }, note = "the page shows what the click did" },
        { focus = { role = "button", name = "Close dialog" } },
        { expect = "document.activeElement.getAttribute('aria-label') === 'Close dialog'" },
        { hover = { text = "Top" } },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    filled.ok,
    "fill, role and text targets on a real page: " .. table.concat(filled.failures, "; ")
  )
  local missing = sheet.run(
    assert(sheet.validate({
      id = "page.missing",
      title = "No such button",
      engine = "browser",
      steps = { { open = "form.html" }, { click = { role = "button", name = "Delete" } } },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    not missing.ok and (missing.failures[1] or ""):find('role=button "Delete"', 1, true) ~= nil,
    "a target that is not there is red and named: " .. tostring(missing.failures[1])
  )
  -- a CSS selector that matches several elements takes the first (Save comes before Close dialog), as sheets written
  -- before role and text targets expect (docmap.nvim's edge-hover hovers `#hsvg .hedge-hit` over many arrows)
  local first = sheet.run(
    assert(sheet.validate({
      id = "page.first",
      title = "A selector with two matches",
      engine = "browser",
      steps = {
        { open = "form.html" },
        { fill = "input", value = "Lin" },
        { click = "button" },
        { wait = { text = "Saved Lin" }, note = "the first button was clicked" },
        { hover = "button" },
        { focus = "button" },
        {
          expect = "document.activeElement.id === 'save'",
          note = "the first button has the focus",
        },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    first.ok,
    "a selector with several matches takes the first: " .. table.concat(first.failures, "; ")
  )
  local ambiguous = sheet.run(
    assert(sheet.validate({
      id = "page.ambiguous",
      title = "Two buttons by role",
      engine = "browser",
      steps = { { open = "form.html" }, { click = { role = "button" } } },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(not ambiguous.ok, "a role target with two matches stays red (strict)")

  -- the search of the webview runner (WebDriver has no role locator: FIND_TARGET) finds the same elements here
  local runner_src = table.concat(
    vim.fn.readfile(
      vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
        .. "/../../lua/testing/sheet/webview_runner.mjs"
    ),
    "\n"
  )
  local body = runner_src:match("export const FIND_TARGET = `(.-)`;")
  ok(body ~= nil, "the runner has FIND_TARGET")
  -- the template literal's `\\` is one backslash in the script the page runs
  body = (body or ""):gsub("\\\\", "\\")
  local function finds(t, id)
    return ("(function () { %s }).call(null, %s) === document.getElementById(%q)"):format(
      body,
      vim.json.encode(t),
      id
    )
  end
  local found = sheet.run(
    assert(sheet.validate({
      id = "page.find",
      title = "The webview's search",
      engine = "browser",
      steps = {
        { open = "form.html" },
        { expect = finds({ role = "textbox", name = "Name" }, "n"), note = "a field by its label" },
        {
          expect = finds({ role = "button", name = "Save" }, "save"),
          note = "a button by its text",
        },
        { expect = finds({ text = "Save" }, "save"), note = "by text" },
        {
          expect = ("(function () { %s }).call(null, %s).count === 2"):format(
            body,
            vim.json.encode({ role = "button" })
          ),
          note = "two buttons: no single match",
        },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(found.ok, "FIND_TARGET in a real page: " .. table.concat(found.failures, "; "))

  -- 4. the looks of a control: under the pointer, with the focus, light and dark (the hand test "hover, focus, colours")
  local looks = assert(io.open(root .. "/looks.html", "wb"))
  looks:write(table.concat({
    "<!doctype html><style>",
    "#k { background: rgb(0, 0, 255); outline: none; }",
    "#k:hover { background: rgb(255, 0, 0); }",
    "#k:focus { outline: 3px solid rgb(0, 128, 0); }",
    "@media (prefers-color-scheme: dark) { body { background: rgb(0, 0, 0); } }",
    '</style><button id="k">K</button><p id="away">away</p>',
  }, "\n"))
  looks:close()
  local function bg(sel)
    return ("getComputedStyle(document.querySelector('%s')).backgroundColor"):format(sel)
  end
  local styled = sheet.run(
    assert(sheet.validate({
      id = "page.looks",
      title = "Hover, focus, scheme",
      engine = "browser",
      steps = {
        { open = "looks.html" },
        { scheme = "light" },
        { expect = bg("#k") .. " === 'rgb(0, 0, 255)'", note = "at rest" },
        { hover = "#k" },
        { expect = bg("#k") .. " === 'rgb(255, 0, 0)'", note = "under the pointer" },
        { shot = "hover" },
        { hover = "#away" },
        { expect = bg("#k") .. " === 'rgb(0, 0, 255)'", note = "the pointer moved away" },
        { focus = "#k" },
        { expect = "document.activeElement.id === 'k'", note = "focused" },
        {
          expect = "getComputedStyle(document.querySelector('#k')).outlineColor === 'rgb(0, 128, 0)'",
          note = "the focus ring shows",
        },
        { scheme = "dark" },
        { expect = bg("body") .. " === 'rgb(0, 0, 0)'", note = "dark scheme" },
        { scheme = "light" },
        { expect = bg("body") .. " !== 'rgb(0, 0, 0)'", note = "back to light" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(styled.ok, "hover, focus and scheme on a real page: " .. table.concat(styled.failures, "; "))
  ok(
    vim.uv.fs_stat(root .. "/TESTS/sheets/out/page.looks.hover.1000x700.png") ~= nil,
    "the shot under the pointer is an artifact"
  )
  local unhovered = sheet.run(
    assert(sheet.validate({
      id = "page.nohover",
      title = "No hover",
      engine = "browser",
      steps = {
        { open = "looks.html" },
        { expect = bg("#k") .. " === 'rgb(255, 0, 0)'", note = "red only under the pointer" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(not unhovered.ok, "without a hover step the control is not in its hover state")

  -- 5. blur: the focus leaves; red when a handler hands it on --------------------------------------------------------
  local handed = assert(io.open(root .. "/blur.html", "wb"))
  handed:write(table.concat({
    '<!doctype html><input id="a"><input id="b">',
    '<input id="c" onblur="document.getElementById(\'b\').focus()">',
  }, "\n"))
  handed:close()
  local blurred = sheet.run(
    assert(sheet.validate({
      id = "page.blur",
      title = "Blur",
      engine = "browser",
      steps = {
        { open = "blur.html" },
        { focus = "#a" },
        { expect = "document.activeElement.id === 'a'", note = "focused" },
        { blur = true },
        { expect = "document.activeElement === document.body", note = "the focus is gone" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(blurred.ok, "blur takes the focus: " .. table.concat(blurred.failures, "; "))
  local passed_on = sheet.run(
    assert(sheet.validate({
      id = "page.blur-handler",
      title = "Blur handed on",
      engine = "browser",
      steps = { { open = "blur.html" }, { focus = "#c" }, { blur = true } },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    not passed_on.ok and (passed_on.failures[1] or ""):find("the focus is on", 1, true) ~= nil,
    "a blur whose handler hands the focus to another element is red: "
      .. table.concat(passed_on.failures, "; ")
  )

  -- 6. drag: an item dragged onto a drop zone lands there (HTML5 drag and drop) ---------------------------------------
  local dnd = assert(io.open(root .. "/drag.html", "wb"))
  dnd:write(table.concat({
    '<!doctype html><div id="item" draggable="true" style="width:80px;height:30px">item</div>',
    '<div id="zone" style="width:200px;height:100px;margin-top:40px;border:1px solid">zone</div>',
    "<script>",
    "const zone = document.getElementById('zone');",
    "document.getElementById('item').addEventListener('dragstart', (e) => e.dataTransfer.setData('text/plain', 'item'));",
    "zone.addEventListener('dragover', (e) => e.preventDefault());",
    "zone.addEventListener('drop', (e) => { e.preventDefault(); window.dropped = e.dataTransfer.getData('text/plain'); });",
    "</script>",
  }, "\n"))
  dnd:close()
  local dragged = sheet.run(
    assert(sheet.validate({
      id = "page.drag",
      title = "Drag",
      engine = "browser",
      steps = {
        { open = "drag.html" },
        { expect = "window.dropped === undefined", note = "nothing dropped yet" },
        { drag = { from = "#item", to = "#zone" } },
        { expect = "window.dropped === 'item'", note = "the item landed in the zone" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(dragged.ok, "drag drops the item: " .. table.concat(dragged.failures, "; "))
  -- the zone below the viewport: it must be scrolled into view, and the drag must still start on the item
  local far = assert(io.open(root .. "/drag-far.html", "wb"))
  far:write(table.concat({
    '<!doctype html><div id="item" draggable="true" style="width:80px;height:30px">item</div>',
    '<div id="zone" style="width:200px;height:100px;margin-top:3000px;border:1px solid">zone</div>',
    "<script>",
    "const zone = document.getElementById('zone');",
    "document.getElementById('item').addEventListener('dragstart', (e) => e.dataTransfer.setData('text/plain', 'item'));",
    "zone.addEventListener('dragover', (e) => e.preventDefault());",
    "zone.addEventListener('drop', (e) => { e.preventDefault(); window.dropped = e.dataTransfer.getData('text/plain'); });",
    "</script>",
  }, "\n"))
  far:close()
  local dragged_far = sheet.run(
    assert(sheet.validate({
      id = "page.drag-far",
      title = "Drag onto a zone below the viewport",
      engine = "browser",
      steps = {
        { open = "drag-far.html" },
        { drag = { from = "#item", to = "#zone" } },
        { expect = "window.dropped === 'item'", note = "the item landed in the zone" },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    dragged_far.ok,
    "a drag onto a zone that must be scrolled into view drops the item: "
      .. table.concat(dragged_far.failures, "; ")
  )
  local missed = sheet.run(
    assert(sheet.validate({
      id = "page.drag-missing",
      title = "Drag to nowhere",
      engine = "browser",
      steps = { { open = "drag.html" }, { drag = { from = "#item", to = "#nowhere" } } },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  ok(
    not missed.ok and (missed.failures[1] or ""):find("drag #item -> #nowhere", 1, true) ~= nil,
    "a drag onto an element that is not there is red and names both: "
      .. table.concat(missed.failures, "; ")
  )

  -- 8. frame: the steps after it act in the iframe, `frame = false` is the window again ------------------------------
  local framed = assert(io.open(root .. "/frame.html", "wb"))
  framed:write(table.concat({
    '<!doctype html><p id="outer">outer</p>',
    "<iframe id=\"f\" srcdoc=\"<button id='in' onclick='this.dataset.hit=1'>in</button>\"></iframe>",
  }, "\n"))
  framed:close()
  local in_frame = sheet.run(
    assert(sheet.validate({
      id = "page.frame",
      title = "Frame",
      engine = "browser",
      steps = {
        { open = "frame.html" },
        { frame = "#f" },
        { click = "#in", note = "a button only the frame has" },
        {
          expect = "document.getElementById('in').dataset.hit === '1'",
          note = "clicked, read in the frame",
        },
        { frame = false },
        {
          expect = "document.getElementById('in') === null && document.getElementById('outer') !== null",
        },
      },
    })),
    { root = root, playwright_dir = pw_dir }
  )
  if in_frame.status ~= "skip" then
    ok(
      in_frame.ok,
      "frame: steps act in the iframe, then in the window: "
        .. table.concat(in_frame.failures, "; ")
    )
    local not_frame = sheet.run(
      assert(sheet.validate({
        id = "page.no-frame",
        title = "No frame",
        engine = "browser",
        steps = { { open = "frame.html" }, { frame = "#outer" } },
      })),
      { root = root, playwright_dir = pw_dir }
    )
    ok(
      (not_frame.failures[1] or ""):find("#outer is no iframe", 1, true) ~= nil,
      "frame on an element that is no iframe is red: " .. table.concat(not_frame.failures, "; ")
    )
  end

  -- 7. the size of a browser sheet is pixels: a tall page is fine, the size of a terminal grid stays small ------------
  local tall = {
    id = "t",
    title = "t",
    engine = "browser",
    steps = { { open = "x" } },
    sizes = { { cols = 1000, rows = 2400 } },
  }
  ok(sheet.validate(tall) ~= nil, "a browser sheet may be 2400 pixels tall")
  tall.sizes = { { cols = 1000, rows = 4001 } }
  ok(select(2, sheet.validate(tall)) ~= nil, "but not beyond 4000")
  local grid =
    { id = "g", title = "g", steps = { { keys = "x" } }, sizes = { { cols = 80, rows = 1001 } } }
  ok(select(2, sheet.validate(grid)) ~= nil, "an rpc sheet stays within 1000 cells")
end
