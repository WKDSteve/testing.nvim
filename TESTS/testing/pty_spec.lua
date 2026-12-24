-- TESTS/testing/pty_spec.lua -- testing.pty (tier 2.5): the tmux calls it makes (a fake runner records them) and,
-- where tmux is usable, one real session whose screen and raw byte stream are read back.
-- @cache-allow time processes

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local pty = require("testing.pty")
  local windows = require("testing.platform").is_windows()

  -- 1. the argument vectors, with a fake runner ---------------------------------------------------------------------
  local calls = {}
  local lead = windows and { "wsl", "-d", "arch", "--exec", "tmux" } or { "tmux" }
  local function fake(argv)
    if argv[#lead] == "mktemp" then
      return { code = 0, stdout = "/tmp/testing-tmux-abc123\n", stderr = "" }
    end
    calls[#calls + 1] = argv
    return { code = 0, stdout = "tmux 3.7c\n", stderr = "" }
  end
  local opts = { distro = "arch", run = fake, cols = 80, rows = 24 }

  local available, version = pty.available(opts)
  ok(available, "available when tmux -V answers")
  eq(version, "tmux 3.7c", "... with its version")
  eq(
    calls[1],
    vim.list_extend(vim.deepcopy(lead), { "-V" }),
    "the probe is `tmux -V` behind the host prefix"
  )

  calls = {}
  local leave_before = #vim.api.nvim_get_autocmds({ event = "VimLeavePre" })
  local session = assert(pty.open({ "nvim", "it's" }, opts))
  eq(
    #vim.api.nvim_get_autocmds({ event = "VimLeavePre" }),
    leave_before + 1,
    "a server still open ends with this editor"
  )
  vim.list_extend(lead, { "-S", session.socket })
  for i, argv in ipairs(calls) do
    eq(vim.list_slice(argv, 1, #lead), lead, ("call %d names the socket of the session"):format(i))
  end
  eq(
    vim.list_slice(calls[1], #lead + 1, #lead + 2),
    { "-f", "/dev/null" },
    "the server reads no configuration of the user"
  )
  eq(calls[1][#lead + 3], "new-session", "a detached session is created first")
  local joined = table.concat(calls[1], " ")
  ok(joined:find("-x 80 -y 24", 1, true) ~= nil, "... with the asked size")
  local expected = "exec 'nvim' 'it'" .. string.char(92) .. "''s'"
  ok(joined:find(expected, 1, true) ~= nil, "... and every word of the command quoted")
  eq(calls[2][#lead + 1], "pipe-pane", "the recorder is attached before the program starts")
  eq(calls[3][#lead + 1], "send-keys", "... and only then released")

  calls = {}
  session:send({ "M-n" })
  eq(
    calls[1],
    vim.list_extend(vim.deepcopy(lead), { "send-keys", "-t", session.name, "M-n" }),
    "keys go through send-keys"
  )
  session:send({ "a b" }, true)
  eq(calls[2][#lead + 4], "-l", "literal text uses -l")

  -- close: the server goes; the recording is removed without a process on this machine (a spec's process guard
  -- would block an `rm` it was not told about), through WSL with rm
  calls = {}
  session:close()
  eq(calls[1], vim.list_extend(vim.deepcopy(lead), { "kill-server" }), "close ends its own server")
  if windows then
    eq(
      calls[2],
      { "wsl", "-d", "arch", "--exec", "rm", "-rf", session.dir },
      "close: rm through WSL"
    )
  else
    eq(#calls, 1, "close: no process for the recording on this machine")
    eq(vim.uv.fs_stat(session.dir), nil, "close removes the folder of the socket")
  end
  calls = {}
  session:close()
  eq(#calls, 0, "a second close does nothing")
  eq(
    #vim.api.nvim_get_autocmds({ event = "VimLeavePre" }),
    leave_before,
    "nothing is left to do when this editor leaves (the state guard of a suite reports an autocmd)"
  )

  -- raw() reads the recording in binary mode: a text-mode read folds CRLF into LF (on Windows)
  local binary
  local rec = assert(pty.open({ "x" }, {
    run = function(argv, _, bin)
      if vim.list_contains(argv, "mktemp") then
        return fake(vim.list_extend({}, { "wsl", "-d", "arch", "--exec", "mktemp" }))
      end
      binary = bin
      return { code = 0, stdout = "x", stderr = "" }
    end,
  }))
  rec:raw()
  eq(binary, true, "raw() asks for a binary read")

  -- a failing tmux is no session
  local broken = pty.open({ "x" }, {
    run = function()
      return { code = 1, stdout = "", stderr = "no server" }
    end,
  })
  eq(broken, nil, "a failing new-session returns no session")
  local bad = pty.available({
    run = function()
      return { code = 1, stdout = "", stderr = "" }
    end,
  })
  eq(bad, false, "tmux that fails is not available")

  -- 2. a real session, where tmux is usable ------------------------------------------------------------------------
  local real_ok = pty.available({})
  if not real_ok then
    print(
      "n/a  tmux is not usable here (WSL with tmux, or tmux on Linux): the real session is skipped"
    )
    return
  end
  local bs = string.char(92)
  local program = "printf 'hello "
    .. bs
    .. "033]1337;File=inline=1:QUJD"
    .. bs
    .. "007 world'; sleep 5"
  local s, err = pty.open({ "sh", "-c", program }, { cols = 60, rows = 10 })
  ok(s ~= nil, "a real session starts: " .. tostring(err))
  if not s then
    return
  end
  -- 30 s: a wait that ends as soon as the text is there; tmux in WSL under load took more than 8 s to show it
  local seen = s:wait_for("hello", 30000)
  ok(seen, "the program's text reaches the screen")
  ok(s:screen():find("world", 1, true) ~= nil, "... the whole line")
  -- the raw stream is read apart from the screen and may come later: wait for it too (red twice on 2026-11-22, a
  -- check in WSL2 beside one on Windows)
  ok(s:wait_for(" world", 30000, "raw"), "the line reaches the raw stream")
  ok(
    s:raw():find("\27]1337;File=inline=1:QUJD\7", 1, true) ~= nil,
    "the raw stream keeps the OSC-1337 sequence the screen drops"
  )
  s:close()

  -- a terminal turns the program's LF into CRLF; the raw stream must keep it byte for byte
  local crlf = assert(
    pty.open({ "sh", "-c", "printf 'one" .. bs .. "ntwo'; sleep 5" }, { cols = 60, rows = 10 })
  )
  ok(crlf:wait_for("two", 8000, "raw"), "the second line reaches the raw stream")
  ok(
    crlf:raw():find("one" .. string.char(13, 10) .. "two", 1, true) ~= nil,
    "the raw stream keeps CRLF"
  )
  crlf:close()

  -- 3. a server of its own, also where $TMUX names another one (a runner started inside tmux): the sessions of
  -- `testing.pty` ran on the user's server, beside the user's own
  if windows then
    print(
      "n/a  $TMUX of this process does not reach tmux in WSL: the case with another server is skipped"
    )
  else
    local other = assert(vim.uv.fs_mkdtemp(vim.fs.dirname(s.dir) .. "/testing-tmux-XXXXXX"))
    local function on_other(...)
      return vim
        .system({ "tmux", "-S", other .. "/s", "-f", "/dev/null", ... }, { text = true })
        :wait(15000)
    end
    eq(on_other("new-session", "-d", "-s", "user", "sleep 60").code, 0, "another server runs")
    local saved = vim.env.TMUX
    vim.env.TMUX = other .. "/s,1,0"
    local own, own_err = pty.open({
      "sh",
      "-c",
      "tmux display-message -p 'inner #{socket_path}'; sleep 60",
    }, { cols = 120, rows = 10 })
    local names = on_other("list-sessions", "-F", "#{session_name}").stdout
    local dir = own and own.dir
    if own then
      ok(own:wait_for("inner ", 30000), "tmux called in the session answers")
      ok(
        own:screen():find("inner " .. tostring(own.socket), 1, true) ~= nil,
        "... from the server of the session (fzf-tmux opens its pane there): " .. own:screen()
      )
      own:close()
    end
    vim.env.TMUX = saved
    local left = on_other("list-sessions", "-F", "#{session_name}").stdout
    on_other("kill-server")
    vim.fn.delete(other, "rf")
    ok(own ~= nil, "a session starts: " .. tostring(own_err))
    eq(names, "user\n", "the other server got no session")
    eq(left, "user\n", "close leaves the other server alone")
    ok(dir ~= nil and vim.uv.fs_stat(dir) == nil, "close removes the folder of the socket")
  end

  ok(select(
    2,
    pcall(function()
      return #s:raw()
    end)
  ) == 0, "close removes the recording")
end
