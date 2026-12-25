-- TESTS/testing/ci_worker_spec.lua -- `ci commit --on=<machine>`: what goes to the machine, the script that runs there
-- (signature check first, one place per run, no value of the list in it), and every way it ends without a verdict
-- (not allowed, not signed, not reachable, no document). ssh and git are stand-ins: no network.

---@diagnostic disable: need-check-nil, missing-fields

return function(H)
  local ok, eq = H.ok, H.eq
  local machines = require("testing.machines")
  local worker = require("testing.ci.worker")
  local SHA = ("a"):rep(40)
  local BASE = ("b"):rep(40)
  local DEP = ("c"):rep(40)
  local LIB = ("d"):rep(40)

  local m = assert(machines.validate({
    id = "box1",
    host = "192.0.2.10",
    user = "tester",
    slots = 1,
    allow = { "x.nvim", "testing.nvim", "lib.nvim" },
    path = { "/opt/nvim/bin" },
    lock = "jobs/lock",
    wake = { mac = "02:00:00:00:00:01" },
  }))

  -- the URL and the allow list
  ok(
    worker.url(m, "x.nvim") == "ssh://tester@192.0.2.10/~/.cache/testing-remote/repos/x.nvim",
    "url: " .. worker.url(m, "x.nvim")
  )
  local v6 = assert(machines.validate({ id = "v6", host = "fd00::1", port = 2222, allow = "all" }))
  ok(
    worker.url(v6, "x") == "ssh://[fd00::1]:2222/~/.cache/testing-remote/repos/x",
    "url: ipv6 and port"
  )
  ok(#worker.not_allowed(m, { "x.nvim", "lib.nvim" }) == 0, "allow: named repositories pass")
  ok(
    table.concat(worker.not_allowed(m, { "x.nvim", "secret" }), ",") == "secret",
    "allow: the rest is refused"
  )
  local none = assert(machines.validate({ id = "none1", host = "h" }))
  ok(#worker.not_allowed(none, { "x" }) == 1, "allow: no list allows nothing")
  ok(#worker.not_allowed(v6, { "x", "y" }) == 0, "allow: all")

  -- the script
  local script = worker.script({
    m = m,
    repo = "x.nvim",
    argv = { SHA, "--base=" .. BASE, "--", "--file", "it's; touch /tmp/pwn" },
    pins = { ["x.nvim"] = SHA, ["testing.nvim"] = DEP, ["lib.nvim"] = LIB },
    revs = { SHA },
    signers = "dev@example ssh-ed25519 AAAAC3Nza\n",
    id = "box1",
  })
  local function has(part, msg)
    ok(script:find(part, 1, true) ~= nil, msg .. ": " .. part)
  end
  has("signed x.nvim " .. SHA, "script: the signature of the checked commit")
  has("gpg.ssh.allowedSignersFile", "script: against the registry")
  has("exit 42", "script: a refusal has its own exit")
  ok(
    script:find("verify-commit", 1, true) < script:find("flock -n 9", 1, true),
    "script: signature before the place"
  )
  has('L="$HOME/jobs/lock"', "script: the lock of the list")
  has("[ $i -le 1 ]", "script: one lock file per slot")
  has("/opt/nvim/bin:$PATH", "script: the path of the list")
  has("checkout -q --force --detach " .. DEP, "script: the dependency at its commit")
  has("it'\\''s; touch /tmp/pwn", "script: arguments are quoted")
  has("9>&-", "script: the run does not hold the place")
  for _, secret in ipairs({ "192.0.2.10", "tester", "02:00:00:00:00:01" }) do
    ok(script:find(secret, 1, true) == nil, "script: no " .. secret)
  end
  if vim.fn.executable("bash") == 1 then
    local r = vim.system({ "bash", "-n" }, { stdin = script, text = true }):wait()
    ok(r.code == 0, "script: bash accepts it: " .. tostring(r.stderr))
  end
  local prep = worker.prepare_script({ "x.nvim", "lib.nvim" })
  ok(prep:find('git init -q "$R/repos/x.nvim"', 1, true) ~= nil, "prepare: the repositories")

  if vim.fn.has("win32") == 0 and vim.fn.executable("bash") == 1 then
    -- a repository a run put aside comes back with its commits, a new one is made
    local home = vim.fn.tempname()
    local aside = home .. "/" .. worker.MIRROR .. "/idle/x.nvim/.git"
    vim.fn.mkdir(aside, "p")
    vim.fn.writefile({ "here" }, aside .. "/mark")
    vim.system({ "bash", "-s" }, { stdin = prep, env = { HOME = home }, text = true }):wait()
    local repos = home .. "/" .. worker.MIRROR .. "/repos/"
    ok(vim.uv.fs_stat(repos .. "x.nvim/.git/mark") ~= nil, "prepare: back from idle, not empty")
    ok(vim.uv.fs_stat(repos .. "lib.nvim/.git/HEAD") ~= nil, "prepare: a new one is made")
    vim.fn.delete(home, "rf")
  end

  -- answers of the machine
  local out = "noise\n"
    .. worker.DOC_BEGIN
    .. '\n{"schema":"testing-ci-commit/1","exit":0}\n'
    .. worker.DOC_END
    .. "\n"
  ok(worker.document_of(out).exit == 0, "document between the markers")
  ok(worker.document_of("no markers") == nil, "document: none without markers")
  ok(worker.lock_wait_ms(worker.SAY .. "lock waited 12 s\n") == 12000, "lock wait")
  ok(
    worker.reason(worker.SAY .. "refused: commit x is not signed\n"):find("not signed", 1, true),
    "reason"
  )

  -- a run with stand-ins
  local calls, said = {}, {}
  local answer = { up = true }
  local real = {
    spawn = machines.spawn,
    system = worker.system,
    wspawn = worker.spawn,
    udp = machines.udp_send,
  }
  rawset(machines, "spawn", function(argv, opts, on_exit)
    calls[#calls + 1] = "probe"
    on_exit({ code = answer.up and 0 or 255, stdout = "load 0.1 4 1024\n" })
    return {}
  end)
  rawset(machines, "udp_send", function()
    calls[#calls + 1] = "wake"
    return true
  end)
  rawset(worker, "system", function(argv, opts)
    if argv[1] == "git" then
      calls[#calls + 1] = "push "
        .. argv[#argv - 1]:sub(2, 9)
        .. " "
        .. table.concat(argv, " "):match("ssh://%S+")
      local code = answer.push or 0
      if answer.push_once then
        code, answer.push_once = 128, nil
      end
      return { code = code, stderr = answer.push_text or "denied" }
    end
    calls[#calls + 1] = "prepare"
    return { code = 0, stdout = "", stderr = "" }
  end)
  local ran
  rawset(worker, "spawn", function(argv, opts, on_exit)
    ran = { argv = argv, stdin = opts.stdin }
    calls[#calls + 1] = "run"
    opts.stderr(nil, worker.SAY .. "waiting for a free place on the machine\n")
    opts.stderr(nil, worker.SAY .. "lock waited 3 s\nsome other line\n")
    if answer.run.stderr and answer.run.stderr ~= "" then
      opts.stderr(nil, answer.run.stderr)
    end
    on_exit(answer.run)
    return {}
  end)
  local on_main = {} -- commits `origin/main` of this side already holds
  local git = function(args)
    if args[1] == "rev-parse" then
      return 0, args[#args - 1] and DEP or LIB
    end
    if args[1] == "merge-base" then
      return on_main[args[3]] and 0 or 1, ""
    end
    return 0, ""
  end
  local function go(machine, dirs, signers, extra)
    calls, said = {}, {}
    local o = vim.tbl_extend("force", {
      say = function(l)
        said[#said + 1] = l
      end,
      signers = signers == nil and "dev@example ssh-ed25519 AAAA\n" or signers,
      git = git,
    }, extra or {})
    return worker.run(
      machine,
      (extra and extra.root) or "/nonexistent/x.nvim",
      { SHA, "--base=" .. BASE, "--", "--cached" },
      dirs,
      o
    )
  end
  local dirs =
    { ["testing.nvim"] = "/nonexistent/testing.nvim", ["lib.nvim"] = "/nonexistent/lib.nvim" }

  -- not on the allow list: nothing is sent, nothing asked
  local denied = assert(machines.validate({ id = "box2", host = "h", allow = { "lib.nvim" } }))
  local doc, problem = go(denied, dirs)
  ok(doc == nil and problem:find("may not get", 1, true), "run: not allowed: " .. tostring(problem))
  ok(#calls == 0, "run: not allowed sends and asks nothing: " .. table.concat(calls, ","))

  -- no registry
  doc, problem = go(m, dirs, false, { getenv = function() end })
  ok(
    doc == nil and problem:find("device registry", 1, true),
    "run: no registry: " .. tostring(problem)
  )

  ---`fn()` with a `machines.reach` that asks a woken machine once more at once, not after seconds.
  ---@param fn fun(): ...
  ---@return ...
  local function no_nap(fn)
    local reach = machines.reach
    rawset(machines, "reach", function(machine, o)
      machine = vim.deepcopy(machine)
      if machine.wake then
        machine.wake.wait_s = 0
      end
      return reach(machine, vim.tbl_extend("force", o, { sleep_ms = 10 }))
    end)
    local res = vim.F.pack_len(pcall(fn))
    rawset(machines, "reach", reach)
    assert(res[1], res[2])
    return unpack(res, 2, res.n)
  end

  -- not reachable, asleep and it wakes nothing: the wake packets go, then a plain message, never a verdict
  answer.up = false
  doc, problem = no_nap(function()
    return go(m, dirs, nil, {})
  end)
  ok(doc == nil and problem:find("unreachable", 1, true), "run: unreachable: " .. tostring(problem))
  ok(vim.tbl_contains(calls, "wake"), "run: the sleeper is woken")
  ok(not vim.tbl_contains(calls, "run"), "run: nothing runs on a machine that does not answer")

  -- no wake entry: no packet
  local plain = assert(machines.validate({ id = "box3", host = "h", allow = "all" }))
  doc, problem = go(plain, dirs)
  ok(
    doc == nil and problem:find("unreachable", 1, true) and not vim.tbl_contains(calls, "wake"),
    "run: no wake entry, no packet"
  )

  -- up: prepared, pushed (the repository with its commits, the dependencies at HEAD), then run
  answer.up = true
  answer.run = { code = 0, stdout = out, stderr = "" }
  doc, problem = go(m, dirs)
  ok(
    doc and doc.exit == 0 and problem == nil,
    "run: the document comes back: " .. tostring(problem)
  )
  local order = table.concat(calls, ">")
  ok(
    order:find("prepare>push", 1, true) and order:find("run$"),
    "run: prepare, push, run: " .. order
  )
  local pushes = vim.tbl_filter(function(c)
    return c:find("^push")
  end, calls)
  ok(#pushes == 3, "run: three repositories pushed: " .. #pushes)
  ok(
    ran.argv[#ran.argv - 1] == "bash" and ran.argv[#ran.argv] == "-s",
    "run: bash -s on the machine"
  )
  -- everything that runs there is checked: the commit, the base and the dependencies, each in its own repository
  ok(ran.stdin:find("signed x.nvim " .. SHA, 1, true), "run: the signature of the checked commit")
  ok(ran.stdin:find("signed x.nvim " .. BASE, 1, true), "run: the signature of the base")
  ok(
    ran.stdin:find("signed lib.nvim " .. DEP, 1, true),
    "run: the signature of a dependency's HEAD, in its repository"
  )
  ok(
    ran.stdin:find("2>&1 </dev/null 9>&-", 1, true)
      and ran.stdin:find("--detach " .. DEP .. " </dev/null", 1, true),
    "run: nvim and git checkout do not read the rest of the script from stdin"
  )
  -- what `origin/main` of this side holds needs no signature (the unsigned commits of lavalue are there)
  on_main[BASE], on_main[DEP] = true, true
  go(m, dirs)
  ok(ran.stdin:find("signed x.nvim " .. SHA, 1, true), "run: a commit not on main is still checked")
  ok(
    not ran.stdin:find("signed x.nvim " .. BASE, 1, true)
      and not ran.stdin:find("signed lib.nvim " .. DEP, 1, true),
    "run: commits already on origin/main are not checked"
  )
  on_main[BASE], on_main[DEP] = nil, nil
  ok(
    vim.tbl_contains(said, worker.SAY .. "waiting for a free place on the machine"),
    "run: the waiting is told"
  )
  ok(
    not vim.tbl_contains(said, "some other line"),
    "run: other lines of the machine are not echoed"
  )

  -- refused by the machine (a commit that is not signed): no document, the reason
  answer.run = {
    code = 42,
    stdout = "",
    stderr = worker.SAY
      .. "refused: commit aaaaaaaaaaaa is not signed by a device of the registry\n",
  }
  doc, problem = go(m, dirs)
  ok(
    doc == nil and problem:find("refused the run", 1, true) and problem:find("not signed", 1, true),
    "run: refused: " .. tostring(problem)
  )

  -- no document and no refusal: a failure, never green
  answer.run = { code = 1, stdout = "", stderr = "boom" }
  doc, problem = go(m, dirs)
  ok(doc == nil and problem:find("no document", 1, true), "run: no document: " .. tostring(problem))

  -- the push fails
  answer.run, answer.push = { code = 0, stdout = out, stderr = "" }, 1
  doc, problem = go(m, dirs)
  ok(doc == nil and problem:find("cannot send", 1, true), "run: push failed: " .. tostring(problem))
  -- what ssh says names the account and the address: only fixed words of it come back
  local function clean(text, msg)
    for _, secret in ipairs({ "192.0.2.10", "tester" }) do
      ok(
        not tostring(text):find(secret, 1, true),
        msg .. ": no " .. secret .. ": " .. tostring(text)
      )
    end
  end
  answer.push = 128
  answer.push_text = "tester@192.0.2.10: Permission denied (publickey).\nfatal: Could not read"
  problem = select(2, go(m, dirs))
  clean(problem, "push failed")
  ok(problem:find("login refused", 1, true), "push failed: the kind of failure: " .. problem)
  answer.push, answer.push_text = nil, nil
  answer.run =
    { code = 255, stdout = "", stderr = "Connection to 192.0.2.10 closed by remote host.\n" }
  problem = select(2, go(m, dirs))
  clean(problem, "connection lost")
  ok(problem:find("connection", 1, true), "connection lost: said: " .. problem)
  answer.run =
    { code = 1, stdout = "", stderr = "ssh 192.0.2.10\n" .. worker.LOG .. "E5113: boom\n" }
  problem = select(2, go(m, dirs))
  clean(problem, "no document")
  ok(problem:find("E5113: boom", 1, true), "no document: the marked log comes: " .. problem)

  -- another run moved the repository away between the two steps: prepared and pushed once more
  answer.run = { code = 0, stdout = out, stderr = "" }
  answer.push_once = true
  answer.push_text = "fatal: '/~/x' does not appear to be a git repository"
  doc, problem = go(m, dirs)
  ok(doc ~= nil, "push: a repository moved away is pushed again: " .. tostring(problem))
  answer.push_text = nil

  -- a folder name that is no repository name never reaches the script, also with `allow = "all"`
  doc, problem = go(m, dirs, nil, { root = "/nonexistent/x$(id)" })
  ok(
    doc == nil and problem:find("no repository name", 1, true) and #calls == 0,
    "run: a bad folder name is refused: " .. tostring(problem)
  )

  -- the caller names the commits of a range or a time
  local other = ("e"):rep(40)
  go(m, dirs, nil, { revs = { other, SHA } })
  ok(ran.stdin:find("signed x.nvim " .. other, 1, true), "run: every commit named is checked")
  eq(
    require("testing.ci.commit").since_as_ids(
      { "--since", "2.days.ago", "--quick", "--since=x", "--", "--since", "y" },
      { SHA }
    ),
    { SHA, "--quick", "--", "--since", "y" },
    "since: the commits it names take its place, suite options stay"
  )

  -- a linked worktree is the repository it belongs to: its own folder name is not what is sent or allowed
  local wsl = require("testing.ci.wsl")
  local real_git = wsl.git
  rawset(wsl, "git", function()
    return "/r/wt/.git/worktrees/w\n/r/x.nvim/.git\n" .. SHA
  end)
  answer.run = { code = 0, stdout = out, stderr = "" }
  doc, problem = go(m, dirs, nil, { root = "/nonexistent/wt" })
  local sent = table.concat(calls, ">") .. tostring(problem)
  ok(
    doc ~= nil and sent:find("repos/x.nvim", 1, true) and not sent:find("repos/wt", 1, true),
    "run: a worktree is sent as its repository: " .. sent
  )
  rawset(wsl, "git", real_git)

  rawset(machines, "spawn", real.spawn)
  rawset(worker, "system", real.system)
  rawset(worker, "spawn", real.wspawn)
  rawset(machines, "udp_send", real.udp)

  -- the pool: the first free machine that fits, in the order of the list; busy is not free; a sleeper is the last resort
  local pool = {
    assert(
      machines.validate({ id = "p1", host = "h1", capabilities = { "linux" }, allow = "all" })
    ),
    assert(machines.validate({
      id = "p2",
      host = "h2",
      capabilities = { "linux", "rust" },
      allow = "all",
    })),
    assert(machines.validate({
      id = "p3",
      host = "h3",
      capabilities = { "linux" },
      allow = { "x.nvim" },
      wake = { mac = "02:00:00:00:00:03" },
    })),
  }
  local up = { code = 0, stdout = "load 0.1 4 1024\n" }
  local busy = {
    code = 0,
    stdout = "load 0.9 4 1024\n" .. vim.json.encode({ what = "ci commit", repo = "a" }) .. "\n",
  }
  local down = { code = 255, stdout = "" }
  local pick, state = machines.pick(pool, { p1 = busy, p2 = up, p3 = up }, { names = { "x.nvim" } })
  ok(pick.id == "p2" and state == "free", "pick: p1 is busy, p2 is the first free")
  pick = machines.pick(
    pool,
    { p1 = up, p2 = up, p3 = up },
    { names = { "x.nvim" }, need = { "linux", "rust" } }
  )
  ok(pick.id == "p2", "pick: the capabilities are asked")
  pick = machines.pick(pool, { p1 = busy, p2 = busy, p3 = busy }, { names = { "x.nvim" } })
  ok(pick == nil, "pick: all busy: none (the pool does not queue)")
  pick, state = machines.pick(pool, { p1 = down, p2 = down, p3 = down }, { names = { "x.nvim" } })
  ok(
    pick and pick.id == "p3" and state == "asleep",
    "pick: only a machine that can be woken is a sleeper"
  )
  pick = machines.pick(
    pool,
    { p1 = down, p2 = down, p3 = down },
    { names = { "x.nvim", "secret" } }
  )
  ok(pick == nil, "pick: a machine that may not get a repository does not fit")
  pick = machines.pick(pool, { p1 = up }, { names = { "x.nvim" }, need = { "android" } })
  ok(pick == nil, "pick: no capability, no machine")

  -- --on=pool and --on=auto without a machine: pool ends with INFRA, auto goes on as without --on
  local listfile = vim.fs.normalize(vim.fn.tempname()) .. "-empty-machines.lua"
  local f = assert(io.open(listfile, "wb"))
  f:write("return {}")
  f:close()
  local commit = require("testing.ci.commit")
  local real_probe = commit.wsl_probe
  rawset(commit, "wsl_probe", function()
    return false, false
  end)
  local lines = {}
  local sv = {
    out = function(l)
      lines[#lines + 1] = l
    end,
    err = function(l)
      lines[#lines + 1] = l
    end,
    getenv = function(n)
      return n == "TESTING_MACHINES_FILE" and listfile or nil
    end,
    env = {},
  }
  local base = { revs = { "HEAD" }, repos_roots = {}, root = ".", suite_args = {}, agent = false }
  local code = commit.main_on({}, vim.tbl_extend("force", base, { on = "pool" }), sv)
  ok(code == commit.EXIT_INFRA, "main_on: pool without a machine is INFRA: " .. tostring(code))
  code = commit.main_on({}, vim.tbl_extend("force", base, { on = "auto" }), sv)
  ok(code == nil, "main_on: auto without a machine goes on as without --on")
  code = commit.main_on({}, vim.tbl_extend("force", base, { on = "nobody" }), sv)
  ok(code == commit.EXIT_USAGE, "main_on: a name that is not in the list is a usage error")
  -- `--quick` goes to WSL2 by itself, but not past `--on`: the check goes where --on says
  local asked
  local real_on = commit.main_on
  rawset(commit, "main_on", function()
    asked = true
    return 7
  end)
  rawset(commit, "wsl_probe", function()
    return true, true
  end)
  code = commit.main({ "HEAD", "--quick", "--on=pool" }, sv)
  ok(asked == true and code == 7, "main: --on is asked before a quick check goes to WSL2")
  rawset(commit, "main_on", real_on)
  rawset(commit, "wsl_probe", real_probe)
  os.remove(listfile)

  -- --on=auto with a machine that sleeps and does not wake: the check goes where it would without --on, not to INFRA
  local napfile = vim.fs.normalize(vim.fn.tempname()) .. "-nap-machines.lua"
  f = assert(io.open(napfile, "wb"))
  f:write([[return { { id = "nap", host = "192.0.2.30", capabilities = { "linux" }, allow = "all",
      wake = { mac = "02:00:00:00:00:03", wait_s = 1 } } }]])
  f:close()
  local real_mspawn, real_udp = machines.spawn, machines.udp_send
  rawset(machines, "spawn", function(_, _, on_exit)
    on_exit({ code = 255, signal = 0, stdout = "", stderr = "ssh: connect: Connection timed out\n" })
    return {}
  end)
  rawset(machines, "udp_send", function()
    return true
  end)
  rawset(commit, "wsl_probe", function()
    return false, false
  end)
  local nap_sv = vim.tbl_extend("force", sv, {
    getenv = function(n)
      return n == "TESTING_MACHINES_FILE" and napfile or nil
    end,
  })
  lines = {}
  code = no_nap(function()
    return commit.main_on({}, vim.tbl_extend("force", base, { on = "auto" }), nap_sv)
  end)
  ok(
    code == nil,
    "main_on: auto with a sleeper that does not wake goes on without --on: " .. tostring(code)
  )
  ok(
    vim.iter(lines):any(function(l)
      return l:find("no machine", 1, true) ~= nil
    end),
    "main_on: auto says why the machine was not taken: " .. table.concat(lines, " | ")
  )
  code = commit.main_on({}, vim.tbl_extend("force", base, { on = "pool" }), nap_sv)
  ok(code == nil or code == commit.EXIT_INFRA, "main_on: pool does not fall back")
  rawset(machines, "spawn", real_mspawn)
  rawset(machines, "udp_send", real_udp)
  rawset(commit, "wsl_probe", real_probe)
  os.remove(napfile)

  -- the names `pick` asks for are the names `run` sends: what the repository only reads is among them
  local repo, sources = worker.sources("/nonexistent/x.nvim", {
    ["lib.nvim"] = "/nonexistent/lib.nvim",
    ["x.nvim"] = "/nonexistent/x.nvim",
  })
  ok(
    repo == "x.nvim" and sources["lib.nvim"] and sources["x.nvim"] == nil,
    "sources: the repository is not its own source"
  )

  -- the command line
  commit = require("testing.ci.commit")
  local args = commit.parse({ "HEAD", "--on=box1" })
  ok(args and args.on == "box1", "parse: --on")
  local bad
  args, bad = commit.parse({ "HEAD", "--on=box1", "--wsl" })
  ok(
    args == nil and bad:find("--on", 1, true),
    "parse: --on does not go with --wsl: " .. tostring(bad)
  )
  ok(
    select(
      1,
      require("testing.machine").allowed(
        { "ci", "commit", "HEAD", "--quick", "--on=box1" },
        function()
          return "workstation"
        end
      )
    ) == false,
    "workstation: --on is no narrow run"
  )
end
