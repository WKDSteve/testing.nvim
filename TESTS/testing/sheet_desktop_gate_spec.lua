-- TESTS/testing/sheet_desktop_gate_spec.lua -- a sheet that would touch the desktop of the person at the machine (the
-- real clipboard, windows of other programs, the window of an app) is n/a unless asked for: `--real-desktop`,
-- `opts.real_desktop` or $TESTING_REAL_DESKTOP=1. Under CI the gates of the clipboard and of the windows speak. The
-- session run below uses a stand-in backend and a sheet the gate stops before anything starts: the machine is never
-- touched.
-- @cache-allow time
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
  local session_mod = require("testing.sheet.session")

  local function env(vars)
    return function(name)
      return vars[name]
    end
  end
  local none = env({})

  -- 1. which sheets touch the desktop -----------------------------------------------------------------------------------
  local clip = { id = "d.clip", engine = "rpc", clipboard = "real", steps = {} }
  local win = { id = "d.win", engine = "rpc", steps = { { window = "x", process = { "p" } } } }
  local app = { id = "d.app", engine = "desktop", steps = {} }
  local view = { id = "d.view", engine = "webview", steps = {} }
  local multi = {
    id = "d.multi",
    engine = "multi",
    targets = { editor = { engine = "rpc" }, app = { engine = "desktop" } },
    steps = {},
  }
  for _, s in ipairs({ clip, win, app, view, multi }) do
    ok(session_mod.touches_desktop(s) ~= nil, s.id .. " touches the desktop")
    has(session_mod.desktop_gate(s, { getenv = none }), "n/a:", s.id .. ": not asked for")
    eq(
      session_mod.desktop_gate(s, { getenv = none, real_desktop = true }),
      nil,
      s.id .. ": the switch"
    )
    eq(
      session_mod.desktop_gate(s, { getenv = env({ TESTING_REAL_DESKTOP = "1" }) }),
      nil,
      s.id .. ": the variable"
    )
    eq(
      session_mod.desktop_gate(s, { getenv = env({ CI = "true" }) }),
      nil,
      s.id .. ": under CI the gates of the clipboard and the windows speak"
    )
  end
  for _, s in ipairs({
    { id = "d.plain", engine = "rpc", steps = { { keys = "x" } } },
    { id = "d.browser", engine = "browser", steps = {} },
  }) do
    eq(session_mod.desktop_gate(s, { getenv = none }), nil, s.id .. ": nothing to ask for")
  end
  eq(
    session_mod.desktop_gate(clip, { getenv = env({ TESTING_REAL_DESKTOP = "0" }) }) ~= nil,
    true,
    "only 1 asks for it"
  )

  -- 2. a run: skipped before anything starts, and no failure for --strict -----------------------------------------------
  local session = session_mod.open(clip, { getenv = none })
  local result = session:result()
  session:close()
  eq(result.status, "skip", "the run is a skip")
  has(result.skipped, "--real-desktop", "... naming the switch")
  eq(result.skip_ci, true, "... which --strict does not count")

  -- a stand-in covers its part only
  eq(
    session_mod.touches_desktop(clip, { windows_backend = {} }),
    "writes the real clipboard",
    "not the clipboard"
  )
  eq(
    session_mod.touches_desktop(app, { driver_argv = { "x" } }),
    nil,
    "a driver of its own shows no window"
  )
  ok(
    session_mod.touches_desktop(app, { clipboard_backend = {} }) ~= nil,
    "a clipboard stand-in is no window"
  )

  -- the "yes" of the person reaches the child editor in which a suite runs a sheet
  local passed = require("testing.child.env").sanitize({ TESTING_REAL_DESKTOP = "1" })
  eq(passed.env.TESTING_REAL_DESKTOP, "1", "the variable is allowlisted")

  -- 3. asked for, it goes on to the gate of the clipboard (here: a stand-in that runs)
  local backend = {
    save = function() end,
    restore = function() end,
    set = function() end,
    read = function() end,
  }
  local asked =
    session_mod.open(clip, { getenv = none, real_desktop = true, clipboard_backend = backend })
  eq(asked.skipped, nil, "asked for: not skipped")
  asked:close()
end
