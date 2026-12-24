---@module 'testing.sheet.pty'
-- @cache-env CI
---@brief Engine "pty" of a test sheet: the child editor of an rpc sheet, seen and typed through a real terminal.
---@description
--- Per size the rpc driver starts the child as for an rpc sheet (sandbox, minit, `requires`, `files`, `setup`). Then
--- Neovim's own terminal UI attaches to it from inside a pseudo-terminal of the same size (`nvim --remote-ui --server
--- <v:servername>`, `testing.sheet.pty_term`): what the child draws goes through the real TUI as terminal bytes into
--- libvterm, and keys go the other way, as the bytes a terminal sends, through the TUI's own key parser.
---
--- The server is the one every child opens anyway (a socket in the private `XDG_RUNTIME_DIR` of its sandbox, a named
--- pipe on Windows): no `--listen`, nothing reachable that an rpc sheet does not have. The TUI process gets an
--- allowlist of the environment (`M.TUI_ENV`), as a child does, never the runner's whole environment.
---
--- Steps of their own: `keys` (written into the terminal; done when the child has no input left and the terminal is
--- quiet), `screen` (the snapshot is the terminal's screen), `see` (wait until the terminal shows a text), `cell`
--- (the text at a cell of a row: a wide character takes two), `send` (raw bytes, as a terminal protocol sends them)
--- and `stream` (a byte sequence in what the program wrote, such as an image of the kitty graphics protocol). Every
--- other step (`lua`, `wait`, `expect`, ...) is the rpc driver's, in the same child.
---
--- Where this system gives no pseudo-terminal, or the child's Neovim has no `--remote-ui` (before 0.9), the size is a
--- skip with the reason, never green. On the workstation (`NVIM_MACHINE_ROLE`, also with `TESTING_ALLOW_WORKSTATION`)
--- the engine starts nothing and skips: it sets the process's standard handles through FFI and starts a terminal.

local M = {}

---How long the terminal UI may take to attach to the child (ms).
M.ATTACH_TIMEOUT_MS = 30000

---In the child: a UI on a terminal is attached (the TUI of the pseudo-terminal; the rpc driver's UI is none). Known by
---the name of its terminal, which the rpc driver's has not: a `--remote-ui` of Neovim 0.11 says `stdout_tty = false`
---on a terminal too (0.12 says true).
M.ATTACHED = "(function() for _, ui in ipairs(vim.api.nvim_list_uis()) do "
  .. "if ui.stdout_tty or (ui.term_name or '') ~= '' then return true end end return false end)()"

---In the child: write a mark through the terminal UI (`nvim_ui_send`, 0.12): it reaches the terminal only after the TUI
---has handled what the child sent it on attach, among it `ttimeout` and `ttimeoutlen`. Keys the TUI reads before
---that lose a trailing lone `<Esc>`: without the options it waits for the next byte, and later drops the escape (seen
---under load, where the TUI was seconds late, and every time with keys written before it attached). `%s` is the mark.
M.READY = "if vim.api.nvim_ui_send == nil then error('testing-pty-no-ui-send', 0) end "
  .. "vim.api.nvim_ui_send('\\27]5379;%s\\27\\\\')"

---As `M.READY`, inside tmux: the title of the pane, which tmux hands to its terminal until the sheet begins
---(`testing.sheet.pty_tmux`, `Tmux:ready`); any OSC it does not know it drops.
M.READY_TMUX = "if vim.api.nvim_ui_send == nil then error('testing-pty-no-ui-send', 0) end "
  .. "vim.api.nvim_ui_send('\\27]2;%s\\27\\\\')"

---As `M.READY` for a child without `nvim_ui_send` (Neovim 0.11): the TUI writes the title of its terminal in the order
---of what the child sends it, so the title carries the mark. `M.READY_TITLE_BACK` puts the options back.
M.READY_TITLE = "local ei = vim.o.eventignore vim.o.eventignore = 'all' "
  .. "_G.testing_pty_title = { vim.o.title, vim.o.titlestring } "
  .. "vim.o.titlestring = '%s' vim.o.title = true vim.o.eventignore = ei vim.cmd('redraw')"
M.READY_TITLE_BACK = "local ei = vim.o.eventignore vim.o.eventignore = 'all' "
  .. "vim.o.title, vim.o.titlestring = unpack(_G.testing_pty_title) "
  .. "_G.testing_pty_title = nil vim.o.eventignore = ei"

---The probe a `send` step writes after its bytes: `<C-S-F12>` as xterm sends it, which the TUI reads as `<F48>`. The
---child counts it and drops it (`M.COUNT_KEYS`), so no mapping of the sheet sees it; once it is counted, the TUI has
---passed on every byte before it. Without it the step went on when the child had nothing left to read and the terminal
---was quiet, which under load was before the TUI had passed the bytes on at all.
M.PROBE = "\27[24;6~"

---In the child: count the keys read from a UI (`typed` is empty for the keys a mapping gives), and the probes of `send`
---steps apart, dropped (`on_key` drops a key for which it returns "", Neovim 0.11; `testing_pty_probe_ok` says so).
---The keys of a mapping come as one call with all of them in `typed` (`<Space>oi`), those of a mapping that was not
---completed one by one: so the keys in `typed` are counted, not the calls. The unit is the sender's
---(`testing.sheet.pty_term`, `key_chunks`): one per `<...>` of the notation and per character, not per byte. A probe
---at the end of a mapping of the sheet is counted, and the mapping keeps it.
M.COUNT_KEYS = [[
_G.testing_pty_keys = 0
_G.testing_pty_probes = 0
_G.testing_pty_probe_ok = vim.fn.has('nvim-0.11') == 1
local probe_ok = _G.testing_pty_probe_ok
_G.testing_pty_count = function(typed)
  local names = vim.fn.keytrans(typed)
  local probe = names:match('<F48>$') or names:match('<C%-S%-F12>$')
  -- keytrans writes a typed '<' as <lt>; '>' is the one key whose name holds one (<C->>)
  local rest, named = names:gsub('<[^<>]*%->>', '')
  local more
  rest, more = rest:gsub('<[^<>]+>', '')
  local _, characters = rest:gsub('[^\128-\191]', '')
  return named + more + characters, probe, names
end
vim.on_key(function(_, typed)
  if typed ~= nil and typed ~= "" then
    local keys, probe, names = _G.testing_pty_count(typed)
    if probe_ok and probe then
      _G.testing_pty_probes = _G.testing_pty_probes + 1
      if names == probe then
        return ''
      end
      keys = keys - 1
    end
    _G.testing_pty_keys = _G.testing_pty_keys + keys
  end
end, vim.api.nvim_create_namespace("testing.sheet.pty"))
]]

---In the child: where the terminal UI finds its server, as `<cwd>|<address>` (`cwd` empty: the address is absolute).
---A child that has a server gives its address. One without (on POSIX the run directory of a sandbox can be longer
---than a socket path may be, then Neovim starts none) starts one with a RELATIVE name in its own run directory (the
---process changes into it for the moment of the start): the socket lies in the sandbox, private and removed with it,
---and the terminal UI, started in that directory, reaches it by the same short name. Nothing goes outside the sandbox.
M.SERVER = [[(function()
  if vim.v.servername ~= '' then
    return '|' .. vim.v.servername
  end
  local run = vim.fn.stdpath('run')
  vim.fn.mkdir(run, 'p')
  local back = vim.uv.cwd()
  vim.uv.chdir(run)
  local ok, addr = pcall(vim.fn.serverstart, './testing-pty.sock')
  vim.uv.chdir(back)
  if not ok then
    error(addr, 0)
  end
  return run .. '|' .. addr
end)()]]

---In the child: its Neovim has `--remote-ui` (0.9 and later). A spec replaces it.
M.REMOTE_UI = "vim.fn.has('nvim-0.9') == 1"

---After the last key, at least this long before the keys count as read (ms): the TUI waits `ttimeoutlen` on an escape.
M.KEYS_SETTLE_MS = 150

---The variables of this process the terminal UI gets (what it needs to start and to find its runtime); with them
---`TERM`, nothing else.
M.TUI_ENV = {
  "PATH",
  "SystemRoot",
  "SYSTEMROOT",
  "windir",
  "ComSpec",
  "HOME",
  "USERPROFILE",
  "TEMP",
  "TMP",
  "TMPDIR",
  "LANG",
  "LC_ALL",
  "LC_CTYPE",
  "VIMRUNTIME",
}

---The environment of the terminal UI: `M.TUI_ENV` from this process, `TERM` an xterm (the terminal is libvterm; a
---CI service sets no TERM, and a dumb one would draw nothing).
---@param getenv? fun(name: string): string|nil Replaced by a spec (default `vim.uv.os_getenv`).
---@return table<string, string>
function M.tui_env(getenv)
  getenv = getenv or vim.uv.os_getenv
  local env = {}
  for _, name in ipairs(M.TUI_ENV) do
    local v = getenv(name)
    if v and v ~= "" then
      env[name] = v
    end
  end
  env.TERM = "xterm-256color"
  return env
end

---@param shown any
---@return string
local function text_of(shown)
  return type(shown) == "string" and ("%q"):format(shown) or vim.inspect(shown)
end

---The screen as lines for a failure: the rows that are not blank, numbered.
---@param lines string[]
---@return string
function M.screen_text(lines)
  local out = {}
  for i, l in ipairs(lines) do
    if l ~= "" then
      out[#out + 1] = ("  %2d|%s"):format(i, l)
    end
  end
  return #out > 0 and ("\n" .. table.concat(out, "\n")) or " (the screen is blank)"
end

---@param s Testing.Sheet
---@param opts table As `testing.sheet.run`.
---@param ctx Testing.Sheet.DriverContext
---@return table driver
function M.driver(s, opts, ctx)
  local sheet = require("testing.sheet")
  local pty_term = require("testing.sheet.pty_term")
  local pty_tmux = require("testing.sheet.pty_tmux")
  -- the rpc driver's options are a copy: the child of a sheet in tmux gets the variables of its server (`child_env`)
  local inner_opts = vim.tbl_extend("force", {}, opts)
  local inner = require("testing.sheet.driver_rpc").new(s, inner_opts, ctx)
  local D = {}
  local term ---@type Testing.Sheet.PtyTerm|nil
  local tmux ---@type Testing.Sheet.PtyTmux|nil
  -- where in the terminal's output the last `keys` or `send` step began: a `stream` step searches from there
  local mark = 0
  -- probes of `send` steps written to the current terminal, and whether its child counts them (0.11)
  local probes, probe_ok = 0, false
  local size

  -- the child is asked through steps of the rpc driver (its stdio channel): this process opens no socket of its own,
  -- which the guard of a suite would count as network
  ---@param step table
  ---@return string|nil why
  local function child_step(step)
    local out = inner.run(step)
    return out.raised or out.reason
  end

  ---A value of the child as text: it comes back as the text of an error (a step returns no value).
  ---@param expr string A Lua expression in the child.
  ---@return string|nil value
  ---@return string|nil err
  local function child_value(expr)
    local said = child_step({
      lua = ("error('testing-pty-value=' .. tostring(%s), 0)"):format(expr),
    }) or ""
    local v = said:match("testing%-pty%-value=([^\n]*)")
    if not v then
      return nil, said
    end
    return v
  end

  local function close_term()
    if term then
      term:close()
      term = nil
    end
    if tmux then
      tmux:close()
      tmux = nil
    end
  end

  ---Close the terminal and the child of this size (a server socket of the child goes with its sandbox).
  local function release()
    close_term()
    inner.close_size()
  end

  ---@param new_size { rows: integer, cols: integer }
  ---@return { failure?: string, skip?: string }|nil
  function D.open_size(new_size)
    size = new_size
    local tag = ("%dx%d"):format(size.cols, size.rows)
    if require("testing.machine").is_workstation() ~= false then
      return {
        skip = "the pty engine does not run on the workstation (or NVIM_MACHINE_ROLE is not set right)",
      }
    end
    if s.tmux then
      local missing = pty_tmux.missing()
      if missing then
        return { skip = missing }
      end
      -- before the child: a plugin that looks for tmux while it loads finds this one
      local tm, terr = pty_tmux.open({
        cols = size.cols,
        rows = size.rows,
        allow_passthrough = s.tmux.allow_passthrough == true,
        env = M.tui_env(),
      })
      if not tm then
        return { failure = ("%s: %s"):format(tag, tostring(terr)) }
      end
      tmux = tm
      inner_opts.child_env = tm.vars
    end
    local answer = inner.open_size(size)
    if answer then
      close_term()
      return answer
    end
    if child_value(M.REMOTE_UI) ~= "true" then
      release()
      return { skip = "the child's Neovim has no --remote-ui (needs 0.9 or later)" }
    end
    -- the server the child opened itself; an embedded child on Linux may have none yet, then one in its own run
    -- directory (`XDG_RUNTIME_DIR` of the sandbox, private), never a `--listen` of the runner
    local server, aerr = child_value(M.SERVER)
    local tui_cwd, addr = (server or ""):match("^([^|]*)|(.+)$")
    if not addr then
      release()
      return {
        failure = ("%s: the child has no server for the terminal UI: %s"):format(
          tag,
          tostring(aerr)
        ),
      }
    end
    local argv = { opts.nvim or vim.v.progpath, "--remote-ui", "--server", addr }
    local tui_dir = (tui_cwd ~= "" and tui_cwd) or ctx.root
    if tmux then
      tmux.cwd = tui_dir
      local terr = tmux:run(argv)
      if terr then
        release()
        return { failure = ("%s: %s"):format(tag, terr) }
      end
      argv = tmux:attach()
    end
    local t, err = pty_term.open({
      argv = argv,
      cols = size.cols,
      rows = size.rows,
      env = M.tui_env(),
      clear_env = true,
      cwd = tui_dir,
    })
    if not t then
      release()
      if tostring(err):match("^no pseudo%-terminal") then
        return { skip = err }
      end
      return { failure = ("%s: the terminal did not start: %s"):format(tag, tostring(err)) }
    end
    term = t
    mark = 0
    -- attached: the child lists a UI on a terminal
    local why = child_step({ wait = M.ATTACHED, timeout = M.ATTACH_TIMEOUT_MS })
    if why then
      local screen = term:screen()
      release()
      return {
        failure = ("%s: the terminal UI did not attach to the child: %s%s"):format(
          tag,
          why,
          M.screen_text(screen)
        ),
      }
    end
    -- the child counts the keys it reads (typed ones: a mapping's keys are not counted again)
    local counting = child_step({ lua = M.COUNT_KEYS })
    probes = 0
    probe_ok = child_value("_G.testing_pty_probe_ok") == "true"
    if counting then
      release()
      return { failure = ("%s: the child does not count its keys: %s"):format(tag, counting) }
    end
    -- the TUI has the child's options before the first key (`M.READY`, for 0.11 `M.READY_TITLE`)
    local ready = ("testing-pty-ready-%d-%d"):format(vim.fn.getpid(), vim.uv.hrtime() % 1e9)
    local sent = child_step({ lua = (tmux and M.READY_TMUX or M.READY):format(ready) })
    local by_title = sent ~= nil and sent:find("testing-pty-no-ui-send", 1, true) ~= nil
    if by_title then
      sent = child_step({ lua = M.READY_TITLE:format(ready) })
    end
    if sent then
      release()
      return { failure = ("%s: the terminal UI could not be reached: %s"):format(tag, sent) }
    end
    local seen = vim.wait(M.ATTACH_TIMEOUT_MS, function()
      return t.stream:find(ready, 1, true) ~= nil or t.exited ~= nil or ctx.cancelled()
    end, 10)
    if not seen or not t.stream:find(ready, 1, true) then
      local screen = t:screen()
      release()
      return {
        failure = ("%s: the terminal UI did not get ready for keys in %d ms%s"):format(
          tag,
          M.ATTACH_TIMEOUT_MS,
          M.screen_text(screen)
        ),
      }
    end
    if by_title then
      sent = child_step({ lua = M.READY_TITLE_BACK })
      if sent then
        release()
        return { failure = ("%s: the title was not put back: %s"):format(tag, sent) }
      end
    end
    if tmux then
      local terr = tmux:ready()
      if terr then
        release()
        return { failure = ("%s: %s"):format(tag, terr) }
      end
    end
    term:quiet(5000)
    return nil
  end

  ---Wait until the child has nothing left to read and the terminal is quiet: what was written is drawn.
  ---@param timeout integer
  ---@param what string `keys` or `bytes`, for the message.
  ---@return string|nil reason
  local function drawn(timeout, what)
    local t = assert(term)
    local deadline = vim.uv.hrtime() + timeout * 1e6
    vim.wait(M.KEYS_SETTLE_MS)
    while true do
      local left = child_step({ wait = "vim.fn.getchar(1) == 0", timeout = timeout })
      if left then
        return ("the %s were not read: %s"):format(what, left)
      end
      if t:quiet(math.max(1, math.floor((deadline - vim.uv.hrtime()) / 1e6))) then
        -- quiet, and still nothing left (output that went on may have been the input still being read)
        if not child_step({ expect = "vim.fn.getchar(1) == 0" }) then
          return nil
        end
      end
      if ctx.cancelled() then
        return "aborted"
      end
      if vim.uv.hrtime() >= deadline then
        return ("the %s were not read in %d ms"):format(what, timeout)
      end
    end
  end

  ---@param step Testing.Sheet.Step
  ---@return string|nil reason
  local function keys(step)
    local t = assert(term)
    mark = t.bytes
    local timeout = step.timeout or require("testing.sheet.driver_rpc").KEYS_TIMEOUT_MS
    local cleared = child_step({ lua = "vim.v.errmsg = '' _G.testing_pty_keys = 0" })
    if cleared then
      return cleared
    end
    local sent, err, n_keys = t:send_keys(step.keys)
    if not sent then
      return err
    end
    -- the terminal hands keys on later than it takes them: done only when the child has read every one of them
    local read =
      child_step({ wait = ("_G.testing_pty_keys >= %d"):format(n_keys or 0), timeout = timeout })
    if read and read:find("prompt", 1, true) then
      -- the child stopped at a prompt (an error message of the keys, `confirm()`): the rpc driver says which and how
      -- to answer it
      return read
    end
    if read then
      return ("the child read %s of %d keys in %d ms (%s)"):format(
        child_value("_G.testing_pty_keys") or "?",
        n_keys or 0,
        timeout,
        read
      )
    end
    local unread = drawn(timeout, "keys")
    if unread then
      return unread
    end
    if not step.ignore_errmsg then
      return child_step({
        lua = "if vim.v.errmsg ~= '' then error('the keys caused an error: ' .. vim.v.errmsg, 0) end",
      })
    end
    return nil
  end

  ---Raw bytes into the terminal (`send`): what a terminal's own protocol sends (`CSI u` of the kitty keyboard
  ---protocol, `CSI 27;m;k~` of modifyOtherKeys), which no Vim notation names. Done as `keys` is, without a count:
  ---nothing left to read in the child and the terminal quiet.
  ---@param step Testing.Sheet.Step
  ---@return string|nil reason
  local function send(step)
    local t = assert(term)
    local bytes, err = require("testing.sheet.pty_term").unescape(step.send)
    if not bytes then
      return err
    end
    local cleared = child_step({ lua = "vim.v.errmsg = ''" })
    if cleared then
      return cleared
    end
    mark = t.bytes
    if not t:send(bytes) then
      return "the program in the terminal has ended"
    end
    local timeout = step.timeout or require("testing.sheet.driver_rpc").KEYS_TIMEOUT_MS
    -- the TUI has passed the bytes on once the probe behind them reached the child (`M.PROBE`)
    if probe_ok then
      if bytes:sub(-1) == "\27" then
        -- a lone escape at the end: the probe right behind it would read as the rest of a sequence
        vim.wait(require("testing.sheet.pty_term").ESC_GAP_MS)
      end
      probes = probes + 1
      if not t:send(M.PROBE) then
        return "the program in the terminal has ended"
      end
      local passed =
        child_step({ wait = ("_G.testing_pty_probes >= %d"):format(probes), timeout = timeout })
      if passed then
        return ("the terminal UI did not pass the bytes on in %d ms (%s)"):format(timeout, passed)
      end
    end
    local unread = drawn(timeout, "bytes")
    if unread then
      return unread
    end
    if not step.ignore_errmsg then
      return child_step({
        lua = "if vim.v.errmsg ~= '' then error('the bytes caused an error: ' .. vim.v.errmsg, 0) end",
      })
    end
    return nil
  end

  ---A `stream` step this system cannot see: ConPTY (Windows) renders the output and passes on what it knows (text,
  ---cursor moves, OSC), but drops APC (`\e_`, the kitty graphics protocol) and DCS (`\eP`: sixel, tmux passthrough)
  ---sequences. Such a step is a skip there, never a pass of an absent sequence.
  ---@param needle string
  ---@return string|nil why
  local function unseen(needle)
    if not require("testing.platform").is_windows() then
      return nil
    end
    if needle:find("\27_", 1, true) or needle:find("\27P", 1, true) then
      return "ConPTY (Windows) drops APC and DCS sequences (images of the kitty graphics protocol, sixel, tmux "
        .. "passthrough): the stream carries them on Linux and macOS"
    end
    return nil
  end

  ---A byte sequence in what the program wrote since the last `keys` or `send` step began (`stream`): an escape
  ---sequence a screen does not show (APC `_G` of the kitty graphics protocol, a sixel, an OSC). `row`/`col` require
  ---the cell it belongs to (`Term:cell_of_sequence`: the cursor move around it). `absent = true`: the sequence does
  ---not come within `timeout`.
  ---@param step Testing.Sheet.Step
  ---@return string|nil reason
  local function stream(step)
    local t = assert(term)
    local pt = require("testing.sheet.pty_term")
    local needle, err = pt.unescape(step.stream)
    if not needle then
      return err
    end
    local timeout = step.timeout or sheet.DEFAULT_WAIT_MS
    local shown = pt.escape(needle)
    if step.absent then
      -- the whole time: output of the step before may still be on its way when the terminal looks quiet
      local at
      vim.wait(timeout, function()
        at = t:stream_find(needle, mark)
        return at ~= nil or ctx.cancelled()
      end, 20)
      if at then
        return ("the stream carries %s at byte %d, though absent"):format(shown, at)
      end
      return nil
    end
    local at
    vim.wait(timeout, function()
      at = t:stream_find(needle, mark)
      return at ~= nil or ctx.cancelled()
    end, 20)
    if ctx.cancelled() then
      return "aborted"
    end
    if not at then
      local tail = t.stream:sub(-200)
      return ("the stream did not carry %s in %d ms (%d bytes since the last keys or send; the last of them: %s)"):format(
        shown,
        timeout,
        t.bytes - mark,
        pt.escape(tail)
      )
    end
    if step.row or step.col then
      local row, col = t:cell_of_sequence(at, #needle)
      if row ~= (step.row or row) or col ~= (step.col or col) then
        return ("the stream carries %s at byte %d, but for the cell at %s, not at row %s, col %s"):format(
          shown,
          at,
          row and ("row %d, col %d"):format(row, col) or "no cell (no cursor move in the stream)",
          tostring(step.row or "any"),
          tostring(step.col or "any")
        )
      end
    end
    return nil
  end

  ---Poll `probe` until it gives no reason, at most `timeout` ms; the last reason when it never did.
  ---@param timeout integer
  ---@param probe fun(): string|nil
  ---@return string|nil
  local function until_ok(timeout, probe)
    local t = assert(term)
    local deadline = vim.uv.hrtime() + timeout * 1e6
    while true do
      local why = probe()
      if not why then
        return nil
      end
      if ctx.cancelled() then
        return "aborted"
      end
      if vim.uv.hrtime() >= deadline then
        return ("%s after %d ms%s"):format(why, timeout, M.screen_text(t:screen()))
      end
      vim.wait(20)
    end
  end

  ---@param step Testing.Sheet.Step
  ---@return { reason?: string, raised?: string, screen?: string[], shot?: string, skip?: string, measure?: Testing.Sheet.Measure }
  function D.run(step)
    local t = term
    if not t then
      return { raised = "the terminal of this size is not open" }
    end
    local own = step.keys or step.send or step.stream or step.see or step.cell or step.screen
    if not own then
      return inner.run(step)
    end
    if step.stream then
      local needle = require("testing.sheet.pty_term").unescape(step.stream)
      local skip = needle and unseen(needle)
      if skip then
        return { skip = skip }
      end
    end
    local ok, why = pcall(function()
      if step.keys then
        return keys(step)
      elseif step.send then
        return send(step)
      elseif step.stream then
        return stream(step)
      elseif step.see then
        return until_ok(step.timeout or sheet.DEFAULT_WAIT_MS, function()
          return not t:shows(step.see)
              and ("the terminal does not show %s"):format(text_of(step.see))
            or nil
        end)
      elseif step.cell then
        return until_ok(step.timeout or sheet.DEFAULT_WAIT_MS, function()
          local got, err = t:cell(step.row, step.col)
          if got and got:sub(1, #step.cell) == step.cell then
            return nil
          end
          return ("row %d, cell %d: %s"):format(
            step.row,
            step.col,
            err or ("shows %s, not %s"):format(text_of(got), text_of(step.cell))
          )
        end)
      end
      local name = ("%s.%dx%d"):format(step.screen, size.cols, size.rows)
      local res = require("testing.screen").compare(name, {
        size = { rows = size.rows, cols = size.cols },
        lines = t:screen(),
      }, {
        root = ctx.root,
        file = s.path,
        masks = step.masks,
        cursor = false,
        update = opts.update,
        ci = opts.ci,
      })
      ctx.snapshots[#ctx.snapshots + 1] = res.message
      return not res.ok and res.message or nil
    end)
    local out = {}
    if not ok then
      out.raised = tostring(why)
    elseif why then
      out.reason = why
    end
    if opts.capture_screen and not out.raised then
      out.screen = t:screen()
    end
    return out
  end

  function D.blocked()
    return inner.blocked and inner.blocked() or nil
  end

  function D.prevented()
    return inner.prevented()
  end

  function D.close_size()
    release()
  end

  function D.close()
    close_term()
    inner.close()
  end

  return D
end

return M
