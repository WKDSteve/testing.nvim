-- TESTS/testing/sheet_pty_spec.lua -- engine "pty": the child editor of an rpc sheet seen and typed through a real
-- terminal (Neovim's TUI attached with --remote-ui inside a pseudo-terminal, read through libvterm). Keys go in as
-- terminal bytes, `see` and `cell` read the terminal, `lua`/`expect` are the rpc driver's in the same child, a screen
-- snapshot is the terminal's, and what a step gets wrong is said with the screen.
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
  local pty = require("testing.sheet.pty")
  local pty_term = require("testing.sheet.pty_term")
  local root = vim.fs.normalize(vim.fn.tempname()) .. "-pty"
  vim.fn.mkdir(root .. "/TESTS", "p")
  local f = assert(io.open(root .. "/TESTS/minimal_init.lua", "wb"))
  f:write(
    "vim.o.swapfile = false\nvim.o.laststatus = 0\nvim.o.ruler = false\nvim.o.shortmess = 'aoOtTIF'\n"
  )
  f:close()

  -- 1. what loads -------------------------------------------------------------------------------------------------
  local function load(t)
    return sheet.validate(vim.tbl_extend("keep", t, { id = "p.x", title = "x", engine = "pty" }))
  end
  ok(load({
    steps = { { keys = "ix" }, { see = "x" }, { cell = "x", row = 1, col = 1, timeout = 500 } },
  }) ~= nil, "a pty sheet loads")
  local _, err = load({ steps = { { cell = "x", row = 1 } } })
  has(err, "names its row and col", "a cell step without col is refused")
  _, err = load({ steps = { { see = "x", row = 1 } } })
  has(
    err,
    "row and col belong to a cell or stream step",
    "row outside a cell or stream step is refused"
  )
  _, err = load({ steps = { { see = "" } } })
  has(err, "must not be empty", "an empty see is refused")
  _, err = load({ steps = { { restart = true } } })
  has(err, "restart is not a step of a pty sheet", "restart is the rpc engine's")
  _, err = load({ engine = "rpc", steps = { { see = "x" } } })
  has(err, "see is not a step of a rpc sheet", "see is the pty engine's")
  ok(load({
    requires = { { lua = "true", reason = "r" } },
    files = { ["a.txt"] = "a" },
    steps = { { see = "x" } },
  }) ~= nil, "requires and files belong to a pty sheet as to an rpc one")

  -- 0. the terminal UI's environment: the allowlist and TERM, nothing of the sheet or the runner's secrets ----------
  local env = pty.tui_env(function(name)
    return ({ PATH = "/bin", GH_TOKEN = "secret", HOME = "", NVIM_LISTEN_ADDRESS = "x" })[name]
  end)
  eq(
    env,
    { PATH = "/bin", TERM = "xterm-256color" },
    "only allowlisted, non-empty variables and TERM"
  )

  -- every terminal a sheet opens, to see that none outlives it
  local opened = {}
  local real_open = pty_term.open
  pty_term.open = function(o)
    local t, e = real_open(o)
    if t then
      opened[#opened + 1] = t
      t.spec_server = o.argv[#o.argv]
      t.spec_cwd = o.cwd
      -- what the terminal had shown when the first key went in
      local real_send = t.send
      t.send = function(self, bytes)
        self.spec_before_keys = self.spec_before_keys or self.stream
        return real_send(self, bytes)
      end
    end
    return t, e
  end
  local spy = pty_term.open
  local own_servers = 0
  local function none_left(msg)
    eq(pty_term.open_count(), 0, msg .. ": no terminal left open")
    for _, t in ipairs(opened) do
      local alive = t.pid and vim.uv.kill(t.pid, 0) == 0
      ok(not alive, ("%s: the terminal UI (pid %s) has ended"):format(msg, tostring(t.pid)))
      -- a server the child started by a relative name in its run directory: gone with its sandbox
      if type(t.spec_server) == "string" and t.spec_server:sub(1, 2) == "./" then
        local sock = t.spec_cwd .. "/" .. t.spec_server:sub(3)
        ok(vim.uv.fs_stat(sock) == nil, ("%s: the child's socket %s is gone"):format(msg, sock))
        own_servers = own_servers + 1
      end
    end
    opened = {}
  end

  ---Run a sheet step by step.
  local function stepped(t)
    local s = assert(
      sheet.validate(
        vim.tbl_extend("keep", t, { engine = "pty", sizes = { { rows = 10, cols = 50 } } })
      )
    )
    s.path = root .. "/TESTS/sheets/" .. s.id .. ".sheet.lua"
    local session =
      session_mod.open(s, { root = root, ci = false, update = true, capture_screen = true })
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

  -- 2. a green run: keys through the terminal, the child sees them, the terminal shows them two cells wide -------------
  local answers, res = stepped({
    id = "p.green",
    title = "green",
    steps = {
      { keys = "ihello \240\159\152\128x<Esc>", note = "typed as terminal bytes", timeout = 5000 },
      {
        expect = [[vim.api.nvim_get_current_line() == "hello \240\159\152\128x"]],
        note = "the child read them",
      },
      { expect = [[vim.fn.mode() == "n"]], note = "the lone <Esc> was an escape, not an alt" },
      { see = "hello" },
      { cell = "\240\159\152\128x", row = 1, col = 7 },
      { cell = "x", row = 1, col = 9, note = "the emoji takes two cells" },
      {
        -- by its name: on 0.11 a remote UI on a terminal says `stdout_tty = false`, and no sheet got past the start
        expect = pty.ATTACHED .. " and vim.o.titlestring == '' and not vim.o.title",
        note = "a UI on a terminal is attached",
      },
      { screen = "typed" },
    },
  })
  if res.status == "skip" then
    print("n/a  " .. tostring(res.skipped))
    return
  end
  eq(res.status, "pass", "the sheet passes: " .. vim.inspect(res.failures))
  eq(#answers, 8, "every step ran")
  eq(answers[8].screen[1], "hello \240\159\152\128x", "the screen of a step is the terminal's")
  -- the snapshot file, as the screen step named it (`screen snapshot <rel> written (new): ...`)
  has(res.snapshots[1], "written", "the screen step wrote its snapshot")
  local rel = (res.snapshots[1] or ""):match("^screen snapshot (%S+)") or ""
  local snap = vim.fn.filereadable(rel) == 1 and rel or (root .. "/" .. rel)
  local fs = io.open(snap, "rb")
  local text = fs and fs:read("*a") or ""
  if fs then
    fs:close()
  end
  has(text, "hello \240\159\152\128x", "the snapshot holds the terminal's screen")
  ok(#opened == 1, "the sheet opened one terminal")
  -- the TUI is ready for keys before the first one: it has handled what the child sent it on attach (ttimeout,
  -- ttimeoutlen), else a trailing <Esc> is lost (the child read 9 of 10 keys); the child's mark went through it first
  if vim.fn.has("nvim-0.11") == 1 then
    has(
      opened[1] and opened[1].spec_before_keys,
      "testing-pty-ready-",
      "the TUI wrote the child's ready mark before the first key"
    )
  end
  none_left("after a green sheet")

  -- 2b. the keys of a mapping are read as one: `<leader>oi` with a space as the leader was "the child read 1 of 3 keys"
  -- and held the step for the whole timeout, though the mapping had run --------------------------------------------
  _, res = stepped({
    id = "p.mapping",
    title = "keys of mappings",
    steps = {
      {
        lua = [[vim.g.mapleader = " "
          vim.o.timeoutlen = 300
          _G.ran = {}
          for _, lhs in ipairs({ "<leader>oi", "g\195\188", "\195\188<F5>", "<C-x><C-x>", "<lt>x", "\196\128\226\130\172y" }) do
            vim.keymap.set("n", lhs, function() table.insert(_G.ran, lhs) end)
          end
          vim.keymap.set("n", "z<F48>", function() table.insert(_G.ran, "probe") end)]],
      },
      { keys = " oi", timeout = 2000, note = "<leader>oi" },
      { expect = [[vim.deep_equal(_G.ran, { "<leader>oi" }) and _G.testing_pty_keys == 3]] },
      {
        keys = "g\195\188\195\188<F5>",
        timeout = 2000,
        note = "characters of two bytes, a key with a name",
      },
      { expect = [[#_G.ran == 3 and _G.testing_pty_keys == 4]] },
      { keys = "<C-x><C-x><lt>x\196\128\226\130\172y", timeout = 2000 },
      { expect = [[#_G.ran == 6 and _G.testing_pty_keys == 7]] },
      { keys = "i o<Esc>", timeout = 2000, note = "no mapping: one call per key" },
      { expect = [[vim.api.nvim_get_current_line() == " o" and _G.testing_pty_keys == 4]] },
      { keys = " o", timeout = 2000, note = "a mapping that is not completed: its time runs out" },
      { expect = [[_G.testing_pty_keys == 2 and #_G.ran == 6]] },
      { keys = "<Esc> ox<Esc>", timeout = 2000, note = "or another key ends it" },
      { expect = [[_G.testing_pty_keys == 5 and #_G.ran == 6]] },
      { keys = " oi", timeout = 2000 },
      { expect = [[#_G.ran == 7]] },
      { send = " o", timeout = 2000, note = "the probe ends a mapping that waits for a key" },
      { expect = [[#_G.ran == 7]] },
      {
        lua = [[_G.before = { _G.testing_pty_keys, _G.testing_pty_probes }
          vim.api.nvim_feedkeys(vim.keycode("z<F48>"), "tx", false)]],
        note = "a mapping of the sheet that ends with the key of the probe",
      },
      {
        expect = [[_G.ran[8] == "probe" and _G.testing_pty_probe_ok ~= (_G.testing_pty_probes == _G.before[2])]],
        note = "runs, and the probe in it is counted",
      },
      { expect = [[_G.testing_pty_keys == _G.before[1] + (_G.testing_pty_probe_ok and 1 or 2)]] },
    },
  })
  eq(res.status, "pass", "mapped keys are counted one by one: " .. vim.inspect(res.failures))
  none_left("after the mappings")

  -- 3. failures say what the terminal shows ----------------------------------------------------------------------------
  answers, res = stepped({
    id = "p.cell",
    title = "cell",
    steps = {
      { keys = "iab\240\159\152\128x<Esc>" },
      { cell = "x", row = 1, col = 4, timeout = 300 },
    },
  })
  eq(res.status, "fail", "a wrong cell fails")
  has(
    answers[2].reason,
    "cell 4 is the second half",
    "... and says the cell is inside the wide character"
  )
  has(answers[2].reason, "ab\240\159\152\128x", "... with the screen")

  answers, res = stepped({
    id = "p.see",
    title = "see",
    steps = { { keys = "inothing<Esc>" }, { see = "something", timeout = 300 } },
  })
  eq(res.status, "fail", "a text the terminal does not show fails")
  has(
    answers[2].reason,
    'the terminal does not show "something" after 300 ms',
    "... with what it waited for"
  )

  answers, res = stepped({
    id = "p.errmsg",
    title = "errmsg",
    steps = { { keys = ":silent! NoSuchCommand<CR>" } },
  })
  eq(res.status, "fail", "keys that cause an error fail")
  has(answers[1].reason, "the keys caused an error: E492", "... with the error")

  -- a typed command that fails leaves the TUI at a hit-enter prompt (as in a terminal; an rpc sheet does not show it)
  answers, res = stepped({
    id = "p.prompt",
    title = "prompt",
    steps = { { keys = ":NoSuchCommand<CR>", timeout = 5000 } },
  })
  eq(res.status, "fail", "keys that end at a prompt fail")
  has(answers[1].reason, "hit-enter prompt", "... and name the prompt")

  answers, res = stepped({
    id = "p.badkey",
    title = "bad key",
    steps = { { keys = "<NoSuchKey>" } },
  })
  eq(res.status, "fail", "an unknown key fails the step")
  has(answers[1].reason, "unknown key <NoSuchKey>", "... and names it")
  none_left("after the failed sheets")

  -- 4. requires: a skip before the terminal starts ----------------------------------------------------------------------
  _, res = stepped({
    id = "p.requires",
    title = "requires",
    requires = {
      {
        lua = [[vim.fn.executable("no-such-program-xyz") == 1]],
        reason = "needs no-such-program-xyz",
      },
    },
    steps = { { see = "x" } },
  })
  eq(res.status, "skip", "a missing program is a skip")
  eq(res.skipped, "needs no-such-program-xyz", "... with the reason")

  -- 5. no pseudo-terminal, no --remote-ui, the workstation: a skip with its reason, never green ----------------------
  local skip_sheet =
    { id = "p.skip", title = "skip", steps = { { keys = "ix<Esc>" }, { see = "x" } } }
  pty_term.open = function()
    return nil, "no pseudo-terminal: none here"
  end
  _, res = stepped(skip_sheet)
  pty_term.open = spy
  eq(res.status, "skip", "no pseudo-terminal is a skip")
  has(tostring(res.skipped), "no pseudo-terminal: none here", "... with the reason")

  local real_check = pty.REMOTE_UI
  pty.REMOTE_UI = "false"
  _, res = stepped(skip_sheet)
  pty.REMOTE_UI = real_check
  eq(res.status, "skip", "a Neovim without --remote-ui is a skip")
  has(tostring(res.skipped), "no --remote-ui", "... with the reason")

  local machine = require("testing.machine")
  local real_getenv = machine.getenv
  machine.getenv = function(name)
    return name == "NVIM_MACHINE_ROLE" and "workstation" or real_getenv(name)
  end
  _, res = stepped(skip_sheet)
  machine.getenv = real_getenv
  eq(res.status, "skip", "the workstation is a skip")
  has(tostring(res.skipped), "workstation", "... with the reason")
  none_left("after the skips")

  -- 6. a child without a server of its own (POSIX: a sandbox path too long for a socket) starts one by a relative
  -- name in its run directory; the terminal UI reaches it, and the socket goes with the sandbox -----------------------
  if require("testing.platform").is_windows() then
    print("n/a  a relative server name is a POSIX socket (a named pipe has none)")
  else
    local real_server = pty.SERVER
    pty.SERVER = real_server:gsub("if vim%.v%.servername ~= '' then", "if false then")
    ok(pty.SERVER ~= real_server, "the fallback is forced")
    _, res = stepped({
      id = "p.relative",
      title = "relative server",
      steps = { { keys = "irelative<Esc>" }, { see = "relative" } },
    })
    pty.SERVER = real_server
    eq(res.status, "pass", "a relative server name works: " .. vim.inspect(res.failures))
    has(
      tostring(opened[1] and opened[1].spec_server),
      "./testing-pty.sock",
      "... by its short name"
    )
    none_left("after a relative server")
  end
  print(("note: %d servers by a relative name checked"):format(own_servers))
  pty_term.open = real_open
  vim.fn.delete(root, "rf")
end
