-- TESTS/testing/fleet_no_window_spec.lua -- `testing call fleet` started the way a hub starts the engine opens no window.
--
-- testing-hub (appkit_hub) starts `nvim --headless -u NONE -i NONE -n -l scripts/testing.lua call fleet --params=-`
-- with CREATE_NO_WINDOW, an allow-listed environment and the login PATH, where `git` is the launcher
-- `Git\cmd\git.exe` (it starts the real `mingw64\bin\git.exe`). The engine then runs several git per repository
-- (`prefetch` in lua/testing/export/init.lua through lib.nvim.git / lib.nvim.cross.run_argv), one more per submodule.
-- A console program in that tree that gets a console of its own shows a window on the user's desktop and takes the
-- focus. The hand run of 2026-11-28 (tasks-vault: testing.nvim/testing-call-fleet-started-by-testing-hub-runs-git-that)
-- found none; this spec keeps it so.
--
-- The probe TESTS/testing/fixtures/nowin_probe.ps1 starts the call like the hub, in a job object of its own, and
-- reports every window a process of the tree showed (WinEvent hook plus poll). Its own positive case (a stand-in
-- engine whose first child starts `ping` with a console of its own, CREATE_NEW_CONSOLE through `start`) must be red; it
-- shows a window for about a second, so it runs on CI (the hosted Windows runner, where no one looks) and locally only
-- with TESTING_NOWIN_POSITIVE=1.
--
-- Windows only (n/a elsewhere), needs pwsh and git.
-- @cache-allow spawn processes time
-- @cache-env CI TESTING_NOWIN_POSITIVE
---@diagnostic disable: need-check-nil

return function(H)
  local ok = H.ok
  local function eq(actual, expected, msg)
    return ok(
      vim.deep_equal(actual, expected),
      ("%s: expected %s, got %s"):format(msg, vim.inspect(expected), vim.inspect(actual))
    )
  end

  if vim.fn.has("win32") == 0 then
    print("n/a  a console window exists on Windows only")
    return
  end
  local pwsh = vim.fn.exepath("pwsh")
  if pwsh == "" then
    print("n/a  the window probe needs PowerShell 7 (pwsh) on the PATH")
    return
  end
  if vim.fn.exepath("git") == "" then
    print("n/a  the fleet call needs git on the PATH")
    return
  end

  local here = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
  local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here)))
  local probe = vim.fs.dirname(here) .. "/fixtures/nowin_probe.ps1"
  local entry = repo .. "/scripts/testing.lua"
  -- the lib.nvim this suite runs on, found as the entry finds it (handed down as the hub does: LIB_NVIM_DIR)
  local lib_dep = require("testing.deps").resolve("lib.nvim", repo)
  ok(lib_dep ~= nil, "lib.nvim is found")
  local lib = lib_dep and lib_dep.dir

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-nowin"
  local fleet = base .. "/fleet"
  vim.fn.mkdir(fleet, "p")

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function read(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local t = f:read("*a")
    f:close()
    return t
  end

  local git_env = {
    GIT_AUTHOR_NAME = "spec",
    GIT_AUTHOR_EMAIL = "spec@example.invalid",
    GIT_COMMITTER_NAME = "spec",
    GIT_COMMITTER_EMAIL = "spec@example.invalid",
    GIT_CONFIG_NOSYSTEM = "1",
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
  }
  write(base .. "/gitconfig", "[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n")
  local function git(dir, ...)
    local r = vim.system({ "git", "-C", dir, ... }, { text = true, env = git_env }):wait(60000)
    ok(r.code == 0, ("git %s in %s: %s"):format(table.concat({ ... }, " "), dir, r.stderr or ""))
    return r
  end

  -- ── a small fleet: alpha.nvim (one commit), beta.nvim (alpha as a submodule: one more git per status) ──
  local function make(name)
    local dir = fleet .. "/" .. name
    write(dir .. "/.testing.lua", "return { plugin = 'proj', minit = false }\n")
    write(dir .. "/README.md", name .. "\n")
    git(dir, "init", "-q")
    git(dir, "add", ".")
    git(dir, "commit", "-q", "-m", "init")
    return dir
  end
  local alpha = make("alpha.nvim")
  local beta = make("beta.nvim")
  git(beta, "-c", "protocol.file.allow=always", "submodule", "add", "-q", alpha, "deps/alpha")
  git(beta, "commit", "-q", "-m", "submodule")

  -- ── the PATH of a hub: the git launcher (Git\cmd) before the real git (mingw64\bin), then the rest ──
  local exec_path =
    vim.trim(vim.system({ "git", "--exec-path" }, { text = true }):wait().stdout or "")
  -- <git>/mingw64/libexec/git-core
  local git_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(exec_path))))
  local launcher = git_root .. "/cmd/git.exe"
  local path = {}
  if vim.fn.executable(launcher) == 1 then
    path[#path + 1] = (git_root .. "/cmd"):gsub("/", "\\")
  else
    print("note: no git launcher at " .. launcher .. "; the PATH holds the real git only")
  end
  path[#path + 1] = (git_root .. "/mingw64/bin"):gsub("/", "\\")
  path[#path + 1] = vim.env.PATH

  -- the hub's allow-list (appkit_hub::engine::child_env), the fleet's root, and the editor's folders below the base
  -- (a hub's engine has no LOCALAPPDATA: stdpath would land in the working directory)
  local env = {
    PATH = table.concat(path, ";"),
    REPOS_DIR = fleet,
    TESTING_REPOS_ROOT = fleet,
    LIB_NVIM_DIR = lib,
    XDG_STATE_HOME = base .. "/xdg/state",
    XDG_DATA_HOME = base .. "/xdg/data",
    XDG_CACHE_HOME = base .. "/xdg/cache",
    XDG_CONFIG_HOME = base .. "/xdg/config",
    TASKS_DESKTOP_CONFIG_DIR = base .. "/tasks-desktop",
  }
  for _, name in ipairs({ "PATHEXT", "SystemRoot", "windir", "TEMP", "TMP", "HOME", "USERPROFILE" }) do
    env[name] = vim.env[name]
  end
  write(base .. "/env.json", vim.json.encode(env))
  write(base .. "/params.json", "{}\n")

  local function q(s)
    return '"' .. s:gsub("/", "\\") .. '"'
  end

  ---Run the fleet call under the probe.
  ---@param tag string
  ---@param cmd_file? string a Lua file the engine runs first (`--cmd luafile`): the stand-in
  ---@param poll_ms? integer The pause between two looks at the windows (default 20).
  ---@return { code: integer, result: table|nil, stdout: string, stderr: string, probe_err: string }
  local function run(tag, cmd_file, poll_ms)
    local line = { q(vim.v.progpath), "--headless", "-u", "NONE", "-i", "NONE", "-n" }
    if cmd_file then
      vim.list_extend(line, { "--cmd", '"luafile ' .. cmd_file:gsub("\\", "/") .. '"' })
    end
    vim.list_extend(line, { "-l", q(entry), "call", "fleet", "--params=-" })
    local out = base .. "/" .. tag
    local p = vim
      .system({
        pwsh,
        "-NoProfile",
        "-NonInteractive",
        "-File",
        probe,
        "-CommandLine",
        table.concat(line, " "),
        "-EnvFile",
        base .. "/env.json",
        "-Stdin",
        base .. "/params.json",
        "-Stdout",
        out .. ".stdout",
        "-Stderr",
        out .. ".stderr",
        "-Out",
        out .. ".json",
        "-TimeoutSeconds",
        "150",
        "-PollMs",
        tostring(poll_ms or 20),
      }, { text = true, cwd = base })
      :wait(200000)
    local text = read(out .. ".json")
    local okd, result = pcall(vim.json.decode, text or "")
    return {
      code = p.code,
      result = okd and result or nil,
      stdout = read(out .. ".stdout") or "",
      stderr = read(out .. ".stderr") or "",
      probe_err = (p.stderr or "") .. (text and "" or " (no result file)"),
    }
  end

  local function windows_of(r)
    local lines = {}
    for _, w in ipairs(r.result and r.result.windows or {}) do
      lines[#lines + 1] = ("%s %q of %s (pid %s)"):format(
        tostring(w.class),
        tostring(w.title),
        tostring(w.image),
        tostring(w.pid)
      )
    end
    return lines
  end

  local function images_of(r)
    local n = {}
    for _, p in ipairs(r.result and r.result.processes or {}) do
      local name = tostring(p.image):match("[^\\/]+$") or "?"
      n[name:lower()] = (n[name:lower()] or 0) + 1
    end
    return n
  end

  -- ── the fleet call as the hub starts it: no window, exit 0, a fleet document of both repositories ──
  do
    local r = run("clean")
    ok(r.result ~= nil, "the probe wrote its result: " .. r.probe_err)
    eq(r.result and r.result.error, nil, "the probe ran")
    eq(r.result and r.result.timed_out, false, "the call ended by itself")
    eq(
      r.result and r.result.exit_code,
      0,
      "the call: exit 0 (stderr: " .. r.stderr:sub(1, 600) .. ")"
    )
    eq(windows_of(r), {}, "no process of the call's tree showed a window")
    eq(r.code, 0, "the probe's verdict: clean")
    local okd, doc = pcall(vim.json.decode, vim.trim(r.stdout))
    ok(
      okd and type(doc) == "table",
      "one fleet document on stdout (got " .. r.stdout:sub(1, 300) .. ")"
    )
    if okd and type(doc) == "table" then
      eq(doc.kind, "fleet", "kind fleet")
      local names = {}
      for _, row in ipairs(doc.repos or {}) do
        names[#names + 1] = row.name
      end
      table.sort(names)
      eq(names, { "alpha.nvim", "beta.nvim" }, "both repositories of the fixture fleet")
    end
    -- the run really went through git (else the spec would prove nothing about the engine's git calls)
    local seen = images_of(r)
    ok(
      (seen["git.exe"] or 0) >= 4,
      "the call ran git in the tree (processes: " .. vim.inspect(seen) .. ")"
    )
    print(
      ("note: fleet call under the probe: %d processes, %d git, no window, %.1f s"):format(
        #(r.result.processes or {}),
        seen["git.exe"] or 0,
        tonumber(r.result.seconds) or -1
      )
    )
  end

  -- ── the name of a console window: the program that ran in it, not conhost, which owns the window before the program is
  -- attached and after it has ended. The consoles are hidden, so nobody sees them and the case runs everywhere; five of
  -- them and a poll without a pause, so that a look falls into one of these moments ──
  do
    local stand_in = base .. "/hidden.lua"
    write(
      stand_in,
      table.concat({
        "local system, done = vim.system, false",
        "vim.system = function(...)",
        "  if not done then",
        "    done = true",
        "    system({ 'pwsh', '-NoProfile', '-NonInteractive', '-Command',",
        "      '1..5 | ForEach-Object { Start-Process ping -ArgumentList 127.0.0.1,-n,4 -WindowStyle Hidden -PassThru }'",
        "      .. ' | Wait-Process' }):wait()",
        "  end",
        "  return system(...)",
        "end",
      }, "\n")
    )
    local r = run("hidden", stand_in, 0)
    ok(r.result ~= nil, "the probe wrote its result: " .. r.probe_err)
    eq(windows_of(r), {}, "a hidden console is no window anyone sees")
    local owners, pings = {}, 0
    for _, w in ipairs(r.result and r.result.seen or {}) do
      local name = tostring(w.image):match("[^\\/]+$"):lower()
      owners[#owners + 1] = name
      pings = pings + (w.in_job == true and name == "ping.exe" and 1 or 0)
    end
    eq(pings, 5, "every hidden console is named after ping (" .. table.concat(owners, ", ") .. ")")
  end

  -- ── positive case: a stand-in whose first child starts ping with a console of its own must be red ──
  if vim.env.CI ~= "true" and vim.env.TESTING_NOWIN_POSITIVE ~= "1" then
    print(
      "n/a  positive case: it shows a window for a second; runs on CI or with TESTING_NOWIN_POSITIVE=1"
    )
    return
  end
  do
    local stand_in = base .. "/stand_in.lua"
    write(
      stand_in,
      table.concat({
        "-- the stand-in: the engine's first child also starts ping with a console of its own (start = CREATE_NEW_CONSOLE)",
        "local system, done = vim.system, false",
        "vim.system = function(...)",
        "  if not done then",
        "    done = true",
        "    system({ 'cmd.exe', '/d', '/c', 'start', '\"\"', '/min', 'ping', '-n', '2', '127.0.0.1' }):wait()",
        "  end",
        "  return system(...)",
        "end",
      }, "\n")
    )
    local r = run("positive", stand_in)
    ok(r.result ~= nil, "the probe wrote its result: " .. r.probe_err)
    eq(
      r.result and r.result.exit_code,
      0,
      "the stand-in's call still ends with exit 0 (" .. r.stderr:sub(1, 600) .. ")"
    )
    eq(r.code, 1, "the probe's verdict: a window")
    local found = windows_of(r)
    ok(#found >= 1, "the probe names the window")
    ok(
      table.concat(found, "\n"):lower():find("ping.exe", 1, true) ~= nil,
      "... of ping: " .. table.concat(found, "; ")
    )
  end
end
