-- TESTS/testing/drive_root_spec.lua -- the root of a drive (`C:/`) or of the disk (`/`) named as a project. `C:` without
-- its slash is the working directory of that drive: `testing trust check C:/` answered for the directory it was started
-- in. Nothing here runs a project, and the trust store is one of this spec.

---@diagnostic disable: need-check-nil

return function(H)
  local eq, ok, has = H.eq, H.ok, H.has
  local paths = require("testing.paths")
  local trust = require("testing.trust")
  local uv = vim.uv or vim.loop

  local before = assert(uv.cwd())
  local base = paths.norm(assert(uv.fs_realpath(vim.fs.dirname(vim.fn.tempname()))))
    .. "/drive-root"
  local here = base .. "/here"
  vim.fn.mkdir(here, "p")
  assert(uv.chdir(here))
  local ROOT = here:match("^%a:/") or "/"
  local store = base .. "/state/trust.json"

  local all_ok, err = pcall(function()
    -- ------------------------------------------------------------------------------------------ the spelling
    for path, want in pairs({
      ["C:/"] = "C:/",
      ["/"] = "/",
      ["C:/a"] = "C:/a",
      ["C:/a/"] = "C:/a",
      ["/a/"] = "/a",
      ["//server/share/"] = "//server/share",
    }) do
      eq(paths.trim(path), want, "trim " .. path)
    end
    eq(paths.below("C:/"), "C:/", "below a drive: one slash")
    eq(paths.below("/"), "/", "below the disk: one slash")
    eq(paths.below("C:/a"), "C:/a/", "below a directory")

    local win = {
      win = true,
      cwd = "D:/work",
      exists = function()
        return true
      end,
    }
    eq(paths.project("C:/", win), "C:/", "project: a drive")
    eq(paths.project([[c:\]], win), "C:/", "project: a drive with a backslash")
    eq(paths.project([[C:\a\]], win), "C:/a", "project: a directory loses its slash")
    eq(
      paths.project([[\\server\share\]], win),
      "//server/share",
      "project: a share loses its slash"
    )
    eq(paths.project(nil, win), "D:/work", "project: nothing is the working directory")
    if paths.norm([[a\b]]) == "a/b" then
      -- only the system knows the working directory of a drive
      eq(
        paths.project(ROOT:sub(1, 2)),
        here,
        "project: `C:` is the working directory of that drive"
      )
    end
    eq(paths.project(ROOT), ROOT, "project: the root of this system")

    -- ------------------------------------------------------------------------------- trust: the working directory is
    -- trusted, the root above it is not
    local lines
    local sv = {
      cwd = here,
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function(s)
        lines[#lines + 1] = s
      end,
    }
    ---@param env table<string, string>
    ---@param ... string
    ---@return integer code, string text
    local function run(env, ...)
      lines = {}
      local code = trust.main({ ... }, sv, { env = env, store = store })
      return code, table.concat(lines, "\n")
    end
    local only_here = { [trust.ENV_ROOTS] = here }
    local code, text = run(only_here, "check", here)
    eq(code, 0, "check: the working directory is trusted: " .. text)
    code, text = run(only_here, "check", ROOT)
    eq(code, 1, "check: the root is not: " .. text)
    has(text, ROOT .. " " .. trust.REFUSED, "check: the answer names the root")

    code, text = run({}, "add", ROOT)
    eq(code, 0, "add: " .. text)
    local entries = trust.read(store)
    eq(#entries, 1, "add: one entry")
    eq(entries[1].root, ROOT, "add: the entry is the root, not the working directory")
    eq(run({}, "check", ROOT), 0, "check: the stored root is trusted")
    eq(run({}, "check", here), 1, "check: the directory below it is not")

    ok(trust.add(here, { env = {}, store = store }), "both are stored")
    eq(run({}, "revoke", ROOT), 0, "revoke")
    entries = trust.read(store)
    eq(#entries, 1, "revoke: one entry is left")
    eq(entries[1].root, trust.key(here), "revoke: it is the working directory")

    -- the gate of a run asks about the root that was named (`--file`: a workstation takes chosen files only)
    lines = {}
    local seen
    code = require("testing.cli").main({ "run", ROOT, "--file=no_such_spec" }, {
      out = sv.out,
      err = sv.err,
      trust = { env = only_here, store = store },
      discover = {
        discover = function(root)
          seen = root
          error("not reached: the root is not trusted")
        end,
      },
    })
    eq(code, 2, "cli: an untrusted root is refused")
    eq(seen, nil, "cli: nothing was looked for")
    has(table.concat(lines, "\n"), ROOT .. " " .. trust.REFUSED, "cli: the refusal names the root")

    -- "only this time" is asked for the root and spent by the root
    local prompt = require("testing.bindings.trust_prompt")
    prompt.allow_once(ROOT)
    eq(prompt.take_once(here), false, "once: not for the working directory")
    eq(prompt.take_once(ROOT), true, "once: for the root")

    -- ------------------------------------------------------------------------------------------ what comes after it
    eq(require("testing.bindings.usrcmds").resolve_root(ROOT), ROOT, ":Testing takes the root")
    local found = require("testing.discover").discover(ROOT, {
      roots = { "no-such-directory-of-testing" },
      include_legacy = false,
      legacy = {},
      scan_lua_dir = false,
      case_insensitive = false,
    })
    eq(found.root, ROOT, "discover keeps the root")
    local lint = require("testing.lint")
    eq(lint.relative(ROOT, ROOT .. "a/b.lua"), "a/b.lua", "lint: a path below the root")
    eq(lint.relative(ROOT, "a/b.lua"), "a/b.lua", "lint: a relative path")
    -- a run of no file keeps the project it was asked for, in this process and as the parent of children
    for _, driver in ipairs({ "inproc", "isolated" }) do
      local done = require("testing.run." .. driver).run({ root = ROOT, files = {}, dialect = "a" })
      eq(done.result.run.project_key, ROOT, driver .. ": the result is one of the root")
    end
    -- the text of a result: `<repo>` stands for the root, not for the working directory
    has(
      require("testing.core.result").normalize(here .. "/x.lua", { repo = ROOT }),
      "drive-root/here/x.lua",
      "a text keeps what is below the root"
    )

    -- the commands that read a named project
    local fs = require("testing.conformance.fsx").new(ROOT)
    eq(fs.root, ROOT, "conformance reads the root")
    eq(fs:abs("a/b.lua"), ROOT .. "a/b.lua", "conformance: a path below it")
    local asked
    local callers_code = require("testing.callers").main({ ROOT }, {
      cwd = here,
      out = sv.out,
      err = sv.err,
      callers_io = {
        git = function(dir)
          asked = dir
        end,
      },
    })
    eq(asked, ROOT, "callers asks git about the root")
    eq(callers_code, require("testing.callers").EXIT_FAILED, "callers: it is no checkout")
  end)

  uv.chdir(before)
  vim.fn.delete(base, "rf")
  assert(all_ok, err)
end
