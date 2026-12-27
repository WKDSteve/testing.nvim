---@module 'testing.bindings.usrcmds'
---@brief Registers the `:Testing` user command (lib.nvim composer verb).
---@description
--- Subcommands (see docs/BINDINGS.md):
---
---   :Testing [run] [<root>] [--file=..] [--filter=..] [--reporter=..] [--rtp=..] [--config=..]
---   :Testing file [<spec>]       run the spec of the current buffer (mapping a source file to its spec is M3)
---   :Testing last                repeat the last run
---   :Testing nearest             run the case (or describe) under the cursor of a spec buffer
---   :Testing debug             the case under the cursor in a child that waits for dap.nvim (osv, adapter nlua)
---   :Testing failed [<root>]     run only what failed last time (--lf)
---   :Testing watch [stop]        toggle (stop) the watch: a change runs the specs it can reach (--changed --ff)
---   :Testing list [<root>] ...   list what would run (the flags of `run` without --cached and --reporter)
---   :Testing init [<root>] [--force] [--plugin=<name>] [--hooks] [--workflow=<kind>]   generate the test setup of a plugin repo (--hooks: the git and agent hook recipes instead, never over an existing file; --workflow: only ci.yml, self-hosted plus hosted macOS)
---   :Testing migrate [dry-run|apply] [<root>] [--fleet-root=<dir>]   plan (or write) the move of a repo to testing.nvim
---   :Testing conformance [<root>] [--gate] [--only=K1,K3] [--skip=K10] [--bridge] [--markdown]   the K1..K17 checks
---   :Testing surface [<root>] [--from=<ir.json>] [--threshold=<n>] [--markdown] [--matrix] [--csv] [--no-tags]   keymaps/commands/... and how much the specs exercised (`--matrix` alone: the interactive view, testing.surface.view)
---   :Testing budget [<root>] [--update] [--allow-new] [--factor=<x>]   measure the performance budgets
---   :Testing ci [<profile>] [--step=a,b] [--keep-going] [--reuse]   the pipeline of the ci section: live view, quickfix on red (docs/CI.md)
---   :Testing ci status | verify | hook install | hook remove   the last result, the proof of this state, the pre-push hook
---   :Testing export [<dir>] [--repos-root=<dir>] [--remote=always|never|ask]   write the export folder of testing-web in a child (docs/BINDINGS.md)
---   :Testing lint [<check>...] [--file|--changed|--all] [--fix]   stylua, luacheck, luals on the changed files (or the
---                                current file, or everything): quickfix and diagnostics (docs/CI.md)
---   :Testing cache stats | clear [<root>]   the result cache of the project
---   :Testing hover               the last result of the test under the cursor (hover.nvim shows the same on `:Hover show`)
---   :Testing terminal            repeat the last run as the job of a terminal.nvim terminal (soft dependency, see docs/BINDINGS.md)
---   :Testing act [--root=<dir>]  a finding (quickfix entry, cursor, or a choice) to a task, a rule or the AI (testing.bindings.act)
---   :Testing health | config | doctor [<root>]
---
--- Runs go to a headless child nvim (`testing.bindings.child`), never into this editor. Completion
--- comes from the same route tree as the dispatch and is computed live (UI-22/23/26): the
--- subcommands and `--flags` from the tree, the reporters from `testing.args.REPORTERS` at the moment
--- of the keypress, the `--file=` candidates from the spec files that exist below the project root now.
--- No keymap is bound here; keymaps are the user's opt-in (`keymaps.lua`).

local testing_paths = require("testing.paths")
local M = {}

local registered = false

---Run options of the last `run`/`file`, for `:Testing last`.
---@type { sub: string, opts: Testing.Child.Opts }|nil
M.last_run = nil

---Names of the argument types this module registers with the composer.
M.TYPE_REPORTER = "TESTING_REPORTER"
M.TYPE_SPEC = "TESTING_SPEC"
M.TYPE_MIGRATE = "TESTING_MIGRATE"
M.TYPE_CI_PROFILE = "TESTING_CI_PROFILE"
M.TYPE_COMMIT = "TESTING_COMMIT"
M.TYPE_CI_STEPS = "TESTING_CI_STEPS"
M.TYPE_LINT_CHECK = "TESTING_LINT_CHECK"
M.TYPE_LINT_FILES = "TESTING_LINT_FILES"

---Where the text of `:Testing migrate` goes (a viewer); a spec replaces it.
---@type fun(lines: string[], title: string)
M.viewer = function(lines, title)
  local prefix = require("testing.config").get().notify_prefix
  require("lib.nvim.output").create(prefix).dump(lines, title)
end

---@param path string
---@return string
local function abs(path)
  return (testing_paths.root(path):gsub("/+$", ""))
end

---The project root of a command: the explicit directory, else the nearest ancestor of `from` (the
---current directory by default) that holds `.testing.lua`, `TESTS` or `.git`, else the current directory.
---@param explicit? string
---@param from? string A file or directory to start the upward search at.
---@return string root Absolute, forward slashes, no trailing slash.
function M.resolve_root(explicit, from)
  if type(explicit) == "string" and explicit ~= "" then
    return abs(explicit)
  end
  local start = vim.fn.getcwd()
  if from and from ~= "" then
    start = vim.fn.isdirectory(from) == 1 and from or vim.fs.dirname(from)
  end
  local found = require("lib.nvim.fs.find_upward_dir")({ ".testing.lua", "TESTS", ".git" }, start)
  return abs(found or vim.fn.getcwd())
end

---The files named `*_spec.lua` below `<root>/TESTS`, relative to the root.
---@param root string
---@return string[]
function M.spec_files(root)
  return require("testing.discover.known").named(root)
end

---What `--file=<Tab>` offers for `lead`: the spec files the last run of the project discovered (a
---project with its own `roots` or `spec_pattern` has specs that are not named `*_spec.lua`) plus the
---files found by name, see `testing.discover.known`. Nothing of the project is executed, and the
---result file is read again only when it changed.
---@param root string
---@param lead string
---@param opts? Testing.State.Opts
---@return string[]
function M.spec_candidates(root, lead, opts)
  local ok, files = pcall(require("testing.discover.known").of, root, opts)
  if not ok then
    return {}
  end
  -- A substring is what `--file` means, so offer the whole path for any part the user typed.
  local out = {}
  for _, f in ipairs(files) do
    if lead == "" or f:find(lead, 1, true) then
      out[#out + 1] = f
    end
  end
  return out
end

---`--rtp`, shared by every command that starts specs. The `desc` of each flag is the line of lib.nvim's
---option float; `TESTS/testing/usrcmds_help_spec.lua` fails for a flag that has none.
---@return table
local function rtp_flag()
  return {
    name = "rtp",
    type = "DIR",
    repeatable = true,
    desc = "Add a directory to the runtimepath of the specs",
  }
end

---The flags of the commands that run or list specs.
---@return table[]
local function run_flags()
  return {
    {
      name = "file",
      type = M.TYPE_SPEC,
      repeatable = true,
      desc = "Only spec files whose relative path contains the text",
    },
    {
      name = "filter",
      type = "STRING",
      repeatable = true,
      desc = "Only cases whose id contains the text (file::describe::it)",
    },
    {
      name = "reporter",
      type = M.TYPE_REPORTER,
      desc = "Reporter that formats what the test process prints",
    },
    rtp_flag(),
    {
      name = "config",
      type = "FILE",
      desc = "Load this config file (inside the root) instead of .testing.lua",
    },
    {
      name = "cached",
      bool = true,
      desc = "Skip spec files unchanged since an earlier green run",
    },
    {
      name = "no-cache",
      bool = true,
      desc = "Never read or write the result cache (wins over --cached)",
    },
    {
      name = "linked-tmp",
      bool = true,
      desc = "Reach the temp folder of every spec through a link",
    },
    {
      name = "changed",
      bool = true,
      desc = "Only specs reachable from uncommitted changes (vs HEAD)",
    },
    {
      name = "since",
      type = "STRING",
      desc = "Only specs reachable from changes since a git revision",
    },
    {
      name = "shard",
      type = "STRING",
      desc = "Run only shard i/n of the spec files (e.g. 2/4)",
    },
  }
end

---The run flags that `list` does nothing with: nothing runs there, so there is no result cache to read
---(`execute_run` returns the list before `cached.prepare`) and no output to format. Offering them would
---promise a skip or a report that never happens, and the child would accept them silently.
local LIST_UNUSED = { cached = true, reporter = true, ["linked-tmp"] = true }

---The flags of `:Testing list`: `run_flags()` without `LIST_UNUSED`. `--no-cache` stays, with a text of
---its own: on `list` it only decides whether `--changed` and `--since` read the stored analysis index.
---@return table[]
local function list_flags()
  local flags = {}
  for _, flag in ipairs(run_flags()) do
    if not LIST_UNUSED[flag.name] then
      if flag.name == "no-cache" then
        flag.desc = "Analyse every file again for --changed and --since"
      end
      flags[#flags + 1] = flag
    end
  end
  return flags
end

---The verbatim arguments of a subcommand with its own grammar.
---@param flags table<string, any>
---@param spec { bool: string[], value: string[] } Flag names that are switches and flags that take a value.
---@return string[] raw
local function raw_args(flags, spec)
  local raw = {}
  for _, name in ipairs(spec.bool) do
    if flags[name] then
      raw[#raw + 1] = "--" .. name
    end
  end
  for _, name in ipairs(spec.value) do
    if type(flags[name]) == "string" then
      raw[#raw + 1] = ("--%s=%s"):format(name, flags[name])
    end
  end
  return raw
end

---`ctx.flags` as the child's flag table.
---@param flags table<string, any>
---@return Testing.Child.Flags
function M.child_flags(flags)
  return {
    file = flags.file,
    filter = flags.filter,
    reporter = flags.reporter,
    rtp = flags.rtp,
    config = flags.config,
    cached = flags.cached or nil,
    no_cache = flags["no-cache"] or nil,
    linked_tmp = flags["linked-tmp"] or nil,
    changed = flags.changed or nil,
    since = flags.since,
    shard = flags.shard,
  }
end

---Where a child is started; a spec replaces it. Same contract as `testing.bindings.child.start`.
---@type fun(sub: string, opts: Testing.Child.Opts, on_done?: fun(verdict: Testing.Child.Verdict)): boolean, string|nil
M.start_child = function(sub, opts, on_done)
  return require("testing.bindings.child").start(sub, opts, on_done)
end

---@param sub "run"|"list"|"doctor"|"conformance"|"surface"|"budget"
---@param opts Testing.Child.Opts
---@param on_done? fun(verdict: Testing.Child.Verdict) Default: the notification, the quickfix list, the viewer.
local function start(sub, opts, on_done)
  local notify = require("testing.notify").get()
  local ok, err = M.start_child(sub, opts, on_done)
  if not ok then
    notify.error(("cannot start the test process: %s"):format(tostring(err)))
    return
  end
  if sub == "run" then
    M.last_run = { sub = sub, opts = opts }
  end
  notify.info(("testing %s: %s"):format(sub, opts.root))
end

---Where `:Testing terminal` hands the command to: terminal.nvim's `run` (a soft dependency, asked only
---when the command is used); a spec replaces it.
---@type fun(argv: string[], opts: table): boolean|nil, string|nil
M.terminal_run = function(argv, opts)
  local loaded, terminal = pcall(require, "terminal")
  if not loaded or type(terminal.run) ~= "function" then
    return false, "terminal.nvim is not installed"
  end
  return terminal.run(argv, opts)
end

---The last `run` (the project's specs when there was none) as the job of a terminal.nvim terminal,
---with the reporter's own output instead of the verdict this plugin reads back: for looking at a
---red case at leisure, scrolling, copying, rerunning by hand. Nothing is parsed, no quickfix list.
function M.in_terminal()
  local notify = require("testing.notify").get()
  local last = M.last_run
  local opts
  if last then
    opts = vim.tbl_extend("force", {}, last.opts)
    opts.json, opts.system = nil, nil
  else
    opts = { root = M.resolve_root(nil, vim.api.nvim_buf_get_name(0)), flags = {} }
  end
  local argv, err = require("testing.bindings.child").build_argv("run", opts)
  if err then
    notify.error(("cannot build the test command: %s"):format(err))
    return
  end
  local started, rerr = M.terminal_run(argv, {
    direct = true,
    name = "testing",
    cwd = opts.root,
    close = "never",
  })
  if started == false then
    notify.error(("cannot open the terminal: %s"):format(tostring(rerr)))
    return
  end
  notify.info(("testing run in a terminal: %s"):format(opts.root))
end

---The relative spec path of the current buffer, or nil with the reason. A spec is a file named `*_spec.lua` or one
---the last run of the project discovered (its own `roots` and `spec_pattern`, `testing.discover.known`): nothing of
---the project is executed to tell, so before the first run a spec without the suffix is not known yet.
---@param path? string Explicit file (else the current buffer's name).
---@param opts? Testing.State.Opts Where the result file of the last run is (default the project's).
---@return string|nil root
---@return string|nil rel
---@return string|nil err
function M.current_spec(path, opts)
  local file = path
  if not file or file == "" then
    file = vim.api.nvim_buf_get_name(0)
  end
  if file == "" then
    return nil, nil, "the current buffer has no file"
  end
  file = abs(file)
  local root = M.resolve_root(nil, file)
  local rel = require("lib.nvim.fs.relpath")(file, root)
  local inside = not (rel:sub(1, 3) == "../" or rel:match("^%a:") or rel:sub(1, 1) == "/")
  if not file:match("_spec%.lua$") then
    local known = {}
    if inside then
      local ok, files = pcall(require("testing.discover.known").of, root, opts)
      known = ok and files or {}
    end
    if not vim.tbl_contains(known, rel) then
      return nil,
        nil,
        (
          "%s is not a spec file (*_spec.lua, or one the last run of the project discovered); "
          .. "running the spec of a source file is not implemented yet"
        ):format(file)
    end
  end
  if not inside then
    return nil, nil, ("%s is outside the project root %s"):format(file, root)
  end
  return root, rel
end

---`:Testing nearest`: the case (or describe) under the cursor of a spec buffer, as a run of its file with a
---`--filter` (`testing.bindings.nearest`); the whole file where nothing literal is under the cursor.
---@param ctx { args: table<string, any>, flags: table<string, any> }
function M.run_nearest(ctx)
  local notify = require("testing.notify").get()
  local opts, label = M.nearest_opts(ctx)
  if not opts then
    notify.warn(tostring(label))
    return
  end
  start("run", opts)
  notify.info(("testing nearest: %s"):format(label))
end

---The run of the case under the cursor: the options of the child and what runs, or nil and the reason.
---@param ctx { flags: table<string, any> }
---@return Testing.Child.Opts|nil opts
---@return string label What runs, or why nothing does.
function M.nearest_opts(ctx)
  local root, rel, err = M.current_spec()
  if not root then
    return nil, tostring(err)
  end
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local target = require("testing.bindings.nearest").target(table.concat(lines, "\n"), row)
  return {
    root = root,
    flags = {
      file = { rel },
      filter = target.filter and { target.filter } or nil,
      rtp = ctx.flags.rtp,
    },
  },
    target.label
end

---`:Testing debug`: the case under the cursor in a child that waits for dap.nvim (`testing.bindings.debug`).
---@param ctx { flags: table<string, any> }
function M.debug_nearest(ctx)
  local notify = require("testing.notify").get()
  local opts, label = M.nearest_opts(ctx)
  if not opts then
    notify.warn(tostring(label))
    return
  end
  local started, err = require("testing.bindings.debug").start(opts, label)
  if not started then
    notify.error(tostring(err))
  end
end

---`:Testing watch [stop]`: toggle (or stop) the watch of the project of the current buffer.
---@param stop_only boolean
function M.watch(stop_only)
  local notify = require("testing.notify").get()
  local watch = require("testing.bindings.watch")
  local root = M.resolve_root(nil, vim.api.nvim_buf_get_name(0))
  if stop_only then
    if watch.stop(root) then
      notify.info(("testing watch: off (%s)"):format(root))
    else
      notify.warn(("testing watch: %s is not watched"):format(root))
    end
    return
  end
  local on, err = watch.toggle(root)
  if not on then
    notify.info(("testing watch: off (%s)"):format(root))
    return
  end
  if err then
    notify.warn(("testing watch: on (%s), but: %s"):format(root, err))
  else
    notify.info(("testing watch: on (%s); a change runs the specs it can reach"):format(root))
  end
end

---Handler of `:Testing run` and of the bare `:Testing`.
---@param ctx { args: table<string, any>, flags: table<string, any> }
function M.run_all(ctx)
  start("run", { root = M.resolve_root(ctx.args.root), flags = M.child_flags(ctx.flags) })
end

---`:Testing ci [profile] [--step=a,b] [--keep-going] [--reuse]`: the pipeline in a child, live view, quickfix on red.
---@param ctx { args: table<string, any>, flags: table<string, any> }
function M.ci_run(ctx)
  local root = M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0))
  local steps = ctx.flags.step and vim.split(ctx.flags.step, ",", { trimempty = true }) or nil
  local started, err = require("testing.ci.editor").run({
    root = root,
    profile = ctx.args.profile,
    steps = steps,
    keep_going = ctx.flags["keep-going"],
    reuse = ctx.flags.reuse,
  })
  if not started then
    require("testing.notify").get().error("testing ci: " .. tostring(err))
    return
  end
  require("testing.notify").get().info("testing ci: " .. root)
end

---The files of `:Testing lint --file[=a,b]`: each value of the repeatable flag as given (the child splits a value
---that names no file on commas, as the CLI does), `%` (the bare `--file`) the file of the current buffer.
---@param values string[]|string|true The bound flag: a list, or one value from an older composer.
---@param bufname string The name of the current buffer.
---@return string[]|nil files
---@return string|nil problem
function M.lint_files(values, bufname)
  ---@type (string|true)[]
  local list = type(values) == "table" and values or { values }
  local out = {}
  for _, v in ipairs(list) do
    if v == "%" or v == true then
      if bufname == "" then
        return nil, "--file checks the file of the current buffer, and it has none"
      end
      out[#out + 1] = testing_paths.norm(bufname)
    elseif type(v) == "string" and v ~= "" then
      out[#out + 1] = v
    end
  end
  if #out == 0 then
    return nil, "--file names no file"
  end
  return out
end

---`:Testing lint [check...] [--file[=a,b]|--changed|--all] [--fix]`: the lint checks in a child, findings as quickfix
---list and diagnostics. A bare `--file` is the file of the current buffer, `--file=a,b` (repeatable) the named ones.
---@param ctx { args: table<string, any>, flags: table<string, any>, rest?: string[] }
function M.lint_run(ctx)
  local say = require("testing.notify").get()
  local file = vim.api.nvim_buf_get_name(0)
  local root = M.resolve_root(ctx.flags.root, file)
  local checks = {}
  if ctx.args.check then
    checks[1] = ctx.args.check
  end
  vim.list_extend(checks, ctx.rest or {})
  local scopes = {}
  for _, flag in ipairs({ "file", "changed", "all" }) do
    if ctx.flags[flag] then
      scopes[#scopes + 1] = flag
    end
  end
  if #scopes > 1 then
    say.error(("testing lint: --%s exclude each other"):format(table.concat(scopes, " and --")))
    return
  end
  local scope = scopes[1]
  local files
  if scope == "file" then
    local problem
    files, problem = M.lint_files(ctx.flags.file, file)
    if not files then
      say.error("testing lint: " .. tostring(problem))
      return
    end
  end
  local proc, err = require("testing.lint.editor").run({
    root = root,
    checks = checks,
    scope = scope,
    files = files,
    fix = ctx.flags.fix,
  })
  if not proc then
    say.error("testing lint: " .. tostring(err))
  end
end

---Replaced by a spec: how `recent_commits` starts git (`vim.system` with a callback, never waited for).
---The signature is written out: left to inference, LuaLS can take the type from a spec's stand-in instead (it
---depends on the order it reads files in) and then reports the third argument of a call as one too many.
---@type fun(cmd: string[], opts?: table, on_exit?: fun(res: vim.SystemCompleted)): any
M.recent_system = vim.system

---Seconds an answer of `recent_commits` is kept before git is asked again.
M.RECENT_TTL_S = 10

---@type table<string, { list?: string[], at?: integer, loading?: boolean }>
local recent = {}

---Forget the kept answers of `recent_commits` (specs).
function M.recent_reset()
  recent = {}
end

---The latest commits of a repository for the completion: `HEAD` and the short SHAs of the last 30, newest first.
---Never waits for git: the answer comes from a cache per root, and git is asked in the background when the cache is
---empty or older than `M.RECENT_TTL_S` (the next <Tab> has it). Waiting froze the editor on every <Tab> (109 ms
---measured, up to the 2 s timeout). An error or a directory that is no repository gives only `HEAD`.
---@param root string
---@return string[]
function M.recent_commits(root)
  local k = testing_paths.norm(root)
  local c = recent[k] or {}
  recent[k] = c
  if not c.loading and (not c.at or os.time() - c.at >= M.RECENT_TTL_S) then
    c.loading = true
    local ok = pcall(
      M.recent_system,
      require("testing.git_safe").argv({ "log", "-n", "30", "--format=%h", "--no-color" }, root),
      { cwd = root, text = true, timeout = 5000 },
      function(res)
        local list = { "HEAD" }
        if res and res.code == 0 then
          for line in (res.stdout or ""):gmatch("[^%s]+") do
            list[#list + 1] = line
          end
        end
        c.list, c.at, c.loading = list, os.time(), false
      end
    )
    if not ok then
      c.list, c.at, c.loading = { "HEAD" }, os.time(), false
    end
  end
  return vim.deepcopy(c.list or { "HEAD" })
end

---`:Testing ci repos`: the pipelines of the repositories of `ci.repos` (setup option) in one child.
---@param ctx { args: table<string, any>, flags: table<string, any> }
function M.ci_repos(ctx)
  local editor = require("testing.ci.editor")
  local cfg = require("testing.config").get().ci
  if #cfg.repos.roots == 0 and not ctx.flags["repos-root"] then
    require("testing.notify")
      .get()
      .error("testing ci repos: set ci.repos.roots in setup() (or pass --repos-root=<dir>)")
    return
  end
  local mode = ctx.flags["export-remote"] or cfg.export_remote
  if mode ~= nil and not require("testing.config").EXPORT_REMOTE[mode] then
    require("testing.notify")
      .get()
      .error("testing ci repos: --export-remote must be always, never or ask")
    return
  end
  local cwd = M.resolve_root(nil, vim.api.nvim_buf_get_name(0))
  if ctx.flags.export then
    -- the child runs in the project root of the buffer, not in the editor's cwd: a relative `--export` would land
    -- (or be refused) somewhere else than the folder named here
    ctx = {
      args = ctx.args,
      flags = vim.tbl_extend("force", {}, ctx.flags, { export = abs(ctx.flags.export) }),
    }
  end
  local function launch(flags)
    local args = editor.repos_args(cfg, flags)
    -- one question for all the repositories that are not trusted, before the child is started
    require("testing.bindings.trust_prompt").ask_many(editor.repos_dirs(args), function()
      local started, err = editor.run_repos({ args = args, cwd = cwd })
      if not started then
        require("testing.notify").get().error("testing ci repos: " .. tostring(err))
        return
      end
      require("testing.notify").get().info("testing ci repos: started")
    end)
  end
  if not ctx.flags.export or mode ~= "ask" then
    return launch(ctx.flags)
  end
  -- `ask` (setting ci.export_remote or the flag): the question here, before the run; the child gets the answer
  M.ask(
    "testing ci repos --export: ask GitHub for the CI state of the exported repositories (ci_remote)?",
    { "Do not ask GitHub", "Ask GitHub" },
    function(index, dismissed)
      if dismissed then
        require("testing.notify").get().info("testing ci repos: cancelled, nothing started")
        return
      end
      launch(vim.tbl_extend("force", {}, ctx.flags, {
        ["export-remote"] = index == 2 and "always" or "never",
      }))
    end
  )
end

---What `testing export` answered: its summary as a message, every warning in a viewer.
---@param res { code: integer, stdout: string, stderr: string }
local function export_report(res)
  local notify = require("testing.notify").get()
  local out, err = vim.trim(res.stdout), vim.trim(res.stderr)
  local lines = err ~= "" and vim.split(err, "\n", { plain = true }) or {}
  if res.code ~= 0 then
    notify.error(lines[1] or ("testing export: exit " .. tostring(res.code)))
    if #lines < 2 then
      return
    end
  elseif out:find("^export: 0 repositories") then
    -- valid, and it replaced what the folder held: the one result that must not read like a success
    notify.warn(out .. "; nothing is released, see areas.json of tasks-desktop")
  else
    notify.info(out ~= "" and out or "testing export: done")
  end
  if #lines > 0 then
    local prefix = require("testing.config").get().notify_prefix
    require("lib.nvim.output").create(prefix).dump(lines, "testing export")
  end
end

---`:Testing export [<dir>]`: the export folder testing-web reads, written in a child. Nothing runs (no suite, no
---pipeline): `:Testing ci repos --export=<dir>` is the way to run them first.
---@param ctx { args: table<string, any>, flags: table<string, any> }
function M.export_run(ctx)
  local notify = require("testing.notify").get()
  local cfg = require("testing.config").get().ci
  local dir = ctx.args.dir or cfg.export_dir
  if not dir then
    notify.error("testing export: name the folder (:Testing export <dir>) or set ci.export_dir")
    return
  end
  local roots = ctx.flags["repos-root"] and { ctx.flags["repos-root"] } or cfg.repos.roots
  if #roots == 0 then
    notify.error("testing export: set ci.repos.roots in setup() (or pass --repos-root=<dir>)")
    return
  end
  local mode = ctx.flags.remote or cfg.export_remote or "always"
  if not require("testing.config").EXPORT_REMOTE[mode] then
    notify.error("testing export: --remote must be always, never or ask")
    return
  end
  local function launch(remote)
    local editor = require("testing.ci.editor")
    -- the child runs in the project root of the buffer: a relative folder would land somewhere else than named here
    local argv = editor.export_argv({
      out = abs(dir),
      roots = roots,
      exclude = cfg.repos.exclude,
      remote = remote,
    })
    local cwd = M.resolve_root(nil, vim.api.nvim_buf_get_name(0))
    local started, err = editor.run_export(argv, cwd, export_report)
    if not started then
      notify.error("testing export: " .. tostring(err))
      return
    end
    notify.info("testing export: started")
  end
  if mode ~= "ask" then
    return launch(mode == "always")
  end
  M.ask(
    "testing export: ask GitHub for the CI state of the exported repositories (ci_remote)?",
    { "Do not ask GitHub", "Ask GitHub" },
    function(index, dismissed)
      if dismissed then
        notify.info("testing export: cancelled, nothing started")
        return
      end
      launch(index == 2)
    end
  )
end

---`:Testing sheet step`: the panel of a sheet, without a name the choice of the project's sheets.
---@param ctx table
function M.sheet_step(ctx)
  local root = M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0))
  local say = require("testing.notify").get()
  -- the composer keeps the last of two: the other sheet or delay would be dropped, and the steps start
  local dropped = require("testing.optspec").dropped(
    ctx.raw and ctx.raw.fargs or {},
    { ["--root"] = "once", ["--delay"] = "once" }
  )
  if dropped then
    say.error("testing sheet step: " .. dropped)
    return
  end
  local delay = ctx.flags.delay and tonumber(ctx.flags.delay) or nil
  if ctx.flags.delay and not delay then
    say.error("testing sheet step: --delay takes milliseconds")
    return
  end
  local function open(target)
    require("testing.sheet.panel").open(root, target, {
      headed = not ctx.flags.headless,
      delay = delay,
    })
  end
  if ctx.args.sheet then
    open(ctx.args.sheet)
    return
  end
  local files = require("testing.sheet").files(root .. "/TESTS/sheets")
  if #files == 0 then
    say.warn("testing sheet step: no sheet in " .. root .. "/TESTS/sheets")
    return
  end
  vim.ui.select(files, {
    prompt = "Which test sheet?",
    format_item = function(file)
      return require("testing.sheet").base_name(file)
    end,
  }, function(file)
    if file then
      open(file)
    end
  end)
end

---`:Testing ci commit [<rev>...] [--range=a..b] [--base=<rev>] [--profile=<name>] [--force] [--quick] [--wsl|--no-wsl]`: the commits in a child,
---each in its own snapshot, compared with its parent; live view, quickfix only for the findings that are new.
---No revision: HEAD.
---@param ctx { args: table<string, any>, flags: table<string, any>, rest?: string[] }
function M.ci_commit(ctx)
  local root = M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0))
  local revs = {}
  if ctx.args.rev then
    revs[1] = ctx.args.rev
  end
  vim.list_extend(revs, ctx.rest or {})
  local editor = require("testing.ci.editor")
  local say = require("testing.notify").get()
  -- several repositories: the roots of the flag, or of the setting `ci.repos` (`--repos`)
  local repos
  if ctx.flags["repos-root"] or ctx.flags.repos then
    local cfg = require("testing.config").get().ci
    if not ctx.flags["repos-root"] and #cfg.repos.roots == 0 then
      say.error("testing ci commit: set ci.repos.roots in setup() (or pass --repos-root=<dir>)")
      return
    end
    if not ctx.flags.since then
      say.error("testing ci commit: several repositories need --since=<time>")
      return
    end
    repos = editor.repos_args(cfg, { ["repos-root"] = ctx.flags["repos-root"] })
    revs = {}
  elseif #revs == 0 and not ctx.flags.range and not ctx.flags.since then
    revs[1] = "HEAD"
  end
  -- `--no-wsl` is false, `--wsl` true, neither nil (the CLI decides); both: `--no-wsl` wins like on the command line
  local wsl
  if ctx.flags["no-wsl"] then
    wsl = false
  elseif ctx.flags.wsl then
    wsl = true
  end
  local function launch()
    local started, err = editor.run_commit({
      root = root,
      revs = revs,
      range = ctx.flags.range,
      since = ctx.flags.since,
      repos = repos,
      base = ctx.flags.base,
      profile = ctx.flags.profile,
      force = ctx.flags.force,
      quick = ctx.flags.quick,
      wsl = wsl,
    })
    if not started then
      say.error("testing ci commit: " .. tostring(err))
      return
    end
    say.info("testing ci commit: " .. (repos and "several repositories" or root))
  end
  -- one question for all the repositories that are not trusted, before the child is started; "only this time" is an
  -- answer for the one repository of a plain run, not for several
  local dirs = repos and editor.repos_dirs(repos) or { root }
  require("testing.bindings.trust_prompt").ask_many(dirs, launch, { once = repos == nil })
end

---`:Testing ci status`: the last document of the project as lines in a viewer.
---@param root string
function M.ci_status(root)
  local editor = require("testing.ci.editor")
  editor.refresh(root, function(entry)
    local doc = entry.doc
    if not doc then
      require("testing.notify").get().warn("testing ci: no result recorded for " .. root)
      return
    end
    local lines = {
      ("ci %s: %s (%s%s)"):format(
        tostring(doc.profile),
        tostring(doc.verdict),
        tostring(doc.time),
        entry.tree and doc.tree ~= entry.tree and ", stale: the tree changed since" or ""
      ),
    }
    for _, step in ipairs(doc.steps or {}) do
      lines[#lines + 1] = ("  %-14s %-8s %6d ms  %s"):format(
        step.name,
        step.state,
        step.ms or 0,
        step.reason ~= vim.NIL and step.reason or ""
      )
      for _, f in ipairs(step.findings or {}) do
        lines[#lines + 1] = ("      %s:%s: %s"):format(f.file, tostring(f.line), tostring(f.text))
      end
    end
    local prefix = require("testing.config").get().notify_prefix
    require("lib.nvim.output").create(prefix).dump(lines, "testing ci status")
  end)
end

---`:Testing ci verify|hook ...`: the driver's `ci` subcommand in a child, its text in a viewer.
---@param ctx { args: table<string, any>, flags: table<string, any> }
---@param sub string[]
---@param spec { bool: string[], value: string[] }
---@param title string
---@param opts? { start?: string, summary?: string } `start`: a message while the child runs; `summary`: a Lua pattern,
---the last line that matches it is the message instead of the first line
function M.ci_capture(ctx, sub, spec, title, opts)
  opts = opts or {}
  local root = M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0))
  local args = vim.list_extend({}, sub)
  vim.list_extend(args, raw_args(ctx.flags, spec))
  local started, err = require("testing.ci.editor").capture(root, args, function(res)
    local text = vim.trim(res.stdout .. (res.stderr ~= "" and ("\n" .. res.stderr) or ""))
    local lines = vim.split(text, "\n", { plain = true })
    local notify = require("testing.notify").get()
    local first = lines[1] ~= "" and lines[1] or ("testing ci " .. title)
    if opts.summary then
      for i = #lines, 1, -1 do
        if lines[i]:find(opts.summary) then
          first = lines[i]
          break
        end
      end
    end
    if res.code == 0 then
      notify.info(first)
    else
      notify.warn(first)
    end
    if #lines > 1 then
      local prefix = require("testing.config").get().notify_prefix
      require("lib.nvim.output").create(prefix).dump(lines, "testing ci " .. title)
    end
  end)
  if not started then
    require("testing.notify").get().error("testing ci: " .. tostring(err))
  elseif opts.start then
    require("testing.notify").get().info(opts.start)
  end
end

---`:Testing ci hook install`: the CLI's own flags; `--all` without `--repos-root` looks below `$REPOS_DIR`.
---@param ctx { args: table, flags: table<string, any> }
---@return boolean started
function M.hook_install(ctx)
  local flags = vim.deepcopy(ctx.flags)
  if flags.all and type(flags["repos-root"]) ~= "string" then
    local base = vim.env.REPOS_DIR
    if base == nil or base == "" then
      require("testing.notify")
        .get()
        .error("testing ci hook install --all: set --repos-root=<dir> or $REPOS_DIR")
      return false
    end
    flags["repos-root"] = base
  end
  local running = "testing ci hook install ..."
  if flags.all then
    running = ("testing ci hook install: every repository below %s ..."):format(flags["repos-root"])
  end
  M.ci_capture(
    { args = ctx.args, flags = flags },
    { "hook", "install" },
    { value = { "run", "verify", "repos-root" }, bool = { "auto-trust", "no-snapshot", "all" } },
    "hook install",
    {
      start = running,
      -- `--all` ends with `testing ci hook: <n> repositories, ...`; one repository says it in its only line
      summary = "^testing ci hook: %d+ repositor",
    }
  )
  return true
end

---`:Testing migrate [dry-run|apply] [<root>]`: plan the migration of a repository (nothing is written
---without the word `apply`, and `apply` refuses a repository with uncommitted changes). The first
---word is the mode when it is `dry-run` or `apply`, else it is the root.
---@param ctx Testing.Usrcmds.MigrateCtx
---@return Testing.Migrate.Plan|nil plan
---@return Testing.Migrate.ApplyResult|nil applied
function M.migrate(ctx)
  local notify = require("testing.notify").get()
  local migrate = require("testing.migrate")
  local mode, root = ctx.args.mode, ctx.args.root
  if mode ~= nil and mode ~= "dry-run" and mode ~= "apply" then
    if root ~= nil then
      notify.error(
        ("testing migrate: %s is neither dry-run nor apply"):format(
          require("testing.migrate.text").show(mode, 60)
        )
      )
      return nil, nil
    end
    mode, root = nil, mode
  end
  local dir = M.resolve_root(root)
  -- the questions to GitHub go out in the background and in parallel: the editor stays usable, and the plan is shown
  -- when the answers are in (at once when nothing has to be asked, then this returns the plan and the result of
  -- `apply` as before)
  local out_plan, out_applied
  migrate.run_async(dir, {
    fleet_root = ctx.flags["fleet-root"],
    branch_exists = require("testing.migrate.branches").exists,
  }, function(plan)
    out_plan, out_applied = M.migrate_finish(notify, migrate, mode, dir, plan)
  end)
  return out_plan, out_applied
end

---Show the plan of `:Testing migrate` (and write it for `apply`).
---@param notify table
---@param migrate table
---@param mode string|nil
---@param dir string
---@param plan Testing.Migrate.Plan
---@return Testing.Migrate.Plan plan
---@return table|nil applied
function M.migrate_finish(notify, migrate, mode, dir, plan)
  local applied
  local lines = vim.split(migrate.render(plan, { format = "text" }), "\n", { plain = true })
  local level = "info"
  local summary
  if plan.error then
    level, summary = "error", ("cannot analyse %s: %s"):format(dir, plan.error)
  elseif plan.skipped then
    summary = ("%s is not a migration target"):format(plan.name)
  elseif plan.empty then
    summary = ("%s is migrated: nothing to do"):format(plan.name)
  elseif mode == "apply" then
    applied = migrate.apply(plan, { apply = true })
    if #applied.errors > 0 then
      level, summary = "error", "migration refused: " .. table.concat(applied.errors, "; ")
    else
      summary = ("%s: %d file(s) written: %s"):format(
        plan.name,
        #applied.applied,
        table.concat(applied.applied, ", ")
      )
    end
    vim.list_extend(lines, { "", summary })
  else
    summary = ("%s: %d operation(s) planned (dry run, nothing written; `:Testing migrate apply` writes)"):format(
      plan.name,
      #plan.ops
    )
  end
  M.viewer(lines, "testing migrate " .. plan.name)
  notify[level](summary)
  return plan, applied
end

---Say what `:Testing init` did: what was created, replaced and kept, and the errors.
---@param root string
---@param result { created: string[], replaced: string[], skipped: string[], errors: string[] }
---@param flags { hooks?: boolean, force?: boolean, workflow?: string }
function M.report_init(root, result, flags)
  local lines = {}
  if #result.created > 0 then
    lines[#lines + 1] = "created: " .. table.concat(result.created, ", ")
  end
  if #result.replaced > 0 then
    lines[#lines + 1] = "replaced (--force): " .. table.concat(result.replaced, ", ")
  end
  if #result.skipped > 0 then
    -- `--force` never reaches a hook file (a hook of yours is not ours to replace): do not promise it
    lines[#lines + 1] = (
      flags.hooks and "kept (exists; --force does not apply to hooks): "
      or "kept (exists; --force replaces): "
    ) .. table.concat(result.skipped, ", ")
  end
  for _, e in ipairs(result.errors) do
    lines[#lines + 1] = "error: " .. e
  end
  if flags.hooks and #result.created > 0 and #result.errors == 0 then
    vim.list_extend(lines, require("testing.scaffold").hook_next_steps())
  end
  if flags.workflow and #result.errors == 0 then
    vim.list_extend(lines, require("testing.scaffold").workflow_next_steps(flags.workflow, result))
  end
  if #lines == 0 then
    lines[1] = "nothing to do"
  end
  local text = ("testing init %s\n%s"):format(root, table.concat(lines, "\n"))
  if #result.errors > 0 then
    require("testing.notify").get().error(text)
  else
    require("testing.notify").get().info(text)
  end
end

---A question with a few answers (the first is the harmless one): `ui.kit.confirm`, `vim.ui.select` as the fallback. `cb`
---gets the index of the answer (1 when dismissed) and `dismissed` (Esc, no answer), so a caller whose first answer
---still does something can tell a cancel apart. A seam: specs replace it. Typed by hand, so a spec fake with a
---different arity does not change what LuaLS infers for the callers (missing-parameter, redundant-parameter).
---@type fun(question: string, choices: string[], cb: fun(index: integer, dismissed: boolean))
M.ask = function(question, choices, cb)
  local ok, kit = pcall(require, "ui.kit")
  if ok and type(kit) == "table" and type(kit.confirm) == "function" then
    local shown = pcall(kit.confirm, {
      question = question,
      choices = choices,
      default = 1, -- "the first is the harmless one"; the kit would focus the last button otherwise
      on_answer = function(choice)
        for index, label in ipairs(choices) do
          if label == choice then
            return cb(index, false)
          end
        end
        cb(1, true)
      end,
    })
    if shown then
      return
    end
  end
  vim.ui.select(choices, { prompt = question }, function(_, index)
    cb(index or 1, index == nil)
  end)
end

---The routes that remove or change something (or start what does): a word they do not know refuses the whole call.
---The composer hands such words over in `ctx.rest` and would otherwise drop them. `ci commit` and `lint` are not here:
---their further words are commits and checks.
---@type table<string, true>
M.NO_SURPLUS = {
  ["act"] = true,
  ["assistant"] = true,
  ["budget"] = true,
  ["cache clear"] = true,
  ["ci"] = true,
  ["ci hook install"] = true,
  ["ci hook remove"] = true,
  ["ci repos"] = true,
  ["export"] = true,
  ["init"] = true,
  ["migrate"] = true,
  ["release"] = true,
  ["sheet step"] = true,
  ["watch"] = true,
  ["watch stop"] = true,
}

---Wrap the `run` of the routes of `M.NO_SURPLUS`.
---@param routes table[]
---@return table[]
local function refuse_surplus(routes)
  for _, route in ipairs(routes) do
    local name = table.concat(route.path, " ")
    if M.NO_SURPLUS[name] then
      local run = route.run
      route.run = function(ctx)
        if ctx.rest and #ctx.rest > 0 then
          local words = table.concat(ctx.rest, " "):sub(1, 80):gsub("%c", "?")
          require("testing.notify")
            .get()
            .error(("testing %s: unexpected argument %s; nothing done"):format(name, words))
          return
        end
        return run(ctx)
      end
    end
  end
  return routes
end

---The route tree of `:Testing`.
---@return table[]
function M.routes()
  local function notify()
    return require("testing.notify").get()
  end

  return refuse_surplus({
    {
      path = { "run" },
      desc = "Run the spec files of the project (headless child nvim)",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = run_flags(),
      run = M.run_all,
    },
    {
      path = { "file" },
      desc = "Run the spec file of the current buffer",
      args = { { name = "spec", type = "FILE", optional = true } },
      flags = { rtp_flag() },
      run = function(ctx)
        local root, rel, err = M.current_spec(ctx.args.spec)
        if not root then
          notify().warn(tostring(err))
          return
        end
        start("run", { root = root, flags = { file = { rel }, rtp = ctx.flags.rtp } })
      end,
    },
    {
      path = { "last" },
      desc = "Repeat the last run",
      run = function()
        local last = M.last_run
        if not last then
          notify().warn("there is no earlier run in this session")
          return
        end
        start(last.sub, last.opts)
      end,
    },
    {
      path = { "nearest" },
      desc = "Run the case (or describe) under the cursor of a spec buffer",
      flags = { rtp_flag() },
      run = M.run_nearest,
    },
    {
      path = { "debug" },
      desc = "Run the case under the cursor under dap.nvim: the child waits on 127.0.0.1 for the attach (osv)",
      flags = { rtp_flag() },
      run = M.debug_nearest,
    },
    {
      path = { "failed" },
      desc = "Run only what failed last time (--lf)",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = { rtp_flag() },
      run = function(ctx)
        start("run", {
          root = M.resolve_root(ctx.args.root, vim.api.nvim_buf_get_name(0)),
          flags = { lf = true, rtp = ctx.flags.rtp },
        })
      end,
    },
    {
      path = { "watch" },
      desc = "Toggle the watch: a change below the project runs the specs it can reach",
      run = function()
        M.watch(false)
      end,
    },
    {
      path = { "watch", "stop" },
      desc = "Stop the watch of the project",
      run = function()
        M.watch(true)
      end,
    },
    {
      path = { "hover" },
      desc = "Show the last result of the test under the cursor (or of the spec file) in a float",
      run = function()
        require("testing.hover").show()
      end,
    },
    {
      path = { "terminal" },
      desc = "Repeat the last run (else run the project) in a terminal.nvim terminal",
      run = M.in_terminal,
    },
    {
      path = { "list" },
      desc = "List the spec files that would run, run nothing",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = list_flags(),
      run = function(ctx)
        start("list", { root = M.resolve_root(ctx.args.root), flags = M.child_flags(ctx.flags) })
      end,
    },
    {
      path = { "init" },
      desc = "Generate .testing.lua, TESTS/minimal_init.lua, scripts/test.sh and a CI job (never overwrites)",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = {
        {
          name = "force",
          bool = true,
          desc = "Replace existing files instead of keeping them (not hooks)",
        },
        {
          name = "plugin",
          type = "STRING",
          desc = "Plugin name for the generated files (default: detected)",
        },
        {
          name = "hooks",
          bool = true,
          desc = "Generate the git and agent hook scripts instead of the setup",
        },
        {
          name = "workflow",
          type = "STRING",
          desc = "Only ci.yml: public (from ci.workflow), two-runner, two-runner-private, hosted",
        },
        {
          name = "update",
          bool = true,
          desc = "Bring scripts/test.sh and minimal_init to the templates (a preview)",
        },
        {
          name = "write",
          bool = true,
          desc = "With --update: write the files that are out of date",
        },
      },
      run = function(ctx)
        local root = ctx.args.root and abs(ctx.args.root) or abs(vim.fn.getcwd())
        if ctx.flags.update then
          if ctx.flags.hooks or ctx.flags.plugin then
            notify().error("testing init: --update takes neither --hooks nor --plugin")
            return
          end
          if ctx.flags.workflow then
            notify().error("testing init: --workflow does not go with --update")
            return
          end
          local update = require("testing.scaffold.update")
          local plan = update.plan(root)
          local written, errors, held = {}, {}, {}
          if ctx.flags.write then
            written, errors, held = update.apply(plan, { force = ctx.flags.force })
          end
          local lines =
            update.lines(plan, { diff = not ctx.flags.write, written = written, held = held })
          for _, e in ipairs(errors) do
            lines[#lines + 1] = "error: " .. e
          end
          if #plan.errors + #errors > 0 then
            notify().error(table.concat(lines, "\n"))
          else
            notify().info(table.concat(lines, "\n"))
          end
          return
        end
        -- generated from `ci.workflow` (testing.ci.workflow), as `testing init --workflow=public`
        if ctx.flags.workflow == "public" then
          if ctx.flags.hooks or ctx.flags.plugin then
            notify().error("testing init: --workflow=public takes neither --hooks nor --plugin")
            return
          end
          local lines, failed = {}, false
          local code =
            require("testing.ci.workflow").run(root, ctx.flags.force and "force" or "create", {
              out = function(s)
                lines[#lines + 1] = s
              end,
              err = function(s)
                lines[#lines + 1] = s
                failed = true
              end,
            })
          local text = ("testing init %s\n%s"):format(root, table.concat(lines, "\n"))
          if failed or code ~= 0 then
            notify().error(text)
          else
            notify().info(text)
          end
          return
        end
        local result = require("testing.scaffold").init(root, {
          force = ctx.flags.force,
          plugin = ctx.flags.plugin,
          hooks = ctx.flags.hooks,
          workflow = ctx.flags.workflow,
        })
        M.report_init(root, result, ctx.flags)
        -- Kept setup files: asked once whether to replace them (Keep first), instead of leaving the person to type the
        -- whole command again with `--force`. Hooks are never offered (`--force` does not apply to them), and a run
        -- with `--force` already said what it wanted.
        if
          #result.skipped > 0
          and not ctx.flags.force
          and not ctx.flags.hooks
          and #vim.api.nvim_list_uis() > 0
        then
          local question = "Replace these existing files with the generated ones?\n\n"
            .. table.concat(result.skipped, "\n")
          M.ask(question, { "Keep", "Replace" }, function(index)
            if index ~= 2 then
              return
            end
            local again = require("testing.scaffold").init(root, {
              force = true,
              plugin = ctx.flags.plugin,
              hooks = false,
              workflow = ctx.flags.workflow,
            })
            M.report_init(root, again, { force = true, workflow = ctx.flags.workflow })
          end)
        end
      end,
    },
    {
      path = { "migrate" },
      desc = "Plan the move of a plugin repo to testing.nvim (dry-run; `apply` writes into a clean git tree)",
      args = {
        { name = "mode", type = M.TYPE_MIGRATE, optional = true },
        { name = "root", type = "DIR", optional = true },
      },
      flags = {
        {
          name = "fleet-root",
          type = "DIR",
          desc = "Folder of the *.nvim repos to resolve requires against",
        },
      },
      run = M.migrate,
    },
    {
      path = { "conformance" },
      desc = "Run the conformance checks K1..K17 on the project (report only unless --gate)",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = {
        {
          name = "gate",
          bool = true,
          desc = "Exit 1 when a check fails instead of only reporting",
        },
        {
          name = "only",
          type = "STRING",
          desc = "Run only these checks (ids like K1,K3)",
        },
        {
          name = "skip",
          type = "STRING",
          desc = "Leave out these checks (ids like K10)",
        },
        {
          name = "bridge",
          bool = true,
          desc = "Also compare with rules.nvim's own rule check, if installed",
        },
        {
          name = "markdown",
          bool = true,
          desc = "Print the report as Markdown instead of terminal lines",
        },
      },
      run = function(ctx)
        start("conformance", {
          root = M.resolve_root(ctx.args.root),
          flags = {
            raw = raw_args(ctx.flags, {
              bool = { "gate", "bridge", "markdown" },
              value = { "only", "skip" },
            }),
          },
        })
      end,
    },
    {
      path = { "surface" },
      desc = "List the plugin's keymaps, commands and autocmds and how much the specs exercised",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = {
        {
          name = "from",
          type = "FILE",
          desc = "Read what the specs exercised from this Result-IR file",
        },
        {
          name = "threshold",
          type = "STRING",
          desc = "Fail when the exercised ratio is below 0..1 (or kind=0..1)",
        },
        {
          name = "markdown",
          bool = true,
          desc = "Print the report as Markdown instead of a text table",
        },
        {
          name = "matrix",
          bool = true,
          desc = "Entries x spec files in an interactive view (text with --csv/--markdown)",
        },
        {
          name = "csv",
          bool = true,
          desc = "Print a tab separated table (with --matrix: the matrix)",
        },
        {
          name = "no-tags",
          bool = true,
          desc = "Do not count binding:/command: tags and -- @covers headers",
        },
      },
      run = function(ctx)
        local root = M.resolve_root(ctx.args.root)
        local raw = raw_args(ctx.flags, {
          bool = { "markdown", "matrix", "csv", "no-tags" },
          value = { "from", "threshold" },
        })
        -- `--matrix` alone is the interactive view: the child prints the report as JSON and the view shows its
        -- table; with `--csv` or `--markdown` the text goes to the output viewer as before
        local on_done
        if ctx.flags.matrix and not ctx.flags.csv and not ctx.flags.markdown then
          raw[#raw + 1] = "--json"
          on_done = function(verdict)
            require("testing.surface.view").show_verdict(verdict, root)
          end
        end
        start("surface", { root = root, flags = { raw = raw } }, on_done)
      end,
    },
    {
      path = { "budget" },
      desc = "Measure the performance budgets and compare them with the baseline",
      args = { { name = "root", type = "DIR", optional = true } },
      flags = {
        {
          name = "update",
          bool = true,
          desc = "Write the measured values as the new baseline",
        },
        {
          name = "allow-new",
          bool = true,
          desc = "Accept measured cases that have no baseline entry yet",
        },
        {
          name = "factor",
          type = "STRING",
          desc = "Allowed slowdown against the baseline as a factor (1-1000)",
        },
      },
      run = function(ctx)
        start("budget", {
          root = M.resolve_root(ctx.args.root),
          flags = {
            raw = raw_args(ctx.flags, { bool = { "update", "allow-new" }, value = { "factor" } }),
          },
        })
      end,
    },
    {
      path = { "cache", "stats" },
      desc = "Show the size and age of the result cache of the project",
      args = { { name = "root", type = "DIR", optional = true } },
      run = function(ctx)
        local root = M.resolve_root(ctx.args.root)
        ---The numbers of the editor: all there is for a repository whose `.testing.lua` nobody may execute.
        ---@param failed string|nil Why the child gave none, when it is not the trust gate.
        local function own(failed)
          local s, note = require("testing.cache").editor_stats(root)
          note = note or failed
          notify()[note and "warn" or "info"](
            ("result cache of %s: %d entr%s, %.1f KB (%s)%s"):format(
              root,
              s.entries,
              s.entries == 1 and "y" or "ies",
              s.bytes / 1024,
              s.dir,
              note and "\n" .. note or ""
            )
          )
        end
        -- in the child, which knows the folder as a run does; it only looks, so nobody is asked to trust anything
        local ok, err = M.start_child(
          "cache-stats",
          { root = root, trust_asked = true },
          function(verdict)
            if verdict.level == "info" then
              notify().info(verdict.message)
            else
              own(not verdict.refused and verdict.message or nil)
            end
          end
        )
        if not ok then
          own(("cannot start the test process: %s"):format(tostring(err)))
        end
      end,
    },
    {
      path = { "cache", "clear" },
      desc = "Delete the result cache of the project (it is regenerable: costs time, never correctness)",
      args = { { name = "root", type = "DIR", optional = true } },
      run = function(ctx)
        local root = M.resolve_root(ctx.args.root)
        -- in the child, as a run: only what executes `.testing.lua` knows the folder, and the trust gate is there
        local ok, err = M.start_child("cache-clear", { root = root }, function(verdict)
          if verdict.level == "info" then
            local cache = require("testing.cache")
            cache.forget({ root = root })
            cache.forget({ dir = verdict.cache_dir })
          end
          require("testing.bindings.child").show(verdict, "testing cache clear")
        end)
        if not ok then
          notify().error(("cannot start the test process: %s"):format(tostring(err)))
        end
      end,
    },
    {
      path = { "health" },
      desc = "Run :checkhealth testing",
      run = function()
        vim.cmd("checkhealth testing")
      end,
    },
    {
      path = { "config" },
      desc = "Show the effective configuration",
      run = function()
        notify().info(vim.inspect(require("testing.config").get()))
      end,
    },
    {
      path = { "ci" },
      desc = "Run the pipeline of the ci section (live view, quickfix on red); no profile: ci.default",
      args = { { name = "profile", type = M.TYPE_CI_PROFILE, optional = true } },
      flags = {
        {
          name = "step",
          type = M.TYPE_CI_STEPS,
          desc = "Only these steps (a partial run, no proof)",
        },
        { name = "keep-going", bool = true, desc = "Run every step even after a red one" },
        { name = "reuse", bool = true, desc = "Skip the suite when its stamp still verifies" },
        {
          name = "root",
          type = "DIR",
          desc = "The project root (default: found from the current buffer)",
        },
      },
      run = function(ctx)
        M.ci_run(ctx)
      end,
    },
    {
      path = { "lint" },
      desc = "Run the lint checks (stylua, luacheck, luals) on the changed files: quickfix and diagnostics",
      args = { { name = "check", type = M.TYPE_LINT_CHECK, optional = true, variadic = true } },
      flags = {
        {
          name = "file",
          type = M.TYPE_LINT_FILES,
          optional_value = true,
          bare_value = "%",
          repeatable = true,
          desc = "Only these files: bare the current buffer, --file=a,b named ones (repeatable)",
        },
        {
          name = "changed",
          bool = true,
          desc = "The files changed against HEAD and the untracked ones (default)",
        },
        { name = "all", bool = true, desc = "Everything the check covers in `testing ci`" },
        {
          name = "fix",
          bool = true,
          desc = "Rewrite what a check can fix (stylua), then check again",
        },
        {
          name = "root",
          type = "DIR",
          desc = "The project root (default: found from the current buffer)",
        },
      },
      run = function(ctx)
        M.lint_run(ctx)
      end,
    },
    {
      path = { "export" },
      desc = "Write the export folder testing-web reads (runs nothing; default folder: ci.export_dir)",
      args = { { name = "dir", type = "DIR", optional = true } },
      flags = {
        {
          name = "repos-root",
          type = "DIR",
          desc = "The repositories below this folder (default: ci.repos.roots)",
        },
        {
          name = "remote",
          type = "STRING",
          desc = "Ask GitHub for the CI state: always, never or ask (default: ci.export_remote)",
        },
      },
      run = function(ctx)
        M.export_run(ctx)
      end,
    },
    {
      path = { "ci", "repos" },
      desc = "Run the pipelines of the repositories of ci.repos one after the other (verify first)",
      flags = {
        {
          name = "force",
          bool = true,
          desc = "Run even a repository whose state is already proven",
        },
        {
          name = "refresh",
          bool = true,
          desc = "Rebuild the cached detection of the repositories",
        },
        { name = "jobs", type = "STRING", desc = "Repositories at the same time (1 to 16)" },
        { name = "profile", type = M.TYPE_CI_PROFILE, desc = "The profile of every repository" },
        {
          name = "keep-going",
          bool = true,
          desc = "Run every step of a repository after a red one",
        },
        { name = "reuse", bool = true, desc = "Skip a suite whose stamp still verifies" },
        {
          name = "repos-root",
          type = "DIR",
          desc = "Use this directory instead of ci.repos.roots",
        },
        {
          name = "export",
          type = "DIR",
          desc = "After the run, write the export folder of these repositories",
        },
        {
          name = "export-remote",
          type = "STRING",
          desc = "With --export: always, never or ask GitHub (default: ci.export_remote)",
        },
      },
      run = function(ctx)
        M.ci_repos(ctx)
      end,
    },
    {
      path = { "ci", "commit" },
      desc = "Check commits in their own snapshots against their parent (live view, quickfix: new findings only)",
      args = { { name = "rev", type = M.TYPE_COMMIT, optional = true, variadic = true } },
      flags = {
        { name = "range", type = "STRING", desc = "Every commit of a..b, oldest first" },
        { name = "since", type = "STRING", desc = "Every non-merge commit newer than this time" },
        {
          name = "repos-root",
          type = "DIR",
          desc = "With --since: every repository below this directory",
        },
        { name = "repos", bool = true, desc = "With --since: the repositories of ci.repos" },
        { name = "base", type = M.TYPE_COMMIT, desc = "Compare with this commit, not the parent" },
        {
          name = "profile",
          type = M.TYPE_CI_PROFILE,
          desc = "The profile to run instead of ci.default",
        },
        { name = "force", bool = true, desc = "Run again even when a result is kept" },
        {
          name = "quick",
          bool = true,
          desc = "Only the spec files the diff reaches (no proof of the tree)",
        },
        { name = "wsl", bool = true, desc = "Run the check in WSL2 (Windows)" },
        { name = "no-wsl", bool = true, desc = "Keep a --quick check on Windows, not in WSL2" },
        { name = "root", type = "DIR", desc = "The project root directory" },
      },
      run = function(ctx)
        M.ci_commit(ctx)
      end,
    },
    {
      path = { "sheet", "step" },
      desc = "Go through a test sheet step by step, as with a debugger (no sheet: pick one)",
      args = {
        {
          name = "sheet",
          type = "STRING",
          optional = true,
          desc = "A file, or an id or name below TESTS/sheets",
        },
      },
      flags = {
        { name = "headless", bool = true, desc = "No visible window for a browser sheet" },
        {
          name = "delay",
          type = "STRING",
          desc = "Milliseconds before each step that does not stop",
        },
        { name = "root", type = "DIR", desc = "The project root directory" },
      },
      run = function(ctx)
        M.sheet_step(ctx)
      end,
    },
    {
      path = { "ci", "status" },
      desc = "Show the last pipeline result of the project (steps, states, findings)",
      flags = { { name = "root", type = "DIR", desc = "The project root directory" } },
      run = function(ctx)
        M.ci_status(M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0)))
      end,
    },
    {
      path = { "ci", "verify" },
      desc = "Is this state already proven by a complete green run? (nothing runs)",
      flags = {
        {
          name = "profile",
          type = M.TYPE_CI_PROFILE,
          desc = "The profile whose proof is asked for",
        },
        {
          name = "allow-dirty",
          bool = true,
          desc = "Accept a working tree with uncommitted changes",
        },
        { name = "root", type = "DIR", desc = "The project root directory" },
      },
      run = function(ctx)
        M.ci_capture(
          ctx,
          { "verify" },
          { value = { "profile" }, bool = { "allow-dirty" } },
          "verify"
        )
      end,
    },
    {
      path = { "ci", "hook", "install" },
      desc = "Install the pre-push hook (verify first, then the fast profile)",
      flags = {
        {
          name = "run",
          type = M.TYPE_CI_PROFILE,
          desc = "The profile the hook runs (default: fast)",
        },
        {
          name = "verify",
          type = M.TYPE_CI_PROFILE,
          desc = "The profile whose proof is asked first",
        },
        {
          name = "auto-trust",
          bool = true,
          desc = "After a green hook, release the pushed commits for the runner guard",
        },
        {
          name = "no-snapshot",
          bool = true,
          desc = "Run the profile in the working tree instead of a snapshot",
        },
        {
          name = "all",
          bool = true,
          desc = "Every repository with a ci section below --repos-root (default $REPOS_DIR)",
        },
        { name = "repos-root", type = "DIR", desc = "Where --all looks (default $REPOS_DIR)" },
        { name = "root", type = "DIR", desc = "The project root directory" },
      },
      run = function(ctx)
        M.hook_install(ctx)
      end,
    },
    {
      path = { "ci", "hook", "remove" },
      desc = "Remove the pre-push hook installed by `ci hook install`",
      flags = { { name = "root", type = "DIR", desc = "The project root directory" } },
      run = function(ctx)
        M.ci_capture(ctx, { "hook", "remove" }, { value = {}, bool = {} }, "hook remove")
      end,
    },
    {
      path = { "release" },
      desc = "Release a commit for the self-hosted runner: choose, review what changed, confirm, re-run",
      args = {
        { name = "repo", type = "STRING", optional = true, desc = "owner/name (default: choose)" },
        { name = "sha", type = "STRING", optional = true, desc = "The commit (default: choose)" },
      },
      run = function(ctx)
        require("testing.bindings.release").run({
          root = M.resolve_root(nil, vim.api.nvim_buf_get_name(0)),
          repo = ctx.args.repo,
          sha = ctx.args.sha,
        })
      end,
    },
    {
      path = { "assistant" },
      desc = "Choose an assistant and start it (the release of a commit for the runner)",
      run = function()
        require("testing.bindings.release").assistant(
          M.resolve_root(nil, vim.api.nvim_buf_get_name(0))
        )
      end,
    },
    {
      path = { "act" },
      desc = "A finding (quickfix entry, cursor or a choice) to a task, a rule or the AI; the target's engine writes",
      flags = { { name = "root", type = "DIR", desc = "The project root directory" } },
      run = function(ctx)
        require("testing.bindings.act").run(
          M.resolve_root(ctx.flags.root, vim.api.nvim_buf_get_name(0))
        )
      end,
    },
    {
      path = { "doctor" },
      desc = "Show the project's resolved configuration and the dependency report",
      args = { { name = "root", type = "DIR", optional = true } },
      run = function(ctx)
        start("doctor", { root = M.resolve_root(ctx.args.root) })
      end,
    },
  })
end

---Register the argument types (live completion) with the composer.
---@param composer table
local function register_types(composer)
  local prefix = require("lib.nvim.bindings.usercmd.composer.argtypes").prefix
  composer.register_type(M.TYPE_REPORTER, {
    validate = function(raw)
      local names = require("testing.args").REPORTERS
      if vim.tbl_contains(names, raw) then
        return true, raw, nil
      end
      return false, nil, ("expected one of %s"):format(table.concat(names, "|"))
    end,
    complete = function(lead)
      return prefix(require("testing.args").REPORTERS, lead)
    end,
  })
  composer.register_type(M.TYPE_MIGRATE, {
    desc = "dry-run (default) or apply; any other word is read as the root",
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected dry-run, apply or a directory"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      local out = prefix(require("testing.migrate").MODES, lead)
      vim.list_extend(out, vim.fn.getcompletion(lead, "dir"))
      return out
    end,
  })
  composer.register_type(M.TYPE_CI_PROFILE, {
    desc = "a profile of the ci section of .testing.lua",
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected a profile name"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      local list =
        require("testing.ci.editor").list(M.resolve_root(nil, vim.api.nvim_buf_get_name(0)))
      return list and prefix(vim.tbl_keys(list.profiles), lead) or {}
    end,
  })
  composer.register_type(M.TYPE_COMMIT, {
    desc = "a commit: a revision (HEAD, a branch, a SHA); the latest commits are offered",
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected a revision"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      return prefix(M.recent_commits(M.resolve_root(nil, vim.api.nvim_buf_get_name(0))), lead)
    end,
  })
  composer.register_type(M.TYPE_CI_STEPS, {
    desc = "steps of the ci section, separated by commas",
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected step names"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      local list =
        require("testing.ci.editor").list(M.resolve_root(nil, vim.api.nvim_buf_get_name(0)))
      if not list then
        return {}
      end
      local head, tail = lead:match("^(.*,)([^,]*)$")
      head, tail = head or "", tail or lead
      local out = {}
      for _, name in ipairs(prefix(list.steps, tail)) do
        out[#out + 1] = head .. name
      end
      return out
    end,
  })
  composer.register_type(M.TYPE_LINT_CHECK, {
    desc = "a lint check: a step of the pipeline with a lint preset, or a lint preset",
    validate = function(raw)
      if not raw:match("^[%a_][%w_%-]*$") then
        return false, nil, "expected a check name"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      local names = vim.deepcopy(require("testing.ci.presets").lint_names())
      local list =
        require("testing.ci.editor").list(M.resolve_root(nil, vim.api.nvim_buf_get_name(0)))
      for _, name in ipairs(list and type(list.lint) == "table" and list.lint or {}) do
        if not vim.tbl_contains(names, name) then
          names[#names + 1] = name
        end
      end
      table.sort(names)
      return prefix(names, lead)
    end,
  })
  composer.register_type(M.TYPE_LINT_FILES, {
    desc = "files to lint, separated by commas (relative to the root, or absolute)",
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected file names"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      local head, tail = lead:match("^(.*,)([^,]*)$")
      head, tail = head or "", tail or lead
      local out = {}
      for _, name in ipairs(vim.fn.getcompletion(tail, "file")) do
        out[#out + 1] = head .. name
      end
      return out
    end,
  })
  composer.register_type(M.TYPE_SPEC, {
    validate = function(raw)
      if raw == "" then
        return false, nil, "expected a part of a spec file name"
      end
      return true, raw, nil
    end,
    complete = function(lead)
      return M.spec_candidates(M.resolve_root(), lead)
    end,
  })
end

---Register `:Testing`. Safe to call twice.
---@return boolean ok False when lib.nvim is missing; the error is shown once.
function M.register()
  -- the flag alone would lie once the command was removed again (a spec cleaning up after `setup()`)
  if registered and vim.fn.exists(":Testing") == 2 then
    return true
  end
  local ok, err = pcall(function()
    local composer = require("lib.nvim.bindings.usercmd.composer")
    register_types(composer)
    composer.verb("Testing", {
      desc = "testing.nvim: run, file, last, nearest, debug, failed, watch, list, init, migrate, conformance, surface, budget, ci, lint, cache, health, config, doctor",
      default = function()
        M.run_all({ args = {}, flags = {} })
      end,
      routes = M.routes(),
    })
  end)
  if not ok then
    -- lib.nvim itself is what failed to load, so its notifier is not an option here.
    vim.schedule(function()
      vim.notify(
        ("[testing] :Testing is unavailable: %s"):format(tostring(err)),
        vim.log.levels.WARN
      )
    end)
    return false
  end
  registered = true
  return true
end

return M
