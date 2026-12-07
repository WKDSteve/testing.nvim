-- TESTS/testing/cache_spawn_spec.lua -- a spec that starts processes can be cached when it vouches for them
-- (`-- @cache-allow spawn`) and the key holds what the processes start from: the dependency checkouts and the tools
-- (`testing.cache.tools`). Any other program in the ledger, a blocked one or a dropped entry still refuses the file.

-- @cache-allow env
-- @cache-env TN_CI_PROBE
-- (hands the real environment to the key code, as cache_key_spec does)
return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end
  local dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local S = dofile(dir .. "/fixtures/cache/support.lua")
  local cache = require("testing.cache")
  local tools = require("testing.cache.tools")
  local hash = require("testing.cache.hash")

  -- ---------------------------------------------------------------- which program a ledger entry names
  eq(tools.program_of("git -C <TMP>/x status (x3)"), "git", "program_of: the first word")
  eq(
    tools.program_of('"C:/Program Files/Git/bin/git.exe" status'),
    "git",
    "program_of: a quoted path, without directory and .exe"
  )
  eq(tools.program_of("NVIM --embed"), "nvim", "program_of: lower case")
  eq(tools.program_of(""), nil, "program_of: nothing")
  eq(tools.program_of(42), nil, "program_of: not text")

  eq(tools.covered({}), true, "covered: no process")
  eq(
    tools.covered({ "git status", "bash <TMP>/hook (x3)", "nvim --embed --headless" }),
    true,
    "covered: git, bash and the editor"
  )
  eq(tools.covered({ "git status", "stylua --check ." }), false, "covered: another program")
  eq(tools.covered({ "git status [blocked]" }), false, "covered: a blocked one")
  eq(
    tools.covered({ "git status", "... 4 more not recorded (ledger bound)" }),
    false,
    "covered: entries the ledger dropped"
  )
  eq(tools.covered({ ["git status"] = 1 }), false, "covered: not a list")

  -- the tools are asked for their version away from the project (a `git.exe` in its root must not be found first)
  do
    local real_system, cwds = vim.system, {}
    vim.system = function(argv, opts, ...)
      cwds[#cwds + 1] = opts and opts.cwd
      return real_system(argv, opts, ...)
    end
    tools.reset()
    local line = tools.identity("git")
    vim.system = real_system
    tools.reset()
    ok(type(line) == "string" and line ~= "", "identity: git has a line: " .. tostring(line))
    ok(#cwds > 0, "identity: git was asked")
    local away = true
    for _, cwd in ipairs(cwds) do
      away = away and cwd == vim.fn.stdpath("data")
    end
    ok(away, "identity: ... from the data directory, not the project: " .. vim.inspect(cwds))
  end

  -- a program that is there but does not answer has no identity (never `<absent>`, which says "not installed"): it is
  -- asked once more, and a second silence is the answer for the whole process. Git Bash on a loaded Windows machine
  -- once hung for the ten seconds of the old single question, and every vouched spec was stored under
  -- `bash=<absent>`, a key the next run (with an answer) never found again.
  do
    local real_system, asked = vim.system, 0
    local function stub(answers)
      asked = 0
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.system = function()
        asked = asked + 1
        local a = answers[math.min(asked, #answers)]
        return {
          wait = function()
            return a
          end,
        }
      end
    end
    local SILENT = { code = 124, signal = 15, stdout = "", stderr = "" }
    local VERSION =
      { code = 0, signal = 0, stdout = "GNU bash, version 5.2\r\nmore\n", stderr = "" }
    -- `nvim` is on the PATH of every run (it runs this spec)
    stub({ SILENT, VERSION })
    tools.reset()
    local once = tools.identity("nvim")
    eq({ once, asked }, { "GNU bash, version 5.2", 2 }, "identity: a silence is asked once more")
    stub({ SILENT })
    tools.reset()
    local silent = tools.identity("nvim")
    local asked_first = asked
    local again = tools.identity("nvim")
    eq(
      { silent, again, asked_first, asked },
      { nil, nil, 2, 2 },
      "identity: two silences, no identity, not asked again"
    )
    stub({ VERSION })
    tools.reset()
    eq(
      tools.identity("does-not-exist-tool"),
      "<absent>",
      "identity: a program not on the PATH is <absent>"
    )
    eq(asked, 0, "identity: ... and it is not started")
    -- an error is a stable answer: a line of its own (not "no identity", which would never let the spec be cached)
    stub({ { code = 2, signal = 0, stdout = "", stderr = "no" } })
    tools.reset()
    eq(
      { tools.identity("nvim"), asked },
      { "<failed: exit 2>", 1 },
      "identity: an error is a line, asked once"
    )
    vim.system = real_system
    tools.reset()
  end

  -- bash is the one lib.nvim.cross.bash finds (the specs start that one; on Windows the PATH names the WSL launcher
  -- first), and git's configuration that cannot be read (exit 128) is not the same line as no configuration (exit 1)
  do
    local real_system, real_cross = vim.system, package.loaded["lib.nvim.cross.bash"]
    local started = {}
    local config_code = { ["--system"] = 1, ["--global"] = 1 }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv)
      started[#started + 1] = argv[1]
      local res = { code = 0, signal = 0, stdout = "version 1\n", stderr = "" }
      if argv[2] == "config" then
        res = { code = config_code[argv[3]], signal = 0, stdout = "", stderr = "" }
      end
      return {
        wait = function()
          return res
        end,
      }
    end
    package.loaded["lib.nvim.cross.bash"] = {
      find = function()
        return "C:/Git/usr/bin/bash.exe"
      end,
    }
    tools.reset()
    eq(tools.identity("bash"), "version 1", "identity: bash answers")
    eq(started, { "C:/Git/usr/bin/bash.exe" }, "identity: ... the bash cross.bash finds is asked")
    tools.reset()
    local none = tools.identity("git")
    config_code["--global"] = 128
    tools.reset()
    local broken = tools.identity("git")
    ok(
      none ~= nil and broken ~= nil and none ~= broken,
      "identity: an unreadable configuration is another key line"
    )
    package.loaded["lib.nvim.cross.bash"] = real_cross
    vim.system = real_system
    tools.reset()
  end

  -- ---------------------------------------------------------------- the key lines
  local spawn_spec = "-- @cache-allow spawn\nreturn function(H)\n  H.ok(true, 'x')\nend\n"
  local A = "TESTS/proj/spawn_spec.lua"
  local B = "TESTS/proj/a_spec.lua"
  local root = S.project({ [A] = spawn_spec })
  local dep = vim.fs.normalize(vim.fn.tempname()) .. "/dep.nvim"
  S.write(dep .. "/lua/dep/init.lua", "return 1\n")
  S.write(dep .. "/lua/lib/nvim/init.lua", "return 1\n")
  S.write(dep .. "/plugin/dep.lua", "vim.g.dep = 1\n")
  local cdir = vim.fs.normalize(vim.fn.tempname())

  local function ctx(over)
    return vim.tbl_extend("force", {
      root = root,
      cache_dir = cdir,
      dep_roots = {},
      runner_version = "runner-1",
      nvim = "0.12.0-test",
      config_digest = "cfg-1",
      dialect = "a",
      env_names = {},
      environ = function()
        return {}
      end,
      hasher = hash.new(),
      -- the dependencies of the project, found through an override of the environment
      deps_declared = { "dep.nvim" },
      deps_opts = {
        getenv = function(name)
          if name == "DEP_NVIM_DIR" then
            return dep
          elseif name == "LIB_NVIM_DIR" then
            return dep
          end
        end,
        fallback = false,
      },
      tools = { git = "git 2.0|config a", bash = "bash 5", nvim = "NVIM 0.12" },
    }, over or {})
  end
  local function key_of(file, over)
    return cache.key({ file = file }, ctx(over))
  end

  local key, why, parts, detail = key_of(A)
  ok(key ~= nil, "a vouching spec has a key: " .. tostring(why))
  ---@cast key string
  local joined = table.concat(parts or {}, "\n")
  ok(
    joined:find("spawn tool git=git 2.0|config a", 1, true) ~= nil,
    "the key holds the git version"
  )
  ok(joined:find("spawn tool bash=bash 5", 1, true) ~= nil, "... the bash version")
  ok(joined:find("spawn dep dep.nvim lua/=", 1, true) ~= nil, "... the dependency checkout")
  ok(
    joined:find("spawn dep lib.nvim lua/=", 1, true) ~= nil,
    "... and lib.nvim, which every child loads"
  )
  ok(
    joined:find("spawn dep dep.nvim runtime plugin/=", 1, true) ~= nil,
    "... with its runtime directories"
  )
  eq(detail and detail.spawn_ok, true, "the detail says the processes are covered")
  local silent_key, silent_why =
    key_of(A, { tools = { git = "git 2.0|config a", bash = false, nvim = "NVIM 0.12" } })
  eq(silent_key, nil, "a tool that did not answer: no key")
  ok(
    tostring(silent_why):find("tool bash: found, but it did not answer", 1, true) ~= nil,
    "... and the reason names it: " .. tostring(silent_why)
  )

  local plain_key, _, plain_parts, plain_detail = key_of(B)
  ok(plain_key ~= nil, "a spec without the vouching has a key")
  ok(
    not table.concat(plain_parts or {}, "\n"):find("spawn ", 1, true),
    "... without any line about processes"
  )
  eq(plain_detail and plain_detail.spawn_ok, nil, "... and no spawn_ok")

  ok(
    key_of(A, { tools = { git = "git 2.1|config a", bash = "bash 5", nvim = "NVIM 0.12" } }) ~= key,
    "another git version is another key"
  )
  ok(
    key_of(A, { tools = { git = "git 2.0|config b", bash = "bash 5", nvim = "NVIM 0.12" } }) ~= key,
    "another git configuration is another key"
  )
  ok(
    key_of(A, { tools = { git = "git 2.0|config a", bash = "bash 4", nvim = "NVIM 0.12" } }) ~= key,
    "another bash is another key"
  )
  eq(key_of(A), key, "the same inputs give the same key")
  S.edit(dep, "lua/dep/init.lua", "return 2\n")
  ok(key_of(A) ~= key, "an edit in a dependency is another key")
  S.edit(dep, "lua/dep/init.lua", "return 1\n")
  ok(
    key_of(A) ~= nil and key_of(B) == plain_key,
    "an edit in a dependency leaves the key of a spec that starts nothing alone"
  )

  -- a dependency that cannot be found is no key
  local none, none_why = key_of(A, {
    deps_declared = { "ghost.nvim" },
    deps_opts = {
      getenv = function(name)
        if name == "LIB_NVIM_DIR" then
          return dep
        end
      end,
      fallback = false,
    },
  })
  eq(none, nil, "a dependency that is not found: no key")
  ok(
    type(none_why) == "string" and none_why:find("dependency", 1, true) ~= nil,
    "... and the reason says so: " .. tostring(none_why)
  )

  -- ---------------------------------------------------------------- what is stored
  local function fragment(spawned)
    local c = S.case(A, "case")
    c.effects.spawned = spawned
    return { c }
  end
  local meta = { file = A, spawn_ok = true }
  local opts = { root = root, cache_dir = cdir }
  local stored =
    cache.put(key, fragment({ "git -C <TMP>/r status (x3)", "nvim --embed" }), meta, opts)
  eq(stored, true, "put: git and the editor are stored")
  local back = cache.get(key, vim.tbl_extend("force", opts, { file = A }))
  ok(back ~= nil and #back == 1, "get: the case comes back")
  eq(back and back[1].cached, true, "get: ... marked as cached")

  local k2 = key_of(A, { tools = { git = "git 3|config a", bash = "bash 5", nvim = "NVIM 0.12" } })
  ---@cast k2 string
  local refused, refused_why = cache.put(k2, fragment({ "stylua --check ." }), meta, opts)
  eq(refused, false, "put: another program is not stored")
  ok(
    type(refused_why) == "string" and refused_why:find("spawned", 1, true) ~= nil,
    "... and says why: " .. tostring(refused_why)
  )
  eq(
    (cache.put(k2, fragment({ "git status [blocked]" }), meta, opts)),
    false,
    "put: a blocked process is not stored"
  )
  eq(
    (cache.put(k2, fragment({ "git status" }), { file = A }, opts)),
    false,
    "put: without the key's word the process still refuses the file"
  )
  eq(
    (cache.put(k2, fragment({}), { file = A }, opts)),
    true,
    "put: a file without a process is stored as before"
  )

  S.remove(root)
  S.remove(vim.fs.dirname(dep))
end
