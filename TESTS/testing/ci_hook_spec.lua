-- TESTS/testing/ci_hook_spec.lua -- `testing ci hook install|remove`: the pre-push hook in a temporary repository
-- (install, again, remove; a foreign hook is never touched; the hook of `:MyPlugins ci` is replaced), the script's text,
-- and the hook run for real with bash: a proven state passes without a run, an unproven one runs the profile, a red
-- profile blocks the push. The fixture repositories are copies of a few made with git: one git process each time would be
-- most of the starts of this spec, and a start is what costs on Windows.
-- It starts git (fixture repositories in the temp directory) and bash (the generated hook script): the key holds both
-- versions, git's configuration, the editor and the dependency checkouts (reviewed 2026-11-04).
-- @cache-allow spawn

---@diagnostic disable: need-check-nil, param-type-mismatch, missing-fields, duplicate-set-field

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
      msg .. " (missing " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end
  local function lacks(haystack, needle, msg)
    return ok(
      type(haystack) == "string" and haystack:find(needle, 1, true) == nil,
      msg .. " (found " .. vim.inspect(needle) .. " in " .. tostring(haystack):sub(1, 1500) .. ")"
    )
  end

  local hook = require("testing.ci.hook")
  local cli = require("testing.cli")
  local repos = dofile(
    vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/repo_support.lua"
  )

  -- the temporary repositories must not see this machine's git configuration (a global `core.hooksPath` would be a
  -- "pre-push hook that is not ours" in every one of them)
  local empty_config = vim.fn.tempname() .. "-gitconfig"
  vim.fn.writefile({}, empty_config)
  local saved_git_env = { vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM }
  vim.env.GIT_CONFIG_GLOBAL = empty_config
  vim.env.GIT_CONFIG_NOSYSTEM = "1"

  do
    local a = hook.parse({ "install", "--run=quick", "--verify=full" })
    eq({ a.action, a.run, a.verify }, { "install", "quick", "full" }, "args: install with profiles")
    eq(hook.parse({ "install" }).run, "fast", "args: the default profile to run is fast")
    eq(
      hook.parse({ "install" }).snapshot,
      true,
      "args: a snapshot of each pushed commit by default"
    )
    eq(
      hook.parse({ "install", "--no-snapshot" }).snapshot,
      false,
      "args: --no-snapshot runs in the working tree"
    )
    eq(hook.parse({ "install", "--snapshot" }).snapshot, true, "args: --snapshot says the default")
    local none, why = hook.parse({ "install", "--run=a b" })
    eq(none, nil, "args: a profile with a blank")
    has(why, "not a profile name", "args: ... is named")
    none, why = hook.parse({})
    eq(none, nil, "args: no action")
    has(why, "install, remove, status, guard or main-red", "args: ... is named")
    none = hook.parse({ "remove", "--frobnicate" })
    eq(none, nil, "args: an unknown argument")
    -- --all installs or reports over many repositories: with a hook step (guard, main-red) or remove it is an error,
    -- never an install below --repos-root
    for _, action in ipairs({ "remove", "guard", "main-red" }) do
      none, why = hook.parse({ action, "--all", "--repos-root=/r" })
      eq(none, nil, "args: --all with " .. action)
      has(why, "--all goes with install or status", "args: --all with " .. action .. " says why")
    end
    ok(hook.parse({ "status", "--all", "--repos-root=/r" }), "args: --all with status")
  end

  local text = hook.text({ run = "fast", verify = "full", driver_dir = "/opt/testing.nvim" })
  has(text, hook.MARK, "text: carries the mark")
  has(text, "testing_ci verify --profile=full && exit 0", "text: asks verify first")
  has(text, "--profile=fast --reuse", "text: runs the profile only when needed")
  has(text, '\ninstalled="/opt/testing.nvim"\n', "text: the runner that is asked first")
  has(
    text,
    '"$root" "$root/.deps/testing.nvim" "$root/../testing.nvim"',
    "text: a checkout of testing.nvim itself comes before the others"
  )
  lacks(text, "\\", "text: no backslash (Git Bash and Linux sh alike)")
  lacks(
    hook.text({ run = "fast", driver_dir = "/x" }),
    "verify --profile",
    "text: verify defaults to ci.default"
  )

  local tmp = vim.fs.normalize(vim.fn.tempname()) .. "-ci-hook"
  vim.fn.mkdir(tmp, "p")
  local nvim = vim.v.progpath

  local function write(path, body)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(body)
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
  local function git(root, ...)
    local res = vim
      .system({
        "git",
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.autocrlf=false",
        "-c",
        "maintenance.auto=false", -- no process behind a commit
        ...,
      }, { cwd = root, text = true })
      :wait(30000)
    ok(res.code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(res.stderr))
  end
  local function nv(script, ...)
    local parts =
      { ("%q"):format(nvim), '"--headless"', '"-u"', '"NONE"', '"-i"', '"NONE"', '"-l"' }
    parts[#parts + 1] = ("%q"):format(script)
    for _, a in ipairs({ ... }) do
      parts[#parts + 1] = ("%q"):format(a)
    end
    return "{ " .. table.concat(parts, ", ") .. " }"
  end

  ---The repositories made with git, by what is in them; every project is a copy.
  ---@type table<string, string>
  local templates, made = {}, 0
  ---@param name string
  ---@param ci_lua string
  ---@param files? table<string, string>
  local function project(name, ci_lua, files)
    local key = vim.inspect({ ci_lua, files or {} })
    if not templates[key] then
      made = made + 1
      local root = tmp .. "/template-" .. made
      write(
        root .. "/.testing.lua",
        "return { plugin = 'proj', minit = false, guards = { fs = 'off' }, ci = "
          .. ci_lua
          .. " }\n"
      )
      for rel, body in pairs(files or {}) do
        write(root .. "/" .. rel, body)
      end
      git(root, "init", "-q")
      git(root, "symbolic-ref", "HEAD", "refs/heads/main")
      git(root, "add", "-A")
      git(root, "commit", "-q", "-m", "init")
      templates[key] = root
    end
    local root = tmp .. "/" .. name
    repos.copy(templates[key], root)
    return root
  end

  local function run(...)
    local out, err = {}, {}
    local code = cli.main({ "ci", "hook", ... }, {
      out = function(s)
        out[#out + 1] = s
      end,
      err = function(s)
        err[#err + 1] = s
      end,
    })
    return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
  end

  local ECHO = "io.stdout:write('echo ok\\n')\n"
  local FAILS = "os.exit(3)\n"
  local CFG = "{ profiles = { fast = { 'echo' }, full = { 'echo' } }, default = 'full', steps = { echo = { run = "
    .. nv("lua/proj/echo.lua")
    .. " } } }"

  -- install, install again, remove
  do
    local root = project("install", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local path = root .. "/.git/hooks/pre-push"
    local res = run("install", "--root=" .. root)
    eq(res.code, 0, "install: exit 0 (" .. res.err .. ")")
    has(res.out, "pre-push hook installed", "install: said so")
    has(read(path), hook.MARK, "install: the hook is there")
    if not vim.uv.os_uname().sysname:find("Windows", 1, true) then
      local st = vim.uv.fs_stat(path)
      ok(st and bit.band(st.mode, tonumber("100", 8)) ~= 0, "install: executable")
    end
    local first = read(path)
    eq(run("install", "--root=" .. root).code, 0, "install again: exit 0")
    eq(read(path), first, "install again: the same hook")
    res = run("remove", "--root=" .. root)
    eq(res.code, 0, "remove: exit 0")
    eq(read(path), nil, "remove: the hook is gone")
    res = run("remove", "--root=" .. root)
    eq(res.code, 0, "remove again: nothing to do is not an error")
    has(res.out, "no pre-push hook", "remove again: said so")
  end

  -- a worktree of testing.nvim pushes with its own driver, not with the one baked in (2026-12-13: every worktree
  -- ran the older state of the main checkout); a repository with a scripts/testing.lua but no lua/testing is not
  -- testing.nvim and falls through to the driver baked in
  local bash_here = require("lib.nvim.cross.bash").find()
  if bash_here then
    local stub = "io.stderr:write('driver of the repository\\n')\nos.exit(0)\n"
    local own =
      project("own-driver", CFG, { ["scripts/testing.lua"] = stub, ["lua/testing/x.lua"] = "" })
    local other = project("other-driver", CFG, { ["scripts/testing.lua"] = stub })
    for _, r in ipairs({ own, other }) do
      write(
        r .. "/.git/hooks/pre-push",
        hook.text({
          run = "fast",
          driver_dir = r == own and hook._plugin_root() or tmp .. "/no-testing-nvim-here",
          snapshot = true,
        })
      )
    end
    local function push_hook(r)
      local res = vim
        .system({ bash_here, r .. "/.git/hooks/pre-push" }, {
          cwd = r,
          text = true,
          stdin = "",
          env = { TESTING_NVIM_DIR = "", NVIM_MACHINE_ROLE = "", TESTING_TRUST = "1" },
        })
        :wait(60000)
      return { code = res.code, out = (res.stdout or "") .. (res.stderr or "") }
    end
    local res = push_hook(own)
    eq(res.code, 0, "own driver: the hook of a testing.nvim checkout runs (" .. res.out .. ")")
    has(res.out, "driver of the repository", "own driver: ... with the checkout's own driver")
    res = push_hook(other)
    eq(
      res.code,
      1,
      "no lua/testing: not testing.nvim, the baked-in driver is missing (" .. res.out .. ")"
    )
    has(res.out, "testing.nvim was not found", "no lua/testing: ... and says so")
    lacks(res.out, "driver of the repository", "no lua/testing: its scripts/testing.lua is not run")
  end

  -- what the run prints reaches the error stream of the push: a caller that shows only stderr (`tasks push`) lost the
  -- failing step, and the hook said "above" over nothing
  if bash_here then
    -- on stdout: `print` goes to stderr under `nvim -l`, and the check below would hold for any hook
    local stub = "io.stdout:write('== gate: STEP-RED-REASON\\n')\nio.stdout:flush()\nos.exit(1)\n"
    local r =
      project("stderr-driver", CFG, { ["scripts/testing.lua"] = stub, ["lua/testing/x.lua"] = "" })
    write(
      r .. "/.git/hooks/pre-push",
      hook.text({ run = "fast", driver_dir = hook._plugin_root(), snapshot = false })
    )
    local res = vim
      .system({ bash_here, r .. "/.git/hooks/pre-push" }, {
        cwd = r,
        text = true,
        stdin = "",
        env = { TESTING_NVIM_DIR = "", NVIM_MACHINE_ROLE = "", TESTING_TRUST = "1" },
      })
      :wait(60000)
    eq(res.code, 1, "stderr: the red run blocks the push (" .. tostring(res.stderr) .. ")")
    has(res.stderr, "STEP-RED-REASON", "stderr: the failing step is on the error stream")
    eq(res.stdout, "", "stderr: nothing of the run is left on stdout")
  end

  -- install warns when the driver it bakes in is a linked worktree: once that goes, the hook finds nothing there
  do
    local main = project("wt-main", CFG)
    local linked = tmp .. "/wt-linked"
    git(main, "worktree", "add", "-q", "-b", "side", linked)
    eq(hook.linked_worktree(main), false, "linked worktree: the main checkout is none")
    eq(hook.linked_worktree(linked), true, "linked worktree: a worktree add is one")
    eq(hook.linked_worktree(tmp .. "/nowhere"), false, "linked worktree: no checkout is none")
    local saved_root, saved_linked = hook._plugin_root, hook.linked_worktree
    local root = project("wt-install", CFG)
    hook.linked_worktree = function(dir)
      return dir == saved_root()
    end
    local res = run("install", "--root=" .. root)
    hook.linked_worktree = saved_linked
    eq(res.code, 0, "install from a worktree: installed all the same (" .. res.err .. ")")
    has(res.out, "a linked worktree: once that is removed", "install from a worktree: warns")
    has(
      res.out,
      "install from the main checkout",
      "install from a worktree: ... and says what to do"
    )
    -- (this spec may itself run in a linked worktree: the main checkout is said here, not found)
    hook.linked_worktree = function()
      return false
    end
    res = run("install", "--root=" .. project("wt-install-main", CFG))
    hook.linked_worktree = saved_linked
    lacks(res.out, "warning", "install from the main checkout: no warning")
  end

  -- a hook of somebody else is never touched; the hook of :MyPlugins ci is replaced
  do
    local root = project("foreign", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local path = root .. "/.git/hooks/pre-push"
    write(path, "#!/bin/sh\necho mine\n")
    local res = run("install", "--root=" .. root)
    eq(res.code, 1, "foreign: install is refused")
    has(res.err, "not ours", "foreign: said so")
    eq(read(path), "#!/bin/sh\necho mine\n", "foreign: left alone")
    eq(run("remove", "--root=" .. root).code, 1, "foreign: remove is refused")
    eq(read(path), "#!/bin/sh\necho mine\n", "foreign: still there after remove")

    write(
      path,
      "#!/bin/sh\n"
        .. hook.LEGACY_MARK
        .. " (git push --no-verify skips it)\nbash scripts/ci.sh --fast\n"
    )
    res = run("install", "--root=" .. root)
    eq(res.code, 0, "legacy: install replaces the MyPlugins hook (" .. res.err .. ")")
    has(res.out, "replacing the one of :MyPlugins ci", "legacy: said so")
    has(read(path), hook.MARK, "legacy: now ours")
    lacks(read(path), "scripts/ci.sh", "legacy: the old command is gone")
    -- a foreign hook that merely mentions a mark is still foreign
    write(path, "#!/bin/sh\n# see " .. hook.MARK .. " and " .. hook.LEGACY_MARK .. "\necho mine\n")
    eq(
      run("install", "--root=" .. root).code,
      1,
      "a mark inside a comment does not make a hook ours"
    )
    eq(run("remove", "--root=" .. root).code, 1, "... nor may remove take it away")
    write(path, "#!/bin/sh\n" .. hook.LEGACY_MARK .. "\n")
    eq(run("remove", "--root=" .. root).code, 0, "legacy: remove takes the MyPlugins hook away too")
  end

  -- usage errors
  do
    local root = project("usage", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local res = run("install", "--run=nope", "--root=" .. root)
    eq(res.code, 2, "an unknown profile: exit 2")
    has(res.err, "unknown profile nope", "an unknown profile: named")
    eq(read(root .. "/.git/hooks/pre-push"), nil, "an unknown profile: nothing written")
    eq(run("install", "--root=" .. tmp).code, 2, "not a git checkout: exit 2")
    local bare = tmp .. "/noci"
    write(bare .. "/.testing.lua", "return { plugin = 'proj' }\n")
    git(bare, "init", "-q")
    res = run("install", "--root=" .. bare)
    eq(res.code, 2, "no ci section: exit 2")
    has(res.err, "no `ci` section", "no ci section: named")
  end

  -- a git that does not answer (killed at the limit on a full machine, or an end without a word) is no answer about the
  -- checkout: `ci hook` says so and changes nothing, it never calls a checkout no git checkout (2026-12-08, 2026-12-13)
  do
    local seen_env
    local function fake(res)
      return function(_, opts)
        seen_env = opts and opts.env
        return {
          wait = function()
            return res
          end,
        }
      end
    end
    local hooks, why, detail =
      hook.hooks_dir(tmp, fake({ code = 124, signal = 9, stdout = "", stderr = "" }))
    eq({ hooks, why }, { nil, "no_answer" }, "git killed at the limit: no answer, not no checkout")
    has(detail, "exit 124, signal 9", "git killed at the limit: the detail names it")
    hooks, why = hook.hooks_dir(tmp, fake({ code = 1, signal = 0, stdout = "", stderr = "" }))
    eq({ hooks, why }, { nil, "no_answer" }, "git ended without a word: no answer")
    hooks, why = hook.hooks_dir(
      tmp,
      fake({
        code = 128,
        signal = 0,
        stdout = "",
        stderr = "fatal: not a git repository (or any of the parent directories): .git",
      })
    )
    eq({ hooks, why }, { nil, "not_checkout" }, "git says not a git repository: no checkout")
    eq(
      { seen_env and seen_env.LC_ALL, seen_env and seen_env.LANGUAGE },
      { "C", "C" },
      "git is asked in English (LC_ALL=C, LANGUAGE=C): a German git's `kein Git-Repository` is never read as no answer"
    )

    local root = project("slow-git", CFG, { ["lua/proj/echo.lua"] = ECHO })
    -- swapped with rawset: an assignment of the field (and one back) is a second definition to LuaLS
    -- (duplicate-set-field), which holds a land
    local real = hook.hooks_dir
    rawset(hook, "hooks_dir", function()
      return nil, "no_answer", "exit 124, signal 9"
    end)
    local ok_run, res = pcall(run, "install", "--root=" .. root)
    local ok_status, st = pcall(run, "status", "--root=" .. root)
    rawset(hook, "hooks_dir", real)
    assert(ok_run, res)
    assert(ok_status, st)
    eq(res.code, 3, "git did not answer: install ends INFRA (exit 3), not as a usage error")
    has(res.err, "git did not answer within 10 s", "git did not answer: says so")
    eq(
      res.err:find("not a git checkout", 1, true),
      nil,
      "git did not answer: never 'not a git checkout'"
    )
    eq(
      read(root .. "/.git/hooks/pre-push"),
      nil,
      "git did not answer: nothing written (fail closed)"
    )
    eq(st.code, 3, "git did not answer: status ends INFRA too")
  end

  -- the hook run for real: a proven state passes without a run, an unproven one runs the profile, red blocks
  -- Git Bash on Windows: the first `bash` on the PATH can be the WSL launcher, which knows no Windows path
  local bash = require("lib.nvim.cross.bash").find()
  if bash then
    local env = {
      XDG_STATE_HOME = tmp .. "/xdg-state",
      XDG_DATA_HOME = tmp .. "/xdg-data",
      XDG_CACHE_HOME = tmp .. "/xdg-cache",
      XDG_CONFIG_HOME = tmp .. "/xdg-config",
      TESTING_NVIM_DIR = "",
      -- TESTING_TRUST: the temp projects are this spec's own, trusted explicitly (not through scripts/test.sh)
      TESTING_TRUST = "1",
    }
    local function sh(root, argv, stdin)
      local res =
        vim.system(argv, { cwd = root, text = true, env = env, stdin = stdin }):wait(120000)
      return { code = res.code, out = (res.stdout or "") .. (res.stderr or "") }
    end
    local driver = hook._plugin_root() .. "/scripts/testing.lua"

    local root = project("real", CFG, { ["lua/proj/echo.lua"] = ECHO })
    -- the working-tree hook: run by hand without refs, it checks the tree (a snapshot hook checks the pushed commits)
    eq(run("install", "--no-snapshot", "--root=" .. root).code, 0, "real: installed")
    local hook_path = root .. "/.git/hooks/pre-push"

    local res = sh(root, { bash, hook_path })
    eq(res.code, 0, "real: an unproven state runs the profile, green: exit 0 (" .. res.out .. ")")
    has(res.out, "not proven, running testing ci --profile=fast", "real: ran the profile")

    -- a complete run of the default profile is the proof: the hook then passes at once
    res = sh(
      root,
      { nvim, "--headless", "-u", "NONE", "-i", "NONE", "-l", driver, "ci", "--root=" .. root }
    )
    eq(res.code, 0, "real: the full run is green (" .. res.out .. ")")
    res = sh(root, { bash, hook_path })
    eq(res.code, 0, "real: a proven state passes (" .. res.out .. ")")
    lacks(res.out, "not proven", "real: ... without a run")

    -- a push of `testing ci land` from a checkout whose working tree is red (uncommitted, another session's edit):
    -- the hosted CI decides, the hook lets it through at `verify` (`landed`). Without the word the tree is checked
    write(root .. "/lua/proj/echo.lua", FAILS)
    res = sh(root, { bash, hook_path })
    eq(res.code, 1, "land: a red uncommitted change blocks a plain push (" .. res.out .. ")")
    local head = vim.trim(vim.fn.system({ "git", "-C", root, "rev-parse", "HEAD" }))
    local check_push = ("refs/heads/main %s refs/heads/ci/proj-x %s\n"):format(head, ("0"):rep(40))
    -- the variable alone is no way around the hook: without land's mark the push is checked as usual
    env.TESTING_LAND_PUSH = "1"
    res = sh(root, { bash, hook_path }, check_push)
    eq(res.code, 1, "land: the variable without a mark is refused (" .. res.out .. ")")
    lacks(res.out, "ci verify: landed", "land: ... verify does not say landed")
    -- with the mark land writes for exactly this push, the hook lets it through at verify
    local lm = require("testing.ci.land_mark")
    env.TESTING_LAND_PUSH = lm.write(root, { ref = "refs/heads/ci/proj-x", sha = head })
    res = sh(root, { bash, hook_path }, check_push)
    eq(res.code, 0, "land: the push of land passes over a red working tree (" .. res.out .. ")")
    has(res.out, "ci verify: landed", "land: ... said by verify")
    lacks(res.out, "not proven", "land: ... without a run of the tree")
    -- the same nonce for another push (main, before green) is refused by the guard
    res = sh(
      root,
      { bash, hook_path },
      ("refs/heads/main %s refs/heads/main %s\n"):format(head, ("0"):rep(40))
    )
    eq(
      res.code,
      1,
      "land: the mark of the check branch does not cover a push of main (" .. res.out .. ")"
    )
    lm.clear(root, env.TESTING_LAND_PUSH)
    env.TESTING_LAND_PUSH = nil

    -- a red profile blocks the push
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "break")
    res = sh(root, { bash, hook_path })
    eq(res.code, 1, "real: a red profile blocks the push (" .. res.out .. ")")
    has(res.out, "push blocked", "real: ... and says so")
    has(
      res.out,
      "testing ci is red (the failing step and its reason are above, on stderr)",
      "real: ... as red"
    )

    -- every exit code was "is red" once, also a run that could not start or ended without a verdict
    local hook_text = hook.text({ run = "fast", driver_dir = "x" })
    local fn = hook_text:match("\n(blocked%(%) {.-\n})\n")
    ok(fn ~= nil, "blocked: the hook defines its message by exit code")
    -- one bash for the three, each in a subshell: `blocked` ends the shell it is in
    local said = sh(root, {
      bash,
      "-c",
      (fn or "") .. '\nfor c in 1 2 3; do echo "== $c"; (blocked $c) 2>&1; echo "exit $?"; done',
    }).out
    for code, want in pairs({
      [1] = "testing ci is red (",
      [2] = "testing ci could not run (exit 2:",
      [3] = "testing ci ended without a verdict (exit 3:",
    }) do
      local words, exit = said:match(("== %d\n(.-)\nexit (%%d+)"):format(code))
      eq(exit, "1", ("blocked %d: the push is refused"):format(code))
      has(words, want, ("blocked %d: says what kind of no"):format(code))
    end

    -- the runs of the hook keep the normal priority: lowered, the gate of the tasks-vault got no CPU under load and
    -- ran into the 600 s limit of its step. A stand-in `nvim` on the PATH says what the hook hands it.
    local tc = hook_text:match("\n(testing_ci%(%) {[^\n]*})\n")
    ok(tc ~= nil, "priority: the hook defines testing_ci")
    local fake_bin = tmp .. "/fake-nvim-bin"
    write(fake_bin .. "/nvim", '#!/bin/sh\necho "priority=${TESTING_PRIORITY:-unset}"\n')
    local r = sh(root, {
      bash,
      "-c",
      -- `cd && pwd`: the directory as this bash spells it (a Windows `C:/...` would split the PATH at its colon)
      ('chmod +x "%s/nvim"; PATH="$(cd "%s" && pwd):$PATH"; unset TESTING_PRIORITY; driver=x; %s\ntesting_ci --profile=fast'):format(
        fake_bin,
        fake_bin,
        tc or ""
      ),
    })
    has(r.out, "priority=normal", "priority: the hook's runs keep the normal priority")
  end

  -- install --all: one line per repository of a root, a foreign hook is skipped (exit 1), a second run changes nothing
  do
    local a = project("fleet/a", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local b = project("fleet/b", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local c = project("fleet/c", CFG, { ["lua/proj/echo.lua"] = ECHO })
    write(b .. "/.git/hooks/pre-push", "#!/bin/sh\n# somebody else's hook\nexit 0\n")
    write(c .. "/.git/hooks/pre-push", "#!/bin/sh\n" .. hook.LEGACY_MARK .. "\nexit 0\n")
    write(tmp .. "/fleet/not-a-repo/readme.txt", "no .testing.lua here\n")
    local fleet = tmp .. "/fleet"
    local res = run("install", "--all", "--repos-root=" .. fleet)
    eq(res.code, 1, "all: a skipped repository makes exit 1 (" .. res.out .. res.err .. ")")
    has(res.out, "a                            installed", "all: a is installed")
    has(
      res.out,
      "b                            skipped: a pre-push hook that is not ours",
      "all: b is skipped"
    )
    has(res.out, "c                            replaced", "all: the legacy hook of c is replaced")
    has(res.out, "3 repositories, 1 skipped", "all: the summary")
    lacks(res.out, "not-a-repo", "all: a directory without a ci section is not a repository")
    has(read(a .. "/.git/hooks/pre-push"), hook.MARK, "all: the hook of a is ours")
    has(
      read(b .. "/.git/hooks/pre-push"),
      "somebody else's hook",
      "all: the foreign hook is untouched"
    )
    res = run("install", "--all", "--repos-root=" .. fleet)
    has(res.out, "a                            unchanged", "all again: a is unchanged")
    has(res.out, "c                            unchanged", "all again: c is unchanged")
    -- usage
    eq(run("install", "--all").code, 2, "all: needs a root")
    eq(run("remove", "--all", "--repos-root=" .. fleet).code, 2, "all: not with remove")
    eq(run("install", "--repos-root=" .. fleet).code, 2, "all: --repos-root needs --all")
    eq(
      run("install", "--all", "--repos-root=" .. tmp .. "/nope").code,
      2,
      "all: a root that is no directory"
    )
  end

  -- a global core.hooksPath whose own pre-push hands over to the repository's hook: ours goes to the repository's
  -- folder, the global hook is never touched, and a global hook that does not chain is still refused
  do
    local global = tmp .. "/global-hooks"
    local chain =
      '#!/bin/sh\n# guard\nhook="$(git rev-parse --git-common-dir)/hooks/pre-push"\n[ -x "$hook" ] && exec "$hook" "$@"\nexit 0\n'
    write(global .. "/pre-push", chain)
    local root = project("chained", CFG, { ["lua/proj/echo.lua"] = ECHO })
    repos.set(root .. "/.git", "core", "hooksPath", global)
    local res = run("install", "--root=" .. root)
    eq(res.code, 0, "chained: install works through the global hook (" .. res.err .. ")")
    has(res.out, "a global hook chains to it", "chained: said so")
    eq(read(global .. "/pre-push"), chain, "chained: the global hook is untouched")
    has(
      read(root .. "/.git/hooks/pre-push"),
      hook.MARK,
      "chained: ours is in the repository's folder"
    )
    eq(run("install", "--root=" .. root).code, 0, "chained: again")
    has(run("install", "--root=" .. root).out, "already installed", "chained: ... unchanged")
    eq(run("remove", "--root=" .. root).code, 0, "chained: remove takes ours away")
    eq(read(root .. "/.git/hooks/pre-push"), nil, "chained: ... from the repository's folder")
    eq(read(global .. "/pre-push"), chain, "chained: ... and leaves the global hook")

    local plain = project("global-plain", CFG, { ["lua/proj/echo.lua"] = ECHO })
    write(global .. "-plain/pre-push", "#!/bin/sh\necho no chain\nexit 0\n")
    repos.set(plain .. "/.git", "core", "hooksPath", global .. "-plain")
    res = run("install", "--root=" .. plain)
    eq(res.code, 1, "global without a chain: refused")
    eq(read(plain .. "/.git/hooks/pre-push"), nil, "global without a chain: nothing written")
  end

  -- a repository with a core.hooksPath of its own (Husky) whose hook runs the global one, which chains on: ours goes
  -- to the end of that chain, both other hooks stay, and a real push runs all three
  do
    local global = tmp .. "/husky-global-hooks"
    local global_text = table.concat({
      "#!/bin/sh",
      'input="$(cat)"',
      "echo global-guard-ran >&2",
      'hook="$(git rev-parse --git-common-dir)/hooks/pre-push"',
      'if [ -x "$hook" ]; then printf "%s" "$input" | "$hook" "$@"; exit $?; fi',
      "exit 0",
      "",
    }, "\n")
    write(global .. "/pre-push", global_text)
    vim.uv.fs_chmod(global .. "/pre-push", tonumber("755", 8))
    local husky_text = table.concat({
      "#!/bin/sh",
      "echo husky-ran >&2",
      'guard="$(git config --global core.hooksPath)"',
      'if [ -n "$guard" ] && [ -x "$guard/pre-push" ]; then',
      '  exec "$guard/pre-push" "$@"',
      "fi",
      "exit 0",
      "",
    }, "\n")
    local husky_config = vim.fn.tempname() .. "-gitconfig-husky"
    write(husky_config, "[core]\n\thooksPath = " .. global .. "\n")

    local function husky_project(name, hook_body)
      local root = project(name, CFG, { ["lua/proj/echo.lua"] = ECHO })
      write(root .. "/.husky/pre-push", hook_body)
      vim.uv.fs_chmod(root .. "/.husky/pre-push", tonumber("755", 8))
      repos.set(root .. "/.git", "core", "hooksPath", ".husky")
      return root
    end

    local root = husky_project("husky", husky_text)
    vim.env.GIT_CONFIG_GLOBAL = husky_config
    local res = run("install", "--root=" .. root)
    eq(res.code, 0, "husky: install works through the chain (" .. res.err .. ")")
    has(res.out, "hands over to the global hook", "husky: said so")
    eq(read(root .. "/.husky/pre-push"), husky_text, "husky: the husky hook is untouched")
    eq(read(global .. "/pre-push"), global_text, "husky: the global hook is untouched")
    has(read(root .. "/.git/hooks/pre-push"), hook.MARK, "husky: ours is at the end of the chain")
    res = run("status", "--root=" .. root)
    has(res.out, "up to date", "husky: status sees our hook, not a foreign one")

    -- a real push: husky, global guard, then ours, which refuses a direct push of main in a land repository
    write(root .. "/.github/workflows/ci.yml", 'on:\n  push:\n    branches: [main, "ci/**"]\n')
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "land workflow")
    local remote = tmp .. "/husky-remote.git"
    git(tmp, "init", "-q", "--bare", remote)
    local pushed = vim
      .system({ "git", "push", remote, "main" }, {
        cwd = root,
        text = true,
        env = { TESTING_NVIM_DIR = hook._plugin_root() },
      })
      :wait(120000)
    ok(pushed.code ~= 0, "husky: the direct push of main is refused")
    has(pushed.stderr, "husky-ran", "husky: the husky hook ran")
    has(pushed.stderr, "global-guard-ran", "husky: the global guard ran")
    has(pushed.stderr, "a direct push of main is refused", "husky: then our guard ran")

    res = run("remove", "--root=" .. root)
    eq(res.code, 0, "husky: remove takes ours away")
    eq(read(root .. "/.git/hooks/pre-push"), nil, "husky: ... from the repository's folder")
    eq(read(root .. "/.husky/pre-push"), husky_text, "husky: ... and leaves the husky hook")

    -- no hand-over that runs: only a comment, or a mere test for the file
    for name, body in pairs({
      ["husky-comment"] = '#!/bin/sh\n# guard="$(git config --global core.hooksPath)"\n# exec "$guard/pre-push"\nexit 0\n',
      ["husky-test-only"] = '#!/bin/sh\nguard="$(git config --global core.hooksPath)"\n[ -x "$guard/pre-push" ] && echo there\nexit 0\n',
      -- the exit code of the chain would be lost to what follows
      ["husky-no-exec"] = '#!/bin/sh\nguard="$(git config --global core.hooksPath)"\n"$guard/pre-push" "$@"\necho done\n',
      -- the refs would be gone before the hand-over
      ["husky-reads-stdin"] = '#!/bin/sh\ncat >/dev/null\nguard="$(git config --global core.hooksPath)"\nexec "$guard/pre-push" "$@"\n',
      ["husky-stdin-in-test"] = '#!/bin/sh\nguard="$(git config --global core.hooksPath)"\nif [ -n "$(cat)" ]; then\n  exec "$guard/pre-push" "$@"\nfi\n',
      -- reading a hook must never change the configuration
      ["husky-unset"] = '#!/bin/sh\nguard="$(git config --global --unset core.hooksPath)"\nexec "$guard/pre-push" "$@"\n',
    }) do
      local other = husky_project(name, body)
      res = run("install", "--root=" .. other)
      eq(res.code, 1, name .. ": refused")
      eq(read(other .. "/.git/hooks/pre-push"), nil, name .. ": nothing written")
      has(read(husky_config), "hooksPath", name .. ": the global configuration is as it was")
    end

    -- the hand-over runs, but the global hook ends the chain: ours would never run
    local dead = husky_project("husky-dead-end", husky_text)
    write(global .. "/pre-push", "#!/bin/sh\nexit 0\n")
    res = run("install", "--root=" .. dead)
    eq(res.code, 1, "husky, global without a chain: refused")
    eq(read(dead .. "/.git/hooks/pre-push"), nil, "husky, global without a chain: nothing written")

    vim.env.GIT_CONFIG_GLOBAL = empty_config
    vim.fn.delete(husky_config)
  end

  -- bash 3.2 (macOS, also as /bin/sh) refuses a `case` inside `$(...)`; checked on the text, so that every system sees it.
  local snapshot_text =
    hook.text({ run = "fast", driver_dir = "/d", snapshot = true, auto_trust = true })
  for hook_line in snapshot_text:gmatch("[^\n]+") do
    eq(
      hook_line:find("%$%(.*case ") == nil,
      true,
      "snapshot hook: no case inside a substitution: " .. hook_line
    )
  end

  -- `--snapshot`: the shell of the hook decides what is checked from what git hands it on stdin. The real text, with
  -- `testing ci` replaced by a stub that logs its arguments.
  local snapshot_bash = require("lib.nvim.cross.bash").find()
  if snapshot_bash then
    local root = project("snapshot-refs", CFG, { ["lua/proj/echo.lua"] = ECHO })
    local head = vim.trim(vim.fn.system({ "git", "-C", root, "rev-parse", "HEAD" }))
    local other = ("1"):rep(40)
    local zero = ("0"):rep(40)
    local log = tmp .. "/snapshot-refs.log"
    local driver_dir = vim.fs.dirname(vim.fs.dirname(require("testing.bindings.child").driver()))
    local script = tmp .. "/snapshot-refs-hook"
    ---@param verify_code integer exit code of the stubbed `verify`
    ---@param red? string the sha the stubbed snapshot run is red on
    ---@param guard_code? integer exit code of the stubbed `hook guard` (default 0)
    ---@param tree? boolean the working-tree hook (`--no-snapshot`)
    local function write_hook(verify_code, red, guard_code, tree)
      local hook_text = hook.text({ run = "fast", driver_dir = driver_dir, snapshot = not tree })
      local stub = ('testing_ci() { echo "$*" >> "%s"; case "$*" in "hook guard") return %d ;; verify*) return %d ;; *--rev=%s*) return 1 ;; esac; return 0; }'):format(
        log,
        guard_code or 0,
        verify_code,
        red or "none"
      )
      local replaced
      hook_text, replaced = hook_text:gsub("testing_ci%(%) {[^\n]*", function()
        return stub
      end)
      eq(replaced, 1, "snapshot hook: the stub replaced the runner")
      write(script, hook_text)
    end
    ---@param stdin string
    ---@return integer code
    ---@return string[] calls
    ---@return boolean guarded The hook asked `testing ci hook guard`.
    local function push(stdin, env)
      os.remove(log)
      local res = vim
        .system({ snapshot_bash, script }, { cwd = root, text = true, stdin = stdin, env = env })
        :wait(30000)
      local calls, guarded = {}, false
      for line in (read(log) or ""):gmatch("[^\r\n]+") do
        if line == "hook guard" then
          guarded = true
        else
          calls[#calls + 1] = line
        end
      end
      return res.code, calls, guarded
    end
    local function line(lref, sha, rref, rsha)
      return ("%s %s %s %s\n"):format(lref, sha, rref, rsha or zero)
    end

    write_hook(1)
    local code, calls = push(line("refs/heads/main", head, "refs/heads/main"))
    eq(code, 0, "snapshot hook: HEAD, not proven, green snapshot: passes")
    eq(calls[1], "verify", "snapshot hook: HEAD asks verify first")
    eq(calls[2], "--profile=fast --snapshot --rev=" .. head, "snapshot hook: ... then its snapshot")

    write_hook(0)
    code, calls = push(line("refs/heads/main", head, "refs/heads/main"))
    eq({ code, #calls }, { 0, 1 }, "snapshot hook: HEAD, proven: verify ends it")

    write_hook(0)
    code, calls = push(line("refs/heads/x", other, "refs/heads/x"))
    eq(code, 0, "snapshot hook: another commit than HEAD: green")
    eq(
      calls,
      { "--profile=fast --snapshot --rev=" .. other },
      "snapshot hook: verify says nothing about it"
    )

    write_hook(0, other)
    code = push(line("refs/heads/x", other, "refs/heads/x"))
    eq(code, 1, "snapshot hook: a red pushed commit blocks, however proven HEAD is")

    write_hook(1, head)
    code = push(line("refs/heads/main", head, "refs/heads/main"))
    eq(code, 1, "snapshot hook: a red HEAD blocks")

    write_hook(1)
    code, calls = push(
      line("refs/tags/v1", other, "refs/tags/v1") .. line("(delete)", zero, "refs/heads/gone", head)
    )
    eq({ code, #calls }, { 0, 0 }, "snapshot hook: a tag and a deletion run nothing")

    -- the working-tree hook: a push that names no commit (the deletion of land's check branch) checks nothing;
    -- one that names a commit asks verify and runs the tree as before
    write_hook(1, nil, nil, true)
    code, calls = push(line("(delete)", zero, "refs/heads/ci/proj-aaaa", head))
    eq({ code, #calls }, { 0, 0 }, "tree hook: a deletion runs nothing")
    code, calls = push(line("refs/tags/v1", other, "refs/tags/v1"))
    eq({ code, #calls }, { 0, 0 }, "tree hook: a tag runs nothing")
    code, calls = push(line("refs/heads/main", head, "refs/heads/main"))
    eq(
      { code, calls[1], calls[2] },
      { 0, "verify", "--profile=fast --reuse" },
      "tree hook: a pushed commit asks verify, then runs the tree"
    )
    write_hook(1)

    code, calls = push(
      line("refs/heads/a", other, "refs/heads/a") .. line("refs/heads/b", other, "refs/heads/b")
    )
    eq({ code, #calls }, { 0, 1 }, "snapshot hook: one commit on two branches runs once")

    -- the guard comes first: refused, no step runs
    local guarded
    write_hook(1, nil, 1)
    code, calls, guarded = push(line("refs/heads/main", head, "refs/heads/main"))
    eq(
      { code, #calls, guarded },
      { 1, 0, true },
      "snapshot hook: a refusing guard blocks before any step"
    )
    write_hook(0)
    code, calls, guarded = push(line("refs/heads/main", head, "refs/heads/main"))
    eq(calls[1], "verify", "snapshot hook: after a passing guard the steps run as before")
    eq({ code, guarded }, { 0, true }, "snapshot hook: the guard is asked on every push")

    -- the workstation runs no check (testing.machine refuses it): only the guard, then the push goes out
    local ws = { NVIM_MACHINE_ROLE = " WorkStation " }
    write_hook(1, head)
    code, calls, guarded = push(line("refs/heads/main", head, "refs/heads/main"), ws)
    eq(
      { code, #calls, guarded },
      { 0, 0, true },
      "snapshot hook on the workstation: the guard, no step, the push goes out"
    )
    write_hook(0, nil, 1)
    code, calls, guarded = push(line("refs/heads/main", head, "refs/heads/main"), ws)
    eq(
      { code, #calls, guarded },
      { 1, 0, true },
      "snapshot hook on the workstation: a refusing guard still blocks"
    )
    write_hook(1, head)
    code = push(line("refs/heads/main", head, "refs/heads/main"), { NVIM_MACHINE_ROLE = "default" })
    eq(code, 1, "snapshot hook on the private machine: the red step still blocks")
  end

  -- the guard itself: a direct push of main in a land repository (its workflow runs on ci/**) is refused
  do
    local LAND_WF = 'on:\n  push:\n    branches: [main, "ci/**"]\n'
    local function show_of(body)
      return function()
        return body
      end
    end
    local sha, zero = ("a"):rep(40), ("0"):rep(40)
    local function refs(rref, lsha)
      return ("refs/heads/x %s %s %s\n"):format(lsha or sha, rref, zero)
    end
    local code, msg = hook.guard("/r/proj", refs("refs/heads/main"), {}, show_of(LAND_WF))
    eq(code, hook.EXIT_REFUSED, "guard: direct push of main in a land repository: refused")
    has(msg, "testing ci land " .. sha:sub(1, 12), "guard: names land")
    has(msg, hook.DIRECT_PUSH_ENV .. "=1", "guard: names the way around on purpose")
    -- the mark itself, in a real git directory: written, read by its nonce only, expired, cleared
    do
      local lm = require("testing.ci.land_mark")
      local repo = vim.fs.normalize(vim.fn.tempname()) .. "-land-mark"
      vim.fn.mkdir(repo, "p")
      vim.fn.system({ "git", "-C", repo, "init", "-q" })
      local nonce =
        lm.write(repo, { ref = "refs/heads/main", sha = sha:upper(), main = true }, 1000)
      ok(
        type(nonce) == "string" and #nonce == 32,
        "mark: a nonce of 32 hex digits: " .. tostring(nonce)
      )
      local m = lm.read(repo, nonce, 1000)
      eq(m and m.sha, sha, "mark: read by its nonce (the commit in lower case)")
      eq(m and m.main, true, "mark: ... main after green")
      eq(lm.read(repo, "1", 1000), nil, "mark: not by the variable's old value")
      eq(lm.read(repo, ("f"):rep(32), 1000), nil, "mark: not by another nonce")
      eq(lm.read(repo, nonce, 1000 + lm.TTL_S + 1), nil, "mark: not after it expired")
      eq(lm.covers(m, refs("refs/heads/main")), true, "mark: covers its own push")
      eq(
        lm.covers(m, refs("refs/heads/main") .. refs("refs/heads/other")),
        false,
        "mark: not a push of two refs"
      )
      eq(lm.covers(m, ""), false, "mark: not an empty push")
      -- two lands in one checkout: each mark has its own file, clearing one leaves the other
      local other = lm.write(repo, { ref = "refs/heads/ci/x", sha = sha }, 1000)
      ok(other ~= nonce, "mark: each push its own nonce")
      lm.clear(repo, nonce)
      eq(lm.read(repo, nonce, 1000), nil, "mark: gone after clear")
      eq(
        lm.read(repo, other, 1000) and lm.read(repo, other, 1000).ref,
        "refs/heads/ci/x",
        "mark: the other one stays"
      )
      eq(lm.path(repo, "../../x" .. ("0"):rep(24)), nil, "mark: no path from the variable")
      -- a refusal names which check failed (it once said "no mark, an expired one, or other refs" for all three)
      local push_x = refs("refs/heads/ci/x")
      has(lm.why_not(repo, "1", push_x, 1000), "no nonce of land", "why: not a nonce")
      has(lm.why_not(repo, nonce, push_x, 1000), "no mark ", "why: the mark is gone")
      has(lm.why_not(repo, other, push_x, 1000 + lm.TTL_S + 5), "expired 5 s ago", "why: expired")
      has(lm.why_not(repo, other, "", 1000), "no refs on stdin", "why: git handed no refs")
      has(
        lm.why_not(repo, other, "", 1000),
        "the push changes nothing",
        "why: no refs names the no-op push"
      )
      has(
        lm.why_not(repo, other, refs("refs/heads/ci/y"), 1000),
        "the mark refs/heads/ci/x " .. sha,
        "why: another ref, with the mark's"
      )
      local _, said =
        hook.guard("/nonexistent/proj", push_x, { [hook.LAND_PUSH_ENV] = nonce }, show_of(LAND_WF))
      has(said, "  why: ", "guard: the refusal says why")
      eq(
        said:find("--root=", 1, true),
        nil,
        "guard: ... and does not send to --root, which changes nothing"
      )
      lm.clear(repo, other)
      vim.fn.delete(repo, "rf")
    end
    -- the mark in a linked worktree (`.git` is a file) and in the main checkout, found without `git rev-parse`: the
    -- hook refused land's mark with "has no git directory to look for the mark in" when that call failed under load
    -- (lsp.nvim, 2026-12-07/08), in a worktree on every try
    do
      local lm = require("testing.ci.land_mark")
      local base = vim.fs.normalize(vim.fn.tempname()) .. "-land-wt"
      local main_dir, wt_dir = base .. "/main", base .. "/wt"
      vim.fn.mkdir(main_dir, "p")
      local function g(dir, ...)
        return vim.trim(vim.fn.system(vim.list_extend({ "git", "-C", dir }, { ... })))
      end
      g(main_dir, "init", "-q")
      g(
        main_dir,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "a"
      )
      g(main_dir, "worktree", "add", "-q", wt_dir, "-b", "feat")
      local want_main = g(main_dir, "rev-parse", "--absolute-git-dir")
      local want_wt = g(wt_dir, "rev-parse", "--absolute-git-dir")
      ok(
        want_wt:find("/worktrees/", 1, true) ~= nil,
        "worktree: git names its own git directory: " .. want_wt
      )
      -- a machine on which `git rev-parse` does not answer (the 15 s limit, a spawn that fails)
      local real_system = vim.system
      vim.system = function()
        error("no process in this spec")
      end
      local fine, err = pcall(function()
        -- the same folder, not the same spelling: git resolves links (macOS: /var is /private/var), the file does not
        local function real(p)
          return p and vim.fs.normalize(vim.uv.fs_realpath(p) or p) or nil
        end
        eq(
          real(lm.git_dir(main_dir)),
          real(want_main),
          "git dir: the main checkout's .git folder, without git"
        )
        eq(
          real(lm.git_dir(wt_dir)),
          real(want_wt),
          "git dir: the worktree's from the gitdir line of .git, without git"
        )
        local nonce = lm.write(wt_dir, { ref = "refs/heads/ci/x", sha = sha })
        ok(nonce ~= nil, "worktree: land writes its mark")
        eq(
          lm.read(wt_dir, nonce) and lm.read(wt_dir, nonce).ref,
          "refs/heads/ci/x",
          "worktree: the hook reads it"
        )
        ok(
          vim.uv.fs_stat(want_wt .. "/" .. lm.PREFIX .. nonce .. ".json") ~= nil,
          "worktree: the mark is in the worktree's git directory"
        )
        lm.clear(wt_dir, nonce)
        -- no .git at all: the reason of git is in the refusal, not only "has no git directory"
        local lone = base .. "/lone"
        vim.fn.mkdir(lone, "p")
        has(
          lm.why_not(lone, ("a"):rep(32), refs("refs/heads/ci/x")),
          "has no git directory to look for the mark in (git rev-parse --absolute-git-dir did not start: ",
          "why: names why git found no git directory"
        )
      end)
      vim.system = real_system
      ok(fine, "worktree: " .. tostring(err))
      vim.fn.system({ "git", "-C", main_dir, "worktree", "remove", "--force", wt_dir })
      vim.fn.delete(base, "rf")
    end

    -- a push of land: only with its mark, only the push the mark names, main only after green
    local marks = {
      green = { nonce = "g", ref = "refs/heads/main", sha = sha, main = true },
      check = { nonce = "c", ref = "refs/heads/ci/proj-aaaa", sha = sha },
      early = { nonce = "e", ref = "refs/heads/main", sha = sha },
      gone = { nonce = "d", ref = "refs/heads/ci/proj-aaaa", delete = true },
    }
    local function read_mark(_, value)
      return marks[value]
    end
    local function land_guard(rref, value, lsha)
      return (
        hook.guard(
          "/r/proj",
          refs(rref, lsha),
          { [hook.LAND_PUSH_ENV] = value },
          show_of(LAND_WF),
          read_mark
        )
      )
    end
    eq(
      land_guard("refs/heads/main", "green"),
      hook.EXIT_OK,
      "guard: the push of land after green passes"
    )
    eq(
      land_guard("refs/heads/main", "1"),
      hook.EXIT_REFUSED,
      "guard: the variable without a mark is refused (no way around the hook)"
    )
    code, msg = hook.guard(
      "/r/proj",
      refs("refs/heads/ci/x"),
      { [hook.LAND_PUSH_ENV] = "1" },
      show_of(LAND_WF),
      read_mark
    )
    eq(code, hook.EXIT_REFUSED, "guard: ... also for a branch that is not main")
    has(msg, "not the one testing ci land announced", "guard: ... and says why")
    eq(
      land_guard("refs/heads/main", "early"),
      hook.EXIT_REFUSED,
      "guard: a mark for main before green is no leave to push main"
    )
    eq(
      land_guard("refs/heads/main", "check"),
      hook.EXIT_REFUSED,
      "guard: the mark of the check branch does not cover main"
    )
    eq(
      land_guard("refs/heads/ci/proj-aaaa", "check", ("b"):rep(40)),
      hook.EXIT_REFUSED,
      "guard: nor another commit on the check branch"
    )
    eq(
      land_guard("refs/heads/ci/proj-aaaa", "check"),
      hook.EXIT_OK,
      "guard: the check branch with its mark"
    )
    eq(
      land_guard("refs/heads/ci/proj-aaaa", "gone", zero),
      hook.EXIT_OK,
      "guard: the deletion of the check branch with its mark"
    )
    eq(
      hook.guard(
        "/r/proj",
        refs("refs/heads/main"),
        { [hook.DIRECT_PUSH_ENV] = "1" },
        show_of(LAND_WF)
      ),
      hook.EXIT_OK,
      "guard: on purpose passes"
    )
    eq(
      hook.guard("/r/proj", refs("refs/heads/ci/proj-aaaa"), {}, show_of(LAND_WF)),
      hook.EXIT_OK,
      "guard: the check branch of land passes"
    )
    eq(
      hook.guard(
        "/r/proj",
        refs("refs/heads/main"),
        {},
        show_of("on:\n  push:\n    branches: [main]\n")
      ),
      hook.EXIT_OK,
      "guard: a repository that does not land passes"
    )
    eq(
      hook.guard("/r/proj", refs("refs/heads/main"), {}, show_of(nil)),
      hook.EXIT_OK,
      "guard: no workflow at the commit passes"
    )
    eq(
      hook.guard("/r/proj", refs("refs/heads/main", zero), {}, show_of(LAND_WF)),
      hook.EXIT_OK,
      "guard: a deletion is not a push of commits"
    )
    eq(
      hook.guard("/r/proj", "", {}, show_of(LAND_WF)),
      hook.EXIT_OK,
      "guard: nothing pushed passes"
    )
  end

  -- status: the installed hook against what this version writes
  do
    local dir = vim.fn.tempname() .. "-hook-status"
    vim.fn.mkdir(dir, "p")
    vim.fn.system({ "git", "init", "-q", dir })
    vim.fn.writefile({
      "return { ci = { steps = { suite = {} }, profiles = { fast = { 'suite' } }, default = 'fast' } }",
    }, dir .. "/.testing.lua")
    local status = function(extra)
      local out, err = {}, {}
      local code = hook.main(vim.list_extend({ "status", "--root=" .. dir }, extra or {}), {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
      })
      return code, table.concat(out, "\n"), table.concat(err, "\n")
    end
    -- where git looks is asked once and is the same for every text below (install, husky and --all ask it each time)
    local ask_git = hook.hooks_dir
    local hooks = ask_git(dir)
    rawset(hook, "hooks_dir", function(asked, ...)
      if asked == dir then
        return hooks
      end
      return ask_git(asked, ...)
    end)
    local path = hooks .. "/pre-push"
    local driver = hook._plugin_root()
    local function put(body)
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      local f = assert(io.open(path, "wb"))
      f:write(body)
      f:close()
    end

    local code, out = status()
    eq(code, 0, "status: no hook: exit 0")
    has(out, "no pre-push hook", "status: no hook is said")

    -- every combination of options is read back from the text and is current
    for _, o in ipairs({
      { run = "fast" },
      { run = "full", verify = "strict" },
      { run = "fast", auto_trust = true },
      { run = "fast", snapshot = true },
      { run = "full", verify = "strict", auto_trust = true, snapshot = true },
    }) do
      local hook_text = hook.text(vim.tbl_extend("force", o, { driver_dir = driver }))
      local back = hook.options_of(hook_text)
      eq(
        { back.run, back.verify, back.auto_trust, back.snapshot },
        { o.run, o.verify, o.auto_trust == true, o.snapshot == true },
        "status: the options are read back: " .. vim.inspect(o)
      )
      put(hook_text)
      code, out = status()
      eq(code, 0, "status: what this version writes: exit 0: " .. vim.inspect(o))
      has(out, "up to date", "status: and is said to be up to date")
    end

    -- installed from another checkout: only the last place the hook looks differs, that is no older hook
    put(hook.text({ run = "fast", driver_dir = "E:/elsewhere/testing-s1" }))
    code, out = status()
    eq(code, 0, "status: another checkout of testing.nvim: exit 0: " .. out)
    has(out, "up to date", "status: and is not called out of date")

    -- the text of an earlier version: the hook of the macOS bug, a `case` inside `$(...)`, with its options kept
    local current = hook.text({
      run = "full",
      verify = "strict",
      driver_dir = driver,
      snapshot = true,
      auto_trust = true,
    })
    local old = current
      :gsub("pushed_commits%(%) {[^\n]*\n", "", 1)
      :gsub("%$%(pushed_commits%)", '$(echo "$refs" | case x in x) echo y;; esac)', 1)
    ok(old ~= current, "status: the spec made an older text")
    put(old)
    local before = vim.fn.readfile(path, "b")
    local outdated
    code, outdated = status()
    eq(code, 1, "status: an older text: exit 1")
    has(outdated, "out of date", "status: is said to be out of date")
    has(
      outdated,
      "testing ci hook install --run=full --verify=strict --auto-trust --root=",
      "status: names the line that renews it, with its options"
    )
    eq(vim.fn.readfile(path, "b"), before, "status: changes nothing")

    -- the line it names does what it says: afterwards it is current
    code = hook.main(
      { "install", "--run=full", "--verify=strict", "--auto-trust", "--snapshot", "--root=" .. dir },
      {
        out = function() end,
        err = function() end,
      }
    )
    if code == 0 then
      local after
      code, after = status()
      eq(code, 0, "status: after the install it names: exit 0")
      has(after, "up to date", "status: and up to date")
    end

    -- a working-tree hook from before the snapshot was the default (no --no-snapshot mark): out of date, renewed
    -- on a snapshot; one installed with --no-snapshot keeps it and is current
    local tree = hook.text({ run = "fast", driver_dir = driver, auto_trust = true })
    ok(tree:find(hook.NO_SNAPSHOT_MARK, 1, true) ~= nil, "status: --no-snapshot marks the hook")
    put((tree:gsub(vim.pesc(hook.NO_SNAPSHOT_MARK) .. "\n", "", 1)))
    code, out = status()
    eq(code, 1, "status: a working-tree hook of before: exit 1: " .. out)
    has(
      out,
      "testing ci hook install --run=fast --auto-trust --root=",
      "status: renewed on a snapshot (no --no-snapshot in the line)"
    )
    lacks(out, "--no-snapshot", "status: ... the working tree is not kept")
    put(tree)
    code, out = status()
    eq(code, 0, "status: a hook installed with --no-snapshot is current: " .. out)

    -- the hook of :MyPlugins ci is ours to replace: out of date
    put("#!/bin/sh\n" .. hook.LEGACY_MARK .. "\nexit 0\n")
    code, out = status()
    eq(code, 1, "status: the old hook of :MyPlugins ci: exit 1")
    has(out, "renew it", "status: and how")

    -- a hook that is not ours is not out of date, and stays as it is
    put("#!/bin/sh\necho mine\n")
    code, out = status()
    eq(code, 0, "status: a foreign hook: exit 0")
    has(out, "not ours", "status: is said to be foreign")
    eq(
      table.concat(vim.fn.readfile(path), "\n"),
      "#!/bin/sh\necho mine",
      "status: and is left alone"
    )

    rawset(hook, "hooks_dir", ask_git)

    -- --all: one line per repository; one out of date is exit 1
    local root = vim.fn.tempname() .. "-hook-all"
    vim.fn.mkdir(root .. "/a", "p")
    vim.fn.system({ "git", "init", "-q", root .. "/a" })
    vim.fn.writefile({
      "return { ci = { steps = { suite = {} }, profiles = { fast = { 'suite' } }, default = 'fast' } }",
    }, root .. "/a/.testing.lua")
    local all_path = hook.hooks_dir(root .. "/a") .. "/pre-push"
    vim.fn.mkdir(vim.fs.dirname(all_path), "p")
    local f = assert(io.open(all_path, "wb"))
    f:write(hook.text({ run = "fast", driver_dir = driver }) .. "# an older line\n")
    f:close()
    local lines = {}
    code = hook.main({ "status", "--all", "--repos-root=" .. root }, {
      out = function(s)
        lines[#lines + 1] = s
      end,
      err = function(s)
        lines[#lines + 1] = s
      end,
    })
    eq(code, 1, "status --all: one out of date: exit 1: " .. table.concat(lines, " | "))
    has(table.concat(lines, "\n"), "1 out of date", "status --all: counts them")
    local none = hook.parse({ "remove", "--all", "--repos-root=" .. root })
    eq(none, nil, "--all does not go with remove")
    vim.fn.delete(dir, "rf")
    vim.fn.delete(root, "rf")
  end

  vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM = saved_git_env[1], saved_git_env[2]
  vim.fn.delete(empty_config)
  vim.fn.delete(tmp, "rf")
end
