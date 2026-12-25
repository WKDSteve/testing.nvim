-- TESTS/testing/child_env_spec.lua -- the environment of a child editor: an allowlist, never a copy.
-- Secrets and pointers to the parent editor are dropped, the project can extend the list (but never
-- with the whole environment or with NVIM*), the sandbox variables point into one directory.

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local env = require("testing.child.env")

  local parent = {
    PATH = "/usr/bin",
    Path = nil,
    HOME = "/home/x",
    LANG = "de_AT.UTF-8",
    LC_TIME = "C",
    GITHUB_TOKEN = "ghp_secret",
    OPENAI_API_KEY = "sk-secret",
    AWS_SECRET_ACCESS_KEY = "aws",
    NVIM = "/tmp/nvim.sock",
    NVIM_LISTEN_ADDRESS = "/tmp/nvim.sock2",
    NVIM_APPNAME = "mine",
    LUA_PATH = "x",
    LUA_CPATH = "y",
    MY_FLAG = "1",
    SystemRoot = "C:\\Windows",
    TEMP = "C:\\real\\temp",
  }

  -- default: only the allowlist (+ LC_*) survives, whatever the case of the name
  local r = env.sanitize(parent)
  eq(r.env.PATH, "/usr/bin", "PATH is kept")
  eq(r.env.HOME, "/home/x", "HOME is kept")
  eq(r.env.LANG, "de_AT.UTF-8", "LANG is kept")
  eq(r.env.LC_TIME, "C", "LC_* is kept")
  eq(r.env.SystemRoot, "C:\\Windows", "SystemRoot is kept in its own spelling")
  eq(r.env.GITHUB_TOKEN, nil, "GITHUB_TOKEN is dropped")
  eq(r.env.OPENAI_API_KEY, nil, "*_API_KEY is dropped")
  eq(r.env.AWS_SECRET_ACCESS_KEY, nil, "cloud credentials are dropped")
  eq(r.env.NVIM, nil, "$NVIM is dropped")
  eq(r.env.NVIM_LISTEN_ADDRESS, nil, "$NVIM_LISTEN_ADDRESS is dropped")
  eq(r.env.NVIM_APPNAME, nil, "NVIM_APPNAME is dropped")
  eq(r.env.LUA_PATH, nil, "what is not on the list is dropped")
  eq(r.env.MY_FLAG, nil, "an unknown variable is dropped")
  eq(
    env.sanitize({ TESTING_UPDATE_SNAPSHOTS = "1" }).env.TESTING_UPDATE_SNAPSHOTS,
    "1",
    "--update-snapshots reaches the child (testing.screen reads it there)"
  )
  eq(
    env.sanitize({ TESTING_SNAPSHOT_DIR = "D:/testing-snap" }).env.TESTING_SNAPSHOT_DIR,
    "D:/testing-snap",
    "the snapshot base reaches the child (a spec that makes real snapshots reads it there)"
  )
  -- the overrides the live-check engines read reach the child, where those engines run: every name such a module
  -- reads with os_getenv is kept (a new override that is not on the list fails here)
  local src_root =
    vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
  local engines = {
    "lua/testing/tier3.lua",
    "lua/testing/pty.lua",
    "lua/testing/container.lua",
    "lua/testing/sheet/browser.lua",
    "lua/testing/sheet/desktop.lua",
  }
  local read = {}
  for _, rel in ipairs(engines) do
    local text = table.concat(vim.fn.readfile(src_root .. "/" .. rel), " ")
    for name in text:gmatch('getenv%("([%w_]+)"%)') do
      read[name] = true
    end
    -- testing.tier3 names its overrides in a table (`env = "TESTING_NODE"`) and reads them through a variable
    for name in text:gmatch('env = "([%w_]+)"') do
      read[name] = true
    end
  end
  ok(
    read.TESTING_PLAYWRIGHT_DIR and read.TESTING_CONTAINER_IMAGE and read.TESTING_MSEDGEDRIVER,
    "the scan finds the overrides"
  )
  for name in pairs(read) do
    eq(
      env.sanitize({ [name] = "x" }).env[name],
      "x",
      name .. " reaches the child (a live-check engine reads it)"
    )
  end
  ok(vim.tbl_contains(r.dropped, "GITHUB_TOKEN"), "the dropped names are reported")
  ok(not vim.tbl_contains(r.dropped, "PATH"), "kept names are not reported as dropped")

  -- the sanitizer returns a new table
  r.env.PATH = "changed"
  eq(parent.PATH, "/usr/bin", "the parent table is not modified")

  -- PowerShell's module analysis cache is passed on: the GitHub windows images point it at a prebuilt
  -- cache, and without it every cmdlet in a child took about 20 s (each call re-analysed all modules)
  local ps = env.sanitize({
    PSModuleAnalysisCachePath = "C:\\PSModuleAnalysisCachePath\\ModuleAnalysisCache",
  })
  eq(
    ps.env.PSModuleAnalysisCachePath,
    "C:\\PSModuleAnalysisCachePath\\ModuleAnalysisCache",
    "PSModuleAnalysisCachePath is kept"
  )

  -- matching is case-insensitive (Windows spells Path / PATH either way)
  local ci = env.sanitize({ Path = "p", home = "h", github_token = "t" })
  eq(ci.env.Path, "p", "Path matches PATH")
  eq(ci.env.home, "h", "home matches HOME")
  eq(ci.env.github_token, nil, "a lower-case secret is dropped as well")

  -- the project extends the list: exact names and PREFIX*
  local ext = env.sanitize(parent, { allow = { "MY_FLAG", "LUA_*" } })
  eq(ext.env.MY_FLAG, "1", "env_allow: an exact name")
  eq(ext.env.LUA_PATH, "x", "env_allow: a prefix pattern")
  eq(ext.env.LUA_CPATH, "y", "env_allow: the prefix matches every name")
  eq(ext.env.GITHUB_TOKEN, nil, "env_allow does not open the rest")

  -- ... but never the leak this exists to prevent
  local bad = env.sanitize(parent, { allow = { "*", "NVIM", "NVIM_*", "nvim_listen_address" } })
  eq(bad.env.NVIM, nil, "env_allow cannot pass $NVIM")
  eq(bad.env.NVIM_LISTEN_ADDRESS, nil, "env_allow cannot pass $NVIM_LISTEN_ADDRESS")
  eq(bad.env.GITHUB_TOKEN, nil, "a bare * is refused: the token stays out")
  local a1, why1 = env.check_entry("*")
  eq(a1, false, "check_entry refuses a bare *")
  ok((why1 or ""):find("whole environment", 1, true) ~= nil, "and says why")
  eq((env.check_entry("NVIM_X")), false, "check_entry refuses NVIM*")
  eq((env.check_entry("")), false, "check_entry refuses an empty name")
  eq((env.check_entry("A B")), false, "check_entry refuses a name with a space")
  eq((env.check_entry("MY_VAR")), true, "check_entry accepts a plain name")
  eq((env.check_entry("LUA_*")), true, "check_entry accepts a prefix")
  eq((env.check_entry(5)), false, "check_entry refuses a non-string")

  -- is_denied
  eq(env.is_denied("NVIM"), true, "NVIM is denied")
  eq(env.is_denied("nvim_log_file"), true, "any case")
  eq(env.is_denied("NVR"), false, "NVR is a different thing")

  -- sandbox: every directory is below the base, every variable names one
  local dirs, vars = env.sandbox_env("C:\\tmp\\box")
  for name, dir in pairs(dirs) do
    ok(dir:find("C:/tmp/box/", 1, true) == 1, name .. " lies below the sandbox base")
  end
  eq(vars.XDG_DATA_HOME, dirs.data, "XDG_DATA_HOME -> data")
  eq(vars.XDG_STATE_HOME, dirs.state, "XDG_STATE_HOME -> state")
  eq(vars.XDG_CACHE_HOME, dirs.cache, "XDG_CACHE_HOME -> cache")
  eq(vars.XDG_CONFIG_HOME, dirs.config, "XDG_CONFIG_HOME -> config")
  eq(vars.XDG_RUNTIME_DIR, dirs.run, "XDG_RUNTIME_DIR -> run")
  eq(vars.TEMP, dirs.tmp, "TEMP -> tmp")
  eq(vars.TMP, dirs.tmp, "TMP -> tmp")
  eq(vars.TMPDIR, dirs.tmp, "TMPDIR -> tmp")
  -- the values outside the sandbox stay reachable (testing.container gives them to the engine)
  eq(
    env.outer_vars(
      { xdg_data_home = "/home/u/.local/share", TESTING_OUTER_TMPDIR = "/outermost" },
      { XDG_DATA_HOME = "/box/data", XDG_RUNTIME_DIR = "/box/run", TMPDIR = "/box/tmp" }
    ),
    {
      TESTING_OUTER_XDG_DATA_HOME = "/home/u/.local/share",
      TESTING_OUTER_XDG_RUNTIME_DIR = "",
      TESTING_OUTER_TMPDIR = "/outermost",
    },
    "outer_vars: the parent's value in any case, '' when it had none, the outermost one in a child of a child"
  )
  local built = require("testing.child").environment({
    parent_env = { XDG_DATA_HOME = "/home/u/.local/share", PATH = "/bin" },
    base = "/tmp/outer-spec",
    name = "box",
  })
  eq(
    { built.env.TESTING_OUTER_XDG_DATA_HOME, built.env.TESTING_OUTER_XDG_RUNTIME_DIR },
    { "/home/u/.local/share", "" },
    "the child's environment carries the outer values"
  )
  local isolated = require("testing.child").environment({
    parent_env = {
      XDG_DATA_HOME = "/home/u/.local/share",
      HOME = "/home/u",
      PATH = "/bin",
      TESTING_OUTER_XDG_DATA_HOME = "/home/u/.local/share",
    },
    base = "/tmp/outer-spec",
    name = "box",
    isolate_home = true,
  })
  eq(
    vim.tbl_filter(function(k)
      -- (the pair of a run with --linked-tmp names no home)
      return k:match("^TESTING_OUTER_") ~= nil and k ~= require("testing.child.linked_tmp").ENV
    end, vim.tbl_keys(isolated.env)),
    {},
    "isolate_home: no outer value, not even one an outer child passed on (none may name the real home)"
  )
  -- what a user's config decides by: a spec does not see it, the sheet it runs on the config does
  local child_env = require("testing.child").environment
  local outside = {
    PATH = "/bin",
    NVIM_MACHINE_ROLE = "workstation",
    CLAUDECODE = "1",
    repos_dir = "/r",
    GITHUB_TOKEN = "secret",
    NVIM = "/caller",
  }
  local function box(parent_env, more)
    return child_env(vim.tbl_extend("force", {
      parent_env = parent_env,
      base = "/tmp/config-vars",
      name = "box",
    }, more or {})).env
  end
  local spec_env = box(outside)
  eq(
    { spec_env.NVIM_MACHINE_ROLE, spec_env.CLAUDECODE, spec_env.REPOS_DIR, spec_env.repos_dir },
    {},
    "a spec's child does not get what a config reads"
  )
  local function config_view(e)
    return {
      e.NVIM_MACHINE_ROLE,
      e.CLAUDECODE,
      e.REPOS_DIR,
      e.GITHUB_TOKEN or "none",
      e.NVIM or "none",
    }
  end
  eq(
    config_view(box(spec_env, { pass_env = true })),
    { "workstation", "1", "/r", "none", "none" },
    "the child on the user's config that this spec starts does, and nothing else of the caller"
  )
  eq(
    config_view(box(box(spec_env), { pass_env = true })),
    { "workstation", "1", "/r", "none", "none" },
    "... also from a spec of a spec"
  )
  local set_here = vim.tbl_extend("force", spec_env, { REPOS_DIR = "/mine" })
  eq(box(set_here, { pass_env = true }).REPOS_DIR, "/mine", "a value the spec sets itself wins")
  eq(box({ PATH = "/bin" }).TESTING_OUTER_NVIM_MACHINE_ROLE, nil, "not set outside: not set")
  local away = box(outside, { isolate_home = true })
  eq(
    { away.TESTING_OUTER_NVIM_MACHINE_ROLE, away.TESTING_OUTER_REPOS_DIR },
    { "workstation" },
    "isolate_home: the role goes on, a folder does not"
  )
  local allowed = vim.tbl_extend("force", outside, { TESTING_ALLOW_WORKSTATION = "1" })
  for _, isolate in ipairs({ false, true }) do
    eq(
      box(allowed, { isolate_home = isolate }).TESTING_OUTER_TESTING_ALLOW_WORKSTATION,
      "1",
      "the permission for the workstation goes on with the role"
    )
  end
  -- a cached pass of a spec with such a sheet stands for these values
  local file = vim.fs.dirname(debug.getinfo(env.sanitize, "S").source:sub(2)) .. "/user_config.lua"
  local keyed = table.concat(vim.fn.readfile(file, "", 5), " ") .. " "
  for _, name in ipairs(env.CONFIG_VARS) do
    ok(
      keyed:find("@cache%-env.* " .. name .. " ") ~= nil,
      name .. " is in the cache key of user_config"
    )
  end

  local distinct = {}
  for _, d in pairs(dirs) do
    distinct[d] = true
  end
  eq(vim.tbl_count(distinct), vim.tbl_count(dirs), "the directories are distinct")
  local _, _, no_drop = env.sandbox_env("C:\\tmp\\box")
  eq(
    { dirs.home, vars.HOME, vars.USERPROFILE, no_drop },
    { nil, nil, nil, {} },
    "default: the home stays the user's"
  )

  -- --isolate-home: the home variables point into the sandbox
  local hdirs, hvars, drop = env.sandbox_env("C:\\tmp\\box", { isolate_home = true })
  eq(hdirs.home, "C:/tmp/box/home", "isolate_home: a home directory below the sandbox")
  eq({ hvars.HOME, hvars.USERPROFILE }, { hdirs.home, hdirs.home }, "HOME and USERPROFILE -> home")
  eq(hvars.APPDATA, hdirs.home .. "/AppData/Roaming", "APPDATA below it")
  eq(hvars.LOCALAPPDATA, hdirs.home .. "/AppData/Local", "LOCALAPPDATA below it")
  -- a drive letter: libuv would copy the parent's HOMEDRIVE/HOMEPATH into a Windows child that lacks them
  eq(
    { hvars.HOMEDRIVE, hvars.HOMEPATH, drop },
    { "C:", "/tmp/box/home", {} },
    "HOMEDRIVE..HOMEPATH name the sandbox home"
  )
  for _, name in ipairs(env.HOME_VARS) do
    ok(hvars[name] ~= nil, name .. " is set")
  end
  -- no drive letter (POSIX): the two are removed instead
  local _, pvars, pdrop = env.sandbox_env("/tmp/box", { isolate_home = true })
  eq(pvars.HOME, "/tmp/box/home", "POSIX: HOME -> home")
  eq(
    { pvars.HOMEDRIVE, pvars.HOMEPATH, pdrop },
    { nil, nil, { "HOMEDRIVE", "HOMEPATH" } },
    "POSIX: HOMEDRIVE/HOMEPATH are removed"
  )

  -- a child never waits in the machine's queue nor writes the user's metrics, whatever the parent has: a spec that
  -- starts scripts/testing.lua on a fixture wrote 56 lines into the real metrics file before this
  local quiet = env.sanitize({
    PATH = "/bin",
    LOCALAPPDATA = "C:/U/L",
    TESTING_METRICS = "on",
  }).env
  eq(
    { quiet.TESTING_QUEUE, quiet.TESTING_METRICS, quiet.LOCALAPPDATA },
    { "off", "off", "C:/U/L" },
    "queue and metrics are off in every child (LOCALAPPDATA still reaches it)"
  )
  -- a sandbox whose sockets would not fit (macOS: 104 bytes, a runner's temp dir is long) goes below /tmp on POSIX
  local child_mod = require("testing.child")
  local mac_tmp = "/var/folders/7x/abcdefghijk_lmnopqrstu0000gn/T/nvim.runner/AbCdEf"
  eq(
    {
      child_mod.sandbox_base(mac_tmp, "testing-child-4389-9", false),
      child_mod.sandbox_base("/tmp/nvim.runner/AbCdEf", "testing-child-4389-9", false),
      child_mod.sandbox_base(mac_tmp, "testing-child-4389-9", true),
      child_mod.sandbox_base(
        "/tmp/testing-child-4389-9/tmp/nvim.runner/AbCdEf",
        "testing-child-4400-1",
        false
      ),
    },
    {
      "/tmp",
      "/tmp/nvim.runner/AbCdEf",
      mac_tmp,
      "/tmp/testing-child-4389-9",
    },
    "sandbox_base: a long POSIX base gives /tmp, a short one stays, Windows (named pipes) keeps it, a child of a child goes below the outermost sandbox"
  )
  -- deeper nesting stays flat below the outermost sandbox (a sheet child below a spec child: the sockets fit)
  local deep = "/tmp/testing-child-4389-9/tmp/nvim.u/AbCdEf/testing-child-4400-1/tmp/nvim.u/GhIjKl"
  local inner = child_mod.sandbox_base(deep, "testing-child-4411-1", false)
  eq(
    inner,
    "/tmp/testing-child-4389-9",
    "sandbox_base: three levels deep still go below the outermost sandbox"
  )
  ok(
    #inner + 1 + #"testing-child-4411-1" + #"/run/nvim.1234567.0" <= 108,
    "a server socket of that child fits a Linux socket path"
  )
  eq(
    child_mod.sandbox_base("/tmp/testing-child-1-1/tmp", "testing-child-2-1", false),
    "/tmp/testing-child-1-1/tmp",
    "sandbox_base: a short nested base is kept"
  )
  local own = child_mod.environment({ parent_env = {}, base = mac_tmp, name = "testing-child-x-1" })
  eq(own.sandbox, mac_tmp .. "/testing-child-x-1", "a base the caller names is kept")
end
