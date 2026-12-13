-- TESTS/testing/sheet_pty_bytes_spec.lua -- the raw steps of a pty sheet: `send` writes bytes as a terminal protocol
-- sends them (CSI u of the kitty keyboard protocol reaches the child through the real TUI as a key of its own), and
-- `stream` waits for a byte sequence in what the TUI wrote (an APC `_G` of the kitty graphics protocol, which no
-- screen shows), naming the last cursor move before it.
-- @cache-allow spawn time processes
-- (it starts child editors and terminals)
---@diagnostic disable: missing-fields, duplicate-set-field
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
  local pty_term = require("testing.sheet.pty_term")

  -- 1. the notation ---------------------------------------------------------------------------------------------------
  eq(pty_term.unescape([[\e[121;6u]]), "\27[121;6u", "\\e is an escape")
  eq(
    pty_term.unescape([[\x1b_G\x41\\\r\n\t\a]]),
    "\27_GA\\\r\n\t\a",
    "\\xHH and the simple escapes"
  )
  local _, uerr = pty_term.unescape([[\q]])
  has(uerr, "unknown escape \\q", "an unknown escape is refused")
  _, uerr = pty_term.unescape([[\x4]])
  has(uerr, "two hex digits", "\\x needs two digits")
  eq(pty_term.escape("\27_Ga=T;\1"), "\\e_Ga=T;\\x01", "bytes in a message: escape and hex")

  -- 2. the form -------------------------------------------------------------------------------------------------------
  local function load(t)
    return sheet.validate(vim.tbl_extend("keep", t, { id = "p.x", title = "x", engine = "pty" }))
  end
  ok(load({
    steps = {
      { send = [[\e[121;6u]], timeout = 3000, ignore_errmsg = true },
      { stream = [[\e_G]], row = 2, col = 5, timeout = 3000 },
      { stream = [[\e]8;;]], absent = true },
    },
  }) ~= nil, "send and stream load")
  local _, err = load({ steps = { { send = [[\q]] } } })
  has(err, "unknown escape", "a send with an unknown escape is refused")
  _, err = load({ steps = { { stream = "" } } })
  has(err, "must not be empty", "an empty stream is refused")
  _, err = load({ steps = { { see = "x", absent = true } } })
  has(err, "absent belongs to a stream step", "absent outside a stream step")
  _, err = load({ steps = { { stream = "x", absent = true, row = 1 } } })
  has(err, "an absent stream has no cell", "an absent stream names no cell")
  _, err = load({ engine = "rpc", steps = { { send = "x" } } })
  has(err, "send is not a step of a rpc sheet", "send is the pty engine's")

  -- 3. a real run: CSI u through the TUI, an OSC and an APC in the stream ----------------------------------------------------------
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-ptybytes"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write(
    "vim.o.swapfile = false\nvim.o.laststatus = 0\nvim.o.ruler = false\nvim.o.shortmess = 'aoOtTIF'\n"
  )
  f:close()
  local function stepped(t)
    local s = assert(
      sheet.validate(
        vim.tbl_extend("keep", t, { engine = "pty", sizes = { { rows = 10, cols = 50 } } })
      )
    )
    s.path = root .. "/TESTS/sheets/" .. s.id .. ".sheet.lua"
    local session = session_mod.open(s, { root = root, ci = false, update = true })
    local answers = {}
    while session:peek() do
      local res = session:step()
      if not res then
        break
      end
      answers[#answers + 1] = res
    end
    session:close()
    return answers, session:result()
  end
  -- what goes into the terminals: a send step's bytes, then the probe that tells when the TUI has passed them on
  local written = {}
  local real_open = pty_term.open
  pty_term.open = function(o)
    local t, e = real_open(o)
    if t then
      local real_send = t.send
      t.send = function(self, bytes)
        written[#written + 1] = bytes
        return real_send(self, bytes)
      end
    end
    return t, e
  end
  local answers, res = stepped({
    id = "p.bytes",
    title = "bytes",
    steps = {
      {
        lua = [[vim.keymap.set('n', '<C-S-y>', function() _G.got = 'C-S-y' end)
          vim.keymap.set('n', '<C-y>', function() _G.got = 'C-y' end)
          vim.keymap.set('n', '<F48>', function() _G.got = 'the probe' end)
          vim.keymap.set('n', '<C-S-F12>', function() _G.got = 'the probe' end)]],
      },
      { send = [[\e[121;6u]], note = "CSI u: y with ctrl and shift" },
      { expect = [[_G.got == 'C-S-y']], note = "a key of its own, not <C-y>" },
      { send = [[\e[27;6;121~]], note = "modifyOtherKeys: the same key" },
      { expect = [[_G.got == 'C-S-y']] },
      { lua = [[_G.got = nil]] },
      { send = [[\x19]], note = "the plain control byte is <C-y>" },
      { expect = [[_G.got == 'C-y']] },
    },
  })
  if res.status == "skip" then
    print("n/a  " .. tostring(res.skipped))
    vim.fn.delete(root, "rf")
    return
  end
  eq(
    res.status,
    "pass",
    "CSI u and modifyOtherKeys reach the child as <C-S-y>: " .. vim.inspect(res.failures)
  )
  ok(#answers == 8, "every step ran")
  pty_term.open = real_open
  -- each send is followed by the probe, and the step waited for it: the expect after it did not run before the TUI had
  -- passed the bytes on (it did under load). The probe itself is dropped in the child: no mapping of the sheet sees it
  -- (the expects above would read 'the probe').
  if vim.fn.has("nvim-0.11") == 1 then
    local pty = require("testing.sheet.pty")
    local after = {}
    for i, b in ipairs(written) do
      if b == "\27[121;6u" or b == "\27[27;6;121~" or b == "\25" then
        after[#after + 1] = written[i + 1] == pty.PROBE
      end
    end
    eq(after, { true, true, true }, "every send is followed by the probe")
  end

  local probe = vim
    .system({
      "nvim",
      "--headless",
      "--clean",
      "+lua io.stdout:write(tostring(vim.api.nvim_ui_send ~= nil))",
      "+qa",
    }, { text = true })
    :wait(30000)
  if vim.trim(probe.stdout or "") ~= "true" then
    print("n/a  the child's Neovim has no nvim_ui_send (0.11): the stream runs are skipped")
    vim.fn.delete(root, "rf")
    return
  end
  -- what the child sends to its UI (`nvim_ui_send`, 0.11) the TUI writes as it is, the way a plugin draws a hyperlink
  -- or an image: a cursor move to row 2, col 5, then an OSC 8 hyperlink and an APC image
  local WRITE = [[vim.api.nvim_ui_send('\27[2;5H\27]8;;http://x\27\\L\27]8;;\27\\')]]
    .. [[ vim.api.nvim_ui_send('\27_Ga=T,f=100;aGVsbG8=\27\\')]]
  local function run(stream_step)
    return stepped({
      id = "p.stream",
      title = "stream",
      steps = { { send = [[\e]], note = "the mark of the stream" }, { lua = WRITE }, stream_step },
    })
  end
  -- an OSC goes through every pseudo-terminal: ConPTY too, which gives a hyperlink an id and closes one where it
  -- repaints, so the step looks for the link's address
  _, res = run({ stream = [[;http://x\e\\]], row = 2, col = 5, timeout = 5000 })
  eq(
    res.status,
    "pass",
    "the hyperlink is in the stream, after the move to row 2, col 5: " .. vim.inspect(res.failures)
  )
  _, res = run({ stream = [[;http://x\e\\]], row = 9, col = 9, timeout = 3000 })
  eq(res.status, "fail", "a wrong cell fails")
  has(
    res.failures and res.failures[1],
    "for the cell at row 2, col 5, not at row 9, col 9",
    "... naming both"
  )
  _, res = run({ stream = [[;http://x\e\\]], absent = true, timeout = 1000 })
  eq(res.status, "fail", "an absent stream that is there fails")
  has(res.failures and res.failures[1], "though absent", "... saying so")
  _, res = run({ stream = [[\e]52;]], absent = true, timeout = 500 })
  eq(
    res.status,
    "pass",
    "an absent sequence that is not there passes: " .. vim.inspect(res.failures)
  )
  _, res = run({ stream = [[\e]52;]], timeout = 500 })
  eq(res.status, "fail", "a sequence that never comes fails")
  has(res.failures and res.failures[1], [[the stream did not carry \e]52;]], "... naming it")
  -- an APC: in the stream on Linux and macOS; ConPTY drops it, so on Windows the step is a skip, never a pass
  _, res = run({ stream = [[\e_Ga=T,f=100;]], row = 2, col = 5, timeout = 5000 })
  if require("testing.platform").is_windows() then
    eq(res.status, "skip", "an APC under ConPTY: a skip")
    has(res.skipped, "ConPTY (Windows) drops APC and DCS", "... saying why")
  else
    eq(res.status, "pass", "the APC is in the stream after the move: " .. vim.inspect(res.failures))
  end
  vim.fn.delete(root, "rf")
end
