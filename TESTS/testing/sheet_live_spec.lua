-- TESTS/testing/sheet_live_spec.lua -- live sheets (`live = { env, hosts, cost }`): real keys and network, only with
-- `testing sheets run --live`, never on CI, a skip without the variable; the child gets the named variables and a
-- network guard for the named hosts, and the values are masked in every failure, screen and snapshot.
-- No real service is reached here: the variable is a stand-in, and the one URL that is let through is 127.0.0.1.
-- @cache-allow spawn
-- (it starts child editors, and curl and git in them against 127.0.0.1)
---@diagnostic disable: missing-fields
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
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local live = require("testing.sheet.live")
  local SECRET = "sk-live-0123456789abcdefXYZ"
  local function base(extra)
    return vim.tbl_extend("force", {
      id = "l.sheet",
      title = "live",
      live = {
        env = { "TESTING_LIVE_PROBE" },
        hosts = { "127.0.0.1" },
        cost = "nothing, a stand-in",
      },
      steps = { { expect = "true" } },
    }, extra or {})
  end

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  do
    ok(sheet.validate(base()) ~= nil, "a live sheet loads")
    local function refused(t, needle, msg)
      local s, err = sheet.validate(t)
      ok(s == nil, msg .. ": refused")
      has(err, needle, msg)
    end
    refused(base({ live = { env = { "X" }, hosts = { "h" } } }), "live.cost", "no cost")
    -- programs: named ones go through the guard, their URLs only to the hosts; a shell or an interpreter would let
    -- anything through
    ok(
      sheet.validate(
        base({ live = { hosts = { "api.github.com" }, programs = { "gh", "git.exe" }, cost = "c" } })
      ) ~= nil,
      "programs gh and git"
    )
    refused(
      base({ live = { hosts = { "h" }, programs = {}, cost = "c" } }),
      "live.programs: a list of 1 to 10",
      "an empty list"
    )
    refused(
      base({ live = { hosts = { "h" }, programs = { "git log" }, cost = "c" } }),
      "live.programs: program names",
      "a command, not a name"
    )
    for _, shell in ipairs({ "bash", "PowerShell.exe", "nvim", "python3", "node" }) do
      refused(
        base({ live = { hosts = { "h" }, programs = { "git", shell }, cost = "c" } }),
        "runs whatever it is told",
        shell
      )
    end
    refused(base({ live = { env = { "X" }, hosts = {}, cost = "c" } }), "live.hosts", "no host")
    refused(base({ live = { env = { "X" }, cost = "c" } }), "live.hosts", "hosts left out")
    local eleven = {}
    for i = 1, 11 do
      eleven[i] = "V" .. i
    end
    refused(base({ live = { env = eleven, hosts = { "h" }, cost = "c" } }), "live.env", "too many")
    refused(
      base({ live = { env = false, hosts = { "h" }, cost = "c" } }),
      "live.env",
      "env = false"
    )
    refused(
      base({ live = { env = { "A B" }, hosts = { "h" }, cost = "c" } }),
      "live.env",
      "a bad name"
    )
    refused(
      base({ live = { env = { "X" }, hosts = { "a/b" }, cost = "c" } }),
      "live.hosts",
      "a bad host"
    )
    refused(
      base({ live = { env = { "NVIM_X" }, hosts = { "h" }, cost = "c" } }),
      "points at",
      "NVIM*"
    )
    refused(
      base({ live = { env = { "X" }, hosts = { "h" }, cost = "c", key = "v" } }),
      "unknown field key",
      "an unknown field"
    )
    refused(base({ steps = { { shot = "x" } } }), "takes no shot", "a shot")
    refused(
      base({ engine = "pty", steps = { { keys = "x" } } }),
      "live belongs to an rpc, browser, webview or multi sheet",
      "another engine"
    )
    ok(
      sheet.validate(base({ engine = "browser", steps = { { open = "x" } } })) ~= nil,
      "a browser sheet takes live"
    )
    ok(sheet.validate(base({
      engine = "multi",
      targets = {
        editor = { engine = "rpc", size = { rows = 20, cols = 80 } },
        page = { engine = "browser", size = { rows = 600, cols = 800 } },
      },
      steps = { { on = "editor", expect = "true" }, { on = "page", open = "x" } },
    })) ~= nil, "a multi sheet of rpc and browser targets takes live")
    refused(
      base({
        engine = "multi",
        targets = {
          editor = { engine = "rpc", size = { rows = 20, cols = 80 } },
          win = { engine = "desktop", app = "x", size = { rows = 600, cols = 800 } },
        },
        steps = { { on = "editor", expect = "true" }, { on = "win", wait = "x" } },
      }),
      "the target win is a desktop target",
      "a multi sheet with a desktop target"
    )
  end

  -- 1b. a live sheet that needs the network alone: no keys, `env = {}` or left out ---------------------------------------
  do
    local function env(t)
      return function(name)
        return t[name]
      end
    end
    for _, form in ipairs({
      { label = "env = {}", live = { env = {}, hosts = { "example.com" }, cost = "nothing" } },
      { label = "env left out", live = { hosts = { "example.com" }, cost = "nothing" } },
    }) do
      local s, err = sheet.validate(base({ live = form.live }))
      ok(s ~= nil, form.label .. ": a live sheet without keys loads: " .. tostring(err))
      if s then
        eq(live.gate(s, { live = true }, env({})), nil, form.label .. ": --live alone runs it")
        has(
          live.gate(s, {}, env({})),
          "only with `testing sheets run --live`",
          form.label .. ": still only with --live"
        )
        eq(live.values(s, env({ PATH = "x" })), {}, form.label .. ": no variable reaches the child")
        local notice = live.notice(s)
        has(notice, "no keys", form.label .. ": the notice says there are no keys")
        ok(
          not notice:find("real keys", 1, true),
          form.label .. ": ... not 'real keys ()': " .. notice
        )
        eq(live.masker(live.values(s, env({})))("text"), "text", form.label .. ": nothing to mask")
      end
    end
  end

  -- 2. masking ----------------------------------------------------------------------------------------------------------
  do
    local mask = live.masker({ TESTING_LIVE_PROBE = SECRET, SHORT = "abc" })
    local masked = mask("key=" .. SECRET .. " and abc")
    eq(#masked, #("key=" .. SECRET .. " and abc"), "the length stays (a screen keeps its columns)")
    ok(not masked:find(SECRET, 1, true), "the value is gone: " .. masked)
    has(masked, "<TESTING_LIVE_PROBE>", "its name stands there")
    has(masked, "and abc", "a short value is no key and stays")
    eq(
      mask("row ends with " .. SECRET:sub(1, 10)),
      "row ends with " .. ("*"):rep(10),
      "a piece at the end"
    )
    eq(mask(SECRET:sub(-9) .. " next row"), ("*"):rep(9) .. " next row", "a piece at the start")
    eq(mask(nil), nil, "nil stays nil")
    eq(live.mask_of("A", "xy"), "**", "a value shorter than its name")
    local shot =
      live.mask_screen({ lines = { "a " .. SECRET }, text = "a " .. SECRET, cells = { {} } }, mask)
    ok(
      not shot.lines[1]:find(SECRET, 1, true) and not shot.text:find(SECRET, 1, true),
      "a screen is masked"
    )
  end

  -- 3. the gate ---------------------------------------------------------------------------------------------------------
  do
    local s = assert(sheet.validate(base()))
    local function env(t)
      return function(name)
        return t[name]
      end
    end
    has(
      live.gate(s, {}, env({ TESTING_LIVE_PROBE = SECRET })),
      "only with `testing sheets run --live`",
      "no --live"
    )
    has(
      live.gate(s, { live = true }, env({ CI = "true", TESTING_LIVE_PROBE = SECRET })),
      "never runs on CI",
      "CI"
    )
    has(live.gate(s, { live = true }, env({})), "TESTING_LIVE_PROBE not set", "no variable")
    eq(
      live.gate(s, { live = true }, env({ TESTING_LIVE_PROBE = SECRET })),
      nil,
      "--live and the variable: it runs"
    )
    has(live.notice(s), "cost: nothing, a stand-in", "the notice names the cost")
    local withp = assert(sheet.validate(base({
      live = { hosts = { "api.github.com" }, programs = { "gh", "git" }, cost = "c" },
    })))
    has(
      live.notice(withp),
      "network (api.github.com), programs gh, git; cost: c",
      "the notice names the programs"
    )
    eq(
      live.guard_config(withp).guards.process_net.allow_url_exec,
      { "gh", "git" },
      "the guard lets the programs through"
    )
    eq(live.guard_config(s).guards.process_net.allow_url_exec, {}, "... none when it names none")
    local hosts = require("testing.guard.process_net").url_hosts({
      "curl",
      "-sS",
      "https://API.example.com:443/v1?x=1",
      "--url=http://other.org/",
    })
    eq(hosts, { "api.example.com", "other.org" }, "the hosts of the URLs of a command")
    eq(
      require("testing.guard.process_net").url_hosts({ "curl", "--version" }),
      nil,
      "a command without one"
    )
  end

  -- 4. a real child: skipped without --live, the variable inside, masked out, the guard -------------------------------
  do
    local root = vim.fs.normalize(vim.fn.tempname()) .. "-live"
    vim.fn.mkdir(root .. "/TESTS", "p")
    local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
    f:write("vim.o.swapfile = false\n")
    f:close()
    local getenv = function(name)
      return name == "TESTING_LIVE_PROBE" and SECRET or nil
    end
    local plain =
      sheet.run(assert(sheet.validate(base())), { root = root, ci = true, getenv = getenv })
    eq(plain.status, "skip", "without --live: a skip")
    has(plain.skipped, "runs only with", "... that says why")
    eq(plain.skip_ci, nil, "without --live off CI: no CI gate, --strict counts it")
    -- a feature sheet that is skipped on CI is red (the workflow provides what it needs), a live one is not
    local on_ci = sheet.run(assert(sheet.validate(base({ feature = "f.x" }))), {
      root = root,
      ci = true,
      live = true,
      getenv = function(name)
        return name == "CI" and "true" or getenv(name)
      end,
    })
    eq(on_ci.status, "skip", "a live feature sheet on CI is a skip, not red")
    has(on_ci.skipped, "never runs on CI", "... and says why")
    eq(on_ci.skip_ci, true, "a gate CI closes on purpose: --strict does not count it")

    local s = assert(sheet.validate(base({
      steps = {
        { expect = "#vim.env.TESTING_LIVE_PROBE == " .. #SECRET, note = "the variable is there" },
        { expect = "vim.env.ANTHROPIC_API_KEY == nil", note = "nothing else" },
        {
          lua = "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'key ' .. vim.env.TESTING_LIVE_PROBE })",
        },
        { screen = "masked" },
        {
          expect = "error('the value: ' .. vim.env.TESTING_LIVE_PROBE)",
          note = "a failure that shows it",
        },
      },
    })))
    local res = sheet.run(s, { root = root, update = true, live = true, getenv = getenv })
    eq(res.status, "fail", "the last step fails")
    local failures = table.concat(res.failures, "\n")
    ok(not failures:find(SECRET, 1, true), "no value in a failure: " .. failures)
    has(failures, "<TESTING_LIVE_PROBE>", "... its name instead")
    eq(#res.failures, 1, "only the failing step failed")
    has(failures, "the value: <TESTING_LIVE_PROBE>", "... the one that shows it")
    local snaps = vim.fs.find(function(name)
      return name:find("masked", 1, true) ~= nil
    end, { path = root, type = "file", limit = 10 })
    eq(#snaps, 1, "the snapshot was written")
    local text = table.concat(vim.fn.readfile(snaps[1] or ""), "\n")
    ok(not text:find(SECRET, 1, true), "no value in the snapshot")
    has(text, "key <TESTING_LIVE_PROBE>", "... the masked row")

    -- input() and confirm() answer "cancelled" in a live child too, as in every sheet: its guard watches the network
    -- alone, so it does not own the prompts
    local started = vim.uv.hrtime()
    local asked = sheet.run(
      assert(sheet.validate(base({
        steps = {
          { lua = "vim.g.a = vim.fn.input('name? ')" },
          { expect = "vim.g.a == ''" },
        },
      }))),
      { root = root, ci = true, live = true, getenv = getenv }
    )
    eq(asked.status, "pass", "input() is cancelled: " .. vim.inspect(asked.failures))
    ok((vim.uv.hrtime() - started) / 1e6 < 8000, "... at once, not at a timeout")

    -- the guard: a host the sheet does not name is blocked and fails the step; the named one goes through
    local curl = vim.fn.executable("curl") == 1
    local g = sheet.run(
      assert(sheet.validate(base({
        steps = {
          {
            lua = "vim.g.code = vim.system({ 'curl', '-sS', '--max-time', '3', 'http://127.0.0.1:9/' }):wait().code",
            note = "a named host",
          },
          { expect = "vim.g.code ~= nil" },
          {
            lua = "pcall(vim.system, { 'curl', '-sS', '--max-time', '3', 'https://example.org/' })",
            note = "another host",
          },
        },
      }))),
      { root = root, ci = true, live = true, getenv = getenv }
    )
    if curl then
      eq(g.status, "fail", "another host fails the sheet")
      local gf = table.concat(g.failures, "\n")
      has(gf, "step 3", "... at its step, the named host went through")
      has(gf, "reached what it does not name", "... and says why")
      has(gf, "example.org", "... naming it")
      -- a restart starts a new editor with a new guard: it watches all the same
      local r = sheet.run(
        assert(sheet.validate(base({
          steps = {
            { restart = true },
            {
              lua = "pcall(vim.system, { 'curl', '-sS', '--max-time', '3', 'https://example.org/' })",
            },
          },
        }))),
        { root = root, ci = true, live = true, getenv = getenv }
      )
      eq(r.status, "fail", "after a restart another host still fails the sheet")
      has(table.concat(r.failures, "\n"), "reached what it does not name", "... and says why")
    else
      print("n/a  no curl on this machine: the guard part is not checked")
    end

    -- programs: git goes through (no URL, or one of a named host), with a URL of another host it is blocked, and a
    -- program the sheet does not name is blocked
    if vim.fn.executable("git") == 1 then
      local function probe(cmd)
        return sheet.run(
          assert(sheet.validate(base({
            live = {
              env = { "TESTING_LIVE_PROBE" },
              hosts = { "127.0.0.1" },
              programs = { "git" },
              cost = "nothing, a stand-in",
            },
            steps = {
              { lua = ("vim.g.r = vim.system(%s):wait().code"):format(cmd) },
              { expect = "vim.g.r ~= nil" },
            },
          }))),
          { root = root, ci = true, live = true, getenv = getenv }
        )
      end
      local pass = probe("{ 'git', '--version' }")
      eq(pass.status, "pass", "a named program goes through: " .. table.concat(pass.failures, "; "))
      local named = probe("{ 'git', 'ls-remote', '--exit-code', 'http://127.0.0.1:9/x.git' }")
      eq(
        named.status,
        "pass",
        "... with a URL of a named host: " .. table.concat(named.failures, "; ")
      )
      local other = probe("{ 'git', 'ls-remote', 'https://example.org/x.git' }")
      eq(other.status, "fail", "... a URL of another host is blocked")
      has(table.concat(other.failures, "\n"), "example.org", "... naming it")
      local foreign = probe("{ vim.v.progpath, '--version' }")
      eq(foreign.status, "fail", "a program the sheet does not name is blocked")
      has(table.concat(foreign.failures, "\n"), "started a process: nvim", "... and says what")
    else
      print("n/a  no git on this machine: the programs part is not checked")
    end
    vim.fn.delete(root, "rf")
  end

  -- 5. the command: --live and the cost before the run ----------------------------------------------------------------
  do
    local root = vim.fs.normalize(vim.fn.tempname()) .. "-live-cli"
    vim.fn.mkdir(root .. "/TESTS/sheets", "p")
    local f = assert(io.open(root .. "/TESTS/sheets/l.sheet.lua", "wb"))
    f:write(
      'return { id = "l.cli", title = "L", live = { env = { "TESTING_LIVE_PROBE" }, hosts = { "127.0.0.1" }, '
        .. 'cost = "nothing" }, steps = { { expect = "true" } } }\n'
    )
    f:close()
    local outs, errs, opts_seen = {}, {}, {}
    local sv = {
      out = function(s)
        outs[#outs + 1] = s
      end,
      err = function(s)
        errs[#errs + 1] = s
      end,
    }
    local env = {}
    local deps = {
      getenv = function(name)
        return env[name]
      end,
      trust_check = function()
        return nil
      end,
      run = function(_, o)
        opts_seen[#opts_seen + 1] = o
        return { ok = true, status = "skip", skipped = "stand-in", failures = {}, snapshots = {} }
      end,
    }
    local run_cli = require("testing.sheet.run")
    eq(run_cli.main({ "--sheet", "l.cli", "--root", root }, sv, deps), 0, "without --live")
    eq(opts_seen[1].live, false, "... the sheet runs without live")
    eq(#errs, 0, "... and no notice")
    eq(
      run_cli.main({ "--sheet", "l.cli", "--root", root, "--live" }, sv, deps),
      0,
      "--live, no key"
    )
    eq(opts_seen[2].live, true, "... live is passed on")
    eq(#errs, 0, "... no notice: a skip costs nothing")
    has(table.concat(outs, "\n"), "l.cli: skip: stand-in", "a skip says why")
    env.TESTING_LIVE_PROBE = SECRET
    eq(run_cli.main({ "--sheet", "l.cli", "--root", root, "--live" }, sv, deps), 0, "with --live")
    has(
      table.concat(errs, "\n"),
      "live sheet l.cli: real keys (TESTING_LIVE_PROBE)",
      "... the notice before it"
    )
    has(table.concat(errs, "\n"), "cost: nothing", "... with the cost")
    vim.fn.delete(root, "rf")
  end

  -- 6. browser, webview and multi: the hosts of a page ------------------------------------------------------------------
  do
    ok(live.host_allowed({ "API.example.org" }, "api.example.org"), "a named host, any case")
    ok(
      live.host_allowed({}, "127.0.0.1") and live.host_allowed({}, "localhost"),
      "this machine always"
    )
    ok(not live.host_allowed({ "example.org" }, "api.example.org"), "not a host below a named one")
    eq(
      live.resolver_rules({ "api.deepl.com" }),
      '--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE api.deepl.com"',
      "the switch of a webview, quoted for WebView2"
    )
    local multi_sheet = assert(sheet.validate(base({
      engine = "multi",
      targets = {
        editor = { engine = "rpc", size = { rows = 20, cols = 80 } },
        page = { engine = "browser", size = { rows = 600, cols = 800 } },
      },
      steps = { { on = "editor", expect = "true" }, { on = "page", open = "x" } },
    })))
    local multi = require("testing.sheet.multi")
    eq(
      multi.target_sheet(multi_sheet, "page").live,
      multi_sheet.live,
      "every target of a multi sheet gets its live"
    )
    eq(multi.target_sheet(multi_sheet, "editor").live, multi_sheet.live, "... the rpc one too")
  end

  -- 7. a real page, where node, playwright-core and chromium exist ------------------------------------------------------
  do
    local here = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
    local pw_dir = require("testing.sheet.browser").playwright_dir(
      vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))
    )
    local root = vim.fs.normalize(vim.fn.tempname()) .. "-live-browser"
    vim.fn.mkdir(root, "p")
    local f = assert(io.open(root .. "/page.html", "wb"))
    f:write("<!doctype html><title>live</title><p id='p'>page</p>")
    f:close()
    local function page_sheet(id, steps)
      return assert(sheet.validate(base({ id = id, engine = "browser", steps = steps })))
    end
    local function getenv(name)
      return name == "TESTING_LIVE_PROBE" and SECRET or nil
    end
    -- the closed port 9 of this machine: a request that is let through and fails there, not at the guard
    local let_through = "fetch('http://127.0.0.1:9/x').then(() => true, () => true)"
    local unnamed = "fetch('http://not-named.invalid/x').then(() => true, () => true)"

    local gated = sheet.run(
      page_sheet("l.page.gate", { { open = "page.html" } }),
      { root = root, playwright_dir = pw_dir, getenv = getenv }
    )
    eq(gated.status, "skip", "a live page without --live is a skip")
    has(tostring(gated.skipped), "runs only with `testing sheets run --live`", "... that says why")

    local green = sheet.run(
      page_sheet("l.page.green", {
        { open = "page.html" },
        { expect = let_through, note = "this machine is let through" },
        { expect = "document.getElementById('p').textContent === 'page'" },
      }),
      { root = root, playwright_dir = pw_dir, live = true, getenv = getenv }
    )
    if green.status == "skip" then
      print("n/a  " .. tostring(green.skipped) .. ": the live page is skipped")
    else
      ok(
        green.ok,
        "a live page that reaches this machine only: " .. table.concat(green.failures or {}, "; ")
      )

      local blocked = sheet.run(
        page_sheet("l.page.blocked", {
          { open = "page.html" },
          { expect = unnamed, note = "a host the sheet does not name" },
          { expect = "true", note = "not reached" },
        }),
        { root = root, playwright_dir = pw_dir, live = true, getenv = getenv }
      )
      local why = table.concat(blocked.failures or {}, "; ")
      ok(not blocked.ok, "a request to a host the sheet does not name fails the step")
      has(
        why,
        "the page reached not-named.invalid, which the live sheet does not name",
        "... naming the host"
      )
      has(why, "step 2", "... at the step that made it")

      local masked = sheet.run(
        page_sheet("l.page.masked", {
          { open = "page.html" },
          {
            expect = "document.title === '" .. SECRET .. "'",
            note = "wrong on purpose, with the value in it",
          },
        }),
        { root = root, playwright_dir = pw_dir, live = true, getenv = getenv }
      )
      local said = table.concat(masked.failures or {}, "; ")
      ok(not masked.ok, "a wrong expectation is red")
      ok(not said:find(SECRET, 1, true), "the value is in no failure line (got " .. said .. ")")
      has(said, "<TESTING_LIVE_PROBE>", "... it is masked")
    end
    vim.fn.delete(root, "rf")
  end
end
