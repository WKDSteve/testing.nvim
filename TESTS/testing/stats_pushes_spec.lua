-- TESTS/testing/stats_pushes_spec.lua -- `testing stats --pushes` over real throwaway repositories: what it finds is
-- what a plain loop over `git reflog show` and `git cat-file` finds (kept below as the reference), and it starts one git
-- per repository that pushed in the period, however many pushes and runs there are. The rule itself (what counts as a
-- full run) is checked in metrics_spec.lua. Starts git.

---@diagnostic disable: need-check-nil

return function(H)
  local ok, eq = H.ok, H.eq
  local stats = require("testing.stats")
  local metrics = require("testing.metrics")

  local base = vim.fs.normalize(vim.fn.tempname()) .. "-stats-pushes"
  local root = base .. "/repos"
  vim.fn.mkdir(root, "p")

  local NOW = 1794304800 -- 2026-11-10T10:00:00Z
  local HOUR, DAY = 3600, 86400

  ---@param path string
  ---@param text string
  local function put(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end

  ---@param dir string
  ---@param args string[]
  ---@param stdin? string
  ---@return string
  local function git(dir, args, stdin)
    local argv = vim.list_extend({ "git" }, args)
    local r = vim.system(argv, { cwd = dir, text = true, stdin = stdin }):wait()
    eq(r.code, 0, table.concat(args, " ") .. ": " .. (r.stderr or ""))
    return vim.trim(r.stdout or "")
  end

  local CI = "return { ci = { profiles = {} } }\n"
  local function iso(ts)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
  end

  ---A repository with `n` commits, each with a tree of its own; the last one is a second commit with the tree of the
  ---first (what a rebase leaves). The remote branch stands on the last.
  ---@param dir string
  ---@param n integer
  ---@return string[] shas
  local function repo(dir, n)
    vim.fn.mkdir(dir, "p")
    git(dir, { "init", "-q", "-b", "main" })
    local stream = {}
    for i = 1, n + 1 do
      local content = tostring(i > n and 1 or i)
      stream[#stream + 1] = ("commit refs/heads/main\ncommitter T <t@example.com> %d +0000\ndata 1\nm\n"):format(
        NOW - 90 * DAY + i
      ) .. ("M 100644 inline f.txt\ndata %d\n%s\n"):format(#content, content)
    end
    git(dir, { "fast-import", "--quiet" }, table.concat(stream))
    put(dir .. "/.testing.lua", CI)
    git(dir, { "update-ref", "refs/remotes/origin/main", "refs/heads/main" })
    return vim.split(git(dir, { "rev-list", "--reverse", "main" }), "\n")
  end

  ---@param dir string
  ---@param list { [1]: string, [2]: integer, [3]?: string }[] Commit, time, subject (a push), oldest first.
  ---@param ref? string
  local function reflog(dir, list, ref)
    local lines, old = {}, ("0"):rep(40)
    for _, l in ipairs(list) do
      lines[#lines + 1] = ("%s %s T <t@example.com> %d +0100\t%s\n"):format(
        old,
        l[1],
        l[2],
        l[3] or "update by push"
      )
      old = l[1]
    end
    put(dir .. "/.git/logs/refs/remotes/origin/" .. (ref or "main"), table.concat(lines))
  end

  local runs = {}
  local function run(name, sha, ts, fields)
    runs[#runs + 1] = vim.tbl_extend("force", {
      v = 1,
      ts = iso(ts),
      kind = "ci-commit",
      verdict = "clean",
      repo = name,
      sha = sha,
      duration_ms = 1000,
    }, fields or {})
  end
  local GONE, GONE_RUN = ("ab"):rep(20), ("cd"):rep(20)

  -- every way a push is covered or not, and entries that are no push of main
  local a = root .. "/a.nvim"
  local sa = repo(a, 6)
  reflog(a, {
    { sa[1], NOW - 30 * DAY },
    { sa[2], NOW - 5 * DAY },
    { sa[3], NOW - 4 * DAY, "fetch: fast-forward" },
    { sa[4], NOW - 3 * DAY }, -- its run came after the push
    { sa[5], NOW - 2 * DAY }, -- landed
    { GONE, NOW - 2 * DAY + 60 }, -- a commit that is gone: git leaves the entry out
    { sa[3], NOW - 1 * DAY }, -- a forced push back
    { sa[6], NOW - 1 * DAY + 60, "update by push\r" },
    { sa[7], NOW - HOUR }, -- the tree of sa[1], which was run
  })
  -- a branch with a slash that ends in the name of the main branch
  git(a, { "update-ref", "refs/remotes/origin/feat/main", sa[4] })
  reflog(a, { { sa[4], NOW - 2 * HOUR } }, "feat/main")
  run("a.nvim", sa[1], NOW - 31 * DAY)
  run("a.nvim", sa[2], NOW - 5 * DAY - 60, { verdict = "known-red" })
  run("a.nvim", sa[4], NOW - 3 * DAY + 60)
  run("a.nvim", sa[5], NOW - 2 * DAY + 600, { kind = "land", verdict = "landed" })
  run("a.nvim", sa[3], NOW - 5 * DAY, { kind = "ci-commit-quick" })
  run("a.nvim", GONE_RUN, NOW - 6 * DAY)
  run("a.nvim", "HEAD\n" .. sa[6], NOW - 6 * DAY)

  -- a linked worktree in the root, and one folder of the root that is a link to a repository elsewhere
  git(a, { "worktree", "add", "-q", "-b", "feat/topic", root .. "/a-topic", sa[4] })
  put(root .. "/a-topic/.testing.lua", CI)
  local sl = repo(base .. "/elsewhere/l.nvim", 2)
  reflog(base .. "/elsewhere/l.nvim", { { sl[1], NOW - DAY }, { sl[2], NOW - HOUR } })
  assert(
    vim.uv.fs_symlink(
      base .. "/elsewhere/l.nvim",
      root .. "/l.nvim",
      { dir = true, junction = true }
    )
  )
  run("l.nvim", sl[2], NOW - 2 * HOUR)

  -- no reflog; a reflog whose branch was deleted; a branch on a commit that is gone; only old pushes; a bare one; a
  -- `.git` that is none
  repo(root .. "/no-reflog.nvim", 1)
  local sd = repo(root .. "/deleted.nvim", 1)
  git(root .. "/deleted.nvim", { "update-ref", "-d", "refs/remotes/origin/main" })
  reflog(root .. "/deleted.nvim", { { sd[1], NOW - DAY } })
  local st = repo(root .. "/tip-gone.nvim", 1)
  reflog(root .. "/tip-gone.nvim", { { st[1], NOW - DAY } })
  put(root .. "/tip-gone.nvim/.git/refs/remotes/origin/main", GONE .. "\n")
  local so = repo(root .. "/quiet.nvim", 1)
  reflog(root .. "/quiet.nvim", { { so[1], NOW - 60 * DAY } })
  git(base, { "clone", "-q", "--bare", a, root .. "/bare.git" })
  put(root .. "/bare.git/.testing.lua", CI)
  put(root .. "/broken.nvim/.testing.lua", CI)
  reflog(root .. "/broken.nvim", { { sa[1], NOW - DAY } })

  local file = base .. "/metrics.jsonl"
  local function write_runs()
    local lines = {}
    for _, e in ipairs(runs) do
      lines[#lines + 1] = vim.json.encode(e)
    end
    -- a line that was cut off, one that is no object, one of a full run that names no repository
    table.insert(lines, 2, '{"v":1,"ts":"2026-11-0')
    table.insert(lines, 4, "[]")
    lines[#lines + 1] = ('{"v":1,"ts":"%s","kind":"ci-commit","verdict":"clean","sha":"%s"}'):format(
      iso(NOW),
      sa[4]
    )
    put(file, table.concat(lines, "\n") .. "\n")
  end
  write_runs()

  ---The reference: git asked for the reflog and the trees of each repository, every push against every full run.
  ---@param doc table
  ---@param entries table[]
  ---@param opts { since?: string, repo?: string }
  ---@return table push_check
  local function reference(doc, entries, opts)
    local names = {}
    for name in pairs(doc.repos) do
      names[name] = true
    end
    for _, d in ipairs(require("testing.ci.repos").scan(root)) do
      names[vim.fs.basename(d)] = true
    end
    names = vim.tbl_keys(names)
    table.sort(names)
    local trees = {}
    ---@param dir string
    ---@param of string
    ---@return string|nil
    local function tree(dir, of)
      local key = dir .. ":" .. of
      if trees[key] == nil then
        local argv = { "git", "rev-parse", "-q", "--verify", of .. "^{tree}" }
        local r = vim.system(argv, { cwd = dir, text = true }):wait()
        trees[key] = r.code == 0 and vim.trim(r.stdout)
      end
      return trees[key] or nil
    end
    local check = { checked = 0, without_full = 0, list = {} }
    for _, name in ipairs(names) do
      local dir = root .. "/" .. name
      if (not opts.repo or opts.repo == name) and vim.uv.fs_stat(dir .. "/.git") then
        local log = vim
          .system({
            "git",
            "reflog",
            "show",
            "--date=unix",
            "--format=%gd %H %gs",
            "refs/remotes/origin/main",
            "--",
          }, { cwd = dir, text = true })
          :wait()
        for line in (log.code == 0 and log.stdout or ""):gmatch("[^\n]+") do
          local ts, sha, what = line:match("@{(%d+)} (%x+) (.*)$")
          ts = tonumber(ts)
          if what == "update by push" and (not opts.since or iso(ts):sub(1, 10) >= opts.since) then
            local covered = false
            for _, e in ipairs(entries) do
              if e.repo == name and stats.FULL(e) and not e.sha:find("\n") then
                local late = e.kind == "land" and stats.LAND_AFTER_S or 0
                if e.ts <= iso(ts + late) then
                  covered = covered
                    or e.sha == sha
                    or (tree(dir, sha) ~= nil and tree(dir, e.sha) == tree(dir, sha))
                end
              end
            end
            check.checked = check.checked + 1
            if not covered then
              check.without_full = check.without_full + 1
              check.list[#check.list + 1] = { repo = name, sha = sha, ts = iso(ts) }
            end
          end
        end
      end
    end
    table.sort(check.list, function(x, y)
      return x.ts > y.ts
    end)
    return check
  end

  ---The document of `testing stats --pushes`, the git calls it started, and the most that ran at the same time.
  ---@param args string[]
  ---@return table doc
  ---@return string[][] started
  ---@return integer at_once
  local function call(args)
    local started, running, most = {}, 0, 0
    local real = vim.system
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv, opts, on_exit)
      started[#started + 1] = argv
      running = running + 1
      most = math.max(most, running)
      local proc = real(argv, opts, on_exit)
      return {
        wait = function(_, ...)
          running = running - 1
          return proc:wait(...)
        end,
      }
    end
    local out, err = {}, {}
    local done, code = pcall(
      stats.main,
      vim.list_extend({ "--repos-root=" .. root, "--pushes", "--json", "--file=" .. file }, args),
      {
        out = function(s)
          out[#out + 1] = s
        end,
        err = function(s)
          err[#err + 1] = s
        end,
        now = function()
          return NOW
        end,
      }
    )
    vim.system = real
    assert(done, code)
    eq(code, 0, "exit 0: " .. table.concat(err, "\n"))
    return vim.json.decode(out[1]), started, most
  end

  local entries, broken = metrics.read(file)
  eq(broken, 2, "the broken lines are counted")
  for _, case in ipairs({
    { args = { "--since=7d" }, opts = { since = "2026-11-03" }, checked = 14 },
    { args = {}, opts = {}, checked = 17 },
    { args = { "--since=2026-11-11" }, opts = { since = "2026-11-11" }, checked = 0 },
    { args = { "--since=7d", "--repo=a.nvim" }, opts = { since = "2026-11-03", repo = "a.nvim" } },
  }) do
    local label = "[" .. table.concat(case.args, " ") .. "] "
    local doc = call(case.args)
    local want = reference(stats.aggregate(entries, case.opts), entries, case.opts)
    eq(doc.push_check, want, label .. "the pushes git itself names, judged one by one")
    if case.checked then
      eq(doc.push_check.checked, case.checked, label .. "the reference sees the fleet")
    end
  end

  local doc, started = call({ "--since=7d" })
  local function shas_of(name)
    local out = {}
    for _, p in ipairs(doc.push_check.list) do
      if p.repo == name then
        out[#out + 1] = p.sha
      end
    end
    return out
  end
  eq(
    shas_of("a.nvim"),
    { sa[6], sa[3], sa[4] },
    "without a full run: never run, quick only, run after"
  )
  eq(shas_of("l.nvim"), { sl[1] }, "a repository behind a link is checked like another")
  eq(#shas_of("a-topic"), 6, "a linked worktree has the pushes of its main checkout")

  ---@param list string[][]
  ---@param verb string
  ---@return integer
  local function count(list, verb)
    return #vim.tbl_filter(function(argv)
      return vim.tbl_contains(argv, verb)
    end, list)
  end
  -- a, a-topic, l; deleted, tip-gone and broken have a file with a push in it
  eq(count(started, "cat-file"), 6, "one git per repository with a push in the period")
  eq(
    count(started, "reflog"),
    1,
    "the reflog is asked only where git could not answer (broken.nvim)"
  )
  eq(#started, 7, "and nothing else is started")
  local _, none = call({ "--since=2026-11-11" })
  eq(#none, 0, "no push in the period: no git at all")

  -- many more pushes and runs: not one start more
  local many = {}
  for i = 1, 300 do
    many[i] = { sa[i % 7 + 1], NOW - 6 * DAY + i * 60 }
    run("a.nvim", ("%040x"):format(i), NOW - 6 * DAY + i)
    run("a.nvim", sa[i % 7 + 1], NOW - 6 * DAY + i * 61, { kind = "land", verdict = "landed" })
  end
  reflog(a, many)
  write_runs()
  local big, again, most = call({ "--since=7d" })
  eq(big.push_check.checked, 602, "every push is checked, in the checkout and in its worktree")
  eq(#again, #started, "300 pushes and 600 runs more start as many processes as before")
  ok(
    most >= 2 and most <= stats.GIT_AT_ONCE,
    "the processes run side by side, not more than GIT_AT_ONCE: " .. most
  )

  vim.uv.fs_unlink(root .. "/l.nvim") -- the link itself, before anything walks through it
  vim.fn.delete(base, "rf")
end
