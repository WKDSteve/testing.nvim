-- TESTS/testing/sheet_clipboard_wayland_spec.lua -- the clipboard of a Wayland desktop in a suite: a child editor has a
-- runtime folder of its own, the socket of the compositor lies in the one its parent had. Where the harness finds the
-- socket, that `wl-copy` and `wl-paste` get it, and that the editor of a sheet with `clipboard = "real"` does while the
-- one of any other sheet does not. With stand-ins for both tools that look for the socket as libwayland does; the
-- "compositor" is a plain file of the spec's own, so nothing here can reach the clipboard of the desktop.
-- @cache-allow spawn time processes
---@diagnostic disable: missing-fields, need-check-nil
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local linux = require("testing.sheet.clipboard_linux")

  local root = vim.fs.normalize(vim.fn.tempname()) .. "-wayland"
  local real, private = root .. "/real", root .. "/private"
  for _, dir in ipairs({ real, private, root .. "/bin", root .. "/store" }) do
    vim.fn.mkdir(dir, "p")
  end
  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local NAME = "wayland-spec"
  write(real .. "/" .. NAME, "")
  write(root .. "/minit.lua", "")

  -- 1. where the socket is ----------------------------------------------------------------------------------------------
  local function socket(env)
    return linux.socket(function(name)
      return env[name]
    end)
  end
  eq(
    socket({
      WAYLAND_DISPLAY = NAME,
      XDG_RUNTIME_DIR = private,
      TESTING_OUTER_XDG_RUNTIME_DIR = real,
    }),
    real .. "/" .. NAME,
    "a child of a suite: below the runtime folder of its parent"
  )
  eq(
    socket({ WAYLAND_DISPLAY = NAME, XDG_RUNTIME_DIR = real }),
    real .. "/" .. NAME,
    "outside a suite: below the runtime folder"
  )
  eq(
    socket({
      WAYLAND_DISPLAY = NAME,
      XDG_RUNTIME_DIR = private,
      TESTING_OUTER_XDG_RUNTIME_DIR = "",
    }),
    nil,
    "the parent had none"
  )
  eq(
    socket({ WAYLAND_DISPLAY = "/run/x/wayland-1", XDG_RUNTIME_DIR = private }),
    "/run/x/wayland-1",
    "an absolute path stays"
  )
  eq(socket({ XDG_RUNTIME_DIR = real }), nil, "no Wayland")
  eq(socket({ WAYLAND_DISPLAY = "", XDG_RUNTIME_DIR = real }), nil, "an empty name is none")

  if not require("testing.sheet.clipboard").is_linux() then
    vim.fn.delete(root, "rf")
    print("n/a  the tools of a Linux desktop: this is another system")
    return
  end

  -- 2. the tools and the editor of a sheet ------------------------------------------------------------------------------
  local function script(name, text)
    write(root .. "/bin/" .. name, "#!/bin/sh\nS=" .. root .. "/store\n" .. [[
case "$WAYLAND_DISPLAY" in /*) at=$WAYLAND_DISPLAY ;; *) at=$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ;; esac
[ -e "$at" ] || { echo "Failed to connect to a Wayland server: No such file or directory" >&2; exit 1; }
]] .. text)
    assert(vim.uv.fs_chmod(root .. "/bin/" .. name, 493)) -- 0755
  end
  script(
    "wl-paste",
    [[
[ -s "$S/data" ] || { echo "Nothing is copied" >&2; exit 1; }
[ "$1" = "--list-types" ] && { printf 'text/plain\nUTF8_STRING\n'; exit 0; }
cat "$S/data"
]]
  )
  script(
    "wl-copy",
    [[
[ "$1" = "--clear" ] && { : >"$S/data"; exit 0; }
cat >"$S/data"
]]
  )

  -- this editor stands for the child of a suite; no X server either, so no other tool is a way out
  local set = {
    PATH = root .. "/bin:" .. vim.env.PATH,
    WAYLAND_DISPLAY = NAME,
    XDG_RUNTIME_DIR = private,
    TESTING_OUTER_XDG_RUNTIME_DIR = real,
  }
  local kept = { DISPLAY = vim.env.DISPLAY }
  for name, value in pairs(set) do
    kept[name] = vim.env[name]
    vim.env[name] = value
  end
  vim.env.DISPLAY = nil

  local fine, err = pcall(function()
    local b = linux.backend()
    write(root .. "/store/data", "mine")
    eq({ b.read("text") }, { "mine" }, "wl-paste finds the compositor")
    eq(b.set({ text = "Grüße\n" }), nil, "wl-copy does")
    eq({ b.read("text") }, { "Grüße\n" }, "what was written is there")

    local sheet = require("testing.sheet")
    local function run(fields, steps)
      local s, serr = sheet.validate(vim.tbl_extend("force", {
        id = "clip.wayland",
        title = "the clipboard of a Wayland desktop",
        engine = "rpc",
        minit = root .. "/minit.lua",
        steps = steps,
      }, fields))
      assert(s, serr)
      local session = require("testing.sheet.session").open(s, {
        root = root,
        -- the gate of the real clipboard is closed on CI; what this runs on is the spec's own
        getenv = function(name)
          return name ~= "CI" and vim.uv.os_getenv(name) or nil
        end,
        clipboard_backend = fields.clipboard and linux.backend() or nil,
      })
      while session:peek() do
        session:step()
      end
      session:close()
      return session:result()
    end
    write(root .. "/store/data", "mine")
    local r = run({ clipboard = "real" }, {
      { copy = "from outside" },
      { expect = "vim.fn.getreg('+') == 'from outside'" },
      { lua = "vim.fn.setreg('+', 'from the editor')" },
      { clipboard = "text", match = "^from the editor$" },
    })
    eq({ r.status, r.failures }, { "pass", {} }, "a sheet with the real clipboard")
    eq({ b.read("text") }, { "mine" }, "and what the clipboard held is back")

    r = run({}, { { expect = ("vim.env.WAYLAND_DISPLAY == %q"):format(NAME) } })
    eq({ r.status, r.failures }, { "pass", {} }, "any other sheet: the name alone, no socket")
  end)
  for name in pairs(set) do
    vim.env[name] = kept[name]
  end
  vim.env.DISPLAY = kept.DISPLAY
  vim.fn.delete(root, "rf")
  ok(fine, "the part with the stand-ins ran: " .. tostring(err))
end
