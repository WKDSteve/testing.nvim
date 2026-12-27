---@module 'testing.health'
---@brief `:checkhealth testing` diagnostics.
---@description
--- Read-only and fast: reports the Neovim version, the lib.nvim modules the plugin calls (and two
--- behaviors it relies on, probed without writing anything), the kernel, the dialect and reporter
--- registries, the dependency resolution of the command-line runner and the project's
--- `.testing.lua`. Nothing is created or changed, no lazy-loaded plugin is loaded to probe it, and
--- no subprocess is started.
---
--- `.testing.lua` is a Lua file and loading it executes it. A health check must not execute the
--- file of whatever directory the editor happens to be in, so it is evaluated here in an EMPTY
--- environment with an instruction budget (no `vim`, no `io`, no `os`, no `require`): a file that
--- is a plain table passes through the real validator; a file that needs more than that is reported
--- as "not checked here" (info, never a false green), and `testing doctor` evaluates it for real.
---
--- A level never contradicts its text: `error` only for something that is broken, `warn` for what
--- will fail later in another entry (the command-line runner), `info` for what is merely not
--- checked or not applicable.

local testing_paths = require("testing.paths")
local M = {}

---Modules of lib.nvim the plugin calls, with the reason (shown on a failure).
---@type { [1]: string, [2]: string }[]
local REQUIRED_LIB = {
  { "lib.nvim.notify", "messages" },
  { "lib.nvim.output", "report output" },
  { "lib.nvim.async", "the parallel children and the watch loop" },
  { "lib.nvim.ui.list", "lists of the :Testing viewers" },
  { "lib.nvim.bindings.usercmd", "registering :Testing" },
  { "lib.nvim.bindings.usercmd.composer", "the :Testing command" },
  { "lib.nvim.bindings.usercmd.composer.parse", "the :Testing arguments" },
  { "lib.nvim.bindings.usercmd.composer.argtypes", "completion of the :Testing arguments" },
  { "lib.nvim.bindings.keymap", "named keymap actions" },
  { "lib.nvim.bindings.autocmd", "named autocommand groups" },
  { "lib.nvim.json", "deterministic JSON for the Result-IR" },
  { "lib.lua.error", "safe_call around spec bodies" },
  { "lib.lua.diff", "line diff of the terminal reporter" },
  { "lib.lua.strings.width", "display width of the terminal reporter" },
  { "lib.nvim.fs.read", "reading specs and the config" },
  { "lib.nvim.fs.relpath", "project-relative spec paths" },
  { "lib.nvim.fs.is_subpath", "containment check of the config file" },
  { "lib.nvim.fs.same_path", "whether --config names the own .testing.lua (watch)" },
  { "lib.nvim.fs.collect_recursive", "spec discovery" },
  { "lib.nvim.fs.find_upward_dir", "finding the project root" },
  { "lib.nvim.fs.mkdirp", "creating the state directories" },
  { "lib.nvim.fs.create_exclusive", "the lock of the queue of heavy runs" },
  { "lib.nvim.fs.with_lock", "taking turns on the kept results of the sheets" },
  { "lib.nvim.fs.normkey", "comparing paths" },
  { "lib.nvim.fs.watch", "the watch loop" },
  { "lib.nvim.fs.fast", "the watch loop on Linux through the file helper" },
  { "lib.nvim.fs.helper", "whether the file helper is there for the watch" },
  { "lib.nvim.fs.project_key", "stable project key of a run" },
  { "lib.nvim.fs.write.atomic", "atomic write of the JSON IR and the reports" },
  { "lib.nvim.fs.write.append", "appending to the history files" },
  { "lib.nvim.cross.shell_quote.single", "quoting a word of the generated scaffold script" },
  { "lib.nvim.system.job", "process execution (runner)" },
  { "lib.lua.config", "the setup() configuration" },
  {
    "lib.nvim.cross.executable",
    "finding the tools of a testing ci step, never starting a program of the current folder",
  },
  { "lib.nvim.json.canonical", "canonical JSON of the testing ci events and digests" },
  { "lib.nvim.progress", "the progress of :Testing ci" },
  { "lib.nvim.ui.kit", "the matrix view of :Testing surface --matrix" },
  { "lib.nvim.window.make_scratch", "the hover float" },
  { "lib.nvim.fs.read_bounded", "reading the ETag cache of testing ci remote" },
  { "lib.nvim.net.github", "GitHub requests and the token of testing ci remote" },
  { "lib.nvim.net.curl", "asking for the log of a refused run (testing ci remote)" },
  { "lib.nvim.git", "the head of a repository in testing call fleet|repo" },
  { "lib.nvim.contract.doc", "head, digest and size limit of the testing-export/1 documents" },
  { "lib.nvim.debounce", "the lint check after a save" },
  { "lib.lua.time.presets", "the --since day of testing stats" },
  { "lib.nvim.mcp.server", "the read-only MCP server (scripts/mcp.lua; lib.nvim >= 867ed6a)" },
}

---Kernel modules the CLI and the in-process driver need; a failure here is a defect of the plugin
---itself, not of the environment.
---@type string[]
local KERNEL = {
  "testing.core.result",
  "testing.core.assert",
  "testing.deps",
  "testing.args",
  "testing.config.project",
  "testing.discover",
  "testing.dialect",
  "testing.report",
  "testing.run.inproc",
  "testing.cli",
}

---Directory whose `.testing.lua` is checked: the working directory of the editor. A function so that
---specs can point it at a fixture without changing the real working directory.
---@return string
function M.project_dir()
  return (vim.uv or vim.loop).cwd() or "."
end

---Instruction budget of the sandboxed `.testing.lua` evaluation.
local EVAL_BUDGET = 200000

local LIB_HINT = "testing.nvim needs lib.nvim >= 6304829 (fs.write.atomic) and >= 89cb912 (safe_call keeps non-string errors)"
  .. " and >= ccd30b5 (net.github, for testing ci remote) and >= 55b96be (time.presets.since_utc, for testing stats)"

---The surface of `vim.health` the checks report through: `error` and `warn` take an advice list, `ok` and `info` do
---not (LLS-29), so a hint passed to them is never shown.
---@class Testing.Health.Reporter
---@field start fun(name: string)
---@field ok fun(msg: string)
---@field info fun(msg: string)
---@field warn fun(msg: string, advice?: string|string[])
---@field error fun(msg: string, advice?: string|string[])

---@param health Testing.Health.Reporter `vim.health`
---@return boolean lib_ok Every required module loaded.
local function check_lib(health)
  health.start("testing.nvim: lib.nvim")
  local all_ok = true
  for _, req in ipairs(REQUIRED_LIB) do
    if pcall(require, req[1]) then
      health.ok(("%s -- %s"):format(req[1], req[2]))
    else
      all_ok = false
      health.error(("%s missing -- %s"):format(req[1], req[2]), {
        'Install or update "WKDSteve/lib.nvim" and list it as a dependency',
        LIB_HINT,
      })
    end
  end
  if not all_ok then
    return false
  end

  -- Behavior the runner relies on, probed without side effects.
  local err_mod = require("lib.lua.error")
  local ran, caught = err_mod.safe_call(function()
    error({ code = 7 })
  end)
  if
    ran == false
    and type(caught) == "table"
    and type(caught.data) == "table"
    and caught.data.code == 7
  then
    health.ok("lib.lua.error.safe_call keeps non-string errors (commit 89cb912 or newer)")
  else
    health.error("lib.lua.error.safe_call loses non-string errors", {
      "A spec that raises a table would be reported without its payload, or crash the run",
      LIB_HINT,
    })
  end

  local atomic = require("lib.nvim.fs.write.atomic")
  if type(atomic) ~= "function" then
    health.error("lib.nvim.fs.write.atomic is not a function (" .. type(atomic) .. ")", {
      LIB_HINT,
    })
  else
    -- An invalid call must refuse without touching the disk; a writer that accepts it is not the
    -- one this plugin was written against.
    local wrote = atomic("", "x")
    if wrote == false then
      health.ok("lib.nvim.fs.write.atomic refuses an invalid call (commit 6304829 or newer)")
    else
      health.error("lib.nvim.fs.write.atomic accepted an empty path", { LIB_HINT })
    end
  end
  return true
end

---@param health Testing.Health.Reporter
local function check_kernel(health)
  health.start("testing.nvim: kernel")
  for _, name in ipairs(KERNEL) do
    local ok, err = pcall(require, name)
    if ok then
      health.ok(name)
    else
      health.error(("%s failed to load: %s"):format(name, tostring(err)), {
        "This is a defect of testing.nvim; report it with this message",
      })
    end
  end
  local ir_ok, result = pcall(require, "testing.core.result")
  if ir_ok and type(result.SCHEMA_VERSION) == "number" then
    health.info(("Result-IR schema_version %d"):format(result.SCHEMA_VERSION))
  end
  -- The CLI entry is a file on the runtimepath, not a module: probe it without loading anything.
  if #vim.api.nvim_get_runtime_file("scripts/testing.lua", false) > 0 then
    health.ok("scripts/testing.lua (command-line entry) is on the runtimepath")
  else
    health.info("scripts/testing.lua is not on the runtimepath; run it by path instead")
  end
end

---@param health Testing.Health.Reporter
local function check_registries(health)
  health.start("testing.nvim: dialects and reporters")
  local dok, dialect = pcall(require, "testing.dialect")
  if dok then
    local loaded, broken = {}, {}
    for _, name in ipairs(dialect.NAMES) do
      local ok, run = pcall(dialect.get, name)
      if ok and type(run) == "function" then
        loaded[#loaded + 1] = name
      else
        broken[#broken + 1] = ("%s (%s)"):format(name, tostring(run))
      end
    end
    if #loaded > 0 then
      health.ok("dialects: " .. table.concat(loaded, ", "))
    end
    for _, b in ipairs(broken) do
      health.error("dialect does not load: " .. b, { "This is a defect of testing.nvim" })
    end
  end
  local rok, report = pcall(require, "testing.report")
  if rok then
    local loaded = {}
    for _, name in ipairs(report.names()) do
      local mod, err = report.resolve(name)
      if mod and type(mod.render) == "function" then
        loaded[#loaded + 1] = name
      else
        health.error(
          ("reporter '%s' does not load: %s"):format(name, tostring(err or "no render function")),
          { "This is a defect of testing.nvim" }
        )
      end
    end
    if #loaded > 0 then
      health.ok("reporters: " .. table.concat(loaded, ", "))
    end
  end
end

---Evaluate `.testing.lua` in an empty environment under an instruction budget.
---@param path string
---@return boolean evaluated The file ran to a table in the sandbox.
---@return any result_or_reason The returned table, or the reason it could not be evaluated.
---@return boolean? syntax The text does not compile (the third value only comes with that reason).
local function sandbox_eval(path)
  local project = require("testing.config.project")
  local stat = (vim.uv or vim.loop).fs_stat(path)
  if not stat or stat.type ~= "file" then
    return false, "not a regular file"
  end
  if stat.size > project.MAX_BYTES then
    return false, ("larger than %d bytes"):format(project.MAX_BYTES)
  end
  local text = require("lib.nvim.fs.read")(path)
  if not text then
    return false, "cannot be read"
  end
  -- Bytecode is never accepted (`loadstring` would load it).
  if text:byte(1) == 27 then
    return false, "precompiled chunk refused"
  end
  local loader = loadstring or load
  local chunk, lerr = loader(text, "@" .. path)
  if not chunk then
    return false, "syntax error: " .. tostring(lerr), true
  end
  if setfenv then
    setfenv(chunk, {})
  end
  -- LuaJIT only honors a count of 1 reliably (larger counts never fire inside a tight loop), so
  -- the hook runs per instruction and counts for itself; it is global and is switched off again.
  local steps, active = 0, true
  local co = coroutine.create(chunk)
  debug.sethook(co, function()
    steps = steps + 1
    if active and steps > EVAL_BUDGET then
      -- Once only: the hook also fires in the calling thread when `resume` returns.
      active = false
      error("instruction budget exceeded", 0)
    end
  end, "", 1)
  local ok, res = coroutine.resume(co)
  active = false
  debug.sethook(co)
  debug.sethook()
  if not ok then
    return false, tostring(res)
  end
  if type(res) ~= "table" then
    return false, "does not return a table"
  end
  return true, res
end

---@param health Testing.Health.Reporter
---@return table|nil project The project's configuration when `.testing.lua` evaluated to a table here.
local function check_project(health)
  health.start("testing.nvim: project (.testing.lua)")
  local cwd = testing_paths.norm(M.project_dir())
  local path = cwd .. "/.testing.lua"
  if not (vim.uv or vim.loop).fs_stat(path) then
    health.info(
      ("no .testing.lua in %s: the defaults apply (that is fine; `testing doctor` prints them)"):format(
        cwd
      )
    )
    return nil
  end
  local ok, res, syntax = sandbox_eval(path)
  if ok then
    local _, problems = require("testing.config.project").validate(res)
    if #problems == 0 then
      health.ok(".testing.lua is valid: " .. path)
    else
      health.warn(
        (".testing.lua has %d problem(s); the defaults stay in place for them"):format(#problems),
        problems
      )
    end
    return res
  elseif syntax then
    health.error(".testing.lua cannot be loaded: " .. tostring(res), {
      "The runner refuses a project whose .testing.lua does not load (exit code 2)",
    })
  else
    health.info(
      (".testing.lua is present but was not evaluated here (%s); run `testing doctor` in %s to check it"):format(
        tostring(res),
        cwd
      )
    )
  end
  return nil
end

---Modules of the guard layer and of the isolation machinery (kernel of M2).
---@type string[]
local ISOLATION_MODULES = {
  "testing.guard",
  "testing.guard.config",
  "testing.run.guards",
  "testing.run.options",
  "testing.run.isolated",
  "testing.isolation",
  "testing.child",
  "testing.child.runner",
  "testing.child.pool_boot",
  "testing.rpc",
  "testing.run.pool",
}

---Guards and the warm pool as the project configures them (read-only: nothing is started).
---@param health Testing.Health.Reporter
---@param project table|nil The project's `.testing.lua` table when it could be evaluated here.
local function check_isolation(health, project)
  health.start("testing.nvim: guards and warm pool")
  local loaded = true
  for _, name in ipairs(ISOLATION_MODULES) do
    local ok, err = pcall(require, name)
    if not ok then
      loaded = false
      health.error(("%s failed to load: %s"):format(name, tostring(err)), {
        "This is a defect of testing.nvim; report it with this message",
      })
    end
  end
  if not loaded then
    return
  end
  health.ok("the guard layer, the child drivers and the pool load")

  local o = require("testing.run.options").of({ project = project or {}, args = {} })
  local order =
    { "fs", "state", "scheduled_error", "prompt", "deprecation", "process_net", "clock" }
  local parts, on = {}, 0
  for _, name in ipairs(order) do
    local mode = o.guards[name]
    if name == "clock" then
      mode = mode and "on" or "off"
    end
    parts[#parts + 1] = ("%s=%s"):format(name, tostring(mode))
    if mode ~= "off" then
      on = on + 1
    end
  end
  if on == 0 then
    health.warn("every guard is off: a spec that leaks state or spawns a process is not noticed", {
      "Guards are safety nets for accidents (not a sandbox); see docs/GUARDS.md",
      "Turn them on with `guards = { state = 'warn', ... }` in .testing.lua or `--guard name=mode`",
    })
  else
    health.ok(("guards: %s"):format(table.concat(parts, " ")))
  end
  local allowed = #o.guard_allow.fs + #o.guard_allow.spawn + #o.guard_allow.network
  if allowed > 0 then
    health.info(
      ("allowed on purpose: %d path(s) for writes, %d executable(s), %d host(s)"):format(
        #o.guard_allow.fs,
        #o.guard_allow.spawn,
        #o.guard_allow.network
      )
    )
  end
  health.info(
    ("isolation: %s; child environment: %s, %s, trace artifact on a dead child: %s"):format(
      o.isolated,
      o.determinism and "LANG/TZ fixed" or "LANG/TZ of the parent",
      o.isolate_home and "home in the sandbox" or "the user's HOME",
      o.trace and "on" or "off"
    )
  )
  if o.pool.reuse then
    local size = o.pool.size > 0 and o.pool.size or math.min(o.jobs, 4)
    health.ok(
      ("warm pool: on (up to %d editor(s) at a time, each reset and verified clean between files)"):format(
        math.max(1, math.min(size, o.jobs))
      )
    )
    if o.jobs == 1 then
      health.info(
        "jobs = 1: the pool keeps ONE editor for all files; raise `jobs` to run files in parallel"
      )
    end
  else
    health.info(
      "warm pool: off (`pool = { reuse = true }` or --pool-reuse): a child editor per file"
    )
  end
end

---Can `dir` be created and written? Looks at the nearest ancestor that exists (nothing is written).
---@param dir string
---@return boolean writable
---@return string checked The directory that was tested.
local function writable_dir(dir)
  local uv = vim.uv or vim.loop
  local probe = dir
  while probe ~= "" and not uv.fs_stat(probe) do
    local parent = vim.fs.dirname(probe)
    if parent == probe then
      break
    end
    probe = parent
  end
  return uv.fs_access(probe, "W") == true, probe
end

---The result cache, the affected selection, the conformance suite and the surface report: are they
---available, and is what they read and write in order?
---@param health Testing.Health.Reporter
local function check_extensions(health)
  health.start("testing.nvim: cache, affected selection, conformance, surface")
  local root = testing_paths.norm(M.project_dir())

  local okc, cache = pcall(require, "testing.cache")
  if not okc then
    health.error("testing.cache does not load: " .. tostring(cache), {
      "This is a defect of testing.nvim",
    })
  else
    local ok_stats, stats, note = pcall(cache.editor_stats, root)
    if ok_stats then
      local writable, checked = writable_dir(stats.dir)
      if writable then
        health.ok(
          ("result cache: %s is writable (%d entr%s, %.1f KB); `--cached` uses it, `--cache-clear` empties it"):format(
            stats.dir,
            stats.entries,
            stats.entries == 1 and "y" or "ies",
            stats.bytes / 1024
          )
        )
        if note then
          health.info("result cache: " .. note)
        end
      else
        health.warn(
          ("result cache: %s cannot be written (%s is not writable); `--cached` runs everything and stores nothing"):format(
            stats.dir,
            checked
          ),
          { "Fix the permissions of stdpath('cache'), or do not use --cached" }
        )
      end
    else
      health.warn("result cache: cannot read its state: " .. tostring(stats))
    end
  end

  local oka, affected = pcall(require, "testing.affected")
  if not oka then
    health.error("testing.affected does not load: " .. tostring(affected), {
      "This is a defect of testing.nvim",
    })
  else
    local okd, doc = pcall(require, "docmap.testing")
    if okd and type(doc) == "table" and type(doc.affected_specs) == "function" then
      health.ok(
        ("docmap.nvim contract is available (version %s): --changed / --since / --affected use its module graph"):format(
          tostring(doc.CONTRACT_VERSION)
        )
      )
      local fresh = affected.graph_freshness(root)
      if fresh.status == "ok" then
        health.ok("module graph (docs/map/module_map.json) is current")
      elseif fresh.status == "stale" then
        health.warn(
          "module graph is stale: " .. fresh.message .. " (the selection runs every spec)",
          { "Regenerate it with docmap.nvim's map generator" }
        )
      elseif fresh.status == "missing" then
        health.info("module graph: " .. fresh.message .. " (the built-in heuristic is used)")
      else
        health.info("module graph: " .. tostring(fresh.message))
      end
    else
      health.info(
        "docmap.nvim contract is not on the runtimepath: --changed / --since / --affected use the built-in heuristic (conservative, project-local)"
      )
    end
  end

  local okf, conformance = pcall(require, "testing.conformance")
  if okf then
    health.ok(
      ("`testing conformance` is available (%d checks; report only unless --gate)"):format(
        #conformance.checks()
      )
    )
  else
    health.error("testing.conformance does not load: " .. tostring(conformance), {
      "This is a defect of testing.nvim",
    })
  end
  local oks, surface = pcall(require, "testing.surface")
  local okt = oks and pcall(require, "testing.surface.track")
  if oks and okt then
    health.ok("`testing surface` and the tracking layer (`surface.track = true`) are available")
  else
    health.error("testing.surface does not load: " .. tostring(surface), {
      "This is a defect of testing.nvim",
    })
  end
end

---@param health Testing.Health.Reporter
local function check_deps(health)
  health.start("testing.nvim: dependency resolution (command line)")
  local deps = require("testing.deps")
  local rows = deps.report({ "lib.nvim" }, deps.self_dir())
  for _, row in ipairs(rows) do
    if row.ok then
      health.ok(("%s -> %s (%s)"):format(row.name, row.dir, row.source))
    else
      -- The plugin works in the editor (the modules loaded above), but the runner looks in four
      -- fixed places and none holds lib.nvim: say exactly that, it is not an editor defect.
      local where = vim.api.nvim_get_runtime_file("lua/lib/nvim", false)[1]
      health.warn(
        ("%s is not in any of the places the command-line runner searches%s"):format(
          row.name,
          where and (" (it is on the runtimepath at " .. where .. ")") or ""
        ),
        vim.split(row.message, "\n", { plain = true })
      )
    end
  end
end

---The tools the lint steps of the current project's pipeline need (`tool = step`), from the `.testing.lua` table this
---report evaluated in its sandbox (never by executing the file) or, without a `ci` section with profiles, from what
---a pipeline would be derived of (file system only). Empty when that is not known (no project, a file that was not
---evaluated here, a section that does not resolve): health never fails on that.
---@param project table|nil The project's `.testing.lua` table when it could be evaluated here.
---@return table<string, string>
local function lint_needs(project)
  local root = testing_paths.norm(M.project_dir())
  local needed = {}
  if project == nil and vim.uv.fs_stat(root .. "/.testing.lua") then
    return needed
  end
  local ok, pipeline = pcall(function()
    local schema = require("testing.ci.schema")
    local ci = type(project) == "table" and project.ci or nil
    if type(ci) == "table" and ci.profiles ~= nil then
      return (schema.resolve(ci))
    end
    local section = require("testing.ci.derive").section(root, project or {})
    if not section then
      return nil
    end
    local skip = {}
    for _, name in ipairs(type(ci) == "table" and type(ci.skip) == "table" and ci.skip or {}) do
      skip[name] = true
    end
    for name, list in pairs(section.profiles) do
      section.profiles[name] = vim.tbl_filter(function(n)
        return not skip[n]
      end, list)
    end
    section.steps = type(ci) == "table" and type(ci.steps) == "table" and ci.steps or {}
    return (schema.resolve(section))
  end)
  if not ok or type(pipeline) ~= "table" then
    return needed
  end
  local presets = require("testing.ci.presets")
  for name, step in pairs(pipeline.steps) do
    local preset = step.preset and presets.get(step.preset)
    if preset and preset.lint then
      for _, tool in ipairs(step.needs or {}) do
        needed[tool] = needed[tool] or name
      end
    end
  end
  return needed
end

---The tools of the lint checks (`testing lint`, the lint presets of `testing ci`): found or not, with their version.
---A missing tool is a warning only when a lint step of the current project's pipeline needs it; otherwise the
---linter is optional and its absence is information. The version processes are started together and collected
---afterwards (as `testing ci` does).
---@param health Testing.Health.Reporter
---@param project table|nil The project's `.testing.lua` table when it could be evaluated here.
local function check_lint(health, project)
  health.start("testing.nvim: lint tools (testing lint, :Testing lint)")
  local presets = require("testing.ci.presets")
  local executable = require("lib.nvim.cross.executable")
  local rows = {}
  for _, name in ipairs(presets.lint_names()) do
    local preset = presets.get(name) --[[@as Testing.Ci.Preset]]
    local path = executable.path(preset.tool)
    local proc
    if path and preset.version_argv then
      local argv = vim.deepcopy(preset.version_argv)
      argv[1] = path
      local ok, obj = pcall(vim.system, argv, { text = true })
      proc = ok and obj or nil
    end
    rows[#rows + 1] = { name = name, tool = preset.tool, path = path, proc = proc }
  end
  local needed = lint_needs(project)
  for _, row in ipairs(rows) do
    if row.path then
      local version
      if row.proc then
        local ok, res = pcall(row.proc.wait, row.proc, 10000)
        if ok and res and res.code == 0 then
          version = vim.trim((res.stdout or ""):match("[^\r\n]*") or "")
        end
      end
      health.ok(
        ("%s: %s (%s)%s"):format(
          row.name,
          row.tool,
          row.path,
          version and version ~= "" and (", " .. version) or ""
        )
      )
    elseif needed[row.tool] then
      health.warn(
        ("%s: %s was not found (searched: %s on PATH), and the step %s of this project's pipeline needs it: `testing lint` and `testing ci` skip it with exit 3"):format(
          row.name,
          row.tool,
          row.tool,
          needed[row.tool]
        ),
        { ("Install %s, or leave the step out of the ci section"):format(row.tool) }
      )
    else
      health.info(
        ("%s: %s not found (searched: %s on PATH): `testing lint %s` would skip it; no lint step of this project needs it"):format(
          row.name,
          row.tool,
          row.tool,
          row.name
        )
      )
    end
  end
  local on_save = require("testing.config").get().lint.on_save
  health.info(
    on_save and "lint on save is on (lint.on_save): the checks that may run on save, never luals"
      or "lint on save is off (setup({ lint = { on_save = true } }) turns it on)"
  )
end

---Tier 2.5 and 3 tools: found or deliberately missing. Nothing here is an error or a warning: one of N
---alternatives being absent only turns the cases that need it into reported skips.
---@param health Testing.Health.Reporter
local function check_tier3(health)
  health.start("testing.nvim: tier 2.5/3 tools")
  local tier3 = require("testing.tier3")
  for _, row in ipairs(tier3.tools()) do
    if row.path then
      health.ok(("%s (tier %s) found: %s via %s"):format(row.name, row.tier, row.path, row.via))
    else
      health.info(
        ("%s (tier %s) not found (PATH, $%s): %s; cases that need it are reported skips"):format(
          row.name,
          row.tier,
          row.env,
          row.purpose
        )
      )
    end
  end
  local browsers = tier3.browsers()
  local names = vim.tbl_keys(browsers)
  table.sort(names)
  if #names == 0 then
    health.info(
      ("no Playwright browser in %s; browser cases are reported skips"):format(
        tier3.browsers_dir() or "(unknown cache)"
      )
    )
  end
  for _, engine in ipairs(names) do
    health.ok(("Playwright %s revision %s"):format(engine, table.concat(browsers[engine], ", ")))
  end
  if browsers.chromium == nil and #names > 0 then
    health.info("Playwright chromium is not installed: the mdview specs need it")
  end
  local tmux, tmux_applies = tier3.tmux()
  if tmux_applies and tmux then
    health.ok("tmux (tier 2.5) found: " .. tmux)
  elseif tmux_applies then
    health.info("tmux (tier 2.5) not found (PATH): the PTY cases (testing.pty) are reported skips")
  end
  local container_ok, container_why = tier3.container_cached()
  if container_ok == nil then
    health.info("container cases (testing.container): " .. container_why)
  elseif container_ok then
    health.ok("container image built: " .. container_why .. " (testing.container)")
  else
    health.info(
      ("container cases (testing.container): %s; they are reported skips"):format(container_why)
    )
  end
end

---The project root of a plugin name: an existing directory as it is, else the runtimepath entry whose last
---part is the name, `<name>.nvim` or `nvim-<name>`. Nothing is loaded or required.
---@param plugin string
---@return string|nil root
function M.plugin_root(plugin)
  if vim.fn.isdirectory(plugin) == 1 then
    return (testing_paths.root(plugin):gsub("/+$", ""))
  end
  local wanted = { [plugin] = true, [plugin .. ".nvim"] = true, ["nvim-" .. plugin] = true }
  for _, dir in ipairs(vim.api.nvim_list_runtime_paths()) do
    local norm = (testing_paths.norm(dir):gsub("/+$", ""))
    if wanted[vim.fs.basename(norm)] then
      return norm
    end
  end
  return nil
end

---@class Testing.Health.LastRun
---@field root string
---@field run? string Id of the run; nil when none is recorded.
---@field ts? integer
---@field partial boolean
---@field cases integer
---@field failed integer
---@field stale integer Spec files changed since their result was recorded.
---@field summary table<string, integer>

---The last recorded test run of a plugin, reported into the `:checkhealth` section that is open, for a
---`health.lua` of any plugin (`require("testing.health").last_run("myplugin")`). Reads the stored result only
---(`testing.state`): no run, no subprocess, no plugin is loaded. A missing run is `info` (nothing is broken),
---red cases are `warn` with the command that runs them again, a stale result is `info`.
---@param plugin string A name on the runtimepath (`myplugin`, `myplugin.nvim`) or a project directory.
---@param opts? { state_dir?: string, health?: Testing.Health.Reporter, now?: integer }
---@return Testing.Health.LastRun|nil last
---@return string|nil err Why there is nothing (the plugin was not found).
function M.last_run(plugin, opts)
  opts = opts or {}
  local health = opts.health or vim.health --[[@as Testing.Health.Reporter]]
  local root = type(plugin) == "string" and plugin ~= "" and M.plugin_root(plugin) or nil
  if not root then
    local why = ("%s is neither a directory nor on the runtimepath"):format(vim.inspect(plugin))
    health.info("last test run: " .. why)
    return nil, why
  end
  local state = require("testing.state")
  local st = state.load(root, { state_dir = opts.state_dir })
  local snap = state.snapshot(st)
  ---@type Testing.Health.LastRun
  local last = {
    root = root,
    run = snap.run,
    ts = snap.ts,
    partial = snap.partial,
    cases = snap.cases,
    failed = snap.failed,
    stale = snap.stale,
    summary = snap.summary,
  }
  if not snap.run then
    health.info(
      ("last test run: none recorded for %s (`:Testing run` there records one)"):format(root)
    )
    return last
  end
  local ago = require("testing.hover.format").ago(snap.ts, opts.now or os.time())
  local scope = snap.partial and "partial run" or "run"
  -- one-sentence test (UI-57): red cases are something the user acts on (run them again, fix them)
  if snap.failed > 0 then
    health.warn(
      ("last test %s (%s): %d of %d cases failed"):format(scope, ago, snap.failed, snap.cases),
      { ("Run them again: :Testing failed %s"):format(root) }
    )
  else
    health.ok(("last test %s (%s): %d cases, none failed"):format(scope, ago, snap.cases))
  end
  if snap.stale > 0 then
    health.info(
      ("%d spec file(s) changed since their result was recorded: the result is older than the code"):format(
        snap.stale
      )
    )
  end
  return last
end

---@return nil
function M.check()
  ---@type Testing.Health.Reporter
  local health = vim.health

  health.start("testing.nvim")
  if vim.fn.has("nvim-0.11") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("testing.nvim needs Neovim 0.11+", { "Upgrade Neovim to 0.11 or newer" })
  end

  -- lib.nvim is a hard dependency: without it nothing below can be probed.
  if not check_lib(health) then
    return
  end

  check_kernel(health)
  check_registries(health)
  check_deps(health)
  local project = check_project(health)
  check_isolation(health, project)
  check_extensions(health)
  check_lint(health, project)
  check_tier3(health)

  health.start("testing.nvim: last run")
  local okr, rerr = pcall(M.last_run, M.project_dir(), { health = health })
  if not okr then
    health.error("the last result cannot be read: " .. tostring(rerr), {
      "This is a defect of testing.nvim",
    })
  end

  health.start("testing.nvim: hover")
  local okh, hover = pcall(require, "testing.hover")
  if not okh then
    health.error("testing.hover does not load: " .. tostring(hover), {
      "This is a defect of testing.nvim",
    })
  else
    local status = hover.status()
    if status.state == "registered" then
      health.ok(
        "hover.nvim shows the last result of a test (`:Hover show` over a test or a spec path)"
      )
    elseif status.state == "not registered" then
      health.info(
        "hover.nvim is installed but testing.nvim is not registered yet: it registers once hover.nvim is loaded "
          .. "(VimEnter, LazyLoad, VeryLazy or the first :Testing hover); require('testing').setup() must have run"
      )
    else
      health.info("hover.nvim is not installed; `:Testing hover` shows the same text in a float")
    end
    if status.keymap then
      health.info(("`:Testing hover` is also bound to %s"):format(status.keymap))
    end
  end

  health.start("testing.nvim: tree view")
  local okt, tree = pcall(require, "testing.integrations.tree")
  if not okt then
    health.error("testing.integrations.tree does not load: " .. tostring(tree), {
      "This is a defect of testing.nvim",
    })
  else
    local state = tree.status()
    if state == "registered" then
      health.ok(
        "tests source: registered (a tree that reads lib.nvim's registry shows the view `tests` and the badges)"
      )
    elseif state == "no tree registry" then
      health.info("tests source: no tree registry (lib.nvim has no `lib.nvim.tree.registry`)")
    else
      health.info(
        "tests source: not registered (`tree = false`, or require('testing').setup() has not run)"
      )
    end
  end

  health.start("testing.nvim: configuration")
  local config = require("testing.config")
  local cfg = config.get()
  health.ok(("notify prefix: %s"):format(cfg.notify_prefix))
  if cfg.keymaps == false or next(cfg.keymaps) == nil then
    health.info("no keymap is configured or bound by default")
  else
    health.info("keymap overrides are set, see docs/BINDINGS.md")
  end

  health.start("testing.nvim: bindings")
  if vim.fn.exists(":Testing") == 2 then
    health.ok(":Testing is registered")
  else
    -- The normal state before the plugin loaded (lazy `cmd =`), not a defect.
    health.info(":Testing is not registered yet; it is after the plugin loads or setup() runs")
  end
end

return M
