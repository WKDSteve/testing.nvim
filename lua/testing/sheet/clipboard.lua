---@module 'testing.sheet.clipboard'
---@brief The `copy` and `clipboard` steps of a test sheet: the real clipboard of the system, set and read, and given
---back afterwards.
---@description
--- Copy and paste with other programs is no hand run any more: `copy` puts a text (with `html`, `image` besides) on the
--- clipboard the way another program copies it; `clipboard` reads a format (`text`, `html`, `image`) and checks it with
--- `match`, as long as `timeout` allows (a copy may land a moment later).
---
--- It writes the clipboard of the person at the machine, so it runs only where the sheet says so (`clipboard = "real"`)
--- and never on CI (a shared machine whose runs go in parallel). Anything else is a reported skip, never green. Before
--- the first size the session saves what the clipboard holds, and `close` puts it back, after an abort too (a killed
--- harness cannot).
---
--- Windows only so far: one `powershell.exe` per operation, with the constant text of `clipboard.ps1` as its command
--- (no `-File`: no execution policy; no user text on the command line, rule SEC-34). What varies goes through the
--- environment and through files in a folder of the run. On Linux and macOS the step is a reported skip.

local M = {}

M.FORMATS = { "text", "html", "image" }
---How long a `read` waits for its format by default (ms).
M.DEFAULT_WAIT_MS = 5000
---How long one call of the backend may take (ms): PowerShell starts in about a second.
M.CALL_MS = 30000

---@class Testing.Sheet.ClipboardBackend
---@field save fun(dir: string): string|nil Everything the clipboard holds into `dir`; an error or nil.
---@field restore fun(dir: string): string|nil What `save` left in `dir` back into the clipboard.
---@field set fun(what: { text?: string, html?: string, image?: string }): string|nil `html` is the whole CF_HTML,
---`image` the path of a PNG.
---@field read fun(format: "text"|"html"|"image"): string|nil, string|nil The value (the text, the CF_HTML, the size
---`<w>x<h>` of the image), nil when the format is not there; or nil and an error.

---Whether a sheet has a `copy` or a `clipboard` step.
---@param s Testing.Sheet
---@return boolean
function M.uses(s)
  for _, step in ipairs(s.steps or {}) do
    if type(step) == "table" and (step.clipboard ~= nil or step.copy ~= nil) then
      return true
    end
  end
  return false
end

---Why the clipboard steps of a sheet do not run here; nil when they do.
---@param s Testing.Sheet
---@param opts? { getenv?: fun(name: string): string|nil, windows?: boolean, backend?: table }
---@return string|nil
function M.gate(s, opts)
  opts = opts or {}
  if s.clipboard ~= "real" then
    return 'a clipboard step writes the real clipboard of this machine: the sheet says clipboard = "real"'
  end
  if require("testing.sheet.session").under_ci(opts.getenv) then
    return "the real clipboard is never used on CI (a shared machine, runs in parallel)"
  end
  if opts.backend then
    return nil
  end
  local windows = opts.windows
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  if not windows then
    return "the real clipboard is built for Windows only so far"
  end
  if vim.fn.executable("powershell.exe") ~= 1 then
    return "powershell.exe is not on the PATH"
  end
  return nil
end

---The whole CF_HTML of a fragment: the header counts bytes of the UTF-8 text (the format of Windows, also what
---browsers and Office read).
---@param fragment string
---@return string
function M.cf_html(fragment)
  local head_fmt =
    "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n"
  local head_len = #head_fmt:format(0, 0, 0, 0)
  local pre = "<html><body>\r\n<!--StartFragment-->"
  local post = "<!--EndFragment-->\r\n</body></html>"
  local start_html = head_len
  local start_frag = start_html + #pre
  local end_frag = start_frag + #fragment
  local end_html = end_frag + #post
  return head_fmt:format(start_html, end_html, start_frag, end_frag) .. pre .. fragment .. post
end

---The fragment of a CF_HTML: by the byte offsets of its header, else between the comments, else all of it.
---@param cf string
---@return string
function M.fragment(cf)
  local s = tonumber(cf:match("StartFragment:%s*(%d+)"))
  local e = tonumber(cf:match("EndFragment:%s*(%d+)"))
  if s and e and s >= 0 and e >= s and e <= #cf then
    return cf:sub(s + 1, e)
  end
  local inner = cf:match("<!%-%-StartFragment%-%->(.*)<!%-%-EndFragment%-%->")
  if inner then
    return inner
  end
  return cf
end

local SCRIPT

---The text of `clipboard.ps1`, read once.
---@return string|nil script, string|nil err
local function script()
  if SCRIPT then
    return SCRIPT
  end
  local here = debug.getinfo(1, "S").source:sub(2)
  local path = vim.fs.dirname(here) .. "/clipboard.ps1"
  local f = io.open(path, "rb")
  if not f then
    return nil, "cannot read " .. path
  end
  SCRIPT = f:read("*a")
  f:close()
  return SCRIPT
end

---@param op string
---@param dir string
---@param format? string
---@return integer|nil code, string|nil err
local function ps(op, dir, format)
  local text, serr = script()
  if not text then
    return nil, serr
  end
  local native = (dir:gsub("/", "\\"))
  local ok, obj = pcall(vim.system, {
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-NoLogo",
    "-STA",
    "-Command",
    text,
  }, {
    text = true,
    env = { TESTING_CLIP_OP = op, TESTING_CLIP_DIR = native, TESTING_CLIP_FORMAT = format or "" },
  })
  if not ok then
    return nil, "powershell.exe did not start: " .. tostring(obj)
  end
  local done = obj:wait(M.CALL_MS)
  if done.signal and done.signal ~= 0 then
    return nil,
      ("powershell.exe ended by signal %d (%s took longer than %d ms?)"):format(
        done.signal,
        op,
        M.CALL_MS
      )
  end
  if done.code ~= 0 and done.code ~= 3 then
    local why = vim.trim((done.stderr or "") .. " " .. (done.stdout or ""))
    return nil, ("%s: powershell.exe exit %d: %s"):format(op, done.code, why:sub(1, 300))
  end
  return done.code
end

---@param path string
---@return string|nil
local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local t = f:read("*a")
  f:close()
  return t
end

---@param path string
---@param text string
---@return string|nil err
local function write_file(path, text)
  local f, err = io.open(path, "wb")
  if not f then
    return tostring(err)
  end
  f:write(text)
  f:close()
  return nil
end

---The backend of Windows.
---@return Testing.Sheet.ClipboardBackend
function M.windows_backend()
  local B = {}
  function B.save(dir)
    local _, err = ps("save", dir)
    return err
  end
  function B.restore(dir)
    local _, err = ps("restore", dir)
    return err
  end
  function B.set(what)
    local dir = vim.fn.tempname() .. "-clip-set"
    vim.fn.mkdir(dir, "p")
    local werr
    if what.text then
      werr = write_file(dir .. "/text.txt", what.text)
    end
    if not werr and what.html then
      werr = write_file(dir .. "/html.txt", what.html)
    end
    if not werr and what.image then
      if not vim.uv.fs_copyfile(what.image, dir .. "/image.png") then
        werr = "cannot copy " .. what.image
      end
    end
    local err = werr
    if not err then
      local _
      _, err = ps("set", dir)
    end
    vim.fn.delete(dir, "rf")
    return err
  end
  function B.read(format)
    local dir = vim.fn.tempname() .. "-clip-read"
    vim.fn.mkdir(dir, "p")
    local code, err = ps("read", dir, format)
    local value = code == 0 and read_file(dir .. "/out.txt") or nil
    vim.fn.delete(dir, "rf")
    if err then
      return nil, err
    end
    return value
  end
  return B
end

---@class Testing.Sheet.Clipboard
---@field backend Testing.Sheet.ClipboardBackend
---@field dir string|nil Where the saved clipboard lies until `restore`.
local Clip = {}
Clip.__index = Clip

---@param opts? { backend?: Testing.Sheet.ClipboardBackend }
---@return Testing.Sheet.Clipboard
function M.new(opts)
  opts = opts or {}
  return setmetatable({ backend = opts.backend or M.windows_backend() }, Clip)
end

---Keep what the clipboard holds now.
---@return string|nil err
function Clip:save()
  local dir = vim.fn.tempname() .. "-clip-saved"
  vim.fn.mkdir(dir, "p")
  local err = self.backend.save(dir)
  if err then
    vim.fn.delete(dir, "rf")
    return err
  end
  self.dir = dir
  return nil
end

---Put back what `save` kept; a second call does nothing.
---@return string|nil err
function Clip:restore()
  local dir = self.dir
  if not dir then
    return nil
  end
  self.dir = nil
  local err = self.backend.restore(dir)
  vim.fn.delete(dir, "rf")
  return err
end

---What a read gives for `match`: the text, the fragment of the HTML, the size of the image.
---@param format string
---@param raw string
---@return string
function M.value_of(format, raw)
  if format == "html" then
    return M.fragment(raw)
  end
  if format == "text" then
    -- Windows keeps line ends as CR LF; a sheet writes "\n"
    return (raw:gsub("\r\n", "\n"))
  end
  return raw
end

---Run one `copy` or `clipboard` step.
---@param step Testing.Sheet.Step
---@param root string The project root (an `image` lies below it).
---@param opts? { sleep?: fun(ms: integer), now?: fun(): number }
---@return { reason?: string }
function Clip:run(step, root, opts)
  opts = opts or {}
  if step.copy ~= nil then
    local what = { text = step.copy ~= "" and step.copy or nil }
    if step.html then
      what.html = M.cf_html(step.html)
    end
    if step.image then
      what.image = root .. "/" .. step.image
      if vim.fn.filereadable(what.image) ~= 1 then
        return { reason = ("image %s is not a file below the project root"):format(step.image) }
      end
    end
    local err = self.backend.set(what)
    return { reason = err and ("copy: " .. err) or nil }
  end
  local format = step.clipboard
  local limit = step.timeout or M.DEFAULT_WAIT_MS
  local now = opts.now or function()
    return vim.uv.hrtime() / 1e6
  end
  local sleep = opts.sleep or function(ms)
    vim.wait(ms)
  end
  local start = now()
  local last
  while true do
    local raw, err = self.backend.read(format)
    if err then
      return { reason = "read: " .. err }
    end
    if raw and raw ~= "" then
      last = M.value_of(format, raw)
      if not step.match or last:find(step.match) then
        return {}
      end
    end
    if now() - start >= limit then
      break
    end
    sleep(100)
  end
  if last == nil then
    return { reason = ("the clipboard holds no %s (waited %d ms)"):format(format, limit) }
  end
  ---One line: control characters written out, long text cut.
  local function line(t)
    t = t:gsub("\n", "\\n"):gsub("%c", " ")
    if vim.fn.strchars(t) > 120 then
      t = vim.fn.strcharpart(t, 0, 117) .. "..."
    end
    return t
  end
  return {
    reason = ('the %s of the clipboard does not match "%s": %s'):format(
      format,
      line(step.match),
      line(last)
    ),
  }
end

return M
