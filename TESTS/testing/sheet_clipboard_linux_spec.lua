-- TESTS/testing/sheet_clipboard_linux_spec.lua -- the clipboard of a Linux desktop (testing.sheet.clipboard_linux): which
-- tool it takes, what it says when none is there, one format at a time (two in a `copy` are a skip, a clipboard that
-- holds two is refused before anything is written), text, HTML and PNG set, read, saved and put back. With stand-ins
-- for wl-copy, wl-paste and xclip that stay behind as the real ones do; and with the real xclip on an X server of the
-- spec's own (Xvfb), where both are installed. The clipboard of the person at the machine is never touched here.
-- @cache-allow spawn time processes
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
  local clipboard = require("testing.sheet.clipboard")
  local linux = require("testing.sheet.clipboard_linux")

  -- 1. which way, and the gate ------------------------------------------------------------------------------------------
  local function desk(env, tools)
    return {
      linux = true,
      windows = false,
      getenv = function(name)
        return env[name]
      end,
      executable = function(name)
        return vim.tbl_contains(tools, name)
      end,
    }
  end
  local WAY, X = { WAYLAND_DISPLAY = "wayland-0", DISPLAY = ":0" }, { DISPLAY = ":0" }
  eq(linux.way(desk(WAY, { "wl-copy", "wl-paste", "xclip" })), "wayland", "Wayland with its tools")
  eq(linux.way(desk(WAY, { "wl-paste", "xclip" })), "x11", "half of wl-clipboard: xclip")
  eq(linux.way(desk(X, { "wl-copy", "wl-paste", "xclip" })), "x11", "X11")
  local function gate(d, steps)
    return clipboard.gate({ clipboard = "real", steps = steps or { { copy = "x" } } }, d)
  end
  has(gate(desk(WAY, {})), "needs wl-paste and wl-copy", "Wayland without a tool: named")
  has(gate(desk(X, {})), "needs xclip", "X11 without a tool: named")
  has(gate(desk({}, { "xclip" })), "no desktop here", "no display")
  eq(gate(desk(X, { "xclip" })), nil, "with its tool it runs")
  has(
    gate(desk(X, { "xclip" }), { { clipboard = "text" }, { copy = "a", html = "<b>a</b>" } }),
    "step 2 copies 2 formats at once: wl-copy and xclip offer one",
    "a text and its HTML: a skip"
  )
  eq(gate(desk(X, { "xclip" }), { { copy = "", html = "<b>a</b>" } }), nil, "HTML alone runs")
  has(
    clipboard.gate(
      { clipboard = "real" },
      { getenv = desk({}, {}).getenv, windows = false, linux = false }
    ),
    "Windows and Linux only so far",
    "another system"
  )

  local PNG = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\1\2\0\0\0\3\8\6\0\0\0"
  eq(linux.png_size(PNG), "258x3", "the size of a PNG")
  eq(linux.png_size("GIF89a" .. ("x"):rep(30)), nil, "no PNG")

  -- what a GTK program offers: its `text/plain` names have CR LF, `UTF8_STRING` is the text as it is
  local gtk = linux.backend(vim.tbl_extend("force", desk(X, { "xclip" }), {
    run = function(argv)
      local t = argv[5]
      local out = t == "TARGETS" and "UTF8_STRING\ntext/plain;charset=utf-8\ntext/plain\n"
        or t == "UTF8_STRING" and "one\ntwo\n"
        or "one\r\ntwo\r\n"
      return { code = 0, stdout = out, stderr = "" }
    end,
  }))
  eq(gtk.read("text"), "one\ntwo\n", "a text of a GTK program keeps its line ends")

  -- X11 refuses a program without the authority file: the message names what a suite needs
  local locked = linux.backend(vim.tbl_extend("force", desk(X, { "xclip" }), {
    run = function()
      return {
        code = 1,
        stdout = "",
        stderr = "Authorization required, but no authorization protocol specified",
      }
    end,
  }))
  local _, denied = locked.read("text")
  has(denied, "XAUTHORITY only when the project's env_allow names it", "no X authority: what helps")

  if not clipboard.is_linux() then
    print("n/a  the tools of a Linux desktop: this is another system")
    return
  end

  -- 2. stand-ins for the tools ------------------------------------------------------------------------------------------
  local root = vim.fn.tempname() .. "-clip-linux"
  vim.fn.mkdir(root .. "/bin", "p")
  vim.fn.mkdir(root .. "/store", "p")
  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function script(name, text)
    write(root .. "/bin/" .. name, "#!/bin/sh\nS=" .. root .. "/store\n" .. text)
    assert(vim.uv.fs_chmod(root .. "/bin/" .. name, 493)) -- 0755
  end
  -- a writer stays behind with the pipes it was given, as the real ones do: a call that waits for them hangs
  script(
    "xclip",
    [[
echo "xclip $*" >>"$S/log"
[ "$1 $2 $3" = "-selection clipboard -t" ] || { echo "usage" >&2; exit 2; }
if [ "$5" = "-i" ]; then awk '{print $5}' /proc/$$/stat >"$S/group"; cat >"$S/data"; echo "$4" >"$S/types"; sleep 20 & exit 0; fi
[ -s "$S/types" ] || { echo "Error: target $4 not available" >&2; exit 1; }
if [ "$4" = TARGETS ]; then echo TARGETS; echo TIMESTAMP; cat "$S/types"; exit 0; fi
grep -qxF "$4" "$S/types" || { echo "Error: target $4 not available" >&2; exit 1; }
cat "$S/data"
]]
  )
  script(
    "wl-paste",
    [[
echo "wl-paste $*" >>"$S/log"
[ -s "$S/types" ] || { echo "Nothing is copied" >&2; exit 1; }
if [ "$1" = "--list-types" ]; then cat "$S/types"; exit 0; fi
[ "$1 $2" = "--no-newline --type" ] || exit 2
grep -qxF "$3" "$S/types" || { echo "Clipboard content is not available as requested type" >&2; exit 1; }
cat "$S/data"
]]
  )
  script(
    "wl-copy",
    [[
echo "wl-copy $*" >>"$S/log"
if [ "$1" = "--clear" ]; then : >"$S/types"; exit 0; fi
awk '{print $5}' /proc/$$/stat >"$S/group"
cat >"$S/data"
case "$2" in
  text/plain) printf 'text/plain\ntext/plain;charset=utf-8\nTEXT\nSTRING\nUTF8_STRING\n' >"$S/types" ;;
  *) echo "$2" >"$S/types" ;;
esac
sleep 20 & exit 0
]]
  )
  local env = { PATH = vim.env.PATH, DISPLAY = vim.env.DISPLAY, WAYLAND = vim.env.WAYLAND_DISPLAY }
  vim.env.PATH = root .. "/bin:" .. env.PATH
  local function holds(types, data)
    write(root .. "/store/types", types == "" and "" or types .. "\n")
    write(root .. "/store/data", data)
    write(root .. "/store/log", "")
  end
  local function log()
    return table.concat(vim.fn.readfile(root .. "/store/log"), "\n")
  end
  local function saved_dir()
    local dir = vim.fn.tempname() .. "-clip-kept"
    vim.fn.mkdir(dir, "p")
    return dir
  end
  write(root .. "/a.png", PNG)
  -- the process group, the third field after the name in /proc/<pid>/stat
  local mine = assert(io.open("/proc/" .. vim.uv.os_getpid() .. "/stat"))
  local group = mine:read("*a"):match("%) %S+ %d+ (%d+)")
  mine:close()

  for way, d in pairs({
    x11 = desk(X, { "xclip" }),
    wayland = desk(WAY, { "wl-copy", "wl-paste" }),
  }) do
    local function at(msg)
      return way .. ": " .. msg
    end
    local b = linux.backend(d)
    holds("", "")
    eq({ b.read("text") }, {}, at("an empty clipboard has no text, and that is no error"))

    -- each format, set and read back as another program would
    local began = vim.uv.hrtime()
    eq(b.set({ text = "Grüße\nzwei\n" }), nil, at("a text is set"))
    ok(vim.uv.hrtime() - began < 10e9, at("the tool that stays behind is not waited for"))
    eq(b.read("text"), "Grüße\nzwei\n", at("the text, its last newline too"))
    -- the runner ends the process group of a finished case: what holds the clipboard must not be in it
    local of_tool = vim.trim(require("lib.nvim.fs.read")(root .. "/store/group") or "")
    ok(of_tool:match("^%d+$") ~= nil and of_tool ~= group, at("the tool has a group of its own"))
    eq({ b.read("html") }, {}, at("no HTML beside it"))
    eq(b.set({ html = clipboard.cf_html("<b>fett ä</b>") }), nil, at("HTML is set"))
    eq(b.read("html"), "<b>fett ä</b>", at("as itself, without the header of Windows"))
    eq(b.set({ image = root .. "/a.png" }), nil, at("a PNG is set"))
    eq(b.read("image"), "258x3", at("its size"))
    has(b.set({ image = root .. "/none.png" }), "cannot read", at("an image that is not there"))
    holds("text/html", "\255\254<\0i\0>\0")
    eq(b.read("html"), "<i>", at("the UTF-16 of Firefox"))

    -- kept and put back: a text under all its names is one format, so is an image; the names of X are no formats
    for _, case in ipairs({
      {
        "UTF8_STRING\nSTRING\nCOMPOUND_TEXT\ntext/plain;charset=utf-16\ntext/plain;charset=utf-8",
        "mine ü\n",
        "UTF8_STRING",
      },
      { "image/png", PNG, "image/png" },
      { "x-special/gnome-copied-files", "copy\nfile:///a", "x-special/gnome-copied-files" },
    }) do
      holds(case[1], case[2])
      local dir = saved_dir()
      eq(b.save(dir), nil, at("kept: " .. case[3]))
      ok(b.set({ text = "the sheet's" }) == nil, at("the sheet copies"))
      eq(b.restore(dir), nil, at("put back: " .. case[3]))
      local types = vim.fn.readfile(root .. "/store/types")
      ok(vim.tbl_contains(types, case[3]), at("its type is back: " .. vim.inspect(types)))
      eq(require("lib.nvim.fs.read")(root .. "/store/data"), case[2], at("byte for byte"))
      vim.fn.delete(dir, "rf")
    end
    holds("", "")
    local dir = saved_dir()
    eq(b.save(dir), nil, at("an empty clipboard is kept"))
    b.set({ text = "the sheet's" })
    eq(b.restore(dir), nil, at("and put back"))
    eq(b.read("text") or "", "", at("nothing of the sheet is left"))
    vim.fn.delete(dir, "rf")

    -- two formats cannot be put back: refused before anything is written
    holds("text/html\ntext/plain\nUTF8_STRING", "x")
    dir = saved_dir()
    local why = b.save(dir)
    has(why, "it holds several formats (text/plain, text/html)", at("refused, with the formats"))
    has(why, "copy a plain text first", at("... and what helps"))
    ok(not log():find("wl%-copy") and not log():find("%-i"), at("nothing was written: " .. log()))
    vim.fn.delete(dir, "rf")

    -- a write that does not land is an error
    local land = linux.LAND_MS
    linux.LAND_MS = 200
    local deaf = linux.backend(vim.tbl_extend("force", d, {
      run = function(argv)
        return {
          code = 0,
          stdout = argv[#argv] == "TARGETS" and "UTF8_STRING\n" or "old",
          stderr = "",
        }
      end,
    }))
    has(deaf.set({ text = "new" }), "does not hold what was written", at("a write that is lost"))
    linux.LAND_MS = land
    local broken = linux.backend(vim.tbl_extend("force", d, {
      run = function()
        return { code = 1, stdout = "", stderr = "Can't open display" }
      end,
    }))
    has(broken.save("/nowhere"), "exit 1: Can't open display", at("a tool that fails is an error"))
  end
  vim.env.PATH = env.PATH
  vim.fn.delete(root .. "/bin", "rf")

  -- 3. the real xclip, on an X server of its own ------------------------------------------------------------------------
  if vim.fn.executable("Xvfb") ~= 1 or vim.fn.executable("xclip") ~= 1 then
    print("n/a  the real tools need Xvfb and xclip")
    vim.fn.delete(root, "rf")
    return
  end
  local number = ""
  local server = vim.system({ "Xvfb", "-displayfd", "1", "-nolisten", "tcp" }, {
    stdout = function(_, data)
      number = number .. (data or "")
    end,
    stderr = false,
  })
  vim.wait(20000, function()
    return number:find("\n") ~= nil
  end, 20)
  vim.env.DISPLAY, vim.env.WAYLAND_DISPLAY = ":" .. vim.trim(number), nil
  local fine, err = pcall(function()
    ok(number:find("^%d+\n") ~= nil, "Xvfb names its display")
    local b = clipboard.backend()
    eq({ b.read("text") }, {}, "real xclip: a new server has an empty clipboard")
    eq(b.set({ text = "Grüße\nzwei\n" }), nil, "real xclip: a text is set")
    eq(b.read("text"), "Grüße\nzwei\n", "real xclip: and read")
    -- the saved clipboard lies in a folder of the spec, not in the state folder of the user
    local c = clipboard.new({ keep_in = saved_dir() })
    eq(c:save(), nil, "real xclip: kept")
    eq(b.set({ html = "<b>ä</b>" }), nil, "real xclip: HTML is set")
    eq(b.read("html"), "<b>ä</b>", "real xclip: and read")
    -- more than one request of the X protocol holds
    local big = PNG .. ("\0\1\2\255"):rep(500000)
    write(root .. "/big.png", big)
    eq(b.set({ image = root .. "/big.png" }), nil, "real xclip: an image of 2 MB is set")
    eq(b.read("image"), "258x3", "real xclip: and read")
    eq(c:restore(), nil, "real xclip: put back")
    eq(b.read("text"), "Grüße\nzwei\n", "real xclip: the text is back")
  end)
  vim.env.DISPLAY, vim.env.WAYLAND_DISPLAY = env.DISPLAY, env.WAYLAND
  server:kill("sigterm")
  server:wait(10000)
  vim.fn.delete(root, "rf")
  ok(fine, "the real part ran: " .. tostring(err))
end
