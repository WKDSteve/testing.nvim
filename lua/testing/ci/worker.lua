-- @cache-allow outside
-- @cache-env GIT_SSH_COMMAND
-- (the absolute paths and the `~` in here are places on the worker; this process never reads them)
---@module 'testing.ci.worker'
---@brief `testing ci commit --on=<machine>`: the same check on a Linux machine reached over SSH.
---@description
--- Made after `testing.ci.wsl`: a mirror below `~/.cache/testing-remote/` on the machine (the account's home; nothing
--- of the account's other folders is touched), a check of one repository with its dependencies, and the document
--- `testing-ci-commit/1` back, printed here as without `--on`. What differs from WSL2:
---
--- * The commits get there by `git push` over SSH (`M.push`): the checked commits and the base, the HEAD of every
---   dependency; only what is committed. The refs they are pushed to (`refs/testing/<n>`) are forced, so they do not pile up.
--- * Which repositories may go there is the machine's `allow` list (`testing.machines`): a name that is not on it is
---   refused before anything is sent. A private repository never gets to a worker by a forgotten line.
--- * The machine checks the signature of every checked commit against the device registry (`$TESTING_ALLOWED_SIGNERS`,
---   an `allowed_signers` file, sent along with the script) before the run takes a place: an unsigned or foreign commit
---   is refused (exit 42 in the script, INFRA here with the reason). No signing key is ever on the machine, no token.
--- * A machine that sleeps and has a `wake` entry is woken first (`machines.reach`); one that does not answer ends the run
---   with a plain message (INFRA), never with a verdict.
--- * One run per place: `slots` lock files (`lock`, `lock.2`, ...) below the home, the run waits for a free one.
---
--- How the machine is reached is the plain `ssh` of the PC, Tailscale SSH or an OpenSSH key (docs/CI.md, Machines). The
--- remote commands are `sh -s`, `bash -s` and, for the push, `git-receive-pack`; a forced `command=` that knows only one
--- of them breaks the others. Host, user, port and paths of the list reach `ssh` as separate
--- arguments after a check (`machines.validate`), never a shell on this side; on the machine every name in the script
--- is a validated repository name or a commit id.

local machines = require("testing.machines")
local exec = require("testing.machines_exec")

local M = {}

---The mirror folder on the machine (below its `$HOME`).
M.MIRROR = ".cache/testing-remote"

---How long a run may take once it has a place, in milliseconds; the wait for a place does not count.
M.RUN_LIMIT_MS = exec.RUN_LIMIT_MS

---The exit code of the script for a refusal (a missing tool, an unsigned commit); no document comes back.
M.EXIT_REFUSED = 42

M.DOC_BEGIN = "@@testing-doc-begin"
M.DOC_END = "@@testing-doc-end"

---What stands before each line of the run's log that the script hands over when there is no document.
M.LOG = "testing: log: "
M.SAY = exec.SAY

---Single-quoted for bash.
---@param s string
---@return string
local function q(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

---The repositories of a run that the machine's `allow` list does not name.
---@param m table
---@param names string[]
---@return string[] refused
function M.not_allowed(m, names)
  if m.allow == "all" then
    return {}
  end
  local refused = {}
  local allowed = {}
  for _, n in ipairs(type(m.allow) == "table" and m.allow or {}) do
    allowed[n] = true
  end
  for _, n in ipairs(names) do
    if not allowed[n] then
      refused[#refused + 1] = n
    end
  end
  table.sort(refused)
  return refused
end

---The URL a repository is pushed to: `ssh://[user@]host[:port]/~/<mirror>/repos/<name>` (git's `/~/` is the home).
---@param m table A checked machine.
---@param name string A checked repository name.
---@return string
function M.url(m, name)
  local host = m.host:find(":", 1, true) and ("[" .. m.host .. "]") or m.host
  return ("ssh://%s%s%s/~/%s/repos/%s"):format(
    m.user and (m.user .. "@") or "",
    host,
    m.port and (":" .. m.port) or "",
    M.MIRROR,
    name
  )
end

---The repositories as folders on the machine, each created once (a script of fixed text and validated names).
---@param names string[]
---@return string
function M.prepare_script(names)
  local lines = { "set -u", ('R="$HOME/%s"'):format(M.MIRROR), 'mkdir -p "$R/repos"' }
  for _, n in ipairs(names) do
    -- back from `idle` first: a new one would get the whole history sent again
    lines[#lines + 1] = ('[ -d "$R/repos/%s/.git" ] || { [ -d "$R/idle/%s/.git" ] && mv "$R/idle/%s" "$R/repos/%s"; } || git init -q "$R/repos/%s"'):format(
      n,
      n,
      n,
      n,
      n
    )
  end
  lines[#lines + 1] = "exit 0"
  return table.concat(lines, "\n") .. "\n"
end

---The script of a run, for `bash -s` on the machine.
---@param o { m: table, repo: string, argv: string[], pins: table<string, string>, revs?: string[], checks?: { name: string, sha: string }[], signers: string, id: string }
---  `pins` name -> commit id of every repository the run needs (the repository itself among them), `revs` the commits
---  whose signature is checked (when `checks` is not given), `checks` every commit to check with its repository, `signers` the text of the device registry, `id` what this run is called (a word).
---@return string
function M.script(o)
  local m = o.m
  local names = vim.tbl_keys(o.pins)
  table.sort(names)
  local delim = "TESTING_SIGNERS_END"
  assert(not o.signers:find(delim, 1, true), "the registry holds the delimiter")
  local extra = #m.path > 0 and (table.concat(m.path, ":") .. ":") or ""
  local lines = {
    "set -u",
    ('export PATH="$HOME/.local/bin:%s$PATH"'):format(extra),
    ('R="$HOME/%s"; W="$R/repos"'):format(M.MIRROR),
    'mkdir -p "$R/out" "$R/idle" "$W"',
    "for t in git nvim flock ssh-keygen timeout; do",
    '  command -v "$t" >/dev/null 2>&1 || { echo "'
      .. M.SAY
      .. 'refused: $t is not installed on the machine" >&2; exit '
      .. M.EXIT_REFUSED
      .. "; }",
    "done",
    -- the signature first: a commit that is not signed by a device of the registry costs no place and no run
    'S="$R/out/signers.$$"',
    'cat > "$S" <<\'' .. delim .. "'",
    (o.signers:gsub("\n$", "")),
    delim,
  }
  -- every commit that goes there and is not on `origin/main` of the PC is checked (the checked commits, the base, the
  -- HEAD of every dependency), each in its own repository
  local checks = o.checks
  if not checks then
    checks = {}
    for _, sha in ipairs(o.revs or {}) do
      checks[#checks + 1] = { name = o.repo, sha = sha }
    end
  end
  -- this stands before the lock: the run that has the place may just have moved the repository to `idle`
  vim.list_extend(lines, {
    "signed() {",
    '  D="$W/$1"; [ -d "$D/.git" ] || D="$R/idle/$1"',
    '  git -C "$D" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$S" verify-commit "$2" </dev/null >/dev/null 2>&1',
    "}",
  })
  for _, c in ipairs(checks) do
    lines[#lines + 1] = ("signed %s %s \\"):format(c.name, c.sha)
    lines[#lines + 1] = ('  || { echo "%srefused: commit %s of %s is not signed by a device of the registry" >&2; rm -f "$S"; exit %d; }'):format(
      M.SAY,
      c.sha:sub(1, 12),
      c.name,
      M.EXIT_REFUSED
    )
  end
  lines[#lines + 1] = 'rm -f "$S"'
  -- one run per place (`machines_exec`): the first free of `slots` lock files, else wait; the wait is told once
  vim.list_extend(lines, exec.lock_lines(m))
  vim.list_extend(lines, {
    -- what `testing machines` shows as running
    ('printf \'{"what":"ci commit","repo":"%s","sha":"%s","since":"%%s"}\\n\' "$(date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ)" > "$R/current.json"'):format(
      o.repo,
      (o.pins[o.repo] or ""):sub(1, 8)
    ),
    'J="$R/out/$$.json"; G="$R/out/$$.log"',
    'trap \'rm -f "$R/current.json" "$J" "$G"\' EXIT',
    -- only the checkouts the run needs stand below its REPOS_DIR; the others wait in `idle`
    'for d in "$W"/*; do',
    '  [ -d "$d" ] || continue',
    '  n="${d##*/}"',
    ('  case " %s " in *" $n "*) continue;; esac'):format(table.concat(names, " ")),
    '  rm -rf "$R/idle/$n"; mv "$d" "$R/idle/$n"',
    "done",
  })
  for _, n in ipairs(names) do
    lines[#lines + 1] = ('[ -d "$W/%s" ] || { [ -d "$R/idle/%s" ] && mv "$R/idle/%s" "$W/%s"; }'):format(
      n,
      n,
      n,
      n
    )
    lines[#lines + 1] = ('git -C "$W/%s" -c core.autocrlf=false checkout -q --force --detach %s </dev/null 9>&- \\'):format(
      n,
      o.pins[n]
    )
    lines[#lines + 1] = ('  || { echo "%scannot check out %s" >&2; exit 3; }'):format(M.SAY, n)
  end
  local args = {}
  for _, a in ipairs(o.argv) do
    args[#args + 1] = q(a)
  end
  vim.list_extend(lines, {
    'mkdir -p "$R/xdg-config"',
    ('cd "$W/%s" || exit 3'):format(o.repo),
  })
  -- fd 9 closed: whatever the run starts and leaves behind must not hold the place
  vim.list_extend(
    lines,
    exec.guarded_lines(table.concat({
      'timeout -k 30 7200 env -u CI TESTING_QUEUE=off TESTING_METRICS=off TESTING_TRUST=1 REPOS_DIR="$W" XDG_CONFIG_HOME="$R/xdg-config" \\',
      '  nvim -n -i NONE --headless -u NONE -l "$W/testing.nvim/scripts/testing.lua" ci commit \\',
      ('  --root=. --no-agent --json="$J" %s > "$G" 2>&1 </dev/null 9>&-'):format(
        table.concat(args, " ")
      ),
    }, "\n"))
  )
  vim.list_extend(lines, {
    ('echo "%s"; cat "$J" 2>/dev/null; echo; echo "%s"'):format(M.DOC_BEGIN, M.DOC_END),
    -- marked, and without the home of the account: `reason` hands on marked lines only
    ('[ -s "$J" ] || tail -n 8 "$G" | sed -e "s|$HOME|~|g" -e "s/^/%s/" >&2'):format(M.LOG),
    "exit $rc",
  })
  return table.concat(lines, "\n") .. "\n"
end

---Replaced by a spec: run a program with a time limit and wait.
---@param argv string[]
---@param opts table
---@return vim.SystemCompleted
M.system = function(argv, opts)
  return require("testing.start")(argv, opts):wait()
end

---Replaced by a spec: start the ssh of a run (stderr is handed on line by line while it runs).
---@param argv string[]
---@param opts table
---@param on_exit fun(res: vim.SystemCompleted)
---@return vim.SystemObj
M.spawn = function(argv, opts, on_exit)
  return require("testing.start")(argv, opts, on_exit)
end

---Where the waiting lines of a run go (a spec replaces it).
M.say_out = io.stderr

---Push commits to the mirror of one repository on the machine.
---@param m table
---@param dir string The checkout (a linked worktree works: the objects are shared).
---@param name string
---@param shas string[]
---@return boolean ok
---@return string|nil problem
function M.push(m, dir, name, shas)
  local specs = {}
  for i, sha in ipairs(shas) do
    specs[#specs + 1] = ("+%s:refs/testing/%d"):format(sha, i)
  end
  local ssh = machines.ssh_program()
  local res = M.system(
    vim.list_extend({ "git", "-C", dir, "push", "--quiet", "--no-verify", M.url(m, name) }, specs),
    {
      text = true,
      timeout = 5 * 60 * 1000,
      env = {
        GIT_SSH_COMMAND = ('"%s" -o BatchMode=yes -o ConnectTimeout=%d'):format(
          ssh,
          machines.CONNECT_S + 2
        ),
        GIT_TERMINAL_PROMPT = "0",
      },
    }
  )
  if res.code ~= 0 then
    return false,
      ("cannot send %s to the machine (git push exit %d): %s"):format(
        name,
        res.code,
        machines.failure_words(res)
      )
  end
  return true
end

---Make the folders of the repositories on the machine.
---@param m table
---@param names string[]
---@return boolean ok
---@return string|nil problem
function M.prepare(m, names)
  local res = M.system(
    vim.list_extend({ machines.ssh_program() }, machines.ssh_args(m, { "bash", "-s" })),
    { text = true, stdin = M.prepare_script(names), timeout = 60 * 1000 }
  )
  if res.code ~= 0 then
    return false,
      ("cannot prepare the mirror on the machine (exit %d): %s"):format(
        res.code,
        machines.failure_words(res)
      )
  end
  return true
end

---The part between the markers of the answer, decoded.
---@param stdout string
---@return table|nil doc
function M.document_of(stdout)
  local from = stdout:find(M.DOC_BEGIN, 1, true)
  local to = from and stdout:find(M.DOC_END, from, true)
  if not (from and to) then
    return nil
  end
  local body = stdout:sub(from + #M.DOC_BEGIN, to - 1)
  local ok, doc = pcall(vim.json.decode, body)
  return ok and type(doc) == "table" and doc or nil
end

---The seconds the run waited for a place, from the lines of the script.
---@param stderr string
---@return integer|nil ms
function M.lock_wait_ms(stderr)
  return exec.lock_wait_ms(stderr)
end

---The reason a script gave for a refusal or a failure, or the last lines of the run's log. Other text is ssh's own and
---names the account and the address: only fixed words of it.
---@param stderr string
---@param code? integer
---@return string
function M.reason(stderr, code)
  local why = stderr:match(vim.pesc(M.SAY) .. "(refused:[^\n]*)")
    or stderr:match(vim.pesc(M.SAY) .. "(cannot [^\n]*)")
  if why then
    return why
  end
  local log = {}
  for line in stderr:gmatch("[^\n]+") do
    if line:sub(1, #M.LOG) == M.LOG then
      log[#log + 1] = line:sub(#M.LOG + 1)
    end
  end
  if #log > 0 then
    return vim.trim(table.concat(log, "\n")):sub(-600)
  end
  return machines.failure_words({ code = code or 255, stderr = stderr })
end

---Why the profile of this checkout must not go to a Linux machine (a step that runs on Windows only), or nil.
---@param root string
---@param profile? string The profile asked for; nil: the default of the pipeline.
---@return string|nil why
function M.windows_only(root, profile)
  local pipeline = require("testing.ci.schema").load(root)
  if not pipeline then
    return nil
  end
  return require("testing.ci.snapshot_run").wsl_cannot_prove(pipeline, profile or pipeline.default)
end

---The name of the repository a checkout belongs to: a linked worktree is the repository it was made from (`<repo>/.git`
---is its shared repository), not its own folder name.
---@param root string
---@return string
function M.repo_name(root)
  local wsl = require("testing.ci.wsl")
  local repo = vim.fs.basename(root)
  local wt = wsl.worktree_of(root)
  if wt and vim.fs.basename(wt.src) == ".git" then
    local own = vim.fs.basename(vim.fs.dirname(wt.src))
    if require("testing.deps").is_valid_name(own) then
      repo = own
    end
  end
  return repo
end

---The repositories a run needs besides the one it checks: the dependencies given, and those it only reads (`ci.reads`,
---the checkouts of its workflow) that have a checkout of their own. `pick` asks for exactly these names, so a machine
---is never chosen that `run` then refuses.
---@param root string
---@param dirs table<string, string> name -> checkout of every dependency (testing.nvim and lib.nvim included).
---@return string repo
---@return table<string, string> sources name -> checkout, without the repository itself
function M.sources(root, dirs)
  local wsl = require("testing.ci.wsl")
  local repo = M.repo_name(root)
  local declared, hosted = wsl.reads(root)
  local checkouts = wsl.checkouts()
  local sources = {}
  for name, dir in pairs(dirs) do
    if name ~= repo then
      sources[name] = dir
    end
  end
  for _, name in ipairs(vim.list_extend(vim.deepcopy(declared), hosted)) do
    if not sources[name] and checkouts[name] and name ~= repo then
      sources[name] = checkouts[name]
    end
  end
  return repo, sources
end

---All the repository names a run sends (the repository itself, sorted in).
---@param root string
---@param dirs table<string, string>
---@return string[]
function M.names(root, dirs)
  local repo, sources = M.sources(root, dirs)
  local names = { repo }
  for name in pairs(sources) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

---The commits among those sent that the machine must check the signature of: every one that is not already on
---`origin/main` of the repository on this side (the unsigned commits of the account `lavalue` are there, `MASCHINE-07`).
---@param pushes table<string, { dir: string, shas: string[] }>
---@param revs string[] The checked commits (of the repository itself).
---@param repo string
---@param git fun(args: string[], cwd: string): integer, string
---@return { name: string, sha: string }[]
function M.signature_checks(pushes, revs, repo, git)
  local checks, seen = {}, {}
  local function add(name, sha, dir)
    local key = name .. " " .. sha
    if seen[key] then
      return
    end
    seen[key] = true
    local code = git({ "merge-base", "--is-ancestor", sha, "origin/main" }, dir)
    if code ~= 0 then
      checks[#checks + 1] = { name = name, sha = sha }
    end
  end
  local names = vim.tbl_keys(pushes)
  table.sort(names)
  for _, name in ipairs(names) do
    for _, sha in ipairs(pushes[name].shas) do
      add(name, sha, pushes[name].dir)
    end
  end
  for _, sha in ipairs(revs) do
    add(repo, sha, pushes[repo].dir)
  end
  return checks
end

---Run `ci commit` on the machine and hand back its document.
---@param m table The machine of the list.
---@param root string The repository (a path here).
---@param argv string[] The arguments of the inner `ci commit` (revisions as commit ids, `--quick`, `-- <suite options>`).
---@param dirs table<string, string> name -> checkout of every dependency (testing.nvim and lib.nvim included).
---@param o? { say?: fun(line: string), signers?: string, getenv?: function, git?: function, revs?: string[] }
---  `revs` the commits to check, oldest first (a range names them only by its ends); else the ids of `argv`.
---@return table|nil doc `testing-ci-commit/1`
---@return string|nil problem
---@return integer|nil lock_ms
---@return boolean|nil unreached The machine did not answer and nothing was started (`--on=auto` goes elsewhere then).
function M.run(m, root, argv, dirs, o)
  o = o or {}
  local say = o.say or function(line)
    M.say_out:write(line .. "\n")
  end
  local wsl = require("testing.ci.wsl")
  local git = o.git
    or function(args, cwd)
      local res =
        M.system(vim.list_extend({ "git", "-C", cwd }, args), { text = true, timeout = 30000 })
      return res.code, vim.trim(res.stdout or "")
    end
  -- what goes there: the commits of the run and its base from the repository, HEAD of every dependency and of the
  -- repositories it only reads
  local pushes = {} ---@type table<string, { dir: string, shas: string[] }>
  local pins = {} ---@type table<string, string>
  local repo, sources = M.sources(root, dirs)
  pushes[repo] = { dir = root, shas = wsl.commit_ids(argv) }
  for name, dir in pairs(sources) do
    local code, head = git({ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, dir)
    if code ~= 0 or head == "" then
      return nil, ("%s has no commit at HEAD (%s)"):format(name, dir)
    end
    pushes[name] = { dir = dir, shas = { head } }
    pins[name] = head
  end
  local names = vim.tbl_keys(pushes)
  table.sort(names)
  -- the names stand in the script and in the URL
  for _, name in ipairs(names) do
    if not require("testing.deps").is_valid_name(name) then
      return nil, ("%s is no repository name (letters, digits, . _ -)"):format(vim.inspect(name))
    end
  end
  local refused = M.not_allowed(m, names)
  if #refused > 0 then
    return nil,
      ("machine %s may not get %s: not on its allow list (the repositories of a worker are named in its entry)"):format(
        m.id,
        table.concat(refused, ", ")
      )
  end
  -- the commits to check: the revisions, not the base or the dependencies
  local revs = vim.deepcopy(o.revs or {})
  if not o.revs then
    for i, a in ipairs(argv) do
      if a == "--" then
        break
      end
      if a:match("^%x+$") and #a == 40 and argv[i - 1] ~= "--base" then
        revs[#revs + 1] = a
      end
    end
  end
  if #revs == 0 then
    return nil,
      "no commit to check was named as an id (a range or a revision that does not exist here?)"
  end
  pins[repo] = revs[#revs]
  local signers = o.signers
  if not signers then
    local path = (o.getenv or os.getenv)("TESTING_ALLOWED_SIGNERS")
    local f = path and path ~= "" and io.open(path, "rb")
    if not f then
      return nil,
        "no device registry: set TESTING_ALLOWED_SIGNERS to an allowed_signers file (the machine checks signatures against it)"
    end
    signers = f:read("*a")
    f:close()
    if #signers == 0 or #signers > 65536 then
      return nil, "the device registry (TESTING_ALLOWED_SIGNERS) is empty or too large"
    end
  end
  local up, why = machines.reach(m, { say = say, getenv = o.getenv })
  if not up then
    return nil, "unreachable: " .. tostring(why), nil, true
  end
  local ok, problem = M.prepare(m, names)
  if not ok then
    return nil, problem
  end
  say(
    ("ci commit: sending %d repositor%s to machine %s"):format(
      #names,
      #names == 1 and "y" or "ies",
      m.id
    )
  )
  for _, name in ipairs(names) do
    ok, problem = M.push(m, pushes[name].dir, name, pushes[name].shas)
    if not ok and problem and problem:find(machines.MIRROR_MISSING, 1, true) then
      -- the run that has the place moved it to `idle` between the two steps
      ok, problem = M.prepare(m, { name })
      if ok then
        ok, problem = M.push(m, pushes[name].dir, name, pushes[name].shas)
      end
    end
    if not ok then
      return nil, problem
    end
  end
  local script = M.script({
    m = m,
    repo = repo,
    argv = argv,
    pins = pins,
    revs = revs,
    checks = M.signature_checks(pushes, revs, repo, git),
    signers = signers,
    id = m.id,
  })
  local res, why_not = exec.exec(m, script, {
    say = say,
    getenv = o.getenv,
    reach = false,
    limit_ms = M.RUN_LIMIT_MS,
    spawn = function(...)
      return M.spawn(...)
    end,
  })
  if not res then
    return nil, why_not
  end
  local doc = M.document_of(res.stdout)
  if not doc then
    if res.code == M.EXIT_REFUSED then
      return nil, ("machine %s refused the run: %s"):format(m.id, M.reason(res.stderr, res.code))
    end
    return nil,
      ("the run on machine %s left no document (exit %s): %s"):format(
        m.id,
        tostring(res.code),
        M.reason(res.stderr, res.code)
      )
  end
  return doc, nil, res.lock_ms
end

return M
