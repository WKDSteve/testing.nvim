-- @cache-env GIT_SSH_COMMAND
---@module 'testing.machines_exec'
---@brief Run a script on a machine of the list over SSH: connect, wake, take the place, hand the output on.
---@description
--- The part of `ci commit --on=<machine>` that does not know what runs: reach the machine (`machines.reach`: ask it, wake
--- it when it sleeps and may be woken), start `ssh <host> bash -s` with the script on stdin, hand the lines the script says
--- (`testing: remote: ...`) on while it runs, take the exit code and the output, and tell how long the run waited for the
--- machine's lock. `testing.ci.worker` builds the script of a check and uses this; whatever else has to run on a machine
--- later goes through the same two functions, so the connection, the lock and the limits are one piece of code:
---
---   * `M.lock_lines(m)`: the shell lines that take the machine's place (the first free of its `lock` files, else wait)
---     and say `testing: remote: lock waited N s`; the lock is held on fd 9 until the script ends.
---   * `M.guarded_lines(cmd)`: the shell lines that run the long command and end it when the connection is gone.
---   * `M.exec(m, script, o)`: send the script and wait for it.
---
--- A script without a terminal is not told when its ssh ends: it would run on and hold the place for up to two hours. So it
--- writes a sign of life to stderr (`M.BEAT`) while it waits and while it runs; when that cannot be written any more, the
--- connection is gone and the script ends its command and itself.
---
--- Host, user, port and paths of the list reach `ssh` as separate arguments after a check (`machines.validate`); the
--- script is the caller's text and goes in on stdin, never into a command line.

local machines = require("testing.machines")

local M = {}

M.SAY = "testing: remote: "

---The sign of life of a script; not handed on.
M.BEAT = "testing: alive"

---Seconds between two signs of life while the command runs.
M.BEAT_S = 10

---How long a script may run once it has its place, in milliseconds; the wait for the place does not count.
M.RUN_LIMIT_MS = 2 * 60 * 60 * 1000

---Replaced by a spec: start the ssh of a run (stderr is handed on line by line while it runs).
---@param argv string[]
---@param opts table
---@param on_exit fun(res: vim.SystemCompleted)
---@return vim.SystemObj
M.spawn = function(argv, opts, on_exit)
  return require("testing.start")(argv, opts, on_exit)
end

---The lines of a script that take the machine's place. `L` is the lock file; the script goes on only when it holds fd 9.
---Anything the script starts and leaves behind must close fd 9 (`9>&-`) or it keeps the place.
---@param m table A checked machine.
---@return string[] lines
function M.lock_lines(m)
  return {
    ('L="$HOME/%s"'):format(m.lock),
    'mkdir -p "$(dirname "$L")"',
    -- caught, not ignored: a write into a closed connection fails here, and what the script starts keeps the default
    "trap : PIPE",
    "t0=$(date +%s); told=0; slot=0",
    "while :; do",
    "  i=1",
    ("  while [ $i -le %d ]; do"):format(m.slots),
    '    f="$L"; [ $i -gt 1 ] && f="$L.$i"',
    '    exec 9>"$f"',
    "    if flock -n 9; then slot=$i; break 2; fi",
    "    exec 9>&-",
    "    i=$((i + 1))",
    "  done",
    ('  [ "$told" = 0 ] && echo "%swaiting for a free place on the machine" >&2; told=1'):format(
      M.SAY
    ),
    ('  echo "%s" >&2 || exit 3'):format(M.BEAT),
    "  sleep 2",
    "done",
    ('echo "%slock waited $(( $(date +%%s) - t0 )) s" >&2'):format(M.SAY),
  }
end

---The lines that run a command and end it when the connection is gone; its exit code is in `rc` then. The command stands
---in the background, so it has to be a `timeout ...`: that makes a process group of its own and hands a signal on to it.
---@param cmd string A shell command that starts with `timeout`, its output redirected, fd 9 closed.
---@param beat_s? number
---@return string[]
function M.guarded_lines(cmd, beat_s)
  return {
    "trap : PIPE",
    -- the processes below $1
    'tree() { ps -eo pid=,ppid= | awk -v r="$1" \'{ k[$2] = k[$2] " " $1 } function w(p, a, n, i) { n = split(k[p], a, " "); for (i = 1; i <= n; i++) { print a[i]; w(a[i]) } } END { w(r) }\'; }',
    cmd .. " &",
    "P=$!",
    -- the `sleep` holds none of the script's streams: what is left of it must not keep the connection open
    "(",
    "  trap : PIPE",
    ("  while sleep %s >/dev/null 2>&1; do"):format(beat_s or M.BEAT_S),
    -- the whole tree, listed before anything ends: a suite stands in a process group of its own, which `timeout` does
    -- not reach
    ('    echo "%s" >&2 || { trap "" TERM; T=$(tree "$P"); kill -TERM "$P" $T; sleep 5; kill -KILL $T; exit; } 2>/dev/null'):format(
      M.BEAT
    ),
    "  done",
    ") </dev/null >/dev/null 9>&- &",
    "H=$!",
    'wait "$P"; rc=$?',
    'kill "$H" 2>/dev/null',
  }
end

---The seconds the run waited for a place, from the lines of the script.
---@param stderr string
---@return integer|nil ms
function M.lock_wait_ms(stderr)
  local s = stderr:match(vim.pesc(M.SAY) .. "lock waited (%d+) s")
  return s and tonumber(s) * 1000 or nil
end

---Send a script to a machine and wait for it.
---@param m table A checked machine of the list (kind ssh).
---@param script string The text for `bash -s`.
---@param o? { say?: fun(line: string), getenv?: function, limit_ms?: integer, reach?: boolean, spawn?: function }
---  `reach` false: do not ask or wake first (the caller did). `spawn` replaces `M.spawn` (a spec's).
---@return table|nil res `{ code, signal, stdout, stderr, lock_ms, elapsed_ms }`
---@return string|nil problem
---@return boolean|nil unreached The machine did not answer: nothing was sent, nothing started (a caller may go elsewhere).
function M.exec(m, script, o)
  o = o or {}
  local say = o.say or function() end
  if o.reach ~= false then
    local up, why = machines.reach(m, { say = say, getenv = o.getenv })
    if not up then
      return nil, "unreachable: " .. tostring(why), true
    end
  end
  local limit_ns = (o.limit_ms or M.RUN_LIMIT_MS) * 1e6
  local started = vim.uv.hrtime()
  local err, pending, res = {}, "", nil
  local proc = (o.spawn or M.spawn)(
    vim.list_extend({ machines.ssh_program(o.getenv) }, machines.ssh_args(m, { "bash", "-s" })),
    {
      text = true,
      stdin = script,
      stderr = function(_, data)
        if not data then
          return
        end
        err[#err + 1] = data
        pending = pending .. data
        -- the positions belong to the text as it is now: cut only after the loop
        local used = 1
        for line, after in pending:gmatch("([^\n]*)\n()") do
          if line:find(M.SAY, 1, true) == 1 then
            say(line)
          end
          used = after
        end
        pending = pending:sub(used)
      end,
    },
    function(r)
      res = r
    end
  )
  local deadline = vim.uv.hrtime() + limit_ns
  local waiting = true
  while not res do
    -- the limit counts from the moment the run has its place
    if waiting and table.concat(err):find(M.SAY .. "lock waited", 1, true) then
      deadline, waiting = vim.uv.hrtime() + limit_ns, false
    end
    if vim.uv.hrtime() > deadline then
      pcall(proc.kill, proc, "sigkill")
      vim.wait(5000, function()
        return res ~= nil
      end, 20)
      return nil,
        ("the run on machine %s took longer than %d min and was stopped"):format(
          m.id,
          (o.limit_ms or M.RUN_LIMIT_MS) / 60000
        )
    end
    vim.wait(500, function()
      return res ~= nil
    end, 20)
  end
  local stderr = table.concat(err)
  return {
    code = res.code,
    signal = res.signal,
    stdout = res.stdout or "",
    stderr = stderr,
    lock_ms = M.lock_wait_ms(stderr),
    elapsed_ms = math.floor((vim.uv.hrtime() - started) / 1e6),
  }
end

return M
