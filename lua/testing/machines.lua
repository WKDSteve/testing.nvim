---@module 'testing.machines'
-- @cache-allow env outside
-- (the paths in the probe script, `/proc/meminfo` among them, are read on the machine, not here; reads the user's own list of machines and metrics file, and asks the machines over ssh; nothing a spec sees depends
-- on them: specs hand in the list, the probe and the clock)
---@brief The machines a check can run on, and `testing machines [--json]`: which are there, what they do, what they did.
---@description
--- ```
--- testing machines [--json] [--no-probe] [--timeout=<seconds>] [--history[=<days>] [--refresh]]
--- testing machines runs [--json] --machine=<id>|--repo=<name> [--day=<day>] [--limit=<n>] [--cursor=<next>]
--- ```
---
--- The list is the user's own file, outside the app folders that a sandboxed app redirects: `$TESTING_MACHINES_FILE`,
--- else `$XDG_CONFIG_HOME/testing/machines.lua`, else `~/.config/testing/machines.lua` (`%USERPROFILE%` on Windows).
--- A Lua file that returns a list; it runs without any global (no `vim`, no `os`), so it can only describe:
---
--- ```lua
--- return {
---   { id = "box1", label = "Old workstation", kind = "ssh", host = "192.0.2.10", user = "tester",
---     capabilities = { "linux", "rust" }, slots = 1, repos = "repos",
---     wake = { mac = "02:00:00:00:00:01", broadcast = { "192.0.2.255" }, wait_s = 45 },
---     allow = { "x.nvim", "lib.nvim", "testing.nvim" }, path = { "/opt/nvim/bin" }, lock = ".cache/testing-remote/lock" },
--- }
--- ```
---
--- `kind` is `ssh` (default), `wsl` or `local`. `host`, `user`, `port` and `repos` of the list go into the argument
--- list of `ssh` only, never into a shell, and only after a check that keeps them from being read as an option
--- (`-oProxyCommand=...` as a host is refused: `M.validate`). A bad entry is skipped with a problem; the others stay.
---
--- `testing machines --json` prints the document `testing-machines/1` (`schemas/testing-machines/1/testing-machines.schema.json`): per
--- machine `id`, `label`, `kind`, `state` (`online`, `asleep`, `offline`, `unknown`), `checked`, `capabilities`, `slots`,
--- `wake`, and, where known, `busy`, `free` and `waiting` (`testing.machines_places`), `load`, `current`, `last` (the
--- last checks) and `stats` (the last seven days), the last two
--- from the metrics file (`testing.metrics`, field `machine`). No address, user or MAC address is ever printed. The machines are asked
--- side by side with a short time limit (3 s to connect, 8 s in all, `--timeout`), so a slow one does not hold the
--- others up. A machine that does not answer is `asleep` when the list says it can be woken and `offline` otherwise; reading
--- never wakes one (`--no-probe` asks nobody and says `unknown`). Only reads: not allowed on the workstation.

local testing_paths = require("testing.paths")
local M = {}

M.SCHEMA = "testing-machines/1"

---What `failure_words` says when the repository of a push is not in the mirror.
M.MIRROR_MISSING = "the repository is not in the mirror"

---Names a machine may not have: they are targets of `--on` already or words of it.
M.RESERVED = {
  host = true,
  linux = true,
  ["darwin-like"] = true,
  devcontainer = true,
  pool = true,
  auto = true,
  wsl = true,
  ["local"] = true,
  -- what `--history` calls this machine, its WSL2 and a run of nobody knows where
  this = true,
  ["this-wsl"] = true,
  unknown = true,
}

M.KINDS = { ssh = true, wsl = true, ["local"] = true }

---How long to connect, and how long one machine may take to answer in all, in seconds.
M.CONNECT_S = 3
M.TIMEOUT_S = 8
---How long all `wsl.exe` calls of one `testing machines` may take together: a WSL that hangs adds this much to the
---`--timeout` of the ssh machines, never more.
M.WSL_S = 2

M.USAGE = table.concat({
  "usage: testing machines [--json] [--no-probe] [--timeout=<seconds>] [--history[=<days>] [--refresh]]",
  "       testing machines runs [--json] --machine=<id>|--repo=<name> [--day=<YYYY-MM-DD>] [--limit=50] [--cursor=<next>]",
  "  --json       print testing-machines/1 (id, label, kind, state, capabilities, slots, busy, free, waiting, wake, load,",
  "               current, last, stats)",
  "  --no-probe   ask nobody: every state is unknown",
  "  --timeout=N  seconds one machine may take to answer (default 8); a hanging WSL2 adds up to 2",
  "  --history=N  what ran on each machine in the last N days, today included (default 30)",
  "  --refresh    with --history: read the runs the ssh machines recorded themselves",
  "  runs         the runs one by one, newest first (testing-machine-runs/1)",
  "The list: $TESTING_MACHINES_FILE, else <config home>/testing/machines.lua (docs/CI.md, Machines).",
}, "\n")

---The part of the probe that looks for a Claude chat: prints `chat <epoch>`, the start of the oldest one, or nothing.
---It reads one file per process, `/proc/<pid>/stat`, and of it the name, the parent, the terminal and the start. Never
---the arguments, the environment, the folder or a file of Claude: a title, a path or an account cannot get out, since
---nothing here ever sees one.
---A chat is a process named `claude` that sits at a terminal. The processes the desktop app starts have none and are
---left out: the app keeps one per session, for hours after its last answer, and nothing of a process tells whether it
---works. For the same reason `chat` says that a chat is open, not that it is answering.
---@param proc string The folder of the processes (`/proc`; a spec hands in its own).
---@return string[] lines
local function chat_lines(proc)
  return {
    ('P="%s"; b=; o='):format(proc),
    'while read -r k v _; do [ "$k" = btime ] && b=$v; done 2>/dev/null <"$P/stat"',
    "z=$(getconf CLK_TCK 2>/dev/null || echo 100)",
    'for d in "$P"/[0-9]*; do',
    '  s=; { read -r s <"$d/stat"; } 2>/dev/null',
    '  case "$s" in "${d##*/} (claude) "*) ;; *) continue ;; esac',
    -- after the name: 1 state, 2 parent, 5 terminal (0: none), 20 start in ticks since the boot
    '  set -- ${s#*") "}',
    '  [ $# -ge 20 ] && [ "$5" != 0 ] || continue',
    '  t=${20}; s=; { read -r s <"$P/$2/stat"; } 2>/dev/null',
    '  case "$s" in "$2 ("[Cc]laude*) continue ;; esac',
    '  if [ -z "$o" ] || [ "$t" -lt "$o" ]; then o=$t; fi',
    "done",
    '[ -n "$o" ] && [ -n "$b" ] && echo "chat $((b + o / z))"',
  }
end

---The script of the probe (fixed text; only the validated lock path and the number of places of the entry go in).
---It asks the lock read-only (`flock -n` on a place and out again): a run of someone else than `ci commit`, which writes
---no `current.json`, still makes the machine busy. And the other way round: `current.json` is told only while the lock is
---held, since a run that died hard (power, SIGKILL) leaves its file behind and the machine would be busy for ever.
---`places <n>` says how many places are taken; without `flock` the line is missing: not known.
---@param m? table A checked machine; without one the probe does not look at a lock.
---@param proc? string The folder of the processes, for a spec (default `/proc`).
---@return string
function M.probe_script(m, proc)
  local lines = {
    "{ read l _ </proc/loadavg; } 2>/dev/null",
    "n=$(nproc 2>/dev/null || echo 1)",
    [[a=$(sed -n 's/^MemAvailable: *\([0-9]*\) kB.*/\1/p' /proc/meminfo 2>/dev/null)]],
    [[echo "load ${l:-0} ${n:-1} ${a:-0}"]],
  }
  local current = 'cat "$HOME/.cache/testing-remote/current.json" 2>/dev/null'
  if m and m.lock then
    vim.list_extend(lines, {
      ('L="$HOME/%s"; i=1; u=0'):format(m.lock),
      ("while [ $i -le %d ]; do"):format(m.slots or 1),
      '  f="$L"; [ $i -gt 1 ] && f="$L.$i"',
      '  if [ -e "$f" ] && command -v flock >/dev/null 2>&1 && ! flock -n "$f" true </dev/null 2>/dev/null; then u=$((u + 1)); if [ $u -eq 1 ]; then echo "lock busy"; '
        .. current
        -- its last line may have no end: what is said next stands on a line of its own
        .. "; echo; fi; fi",
      "  i=$((i + 1))",
      "done",
      'if command -v flock >/dev/null 2>&1; then echo "places $u"; fi',
    })
  else
    lines[#lines + 1] = current
  end
  vim.list_extend(lines, chat_lines(proc or "/proc"))
  lines[#lines + 1] = "exit 0"
  return table.concat(lines, "\n") .. "\n"
end

---The probe of a machine without a lock (a spec's stand-in answers to it the same way).
M.PROBE_SCRIPT = M.probe_script()

---Why a machine that answers does not let us in, from what ssh said: `login refused`, `host key changed` or
---`tailscale check due`; nil when the answer is no such thing. Waking such a machine does not help. Only these words are
---kept: ssh's own line holds the account and the address, which belong in no document and on no page. A Tailscale check
---does not end ssh with 255: it prints its prompt and waits until the time of the probe is over, so that answer counts
---whatever its code is.
---@param a table An answer of `M.ask`: `{ code, stderr }`.
---@return string|nil reason
function M.login_problem(a)
  if not a or a.code == 0 or type(a.stderr) ~= "string" then
    return nil
  end
  local low = a.stderr:lower()
  if low:find("tailscale", 1, true) or low:find("requires an additional check", 1, true) then
    return "tailscale check due"
  end
  if a.code ~= 255 then
    return nil
  end
  for _, needle in ipairs({
    "host key verification failed",
    "remote host identification has changed",
    "no matching host key",
  }) do
    if low:find(needle, 1, true) then
      return "host key changed"
    end
  end
  for _, needle in ipairs({
    "permission denied",
    "too many authentication failures",
    "authentication failed",
  }) do
    if low:find(needle, 1, true) then
      return "login refused"
    end
  end
  return nil
end

---Why ssh, or a git that went through it, failed, in fixed words: its own text names the account and the address.
---@param res { code: integer, stderr?: string }
---@return string
function M.failure_words(res)
  if res.code == 124 then
    return "took too long"
  end
  local text = type(res.stderr) == "string" and res.stderr or ""
  local low = text:lower()
  for _, w in ipairs({
    { "no space left on device", "the disk of the machine is full" },
    { "not appear to be a git repository", M.MIRROR_MISSING },
    { "command not found", "a program is missing on the machine" },
  }) do
    if low:find(w[1], 1, true) then
      return w[2]
    end
  end
  local login = M.login_problem({ code = 255, stderr = text })
  if login then
    return login
  end
  for _, needle in ipairs({
    "timed out",
    "connection refused",
    "connection closed",
    "connection reset",
    "closed by remote host",
    "could not resolve",
    "no route to host",
    "unreachable",
    "broken pipe",
  }) do
    if low:find(needle, 1, true) then
      return "no connection, or it was lost"
    end
  end
  return "no known reason (connect by hand to see the message)"
end

---Where the list lives.
---@param getenv? fun(name: string): string|nil
---@return string|nil path
function M.list_path(getenv)
  getenv = getenv or os.getenv
  local file = getenv("TESTING_MACHINES_FILE")
  if file and file ~= "" then
    return vim.fs.normalize(file, { expand_env = true })
  end
  local xdg = getenv("XDG_CONFIG_HOME")
  if xdg and xdg ~= "" then
    return vim.fs.normalize(xdg .. "/testing/machines.lua", { expand_env = true })
  end
  local home = getenv("HOME")
  if not (home and home ~= "") then
    home = getenv("USERPROFILE")
  end
  if home and home ~= "" then
    return vim.fs.normalize(home .. "/.config/testing/machines.lua", { expand_env = true })
  end
  return nil
end

---@param s any
---@return boolean
local function is_host(s)
  if type(s) ~= "string" or #s == 0 or #s > 253 then
    return false
  end
  if s:find(":", 1, true) then
    return s:match("^[%x:]+$") ~= nil and s:sub(1, 1) ~= "-"
  end
  return s:match("^[%w][%w%.%-]*$") ~= nil
end

---@param s any
---@return boolean
local function is_user(s)
  return type(s) == "string" and #s <= 32 and s:match("^[%l_][%l%d_%-]*$") ~= nil
end

---A path below the remote home, in the form `repos` or `work/repos`.
---@param s any
---@return boolean
local function is_rel_path(s)
  return type(s) == "string"
    and #s <= 100
    and s:match("^[%w_][%w_%.%-/]*$") ~= nil
    and not s:find("..", 1, true)
    and not s:find("//", 1, true)
    and s:sub(-1) ~= "/"
end

---@param n any
---@return boolean
local function is_int(n)
  return type(n) == "number" and n % 1 == 0
end

---@param s any
---@return boolean
local function is_mac(s)
  return type(s) == "string" and s:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") ~= nil
end

---@param s any
---@return boolean
local function is_ipv4(s)
  if type(s) ~= "string" then
    return false
  end
  local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then
    return false
  end
  for _, v in ipairs({ a, b, c, d }) do
    if tonumber(v) > 255 then
      return false
    end
  end
  return true
end

---Check one entry of the list. Returns the entry as it is used, or nil with the problem.
---@param e any
---@return table|nil machine
---@return string|nil problem
function M.validate(e)
  if type(e) ~= "table" then
    return nil, "an entry is not a table"
  end
  local id = e.id
  if type(id) ~= "string" or #id > 32 or not id:match("^[%l%d][%l%d_%-]*$") then
    return nil, ("id %s: lowercase letters, digits, - and _, up to 32"):format(vim.inspect(id))
  end
  if M.RESERVED[id] then
    return nil,
      ("%s: the name has a meaning of its own (a target of --on, or --history)"):format(id)
  end
  local kind = e.kind == nil and "ssh" or e.kind
  if not M.KINDS[kind] then
    return nil, ("%s: kind must be ssh, wsl or local"):format(id)
  end
  local m = { id = id, kind = kind, label = id, capabilities = {}, slots = 1 }
  if e.label ~= nil then
    if type(e.label) ~= "string" or #e.label > 60 or e.label:find("[%c]") then
      return nil, ("%s: label is a short text"):format(id)
    end
    m.label = e.label
  end
  if e.capabilities ~= nil then
    if type(e.capabilities) ~= "table" then
      return nil, ("%s: capabilities is a list"):format(id)
    end
    for _, c in ipairs(e.capabilities) do
      if type(c) ~= "string" or #c > 32 or not c:match("^[%w_.%-]+$") then
        return nil, ("%s: capability %s is a word"):format(id, vim.inspect(c))
      end
      m.capabilities[#m.capabilities + 1] = c
    end
  end
  if e.slots ~= nil then
    if not is_int(e.slots) or e.slots < 1 or e.slots > 16 then
      return nil, ("%s: slots is a whole number from 1 to 16"):format(id)
    end
    if e.slots > 1 then
      -- the places would share one mirror (one checkout, one `current.json`): two runs at once would destroy each other
      return nil,
        ("%s: slots above 1 are not supported yet (the places share one mirror)"):format(id)
    end
    m.slots = e.slots
  end
  if kind == "ssh" then
    if not is_host(e.host) then
      return nil,
        ("%s: host is a name or address, nothing that could be read as an option"):format(id)
    end
    m.host = e.host
    if e.user ~= nil and not is_user(e.user) then
      return nil, ("%s: user is a plain account name"):format(id)
    end
    m.user = e.user
    if e.port ~= nil then
      if not is_int(e.port) or e.port < 1 or e.port > 65535 then
        return nil, ("%s: port is a whole number from 1 to 65535"):format(id)
      end
      m.port = e.port
    end
    if e.repos ~= nil and not is_rel_path(e.repos) then
      return nil,
        ("%s: repos is a path below the home of the account (no .., no leading /)"):format(id)
    end
    m.repos = e.repos or "repos"
    -- the repositories that may be put on the machine: a list of names, or the word "all". Not a default: a private
    -- repository must never get there by a forgotten line
    if e.allow == "all" then
      m.allow = "all"
    elseif type(e.allow) == "table" then
      m.allow = {}
      for _, name in ipairs(e.allow) do
        if type(name) ~= "string" or not require("testing.deps").is_valid_name(name) then
          return nil, ("%s: allow names repositories (%s)"):format(id, vim.inspect(name))
        end
        m.allow[#m.allow + 1] = name
      end
    elseif e.allow ~= nil then
      return nil, ('%s: allow is a list of repository names or "all"'):format(id)
    end
    m.path = {}
    for _, dir in ipairs(e.path or {}) do
      if
        type(dir) ~= "string"
        or #dir > 100
        or not dir:match("^/[%w_%.%-/]*$")
        or dir:find("..", 1, true)
      then
        return nil,
          ("%s: path holds absolute folders of the machine (%s)"):format(id, vim.inspect(dir))
      end
      m.path[#m.path + 1] = dir
    end
    -- one folder that begins with a dot is fine here: the default is in `.cache`
    local lock = type(e.lock) == "string" and e.lock:gsub("^%.([%w_])", "%1") or nil
    if e.lock ~= nil and not is_rel_path(lock) then
      return nil, ("%s: lock is a path below the home of the account"):format(id)
    end
    m.lock = e.lock or ".cache/testing-remote/lock"
  end
  if e.wake ~= nil then
    local w = e.wake
    if type(w) ~= "table" then
      return nil, ("%s: wake is a table (mac, broadcast, wait_s)"):format(id)
    end
    local macs = type(w.mac) == "string" and { w.mac } or w.mac
    if type(macs) ~= "table" or #macs == 0 then
      return nil, ("%s: wake.mac is a MAC address or a list of them"):format(id)
    end
    local wake = { macs = {}, broadcast = {}, wait_s = 45 }
    -- the entry is named by its place: no address is ever printed
    for i, mac in ipairs(macs) do
      if not is_mac(mac) then
        return nil, ("%s: wake.mac %s is not aa:bb:cc:dd:ee:ff"):format(id, "entry " .. i)
      end
      wake.macs[#wake.macs + 1] = mac
    end
    for i, b in ipairs(w.broadcast or { "255.255.255.255" }) do
      if not is_ipv4(b) then
        return nil, ("%s: wake.broadcast %s is not an IPv4 address"):format(id, "entry " .. i)
      end
      wake.broadcast[#wake.broadcast + 1] = b
    end
    if w.wait_s ~= nil then
      if type(w.wait_s) ~= "number" or w.wait_s < 1 or w.wait_s > 300 then
        return nil, ("%s: wake.wait_s is from 1 to 300 seconds"):format(id)
      end
      wake.wait_s = w.wait_s
    end
    m.wake = wake
  end
  return m
end

---What of the list could not be read, as `testing-machines/1` says it: no path and no value of an entry.
---@class Testing.Machines.Unread
---@field list boolean The list as a whole could not be read.
---@field entries integer Entries that were skipped.

---Read and check the list. A file that is not there is an empty list (no problem); one that does not run is a problem.
---@param path string|nil
---@return table[] machines
---@return string[] problems
---@return Testing.Machines.Unread|nil unread nil: everything was read.
function M.load(path)
  local out, problems = {}, {}
  if not path then
    return out, problems
  end
  local st = vim.uv.fs_stat(path)
  if not st then
    return out, problems
  end
  local chunk, err = loadfile(path)
  if not chunk then
    return out, { ("%s: %s"):format(path, tostring(err)) }, { list = true, entries = 0 }
  end
  -- no globals: the file describes, it does not run anything
  setfenv(chunk, {})
  local ok, list = pcall(chunk)
  -- one entry without the braces of the list around it has no place 1: it would be skipped without a word
  if not ok or type(list) ~= "table" or (list[1] == nil and next(list) ~= nil) then
    return out,
      { ("%s: it must return a list of machines (%s)"):format(path, tostring(list)) },
      { list = true, entries = 0 }
  end
  local seen = {}
  for i, e in ipairs(list) do
    local m, problem = M.validate(e)
    if m and seen[m.id] then
      problem, m = ("%s: the id is there twice"):format(m.id), nil
    end
    if m then
      seen[m.id] = true
      out[#out + 1] = m
    else
      problems[#problems + 1] = ("entry %d: %s"):format(i, problem)
    end
  end
  return out, problems, #problems > 0 and { list = false, entries = #problems } or nil
end

---The program that talks ssh: `$TESTING_SSH`, on Windows the one of the system, else `ssh`.
---@param getenv? fun(name: string): string|nil
---@return string
function M.ssh_program(getenv)
  getenv = getenv or os.getenv
  local own = getenv("TESTING_SSH")
  if own and own ~= "" then
    return own
  end
  if require("testing.platform").is_windows() then
    local sys = (getenv("SystemRoot") or "C:/Windows") .. "/System32/OpenSSH/ssh.exe"
    if vim.uv.fs_stat(sys) then
      return testing_paths.norm(sys)
    end
  end
  return "ssh"
end

---The arguments of ssh (after the program) for a machine, ending with the remote command. Everything of the list is its
---own argument; the host comes after `--` so that nothing of it can be an option.
---@param m table A checked machine.
---@param remote string[] The remote command (a fixed one, as arguments).
---@param o? { connect_s?: integer }
---@return string[] args
function M.ssh_args(m, remote, o)
  local args = {
    "-T",
    "-o",
    "BatchMode=yes",
    "-o",
    ("ConnectTimeout=%d"):format((o and o.connect_s) or M.CONNECT_S),
    "-o",
    "ServerAliveInterval=5",
    "-o",
    "ServerAliveCountMax=3",
  }
  if m.port then
    vim.list_extend(args, { "-p", tostring(m.port) })
  end
  if m.user then
    vim.list_extend(args, { "-l", m.user })
  end
  args[#args + 1] = "--"
  args[#args + 1] = m.host
  vim.list_extend(args, remote)
  return args
end

---Replaced by a spec: start a program (the `vim.system` of the plugin).
---@param argv string[]
---@param opts table
---@param on_exit? fun(res: vim.SystemCompleted)
---@return vim.SystemObj
M.spawn = function(argv, opts, on_exit)
  return require("testing.start")(argv, opts, on_exit)
end

---Ask every ssh machine at once; each answer is `{ code, stdout }` or `{ spawn_error }`. Returns when all answered or
---ran out of time.
---@param list table[]
---@param o { timeout_s: number, getenv?: (fun(name: string): string|nil), script?: (fun(m: table): string) } `script`:
---what to ask (default: the probe).
---@return table<string, table> answers by id
function M.ask(list, o)
  local answers, pending = {}, 0
  local ssh = M.ssh_program(o.getenv)
  for _, m in ipairs(list) do
    if m.kind == "ssh" then
      pending = pending + 1
      local argv = vim.list_extend({ ssh }, M.ssh_args(m, { "sh", "-s" }))
      local ok, err = pcall(M.spawn, argv, {
        text = true,
        stdin = (o.script or M.probe_script)(m),
        timeout = math.floor(o.timeout_s * 1000),
      }, function(res)
        local answer = {
          code = res.code,
          signal = res.signal,
          stdout = res.stdout or "",
          stderr = res.stderr or "",
        }
        answer.denied = M.login_problem(answer)
        answers[m.id] = answer
      end)
      if not ok then
        answers[m.id] = { spawn_error = tostring(err) }
      end
    end
  end
  if pending > 0 then
    vim.wait(math.floor(o.timeout_s * 1000) + 3000, function()
      for _, m in ipairs(list) do
        if m.kind == "ssh" and not answers[m.id] then
          return false
        end
      end
      return true
    end, 25)
  end
  return answers
end

---The runner of the `wsl.exe` calls (`testing.ci.wsl.lane`): all of them share one time, and a call that did not get
---its answer in it is noted, since `lane` cannot tell such a call from one that had nothing to say.
---@param budget_s number
---@return fun(cmd: string[], stdin?: string): string|nil run
---@return { late: boolean } state
function M.wsl_run(budget_s)
  local deadline = vim.uv.hrtime() + budget_s * 1e9
  local state = { late = false }
  return function(cmd, stdin)
    local left = math.floor((deadline - vim.uv.hrtime()) / 1e6)
    if left <= 0 then
      state.late = true
      return nil
    end
    local ok, res = pcall(function()
      return M.spawn(cmd, { text = true, stdin = stdin }):wait(left)
    end)
    if ok and res.code == 124 then
      state.late = true
    end
    return ok and res.code == 0 and res.stdout or nil
  end,
    state
end

---The magic packet of Wake-on-LAN for a MAC address: six 0xFF bytes, the address sixteen times.
---@param mac string
---@return string
function M.magic_packet(mac)
  local bytes = {}
  for hex in mac:gmatch("%x%x") do
    bytes[#bytes + 1] = string.char(tonumber(hex, 16))
  end
  local one = table.concat(bytes)
  return string.rep("\255", 6) .. string.rep(one, 16)
end

---Replaced by a spec: send one UDP packet.
---@param packet string
---@param ip string
---@param port integer
---@return boolean sent
M.udp_send = function(packet, ip, port)
  local udp = vim.uv.new_udp()
  if not udp then
    return false
  end
  local done, sent = false, false
  pcall(function()
    udp:set_broadcast(true)
    udp:send(packet, ip, port, function(err)
      sent = err == nil
      done = true
    end)
  end)
  vim.wait(1000, function()
    return done
  end, 10)
  pcall(udp.close, udp)
  return sent
end

---Send the magic packets of a machine (every MAC to every broadcast address, ports 9 and 7). Only an explicit
---`ci commit --on` calls this; reading (`testing machines`) never does.
---@param m table
---@return integer sent
function M.wake(m)
  local sent = 0
  for _, mac in ipairs(m.wake and m.wake.macs or {}) do
    local packet = M.magic_packet(mac)
    for _, ip in ipairs(m.wake.broadcast) do
      for _, port in ipairs({ 9, 7 }) do
        sent = sent + (M.udp_send(packet, ip, port) and 1 or 0)
      end
    end
  end
  return sent
end

---Ask one machine; true when it answers.
---@param m table
---@param o? { timeout_s?: number, getenv?: fun(name: string): string|nil }
---@return boolean online
---@return table|nil answer
function M.is_up(m, o)
  local answers = M.ask(
    { m },
    { timeout_s = (o and o.timeout_s) or M.TIMEOUT_S, getenv = o and o.getenv }
  )
  local a = answers[m.id]
  return a ~= nil and a.code == 0, a
end

---Make a machine reachable: ask it, wake it when it sleeps and may be woken, ask again until it answers or `wait_s`
---is over. Says what it does through `say`.
---@param m table
---@param o? { say?: fun(line: string), timeout_s?: number, getenv?: function, sleep_ms?: integer }
---@return boolean up
---@return string|nil problem
function M.reach(m, o)
  o = o or {}
  local say = o.say or function() end
  if m.kind ~= "ssh" then
    return true
  end
  local up, answer = M.is_up(m, o)
  if up then
    return true
  end
  if answer and answer.denied then
    return false,
      ("machine %s answers but does not let us in (%s): waking it does not help"):format(
        m.id,
        answer.denied
      )
  end
  if not m.wake then
    return false, ("machine %s does not answer and has no wake entry in its list"):format(m.id)
  end
  say(("machine %s does not answer: waking it (up to %d s)"):format(m.id, m.wake.wait_s))
  local deadline = vim.uv.hrtime() + m.wake.wait_s * 1e9
  repeat
    M.wake(m)
    vim.wait(o.sleep_ms or 3000, function()
      return false
    end, 50)
    if M.is_up(m, o) then
      return true
    end
  until vim.uv.hrtime() > deadline
  return false,
    ("machine %s did not answer %d s after the wake packets"):format(m.id, m.wake.wait_s)
end

---The machine `--on=pool` takes: the first, in the order of the list, that is an SSH machine with the capabilities
---that are asked, that answers and has no run, and that may get all `names`; else the first one that sleeps and has a
---wake entry (it is woken by the run). A machine that is busy is not free: the pool does not queue behind it. One with
---only a chat open is free: the chat holds no lock.
---@param list table[]
---@param answers table<string, table> From `M.ask`.
---@param o? { names?: string[], need?: string[] } `names` the repositories the run sends, `need` capabilities (default `linux`).
---@return table|nil machine
---@return string state `free` or `asleep`; else the reason nothing was found.
function M.pick(list, answers, o)
  o = o or {}
  local need = o.need or { "linux" }
  local worker_allows = function(m)
    if m.allow == "all" then
      return true
    end
    local set = {}
    for _, n in ipairs(type(m.allow) == "table" and m.allow or {}) do
      set[n] = true
    end
    for _, n in ipairs(o.names or {}) do
      if not set[n] then
        return false
      end
    end
    return true
  end
  local asleep, seen = nil, 0
  for _, m in ipairs(list) do
    local fits = m.kind == "ssh" and worker_allows(m)
    for _, c in ipairs(need) do
      fits = fits and vim.tbl_contains(m.capabilities, c)
    end
    if fits then
      seen = seen + 1
      local a = answers[m.id]
      if a and a.code == 0 then
        local _, current = M.parse_answer(a.stdout)
        if not current or current.what == "chat" then
          return m, "free"
        end
      elseif m.wake and not asleep and not (a and (a.spawn_error or a.denied)) then
        asleep = m
      end
    end
  end
  if asleep then
    return asleep, "asleep"
  end
  return nil,
    seen == 0 and "no machine of the list fits (capabilities, allow list)"
      or "every machine that fits is busy or does not answer"
end

---One machine of the list by id.
---@param list table[]
---@param id string
---@return table|nil
function M.find(list, id)
  for _, m in ipairs(list) do
    if m.id == id then
      return m
    end
  end
end

---What a probe answer says: the load and the run that holds the machine, nil parts where it does not say. A run wins over
---a chat: `current` is one thing, and the run is what others wait for.
---@param stdout string
---@return table|nil load
---@return table|nil current
---@return integer|nil taken How many places are taken; nil: the machine does not say.
function M.parse_answer(stdout)
  local load, current, busy, chat, taken
  for line in (stdout or ""):gmatch("[^\r\n]+") do
    local l, n, kb = line:match("^load (%S+) (%d+) (%d+)$")
    if l then
      local one, cores, free = tonumber(l), tonumber(n), tonumber(kb)
      if one and cores and cores > 0 then
        load = { cpu_percent = math.min(100, math.floor(one / cores * 100 + 0.5)) }
        if free and free > 0 then
          load.mem_free_mb = math.floor(free / 1024)
        end
      end
    elseif line == "lock busy" then
      busy = true
    elseif line:match("^places %d%d?$") then
      taken = tonumber(line:match("%d+"))
    elseif line:match("^chat %d+$") then
      chat = tonumber(line:match("%d+"))
    elseif line:sub(1, 1) == "{" then
      local ok, doc = pcall(vim.json.decode, line)
      if ok and type(doc) == "table" and type(doc.what) == "string" then
        current = {
          what = doc.what,
          repo = type(doc.repo) == "string" and doc.repo or nil,
          sha = type(doc.sha) == "string" and doc.sha:sub(1, 8) or nil,
          since = type(doc.since) == "string" and doc.since or nil,
        }
      end
    end
  end
  if busy and not current then
    current = { what = "busy" }
  end
  if chat and not current then
    current = {
      what = "chat",
      since = os.date("!%Y-%m-%dT%H:%M:%SZ", chat) --[[@as string]],
    }
  end
  return load, current, taken
end

---The verdicts that count as green, as `ci commit` writes them into the metrics file (lower case; the report prints them
---in upper case).
M.GREEN = { clean = true, ["known-red"] = true, flaky = true }

---Is this metrics line a check that ran on the machine?
---@param e table
---@param m table
---@return boolean
function M.ran_on(e, m)
  if type(e.kind) ~= "string" or not e.kind:find("^ci%-commit") then
    return false
  end
  if m.kind == "ssh" then
    return e.machine == m.id
  end
  if e.machine ~= nil then
    return false
  end
  return (e.os == "wsl") == (m.kind == "wsl")
end

---`last` (the newest five, newest first) and `stats` (seven days) of a machine from the lines of the metrics file.
---@param entries table[] Oldest first.
---@param m table
---@param now integer
---@return table[]|nil last
---@return table|nil stats
function M.history(entries, m, now)
  local metrics = require("testing.metrics")
  local cutoff = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 7 * 86400)
  local last, runs, busy, green = {}, 0, 0, 0
  for i = #entries, 1, -1 do
    local e = entries[i]
    if M.ran_on(e, m) then
      local secs = metrics.seconds_of(e, "duration") or 0
      if #last < 5 then
        last[#last + 1] = {
          repo = e.repo,
          sha = type(e.sha) == "string" and e.sha:sub(1, 8) or nil,
          verdict = e.verdict,
          at = e.ts,
          duration_s = math.floor(secs + 0.5),
        }
      end
      if type(e.ts) == "string" and e.ts >= cutoff then
        runs = runs + 1
        busy = busy + secs
        green = green + (M.GREEN[tostring(e.verdict):lower()] and 1 or 0)
      end
    end
  end
  if #last == 0 then
    return nil, nil
  end
  return last, { runs_7d = runs, busy_s_7d = math.floor(busy + 0.5), green_7d = green }
end

---@class Testing.Machines.DocumentOpts
---@field answers? table<string, table>
---@field entries? table[]
---@field now? integer
---@field probe? boolean
---@field wsl_probe? fun(): boolean
---@field own? Testing.Machines.Places
---@field wsl_places? fun(): Testing.Machines.Places|nil

---The document `testing-machines/1`.
---@param list table[]
---@param o Testing.Machines.DocumentOpts
---@return table doc
function M.document(list, o)
  local places = require("testing.machines_places")
  local now = o.now or os.time()
  local stamp = os.date("!%Y-%m-%dT%H:%M:%SZ", now)
  local doc = { schema = M.SCHEMA, generated = stamp, machines = {} }
  for _, m in ipairs(list) do
    local out = {
      id = m.id,
      label = m.label,
      kind = m.kind,
      state = "unknown",
      capabilities = #m.capabilities > 0 and m.capabilities or vim.empty_dict(),
      slots = m.slots,
      wake = m.wake ~= nil,
    }
    if #m.capabilities == 0 then
      out.capabilities = {}
    end
    if o.probe ~= false then
      out.checked = stamp
      if m.kind == "local" then
        out.state = "online"
        places.put(out, o.own)
      elseif m.kind == "wsl" then
        out.state = (o.wsl_probe and o.wsl_probe()) and "online" or "offline"
        if out.state == "online" and o.wsl_places then
          places.put(out, o.wsl_places())
        end
      else
        local a = (o.answers or {})[m.id]
        if not a or a.spawn_error or a.denied then
          out.state = "unknown"
        elseif a.code == 0 then
          out.state = "online"
          local taken
          out.load, out.current, taken = M.parse_answer(a.stdout)
          places.put(out, taken and { busy = taken } or nil)
        else
          out.state = m.wake and "asleep" or "offline"
        end
      end
    end
    out.last, out.stats = M.history(o.entries or {}, m, now)
    doc.machines[#doc.machines + 1] = out
  end
  if #doc.machines == 0 then
    doc.machines = vim.empty_dict()
    setmetatable(doc.machines, { __jsontype = "array" })
  end
  return doc
end

---@param doc table
---@return string[] lines
function M.render(doc)
  if #doc.machines == 0 then
    if doc.unread then
      return { "machines: the list could not be read (docs/CI.md, Machines)" }
    end
    return { "machines: none listed (docs/CI.md, Machines)" }
  end
  local lines = {}
  for _, m in ipairs(doc.machines) do
    local parts = { ("%-10s %-8s %-7s"):format(m.id, m.state, m.kind) }
    if m.load then
      parts[#parts + 1] = ("cpu %d%%"):format(m.load.cpu_percent)
      if m.load.mem_free_mb then
        parts[#parts + 1] = ("%d MB free"):format(m.load.mem_free_mb)
      end
    end
    if m.free then
      parts[#parts + 1] = ("%d of %d free"):format(m.free, m.slots)
    end
    if m.waiting and m.waiting > 0 then
      parts[#parts + 1] = ("%d waiting"):format(m.waiting)
    end
    if m.current then
      parts[#parts + 1] = m.current.what == "chat"
          and ("chat open since %s"):format(m.current.since or "?")
        or ("running %s %s"):format(m.current.what, m.current.repo or "")
    end
    if m.stats then
      parts[#parts + 1] = ("7d: %d runs, %d green, %d s busy"):format(
        m.stats.runs_7d,
        m.stats.green_7d,
        m.stats.busy_s_7d
      )
    end
    if m.capabilities and #m.capabilities > 0 then
      parts[#parts + 1] = "[" .. table.concat(m.capabilities, ",") .. "]"
    end
    lines[#lines + 1] = table.concat(parts, "  ")
  end
  if doc.unread then
    lines[#lines + 1] = ("machines: entries of the list that could not be read: %d"):format(
      doc.unread.entries
    )
  end
  return lines
end

---@param argv string[]
---@param sv table `out`, `err`, `getenv`, `now`, `metrics` (path holder), `list` (a spec's list), `answers`,
--- `queue` (the heavy runs of this machine), `wsl_lane` (the checks in WSL2).
---@return integer code
function M.main(argv, sv)
  local history = require("testing.machines_history")
  local runs_args ---@type Testing.Machines.RunsArgs|nil
  local days ---@type integer|nil
  local refresh = false
  local json, probe = false, true
  if argv[1] == "runs" then
    local rest = {}
    for _, a in ipairs(vim.list_slice(argv, 2)) do
      if a == "--help" or a == "-h" then
        sv.out(M.USAGE)
        return 0
      elseif a == "--json" then
        json = true
      else
        rest[#rest + 1] = a
      end
    end
    local problem
    runs_args, problem = history.parse_runs(rest)
    if not runs_args then
      sv.err("testing machines: " .. problem)
      sv.err(M.USAGE)
      return 2
    end
    argv, probe = {}, false
  end
  ---@type number|nil
  local timeout_s = M.TIMEOUT_S
  for _, a in ipairs(argv) do
    local secs = a:match("^%-%-timeout=(.+)$")
    if a == "--help" or a == "-h" then
      sv.out(M.USAGE)
      return 0
    elseif a == "--json" then
      json = true
    elseif a == "--no-probe" then
      probe = false
    elseif a == "--history" then
      days = history.DEFAULT_DAYS
    elseif a:match("^%-%-history=") then
      local n = a:match("=(%d+)$")
      days = n and #n < 9 and tonumber(n) --[[@as integer]] or 0
      if days < 1 or days > history.MAX_DAYS then
        sv.err(("testing machines: --history is from 1 to %d days"):format(history.MAX_DAYS))
        return 2
      end
    elseif a == "--refresh" then
      refresh = true
    elseif secs then
      timeout_s = tonumber(secs)
      if not timeout_s or timeout_s < 1 or timeout_s > 60 then
        sv.err("testing machines: --timeout is from 1 to 60 seconds")
        return 2
      end
    else
      sv.err("testing machines: unknown argument " .. a)
      sv.err(M.USAGE)
      return 2
    end
  end
  if refresh and not (days and probe) then
    sv.err("testing machines: --refresh goes with --history and without --no-probe")
    return 2
  end
  local getenv = sv.getenv or os.getenv
  local list, problems, unread = sv.list, {}, nil
  if not list then
    list, problems, unread = M.load(M.list_path(getenv))
  end
  for _, p in ipairs(problems) do
    sv.err("testing machines: " .. p)
  end
  local entries = {}
  local mm = sv.metrics
  if not (mm and mm.path) then
    mm = require("testing.metrics").from_env(function(name)
      if name == "TESTING_METRICS" or name == "CI" then
        return nil
      end
      return getenv(name)
    end)
  end
  if mm then
    entries = require("testing.metrics").read(mm.path)
  end
  local now = (sv.now or os.time)()
  if runs_args then
    local got = history.gather(list, { metrics = mm, entries = entries, now = now })
    local doc = history.runs(got.ran, runs_args, now)
    for _, line in ipairs(json and { vim.json.encode(doc) } or history.render_runs(doc)) do
      sv.out(line)
    end
    return 0
  end
  local answers = sv.answers
  if probe and not answers then
    answers = M.ask(list, { timeout_s = timeout_s or M.TIMEOUT_S, getenv = getenv })
  end
  for _, m in ipairs(list) do
    local a = (answers or {})[m.id]
    if a and a.denied then
      sv.err(("testing machines: %s answers but does not let us in: %s"):format(m.id, a.denied))
    end
  end
  local got
  if days then
    -- only a machine that just answered is asked again: a sleeping one costs its time limit once
    local up = vim.tbl_filter(function(m)
      return m.kind ~= "ssh" or ((answers or {})[m.id] or {}).code == 0
    end, list)
    got = history.gather(list, {
      metrics = mm,
      entries = entries,
      now = now,
      refresh = refresh and up or nil,
      timeout_s = timeout_s,
      getenv = getenv,
    })
    list = history.with_this(list, got.ran)
  end
  local wsl_probe = sv.wsl_probe
  if probe and not wsl_probe then
    wsl_probe = function()
      local ok, _, has = pcall(function()
        return require("testing.ci.commit").wsl_probe()
      end)
      return ok and has == true
    end
  end
  -- asked once, however many wsl entries the list has
  local wsl_places, wsl_asked = nil, false
  local function ask_wsl()
    if not wsl_asked then
      wsl_asked = true
      local run, state = M.wsl_run(math.min(M.WSL_S, timeout_s or M.TIMEOUT_S))
      local lane, known = sv.wsl_lane(run)
      wsl_places = require("testing.machines_places").wsl(lane, known and not state.late)
    end
    return wsl_places
  end
  local doc = M.document(list, {
    answers = answers,
    entries = entries,
    now = now,
    probe = probe,
    wsl_probe = wsl_probe,
    own = probe and require("testing.machines_places").own(sv.queue) or nil,
    wsl_places = sv.wsl_lane and ask_wsl or nil,
  })
  doc.unread = unread
  if got and days then
    history.extend(doc, list, got, { now = now, days = days })
  end
  if json then
    sv.out(vim.json.encode(doc))
  else
    for _, line in ipairs(got and days and history.render(doc, days) or M.render(doc)) do
      sv.out(line)
    end
  end
  return 0
end

return M
