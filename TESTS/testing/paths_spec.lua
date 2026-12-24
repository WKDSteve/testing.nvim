-- TESTS/testing/paths_spec.lua -- `testing.paths`: a typed directory is resolved once (`~`, `$NAME`), a real name
-- never. The variable is set for this spec only; a directory called `$TPATHS_ZQ` and the one its value names
-- (`tpaths-val`) lie side by side, and nothing may be read from the wrong one. The Windows spellings are plain text
-- cases (`win = true`), so they run on every system.

return function(H)
  local eq = H.eq
  local paths = require("testing.paths")
  local uv = vim.uv

  local VAR, VAL = "TPATHS_ZQ", "tpaths-val"
  local NAME = "$" .. VAR

  local base = vim.fs.normalize(assert(uv.fs_realpath(vim.fs.dirname(vim.fn.tempname()))))
    .. "/tpaths-"
    .. uv.os_getpid()
  local before = assert(uv.cwd())

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  local function entries(path, opts)
    local out = {}
    for name, kind in paths.dir(path, opts) do
      out[#out + 1] = kind .. " " .. name
    end
    table.sort(out)
    return out
  end

  local ok_all, err = pcall(function()
    uv.os_setenv(VAR, VAL)
    put(base .. "/" .. NAME .. "/mine.txt", "x")
    put(base .. "/" .. NAME .. "/sub/" .. NAME .. "/deep.txt", "x")
    put(base .. "/" .. NAME .. "/skipped/no.txt", "x")
    put(base .. "/" .. VAL .. "/other.txt", "x")
    put(base .. "/~/tilde.txt", "x")

    -- the premise: Neovim's own functions do resolve here
    eq(vim.fs.normalize(base .. "/" .. NAME), base .. "/" .. VAL, "vim.fs.normalize resolves")

    -- ── rtp: a real name on the runtimepath ────────────────────────────────────────────────────────────
    local lib = base .. "/rtp/" .. NAME .. "/lib"
    put(lib .. "/lua/tpaths_probe.lua", 'return "mine"')
    put(base .. "/rtp/" .. VAL .. "/lib/lua/tpaths_probe.lua", 'return "other"')
    eq(paths.rtp_dir(paths.rtp(lib)), lib, "rtp: there and back")
    eq(paths.rtp("C:/" .. NAME, { win = true }), "C:/" .. NAME, "rtp: Windows, as it is")
    if not require("testing.platform").is_windows() then
      local rtp_before = vim.o.rtp
      vim.opt.rtp:prepend(paths.rtp(lib))
      local got = { pcall(require, "tpaths_probe") }
      package.loaded["tpaths_probe"] = nil
      vim.o.rtp = rtp_before
      eq(got, { true, "mine" }, "rtp: require loads from the directory as it is written")
      -- the dependency resolver takes the entry for the directory it names, and does not add it twice
      local deps = require("testing.deps")
      deps.add_to_rtp(lib, true)
      deps.add_to_rtp(lib, true)
      local entries_of = vim.tbl_filter(function(p)
        return paths.rtp_dir(p) == lib
      end, vim.split(vim.o.rtp, ",", { plain = true }))
      vim.o.rtp = rtp_before
      eq(#entries_of, 1, "rtp: add_to_rtp puts it there once")
    end

    -- ── norm: a real name ──────────────────────────────────────────────────────────────────────────────
    eq(
      paths.norm(base .. "/" .. NAME .. "//a/./b/../"),
      base .. "/" .. NAME .. "/a",
      "norm: spelling"
    )
    eq(paths.norm(NAME), NAME, "norm: a relative name")
    eq(paths.norm("~"), "~", "norm: a directory called ~")
    eq(paths.norm("~/x"), "~/x", "norm: below a directory called ~")
    eq(paths.norm("~backup"), "~backup", "norm: a name that starts with ~")
    eq(paths.norm("/"), "/", "norm: the root")
    eq(paths.norm(""), "", "norm: nothing")
    local fast
    local timer = assert(uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      fast = { pcall(paths.norm, "a//b") }
    end)
    vim.wait(10000, function()
      return fast ~= nil
    end, 5)
    eq(fast, { true, "a/b" }, "norm: in a callback of vim.uv")

    -- ── root: no value and `.` are the working directory as it is ──────────────────────────────────────
    assert(uv.chdir(base .. "/" .. NAME))
    for _, input in ipairs({ ".", "", "./" }) do
      eq(paths.root(input), base .. "/" .. NAME, ("root(%q): the working directory"):format(input))
    end
    eq(paths.root(nil), base .. "/" .. NAME, "root(): the working directory")
    eq(paths.root("sub"), base .. "/" .. NAME .. "/sub", "root: relative to the working directory")
    eq(paths.root(".."), base, "root: the parent")

    -- ── root: what somebody typed is resolved, once ────────────────────────────────────────────────────
    assert(uv.chdir(base))
    local home = vim.fs.normalize(assert(uv.os_homedir()))
    eq(paths.root(NAME), base .. "/" .. VAL, "root: a typed $NAME is the variable")
    eq(paths.root(NAME .. "/x"), base .. "/" .. VAL .. "/x", "root: a typed $NAME/x")
    eq(paths.root("~"), home, "root: a typed ~ is the home directory")
    eq(paths.root("~/tpaths-x"), home .. "/tpaths-x", "root: a typed ~/x")
    eq(paths.root("./" .. "~"), base .. "/~", "root: ./~ is the directory called ~")
    eq(paths.root("$TPATHS_UNSET/x"), base .. "/$TPATHS_UNSET/x", "root: an unset variable stays")
    uv.os_setenv(VAR, "$TPATHS_TWICE")
    uv.os_setenv("TPATHS_TWICE", "wrong")
    eq(paths.root(NAME), base .. "/$TPATHS_TWICE", "root: a value is not resolved again")
    eq(
      paths.root("~/x", {
        home = base .. "/" .. NAME,
        exists = function()
          return false
        end,
      }),
      base .. "/" .. NAME .. "/x",
      "root: the home directory is a real name"
    )
    uv.os_setenv(VAR, VAL)

    -- ── root: an absolute value that exists was resolved by the shell or by us ─────────────────────────
    local mine = base .. "/" .. NAME
    eq(paths.root(mine), mine, "root: an existing absolute path is taken as it is")
    eq(paths.root(paths.root(mine)), mine, "root: twice is once")
    eq(
      paths.root(base .. "/" .. NAME .. "/none"),
      base .. "/" .. VAL .. "/none",
      "root: an absolute path that does not exist is resolved"
    )

    -- ── dir ────────────────────────────────────────────────────────────────────────────────────────────
    eq(entries(mine), { "directory skipped", "directory sub", "file mine.txt" }, "dir: one level")
    eq(
      entries(mine, {
        depth = 3,
        skip = function(rel)
          return rel ~= "skipped"
        end,
      }),
      {
        "directory skipped",
        "directory sub",
        "directory sub/" .. NAME,
        "file mine.txt",
        "file sub/" .. NAME .. "/deep.txt",
      },
      "dir: depth and skip"
    )
    eq(#entries(mine, { depth = 2 }), 5, "dir: depth is a limit")
    -- a link to a directory (Windows may refuse to make one)
    if uv.fs_symlink(mine .. "/sub", mine .. "/skipped/link", { dir = true }) then
      local function deep(follow)
        return vim.tbl_contains(
          entries(mine, { depth = 9, follow = follow }),
          "file skipped/link/" .. NAME .. "/deep.txt"
        )
      end
      eq({ deep(nil), deep(true) }, { false, true }, "dir: a link is entered with follow only")
      uv.fs_unlink(mine .. "/skipped/link")
    end
    eq(entries("~"), { "file tilde.txt" }, "dir: a directory called ~")
    eq(entries(base .. "/none"), {}, "dir: a missing directory has no entries")
    local iter = paths.dir(base .. "/none")
    eq({ iter(), iter() }, {}, "dir: the end stays the end")
    -- the same answer as vim.fs.dir where nothing can be resolved
    local want = {}
    for name, kind in vim.fs.dir(base .. "/" .. VAL .. "/..", { depth = 5 }) do
      want[#want + 1] = kind .. " " .. name
    end
    table.sort(want)
    eq(entries(base, { depth = 5 }), want, "dir: as vim.fs.dir")

    -- ── Windows, as text ───────────────────────────────────────────────────────────────────────────────
    local function win(cwd)
      return {
        win = true,
        cwd = cwd,
        home = [[C:\Users\me]],
        getenv = function(name)
          return name == VAR and [[D:\val]] or nil
        end,
        exists = function(path)
          return path == "C:/r/" .. NAME or path == "//server/share/" .. NAME
        end,
      }
    end
    local w = win([[c:\r\]] .. NAME)
    eq(paths.norm([[c:\r\]] .. NAME .. [[\a\..\b\]], w), "C:/r/" .. NAME .. "/b", "win norm: drive")
    eq(paths.norm([[\\server\share\]] .. NAME, w), "//server/share/" .. NAME, "win norm: UNC")
    eq(paths.norm([[~\x]], w), "~/x", "win norm: a directory called ~")
    eq(paths.root(".", w), "C:/r/" .. NAME, "win root: the working directory")
    eq(paths.root([[sub\x]], w), "C:/r/" .. NAME .. "/sub/x", "win root: relative")
    eq(paths.root([[..\x]], w), "C:/r/x", "win root: the parent")
    eq(paths.root([[~\x]], w), "C:/Users/me/x", "win root: a typed ~")
    eq(paths.root(NAME .. [[\x]], w), "D:/val/x", "win root: a typed $NAME with a drive")
    eq(paths.root([[C:\r\]] .. NAME, w), "C:/r/" .. NAME, "win root: an existing path")
    eq(
      paths.root([[\\server\share\]] .. NAME, w),
      "//server/share/" .. NAME,
      "win root: existing UNC"
    )
    eq(paths.root([[\\server\share\a]], w), "//server/share/a", "win root: UNC")
    eq(paths.root([[\x]], w), "C:/x", "win root: the root of the drive")
    local unc = win([[\\server\share\]] .. NAME)
    eq(paths.root(".", unc), "//server/share/" .. NAME, "win root: a UNC working directory")
    eq(paths.root("x", unc), "//server/share/" .. NAME .. "/x", "win root: relative to it")
  end)

  uv.chdir(before)
  uv.os_unsetenv(VAR)
  uv.os_unsetenv("TPATHS_TWICE")
  vim.fn.delete(base, "rf")
  assert(ok_all, err)
end
