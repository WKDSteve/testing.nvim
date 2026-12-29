---@module 'testing.child.env'
---@brief The environment of a child editor: an ALLOWLIST, never a copy of the parent's environment.
---@description
--- A spec runs with whatever environment the process has. When the process is the user's editor or a
--- CI step, that environment carries secrets (`GITHUB_TOKEN`, `*_API_KEY`, cloud credentials) and
--- pointers to the parent editor (`$NVIM`, `$NVIM_LISTEN_ADDRESS`: a spec that calls `nvim --remote`
--- or `vim.fn.serverstart` would talk to the editor that runs the tests). A child therefore starts
--- from NOTHING and receives only:
---
---   * the names in `M.ALLOW` (system and locale basics: `PATH`, `HOME`/`USERPROFILE`, `SystemRoot`,
---     `LANG`, `TERM`, `CI`, ...) and every `LC_*`;
---   * the names the project asks for (`.testing.lua` key `env_allow`, `--env-allow NAME`); an entry
---     may end in `*` to name a prefix (`LUA_*`). A bare `*` and everything starting with `NVIM` are
---     refused: they are the leak this module exists to prevent;
---   * what the driver sets itself (`TESTING_CHILD_JOB`, the XDG directories and the temp
---     directories of the sandbox, and `TESTING_OUTER_*`: what those were outside, and what a user's config reads,
---     `M.CONFIG_VARS`).
---
--- Matching is case-insensitive (Windows treats `Path` and `PATH` as one variable).
---
--- Determinism: unless the caller opts out (`deterministic = false`) `LANG`/`LC_ALL=C.UTF-8` and
--- `TZ=UTC` are SET in the child (`apply_determinism`), whatever the parent has.
---
--- Residual write places, by design NOT redirected: `HOME`/`USERPROFILE`, `APPDATA`/`LOCALAPPDATA`.
--- Tools that a spec runs (git) need the user's identity; the places Neovim itself writes to
--- (`stdpath` data/state/cache/config/run) and the temp directories ARE redirected (`sandbox_env`).
--- `--isolate-home` (opt-in) redirects the home variables too (`M.HOME_VARS`).
---
--- Pure: takes the parent environment as a table, returns a new table; touches no editor state.

local M = {}

---Variables a child may inherit without being asked.
---@type string[]
M.ALLOW = {
  -- executables and shell
  "PATH",
  "PATHEXT",
  "SHELL",
  "COMSPEC",
  -- identity and home (git needs them; see the module header)
  "HOME",
  "USERPROFILE",
  "HOMEDRIVE",
  "HOMEPATH",
  "USER",
  "USERNAME",
  "LOGNAME",
  "USERDOMAIN",
  "COMPUTERNAME",
  "APPDATA",
  "LOCALAPPDATA",
  "ALLUSERSPROFILE",
  "PUBLIC",
  -- Windows system
  "SYSTEMROOT",
  "SYSTEMDRIVE",
  "WINDIR",
  "OS",
  "PROCESSOR_ARCHITECTURE",
  "PROCESSOR_ARCHITEW6432",
  "NUMBER_OF_PROCESSORS",
  "PROGRAMFILES",
  "PROGRAMFILES(X86)",
  "PROGRAMW6432",
  "PROGRAMDATA",
  "COMMONPROGRAMFILES",
  "COMMONPROGRAMFILES(X86)",
  "COMMONPROGRAMW6432",
  -- Windows PowerShell's module analysis cache. The GitHub windows images point it at a cache built
  -- into the image; without it every `powershell -Command <cmdlet>` re-analyses every module on
  -- PSModulePath (the image ships Az) and takes about 20 s instead of 0.3 s.
  "PSMODULEANALYSISCACHEPATH",
  -- locale, terminal, time
  "LANG",
  "LANGUAGE",
  "LC_ALL",
  "TZ",
  "TERM",
  "COLORTERM",
  "NO_COLOR",
  "FORCE_COLOR",
  "CLICOLOR_FORCE",
  -- the editor's own runtime (a non-standard install)
  "VIM",
  "VIMRUNTIME",
  -- specs that behave differently on CI read these; neither is a secret
  "CI",
  "GITHUB_ACTIONS",
  -- `--update-snapshots`: testing.screen in the child rewrites differing snapshots; not a secret
  "TESTING_UPDATE_SNAPSHOTS",
  -- `--profile-jit`: the case contexts in the child sample their cases with jit.profile; not a secret
  "TESTING_PROFILE_JIT",
  -- the project's `snapshots.dir`, the default folder of testing.screen in the child
  "TESTING_SNAPSHOTS_DIR",
  -- the base of the `ci commit`/`ci --snapshot` snapshots (testing.ci.snapshot): a spec that makes real snapshots in the
  -- child puts them where the machine wants them, not on the full disk the variable moves them away from; a path
  "TESTING_SNAPSHOT_DIR",
  -- where the live-check engines find their tools and images (tier 2.5/3: testing.tier3, testing.pty,
  -- testing.container, the browser and desktop sheets); they run in the spec's child editor, so an override that
  -- stopped at the parent would never apply. Paths and names, no secrets
  "TESTING_PLAYWRIGHT_DIR",
  "PLAYWRIGHT_BROWSERS_PATH",
  "TESTING_NODE",
  "TESTING_TAURI_DRIVER",
  "TESTING_MSEDGEDRIVER",
  "TESTING_DESKTOP_DRIVER",
  "TESTING_WSL",
  "TESTING_WSL_DISTRO",
  "TESTING_CONTAINER_ENGINE",
  "TESTING_CONTAINER_IMAGE",
  -- the opt-in of the sheets that touch the desktop (`testing.sheet.session.desktop_gate`): the sheets of a suite run
  -- in a spec's child editor, so the person's "yes" has to reach it
  "TESTING_REAL_DESKTOP",
  -- display (a spec that opens a GUI helper)
  "DISPLAY",
  "WAYLAND_DISPLAY",
}

---Prefixes allowed as a whole (`LC_*`).
---@type string[]
M.ALLOW_PREFIX = { "LC_", "TESTING_OUTER_" }

---The `NVIM*` variables a child on the user's own config (`pass_env`) still does not get from the caller: they point
---at the calling editor (`NVIM`, `NVIM_LISTEN_ADDRESS`) or the harness sets them (`NVIM_APPNAME`, `NVIM_LOG_FILE`).
M.HARNESS_NVIM =
  { NVIM = true, NVIM_LISTEN_ADDRESS = true, NVIM_APPNAME = true, NVIM_LOG_FILE = true }

---Never passed on, whatever the project asks for: they point at the editor that runs the tests.
---@param name string
---@return boolean
function M.is_denied(name)
  return name:upper():sub(1, 4) == "NVIM"
end

---@type table<string, true>
local ALLOW_SET = {}
for _, n in ipairs(M.ALLOW) do
  ALLOW_SET[n] = true
end

---Is `name` acceptable as an `env_allow` entry? (`LUA_*`, `MY_TOKEN_FOR_SPECS`.)
---@param entry any
---@return boolean ok
---@return string|nil why
function M.check_entry(entry)
  if type(entry) ~= "string" or entry == "" then
    return false, "not a non-empty string"
  end
  if entry == "*" then
    return false, "a bare '*' would pass the whole environment on"
  end
  if not entry:match("^[%w_%(%)%.%-]+%*?$") then
    return false, "letters, digits and _ ( ) . - only, optionally ending in '*'"
  end
  if M.is_denied(entry) then
    return false, "names starting with NVIM point at the parent editor and are never passed on"
  end
  return true, nil
end

---@class Testing.Child.EnvResult
---@field env table<string, string> The environment to start the child with.
---@field dropped string[] Names of the parent's environment that were NOT passed on (sorted).

---Build the child's base environment.
---@param parent table<string, string> The parent's environment (`vim.fn.environ()`).
---@param opts? { allow?: string[] } `allow`: extra names / `PREFIX*` patterns from the project.
---@return Testing.Child.EnvResult
function M.sanitize(parent, opts)
  opts = opts or {}
  local extra_exact, extra_prefix = {}, {}
  for _, entry in ipairs(opts.allow or {}) do
    if M.check_entry(entry) then
      if entry:sub(-1) == "*" then
        extra_prefix[#extra_prefix + 1] = entry:sub(1, -2):upper()
      else
        extra_exact[entry:upper()] = true
      end
    end
  end
  local env, dropped = {}, {}
  local names = vim.tbl_keys(parent)
  table.sort(names)
  for _, name in ipairs(names) do
    local up = name:upper()
    local ok = false
    if not M.is_denied(name) then
      ok = ALLOW_SET[up] == true or extra_exact[up] == true
      if not ok then
        for _, p in ipairs(M.ALLOW_PREFIX) do
          if up:sub(1, #p) == p then
            ok = true
          end
        end
      end
      if not ok then
        for _, p in ipairs(extra_prefix) do
          if up:sub(1, #p) == p then
            ok = true
          end
        end
      end
    end
    if ok and type(parent[name]) == "string" then
      env[name] = parent[name]
    else
      dropped[#dropped + 1] = name
    end
  end
  -- What a spec starts is no run of the user's: a `scripts/testing.lua` a spec runs on a fixture neither waits in the
  -- machine's queue of heavy runs (testing.queue) nor writes a line into the user's metrics (testing.metrics). Set, not
  -- inherited: `LOCALAPPDATA` and `HOME` reach the child, and without these the real files would be used.
  env.TESTING_QUEUE = "off"
  env.TESTING_METRICS = "off"
  return { env = env, dropped = dropped }
end

---Determinism variables a child gets instead of the parent's locale and time zone: a spec that
---formats a date, sorts, or compares a message must not depend on the machine it runs on (`de_AT`
---on the author's workstation, `UTC` + `C.UTF-8` on CI). The parent's `LANG`, `LANGUAGE`, `LC_*` and
---`TZ` are NOT passed on; these three are SET. Opt out with `deterministic = false` (a spec that
---needs the machine's own locale).
---@type table<string, string>
M.DETERMINISTIC = { LANG = "C.UTF-8", LC_ALL = "C.UTF-8", TZ = "UTC" }

---Replace the locale and time zone variables of `env` (in place) by `M.DETERMINISTIC`. Names are
---matched case-insensitively (`Tz` on Windows); `LANGUAGE` and every other `LC_*` are removed:
---`LC_ALL` would win over them anyway, and a stray `LANGUAGE=de` still changes gettext messages.
---@param env table<string, string>
---@return table<string, string> env The same table.
function M.apply_determinism(env)
  for name in pairs(env) do
    local up = name:upper()
    if up == "LANG" or up == "LANGUAGE" or up == "TZ" or up:sub(1, 3) == "LC_" then
      env[name] = nil
    end
  end
  for name, value in pairs(M.DETERMINISTIC) do
    env[name] = value
  end
  return env
end

---Prefix of the variables that keep the parent's value of each sandbox variable (`TESTING_OUTER_XDG_DATA_HOME`; empty:
---the parent had none). A tool with state of its own outside the sandbox gets them back (`testing.container`: rootless
---podman keeps its images below `XDG_DATA_HOME` and its runtime below `XDG_RUNTIME_DIR`).
M.OUTER_PREFIX = "TESTING_OUTER_"

---The `TESTING_OUTER_*` variables for `sandbox_vars`: the parent's own `TESTING_OUTER_<NAME>` when it has one (a child
---of a child keeps the outermost value), else the parent's `<NAME>` in any case, else "".
---@param parent table<string, string>
---@param sandbox_vars table<string, string> Upper-case names.
---@return table<string, string>
function M.outer_vars(parent, sandbox_vars)
  local upper = {}
  for name, value in pairs(parent) do
    upper[name:upper()] = value
  end
  local out = {}
  for key in pairs(sandbox_vars) do
    local outer = M.OUTER_PREFIX .. key
    out[outer] = upper[outer] or upper[key] or ""
  end
  return out
end

---What a Neovim config decides by, taken from the environment of the user: where the plugins of its own lie, which
---machine it is on (`NVIM_MACHINE_ROLE`: what a config must not load on a work machine) and whether an agent drives the
---editor (`CLAUDECODE`: no one-time setup then). A spec's child does not get them, but a sheet it runs on the user's
---config (`config = "user"`) has to: the child carries them as `TESTING_OUTER_<NAME>`, and the child on the config gets
---them back under their own names. `testing.machine` reads the role and `TESTING_ALLOW_WORKSTATION` as carried. No
---secrets: folders, names and switches.
---A config that reads more names it in the project's `env_allow`.
---@type string[]
M.CONFIG_VARS = {
  "NVIM_MACHINE_ROLE",
  "TESTING_ALLOW_WORKSTATION",
  "CLAUDECODE",
  "NVIM_PROFILE",
  "NVIM_KEYMAP_TAP",
  "REPOS_DIR",
  "NVIM_CONFIG_DIR",
  "REPO_BACKUP_DIR",
  "RULES_VAULT",
  "TASKS_VAULT",
  "TESTING_NVIM_DIR",
  "MSYS2_ROOT",
}

---Those of `M.CONFIG_VARS` that name no folder: they go on with `--isolate-home` too.
---@type table<string, true>
M.CONFIG_SWITCHES = {
  NVIM_MACHINE_ROLE = true,
  TESTING_ALLOW_WORKSTATION = true,
  CLAUDECODE = true,
  NVIM_PROFILE = true,
  NVIM_KEYMAP_TAP = true,
}

---The values of `M.CONFIG_VARS` in `parent`: under their own name, else what an outer child carried on.
---@param parent table<string, string>
---@return table<string, string> name -> value, only those that are set
function M.config_vars(parent)
  local upper = {}
  for name, value in pairs(parent) do
    upper[name:upper()] = value
  end
  local out = {}
  for _, name in ipairs(M.CONFIG_VARS) do
    out[name] = upper[name] or upper[M.OUTER_PREFIX .. name]
  end
  return out
end

---The variables `--isolate-home` takes away from the parent: set to the sandbox (`HOME`, `USERPROFILE`,
---`APPDATA`, `LOCALAPPDATA`; `HOMEDRIVE`/`HOMEPATH` for a home with a drive letter) or removed
---(`HOMEDRIVE`/`HOMEPATH` otherwise). Upper case.
---@type string[]
M.HOME_VARS = { "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "HOMEDRIVE", "HOMEPATH" }

---The directories of a child's sandbox, below `base`, and the environment variables that point
---Neovim (and tools that honour the XDG variables) and the temp lookups at them.
---
--- With `opts.isolate_home` (`--isolate-home`, `.testing.lua` `isolate_home = true`) the sandbox also
--- gets a `home` directory: `HOME` and `USERPROFILE` point there, `APPDATA`/`LOCALAPPDATA` below it.
--- `HOMEDRIVE`/`HOMEPATH` (together they would name the real home again) name the sandbox home when
--- it has a drive letter (Windows: libuv would otherwise copy the parent's into the child), else they
--- are in `drop`, to be removed from the child's environment. Off by default: tools a spec runs (git)
--- need the user's identity (`~/.gitconfig`), which an isolated home does not have.
---@param base string Absolute directory that belongs to this child (it is created by the caller).
---@param opts? { isolate_home?: boolean }
---@return table<string, string> dirs name -> absolute path (`config`, `data`, `state`, `cache`, `run`, `tmp`; `home` with `isolate_home`)
---@return table<string, string> env variables to set
---@return string[] drop variables to remove (`HOMEDRIVE`, `HOMEPATH` with `isolate_home` and a home without a drive letter; else none)
function M.sandbox_env(base, opts)
  opts = opts or {}
  base = base:gsub("\\", "/"):gsub("/+$", "")
  local dirs = {
    config = base .. "/config",
    data = base .. "/data",
    state = base .. "/state",
    cache = base .. "/cache",
    run = base .. "/run",
    tmp = base .. "/tmp",
  }
  local env = {
    XDG_CONFIG_HOME = dirs.config,
    XDG_DATA_HOME = dirs.data,
    XDG_STATE_HOME = dirs.state,
    XDG_CACHE_HOME = dirs.cache,
    XDG_RUNTIME_DIR = dirs.run,
    TEMP = dirs.tmp,
    TMP = dirs.tmp,
    TMPDIR = dirs.tmp,
  }
  local drop = {}
  if opts.isolate_home == true then
    dirs.home = base .. "/home"
    env.HOME = dirs.home
    env.USERPROFILE = dirs.home
    env.APPDATA = dirs.home .. "/AppData/Roaming"
    env.LOCALAPPDATA = dirs.home .. "/AppData/Local"
    -- libuv fills HOMEDRIVE/HOMEPATH from the PARENT when a Windows child's environment lacks them (its
    -- `required_vars`): removing them is not enough, they have to name the sandbox home as well
    local drive, rest = dirs.home:match("^(%a:)(/.*)$")
    if drive then
      env.HOMEDRIVE = drive
      env.HOMEPATH = rest
    else
      drop = { "HOMEDRIVE", "HOMEPATH" }
    end
  end
  return dirs, env, drop
end

return M
