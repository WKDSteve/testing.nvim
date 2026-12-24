-- TESTS/testing/literal_repo_spec.lua -- a repository whose directory is really called `$NAME` beside one that is called
-- as the value of the variable. Every command runs in the first and leaves the second alone; what is typed still
-- resolves `$VAR`, once. One child process per command: the paths come from a real working directory and a real command line.
-- @cache-allow time processes
-- @cache-inputs scripts/testing.lua
return function(H)
  local eq, ok, has = H.eq, H.ok, H.has
  local uv = vim.uv
  local paths = require("testing.paths")

  local VAR, VAL = "TLIT_REPO", "tlit_val"
  local NAME = "$" .. VAR
  local base = paths.norm(assert(uv.fs_realpath(vim.fs.dirname(vim.fn.tempname()))))
    .. "/tlit-"
    .. uv.hrtime()
  local mine, other = base .. "/" .. NAME, base .. "/" .. VAL
  local here = paths.norm(assert(uv.cwd()))
  local nvim = vim.v.progpath

  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function get(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local text = f:read("*a"):gsub("\r", "")
    f:close()
    return text
  end
  ---Every file below `dir` with its text, git's own left out.
  local function tree(dir)
    local out = {}
    for name, kind in
      paths.dir(dir, {
        depth = 8,
        skip = function(rel)
          return rel ~= ".git"
        end,
      })
    do
      if kind == "file" then
        out[name] = get(dir .. "/" .. name)
      end
    end
    return out
  end

  local env = {
    [VAR] = VAL,
    TLIT_BASE = base,
    GIT_CONFIG_NOSYSTEM = "1",
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
    XDG_STATE_HOME = base .. "/xdg/state",
    XDG_DATA_HOME = base .. "/xdg/data",
    XDG_CONFIG_HOME = base .. "/xdg/config",
    XDG_CACHE_HOME = base .. "/xdg/cache",
    TESTING_TRUST = "1",
    TESTING_QUEUE = "off",
    -- beside other work a run with its low priority gets no CPU and passes the limit of `run`
    TESTING_PRIORITY = "normal",
  }
  local function run(cmd, cwd)
    local res = vim.system(cmd, { cwd = cwd, env = env, text = true }):wait(120000)
    return res.code, ((res.stdout or "") .. (res.stderr or "")):gsub("\r", "")
  end
  local function git(dir, ...)
    local code, text = run({ "git", "-C", dir, ... })
    assert(code == 0, text)
    return text
  end
  local function commit(dir)
    git(dir, "add", "-A")
    git(dir, "commit", "-q", "--allow-empty", "-m", "fixture")
  end
  ---The command line of this checkout, started in `cwd` (default: the repository called `$NAME`).
  local function cli(args, cwd)
    local cmd =
      { nvim, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", here .. "/scripts/testing.lua" }
    return run(vim.list_extend(cmd, args), cwd or mine)
  end

  local function body()
    put(
      base .. "/gitconfig",
      "[user]\n\tname = t\n\temail = t@example.invalid\n[init]\n\tdefaultBranch = main\n"
    )
    for dir, word in pairs({ [mine] = "mine", [other] = "other" }) do
      vim.fn.mkdir(dir, "p")
      git(dir, "init", "-q")
      put(dir .. "/lua/proj/init.lua", ("return { only_%s = function() end }\n"):format(word))
      put(
        dir .. "/TESTS/a_spec.lua",
        'describe("x", function()\n  it("y", function() assert.is_true(true) end)\nend)\n'
      )
      put(dir .. "/TESTS/sheets/features.lua", 'return { { id = "f.one", title = "F" } }\n')
      put(dir .. "/scripts/minimal_init.lua", "vim.opt.rtp:append(vim.fn.getcwd())\n")
      put(
        dir .. "/.github/workflows/ci.yml",
        "name: CI\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n"
          .. "      - uses: actions/checkout@v5\n"
          .. "      - run: nvim --headless -c \"PlenaryBustedDirectory TESTS { minimal_init = 'scripts/minimal_init.lua' }\"\n"
      )
      commit(dir)
    end

    local summary = "ci repos: RED 1/2"
    local before = tree(other)
    -- every part is looked at, also after a red one
    local failed = {}
    local function part(name, fn)
      local fine, why = pcall(fn)
      if not fine then
        failed[#failed + 1] = name .. ": " .. tostring(why)
      end
    end

    part("migrate apply", function()
      local code, text
      -- migrate apply: writes four files and deletes the old init
      code, text = cli({ "migrate", "apply" })
      eq(code, 0, "migrate apply: " .. text)
      ok(get(mine .. "/.testing.lua"), "migrate apply writes in the repository it runs in")
      ok(get(mine .. "/TESTS/minimal_init.lua"), "... its new init")
      eq(get(mine .. "/scripts/minimal_init.lua"), nil, "... and deletes the old one there")
      eq(tree(other), before, "migrate apply leaves the other repository alone")
    end)

    part("sheets new and accept", function()
      local code, text
      -- a new sheet
      code, text = cli({ "sheets", "new", "--feature", "f.one" })
      eq(code, 0, "sheets new: " .. text)
      ok(
        get(mine .. "/TESTS/sheets/f.one.sheet.lua"),
        "sheets new writes in the repository it runs in"
      )
      put(
        base .. "/draft.lua",
        'return { id = "s1", title = "t", task = "a/b", engine = "rpc", steps = { { lua = "return 1" } } }\n'
      )
      code, text =
        cli({ "sheets", "accept", "--task", "a/b", "--from", base .. "/draft.lua", "--repo", "." })
      eq(code, 0, "sheets accept: " .. text)
      ok(get(mine .. "/TESTS/sheets/s1.sheet.lua"), "sheets accept as well")
      eq(tree(other), before, "neither writes in the other one")
      vim.fn.delete(mine .. "/TESTS/sheets/f.one.sheet.lua")
    end)

    part("sheets run", function()
      local code, text
      -- the child editor of a sheet: its working directory, its project, its `require`
      for dir, word in pairs({ [mine] = "mine", [other] = "other" }) do
        put(
          dir .. "/.testing.lua",
          'return { plugin = "proj", minit = "TESTS/minimal_init.lua" }\n'
        )
        put(
          dir .. "/TESTS/minimal_init.lua",
          get(mine .. "/TESTS/minimal_init.lua") or get(other .. "/TESTS/minimal_init.lua")
        )
        put(
          dir .. "/TESTS/sheets/z1.sheet.lua",
          ('return { id = "z1", title = "t", engine = "rpc", steps = { { expect = "%s" } } }\n'):format(
            word == "mine" and "false" or "true"
          )
        )
        put(
          dir .. "/TESTS/sheets/z2.sheet.lua",
          ([[return { id = "z2", title = "t", engine = "rpc", steps = {
            { expect = "vim.fs.basename(vim.uv.cwd()) == '%s'" },
            { expect = "require('proj').only_%s ~= nil" } } }
  ]]):format(vim.fs.basename(dir), word)
        )
      end
      code, text = cli({ "sheets", "run", "--sheet", "z1", "--root", "." })
      eq(code, 1, "sheets run: the red sheet is the one of this repository: " .. text)
      if require("testing.platform").is_windows() then
        print("n/a  Windows: a backslash cannot protect the `$` of a runtimepath entry")
      else
        code, text = cli({ "sheets", "run", "--sheet", "z2", "--root", "." })
        eq(code, 0, "the child starts and loads its modules here: " .. text)
      end
    end)

    part("perf", function()
      local code, text
      -- the measured repository
      code, text = cli({ "perf", "--json", base .. "/perf.json" })
      local perf = get(base .. "/perf.json") or text
      ok(
        perf:find(NAME, 1, true) and not perf:find("/" .. VAL .. '"', 1, true),
        "perf measures this one: " .. code
      )
    end)

    part("surface", function()
      local code, text
      -- the surface of this one, not of the other
      if not require("testing.platform").is_windows() then
        code, text = cli({ "surface", "--json" })
        has(text, "only_mine", "surface reads this repository (exit " .. code .. ")")
        ok(not text:find("only_other", 1, true), "surface does not read the other one")
      end
    end)

    part("ci --repos-root", function()
      local code, text
      -- ci --repos-root: this one is red, the green one beside it does not hide it
      for dir, exit in pairs({ [mine] = 1, [other] = 0 }) do
        put(
          dir .. "/.testing.lua",
          'return { plugin = "proj", ci = { default = "full", profiles = { full = { "s" } }, steps = { s = { run = { "nvim", "-u", "NONE", "-i", "NONE", "-l", "step.lua" } } } } }\n'
        )
        put(dir .. "/step.lua", ("os.exit(%d)\n"):format(exit))
        commit(dir)
      end
      code, text = cli({ "ci", "--repos-root=." }, base)
      eq(code, 1, "ci --repos-root is red: " .. text)
      has(text, summary, "... one of two")
      ok(text:find("%$" .. VAR .. "%s+not proven%s+red"), "... and names the red one: " .. text)
    end)

    part("typed", function()
      local code, text
      -- typed: `$VAR` resolves, once
      code, text = cli({ "ci", "--repos-root=$TLIT_BASE" }, here)
      eq(
        { code, text:find(summary, 1, true) ~= nil },
        { 1, true },
        "a typed $VAR is resolved: " .. text
      )
      code, text = cli({ "list", "$TLIT_BASE/" .. VAL }, here)
      eq(code, 0, "a typed $VAR in front of a name: " .. text)
      code, text = cli({ "sheets", "run", "--sheet", "z1", "--root", mine }, here)
      eq(code, 1, "an absolute directory that exists is taken as written: " .. text)
    end)

    part("cache-clear", function()
      local code, text
      -- the cache: its key is made by lib.nvim
      uv.os_setenv(VAR, VAL)
      local key = require("lib.nvim.fs.project_key")(mine)
      if type(key) ~= "string" or not key:find(VAR, 1, true) then
        print(
          "n/a  this lib.nvim resolves `$NAME` in the key of a project: --cache-clear is not looked at"
        )
      else
        for _, dir in ipairs({ mine, other }) do
          put(dir .. "/.testing.lua", 'return { roots = { "TESTS" }, cache = {} }\n')
          vim.fn.delete(dir .. "/TESTS/minimal_init.lua")
        end
        cli({ ".", "--cached" }, other)
        code, text = cli({ ".", "--cache-clear" })
        eq(code, 0, "--cache-clear: " .. text)
        code, text = cli({ ".", "--cached" }, other)
        ok(
          code == 0
            and (text:find("1 cached, not run", 1, true) or text:find("| 1 from cache", 1, true)),
          "--cache-clear leaves the cache of the other repository: " .. text
        )
      end
    end)

    assert(#failed == 0, table.concat(failed, "\n"))
  end

  local ok_all, err = xpcall(body, debug.traceback)
  uv.os_unsetenv(VAR)
  vim.fn.delete(base, "rf")
  assert(ok_all, err)
end
