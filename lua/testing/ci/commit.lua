---@module 'testing.ci.commit'
---@brief `testing ci commit`: the pipeline on the snapshot of a commit, red sorted into new, known and fixed.
---@description
--- ```
--- testing ci commit <rev>... | --range=<a>..<b> | --since=<time>  [--base=<rev>] [--profile=<name>] [--force] [--keep]
---                            [--include-docs] [--json=<file>] [--agent|--no-agent] [--root=<dir>] [-- <suite options>]
--- testing ci commit --repos-root=<dir> --since=<time> [--repos-include=<a,b>] [--repos-exclude=<a,b>]
--- ```
---
--- `--since` takes the non-merge commits of HEAD newer than a time; with `--repos-root` that is done for every repository
--- below the directory that has a `ci` section (a repository that cannot be checked is reported, the others go on).
---
--- Each commit is checked out into a detached `git worktree` of its own (`testing.ci.snapshot`) and its pipeline runs
--- there in a child process (`testing ci --keep-going`, a throwaway state directory): what another session does in the
--- working tree meanwhile does not change the result. A red run is compared with the base (`--base`, default the first
--- parent): only the red steps run on the base's snapshot (a red process step after the process steps before it, which
--- may leave what it needs), and `testing.ci.baseline` sorts every finding into new,
--- known or fixed. A commit that changes only documentation is not run (`docs-only`, `--include-docs` runs it).
---
--- Verdicts and exit codes (several commits: the worst code): `clean` 0 (green at the commit), `known-red` 0 (red, and
--- all of it red at the base too), `flaky` 0 (what was new is green on one of up to `CONFIRM_ATTEMPTS` reruns of its
--- spec files at the commit), `regression` 1 (something new is red on every one of those reruns too),
--- `unclassified` 1 (red, and there is no base,
--- the base did not run, a step before the red ones did not pass there, a red suite stopped early by `-x` or
--- `--maxfail`, or a suite that left spec files unrun or out, green or red: `--time-budget`, `--skip-uncacheable`), `docs-only` / `empty` 0 (not run), `nothing-affected` 0 (green, and the suite's selection
--- reached no spec file: `--quick` on a commit that changes no spec input), `error` 2 (usage, pipeline), `infra` 3 (git, the
--- snapshot, a tool). A result is kept per commit, profile, base, suite options and runner (the trees of testing.nvim
--- and lib.nvim) in the project's state directory (`ci-commit/`) and returned again without a run (`reused`) until
--- `--force`.
---
--- The report: the agent report's first line is the verdict (`ci commit abc1234 REGRESSION 2 new, 1 known (luacheck 2)
--- exit 1`), then only the new findings, then one line per known group; the terminal report lists all three groups.
--- A known item that is a whole step (red at both ends, no test named in its output) is marked "compared as a whole":
--- a new failure inside such a step is not seen, so `KNOWN-RED` is weaker there (`testing.ci.runners` names the tests
--- of common runners; an own `efm` on the step does it for any other).
--- `--json=<file>` writes the document `testing-ci-commit/1` (`schemas/testing-ci-commit/1/`).
---
--- Limits: the dependencies are not frozen (both sides see the same ones, from `$<NAME>_DIR`, the repository's `.deps/`
--- or its siblings, handed to the child as `$<NAME>_DIR`); a load-sensitive spec may be red on one side only (new or
--- fixed); submodules are not checked out. The snapshot of a trusted repository is trusted (`TESTING_TRUST=1` for the
--- child, after `testing.trust.check` passed for the repository itself).

local testing_paths = require("testing.paths")
local baseline = require("testing.ci.baseline")
local snapshot = require("testing.ci.snapshot")

local M = {}

M.EXIT_OK, M.EXIT_FAILED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

M.SCHEMA = "testing-ci-commit/1"

---Most commits of one call (a range beyond it is a usage error: name a shorter one).
M.MAX_COMMITS = 50

---The deadline of one child run (the pipeline of a whole repository): the default; a profile of `.testing.lua` can name
---its own (`ci.commit_timeouts`, `M.timeout_ms`).
M.TIMEOUT_MS = 60 * 60 * 1000
---How long the output of a child run is waited for after the child itself is gone (a process it started can hold it).
M.PIPE_GRACE_MS = 30 * 1000

---The preset names of the suite step and of the surface gate that reads the suite's hits (`testing.ci.presets`).
M.SUITE_STEP, M.SURFACE_STEP = "suite", "surface"

M.USAGE = table.concat({
  "usage: testing ci commit <rev>... | --range=<a>..<b> | --since=<time> [options] [-- <suite options>]",
  "       testing ci commit --repos-root=<dir> --since=<time> [options] [-- <suite options>]",
  "  <rev>...          the commits to check (a SHA, a branch, HEAD~2, ...)",
  "  --range=<a>..<b>  every commit of a..b, oldest first (at most 50)",
  "  --since=<time>    every non-merge commit of HEAD newer than this (git's date: 2.days.ago, 2026-11-01)",
  "  --repos-root=<d>  with --since: every repository below d with a ci section (repeatable); 50 commits in all",
  "  --repos-include=<a,b>, --repos-exclude=<a,b>  narrow those repositories by directory name",
  "  --base=<rev>      compare with this commit instead of the first parent",
  "  --profile=<name>  the profile to run (default: ci.default of the commit)",
  "  --force           run again even when a result for the commit is kept",
  "  --no-supersede    keep this full check in the queue even when a run for a later commit of the same line covers it",
  "  --keep            leave the snapshots (git worktrees) in place and name them",
  "  --include-docs    run a commit that changes only documentation too",
  "  --quick           only the spec files the diff to the base reaches (--affected); never a proof of the tree",
  "                    (a profile without a suite step runs all of its steps)",
  "  --before-land     only the quick steps `testing ci land` asks before it pushes: the profile fast, the presets stylua,",
  "                    luacheck, conformance and workflow-in-sync, steps with before_land = true, then LuaLS; no suite",
  "  --recall          run nothing: what is kept about the commits (verdicts of earlier checks, proofs of their tree)",
  "  --wsl             run the check in WSL2 (about ten times faster than on Windows); not with --repos-root",
  "                    (--quick of one repository goes there by itself where WSL2 is; --no-wsl keeps it on Windows)",
  "  --on=<machine|pool|auto>  run the check on a machine of the list (testing machines) over SSH, as --wsl does in WSL2;",
  "                    pool: the first free machine that fits, auto: that or WSL2 (docs/CI.md, Machines);",
  "                    not with --wsl or --repos-root (docs/CI.md, Machines)",
  "  --agent           the agent report (default in an agent environment); --no-agent: the terminal report",
  "  --json=<file>     also write the testing-ci-commit/1 document there",
  "  --state-dir=<dir> where kept results and snapshots go (default: stdpath('state'); snapshots: temp on Windows)",
  "  --root=<dir>      the repository (default: the current directory)",
  "  -- <options>      passed on to the suite step of both runs",
  "verdicts: clean 0, known-red 0, flaky 0, superseded 0, docs-only 0, empty 0, nothing-affected 0, regression 1, unclassified 1,",
  "          error 2, infra 3",
}, "\n")

---@class Testing.Ci.Commit.Args
---@field revs string[]
---@field range? string
---@field since? string
---@field repos_roots string[]
---@field repos_include string[]
---@field repos_exclude string[]
---@field base? string
---@field profile? string
---@field force boolean
---@field keep boolean
---@field include_docs boolean
---@field quick boolean `--quick`: the suite runs what the diff to the base reaches (`--affected=<base>`).
---@field before_land? boolean `--before-land`: only the quick steps (`testing.ci.before_land`), LuaLS last.
---@field no_luals? boolean With `before_land`: without LuaLS (`testing ci land` runs that itself).
---@field skip_own_luals? boolean With `before_land`: also without a step of the repository's own called `luals`.
---@field on? string `--on=<machine>`: the check runs on a machine of the list (`testing.ci.worker`).
---@field wsl? boolean `--wsl`: the check runs in WSL2 (`testing.ci.wsl`), the report and the exit code come back.
---@field supersede? boolean A full check of one commit that waits in the queue is dropped when a run for a later commit of the same line covers it (`M.overtaken_by`); set by `main`, off with `--no-supersede`.
---@field no_supersede? boolean `--no-supersede`.
---@field recall? boolean `--recall`: only what is kept about the commits (`M.recall`); never a run, never the queue.
---@field queue? Testing.Queue The entry's queue (`testing.queue`): a commit that runs takes its turn.
---@field queue_say? fun(s: string) Where the queue says that it waits.
---@field metrics? Testing.Metrics The entry's metrics (`testing.metrics`): one line per commit that ran.
---@field json? string
---@field state_dir? string
---@field agent? boolean
---@field root string
---@field suite_args string[]
---@field help boolean

local VALUED = {
  on = true,
  range = true,
  since = true,
  base = true,
  profile = true,
  json = true,
  ["state-dir"] = true,
  root = true,
  ["repos-root"] = true,
  ["repos-include"] = true,
  ["repos-exclude"] = true,
}

---@param argv string[] The arguments after `ci commit`.
---@return Testing.Ci.Commit.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Commit.Args
  local args = {
    revs = {},
    repos_roots = {},
    repos_include = {},
    repos_exclude = {},
    force = false,
    keep = false,
    include_docs = false,
    quick = false,
    root = ".",
    suite_args = {},
    help = false,
  }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "--" then
      args.suite_args = vim.list_slice(argv, i + 1)
      break
    end
    local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
    key = key or a:match("^%-%-([%w%-]+)$")
    if a == "-h" or key == "help" then
      args.help = true
    elseif key == "force" and value == nil then
      args.force = true
    elseif key == "keep" and value == nil then
      args.keep = true
    elseif key == "include-docs" and value == nil then
      args.include_docs = true
    elseif key == "quick" and value == nil then
      args.quick = true
    elseif key == "before-land" and value == nil then
      args.before_land = true
    elseif key == "wsl" and value == nil then
      args.wsl = true
    elseif key == "no-wsl" and value == nil then
      args.wsl = false
    elseif key == "no-supersede" and value == nil then
      args.no_supersede = true
    elseif key == "recall" and value == nil then
      args.recall = true
    elseif (key == "agent" or key == "no-agent") and value == nil then
      args.agent = key == "agent"
    elseif key and VALUED[key] then
      if value == nil then
        i = i + 1
        value = argv[i]
        if value ~= nil and value:sub(1, 1) == "-" then
          return nil, ("--%s needs a value (got the option %s)"):format(key, value)
        end
      end
      if value == nil or value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      if key == "repos-root" then
        args.repos_roots[#args.repos_roots + 1] = value
      elseif key == "repos-include" or key == "repos-exclude" then
        vim.list_extend(
          key == "repos-include" and args.repos_include or args.repos_exclude,
          vim.split(value, ",", { plain = true, trimempty = true })
        )
      else
        args[key == "state-dir" and "state_dir" or key] = value
      end
    elseif a:sub(1, 1) == "-" then
      return nil, ("unknown argument %s"):format(a)
    else
      args.revs[#args.revs + 1] = a
    end
    i = i + 1
  end
  if not args.help then
    local named = (#args.revs > 0 and 1 or 0) + (args.range and 1 or 0) + (args.since and 1 or 0)
    if #args.repos_roots > 0 then
      if not args.since or named > 1 then
        return nil, "--repos-root takes --since=<time> and no commits or --range"
      end
      if args.base then
        return nil, "--base names one commit: it does not go with --repos-root"
      end
    elseif #args.repos_include > 0 or #args.repos_exclude > 0 then
      return nil, "--repos-include and --repos-exclude narrow --repos-root"
    elseif #args.revs > 0 and args.range then
      return nil, "name commits or a --range, not both"
    elseif named > 1 then
      return nil, "name commits, a --range or --since, only one of them"
    elseif named == 0 then
      return nil, "name a commit (testing ci commit HEAD), a --range or --since"
    end
    if args.on and (args.wsl or #args.repos_roots > 0) then
      return nil, "--on=<machine> does not go with --wsl or --repos-root"
    end
    if args.since and (args.since:sub(1, 1) == "-" or args.since:find("%c")) then
      return nil, "--since: expected a date git understands (2.days.ago, 2026-11-01)"
    end
    if
      args.before_land
      and (args.quick or args.wsl or args.on or args.profile or #args.suite_args > 0)
    then
      return nil,
        "--before-land chooses the steps itself and runs here: no --quick, --profile, --wsl, --on or options after --"
    end
    if args.quick and M.selects(args.suite_args) then
      return nil,
        "--quick selects by the diff itself: no --affected, --changed, --since, --file or --only after --"
    end
  end
  return args
end

---The `.testing.lua` of a commit, byte for byte; nil when the commit has none.
---@param root string
---@param sha string
---@return string|nil
function M.testing_lua_at(root, sha)
  local ok, res = pcall(function()
    return snapshot
      .system({ "git", "cat-file", "blob", sha .. ":.testing.lua" }, { cwd = root, text = false })
      :wait(120000)
  end)
  if not ok or not res or res.code ~= 0 then
    return nil
  end
  return res.stdout
end

---@param argv string[]
---@param cwd string
---@return integer code
---@return string stdout
---@return string stderr
local function git(argv, cwd)
  return snapshot.git(argv, cwd)
end

---Is a changed file documentation (a commit of nothing else is not run)? A file that matches one of `as_code` (the
---globs of `ci_commit.docs_as_code`, `M.docs_as_code`) is not: a spec of the project checks it.
---@param file string
---@param as_code? string[]
---@return boolean
function M.is_doc(file, as_code)
  local f = file:gsub("\\", "/")
  for _, glob in ipairs(as_code or {}) do
    local okg, pat = pcall(vim.glob.to_lpeg, glob)
    if okg and pat:match(f) then
      return false
    end
  end
  local name = f:match("[^/]+$") or f
  return f:match("%.md$") ~= nil
    or f:match("^docs?/") ~= nil
    or name:match("^LICENSE") ~= nil
    or name:match("^CHANGELOG") ~= nil
end

---The configuration in the `.testing.lua` of a commit: run only past the workspace trust, nil when it is refused or gives
---no table.
---@param root string
---@param text string
---@return Testing.ProjectConfig|nil config
---@return string[]|nil problems
local function config_of(root, text)
  local trust = require("testing.trust")
  if trust.check(root) or trust.check_commit_file(root, text) then
    return nil
  end
  local project = require("testing.config.project")
  if #text > project.MAX_BYTES then
    return nil
  end
  local chunk = load(text, "=.testing.lua", "t")
  if not chunk then
    return nil
  end
  local okc, raw = pcall(chunk)
  if not okc or type(raw) ~= "table" then
    return nil
  end
  return project.validate(raw)
end

---The globs of `ci_commit.docs_as_code` in the `.testing.lua` a commit carries: files that count as code although they
---are documentation. The file is the commit's: it is run only when it names the key and passes the workspace trust
---(`testing.trust`, the root and the file the commit carries, as `plan_repo`; `ci land` asks too), and anything it
---cannot give is no glob (the run of the commit reports a broken file). Refused, it runs nothing and gives none.
---@param root string
---@param sha string
---@return string[]
function M.docs_as_code(root, sha)
  local text = M.testing_lua_at(root, sha)
  if not text or not text:find("docs_as_code", 1, true) then
    return {}
  end
  local config = config_of(root, text)
  local globs = config and type(config.ci_commit) == "table" and config.ci_commit.docs_as_code
  return type(globs) == "table" and globs or {}
end

---The pipeline of a commit, from the `.testing.lua` it carries and, where that writes none down, from the files of its
---tree (`testing.ci.derive`). Nothing is checked out.
---@param root string
---@param sha string
---@return Testing.Ci.Pipeline|nil
function M.pipeline_at(root, sha)
  local text = M.testing_lua_at(root, sha)
  local config, problems
  if text then
    config, problems = config_of(root, text)
  else
    config, problems = require("testing.config.project").validate(nil)
  end
  if not config then
    return nil
  end
  return (
    require("testing.ci.schema").load(root, {
      loaded = { config = config, problems = problems or {} },
      tree = {
        kind = function(rel)
          local code, kind = git({ "cat-file", "-t", ("%s:%s"):format(sha, rel) }, root)
          return code == 0 and ({ blob = "file", tree = "directory" })[vim.trim(kind)] or nil
        end,
        -- what the suite starts is there in any case: whether it has a spec makes no difference to the tools
        spec = "?",
      },
    })
  )
end

---The checkout of this testing.nvim (its root, the folder with `lua/` and `scripts/`): what `--wsl` mirrors when the
---project does not declare testing.nvim itself (the nvim config).
---@return string
function M.own_dir()
  -- lua/testing/ci/commit.lua: four levels up
  local here = testing_paths.root(debug.getinfo(1, "S").source:sub(2))
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here))))
end

---The seconds each step of a `testing-ci/1` document took, as a line of the metrics records them.
---@param head any
---@return table<string, number>
function M.step_seconds(head)
  local out = {}
  for _, s in ipairs(type(head) == "table" and head.steps or {}) do
    if type(s.name) == "string" and type(s.ms) == "number" then
      out[s.name] = math.floor(s.ms / 100 + 0.5) / 10
    end
  end
  return out
end

---The dependency names the commit declares: `deps` of its `.testing.lua`, `DEPS` of its `TESTS/minimal_init.lua`
---(read as text: the commit's own files are not executed here), the runner and lib.nvim.
---@param tree string
---@return string[]
function M.dep_names(tree)
  local names, seen = {}, {}
  local function add(n)
    if not seen[n] then
      seen[n] = true
      names[#names + 1] = n
    end
  end
  add("testing.nvim")
  add("lib.nvim")
  for _, name in ipairs(require("testing.deps").declared(tree)) do
    add(name)
  end
  return names
end

---The environment of a child: trusted (the repository itself passed the gate) and every dependency the commit
---declares as `$<NAME>_DIR`, resolved from the real repository (its `.deps/`, its siblings; one already set stays).
---@param root string
---@param tree string
---@return table<string, string>
function M.child_env(root, tree)
  local deps = require("testing.deps")
  local env = { TESTING_TRUST = "1", [require("testing.behind").ENV] = "off" }
  local own = vim.fs.basename(root)
  for _, name in ipairs(M.dep_names(tree)) do
    local var = deps.env_name(name)
    -- `resolve` asks `$<NAME>_DIR` first: one that is set comes back unchanged
    if name ~= own then
      local found = deps.resolve(name, root)
      if found and found.dir then
        env[var] = found.dir
      end
    end
  end
  return env
end

---The driver of a child: the snapshot's own when it is testing.nvim, else this checkout's.
---@param tree string
---@return string
function M.driver(tree)
  if
    vim.fn.filereadable(tree .. "/scripts/testing.lua") == 1
    and vim.fn.filereadable(tree .. "/lua/testing/cli.lua") == 1
  then
    return tree .. "/scripts/testing.lua"
  end
  return require("testing.bindings.child").driver()
end

---The result of a child process, without waiting for its output longer than `M.PIPE_GRACE_MS` after it is gone.
---`SystemObj:wait` waits until the pipes are closed, which a process the child started can prevent for as long as it
---lives (and a run at its `timeout` is then waited for a second time): a dead run held the slot of heavy runs.
---@param obj table What `vim.system` gave.
---@param deadline integer The `timeout` the child was started with, in ms.
---@return vim.SystemCompleted|nil
function M.finish(obj, deadline)
  local state = obj._state
  if not (state and state.handle and state.stdout) then
    return obj:wait() -- a stand-in of a spec
  end
  local uv = vim.uv or vim.loop
  local gone ---@type integer?
  vim.wait(deadline + M.PIPE_GRACE_MS, function()
    if state.result then
      return true
    end
    if not gone and state.handle:is_closing() then
      gone = uv.now()
    end
    return gone ~= nil and uv.now() - gone >= M.PIPE_GRACE_MS
  end, 100, true)
  if not state.result and not gone and not state.handle:is_closing() then
    -- still there past its deadline: the TERM of `timeout` waits for the event loop of a child stuck in a blocking
    -- call (Linux); KILL cannot be held off
    obj:kill(9)
    vim.wait(M.PIPE_GRACE_MS, function()
      return state.result ~= nil or state.handle:is_closing()
    end, 50, true)
  end
  if not state.result then
    -- closing our ends is what lets the result form, with what was read so far
    for _, pipe in ipairs({ state.stdout, state.stderr }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
    vim.wait(M.PIPE_GRACE_MS, function()
      return state.result ~= nil
    end, 50, true)
  end
  return state.result
end

---Replaced by a spec: run `testing ci` on a snapshot and return its exit code and `testing-ci/1` document.
---@param snap Testing.Ci.Snapshot
---@param root string The real repository.
---@param extra string[] More arguments of `testing ci` (`--profile=`, `--step=`).
---@param suite_args string[]
---@param o? { normal_priority?: boolean } `normal_priority`: the run does not lower itself (`testing.priority`).
---@return integer code
---@return table|nil doc
---@return string tail The last lines of stderr (for a run that did not end in a document).
---@return string|nil stdout
---@return string|nil why Why the run gave no verdict of its own (`M.ended_why`): killed at the deadline, by a signal,
---or no readable document. Nil when it ended with one.
function M.run_ci(snap, root, extra, suite_args, o)
  local deadline = M.timeout_ms(snap.tree, extra)
  local json = snap.state .. "/ci-run.json"
  os.remove(json)
  local argv = {
    vim.v.progpath,
    "-n",
    "-i",
    "NONE",
    "--headless",
    "-u",
    "NONE",
    "-l",
    M.driver(snap.tree),
    "ci",
    "--root=" .. snap.tree,
    "--keep-going",
    "--no-agent",
    "--json=" .. json,
    "--state-dir=" .. snap.state,
  }
  vim.list_extend(argv, extra)
  if #suite_args > 0 then
    argv[#argv + 1] = "--"
    vim.list_extend(argv, suite_args)
  end
  local env = M.child_env(root, snap.tree)
  local machine = require("testing.machine")
  if machine.is_workstation() then
    env[machine.QUICK_ENV] = "1" -- the gate let this check pass, its own run passes too
  end
  if o and o.normal_priority then
    env[require("testing.priority").ENV] = "normal"
  end
  local ok, res = pcall(function()
    return M.finish(
      snapshot.system(argv, {
        cwd = snap.tree,
        text = true,
        env = env,
        timeout = deadline,
      }),
      deadline
    )
  end)
  if not ok then
    return M.EXIT_INFRA, nil, "", nil, "testing ci could not be started: " .. tostring(res)
  end
  if not res then
    -- no result although the output was closed: said as one, the verdict read `INFRA nil` (2026-12-16)
    return M.EXIT_INFRA,
      nil,
      "",
      nil,
      (
        "testing ci was ended after %d min, the deadline of ci commit for one run, and gave no result: a process it "
        .. "started still holds its output open"
      ):format(math.floor(deadline / 60000))
  end
  local text = require("lib.nvim.fs.read")(json)
  local okd, doc = pcall(vim.json.decode, text or "", { luanil = { object = true, array = true } })
  local lines = vim.split(vim.trim(res.stderr or ""), "\n", { trimempty = true })
  local tail = table.concat(vim.list_slice(lines, math.max(1, #lines - 9)), "\n")
  local timed_out = res.code == M.EXIT_TIMEOUT
  local code = (timed_out or (res.signal or 0) ~= 0) and M.EXIT_INFRA or res.code or M.EXIT_INFRA
  doc = okd and type(doc) == "table" and doc or nil
  local why = M.ended_why(res, doc ~= nil, json, deadline)
  return code, doc, tail, res.stdout or "", why
end

---The code `vim.system` gives a process it ended at its `timeout` (`testing ci` never exits with it itself).
M.EXIT_TIMEOUT = 124

---The step a run of `testing ci` was in when it ended: the last `== <step>:` start line of its output that has no
---`-- <step>:` end line after it. Nil when every step that started ended.
---@param stdout string|nil
---@return string|nil
function M.running_step(stdout)
  local running
  for line in ((stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
    local started = line:match("^== ([^:%s]+):")
    if started then
      running = started
    elseif running and line:find("^%-%- " .. vim.pesc(running) .. ":") then
      running = nil
    end
  end
  return running
end

---Why a run of `testing ci` in a snapshot gave no verdict of its own, for the problems of an `infra` verdict: it was
---ended at the deadline of `ci commit` (`M.TIMEOUT_MS`), killed by a signal, or it ended without a readable document.
---Nil when it ended by itself with a document.
---@param res {code?: integer, signal?: integer, stdout?: string}
---@param has_doc boolean
---@param json string Where the document was to be.
---@param deadline? integer The deadline the run had in ms (default `M.TIMEOUT_MS`).
---@return string|nil
function M.ended_why(res, has_doc, json, deadline)
  local step = M.running_step(res.stdout)
  local during = step and (", during the step " .. step) or ""
  if res.code == M.EXIT_TIMEOUT then
    return ("testing ci was ended after %d min, the deadline of ci commit for one run%s: no verdict of its own"):format(
      math.floor((deadline or M.TIMEOUT_MS) / 60000),
      during
    )
  end
  if (res.signal or 0) ~= 0 then
    return ("testing ci was killed (signal %d)%s: no verdict of its own"):format(res.signal, during)
  end
  if not has_doc then
    return ("testing ci ended with exit %s and wrote no readable document (%s)%s"):format(
      tostring(res.code),
      json,
      during
    )
  end
  return nil
end

---Where kept results go.
---@param root string
---@param state_dir? string
---@return string
local function memory_dir(root, state_dir)
  return require("testing.state").dir(root, { state_dir = state_dir }) .. "/ci-commit"
end

local runner_key_cache

---The state of the runner itself: the tree of testing.nvim and of lib.nvim, with a hash of their uncommitted changes.
---A kept result is about the checks of one runner; another runner checks again. Replaced by a spec.
---@return string
function M.runner_key()
  if runner_key_cache then
    return runner_key_cache
  end
  local deps = require("testing.deps")
  local dirs = { deps.self_dir() }
  local lib = deps.resolve("lib.nvim", dirs[1])
  if lib and lib.dir then
    dirs[2] = lib.dir
  end
  local parts = {}
  for _, d in ipairs(dirs) do
    local code, tree = git({ "rev-parse", "HEAD^{tree}" }, d)
    local dcode, diff = git({ "diff", "HEAD" }, d)
    parts[#parts + 1] = (code == 0 and vim.trim(tree) or "nogit")
      .. (
        (dcode == 0 and diff ~= "")
          and ("~" .. require("testing.cache.hash").sha256(diff):sub(1, 12))
        or ""
      )
  end
  runner_key_cache = table.concat(parts, "+")
  return runner_key_cache
end

---The file of a kept result: per commit, profile, base, suite options and runner (`M.runner_key`).
---@param root string
---@param sha string
---@param args Testing.Ci.Commit.Args
---@param base string|nil
---@return string
local function memory_path(root, sha, args, base)
  local key = require("testing.cache.hash").sha256(table.concat({
    base or "-",
    args.profile or "-",
    args.include_docs and "docs" or "-",
    table.concat(args.suite_args, "\0"),
    args.quick and "quick" or "-",
    M.runner_key(),
  }, "\n"))
  return ("%s/%s-%s.json"):format(memory_dir(root, args.state_dir), sha, key:sub(1, 12))
end

---The document `--json` asks for; one that cannot be written is said, never silent.
---@param file string
---@param doc table
---@param say fun(s: string)
local function write_json(file, doc, say)
  local okp, ok, why = pcall(
    require("lib.nvim.fs.write.atomic"),
    vim.fn.fnamemodify(file, ":p"),
    require("lib.nvim.json.canonical").encode(doc) .. "\n",
    { mkdirp = true }
  )
  if not okp or not ok then
    say(("testing ci commit: cannot write %s: %s"):format(file, tostring(okp and why or ok)))
  end
end

---Keep the result of a commit in `path`. A result that cannot be kept (a path of 260 characters where Windows does not
---allow long ones, a full disk) changes no verdict, but it is said: the next call checks the commit again.
---@param path string
---@param r table
---@param say fun(s: string)
local function keep_result(path, r, say)
  local kept = vim.deepcopy(r)
  kept.snapshots = {}
  -- `--recall` asks which runner looked (a result brought from WSL2 has the one of that side)
  kept.runner = kept.runner or M.runner_key()
  local okp, ok, why = pcall(
    require("lib.nvim.fs.write.atomic"),
    path,
    require("lib.nvim.json.canonical").encode(kept) .. "\n",
    { mkdirp = true }
  )
  if not okp or not ok then
    say(
      ("ci commit %s: the result is not kept, the next call checks it again (%s)"):format(
        tostring(r.sha):sub(1, 7),
        tostring(okp and why or ok)
      )
    )
  end
end

---Verdicts that are kept (an error or an infrastructure failure is asked again next time).
local KEPT = {
  clean = true,
  flaky = true,
  ["known-red"] = true,
  regression = true,
  unclassified = true,
  ["docs-only"] = true,
  empty = true,
  ["nothing-affected"] = true,
}

---@param verdict string
---@return integer
local function exit_of(verdict)
  if verdict == "regression" or verdict == "unclassified" then
    return M.EXIT_FAILED
  elseif verdict == "error" then
    return M.EXIT_USAGE
  elseif verdict == "infra" then
    return M.EXIT_INFRA
  end
  return M.EXIT_OK
end

---Did the suite of this `testing-ci/1` document run nothing because its selection reached no spec file (a step
---`skipped` with the reason `testing.ci.NOTHING_AFFECTED`)?
---@param doc table|nil
---@return boolean
function M.nothing_affected(doc)
  local prefix = require("testing.ci").NOTHING_AFFECTED
  for _, s in ipairs(doc and doc.steps or {}) do
    if
      s.state == "skipped"
      and type(s.reason) == "string"
      and s.reason:sub(1, #prefix) == prefix
    then
      return true
    end
  end
  return false
end

---@param it Testing.Ci.Baseline.Item
---@return table
local function item_doc(it)
  return {
    step = it.step,
    file = it.file or vim.NIL,
    line = it.line or vim.NIL,
    col = it.col or vim.NIL,
    text = it.text,
    whole = it.whole or false,
    -- only on a known item red at the base with another failure (additive: readers of /1 without it are unchanged)
    other = it.other,
    -- only on a whole step (additive as well): its last output lines
    tail = it.tail,
  }
end

---@param list Testing.Ci.Baseline.Item[]
---@return table[]
local function items_doc(list)
  local out = {}
  for _, it in ipairs(list) do
    out[#out + 1] = item_doc(it)
  end
  return out
end

---The steps of a run as `{ name = state }` pairs, in run order.
---@param doc table|nil
---@return table[]
local function step_states(doc)
  -- a step ended at its time limit is red in the document, but it found nothing: what keeps results must know it
  local late = {}
  for _, name in ipairs(require("testing.ci.before_land").late(doc)) do
    late[name] = true
  end
  local out = {}
  for _, s in ipairs(doc and doc.steps or {}) do
    out[#out + 1] = { name = s.name, state = s.state, late = late[s.name] or nil }
  end
  return out
end

---How many times a step's spec files are run again before a finding that stays red counts as a regression.
---
---A single rerun (the previous behaviour) catches a spec that happened to be red once under load and green
---right after; a machine busy for longer than that (several self-hosted runners, several Claude sessions)
---can keep a load-sensitive spec red across one rerun too, which is exactly how a sheet test (`gitsuite.nvim`
---`TESTS/sheets_spec.lua`, a whole test sheet as one busted case, no budget smaller than `timeouts.case_ms`)
---turned load into a false `regression`. More attempts cost time only on the rare path a commit actually has
---a new finding, and a spec that is genuinely broken stays red on every one of them regardless.
---
---A module field so a spec can read it (as this file's own `ci_commit_spec.lua` does, to assert on the exact
---rerun count rather than a magic number), not so one can be assigned at runtime: nothing in this file does,
---and a test that did would change `M.confirm`'s behaviour for every other spec sharing this process.
---@type integer
M.CONFIRM_ATTEMPTS = 3

---Most spec files named with `--file` on the command line of one run (the base's, a rerun's): Windows takes about 32000
---characters. More red files than that are no selection: the base runs the whole suite, and nothing is run again (so
---many new red files are not the load of the machine).
M.MAX_FILE_ARGS = 200

---Most findings the base could not be asked about that a result names one by one.
M.MAX_UNCHECKED_LISTED = 20

---The suite options of a rerun: without those that leave a named spec file out (`-x` and `--maxfail` stop early,
---`--time-budget` leaves what it has no time for, `--shard` splits the selection, `--skip-uncacheable` drops a file
---without a cache key). A file that did not run is not red, and would read as flaky.
---@param suite_args string[]
---@return string[]
local function every_file(suite_args)
  local out, value_of_dropped = {}, false
  for _, a in ipairs(suite_args) do
    if value_of_dropped then
      value_of_dropped = false
    elseif a == "--maxfail" or a == "--shard" or a == "--time-budget" then
      value_of_dropped = true
    elseif
      a ~= "-x"
      and a ~= "--skip-uncacheable"
      and not a:match("^%-%-maxfail=")
      and not a:match("^%-%-shard=")
      and not a:match("^%-%-time%-budget=")
    then
      out[#out + 1] = a
    end
  end
  return out
end

---Run the spec files of new findings again at the commit, up to `M.CONFIRM_ATTEMPTS` times: a finding whose
---spec file is not red on any of those reruns is flaky (red under load, green once load eases), not a
---regression. A file that is red on every rerun keeps all its new findings, and so does a step that is red
---again without findings or takes no file selection (not the suite).
---@param snap Testing.Ci.Snapshot The commit's snapshot.
---@param root string
---@param profile any The profile the commit ran.
---@param new_items Testing.Ci.Baseline.Item[]
---@param suite_args string[]
---@return Testing.Ci.Baseline.Item[] still_new
---@return Testing.Ci.Baseline.Item[] flaky
function M.confirm(snap, root, profile, new_items, suite_args)
  local by_step, order = {}, {}
  for _, it in ipairs(new_items) do
    if it.file and not it.whole then
      if not by_step[it.step] then
        by_step[it.step], order[#order + 1] = {}, it.step
      end
      table.insert(by_step[it.step], it)
    end
  end
  local flaky_set = {}
  for _, step in ipairs(order) do
    local extra = type(profile) == "string" and { "--profile=" .. profile } or {}
    extra[#extra + 1] = "--step=" .. step
    -- Still-red items only: an item already proven flaky by an earlier attempt needs no further run (its
    -- file is dropped from the `--file` selection of the next attempt too, not just from `pending`), and a
    -- step whose run reports a usage problem (code outside OK/FAILED, or no doc) stops retrying altogether --
    -- that is not "red", it is the rerun itself not having worked.
    local pending = {}
    for _, it in ipairs(by_step[step]) do
      pending[it] = true
    end
    for _ = 1, M.CONFIRM_ATTEMPTS do
      if not next(pending) then
        break
      end
      local sel, seen = every_file(suite_args), {}
      for it in pairs(pending) do
        local spec = it.spec or it.file
        if not seen[spec] then
          seen[spec] = true
          vim.list_extend(sel, { "--file", spec })
        end
      end
      if vim.tbl_count(seen) > M.MAX_FILE_ARGS then
        break
      end
      local code, doc = M.run_ci(snap, root, extra, sel)
      -- 2: the step takes no file selection (not the suite) or another usage problem: nothing is confirmed
      if (code ~= M.EXIT_OK and code ~= M.EXIT_FAILED) or not doc then
        break
      end
      -- by file, not by text: a message with a measured number differs between two runs of the same red spec
      local red_files, red_whole = {}, false
      for _, s in ipairs(doc.steps or {}) do
        if s.name == step and baseline.is_red(s) then
          red_whole = red_whole or #(s.findings or {}) == 0
          for _, f in ipairs(s.findings or {}) do
            red_files[tostring(f.spec or f.file or ""):gsub("\\", "/")] = true
          end
        end
      end
      for it in pairs(pending) do
        if not red_whole and not red_files[(it.spec or it.file):gsub("\\", "/")] then
          flaky_set[it] = true
          pending[it] = nil
        end
      end
    end
  end
  local still, flaky = {}, {}
  for _, it in ipairs(new_items) do
    if flaky_set[it] then
      flaky[#flaky + 1] = it
    else
      still[#still + 1] = it
    end
  end
  return still, flaky
end

---Did the suite options end a red suite at its first failures (`-x`, `--maxfail`)? The files behind the stop did not
---run, at the commit or anywhere else, so nothing says that they hold nothing new. A green suite ran every file.
---@param root string
---@param suite_args string[]
---@param red_steps string[] The steps red at the commit.
---@param pipeline table|nil
---@return boolean
function M.stopped_early(root, suite_args, red_steps, pipeline)
  local parsed = require("testing.args").parse(vim.list_extend({ "run", root }, suite_args))
  if not parsed or not parsed.maxfail then
    return false
  end
  for _, name in ipairs(red_steps) do
    local def = pipeline and pipeline.steps and pipeline.steps[name]
    if name == M.SUITE_STEP or (def and def.inprocess == "run") then
      return true
    end
  end
  return false
end

---How many spec files the suite steps of a `testing-ci/1` document selected and did not run.
---@param doc table|nil
---@param field "unrun"|"left_out" Stopped before them, or left out on purpose.
---@return integer
local function count_files(doc, field)
  local n = 0
  for _, s in ipairs(doc and doc.steps or {}) do
    n = n + (tonumber(s[field]) or 0)
  end
  return n
end

---Take out the new findings the run at the base cannot have said anything about: their spec file did not run to the
---end there (`--time-budget`, `-x`, `--maxfail`, `--skip-uncacheable`, `--shard` hold for the base too, and the base splits its
---own files into shards: a file may sit in another one there). A base that names no
---such files (an older testing.nvim) but left some unrun or out leaves every finding of that step unchecked.
---@param new_items Testing.Ci.Baseline.Item[]
---@param base_doc table|nil The `testing-ci/1` document at the base.
---@return Testing.Ci.Baseline.Item[] compared
---@return Testing.Ci.Baseline.Item[] unchecked
function M.split_unchecked(new_items, base_doc)
  local steps = {}
  for _, s in ipairs(base_doc and base_doc.steps or {}) do
    local set
    if type(s.incomplete) == "table" then
      set = {}
      for _, f in ipairs(s.incomplete) do
        set[tostring(f):gsub("\\", "/")] = true
      end
    end
    local missed = (tonumber(s.unrun) or 0) + (tonumber(s.left_out) or 0)
    steps[s.name] = { files = set, unnamed = not set and missed > 0 }
  end
  local compared, unchecked = {}, {}
  for _, it in ipairs(new_items) do
    local s = steps[it.step]
    local file = not it.whole and (it.spec or it.file)
    if s and file and (s.unnamed or (s.files and s.files[(file:gsub("\\", "/"))])) then
      unchecked[#unchecked + 1] = it
    else
      compared[#compared + 1] = it
    end
  end
  return compared, unchecked
end

---Say which findings were not compared because their spec file was not run to the end: the file and why.
---@param problems string[]
---@param unseen Testing.Ci.Baseline.Item[] `baseline.classify(...).unseen`
---@return nil
function M.name_unseen(problems, unseen)
  if #unseen == 0 then
    return
  end
  problems[#problems + 1] = ("%d finding(s) not compared: the spec file did not run to the end (time limit or crash)"):format(
    #unseen
  )
  M.name_findings(problems, unseen)
end

---One "not compared" line per finding, at most `MAX_UNCHECKED_LISTED`, and how many are not listed.
---@param problems string[]
---@param items Testing.Ci.Baseline.Item[]
---@return nil
function M.name_findings(problems, items)
  for i = 1, math.min(#items, M.MAX_UNCHECKED_LISTED) do
    local it = items[i]
    problems[#problems + 1] = ("not compared: %s %s"):format(it.spec or it.file or it.step, it.text)
  end
  if #items > M.MAX_UNCHECKED_LISTED then
    problems[#problems + 1] = ("... and %d more not listed"):format(#items - M.MAX_UNCHECKED_LISTED)
  end
end

---The document of the commit without the red steps that cannot be compared: ended at their time limit at the commit
---(what they printed is not all of it: neither "known" nor the whole of "new") or at the base.
---@param head_doc table `testing-ci/1` at the commit.
---@param base_doc table|nil The one at the base.
---@return table head_doc
---@return string[] uncompared The names of the steps taken out.
function M.split_late(head_doc, base_doc)
  local blind = {}
  for _, name in ipairs(require("testing.ci.before_land").late(base_doc)) do
    blind[name] = true
  end
  for _, name in ipairs(require("testing.ci.before_land").late(head_doc)) do
    blind[name] = true
  end
  local uncompared = {}
  local doc = vim.tbl_extend("force", head_doc, {
    steps = vim.tbl_filter(function(step)
      if blind[step.name] and baseline.is_red(step) then
        uncompared[#uncompared + 1] = step.name
        return false
      end
      return true
    end, head_doc.steps or {}),
  })
  return doc, uncompared
end

---Do the suite options select spec files already (`--affected`, `--changed`, `--since`, `--file`, `--only`)?
---@param suite_args string[]
---@return boolean
function M.selects(suite_args)
  for _, a in ipairs(suite_args) do
    local name = a:match("^%-%-([%w%-]+)")
    if
      name == "affected"
      or name == "changed"
      or name == "since"
      or name == "file"
      or name == "only"
    then
      return true
    end
  end
  return false
end

---The steps of the run at the base: those red at the commit, plus the suite when one of them is the surface gate (it
---reads its hits from the suite of the same run: alone it is an error, exit 2, and the base would not run at all).
---@param red_steps string[] The steps red at the commit, in run order.
---@param head_doc table The `testing-ci/1` document of the commit's run.
---@return string[] steps
---@return boolean reads_suite True when a red step is the surface gate.
function M.base_steps(red_steps, head_doc)
  local steps = vim.deepcopy(red_steps)
  if not vim.tbl_contains(steps, M.SURFACE_STEP) or vim.tbl_contains(steps, M.SUITE_STEP) then
    return steps, vim.tbl_contains(steps, M.SURFACE_STEP)
  end
  for _, s in ipairs(type(head_doc.steps) == "table" and head_doc.steps or {}) do
    if s.name == M.SUITE_STEP then
      table.insert(steps, 1, M.SUITE_STEP)
      break
    end
  end
  return steps, true
end

---May this step leave something in the tree that a later one needs? A process step of the repository (an install, a
---build) may; the steps in process (the suite, the conformance) and the presets that are processes, all of them linters,
---do not.
---@param def table|nil The step of the pipeline.
---@return boolean
local function prepares_tree(def)
  return type(def) == "table" and not def.inprocess and def.preset == nil
end

---The steps that ran before a red step at the commit, may have prepared the tree for it (`prepares_tree`) and were not
---red there themselves: the base runs them first. A red step in process needs them as a process step does: the sheets
---start the apps an install or a build prepared (testing-desktop@af5c896: `sheets` ran alone at the base, was red for
---want of `ui/node_modules`, and the findings of the commit became "known"), and so do the sheets a suite runs
---(mdview.nvim@a9927d3: without the step `relay` they were n/a at the base, and a known failure counted as new).
---@param red_steps string[] The steps red at the commit.
---@param head_doc table The `testing-ci/1` document of the commit's run.
---@param pipeline table|nil The pipeline of the commit (`testing.ci.schema`), nil when it cannot be read.
---@return string[] prereqs in run order
function M.prereq_steps(red_steps, head_doc, pipeline)
  local defs = type(pipeline) == "table" and type(pipeline.steps) == "table" and pipeline.steps
    or {}
  local ran = type(head_doc.steps) == "table" and head_doc.steps or {}
  local last = 0
  for i, s in ipairs(ran) do
    if vim.tbl_contains(red_steps, s.name) and defs[s.name] then
      last = i
    end
  end
  local out = {}
  for i = 1, last - 1 do
    local s = ran[i]
    if
      s.state ~= "skipped"
      and not vim.tbl_contains(red_steps, s.name)
      and prepares_tree(defs[s.name])
    then
      out[#out + 1] = s.name
    end
  end
  return out
end

---The preparations of the base itself, for a base whose pipeline does not have every step of `prereqs` (the commit
---renamed or added one): the steps of its own profile before the last red step that may prepare the tree. Without them
---the red step would run there unprepared.
---@param red_steps string[]
---@param prereqs string[] What `M.prereq_steps` gives for the commit.
---@param pipeline table|nil The pipeline of the base.
---@param profile string|nil
---@return string[] own in the order of the base's profile, without those in `prereqs`; empty when the base has them all
function M.base_own_prereqs(red_steps, prereqs, pipeline, profile)
  if
    type(pipeline) ~= "table"
    or type(pipeline.steps) ~= "table"
    or type(pipeline.profiles) ~= "table"
  then
    return {}
  end
  local defs, names = pipeline.steps, pipeline.profiles[profile or pipeline.default]
  if type(names) ~= "table" then
    return {}
  end
  local missing = false
  for _, p in ipairs(prereqs) do
    missing = missing or defs[p] == nil
  end
  if not missing then
    return {}
  end
  local last = 0
  for i, name in ipairs(names) do
    if vim.tbl_contains(red_steps, name) then
      last = i
    end
  end
  local out = {}
  for i = 1, last - 1 do
    local name = names[i]
    if
      prepares_tree(defs[name])
      and not vim.tbl_contains(red_steps, name)
      and not vim.tbl_contains(prereqs, name)
    then
      out[#out + 1] = name
    end
  end
  return out
end

---`steps` in the order they ran at the commit: a red step may itself prepare a later one (an install that is red at the
---commit too), so the preparations do not simply go first. Steps the commit did not run come before all others.
---@param steps string[]
---@param head_doc table The `testing-ci/1` document of the commit's run.
---@return string[]
function M.in_run_order(steps, head_doc)
  local at = {}
  for i, s in ipairs(type(head_doc.steps) == "table" and head_doc.steps or {}) do
    at[s.name] = i
  end
  local rows = {}
  for i, name in ipairs(steps) do
    rows[i] = { name = name, at = at[name] or 0, i = i }
  end
  table.sort(rows, function(a, b)
    if a.at ~= b.at then
      return a.at < b.at
    end
    return a.i < b.i
  end)
  return vim.tbl_map(function(row)
    return row.name
  end, rows)
end

---The pipeline in `tree`, read as trusted (see `M.profile_has_suite`); nil when it cannot be read.
---@param tree string
---@return table|nil
local function load_pipeline(tree)
  local trust = require("testing.trust")
  local prev = trust.arm(nil)
  local okl, pipeline = pcall(require("testing.ci.schema").load, tree)
  trust.arm(prev)
  return okl and type(pipeline) == "table" and pipeline or nil
end

---The deadline of one run of the profile `extra` names (`--profile=<name>`, else the pipeline's default): the
---`ci.commit_timeouts` of the pipeline in `tree`, or `M.TIMEOUT_MS`. A setting is only read, never raised here.
---@param tree string
---@param extra string[]
---@return integer ms
function M.timeout_ms(tree, extra)
  local name
  for _, a in ipairs(extra or {}) do
    name = a:match("^%-%-profile=(.+)$") or name
  end
  local pipeline = load_pipeline(tree)
  if not pipeline or not pipeline.commit_timeouts_ms then
    return M.TIMEOUT_MS
  end
  return pipeline.commit_timeouts_ms[name or pipeline.default] or M.TIMEOUT_MS
end

---The time limit of one step of the pipeline in `tree`, nil when it cannot be read.
---@param tree string
---@param step string
---@return integer|nil ms
function M.step_timeout_ms(tree, step)
  local pipeline = load_pipeline(tree)
  local def = pipeline and pipeline.steps and pipeline.steps[step]
  return def and tonumber(def.timeout_ms) or nil
end

---Does the profile (nil: the pipeline's default) of the pipeline in `tree` run a suite step? `--quick` selects through
---the suite (`--affected`); a pipeline of process steps only has nothing to select. The snapshot of a trusted
---repository is trusted (its `.testing.lua` passed `trust.check_commit_file`; the child gets `TESTING_TRUST=1`), so the
---gate is not asked about the snapshot's path here either.
---@param tree string
---@param profile? string
---@return boolean|nil has nil when the pipeline or the profile cannot be read: the child run says why
function M.profile_has_suite(tree, profile)
  local pipeline = load_pipeline(tree)
  if not pipeline then
    return nil
  end
  local names = pipeline.profiles and pipeline.profiles[profile or pipeline.default]
  if type(names) ~= "table" then
    return nil
  end
  for _, n in ipairs(names) do
    local step = pipeline.steps[n]
    if step and step.inprocess == "run" then
      return true
    end
  end
  return false
end

---The suite options without the `--affected` of `--quick`: at the base the diff to itself is empty, so the base takes
---the red files of the commit (`base_suite_args`), or the whole suite when those cannot be named.
---@param suite_args string[]
---@return string[]
function M.without_affected(suite_args)
  return vim.tbl_filter(function(a)
    return a ~= "--affected" and not a:match("^%-%-affected=")
  end, suite_args)
end

---The suite options of the run at the base: those of the commit's run plus a `--file` for every spec file that is red
---at the commit, so the base runs those files and not the whole suite (a finding of the commit is in one of them, and
---the base is asked about exactly the findings of the commit). The whole suite runs when that cannot be said for sure:
---the options already select (`--file`, `--changed`, `--only`), a red suite step has no finding with a file (the step
---itself is red), a red file does not exist at the base (a renamed spec file: its old name is the base's), more files
---are red than one command line takes (`M.MAX_FILE_ARGS`), or no suite finding is red at all.
---@param items Testing.Ci.Baseline.Item[] The findings of the red steps at the commit (`baseline.classify(doc).new`).
---@param suite_args string[]
---@param base_tree string The base's snapshot.
---@return string[] suite_args
---@return boolean narrowed
function M.base_suite_args(items, suite_args, base_tree)
  for _, a in ipairs(suite_args) do
    if
      a == "--file"
      or a:match("^%-%-file=")
      or a == "--changed"
      or a == "--only"
      or a:match("^%-%-only=")
    then
      return suite_args, false
    end
  end
  local files, seen = {}, {}
  for _, it in ipairs(items) do
    if it.step == "suite" then
      if it.whole or not it.file or it.file == "" then
        return suite_args, false
      end
      local rel = (it.spec or it.file):gsub("\\", "/")
      if not seen[rel] then
        seen[rel] = true
        if not vim.uv.fs_stat(base_tree .. "/" .. rel) then
          return suite_args, false
        end
        files[#files + 1] = rel
      end
    end
  end
  if #files == 0 or #files > M.MAX_FILE_ARGS then
    return suite_args, false
  end
  table.sort(files)
  local out = vim.deepcopy(suite_args)
  for _, f in ipairs(files) do
    vim.list_extend(out, { "--file", f })
  end
  return out, true
end

---The `--step-args` of the run at the base (`testing.ci.base_select`), with one line per step that says what runs.
---@param items Testing.Ci.Baseline.Item[] The findings of the red steps at the commit.
---@param head_doc table
---@param pipeline table|nil
---@param head_tree string
---@param base_tree string
---@param note fun(text: string)
---@return table<string, string[]> step_args
function M.base_select_args(items, head_doc, pipeline, head_tree, base_tree, note)
  local args, selected, whole =
    require("testing.ci.base_select").plan(items, head_doc, pipeline, head_tree, base_tree)
  local names = vim.tbl_keys(selected)
  table.sort(names)
  for _, name in ipairs(names) do
    note(
      ("%s at the base runs only the red tests (%s)"):format(
        name,
        table.concat(selected[name], " ")
      )
    )
  end
  for _, w in ipairs(whole) do
    note(("%s runs whole at the base: %s"):format(w.step, w.why))
  end
  return args
end

---Why the narrowed run at the base cannot be used, or nil: it did not end with a document, or a narrowed step is red
---without a finding (it ran no test, or died).
---@param step_args table<string, string[]>
---@param code integer
---@param doc table|nil
---@return string|nil why
function M.narrowing_failed(step_args, code, doc)
  if code == M.EXIT_USAGE then
    return "the testing.nvim of the base does not take them"
  end
  for _, s in ipairs(doc and type(doc.steps) == "table" and doc.steps or {}) do
    if step_args[s.name] and baseline.is_red(s) and #(s.findings or {}) == 0 then
      return ("%s is red without a finding"):format(s.name)
    end
  end
  return nil
end

---The `unknown step <name>` problems of a run (a step the base does not have yet).
---@param doc table|nil
---@return string[]
local function unknown_steps(doc)
  local out = {}
  for _, p in ipairs(doc and doc.problems or {}) do
    local name = type(p) == "string" and p:match("^unknown step (%S+)")
    if name then
      out[#out + 1] = name
    end
  end
  return out
end

---Is `a` an ancestor of `b`, or `b` itself?
---@param root string
---@param a string
---@param b string
---@return boolean
local function is_ancestor(root, a, b)
  return a == b or git({ "merge-base", "--is-ancestor", a, b }, root) == 0
end

---Does another run, waiting or running, make the check of `sha` unnecessary? It does when it checks a strict
---descendant of `sha` against a base that is `base` or older (so its diff contains this one's) with the same profile.
---@param root string
---@param mine { sha: string, base?: string, profile?: string, repo?: string }
---@param others table[] `queue.others`
---@return string|nil reason The descendant's sha and why.
function M.overtaken_by(root, mine, others)
  for _, o in ipairs(others) do
    if
      type(o.sha) == "string"
      and o.sha ~= mine.sha
      and o.profile == (mine.profile or "")
      and o.repo == mine.repo
      and type(o.base) == "string"
      and o.base ~= ""
      and mine.base
      and is_ancestor(root, o.base, mine.base)
      and is_ancestor(root, mine.sha, o.sha)
    then
      return ("%s checks a later commit of the same line against %s; its verdict covers this one"):format(
        o.sha:sub(1, 12),
        o.base:sub(1, 7)
      )
    end
  end
  return nil
end

---Has the run that overtook `sha` left a verdict of its own? It has when a kept result of `prefix` (the start of its
---sha) exists for this profile. Without one the cover is a promise only: the run may still end without a verdict
---(killed, a reboot, `infra`, a queue timeout), and then nobody checks `sha`.
---@param root string
---@param prefix string|nil
---@param profile any The profile of the overtaken run (`vim.NIL` or a name).
---@param state_dir string|nil
---@return boolean
local function superseder_has_verdict(root, prefix, profile, state_dir)
  if not prefix or prefix == "" then
    return false
  end
  local dir = memory_dir(root, state_dir)
  for name in testing_paths.dir(dir) do
    local text = vim.startswith(name, prefix)
        and name:find("-", #prefix + 1, true)
        and vim.endswith(name, ".json")
        and require("lib.nvim.fs.read")(dir .. "/" .. name)
      or ""
    local okd, kept = pcall(vim.json.decode, text, { luanil = { object = true } })
    if
      okd
      and type(kept) == "table"
      and KEPT[kept.verdict]
      and (
        kept.profile == profile or (type(kept.profile) ~= "string" and type(profile) ~= "string")
      )
    then
      return true
    end
  end
  return false
end

---Do the suite options run less than the whole suite, or stop it early? The rule of a stamp
---(`testing.stamp.write.refuse`), so `--filter`, `--tags`, `--shard`, `-x`, `--maxfail` and a path count, not only the
---options of `M.selects`. Options the parser does not take count as well: nothing is claimed for them.
---@param root string
---@param suite_args string[]
---@return boolean
function M.partial_suite(root, suite_args)
  if #suite_args == 0 then
    return false
  end
  local parsed = require("testing.args").parse(vim.list_extend({ "run", root }, suite_args))
  return not parsed or require("testing.stamp.write").refuse(parsed) ~= nil
end

---The queue options of a full check that may be overtaken while it waits (`--quick`, `--force`, `--keep`,
---`--no-supersede` and a call of several commits never are): what this run is, and the question asked at every look.
---@param root string
---@param sha string
---@param base string|nil
---@param args Testing.Ci.Commit.Args
---@return table opts
function M.supersede_opts(root, sha, base, args)
  if
    not args.supersede
    or args.quick
    or args.before_land
    or args.force
    or args.keep
    or not base
  then
    return {}
  end
  -- absolute from git itself: a plain --git-common-dir answers `.git` in the main checkout, relative to `root`, not to
  -- the cwd of this process (two sessions would name the same repository differently)
  local code, common = git({ "rev-parse", "--path-format=absolute", "--git-common-dir" }, root)
  if code ~= 0 then
    return {}
  end
  common = testing_paths.norm(vim.trim(common))
  local mine = { sha = sha, base = base, profile = args.profile or "", repo = common }
  return {
    -- a run of part of the suite does not say what it is: it covers no earlier commit of the line
    meta = not M.partial_suite(root, args.suite_args or {}) and mine or nil,
    give_up = function()
      return M.overtaken_by(root, mine, require("testing.queue").others(args.queue))
    end,
  }
end

---@type fun(root: string, sha: string, args: Testing.Ci.Commit.Args, say: fun(s: string), snaps: table, r: table, base: string|nil, mem: string): table
local run_check

---What a commit is compared with: `--base`, else its parent.
---@param root string
---@param sha string
---@param args Testing.Ci.Commit.Args
---@return string|nil base
---@return string|nil problem
local function base_of(root, sha, args)
  if args.base then
    return snapshot.resolve(root, args.base)
  end
  return snapshot.parent(root, sha)
end

---The files a commit changes, and whether they are documentation only.
---@param root string
---@param sha string
---@param base string|nil
---@return string[]|nil changed
---@return string|nil problem
---@return boolean docs_only
local function changes_of(root, sha, base)
  local changed, problem = snapshot.changed_files(root, sha, base)
  if not changed then
    return nil, problem, false
  end
  local docs_only = #changed > 0
  local as_code = docs_only and M.docs_as_code(root, sha) or {}
  for _, f in ipairs(changed) do
    docs_only = docs_only and M.is_doc(f, as_code)
  end
  return changed, nil, docs_only
end

---The commits of a check that start something in WSL2: not one that changes nothing or documentation only, nor one whose
---verdict from there is kept.
---@param root string
---@param shas string[]
---@param args Testing.Ci.Commit.Args
---@return string[]
function M.starts_in_wsl(root, shas, args)
  local kept = {}
  if not args.force then
    for _, r in ipairs(M.recall(root, shas, args.state_dir).commits) do
      kept[r.sha] = kept[r.sha] or {}
      table.insert(kept[r.sha], r)
    end
  end
  return vim.tbl_filter(function(sha)
    local base, problem = base_of(root, sha, args)
    if problem then
      return true
    end
    local changed, _, docs_only = changes_of(root, sha, base)
    if changed and not args.include_docs and (#changed == 0 or docs_only) then
      return false
    end
    for _, r in ipairs(kept[sha] or {}) do
      if
        r.from_wsl
        and r.base == base
        and r.profile == args.profile
        and (r.quick == true) == (args.quick == true)
        and vim.deep_equal(r.suite_args or {}, args.suite_args or {})
      then
        return false
      end
    end
    return true
  end, shas)
end

---Check one commit (the body of `M.check`).
---@param root string
---@param sha string
---@param args Testing.Ci.Commit.Args
---@param say fun(s: string)
---@param snaps Testing.Ci.Snapshot[] Filled with the snapshots made, so a failure can still remove them.
---@return table result
local function check(root, sha, args, say, snaps)
  local base, problem = base_of(root, sha, args)
  if problem then
    return { sha = sha, verdict = args.base and "error" or "infra", problems = { problem } }
  end
  local r = {
    sha = sha,
    base = base or vim.NIL,
    profile = args.profile or vim.NIL,
    suite_args = args.suite_args,
    reused = false,
    exact = true,
    problems = {},
    new = {},
    known = {},
    fixed = {},
    snapshots = {},
    rerun = ("testing ci commit %s --force --keep%s%s"):format(
      sha:sub(1, 12),
      args.before_land and " --before-land" or "",
      args.base and (" --base=" .. args.base) or ""
    ),
  }
  local changed, docs_only
  changed, problem, docs_only = changes_of(root, sha, base)
  if not changed then
    r.verdict, r.problems, r.stage = "infra", { problem }, "reading the files the commit changes"
    return r
  end
  r.changed_files = changed
  r.docs_only = docs_only
  -- (documentation can leave a generated file behind: the quick steps run for it too)
  if not args.include_docs and (#changed == 0 or (docs_only and not args.before_land)) then
    r.verdict = #changed == 0 and "empty" or "docs-only"
    return r
  end

  local mem = memory_path(root, sha, args, base)
  -- (`--before-land` has a memory of its own, per step and tree)
  if not args.force and not args.before_land then
    local text = require("lib.nvim.fs.read")(mem)
    local okd, kept = pcall(vim.json.decode, text or "", { luanil = { object = true } })
    if okd and type(kept) == "table" and kept.sha == sha and KEPT[kept.verdict] then
      kept.reused = true
      kept.snapshots = {}
      return kept
    end
  end

  -- the run itself is a heavy run (testing.queue); a kept result above needs no turn. The runs it starts at the
  -- commit and at the base carry the token and never wait for it.
  -- `--quick` has a lane of its own: it waits for another quick run, never behind a full run of another session
  local queue = require("testing.queue")
  local queued, waited_too_long, overtaken = queue.acquire(
    (args.quick or args.before_land) and queue.lane(args.queue, "quick") or args.queue,
    ("ci commit %s in %s"):format(sha:sub(1, 7), vim.fs.basename(root)),
    args.queue_say or say,
    M.supersede_opts(root, sha, base, args)
  )
  if not queued then
    if overtaken then
      r.verdict, r.problems = "superseded", { tostring(waited_too_long) }
      r.superseded_by = tostring(waited_too_long):match("^(%x+)")
      r.superseded_verified =
        superseder_has_verdict(root, r.superseded_by, r.profile, args.state_dir)
    else
      r.verdict, r.stage = "infra", "waiting in the queue of heavy runs"
      r.problems = { waited_too_long and ("queue: " .. tostring(waited_too_long)) or nil }
    end
    return r
  end
  local started = vim.uv.hrtime()
  local ok_run, res = pcall(run_check, root, sha, args, say, snaps, r, base, mem)
  queue.release(queued)
  if not ok_run then
    error(res, 0)
  end
  -- one line of `testing stats` per commit that ran (a kept result ran nothing)
  local head = type(res.head) == "table" and res.head or {}
  local steps = M.step_seconds(head)
  require("testing.metrics").record(args.metrics, {
    kind = res.before_land and "ci-before-land" or res.quick and "ci-commit-quick" or "ci-commit",
    repo = require("testing.metrics").repo_name(root),
    sha = sha,
    duration_s = (vim.uv.hrtime() - started) / 1e9,
    wait_s = queued and queued.waited_s or nil,
    verdict = res.verdict,
    profile = type(res.profile) == "string" and res.profile or nil,
    steps = steps,
    files = require("testing.metrics").files_of(head.steps),
  })
  return res
end

---The run of one commit after `check` found no kept result: the snapshot, the pipeline, the base, the verdict.
---@return table result
run_check = function(root, sha, args, say, snaps, r, base, mem)
  local problem
  local function cleanup()
    for _, s in ipairs(snaps) do
      if args.keep then
        r.snapshots[#r.snapshots + 1] = s.tree
      else
        local okr, why = snapshot.remove(s)
        if not okr then
          r.problems[#r.problems + 1] = why
        end
      end
    end
  end

  say(("ci commit %s: snapshot"):format(sha:sub(1, 7)))
  local head_snap
  head_snap, problem = snapshot.create(root, sha, { state_dir = args.state_dir })
  if not head_snap then
    r.verdict, r.problems, r.stage = "infra", { problem }, "the snapshot of the commit"
    return r
  end
  snaps[#snaps + 1] = head_snap
  if args.before_land then
    M.quick_steps(root, sha, base, head_snap, args, say, r, snaps)
    cleanup()
    r.exit = exit_of(r.verdict)
    return r
  end
  -- LuaLS first (fail fast): a new finding against the base ends the check before the suite, the same rule and the same
  -- kept check of the base as `ci land`; a full run that waited an hour in the queue is not wasted on it any more
  local held, unchecked, no_result = M.luals_gate(root, sha, base, head_snap, args, say)
  if held then
    r.verdict = "regression"
    r.new = held
    r.luals = true
    cleanup()
    r.exit = exit_of(r.verdict)
    -- not kept when the base could not be checked: a base that did not run is asked again next time
    if not unchecked then
      keep_result(mem, r, say)
    end
    return r
  end
  local extra = args.profile and { "--profile=" .. args.profile } or {}
  say(("ci commit %s: testing ci at the commit"):format(sha:sub(1, 7)))
  -- `--cached` needs no folder of its own: a snapshot is a worktree of this repository, and the cache folder is that
  -- of the main checkout (`testing.cache.store.repo_key`), shared with the base and with runs in the working tree
  local suite_args = args.suite_args
  if args.quick and base then
    -- what the diff to the base reaches; a root commit has no base and runs everything. A profile without a suite
    -- step (process steps only: a native app) has no spec files to select: it runs whole, still a quick run (its
    -- lane, no proof kept), and `testing ci` would refuse an `--affected` with no suite step to take it
    local has_suite = M.profile_has_suite(head_snap.tree, args.profile)
    if has_suite == false and require("testing.machine").narrow() then
      r.verdict = "error"
      r.problems = {
        "refused on the workstation: this profile has no suite step to select from, all of its steps would run",
      }
      cleanup()
      r.exit = exit_of(r.verdict)
      return r
    end
    if has_suite == false then
      say(
        ("ci commit %s: --quick: the profile has no suite step, all of its steps run"):format(
          sha:sub(1, 7)
        )
      )
    else
      suite_args = vim.list_extend(vim.deepcopy(suite_args), { "--affected=" .. base })
    end
    r.quick = true
  end
  local code, head_doc, tail, _, ended = M.run_ci(head_snap, root, extra, suite_args)
  r.head = head_doc or vim.NIL
  r.steps_head = step_states(head_doc)
  if head_doc and head_doc.profile and head_doc.profile ~= vim.NIL then
    r.profile = head_doc.profile
  end
  -- (exit 0 without a document is no verdict: nothing says that anything ran; it is `infra` below)
  if code == M.EXIT_OK and head_doc then
    -- green, and the suite ran nothing because its selection (`--quick`: the diff to the base) reached no spec file:
    -- lint and the other steps are green, the suite proved nothing (not `clean`, not `infra`)
    r.verdict = M.nothing_affected(head_doc) and "nothing-affected" or "clean"
    -- the run at the commit is a snapshot run: a green, complete one is the proof of the commit's tree, so the
    -- pre-push hook (`--snapshot`) and `testing ci --snapshot` do not run the same tree again. A quick run selected:
    -- it proves nothing about the tree
    if not r.quick then
      require("testing.ci.snapshot_run").keep(root, args.state_dir, head_doc)
    end
  elseif code ~= M.EXIT_FAILED or not head_doc then
    r.verdict = code == M.EXIT_USAGE and "error" or "infra"
    r.stage = ("testing ci at the commit (exit %d)"):format(code)
    if ended then
      -- the reason first: the tail below is only the last output before it, not a cause
      r.problems[#r.problems + 1] = ended
    end
    for _, p in ipairs(head_doc and head_doc.problems or {}) do
      r.problems[#r.problems + 1] = p
    end
    if tail ~= "" and #(head_doc and head_doc.problems or {}) == 0 then
      r.problems[#r.problems + 1] = tail
    elseif tail ~= "" then
      -- not shown, but read for the cause: child editors that ran out of memory say so on stderr only
      r.memory_tail = tail
    end
  elseif not base then
    r.verdict = "unclassified"
    r.problems[#r.problems + 1] = "a root commit: there is no base to compare with"
    local cls = baseline.classify(head_doc, nil)
    r.new, r.exact = items_doc(cls.new), cls.exact
  else
    local cls0 = baseline.classify(head_doc, nil)
    say(
      ("ci commit %s: red (%s), the same steps at the base %s"):format(
        sha:sub(1, 7),
        table.concat(cls0.red_steps, ", "),
        base:sub(1, 7)
      )
    )
    local base_snap, prereqs
    local own = {}
    base_snap, problem = snapshot.create(root, base, { state_dir = args.state_dir })
    local base_doc
    if not base_snap then
      r.problems[#r.problems + 1] = problem
    else
      snaps[#snaps + 1] = base_snap
      local steps, reads_suite = M.base_steps(cls0.red_steps, head_doc)
      -- a red step runs at the base after the steps before it that may have prepared the tree for it
      prereqs = M.prereq_steps(cls0.red_steps, head_doc, load_pipeline(head_snap.tree))
      if #prereqs > 0 then
        own = M.base_own_prereqs(
          cls0.red_steps,
          prereqs,
          load_pipeline(base_snap.tree),
          type(r.profile) == "string" and r.profile or nil
        )
        prereqs = vim.list_extend(vim.deepcopy(own), prereqs)
        steps = M.in_run_order(vim.list_extend(vim.deepcopy(prereqs), steps), head_doc)
        say(
          ("ci commit %s: at the base first the steps before them (%s)"):format(
            sha:sub(1, 7),
            table.concat(prereqs, ", ")
          )
        )
      end
      -- the base runs the profile the commit ran (its default may differ)
      local profile = type(r.profile) == "string" and { "--profile=" .. r.profile } or {}
      local base_code
      -- only the spec files that are red at the commit run at the base (a run of the whole suite takes minutes); a
      -- surface gate compares the hits of the whole suite, so it never runs after a narrowed one
      local base_suite_args, narrowed = M.without_affected(suite_args), false
      if not reads_suite then
        base_suite_args, narrowed = M.base_suite_args(cls0.new, base_suite_args, base_snap.tree)
      end
      if narrowed then
        say(
          ("ci commit %s: the suite at the base runs only the red spec files"):format(sha:sub(1, 7))
        )
      end
      -- a red browser step runs only its red tests (`testing.ci.base_select`); the others run whole
      local step_args = M.base_select_args(
        cls0.new,
        head_doc,
        load_pipeline(head_snap.tree),
        head_snap.tree,
        base_snap.tree,
        function(text)
          say(("ci commit %s: %s"):format(sha:sub(1, 7), text))
        end
      )
      local base_ended
      local function at_base()
        -- a run names only the first step the base does not have: one more run for each of them
        for _ = 1, #steps + 1 do
          local argv =
            vim.list_extend(vim.deepcopy(profile), { "--step=" .. table.concat(steps, ",") })
          local chosen = {}
          for name, words in pairs(step_args) do
            if vim.tbl_contains(steps, name) then
              chosen[name] = words
            end
          end
          if next(chosen) then
            argv[#argv + 1] = "--step-args=" .. vim.json.encode(chosen)
          end
          base_code, base_doc, tail, _, base_ended =
            M.run_ci(base_snap, root, argv, base_suite_args)
          -- a step the base does not have yet is new as a whole: run the others
          local missing = base_code == M.EXIT_USAGE and unknown_steps(base_doc) or {}
          if #missing == 0 then
            break
          end
          steps = vim.tbl_filter(function(s)
            return not vim.tbl_contains(missing, s)
          end, steps)
          r.problems[#r.problems + 1] = ("not at the base: %s"):format(table.concat(missing, ", "))
          base_doc = { steps = {} }
          if #steps == 0 then
            base_code = M.EXIT_OK
            break
          end
        end
      end
      at_base()
      -- the narrowed run says nothing (an older testing.nvim without `--step-args`, a command that did not take the
      -- words, no test matched): the steps run whole
      local why = next(step_args) and M.narrowing_failed(step_args, base_code, base_doc)
      if why then
        say(
          ("ci commit %s: the selected tests did not run at the base (%s): the steps run whole"):format(
            sha:sub(1, 7),
            why
          )
        )
        step_args = {}
        at_base()
      end
      if base_code ~= M.EXIT_OK and base_code ~= M.EXIT_FAILED then
        r.problems[#r.problems + 1] = ("the base did not run (exit %d)%s%s"):format(
          base_code,
          base_ended and (": " .. base_ended) or "",
          tail ~= "" and (": " .. tail) or ""
        )
        base_doc = nil
      end
    end
    -- a step before the red ones that did not pass at the base leaves their comparison without meaning: what is red at
    -- the base may only be what that step did not build
    local broken = {}
    if base_doc then
      local at_base = {}
      for _, s in ipairs(base_doc.steps or {}) do
        at_base[s.name] = s.state
      end
      for _, p in ipairs(prereqs or {}) do
        -- a step only the base has may be skipped there (another system): it prepares nothing here anyway
        local skipped = at_base[p] == "skipped" and vim.tbl_contains(own, p)
        if at_base[p] ~= nil and at_base[p] ~= "green" and not skipped then
          broken[#broken + 1] = ("%s (%s)"):format(p, at_base[p])
        end
      end
      if #broken > 0 then
        r.problems[#r.problems + 1] = ("a step before the red ones did not pass at the base: %s"):format(
          table.concat(broken, ", ")
        )
      end
    end
    r.base_run = base_doc or vim.NIL
    r.steps_base = step_states(base_doc)
    -- a step ended at its time limit at the base found nothing there: what is red in it at the commit is not "known"
    local ran_head, uncompared = M.split_late(head_doc, base_doc)
    local cls = baseline.classify(ran_head, base_doc)
    local compared, unverified = M.split_unchecked(cls.new, base_doc)
    local still, flaky = compared, {}
    if base_doc and #compared > 0 then
      say(("ci commit %s: the new findings once more at the commit"):format(sha:sub(1, 7)))
      still, flaky = M.confirm(head_snap, root, r.profile, compared, suite_args)
    end
    r.new, r.known, r.fixed, r.flaky, r.exact =
      items_doc(still), items_doc(cls.known), items_doc(cls.fixed), items_doc(flaky), cls.exact
    if #uncompared > 0 then
      r.problems[#r.problems + 1] = ("not compared, ended at its time limit or killed at the commit or at the base: %s"):format(
        table.concat(uncompared, ", ")
      )
      -- what those steps did find is named, it is neither new nor known
      local apart = vim.tbl_extend("force", head_doc, {
        steps = vim.tbl_filter(function(step)
          return vim.tbl_contains(uncompared, step.name)
        end, head_doc.steps or {}),
      })
      local found = baseline.classify(apart, nil).new
      M.name_findings(r.problems, found)
    end
    if not base_doc or #broken > 0 then
      r.verdict = "unclassified"
    else
      r.verdict = #still > 0 and "regression" or #flaky > 0 and "flaky" or "known-red"
      if
        r.verdict ~= "regression"
        and M.stopped_early(root, suite_args, cls.red_steps, load_pipeline(head_snap.tree))
      then
        r.verdict = "unclassified"
        r.problems[#r.problems + 1] =
          "the suite stopped early (-x, --maxfail): the spec files it did not reach were not checked"
      end
      if #uncompared > 0 and r.verdict ~= "regression" then
        r.verdict = "unclassified"
      end
      if #unverified > 0 then
        -- neither new nor known: the base never ran their spec files
        if r.verdict ~= "regression" then
          r.verdict = "unclassified"
        end
        r.problems[#r.problems + 1] = ("%d finding(s) not compared: the base did not run their spec file to the end"):format(
          #unverified
        )
        M.name_findings(r.problems, unverified)
      end
      if #cls.unseen > 0 then
        if r.verdict ~= "regression" then
          r.verdict = "unclassified"
        end
        M.name_unseen(r.problems, cls.unseen)
      end
      if r.verdict ~= "regression" and #cls.cut > 0 then
        -- nothing new among the findings that were kept says nothing about the ones that were not
        r.verdict = "unclassified"
        for _, c in ipairs(cls.cut) do
          r.problems[#r.problems + 1] = ("%s: %d more finding(s) at the commit are not listed and were not compared"):format(
            c.step,
            c.n
          )
        end
      end
    end
  end
  -- a step ended at its time limit at the commit was not looked at to the end: without a new finding that is no result
  local late_here = require("testing.ci.before_land").late(head_doc)
  if #late_here > 0 and r.verdict ~= "regression" and r.verdict ~= "error" then
    r.problems[#r.problems + 1] = ("%s was ended at its time limit at the commit (is the machine full?): no result"):format(
      table.concat(late_here, ", ")
    )
    r.verdict, r.stage, r.late = "infra", "the run at the commit", true
  end
  -- files the run left out (the time budget, --skip-uncacheable) were checked nowhere, whatever the others say; a new
  -- finding is one all the same
  local unrun, left_out = count_files(head_doc, "unrun"), count_files(head_doc, "left_out")
  if
    unrun + left_out > 0
    and r.verdict ~= "regression"
    and r.verdict ~= "infra"
    and r.verdict ~= "error"
  then
    r.verdict = "unclassified"
    if unrun > 0 then
      r.problems[#r.problems + 1] = ("the suite did not run every spec file (--time-budget, --maxfail): %d not checked"):format(
        unrun
      )
    end
    if left_out > 0 then
      r.problems[#r.problems + 1] = ("the suite left %d spec file(s) out on purpose (--skip-uncacheable): not checked"):format(
        left_out
      )
    end
  end
  if no_result and exit_of(r.verdict) == M.EXIT_OK then
    -- a LuaLS ended at its time limit found nothing because nobody waited for it: that is no green commit
    r.problems[#r.problems + 1] = ("%s; without LuaLS the commit is %s"):format(
      no_result,
      r.verdict
    )
    r.verdict, r.stage = "infra", "LuaLS"
  end
  cleanup()
  r.exit = exit_of(r.verdict)
  -- unclassified is kept only for a root commit: a base that did not run is asked again next time. Never when files
  -- were left out: which ones depends on the clock or on the cache
  if KEPT[r.verdict] and not (r.verdict == "unclassified" and (base or unrun + left_out > 0)) then
    keep_result(mem, r, say)
  end
  if base and r.exit == M.EXIT_OK then
    local before_land = require("testing.ci.before_land")
    local tree = before_land.tree_of(root, sha)
    if tree then
      before_land.keep(args.state_dir, tree, base, r.steps_head)
    end
  end
  return r
end

---`--before-land`: the quick steps on the snapshot, what is red compared with the base, then LuaLS. Fills `r`. A step
---or a LuaLS that was ended at its time limit has no result, so the commit is `infra`, never green; a step whose tool
---is missing here is named and holds nothing.
---@param root string
---@param sha string
---@param base string|nil
---@param snap Testing.Ci.Snapshot
---@param args Testing.Ci.Commit.Args
---@param say fun(s: string)
---@param r table
---@param snaps Testing.Ci.Snapshot[] The snapshot of the base is added.
function M.quick_steps(root, sha, base, snap, args, say, r, snaps)
  local before_land = require("testing.ci.before_land")
  local short = sha:sub(1, 7)
  r.before_land = true
  r.steps_head, r.kept_steps, r.missing_steps = {}, {}, {}
  if not base then
    r.verdict = "unclassified"
    r.problems[1] = "a root commit: there is no base to compare with"
    return
  end
  local pipeline = load_pipeline(snap.tree)
  if not pipeline then
    r.verdict, r.stage = "infra", "reading the pipeline of the commit"
    r.problems[1] = "the pipeline of the commit cannot be read (testing ci names the problem)"
    return
  end
  local names, missing = before_land.able(
    pipeline,
    before_land.select(pipeline, { no_luals = args.skip_own_luals }),
    snap.tree
  )
  r.missing_steps = missing
  for _, line in ipairs(missing) do
    say(("ci commit %s: %s"):format(short, line))
  end
  local tree = before_land.tree_of(root, sha)
  if tree and not args.force then
    local kept = before_land.kept(args.state_dir, tree, base)
    names = vim.tbl_filter(function(name)
      if kept[name] then
        r.kept_steps[#r.kept_steps + 1] = name
      end
      return not kept[name]
    end, names)
  end
  r.verdict = "clean"
  ---@return boolean ended There is no result: the run was ended, or one of its steps.
  local function no_result(code, doc, tail, ended, at)
    local late = before_land.late(doc)
    -- a step that could not run does not take the findings of the others with it: what is red is still compared
    local broken = doc and code ~= M.EXIT_OK and code ~= M.EXIT_FAILED and #late == 0
    if broken then
      for _, s in ipairs(doc.steps or {}) do
        if s.state == "red" then
          return false
        end
      end
    end
    if #late > 0 then
      r.problems[#r.problems + 1] = ("%s was ended at its time limit at %s (is the machine full?): no result"):format(
        table.concat(late, ", "),
        at
      )
      r.late = true
    elseif not doc or (code ~= M.EXIT_OK and code ~= M.EXIT_FAILED) then
      r.problems[#r.problems + 1] = ("the quick steps gave no verdict at %s (exit %s): %s"):format(
        at,
        tostring(code),
        ended or (doc and (doc.problems or {})[1]) or tail or ""
      )
    else
      return false
    end
    r.verdict, r.stage = "infra", "the quick steps at " .. at
    return true
  end
  if #names > 0 then
    say(("ci commit %s: %s"):format(short, table.concat(names, ", ")))
    local code, doc, tail, _, ended = M.run_ci(
      snap,
      root,
      { "--step=" .. table.concat(names, ",") },
      {},
      { normal_priority = true }
    )
    r.head, r.steps_head = doc or vim.NIL, step_states(doc)
    if no_result(code, doc, tail, ended, "the commit") then
      return
    end
    ---@cast doc table
    -- a step that could not run is no finding: it is named, and only what ran is compared
    local ran = vim.tbl_extend("force", doc, {
      steps = vim.tbl_filter(function(step)
        return step.state ~= "infra" and step.state ~= "error"
      end, doc.steps or {}),
    })
    local red = baseline.classify(ran, nil).red_steps
    if #red > 0 then
      say(
        ("ci commit %s: red (%s), the same at the base %s"):format(
          short,
          table.concat(red, ", "),
          base:sub(1, 7)
        )
      )
      local base_snap, why = snapshot.create(root, base, { state_dir = args.state_dir })
      if not base_snap then
        r.verdict, r.stage = "infra", "the snapshot of the base"
        r.problems[#r.problems + 1] = why
        return
      end
      snaps[#snaps + 1] = base_snap
      -- a step the base does not have yet is new as a whole
      local base_pipeline = load_pipeline(base_snap.tree)
      local there = vim.tbl_filter(function(name)
        return not base_pipeline or base_pipeline.steps[name] ~= nil
      end, red)
      ---@type table|nil
      local base_doc = { steps = {} }
      if #there > 0 then
        local base_code
        base_code, base_doc, tail, _, ended = M.run_ci(
          base_snap,
          root,
          { "--step=" .. table.concat(there, ",") },
          {},
          { normal_priority = true }
        )
        if no_result(base_code, base_doc, tail, ended, "the base") then
          -- nothing to compare with, so nothing is called new: no result, and what is red at the commit is shown
          r.new = items_doc(baseline.classify(ran, nil).new)
          r.late = true
          return
        end
      end
      r.base_run, r.steps_base = base_doc or vim.NIL, step_states(base_doc)
      -- a step that could not run at the base compares nothing: what is red there at the commit is not "known"
      local blind, uncompared = {}, {}
      for _, step in ipairs(base_doc and base_doc.steps or {}) do
        if step.state ~= "green" and step.state ~= "red" and step.state ~= "skipped" then
          blind[step.name] = true
        end
      end
      local comparable = vim.tbl_extend("force", ran, {
        steps = vim.tbl_filter(function(step)
          if blind[step.name] and baseline.is_red(step) then
            uncompared[#uncompared + 1] = step.name
            return false
          end
          return true
        end, ran.steps),
      })
      local cls = baseline.classify(comparable, base_doc)
      r.new, r.known, r.fixed, r.exact =
        items_doc(cls.new), items_doc(cls.known), items_doc(cls.fixed), cls.exact
      r.verdict = #cls.new > 0 and "regression"
        or (#cls.cut > 0 or #cls.unseen > 0) and "unclassified"
        or "known-red"
      M.name_unseen(r.problems, cls.unseen)
      for _, c in ipairs(cls.cut) do
        r.problems[#r.problems + 1] = ("%s: %d more finding(s) at the commit are not listed and were not compared"):format(
          c.step,
          c.n
        )
      end
      if #uncompared > 0 then
        -- its findings are shown, and they hold a landing: nothing says the base has them
        local apart = vim.tbl_extend("force", ran, {
          steps = vim.tbl_filter(function(step)
            return vim.tbl_contains(uncompared, step.name)
          end, ran.steps),
        })
        vim.list_extend(r.new, items_doc(baseline.classify(apart, nil).new))
        local unseen = ("the quick steps gave no verdict for %s at the base"):format(
          table.concat(uncompared, ", ")
        )
        table.insert(r.problems, 1, unseen)
        if exit_of(r.verdict) == M.EXIT_OK then
          r.verdict, r.stage, r.late = "infra", "the quick steps at the base", true
          return
        end
      end
    end
    local unrun = {}
    for _, s in ipairs(r.steps_head) do
      if s.state ~= "green" and s.state ~= "red" and s.state ~= "skipped" then
        unrun[#unrun + 1] = s.name
      end
    end
    if #unrun > 0 and exit_of(r.verdict) == M.EXIT_OK then
      -- nothing new in what ran, but not all of it ran: no result
      r.problems[#r.problems + 1] = ("the quick steps gave no verdict for %s at the commit"):format(
        table.concat(unrun, ", ")
      )
      r.verdict, r.stage = "infra", "the quick steps at the commit"
      return
    end
    if tree and exit_of(r.verdict) == M.EXIT_OK then
      before_land.keep(args.state_dir, tree, base, r.steps_head)
    end
  end
  if args.no_luals or r.docs_only or exit_of(r.verdict) ~= M.EXIT_OK then
    return
  end
  local land = require("testing.ci.land")
  local step = land.deps.luals_step(root)
  local state_dir = args.state_dir or vim.fn.stdpath("state") --[[@as string]]
  if step and not args.force and land.deps.luals_kept(root, sha, base, step, state_dir) then
    r.kept_steps[#r.kept_steps + 1] = step
    return
  end
  local held, _, why = M.luals_gate(root, sha, base, snap, args, say)
  if held then
    r.verdict, r.luals = "regression", true
    vim.list_extend(r.new, held)
  elseif why then
    r.verdict, r.stage, r.late = "infra", "LuaLS", true
    r.problems[#r.problems + 1] = why
  end
end

---The LuaLS step before the suite (`ci land`'s rule, `testing.ci.land`): when the hosted CI has a luals stage and
---lua-language-server is here, `testing lint <step> --all` runs on the snapshot of the commit, and its findings are
---compared with those of the base (kept per base commit, shared with `ci land`). New findings: the items of a
---regression (the suite does not run). Nothing new: kept for the tree and the base, so `ci land` does not run it again.
---A LuaLS that gives no verdict, or a repository without the stage, lets the suite run (with a line saying so); one that
---was ended at its time limit too, but then the commit is not green (`infra`): `no_result`.
---@param root string
---@param sha string
---@param base string|nil
---@param snap { tree: string }
---@param args Testing.Ci.Commit.Args
---@param say fun(s: string)
---@return table[]|nil held The new findings as items (step, file, line, col, text), nil when nothing holds.
---@return boolean|nil unchecked The base could not be checked: every finding counts, but that is not to be kept.
---@return string|nil no_result Why there is no result: LuaLS was ended at its time limit.
function M.luals_gate(root, sha, base, snap, args, say)
  local land = require("testing.ci.land")
  local short = sha:sub(1, 7)
  local step, why, pinned = land.deps.luals_step(root)
  if not step then
    if why then
      say(("ci commit %s: LuaLS not checked here (%s); the hosted CI checks it"):format(short, why))
    end
    return nil
  end
  if not base then
    say(
      ("ci commit %s: LuaLS not checked (a root commit has no base to compare with)"):format(short)
    )
    return nil
  end
  local state_dir = args.state_dir or vim.fn.stdpath("state") --[[@as string]]
  say(
    (
      args.before_land and "ci commit %s: LuaLS last (step %s)"
      or "ci commit %s: LuaLS first (step %s), before the suite"
    ):format(short, step)
  )
  local differs = land.luals_conditions(pinned, pinned and land.deps.luals_version() or nil)
  if differs then
    say(("ci commit %s: %s"):format(short, differs))
  end
  local code, out = land.luals_lint(root, snap.tree, step)
  if code == M.EXIT_TIMEOUT then
    say(
      ("ci commit %s: LuaLS was ended at its time limit, no result%s: the commit counts as not checked"):format(
        short,
        args.before_land and "" or "; the suite runs"
      )
    )
    return nil, nil, "LuaLS was ended at its time limit (is the machine full?): no result"
  end
  if code ~= 0 and code ~= 1 then
    say(
      ("ci commit %s: LuaLS gave no verdict (exit %s);%s the hosted CI checks LuaLS"):format(
        short,
        tostring(code),
        args.before_land and "" or " the suite runs,"
      )
    )
    return nil
  end
  local new, old, unchecked = {}, 0, false
  if code == 1 then
    local mine = land.luals_findings(out)
    if #mine == 0 then
      -- red without a finding that can be read: hold it, with the end of the run
      local tail = vim.split(vim.trim(out or ""), "\n", { plain = true })
      new = { table.concat(vim.list_slice(tail, math.max(1, #tail - 9)), "\n") }
    else
      local bc, bout = land.deps.luals_base(root, base, step, state_dir)
      if bc ~= 0 and bc ~= 1 then
        say(
          ("ci commit %s: LuaLS could not check the base %s (exit %s): every finding counts"):format(
            short,
            base:sub(1, 7),
            tostring(bc)
          )
        )
        unchecked = true
        for _, f in ipairs(mine) do
          new[#new + 1] = f.line
        end
      else
        new, old = land.luals_new(mine, bc == 1 and land.luals_findings(bout) or {})
      end
    end
  end
  if #new == 0 then
    local tc, tree = land.deps.git(root, { "rev-parse", "--verify", "--quiet", sha .. "^{tree}" })
    tree = vim.trim(tree or "")
    if tc == 0 and tree ~= "" then
      local kept, kept_why = land.luals_keep(state_dir, tree, base, step, old)
      if not kept then
        say(
          ("ci commit %s: the LuaLS result is not kept, `ci land` runs LuaLS again (%s)"):format(
            short,
            tostring(kept_why)
          )
        )
      end
    end
    say(
      ("ci commit %s: LuaLS: nothing new against %s%s"):format(
        short,
        base:sub(1, 7),
        old > 0 and (" (%d on the base already)"):format(old) or ""
      )
    )
    return nil
  end
  say(
    ("ci commit %s: LuaLS finds %d new finding(s) against %s%s"):format(
      short,
      #new,
      base:sub(1, 7),
      args.before_land and "" or "; the suite does not run"
    )
  )
  local items = {}
  for _, line in ipairs(new) do
    local file, l, c, text = line:match("^%s*(%S-%.lua):(%d+):(%d+):?%s+(.*)$")
    items[#items + 1] = {
      step = step,
      file = file or vim.NIL,
      line = tonumber(l) or vim.NIL,
      col = tonumber(c) or vim.NIL,
      text = text or line,
      whole = false,
    }
  end
  return items, unchecked
end

---Check one commit.
---@param root string
---@param sha string
---@param args Testing.Ci.Commit.Args
---@param say fun(s: string) Progress (quiet in the agent report).
---@return table result One entry of `commits` in `testing-ci-commit/1`.
function M.check(root, sha, args, say)
  local snaps = {}
  local ok, r = pcall(check, root, sha, args, say, snaps)
  if not ok then
    -- an internal failure must not leave a worktree registered until the sweep
    if not args.keep then
      for _, s in ipairs(snaps) do
        pcall(snapshot.remove, s)
      end
    end
    error(r, 0)
  end
  return r
end

---The commits of `--range=a..b`, oldest first.
---@param root string
---@param range string
---@return string[]|nil shas
---@return string|nil problem
local function range_shas(root, range)
  local a, b = range:match("^(.-)%.%.(.+)$")
  if
    not a
    or a == ""
    or not snapshot.valid_rev(a)
    or not snapshot.valid_rev(b)
    or b:find("%.%.")
  then
    return nil, ("--range=%s: expected <from>..<to>"):format(range)
  end
  -- with a format: a `".."` literal reads as a path out of the project to the cache scanner
  local spec = ("%s..%s"):format(snapshot.unbrace(root, a), snapshot.unbrace(root, b))
  local code, out, err = git({ "rev-list", "--reverse", spec, "--" }, root)
  if code ~= 0 then
    return nil, ("--range=%s: %s"):format(range, vim.trim(err))
  end
  return vim.split(out, "\n", { trimempty = true })
end

---@param it table An item of the document.
---@return string
local function where(it)
  if it.whole then
    return it.step .. ": " .. it.text
  end
  local function field(v)
    return v ~= vim.NIL and v or nil
  end
  local file, line, col = field(it.file), field(it.line), field(it.col)
  local pos = file and (file .. (line and (":" .. line) or "") .. (col and (":" .. col) or ""))
  local other = field(it.other)
  return ("%s %s%s%s"):format(
    it.step,
    pos and (pos .. " ") or "",
    it.text,
    other and ("  (red at the base with another failure: %s)"):format(other) or ""
  )
end

---How many of the known items are red at the base with another failure.
---@param known table[]|nil
---@return integer
local function changed_count(known)
  local n = 0
  for _, it in ipairs(known or {}) do
    if it.other ~= nil and it.other ~= vim.NIL then
      n = n + 1
    end
  end
  return n
end

---How many of the known items are whole steps: red at both ends without findings, so a new failure inside such a step
---cannot be told from the old one (the step's output names no test that `testing.ci.runners` reads).
---@param known table[]|nil
---@return integer
local function whole_count(known)
  local n = 0
  for _, it in ipairs(known or {}) do
    if it.whole == true then
      n = n + 1
    end
  end
  return n
end

---What a known whole step adds to its line.
M.WHOLE_NOTE = "  (compared as a whole: a new failure inside it is not seen)"

---@param kind string `known` or `fixed`
---@param it table
---@return string
local function listed(kind, it)
  return where(it) .. ((kind == "known" and it.whole == true) and M.WHOLE_NOTE or "")
end

---The last output lines of a step compared as a whole, under its line: what it said is what the comparison did not
---look at.
---@param out string[]
---@param it table
local function add_tail(out, it)
  if it.whole == true and type(it.tail) == "table" then
    for _, line in ipairs(it.tail) do
      out[#out + 1] = "        | " .. tostring(line):gsub("%c", " "):sub(1, 200)
    end
  end
end

---In the agent report, so many known or fixed items are named one per line; the rest is counted per step.
M.AGENT_LISTED = 5

---The first line of one commit's report.
---@param r table
---@return string
function M.headline(r)
  local short = r.sha:sub(1, 7)
  -- `CLEAN quick`: what the diff reaches was green, not the whole suite
  local v = r.verdict:upper() .. (r.quick and " quick" or r.before_land and " before-land" or "")
  local tail = ("exit %d"):format(r.exit)
  if
    r.verdict == "regression"
    or r.verdict == "known-red"
    or r.verdict == "unclassified"
    or r.verdict == "flaky"
  then
    local by = {}
    for _, g in ipairs(baseline.by_step(r.new)) do
      by[#by + 1] = ("%s %d"):format(g.step, g.n)
    end
    local flaky = #(r.flaky or {}) > 0 and (", %d flaky"):format(#r.flaky) or ""
    local notes = {}
    local changed, whole = changed_count(r.known), whole_count(r.known)
    if changed > 0 then
      notes[#notes + 1] = ("%d with another failure"):format(changed)
    end
    if whole > 0 then
      notes[#notes + 1] = ("%d compared as a whole"):format(whole)
    end
    return ("ci commit %s %s %d new, %d known%s, %d fixed%s%s%s %s"):format(
      short,
      v,
      #r.new,
      #r.known,
      #notes > 0 and (" (" .. table.concat(notes, ", ") .. ")") or "",
      #r.fixed,
      flaky,
      #by > 0 and (" (" .. table.concat(by, ", ") .. ")") or "",
      r.exact and "" or " (inexact: a list was cut)",
      tail
    )
  elseif r.verdict == "superseded" then
    local by_sha = tostring(r.superseded_by or "?")
    if r.superseded_verified == false then
      -- the cover is a promise: the later run may end without a verdict (killed, reboot, infra, queue timeout)
      return (
        "ci commit %s %s by %s (unverified), not run (%s has no verdict yet; if it ends without one, "
        .. "`ci commit %s --no-supersede` checks this one) %s"
      ):format(short, v, by_sha, by_sha, short, tail)
    end
    return ("ci commit %s %s by %s, not run (the later commit's verdict covers it; --no-supersede checks it) %s"):format(
      short,
      v,
      by_sha,
      tail
    )
  elseif r.verdict == "docs-only" or r.verdict == "empty" then
    return ("ci commit %s %s %d files, not run %s"):format(short, v, #(r.changed_files or {}), tail)
  elseif r.verdict == "clean" and r.before_land then
    local kept = #(r.kept_steps or {})
    return ("ci commit %s %s %d steps%s%s %s"):format(
      short,
      v,
      #r.steps_head + kept,
      kept > 0 and (", %d of them kept"):format(kept) or "",
      #r.missing_steps > 0 and (", %d not checked here"):format(#r.missing_steps) or "",
      tail
    )
  elseif r.verdict == "clean" or r.verdict == "nothing-affected" then
    local n = #(r.steps_head or {})
    return ("ci commit %s %s %s %d steps%s%s %s"):format(
      short,
      v,
      tostring(r.profile ~= vim.NIL and r.profile or "?"),
      n,
      r.verdict == "nothing-affected" and ", the suite reached no spec file" or "",
      r.reused and " (kept result)" or "",
      tail
    )
  end
  return ("ci commit %s %s %s %s"):format(
    short,
    v,
    tostring(r.problems[1] or ""):gsub("\n", " "),
    tail
  )
end

---The report of one commit.
---@param r table
---@param agent boolean
---@return string[]
function M.lines(r, agent)
  local out = { M.headline(r) }
  if r.reused and r.verdict ~= "clean" then
    out[#out + 1] = "  (kept result; --force runs it again)"
  end
  for _, it in ipairs(r.new or {}) do
    out[#out + 1] = "  new   " .. where(it)
    add_tail(out, it)
  end
  for _, it in ipairs(r.flaky or {}) do
    out[#out + 1] = "  flaky " .. where(it) .. " (green when run again)"
  end
  if agent then
    -- the first few by name (which suite, which line), the rest counted per step
    for _, kind in ipairs({ "known", "fixed" }) do
      local items = r[kind] or {}
      for i = 1, math.min(#items, M.AGENT_LISTED) do
        out[#out + 1] = ("  %-5s %s"):format(kind, listed(kind, items[i]))
        if kind == "known" then
          add_tail(out, items[i])
        end
      end
      for _, g in ipairs(baseline.by_step(vim.list_slice(items, M.AGENT_LISTED + 1))) do
        out[#out + 1] = ("  %-5s %s: %d more%s"):format(
          kind,
          g.step,
          g.n,
          kind == "known" and " (red at the base too)" or ""
        )
      end
    end
  else
    for _, it in ipairs(r.known or {}) do
      out[#out + 1] = "  known " .. listed("known", it)
      add_tail(out, it)
    end
    for _, it in ipairs(r.fixed or {}) do
      out[#out + 1] = "  fixed " .. where(it)
    end
  end
  for i, p in ipairs(r.problems or {}) do
    if not (i == 1 and (r.verdict == "error" or r.verdict == "infra")) then
      out[#out + 1] = "  note  " .. tostring(p):gsub("\n", " | ")
    end
  end
  for _, s in ipairs(r.snapshots or {}) do
    out[#out + 1] = "  kept  " .. s
  end
  if #(r.new or {}) > 0 or r.verdict == "unclassified" then
    out[#out + 1] = "  rerun " .. r.rerun
  end
  return out
end

---The system this process runs on, the only one its verdicts speak for.
---@return "windows"|"macos"|"linux"
function M.system()
  local platform = require("testing.platform")
  return platform.is_windows() and "windows" or platform.is_macos() and "macos" or "linux"
end

---Verdicts that come from a run, so a green one could be read as more than it is.
local RAN = {
  clean = true,
  ["nothing-affected"] = true,
  ["known-red"] = true,
  flaky = true,
  regression = true,
  unclassified = true,
}

---The line that says what the verdicts above it do not cover: a commit can be clean here and red in the CI of
---another system. Nil when nothing ran.
---@param results table[]
---@return string|nil
function M.system_note(results)
  for _, r in ipairs(results) do
    if RAN[r.verdict] then
      return ("checked on %s only; the other systems: `testing ci remote` after the push"):format(
        M.system()
      )
    end
  end
  return nil
end

---Helpers a spec reaches (not an API).
M.internal = { range_shas = range_shas, memory_path = memory_path }

---The non-merge commits of HEAD newer than `since`, oldest first.
---@param root string
---@param since string
---@return string[]|nil shas
---@return string|nil problem
local function since_shas(root, since)
  local code, out, err =
    git({ "log", "--no-merges", "--reverse", "--format=%H", "--since=" .. since }, root)
  if code ~= 0 then
    return nil, ("--since=%s: %s"):format(since, vim.trim(err))
  end
  return vim.split(out, "\n", { trimempty = true })
end

---What one repository of a call is checked for: its top level, the trust, the commits and the trust of the
---`.testing.lua` each commit carries. A repository that cannot be checked gets a `problem`; the others go on.
---@param dir string A directory of the repository.
---@param args Testing.Ci.Commit.Args
---@return { dir: string, root?: string, shas: string[], problem?: string, untrusted?: boolean }
local function plan_repo(dir, args)
  local entry = { dir = dir, shas = {} }
  local code, top = git({ "rev-parse", "--show-toplevel" }, dir)
  if vim.fn.isdirectory(dir) ~= 1 or code ~= 0 then
    entry.problem = ("%s is not a git repository"):format(dir)
    return entry
  end
  local root = testing_paths.norm(vim.trim(top))
  entry.root = root
  local refused = require("testing.trust").check(root)
  if refused then
    entry.problem, entry.untrusted = refused, true
    return entry
  end
  local shas, problem
  if args.range then
    shas, problem = range_shas(root, args.range)
  elseif args.since then
    shas, problem = since_shas(root, args.since)
  else
    shas = {}
    for _, rev in ipairs(args.revs) do
      local sha
      sha, problem = snapshot.resolve(root, rev)
      if not sha then
        shas = nil
        break
      end
      shas[#shas + 1] = sha
    end
  end
  if not shas then
    entry.problem = problem
    return entry
  end
  if #shas == 0 and not args.since then
    entry.problem = "the range names no commit"
    return entry
  end
  if #shas > M.MAX_COMMITS then
    -- the call is refused for the count; no need to ask git for the `.testing.lua` of every one of them first
    entry.shas = shas
    return entry
  end
  -- trusted through the store, the root is trusted for one `.testing.lua`: the one a commit carries is what runs
  for _, sha in ipairs(shas) do
    local refusal = require("testing.trust").check_commit_file(root, M.testing_lua_at(root, sha))
    if refusal then
      entry.problem, entry.untrusted = ("%s: %s"):format(sha:sub(1, 12), refusal), true
      return entry
    end
  end
  entry.shas = shas
  return entry
end

---Why no check should start for lack of memory (`testing.ci.memory`), nil when there is enough. A full suite starts
---many child editors; on a machine short of memory they died with `E41` and `not enough memory`, and the check ended
---INFRA with those lines and no word of the cause (OHANA, 2026-12-12).
---@return string|nil
function M.memory_problem()
  local ok, why = pcall(require("testing.ci.memory").problem)
  return ok and why or nil
end

---A check that did not finish (INFRA, ERROR) and whose output says it ran out of memory names that as its first
---problem (the headline), before the raw lines of the child editors.
---@param r table A result of `check` (`memory_tail`: what the run said last, when it is not in `problems`; removed)
function M.name_memory_cause(r)
  local tail = r.memory_tail
  r.memory_tail = nil
  -- only a run that did not finish: the findings of a red one are its specs' own words (a spec about memory, such as
  -- ci_memory_spec, says "out of memory" in its name), never a sign that the run itself ran short
  if r.verdict ~= "infra" and r.verdict ~= "error" then
    return
  end
  local texts = {}
  for _, p in ipairs(r.problems or {}) do
    texts[#texts + 1] = tostring(p)
  end
  if tail then
    texts[#texts + 1] = tail
  end
  local memory = require("testing.ci.memory")
  -- the check before the start (`memory_problem`) or an earlier call named it already
  local first = texts[1] or ""
  if
    first:find(memory.PROBLEM_PREFIX, 1, true) == 1
    or first:find(memory.CAUSE_PREFIX, 1, true) == 1
  then
    return
  end
  local ok, cause = pcall(memory.cause, texts)
  if ok and cause then
    r.problems = r.problems or {}
    table.insert(r.problems, 1, cause)
  end
end

---A check without a verdict (INFRA, ERROR) always names a reason: when its first problem is missing, blank or the
---`tostring` of a nil, the step that failed is named instead (`INFRA nil exit 3`, 2026-12-16).
---@param r table A result of `check` (`stage`: what was being done when it ended; removed)
function M.ensure_reason(r)
  local stage = r.stage
  r.stage = nil
  if r.verdict ~= "infra" and r.verdict ~= "error" then
    return
  end
  local said = {}
  for _, p in ipairs(r.problems or {}) do
    local text = vim.trim(tostring(p))
    if text ~= "" and text ~= "nil" then
      said[#said + 1] = p
    end
  end
  if #said == 0 then
    said[1] = ("no reason was given; it failed at: %s"):format(
      stage or "a step the check did not name"
    )
  end
  r.problems = said
end

---Check the commits of one repository.
---@param root string
---@param shas string[]
---@param args Testing.Ci.Commit.Args
---@param say fun(line: string)
---@return table[] results
local function check_shas(root, shas, args, say)
  pcall(snapshot.sweep, root, { state_dir = args.state_dir })
  -- a full disk below the snapshots ended checks inside rustc or the linker (os error 112, 2026-12-08): said first
  local ok_s, space = pcall(snapshot.space_problem, { state_dir = args.state_dir })
  space = ok_s and space or nil
  local results = {}
  for _, sha in ipairs(shas) do
    -- memory is asked before every commit: it changes while a range runs, with the runs of other sessions
    local blocked = space or M.memory_problem()
    local ok_c, r = true, { sha = sha, verdict = "infra", problems = { blocked } }
    if not blocked then
      ok_c, r = pcall(M.check, root, sha, args, say)
    end
    if not ok_c then
      r = { sha = sha, verdict = "infra", problems = { "internal error: " .. tostring(r) } }
    end
    M.name_memory_cause(r)
    M.ensure_reason(r)
    r.exit = exit_of(r.verdict)
    r.new, r.known, r.fixed, r.flaky = r.new or {}, r.known or {}, r.fixed or {}, r.flaky or {}
    r.problems = r.problems or {}
    r.rerun = r.rerun or ("testing ci commit %s --force --keep"):format(sha:sub(1, 12))
    if r.exact == nil then
      r.exact = true
    end
    results[#results + 1] = r
  end
  return results
end

local VERDICT_ORDER = {
  "regression",
  "unclassified",
  "error",
  "infra",
  "flaky",
  "known-red",
  "superseded",
  "clean",
  "nothing-affected",
  "docs-only",
  "empty",
}

---The summary line of several commits: how many per verdict, the worst exit.
---@param tally table<string, integer>
---@param n integer
---@param worst integer
---@param repos? integer
---@return string
function M.summary(tally, n, worst, repos)
  local parts = {}
  for _, v in ipairs(VERDICT_ORDER) do
    if tally[v] then
      parts[#parts + 1] = ("%d %s"):format(tally[v], v)
    end
  end
  return ("ci commits %d%s: %s exit %d"):format(
    n,
    repos and (" in %d repositories"):format(repos) or "",
    #parts > 0 and table.concat(parts, ", ") or "none",
    worst
  )
end

---A name per repository that is unique within one call: the directory name, `<parent>/<name>` when two share one,
---the whole path when even that is shared (the name keys the document's `repo` of a commit and its `repos` list).
---@param plans { root?: string, dir: string }[]
---@return string[]
function M.repo_names(plans)
  local paths, names = {}, {}
  for i, plan in ipairs(plans) do
    paths[i] = plan.root or plan.dir
    names[i] = vim.fs.basename(paths[i])
  end
  for _, deeper in ipairs({
    function(path, name)
      return vim.fs.basename(vim.fs.dirname(path)) .. "/" .. name
    end,
    function(path)
      return path
    end,
  }) do
    local count = {}
    for _, name in ipairs(names) do
      count[name] = (count[name] or 0) + 1
    end
    for i, name in ipairs(names) do
      if count[name] > 1 then
        names[i] = deeper(paths[i], vim.fs.basename(paths[i]))
      end
    end
  end
  return names
end

---What is kept about these commits, without running anything: every kept result of `ci commit` (quick and full, any
---base, also those a check in WSL2 brought back) and the proofs of their trees (`ci-proofs/`, from `ci --snapshot`, a
---clean `ci commit` or WSL2). A reader such as ai-desktop's review asks this instead of a run, which would take minutes
---and a turn in the queue. A kept `known-red` or `flaky` of another runner (testing.nvim or lib.nvim changed since)
---is not repeated. The document is `testing-ci-commit/1` with `recall = true`: `commits` holds the kept
---results (`recalled = true`, `system`, `from_wsl`), `unknown` the commits nothing is kept about, `proofs` the trees.
---@param root string
---@param shas string[] Full commit ids.
---@param state_dir string|nil
---@return table doc
function M.recall(root, shas, state_dir)
  local dir = memory_dir(root, state_dir)
  local names = {}
  local ok_dir, iter = pcall(testing_paths.dir, dir)
  if ok_dir then
    for name, kind in iter do
      if kind == "file" and name:match("%.json$") then
        names[#names + 1] = name
      end
    end
  end
  table.sort(names)
  local doc = {
    schema = M.SCHEMA,
    repo = vim.fs.basename(root),
    exit = M.EXIT_OK,
    tally = {},
    time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    recall = true,
    commits = {},
    unknown = {},
    proofs = {},
  }
  local proofs_dir = require("testing.state").dir(root, { state_dir = state_dir }) .. "/ci-proofs"
  for _, sha in ipairs(shas) do
    local found = false
    for _, name in ipairs(names) do
      if name:sub(1, #sha + 1) == sha .. "-" then
        local text = require("lib.nvim.fs.read")(dir .. "/" .. name)
        local okd, r = pcall(vim.json.decode, text or "", { luanil = { object = true } })
        -- "nothing new" about a red commit is only as good as the runner that said so: not repeated from another one
        local stale = okd
          and type(r) == "table"
          and (r.verdict == "known-red" or r.verdict == "flaky")
          and r.runner ~= M.runner_key()
        if okd and type(r) == "table" and r.sha == sha and KEPT[r.verdict] and not stale then
          r.recalled, r.reused, r.snapshots = true, true, {}
          r.system = r.system
            or (r.from_wsl and "linux" or require("testing.ci").internal.this_os())
          doc.commits[#doc.commits + 1] = r
          doc.tally[r.verdict] = (doc.tally[r.verdict] or 0) + 1
          found = true
        end
      end
    end
    local code, tree = git({ "rev-parse", "--verify", "--quiet", sha .. "^{tree}" }, root)
    tree = code == 0 and vim.trim(tree or "") or ""
    local ok_p, piter = pcall(testing_paths.dir, proofs_dir)
    if tree:match("^%x+$") and ok_p then
      local prefix = tree:sub(1, 20) .. "-"
      for name, kind in piter do
        if kind == "file" and name:sub(1, #prefix) == prefix and not name:match("%.red%.json$") then
          local okd, p = pcall(
            vim.json.decode,
            require("lib.nvim.fs.read")(proofs_dir .. "/" .. name) or "",
            { luanil = { object = true } }
          )
          if okd and type(p) == "table" and p.verdict == "green" and p.tree == tree then
            doc.proofs[#doc.proofs + 1] = {
              sha = sha,
              tree = tree,
              profile = p.profile,
              system = p.os,
              from_wsl = p.from_wsl == true,
              time = p.time,
            }
            found = true
          end
        end
      end
    end
    if not found then
      doc.unknown[#doc.unknown + 1] = sha
    end
  end
  return doc
end

---`ci commit <rev>... --recall [--json=<file>]`: one line per kept result and proof, `none` for a commit nothing is
---kept about. Exit 0 (also when nothing is kept: that is an answer), 2 usage, 3 a revision git does not know.
---@param args Testing.Ci.Commit.Args
---@param sv table
---@return integer
function M.main_recall(args, sv)
  local out, err = sv.out, sv.err
  if #args.repos_roots > 0 or args.range or args.since then
    err(
      "testing ci commit --recall: name the commits (<rev>...), not --range, --since or --repos-root"
    )
    return M.EXIT_USAGE
  end
  if #args.revs == 0 then
    err("testing ci commit --recall: name at least one commit")
    return M.EXIT_USAGE
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  local shas = {}
  for _, rev in ipairs(args.revs) do
    local sha, problem = snapshot.resolve(root, rev)
    if not sha then
      err("testing ci commit --recall: " .. tostring(problem))
      return M.EXIT_INFRA
    end
    shas[#shas + 1] = sha
  end
  local doc = M.recall(root, shas, args.state_dir)
  for _, r in ipairs(doc.commits) do
    local tags = { "kept" }
    if r.quick then
      tags[#tags + 1] = "quick"
    end
    if r.from_wsl then
      tags[#tags + 1] = "wsl"
    end
    tags[#tags + 1] = r.system
    out(
      ("ci commit %s %s (%s)"):format(r.sha:sub(1, 7), r.verdict:upper(), table.concat(tags, ", "))
    )
  end
  for _, p in ipairs(doc.proofs) do
    out(
      ("ci commit %s proof: tree %s green in profile %s on %s%s"):format(
        p.sha:sub(1, 7),
        p.tree:sub(1, 8),
        tostring(p.profile),
        tostring(p.system),
        p.from_wsl and " (from WSL2)" or ""
      )
    )
  end
  for _, sha in ipairs(doc.unknown) do
    out(("ci commit %s none (nothing kept; not checked)"):format(sha:sub(1, 7)))
  end
  if args.json then
    write_json(args.json, doc, out)
  end
  return M.EXIT_OK
end

---Keep what a check in WSL2 brought back as kept results on this side, for `--recall` (marked `from_wsl`,
---`system = "linux"`; a reuse check never takes them: their name is not a memory key of this side).
---@param root string
---@param state_dir string|nil
---@param commits table[]
---@return integer kept
---@return string|nil why Why one could not be written (the last one).
function M.keep_wsl_results(root, state_dir, commits)
  local kept, why = 0, nil
  for _, r in ipairs(commits or {}) do
    if type(r) == "table" and type(r.sha) == "string" and KEPT[r.verdict] and not r.reused then
      local copy = vim.deepcopy(r)
      copy.from_wsl, copy.system, copy.snapshots = true, "linux", {}
      local key = require("testing.cache.hash").sha256(table.concat({
        tostring(r.base),
        tostring(r.profile),
        r.quick and "quick" or "-",
      }, "\n"))
      local path = ("%s/%s-wsl%s.json"):format(memory_dir(root, state_dir), r.sha, key:sub(1, 11))
      local ok, werr = require("lib.nvim.fs.write.atomic")(
        path,
        require("lib.nvim.json.canonical").encode(copy) .. "\n",
        { mkdirp = true }
      )
      if ok then
        kept = kept + 1
      else
        why = tostring(werr)
      end
      if type(r.base) == "string" and exit_of(r.verdict) == M.EXIT_OK then
        -- the quick steps of a check in WSL2 count for `ci land` too (the hosted CI runs them on Linux)
        local before_land = require("testing.ci.before_land")
        local tree = before_land.tree_of(root, r.sha)
        if tree then
          before_land.keep(state_dir, tree, r.base, r.steps_head)
        end
      end
    end
  end
  return kept, why
end

---Keep the clean, whole runs a check in WSL2 brought back as proofs on this side, marked `from_wsl`: the proof of the
---commit's tree (`testing.ci.snapshot_run.keep`, which `ci --snapshot` and the pre-push hook ask), and for the commit
---that is HEAD the documents `ci verify` reads. They count only for a profile without a Windows-specific step
---(`snapshot_run.wsl_can_prove`, asked of the checkout's pipeline as `ci verify` and the hook ask it); decided
---2026-11-21. For any other profile nothing is kept: the proof would be refused when read, and the line that said it
---was kept "for ci verify, the pre-push hook" promised a proof there was not (wkd's `browser`, 2026-12-08); such a run
---is returned in `refused` with the reason. A quick run proves nothing and is not kept.
---@param root string
---@param state_dir string|nil
---@param commits table[] The `commits` of the `testing-ci-commit/1` document from WSL2.
---@param head_sha string|nil The full id of HEAD here.
---@return integer kept
---@return { sha: string, profile: string|nil, why: string }[] refused
function M.keep_wsl_proofs(root, state_dir, commits, head_sha)
  local snapshot_run = require("testing.ci.snapshot_run")
  local kept, refused = 0, {}
  local pipeline
  for _, r in ipairs(commits or {}) do
    if r.verdict == "clean" and not r.quick and not r.reused and type(r.head) == "table" then
      local doc = vim.deepcopy(r.head)
      doc.from_wsl = true
      doc.snapshot = true
      local profile = type(doc.profile) == "string" and doc.profile or r.profile
      if pipeline == nil then
        pipeline = require("testing.ci.schema").load(root) or false
      end
      local why = snapshot_run.wsl_cannot_prove(pipeline or nil, profile)
      if why then
        refused[#refused + 1] = { sha = r.sha, profile = profile, why = why }
      elseif snapshot_run.keep(root, state_dir, doc) then
        kept = kept + 1
        if head_sha and r.sha == head_sha then
          pcall(require("testing.ci").write_proof, doc, root, nil, state_dir)
        end
      end
    end
  end
  return kept, refused
end

---What `--wsl` says about the proofs it kept here (`keep_wsl_proofs`): how many, and per clean run that proves nothing
---on Windows, why.
---@param kept integer
---@param refused { sha: string, profile: string|nil, why: string }[]
---@param place? string Where the run was (default `WSL2`).
---@return string[]
function M.wsl_proof_lines(kept, refused, place)
  place = place or "WSL2"
  local lines = {}
  if kept > 0 then
    lines[1] = ("ci commit: %d proof(s) from %s kept here (ci verify, the pre-push hook)"):format(
      kept,
      place
    )
  end
  for _, x in ipairs(refused or {}) do
    lines[#lines + 1] = ("ci commit: no proof from %s kept for %s (profile %s): %s, so ci verify and the pre-push hook need a run on Windows"):format(
      place,
      tostring(x.sha):sub(1, 7),
      tostring(x.profile),
      x.why
    )
  end
  return lines
end

---Replaced by a spec: is this Windows, and is `wsl.exe` there?
---@return boolean windows
---@return boolean wsl
M.wsl_probe = function()
  local windows = require("testing.platform").is_windows()
  return windows,
    windows and vim.fn.executable(require("testing.start_argv")({ "wsl.exe" })[1]) == 1
end

---The environment `choose_wsl` asks, with `CI`: the entry (`scripts/testing.lua`) hands `CI` down in the environment of
---the workspace trust (`sv.trust.env`), not in `sv.env`.
---@param sv table
---@return table<string, string>
function M.wsl_env(sv)
  local trust_env = type(sv.trust) == "table" and type(sv.trust.env) == "table" and sv.trust.env
    or {}
  local env = type(sv.env) == "table" and sv.env or {}
  return { CI = trust_env.CI or env.CI }
end

---Where a check runs. `--wsl` / `--no-wsl` decide when given. Without either, a `--quick` check of one repository goes
---to WSL2 on Windows where there is one and no CI service runs it: quick checks each commit at once (rule CI-01), and
---measured 2026-11-12 to 11-20 they ran almost only on Windows (725 against 1 in WSL), median 170 s, where WSL2 takes
---about a tenth.
---@param args Testing.Ci.Commit.Args
---@param env? table<string, string> The environment (`sv.env`).
---@return boolean wsl
---@return string|nil note A line to print: why a quick check stays on Windows.
function M.choose_wsl(args, env)
  if args.wsl ~= nil then
    return args.wsl
  end
  if not args.quick or #(args.repos_roots or {}) > 0 then
    return false
  end
  if env and env.CI and env.CI ~= "" then
    return false
  end
  if require("testing.machine").is_workstation() then
    return false, "ci commit --quick: on the workstation the check runs on Windows, never in WSL2"
  end
  local windows, wsl = M.wsl_probe()
  if not windows then
    return false
  end
  if not wsl then
    return false, "ci commit --quick: no WSL2 here (wsl.exe), the check runs on Windows"
  end
  -- what the steps start must be there: without it every Rust or C++ app ended INFRA in WSL2 with no verdict
  -- (`step fmt needs cargo`, 2026-12-07), and a WSL2 whose only distribution does not start ended every check so
  local tools = M.wsl_tools(args.root or ".", args.profile)
  local missing, broken = M.wsl_missing(tools)
  if broken then
    return false,
      ("ci commit --quick: WSL2 does not start (%s), the check runs on Windows"):format(broken)
  end
  if missing and #missing > 0 then
    return false,
      ("ci commit --quick: WSL2 lacks %s (what the steps start), the check runs on Windows; scripts/wsl-tools.sh installs the pipeline's tools"):format(
        table.concat(missing, ", ")
      )
  end
  return true
end

---@param set table<string, boolean> Filled.
---@param pipeline table
---@param profile string|nil
local function add_tools(set, pipeline, profile)
  local profiles = type(pipeline.profiles) == "table" and pipeline.profiles or {}
  local steps = type(pipeline.steps) == "table" and pipeline.steps or {}
  local names = profiles[profile or pipeline.default or ""]
  for _, name in ipairs(type(names) == "table" and names or {}) do
    local step = steps[name]
    if type(step) == "table" and not (step.os and not step.os.linux) and not step.inprocess then
      for _, t in ipairs(type(step.needs) == "table" and step.needs or {}) do
        set[t] = true
      end
      local first = type(step.argv) == "table" and step.argv[1]
      if type(first) == "string" then
        if first:match("%.sh$") then
          set.bash = true
        elseif not first:find("[/\\$]") and not first:match("%.ps1$") then
          set[(first
            :gsub("%.[Cc][Mm][Dd]$", "")
            :gsub("%.[Ee][Xx][Ee]$", "")
            :gsub("%.[Bb][Aa][Tt]$", ""))] =
            true
        end
      end
    end
  end
end

---The programs a check in WSL2 starts: nvim and git, and per step of the profile that runs on Linux its `needs` and
---the program of its `run` (a bare name; `pnpm.cmd` as `pnpm`, a `.sh` script as `bash`). Each once, sorted. With
---`shas` the pipeline each of these commits carries is asked, else that of the checkout; one that does not load gives nvim
---and git.
---@param root string
---@param profile string|nil The profile asked for, else the pipeline's default.
---@param shas? string[]
---@return string[]
function M.wsl_tools(root, profile, shas)
  local set = { nvim = true, git = true }
  if shas then
    for _, sha in ipairs(shas) do
      local ok, at = pcall(M.pipeline_at, root, sha)
      add_tools(set, ok and at or {}, profile)
    end
  else
    local ok, loaded = pcall(require("testing.ci.schema").load, root)
    add_tools(set, ok and type(loaded) == "table" and loaded or {}, profile)
  end
  local list = vim.tbl_keys(set)
  table.sort(list)
  return list
end
---Replaced by a spec: which of `tools` WSL2 lacks (on the PATH a check there gets, `~/.local/bin` first). A tool found
---only below `/mnt/` is the Windows one (pnpm's shim in `AppData`), which would start Windows programs on Linux paths,
---and counts as missing. The second value is set when WSL2 does not start or does not answer within 30 s.
---@param tools string[]
---@return string[]|nil missing
---@return string|nil broken
M.wsl_missing = function(tools)
  local quoted = {}
  for _, t in ipairs(tools) do
    quoted[#quoted + 1] = "'" .. t:gsub("'", "'\\''") .. "'"
  end
  local script = table.concat({
    'export PATH="$HOME/.local/bin:$PATH"',
    "for t in " .. table.concat(quoted, " ") .. "; do",
    '  p="$(command -v "$t" 2>/dev/null)"',
    '  case "$p" in ""|/mnt/*) echo "missing $t";; esac',
    "done",
    "echo testing-wsl-ready",
  }, "\n") .. "\n"
  local ok, res = pcall(function()
    return require("testing.start")(
      { "wsl.exe", "-e", "bash", "-s" },
      { text = true, stdin = script }
    ):wait(30000)
  end)
  local stdout = ok and res and res.stdout or ""
  if not stdout:find("testing-wsl-ready", 1, true) then
    -- wsl.exe writes its own errors in UTF-16 (the NULs go), on stdout or stderr
    local why = ok and res and vim.trim(((res.stderr or "") .. " " .. stdout):gsub("%z", ""))
      or tostring(res)
    why = why:gsub("%s+", " "):sub(1, 200)
    return nil,
      ("exit %s%s"):format(tostring(ok and res and res.code), why ~= "" and (": " .. why) or "")
  end
  local missing = {}
  for t in stdout:gmatch("missing ([^\n]+)") do
    missing[#missing + 1] = vim.trim(t)
  end
  return missing
end

---The arguments of a check with `--since` (both spellings) replaced by the commits it names here: what is sent to a
---machine is what the arguments name, and a time names nothing.
---@param argv string[]
---@param shas string[]
---@return string[]
function M.since_as_ids(argv, shas)
  local out = vim.deepcopy(shas)
  local i, rest = 1, false
  while i <= #argv do
    local a = argv[i]
    rest = rest or a == "--"
    if not rest and a == "--since" then
      i = i + 1
    elseif rest or not vim.startswith(a, "--since=") then
      out[#out + 1] = a
    end
    i = i + 1
  end
  return out
end

---`ci commit ... --wsl`: the same check in WSL2 (`testing.ci.wsl`), the report printed here as without it.
---@param argv string[] The arguments as given.
---@param args Testing.Ci.Commit.Args
---@param sv table
---@param machine? table A machine of the list (`testing.machines`): the same check there over SSH (`testing.ci.worker`).
---@return integer
function M.main_wsl(argv, args, sv, machine)
  local out, err = sv.out, sv.err
  local target = machine and "--on=" .. machine.id or "--wsl"
  local place = machine and ("machine " .. machine.id) or "WSL2"
  if #args.repos_roots > 0 then
    err(("testing ci commit: %s checks one repository (not with --repos-root)"):format(target))
    return M.EXIT_USAGE
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  -- the workspace trust, as without --wsl (`plan_repo`: the root and the `.testing.lua` each commit carries): the
  -- mirror runs with TESTING_TRUST=1, and WSL2 is no boundary (it sees /mnt/c), so this side decides before it. A
  -- revision or range that names nothing goes on as before: the run in WSL2 refuses it before anything runs
  local plan = plan_repo(root, args)
  if plan.untrusted then
    err("testing ci commit: " .. plan.problem)
    local agent0 = args.agent
    if agent0 == nil then
      agent0 = require("testing.report.agent").choose(nil, sv.env) == "agent"
    end
    if agent0 then
      out(("ci commit ERROR %s exit %d"):format(plan.problem, M.EXIT_USAGE))
    end
    return M.EXIT_USAGE
  end
  -- `--wsl` as given: a step without its tool ended INFRA in there, after the mirrors were brought up to date (pult,
  -- `step fmt needs cargo`, 2026-12-16). Asked first, it ends here and names them; it never moves to Windows by itself.
  -- (`--quick` without `--wsl` asked in `choose_wsl`.) No answer is not a missing tool: a WSL2 that is slow under load
  -- goes on, and one that does not start is reported by the run. Nor is it asked for commits that start nothing there:
  -- documentation only stays DOCS-ONLY without cargo
  local starts = not machine and args.wsl and M.starts_in_wsl(root, plan.shas or {}, args) or {}
  if #starts > 0 then
    local missing = M.wsl_missing(M.wsl_tools(root, args.profile, starts))
    if missing and #missing > 0 then
      local msg = ("WSL2 lacks %s (what the steps start), nothing ran; scripts/wsl-tools.sh installs the pipeline's tools, without --wsl the check runs on Windows"):format(
        table.concat(missing, ", ")
      )
      err(("testing ci commit %s: %s"):format(target, msg))
      local agent0 = args.agent
      if agent0 == nil then
        agent0 = require("testing.report.agent").choose(nil, sv.env) == "agent"
      end
      if agent0 then
        out(("ci commit INFRA %s: %s exit %d"):format(target, msg, M.EXIT_INFRA))
      end
      return M.EXIT_INFRA
    end
  end
  -- what goes to the inner `ci commit`: everything but the options of this side
  -- Options of this side, in both spellings (`--state-dir <dir>` and `--state-dir=<dir>`): their values are Windows
  -- paths (scripts/test.sh hands down its real state folder, and a cache folder for `--cached`), WSL keeps its own.
  local OWN_VALUED = { root = true, json = true, ["state-dir"] = true, on = true }
  local inner, passthrough, skip_next = {}, false, false
  for _, a in ipairs(argv) do
    if skip_next then
      skip_next = false
    else
      if a == "--" then
        passthrough = true
      end
      local name, has_value = a:match("^%-%-([%w%-]+)(=?)")
      local valued = passthrough and name == "cache-dir" or not passthrough and OWN_VALUED[name]
      local flag = not passthrough
        and (a == "--wsl" or a == "--no-wsl" or a == "--agent" or a == "--no-agent")
      if valued then
        skip_next = has_value == ""
      elseif not flag then
        inner[#inner + 1] = a
      end
    end
  end
  -- Revisions as commit ids: in the mirror `HEAD`, a branch name or `@{upstream}` would name the mirror's own refs
  -- (an old clone, no upstream), not the Windows checkout's. Unknown ones stay as given: the run in WSL reports them.
  local function sha_of(rev)
    local code, sha = git({
      "rev-parse",
      "--verify",
      "--quiet",
      (rev == "" and "HEAD" or snapshot.unbrace(root, rev)) .. "^{commit}",
    }, root)
    return code == 0 and vim.trim(sha) or rev
  end
  local function range_of(r)
    local a, dots, b = r:match("^(.-)(%.%.%.?)(.*)$")
    return a and (sha_of(a) .. dots .. sha_of(b)) or sha_of(r)
  end
  local REV_VALUED = { base = sha_of, range = range_of }
  local i = 1
  while i <= #inner and inner[i] ~= "--" do
    local a = inner[i]
    local name, eq, value = a:match("^%-%-([%w%-]+)(=?)(.*)$")
    if name and REV_VALUED[name] and eq == "=" then
      inner[i] = ("--%s=%s"):format(name, REV_VALUED[name](value))
    elseif name and VALUED[name] and eq == "" then
      i = i + 1
      if REV_VALUED[name] and inner[i] then
        inner[i] = REV_VALUED[name](inner[i])
      end
    elseif not name then
      inner[i] = sha_of(a)
    end
    i = i + 1
  end
  if machine and args.since then
    inner = M.since_as_ids(inner, plan.shas)
  end
  local dirs = M.dep_dirs(root)
  if not dirs["lib.nvim"] then
    err(("testing ci commit %s: lib.nvim was not found"):format(target))
    return M.EXIT_INFRA
  end
  -- No turn in the queue: a check in WSL takes about a minute and must not wait behind a Windows run of ten (the
  -- queue is for the slow runs that make each other flaky). The Windows side writes the metrics line.
  if machine then
    out(
      ("ci commit: on machine %s (mirror ~/%s)"):format(
        machine.id,
        require("testing.ci.worker").MIRROR
      )
    )
  else
    out(("ci commit: in WSL2 (mirror ~/%s)"):format(require("testing.ci.wsl").MIRROR))
  end
  local started = vim.uv.hrtime()
  local doc, problem, lock_ms, info
  if machine then
    doc, problem, lock_ms = require("testing.ci.worker").run(machine, root, inner, dirs, {
      say = out,
      getenv = sv.getenv,
      revs = plan.shas,
    })
  else
    doc, problem, lock_ms, info = require("testing.ci.wsl").run(root, inner, dirs)
  end
  local total_s = (vim.uv.hrtime() - started) / 1e9
  local agent = args.agent
  if agent == nil then
    agent = require("testing.report.agent").choose(nil, sv.env) == "agent"
  end
  if not doc then
    -- no document is no verdict: said as one (INFRA, exit 3), as a check without --wsl says its own failure, so a
    -- caller that reads the first verdict line does not take the waiting lines before it for a result
    local msg = tostring(problem):gsub("%s*\n%s*", " ")
    err(("testing ci commit %s: %s"):format(target, msg))
    if agent then
      out(("ci commit INFRA %s: %s exit %d"):format(target, msg, M.EXIT_INFRA))
    end
    return M.EXIT_INFRA
  end
  local commits = type(doc.commits) == "table" and doc.commits or {}
  for _, r in ipairs(commits) do
    for _, line in ipairs(M.lines(r, agent)) do
      out(line)
    end
    if not r.reused then
      require("testing.metrics").record((sv --[[@as table]]).metrics, {
        kind = r.quick and "ci-commit-quick" or "ci-commit",
        repo = require("testing.metrics").repo_name(root),
        sha = r.sha,
        os = machine and "linux" or "wsl",
        machine = machine and machine.id or nil,
        duration_s = (vim.uv.hrtime() - started) / 1e9 / math.max(1, #commits),
        -- the wait for the mirror lock in WSL (part of the duration): no turn in the queue, so `wait_ms` stays empty
        lock_wait_s = lock_ms and lock_ms / 1000 / math.max(1, #commits) or nil,
        verdict = r.verdict,
        profile = type(r.profile) == "string" and r.profile or nil,
        steps = M.step_seconds(r.head),
        files = require("testing.metrics").files_of(type(r.head) == "table" and r.head.steps),
      })
    end
  end
  -- a clean, whole run in WSL2 is the proof here too (for a profile without a Windows-specific step)
  local _, head_out = git({ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, root)
  local wsl_kept, wsl_refused =
    M.keep_wsl_proofs(root, args.state_dir, commits, vim.trim(head_out or ""))
  -- every result, for `--recall` (ai-desktop's review asks it per commit)
  local okk, kept_or_err, unkept = pcall(M.keep_wsl_results, root, args.state_dir, commits)
  if not okk or unkept then
    out(
      ("ci commit: a result is not kept for --recall (%s)"):format(
        tostring(okk and unkept or kept_or_err)
      )
    )
  end
  for _, line in ipairs(M.wsl_proof_lines(wsl_kept, wsl_refused, machine and place or nil)) do
    out(line)
  end
  if info and info.sync then
    out(
      ("ci commit: in WSL2 %d s waiting for the lock, %d s mirror sync (%d mirrors), %d s check"):format(
        (lock_ms or 0) / 1000,
        info.sync.seconds,
        info.sync.mirrors,
        math.max(0, total_s - (lock_ms or 0) / 1000 - info.sync.seconds)
      )
    )
  end
  if info and #info.undeclared > 0 then
    -- the run found nothing in their place (`testing.ci.wsl`), so a build may have left something out without failing
    out(
      ("ci commit WARNING undeclared read: this run read %s below REPOS_DIR and found nothing there. "):format(
        table.concat(info.undeclared, ", ")
      ) .. "Name what it needs in `ci.reads` of .testing.lua (docs/CI.md)"
    )
  end
  out(
    ("ran in %s: what is Windows-specific is checked by the windows leg of the hosted CI"):format(
      place
    )
  )
  if args.json then
    write_json(args.json, doc, out)
  end
  return type(doc.exit) == "number" and doc.exit or M.EXIT_INFRA
end

---The dependencies the commit declares (and testing.nvim, lib.nvim), as the paths of their checkouts here.
---@param root string
---@return table<string, string> name -> checkout
function M.dep_dirs(root)
  local deps_mod = require("testing.deps")
  local dirs = {}
  for _, name in ipairs(M.dep_names(root)) do
    local found = deps_mod.resolve(name, root)
    if found and found.dir then
      dirs[name] = found.dir
    end
  end
  dirs["testing.nvim"] = dirs["testing.nvim"] or M.own_dir()
  return dirs
end

---`ci commit ... --on=<machine|pool|auto>`: the machine from the list, then the same run as `--wsl`, over SSH.
---`pool` is the first free machine that fits, `auto` that or, where there is none, WSL2 (or the plain run).
---@param argv string[] The arguments as given.
---@param args Testing.Ci.Commit.Args
---@param sv table
---@return integer|nil code nil: carry on as without `--on` (`auto` found nothing).
function M.main_on(argv, args, sv)
  local machines = require("testing.machines")
  local worker = require("testing.ci.worker")
  local list, problems = machines.load(machines.list_path(sv.getenv))
  for _, p in ipairs(problems) do
    sv.err("testing ci commit: machines: " .. p)
  end
  local function fail(code, msg)
    sv.err("testing ci commit: --on=" .. args.on .. ": " .. msg)
    if args.agent ~= false and require("testing.report.agent").choose(nil, sv.env) == "agent" then
      sv.out(
        ("ci commit %s --on=%s: %s exit %d"):format(
          code == M.EXIT_USAGE and "ERROR" or "INFRA",
          args.on,
          msg,
          code
        )
      )
    end
    return code
  end
  if require("testing.machine").narrow(sv.getenv) then
    return fail(M.EXIT_USAGE, "not on the workstation")
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  local why = worker.windows_only(root, args.profile)
  local machine
  if args.on == "pool" or args.on == "auto" then
    local chosen, state
    if not why then
      -- exactly the repositories the run will send (the dependencies and what the repository reads), so that the machine
      -- picked is one `run` does not refuse for its allow list
      local names = worker.names(root, M.dep_dirs(root))
      local answers = machines.ask(list, { timeout_s = machines.TIMEOUT_S, getenv = sv.getenv })
      chosen, state = machines.pick(list, answers, { names = names })
      if chosen and args.on == "auto" then
        -- `auto` never ends in INFRA for a machine that cannot be reached: it goes to WSL2 (nothing has started yet)
        local up, problem = machines.reach(chosen, { say = sv.out, getenv = sv.getenv })
        if not up then
          chosen, state = nil, tostring(problem)
        end
      end
    else
      state = "the profile has a step that runs on Windows only (" .. why .. ")"
    end
    if chosen then
      sv.out(("ci commit: --on=%s: machine %s (%s)"):format(args.on, chosen.id, state))
      machine = chosen
    elseif args.on == "pool" then
      return fail(M.EXIT_INFRA, "no machine to take it: " .. state)
    else
      sv.out(
        ("ci commit: --on=auto: no machine (%s): the check runs where it would without --on"):format(
          state
        )
      )
      args.on = nil
      local windows, wsl = M.wsl_probe()
      if windows and wsl and not why then
        return M.main_wsl(argv, args, sv)
      end
      return nil
    end
  else
    machine = machines.find(list, args.on)
    if not machine then
      return fail(M.EXIT_USAGE, "no such machine in the list (testing machines)")
    end
    if machine.kind ~= "ssh" then
      return fail(
        M.EXIT_USAGE,
        machine.kind == "wsl" and "use --wsl for WSL2" or "this machine is the one you are on"
      )
    end
    if why then
      return fail(M.EXIT_USAGE, "the profile has a step that runs on Windows only (" .. why .. ")")
    end
  end
  return M.main_wsl(argv, args, sv, machine)
end

---`testing ci commit ...`.
---@param argv string[] The arguments after `ci commit`.
---@param sv table `out`, `err`, `env`, `state_dir`.
---@return integer exit_code
function M.main(argv, sv)
  local out, err = sv.out, sv.err
  local args, problem = M.parse(argv)
  if not args then
    err("testing ci commit: " .. tostring(problem))
    err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    out(M.USAGE)
    return M.EXIT_OK
  end
  args.state_dir = args.state_dir and testing_paths.root(args.state_dir) or sv.state_dir
  if args.recall then
    return M.main_recall(args, sv)
  end
  -- `--on` decides where the check runs before the quick check goes to WSL2 by itself
  if args.on then
    local code = M.main_on(argv, args, sv)
    if code ~= nil then
      return code
    end
  end
  local in_wsl, wsl_note = M.choose_wsl(args, M.wsl_env(sv))
  if wsl_note then
    out(wsl_note)
  end
  if in_wsl then
    return M.main_wsl(argv, args, sv)
  end
  local agent = args.agent
  if agent == nil then
    agent = require("testing.report.agent").choose(nil, sv.env) == "agent"
  end
  local function fail(code, msg)
    err("testing ci commit: " .. msg)
    if agent then
      out(
        ("ci commit %s %s exit %d"):format(code == M.EXIT_USAGE and "ERROR" or "INFRA", msg, code)
      )
    end
    return code
  end

  -- the repositories: the one of --root, or those below the roots of --repos-root
  local multi = #args.repos_roots > 0
  local dirs = {}
  if multi then
    local repos, why = require("testing.ci.repos").resolve({
      repos = {},
      roots = args.repos_roots,
      include = args.repos_include,
      exclude = args.repos_exclude,
      refresh = false,
      force = false,
      jobs = 1,
      keep_going = false,
      reuse = false,
      help = false,
    }, (args.state_dir or vim.fn.stdpath("state")) .. "/testing-ci-repos.json")
    if not repos then
      return fail(M.EXIT_USAGE, tostring(why))
    end
    dirs = repos
  else
    dirs[1] = testing_paths.root(args.root):gsub("/$", "")
  end

  local plans, total = {}, 0
  for _, dir in ipairs(dirs) do
    local plan = plan_repo(dir, args)
    if plan.problem and not multi then
      return fail(M.EXIT_USAGE, plan.problem)
    end
    total = total + #plan.shas
    plans[#plans + 1] = plan
    if total > M.MAX_COMMITS then
      break
    end
  end
  if total > M.MAX_COMMITS then
    return fail(M.EXIT_USAGE, ("%d commits, at most %d per call"):format(total, M.MAX_COMMITS))
  end
  if total == 0 and not multi then
    return fail(M.EXIT_USAGE, "the range names no commit")
  end
  -- said once here; the runs below are silenced (`M.child_env`). Armed by the entry only (`scripts/testing.lua`)
  if sv.behind then
    local checkouts = {}
    for _, dir in ipairs(dirs) do
      for name, checkout in pairs(M.dep_dirs(dir)) do
        if name ~= vim.fs.basename(dir) then
          checkouts[name] = checkout
        end
      end
    end
    local stale = require("testing.behind").note(checkouts, sv.getenv)
    if stale then
      err(stale)
    end
  end

  ---@param _ string
  local function quiet(_) end
  local say = agent and quiet or out
  local results, worst, tally = {}, M.EXIT_OK, {}
  local repo_docs = {}
  local names = M.repo_names(plans)
  -- each commit that runs takes its turn in the queue (testing.queue); a kept result waits for nobody
  args.queue = (sv --[[@as table]]).queue
  -- one commit named: a call of several wants a verdict for each of them
  args.supersede = total == 1 and not multi and not args.no_supersede
  args.queue_say = err
  args.metrics = (sv --[[@as table]]).metrics
  for i, plan in ipairs(plans) do
    local name = names[i]
    local rs = {}
    if plan.problem then
      worst = math.max(worst, M.EXIT_USAGE)
    elseif #plan.shas > 0 then
      if multi then
        say(("== %s: %d commit(s)"):format(name, #plan.shas))
      end
      rs = check_shas(plan.root, plan.shas, args, say)
    end
    local repo_worst = plan.problem and M.EXIT_USAGE or M.EXIT_OK
    for _, r in ipairs(rs) do
      r.repo = name
      repo_worst = math.max(repo_worst, r.exit)
      worst = math.max(worst, r.exit)
      tally[r.verdict] = (tally[r.verdict] or 0) + 1
      results[#results + 1] = r
    end
    repo_docs[#repo_docs + 1] = {
      name = name,
      root = plan.root or plan.dir,
      commits = #rs,
      exit = repo_worst,
      problem = plan.problem or vim.NIL,
    }
  end

  if #results > 1 or multi then
    out(M.summary(tally, #results, worst, multi and #plans or nil))
  end
  for _, rd in ipairs(repo_docs) do
    if rd.problem ~= vim.NIL then
      out(("ci commit repository %s ERROR %s"):format(rd.name, rd.problem))
    elseif multi and rd.commits == 0 then
      out(("ci commit repository %s: no commits since %s"):format(rd.name, args.since))
    end
  end
  local last_repo
  for _, r in ipairs(results) do
    if multi and r.repo ~= last_repo then
      out(("== %s"):format(r.repo))
      last_repo = r.repo
    end
    for _, line in ipairs(M.lines(r, agent)) do
      out(line)
    end
  end
  local note = M.system_note(results)
  if note then
    out(note)
  end

  if args.json then
    local doc = {
      schema = M.SCHEMA,
      repo = multi and ("%d repositories"):format(#plans) or vim.fs.basename(plans[1].root),
      exit = worst,
      tally = tally,
      time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      system = M.system(),
      commits = results,
    }
    if multi then
      doc.repos = repo_docs
    end
    local ok_w, werr = require("lib.nvim.fs.write.atomic")(
      vim.fn.fnamemodify(args.json, ":p"),
      require("lib.nvim.json.canonical").encode(doc) .. "\n",
      { mkdirp = true }
    )
    if not ok_w then
      err(("testing ci commit: cannot write %s: %s"):format(args.json, tostring(werr)))
      worst = M.EXIT_INFRA
    end
  end
  return worst
end

return M
