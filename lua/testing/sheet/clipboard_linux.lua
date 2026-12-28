---@module 'testing.sheet.clipboard_linux'
-- @cache-env WAYLAND_DISPLAY DISPLAY XDG_RUNTIME_DIR TESTING_OUTER_XDG_RUNTIME_DIR
---@brief The clipboard of a Linux desktop (Wayland and X11) for the `copy` and `clipboard` steps of a test sheet.
---@description
--- `wl-paste` and `wl-copy` under Wayland, `xclip` under X11: one short process per operation, the bytes through its
--- pipes. Both tools offer ONE format at a time (a plain text under all its names counts as one). So a `copy` with two
--- of text, HTML and image at once is not possible here (`M.too_many`: the sheet is a skip), and a clipboard that
--- holds several formats could not be put back: `save` refuses it before anything is written.
---
--- After each write the clipboard is read back: a write that did not land is an error, not a green step.

local M = {}

---How long one call of a tool may take (ms): the program that holds the clipboard has to answer.
M.CALL_MS = 10000

---How long a write may take until another program reads it back (ms).
M.LAND_MS = 5000

---The names of a plain text, the best first: what a read takes. `UTF8_STRING` leads: a GTK program gives the lines
---of its `text/plain` names with CR LF, and what was kept must come back as it was.
M.TEXT_TYPES = { "UTF8_STRING", "text/plain;charset=utf-8", "text/plain", "TEXT", "STRING" }

---Targets that are questions to the owner of an X selection, no formats.
local META = {
  TARGETS = true,
  TIMESTAMP = true,
  MULTIPLE = true,
  SAVE_TARGETS = true,
  DELETE = true,
}

---@class Testing.Sheet.ClipboardLinux.Opts
---@field getenv? fun(name: string): string|nil
---@field executable? fun(name: string): boolean
---@field run? fun(argv: string[], stdin: string|nil): Testing.Sheet.ClipboardLinux.Done Runs a tool (a spec replaces it).

---@class Testing.Sheet.ClipboardLinux.Done
---@field code integer
---@field stdout string
---@field stderr string

---Which way this desktop's clipboard is reached.
---@param opts? Testing.Sheet.ClipboardLinux.Opts
---@return "wayland"|"x11"|nil way
---@return string|nil why No way: what is missing.
function M.way(opts)
  opts = opts or {}
  local getenv = opts.getenv or vim.uv.os_getenv
  local executable = opts.executable or function(name)
    return vim.fn.executable(name) == 1
  end
  local wayland = (getenv("WAYLAND_DISPLAY") or "") ~= ""
  local x11 = (getenv("DISPLAY") or "") ~= ""
  if wayland and executable("wl-paste") and executable("wl-copy") then
    return "wayland"
  end
  -- under Wayland too, through Xwayland
  if x11 and executable("xclip") then
    return "x11"
  end
  if wayland then
    return nil, "needs wl-paste and wl-copy (package wl-clipboard) under Wayland"
  end
  if x11 then
    return nil, "needs xclip under X11"
  end
  return nil, "no desktop here (neither WAYLAND_DISPLAY nor DISPLAY is set)"
end

---The socket of the Wayland compositor as an absolute path. `WAYLAND_DISPLAY` is mostly a name below
---`XDG_RUNTIME_DIR`, and a child editor has a runtime folder of its own, where no compositor listens: then the socket
---lies below the one its parent had (`TESTING_OUTER_XDG_RUNTIME_DIR`, `testing.child.env`). Wayland programs take an
---absolute path in `WAYLAND_DISPLAY` whatever their runtime folder is.
---@param getenv? fun(name: string): string|nil
---@return string|nil path nil: no Wayland, or no socket of that name in either folder.
function M.socket(getenv)
  getenv = getenv or vim.uv.os_getenv
  local name = getenv("WAYLAND_DISPLAY") or ""
  if name == "" then
    return nil
  end
  if name:sub(1, 1) == "/" then
    return name
  end
  for _, dir in ipairs({
    getenv("XDG_RUNTIME_DIR") or "",
    getenv("TESTING_OUTER_XDG_RUNTIME_DIR") or "",
  }) do
    if dir ~= "" and vim.uv.fs_stat(dir .. "/" .. name) then
      return dir .. "/" .. name
    end
  end
  return nil
end

---@param argv string[]
---@param stdin string|nil
---@param env table<string, string>|nil Set for the tool, besides what it inherits.
---@return Testing.Sheet.ClipboardLinux.Done
local function run_tool(argv, stdin, env)
  -- a tool that writes stays behind to answer: it must not hold the pipes this call waits on
  local writes = argv[1] == "wl-copy" or argv[#argv] == "-i"
  local opts = { text = false, stdin = stdin, env = env }
  if writes then
    opts.stdout, opts.stderr = false, false
    -- a group of its own: the runner ends the process group of a finished case, and the clipboard is gone with
    -- the process that holds it
    opts.detach = true
  end
  local helper = require("testing.sheet.helper_proc")
  local ok, obj = helper.start(argv, opts)
  if not ok or not obj then
    return { code = 127, stdout = "", stderr = tostring(obj) }
  end
  local done = helper.wait(obj, M.CALL_MS)
  if done.signal and done.signal ~= 0 then
    return {
      code = 124,
      stdout = "",
      stderr = ("no answer in %d ms"):format(M.CALL_MS),
    }
  end
  return { code = done.code, stdout = done.stdout or "", stderr = done.stderr or "" }
end

---@param path string
---@return string|nil
local function read_file(path)
  return (require("lib.nvim.fs.read")(path))
end

---@param path string
---@param bytes string
---@return string|nil err
local function write_file(path, bytes)
  local ok, err = require("lib.nvim.fs.write.atomic")(path, bytes)
  return not ok and tostring(err) or nil
end

---The size of a PNG, from its header.
---@param png string
---@return string|nil size `<width>x<height>`
function M.png_size(png)
  if png:sub(1, 8) ~= "\137PNG\r\n\26\n" or #png < 24 then
    return nil
  end
  local function number(at)
    local a, b, c, d = png:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return ("%dx%d"):format(number(17), number(21))
end

---Whether this is a name of a plain text.
---@param type_ string
---@return boolean
local function is_text(type_)
  return vim.tbl_contains(M.TEXT_TYPES, type_)
    or type_ == "COMPOUND_TEXT"
    or type_:lower():match("^text/plain") ~= nil
end

---Why a sheet's `copy` steps cannot run with these tools, nil when they can.
---@param s Testing.Sheet
---@return string|nil
function M.too_many(s)
  for i, step in ipairs(s.steps or {}) do
    if type(step) == "table" and step.copy ~= nil then
      local n = (step.copy ~= "" and 1 or 0) + (step.html and 1 or 0) + (step.image and 1 or 0)
      if n > 1 then
        return ("step %d copies %d formats at once: wl-copy and xclip offer one (Windows only)"):format(
          i,
          n
        )
      end
    end
  end
  return nil
end

---The backend of a Linux desktop.
---@param opts? Testing.Sheet.ClipboardLinux.Opts
---@return Testing.Sheet.ClipboardBackend
function M.backend(opts)
  opts = opts or {}
  local way, missing = M.way(opts)
  local socket = way == "wayland" and M.socket(opts.getenv) or nil
  local tool_env = socket and { WAYLAND_DISPLAY = socket } or nil
  local run = opts.run or function(argv, stdin)
    return run_tool(argv, stdin, tool_env)
  end
  local B = {}

  ---The formats the clipboard holds.
  ---@return string[]|nil types
  ---@return string|nil err
  local function types()
    if not way then
      return nil, missing
    end
    local done = run(
      way == "wayland" and { "wl-paste", "--list-types" }
        or { "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" }
    )
    if done.code ~= 0 then
      -- an empty clipboard is an exit 1 of both tools
      for _, empty in ipairs({ "Nothing is copied", "No selection", "TARGETS not available" }) do
        if done.stderr:find(empty, 1, true) then
          return {}
        end
      end
      local hint = way == "x11"
          and done.stderr:find("Authorization required", 1, true)
          and " (a child of a suite gets XAUTHORITY only when the project's env_allow names it)"
        or ""
      return nil,
        ("%s: exit %d: %s%s"):format(
          way == "wayland" and "wl-paste" or "xclip",
          done.code,
          vim.trim(done.stderr):sub(1, 300),
          hint
        )
    end
    local out = {}
    for line in done.stdout:gmatch("[^\r\n]+") do
      if not META[line] then
        out[#out + 1] = line
      end
    end
    return out
  end

  ---One format as bytes, nil when its owner does not give it.
  ---@param type_ string
  ---@return string|nil
  local function get(type_)
    local done = run(
      way == "wayland" and { "wl-paste", "--no-newline", "--type", type_ }
        or { "xclip", "-selection", "clipboard", "-t", type_, "-o" }
    )
    return done.code == 0 and done.stdout or nil
  end

  ---The plain text among `now`, by its best name.
  ---@param now string[]
  ---@return string|nil bytes
  ---@return string|nil type_
  local function get_text(now)
    for _, t in ipairs(M.TEXT_TYPES) do
      if vim.tbl_contains(now, t) then
        local bytes = get(t)
        if bytes then
          return bytes, t
        end
      end
    end
    return nil
  end

  ---Put one format on the clipboard and read it back.
  ---@param type_ string A type, `text/plain` for a text (UTF-8).
  ---@param bytes string
  ---@return string|nil err
  local function write(type_, bytes)
    if not way then
      return missing
    end
    -- X11 programs ask for a UTF-8 text by this name; `wl-copy` offers a text under all of its names
    local name = way == "x11" and type_ == "text/plain" and "UTF8_STRING" or type_
    local done = run(
      way == "wayland" and { "wl-copy", "--type", name }
        or { "xclip", "-selection", "clipboard", "-t", name, "-i" },
      bytes
    )
    if done.code ~= 0 then
      return ("%s: exit %d %s"):format(
        way == "wayland" and "wl-copy" or "xclip",
        done.code,
        vim.trim(done.stderr):sub(1, 300)
      )
    end
    local landed = vim.wait(M.LAND_MS, function()
      local now = types()
      return now ~= nil and vim.tbl_contains(now, name) and get(name) == bytes
    end, 50)
    return not landed
        and ("the clipboard does not hold what was written (waited %d ms)"):format(M.LAND_MS)
      or nil
  end

  function B.save(dir)
    local now, err = types()
    if not now then
      return err
    end
    local formats, text = {}, false
    for _, t in ipairs(now) do
      if not is_text(t) then
        formats[#formats + 1] = t
      elseif not text then
        text = true
        table.insert(formats, 1, "text/plain")
      end
    end
    if #formats > 1 then
      return ("it holds several formats (%s), and wl-copy and xclip can put back only one: copy a plain text first"):format(
        table.concat(formats, ", ")
      )
    end
    if #formats == 0 then
      return write_file(dir .. "/type", "")
    end
    local bytes
    if text then
      bytes = get_text(now)
    else
      bytes = get(formats[1])
    end
    if not bytes then
      return "the program that holds the clipboard does not give its " .. formats[1]
    end
    return write_file(dir .. "/bytes", bytes) or write_file(dir .. "/type", formats[1])
  end

  function B.restore(dir)
    local type_ = read_file(dir .. "/type")
    if not type_ then
      return "what was saved is not there"
    end
    if type_ ~= "" then
      local bytes = read_file(dir .. "/bytes")
      if not bytes then
        return "what was saved is not there"
      end
      return write(type_, bytes)
    end
    if way == "wayland" then
      local done = run({ "wl-copy", "--clear" })
      return done.code ~= 0 and ("wl-copy --clear: exit %d"):format(done.code) or nil
    end
    -- xclip cannot give the clipboard up: an empty text is what comes nearest
    return write("text/plain", "")
  end

  function B.set(what)
    if what.text then
      return write("text/plain", what.text)
    end
    if what.html then
      -- no CF_HTML outside of Windows: `text/html` is the HTML itself
      return write("text/html", require("testing.sheet.clipboard").fragment(what.html))
    end
    local png = read_file(what.image)
    if not png then
      return "cannot read " .. tostring(what.image)
    end
    return write("image/png", png)
  end

  function B.read(format)
    local now, err = types()
    if not now then
      return nil, err
    end
    if format == "text" then
      return (get_text(now))
    end
    local type_ = format == "html" and "text/html" or "image/png"
    local bytes = vim.tbl_contains(now, type_) and get(type_) or nil
    if bytes and format == "image" then
      return M.png_size(bytes)
    end
    if bytes and bytes:sub(1, 2) == "\255\254" then
      -- Firefox gives its HTML as UTF-16
      return vim.iconv(bytes:sub(3), "utf-16le", "utf-8")
    end
    return bytes
  end
  return B
end

return M
