-- @cache-allow outside
-- @cache-env REPOS_DIR
-- (the absolute paths here, below `/proc` among them, are read by the bash in WSL; this process never reads them)
---@module 'testing.ci.wsl'
---@brief `testing ci commit --wsl`: the same check in WSL2, about ten times faster than on Windows.
---@description
--- Measured on 2026-11-09 (testing.nvim, the whole suite without a cache, the same PC): 64 s in WSL2 against about
--- 650 s on Windows. Starting processes, the file system and the virus scanner make Windows slow for a suite whose
--- every spec file starts editors; the Linux kernel in the same machine has none of that.
---
--- From Windows, `ci commit <rev>... --wsl` keeps a mirror below `~/.cache/testing-wsl/` in WSL (the Linux file
--- system: a checkout below `/mnt/c` would be as slow as Windows): the repository and its dependencies are cloned once
--- and fetched from the Windows checkouts each time; the dependencies are checked out at their committed HEAD (their
--- uncommitted changes are not seen). A run sees the repositories it needs and no other: its dependencies, the
--- checkouts of the hosted CI at `ci-verified`, and what `ci.reads` of its `.testing.lua` names (`M.script`). In there
--- the ordinary `testing ci commit` runs with the mirror's testing.nvim,
--- and its document `testing-ci-commit/1` comes back to Windows, where the report is printed as without `--wsl`.
---
--- The Windows process writes the metrics line (`os = "wsl"`); it takes no turn in the queue (a check in WSL takes about
--- a minute and must not wait behind a Windows run of ten); inside WSL queue and metrics are off. What is
--- Windows-specific is checked by the windows leg of the hosted CI, not here.

local testing_paths = require("testing.paths")
local M = {}

---The mirror folder inside WSL (`$HOME` there).
M.MIRROR = ".cache/testing-wsl"

---The folder of the checkouts below the mirror folder: the `REPOS_DIR` of a run. (Up to 2026-12 they lay in the mirror
---folder itself; a testing.nvim of that time still uses those, and both take the same lock.)
M.REPOS = ".repos"

---Replaced by a spec: the folder of the Windows checkouts, nil when the environment does not name it.
---@return string|nil
M.repos_dir = function()
  local dir = vim.env.REPOS_DIR
  return dir and dir ~= "" and testing_paths.root(dir) or nil
end

---How long a run in WSL may take once it holds the mirror lock, in milliseconds. The wait for the lock does not count:
---behind a few full checks of other sessions it took two hours (2026-12-07), and a limit that counted it ended the
---check without a verdict (exit 124) while it was still waiting its turn.
M.RUN_LIMIT_MS = 2 * 60 * 60 * 1000

---Where the waiting lines of a run go while it waits (a spec replaces it).
M.waiting_out = io.stderr

---Replaced by a spec: start the bash of WSL with `script` on stdin (`vim.system` options in `opts`).
---@param script string
---@param opts table
---@param on_exit fun(res: vim.SystemCompleted)
---@return vim.SystemObj
M.spawn = function(script, opts, on_exit)
  -- the script on stdin, not as an argument: the Windows command line rewrites quotes and `$(...)` of one long
  -- argument, and the run in WSL then failed to load its own modules
  return require("testing.start")(
    { "wsl.exe", "-e", "bash", "-s" },
    vim.tbl_extend("force", opts, { stdin = script }),
    on_exit
  )
end

---Replaced by a spec: run a bash script in WSL and wait. The clock of `timeout_ms` starts again with every line that
---says the run waits for the mirror lock and when it has taken it (`M.lock_lines`): only the run under the lock is
---limited, its wait is not (each waiting line is shown, so a long wait is seen while it lasts). A run past the limit
---is ended and returns 124 with a line on stderr that says so.
---@param script string
---@param timeout_ms integer
---@return integer code
---@return string stdout
---@return string stderr
M.run_bash = function(script, timeout_ms)
  local err, pending = {}, ""
  local deadline = vim.uv.hrtime() + timeout_ms * 1e6
  local res
  local ok, proc = pcall(M.spawn, script, {
    text = true,
    stderr = function(_, data)
      if not data then
        return
      end
      err[#err + 1] = data
      local lock_said
      pending, lock_said = M.forward_waiting(pending .. data, M.waiting_out)
      if lock_said then
        deadline = vim.uv.hrtime() + timeout_ms * 1e6
      end
    end,
  }, function(r)
    res = r
  end)
  if not ok or not proc then
    return 127, "", tostring(proc)
  end
  while not res do
    local left_ms = math.floor((deadline - vim.uv.hrtime()) / 1e6)
    if left_ms <= 0 then
      pcall(proc.kill, proc, "sigkill")
      vim.wait(10000, function()
        return res ~= nil
      end, 20)
      err[#err + 1] = ("\ntesting: wsl: the run held the mirror lock longer than %d min and was stopped\n"):format(
        math.floor(timeout_ms / 60000)
      )
      return 124, res and res.stdout or "", table.concat(err)
    end
    vim.wait(math.min(left_ms, 1000), function()
      return res ~= nil
    end, 20)
  end
  return res.code or 1, res.stdout or "", table.concat(err)
end

---Hand the lines of the run's stderr that say it waits for the mirror lock (`M.lock_lines`) to `out` now, not when the
---run is over: a wait of an hour must be visible while it lasts; so are the lines about the mirrors
---(`testing: wsl: mirror ...`). The unfinished last line is returned (to be continued by the next chunk), and whether a whole line said the run waits for the lock or has taken it.
---@param text string
---@param out { write: fun(self: any, s: string) }
---@return string rest
---@return boolean lock_said
function M.forward_waiting(text, out)
  local rest, lock_said = text, false
  for line, after in text:gmatch("([^\n]*)\n()") do
    if line:find("testing: wsl: waiting for the mirror lock", 1, true) then
      out:write(line .. "\n")
      lock_said = true
    elseif line:find("testing: wsl: lock waited ", 1, true) then
      lock_said = true
    elseif line:find("testing: wsl: mirror", 1, true) then
      -- what concerns the mirrors is said before the verdict
      out:write(line .. "\n")
    end
    rest = text:sub(after)
  end
  return rest, lock_said
end

---How long the run waited for the mirror lock, from its stderr (`M.lock_lines` says it once the lock is taken), in
---milliseconds; nil when it did not say (no flock in WSL, or the run ended before).
---@param stderr string
---@return integer|nil
function M.lock_wait_ms(stderr)
  local ms = tostring(stderr or ""):match("testing: wsl: lock waited (%d+) ms")
  return ms and tonumber(ms) or nil
end

---Replaced by a spec: git in a Windows checkout; its trimmed stdout, nil when it failed.
---@param dir string
---@param args string[]
---@return string|nil
M.git = function(dir, args)
  local ok, res = pcall(function()
    return require("testing.start")(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait(
      30000
    )
  end)
  if not ok or not res or res.code ~= 0 then
    return nil
  end
  return vim.trim(res.stdout or "")
end

---A linked worktree (`git worktree add`): its `.git` is a file naming the Windows path of the shared repository,
---which git in WSL cannot follow. The mirror then fetches from the shared repository itself, at the worktree's HEAD
---(read here, before the fetch). nil for an ordinary checkout or when git cannot tell.
---@param path string Windows path of the checkout.
---@return { src: string, head: string }|nil
---@return string|nil problem Set when `path` is a linked worktree (its `.git` is a file) that git could not read:
---taken for an ordinary checkout, the mirror ran git in WSL on that `.git` file and ended INFRA with "gitfile does
---not point to a valid repository" (2026-11-28, a git that timed out under full load).
function M.worktree_of(path)
  local args = { "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "HEAD" }
  local function read()
    local l = vim.split(M.git(path, args) or "", "\n", { plain = true })
    if l[1] and l[2] and l[3] and l[3]:match("^%x+$") then
      return l[1], l[2], l[3]
    end
  end
  local gitdir, common, head = read()
  local stat = vim.uv.fs_stat(path .. "/.git")
  local linked = stat ~= nil and stat.type == "file"
  if not gitdir and linked then
    gitdir, common, head = read() -- once more: a git that timed out under load
  end
  if not gitdir then
    if linked then
      return nil,
        ("%s is a linked worktree, but git could not read it (git rev-parse --git-common-dir HEAD failed or timed out); "):format(
          path
        )
          .. "check it with `git -C <it> status`, or `git worktree repair` from its main checkout"
    end
    return nil
  end
  local function key(p)
    return testing_paths.norm((p:gsub("\\", "/"))):lower()
  end
  if key(gitdir) == key(common) then
    return nil
  end
  return { src = testing_paths.norm((common:gsub("\\", "/"))), head = head }
end

---Why the mirror cannot take `path`, or nil: it clones every dependency with git, so a folder without `.git` (an
---unpacked archive, a copy) ends the run only after the wait for the lock, with git's own words. Named here instead,
---with the variable that pointed there.
---@param name string
---@param path string Windows path of the dependency.
---@return string|nil problem
function M.no_checkout(name, path)
  -- a `.git` folder (checkout) or file (linked worktree); what git cannot read in it is told by `M.worktree_of`
  if vim.uv.fs_stat(path .. "/.git") or vim.fn.isdirectory(path) ~= 1 then
    return nil
  end
  local var = require("testing.deps").env_name(name)
  local set = vim.env[var]
  local from = set
      and set ~= ""
      and testing_paths.norm((set:gsub("\\", "/"))):lower() == testing_paths
        .norm((path:gsub("\\", "/")))
        :lower()
      and (", from $" .. var)
    or ""
  return (
    "testing: wsl: %s (%s%s) is no git checkout, it has no .git: the run in WSL clones its dependencies with git. "
    .. "Point $%s at a checkout or worktree, unset it, or check with --no-wsl"
  ):format(path, name, from, var)
end

---A Windows path as WSL sees it (`E:/repos/x` -> `/mnt/e/repos/x`).
---@param path string
---@return string
function M.wsl_path(path)
  -- the backslashes by hand: vim.fs.normalize turns them into slashes only on Windows
  local p = testing_paths.norm((path:gsub("\\", "/")))
  local drive, rest = p:match("^(%a):/(.*)$")
  if drive then
    return ("/mnt/%s/%s"):format(drive:lower(), rest)
  end
  return p
end

---Single-quoted for bash.
---@param s string
---@return string
local function q(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

---Seconds a run waits for the mirror lock before it names the holder (and waits on); a spec sets it lower.
M.LOCK_WAIT_S = 60

---How long (seconds) it then waits between two further lines: a wait of an hour is seen, not flooded.
M.LOCK_REMIND_S = 600

---What a check of the mirror is called in the notes and lines of the others: the repository, the commits, quick or
---full. Only characters a shell line and a note can carry.
---@param repo string
---@param argv string[] The arguments of the inner `ci commit`, its revisions as commit ids.
---@return string
function M.label(repo, argv)
  local kind, commits = "full", {}
  for i, a in ipairs(argv) do
    if a == "--" then
      break
    elseif a == "--quick" then
      kind = "quick"
    elseif a:sub(1, 1) ~= "-" and a:match("^%x+$") and #a == 40 and argv[i - 1] ~= "--base" then
      commits[#commits + 1] = a:sub(1, 8)
    end
    local from, to = a:match("(%x+)%.%.%.?(%x+)$")
    if from and #from == 40 and #to == 40 then
      commits[#commits + 1] = from:sub(1, 8) .. ".." .. to:sub(1, 8)
    end
  end
  local more = #commits > 3 and (" and %d more"):format(#commits - 3) or ""
  local which = #commits > 0
      and ("@" .. table.concat(commits, ",", 1, math.min(3, #commits)) .. more)
    or ""
  return ((repo .. which .. " " .. kind):gsub("[^%w%._@, %-]", "_"))
end

---The lines that take the mirror lock (`$M/.lock`, fd 9) and clean up behind the run: `$M` is set before them.
---
---The lock is held by this shell alone. Every command started under it gets `9>&-` (`M.run_line`, the mirror calls):
---a child that inherited fd 9 would hold the lock as long as it lives, and on 2026-11-22 one orphaned, stopped sheet
---child (a detached `nvim --embed`, out of reach of any process-group kill) held it for an hour while every `--wsl`
---check of every session waited in `flock 9`.
---
---Every process of a run carries `TESTING_WSL_RUN=$M` in its environment (detached children inherit it too). With the
---lock taken, no other run of this mirror is alive, so a process that still carries the marker is an orphan of an
---earlier run (one whose shell was killed before its exit trap ran): it is ended (`SIGCONT`, `SIGKILL`) before
---anything is checked out, and the run's own leftovers are ended the same way when the shell exits.
---
---A check that finds the lock taken says so at once, again after `M.LOCK_WAIT_S` and then every `M.LOCK_REMIND_S`: who
---holds it (what the check is, `M.label`, and for how long, from its note `$M/.hold.<pid>`; a process without a note
---with pid, state and command line) and the other waiting checks, the longest waiting first (`$M/.wait.<pid>`).
---`flock` hands the lock to any of them, so no place in a line is told.
---@param label? string What this check is called (`M.label`).
---@return string[]
function M.lock_lines(label)
  return {
    -- only while this shell holds the lock: without flock another check of the mirror may be running, and what carries
    -- the marker may be its
    "testing_wsl_locked=0",
    "testing_wsl_label=" .. q(label or "a check"),
    "testing_wsl_sweep() {",
    '  [ "$testing_wsl_locked" = 1 ] || return 0',
    -- one grep over every environment (NUL-separated entries), not a process per process
    '  for e in $(grep -lzxF "TESTING_WSL_RUN=$M" /proc/[0-9]*/environ 2>/dev/null); do',
    '    p="${e#/proc/}"; p="${p%/environ}"',
    '    [ "$p" = "$$" ] && continue',
    '    kill -CONT "$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null',
    "  done",
    "}",
    -- the holder from the fd tables, not /proc/locks: the lock is taken by the flock program, which has ended since,
    -- and a lock of a pid that is gone is not listed there. A check that waits has fd 9 too (and so has its flock
    -- child): it says so with `$M/.wait.<pid>` while it waits, and is counted, not named.
    -- called with fd 9 closed (`9>&-`): what it starts would else be seen with the lock file open by a second check
    -- that looks at the same time, and named as a holder
    -- the note `$1`: since when (seconds) and what; prints it with its age
    "testing_wsl_note() {",
    '  read -r since what 2>/dev/null < "$1" || return 1',
    '  case "$since" in ""|*[!0-9]*) return 1;; esac',
    '  age=$(( $(date +%s) - since )); [ "$age" -lt 0 ] && age=0',
    '  if [ "$age" -lt 120 ]; then age="$age s"; else age="$((age / 60)) min"; fi',
    "}",
    "testing_wsl_holder() {",
    '  h=""; w=0; x=""; seen=" "',
    -- the fd table names the file with every link on the way resolved (a home reached through a link)
    '  lock="$(cd "$M" 2>/dev/null && pwd -P)/.lock"',
    -- one find over every fd table, not a readlink per descriptor
    '  for f in $(find /proc/[0-9]*/fd -maxdepth 1 -lname "$lock" 2>/dev/null); do',
    '    p="${f#/proc/}"; p="${p%%/*}"',
    '    case "$seen" in *" $p "*) continue;; esac',
    '    seen="$seen$p "',
    '    [ "$p" = "$$" ] && continue',
    '    [ "$(ps -o comm= -p "$p" 2>/dev/null)" = flock ] && continue',
    '    if [ -e "$M/.wait.$p" ]; then',
    "      w=$((w + 1))",
    '      testing_wsl_note "$M/.wait.$p" && x="$x$since $what for $age\n"',
    "      continue",
    "    fi",
    '    if testing_wsl_note "$M/.hold.$p"; then h="$h${h:+; }$p $what for $age"; continue; fi',
    -- a subshell of a check (`$(date)`) has its fd 9 for a moment: the check itself is the one to name
    '    q="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d " ")"',
    '    { [ -e "$M/.wait.$q" ] || [ -e "$M/.hold.$q" ]; } && continue',
    '    s="$(ps -o pid=,stat=,args= -p "$p" 2>/dev/null | cut -c1-200)"',
    '    [ -n "$s" ] && h="$h${h:+; }$s"',
    "  done",
    '  x="$(printf "%s" "$x" | sort -n | cut -d" " -f2- | paste -sd";" - | sed "s/;/; /g")"',
    "  s=$(( (10#$(testing_wsl_cs) - 10#$testing_wsl_t0) / 100 ))",
    '  echo "testing: wsl: waiting for the mirror lock $M/.lock ($s s), held by: ${h:-?} ($w other check(s) waiting${x:+: $x})" >&2',
    "}",
    "if command -v flock >/dev/null 2>&1; then",
    -- how long the check waits for the lock: the Windows side writes it into the metrics line (`lock_wait_ms`).
    -- Measured on the monotonic clock of /proc/uptime (centiseconds, read by the shell itself), never the wall clock:
    -- `date` once said 664 ms for a wait that `flock -w 1` had already timed out once (hosted ubuntu, 2026-12-07,
    -- three runs), a wall clock set back while the check waited. `10#`: an uptime part with a leading 0 is no octal
    '  testing_wsl_cs() { read -r testing_wsl_up _ < /proc/uptime; echo "${testing_wsl_up%.*}${testing_wsl_up#*.}"; }',
    "  testing_wsl_t0=$(testing_wsl_cs)",
    -- the note before the lock file is opened: from then on another check sees this one
    "  trap 'rm -f \"$M/.wait.$$\"' EXIT",
    '  echo "$(date +%s) $testing_wsl_label" > "$M/.wait.$$"',
    '  exec 9>"$M/.lock"',
    "  if ! flock -n 9; then",
    "    testing_wsl_holder 9>&-",
    "    testing_wsl_next=" .. M.LOCK_WAIT_S,
    '    until flock -w "$testing_wsl_next" 9; do',
    "      testing_wsl_holder 9>&-; testing_wsl_next=" .. M.LOCK_REMIND_S,
    "    done",
    "  fi",
    '  echo "$(date +%s) $testing_wsl_label" > "$M/.hold.$$"',
    '  rm -f "$M/.wait.$$"',
    '  echo "testing: wsl: lock waited $(( (10#$(testing_wsl_cs) - 10#$testing_wsl_t0) * 10 )) ms" >&2',
    -- the note of a check killed while it waited: its pid may be the holder's one day, which would then be counted
    -- instead of named
    '  for f in "$M"/.wait.* "$M"/.hold.*; do [ -e "$f" ] && [ ! -d "/proc/${f##*.}" ] && rm -f "$f"; done',
    "  testing_wsl_locked=1",
    "fi",
    "testing_wsl_sweep",
    "trap 'testing_wsl_sweep; rm -f \"$M/.hold.$$\"' EXIT",
    "trap 'exit 129' HUP",
    "trap 'exit 130' INT",
    "trap 'exit 143' TERM",
  }
end

---The checks of the mirror that run or wait right now, from their notes (`M.lock_lines`), the running one first, then by
---the time they began to wait. Asked of WSL only when a distribution runs already: a question must not start one.
---@param run? fun(cmd: string[], stdin?: string): string|nil Replaced by a spec: the stdout of a command, nil when it failed.
---@return Testing.Queue.Entry[]
---@return boolean known Whether WSL answered; false: the empty list says nothing.
function M.lane(run)
  run = run
    or function(cmd, stdin)
      local ok, res = pcall(function()
        return require("testing.start")(cmd, { text = true, stdin = stdin }):wait(5000)
      end)
      return ok and res.code == 0 and res.stdout or nil
    end
  -- `wsl.exe -e` below runs in the default distribution and would start it: ask only when that one runs already
  -- (another one, `docker-desktop`, running says nothing). The lists are UTF-16; the default is the line marked `*` of
  -- the verbose list (the word "Default" of the plain one is translated, the star is not).
  local function plain(text)
    return (text or ""):gsub("%z", ""):gsub("\255\254", ""):gsub("\r", "")
  end
  local default = plain(run({ "wsl.exe", "--list", "--verbose" })):match("\n?%s*%*%s+([^%s]+)")
  if not default then
    return {}, false
  end
  local alive = false
  for name in plain(run({ "wsl.exe", "--list", "--running", "--quiet" })):gmatch("[^\n]+") do
    alive = alive or vim.trim(name) == default
  end
  if not alive then
    return {}, true
  end
  local text = run({ "wsl.exe", "-e", "bash", "-s" }, table.concat({
    'cd "$HOME/' .. M.MIRROR .. '" 2>/dev/null || exit 0',
    "for f in .hold.* .wait.*; do",
    '  [ -e "$f" ] || continue',
    '  p="${f##*.}"; [ -d "/proc/$p" ] || continue',
    '  read -r since what 2>/dev/null < "$f"; s="${f#.}"',
    '  echo "${s%%.*} $p $since $what"',
    "done",
  }, "\n") .. "\n")
  local out = {}
  for state, pid, since, what in (text or ""):gmatch("(%a+) (%d+) (%d+) ([^\r\n]*)") do
    out[#out + 1] = {
      lane = "wsl",
      state = state == "hold" and "running" or "waiting",
      pid = tonumber(pid),
      since = tonumber(since),
      what = what,
    }
  end
  table.sort(out, function(a, b)
    if a.state ~= b.state then
      return a.state == "running"
    end
    return a.since == b.since and a.pid < b.pid or a.since < b.since
  end)
  return out, text ~= nil
end

---A command run under the lock: marked as the run's (`TESTING_WSL_RUN`) and without fd 9 (see `M.lock_lines`).
---@param cmd string
---@return string
function M.run_line(cmd)
  return ('env TESTING_WSL_RUN="$M" %s 9>&-'):format(cmd)
end

---The third-party checkouts the hosted CI pins (`ci.workflow.checkouts` with a 40-hex `ref`), which the mirror lays
---out at their pins: the WSL distribution has no such copies, or old ones (filetree.nvim's neo-tree suites ran n/a,
---gitsuite.nvim's sheet against a gitsigns of June). A checkout at `ci-verified` (a repository of the owner) is not
---pinned and not mirrored. Nothing on a project without `ci.workflow`, an untrusted one, or one that does not validate.
---@param root string The repository (Windows path).
---@return { repo: string, ref: string, name: string }[]
function M.pins(root)
  local ok, loaded = pcall(require("testing.config.project").load, root)
  local ci = ok and not loaded.error and loaded.config.ci
  if type(ci) ~= "table" or type(ci.workflow) ~= "table" then
    return {}
  end
  local cfg = require("testing.ci.workflow").validate(ci.workflow)
  local pins = {}
  for _, c in ipairs(cfg and cfg.checkouts or {}) do
    if c.ref:match("^" .. ("%x"):rep(40) .. "$") then
      pins[#pins + 1] = { repo = c.repo, ref = c.ref:lower(), name = c.repo:match("/(.+)$") }
    end
  end
  return pins
end

---The repositories a run of `root` reads besides its dependencies: `ci.reads` of its `.testing.lua`, and the checkouts
---the hosted CI lays out for it at a branch (`ci.workflow.checkouts`; the pinned ones are `M.pins`).
---@param root string The repository (Windows path).
---@return string[] declared `ci.reads`.
---@return string[] hosted The names of the unpinned checkouts.
function M.reads(root)
  local ok, loaded = pcall(require("testing.config.project").load, root)
  local ci = ok and not loaded.error and loaded.config.ci
  if type(ci) ~= "table" then
    return {}, {}
  end
  local declared = require("testing.ci.schema").reads(ci.reads) or {}
  local cfg = type(ci.workflow) == "table" and require("testing.ci.workflow").validate(ci.workflow)
  local hosted = {}
  for _, c in ipairs(cfg and cfg.checkouts or {}) do
    if not c.ref:match("^" .. ("%x"):rep(40) .. "$") then
      hosted[#hosted + 1] = c.repo:match("/(.+)$")
    end
  end
  return declared, hosted
end

---The checkouts directly below the Windows `REPOS_DIR` (a `.git` folder; a linked worktree is a copy and left out).
---@return table<string, string> name -> Windows path
function M.checkouts()
  local dir, found = M.repos_dir(), {}
  if dir then
    for name in testing_paths.dir(dir) do
      local stat = vim.uv.fs_stat(dir .. "/" .. name .. "/.git")
      if stat and stat.type == "directory" and require("testing.deps").is_valid_name(name) then
        found[name] = dir .. "/" .. name
      end
    end
  end
  return found
end

---The commit ids among the options of the inner `ci commit` (before a `--`): the revisions, `--base`, both ends of
---`--range`, as the Windows side resolved them. Each once, in order.
---@param argv string[]
---@return string[]
function M.commit_ids(argv)
  local hex40 = ("%x"):rep(40)
  local ids, seen = {}, {}
  for _, a in ipairs(argv) do
    if a == "--" then
      break
    end
    for id in a:gmatch("%f[%x]" .. hex40 .. "%f[^%x]") do
      if not seen[id] then
        seen[id] = true
        ids[#ids + 1] = id
      end
    end
  end
  return ids
end

---What the script says when the mirrors are being brought up to date, and when the check itself starts.
M.PHASE_SYNC = "testing: wsl: phase: mirror sync"
M.PHASE_CHECK = "testing: wsl: phase: check"

---What the script says after the run, followed by the names: repositories the run read below `REPOS_DIR` that are
---neither dependencies nor named in `ci.reads`.
M.UNDECLARED = "testing: wsl: undeclared read: "

---The repositories a run read without declaring them, from what it printed.
---@param err string
---@return string[]
function M.undeclared(err)
  local names = ("\n" .. (err or "")):match("\n" .. vim.pesc(M.UNDECLARED) .. "([^\n]*)")
  return names and vim.split(vim.trim(names), "%s+") or {}
end

---Is `dir` a repository the run in WSL did not declare (a link in the run's `REPOS_DIR`, `watch_others`)? Asked without
---following the link: a look of the runner's own that can do without the folder must not count as a read.
---@param dir string
---@return boolean
function M.is_undeclared(dir)
  if not dir:find("/" .. M.MIRROR .. "/" .. M.REPOS .. "/", 1, true) then
    return false
  end
  local stat = vim.uv.fs_lstat(dir)
  return stat ~= nil and stat.type == "link"
end

---How long the sync of the mirrors took and how many there were, from what the run printed.
---@param err string
---@return { seconds: integer, mirrors: integer }|nil
function M.sync_of(err)
  local secs, n = (err or ""):match("the mirror sync took (%d+) s, (%d+) mirror")
  return secs and { seconds = tonumber(secs), mirrors = tonumber(n) } or nil
end

---The phase a run in WSL ended in, from what it printed: `waiting for the lock` (nothing said yet), `mirror sync` or
---`check`.
---@param err string
---@return string
function M.phase_of(err)
  err = err or ""
  if err:find(M.PHASE_CHECK, 1, true) then
    return "check"
  elseif err:find(M.PHASE_SYNC, 1, true) then
    return "mirror sync"
  end
  return "waiting for the lock"
end

---The bash script that syncs the mirror and runs `ci commit` there.
---@param o { repo: string, root: string, deps: table<string, string>, argv: string[], json: string, worktrees?: table<string, { src: string, head: string }>, reads?: table<string, string>, others?: string[], own?: string, pins?: { repo: string, ref: string, name: string }[] }
---`repo` the directory name, `root` its Windows path, `deps` name -> Windows path, `argv` the arguments of the inner
---`ci commit`, `json` where the document goes (a Windows path), `worktrees` name -> `M.worktree_of` of the checkouts
---that are linked worktrees, `reads` name -> Windows path of the repositories the run only reads, `others` the names of
---the repositories it did not declare, `own` the name of the repository `root` is a worktree of, `pins` the pinned
---third-party checkouts (`M.pins`).
---@return string
function M.script(o)
  local worktrees = o.worktrees or {}
  local lines = {
    "set -u",
    -- tools installed for the user without sudo (stylua, luacheck): a shell started by wsl.exe reads no profile
    'export PATH="$HOME/.local/bin:$PATH"',
    'M="$HOME/' .. M.MIRROR .. '"',
    'W="$M/' .. M.REPOS .. '"',
    'mkdir -p "$M"',
  }
  -- one check at a time per mirror: a second one would check the dependencies out under the running suite
  vim.list_extend(lines, M.lock_lines(M.label(o.own or o.repo, o.argv)))
  -- the phases, so that an end without a verdict says where it was (`M.phase_of`): the sync of the mirrors and the
  -- check itself are told apart, and the time of the first is not the time of the second
  vim.list_extend(lines, {
    "t_sync=$(date +%s)",
    'echo "' .. M.PHASE_SYNC .. '" >&2',
    "fetch_win() {",
    -- HEAD too: a detached HEAD of the Windows checkout is on no branch
    '  git -C "$W/$1" -c core.autocrlf=false fetch -q --force "$2" "+refs/heads/*:refs/remotes/win/*" '
      .. '"+HEAD:refs/remotes/win/HEAD"',
    "}",
    "sync() {",
    '  if [ ! -d "$W/$1/.git" ]; then git -c core.autocrlf=false clone -q "$2" "$W/$1" || return 1; fi',
    -- a mirror that cannot fetch (seen: "possible repository corruption" of fzf-lua, 2026-11-25) is cloned again,
    -- not left to end every check with "cannot mirror"; it is a cache of the Windows checkout, nothing is lost
    '  fetch_win "$1" "$2" && return 0',
    '  echo "testing: wsl: the mirror of $1 could not fetch: cloned again" >&2',
    '  rm -rf "$W/$1" && git -c core.autocrlf=false clone -q "$2" "$W/$1" && fetch_win "$1" "$2" || return 1',
    "}",
    -- HEAD is read BEFORE the fetch: another session committing in between would else name a commit not fetched
    "head_of() {",
    '  h="$(git -C "$2" rev-parse HEAD)" || return 1',
    '  sync "$1" "$2" || return 1',
    '  git -C "$W/$1" -c core.autocrlf=false checkout -q --force --detach "$h" || return 1',
    "}",
    -- a linked worktree: the shared repository as the source, the HEAD the Windows side read (a commit on no
    -- branch is fetched by its id)
    "head_at() {",
    '  sync "$1" "$2" || return 1',
    '  git -C "$W/$1" cat-file -e "$3^{commit}" 2>/dev/null '
      .. '|| git -C "$W/$1" -c core.autocrlf=false fetch -q "$2" "$3" || return 1',
    '  git -C "$W/$1" -c core.autocrlf=false checkout -q --force --detach "$3" || return 1',
    "}",
    -- a commit the inner check names (`--base`, `--range`, a revision): the Windows side resolved it there, but the
    -- mirror fetches only the branches and HEAD, so a commit only on a remote-tracking ref (`origin/main` fetched,
    -- the local main not pulled: hover.nvim, 2026-11-30) is fetched by its id
    "have() {",
    '  git -C "$W/$1" cat-file -e "$3^{commit}" 2>/dev/null && return 0',
    '  git -C "$W/$1" -c core.autocrlf=false fetch -q "$2" "$3" 2>/dev/null '
      .. '&& git -C "$W/$1" cat-file -e "$3^{commit}" 2>/dev/null && return 0',
    '  echo "testing: wsl: commit $3 is not in the checkout of $1 ($2), the mirror cannot fetch it;'
      .. ' git fetch there, or check with --no-wsl" >&2',
    "  return 1",
    "}",
    -- a pinned third-party checkout (`M.pins`): one clone per repository below `$M/.pins/<owner>/<name>`, fetched from
    -- GitHub once, and one worktree per pin beside it (`<name>@<sha>`), kept for the next check
    "pin() {",
    '  c="$M/.pins/$1"; d="$c@$2"',
    '  [ "$(git -C "$d" rev-parse HEAD 2>/dev/null)" = "$2" ] && return 0',
    '  if [ ! -d "$c/.git" ]; then',
    '    rm -rf "$c"',
    '    git -c core.autocrlf=false clone -q --no-checkout "${TESTING_WSL_PIN_BASE:-https://github.com}/$1" "$c" '
      .. "|| return 1",
    "  fi",
    '  git -C "$c" cat-file -e "$2^{commit}" 2>/dev/null || git -C "$c" fetch -q origin "$2" || return 1',
    '  rm -rf "$d"; git -C "$c" worktree prune',
    '  git -C "$c" -c core.autocrlf=false worktree add -q --detach "$d" "$2" || return 1',
    "}",
    -- a repository the run only reads (`ci.reads`, a `ci-verified` checkout): fetched only when its HEAD moved
    "read_of() {",
    '  h="$(git -C "$2" rev-parse HEAD)" || return 1',
    '  [ "$(git -C "$W/$1" rev-parse HEAD 2>/dev/null)" = "$h" ] '
      .. '&& git -C "$W/$1" -c core.autocrlf=false checkout -q --force --detach "$h" && return 0',
    '  head_of "$1" "$2"',
    "}",
    -- the folder the run sees as `REPOS_DIR`: only the checkouts it needs (`$1`, blank-separated). Whatever another
    -- check left there goes to `$M/.idle` and comes back by a rename when it is needed again. A run used to see (and
    -- bring up to date, over the slow mount) every copy any check had ever made: 504 of them on 2026-12-22.
    "place() {",
    '  mkdir -p "$W" "$M/.idle"',
    '  for d in "$W"/*; do',
    '    if [ -L "$d" ]; then rm -f "$d"; continue; fi',
    '    [ -d "$d" ] || continue',
    '    n="${d##*/}"',
    '    case " $1 " in *" $n "*) continue;; esac',
    '    rm -rf "$M/.idle/$n"; mv "$d" "$M/.idle/$n"',
    "  done",
    "  for n in $1; do",
    '    if [ ! -e "$W/$n" ] && [ -d "$M/.idle/$n" ]; then mv "$M/.idle/$n" "$W/$n"; fi',
    "  done",
    "}",
    -- every other repository of the machine (`$1`) is a link to nowhere: a build that reads one finds nothing there,
    -- never an old copy, and the kernel notes the read in the access time of the link (following it does, listing the
    -- folder does not; relatime: a link younger than its last access is always noted). `undeclared` names them after
    -- the run. The probe says whether the file system notes it at all.
    "watch_others() {",
    '  for n in $1; do [ -e "$W/$n" ] || ln -s "$M/.undeclared/$n" "$W/$n"; done',
    '  rm -f "$M/.probe"; ln -s "$M/.undeclared/probe" "$M/.probe"; sleep 0.05; [ -e "$M/.probe" ]',
    '  [ -n "$(followed "$M/.probe" -maxdepth 0)" ] '
      .. '|| echo "testing: wsl: mirror: this file system does not note a read of a link:'
      .. ' a repository missing in ci.reads would not be named" >&2',
    "}",
    -- the links that were followed since they were made, one name per line
    "followed() {",
    '  find "$@" -type l -lname "$M/.undeclared/*" -printf \'%A@ %T@ %f\\n\' '
      .. '| awk \'($1 "") > ($2 "") { print $3 }\' | sort',
    "}",
    "undeclared() {",
    '  u="$(followed "$W" -maxdepth 1 | tr "\\n" " ")"',
    '  [ -z "$u" ] || echo "' .. M.UNDECLARED .. '${u% }" >&2',
    "}",
  })
  ---@param name string
  ---@param path string Windows path of the checkout.
  ---@param how? string The shell function for an ordinary checkout (default `head_of`).
  local function mirror(name, path, how)
    local wt = worktrees[name]
    local fail = ("{ echo %s >&2; exit 3; }"):format(q("testing: wsl: cannot mirror " .. name))
    -- `9>&-`: git may leave a background `gc --auto` behind, which must not hold the lock
    if not wt then
      lines[#lines + 1] = ("%s %s %s 9>&- || %s"):format(
        how or "head_of",
        q(name),
        q(M.wsl_path(path)),
        fail
      )
      return
    end
    local src = M.wsl_path(wt.src)
    lines[#lines + 1] = ("[ -d %s ] || { echo %s >&2; exit 3; }"):format(
      q(src),
      q(("testing: wsl: %s is a worktree of %s, which WSL cannot reach"):format(name, wt.src))
    )
    lines[#lines + 1] = ("head_at %s %s %s 9>&- || %s"):format(q(name), q(src), q(wt.head), fail)
  end
  local names = vim.tbl_keys(o.deps)
  table.sort(names)
  local reads = vim.tbl_filter(function(name)
    return not o.deps[name] and name ~= o.repo
  end, vim.tbl_keys(o.reads or {}))
  table.sort(reads)
  local wanted = vim.list_extend(vim.list_extend(vim.deepcopy(names), reads), { o.repo })
  lines[#lines + 1] = ("place %s"):format(q(table.concat(wanted, " ")))
  for _, name in ipairs(names) do
    mirror(name, o.deps[name])
  end
  for _, name in ipairs(reads) do
    mirror(name, o.reads[name], "read_of")
  end
  -- the repository at the Windows HEAD as well: `--since` and the worktrees start from the mirror's HEAD
  mirror(o.repo, o.root)
  local repo_src = worktrees[o.repo] and M.wsl_path(worktrees[o.repo].src) or M.wsl_path(o.root)
  for _, sha in ipairs(M.commit_ids(o.argv)) do
    lines[#lines + 1] = ("have %s %s %s 9>&- || exit 3"):format(q(o.repo), q(repo_src), q(sha))
  end
  -- the pins reach the specs as `$<NAME>_DIR` (asked first by testing.deps and by the suites that look on their own):
  -- the inner check runs every commit in a worktree of its own, where no `.deps/` of the mirror would be seen. A pin
  -- that cannot be fetched (no network) is said, and the check runs as before without it.
  for _, p in ipairs(o.pins or {}) do
    lines[#lines + 1] = ('pin %s %s 9>&- && export %s="$M/.pins/%s@%s" || echo %s >&2'):format(
      q(p.repo),
      q(p.ref),
      require("testing.deps").env_name(p.name),
      p.repo,
      p.ref,
      q(
        ("testing: wsl: the pinned checkout %s@%s could not be fetched; the check runs without it"):format(
          p.repo,
          p.ref:sub(1, 7)
        )
      )
    )
  end
  local args = {}
  for _, a in ipairs(o.argv) do
    args[#args + 1] = q(a)
  end
  -- a worktree is the repository it belongs to, for a build that looks itself up below REPOS_DIR
  if o.own and not vim.tbl_contains(wanted, o.own) then
    lines[#lines + 1] = ('ln -s "$W"/%s "$W"/%s'):format(q(o.repo), q(o.own))
  end
  lines[#lines + 1] = ("watch_others %s"):format(q(table.concat(o.others or {}, " ")))
  lines[#lines + 1] = ('echo "%s (the mirror sync took $(( $(date +%%s) - t_sync )) s, %d mirror(s))" >&2'):format(
    M.PHASE_CHECK,
    #wanted
  )
  lines[#lines + 1] = ('cd "$W"/%s || exit 3'):format(q(o.repo))
  -- the queue and the metrics are the Windows process's, and so is the export the hubs read: written from in here it
  -- would see only the WSL state (a handful of runs, no cases) and replace the full export of Windows (WSLENV can
  -- hand the variables down); the Windows process exports after the check, from its own state
  -- the mirror is the user's own code (trusted)
  -- the options of `ci commit` before the given arguments: after a `--` they would be the suite's
  -- a configuration of its own: the runner (`-u NONE` keeps stdpath("config") on the runtimepath) must not see the
  -- user's nvim configuration of the distribution, whose `lua/lib` shadowed lib.nvim's `lib` in specs that run in it
  lines[#lines + 1] = 'mkdir -p "$M/.xdg-config"'
  -- no `exec`: the shell holds the lock and ends what the run left behind (`M.lock_lines`)
  lines[#lines + 1] = M.run_line(
    (
      'env -u REPOS_DIR -u TESTING_EXPORT_DIR -u TESTING_EXPORT_REPOS_ROOT TESTING_QUEUE=off TESTING_METRICS=off TESTING_TRUST=1 REPOS_DIR="$W" XDG_CONFIG_HOME="$M/.xdg-config" '
      .. 'nvim -n -i NONE --headless -u NONE -l "$W/testing.nvim/scripts/testing.lua" ci commit '
      .. '--root=. --no-agent --json="$(wslpath -u %s)" %s'
    ):format(q(o.json), table.concat(args, " "))
  )
  lines[#lines + 1] = "rc=$?"
  lines[#lines + 1] = "undeclared"
  lines[#lines + 1] = "exit $rc"
  return table.concat(lines, "\n") .. "\n"
end

---Which dependency checkouts stand behind what the hosted CI takes (`testing.behind`)? The mirror follows the HEAD of
---the Windows checkout, so a checkout nobody pulled runs the check with an old dependency, and a finding fixed there
---looks like a regression.
---@param deps table<string, string> name -> Windows path of the checkout.
---@return string[] lines One per checkout that lies behind, sorted by name.
function M.behind(deps)
  local lines = {}
  for _, e in ipairs(require("testing.behind").find(deps)) do
    lines[#lines + 1] = (
      "testing: wsl: %s is %d commit(s) behind %s (%s at %s, the checkout at %s): the run uses the old one; "
      .. "git -C %s pull brings it up"
    ):format(e.name, e.count, e.ref, e.ref, e.tip:sub(1, 7), e.head:sub(1, 7), e.dir)
  end
  return lines
end

---Run `ci commit` in WSL and hand back its document.
---@param root string The repository (Windows path).
---@param argv string[] The arguments of the inner `ci commit` (revisions, `--quick`, `-- <suite options>`, ...).
---@param deps table<string, string> name -> Windows path of every dependency, testing.nvim and lib.nvim included.
---@return table|nil doc `testing-ci-commit/1`
---@return string|nil problem
---@return integer|nil lock_ms How long the run waited for the mirror lock.
---@return { sync?: { seconds: integer, mirrors: integer }, undeclared: string[] }|nil info
function M.run(root, argv, deps)
  local json = testing_paths.norm(vim.fn.tempname()) .. "-wsl-commit.json"
  local repo = vim.fs.basename(root)
  local checkouts = M.checkouts()
  local declared, hosted = M.reads(root)
  local reads = {}
  for _, name in ipairs(hosted) do
    reads[name] = checkouts[name]
  end
  for _, name in ipairs(declared) do
    reads[name] = checkouts[name]
    if not checkouts[name] and not deps[name] and name ~= repo then
      io.stderr:write(
        ("testing: wsl: ci.reads names %s, but there is no such checkout below REPOS_DIR (%s): the run goes without it\n"):format(
          name,
          M.repos_dir() or "not set"
        )
      )
    end
  end
  local dep_names = vim.tbl_keys(deps)
  table.sort(dep_names)
  for _, name in ipairs(dep_names) do
    local problem = name ~= repo and M.no_checkout(name, deps[name]) or nil
    if problem then
      return nil, problem
    end
  end
  local worktrees = {}
  for name, path in pairs(vim.tbl_extend("force", deps, { [repo] = root })) do
    local wt, problem = M.worktree_of(path)
    if problem then
      return nil, problem
    end
    worktrees[name] = wt
  end
  -- the repository a worktree belongs to: `<own>/.git` is the shared repository
  local own ---@type string|nil
  local shared = worktrees[repo] and worktrees[repo].src
  if shared and vim.fs.basename(shared) == ".git" then
    local name = vim.fs.basename(vim.fs.dirname(shared))
    own = require("testing.deps").is_valid_name(name) and name or nil
  end
  -- a declared name without a checkout is watched too: the run then says that it did read it
  local known = vim.tbl_keys(checkouts)
  for _, name in ipairs(declared) do
    if not checkouts[name] then
      known[#known + 1] = name
    end
  end
  local others = vim.tbl_filter(function(name)
    return not deps[name] and not reads[name] and name ~= repo and name ~= own
  end, known)
  table.sort(others)
  local script = M.script({
    repo = repo,
    root = root,
    deps = deps,
    argv = argv,
    json = json,
    worktrees = worktrees,
    reads = reads,
    others = others,
    own = own,
    pins = M.pins(root),
  })
  -- before the run: a stale checkout (a dependency, or one the run only reads) is named first, not found later behind
  -- a REGRESSION
  for _, line in ipairs(M.behind(vim.tbl_extend("force", reads, deps))) do
    io.stderr:write(line .. "\n")
  end
  local code, _, err = M.run_bash(script, M.RUN_LIMIT_MS)
  local f = io.open(json, "rb")
  local text = f and f:read("*a")
  if f then
    f:close()
    os.remove(json)
  end
  local ok, doc = pcall(vim.json.decode, text or "")
  if not ok or type(doc) ~= "table" then
    return nil,
      ("the run in WSL left no document (exit %d, in the phase %s)%s"):format(
        code,
        M.phase_of(err),
        err ~= "" and (": " .. vim.trim(err):sub(-600)) or ""
      )
  end
  return doc, nil, M.lock_wait_ms(err), { sync = M.sync_of(err), undeclared = M.undeclared(err) }
end

return M
