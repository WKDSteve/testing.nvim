---@module 'testing.queue'
-- @cache-allow env
-- (`from_env` takes the environment as an argument and is tested with a fake one; the token in `$TESTING_HEAVY_RUN` is
-- the runner's own state and changes nothing a spec sees)
---@brief One heavy run at a time per machine and user: a full suite, `testing ci` with its suite step, `ci commit`.
---@description
--- Two heavy runs at once (two sessions, a review and a fleet roll) make load-sensitive specs time out and cost reruns.
--- The queue is a lock file in the user's state directory (`<state>/testing/heavy-run-<user>.lock`, `M.state_home`):
--- `$XDG_STATE_HOME` (set per machine by `setup-claude-code.ps1`), else `~/.local/state`; never the temp directory (two
--- `TEMP` values were two queues: on 2026-12-13 the sessions ran with `TEMP=D:\testing-tmp` beside runs with the
--- default one), never `%LOCALAPPDATA%` (the Claude app moves new files of its sessions there into a folder of its
--- own), never the throwaway state of `scripts/test.sh` (`$TESTING_THROWAWAY_STATE`). Made exclusively
--- (`lib.nvim.fs.create_exclusive`), holding the pid of its holder, a token, the start time and what runs. A second
--- heavy run waits and says once what it waits for; a lock whose pid is gone is taken over. A live lock at the old place
--- (`<tmp>/testing/`, a run of an older version) still holds its slot; it is only read, never removed.
---
--- Fair: a run that has to wait leaves a ticket in `<lock name>.waiting/` (the time it began to wait, its pid). A free
--- slot goes to the oldest ticket whose process is alive; a run with older live tickets ahead of it does not take a
--- slot, even when it looks first (every waiter looks every `POLL_MS`, so without the tickets whoever came first took
--- it, and a run waited an hour behind later ones). Tickets of processes that are gone are removed by whoever sees them.
---
--- Re-entrant: the holder puts its token into `$TESTING_HEAVY_RUN`, so its children (`ci commit` starts `testing ci` on
--- the commit and on the base) are part of its run and never wait for it; inside one process a counter does the same.
---
--- Only the command-line entry (`scripts/testing.lua`) arms the queue (`services.queue`, from `M.from_env`): a spec or an
--- editor that calls `cli.main` as a library never waits for another session's run. A suite run sets
--- `$TESTING_QUEUE=off` for the processes it starts, so a spec that starts `scripts/testing.lua` itself does not queue
--- either. `TESTING_QUEUE=off` turns it off by hand, `TESTING_QUEUE_FILE` names another lock file (specs).
---
--- Light runs never queue: a selected suite (`--file`, `--affected`, ...), a profile without a suite step (the `fast`
--- run of the pre-push hook), `--watch`. `ci commit --quick` queues in a lane of its own (`M.lane`): it waits for
--- another quick run, never behind a full one.

local testing_paths = require("testing.paths")
local create_exclusive = require("lib.nvim.fs.create_exclusive")
local proc_start = require("testing.proc_start")

local uv = vim.uv or vim.loop

local M = {}

---The variable that carries the holder's token to its children.
M.TOKEN_ENV = "TESTING_HEAVY_RUN"
---`off` turns the queue off.
M.OFF_ENV = "TESTING_QUEUE"
---Another lock file (specs).
M.FILE_ENV = "TESTING_QUEUE_FILE"
---How many heavy runs may go at the same time (`1` to `16`).
M.SLOTS_ENV = "TESTING_QUEUE_SLOTS"
---The slots without `$TESTING_QUEUE_SLOTS`.
M.DEFAULT_SLOTS = 1
---How often a waiting run looks again.
M.POLL_MS = 2000
---How long a run waits at most (then it gives up, exit 3).
M.MAX_WAIT_MS = 4 * 60 * 60 * 1000
---How long a run may hold a slot before the runs waiting for it take the slot over (the holder is not ended, it runs
---on beside them). A fleet run held the one slot from 21:31 to after midnight on 2026-11-28 while every `ci commit`
---of every session waited, until somebody ended it by hand.
M.MAX_HOLD_S = 2 * 60 * 60
---`$TESTING_QUEUE_MAX_HOLD`: another limit in seconds (`0` or `off`: no limit).
M.MAX_HOLD_ENV = "TESTING_QUEUE_MAX_HOLD"
---How long a holder may do nothing before the runs waiting for it take its slot over (the holder is not ended): no
---live child process and its CPU time grew by less than `IDLE_CPU_S` (decided by Stefan 2026-12-13: pid 21424, a
---`ci commit --quick`, held the quick lane for over 75 min with no child and 1 s of CPU). A real heavy run has
---children (the suite, git, nvim) or burns CPU; on this machine `ci commit --quick` takes up to 64 min.
M.IDLE_S = 10 * 60
---CPU seconds a holder may use within `IDLE_S` and still count as doing nothing. Not a limit of its own but how "no
---CPU growth" is read: at exactly 0 the takeover would never fire, since a process that only waits wakes now and then
---(pid 21424 used 1 s of CPU in 75 min). Real runs are kept safe by the other condition, a live child process.
M.IDLE_CPU_S = 1
---How often a waiting run says again what it waits for (the holder's time and, when it said so, what it is at).
M.REMIND_MS = 10 * 60 * 1000
---Seconds since the epoch, for `started` in the lock (replaced by specs).
M.time = os.time
---Milliseconds since the epoch: the order of the waiting tickets across processes (replaced by specs).
---@return integer
function M.clock_ms()
  local sec, usec = uv.gettimeofday()
  return sec * 1000 + math.floor(usec / 1000)
end
---The lane of the jobs of a CI service (`$CI=true`).
M.CI_LANE = "ci"
---A ticket that cannot be read as one is removed after this long (one being written is not).
M.GARBAGE_TICKET_S = 60
---A lock that cannot be read as one holds its slot this long (seconds since its last write): a run creates the file
---before it writes into it, so a waiter may read it empty or half.
M.UNREADABLE_LOCK_S = 10
---How long a refused create of the lock that is not "it exists" is asked again before the run goes on without the
---queue: on Windows a lock whose delete is still pending refuses the next create (EPERM) for a moment.
M.CREATE_GRACE_MS = 2000
---Pause between those attempts.
M.CREATE_RETRY_MS = 50

---@class Testing.Queue
---@field path string The lock file of the first slot (slot n: `<name>-<n>.lock` beside it).
---@field legacy? string The lock file of the old place (`M.legacy_path`): read only, a live holder there holds its slot.
---@field token? string `$TESTING_HEAVY_RUN`: this process is a child of the holder.
---@field off boolean
---@field slots? integer How many heavy runs at the same time (default `M.DEFAULT_SLOTS`).
---@field idle_s? integer|false Seconds a holder without a child and without CPU keeps its slot (default `M.IDLE_S`,
---false: no limit).
---@field max_hold_s? integer|false Seconds a holder keeps its slot before waiters take it over (default
---`M.MAX_HOLD_S`, false: no limit).

---@class Testing.Queue.Handle
---@field noop? boolean Nothing was taken (off, a child of the holder, no lock file possible).
---@field held? { token: string, path: string, depth: integer, env_before?: string }
---@field waited_s? number How long this call waited for a slot (seconds).

---@class Testing.Queue.AcquireOpts
---@field max_wait_ms? integer
---@field poll_ms? integer
---@field now? fun(): integer The clock in milliseconds; replaced by specs.
---@field sleep? fun(ms: integer) How a waiting run sleeps; replaced by specs.
---@field meta? table What the run is (`repo`, `sha`, `base`, `profile`): kept in its lock and ticket, so another run
---can see it (`M.others`). Plain values only.
---@field priority? fun(pid: integer): integer|nil The CPU priority of a holder (libuv); replaced by specs.
---@field remind_ms? integer How often a waiting run says again what it waits for (default `M.REMIND_MS`).
---@field give_up? fun(): string|nil Asked at every look while the run waits: a string ends the wait (the run is
---overtaken: `acquire` answers `nil`, that reason and `true`); never asked once the run has its turn.

---@type { token: string, path: string, depth: integer, env_before?: string }|nil
local held = nil

---`scripts/test.sh` names its throwaway `$XDG_STATE_HOME` here: the queue never lives there.
M.THROWAWAY_ENV = "TESTING_THROWAWAY_STATE"

---@return string
local function user_name()
  local ok, pw = pcall(uv.os_get_passwd)
  local user = ok and type(pw) == "table" and pw.username
    or os.getenv("USERNAME")
    or os.getenv("USER")
    or "user"
  return (tostring(user):gsub("[^%w_.%-]", "_"))
end

---@param path string|nil
---@return string|nil
local function norm(path)
  if not path or path == "" then
    return nil
  end
  return (testing_paths.norm(path):gsub("/+$", ""))
end

---Is `path` at or below `dir`? (Case ignored: the places are Windows ones.)
---@param path string
---@param dir string|nil
---@return boolean
local function below(path, dir)
  dir = norm(dir)
  if not dir then
    return false
  end
  local p, d = path:lower(), dir:lower()
  return p == d or p:sub(1, #d + 1) == d .. "/"
end

---The state directory the queue lives in: the first of the parent's `$XDG_STATE_HOME` of a sandbox
---(`$TESTING_OUTER_XDG_STATE_HOME`), `$XDG_STATE_HOME` and `~/.local/state` that is neither the throwaway of
---`scripts/test.sh` (`$TESTING_THROWAWAY_STATE`), nor below a temp directory (the `scripts/test.sh` of every fleet
---repository points `$XDG_STATE_HOME` at a `mktemp -d` folder, most of them without the marker), nor below
---`%LOCALAPPDATA%`; the temp directory only when there is none.
---@param getenv? fun(name: string): string|nil
---@param home? string The home directory (default `uv.os_homedir()`).
---@return string
function M.state_home(getenv, home)
  getenv = getenv or os.getenv
  home = home or uv.os_homedir()
  local avoid = {
    getenv(M.THROWAWAY_ENV),
    getenv("LOCALAPPDATA"),
    getenv("TEMP"),
    getenv("TMP"),
    getenv("TMPDIR"),
    uv.os_tmpdir(),
    "/tmp",
  }
  ---@param cand string
  local function avoided(cand)
    for i = 1, 7 do
      if below(cand, avoid[i]) then
        return true
      end
    end
    return false
  end
  -- (a list with holes: `ipairs` would stop at the first unset one)
  local cands = {
    norm(getenv("TESTING_OUTER_XDG_STATE_HOME")),
    norm(getenv("XDG_STATE_HOME")),
    home and norm(home .. "/.local/state") or nil,
  }
  for i = 1, 3 do
    local cand = cands[i]
    if cand and not avoided(cand) then
      return cand
    end
  end
  return norm(uv.os_tmpdir() --[[@as string]]) --[[@as string]]
end

---The default lock file.
---@param getenv? fun(name: string): string|nil
---@return string
function M.default_path(getenv)
  return M.state_home(getenv) .. "/testing/heavy-run-" .. user_name() .. ".lock"
end

---The lock file of the old place (the temp directory, up to 2026-12): a run of an older version holds its slot there.
---@return string
function M.legacy_path()
  return norm(uv.os_tmpdir() --[[@as string]]) .. "/testing/heavy-run-" .. user_name() .. ".lock"
end

---The queue of the command-line entry.
---@param getenv? fun(name: string): string|nil
---@return Testing.Queue
function M.from_env(getenv)
  getenv = getenv or os.getenv
  local file = getenv(M.FILE_ENV)
  local token = getenv(M.TOKEN_ENV)
  local slots = tonumber(getenv(M.SLOTS_ENV) or "")
  if not slots or slots ~= math.floor(slots) or slots < 1 or slots > 16 then
    slots = M.DEFAULT_SLOTS
  end
  local hold_raw = getenv(M.MAX_HOLD_ENV)
  local hold_n = tonumber(hold_raw or "")
  ---@type integer|false
  local max_hold = M.MAX_HOLD_S
  if hold_raw == "0" or hold_raw == "off" then
    max_hold = false
  elseif hold_n and hold_n > 0 then
    max_hold = math.floor(hold_n)
  end
  local explicit = file and file ~= ""
  local path = explicit and file or M.default_path(getenv)
  local legacy = not explicit and M.legacy_path() or nil
  local q = {
    path = path,
    legacy = legacy ~= path and legacy or nil,
    token = (token and token ~= "") and token or nil,
    off = getenv(M.OFF_ENV) == "off",
    slots = slots,
    max_hold_s = max_hold,
  }
  -- a job of a CI service (a self-hosted runner shares the machine with the local runs) has a lane of its own: it
  -- waits for another CI job, never behind a local `ci commit` for up to the job limit (an explicit file stays)
  if getenv("CI") == "true" and not (file and file ~= "") then
    q = M.lane(q, M.CI_LANE) --[[@as Testing.Queue]]
  end
  return q
end

---The queue of a lane of its own beside `q`: the same rules (slots, fairness, the token of a holder), another lock
---file (`<name>-<lane>.lock`). `ci commit --quick` runs in the lane `quick`: a quick run waits for another quick run,
---never behind a full one (measured 2026-11-12 to 11-20: 75.6 of 98 hours of waiting were quick runs behind full ones),
---and at most one full and one quick run go at the same time. `nil` stays `nil` (a library call has no queue).
---@param q Testing.Queue|nil
---@param lane string Letters, digits and `-` only.
---@return Testing.Queue|nil
function M.lane(q, lane)
  if q == nil then
    return nil
  end
  assert(type(lane) == "string" and lane:match("^[%w%-]+$"), "queue.lane: a plain name")
  local copy = vim.deepcopy(q)
  copy.path = (q.path:gsub("%.lock$", "")) .. "-" .. lane .. ".lock"
  copy.legacy = q.legacy and ((q.legacy:gsub("%.lock$", "")) .. "-" .. lane .. ".lock") or nil
  return copy
end

---The lock file of slot `n` (slot 1 is `path` itself).
---@param path string
---@param n integer
---@return string
function M.slot_path(path, n)
  if n == 1 then
    return path
  end
  return (path:gsub("%.lock$", "")) .. "-" .. n .. ".lock"
end

---Is the process that wrote a lock or ticket at `since` still alive? (A process of another user answers EPERM: alive.)
---A process with that pid that started after `since` is another one: the pid went to it after the writer ended
---(`testing.proc_start`; a dead run's ticket held the queue for 95 min on 2026-12-13, its pid had become
---`RuntimeBroker.exe`). Without `since`, or where the start time cannot be read, only the pid counts.
---@param pid integer
---@param since? number Seconds since the epoch: when the pid was written down.
---@return boolean alive
---@return "gone"|"reused"|nil why Why not.
function M.alive(pid, since)
  local ok, err = uv.kill(pid, 0)
  if ok ~= 0 and not (type(err) == "string" and err:find("EPERM", 1, true) ~= nil) then
    return false, "gone"
  end
  if since and proc_start.later(pid, since) then
    return false, "reused"
  end
  return true
end

---What a queue line says about a process that is not alive (`M.alive`'s `why`).
---@param why "gone"|"reused"|nil
---@return string
local function left_over(why)
  return why == "reused" and "the pid now belongs to a process started later"
    or "the process is gone"
end

---@param path string
---@return table|nil doc
---@return string|nil text
local function read_lock(path)
  local text = require("lib.nvim.fs.read")(path)
  if not text then
    return nil, nil
  end
  local ok, doc = pcall(vim.json.decode, text)
  return ok and type(doc) == "table" and doc or nil, text
end

---How long a lock or a ticket of our own that cannot be removed is tried again, and the pause between two tries.
M.REMOVE_GRACE_MS = 5000
M.REMOVE_RETRY_MS = 20

---Remove a lock or a ticket of our own. Windows refuses that while another process reads the file, and every run that
---waits reads it at each look: left behind, it held the queue as long as this process lived, an export after the
---verdict included.
---@param path string
---@param mine? fun(): boolean|nil Asked before every try: false when the file is not ours (any more), nil when unread.
---@param sleep? fun(ms: integer)
---@return boolean gone It is not there any more, or it is not ours.
local function remove_own(path, mine, sleep)
  sleep = sleep or function(ms)
    uv.sleep(ms)
  end
  for i = 0, math.ceil(M.REMOVE_GRACE_MS / M.REMOVE_RETRY_MS) do
    if i > 0 then
      sleep(M.REMOVE_RETRY_MS)
    end
    ---@type boolean|nil
    local ours = true
    if mine then
      ours = mine()
    end
    if ours == false then
      return true
    end
    if ours then
      os.remove(path)
    end
    if not uv.fs_stat(path) then
      return true
    end
  end
  return false
end

---May the unreadable lock `path` still be being written?
---@param path string
---@return boolean
local function fresh(path)
  local st = uv.fs_stat(path)
  return st ~= nil and os.time() - st.mtime.sec < M.UNREADABLE_LOCK_S
end

---Has the holder of `doc` kept its slot longer than the queue allows? (`max_hold` nil: `M.MAX_HOLD_S`, false: never.)
---@param doc table|nil
---@param max_hold integer|false|nil
---@return integer|nil held_s How long it has held the slot, when that is too long.
local function overheld(doc, max_hold)
  if max_hold == nil then
    max_hold = M.MAX_HOLD_S
  end
  local started = doc and tonumber(doc.started)
  if not max_hold or not started then
    return nil
  end
  local held_s = M.time() - started
  return held_s > max_hold and held_s or nil
end

---The live holder of slot `n` at the old place (a run of an older version, which knows only the temp directory), or
---nil. Read only: that lock is its run's, and the run removes it.
---@param q Testing.Queue
---@param n integer
---@return table|nil doc
local function legacy_holder(q, n)
  if not q.legacy then
    return nil
  end
  local doc = read_lock(M.slot_path(q.legacy, n))
  local pid = doc and type(doc.pid) == "number" and math.floor(doc.pid) or nil
  if
    pid
    and pid ~= uv.os_getpid()
    and M.alive(pid, tonumber((doc or {}).started))
    and not overheld(doc, q.max_hold_s)
  then
    return doc
  end
  return nil
end

---The folder of the waiting tickets beside the lock `path`.
---@param path string
---@return string
function M.waiting_dir(path)
  return (path:gsub("%.lock$", "")) .. ".waiting"
end

---The live tickets ahead of `mine` (every live one without `mine`); tickets of processes that are gone are removed.
---@param dir string
---@param mine string|nil The file name of this run's ticket.
---@param pid integer This process.
---@param say? fun(s: string) Told of a ticket whose pid went to a later process.
---@param legacy_dir? string The tickets of the old place (runs of an older version): counted, never removed.
---@return integer ahead
---@return table|nil first The oldest live ticket.
local function tickets_ahead(dir, mine, pid, say, legacy_dir)
  local entries = {}
  for _, d in ipairs({ dir, legacy_dir or false }) do
    if d and uv.fs_stat(d) then
      for name, kind in testing_paths.dir(d) do
        if kind == "file" and name:match("%.json$") then
          entries[#entries + 1] = { name = name, path = d .. "/" .. name, legacy = d == legacy_dir }
        end
      end
    end
  end
  -- zero-padded milliseconds first: the order of the names is the order of the waits (in both places)
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  local ahead, first = 0, nil
  for _, e in ipairs(entries) do
    local name, path = e.name, e.path
    if mine and name >= mine then
      break
    end
    local doc = read_lock(path)
    local holder = doc and type(doc.pid) == "number" and math.floor(doc.pid) or nil
    local since = doc and tonumber(doc.since)
    -- older than any wait can be (MAX_WAIT_MS, and an hour of slack): a process whose pid was taken by another one
    -- would else hold the line for good
    local expired = since and M.time() - since > M.MAX_WAIT_MS / 1000 + 3600
    local alive, why = false, nil
    if holder and holder ~= pid and not expired then
      alive, why = M.alive(holder, since)
    end
    if alive then
      ahead = ahead + 1
      first = first or doc
    elseif holder and not e.legacy then
      -- gone (or a leftover of this very process, which waits for one slot at a time)
      if why == "reused" and say then
        say(
          ("testing: queue: the ticket of pid %d is left over (%s): dropped"):format(
            holder,
            left_over(why)
          )
        )
      end
      os.remove(path)
    elseif not e.legacy then
      -- (the old place is the older version's: what is left there is its runs' to clean up)
      local st = uv.fs_stat(path)
      if st and os.time() - st.mtime.sec > M.GARBAGE_TICKET_S then
        os.remove(path)
      end
    end
  end
  return ahead, first
end

---What the other live runs of this queue are: the `meta` of every lock and ticket held by a live process that is not
---this one (a run that gave no `meta` is not listed). Reads only; the leftovers of dead processes are left to whoever
---takes the queue.
---@param q Testing.Queue|nil
---@return table[] metas
function M.others(q)
  local out = {}
  if not q or q.off then
    return out
  end
  local me = uv.os_getpid()
  local function add(doc)
    local pid = doc and type(doc.pid) == "number" and math.floor(doc.pid) or nil
    if
      pid
      and pid ~= me
      and type(doc.meta) == "table"
      and M.alive(pid, tonumber(doc.started or doc.since))
    then
      out[#out + 1] = doc.meta
    end
  end
  for n = 1, q.slots or M.DEFAULT_SLOTS do
    add((read_lock(M.slot_path(q.path, n))))
    if q.legacy then
      add((read_lock(M.slot_path(q.legacy, n))))
    end
  end
  local dir = M.waiting_dir(q.path)
  if uv.fs_stat(dir) then
    for name, kind in testing_paths.dir(dir) do
      if kind == "file" and name:match("%.json$") then
        add((read_lock(dir .. "/" .. name)))
      end
    end
  end
  return out
end

---@class Testing.Queue.Entry
---@field state "running"|"waiting" Holds a slot, or stands in the line.
---@field pid integer
---@field what? string What runs (the words the run gave).
---@field since? number Seconds since the epoch: when it got its slot (`running`) or began to wait (`waiting`).
---@field meta? table What the run is, when it said (`repo`, `sha`, `base`, `profile`).
---@field slot? integer The slot a running entry holds.
---@field lane? "wsl" A check in WSL2: outside this queue, behind the lock of the mirror (`testing.ci.wsl`).

---Every live run of this queue, this process included: the holders of the slots first, then the waiting ones in
---their order of arrival. A lock or ticket of a dead process (`M.alive`) is left out; nothing is changed. Where
---`M.others` lists only runs that gave a `meta`, this lists them all (`testing queue`).
---@param q Testing.Queue|nil
---@return Testing.Queue.Entry[] entries
function M.list(q)
  local out = {}
  if not q or q.off then
    return out
  end
  local function add(doc, state, slot)
    local pid = doc and type(doc.pid) == "number" and math.floor(doc.pid) or nil
    local since = tonumber(doc and (doc.started or doc.since))
    if pid and M.alive(pid, since) then
      out[#out + 1] = {
        state = state,
        pid = pid,
        what = type(doc.what) == "string" and doc.what or nil,
        since = since,
        meta = type(doc.meta) == "table" and doc.meta or nil,
        slot = slot,
      }
    end
  end
  for n = 1, q.slots or M.DEFAULT_SLOTS do
    add((read_lock(M.slot_path(q.path, n))), "running", n)
    if q.legacy then
      add((read_lock(M.slot_path(q.legacy, n))), "running", n)
    end
  end
  local dir = M.waiting_dir(q.path)
  if uv.fs_stat(dir) then
    local names = {}
    for name, kind in testing_paths.dir(dir) do
      if kind == "file" and name:match("%.json$") then
        names[#names + 1] = name
      end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      add((read_lock(dir .. "/" .. name)), "waiting")
    end
  end
  return out
end

---Take the queue for a heavy run, waiting while another one holds it.
---@param q Testing.Queue|nil nil: no queue (a library call).
---@param what string What runs (said to whoever waits).
---@param say fun(s: string)
---@param opts? Testing.Queue.AcquireOpts
---@return Testing.Queue.Handle|nil handle
---@return string|nil problem The wait was too long, or the reason `opts.give_up` gave.
---@return boolean|nil overtaken `opts.give_up` ended the wait.
function M.acquire(q, what, say, opts)
  opts = opts or {}
  if not q or q.off then
    return { noop = true }
  end
  if held then
    held.depth = held.depth + 1
    return { held = held }
  end
  if q.token then
    -- a child of the holder (or of a run that ended: then nobody holds it and nothing is lost)
    return { noop = true }
  end
  local now = opts.now or function()
    return math.floor(uv.hrtime() / 1e6)
  end
  local sleep = opts.sleep or function(ms)
    vim.wait(ms)
  end
  local pid = uv.os_getpid()
  local token = ("%d-%d-%d"):format(pid, os.time(), math.floor(uv.hrtime() % 1e9))
  local deadline = now() + (opts.max_wait_ms or M.MAX_WAIT_MS)
  local slots = q.slots or M.DEFAULT_SLOTS
  local waited = false
  local wait_from = now()
  local last_said = wait_from
  local idle_s = q.idle_s == nil and M.IDLE_S or q.idle_s
  ---What this run has seen of each holder that does nothing: slot key -> { pid, token, cpu, since }.
  local watch = {}

  ---Has the holder of `doc` (the lock of slot `key`) done nothing for `idle_s`? Asked at every look; the window starts
  ---again when the holder has a live child, uses CPU, or is another run. Nil while it may still be working.
  ---@param key string|integer
  ---@param doc table|nil
  ---@return { min: integer, cpu: number }|nil
  local function stalled(key, doc)
    local holder = doc and type(doc.pid) == "number" and math.floor(doc.pid) or nil
    if not doc or not idle_s or not holder or holder == pid then
      watch[key] = nil
      return nil
    end
    -- the CPU first: where it cannot be read (macOS) nothing else is asked
    local cpu = proc_start.cpu(holder)
    local kids = cpu and proc_start.children(holder)
    if not cpu or not kids or #kids > 0 then
      watch[key] = nil
      return nil
    end
    local t, w = now(), watch[key]
    if not w or w.pid ~= holder or w.token ~= doc.token or cpu - w.cpu >= M.IDLE_CPU_S then
      watch[key] = { pid = holder, token = doc.token, cpu = cpu, since = t }
      return nil
    end
    if t - w.since >= idle_s * 1000 then
      return { min = math.floor((t - w.since) / 60000), cpu = cpu }
    end
    return nil
  end

  ---The live holder of slot `n` at the old place, unless it does nothing.
  ---@param n integer
  ---@return table|nil
  local function legacy_live(n)
    local doc = legacy_holder(q, n)
    if doc and stalled("legacy-" .. n, doc) then
      return nil
    end
    return doc
  end

  ---Try slot `n`: "taken", "busy" (with the holder's lock), or "broken" (no lock file can be made there).
  ---@return "taken"|"busy"|"broken" what
  ---@return table|string|nil detail
  local function try(n)
    local old = legacy_live(n)
    if old then
      return "busy", old
    end
    local path = M.slot_path(q.path, n)
    for _ = 1, 2 do
      -- `started` is when the run gets the lock, not when it began to wait: a waiter reads it as "running for N s"
      local body = vim.json.encode({
        pid = pid,
        token = token,
        started = M.time(),
        what = what,
        meta = opts.meta,
      }) .. "\n"
      local ok, err = create_exclusive(path, body)
      for _ = 1, math.ceil(M.CREATE_GRACE_MS / M.CREATE_RETRY_MS) do
        if ok or create_exclusive.is_exists(err) then
          break
        end
        sleep(M.CREATE_RETRY_MS)
        ok, err = create_exclusive(path, body)
      end
      if ok then
        held = { token = token, path = path, depth = 1, env_before = vim.env[M.TOKEN_ENV] }
        vim.env[M.TOKEN_ENV] = token
        return "taken"
      end
      if not create_exclusive.is_exists(err) then
        return "broken", tostring(err)
      end
      local cur, text = read_lock(path)
      if text and not cur and fresh(path) then
        -- another run created it and has not written it yet: not a left-over
        return "busy", { pid = "?" }
      end
      local holder = cur and type(cur.pid) == "number" and math.floor(cur.pid) or nil
      local holder_alive, why = false, nil
      if holder and holder ~= pid then
        holder_alive, why = M.alive(holder, cur and tonumber(cur.started))
      end
      local gone = text and not holder_alive
      local too_long = text and not gone and overheld(cur, q.max_hold_s)
      local idle = text and not gone and not too_long and stalled(n, cur)
      if not (gone or too_long or idle) then
        return "busy", cur or {}
      end
      -- a holder that is gone (or a file nobody can read as a lock), or one that held the slot too long: taken over,
      -- unless it changed meanwhile
      local again = select(2, read_lock(path))
      if again ~= text then
        return "busy", cur or {}
      end
      if idle then
        ---@cast cur -nil
        say(
          (
            "testing: queue: %s (pid %s) has done nothing for %d min (no child process, %.1f s of CPU in all): "
            .. "taken over, it runs on beside this one"
          ):format(
            tostring(cur.what or "a heavy run"),
            tostring(cur.pid),
            idle.min,
            idle.cpu
          )
        )
      elseif too_long then
        ---@cast cur -nil
        say(
          (
            "testing: queue: %s (pid %s) has held the slot for %d min, longer than the %d min a run may: taken over, "
            .. "it runs on beside this one (%s sets the limit in seconds)"
          ):format(
            tostring(cur.what or "a heavy run"),
            tostring(cur.pid),
            math.floor(too_long / 60),
            math.floor((q.max_hold_s or M.MAX_HOLD_S) / 60),
            M.MAX_HOLD_ENV
          )
        )
      else
        say(
          ("testing: queue: the lock of pid %s is left over (%s): taken over"):format(
            tostring(cur and cur.pid or "?"),
            left_over(why)
          )
        )
      end
      os.remove(path)
    end
    return "busy", {}
  end

  local dir = M.waiting_dir(q.path)
  ---@type string|nil
  local ticket = nil
  local function leave()
    if ticket then
      remove_own(dir .. "/" .. ticket, nil, sleep)
      ticket = nil
    end
  end

  ---The run that really holds slot `n` (a live holder at the old place first), or nil when the slot is free: no lock,
  ---the lock of a process that is gone, one held too long, or one of a holder that does nothing.
  ---@param n integer
  ---@return table|nil
  local function holder_of(n)
    local old = legacy_live(n)
    if old then
      return old
    end
    local cur = read_lock(M.slot_path(q.path, n))
    local holder = cur and type(cur.pid) == "number" and math.floor(cur.pid) or nil
    if not cur or not holder then
      -- a file nobody can read as a lock still holds the slot until `try` takes it over
      return uv.fs_stat(M.slot_path(q.path, n)) and (cur or {}) or nil
    end
    if
      holder == pid
      or not M.alive(holder, tonumber(cur.started))
      or overheld(cur, q.max_hold_s)
      or stalled(n, cur)
    then
      return nil
    end
    return cur
  end

  ---How many slots are free.
  local function free_slots()
    local free = 0
    for n = 1, slots do
      if not holder_of(n) then
        free = free + 1
      end
    end
    return free
  end

  ---The run this one waits for, for its line: the first slot's real holder, never a lock its run left behind.
  ---@return table|nil
  local function shown_holder()
    for n = 1, slots do
      local h = holder_of(n)
      if h and h.pid then
        return h
      end
    end
    return nil
  end

  while true do
    local busy = {}
    local ahead, first =
      tickets_ahead(dir, ticket, pid, say, q.legacy and M.waiting_dir(q.legacy) or nil)
    if ahead == 0 or ahead < free_slots() then
      for n = 1, slots do
        local state, detail = try(n)
        if state == "taken" then
          leave()
          if waited then
            say("testing: queue: your turn, " .. what .. " starts")
          end
          return { held = held, waited_s = (now() - wait_from) / 1000 }
        elseif state == "broken" then
          leave()
          -- a folder that keeps refusing the file: run, and say that nothing was queued
          say(("testing: queue: no lock file (%s): %s runs without waiting"):format(detail, what))
          return { noop = true }
        end
        busy[#busy + 1] = detail
      end
    end
    if not ticket then
      -- the place in the line; without one (a folder that refuses it) this run only looks, as before
      vim.fn.mkdir(dir, "p")
      local name = ("%015d-%s.json"):format(M.clock_ms(), token)
      local body = vim.json.encode({
        pid = pid,
        token = token,
        since = M.time(),
        what = what,
        meta = opts.meta,
      })
      if create_exclusive(dir .. "/" .. name, body .. "\n") then
        ticket = name
      end
    end
    local cur = busy[1] or shown_holder() or first or {}
    local overtaken = opts.give_up and opts.give_up()
    if overtaken then
      leave()
      return nil, overtaken, true
    end
    if now() >= deadline then
      leave()
      return nil,
        ("waited %d min for %s (pid %s): given up"):format(
          math.floor((opts.max_wait_ms or M.MAX_WAIT_MS) / 60000),
          tostring(cur.what or "another run"),
          tostring(cur.pid)
        )
    end
    -- said when the wait begins and again every REMIND_MS: a holder that keeps the slot for hours is seen, with
    -- what it is at when it says so (`M.note`)
    if not waited or now() - last_said >= (opts.remind_ms or M.REMIND_MS) then
      local since = tonumber(cur.started)
      -- a holder below normal priority gets almost no CPU on a full machine: a waiter sees why it lasts
      local holder = type(cur.pid) == "number" and math.floor(cur.pid) or nil
      local got, prio = pcall(opts.priority or uv.os_getpriority, holder or -1)
      local low = holder ~= nil and got and type(prio) == "number" and prio > 0
      local doing = type(cur.doing) == "string" and cur.doing ~= "" and cur.doing or nil
      say(
        ("testing: queue: %s %s (pid %s%s%s)%s%s%s: %d heavy run(s) at a time on this machine"):format(
          waited and "still waiting for" or "waiting for",
          tostring(cur.what or "another heavy run"),
          tostring(cur.pid),
          since and (", for %d s"):format(math.max(0, M.time() - since)) or "",
          low and ", at low CPU priority" or "",
          doing and (", now: " .. doing) or "",
          #busy > 1 and (" and %d more"):format(#busy - 1) or "",
          ahead > 0 and (", %d run(s) waiting before this one"):format(ahead) or "",
          slots
        )
      )
      waited = true
      last_said = now()
    end
    sleep(opts.poll_ms or M.POLL_MS)
  end
end

---Say what the run that holds the queue is at (a fleet run: the repository it checks now). Whoever waits for it sees
---that in its waiting line. Nothing when `h` holds nothing or the lock is no longer this run's.
---@param h Testing.Queue.Handle|nil
---@param doing string
function M.note(h, doing)
  local mine = held
  if not h or not h.held or not mine or mine ~= h.held then
    return
  end
  local cur = read_lock(mine.path)
  if not cur or cur.token ~= mine.token then
    return
  end
  cur.doing = tostring(doing)
  local tmp = ("%s.%d.note"):format(mine.path, uv.os_getpid())
  local f = io.open(tmp, "wb")
  if not f then
    return
  end
  f:write(vim.json.encode(cur) .. "\n")
  f:close()
  -- once more just before the swap: a waiter may have taken the slot over meanwhile
  local again = read_lock(mine.path)
  if again and again.token == mine.token then
    uv.fs_rename(tmp, mine.path)
  else
    os.remove(tmp)
  end
end

---Give the queue back (the last release of this process removes the lock, when it is still ours).
---@param h Testing.Queue.Handle|nil
---@param sleep? fun(ms: integer) Replaced by a spec.
function M.release(h, sleep)
  local mine = held
  if not h or not h.held or not mine or mine ~= h.held then
    return
  end
  mine.depth = mine.depth - 1
  if mine.depth > 0 then
    return
  end
  remove_own(mine.path, function()
    local cur = read_lock(mine.path)
    if not cur then
      return nil
    end
    return cur.token == mine.token
  end, sleep)
  vim.env[M.TOKEN_ENV] = mine.env_before
  held = nil
end

---Run `fn` with `$TESTING_QUEUE=off` for the processes it starts (a suite: its specs never queue), restored after.
---@generic T
---@param fn fun(): T
---@return T
function M.quiet_children(fn)
  -- nor do they write metrics lines (testing.metrics): what a spec starts is no run of the user's
  local before, metrics_before = vim.env[M.OFF_ENV], vim.env.TESTING_METRICS
  vim.env[M.OFF_ENV], vim.env.TESTING_METRICS = "off", "off"
  local ok, res = pcall(fn)
  vim.env[M.OFF_ENV], vim.env.TESTING_METRICS = before, metrics_before
  if not ok then
    error(res, 0)
  end
  return res
end

return M
