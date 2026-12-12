-- TESTS/testing/sheet_windows_spec.lua -- the `window` step and `close` outside a desktop sheet
-- (testing.sheet.windows): the form, the lines of windows.ps1, the gate (CI, another system: a reported skip, nothing
-- listed), and a run through the session with stand-in windows: a window open before the run does not count unless
-- its title changed, and is never closed; the states visible, front and minimized; two fitting windows are not
-- guessed between; a close waits until the window is gone and never kills. The real windows of the machine are the
-- part of an example sheet (gopath.nvim, gopath.external-real): a spec's sandboxed child shows no window of a packaged
-- app (Notepad of Windows 11 started from here stayed without one).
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
  local function has(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
      msg .. " (got " .. tostring(haystack):sub(1, 800) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local windows = require("testing.sheet.windows")
  local session_mod = require("testing.sheet.session")

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  local function sheet_of(steps, fields)
    return vim.tbl_extend("force", { id = "win.s", title = "windows", steps = steps }, fields or {})
  end
  local function loads(steps, fields, msg)
    local s, err = sheet.validate(sheet_of(steps, fields))
    ok(s ~= nil, msg .. " (" .. tostring(err) .. ")")
  end
  local function refused(steps, fields, needle, msg)
    local s, err = sheet.validate(sheet_of(steps, fields))
    ok(s == nil, msg .. ": refused")
    has(err, needle, msg)
  end
  loads({ { window = "manual.pdf", process = { "SumatraPDF" } } }, nil, "a window step")
  loads(
    { { window = "x", process = { "msedge", "chrome.exe" }, state = "front", timeout = 3000 } },
    nil,
    "with state and timeout"
  )
  loads({ { close = "manual.pdf", timeout = 2000 } }, nil, "close in an rpc sheet")
  loads(
    { { window = "Player", process = { "vlc" } } },
    { engine = "desktop", app = "a" },
    "a window step in a desktop sheet"
  )
  loads({
    { on = "editor", keys = "gF" },
    { window = "x", process = { "p" } },
    { close = "x" },
  }, { engine = "multi", targets = { editor = { engine = "rpc" } } }, "multi: no target named")
  refused({ { window = "x" } }, nil, "process: a list of process names", "no process")
  refused({ { window = "x", process = {} } }, nil, "process: a list", "an empty list")
  refused({ { window = "x", process = { "a;b" } } }, nil, "process: a list", "a strange name")
  refused({ { window = "x", process = { p = "x" } } }, nil, "process: a list", "not a list")
  refused(
    { { window = "x", process = { "p" }, state = "max" } },
    nil,
    '"visible", "front"',
    "a state"
  )
  refused(
    { { expect = "true", process = { "p" } } },
    nil,
    "belong to a window step",
    "process elsewhere"
  )
  refused(
    { { window = "x", process = { "p" } } },
    { engine = "pty" },
    "window is not a step of a pty sheet",
    "pty"
  )

  -- 2. the lines of windows.ps1 -----------------------------------------------------------------------------------------
  eq(
    windows.parse(
      "123\t40\tSumatraPDF\tNormal\tFalse\t1\tmanual.pdf - SumatraPDF\r\n0\t1\tx\t\tFalse\t0\t\n77\t2\tvlc\tMinimized\tTrue\t0\ta\tb"
    ),
    {
      {
        handle = "123",
        pid = 40,
        process = "SumatraPDF",
        state = "Normal",
        offscreen = false,
        front = true,
        title = "manual.pdf - SumatraPDF",
      },
      {
        handle = "77",
        pid = 2,
        process = "vlc",
        state = "Minimized",
        offscreen = true,
        front = false,
        title = "a\tb",
      },
    },
    "parse: handle 0 left out, the title last (a tab in it stays)"
  )
  eq(windows.owns({ close = "x" }, "desktop"), false, "close in a desktop sheet is the driver's")
  eq(windows.owns({ close = "x" }, "rpc"), true, "close in an rpc sheet is this module's")
  eq(windows.owns({ close = "x", on = "app" }, "multi"), false, "close on a target is the target's")

  -- 3. the gate ---------------------------------------------------------------------------------------------------------
  local none = function()
    return nil
  end
  local ci = function(name)
    return name == "CI" and "true" or nil
  end
  has(windows.gate({ getenv = ci }), "never on CI", "on CI")
  has(windows.gate({ getenv = none, windows = false }), "Windows only so far", "another system")
  eq(windows.gate({ getenv = none, backend = {} }), nil, "a backend of its own runs")

  -- 4. a run with stand-in windows --------------------------------------------------------------------------------------
  local function desk(initial)
    local B = { wins = vim.deepcopy(initial), closed = {}, calls = 0, on_list = nil }
    function B.list()
      B.calls = B.calls + 1
      if B.on_list then
        B.on_list(B)
      end
      return vim.deepcopy(B.wins)
    end
    function B.close(handle)
      for i, w in ipairs(B.wins) do
        if w.handle == handle then
          B.closed[#B.closed + 1] = handle
          if not w.stays then
            table.remove(B.wins, i)
          end
          return true
        end
      end
      return false
    end
    return B
  end
  local function win(handle, process, title, more)
    return vim.tbl_extend("force", {
      handle = handle,
      pid = 1,
      process = process,
      state = "Normal",
      offscreen = false,
      front = false,
      title = title,
    }, more or {})
  end
  local log = {}
  local function stand_in()
    return {
      open_size = function() end,
      run = function(step)
        log[#log + 1] = step.lua or "?"
        return {}
      end,
      close_size = function() end,
      close = function() end,
    }
  end
  local function multi(steps)
    local s, err = sheet.validate({
      id = "win.multi",
      title = "windows in a run",
      engine = "multi",
      feature = "win.multi",
      targets = { editor = { engine = "rpc" } },
      steps = steps,
    })
    assert(s, err)
    return s
  end
  local function run(s, backend, getenv)
    log = {}
    local session = session_mod.open(s, {
      root = vim.fn.getcwd(),
      getenv = getenv or none,
      windows_backend = backend,
      drivers = { editor = stand_in() },
    })
    while session:peek() do
      session:step()
    end
    session:close()
    return session:result()
  end
  local fast = { timeout = 1 }
  local function w_step(title, procs, more)
    return vim.tbl_extend("force", { window = title, process = procs }, fast, more or {})
  end

  -- the user's Edge and a reader with the same file are open before the run
  local USER = {
    win("1", "msedge", "Mail - Edge"),
    win("2", "SumatraPDF", "manual.pdf - SumatraPDF"),
  }
  ---A desk where the stand-in step `open` adds `w`, or changes window `change` to the title `to`.
  local function after_open(how)
    local b = desk(USER)
    b.on_list = function(B)
      if log[#log] == "open" and not B.opened then
        B.opened = true
        if how.add then
          for _, w in ipairs(how.add) do
            B.wins[#B.wins + 1] = w
          end
        end
        if how.change then
          for _, w in ipairs(B.wins) do
            if w.handle == how.change then
              w.title = how.to
            end
          end
        end
      end
    end
    return b
  end
  local OPEN = { on = "editor", lua = "open" }

  -- A: a new window of the same title as an old one: found, checked in front, the new one closed, the old one stays
  local b =
    after_open({ add = { win("9", "SumatraPDF", "manual.pdf - SumatraPDF", { front = true }) } })
  local r = run(
    multi({
      OPEN,
      w_step("MANUAL.pdf", { "sumatrapdf.exe" }, { state = "front" }),
      { close = "manual.pdf" },
    }),
    b
  )
  eq(r.status, "pass", "a new window, in front, closed: " .. table.concat(r.failures, "; "))
  eq(b.closed, { "9" }, "only the new window was asked to close")
  eq(b.wins, USER, "the windows of the user are as before")

  -- B: an old window with a new title counts for window, but close never closes it
  b = after_open({ change = "1", to = "gopath-sheet.example.test - Edge" })
  r = run(
    multi({ OPEN, w_step("gopath-sheet.example.test", { "msedge" }), { close = "gopath-sheet" } }),
    b
  )
  eq(r.status, "fail", "a window of the user is not closed")
  has(r.failures[1], "was open before the run: it is not closed", "named")
  eq(b.closed, {}, "nothing was asked to close")

  -- C: no window comes; D: a minimized one is not visible, but minimized
  b = after_open({})
  r = run(multi({ OPEN, w_step("manual", { "Acrobat" }) }), b)
  has(r.failures[1], 'no new window of Acrobat with "manual" in its title', "none came")
  b = after_open({ add = { win("5", "vlc", "clip.mkv - VLC", { state = "Minimized" }) } })
  r = run(multi({ OPEN, w_step("clip.mkv", { "vlc" }) }), b)
  has(r.failures[1], "the window is there but not visible", "minimized is not visible")
  b = after_open({ add = { win("5", "vlc", "clip.mkv - VLC", { state = "Minimized" }) } })
  r = run(multi({ OPEN, w_step("clip.mkv", { "vlc" }, { state = "minimized" }) }), b)
  eq(r.status, "pass", "minimized when asked for")
  b = after_open({ add = { win("5", "vlc", "clip.mkv - VLC") } })
  r = run(multi({ OPEN, w_step("clip.mkv", { "vlc" }, { state = "front" }) }), b)
  has(r.failures[1], "the window is there but not front", "not in front")

  -- E: two new windows of that title are not guessed between; F: one that stays after the ask is named
  b = after_open({ add = { win("5", "vlc", "clip.mkv - VLC"), win("6", "vlc", "clip.mkv - VLC") } })
  r = run(multi({ OPEN, { close = "clip.mkv" } }), b)
  has(r.failures[1], '2 windows with "clip.mkv" in their title came up', "two")
  eq(b.closed, {}, "neither was asked")
  b = after_open({ add = { win("5", "vlc", "clip.mkv - VLC", { stays = true }) } })
  r = run(multi({ OPEN, { close = "clip.mkv", timeout = 1 } }), b)
  has(r.failures[1], "is still open 1 ms after it was asked to close", "a window that stays")

  -- G: on CI a reported skip, nothing listed, no failure of the feature sheet; H: no list, nothing runs
  b = after_open({})
  r = run(multi({ OPEN, w_step("x", { "p" }) }), b, ci)
  eq(r.status, "skip", "on CI: a skip")
  has(r.skipped, "never on CI", "named")
  eq(b.calls, 0, "no window was listed")
  eq(log, {}, "nothing started")
  b = after_open({})
  b.list = function()
    return nil, "no desktop"
  end
  r = run(multi({ OPEN, w_step("x", { "p" }) }), b)
  has(r.failures[1], "the windows could not be listed, nothing ran: no desktop", "no list")
  eq(log, {}, "nothing started")
end
