---@module 'testing.ci'
-- handrolled-ok: the file name .ci-last.json, not a clock subtraction
-- @cache-allow env
-- (a step's own `env` is set for an in-process step and the outer values are put back: no hidden input of a spec)
---@brief `testing ci`: run the pipeline of a repository, described in the `ci` section of its `.testing.lua`.
---@description
--- ```
--- testing ci [--profile=<name>] [--step=<a,b>] [--keep-going] [--json=<file>] [--root=<dir>] [-- <suite options>]
--- ```
---
--- Steps run one after the other, fail-fast unless `--keep-going`. Before the first step every tool the selected steps
--- need is looked up: a missing one is exit 3 (infrastructure), never a green run, and the message names the step and
--- the places searched. Process steps are argv (`.sh` through Git Bash / bash, `.ps1` through pwsh), each with a
--- deadline that kills the whole process tree (`lib.nvim.system.job`, `kill_tree`). The presets of testing.nvim itself
--- (`suite`, `conformance`, `surface`, `budget`) run in this process through `testing.cli`; the suite counts as green
--- only when its Result-IR says so (an exit code 0 alone is no proof: `--help` exits 0 too).
---
--- Exit codes, the worst step wins: 0 every step green (or skipped for this system), 1 a step red, 2 a usage or
--- pipeline error (also a step that ended with 2), 3 infrastructure (a tool or dependency missing, a step that could
--- not start, a step that ended with 3, a report that could not be written). The document `testing-ci/1` is written to
--- the project's state directory after every run, also one that stopped before the first step (`ci.json` beside
--- `runs.jsonl`; a complete run also as `ci-<profile>.json`); `--step` is a partial selection and the document says so.
---
--- Every process this module starts itself (git facts, tool versions) is started together and waited for together:
--- on a machine whose endpoint protection inspects each start, one spawn costs a large part of a second.

local testing_paths = require("testing.paths")
local schema = require("testing.ci.schema")

local M = {}

M.EXIT_OK, M.EXIT_FAILED, M.EXIT_USAGE, M.EXIT_INFRA = 0, 1, 2, 3

M.SCHEMA = "testing-ci/1"

---The last line of a run that is green over a whole profile (a script may read it; a partial run never prints it).
M.SENTINEL = "TESTING_CI_OK"

---How the `reason` of a suite step begins when its selection (`--affected`, `--changed`, `--since`, `--shard`) reached no
---spec file: the step is `skipped`, not infra (nothing ran, and that is the answer), and a surface gate after it is skipped
---too. `testing ci commit` turns a green run with such a suite into the verdict `nothing-affected`.
M.NOTHING_AFFECTED = "nothing affected"

M.USAGE = table.concat({
  "usage: testing ci [--profile=<name>] [--step=<a,b>] [--keep-going] [--reuse] [--agent|--no-agent] [--json=<file>]",
  "                  [--on=<host,linux,darwin-like,devcontainer>]",
  "       testing ci verify [--profile=<name>] [--json] [--allow-dirty] [--max-age=<7d>] [--root=<dir>]",
  "       testing ci commit <rev>... | --range=<a>..<b> [--base=<rev>] [--force] [--keep] [--json=<file>] ...",
  "       testing ci --repos=<a,b> | --repos-root=<dir> | --repos-file=<list> [--force] [--jobs=<n>] ...",
  "       testing ci list [--json] [--root=<dir>]",
  "       testing ci remote [<root>...] [--repos-root=<dir>] [--json] [--workflow=<name>] [--state-dir=<dir>]",
  "                         [--wait[=<duration>]]",
  "       testing ci tag-check <repo>@<tag> [--repos-root=<dir>] [--workflow=<name>] [--state-dir=<dir>]",
  "       testing ci overview [<root>...] [--repos-root=<dir>] [--out=<file.html>] [--json] [--no-remote] ...",
  "       testing ci land-branch <branch> [--root=<dir>] [--signers=<file>] [--yes]",
  "       testing ci train add|approve|revoke|status ...   (commits that wait to land; `ci train --help`)",
  "       testing ci hook install|remove|status [--run=<profile>] [--verify=<profile>] [--auto-trust] [--no-snapshot] [--root=<dir>]",
  "       testing ci runner-guard check|install|remove|status [--runners=<dir>]",
  "       testing ci trust [<owner/repo>] [<sha>] [--show|--list|--revoke|--mode=<m> [--all]] [--runners=<dir>]",
  "                  [--junit=<file>] [--state-dir=<dir>] [--root=<dir>] [-- <suite options>]",
  "  --profile=<name>  the profile to run (default: ci.default)",
  "  --step=<a,b>      only these steps (a partial run: no proof, no sentinel)",
  '  --step-args=<json>  with --step: words appended to the command of a process step, as {"<step>": [..]}',
  "                    (`ci commit` names the red browser tests of the base this way)",
  "  --keep-going      run every step even after a red one",
  "  --on=<a,b>        where the pipeline runs, one after the other: host (this machine, the default), linux (a",
  "                    container of containers/ci/Containerfile, Podman), devcontainer (the repository's image)",
  "  --reuse           skip the suite when its stamp still verifies (a docs-only change reruns the other steps)",
  "  --snapshot        run on a snapshot of HEAD (the working tree is not touched) and keep the proof for `ci verify`",
  "  --rev=<rev>       with --snapshot: the commit to run on instead of HEAD (what a pre-push hook is pushing)",
  "  --force           with --snapshot: run even when a green run of the same tree is kept",
  "  --with=<a,b>      with --snapshot: lay these paths of the working tree over the snapshot (the commit plus your own changes;",
  "                    other sessions' changes stay out). Such a run is no proof and is not kept",
  "  --agent           the agent report: the verdict first, then only the findings (default in an agent",
  "                    environment: TESTING_AGENT, CLAUDECODE, ...); --no-agent: the terminal report",
  "  --json=<file>     also write the testing-ci/1 document there",
  "  --junit=<file>    write a JUnit report there (one testsuite per step)",
  "  --state-dir=<dir> where the document (ci.json) and the suite's stamp go (default: stdpath('state'));",
  "                    a wrapper that isolates the suite's state passes the real one here",
  "                    while the suite runs, running.txt there names the spec files that are running",
  "  --events=<file>   the events of the run (NDJSON: run_start, step_start, step_end, run_done) for a UI",
  "  --suite-events=<file>  the suite step writes its events (NDJSON, docs/OUTPUT-FORMATS.md) there, for a UI",
  "  --root=<dir>      the project root (default: the current directory)",
  "  -- <options>      passed on to the suite step (testing run options, e.g. -- --jobs 4)",
}, "\n")

---@class Testing.Ci.Args
---@field profile? string
---@field steps? string[]
---@field step_args? table<string, string[]> `--step-args`: words appended to the command of a process step.
---@field keep_going boolean
---@field reuse boolean
---@field snapshot? boolean `--snapshot`: run on the snapshot of HEAD and keep the proof in the real state.
---@field rev? string `--rev=<rev>`, with `--snapshot`: the commit instead of HEAD.
---@field force? boolean `--force`, with `--snapshot`: run although a green run of the same tree is kept.
---@field with? string[] `--with=<a,b>`, with `--snapshot`: paths of the working tree laid over the snapshot.
---@field json? string
---@field junit? string
---@field state_dir? string
---@field ["suite-events"]? string
---@field events? string The events file of the run (`--events`).
---@field agent? boolean nil: decided by the environment.
---@field root string
---@field suite_args string[]
---@field help boolean
---@field on? string[] `--on=<a,b>`: the targets (`testing.ci.on`); nil is the host alone.

local VALUED = {
  profile = true,
  step = true,
  ["step-args"] = true,
  json = true,
  junit = true,
  ["state-dir"] = true,
  root = true,
  ["suite-events"] = true,
  events = true,
  rev = true,
  with = true,
  on = true,
}

---The value of `--step-args`: a JSON object of step names to lists of words.
---@param text string
---@return table<string, string[]>|nil step_args
---@return string|nil problem
function M.parse_step_args(text)
  local bad = '--step-args needs a JSON object of word lists, e.g. {"e2e": ["a.spec.ts:3"]}'
  local ok, doc = pcall(vim.json.decode, text)
  if not ok or type(doc) ~= "table" then
    return nil, bad
  end
  for name, words in pairs(doc) do
    if type(name) ~= "string" or type(words) ~= "table" or not vim.islist(words) then
      return nil, bad
    end
    for _, w in ipairs(words) do
      if type(w) ~= "string" then
        return nil, bad
      end
    end
  end
  return doc
end

---@param argv string[] The arguments after `ci`.
---@return Testing.Ci.Args|nil args
---@return string|nil problem
function M.parse(argv)
  ---@type Testing.Ci.Args
  local args = { keep_going = false, reuse = false, root = ".", suite_args = {}, help = false }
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
    elseif key == "keep-going" and value == nil then
      args.keep_going = true
    elseif key == "reuse" and value == nil then
      args.reuse = true
    elseif key == "snapshot" and value == nil then
      args.snapshot = true
    elseif key == "force" and value == nil then
      args.force = true
    elseif (key == "agent" or key == "no-agent") and value == nil then
      args.agent = key == "agent"
    elseif key and VALUED[key] then
      if value == nil then
        i = i + 1
        value = argv[i]
        -- `--step --keep-going` is a missing value, not a step called "--keep-going"
        if value ~= nil and value:sub(1, 1) == "-" then
          return nil, ("--%s needs a value (got the option %s)"):format(key, value)
        end
      end
      if value == nil or value == "" then
        return nil, ("--%s needs a value"):format(key)
      end
      if key == "step" then
        args.steps = vim.split(value, ",", { trimempty = true })
      elseif key == "step-args" then
        local step_args, bad = M.parse_step_args(value)
        if not step_args then
          return nil, bad
        end
        args.step_args = step_args
      elseif key == "state-dir" then
        args.state_dir = value
      elseif key == "with" then
        args.with = vim.split(value, ",", { trimempty = true })
      elseif key == "on" then
        local targets, bad = require("testing.ci.on").parse(value)
        if not targets then
          return nil, bad
        end
        args.on = targets
      else
        args[key] = value
      end
    else
      return nil, ("unknown argument %s"):format(a)
    end
    i = i + 1
  end
  return args
end

---The system name `when.os` speaks of.
---@return "windows"|"macos"|"linux"
local function this_os()
  local platform = require("testing.platform")
  if platform.is_windows() then
    return "windows"
  elseif platform.is_macos() then
    return "macos"
  end
  return "linux"
end

---@param s any
---@return string
local function clean(s)
  return require("testing.report.util").clean(tostring(s))
end

---Key of `deps_cache` that holds where each dependency came from (no dependency name has a NUL).
local DEPS_SOURCES = "\0sources"

---Replace `${root}` and `${deps.<name>}` in `s`. A dependency is found the way `deps` of `.testing.lua` is (also
---beside the runner).

---@param s string
---@param root string
---@param deps_cache table<string, string|false>
---@param used? table<string, boolean> Collects the names of the dependencies this string used (the step's notes).
---@return string|nil value
---@return string|nil problem A dependency that cannot be found.
local function expand(s, root, deps_cache, used)
  local problem
  local out = s:gsub("%${([^}]*)}", function(inner)
    if inner == "root" then
      return root
    end
    local name = inner:match("^deps%.(.+)$")
    if deps_cache[name] == nil then
      local found, failures = require("testing.deps").resolve_all({ name }, root)
      deps_cache[name] = found[1] and found[1].dir or false
      deps_cache[DEPS_SOURCES] = deps_cache[DEPS_SOURCES] or {}
      deps_cache[DEPS_SOURCES][name] = found[1] and found[1].source or nil
      if not found[1] then
        problem = failures[1]
      end
    end
    if used then
      used[name] = true
    end
    if deps_cache[name] == false then
      problem = problem or ("dependency %s was not found"):format(name)
      return ""
    end
    return deps_cache[name]
  end)
  if problem then
    return nil, problem
  end
  return out
end

---@class Testing.Ci.Planned
---@field deps_used? table<string, boolean> While planning: the dependencies the step names.
---@field step Testing.Ci.Step
---@field argv? string[] The final command line; process steps: `argv[1]` is the path the needs check found.
---@field env table<string, string>
---@field skip? string Why the step does not run on this system.
---@field write? { path: string, text: string } A file the step reads, written just before it starts (the merged
---configuration of `luals`, `testing.ci.luarc`).
---@field notes? string[] What the step output says about how the step runs (the library of `luals`).

---The program a scoop shim starts, in place of the shim: `<name>.exe` next to `<name>.shim` that names it
---(`path = "..."`). The shim starts its program suspended and resumes it only after putting it into a job of its own;
---a shim that ends in between (ended from outside, or on its own) leaves the program suspended for good, holding
---the pipes it inherited (a `git push` then waits for the end of its pre-push hook's output). A shim that passes
---arguments of its own (`args = ...`), or names no existing program, stays the shim.
---@param path string|nil
---@return string|nil
local function unshim(path)
  if not path or not path:lower():find("%.exe$") then
    return path
  end
  local f = io.open(path:sub(1, -5) .. ".shim", "rb")
  if not f then
    return path
  end
  local text = f:read("*a") or ""
  f:close()
  if text:find("^%s*args%s*=") or text:find("\n%s*args%s*=") then
    return path
  end
  local target = text:match('^%s*path%s*=%s*"([^"\r\n]+)"')
    or text:match('\n%s*path%s*=%s*"([^"\r\n]+)"')
  if not target or not vim.uv.fs_stat(target) then
    return path
  end
  return testing_paths.norm(target)
end

---Look up a tool.
---@param name string
---@return string|nil path
---@return string where What was searched (for the message).
local function find_tool(name)
  -- the leaf modules, not the `lib.nvim.cross` aggregate: that loads `lib.nvim.fs.roots`, which exports
  -- $NVIM_CONFIG_DIR into the process environment
  local executable = require("lib.nvim.cross.executable")
  if name == "bash" then
    local ok, bash = pcall(require, "lib.nvim.cross.bash")
    if not ok then
      return nil, "lib.nvim is too old for `.sh` steps (cross.bash, lib.nvim >= 759db60)"
    end
    local path, why = bash.find()
    return path, why or "Git Bash / bash"
  end
  if name == "pwsh" then
    local p = executable.path("pwsh") or executable.path("powershell")
    return p, "pwsh, powershell on PATH"
  end
  return unshim(executable.path(name)), name .. " on PATH"
end

---@param s string
---@return boolean
local function is_absolute(s)
  return s:find("^[/\\]") ~= nil or s:find("^%a:[/\\]") ~= nil
end

---Whether a path written relative to the root stays below it (`../x` does not).
---@param root string
---@param rel string
---@return boolean
local function below_root(root, rel)
  local full = testing_paths.norm(root .. "/" .. rel)
  local base = testing_paths.norm(root)
  local a, b = full, base .. "/"
  if require("testing.platform").is_windows() then
    a, b = a:lower(), b:lower()
  end
  return a:sub(1, #b) == b
end

---Characters cmd.exe interprets inside the arguments of a batch file (libuv does not quote for cmd.exe).
local CMD_META = '[&|<>%^%%!"]'

---A `luals` step runs with the merged configuration (`testing.ci.luarc`): `--configpath=<file>` joins its command
---line and the file is written when the step starts. A step whose own args name a `--configpath` keeps it.
---@param p Testing.Ci.Planned
---@param pipeline Testing.Ci.Steps
---@param root string
---@param state_dir string|nil
---@return string[] problems
---@return boolean infra
local function luals_config(p, pipeline, root, state_dir)
  local argv = p.argv --[[@as string[] ]]
  for k = 2, #argv do
    if argv[k] == "--configpath" or argv[k]:find("^%-%-configpath=") then
      p.notes = { "the step names its own --configpath: the merged configuration is not used" }
      return {}, false
    end
  end
  local luarc = require("testing.ci.luarc")
  -- no `deps` (`testing lint` in a project without a pipeline): `build` reads the project's configuration
  local built, why, infra = luarc.build(root, { deps = pipeline.deps })
  if not built then
    local problems = {}
    for _, w in ipairs(why) do
      problems[#problems + 1] = ("step %s: %s"):format(p.step.name, w)
    end
    return problems, infra
  end
  local path = luarc.path(root, state_dir)
  argv[#argv + 1] = "--configpath=" .. path
  p.write = { path = path, text = luarc.encode(built.config) }
  p.notes = { ("%s (%s)"):format(built.note, path) }
  return {}, false
end

---Append the words of `--step-args` to the commands of the selected process steps.
---@param planned Testing.Ci.Planned[]
---@param step_args table<string, string[]>
---@return string|nil problem A step that is not selected, is no process step, or a word cmd.exe would interpret.
function M.append_step_args(planned, step_args)
  local by_name = {}
  for _, p in ipairs(planned) do
    by_name[p.step.name] = p
  end
  for name, words in pairs(step_args) do
    local p = by_name[name]
    if not p or p.step.inprocess then
      return ("--step-args: %s is no selected process step"):format(name)
    end
    for _, w in ipairs(words) do
      if w:find(CMD_META) then
        return ("--step-args: %q contains a character cmd.exe interprets"):format(w)
      end
    end
    -- a step skipped on this system has no command
    if p.argv then
      p.argv = vim.list_extend(vim.deepcopy(p.argv), words)
    end
  end
  return nil
end

---Prepare the selected steps: placeholders, interpreters, the `needs` check. The path the check finds is the path
---that is started: a relative command with a separator is a file below the root, a bare name is looked up on PATH
---(`bash` and `pwsh` through their own lookup, so a `bash` step never starts the WSL launcher).
---@param pipeline Testing.Ci.Steps
---@param names string[]
---@param root string
---@param o? { state_dir?: string } `state_dir`: where a step's generated file goes (default: stdpath('state')).
---@return Testing.Ci.Planned[]|nil planned
---@return integer|nil code
---@return string[] problems
local function plan(pipeline, names, root, o)
  local os_name = this_os()
  local deps_cache = {}
  local step_used ---@type table<string, boolean>|nil The dependencies the step being planned used.
  local planned, problems, infra = {}, {}, false
  ---@param name string
  ---@param list string[]
  ---@return string[]
  local function expand_all(name, list)
    local out = {}
    for _, a in ipairs(list) do
      local value, why = expand(a, root, deps_cache, step_used)
      if not value then
        problems[#problems + 1] = ("step %s: %s"):format(name, why)
        infra = true
        value = a
      end
      out[#out + 1] = value
    end
    return out
  end
  ---@param name string
  ---@param tool string
  ---@return string|nil path
  local function need(name, tool)
    local path, where = find_tool(tool)
    if not path then
      local why = pipeline.derived and pipeline.derived[name]
      problems[#problems + 1] = ("step %s needs %s, which was not found (searched: %s)%s"):format(
        name,
        tool,
        where,
        why
            and (". The step is derived (%s): leave it out with ci = { skip = { %q } } in .testing.lua"):format(
              why,
              name
            )
          or ""
      )
      infra = true
    end
    return path
  end

  for _, name in ipairs(names) do
    local step = pipeline.steps[name]
    ---@type Testing.Ci.Planned
    local p = { step = step, env = {} }
    planned[#planned + 1] = p
    step_used = {}
    p.deps_used = step_used
    if step.os and not step.os[os_name] then
      p.skip = "not on " .. os_name
    else
      for k, v in pairs(step.env) do
        local value, why = expand(v, root, deps_cache, step_used)
        if not value then
          problems[#problems + 1] = ("step %s: %s"):format(name, why)
          infra = true
        else
          p.env[k] = value
        end
      end
      local seen = {}
      if step.inprocess then
        p.argv = expand_all(name, step.argv)
      else
        local first_raw = step.argv[1]
        local argv = expand_all(name, step.argv)
        local first = argv[1]
        local script = first:match("%.sh$") and "bash" or first:match("%.ps1$") and "pwsh" or nil
        local relative = not is_absolute(first)
        if relative and first:find("[/\\]") and not below_root(root, first) then
          problems[#problems + 1] = ("step %s: %s lies outside the root (a file below it, an absolute path or ${deps.<name>})"):format(
            name,
            first_raw
          )
        end
        local file = not relative and first
          or (first:find("[/\\]") and (root .. "/" .. first))
          or nil
        if script then
          file = file or (root .. "/" .. first)
          if vim.fn.filereadable(file) ~= 1 then
            problems[#problems + 1] = ("step %s: the script %s does not exist"):format(name, first)
          end
          seen[script] = true
          local interpreter = need(name, script)
          argv[1] = file
          if interpreter then
            table.insert(argv, 1, interpreter)
            if script == "pwsh" then
              table.insert(argv, 2, "-NoProfile")
              table.insert(argv, 3, "-File")
            end
          end
        elseif file then
          if vim.fn.executable(file) ~= 1 and vim.fn.filereadable(file) ~= 1 then
            problems[#problems + 1] = ("step %s: %s does not exist below the root"):format(
              name,
              first
            )
            infra = true
          end
          argv[1] = file
        else
          seen[first] = true
          argv[1] = need(name, first) or first
        end
        -- a `luals` step gets its merged configuration (`--configpath=<file>`) before the check below: that
        -- argument goes through cmd.exe as well when the tool is a batch shim
        p.argv = argv
        if step.preset == "luals" then
          local why, luals_infra = luals_config(p, pipeline, root, o and o.state_dir)
          vim.list_extend(problems, why)
          infra = infra or luals_infra
        end
        -- a batch file runs through cmd.exe, which reads `&`, `|`, `%`, ... in its arguments: no such argument
        if argv[1]:lower():match("%.bat$") or argv[1]:lower():match("%.cmd$") then
          for k = 2, #argv do
            if argv[k]:find(CMD_META) then
              problems[#problems + 1] = ("step %s: argument %q runs through cmd.exe (%s is a batch file) and contains a character cmd.exe interprets"):format(
                name,
                argv[k],
                vim.fs.basename(argv[1])
              )
            end
          end
        end
      end
      for _, tool in ipairs(step.needs) do
        if not seen[tool] then
          seen[tool] = true
          need(name, tool)
        end
      end
    end
  end
  if #problems > 0 then
    return nil, infra and M.EXIT_INFRA or M.EXIT_USAGE, problems
  end
  -- where each `${deps.<name>}` of a step came from: a stale checkout is a wrong red that is hard to see otherwise
  for _, p in ipairs(planned) do
    local names_used = vim.tbl_keys(p.deps_used or {})
    table.sort(names_used)
    for _, dep in ipairs(names_used) do
      p.notes = p.notes or {}
      table.insert(
        p.notes,
        #p.notes + 1,
        ("dependency %s: %s (%s)"):format(
          dep,
          tostring(deps_cache[dep]),
          tostring((deps_cache[DEPS_SOURCES] or {})[dep])
        )
      )
    end
    p.deps_used = nil
  end
  return planned, nil, problems
end

---@class Testing.Ci.StepResult
---@field name string
---@field state "green"|"red"|"skipped"|"error"|"infra" `error`: an in-process step that ended with exit 2 (usage).
---@field exit integer|nil
---@field ms integer
---@field tool_version? string
---@field timed_out? boolean
---@field reason? string Why a step was skipped or is infra.
---@field errors string[] The last lines of the output (up to 20).
---@field volatile? boolean The step is `volatile` (`Testing.Ci.Step`): a red run of it is never kept for its tree.
---@field output? string The output of a red or infra step, up to `OUTPUT_MAX_BYTES` (its end); `write_doc` puts it in
---a file next to `ci.json` (`output_file` in the document), it is not part of the document.
---@field findings? Testing.Ci.Finding[]
---@field findings_total? integer
---@field matched? integer Process steps: every distinct finding the error format matched, also those a `keep`
---dropped.
---@field partial? boolean The suite's own verdict was `green-partial`.
---@field files? { selected: integer, cached: integer, ran: integer } The spec files of the suite step.
---@field unrun? integer Spec files the suite selected and did not run (`--time-budget`, `--maxfail`).
---@field incomplete? string[] Spec files the suite did not run to the end (stopped, partial or sharded runs only).
---@field left_out? integer Spec files without a cache key the suite left out on purpose (`--skip-uncacheable`).
---@field nothing_affected? boolean The suite step's selection reached no spec file (`skipped`, `M.NOTHING_AFFECTED`).
---@field notes? string[] What the step output said about how it ran (`Testing.Ci.Planned.notes`, `testing lint`).

local MAX_ERRORS = 20

---How much of a step's output is kept for the file of a red step (the end of it: the summary is there, and the
---message of a red case is mostly near it).
local OUTPUT_MAX_BYTES = 256 * 1024

---A buffer of the end of a step's output: `add` a line, `text` the kept lines (the oldest are dropped past the limit).
---@return { add: fun(line: string), text: fun(): string }
local function output_buffer()
  local lines, first, bytes = {}, 1, 0
  return {
    add = function(line)
      lines[#lines + 1] = line
      bytes = bytes + #line + 1
      while bytes > OUTPUT_MAX_BYTES and first < #lines do
        bytes = bytes - #lines[first] - 1
        lines[first] = false
        first = first + 1
      end
    end,
    text = function()
      local out = {}
      for i = first, #lines do
        out[#out + 1] = lines[i]
      end
      return table.concat(out, "\n")
    end,
  }
end

---@param lines string[]
---@param line string
local function keep_error(lines, line)
  if #lines < MAX_ERRORS and line:match("%S") then
    lines[#lines + 1] = line
  end
end

---Start a process without waiting (several are started together and then collected).
---@param argv string[]
---@param cwd? string
---@return table|nil obj The `vim.SystemObj`, nil when it could not be started.
local function start(argv, cwd)
  local ok, obj = pcall(require("testing.start"), argv, { cwd = cwd, text = true })
  return ok and obj or nil
end

---End a process from `start` with its whole tree, and wait for that (Windows: `taskkill /T /F`; elsewhere SIGKILL).
---A wrapper's child goes with it: a scoop shim starts the real program suspended and resumes it only after it has
---put it into a job of its own; `vim.system`'s kill on a timeout ends the shim alone, and if that happens in between,
---the program stays suspended forever, holding the pipes of whoever started the run (a `git push` that waits for the
---end of the pre-push hook's output, `testing ci land`).
---@param obj table
local function kill_tree(obj)
  if require("testing.platform").is_windows() and obj.pid then
    local root = vim.uv.os_getenv("SystemRoot") or vim.uv.os_getenv("windir")
    local exe = root and (root .. "/System32/taskkill.exe") or "taskkill"
    pcall(function()
      vim.system({ exe, "/PID", tostring(obj.pid), "/T", "/F" }, { text = true }):wait(5000)
    end)
  end
  pcall(obj.kill, obj, 9)
end

---Collect a process from `start`: its trimmed stdout when it exited 0. One that does not end in time is ended with its
---whole tree (`kill_tree`), never the direct child alone.
---@param obj table|nil
---@param ms? integer How long to wait (default 10 s).
---@return string|nil out
---@return string|nil why Why there is no output.
local function collect(obj, ms)
  if not obj then
    return nil, "did not start"
  end
  local wait_ms = ms or 10000
  -- (a stand-in without `is_closing`, as specs pass, keeps the plain wait)
  if type(obj.is_closing) == "function" then
    -- fast events only, as `SystemObj:wait` does: no scheduled callback of an editor runs in between
    local ended = vim.wait(wait_ms, function()
      return obj:is_closing()
    end, 10, true)
    if not ended then
      kill_tree(obj)
      wait_ms = 2000
    end
  end
  local ok, res = pcall(obj.wait, obj, wait_ms)
  if not ok or not res then
    return nil, "no result"
  end
  if res.code ~= 0 then
    local first = vim.trim(res.stderr or ""):match("[^\r\n]*")
    if res.code == 124 then
      first = "not ended in time"
    end
    return nil, first ~= "" and first or ("exit code " .. tostring(res.code))
  end
  return vim.trim(res.stdout or "")
end

---@param planned Testing.Ci.Planned
---@param root string
---@param sv { out: fun(s: string), err: fun(s: string) }
---@param o? { keep?: (fun(f: Testing.Ci.Finding): boolean), all?: boolean } `keep`: only these findings count; `all`: the list has no cap (both `testing lint`).
---@return Testing.Ci.StepResult
local function run_process(planned, root, sv, o)
  local step = planned.step
  local errors, last = {}, {}
  local full = output_buffer()
  local matcher = require("testing.ci.report").matcher(step.efm, o and o.keep, o and o.all)
  -- a step without an error format of its own: the failure lines of common test runners, used only when it is red
  -- (`testing.ci.runners`), so that a red test suite of a repository is compared test by test
  local runner = step.efm == nil and not (o and o.keep) and require("testing.ci.runners").matcher()
    or nil
  local function remember(line)
    last[#last + 1] = line
    if #last > MAX_ERRORS then
      table.remove(last, 1)
    end
    full.add(line)
    matcher.feed(line)
    if runner then
      runner.feed(line)
    end
  end
  local argv = planned.argv --[[@as string[] ]]
  if planned.write then
    local ok_w, why = require("testing.ci.luarc").write(planned.write.path, planned.write.text)
    if not ok_w then
      return { name = step.name, state = "infra", ms = 0, errors = {}, reason = why }
    end
  end
  local handle = require("lib.nvim.system.job").start({
    command = argv[1],
    args = vim.list_slice(argv, 2),
    cwd = root,
    env = planned.env,
    kill_tree = true,
    timeout_ms = step.timeout_ms,
    on_stdout = function(_, line)
      sv.out(line)
      remember(line)
    end,
    on_stderr = function(_, line)
      sv.err(line)
      remember(line)
    end,
  })
  if type(handle) ~= "table" or type(handle.is_done) ~= "function" then
    -- an old lib.nvim ignored `kill_tree` and started a plain `vim.system` (no cwd, env or deadline): end it
    pcall(function()
      handle:kill(9)
    end)
    return {
      name = step.name,
      state = "infra",
      ms = 0,
      errors = {},
      reason = "lib.nvim is too old: system.job has no kill_tree (update lib.nvim)",
    }
  end
  local r = (handle --[[@as Lib.System.Job.TreeHandle]]).wait()
  for _, line in ipairs(last) do
    keep_error(errors, line)
  end
  if not r then
    return {
      name = step.name,
      state = "infra",
      ms = 0,
      errors = errors,
      findings = matcher.list,
      findings_total = matcher.total(),
      reason = "the step did not end",
    }
  end
  ---@type Testing.Ci.StepResult
  local result = {
    name = step.name,
    -- decided below
    state = "red",
    exit = r.code,
    ms = 0,
    errors = errors,
    findings = matcher.list,
    findings_total = matcher.total(),
    matched = matcher.matched(),
    timed_out = r.timed_out,
  }
  if r.code == -1 then
    result.state, result.reason = "infra", "could not start: " .. tostring(r.stderr)
  elseif r.timed_out then
    result.state, result.reason = "red", ("timed out after %d ms"):format(step.timeout_ms)
  elseif (r.signal or 0) ~= 0 or r.code == 137 then
    -- ended from outside (the system's out-of-memory kill, a shell reporting 128+9): what it printed is not all of it
    result.state, result.reason =
      "red", ("killed by signal %d"):format((r.signal or 0) ~= 0 and r.signal or 9)
  elseif r.code == 0 then
    result.state = "green"
  elseif step.skip_exit and r.code == step.skip_exit then
    -- the step says it could not check here (a tool it needs is missing): no proof, never red; its last line says why
    local why
    for i = #last, 1, -1 do
      if last[i]:match("%S") then
        why = vim.trim(last[i])
        break
      end
    end
    result.state, result.reason = "skipped", "skipped by the step" .. (why and (": " .. why) or "")
  else
    result.state = "red"
  end
  if runner and result.state == "red" and #result.findings == 0 and runner.total() > 0 then
    result.findings, result.findings_total, result.matched =
      runner.list, runner.total(), runner.matched()
  end
  -- a step that broke off before it looked at anything found nothing: no verdict, never a red one that the base
  -- can share (`testing.ci.unchecked`)
  if result.state == "red" and not result.reason and #(result.findings or {}) == 0 then
    local why = require("testing.ci.unchecked").why(errors)
    if why then
      result.state, result.reason = "infra", "could not check: " .. why
    end
  end
  if result.state == "red" or result.state == "infra" then
    result.output = full.text()
  end
  if result.state == "red" and not result.reason and #(result.findings or {}) == 0 then
    -- a red step without a finding says at least how it ended: a step that failed without a word left only
    -- "[gate] red" behind, and the pre-push hook of the tasks-vault blocked a push with nothing more to go on
    result.reason = ("exit %s%s"):format(tostring(r.code), #last == 0 and ", no output" or "")
  end
  return result
end

---@param path string
---@return integer|nil ns The modification time, nil when the file does not exist.
local function mtime_ns(path)
  local st = vim.uv.fs_stat(path)
  return st and (st.mtime.sec * 1e9 + (st.mtime.nsec or 0)) or nil
end

---The value of the last `--<name> x` / `--<name>=x` in `argv`, and whether the option is there at all.
---@param argv string[]
---@param name string
---@return string|nil value
---@return boolean present
local function last_option(argv, name)
  local value, present = nil, false
  for i, a in ipairs(argv) do
    if a == "--" then
      break
    end
    local v = a:match("^%-%-" .. name .. "=(.*)$")
    if v then
      value, present = v, true
    elseif a == "--" .. name then
      value, present = argv[i + 1], true
    end
  end
  return value, present
end

---Move the trace folders of a run (one per run id) from `from` to `to`: the suite step's state directory is a scratch
---directory that is removed afterwards, the traces of a child that timed out or crashed are what is left to look at.
---A folder that cannot be moved is copied file by file; what still fails is named in `errors`.
---@param from string
---@param to string
---@param errors string[]
local function move_traces(from, to, errors)
  local uv = vim.uv
  local dir = uv.fs_scandir(from)
  if not dir then
    return
  end
  vim.fn.mkdir(to, "p")
  while true do
    local name, kind = uv.fs_scandir_next(dir)
    if not name then
      break
    end
    local src, dst = from .. "/" .. name, to .. "/" .. name
    if kind == "directory" and not uv.fs_rename(src, dst) then
      -- another volume, or a folder of that name already there: copy what is inside
      vim.fn.mkdir(dst, "p")
      for file, fkind in testing_paths.dir(src) do
        if fkind == "file" and not uv.fs_copyfile(src .. "/" .. file, dst .. "/" .. file) then
          keep_error(errors, ("testing ci: a trace could not be kept: %s/%s"):format(src, file))
        end
      end
    end
  end
end

---@param planned Testing.Ci.Planned
---@param root string
---@param suite_args string[]
---@param sv table The services of the outer run (`out`, `err`, `env`, `script`).
---@param o { selects: boolean, stamp_out?: string, events?: string, keep_ir?: boolean, suite_ir?: string, suite_nothing?: boolean } `selects`:
---the suite options select part of the suite (a run that cannot earn a stamp); `stamp_out`: where the stamp goes
---(`--state-dir`); `events`: the suite's own events file; `keep_ir`: the suite leaves its Result-IR for a later step;
---`suite_ir`: that Result-IR, the hits of the surface gate; `suite_nothing`: the suite before reached no spec file.
---@return Testing.Ci.StepResult
---@return string|nil ir The Result-IR the suite wrote in this step.
---@return boolean|nil own The IR is ours (no `--json` of the caller): the run removes it.
local function run_inprocess(planned, root, suite_args, sv, o)
  local step = planned.step
  local command = step.inprocess
  local is_suite = command == "run"
  -- a stamp needs a full run (`testing stamp` refuses a selection with exit 2): a selected run is a plain run
  if is_suite and step.stamp and not o.selects then
    command = "stamp"
  end
  local rest = vim.deepcopy(planned.argv or {})
  if is_suite then
    vim.list_extend(rest, suite_args)
  end
  -- our own options go right after the root: an argument `--` of the caller's later on cannot turn them into paths
  local ours = {}
  local ir_path, own_ir, ir_before = nil, false, nil
  if is_suite then
    -- the suite's findings and verdict come from its Result-IR: the caller's `--json` (the run takes the last
    -- one), or one of ours
    ir_path = last_option(rest, "json")
    if not ir_path then
      ir_path, own_ir = vim.fn.tempname() .. "-ci-ir.json", true
      vim.list_extend(ours, { "--json", ir_path })
    end
    -- the caller's path is read as the run writes it: relative to the current directory
    ir_path = vim.fn.fnamemodify(ir_path, ":p")
    -- a file left from an earlier run is not this run's result
    ir_before = mtime_ns(ir_path)
  end
  -- the suite's events are no suite option of the caller's: a run with them is as complete as one without
  if is_suite and o.events then
    local _, has_events = last_option(rest, "events")
    if not has_events then
      vim.list_extend(ours, { "--events", o.events })
    end
  end
  -- the surface gate counts what the suite of this run exercised: its hits come from that suite's Result-IR
  if command == "surface" and not select(2, last_option(rest, "from")) then
    if not o.suite_ir and o.suite_nothing then
      return {
        name = step.name,
        state = "skipped",
        ms = 0,
        errors = {},
        reason = M.NOTHING_AFFECTED .. ": the suite ran no spec file, there are no hits to compare",
      }
    end
    -- a selected suite (`--affected`, `--file`, ...) exercised part of the plugin: every entry its specs did not reach
    -- would read as a regression against the baseline of a whole run
    if o.suite_ir and o.selects then
      return {
        name = step.name,
        state = "skipped",
        ms = 0,
        errors = {},
        reason = "the suite ran a selection: its hits are not the whole surface",
      }
    end
    if not o.suite_ir then
      return {
        name = step.name,
        state = "error",
        exit = M.EXIT_USAGE,
        ms = 0,
        errors = {},
        reason = "no Result-IR of a suite in this run: the surface gate reads its hits from the suite of the same run",
      }
    end
    vim.list_extend(ours, { "--from", o.suite_ir })
  end
  if command == "stamp" and o.stamp_out then
    local _, has_out = last_option(rest, "out")
    if not has_out then
      vim.list_extend(ours, { "--out", o.stamp_out })
    end
  end
  local argv = { command, root }
  if command == "sheets" then
    -- `testing sheets run` takes its roots as `--root` (repeatable): the pipeline's root unless the step names its own
    argv = { "sheets", "run" }
    if not select(2, last_option(rest, "root")) then
      vim.list_extend(argv, { "--root", root })
    end
  end
  vim.list_extend(argv, ours)
  vim.list_extend(argv, rest)

  local errors, last = {}, {}
  local full = output_buffer()
  -- the line `testing stamp` prints when it refuses the stamp: kept apart, the guard lines after it would push it out
  -- of `last` (MAX_ERRORS) and a red step would end without its reason
  local refusal
  -- the suite's selection reached no spec file (`testing.run.project`): it ran nothing, on purpose
  local nothing_affected = false
  local NOTHING_AFFECTED_LINE = require("testing.run.project").NOTHING_AFFECTED_LINE
  local function sink(fn)
    return function(s)
      fn(s)
      for line in tostring(s):gmatch("[^\n]+") do
        if command == "stamp" and line:match("^testing: stamp: not written") then
          refusal = line
        end
        if is_suite and line:sub(1, #NOTHING_AFFECTED_LINE) == NOTHING_AFFECTED_LINE then
          nothing_affected = true
        end
        last[#last + 1] = line
        if #last > MAX_ERRORS then
          table.remove(last, 1)
        end
        full.add(line)
      end
    end
  end
  -- the step's own environment, for the duration of the step: every outer value is saved before any is set
  -- The suite runs in a throwaway state and cache directory, whoever started `testing ci` (a terminal, the hook, the
  -- editor, CI): the same environment `scripts/test.sh` sets up, so a spec never writes into the user's real
  -- `stdpath("state")`. The step's own `env` wins.
  local env, scratch = planned.env, nil ---@type table<string, string>, string|nil
  -- the trace artifacts of a child that timed out or crashed are kept (docs/CHILD.md): asked for before the scratch
  -- directory is the state directory, moved there after the step
  local isolated = require("testing.run.isolated")
  local real_traces, scratch_traces = isolated.trace_base(), nil
  if is_suite then
    scratch = vim.fn.tempname() .. "-ci-scratch"
    env = vim.tbl_extend("keep", planned.env, {
      XDG_STATE_HOME = scratch .. "/state",
      XDG_CACHE_HOME = scratch .. "/cache",
    })
  end
  -- the trust store is the user's, not the scratch state directory's: resolved before the environment moves
  local trust_ctx = sv.trust
  if type(trust_ctx) == "table" and trust_ctx.store == nil then
    trust_ctx = vim.tbl_extend("force", trust_ctx, { store = require("testing.trust").path() })
  end
  local saved = {}
  for k in pairs(env) do
    saved[k] = vim.uv.os_getenv(k) or false
  end
  -- `vim.env`, not `uv.os_setenv`: Neovim 0.11 keeps what it read of the environment, and only its own setter drops
  -- that, so `stdpath()` would go on answering the real directories
  for k, v in pairs(env) do
    vim.env[k] = v
  end
  local incomplete ---@type string[]|nil
  local empty_shard ---@type string|nil
  -- every service of the outer run (state and cache directory, colour, the specs' fakes), only the sinks are ours
  local ok, code = pcall(
    require("testing.cli").main,
    argv,
    -- `metrics = false`: the pipeline records this run as one `ci` line, not a second `suite` line;
    -- `export_after = false`: the suite step runs in a throwaway state, its state is not the one the hubs read
    vim.tbl_extend("force", sv, {
      out = sink(sv.out),
      err = sink(sv.err),
      trust = trust_ctx,
      metrics = false,
      export_after = false,
      on_incomplete = function(files)
        incomplete = files
      end,
      on_empty_shard = function(why)
        empty_shard = why
      end,
    })
  )
  if scratch then
    scratch_traces = isolated.trace_base()
  end
  for k, v in pairs(saved) do
    vim.env[k] = v or nil
  end
  if scratch then
    -- only out of the scratch state: a step whose own env names XDG_STATE_HOME keeps its traces where they are
    if scratch_traces and planned.env.XDG_STATE_HOME == nil and scratch_traces ~= real_traces then
      local moved, why_not = pcall(move_traces, scratch_traces, real_traces, errors)
      if not moved then
        keep_error(errors, "testing ci: the traces could not be kept: " .. tostring(why_not))
      end
    end
    vim.fn.delete(scratch, "rf")
  end
  for _, line in ipairs(last) do
    keep_error(errors, line)
  end
  ---@type Testing.Ci.StepResult
  local result = { name = step.name, state = "red", ms = 0, errors = errors }
  if incomplete and #incomplete > 0 then
    result.incomplete = incomplete
  end
  local verdict
  local fresh_ir ---@type string|nil
  if ir_path then
    local now = mtime_ns(ir_path)
    local fresh = now ~= nil and (ir_before == nil or now ~= ir_before)
    fresh_ir = fresh and ir_path or nil
    local f = fresh and io.open(ir_path, "rb") or nil
    if f then
      local okd, ir = pcall(vim.json.decode, f:read("*a"))
      f:close()
      if okd then
        result.findings, result.findings_total = require("testing.ci.report").ir_findings(ir)
        local v = type(ir) == "table" and type(ir.run) == "table" and ir.run.verdict
        verdict = type(v) == "table" and v.kind or nil
        local unrun = type(v) == "table" and type(v.files) == "table" and tonumber(v.files.unrun)
        result.unrun = unrun and unrun > 0 and unrun or nil
        if is_suite and type(v) == "table" and type(v.files) == "table" then
          local cached, ran = tonumber(v.files.cached) or 0, tonumber(v.files.ran) or 0
          result.files = { selected = cached + ran, cached = cached, ran = ran }
        end
        local left = type(v) == "table"
          and type(v.files) == "table"
          and tonumber(v.files.deliberate)
        result.left_out = left and left > 0 and left or nil
      end
    end
    -- a later step of the run (the surface gate) reads it; the run removes it at its end
    if own_ir and not o.keep_ir then
      os.remove(ir_path)
    end
  end
  if not ok then
    result.state, result.exit, result.reason = "infra", M.EXIT_INFRA, tostring(code)
    result.output = full.text()
    return result, fresh_ir, own_ir
  end
  result.exit = code
  if is_suite then
    -- the suite is green only when its own result says so: an exit code 0 without a result (`--help`,
    -- `--cache-clear`, a run that wrote nothing) proves nothing
    if code == 0 and (verdict == "green" or verdict == "green-partial") then
      result.state, result.partial = "green", verdict == "green-partial"
    elseif code == 0 and (nothing_affected or empty_shard) then
      result.state = "skipped"
      result.reason = ("%s: %s, no spec ran"):format(
        M.NOTHING_AFFECTED,
        empty_shard or "the selection reached no spec file"
      )
      result.nothing_affected = true
    elseif code == 0 then
      result.state, result.reason = "infra", "the suite wrote no result (Result-IR)"
    elseif code == 1 and command == "stamp" and verdict == "green-partial" then
      -- `testing stamp` exits 1 when it cannot write a stamp: a green-partial suite is partial, not red
      result.state, result.partial = "green", true
      result.reason = "no stamp: the suite is green-partial"
    elseif code == 1 then
      result.state = "red"
      -- every case passed, the stamp was refused: say why (the refusal line is no finding)
      if command == "stamp" and refusal and (result.findings_total or 0) == 0 then
        result.reason = (refusal:gsub("^testing: stamp: ", ""))
        table.insert(errors, 1, refusal)
        errors[MAX_ERRORS + 1] = nil
      end
    else
      result.state = code == M.EXIT_USAGE and "error" or "infra"
    end
  elseif command == "check-start" and code == require("testing.check_start").EXIT_SKIP then
    -- an app that could not be asked (not built, no answer): no proof, never red; the last line says why
    local why
    for i = #last, 1, -1 do
      if last[i]:match("%S") then
        why = vim.trim(last[i])
        break
      end
    end
    result.state, result.reason = "skipped", "skipped by the step" .. (why and (": " .. why) or "")
  else
    result.state = code == 0 and "green"
      or code == 1 and "red"
      or code == M.EXIT_USAGE and "error"
      or "infra"
  end
  if result.state == "red" or result.state == "infra" or result.state == "error" then
    result.output = full.text()
  end
  return result, fresh_ir, own_ir
end

---@param results Testing.Ci.StepResult[]
---@return integer exit
---@return string|nil deciding The first step whose state decided the exit code.
local function exit_code(results)
  local worst = M.EXIT_OK
  for _, r in ipairs(results) do
    if r.state == "infra" then
      worst = M.EXIT_INFRA
    elseif r.state == "error" and worst ~= M.EXIT_INFRA then
      worst = M.EXIT_USAGE
    elseif r.state == "red" and worst == M.EXIT_OK then
      worst = M.EXIT_FAILED
    end
  end
  local want = ({ [M.EXIT_FAILED] = "red", [M.EXIT_USAGE] = "error", [M.EXIT_INFRA] = "infra" })[worst]
  for _, r in ipairs(results) do
    if r.state == want then
      return worst, r.name
    end
  end
  return worst, nil
end

---@class Testing.Ci.Facts
---@field repo string
---@field commit? string
---@field tree? string
---@field dirty? boolean
---@field why? string Why git named no commit and tree, in a repository.
---@field status? string The porcelain status (compared at the end: a step that changed the tree).
---@field legacy_ignored boolean git ignores `.ci-last.json`.

---Commit, tree, dirty state and whether `.ci-last.json` is ignored, taken BEFORE the first step (the document is
---about what was tested), with the processes started together. Unknown values stay nil (no git, not a
---repository): never `dirty = false` for a commit nobody knows.
---@param root string
---@return Testing.Ci.Facts
local function git_facts(root)
  local revs = start({ "git", "rev-parse", "HEAD", "HEAD^{tree}" }, root)
  local status = start({ "git", "--no-optional-locks", "status", "--porcelain" }, root)
  local ignore = start({ "git", "check-ignore", "-q", ".ci-last.json" }, root)
  local facts = { repo = vim.fs.basename(root), legacy_ignored = false }
  local out, why = collect(revs)
  if why and not why:find("not a git repository", 1, true) then
    facts.why = why
  end
  if out then
    local lines = vim.split(out, "\n", { trimempty = true })
    facts.commit, facts.tree = lines[1], lines[2]
  end
  local st = collect(status)
  if facts.commit and st ~= nil then
    facts.status, facts.dirty = st, st ~= ""
  end
  facts.legacy_ignored = collect(ignore) ~= nil
  return facts
end

---Start `--version` of every tool a plan will run (together; collect each with `collect`).
---@param planned Testing.Ci.Planned[]
---@return table<string, table> started By step name.
local function start_versions(planned)
  local versions = {}
  for _, p in ipairs(planned) do
    local step = p.step
    if not p.skip and not step.inprocess and step.version_argv then
      -- ask the tool that will run (the found path), not a bare name: libuv cannot start a `.cmd` by name
      local version_argv = vim.deepcopy(step.version_argv) --[[@as string[] ]]
      if p.argv and step.argv and version_argv[1] == step.argv[1] then
        version_argv[1] = p.argv[1]
      end
      versions[step.name] = start(version_argv)
    end
  end
  return versions
end

---After the steps: did HEAD move, did the tree change? (Started together.)
---@param root string
---@param facts Testing.Ci.Facts
---@return boolean head_moved
---@return boolean tree_changed
---@return boolean head_unknown HEAD could not be read after the run (not even with a longer wait).
local function after_facts(root, facts)
  if not facts.commit then
    return false, false, false
  end
  local head = start({ "git", "rev-parse", "HEAD" }, root)
  local status = facts.status
    and start({ "git", "--no-optional-locks", "status", "--porcelain" }, root)
  local now = collect(head)
  if now == nil then
    -- a git that did not answer in time (a machine at 100 % CPU) is not a HEAD that moved: once more, longer
    now = collect(start({ "git", "rev-parse", "HEAD" }, root), 60000)
  end
  local st = status and collect(status)
  return now ~= nil and now ~= facts.commit,
    facts.status ~= nil and st ~= nil and st ~= facts.status,
    now == nil
end
M._after_facts = after_facts

---Write the document (state directory, `--json`) and the transitional `.ci-last.json` where git ignores it.
---@param doc table
---@param root string
---@param json_path string|nil
---@param state_dir string|nil
---@param legacy_ignored boolean
---@return string[] notes One per write that failed (a failed write is exit 3).
local function write_doc(doc, root, json_path, state_dir, legacy_ignored)
  local canonical = require("lib.nvim.json.canonical")
  local atomic = require("lib.nvim.fs.write.atomic")
  local notes = {}
  local dir = require("testing.state").dir(root, { state_dir = state_dir })
  -- the whole output of a red step (not only the 20 lines of `errors`): one file per step beside the document
  -- the files belong to the document of this run: those of an earlier red run must not stay beside a green one
  vim.fn.delete(dir .. "/ci-output", "rf")
  local shown = {}
  for k, v in pairs(doc) do
    shown[k] = v
  end
  shown.steps = {}
  for i, st in ipairs(doc.steps) do
    local copy = {}
    for k, v in pairs(st) do
      if k ~= "output" then
        copy[k] = v
      end
    end
    if type(st.output) == "string" and st.output ~= "" then
      local name = tostring(st.name):gsub("[^%w%-_.]", "_")
      local path = ("%s/ci-output/%s.log"):format(dir, name)
      local ok, err = atomic(path, st.output .. "\n", { mkdirp = true })
      if ok then
        copy.output_file = path
      else
        notes[#notes + 1] = ("cannot write %s: %s"):format(path, tostring(err))
      end
    end
    shown.steps[i] = copy
  end
  local text = canonical.encode(shown) .. "\n"
  -- (a run that stopped before its first step proves nothing and never replaces a profile's document)
  local complete = #doc.steps > 0
    and not doc.partial
    and not doc.head_moved
    and not doc.tree_changed
  -- `ci.json` is the last run; a complete run is also `ci-<profile>.json`, which a later `--step` or another
  -- profile never replaces (the proof `testing ci verify` reads)
  local paths = { dir .. "/ci.json" }
  if complete and type(doc.profile) == "string" then
    paths[#paths + 1] = dir .. "/ci-" .. doc.profile .. ".json"
  end
  for _, path in ipairs(paths) do
    local locked, note = require("testing.statelock").with(path, function()
      local ok, err = atomic(path, text, { mkdirp = true })
      if not ok then
        notes[#notes + 1] = ("cannot write %s: %s"):format(path, tostring(err))
      end
    end)
    if not locked then
      notes[#notes + 1] = note or ("cannot lock %s"):format(path)
    end
  end
  if json_path then
    local ok, err = atomic(vim.fn.fnamemodify(json_path, ":p"), text, { mkdirp = true })
    if not ok then
      notes[#notes + 1] = ("cannot write %s: %s"):format(json_path, tostring(err))
    end
  end
  -- transitional: the old `.ci-last.json` of `scripts/ci.sh`, only where git ignores it (never dirty the tree).
  -- Written for every run the old script would have recorded: the whole pipeline (also when its only gap is a suite
  -- with a skipped case, which the old script called green), and a run that could not start for a missing tool
  -- (the old script: red, "<tool> missing"). Not for a narrowed run (`--step`, suite options) or a moving tree.
  ---@type { state: string, note: string }|nil
  local legacy
  local why = type(doc.partial_why) == "string" and doc.partial_why or ""
  local narrowed = why:find("--step", 1, true) or why:find("suite options", 1, true)
  if legacy_ignored and not narrowed and not doc.head_moved and not doc.tree_changed then
    -- a step that really ran green: a run in which every step skipped (another system, a skip_exit) tested nothing
    local tested = false
    for _, st in ipairs(doc.steps) do
      tested = tested or st.state == "green"
    end
    local green = doc.verdict == "green" or doc.verdict == "green-partial"
    if #doc.steps > 0 and (tested or not green) then
      -- a red result is always written (a stale green must not stay); a green one says when it was partial
      legacy = {
        state = green and "green" or "red",
        note = green and (doc.partial and ("partial: " .. why) or "")
          or tostring(doc.first_red ~= vim.NIL and doc.first_red or doc.verdict),
      }
    elseif doc.verdict == "infra" then
      legacy = { state = "red", note = tostring((doc.problems or {})[1] or "infra") }
    end
  end
  if legacy then
    local legacy_text = vim.json.encode({
      repo = doc.repo,
      commit = type(doc.commit) == "string" and doc.commit or "unknown",
      dirty = doc.dirty == true,
      time = doc.time,
      state = legacy.state,
      note = legacy.note,
    })
    local ok, err = atomic(root .. "/.ci-last.json", legacy_text .. "\n", {})
    if not ok then
      notes[#notes + 1] = ("cannot write %s/.ci-last.json: %s"):format(root, tostring(err))
    end
  end
  return notes
end

---@param ms integer
---@return string
local function seconds(ms)
  return require("testing.ci.report").seconds(ms)
end

---Write the document of a run that happened elsewhere (the snapshot of `testing ci --snapshot`) the way a run writes
---its own: `ci.json`, and `ci-<profile>.json` when the run was complete, plus `json_path` when given.
---@param doc table `testing-ci/1`
---@param root string The repository whose state gets it.
---@param json_path? string
---@param state_dir? string
---@return string[] notes One per write that failed.
function M.write_proof(doc, root, json_path, state_dir)
  return write_doc(doc, root, json_path, state_dir, false)
end

---Helpers `testing.ci.verify` and `testing.lint` share with a run (not an API).
M.internal = {
  plan = plan,
  run_process = run_process,
  git_facts = git_facts,
  start_versions = start_versions,
  collect = collect,
  unshim = unshim,
  find_tool = find_tool,
  this_os = this_os,
}

-- The subcommands that read `--state-dir`, and those that have none.
local SUB_WITH_STATE_DIR = {
  verify = true,
  commit = true,
  land = true,
  remote = true,
  overview = true,
  ["tag-check"] = true,
}
local SUB_WITHOUT_STATE_DIR = {
  hook = true,
  release = true,
  list = true,
  ["runner-guard"] = true,
  trust = true,
  reuse = true,
  superseded = true,
  ["land-branch"] = true,
  train = true,
}

---`scripts/test.sh ci <sub>` puts its `--state-dir <dir>` in front of the subcommand (copies of the script older
---than the list in its template do so for every subcommand but `verify`, `list` and `hook`). A subcommand that reads
---it gets it right after its name, one that has none goes on without it; the pipeline (no subcommand) keeps it.
---@param argv string[]
---@return string[]
local function state_dir_after_sub(argv)
  local n, joined
  if argv[1] == "--state-dir" and argv[2] ~= nil then
    n, joined = 2, "--state-dir=" .. argv[2]
  elseif (argv[1] or ""):match("^%-%-state%-dir=.") then
    n, joined = 1, argv[1]
  else
    return argv
  end
  local sub = argv[n + 1]
  local rest = vim.list_slice(argv, n + 2)
  if SUB_WITH_STATE_DIR[sub] then
    table.insert(rest, 1, joined)
  elseif not SUB_WITHOUT_STATE_DIR[sub] then
    return argv
  end
  table.insert(rest, 1, sub)
  return rest
end

---Words `testing ci trust` would ignore: a second repository or commit, a commit or repository its action does not
---take, two actions at once, a note that nothing records. `testing.ci.runner_guard` keeps the last of two and drops the
---rest, so the check is here, before it reads the list. Also options without a repository, a commit id or an action
---(`--runners=<dir>`): a release of the default branch tip that nobody named, which the bare `ci trust` refuses.
---Nil: nothing to refuse (also for what it refuses itself).
---@param argv string[] The arguments after `trust`.
---@return string|nil problem
local function trust_surplus(argv)
  local rg = require("testing.ci.runner_guard")
  local a = rg.parse_trust(argv)
  if not a then
    return nil
  end
  local repos, shas = 0, 0
  for _, p in ipairs(a.positional) do
    if rg.repo_key(p) then
      repos = repos + 1
    else
      shas = shas + 1
    end
  end
  if repos > 1 then
    return "two repositories"
  end
  if shas > 1 then
    return "two commit ids"
  end
  local actions = {}
  for _, name in ipairs({ "list", "show", "revoke", "pushed", "mode" }) do
    if a[name] then
      actions[#actions + 1] = "--" .. name
    end
  end
  if #actions > 1 then
    return "one of them at a time: " .. table.concat(actions, ", ")
  end
  if (a.list or a.pushed) and #a.positional > 0 then
    return actions[1] .. " takes no repository and no commit id"
  end
  if a.mode and shas > 0 then
    return "--mode takes no commit id"
  end
  if a.note and (a.list or a.revoke or a.pushed or a.mode) then
    return "--note goes with a release, not with " .. actions[1]
  end
  -- the bare `ci trust` (no argument at all) is refused by `trust_main` itself
  if #argv > 0 and #a.positional == 0 and #actions == 0 then
    return "no repository and no commit id: this would trust the default branch tip, unasked"
  end
  return nil
end

---`testing ci ...`.
---@param argv string[] The arguments after `ci`.
---@param sv table `out`, `err` (sinks), `env`, `script`; `state_dir` (specs).
---@return integer exit_code
function M.main(argv, sv)
  argv = state_dir_after_sub(argv)
  if argv[1] == "verify" then
    return require("testing.ci.verify").main(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "commit" then
    local rest = vim.list_slice(argv, 2)
    local code = require("testing.ci.commit").main(rest, sv)
    -- the final check before a push: the export the hubs read (only when the entry armed it, TESTING_EXPORT_DIR)
    require("testing.export.auto").after("commit", rest, sv)
    return code
  end
  -- the hosted CI checks a commit on a branch of its own, main moves to it when green (testing.ci.land)
  if argv[1] == "land" then
    local rest = vim.list_slice(argv, 2)
    local code = require("testing.ci.land").main(rest, sv)
    require("testing.export.auto").after("land", rest, sv)
    return code
  end
  -- a cloud session's claude/* branch, replayed with the device key (GIT-09)
  if argv[1] == "land-branch" then
    return require("testing.ci.land_branch").main(vim.list_slice(argv, 2), sv)
  end
  -- the commits that wait to land, and who approved them; pushes nothing
  if argv[1] == "train" then
    return require("testing.ci.train").main(vim.list_slice(argv, 2), sv)
  end
  -- which jobs of a hosted run another run already proved green; is this commit overtaken (testing.ci.reuse)
  if argv[1] == "reuse" or argv[1] == "superseded" then
    return require("testing.ci.reuse").main(argv[1], vim.list_slice(argv, 2), sv)
  end
  -- before the multi-repository run: `remote --repos-root` is not `testing ci --repos-root`
  if argv[1] == "remote" then
    return require("testing.ci.remote").main(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "tag-check" then
    return require("testing.ci.tag_check").main(vim.list_slice(argv, 2), sv)
  end
  -- reads only, also with --repos-root: never the multi-repository run
  if argv[1] == "overview" then
    return require("testing.ci.overview").main(vim.list_slice(argv, 2), sv)
  end
  -- `hook install --all --repos-root=<dir>` is the hook verb, not the multi-repository run
  if argv[1] == "hook" then
    return require("testing.ci.hook").main(vim.list_slice(argv, 2), sv)
  end
  -- show, ask, release and re-run the refused jobs: the short way after a refused job (a wizard in a terminal).
  -- Before the multi-repository run: `release --repos` is its first step, not `testing ci --repos=<a,b>`
  if argv[1] == "release" then
    return require("testing.ci.release").main(vim.list_slice(argv, 2), sv)
  end
  if require("testing.ci.repos").wanted(argv) then
    return require("testing.ci.repos").main(argv, sv)
  end
  if argv[1] == "list" then
    return require("testing.ci.list").main(vim.list_slice(argv, 2), sv)
  end
  -- the protection of the local self-hosted runner from foreign code (docs/RUNNER-GUARD.md)
  if argv[1] == "runner-guard" then
    return require("testing.ci.runner_guard").main(vim.list_slice(argv, 2), sv)
  end
  if argv[1] == "trust" then
    local rest = vim.list_slice(argv, 2)
    local surplus = trust_surplus(rest)
    if surplus then
      sv.err("testing ci trust: " .. surplus .. "; nothing done")
      sv.err(require("testing.ci.runner_guard").USAGE)
      return M.EXIT_USAGE
    end
    return require("testing.ci.runner_guard").trust_main(rest, sv)
  end
  -- the word of `testing ci land` to the pre-push hook (`ci verify` answers `landed`) is for the hook alone: a run the
  -- hook starts (its profile, on a snapshot or in the tree) and every spec in it must never see it
  if vim.uv.os_getenv("TESTING_LAND_PUSH") then
    vim.env.TESTING_LAND_PUSH = nil
  end
  local out, err = sv.out, sv.err
  local args, problem = M.parse(argv)
  if not args then
    err("testing ci: " .. tostring(problem))
    err(M.USAGE)
    return M.EXIT_USAGE
  end
  if args.help then
    out(M.USAGE)
    return M.EXIT_OK
  end
  local root = testing_paths.root(args.root):gsub("/$", "")
  if vim.fn.isdirectory(root) ~= 1 then
    local not_dir = ("root %s is not a directory"):format(args.root)
    err("testing ci: " .. not_dir)
    -- a UI that reads a fixed events file must not find the last run's green there
    local bad_root_events = require("testing.ci.events").open(args.events, err)
    bad_root_events.emit(
      "run_start",
      { profile = args.profile or vim.NIL, root = vim.fs.basename(root), steps = {} }
    )
    bad_root_events.emit(
      "run_done",
      { verdict = "error", exit = M.EXIT_USAGE, problems = { not_dir } }
    )
    bad_root_events.close()
    return M.EXIT_USAGE
  end
  -- containers too: each target runs the pipeline in turn (testing.ci.on); `--on=host` alone is a plain run
  if args.on and not (#args.on == 1 and args.on[1] == "host") then
    if args.snapshot then
      err("testing ci: --on with a container target does not go with --snapshot")
      return M.EXIT_USAGE
    end
    return require("testing.ci.on").main(argv, args, root, sv)
  end
  if args.snapshot then
    return require("testing.ci.snapshot_run").main(args, root, sv)
  end
  if args.rev then
    err("testing ci: --rev only goes with --snapshot")
    return M.EXIT_USAGE
  end
  if args.force then
    err("testing ci: --force only goes with --snapshot")
    return M.EXIT_USAGE
  end
  if args.with then
    err("testing ci: --with only goes with --snapshot")
    return M.EXIT_USAGE
  end
  local report = require("testing.ci.report")
  local agent = args.agent
  if agent == nil then
    agent = require("testing.report.agent").choose(nil, sv.env) == "agent"
  end
  local state_dir = args.state_dir and testing_paths.root(args.state_dir) or sv.state_dir

  ---A run that stops before its first step still leaves its document (never yesterday's green one) and its
  ---reports; the problems go to stderr, the agent report's first line is the verdict.
  ---@param code integer
  ---@param problems string[]
  ---@param profile_name? string
  ---@param with_usage? boolean
  ---@param narrowed? boolean `--step` or suite options: a narrowed run never writes the transitional file
  ---@return integer
  local function stop_early(code, problems, profile_name, with_usage, narrowed)
    for _, p in ipairs(problems) do
      err("testing ci: " .. p)
    end
    if with_usage then
      err(M.USAGE)
    end
    local doc = {
      schema = M.SCHEMA,
      repo = vim.fs.basename(root),
      os = this_os(),
      profile = profile_name or vim.NIL,
      partial = false,
      verdict = code == M.EXIT_USAGE and "error" or "infra",
      exit = code,
      first_red = vim.NIL,
      problems = problems,
      time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      steps = {},
    }
    local early_events = require("testing.ci.events").open(args.events, err)
    early_events.emit(
      "run_start",
      { profile = profile_name or vim.NIL, root = vim.fs.basename(root), steps = {} }
    )
    early_events.emit("run_done", { verdict = doc.verdict, exit = code, problems = problems })
    early_events.close()
    -- the old script recorded a missing tool as red: so does the transitional file, where git ignores it, for the
    -- commit that was checked out (a narrowed run records nothing)
    local legacy_ignored = false
    if code == M.EXIT_INFRA and not narrowed then
      local ok_git, gf = pcall(git_facts, root)
      if ok_git and gf then
        legacy_ignored = gf.legacy_ignored
        doc.commit = gf.commit or vim.NIL
        doc.dirty = gf.dirty == nil and vim.NIL or gf.dirty
      end
    end
    for _, note in ipairs(write_doc(doc, root, args.json, state_dir, legacy_ignored)) do
      err("testing ci: " .. note)
    end
    if args.junit then
      pcall(
        require("lib.nvim.fs.write.atomic"),
        vim.fn.fnamemodify(args.junit, ":p"),
        report.junit(doc),
        {
          mkdirp = true,
        }
      )
    end
    if agent then
      for _, line in ipairs(report.agent(doc)) do
        out(line)
      end
    end
    return code
  end

  -- the `ci` section, or the pipeline derived from the repository (a Lua project without profiles of its own)
  local pipeline, problems = schema.load(root)
  if not pipeline then
    return stop_early(M.EXIT_USAGE, problems or {})
  end

  local profile = args.profile or pipeline.default
  if not pipeline.profiles[profile] then
    local names = vim.tbl_keys(pipeline.profiles)
    table.sort(names)
    return stop_early(
      M.EXIT_USAGE,
      { ("unknown profile %s (profiles: %s)"):format(profile, table.concat(names, ", ")) }
    )
  end
  local names = pipeline.profiles[profile]
  local partial_why = {}
  if args.steps then
    if #args.steps == 0 then
      return stop_early(M.EXIT_USAGE, { "--step names no step" }, profile)
    end
    local chosen, seen = {}, {}
    for _, s in ipairs(args.steps) do
      if not pipeline.steps[s] then
        local known = vim.tbl_keys(pipeline.steps)
        table.sort(known)
        return stop_early(
          M.EXIT_USAGE,
          { ("unknown step %s (steps: %s)"):format(s, table.concat(known, ", ")) },
          profile
        )
      end
      if not seen[s] then
        seen[s] = true
        chosen[#chosen + 1] = s
      end
    end
    names = chosen
    partial_why[#partial_why + 1] = "--step"
  end

  local suite_selects = false
  -- options after `--` reach the suite step: a selection there (`--file`, `--filter`, `--shard`, ...) is part of the
  -- suite only, so the run is partial (the same rule as a stamp, which refuses them)
  local has_suite = false
  for _, n in ipairs(names) do
    has_suite = has_suite or pipeline.steps[n].inprocess == "run"
  end
  for _, a in ipairs(args.suite_args) do
    if schema.NO_RUN_OPTIONS[a] then
      return stop_early(M.EXIT_USAGE, {
        ("%s after -- runs no suite; call `testing %s` itself"):format(
          a,
          a == "-h" and "--help" or a
        ),
      }, profile)
    end
  end
  if #args.suite_args > 0 then
    local run_args, bad =
      require("testing.args").parse(vim.list_extend({ "run", root }, args.suite_args))
    if not run_args then
      return stop_early(M.EXIT_USAGE, { "the options after --: " .. tostring(bad) }, profile)
    end
    local selects = require("testing.stamp.write").refuse(run_args)
    if not has_suite and selects then
      return stop_early(
        M.EXIT_USAGE,
        { "options after -- go to the suite step, and no suite step is selected" },
        profile
      )
    end
    if not has_suite then
      -- how the suite would run (`--cached`, `--jobs`): nothing to say without one. `ci commit` runs only the red steps
      -- at the base, with the options the commit ran.
      err("testing ci: no suite step is selected; the options after -- are not used")
      args.suite_args = {}
    elseif selects then
      suite_selects = true
      partial_why[#partial_why + 1] = "suite options"
    end
  end

  local planned, code, why = plan(pipeline, names, root, { state_dir = state_dir })
  if not planned then
    return stop_early(code --[[@as integer]], why, profile, nil, #partial_why > 0)
  end
  if args.step_args then
    if not args.steps then
      return stop_early(M.EXIT_USAGE, { "--step-args needs --step" }, profile)
    end
    local bad = M.append_step_args(planned, args.step_args)
    if bad then
      return stop_early(M.EXIT_USAGE, { bad }, profile)
    end
  end

  -- a run with the whole suite is a heavy run: one at a time on this machine (testing.queue). Lint alone (the `fast`
  -- run of the pre-push hook) and a selected suite never wait.
  local queue = require("testing.queue")
  local queued
  if has_suite and not suite_selects then
    local waited_too_long
    queued, waited_too_long = queue.acquire(
      (sv --[[@as table]]).queue,
      ("testing ci %s of %s"):format(profile, vim.fs.basename(root)),
      err
    )
    if not queued then
      return stop_early(M.EXIT_INFRA, { "queue: " .. tostring(waited_too_long) }, profile)
    end
  end

  -- every process of our own is started now and collected later: git facts and the tool versions
  local facts = git_facts(root)
  if facts.why then
    err("testing ci: git named no commit and tree for this run: " .. facts.why)
  end
  -- the run inside a container of `testing ci --on=<target>`: the repository is read-only there (no .ci-last.json)
  local target = vim.uv.os_getenv(require("testing.ci.on").TARGET_ENV)
  if target and target ~= "" then
    facts.legacy_ignored = false
  else
    target = nil
  end
  local versions = start_versions(planned)

  -- the agent report replaces the streamed output: verdict first, then only the findings
  ---@param _ string
  local function quiet(_) end
  local say = agent and quiet or out
  local step_sv = agent and vim.tbl_extend("force", sv, { out = quiet, err = quiet }) or sv
  -- a suite that stands names its spec under the state directory the caller gave (`testing.run.heartbeat`)
  if state_dir then
    vim.fn.mkdir(state_dir, "p")
    step_sv = vim.tbl_extend("force", step_sv, { running_file = state_dir .. "/running.txt" })
  end
  -- asked for now, before the suite step points the state directory at a scratch directory: the stamp must outlive it
  local stamp_out = require("testing.stamp").path(root, { state_dir = state_dir })

  -- the events of the run; the suite's own (file n of m) go next to them unless --suite-events names a file
  local events = require("testing.ci.events").open(args.events, err)
  local suite_events = args["suite-events"]
    or (args.events and args.events ~= "" and (args.events .. ".suite.ndjson"))
    or nil
  if suite_events and not args["suite-events"] then
    -- the default file of an earlier run is gone before this one starts
    os.remove(vim.fn.fnamemodify(suite_events, ":p"))
  end
  local step_names = {}
  for _, p in ipairs(planned) do
    step_names[#step_names + 1] = p.step.name
  end
  events.emit("run_start", { profile = profile, root = vim.fs.basename(root), steps = step_names })

  local started = os.time()
  local results, first_red = {}, nil
  local stop, ran = false, 0
  -- a surface gate reads the hits of this run's suite: the suite then really runs and leaves its Result-IR
  local wants_ir = false
  for _, p in ipairs(planned) do
    wants_ir = wants_ir or (not p.skip and p.step.inprocess == "surface")
  end
  local suite_ir, own_suite_ir ---@type string|nil, string|nil
  local suite_nothing = false
  for _, p in ipairs(planned) do
    local step = p.step
    ---@type Testing.Ci.StepResult
    local r
    if p.skip then
      r = { name = step.name, state = "skipped", ms = 0, errors = {}, reason = p.skip }
      say(("== %s (skipped: %s)"):format(step.name, p.skip))
    elseif stop then
      r = {
        name = step.name,
        state = "skipped",
        ms = 0,
        errors = {},
        reason = "an earlier step failed",
      }
    else
      ran = ran + 1
      say(
        ("== %s%s"):format(
          step.name,
          p.argv and #p.argv > 0 and not step.inprocess and (": " .. table.concat(p.argv, " "))
            or ""
        )
      )
      for _, note in ipairs(p.notes or {}) do
        say("   " .. note)
      end
      local t0 = vim.uv.hrtime()
      local reused = args.reuse
        and not wants_ir
        and step.inprocess == "run"
        and step.stamp
        and not suite_selects
        and #args.suite_args == 0
        and require("testing.ci.verify").suite_status(
            root,
            state_dir,
            step_sv,
            { allow_dirty = true }
          )
          == "verified"
      -- the suite's own events file is named only when this run writes it: not for a suite reused from its stamp,
      -- not when the step's own args or the options after -- bring an --events of their own (as run_inprocess reads them)
      local _, own_events =
        last_option(vim.list_extend(vim.deepcopy(p.argv or {}), args.suite_args), "events")
      events.emit("step_start", {
        step = step.name,
        index = #results + 1,
        total = #planned,
        suite_events = step.inprocess == "run" and not reused and not own_events and suite_events
          or nil,
      })
      if reused then
        r = {
          name = step.name,
          state = "green",
          exit = 0,
          ms = 0,
          errors = {},
          reason = "reused: its stamp verifies",
        }
      elseif step.inprocess then
        local ir, ours
        r, ir, ours = run_inprocess(p, root, args.suite_args, step_sv, {
          selects = suite_selects,
          stamp_out = stamp_out,
          events = suite_events,
          keep_ir = wants_ir,
          suite_ir = suite_ir,
          suite_nothing = suite_nothing,
        })
        if step.inprocess == "run" then
          suite_ir = ir
          suite_nothing = r.nothing_affected == true
          if suite_nothing then
            partial_why[#partial_why + 1] = "suite: " .. M.NOTHING_AFFECTED
          end
          -- ours (not the caller's --json): removed when the run ends
          own_suite_ir = ours and ir or own_suite_ir
        end
        if r.partial and r.state == "green" and not suite_selects then
          partial_why[#partial_why + 1] = "suite green-partial"
        end
      else
        r = run_process(p, root, step_sv)
        if r.state == "skipped" then
          partial_why[#partial_why + 1] = step.name .. " skipped itself"
        end
      end
      r.ms = math.floor((vim.uv.hrtime() - t0) / 1e6)
      say(
        ("-- %s: %s (%s)%s"):format(
          step.name,
          r.state,
          seconds(r.ms),
          r.reason and (", " .. clean(r.reason)) or ""
        )
      )
      if r.state ~= "green" and r.state ~= "skipped" then
        first_red = first_red or step.name
        if not args.keep_going then
          stop = true
        end
      end
    end
    local v = versions[step.name]
    if v then
      local line = collect(v)
      r.tool_version = line and vim.trim(line:match("[^\r\n]+") or "") or nil
    end
    r.volatile = step.volatile
    results[#results + 1] = r
    events.emit("step_end", {
      step = step.name,
      index = #results,
      total = #planned,
      state = r.state,
      ms = r.ms,
      exit = r.exit,
      reason = r.reason,
      findings_total = r.findings_total or 0,
    })
  end
  if own_suite_ir then
    os.remove(own_suite_ir)
  end
  if ran == 0 then
    partial_why[#partial_why + 1] = "no step ran on " .. this_os()
  end

  local exit, deciding = exit_code(results)
  -- a commit, a checkout or a step that changed files: the document must not claim the new tree was tested
  local head_moved, tree_changed, head_unknown = after_facts(root, facts)
  if head_moved then
    err("testing ci: HEAD moved during the run; the result is about " .. facts.commit)
  elseif head_unknown then
    -- nothing says the tested commit is still the checked-out one: no proof, but no claim that it moved either
    partial_why[#partial_why + 1] = "HEAD could not be read after the run"
    err(
      "testing ci: git did not answer after the run (busy machine?); HEAD is not known, the result is partial"
    )
  end
  if tree_changed then
    partial_why[#partial_why + 1] = "the tree changed during the run"
    err("testing ci: the working tree changed during the run (a step wrote files)")
  end
  local partial = #partial_why > 0
  local steps_doc = {}
  for _, r in ipairs(results) do
    local findings = {}
    for _, f in ipairs(r.findings or {}) do
      findings[#findings + 1] = {
        file = f.file,
        spec = f.spec,
        line = f.line or vim.NIL,
        col = f.col or vim.NIL,
        text = f.text,
      }
    end
    steps_doc[#steps_doc + 1] = {
      name = r.name,
      state = r.state,
      exit = r.exit == nil and vim.NIL or r.exit,
      ms = r.ms,
      tool_version = r.tool_version or vim.NIL,
      reason = r.reason or vim.NIL,
      volatile = r.volatile or nil,
      unrun = r.unrun,
      left_out = r.left_out,
      files = r.files,
      incomplete = r.incomplete,
      errors = r.errors,
      output = r.output,
      findings = findings,
      findings_total = r.findings_total or 0,
    }
  end
  local function verdict_of(x)
    return x == M.EXIT_OK and (partial and "green-partial" or "green")
      or x == M.EXIT_FAILED and "red"
      or x == M.EXIT_USAGE and "error"
      or "infra"
  end
  local doc = {
    schema = M.SCHEMA,
    repo = facts.repo,
    commit = facts.commit or vim.NIL,
    tree = facts.tree or vim.NIL,
    dirty = facts.dirty == nil and vim.NIL or facts.dirty,
    head_moved = head_moved,
    tree_changed = tree_changed,
    os = this_os(),
    profile = profile,
    partial = partial,
    partial_why = partial and table.concat(partial_why, ", ") or vim.NIL,
    suite_args = args.suite_args,
    verdict = verdict_of(exit),
    exit = exit,
    first_red = first_red or vim.NIL,
    deciding = deciding or vim.NIL,
    nvim = tostring(vim.version()),
    pipeline_sha = vim.fn.sha256(require("lib.nvim.json.canonical").encode(pipeline.digest_input)),
    time = os.date("!%Y-%m-%dT%H:%M:%SZ", started),
    steps = steps_doc,
    -- the steps that were derived from the repository (no `ci` profiles of its own) and why
    derived = pipeline.derived or vim.NIL,
    -- where it ran: nil on the host, the target of `testing ci --on` in its container
    target = target or vim.NIL,
  }

  -- the reports: a report that could not be written is exit 3 (as for a run), and the document says so
  local notes = {}
  if args.junit then
    local ok_w, werr = require("lib.nvim.fs.write.atomic")(
      vim.fn.fnamemodify(args.junit, ":p"),
      report.junit(doc),
      { mkdirp = true }
    )
    if not ok_w then
      notes[#notes + 1] = ("cannot write %s: %s"):format(args.junit, tostring(werr))
    end
  end
  -- the log of what ran when (`testing history`): a note when it fails, never the verdict
  do
    local lok, lres, lwhy = pcall(function()
      local ms = 0
      for _, step in ipairs(steps_doc) do
        ms = ms + (type(step.ms) == "number" and step.ms or 0)
      end
      return require("testing.runlog").append(root, {
        ts = os.time(),
        run = "ci-" .. doc.time,
        kind = "ci",
        scope = (partial or head_moved or tree_changed) and "partial" or "full",
        verdict = doc.verdict,
        ms = ms,
        sha = type(doc.commit) == "string" and doc.commit or nil,
        dirty = type(doc.dirty) == "boolean" and doc.dirty or nil,
        profile = type(profile) == "string" and profile or nil,
        red = {},
      }, { state_dir = state_dir })
    end)
    if not lok or not lres then
      notes[#notes + 1] = "run log not updated: " .. tostring(lok and lwhy or lres)
    end
  end
  vim.list_extend(notes, write_doc(doc, root, args.json, state_dir, facts.legacy_ignored))
  if #notes > 0 then
    doc.exit, doc.verdict, doc.write_errors = M.EXIT_INFRA, "infra", notes
    exit = M.EXIT_INFRA
    for _, note in ipairs(notes) do
      err("testing ci: " .. note)
    end
    -- best effort: the document on disk must not keep the green it had before the failure
    write_doc(doc, root, nil, state_dir, false)
  end

  events.emit("run_done", {
    verdict = doc.verdict,
    exit = exit,
    partial_why = doc.partial_why,
    deciding = doc.deciding,
    first_red = doc.first_red,
  })
  events.close()
  for _, line in ipairs(agent and report.agent(doc) or report.term(doc, M.SENTINEL)) do
    out(line)
  end
  queue.release(queued)
  -- one line of `testing stats` (only when the entry armed the metrics)
  local step_seconds = {}
  for _, s in ipairs(steps_doc) do
    step_seconds[s.name] = type(s.ms) == "number" and math.floor(s.ms / 100 + 0.5) / 10 or nil
  end
  require("testing.metrics").record((sv --[[@as table]]).metrics, {
    kind = "ci",
    repo = require("testing.metrics").repo_name(root),
    sha = type(facts.commit) == "string" and facts.commit or nil,
    duration_s = os.time() - started,
    wait_s = queued and queued.waited_s or nil,
    verdict = doc.verdict,
    profile = profile,
    steps = step_seconds,
    files = require("testing.metrics").files_of(steps_doc),
  })
  return exit
end

return M
