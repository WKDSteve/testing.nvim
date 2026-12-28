---@module 'testing.sheet.pty_term'
---@brief A program in a real pseudo-terminal of this editor, its screen read through libvterm.
---@description
--- The terminal of the `pty` engine of a test sheet. `open` starts a program in a pseudo-terminal of the asked size
--- (`jobstart(..., { pty = true })`: ConPTY on Windows, forkpty on Linux and macOS; no tmux, no WSL) and feeds every
--- byte it writes into a terminal buffer of this editor (`nvim_open_term`, libvterm). The screen is that buffer's
--- text; the replies of the terminal (device attributes, cursor position) go back to the program, as a terminal
--- emulator's would.
---
---   local t = assert(require("testing.sheet.pty_term").open({ argv = { "nvim", "--clean" }, cols = 80, rows = 24 }))
---   t:send_keys("ihello<Esc>")       -- Vim notation, written as the bytes a terminal sends
---   t:wait_text("hello", 5000)
---   t:cell(1, 1)                     -- the text from row 1, cell 1 on
---   t:close()
---
--- Windows: a ConPTY child inherits the standard handles of the process that starts it when they are pipes or files
--- (as under a suite, a CI service or Git Bash) and writes past the pseudo-terminal. `open` sets this process's own
--- standard handles to NULL for the moment of the start (LuaJIT FFI, `SetStdHandle`) and puts them back at once.

local M = {}

---How long the program may stay silent before `quiet` counts the screen as steady (ms).
M.QUIET_MS = 150

---The pause after a lone `<Esc>` before the next key (ms): a terminal program reads an escape followed at once by a
---letter as `<M-letter>` (Neovim waits `ttimeoutlen`, 50 ms by default).
M.ESC_GAP_MS = 120

-- ---------------------------------------------------------------------------------------------------------------------
-- keys: Vim notation -> terminal bytes
-- ---------------------------------------------------------------------------------------------------------------------

local ESC = "\27"

---Keys without a modifier.
local NAMED = {
  cr = "\r",
  enter = "\r",
  ["return"] = "\r",
  nl = "\n",
  esc = ESC,
  tab = "\t",
  bs = "\127",
  backspace = "\127",
  space = " ",
  lt = "<",
  bar = "|",
  bslash = string.char(92),
  nul = "\0",
}

---Keys a terminal sends as a CSI or SS3 sequence: { final, number } (number for `CSI n ~`).
local SPECIAL = {
  up = { "A" },
  down = { "B" },
  right = { "C" },
  left = { "D" },
  home = { "H" },
  ["end"] = { "F" },
  insert = { "~", 2 },
  del = { "~", 3 },
  delete = { "~", 3 },
  pageup = { "~", 5 },
  pagedown = { "~", 6 },
  f1 = { "P", nil, true },
  f2 = { "Q", nil, true },
  f3 = { "R", nil, true },
  f4 = { "S", nil, true },
  f5 = { "~", 15 },
  f6 = { "~", 17 },
  f7 = { "~", 18 },
  f8 = { "~", 19 },
  f9 = { "~", 20 },
  f10 = { "~", 21 },
  f11 = { "~", 23 },
  f12 = { "~", 24 },
}

---The bytes of a special key with the xterm modifier parameter (`1 + shift + 2*alt + 4*ctrl`; 1 = none).
---@param spec table
---@param mod integer
---@return string
local function special_bytes(spec, mod)
  local final, number, ss3 = spec[1], spec[2], spec[3]
  if final == "~" then
    return mod > 1 and ("%s[%d;%d~"):format(ESC, number, mod) or ("%s[%d~"):format(ESC, number)
  end
  if mod > 1 then
    return ("%s[1;%d%s"):format(ESC, mod, final)
  end
  return (ss3 and (ESC .. "O") or (ESC .. "[")) .. final
end

---The bytes of a control character: `<C-a>` .. `<C-z>`, `<C-[>`, `<C-]>`, `<C-\>`, `<C-^>`, `<C-_>`, `<C-@>`.
---@param ch string One character.
---@return string|nil
local function ctrl_byte(ch)
  local lower = ch:lower()
  if lower:match("^%l$") then
    return string.char(lower:byte() - 96)
  end
  local map = { ["["] = 27, ["]"] = 29, [string.char(92)] = 28, ["^"] = 30, ["_"] = 31, ["@"] = 0 }
  local b = map[ch]
  return b and string.char(b) or nil
end

---One `<...>` key as bytes.
---@param name string What stands between `<` and `>`.
---@return string|nil bytes
---@return string|nil err
local function key_bytes(name)
  local shift, alt, ctrl = false, false, false
  local base = name
  while true do
    local m, rest = base:match("^([SsAaMmCc])%-(.+)$")
    if not m then
      break
    end
    m = m:upper()
    if m == "S" then
      shift = true
    elseif m == "C" then
      ctrl = true
    else
      alt = true
    end
    base = rest
  end
  local lower = base:lower()
  local mod = 1 + (shift and 1 or 0) + (alt and 2 or 0) + (ctrl and 4 or 0)
  if SPECIAL[lower] then
    return special_bytes(SPECIAL[lower], mod)
  end
  if lower == "tab" and shift and not alt and not ctrl then
    return ESC .. "[Z"
  end
  local plain
  if NAMED[lower] then
    plain = NAMED[lower]
  elseif vim.fn.strchars(base) == 1 then
    plain = base
  else
    return nil, ("unknown key <%s> (write <lt>%s> for the text)"):format(name, name)
  end
  if ctrl then
    if lower == "space" then
      plain = "\0"
    else
      local b = #plain == 1 and ctrl_byte(plain) or nil
      if not b then
        return nil, ("<%s>: a terminal has no byte for this control key"):format(name)
      end
      plain = b
    end
  end
  if shift and #plain == 1 and plain:match("%l") then
    plain = plain:upper()
  end
  if alt then
    plain = ESC .. plain
  end
  return plain
end

---Vim notation as the bytes a terminal sends, cut into chunks: a chunk ends after a lone `<Esc>`, the next one goes
---after `ESC_GAP_MS` (see there).
---@param keys string `ihello<Esc>`, `<C-w>l`, `<lt>` for a `<`.
---@return string[]|nil chunks
---@return string|nil err
---@return integer|nil count How many keys the editor reads from them: one per `<...>` and per character.
function M.key_chunks(keys)
  local chunks, cur = {}, {}
  local count = 0
  local i = 1
  while i <= #keys do
    local c = keys:sub(i, i)
    local name = c == "<" and keys:match("^<([%w%-%[%]%^_@\\|]+)>", i) or nil
    if name and (name:lower() == "leader" or name:lower() == "localleader") then
      return nil, ("<%s> depends on mapleader: write the key itself"):format(name)
    end
    if name then
      local b, err = key_bytes(name)
      if not b then
        return nil, err
      end
      cur[#cur + 1] = b
      count = count + 1
      i = i + #name + 2
      if b == ESC then
        chunks[#chunks + 1] = table.concat(cur)
        cur = {}
      end
    else
      cur[#cur + 1] = c
      -- a character, not a byte: the continuation bytes of UTF-8 (0x80-0xBF) start none
      local byte = c:byte()
      if byte < 0x80 or byte > 0xBF then
        count = count + 1
      end
      i = i + 1
    end
  end
  if #cur > 0 then
    chunks[#chunks + 1] = table.concat(cur)
  end
  return chunks, nil, count
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Windows: the standard handles of this process during a start
-- ---------------------------------------------------------------------------------------------------------------------

---Run `fn` with this process's standard handles set to NULL (Windows), so a ConPTY child gets those of its
---pseudo-terminal. Elsewhere `fn` runs as it is.
---@generic T
---@param fn fun(): T
---@return T|nil result
---@return string|nil err
function M.without_std_handles(fn)
  if not require("testing.platform").is_windows() then
    return fn()
  end
  local okf, ffi = pcall(require, "ffi")
  if not okf then
    return nil, "no pseudo-terminal: LuaJIT FFI is missing (needed for ConPTY)"
  end
  for _, d in ipairs({
    "void* GetStdHandle(unsigned long nStdHandle);",
    "int SetStdHandle(unsigned long nStdHandle, void* hHandle);",
  }) do
    pcall(ffi.cdef, d)
  end
  local okc, C = pcall(function()
    return { get = ffi.C.GetStdHandle, set = ffi.C.SetStdHandle }
  end)
  if not okc then
    return nil, "no pseudo-terminal: kernel32 GetStdHandle/SetStdHandle not found"
  end
  -- STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE: (DWORD)-10, -11, -12
  local ids = { 4294967286, 4294967285, 4294967284 }
  local saved = {}
  for i, id in ipairs(ids) do
    saved[i] = C.get(id)
    C.set(id, nil)
  end
  local ok, res = pcall(fn)
  for i, id in ipairs(ids) do
    C.set(id, saved[i])
  end
  if not ok then
    return nil, tostring(res)
  end
  return res
end

-- ---------------------------------------------------------------------------------------------------------------------
-- the terminal
-- ---------------------------------------------------------------------------------------------------------------------

---@class Testing.Sheet.PtyTerm
---@field cols integer
---@field rows integer
---@field job integer
---@field buf integer
---@field win integer
---@field chan integer The channel of the terminal buffer (libvterm).
---@field bytes integer How many bytes came from the terminal: the program's, and the echo of what was sent to it.
---@field sent boolean Whether anything was written to the program.
---@field ran boolean Whether a byte came before anything was sent: only the running program can have written it.
---@field stream string The last bytes the program wrote (at most `STREAM_MAX` of them), as it wrote them.
---@field stream_base integer How many bytes of the stream were dropped from its front (`bytes - #stream`).
---@field last_ms integer `uv.now()` of its last output.
---@field exited? integer Its exit code, once it ended.
---@field pid? integer The process id of the program.
---@field closed boolean
local Term = {}
Term.__index = Term

-- the terminals that are open, for the size of this editor's grid (see `grow_grid`)
local open_terms = 0
local saved_grid ---@type { columns: integer, lines: integer }|nil

---A window of the terminal's size needs a grid at least that large; a headless editor has 80x24.
---@param cols integer
---@param rows integer
local function grow_grid(cols, rows)
  if not saved_grid then
    saved_grid = { columns = vim.o.columns, lines = vim.o.lines }
  end
  -- one more line: the command line of this editor takes one
  if vim.o.columns < cols then
    vim.o.columns = cols
  end
  if vim.o.lines < rows + 1 then
    vim.o.lines = rows + 1
  end
end

---How many terminals are open (a spec asks: none may outlive its sheet).
---@return integer
function M.open_count()
  return open_terms
end

local function restore_grid()
  if open_terms == 0 and saved_grid then
    vim.o.columns = saved_grid.columns
    vim.o.lines = saved_grid.lines
    saved_grid = nil
  end
end

---@class Testing.Sheet.PtyTerm.Opts
---@field argv string[]
---@field cols integer
---@field rows integer
---@field env? table<string, string> Added to the environment of the program.
---@field clear_env? boolean The program gets `env` and nothing else of this process's environment.
---@field cwd? string

---Why `jobstart` gave no job. -1: the program is not there or not executable, 0: the arguments are wrong. Neither
---says this system has no pseudo-terminal: a skip would hide a wrong path to the program.
---@param job any What `jobstart` returned.
---@param program any `argv[1]`.
---@return string
function M.start_error(job, program)
  if job == -1 then
    return ("the program is not executable: %s"):format(tostring(program))
  end
  return ("jobstart(pty) gave %s for %s"):format(tostring(job), tostring(program))
end

---Start `argv` in a pseudo-terminal of `cols` x `rows`.
---@param opts Testing.Sheet.PtyTerm.Opts
---@return Testing.Sheet.PtyTerm|nil term
---@return string|nil err Starts with `no pseudo-terminal:` when this system cannot give one.
function M.open(opts)
  local cols, rows = opts.cols, opts.rows
  local t = setmetatable({
    cols = cols,
    rows = rows,
    bytes = 0,
    sent = false,
    ran = false,
    stream = "",
    stream_base = 0,
    last_ms = vim.uv.now(),
    closed = false,
  }, Term)
  t.buf = vim.api.nvim_create_buf(false, true)
  t.chan = vim.api.nvim_open_term(t.buf, {
    -- the bytes come from a pty, which has made its own line ends: a bare LF moves down and keeps the column
    -- (tmux draws a pane on the right that way), and by default Neovim would send the cursor back to column 1
    force_crlf = false,
    -- the terminal's replies (device attributes, cursor position) go back to the program
    on_input = function(_, _, _, data)
      if t.job and not t.exited and not t.closed then
        pcall(vim.fn.chansend, t.job, data)
      end
    end,
  })
  open_terms = open_terms + 1
  grow_grid(cols, rows)
  t.win = vim.api.nvim_open_win(t.buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = cols,
    height = rows,
    focusable = false,
    style = "minimal",
  })
  local job, err = M.without_std_handles(function()
    -- an argv list, never a shell string: `unpack` of a string raises
    return vim.fn.jobstart({ unpack(opts.argv) }, {
      pty = true,
      width = cols,
      height = rows,
      cwd = opts.cwd,
      env = opts.env,
      clear_env = opts.clear_env,
      on_stdout = function(_, data)
        local s = table.concat(data, "\n")
        if s == "" or t.closed then
          return
        end
        t.bytes = t.bytes + #s
        t.ran = t.ran or not t.sent
        t.last_ms = vim.uv.now()
        -- the bytes as written, before libvterm reads them: escape sequences a screen does not show (an image of
        -- the kitty graphics protocol) are only here
        t.stream = t.stream .. s
        if #t.stream > M.STREAM_MAX then
          local drop = #t.stream - M.STREAM_MAX
          t.stream = t.stream:sub(drop + 1)
          t.stream_base = t.stream_base + drop
        end
        pcall(vim.api.nvim_chan_send, t.chan, s)
      end,
      on_exit = function(_, code)
        t.exited = code
      end,
    })
  end)
  if not job or job <= 0 then
    t:close()
    if err then
      return nil, err
    end
    return nil, M.start_error(job, opts.argv[1])
  end
  t.job = job
  local okp, pid = pcall(vim.fn.jobpid, job)
  t.pid = okp and pid or nil
  return t
end

---How many bytes of what the program writes the terminal keeps for `stream` steps (the last ones).
M.STREAM_MAX = 8 * 1024 * 1024

---Bytes in escape notation: `\e` (escape), `\xHH`, `\r`, `\n`, `\t`, `\a`, `\\`; any other byte is itself.
---@param text string
---@return string|nil bytes
---@return string|nil err
function M.unescape(text)
  local out, i, n = {}, 1, #text
  local simple = { e = "\27", r = "\r", n = "\n", t = "\t", a = "\a", ["\\"] = "\\" }
  while i <= n do
    local c = text:sub(i, i)
    if c ~= "\\" then
      out[#out + 1] = c
      i = i + 1
    else
      local nx = text:sub(i + 1, i + 1)
      if simple[nx] then
        out[#out + 1] = simple[nx]
        i = i + 2
      elseif nx == "x" then
        local hex = text:sub(i + 2, i + 3)
        if not hex:match("^%x%x$") then
          return nil, ("\\x at byte %d needs two hex digits"):format(i)
        end
        out[#out + 1] = string.char(tonumber(hex, 16))
        i = i + 4
      else
        return nil,
          ("unknown escape \\%s at byte %d (\\e, \\xHH, \\r, \\n, \\t, \\a, \\\\)"):format(nx, i)
      end
    end
  end
  return table.concat(out)
end

---Bytes in a readable form for a message: printable ASCII as is, the rest as `\e` or `\xHH`.
---@param bytes string
---@return string
function M.escape(bytes)
  return (
    bytes:gsub("[^\32-\126]", function(c)
      if c == "\27" then
        return "\\e"
      end
      return ("\\x%02x"):format(c:byte())
    end)
  )
end

---Where `needle` first stands in the stream at or after the byte `from` (counted over everything the program wrote,
---from 0), or nil. A byte dropped from the front of the stream is not searched.
---@param needle string
---@param from integer
---@return integer|nil at
function Term:stream_find(needle, from)
  local start = math.max(from - self.stream_base, 0) + 1
  local at = self.stream:find(needle, start, true)
  return at and (self.stream_base + at - 1) or nil
end

---The cell a sequence at byte `at` (of `len` bytes) belongs to, from the absolute cursor moves (`CSI row ; col H`
---or `f`) around it: one that follows it before any text (ConPTY renders and writes a hyperlink before the move to
---its cell), else the last one before it (what a program writes itself: the move, then the image). Row and col from
---1, or nil when the stream has no move before it.
---@param at integer
---@param len integer
---@return integer|nil row
---@return integer|nil col
function Term:cell_of_sequence(at, len)
  local rel = at - self.stream_base
  -- after it: only CSI sequences up to a move count (`\e[?25l` hides the cursor); text or anything else ends the look
  local i = rel + len + 1
  while true do
    local r, c, final, stop = self.stream:match("^\27%[([%d?]*);?(%d*)([%a])()", i)
    if not final then
      break
    end
    if final == "H" or final == "f" then
      return tonumber(r) or 1, tonumber(c) or 1
    end
    i = stop
  end
  local head = self.stream:sub(1, math.max(rel, 0))
  local row, col
  for r, c in head:gmatch("\27%[(%d*);?(%d*)[Hf]") do
    row, col = r, c
  end
  if row == nil then
    return nil
  end
  return tonumber(row) or 1, tonumber(col) or 1
end

---Write bytes to the program.
---@param bytes string
---@return boolean ok
function Term:send(bytes)
  if self.closed or self.exited then
    return false
  end
  self.sent = true
  return pcall(vim.fn.chansend, self.job, bytes) and true or false
end

---Type keys in Vim notation, with the pause after a lone `<Esc>`.
---@param keys string
---@return boolean ok
---@return string|nil err
---@return integer|nil count How many keys the editor reads from them (`key_chunks`).
function Term:send_keys(keys)
  local chunks, err, count = M.key_chunks(keys)
  if not chunks then
    return false, err
  end
  for i, chunk in ipairs(chunks) do
    if not self:send(chunk) then
      return false, "the program in the terminal has ended"
    end
    if i < #chunks then
      vim.wait(M.ESC_GAP_MS, function()
        return false
      end)
    end
  end
  return true, nil, count
end

---The screen: `rows` lines, trailing blanks cut (the last `rows` lines of the buffer: scrollback comes first).
---@return string[]
function Term:screen()
  local lines = vim.api.nvim_buf_is_valid(self.buf)
      and vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)
    or {}
  local out = {}
  local first = math.max(1, #lines - self.rows + 1)
  for i = first, #lines do
    out[#out + 1] = (lines[i]:gsub("%s+$", ""))
  end
  while #out < self.rows do
    out[#out + 1] = ""
  end
  return out
end

---The text of a row from cell `col` on (cells from 1; a wide character takes two).
---@param row integer
---@param col integer
---@return string|nil text
---@return string|nil err When the cell is the second half of a wide character, or past the row.
function Term:cell(row, col)
  return M.cell_of(self:screen()[row] or "", col)
end

---The text of `line` from cell `col` on.
---@param line string
---@param col integer
---@return string|nil text
---@return string|nil err
function M.cell_of(line, col)
  local at = 1
  local n = vim.fn.strchars(line)
  for i = 0, n - 1 do
    if at == col then
      return vim.fn.strcharpart(line, i)
    end
    local ch = vim.fn.strcharpart(line, i, 1)
    local w = vim.fn.strdisplaywidth(ch)
    if col > at and col < at + w then
      return nil, ("cell %d is the second half of %q (cells %d-%d)"):format(col, ch, at, at + w - 1)
    end
    at = at + w
  end
  if col >= at then
    return "", nil
  end
  return nil, ("cell %d is past the row"):format(col)
end

---Whether the screen shows `text` (plain, not a pattern).
---@param text string
---@return boolean
function Term:shows(text)
  for _, l in ipairs(self:screen()) do
    if l:find(text, 1, true) then
      return true
    end
  end
  return false
end

---Wait until the screen shows `text`.
---@param text string
---@param timeout_ms integer
---@param cancelled? fun(): boolean
---@return boolean
function Term:wait_text(text, timeout_ms, cancelled)
  return vim.wait(timeout_ms, function()
    return self:shows(text) or (cancelled ~= nil and cancelled())
  end, 20) and self:shows(text)
end

---Wait until the program wrote nothing for `quiet_ms` (default `QUIET_MS`).
---@param timeout_ms integer
---@param quiet_ms? integer
---@return boolean
function Term:quiet(timeout_ms, quiet_ms)
  quiet_ms = quiet_ms or M.QUIET_MS
  return vim.wait(timeout_ms, function()
    return vim.uv.now() - self.last_ms >= quiet_ms
  end, 20)
end

---Whether `jobstart(pty)` forks this editor (forkpty on Linux and macOS); ConPTY on Windows starts the program itself.
M.FORKS = not require("testing.platform").is_windows()

---How long `close` waits at most for the end of a program after `jobstop`. A program that does not answer the hangup
---(it ignores it, or it is still starting: under ConPTY the first bytes are the console's own, before the program
---runs) is ended by Neovim, with SIGTERM after 2 s and SIGKILL after 2 s more; this has to be longer than both.
M.STOP_WAIT_MS = 6000

---End the program and the terminal; a second call does nothing.
function Term:close()
  if self.closed then
    return
  end
  self.closed = true
  if self.job and not self.exited and not M.FORKS and self.pid then
    -- Windows: Neovim's `jobstop` ends every process whose parent pid is the program's, without comparing start times,
    -- so also a stranger's whose dead parent had that pid before. What runs on the console ends with it.
    pcall(vim.uv.kill, self.pid, "sigkill")
    vim.wait(M.STOP_WAIT_MS, function()
      return self.exited ~= nil
    end, 20)
  elseif self.job and not self.exited and not self.ran and self.pid then
    -- A program that has not shown that it runs may still be this editor's fork before its exec, with this editor's
    -- signal handlers: `jobstop` closes the pty master, the hangup sends that fork SIGHUP, and libuv's handler in the
    -- fork writes it into this editor's signal pipe, so this editor dies of "Caught deadly signal 'SIGHUP'". SIGKILL
    -- runs no handler. A byte that came before anything was sent is the program's own, so it has its own handlers by
    -- then; a later first byte may be the terminal's echo of what was sent, which comes before the exec too.
    pcall(vim.uv.kill, self.pid, "sigkill")
    vim.wait(2000, function()
      return self.exited ~= nil
    end, 20)
  end
  if self.job and not self.exited then
    pcall(vim.fn.jobstop, self.job)
    vim.wait(M.STOP_WAIT_MS, function()
      return self.exited ~= nil
    end, 20)
  end
  if self.win and vim.api.nvim_win_is_valid(self.win) then
    pcall(vim.api.nvim_win_close, self.win, true)
  end
  if vim.api.nvim_buf_is_valid(self.buf) then
    pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
  end
  open_terms = open_terms - 1
  restore_grid()
end

return M
