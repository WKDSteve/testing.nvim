---@module 'testing.sheet.run'
-- @cache-env NVIM_MACHINE_ROLE TESTING_ALLOW_WORKSTATION REPOS_DIR
---@brief `testing sheets run --task <id>`: run the test sheets of one task now and write the result into it.
---@description
--- The way from a live-check task to its result without running a whole suite: the sheets of the given roots
--- that name the task (`task = "<area/slug>"`, a sheet that does not load too) run here, one child editor each,
--- and with `--tasks <vault>` their state goes into the task's block as `testing sheets report --tasks` writes
--- it (`testing.sheet.tasks.sync`). tasks.nvim's `:Tasks sheet-run` calls this command; the two plugins meet
--- only on the command line and the block.
---
--- * The roots are `--root <dir>` (repeatable), else the task's area as a repository: `$REPOS_DIR/<area>`,
---   else `<vault>/../<area>`; with `--tasks` also the projects the task's block names (it is written whole).
--- * Each root passes the workspace trust gate (`testing.trust`) first: a sheet runs the project's minimal init.
--- * A missing snapshot is a failure, as on CI (`ci = true`): a run from a task never writes a reference image.
--- * On the workstation (`NVIM_MACHINE_ROLE=workstation`) only manual sheets run (`engine = "manual"`: questions, no
---   process), decided after every sheet of the run is loaded as data; any other sheet, or one that does not load,
---   refuses the whole run, unless `TESTING_ALLOW_WORKSTATION=1`. Another value than `workstation` / `default` is
---   refused as a typo.
--- * A red sheet carries its first failure line into the block (`red: <line>`).
--- * `--state-dir <dir>` (any form) keeps the last result of each sheet and case in `<dir>` instead of
---   `stdpath('state')` (`testing.sheet.results`), the folder `testing run --state-dir` and `testing call cases
---   --state-dir=<dir>` take: a program with a state folder of its own (a hub) has specs and cases in one place.
--- * `--result` prints one more line, the last one on stdout: a document of `testing-sheet-run/1`
---   (`schemas/testing-sheet-run/1/`) with the state of each sheet and what became of each task. The exit code
---   is 1 for a red sheet and for a task that could not be written alike; a program that started the run (a
---   hub) tells the two apart by `red` and `written` instead of by the wording of the lines above.
--- * `--list <file>` runs the cases of an execution list (`*.list.json`, `testing-case/1`) in the order of the list,
---   each its own result `sheet:<id>`; a list that does not read ends with exit 2 before any case starts. Without
---   `--root` the root is the project whose `TESTS/cases` holds the list.

local text_util = require("testing.report.util")
local testing_paths = require("testing.paths")
local M = {}

M.USAGE = "usage: testing sheets run --task <area/slug> [--root <dir>]... [--tasks <vault> [--tasks-cli <tasks.lua>] [--dry-run]] [--live] [--real-desktop] [--result]\n"
  .. "       testing sheets run --all [--root <dir>]... [--engine <name>] [--json <ir>] [--strict] [--live] [--real-desktop] [--repeat <n>] [--result]\n"
  .. "       testing sheets run --sheet <id> [--sheet <id>]... [--root <dir>]... [--json <ir>] [--strict] [--live] [--real-desktop] [--repeat <n>] [--result]\n"
  .. "       testing sheets run --list <file.list.json> [--root <dir>]... [--json <ir>] [--strict] [--live] [--real-desktop] [--repeat <n>] [--result]\n"
  .. "       every form: [--state-dir <dir>]  where the last result of each case is kept (default: stdpath('state'))"

---The most runs of `--repeat`.
M.MAX_REPEAT = 50

---The schema of the document `--result` prints.
M.SCHEMA = "testing-sheet-run/1"

---The outcomes of a task that mean its block stands as the run left it.
local WRITTEN = { changed = true, unchanged = true, would_change = true }

---One line of text without control characters, cut to a length a reader can show.
---@param text any
---@return string|nil
local function line(text)
  if text == nil then
    return nil
  end
  local s = tostring(text):gsub("%c", " ")
  if #s > 300 then
    s = text_util.cap(s, 300) .. "..."
  end
  return s
end

---The document of `--result`: what ran and what was written, for a program that started the run.
---@param o table The options of the run (`id`, `vault`).
---@param entries Testing.SheetReport.Entry[] The sheets of the run, with their `case`.
---@param red boolean A sheet is red (under `--strict` a skip too).
---@param results Testing.SheetTasks.Result[]|nil What became of the tasks; nil: none was to be written.
---@param exit integer
---@param problem? string Why the tasks could not be written at all (exit 3).
---@return table
function M.result_doc(o, entries, red, results, exit, problem)
  local sheets = {}
  for _, e in ipairs(entries) do
    local t = e.timing
    sheets[#sheets + 1] = {
      id = e.sheet and e.sheet.id or e.rel,
      status = e.case and e.case.status or "fail",
      unstarted = e.case and e.case.unstarted or nil,
      browser = e.result and e.result.browser or nil,
      notes = e.result and e.result.notes or nil,
      -- `--repeat`: how often it ran, and per step and measure the readings with median and spread
      runs = t and t.runs or nil,
      timings = t and t.rows or nil,
      measures = t and t.measures or nil,
    }
  end
  local tasks_out, written = {}, nil
  if results then
    written = true
    for _, r in ipairs(results) do
      tasks_out[#tasks_out + 1] = { id = r.id, outcome = r.outcome, message = line(r.message) }
      written = written and WRITTEN[r.outcome] == true
    end
  elseif problem then
    written = false
  end
  return {
    schema = M.SCHEMA,
    exit = exit,
    task = o.id or vim.NIL,
    sheets = sheets,
    red = red and true or false,
    tasks = tasks_out,
    written = written == nil and vim.NIL or written,
    problem = line(problem),
  }
end

---@class Testing.SheetRun.Deps
---@field call? Testing.SheetTasks.Call A stand-in for the engine of tasks.nvim (specs).
---@field getenv? fun(name: string): string|nil
---@field run? fun(s: Testing.Sheet, opts: table): Testing.Sheet.Result A stand-in for `testing.sheet.run` (specs).
---@field trust_check? fun(root: string): string|nil A stand-in for `testing.trust.check` (specs).
---@field on_ran? fun(entries: Testing.SheetReport.Entry[]) Called with the task's sheets after they ran (`e.result`).
---@field no_write? boolean Run only, never write the task (`testing sheets prompt explain`).
---@field state_dir? string Replaces `stdpath('state')` for the results the run keeps (`testing.sheet.results`; specs).

---The first line of the first failure: what the block shows of a red run.
---@param res Testing.Sheet.Result
---@return string
function M.first_failure(res)
  local first = res.failures and res.failures[1]
  if not first then
    return res.status or "fail"
  end
  return (tostring(first):match("^[^\r\n]*"))
end

---@param area string
---@param vault string|nil
---@param getenv fun(name: string): string|nil
---@return string|nil root, string|nil tried
function M.area_root(area, vault, getenv)
  local tried, bases = {}, {}
  local repos = getenv("REPOS_DIR")
  if repos and repos ~= "" then
    bases[#bases + 1] = repos
  end
  if vault then
    bases[#bases + 1] = vim.fs.dirname(vault)
  end
  for _, base in ipairs(bases) do
    local dir = testing_paths.norm(base .. "/" .. area)
    tried[#tried + 1] = dir
    if vim.fn.isdirectory(dir) == 1 then
      return dir
    end
  end
  return nil, table.concat(tried, ", ")
end

---A path made absolute and normalized.
---@param path string
---@return string
local function full(path)
  return (testing_paths.root(path):gsub("/+$", ""))
end

---The key the files of a list and the entries of the roots compare by: the full path, on Windows without regard to
---case, as the file system does (`--root E:/Repos/x` holds `e:/repos/x/TESTS/cases/a.case.json`).
---@param path string
---@return string
function M.abs(path)
  local p = full(path)
  return require("testing.child").platform.windows and p:lower() or p
end

---The root of an execution list without `--root`: the project whose `TESTS/cases` holds it, else the current folder.
---@param path string
---@return string
function M.list_root(path)
  local abs = full(path)
  local at = abs:find("/TESTS/cases/", 1, true)
  return at and abs:sub(1, at - 1) or "."
end

---Which name of `wanted` picks the entry: its id, else its file name without `.sheet.lua` or `.case.json` (a sheet that does not load
---has only that). Nil when none does.
---@param e Testing.SheetReport.Entry
---@param wanted table<string, true>
---@return string|nil
function M.picked(e, wanted)
  if e.sheet and wanted[e.sheet.id] then
    return e.sheet.id
  end
  local base = require("testing.sheet").base_name(e.rel)
  if wanted[base] then
    return base
  end
  return nil
end

---Whether every entry is a sheet that starts nothing: loaded (as data) and `engine = "manual"`. False for none.
---@param entries { sheet?: Testing.Sheet }[]
---@return boolean
function M.only_manual(entries)
  if #entries == 0 then
    return false
  end
  for i = 1, #entries do
    local s = entries[i] and entries[i].sheet
    -- a sheet that does not load has no engine anyone could trust
    if type(s) ~= "table" or s.engine ~= "manual" then
      return false
    end
  end
  return true
end

---Why sheets must not run on this machine: a role that is a typo, or the workstation. Nil when they may.
---
---On the workstation (`NVIM_MACHINE_ROLE=workstation`, unless `TESTING_ALLOW_WORKSTATION=1`) only manual sheets may:
---they start nothing, a person answers their questions. `entries` are the sheets that would run, loaded as data
---before this is asked (`{ sheet = s }`, a sheet that does not load as `{}`); without them the workstation is refused.
---A command that cannot know its sheets yet asks `manual_only_here` first and this once they are loaded.
---@param getenv fun(name: string): string|nil
---@param entries? { sheet?: Testing.Sheet }[]
---@return string|nil
function M.refused(getenv, entries)
  -- trimmed: `set NVIM_MACHINE_ROLE=workstation ` in cmd keeps the blank (the nvim config's machine.lua trims too)
  local role = vim.trim(getenv("NVIM_MACHINE_ROLE") or ""):lower()
  if role ~= "" and role ~= "default" and role ~= "workstation" then
    return ("testing sheets: NVIM_MACHINE_ROLE=%q is neither workstation nor default (a typo?): refused until it is set right"):format(
      role
    )
  end
  if role == "workstation" and getenv("TESTING_ALLOW_WORKSTATION") ~= "1" then
    if entries and M.only_manual(entries) then
      return nil
    end
    return "testing sheets: refused on the workstation (NVIM_MACHINE_ROLE=workstation): a sheet starts editors and runs "
      .. 'the project\'s code; only manual sheets (engine = "manual", questions only) run here; set '
      .. "TESTING_ALLOW_WORKSTATION=1 where the others are allowed"
  end
  return nil
end

---Whether the machine is the workstation without the permission for the other sheets: the decision then waits until
---the sheets are loaded (`refused(getenv, entries)`).
---@param getenv fun(name: string): string|nil
---@return boolean
function M.manual_only_here(getenv)
  return vim.trim(getenv("NVIM_MACHINE_ROLE") or ""):lower() == "workstation"
    and getenv("TESTING_ALLOW_WORKSTATION") ~= "1"
end

---The result of the run as a Result-IR, the input of `testing sheets report --from`: a repository without a Lua spec
---gets its checklist and its task block this way. A sheet that does not load is a failed case of its file.
---@param path string
---@param entries Testing.SheetReport.Entry[]
---@param root string
---@return string|nil err
function M.write_ir(path, entries, root)
  local R = require("testing.core.result")
  local result = R.new({ project_key = vim.fs.basename(root), nvim = "sheets run" })
  local sheet = require("testing.sheet")
  for _, e in ipairs(entries) do
    local name = e.sheet and sheet.spec_name(e.sheet)
      or ("sheet:" .. vim.fs.basename(tostring(e.rel)))
    local case = R.new_case({ file = e.case and e.case.file or tostring(e.rel), name = name })
    local status = e.case and e.case.status or "fail"
    local message = e.case and e.case.message
      or (not e.sheet and ("does not load: " .. tostring(e.error)) or nil)
    case.status = status
    case.duration_ms = e.case and e.case.duration_ms or 0
    if status == "fail" then
      case.assertions[1] = { ok = false, kind = "sheet", msg = message or "failed" }
    else
      case.assertions[1] = { ok = true, kind = "sheet" }
      if status == "skip" then
        case.notes[1] = message
      end
    end
    for _, note in ipairs(e.result and e.result.notes or {}) do
      case.notes[#case.notes + 1] = ("%ssheet %s: %s"):format(
        require("testing.policy").NOTE,
        e.sheet.id,
        note
      )
    end
    R.add_case(result, case)
  end
  R.finalize(result)
  -- paths as placeholders, as in the IR of a run: this file may land in a CI artifact
  local text, eerr = R.encode(result, {
    roots = require("testing.run.inproc").path_roots(root),
    case_insensitive = require("testing.child").platform.windows == true,
  })
  if not text then
    return tostring(eerr)
  end
  local f = io.open(path, "wb")
  if not f then
    return "cannot write " .. path
  end
  f:write(text)
  f:close()
  return nil
end

---The commit a root stands on, asked once per root and only when a line is written.
---@return fun(root: string): string|nil
local function head_of()
  local known = {}
  return function(root)
    if known[root] == nil then
      local ok, obj = pcall(require("testing.start"), {
        "git",
        "-C",
        root,
        "rev-parse",
        "--verify",
        "--quiet",
        "HEAD^{commit}",
      }, { text = true })
      local done = ok and obj and obj:wait(10000) or nil
      known[root] = done and done.code == 0 and vim.trim(done.stdout or "") or false
    end
    return known[root] or nil
  end
end

---The line of the metrics for a sheet that ran: its id, never a title, a question or an answer. A skip and a sheet that
---waits for a person ran nothing.
---@param metrics Testing.Metrics
---@param e Testing.SheetReport.Entry
---@param seconds number All runs of the sheet (`--repeat`).
---@param sha string|nil
function M.record_metrics(metrics, e, seconds, sha)
  local res = e.result
  if not e.sheet or not res or (res.status ~= "pass" and res.status ~= "fail") then
    return
  end
  local m = require("testing.metrics")
  m.record(metrics, {
    kind = "sheet",
    repo = m.repo_name(e.root),
    sha = sha,
    profile = e.sheet.id,
    -- a child that did not start says nothing about the sheet
    verdict = res.status == "pass" and "green" or res.unstarted and "infra" or "red",
    duration_s = seconds,
  })
end

---`testing sheets run`: exit 0 every sheet green (or waiting for a person) and the task written, 1 a sheet is
---red or the task could not be written, 2 bad usage, refused (trust, workstation) or no sheet names the task, 3
---the engine of tasks.nvim could not be reached.
---@param argv string[] The arguments after `run`.
---@param sv { out: fun(s: string), err: fun(s: string), metrics?: Testing.Metrics }
---@param deps? Testing.SheetRun.Deps
---@return integer
function M.main(argv, sv, deps)
  deps = deps or {}
  local getenv = deps.getenv or vim.uv.os_getenv
  ---@type table<string, any>
  local o = { dry_run = false, all = false, strict = false, live = false, result = false }
  local roots = {}
  -- `--sheet <id>` (repeatable): these sheets of the roots, by id or file name, as `--all` runs them
  local wanted, wanted_list = {}, {}
  local dropped = require("testing.optspec").dropped(argv, {
    ["--task"] = "once",
    ["--root"] = "many",
    ["--tasks"] = "once",
    ["--tasks-cli"] = "once",
    ["--json"] = "once",
    ["--engine"] = "once",
    ["--sheet"] = "many",
    ["--repeat"] = "once",
    ["--list"] = "once",
    ["--state-dir"] = "once",
  })
  if dropped then
    sv.err("testing sheets: " .. dropped .. "\n" .. M.USAGE)
    return 2
  end
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a:match("^%-%-repeat=") then
      -- `--repeat=N` as well as `--repeat N`
      o["repeat"] = a:sub(#"--repeat=" + 1)
      i = i + 1
    elseif a:match("^%-%-state%-dir=") then
      -- `--state-dir=<dir>` as `testing call cases` writes it, as well as `--state-dir <dir>` as `testing run` does
      o.state_dir = a:sub(#"--state-dir=" + 1)
      if o.state_dir == "" then
        sv.err("testing sheets: --state-dir needs a value\n" .. M.USAGE)
        return 2
      end
      i = i + 1
    elseif
      a == "--dry-run"
      or a == "--all"
      or a == "--strict"
      or a == "--live"
      or a == "--real-desktop"
      or a == "--result"
    then
      o[a:sub(3):gsub("-", "_")] = true
      i = i + 1
    else
      local key = ({
        ["--task"] = "id",
        ["--root"] = "root",
        ["--tasks"] = "vault",
        ["--tasks-cli"] = "cli",
        ["--json"] = "json",
        ["--engine"] = "engine",
        ["--sheet"] = "sheet",
        ["--repeat"] = "repeat",
        ["--list"] = "list",
        ["--state-dir"] = "state_dir",
      })[a]
      if not key or not argv[i + 1] then
        local why = key and ("testing sheets: " .. a .. " needs a value")
          or ("testing sheets: unknown argument " .. tostring(a))
        if not key and argv[i - 2] == "--sheet" and not tostring(a):find("^%-") then
          -- `--sheet a b`: one id per flag
          why = why .. " (one id per --sheet: --sheet " .. argv[i - 1] .. " --sheet " .. a .. ")"
        end
        sv.err(why .. "\n" .. M.USAGE)
        return 2
      end
      if key == "root" then
        roots[#roots + 1] = argv[i + 1]
      elseif key == "sheet" then
        if not wanted[argv[i + 1]] then
          wanted[argv[i + 1]] = true
          wanted_list[#wanted_list + 1] = argv[i + 1]
        end
      else
        o[key] = argv[i + 1]
      end
      i = i + 2
    end
  end
  -- `--list <file>`: the cases an execution list names (`*.list.json`, `testing-case/1`), in its order
  local list_paths
  if o.list then
    if #wanted_list > 0 or o.all or o.id or o.vault or o.engine then
      sv.err(
        "testing sheets: --list runs the cases the list names, without --sheet, --all, --engine or a task\n"
          .. M.USAGE
      )
      return 2
    end
    local lerr
    list_paths, lerr = require("testing.case").list_cases(o.list)
    if not list_paths then
      sv.err("testing sheets: " .. tostring(lerr))
      return 2
    end
    if #roots == 0 then
      roots = { M.list_root(o.list) }
    end
    o.all = true
  end
  if #wanted_list > 0 then
    if o.id or o.vault then
      sv.err(
        "testing sheets: --sheet picks sheets of the roots, without a task (the block is written whole)\n"
          .. M.USAGE
      )
      return 2
    end
    o.all = true
  end
  if o.all and (o.id or o.vault) then
    sv.err("testing sheets: --all runs every sheet of the roots, without a task\n" .. M.USAGE)
    return 2
  end
  if o.engine and not o.all then
    sv.err("testing sheets: --engine belongs to --all\n" .. M.USAGE)
    return 2
  end
  if o.all and #roots == 0 then
    roots = { "." }
  end
  if not o.all and not o.id or (o.id and not o.id:match("^[%w_][%w_.%-]*/[%w_.%-]+$")) then
    sv.err("testing sheets: --task <area/slug> is required\n" .. M.USAGE)
    return 2
  end
  local repeats
  if o["repeat"] ~= nil then
    repeats = tonumber(o["repeat"])
    if not repeats or repeats ~= math.floor(repeats) or repeats < 1 or repeats > M.MAX_REPEAT then
      sv.err(
        ("testing sheets: --repeat takes a whole number from 1 to %d, not %s\n"):format(
          M.MAX_REPEAT,
          tostring(o["repeat"])
        ) .. M.USAGE
      )
      return 2
    end
    if o.vault then
      -- a block holds the state of one run; N runs measure, they are no state of the task
      sv.err("testing sheets: --repeat measures and writes no task: without --tasks\n" .. M.USAGE)
      return 2
    end
  end
  if (o.cli or o.dry_run) and not o.vault then
    sv.err("testing sheets: --tasks-cli and --dry-run belong to --tasks <vault>\n" .. M.USAGE)
    return 2
  end
  -- the workstation decides once the sheets are loaded as data (only manual ones run there); a typo stops here
  if not M.manual_only_here(getenv) then
    local refused = M.refused(getenv)
    if refused then
      sv.err(refused)
      return 2
    end
  end
  local vault = o.vault and testing_paths.root(o.vault):gsub("/+$", "") or nil
  local tasks = require("testing.sheet.tasks")
  -- the engine first: nothing runs when the result could not be written, and the task's block names the
  -- projects its sheets live in
  local call = deps.call
  if vault and not call then
    local cli, lerr = tasks.locate(vault, { cli = o.cli })
    if not cli then
      sv.err("testing sheets: " .. tostring(lerr))
      return 3
    end
    call = tasks.caller(cli, vault)
  end
  if #roots == 0 then
    local r, tried = M.area_root(o.id:match("^[^/]+"), vault, getenv)
    if not r then
      sv.err(
        "testing sheets: no repository for the area of "
          .. o.id
          .. " (tried "
          .. tostring(tried)
          .. "); pass --root"
      )
      return 2
    end
    roots = { r }
  end
  for k, r in ipairs(roots) do
    if vim.fn.isdirectory(r) ~= 1 then
      sv.err("testing sheets: --root " .. r .. " is not a directory")
      return 2
    end
    roots[k] = testing_paths.root(r):gsub("/+$", "")
  end
  -- the block is written whole: a sheet of the task in another project must run too, or it drops out of it
  if vault then
    local have = {}
    for _, r in ipairs(roots) do
      have[tasks.project_name(r)] = true
      -- a block written before the root named itself (`sheets.project`) names it by its folder: that is this root
      -- too, and the block is written again under the new name
      have[vim.fs.basename(r)] = true
      have[require("testing.metrics").repo_name(r)] = true
    end
    ---@cast call -?
    local doc = call("bodies", { ids = { o.id } })
    local item = type(doc) == "table" and type(doc.items) == "table" and doc.items[1] or nil
    local block = item
      and type(item.body) == "string"
      and tasks.extract((item.body:gsub("\r\n?", "\n")))
    for project in (block or ""):gmatch("`([%w_.%-]+)/TESTS/sheets/[^`\n]-%.sheet%.lua`") do
      if not have[project] then
        local r = M.area_root(project, vault, getenv)
        if not r then
          sv.err(
            (
              "testing sheets: the block of %s names sheets of %s, which is not found: pass --root <dir> for it, "
              .. "or its sheets would drop out of the block"
            ):format(o.id, project)
          )
          return 2
        end
        have[project] = true
        roots[#roots + 1] = r
      end
    end
  end
  local trust_check = deps.trust_check or require("testing.trust").check
  for _, r in ipairs(roots) do
    local refusal = trust_check(r)
    if refusal then
      sv.err("testing sheets: " .. refusal)
      return 2
    end
  end

  local report = require("testing.sheet.report")
  local mine, found, unloadable = {}, {}, {}
  -- `--list`: the position of each case file in the list, and the entry found for it
  local list_pos, list_mine = {}, {}
  for k, p in ipairs(list_paths or {}) do
    list_pos[M.abs(p)] = list_pos[M.abs(p)] or k
  end
  for _, e in ipairs(report.collect(roots, { cases = {} })) do
    if not e.sheet and e.error then
      unloadable[#unloadable + 1] = ("  %s: %s"):format(tostring(e.rel), tostring(e.error))
    end
    local id = e.sheet and e.sheet.task or (not e.sheet and tasks.task_of_unloadable(e))
    -- a sheet that does not load has no engine and stays in: it is red in every job
    local engine_fits = not o.engine or not e.sheet or e.sheet.engine == o.engine
    local picked = M.picked(e, wanted)
    if picked then
      found[picked] = true
    end
    if list_paths then
      local k = list_pos[M.abs(e.root .. "/" .. e.rel)]
      if k then
        list_mine[k] = e
      end
    elseif (o.all and engine_fits and (#wanted_list == 0 or picked)) or id == o.id then
      mine[#mine + 1] = e
    end
  end
  if list_paths then
    for k, p in ipairs(list_paths) do
      local e = list_mine[list_pos[M.abs(p)]]
      if not e then
        sv.err(
          ("testing sheets: %s names %s, which is not a case of %s (TESTS/cases); pass --root <dir>"):format(
            o.list,
            p,
            table.concat(roots, ", ")
          )
        )
        return 2
      end
      -- a case the list names twice runs once, where it first stands
      if list_pos[M.abs(p)] == k then
        mine[#mine + 1] = e
      end
    end
  end
  for _, name in ipairs(wanted_list) do
    if not found[name] then
      -- a sheet that does not load has no id: the one that was meant may be among them, so its error is said
      local hint = #unloadable > 0
          and ("\nsheets that do not load (one may be %s):\n%s"):format(
            name,
            table.concat(unloadable, "\n")
          )
        or ""
      sv.err(
        ("testing sheets: no sheet %s (id or file name) in %s%s"):format(
          name,
          table.concat(roots, ", "),
          hint
        )
      )
      return 2
    end
  end
  if #mine == 0 then
    sv.err(
      o.all and ("testing sheets: no sheet in %s"):format(table.concat(roots, ", "))
        or ("testing sheets: no sheet in %s names the task %s"):format(
          table.concat(roots, ", "),
          o.id
        )
    )
    return 2
  end

  -- before anything runs: on the workstation every sheet of the run must be a manual one
  local refused = M.refused(getenv, mine)
  if refused then
    sv.err(refused)
    return 2
  end

  local run = deps.run or require("testing.sheet").run
  local sheet = require("testing.sheet")
  local red, skipped = false, false
  local head = head_of()
  for _, e in ipairs(mine) do
    if not e.sheet then
      red = true
      sv.out(("sheet %s: does not load: %s"):format(e.rel, (tostring(e.error):match("^[^\r\n]*"))))
    else
      local live = e.sheet.live and require("testing.sheet.live")
      if live and not live.gate(e.sheet, { live = o.live }, getenv) then
        -- real keys and network: what it costs is said before it runs (a skip costs nothing)
        sv.err("testing sheets: " .. live.notice(e.sheet))
      end
      local started = vim.uv.hrtime()
      -- `--repeat N`: N runs while it stays green (a red or skipped run proves nothing more, and its state counts)
      local runs = {}
      local res
      repeat
        res = run(e.sheet, {
          root = e.root,
          ci = true,
          live = o.live,
          real_desktop = o.real_desktop,
          getenv = getenv,
        })
        runs[#runs + 1] = res
      until #runs >= (repeats or 1) or res.status == "fail" or res.status == "skip" or not res.ok
      e.result = res
      e.ended_at = os.time()
      if sv.metrics then
        M.record_metrics(sv.metrics, e, (vim.uv.hrtime() - started) / 1e9, head(e.root))
      end
      if repeats then
        local rows, measures = require("testing.sheet.timing").aggregate(runs)
        e.timing = { runs = #runs, rows = rows, measures = measures }
      end
      -- what the measure steps measured goes into the task as the notes of this run (`--tasks`)
      if res.measures and #res.measures > 0 then
        local notes = {}
        for _, m in ipairs(res.measures) do
          notes[#notes + 1] = {
            size = m.size,
            n = m.n,
            text = sheet.measure_text(m),
            time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
          }
        end
        e.new_notes = { date = os.date("%Y-%m-%d"), notes = notes }
      end
      -- a skip (a browser sheet without node, Playwright or chromium) is no green result: the report lists it
      -- under "not run" with its reason, and it does not make the run red
      local status = res.status == "fail" and "fail" or res.status == "skip" and "skip" or "pass"
      e.case = {
        name = sheet.spec_name(e.sheet),
        status = status,
        file = "TESTS/sheets_spec.lua",
        message = status == "fail" and M.first_failure(res) or status == "skip" and tostring(
          res.skipped
        ) or nil,
        duration_ms = math.floor((vim.uv.hrtime() - started) / 1e6),
        unstarted = status == "fail" and res.unstarted or nil,
      }
      red = red or status == "fail"
      -- a skip from a gate CI closes on purpose (`skip_ci`: real clipboard, live, windows, phone) is a decision of the
      -- sheet, not a missing proof: `--strict` does not count it (it is still listed under "not run")
      skipped = skipped or (status == "skip" and not res.skip_ci)
      sv.out(("sheet %s: %s%s"):format(
        e.sheet.id,
        -- a child that did not start in time is no finding of the sheet: the line says so before the reason
        e.case.unstarted and (res.status .. " (did not start, no finding)") or res.status,
        ((status == "fail" or status == "skip") and (": " .. tostring(e.case.message)) or "")
          .. (res.browser and (" [Chromium %s]"):format(line(res.browser)) or "")
      ))
      for _, note in ipairs(res.notes or {}) do
        sv.out(("sheet %s: note: %s"):format(e.sheet.id, note))
      end
      if e.timing then
        if #runs < repeats then
          sv.out(("sheet %s: stopped after run %d of %d"):format(e.sheet.id, #runs, repeats))
        end
        sv.out(
          require("testing.sheet.timing").text(
            e.sheet.id,
            e.timing.runs,
            e.timing.rows,
            e.timing.measures
          )
        )
      end
    end
  end

  -- the last result of each sheet and case stays in the project's state (`testing call cases`, `results`); a store
  -- that cannot be written is said, it does not change the run
  local ran = {}
  for _, e in ipairs(mine) do
    if e.sheet and e.result then
      ran[#ran + 1] = e
    end
  end
  -- `--state-dir` first (a hub's folder), then what a spec hands in, else `stdpath('state')`
  local kerr = require("testing.sheet.results").record(ran, {
    state_dir = o.state_dir and M.abs(o.state_dir) or deps.state_dir,
  })
  if kerr then
    sv.err("testing sheets: " .. kerr)
  end
  -- a sheet skipped now may have run before (a live one with `--live`): the task says so instead of "not run"
  report.add_proofs(ran, { state_dir = o.state_dir and M.abs(o.state_dir) or deps.state_dir })
  if deps.on_ran then
    deps.on_ran(mine)
  end
  if o.json then
    local werr = M.write_ir(o.json, mine, roots[1])
    if werr then
      sv.err("testing sheets: " .. werr)
      return 3
    end
  end
  -- a job that exists to prove something must not stay green because the browser is missing
  red = red or (o.strict and skipped)
  ---The last line of stdout with `--result`, then the exit code.
  ---@param exit integer
  ---@param results Testing.SheetTasks.Result[]|nil
  ---@param problem? string
  ---@return integer
  local function done(exit, results, problem)
    if o.result then
      sv.out(vim.json.encode(M.result_doc(o, mine, red, results, exit, problem)))
    end
    return exit
  end
  if not o.vault or deps.no_write then
    return done(red and 1 or 0, nil)
  end
  ---@cast call -?
  local results, serr = tasks.sync(mine, { call = call, dry_run = o.dry_run })
  if not results then
    sv.err("testing sheets: " .. tostring(serr))
    return done(3, nil, tostring(serr))
  end
  local failed = false
  for _, r in ipairs(results) do
    sv.out(
      ("testing sheets: task %s %s%s"):format(
        r.id,
        r.outcome,
        r.message and (": " .. r.message) or ""
      )
    )
    failed = failed or not WRITTEN[r.outcome]
  end
  return done((red or failed) and 1 or 0, results)
end

return M
