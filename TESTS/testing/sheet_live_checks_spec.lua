-- TESTS/testing/sheet_live_checks_spec.lua -- `testing sheets report --tasks <vault> --live-checks`: the live-check tasks
-- with neither a sheet nor a line that says why. The vault is made up: the engine is a stand-in, the ids are not real.

---@diagnostic disable: need-check-nil, duplicate-set-field

return function(H)
  local ok, eq = H.ok, H.eq
  local live = require("testing.sheet.live_checks")
  local tasks = require("testing.sheet.tasks")

  -- ── one line ──
  local function kind(line)
    local f = live.line(line)
    return f and f.kind
  end
  for _, class in ipairs(live.CLASSES) do
    eq(
      live.line(("Testblatt: nein (%s): a sentence"):format(class)),
      { kind = "no", class = class },
      class
    )
  end
  eq(live.CLASSES[7], "keine-pruefung", "the classes of the rule")
  for line, expected in pairs({
    ["- Testblatt: nein (urteil): x"] = "no",
    ["- 2026-01-02 Testblatt: nein (urteil): x"] = "no",
    ["2026-01-02: **Testblatt:** nein (macos): x"] = "no",
    ["  * Testblatt: offen: needs a phone"] = "open",
    ["Testblatt: nein (weather): x"] = "class",
    ["Testblatt: nein (Urteil): x"] = "class",
    ["Testblatt: nein: x"] = "broken",
    ["Testblatt: nein (urteil):"] = "broken",
    ["Testblatt: nein ( ): x"] = "broken",
    ["Testblatt: offen"] = "broken",
    ["Testblatt: offen:  "] = "broken",
    ["- 2026-01-02 Testblatt-Prüfung: bleibt Handlauf"] = "earlier",
    ["- 2026-01-02, Blatt-Bewertung (`X/y`): nicht als Blatt möglich."] = "earlier",
  }) do
    eq(kind(line), expected, line)
  end
  for _, line in ipairs({
    "",
    "Testblatt: the part a machine can check is covered",
    'title: "Testblatt: nein (urteil): x"',
    "see `Testblatt: nein (urteil): x`",
    "- 2026-01-02, package 9: die Blatt-Bewertung was wrong",
    "Testblatt-Prüfungen: x",
    "Blatt-Bewertungen",
  }) do
    eq(kind(line), nil, "no line of the rule: " .. line)
  end

  -- ── a text ──
  local function read(...)
    local found, block = live.read(table.concat({ ... }, "\n"))
    return { found and found.kind or "-", block }
  end
  local NO, OPEN = "Testblatt: nein (konto): x", "Testblatt: offen: x"
  eq(read(NO, "text", OPEN), { "open", false }, "the last line counts")
  eq(
    read(NO, "- Testblatt-Prüfung: y"),
    { "no", false },
    "a line of the rule beats one of an earlier round"
  )
  eq(read("```", NO, "```"), { "-", false }, "none in a fenced block")
  eq(read(NO .. "\r", "x\r"), { "no", false }, "CRLF")
  local states = tasks.STATES .. " a.b=green -->"
  eq(
    read(tasks.BEGIN, "- " .. NO, states, tasks.END),
    { "-", true },
    "the generated block is no text of a person"
  )
  eq(
    read(tasks.BEGIN, tasks.STATES .. "  -->", tasks.END),
    { "-", false },
    "a block without a sheet"
  )
  eq(read(states), { "-", false }, "the states line alone is no block")

  -- ── the whole, through `sheets report` ──
  local function task(id, body, tags, status)
    return { id = id, body = body, tags = tags or { "needs-user" }, status = status or "open" }
  end
  local vault = {
    task("made-up/neither", "prose"),
    task("made-up/neither-live", "", { "ci", "needs-live-test" }, "blocked"),
    task("made-up/with-block", table.concat({ tasks.BEGIN, states, tasks.END }, "\n")),
    task("made-up/named", "prose"),
    task("made-up/reason", NO),
    task("made-up/to-build", OPEN),
    task("made-up/earlier", "- 2026-01-02 Testblatt-Prüfung: bleibt Handlauf: Urteil"),
    task("made-up/strange", "Testblatt: nein (we\27[31mather): x"),
    task("made-up/half", "Testblatt: nein: x"),
    task("made-up/cut", "a long text", { "needs-user" }, "doing"),
    task("made-up/parked", "prose", nil, "parked"),
    task("made-up/done", "prose", nil, "done"),
    task("made-up/other", "prose", { "ci" }),
    { id = "made-up/no-tags", body = "prose", status = "open" },
  }
  local asked, refuse = {}, nil
  local function call(method, params)
    asked[#asked + 1] = method
    if method == refuse then
      return nil, method .. " refused"
    elseif method == "snapshot" then
      return { tasks = vault, incomplete = { "made-up/ROADMAP/tasks/broken.md: no front matter" } }
    elseif method == "bodies" then
      -- one item a page, as the engine does with long texts
      for _, t in ipairs(vault) do
        if vim.tbl_contains(params.ids, t.id) then
          return {
            items = {
              { id = t.id, etag = "e", body = t.body, body_truncated = t.id == "made-up/cut" },
            },
            next_offset = #params.ids > 1 and 1 or nil,
          }
        end
      end
      return { items = {} }
    end
    error("the report writes nothing here: " .. method)
  end

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-live-checks"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  -- the sheet of `named` does not even load: it names its task all the same
  vim.fn.writefile(
    { "return {", '  id = "a.b",', '  task = "made-up/named",', "  oops" },
    root .. "/TESTS/sheets/a.sheet.lua"
  )
  local function report(...)
    local out, err = {}, {}
    local code = require("testing.sheet.report").main(
      vim.list_extend({ "report", root }, { ... }),
      {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      },
      { call = call }
    )
    return code, table.concat(out, "\n"), table.concat(err, "\n")
  end
  local fine, problem = pcall(function()
    local code, out = report("--tasks", "V", "--dry-run", "--live-checks")
    eq(code, 0, "what it finds changes no exit code: " .. out)
    local said = {}
    for line in out:gmatch("[^\n]+") do
      said[#said + 1] = line:match("^testing sheets: live checks:? ?(.*)$")
    end
    eq(said, {
      "10 open, 2 with a sheet, 1 with a reason, 1 judged in an earlier round, 1 to be built, 2 with neither",
      "1 file(s) of the vault could not be read and are not counted",
      "made-up/neither has no sheet and no line that says why",
      "made-up/neither-live has no sheet and no line that says why",
      "made-up/strange names the unknown class we [31mather (known: "
        .. table.concat(live.CLASSES, ", ")
        .. ")",
      "made-up/half has a line that lacks its class or its sentence",
      "made-up/cut could not be read whole",
      "made-up/to-build waits for a sheet to be built",
    }, "the report")

    asked = {}
    out = select(2, report("--tasks", "V", "--dry-run"))
    ok(not out:find("live checks", 1, true), "only when it is asked for")
    ok(not vim.tbl_contains(asked, "snapshot"), "... and the vault is not read for it")

    refuse = "snapshot"
    local err
    code, out, err = report("--tasks", "V", "--dry-run", "--live-checks")
    eq(code, 0, "an engine without an answer fails nothing here")
    ok(
      err:find("live checks not checked: snapshot refused", 1, true),
      "... and it is said: " .. err
    )
    ok(not out:find("with neither", 1, true), "... not as an empty finding")
    refuse = nil

    eq(report("--live-checks"), 2, "--live-checks needs a vault")

    -- with the real caller: the live checks read the whole vault and wait longer than a call about one task
    local locate, caller = tasks.locate, tasks.caller
    local waited = {}
    tasks.locate = function()
      return "cli.lua"
    end
    tasks.caller = function(_, _, opts)
      local ms = opts and opts.timeout_ms or tasks.TIMEOUT_MS
      return function(method, params)
        waited[method] = ms
        return call(method, params)
      end
    end
    local ran, why = pcall(function()
      local nothing = { out = function() end, err = function() end }
      require("testing.sheet.report").main(
        { "report", root, "--tasks", "V", "--dry-run", "--live-checks" },
        nothing
      )
    end)
    tasks.locate, tasks.caller = locate, caller
    ok(ran, tostring(why))
    eq(waited.snapshot, live.TIMEOUT_MS, "the snapshot of the whole vault")
    ok(live.TIMEOUT_MS >= 300000, "... well above the 151 s it took on a loaded machine")
  end)
  vim.fn.delete(root, "rf")
  ok(fine, tostring(problem))
end
