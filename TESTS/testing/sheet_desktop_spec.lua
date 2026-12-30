-- TESTS/testing/sheet_desktop_spec.lua -- the "desktop" engine of test sheets: the shape of its steps, the skip without
-- a driver, what the driver is told (with a driver in memory that speaks the protocol), a second instance that hands
-- over. The real window is pult's sheet with appkit's sheet-driver, by hand: not on every machine.
-- @cache-allow time processes
-- @cache-env TESTING_DESKTOP_DRIVER
---@diagnostic disable: missing-fields, need-check-nil, param-type-mismatch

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
  local session_mod = require("testing.sheet.session")
  local schema = require("testing.export.schema")
  local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local repo = vim.fs.normalize(here .. "/../..")
  local driver_schema =
    schema.load(repo .. "/schemas/testing-sheet-driver/1/testing-sheet-driver.schema.json")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-desktop"
  vim.fn.mkdir(root .. "/TESTS/sheets", "p")
  local function write(rel, text)
    local p = root .. "/" .. rel
    local f = assert(io.open(p, "wb"))
    f:write(text)
    f:close()
    return p
  end
  local nvim = vim.v.progpath:gsub("\\", "/")
  write(
    "fake_app.lua",
    [[
if _G.arg[1] == "late" then vim.wait(3000, function() return false end) end
os.remove("quit.txt")
-- it is up: the fake driver waits for this, as the real one waits for the window
assert(io.open("up-" .. vim.uv.os_getpid(), "wb")):close()
if _G.arg[1] == "handover" then os.exit(0) end
if _G.arg[1] == "crash" then os.exit(1) end
-- a key of the fake driver ends it: the file holds the exit code
local code
vim.wait(120000, function()
  local f = io.open("quit.txt", "rb")
  code = f and tonumber(f:read("*a"))
  if f then f:close() end
  return code ~= nil
end, 20)
if code == 3 then io.stderr:write("the state could not be saved") end
if code then os.exit(code) end
]]
  )
  local function app_entry(mode, extra)
    return vim.tbl_extend("force", {
      run = { nvim, "--headless", "-u", "NONE", "-l", "fake_app.lua", mode },
      window = "demo",
    }, extra or {})
  end
  write(".testing.lua", "return { sheets = { apps = " .. vim.inspect({
    window = app_entry("stay", { window_ms = 45000 }),
    late = app_entry("late", { window_ms = 45000 }),
    tray = app_entry("stay", { window = false }),
    second = app_entry("handover", { ended_early = "it runs already" }),
    second_silent = app_entry("handover"),
    crashes = app_entry("crash", { ended_early = "it runs already" }),
    launcher = app_entry("handover", { window = false }),
    launcher_link = app_entry("handover", { window = false, start = "link" }),
    launcher_second = app_entry("handover", { window = false, ended_early = "it runs already" }),
    launcher_crash = app_entry("crash", { window = false }),
  }) .. " } }\n")
  local fake = write(
    "fake_driver.lua",
    [[
local log = _G.arg[1]
local level = tonumber(_G.arg[2]) or 2
local function quit(code)
  local f = assert(io.open(vim.fs.dirname(log) .. "/quit.txt", "wb")); f:write(code); f:close()
end
local function say(t)
  t.schema = "testing-sheet-driver/1"
  io.stdout:write(vim.json.encode(t), "\n")
  io.stdout:flush()
end
while true do
  local line = io.stdin:read("*l")
  if not line then break end
  local f = assert(io.open(log, "ab")); f:write(line, "\n"); f:close()
  local cmd = vim.json.decode(line)
  if cmd.cmd == "open" then
    -- a key before the app is up is lost: its start removes the file (seen under load)
    local up = cmd.options.pid and vim.fs.dirname(log) .. "/up-" .. cmd.options.pid
    if up and not vim.wait(40000, function() return vim.uv.fs_stat(up) ~= nil end, 20) then
      say({ ok = false, reason = "the fake app did not come up" })
    else say({ ok = true }) end
  elseif cmd.cmd == "close" then say({ ok = true }); break
  elseif cmd.cmd == "version" then say({ ok = true, level = level })
  elseif cmd.cmd == "windows" and level == 0 then say({ ok = false, error = 'unknown command "windows"' })
  elseif cmd.cmd == "windows" then
    say({ ok = true, windows = {
      { id = "42", pid = 7, title = "demo", program = "demo.exe", minimized = false },
      { id = "43", pid = 8, title = "Mail: inbox", program = "mail.exe", minimized = false },
      { id = "44", pid = 8, title = "Mail: draft", program = "mail.exe", minimized = false },
      { id = "45", pid = 9, title = "Player", program = "player.exe", minimized = true },
    } })
  elseif cmd.cmd == "attach" then say({ ok = true, size = { cols = 640, rows = 480 } })
  elseif cmd.cmd == "scan" then
    say({ ok = true, title = "demo", problems = {}, elements = {
      { id = 1, depth = 0, role = "window", name = "demo", unique = false, matches = 0 },
      { id = 2, parent = 1, depth = 1, role = "checkbox", name = "Mute", testid = "mute", target = "Mute",
        unique = true, matches = 1 },
    } })
  elseif cmd.step.toggle == "nope" then say({ ok = false, reason = "no element is called nope" })
  elseif cmd.step.press == "Escape" then quit("0"); say({ ok = true })
  elseif cmd.step.press == "F12" then quit("3"); say({ ok = true })
  elseif cmd.step.item == "Quit" then quit("0"); say({ ok = true })
  elseif cmd.step.shot then say({ ok = true, shot = "out/x.png" })
  else say({ ok = true }) end
end
]]
  )

  local function loaded(t)
    return assert(sheet.validate(t))
  end
  local function desktop(app, steps)
    return loaded({ id = "d.x", title = "T", engine = "desktop", app = app, steps = steps })
  end
  local log = root .. "/driver.log"
  ---@param level? integer The level the driver names (default 2).
  local function opts(level)
    return {
      root = root,
      driver_argv = { nvim, "--headless", "-u", "NONE", "-l", fake, log, tostring(level or 2) },
      driver_margin_ms = 20000,
      driver_stop_ms = 2000,
    }
  end

  ---A process that was killed is gone a moment later, not in the same instant.
  local function gone(pid)
    vim.wait(10000, function()
      return vim.uv.kill(pid, 0) ~= 0
    end, 50)
    return vim.uv.kill(pid, 0) ~= 0
  end

  -- 1. the shape -------------------------------------------------------------------------------------------------------
  do
    local s = desktop("window", {
      { wait = { name = "mute", state = "on", value = 1 }, timeout = 100 },
      { wait = "mute" },
      { expect = { name = "gain" } },
      { wait = { name = "report.txt", window = "Downloads" }, timeout = 100 },
      { wait = { contains = "EOF while parsing" }, timeout = 100 },
      { expect = { contains = "hub.log", window = "Error" } },
      { toggle = "mute" },
      { click = "Matrix" },
      { set = "gain", value = -12 },
      { fill = "Note:", value = "Grün & more" },
      { expect = { name = "Note:", text = "Grün & more" } },
      { shot = "desk" },
      { close = "clip.mkv - Media Player", timeout = 3000 },
      { press = "Shift+ArrowLeft" },
      { expect = { name = "More", state = "collapsed", focus = true } },
      { wait = { name = "Fold", state = "expanded", focus = false } },
      { tray = "hub-desktop" },
      { tray = "hub-desktop", count = 0, timeout = 3000 },
      { tray = "hub-desktop", activate = true },
      { tray = "hub-desktop", item = "Quit" },
      { notice = "hub-desktop" },
      { notice = "hub-desktop", title = "Run failed", text = "3 of", timeout = 8000 },
      { exit = 0 },
      { exit = 4294967295, timeout = 3000 },
      { pause = 2500 },
    })
    eq(s.sizes, { { rows = 700, cols = 1000 } }, "its default size is a window in pixels")
    for _, c in ipairs({
      { { keys = "x" }, "keys is not a step of a desktop sheet" },
      { { open = "x" }, "open is not a step of a desktop sheet" },
      { { wait = {} }, "name must be" },
      { { wait = { name = "" } }, "name must be" },
      {
        { wait = { name = "a", state = "red" } },
        'must be "on" or "off", "expanded" or "collapsed"',
      },
      { { wait = { name = "a", focus = "yes" } }, "focus must be true or false" },
      { { wait = { name = "a", value = "x" } }, "value must be a number" },
      { { wait = { name = "a", role = "x" } }, "unknown field role" },
      { { wait = { name = "a", window = "" } }, "window must be a part of a title" },
      { { expect = { name = "a", window = 1 } }, "window must be a part of a title" },
      { { wait = { name = "a", contains = "b" } }, "by name or by contains, not both" },
      { { wait = { contains = "" } }, "contains must be a part of a text" },
      { { expect = { contains = 1 } }, "contains must be a part of a text" },
      { { toggle = "" }, "must not be empty" },
      { { set = "", value = 1 }, "must not be empty" },
      { { set = "gain" }, "takes a value" },
      { { fill = "Note:" }, "takes a value" },
      { { fill = "Note:", value = 1 }, "must be the text to enter" },
      { { expect = { name = "Note:", text = 1 } }, "whole text of a field" },
      { { toggle = "a", value = 1 }, "takes a value" },
      { { close = "" }, "must not be empty" },
      { { close = { window = "a" } }, "close must be a string" },
      { { press = "" }, "must not be empty" },
      { { press = { "a" } }, "press must be a string" },
      { { press = "a", timeout = 10 }, "timeout belongs to" },
      { { exit = "0" }, "exit must be a number" },
      { { exit = -1 }, "a whole number from 0 to 4294967295" },
      { { exit = 1.5 }, "a whole number from 0 to 4294967295" },
      { { exit = 4294967296 }, "a whole number from 0 to 4294967295" },
      { { exit = 0, press = "a" }, "two actions" },
      { { pause = "1" }, "pause must be a number" },
      { { pause = 0 }, "a whole number from 1 to 60000" },
      { { pause = 1.5 }, "a whole number from 1 to 60000" },
      { { pause = 60001 }, "a whole number from 1 to 60000" },
      { { pause = 10, timeout = 10 }, "timeout belongs to" },
      {
        { click = "a", timeout = 10 },
        "timeout belongs to a wait, prompt, close, exit, lua, keys, steady, measure, expect, keep, call, control, clipboard, window, tray or notice step",
      },
      { { tray = "" }, "must not be empty" },
      { { tray = "a", item = "" }, "item must not be empty" },
      { { tray = "a", activate = false }, "activate must be true" },
      { { tray = "a", activate = true, item = "Quit" }, "one of count, activate and item" },
      { { tray = "a", count = 1, item = "Quit" }, "one of count, activate and item" },
      { { tray = "a", count = -1 }, "a whole number from 0 to 20" },
      { { tray = "a", count = 1.5 }, "a whole number from 0 to 20" },
      { { tray = "a", notice = "b" }, "two actions" },
      { { click = "a", item = "Quit" }, "belong to a tray step" },
      { { notice = "" }, "must not be empty" },
      { { notice = "a", text = "" }, "text must not be empty" },
      { { notice = "a", count = 1 }, "belong to a tray step" },
      { { click = "a", title = "b" }, "belong to a notice step" },
    }) do
      local none, why = sheet.validate({
        id = "x",
        title = "T",
        engine = "desktop",
        app = "a",
        steps = { c[1] },
      })
      ok(none == nil, "refused: " .. vim.inspect(c[1]))
      has(why, c[2], "... says so")
    end
    local _, no_app =
      sheet.validate({ id = "x", title = "T", engine = "desktop", steps = { { wait = "a" } } })
    has(no_app, "names its app", "a desktop sheet needs an app")
    local _, e_rpc =
      sheet.validate({ id = "x", title = "T", steps = { { wait = { name = "a" } } } })
    has(e_rpc, "wait must be a string", "a table is for a desktop wait only")
    local _, e_browser = sheet.validate({
      id = "x",
      title = "T",
      engine = "browser",
      steps = { { toggle = "a" } },
    })
    has(e_browser, "toggle is not a step of a browser sheet", "toggle is not for a browser")
    local _, e_webview = sheet.validate({
      id = "x",
      title = "T",
      engine = "webview",
      app = "a",
      steps = { { exit = 0 } },
    })
    has(e_webview, "exit is not a step of a webview sheet", "its driver starts the app there")
    eq(sheet._describe({ press = "Shift+j" }), "press Shift+j", "a press names its key")
    eq(sheet._describe({ exit = 0 }), "exit 0", "an exit names its code")
    eq(
      sheet._describe({ wait = { name = "mute", state = "on" }, note = nil }),
      "wait mute state=on",
      "a failure line names what was asked"
    )
    eq(
      sheet._describe({ expect = { name = "report.txt", window = "Downloads" } }),
      'expect report.txt in "Downloads"',
      "... and the window of another program it looked in"
    )
    eq(
      sheet._describe({ wait = { contains = "EOF while parsing", window = "Error" } }),
      'wait contains "EOF while parsing" in "Error"',
      "... and the part of a text it looked for"
    )
    eq(
      sheet._describe({ close = "clip.mkv" }),
      "close clip.mkv",
      "a close names the part of the title"
    )
    -- an rpc sheet closes a window that came up in the run (testing.sheet.windows); a pty sheet has none
    local rpc_close, e_rpc_close =
      sheet.validate({ id = "x", title = "T", steps = { { close = "Player" } } })
    ok(rpc_close ~= nil, "close in an rpc sheet (" .. tostring(e_rpc_close) .. ")")
    local _, e_pty_close =
      sheet.validate({ id = "x", title = "T", engine = "pty", steps = { { close = "Player" } } })
    has(e_pty_close, "close is not a step of a pty sheet", "close is not for a pty sheet")
  end

  -- 2. the driver --------------------------------------------------------------------------------------------------------
  do
    vim.fn.delete(log)
    local s = desktop("window", {
      { wait = { name = "mute", state = "off" } },
      { toggle = "mute" },
      { set = "gain", value = -12 },
      { shot = "desk" },
      { close = "clip.mkv", timeout = 3000 },
      { toggle = "nope", note = "fails" },
      { click = "never" },
    })
    local res = sheet.run(s, opts())
    eq(res.status, "fail", "sheet.run of a desktop sheet goes through the driver")
    eq(
      res.failures,
      { "1000x700 step 6, fails (toggle nope): no element is called nope" },
      "the line"
    )
    eq(res.snapshots, { "screenshot out/x.png" }, "the picture")
    local cmds = {}
    for _, line in ipairs(vim.fn.readfile(log)) do
      local doc = vim.json.decode(line)
      local valid, problems = schema.validate(driver_schema, doc)
      eq(problems, {}, "a command fits the schema: " .. line)
      ok(valid, "... valid")
      cmds[#cmds + 1] = doc
    end
    eq(cmds[1].cmd, "open", "first it opens")
    eq(cmds[1].options.window, "demo", "... with the part of the title")
    eq(cmds[1].options.window_ms, 45000, "... and how long to wait for it (window_ms)")
    ok(type(cmds[1].options.pid) == "number" and cmds[1].options.pid > 0, "... and the process")
    eq(cmds[1].size, { rows = 700, cols = 1000 }, "... and the size")
    eq(cmds[2].step.wait, { name = "mute", state = "off" }, "a step goes as it stands")
    eq(cmds[4].step, { set = "gain", value = -12 }, "... a set with its value")
    eq(cmds[6].step, { close = "clip.mkv", timeout = 3000 }, "... a close with its timeout")
    eq(cmds[#cmds].cmd, "close", "at the end it closes")
    ok(gone(cmds[1].options.pid), "the app is gone with the sheet")

    -- the session shows a table as one text, the same way
    local session =
      session_mod.open(desktop("window", { { wait = { name = "mute", state = "on" } } }), opts())
    local next_step = session:peek()
    eq(next_step.value, "mute state=on", "a step-before reads as text")
    eq(
      sheet.value_text({ name = "Note:", text = "a b" }),
      'Note: text="a b"',
      "the text a field must hold, as text"
    )
    session:step()
    session:close()
    eq(session:result().status, "pass", "and a green run is green")
  end

  -- 2b. a case of the editor (testing-case/1) runs through the same driver, its module resolved ------------------------
  do
    vim.fn.delete(log)
    vim.fn.mkdir(root .. "/TESTS/cases", "p")
    write(
      "TESTS/cases/desk.module.json",
      '{"schema":"testing-case/1","kind":"module","id":"desk","engine":"desktop",'
        .. '"targets":{"mute":"mute","gone":"nope"}}'
    )
    local path = write(
      "TESTS/cases/desk.case.json",
      '{"schema":"testing-case/1","kind":"case","id":"desk","title":"T","engine":"desktop","app":"window",'
        .. '"steps":[{"toggle":{"module":"desk","target":"mute"}},'
        .. '{"toggle":{"module":"desk","target":"gone"},"note":"fails"}]}'
    )
    local s = assert(sheet.load(path))
    local res = sheet.run(s, opts())
    eq(res.status, "fail", "a desktop case goes through the driver")
    eq(
      res.failures,
      { "1000x700 step 2, fails (toggle nope): no element is called nope" },
      "the line names the step of the file, the target resolved"
    )
    local steps = {}
    for _, line in ipairs(vim.fn.readfile(log)) do
      local doc = vim.json.decode(line)
      if doc.step then
        steps[#steps + 1] = doc.step
      end
    end
    eq(steps[1], { toggle = "mute" }, "the driver gets the target of the module")
  end

  -- 2c. a key, and the end of the program ------------------------------------------------------------------------------
  do
    ---The commands the driver got: `{ cmd, step }`, without the question for its level.
    local function commands()
      local out, asked = {}, 0
      for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
        local doc = vim.json.decode(line)
        eq(
          select(2, schema.validate(driver_schema, doc)),
          {},
          "a command fits the schema: " .. line
        )
        asked = asked + (doc.cmd == "version" and 1 or 0)
        out[#out + 1] = doc
      end
      return out, asked
    end

    vim.fn.delete(log)
    local two = desktop("window", { { press = "Shift+j" }, { press = "Escape" }, { exit = 0 } })
    two.sizes = { { rows = 700, cols = 1000 }, { rows = 500, cols = 600 } }
    local res = sheet.run(two, opts())
    eq({ res.status, res.failures }, { "pass", {} }, "a key ends the app, the step sees its code")
    local pids, steps = {}, {}
    local cmds, asked = commands()
    for _, doc in ipairs(cmds) do
      if doc.cmd == "open" then
        pids[#pids + 1] = doc.options.pid
      elseif doc.cmd == "step" then
        steps[#steps + 1] = doc.step
      end
    end
    eq(asked, 1, "the driver is asked for its level once")
    eq(
      steps,
      { { press = "Shift+j" }, { press = "Escape" }, { press = "Shift+j" }, { press = "Escape" } },
      "the driver gets the keys as they stand, and no exit"
    )
    ok(#pids == 2 and pids[1] ~= pids[2], "after an exit the next size has an app of its own")
    ok(gone(pids[2]), "... which is gone too")

    -- a pause is waited here, not by the driver
    vim.fn.delete(log)
    local began = vim.uv.hrtime()
    local paused = sheet.run(desktop("window", { { pause = 700 } }), opts())
    local took = (vim.uv.hrtime() - began) / 1e6
    eq({ paused.status, paused.failures }, { "pass", {} }, "a pause passes")
    ok(took >= 700, ("... and waits its time (%d ms)"):format(took))
    for _, doc in ipairs((commands())) do
      ok(doc.cmd ~= "step", "... without the driver")
    end
    eq(sheet._describe({ pause = 700 }), "pause 700", "the line names the intent")

    local other = sheet.run(desktop("window", { { press = "F12" }, { exit = 0 } }), opts())
    eq(other.failures, {
      "1000x700 step 2, exit 0: the app window ended with exit code 3, not 0: the state could not be saved",
    }, "another code is red, with what the app said")
    eq(
      sheet.run(desktop("window", { { press = "F12" }, { exit = 3 } }), opts()).status,
      "pass",
      "a code other than 0 can be what is wanted"
    )
    local late = sheet.run(desktop("late", { { press = "F12" }, { exit = 3 } }), opts())
    eq({ late.status, late.failures }, { "pass", {} }, "an app that is slow to start gets the key")
    local runs = sheet.run(desktop("window", { { exit = 0, timeout = 100 } }), opts())
    eq(
      runs.failures,
      { "1000x700 step 1, exit 0: the app window still runs after 100 ms" },
      "an app that runs on is red"
    )

    -- a driver from before `press`: a skip with the reason, before anything starts
    vim.fn.delete(log)
    local old = sheet.run(desktop("window", { { click = "a" }, { press = "j" } }), opts(1))
    eq({ old.ok, old.status, old.failures }, { true, "skip", {} }, "a driver without press: a skip")
    has(old.skipped, "does not know the step press (level 1, needs 2)", "... says why")
    for _, doc in ipairs(commands()) do
      ok(doc.cmd ~= "open" and doc.cmd ~= "step", "... and nothing ran: " .. doc.cmd)
    end
    vim.fn.delete(log)
    eq(
      sheet.run(desktop("window", { { click = "a" } }), opts(1)).status,
      "pass",
      "a sheet without press runs on such a driver"
    )
    eq(select(2, commands()), 0, "... which is not asked for its level")

    -- what a wait asks can need a newer driver too: one that does not know `focus` would pass over it and be green
    for ask, want in pairs({
      ["focus"] = { name = "a", focus = true },
      ["state=expanded"] = { name = "a", state = "expanded" },
      ["state=collapsed"] = { name = "a", state = "collapsed" },
    }) do
      for _, action in ipairs({ "wait", "expect" }) do
        vim.fn.delete(log)
        local s = desktop("window", { { press = "j" }, { [action] = want } })
        local skipped = sheet.run(s, opts(2))
        eq(skipped.status, "skip", action .. " " .. ask .. ": a skip on a driver of level 2")
        has(
          skipped.skipped,
          ("does not know %s in a wait or expect (level 2, needs 3)"):format(ask),
          "... says why"
        )
        for _, doc in ipairs(commands()) do
          ok(doc.cmd ~= "open" and doc.cmd ~= "step", "... and nothing ran: " .. doc.cmd)
        end
        eq(sheet.run(s, opts(3)).status, "pass", "... and it runs on one of level 3")
      end
    end
    eq(
      sheet.run(desktop("window", { { expect = { name = "a", state = "on" } } }), opts(1)).status,
      "pass",
      "the state of a toggle needs no newer driver"
    )
  end

  -- 2d. an app with an icon in the tray only ---------------------------------------------------------------------------
  do
    local steps = {
      { tray = "demo" },
      { notice = "demo", text = "3 of" },
      { tray = "demo", item = "Quit" },
      { exit = 0 },
      { tray = "demo", count = 0 },
    }
    vim.fn.delete(log)
    local res = sheet.run(desktop("tray", steps), opts(4))
    eq({ res.status, res.failures }, { "pass", {} }, "an app without a window runs")
    local seen = {}
    for _, line in ipairs(vim.fn.readfile(log)) do
      local doc = vim.json.decode(line)
      eq(select(2, schema.validate(driver_schema, doc)), {}, "a command fits the schema: " .. line)
      if doc.cmd == "open" then
        eq(doc.options.window, false, "the driver is told that there is no window")
        ok(type(doc.options.pid) == "number", "... and which process it is")
      elseif doc.cmd == "step" then
        seen[#seen + 1] = doc.step
      end
    end
    eq(seen, { steps[1], steps[2], steps[3], steps[5] }, "its steps go as they stand, no exit")

    -- the fake launcher is an editor that ends at once: a long watch for it, as for the second instance below
    local app = require("testing.sheet.app")
    local early = app.EARLY_MS
    app.EARLY_MS = 30000
    -- a launcher ends at once, and the sheet's first step waits for just that: the steps behind it run
    local after_exit = { { exit = 0 }, { tray = "demo", count = 0 } }
    for _, name in ipairs({ "launcher", "launcher_link" }) do
      vim.fn.delete(log)
      local run = sheet.run(desktop(name, after_exit), opts(4))
      eq({ run.status, run.failures }, { "pass", {} }, name .. ": an end the first step waits for")
      local said = table.concat(vim.fn.readfile(log), "\n")
      has(said, '"count":0', name .. ": the step after it reached the driver")
    end
    local crash = sheet.run(desktop("launcher_crash", after_exit), opts(4))
    eq(crash.status, "fail", "another code at once stays a failure")
    has(crash.failures[1], "it ended (exit 1) at once", "... of the start")
    eq(
      sheet.run(desktop("launcher_crash", { { exit = 1 } }), opts(4)).status,
      "pass",
      "a code other than 0 can be what the first step waits for"
    )
    local late = sheet.run(desktop("launcher", { { tray = "demo" }, { exit = 0 } }), opts(4))
    eq(late.status, "fail", "an exit step further down does not excuse an end at once")
    has(late.failures[1], "it ended (exit 0) at once", "... of the start")
    local handed = sheet.run(desktop("launcher_second", after_exit), opts(4))
    eq(
      { handed.status, handed.skipped },
      { "skip", "it runs already" },
      "ended_early still says it is a skip"
    )
    app.EARLY_MS = early

    for _, step in ipairs({ { tray = "demo" }, { notice = "demo" } }) do
      vim.fn.delete(log)
      local old = sheet.run(desktop("tray", { step }), opts(3))
      eq(old.status, "skip", "a driver of level 3: a skip")
      has(old.skipped, "(level 3, needs 4)", "... says why")
    end

    -- no step of its own names the level: the entry of the app does
    local plain = { { wait = "a" } }
    local old = sheet.run(desktop("tray", plain), opts(3))
    eq(old.status, "skip", "an app without a window on a driver of level 3: a skip")
    has(old.skipped, "does not know an app without a window (level 3, needs 4)", "... says why")
    eq(
      sheet.run(desktop("tray", plain), opts(4)).status,
      "pass",
      "... and it runs on one of level 4"
    )
  end

  -- 3. no driver, a second instance -----------------------------------------------------------------------------------
  do
    local s = desktop("window", { { wait = "a" } })
    local o = opts()
    o.driver_argv = nil
    o.desktop_driver = root .. "/no-such-driver"
    local none = sheet.run(s, o)
    eq({ none.ok, none.status }, { true, "skip" }, "a driver that cannot run: a reported skip")
    has(none.skipped, "cannot be run", "... says why")

    -- the fake second instance is an editor that ends at once; under load its start alone took longer than the watch
    -- for an early end (`EARLY_MS`, 2026-11-22: `pass` instead of `skip`, a run beside one in WSL2). The watch ends
    -- when the program ends, so a long one costs these runs nothing
    local app = require("testing.sheet.app")
    local early = app.EARLY_MS
    app.EARLY_MS = 30000
    local handed = sheet.run(desktop("second", { { wait = "a" } }), opts())
    eq(
      { handed.status, handed.skipped },
      { "skip", "it runs already" },
      "a second instance is a skip"
    )
    local silent = sheet.run(desktop("second_silent", { { wait = "a" } }), opts())
    eq(silent.status, "fail", "without ended_early it is a failure")
    has(silent.failures[1], "before its window", "... by name")
    local crash = sheet.run(desktop("crashes", { { wait = "a" } }), opts())
    app.EARLY_MS = early
    eq(crash.status, "fail", "ended_early is for success only, a crash stays a failure")
    has(crash.failures[1], "exit 1", "... with its code")
  end

  -- 4. testing sheets scan --engine desktop: the app starts, the driver opens its window and reads the tree ---------
  do
    vim.fn.delete(log)
    local out, err = {}, {}
    local code = require("testing.sheet.scan").main(
      { "--app", "window", "--engine", "desktop", "--max", "9", "--root", root },
      {
        out = function(line)
          out[#out + 1] = line
        end,
        err = function(line)
          err[#err + 1] = line
        end,
      },
      {
        trust_check = function()
          return nil
        end,
        driver_opts = {
          driver_argv = opts().driver_argv,
          driver_margin_ms = 20000,
          driver_stop_ms = 2000,
        },
      }
    )
    eq(code, 0, "scan: written (" .. table.concat(err, " | ") .. ")")
    local okd, doc = pcall(vim.json.decode, table.concat(out, "\n"))
    doc = okd and doc or {}
    local valid, problems =
      schema.validate(schema.load(repo .. "/schemas/testing-scan/1/testing-scan.schema.json"), doc)
    ok(valid, "scan: testing-scan/1: " .. vim.inspect(problems))
    eq(
      { doc.engine, doc.url },
      { "desktop", "demo" },
      "scan: the window's title stands for its address"
    )
    eq(doc.elements and doc.elements[2].target, "Mute", "scan: a target is the whole name")
    local cmds = {}
    for _, line in ipairs(vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}) do
      local d = vim.json.decode(line)
      cmds[#cmds + 1] = d.cmd
      if d.cmd == "open" then
        ok(type(d.options.pid) == "number", "scan: open names the app's process")
        eq(d.options.window, "demo", "scan: ... and its window")
      elseif d.cmd == "scan" then
        eq(d.max, 9, "scan: --max goes to the driver")
      end
    end
    eq(cmds, { "open", "scan", "close" }, "scan: open, scan, close")
  end

  -- 4b. testing sheets scan --windows: the driver process alone, no app and no `open`
  do
    vim.fn.delete(log)
    local out, err = {}, {}
    local code = require("testing.sheet.scan").main({ "--windows", "--root", root }, {
      out = function(line)
        out[#out + 1] = line
      end,
      err = function(line)
        err[#err + 1] = line
      end,
    }, {
      getenv = function()
        return nil
      end,
      driver_opts = {
        driver_argv = opts().driver_argv,
        driver_margin_ms = 20000,
        driver_stop_ms = 2000,
      },
    })
    eq(code, 0, "windows: listed (" .. table.concat(err, " | ") .. ")")
    local okd, doc = pcall(vim.json.decode, table.concat(out, "\n"))
    eq(okd and doc.windows[1].id, "7:42", "windows: the id takes the process along")
    local cmds = vim.tbl_map(function(line)
      return vim.json.decode(line).cmd
    end, vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {})
    eq(cmds, { "windows", "close" }, "windows: asked without an open, then closed")
  end

  -- 4c. `attach`: a window that is open already in place of an app
  do
    local function head(more)
      return vim.tbl_extend("force", {
        id = "d.a",
        title = "T",
        engine = "desktop",
        steps = { { toggle = "mute" } },
      }, more)
    end
    for want, more in pairs({
      ["one of them at least"] = { attach = vim.empty_dict() },
      ["attach: { title"] = { attach = { titel = "demo" } },
      ["attach: { title = <part"] = { attach = { title = " " } },
      ["a file name, not a path"] = { attach = { program = "C:/x/demo.exe" } },
      ["no app beside it"] = { attach = { title = "demo" }, app = "window" },
      ["no sizes"] = { attach = { title = "demo" }, sizes = { { cols = 10, rows = 10 } } },
      ["belongs to a desktop sheet"] = {
        attach = { title = "demo" },
        engine = "browser",
        steps = { { click = "a" } },
      },
      ["steps[1].exit needs an app"] = { attach = { title = "demo" }, steps = { { exit = 0 } } },
    }) do
      local _, err = sheet.validate(head(more))
      has(tostring(err), want, "attach: refused")
    end

    local env = {}
    local function run(spec, level, steps)
      vim.fn.delete(log)
      local o = opts(level)
      o.getenv = function(name)
        return env[name]
      end
      return sheet.run(loaded(head({ attach = spec, steps = steps })), o)
    end
    local res = run({ title = "em", program = "DEMO" })
    eq({ res.status, res.failures }, { "pass", {} }, "attach: the steps run")
    has(
      table.concat(res.notes or {}, "\n"),
      "ran in a window that was open already",
      "attach: the result says so"
    )
    local cmds = {}
    for _, line in ipairs(vim.fn.readfile(log)) do
      local doc = vim.json.decode(line)
      eq(select(2, schema.validate(driver_schema, doc)), {}, "a command fits the schema: " .. line)
      cmds[#cmds + 1] = doc.cmd
      if doc.cmd == "attach" then
        eq({ doc.id, doc.pid, doc.sheet.id }, { "42", 7, "d.a" }, "attach: this window")
      end
    end
    eq(cmds, { "windows", "attach", "step", "close" }, "attach: no open, so nothing is sized")
    local red = run({ title = "demo" }, 2, { { toggle = "nope" } })
    has(red.failures[1], "640x480 step 1", "attach: a line names the size the window has")

    local two = run({ program = "mail" })
    eq(two.status, "fail", "attach: two windows fit")
    has(two.failures[1], "2 open windows have the program mail", "... it says how many")
    ok(not two.failures[1]:find("inbox", 1, true), "... and not what they show")
    eq(run({ program = "mail", title = "draft" }).status, "pass", "attach: both name one alone")
    has(run({ title = "gone" }).skipped, 'no open window has "gone"', "attach: none: a skip")
    has(run({ title = "Player" }).skipped, "minimized", "attach: a minimized one: a skip")
    has(run({ title = "demo" }, 0).skipped, "of a newer appkit", "attach: an old driver: a skip")
    env = { NVIM_MACHINE_ROLE = "workstation", TESTING_ALLOW_WORKSTATION = "1" }
    has(run({ title = "demo" }).skipped, "workstation", "attach: never on the workstation")
    eq(vim.fn.filereadable(log), 0, "... the driver is not even asked")
    env = { CI = "true" }
    local ci = run({ title = "demo" })
    has(ci.skipped, "never on CI", "attach: never on CI")
    eq(ci.skip_ci, true, "... a decision, no missing proof")
  end

  -- 5. `--engine` -------------------------------------------------------------------------------------------------------
  do
    write(
      "TESTS/sheets/a.sheet.lua",
      'return { id = "e.rpc", title = "R", steps = { { keys = "x" } } }\n'
    )
    write(
      "TESTS/sheets/b.sheet.lua",
      'return { id = "e.desk", title = "D", engine = "desktop", app = "window", steps = { { wait = "x" } } }\n'
    )
    local run = {}
    local out = {}
    local deps = {
      getenv = function()
        return nil
      end,
      trust_check = function()
        return nil
      end,
      run = function(s)
        run[#run + 1] = s.id
        return { ok = true, status = "pass", failures = {} }
      end,
    }
    local sv = {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        out[#out + 1] = s
      end,
    }
    local cli = require("testing.sheet.run")
    eq(cli.main({ "--all", "--root", root, "--engine", "rpc" }, sv, deps), 0, "--engine runs")
    eq(run, { "e.rpc" }, "... only that engine")
    eq(
      cli.main({ "--task", "a/b", "--root", root, "--engine", "rpc" }, sv, deps),
      2,
      "--engine is for --all"
    )
    eq(
      cli.main({ "--all", "--root", root, "--engine", "nope" }, sv, deps),
      2,
      "an engine without sheets"
    )
  end

  -- 6. the level of the driver: an old one is a warning, once, and the run goes on -----------------------------------
  do
    local desk = require("testing.sheet.desktop")
    local function versioned(name, reply)
      write(
        name,
        ([[
while true do
  local line = io.stdin:read("*l")
  if not line then break end
  local cmd = vim.json.decode(line)
  if cmd.cmd == "version" then io.stdout:write(%q, "\n")
  else io.stdout:write('{"schema":"testing-sheet-driver/1","ok":true}', "\n"); break end
  io.stdout:flush()
end
]]):format(reply)
      )
      return { nvim, "--headless", "-u", "NONE", "-l", root .. "/" .. name }
    end
    local old = versioned(
      "old_driver.lua",
      '{"schema":"testing-sheet-driver/1","ok":false,"error":"unknown command Some(\\"version\\")"}'
    )
    local new = versioned(
      "new_driver.lua",
      ('{"schema":"testing-sheet-driver/1","ok":true,"driver":"sheet-driver","level":%d}'):format(
        desk.LEVEL
      )
    )
    eq(desk.level(old), 0, "a driver from before the command version is level 0")
    eq(desk.level(new), desk.LEVEL, "a current one names its level")
    eq(desk.stale(new), nil, "a current driver: no warning")
    has(
      desk.stale(old, "C:/x/sheet-driver.exe"),
      "C:/x/sheet-driver.exe is older",
      "an old one: a warning with its path"
    )
    local said = {}
    local function notify(msg, level)
      said[#said + 1] = { msg, level }
    end
    ok(desk.warn_if_stale(old, notify) ~= nil, "the start of a sheet warns about an old driver")
    eq(#said, 1, "... once on the notify channel")
    eq(said[1][2], vim.log.levels.WARN, "... as a warning")
    eq(desk.warn_if_stale(old, notify), nil, "the same driver again: no second warning")
    eq(desk.warn_if_stale(new, notify), nil, "a current driver is quiet")
    eq(#said, 1, "... nothing more said")
  end

  vim.fn.delete(root, "rf")
end
