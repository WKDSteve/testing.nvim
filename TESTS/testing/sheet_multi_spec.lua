-- TESTS/testing/sheet_multi_spec.lua -- a sheet with several targets (`engine = "multi"`, testing.sheet.multi): the
-- shape check, the dispatch of each step to the driver of its target with stand-in drivers, `as` and `${name}`, and,
-- where node, playwright-core and chromium exist, a real run: an editor child writes a page and names it, a real page
-- shows what the editor wrote, a second editor child gets the same name.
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
  local function has(text, part, msg)
    return ok(
      type(text) == "string" and text:find(part, 1, true) ~= nil,
      ("%s: %q in %s"):format(msg, part, vim.inspect(text))
    )
  end
  local sheet = require("testing.sheet")
  local multi = require("testing.sheet.multi")
  local session_mod = require("testing.sheet.session")

  local function base(extra)
    return vim.tbl_extend("force", {
      id = "two.targets",
      title = "An editor and a page",
      engine = "multi",
      targets = {
        editor = { engine = "rpc", size = { rows = 20, cols = 70 } },
        page = { engine = "browser" },
      },
      steps = {
        { on = "editor", lua = "return 'x'", as = "link" },
        { on = "page", open = "${link}" },
      },
    }, extra or {})
  end

  -- 1. the shape ----------------------------------------------------------------------------------------------------
  local s, err = sheet.validate(base())
  ok(s ~= nil, "a multi sheet loads: " .. tostring(err))
  eq(s.targets.page.size, { rows = 700, cols = 1000 }, "a page target's default size is pixels")
  eq(s.sizes, { { rows = 20, cols = 70 } }, "the run's one size is the first target's, by name")
  eq(
    sheet.target_names(s.targets),
    { "editor", "page" },
    "targets start in the order of their names"
  )

  local function refused(t, part, msg)
    local _, why = sheet.validate(t)
    has(why, part, msg)
  end
  refused(base({ targets = {} }), "names its targets", "no targets")
  refused(
    { id = "x", title = "x", engine = "web", steps = {} },
    "webview or manual, or multi (several targets)",
    "an unknown engine: the message names multi too"
  )
  refused(base({ targets = { { engine = "rpc" } } }), "names its targets", "targets as a list")
  refused(
    base({ targets = { ["1x"] = { engine = "rpc" } } }),
    "is no name",
    "a target name from a letter"
  )
  refused(
    base({ targets = { editor = { engine = "manual" } } }),
    "engine must be rpc, browser, webview or desktop",
    "a manual target"
  )
  refused(
    base({ targets = { editor = { engine = "multi" } } }),
    "engine must be rpc, browser, webview or desktop",
    "a multi target"
  )
  refused(
    base({ targets = { app = { engine = "webview" } } }),
    "a webview target names its app",
    "a webview target without an app"
  )
  refused(
    base({ targets = { editor = { engine = "rpc", size = { rows = 24, cols = 2000 } } } }),
    "targets.editor.size",
    "a size beyond the cells of an editor"
  )
  refused(
    base({ targets = { editor = { engine = "rpc", window = 1 } } }),
    "unknown field window",
    "an unknown field of a target"
  )
  refused(
    base({ steps = { { lua = "return 1" } } }),
    "names its target: on = one of editor, page",
    "a step without on"
  )
  refused(base({ steps = { { on = "nowhere", lua = "x()" } } }), "is no target", "on a stranger")
  refused(
    base({ steps = { { on = "editor", click = "#a" } } }),
    "click is not a step of the rpc target editor",
    "a page step on an editor"
  )
  refused(
    base({ steps = { { on = "page", keys = "j" } } }),
    "keys is not a step of the browser target page",
    "an editor step on a page"
  )
  refused(
    base({ steps = { { on = "page", expect = "1", as = "x" } } }),
    "as keeps what a lua step of an rpc target returns",
    "as on a page"
  )
  refused(
    base({ steps = { { on = "editor", lua = "return 1", as = "a b" } } }),
    "as: a name",
    "as is a name"
  )
  refused(base({ sizes = { { rows = 24, cols = 80 } } }), "has no sizes", "sizes on a multi sheet")
  refused(base({ app = "relay" }), "an app per target", "an app of the whole sheet")
  refused(
    { id = "x", title = "x", targets = { a = { engine = "rpc" } }, steps = { { lua = "x()" } } },
    "targets belongs to a multi sheet",
    "targets on an rpc sheet"
  )
  refused(
    base({
      targets = { page = { engine = "browser" } },
      steps = { { on = "page", open = "a.html" } },
      requires = { { lua = "true", reason = "r" } },
    }),
    "requires belongs to an rpc sheet",
    "requires without an rpc target"
  )
  local with_rpc = sheet.validate(base({ requires = { { lua = "true", reason = "r" } } }))
  ok(with_rpc ~= nil, "requires with an rpc target loads")
  local asked = sheet.validate(base({ steps = { { ask = "does it read well?" } } }))
  ok(asked ~= nil, "a question needs no target")
  eq(asked.judge, { "does it read well?" }, "... and waits for a person as judge")

  -- the sheet of one target: its steps without on and as, the rpc fields for an rpc target only
  local sub = multi.target_sheet(with_rpc, "editor")
  eq(sub.engine, "rpc", "the editor's sheet is an rpc sheet")
  eq(sub.steps, { { lua = "return 'x'" } }, "with its steps, without on and as")
  eq(sub.requires, with_rpc.requires, "and the rpc fields of the sheet")
  local page = multi.target_sheet(with_rpc, "page")
  eq(page.requires, nil, "a page gets no rpc field")
  eq(page.sizes, { { rows = 700, cols = 1000 } }, "each target its own size")

  eq(
    require("testing.sheet.keep").expand(
      { open = "${link}/x", keep = "${other}" },
      { link = "file:///a" }
    ),
    {
      open = "file:///a/x",
      keep = "${other}",
    },
    "${name} of a kept value is filled in, any other stays for the target"
  )

  -- 2. dispatch, with stand-in drivers -------------------------------------------------------------------------------
  local log = {}
  local function stand_in(name, opts)
    opts = opts or {}
    return {
      open_size = function(size)
        log[#log + 1] = ("open %s %dx%d"):format(name, size.cols, size.rows)
        return opts.answer
      end,
      run = function(step)
        log[#log + 1] = ("run %s %s"):format(name, step.open or step.lua or "?")
        if step.lua then
          -- what the child would do: run the chunk (here, in this process)
          local chunk = assert(load(step.lua))
          local fine, raised = pcall(chunk)
          if not fine then
            return { raised = raised }
          end
        end
        return opts.reason and { reason = opts.reason } or {}
      end,
      close_size = function()
        log[#log + 1] = "close_size " .. name
      end,
      close = function()
        log[#log + 1] = "close " .. name
      end,
    }
  end
  local two = assert(sheet.validate(base({
    targets = {
      editor = { engine = "rpc" },
      editor2 = { engine = "rpc" },
      page = { engine = "browser" },
    },
    steps = {
      {
        on = "editor",
        lua = "return 'file:///doc.html'",
        as = "link",
        note = "the editor names it",
      },
      { on = "page", open = "${link}" },
      { on = "editor2", lua = "assert(('${link}') == 'file:///doc.html')" },
      { ask = "does it look right?" },
    },
  })))
  local session = session_mod.open(two, {
    root = vim.fn.getcwd(),
    drivers = {
      editor = stand_in("editor"),
      editor2 = stand_in("editor2"),
      page = stand_in("page"),
    },
  })
  while session:peek() do
    session:step()
  end
  session:close()
  local result = session:result()
  ok(result.ok, "the stand-in run is green: " .. table.concat(result.failures, "; "))
  eq(
    log[1],
    "open editor 80x24",
    "the targets open in the order of their names, each with its size"
  )
  eq(log[2], "open editor2 80x24", "...")
  eq(log[3], "open page 1000x700", "...")
  ok(log[4]:find("^run editor ") ~= nil, "the first step runs on the editor")
  eq(log[5], "run page file:///doc.html", "the page opens what the editor kept, as ${link}")
  eq(
    log[6],
    [[run editor2 assert(('file:///doc.html') == 'file:///doc.html')]],
    "another editor finds it too"
  )
  eq(
    { log[7], log[8], log[9] },
    { "close_size page", "close_size editor2", "close_size editor" },
    "a question runs on no target; at the end the targets close in reverse"
  )

  -- `as` of a chunk that returns nothing is red, and says so
  local nothing = assert(sheet.validate(base({
    steps = {
      { on = "editor", lua = "local x = 1", as = "link" },
      { on = "page", open = "${link}" },
    },
  })))
  local s2 = session_mod.open(nothing, {
    root = vim.fn.getcwd(),
    drivers = { editor = stand_in("editor"), page = stand_in("page") },
  })
  while s2:peek() do
    s2:step()
  end
  s2:close()
  has(s2:result().failures[1], "as link: the chunk returned nil", "as without a value is red")

  -- a target that does not start ends the run, named
  log = {}
  local s3 = session_mod.open(two, {
    root = vim.fn.getcwd(),
    drivers = {
      editor = stand_in("editor"),
      editor2 = stand_in("editor2", { answer = { failure = "80x24: the child did not start" } }),
      page = stand_in("page"),
    },
  })
  eq(s3:peek(), nil, "nothing to step when a target did not start")
  s3:close()
  has(
    s3:result().failures[1],
    "editor2: 80x24: the child did not start",
    "the failure names the target"
  )
  eq(log[#log], "close editor", "and every target is closed, the last one first")
  ok(vim.tbl_contains(log, "close_size editor"), "the one that started too")

  -- a skip of a target is the run's skip
  local s4 = session_mod.open(two, {
    root = vim.fn.getcwd(),
    drivers = {
      editor = stand_in("editor"),
      editor2 = stand_in("editor2"),
      page = stand_in("page", { answer = { skip = "no chromium" } }),
    },
  })
  eq(s4:peek(), nil, "nothing to step when a target is skipped")
  s4:close()
  eq(s4:result().status, "skip", "a skipped target skips the run")

  -- the failure line of a step with ${name} names the value the target saw
  local s5 = session_mod.open(two, {
    root = vim.fn.getcwd(),
    drivers = {
      editor = stand_in("editor"),
      editor2 = stand_in("editor2"),
      page = stand_in("page", { reason = "got false" }),
    },
  })
  while s5:peek() do
    s5:step()
  end
  s5:close()
  local line = s5:result().failures[1]
  has(line, "${link}", "the line shows the step as the sheet wrote it")
  has(line, "got false (with link=file:///doc.html)", "... and the value of ${link} it ran with")
  eq(
    require("testing.sheet.keep").used(
      { lua = "${b} ${a} ${a} ${none}", x = { "${c}" } },
      { a = "1", b = "2", c = "3" }
    ),
    { "a=1", "b=2", "c=3" },
    "each kept value once, by name; one never kept is not named"
  )

  -- 3. a real run: two editor children and a real page ---------------------------------------------------------------
  local here = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local pw_dir = require("testing.sheet.browser").playwright_dir(
    vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))
  )
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-multi"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write("vim.o.swapfile = false\n")
  f:close()
  local page_file = root .. "/doc.html"

  -- `vim.uri_from_fname` is deprecated in 0.13 and `vim.uri.from_fname` is not there before it. The
  -- chunks run in a child editor, where no guard sees the notice, so the name is looked at here too
  local URI_FROM_FNAME = "(vim.uri and vim.uri.from_fname or vim.uri_from_fname)"
  do
    local notices = {}
    local deprecate = vim.deprecate
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.deprecate = function(name)
      notices[#notices + 1] = name
    end
    local done, uri = pcall(assert(loadstring(("return %s(%q)"):format(URI_FROM_FNAME, page_file))))
    vim.deprecate = deprecate
    ok(
      done and tostring(uri):find("^file://") ~= nil,
      "the child chunks name the page: " .. tostring(uri)
    )
    ok(#notices == 0, "... with no deprecation notice: " .. table.concat(notices, ", "))
  end
  local function real_run(want)
    return sheet.run(
      assert(sheet.validate({
        id = "real.two",
        title = "An editor writes a page, the page shows it, a second editor knows it",
        engine = "multi",
        targets = {
          editor = { engine = "rpc", size = { rows = 20, cols = 70 } },
          editor2 = { engine = "rpc" },
          page = { engine = "browser", size = { rows = 400, cols = 600 } },
        },
        steps = {
          {
            on = "editor",
            lua = "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello from the editor' })",
          },
          {
            on = "editor",
            lua = ([[local file = %q
            vim.fn.writefile({ '<!doctype html><p id="t">' .. vim.fn.getline(1) .. '</p>' }, file)
            return %s(file)]]):format(page_file, URI_FROM_FNAME),
            as = "link",
            note = "the editor writes the page and names it",
          },
          { on = "page", open = "${link}" },
          {
            on = "page",
            expect = ("document.getElementById('t').textContent === %q"):format(want),
            note = "the page shows what the editor wrote",
          },
          {
            on = "editor2",
            expect = ("'${link}' == %s(%q)"):format(URI_FROM_FNAME, page_file),
            note = "a second editor child knows the page by its name",
          },
          { on = "editor", expect = "vim.fn.getline(1) == 'hello from the editor'" },
        },
      })),
      { root = root, playwright_dir = pw_dir }
    )
  end
  local real = real_run("hello from the editor")
  if real.status == "skip" then
    print("n/a  " .. tostring(real.skipped) .. ": the real run of two targets is skipped")
    return
  end
  ok(real.ok, "editor, page and a second editor in one run: " .. table.concat(real.failures, "; "))
  -- the probe: the same run against a page that must not show this text is red, at the page's step
  local bent = real_run("something else")
  ok(not bent.ok, "a page that shows another text is red")
  has(bent.failures[1], "step 4", "at the page's step")
end
