---@module 'testing.cli'
-- @cache-env TESTING_DEBUG TESTING_STAMP_SECRET
---@brief Command-line entry: `nvim -n -i NONE --headless -u NONE -l scripts/testing.lua [run|init|list|doctor] <root> [options]`.
---@description
--- Parses the arguments (`testing.args`), loads the project's `.testing.lua`
--- (`testing.config.project`), resolves its dependencies (`testing.deps`), and hands the run to
--- `testing.run.project`. Returns the process exit code (the caller, `scripts/testing.lua`, passes
--- it to `os.exit`):
---
---   0  every case passed (skips are reported and never green; `--strict` makes them red)
---   1  at least one case failed, errored or timed out
---   2  usage or configuration error (unknown option, no root, unusable `.testing.lua`, nothing to run)
---   3  infrastructure error (a dependency is missing, the IR cannot be written or validated, a
---      reporter failed, the editor was quit under the run, any internal error)
---
--- `testing migrate ...` is the migration tooling (`testing.migrate.main`), see docs/MIGRATING.md.
---
--- `main` never raises: everything that can raise runs under `xpcall`, and a raise is exit code 3
--- with a message on stderr (set `TESTING_DEBUG=1` for the traceback).
---
--- Accuracy rule: an option that is parsed but not implemented is REFUSED with exit code 2 (see
--- `M.UNWIRED`, empty since M1 wired every option), never silently ignored; a run that dropped
--- `--filter` would be a green verdict about something else. Whoever adds an option that has no
--- behavior yet lists its canonical name there.
---
--- Everything after "arguments, config and dependencies are fine" lives in `testing.run.project`:
--- discovery, selection, the run, reporters, history, the sentinel.

local testing_paths = require("testing.paths")
local args_mod = require("testing.args")
local project = require("testing.run.project")

local M = {}

M.EXIT_OK = project.EXIT_OK
M.EXIT_FAILED = project.EXIT_FAILED
M.EXIT_USAGE = project.EXIT_USAGE
M.EXIT_INFRA = project.EXIT_INFRA

---Options (canonical names of `Testing.Args.given`) that parse and validate but have no behavior
---yet. Using one is exit code 2 with a message that says so. Empty: M1 wired them all.
---@type table<string, true>
M.UNWIRED = {}

---Names that `testing.args` ACCEPTS so that the parser does not reject them, but that nothing dispatches
---yet. Using one is exit code 2 with a message that says so: never silently ignored. Empty since the
---integration step wired the cache and affected options and the `conformance` and `surface` commands.
---@type { options: table<string, string>, commands: table<string, true> }
M.RESERVED = { options = {}, commands = {} }

---Subcommands that have their own arguments and exit codes: they are handed to their module before the
---run options are parsed (like `migrate`).
---@type table<string, true>
M.OWN_ARGS = { migrate = true, conformance = true, surface = true }

---@class Testing.Cli.Services
--- Seams for specs; the defaults are the real process streams and modules.
---@field out? fun(s: string) stdout line sink
---@field err? fun(s: string) stderr line sink
---@field inproc? table `testing.run.inproc` (run, list, sanitize)
---@field discover? table `testing.discover` (discover, order)
---@field state_dir? string Replaces `stdpath('state')` for the history.
---@field color? boolean Forces the colour decision of the terminal reporter.
---@field env? table<string, string|nil> Environment that chooses the reporter (`TESTING_REPORTER`, `TESTING_AGENT`, `AI_AGENT`, `CLAUDECODE`), the cache home and the repositories root of `testing call` (`TESTING_REPOS_ROOT`); only `scripts/testing.lua` sets it.
---@field trust? Testing.Trust.Ctx Arms the workspace trust gate for this call (`testing.trust`); only `scripts/testing.lua` sets it, so a Lua caller of `main` is not gated. `--trust` in the arguments sets its `save`.
---@field getenv? fun(name: string): string|nil Replaces the environment read of the machine role (`testing.machine`; specs).
---@field on_incomplete? fun(files: string[]) Told which spec files a stopped, partial or sharded run did not run to the end (`testing.ci`).
---@field on_empty_shard? fun(why: string) Told that the shard of this run holds no spec file: nothing ran, on purpose (`testing.ci`).
---@field script? string Path of the entry script (the `rerun:` line of the agent reporter).
---@field budget? table Replaces single seams of `testing budget` (`testing.budget.main`): `run`, `machine`.
---@field cache_dir? string Replaces `stdpath('cache')` for the result cache (specs).
---@field cache? table Replaces `testing.cache` (specs).
---@field affected? table Replaces single seams of the affected selection: `affected`, `getenv`, `run`, `provider` (specs).
---@field watch? table Replaces single seams of the `--watch` loop (`testing.run.watch.run_cli`): `wait`, `run`, `source`, `scan`, `clock`, ...
---@field export_after? Testing.ExportAuto The export after `ci commit` / `ci land` (`testing.export.auto`); only `scripts/testing.lua` sets it, from `TESTING_EXPORT_DIR`.
---@field export_vault? string The task vault an export asks which tasks name its findings (`testing.export.findings`); only `scripts/testing.lua` sets it, from `TASKS_VAULT`.

---Facts of one invocation after validation, before anything runs.
---@class Testing.Cli.RunPlan
---@field args Testing.Args
---@field root string Absolute, normalized, no trailing slash.
---@field project Testing.ProjectConfig
---@field rtp_dirs string[] Absolute `--rtp` directories.
---@field argv string[] The effective arguments (stored in the IR header).
---@field stamp? table The own flags of `testing stamp` (`--out`, `--note`): the run writes a stamp after a complete green verdict.
---@field last_report? table The report of the run (`run_measured`), for the metrics line.
---@field linked? Testing.LinkedTmp.Pair `--linked-tmp`: the pair of this run.
---@field unproven? boolean `--linked-tmp`: a child had no proof, so this run says nothing.
---@field sharded_out? string[] Spec files of the other shards (`--shard`), which this run does not run.

---Parse; kept as a delegate for callers of the M0 API.
---@param argv string[]
---@return Testing.Args|nil
---@return string|nil problem
function M.parse(argv)
  return args_mod.parse(argv)
end

---The arguments as a plain list (`arg` also carries the interpreter at index <= 0).
---@param argv string[]
---@return string[]
local function clean_argv(argv)
  local list = {}
  for i = 1, #argv do
    list[i] = tostring(argv[i])
  end
  return list
end

---@param path string
---@return string
local function abs(path)
  return testing_paths.root(path)
end

---@type fun(plan: Testing.Cli.RunPlan, sv: Testing.Run.Services): integer|nil
local apply_shard
---@type fun(plan: Testing.Cli.RunPlan, sv: Testing.Run.Services): integer
local run_measured

---Cores minus one, at least 1: what `--jobs auto` and `jobs = "auto"` mean.
---@param cpus? integer Number of cores (default: what libuv reports).
---@return integer
function M.auto_jobs(cpus)
  cpus = cpus or #(vim.uv.cpu_info() or {})
  return math.max(1, cpus - 1)
end

---Print the effective configuration and the dependency report (`testing doctor`).
---@param plan Testing.Cli.RunPlan
---@param loaded Testing.ProjectConfig.Loaded
---@param say fun(s: string)
---@return integer exit_code 0, or 3 when a dependency the run needs is missing
local function doctor(plan, loaded, say)
  local deps = require("testing.deps")
  say("testing doctor")
  say("root:    " .. plan.root)
  say("running: " .. deps.self_dir())
  say("config:  " .. (loaded.path or "none (.testing.lua not found, defaults)"))
  for _, p in ipairs(loaded.problems) do
    say("  warning: " .. p)
  end
  say("resolved configuration:")
  for line in vim.inspect(plan.project):gmatch("[^\n]+") do
    say("  " .. line)
  end

  local run_opts = require("testing.run.options").of(plan)
  say(
    ("child editors: isolated=%s jobs=%d host=%s filetype=%s disable_first_run=%s env_allow=%s"):format(
      run_opts.isolated,
      run_opts.jobs,
      run_opts.host,
      tostring(run_opts.filetype),
      tostring(run_opts.disable_first_run),
      #run_opts.env_allow > 0 and table.concat(run_opts.env_allow, ",") or "-"
    )
  )

  local guard_modes = {}
  for _, name in ipairs(require("testing.run.options").GUARD_NAMES) do
    guard_modes[#guard_modes + 1] = ("%s=%s"):format(name, tostring(run_opts.guards[name]))
  end
  say(("guards: %s"):format(table.concat(guard_modes, " ")))
  say(
    ("guard_allow: fs=%d spawn=%d network=%d; pool: size=%d reuse=%s; determinism=%s isolate_home=%s trace=%s; soft_keep=%s"):format(
      #run_opts.guard_allow.fs,
      #run_opts.guard_allow.spawn,
      #run_opts.guard_allow.network,
      run_opts.pool.size,
      tostring(run_opts.pool.reuse),
      tostring(run_opts.determinism),
      tostring(run_opts.isolate_home),
      tostring(run_opts.trace),
      #run_opts.soft_keep > 0 and table.concat(run_opts.soft_keep, ",") or "-"
    )
  )

  say(
    ("shard: balance=%s durations=%s; watch: debounce=%d ms max_wait=%d ms poll=%d ms; budget: factor=%g baseline=%s"):format(
      plan.project.shard.balance,
      plan.project.shard.durations or "-",
      plan.project.watch.debounce_ms,
      plan.project.watch.max_wait_ms,
      plan.project.watch.poll_ms,
      plan.project.budget.factor,
      plan.project.budget.baseline
    )
  )

  say("dependencies:")
  local code = M.EXIT_OK
  ---@param row table
  local function show(row, required)
    if row.ok then
      say(("  ok       %s -> %s (%s)"):format(row.name, row.dir, row.source))
    else
      say(("  %s %s"):format(required and "MISSING " or "absent  ", row.name))
      for line in row.message:gmatch("[^\n]+") do
        say("      " .. line)
      end
      if required then
        code = M.EXIT_INFRA
      end
    end
  end
  show(deps.report({ "lib.nvim" }, deps.self_dir())[1], true)
  -- testing.nvim as seen from the project: only informative, the running copy is the one that counts.
  show(deps.report({ "testing.nvim" }, plan.root)[1], false)
  for _, row in ipairs(deps.report(plan.project.deps, plan.root)) do
    show(row, true)
  end
  return code
end

---The services with `wsl_lane`, how the checks in WSL2 are asked for (Windows only; a spec hands in its own).
---@param sv table
---@return table
local function with_wsl_lane(sv)
  local services = vim.tbl_extend("keep", {}, sv)
  if services.wsl_lane == nil and require("testing.platform").is_windows() then
    services.wsl_lane = require("testing.ci.wsl").lane
  end
  return services
end

---`testing conformance ...` and `testing surface ...`: the suite and the surface report have their own
---arguments (`--gate`, `--from`, ...) and exit codes. `conformance` prints through the sinks and returns the
---code; `surface` returns the code and the text (stderr for a usage error).
---@param command "conformance"|"surface"
---@param rest string[]
---@param sv Testing.Run.Services
---@return integer exit_code
local function run_own(command, rest, sv)
  local cwd = vim.fn.getcwd()
  if command == "conformance" then
    return require("testing.conformance").main(rest, { out = sv.out, err = sv.err, cwd = cwd })
  end
  local code, text = require("testing.surface").main(rest, { cwd = cwd })
  text = (tostring(text or ""):gsub("\n+$", ""))
  if text ~= "" then
    ((code == 2 or code == 3) and sv.err or sv.out)(text)
  end
  return code
end

---`testing migrate [dry-run|apply] [<path>] [--json] [--markdown] [--check] [--fleet-root=<dir>]`: the
---migration tooling (`testing.migrate`) has its own arguments and exit codes (0 done or nothing to do,
---1 `--check` found work, 2 refused or bad usage, 3 the root cannot be analysed), so it is dispatched
---before the run options are parsed.
---@param rest string[] The arguments after `migrate`.
---@param sv Testing.Run.Services
---@return integer exit_code
local function run_migrate(rest, sv)
  local code, text = require("testing.migrate").main(rest, { cwd = vim.fn.getcwd() })
  text = tostring(text or "")
  -- the sinks add the newline themselves; usage and refusals belong on stderr
  local sink = code == 2 and sv.err or sv.out
  sink((text:gsub("\n+$", "")))
  return code
end

local INIT_USAGE =
  "usage: testing init [<root>] [--force] [--hooks] [--plugin=<name>]\n       testing init [<root>] --workflow=two-runner|two-runner-private|hosted [--force]\n       testing init [<root>] --workflow=public [--force | --check]\n       testing init --workflow=public --fleet [--repos-root=<dir>]... [--write [--sig=<sig>]...]\n       testing init [<root>] --update [--write [--force | --force-comments] | --check]"

---`testing init [<root>] [--force] [--hooks] [--plugin=<name>]`: generate the test setup (`testing.scaffold`),
---`testing init [<root>] --workflow=<kind> [--force]`: write only the two-runner workflow with its macOS leg, and
---`testing init [<root>] --update [--write [--force | --force-comments] | --check]`: bring `scripts/test.sh` and `TESTS/minimal_init.lua`
---to the current templates (`testing.scaffold.update`; a preview with the diff unless `--write`; `--write` holds back a
---file with a risk, uncommitted changes or comments of your own that would be lost unless `--force`; `--force-comments`
---covers the comments only). Nothing of the project runs here, so the trust gate does
---not apply (`--trust` is accepted and does nothing). Exit codes: 0 done (or up to date), 1 `--check` found code that
---is out of date or `--write` held a file back, 2 bad usage, 3 nothing to update or a file could not be rendered or
---written.
---@param rest string[] The arguments after `init`.
---@param sv Testing.Run.Services
---@return integer exit_code
local function run_init(rest, sv)
  local o, root = { plugin = nil }, nil
  -- `--fleet`: lists of their own, `o` holds one value per key
  local repos_roots, sigs = {}, {}
  for _, a in ipairs(rest) do
    local key, value = a:match("^%-%-([%w-]+)=(.*)$")
    if key == "repos-root" then
      repos_roots[#repos_roots + 1] = value
    elseif key == "sig" then
      sigs[#sigs + 1] = value
    elseif key == "plugin" then
      o.plugin = value
    elseif key == "workflow" then
      o.workflow = value
    elseif
      a == "--force"
      or a == "--force-comments"
      or a == "--hooks"
      or a == "--update"
      or a == "--write"
      or a == "--check"
      or a == "--fleet"
    then
      o[a:sub(3):gsub("-", "_")] = true
    elseif a == "-h" or a == "--help" then
      sv.out(INIT_USAGE)
      return 0
    elseif a == "--trust" or a == "--trust-once" then
      -- accepted like by every command; init runs nothing of the project, so there is nothing to trust
      o.trust = true
    elseif a:sub(1, 1) ~= "-" and root == nil then
      root = a
    else
      sv.err(("testing: init: unknown argument %s\n%s"):format(a, INIT_USAGE))
      return 2
    end
  end
  -- `--fleet`: every repository below the roots, compared with the template (testing.ci.workflow_fleet)
  if o.fleet or #repos_roots > 0 or #sigs > 0 then
    local misuse = not o.fleet and "--repos-root and --sig go with --fleet"
      or o.workflow ~= "public" and "--fleet goes with --workflow=public"
      or (root or o.force or o.check or o.update or o.hooks or o.plugin or o.force_comments) and "--fleet takes --repos-root, --write and --sig, no <root> and nothing else"
      or (#sigs > 0 and not o.write) and "--sig goes with --write"
    if misuse then
      sv.err(("testing: init: %s\n%s"):format(misuse, INIT_USAGE))
      return 2
    end
    if #repos_roots == 0 then
      local dir = vim.env.REPOS_DIR
      if not dir or dir == "" then
        sv.err("testing: init --fleet: set --repos-root=<dir> or $REPOS_DIR\n" .. INIT_USAGE)
        return 2
      end
      repos_roots[1] = dir
    end
    local roots = {}
    for i, r in ipairs(repos_roots) do
      roots[i] = testing_paths.root(r):gsub("/+$", "")
    end
    return require("testing.ci.workflow_fleet").run(
      { roots = roots, write = o.write, sigs = sigs },
      sv
    )
  end
  root = testing_paths.root(root or "."):gsub("/+$", "")
  -- `--workflow=public` is generated from `ci.workflow` (testing.ci.workflow): written, replaced or compared
  if o.workflow == "public" then
    local misuse = (o.update or o.hooks or o.plugin or o.write or o.force_comments)
      and "--workflow=public takes --force or --check, nothing else"
    if misuse or (o.force and o.check) then
      sv.err(
        ("testing: init: %s\n%s"):format(
          misuse or "--force and --check exclude each other",
          INIT_USAGE
        )
      )
      return 2
    end
    return require("testing.ci.workflow").run(
      root,
      o.check and "check" or o.force and "force" or "create",
      sv
    )
  end
  local misuse = (o.write or o.check) and not o.update and "--write and --check go with --update"
    or (o.write and o.check) and "--write and --check exclude each other"
    or (o.update and (o.hooks or o.plugin)) and "--update takes neither --hooks nor --plugin"
    or (o.update and (o.force or o.force_comments) and not o.write) and "--force and --force-comments go with --update only together with --write"
    or (not o.update and o.force_comments) and "--force-comments goes with --update"
    or (o.workflow and (o.update or o.hooks or o.plugin)) and "--workflow takes neither --update, --hooks nor --plugin"
    or (o.workflow and not require("testing.scaffold").WORKFLOWS[o.workflow])
      and ("unknown workflow %s"):format(vim.inspect(o.workflow))
  if misuse then
    sv.err(("testing: init: %s\n%s"):format(misuse, INIT_USAGE))
    return 2
  end
  if vim.fn.isdirectory(root) ~= 1 then
    sv.err("testing: init: not a directory: " .. root)
    return 2
  end
  if o.update then
    local update = require("testing.scaffold.update")
    local plan = update.plan(root)
    local written, errors, held = {}, {}, {}
    if o.write then
      written, errors, held =
        update.apply(plan, { force = o.force, force_comments = o.force_comments })
    end
    local shown = { diff = not o.write and not o.check, written = written, held = held }
    for _, line in ipairs(update.lines(plan, shown)) do
      sv.out(line)
    end
    for _, e in ipairs(errors) do
      sv.err("testing: init: " .. e)
    end
    if #plan.errors > 0 or #errors > 0 then
      return 3
    end
    if #held > 0 then
      return 1
    end
    local stale, stale_code = 0, 0
    for _, f in ipairs(plan.files) do
      stale = stale + (f.changed and 1 or 0)
      stale_code = stale_code + (f.code_changed and f.changed and 1 or 0)
    end
    -- a comment of the repository's own is not drift: a CI step must not stay red for a reason someone wrote down
    if o.check and stale_code > 0 then
      return 1
    end
    if not o.write and not o.check and stale > 0 then
      sv.out(("%d file(s) out of date; `testing init --update --write` writes them"):format(stale))
    end
    return 0
  end
  local scaffold = require("testing.scaffold")
  local result = scaffold.init(
    root,
    { force = o.force, hooks = o.hooks, plugin = o.plugin, workflow = o.workflow }
  )
  for _, kind in ipairs({ "created", "replaced", "skipped" }) do
    if #result[kind] > 0 then
      sv.out(("%s: %s"):format(kind, table.concat(result[kind], ", ")))
    end
  end
  for _, e in ipairs(result.errors) do
    sv.err("testing: init: " .. e)
  end
  if o.hooks and #result.created > 0 and #result.errors == 0 then
    for _, line in ipairs(scaffold.hook_next_steps()) do
      sv.out(line)
    end
  end
  if o.workflow and #result.errors == 0 then
    for _, line in ipairs(scaffold.workflow_next_steps(o.workflow, result)) do
      sv.out(line)
    end
  end
  return #result.errors > 0 and 3 or 0
end

---Whether two spellings name one directory: the working directory is reported with its links resolved, a typed root is
---not. A share is not looked at.
---@param a string
---@param b string
---@return boolean
local function same_place(a, b)
  if a:sub(1, 2) == "//" or b:sub(1, 2) == "//" then
    return false
  end
  local real = vim.uv.fs_realpath(a)
  return real ~= nil and real == vim.uv.fs_realpath(b)
end

---@param rel string
---@param p string A path the user typed (relative to the root, or absolute inside it).
---@param root string
---@return boolean
local function under_path(rel, p, root)
  p = p:gsub("\\", "/"):gsub("^%./", ""):gsub("/+$", "")
  local r = root:gsub("/+$", "")
  if p:sub(1, #r + 1):lower() == (r .. "/"):lower() then
    p = p:sub(#r + 2)
  end
  return rel == p or rel:sub(1, #p + 1) == p .. "/"
end

---`--shard i/n`: partition the discovered files (`testing.run.shard`) and hand this shard's files to the
---run as its path arguments, so `--list`, `--lf`, the partial-run sentinel and the history all treat a
---shard like any other selection. A path argument of the user narrows the shard further.
---@param plan Testing.Cli.RunPlan
---@param sv Testing.Run.Services
---@return integer|nil exit_code Set when there is nothing to run for this shard. No spec file in any shard (a mistyped
---path) is not that: the run goes on and refuses it as it does without `--shard`.
apply_shard = function(plan, sv)
  local args, root, cfg = plan.args, plan.root, plan.project
  local shard = require("testing.run.shard")
  local discover = sv.discover or require("testing.discover")
  local disc = discover.discover(
    root,
    { roots = cfg.roots, dialect = cfg.dialect, spec_pattern = cfg.spec_pattern }
  )
  local ordered = discover.order(disc)
  local rels = {}
  for _, f in ipairs(ordered) do
    rels[#rels + 1] = f.rel
  end
  local weights, notes = shard.weights(root, rels, {
    balance = cfg.shard.balance,
    durations_file = cfg.shard.durations and (root .. "/" .. cfg.shard.durations) or nil,
    state_dir = sv.state_dir,
  })
  for _, note in ipairs(notes) do
    sv.err("testing: note: " .. note)
  end
  local mine, info = shard.apply(ordered, args.shard --[[@as table]], {
    balance = cfg.shard.balance,
    weights = weights,
  })
  sv.err(
    ("testing: note: shard %d/%d: %d of %d spec file(s) (balance %s)"):format(
      info.index,
      info.count,
      info.selected,
      info.total,
      info.balance
    )
  )
  -- the files of the other shards did not run either: whoever compares two runs has to hear of them
  local in_shard, elsewhere = {}, {}
  for _, f in ipairs(mine) do
    in_shard[f.rel] = true
  end
  for _, f in ipairs(ordered) do
    if not in_shard[f.rel] then
      elsewhere[#elsewhere + 1] = f.rel
    end
  end
  plan.sharded_out = elsewhere
  local function below_paths(files)
    local out = {}
    for _, f in ipairs(files) do
      local keep = #args.paths == 0
      for _, p in ipairs(args.paths) do
        keep = keep or under_path(f.rel, p, root)
      end
      if keep then
        out[#out + 1] = f.rel
      end
    end
    return out
  end
  local paths = below_paths(mine)
  if #paths == 0 then
    if #below_paths(ordered) == 0 then
      return nil
    end
    local why = ("shard %d/%d has no spec file (%d shard(s), %d file(s))"):format(
      info.index,
      info.count,
      info.count,
      info.total
    )
    sv.err(("testing: note: %s; nothing to run"):format(why))
    local told = sv --[[@as Testing.Cli.Services]]
    if told.on_incomplete then
      told.on_incomplete(elsewhere)
    end
    if told.on_empty_shard then
      told.on_empty_shard(why)
    end
    return M.EXIT_OK
  end
  args.paths = paths
  return nil
end

---A service table whose `inproc`, `isolated` and `discover` keep behaving as they were but report to
---`hook`: the run report (after the driver, before the reporters), and the time discovery took.
---@param sv Testing.Run.Services
---@param hook { on_report: fun(report: table), on_discovery: fun(ms: number) }
---@return Testing.Run.Services
local function observing(sv, hook)
  local out = vim.tbl_extend("force", {}, sv)
  ---@param real table
  ---@return table
  local function proxy_run(real)
    return setmetatable({
      run = function(...)
        local report = real.run(...)
        hook.on_report(report)
        return report
      end,
    }, { __index = real })
  end
  out.inproc = proxy_run(sv.inproc or require("testing.run.inproc"))
  out.isolated = proxy_run(sv.isolated or require("testing.run.isolated"))
  local real_discover = sv.discover or require("testing.discover")
  out.discover = setmetatable({
    discover = function(...)
      local t0 = vim.uv.hrtime()
      local disc = real_discover.discover(...)
      hook.on_discovery((vim.uv.hrtime() - t0) / 1e6)
      return disc
    end,
  }, { __index = real_discover })
  return out
end

---Can the durations of this run be remembered for `--shard`? Only a COMPLETE run of every selected file
---gives the true duration of a file: a case filter or a `--maxfail` stop leaves it short.
---@param args Testing.Args
---@param report table
---@return boolean
local function complete_enough(args, report)
  return #args.filter == 0
    and #args.tags == 0
    and #args.exclude_tags == 0
    and not args.lf
    and not report.stopped
end

---Run the project, with `--profile` measuring it and the durations of the files remembered for `--shard`.
---@param plan Testing.Cli.RunPlan
---@param sv Testing.Run.Services
---@return integer exit_code
run_measured = function(plan, sv)
  local args = plan.args
  local profile_mod = args.profile and require("testing.run.profile") or nil
  local prof = profile_mod and profile_mod.new() or nil
  local last
  local discovery_ms
  local run_started
  local built
  ---What the timing history said about this run; read once, before the reporters, so the agent report can
  ---carry the regressions and the code after the run records the same history it compared with.
  ---@type { history: table<string, number[]>, current: table<string, number>, note?: string, regressions: Testing.Timings.Regression[] }|nil
  local timing

  local observed = observing(sv, {
    on_report = function(report)
      last = report
      if complete_enough(args, report) then
        local timings = require("testing.run.timings")
        local history, tnote = timings.read(timings.path(plan.root, { state_dir = sv.state_dir }))
        local current = timings.per_file(report.result)
        timing = {
          history = history,
          current = current,
          note = tnote,
          regressions = timings.regressions(history, current),
        }
        -- an additive field of the run, like `profile`, only when there is something to say (a quiet run keeps
        -- its IR as it was): the agent reporter prints it
        if #timing.regressions > 0 then
          report.result.run.time_regressions = timing.regressions
        end
      end
      if profile_mod then
        local run_ms = (vim.uv.hrtime() / 1e6) - (run_started or (vim.uv.hrtime() / 1e6))
        built = profile_mod.build(report.result, {
          phases = { discovery = discovery_ms, run = run_ms },
          jobs = report.result.run.jobs,
          file_timings = report.file_timings,
          pool = report.pool,
          run_ms = run_ms,
        })
        profile_mod.attach(report.result, built)
      end
    end,
    on_discovery = function(ms)
      discovery_ms = ms
      run_started = vim.uv.hrtime() / 1e6
    end,
  })
  if prof then
    prof:begin("total")
  end
  local code = project.execute(plan, observed)
  if prof and profile_mod then
    prof:finish("total")
    if built then
      built.phases.total = math.floor((prof:ms("total") or 0) * 1000 + 0.5) / 1000
      local rest = built.phases.total - (built.phases.discovery or 0) - (built.phases.run or 0)
      built.phases.report = math.max(0, math.floor(rest * 1000 + 0.5) / 1000)
      for _, line in ipairs(profile_mod.lines(built)) do
        -- case ids and file names come from the project: nothing in them may become a control sequence or a
        -- workflow command of the CI log
        sv.err(project.safe_line(line))
      end
    else
      sv.err("testing: note: --profile: no run happened, nothing to profile")
    end
  end
  -- (what `--linked-tmp` runs is slower by its proofs and may be red: the memory is the normal run's)
  if
    last
    and (code == M.EXIT_OK or code == M.EXIT_FAILED)
    and complete_enough(args, last)
    and not args.linked_tmp
  then
    local shard = require("testing.run.shard")
    -- `record_durations` answers `false, note` for a lock it could not get or a file it could not write, and
    -- raises only for a bug: both are a note
    local ok, kept, why =
      pcall(shard.record_durations, plan.root, last.result, nil, { state_dir = sv.state_dir })
    if not ok or kept == false then
      sv.err("testing: note: durations not updated: " .. tostring(ok and why or kept))
    end
    -- a file that took three times its median is a warning (the machine may be busy), never a failure
    local timings = require("testing.run.timings")
    local topts = { state_dir = sv.state_dir }
    if timing then
      if timing.note then
        sv.err("testing: note: " .. timing.note)
      end
      last.time_regressions = timing.regressions
      for _, r in ipairs(timing.regressions) do
        sv.err(project.safe_line("testing: warning: slower than usual: " .. timings.line(r)))
      end
      local tok, wrote, werr =
        pcall(timings.record, plan.root, timing.history, timing.current, topts)
      if not tok or wrote == false then
        sv.err("testing: note: timings not updated: " .. tostring(tok and werr or wrote))
      end
    end
  end
  -- the caller records the run (testing.metrics)
  plan.last_report = last
  return code
end

---`--linked-tmp`: the run with a pair of folders of its own, removed on every way out. No pair, no run: without the link
---it would look like one that checked it.
---@param plan Testing.Cli.RunPlan
---@param sv Testing.Run.Services
---@return integer exit_code
local function with_linked_tmp(plan, sv)
  local pair, why = require("testing.child.linked_tmp").start()
  if not pair then
    sv.err("testing: --linked-tmp: nothing ran: " .. tostring(why))
    return M.EXIT_INFRA
  end
  plan.linked = pair
  local ok, code = pcall(run_measured, plan, sv)
  pair:close()
  if not ok then
    error(code, 0)
  end
  return code
end

---Everything after argument parsing. May raise; `M.main` turns that into exit code 3.
---@param argv string[]
---@param sv Testing.Run.Services
---@return integer exit_code
local function execute(argv, sv)
  local out, err = sv.out, sv.err
  local usage = args_mod.usage()

  -- the workstation (docs/CLI.md, Workstation): only the reading commands and two narrow runs go on
  local refusal =
    require("testing.machine").refusal(argv, (sv --[[@as Testing.Cli.Services]]).getenv)
  if refusal then
    err(refusal)
    return M.EXIT_USAGE
  end

  if argv[1] == "migrate" then
    return run_migrate(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "init" then
    return run_init(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "conformance" or argv[1] == "surface" then
    return run_own(argv[1], vim.list_slice(argv, 2), sv)
  end
  -- `testing sheets report|new`: the list of live checks from the test sheets, a draft sheet from a task
  -- (docs/SHEETS.md)
  -- `testing stats`: what the heavy runs of this machine cost (testing.metrics, docs/CI.md "Metrics")
  if argv[1] == "stats" then
    return require("testing.stats").main(vim.list_slice(argv, 2), sv --[[@as table]])
  end
  -- `testing machines`: the machines a check can run on and what they do (testing.machines)
  if argv[1] == "machines" then
    return require("testing.machines").main(vim.list_slice(argv, 2), with_wsl_lane(sv))
  end
  -- `testing record`: a run of the user's own script as a line of the metrics (testing.record)
  if argv[1] == "record" then
    return require("testing.record").main(vim.list_slice(argv, 2), sv --[[@as table]])
  end
  -- `testing queue`: the heavy runs of this machine, running and waiting (testing.queue_cmd)
  if argv[1] == "queue" then
    return require("testing.queue_cmd").main(vim.list_slice(argv, 2), with_wsl_lane(sv))
  end
  if argv[1] == "sheets" then
    return require("testing.sheet.report").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing perf`: the feature sheets with the spawn trace and the process tree (docs/PERF.md)
  if argv[1] == "perf" then
    return require("testing.perf").main(vim.list_slice(argv, 2), {
      out = sv.out,
      err = sv.err,
      getenv = (sv --[[@as Testing.Cli.Services]]).getenv,
    })
  end
  -- `testing callers`: a public function or module that went away, and who in the fleet still calls it (docs/CLI.md)
  if argv[1] == "callers" then
    return require("testing.callers").main(vim.list_slice(argv, 2), {
      out = sv.out,
      err = sv.err,
      getenv = (sv --[[@as Testing.Cli.Services]]).getenv,
    })
  end
  -- `testing inventory`: which kinds of tests the fleet has, per repository (docs/CLI.md)
  if argv[1] == "inventory" then
    return require("testing.inventory").main(vim.list_slice(argv, 2), {
      out = sv.out,
      err = sv.err,
      getenv = (sv --[[@as Testing.Cli.Services]]).getenv,
    })
  end
  -- `testing state prune`: remove the state folders of projects that are gone (docs/CLI.md)
  if argv[1] == "state" then
    return require("testing.state_prune").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing status`: is the repository (or the fleet) proven, one line each (docs/CLI.md)
  if argv[1] == "status" then
    return require("testing.status").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing check-start`: would the apps of `sheets.apps` start, asked without a window (docs/SHEETS.md)
  if argv[1] == "check-start" then
    return require("testing.check_start").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing judge`: a Claude model asked about a list of items; costs money, sends only with --send (docs/JUDGE.md)
  if argv[1] == "judge" then
    return require("testing.judge").main(
      vim.list_slice(argv, 2),
      sv --[[@as Testing.Judge.Services]]
    )
  end
  -- `testing ci`: the pipeline of `.testing.lua` (`ci` section), its own arguments and exit codes (docs/CI.md)
  if argv[1] == "ci" then
    return require("testing.ci").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing call fleet|repo`: a document of the contract testing-export/1 on stdout, reads only
  -- (docs/OUTPUT-FORMATS.md)
  if argv[1] == "call" then
    return require("testing.export.call").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing act`: a finding to a task, a rule or the AI as an intent `wkd-intent/1`; the target's engine writes
  -- (docs/CLI.md)
  if argv[1] == "act" then
    return require("testing.act").main(
      vim.list_slice(argv, 2),
      sv --[[@as { out: fun(s: string), err: fun(s: string) }]]
    )
  end
  -- `testing export --out <dir>`: the export folder of testing-export/1 (manifest last), runs nothing
  -- (docs/OUTPUT-FORMATS.md)
  -- `--mirror=<clone>`: the same folder in a mirror repository, committed and pushed
  if argv[1] == "export" then
    local rest = vim.list_slice(argv, 2)
    local mirror = require("testing.export.mirror")
    return (mirror.wanted(rest) and mirror or require("testing.export.folder")).main(rest, sv)
  end
  -- `testing history`: what ran when with which result, and what can be said about it (never part of a verdict)
  if argv[1] == "history" then
    return require("testing.runlog").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing lint`: the lint checks of the pipeline on the changed files, named files or everything (docs/CI.md)
  if argv[1] == "lint" then
    return require("testing.lint").main(vim.list_slice(argv, 2), sv)
  end
  -- `testing trust list|check|add|revoke [<root>]`: the workspace trust store (docs/CLI.md)
  if argv[1] == "trust" then
    return require("testing.trust").main(vim.list_slice(argv, 2), { out = out, err = err })
  end
  -- `testing explain`: its own flags (--all, --json, --parts) are taken out, the rest is a run's arguments
  local explain_own
  if argv[1] == "explain" then
    argv, explain_own = require("testing.explain").split_argv(argv)
  end
  -- `testing verify` and `testing stamp`: their own flags (--stamp, --out, --json, ...) are taken out as well
  local stamp_own
  if argv[1] == "verify" or argv[1] == "stamp" then
    local bad
    argv, stamp_own, bad = require("testing.stamp.cli").split_argv(argv)
    if bad then
      err("testing: " .. bad)
      return M.EXIT_USAGE
    end
  end

  local args, problem = args_mod.parse(argv)
  if not args then
    err("testing: " .. tostring(problem))
    err(usage)
    return M.EXIT_USAGE
  end
  if args.help then
    out(usage)
    return M.EXIT_OK
  end
  -- testing.screen reads it in this host (in-process runs) and in every child (env allowlist)
  if args.update_snapshots then
    vim.env.TESTING_UPDATE_SNAPSHOTS = "1"
  end
  -- every case context (this host and every child, env allowlist) samples its case with jit.profile
  if args.profile_jit then
    vim.env.TESTING_PROFILE_JIT = "1"
  end

  for name in pairs(args.given) do
    if M.UNWIRED[name] then
      err(("testing: option --%s is not implemented yet"):format((name:gsub("_", "-"))))
      return M.EXIT_USAGE
    end
    if M.RESERVED.options[name] then
      err(
        ("testing: option %s is reserved (M5-A: cache and affected selection); the integration step dispatches it, it is not wired yet"):format(
          M.RESERVED.options[name]
        )
      )
      return M.EXIT_USAGE
    end
  end
  if M.RESERVED.commands[args.command] then
    err(
      ("testing: `%s` is reserved (M4); the integration step dispatches it, it is not wired yet"):format(
        args.command
      )
    )
    return M.EXIT_USAGE
  end
  if stamp_own and stamp_own.command == "stamp" then
    local write = require("testing.stamp.write")
    local refused = write.refuse(args)
    if refused then
      err("testing: " .. refused)
      return M.EXIT_USAGE
    end
    local _, secret_problem = write.secret(
      (sv --[[@as table]]).stamp and (sv --[[@as table]]).stamp.getenv or vim.uv.os_getenv
    )
    if secret_problem then
      err("testing: stamp: " .. secret_problem)
      return M.EXIT_USAGE
    end
  end
  if
    (args.command == "budget" or args.command == "explain" or args.command == "verify")
    and not args.root
  then
    args.root = "."
  end
  if args.command == "explain" and args.root ~= "." and vim.fn.isdirectory(abs(args.root)) ~= 1 then
    -- `testing explain TESTS/a_spec.lua`: no root, a spec
    table.insert(args.paths, 1, args.root)
    args.root = "."
  end
  if not args.root then
    err("testing: no <root> given")
    err(usage)
    return M.EXIT_USAGE
  end

  local root = abs(args.root):gsub("/+$", "")
  if vim.fn.isdirectory(root) ~= 1 then
    err(("testing: root is not a directory: %s"):format(root))
    return M.EXIT_USAGE
  end

  -- Paths are resolved against the caller's cwd (the specs run in the cwd the caller chose).
  local rtp_dirs = {}
  for _, dir in ipairs(args.rtp) do
    local dir_abs = abs(dir)
    if vim.fn.isdirectory(dir_abs) ~= 1 then
      err(("testing: --rtp is not a directory: %s"):format(dir))
      return M.EXIT_USAGE
    end
    rtp_dirs[#rtp_dirs + 1] = dir_abs
  end

  if args.debug then
    if args.command ~= "run" then
      err(("testing: --debug runs specs; `%s` runs none"):format(tostring(args.command)))
      return M.EXIT_USAGE
    end
    -- before the options are built from the arguments: this process, one job, no cache, no timeouts
    for _, note in ipairs(require("testing.run.debug").prepare(args)) do
      err(note)
    end
  end

  local loaded = require("testing.config.project").load(root, { file = args.config })
  if loaded.error then
    err("testing: " .. loaded.error)
    return M.EXIT_USAGE
  end
  for _, p in ipairs(loaded.problems) do
    err("testing: config: " .. p)
  end
  -- `jobs = "auto"` / `--jobs auto`: cores minus one. Everything below sees an integer.
  if loaded.config.jobs == "auto" then
    loaded.config.jobs = M.auto_jobs()
  end
  if args.jobs_auto then
    args.jobs = M.auto_jobs()
  end
  -- the project's `snapshots.dir` is the default folder of testing.screen, in this host (in-process runs) and in every
  -- child (env allowlist); the default stays unset, and a value from an earlier run in this editor does not stay
  do
    local snap = loaded.config.snapshots and loaded.config.snapshots.dir
    local default = require("testing.config.DEFAULTS").project.snapshots.dir
    vim.env.TESTING_SNAPSHOTS_DIR = (snap and snap ~= default) and snap or nil
  end
  ---@type Testing.Cli.RunPlan
  local plan = {
    args = args,
    root = root,
    project = loaded.config,
    rtp_dirs = rtp_dirs,
    argv = clean_argv(argv),
  }

  -- where the run history lives: `--state-dir`, else `stdpath('state')` (the specs still get the throwaway one of
  -- `scripts/test.sh`: the directory is an argument of the runner, never an environment variable)
  if args.state_dir then
    sv.state_dir = abs(args.state_dir)
  end

  -- where the result cache lives: `--cache-dir`, else `TESTING_CACHE_HOME` (read by the entry script and handed
  -- down in `env`), else `stdpath('cache')`; and the folder name, `cache.project_key` or the checkout path
  if args.cache_dir then
    sv.cache_dir = abs(args.cache_dir)
  elseif not sv.cache_dir then
    local home = sv.env and sv.env.TESTING_CACHE_HOME
    if home and home ~= "" then
      sv.cache_dir = abs(home)
    end
  end
  require("testing.cache.store").project_key = plan.project.cache and plan.project.cache.project_key
    or nil
  require("testing.cache").extra_outputs = plan.project.cache and plan.project.cache.outputs or nil
  -- the runner itself stores into the directory it was told to use, also while a spec of an in-process
  -- window is running next to it (jobs > 1): the fs guard must not count that as a write of the spec
  if sv.cache_dir then
    -- only the folder of THIS project below it, not the whole directory that was named
    local own = require("testing.cache.store").dir(root, { cache_dir = sv.cache_dir })
    args.allow_fs = vim.list_extend(vim.deepcopy(args.allow_fs or {}), { own })
  end

  if args.cache_clear then
    local cache = require("testing.cache")
    local dir = cache.stats({ root = root, cache_dir = sv.cache_dir }).dir
    local n = cache.clear({ root = root, cache_dir = sv.cache_dir })
    -- a start from nothing also forgets which keys gave different results (`testing.cache.keylog`)
    pcall(require("testing.cache.keylog").clear, root, { state_dir = sv.state_dir })
    out(("cache cleared: %d entr%s removed (%s)"):format(n, n == 1 and "y" or "ies", dir))
    return M.EXIT_OK
  end
  if args.cache_stats then
    local s = require("testing.cache").stats({ root = root, cache_dir = sv.cache_dir })
    out(
      ("cache: %d entr%s, %.1f KB (%s)"):format(
        s.entries,
        s.entries == 1 and "y" or "ies",
        s.bytes / 1024,
        s.dir
      )
    )
    return M.EXIT_OK
  end
  if args.command == "doctor" then
    return doctor(plan, loaded, out)
  end
  if args.command == "budget" then
    return require("testing.budget").main(plan, sv, (sv --[[@as table]]).budget)
  end

  -- Dependencies of the project: every one resolved, ALL failures reported at once.
  local deps = require("testing.deps")
  local resolved, failures = deps.resolve_all(plan.project.deps, root)
  if #failures > 0 then
    err(table.concat(failures, "\n"))
    return M.EXIT_INFRA
  end
  for _, r in ipairs(resolved) do
    deps.add_to_rtp(r.dir, false)
  end
  -- The lib.nvim of the specs: the project's (itself, when it is lib.nvim; or the one it resolves), not the runner's
  -- that came first on the runtimepath (`testing.deps.project_lib`); the note says when it is not the project's own
  do
    local runner_lib = deps.resolve("lib.nvim", deps.self_dir())
    local lib_for_specs, lib_note = deps.project_lib(root, resolved, runner_lib)
    if lib_note then
      err(lib_note)
    end
    -- only another checkout is switched to: the same one stays as it is (a spec that calls `cli.main` keeps the
    -- modules it loaded or replaced)
    if lib_for_specs and not (runner_lib and deps.same_dir(lib_for_specs.dir, runner_lib.dir)) then
      deps.use_lib(lib_for_specs.dir)
    end
  end
  -- One line when a dependency checkout lies behind what the hosted CI takes: it changes nothing but what is said.
  if
    (sv --[[@as table]]).behind
    and args.command ~= "explain"
    and args.command ~= "verify"
  then
    local dirs = {}
    for _, r in ipairs(resolved) do
      dirs[r.name] = r.dir
    end
    local lib = deps.resolve("lib.nvim", root)
    if lib and lib.dir and vim.fs.basename(root) ~= "lib.nvim" then
      dirs["lib.nvim"] = dirs["lib.nvim"] or lib.dir
    end
    local note = require("testing.behind").note(dirs, (sv --[[@as Testing.Cli.Services]]).getenv)
    if note then
      err(note)
    end
  end
  -- Optional dependencies: on the runner's runtimepath when found, nothing when not (docmap.nvim for --changed)
  for _, name in ipairs(plan.project.deps_optional or {}) do
    local found = deps.resolve(name, root)
    if found and found.dir then
      deps.add_to_rtp(found.dir, false)
    end
  end

  -- Specs are cwd-dependent (lib.nvim's git specs look at "this repo"), and the old runner is
  -- documented as "run from the repo root". There is deliberately NO chdir here: on Windows
  -- libuv's chdir exports the `=E:` per-drive variable into the environment, which a spec that
  -- audits the environment (spawn_env_spec) then fails on. Say so instead of changing the verdict.
  local here = testing_paths.norm(vim.fn.getcwd()):gsub("/+$", "")
  if here:lower() ~= root:lower() and not same_place(here, root) then
    err(
      ("testing: note: cwd is %s, not the root; specs that look at the repo expect cwd = root"):format(
        here
      )
    )
  end
  deps.add_to_rtp(root, false)
  for _, dir in ipairs(rtp_dirs) do
    deps.add_to_rtp(dir, false)
  end
  if args.debug then
    local debug_mod = require("testing.run.debug")
    local launched, why = debug_mod.launch(debug_mod.port_of(args.debug))
    if not launched then
      err("testing: " .. tostring(why))
      return M.EXIT_USAGE
    end
  end

  if args.command == "explain" then
    return require("testing.explain").main(plan, sv, explain_own)
  end
  if args.command == "verify" then
    return require("testing.stamp.verify").main(plan, sv, stamp_own)
  end
  if args.events == "-" then
    -- `--events -`: stdout belongs to the event stream alone; what the run prints there goes to stderr
    local events = require("testing.run.events")
    sv.events_out = events.stdout_sink(sv.out)
    sv.out = sv.err
  end
  if stamp_own and stamp_own.command == "stamp" then
    plan.stamp = stamp_own
  end
  if args.watch then
    return require("testing.run.watch").run_cli(plan, sv, (sv --[[@as table]]).watch)
  end
  if args.shard then
    local code = apply_shard(plan, sv)
    if code ~= nil then
      return code
    end
  end
  -- the whole suite is a heavy run: one at a time on this machine (testing.queue); a selection is not. The processes
  -- the suite starts never queue (a spec that starts `scripts/testing.lua` must not wait for another session's run).
  local queue = require("testing.queue")
  local handle, waited_too_long
  -- a debugged run is the user's own, interactive and long: it does not hold the queue of heavy runs
  local narrow = require("testing.machine").narrow((sv --[[@as Testing.Cli.Services]]).getenv)
  if narrow then
    -- the workstation runs one thing at a time: chosen files wait in the lane of `ci commit --quick`
    handle, waited_too_long = queue.acquire(
      queue.lane((sv --[[@as table]]).queue, "quick"),
      ("chosen files of %s"):format(vim.fs.basename(root)),
      sv.err
    )
    if not handle then
      sv.err("testing: queue: " .. tostring(waited_too_long))
      return M.EXIT_INFRA
    end
  elseif
    not require("testing.stamp.write").refuse(vim.tbl_extend("force", args, { linked_tmp = false }))
    and not args.shard
    and not args.debug
  then
    handle, waited_too_long = queue.acquire(
      (sv --[[@as table]]).queue,
      ("the suite of %s"):format(vim.fs.basename(root)),
      sv.err
    )
    if not handle then
      sv.err("testing: queue: " .. tostring(waited_too_long))
      return M.EXIT_INFRA
    end
  end
  local started = vim.uv.hrtime()
  local ok_run, code = pcall(queue.quiet_children, function()
    if args.linked_tmp then
      return with_linked_tmp(plan, sv)
    end
    return run_measured(plan, sv)
  end)
  queue.release(handle)
  if args.debug then
    -- the debugger hears that the run is over, before the process ends and its connection breaks
    require("testing.run.debug").finish()
  end
  if not ok_run then
    error(code, 0)
  end
  M.record_metrics(sv, plan, handle, (vim.uv.hrtime() - started) / 1e9)
  -- the run recorded its state: the export folder the hubs read follows it (only when the entry armed it, TESTING_EXPORT_DIR)
  -- (a selected run writes none: it ends seconds after its verdict, the next whole run writes it)
  require("testing.export.auto").after_run(plan.root, nil, sv, {
    selected = require("testing.stamp.write").refuse(plan.args) ~= nil,
  })
  return code
end

---One line of `testing stats` for a suite run (only when the entry armed the metrics).
---@param sv Testing.Run.Services
---@param plan Testing.Cli.RunPlan
---@param handle Testing.Queue.Handle|nil
---@param seconds number
function M.record_metrics(sv, plan, handle, seconds)
  local m = (sv --[[@as table]]).metrics
  local last = plan.last_report
  if not m or not last or not last.result or plan.unproven then
    return
  end
  local v = require("testing.report.verdict").of(last.result)
  local files = v.files or {}
  local git = last.result.run and last.result.run.git
  require("testing.metrics").record(m, {
    kind = (v.kind == "green-partial" or require("testing.stamp.write").refuse(plan.args))
        and "suite-partial"
      or "suite",
    repo = require("testing.metrics").repo_name(plan.root),
    sha = type(git) == "table" and type(git.sha) == "string" and git.sha or nil,
    duration_s = seconds,
    wait_s = handle and handle.waited_s or nil,
    verdict = v.kind,
    files = {
      selected = (files.cached or 0) + (files.ran or 0),
      cached = files.cached or 0,
      ran = files.ran or 0,
    },
  })
end

---Run the CLI. Never raises: an internal error becomes exit code 3 with a message on stderr.
---@param argv string[] The arguments after the script (`_G.arg`).
---@param services? Testing.Cli.Services
---@return integer exit_code
function M.main(argv, services)
  ---@type Testing.Run.Services
  local sv = vim.tbl_extend("force", {
    out = function(s)
      io.stdout:write(s, "\n")
    end,
    err = function(s)
      io.stderr:write(s, "\n")
    end,
  }, services or {})

  -- `--trust` and `--trust-once` are flags of every command (before a `--`, after which the arguments belong to someone
  -- else): they are taken out here, so that the commands with their own parsers (`ci`, `conformance`, `surface`) never
  -- see them
  local cleaned, save, once = {}, false, false
  local passthrough = false
  for _, a in ipairs(clean_argv(argv or {})) do
    if a == "--" then
      passthrough = true
    end
    if a == "--trust" and not passthrough then
      save = true
    elseif a == "--trust-once" and not passthrough then
      once = true
    else
      cleaned[#cleaned + 1] = a
    end
  end
  -- the workspace trust gate (`testing.trust`) is armed for this call when the entry asked for it
  local trust = require("testing.trust")
  local trust_before
  if sv.trust then
    trust_before = trust.arm(vim.tbl_extend("force", {}, sv.trust, {
      save = save or sv.trust.save or nil,
      once = once or sv.trust.once or nil,
      note = sv.trust.note or sv.err,
    }))
  end

  -- a run adds the project, its dependencies and `--rtp` to the runtimepath; an editor that hosts the
  -- run (a spec of this project calls `main`) is left as it was found
  local rtp_before = vim.o.rtp
  local ok, code = xpcall(execute, function(e)
    if vim.env.TESTING_DEBUG and vim.env.TESTING_DEBUG ~= "" then
      return debug.traceback(tostring(e), 2)
    end
    return tostring(e)
  end, cleaned, sv)
  if sv.trust then
    trust.arm(trust_before)
  end
  if vim.o.rtp ~= rtp_before then
    pcall(function()
      vim.o.rtp = rtp_before
    end)
  end
  if not ok then
    pcall(sv.err, "testing: internal error: " .. tostring(code))
    return M.EXIT_INFRA
  end
  if type(code) ~= "number" then
    pcall(sv.err, "testing: internal error: no exit code was produced")
    return M.EXIT_INFRA
  end
  return code
end

return M
