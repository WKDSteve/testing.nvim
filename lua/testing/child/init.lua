---@module 'testing.child'
-- @cache-allow env
---@brief Driver of ONE child editor that runs ONE spec file: argv, sandbox, environment, start, hard kill.
---@description
--- `testing.child` is the process half of per-file isolation (concept D.3 / D.9, `host = "c"|"l"`).
--- The pool that runs many children and merges what they report is `testing.run.isolated`; the code
--- that runs inside the child is `testing.child.boot`.
---
--- WHAT A CHILD IS
---   nvim -n -i NONE --headless -u NORC -c "lua ...dofile(boot)"      host "c" (the default)
---   nvim -n -i NONE --headless -u NORC -l <boot.lua>                 host "l"
---
---   `-u NORC`: no init file, but the editor's own runtime plugins load (netrw, matchit, ...) as
---   they do under plenary's `-u minimal_init` and under `--clean`; `-u NONE` would leave a spec
---   that calls `:Explore` or relies on `filetype plugin indent on` alone with a different editor.
---
---   * started with an argv LIST by `vim.uv.spawn` (never a shell string: SEC-01) and an explicit working
---     directory, the project root (SEC-02). `lib.nvim.system.job` has no `cwd`/`env`/`kill` options,
---     and `vim.system` only completes when the pipes reach end-of-file (an orphan of the spec can
---     hold them for ever), so this is the one place that talks to libuv directly: the child is done
---     when its PROCESS ended plus a short drain (`DRAIN_MS`);
---   * host `c` starts the way plenary's `PlenaryBustedFile` host does: the spec runs from a `-c`
---     command, so `v:vim_did_enter` is 0, `expand('<cword>')` and `expand('<cfile>')` work and a
---     buffer context exists. Host `l` is `nvim -l` (`vim_did_enter` is 1, no buffer context). The
---     command line is CONSTANT: the variable parts travel in `$TESTING_CHILD_JOB` (a JSON file) and
---     `$TESTING_CHILD_BOOT`, so no user text is ever parsed as a command;
---   * stdin is the null device: a spec that asks a question never blocks the run (`boot` also
---     answers `input()`/`inputlist()`/`confirm()` with "cancelled");
---   * the environment is an allowlist (`testing.child.env`) plus the determinism variables (`LANG`/`LC_ALL=C.UTF-8`, `TZ=UTC`, opt out with `deterministic = false`) plus the sandbox: `XDG_*` and the temp
---     variables point into one directory below the parent's temp dir, so `stdpath('data'|'state'|
---     'cache'|'config')` and `tempname()` of a spec never touch the user's real ones. The sandbox
---     is deleted when the child is done. `HOME`/`USERPROFILE` stay the user's (git needs the
---     identity) unless `isolate_home` (`--isolate-home`) points them into the sandbox too;
---   * the run's dependencies are on the child's runtimepath (`rtp`, `rtp_prepend` of the job).
---
--- KILLING. A timeout kills the whole process TREE: a spec that spawned helpers (language servers,
--- `nvim --headless` workers) must not leave them behind. Windows: without a process start where
--- `testing.child.winproc` loads (each process opened, ended, then asked for its children; README.md "Killing");
--- otherwise the process table is read first
--- (one `powershell.exe` call, constant argv), then `taskkill /PID <pid> /T /F` (its exit code is
--- checked: a failure kills the root at once), then every descendant of the snapshot is ended by pid
--- (a double-hop orphan, whose parent died before the snapshot, escapes: see README.md "Killing"). POSIX: the child is started
--- detached (own process group); the root is frozen (SIGSTOP), its descendants are read from one
--- `ps` call, the group and every descendant get SIGKILL (a `jobstart`ed helper has a process group of
--- its own, the group kill alone would miss it). If the OS call fails the root is killed
--- directly. A parent that is itself killed cannot clean up after itself (documented limit), except for the
--- roots it had frozen: a watchdog process kills those (`watch_frozen`).
--- A grandchild a spec left behind AFTER the child ended normally is killed on POSIX (the process
--- group outlives its leader); on Windows it is not (no job objects from Lua; documented limit), but
--- it can no longer delay the run or turn a green file into a timeout. A process that is still there
--- `REAP_MS` after the kill is abandoned (`abandon`): reported as ended, never waited for again.

local testing_paths = require("testing.paths")
local env_mod = require("testing.child.env")
local linked_tmp = require("testing.child.linked_tmp")

local M = {}

local is_windows = require("testing.platform").is_windows()

---The platform switch of the kill path (a spec flips it to drive the Windows branch from anywhere). `watchdog`: a
---process of its own stands by while a root is frozen (`watch_frozen`); off for a spec that freezes made-up pids.
M.platform = { windows = is_windows, watchdog = not is_windows }

---The native process functions of the Windows kill (`testing.child.winproc`): nil = load them (they are used where they
---exist), false = the PowerShell table and `taskkill` (a spec that drives that path), a table = a spec's stand-ins.
---@type Testing.Winproc|false|nil
M.winproc = nil

---Directory of this checkout's boot file.
---@return string
function M.boot_path()
  local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
  return vim.fs.dirname(testing_paths.norm(here)) .. "/boot.lua"
end

---Constant `-c` command of host `c`: runs the boot file named by `$TESTING_CHILD_BOOT`; a raise
---before the boot's own error handling ends the child with exit code 4 instead of leaving the editor
---waiting for input.
---@type string
M.HOST_C_COMMAND =
  "lua local ok, e = pcall(dofile, vim.env.TESTING_CHILD_BOOT); if not ok then io.stderr:write('testing child: ' .. tostring(e) .. '\\n'); os.exit(4) end"

---@class Testing.Child.Timeouts
---@field case_ms? integer
---@field file_ms? integer

---@class Testing.Child.Spec
---@field entry table The discovered file (`path`, `rel`, `dialect`, ...); serialized into the job.
---@field root string Project root: the working directory and the base of `entry.rel`.
---@field kind? "cases"|"script"|"list" Default "cases"; "list" only lists the cases of the file (`testing.child.runner.list`).
---@field host? "c"|"l" Default "c".
---@field rtp_prepend? string[] Directories put first on the child's runtimepath.
---@field rtp? string[] Directories appended to the child's runtimepath.
---@field filetype? boolean `filetype plugin indent on` (default true).
---@field disable_first_run? boolean Set lib.nvim's first-run opt-out in the child before `minit` (default true).
---@field minit? string Absolute path of the project's minimal init, run in the child before the spec.
---@field assertions? "error"|"warn" What a case without assertions is (`testing.policy`).
---@field selector? { filter?: string[], tags?: string[], exclude_tags?: string[] }
---@field lf_ids? string[] `--lf`: the only case ids of this file that may run.
---@field timeouts? Testing.Child.Timeouts Soft (in-child) timeouts.
---@field seed? integer
---@field script_args? string[]
---@field env_allow? string[] Extra environment names (see `testing.child.env`).
---@field extra_env? table<string, string> Variables the driver sets itself (the `$<NAME>_DIR` of the resolved dependencies: a spec that starts an editor of its own finds them too).
---@field parent_env? table<string, string> Replaces `vim.fn.environ()` (specs).
---@field nvim? string Executable (default `vim.v.progpath`).
---@field base? string Directory below which the sandbox is created (default: the parent's temp dir).
---@field name? string Sandbox directory name (default unique).
---@field deterministic? boolean `LANG`/`LC_ALL=C.UTF-8` and `TZ=UTC` are set (default true; `false`: the parent's are passed on).
---@field pass_env? boolean The parent's whole environment but `NVIM*` instead of the allow-list (a child on the user's own config).
---@field isolate_home? boolean `HOME`/`USERPROFILE`/`APPDATA`/`LOCALAPPDATA` point into the sandbox, `HOMEDRIVE`/`HOMEPATH` are removed (default false: the user's home, git needs the identity).
---@field guard? table Configuration of the guard layer (`testing.run.options.guard_config`, JSON-safe): installed in the child for the file (`testing.child.runner`). Nil: no guards.
---@field trace? boolean A child that times out or dies leaves a trace artifact (default true; the parent writes it, the job only carries the choice).

---@class Testing.Child.Plan
---@field argv string[]
---@field cwd string
---@field env table<string, string>
---@field dropped_env string[] Names of the parent environment that were not passed on.
---@field sandbox string Absolute directory that holds everything of this child.
---@field dirs table<string, string> Sandbox sub-directories (`config`, `data`, `state`, `cache`, `run`, `tmp`).
---@field label? string What the child is, for a message (`M.label_of`).
---@field job_file string
---@field fragment string
---@field job table The job table (what `job_file` will contain).
---@field host "c"|"l"
---@field detached boolean POSIX: started as a process-group leader (killed as a group).

local seq = 0

---@param s string
---@return string
local function native(s)
  if is_windows then
    return (s:gsub("/", "\\"))
  end
  return s
end

---Parent's temp directory: the dirname of `tempname()`. It is the parent's own (and is removed with
---it); the IR's `<TMP>` placeholder is that same directory, so sandbox paths in a message are
---normalized like any other temp path.
---@return string
local function parent_tmp()
  return (testing_paths.norm(vim.fs.dirname(vim.fn.tempname())):gsub("/+$", ""))
end

---The long form of an existing directory on Windows. The parent's `TEMP` there is often the 8.3 short
---form (`C:\Users\STEFAN~1\...`), and `vim.fn.glob()` finds nothing below a path with a short-name
---component, so a sandbox (`TEMP`/`TMP`/`TMPDIR`/XDG) built from it breaks every spec that globs below
---`tempname()`. `fs_realpath` returns the on-disk long name. POSIX keeps the spelling it was given: a
---symlinked temp dir does not break `glob`, and resolving it (macOS `/var` -> `/private/var`) would
---only move the sandbox. A directory that does not exist (yet) is returned unchanged.
---@param dir string
---@return string
local function long_form(dir)
  if not is_windows then
    return dir
  end
  local real = vim.uv.fs_realpath(dir)
  if type(real) ~= "string" or real == "" then
    return dir
  end
  return (real:gsub("\\", "/"):gsub("/+$", ""))
end

---How long a sandbox path may be on POSIX before the sockets below it no longer fit: a Unix socket path holds at
---most 104 bytes on macOS (108 on Linux), and the child's own server (`<run>/nvim.<pid>.0`) or a plugin's pipe below
---`tempname()` (`<tmp>/nvim.<user>/XXXXXX/0`) add some 40 to the sandbox. A runner's temp dir on macOS
---(`/var/folders/../T/nvim.runner/XXXXXX`) is that long already: `serverstart()` failed in a sheet child.
M.SOCKET_BASE_MAX = 56

---The folder a sandbox goes below: `base`, or on POSIX, when `base/name` would make the socket paths below it too
---long (`M.SOCKET_BASE_MAX`), `/tmp`. A child of a child (a base inside a sandbox: a sheet run by a spec in its own
---editor) goes directly below the OUTERMOST sandbox instead, never to /tmp: its writes stay confined to that one, and
---the path stays short however deep the nesting goes (below the outer one's `tmp/nvim.<user>/XXXXXX` it was past 108
---bytes on Linux: the sheet child had no server). Windows (named pipes) keeps `base`.
---@param base string
---@param name string
---@param windows? boolean default: this system
---@return string
function M.sandbox_base(base, name, windows)
  if windows == nil then
    windows = is_windows
  end
  if windows or #base + 1 + #name <= M.SOCKET_BASE_MAX then
    return base
  end
  local outer = base:match("^(.-/testing%-child%-[^/]+)/")
  return outer or "/tmp"
end

---@class Testing.Child.Environment
---@field env table<string, string>
---@field dropped_env string[]
---@field sandbox string
---@field dirs table<string, string>

---The sandbox directory, the sanitized environment, the determinism variables and the sandbox
---variables of a child (shared by the per-file child and the RPC driver `testing.rpc`). Pure apart
---from reading the environment and a counter: nothing is created.
---@param spec { parent_env?: table<string, string>, env_allow?: string[], pass_env?: boolean, extra_env?: table<string, string>, raw_env?: table<string, string>, deterministic?: boolean, isolate_home?: boolean, base?: string, name?: string }
---@return Testing.Child.Environment
function M.environment(spec)
  seq = seq + 1
  local name = spec.name or ("testing-child-%d-%d"):format(vim.fn.getpid(), seq)
  -- a base the caller names is kept; the parent's temp dir may be too long for a socket below it (macOS)
  local base
  -- `--linked-tmp`: below the link, in the link's spelling (the long form would resolve a junction)
  local linked = linked_tmp.active()
  if linked then
    base = linked_tmp.base(linked, spec.base, parent_tmp(), function(dir)
      return M.sandbox_base(dir, name)
    end)
  else
    base = spec.base and long_form(spec.base) or M.sandbox_base(long_form(parent_tmp()), name)
  end
  local sandbox = (base:gsub("\\", "/"):gsub("/+$", "")) .. "/" .. name
  local dirs, sandbox_vars, drop =
    env_mod.sandbox_env(sandbox, { isolate_home = spec.isolate_home == true })

  local parent = spec.parent_env or vim.fn.environ()
  local allow = spec.env_allow
  if spec.pass_env then
    allow = vim.list_extend(vim.deepcopy(allow or {}), vim.tbl_keys(parent))
  end
  local clean = env_mod.sanitize(parent, { allow = allow })
  local env = clean.env
  if spec.pass_env then
    -- the user's own `NVIM*` variables too (`NVIM_MACHINE_ROLE`: the workstation rule of a config), only not what
    -- points at the calling editor; `NVIM_APPNAME` and `NVIM_LOG_FILE` are the harness's
    for var, value in pairs(parent) do
      if env_mod.is_denied(var) and not env_mod.HARNESS_NVIM[var:upper()] then
        env[var] = value
      end
    end
    -- in a spec's child the caller's environment is an allow-list: what a config reads came along as `TESTING_OUTER_*`
    for var, value in pairs(env_mod.config_vars(parent)) do
      for existing in pairs(env) do
        if existing:upper() == var then
          env[existing] = nil
        end
      end
      env[var] = value
    end
  end
  if spec.deterministic ~= false then
    env_mod.apply_determinism(env)
  end
  -- `isolate_home`: the parts of the real home that would name it again are removed (any spelling)
  for _, key in ipairs(drop) do
    for existing in pairs(env) do
      if existing:upper() == key then
        env[existing] = nil
      end
    end
  end
  -- the sandbox variables replace whatever case the parent spelled them in (`Temp` vs `TEMP`)
  for key, value in pairs(sandbox_vars) do
    for existing in pairs(env) do
      if existing:upper() == key then
        env[existing] = nil
      end
    end
    env[key] = native(value)
  end
  -- what the sandbox variables were outside, for a tool whose own state lives there (testing.container); not with
  -- `isolate_home`, where no variable may name the real home again
  if spec.isolate_home ~= true then
    for key, value in pairs(env_mod.outer_vars(parent, sandbox_vars)) do
      env[key] = value
    end
  else
    for existing in pairs(env) do
      if existing:upper():sub(1, #env_mod.OUTER_PREFIX) == env_mod.OUTER_PREFIX then
        env[existing] = nil
      end
    end
  end
  -- what a sheet of this child on the user's config needs (`pass_env` above)
  for var, value in pairs(env_mod.config_vars(parent)) do
    if spec.isolate_home ~= true or env_mod.CONFIG_SWITCHES[var] then
      env[env_mod.OUTER_PREFIX .. var] = value
    end
  end

  for key, value in pairs(spec.extra_env or {}) do
    env[key] = native(value)
  end
  -- values that are not paths (a live sheet's key or URL): `native` would turn `http://host` into `http:\\host`
  for key, value in pairs(spec.raw_env or {}) do
    env[key] = value
  end
  if linked then
    env[linked_tmp.ENV] = linked.dir
  end
  return { env = env, dropped_env = clean.dropped, sandbox = sandbox, dirs = dirs }
end

---The job of a file: what the child's runner reads (`testing.child.boot`, `testing.child.pool_boot`).
---Pure: nothing is written.
---@param spec Testing.Child.Spec
---@param fragment string Where the result records go.
---@param minit? string
---@return table job
function M.job(spec, fragment, minit)
  return {
    version = 1,
    kind = spec.kind or "cases",
    entry = spec.entry,
    root = spec.root,
    rtp_prepend = spec.rtp_prepend or {},
    rtp = spec.rtp or {},
    filetype = spec.filetype ~= false,
    minit = minit,
    disable_first_run = spec.disable_first_run ~= false,
    assertions = spec.assertions,
    fragment = fragment,
    selector = spec.selector or {},
    lf_ids = spec.lf_ids,
    timeouts = spec.timeouts or {},
    seed = spec.seed,
    script_args = spec.script_args,
    -- the guard layer's configuration (`testing.run.options.guard_config`): `testing.child.runner` installs it
    guard = spec.guard,
    trace = spec.trace ~= false,
  }
end

---Build the plan of a child. Pure apart from reading the environment and a counter: nothing is
---created and nothing is started, so a spec can inspect the argv, the environment and the job.
---@param spec Testing.Child.Spec
---@return Testing.Child.Plan
function M.build(spec)
  local host = spec.host or "c"
  assert(host == "c" or host == "l", "testing.child: host must be 'c' or 'l'")
  local e = M.environment(spec)
  local env, sandbox, dirs = e.env, e.sandbox, e.dirs
  local clean = { dropped = e.dropped_env }

  local job_file = sandbox .. "/job.json"
  local fragment = sandbox .. "/result.ndjson"
  local boot = M.boot_path()
  env.TESTING_CHILD_JOB = native(job_file)
  local argv = { spec.nvim or vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NORC" }
  if host == "c" then
    env.TESTING_CHILD_BOOT = native(boot)
    vim.list_extend(argv, { "-c", M.HOST_C_COMMAND })
  else
    vim.list_extend(argv, { "-l", native(boot) })
  end

  local job = M.job(spec, fragment, spec.minit)
  return {
    argv = argv,
    cwd = native(spec.root),
    env = env,
    dropped_env = clean.dropped,
    sandbox = sandbox,
    dirs = dirs,
    job_file = job_file,
    fragment = fragment,
    job = job,
    host = host,
    detached = not is_windows,
  }
end

---Create the sandbox directories and write the job file.
---@param plan Testing.Child.Plan
---@return boolean ok
---@return string|nil err
function M.prepare(plan)
  local mkdirp = require("lib.nvim.fs.mkdirp")
  for _, dir in pairs(plan.dirs) do
    local ok, err = mkdirp(dir)
    if not ok then
      return false, ("cannot create %s: %s"):format(dir, tostring(err))
    end
  end
  local text, err = require("lib.nvim.json").encode(plan.job)
  if not text then
    return false, "cannot encode the job: " .. tostring(err)
  end
  local f, oerr = io.open(plan.job_file, "wb")
  if not f then
    return false, ("cannot write %s: %s"):format(plan.job_file, tostring(oerr))
  end
  f:write(text)
  f:close()
  return true, nil
end

---Remove the sandbox of a child. Refuses anything that is not a `testing-child-*` directory
---directly below the parent's temp dir or the `base` it was built with.
---@param plan Testing.Child.Plan
---@return boolean removed
function M.cleanup(plan)
  local name = plan.sandbox:match("([^/]+)$") or ""
  if not name:match("^testing%-child%-") then
    return false
  end
  if vim.fn.isdirectory(plan.sandbox) ~= 1 then
    return true
  end
  return vim.fn.delete(plan.sandbox, "rf") == 0
end

---@class Testing.Child.Buffer
---@field chunks (string|false)[] The live chunks are `chunks[first .. #chunks]`; a slot before `first` is `false` (dropped).
---@field first integer Index of the oldest live chunk (the read cursor: dropping from the front must not shift the array).
---@field bytes integer
---@field truncated boolean Older output was dropped (the cap).

---@class Testing.Child.Handle
---@field plan Testing.Child.Plan
---@field seq? integer The place of this child among those started (`M.mark`, `M.reap_since`).
---@field uv_handle? uv.uv_process_t The process handle (nil once closed).
---@field pid integer
---@field started_ms number Monotonic clock at the start.
---@field exited boolean The child is finished (process ended and drained, or abandoned).
---@field ended? boolean The process itself ended (the pipes may still be drained).
---@field abandoned? boolean The process did not end after the kill; the pool stopped waiting.
---@field finish? fun() Internal: completes the handle once.
---@field exit? { code?: integer, signal?: integer, lost?: boolean } Set when the process ended (`{}` when abandoned; `lost`: libuv never said so, `check_lost` found it gone).
---@field check_lost? fun(): boolean For the supervisor's round: does somebody else hold the exit back? (see `M.spawn`)
---@field lost_ms? number Monotonic ms when `check_lost` found the process gone (the pipes drain from there).
---@field handle_lost? boolean Somebody closed the process handle while the process ran.
---@field owed? string `--linked-tmp`: the id of the proof this child owes (`testing.child.linked_tmp`).
---@field spoke? boolean RPC mode: the child wrote to its stdout, so it was up.
---@field kill_requested_ms? number
---@field kill_pending? boolean `kill_tree_async` booked the kill and has not carried it out yet (a waiting kill then still takes the whole tree).
---@field first_kill_ms? number Monotonic ms of the FIRST kill request (the pool's upper bound counts from it).
---@field reason? "file"|"stall"|"cancel" Why the pool killed it (set by the supervisor).
---@field deadline? number Monotonic ms of the hard file deadline.
---@field stall_limit? number ms without a new record that count as a stuck case (busted).
---@field progress_ms? number Monotonic ms of the last new record.
---@field frag_size? integer Size of the fragment at `progress_ms`.
---@field frag_scanned? integer Bytes of the fragment the supervisor already scanned for the end of the file.
---@field out Testing.Child.Buffer Everything the child printed (stdout and stderr, arrival order).
---@field stdout Testing.Child.Buffer What it wrote to stdout.
---@field err Testing.Child.Buffer What it wrote to stderr.
---@field stdin? uv.uv_pipe_t RPC mode only: the write end of the child's stdin (closed when the handle is finished).

---Cap of the captured output per stream and child (bytes); the newest output is kept.
M.OUTPUT_CAP = 256 * 1024

---Dead slots at the front of `chunks` before they are compacted away (a smaller buffer is not worth the move).
local COMPACT_MIN = 64

---An empty capture buffer.
---@return Testing.Child.Buffer
function M.new_buffer()
  return { chunks = {}, first = 1, bytes = 0, truncated = false }
end

---Append a chunk the child wrote and drop the OLDEST chunks until the buffer is within `OUTPUT_CAP`
---(a single chunk is never dropped). A pipe read can hand over a few bytes at a time, so the number of
---chunks is not bounded by the cap: dropping from the front must not shift the array (`table.remove(chunks, 1)` moved
---every live chunk for every dropped one, 349 s for 1.5 MB written one byte at a time). The read cursor `first`
---moves instead, and the array is compacted once the dead front is at least as long as the live part (amortized O(1)).
---@param buf Testing.Child.Buffer
---@param chunk string
function M.keep(buf, chunk)
  local chunks = buf.chunks
  local last = #chunks + 1
  chunks[last] = chunk
  buf.bytes = buf.bytes + #chunk
  local first = buf.first
  local cap = M.OUTPUT_CAP
  while buf.bytes > cap and first < last do
    buf.bytes = buf.bytes - #(chunks[first] or "")
    chunks[first] = false -- not nil: `#chunks` must keep counting the dead slots
    first = first + 1
    buf.truncated = true
  end
  if first > COMPACT_MIN and first * 2 > last then
    local live = last - first + 1
    for i = 1, live do
      chunks[i] = chunks[first + i - 1]
    end
    for i = live + 1, last do
      chunks[i] = nil
    end
    first = 1
  end
  buf.first = first
end

---The captured text of a buffer (CRLF folded to LF).
---@param buf Testing.Child.Buffer
---@return string
function M.text(buf)
  return (
    table.concat(buf.chunks --[[@as string[] ]], "", buf.first or 1, #buf.chunks):gsub("\r\n", "\n")
  )
end

---Children that are running, by pid; the editor quitting kills what is left (`VimLeavePre`).
---@type table<integer, Testing.Child.Handle>
local live = {}
local leave_hooked = false
---The number of children started so far: each handle carries its own (`h.seq`), `M.mark` hands it out.
local spawned = 0
---Children that are started and not settled yet (their `on_exit` and the reaper's removal have not run), by handle.
---@type table<Testing.Child.Handle, true>
local unsettled = {}

---POSIX roots a kill froze (SIGSTOP) and has not killed yet, by pid. The kill reads the process table between the two
---signals; a killer that ends in that window (its own `os.exit`, a deadly signal) would leave the root stopped for
---good: it is detached, no group kill of the killer reaches it, and an orphaned stopped process is never continued.
---`kill_all` (the `VimLeavePre` reaper) takes these too, and `os.exit` is wrapped while one is frozen (`freeze`). A
---killer that gets SIGKILL itself can do neither: that is what the watchdog is for (`watch_frozen`).
---@type table<integer, Testing.Child.Handle>
local frozen = {}

---Run `fn` outside a guard that is installed (the processes started here are the driver's, not the spec's).
---@param fn fun(): any
---@return any
local function unguarded(fn)
  local guard = package.loaded["testing.guard"]
  if type(guard) == "table" and guard.suspended then
    return guard.suspended(fn)
  end
  return fn()
end

---The watchdog of a batch of frozen roots (`watch_frozen`): the pipe it waits on and the roots still to be thawed.
---@class Testing.Child.Watch
---@field pipe uv.uv_pipe_t
---@field left integer

---@type table<Testing.Child.Handle, Testing.Child.Watch>
local watches = {}

---What the watchdog runs (the roots are its arguments): a line on stdin says they were killed; the end of the pipe
---without one says that the killer is gone, and the roots and their groups get SIGKILL. `kill -s KILL --`: the form
---that takes a negative number in every `sh`.
local WATCH_SCRIPT =
  'read -r _ || for p in "$@"; do kill -s KILL -- "-$p"; kill -s KILL -- "$p"; done'

---Kill the process trees of all children that are still running, and of every root a kill froze.
function M.kill_all()
  local all, seen = {}, {}
  for _, h in pairs(live) do
    all[#all + 1] = h
    seen[h] = true
  end
  for _, h in pairs(frozen) do
    if not seen[h] then
      all[#all + 1] = h
    end
  end
  M.kill_trees(all)
end

---The mark of the children started so far: `M.reap_since(mark)` ends those started after it.
---@return integer
function M.mark()
  return spawned
end

---How long `M.reap_since` waits for the children it ended to settle (ms).
M.REAP_SETTLE_MS = 3000

---End the children started after `mark` (`M.mark`) and wait until they settled: their process trees killed, their
---`on_exit` run and the `VimLeavePre` reaper removed when no child is left. A runner calls it when a case ran out of
---time: the case never reached its own cleanup, and its children would live to the end of the run (the state guard
---would name the reaper as the case's leftover). Children started before the mark are left alone. Never raises.
---@param mark integer
---@param settle_ms? integer At most this long for the children to settle (default `M.REAP_SETTLE_MS`).
---@return integer ended The number of children that were still running.
function M.reap_since(mark, settle_ms)
  local victims, waiting = {}, {}
  for h in pairs(unsettled) do
    if (h.seq or 0) > mark then
      waiting[#waiting + 1] = h
      if live[h.pid] == h then
        victims[#victims + 1] = h
      end
    end
  end
  if #victims > 0 then
    pcall(M.kill_trees, victims)
  end
  if #waiting > 0 then
    pcall(vim.wait, settle_ms or M.REAP_SETTLE_MS, function()
      for _, h in ipairs(waiting) do
        if unsettled[h] then
          return false
        end
      end
      return true
    end, 10)
  end
  return #victims
end

local function hook_leave()
  if leave_hooked then
    return
  end
  leave_hooked = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("TestingChildReaper", { clear = true }),
    callback = function()
      M.kill_all()
    end,
  })
end

---Remove the `VimLeavePre` reaper when no child is left to reap: a spec that runs real children
---in-process must not leave an autocmd behind (the state guard names it), and an idle editor needs
---none. The next `spawn` hooks it again.
local function unhook_leave()
  if leave_hooked and next(live) == nil and next(frozen) == nil then
    leave_hooked = false
    pcall(vim.api.nvim_del_augroup_by_name, "TestingChildReaper")
  end
end

---The `os.exit` that was in place when the first root was frozen; nil while none is (no wrapper installed).
---@type function?
local exit_before_freeze
---The wrapper `freeze` installed (it is taken out again only while it is still the one in place).
---@type function?
local exit_wrapper

---Kill every frozen root at once, without reading a process table: the editor is ending NOW (`os.exit` does not run
---`VimLeavePre`). The group of a root (it is detached: its own group) and the root itself get SIGKILL, which also ends
---a stopped process.
local function reap_frozen()
  for pid, h in pairs(frozen) do
    pcall(vim.uv.kill, -pid, "sigkill")
    if h.uv_handle and not h.uv_handle:is_closing() then
      pcall(vim.uv.process_kill, h.uv_handle, 9)
    else
      pcall(vim.uv.kill, pid, "sigkill")
    end
    frozen[pid] = nil
  end
end

---Start the watchdog of the roots that are about to be frozen. A killer that gets SIGKILL itself between the two
---signals (the runner ends the process group of every finished child: a `sheets step` session of a spec dies that way)
---runs no line of its own any more; the kernel closes its end of the pipe, and the watchdog kills the roots. It is
---started before the first SIGSTOP and detached, so the kill of the killer's group does not reach it. Where it cannot
---start (no `sh`), the kill goes on without it.
---@param hs Testing.Child.Handle[]
local function watch_frozen(hs)
  local args, watched = { "-c", WATCH_SCRIPT, "testing-frozen-watch" }, {}
  for _, h in ipairs(hs) do
    -- a root an earlier kill still holds frozen has its watchdog already
    if not watches[h] then
      watched[#watched + 1] = h
      args[#args + 1] = tostring(h.pid)
    end
  end
  local pipe = #watched > 0 and vim.uv.new_pipe(false) or nil
  if not pipe then
    return
  end
  local proc
  local ok, handle = pcall(unguarded, function()
    ---@diagnostic disable-next-line: missing-fields -- uid/gid/verbatim are optional in libuv
    local started = vim.uv.spawn("sh", {
      args = args,
      cwd = "/", -- the killer's own directory may be deleted already
      stdio = { pipe, nil, nil },
      detached = true,
    }, function()
      if proc and not proc:is_closing() then
        proc:close()
      end
    end)
    return started
  end)
  if not ok or not handle then
    pipe:close()
    return
  end
  proc = handle
  local watch = { pipe = pipe, left = #watched }
  for _, h in ipairs(watched) do
    watches[h] = watch
  end
end

---The root of `h` is killed: when it was the last one of its watchdog, the watchdog is told and ends.
---@param h Testing.Child.Handle
local function unwatch(h)
  local watch = watches[h]
  if not watch then
    return
  end
  watches[h] = nil
  watch.left = watch.left - 1
  if watch.left == 0 and not watch.pipe:is_closing() then
    -- libuv writes at once when nothing is queued, so the line is out although the editor may be quitting
    pcall(watch.pipe.write, watch.pipe, "done\n")
    watch.pipe:close()
  end
end

---POSIX: freeze the root of `h` (SIGSTOP) and remember it until `thaw` (see `frozen`). The first frozen root hooks the
---reaper and puts a wrapper in front of `os.exit` that kills the frozen roots first.
---@param h Testing.Child.Handle
local function freeze(h)
  frozen[h.pid] = h
  hook_leave()
  if exit_before_freeze == nil then
    local real = os.exit
    exit_before_freeze = real
    exit_wrapper = function(...)
      reap_frozen()
      return real(...)
    end
    rawset(os, "exit", exit_wrapper)
  end
  pcall(vim.uv.kill, h.pid, "sigstop")
end

---The root of `h` is killed (or the kill gave up): forget it; the last one takes the `os.exit` wrapper out again.
---@param h Testing.Child.Handle
local function thaw(h)
  unwatch(h)
  if frozen[h.pid] == h then
    frozen[h.pid] = nil
  end
  if next(frozen) == nil and exit_before_freeze ~= nil then
    if os.exit == exit_wrapper then
      rawset(os, "exit", exit_before_freeze)
    end
    exit_before_freeze, exit_wrapper = nil, nil
    unhook_leave()
  end
end

---How long after the PROCESS ended the pipes are still read (ms). A spec that left a grandchild
---behind (a language server, a `start /b` helper) leaves it holding the inherited ends of the pipes:
---waiting for end-of-file would wait for that orphan, not for the child.
M.DRAIN_MS = 200

---@class Testing.Child.SpawnOpts
---@field on_stdout? fun(data: string) RPC mode: stdout is a binary stream handed to this function (called in a libuv callback, fast context: no `vim.api`), stdin is a pipe (`h.stdin`) instead of the null device, and stdout is not buffered.

---How a message names the child of a plan: its spec file, else what it is.
---@param plan Testing.Child.Plan
---@return string
function M.label_of(plan)
  local job = type(plan.job) == "table" and plan.job or {} --[[@as table]]
  local rel = type(job.entry) == "table" and job.entry.rel or nil
  if type(rel) ~= "string" then
    return ("%s (%s)"):format(
      plan.label or "an RPC editor",
      vim.fs.basename(tostring(plan.sandbox))
    )
  end
  return job.kind == "list" and rel .. " (its listing)" or rel
end

---Start a prepared child. The child is finished when its PROCESS has exited (plus a short drain of
---what is still in the pipes), never when the pipes reach end-of-file (`vim.system` waits for that,
---which an orphan can delay for ever).
---@param plan Testing.Child.Plan
---@param on_exit fun(h: Testing.Child.Handle) Called ON THE MAIN LOOP (scheduled) when the process ended.
---@param popts? Testing.Child.SpawnOpts
---@return Testing.Child.Handle|nil handle
---@return string|nil err
function M.spawn(plan, on_exit, popts)
  popts = popts or {}
  local uv = vim.uv
  ---@diagnostic disable-next-line: missing-fields
  local h = {
    plan = plan,
    pid = 0,
    started_ms = uv.hrtime() / 1e6,
    exited = false,
    out = M.new_buffer(),
    stdout = M.new_buffer(),
    err = M.new_buffer(),
  } --[[@as Testing.Child.Handle]]

  local out_pipe, err_pipe = uv.new_pipe(false), uv.new_pipe(false)
  local in_pipe = popts.on_stdout and uv.new_pipe(false) or nil
  h.stdin = in_pipe
  local function close_pipes()
    if in_pipe then
      in_pipe:close()
    end
    if out_pipe then
      out_pipe:close()
    end
    if err_pipe then
      err_pipe:close()
    end
  end
  if not out_pipe or not err_pipe or (popts.on_stdout and not in_pipe) then
    close_pipes()
    return nil, "cannot create the pipes of the child"
  end
  local env = {}
  -- `--linked-tmp`: the child owes a proof that its temp folder goes through the link (nil otherwise)
  local owed, oerr = linked_tmp.expect(plan.env, M.label_of(plan))
  if oerr then
    close_pipes()
    return nil, oerr
  end
  for name, value in pairs(plan.env) do
    if not (owed and name == linked_tmp.ENV_CHILD) then
      env[#env + 1] = name .. "=" .. value
    end
  end
  if owed then
    env[#env + 1] = linked_tmp.ENV_CHILD .. "=" .. owed
  end
  table.sort(env)
  local args = vim.list_slice(plan.argv, 2)

  local finished = false
  local timer
  local eof = 0
  local function close(handle)
    if handle and not handle:is_closing() then
      handle:close()
    end
  end
  ---Runs once: the pipes are closed (the orphan's writes now fail, they do not block it), the handle
  ---is `exited` and the owner is told on the main loop.
  local function finish()
    if finished then
      return
    end
    finished = true
    close(timer)
    close(out_pipe)
    close(err_pipe)
    close(in_pipe)
    h.exited = true
    if h.ended then
      live[h.pid] = nil
    end
    vim.schedule(function()
      unsettled[h] = nil
      on_exit(h)
      unhook_leave()
    end)
  end
  h.finish = finish

  ---@diagnostic disable-next-line: missing-fields -- uid/gid/verbatim are optional in libuv; the type stub lists them as required
  local handle, pid = uv.spawn(plan.argv[1], {
    args = args,
    cwd = plan.cwd,
    env = env,
    stdio = { in_pipe, out_pipe, err_pipe },
    detached = plan.detached,
    hide = true,
  }, function(code, signal)
    h.ended = true
    h.exit = { code = code, signal = signal }
    live[h.pid] = nil
    close(h.uv_handle)
    if not is_windows then
      -- what the child left in its process group (the group outlives its leader)
      pcall(uv.kill, -h.pid, "sigkill")
    end
    if eof >= 2 then
      finish()
      return
    end
    timer = uv.new_timer()
    if timer then
      timer:start(M.DRAIN_MS, 0, finish)
    else
      finish()
    end
  end)
  if not handle then
    close(out_pipe)
    close(err_pipe)
    close(in_pipe)
    if owed then
      linked_tmp.drop(plan.env, owed)
    end
    return nil, ("cannot start %s: %s"):format(tostring(plan.argv[1]), tostring(pid))
  end
  h.uv_handle = handle
  h.pid = pid
  h.owed = owed
  ---A spec that runs in this editor beside the child can close handles that are not its own (`uv.walk` over every
  ---process, to tidy up). The callback above then never comes, and the run waited for a child that had long ended
  ---until its file deadline (nvim-config's sheets_spec.lua: done after 280 s, a timeout after 1800 s, 2026-12-08 to
  ---2026-12-19). Asked in every round of the supervisor: once the handle is closed without an exit, the process itself
  ---is asked. True the first time the handle is found closed.
  h.check_lost = function()
    if finished then
      return false
    end
    if h.exit and h.exit.lost then
      if eof >= 2 or uv.hrtime() / 1e6 - h.lost_ms >= M.DRAIN_MS then
        finish()
      end
      return false
    end
    if h.ended then
      return false
    end
    -- (a handle that is closed for good may refuse the question: closed as well)
    local asked, closing = pcall(handle.is_closing, handle)
    if asked and not closing then
      return false
    end
    local first = not h.handle_lost
    h.handle_lost = true
    local gone, code, signal = M.gone(h.pid --[[@as integer]])
    if gone then
      h.ended = true
      h.exit = { code = code, signal = signal, lost = true }
      h.lost_ms = uv.hrtime() / 1e6
      live[h.pid] = nil
      if not is_windows then
        pcall(uv.kill, -h.pid, "sigkill")
      end
    end
    return first
  end
  spawned = spawned + 1
  h.seq = spawned
  unsettled[h] = true
  live[h.pid] = h
  hook_leave()

  ---@param pipe uv.uv_pipe_t
  ---@param sinks Testing.Child.Buffer[]
  ---@param stream? fun(data: string)
  local function read(pipe, sinks, stream)
    pipe:read_start(function(_, data)
      if data then
        if stream then
          h.spoke = true
          stream(data)
        end
        for _, sink in ipairs(sinks) do
          M.keep(sink, data)
        end
      else
        eof = eof + 1
        if not pipe:is_closing() then
          pipe:read_stop()
        end
        if h.ended and eof >= 2 then
          finish() -- everything the child wrote has arrived: no need to wait out the drain
        end
      end
    end)
  end
  if popts.on_stdout then
    read(out_pipe, {}, popts.on_stdout)
  else
    read(out_pipe, { h.out, h.stdout })
  end
  read(err_pipe, { h.err, h.out })
  return h, nil
end

---Give up on a child whose process did not end after the kill: it is reported as ended (its exit
---is unknown) so that one stubborn process can never keep a run waiting.
---@param h Testing.Child.Handle
function M.abandon(h)
  if h.exited then
    return
  end
  h.abandoned = true
  h.exit = h.exit or {}
  if h.finish then
    h.finish()
  else
    h.exited = true
  end
end

---The command that prints one `<pid> <ppid> <created>` line for every process (`created`: milliseconds since the epoch,
---Windows only). Constant argv, no shell, no user text. Windows has no `ps`: one PowerShell call (about a second,
---`wmic` is gone from current Windows), used on the timeout path only.
---@return string[]
local function process_table_argv()
  if M.platform.windows then
    return {
      "powershell.exe",
      "-NoProfile",
      "-NonInteractive",
      "-NoLogo",
      "-Command",
      "Get-CimInstance -ClassName Win32_Process -Property ProcessId,ParentProcessId,CreationDate"
        .. " | ForEach-Object { '{0} {1} {2}' -f $_.ProcessId,$_.ParentProcessId,"
        .. "$(if ($_.CreationDate) { ([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds() } else { 0 }) }",
    }
  end
  return { "ps", "-A", "-o", "pid=", "-o", "ppid=" }
end

---@class Testing.Child.Proc
---@field ppid integer
---@field created integer Creation time (milliseconds since the epoch); 0 when the table does not say (POSIX).

---@alias Testing.Child.Exec fun(argv: string[], ms: integer, cb: fun(res: table|nil))

---Synchronous execution: waits for the answer (`nil` when the command could not run or did not answer in time).
---@type Testing.Child.Exec
local function exec_sync(argv, ms, cb)
  local ok, res = pcall(function()
    return vim.system(require("testing.start_argv")(argv), { text = true }):wait(ms)
  end)
  cb(ok and type(res) == "table" and res or nil)
end

---Asynchronous execution: returns at once, `cb` runs on the main loop (scheduled) with the answer.
---@type Testing.Child.Exec
local function exec_async(argv, ms, cb)
  local started = pcall(unguarded, function()
    return vim.system(
      require("testing.start_argv")(argv),
      { text = true, timeout = ms },
      function(res)
        vim.schedule(function()
          cb(res)
        end)
      end
    )
  end)
  if not started then
    vim.schedule(function()
      cb(nil)
    end)
  end
end

---The process table: pid -> parent and creation time, through `exec`. `cb(nil)` when it cannot be read.
---@param exec Testing.Child.Exec
---@param cb fun(procs: table<integer, Testing.Child.Proc>|nil)
local function read_table(exec, cb)
  exec(process_table_argv(), M.platform.windows and 8000 or 3000, function(res)
    if type(res) ~= "table" or res.code ~= 0 or type(res.stdout) ~= "string" then
      return cb(nil)
    end
    local procs = {}
    for line in res.stdout:gmatch("[^\r\n]+") do
      local p, pp, created = line:match("^%s*(%d+)%s+(%d+)%s*(%d*)%s*$")
      if p and pp then
        procs[tonumber(p)] = { ppid = tonumber(pp) or 0, created = tonumber(created) or 0 }
      end
    end
    cb(procs)
  end)
end

---Everything below `pid` in a process table (children, grandchildren, ...) whatever the process group.
---The parent id of a process can name a process that has ended and whose number went to a new one, so an edge counts
---only when the child is not older than its parent (where both creation times are known).
---@param procs table<integer, Testing.Child.Proc>
---@param pid integer
---@return { pid: integer, created: integer }[]
local function below_of(procs, pid)
  local kids = {}
  for p, e in pairs(procs) do
    local list = kids[e.ppid] or {}
    kids[e.ppid] = list
    list[#list + 1] = p
  end
  for _, list in pairs(kids) do
    table.sort(list)
  end
  local out, queue, seen = {}, { pid }, { [pid] = true }
  while #queue > 0 do
    local cur = table.remove(queue)
    local born = procs[cur] and procs[cur].created or 0
    for _, k in ipairs(kids[cur] or {}) do
      local created = procs[k].created
      if not seen[k] and (born == 0 or created == 0 or created >= born) then
        seen[k] = true
        out[#out + 1] = { pid = k, created = created }
        queue[#queue + 1] = k
      end
    end
  end
  return out
end

---@param h Testing.Child.Handle
local function root_kill(h)
  if h.uv_handle and not h.uv_handle:is_closing() then
    pcall(vim.uv.process_kill, h.uv_handle, 9)
  end
end

---POSIX: kill a root this kill froze. A handle without a libuv handle (a process that is not our child, such as the
---app of a sheet) is killed by its number: it is stopped, so it cannot have ended and given the number away.
---@param h Testing.Child.Handle
local function frozen_root_kill(h)
  if h.uv_handle then
    return root_kill(h)
  end
  if not h.ended then
    pcall(vim.uv.kill, h.pid, "sigkill")
  end
end

---The kill of the trees of `hs` (handles whose tree is to be taken now), ONE process table for all of them.
---`exec` and `pause` decide whether it waits (the sync path: the editor is quitting, or the caller needs the result)
---or goes on in callbacks (the supervisor of a run must not stand still for the seconds a Windows snapshot takes).
---  POSIX: every root is frozen (SIGSTOP) so it cannot start anything while the table is read, then each tree gets
---  SIGKILL (the group, and every descendant that is in a group of its own).
---  Windows: the table is read first (a descendant whose parent dies with the root would be invisible to `/T`), ONE
---  `taskkill /T` takes the trees. What `/T` could not reach is still there: a process that has ended is not looked
---  at again, a number is handed out again soon after its process ended, so a survivor is ended only when a fresh
---  table names the same process (same creation time), and all of them in ONE call.
---@param hs Testing.Child.Handle[]
---@param exec Testing.Child.Exec
---@param pause fun(ms: integer, cb: fun())
---@param done fun()
local function kill_trees(hs, exec, pause, done)
  if M.platform.windows then
    local winproc = M.winproc
    if winproc == nil then
      winproc = require("testing.child.winproc").load()
    end
    if winproc then
      local roots = {}
      for _, h in ipairs(hs) do
        -- only a root whose libuv handle is still open: that handle keeps its number from going to another process.
        -- A root that ended in the meantime (an asynchronous kill runs a tick later) is not looked up by its number.
        if not h.ended and h.uv_handle and not h.uv_handle:is_closing() then
          roots[#roots + 1] = {
            pid = h.pid,
            kill = function()
              if not h.uv_handle:is_closing() then
                local ok, r = pcall(vim.uv.process_kill, h.uv_handle, 9)
                return ok and r == 0
              end
              return false
            end,
          }
        end
      end
      if require("testing.child.winproc").kill_trees(winproc, roots) then
        return done()
      end
      -- a process table could not be read natively: nothing was touched, the slow way below takes the living trees
    end
    read_table(exec, function(procs)
      local below = {}
      for _, h in ipairs(hs) do
        below[h] = procs and below_of(procs, h.pid) or {}
      end
      local argv = { "taskkill" }
      for _, h in ipairs(hs) do
        argv[#argv + 1] = "/PID"
        argv[#argv + 1] = tostring(h.pid)
      end
      argv[#argv + 1] = "/T"
      argv[#argv + 1] = "/F"
      exec(argv, 5000, function(res)
        if type(res) ~= "table" or res.code ~= 0 then
          -- access denied, no such process, a timeout: do not wait for a later call
          for _, h in ipairs(hs) do
            root_kill(h)
          end
        end
        local left = {}
        for _, h in ipairs(hs) do
          for _, d in ipairs(below[h]) do
            if M.alive(d.pid) then
              left[#left + 1] = d
            end
          end
        end
        if #left == 0 then
          return done()
        end
        -- (a process that /T ended can read as alive for a few milliseconds more)
        pause(50, function()
          left = vim.tbl_filter(function(d)
            return M.alive(d.pid)
          end, left)
          if #left == 0 then
            return done()
          end
          read_table(exec, function(now)
            local kill_argv = { "taskkill", "/F" }
            for _, d in ipairs(left) do
              local cur = now and now[d.pid]
              if cur and cur.created == d.created then
                kill_argv[#kill_argv + 1] = "/PID"
                kill_argv[#kill_argv + 1] = tostring(d.pid)
              end
            end
            if #kill_argv > 2 then
              return exec(kill_argv, 5000, function()
                done()
              end)
            end
            done()
          end)
        end)
      end)
    end)
    return
  end
  if M.platform.watchdog then
    watch_frozen(hs)
  end
  for _, h in ipairs(hs) do
    freeze(h)
  end
  read_table(exec, function(procs)
    for _, h in ipairs(hs) do
      ---@type { pid: integer, created: integer }[]
      local below = procs and below_of(procs, h.pid) or {}
      pcall(vim.uv.kill, -h.pid, "sigkill")
      for _, d in ipairs(below) do
        pcall(vim.uv.kill, d.pid, "sigkill")
      end
      frozen_root_kill(h)
      thaw(h)
    end
    done()
  end)
end

---Book the kill request of a handle. Returns whether the tree has to be taken now: false when the handle has ended
---(an abandoned one is not: it can still be killed when the editor quits) or, on Windows, when this is not the first
---request (the tree is gone; only the root is killed again).
---@param h Testing.Child.Handle
---@return boolean full
local function book(h)
  if h.ended then
    return false
  end
  -- a request that `kill_tree_async` booked but has not carried out yet (`kill_pending`) is still the first one: if the
  -- editor quits now, its callbacks never run, and the waiting kill has to take the tree
  local first = h.kill_requested_ms == nil or h.kill_pending == true
  if h.owed and h.kill_requested_ms == nil then
    local st = h.plan.fragment and vim.uv.fs_stat(h.plan.fragment)
    linked_tmp.killed(h.plan.env, h.owed, {
      up = h.spoke == true or (st ~= nil and st.size > 0),
      file = h.plan.fragment ~= nil,
    })
  end
  h.kill_requested_ms = h.kill_requested_ms or (vim.uv.hrtime() / 1e6)
  if M.platform.windows and not first then
    root_kill(h)
    return false
  end
  return true
end

---Kill the process trees of `hs` and wait: ONE process table for all of them. For the paths that cannot go on
---without the result (the editor quitting, a pool shut down). Idempotent; never raises. The processes this starts
---(`powershell` for the process table, `taskkill`) are the driver's, not the spec's: when a guard is installed (a
---spec that drives an RPC child inside a guarded case) they run outside it.
---@param hs Testing.Child.Handle[]
function M.kill_trees(hs)
  unguarded(function()
    local full = {}
    for _, h in ipairs(hs) do
      if book(h) then
        full[#full + 1] = h
      end
    end
    if #full == 0 then
      return
    end
    kill_trees(full, exec_sync, function(ms, cb)
      vim.wait(ms)
      cb()
    end, function() end)
  end)
end

---Kill the process tree of a child and wait (see the module header). Idempotent; never raises.
---@param h Testing.Child.Handle
function M.kill_tree(h)
  M.kill_trees({ h })
end

---@type Testing.Child.Handle[]
local queued = {}
local flushing = false

local function flush()
  local batch = queued
  queued = {}
  local finished = false
  local function finish()
    if finished then
      return
    end
    finished = true
    for _, h in ipairs(batch) do
      h.kill_pending = nil
    end
    if #queued > 0 then
      return flush()
    end
    flushing = false
  end
  -- an error in any step must neither leave the queue stuck (no later kill would ever run) nor leave a frozen root
  -- (POSIX: SIGSTOP was sent): the roots are killed directly and the queue goes on
  local function fail()
    for _, h in ipairs(batch) do
      if frozen[h.pid] == h then
        frozen_root_kill(h)
        thaw(h)
      else
        root_kill(h)
      end
    end
    finish()
  end
  ---@param cb function
  ---@return function
  local function guarded(cb)
    return function(...)
      local ok = pcall(cb, ...)
      if not ok then
        fail()
      end
    end
  end
  local ok = pcall(kill_trees, batch, function(argv, ms, cb)
    exec_async(argv, ms, guarded(cb))
  end, function(ms, cb)
    vim.defer_fn(guarded(cb), ms)
  end, finish)
  if not ok then
    fail()
  end
end

---Kill the process tree of a child WITHOUT waiting: the request is booked at once (`kill_requested_ms`), the table
---and the kills go on in callbacks, and every request of the same tick (or made while a kill is going on) shares ONE
---process table. For the supervisor of a run, which must keep watching the other children meanwhile. Idempotent;
---never raises. The editor quitting needs `kill_tree` / `kill_trees`: callbacks do not run then.
---@param h Testing.Child.Handle
function M.kill_tree_async(h)
  if h.kill_pending then
    -- the tree is being taken: the root once more is all a repeated request adds
    if not h.ended then
      root_kill(h)
    end
    return
  end
  if not book(h) then
    return
  end
  h.kill_pending = true
  for _, q in ipairs(queued) do
    if q == h then
      return
    end
  end
  queued[#queued + 1] = h
  if not flushing then
    flushing = true
    vim.schedule(flush)
  end
end

---Does a process exist? (`kill(pid, 0)`: no signal is sent.)
---@param pid integer
---@return boolean
function M.alive(pid)
  local r, _, name = vim.uv.kill(pid, 0)
  return r == 0 or name == "EPERM"
end

---`waitpid(pid, status, WNOHANG)`, or nil without FFI. Under a name of its own (`asm`): another plugin may have declared
---the function with other types.
---@return (fun(pid: integer): integer, integer)|nil
local function posix_wait()
  local has_ffi, ffi = pcall(require, "ffi")
  if not has_ffi then
    return nil
  end
  -- (a second load declares it again: that raises and is fine, the first one stands)
  pcall(ffi.cdef, 'int testing_child_waitpid(int pid, int *status, int options) asm("waitpid");')
  local found, waitpid = pcall(function()
    return ffi.C.testing_child_waitpid
  end)
  if not found then
    return nil
  end
  return function(pid)
    local status = ffi.new("int[1]")
    return waitpid(pid, status, 1), status[0]
  end
end

---Has a child of this editor ended that libuv no longer watches (its handle was closed)? On POSIX nobody else collects
---it, and an ended child that nobody collected still answers `kill(pid, 0)`: it is collected here, which gives its exit
---status too. Windows says only that it is gone. Never for a child whose handle is open: that one is libuv's.
---@param pid integer
---@return boolean gone
---@return integer|nil code nil when nobody can say.
---@return integer|nil signal
function M.gone(pid)
  local wait = not is_windows and posix_wait() or nil
  if not wait then
    return not M.alive(pid)
  end
  local r, status = wait(pid)
  if r == 0 then
    return false
  elseif r ~= pid then
    return true -- no child of this process any more: somebody else collected it
  end
  local signal = bit.band(status, 0x7f)
  return true, signal == 0 and bit.band(bit.rshift(status, 8), 0xff) or 0, signal
end

---Names of signals worth naming in a crash message.
local SIGNALS = {
  [1] = "SIGHUP",
  [2] = "SIGINT",
  [3] = "SIGQUIT",
  [4] = "SIGILL",
  [6] = "SIGABRT",
  [7] = "SIGBUS",
  [8] = "SIGFPE",
  [9] = "SIGKILL",
  [11] = "SIGSEGV",
  [13] = "SIGPIPE",
  [15] = "SIGTERM",
}

---Describe how a process ended, for a crash message.
---@param exit { code?: integer, signal?: integer, lost?: boolean }
---@return string
function M.describe_exit(exit)
  if exit.lost and not exit.code then
    return "exit code unknown (its process handle was closed by somebody else)"
  end
  local parts = { ("exit code %d"):format(exit.code or -1) }
  if exit.signal and exit.signal ~= 0 then
    parts[#parts + 1] = ("signal %d (%s)"):format(exit.signal, SIGNALS[exit.signal] or "?")
  elseif exit.code and exit.code >= 128 and exit.code < 160 and not is_windows then
    parts[#parts + 1] = ("= 128 + signal %d (%s)"):format(
      exit.code - 128,
      SIGNALS[exit.code - 128] or "?"
    )
  elseif exit.code and exit.code >= 0xC0000000 then
    parts[#parts + 1] = ("= NTSTATUS 0x%08X"):format(exit.code)
  end
  return table.concat(parts, ", ")
end

return M
