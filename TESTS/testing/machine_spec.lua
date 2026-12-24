-- TESTS/testing/machine_spec.lua -- `testing.machine`: on the workstation the reading commands and two narrow runs go on
-- (chosen files, `ci commit --quick`), everything else is refused (exit 2, nothing runs); a typo in the role is refused; the read-only token
-- of `ci remote` is the only one taken there. Each rule is red without its code.

---@diagnostic disable: need-check-nil, missing-fields, param-type-mismatch, duplicate-set-field

return function(H)
  local ok, eq, has = H.ok, H.eq, H.has
  local machine = require("testing.machine")
  local cli = require("testing.cli")

  local function env_of(t)
    return function(name)
      return t[name]
    end
  end
  local WS = env_of({ NVIM_MACHINE_ROLE = "workstation" })

  -- ── the role ──
  eq(machine.role(env_of({})), "default", "no role: the private machine")
  eq(machine.role(env_of({ NVIM_MACHINE_ROLE = "default" })), "default", "default")
  eq(
    machine.role(env_of({ NVIM_MACHINE_ROLE = " Workstation " })),
    "workstation",
    "trimmed, case does not matter"
  )
  local role, problem = machine.role(env_of({ NVIM_MACHINE_ROLE = "workstaton" }))
  eq(role, nil, "a typo is no role")
  has(problem, "neither workstation nor default", "the typo is named")

  -- ── in a spec's child: the user's role under the name the child carries ──
  local CARRIED = { TESTING_OUTER_NVIM_MACHINE_ROLE = "workstation" }
  eq(machine.is_workstation(env_of(CARRIED)), true, "a spec's child knows the workstation")
  eq(machine.narrow(env_of(CARRIED)), true, "... and that only narrow runs go on there")
  eq(
    machine.is_workstation(env_of(vim.tbl_extend("force", CARRIED, { NVIM_MACHINE_ROLE = "" }))),
    false,
    "a role the spec sets itself wins, an empty one too"
  )
  has(machine.run_refusal("run", env_of(CARRIED)), "refused", "a run from the editor is refused")
  eq(machine.refusal({ "ci" }, env_of(CARRIED)), nil, "a command line on a fixture is not")
  has(machine.user_config_refusal(env_of(CARRIED)), "workstation", "no sheet on the user's config")
  has(
    machine.user_config_refusal(env_of({ NVIM_MACHINE_ROLE = "wrkstn" })),
    "typo",
    "nor with a typo in the role"
  )
  eq(machine.user_config_refusal(env_of({})), nil, "on the private machine it runs")
  CARRIED.TESTING_OUTER_TESTING_ALLOW_WORKSTATION = "1"
  eq(machine.narrow(env_of(CARRIED)), false, "the permission comes along")
  eq(machine.user_config_refusal(env_of(CARRIED)), nil, "... for the sheets")
  eq(machine.run_refusal("run", env_of(CARRIED)), nil, "... and for the editor's run")
  do
    -- the engine that must not start there asks without a `getenv`
    local kept = vim.env.TESTING_OUTER_NVIM_MACHINE_ROLE
    vim.env.TESTING_OUTER_NVIM_MACHINE_ROLE = "workstation"
    eq(machine.is_workstation(), true, "read from this process as well")
    vim.env.TESTING_OUTER_NVIM_MACHINE_ROLE = kept
  end

  -- ── what is allowed there ──
  local allowed = {
    { "export", "--out", "x" },
    { "call", "fleet" },
    { "callers", "--base=HEAD~1" },
    { "ci", "remote" },
    { "ci", "overview", "--no-remote" },
    { "ci", "verify", "--json" },
    -- the pre-push hook and its land guard (they read git and write the hook file; no run)
    { "ci", "hook", "install" },
    { "ci", "hook", "guard" },
    { "ci", "hook", "status" },
    { "lint" },
    { "--help" },
    -- they decide themselves after loading the sheets: only manual ones run there (sheet_spec, sheet_session_spec)
    { "sheets", "run", "--task", "a/b" },
    { "sheets", "step", "a.sheet" },
    -- the narrow runs
    { "run", ".", "--file", "machine" },
    { "run", "--only=machine" },
    { ".", "--file=machine" },
    { "--file", "machine" },
    { "ci", "commit", "HEAD", "--quick" },
    { "ci", "commit", "HEAD", "--base=origin/main", "--quick", "--no-wsl", "--", "--cached" },
    { "ci", "commit", "HEAD", "--recall" },
  }
  for _, argv in ipairs(allowed) do
    eq(machine.refusal(argv, WS), nil, "allowed on the workstation: " .. table.concat(argv, " "))
  end
  local refused = {
    { "run", "." },
    { "ci" },
    { "ci", "--profile=fast" },
    { "ci", "--repos" },
    { "ci", "verify" },
    { "ci", "trust", "x" },
    { "." },
    { "run", ".", "--file" },
    { "run", ".", "--file=" },
    { "run", ".", "--file", "--cached" },
    { "run", ".", "--", "--file=machine" },
    { "run", ".", "--file=machine", "--watch" },
    { "fast", "--file=machine" },
    { "ci", "--file=machine" },
    { "ci", "commit", "HEAD" },
    { "ci", "commit", "HEAD", "--", "--quick" },
    { "ci", "commit", "HEAD", "--quick", "--wsl" },
    { "ci", "commit", "--range=a..b", "--quick" },
    { "ci", "commit", "--since=1.day", "--quick" },
    { "ci", "commit", "HEAD", "--quick", "--profile=browser" },
    { "ci", "land" },
    { "lint", "--fix" },
    { "sheets", "new", "--from-task", "a/b" },
    { "sheets", "prompt", "explain", "--task", "a/b" },
    { "fast" },
    { "migrate", "apply" },
  }
  for _, argv in ipairs(refused) do
    local msg = machine.refusal(argv, WS)
    ok(msg ~= nil, "refused on the workstation: " .. table.concat(argv, " "))
    if msg then
      has(msg, "refused on the workstation", "the message says why: " .. table.concat(argv, " "))
    end
  end
  eq(machine.refusal({ "ci" }, env_of({})), nil, "the private machine runs everything")
  -- the `testing ci` that `ci commit --quick` starts in the snapshot, and nothing else of `ci`
  local CHILD = env_of({ NVIM_MACHINE_ROLE = "workstation", [machine.QUICK_ENV] = "1" })
  eq(machine.refusal({ "ci", "--root=x" }, CHILD), nil, "the run of a quick check passes")
  ok(machine.refusal({ "ci", "land" }, CHILD) ~= nil, "a subcommand does not pass with it")
  ok(machine.refusal({ "run", "." }, CHILD) ~= nil, "nor does a whole suite")
  -- the steps of that run in its own process
  local steps = {
    { "run", "x", "--json", "f", "--affected=abc", "--cached" },
    { "conformance", "x", "--gate" },
    { "surface", "x" },
    { "budget", "x" },
    { "init", "x", "--workflow=public", "--check" },
  }
  for _, argv in ipairs(steps) do
    local what = table.concat(argv, " ")
    eq(machine.refusal(argv, CHILD), nil, "a step of a quick check: " .. what)
    ok(machine.refusal(argv, WS) ~= nil, "and refused by hand: " .. what)
  end
  for _, argv in ipairs({
    { "check-start", "x" },
    { "stamp", "x" },
    { "run", "x", "--affected=" },
    { "init", "x", "--update", "--write" },
    { "init", "x", "--check", "--write" },
  }) do
    ok(machine.refusal(argv, CHILD) ~= nil, "no step of it: " .. table.concat(argv, " "))
  end
  eq(machine.narrow(WS), true, "narrow: the workstation")
  eq(machine.narrow(env_of({})), false, "not narrow: the private machine")
  -- never WSL2 there, and it is not even probed (that starts wsl.exe)
  do
    local commit = require("testing.ci.commit")
    local get, probe = machine.getenv, commit.wsl_probe
    local probed = false
    machine.getenv = WS
    commit.wsl_probe = function()
      probed = true
      return true, true
    end
    local wsl, note = commit.choose_wsl({ quick = true, repos_roots = {} }, {})
    machine.getenv, commit.wsl_probe = get, probe
    eq(wsl, false, "a quick check stays on Windows on the workstation")
    has(note, "never in WSL2", "and says so")
    eq(probed, false, "WSL2 is not asked")
  end
  eq(
    machine.refusal(
      { "ci" },
      env_of({ NVIM_MACHINE_ROLE = "workstation", TESTING_ALLOW_WORKSTATION = "1" })
    ),
    nil,
    "TESTING_ALLOW_WORKSTATION=1 lifts it"
  )
  has(
    machine.refusal({ "export" }, env_of({ NVIM_MACHINE_ROLE = "wrkstn" })),
    "typo",
    "a typo refuses even a reading command"
  )
  has(machine.run_refusal("run", WS), "refused on the workstation", "the editor's run is refused")
  eq(machine.run_refusal("run", env_of({})), nil, "and allowed on the private machine")

  -- ── a selection that widened is no narrow run ──
  has(machine.wide_refusal(400, 400, WS), "400 of 400", "every spec file: refused")
  has(machine.wide_refusal(201, 400, WS), "more than half", "more than half: refused")
  eq(machine.wide_refusal(200, 400, WS), nil, "half: allowed")
  eq(machine.wide_refusal(10, 10, WS), nil, "a small project may run its few files")
  has(machine.wide_refusal(11, 11, WS), "11 of 11", "one more is refused")
  eq(machine.wide_refusal(400, 400, env_of({})), nil, "the private machine runs what it likes")
  do
    -- the run itself asks: `--file=_spec` matches every file, and no spec starts
    local root = vim.fs.normalize(vim.fn.tempname())
    vim.fn.mkdir(root .. "/TESTS", "p")
    for i = 1, 11 do
      vim.fn.writefile(
        { ('vim.fn.writefile({ "x" }, %q)'):format(root .. "/ran") },
        ("%s/TESTS/a%02d_spec.lua"):format(root, i)
      )
    end
    local said = {}
    local get = machine.getenv
    machine.getenv = WS
    local done, code = pcall(cli.main, { "run", root, "--file=_spec", "--no-cache" }, {
      out = function() end,
      err = function(s)
        said[#said + 1] = s
      end,
      getenv = WS,
    })
    machine.getenv = get
    eq(done, true, "the run answers: " .. tostring(code))
    eq(code, 2, "exit 2")
    has(table.concat(said, "\n"), "11 of 11 spec files", "with the reason")
    eq(vim.uv.fs_stat(root .. "/ran"), nil, "no spec ran")
    vim.fn.delete(root, "rf")
  end

  -- ── the command line: exit 2 and nothing started ──
  local errs = {}
  local started = false
  local code = cli.main({ "ci", "--profile=fast" }, {
    out = function() end,
    err = function(s)
      errs[#errs + 1] = s
    end,
    getenv = WS,
    inproc = {
      run = function()
        started = true
        error("must not run")
      end,
    },
  })
  eq(code, 2, "testing ci on the workstation: exit 2")
  eq(started, false, "nothing was started")
  has(table.concat(errs, "\n"), "refused on the workstation", "the message reaches stderr")
  -- `testing sheets run` passes the gate of the command line: the command itself decides (only manual sheets)
  errs = {}
  cli.main({ "sheets", "run", "--task", "a/b", "--root", vim.fn.tempname() }, {
    out = function() end,
    err = function(s)
      errs[#errs + 1] = s
    end,
    getenv = WS,
  })
  ok(
    not table.concat(errs, "\n"):find("is refused on the workstation", 1, true),
    "sheets run passes the gate of the command line: " .. table.concat(errs, "\n")
  )

  -- ── the token of ci remote ──
  local remote = require("testing.ci.remote")
  local real_getenv = machine.getenv
  machine.getenv = WS
  local saved = vim.uv.os_getenv(remote.TOKEN_ENV)
  vim.uv.os_setenv(remote.TOKEN_ENV, "")
  local token, why = remote.deps.token()
  eq(token, nil, "workstation without the read-only token: none (gh auth token is not tried)")
  has(why, "read-only token", "and the reason says so")
  vim.uv.os_setenv(remote.TOKEN_ENV, "ro-token-1")
  token, why = remote.deps.token()
  eq(token, "ro-token-1", "the read-only token is taken")
  eq(why, "env:" .. remote.TOKEN_ENV, "its source")
  vim.uv.os_setenv(remote.TOKEN_ENV, saved or "")
  machine.getenv = real_getenv
end
