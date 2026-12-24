-- TESTS/testing/sheet_user_config_spec.lua -- `config = "user"`: a sheet on the user's installed config, read only.
-- A config and a data folder made here stand in for the user's; a fake lazy.nvim does what the real one would do
-- with the switches it is given (install into the plugin folder, write the lock file, reset the runtimepath), so
-- the proof that both folders are unchanged after a run means something.
-- @cache-allow processes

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
      msg .. " (got " .. tostring(haystack):sub(1, 1200) .. ")"
    )
  end
  local sheet = require("testing.sheet")
  local uc = require("testing.child.user_config")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-uc"
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
    return path
  end
  local root, config, data = base .. "/project", base .. "/user/nvim", base .. "/user/nvim-data"
  write(root .. "/TESTS/minimal_init.lua", "vim.o.swapfile = false\n")

  -- the user's config: lazy.nvim bootstrapped as people do, a module of its own, a plugin/ file
  write(
    config .. "/init.lua",
    [[
vim.loader.enable()
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
  error("would clone lazy.nvim into " .. lazypath)
end
vim.opt.rtp:prepend(lazypath)
require("lazy").setup({ { "x/y" } }, {
  install = { missing = true },
  checker = { enabled = true },
  change_detection = { enabled = true },
  performance = { rtp = { reset = true } },
})
vim.g.user_config_mod = require("myconf").value
-- as mason does on a start whose cache does not know the last refresh: the registry is written again
local mason = vim.fn.stdpath("data") .. "/mason"
vim.g.mason_tool = vim.uv.fs_stat(mason .. "/packages/tool/tool.txt") ~= nil
vim.fn.writefile({ "refreshed" }, mason .. "/registries/r/registry.json")
]]
  )
  write(config .. "/lua/myconf.lua", "return { value = 42 }\n")
  write(config .. "/plugin/mine.lua", "vim.g.user_plugin_dir_ran = true\n")
  write(config .. "/lazy-lock.json", "{}\n")
  write(
    data .. "/lazy/lazy.nvim/lua/lazy/init.lua",
    [[
local M = {}
function M.setup(spec, opts)
  -- lazy.nvim's rule: a first table with `spec` is the options, the second argument is not read
  if type(spec) == "table" and spec.spec then
    opts = spec
  end
  vim.g.fake_lazy = {
    missing = opts.install.missing,
    checker = opts.checker.enabled,
    change = opts.change_detection.enabled,
    lockfile = opts.lockfile,
  }
  -- what lazy.nvim does with these switches
  if opts.install.missing ~= false then
    vim.fn.mkdir(vim.fn.stdpath("data") .. "/lazy/y", "p")
  end
  vim.fn.writefile({ '{ "y": "abc" }' }, opts.lockfile or (vim.fn.stdpath("config") .. "/lazy-lock.json"))
  if opts.performance.rtp.reset then
    local rtp = { vim.fn.stdpath("config"), vim.env.VIMRUNTIME }
    vim.list_extend(rtp, opts.performance.rtp.paths or {})
    vim.o.rtp = table.concat(rtp, ",")
  end
end
-- as lazy.nvim's own init.lua: every other key is one of its commands, a function (so any field read on the module,
-- a mark of testing.nvim's too, is never nil)
return setmetatable(M, {
  __index = function(_, key)
    return function()
      error("lazy." .. tostring(key) .. " is a command of the fake")
    end
  end,
})
]]
  )
  write(data .. "/site/pack/p/start/px/plugin/px.lua", "vim.g.pack_px = true\n")
  write(data .. "/other/keep.txt", "not linked\n")
  write(data .. "/mason/packages/tool/tool.txt", "an installed tool\n")
  write(data .. "/mason/registries/r/registry.json", "the registry\n")

  -- a second config: a bootstrap that asks for lazy.nvim before it is on the runtimepath, and setup({ spec = ... }, {})
  local config2 = base .. "/user2/nvim"
  write(
    config2 .. "/init.lua",
    [[
vim.g.early_lazy = pcall(require, "lazy")
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
vim.opt.rtp:prepend(lazypath)
require("lazy").setup({
  spec = { { "x/y" } },
  install = { missing = true },
  checker = { enabled = true },
  change_detection = { enabled = true },
  performance = { rtp = { reset = false } },
}, {})
]]
  )

  ---Every file below a folder with its size and time: what a run must not change.
  local function tree(dir)
    local out = {}
    for name, kind in vim.fs.dir(dir, { depth = 20 }) do
      local st = vim.uv.fs_stat(dir .. "/" .. name)
      out[name] = kind
        .. ":"
        .. (st and (st.size .. ":" .. st.mtime.sec .. "." .. st.mtime.nsec) or "?")
    end
    return out
  end

  local env = { TESTING_USER_CONFIG = config, TESTING_USER_DATA = data }
  local function getenv(name)
    return env[name]
  end

  -- 1. where it is ---------------------------------------------------------------------------------------------------
  do
    local found = uc.locate(getenv)
    eq(
      found and { found.config, found.data, found.init },
      { config, data, config .. "/init.lua" },
      "named"
    )
    local win = uc.locate(function(n)
      return ({ LOCALAPPDATA = base .. "/user" })[n]
    end, true)
    eq(win and win.config, config, "Windows: LOCALAPPDATA/nvim")
    eq(win and win.data, data, "... and nvim-data")
    -- without the named folders the default places follow the caller's NVIM_APPNAME, as Neovim itself does
    vim.fn.mkdir(base .. "/user/lazyvim", "p")
    vim.fn.writefile({ "-- lazyvim" }, base .. "/user/lazyvim/init.lua")
    local function by_app(is_win, app)
      local u = uc.locate(function(n)
        return ({
          LOCALAPPDATA = base .. "/user",
          XDG_CONFIG_HOME = base .. "/user",
          XDG_DATA_HOME = base .. "/user",
          NVIM_APPNAME = app,
        })[n]
      end, is_win)
      return u and { u.config, u.data }
    end
    eq(
      by_app(true, "lazyvim"),
      { base .. "/user/lazyvim", base .. "/user/lazyvim-data" },
      "Windows: NVIM_APPNAME"
    )
    eq(
      by_app(false, "lazyvim"),
      { base .. "/user/lazyvim", base .. "/user/lazyvim" },
      "XDG: NVIM_APPNAME"
    )
    eq(by_app(true, ""), { config, data }, "Windows: empty NVIM_APPNAME is nvim")
    -- scripts/test.sh exports NVIM_APPNAME="<plugin>-tests" for its own sandbox: not a user's config, so nvim
    eq(
      by_app(true, "testing-nvim-tests"),
      { config, data },
      "Windows: the runner's own app name is nvim"
    )
    eq(
      by_app(false, "lib-nvim-tests"),
      { base .. "/user/nvim", base .. "/user/nvim" },
      "XDG: the runner's own app name is nvim"
    )
    local _, why = uc.locate(function(n)
      return ({ XDG_CONFIG_HOME = base .. "/nowhere", XDG_DATA_HOME = base })[n]
    end, false)
    has(why, "no user config at " .. base .. "/nowhere/nvim", "no init there: why")
    local _, ci = uc.locate(function(n)
      return ({ CI = "true", TESTING_USER_CONFIG = config, TESTING_USER_DATA = data })[n]
    end)
    has(ci, "on CI a sheet never reads a user's config", "never on CI")
    eq(uc.child_data("/s/data", "nvim", true), "/s/data/nvim-data", "the data folder of the child")
    -- the app name of the child: the caller's NVIM_APPNAME (not empty), else nvim; never the config's folder name
    local function appname(value)
      local u = uc.locate(function(n)
        return ({ TESTING_USER_CONFIG = config, TESTING_USER_DATA = data, NVIM_APPNAME = value })[n]
      end)
      return u and u.appname
    end
    eq(
      { appname(nil), appname(""), appname("lazyvim") },
      { "nvim", "nvim", "lazyvim" },
      "the app name"
    )
    local cwd = vim.fn.getcwd()
    vim.fn.chdir(base)
    local rel = uc.locate(function(n)
      return ({ TESTING_USER_CONFIG = "user/nvim", TESTING_USER_DATA = "user/nvim-data" })[n]
    end)
    vim.fn.chdir(cwd)
    -- compared as real paths: on macOS the temp folder `/var/...` is `/private/var/...` from inside it
    local function real(p)
      return p and vim.fs.normalize(vim.uv.fs_realpath(p) or p)
    end
    eq(
      rel and { real(rel.config), real(rel.data) },
      { real(config), real(data) },
      "a relative path is made absolute"
    )
    ok(rel and (rel.config:match("^%a:/") or rel.config:sub(1, 1) == "/"), "... absolute")
  end

  -- 2. the shape --------------------------------------------------------------------------------------------------------
  do
    local function v(t)
      return sheet.validate(
        vim.tbl_extend("force", { id = "a", title = "T", steps = { { keys = "x" } } }, t)
      )
    end
    ok(v({ config = "user" }), "config = user")
    local _, e1 = v({ config = "mine" })
    has(e1, 'config: "user"', "only user")
    local _, e2 = v({ config = "user", minit = "x.lua" })
    has(e2, "no minit", "not with a minit")
    local _, e3 = v({ config = "user", engine = "browser", steps = { { open = "x" } } })
    has(e3, "config belongs to an rpc sheet", "rpc only")
  end

  -- 2b. a sandbox inside a child's sandbox -----------------------------------------------------------------------------
  do
    ok(not uc.nested("C:/T/nvim.0/ab12/testing-child-5-1"), "a child of this editor: not nested")
    ok(
      uc.nested("C:\\T\\nvim.0\\ab12\\testing-child-1-1\\tmp\\nvim.0\\cd34\\testing-child-2-3"),
      "inside a child's sandbox: nested"
    )
  end

  -- 3. a run on it, read only ---------------------------------------------------------------------------------------
  do
    local before_config, before_data = tree(config), tree(data)
    local s = assert(sheet.validate({
      id = "uc.real",
      title = "On the user's config",
      config = "user",
      sizes = { { rows = 10, cols = 60 } },
      steps = {
        { expect = "vim.g.user_config_mod == 42", note = "its init ran, its lua/ is found" },
        {
          expect = "vim.env.TESTING_UC_PROBE == 'from the caller'",
          note = "the caller's environment, not the allow-list",
        },
        {
          expect = ("vim.fs.normalize(vim.uv.fs_realpath(vim.fn.stdpath('config'))) == vim.fs.normalize(vim.uv.fs_realpath(%q))"):format(
            config
          ),
          note = "stdpath('config') is the user's config",
        },
        {
          expect = ("not vim.fs.normalize(vim.env.XDG_CONFIG_HOME):find(%q, 1, true)"):format(
            base .. "/user"
          ),
          note = "what other tools write to XDG_CONFIG_HOME stays in the sandbox",
        },
        {
          expect = "vim.env.NVIM_UC_PROBE == 'role' and vim.env.NVIM_LISTEN_ADDRESS == nil",
          note = "the user's NVIM_* variables, not what points at the caller",
        },
        {
          expect = "vim.env.NVIM_MACHINE_ROLE == 'workstation' and vim.env.REPOS_DIR == '/the/repos'",
          note = "what the caller of this spec's own editor had: its role and the folder of its repositories",
        },
        {
          expect = "vim.loader.enabled == false",
          note = "inside this spec's sandbox the config's vim.loader.enable() does nothing (its cache names hold the path)",
        },
        { expect = "vim.g.mason_tool == true", note = "the installed tools of mason" },
        { expect = "vim.g.user_plugin_dir_ran == true", note = "its plugin/ files" },
        { expect = "vim.g.pack_px == true", note = "the packages of its data folder" },
        {
          expect = "vim.g.fake_lazy.missing == false and vim.g.fake_lazy.checker == false and vim.g.fake_lazy.change == false",
          note = "lazy.nvim installs, checks and watches nothing",
        },
        { expect = ("not vim.g.fake_lazy.lockfile:find(%q, 1, true)"):format(config) },
        {
          expect = ("not vim.fs.normalize(vim.fn.stdpath('state')):find(%q, 1, true)"):format(
            base .. "/user"
          ),
        },
        { lua = "vim.fn.writefile({ 'x' }, vim.fn.stdpath('data') .. '/written.txt')" },
        {
          expect = "pcall(require, 'testing.screen')",
          note = "testing.nvim stays after lazy's reset",
        },
        { screen = "after", note = "the screen still works" },
      },
    }))
    s.path = root .. "/TESTS/sheets/uc.sheet.lua"
    vim.env.TESTING_UC_PROBE = "from the caller"
    vim.env.NVIM_UC_PROBE = "role"
    -- as testing.child gives them to a spec's editor; under their own names a spec never has them
    local outer = {
      TESTING_OUTER_NVIM_MACHINE_ROLE = "workstation",
      TESTING_OUTER_TESTING_ALLOW_WORKSTATION = "1",
      TESTING_OUTER_REPOS_DIR = "/the/repos",
    }
    local had = {}
    for name, value in pairs(outer) do
      had[name], vim.env[name] = vim.env[name], value
    end
    ok(vim.env.NVIM_MACHINE_ROLE == nil, "this spec does not see the role itself")
    vim.env.TESTING_OUTER_TESTING_ALLOW_WORKSTATION = nil
    local function real(name)
      return getenv(name) or vim.env[name]
    end
    local kept_away = sheet.run(s, { root = root, getenv = real, ci = false })
    eq(kept_away.status, "skip", "on the workstation no sheet on the user's config starts")
    has(tostring(kept_away.skipped), "TESTING_ALLOW_WORKSTATION=1", "... and says what lets it")
    vim.env.TESTING_OUTER_TESTING_ALLOW_WORKSTATION = "1"
    vim.env.NVIM_LISTEN_ADDRESS = "\\\\.\\pipe\\the-caller"
    local res = sheet.run(s, { root = root, getenv = getenv, ci = false })
    vim.env.TESTING_UC_PROBE, vim.env.NVIM_UC_PROBE, vim.env.NVIM_LISTEN_ADDRESS = nil, nil, nil
    for name in pairs(outer) do
      vim.env[name] = had[name]
    end
    eq({ res.status, res.failures }, { "pass", {} }, "a sheet on the user's config runs")
    eq(tree(config), before_config, "the user's config is unchanged (lock file, folders)")
    eq(
      tree(data),
      before_data,
      "the user's data is unchanged (no plugin installed, nothing written)"
    )

    -- the second config: lazy's own rule for `setup({ spec = ... }, {})`, and an early require is "not found"
    local before2 = tree(config2)
    local s2 = assert(sheet.validate({
      id = "uc.second",
      title = "setup with spec",
      config = "user",
      sizes = { { rows = 10, cols = 60 } },
      steps = {
        { expect = "vim.g.early_lazy == false", note = "require before the bootstrap: not found" },
        {
          expect = "vim.g.fake_lazy.missing == false and vim.g.fake_lazy.checker == false and vim.g.fake_lazy.change == false",
          note = "setup({ spec = ... }, {}): the switches reach lazy.nvim",
        },
      },
    }))
    local res2 = sheet.run(s2, {
      root = root,
      ci = false,
      getenv = function(n)
        return ({ TESTING_USER_CONFIG = config2, TESTING_USER_DATA = data })[n]
      end,
    })
    eq({ res2.status, res2.failures }, { "pass", {} }, "the second config runs")
    eq(tree(config2), before2, "its config is unchanged")
    eq(tree(data), before_data, "and the data still")

    -- 4. no config: a skip with the reason, never green
    local skipped = sheet.run(s, {
      root = root,
      getenv = function(n)
        return ({ CI = "1", TESTING_USER_CONFIG = config, TESTING_USER_DATA = data })[n]
      end,
    })
    eq(skipped.status, "skip", "on CI: a skip")
    has(skipped.skipped, "on CI", "... with the reason")

    -- 4b. the plugins of the config: the project's own is the tree of the run, and a missing one is a skip
    local data3 = base .. "/user3/nvim-data"
    local installed = base .. "/installed/project"
    write(installed .. "/lua/projmod.lua", 'return "installed"\n')
    write(root .. "/lua/projmod.lua", 'return "the tree of the run"\n')
    write(base .. "/installed/other/lua/othermod.lua", 'return "other"\n')
    -- a fake with the parts of lazy.nvim that count: `setup` fills the plugins, then the loader starts them
    write(
      data3 .. "/lazy/lazy.nvim/lua/lazy/init.lua",
      [[
return {
  setup = function(spec)
    local plugins = require("lazy.core.config").plugins
    for _, p in ipairs(spec) do
      plugins[p.name] = { name = p.name, dir = p.dir, _ = { installed = vim.fn.isdirectory(p.dir) == 1 } }
    end
    require("lazy.core.loader").startup()
  end,
}
]]
    )
    write(data3 .. "/lazy/lazy.nvim/lua/lazy/core/config.lua", "return { plugins = {} }\n")
    write(
      data3 .. "/lazy/lazy.nvim/lua/lazy/core/loader.lua",
      [[
return {
  startup = function()
    for name, plugin in pairs(require("lazy.core.config").plugins) do
      if not plugin._.installed then
        error("Plugin " .. name .. " is not installed")
      end
      vim.opt.rtp:prepend(plugin.dir)
    end
  end,
}
]]
    )
    local function run_config(name, plugins)
      local dir = base .. "/user3/" .. name
      write(
        dir .. "/init.lua",
        ('vim.opt.rtp:prepend(vim.fn.stdpath("data") .. "/lazy/lazy.nvim")\nrequire("lazy").setup(%s)\n'):format(
          vim.inspect(plugins)
        )
      )
      local s4 = assert(sheet.validate({
        id = "uc.plugins",
        title = "The plugins of the config",
        config = "user",
        sizes = { { rows = 10, cols = 60 } },
        steps = {
          { expect = "require('projmod') == 'the tree of the run'" },
          {
            expect = "require('othermod') == 'other'",
            note = "another plugin stays the installed one",
          },
        },
      }))
      s4.path = root .. "/TESTS/sheets/uc-plugins.sheet.lua"
      return sheet.run(s4, {
        root = root,
        getenv = function(n)
          return ({ TESTING_USER_CONFIG = dir, TESTING_USER_DATA = data3 })[n]
        end,
        ci = false,
      })
    end
    local other = { name = "other", dir = base .. "/installed/other" }
    local own = run_config("own", { { name = "project", dir = installed }, other })
    eq(
      { own.status, own.failures },
      { "pass", {} },
      "the project's own plugin: the tree of the run"
    )
    local alias = run_config("alias", { { name = "renamed", dir = installed }, other })
    eq({ alias.status, alias.failures }, { "pass", {} }, "... also by the name of its folder")
    local gone = run_config("gone", {
      { name = "project", dir = base .. "/nowhere/project" },
      { name = "zeta", dir = base .. "/nowhere/zeta" },
      { name = "alpha", dir = base .. "/nowhere/alpha" },
      other,
    })
    eq(
      { gone.status, gone.skipped, gone.failures },
      { "skip", uc.MISSING .. "alpha, zeta", {} },
      "plugins that are not there: a skip that names them, not the project's own"
    )
    eq(uc.missing_plugins("the child died: exit code 3"), nil, "another failed start is no skip")

    -- 5. the project IS a config (`sheets.user_config = "root"`): its root, not the installed one, even when the
    -- caller names another (a worktree of the nvim config, the commit `ci commit` checks)
    local cfg_root = base .. "/cfg-worktree"
    write(cfg_root .. "/init.lua", "vim.g.from_the_root = 'worktree'\n")
    write(cfg_root .. "/.testing.lua", 'return { sheets = { user_config = "root" } }\n')
    local s3 = assert(sheet.validate({
      id = "uc.root",
      title = "The root is the config",
      config = "user",
      sizes = { { rows = 10, cols = 60 } },
      steps = {
        { expect = "vim.g.from_the_root == 'worktree'", note = "the init of the root ran" },
        { expect = "vim.g.user_config_mod == nil", note = "not the installed config" },
        -- the root's folder name is not the app name: a long worktree name went into the name of every cache file of
        -- vim.loader (the full path of the module, encoded) and pushed it past the 255 characters of a path component
        {
          expect = "vim.env.NVIM_APPNAME == 'nvim' and vim.fs.basename(vim.fn.stdpath('config')) == 'nvim'",
          note = "the app name is nvim, as on a real start, not the root's folder name",
        },
      },
    }))
    s3.path = cfg_root .. "/TESTS/sheets/uc-root.sheet.lua"
    local res3 = sheet.run(s3, { root = cfg_root, getenv = getenv, ci = false })
    eq(
      { res3.status, res3.failures },
      { "pass", {} },
      "sheets.user_config = root: the root is the config"
    )
    -- a caller started with NVIM_APPNAME: the child has the same app name, as a real start of that config would
    local s_app = assert(sheet.validate({
      id = "uc.appname",
      title = "The caller's app name",
      config = "user",
      sizes = { { rows = 10, cols = 60 } },
      steps = {
        { expect = "vim.g.from_the_root == 'worktree'", note = "the init of the root ran" },
        {
          expect = "vim.env.NVIM_APPNAME == 'lazyvim' and vim.fs.basename(vim.fn.stdpath('config')) == 'lazyvim'",
          note = "the caller's NVIM_APPNAME",
        },
      },
    }))
    s_app.path = cfg_root .. "/TESTS/sheets/uc-appname.sheet.lua"
    local res_app = sheet.run(s_app, {
      root = cfg_root,
      ci = false,
      getenv = function(n)
        return n == "NVIM_APPNAME" and "lazyvim" or getenv(n)
      end,
    })
    eq(
      { res_app.status, res_app.failures },
      { "pass", {} },
      "the caller's NVIM_APPNAME is the child's"
    )
    -- any other value is said, not ignored
    write(cfg_root .. "/.testing.lua", 'return { sheets = { user_config = "worktree" } }\n')
    local res4 = sheet.run(s3, { root = cfg_root, getenv = getenv, ci = false })
    eq(res4.status, "fail", "another value of sheets.user_config: red")
    has(table.concat(res4.failures or {}, "\n"), 'the only value is "root"', "... and says which")
    -- without the key: the installed config, as before
    write(cfg_root .. "/.testing.lua", "return {}\n")
    local res5 = sheet.run(s3, { root = cfg_root, getenv = getenv, ci = false })
    eq(
      res5.status,
      "fail",
      "without the key: the installed config (its init does not set the root's value)"
    )
  end

  vim.fn.delete(base, "rf")
end
