-- scripts/testing.lua -- command-line entry of testing.nvim.
--
--   nvim -n -i NONE --headless -u NONE -l scripts/testing.lua [run|init|list|doctor] <root> [options]
--
-- Run `... -l scripts/testing.lua --help` for the options. Exit codes: 0 green, 1 failures,
-- 2 usage/config error, 3 infrastructure error.
--
-- A thin entry: puts this checkout on the runtimepath, resolves the hard dependency lib.nvim by
-- `testing.deps` (NEW-40: $LIB_NVIM_DIR, <repo>/.deps/lib.nvim, <repo>/../lib.nvim,
-- stdpath('data')/lazy/lib.nvim) and hands over to `testing.cli`. Without lib.nvim nothing can
-- run: the message names all four places and the exit code is 3.

-- The working directory can be a repository nobody trusts, so no module comes from there: the relative entries leave
-- the search paths before the first `require` (testing.module_path; the same lines in every script).
local search = { path = package.path, cpath = package.cpath }
do
  local windows = package.config:sub(1, 1) == "\\"
  local function absolute(entry)
    if windows then
      return entry:find("^%a:[/\\]") ~= nil or entry:find("^[/\\][/\\][^/\\]") ~= nil
    end
    return entry:sub(1, 1) == "/"
  end
  local function filter(text, separator)
    local kept, all = {}, true
    for entry in text:gmatch("[^" .. separator .. "]+") do
      if absolute(entry) then
        kept[#kept + 1] = entry
      else
        all = false
      end
    end
    return table.concat(kept, separator), all
  end
  package.path, package.cpath = filter(search.path, ";"), filter(search.cpath, ";")
  for _, option in ipairs({ "runtimepath", "packpath" }) do
    -- a comma in a directory name is written `\,`
    local text, all = filter(vim.o[option]:gsub("\\,", "\1"), ",")
    if not all then
      vim.o[option] = text:gsub("\1", "\\,")
    end
  end
end

local this = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(this, { expand_env = false })))

---@param msg string
local function die(msg)
  io.stderr:write(msg, "\n")
  os.exit(3)
end

-- `$NAME` in a directory name: behind a backslash `runtimepath` takes it as written (as `testing.paths.rtp`)
vim.opt.rtp:prepend(package.config:sub(1, 1) == "\\" and repo or (repo:gsub("%$", "\\$")))

local ok_deps, deps = pcall(require, "testing.deps")
if not ok_deps then
  die("testing: cannot load testing.deps from " .. repo .. ": " .. tostring(deps))
end

local lib, why = deps.resolve("lib.nvim", repo)
if not lib then
  die(why or "testing: lib.nvim was not found")
  return -- not reached (`die` exits); tells the type checker that `lib` is set below
end
local too_old = deps.lib_problem(lib)
if too_old then
  die(too_old)
end
vim.opt.rtp:append(require("testing.paths").rtp(lib.dir))

local ok_cli, cli = pcall(require, "testing.cli")
if not ok_cli then
  die("testing: cannot load testing.cli: " .. tostring(cli))
end

-- `cli.main` never raises; the pcall is the belt to its braces: an internal failure is exit 3, never a
-- raw Lua error with whatever exit code the editor picks.
-- The environment that chooses the reporter (`TESTING_REPORTER`, `TESTING_AGENT`, an agent harness) is read HERE
-- and handed down: the library itself never looks at it, so a spec that calls `cli.main` is not switched by the
-- environment it runs in (testing.report.agent.choose).
local env = {}
for _, name in ipairs({
  "TESTING_REPORTER",
  "TESTING_AGENT",
  "AI_AGENT",
  "CLAUDECODE",
  "TESTING_CACHE_HOME",
  -- the repositories root of `testing call` without one (a hub names it for its child: testing.export.call)
  "TESTING_REPOS_ROOT",
  -- a run in GitHub Actions warns about its n/a cases even without --github (run.project reporter_plan)
  "GITHUB_ACTIONS",
}) do
  env[name] = os.getenv(name)
end
-- Workspace trust (docs/CONFIG.md, "Workspace trust"): this entry arms the gate, with the environment that decides
-- it read here as well. `CI` set trusts every root (the fleet's workflows run unchanged); `TESTING_TRUST=1` does the
-- same for a launcher that is the project's own code; `TESTING_TRUST_ROOTS` lists the user's own directories.
local trust_env = {}
for _, name in ipairs({ "CI", "TESTING_TRUST", "TESTING_TRUST_ROOTS" }) do
  trust_env[name] = os.getenv(name)
end
-- the store is pinned here: `testing ci` runs its suite step in a throwaway XDG_STATE_HOME, where
-- `stdpath("state")` would name an empty store and refuse a root the user trusted. A launcher that itself runs in a
-- throwaway state (`scripts/test.sh`) names the real one with `--state-dir`; that decides the store.
local trust_mod = require("testing.trust")
local trust_store = trust_mod.store_from_args(arg or {}) or trust_mod.path()
-- one heavy run at a time on this machine (testing.queue): armed here only, never for a library call of `cli.main`
local queue = require("testing.queue").from_env(os.getenv)
-- one line per heavy run (testing.metrics, `testing stats`): armed here only, like the queue
local metrics = require("testing.metrics").from_env(os.getenv)
if metrics then
  metrics.say = function(s)
    io.stderr:write(s, "\n")
  end
end
-- a heavy run starts with a low CPU priority, so the self-hosted runners on this machine get the CPU first; its
-- children inherit it (testing.priority: never under CI, off with TESTING_PRIORITY=normal); armed here only
pcall(function()
  require("testing.priority").apply(arg or {}, os.getenv)
end)
-- `gh` answers in seconds on a full Windows machine, not in half a minute (testing.go_start); armed here only
pcall(function()
  require("testing.go_start").apply(arg or {}, os.getenv)
end)
-- the export folder the hubs read, after `ci commit` (no --quick) and `ci land` (testing.export.auto: only with
-- TESTING_EXPORT_DIR, never under CI); armed here only
local export_after = require("testing.export.auto").from_env(os.getenv)
-- the vault an export asks which tasks name its findings (testing.export.findings); armed here only, like the export
local export_vault = require("testing.export.findings").vault_from_env(os.getenv)
local ok_run, code = pcall(cli.main, arg or {}, {
  env = env,
  script = this,
  trust = {
    env = trust_env,
    store = trust_store,
    released = require("testing.module_path").releaser(search),
  },
  queue = queue,
  metrics = metrics,
  export_after = export_after,
  export_vault = export_vault,
  -- one line when a dependency checkout is old (testing.behind): armed here only, it starts git, which a library call
  -- of `cli.main` in a spec must not do (the process guard)
  behind = true,
})
if not ok_run then
  die("testing: internal error: " .. tostring(code))
end
os.exit(code)
