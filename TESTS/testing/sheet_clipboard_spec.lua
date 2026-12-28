-- TESTS/testing/sheet_clipboard_spec.lua -- the `copy` and `clipboard` steps (testing.sheet.clipboard): the form of
-- both steps and of `clipboard = "real"`, the CF_HTML header (byte offsets of UTF-8), the gate (no field, CI, another
-- system: a reported skip, nothing touched), and a run through the session with a stand-in clipboard: what the steps
-- set and read, red reasons, and the user's clipboard put back after a green run, a red run and an abort. With
-- TESTING_REAL_CLIPBOARD=1 on Windows and Linux also the machine's clipboard (it is written for a moment, then put
-- back).
-- @cache-allow time processes
-- @cache-env TESTING_REAL_CLIPBOARD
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
  local clipboard = require("testing.sheet.clipboard")
  local session_mod = require("testing.sheet.session")
  local case = require("testing.case")

  -- 1. the form ---------------------------------------------------------------------------------------------------------
  local function sheet_of(steps, fields)
    return vim.tbl_extend("force", {
      id = "clip.s",
      title = "the clipboard",
      engine = "rpc",
      clipboard = "real",
      steps = steps,
    }, fields or {})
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
  loads({ { copy = "hello" } }, nil, "copy with a text")
  loads(
    { { copy = "hello", html = "<b>hello</b>", image = "a/b.png" } },
    nil,
    "copy with all three"
  )
  loads({ { copy = "", image = "a.png" } }, nil, "an image alone")
  loads({ { clipboard = "text" } }, nil, "a read")
  loads(
    { { clipboard = "html", match = "<b>", timeout = 2000 } },
    nil,
    "a read with match and timeout"
  )
  loads({ { clipboard = "image", match = "^%d+x%d+$" } }, nil, "an image read")
  for _, engine in ipairs({ "browser", "pty" }) do
    loads({ { clipboard = "text" } }, { engine = engine }, "a read in a " .. engine .. " sheet")
  end
  loads({ { copy = "x" } }, { engine = "webview", app = "a" }, "a copy in a webview sheet")
  loads({ { clipboard = "text" } }, { engine = "desktop", app = "a" }, "a read in a desktop sheet")
  loads(
    { { copy = "x" }, { on = "editor", lua = "return true" }, { clipboard = "text" } },
    { engine = "multi", targets = { editor = { engine = "rpc" } } },
    "a multi sheet: the clipboard names no target"
  )
  loads(
    { { clipboard = "text" } },
    { clipboard = nil },
    "without the field it loads (and is a skip)"
  )
  refused({ { copy = "x" } }, { clipboard = "fake" }, 'clipboard: "real"', "another value")
  refused({ { clipboard = "rtf" } }, nil, '"text", "html" or "image"', "an unknown format")
  refused(
    { { copy = "x", match = "x" } },
    nil,
    "match belongs to a clipboard step",
    "match on copy"
  )
  refused(
    { { clipboard = "text", html = "x" } },
    nil,
    "html and image belong to a copy step",
    "html on a read"
  )
  refused({ { expect = "true", image = "a.png" } }, nil, "belong to a copy step", "image elsewhere")
  refused({ { copy = "" } }, nil, "a copy step puts something", "an empty copy")
  refused(
    { { copy = "", image = "../a.png" } },
    nil,
    "relative to the project root",
    "an image above"
  )
  refused(
    { { copy = "", image = "C:/a.png" } },
    nil,
    "relative to the project root",
    "a drive letter"
  )
  refused({ { copy = "x", timeout = 100 } }, nil, "timeout belongs to", "timeout on copy")
  refused({ { clipboard = "text", match = "[" } }, nil, "match: a Lua pattern", "a broken pattern")

  -- the canonical form of a case keeps the field and the steps
  local text = case.encode({
    schema = "testing-case/1",
    kind = "case",
    id = "clip.s",
    title = "the clipboard",
    engine = "rpc",
    clipboard = "real",
    steps = { { copy = "a", html = "<b>a</b>" }, { clipboard = "html", match = "<b>" } },
  })
  has(text, '"clipboard": "real"', "the case keeps clipboard")
  has(text, '{"copy":"a","html":"<b>a</b>"}', "a copy step, its action first")
  has(text, '{"clipboard":"html","match":"<b>"}', "a read step")

  -- 2. CF_HTML ----------------------------------------------------------------------------------------------------------
  local frag = "<b>fett ä</b> & ü"
  local cf = clipboard.cf_html(frag)
  local sf = tonumber(cf:match("StartFragment:(%d+)"))
  local ef = tonumber(cf:match("EndFragment:(%d+)"))
  local sh = tonumber(cf:match("StartHTML:(%d+)"))
  local eh = tonumber(cf:match("EndHTML:(%d+)"))
  eq(cf:sub(sf + 1, ef), frag, "the fragment's offsets count bytes")
  eq(cf:sub(sh + 1, sh + 6), "<html>", "StartHTML points at the document")
  eq(eh, #cf, "EndHTML is the end")
  eq(clipboard.fragment(cf), frag, "fragment by the offsets")
  eq(
    clipboard.fragment("Version:0.9\r\n<html><!--StartFragment--><i>x</i><!--EndFragment--></html>"),
    "<i>x</i>",
    "fragment by the comments when the header has no offsets"
  )
  eq(clipboard.fragment("<p>plain</p>"), "<p>plain</p>", "no CF_HTML: all of it")
  eq(clipboard.value_of("text", "a\r\nb"), "a\nb", "CR LF of Windows becomes a newline")

  -- 3. the gate ---------------------------------------------------------------------------------------------------------
  local none = function()
    return nil
  end
  local ci = function(name)
    return name == "CI" and "true" or nil
  end
  has(clipboard.gate({ steps = {} }, { getenv = none }), 'clipboard = "real"', "no field: why")
  has(clipboard.gate({ clipboard = "real" }, { getenv = ci }), "never used on CI", "on CI: why")
  has(
    clipboard.gate({ clipboard = "real" }, { getenv = none, windows = false, linux = false }),
    "Windows and Linux only so far",
    "another system: why"
  )
  eq(
    clipboard.gate({ clipboard = "real" }, { getenv = none, backend = {} }),
    nil,
    "a backend of its own runs"
  )

  -- 4. a run with a stand-in clipboard ----------------------------------------------------------------------------------
  ---A clipboard in this process: `state` is what it holds; save and restore through a file, as the real one.
  local function stand_in_clipboard(initial)
    local B = { state = vim.deepcopy(initial), calls = {} }
    function B.save(dir)
      B.calls[#B.calls + 1] = "save"
      local f = assert(io.open(dir .. "/state.json", "wb"))
      f:write(vim.json.encode(B.state))
      f:close()
    end
    function B.restore(dir)
      B.calls[#B.calls + 1] = "restore"
      local f = assert(io.open(dir .. "/state.json", "rb"))
      B.state = vim.json.decode(f:read("*a"))
      f:close()
    end
    function B.set(what)
      B.calls[#B.calls + 1] = "set"
      B.state = { text = what.text, html = what.html, image = what.image and "2x3" or nil }
    end
    function B.read(format)
      B.calls[#B.calls + 1] = "read " .. format
      return B.state[format]
    end
    return B
  end
  local log = {}
  local function stand_in(name)
    return {
      open_size = function()
        log[#log + 1] = "open " .. name
      end,
      run = function(step)
        log[#log + 1] = ("run %s %s"):format(name, step.lua or "?")
        return {}
      end,
      close_size = function() end,
      close = function()
        log[#log + 1] = "close " .. name
      end,
    }
  end
  local root = vim.fn.tempname() .. "-clip-root"
  vim.fn.mkdir(root .. "/img", "p")
  local pf = assert(io.open(root .. "/img/a.png", "wb"))
  pf:write("png")
  pf:close()
  local function multi(steps, fields)
    local s, err = sheet.validate(vim.tbl_extend("force", {
      id = "clip.multi",
      title = "the clipboard in a run",
      engine = "multi",
      clipboard = "real",
      targets = { editor = { engine = "rpc" } },
      steps = steps,
    }, fields or {}))
    assert(s, err)
    return s
  end
  local function run(s, backend, getenv, cancel_after)
    log = {}
    local session = session_mod.open(s, {
      root = root,
      getenv = getenv or none,
      clipboard_backend = backend,
      drivers = { editor = stand_in("editor") },
    })
    local n = 0
    while session:peek() do
      session:step()
      n = n + 1
      if cancel_after and n >= cancel_after then
        session:cancel()
      end
    end
    session:close()
    return session:result()
  end
  local MINE = { text = "mine", html = "<p>mine</p>" }

  local b = stand_in_clipboard(MINE)
  local r = run(
    multi({
      { copy = "hello\nworld", html = "<b>hi ä</b>" },
      { clipboard = "text", match = "^hello\nworld$" },
      { clipboard = "html", match = "<b>hi ä</b>" },
      { on = "editor", lua = "return 1" },
      { copy = "", image = "img/a.png" },
      { clipboard = "image", match = "^2x3$" },
    }),
    b
  )
  eq(r.status, "pass", "a green run: " .. table.concat(r.failures, "; "))
  eq(b.calls[1], "save", "saved before anything")
  eq(b.calls[#b.calls], "restore", "put back at the end")
  eq(b.state, MINE, "the user's clipboard is as before")
  eq(
    log,
    { "open editor", "run editor return 1", "close editor" },
    "the target ran its own step only"
  )

  -- red: the format is not there, the pattern does not hold; the clipboard comes back all the same
  b = stand_in_clipboard(MINE)
  r = run(multi({ { copy = "abc" }, { clipboard = "image", timeout = 1 } }), b)
  eq(r.status, "fail", "an absent format is red")
  has(r.failures[1], "the clipboard holds no image", "with the reason")
  eq(b.state, MINE, "back after a red run")
  b = stand_in_clipboard(MINE)
  r = run(multi({ { copy = "abc" }, { clipboard = "text", match = "^xyz", timeout = 1 } }), b)
  has(
    r.failures[1],
    'the text of the clipboard does not match "^xyz": abc',
    "a pattern that does not hold"
  )
  b = stand_in_clipboard(MINE)
  r = run(multi({ { copy = "", image = "img/none.png" } }), b)
  has(r.failures[1], "image img/none.png is not a file below the project root", "a missing image")
  eq(b.state, MINE, "nothing was set")

  -- an abort after the copy: the clipboard comes back
  b = stand_in_clipboard(MINE)
  r = run(multi({ { copy = "abc" }, { clipboard = "text" }, { clipboard = "text" } }), b, nil, 1)
  eq(r.status, "aborted", "aborted")
  eq(b.state, MINE, "back after an abort")

  -- not here: a skip, the clipboard is not touched, no step runs
  b = stand_in_clipboard(MINE)
  local plain = multi({ { copy = "abc" } })
  plain.clipboard = nil
  r = run(plain, b)
  eq(r.status, "skip", "without clipboard = real: a skip")
  has(r.skipped, 'clipboard = "real"', "named")
  eq(r.skip_ci, nil, "a sheet without clipboard = real is no CI gate: --strict counts it")
  eq(b.calls, {}, "the clipboard was not touched")
  eq(log, {}, "nothing started")
  b = stand_in_clipboard(MINE)
  r = run(multi({ { copy = "abc" } }, { feature = "clip.multi" }), b, ci)
  eq(r.status, "skip", "a feature sheet on CI: a skip, not a failure of the provision")
  has(r.skipped, "never used on CI", "named")
  eq(r.skip_ci, true, "a gate CI closes on purpose: --strict does not count it")
  eq(b.calls, {}, "the clipboard was not touched on CI")

  -- a live sheet without `--live`: skipped before the clipboard is touched
  b = stand_in_clipboard(MINE)
  local live = multi({ { copy = "abc" } })
  live.live = { hosts = { "example.com" }, cost = "none" }
  r = run(live, b)
  eq(r.status, "skip", "a live sheet without --live: a skip")
  has(r.skipped, "--live", "named")
  eq(b.calls, {}, "the clipboard was not touched without --live")
  eq(log, {}, "nothing started")

  -- a clipboard that cannot be saved: nothing runs
  b = stand_in_clipboard(MINE)
  b.save = function()
    return "locked"
  end
  r = run(multi({ { copy = "abc" } }), b)
  has(r.failures[1], "the clipboard could not be saved, nothing ran: locked", "a save that fails")
  eq(log, { "close editor" }, "nothing started")
  vim.fn.delete(root, "rf")

  -- 5. the machine's clipboard (Windows and Linux, on purpose only) -----------------------------------------------------
  local windows = vim.fn.has("win32") == 1
  if vim.env.TESTING_REAL_CLIPBOARD ~= "1" or not (windows or clipboard.is_linux()) then
    return
  end
  local why = clipboard.gate({ clipboard = "real", steps = {} })
  if why then
    print("n/a  " .. why)
    return
  end
  local real = clipboard.backend()
  -- the saved clipboards lie in a folder of the spec: its own and the one of the run, not in the state of the user
  local keep_home, kept_in = clipboard.keep_home, vim.fn.tempname() .. "-clip-kept"
  ---@diagnostic disable-next-line: duplicate-set-field
  clipboard.keep_home = function()
    return kept_in
  end
  local outer = clipboard.new()
  local kept = outer:save()
  ok(kept == nil, "the real clipboard is kept for the end of this spec: " .. tostring(kept))
  if kept then
    clipboard.keep_home = keep_home
    return
  end
  -- the run below is a sheet of this editor too: with the lock of the outer one it would be refused, so it gets a
  -- folder (and a lock) of its own
  local inner_in = kept_in .. "-inner"
  ---@diagnostic disable-next-line: duplicate-set-field
  clipboard.keep_home = function()
    return inner_in
  end
  local fine, err = pcall(function()
    local before = "testing_sheet_clipboard_spec_before_" .. tostring(vim.uv.hrtime())
    -- the tools of Linux hold one format at a time: the text there, and the HTML in a copy of its own
    real.set({
      text = before,
      html = windows and clipboard.cf_html("<p>" .. before .. " ü</p>") or nil,
    })
    local steps = {
      { copy = "Grüße\nzwei", html = windows and "<b>fett ä</b>" or nil },
      { clipboard = "text", match = "^Grüße\nzwei$" },
      { clipboard = "html", match = "^<b>fett ä</b>$" },
      { on = "editor", lua = "return 1" },
    }
    if not windows then
      table.insert(steps, 3, { copy = "", html = "<b>fett ä</b>" })
    end
    -- the environment of this process: the gate of Linux looks at DISPLAY and WAYLAND_DISPLAY
    local rr = run(multi(steps), nil, vim.uv.os_getenv)
    eq(rr.status, "pass", "the real clipboard: green (" .. table.concat(rr.failures, "; ") .. ")")
    eq(real.read("text"), before, "the real clipboard: the text is back")
    if windows then
      has(
        clipboard.fragment(real.read("html") or ""),
        before .. " ü",
        "the real clipboard: the HTML is back"
      )
    end
  end)
  ok(fine, "the real part ran: " .. tostring(err))
  ok(outer:restore() == nil, "the real clipboard is put back")
  clipboard.keep_home = keep_home
  vim.fn.delete(kept_in, "rf")
  vim.fn.delete(inner_in, "rf")
end
