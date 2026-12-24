-- TESTS/testing/sheet_pty_tmux_spec.lua -- `tmux = { allow_passthrough = ... }` in a pty sheet: the terminal UI runs in
-- a real tmux of its own, and `stream` reads what tmux writes to the terminal outside. A sequence in the passthrough
-- envelope comes out unwrapped with the option on, and not at all with it off. Without a usable tmux: a skip that says
-- why, never green.
-- @cache-allow spawn time processes
-- (it starts child editors, terminals and tmux servers)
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
  local pty_tmux = require("testing.sheet.pty_tmux")
  local platform = require("testing.platform")

  -- 1. the form -------------------------------------------------------------------------------------------------------
  local function load(t)
    return sheet.validate(
      vim.tbl_extend(
        "keep",
        t,
        { id = "t.x", title = "x", engine = "pty", steps = { { see = "x" } } }
      )
    )
  end
  ok(load({ tmux = { allow_passthrough = true } }) ~= nil, "tmux loads")
  ok(load({ tmux = {} }) ~= nil, "tmux without a field loads (off, as tmux has it)")
  local _, err = load({ tmux = { passthrough = true } })
  has(err, "tmux: unknown field passthrough (allow_passthrough)", "an unknown field")
  _, err = load({ tmux = { allow_passthrough = "on" } })
  has(err, "allow_passthrough must be a boolean", "no word of tmux")
  _, err = load({ tmux = true })
  has(err, "tmux must be a table", "not a boolean")
  _, err = load({ engine = "rpc", tmux = {}, steps = { { lua = "x" } } })
  has(err, "tmux belongs to a pty sheet", "only the pty engine has a terminal")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-ptytmux"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write(
    "vim.o.swapfile = false\nvim.o.laststatus = 0\nvim.o.ruler = false\nvim.o.shortmess = 'aoOtTIF'\n"
      .. "_G.tmux_at_start = vim.env.TMUX\n"
  )
  f:close()
  ---Run a sheet step by step.
  local function stepped(t)
    local s = assert(
      sheet.validate(
        vim.tbl_extend("keep", t, { engine = "pty", sizes = { { rows = 10, cols = 50 } } })
      )
    )
    s.path = root .. "/TESTS/sheets/" .. s.id .. ".sheet.lua"
    local session = session_mod.open(s, { root = root, ci = false, update = true })
    while session:peek() do
      if not session:step() then
        break
      end
    end
    session:close()
    return session:result()
  end

  -- 2. no usable tmux: a skip with the reason, before anything starts --------------------------------------------------
  local real_system, real_windows, real_open = pty_tmux.system, platform.is_windows, pty_term.open
  local terminals = 0
  pty_term.open = function(o)
    terminals = terminals + 1
    return real_open(o)
  end
  local plain = {
    id = "t.skip",
    title = "skip",
    tmux = { allow_passthrough = true },
    steps = { { stream = [[\e]52;]], absent = true, timeout = 100 } },
  }
  -- the folder the program starts in is taken as it is named: tmux gets it as a format
  if not platform.is_windows() then
    local calls = {}
    pty_tmux.system = function(argv)
      calls[#calls + 1] = argv
      return { code = 0, stdout = "/s,1,$0|%0\n", stderr = "" }
    end
    for name, given in pairs({
      ["/x/my bl\195\164nk"] = "/x/my bl\195\164nk",
      ["/x/a#b ##c #{d} #S"] = "/x/a##b ####c ##{d} ##S",
    }) do
      local t = assert(pty_tmux.open({ cwd = name, cols = 80, rows = 24, env = {} }))
      eq(t:run({ "true", "x" }), nil, "run: no error")
      local argv = calls[#calls]
      eq({ argv[4], argv[8], argv[9] }, { "respawn-pane", "-c", given }, "run in " .. name)
      t:close()
    end
    pty_tmux.system = real_system
  end
  local function answers(code, out)
    pty_tmux.system = function()
      return { code = code, stdout = out, stderr = "" }
    end
  end
  if not platform.is_windows() then
    answers(127, "")
    local res = stepped(plain)
    eq(res.status, "skip", "no tmux: a skip")
    has(res.skipped, "needs tmux", "... with the reason")
    answers(0, "tmux 3.2a\n")
    res = stepped(plain)
    eq(res.status, "skip", "a tmux without the option: a skip")
    has(res.skipped, "needs tmux 3.3 or later", "... with the version it needs")
    has(res.skipped, "tmux 3.2a", "... and the one that is here")
    for _, version in ipairs({ "tmux 3.3a", "tmux 3.10", "tmux next-3.7", "tmux master" }) do
      answers(0, version .. "\n")
      eq(pty_tmux.missing(), nil, version .. " is new enough")
    end
    -- a tmux that is there but starts no session is a failure, not a skip
    pty_tmux.system = function(argv)
      if argv[2] == "-V" then
        return { code = 0, stdout = "tmux 3.4\n", stderr = "" }
      end
      return { code = 1, stdout = "", stderr = "no server for you" }
    end
    res = stepped(plain)
    eq(res.status, "fail", "a tmux that starts no session fails the sheet")
    has(
      res.failures and res.failures[1],
      "tmux new-session failed: no server for you",
      "... with its error"
    )
    pty_tmux.system = real_system
  end
  platform.is_windows = function()
    return true
  end
  local why = pty_tmux.missing()
  platform.is_windows = real_windows
  has(why, "not on Windows (ConPTY drops the DCS", "Windows: the reason")
  eq(terminals, 0, "no terminal was started for any of them")

  why = pty_tmux.missing()
  if why then
    if platform.is_windows() then
      eq(stepped(plain).status, "skip", "Windows: the sheet is a skip")
    end
    print("n/a  " .. why)
    pty_term.open = real_open
    vim.fn.delete(root, "rf")
    return
  end
  local has_ui_send = vim
    .system({
      "nvim",
      "--headless",
      "--clean",
      "+lua io.stdout:write(tostring(vim.api.nvim_ui_send ~= nil))",
      "+qa",
    }, { text = true })
    :wait(30000)
  if vim.trim(has_ui_send.stdout or "") ~= "true" then
    print("n/a  the child's Neovim has no nvim_ui_send (0.11): the runs in tmux are skipped")
    pty_term.open = real_open
    vim.fn.delete(root, "rf")
    return
  end

  -- every tmux a sheet starts, to see that none outlives it
  local servers = {}
  local real_tmux = pty_tmux.open
  pty_tmux.open = function(o)
    local t, e = real_tmux(o)
    servers[#servers + 1] = t
    return t, e
  end
  local function none_left(msg)
    ok(#servers > 0, msg .. ": a tmux was started")
    for _, t in ipairs(servers) do
      local pid = tonumber(t.vars.TMUX:match(",(%d+),"))
      -- the server ends a moment after it has answered `kill-server`
      vim.wait(5000, function()
        return vim.uv.kill(pid, 0) ~= 0
      end, 20)
      ok(vim.uv.kill(pid, 0) ~= 0, ("%s: the tmux server %d has ended"):format(msg, pid))
      ok(vim.uv.fs_stat(t.dir) == nil, msg .. ": its folder is gone")
    end
    eq(pty_term.open_count(), 0, msg .. ": no terminal left open")
    servers = {}
  end

  -- 3. the passthrough: an image of the kitty graphics protocol in the envelope of tmux ---------------------------------
  -- (every escape of the sequence inside is doubled), and one without the envelope, which tmux never lets out
  local WRITE = [[vim.api.nvim_ui_send('\27Ptmux;\27\27_Ga=T,f=100;aGVsbG8=\27\27\\\27\\')]]
    .. [[ vim.api.nvim_ui_send('\27_Ga=T,f=24;bmFrZWQ=\27\\')]]
  local function passthrough(on, ...)
    return stepped({
      id = on and "t.on" or "t.off",
      title = "passthrough",
      tmux = { allow_passthrough = on },
      steps = { { send = [[\e]], note = "the mark of the stream" }, { lua = WRITE }, ... },
    })
  end
  local res = passthrough(
    true,
    { stream = [[\e_Ga=T,f=100;aGVsbG8=\e\\]], timeout = 5000 },
    { stream = [[\ePtmux;]], absent = true, timeout = 300, note = "unwrapped" },
    { stream = [[f=24;]], absent = true, timeout = 300, note = "without the envelope: dropped" }
  )
  eq(res.status, "pass", "on: the image comes out unwrapped: " .. vim.inspect(res.failures))
  res = passthrough(false, { stream = [[\e_G]], absent = true, timeout = 1500 })
  eq(res.status, "pass", "off: nothing of it comes out: " .. vim.inspect(res))
  res = passthrough(false, { stream = [[\e_G]], timeout = 500 })
  eq(res.status, "fail", "off: a sheet that waits for the image fails")
  has(res.failures and res.failures[1], [[the stream did not carry \e_G]], "... naming it")
  res = passthrough(true, { stream = [[\e_G]], absent = true, timeout = 5000 })
  eq(res.status, "fail", "on: a sheet that wants none of it fails")
  has(res.failures and res.failures[1], "though absent", "... saying so")
  -- the cell of an image: tmux passes the sequence on where the terminal's cursor happens to be, so a program puts the
  -- move into the envelope too
  res = stepped({
    id = "t.cell",
    title = "cell",
    tmux = { allow_passthrough = true },
    steps = {
      { send = [[\e]] },
      {
        lua = [[vim.api.nvim_ui_send('\27Ptmux;\27\27[4;7H\27\27_Ga=T,f=100;aGVsbG8=\27\27\\\27\\')]],
      },
      { stream = [[\e_Ga=T,f=100;]], row = 4, col = 7, timeout = 5000 },
    },
  })
  eq(
    res.status,
    "pass",
    "on: an image moved inside the envelope has its cell: " .. vim.inspect(res.failures)
  )
  none_left("after the passthrough")

  -- 4. what a program in tmux has, and the keys: all of them are the child's, the prefix of tmux too ----------------
  res = stepped({
    id = "t.child",
    title = "child",
    tmux = { allow_passthrough = true },
    sizes = { { rows = 10, cols = 50 }, { rows = 14, cols = 60 } },
    steps = {
      { expect = [[vim.env.TMUX ~= nil and _G.tmux_at_start == vim.env.TMUX]] },
      { expect = [[vim.env.TERM == "tmux-256color"]] },
      {
        expect = [[vim.trim(vim.fn.system({ "tmux", "show", "-gv", "allow-passthrough" })) == "on"]],
        note = "the child asks its tmux",
      },
      {
        expect = [[vim.trim(vim.fn.system({ "tmux", "display", "-p", "-t", vim.env.TMUX_PANE,
          "#{pane_id} #{pane_width}x#{pane_height}" }))
          == vim.env.TMUX_PANE .. " " .. vim.o.columns .. "x" .. vim.o.lines]],
        note = "the pane has the size of the sheet: no status line",
      },
      {
        lua = [[vim.keymap.set("n", "<C-b>", function() _G.got = "C-b" end)
          vim.keymap.set("n", "<M-x>", function() _G.got = "M-x" end)]],
      },
      { keys = "<C-b>" },
      { expect = [[_G.got == "C-b"]] },
      { keys = "<M-x>" },
      { expect = [[_G.got == "M-x"]] },
      { keys = "ihello \240\159\152\128x<Esc>", timeout = 5000 },
      { expect = [[vim.fn.mode() == "n"]] },
      { see = "hello" },
      { cell = "x", row = 1, col = 9, note = "the emoji takes two cells" },
    },
  })
  eq(res.status, "pass", "the child in tmux: " .. vim.inspect(res))
  eq(#servers, 2, "one tmux per size")
  none_left("after the child's sheet")

  -- 5. a sheet that is skipped after tmux started leaves nothing either ------------------------------------------------
  res = stepped({
    id = "t.requires",
    title = "requires",
    tmux = {},
    requires = { { lua = "false", reason = "never" } },
    steps = { { see = "x" } },
  })
  eq({ res.status, res.skipped }, { "skip", "never" }, "a requirement that is not met")
  none_left("after the skip")

  pty_tmux.open, pty_term.open = real_tmux, real_open
  vim.fn.delete(root, "rf")
end
