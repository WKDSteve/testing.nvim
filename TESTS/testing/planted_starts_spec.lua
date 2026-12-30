-- TESTS/testing/planted_starts_spec.lua -- what the CI commands, the export, the migration, the containers and the
-- sheets start by name (git, gh, wsl, podman, stylua, ...) is the program of $PATH, never one of the current folder.
-- Nothing of it is started: `vim.system` is a stand-in that only writes down the program, and the lib.nvim behind
-- `testing.start_argv` puts a folder in front, which shows that the call went through it. The programs that are only
-- looked up are asked for in a folder with an empty file of that name (Windows).
---@diagnostic disable: missing-fields

return function(H)
  local ok, eq = H.ok, H.eq
  local LIB = "lib.nvim.cross.executable"
  local PREFIX = "X:/of-path/"
  local windows = require("testing.platform").is_windows()
  local dir = vim.fs.normalize(vim.fn.tempname()) .. "-planted-starts"
  vim.fn.mkdir(dir .. "/empty", "p")

  -- a tmux host is WSL on Windows
  local tmux_host = windows and "wsl" or "tmux"
  ---@type table<string, { [1]: string, [2]: fun() }>
  local calls = {
    ["the CI state in the editor"] = {
      "git",
      function()
        require("testing.ci.editor").refresh(dir)
      end,
    },
    ["ci: the commit after the run"] = {
      "git",
      function()
        require("testing.ci")._after_facts(dir, { commit = "abc", status = "" })
      end,
    },
    ["ci commit: git"] = {
      "git",
      function()
        require("testing.ci.snapshot").git({ "status" }, dir)
      end,
    },
    ["ci commit: the configuration of a commit"] = {
      "git",
      function()
        require("testing.ci.commit").testing_lua_at(dir, "abc")
      end,
    },
    ["ci commit: the tools of WSL"] = {
      "wsl.exe",
      function()
        require("testing.ci.commit").wsl_missing({ "git" })
      end,
    },
    ["wsl: a script"] = {
      "wsl.exe",
      function()
        require("testing.ci.wsl").spawn("true", { text = true }, function() end)
      end,
    },
    ["wsl: git"] = {
      "git",
      function()
        require("testing.ci.wsl").git(dir, { "status" })
      end,
    },
    ["wsl: the queue"] = {
      "wsl.exe",
      function()
        require("testing.ci.wsl").lane()
      end,
    },
    ["a tmux session"] = {
      tmux_host,
      function()
        require("testing.pty").available()
      end,
    },
    ["ci hook"] = {
      "git",
      function()
        require("testing.ci.hook").hooks_dir(dir)
      end,
    },
    ["ci land: git"] = {
      "git",
      function()
        require("testing.ci.land").deps.git(dir, { "status" })
      end,
    },
    ["ci land: rerun"] = {
      "gh",
      function()
        require("testing.ci.land").deps.rerun("o", "r", 1)
      end,
    },
    ["ci land: cancel"] = {
      "gh",
      function()
        require("testing.ci.land").deps.cancel("o", "r", 1)
      end,
    },
    ["ci land: the jobs"] = {
      "gh",
      function()
        require("testing.ci.land").deps.attempt_jobs("o", "r", 1, 1)
      end,
    },
    ["ci land: LuaLS"] = {
      "lua-language-server",
      function()
        require("testing.ci.land").deps.luals_version()
      end,
    },
    ["ci land-branch"] = {
      "git",
      function()
        require("testing.ci.land_branch").deps.git(dir, { "status" })
      end,
    },
    ["the mark of land"] = {
      "git",
      function()
        require("testing.ci.land_mark").git_dir(dir)
      end,
    },
    ["ci remote"] = {
      "git",
      function()
        require("testing.ci.remote").deps.git(dir, { "status" }):wait()
      end,
    },
    ["ci tag-check"] = {
      "git",
      function()
        require("testing.ci.tag_check").deps.git(dir, { "status" })
      end,
    },
    ["ci reuse: git"] = {
      "git",
      function()
        require("testing.ci.reuse").deps.git(dir, { "status" })
      end,
    },
    ["ci reuse: gh"] = {
      "gh",
      function()
        require("testing.ci.reuse").deps.gh_api("x")
      end,
    },
    ["the runner guard: git"] = {
      "git",
      function()
        require("testing.ci.runner_guard").repo_of_cwd(nil, dir)
      end,
    },
    ["a worker: with a wait"] = {
      "git",
      function()
        require("testing.ci.worker").system({ "git", "status" }, {})
      end,
    },
    ["a worker: a run"] = {
      "ssh",
      function()
        require("testing.ci.worker").spawn({ "ssh", "host" }, {}, function() end)
      end,
    },
    ["a question to a machine"] = {
      "ssh",
      function()
        require("testing.machines").spawn({ "ssh", "host" }, {}, function() end)
      end,
    },
    ["a run on a machine"] = {
      "ssh",
      function()
        require("testing.machines_exec").spawn({ "ssh", "host" }, {}, function() end)
      end,
    },
    ["check-start"] = {
      "planted-app",
      function()
        require("testing.check_start").deps.run({ "planted-app" }, dir, 1000)
      end,
    },
    ["the workflow: the runner's commit"] = {
      "git",
      function()
        require("testing.ci.workflow").running()
      end,
    },
    ["the workflow: behind"] = {
      "git",
      function()
        require("testing.ci.workflow").stale_note(dir)
      end,
    },
    ["the mirror of the export"] = {
      "gh",
      function()
        require("testing.export.mirror").deps.system({ "gh", "x" }, {})
      end,
    },
    ["a container"] = {
      "podman",
      function()
        require("testing.container").available({ engine = "podman" })
      end,
    },
    ["a container, in the background"] = {
      "podman",
      function()
        require("testing.container").probe_async({ engine = "podman", image = "planted:1" })
      end,
    },
    ["migrate: a branch"] = {
      "git",
      function()
        local branches = require("testing.migrate.branches")
        branches.reset()
        branches.exists("o", "r")
        branches.reset()
      end,
    },
    ["migrate: the branches ahead"] = {
      "git",
      function()
        local branches = require("testing.migrate.branches")
        branches.reset()
        branches.prefetch({ { "o", "r" } }, function() end)
        branches.reset()
      end,
    },
    ["a native messaging host"] = {
      "reg",
      function()
        require("testing.sheet.native_host").registered("x")
      end,
    },
    ["the vault of the sheets"] = {
      "git",
      function()
        require("testing.sheet.vault_origin").snapshot(dir, { "area" })
      end,
    },
  }

  ---@param call fun()
  ---@return string[] programs
  local function programs(call)
    local seen = {}
    local real_lib, real_system = require(LIB), vim.system
    package.loaded[LIB] = setmetatable({
      argv = function(argv)
        return vim.list_extend({ PREFIX .. argv[1] }, argv, 2)
      end,
    }, { __index = real_lib })
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv)
      seen[#seen + 1] = argv[1]
      return {
        pid = 1,
        wait = function()
          return { code = 1, signal = 0, stdout = "", stderr = "stand-in" }
        end,
      }
    end
    local done, err = pcall(call)
    vim.system, package.loaded[LIB] = real_system, real_lib
    ok(done, "the call does not raise: " .. tostring(err))
    return seen
  end

  for name, case in pairs(calls) do
    local seen = programs(case[2])
    ok(#seen > 0, name .. ": it starts something")
    for _, program in ipairs(seen) do
      eq(program, PREFIX .. case[1], name .. ": the program lib.nvim answers")
    end
  end

  -- a start that names a program in the source and goes around `testing.start`
  local source = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
  local lua = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(source)))) .. "/lua/"
  local known = {
    ["testing/proc_start.lua"] = "ps", -- not on Windows
    ["testing/ci/main_red.lua"] = "git",
    ["testing/sheet/run.lua"] = "git",
    ["testing/bindings/child.lua"] = "a default", -- the running Neovim, by its full path
  }
  ---@param text string
  ---@return string[]
  local function direct(text)
    text = ("\n" .. text):gsub("\n%s*%-%-[^\n]*", "\n"):gsub("%s+", "")
    local out = {}
    for before, program in text:gmatch('vim%.system([%(,][^"]*)"([^"]*)"') do
      before = before:gsub("vim%.list_extend", "")
      if before:find("^[%(,{]*$") then
        out[#out + 1] = program
      end
    end
    -- the default of a start a caller may replace
    for _ in text:gmatch("orvim%.system") do
      out[#out + 1] = "a default"
    end
    return out
  end
  eq(
    direct(
      'vim\n  .system({ "a" })\npcall(vim.system, vim.list_extend({ "b" }, x))\n-- vim.system({ "c" })'
    ),
    { "a", "b" },
    "a start by name is found"
  )
  local files = 0
  for name, kind in require("testing.paths").dir(lua, { depth = math.huge }) do
    if kind == "file" and name:find("%.lua$") then
      files = files + 1
      local f = assert(io.open(lua .. name, "rb"))
      local text = f:read("*a")
      f:close()
      for _, program in ipairs(direct(text)) do
        ok(known[name] == program, ("%s starts %q past testing.start"):format(name, program))
      end
    end
  end
  ok(files > 100, "the modules are read")

  -- ── looked up only ──
  if not windows then
    print("n/a  a file of the current folder is found by its bare name on Windows only")
  elseif not require(LIB).argv then
    print("n/a  this lib.nvim cannot name the program of $PATH")
  else
    local function put(path, text)
      local f = assert(io.open(path, "wb"))
      f:write(text)
      f:close()
    end
    for _, name in ipairs({
      "stylua",
      "planted-app",
      "node",
      "sheet-driver",
      "ssh-keygen",
      "git",
      "wsl",
      "powershell",
      "lua-language-server",
    }) do
      put(dir .. "/" .. name .. ".exe", "")
    end
    put(dir .. "/stylua.toml", "column_width = 100\n")
    put(
      dir .. "/.testing.lua",
      [[return {
  sheets = { apps = {
    piped = { run = { "planted-app", "--of-app" } },
    linked = { run = { "planted-app", "--of-app" }, start = "link" },
  } },
  ci = {
    steps = { types = { preset = "luals" } },
    profiles = { full = { "types" } },
    workflow = { name = "planted", luals = { version = "3.18.2", used_by = "the step types" } },
  },
}
]]
    )
    local hidden =
      { "NoDefaultCurrentDirectoryInExePath", "SHELL", "PATH", "TESTING_DESKTOP_DRIVER" }
    local before, cwd, shell = {}, vim.fn.getcwd(), vim.o.shell
    for _, name in ipairs(hidden) do
      before[name] = vim.uv.os_getenv(name)
      vim.uv.os_unsetenv(name)
    end
    vim.o.shell = "cmd.exe"
    vim.uv.os_setenv("PATH", (dir .. "/empty"):gsub("/", "\\"))
    vim.api.nvim_set_current_dir(dir)
    local real_spawn, spawned, handed = vim.uv.spawn, {}, {}
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.uv.spawn = function(program, o)
      if vim.fs.normalize(program) ~= vim.fs.normalize(vim.v.progpath) then
        spawned[#spawned + 1] = program
      end
      -- the starter of an app gets the program as an argument, the last one before the app's own
      for i, arg in ipairs(o and o.args or {}) do
        if arg == "--of-app" then
          handed[#handed + 1] = o.args[i - 1]
        end
      end
      return nil, "ENOENT: stand-in"
    end
    local got = {}
    local done, err = pcall(function()
      got.bare = vim.fn.exepath("planted-app")
      local app = require("testing.sheet.app")
      got.resolved = app.resolve("planted-app", dir)
      got.present = app.present(got.resolved)
      got.exists = require("testing.check_start").deps.exists(got.resolved)
      got.start = select(2, pcall(app.spawn, { "planted-app" }, { cwd = dir }, function() end))
      -- a watched app and one started as from a link: `link_start.lua` starts the program it is given
      app.start("piped", dir, {
        watch = function() end,
      })
      app.start("linked", dir)
      got.lint = select(3, require("testing.lint").scope_files(dir, { scope = "changed" }))
      got.luals = select(2, require("testing.ci.land").deps.luals_step(dir))
      got.wsl = select(2, require("testing.ci.commit").wsl_probe())
      got.powershell = require("testing.sheet.powershell").missing(true)
      got.tools = require("testing.tier3").tools({ home = dir })
      got.keygen =
        select(2, require("testing.ci.runner_guard").signed_release("o/r", "abc", nil, "x", {}))
      local real_proc = package.loaded["testing.sheet.driver_proc"]
      package.loaded["testing.sheet.driver_proc"] = {
        new = function(_, _, _, hooks)
          return hooks
        end,
      }
      local made, hooks = pcall(require("testing.sheet.desktop").driver, {}, {}, { root = dir })
      package.loaded["testing.sheet.driver_proc"] = real_proc
      got.driver = made and select(2, hooks.prepare()) or hooks
      got.hint = select(2, require("testing.migrate.format").lua("return 1\n", "x.lua", dir))
    end)
    vim.uv.spawn = real_spawn
    vim.api.nvim_set_current_dir(cwd)
    vim.o.shell = shell
    for _, name in ipairs(hidden) do
      if before[name] then
        vim.uv.os_setenv(name, before[name])
      else
        vim.uv.os_unsetenv(name)
      end
    end
    assert(done, err)
    ok(got.bare ~= "", "the bare name leads to the file of the current folder")
    eq(got.resolved, "planted-app", "app: nothing on $PATH, the name stays")
    eq(got.present, false, "app: it is not installed")
    eq(got.exists, false, "check-start: it is not there")
    ok(
      tostring(got.start):find("ENOENT: stand-in: planted-app", 1, true) ~= nil,
      "app: the message names the program alone: " .. tostring(got.start)
    )
    for _, program in ipairs(spawned) do
      eq(vim.uv.fs_stat(program), nil, "app: nothing that exists is started: " .. program)
      ok(program:find("[/\\]"), "app: no bare name for libuv: " .. program)
    end
    eq(#handed, 2, "app: both ways through the starter are asked")
    for _, program in ipairs(handed) do
      eq(vim.uv.fs_stat(program), nil, "app: the starter gets nothing that exists: " .. program)
      ok(program:find("[/\\]"), "app: the starter gets no bare name: " .. program)
    end
    eq(
      got.lint,
      "--changed needs git, which was not found on PATH",
      "lint --changed: git is missing"
    )
    eq(got.luals, "lua-language-server is not on PATH", "land: lua-language-server is missing")
    eq(got.wsl, false, "ci commit --quick: there is no wsl.exe")
    eq(got.powershell, "powershell.exe is not on the PATH", "the sheets: powershell.exe is missing")
    eq(got.keygen, "no ssh-keygen to check signatures", "the runner guard: ssh-keygen is missing")
    ok(
      tostring(got.driver):find("sheet-driver is not installed", 1, true) ~= nil,
      "the desktop sheets: sheet-driver is missing: " .. tostring(got.driver)
    )
    for _, row in ipairs(got.tools) do
      ok(
        not vim.startswith(vim.fs.normalize(row.path or ""):lower(), dir:lower()),
        "tier 3: " .. tostring(row.name) .. " is not the file of the current folder"
      )
    end
    ok(
      tostring(got.hint):find("stylua is not on PATH", 1, true) ~= nil,
      "migrate: stylua is missing: " .. tostring(got.hint)
    )
  end
  vim.fn.delete(dir, "rf")
end
