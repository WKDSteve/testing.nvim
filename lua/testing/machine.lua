---@module 'testing.machine'
-- @cache-env NVIM_MACHINE_ROLE TESTING_ALLOW_WORKSTATION TESTING_WORKSTATION_QUICK
---@brief The machine role (`NVIM_MACHINE_ROLE`) and what testing.nvim may do on it: one place for the question.
---@description
--- On the workstation (`NVIM_MACHINE_ROLE=workstation`, watched by an EDR) a run starts child editors and a pipeline
--- (`testing ci`) builds the repositories' own programs. Allowed there are the commands that read and two narrow runs:
--- chosen spec files (`--file`) and `ci commit <rev> --quick`, one at a time, on Windows, never in WSL2 (decided
--- 2026-12-23). Everything else is refused with exit code 2 and a message. A role that is neither `workstation`, `default` nor empty is a typo and is refused, as `testing sheets run`
--- refuses it. `TESTING_ALLOW_WORKSTATION=1` lifts the refusal where it is allowed on purpose (the same switch as
--- `testing sheets run`).
---
--- In a spec's child editor the role and that switch are not there under their own names; the child carries them as
--- `TESTING_OUTER_<NAME>` (`testing.child.env`). They are read there too, or the engines and sheets that stay away from
--- the workstation would start from a spec. The command line is judged by its own environment only (`M.refusal`): the
--- specs of the runner start it on small fixture projects.
---
--- The allowed commands (`docs/CLI.md`, section Workstation): `export`, `call`, `stats`, `callers`, `ci remote`, `ci overview`, `ci tag-check`,
--- `ci verify --json`, `lint` without `--fix`, and the help. `sheets run` and `sheets step` pass here and refuse
--- themselves unless every sheet of the run is a manual one (`testing.sheet.run.refused`).

local M = {}

---Environment variable that lifts the refusal.
M.ALLOW_ENV = "TESTING_ALLOW_WORKSTATION"

---Set by `ci commit --quick` for the `testing ci` it starts in the snapshot of the commit: that child passes the gate on
---the workstation, a `testing ci` typed by hand does not.
M.QUICK_ENV = "TESTING_WORKSTATION_QUICK"

---Read the environment through this (specs replace it).
---@type fun(name: string): string|nil
M.getenv = function(name)
  return vim.uv.os_getenv(name)
end

---A variable of this machine: its own value (an empty one counts, a spec sets it so), else what the child of a spec
---carries of the user's.
---@param name string
---@param getenv? fun(name: string): string|nil
---@return string|nil
local function outer(name, getenv)
  getenv = getenv or M.getenv
  return getenv(name) or getenv("TESTING_OUTER_" .. name)
end

---The role of this machine.
---@param getenv? fun(name: string): string|nil
---@return "workstation"|"default"|nil role nil: a value that is neither (a typo)
---@return string|nil problem
function M.role(getenv)
  -- trimmed: `set NVIM_MACHINE_ROLE=workstation ` in cmd keeps the blank (the nvim config's machine.lua trims too)
  local role = vim.trim(outer("NVIM_MACHINE_ROLE", getenv) or ""):lower()
  if role == "" or role == "default" then
    return "default"
  end
  if role == "workstation" then
    return "workstation"
  end
  return nil,
    ("NVIM_MACHINE_ROLE=%q is neither workstation nor default (a typo?): refused until it is set right"):format(
      role
    )
end

---Whether this machine is the workstation. A typo counts as not decided (nil) with its problem.
---@param getenv? fun(name: string): string|nil
---@return boolean|nil workstation
---@return string|nil problem
function M.is_workstation(getenv)
  local role, problem = M.role(getenv)
  if not role then
    return nil, problem
  end
  return role == "workstation"
end

---Whether only the narrow runs are allowed here: the workstation without `TESTING_ALLOW_WORKSTATION=1`.
---@param getenv? fun(name: string): string|nil
---@return boolean
function M.narrow(getenv)
  return M.is_workstation(getenv) == true and outer(M.ALLOW_ENV, getenv) ~= "1"
end

---Why a sheet on the user's config (`config = "user"`) does not start here, or nil. It loads every plugin of the
---config, and those start what they like: on the workstation it is a skip, also from a spec.
---@param getenv? fun(name: string): string|nil
---@return string|nil why
function M.user_config_refusal(getenv)
  local workstation, problem = M.is_workstation(getenv)
  if workstation == false or outer(M.ALLOW_ENV, getenv) == "1" then
    return nil
  end
  return problem
    or ("a sheet on the user's config does not run on the workstation (NVIM_MACHINE_ROLE=workstation; set %s=1 where it may)"):format(
      M.ALLOW_ENV
    )
end

---Up to this many spec files are a narrow run, whatever the size of the project.
M.NARROW_FILES = 10

---The refusal for a selection that is no longer narrow, or nil. The command line alone does not show it: a quick check
---selects every spec file when a helper or `.testing.lua` changed, and `--file=_spec` matches all of them.
---@param selected integer The spec files that would run.
---@param total integer The spec files of the project.
---@param getenv? fun(name: string): string|nil
---@return string|nil refusal
function M.wide_refusal(selected, total, getenv)
  if selected <= M.NARROW_FILES or selected * 2 <= total or not M.narrow(getenv) then
    return nil
  end
  return ("%d of %d spec files are selected: more than half of the suite is refused on the workstation "):format(
    selected,
    total
  ) .. "(NVIM_MACHINE_ROLE=workstation); name the files with --file, or check the commit on another machine"
end

---The subcommands of `ci` that only read.
local CI_READING = { remote = true, overview = true, ["tag-check"] = true }

---Whether the arguments of one command line are allowed on the workstation. The command is the first non-option
---argument; the help is allowed.
---@param argv string[]
---@param getenv? fun(name: string): string|nil
---@return boolean allowed
---@return string what What was asked for, for the message (`ci`, `run`, ...).
function M.allowed(argv, getenv)
  local first = argv[1]
  if first == nil or first == "--help" or first == "-h" or first == "help" then
    return true, "help"
  end
  local has = function(flag)
    for _, a in ipairs(argv) do
      if a == "--" then
        break
      end
      if a == flag or a:sub(1, #flag + 1) == flag .. "=" then
        return true
      end
    end
    return false
  end
  ---The value of an option, `--x=v` or `--x v`; nil without it, "" where the value is missing.
  local value_of = function(flag)
    for i, a in ipairs(argv) do
      if a == "--" then
        break
      end
      if a == flag then
        local v = argv[i + 1]
        return (v and v:sub(1, 1) ~= "-") and v or ""
      end
      if a:sub(1, #flag + 1) == flag .. "=" then
        return a:sub(#flag + 2)
      end
    end
  end
  if
    first == "export"
    or first == "call"
    or first == "stats"
    or first == "callers"
    or first == "inventory"
  then
    return true, first
  end
  -- chosen spec files: `run [<root>] --file=<text>`, also without the word `run` (`scripts/test.sh --file <text>`)
  local file = value_of("--file") or value_of("--only")
  if
    file
    and file ~= ""
    and (first == "run" or first == "." or first:sub(1, 1) == "-")
    and not (has("--watch") or has("--debug"))
  then
    return true, "run --file"
  end
  -- the steps of a quick check that run in its own process come through this gate too: the suite over what the diff
  -- reaches and the checks that read. `check-start` (starts apps) and `stamp` (a whole run) do not
  if (getenv or M.getenv)(M.QUICK_ENV) == "1" then
    if first == "run" and (value_of("--affected") or "") ~= "" then
      return true, "run --affected"
    end
    if first == "conformance" or first == "surface" or first == "budget" then
      return true, first
    end
    if first == "init" and has("--check") and not has("--write") and not has("--force") then
      return true, "init --check"
    end
  end
  if first == "lint" then
    return not has("--fix"), "lint --fix"
  end
  -- they decide themselves once the sheets are loaded as data: only manual sheets (questions, no process) run there
  -- (`testing.sheet.run.refused`)
  if first == "sheets" and (argv[2] == "run" or argv[2] == "step") then
    return true, "sheets " .. argv[2]
  end
  if first == "ci" then
    local sub = argv[2]
    if sub and CI_READING[sub] then
      return true, "ci " .. sub
    end
    if sub == "verify" then
      return has("--json"), "ci verify without --json"
    end
    -- the pre-push hook: install/remove/status write or read a file of the hooks folder, `guard` reads the workflow
    -- at the pushed commit through git; none starts a run. Without them a checkout there had no land guard at all
    -- (docmap.nvim on 2026-11-21: two commits pushed straight to main from there, main red)
    if sub == "hook" then
      return true, "ci hook"
    end
    if sub == "commit" then
      -- what the diff of named commits reaches, in the default profile: another profile may start a browser or the
      -- desktop, a range or several repositories are the long run this is not
      local narrow = has("--quick") or has("--recall")
      for _, flag in ipairs({ "--wsl", "--on", "--range", "--since", "--repos-root", "--profile" }) do
        narrow = narrow and not has(flag)
      end
      return narrow, "ci commit"
    end
    if sub == nil or sub:sub(1, 1) == "-" then
      return (getenv or M.getenv)(M.QUICK_ENV) == "1", "ci"
    end
    return false, "ci " .. sub
  end
  return false, tostring(first)
end

---The refusal for a command line on this machine, or nil when it may go on.
---@param argv string[] The arguments after `testing`.
---@param getenv? fun(name: string): string|nil
---@param carried? boolean Count the role a spec's child carries of the user's too (a run from the editor; not a command line).
---@return string|nil refusal
function M.refusal(argv, getenv, carried)
  getenv = getenv or M.getenv
  if not carried then
    local own = getenv
    getenv = function(name)
      return not vim.startswith(name, "TESTING_OUTER_") and own(name) or nil
    end
  end
  local workstation, problem = M.is_workstation(getenv)
  if workstation == nil then
    return "testing: " .. tostring(problem)
  end
  if not workstation or outer(M.ALLOW_ENV, getenv) == "1" then
    return nil
  end
  local allowed, what = M.allowed(argv, getenv)
  if allowed then
    return nil
  end
  return (
    "testing: `%s` is refused on the workstation (NVIM_MACHINE_ROLE=workstation): only narrow runs "
    .. "are allowed there: --file=<spec>, ci commit <rev> --quick (no --wsl, --range, --since, --profile); and what "
    .. "reads: export, call, stats, callers, ci remote, ci overview, ci verify --json, lint (set %s=1 where more is "
    .. "allowed)"
  ):format(what, M.ALLOW_ENV)
end

---The refusal for a run started from the editor (`:Testing ci`), or nil.
---@param what? string
---@param getenv? fun(name: string): string|nil
---@return string|nil refusal
function M.run_refusal(what, getenv)
  return M.refusal({ "ci", what or "run" }, getenv, true)
end

return M
