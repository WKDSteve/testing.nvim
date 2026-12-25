-- TESTS/testing/hook_runner_spec.lua -- whose testing.nvim a push starts (`testing ci hook install`) and a commit
-- (`testing init --hooks`): one that came with the repository, or lies beside it, only when the repository is trusted.
-- The installed one is asked and does the work otherwise, with the words and the exit code it always had. Real pushes
-- to a bare repository beside the checkout; the foreign runners only leave a mark. Starts git, bash and nvim: a push
-- is up to 20 processes, so every push here is one that only a push can answer. The repositories are copies of one, the
-- places a runner can lie in share a checkout, and what arrived is read from the files of the bare repository.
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
  local repos = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/repo_support.lua"
  )
  local self_dir = deps.self_dir()
  local lib = assert(deps.resolve("lib.nvim", self_dir)).dir

  -- a blank in every path of the repositories
  local base = vim.fs.normalize(assert(vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname()))))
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

  -- no housekeeping of git behind a commit or a push: a process each
  put(
    base .. "/gitconfig",
    "[user]\n\tname = t\n\temail = t@example.invalid\n[maintenance]\n\tauto = false\n"
      .. "[gc]\n\tauto = 0\n[receive]\n\tautogc = false\n"
  )
  -- the state is the one the store of `testing trust` lives in; no variable of this machine trusts anything
  local ENV = {
    GIT_CONFIG_GLOBAL = base .. "/gitconfig",
    GIT_CONFIG_NOSYSTEM = "1",
    GIT_DEFAULT_REF_FORMAT = "files", -- `push` below reads a ref from its file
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
  ---@return { code: integer, out: string, ran?: string }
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

  ---The checkout every other one is a copy of, and its bare remote.
  local template
  ---@param name string Of the folder the checkout and its bare remote are in.
  ---@return string root
  local function repository(name)
    if not template then
      template = base .. "/template"
      local root = template .. "/plug in"
      put(root .. "/.testing.lua", "return { plugin = 'plug', ci = { steps = {} } }\n")
      put(root .. "/.gitignore", "/.deps/\n/scripts/\n/lua/\n/tools/\n")
      git(root, "init", "-q", "-b", "main")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "one")
      git(root, "init", "-q", "--bare", template .. "/remote.git")
    end
    repos.copy(template, base .. "/" .. name)
    local root = base .. "/" .. name .. "/plug in"
    repos.set(root .. "/.git", 'remote "origin"', "url", base .. "/" .. name .. "/remote.git")
    return root
  end
  ---@param root string
  ---@param text string
  local function set_hook(root, text)
    local path = root .. "/.git/hooks/pre-push"
    put(path, text)
    vim.uv.fs_chmod(path, 493)
  end
  ---@param root string
  ---@param env? table<string, string>
  ---@return { code: integer, out: string, arrived: boolean, ran: string }
  local function push(root, env)
    os.remove(marks)
    local r = run(root, { "git", "push", "-q", "origin", "HEAD:refs/heads/work" }, env)
    -- the ref as the remote keeps it; gone again for the next push
    local ref = vim.fs.dirname(root) .. "/remote.git/refs/heads/work"
    local there = vim.uv.fs_stat(ref) ~= nil
    if there then
      assert(os.remove(ref))
    end
    return { code = r.code, out = r.out, arrived = there, ran = take_marks() }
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
    if require("testing.platform").is_windows() then
      places = vim.tbl_filter(function(p)
        return not p.posix
      end, places)
    end
    -- one checkout for all of them, with the runner in one place at a time
    local shared = repository("places")
    ---@param p table
    ---@param text string The hook.
    ---@return { code: integer, out: string, arrived: boolean, ran: string }
    local function push_with_runner(p, text)
      foreign_runner(shared .. p[2], p[1])
      set_hook(shared, text)
      local r = push(shared, p[3])
      for _, dir in ipairs({ "/scripts", "/lua" }) do
        assert(vim.fn.delete(shared .. p[2] .. dir, "rf") == 0, p[1] .. ": the runner stays")
      end
      return r
    end

    -- without a runner in the repository, once for each value of $TESTING_NVIM_DIR
    local without = {}
    for _, p in ipairs(places) do
      local name, env = p[1], p[3]
      local value = env.TESTING_NVIM_DIR or ""
      if not without[value] then
        set_hook(shared, current)
        without[value] = push(shared, env)
      end
      local before = without[value]
      ok(before.code ~= 0 and not before.arrived, name .. ": not trusted, the push is blocked")
      has(before.out, "is not trusted", name .. ": testing.nvim says why")
      has(before.out, "could not run (exit 2", name .. ": and the hook what kind of no it is")

      local after = push_with_runner(p, current)
      eq(after, before, name .. ": the runner of the repository changes nothing and does not run")

      local earlier = push_with_runner(p, old)
      has(earlier.ran, name, name .. ": a hook of an earlier install goes on as it did")
      eq(hook.state_of(shared, old), "outdated", name .. ": `ci hook status` calls that one old")
      eq(hook.options_of(old).driver_dir, self_dir, name .. ": and reads its options")
      eq(hook.state_of(shared, current), "current", name .. ": the new one is up to date")
    end
    trust(shared)
    for _, p in ipairs(places) do
      local name = p[1]
      local trusted = push_with_runner(p, current)
      has(trusted.ran, name, name .. ": trusted, the runner of the repository does the work")
      eq({ trusted.code, trusted.arrived }, { 0, true }, name .. ": " .. trusted.out)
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
    local c = commit_hook(root)
    eq({ c.code, c.ran }, { 1, "" }, "recipe: only the runner of the repository: it is not started")
    has(c.out, "no testing.nvim outside this repository", "recipe: it says so")
    has(c.out, "TESTING_NVIM_DIR", "recipe: and what to do")
    put(app .. "/scripts/testing.lua", real)
    c = commit_hook(root)
    eq({ c.code, c.ran }, { 2, "" }, "recipe, not trusted: the installed one refuses")
    has(c.out, "is not trusted", "recipe: in its own words")
    trust(root)
    c = commit_hook(root)
    eq({ c.code, c.ran }, { 0, "deps\n" }, "recipe, trusted: the one of the repository: " .. c.out)

    -- beside the repository: a folder of the user, or one that came with another repository
    root = recipe("neighbour")
    foreign_runner(base .. "/neighbour/testing.nvim", "beside")
    eq(commit_hook(root).ran, "beside\n", "recipe: a testing.nvim beside the repository is yours")
    git(base .. "/neighbour", "init", "-q")
    c = commit_hook(root)
    eq({ c.code, c.ran }, { 2, "" }, "recipe: not when the folder is part of a repository")
    trust(root)
    eq(commit_hook(root).ran, "beside\n", "recipe: but once this one is trusted")
  end)
  vim.fn.delete(base, "rf")
  assert(done, err)
end
