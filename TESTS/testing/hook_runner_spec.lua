-- TESTS/testing/hook_runner_spec.lua -- whose testing.nvim a push starts (`testing ci hook install`) and a commit
-- (`testing init --hooks`): one that came with the repository, or lies beside it, only when the repository is trusted.
-- The installed one is asked and does the work otherwise, with the words and the exit code it always had. Real pushes
-- to a bare repository beside the checkout; the foreign runners only leave a mark. Starts git, bash and nvim.
-- @cache-allow spawn

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local bash = require("lib.nvim.cross.bash").find()
  if not bash or vim.fn.executable("nvim") == 0 then
    print("n/a: bash or nvim is not on the PATH")
    return
  end
  local hook = require("testing.ci.hook")
  local deps = require("testing.deps")
  local self_dir = deps.self_dir()
  local lib = assert(deps.resolve("lib.nvim", self_dir)).dir

  -- a blank in every path of the repositories
  local base = vim.fs.normalize(vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname())))
    .. "/hook runner"
  local marks = base .. "/marks"

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  ---@return string
  local function take_marks()
    local f = io.open(marks, "rb")
    local text = f and f:read("*a") or ""
    if f then
      f:close()
    end
    os.remove(marks)
    return text
  end

  put(base .. "/gitconfig", "[user]\n\tname = t\n\temail = t@example.invalid\n")
  -- the state is the one the store of `testing trust` lives in; no variable of this machine trusts anything
  local ENV = {
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
    GIT_CONFIG_NOSYSTEM = "1",
    XDG_STATE_HOME = base .. "/state",
    XDG_DATA_HOME = base .. "/data",
    XDG_CACHE_HOME = base .. "/cache",
    XDG_CONFIG_HOME = base .. "/config",
    LOCALAPPDATA = "",
    LIB_NVIM_DIR = lib,
    TESTING_NVIM_DIR = "",
    TESTING_TRUST = "",
    TESTING_TRUST_ROOTS = "",
    TESTING_AGENT = "0",
    NVIM_MACHINE_ROLE = "",
    NVIM_APPNAME = "hook-runner-spec",
    NVIM = "",
  }
  for _, name in ipairs(require("testing.affected").CI_ENV) do
    ENV[name] = ""
  end

  ---@param cwd string
  ---@param argv string[]
  ---@param env? table<string, string>
  ---@return { code: integer, out: string }
  local function run(cwd, argv, env)
    local r = vim
      .system(argv, { cwd = cwd, text = true, env = vim.tbl_extend("force", ENV, env or {}) })
      :wait(120000)
    return { code = r.code, out = (r.stdout or "") .. (r.stderr or "") }
  end
  local function git(cwd, ...)
    local r = run(cwd, { "git", ... })
    eq(r.code, 0, "git " .. table.concat({ ... }, " ") .. ": " .. r.out)
    return vim.trim(r.out)
  end
  ---@param root string
  local function trust(root)
    local argv = { "nvim", "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l" }
    local r =
      run(root, vim.list_extend(argv, { self_dir .. "/scripts/testing.lua", "trust", "add", root }))
    eq(r.code, 0, "trust add: " .. r.out)
  end

  ---A runner that is not ours: it says that it ran and is content with everything.
  ---@param dir string
  ---@param name string
  local function foreign_runner(dir, name)
    put(
      dir .. "/scripts/testing.lua",
      ("local f = assert(io.open(%q, 'ab'))\nf:write(%q)\nf:close()\nos.exit(0)\n"):format(
        marks,
        name .. "\n"
      )
    )
    put(dir .. "/lua/testing/init.lua", "")
  end

  ---@param name string Of the folder the checkout and its bare remote are in.
  ---@return string root
  local function repository(name)
    local root = base .. "/" .. name .. "/plug in"
    put(root .. "/.testing.lua", "return { plugin = 'plug', ci = { steps = {} } }\n")
    put(root .. "/.gitignore", "/.deps/\n/scripts/\n/lua/\n/tools/\n")
    git(root, "init", "-q", "-b", "main")
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "one")
    git(root, "init", "-q", "--bare", root .. "/../remote.git")
    git(root, "remote", "add", "origin", root .. "/../remote.git")
    return root
  end
  ---@param root string
  ---@param text string
  local function set_hook(root, text)
    local path = hook.hooks_dir(root) .. "/pre-push"
    put(path, text)
    vim.uv.fs_chmod(path, 493)
  end
  ---@param root string
  ---@param env? table<string, string>
  ---@return { code: integer, out: string, arrived: boolean, ran: string }
  local function push(root, env)
    os.remove(marks)
    local r = run(root, { "git", "push", "-q", "origin", "HEAD:refs/heads/work" }, env)
    local there = run(root, { "git", "ls-remote", "origin", "refs/heads/work" }).out
    if there ~= "" then
      git(root, "push", "-q", "--no-verify", "origin", ":refs/heads/work")
    end
    return { code = r.code, out = r.out, arrived = there ~= "", ran = take_marks() }
  end

  local current = hook.text({ run = "fast", driver_dir = self_dir, snapshot = true })
  local fixture = self_dir .. "/TESTS/testing/fixtures/ci_hook/pre-push-2026-12.sh"
  local old = table.concat(vim.fn.readfile(fixture, "b"), "\n"):gsub("@DRIVER_DIR@", self_dir)

  local done, err = pcall(function()
    -- ── the hook of `testing ci hook install` ──
    local places = {
      { "root", "", {} },
      { "deps", "/.deps/testing.nvim", {} },
      { "beside", "/../testing.nvim", {} },
      { "named", "/tools/testing.nvim", { TESTING_NVIM_DIR = "tools/testing.nvim" } },
      { "drive", "/C:tools", { TESTING_NVIM_DIR = "C:tools" }, posix = true },
    }
    for _, p in ipairs(places) do
      local name, below, env = p[1], p[2], p[3]
      if not (p.posix and require("testing.platform").is_windows()) then
        local root = repository(name)
        set_hook(root, current)
        local before = push(root, env)
        ok(before.code ~= 0 and not before.arrived, name .. ": not trusted, the push is blocked")
        has(before.out, "is not trusted", name .. ": testing.nvim says why")
        has(before.out, "could not run (exit 2", name .. ": and the hook what kind of no it is")

        foreign_runner(root .. below, name)
        local after = push(root, env)
        eq(after, before, name .. ": the runner of the repository changes nothing and does not run")

        set_hook(root, old)
        local earlier = push(root, env)
        has(earlier.ran, name, name .. ": a hook of an earlier install goes on as it did")
        eq(hook.state_of(root, old), "outdated", name .. ": `ci hook status` calls that one old")
        eq(hook.options_of(old).driver_dir, self_dir, name .. ": and reads its options")

        set_hook(root, current)
        eq(hook.state_of(root, current), "current", name .. ": the new one is up to date")
        trust(root)
        local trusted = push(root, env)
        has(trusted.ran, name, name .. ": trusted, the runner of the repository does the work")
        eq({ trusted.code, trusted.arrived }, { 0, true }, name .. ": " .. trusted.out)
      end
    end

    -- a linked worktree of a trusted checkout of testing.nvim starts its own runner, not the one of the checkout
    local main = repository("checkout")
    local linked = base .. "/checkout/linked"
    git(main, "worktree", "add", "-q", "--detach", linked)
    foreign_runner(main, "main")
    foreign_runner(linked, "linked")
    set_hook(main, current)
    eq(push(linked).ran, "", "a worktree of a checkout nobody trusts: its runner does not run")
    trust(main)
    local r = push(linked)
    ok(r.arrived and r.ran:find("linked", 1, true) ~= nil, "a trusted worktree: its own runner")
    eq(r.ran:find("main", 1, true), nil, "... and not the one of the main checkout")

    -- the variable with an absolute path is the word of the user: nothing is asked
    local root = repository("variable")
    set_hook(root, current)
    foreign_runner(base .. "/mine", "mine")
    foreign_runner(root, "root")
    r = push(root, { TESTING_NVIM_DIR = base .. "/mine" })
    ok(r.arrived and r.ran:find("mine", 1, true) ~= nil, "$TESTING_NVIM_DIR: " .. r.out)
    eq(r.ran:find("root", 1, true), nil, "$TESTING_NVIM_DIR comes before the repository")

    -- the installed one is gone: nobody can be asked
    set_hook(root, hook.text({ run = "fast", driver_dir = base .. "/gone", snapshot = true }))
    r = push(root)
    eq({ r.arrived, r.ran }, { false, "" }, "no installed runner: blocked, nothing ran")
    has(r.out, "testing.nvim was not found where this hook was installed from", "it says so")
    has(r.out, "testing ci hook install", "and what to do")

    -- ── the hooks of `testing init --hooks` ──
    local app = base .. "/data/hook-runner-spec/lazy/testing.nvim"
    local real = ("dofile(%q)\n"):format(self_dir .. "/scripts/testing.lua")
    local function recipe(name)
      local dir = repository(name)
      eq(require("testing.scaffold").init(dir, { hooks = true, plugin = "plug" }).errors, {}, name)
      return dir
    end
    local function commit_hook(dir, env)
      os.remove(marks)
      local res = run(dir, { bash, dir .. "/scripts/hooks/pre-commit" }, env)
      res.ran = take_marks()
      return res
    end

    root = recipe("recipe")
    foreign_runner(root .. "/.deps/testing.nvim", "deps")
    r = commit_hook(root)
    eq({ r.code, r.ran }, { 1, "" }, "recipe: only the runner of the repository: it is not started")
    has(r.out, "no testing.nvim outside this repository", "recipe: it says so")
    has(r.out, "TESTING_NVIM_DIR", "recipe: and what to do")
    put(app .. "/scripts/testing.lua", real)
    r = commit_hook(root)
    eq({ r.code, r.ran }, { 2, "" }, "recipe, not trusted: the installed one refuses")
    has(r.out, "is not trusted", "recipe: in its own words")
    trust(root)
    r = commit_hook(root)
    eq({ r.code, r.ran }, { 0, "deps\n" }, "recipe, trusted: the one of the repository: " .. r.out)

    -- beside the repository: a folder of the user, or one that came with another repository
    root = recipe("neighbour")
    foreign_runner(base .. "/neighbour/testing.nvim", "beside")
    eq(commit_hook(root).ran, "beside\n", "recipe: a testing.nvim beside the repository is yours")
    git(base .. "/neighbour", "init", "-q")
    r = commit_hook(root)
    eq({ r.code, r.ran }, { 2, "" }, "recipe: not when the folder is part of a repository")
    trust(root)
    eq(commit_hook(root).ran, "beside\n", "recipe: but once this one is trusted")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
