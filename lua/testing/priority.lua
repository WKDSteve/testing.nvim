---@module 'testing.priority'
-- testing.priority -- heavy runs of the command line start with a low CPU priority, so the self-hosted CI runners on
-- the same machine get the CPU first.
--
-- `from_env` and `decide` take the arguments and the environment as values and are tested with fake ones; only the
-- entry (`scripts/testing.lua`) calls `apply`, a spec or a library call of `cli.main` never changes its priority.

---@brief Lower the priority of a heavy local run (`run`, `ci` with `ci commit`); sheets keep the normal one.
---
--- Under Windows a child process inherits the priority class of its parent only when that is `Idle` or
--- `BelowNormal`; a run whose entry process is `BelowNormal` therefore pulls cargo, rustc, node, Chrome and every
--- Neovim it starts down with it, and the jobs of the runners (`Normal`) get the CPU first. Under Linux and WSL the
--- same value is a nice of 10, which children inherit as well. libuv maps the one value to both
--- (`uv.os_setpriority`, `UV_PRIORITY_BELOW_NORMAL`).
---
--- On by default, never under `CI` (a runner job keeps the priority its runner gave it), off with
--- `TESTING_PRIORITY=normal`. A process that already runs lower (`Idle`, a higher nice) is left as it is.
---
--- Sheets are not lowered: a sheet checks a child editor against real time (`wait` 2 s, `settle`, an RPC limit),
--- and lowered next to normal load it ran 15 to 30 times slower and failed its limits on the scheduler, not on the
--- plugin. `sheets run` keeps the normal priority, and the child editor of a sheet inside a lowered suite is raised
--- back to normal on Windows (`raise`); POSIX cannot lower a nice again without `CAP_SYS_NICE`, so there it stays.

local M = {}

---The environment variable that switches it: `normal` (or `off`) keeps the priority, anything else lowers it.
M.ENV = "TESTING_PRIORITY"
---libuv's `UV_PRIORITY_BELOW_NORMAL`: `BelowNormal` on Windows, nice 10 on POSIX.
M.BELOW_NORMAL = 10

-- the first words `cli.main` dispatches before it parses the options (testing.cli); every other first word is a
-- subcommand of `testing.args` or, when it is none, the root of a `run`
local DISPATCHED = {
  "act",
  "call",
  "callers",
  "ci",
  "explain",
  "export",
  "history",
  "inventory",
  "lint",
  "machines",
  "perf",
  "queue",
  "record",
  "sheets",
  "stamp",
  "state",
  "stats",
  "status",
  "trust",
  "verify",
}

-- the subcommands of `ci` that run nothing heavy, with the reasons in `M.heavy`
M.LIGHT_CI =
  { "land", "land-branch", "train", "remote", "hook", "release", "trust", "runner-guard" }

---The command of a command line as `cli.main` sees it: the first word when it names one, `run` otherwise.
---@param args string[]
---@return string command
---@return string|nil sub the word after it
function M.command(args)
  local first = args[1]
  if
    first
    and (
      vim.tbl_contains(DISPATCHED, first)
      or vim.tbl_contains(require("testing.args").SUBCOMMANDS, first)
    )
  then
    local sub = args[2]
    return first, (sub and sub:sub(1, 1) ~= "-") and sub or nil
  end
  return "run", nil
end

---Whether `args` is a heavy run: a suite (`run`), `ci` (with `ci commit`) or `perf` (not `perf scan`). `sheets run`
---is not: its child editors are checked against real time (see the module's brief).
---@param args string[]
---@return boolean
function M.heavy(args)
  local cmd, sub = M.command(args)
  if cmd == "ci" then
    -- `ci land` and `ci remote` wait on GitHub, and somebody waits on them. Lowered, the `gh auth token` they start
    -- inherits BelowNormal and gets no CPU on a full machine: it missed its 5 s limit round after round, and a land
    -- waited for hours on a check run that had long been green.
    -- `ci hook` (install, remove, status) is a few git calls somebody waits on: lowered on a full machine they ran into
    -- their 10 s limit and the checkout was called no git checkout (2026-12-08, mdview.nvim)
    -- `ci land-branch` is a few git calls and a question somebody answers
    -- `ci release`, `ci trust` and `ci runner-guard` read a list and ask git and gh, for a person, a page with a limit
    -- of 25 s or a runner that waits: lowered on a full machine `ci release --repos` took 50 s instead of 1 s
    -- `ci commit --before-land` is a few quick steps somebody waits for, and `ci land` runs the same ones: lowered on
    -- a full machine one step of a second took 265 s, at normal priority 3 s (2026-12-25)
    if sub == "commit" and vim.tbl_contains(args, "--before-land") then
      return false
    end
    -- the quick check is the small run the other quick ones wait for, one at a time: lowered on a full machine the
    -- holder of the lane had 30 s of CPU after 56 min (2026-12-26). The full check stays low.
    if sub == "commit" and vim.tbl_contains(args, "--quick") then
      return false
    end
    return not vim.tbl_contains(M.LIGHT_CI, sub)
  end
  if cmd == "sheets" then
    return false
  end
  if cmd == "perf" then
    return sub ~= "scan" and sub ~= "--help" and sub ~= "-h"
  end
  if cmd ~= "run" then
    return false
  end
  -- `--help`, `--list` and `--version` print, they do not run the suite. A run of chosen files (`--file`) is the
  -- small one somebody waits for: under Windows a `BelowNormal` process gets no CPU at all while processes of
  -- normal priority fill every core (24 busy editors on 12 cores: 167 s without a line for a spec of 1.8 s, 64 s
  -- at normal priority), so it keeps its priority; the suite, `ci` and `sheets run` still go down.
  for _, a in ipairs(args) do
    if a == "--help" or a == "-h" or a == "--list" or a == "--version" then
      return false
    end
    if a == "--file" or a:find("^%-%-file=") then
      return false
    end
  end
  return true
end

---The priority to set, or nil and why not.
---@param args string[]
---@param lookup fun(name: string): string|nil
---@return integer|nil priority
---@return string|nil why_not
function M.decide(args, lookup)
  local ci = lookup("CI")
  if ci and ci ~= "" and ci ~= "false" and ci ~= "0" then
    return nil, "CI"
  end
  local want = (lookup("TESTING_PRIORITY") or ""):lower()
  if want == "normal" or want == "off" then
    return nil, M.ENV
  end
  if not M.heavy(args) then
    return nil, "light"
  end
  return M.BELOW_NORMAL, nil
end

---Lower this process when `decide` says so; never raises, never raises the priority.
---@param args string[]
---@param lookup fun(name: string): string|nil the entry hands in `os.getenv`; this module never reads the
--- environment itself, so a spec whose closure reaches it keeps its cache key (testing.cache: `env_dynamic`)
---@param uv? table `vim.uv` (a fake in the specs)
---@return boolean lowered
function M.apply(args, lookup, uv)
  uv = uv or vim.uv
  local prio = M.decide(args, lookup)
  if not prio then
    return false
  end
  local ok_get, current = pcall(uv.os_getpriority, 0)
  if ok_get and type(current) == "number" and current >= prio then
    return false
  end
  local ok_set, res = pcall(uv.os_setpriority, 0, prio)
  return ok_set and res == true
end

---Put a child back to normal priority when this process runs lowered: the child editor of a sheet, which is checked
---against real time. Windows only, where a process may raise another one back to `Normal`; POSIX cannot lower a
---nice again without `CAP_SYS_NICE`, so there nothing is touched. Never raises, never lowers.
---@param pid integer|nil
---@param uv? table `vim.uv` (a fake in the specs)
---@param windows? boolean whether this is Windows (default: the running system)
---@return boolean raised
function M.raise(pid, uv, windows)
  uv = uv or vim.uv
  if windows == nil then
    windows = require("testing.platform").is_windows()
  end
  if not windows or type(pid) ~= "number" or pid <= 0 then
    return false
  end
  local ok_own, own = pcall(uv.os_getpriority, 0)
  if not ok_own or type(own) ~= "number" or own <= 0 then
    return false
  end
  local ok_child, current = pcall(uv.os_getpriority, pid)
  if not ok_child or type(current) ~= "number" or current <= 0 then
    return false
  end
  local ok_set, res = pcall(uv.os_setpriority, pid, 0)
  return ok_set and res == true
end

return M
