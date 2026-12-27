---@module 'testing.run.project'
---@brief One `testing run` of a project: discovery, selection, order, the run, reporters, history, exit code.
---@description
--- The command-line layer (`testing.cli`) has already parsed the arguments, loaded `.testing.lua`,
--- resolved the dependencies and put them on the runtimepath. What is left, in this order:
---
---   1. the project's `minit` (when the file exists) runs in this editor, the way the old runners
---      `dofile`d their `minimal_init.lua`; a raise is exit code 3;
---   2. discovery (`testing.discover`): spec files, dialect per file, findings (NEW-48 legacy
---      places, symlinks, unknown dialects), the project's own `TESTS/run.lua` order;
---   3. selection and order (`testing.run.select`): `--file`, paths, `--lf`/`--ff` (history),
---      `--shuffle`/`--seed`; `--filter`/`--tags`/`--exclude-tags` are applied per case by the driver;
---   4. `--list`: print what would run, exit 0 (exit 2 when nothing is selected);
---   5. the run (`testing.run.inproc`, or the isolated driver for child editors: a child per file or per
---      case, see `testing.run.options`) under the exit guard (a spec cannot end the run with
---      `os.exit`). The guard layer is configured here by ONE adapter (`options.guard_config`);
---      `isolated = "soft"` adds the soft isolation (`testing.isolation`), which restores what a file
---      changed before the next file runs;
---   6. reporters (`testing.report`): the terminal gets the real IR (clickable paths), files and CI
---      output get the sanitized IR (placeholders, redaction, validated); a reporter that fails is
---      exit code 3;
---   7. history (`testing.history`) and the sentinel.
---
--- Exit codes: 0 green, 1 red (a failed/errored/timed-out case; under `--strict` also a skip or a
--- finding), 2 nothing to run / nothing selected, 3 infrastructure (minit, IR, reporter, driver).
---
--- Sentinel (`TESTING_OK`, or the name of `--sentinel`, printed last): only on exit 0 of a COMPLETE run
--- with no skipped case. A filtered, partial or skip-containing run prints a distinct last line instead.

local testing_paths = require("testing.paths")
local util = require("testing.report.util")

---@param s any
---@return string
local function safe(s)
  return util.defuse_command(util.clean(s, { bidi = true, c1 = true }))
end

local M = {}

M.EXIT_OK = 0
M.EXIT_FAILED = 1
M.EXIT_USAGE = 2
M.EXIT_INFRA = 3

---How the line of a run whose `--affected` / `--changed` / `--since` selection reached no spec file begins: nothing
---ran, exit 0, no Result-IR. `testing ci` reads it to tell that run from one that wrote no result.
M.NOTHING_AFFECTED_LINE = "no spec file is affected by the changes"

---@class Testing.Run.Services
---@field on_incomplete? fun(files: string[]) Told which spec files a stopped, partial or sharded run did not run to the end.
---@field out fun(s: string) stdout line sink
---@field budget_clock? fun(): number Seconds on a monotonic clock, for `--time-budget` (a seam for specs; default: `vim.uv.hrtime`).
---@field events_out? fun(line: string): boolean|nil Writer of `--events -` (the real stdout); `out` is then the stderr writer
---@field err fun(s: string) stderr line sink
---@field inproc? table `testing.run.inproc` (seam for specs)
---@field isolated? table `testing.run.isolated` (seam for specs)
---@field discover? table `testing.discover` (seam for specs)
---@field state_dir? string Overrides `stdpath('state')` (history).
---@field queue? Testing.Queue One heavy run at a time per machine (`testing.queue`); set by the command-line entry only.
---@field cache_dir? string Overrides `stdpath('cache')` (the result cache, specs).
---@field cache? table Replaces `testing.cache` (specs).
---@field heartbeat? fun(opts?: table): Testing.Heartbeat Replaces `testing.run.heartbeat.new` (specs).
---@field running_file? string Where the running spec files are written (`testing ci --state-dir`).
---@field audit_salt? string Fixes which hits a fractional `--cache-audit` picks (specs).
---@field affected? Testing.Run.AffectedSeams Replaces single seams of the affected selection (specs).
---@field color? boolean Overrides the colour decision of the terminal reporter.
---@field env? table<string, string|nil> The environment names that choose the reporter (`TESTING_REPORTER`, `TESTING_AGENT`, `AI_AGENT`, `CLAUDECODE`); only the entry script sets it.
---@field script? string Path of the entry script, for the `rerun:` line of the agent reporter.
---@field trust? Testing.Trust.Ctx Arms the workspace trust gate for one `testing.cli.main` (only the entry script).

local guard_count = 0

---A spec must not end the run on its own: `os.exit` raises inside the spec (so that file becomes an
---`error` case and the run goes on), and quitting the editor any other way (`:qa!`, `:cquit`)
---is reported as "run did not complete" with exit code 3. Exit code 0 alone is therefore never
---the result of an aborted run. Returns the function that removes the guard again.
---The autocmd group is unique per call so that a nested run (a spec of this very project calling
---`main`) cannot clear the guard of the run around it.
---@return fun() release
function M.guard_exit()
  local real_exit = os.exit
  rawset(os, "exit", function(code)
    error(
      ("os.exit(%s) called by a spec while the run is active; refused"):format(tostring(code)),
      2
    )
  end)
  guard_count = guard_count + 1
  local group = vim.api.nvim_create_augroup("TestingRunGuard" .. guard_count, { clear = true })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- a spec that fires `VimLeavePre` itself (`nvim_exec_autocmds`) is not the editor quitting:
      -- `v:exiting` is only set while the editor really exits
      if vim.v.exiting == vim.NIL then
        return
      end
      io.stderr:write(
        "testing: run did not complete: the editor was quit while specs were running\n"
      )
      pcall(function()
        require("testing.run.events").abort()
      end)
      -- the reaper of the children (`VimLeavePre` as well) was hooked later than this: `os.exit` is before its turn, and
      -- a stopped run (Ctrl-C, SIGTERM) left its children running up to the limit of their file
      local child = package.loaded["testing.child"]
      if type(child) == "table" and child.kill_all then
        pcall(child.kill_all)
      end
      real_exit(M.EXIT_INFRA)
    end,
  })
  return function()
    rawset(os, "exit", real_exit)
    pcall(vim.api.nvim_del_augroup_by_id, group)
  end
end

---@param s string
---@return string
local function slashes(s)
  return (s:gsub("\\", "/"))
end

---`--file` / positional path: project-relative form of a path the user typed.
---@param root string
---@param p string
---@return string
local function rel_path_arg(root, p)
  p = slashes(p):gsub("^%./", ""):gsub("/+$", "")
  local r = root:gsub("/+$", "")
  if p:sub(1, #r + 1):lower() == (r .. "/"):lower() then
    p = p:sub(#r + 2)
  end
  return p
end

---Case ids, finding messages and paths come from the project under test (hostile text): control
---characters, bidi marks and invalid UTF-8 never reach a log as they are (no `::error::` line
---smuggled in through a newline, no terminal escape).
---@param sel Testing.Discover.Finding
---@return string
local function finding_line(sel)
  return safe(("finding [%s %s] %s"):format(sel.rule, sel.severity, sel.message))
end

---Print the findings (data of the discovery) after the report, where a reader of the log sees them.
---@param findings Testing.Discover.Finding[]
---@param out fun(s: string)
local function print_findings(findings, out)
  if #findings == 0 then
    return
  end
  out("")
  for _, f in ipairs(findings) do
    out(finding_line(f))
  end
end

---Absolute path of the project's `minit` when the file exists.
---@param root string
---@param cfg Testing.ProjectConfig
---@return string|nil
local function minit_path(root, cfg)
  if type(cfg.minit) ~= "string" then
    return nil
  end
  local path = root .. "/" .. cfg.minit
  local stat = vim.uv.fs_stat(path)
  if not (stat and stat.type == "file") then
    return nil
  end
  return path
end

---Run the `minit` file of the project, if there is one. A headless runner (the CLI host) keeps `+`/`*` in
---the process first (`testing.child.clipboard`; the minit may replace it); an editor with a UI is the user's
---and keeps its clipboard.
---@param root string
---@param cfg Testing.ProjectConfig
---@return boolean ok
---@return string|nil err
local function run_minit(root, cfg)
  local clipboard = require("testing.child.clipboard")
  local installed, why = clipboard.install()
  if not installed and why == clipboard.ALREADY_RAN then
    -- the host touched + or * before the run: the specs of this run write the user's clipboard
    io.stderr:write("testing: note: the fake clipboard is not in place: ", why, "\n")
  end
  local path = minit_path(root, cfg)
  if not path then
    return true, nil
  end
  local release = M.guard_exit()
  local ok, err = pcall(dofile, path)
  release()
  if not ok then
    return false, ("minit %s failed: %s"):format(cfg.minit, tostring(err))
  end
  return true, nil
end

---Run `fn` in the environment the keys of a run are computed in: the test-environment defaults in and the `minit` of
---the project run. A `minit` puts directories on the runtime path that no `deps` entry names, and a key looks at that
---path; `testing verify` and `testing explain` compute keys without running a spec and would otherwise key against a
---bare runtime path (a stamp that is always `changed`, an explanation about another key than the run's). The defaults
---go out again on every exit path; an error of `fn` is raised again after that.
---@param plan Testing.Cli.RunPlan
---@param run_opts Testing.Run.Options
---@param fn fun()
---@return boolean ok False when the `minit` failed: `fn` did not run.
---@return string|nil err
function M.with_minit(plan, run_opts, fn)
  local restore = require("testing.run.options").apply_first_run_default(run_opts.disable_first_run)
  local mok, merr = run_minit(plan.root, plan.project)
  if not mok then
    restore()
    return false, merr
  end
  local ok, err = pcall(fn)
  restore()
  if not ok then
    error(err, 0)
  end
  return true, nil
end

---@param args Testing.Args
---@param cfg Testing.ProjectConfig
---@return { case_ms: integer|nil, file_ms: integer|nil }
local function timeouts_of(args, cfg)
  return {
    case_ms = args.case_timeout_ms or cfg.timeouts.case_ms,
    file_ms = args.file_timeout_ms or cfg.timeouts.file_ms,
  }
end

---The reporters to run on the real IR and on the sanitized one.
---@param args Testing.Args
---@param effective? string The reporter `resolve_reporter` chose (option, `TESTING_REPORTER`, agent environment).
---@param env? table<string, string|nil> The environment of the entry point (`sv.env`): in GitHub Actions a run without the
---github reporter still gets its n/a warning (`only_na`), so a live check that stopped running shows on the run page.
---@return string stdout_reporter `term` (default), `github`, `junit`, `json` or `agent`
---@return Testing.Report.Spec[] sanitized_specs
local function reporter_plan(args, effective, env)
  local primary = effective or args.reporter or "term"
  local sanitized = {}
  if primary == "github" then
    sanitized[#sanitized + 1] = { name = primary }
  elseif primary == "junit" then
    -- the document goes to the log of a CI runner: no workflow command in it (a report file keeps the text)
    sanitized[#sanitized + 1] = { name = primary, opts = { defuse = true } }
  end
  if args.github and primary ~= "github" then
    sanitized[#sanitized + 1] = { name = "github" }
  end
  if
    primary ~= "github"
    and not args.github
    and type(env) == "table"
    and env.GITHUB_ACTIONS == "true"
  then
    sanitized[#sanitized + 1] = { name = "github", opts = { only_na = true, summary = false } }
  end
  if args.junit then
    local path = testing_paths.root(args.junit)
    sanitized[#sanitized + 1] = { name = "junit", path = path }
  end
  return primary, sanitized
end

---The stdout reporter of this run: `--reporter`, `TESTING_REPORTER`, an agent environment, else `term`
---(see `testing.report.agent.choose`; the environment comes from the entry point through `sv.env`).
---@param args Testing.Args
---@param sv Testing.Run.Services
---@return string|nil reporter
---@return string|nil err A usage problem (exit code 2).
---@return string|nil how
function M.resolve_reporter(args, sv)
  local name, err, how = require("testing.report.agent").choose(args.reporter, sv.env)
  if err then
    return nil, err
  end
  name = name or "term"
  if name ~= "agent" and (args.format ~= nil or args.agent_budget ~= nil) then
    return nil, "--format and --agent-budget belong to the agent reporter (--reporter agent)"
  end
  return name, nil, how
end

---Options of the agent reporter: the flags, and the command a `rerun:` line starts with.
---@param sv Testing.Run.Services
---@param args Testing.Args
---@return table opts
local function agent_options(sv, args)
  local o = { budget = args.agent_budget, format = args.format }
  if type(sv.script) == "string" and sv.script ~= "" then
    -- the script path is data like any other word of the line: quoted for both shells (a path with a space)
    local path = vim.fn.fnamemodify(sv.script, ":."):gsub("\\", "/")
    o.command = "nvim -n -i NONE --headless -u NONE -l "
      .. (require("testing.report.agent").shell_quote(path) or "<script>")
  end
  return o
end

---@param sv Testing.Run.Services
---@return table opts Terminal reporter options.
local function term_options(sv, args, ncases)
  local term = require("testing.report.term")
  local color = sv.color
  if color == nil then
    color = term.use_color({
      is_tty = vim.uv.guess_handle(1) == "tty",
      env = {
        NO_COLOR = vim.env.NO_COLOR,
        FORCE_COLOR = vim.env.FORCE_COLOR,
        CLICOLOR_FORCE = vim.env.CLICOLOR_FORCE,
      },
    })
  end
  local durations = 0
  if args.durations ~= nil then
    durations = args.durations == 0 and math.max(ncases, 1) or args.durations
  end
  return { color = color, durations = durations }
end

---One line of the captured output of a child, made safe for a terminal and a CI log: control
---characters (ESC, OSC and CSI sequences, BEL, bare CR) and bidi overrides become a visible `\xNN` /
---`\u{NNNN}` (the spec's own `print` must not be able to clear the screen, retitle the window, or
---forge a link), and a leading `::` (a GitHub workflow command such as `::error::` or
---`::stop-commands::`) is written as `\x3A:` so that no runner executes it, whatever a reporter does with the
---indent later (the runner trims Unicode whitespace as well, see `util.defuse_command`); every `##[` (the legacy
---command form, read anywhere in a line) is written `#\x23[`. One physical line.
---@param line string
---@return string
local function safe_output_line(line)
  return util.defuse_command(util.clean(line, { bidi = true, c1 = true }))
end

---Plain text for any line of the run's own diagnostics (`--profile`, the cache line): see `safe_output_line`.
---@param line string
---@return string
function M.safe_line(line)
  return safe_output_line(line)
end

---The captured output of a child, as the lines printed before the report: capped, one header.
---@param rel string
---@param text string
---@return string
local function output_block(rel, text)
  local lines = {}
  for line in (text:gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  local max = 200
  local shown = lines
  if #lines > max then
    shown = vim.list_slice(lines, 1, max / 2)
    shown[#shown + 1] = ("... %d line(s) omitted (the red cases keep the tail) ..."):format(
      #lines - max
    )
    vim.list_extend(shown, vim.list_slice(lines, #lines - max / 2 + 1, #lines))
  end
  local out = { safe(("output of %s:"):format(rel)) }
  for _, l in ipairs(shown) do
    out[#out + 1] = "  " .. safe_output_line(l)
  end
  return table.concat(out, "\n")
end

---Under `assertions = "warn"` a case that asserts nothing passes; the terminal says how many and which
---(the IR carries them as `no_assertions` assertions and a note, but nobody reads the IR of a green run).
---@param res Testing.Result
---@param out fun(s: string)
local function print_unasserted(res, out)
  local ids = util.unasserted_ids(res)
  if #ids == 0 then
    return
  end
  local shown = math.min(#ids, 10)
  out(('\n%d case(s) passed without asserting anything (assertions = "warn"):'):format(#ids))
  for i = 1, shown do
    out(safe("  " .. ids[i]))
  end
  if #ids > shown then
    out(("  ... and %d more"):format(#ids - shown))
  end
end

---Under `assertions = "warn"` a busted file without a registered case is a skip with a warning; the
---terminal names the files (a skip is never silent, and `--strict` makes it red).
---@param res Testing.Result
---@param out fun(s: string)
local function print_no_case(res, out)
  local files = util.no_case_files(res)
  if #files == 0 then
    return
  end
  out(
    ('\n%d file(s) registered no case on this platform (assertions = "warn", skipped):'):format(
      #files
    )
  )
  for i = 1, math.min(#files, 10) do
    out(safe("  " .. files[i]))
  end
  if #files > 10 then
    out(("  ... and %d more"):format(#files - 10))
  end
end

---@class Testing.Run.VerdictInput
---@field plan Testing.Cli.RunPlan
---@field sv Testing.Run.Services
---@field report Testing.Inproc.Report
---@field total integer Spec files discovered.
---@field selected integer Spec files selected for the run.
---@field selection string|nil What narrowed the files (affected flag).
---@field case_selection boolean A case filter, tag selection or `--lf` applied.
---@field flaky_cases? integer Cases `--allow-flaky` counted as green after a retry.
---@field deliberate? integer Files `--skip-uncacheable` left out on purpose.
---@field err fun(s: string)

---The three-valued verdict of the run (`testing.report.verdict`), with the last green run and what changed
---since when the run is red. Never raises: what cannot be read is a note.
---@param o Testing.Run.VerdictInput
---@return Testing.Verdict
local function run_verdict(o)
  local verdict_mod = require("testing.report.verdict")
  local args, root = o.plan.args, o.plan.root
  local report = o.report
  local pieces = {}
  if o.selection then
    pieces[#pieces + 1] = o.selection
  end
  if args.shard then
    pieces[#pieces + 1] = ("--shard %d/%d"):format(args.shard.index, args.shard.count)
  elseif #args.paths > 0 then
    pieces[#pieces + 1] = "path"
  end
  if #args.file > 0 then
    pieces[#pieces + 1] = "--file"
  end
  local facts = {
    exit_code = report.exit_code,
    files_total = o.total,
    files_selected = o.selected,
    files_cached = report.files_cached or 0,
    files_unrun = report.files_unrun or 0,
    files_unrun_budget = report.files_unrun_budget or 0,
    files_deliberate = o.deliberate or 0,
    cases_total = #o.report.result.cases,
    cases_skipped = report.skipped or 0,
    cases_na = report.na or 0,
    selection = #pieces > 0 and table.concat(pieces, ", ") or nil,
    case_selection = o.case_selection,
    flaky_cases = o.flaky_cases,
  }
  if report.exit_code ~= M.EXIT_OK then
    local green = require("testing.run.green")
    local lok, rec, note = pcall(green.load, root, { state_dir = o.sv.state_dir })
    if lok and note then
      o.err("testing: note: " .. note)
    end
    if lok and rec then
      facts.last_green = { ts = rec.ts, sha = rec.sha }
      local cok, files, cnote =
        pcall(green.changed_since, root, rec, { run = o.sv.affected and o.sv.affected.run or nil })
      if cok and files then
        facts.changed_since = verdict_mod.changed_since_of(files)
      elseif cok and cnote then
        o.err("testing: note: last green run: what changed since cannot be listed: " .. cnote)
      end
    end
  end
  return verdict_mod.build(facts)
end

---Execute one run of a project.
---@param plan Testing.Cli.RunPlan
---@param sv Testing.Run.Services
---@return integer exit_code
function M.execute(plan, sv)
  local raw_err = sv.err
  -- every diagnostic line passes `util.clean` and the guard against a workflow command (`::` at the start), one
  -- physical line at a time: only the first line of a message carries the `testing: ` prefix, a later one may
  -- start with text from the code under test (the id of a case with a newline in it)
  local function err(s)
    for line in (tostring(s) .. "\n"):gmatch("(.-)\n") do
      raw_err(safe_output_line(line))
    end
  end
  local options_mod = require("testing.run.options")
  local run_opts = options_mod.of(plan)

  -- the test-environment defaults go in before the minit and come out again on every exit path
  local restore_first_run = options_mod.apply_first_run_default(run_opts.disable_first_run)
  -- surface tracking (`surface.track = true`) goes in before the minit too: a minit may call `setup()`
  local tracker
  if run_opts.surface and not plan.args.list then
    if run_opts.pool.reuse then
      err(
        "testing: note: surface tracking is not active with the warm pool (--pool-reuse): no case carries `surface`"
      )
      run_opts.surface = nil
    else
      local tok, t = pcall(function()
        return require("testing.surface.track").hook_runner(run_opts.surface)
      end)
      if tok then
        tracker = t
      else
        err("testing: note: surface tracking could not be installed: " .. tostring(t))
        run_opts.surface = nil
      end
    end
  end
  -- `--events`: the stream is a convenience, never part of the verdict (`testing.run.events`)
  local ev
  if plan.args.events and not plan.args.list then
    local e, eerr = require("testing.run.events").open(plan.args.events, function(msg)
      err("testing: note: --events stopped: " .. msg)
    end, sv.events_out)
    if e then
      ev = e
    else
      err("testing: note: " .. tostring(eerr))
    end
  end
  local ok, code = pcall(M.execute_run, plan, sv, run_opts, err, ev)
  if ev then
    ev:done(ok and code or M.EXIT_INFRA, ev.result)
    ev:close()
  end
  if tracker then
    local left = tracker:uninstall()
    if type(left) == "table" and #left > 0 then
      err("testing: note: surface tracking could not undo: " .. table.concat(left, ", "))
    end
  end
  restore_first_run()
  if not ok then
    error(code, 0)
  end
  return code
end

---`--lf` / `--ff`: keep only the remembered failures, or run them first.
---@param args table
---@param sv Testing.Run.Services
---@param root string
---@param files table[]
---@param err fun(s: string)
---@return table[] files
---@return table|nil lf_by_file Remembered failures by file, set when `--lf` narrowed the set.
---@return table remembered Remembered failures by file (empty without `--lf`/`--ff`).
local function apply_history(args, sv, root, files, err)
  local select_mod = require("testing.run.select")
  local lf_by_file
  local remembered = {}
  if args.lf or args.ff then
    local history = require("testing.history")
    local hist = history.load(root, { state_dir = sv.state_dir })
    for _, note in ipairs(hist.notes) do
      err("testing: note: " .. note)
    end
    local by_file = select_mod.group_failed(hist.failed)
    remembered = by_file
    if args.lf then
      local only = {}
      for _, f in ipairs(files) do
        if by_file[f.rel] then
          only[#only + 1] = f
        end
      end
      if #only == 0 then
        err("testing: note: --lf: no remembered failure for the selected files, running them all")
      else
        files = only
        lf_by_file = by_file
      end
    end
    if args.ff then
      files = select_mod.failed_first(files, function(f)
        return f.rel
      end, by_file)
    end
  end
  return files, lf_by_file, remembered
end

---`--order priority`: orders the selected files, never filters them.
---@param args table
---@param sv Testing.Run.Services
---@param root string
---@param cfg table
---@param ordered table[] Every discovered file (the history of the order covers all of them).
---@param files table[] The selected files.
---@param err fun(s: string)
---@return table[] files
---@return table|nil order_info
local function apply_priority_order(args, sv, root, cfg, ordered, files, err)
  local order_info
  if args.order == "priority" then
    local order_mod = require("testing.run.order")
    local specs, rels = {}, {}
    for _, f in ipairs(ordered) do
      specs[#specs + 1] = f.rel
    end
    for _, f in ipairs(files) do
      rels[#rels + 1] = f.rel
    end
    local history, changed, graph, onotes = order_mod.facts({
      root = root,
      specs = specs,
      roots = cfg.roots,
      state_dir = sv.state_dir,
      affected = sv.affected and sv.affected.affected or nil,
      select_over = sv.affected,
      no_cache = args.no_cache == true,
    })
    for _, note in ipairs(onotes) do
      err("testing: note: order: " .. note)
    end
    local by_rel = {}
    for _, f in ipairs(files) do
      by_rel[f.rel] = f
    end
    local list, info, signal = order_mod.priority(rels, history, changed, graph)
    if not signal then
      err(
        "testing: note: order: nothing tells the files apart (no remembered failure, no change, no run state): discovery order kept"
      )
    end
    files = {}
    for _, rel in ipairs(list) do
      files[#files + 1] = by_rel[rel]
    end
    order_info = info
  end
  return files, order_info
end

---`--isolated=case` degrades to a child per file for every dialect but busted: say so once.
---@param run_opts Testing.Run.Options
---@param files table[]
---@param err fun(s: string)
local function note_degraded_isolation(run_opts, files, err)
  local options_mod = require("testing.run.options")
  local degraded = 0
  for _, f in ipairs(files) do
    local _, note = options_mod.isolation_of(run_opts, f)
    if note then
      degraded = degraded + 1
    end
  end
  if degraded > 0 then
    err(
      ("testing: note: --isolated=case: %d spec file(s) are not busted (one case per file) and run as one child per file"):format(
        degraded
      )
    )
  end
end

---`--list`: print the cases that would run, without running them.
---@param ctx { inproc: table, root: string, files: table[], selector: table, lf: table|nil, timeouts: table, order_info: table|nil, findings: table, total: integer, out: fun(s: string), err: fun(s: string) }
---@return integer exit_code
local function list_cases(ctx)
  local out, err, root, files, findings = ctx.out, ctx.err, ctx.root, ctx.files, ctx.findings
  local order_info, total = ctx.order_info, ctx.total
  local items = ctx.inproc.list({
    root = root,
    files = files,
    selector = ctx.selector,
    lf = ctx.lf,
    timeouts = ctx.timeouts,
  })
  if #items == 0 then
    err("testing: no case matches the selection")
    return M.EXIT_USAGE
  end
  local nfiles, seen = 0, {}
  for _, it in ipairs(items) do
    if not seen[it.file] then
      seen[it.file] = true
      nfiles = nfiles + 1
      local oi = order_info and order_info[it.file]
      if oi then
        out(safe(("order %d  %s  (%s)"):format(oi.rank, it.file, oi.reason)))
      end
    end
    out(safe(("%s%s"):format(it.id, it.note and ("  (" .. it.note .. ")") or "")))
  end
  print_findings(findings, out)
  out(("%d case(s) in %d of %d spec file(s) would run"):format(#items, nfiles, total))
  return M.EXIT_OK
end

---Step 7: what the run leaves for the next one: the history, the last result per case, the run state and
---the last green run. A convenience: a failure to write is a note, never the verdict.
---@param ctx { root: string, sv: Testing.Run.Services, err: fun(s: string), res: Testing.Result, report: table, selector: table, lf: table|nil, known: table, discovered_at: integer, stat_before: table, verdict: table, infra_failed: boolean }
local function record_run_state(ctx)
  local root, sv, err, res, report = ctx.root, ctx.sv, ctx.err, ctx.res, ctx.report
  local selector, known, stat_before, verdict =
    ctx.selector, ctx.known, ctx.stat_before, ctx.verdict
  local lf_by_file, infra_failed = ctx.lf, ctx.infra_failed
  local full = not selector.active and lf_by_file == nil and not report.stopped
  local ran_files = {}
  if full then
    for _, c in ipairs(res.cases) do
      ran_files[c.file] = true
    end
  end
  local hok, herr = pcall(function()
    local rok, rerr, rnote = require("testing.history").record(
      root,
      res,
      { ran_files = ran_files, known_files = known },
      { state_dir = sv.state_dir }
    )
    if not rok then
      err("testing: note: history not updated: " .. tostring(rerr))
    elseif rnote then
      err("testing: note: " .. rnote)
    end
  end)
  if not hok then
    err("testing: note: history not updated: " .. tostring(herr))
  end
  -- the last result per case, for what shows it (explorer, hover, ...): merged over partial runs, never the verdict
  local sok, serr = pcall(function()
    local rok, rerr = require("testing.state").record(root, res, {
      ran_files = ran_files,
      known_files = known,
      known_time = ctx.discovered_at,
      partial = not full,
      stat = function(_, file)
        return stat_before[file]
      end,
    }, { state_dir = sv.state_dir })
    if not rok then
      err("testing: note: result not stored: " .. tostring(rerr))
    end
  end)
  if not sok then
    err("testing: note: result not stored: " .. tostring(serr))
  end
  -- the log of what ran when (`testing history`), also a run that stopped or broke: that it happened is what it is for
  local lok, lerr, lwhy = pcall(function()
    local runlog = require("testing.runlog")
    return runlog.append(
      root,
      -- a whole run of the suite: `--file` and a path narrow what is discovered, not the selector, so ask the verdict
      runlog.entry_of_run(res, {
        verdict = verdict.kind,
        full = full and verdict.files ~= nil and verdict.files.selected >= verdict.files.total,
      }),
      { state_dir = sv.state_dir }
    )
  end)
  if not lok or not lerr then
    err("testing: note: run log not updated: " .. tostring(lok and lwhy or lerr))
  end
  -- what `--order priority` and a red verdict need next time: when each file ran, how long it took, the last full green run
  if not infra_failed then
    local state_ok, state_err = pcall(function()
      local rok, rerr = require("testing.run.order").record_state(root, res, {
        state_dir = sv.state_dir,
        partial = selector.active or lf_by_file ~= nil,
        known_files = known,
      })
      if not rok then
        err("testing: note: " .. tostring(rerr))
      end
      if verdict.kind == "green" then
        local gok, gerr = require("testing.run.green").record(root, res, {
          state_dir = sv.state_dir,
          run = sv.affected and sv.affected.run or nil,
        })
        if not gok then
          err("testing: note: " .. tostring(gerr))
        end
      end
    end)
    if not state_ok then
      err("testing: note: run state not updated: " .. tostring(state_err))
    end
  end
end

---The stdout reporter and its report files of one run: the lines of a stdout reporter are held until every
---report file is in place (`emit`, `flush`, `render`), and `infra_failed` says that one could not be built.
---@param ctx { args: table, sv: Testing.Run.Services, root: string, res: Testing.Result, verdict: Testing.Verdict, primary: string, reports: table, out: fun(s: string), err: fun(s: string) }
---@return { infra_failed: boolean, emit: function, flush: fun(why?: string), render: fun(shown: Testing.Verdict) }
local function new_printer(ctx)
  local args, sv, root, res, verdict = ctx.args, ctx.sv, ctx.root, ctx.res, ctx.verdict
  local primary, reports, out, err = ctx.primary, ctx.reports, ctx.out, ctx.err
  local printer = { infra_failed = false }

  ---@param outputs Testing.Report.Output[]
  ---@param errors string[]
  ---@param sink? fun(line: string) Where the lines of a stdout reporter go (default: stdout now).
  local function emit(outputs, errors, sink)
    sink = sink or out
    for _, o in ipairs(outputs) do
      if not o.path and not o.err then
        for _, line in ipairs(o.lines) do
          sink(line)
        end
      end
    end
    for _, e in ipairs(errors) do
      err("testing: " .. e)
      printer.infra_failed = true
    end
  end

  -- The first line of the agent reporter says "exit 0" or "exit 1": it is printed only once every report file
  -- (`--json`, `--junit`) is written, because a failed write turns the exit code into 3 and the line would lie.
  local held = {}
  ---@param why? string Why the run did not complete (set: the held lines are replaced by one INFRA line).
  local function flush_primary(why)
    if why and primary == "agent" then
      -- ONE line, whatever `why` holds (an IR that failed validation names the offending ids on several lines, ids of
      -- the code under test): the first line of the report is the verdict, the rest is on stderr (`err` above)
      local text = tostring(why)
      local first = text:match("^[^\r\n]*") or ""
      why = safe(first ~= text and (first .. " ...") or first)
      if args.format == "jsonl" then
        out(require("lib.nvim.json").encode({
          kind = "infra",
          exit_code = M.EXIT_INFRA,
          message = why,
        }) --[[@as string]])
      else
        out(("INFRA | %s | exit %d"):format(why, M.EXIT_INFRA))
      end
    else
      for _, line in ipairs(held) do
        out(line)
      end
    end
    held = {}
  end

  ---Render the stdout reporter (`term`, `agent`) into `held`, for the verdict it is to show. It is the verdict of the
  ---run, except for a `testing stamp` run that exits 1 without a red case (the stamp, see below).
  ---@param shown Testing.Verdict
  local function render_primary(shown)
    local reporter_opts = primary == "term" and term_options(sv, args, #res.cases)
      or agent_options(sv, args)
    -- the agent report names a file with everything it had to leave out, so that nobody has to run it again
    local full_file
    if primary == "agent" and reporter_opts.format ~= "jsonl" then
      full_file = require("testing.history").dir(root, { state_dir = sv.state_dir })
        .. "/last-failures.md"
      reporter_opts.full_file = full_file
    end
    res.run.verdict = shown
    -- the real IR, like `term`: paths are made relative by the reporter itself
    local outputs, errors = reports.run_reporters(res, {
      reporters = { primary },
      defaults = { [primary] = reporter_opts },
    })
    res.run.verdict = verdict
    held = {}
    emit(outputs, errors, function(line)
      held[#held + 1] = line
    end)
    if full_file then
      local cut = false
      for _, line in ipairs(held) do
        cut = cut or line:find("^more: ") ~= nil
      end
      if cut then
        res.run.verdict = shown
        local full = vim.tbl_extend(
          "force",
          {},
          reporter_opts,
          { budget = 2 ^ 30, full_file = false }
        )
        local text = table.concat(require("testing.report.agent").render(res, full), "\n") .. "\n"
        res.run.verdict = verdict
        pcall(require("lib.nvim.fs.write.atomic"), full_file, text, { mkdirp = true })
      end
    end
  end

  printer.emit = emit
  printer.flush = flush_primary
  printer.render = render_primary
  return printer
end

---The sentinel: the last line, only for the verdict `green` (a complete run, nothing skipped, stopped or accepted as
---flaky). Any other run says in one line why it is not one; the text of a partial run comes from the verdict itself
---(`verdict.reasons`). The agent reporter says the same in its first line (`GREEN` only where this prints the
---sentinel) and prints neither.
---@param ctx { args: table, report: table, verdict: Testing.Verdict, selector: table, lf: table|nil, files: table[], total: integer, selection_label: string|nil, out: fun(s: string) }
local function print_sentinel(ctx)
  local args, report, verdict, out = ctx.args, ctx.report, ctx.verdict, ctx.out
  local selector, files, total, selection_label =
    ctx.selector, ctx.files, ctx.total, ctx.selection_label
  local lf_by_file = ctx.lf
  local partial_files = #files < total
  local no_case_filter = not selector.active and lf_by_file == nil
  if verdict.kind == "green" then
    out("\n" .. (args.sentinel or "TESTING_OK"))
  elseif selection_label and no_case_filter and partial_files then
    out(
      ("\npartial run: %d of %d spec files (%s; no sentinel)"):format(
        #files,
        total,
        selection_label
      )
    )
  elseif partial_files and no_case_filter then
    out(("\npartial run: %d of %d spec files (no sentinel)"):format(#files, total))
  elseif partial_files or not no_case_filter then
    out("\npartial run: a selection (--filter, --tags, --lf, a path) applied (no sentinel)")
  elseif report.skipped > 0 then
    out(("\n%d case(s) skipped: a skip is never green (no sentinel)"):format(report.skipped))
  else
    -- a stop (`--maxfail`), an accepted flaky case: the verdict names the reasons
    out(("\npartial run: %s (no sentinel)"):format(table.concat(verdict.reasons or {}, "; ")))
  end
end

---What follows the report: the findings, the lists of a retry, a stop or a spent time budget, the cache summary
---and the timing line. A machine format keeps stdout clean: its notes go to stderr.
---@param ctx { args: table, inproc: table, prep: table, res: Testing.Result, report: table, retry_info: table|nil, primary: string, quiet: boolean, findings: table, out: fun(s: string), err: fun(s: string) }
local function print_trailer(ctx)
  local args, inproc, prep, res, report = ctx.args, ctx.inproc, ctx.prep, ctx.res, ctx.report
  local retry_info, primary, quiet = ctx.retry_info, ctx.primary, ctx.quiet
  local findings, out, err = ctx.findings, ctx.out, ctx.err
  local cached_mod = require("testing.run.cached")
  print_findings(findings, out)
  if primary == "term" then
    for _, note in ipairs(util.said_notes(res)) do
      out(safe(note))
    end
    print_unasserted(res, out)
    print_no_case(res, out)
  end
  if retry_info then
    -- flaky is never silent: the list is part of the output (stderr when stdout belongs to a machine format)
    for _, line in ipairs(require("testing.run.retry").lines(retry_info)) do
      if primary == "term" then
        out(safe(line))
      else
        err("testing: note: " .. safe(line))
      end
    end
  end
  local unrun_budget = report.files_unrun_budget or 0
  if report.stopped and report.files_unrun - unrun_budget > 0 and not quiet then
    -- the failures the stop counted: what is red now plus what a retry made green (`--allow-flaky`)
    local stopped_at = report.failed
      + ((retry_info and retry_info.allow_flaky) and #retry_info.flaky or 0)
    out(
      ("\nstopped after %d failure(s) (--maxfail %d): %d file(s) not run"):format(
        stopped_at,
        args.maxfail or stopped_at,
        report.files_unrun - unrun_budget
      )
    )
  end
  if unrun_budget > 0 and not quiet then
    out(
      ("\nbudget: %d file(s) not run (--time-budget %s ran out)"):format(
        unrun_budget,
        args.time_budget_text or "?"
      )
    )
  end
  local cache_line = cached_mod.summary_line(prep)
  if cache_line then
    -- the reasons carry names from the project's files (environment variables, modules): plain text only
    cache_line = safe_output_line(cache_line)
    if primary == "term" then
      out("\n" .. cache_line)
    else
      err("testing: note: " .. cache_line)
    end
    -- the findings of `--cache-audit` (`cache.stale_pass`): file, what differs, the first key lines
    for _, line in ipairs(cached_mod.audit_lines(prep)) do
      line = safe_output_line(line)
      if primary == "term" then
        out(line)
      else
        err("testing: " .. line)
      end
    end
  end
  if args.timings and not quiet then
    -- file names come from the project under test
    local timing = safe(inproc.timing_line(res))
    out((cache_line and primary == "term") and timing or ("\n" .. timing))
  end
end

---The report data of the run: the sanitized IR (when a report needs it), the lines of the sanitized spec
---reporters and the `--json` file. A report that cannot be built or written ends the run with exit 3: the second
---result is then the exit code (and the held lines are flushed as one INFRA line).
---@param ctx { args: table, root: string, res: Testing.Result, inproc: table, reports: table, printer: table, primary: string, sanitized_specs: string[], out: fun(s: string), err: fun(s: string) }
---@return string|nil json_text The sanitized IR as JSON (nil when no report needed it).
---@return string[] spec_lines
---@return integer|nil exit_code Set when the run ends here.
local function write_reports(ctx)
  local args, root, res, inproc, reports = ctx.args, ctx.root, ctx.res, ctx.inproc, ctx.reports
  local printer, primary, sanitized_specs, out, err =
    ctx.printer, ctx.primary, ctx.sanitized_specs, ctx.out, ctx.err
  local emit, flush_primary = printer.emit, printer.flush
  local need_ir = #sanitized_specs > 0 or primary == "json" or args.json ~= nil
  local ir, json_text
  if need_ir then
    local serr
    ir, json_text, serr = inproc.sanitize(res, root)
    if not ir then
      err("testing: " .. tostring(serr))
      flush_primary("the report could not be built: " .. tostring(serr))
      return nil, {}, M.EXIT_INFRA
    end
    if type(ir.warnings) == "table" and #ir.warnings > 0 then
      err(
        ("testing: note: the IR carries %d privacy warning(s) (see `warnings`)"):format(
          #ir.warnings
        )
      )
    end
  end
  local spec_lines = {}
  if #sanitized_specs > 0 then
    local outputs, errors =
      reports.run_reporters(ir --[[@as Testing.Result]], { reporters = sanitized_specs })
    emit(outputs, errors, function(line)
      spec_lines[#spec_lines + 1] = line
    end)
  end
  local json_failed
  if args.json then
    local path = testing_paths.root(args.json)
    local wrote, werr =
      require("lib.nvim.fs.write.atomic")(path, json_text --[[@as string]], { mkdirp = true })
    if not wrote then
      err(("testing: cannot write %s: %s"):format(path, tostring(werr)))
      json_failed = ("cannot write %s"):format(util.clean(path))
    end
  end
  if json_failed then
    flush_primary(json_failed)
    for _, line in ipairs(spec_lines) do
      out(line)
    end
    return json_text, spec_lines, M.EXIT_INFRA
  end
  return json_text, spec_lines, nil
end

---`testing stamp`: a stamp only for the verdict `green`; a run that earned none exits 1 (asked for, not given).
---Only a run whose reports are all in place is stamped (a failed report file is exit 3, and a stamp is proof). The
---step comes BEFORE the first line of the report is printed: that line says "exit 0" or "exit 1" and `GREEN` only
---where the sentinel is printed, so it has to know. The report files (`--json`, `--junit`, `--github`) are written
---by then and describe the cases; they say nothing about the stamp, which shows in the exit code, in the stderr
---line `stamp: not written` and in the verdict of the stdout reporters (`term`, `agent`), rendered again here.
---@param ctx { plan: Testing.Cli.RunPlan, sv: Testing.Run.Services, run_opts: Testing.Run.Options, ordered: table[], disc: table, stamp_pre: any, res: Testing.Result, verdict: Testing.Verdict, printer: table, primary: string, code: integer, err: fun(s: string) }
---@return integer code The exit code (1 when a stamp was asked for and not given).
local function apply_stamp(ctx)
  local plan, sv, run_opts, ordered, disc = ctx.plan, ctx.sv, ctx.run_opts, ctx.ordered, ctx.disc
  local res, verdict, printer, primary, err =
    ctx.res, ctx.verdict, ctx.printer, ctx.primary, ctx.err
  local code, stamp_pre = ctx.code, ctx.stamp_pre
  if plan.stamp and not printer.infra_failed then
    local sok, stamped = pcall(require("testing.stamp.write").after_run, {
      plan = plan,
      sv = sv,
      run_opts = run_opts,
      ordered = ordered,
      disc = disc,
      pre = stamp_pre,
      res = res,
      verdict = verdict,
      err = err,
    })
    if not sok then
      err("testing: stamp: not written: " .. tostring(stamped))
    end
    if not (sok and stamped) and code == M.EXIT_OK then
      code = M.EXIT_FAILED
      if primary == "term" or primary == "agent" then
        printer.render(require("testing.report.verdict").stamp_refused(verdict))
      end
    end
  end
  return code
end

---What the run says before the reports: its notes, the findings of a file without a case, the soft isolation
---totals and the held output of the red files. A run without any case ends here (exit 2).
---@param ctx { report: table, soft: table|nil, held_output: table[], err: fun(s: string) }
---@return integer|nil exit_code Set when the run ends here.
local function say_run_notes(ctx)
  local report, soft, held_output, err = ctx.report, ctx.soft, ctx.held_output, ctx.err
  for _, note in ipairs(report.notes or {}) do
    err("testing: note: " .. note)
  end
  for _, f in ipairs(report.unattached or {}) do
    -- findings of a file that has no case to carry them (everything filtered out, ...)
    err(safe(("testing: guard [%s %s] %s"):format(f.guard, f.severity, f.message)))
  end
  if soft then
    local t = soft:totals()
    if t.leaky_files > 0 then
      err(
        ("testing: note: soft isolation: %d of %d file(s) changed state (%d difference(s) restored, %d not restorable)"):format(
          t.leaky_files,
          t.files,
          t.restored,
          t.unrestored
        )
      )
    end
  end
  local res = report.result
  if #held_output > 0 then
    local red = {}
    for _, c in ipairs(res.cases) do
      if c.status ~= "pass" and c.status ~= "skip" and c.status ~= "xfail" then
        red[c.file or ""] = true
      end
    end
    for _, h in ipairs(held_output) do
      if red[h.rel] then
        err(output_block(h.rel, h.text))
      end
    end
  end
  if #res.cases == 0 then
    if (report.files_unrun_budget or 0) > 0 and report.files_run == 0 then
      err("testing: the --time-budget ran out before the first spec file started; nothing ran")
    else
      err("testing: no case matched the selection; nothing ran")
    end
    return M.EXIT_USAGE
  end
  return nil
end

---Most children without a proof (`--linked-tmp`) and red cases a run names that ends for it.
M.MAX_UNPROVEN = 20

---`--linked-tmp`: the children of the run that did not prove that their temp folder goes through the link, on stderr.
---Such a run has no result; its red cases are named, because they can be the reason (a child that died at its start).
---@param plan Testing.Cli.RunPlan
---@param report table
---@param err fun(s: string)
---@return string|nil why Set when a proof is missing.
local function linked_proof(plan, report, err)
  local missing, proven, early = plan.linked:missing()
  if #missing == 0 then
    err(
      ("testing: note: --linked-tmp: %d child editor(s), every temp folder through the link%s"):format(
        proven,
        early > 0 and (" (%d more killed before they were up)"):format(early) or ""
      )
    )
    return nil
  end
  local why = ("--linked-tmp: %d of %d child editor(s) without a proof that the temp folder goes through the link"):format(
    #missing,
    #missing + proven
  )
  err("testing: " .. why .. "; this run has no result")
  local function name(list, more)
    for i = 1, math.min(#list, M.MAX_UNPROVEN) do
      err("testing:   " .. list[i])
    end
    if #list > M.MAX_UNPROVEN then
      err(("testing:   ... and %d more %s"):format(#list - M.MAX_UNPROVEN, more))
    end
  end
  name(missing, "without a proof")
  local red = {}
  for _, c in ipairs(report.result.cases) do
    if c.status ~= "pass" and c.status ~= "skip" and c.status ~= "xfail" then
      local message = type(c.error) == "table" and tostring(c.error.message or "") or ""
      for _, a in ipairs(message == "" and c.assertions or {}) do
        if a.ok == false then
          message = tostring(a.msg or "")
          break
        end
      end
      red[#red + 1] = ("red: %s  %s"):format(tostring(c.id), message:match("^[^\r\n]*"))
    end
  end
  name(red, "red")
  return why .. " (named on stderr)"
end

---`--linked-tmp`: the first selected file that would run in this editor although the editor's own temp folder is not
---behind the link (nil: none, or the editor's is).
---@param plan Testing.Cli.RunPlan
---@param run_opts Testing.Run.Options
---@param files table[]
---@return string|nil rel
local function outside_link(plan, run_opts, files)
  if not plan.linked or plan.linked.own_ok then
    return nil
  end
  for _, f in ipairs(files) do
    if require("testing.run.options").isolation_of(run_opts, f) == "none" then
      return f.rel
    end
  end
  return nil
end

---The body of `M.execute`, split off so the editor's globals are restored on every exit path.
---@param plan Testing.Cli.RunPlan
---@param sv Testing.Run.Services
---@param run_opts Testing.Run.Options
---@param err fun(s: string)
---@param ev? Testing.Events.Emitter The `--events` stream of this run.
---@return integer exit_code
function M.execute_run(plan, sv, run_opts, err, ev)
  local out = sv.out
  local args, root, cfg = plan.args, plan.root, plan.project
  local inproc = sv.inproc or require("testing.run.inproc")
  local select_mod = require("testing.run.select")
  local options_mod = require("testing.run.options")
  local reporter_name, reporter_err = M.resolve_reporter(args, sv)
  if not reporter_name then
    err("testing: " .. tostring(reporter_err))
    return M.EXIT_USAGE
  end
  local mok, merr = run_minit(root, cfg)
  if not mok then
    err("testing: " .. tostring(merr))
    return M.EXIT_INFRA
  end

  -- 2. discovery
  local discover = sv.discover or require("testing.discover")
  local disc = discover.discover(
    root,
    { roots = cfg.roots, dialect = cfg.dialect, spec_pattern = cfg.spec_pattern }
  )
  local ordered, order_notes = discover.order(disc)
  for _, note in ipairs(order_notes) do
    err("testing: note: " .. note)
  end
  local total = #ordered
  local known = {}
  for _, f in ipairs(ordered) do
    known[f.rel] = true
  end
  -- a spec file written after this moment is not in `known`: the store keeps the moment with the list
  local discovered_at = os.time()

  -- 3. selection by file / path
  local selector = select_mod.new({
    file = args.file,
    filter = args.filter,
    tags = args.tags,
    exclude_tags = args.exclude_tags,
  })
  local path_args = {}
  for _, p in ipairs(args.paths) do
    path_args[#path_args + 1] = rel_path_arg(root, p)
  end
  local files = {}
  for _, f in ipairs(ordered) do
    local keep = selector.file_ok(f.rel)
    if keep and #path_args > 0 then
      keep = false
      for _, p in ipairs(path_args) do
        if f.rel == p or f.rel:sub(1, #p + 1) == p .. "/" then
          keep = true
          break
        end
      end
    end
    if keep then
      files[#files + 1] = f
    end
  end
  if #files == 0 then
    local why = {}
    if #args.file > 0 then
      why[#why + 1] = "matching " .. table.concat(args.file, ", ")
    end
    if #path_args > 0 then
      why[#why + 1] = "below " .. table.concat(path_args, ", ")
    end
    err(
      ("testing: no *_spec.lua file found in %s%s"):format(
        root,
        #why > 0 and (" " .. table.concat(why, " ")) or ""
      )
    )
    return M.EXIT_USAGE
  end

  -- 3b. --changed / --since / --affected: only the specs the changes can reach (never the default in CI)
  local selection_label
  do
    local sel, aerr = require("testing.run.cached").select_affected(
      plan,
      ordered,
      files,
      vim.tbl_extend("keep", sv.affected or {}, { cache_dir = sv.cache_dir })
    )
    if aerr then
      err("testing: " .. aerr)
      return M.EXIT_USAGE
    end
    if sel then
      for _, note in ipairs(sel.notes) do
        err("testing: note: " .. note)
      end
      -- the consumers (`--consumers`): a hint about OTHER repositories, printed on stdout for `--list` (that
      -- is the answer) and as notes otherwise; it has no part in what runs here
      for _, line in ipairs(sel.cross or {}) do
        if args.list then
          out(M.safe_line(line))
        else
          err("testing: note: " .. M.safe_line(line))
        end
      end
      if #sel.files < #files then
        selection_label = sel.label
      end
      files = sel.files
      if #files == 0 then
        out(
          (
            M.NOTHING_AFFECTED_LINE
            .. " (%s): nothing ran. This is not a green run (no sentinel); run without %s to run everything"
          ):format(sel.label, sel.label:match("^%-%-%a+"))
        )
        return M.EXIT_OK
      end
    end
  end

  -- 3c. the workstation runs no whole suite, also when the selection widened by itself
  if not args.list then
    local wide = require("testing.machine").wide_refusal(#files, total)
    if wide then
      err("testing: " .. wide)
      return M.EXIT_USAGE
    end
  end

  -- history: --lf / --ff
  local lf_by_file, remembered
  files, lf_by_file, remembered = apply_history(args, sv, root, files, err)

  -- order: priority (orders, never filters: the set of files is the one selected above)
  local order_info
  files, order_info = apply_priority_order(args, sv, root, cfg, ordered, files, err)

  -- order: shuffle
  local seed
  if args.shuffle then
    seed = args.seed or select_mod.fresh_seed()
    files = select_mod.shuffle(files, seed)
    if args.ff then
      files = select_mod.failed_first(files, function(f)
        return f.rel
      end, remembered)
    end
    out(("shuffle: seed %d (repeat with --shuffle --seed %d)"):format(seed, seed))
  end

  -- the selector of the driver needs the header tags of a file (cached there)
  local header_cache = {}
  selector = select_mod.new({
    filter = args.filter,
    tags = args.tags,
    exclude_tags = args.exclude_tags,
    header_tags = function(rel)
      if header_cache[rel] == nil then
        header_cache[rel] = select_mod.file_header_tags(root .. "/" .. rel)
      end
      return header_cache[rel]
    end,
  })
  local timeouts = timeouts_of(args, cfg)
  local findings = disc.findings

  -- 4. list
  if args.list then
    return list_cases({
      inproc = inproc,
      root = root,
      files = files,
      selector = selector,
      lf = lf_by_file,
      timeouts = timeouts,
      order_info = order_info,
      findings = findings,
      total = total,
      out = out,
      err = err,
    })
  end

  if args.skip_uncacheable and require("testing.run.fast").in_ci(sv.env and sv.env.CI) then
    -- a run that leaves files out must never stand in for the full run that CI is for (`docs/CACHE.md`)
    err("testing: --skip-uncacheable is refused when CI is set: CI runs every file")
    return M.EXIT_USAGE
  end

  -- What each selected file looked like BEFORE it ran: the stored result belongs to that version of the file. A stat
  -- taken afterwards would call a result current that ran against the text from before a save made during the run.
  local stat_before = {}
  for _, f in ipairs(files) do
    stat_before[f.rel] = require("testing.state").stat(root, f.rel)
  end

  -- 5. run: in this editor, or (per file, see `testing.run.options`) in a child editor of its own
  local release = M.guard_exit()
  if ev then
    -- the plan (files in run order, an estimate of the cases): a convenience, a failure to build it is a plain `run_start`
    local pok, plan_info = pcall(require("testing.run.plan").build, root, files)
    ev:start({
      project = vim.fs.basename(root),
      files_total = total,
      files_selected = #files,
      files = pok and plan_info.files or nil,
      estimates = pok and plan_info.estimates or nil,
    })
  end
  local common = {
    root = root,
    files = files,
    argv = plan.argv,
    selector = selector,
    lf = lf_by_file,
    maxfail = args.maxfail,
    seed = seed,
    timeouts = timeouts,
    findings = findings,
    strict = args.strict,
    assertions = run_opts.assertions,
    -- the guard layer (`testing.guard`, optional) is configured from ONE adapter; with no such module
    -- the runner measures nothing and says so in the notes of the cases
    guard_cfg = options_mod.guard_config(run_opts, { root = root, seed = seed }),
  }
  if ev then
    common.on_file_start = function(rel)
      ev:file_start(rel)
    end
    common.on_case = function(case)
      ev:case(case)
    end
  end
  local soft
  if options_mod.is_soft(run_opts) then
    -- `isolated = "soft"`: what a file changed is restored before the next one; `guards.state` decides
    -- whether a leak is reported (warn), fails the case (error) or is only undone (off)
    local mode = run_opts.guards.state
    soft = require("testing.isolation").new({
      keep = run_opts.soft_keep,
      severity = (mode == "warn" or mode == "error") and mode or nil,
      -- with a guard layer its `state` guard names every leak per case: this layer then reports only
      -- what it could not restore
      report_restored = not require("testing.run.guards").available(),
    })
    common.soft = soft
  end
  note_degraded_isolation(run_opts, files, err)
  -- `testing stamp`: the stamp is about the inputs the specs were given, so they are taken now, before any spec
  -- runs (what a spec or an editor changes during the run is then seen after it, and the stamp is refused)
  local stamp_pre
  if plan.stamp then
    stamp_pre = require("testing.stamp.write").before_run({
      plan = plan,
      sv = sv,
      run_opts = run_opts,
      ordered = ordered,
      disc = disc,
    })
  end
  -- the result cache: a file whose inputs are byte-identical to an earlier green run does not run
  local cached_mod = require("testing.run.cached")
  local prep = cached_mod.prepare({
    plan = plan,
    run_opts = run_opts,
    files = files,
    selector = selector,
    lf = lf_by_file,
    findings = findings,
    seed = seed,
    cache_dir = sv.cache_dir,
    cache = sv.cache,
    state_dir = sv.state_dir,
    audit_salt = sv.audit_salt,
    getenv = sv.affected and sv.affected.getenv or nil,
  })
  if prep.why_off then
    err("testing: note: cache not used: " .. prep.why_off)
  end
  for _, note in ipairs(prep.notes or {}) do
    err("testing: note: " .. safe_output_line(note))
  end
  -- `--skip-uncacheable`: the files without a cache key are left out on purpose; the verdict says so (never `green`)
  local deliberate, dropped = 0, {}
  if args.skip_uncacheable then
    if prep.mode == "off" then
      err("testing: note: --skip-uncacheable: no cache is in use, nothing is left out")
    else
      -- only a file without a KEY (what it reads or does): one the discovery has a finding for must still run and
      -- say so, and one that failed last time is exactly the one that must not be left out
      local kept = {}
      for _, f in ipairs(prep.run_files) do
        local red_before = order_info and order_info[f.rel] and order_info[f.rel].stage == "red"
        if prep.keyless and prep.keyless[f.rel] and not red_before then
          deliberate = deliberate + 1
          dropped[f.rel] = true
        else
          kept[#kept + 1] = f
        end
      end
      prep.run_files = kept
      if #kept == 0 and deliberate > 0 and vim.tbl_count(prep.hits) == 0 then
        release()
        err(
          ("testing: --skip-uncacheable left out all %d spec file(s) (none has a cache key, none is cached): nothing ran"):format(
            deliberate
          )
        )
        return M.EXIT_USAGE
      end
    end
  end
  common.files = prep.run_files
  local outside = outside_link(plan, run_opts, prep.run_files)
  if outside then
    release()
    err(
      ("testing: --linked-tmp: nothing ran: %s runs in the runner's own editor, and %s. Neovim made that folder before the runner could name another one: set XDG_RUNTIME_DIR to an existing folder (it then waits), or give every file a child (--isolated file)"):format(
        outside,
        tostring(plan.linked.own_why)
      )
    )
    return M.EXIT_INFRA
  end
  -- `--time-budget`: the clock runs from here; asked before a file starts, never while one runs
  if args.time_budget then
    local clock = sv.budget_clock or function()
      return vim.uv.hrtime() / 1e9
    end
    local budget_t0 = clock()
    common.out_of_budget = function()
      return clock() - budget_t0 >= args.time_budget
    end
  end
  -- `testing fast`: one interim finding when the likely specs (phase 1) are done; the verdict of the run replaces it
  if args.fast and not (order_info and args.order == "priority") then
    err(
      "testing: note: fast: only --order priority tells the likely files; no interim finding with another order"
    )
  elseif args.fast and order_info then
    local fast_mod = require("testing.run.fast")
    local in_order = {}
    for _, f in ipairs(files) do
      if not dropped[f.rel] then
        in_order[#in_order + 1] = f.rel
      end
    end
    local early_primary = reporter_plan(args, reporter_name)
    local phase = fast_mod.tracker({
      phase1 = fast_mod.phase1(in_order, order_info),
      hits = prep.hits,
      emit = function(s)
        local line = safe(fast_mod.line(s))
        -- the agent reporter's first stdout line is its verdict, a JSON or JUnit document owns stdout: the
        -- interim finding goes to stderr there, and to the event stream everywhere
        if early_primary == "term" then
          out(line)
        else
          err(line)
        end
        if ev then
          ev:emit("phase_done", {
            phase = 1,
            verdict = s.kind,
            specs = s.specs,
            from_cache = s.cached,
            ran = s.ran,
            failed = s.failed,
          })
        end
      end,
    })
    -- the case event goes out first, so the stream reads: the cases of the likely files, then `phase_done`
    local prev_case = common.on_case
    common.on_case = function(case)
      if prev_case then
        prev_case(case)
      end
      phase:case(case)
    end
    common.on_file_done = function(rel)
      phase:file_done(rel)
    end
    phase:begin()
  end
  -- a run that is quiet for a while says what it waits for (`testing.run.heartbeat`): the files still running
  local hb = (sv.heartbeat or require("testing.run.heartbeat").new)({ file = sv.running_file })
  hb:phase(("running %d spec file(s)"):format(#prep.run_files))
  do
    local prev_start, prev_case, prev_done =
      common.on_file_start, common.on_case, common.on_file_done
    common.on_file_start = function(rel)
      hb:file_start(rel)
      if prev_start then
        prev_start(rel)
      end
    end
    common.on_case = function(case)
      hb:beat()
      if prev_case then
        prev_case(case)
      end
    end
    common.on_file_done = function(rel)
      hb:file_done(rel)
      if prev_done then
        prev_done(rel)
      end
    end
  end
  hb:start()
  -- a green file is stored soon after it finished: a run that is ended before its end keeps it. Not with
  -- `--linked-tmp`, where a file counts only once every child of the run has given its proof
  local live = not plan.linked
      and cached_mod.live(prep, {
        cache = sv.cache,
        cache_dir = sv.cache_dir,
        root = root,
        run_id = require("testing.core.result").make_run_id(),
      })
    or nil
  if live then
    local prev_case, prev_done = common.on_case, common.on_file_done
    common.on_case = function(case)
      prev_case(case)
      live.case(case)
    end
    common.on_file_done = function(rel)
      prev_done(rel)
      live.file_done(rel)
    end
    common.on_tick = live.tick
  end
  ---@type { rel: string, text: string }[]
  local held_output = {}
  local ok, report
  if #prep.run_files == 0 then
    ok, report = true, cached_mod.empty_report(plan, seed)
  elseif options_mod.any_isolated(run_opts, prep.run_files) then
    local prepend, append, child_env = options_mod.child_rtp(plan)
    common.child_env = child_env
    common.options = run_opts
    common.selector_spec =
      { filter = args.filter, tags = args.tags, exclude_tags = args.exclude_tags }
    common.rtp_prepend, common.rtp = prepend, append
    common.minit = minit_path(root, cfg)
    -- what a spec prints is set aside; the report below shows it for the files that are red (TESTING_SHOW_OUTPUT=1
    -- shows it for every file, as it arrives)
    local show_all = (sv.env and sv.env.TESTING_SHOW_OUTPUT or vim.env.TESTING_SHOW_OUTPUT) == "1"
    common.on_output = function(rel, text)
      if show_all then
        err(output_block(rel, text))
      else
        held_output[#held_output + 1] = { rel = rel, text = text }
      end
    end
    if args.order == "slowest-first" and (run_opts.jobs or 1) > 1 then
      -- the children start in this order; the IR stays in file order (`testing.run.slowest`)
      local weights, wnotes = require("testing.run.slowest").weights(root, cfg, sv.state_dir)
      for _, note in ipairs(wnotes) do
        err("testing: note: order: " .. note)
      end
      common.dispatch_weights = weights
    elseif args.order == "slowest-first" then
      err(
        "testing: note: order: slowest-first needs --jobs 2 or more (one child at a time runs in file order)"
      )
    end
    ok, report = pcall((sv.isolated or require("testing.run.isolated")).run, common)
  else
    if args.order == "slowest-first" then
      err(
        "testing: note: order: slowest-first changes only when child editors start (--isolated file|case with --jobs 2 or more); nothing to order here"
      )
    end
    ok, report = pcall(inproc.run, common)
  end
  if live then
    live.stop()
  end
  local retry_info
  if ok and args.retry_failed then
    -- `--retry-failed`: a red case runs again; one that passes is flaky and the run stays red
    local retry_mod = require("testing.run.retry")
    local function rerun(list)
      local again = vim.tbl_extend("force", common, { files = list, findings = {} })
      -- not part of the table above: a nil field does not exist there, so `common.maxfail` would stay. A rerun
      -- that stops at the threshold may never reach the case it is there for (it is then "missing", not flaky)
      again.maxfail = nil
      -- a rerun is not budgeted either: it exists to settle the red cases of the run
      again.out_of_budget = nil
      local runner = inproc
      if options_mod.any_isolated(run_opts, list) then
        runner = sv.isolated or require("testing.run.isolated")
      end
      local rok, rreport = pcall(runner.run, again)
      if not rok then
        return nil, tostring(rreport)
      end
      return rreport
    end
    local rok, rinfo = pcall(retry_mod.apply, report, {
      retries = args.retry_failed,
      allow_flaky = args.allow_flaky,
      strict = args.strict,
      files = prep.run_files,
      rerun = rerun,
      bad = inproc.BAD,
    })
    if rok then
      retry_info = rinfo
    else
      err("testing: note: --retry-failed did not run: " .. tostring(rinfo))
    end
  end
  release()
  hb:stop()
  if not ok then
    err("testing: internal error: " .. tostring(report))
    return M.EXIT_INFRA
  end
  if plan.linked then
    -- before the cache, the report and the history: what such a run says must be neither read nor remembered
    local unproven = linked_proof(plan, report, err)
    if unproven then
      plan.unproven = true
      new_printer({
        args = args,
        sv = sv,
        root = root,
        res = report.result,
        -- `flush` with a reason prints that reason alone and reads no verdict
        ---@diagnostic disable-next-line: missing-fields
        verdict = {},
        primary = (reporter_plan(args, reporter_name, sv.env)),
        reports = require("testing.report"),
        out = out,
        err = err,
      }).flush(unproven)
      return M.EXIT_INFRA
    end
  end
  if prep.mode ~= "off" then
    local fok, ferr = pcall(
      cached_mod.finish,
      prep,
      report,
      { cache = sv.cache, cache_dir = sv.cache_dir, root = root, state_dir = sv.state_dir }
    )
    if not fok then
      err("testing: note: the cache could not be merged into the report: " .. tostring(ferr))
      return M.EXIT_INFRA
    end
  end
  if ev then
    -- a file that came from the cache ran no case: its cases are announced here
    for _, c in ipairs(report.result.cases) do
      if c.cached then
        ev:case(c, true)
      end
    end
  end
  local notes_exit =
    say_run_notes({ report = report, soft = soft, held_output = held_output, err = err })
  if notes_exit then
    return notes_exit
  end
  local res = report.result
  -- 6. reporters
  if order_info then
    -- the files ran in priority order; the IR (and every report) stays in discovery order
    local discovery = {}
    for _, f in ipairs(ordered) do
      discovery[#discovery + 1] = f.rel
    end
    require("testing.run.order").restore(res, discovery)
  end
  local primary, sanitized_specs = reporter_plan(args, reporter_name, sv.env)
  local reports = require("testing.report")
  local code = report.exit_code
  -- who compares two runs (`testing ci commit`) has to know which files this one says nothing about
  local stopped_short = (report.files_unrun or 0) > 0 or report.stopped or deliberate > 0
  if sv.on_incomplete and (stopped_short or plan.sharded_out) then
    local complete, hits = report.files_complete or {}, prep.hits or {}
    -- the files of the other shards (`--shard`), then the selected ones a stop or a left-out case cut short
    local incomplete = vim.list_extend({}, plan.sharded_out or {})
    for _, f in ipairs(stopped_short and files or {}) do
      if not complete[f.rel] and not hits[f.rel] then
        incomplete[#incomplete + 1] = f.rel
      end
    end
    sv.on_incomplete(incomplete)
  end
  -- the verdict is part of the IR (`run.verdict`): every reporter and the `--json` file say the same thing
  local verdict = run_verdict({
    plan = plan,
    sv = sv,
    report = report,
    total = total,
    selected = #files,
    selection = selection_label,
    case_selection = selector.active or lf_by_file ~= nil,
    flaky_cases = (retry_info and retry_info.allow_flaky) and #retry_info.flaky or 0,
    deliberate = deliberate,
    err = err,
  })
  res.run.verdict = verdict
  if ev then
    ev.result = res
  end
  local quiet = primary == "agent"

  local printer = new_printer({
    args = args,
    sv = sv,
    root = root,
    res = res,
    verdict = verdict,
    primary = primary,
    reports = reports,
    out = out,
    err = err,
  })
  local flush_primary, render_primary = printer.flush, printer.render
  if primary == "term" or primary == "agent" then
    render_primary(verdict)
  end
  local json_text, spec_lines, report_exit = write_reports({
    args = args,
    root = root,
    res = res,
    inproc = inproc,
    reports = reports,
    printer = printer,
    primary = primary,
    sanitized_specs = sanitized_specs,
    out = out,
    err = err,
  })
  if report_exit then
    return report_exit
  end

  code = apply_stamp({
    plan = plan,
    sv = sv,
    run_opts = run_opts,
    ordered = ordered,
    disc = disc,
    stamp_pre = stamp_pre,
    res = res,
    verdict = verdict,
    printer = printer,
    primary = primary,
    code = code,
    err = err,
  })
  flush_primary(printer.infra_failed and "a report file could not be written (see stderr)" or nil)
  for _, line in ipairs(spec_lines) do
    out(line)
  end
  if primary == "json" then
    -- one JSON line on a log: a `##[` in a case name or a message is written with the JSON escape, which a
    -- consumer decodes to the original text (the `--json` file is no log and stays as it is)
    out(util.defuse_command(json_text --[[@as string]], true))
  end

  print_trailer({
    args = args,
    inproc = inproc,
    prep = prep,
    res = res,
    report = report,
    retry_info = retry_info,
    primary = primary,
    quiet = quiet,
    findings = findings,
    out = out,
    err = err,
  })

  -- 7. history, state, run state (what they remember is the normal run: a file that is green or red with
  -- `--linked-tmp` says nothing about it)
  if not plan.linked then
    record_run_state({
      root = root,
      sv = sv,
      err = err,
      res = res,
      report = report,
      selector = selector,
      lf = lf_by_file,
      known = known,
      discovered_at = discovered_at,
      stat_before = stat_before,
      verdict = verdict,
      infra_failed = printer.infra_failed,
    })
  end

  if printer.infra_failed then
    return M.EXIT_INFRA
  end

  if code == M.EXIT_OK and not quiet then
    print_sentinel({
      args = args,
      report = report,
      verdict = verdict,
      selector = selector,
      lf = lf_by_file,
      files = files,
      total = total,
      selection_label = selection_label,
      out = out,
    })
  end
  return code
end

return M
