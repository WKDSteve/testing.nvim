-- TESTS/testing/sheet_pty_term_spec.lua -- testing.sheet.pty_term: keys as terminal bytes, cells of a row, and a real
-- Neovim in a pseudo-terminal of this editor (ConPTY on Windows, forkpty elsewhere) read back through libvterm.
-- @cache-allow spawn time processes

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local term = require("testing.sheet.pty_term")

  -- 1. keys -> bytes -----------------------------------------------------------------------------------------------
  eq(term.key_chunks("ihello"), { "ihello" }, "plain text is sent as it is")
  eq(
    term.key_chunks("ia<Esc>dd"),
    { "ia\27", "dd" },
    "a lone <Esc> ends a chunk (the pause after it)"
  )
  eq(term.key_chunks("<CR><Tab><BS><Space><lt>"), { "\r\t\127 <" }, "named keys")
  eq(term.key_chunks("<C-w>l<C-a>"), { "\23l\1" }, "control letters")
  eq(
    term.key_chunks("<M-j><A-k>"),
    { "\27j\27k" },
    "alt is ESC before the key (one chunk: no lone <Esc>)"
  )
  eq(term.key_chunks("<Up><Down><Right><Left>"), { "\27[A\27[B\27[C\27[D" }, "arrows")
  eq(term.key_chunks("<C-Up><S-Tab><F1><F5><PageDown><S-F5>"), {
    "\27[1;5A\27[Z\27OP\27[15~\27[6~\27[15;2~",
  }, "modified and function keys (xterm)")
  eq(term.key_chunks("<C-[>x"), { "\27", "x" }, "<C-[> is an escape too")
  eq(term.key_chunks("a<b"), { "a<b" }, "a < that opens no key is text")
  local bad, err = term.key_chunks("<Nope>")
  ok(
    bad == nil and tostring(err):find("unknown key <Nope>", 1, true) ~= nil,
    "an unknown key is an error: " .. tostring(err)
  )
  bad, err = term.key_chunks("<Leader>f")
  ok(
    bad == nil and tostring(err):find("mapleader", 1, true) ~= nil,
    "<Leader> is refused: " .. tostring(err)
  )
  bad, err = term.key_chunks("<C-1>")
  ok(
    bad == nil and tostring(err):find("no byte", 1, true) ~= nil,
    "a control key without a byte is refused"
  )

  -- 2. cells of a row ----------------------------------------------------------------------------------------------
  local row = "ab\240\159\152\128x"
  eq(term.cell_of(row, 1), row, "cell 1 is the whole row")
  eq(term.cell_of(row, 3), "\240\159\152\128x", "the emoji starts at cell 3")
  eq(term.cell_of(row, 5), "x", "and takes two cells: x is at 5")
  local none, why = term.cell_of(row, 4)
  ok(
    none == nil and tostring(why):find("second half", 1, true) ~= nil,
    "cell 4 is inside the emoji: " .. tostring(why)
  )
  eq(term.cell_of(row, 9), "", "a cell past the text is blank")

  -- 2b. a bare line feed keeps the column (a program that turned the pty's own line ends off: tmux) ------------------
  if vim.fn.has("win32") == 0 then
    local lf = assert(term.open({
      argv = { "sh", "-c", [[stty -opost; printf '\033[1;11Hab\ncd\r\nef'; sleep 5]] },
      cols = 40,
      rows = 5,
    }))
    vim.wait(3000, function()
      return lf:shows("ef")
    end, 20)
    eq(
      vim.list_slice(lf:screen(), 1, 3),
      { (" "):rep(10) .. "ab", (" "):rep(12) .. "cd", "ef" },
      "LF moves down only, CR LF starts the next line"
    )
    lf:close()
  end

  -- 3. a real Neovim in a pseudo-terminal ---------------------------------------------------------------------------
  local t, oerr = term.open({
    argv = {
      vim.v.progpath,
      "--clean",
      "-n",
      "-i",
      "NONE",
      "--cmd",
      "set noruler laststatus=0 shortmess+=I",
    },
    cols = 50,
    rows = 10,
  })
  if not t then
    print("n/a  " .. tostring(oerr))
    return
  end
  local started = vim.wait(20000, function()
    return t:screen()[2] == "~"
  end, 20)
  ok(started, "the editor draws its screen in the terminal: " .. vim.inspect(t:screen()))
  ok(t.bytes > 0, "the program's bytes came through the pseudo-terminal, not past it")
  eq(#t:screen(), 10, "the screen has the rows of the terminal")
  ok(t:send_keys("ihello \240\159\152\128x<Esc>"), "keys are written")
  ok(t:wait_text("hello", 10000), "the typed text shows: " .. vim.inspect(t:screen()))
  ok(t:quiet(5000), "the program goes quiet")
  eq(t:screen()[1], "hello \240\159\152\128x", "the row as the terminal shows it")
  eq(t:cell(1, 7), "\240\159\152\128x", "the emoji at cell 7")
  eq(t:cell(1, 9), "x", "two cells wide: x at cell 9")
  ok(t:send_keys(":qa!<CR>"), "quit")
  ok(
    vim.wait(10000, function()
      return t.exited ~= nil
    end, 20),
    "the program ends"
  )
  t:close()
  t:close()
  ok(not t:send("x"), "a closed terminal takes no bytes")

  -- 4. larger than the grid of this (headless) editor -----------------------------------------------------------------
  local cols, lines = vim.o.columns, vim.o.lines
  local big = assert(term.open({
    argv = {
      vim.v.progpath,
      "--clean",
      "-n",
      "-i",
      "NONE",
      "--cmd",
      "set noruler laststatus=0 shortmess+=I",
    },
    cols = cols + 40,
    rows = lines + 16,
  }))
  ok(
    vim.wait(20000, function()
      return big:screen()[lines + 15] == "~"
    end, 20),
    "the last window row of a terminal larger than this editor's grid is drawn"
  )
  big:close()
  eq({ vim.o.columns, vim.o.lines }, { cols, lines }, "the grid of this editor is back as it was")
  -- a program that is not there is a failure with its name, never "no pseudo-terminal" (which a sheet takes as a skip)
  for _, job in ipairs({ -1, 0 }) do
    local said = term.start_error(job, "no-such-program-xyz")
    ok(
      not said:match("^no pseudo%-terminal") and said:find("no-such-program-xyz", 1, true) ~= nil,
      ("jobstart %d: the program named, no skip: %s"):format(job, said)
    )
  end
  -- close of a program that wrote nothing yet, where jobstart forks this editor: SIGKILL before jobstop, because a
  -- fork before its exec still has this editor's signal handlers and would pass the hangup's SIGHUP on to this editor
  do
    local real_kill, real_stop, forks = vim.uv.kill, vim.fn.jobstop, term.FORKS
    ---@param prepare? fun(tc: table) Runs between open and close.
    ---@param windows? boolean Close as on Windows, where nothing is forked.
    local function closed_by(prepare, windows)
      local tc = assert(
        term.open({ argv = { vim.v.progpath, "--clean", "-n", "-i", "NONE" }, cols = 40, rows = 8 })
      )
      if prepare then
        prepare(tc)
      end
      local calls = {}
      term.FORKS = not windows
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.uv.kill = function(pid, sig)
        calls[#calls + 1] = ("kill %s %s"):format(
          pid == tc.pid and "pid" or tostring(pid),
          tostring(sig)
        )
        -- the real signal: jobstop here would hang up the fork this case is about, and this editor with it; on
        -- Windows a program that is still starting does not answer it, and ends only 2 s later
        return real_kill(pid, sig)
      end
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.fn.jobstop = function(job)
        calls[#calls + 1] = "jobstop"
        return real_stop(job)
      end
      local okc, cerr = pcall(tc.close, tc)
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.uv.kill, vim.fn.jobstop, term.FORKS = real_kill, real_stop, forks
      ok(okc, "close runs: " .. tostring(cerr))
      ok(tc.exited ~= nil, ("the program ended (%d bytes)"):format(tc.bytes))
      return calls
    end
    eq(
      closed_by(),
      { "kill pid sigkill" },
      "a forked program that wrote nothing is killed, not hung up"
    )
    local function wrote(tc)
      ok(
        vim.wait(20000, function()
          return tc.bytes > 0
        end, 5),
        "the program writes to the terminal"
      )
    end
    eq(
      closed_by(wrote),
      { "jobstop" },
      "a program that wrote to the terminal is stopped by jobstop"
    )
    -- jobstop on Windows also ends strangers: every process whose parent pid is the program's
    eq(closed_by(wrote, true), { "kill pid sigkill" }, "on Windows never by jobstop")
    -- a program that does not answer the hangup is ended by Neovim 2 s later: close waits for that. Windows has the
    -- case above: the first bytes there are ConPTY's own, and the program is still starting
    if forks then
      local deaf = assert(term.open({
        argv = { "sh", "-c", 'trap "" HUP; echo up; while :; do sleep 1; done' },
        cols = 40,
        rows = 8,
      }))
      ok(deaf:wait_text("up", 20000), "the program that ignores a hangup runs")
      deaf:close()
      ok(deaf.exited ~= nil, "close waits for the end of a program that ignores the hangup")
    end
    -- the terminal echoes what is sent before the program runs: that byte does not show that the fork has exec'd
    eq(
      closed_by(function(tc)
        ok(tc:send("x"), "a byte is sent before the program wrote any")
        vim.wait(20000, function()
          return tc.bytes > 0
        end, 5)
      end),
      { "kill pid sigkill" },
      "a program is killed when the first byte may be the echo of what was sent"
    )
  end
  -- the standard handles are this process's again after open: stdout as a pipe still writes, in a process whose
  -- stdout is a pipe (as under a suite or CI), and a terminal that ended leaves no process behind
  do
    local here = debug.getinfo(1, "S").source:sub(2):gsub(string.char(92), "/")
    local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))
    local script = vim.fs.normalize(vim.fn.tempname()) .. "-pty-stdout.lua"
    local sf = assert(io.open(script, "wb"))
    sf:write(([[
package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
local term = require("testing.sheet.pty_term")
-- the Win32 standard handles themselves (io.stdout writes through the C runtime's descriptor, which they do not move)
local function handles()
  if not require("testing.platform").is_windows() then
    return "n/a"
  end
  local ffi = require("ffi")
  pcall(ffi.cdef, "void* GetStdHandle(unsigned long nStdHandle);")
  local r = {}
  for _, id in ipairs({ 4294967286, 4294967285, 4294967284 }) do
    r[#r + 1] = tostring(tonumber(ffi.cast("uintptr_t", ffi.C.GetStdHandle(id))))
  end
  return table.concat(r, ",")
end
local before = handles()
io.stdout:write("before\n")
io.stdout:flush()
local t = assert(term.open({ argv = { vim.v.progpath, "--clean", "-n", "-i", "NONE" }, cols = 40, rows = 8 }))
local pid = t.pid
local during = handles()
t:close()
io.stdout:write(("handles=%%s\n"):format(handles() == before and during == before and "same" or (before .. " / " .. during .. " / " .. handles())))
io.stdout:write("after\n")
io.stdout:flush()
io.stdout:write(("gone=%%s\n"):format(tostring(not (pid and vim.uv.kill(pid, 0) == 0))))
io.stdout:flush()
]]):format(repo, repo))
    sf:close()
    local r = vim
      .system(
        { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script },
        { text = true }
      )
      :wait(60000)
    vim.fn.delete(script)
    local out = (r.stdout or ""):gsub("\r", "")
    H.ok(
      out:find("before\nhandles=same\nafter\n", 1, true) ~= nil,
      "stdout as a pipe writes after a terminal: " .. out .. (r.stderr or "")
    )
    H.ok(
      out:find("gone=true", 1, true) ~= nil,
      "the program of a closed terminal has ended: " .. out
    )
  end
end
